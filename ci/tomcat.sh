#!/bin/sh
#
# Put nginx in front of a real Apache Tomcat and send requests through the
# module: what arrives, what comes back, and what happens when the backend
# is slow, gives up halfway or speaks something else.
#
# t/ cannot do this.  It parses the configuration and asks an unreachable
# port for a 502, so src/ngx_http_ajp.c and src/ngx_http_ajp_msg.c, which
# are the protocol, never run there.  Here every check is a request that
# went over AJP to Tomcat and back.
#
# usage: ci/tomcat.sh <nginx binary>
#
# Tomcat is the release pinned in .github/versions.env, fetched from
# Apache and refused unless its SHA-512 matches.  Java has to be on PATH
# or in JAVA_HOME.  Everything else is set from the environment:
#
#     TOMCAT_HOME      an unpacked Tomcat to use instead of the pinned one
#     AJP_PORT_BASE    where the ports this run uses start, 23000 by
#                      default: Tomcat listens on base+5 (shutdown),
#                      base+9 (AJP) and base+80 (HTTP), ci/ajp-echo.py
#                      on base+20, nginx on base+101 to base+111
#     CI_WORK          where it all goes, ./ci-work by default; the
#                      Tomcat archive stays there for the next run
#     AJP_LOAD_MODULE  ngx_http_ajp_module.so, for a loadable build
#     AJP_WRAP         a command nginx is started under, such as valgrind
#
# Exits non-zero if any check failed, and prints which.

set -eu

NGINX=${1:?path to the nginx binary missing}
SRC=$(cd "$(dirname "$0")/.." && pwd)
CI_WORK=${CI_WORK:-$SRC/ci-work}
WORK=$CI_WORK/tomcat
BASE=${AJP_PORT_BASE:-23000}

