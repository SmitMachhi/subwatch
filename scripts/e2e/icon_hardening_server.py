#!/usr/bin/env python3
"""Local offline HTTP server fixture for icon hardening e2e tests."""

import gzip
import http.server
import json
import os
import struct
import sys
import threading
import zlib


def make_png():
    w, h = 64, 64
    raw = b"".join(b"\x00" + b"\x00\x71\xe3\xff" * w for _ in range(h))

    def chunk(tag, data):
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


PNG = make_png()
SIX_MIB = 6 * 1024 * 1024
BOMB_GZ = gzip.compress(b"\x89PNG\r\n\x1a\n" + b"\x00" * SIX_MIB)
HUGE_CHUNK = b"\x00" * 65536
LOCK = threading.Lock()
MODE, PORT_FILE, LOG_FILE = sys.argv[1], sys.argv[2], sys.argv[3]


def record(path, headers):
    entry = {"path": path, "headers": {k.lower(): v for k, v in headers.items()}}
    with LOCK:
        with open(LOG_FILE, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")


def send_bytes(h, code, ctype, data, extra=None):
    h.send_response(code)
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Length", str(len(data)))
    for k, v in (extra or {}).items():
        h.send_header(k, v)
    h.end_headers()
    try:
        h.wfile.write(data)
    except OSError:
        pass


def html_page(href):
    return f'<!DOCTYPE html><html><head><link rel="icon" type="image/png" href="{href}"></head></html>\n'.encode()


def serve_huge(h):
    h.send_response(200)
    h.send_header("Content-Type", "image/png")
    h.send_header("Content-Length", str(SIX_MIB))
    h.end_headers()
    try:
        head = b"\x89PNG\r\n\x1a\n"
        h.wfile.write(head)
        rem = SIX_MIB - len(head)
        while rem > 0:
            n = min(rem, len(HUGE_CHUNK))
            h.wfile.write(HUGE_CHUNK[:n])
            rem -= n
    except OSError:
        pass


ROUTES = {
    "bomb": ("/bomb.png", lambda h: send_bytes(h, 200, "image/png", BOMB_GZ, {"Content-Encoding": "gzip"})),
    "huge": ("/huge.png", serve_huge),
    "glob": ("/icon[1-3]{a,b}.png", lambda h: send_bytes(h, 200, "image/png", PNG)),
    "site": ("/logo.png", lambda h: send_bytes(h, 200, "image/png", PNG)),
}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        record(self.path, self.headers)
        href, fn = ROUTES[MODE]
        if self.path in ("/", "/index.html"):
            send_bytes(self, 200, "text/html; charset=utf-8", html_page(href))
        elif self.path == href:
            fn(self)
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        pass


def main():
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    srv.daemon_threads = True
    tmp = PORT_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(str(srv.server_address[1]))
    os.replace(tmp, PORT_FILE)
    srv.serve_forever()


if __name__ == "__main__":
    main()
