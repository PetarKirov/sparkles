/**
CSS Grid conformance fixtures: browser-recorded geometry as the oracle.

A fixture is a Taffy-gentest-style HTML document (`#test-root` with inline
styles; text in the Ahem font, every glyph a 10 × 10 px box; `&ZeroWidthSpace;`
a break opportunity). `fixtures/record.py` loads each one into headless Firefox
and records the border box of the root and of every descendant `div`, pre-order,
relative to its parent, into a golden (`schema: sparkles.css-grid-golden/0`:
per fixture the HTML, the engines' votes, a status and an `exact` flag).

This module parses the recorded `html` (a small inline-style subset), builds
the same tree on the core (`Grid` for `display: grid`, a box for a leaf `div`,
`AhemText` for its text), lays it out and compares every rectangle's rounded
edges. Anything outside the subset is *skipped* with a reason, never guessed,
so another corpus (WPT reftests turned into rects, Taffy's own fixtures) plugs
in by producing the same JSON.

Pixels are the unit (`Backend.terminal` geometry, which is integer and
unscaled); exact goldens are compared after rounding edges half up, inexact
ones (fractional px) edge by edge within one unit.
*/
module css_fixtures;

import std.algorithm : canFind, endsWith, startsWith, splitter, map, filter;
import std.array : array, split, replace;
import std.conv : to, ConvException;
import std.format : format;
import std.json;
import std.math : floor;
import std.string : strip, indexOf, toLower;

import uicore;
import fluid;
import grid;

// ── HTML subset ─────────────────────────────────────────────────────────────

final class FxElem
{
    string tag;
    string[string] style;
    FxElem[] kids;
    string text; // concatenated text content of a leaf
}

/// Thrown for anything outside the subset: the fixture is skipped, not failed.
class Unsupported : Exception
{
    this(string m) @safe pure nothrow { super(m); }
}

private string decode(string s) @safe
{
    return s.replace("&ZeroWidthSpace;", "​").replace("&#8203;", "​").replace("&#x200B;", "​")
        .replace("&nbsp;", " ").replace("&amp;", "&");
}

private string[string] parseStyle(string s) @safe
{
    string[string] r;
    foreach (decl; s.splitter(';'))
    {
        const c = decl.indexOf(':');
        if (c < 0)
            continue;
        r[decl[0 .. c].strip.toLower] = decl[c + 1 .. $].strip;
    }
    return r;
}

/// Parses one element starting at `s[i] == '<'`.
private FxElem parseElem(string s, ref size_t i) @safe
{
    assert(s[i] == '<');
    size_t j = i + 1;
    while (j < s.length && s[j] != ' ' && s[j] != '>' && s[j] != '/')
        j++;
    auto e = new FxElem;
    e.tag = s[i + 1 .. j].toLower;
    const close = s.indexOf('>', j);
    const attrs = s[j .. close];
    const st = attrs.indexOf("style=\"");
    if (st >= 0)
    {
        const b = st + 7, en = attrs.indexOf('"', b);
        e.style = parseStyle(attrs[b .. en]);
    }
    i = close + 1;
    if (attrs.endsWith("/") || e.tag == "br" || e.tag == "wbr" || e.tag == "img")
        return e;
    for (;;)
    {
        if (i >= s.length)
            throw new Unsupported("unterminated <" ~ e.tag ~ ">");
        if (s[i .. $].startsWith("</"))
        {
            i = s.indexOf('>', i) + 1;
            return e;
        }
        if (s[i] == '<')
        {
            e.kids ~= parseElem(s, i);
            continue;
        }
        const n = s.indexOf('<', i);
        e.text ~= decode(s[i .. n]);
        i = n;
    }
}

FxElem parseHtml(string html) @safe
{
    size_t i = html.indexOf("<div");
    if (i == size_t.max)
        throw new Unsupported("no root div");
    return parseElem(html, i);
}

// ── CSS values ──────────────────────────────────────────────────────────────

private int px(string v) @safe
{
    v = v.strip;
    if (v == "0")
        return 0;
    if (!v.endsWith("px"))
        throw new Unsupported("length " ~ v);
    const d = v[0 .. $ - 2].to!double;
    if (d != floor(d))
        return toLu(d) / lu == d ? cast(int) d : throw new Unsupported("fractional length " ~ v);
    return cast(int) d;
}