case $NGINX in
/*) ;;
*) NGINX=$(pwd)/$NGINX ;;
esac

for tool in curl sha256sum sha512sum awk python3 java; do
	if [ "$tool" = java ] && [ -n "${JAVA_HOME:-}" ]; then
		[ -x "$JAVA_HOME/bin/java" ] ||
			{ echo "no java in JAVA_HOME=$JAVA_HOME" >&2; exit 2; }
		continue
	fi
	command -v "$tool" > /dev/null || { echo "$tool is needed" >&2; exit 2; }
done

SHUTDOWN_PORT=$((BASE + 5))
AJP_PORT=$((BASE + 9))
HTTP_PORT=$((BASE + 80))
P_PLAIN=$((BASE + 101))
P_KA=$((BASE + 102))
P_SMALL=$((BASE + 103))
P_NOTEMP=$((BASE + 104))
P_WRONG=$((BASE + 105))
P_NOSECRET=$((BASE + 106))
P_HTTP=$((BASE + 107))
P_NEXT=$((BASE + 108))
P_ABORT=$((BASE + 109))
P_AUTH=$((BASE + 110))
P_ECHO=$((BASE + 111))
ECHO_PORT=$((BASE + 20))

# A secret is what a Tomcat since 9.0.31 refuses to run an AJP connector
# without, so every check that is not about the secret sends it.
SECRET=ci-secret-not-a-real-one

rm -rf "$WORK"
mkdir -p "$WORK/nginx/conf" "$WORK/nginx/logs" "$WORK/gate" "$WORK/data"

fail=0
note() {
	echo "FAIL $1" >&2
	fail=1
}
pass() {
	echo "ok   $1"
}

# Wait for a condition, up to a deadline, instead of sleeping for a time
# that is long enough on one machine and too short on the next.
#     wait_for <seconds> <command...>
wait_for() {
	limit=$(($1 * 10))
	shift
	i=0
	while [ "$i" -lt "$limit" ]; do
		"$@" > /dev/null 2>&1 && return 0
		sleep 0.1
		i=$((i + 1))
	done
	return 1
}

# --- Tomcat -------------------------------------------------------------

if [ -z "${TOMCAT_HOME:-}" ]; then
	# shellcheck source=../.github/versions.env
	. "$SRC/.github/versions.env"
	v=$TOMCAT_VERSION
	tarball=$CI_WORK/apache-tomcat-$v.tar.gz
	path=tomcat/tomcat-${v%%.*}/v$v/bin/apache-tomcat-$v.tar.gz

	# The mirror network carries only the current releases, the archive
	# carries every one but is slow; a pin that has been superseded is
	# still found there.
	if [ ! -s "$tarball" ]; then
		for site in https://dlcdn.apache.org https://archive.apache.org/dist; do
			curl -sSfL --retry 3 --retry-delay 2 --connect-timeout 30 \
				--max-time 600 -o "$tarball" "$site/$path" && break
			rm -f "$tarball"
		done
	fi
	[ -s "$tarball" ] || { echo "cannot fetch Tomcat $v" >&2; exit 1; }

	got=$(sha512sum "$tarball" | cut -d' ' -f1)
	if [ "$got" != "$TOMCAT_SHA512" ]; then
		echo "apache-tomcat-$v.tar.gz does not match its pin" >&2
		echo "  expected $TOMCAT_SHA512" >&2
		echo "  got      $got" >&2
		rm -f "$tarball"
		exit 1
	fi

	tar xzf "$tarball" -C "$WORK"
	TOMCAT_HOME=$WORK/apache-tomcat-$v
fi

# The installation stays as it came; what this run configures lives in a
# CATALINA_BASE of its own.
TB=$WORK/tomcat-base
mkdir -p "$TB/conf" "$TB/logs" "$TB/temp" "$TB/work" "$TB/webapps/ROOT"
cp "$TOMCAT_HOME/conf/web.xml" "$TOMCAT_HOME/conf/logging.properties" "$TB/conf/"
cp "$SRC"/ci/tomcat/*.jsp "$SRC/ci/tomcat/hello.txt" "$TB/webapps/ROOT/"

# Random, so that no stretch of it looks like another and a packet moved
# or doubled cannot come out with the right digest.
head -c 3000000 /dev/urandom > "$TB/webapps/ROOT/big.bin"
BIG_SHA=$(sha256sum < "$TB/webapps/ROOT/big.bin" | cut -d' ' -f1)

cat > "$TB/conf/server.xml" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<Server port="$SHUTDOWN_PORT" shutdown="SHUTDOWN">
  <Service name="Catalina">
    <!-- for nothing but knowing when Tomcat is up -->
    <Connector port="$HTTP_PORT" address="127.0.0.1" protocol="HTTP/1.1"/>
    <!-- tomcatAuthentication off, so Tomcat takes the user and the
         authentication type nginx passes on instead of ignoring them -->
    <Connector port="$AJP_PORT" address="127.0.0.1" protocol="AJP/1.3"
               secretRequired="true" secret="$SECRET"
               tomcatAuthentication="false"/>
    <Engine name="Catalina" defaultHost="localhost">
      <Host name="localhost" appBase="webapps" unpackWARs="false"
            autoDeploy="false">
        <Valve className="org.apache.catalina.valves.AccessLogValve"
               directory="logs" prefix="access" suffix=".log"
               pattern="%m %U %s %b"/>
      </Host>
    </Engine>
  </Service>
</Server>
XML

tomcat_pid=
nginx_pid=
echo_pid=

cleanup() {
	if [ -n "$nginx_pid" ]; then
		kill "$nginx_pid" 2> /dev/null || :
	fi
	if [ -s "$WORK/nginx/logs/nginx.pid" ]; then
		kill "$(cat "$WORK/nginx/logs/nginx.pid")" 2> /dev/null || :
	fi
	if [ -n "$tomcat_pid" ]; then
		kill "$tomcat_pid" 2> /dev/null || :
	fi
	if [ -n "$echo_pid" ]; then
		kill "$echo_pid" 2> /dev/null || :
	fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# catalina.sh run execs java, so the pid is Tomcat's own.
CATALINA_HOME=$TOMCAT_HOME CATALINA_BASE=$TB \
	CATALINA_OPTS="-Xmx256m -Dajptest.dir=$WORK/gate" \
	"$TOMCAT_HOME/bin/catalina.sh" run > "$WORK/catalina.out" 2>&1 &
tomcat_pid=$!

# Through HTTP, which also has Jasper compile the pages once, so the first
# request over AJP does not carry a compile that takes longer than it.
#
# abort.jsp is compiled too, but it ends short on purpose, so for that one
# only the status line counts.
up() {
	for page in echo.jsp big.jsp?lines=1 gate.jsp?tag=warmup; do
		curl -sf -o /dev/null --max-time 30 "http://127.0.0.1:$HTTP_PORT/$page" ||
			return 1
	done
	[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 \
		"http://127.0.0.1:$HTTP_PORT/abort.jsp")" = 200 ]
}
touch "$WORK/gate/release-warmup"
if ! wait_for 120 up; then
	echo "Tomcat did not come up" >&2
	tail -40 "$WORK/catalina.out" >&2
	exit 1
fi
echo "Tomcat $("$TOMCAT_HOME/bin/version.sh" 2> /dev/null |
	sed -n 's/^Server number: *//p') on $AJP_PORT"

