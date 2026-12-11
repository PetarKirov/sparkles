/**
 * The batch page every engine loads: the fonts as `FontFace`s from the
 * harness's static root, a probe, then every fixture at every width, its
 * lines read from the grapheme rectangles, `POST`ed as one result.
 */
module tlo.page;

import std.array : replace;
import std.process : environment;
import std.json : JSONValue;

import tlo.fixture : Fixture;
import tlo.fonts : cssFamilies, face, faceFiles, stackFor;

/**
 * Each face's probes: a sample of its script, and a lone glyph. The glyph is
 * the calibration of the UI-Q9 oracle's fractional-font tier: an engine
 * whose glyph, alone and as a run of four, does not measure the font's own
 * advance within 1/64 px rounds advances (WebKitGTK snaps them to whole
 * pixels) and does not vote on a fixture set in that face.
 */
immutable string[3][] probeSamples = [
    ["latin", "Hamburgefonstiv AVATAR office 0123", "H"],
    ["hebrew", "שלום עולם בראשית", "ש"],
    ["arabic", "بدأت الرحلة في الصباح", "ا"],
    ["devanagari", "हिन्दी भारत की राजभाषा", "क"],
    ["thai", "ภาษาไทยเป็นภาษา", "ก"],
    ["lao", "ພາສາລາວເປັນພາສາ", "ກ"],
    ["khmer", "ភាសាខ្មែរគឺជាភាសា", "ក"],
    ["cjk-sc", "春天到了，万物复苏。", "H"],
    ["cjk-jp", "吾輩は猫である。「名前」", "H"],
    ["emoji", "🚀🎉🍕👍🏽", "🚀"],
];

/// The page for `fixtures`.
string batchPage(in Fixture[] fixtures)
{
    JSONValue[] fx;
    foreach (f; fixtures)
    {
        JSONValue[] items;
        foreach (it; f.items)
            items ~= JSONValue(["text": JSONValue(it.text), "padding": JSONValue(it.padding)]);
        fx ~= JSONValue([
            "name": JSONValue(f.name),
            "lang": JSONValue(f.lang),
            "text": JSONValue(f.text),
            "family": JSONValue(cssFamilies(stackFor(f.primary))),
            "ws": JSONValue(f.preWrap ? "pre-wrap" : "normal"),
            "wb": JSONValue(f.keepAll ? "keep-all" : "normal"),
            "widths": JSONValue(f.widths),
            "items": JSONValue(items),
        ]);
    }
    JSONValue[] faces;
    foreach (ff; faceFiles)
        faces ~= JSONValue(["family": ff.family, "file": ff.file, "role": ff.role]);
    JSONValue[] probes;
    foreach (p; probeSamples)
        probes ~= JSONValue(["role": p[0], "family": face(p[0]).family, "text": p[1], "glyph": p[2]]);
    // `$TLO_DEBUG` names fixtures whose every grapheme box is reported too;
    // `</` in the data would end the script element.
    const data = JSONValue(["fixtures": JSONValue(fx), "faces": JSONValue(faces), "probes": JSONValue(probes),
        "paddedFamily": JSONValue(cssFamilies(stackFor("latin"))),
        "debug": JSONValue(environment.get("TLO_DEBUG", ""))])
        .toString.replace("</", `<\/`);
    return pageTemplate.replace("%DATA%", data);
}