private int px64(string v) @safe
{
    v = v.strip;
    if (v == "0")
        return 0;
    if (!v.endsWith("px"))
        throw new Unsupported("length " ~ v);
    return toLu(v[0 .. $ - 2].to!double);
}

/// Splits on top-level whitespace (not inside parentheses or brackets).
private string[] tokens(string s) @safe
{
    string[] r;
    int depth;
    size_t start = size_t.max;
    foreach (k, c; s)
    {
        if (c == '(' || c == '[')
            depth++;
        if (c == ')' || c == ']')
            depth--;
        const ws = (c == ' ' || c == '\t' || c == '\n') && depth == 0;
        if (!ws && start == size_t.max)
            start = k;
        if (ws && start != size_t.max)
        {
            r ~= s[start .. k];
            start = size_t.max;
        }
    }
    if (start != size_t.max)
        r ~= s[start .. $];
    return r;
}

private string[] args(string fn) @safe
{
    const o = fn.indexOf('(');
    string[] r;
    int depth;
    size_t start = o + 1;
    foreach (k; o + 1 .. fn.length - 1)
    {
        if (fn[k] == '(')
            depth++;
        if (fn[k] == ')')
            depth--;
        if (fn[k] == ',' && depth == 0)
        {
            r ~= fn[start .. k].strip;
            start = k + 1;
        }
    }
    r ~= fn[start .. $ - 1].strip;
    return r;
}

private TrackFn breadth(string v) @safe
{
    v = v.strip;
    if (v == "auto")
        return fnAuto();
    if (v == "min-content")
        return fnMinContent();
    if (v == "max-content")
        return fnMaxContent();
    if (v.endsWith("fr"))
        return fnFr(cast(int) (v[0 .. $ - 2].to!double * 100 + 0.5));
    if (v.endsWith("%"))
    {
        const p = v[0 .. $ - 1].to!double;
        if (p != floor(p))
            throw new Unsupported("fractional percent " ~ v);
        return fnPct(cast(int) p);
    }
    return fnLen(Len.px64(px64(v)));
}

private Track track(string v) @safe
{
    if (v.startsWith("minmax("))
    {
        const a = args(v);
        return minmax(breadth(a[0]), breadth(a[1]));
    }
    if (v.startsWith("fit-content("))
        return Track(fnAuto(), TrackFn(TF.fitContent, Len.px64(px64(args(v)[0]))));
    const b = breadth(v);
    if (b.kind == TF.flex)
        return Track(fnAuto(), b);
    return Track(b, b);
}

/// One axis' template: tracks, the auto-repeat, line names (unsupported yet).
private struct AxisTemplate
{
    immutable(Track)[] tracks;
    AutoRepeat rep;
    bool subgrid, none = true;
    immutable(string)[][] names; // names[k]: the names of line k (0-based)
    bool hasNames;
}

private AxisTemplate parseTemplate(string v) @safe
{
    AxisTemplate t;
    v = v.strip;
    if (v == "none" || v.length == 0)
        return t;
    t.none = false;
    auto toks = tokens(v);
    if (toks.length && toks[0] == "subgrid")
    {
        t.subgrid = true;
        foreach (tk; toks[1 .. $])
            if (tk.startsWith("["))
                t.hasNames = true;
        return t;
    }
    Track[] list;
    immutable(string)[][] names;
    void nameAt(size_t line, string tk)
    {
        while (names.length <= line)
            names ~= cast(immutable(string)[]) null;
        names[line] ~= tk[1 .. $ - 1].split.idup;
        t.hasNames = true;
    }
    foreach (tk; toks)
    {
        if (tk.startsWith("["))
        {
            nameAt(list.length, tk);
            continue;
        }
        if (tk.startsWith("repeat("))
        {
            const a = args(tk);
            auto inner = tokens(a[1]).filter!(x => !x.startsWith("[")).map!(x => track(x)).array;
            if (tokens(a[1]).canFind!(x => x.startsWith("[")))
                t.hasNames = true;
            if (a[0] == "auto-fill" || a[0] == "auto-fit")
            {
                if (t.rep.mode != RepeatMode.none)
                    throw new Unsupported("two auto-repeats");
                t.rep = AutoRepeat(a[0] == "auto-fill" ? RepeatMode.autoFill : RepeatMode.autoFit,
                    cast(uint) list.length, inner.idup);
                continue;
            }
            foreach (_; 0 .. a[0].to!int)
                list ~= inner;
            continue;
        }
        list ~= track(tk);
    }
    t.tracks = list.idup;
    t.names = names;
    return t;
}