# The AJP listener that reports what the module sent, for the fields
# Tomcat reads and then throws away.  -I, so nothing next to the script
# or in the environment is imported in place of the standard library.
python3 -I "$SRC/ci/ajp-echo.py" "$ECHO_PORT" "$WORK/echo.ready" \
	> "$WORK/ajp-echo.log" 2>&1 &
echo_pid=$!
echo_up() {
	[ -e "$WORK/echo.ready" ]
}
wait_for 30 echo_up || { echo "ci/ajp-echo.py did not come up" >&2; exit 1; }

# --- nginx --------------------------------------------------------------

load=
[ -n "${AJP_LOAD_MODULE:-}" ] && load="load_module $AJP_LOAD_MODULE;"

NG=$WORK/nginx

# One worker, so a request that blocked the event loop would block every
# other one with it; that is what the slow-backend check relies on.
#
# clean.log takes what the servers that only ever see well-formed traffic
# write, and has to stay free of warnings.  The servers that are there to
# provoke errors log elsewhere.
write_conf() {
	gen=$1
	cat > "$NG/conf/nginx.conf" <<CONF
$load
daemon off;
master_process on;
worker_processes 1;
pid $NG/logs/nginx.pid;
error_log $NG/logs/error.log info;
events { worker_connections 128; }
http {
    access_log off;
    error_log $NG/logs/clean.log info;
    client_body_temp_path $NG/client_body;
    ajp_temp_path $NG/ajp_temp;
    proxy_temp_path $NG/proxy_temp;
    fastcgi_temp_path $NG/fastcgi_temp;
    uwsgi_temp_path $NG/uwsgi_temp;
    scgi_temp_path $NG/scgi_temp;
    client_max_body_size 10m;
    ajp_read_timeout 60s;

    upstream ka {
        server 127.0.0.1:$AJP_PORT;
        keepalive 4;
    }

    # the protocol mismatch first, the real connector behind it; never
    # marked down, so every request tries the wrong one first
    upstream mixed {
        server 127.0.0.1:$HTTP_PORT max_fails=0;
        server 127.0.0.1:$AJP_PORT backup;
    }

    # the defaults, a body held in memory, the secret as a directive
    server {
        listen 127.0.0.1:$P_PLAIN;
        client_body_buffer_size 2m;
        location / {
            ajp_secret $SECRET;
            ajp_pass 127.0.0.1:$AJP_PORT;
        }
        location /fast { return 200 "fast\n"; }
        location /generation { return 200 "generation $gen\n"; }
    }

    # kept connections, the secret as the second argument
    server {
        listen 127.0.0.1:$P_KA;
        location / {
            ajp_keep_conn on;
            ajp_pass ka $SECRET;
        }
    }

    # buffers far smaller than a packet, and a body that goes to a file
    server {
        listen 127.0.0.1:$P_SMALL;
        client_body_buffer_size 1k;
        ajp_buffer_size 1k;
        ajp_buffers 2 1k;
        ajp_busy_buffers_size 1k;
        location / {
            ajp_secret $SECRET;
            ajp_pass 127.0.0.1:$AJP_PORT;
        }
    }

    # buffers that a packet does not divide, and no temporary file
    server {
        listen 127.0.0.1:$P_NOTEMP;
        ajp_buffers 4 3k;
        ajp_max_temp_file_size 0;
        location / {
            ajp_keep_conn on;
            ajp_pass ka $SECRET;
        }
    }

    server {
        listen 127.0.0.1:$P_WRONG;
        error_log $NG/logs/refused.log info;
        location / { ajp_pass 127.0.0.1:$AJP_PORT wrong-secret; }
    }

    server {
        listen 127.0.0.1:$P_NOSECRET;
        error_log $NG/logs/refused.log info;
        location / { ajp_pass 127.0.0.1:$AJP_PORT; }
    }

    # Tomcat's HTTP connector where the AJP one belongs
    server {
        listen 127.0.0.1:$P_HTTP;
        error_log $NG/logs/broken.log info;
        location / {
            ajp_secret $SECRET;
            ajp_pass 127.0.0.1:$HTTP_PORT;
        }
    }

    server {
        listen 127.0.0.1:$P_NEXT;
        error_log $NG/logs/broken.log info;
        location / {
            ajp_secret $SECRET;
            ajp_next_upstream error timeout invalid_header;
            ajp_pass mixed;
        }
    }

    # \$remote_user is what has nginx read the Basic credentials, and
    # only then does the module pass the user on
    server {
        listen 127.0.0.1:$P_AUTH;
        location / {
            set \$user \$remote_user;
            ajp_secret $SECRET;
            ajp_pass 127.0.0.1:$AJP_PORT;
        }
    }

    server {
        listen 127.0.0.1:$P_ECHO;
        location / { ajp_pass 127.0.0.1:$ECHO_PORT; }
    }

    server {
        listen 127.0.0.1:$P_ABORT;
        error_log $NG/logs/broken.log info;
        location / {
            ajp_secret $SECRET;
            ajp_pass 127.0.0.1:$AJP_PORT;
        }
    }
}
CONF
}

