"""The forecast of usage.sqlite (forecast.py) as JSON, for the local readers that poll it.

    serve.py <db> [port]

Binds 127.0.0.1 only and has no page: the charts are Grafana's (the graphs service, Usage folder).
GET /forecast.json computes the forecast, records the resource mode and leaves a copy next to the
database. Its readers are the scheduler, the status and dashboard services and Grafana's `live`
datasource.
"""

import json
import os
import sqlite3
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I does not
import forecast as fc

DB = sys.argv[1]
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8420


def write_atomic(path, body):
    """forecast.json for readers in other containers, which cannot reach this port."""
    tmp = f"{path}.tmp"
    with open(tmp, "wb") as f:
        f.write(body)
    os.replace(tmp, path)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/forecast.json":
            self.send_error(404)
            return
        try:
            body = json.dumps(fc.forecast(DB, persist=True)).encode()
            write_atomic(os.path.join(os.path.dirname(DB), "forecast.json"), body)
        except (sqlite3.Error, OSError, ValueError, KeyError, TypeError) as e:  # keep serving
            self.send_error(500, str(e))
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        sys.stderr.write(f"{self.address_string()} {fmt % args}\n")


if __name__ == "__main__":
    class Server(HTTPServer):
        def handle_error(self, request, client_address):
            # A reader that hangs up mid-reply is not an error worth a traceback
            if not isinstance(sys.exc_info()[1], (BrokenPipeError, ConnectionResetError)):
                super().handle_error(request, client_address)

    Server(("127.0.0.1", PORT), Handler).serve_forever()
