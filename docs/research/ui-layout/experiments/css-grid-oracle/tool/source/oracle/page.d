/**
 * The batch page: every fixture of a corpus in its own `srcdoc` iframe, `K`
 * in flight, after a calibration probe; one `POST` of all the results.
 *
 * Each iframe gets the base stylesheet and the fixture's body, and nothing
 * else: a malformed fixture cannot spill into its neighbours, and Firefox
 * stays linear (one document holding every fixture is quadratic there; the
 * research's §3).
 */
module oracle.page;

import std.array : appender, replace;
import std.json : JSONValue;

import oracle.fixture : renderBody;
import oracle.features : featuresOf;
import oracle.tier : tierOf;
import std.algorithm : canFind, sort, uniq;
import std.array : array;
import oracle.golden : CorpusEntry;
import oracle.jsonout : canonical;

/// The calibration probe: a 10 px box and Ahem "HHHH" (40 px) in the fixtures' own setting.
enum calibrationBody = `<div id="test-root" style="display: block;">`
    ~ `<div id="cal-box" style="width: 10px; height: 10px;"></div>`
    ~ `<span id="cal-text" style="font: 10px/1 Ahem;">HHHH</span></div>`;

/// The per-size probe (oracle.tier): at each font size, Ahem "H" and "HHHH", and one and four 1em inline-block atoms.
string probeBody(const(string)[] sizes)
{
    import std.format : format;

    auto b = appender!string;
    foreach (i, s; sizes)
        b.put(format!(`<div style="display: block; font: %spx/1 Ahem; white-space: nowrap;">`
            ~ `<span id="g1-%d">H</span><span id="g4-%d">HHHH</span>`
            ~ `<span id="a1-%d" style="display: inline-block; width: 1em; height: 1em;"></span>`
            ~ `<span id="a4-%d" style="display: inline-block; width: 4em; height: 1em;"></span></div>`)(s, i, i, i, i));
    return b[];
}

/// The page that lays out `corpus` with `baseCss`, `k` fixtures in flight.
string batchPage(const(CorpusEntry)[] corpus, string baseCss, string uaCss, int k)
{
    JSONValue fx = JSONValue.emptyObject;
    string[] sizes;
    foreach (ref e; corpus)
    {
        // A tier fixture (oracle.tier) also reports its line counts, and its font sizes are probed.
        const t = tierOf(*e.fixture, e.viewport, e.base);
        const tier = t.inTier && !featuresOf(*e.fixture, e.base).canFind("non-ahem-font");
        if (tier)
            sizes ~= t.sizes;
        fx[e.name] = JSONValue([JSONValue(e.base == "ua" ? 1 : 0),
            JSONValue(renderBody(*e.fixture, e.viewport, e.base != "ua")), JSONValue(tier ? 1 : 0)]);
    }
    sort(sizes);
    sizes = sizes.uniq.array;
    // Head 0: Taffy's gentest setting. Head 1 ("ua"): the UA stylesheet and WPT's Ahem, nothing else.
    const head = `<!doctype html><html><head><meta charset="utf-8"><style>` ~ baseCss
        ~ `</style></head><body class="border-box ltr">`;
    const uaHead = `<!doctype html><html><head><meta charset="utf-8"><style>` ~ uaCss ~ `</style></head><body>`;
    // `</` must not appear inside the script: it would close it.
    string js(string s) => canonical(JSONValue(s)).replace("</", `<\/`);
    auto p = appender!string;
    p.put(`<!doctype html><html><head><meta charset="utf-8"><title>css-grid-oracle</title></head><body><script>
const FX = `);
    p.put(canonical(fx).replace("</", `<\/`));
    p.put(";\nconst HEADS = [");
    p.put(js(head));
    p.put(", ");
    p.put(js(uaHead));
    p.put("]");
    p.put(";\nconst CAL = ");
    p.put(js(calibrationBody ~ probeBody(sizes)));
    p.put(";\nconst SIZES = ");
    p.put(canonical(JSONValue(sizes)));
    import std.algorithm : all;

    p.put(";\nconst CAL_HEAD = ");
    p.put(corpus.all!(e => e.base == "ua") ? "1" : "0");
    p.put(";\nconst K = ");
    import std.conv : to;

    p.put(k.to!string);
    p.put(";\n");
    p.put(measureScript);
    p.put("</script></body></html>\n");
    return p[];
}