write_conf 1

"$NGINX" -p "$NG" -c "$NG/conf/nginx.conf" -t > "$NG/logs/t.log" 2>&1 || {
	cat "$NG/logs/t.log" >&2
	exit 1
}

# In the foreground of its own, so that a wrapper like valgrind stays with
# it; the workers are fork()ed and stay under the wrapper as well, and a
# reload forks new ones the same way.
# shellcheck disable=SC2086
${AJP_WRAP:-} "$NGINX" -p "$NG" -c "$NG/conf/nginx.conf" \
	> "$NG/logs/stderr.log" 2>&1 &
nginx_pid=$!

if ! wait_for 120 curl -sf --max-time 5 "http://127.0.0.1:$P_PLAIN/fast"; then
	echo "nginx did not come up" >&2
	cat "$NG/logs/error.log" "$NG/logs/stderr.log" >&2
	exit 1
fi

# --- the checks ---------------------------------------------------------

out=$WORK/out
mkdir -p "$out"

# request <port> <path> [curl options...]
#     leaves the body in $out/body, the status in $code and curl's own exit
#     status in $rc
request() {
	port=$1
	path=$2
	shift 2
	rc=0
	code=$(curl -sS --max-time 60 -o "$out/body" -w '%{http_code}' \
		"$@" "http://127.0.0.1:$port$path" 2> "$out/curl.err") || rc=$?
}

field() {
	sed -n "s/^$1=//p" "$out/body"
}

# a static file and a page, the request as Tomcat saw it
request "$P_PLAIN" /hello.txt
if [ "$code" = 200 ] && [ "$(cat "$out/body")" = "hello from tomcat" ]; then
	pass "a static file comes back as it is"