private GA selfAlign(string v) @safe
{
    switch (v.strip)
    {
        case "normal", "auto": return GA.normal;
        case "start", "flex-start", "self-start": return GA.start;
        case "end", "flex-end", "self-end": return GA.end;
        case "center": return GA.center;
        case "stretch": return GA.stretch;
        case "baseline", "first baseline": return GA.baseline;
        default: throw new Unsupported("alignment " ~ v);
    }
}

private Content contentAlign(string v, out bool safe) @safe
{
    v = v.strip;
    if (v.startsWith("safe "))
    {
        safe = true;
        v = v[5 .. $];
    }
    else if (v.startsWith("unsafe "))
        v = v[7 .. $];
    switch (v)
    {
        case "normal": return Content.normal;
        case "start", "flex-start": return Content.start;
        case "end", "flex-end": return Content.end;
        case "center": return Content.center;
        case "stretch": return Content.stretch;
        case "space-between": return Content.spaceBetween;
        case "space-around": return Content.spaceAround;
        case "space-evenly": return Content.spaceEvenly;
        default: throw new Unsupported("content alignment " ~ v);
    }
}

/// A placement property's value: `n`, `-n`, `span n`, `auto`, `n / m`, … ; names unsupported.
private void placement(string v, out short start, out short end, out ubyte span) @safe
{
    auto parts = v.split("/");
    if (parts.length > 2)
        throw new Unsupported("placement " ~ v);
    short line(string p, bool isEnd)
    {
        p = p.strip;
        if (p == "auto")
            return 0;
        if (p.startsWith("span"))
        {
            const n = p[4 .. $].strip.to!int;
            if (span && span != n)
                throw new Unsupported("two spans " ~ v);
            span = cast(ubyte) n;
            if (isEnd && parts.length == 2)
                return 0;
            return 0;
        }
        try
            return p.to!short;
        catch (ConvException)
            throw new Unsupported("named line " ~ p);
    }
    start = line(parts[0], false);
    end = parts.length == 2 ? line(parts[1], true) : 0;
}

// ── the core tree built from a fixture ─────────────────────────────────────

/// Text in Ahem: each glyph `glyph` px square, words broken at spaces and
/// zero-width spaces; line height 1 (one glyph); the first baseline 0.8 em.
struct AhemText
{
    immutable(int)[] words; // glyph counts
    immutable(bool)[] spaceBefore; // a collapsible space precedes word i (it takes a glyph's width)
    int glyph = 10;

    private static int lines(in AhemText p, int w) @safe pure nothrow @nogc
    {
        int n = 1, at = -1;
        foreach (i, g; p.words)
        {
            const ww = g * p.glyph;
            const sp = p.spaceBefore[i] ? p.glyph : 0;
            if (at < 0)
                at = ww;
            else if (at + sp + ww <= w)
                at += sp + ww;
            else
            {
                n++;
                at = ww;
            }
        }
        return n;
    }

    static Measured measure(in AhemText p, Constraints c, scope const(Child)[] kids) @safe pure nothrow @nogc
    {
        if (p.words.length == 0)
            return Measured(0, 0, -1);
        const maxC = maxContent(p);
        const w = c.boundedW && c.maxW < maxC ? c.maxW : maxC;
        return Measured(w, lines(p, w) * p.glyph, p.glyph * 8 / 10);
    }

    private static int maxContent(in AhemText p) @safe pure nothrow @nogc
    {
        int s;
        foreach (i, g; p.words)
            s += g * p.glyph + (i && p.spaceBefore[i] ? p.glyph : 0);
        return s;
    }

    static int intrinsic(in AhemText p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        if (which == Intrinsic.maxContent)
            return maxContent(p);
        int m;
        foreach (g; p.words)
            if (g * p.glyph > m)
                m = g * p.glyph;
        return m;
    }

