"""Records CSS Grid fixture geometry in a local headless Firefox.

Each fixture is a Taffy-gentest-style HTML document (a `#test-root` element
with inline styles, Ahem text, `&ZeroWidthSpace;` breaks). The page gets the
gentest base stylesheet and a measuring script; the script posts the rects of
the root and every descendant `div` (pre-order, relative to the root) and moves
to the next fixture. Output (the oracle research's golden schema, one engine
for now), as JSON Lines: a header {"schema", "engines", "note"}, then per
fixture {"name", "html", "status", "exact", "votes": {engine: {"nodes",
"columns", "rows"}}, "expected": {"nodes"}}.

    python3 -I record.py OUT.jsonl DIR...   # one golden file
    python3 -I record.py OUTDIR DIR...      # shards of at most 450 KB
"""
import http.server
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
BASE_CSS = (HERE / "test_base_style.css").read_text()

MEASURE = """
<script>
window.addEventListener('load', async () => {
    await document.fonts.ready;
    const root = document.getElementById('test-root');
    const els = [root, ...root.querySelectorAll('div')];
    const nodes = els.map(e => {
        const r = e.getBoundingClientRect();
        const p = e === root ? r : e.parentElement.getBoundingClientRect();
        return e === root ? [0, 0, r.width, r.height] : [r.x - p.x, r.y - p.y, r.width, r.height];
    });
    const cs = getComputedStyle(root);
    await fetch('/result', {method: 'POST', body: JSON.stringify({name: NAME, html: root.outerHTML, nodes,
        columns: cs.gridTemplateColumns, rows: cs.gridTemplateRows})});
    location = NEXT;
});
</script>
"""


def main():
    out = Path(sys.argv[1])
    files = []
    for d in sys.argv[2:]:
        files += sorted(Path(d).glob("*.html"))
    results = {}
    allfiles = list(files)

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            m = re.fullmatch(r"/fx/(\d+)", self.path)
            if not m or int(m.group(1)) >= len(files):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"done")
                return
            i = int(m.group(1))
            src = files[i].read_text()
            src = re.sub(r'<script src="[^"]*"></script>', "", src)
            src = re.sub(r'<link rel="stylesheet"[^>]*>', "<style>" + BASE_CSS + "</style>", src)
            script = MEASURE.replace("NAME", json.dumps(files[i].stem)).replace("NEXT", json.dumps(f"/fx/{i + 1}"))
            src = src.replace("</body>", script + "</body>")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(src.encode())

        def do_POST(self):
            r = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            exact = all(float(v).is_integer() for n in r["nodes"] for v in n)
            results[r["name"]] = {"html": r["html"], "status": "single-engine", "exact": exact,
                                    "votes": {"firefox": {"nodes": r["nodes"], "columns": r["columns"], "rows": r["rows"]}},
                                    "expected": {"nodes": r["nodes"]}}
            self.send_response(204)
            self.end_headers()

        def log_message(self, *_):
            pass

    def run():
        with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
            with tempfile.TemporaryDirectory(prefix="ff-") as profile:
                url = f"http://127.0.0.1:{server.server_port}/fx/0"
                browser = subprocess.Popen(["firefox", "--headless", "--no-remote", "--profile", profile, url],
                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    server.timeout = 2
                    idle = 0
                    while any(f.stem not in results for f in files) and idle < 15 and browser.poll() is None:
                        before = len(results)
                        server.handle_request()
                        idle = 0 if len(results) > before else idle + 1
                finally:
                    browser.terminate()
                    browser.wait(timeout=10)
    while True:
        todo = [f for f in files if f.stem not in results]
        if not todo:
            break
        files[:] = todo
        before = len(results)
        run()
        if len(results) == before:
            files[:] = [f for f in todo if f.stem not in results][1:]  # skip a fixture that never reports
            print("no report:", todo[0].stem, file=sys.stderr)
            if not files:
                break
    files[:] = allfiles
    missing = [f.stem for f in files if f.stem not in results]
    if missing:
        print("missing:", missing, file=sys.stderr)
    version = subprocess.run(["firefox", "--version"], capture_output=True, text=True).stdout.strip()
    golden = {"schema": "sparkles.css-grid-golden/0",
                "note": "nodes: border-box [x, y, w, h] of the root (at 0, 0) and every descendant div, pre-order, "
                        "relative to the parent's border box; unrounded px; Ahem 10px text",
                "engines": {"firefox": version}, "fixtures": results}
    # JSON Lines: a header record, then one record per fixture (sorted). Prettier ignores
    # .jsonl and pretty-format-json does not claim it, so the two hooks do not fight over it.
    head = {k: v for k, v in golden.items() if k != "fixtures"}
    records = [json.dumps(dict(results[n], name=n), sort_keys=True) for n in sorted(results)]
    header = json.dumps(head, sort_keys=True)
    if out.suffix == ".jsonl":
        out.write_text("\n".join([header] + records) + "\n")
    else:  # a directory: shards under the repository's 500 KB file limit
        out.mkdir(exist_ok=True)
        for old in out.glob("shard-*.jsonl"):
            old.unlink()
        shard, size, n = [], 0, 0
        for r in records:
            if size + len(r) > 450_000 and shard:
                (out / f"shard-{n:02}.jsonl").write_text("\n".join([header] + shard) + "\n")
                shard, size, n = [], 0, n + 1
            shard.append(r)
            size += len(r) + 1
        (out / f"shard-{n:02}.jsonl").write_text("\n".join([header] + shard) + "\n")
    print(f"recorded {len(results)}/{len(files)}", file=sys.stderr)


main()