else
	note "GET /hello.txt: status $code, body $(head -c 200 "$out/body")"
fi

# The status line.  Tomcat has no reason phrases of its own and sends the
# number in their place, so what reaches the client has to be nginx's.
for want in "200 OK:/hello.txt" "404 Not Found:/no-such-page"; do
	request "$P_PLAIN" "${want#*:}" -D "$out/head"
	line=$(sed -n '1{s/\r$//;p;}' "$out/head")
	if [ "$line" = "HTTP/1.1 ${want%%:*}" ]; then
		pass "the status line reads $line"
	else
		note "status line for ${want#*:}: '$line'"
	fi
done

# and a phrase that is one is passed on
request "$P_ECHO" /status -D "$out/head"
line=$(sed -n '1{s/\r$//;p;}' "$out/head")
if [ "$line" = "HTTP/1.1 200 Echoed" ]; then
	pass "a reason phrase of the backend's own is passed on"
else
	note "status line from ci/ajp-echo.py: '$line'"
fi

request "$P_PLAIN" /echo.jsp -H 'X-Test: through ajp'
if [ "$code" = 200 ] && [ "$(field method)" = GET ] &&
	[ "$(field length)" = 0 ] && [ "$(field x-test)" = "through ajp" ]
then
	pass "a GET arrives with its method and its headers"
else
	note "GET /echo.jsp: status $code, body $(cat "$out/body")"
fi

# The authentication type is the word before the credentials, and the
# user is the one in them.  alice:secret, in Basic.
request "$P_AUTH" /echo.jsp -H 'Authorization: Basic YWxpY2U6c2VjcmV0'
if [ "$code" = 200 ] && [ "$(field auth-type)" = Basic ] &&
	[ "$(field remote-user)" = alice ]
then
	pass "Tomcat sees the authentication type and the user"
else
	note "Basic credentials: status $code, auth-type $(field auth-type), user $(field remote-user)"
fi

# The module sends a Session-Route header as AJP's jvm_route.  Tomcat
# drops that attribute, so ci/ajp-echo.py reads it off the wire.  Other
# headers and a cookie with a route of its own come first, so the value
# of any header but the one asked for shows.
request "$P_ECHO" /route -H 'X-First: not-the-route' \
	-H 'Cookie: JSESSIONID=0123.node9' -H 'Session-Route: node7'
if [ "$code" = 200 ] && [ "$(field jvm-route)" = node7 ]; then
	pass "the Session-Route header goes out as the JVM route"
else
	note "Session-Route node7: status $code, the module sent jvm-route '$(field jvm-route)'"
fi
request "$P_ECHO" /route -H 'X-First: not-the-route' -H 'Cookie: a=b'
if [ "$code" = 200 ] && grep -q '^headers=' "$out/body" &&
	! grep -q '^jvm-route=' "$out/body"
then
	pass "without Session-Route no JVM route goes out"
else
	note "no Session-Route: status $code, $(grep '^jvm-route=' "$out/body")"
fi

# Request bodies across the sizes where a packet ends: Tomcat's packet
# holds 8186 bytes of body, so 8186 and 16372 fill one and two exactly,
# and the byte after is the first of a new one.  Three servers, so the
# body is read from memory, from a file and over a kept connection.
for size in 3 8186 8187 16372 100000 1000000; do
	head -c "$size" /dev/urandom > "$out/req-$size"
	want=$(sha256sum < "$out/req-$size" | cut -d' ' -f1)
	for port in "$P_PLAIN" "$P_SMALL" "$P_KA"; do
		request "$port" /echo.jsp -H 'Content-Type: application/octet-stream' \
			--data-binary "@$out/req-$size"
		if [ "$code" = 200 ] && [ "$(field method)" = POST ] &&
			[ "$(field length)" = "$size" ] && [ "$(field sha256)" = "$want" ]
		then
			pass "a POST of $size bytes arrives whole (:$port)"
		else
			note "POST of $size bytes to :$port: status $code, $(cat "$out/body")"
		fi
	done
