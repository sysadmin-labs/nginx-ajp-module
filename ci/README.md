# What is here, and what is missing

`build.sh`, `apt-get.sh` and `fetch-verify.sh` are the same in every module
repository here.

**`t/` barely reaches the module.** Every request in the suite goes to a
location with `return 200`, except the one that asks for a 502 from an
unreachable backend. What it measures is the configuration parser.

**`tomcat.sh` is where the protocol runs.** It puts nginx in front of the
Apache Tomcat pinned in `.github/versions.env`, fetched from Apache and
checked against its SHA-512, with the pages in `tomcat/`, and sends every
request over AJP:

- a static file and a page that reports the method, the body length and
  digest, a header and the AJP connection that carried it;
- the status line, which has to be nginx's when Tomcat sends the number
  for a reason phrase, and the backend's when it has a phrase of its own;
- request bodies from 3 bytes to 1 MB, on both sides of every packet
  boundary, from memory, from a file, over a kept connection and chunked;
- responses of 3 MB, through buffers larger than a packet, smaller than
  one and of a size no packet divides, compared by digest;
- that `ajp_keep_conn` with `keepalive` keeps one connection for every
  request, also after a body, and that without it each request has its
  own;
- the secret right in both spellings, wrong and missing;
- the authentication type and the user of Basic credentials, as Tomcat's
  `getAuthType()` and `getRemoteUser()` report them;
- the `Session-Route` header as the JVM route, read off the wire by
  `ajp-echo.py`, a listener that sends back what the module wrote,
  because Tomcat drops that attribute since version 10;
- Tomcat's HTTP connector where the AJP one belongs, alone and with
  `ajp_next_upstream invalid_header` and a backup behind it, which has to
  get the whole body of a request, from memory and from a file;
- a response the backend abandons halfway, which has to end short at the
  client;
- a request held inside Tomcat while `/fast` has to answer, with one
  worker;
- a reload while a request is held: the new configuration answers, the old
  worker finishes the request and then exits;
- and that the well-formed requests leave no warning in the error log.

`tomcat.yml` runs it statically and dynamically; the sanitizer and valgrind
workflows run it as well, which is what has them look at
`src/ngx_http_ajp.c` and `src/ngx_http_ajp_msg.c` at all.

Not covered: TLS between client and nginx (the SSL attributes the module
forwards), the cache directives, `ajp_store`, and a response header packet
that arrives split over two reads.
