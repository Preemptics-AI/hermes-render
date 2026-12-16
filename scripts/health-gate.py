#!/usr/bin/env python3
"""Public-port health gate.

Render needs one externally-reachable port to run its health check and
port-detection scan against. Everything real (the dashboard, the chat
API) binds 127.0.0.1 only now, reachable solely through the tailnet via
`tailscale serve` (see bootstrap.sh). This gate sits on the public port
instead and forwards nothing except GET /api/status. Any other path or
method gets 403, never touches the real backend.
"""
import http.server
import os
import urllib.request

BACKEND = "http://127.0.0.1:" + os.environ.get("HERMES_DASHBOARD_PORT", "10001")
ALLOWED_PATH = "/api/status"


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != ALLOWED_PATH:
            self.send_response(403)
            self.end_headers()
            return
        try:
            with urllib.request.urlopen(BACKEND + self.path, timeout=5) as resp:
                body = resp.read()
                self.send_response(resp.status)
                self.end_headers()
                self.wfile.write(body)
        except Exception:
            self.send_response(502)
            self.end_headers()

    do_HEAD = do_POST = do_PUT = do_DELETE = do_PATCH = do_GET

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    port = int(os.environ.get("HERMES_PUBLIC_GATE_PORT", "10000"))
    http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