done

# A chunked body: nginx has read all of it, but the request goes on
# without a Content-Length, so Tomcat asks for the body packet by packet
# until it is told there is no more.
want=$(sha256sum < "$out/req-100000" | cut -d' ' -f1)
for port in "$P_PLAIN" "$P_SMALL" "$P_KA"; do
	request "$port" /echo.jsp -H 'Content-Type: application/octet-stream' \
		-H 'Transfer-Encoding: chunked' --data-binary "@$out/req-100000"
	if [ "$code" = 200 ] && [ "$(field length)" = 100000 ] &&
		[ "$(field sha256)" = "$want" ]
	then
		pass "a chunked POST of 100000 bytes arrives whole (:$port)"
	else
		note "chunked POST to :$port: status $code, $(cat "$out/body")"
	fi
done

# Responses that take hundreds of packets, through buffers larger than a
# packet, smaller than one, and of a size no packet divides.
LINES=100000
JSP_SHA=$(awk -v n=$LINES 'BEGIN { for (i = 0; i < n; i++) printf "%031d\n", i }' |
	sha256sum | cut -d' ' -f1)
for port in "$P_PLAIN" "$P_SMALL" "$P_NOTEMP" "$P_KA"; do
	request "$port" /big.bin
	got=$(sha256sum < "$out/body" | cut -d' ' -f1)
	len=$(wc -c < "$out/body" | tr -d ' ')
	if [ "$code" = 200 ] && [ "$len" = 3000000 ] && [ "$got" = "$BIG_SHA" ]; then
		pass "a static file of 3000000 bytes comes back whole (:$port)"
	else
		note "GET /big.bin from :$port: status $code, $len bytes, sha256 $got"
	fi

	request "$port" "/big.jsp?lines=$LINES"
	got=$(sha256sum < "$out/body" | cut -d' ' -f1)
	len=$(wc -c < "$out/body" | tr -d ' ')
	if [ "$code" = 200 ] && [ "$len" = $((LINES * 32)) ] && [ "$got" = "$JSP_SHA" ]; then
		pass "a page of $((LINES * 32)) bytes comes back whole (:$port)"
	else
		note "GET /big.jsp from :$port: status $code, $len bytes, sha256 $got"
	fi
done

# Kept connections, told by the identifier Tomcat gives each one.  On the
# kept server every request, also one after a body and one after a chunked
# body, has to come over the same connection; without keepalive every
# request has to have a connection of its own.
ids=
for what in get get post chunked get; do
	case $what in
	get) request "$P_KA" /echo.jsp ;;
	post) request "$P_KA" /echo.jsp -H 'Content-Type: application/octet-stream' \
		--data-binary "@$out/req-16372" ;;
	chunked) request "$P_KA" /echo.jsp -H 'Content-Type: application/octet-stream' \
		-H 'Transfer-Encoding: chunked' --data-binary "@$out/req-8187" ;;
	esac
	[ "$code" = 200 ] || note "keepalive $what: status $code"
	ids="$ids $(field connection)"
done
distinct=$(echo "$ids" | tr ' ' '\n' | sed '/^$/d' | sort -u | wc -l | tr -d ' ')
if [ "$distinct" = 1 ]; then
	pass "five requests share one kept AJP connection ($ids )"
else
	note "kept connection not reused, Tomcat saw connections$ids"
fi

ids=
for i in 1 2 3; do
	request "$P_PLAIN" /echo.jsp
	ids="$ids $(field connection)"
done
distinct=$(echo "$ids" | tr ' ' '\n' | sed '/^$/d' | sort -u | wc -l | tr -d ' ')
if [ "$distinct" = 3 ]; then
	pass "without ajp_keep_conn every request has its own connection ($ids )"
else
	note "connections without keepalive:$ids"
fi

