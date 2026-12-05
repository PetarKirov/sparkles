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

import std.algorithm : canFind, endsWith, startsWith, splitter, map, filter, any, all;
import std.array : array, split, replace;
import std.conv : to, ConvException;
import std.format : format;
import std.json;
import std.math : floor;
import std.string : strip, indexOf, toLower;

import uicore;
import fluid;
import grid;
import flexbox; // Round 2
import lines : Lines, Piece; // Round 2: line boxes of atoms and Ahem text

// ── HTML subset ─────────────────────────────────────────────────────────────

final class FxElem
{
    string tag;
    string[string] style;
    FxElem[] kids;
    string text; // concatenated text content of a leaf
    /// Round 2: the text before each child and after the last, verbatim (`runs.length == kids.length + 1`)
    string[] runs;
    /// Round 2: an anonymous box the harness made (around inline content beside blocks, or a text run in a
    /// grid or flex container): laid out, not compared
    bool anon;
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
            while (e.runs.length < e.kids.length + 1)
                e.runs ~= "";
            return e;
        }
        if (s[i] == '<')
        {
            while (e.runs.length < e.kids.length + 1)
                e.runs ~= "";
            e.kids ~= parseElem(s, i);
            continue;
        }
        const n = s.indexOf('<', i);
        e.text ~= decode(s[i .. n]);
        while (e.runs.length < e.kids.length + 1)
            e.runs ~= "";
        e.runs[e.kids.length] ~= decode(s[i .. n]);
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

/// Round 2: the harness lays out in layout units of 1/`S` px (the core's `Ui.layoutScale`): fractional
/// positions survive nested layout, and only the edges a test reads are rounded to px (the oracle's §5.5).
/// Round 3: `UIQ9_LAYOUT_SCALE=1` runs the corpora on whole-px node geometry instead (open question 4's
/// measurement: which fixtures integer geometry costs); the gates hold at 64 only.
immutable int S;

shared static this()
{
    import std.process : environment;
    import std.conv : to;
    S = environment.get("UIQ9_LAYOUT_SCALE", "64").to!int;
}

/// A px length in layout units (1/`S` px), rounded to the nearest.
/// Round 2: the current element's font size (layout units), for `em`; `rem` is 16 px.
private int emUnits; // (10 px: set per thread below, `S` being known at run time)
static this() { emUnits = 10 * S; }
/// Round 2: the inherited font's glyph advance, ×10 000 of its size: Ahem's square, or `monospace`'s 0.6021 em
/// (DejaVu Sans Mono, the browsers' monospace here)
private int fontAdvance = 10_000;
/// Round 2: the text is in DejaVu Sans or Serif (a `"ua"` page's default, or named): `line-height: normal`
/// is its ascent and descent, each rounded (0.928 and 0.236 em), as Chromium and Firefox lay it out.
private bool fontProp;
/// Round 2: on a `"ua"` page, no element down to the one being lowered sets `font-size`: it is still the
/// `medium` keyword, which is 13 px in a `monospace` family and 16 px otherwise (every engine's default fixed
/// and proportional sizes; HTML's rendering section leaves them to the UA)
private bool fontMedium;
/// Round 2: `text-orientation: sideways` on the element being lowered or an ancestor.
private bool sidewaysHere;
/// Round 2: `line-height: normal` (its value depends on the font).
private enum int lhNormal = 1_000_000;
/// Round 2: whether the element being lowered is a grid's child (only a grid item can be a subgrid)
private bool parentIsGrid;
/// Round 2: whether the element being lowered sits in block flow (its parent, or the viewport for the root, is a block)
private bool parentIsBlock, rootInBlock;
/// Round 2: the content width (px) of the nearest size container of a fixed width, which `cqi` lengths resolve
/// against; NaN: none (a fluid font size then has no static value)
private double cqiPx = double.nan;

/// Round 2: whether the element being lowered is rtl (`left`/`right` alignment); any element tag in a grid or flex.
private bool alignRtl;
/// Round 2: the nearest transformed ancestor is the nearest positioned one (`position: fixed` lowers)
private bool fixedCbHere;
/// Round 2: the fixture has no base stylesheet (`base: "ua"`: WPT, Ladybird).
private bool uaBase;
private enum anyTag = true; // (a grid or flex item is blockified, whatever its tag)

/// Round 2: `n` `ch` in layout units: the advance of "0" in the element's font (css-values-4 §6.1.1):
/// Ahem's square, DejaVu Sans Mono's 0.6021 em (`monospace`), or DejaVu Sans's (and Serif's) 1303/2048 em.
private double chUnits(double n) @safe
    => n * emUnits * (fontProp ? cast(double) dejaVuAdvance('0') / dejaVuUpm : fontAdvance / 10_000.0);

private int px(string v) @safe
{
    v = v.strip;
    if (v == "0")
        return 0;
    // Round 2: border-width keywords, em, rem, ch
    switch (v)
    {
        case "thin": return 1 * S;
        case "medium": return 3 * S;
        case "thick": return 5 * S;
        default: break;
    }
    if (v.endsWith("rem"))
        return cast(int) floor(v[0 .. $ - 3].to!double * 16 * S + 0.5);
    if (v.endsWith("em"))
        return cast(int) floor(v[0 .. $ - 2].to!double * emUnits + 0.5);
    if (v.endsWith("ch"))
        return cast(int) floor(chUnits(v[0 .. $ - 2].to!double) + 0.5);
    if (!v.endsWith("px"))
        throw new Unsupported("length " ~ v);
    const d = v[0 .. $ - 2].to!double * S;
    return cast(int) floor(d + 0.5);
}

