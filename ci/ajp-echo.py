#!/usr/bin/env python3
#
# An AJP backend that answers every request with what the request said.
#
# Tomcat is the backend that matters, but it throws some of what the
# module sends away: since Tomcat 10 the jvm_route attribute is read and
# dropped, so no page can report it.  This listener decodes the forward
# request packet itself and sends back, as text/plain, one line per field
# and attribute, so ci/tomcat.sh can see the bytes the module wrote.
#
# usage: python3 -I ci/ajp-echo.py <port> <ready file>
#
# It listens on 127.0.0.1:<port>, creates <ready file> once it does, and
# serves until it is killed.  One request per connection.

import socket
import socketserver
import struct
import sys

# the request attributes that carry one string; 0x0a is a name and a value,
# 0x0b a number, 0xff the end
ATTRIBUTES = {
    0x01: "context",
    0x02: "servlet-path",
    0x03: "remote-user",
    0x04: "auth-type",
    0x05: "query-string",
    0x06: "jvm-route",
    0x07: "ssl-cert",
    0x08: "ssl-cipher",
    0x09: "ssl-session",
    0x0C: "secret",
    0x0D: "stored-method",
}


class Packet:
    def __init__(self, data):
        self.data = data
        self.pos = 0

    def byte(self):
        b = self.data[self.pos]
        self.pos += 1
        return b

    def int16(self):
        (v,) = struct.unpack_from(">H", self.data, self.pos)
        self.pos += 2
        return v

    def string(self):
        n = self.int16()
        if n == 0xFFFF:
            return None
        s = self.data[self.pos:self.pos + n]
        self.pos += n + 1
        return s.decode("latin-1")


def read_exactly(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def read_packet(conn):
    magic, length = struct.unpack(">HH", read_exactly(conn, 4))
    if magic != 0x1234:
        raise ValueError("bad magic %04x" % magic)
    return read_exactly(conn, length)


def ajp_string(s):
    b = s.encode("latin-1")
    return struct.pack(">H", len(b)) + b + b"\0"


def packet(payload):
    return struct.pack(">BBH", 0x41, 0x42, len(payload)) + payload


def describe(data):
    p = Packet(data)
    lines = []
    if p.byte() != 2:
        raise ValueError("not a forward request")
    lines.append("method-code=%d" % p.byte())
    for name in ("protocol", "uri", "remote-addr", "remote-host",
                 "server-name"):
        lines.append("%s=%s" % (name, p.string()))
    lines.append("server-port=%d" % p.int16())
    lines.append("is-ssl=%d" % p.byte())
    count = p.int16()
    lines.append("headers=%d" % count)
    for _ in range(count):
        if p.data[p.pos] == 0xA0:
            name = "0x%04x" % p.int16()
        else:
            name = p.string()
        lines.append("header %s=%s" % (name, p.string()))
    while True:
        code = p.byte()
        if code == 0xFF:
            break
        if code == 0x0A:
            name = p.string()
            lines.append("attribute %s=%s" % (name, p.string()))
        elif code == 0x0B:
            lines.append("ssl-key-size=%d" % p.int16())
        elif code in ATTRIBUTES:
            lines.append("%s=%s" % (ATTRIBUTES[code], p.string()))
        else:
            raise ValueError("unknown attribute 0x%02x" % code)
    return ("\n".join(lines) + "\n").encode("latin-1")


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        conn = self.request
        try:
            body = describe(read_packet(conn))
        except (EOFError, ValueError, IndexError, struct.error) as e:
            body = ("error=%s\n" % e).encode("latin-1")

        # a phrase of its own, so a test can tell it from nginx's "OK"
        headers = (struct.pack(">BH", 4, 200) + ajp_string("Echoed")
                   + struct.pack(">H", 2)
                   + struct.pack(">H", 0xA001) + ajp_string("text/plain")
                   + struct.pack(">H", 0xA003) + ajp_string(str(len(body))))
        chunk = struct.pack(">BH", 3, len(body)) + body + b"\0"
        end = struct.pack(">BB", 5, 0)
        conn.sendall(packet(headers) + packet(chunk) + packet(end))
        conn.shutdown(socket.SHUT_WR)


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main():
    port = int(sys.argv[1])
    with Server(("127.0.0.1", port), Handler) as server:
        open(sys.argv[2], "w").close()
        server.serve_forever()


if __name__ == "__main__":
    main()