# What the well-formed traffic above left in the log.  Writing a large
# body to a file is announced at warn by nginx itself and is expected, the
# request body as well as a response that arrives faster than the client
# reads it, which a slower build such as the sanitizer one makes happen.
if grep -E '\[(warn|error|crit|alert|emerg)\]' "$NG/logs/clean.log" |
	grep -v -e 'a client request body is buffered to a temporary file' \
		-e 'an upstream response is buffered to a temporary file' > "$out/clean"
then
	note "well-formed requests left these in the error log:"
	sed -n '1,20p' "$out/clean" >&2
else
	pass "well-formed requests leave no warning in the error log"
fi

# The secret: right in both spellings above, wrong and missing here.
for port in "$P_WRONG" "$P_NOSECRET"; do
	request "$port" /echo.jsp
	if [ "$code" = 403 ]; then
		pass "Tomcat refuses a wrong or missing secret (:$port)"
	else
		note "secret check on :$port: status $code"
	fi
done

# The HTTP connector where the AJP one should be: refused at once as a
# bad gateway, not left to the read timeout and not called an error of
# nginx's own.
request "$P_HTTP" /echo.jsp --max-time 20
if [ "$code" = 502 ] && grep -q 'bad header' "$NG/logs/broken.log"; then
	pass "an HTTP connector behind ajp_pass is a 502 with a reason"
else
	note "ajp_pass to the HTTP connector: status $code, curl $rc"
fi

request "$P_NEXT" /echo.jsp --max-time 20
if [ "$code" = 200 ] && [ "$(field method)" = GET ]; then
	pass "ajp_next_upstream invalid_header moves on to the next server"
else
	note "ajp_next_upstream invalid_header: status $code"
fi

# And with a body that takes more than one packet: the first server was
# sent the request and the first packet, the second has to get all of
# it.  A GET carries it because nginx passes a POST on to the next server
# only with non_idempotent, which ajp_next_upstream does not offer, and a
# page answers a PUT with 405.  16372 bytes stay in memory, 100000 go to
# a file.
for size in 16372 100000; do
	want=$(sha256sum < "$out/req-$size" | cut -d' ' -f1)
	request "$P_NEXT" /echo.jsp --max-time 20 -X GET \
		-H 'Content-Type: application/octet-stream' --data-binary "@$out/req-$size"
	if [ "$code" = 200 ] && [ "$(field length)" = "$size" ] &&
		[ "$(field sha256)" = "$want" ]
	then
		pass "the next server gets the whole body of $size bytes"
	else
		note "body of $size after ajp_next_upstream: status $code, $(field length) bytes"
	fi
done

# A configuration that cannot work is refused when it is read.  It has a
# prefix of its own so that its emerg does not land in the logs above.
mkdir -p "$WORK/bad/logs" "$WORK/bad/conf"
cat > "$WORK/bad/conf/bad.conf" <<CONF
$load
error_log $WORK/bad/logs/error.log;
events { }
http {
    server {
        listen 127.0.0.1:$P_PLAIN;
        location / { ajp_pass no-such-host-for-ajp.invalid; }
    }
}
CONF
if "$NGINX" -p "$WORK/bad" -c "$WORK/bad/conf/bad.conf" -t > "$out/bad" 2>&1; then
	note "nginx -t accepted an ajp_pass to a host that does not exist"
elif grep -q 'no-such-host-for-ajp.invalid' "$out/bad"; then
	pass "nginx -t refuses an unresolvable backend and names it"
else
	note "nginx -t failed without naming the backend: $(cat "$out/bad")"
fi

# The backend gives up after part of a response it announced as longer.
# The client has to be able to tell: the connection ends short of the
# Content-Length instead of the response looking complete.
request "$P_ABORT" /abort.jsp
len=$(wc -c < "$out/body" | tr -d ' ')
if [ "$rc" = 18 ] && [ "$len" -lt 1000000 ] &&
	grep -q 'upstream prematurely closed connection' "$NG/logs/broken.log"
then
	pass "a response the backend abandoned ends short ($len bytes, curl $rc)"