private int px64(string v) @safe
{
    v = v.strip;
    if (v == "0")
        return 0;
    // Round 2: em and rem, as `px` reads them
    if (v.endsWith("rem"))
        return toLu(v[0 .. $ - 3].to!double * 16 * S);
    if (v.endsWith("em"))
        return toLu(v[0 .. $ - 2].to!double * emUnits);
    if (v.endsWith("ch"))
        return toLu(chUnits(v[0 .. $ - 2].to!double));
    if (!v.endsWith("px"))
        throw new Unsupported("length " ~ v);
    return toLu(v[0 .. $ - 2].to!double * S); // ×64 of a layout unit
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
    double cp = void, cl = void;
    if (isCalc(v) && pctCalc(v, cp, cl)) // Round 2: `calc(P% ± Lpx)`
        return fnPctPlus(cast(int) floor(cp * 100 + 0.5), Len.px64(toLu(cl * S)));
    if (v.endsWith("%"))
    {
        return fnPctX100(cast(int) floor(v[0 .. $ - 1].to!double * 100 + 0.5)); // Round 2: fractions too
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
    {
        const a = args(v)[0];
        if (a.endsWith("%")) // Round 2
            return Track(fnAuto(), TrackFn(TF.fitContent, Len.init, cast(int) a[0 .. $ - 1].to!double, true));
        return Track(fnAuto(), TrackFn(TF.fitContent, Len.px64(px64(a))));
    }
    const b = breadth(v);
    if (b.kind == TF.flex)
        return Track(fnAuto(), b);
    return Track(b, b);
}

/// One axis' template: tracks, the auto-repeat, line names (Round 2: per template line).
private struct AxisTemplate
{
    immutable(Track)[] tracks;
    AutoRepeat rep;
    bool subgrid, none = true;
    immutable(string)[][] names; // names[k]: the names of template line k (0-based)
    immutable(string)[][] post;  // Round 2: a subgrid's names after its `repeat(auto-fill, …)`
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
    immutable(string)[][] names;
    void nameAt(size_t line, string tk)
    {
        while (names.length <= line)
            names ~= cast(immutable(string)[]) null;
        names[line] ~= tk[1 .. $ - 1].split.idup;
        t.hasNames = true;
    }
    if (toks.length && toks[0] == "subgrid")
    {
        // Round 2: a subgrid's own line names, from its first line; `repeat(n, [a] [b])` expands
        t.subgrid = true;
        size_t line;
        foreach (tk; toks[1 .. $])
        {
            if (tk.startsWith("[") && t.rep.mode == RepeatMode.autoFill)
                t.post ~= tk[1 .. $ - 1].split.idup;
            else if (tk.startsWith("["))
                nameAt(line++, tk);
            else if (tk.startsWith("repeat("))
            {
                const a = args(tk);
                if (a[0] == "auto-fill") // Round 2: fitted to the span by the grid (`Grid.colRepeat`)
                {
                    immutable(string)[][] unit;
                    foreach (inner; tokens(a[1]))
                        unit ~= inner[1 .. $ - 1].split.idup;
                    t.rep = AutoRepeat(RepeatMode.autoFill, cast(uint) line, null, cast(const(string[])[]) unit);
                    t.hasNames = true;
                    continue;
                }
                foreach (_; 0 .. a[0].to!int)
                    foreach (inner; tokens(a[1]))
                        nameAt(line++, inner);
            }
        }
        t.names = names;
        return t;
    }
    Track[] list;
    bool afterRep;
    foreach (tk; toks)
    {
        if (tk.startsWith("["))
        {
            if (afterRep && list.length == t.rep.at)
            {
                t.rep.after ~= tk[1 .. $ - 1].split.idup;
                t.hasNames = true;
            }
            else
                nameAt(list.length, tk);
            continue;
        }
        if (tk.startsWith("repeat("))
        {
            const a = args(tk);
            Track[] inner;
            immutable(string)[][] innerNames;
            foreach (x; tokens(a[1]))
            {
                if (x.startsWith("["))
                {
                    while (innerNames.length <= inner.length)
                        innerNames ~= cast(immutable(string)[]) null;
                    innerNames[inner.length] ~= x[1 .. $ - 1].split.idup;
                    t.hasNames = true;
                }
                else
                    inner ~= track(x);
            }
            if (a[0] == "auto-fill" || a[0] == "auto-fit")
            {
                if (t.rep.mode != RepeatMode.none)
                    throw new Unsupported("two auto-repeats");
                while (innerNames.length < inner.length + 1)
                    innerNames ~= cast(immutable(string)[]) null;
                t.rep = AutoRepeat(a[0] == "auto-fill" ? RepeatMode.autoFill : RepeatMode.autoFit,
                    cast(uint) list.length, inner.idup, cast(const(string[])[]) innerNames);
                afterRep = true;
                continue;
            }
            foreach (_; 0 .. a[0].to!int)
            {
                foreach (k, tr; inner)
                {
                    if (k < innerNames.length)
                        foreach (nm; innerNames[k])
                            nameAt(list.length, "[" ~ nm ~ "]");
                    list ~= tr;
                }
                if (inner.length < innerNames.length)
                    foreach (nm; innerNames[inner.length])
                        nameAt(list.length, "[" ~ nm ~ "]");
            }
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
    bool safe;
    const a = selfAlign(v, safe);
    if (safe)
        throw new Unsupported("alignment " ~ v);
    return a;
}

/// Round 2: with `safe` / `unsafe`.
private GA selfAlign(string v, out bool safe) @safe
{
    v = v.strip;
    if (v.startsWith("safe "))
    {
        safe = true;
        v = v[5 .. $].strip;
    }
    else if (v.startsWith("unsafe "))
        v = v[7 .. $].strip;
    switch (v)
    {
        case "normal", "auto": return GA.normal;
        case "start", "flex-start": return GA.start;
        case "end", "flex-end": return GA.end;
        case "self-start": return GA.selfStart; // Round 2
        case "self-end": return GA.selfEnd;
        case "center": return GA.center;
        case "stretch": return GA.stretch;
        case "baseline", "first baseline": return GA.baseline;
        case "last baseline": return GA.lastBaseline; // Round 2
        case "left": return alignRtl ? GA.end : GA.start; // Round 2: physical, in the inline axis
        case "right": return alignRtl ? GA.start : GA.end;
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
        case "left": return alignRtl ? Content.end : Content.start; // Round 2
        case "right": return alignRtl ? Content.start : Content.end;
        case "center": return Content.center;
        case "stretch": return Content.stretch;
        case "space-between": return Content.spaceBetween;
        case "space-around": return Content.spaceAround;
        case "space-evenly": return Content.spaceEvenly;
        default: throw new Unsupported("content alignment " ~ v);
    }
}

/// Round 2: one placement value: `auto`, `n`, `name`, `n name`, `span n`, `span name`, `span n name`.
private GridLine gridLine(string p) @safe
{
    p = p.strip;
    GridLine g;
    if (p == "auto")
        return g;
    foreach (tk; p.split)
    {
        if (tk == "span")
            g.span = true;
        else if ((tk[0] >= '0' && tk[0] <= '9') || (tk[0] == '-' && tk.length > 1 && tk[1] >= '0' && tk[1] <= '9'))
            g.n = tk.to!int; // (`-start` is an ident)
        else
            g.name = tk.idup;
    }
    if (g.span && g.n == 0 && g.name is null)
        throw new Unsupported("placement " ~ p);
    return g;
}

private bool isIdent(in GridLine g) @safe pure nothrow @nogc => g.name !is null && g.n == 0 && !g.span;

/// `grid-column`/`grid-row`: `a` or `a / b` (a lone custom ident is also the end).
private void placement(string v, out GridLine start, out GridLine end) @safe
{
    auto parts = v.split("/");
    if (parts.length > 2)
        throw new Unsupported("placement " ~ v);
    start = gridLine(parts[0]);
    end = parts.length == 2 ? gridLine(parts[1]) : isIdent(start) ? start : GridLine.init;
}

// ── the core tree built from a fixture ─────────────────────────────────────

/// Text in Ahem: each glyph `glyph` units square (Round 2: or a fluid `size`), words broken at spaces
/// and zero-width spaces; a line `lh100`% of the glyph (CSS `line-height`, half-leading above);
/// the first baseline 0.8 em below the glyph's top.
struct AhemText
{
    immutable(int)[] words; // glyph counts
    immutable(bool)[] spaceBefore; // a collapsible space precedes word i (it takes a glyph's width)
    int glyph = 10;
    Len size;          // Round 2: a fluid font size (resolved against the basis), when set
    int lh100 = 100;   // Round 2: line-height ×100
    int adv = 10_000;  // Round 2: a glyph's advance, ×10 000 of its size (Ahem: square)

    /// Round 2: proportional text (`dejaVuSans`): each word's advances in font units, and the space's;
    /// empty: every glyph is `adv` wide
    immutable(int)[] units;
    int spaceUnits;

    private static int g(in AhemText p, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
        => p.size.isSet ? roundLu(ctx.resolve64(p.size)) : p.glyph;
    private static int advOf(in AhemText p, int gl) @safe pure nothrow @nogc => cast(int) ((cast(long) gl * p.adv + 5_000) / 10_000);
    /// Round 2: word `i`'s width, and a space's, at glyph size `gl`.
    private static int wordOf(in AhemText p, size_t i, int gl) @safe pure nothrow @nogc
        => p.units.length ? cast(int) ((cast(long) gl * p.units[i] + dejaVuUpm / 2) / dejaVuUpm) : p.words[i] * advOf(p, gl);
    private static int spaceOf(in AhemText p, int gl) @safe pure nothrow @nogc
        => p.units.length ? cast(int) ((cast(long) gl * p.spaceUnits + dejaVuUpm / 2) / dejaVuUpm) : advOf(p, gl);

    private static int lines(in AhemText p, int w, int gl) @safe pure nothrow @nogc
    {
        const aw = spaceOf(p, gl);
        int n = 1, at = -1;
        foreach (i, c; p.words)
        {
            const ww = wordOf(p, i, gl);
            const sp = p.spaceBefore[i] ? aw : 0;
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

    static Measured measure(in AhemText p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        if (p.words.length == 0)
            return Measured(0, 0, -1);
        const gl = g(p, ctx);
        const maxC = maxContent(p, gl);
        const w = c.boundedW && c.maxW < maxC ? c.maxW : maxC;
        const line = p.lh100 >= 0 ? cast(int) (cast(long) gl * p.lh100 / 100) : -p.lh100;
        const n = lines(p, w, gl);
        // Round 2: in vertical-lr the line's over side (where the ascent is) is its block end
        const env = ctx.selfEnv();
        const over = (line - gl) / 2 + gl * 8 / 10;
        const base = env.vertical && !env.vrl ? line - over : over;
        return Measured(w, n * line, base, (n - 1) * line + base);
    }

    private static int maxContent(in AhemText p, int gl) @safe pure nothrow @nogc
    {
        int s;
        foreach (i, c; p.words)
            s += wordOf(p, i, gl) + (i && p.spaceBefore[i] ? spaceOf(p, gl) : 0);
        return s;
    }

    static int intrinsic(in AhemText p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const gl = g(p, ctx);
        if (which == Intrinsic.maxContent)
            return maxContent(p, gl);
        int m;
        foreach (i; 0 .. p.words.length)
            if (wordOf(p, i, gl) > m)
                m = wordOf(p, i, gl);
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
    GridItem item; // Round 2: its placement in a parent grid
    bool dirSet, rtl; // Round 2: `direction` (inherited through `Env.rtl`)
    bool vertical, vrl; // Round 2: a vertical writing mode (inherited, `Env.vertical`, `Env.vrl`)
    bool sideways; // Round 2: `text-orientation: sideways` (inherited): the dominant baseline stays alphabetic
    ubyte border;
    bool isGrid;
    Grid grid;
    bool isFlex, isBlock; // Round 2: a flex or block container with element children
    int blockClamp; // Round 3: a block container's `line-clamp` (`Block.clamp`)
    bool blockThrough;    // Round 2: its children's edge margins collapse through it (`Block.collapseThrough`)
    Flex flex;
    bool none; // Round 2: `display: none`
    bool hasKids() const @safe pure nothrow @nogc => isGrid || isFlex || isBlock || isLines || (none && kids.length);
    /// Round 2: an inline formatting context (`Lines`): its children are its atoms and breaks
    bool isLines;
    Lines lines;
    /// Round 2: a `<br>` (a child of a `Lines` box, placed by it)
    bool isBr;
    /// Round 2: an anonymous box (`FxElem.anon`): laid out, not one of the compared nodes
    bool anon;
    bool hasText;
    AhemText text;
    FxD[] kids;
}

/// Round 2: an intrinsic size keyword.
private SizeKey sizeKey(string v) @safe
{
    switch (v.strip)
    {
        case "min-content": return SizeKey.minContent;
        case "max-content": return SizeKey.maxContent;
        case "fit-content": return SizeKey.fitContent;
        case "stretch": return SizeKey.stretch;
        default: return SizeKey.none;
    }
}

private Sizing sizing(string v) @safe
{
    v = v.strip;
    if (v == "auto")
        return Sizing.fit;
    if (v == "max-content" || v == "fit-content" || v == "min-content" || v == "stretch")
        return Sizing.fit; // Round 2: the keyword itself goes to `Lay.wKey`/`hKey`
    if (v.endsWith("%"))
        return Sizing.percent(v[0 .. $ - 1].to!int);
    return Sizing.fixed(px(v));
}

private Pad padding(string[string] st, ref Lay lay) @safe
{
    int[4] p; // t r b l
    static immutable ubyte[4] bit = [Margin.T, Margin.R, Margin.B, Margin.L];
    int[4] pc;
    // Round 2: a percentage (of the containing block's width) goes to `padPct`
    int one(size_t i, string v)
    {
        v = v.strip;
        if (v.endsWith("%"))
        {
            lay.padPctMask |= bit[i];
            pc[i] = cast(int) v[0 .. $ - 1].to!double;
            return 0;
        }
        lay.padPctMask &= ~bit[i];
        return px(v);
    }
    if (auto v = "padding" in st)
    {
        auto t = tokens(*v);
        const n = t.length;
        const idx = n == 1 ? [0, 0, 0, 0] : n == 2 ? [0, 1, 0, 1] : n == 3 ? [0, 1, 2, 1] : [0, 1, 2, 3];
        foreach (i; 0 .. 4)
            p[i] = one(i, t[idx[i]]);
    }
    static immutable string[4] side = ["top", "right", "bottom", "left"];
    foreach (i, s; side)
        if (auto v = ("padding-" ~ s) in st)
            p[i] = one(i, *v);
    lay.padPct = Pad(cast(ushort) pc[3], cast(ushort) pc[0], cast(ushort) pc[1], cast(ushort) pc[2]);
    foreach (v; p)
        if (v < 0 || v > ushort.max)
            throw new Unsupported("padding beyond 65535");
    return Pad(cast(ushort) p[3], cast(ushort) p[0], cast(ushort) p[1], cast(ushort) p[2]);
}

/// Round 2: `margin` and `margin-*` (px, `auto`).
private Margin margins(string[string] st) @safe
{
    Margin m;
    int[4] p; // t r b l
    bool[4] au, pc;
    void one(size_t i, string v)
    {
        v = v.strip;
        au[i] = v == "auto";
        pc[i] = v.endsWith("%");
        if (pc[i])
            p[i] = cast(int) v[0 .. $ - 1].to!double;
        else if (!au[i])
            p[i] = px(v);
    }
    if (auto v = "margin" in st)
    {
        auto t = tokens(*v);
        const n = t.length;
        const idx = n == 1 ? [0, 0, 0, 0] : n == 2 ? [0, 1, 0, 1] : n == 3 ? [0, 1, 2, 1] : [0, 1, 2, 3];
        foreach (i; 0 .. 4)
            one(i, t[idx[i]]);
    }
    static immutable string[4] side = ["top", "right", "bottom", "left"];
    foreach (i, s; side)
        if (auto v = ("margin-" ~ s) in st)
            one(i, *v);
    m.t = p[0]; m.r = p[1]; m.b = p[2]; m.l = p[3];
    m.autos = cast(ubyte) ((au[0] ? Margin.T : 0) | (au[1] ? Margin.R : 0) | (au[2] ? Margin.B : 0) | (au[3] ? Margin.L : 0));
    m.pcts = cast(ubyte) ((pc[0] ? Margin.T : 0) | (pc[1] ? Margin.R : 0) | (pc[2] ? Margin.B : 0) | (pc[3] ? Margin.L : 0));
    return m;
}

/// Round 2: `left`/`top`/`right`/`bottom`/`inset` (px, %, `auto`).
private Inset insets(string[string] st) @safe
{
    Inset r;
    void one(ubyte bit, ref int at, string v)
    {
        v = v.strip;
        if (v == "auto")
        {
            r.set &= ~bit;
            return;
        }
        r.set |= bit;
        if (v.endsWith("%"))
        {
            r.pcts |= bit;
            at = cast(int) v[0 .. $ - 1].to!double;
        }
        else
            at = px(v);
    }
    if (auto v = "inset" in st)
    {
        auto t = tokens(*v);
        const n = t.length;
        const idx = n == 1 ? [0, 0, 0, 0] : n == 2 ? [0, 1, 0, 1] : n == 3 ? [0, 1, 2, 1] : [0, 1, 2, 3];
        one(Margin.T, r.t, t[idx[0]]);
        one(Margin.R, r.r, t[idx[1]]);
        one(Margin.B, r.b, t[idx[2]]);
        one(Margin.L, r.l, t[idx[3]]);
    }
    if (auto v = "top" in st) one(Margin.T, r.t, *v);
    if (auto v = "right" in st) one(Margin.R, r.r, *v);
    if (auto v = "bottom" in st) one(Margin.B, r.b, *v);
    if (auto v = "left" in st) one(Margin.L, r.l, *v);
    return r;
}

/// Round 2: a `min-*` (`auto`) or `max-*` (`none`) size.
private Sizing limit(string v, bool isMax) @safe
{
    v = v.strip;
    if (v == (isMax ? "none" : "auto") || sizeKey(v)) // (Round 2: a keyword goes to `Lay.minWKey` …)
        return Sizing.fit;
    if (v.endsWith("%"))
    {
        const p = v[0 .. $ - 1].to!double;
        if (p != floor(p))
            throw new Unsupported("fractional percent " ~ v);
        return Sizing.percent(cast(int) p);
    }
    return Sizing.fixed(px(v));
}

/// Round 2: `aspect-ratio: w / h` or a number.
private Ratio ratio(string v) @safe
{
    v = v.strip;
    if (v == "auto")
        return Ratio.init;
    auto parts = v.split("/");
    const a = parts[0].strip.to!double, b = parts.length > 1 ? parts[1].strip.to!double : 1.0;
    return Ratio(cast(int) (a * 10_000 + 0.5), cast(int) (b * 10_000 + 0.5));
}

private immutable string[] supportedProps = [
    "display", "width", "height", "padding", "padding-left", "padding-right", "padding-top", "padding-bottom",
    "grid-template-columns", "grid-template-rows", "grid-template", "grid-template-areas", "grid-auto-columns",
    "grid-auto-rows", "grid-auto-flow", "gap", "column-gap", "row-gap", "grid-column", "grid-row", "grid-area",
    "grid-column-start", "grid-column-end", "grid-row-start", "grid-row-end", "justify-items", "align-items",
    "justify-self", "align-self", "justify-content", "align-content", "direction", "font-size", "overflow",
    "position", "box-sizing", "border", "border-width", "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
    // Round 2
    "margin", "margin-left", "margin-right", "margin-top", "margin-bottom", "min-width", "max-width", "min-height",
    "max-height", "aspect-ratio",
    "flex-grow", "flex-shrink", "flex-basis", "flex-direction", "flex-wrap",
    "left", "right", "top", "bottom", "inset", "overflow-x", "overflow-y", "writing-mode", "line-height", "container-type",
    "list-style", "counter-reset", "counter-increment", "border-radius", "font-weight", "font-family", "margin-block-start",
    // paint only: no effect on geometry
    "background", "background-color", "border-color", "border-style", "color", "z-index", "visibility", "outline",
    "grid",
];

FxD lower(FxElem e, bool root, int fontPx = 10 * S, bool inFlex = false, bool inNone = false, bool rtlIn = false,
    bool vertIn = false, bool vrlIn = false, Len fontL = Len.init, int lh100 = lhNormal) @safe
{
    auto d = new FxD;
    d.anon = e.anon; // Round 2
    const cqiIn = cqiPx;
    scope (exit)
        cqiPx = cqiIn;
    // Round 2: layout or paint containment and size containers establish an independent formatting context
    // (read before `normalize` drops `contain`): no subgrid
    const cont = e.style.get("contain", "none"), ctype = e.style.get("container-type", "normal").strip;
    const independent = ["layout", "paint", "strict", "content"].any!(w => cont.split.canFind(w))
        || ctype == "size" || ctype == "inline-size";
    // (and `scrollbar-gutter: stable`, which `normalize` drops)
    const stableGutter = e.style.get("scrollbar-gutter", "auto").strip == "stable";
    // Round 2: on a `"ua"` page a border side's style is `none` unless set (Taffy's base sets `solid`):
    // its width computes to 0 (read before `normalize` drops the paint-only styles)
    // (and the font, before `normalize` drops a family that is not monospace)
    if (root)
        fontProp = uaBase;
    const propIn = fontProp;
    scope (exit)
        fontProp = propIn;
    if (auto v = "font-family" in e.style)
        fontProp = !(*v).toLower.canFind("ahem") && (*v).strip.toLower != "monospace";
    // (`text-orientation` too: `normalize` drops it)
    const sideIn = sidewaysHere;
    scope (exit)
        sidewaysHere = sideIn;
    // (`-webkit-text-orientation` is its legacy alias, css-writing-modes-4 §5.1)
    if (auto v = "text-orientation" in e.style)
        sidewaysHere = (*v).strip.startsWith("sideways");
    else if (auto v = "-webkit-text-orientation" in e.style)
        sidewaysHere = (*v).strip.startsWith("sideways");
    else if (root)
        sidewaysHere = false;
    bool[4] noBorder;
    if (uaBase)
        foreach (i, sd; ["top", "right", "bottom", "left"])
        {
            string st = "none";
            foreach (prop; ["border", "border-style", "border-" ~ sd, "border-" ~ sd ~ "-style"])
                if (auto v = prop in e.style)
                {
                    auto t = tokens(*v);
                    if (prop == "border-style" && t.length)
                        st = t[[0, t.length > 1 ? 1 : 0, t.length > 2 ? 2 : 0, t.length > 3 ? 3 : t.length > 1 ? 1 : 0][i]];
                    else
                        foreach (tk; t)
                            if (["none", "hidden", "solid", "dashed", "dotted", "double", "groove", "ridge", "inset",
                                "outset"].canFind(tk))
                                st = tk;
                }
            noBorder[i] = st == "none" || st == "hidden";
        }
    // Round 2: `position: fixed` lowers as `absolute` when its containing block (the nearest transformed
    // ancestor) is also the nearest positioned one, the abspos containing block (read before `normalize`
    // drops `transform`); else the viewport, which the harness does not model
    const fixedIn = fixedCbHere;
    scope (exit)
        fixedCbHere = fixedIn;
    {
        const tf = e.style.get("transform", "none").strip != "none";
        const pos = e.style.get("position", "static").strip;
        if (root)
            fixedCbHere = false;
        if (tf)
            fixedCbHere = pos != "static";
        else if (pos != "static")
            fixedCbHere = false;
    }
    const fixedOk = fixedIn;
    // Round 2: `display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: N` is a block container
    // whose height ends after its Nth line (css-overflow-4 §4.1 `line-clamp`, its legacy form)
    int clampN;
    if (e.style.get("display", "").strip == "-webkit-box")
    {
        const cl = e.style.get("-webkit-line-clamp", "none").strip;
        if (cl == "none" || e.style.get("-webkit-box-orient", "horizontal").strip != "vertical")
            throw new Unsupported("display -webkit-box");
        clampN = cl.to!int;
        e.style["display"] = "block";
        e.style.remove("-webkit-line-clamp");
    }
    // Round 2: a floated root is a formatting-context root (no margin collapses through it)
    const floatRoot = root && e.style.get("float", "none").strip != "none";
    // (a grid or flex item: `float` and `clear` have no effect on it, css-grid-2 §3.1 and css-flexbox-1 §3)
    normalize(e, root, rtlIn, vertIn, vrlIn, (parentIsGrid && !root) || inFlex); // Round 2: the WPT corpora's cascaded styles
    emUnits = fontPx;
    const inGrid = parentIsGrid && !root;
    parentIsGrid = false;
    const inBlock = root ? rootInBlock && !floatRoot : parentIsBlock;
    parentIsBlock = false;
    const advIn = fontAdvance;
    scope (exit)
        fontAdvance = advIn;
    if (auto v = "font-family" in e.style)
        fontAdvance = (*v).strip.toLower == "monospace" ? 6021 : 10_000;
    foreach (k, v; e.style)
        if (!supportedProps.canFind(k))
            throw new Unsupported("property " ~ k);
    if (auto v = "position" in e.style)
    {
        if (*v == "absolute" && !root) // Round 2
            d.lay.absolute = true;
        else if (*v == "fixed" && !root && fixedOk) // Round 2: a transformed positioned ancestor holds it
            d.lay.absolute = true;
        else if (*v == "static" && !root) // Round 2: no containing block for abspos descendants
            d.lay.staticPos = true;
        else if (*v != "relative" && !root)
            throw new Unsupported("position " ~ *v);
    }
    if (auto v = "direction" in e.style) // Round 2
    {
        d.dirSet = true;
        d.rtl = (*v).strip == "rtl";
    }
    const rtlHere = d.dirSet ? d.rtl : rtlIn; // inherited
    alignRtl = rtlHere;
    d.rtl = rtlHere;
    d.vertical = vertIn;
    d.vrl = vrlIn;
    if (auto v = "writing-mode" in e.style) // Round 2
    {
        const wm = (*v).strip;
        if (wm != "horizontal-tb" && wm != "vertical-lr" && wm != "vertical-rl")
            throw new Unsupported("writing-mode " ~ wm);
        d.vertical = wm != "horizontal-tb";
        d.vrl = wm == "vertical-rl";
    }
    d.sideways = sidewaysHere;
    d.lay.inset = insets(e.style); // Round 2 (on a relatively positioned box they move it: unsupported)
    // (on a relatively positioned box the insets are offsets: the core moves it after layout)
    // Round 2: a `"ua"` fixture keeps the UA's defaults: `content-box`, `position: static`, a `p`'s margins
    const contentBox = e.style.get("box-sizing", uaBase ? "content-box" : "border-box").strip == "content-box";
    if (uaBase && "position" !in e.style)
        d.lay.staticPos = !root;
    if (uaBase && e.tag == "p" && "margin" !in e.style && "margin-top" !in e.style && "margin-bottom" !in e.style)
    {
        e.style["margin-top"] = "1em";
        e.style["margin-bottom"] = "1em";
    }
    const mediumIn = fontMedium;
    scope (exit)
        fontMedium = mediumIn;
    if (root)
        fontMedium = uaBase;
    if (auto v = "font-size" in e.style)
    {
        if (isCalc(*v)) // Round 2: a fluid size, inherited
        {
            fontL = calcLen(*v);
            if (cqiPx == cqiPx) // Round 2: its value here, for `em` lengths and line boxes
                fontPx = staticLu(fontL);
        }
        else
        {
            fontPx = px(*v);
            fontL = Len.init;
        }
        emUnits = fontPx;
    }
    if (auto v = "font-size" in e.style)
        fontMedium = fontMedium && (*v).strip == "medium";
    if (fontMedium && ("font-family" in e.style || "font-size" in e.style)) // (`monospace`: `fontAdvance`)
    {
        fontPx = (fontAdvance == 6021 ? 13 : 16) * S;
        emUnits = fontPx;
    }
    if (auto v = "line-height" in e.style)
    {
        const lv = (*v).strip;
        // a number (×100), or an absolute length (negative: layout units); `normal` is 1 for Ahem
        lh100 = lv == "normal" ? lhNormal : lv.endsWith("px") ? -px(lv) : cast(int) (lv.to!double * 100 + 0.5);
    }
    if (auto v = "container-type" in e.style)
        d.lay.container = (*v).strip == "inline-size";
    // (UA: a `div` or `p` is a block, other tags inline, blockified as an item: Round 2)
    string display = e.style.get("display", uaBase ? "block" : "flex");
    if (display == "inline")
        display = "block";
    if (display == "none" || inNone) // Round 2: no box; it (and its subtree) measures 0 × 0 at the page origin
    {
        d.none = true;
        foreach (k; e.kids)
            d.kids ~= lower(k, false, fontPx, false, true);
        return d;
    }
    d.isGrid = display == "grid";
    if (!d.isGrid && display != "flex" && display != "block")
        throw new Unsupported("display " ~ display);
    if (auto v = "width" in e.style)
    {
        d.lay.w = isCalc(*v) ? Sizing.fixed(calcLen(*v)) : sizing(*v);
        d.lay.wKey = sizeKey(*v);
    }
    if (auto v = "height" in e.style)
    {
        d.lay.h = isCalc(*v) ? Sizing.fixed(calcLen(*v)) : sizing(*v);
        d.lay.hKey = sizeKey(*v);
    }
    d.lay.pad = padding(e.style, d.lay);
    d.lay.borderBox = true; // Round 2: every fixture box is `box-sizing: border-box`
    d.lay.margin = margins(e.style);
    // Round 2: a min/max size may be an intrinsic keyword (css-sizing-3 §3.2): `Lay.minWKey` …, the size `fit`
    SizeKey limitKey(string v, bool vertical)
    {
        const k = sizeKey(v);
        if (k == SizeKey.stretch || (k && vertical))
            throw new Unsupported("min/max size " ~ v.strip ~ (vertical ? " in a vertical writing mode" : ""));
        return k;
    }
    if (auto v = "min-width" in e.style) { d.lay.minW = limit(*v, false); d.lay.minWKey = limitKey(*v, d.vertical); }
    if (auto v = "max-width" in e.style) { d.lay.maxW = limit(*v, true); d.lay.maxWKey = limitKey(*v, d.vertical); }
    if (auto v = "min-height" in e.style) { d.lay.minH = limit(*v, false); d.lay.minHKey = limitKey(*v, d.vertical); }
    if (auto v = "max-height" in e.style) { d.lay.maxH = limit(*v, true); d.lay.maxHKey = limitKey(*v, d.vertical); }
    if (auto v = "aspect-ratio" in e.style) d.lay.aspect = ratio(*v);
    // Round 2: borders, per side, fold into the padding: with `box-sizing: border-box` the two are
    // the same inset to every layout here (no percentage is a border, and no scrollbar sits between)
    {
        int[4] bw; // t r b l
        foreach (prop; ["border", "border-width"])
            if (auto v = prop in e.style)
            {
                int[] w;
                foreach (tk; tokens(*v))
                    if (tk.endsWith("px") || tk == "0")
                        w ~= px(tk);
                if (w.length)
                {
                    const n = w.length;
                    bw = n == 1 ? [w[0], w[0], w[0], w[0]] : n == 2 ? [w[0], w[1], w[0], w[1]]
                        : n == 3 ? [w[0], w[1], w[2], w[1]] : [w[0], w[1], w[2], w[3]];
                }
            }
        static immutable string[4] bside = ["top", "right", "bottom", "left"];
        foreach (i, sd; bside)
            if (auto v = ("border-" ~ sd ~ "-width") in e.style)
            {
                if (isCalc(*v)) // Round 2: a fluid border, its own side of the padding (snapped, `a = 1`)
                {
                    auto bl = calcLen(*v);
                    bl.a = 1;
                    fluidSide(d.lay, i, bl, e.style, sd);
                }
                else
                    bw[i] = px(*v);
            }
        foreach (i; 0 .. 4)
            if (noBorder[i])
                bw[i] = 0;
        foreach (v; bw)
            if (v < 0 || d.lay.pad.l + v > ushort.max)
                throw new Unsupported("border width");
        d.lay.border = Pad(cast(ushort) bw[3], cast(ushort) bw[0], cast(ushort) bw[1], cast(ushort) bw[2]);
        d.lay.pad.t = cast(ushort) (d.lay.pad.t + bw[0]);
        d.lay.pad.r = cast(ushort) (d.lay.pad.r + bw[1]);
        d.lay.pad.b = cast(ushort) (d.lay.pad.b + bw[2]);
        d.lay.pad.l = cast(ushort) (d.lay.pad.l + bw[3]);
    }
    // Round 2: `overflow` per axis; `scroll` reserves a 15 px scrollbar gutter (the base stylesheet's
    // width; Chromium and WebKit use it, Firefox 12 px) between the border and the padding: a vertical
    // bar at the right, a horizontal one at the bottom.
    {
        string ox = e.style.get("overflow", "visible"), oy = ox;
        if (auto v = "overflow" in e.style)
        {
            auto t = tokens(*v);
            ox = t[0];
            oy = t.length > 1 ? t[1] : t[0];
        }
        if (auto v = "overflow-x" in e.style) ox = (*v).strip;
        if (auto v = "overflow-y" in e.style) oy = (*v).strip;
        bool clipOf(string s)
        {
            if (s == "visible")
                return false;
            if (s == "hidden" || s == "clip" || s == "scroll" || s == "auto")
                return true;
            throw new Unsupported("overflow " ~ s);
        }
        const cx = clipOf(ox), cy = clipOf(oy);
        // a box clipping one axis is a scroll container in both (`visible` computes to `auto`). `auto`
        // shows a scrollbar only when the content overflows, which this harness does not know before
        // layout: it reserves no gutter (every corpus fixture's `auto` axis fits its content)
        if (cx || cy)
            d.scroll = Scroll(x: cx || cy, y: cx || cy);
        const bar = cast(ushort) (15 * S);
        // a vertical bar is on the left in rtl (horizontal) and in vertical-rl, as Chromium and WebKit place it
        // `scrollbar-gutter: stable` reserves the block-axis scrollbar's gutter of any scroll container
        // (css-overflow-4 §4.1): the vertical bar's, or in a vertical writing mode the horizontal one's
        const vbar = oy == "scroll" || (stableGutter && !d.vertical && (cx || cy));
        const hbar = ox == "scroll" || (stableGutter && d.vertical && (cx || cy));
        if (vbar && ((rtlHere && !d.vertical) || d.vrl))
        {
            d.lay.pad.l = cast(ushort) (d.lay.pad.l + bar);
            d.lay.border.l = cast(ushort) (d.lay.border.l + bar);
            d.lay.gutter.l = bar;
        }
        else if (vbar)
        {
            d.lay.pad.r = cast(ushort) (d.lay.pad.r + bar);
            d.lay.border.r = cast(ushort) (d.lay.border.r + bar);
            d.lay.gutter.r = bar;
        }
        if (hbar)
        {
            d.lay.pad.b = cast(ushort) (d.lay.pad.b + bar);
            d.lay.border.b = cast(ushort) (d.lay.border.b + bar);
            d.lay.gutter.b = bar;
        }
    }
    if (contentBox) // Round 2: sizes name the content box: add the padding and border (fixed ones)
        contentToBorderBox(d.lay);
    // Round 2: a size container of a fixed width: `cqi` lengths inside it resolve against its content width
    if (d.lay.container && d.lay.w.mode == SizeMode.fixed && !d.lay.w.len.isSet)
        cqiPx = (d.lay.w.value - d.lay.pad.l - d.lay.pad.r) / cast(double) S;
    // placement in the parent grid
    // Round 2: placement as a `GridItem` record (names, spans of any size)
    GridItem gi;
    GA js, as;
    if (auto v = "grid-area" in e.style)
    {
        // row-start / column-start / row-end / column-end; an omitted one copies an ident, else is auto
        GridLine[] q;
        foreach (part; (*v).split("/"))
            q ~= gridLine(part);
        if (q.length > 4)
            throw new Unsupported("grid-area " ~ *v);
        if (q.length < 2) q ~= isIdent(q[0]) ? q[0] : GridLine.init;
        if (q.length < 3) q ~= isIdent(q[0]) ? q[0] : GridLine.init;
        if (q.length < 4) q ~= isIdent(q[1]) ? q[1] : GridLine.init;
        gi.rowStart = q[0]; gi.colStart = q[1]; gi.rowEnd = q[2]; gi.colEnd = q[3];
    }
    if (auto v = "grid-column" in e.style)
        placement(*v, gi.colStart, gi.colEnd);
    if (auto v = "grid-row" in e.style)
        placement(*v, gi.rowStart, gi.rowEnd);
    if (auto v = "grid-column-start" in e.style) gi.colStart = gridLine(*v);
    if (auto v = "grid-column-end" in e.style) gi.colEnd = gridLine(*v);
    if (auto v = "grid-row-start" in e.style) gi.rowStart = gridLine(*v);
    if (auto v = "grid-row-end" in e.style) gi.rowEnd = gridLine(*v);
    bool jsafe, asafe;
    if (auto v = "justify-self" in e.style)
    {
        alignRtl = rtlIn; // Round 2: `left`/`right` are the containing block's, not the item's own direction
        js = selfAlign(*v, jsafe);
        alignRtl = rtlHere;
    }
    if (auto v = "align-self" in e.style)
        as = selfAlign(*v, asafe);
    gi.justify = js;
    gi.align_ = as;
    if (js <= GA.stretch) d.lay.jSelf = cast(ubyte) js; // Round 2: where the core places an abspos box
    if (as <= GA.stretch) d.lay.aSelf = cast(ubyte) as;
    d.lay.jSafe = jsafe;
    d.lay.aSafe = asafe;
    gi.justifySafe = jsafe;
    gi.alignSafe = asafe;
    d.item = gi;

    if (inFlex) // Round 2: a flex item's own data
    {
        int grow, shrink = 100, basis = -1;
        if (auto v = "flex-grow" in e.style) grow = cast(int) ((*v).strip.to!double * 100 + 0.5);
        if (auto v = "flex-shrink" in e.style) shrink = cast(int) ((*v).strip.to!double * 100 + 0.5);
        if (auto v = "flex-basis" in e.style)
            if ((*v).strip != "auto")
                basis = px(*v);
        d.data = flexItem(grow, shrink, basis, as);
    }

    if (d.isGrid)
    {
        Grid g;
        AxisTemplate tc, tr;
        if (auto v = "grid" in e.style) // Round 2: the `grid` shorthand's template form (`rows / columns`)
        {
            if ((*v).canFind("auto-flow") || (*v).canFind('"') || !(*v).canFind("/"))
                throw new Unsupported("grid " ~ *v);
            auto parts = (*v).split("/");
            tr = parseTemplate(parts[0]);
            tc = parseTemplate(parts[1]);
        }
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
        // Round 2: `subgrid` on a box that is not a grid item (or is out of flow) behaves as `none`
        if (!inGrid || d.lay.absolute || independent)
        {
            if (tc.subgrid)
                tc = AxisTemplate.init;
            if (tr.subgrid)
                tr = AxisTemplate.init;
        }
        g.colNames = cast(const(string[])[]) tc.names; // Round 2
        g.colNamesPost = cast(const(string[])[]) tc.post;
        g.rowNamesPost = cast(const(string[])[]) tr.post;
        g.rowNames = cast(const(string[])[]) tr.names;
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
            if (t.length == 1)
                g.autoCols = track(t[0]);
            else // Round 2
                g.autoColList = t.map!(x => track(x)).array.idup;
        }
        if (auto v = "grid-auto-rows" in e.style)
        {
            const t = tokens(*v);
            if (t.length == 1)
                g.autoRows = track(t[0]);
            else
                g.autoRowList = t.map!(x => track(x)).array.idup;
        }
        if (auto v = "grid-auto-flow" in e.style)
        {
            const f = (*v).strip;
            g.flow = f == "row" ? Flow.row : f == "column" ? Flow.column : f == "row dense" || f == "dense"
                ? Flow.rowDense : f == "column dense" ? Flow.columnDense : throw new Unsupported("flow " ~ f);
        }
        // Round 2: a gap may be a percentage
        void gapOf(string v, ref Len l, ref int pct)
        {
            v = v.strip;
            if (v == "normal") // a grid's `normal` gap is 0
            {
                l = Len.px64(0);
                pct = -1;
                return;
            }
            double cp, cl;
            if (isCalc(v) && pctCalc(v, cp, cl)) // Round 2: `calc(P% ± Lpx)`: both parts, which the grid adds
            {
                pct = cast(int) floor(cp * 100 + 0.5);
                l = Len.px64(toLu(cl * S));
                return;
            }
            if (isCalc(v)) // Round 2
            {
                l = calcLen(v);
                pct = -1;
                return;
            }
            if (v.endsWith("%"))
            {
                pct = cast(int) (v[0 .. $ - 1].to!double * 100 + 0.5);
                l = Len.init;
            }
            else
            {
                l = Len.px64(px64(v));
                pct = -1;
            }
        }
        if (auto v = "gap" in e.style)
        {
            const t = tokens(*v);
            gapOf(t[0], g.rowGap, g.rowGapPct);
            gapOf(t.length > 1 ? t[1] : t[0], g.colGap, g.colGapPct);
        }
        if (auto v = "column-gap" in e.style)
            gapOf(*v, g.colGap, g.colGapPct);
        if (auto v = "row-gap" in e.style)
            gapOf(*v, g.rowGap, g.rowGapPct);
        if (auto v = "justify-items" in e.style)
            g.justifyItems = selfAlign(*v, g.justifyItemsSafe);
        if (auto v = "align-items" in e.style)
            g.alignItems = selfAlign(*v, g.alignItemsSafe);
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
        // Round 2: `direction` comes through the env (`Env.rtl`), inherited
        d.grid = g;
        // Round 2: a run of text between the children is an anonymous grid item (css-grid-2 §6)
        foreach (k; withAnonymousItems(e))
        {
            parentIsGrid = true;
            d.kids ~= lower(k, false, fontPx, false, false, rtlHere, d.vertical, d.vrl, fontL, lh100);
        }
        return d;
    }
    // (Round 2: `direction` is inherited through the env, set below for any element)
    // Round 2: a flex or block container with element children
    // Round 2: a block container whose children are inline-level (text, atoms, `<br>`) holds lines
    if (e.kids.length && display == "block" && e.kids.all!(k => inlineLevel(k) || outOfFlow(k))
        && (e.kids.any!(k => inlineLevel(k)) || e.runs.any!(r => !isSpace(r))))
    {
        lineBox(d, e, fontPx, rtlHere, fontL, lh100);
        d.lines.clamp = clampN;
        return d;
    }
    if (e.kids.length)
    {
        // Round 2: a block container's inline content beside its blocks goes in anonymous blocks (CSS 2
        // §9.2.1.1); a flex container's runs of text are anonymous flex items (css-flexbox-1 §4)
        auto ks = display == "block" ? withAnonymousBlocks(e) : withAnonymousItems(e);
        d.blockClamp = clampN; // Round 3: the count runs on into its blocks' lines (the line-budget protocol)
        d.isFlex = display == "flex";
        d.isBlock = display == "block";
        // Round 2: a block in block flow that is no formatting-context root lets its children's margins
        // collapse through its own top and bottom
        d.blockThrough = d.isBlock && inBlock && !d.lay.absolute && d.scroll == Scroll.init && !independent;
        if (d.isFlex)
        {
            Flex f;
            if (auto v = "flex-direction" in e.style)
            {
                const fd = (*v).strip;
                f.column = fd == "column" || fd == "column-reverse";
                f.reverse = fd == "row-reverse";
                f.columnReverse = fd == "column-reverse"; // Round 2
            }
            if (auto v = "flex-wrap" in e.style)
            {
                f.wrap = (*v).strip == "wrap" || (*v).strip == "wrap-reverse";
                f.wrapReverse = (*v).strip == "wrap-reverse"; // Round 2
            }
            if (auto v = "align-items" in e.style)
                f.alignItems = selfAlign(*v);
            bool safe;
            if (auto v = "justify-content" in e.style)
                f.justifyContent = contentAlign(*v, safe);
            if (auto v = "align-content" in e.style)
                f.alignContent = contentAlign(*v, safe);
            if (auto v = "gap" in e.style)
            {
                const t = tokens(*v);
                f.rowGap = px(t[0]);
                f.colGap = px(t.length > 1 ? t[1] : t[0]);
            }
            if (auto v = "column-gap" in e.style)
                f.colGap = px(*v);
            if (auto v = "row-gap" in e.style)
                f.rowGap = px(*v);
            d.flex = f;
        }
        foreach (k; ks)
        {
            if (k.tag != "div" && !d.isFlex && ("display" !in k.style) && !k.anon)
                throw new Unsupported("element " ~ k.tag);
            parentIsBlock = d.isBlock;
            d.kids ~= lower(k, false, fontPx, d.isFlex, false, rtlHere, d.vertical, d.vrl, fontL, lh100);
        }
        return d;
    }
    // Round 2: a lone monospace run is laid out with DejaVu Sans Mono's advance (`fontAdvance`); its ascent
    // and descent are not the harness's, so `line-height: normal` (which they decide) is not
    if (e.anon && fontAdvance != 10_000 && lh100 == lhNormal)
        throw new Unsupported("font-family monospace with line-height normal in an anonymous box");
    auto words = appender!(int[]);
    auto units = appender!(int[]); // Round 2: each word's DejaVu Sans advances (proportional text)
    bool[] spaces;
    int cur, curUnits;
    bool pendingSpace, sawAny;
    import std.utf : byDchar;
    foreach (dchar c; e.text.byDchar)
    {
        if (c == ' ' || c == '\n' || c == '\t' || c == '​')
        {
            if (cur)
            {
                words.put(cur);
                units.put(curUnits);
                spaces ~= pendingSpace && words.data.length > 1;
                cur = curUnits = 0;
                pendingSpace = false;
            }
            if (c != '​' && sawAny)
                pendingSpace = true;
            continue;
        }
        cur++;
        curUnits += dejaVuAdvance(c);
        sawAny = true;
    }
    if (cur)
    {
        words.put(cur);
        units.put(curUnits);
        spaces ~= pendingSpace && words.data.length > 1;
    }
    if (words.data.length)
    {
        d.hasText = true;
        d.text = AhemText(words.data.idup, spaces.idup, fontPx, fontL,
            lh100 != lhNormal ? lh100 : fontProp && !fontL.isSet
                ? -S * (cast(int) (0.928 * fontPx / S + 0.5) + cast(int) (0.236 * fontPx / S + 0.5)) : 100, fontAdvance);
        if (fontProp) // Round 2: neither Ahem nor monospace: DejaVu Sans's proportional advances
        {
            d.text.units = units.data.idup;
            d.text.spaceUnits = dejaVuAdvance(' ');
        }
    }
    return d;
}

/**
Round 2: DejaVu Sans's advances (font units, `dejaVuUpm` to the em) for U+0020 … U+007E, measured in
the oracle's three engines at 2048 px with `font-kerning: none` (Chromium and WebKitGTK give these
units exactly; Firefox, which caps a font at 2000 px, the same scaled; a word measures the sum of its
glyphs). It is the text of a `"ua"` page without a font family: WebKitGTK's default face there, and
every engine's `sans-serif`; Firefox's default is DejaVu Serif and Chromium's a Times-metric serif,
so votes that depend on such text's width are mostly majorities or disputed. Other code points take
the width of `x`.
*/
private enum int dejaVuUpm = 2048;
/// ditto
private immutable short[95] dejaVuSans = [651, 821, 942, 1716, 1303, 1946, 1597, 563, 799, 799, 1024, 1716, 651,
    739, 651, 690, 1303, 1303, 1303, 1303, 1303, 1303, 1303, 1303, 1303, 1303, 690, 690, 1716, 1716, 1716, 1087,
    2048, 1401, 1405, 1430, 1577, 1294, 1178, 1587, 1540, 604, 604, 1343, 1141, 1767, 1532, 1612, 1235, 1612, 1423,
    1300, 1251, 1499, 1401, 2025, 1403, 1251, 1403, 799, 690, 799, 1716, 1024, 1024, 1255, 1300, 1126, 1300, 1260,
    721, 1300, 1298, 569, 569, 1186, 569, 1995, 1298, 1253, 1300, 1300, 842, 1067, 803, 1298, 1212, 1675, 1212,
    1212, 1075, 1303, 690, 1303, 1716];

private int dejaVuAdvance(dchar c) @safe pure nothrow @nogc
    => c >= 0x20 && c < 0x7F ? dejaVuSans[c - 0x20] : dejaVuSans['x' - 0x20];

import std.array : appender;

// ── Round 2: inline content (line boxes of atoms and Ahem text) ─────────────

/// Round 2: tags whose UA `display` is `inline` (a `"ua"` page's elements keep it unless set).
private immutable string[] inlineTags = ["span", "i", "b", "em", "strong", "a", "code", "small", "big", "u", "s",
    "sub", "sup", "label", "abbr", "cite", "q", "tt", "var", "font"];

/// Round 2: white space only (collapsible spaces, U+200B).
private bool isSpace(string r) @safe
{
    foreach (dchar c; r)
        if (c != ' ' && c != '\n' && c != '\t' && c != '\r' && c != '\f' && c != '​')
            return false;
    return true;
}

/// Round 2: absolutely positioned (out of flow wherever it sits).
private bool outOfFlow(FxElem k) @safe
{
    const p = k.style.get("position", "static").strip;
    return p == "absolute" || p == "fixed";
}

/// Round 2: `k`'s outer display, before blockification.
private string rawDisplay(FxElem k) @safe
    => k.style.get("display", uaBase ? (inlineTags.canFind(k.tag) ? "inline" : "block") : "flex").strip;

/// Round 2: `k` is inline-level in a block container: a `<br>`, an atom, or an inline box.
private bool inlineLevel(FxElem k) @safe
    => !k.anon && !outOfFlow(k) && (k.tag == "br" || rawDisplay(k).startsWith("inline"));

private string runOf(FxElem e, size_t i) @safe => i < e.runs.length ? e.runs[i] : "";

/// Round 2: an anonymous box around `kids` and their text runs (`runs.length == kids.length + 1`).
private FxElem anonymous(FxElem[] kids, string[] runs) @safe
{
    auto a = new FxElem;
    a.tag = "anon";
    a.anon = true;
    a.style["display"] = "block";
    a.kids = kids;
    a.runs = runs;
    foreach (r; runs)
        a.text ~= r;
    return a;
}

/// Round 2: a grid or flex container's children, each run of text between them an anonymous item.
private FxElem[] withAnonymousItems(FxElem e) @safe
{
    FxElem[] r;
    foreach (i; 0 .. e.kids.length + 1)
    {
        if (!isSpace(runOf(e, i)))
            r ~= anonymous(null, [runOf(e, i)]);
        if (i < e.kids.length)
            r ~= e.kids[i];
    }
    return r;
}

/// Round 2: a block container's children with its inline content (text, inline-level children, and
/// the out-of-flow ones among them) in anonymous blocks between its block-level ones.
private FxElem[] withAnonymousBlocks(FxElem e) @safe
{
    FxElem[] r, group;
    string[] runs = [""];
    bool content;
    void flush()
    {
        if (content)
            r ~= anonymous(group, runs);
        else
            r ~= group; // only out-of-flow children (and white space)
        group = null;
        runs = [""];
        content = false;
    }
    foreach (i; 0 .. e.kids.length + 1)
    {
        runs[$ - 1] ~= runOf(e, i);
        content = content || !isSpace(runOf(e, i));
        if (i == e.kids.length)
            break;
        auto k = e.kids[i];
        if (inlineLevel(k) || (outOfFlow(k) && content))
        {
            group ~= k;
            runs ~= "";
            content = content || inlineLevel(k);
        }
        else
        {
            flush();
            r ~= k;
        }
    }
    flush();
    return r;
}

/// Round 2: the static value (layout units) of a `cqi` length where the size container's width is known, truncated
/// to a layout unit (as Gecko truncates a font size to its 1/60 px app units: the tier's bias check prefers it).
private int staticLu(Len l) @safe
{
    if (l.kind == LenKind.fixed)
        return cast(int) floor(l.min64 / 64.0 + 0.5);
    if (l.kind != LenKind.linear || cqiPx != cqiPx)
        throw new Unsupported("a fluid length without a static container width");
    const w = cqiPx * S;
    const v = l.min64 + (cast(double) l.max64 - l.min64) * (w - l.fromW) / (cast(double) l.toW - l.fromW);
    return cast(int) floor(v / 64.0);
}

/**
Round 2: makes `d` (lowered from `e`) a line box (`Lines`): `e`'s text runs become words of Ahem glyphs
and collapsible spaces, its `<br>`s forced breaks, its `inline-block`/`inline-grid`/`inline-flex` children
atoms (lowered as blocks, grids, flex boxes), its out-of-flow children plain children. The strut is the
element's font: Ahem's ascent and descent (0.8 and 0.2 em) or DejaVu Sans's (0.928 and 0.236 em, each
rounded to a pixel, as Blink rounds a font's), its `line-height`. A non-atomic inline box, text in another
font, or another `vertical-align` than `baseline` or a length is a skip.
*/
private void lineBox(FxD d, FxElem e, int fontPx, bool rtlHere, Len fontL, int lh100) @safe
{
    import std.utf : byDchar;
    Piece[] ps;
    bool pend;
    int glyphs;
    void word()
    {
        if (glyphs)
            ps ~= Piece(Piece.Kind.word, pend, false, glyphs);
        if (glyphs)
            pend = false;
        glyphs = 0;
    }
    const prop = fontProp, mono = fontAdvance != 10_000;
    void text(string s)
    {
        foreach (dchar c; s.byDchar)
        {
            if (c == ' ' || c == '\n' || c == '\t' || c == '\r' || c == '\f')
            {
                word();
                pend = true;
            }
            else if (c == '​')
                word();
            else
            {
                if (prop || mono)
                    throw new Unsupported("font-family " ~ (mono ? "monospace" : "DejaVu Sans") ~ " text in a line");
                glyphs++;
            }
        }
    }
    foreach (i, k; e.kids)
    {
        text(runOf(e, i));
        word();
        if (outOfFlow(k))
        {
            parentIsBlock = false;
            d.kids ~= lower(k, false, fontPx, false, false, rtlHere, d.vertical, d.vrl, fontL, lh100);
            continue;
        }
        if (k.tag == "br")
        {
            auto b = new FxD;
            b.isBr = true;
            b.rtl = rtlHere;
            b.vertical = d.vertical;
            b.vrl = d.vrl;
            b.sideways = d.sideways;
            ps ~= Piece(Piece.Kind.br, pend, false, cast(int) d.kids.length);
            pend = false;
            d.kids ~= b;
            continue;
        }
        const dv = rawDisplay(k);
        if (dv != "inline-block" && dv != "inline-grid" && dv != "inline-flex")
            throw new Unsupported("non-atomic inline box (display " ~ dv ~ ")");
        int shift;
        if (auto v = "vertical-align" in k.style)
        {
            const va = (*v).strip;
            if (va != "baseline")
            {
                if (!(va.endsWith("px") || va.endsWith("em")) || (va.endsWith("em") && "font-size" in k.style))
                    throw new Unsupported("vertical-align " ~ va);
                emUnits = fontPx;
                shift = px(va); // positive raises
            }
        }
        ps ~= Piece(Piece.Kind.atom, pend, dv == "inline-block", cast(int) d.kids.length, shift);
        pend = false;
        parentIsBlock = false;
        d.kids ~= lower(k, false, fontPx, false, false, rtlHere, d.vertical, d.vrl, fontL, lh100);
    }
    text(runOf(e, e.kids.length));
    word();
    const f = fontPx / cast(double) S;
    int a, dd;
    if (prop)
    {
        a = S * cast(int) floor(0.928 * f + 0.5);
        dd = S * cast(int) floor(0.236 * f + 0.5);
    }
    else if (mono)
        throw new Unsupported("font-family monospace strut");
    else
    {
        a = S * cast(int) floor(0.8 * f + 0.5);
        dd = S * cast(int) floor(0.2 * f + 0.5);
    }
    const lineH = lh100 == lhNormal ? -1 : lh100 < 0 ? -lh100 : cast(int) floor(f * S * lh100 / 100.0); // (floored to a layout unit)
    const space = prop ? cast(int) ((cast(long) fontPx * dejaVuAdvance(' ') + dejaVuUpm / 2) / dejaVuUpm) : fontPx;
    d.isLines = true;
    d.lines = Lines(ps.idup, fontPx, space, a, dd, lineH);
}

private Node buildFx(ref Ui ui, const(FxD) d) @safe pure nothrow @nogc
{
    const item = ui.itemData(d.item); // Round 2: read by a parent grid
    const env = EnvOverride(true, Env(rtl: d.rtl, vertical: d.vertical, vrl: d.vrl,
        central: d.vertical && !d.sideways)); // Round 2: inherited, set on every box
    if (d.none)
        return ui.box(layout: Lay(w: Sizing.fixed(0), h: Sizing.fixed(0)), floating: Floating(active: true, to: FloatTo.root),
            children: d.kids.toUi(ui).mapByIndex!(k => buildFx(ui, k)));
    if (d.isGrid)
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, item: item, env: env, border: d.border, custom: ui.layout(d.grid), children:
            d.kids.toUi(ui).mapByIndex!(k => buildFx(ui, k)));
    if (d.isFlex)
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, item: item, env: env, border: d.border, custom: ui.layout(d.flex), children:
            d.kids.toUi(ui).mapByIndex!(k => buildFx(ui, k)));
    if (d.isBlock)
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, item: item, env: env, border: d.border, custom: ui.layout(Block(d.blockThrough, d.blockClamp)), children:
            d.kids.toUi(ui).mapByIndex!(k => buildFx(ui, k)));
    if (d.isLines) // Round 2
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, item: item, env: env, border: d.border, custom: ui.layout(d.lines), children:
            d.kids.toUi(ui).mapByIndex!(k => buildFx(ui, k)));
    if (d.hasText)
        return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, item: item, env: env, border: d.border, children:
            ui.box(custom: ui.layout(d.text)));
    return ui.box(layout: d.lay, scroll: d.scroll, data: d.data, item: item, env: env, border: d.border);
}

/// The rects of the built fixture, pre-order over its elements (the text
/// leaves' inner boxes excluded), relative to the root.
private void collect(ref const Ui ui, Node n, const(FxD) d, Rect origin, ref Rect[] out_) @safe
{
    const r = ui.rectOf(n);
    if (!d.anon) // Round 2: an anonymous box is not a node
        out_ ~= Rect(r.x - origin.x, r.y - origin.y, r.w, r.h);
    if (!d.hasKids)
        return;
    foreach (i, k; ui.kidsOf(n))
        collect(ui, Node(k), d.kids[i], origin, out_);
}

struct FxResult
{
    enum Status { pass, fail, skip, disputed }
    Status status;
    string why;
    /// Round 2: a fail or skip outside Grid compliance: the formatting context it needs ("inline formatting",
    /// "floats", "multi-column", "tables", "line-clamp", …), from part A's label or `scopeOf`; empty: in scope
    string outOfScope;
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
        if (n.anon) // Round 2: not a node; its children are, relative to its parent
        {
            foreach (k; n.kids)
                walk(k, px, py);
            return;
        }
        if (at >= nodes.length)
            return;
        const e = nodes[at++].array;
        const x = px + v(e[0]), y = py + v(e[1]);
        out_ ~= [x, y, v(e[2]), v(e[3])];
        if (n.hasKids)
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
    enum W = 4_000_000, H = 4_000_000; // layout units (62 500 px)
    ui.reset();
    ui.layoutScale = S;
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

// ── Round 2: the three-engine oracle (`fixtures/oracle/SCHEMA.md`, `sparkles.css-grid-oracle/1`) ──

/// A fixture tree element (`{"tag"?, "attrs"?, "style"?, "children"?}`) as the HTML subset's element.
private FxElem fromTree(const JSONValue t) @trusted
{
    auto e = new FxElem;
    e.tag = "tag" in t.object ? t["tag"].str : "div";
    if ("style" in t.object)
        foreach (pair; t["style"].array)
            e.style[pair[0].str.toLower] = pair[1].str.strip;
    e.runs = [""];
    if ("children" in t.object)
        foreach (c; t["children"].array)
        {
            if (c.type == JSONType.string)
            {
                e.text ~= (e.text.length ? " " : "") ~ c.str;
                e.runs[e.kids.length] ~= c.str;
            }
            else
            {
                e.kids ~= fromTree(c);
                e.runs ~= "";
            }
        }
    return e;
}

/// The oracle's edges of every node, `[l, t, r, b]`, relative to the root's top-left.
private int[4][] ourEdges(ref const Ui ui, Node root, const(FxD) d) @safe
{
    Rect[] rects;
    collect(ui, root, d, ui.rectOf(root), rects);
    int[4][] e;
    foreach (r; rects)
        e ~= [r.x, r.y, r.x + r.w, r.y + r.h];
    return e;
}

/**
Runs one oracle fixture: builds `fixture` inside its `viewport` (a flex row
aligned at the start, the root a flex item of it; without one, the root is
laid out alone in an unbounded space, as the page's absolutely positioned
body child is) and compares edges with `expected.edges`: equal when `exact`,
else each within 1 px. A `disputed` fixture without an approved override has
no golden: it is reported, not run.
*/
FxResult runOracleFixture(const JSONValue fx, Ui* ui) @trusted
{
    int[4][] got;
    string[] viol;
    return runOracleFixture(fx, ui, true, got, viol);
}

/// ditto, with the query cache on or off, giving back our edges and measure/arrange disagreements.
FxResult runOracleFixture(const JSONValue fx, Ui* ui, bool cache, out int[4][] gotEdges, out string[] violations) @trusted
{
    const status = fx["status"].str;
    if ("expected" !in fx.object)
        return FxResult(FxResult.Status.disputed, status ~ " without an approved override");
    FxD d;
    FxD vp;
    try
    {
        // Round 2: the viewport is a flex row (Taffy's) or a block (the WPT corpora's, positioned)
        uaBase = ("base" in fx.object) !is null && fx["base"].str == "ua";
        const vpBlock = ("viewport" in fx.object) !is null && fromTree(fx["viewport"]).style.get("display", "flex") == "block";
        rootInBlock = vpBlock;
        // (a "ua" page's default font is the UA's medium, 16 px; Taffy's base stylesheet sets 10 px)
        auto rootEl = fromTree(fx["fixture"]);
        // Round 2: a root's percentage width or height in a block viewport of a fixed size is that many px
        // (so a content-box root adds its padding and border to it)
        // Round 2: a vertical viewport (`writing-mode` on the block around the root) is an orthogonal flow in
        // the page: its inline size, the height, is its fit-content size in the page's (css-writing-modes-4
        // §7.3), and the root inherits its writing mode. The root's percentages would resolve against that
        // height, which the harness does not resolve up front.
        const vpWm = "viewport" in fx.object ? fromTree(fx["viewport"]).style.get("writing-mode", "horizontal-tb").strip
            : "horizontal-tb";
        if (vpWm != "horizontal-tb" && vpWm != "vertical-lr" && vpWm != "vertical-rl")
            throw new Unsupported("viewport writing-mode " ~ vpWm);
        const vpVertical = vpWm != "horizontal-tb";
        if (vpVertical && rootEl.style.byValue.any!(v => v.canFind('%')))
            throw new Unsupported("a percentage in a vertical viewport");
        if (vpBlock && !vpVertical)
            rootPercentages(rootEl, fromTree(fx["viewport"]).style);
        d = lower(rootEl, true, (uaBase ? 16 : 10) * S, ("viewport" in fx.object) && !vpBlock, false, false, vpVertical,
            vpWm == "vertical-rl");
        if ("viewport" in fx.object)
        {
            auto v = fromTree(fx["viewport"]);
            vp = new FxD;
            vp.isFlex = !vpBlock;
            vp.isBlock = vpBlock;
            vp.flex.alignItems = GA.start;
            v.style.remove("display");
            if (v.style.get("position", "") == "relative")
                v.style.remove("position");
            vp.lay.borderBox = true;
            vp.vertical = vpVertical;
            vp.vrl = vpWm == "vertical-rl";
            v.style.remove("writing-mode");
            if (auto w = "width" in v.style)
                if (*w != "max-content")
                    vp.lay.w = sizing(*w);
            if (auto h = "height" in v.style)
                if (*h != "max-content")
                    vp.lay.h = sizing(*h);
            foreach (k, _; v.style)
                if (k != "width" && k != "height")
                    throw new Unsupported("viewport property " ~ k);
            vp.kids = [d];
            // Round 2: an absolutely positioned root with both vertical insets fills the viewport's height
            auto rs = fromTree(fx["fixture"]).style;
            bool set(string k) => rs.get(k, "auto").strip != "auto";
            if (rs.get("position", "") == "absolute" && !set("height") && set("top") && set("bottom")
                && vp.lay.h.mode == SizeMode.fixed)
                d.lay.h = Sizing.fixed(vp.lay.h.value - px(rs["top"]) - px(rs["bottom"])
                    - px(rs.get("margin-top", "0px")) - px(rs.get("margin-bottom", "0px")));
        }
    }
    catch (Unsupported u)
        return FxResult(FxResult.Status.skip, u.msg);
    catch (ConvException c)
        return FxResult(FxResult.Status.skip, "value: " ~ c.msg);
    int[4][] want;
    foreach (n; fx["expected"]["edges"].array)
        want ~= [cast(int) n[0].integer, cast(int) n[1].integer, cast(int) n[2].integer, cast(int) n[3].integer];
    const exact = fx["exact"].type == JSONType.true_;
    try
    {
        enum W = 4_000_000, H = 4_000_000; // layout units (62 500 px)
        ui.reset();
        ui.layoutScale = S; // Round 2: 1/64 px layout units, px edges out
        ui.surface = Surface(W, H, Backend.terminal);
        ui.theme = null;
        ui.intrinsicCache = cache;
        scope (exit) ui.intrinsicCache = true;
        const top = vp !is null ? vp : d;
        cast(void) ui.frame(Env(), (*ui).box(layout: Lay(dir: Dir.stack, w: Sizing.fixed(W), h: Sizing.fixed(H)),
            children: buildFx(*ui, top)));
        ui.layOut(W, H);
        Node root = Node(ui.kidsOf(Node(0))[0]);
        if (vp !is null)
            root = Node(ui.kidsOf(root)[0]);
        const got = ourEdges(*ui, root, d);
        gotEdges = got.dup;
        violations = ui.agreementViolations;
        // Round 2: a tier fixture is held to its range per edge and its line counts, not the edge rule
        if (auto t = "tier" in fx["expected"].object)
        {
            const why = tierGate(*ui, root, d, *t);
            return why.length ? FxResult(FxResult.Status.fail, why) : FxResult(FxResult.Status.pass);
        }
        if (got.length != want.length)
            return FxResult(FxResult.Status.fail, format("%s elements, the golden %s", got.length, want.length));
        string diffs;
        foreach (i, g; got)
        {
            const e = want[i];
            bool ok = true;
            foreach (k; 0 .. 4)
                ok = ok && (exact ? g[k] == e[k] : g[k] - e[k] <= 1 && e[k] - g[k] <= 1);
            if (!ok)
                diffs ~= format(" [%s] got %s want %s", i, g, e);
        }
        return diffs.length ? FxResult(FxResult.Status.fail, diffs) : FxResult(FxResult.Status.pass);
    }
    catch (Throwable t)
    {
        if (debugThrow)
            throw t;
        return FxResult(FxResult.Status.fail, "crash: " ~ t.msg);
    }
}

/// Debugging aid: rethrow a crash (`zz_debug2`).
bool debugThrow;

// ── Round 2: the fractional-font tier (`fixtures/oracle/SCHEMA.md`, "The fractional-font tier") ──

/// Round 2: the tier's signed errors from the median at every gated edge where the voters are not all
/// integral, horizontal (`l`, `r`) and vertical (`t`, `b`): ours, and each voter's own (the bias check).
struct TierBias
{
    double[] h, v;
    double[][string] voterH, voterV;
    size_t fixtures;
}

/// Round 2: where `runOracleFixture` adds a tier fixture's errors (null: nowhere).
TierBias* tierSink;

/// The unrounded rects of the built fixture (px), pre-order as `collect`, with each node and its `FxD`.
private void collectNodes(ref const Ui ui, Node n, const(FxD) d, ref double[4][] rects, ref Node[] nodes,
    ref const(FxD)[] ds) @safe
{
    if (!d.anon)
    {
        const r = ui.layoutRectOf(n);
        const s = cast(double) ui.layoutScale;
        rects ~= [r.x / s, r.y / s, (r.x + r.w) / s, (r.y + r.h) / s];
        nodes ~= n;
        ds ~= d;
    }
    if (!d.hasKids)
        return;
    foreach (i, k; ui.kidsOf(n))
        collectNodes(ui, Node(k), d.kids[i], rects, nodes, ds);
}

/**
Round 2: the tier gate for one fixture: every unrounded edge (relative to the root's unrounded top-left)
within `expected.tier.lo` … `hi` (1e-6 slack), and every element's line count equal to
`expected.tier.lines` (a line box's count, `Lines`; a text leaf's at its width). Adds the bias check's
errors to `tierSink`. Empty: it passes.
*/
private string tierGate(ref const Ui ui, Node root, const(FxD) d, const JSONValue t) @trusted
{
    double[4][] rects;
    Node[] nodes;
    const(FxD)[] ds;
    collectNodes(ui, root, d, rects, nodes, ds);
    double v(const JSONValue x) => x.type == JSONType.integer ? x.integer : x.type == JSONType.uinteger ? x.uinteger : x.floating;
    const lo = t["lo"].array, hi = t["hi"].array, med = t["median"].array;
    if (rects.length != lo.length)
        return format("%s elements, the tier %s", rects.length, lo.length);
    const o = rects[0];
    string diffs;
    foreach (i, r; rects)
        foreach (k; 0 .. 4)
        {
            const e = r[k] - o[k % 2];
            if (e < v(lo[i][k]) - 1e-6 || e > v(hi[i][k]) + 1e-6)
                diffs ~= format(" [%s.%s] %.3f not in [%.3f, %.3f]", i, "ltrb"[k], e, v(lo[i][k]), v(hi[i][k]));
        }
    foreach (pair; t["lines"].array)
    {
        const i = cast(size_t) pair[0].integer, want = pair[1].integer;
        const got = i < ds.length && ds[i].isLines ? ui[nodes[i]].result : -1;
        if (got != want)
            diffs ~= format(" [%s] %s lines, want %s", i, got, want);
    }
    if (tierSink !is null)
    {
        tierSink.fixtures++;
        const voters = t["voters"].array;
        foreach (i, r; rects)
            foreach (k; 0 .. 4)
            {
                bool integral = true;
                foreach (vt; voters)
                {
                    const x = v(t["edges"][vt.str][i][k]);
                    integral = integral && x == floor(x);
                }
                if (integral)
                    continue;
                const m = v(med[i][k]);
                auto ours = k % 2 ? &tierSink.v : &tierSink.h;
                *ours ~= r[k] - o[k % 2] - m;
                foreach (vt; voters)
                {
                    auto byV = k % 2 ? &tierSink.voterV : &tierSink.voterH;
                    (*byV)[vt.str] ~= v(t["edges"][vt.str][i][k]) - m;
                }
            }
    }
    return diffs;
}

/// Runs every shard of an oracle corpus (`fixtures/oracle/<corpus>/shard-*.jsonl`).
FxResult[string] runOracleCorpus(string corpus, string base = "oracle/") @trusted
{
    import std.file : dirEntries, readText, SpanMode;
    import std.string : lineSplitter;
    auto ui = new Ui;
    FxResult[string] r;
    foreach (string f; dirEntries(fixtureDir ~ base ~ corpus, "shard-*.jsonl", SpanMode.shallow))
    {
        bool header = true;
        foreach (line; readText(f).lineSplitter)
        {
            if (line.strip.length == 0)
                continue;
            const fx = parseJSON(line);
            if (header)
            {
                assert(fx["schema"].str == "sparkles.css-grid-oracle/1", "unknown oracle schema");
                header = false;
                continue;
            }
            auto res = runOracleFixture(fx, ui);
            if (res.status == FxResult.Status.fail || res.status == FxResult.Status.skip)
                res.outOfScope = scopeOf(fx, res.why);
            r[fx["name"].str] = res;
        }
    }
    return r;
}

// ── Round 2: fluid lengths (Utopia's form) ──────────────────────────────────

private bool isCalc(string v) @safe => v.strip.startsWith("calc(");

/**
`calc(Apx + B * (100cqi - Fpx) / D)` (or `- B`): a length linear in the query
container's inline size, A at F px and A + B at F + D px, unclamped — the
form Utopia's `--step-*`/`--space-*` take with `--fluid-screen: 100cqi`.
In layout units (1/`S` px).
*/
private Len calcLen(string v) @safe
{
    import std.string : replace;
    auto s = v.strip[5 .. $ - 1].replace(" ", "");
    // A px ± B * ( 100cqi - F px ) / D
    const p = s.indexOf("px");
    if (p < 0)
        throw new Unsupported("calc " ~ v);
    const a = s[0 .. p].to!double;
    s = s[p + 2 .. $];
    const sign = s[0] == '-' ? -1.0 : 1.0;
    const star = s.indexOf("*");
    const open = s.indexOf("(100cqi-"), close = s.indexOf("px)/");
    if (star < 0 || open < 0 || close < 0)
        throw new Unsupported("calc " ~ v);
    const b = sign * s[1 .. star].to!double;
    const f = s[open + 8 .. close].to!double;
    const dd = s[close + 4 .. $].to!double;
    return Len.linear64(toLu(a * S), toLu((a + b) * S), cast(int) (f * S), cast(int) ((f + dd) * S), Basis.container);
}

/// A fluid border on side `i` (top, right, bottom, left) becomes that side's padding (no other there).
private void fluidSide(ref Lay lay, size_t i, Len l, string[string] st, string side) @safe
{
    if (("padding-" ~ side) in st || "padding" in st)
        throw new Unsupported("fluid border beside padding");
    final switch (i)
    {
        case 0: lay.padTop = l; break;
        case 1: lay.padRight = l; break;
        case 2: lay.padBottom = l; break;
        case 3: lay.padLeft = l; break;
    }
}

/**
Round 2: one engine's vote as the expectation (`votes.<engine>.nodes`, parent-relative and
unrounded): its edges, rounded, within 1 px (the inexact rule). For corpora whose
engines agree only within rounding, so the vote calls them disputed (the Utopia demo).
*/
FxResult runAgainstVote(const JSONValue fx, string engine, Ui* ui) @trusted
{
    const nodes = fx["votes"][engine]["nodes"].array;
    double v(const JSONValue x) => x.type == JSONType.integer ? x.integer : x.type == JSONType.uinteger ? x.uinteger : x.floating;
    JSONValue[] edges;
    size_t at;
    void walk(const JSONValue t, double px, double py)
    {
        const e = nodes[at++].array;
        const x = px + v(e[0]), y = py + v(e[1]);
        edges ~= JSONValue([roundHalfUp(x), roundHalfUp(y), roundHalfUp(x + v(e[2])), roundHalfUp(y + v(e[3]))]);
        if ("children" in t.object)
            foreach (c; t["children"].array)
                if (c.type == JSONType.object)
                    walk(c, x, y);
    }
    walk(fx["fixture"], 0, 0);
    JSONValue f = parseJSON(fx.toString);
    f["expected"] = JSONValue(["edges": JSONValue(edges)]);
    f["exact"] = JSONValue(false);
    return runOracleFixture(f, ui);
}

// ── Round 2: the cascaded styles of the WPT and Ladybird corpora ────────────

/// Properties that do not move a box (painting, text shaping Ahem ignores, fragmentation without a
/// fragmentainer): accepted whatever their value.
private immutable string[] paintOnly = [
    "background-image", "background-size", "background-repeat", "background-position-x", "background-position-y",
    "background-origin", "background-clip", "background-attachment", "border-top-color", "border-right-color",
    "border-bottom-color", "border-left-color", "border-image-source", "border-image-slice", "border-image-width",
    "border-image-outset", "border-image-repeat", "outline-color", "outline-width", "outline-style", "outline-offset",
    "font-style", "font-variant-caps", "font-variant-ligatures", "font-variant-numeric", "font-variant-east-asian",
    "font-variant-alternates", "font-variant-position", "font-variant-emoji", "font-weight", "font-stretch",
    "font-kerning", "font-feature-settings", "font-variation-settings", "font-language-override",
    "font-optical-sizing", "unicode-bidi", "transform", "text-orientation", "-webkit-text-orientation",
    "break-inside", "break-before", "break-after", "column-span", "column-fill", "vertical-align", "id",
    "-webkit-box-orient",
];

/**
Maps a cascaded style onto the subset the harness lowers: logical properties to physical ones
(by the element's writing mode and direction, inherited), no-op values dropped, inline display
types blockified (a grid item or the root is blockified anyway), border sides whose style is
`none` given no width. Anything left that changes layout is rejected later as unsupported.
*/
private void normalize(FxElem e, bool root, bool rtlIn, bool vertIn, bool vrlIn, bool item = false) @safe
{
    auto st = e.style;
    foreach (k; paintOnly)
        st.remove(k);
    // `initial`: the initial value (16 px for a font size), which the harness's defaults are
    foreach (k; st.keys)
        if (st[k].strip == "initial")
        {
            if (k == "font-size")
                st[k] = "16px";
            else
                st.remove(k);
        }
    bool drop(string k, string[] ok)
    {
        if (auto v = k in st)
        {
            if (!ok.canFind((*v).strip))
                return false;
            st.remove(k);
        }
        return true;
    }
    // (the reason names the property: it decides the fixture's scope, `scopeOf`)
    // size containment (`size`, `strict`, `inline-size`) sizes a box as if empty: no change when its sizes are fixed
    if (auto c = "contain" in st)
    {
        bool fixedPx(string k) => k in st && st[k].strip.endsWith("px");
        const ws = (*c).split;
        const sizeC = ws.canFind("size") || ws.canFind("strict"), inl = ws.canFind("inline-size");
        if ((sizeC && fixedPx("width") && fixedPx("height")) || (inl && !sizeC && fixedPx("width")))
            st.remove("contain"); // (`independent` read it already)
    }
    static immutable string[2][] limited = [["font-size-adjust", "none"], ["text-indent", "0 0px"], ["float", "none"],
        ["clear", "none"], ["column-count", "auto"], ["column-width", "auto"], ["-webkit-line-clamp", "none"],
        ["column-wrap", "auto nowrap"], ["column-height", "auto"], ["scrollbar-gutter", "auto stable"],
        ["contain", "none style paint layout content"]];
    // Round 2: a grid or flex item does not float, and takes no clearance (css-grid-2 §3.1, css-flexbox-1 §3):
    // its `float` and `clear` compute as specified but do nothing
    if (item)
    {
        st.remove("float");
        st.remove("clear");
    }
    // Round 2: a floated root is alone in its block: a shrink-to-fit box at the line's start (CSS 2 §10.3.5)
    if (root && st.get("float", "none").strip != "none")
    {
        st.remove("float");
        st.remove("clear");
        if (st.get("width", "auto").strip == "auto")
            st["width"] = "fit-content";
    }
    foreach (p; limited)
        if (!drop(p[0], p[1].split(" ")))
            throw new Unsupported("layout property beyond the subset: " ~ p[0]);
    if (auto v = "font-family" in st)
    {
        const f = (*v).strip.toLower;
        if (f != "ahem" && f != "monospace" && e.text.strip.length)
            throw new Unsupported("font-family " ~ f ~ " (not Ahem) with text");
        if (f != "monospace") // Round 2: kept: its glyphs are narrower (`fontAdvance`)
            st.remove("font-family");
    }
    if (auto v = "display" in st)
    {
        const dv = (*v).strip;
        // an inline-level root shrinks to fit (it sits on a line of the viewport's block)
        if (root && dv.startsWith("inline") && "width" !in st)
            st["width"] = "fit-content";
        // Round 2: so does an absolutely positioned root without both horizontal insets (shrink-to-fit;
        // a fixed one too: the viewport is its containing block)
        if (root && ["absolute", "fixed"].canFind(st.get("position", "")) && st.get("width", "auto") == "auto"
            && !(st.get("left", "auto") != "auto" && st.get("right", "auto") != "auto"))
            st["width"] = "fit-content";
        if (dv == "inline-grid")
            st["display"] = "grid";
        else if (dv == "inline-block" || dv == "flow-root")
            st["display"] = "block";
        else if (dv == "inline-flex")
            st["display"] = "flex";
    }
    // the element's own writing mode and direction (they apply to its own logical properties)
    bool vert = vertIn, vrl = vrlIn, rtl = rtlIn;
    if (auto v = "writing-mode" in st)
    {
        vert = (*v).strip != "horizontal-tb";
        vrl = (*v).strip == "vertical-rl";
    }
    if (auto v = "direction" in st)
        rtl = (*v).strip == "rtl";
    // logical sides: inline-start/end, block-start/end
    const string iS = vert ? (rtl ? "bottom" : "top") : (rtl ? "right" : "left");
    const string iE = vert ? (rtl ? "top" : "bottom") : (rtl ? "left" : "right");
    const string bS = vert ? (vrl ? "right" : "left") : "top";
    const string bE = vert ? (vrl ? "left" : "right") : "bottom";
    void map(string from, string to)
    {
        if (auto v = from in st)
        {
            st[to] = *v;
            st.remove(from);
        }
    }
    foreach (p; ["padding", "margin"])
    {
        map(p ~ "-inline-start", p ~ "-" ~ iS);
        map(p ~ "-inline-end", p ~ "-" ~ iE);
        map(p ~ "-block-start", p ~ "-" ~ bS);
        map(p ~ "-block-end", p ~ "-" ~ bE);
    }
    map("border-inline-start-width", "border-" ~ iS ~ "-width");
    map("border-inline-end-width", "border-" ~ iE ~ "-width");
    map("border-block-start-width", "border-" ~ bS ~ "-width");
    map("border-block-end-width", "border-" ~ bE ~ "-width");
    map("inline-size", vert ? "height" : "width");
    map("block-size", vert ? "width" : "height");
    map("min-inline-size", vert ? "min-height" : "min-width");
    map("max-inline-size", vert ? "max-height" : "max-width");
    map("min-block-size", vert ? "min-width" : "min-height");
    map("max-block-size", vert ? "max-width" : "max-height");
    // a side whose border style draws nothing has no width
    foreach (sd; ["top", "right", "bottom", "left"])
        if (auto s = ("border-" ~ sd ~ "-style") in st)
        {
            if ((*s).strip == "none" || (*s).strip == "hidden")
                st["border-" ~ sd ~ "-width"] = "0";
            st.remove("border-" ~ sd ~ "-style");
        }
    e.style = st;
}

/// Round 2: `box-sizing: content-box`: a fixed (or min/max) size names the content box, so the
/// border box adds the padding and border. Fluid or percentage insets cannot be added here.
private void contentToBorderBox(ref Lay lay) @safe
{
    if (lay.padTop.isSet || lay.padBottom.isSet || lay.padLeft.isSet || lay.padRight.isSet || lay.padX.isSet || lay.padY.isSet)
    {
        if (lay.w.mode == SizeMode.fixed || lay.h.mode == SizeMode.fixed)
            throw new Unsupported("content-box with fluid padding");
        return;
    }
    // Round 2: what resolves only at layout (a percentage padding; a percentage min/max size's padding and
    // border) the core adds itself (`Lay.contentBox`)
    const pctH = (lay.padPctMask & (Margin.L | Margin.R)) != 0, pctV = (lay.padPctMask & (Margin.T | Margin.B)) != 0;
    // (a scrollbar's gutter is taken from the content box, not added to it: css-overflow-3 §3)
    const ih = lay.pad.l + lay.pad.r - lay.gutter.l - lay.gutter.r, iv = lay.pad.t + lay.pad.b - lay.gutter.t - lay.gutter.b;
    void add(ref Sizing s, int inset, bool pct, bool limit)
    {
        if (s.mode == SizeMode.fixed && !s.len.isSet)
            s.value += inset;
        else if (s.mode == SizeMode.fixed && pct)
            throw new Unsupported("content-box fluid size with percentage padding");
        else if (s.mode == SizeMode.percent && (inset || pct))
        {
            if (!limit)
                throw new Unsupported("content-box percentage size with padding or border");
            lay.contentBox = true;
        }
    }
    add(lay.w, ih, pctH, false);
    add(lay.h, iv, pctV, false);
    add(lay.minW, ih, pctH, true);
    add(lay.maxW, ih, pctH, true);
    add(lay.minH, iv, pctV, true);
    add(lay.maxH, iv, pctV, true);
    if (lay.padPctMask)
        lay.contentBox = true;
}

// ── Round 2: scope (the owner's decision, 2026-11-30) ───────────────────────

/**
Round 2: the formatting modes outside CSS Grid compliance a failing or skipped fixture needs (the owner's
scope decision, 2026-11-30), joined with `+`, or `null` when it is in scope. Part A's label decides
(`outOfScope` on the record, `SCHEMA.md`: decided from the fixture tree, absent when in scope). Before the
labels landed, a classifier by skip reason and round 2's inline failure clusters stood in; with them, a
fixture part A leaves in scope is in scope whatever the harness skipped it for.
*/
string scopeOf(const JSONValue fx, string why) @trusted
{
    string m;
    if (auto s = "outOfScope" in fx.object)
        foreach (x; s.array)
            m ~= (m.length ? "+" : "") ~ x.str;
    return m.length ? m : null;
}

/// Round 2: `P%` or `calc(P% + Lpx)` / `calc(P% - Lpx)` as (P, L px); false when it is neither.
private bool pctCalc(string v, out double p, out double l) @safe
{
    v = v.strip;
    l = 0;
    if (v.endsWith("%") && !v.startsWith("calc("))
    {
        p = v[0 .. $ - 1].to!double;
        return true;
    }
    if (!v.startsWith("calc(") || !v.endsWith(")"))
        return false;
    auto t = v[5 .. $ - 1].split;
    if (t.length != 3 || !t[0].endsWith("%") || (t[1] != "+" && t[1] != "-") || !t[2].endsWith("px"))
        return false;
    p = t[0][0 .. $ - 1].to!double;
    l = t[2][0 .. $ - 2].to!double * (t[1] == "-" ? -1 : 1);
    return true;
}

/**
Round 2: the root's percentage lengths (`P%`, `calc(P% ± Lpx)`) in a block viewport resolve here, against
the viewport's fixed width (sizes, padding) or height (heights); against an `auto` viewport height a
percentage height is `auto` (min `auto`, max `none`), as CSS 2 §10.5 has it.
*/
private void rootPercentages(FxElem root, string[string] vs) @safe
{
    static double pxOf(string v) => v.strip.endsWith("px") ? v.strip[0 .. $ - 2].to!double : double.nan;
    const vw = pxOf(vs.get("width", "auto")), vh = pxOf(vs.get("height", "auto"));
    alias parse = pctCalc;
    foreach (k; root.style.keys)
    {
        const vertical = k == "height" || k == "min-height" || k == "max-height";
        const horizontal = k == "width" || k == "min-width" || k == "max-width" || k.startsWith("padding-");
        double p, l;
        if ((!vertical && !horizontal) || root.style[k].strip.split.length > 1 && !root.style[k].strip.startsWith("calc(")
            || !parse(root.style[k], p, l))
            continue;
        const basis = vertical ? vh : vw;
        if (basis != basis) // NaN: an indefinite height
            root.style[k] = k == "max-height" ? "none" : "auto";
        else
            root.style[k] = format("%spx", basis * p / 100 + l);
    }
}