private enum pageTemplate = `<!doctype html>
<html><head><meta charset="utf-8"><title>text-layout browser oracle</title>
<style>
    html, body { margin: 0; padding: 0; }
    #host { position: relative; }
    .p {
        position: absolute; left: 0; top: 0; padding: 0; margin: 0; border: 0;
        font-size: 16px; line-height: 48px; font-weight: 400; font-style: normal; font-stretch: 100%;
        font-kerning: normal; font-optical-sizing: none; font-variant-ligatures: normal;
        font-synthesis: none; letter-spacing: 0; word-spacing: 0; text-indent: 0;
        overflow-wrap: break-word; hyphens: manual; tab-size: 8; text-align: start;
    }
</style></head>
<body><div id="host"></div>
<script>
const DATA = %DATA%;
const post = (path, body) => fetch(path, { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) });
// A space separator that hangs at a line's end (CSS Text 3 §4.1.3): U+1680,
// U+2000 to U+200A but U+2007, U+205F, U+3000. Where it ends a line, the
// line's content ends where it starts.
const hangs = g => /^[\u1680\u2000-\u2006\u2008-\u200A\u205F\u3000]$/.test(g);
const isWs = g => g === " " || g === "\t" || g === "\n" || g === "\r" || g === "\r\n" || g === "\u200B";
const visible = cp => !(cp === 0x20 || cp === 0x09 || cp === 0x0A || cp === 0x0D || cp === 0x200B || cp === 0xAD);
function visCount(s) { let n = 0; for (const ch of s) if (visible(ch.codePointAt(0))) ++n; return n; }
function cpCount(s) { let n = 0; for (const _ of s) ++n; return n; }

async function loadFonts() {
    const status = {};
    for (const f of DATA.faces) {
        const ff = new FontFace(f.family, "url(/" + f.file + ")", { weight: "400", style: "normal", stretch: "100%" });
        try { await ff.load(); document.fonts.add(ff); status[f.role] = ff.status; }
        catch (e) { status[f.role] = "error: " + e; }
    }
    await document.fonts.ready;
    return status;
}

function probe() {
    const host = document.getElementById("host");
    const box = document.createElement("div");
    box.style.cssText = "width:10px;height:10px;position:absolute";
    host.appendChild(box);
    const r = { dpr: window.devicePixelRatio, box: box.getBoundingClientRect().width, samples: {} };
    box.remove();
    const span = (family, text) => {
        const s = document.createElement("span");
        s.className = "p";
        s.style.whiteSpace = "pre";
        s.style.fontFamily = '"' + family + '"';
        s.textContent = text;
        host.appendChild(s);
        return s;
    };
    r.glyphs = {};
    r.clusters = {};
    for (const p of DATA.probes) {
        const s = span(p.family, p.text);
        r.samples[p.role] = s.getBoundingClientRect().width;
        // Each grapheme's advance, to see which clusters an engine measures differently.
        const rg = document.createRange(), node = s.firstChild, adv = [];
        for (const { segment: g, index } of new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(p.text)) {
            rg.setStart(node, index); rg.setEnd(node, index + g.length);
            adv.push([g, Math.round(rg.getBoundingClientRect().width * 1000) / 1000]);
        }
        r.clusters[p.role] = adv;
        s.remove();
        const one = span(p.family, p.glyph), four = span(p.family, p.glyph.repeat(4));
        r.glyphs[p.role] = [one.getBoundingClientRect().width, four.getBoundingClientRect().width];
        one.remove();
        four.remove();
    }
    // Do spaces at a pre-wrap line's end hang, or count while they fit? A
    // right-aligned line "abc" + spaces, wrapped before a long word: the gap
    // between the "c" and the line's end is what the spaces take.
    r.hang = {};
    for (const n of [3, 40]) {
        const d = document.createElement("div");
        d.className = "p";
        d.style.cssText += ";width:100px;white-space:pre-wrap;text-align:right;font-family:\"TLO Latin\"";
        d.textContent = "abc" + " ".repeat(n) + "x".repeat(30);
        host.appendChild(d);
        const rg = document.createRange();
        rg.setStart(d.firstChild, 2);
        rg.setEnd(d.firstChild, 3);
        r.hang[n] = d.getBoundingClientRect().right - rg.getBoundingClientRect().right;
        d.remove();
    }
    // Does an inline element's padding hang with the space separator that
    // opens it? A right-aligned line "abc " + a span padded 20 px at its
    // start, opening with the separator, wrapped before a long word: where
    // the separator starts against the line's end. 0: the padding counts and
    // the separator hangs; 20: both hang; minus the separator's advance:
    // neither does.
    r.paddedHang = {};
    for (const sep of ["\u3000", "\u2009"]) {
        const d = document.createElement("div");
        d.className = "p";
        d.style.cssText += ";width:100px;text-align:right;font-family:" + DATA.paddedFamily;
        d.append("abc ");
        const s = document.createElement("span");
        s.style.cssText = "padding-inline-start:20px;box-decoration-break:clone;-webkit-box-decoration-break:clone";
        s.textContent = sep + "x".repeat(30);
        d.appendChild(s);
        host.appendChild(d);
        const rg = document.createRange();
        rg.setStart(s.firstChild, 0);
        rg.setEnd(s.firstChild, 1);
        r.paddedHang[sep === "\u3000" ? "U+3000" : "U+2009"] = {
            sepLeft: rg.getBoundingClientRect().left - d.getBoundingClientRect().right,
            sepWidth: rg.getBoundingClientRect().width,
            lines: Math.round(d.getBoundingClientRect().height / 48),
        };
        d.remove();
    }
    return r;
}

function union(rects) {
    let l = Infinity, t = Infinity, r = -Infinity, b = -Infinity;
    for (const x of rects) { l = Math.min(l, x.left); t = Math.min(t, x.top); r = Math.max(r, x.right); b = Math.max(b, x.bottom); }
    return { left: l, top: t, right: r, bottom: b };
}

// One paragraph at one width: its lines, each located by the visible code points before it.
function measure(fx, width, seg) {
    const host = document.getElementById("host");
    const div = document.createElement("div");
    div.className = "p";
    div.lang = fx.lang;
    div.dir = "auto";
    div.style.width = width + "px";
    div.style.fontFamily = fx.family;
    div.style.whiteSpace = fx.ws;
    div.style.wordBreak = fx.wb;
    // The text nodes and where each starts in the paragraph's text: one, or
    // one per item, a padded item's inside a span.
    const nodes = [];
    if (fx.items.length) {
        let at = 0;
        for (const it of fx.items) {
            const t = document.createTextNode(it.text);
            if (it.padding > 0) {
                const s = document.createElement("span");
                s.style.cssText = "padding-inline-start:" + it.padding + "px;box-decoration-break:clone;-webkit-box-decoration-break:clone";
                s.appendChild(t);
                div.appendChild(s);
            } else
                div.appendChild(t);
            nodes.push({ node: t, start: at, end: at + it.text.length });
            at += it.text.length;
        }
    } else {
        div.textContent = fx.text;
        nodes.push({ node: div.firstChild, start: 0, end: fx.text.length });
    }
    host.appendChild(div);
    // A position in the text as a (node, offset): a start in the node it
    // starts, an end in the node it ends.
    const locate = (i, end) => {
        const n = nodes.find(n => end ? n.start < i && i <= n.end : n.start <= i && i < n.end) || nodes[nodes.length - 1];
        return [n.node, i - n.start];
    };
    const content = div.getBoundingClientRect();
    const range = document.createRange();
    // Every line box is exactly one line-height (48 px) tall: one inline box,
    // a fixed line-height. A grapheme's line is the band its centre falls in.
    // White space and graphemes without a box stay on the line they follow;
    // a preserved newline ends its line, and what follows starts the next.
    const LH = 48;
    const band = r => Math.floor(((r.top + r.bottom) / 2 - content.top) / LH);
    const lines = [];
    let cur = null, curIdx = -1, afterNewline = false;
    const open = (index, idx) => {
        cur = { start: index, idx, items: [], forced: false };
        curIdx = idx;
        afterNewline = false;
        lines.push(cur);
    };
    for (const { segment: g, index } of seg.segment(fx.text)) {
        range.setStart(...locate(index, false));
        range.setEnd(...locate(index + g.length, true));
        const rects = [...range.getClientRects()].filter(r => r.height > 0);
        const item = { g, rects, ws: isWs(g), shy: g === "\u00AD" };
        if (fx.ws === "pre-wrap" && (g === "\n" || g === "\r\n")) {
            if (!cur || afterNewline) open(index, curIdx + 1);
            cur.items.push(item);
            cur.forced = true;
            afterNewline = true;
            continue;
        }
        if (item.ws || item.shy || !rects.length) {
            if (!cur || afterNewline) open(index, curIdx + 1);
            cur.items.push(item);
            continue;
        }
        // A range can report a box on the line before as well (Chromium gives the
        // grapheme after a taken soft hyphen the hyphen's box too): the latest wins.
        const idx = Math.max(...rects.map(band));
        if (!cur || afterNewline || idx > curIdx) open(index, Math.max(idx, curIdx + 1));
        cur.items.push(item);
    }
    const out = [];
    for (const ln of lines) {
        let items = ln.items.slice();
        // Trailing white space is left out, and so is a hanging space
        // separator, the line ending where it starts.
        let hungFrom = null;
        while (items.length && (items[items.length - 1].ws || hangs(items[items.length - 1].g))) {
            const it = items.pop();
            const own = it.rects.filter(r => band(r) === ln.idx);
            if (hangs(it.g) && own.length) hungFrom = Math.min(...own.map(r => r.left));
        }
        if (fx.ws !== "pre-wrap") while (items.length && items[0].ws) items.shift();
        const rects = [];
        let shyShown = false;
        for (const it of items)
            for (const r of it.rects)
                if (band(r) === ln.idx && (!it.shy || r.width > 0)) { rects.push(r); if (it.shy) shyShown = true; }
        const u = rects.length ? union(rects) : { left: content.left, right: content.left };
        if (hungFrom !== null && hungFrom - content.left > u.right - content.left) u.right = hungFrom;
        const last = ln.items.length ? ln.items[ln.items.length - 1] : null;
        out.push({
            vis: visCount(fx.text.slice(0, ln.start)),
            cp: cpCount(fx.text.slice(0, ln.start)),
            left: u.left - content.left,
            right: u.right - content.left,
            // A padded paragraph (left to right) measures to its end edge: a
            // line opening with padding starts at the origin, not its first glyph.
            width: fx.items.length ? u.right - content.left : u.right - u.left,
            forced: ln.forced,
            endsShy: !!(last && last.shy) || (items.length > 0 && items[items.length - 1].shy),
            shyShown,
        });
    }
    div.remove();
    const r = { lines: out, height: content.height };
    if (DATA.debug.split(",").includes(fx.name))
        r.graphemes = lines.flatMap(l => l.items.map(it => [l.idx, it.g, ...(it.rects.length ? Object.values(union(it.rects)).map(v => Math.round(v * 100) / 100) : [])]));
    return r;
}

(async () => {
    try {
        const fonts = await loadFonts();
        const pr = probe();
        post("/calibration-tlo", pr);
        const seg = new Intl.Segmenter(undefined, { granularity: "grapheme" });
        const cases = [];
        const t0 = performance.now();
        for (const fx of DATA.fixtures)
            for (const w of fx.widths) {
                try { cases.push(Object.assign({ name: fx.name, width: w }, measure(fx, w, seg))); }
                catch (e) { cases.push({ name: fx.name, width: w, error: String(e) }); }
            }
        await post("/result", { ua: navigator.userAgent, fonts, probe: pr, ms: performance.now() - t0, cases });
    } catch (e) {
        await post("/result", { ua: navigator.userAgent, error: String(e && e.stack || e) });
    }
})();
</script></body></html>
`;
