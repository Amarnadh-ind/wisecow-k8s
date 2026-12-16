"""Tiny HTTP server used by the test suite to simulate healthy and unhealthy apps."""
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/healthy":
            self._send(200, b" ____\n< moo >\n ----\n cowsay says hi\n")
        elif self.path == "/error":
            self._send(500, b"internal error\n")
        elif self.path == "/notfound":
            self._send(404, b"not found\n")
        elif self.path == "/slow":
            time.sleep(3)
            self._send(200, b"finally\n")
        elif self.path == "/redirect":
            self.send_response(301)
            self.send_header("Location", "/healthy")
            self.end_headers()
        else:
            self._send(200, b"ok\n")

    def _send(self, code, body):
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # client gave up (e.g. checker timeout) - expected in tests

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 18080
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
