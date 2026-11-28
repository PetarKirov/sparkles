"""Print computed CSS Grid coordinates from a local headless Firefox."""
import http.server
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


class Handler(http.server.BaseHTTPRequestHandler):
    result = None

    def do_GET(self):
        if self.path != "/":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write((HERE / "css-grid-oracles.html").read_bytes())

    def do_POST(self):
        if self.path != "/result":
            self.send_error(404)
            return
        type(self).result = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    with tempfile.TemporaryDirectory(prefix=".firefox-", dir=HERE) as profile:
        url = f"http://127.0.0.1:{server.server_port}/"
        browser = subprocess.Popen(
            ["firefox", "--headless", "--no-remote", "--profile", profile, url],
            stdout=subprocess.DEVNULL,
        )
        try:
            server.timeout = 1
            for _ in range(20):
                if Handler.result is not None or browser.poll() is not None:
                    break
                server.handle_request()
            if Handler.result is None:
                raise RuntimeError("Firefox did not report grid geometry")
            print(Handler.result.decode())
        finally:
            if browser.poll() is None:
                browser.terminate()
                browser.wait(timeout=10)
