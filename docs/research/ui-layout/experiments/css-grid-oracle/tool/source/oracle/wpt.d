/**
 * Corpora harvested from test suites written for browsers: WPT's
 * `css/css-grid/` and Ladybird's grid layout inputs.
 *
 * A test page is loaded in each engine as it is (its stylesheets, its UA
 * defaults, WPT's Ahem). For each root it holds (the elements its
 * `checkLayout` selector names, else its outermost grid containers), the
 * page resolves the cascade into a fixture tree: every element's matched
 * author declarations (longhands, by specificity and order, `!important`
 * last, the inline style above them), the root's inherited properties, and
 * a viewport wrapper of its parent's size. It also measures the original
 * layout. The tree is then laid out as a fixture in every engine, and a
 * fixture is kept only where that layout equals the original in all three:
 * the translation is checked, never trusted.
 */
module oracle.wpt;

import std.algorithm : any, canFind, endsWith, filter, map, sort, startsWith;
import std.array : array, replace;
import std.file : dirEntries, readText, SpanMode;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, relativePath, stripExtension;
import std.regex : matchAll, regex;
import std.string : indexOf;

import oracle.jsonout : canonical;

/// One test page and what the inventory decided about it.
struct TestPage
{
    string path; /// relative to the suite's root, with a leading `/`
    string kind; /// `checkLayout`, `reftest`, `testharness`, `ladybird`
    string[] selectors; /// the `checkLayout` arguments, if any
    string excluded; /// non-null: why the page is not harvested
}

/// What makes a page dynamic: it changes the DOM or styles after it loads.
private immutable string[] dynamicTokens = [
    ".style.", "classList", "setAttribute", "removeAttribute", "style-change.js", "appendChild",
    "removeChild", "insertBefore", "innerHTML", "outerHTML", "textContent =", "reftest-wait",
    "requestAnimationFrame", "setTimeout", ".remove()", "replaceChildren", "insertAdjacent",
    "cssText", "insertRule", "adoptedStyleSheets", "test_driver", "attachShadow", ".append(",
    ".prepend(", ".before(", ".after(", "document.write", "location.hash", "scrollTo", "scrollTop",
    "scrollLeft", "scrollBy", "focus(",
];

/// The pages under `dir` (a directory of `root`, e.g. `css/css-grid`) and what to do with each.
TestPage[] wptInventory(string root, string dir)
{
    TestPage[] pages;
    auto files = dirEntries(buildPath(root, dir), SpanMode.depth)
        .filter!(e => e.isFile && (e.name.endsWith(".html") || e.name.endsWith(".htm")
            || e.name.endsWith(".xht") || e.name.endsWith(".xhtml")))
        .map!(e => e.name).array;
    sort(files);
    foreach (f; files)
    {
        const rel = "/" ~ relativePath(f, root);
        const base = rel.stripExtension;
        if (base.endsWith("-ref") || base.canFind("-ref-") || rel.canFind("/reference/")
            || rel.canFind("/support/") || rel.canFind("/resources/") || rel.canFind("/crashtests/")
            || base.endsWith("-crash") || rel.canFind("/grid-lanes/") || rel.canFind("/parsing/")
            || rel.canFind("/animation/") || base.endsWith("-manual") || base.endsWith("-print"))
            continue; // not tests of layout: references, support files, crash, parsing, animation, masonry
        TestPage p;
        p.path = rel;
        const text = readText(f);
        foreach (m; matchAll(text, regex(`checkLayout\(\s*["']([^"']+)["']`)))
            if (!p.selectors.canFind(m[1]))
                p.selectors ~= m[1];
        p.kind = p.selectors.length ? "checkLayout" : text.canFind(`rel="match"`) || text.canFind("rel=match")
            || text.canFind(`rel='match'`) ? "reftest" : text.canFind("testharness.js") ? "testharness" : "reftest";
        if (text.canFind("rel=\"mismatch\"") && p.kind == "reftest")
            p.excluded = "a mismatch reftest: it asserts what the layout is not";
        if (auto why = rel in wptExclusions)
            p.excluded = *why;
        foreach (t; dynamicTokens)
            if (p.excluded is null && scriptsOf(text).canFind(t))
                p.excluded = "dynamic: its script changes the page after it loads (`" ~ t ~ "`)";
        pages ~= p;
    }
    return pages;
}