private enum measureScript = `
const SKIP = new Set(['SCRIPT', 'STYLE', 'LINK', 'META', 'TITLE', 'TEMPLATE', 'NOSCRIPT']);
function elementsOf(root) {
    return [root, ...[...root.querySelectorAll('*')].filter(e => !SKIP.has(e.tagName.toUpperCase()))];
}
function frame(head, body) {
    const f = document.createElement('iframe');
    f.style.cssText = 'width:800px;height:600px;border:0;position:absolute;left:0;top:0';
    const loaded = new Promise(r => f.onload = r);
    f.srcdoc = head + body + '</body></html>';
    document.body.appendChild(f);
    return loaded.then(() => f.contentDocument.fonts.ready).then(() => f);
}
function lineCounts(doc, els) {
    // For every element laying out inline content (text, or inline-level children): how many lines.
    // A line is a run of fragments whose tops are within 1 px of the line's first top.
    const out = [];
    els.forEach((e, i) => {
        const tops = [];
        for (const c of e.childNodes) {
            if (c.nodeType === 3) {
                if (!/\S/.test(c.data)) continue; // U+200B is not \s: a break-only line counts
                const r = doc.createRange();
                r.selectNodeContents(c);
                for (const q of r.getClientRects()) if (q.width > 0 || q.height > 0) tops.push(q.top);
            } else if (c.nodeType === 1 && doc.defaultView.getComputedStyle(c).display.startsWith('inline')) {
                for (const q of c.getClientRects()) tops.push(q.top);
            }
        }
        if (!tops.length) return;
        tops.sort((a, b) => a - b);
        let n = 0, line = -Infinity;
        for (const t of tops) if (t > line + 1) { n++; line = t; }
        out.push([i, n]);
    });
    return out;
}
function measure(doc, tier) {
    const root = doc.getElementById('test-root');
    if (!root) return {error: 'no #test-root'};
    const els = elementsOf(root);
    const rr = root.getBoundingClientRect();
    const nodes = els.map(e => {
        const r = e.getBoundingClientRect();
        if (e === root) return [0, 0, r.width, r.height];
        const p = e.parentElement.getBoundingClientRect();
        return [r.x - p.x, r.y - p.y, r.width, r.height];
    });
    const cs = doc.defaultView.getComputedStyle(root);
    // Taffy's opt-out for fixtures whose resolved track lists are thousands of tracks long.
    const tracks = root.getAttribute('data-test-resolved-track-lists') !== 'false';
    const m = {nodes, origin: [rr.x, rr.y], columns: tracks ? cs.gridTemplateColumns : null,
        rows: tracks ? cs.gridTemplateRows : null};
    if (tier) m.lines = lineCounts(doc, els);
    return m;
}
async function one(name) {
    let f;
    try {
        f = await frame(HEADS[FX[name][0]], FX[name][1]);
        const d = f.contentDocument;
        const first = measure(d, FX[name][2]);
        // Query what describeElement (Taffy's gentest) queries, then measure again: an engine
        // whose layout changes under those queries is unstable on this fixture.
        const root = d.getElementById('test-root');
        if (root) for (const e of [root, ...root.querySelectorAll('*')]) {
            void (e.scrollWidth + e.scrollHeight + e.clientWidth + e.clientHeight + e.offsetWidth);
            d.defaultView.getComputedStyle(e).width;
        }
        // And lay the root out from scratch once more.
        if (root) { const was = root.style.display; root.style.display = 'none'; void root.offsetWidth; root.style.display = was; void root.offsetWidth; }
        const second = measure(d, FX[name][2]);
        if (JSON.stringify(first.nodes) !== JSON.stringify(second.nodes)) second.first = first.nodes;
        return second;
    } catch (e) {
        return {error: String(e)};
    } finally {
        if (f) f.remove();
    }
}
window.onload = async () => {
    const t0 = performance.now();
    const c = await frame(HEADS[CAL_HEAD], CAL);
    const d = c.contentDocument;
    const cal = {
        box: d.getElementById('cal-box').getBoundingClientRect().width,
        text: d.getElementById('cal-text').getBoundingClientRect().width,
        dpr: window.devicePixelRatio,
        sizes: SIZES.map((s, i) => [s, ...['g1-', 'g4-', 'a1-', 'a4-'].map(p => d.getElementById(p + i).getBoundingClientRect().width)]),
    };
    c.remove();
    await fetch('/calibration', {method: 'POST', body: JSON.stringify(cal)});
    const t1 = performance.now();
    const names = Object.keys(FX), out = {};
    for (let i = 0; i < names.length; i += K) {
        const chunk = names.slice(i, i + K);
        const rs = await Promise.all(chunk.map(one));
        chunk.forEach((n, j) => out[n] = rs[j]);
    }
    const t2 = performance.now();
    await fetch('/result', {method: 'POST', body: JSON.stringify({
        ua: navigator.userAgent, calibration: cal,
        timing: {calibrationMs: t1 - t0, measureMs: t2 - t1}, fixtures: out})});
};
`;