    static void arrange(in AhemText p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc {}
}

/// What one fixture element becomes.
final class FxD
{
    Lay lay;
    Scroll scroll;
    LayoutData data;
    ubyte border;
    bool isGrid;
    Grid grid;
    bool hasText;
    AhemText text;
    FxD[] kids;
}

private Sizing sizing(string v) @safe
{
    v = v.strip;
    if (v == "auto")
        return Sizing.fit;
    if (v == "max-content" || v == "fit-content")
        return Sizing.fit;
    if (v.endsWith("%"))
        return Sizing.percent(v[0 .. $ - 1].to!int);
    return Sizing.fixed(px(v));
}

private Pad padding(string[string] st) @safe
{
    int[4] p; // t r b l
    if (auto v = "padding" in st)
    {
        auto t = tokens(*v);
        const n = t.length;
        int at(size_t i) => px(t[i]);
        p = n == 1 ? [at(0), at(0), at(0), at(0)] : n == 2 ? [at(0), at(1), at(0), at(1)]
            : n == 3 ? [at(0), at(1), at(2), at(1)] : [at(0), at(1), at(2), at(3)];
    }
    static immutable string[4] side = ["top", "right", "bottom", "left"];
    foreach (i, s; side)
        if (auto v = ("padding-" ~ s) in st)
            p[i] = px(*v);
    foreach (v; p)
        if (v < 0 || v > 255)
            throw new Unsupported("padding beyond 255");
    return Pad(cast(ubyte) p[3], cast(ubyte) p[0], cast(ubyte) p[1], cast(ubyte) p[2]);
}

private immutable string[] supportedProps = [
    "display", "width", "height", "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
    "grid-template-columns", "grid-template-rows", "grid-template", "grid-template-areas", "grid-auto-columns",
    "grid-auto-rows", "grid-auto-flow", "gap", "column-gap", "row-gap", "grid-column", "grid-row", "grid-area",
    "grid-column-start", "grid-column-end", "grid-row-start", "grid-row-end", "justify-items", "align-items",
    "justify-self", "align-self", "justify-content", "align-content", "direction", "font-size", "overflow",
    "position", "box-sizing", "border", "border-width",
    // paint only: no effect on geometry
    "background", "background-color", "border-color", "border-style", "color", "z-index", "visibility",
];

FxD lower(FxElem e, bool root, int fontPx = 10) @safe
{
    auto d = new FxD;
    foreach (k, v; e.style)
        if (!supportedProps.canFind(k))
            throw new Unsupported("property " ~ k);
    if (auto v = "position" in e.style)
        if (*v != "relative" && !root)
            throw new Unsupported("position " ~ *v);
    if (auto v = "box-sizing" in e.style)
        if (*v != "border-box")
            throw new Unsupported("box-sizing " ~ *v);
    if (auto v = "font-size" in e.style)
        fontPx = px(*v);
    const display = e.style.get("display", "flex");
    d.isGrid = display == "grid";
    if (!d.isGrid && display != "flex" && display != "block")
        throw new Unsupported("display " ~ display);
    if (auto v = "width" in e.style)
        d.lay.w = sizing(*v);
    if (auto v = "height" in e.style)
        d.lay.h = sizing(*v);
    d.lay.pad = padding(e.style);
    foreach (prop; ["border", "border-width"])
        if (auto v = prop in e.style)
        {
            auto t = tokens(*v);
            int bw = -1;
            foreach (tk; t)
                if (tk.endsWith("px") || tk == "0")
                {
                    if (bw >= 0 && px(tk) != bw)
                        throw new Unsupported("per-side border widths");
                    bw = px(tk);
                }
            if (bw > 255)
                throw new Unsupported("border beyond 255");
            if (bw >= 0)
                d.border = cast(ubyte) bw;
        }
    if (auto v = "overflow" in e.style)
    {
        if (*v == "visible")
        {
        }
        else if (*v == "hidden" || *v == "clip")
            d.scroll = Scroll(x: true, y: true);
        else
            throw new Unsupported("overflow " ~ *v ~ " (scrollbar gutters)");
    }
    // placement in the parent grid
    short cs, ce, rs, re;
    ubyte csp, rsp;
    bool isArea;
    int areaHash;
    GA js, as;
    if (auto v = "grid-area" in e.style)
    {
        auto parts = (*v).split("/");
        if (parts.length == 1 && !parts[0].strip.to!string.canFind!(c => c >= '0' && c <= '9' || c == '-'))
        {
            isArea = true;
            d.data = area(parts[0].strip);
        }
        else
        {
            while (parts.length < 4)
                parts ~= parts.length == 1 ? parts[0] : parts.length == 2 ? parts[0] : parts[1];
            // grid-area: row-start / column-start / row-end / column-end
            placement(parts[0] ~ "/" ~ parts[2], rs, re, rsp);
            placement(parts[1] ~ "/" ~ parts[3], cs, ce, csp);
        }
    }
    if (auto v = "grid-column" in e.style)
        placement(*v, cs, ce, csp);
    if (auto v = "grid-row" in e.style)
        placement(*v, rs, re, rsp);
    if (auto v = "grid-column-start" in e.style) { short x; ubyte s; placement(*v, cs, x, s); if (s) csp = s; }
    if (auto v = "grid-column-end" in e.style) { short x; ubyte s; placement(*v, ce, x, s); if (s) csp = s; }
    if (auto v = "grid-row-start" in e.style) { short x; ubyte s; placement(*v, rs, x, s); if (s) rsp = s; }
    if (auto v = "grid-row-end" in e.style) { short x; ubyte s; placement(*v, re, x, s); if (s) rsp = s; }
    if (auto v = "justify-self" in e.style)
        js = selfAlign(*v);
    if (auto v = "align-self" in e.style)
        as = selfAlign(*v);
    if (!isArea)
        d.data = cell(col: cs, row: rs, colSpan: csp, rowSpan: rsp, colEnd: ce, rowEnd: re, justify: js, align_: as);
    else
        d.data = area(e.style["grid-area"].strip, js, as);

    if (d.isGrid)
    {
        Grid g;
        AxisTemplate tc, tr;
        if (auto v = "grid-template" in e.style)
        {
            auto parts = (*v).split("/");
            if (parts.length != 2 || (*v).canFind('"') || (*v).canFind('\''))
                throw new Unsupported("grid-template " ~ *v);
            tr = parseTemplate(parts[0]);
            tc = parseTemplate(parts[1]);
        }
        if (auto v = "grid-template-columns" in e.style)
            tc = parseTemplate(*v);
        if (auto v = "grid-template-rows" in e.style)
            tr = parseTemplate(*v);
        if (tc.hasNames || tr.hasNames)
            throw new Unsupported("named lines");
        g.cols = tc.tracks;
        g.rows = tr.tracks;
        g.colRepeat = tc.rep;
        g.rowRepeat = tr.rep;
        g.subCols = tc.subgrid;
        g.subRows = tr.subgrid;
        if (auto v = "grid-template-areas" in e.style)
        {
            immutable(string)[] rows;
            string s = *v;
            for (;;)
            {
                auto q = s.indexOf('"') >= 0 ? '"' : '\'';
                const a = s.indexOf(q);
                if (a < 0)
                    break;
                const b = s.indexOf(q, a + 1);
                rows ~= s[a + 1 .. b];
                s = s[b + 1 .. $];
            }
            g.areas = rows;
        }
        if (auto v = "grid-auto-columns" in e.style)
        {
            const t = tokens(*v);
            if (t.length != 1)
                throw new Unsupported("multi-track grid-auto-columns");
            g.autoCols = track(t[0]);
        }
        if (auto v = "grid-auto-rows" in e.style)
        {
            const t = tokens(*v);
            if (t.length != 1)
                throw new Unsupported("multi-track grid-auto-rows");
            g.autoRows = track(t[0]);
        }
        if (auto v = "grid-auto-flow" in e.style)
        {
            const f = (*v).strip;
            g.flow = f == "row" ? Flow.row : f == "column" ? Flow.column : f == "row dense" || f == "dense"
                ? Flow.rowDense : f == "column dense" ? Flow.columnDense : throw new Unsupported("flow " ~ f);
        }
        if (auto v = "gap" in e.style)
        {
            const t = tokens(*v);
            g.rowGap = Len.px64(px64(t[0]));
            g.colGap = Len.px64(px64(t.length > 1 ? t[1] : t[0]));
        }
        if (auto v = "column-gap" in e.style)
            g.colGap = Len.px64(px64(*v));
        if (auto v = "row-gap" in e.style)
            g.rowGap = Len.px64(px64(*v));
        if (auto v = "justify-items" in e.style)
            g.justifyItems = selfAlign(*v);
        if (auto v = "align-items" in e.style)
            g.alignItems = selfAlign(*v);
        bool safe;
        if (auto v = "justify-content" in e.style)
        {
            g.justifyContent = contentAlign(*v, safe);
            g.justifySafe = safe;
        }
        if (auto v = "align-content" in e.style)
        {
            g.alignContent = contentAlign(*v, safe);
            g.alignSafe = safe;
        }
        if (auto v = "direction" in e.style)
            g.rtl = *v == "rtl";
        d.grid = g;
        foreach (k; e.kids)
        {
            if (k.tag != "div")
                throw new Unsupported("element " ~ k.tag);
            d.kids ~= lower(k, false, fontPx);
        }
        if (e.text.strip.length)
            throw new Unsupported("text directly in a grid");
        return d;
    }
    if (auto v = "direction" in e.style)
        if (*v != "ltr")
            throw new Unsupported("direction on a non-grid");
    // a leaf: text or nothing
    if (e.kids.length)
        throw new Unsupported("a flex/block container with element children");
    auto words = appender!(int[]);
    bool[] spaces;
    int cur;
    bool pendingSpace, sawAny;
    import std.utf : byDchar;
    foreach (dchar c; e.text.byDchar)
    {
        if (c == ' ' || c == '\n' || c == '\t' || c == '​')
        {
            if (cur)
            {
                words.put(cur);
                spaces ~= pendingSpace && words.data.length > 1;
                cur = 0;
                pendingSpace = false;
            }
            if (c != '​' && sawAny)
                pendingSpace = true;
            continue;
        }
        cur++;
        sawAny = true;
    }
    if (cur)
    {
        words.put(cur);
        spaces ~= pendingSpace && words.data.length > 1;
    }
    if (words.data.length)
    {
        d.hasText = true;
        d.text = AhemText(words.data.idup, spaces.idup, fontPx);
    }
    return d;
}

import std.array : appender;

private Node buildFx(ref Ui ui, const(FxD) d) @safe pure nothrow @nogc
{
    if (d.isGrid)
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, border: d.border, custom: ui.layout(d.grid), children:
            d.kids.toUi(ui).mapByIndex!(k => buildFx(ui, k)));
    if (d.hasText)
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, border: d.border, children:
            ui.box(custom: ui.layout(d.text)));
    return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, border: d.border);
}

