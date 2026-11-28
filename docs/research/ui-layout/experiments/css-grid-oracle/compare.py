"""Compare per-engine batch output with Taffy's Chrome-generated XML goldens (throwaway)."""
import json, os, sys, xml.etree.ElementTree as ET
from pathlib import Path

S = Path(sys.argv[1])
XMLDIR = Path(os.environ.get("TAFFY", Path.home() / "code/repos/rust/taffy")) / "tests/xml/grid"
engines = ["chromium", "firefox", "webkit"]
data = {e: json.loads((S / f"{e}.json").read_text())["out"] for e in engines}


def flat_browser(d, out, path="0"):
    r = d["smartRoundedLayout"]
    out.append((path, 0 if path == "0" else r["x"], 0 if path == "0" else r["y"], r["width"], r["height"]))
    for i, c in enumerate(d["children"]):
        flat_browser(c, out, f"{path}.{i}")
    return out


def flat_xml(n, out, path="0"):
    out.append((path, *(round(float(n.get(k))) for k in ("x", "y", "width", "height"))))
    for i, c in enumerate(n.findall("node")):
        flat_xml(c, out, f"{path}.{i}")
    return out


golden = {}
for f in XMLDIR.glob("*__border_box_ltr.xml"):
    name = f.name.removesuffix("__border_box_ltr.xml")
    golden[name] = flat_xml(ET.parse(f).getroot().find("expectations/node"), [])

names = sorted(data["chromium"])
flat = {e: {n: flat_browser(data[e][n], []) if "error" not in data[e][n] else None for n in names} for e in engines}
flat["taffy-xml(chrome)"] = {n: golden.get(n) for n in names}

def agree(a, b, tol=0):
    if a is None or b is None or len(a) != len(b):
        return False
    return all(abs(p - q) <= tol for x, y in zip(a, b) for p, q in zip(x[1:], y[1:]))

srcs = list(flat)
print("fixtures:", len(names), " nodes:", sum(len(v) for v in flat["chromium"].values() if v))
for tol in (0, 1):
    print(f"\npairwise fixture agreement (|delta| <= {tol}px on every node box):")
    for i, a in enumerate(srcs):
        for b in srcs[i + 1:]:
            k = sum(agree(flat[a][n], flat[b][n], tol) for n in names)
            print(f"  {a:>18} vs {b:<18} {k}/{len(names)}")
all3 = [n for n in names if agree(flat["chromium"][n], flat["firefox"][n]) and agree(flat["chromium"][n], flat["webkit"][n])]
two = [n for n in names if n not in all3 and (agree(flat["chromium"][n], flat["firefox"][n]) or agree(flat["chromium"][n], flat["webkit"][n]) or agree(flat["firefox"][n], flat["webkit"][n]))]
none = [n for n in names if n not in all3 and n not in two]
print(f"\nall three engines agree exactly: {len(all3)}; exactly 2-of-3 majority: {len(two)}; no majority: {len(none)}")
print("no-majority examples:", none[:15])
odd = {e: 0 for e in engines}
for n in two:
    for e in engines:
        others = [o for o in engines if o != e]
        if agree(flat[others[0]][n], flat[others[1]][n]) and not agree(flat[e][n], flat[others[0]][n]):
            odd[e] += 1
print("odd-one-out counts in 2-of-3 cases:", odd)
by_prefix = {}
for n in two + none:
    p = "_".join(n.split("_")[:2])
    by_prefix[p] = by_prefix.get(p, 0) + 1
print("disagreement by prefix:", sorted(by_prefix.items(), key=lambda kv: -kv[1])[:15])
print("\nchromium-156 batch vs taffy xml mismatches:")
for n in names:
    if not agree(flat["chromium"][n], flat["taffy-xml(chrome)"][n]):
        a, b = flat["chromium"][n], flat["taffy-xml(chrome)"][n]
        d = None if a is None or b is None or len(a) != len(b) else next((x, y) for x, y in zip(a, b) if x != y)
        print(" ", n, d)
