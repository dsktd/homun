"""unixhttp: the Unix-socket HTTP server of the ask and haiku services, one JSON POST / per request.

`serve(name, path, max_body, handle)` answers POST / only. HANDLE(raw, tags) gets the body bytes
and returns the reply object (status 200) or raises Reject(status, reason), answered as
{"error": reason}. TAGS is a dict whose "pre" and "post" strings HANDLE may set: they go before
and after "<size>b <status> <ms>ms", the one log line of a request.
"""

import json
import os
import socketserver
import time
from http.server import BaseHTTPRequestHandler
from pathlib import Path


class Reject(Exception):
    def __init__(self, status, reason):
        super().__init__(reason)
        self.status, self.reason = status, reason


class Handler(BaseHTTPRequestHandler):
    timeout = 10  # a caller that sends nothing
    sys_version = ""

    def log_message(self, *_):
        pass

    def address_string(self):
        return "unix"

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        t0, size, status, tags = time.monotonic(), 0, 200, {"pre": "", "post": ""}
        try:
            if self.path != "/":
                raise Reject(404, "the one endpoint is POST /")
            try:
                size = int(self.headers.get("Content-Length", ""))
            except ValueError:
                raise Reject(411, "Content-Length is needed") from None
            if not 0 <= size <= self.server.max_body:
                raise Reject(413, f"request over {self.server.max_body} bytes")
            self.answer(200, self.server.handle(self.rfile.read(size), tags))
        except Reject as no:
            status = no.status
            self.close_connection = True
            self.answer(status, {"error": no.reason})
        finally:
            print(f"{tags['pre']}{size}b {status} {round((time.monotonic() - t0) * 1000)}ms{tags['post']}", flush=True)


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def serve(name, path, max_body, handle):
    """Listen on the socket PATH (owner only) and answer with HANDLE, for ever."""
    path = Path(path)
    path.unlink(missing_ok=True)
    handler = type("Handler", (Handler,), {"server_version": name})
    old = os.umask(0o177)
    try:
        server = Server(str(path), handler)
    finally:
        os.umask(old)
    server.max_body, server.handle = max_body, handle
    print(f"{name}: listening on {path}", flush=True)
    server.serve_forever()