/// The rects of the built fixture, pre-order over its elements (the text
/// leaves' inner boxes excluded), relative to the root.
private void collect(ref const Ui ui, Node n, const(FxD) d, Rect origin, ref Rect[] out_) @safe
{
    const r = ui.rectOf(n);
    out_ ~= Rect(r.x - origin.x, r.y - origin.y, r.w, r.h);
    if (!d.isGrid)
        return;
    foreach (i, k; ui.kidsOf(n))
        collect(ui, Node(k), d.kids[i], origin, out_);
}

struct FxResult
{
    enum Status { pass, fail, skip }
    Status status;
    string why;
}

private int roundHalfUp(double v) @safe => cast(int) floor(v + 0.5 + 1e-6);

/// The expected rects, absolute (relative to the root), from a golden's
/// parent-relative `nodes` (pre-order over the same element tree).
private double[4][] absolute(const(FxD) d, const(JSONValue)[] nodes) @trusted
{
    double[4][] out_;
    size_t at;
    double v(const JSONValue x) => x.type == JSONType.integer ? x.integer : x.type == JSONType.uinteger ? x.uinteger : x.floating;
    void walk(const(FxD) n, double px, double py)
    {
        if (at >= nodes.length)
            return;
        const e = nodes[at++].array;
        const x = px + v(e[0]), y = py + v(e[1]);
        out_ ~= [x, y, v(e[2]), v(e[3])];
        if (n.isGrid)
            foreach (k; n.kids)
                walk(k, x, y);
    }
    walk(d, 0, 0);
    return out_;
}

