# Changelog

## 0.3.3 (2026-12-22)

### Added

- `ci/tomcat.sh` and the Tomcat workflow: requests through the module to a
  real Apache Tomcat, the release pinned in `.github/versions.env` and
  checked against Apache's SHA-512, statically and dynamically, and under
  the sanitizers and valgrind as well. Request bodies and responses over
  many AJP packets compared by digest, kept connections told apart by
  Tomcat's own connection identifier, the secret, a response the backend
  abandons halfway, a slow backend next to an endpoint that has to keep
  answering, a reload with a request in flight, and a backend that does
  not speak AJP. Until now no test reached the protocol code at all. It
  found the four defects of the module under Fixed.

### Fixed

- CI: the Test::Nginx cache is now keyed by the Perl build, not just by
  the runner OS.  When the hosted image moved to Ubuntu 26.04 the cached
  `~/perl5` tree was restored against a new interpreter and every test
  file died before its first assertion with `loadable library and perl
  binaries are mismatched`, taking Build & Test, A/UBSan and Valgrind
  down together.
- A request body of an exact multiple of 8186 bytes, which is what one
  AJP packet carries, had nginx log `zero size buf in output` at alert
  level once Tomcat asked for the rest of it. The buffer that filled the
  last packet stayed at the head of the body with nothing left in it and
  went out as an empty buffer in front of the next packet. Nothing was
  lost on the wire, but an alert is what wakes somebody up. A used-up
  buffer is passed over at once now.
- Ordinary AJP traffic was logged as warnings. Every request whose servlet
  read its body to the end left `ngx_http_upstream_send_request_body: bad
  state(3)` in the error log: Tomcat asks once more after the last byte
  and gets the empty packet that ends a body, which is how the protocol
  works. A packet split over two reads left `move buffer for the ajp
  packet` the same way. Both are debug lines now.
- A chunked request body, or any body with `ajp_pass_request_headers off`,
  cost the kept connection. Tomcat is told no length then and asks for
  every body packet itself, but the module sent the first one unasked, as
  it does for a body of known length, so one empty packet more went out
  than Tomcat had asked for. Tomcat read it as the next request and closed
  the connection, and the next request had to open a new one. The first
  packet goes out unasked only with a `Content-Length` now.
- A backend that does not answer in AJP, such as `ajp_pass` pointed at
  Tomcat's HTTP connector, came back to the client as a 500, an error of
  nginx's own, and `ajp_next_upstream invalid_header` never applied. It
  is a 502 now, as with the proxy module, and the next server is tried
  when the configuration asks for it.
- The authentication type reached the backend one letter short:
  `Authorization: Basic ...` arrived as `Basi` in `getAuthType()`, with
  `tomcatAuthentication="false"` on the connector, which is when Tomcat
  takes it from nginx. The length was the index of the space minus one.
- The JVM route sent to the backend was the value of the wrong header.
  The lookup for `Session-Route` returned the value of the first header
  of the request, `Host` as a rule, whenever a `Session-Route` header was
  there at all, and took any header with the same hash for it. It returns
  the header it found now, and only one of that name.
- A request passed on to the next server lost its body after the first
  packet. The next server got the request and the first 8186 bytes again,
  was then told the body had ended, and answered with a 200 for a body
  cut short. The body is rewound and sent whole now.
- Responses from Tomcat came with the status line `HTTP/1.1 200 200`.
  Tomcat has no reason phrases and sends the status code in their place,
  which the module passed on as the phrase. A phrase that only repeats the
  code is dropped now and nginx writes its own status line, `200 OK`; a
  phrase of the backend's own is still passed on.
- CI: the sanitizer run of `t/` did not see UBSan. Its reports go to
  stderr, which nginx has turned into its error log, and Test::Nginx
  wipes that log before every block, so the findings step read only the
  suite's output and the empty `log_path` directory. The step now has
  Test::Nginx collect every block's error log into `sanlog/`. Without the
  suppression for nginx's own `ngx_sprintf_str` it reports that finding,
  which the run as it was passed over.

## 0.3.2

First release from this repository, carrying on from upstream's v0.3.0. It
continues Vadim Misbakh-Soloviov's derivative of Weibin Yao's module, with
both histories intact; the derivative stopped in August 2021 and the
original in March 2020.

This replaces 0.3.1, whose archive still carried the upstream test tree:
Test::Base, Spiffy and Module::Install, which are Artistic or GPL and not
the two-clause BSD this repository states.

The derivative is the newer of the two despite what the commit counts
suggest: it carries the fix for `space_in_uri`, a field nginx removed,
which the original does not build without.

Both of them left merge conflicts in the sources, the original as plain
markers and the derivative by commenting the markers and one side out.
They are resolved here, see below.

### Added

- Continuous integration against nginx 1.28, 1.30 and 1.31, statically and
  dynamically, with sanitizers, valgrind, CodeQL and a FreeBSD run.
- `t/00-directives.t` for what the directives accept and refuse, and that
  an unreachable backend fails rather than taking the worker down.
- `LICENSE`. The terms were only ever stated in the README; the file now
  carries them, two-clause BSD, with the copyright holders named.

### Fixed

- Three merge conflicts resolved rather than commented out, in
  `ajp_marshal_into_msgb` and in `ngx_http_ajp_merge_loc_conf`, which is
  the request marshaller and the merge function. Each one was decided on
  what the two sides actually differ in: this derivative sends
  `SCRIPT_URL` and compiles the script for it, upstream has neither, and
  the rest was the same code wrapped differently. The dead side and the
  markers are gone.
- `ajp_msg_peek_uint16` read the first byte twice instead of the second:
  the parenthesis sat around `*buf->pos + 1`, so one was added to the
  value of the high byte. Its only caller masks the result with `0xFF00`
  and so never looked at the low byte, which is why nothing failed.

### Changed

- Sources moved to `src/`.
- `config` no longer runs a feature test that tested nothing (`int a;`) in
  order to reach its real work, and the pre-1.9.11 branch is gone.
- The duplicate `README` and `README.wiki` are gone, and the directives
  are documented here instead of in a copy of upstream's reference.
- The commented-out `ajp_param` entry is gone. It named a field the
  configuration structure does not have and a merge function that was
  never written, so the directive could not have worked; the comment only
  made it look as though it might.
- The directive table in the README now states what each directive takes
  as the code enforces it. Four entries said `on | off` because they
  carry `NGX_CONF_FLAG`, which in nginx means one argument and nothing
  about its value: `ajp_cache` takes a zone or `off`, `ajp_cache_key` a
  key, `ajp_hide_header` and `ajp_pass_header` a header name.
  `ajp_pass` was listed with `limit_except`, which it does not have.
