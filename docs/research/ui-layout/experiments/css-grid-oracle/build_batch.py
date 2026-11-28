"""Concatenate Taffy grid fixtures into one batch page (throwaway prototype)."""
import os, re, sys, json
from pathlib import Path

TAFFY = Path(os.environ.get("TAFFY", Path.home() / "code/repos/rust/taffy"))
fixdir = TAFFY / "test_fixtures/grid"
limit = int(sys.argv[1]) if len(sys.argv) > 1 else 10**9
out = Path(sys.argv[2])

css = (TAFFY / "scripts/gentest/test_base_style.css").read_text()
css = css.replace("#test-root", "[id^=test-root]")
helper = (TAFFY / "scripts/gentest/test_helper.js").read_text()
helper = helper.replace("function getScrollBarWidth() {", "let __sbw; function getScrollBarWidth() { if (__sbw !== undefined) return __sbw; __sbw = __getScrollBarWidth(); return __sbw; }\nfunction __getScrollBarWidth() {", 1)
helper = helper.replace('e.id !== "test-root"', '!e.id.startsWith("test-root")').replace('ancestor.id !== "test-root"', '!ancestor.id.startsWith("test-root")')
helper = re.sub(r"window\.onload = function \(\) \{.*", "", helper, flags=re.S)

names, bodies = [], []
for f in sorted(fixdir.glob("*.html")):
    if f.name.startswith("x"):
        continue
    if len(names) >= limit:
        break
    html = f.read_text()
    m = re.search(r"<body>(.*)</body>", html, re.S)
    body = m.group(1)
    i = len(names)
    body = body.replace('id="test-root"', f'id="test-root-{i}"', 1)
    names.append(f.stem)
    bodies.append(body)

page = f"""<!doctype html><html><head><meta charset=utf-8><style>{css}</style>
<script>{helper}</script></head><body class="border-box ltr">
{''.join(bodies)}
<script>
const NAMES = {json.dumps(names)};
window.onerror = (m) => fetch('/result', {{method:'POST', body: JSON.stringify({{fatal: String(m)}})}});
window.addEventListener('load', async () => {{
  await document.fonts.ready;
  const t0 = performance.now();
  document.body.offsetHeight;            // force one layout of everything
  const t1 = performance.now();
  const out = {{}};
  NAMES.forEach((n, i) => {{
    try {{ out[n] = describeElement(document.getElementById('test-root-' + i)); }} catch (e) {{ out[n] = {{error: String(e)}}; }}
  }});
  const t2 = performance.now();
  const ua = navigator.userAgent;
  await fetch('/result', {{method: 'POST', body: JSON.stringify({{ua, layoutMs: t1 - t0, measureMs: t2 - t1, out}})}});
}});
</script></body></html>"""
out.write_text(page)
print(len(names), "fixtures ->", out)