/**
Runs one fixture against its expectation: `expectedAbs` (absolute rects).
An `exact` golden (every engine value an integer) must match exactly; an
inexact one (fractional px: Gecko's 1/60 px app units, Blink's 1/64) may
differ by at most one unit at each edge (the oracle research's §5.5 rule).
*/
FxResult runFixture(string html, double[4][] delegate(const(FxD)) @safe expected, bool exact, Ui* ui) @trusted
{
    FxD d;
    try
        d = lower(parseHtml(html), true);
    catch (Unsupported u)
        return FxResult(FxResult.Status.skip, u.msg);
    catch (ConvException c)
        return FxResult(FxResult.Status.skip, "value: " ~ c.msg);
    try
        return layOutAndCompare(d, expected(d), exact, ui);
    catch (Throwable t) // a crash is a failure of this fixture, not of the corpus
        return FxResult(FxResult.Status.fail, "crash: " ~ t.msg);
}

private FxResult layOutAndCompare(FxD d, double[4][] want, bool exact, Ui* ui) @trusted
{
    enum W = 100_000, H = 100_000;
    ui.reset();
    ui.surface = Surface(W, H, Backend.terminal);
    ui.theme = null;
    const dd = d;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(dir: Dir.stack, w: Sizing.fixed(W), h: Sizing.fixed(H)),
        children: buildFx(*ui, dd)));
    ui.layOut(W, H);
    Rect[] got;
    const root = Node(ui.kidsOf(Node(0))[0]);
    collect(*ui, root, d, ui.rectOf(root), got);
    if (got.length != want.length)
        return FxResult(FxResult.Status.fail, format("%s elements, browser %s", got.length, want.length));
    string diffs;
    foreach (i, g; got)
    {
        const e = want[i];
        bool ok;
        if (exact)
        {
            const x0 = roundHalfUp(e[0]), y0 = roundHalfUp(e[1]);
            ok = g == Rect(x0, y0, roundHalfUp(e[0] + e[2]) - x0, roundHalfUp(e[1] + e[3]) - y0);
        }
        else
        {
            bool near(double a, int b) => a - b <= 1 + 1e-6 && b - a <= 1 + 1e-6;
            ok = near(e[0], g.x) && near(e[1], g.y) && near(e[0] + e[2], g.x + g.w) && near(e[1] + e[3], g.y + g.h);
        }
        if (!ok)
            diffs ~= format(" [%s] got (%s,%s,%s,%s) want (%g,%g,%g,%g)", i, g.x, g.y, g.w, g.h, e[0], e[1], e[2], e[3]);
    }
    return diffs.length ? FxResult(FxResult.Status.fail, diffs) : FxResult(FxResult.Status.pass);
}

