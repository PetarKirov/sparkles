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
import oracle.golden : CorpusEntry;
import oracle.jsonout : canonical;

/// The calibration probe: a 10 px box and Ahem "HHHH" (40 px) in the fixtures' own setting.
enum calibrationBody = `<div id="test-root" style="display: block;">`
    ~ `<div id="cal-box" style="width: 10px; height: 10px;"></div>`
    ~ `<span id="cal-text" style="font: 10px/1 Ahem;">HHHH</span></div>`;

/// The page that lays out `corpus` with `baseCss`, `k` fixtures in flight.
string batchPage(const(CorpusEntry)[] corpus, string baseCss, string uaCss, int k)
{
    JSONValue fx = JSONValue.emptyObject;
    foreach (ref e; corpus)
        fx[e.name] = JSONValue([JSONValue(e.base == "ua" ? 1 : 0),
            JSONValue(renderBody(*e.fixture, e.viewport, e.base != "ua"))]);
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
    p.put(js(calibrationBody));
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
function measure(doc) {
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
    return {nodes, origin: [rr.x, rr.y], columns: tracks ? cs.gridTemplateColumns : null,
        rows: tracks ? cs.gridTemplateRows : null};
}
async function one(name) {
    let f;
    try {
        f = await frame(HEADS[FX[name][0]], FX[name][1]);
        const d = f.contentDocument;
        const first = measure(d);
        // Query what describeElement (Taffy's gentest) queries, then measure again: an engine
        // whose layout changes under those queries is unstable on this fixture.
        const root = d.getElementById('test-root');
        if (root) for (const e of [root, ...root.querySelectorAll('*')]) {
            void (e.scrollWidth + e.scrollHeight + e.clientWidth + e.clientHeight + e.offsetWidth);
            d.defaultView.getComputedStyle(e).width;
        }
        // And lay the root out from scratch once more.
        if (root) { const was = root.style.display; root.style.display = 'none'; void root.offsetWidth; root.style.display = was; void root.offsetWidth; }
        const second = measure(d);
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
