"""Serve a batch page, launch one browser, collect the POSTed JSON (throwaway)."""
import http.server, subprocess, sys, tempfile, time, os, signal
from pathlib import Path

page = Path(sys.argv[1]).read_bytes()
engine = sys.argv[2]
outp = Path(sys.argv[3])

FF = os.environ.get("FIREFOX", "firefox")
CR = os.environ.get("CHROMIUM", "/nix/store/r0f9i35n3r7rng8162xih4c1dag0s1vw-chromium-156.0.8078.47/bin/chromium")
MB = "/nix/store/mhq9kk703lrphqxjqzphva99f1qa5s0c-webkitgtk-2.54.1+abi=4.1/libexec/webkit2gtk-4.1/MiniBrowser"
XVFB = os.environ.get("XVFB_RUN", "/nix/store/3ma1mzjwmpdbhb0a93gyqjhm46i0dy6x-xvfb-run-1+g87f6705/bin/xvfb-run")


class H(http.server.BaseHTTPRequestHandler):
    result = None
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(page)
    def do_POST(self):
        type(self).result = self.rfile.read(int(self.headers["Content-Length"]))
        self.send_response(204); self.end_headers()
    def log_message(self, *_): pass


with http.server.HTTPServer(("127.0.0.1", 0), H) as srv, tempfile.TemporaryDirectory() as prof:
    url = f"http://127.0.0.1:{srv.server_port}/"
    if engine == "firefox":
        cmd = [FF, "--headless", "--no-remote", "--profile", prof, url]
    elif engine == "chromium":
        cmd = [CR, "--headless", "--no-sandbox", "--disable-gpu", f"--user-data-dir={prof}", url]
    elif engine == "webkit":
        os.environ["XDG_CACHE_HOME"] = prof
        cmd = [XVFB, "-a", "-s", "-screen 0 1280x1024x24 -dpi 96", str(Path(__file__).with_name("mb.sh")), url]
    t0 = time.time()
    b = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    srv.timeout = 0.5
    while H.result is None and time.time() - t0 < 150:
        srv.handle_request()
    wall = time.time() - t0
    os.killpg(b.pid, signal.SIGTERM)
    b.wait(timeout=10)
    if H.result is None:
        sys.exit(f"{engine}: no result")
    outp.write_bytes(H.result)
    print(f"{engine}: wall {wall:.2f}s ->", outp)