/// Ladybird's layout inputs under `dir` (relative to `root`): all harvested like reftests.
TestPage[] ladybirdInventory(string root, string dir, string only = null)
{
    TestPage[] pages;
    auto files = dirEntries(buildPath(root, dir), SpanMode.depth)
        .filter!(e => e.isFile && e.name.endsWith(".html")).map!(e => e.name).array;
    sort(files);
    foreach (f; files)
    {
        const rel = "/" ~ relativePath(f, root);
        if (only.length && !rel.canFind(only))
            continue;
        TestPage p;
        p.path = rel;
        p.kind = "ladybird";
        const text = readText(f);
        foreach (t; dynamicTokens)
            if (p.excluded is null && scriptsOf(text).canFind(t))
                p.excluded = "dynamic: its script changes the page after it loads (`" ~ t ~ "`)";
        pages ~= p;
    }
    return pages;
}

/// The text of a page's inline scripts (where a mutation would be).
private string scriptsOf(string html)
{
    string s;
    foreach (m; matchAll(html, regex(`<script[^>]*>([\s\S]*?)</script>`)))
        s ~= m[1] ~ "\n";
    return s;
}

/// The harvest page: loads every page of `pages` (by URL) in an iframe, `k` at a time, and `POST`s each
/// one's roots as fixture trees with their original layout.
/// `forceAhem`, when given (an `@font-face` for Ahem), is added to every page with every element's
/// font forced to Ahem: for suites whose tests use the platform's fonts (Ladybird's).
string harvestPage(const(TestPage)[] pages, int k, string forceAhem = null)
{
    import std.conv : to;

    JSONValue list = JSONValue(pages.filter!(p => p.excluded is null)
        .map!(p => JSONValue(["path": JSONValue(p.path), "selectors": JSONValue(p.selectors)])).array);
    return `<!doctype html><html><head><meta charset="utf-8"><title>harvest</title></head><body><script>
const PAGES = ` ~ canonical(list).replace("</", `<\/`) ~ `;
const K = ` ~ k.to!string ~ `;
const FORCE_AHEM = ` ~ canonical(JSONValue(forceAhem.length ? forceAhem ~ " * { font-family: Ahem !important; }" : "")).replace("</", `<\/`) ~ `;
` ~ harvestScript ~ `</script></body></html>
`;
}

