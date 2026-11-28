"""Batch page that isolates each Taffy fixture in its own srcdoc iframe (throwaway)."""
import os, re, sys, json
from pathlib import Path

TAFFY = Path(os.environ.get("TAFFY", Path.home() / "code/repos/rust/taffy"))
out = Path(sys.argv[1])
css = (TAFFY / "scripts/gentest/test_base_style.css").read_text()
helper = (TAFFY / "scripts/gentest/test_helper.js").read_text()
helper = re.sub(r"window\.onload = function \(\) \{.*", "", helper, flags=re.S)

fixtures = {}
for f in sorted((TAFFY / "test_fixtures/grid").glob("*.html")):
    if not f.name.startswith("x"):
        fixtures[f.stem] = re.search(r"<body>(.*)</body>", f.read_text(), re.S).group(1)

head = f"<!doctype html><html><head><meta charset=utf-8><style>{css}</style><script>{helper}</script></head><body class='border-box ltr'>"
page = f"""<!doctype html><meta charset=utf-8><body>
<script>
const FX = {json.dumps(fixtures).replace("</", "<\\/")};
const HEAD = {json.dumps(head).replace("</", "<\\/")};
async function one(name) {{
  const f = document.createElement('iframe');
  f.style.cssText = 'width:800px;height:600px;border:0;position:absolute;left:0;top:0';
  const p = new Promise(r => f.onload = r);
  f.srcdoc = HEAD + FX[name] + '</body></html>';
  document.body.appendChild(f);
  await p;
  await f.contentDocument.fonts.ready;
  let r;
  try {{ r = f.contentWindow.describeElement(f.contentDocument.getElementById('test-root')); }}
  catch (e) {{ r = {{error: String(e)}}; }}
  f.remove();
  return r;
}}
window.onload = async () => {{
  const t0 = performance.now();
  const names = Object.keys(FX), out = {{}};
  const K = 16;                         // fixtures in flight at once
  for (let i = 0; i < names.length; i += K) {{
    const chunk = names.slice(i, i + K);
    const rs = await Promise.all(chunk.map(one));
    chunk.forEach((n, j) => out[n] = rs[j]);
  }}
  const ms = performance.now() - t0;
  await fetch('/result', {{method: 'POST', body: JSON.stringify({{ua: navigator.userAgent, layoutMs: 0, measureMs: ms, out}})}});
}};
</script>"""
out.write_text(page)
print(len(fixtures), "fixtures ->", out)