/// The corpus directory (beside `src/`).
string fixtureDir() @safe pure nothrow => __FILE_FULL_PATH__[0 .. $ - "src/css_fixtures.d".length] ~ "fixtures/";

/// Runs a golden file (schema `sparkles.css-grid-golden/0`, JSON Lines); `overrides`
/// replaces an expectation where it follows the spec instead of the
/// engines (`{name: {"why", "rects": absolute [[x, y, w, h], …]}}`).
FxResult[string] runCorpus(string file, JSONValue overrides = JSONValue.init) @trusted
{
    import std.file : readText;
    import std.string : lineSplitter;
    auto ui = new Ui;
    FxResult[string] r;
    bool header = true;
    foreach (line; readText(fixtureDir ~ file).lineSplitter)
    {
        if (line.strip.length == 0)
            continue;
        const fx = parseJSON(line);
        if (header) // JSON Lines: a header record, then one record per fixture
        {
            assert(fx["schema"].str == "sparkles.css-grid-golden/0", "unknown golden schema");
            header = false;
            continue;
        }
        const name = fx["name"].str;
        const nodes = fx["expected"]["nodes"].array;
        bool exact = fx["exact"].type == JSONType.true_;
        double[4][] delegate(const(FxD)) @safe expected = (const(FxD) d) @trusted => absolute(d, nodes);
        if (overrides.type == JSONType.object && name in overrides.object)
        {
            double[4][] abs;
            foreach (e; overrides[name]["rects"].array)
            {
                double[4] q;
                foreach (k; 0 .. 4)
                    q[k] = e[k].type == JSONType.integer ? e[k].integer : e[k].floating;
                abs ~= q;
            }
            expected = (const(FxD) d) => abs;
            exact = true;
        }
        r[name] = runFixture(fx["html"].str, expected, exact, ui);
    }
    return r;
}