private enum harvestScript = `
const SKIP = new Set(['SCRIPT', 'STYLE', 'LINK', 'META', 'TITLE', 'TEMPLATE', 'NOSCRIPT']);
const REPLACED = new Set(['IMG', 'SVG', 'CANVAS', 'VIDEO', 'AUDIO', 'IFRAME', 'OBJECT', 'EMBED', 'INPUT',
    'BUTTON', 'SELECT', 'TEXTAREA', 'MATH', 'PICTURE', 'METER', 'PROGRESS', 'FIELDSET', 'LEGEND', 'DETAILS',
    'SUMMARY', 'DIALOG', 'TABLE', 'TBODY', 'THEAD', 'TFOOT', 'TR', 'TD', 'TH', 'CAPTION', 'COLGROUP', 'COL']);
const INHERITED = ['font-family', 'font-size', 'font-style', 'font-weight', 'font-stretch', 'font-variant',
    'line-height', 'writing-mode', 'direction', 'text-orientation', 'white-space', 'letter-spacing',
    'word-spacing', 'text-align', 'text-transform', 'text-indent', 'visibility', 'word-break',
    'overflow-wrap', 'line-break', 'hyphens', 'tab-size', 'font-kerning', 'font-feature-settings',
    'text-rendering', 'font-synthesis', 'font-optical-sizing', 'font-size-adjust', 'text-align-last',
    'text-justify', 'text-wrap', 'list-style-type', 'list-style-position', 'quotes', 'unicode-bidi'];
const KEEP_ATTRS = ['dir', 'lang', 'xml:lang'];

let DEFAULTS = null;
const TIMES = {};
function defaults(doc) {
    const d = doc.createElement('div');
    doc.documentElement.appendChild(d);
    const cs = doc.defaultView.getComputedStyle(d), r = {};
    for (const p of INHERITED) r[p] = cs.getPropertyValue(p);
    d.remove();
    return r;
}

function specificity(sel) {
    let s = sel.replace(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/g, '');
    s = s.replace(/:where\((?:[^()]|\([^()]*\))*\)/g, '');
    let a = 0, b = 0, c = 0;
    s = s.replace(/\[[^\]]*\]/g, () => { b++; return ''; });
    s = s.replace(/#[\w-]+/g, () => { a++; return ''; });
    s = s.replace(/\.[\w-]+/g, () => { b++; return ''; });
    s = s.replace(/::[\w-]+(\([^)]*\))?/g, () => { c++; return ''; });
    s = s.replace(/:(?!not\(|is\(|has\()[\w-]+(\([^)]*\))?/g, () => { b++; return ''; });
    s = s.replace(/:(not|is|has)\(/g, '(');
    s = s.replace(/(^|[\s>+~(,|])([a-zA-Z][\w-]*)/g, (m, p) => { c++; return p; });
    return a * 1e6 + b * 1e3 + c;
}

function splitList(text) {
    const out = []; let depth = 0, start = 0, q = null;
    for (let i = 0; i < text.length; i++) {
        const ch = text[i];
        if (q) { if (ch === q) q = null; continue; }
        if (ch === '"' || ch === "'") q = ch;
        else if (ch === '(' || ch === '[') depth++;
        else if (ch === ')' || ch === ']') depth--;
        else if (ch === ',' && depth === 0) { out.push(text.slice(start, i).trim()); start = i + 1; }
    }
    out.push(text.slice(start).trim());
    return out;
}

// A selector's pseudo-element, if it ends in one: .a::first-line is {sel: '.a', pseudo: '::first-line'}
// (the legacy :first-line is written ::first-line; .a ::marker is .a * and ::marker). An element
// never matches a pseudo-element selector, so a rule for one has to be kept apart, not matched.
function splitPseudo(sel) {
    let depth = 0, q = null, at = -1;
    for (let i = 0; i < sel.length; i++) {
        const ch = sel[i];
        if (q) { if (ch === q) q = null; continue; }
        if (ch === '"' || ch === "'") q = ch;
        else if (ch === '(' || ch === '[') depth++;
        else if (ch === ')' || ch === ']') depth--;
        else if (depth === 0 && ch === ':' && sel[i + 1] === ':') { at = i; break; }
    }
    let pseudo = null, base = sel;
    if (at >= 0) { pseudo = sel.slice(at).toLowerCase(); base = sel.slice(0, at); }
    else {
        const m = sel.match(/:(first-line|first-letter|before|after)$/i);
        if (m) { pseudo = '::' + m[1].toLowerCase(); base = sel.slice(0, m.index); }
    }
    if (pseudo === null) return {sel, pseudo: null};
    if (base === '' || /[\s>+~]$/.test(base)) base += '*';
    return {sel: base.trim(), pseudo};
}

// Generated content is off in the page and has no element in a fixture (below): rules for these
// pseudo-elements do nothing there, and are not kept.
const NO_CONTENT = new Set(['::before', '::after']);

function styleRules(doc) {
    const out = []; let order = 0;
    const win = doc.defaultView;
    function walk(list) {
        for (const r of list) {
            if (r.type === CSSRule.STYLE_RULE) {
                out.push({parts: splitList(r.selectorText).map(s => ({...splitPseudo(s), spec: specificity(s)})),
                    style: r.style, order: order++});
                if (r.cssRules && r.cssRules.length) return 'nested';
            } else if (r.type === CSSRule.IMPORT_RULE) {
                if (r.styleSheet && (!r.media || !r.media.mediaText || win.matchMedia(r.media.mediaText).matches)) walk(r.styleSheet.cssRules);
            } else if (r.type === CSSRule.MEDIA_RULE) {
                if (win.matchMedia(r.media.mediaText).matches) walk(r.cssRules);
            } else if (r.type === CSSRule.SUPPORTS_RULE) {
                if (CSS.supports(r.conditionText)) walk(r.cssRules);
            } else if (r.cssRules && r.type !== CSSRule.KEYFRAMES_RULE && r.type !== CSSRule.FONT_FACE_RULE) {
                return 'at-rule ' + r.cssText.slice(0, 40);
            }
        }
        return null;
    }
    for (const s of doc.styleSheets) {
        let rules;
        try { rules = s.cssRules; } catch (e) { return {error: 'unreadable stylesheet ' + s.href}; }
        if (s.media && s.media.mediaText && !win.matchMedia(s.media.mediaText).matches) continue;
        const bad = walk(rules);
        if (bad) return {error: 'unsupported CSS: ' + bad};
    }
    return {rules: out};
}

// The element's cascaded author declarations, longhand by longhand.
function cascade(el, rules, problems, pseudo = null) {
    const matched = [];
    for (const r of rules) {
        let best = -1;
        for (const p of r.parts) {
            if (p.pseudo !== pseudo) continue;
            let m = false;
            try { m = el.matches(p.sel); } catch (e) { m = false; }
            if (m && p.spec > best) best = p.spec;
        }
        if (best >= 0) matched.push({spec: best, order: r.order, style: r.style});
    }
    matched.sort((x, y) => x.spec - y.spec || x.order - y.order);
    const normal = new Map(), important = new Map();
    const take = (st) => {
        for (let i = 0; i < st.length; i++) {
            const p = st[i];
            let v = st.getPropertyValue(p);
            if (p.startsWith('--')) continue;
            if (v === '' || v.includes('var(')) {
                problems.add('custom properties (var())');
                v = el.ownerDocument.defaultView.getComputedStyle(el, pseudo).getPropertyValue(p);
            }
            (st.getPropertyPriority(p) === 'important' ? important : normal).set(p, v);
        }
    };
    for (const m of matched) take(m.style);
    if (pseudo === null) take(el.style);
    for (const [p, v] of important) normal.set(p, v);
    return normal;
}

function harvestRoot(root, rules, win) {
    const problems = new Set();
    const doc = root.ownerDocument;
    const pseudos = [...new Set(rules.flatMap(r => r.parts.map(p => p.pseudo)))]
        .filter(p => p !== null && !NO_CONTENT.has(p)).sort();
    function tree(el, isRoot) {
        const tag = el.tagName.toLowerCase();
        if (REPLACED.has(el.tagName.toUpperCase())) problems.add('replaced, form or table element <' + tag + '>');
        for (const pe of ['::before', '::after', '::marker']) {
            const c = win.getComputedStyle(el, pe).getPropertyValue('content');
            if (pe !== '::marker' && c && c !== 'none' && c !== 'normal') problems.add(pe + ' content');
        }
        const node = {};
        if (tag !== 'div') node.tag = tag;
        const attrs = [];
        if (isRoot) attrs.push(['id', 'test-root']);
        for (const a of el.attributes)
            if (KEEP_ATTRS.includes(a.name) || a.name.startsWith('data-expected-') || a.name.startsWith('data-offset-'))
                attrs.push([a.name, a.value]);
        if (attrs.length) node.attrs = attrs;
        const decls = cascade(el, rules, problems);
        const style = [];
        if (isRoot) {
            const pcs = win.getComputedStyle(el.parentElement);
            for (const p of INHERITED) {
                const v = pcs.getPropertyValue(p);
                if (v !== DEFAULTS[p] && !decls.has(p)) style.push([p, v]);
            }
            for (const [p, v] of decls)
                style.push([p, v === 'inherit' ? pcs.getPropertyValue(p) : v]);
        } else for (const [p, v] of decls) style.push([p, v]);
        if (style.length) node.style = style;
        const pseudo = [];
        for (const pe of pseudos) {
            const pd = cascade(el, rules, problems, pe);
            if (pd.size) pseudo.push([pe, [...pd]]);
        }
        if (pseudo.length) node.pseudo = pseudo;
        const display = win.getComputedStyle(el).display;
        const dropWhite = /grid|flex/.test(display);
        const children = [];
        for (const c of el.childNodes) {
            if (c.nodeType === Node.TEXT_NODE) {
                if (dropWhite && !/\S/.test(c.data)) continue;
                if (c.data.length) children.push(c.data);
            } else if (c.nodeType === Node.ELEMENT_NODE) {
                if (SKIP.has(c.tagName.toUpperCase())) continue;
                children.push(tree(c, false));
            } else if (c.nodeType === Node.CDATA_SECTION_NODE) children.push(c.data);
        }
        // Merge adjacent text runs.
        const merged = [];
        for (const c of children)
            if (typeof c === 'string' && typeof merged[merged.length - 1] === 'string') merged[merged.length - 1] += c;
            else merged.push(c);
        if (merged.length) node.children = merged;
        return node;
    }
    const fixture = tree(root, true);
    // The viewport: the parent's content box, writing mode and direction.
    const parent = root.parentElement;
    const pcs = win.getComputedStyle(parent);
    const pr = parent.getBoundingClientRect();
    const px = (p) => parseFloat(pcs.getPropertyValue(p)) || 0;
    const w = pr.width - px('border-left-width') - px('border-right-width') - px('padding-left') - px('padding-right');
    const h = pr.height - px('border-top-width') - px('border-bottom-width') - px('padding-top') - px('padding-bottom');
    const vstyle = [['display', 'block'], ['position', 'relative'], ['width', w + 'px']];
    const pdecls = cascade(parent, rules, new Set());
    const ph = pdecls.get('height');
    if (ph && ph !== 'auto' || parent === doc.documentElement) vstyle.push(['height', h + 'px']);
    for (const p of ['writing-mode', 'direction'])
        if (pcs.getPropertyValue(p) !== DEFAULTS[p]) vstyle.push([p, pcs.getPropertyValue(p)]);
    const viewport = {attrs: [['class', 'viewport']], style: vstyle};
    // The parent's own pseudo-element rules (a container's ::first-line) reach the root's line too.
    const vpseudo = [];
    for (const pe of pseudos) {
        const pd = cascade(parent, rules, new Set(), pe);
        if (pd.size) vpseudo.push([pe, [...pd]]);
    }
    if (vpseudo.length) viewport.pseudo = vpseudo;
    // WPT's own expectations, checked the way check-layout-th.js does.
    let checks = 0, failed = 0;
    for (const e of [root, ...root.querySelectorAll('*')]) {
        const pairs = [['data-expected-width', e.offsetWidth], ['data-expected-height', e.offsetHeight],
            ['data-offset-x', e.offsetLeft], ['data-offset-y', e.offsetTop]];
        for (const [a, actual] of pairs) {
            const v = e.getAttribute(a);
            if (v === null) continue;
            checks++;
            if (!(Math.abs(actual - Number(v)) < 1)) failed++;
        }
    }
    return {fixture, viewport, problems: [...problems], measured: measureEl(root), checks, failed};
}

const SKIPM = SKIP;
function measureEl(root) {
    const els = [root, ...[...root.querySelectorAll('*')].filter(e => !SKIPM.has(e.tagName.toUpperCase()))];
    const rr = root.getBoundingClientRect();
    const nodes = els.map(e => {
        const r = e.getBoundingClientRect();
        if (e === root) return [0, 0, r.width, r.height];
        const p = e.parentElement.getBoundingClientRect();
        return [r.x - p.x, r.y - p.y, r.width, r.height];
    });
    const cs = root.ownerDocument.defaultView.getComputedStyle(root);
    return {nodes, origin: [rr.x, rr.y], columns: cs.gridTemplateColumns, rows: cs.gridTemplateRows};
}

function roots(doc, selectors) {
    let found = [];
    if (selectors.length) for (const s of selectors) { try { found.push(...doc.querySelectorAll(s)); } catch (e) {} }
    else found = [...doc.body.querySelectorAll('*')].filter(e => /grid/.test(doc.defaultView.getComputedStyle(e).display));
    found = [...new Set(found)];
    // A grid or flex item is laid out by its container: take the container (up to a block-level box)
    // as the root, so the fixture carries the context.
    const win = doc.defaultView;
    found = found.map(e => {
        while (e.parentElement && e.parentElement !== doc.body && e.parentElement !== doc.documentElement
            && /grid|flex|table|contents|inline/.test(win.getComputedStyle(e.parentElement).display)) e = e.parentElement;
        return e;
    });
    found = [...new Set(found)];
    return found.filter(e => !found.some(o => o !== e && o.contains(e)));
}

async function one(page) {
    const f = document.createElement('iframe');
    // No scrollbars: a long test page would get one, of a width that differs by engine (Chromium 15 px,
    // Firefox 12, WebKitGTK overlay), and its content box with it.
    f.setAttribute('scrolling', 'no');
    f.style.cssText = 'width:800px;height:600px;border:0;position:absolute;left:0;top:0';
    const loaded = new Promise(r => f.onload = r);
    f.src = page.path;
    document.body.appendChild(f);
    const stage = {at: 'load', t0: performance.now(), times: {}};
    try {
        TIMES[page.path] = stage.times;
        const r = await Promise.race([work(f, page, loaded, stage),
            new Promise((_, no) => setTimeout(() => no('timeout (10 s) at ' + stage.at), 10000))]);
        stage.times.total = performance.now() - stage.t0;
        return r;
    } catch (e) {
        return {error: String(e)};
    } finally {
        f.remove();
    }
}

async function work(f, page, loaded, stage) {
    {
        await loaded;
        stage.times.load = performance.now() - stage.t0;
        stage.at = 'fonts';
        const doc = f.contentDocument, win = f.contentWindow;
        // Generated content has no element in a fixture tree: turn it off in the page too, so the page
        // the fixture is checked against is the one it can express (WPT's line-name tests label their
        // items with counters). WPT's own checks then run on that page.
        const s = doc.createElement('style');
        s.textContent = '*::before, *::after { content: none !important; }' + (FORCE_AHEM || '');
        (doc.head || doc.documentElement).appendChild(s);
        if (FORCE_AHEM) await doc.fonts.load('10px Ahem');
        await doc.fonts.ready;
        stage.at = 'frame';
        // Not requestAnimationFrame: headless Firefox does not run it in these iframes.
        void doc.documentElement.offsetWidth;
        await new Promise(r => setTimeout(r, 0));
        stage.times.fonts = performance.now() - stage.t0;
        stage.at = 'harvest';
        const sr = styleRules(doc);
        if (sr.error) return {error: sr.error};
        const rs = roots(doc, page.selectors);
        if (!rs.length) return {error: 'no root: ' + (page.selectors.length ? 'the checkLayout selector matches nothing' : 'no grid container')};
        return {roots: rs.map(r => harvestRoot(r, sr.rules, win))};
    }
}

window.onload = async () => {
    const t0 = performance.now();
    // The calibration probe, with WPT's own Ahem.
    const c = document.createElement('iframe');
    const cl = new Promise(r => c.onload = r);
    c.srcdoc = '<!doctype html>' + (FORCE_AHEM ? '<style>' + FORCE_AHEM + '</style>' : '<link rel="stylesheet" href="/fonts/ahem.css">')
        + '<div id="b" style="width: 10px; height: 10px"></div>'
        + '<span id="t" style="font: 10px/1 Ahem">HHHH</span>';
    document.body.appendChild(c);
    await cl;
    await c.contentDocument.fonts.ready;
    const cal = {box: c.contentDocument.getElementById('b').getBoundingClientRect().width,
        text: c.contentDocument.getElementById('t').getBoundingClientRect().width, dpr: window.devicePixelRatio};
    DEFAULTS = defaults(c.contentDocument);
    c.remove();
    await fetch('/calibration', {method: 'POST', body: JSON.stringify(cal)});
    const t1 = performance.now();
    const out = {};
    for (let i = 0; i < PAGES.length; i += K) {
        const chunk = PAGES.slice(i, i + K);
        const rs = await Promise.all(chunk.map(one));
        chunk.forEach((p, j) => out[p.path] = rs[j]);
        const slow = chunk.map(p => [p.path, TIMES[p.path]]).sort((a, b) => (b[1].total || 0) - (a[1].total || 0))[0];
        const errs = [JSON.stringify(slow), 'chunk ms ' + Math.round(performance.now() - t1)].concat(chunk.map((p, j) => rs[j].error ? p.path + ': ' + rs[j].error : null).filter(x => x));
        fetch('/progress', {method: 'POST', body: (i + chunk.length) + '/' + PAGES.length + (errs.length ? ' ' + errs.join('; ') : '')});
    }
    await fetch('/result', {method: 'POST', body: JSON.stringify({ua: navigator.userAgent, calibration: cal,
        timing: {calibrationMs: t1 - t0, measureMs: performance.now() - t1}, fixtures: out})});
};
`;

/// WPT pages left out by hand, and why.
immutable string[string] wptExclusions;

shared static this()
{
    wptExclusions = [
        "/css/css-grid/grid-items/grid-item-auto-repeat-large-gap.html": "Firefox 158 never finishes laying it out "
            ~ "(`repeat(auto-fill, 1px 1px 1px)` beside a 17,895,600 px gap blocks the page, timers included); "
            ~ "it probes the UA-defined limits of css-grid-2 #overlarge-grids, like Taffy's two excluded "
            ~ "`grid_overlarge_auto_repeat_*` fixtures",
    ];
}
