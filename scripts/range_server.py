#!/usr/bin/env python3
"""Tiny test server with HTTP Range support and a per-connection speed cap,
so multi-connection speedup is measurable locally.

Usage: range_server.py <dir> <port> <bytes_per_sec_per_connection>
"""
import hashlib
import os
import re
import sys
import time
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

ROOT, PORT, RATE = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])


class Handler(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def __init__(self, *a, **kw):
        super().__init__(*a, directory=ROOT, **kw)

    def log_message(self, *a):
        pass

    def send_file(self, head):
        path = self.translate_path(self.path)
        if not os.path.isfile(path):
            self.send_error(404)
            return
        size = os.path.getsize(path)
        etag = '"%s"' % hashlib.md5(f"{path}{size}{os.path.getmtime(path)}".encode()).hexdigest()
        start, end, status = 0, size - 1, 200
        m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if m and self.headers.get("If-Range", etag) == etag:
            start = int(m.group(1))
            end = min(int(m.group(2)) if m.group(2) else size - 1, size - 1)
            if start >= size:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            status = 206
        self.send_response(status)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", etag)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Content-Disposition", f'attachment; filename="{os.path.basename(path)}"')
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if head:
            return
        chunk = 16 * 1024
        with open(path, "rb") as f:
            f.seek(start)
            left = end - start + 1
            t0, sent = time.time(), 0
            try:
                while left > 0:
                    data = f.read(min(chunk, left))
                    self.wfile.write(data)
                    left -= len(data)
                    sent += len(data)
                    ahead = sent / RATE - (time.time() - t0)
                    if ahead > 0:
                        time.sleep(ahead)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def do_GET(self):
        self.send_file(False)

    def do_HEAD(self):
        self.send_file(True)


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