else
	note "abandoned response: status $code, curl $rc, $len bytes"
fi
request "$P_ABORT" /hello.txt
[ "$code" = 200 ] || note "after the abandoned response: status $code"

# A request held inside Tomcat must not hold anything else: with one
# worker, a blocked event loop would keep /fast from answering.
release() {
	touch "$WORK/gate/release-$1"
}
entered() {
	[ -e "$WORK/gate/entered-$1" ]
}

curl -sS --max-time 60 -o "$out/slow" -w '%{http_code}' \
	"http://127.0.0.1:$P_PLAIN/gate.jsp?tag=slow" > "$out/slow.code" 2>&1 &
slow=$!
if wait_for 30 entered slow; then
	request "$P_PLAIN" /fast --max-time 5
	if [ "$code" = 200 ] && kill -0 "$slow" 2> /dev/null; then
		pass "nginx answers while a backend request is held"
	else
		note "/fast while a backend request was held: status $code, curl $rc"
	fi
else
	note "the held request never reached Tomcat"
fi
release slow
wait "$slow" || :
if [ "$(cat "$out/slow.code")" = 200 ] && [ "$(cat "$out/slow")" = "released slow" ]; then
	pass "the held request completes once released"
else
	note "held request: $(cat "$out/slow.code") $(cat "$out/slow")"
fi

# A reload while a request is inside Tomcat: the new configuration takes
# over, the old worker finishes that request, and then it goes away.
workers() {
	ps -o pid= --ppid "$(cat "$NG/logs/nginx.pid")" | tr -d ' '
}
generation() {
	[ "$(curl -s --max-time 5 "http://127.0.0.1:$P_PLAIN/generation")" = "generation $1" ]
}

old=$(workers)
curl -sS --max-time 60 -o "$out/held" -w '%{http_code}' \
	"http://127.0.0.1:$P_PLAIN/gate.jsp?tag=reload" > "$out/held.code" 2>&1 &
held=$!
if wait_for 30 entered reload; then
	write_conf 2
	"$NGINX" -p "$NG" -c "$NG/conf/nginx.conf" -s reload
	if wait_for 60 generation 2; then
		pass "the reload took effect while a request was held"
	else
		note "the reload did not take effect"
	fi
	if kill -0 "$held" 2> /dev/null && kill -0 "$old" 2> /dev/null; then
		pass "the old worker stays for the request it is serving"
	else
		note "the held request or its worker did not survive the reload"
	fi
else
	note "the request to be held over the reload never reached Tomcat"
fi
release reload
wait "$held" || :
if [ "$(cat "$out/held.code")" = 200 ] && [ "$(cat "$out/held")" = "released reload" ]; then
	pass "the request held over the reload completes"
else
	note "request over the reload: $(cat "$out/held.code") $(cat "$out/held")"
fi
gone() {
	! kill -0 "$old" 2> /dev/null
}
if wait_for 60 gone; then
	pass "the old worker exits once its request is done"
else
	note "the old worker $old is still there"
fi
request "$P_KA" /echo.jsp
[ "$code" = 200 ] || note "keepalive after the reload: status $code"

# --- done ---------------------------------------------------------------

"$NGINX" -p "$NG" -c "$NG/conf/nginx.conf" -s quit
# a wrapper writes its findings when nginx is gone, so wait for that
wait "$nginx_pid" || :
nginx_pid=

if grep -E '\[(alert|crit|emerg)\]|signal [0-9]+ .*exited on signal' \
	"$NG/logs/error.log" "$NG/logs/clean.log" "$NG/logs/broken.log" \
	"$NG/logs/refused.log"
then
	note "nginx logged the lines above"
fi

if [ "$fail" -ne 0 ]; then
	echo "--- nginx error.log ---" >&2
	tail -40 "$NG/logs/error.log" >&2
	echo "--- Tomcat ---" >&2
	tail -40 "$WORK/catalina.out" >&2
	exit 1
fi
echo "all checks passed"
