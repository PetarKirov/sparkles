/**
Q2: CSS Grid as a custom layout (not a primitive), with subgrid through the
core's cross-element participation.

Follows CSS Grid Level 2's track sizing algorithm (§12.3–§12.8:
https://www.w3.org/TR/css-grid-2/#algo-track-sizing) — initialise, the five
intrinsic steps (non-spanning items, spanning items by span with the six
sub-steps, items crossing flexible tracks with flex-ratio distribution,
infinite growth limits), distribute-extra-space with planned increases,
limits, the non-affected and beyond-limits steps and the infinitely-growable
flag, maximise, expand flexible tracks (find the size of an fr), stretch
`auto` tracks — and §8.5's placement algorithm (sparse and dense, row and
column flow). Sizes are fixed point (×64) until the last step, which rounds
whole tracks with the backend's rule. Deviations are listed in NOTES.md.
*/
module grid;

import uicore;
import fluid;

// ── vocabulary ──────────────────────────────────────────────────────────────

/// A track sizing function's kind.
enum TF : ubyte { auto_, fixed, percent, flex, minContent, maxContent, fitContent }

/// One sizing function: `fixed`/`fitContent` carry a `Len` (px or fluid),
/// `percent` a percentage, `flex` a factor ×100.
struct TrackFn
{
    TF kind;
    Len len;
    int value;
    bool pct; // Round 2: `fit-content(<percentage>)`: `value` is the percentage
}

/// A track: `minmax(min, max)`. `Track.init` is `auto`.
struct Track
{
    TrackFn min, max;
}

@safe pure nothrow @nogc
{
    TrackFn fnPx(int v) => TrackFn(TF.fixed, Len.px(v));
    TrackFn fnLen(Len l) => TrackFn(TF.fixed, l);
    TrackFn fnPct(int p) => TrackFn(TF.percent, Len.init, p * 100);
    /// Round 2: a percentage in hundredths (`6.5%`: 650)
    TrackFn fnPctX100(int p100) => TrackFn(TF.percent, Len.init, p100);
    /// Round 2: `calc(P% ± L)`, the percentage in hundredths plus a length (css-values-4 §10.12); a
    /// percentage of an indefinite size makes the whole sum `auto` (css-grid-2 §7.2.1)
    TrackFn fnPctPlus(int p100, Len l) => TrackFn(TF.percent, l, p100);
    TrackFn fnFr(int x100 = 100) => TrackFn(TF.flex, Len.init, x100);
    TrackFn fnAuto() => TrackFn(TF.auto_);
    TrackFn fnMinContent() => TrackFn(TF.minContent);
    TrackFn fnMaxContent() => TrackFn(TF.maxContent);

    Track px(int v) => Track(fnPx(v), fnPx(v));
    Track len(Len l) => Track(fnLen(l), fnLen(l));
    Track pct(int p) => Track(fnPct(p), fnPct(p));
    /// `1fr` is `minmax(auto, 1fr)`.
    Track fr(int x100 = 100) => Track(fnAuto(), fnFr(x100));
    Track autoTrack() => Track.init;
    Track minContent() => Track(fnMinContent(), fnMinContent());
    Track maxContent() => Track(fnMaxContent(), fnMaxContent());
    /// `fit-content(l)`: `minmax(auto, min(max-content, max(auto, l)))`.
    Track fitContent(Len l) => Track(fnAuto(), TrackFn(TF.fitContent, l));
    Track minmax(TrackFn a, TrackFn b) => Track(a, b);
}

enum RepeatMode : ubyte { none, autoFill, autoFit }

/// `repeat(auto-fill | auto-fit, tracks…)` inserted before template index `at`.
struct AutoRepeat
{
    RepeatMode mode;
    uint at;
    const(Track)[] tracks;
    /// Round 2: line names inside the repeat (`[a] 10px [b]`: length tracks + 1), and right after it.
    const(string[])[] names;
    const(string)[] after;
}

/// `grid-auto-flow`.
enum Flow : ubyte { row, column, rowDense, columnDense }

/// `justify-items`/`align-items`/`-self` (normal: inherit, then stretch).
enum GA : ubyte { normal, start, end, center, stretch, baseline, selfStart, selfEnd, lastBaseline /* Round 2 */ }

/// `justify-content`/`align-content` (normal behaves as stretch).
enum Content : ubyte { normal, start, end, center, stretch, spaceBetween, spaceAround, spaceEvenly }

// ── item placement (per-child `LayoutData`) ─────────────────────────────────

/// `grid-column: col / colEnd` with `span colSpan` (lines are 1-based,
/// negative counts from the end of the explicit grid, 0 is auto), the same
/// for rows, and self-alignment.
LayoutData cell(short col = 0, short row = 0, ubyte colSpan = 0, ubyte rowSpan = 0, short colEnd = 0,
    short rowEnd = 0, GA justify = GA.normal, GA align_ = GA.normal) @safe pure nothrow @nogc
    => LayoutData((col & 0xFFFF) | (colEnd << 16), (row & 0xFFFF) | (rowEnd << 16),
        colSpan | (rowSpan << 8) | (justify << 16) | (align_ << 20), 0);

/// `grid-area: name`.
LayoutData area(scope const(char)[] name, GA justify = GA.normal, GA align_ = GA.normal) @safe pure nothrow @nogc
    => LayoutData(0, 0, (justify << 16) | (align_ << 20) | (1 << 24), nameHash(name));

private int nameHash(scope const(char)[] s) @safe pure nothrow @nogc
{
    uint h = 2166136261;
    foreach (c; s)
        h = (h ^ c) * 16777619;
    return cast(int) h;
}

// ── the layout ──────────────────────────────────────────────────────────────

/// A CSS grid's params. Round 1: arrays (tracks, areas) are copied into the
/// frame with the params (`Ui.keep`), so a caller may build them anywhere.
struct Grid
{
    const(Track)[] cols, rows;            // grid-template-columns / -rows
    AutoRepeat colRepeat, rowRepeat;      // the one auto-repeat per axis
    Track autoCols, autoRows;             // grid-auto-columns / -rows (auto)
    /// Round 2: a multi-track `grid-auto-columns`/`-rows` (when set, instead of the one track): implicit
    /// tracks after the explicit grid cycle through it from the first, those before from the last
    const(Track)[] autoColList, autoRowList;
    const(string)[] areas;                // grid-template-areas: "a a b", "c c b"
    /// Round 2: line names of the template, per template line (`colNames[k]`: line k + 1); a subgrid's
    /// own (`subgrid [a] [b]`) name its lines from the first
    const(string[])[] colNames, rowNames;
    /// Round 2: a subgrid's names after its `repeat(auto-fill, [names]…)` (`colRepeat` with no tracks):
    /// the repeat fills the span between these and `colNames`
    const(string[])[] colNamesPost, rowNamesPost;
    Len colGap, rowGap;                   // gaps (px, fluid or tokens); unset on a subgrid: the parent's
    Flow flow;
    GA justifyItems, alignItems;
    bool justifyItemsSafe, alignItemsSafe; // Round 2: `justify-items`/`align-items: safe …`, for items left `normal`
    Content justifyContent, alignContent;
    bool subCols, subRows;                // grid-template-columns/-rows: subgrid
    bool rtl;                             // Round 1: direction: rtl (line 1 on the right)
    bool justifySafe, alignSafe;          // Round 1: `safe` content alignment (overflow aligns to start)
    /// Round 2: a percentage gap (×100) of the content box (indefinite: 0); with `colGap`/`rowGap` set
    /// too, `calc(P% + L)`: their sum
    int colGapPct = -1, rowGapPct = -1;

    /// Q2:participation: a subgrid joins its nearest `Grid` ancestor.
    alias Host = Grid;
    static bool participates(in Grid p) @safe pure nothrow @nogc => p.subCols || p.subRows;
    /// Round 2: a subgrid's own size is ignored in the axes it subgrids (its columns: its inline axis).
    static ubyte hostSized(in Grid p) @safe pure nothrow @nogc => cast(ubyte) ((p.subCols ? 1 : 0) | (p.subRows ? 2 : 0));
    /// Children's fit sizes are not read: the grid asks min/max-content itself.
    enum rawKids = true;
    /// Round 2: its absolutely positioned children are placed in grid areas (§10.1).
    enum placesAbsolute = true;

    static Measured measure(in Grid p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        GridOut o;
        const w = c.boundedW ? c.maxW : -1;
        // Round 2: a fixed height sizes the rows here too (an orthogonal item's width follows its row)
        const hs = ctx.heightOf(ctx.selfElem);
        const ins = ctx.insetOf(ctx.selfElem);
        const availH = hs.mode == SizeMode.fixed && anyOrthogonal(kids.length, ctx)
            ? max(0, ctx.clampOf(ctx.selfElem, true, hs.value) - ins.t - ins.b) : -1;
        solve(o, instOf(p, ctx.selfElem, ctx.fromHost), w, w < 0 ? Cons.maxContent : Cons.definite, availH, true, ctx);
        return Measured(c.boundedW ? c.maxW : o.width, o.height, o.baseline, o.last);
    }

    static int intrinsic(in Grid p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        GridOut o;
        // Round 2: a fixed height sizes the rows (they matter when an item's width follows its row)
        const hs = ctx.heightOf(ctx.selfElem);
        const ins = ctx.insetOf(ctx.selfElem);
        const availH = hs.mode == SizeMode.fixed ? max(0, ctx.clampOf(ctx.selfElem, true, hs.value) - ins.t - ins.b) : -1;
        solve(o, instOf(p, ctx.selfElem, ctx.fromHost), -1,
            which == Intrinsic.minContent ? Cons.minContent : Cons.maxContent, availH, false, ctx);
        return o.width;
    }

    static void arrange(in Grid p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        GridOut o;
        const inst = instOf(p, ctx.selfElem, ctx.fromHost);
        // Round 2: an auto height is indefinite for sizing, but the rows align (and an fr or auto row
        // stretches) in the height the core gave it after its min/max clamped the measured one
        solve(o, inst, inner.w, Cons.definite, ctx.heightDefinite ? inner.h : -1, true, ctx, inner.h);
        const rtl = p.rtl || ctx.rtl; // Round 2: or inherited (`Env.rtl`)
        size_t k;
        foreach (ref it0; o.items)
        {
            while (k < kids.length && ctx.floatingOf(ctx.kid(k)))
                k++;
            if (k >= kids.length)
                break;
            const i = k++;
            const ax = o.colPos[it0.c0], aw = o.colPos[it0.c0 + it0.cs - 1] + o.colSize[it0.c0 + it0.cs - 1] - ax;
            Placed it = it0; // Round 2: percentage margins resolve against the area's width
            it.m = it0.m.resolved(aw);
            ctx.cbOf(it.e, aw); // and percentage padding
            const ay = o.rowPos[it.r0], ah = o.rowPos[it.r0 + it.rs - 1] + o.rowSize[it.r0 + it.rs - 1] - ay;
            ctx.relativeCbOf(it.e, aw, ah); // Round 2: relative offsets' percentages are of the area
            const sub = subOf(it, ctx);
            // Round 1: a subgrid fills its area only in the axes it subgrids; in the other it is an item
            // (Round 2: the axes as ours, for an orthogonal one)
            const sm = sub !is null ? subMap(it.e, ctx) : SubMap.init;
            const sC = sub !is null && subC(*sub, sm), sR = sub !is null && subR(*sub, sm);
            // (Round 2: its margins inside the area)
            const w = sC ? aw - marS(it.m, false) - marE(it.m, false) : itemW(it, aw, ctx, ah);
            const h = sR ? ah - marS(it.m, true) - marE(it.m, true) : itemH(it, w, ah, ctx);
            kids[i].w = w;
            kids[i].h = h;
            // Round 2: a stretched item's height (or a subgridded one) is definite for its own layout
            kids[i].definiteH = sR || (it.align_ == GA.stretch && !autoS(it.m, true)
                && !autoE(it.m, true) && ctx.heightOf(it.e).mode == SizeMode.fit) || ctx.heightOf(it.e).mode == SizeMode.percent;
            const ja = sC ? GA.start : it.justify;
            // Round 2: margins (auto ones absorb free space) before self-alignment; rtl mirrors the margins too
            const mirrored = rtl ? Margin(it.m.r, it.m.t, it.m.l, it.m.b,
                cast(ubyte) ((it.m.autos & ~(Margin.L | Margin.R)) | (it.m.autos & Margin.L ? Margin.R : 0)
                    | (it.m.autos & Margin.R ? Margin.L : 0))) : it.m;
            const x = ax + (sC ? marS(mirrored, false) : placeIn(ja, aw, w, mirrored, false, it.jshim, it.jSafe));
            kids[i].x = rtl ? inner.w - x - w : x; // Round 1: direction: rtl mirrors the columns
            kids[i].y = ay + (sR ? marS(it.m, true) : placeIn(it.align_, ah, h, it.m, true, it.shim, it.aSafe));
            if (sub !is null)
                publishTo(o, it, ctx);
        }
        placeAbsolute(p, o, inner, kids, ctx, rtl, inst.inhC, inst.inhR, hostAxis(inst.host, true).length > 0,
            hostAxis(inst.host, false).length > 0);
    }
}

// ── the solver ──────────────────────────────────────────────────────────────

private enum long inf = long.max / 8;

/// Round 1: implementations may clamp the implicit grid (css-grid-2 §8.4
/// suggests [−10000, 10000]); lines beyond are clamped (AUT25's hard cap).
private enum int lineLimit = 10_000;

/// Round 2: `indefinite` is an auto block size (rows): its free space is indefinite (maximise to the
/// limits, the indefinite fr), but it is no min-/max-content constraint (minimum contributions).
private enum Cons : ubyte { definite, minContent, maxContent, indefinite }

/// One grid being solved: its params, its element, what its host gave it.
private struct Inst
{
    /// Round 3: the params by pointer (they live in the frame arena; a copy of `Grid` was ~400 bytes, made
    /// several times per solve)
    const(Grid)* pp;
    ref const(Grid) p() const return scope @safe pure nothrow @nogc => *pp;
    Elem self;
    const(int)[] host; // [nc, gapC, (start, size)×nc, nr, gapR, (start, size)×nr], border-box relative
    /// Round 2: the host's line names on the lines it hands us, per axis: for each line, a count then
    /// that many name hashes (css-grid-2 §9: a subgrid's lines take its parent's names)
    const(int)[] inhC, inhR;
}

/// Round 2: an `Inst` for a grid with what its host published (positions and inherited names).
private Inst instOf(ref const Grid p, Elem self, const(int)[] host) @safe pure nothrow @nogc
    => Inst(arenaPtr(p), self, host, hostNames(host, true), hostNames(host, false));

/// Round 3: a layout's params (or a subgrid's, read through `paramsOf`) live in the frame arena, valid all
/// frame: an `Inst` may hold their address.
private const(Grid)* arenaPtr(ref const Grid p) @trusted pure nothrow @nogc => &p;

/// Round 2: the name blocks after a publication's positions.
private const(int)[] hostNames(return scope const(int)[] h, bool cols) @safe pure nothrow @nogc
{
    if (h.length == 0)
        return null;
    const nc = h[0];
    const nr = h[2 + 2 * nc];
    size_t at = 4 + 2 * nc + 2 * nr;
    if (h.length <= at)
        return null;
    const lc = h[at];
    if (cols)
        return h[at + 1 .. at + 1 + lc];
    at += 1 + lc;
    return h.length > at ? h[at + 1 .. at + 1 + h[at]] : null;
}

private int nameHash2(scope const(char)[] a, scope const(char)[] b) @safe pure nothrow @nogc
{
    uint h = 2166136261;
    foreach (c; a)
        h = (h ^ c) * 16777619;
    foreach (c; b)
        h = (h ^ c) * 16777619;
    return cast(int) h;
}

private struct GTrack
{
    TF minK, maxK;
    long minV, maxV; // fixed (×64); fitContent: the argument in maxV
    int flex;        // ×100
    long base, limit;
    long planned, inc;
    bool infGrow, collapsed, repeated, frozen, affected, touched, inflexible;
}

/// A placed item (0-based start, span) of one grid.
private struct Placed
{
    Elem e;
    int c0, cs, r0, rs;
    GA justify, align_;
    bool part;   // a subgrid participant of this grid
    long shim;   // baseline shim (×64)
    long jshim;  // Round 2: a row-axis baseline shim (`justify-self: baseline`, ×64)
    Margin m;    // Round 2: its margins (auto sides absorb free space before alignment)
    bool jSafe, aSafe; // Round 2: `safe` self-alignment
    bool jNormal;      // Round 2: `justify-self` is `normal` (`justify` says `stretch`; sized as a block with a ratio)
    const(int)[] namesC, namesR; // Round 2: a subgrid item's spanned lines' names (`nameBlock`)
}

/// An item as one axis' sizing sees it.
private struct AxisItem
{
    Elem e;
    int s, span;
    long padS, padE;      // a subgrid's inset at its edges (§9), ×64
    long gapS, gapE;      // Round 2: half a subgrid's gap difference beside an inner line (±, ×64)
    int otherW = -1;      // rows: the width its height is measured at
    int fixedV = -1;      // an explicit size in this axis
    long shim;
    long minC = -1, maxC = -1; // contributions without pads, ×64 (cached for this solve)
    bool crossesFlex, spansAutoMin, scroll;
    long fixedMaxSum = inf; // §6.6: Σ fixed maxes when it spans only such
    long limitMaxSum = inf; // limited contributions: Σ fixed and fit-content maxes when it spans only such
    int placed = -1;        // index into the grid's items (a direct child), −1 for a subgrid's child
    long inset;             // its padding and border in this axis, ×64 (a floor of its minimum)
    long mar;               // Round 2: its margins in this axis (auto: 0), ×64
    long mar0;              // Round 2: its start margin alone, ×64
    int minSpec = -1;       // Round 2: a specified (non-auto) min-width/-height, px; −1: auto
    bool prefDefinite;      // Round 2: a preferred size that is not auto and does not depend on the area (`min-content`…)
}

private struct GridOut
{
    GTrack[] colT, rowT;
    int[] colSize, colPos, rowSize, rowPos;
    Placed[] items;
    int width, height, baseline = -1;
    int last = -1; // Round 2: the last baseline
    int colGap, rowGap;
    int offC, offR;                 // Round 2: implicit tracks before the explicit grid
    int nC, nR, repAtC = -1, repNC, repAtR = -1, repNR; // Round 2: the explicit grid (for abspos lines)
}

private int min(int a, int b) @safe pure nothrow @nogc => a < b ? a : b;
private int max(int a, int b) @safe pure nothrow @nogc => a > b ? a : b;
private long minL(long a, long b) @safe pure nothrow @nogc => a < b ? a : b;
private long maxL(long a, long b) @safe pure nothrow @nogc => a > b ? a : b;
private int clampI(int v, int lo, int hi) @safe pure nothrow @nogc => v < lo ? lo : v > hi ? hi : v;

/// a·b < c·d for non-negative a, b, c, d, exactly (128-bit).
private bool mulLess(long a, long b, long c, long d) @safe pure nothrow @nogc
{
    static void mul(ulong x, ulong y, out ulong hi, out ulong lo)
    {
        const x0 = x & 0xFFFF_FFFF, x1 = x >> 32, y0 = y & 0xFFFF_FFFF, y1 = y >> 32;
        const p00 = x0 * y0, p01 = x0 * y1, p10 = x1 * y0, p11 = x1 * y1;
        const mid = (p00 >> 32) + (p01 & 0xFFFF_FFFF) + (p10 & 0xFFFF_FFFF);
        lo = (p00 & 0xFFFF_FFFF) | (mid << 32);
        hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
    }
    ulong h1, l1, h2, l2;
    mul(a, b, h1, l1);
    mul(c, d, h2, l2);
    return h1 < h2 || (h1 == h2 && l1 < l2);
}

private struct Decoded
{
    short col, colEnd, row, rowEnd;
    int colSpan, rowSpan;
    GA justify, align_;
    bool isArea;
    int area;
}

private Decoded decode(LayoutData d) @safe pure nothrow @nogc
{
    Decoded r;
    r.col = cast(short) (d.a & 0xFFFF);
    r.colEnd = cast(short) ((d.a >>> 16) & 0xFFFF);
    r.row = cast(short) (d.b & 0xFFFF);
    r.rowEnd = cast(short) ((d.b >>> 16) & 0xFFFF);
    r.colSpan = d.c & 0xFF;
    r.rowSpan = (d.c >> 8) & 0xFF;
    r.justify = cast(GA) ((d.c >> 16) & 0xF);
    r.align_ = cast(GA) ((d.c >> 20) & 0xF);
    r.isArea = ((d.c >> 24) & 1) != 0;
    r.area = d.d;
    return r;
}

/// The explicit grid's named areas: `areas[i]` a row of space-separated names.
private struct Areas
{
    const(string)[] rows;

    /// Round 2: the number of cells (a bound on the area names).
    size_t cells() const scope @safe pure nothrow @nogc => rows.length * colCount;

    /// Round 2: each cell's name (repeats included; `.` cells too).
    void eachName(scope void delegate(scope const(char)[]) @safe pure nothrow @nogc f) const scope @safe pure nothrow @nogc
    {
        foreach (row; rows)
        {
            size_t i;
            while (i < row.length)
            {
                while (i < row.length && row[i] == ' ')
                    i++;
                const st = i;
                while (i < row.length && row[i] != ' ')
                    i++;
                if (i > st)
                    f(row[st .. i]);
            }
        }
    }

    int colCount() const scope @safe pure nothrow @nogc
    {
        if (rows.length == 0)
            return 0;
        int n;
        bool inTok;
        foreach (c; rows[0])
        {
            if (c != ' ' && !inTok)
                n++;
            inTok = c != ' ';
        }
        return n;
    }

    /// The area named by hash `h`: rows [r0, r1), cols [c0, c1); false if absent.
    bool find(int h, out int r0, out int r1, out int c0, out int c1) const scope @safe pure nothrow @nogc
    {
        r0 = c0 = int.max;
        r1 = c1 = -1;
        foreach (ri, row; rows)
        {
            int ci = -1;
            size_t i;
            while (i < row.length)
            {
                while (i < row.length && row[i] == ' ')
                    i++;
                if (i >= row.length)
                    break;
                const st = i;
                while (i < row.length && row[i] != ' ')
                    i++;
                ci++;
                if (nameHash(row[st .. i]) == h)
                {
                    if (cast(int) ri < r0) r0 = cast(int) ri;
                    if (cast(int) ri + 1 > r1) r1 = cast(int) ri + 1;
                    if (ci < c0) c0 = ci;
                    if (ci + 1 > c1) c1 = ci + 1;
                }
            }
        }
        return r1 >= 0;
    }
}

private TrackFn resolvedFn(in TrackFn f, int avail) @safe pure nothrow @nogc
    => f.kind == TF.percent && avail < 0 ? TrackFn(TF.auto_) // % of an indefinite size behaves as auto
        : f.kind == TF.fitContent && f.pct && avail < 0 ? TrackFn(TF.maxContent) : f; // Round 2: fit-content(auto)

private void initTrack(ref GTrack t, in Track tr, int avail, Elem at, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const mn = resolvedFn(tr.min, avail), mx = resolvedFn(tr.max, avail);
    t.minK = mn.kind == TF.flex ? TF.auto_ : mn.kind; // a flexible min is invalid: auto
    t.maxK = mx.kind;
    long val(in TrackFn f)
    {
        if (f.kind == TF.fitContent && f.pct) // Round 2
            return maxL(0, cast(long) avail * lu * f.value / 100);
        if (f.kind == TF.fixed || f.kind == TF.fitContent)
            return maxL(0, ctx.resolve64Of(at, f.len)); // Round 1: a negative size is 0
        if (f.kind == TF.percent) // (hundredths of a percent; Round 2: plus `len` of a `calc(P% ± L)`)
            return maxL(0, cast(long) avail * lu * f.value / 10_000 + (f.len.isSet ? ctx.resolve64Of(at, f.len) : 0));
        return 0;
    }
    t.minV = val(mn);
    t.maxV = val(mx);
    t.flex = mx.kind == TF.flex ? mx.value : 0;
}

/// `<fixed-size>` (css-grid-2 §7.2): what auto-repeat may be combined with.
private bool fixedSize(in Track t) @safe pure nothrow @nogc
{
    bool fixedB(in TrackFn f) => f.kind == TF.fixed || f.kind == TF.percent;
    bool inflexible(in TrackFn f) => f.kind != TF.flex;
    return (fixedB(t.min) && fixedB(t.max)) || (fixedB(t.min) && t.max.kind != TF.fitContent)
        || (inflexible(t.min) && t.min.kind != TF.fitContent && fixedB(t.max));
}

/// Round 1: a template with an auto-repeat is valid only over `<fixed-size>`
/// tracks; an invalid one is `none` (as a browser drops the declaration).
private bool templateValid(in Grid p, bool colsAxis) @safe pure nothrow @nogc
{
    const rep = colsAxis ? p.colRepeat : p.rowRepeat;
    if (rep.mode == RepeatMode.none || rep.tracks.length == 0)
        return true;
    foreach (ref t; colsAxis ? p.cols : p.rows)
        if (!fixedSize(t))
            return false;
    foreach (ref t; rep.tracks)
        if (!fixedSize(t))
            return false;
    return true;
}

/// The explicit track count of one axis (the auto-repeat count from `avail`).
private int explicitCount(in Grid p, bool colsAxis, int avail, long gap64, int areaCount,
    out int repAt, out int repN, Elem at, scope ref LayoutCtx ctx, int maxAvail = -1, int minAvail = -1) @safe pure nothrow @nogc
{
    // Round 2: an indefinite size repeats to fit a definite max size, else to fill a definite min size (§7.2.3.2)
    const fill = avail < 0 && maxAvail < 0 && minAvail >= 0;
    if (avail < 0)
        avail = maxAvail >= 0 ? maxAvail : minAvail;
    repAt = -1;
    repN = 0;
    if (!templateValid(p, colsAxis))
        return areaCount;
    const tmpl = colsAxis ? p.cols : p.rows;
    const rep = colsAxis ? p.colRepeat : p.rowRepeat;
    int n = cast(int) tmpl.length;
    if (rep.mode != RepeatMode.none && rep.tracks.length)
    {
        long count = 1;
        if (avail >= 0)
        {
            // §7.2.3.2: each track at its max if definite, else its min; floored at 1 px (the spec's suggestion)
            long sizeOf(in Track t)
            {
                GTrack g;
                initTrack(g, t, avail, at, ctx);
                const maxDef = g.maxK == TF.fixed || g.maxK == TF.percent;
                const minDef = g.minK == TF.fixed || g.minK == TF.percent;
                long v = maxDef ? (minDef && g.minV > g.maxV ? g.minV : g.maxV) : g.minV;
                return v;
            }
            long one, others;
            foreach (ref t; rep.tracks)
                one += sizeOf(t);
            foreach (ref t; tmpl)
                others += sizeOf(t);
            const nr = cast(long) rep.tracks.length;
            if (one < lu)
                one = lu;
            // others + c·one + (tmpl + c·nr − 1)·gap ≤ avail
            const room = cast(long) avail * lu - others - (cast(long) tmpl.length - 1) * gap64;
            count = fill ? (room + one + nr * gap64 - 1) / (one + nr * gap64)
                : room >= one + nr * gap64 ? room / (one + nr * gap64) : 1;
            if (count < 1)
                count = 1;
            if (count * nr + tmpl.length > lineLimit) // Round 2: at least one repetition; the grid is cut below
                count = max(1, cast(int) ((lineLimit - cast(long) tmpl.length) / nr));
        }
        repAt = rep.at;
        repN = cast(int) count * cast(int) rep.tracks.length;
        n += repN;
    }
    // Round 2: the explicit grid is cut at the line limit (the three engines agree)
    n = n > areaCount ? n : areaCount;
    return n > lineLimit ? lineLimit : n;
}

private Track templateTrack(in Grid p, bool colsAxis, int k, int repAt, int repN) @safe pure nothrow @nogc
{
    if (!templateValid(p, colsAxis))
        return autoTrack(p, colsAxis, k);
    const tmpl = colsAxis ? p.cols : p.rows;
    const rep = colsAxis ? p.colRepeat : p.rowRepeat;
    if (repAt >= 0 && k >= repAt && k < repAt + repN)
        return rep.tracks[(k - repAt) % rep.tracks.length];
    const j = repAt >= 0 && k >= repAt + repN ? k - repN : k;
    if (j >= 0 && j < tmpl.length)
        return tmpl[j];
    return autoTrack(p, colsAxis, j - cast(int) tmpl.length);
}

/// Round 2: implicit track `idx` (0: the first after the explicit grid; −1: the last before it).
private Track autoTrack(in Grid p, bool colsAxis, int idx) @safe pure nothrow @nogc
{
    const list = colsAxis ? p.autoColList : p.autoRowList;
    if (list.length == 0)
        return colsAxis ? p.autoCols : p.autoRows;
    const n = cast(int) list.length;
    return list[((idx % n) + n) % n];
}

/// `[n, gap, (start, size)×n]` from a host's data for one axis, or null.
private const(int)[] hostAxis(scope return const(int)[] host, bool colsAxis) @safe pure nothrow @nogc
{
    if (host.length == 0)
        return null;
    const nc = host[0];
    // Round 2: a host's record is well formed: `LayoutCtx.fromHost` copies it out of the publication store,
    // which moved under a slice of it when a layout published to its own participants (subgrid-baseline-009)
    assert(nc >= 0 && 2 + 2L * nc < host.length, "malformed host data");
    if (colsAxis)
        return nc ? host[0 .. 2 + 2 * nc] : null;
    const at = 2 + 2 * nc;
    const nr = host[at];
    assert(nr >= 0 && at + 2 + 2L * nr <= host.length, "malformed host data");
    return nr ? host[at .. at + 2 + 2 * nr] : null;
}

/// Round 1: the occupied cells of a placement, as a set of (major, minor)
/// cells: memory follows what items cover, not how far out their lines are.
private struct Occupancy
{
    ulong[] slots; // 0: empty
    size_t used;

    static size_t spread(ulong k) @safe pure nothrow @nogc
    {
        k ^= k >> 33;
        k *= 0xff51afd7ed558ccd;
        return cast(size_t) (k ^ (k >> 29));
    }

    static ulong key(int ma, int mi) @safe pure nothrow @nogc
        => (cast(ulong) cast(uint) (ma + 4 * lineLimit) << 32 | cast(uint) (mi + 4 * lineLimit)) + 1;

    bool has(int ma, int mi) const @safe pure nothrow @nogc
    {
        if (slots.length == 0)
            return false;
        const k = key(ma, mi);
        const mask = slots.length - 1;
        for (size_t i = spread(k) & mask; slots[i]; i = (i + 1) & mask)
            if (slots[i] == k)
                return true;
        return false;
    }

    void add(int ma, int mi) @safe pure nothrow @nogc
    {
        const k = key(ma, mi);
        const mask = slots.length - 1;
        size_t i = spread(k) & mask;
        for (; slots[i]; i = (i + 1) & mask)
            if (slots[i] == k)
                return;
        slots[i] = k;
        used++;
    }
}

/**
§8.5 placement. Lines resolve to 0-based line indices relative to the
explicit grid's line 1, which may be negative (implicit tracks before it)
or beyond it; a subgrid's inherited axis (`fixed*`) is clamped to its span.
The steps run in the spec's order: (1) items definite in both axes; (2)
items locked to a major line; (3) the implicit grid's minor extent; (4) the
rest by the auto-placement cursor, sparse or dense. Afterwards every
coordinate is shifted so the implicit grid starts at 0: `offCols`/`offRows`
are the implicit tracks before the explicit grid.
*/
/**
Round 3: placement is a function of the grid's params and children (fixed for the frame), the explicit
grid's size and auto-repeat, the subgridded axes, the line names inherited and the asking layout's writing mode and direction: a grid solved several
times a frame (each measure, intrinsic query and arrange; a subgrid inside every one of its host's
solves) placed its items each time. The placement is memoised per frame under those inputs.
*/
private Placed[] place(in Inst inst, int nCols, int nRows, out int outCols, out int outRows, out int offCols,
    out int offRows, bool fixedCols, bool fixedRows, scope ref LayoutCtx ctx, int repAtC = -1, int repNC = 0,
    int repAtR = -1, int repNR = 0) @safe pure nothrow @nogc
{
    ulong key = mix64(mix64(mix64(cast(uint) nCols, cast(uint) nRows), mix64(cast(uint) (repAtC + 1), cast(uint) repNC)),
        mix64(mix64(cast(uint) (repAtR + 1), cast(uint) repNR), (fixedCols ? 1 : 0) | (fixedRows ? 2 : 0)));
    key = mix64(mix64(key, hashInts(inst.inhC)), hashInts(inst.inhR));
    // (and the layout running: its writing mode and direction orient the accessors placement reads, not
    // which layout it is: a subgrid placed for its host and for itself, at every level of a nesting, shares one)
    const se = ctx.selfEnv();
    key = mix64(key, (se.vertical ? 1 : 0) | (se.vrl ? 2 : 0) | (se.rtl ? 4 : 0));
    if (const m = ctx.memoOf(inst.self, key))
    {
        const head = memoHead(m);
        outCols = head[0];
        outRows = head[1];
        offCols = head[2];
        offRows = head[3];
        auto pl = ctx.alloc!Placed((m.length - head.sizeof) / Placed.sizeof);
        memoItems(pl, m);
        return pl;
    }
    auto pl = placeOnce(inst, nCols, nRows, outCols, outRows, offCols, offRows, fixedCols, fixedRows, ctx, repAtC,
        repNC, repAtR, repNR);
    const int[4] head = [outCols, outRows, offCols, offRows];
    ctx.memoize(inst.self, key, asBytes(head[]), asBytes(pl));
    return pl;
}

private ulong mix64(ulong a, ulong b) @safe pure nothrow @nogc
{
    ulong h = a ^ (b + 0x9e3779b97f4a7c15 + (a << 6) + (a >> 2));
    h ^= h >> 31;
    h *= 0xbf58476d1ce4e5b9;
    return h ^ (h >> 29);
}

private ulong hashInts(scope const(int)[] a) @safe pure nothrow @nogc
{
    ulong h = a.length;
    foreach (v; a)
        h = mix64(h, cast(uint) v);
    return h;
}

// (a placement's memo: four ints, then the items as bytes; at placement their name slices are still null)
private int[4] memoHead(scope const(ubyte)[] m) @trusted pure nothrow @nogc
{
    int[4] h;
    (cast(ubyte*) h.ptr)[0 .. h.sizeof] = m[0 .. h.sizeof];
    return h;
}

private void memoItems(scope Placed[] pl, scope const(ubyte)[] m) @trusted pure nothrow @nogc
{
    (cast(ubyte*) pl.ptr)[0 .. pl.length * Placed.sizeof] = m[int[4].sizeof .. int[4].sizeof + pl.length * Placed.sizeof];
}

private const(ubyte)[] asBytes(T)(return scope const(T)[] a) @trusted => (cast(const(ubyte)*) a.ptr)[0 .. a.length * T.sizeof];

private Placed[] placeOnce(in Inst inst, int nCols, int nRows, out int outCols, out int outRows, out int offCols,
    out int offRows, bool fixedCols, bool fixedRows, scope ref LayoutCtx ctx, int repAtC = -1, int repNC = 0,
    int repAtR = -1, int repNR = 0) @safe pure nothrow @nogc
{
    ref const p = inst.p;
    const n = ctx.countOf(inst.self);
    size_t items;
    foreach (i; 0 .. n)
        if (!ctx.floatingOf(ctx.kidOf(inst.self, i)))
            items++;
    auto pl = ctx.alloc!Placed(items);
    const colMajor = p.flow == Flow.column || p.flow == Flow.columnDense;
    const dense = p.flow == Flow.rowDense || p.flow == Flow.columnDense;
    const ar = Areas(p.areas);
    auto ms = ctx.alloc!int(items), mspan = ctx.alloc!int(items), ns = ctx.alloc!int(items), nspan = ctx.alloc!int(items);
    auto mdef = ctx.alloc!bool(items), ndef = ctx.alloc!bool(items);
    // Round 2: one axis from its two placement properties (names, spans of any size): start index (may
    // be < 0), span, definite
    const Lines LC = linesOf(p, true, repAtC, repNC, nCols, inst.inhC);
    const Lines LR = linesOf(p, false, repAtR, repNR, nRows, inst.inhR);
    void lines(in GridLine a, in GridLine b, in Lines L, int count, bool fixed, out int s, out int sp, out bool def)
    {
        resolveLines(a, b, L, s, sp, def);
        // the implicit grid is clamped to lines ±10 000 (css-grid-2 §8.4): an end beyond is pulled in
        s = clampI(s, -lineLimit, lineLimit - 1);
        if (s + sp > lineLimit)
            sp = lineLimit - s;
        sp = clampI(sp, 1, 2 * lineLimit);
        if (fixed) // a subgrid's inherited axis: within its span
        {
            if (!def && sp > count)
                sp = count;
            if (def) // Round 2: each line clamps to it (§8.4's procedure); an area wholly outside takes the edge track
            {
                const e = s + sp;
                if (s >= count)
                    s = count - 1, sp = 1;
                else if (e <= 0)
                    s = 0, sp = 1;
                else
                {
                    s = max(s, 0);
                    sp = min(e, count) - s;
                }
            }
        }
    }
    size_t j;
    long area;
    foreach (i; 0 .. n)
    {
        const e = ctx.kidOf(inst.self, i);
        if (ctx.floatingOf(e))
            continue;
        const d = decode(ctx.dataOf(e));
        const gi = itemOf(e, d, ctx); // Round 2
        int cs, csp, rs, rsp;
        bool cdef, rdef;
        if (d.isArea)
        {
            int r0, r1, c0, c1;
            if (ar.find(d.area, r0, r1, c0, c1))
            {
                cs = c0;
                csp = c1 - c0;
                rs = r0;
                rsp = r1 - r0;
                cdef = rdef = true;
                if (fixedCols) { csp = min(csp, nCols); cs = clampI(cs, 0, nCols - csp); }
                if (fixedRows) { rsp = min(rsp, nRows); rs = clampI(rs, 0, nRows - rsp); }
            }
            else
                csp = rsp = 1;
        }
        else
        {
            lines(gi.colStart, gi.colEnd, LC, nCols, fixedCols, cs, csp, cdef);
            lines(gi.rowStart, gi.rowEnd, LR, nRows, fixedRows, rs, rsp, rdef);
        }
        // Round 2: `normal` is `stretch`; in the block axis `start` for an item with a preferred aspect
        // ratio (its height follows its width: css-grid-2 §6.2, the three engines agree)
        const normal = ctx.aspectOf(e).active ? GA.start : GA.stretch;
        pl[j] = Placed(e, 0, csp, 0, rsp, gi.justify != GA.normal ? gi.justify : p.justifyItems != GA.normal ? p.justifyItems : GA.stretch,
            gi.align_ != GA.normal ? gi.align_ : p.alignItems != GA.normal ? p.alignItems : normal,
            ctx.participantOf(e, inst.self));
        pl[j].m = ctx.marginOf(e);
        pl[j].jSafe = gi.justify != GA.normal ? gi.justifySafe : p.justifyItemsSafe;
        pl[j].jNormal = gi.justify == GA.normal && p.justifyItems == GA.normal;
        pl[j].aSafe = gi.align_ != GA.normal ? gi.alignSafe : p.alignItemsSafe;
        // Round 2: row-axis baselines (css-align-3 §9) in a horizontal ltr grid: an item whose block flow
        // runs against the columns (vertical-rl) shares the opposite group; in an rtl grid, the
        // fallback: start, or end for a last baseline (a cyclic item keeps its value and joins no group)
        if (pl[j].justify == GA.baseline || pl[j].justify == GA.lastBaseline)
        {
            const se = ctx.selfEnv(), ie = ctx.envOf(e);
            if (se.rtl || p.rtl)
                pl[j].justify = pl[j].justify == GA.baseline ? GA.start : GA.end;
            else if (!se.vertical && ie.vertical && ie.vrl)
                pl[j].justify = pl[j].justify == GA.baseline ? GA.lastBaseline : GA.baseline;
        }
        // Round 2: `self-start`/`self-end` follow the item's own writing mode and direction in each axis
        pl[j].justify = selfAxis(pl[j].justify, e, true, ctx);
        pl[j].align_ = selfAxis(pl[j].align_, e, false, ctx);
        if (colMajor)
        {
            ms[j] = cs; mspan[j] = csp; mdef[j] = cdef; ns[j] = rs; nspan[j] = rsp; ndef[j] = rdef;
        }
        else
        {
            ms[j] = rs; mspan[j] = rsp; mdef[j] = rdef; ns[j] = cs; nspan[j] = csp; ndef[j] = cdef;
        }
        area += cast(long) mspan[j] * nspan[j];
        j++;
    }
    const nMajor = colMajor ? nCols : nRows, nMinor = colMajor ? nRows : nCols;
    const fixedMajor = colMajor ? fixedCols : fixedRows, fixedMinor = colMajor ? fixedRows : fixedCols;
    size_t cap = 64;
    while (cap < area * 2 + 2)
        cap *= 2;
    Occupancy occ = Occupancy(ctx.alloc!ulong(cap));
    bool free(int ma, int mi, int maSp, int miSp)
    {
        foreach (a; ma .. ma + maSp)
            foreach (b; mi .. mi + miSp)
                if (occ.has(a, b))
                    return false;
        return true;
    }
    void mark(size_t k, int ma, int mi)
    {
        foreach (a; ma .. ma + mspan[k])
            foreach (b; mi .. mi + nspan[k])
                occ.add(a, b);
        ms[k] = ma;
        ns[k] = mi;
    }
    // the implicit grid's start lines: the explicit start, or before it if a definite line is
    int majorStart = 0, minorStart = 0;
    foreach (k; 0 .. items)
    {
        if (mdef[k] && ms[k] < majorStart) majorStart = ms[k];
        if (ndef[k] && ns[k] < minorStart) minorStart = ns[k];
    }
    // 1. definite in both axes
    foreach (k; 0 .. items)
        if (mdef[k] && ndef[k])
            mark(k, ms[k], ns[k]);
    // 2. locked to a major line
    int minorEnd = nMinor; // exclusive, relative to line 0 (Round 2: an auto item's span adds tracks, below)
    foreach (k; 0 .. items)
        if (ndef[k] && ns[k] + nspan[k] > minorEnd)
            minorEnd = ns[k] + nspan[k];
    foreach (k; 0 .. items)
        if (!ndef[k] && minorStart + nspan[k] > minorEnd && !fixedMinor)
            minorEnd = minorStart + nspan[k];
    {
        // sparse: a cursor per major line (the items placed on it by this step)
        static struct Cur { int line, at; }
        auto curs = ctx.alloc!Cur(items);
        size_t nc;
        foreach (k; 0 .. items)
        {
            if (!mdef[k] || ndef[k])
                continue;
            size_t ci = nc;
            foreach (q; 0 .. nc)
                if (curs[q].line == ms[k])
                    ci = q;
            if (ci == nc)
                curs[nc++] = Cur(ms[k], minorStart);
            int c = dense ? minorStart : curs[ci].at;
            const limit = fixedMinor ? nMinor : int.max;
            while (c + nspan[k] <= limit && !free(ms[k], c, mspan[k], nspan[k]))
                c++;
            if (c + nspan[k] > limit)
                c = max(minorStart, limit - nspan[k]); // a subgrid's inherited axis is full: overlap at its end
            mark(k, ms[k], c);
            curs[ci].at = c + nspan[k];
            if (c + nspan[k] > minorEnd)
                minorEnd = c + nspan[k];
        }
    }
    if (fixedMinor)
        minorEnd = nMinor;
    // 4. the rest, by the cursor
    int curMa = majorStart, curMi = minorStart;
    const majorLimit = fixedMajor ? nMajor : int.max;
    foreach (k; 0 .. items)
    {
        if (mdef[k])
            continue;
        if (ndef[k])
        {
            if (dense)
                curMa = majorStart;
            else if (ns[k] < curMi)
                curMa++;
            curMi = ns[k];
            while (curMa + mspan[k] <= majorLimit && !free(curMa, curMi, mspan[k], nspan[k]))
                curMa++;
            if (curMa + mspan[k] > majorLimit)
                curMa = max(majorStart, majorLimit - mspan[k]);
            mark(k, curMa, curMi);
            continue;
        }
        if (dense)
        {
            curMa = majorStart;
            curMi = minorStart;
        }
        for (;;)
        {
            while (curMi + nspan[k] <= minorEnd && !free(curMa, curMi, mspan[k], nspan[k]))
                curMi++;
            if (curMi + nspan[k] <= minorEnd)
                break;
            curMa++;
            curMi = minorStart;
            if (curMa + mspan[k] > majorLimit) // a subgrid's inherited axes are full: the last cell, overlapping
            {
                curMa = max(majorStart, majorLimit - mspan[k]);
                curMi = max(minorStart, minorEnd - nspan[k]);
                break;
            }
        }
        mark(k, curMa, curMi);
        curMi += nspan[k];
    }
    // extents, then shift so the implicit grid starts at 0
    int maLo = 0, maHi = nMajor, miLo = 0, miHi = max(nMinor, minorEnd);
    foreach (k; 0 .. items)
    {
        maLo = min(maLo, ms[k]);
        maHi = max(maHi, ms[k] + mspan[k]);
        miLo = min(miLo, ns[k]);
        miHi = max(miHi, ns[k] + nspan[k]);
    }
    if (fixedMajor)
        maHi = nMajor;
    if (fixedMinor)
        miHi = nMinor;
    if (miHi - miLo < 1 && items) // Round 1: an empty grid has no implicit track (it reported autoCols' width)
        miHi = miLo + 1;
    foreach (k; 0 .. items)
    {
        const a = ms[k] - maLo, b = ns[k] - miLo;
        if (colMajor)
        {
            pl[k].c0 = a; pl[k].cs = mspan[k]; pl[k].r0 = b; pl[k].rs = nspan[k];
        }
        else
        {
            pl[k].r0 = a; pl[k].rs = mspan[k]; pl[k].c0 = b; pl[k].cs = nspan[k];
        }
    }
    outCols = colMajor ? maHi - maLo : miHi - miLo;
    outRows = colMajor ? miHi - miLo : maHi - maLo;
    offCols = colMajor ? -maLo : -miLo;
    offRows = colMajor ? -miLo : -maLo;
    return pl;
}

/// Builds an axis' tracks: implicit ones before the explicit grid, the
/// template with its repeats, implicit ones after; a host's, fixed.
private GTrack[] makeTracks(in Grid p, bool colsAxis, int count, int off, int avail, int repAt, int repN,
    scope const(int)[] host, Elem at, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    auto t = ctx.alloc!GTrack(count);
    foreach (k; 0 .. count)
    {
        if (host.length)
        {
            const v = cast(long) host[3 + 2 * k] * lu;
            t[k] = GTrack(TF.fixed, TF.fixed, v, v);
            continue;
        }
        const tk = k - off;
        initTrack(t[k], tk < 0 ? autoTrack(p, colsAxis, tk) : templateTrack(p, colsAxis, tk, repAt, repN), avail, at, ctx);
        t[k].repeated = repAt >= 0 && tk >= repAt && tk < repAt + repN;
    }
    return t;
}

/// Gutters between non-collapsed tracks of `[s, e)`.
private long gapsIn(scope const(GTrack)[] t, int s, int e, long gap) @safe pure nothrow @nogc
{
    int n;
    foreach (k; s .. e)
        n += !t[k].collapsed;
    return n > 1 ? (n - 1) * gap : 0;
}

private bool intrinsicK(TF k) @safe pure nothrow @nogc
    => k == TF.auto_ || k == TF.minContent || k == TF.maxContent || k == TF.fitContent;

private enum CK : ubyte { minimum, minContent, maxContent, limitedMin }

/// Selectors of §12.5's sub-steps.
private enum Sel : ubyte { intrinsicMin, contentMin, maxMin, intrinsicMax, maxContentMax }

private bool sel(Sel s, ref const GTrack t) @safe pure nothrow @nogc
{
    final switch (s)
    {
        case Sel.intrinsicMin: return t.minK == TF.auto_ || t.minK == TF.minContent || t.minK == TF.maxContent;
        case Sel.contentMin: return t.minK == TF.minContent || t.minK == TF.maxContent;
        case Sel.maxMin: return t.minK == TF.maxContent;
        case Sel.intrinsicMax: return intrinsicK(t.maxK);
        case Sel.maxContentMax: return t.maxK == TF.maxContent || t.maxK == TF.auto_ || t.maxK == TF.fitContent;
    }
}

/// An axis being sized.
private struct Axis
{
    GTrack[] t;
    AxisItem[] items;
    bool rows;
    Cons cons;
    long avail = -1; // ×64, definite only
    long bound = -1; // Round 2: an indefinite axis' size once the container's min/max clamped it (×64), −1: none
    long gap;        // ×64
}

/// An item's contribution of kind `k` (×64), pads and shim included.
private long contrib(ref Axis ax, ref AxisItem it, CK k, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    // Round 2: a subgrid's gap difference shrinks the item's own box and margins, never below 0; its
    // edge layers are added outside that (the engines: `item-percentage-height-001`)
    const extra = it.padS + it.padE + it.shim + it.mar;
    long f(long v) => it.gapS + it.gapE == 0 ? v : maxL(it.padS + it.padE, v + it.gapS + it.gapE);
    long minC, maxC;
    if (it.fixedV >= 0)
        minC = maxC = cast(long) it.fixedV * lu;
    else if (ax.rows)
    {
        if (it.minC < 0)
            it.minC = it.maxC = cast(long) ctx.heightForOf(it.e, it.otherW) * lu;
        minC = it.minC;
        maxC = it.maxC;
    }
    else
    {
        if (k != CK.maxContent && it.minC < 0) // Round 2: a limited max-content contribution is floored by the minimum
            it.minC = cast(long) ctx.minContentOf(it.e) * lu;
        if (k == CK.maxContent && it.maxC < 0)
            it.maxC = cast(long) ctx.maxContentOf(it.e) * lu;
        minC = it.minC;
        maxC = it.maxC;
    }
    // §6.6: the automatic minimum is the content-based minimum only when the item is no scroll
    // container, spans an auto-min track, and — spanning several — no flexible one (Round 1);
    // clamped by the fixed maxes it spans if it spans only such.
    // (A specified size counts whatever it spans: Firefox and Taffy's Chrome goldens.)
    // Round 1: never below the item's own padding and border.
    const autoMin = it.spansAutoMin && !it.scroll && !(it.span > 1 && it.crossesFlex);
    // Round 2: a specified min-width/-height is the minimum (css-grid-2 §6.6 applies to `auto` only)
    long minimum = it.fixedV >= 0 || it.prefDefinite ? minC + extra : it.minSpec >= 0 ? cast(long) it.minSpec * lu + extra
        : autoMin ? minL(minC + extra, it.fixedMaxSum) : 0;
    if (minimum < it.inset + extra)
        minimum = maxL(0, it.inset + extra);
    final switch (k)
    {
        case CK.minimum: return f(minimum);
        case CK.minContent: return f(minC + extra);
        case CK.maxContent: return f(maxC + extra);
        case CK.limitedMin: return f(maxL(minL(minC + extra, it.limitMaxSum), minimum));
    }
}

private long affectedSize(ref const GTrack t, bool base) @safe pure nothrow @nogc
    => base ? t.base : t.limit >= inf ? t.base : t.limit;

/// §12.5.1 step 2.2's limit of an affected size.
private long limitOf(ref const GTrack t, bool base) @safe pure nothrow @nogc
{
    if (base)
        return t.maxK == TF.fitContent ? minL(t.limit, maxL(t.maxV, t.base)) : t.limit;
    if (t.limit < inf && !t.infGrow)
        return t.limit;
    return t.maxK == TF.fitContent ? t.maxV : inf;
}

/// Grows the item-incurred increases of the `want` tracks of `sp` by `space`
/// (equally, or by flex factor), each frozen at its limit unless `unlimited`.
private long fill(GTrack[] sp, long space, bool base, bool byFlex, bool unlimited,
    scope bool delegate(ref const GTrack) @safe pure nothrow @nogc want) @safe pure nothrow @nogc
{
    foreach (ref t; sp)
        t.frozen = !want(t);
    while (space > 0)
    {
        long weight;
        foreach (ref t; sp)
            if (!t.frozen)
                weight += byFlex ? t.flex : 1;
        if (weight == 0)
            break;
        long given;
        foreach (ref t; sp)
        {
            if (t.frozen)
                continue;
            const share = space * (byFlex ? t.flex : 1) / weight;
            const room = unlimited ? (!base && t.maxK == TF.fitContent ? t.maxV - (affectedSize(t, base) + t.inc) : inf)
                : limitOf(t, base) - (affectedSize(t, base) + t.inc);
            const give = share < room ? share : room;
            if (give > 0)
            {
                t.inc += give;
                given += give;
            }
            if (give >= room) // (unlimited: only a fit-content growth limit has a room)
                t.frozen = true;
        }
        if (given == 0) // shares rounded to zero: hand out single units in order
        {
            foreach (ref t; sp)
            {
                if (t.frozen || given >= space)
                    continue;
                const room = unlimited ? (!base && t.maxK == TF.fitContent ? t.maxV - (affectedSize(t, base) + t.inc) : inf)
                : limitOf(t, base) - (affectedSize(t, base) + t.inc);
                if (room > 0)
                {
                    t.inc += 1;
                    given += 1;
                }
                else
                    t.frozen = true;
            }
            if (given == 0)
                break;
        }
        space -= given;
    }
    return space < 0 ? 0 : space;
}

/// §12.5.1 for one group of items, one affected size, one contribution kind.
private void distribute(ref Axis ax, scope const(size_t)[] group, bool base, Sel which, CK k, bool flexOnly,
    bool markInfGrow, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (gi; group)
    {
        ref it = ax.items[gi];
        foreach (ref t; ax.t[it.s .. it.s + it.span])
        {
            t.planned = 0;
            t.touched = false;
        }
    }
    foreach (gi; group)
    {
        ref it = ax.items[gi];
        auto sp = ax.t[it.s .. it.s + it.span];
        bool isAffected(ref const GTrack t) => !t.collapsed && sel(which, t) && (!flexOnly || t.maxK == TF.flex);
        bool any;
        foreach (ref t; sp)
        {
            t.inc = 0;
            t.affected = isAffected(t);
            any = any || t.affected;
        }
        if (!any)
            continue;
        long sum = gapsIn(ax.t, it.s, it.s + it.span, ax.gap);
        foreach (ref t; sp)
            sum += affectedSize(t, base);
        long space = contrib(ax, it, k, ctx) - sum;
        if (space <= 0)
            continue;
        bool affectedOnly(ref const GTrack t) => t.affected;
        long flexSum;
        if (flexOnly)
            foreach (ref t; sp)
                if (t.affected)
                    flexSum += t.flex;
        // up to limits; crossing flexible tracks: by flex factor (equally when they sum to 0), §12.5 step 4
        space = fill(sp, space, base, flexOnly && flexSum > 0, false, &affectedOnly);
        // beyond limits (Round 1: no step lets non-affected tracks absorb space first)
        if (space > 0)
        {
            const beyondMaxContent = k == CK.maxContent;
            bool pick(ref const GTrack t)
            {
                if (!t.affected)
                    return false;
                if (!base)
                    // Round 2: a fit-content() growth limit goes past its limit only up to its argument
                    // (the three engines: Taffy's grid_span_2_min_content_fit_content_*)
                    return intrinsicK(t.maxK) && (t.maxK != TF.fitContent || affectedSize(t, base) + t.inc < t.maxV);
                if (!beyondMaxContent)
                    return intrinsicK(t.maxK);
                return t.maxK == TF.maxContent || t.maxK == TF.auto_
                    || (t.maxK == TF.fitContent && affectedSize(t, base) + t.inc < t.maxV);
            }
            bool anyPick;
            foreach (ref t; sp)
                anyPick = anyPick || pick(t);
            if (anyPick)
                space = fill(sp, space, base, false, true, &pick);
            else if (base)
                space = fill(sp, space, base, false, true, &affectedOnly);
        }
        foreach (ref t; sp)
            if (t.affected)
            {
                t.touched = true;
                if (t.inc > t.planned)
                    t.planned = t.inc;
            }
    }
    foreach (gi; group)
    {
        ref it = ax.items[gi];
        foreach (ref t; ax.t[it.s .. it.s + it.span])
        {
            if (!t.touched)
                continue;
            t.touched = false;
            if (base)
                t.base += t.planned;
            else if (t.limit >= inf)
            {
                t.limit = t.base + t.planned;
                if (markInfGrow)
                    t.infGrow = true;
            }
            else
                t.limit += t.planned;
            t.planned = 0;
        }
    }
}

/// Round 1: the size of 1fr as a ratio: a flexible track of factor f
/// (×100) is `num · f / den` (×64). Kept exact until tracks are assigned.
private struct Fr
{
    long num, den = 100;
}

/// §12.7.1: the size of an fr over `sp` filling `space`.
private Fr findFr(GTrack[] sp, long space) @safe pure nothrow @nogc
{
    foreach (ref t; sp)
        t.inflexible = t.maxK != TF.flex || t.collapsed;
    foreach (_; 0 .. sp.length + 1)
    {
        long left = space, flex;
        foreach (ref t; sp)
        {
            if (t.inflexible)
                left -= t.base;
            else
                flex += t.flex;
        }
        if (flex < 100)
            flex = 100; // a flex factor sum below 1 counts as 1
        if (left < 0)
            left = 0;
        bool again;
        foreach (ref t; sp)
            if (!t.inflexible && mulLess(left, t.flex, t.base, flex)) // its share is below its base
            {
                t.inflexible = true;
                again = true;
            }
        if (!again)
            return Fr(left, flex);
    }
    return Fr(0, 100);
}

private bool frLess(Fr a, Fr b) @safe pure nothrow @nogc => mulLess(a.num, b.den, b.num, a.den);

/// §12.3–§12.8 for one axis.
private void sizeAxis(ref Axis ax, Content content, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    auto t = ax.t;
    const n = cast(int) t.length;
    // Round 2: round 1 made fit-content() max-content under a max-content constraint (Firefox); Chromium
    // and WebKit keep its limit, as the spec does (the three-engine vote: Firefox dissents)
    // 12.4 initialise: fixed bases, infinite limits
    foreach (ref tr; t)
    {
        if (tr.collapsed)
        {
            tr.base = tr.limit = 0;
            continue;
        }
        tr.base = tr.minK == TF.fixed || tr.minK == TF.percent ? tr.minV : 0;
        tr.limit = tr.maxK == TF.fixed || tr.maxK == TF.percent ? tr.maxV : inf;
        if (tr.limit < tr.base)
            tr.limit = tr.base;
        tr.infGrow = false;
    }
    // classify items
    int maxSpan;
    foreach (ref it; ax.items)
    {
        it.crossesFlex = false;
        it.spansAutoMin = false;
        long fm, lm;
        bool onlyFixed = true, onlyLimited = true;
        foreach (k; it.s .. it.s + it.span)
        {
            it.crossesFlex = it.crossesFlex || t[k].maxK == TF.flex;
            it.spansAutoMin = it.spansAutoMin || t[k].minK == TF.auto_;
            const fixedMax = t[k].maxK == TF.fixed || t[k].maxK == TF.percent;
            if (fixedMax)
                fm += t[k].maxV;
            else
                onlyFixed = false;
            if (fixedMax || t[k].maxK == TF.fitContent)
                lm += t[k].maxV;
            else
                onlyLimited = false;
        }
        const g = gapsIn(t, it.s, it.s + it.span, ax.gap);
        it.fixedMaxSum = onlyFixed ? fm + g : inf;   // §6.6 clamps by fixed maxes only
        it.limitMaxSum = onlyLimited ? lm + g : inf; // limited contributions also by fit-content()'s argument
        if (it.span > maxSpan)
            maxSpan = it.span;
    }
    const constrained = ax.cons == Cons.minContent || ax.cons == Cons.maxContent;
    // 12.5.2 non-spanning items (Round 1: bucketed by track: O(tracks + items))
    {
        auto first = ctx.alloc!int(n), next = ctx.alloc!int(ax.items.length);
        first[] = -1;
        foreach_reverse (i, ref it; ax.items)
            if (it.span == 1)
            {
                next[i] = first[it.s];
                first[it.s] = cast(int) i;
            }
        foreach (k; 0 .. n)
        {
            ref tr = t[k];
            if (tr.collapsed || tr.maxK == TF.flex || (!intrinsicK(tr.minK) && !intrinsicK(tr.maxK)))
                continue;
            long mMin = -1, mMax = -1, mAuto = -1;
            for (int i = first[k]; i >= 0; i = next[i])
            {
                ref it = ax.items[i];
                if (tr.minK == TF.minContent || tr.maxK == TF.minContent)
                    mMin = maxL(mMin, contrib(ax, it, CK.minContent, ctx));
                if (tr.minK == TF.maxContent || sel(Sel.maxContentMax, tr))
                    mMax = maxL(mMax, contrib(ax, it, CK.maxContent, ctx));
                if (tr.minK == TF.auto_) // Round 1: limited max-content under a max-content constraint
                    // Round 2: §12.5.2 under either constraint: limited *min*-content contributions (round 1's
                    // limited max-content was Firefox's; Chromium and WebKit follow the spec)
                    mAuto = maxL(mAuto, contrib(ax, it, !constrained ? CK.minimum : CK.limitedMin, ctx));
            }
            if (tr.minK == TF.minContent && mMin >= 0) tr.base = mMin;
            if (tr.minK == TF.maxContent && mMax >= 0) tr.base = mMax;
            if (tr.minK == TF.auto_ && mAuto >= 0) tr.base = mAuto;
            if (tr.maxK == TF.minContent && mMin >= 0) tr.limit = mMin;
            if ((tr.maxK == TF.maxContent || tr.maxK == TF.auto_) && mMax >= 0) tr.limit = mMax;
            if (tr.maxK == TF.fitContent && mMax >= 0) tr.limit = minL(mMax, maxL(tr.maxV, tr.base)); // Round 1: never below the base
            if (tr.limit < tr.base)
                tr.limit = tr.base;
        }
    }
    // 12.5.3 spanning items not crossing flexible tracks, by span (Round 1: bucketed by span once)
    auto group = ctx.alloc!size_t(ax.items.length);
    void steps(scope const(size_t)[] g, bool flexOnly, bool spanning = true)
    {
        // §12.5 step 3.1: limited min-content contributions under a min-/max-content constraint
        // Round 2: the three engines agree on minimum contributions here for spanning items
        distribute(ax, g, true, Sel.intrinsicMin, constrained && !spanning ? CK.limitedMin : CK.minimum, flexOnly, false, ctx);
        distribute(ax, g, true, Sel.contentMin, CK.minContent, flexOnly, false, ctx);
        // Round 2: step 3.3 raises max-content minimums only, with full max-content contributions, as Blink
        // does (its `kForMaxContentMinimums`): an auto minimum takes no limited max-content contribution
        // under a max-content constraint, though the spec says it should. All three engines agree
        // (`grid-intrinsic-width-minmax-tracks-001#23`: a spanning item gives an empty auto column
        // nothing its neighbour's own item already covers; `fuzz-1001` for items crossing fr tracks)
        distribute(ax, g, true, Sel.maxMin, CK.maxContent, flexOnly, false, ctx);
        foreach (ref tr; ax.t)
            if (tr.limit < tr.base)
                tr.limit = tr.base;
        if (flexOnly)
            return; // flexible tracks have no intrinsic max: e and f affect none
        foreach (ref tr; ax.t)
            tr.infGrow = false;
        distribute(ax, g, false, Sel.intrinsicMax, CK.minContent, flexOnly, true, ctx);
        distribute(ax, g, false, Sel.maxContentMax, CK.maxContent, flexOnly, false, ctx);
    }
    {
        auto bySpan = ctx.alloc!int(maxSpan + 2);
        foreach (ref it; ax.items)
            if (it.span >= 2 && !it.crossesFlex)
                bySpan[it.span + 1]++;
        foreach (s; 1 .. maxSpan + 2)
            bySpan[s] += bySpan[s - 1];
        auto order = ctx.alloc!size_t(ax.items.length);
        auto at = ctx.alloc!int(maxSpan + 2);
        at[] = bySpan[];
        foreach (i, ref it; ax.items)
            if (it.span >= 2 && !it.crossesFlex)
                order[at[it.span]++] = i;
        foreach (s; 2 .. maxSpan + 1)
            if (bySpan[s + 1] > bySpan[s])
                steps(order[bySpan[s] .. bySpan[s + 1]], false);
    }
    // 12.5.4 items crossing flexible tracks, all together, flexible tracks only
    {
        size_t m;
        foreach (i, ref it; ax.items)
            if (it.crossesFlex)
                group[m++] = i;
        if (m)
            steps(group[0 .. m], true);
    }
    // 12.5.5
    foreach (ref tr; t)
        if (tr.limit >= inf)
            tr.limit = tr.base;
    const gaps = gapsIn(t, 0, n, ax.gap);
    long sumBase()
    {
        long s;
        foreach (ref tr; t)
            s += tr.base;
        return s;
    }
    // 12.6 maximise
    if (ax.cons == Cons.maxContent || ax.cons == Cons.indefinite)
    {
        foreach (ref tr; t)
            tr.base = tr.limit;
    }
    else if (ax.cons == Cons.definite)
    {
        const free = ax.avail - sumBase() - gaps;
        if (free > 0)
        {
            foreach (ref tr; t)
            {
                tr.inc = 0;
                tr.affected = !tr.collapsed;
            }
            bool all(ref const GTrack tr) => tr.affected;
            cast(void) fill(t, free, true, false, false, &all);
            foreach (ref tr; t)
                tr.base += tr.inc;
        }
    }
    // 12.7 expand flexible tracks (Round 1: the fr is a ratio, assigned exactly)
    bool hasFlex;
    foreach (ref tr; t)
        hasFlex = hasFlex || (tr.maxK == TF.flex && !tr.collapsed);
    if (hasFlex && ax.cons != Cons.minContent)
    {
        Fr fr = Fr(0, 100);
        if (ax.cons == Cons.definite)
        {
            if (ax.avail - sumBase() - gaps > 0)
                fr = findFr(t, ax.avail - gaps);
        }
        else
        {
            foreach (ref tr; t)
                if (tr.maxK == TF.flex && !tr.collapsed)
                {
                    const c = Fr(tr.base, tr.flex > 100 ? tr.flex : 100); // base ÷ max(factor, 1)
                    if (frLess(fr, c))
                        fr = c;
                }
            foreach (ref it; ax.items)
                if (it.crossesFlex)
                {
                    const c = findFr(t[it.s .. it.s + it.span],
                        contrib(ax, it, CK.maxContent, ctx) - gapsIn(t, it.s, it.s + it.span, ax.gap));
                    if (frLess(fr, c))
                        fr = c;
                }
        }
        // Round 2 (§12.7.1): if this fr makes the grid smaller than its min size or larger than its max
        // size, redo with the free space definite: the container's inner size at that min/max (`bound`)
        if (ax.cons != Cons.definite && ax.bound >= 0)
        {
            long total = gaps;
            long acc0, prev0;
            foreach (ref tr; t)
            {
                long s = tr.base;
                if (tr.maxK == TF.flex && !tr.collapsed)
                {
                    acc0 += fr.num * tr.flex;
                    const share = acc0 / fr.den - prev0;
                    prev0 = acc0 / fr.den;
                    if (share > s)
                        s = share;
                }
                total += s;
            }
            if (total != ax.bound)
                fr = ax.bound - sumBase() - gaps > 0 ? findFr(t, ax.bound - gaps) : Fr(0, 100);
        }
        // exact shares: cumulative over the flexible tracks, so they sum to the fr's whole
        long acc, prev;
        foreach (ref tr; t)
            if (tr.maxK == TF.flex && !tr.collapsed)
            {
                acc += fr.num * tr.flex;
                const share = acc / fr.den - prev;
                prev = acc / fr.den;
                if (share > tr.base)
                    tr.base = share;
            }
    }
    // 12.8 stretch auto tracks (Round 1: the remainder spread exactly)
    // Round 2: an indefinite axis stretches to the size its container's min size gave it
    if ((content == Content.normal || content == Content.stretch) && (ax.cons == Cons.definite || ax.bound >= 0))
    {
        const free = (ax.cons == Cons.definite ? ax.avail : ax.bound) - sumBase() - gaps;
        int autos;
        foreach (ref tr; t)
            autos += tr.maxK == TF.auto_ && !tr.collapsed;
        if (free > 0 && autos)
        {
            long seen;
            foreach (ref tr; t)
                if (tr.maxK == TF.auto_ && !tr.collapsed)
                {
                    tr.base += free * (seen + 1) / autos - free * seen / autos;
                    seen++;
                }
        }
    }
}

/**
Round 1: lays the lines out exactly (×64: tracks, gaps, content
alignment) and rounds every *edge* — gaps and offsets included — to the
nearest unit, so a size is the difference of two rounded edges and the
total is the rounded exact total. Overflowing content aligns as asked
(`unsafe`, the default) or at the start (`safe`); `space-*` fall back to
start (between) or center (around, evenly).
*/
private void positions(scope const(GTrack)[] t, long gap64, int avail, Content content, bool safe, Rounding rnd,
    scope int[] size, scope int[] pos, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    long used;
    int live;
    foreach (ref tr; t)
        if (!tr.collapsed)
        {
            used += tr.base;
            live++;
        }
    used += live > 1 ? (live - 1) * gap64 : 0;
    long free = avail >= 0 ? cast(long) avail * lu - used : 0;
    Content c = content;
    if (free < 0)
    {
        if (safe)
            c = Content.start;
        else if (c == Content.spaceBetween)
            c = Content.start;
        else if (c == Content.spaceAround || c == Content.spaceEvenly)
            c = Content.start; // Round 2: css-align-3 §4.3: their fallback is `safe center`, which overflowing is start
    }
    // the offset before live track j (0-based), cumulative and exact
    long before(int j)
    {
        switch (c)
        {
            case Content.end: return free;
            case Content.center: return free / 2;
            case Content.spaceBetween: return live > 1 ? free * j / (live - 1) : 0;
            case Content.spaceAround: return live ? free * (2 * j + 1) / (2 * live) : 0;
            case Content.spaceEvenly: return free * (j + 1) / (live + 1);
            default: return 0;
        }
    }
    if (rnd == Rounding.largestRemainder)
    {
        auto exact = ctx.alloc!long(t.length);
        foreach (k, ref tr; t)
            exact[k] = tr.collapsed ? 0 : tr.base;
        roundSizes(rnd, exact, size);
    }
    long at;
    int j;
    bool first = true;
    int prevEnd;
    foreach (k, ref tr; t)
    {
        if (tr.collapsed)
        {
            pos[k] = roundLu(at + before(j > 0 ? j - 1 : 0) + (j > 0 ? 0 : 0));
            size[k] = 0;
            continue;
        }
        if (!first)
            at += gap64;
        first = false;
        const s = at + before(j);
        at += tr.base;
        const e = at + before(j);
        if (rnd == Rounding.largestRemainder)
        {
            pos[k] = j == 0 ? roundLu(s) : prevEnd + roundLu(gap64) + roundLu(before(j) - before(j - 1));
            prevEnd = pos[k] + size[k];
        }
        else
        {
            pos[k] = roundLu(s);
            size[k] = roundLu(e) - pos[k];
        }
        j++;
    }
}

/// Where a host's track list (`[n, gap, (start, size)×n]`) puts this grid's
/// own lines: relative to its content box (the inset subtracted), and —
/// Round 1 — with half the difference between the host's gap and this
/// subgrid's own (`ownGap`, −1: inherited) given to the tracks beside each gap.
private void hostLines(scope const(int)[] h, int insetS, int insetE, int ownGap, scope int[] size, scope int[] pos)
    @safe pure nothrow @nogc
{
    const n = h[0], gp = h[1];
    const extent = h[2 + 2 * (n - 1)] + h[3 + 2 * (n - 1)] - insetS - insetE; // our content box
    const d = ownGap >= 0 ? gp - ownGap : 0;
    foreach (k; 0 .. n)
    {
        int s = h[2 + 2 * k] - insetS, e = s + h[3 + 2 * k];
        if (k > 0)
            s -= d - d / 2;
        if (k + 1 < n)
            e += d / 2;
        // an edge track reaches into our inset (§9: the inset is the edge items' margin): clip it;
        // Round 1: an inner track keeps the host's lines, even where they lie over our padding
        if (k == 0 && s < 0)
            s = 0;
        if (k + 1 == n && e > extent)
            e = extent;
        if (e < s)
            e = s;
        pos[k] = s;
        size[k] = e - s;
    }
}

/**
Solves `inst`: placement, columns (at `availW`, or under a min-/max-content
constraint), and, when `doRows`, rows (at `availH`, or indefinite). Subgrid
participants' children join the sizing of the axes they subgrid. Round 1:
every length resolves against `inst.self`'s basis, so a host can solve a
participant's own tracks (`collectRowsInto`).
*/
private void solve(ref GridOut o, in Inst inst, int availW, Cons colCons, int availH, bool doRows,
    scope ref LayoutCtx ctx, int boundH = -1) @safe pure nothrow @nogc
{
    ref const p = inst.p;
    const self = inst.self;
    const hc = hostAxis(inst.host, true), hr = hostAxis(inst.host, false);
    // Round 2: rows handed down before they are sized (their count and names: sizes −1) are sized here
    const hrS = hr.length && hr[3] < 0 ? null : hr;
    const hcS = hc.length && hc[3] < 0 ? null : hc;
    const inset = ctx.insetOf(self);
    // a subgrid's gap in a subgridded axis: its own when set, else the host's
    // (a percentage gap, or `calc(P% + L)`, there: the host's until the host's lines are known)
    o.colGap = hc.length && (!p.colGap.isSet || p.colGapPct >= 0) ? hc[1] : max(0, ctx.resolveOf(self, p.colGap));
    o.rowGap = hr.length && (!p.rowGap.isSet || p.rowGapPct >= 0) ? hr[1] : max(0, ctx.resolveOf(self, p.rowGap));
    // Round 2: a percentage gap resolves against the content box (0 while it is indefinite); with a length
    // set beside it the gap is `calc(P% + L)`, their sum, clamped at 0 (css-values-4 §10.12)
    long pctGap(int pct, int avail, in Len fixed) => maxL(0, (avail >= 0 ? cast(long) avail * lu * pct / 10_000 : 0)
        + (fixed.isSet ? ctx.resolve64Of(self, fixed) : 0));
    const colGap64 = hc.length ? cast(long) o.colGap * lu : p.colGapPct >= 0 ? pctGap(p.colGapPct, availW, p.colGap)
        : max(0, ctx.resolve64Of(self, p.colGap));
    const rowGap64 = hr.length ? cast(long) o.rowGap * lu : p.rowGapPct >= 0
        ? pctGap(p.rowGapPct, availH >= 0 ? availH : boundH, p.rowGap) : max(0, ctx.resolve64Of(self, p.rowGap));
    if (!hc.length && p.colGapPct >= 0)
        o.colGap = cast(int) ((colGap64 + lu / 2) / lu);
    if (!hr.length && p.rowGapPct >= 0)
        o.rowGap = cast(int) ((rowGap64 + lu / 2) / lu);
    const ar = Areas(p.areas);
    int repAtC, repNC, repAtR, repNR;
    // Round 2: our definite max and min content sizes (an auto-repeat count fits them when the size is indefinite)
    int limitOf(bool cols, bool isMax)
    {
        if (!ctx.hasCss(self))
            return -1;
        const css = ctx.cssOf(self);
        const s = cols ? (isMax ? css.maxW : css.minW) : (isMax ? css.maxH : css.minH);
        // (a percentage of a definite containing block too)
        const base = s.mode == SizeMode.percent ? ctx.pctBaseOf(self, !cols) : -1;
        const v = ctx.limitOf(self, !cols, isMax, base, -1, false); // (an intrinsic keyword: not definite here)
        return v >= 0 ? max(0, v - (cols ? inset.l + inset.r : inset.t + inset.b)) : -1;
    }
    // (a max size below the min size is the min size: css-sizing-3 §5.2)
    int maxOf(bool cols) { const mx = limitOf(cols, true), mn = limitOf(cols, false); return mx >= 0 && mn > mx ? mn : mx; }
    const nC = hc.length ? hc[0] : explicitCount(p, true, availW, colGap64, ar.colCount, repAtC, repNC, self, ctx,
        maxOf(true), limitOf(true, false));
    const nR = hr.length ? hr[0] : explicitCount(p, false, availH, rowGap64, cast(int) ar.rows.length,
        repAtR, repNR, self, ctx, maxOf(false), limitOf(false, false));
    if (hc.length)
        repAtC = -1;
    if (hr.length)
        repAtR = -1;
    int cols, rows, offC, offR;
    o.items = place(inst, nC, nR, cols, rows, offC, offR, hc.length > 0, hr.length > 0, ctx, repAtC, repNC, repAtR, repNR);
    // Round 2: the names of the lines each subgrid item spans, handed to it (css-grid-2 §9)
    foreach (ref it; o.items)
        if (it.part)
        {
            it.namesC = nameBlock(inst, true, it.c0 - offC, it.cs, repAtC, repNC, nC, ctx);
            it.namesR = nameBlock(inst, false, it.r0 - offR, it.rs, repAtR, repNR, nR, ctx);
            // a subgrid of our rows alone sizes its own columns before we publish to it: hand it their count
            // and names now (positions follow in arrange)
            const sub = subOf(it, ctx);
            const sm = subMap(it.e, ctx);
            if (subR(*sub, sm) && !subC(*sub, sm))
            {
                auto pos = ctx.alloc!int(it.r0 + it.rs), size = ctx.alloc!int(it.r0 + it.rs);
                pos[] = 0;
                size[] = -1;
                publishMapped(it, 0, o.colGap, null, null, it.rs, o.rowGap, size, pos, ctx);
            }
        }
    o.offC = offC;
    o.offR = offR;
    o.nC = nC;
    o.nR = nR;
    o.repAtC = repAtC;
    o.repNC = repNC;
    o.repAtR = repAtR;
    o.repNR = repNR;
    o.colT = makeTracks(p, true, cols, offC, availW, repAtC, repNC, hcS, self, ctx);
    // Round 2: an indefinite height's percentage rows are auto while it is measured, and resolve against
    // the height it then got (`boundH`, in arrange: the three engines agree)
    o.rowT = makeTracks(p, false, rows, offR, availH >= 0 ? availH : boundH, repAtR, repNR, hrS, self, ctx);
    // auto-fit: empty repeated tracks collapse (and their gutters); Round 1: marked in O(Σ spans)
    void collapse(GTrack[] t, bool colsAxis)
    {
        if ((colsAxis ? p.colRepeat : p.rowRepeat).mode != RepeatMode.autoFit)
            return;
        foreach (ref tr; t)
            tr.collapsed = tr.repeated;
        foreach (ref it; o.items)
        {
            const s = colsAxis ? it.c0 : it.r0, e = s + (colsAxis ? it.cs : it.rs);
            foreach (k; s .. e)
                t[k].collapsed = false;
        }
    }
    collapse(o.colT, true);
    collapse(o.rowT, false);
    o.colSize = ctx.alloc!int(cols);
    o.colPos = ctx.alloc!int(cols);
    o.rowSize = ctx.alloc!int(rows);
    o.rowPos = ctx.alloc!int(rows);
    int ownColGap = p.colGap.isSet && p.colGapPct < 0 ? o.colGap : -1;
    int ownRowGap = p.rowGap.isSet && p.rowGapPct < 0 ? o.rowGap : -1;
    // Round 2: a percentage gap in a subgridded axis resolves against our content box there (the host's
    // lines less our inset), once the host has sized them (plus a length beside it: `calc(P% + L)`)
    int hostExtent(scope const(int)[] h, int insS, int insE)
        => h[0] ? h[2 + 2 * (h[0] - 1)] + h[3 + 2 * (h[0] - 1)] - insS - insE : 0;
    int pctOwn(int pct, int extent, in Len fixed)
        => max(0, cast(int) ((cast(long) max(0, extent) * pct + 5_000) / 10_000) + (fixed.isSet ? ctx.resolveOf(self, fixed) : 0));
    if (hcS.length && p.colGapPct >= 0)
        ownColGap = pctOwn(p.colGapPct, hostExtent(hcS, inset.l, inset.r), p.colGap);
    if (hrS.length && p.rowGapPct >= 0)
        ownRowGap = pctOwn(p.rowGapPct, hostExtent(hrS, inset.t, inset.b), p.rowGap);

    // ── columns ──
    // Round 2: `ov[i]`: item i's column contribution once the rows are known (§12.1 step 3), −1: its own
    void columns(scope const(int)[] ov)
    {
        if (hcS.length)
        {
            const rtlS = p.rtl || ctx.envOf(self).rtl; // Round 2: our start inset is on the right in rtl
            hostLines(hc, rtlS ? inset.r : inset.l, rtlS ? inset.l : inset.r, ownColGap, o.colSize, o.colPos);
            o.colGap = ownColGap >= 0 ? ownColGap : hc[1];
        }
        else
        {
            Axis ax;
            ax.t = o.colT;
            ax.cons = colCons;
            ax.avail = availW >= 0 ? cast(long) availW * lu : -1;
            ax.gap = colGap64;
            // Round 2: rows all fixed are known while the columns are sized (a subgrid's items see them)
            int[] fixedRows;
            if (!hrS.length && o.rowT.length && rowGap64 % lu == 0)
            {
                fixedRows = ctx.alloc!int(o.rowT.length);
                foreach (k, ref rt; o.rowT)
                {
                    if (rt.minK != TF.fixed || rt.maxK != TF.fixed || rt.minV != rt.maxV || rt.minV % lu)
                    {
                        fixedRows = null;
                        break;
                    }
                    fixedRows[k] = cast(int) (rt.minV / lu);
                }
            }
            ax.items = collectCols(o, inst, cols, o.colGap, ctx, fixedRows, cast(int) (rowGap64 / lu));
            if (ov.length)
                foreach (ref ai; ax.items)
                    if (ai.placed >= 0 && ov[ai.placed] >= 0)
                        ai.minC = ai.maxC = cast(long) ov[ai.placed] * lu;
            // Round 2: an orthogonal (vertical) item contributes its block size, laid out in the inline
            // room its rows give if their maxes are definite, else unbounded (§12.1 step 1)
            foreach (ref ai; ax.items)
                if (ai.placed >= 0 && ai.fixedV < 0 && ctx.orthogonalOf(ai.e) && !(ov.length && ov[ai.placed] >= 0))
                {
                    const it = o.items[ai.placed];
                    long room = rowGap64 * (it.rs - 1);
                    foreach (ref rt; o.rowT[it.r0 .. it.r0 + it.rs])
                        room = room < 0 || (rt.maxK != TF.fixed && rt.maxK != TF.percent) ? -1 : room + rt.maxV;
                    room = room < 0 ? room : room + distributedGaps(o.rowT, rowGap64, availH, p.alignContent, it.rs);
                    // (rows without a definite max: its max-content inline size, as Blink's first column pass
                    // lays it out, `grid-spanning-items-orthogonal-flows-001`)
                    const inl = room < 0 ? int.max : cast(int) (room / lu) - marS(it.m, true) - marE(it.m, true);
                    ai.minC = ai.maxC = cast(long) ctx.blockSizeOf(ai.e, inl) * lu;
                }
            colShims(ax.items, o, rowGap64, availH, ctx);
            sizeAxis(ax, p.justifyContent, ctx);
            foreach (ref ai; ax.items)
                if (ai.placed >= 0)
                    o.items[ai.placed].jshim = ai.shim;
            positions(o.colT, colGap64, colCons == Cons.definite ? availW : -1, p.justifyContent, p.justifySafe,
                ctx.rounding, o.colSize, o.colPos, ctx);
        }
        o.width = cols ? o.colPos[cols - 1] + o.colSize[cols - 1] : 0;
        if (hcS.length)
            o.width = availW >= 0 ? availW : o.width;
    }
    columns(null);
    // Round 2: items whose width follows their row's height (an aspect ratio with a percentage or
    // stretched height) need the rows before their column contribution is known
    const rowDep = !hcS.length && !hrS.length && (anyRowDependent(o.items, ctx) || anyOrthoRowDependent(o, ctx));
    if (!doRows && !rowDep)
        return;
    rows_(o, inst, p, hrS, inset, ownRowGap, rowGap64, availW, availH, boundH, rows, ctx);
    if (rowDep)
    {
        // §12.1 step 3: re-resolve the columns with the contributions the rows imply, then the rows (once)
        auto ov = ctx.alloc!int(o.items.length);
        foreach (i, ref it; o.items)
        {
            ov[i] = rowDependentWidth(it, o, ctx);
            if (ov[i] < 0 && orthoRowDependent(it, o, ctx))
                ov[i] = orthoWidth(it, o, ctx);
        }
        columns(ov);
        rows_(o, inst, p, hrS, inset, ownRowGap, rowGap64, availW, availH, boundH, rows, ctx);
    }
}

/**
Round 2: what `align-content` adds inside an area spanning `span` rows when every row is fixed and the
height is definite (the free space it distributes is known before the columns are sized: an orthogonal
item lays out in that room, `grid-content-distribution-must-account-for-track-sizing-002`), ×64.
*/
private long distributedGaps(scope const(GTrack)[] t, long gap64, int availH, Content c, int span) @safe pure nothrow @nogc
{
    const n = cast(long) t.length;
    if (span < 2 || availH < 0 || n < 2 || (c != Content.spaceBetween && c != Content.spaceAround && c != Content.spaceEvenly))
        return 0;
    long used = gap64 * (n - 1);
    foreach (ref tr; t)
    {
        if (tr.minK != TF.fixed || tr.maxK != TF.fixed || tr.minV != tr.maxV || tr.collapsed)
            return 0;
        used += tr.maxV;
    }
    const free = cast(long) availH * lu - used;
    if (free <= 0)
        return 0;
    const per = c == Content.spaceBetween ? free / (n - 1) : c == Content.spaceAround ? free / n : free / (n + 1);
    return per * (span - 1);
}

/**
Round 2: row-axis baseline shims (`justify-self: baseline`, css-align-3 §9) per sharing group: the
first-baseline items starting in a column, the last-baseline ones ending in it. An orthogonal item's
baseline is its own (in the inline room its rows give, as its contribution); one with none, and a
horizontal item (no baseline in this axis), synthesises it at its left edge (line-under, as a vertical
writing mode has it); a parallel vertical item whose dominant baseline is central, halfway across. A vertical-rl item's block flow runs against the columns (`place` put it in the
opposite group): its first baseline is measured from its right edge.
*/
private void colShims(scope AxisItem[] items, ref GridOut o, long rowGap64, int availH, scope ref LayoutCtx ctx)
    @safe pure nothrow @nogc
{
    bool any;
    foreach (ref it; o.items)
        any = any || it.justify == GA.baseline || it.justify == GA.lastBaseline;
    if (!any)
        return;
    auto maxF = ctx.alloc!long(o.colT.length), maxE = ctx.alloc!long(o.colT.length);
    auto d = ctx.alloc!long(items.length);
    maxF[] = long.min;
    maxE[] = long.min;
    // a cyclic item aligns by the fallback of the baseline set it asked for: start (first), end (last)
    foreach (ref a; items)
        if (a.placed >= 0 && cyclicArea(a.e, false, o.colT, a.s, a.span, ctx))
        {
            ref it = o.items[a.placed];
            if (it.justify == GA.baseline || it.justify == GA.lastBaseline)
                it.justify = (it.justify == GA.baseline) != (!ctx.selfEnv().vertical && ctx.envOf(a.e).vrl) ? GA.start : GA.end;
        }
    bool isBase(ref const AxisItem a)
        => a.placed >= 0 && (o.items[a.placed].justify == GA.baseline || o.items[a.placed].justify == GA.lastBaseline)
            && !(o.items[a.placed].m.autos & (Margin.L | Margin.R))
            && !cyclicArea(a.e, false, o.colT, a.s, a.span, ctx);
    foreach (i, ref a; items)
    {
        if (!isBase(a))
            continue;
        const it = o.items[a.placed];
        const first = it.justify == GA.baseline;
        int v; // from the group's edge (first: the left; last: the right)
        if (ctx.orthogonalOf(a.e))
        {
            long room = rowGap64 * (it.rs - 1);
            foreach (ref rt; o.rowT[it.r0 .. it.r0 + it.rs])
                room = room < 0 || (rt.maxK != TF.fixed && rt.maxK != TF.percent) ? -1 : room + rt.maxV;
            const inl = room < 0 ? int.max : cast(int) (room / lu) - marS(it.m, true) - marE(it.m, true);
            const w = a.fixedV >= 0 ? a.fixedV : ctx.blockSizeOf(a.e, inl);
            // (a horizontal item flows down, as a vertical grid's columns do)
            const opp = !ctx.selfEnv().vertical && ctx.envOf(a.e).vrl;
            const ownFirst = first != opp; // the baseline set it asked for
            const bb = ctx.blockBaselineOf(a.e, inl, !ownFirst);
            // measured from its block start: the left (vertical-lr) or the right (vertical-rl)
            const fromLeft = bb < 0 ? 0 : opp ? w - bb : bb;
            v = first ? fromLeft : w - fromLeft;
        }
        else // synthesised at the line-under edge: the left (a horizontal grid), the bottom (a vertical one)
        {
            const size = a.fixedV >= 0 ? a.fixedV : ctx.maxContentOf(a.e);
            // (a vertical item whose dominant baseline is central: halfway, css-align-3 §9.1)
            v = ctx.envOf(a.e).central && ctx.envOf(a.e).vertical ? (first ? size / 2 : size - size / 2)
                : first != ctx.selfEnv().vertical ? 0 : size;
        }
        d[i] = cast(long) v * lu + (first ? a.padS + a.gapS + a.mar0 : a.padE + a.gapE + a.mar - a.mar0);
        if (first)
            maxF[a.s] = maxL(maxF[a.s], d[i]);
        else
            maxE[a.s + a.span - 1] = maxL(maxE[a.s + a.span - 1], d[i]);
    }
    foreach (i, ref a; items)
        if (isBase(a))
            a.shim = o.items[a.placed].justify == GA.baseline ? maxF[a.s] - d[i] : maxE[a.s + a.span - 1] - d[i];
}

/// Round 2: whether any item's width is transferred from the height its row gives it.
private bool anyRowDependent(scope const(Placed)[] items, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (ref it; items)
        if (rowDependent(it, ctx))
            return true;
    return false;
}

private bool rowDependent(ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    => ownRowDependent(it, ctx) || deepRowDependent(it, ctx);

/// Round 2: its own aspect ratio turns its row's height into its width.
private bool ownRowDependent(ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (!ctx.hasCss(it.e) || !ctx.aspectOf(it.e).active || ctx.widthOf(it.e).mode != SizeMode.fit || ctx.wKeyOf(it.e))
        return false;
    // a subgrid of our rows alone: its extent there is its area's, whatever its own height says
    if (it.part)
        return subRowsOnly(it, ctx);
    const h = ctx.heightOf(it.e).mode;
    return h == SizeMode.percent || (h == SizeMode.fit && !ctx.hKeyOf(it.e) && it.align_ == GA.stretch);
}

/// Round 2: a descendant's aspect ratio under a percentage-height chain does (`chrome_issue_325928327`).
private bool deepRowDependent(ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    => ctx.heightDepOf(it.e) && !it.part && ctx.widthOf(it.e).mode == SizeMode.fit && !ctx.wKeyOf(it.e)
        && !ownRowDependent(it, ctx);

/**
Round 2: an orthogonal item of auto width spanning a row that is not fixed: its width is its block size
in the inline size its row gives it, so, as the engines do (rather than §12.1 step 1's infinite room for
rows without a definite max), the columns are re-resolved once the rows are known.
*/
private bool orthoRowDependent(ref const Placed it, ref const GridOut o, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (it.part || !ctx.orthogonalOf(it.e) || ctx.widthOf(it.e).mode != SizeMode.fit || ctx.wKeyOf(it.e)
        || ctx.aspectOf(it.e).active)
        return false;
    foreach (ref rt; o.rowT[it.r0 .. it.r0 + it.rs])
        if (rt.minK != TF.fixed || rt.maxK != TF.fixed || rt.minV != rt.maxV)
            return true;
    return false;
}

private bool anyOrthoRowDependent(ref const GridOut o, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (ref it; o.items)
        if (orthoRowDependent(it, o, ctx))
            return true;
    return false;
}

/// Round 2: an orthogonal item's width (its block size, border box) in its area's height.
private int orthoWidth(ref const Placed it, ref GridOut o, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const ah = o.rowPos[it.r0 + it.rs - 1] + o.rowSize[it.r0 + it.rs - 1] - o.rowPos[it.r0];
    const aw = o.colPos[it.c0 + it.cs - 1] + o.colSize[it.c0 + it.cs - 1] - o.colPos[it.c0];
    Placed q = it;
    q.m = it.m.resolved(aw);
    return ctx.blockSizeOf(it.e, itemH(q, 0, ah, ctx));
}

/// Round 2: a row-dependent item's width from its area's height through its aspect ratio (−1: not one).
private int rowDependentWidth(ref const Placed it, ref GridOut o, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (!rowDependent(it, ctx))
        return -1;
    const ah = o.rowPos[it.r0 + it.rs - 1] + o.rowSize[it.r0 + it.rs - 1] - o.rowPos[it.r0];
    const aw = o.colPos[it.c0 + it.cs - 1] + o.colSize[it.c0 + it.cs - 1] - o.colPos[it.c0];
    Placed q = it;
    q.m = it.m.resolved(aw);
    const h = itemH(q, 0, ah, ctx);
    if (deepRowDependent(it, ctx))
        return ctx.clampOf(it.e, false, ctx.intrinsicAtHeight(it.e, false, h));
    const a = ctx.aspectOf(it.e);
    return ctx.clampOf(it.e, false, cast(int) (cast(long) h * a.w / a.h)); // its border box: contrib adds the margins
}

/// The rows of `solve` (and the grid's height and first baseline).
private void rows_(ref GridOut o, in Inst inst, in Grid p, scope const(int)[] hr, Pad inset, int ownRowGap, long rowGap64,
    int availW, int availH, int boundH, int rows, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    // ── rows ──
    if (hr.length)
    {
        hostLines(hr, inset.t, inset.b, ownRowGap, o.rowSize, o.rowPos);
        o.rowGap = ownRowGap >= 0 ? ownRowGap : hr[1];
    }
    else
    {
        Axis ax;
        ax.t = o.rowT;
        ax.rows = true;
        ax.cons = availH >= 0 ? Cons.definite : Cons.indefinite; // an indefinite height: rows at their limits
        ax.avail = availH >= 0 ? cast(long) availH * lu : -1;
        ax.bound = availH < 0 && boundH >= 0 ? cast(long) boundH * lu : -1;
        ax.gap = rowGap64;
        ax.items = collectRows(o, inst, availW, ctx);
        sizeAxis(ax, p.alignContent, ctx);
        positions(o.rowT, rowGap64, availH >= 0 ? availH : boundH, p.alignContent, p.alignSafe, ctx.rounding, o.rowSize, o.rowPos, ctx);
        // the shims the rows were sized with place the items
        foreach (ref ai; ax.items)
            if (ai.placed >= 0)
                o.items[ai.placed].shim = ai.shim;
    }
    o.height = rows ? o.rowPos[rows - 1] + o.rowSize[rows - 1] : 0;
    if (hr.length && availH >= 0)
        o.height = availH;
    // the grid's first baseline: the first baseline-aligned item in row 0, else the first item there
    Placed* first;
    // Round 2: an item with an auto margin in the block axis takes no part in baseline alignment
    bool shares(ref const Placed it) => (it.align_ == GA.baseline || it.align_ == GA.lastBaseline) // Round 2: last too
        && !(it.m.autos & (Margin.T | Margin.B));
    foreach (ref it; o.items)
        if (it.r0 == 0 && !it.part && (first is null || (shares(it) && !shares(*first))
            || (shares(it) == shares(*first) && it.c0 < first.c0)))
            first = &it;
    if (first !is null)
    {
        const aw = o.colPos[first.c0 + first.cs - 1] + o.colSize[first.c0 + first.cs - 1] - o.colPos[first.c0];
        const ah = o.rowPos[first.r0 + first.rs - 1] + o.rowSize[first.r0 + first.rs - 1] - o.rowPos[first.r0];
        Placed f = *first;
        f.m = first.m.resolved(aw);
        const w = itemW(f, aw, ctx);
        const h = itemH(f, w, ah, ctx);
        // Round 1: from the same aligned geometry arrange places it at
        o.baseline = o.rowPos[0] + placeIn(first.align_, ah, h, f.m, true, first.shim)
            + (first.align_ == GA.lastBaseline ? ctx.lastBaselineOf(first.e, w) : ctx.baselineOf(first.e, w));
    }
    // Round 2: the last baseline (css-grid-2 §11.8): the last row's baseline-aligned item, else its last item in
    // grid order, by that item's own (last) baseline; only when asked (it measures that item again)
    if (rows && ctx.wantsLastBaseline)
    {
        int lastRow = -1;
        foreach (ref it; o.items)
            if (!it.part && it.r0 + it.rs - 1 > lastRow)
                lastRow = it.r0 + it.rs - 1;
        Placed* lst;
        bool sharesL(ref const Placed it) => (it.align_ == GA.baseline || it.align_ == GA.lastBaseline)
            && !(it.m.autos & (Margin.T | Margin.B));
        foreach (ref it; o.items)
            if (!it.part && it.r0 <= lastRow && lastRow < it.r0 + it.rs && (lst is null || (sharesL(it) && !sharesL(*lst))
                || (sharesL(it) == sharesL(*lst) && it.c0 >= lst.c0)))
                lst = &it;
        if (lst !is null)
        {
            const aw = o.colPos[lst.c0 + lst.cs - 1] + o.colSize[lst.c0 + lst.cs - 1] - o.colPos[lst.c0];
            const ah = o.rowPos[lst.r0 + lst.rs - 1] + o.rowSize[lst.r0 + lst.rs - 1] - o.rowPos[lst.r0];
            Placed f = *lst;
            f.m = lst.m.resolved(aw);
            const w = itemW(f, aw, ctx);
            const h = itemH(f, w, ah, ctx);
            o.last = o.rowPos[lst.r0] + placeIn(lst.align_, ah, h, f.m, true, lst.shim)
                + (lst.align_ == GA.baseline ? ctx.baselineOf(lst.e, w) : ctx.lastBaselineOf(lst.e, w));
        }
    }
}

/// The offset of an item of size `size` in an area of `area` (`shim`: a baseline's, ×64).
private int alignOffset(GA a, int area, int size, long shim) @safe pure nothrow @nogc
    => a == GA.end ? area - size : a == GA.center ? (area - size) / 2 : a == GA.baseline ? cast(int) (shim / lu)
        : a == GA.lastBaseline ? area - size - cast(int) (shim / lu) : 0; // Round 2: last baselines align at the end

/// An item's width in an area `aw` wide: fixed, a percentage of the area,
/// stretched, or (Round 1) `fit-content`: min(max-content, max(min-content, area)).
private int itemW(ref const Placed it, int aw, scope ref LayoutCtx ctx, int ah = -1) @safe pure nothrow @nogc
{
    const s = ctx.widthOf(it.e);
    const room = aw - marS(it.m, false) - marE(it.m, false); // Round 2: the area less its margins
    int w;
    if (ah >= 0 && it.justify != GA.stretch && deepRowDependent(it, ctx))
    {
        const h = itemH(it, 0, ah, ctx);
        w = min(ctx.intrinsicAtHeight(it.e, false, h), max(ctx.intrinsicAtHeight(it.e, true, h), room));
    }
    else if (ah >= 0 && (it.justify != GA.stretch || it.jNormal) && rowDependent(it, ctx))
    {
        // Round 2: its width follows the height its row gives it (§12.1); `normal` sizes it as a block
        // with a ratio, so the transferred width wins over its column (overflowing it in a subgrid,
        // whose columns take no re-run: `subgrid-item-aspect-ratio-001`)
        const a = ctx.aspectOf(it.e);
        w = cast(int) (cast(long) itemH(it, 0, ah, ctx) * a.w / a.h);
    }
    else if (s.mode == SizeMode.fixed)
        w = s.value;
    else if (s.mode == SizeMode.percent)
        w = cast(int) (cast(long) aw * s.value / 100);
    else if (const key = ctx.wKeyOf(it.e)) // Round 2: `min-content` … `stretch`
        w = key == SizeKey.minContent ? ctx.minContentOf(it.e) : key == SizeKey.maxContent ? ctx.maxContentOf(it.e)
            : key == SizeKey.stretch ? room : min(ctx.maxContentOf(it.e), max(ctx.minContentOf(it.e), room));
    else if (it.justify == GA.stretch && !autoS(it.m, false) && !autoE(it.m, false))
        w = room;
    else if (ah >= 0 && ctx.orthogonalOf(it.e) && !ctx.aspectOf(it.e).active)
        w = ctx.blockSizeOf(it.e, itemH(it, 0, ah, ctx)); // Round 2: its block size, in the inline size its area gives
    else // Round 2: fit-content, with its percentage padding resolved against the area (0 in its intrinsic sizes)
    {
        const extra = ctx.pctPadWOf(it.e, aw);
        w = min(ctx.maxContentOf(it.e) + extra, max(ctx.minContentOf(it.e) + extra, room));
    }
    return ctx.clampOf(it.e, false, w, aw);
}

/// An item's height at width `w` in an area `ah` tall.
private int itemH(ref const Placed it, int w, int ah, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const s = ctx.heightOf(it.e);
    int h;
    if (it.part && subRowsOnly(it, ctx))
        return max(ah - marS(it.m, true) - marE(it.m, true), 0); // Round 2: a subgrid of our rows fills them
    if (s.mode == SizeMode.fixed)
        h = s.value;
    else if (s.mode == SizeMode.percent)
        h = cast(int) (cast(long) ah * s.value / 100);
    else if (ctx.hKeyOf(it.e) == SizeKey.stretch)
        h = max(ah - marS(it.m, true) - marE(it.m, true), 0);
    else if (it.align_ == GA.stretch && !autoS(it.m, true) && !autoE(it.m, true) && !ctx.hKeyOf(it.e))
        h = max(ah - marS(it.m, true) - marE(it.m, true), 0);
    else if (ctx.orthogonalOf(it.e) && !ctx.aspectOf(it.e).active) // Round 2: fit-content in the area, of its inline sizes
        h = min(ctx.inlineSizeOf(it.e, false), max(ctx.inlineSizeOf(it.e, true), ah - marS(it.m, true) - marE(it.m, true)));
    else
        return ctx.clampOf(it.e, true, ctx.heightForOf(it.e, w), ah);
    return ctx.clampOf(it.e, true, h, ah, w); // (`w`: an intrinsic keyword min/max height)
}

/// Round 2: whether participant `it` subgrids our rows and not our columns.
private bool subRowsOnly(ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const sub = subOf(it, ctx);
    if (sub is null)
        return false;
    const sm = subMap(it.e, ctx);
    return subR(*sub, sm) && !subC(*sub, sm);
}

/// The subgrid params of participant `it`, or null.
private const(Grid)* subOf(ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    => it.part ? ctx.paramsOf!Grid(it.e) : null;

/// An explicit (fixed) size of `e` in an axis, or −1 (a percentage is
/// cyclic in intrinsic sizing: `auto`). Round 2: `w`, its width, resolves an intrinsic keyword min/max height.
private int fixedIn(Elem e, bool rows, scope ref LayoutCtx ctx, int w = -1) @safe pure nothrow @nogc
{
    const s = rows ? ctx.heightOf(e) : ctx.widthOf(e);
    return s.mode == SizeMode.fixed ? ctx.clampOf(e, rows, s.value, -1, rows ? w : -1) : -1; // Round 2: clamped by its min/max
}

/**
Column-axis items of `items` (a grid `span` tracks wide): a subgrid that
subgrids columns contributes its own children instead, each at its edge
carrying the subgrid's inset and inside it half its gap difference (§9).
Round 1: an empty edge track gets the spec's hypothetical item — each item
of the nearest occupied track, its span stretched to the edge.
*/
private AxisItem[] collectCols(ref GridOut o, in Inst inst, int span, int gap, scope ref LayoutCtx ctx,
    scope const(int)[] rowSz = null, int rowGap = 0) @safe pure nothrow @nogc
{
    auto items = o.items;
    const count = 2 * (items.length + deepCount(items, ctx)) + 1;
    auto out_ = ctx.allocUninit!AxisItem(count); // Round 3: each slot used is assigned whole (`add`)
    size_t m;
    void add(AxisItem a)
    {
        out_[m++] = a;
    }
    collectColsInto(items, 0, 0, 0, span, gap, true, &add, ctx, rowSz, rowGap);
    return out_[0 .. m];
}

private void collectColsInto(scope Placed[] items, int offset, long edgeL, long edgeR, int span, int gap, bool direct,
    scope void delegate(AxisItem) @safe pure nothrow @nogc add, scope ref LayoutCtx ctx,
    scope const(int)[] rowSz = null, int rowGap = 0) @safe pure nothrow @nogc
{
    foreach (idx, ref it0; items)
    {
        Placed it = it0; // Round 2: percentage margins are 0 while the columns are sized (indefinite)
        it.m = it0.m.resolved(-1);
        // and so is percentage padding, whatever an earlier arrange set: a vertical item's inline
        // contribution (`minContentOf` in a vertical grid) reads the basis as it is now set
        ctx.cbOf(it.e, -1);
        const sub = subOf(it, ctx);
        const padS = it.c0 == 0 ? edgeL : 0, padE = it.c0 + it.cs == span ? edgeR : 0;
        const sm = sub !is null ? subMap(it.e, ctx) : SubMap.init;
        if (sub !is null && subC(*sub, sm))
        {
            // Round 2: placed in its own axes (an orthogonal or reversed one mapped into ours), with the
            // names of the lines we hand it and each nested participant's
            int nc, nr;
            auto subItems = placeSub(*sub, it, true, subR(*sub, sm), nc, nr, ctx);
            ctx.cbOf(it.e, -1); // Round 2: its percentage padding is 0 while our columns are sized (cyclic)
            // Round 3: and a container's own lengths (its padding, its gap) are read at the provisional basis, its
            // width being what our columns are deciding (as its intrinsic width reads them). Read as the last
            // context left them, they were the basis its arrange had committed: a subgrid container measured one
            // way before its host arranged it and another after (fuzz seed 100208: measure ≠ arrange)
            ctx.enter(it.e, -1);
            const ins = ctx.insetOf(it.e);
            const ownGap = gapC(*sub, sm).isSet ? max(0, ctx.resolveOf(it.e, gapC(*sub, sm))) : gap;
            const halfDiff = cast(long) (ownGap - gap) * lu / 2; // ±: the subgrid's gap against ours
            // Round 2: its edge layer is its margin, border and padding, start and end as our columns run
            const rtlF = ctx.selfEnv().rtl;
            const l = cast(long) ((rtlF ? ins.r : ins.l) + startMar(it.m, false, rtlF)) * lu + padS;
            const r = cast(long) ((rtlF ? ins.l : ins.r) + endMar(it.m, false, rtlF)) * lu + padE;
            // its children: inner sides beside a gap carry half the gap difference
            void addInner(AxisItem a)
            {
                if (a.s > offset + it.c0)
                    a.gapS += halfDiff;
                if (a.s + a.span < offset + it.c0 + it.cs)
                    a.gapE += halfDiff;
                add(a);
            }
            // Round 2: the rows its items sit in, when they are known (an orthogonal item lays out in them)
            int subGap;
            const subRows = subR(*sub, sm) ? (rowSz.length >= it.r0 + it.rs ? rowSz[it.r0 .. it.r0 + it.rs] : null)
                : sm.swap ? null : ownRowSizes(*sub, it, rowSz, rowGap, nr, subGap, ctx);
            if (subR(*sub, sm))
                subGap = gapR(*sub, sm).isSet ? max(0, ctx.resolveOf(it.e, gapR(*sub, sm))) : rowGap;
            collectColsInto(subItems, offset + it.c0, l, r, it.cs, ownGap, false, &addInner, ctx, subRows, subGap);
            edgeLayers(subItems, it, offset + it.c0, it.cs, l, r, false, add);
            continue;
        }
        AxisItem a;
        a.e = it.e;
        a.s = offset + it.c0;
        a.span = it.cs;
        a.padS = padS;
        a.padE = padE;
        a.fixedV = fixedIn(it.e, false, ctx);
        a.scroll = ctx.clipsOf(it.e);
        a.placed = direct ? cast(int) idx : -1;
        // Round 3: a container item's padding at the provisional basis, as its intrinsic width reads it
        const ins = ctx.insetAt(it.e, -1);
        a.inset = cast(long) (ins.l + ins.r) * lu;
        setBox(a, it, false, ctx);
        // Round 2: an orthogonal item in a subgrid whose rows are known: its block size in the room they give
        if (rowSz.length >= it.r0 + it.rs && a.fixedV < 0 && ctx.orthogonalOf(it.e))
        {
            long room = cast(long) rowGap * (it.rs - 1);
            foreach (k; it.r0 .. it.r0 + it.rs)
                room += rowSz[k];
            const inl = cast(int) room - marS(it.m, true) - marE(it.m, true);
            a.minC = a.maxC = cast(long) ctx.blockSizeOf(it.e, inl) * lu;
        }
        // Round 2: an aspect ratio under a percentage or stretched height in such rows: its width follows them
        else if (!direct && rowSz.length >= it.r0 + it.rs && a.fixedV < 0 && ownRowDependent(it, ctx))
        {
            int ah = rowGap * (it.rs - 1);
            foreach (k; it.r0 .. it.r0 + it.rs)
                ah += rowSz[k];
            const ar = ctx.aspectOf(it.e);
            a.minC = a.maxC = cast(long) ctx.clampOf(it.e, false, cast(int) (cast(long) itemH(it, 0, ah, ctx) * ar.w / ar.h)) * lu;
        }
        add(a);
    }
}

/// Row-axis items: each at the width the columns give it; a subgrid that
/// subgrids rows contributes its children (at its own columns' widths).
private AxisItem[] collectRows(ref GridOut o, in Inst inst, int availW, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const count = 2 * (o.items.length + deepCount(o.items, ctx)) + 1;
    auto out_ = ctx.allocUninit!AxisItem(count); // Round 3: each slot used is assigned whole (`add`)
    size_t m;
    void add(AxisItem a)
    {
        out_[m++] = a;
    }
    collectRowsInto(o.items, o.colSize, o.colPos, 0, 0, 0, cast(int) o.rowT.length, o.rowGap, true, &add, o, ctx);
    auto items = out_[0 .. m];
    // Round 1: baseline shims per sharing group — the baseline-aligned items starting in a row, any span
    bool anyBase;
    foreach (ref it; o.items)
        anyBase = anyBase || it.align_ == GA.baseline;
    if (anyBase)
    {
        auto maxB = ctx.alloc!long(o.rowT.length);
        auto bl = ctx.alloc!long(items.length);
        maxB[] = long.min;
        // Round 2: an item with an auto margin in the block axis does not take part (css-align-3 §9.2)
        bool isBase(ref const AxisItem a)
            => (a.placed >= 0 ? o.items[a.placed].align_ == GA.baseline
                : itemOf(a.e, decode(ctx.dataOf(a.e)), ctx).align_ == GA.baseline)
                && !(ctx.marginOf(a.e).autos & (Margin.T | Margin.B))
                && !cyclicArea(a.e, true, o.rowT, a.s, a.span, ctx);
        foreach (i, ref a; items)
            if (isBase(a))
            {
                // Round 2: a synthesised baseline at the bottom of a percentage height resolved against
                // fixed rows (the query sees no area: its auto height)
                int b = ctx.baselineOf(a.e, a.otherW);
                const hs = ctx.heightOf(a.e);
                const se = ctx.selfEnv();
                if (hs.mode == SizeMode.percent && !ctx.ownBaselineOf(a.e) && (!se.vertical || se.vrl))
                {
                    long room = o.rowGap * (a.span - 1);
                    foreach (ref rt; o.rowT[a.s .. a.s + a.span])
                        room = room < 0 || rt.maxK != TF.fixed || rt.minK != TF.fixed ? -1 : room + rt.maxV / lu;
                    if (room >= 0)
                        b = ctx.clampOf(a.e, true, cast(int) (room * hs.value / 100), cast(int) room);
                }
                bl[i] = cast(long) b * lu + a.padS + a.gapS + a.mar0;
                maxB[a.s] = maxL(maxB[a.s], bl[i]);
            }
        foreach (i, ref a; items)
            if (isBase(a))
                a.shim = maxB[a.s] - bl[i];
    }
    // Round 2: last-baseline groups: the items ending in a row align their last baselines, the shim
    // (the largest descent below one less its own) at their end
    bool anyLast;
    foreach (ref it; o.items)
        anyLast = anyLast || it.align_ == GA.lastBaseline;
    if (anyLast)
    {
        auto maxD = ctx.alloc!long(o.rowT.length);
        auto dd = ctx.alloc!long(items.length);
        maxD[] = long.min;
        bool isLast(ref const AxisItem a)
            => a.placed >= 0 && o.items[a.placed].align_ == GA.lastBaseline
                && !(ctx.marginOf(a.e).autos & (Margin.T | Margin.B))
                && !cyclicArea(a.e, true, o.rowT, a.s, a.span, ctx);
        foreach (i, ref a; items)
            if (isLast(a))
            {
                const h = a.fixedV >= 0 ? a.fixedV : ctx.heightForOf(a.e, a.otherW);
                dd[i] = cast(long) (h - ctx.lastBaselineOf(a.e, a.otherW)) * lu + (a.mar - a.mar0) + a.padE + a.gapE;
                const end = a.s + a.span - 1;
                maxD[end] = maxL(maxD[end], dd[i]);
            }
        foreach (i, ref a; items)
            if (isLast(a))
                a.shim = maxD[a.s + a.span - 1] - dd[i];
    }
    return items;
}

private void collectRowsInto(scope Placed[] items, scope const(int)[] colSize, scope const(int)[] colPos,
    int offset, long edgeT, long edgeB, int span, int gap, bool direct,
    scope void delegate(AxisItem) @safe pure nothrow @nogc add, ref GridOut o, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (idx, ref it0; items)
    {
        const ax = colPos[it0.c0];
        const aw = colPos[it0.c0 + it0.cs - 1] + colSize[it0.c0 + it0.cs - 1] - ax;
        Placed it = it0; // Round 2: percentage margins against the area's width (known when sizing rows)
        it.m = it0.m.resolved(aw);
        ctx.cbOf(it.e, aw); // and percentage padding
        const padS = it.r0 == 0 ? edgeT : 0, padE = it.r0 + it.rs == span ? edgeB : 0;
        const sub = subOf(it, ctx);
        const sm = sub !is null ? subMap(it.e, ctx) : SubMap.init;
        if (sub !is null && subC(*sub, sm) && !subR(*sub, sm))
            publishCols(o, it, colSize, colPos, gap, ctx); // its rows are its own: it measures on our columns
        if (sub !is null && subR(*sub, sm))
        {
            const rtlF = ctx.selfEnv().rtl;
            // Round 1: its own width, not the area's (Round 2: less its margins when it subgrids our columns)
            const w = subC(*sub, sm) ? aw - marS(it.m, false) - marE(it.m, false) : itemW(it, aw, ctx);
            ctx.enter(it.e, w);
            const ins = ctx.insetOf(it.e);
            const innerW = w - ins.l - ins.r;
            GridOut so;
            int[] cs, cp;
            if (subC(*sub, sm))
            {
                int sc, sr; // Round 2: in its own axes, mapped into ours, with our line names
                so.items = placeSub(*sub, it, true, true, sc, sr, ctx);
                cs = ctx.alloc!int(it.cs);
                cp = ctx.alloc!int(it.cs);
                foreach (k; 0 .. it.cs)
                {
                    cp[k] = colPos[it.c0 + k] - ax - (rtlF ? ins.r : ins.l) - startMar(it.m, false, rtlF);
                    cs[k] = colSize[it.c0 + k];
                }
            }
            else if (sm.swap)
            {
                // Round 2: an orthogonal one: its columns are our rows (their count and names, sizes unknown)
                // and its own rows run along our columns: solved as it solves them, then mapped into ours
                auto fake = ctx.alloc!int(4 + 2 * it.rs);
                fake[0] = it.rs;
                fake[1] = gap;
                foreach (k; 0 .. it.rs)
                {
                    fake[2 + 2 * k] = 0;
                    fake[3 + 2 * k] = -1;
                }
                fake[2 + 2 * it.rs] = 0;
                fake[3 + 2 * it.rs] = 0;
                const(int)[] ic, ir;
                namesFor(sm, null, it.namesR, ic, ir, ctx);
                const si = Inst(sub, it.e, withNames(fake, ic, null, ctx), ic, ir);
                solve(so, si, -1, Cons.maxContent, -1, true, ctx);
                const n = cast(int) so.rowSize.length;
                cs = ctx.alloc!int(n);
                cp = ctx.alloc!int(n);
                const total = n ? so.rowPos[n - 1] + so.rowSize[n - 1] : 0;
                foreach (k; 0 .. n)
                {
                    const j = sm.revC ? n - 1 - k : k;
                    cs[k] = so.rowSize[j];
                    cp[k] = sm.revC ? total - so.rowPos[j] - so.rowSize[j] : so.rowPos[j];
                }
                mapItems(so.items, sm, n, it.rs, ctx);
            }
            else
            {
                // Round 1: its columns are its own: solved as it solves them (its basis, gaps, auto-fit
                // collapse) on rows handed down from us, which only fix their count here
                auto fake = ctx.alloc!int(4 + 2 * it.rs);
                fake[0] = 0;
                fake[1] = 0;
                fake[2] = it.rs;
                fake[3] = gap;
                const(int)[] ic, ir; // Round 2: with the names of the rows we hand it
                namesFor(sm, null, it.namesR, ic, ir, ctx);
                const si = Inst(sub, it.e, fake, ic, ir);
                solve(so, si, innerW, Cons.definite, -1, false, ctx);
                cs = so.colSize;
                cp = so.colPos;
            }
            // clip our columns to the subgrid's content box (its edge tracks lose its margin, border and padding);
            // Round 2: its own columns are its areas as they are, overflowing it or not (`auto-track-sizing-001#2`:
            // an auto column as wide as its item's min-content, wider than the subgrid)
            int[] ccs = ctx.alloc!int(cs.length), ccp = ctx.alloc!int(cp.length);
            ccs[] = cs[];
            ccp[] = cp[];
            if (subC(*sub, sm))
                foreach (k; 0 .. cs.length)
                {
                    int s = cp[k] < 0 ? 0 : cp[k];
                    int e = cp[k] + cs[k] > innerW ? innerW : cp[k] + cs[k];
                    ccp[k] = s;
                    ccs[k] = e > s ? e - s : 0;
                }
            const ownGap = gapR(*sub, sm).isSet ? max(0, ctx.resolveOf(it.e, gapR(*sub, sm))) : gap;
            const halfDiff = cast(long) (ownGap - gap) * lu / 2;
            void addInner(AxisItem a)
            {
                if (a.s > offset + it.r0)
                    a.gapS += halfDiff;
                if (a.s + a.span < offset + it.r0 + it.rs)
                    a.gapE += halfDiff;
                add(a);
            }
            collectRowsInto(so.items, ccs, ccp, offset + it.r0, cast(long) (ins.t + marS(it.m, true)) * lu + padS,
                cast(long) (ins.b + marE(it.m, true)) * lu + padE,
                it.rs, ownGap, false, &addInner, o, ctx);
            edgeLayers(so.items, it, offset + it.r0, it.rs, cast(long) (ins.t + marS(it.m, true)) * lu + padS,
                cast(long) (ins.b + marE(it.m, true)) * lu + padE, true, add);
            continue;
        }
        AxisItem a;
        a.e = it.e;
        a.s = offset + it.r0;
        a.span = it.rs;
        a.padS = padS;
        a.padE = padE;
        a.scroll = ctx.clipsOf(it.e);
        a.otherW = itemW(it, aw, ctx);
        a.fixedV = fixedIn(it.e, true, ctx, a.otherW);
        a.placed = direct ? cast(int) idx : -1;
        const ins = ctx.insetAt(it.e, a.otherW); // Round 3: a container item's padding at its width, as its height reads it
        a.inset = cast(long) (ins.t + ins.b) * lu;
        setBox(a, it, true, ctx);
        if (a.fixedV < 0 && ctx.orthogonalOf(it.e) && !ctx.aspectOf(it.e).active) // Round 2: an orthogonal item's inline sizes
        {
            a.minC = cast(long) ctx.inlineSizeOf(it.e, true) * lu;
            a.maxC = cast(long) ctx.inlineSizeOf(it.e, false) * lu;
        }
        add(a);
    }
}

/// Publishes our spanned columns to a subgrid (border-box relative).
private void publishCols(ref GridOut o, ref const Placed it, scope const(int)[] colSize, scope const(int)[] colPos, int rowGap,
    scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    => publishMapped(it, it.cs, colGapOf(it, colSize, colPos), colSize, colPos, 0, rowGap, null, null, ctx);

/// The gap between our columns (what a subgrid inherits): from the lines themselves.
private int colGapOf(ref const Placed it, scope const(int)[] colSize, scope const(int)[] colPos) @safe pure nothrow @nogc
    => it.cs > 1 ? colPos[it.c0 + 1] - colPos[it.c0] - colSize[it.c0] : 0;

/// In arrange: hand a subgrid the lines of every axis it subgrids.
private void publishTo(ref GridOut o, ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const sub = subOf(it, ctx);
    if (sub is null)
        return;
    const sm = subMap(it.e, ctx);
    const nc = subC(*sub, sm) ? it.cs : 0, nr = subR(*sub, sm) ? it.rs : 0;
    const rg = nr > 1 ? o.rowPos[it.r0 + 1] - o.rowPos[it.r0] - o.rowSize[it.r0] : o.rowGap;
    publishMapped(it, nc, nc ? colGapOf(it, o.colSize, o.colPos) : o.colGap, o.colSize, o.colPos, nr, rg, o.rowSize,
        o.rowPos, ctx);
}

/// Round 1: the items a subgrid chain below `items` could contribute —
/// participants' children, recursively; an ordinary item's subtree is its own.
private size_t deepCount(scope const(Placed)[] items, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    size_t n;
    foreach (ref it; items)
        if (it.part)
            n += descendants(it.e, ctx);
    return n;
}

private size_t descendants(Elem e, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    size_t n;
    foreach (j; 0 .. ctx.countOf(e))
    {
        const k = ctx.kidOf(e, j);
        n += 1;
        if (ctx.participantOf(k, e))
            n += descendants(k, ctx);
    }
    return n;
}

/// Round 2: an axis item's margins (auto sides count as 0) and its specified minimum.
private void setBox(ref AxisItem a, ref const Placed it, bool rows, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    a.mar = cast(long) (marS(it.m, rows) + marE(it.m, rows)) * lu;
    a.mar0 = cast(long) marS(it.m, rows) * lu;
    if (!ctx.hasCss(it.e))
        return;
    const css = ctx.cssOf(it.e);
    const mn = rows ? css.minH : css.minW;
    a.minSpec = mn.mode == SizeMode.fixed ? ctx.clampOf(it.e, rows, mn.value) : mn.mode == SizeMode.percent ? 0 : -1;
    // Round 2: `min-width: min-content` …, its intrinsic size (in the rows: auto, its content height unknown here)
    const kMin = !rows && css.minWKey ? ctx.limitOf(it.e, false, false, -1, -1) : -1;
    if (kMin >= 0)
        a.minSpec = ctx.clampOf(it.e, false, kMin);
    const key = rows ? css.hKey : css.wKey;
    // (in either axis: the three engines; `fit-content` too, as Chromium and WebKit size it:
    // `grid-item-min-contribution-fit-content-001`)
    a.prefDefinite = key == SizeKey.minContent || key == SizeKey.maxContent || key == SizeKey.fitContent;
    a.inset -= cast(long) (rows ? css.gutter.t + css.gutter.b : css.gutter.l + css.gutter.r) * lu; // a gutter squeezes
}

/// Round 2: the start/end margin of an axis (auto: 0).
private int marS(in Margin m, bool rows) @safe pure nothrow @nogc
    => rows ? (m.autos & Margin.T ? 0 : m.t) : (m.autos & Margin.L ? 0 : m.l);
private int marE(in Margin m, bool rows) @safe pure nothrow @nogc
    => rows ? (m.autos & Margin.B ? 0 : m.b) : (m.autos & Margin.R ? 0 : m.r);
private bool autoS(in Margin m, bool rows) @safe pure nothrow @nogc => (m.autos & (rows ? Margin.T : Margin.L)) != 0;
private bool autoE(in Margin m, bool rows) @safe pure nothrow @nogc => (m.autos & (rows ? Margin.B : Margin.R)) != 0;

/**
Round 2: the offset of an item's border box (`size`) in an area `area` long:
its start margin, then auto margins absorb positive free space (both: centred),
else the self-alignment `a` in the area less the margins (`shim`: a baseline's, ×64).
*/
private int placeIn(GA a, int area, int size, in Margin m, bool rows, long shim, bool safe = false) @safe pure nothrow @nogc
{
    const ms = marS(m, rows), me = marE(m, rows);
    const free = area - size - ms - me;
    const as = autoS(m, rows), ae = autoE(m, rows);
    if ((as || ae) && free > 0)
        return ms + (as && ae ? free / 2 : as ? free : 0);
    if (safe && free < 0) // `safe`: an overflowing item aligns to the start
        return ms;
    return ms + alignOffset(a, area - ms - me, size, shim);
}

// ── Round 2: placement by line names (css-grid-2 §8.3) ──────────────────────

/// One placement property (`grid-column-start`, …): `auto`; a line `n`,
/// `name` or `n name`; a span `span n`, `span name` or `span n name`.
struct GridLine
{
    int n;        // the integer (0: none)
    string name;  // a custom ident (null: none)
    bool span;
    bool isAuto() const scope @safe pure nothrow @nogc => n == 0 && name is null && !span;
}

/// Round 2: a grid item's placement record (`ui.itemData(GridItem(…))`):
/// named lines, `span name`, spans and lines of any size; `cell()`/`area()`'s
/// four ints remain for the common case.
struct GridItem
{
    GridLine colStart, colEnd, rowStart, rowEnd;
    GA justify, align_;
    bool justifySafe, alignSafe; // `safe` self-alignment (overflow aligns to start)
}

/// `grid-area: name` as a record: every line is `name` (its `-start`/`-end` lines, or a line so named).
GridItem areaItem(string name, GA justify = GA.normal, GA align_ = GA.normal) @safe pure nothrow @nogc
    => GridItem(GridLine(0, name), GridLine(0, name), GridLine(0, name), GridLine(0, name), justify, align_);

/// Whether `s` is `name ~ suffix`.
private bool eq(scope const(char)[] s, scope const(char)[] name, scope const(char)[] suffix) @safe pure nothrow @nogc
    => s.length == name.length + suffix.length && s[0 .. name.length] == name && s[name.length .. $] == suffix;

/// One axis' lines as placement sees them: the explicit grid's names
/// (template, auto-repeat, the areas' implicit `-start`/`-end` names).
private struct Lines
{
    const(string[])[] names;  // per template line
    AutoRepeat rep;
    int repAt = -1, repN;     // the repeat's place and expanded track count
    int count;                // explicit tracks
    const(string)[] areas;
    bool cols, valid = true;
    const(int)[] inh; // Round 2: inherited names (a subgrid's): per line a count, then name hashes
    const(string[])[] post; // Round 2: a subgrid's names after its names-only auto-fill repeat
    bool subRep;            // ditto: `rep` is that repeat (`repN` lines of it from `repAt`)
    bool clampAreas;        // Round 2: a subgridded axis: area lines past its span clamp to its last line

    private bool inherited(int l, scope const(char)[] name, scope const(char)[] sfx) const scope @safe pure nothrow @nogc
    {
        if (inh.length == 0)
            return false;
        const h = nameHash2(name, sfx);
        size_t at;
        foreach (k; 0 .. l + 1)
        {
            if (at >= inh.length)
                return false;
            const n = inh[at];
            if (k == l)
            {
                foreach (x; inh[at + 1 .. at + 1 + n])
                    if (x == h)
                        return true;
                return false;
            }
            at += 1 + n;
        }
        return false;
    }

    private static bool inList(scope const(string)[] l, scope const(char)[] name, scope const(char)[] sfx) @safe pure nothrow @nogc
    {
        foreach (s; l)
            if (eq(s, name, sfx))
                return true;
        return false;
    }

    private bool tmpl(int k, scope const(char)[] name, scope const(char)[] sfx) const scope @safe pure nothrow @nogc
        => k >= 0 && k < names.length && inList(names[k], name, sfx);

    /// Whether explicit line `l` (0-based, 0 … count) carries `name`.
    bool has(int l, scope const(char)[] name, scope const(char)[] sfx = null) const scope @safe pure nothrow @nogc
    {
        if (l < 0 || l > count)
            return false;
        if (areaLine(l, name, sfx) || inherited(l, name, sfx))
            return true;
        if (!valid)
            return false;
        if (subRep) // Round 2: a subgrid's names-only `repeat(auto-fill, …)`
        {
            if (l < repAt)
                return tmpl(l, name, sfx);
            if (l < repAt + repN)
                return inList(rep.names[(l - repAt) % rep.names.length], name, sfx);
            const q = l - repAt - repN;
            return q < post.length && inList(post[q], name, sfx);
        }
        if (repAt < 0)
            return tmpl(l, name, sfx);
        const rl = cast(int) rep.tracks.length;
        if (l < repAt)
            return tmpl(l, name, sfx);
        if (l == repAt)
            return tmpl(repAt, name, sfx) || (rep.names.length > 0 && inList(rep.names[0], name, sfx));
        if (l < repAt + repN)
        {
            const j = (l - repAt) % rl;
            if (j == 0)
                return (rep.names.length > rl && inList(rep.names[rl], name, sfx)) || (rep.names.length && inList(rep.names[0], name, sfx));
            return j < rep.names.length && inList(rep.names[j], name, sfx);
        }
        if (l == repAt + repN)
            return (rep.names.length > rl && inList(rep.names[rl], name, sfx)) || inList(rep.after, name, sfx);
        return tmpl(l - repN, name, sfx);
    }

    /// The implicit names of `grid-template-areas`: `x-start` and `x-end` around area `x`.
    private bool areaLine(int l, scope const(char)[] name0, scope const(char)[] sfx) const scope @safe pure nothrow @nogc
    {
        if (areas.length == 0)
            return false;
        // the logical name is `name0 ~ sfx`
        bool start, end;
        const(char)[] base;
        if (sfx.length)
        {
            start = sfx == "-start";
            end = sfx == "-end";
            base = name0;
        }
        else
        {
            start = name0.length > 6 && name0[$ - 6 .. $] == "-start";
            end = name0.length > 4 && name0[$ - 4 .. $] == "-end";
            base = start ? name0[0 .. $ - 6] : end ? name0[0 .. $ - 4] : null;
        }
        if (!start && !end)
            return false;
        int r0, r1, c0, c1;
        if (!Areas(areas).find(nameHash(base), r0, r1, c0, c1))
            return false;
        int v = cols ? (start ? c0 : c1) : (start ? r0 : r1);
        if (clampAreas && v > count)
            v = count;
        return l == v;
    }

    /// Whether any explicit line carries `name`.
    bool any(scope const(char)[] name, scope const(char)[] sfx = null) const scope @safe pure nothrow @nogc
    {
        foreach (l; 0 .. count + 1)
            if (has(l, name, sfx))
                return true;
        return false;
    }

    /// The `n`th line named `name` from line `from` in direction `dir` (±1),
    /// `from` itself included when `inclusive`; past the explicit grid every
    /// implicit line counts as named (§8.3).
    int nth(scope const(char)[] name, int n, int from, int dir, bool inclusive, scope const(char)[] sfx = null) const scope @safe pure nothrow @nogc
    {
        int l = inclusive ? from : from + dir;
        for (;;)
        {
            // (§8.3.1: only the implicit lines on the side the search runs toward are assumed to be named)
            const implicit = dir > 0 ? l > count : l < 0;
            if (implicit || (l >= 0 && l <= count && has(l, name, sfx)))
            {
                if (--n == 0)
                    return l;
                if (implicit && (dir > 0 ? l > count : l < 0)) // the rest are all implicit: jump
                    return l + dir * n;
            }
            l += dir;
        }
    }
}

/**
§8.3 and §8.3.1 for one axis: a start and an end property (resolved against
`L`) to a 0-based start line (it may be negative: implicit tracks before the
explicit grid), a span, and whether the position is definite.
*/
private void resolveLines(in GridLine a, in GridLine b, in Lines L, out int s, out int sp, out bool def)
    @safe pure nothrow @nogc
{
    // a line property alone: an index, or none (auto, or a span)
    bool line(in GridLine g, bool isEnd, out int at) @safe pure nothrow @nogc
    {
        if (g.span || g.isAuto)
            return false;
        if (g.name is null)
        {
            at = g.n > 0 ? g.n - 1 : L.count + 1 + g.n;
            return true;
        }
        if (g.n == 0)
        {
            // a bare name: the area's -start/-end line, else the first line so named, else an implicit one
            const sfx = isEnd ? "-end" : "-start";
            if (L.any(g.name, sfx))
            {
                at = L.nth(g.name, 1, 0, 1, true, sfx);
                return true;
            }
            at = L.nth(g.name, 1, 0, 1, true);
            return true;
        }
        at = g.n > 0 ? L.nth(g.name, g.n, 0, 1, true) : L.nth(g.name, -g.n, L.count, -1, true);
        return true;
    }
    int la, lb;
    const ha = line(a, false, la), hb = line(b, true, lb);
    sp = 1;
    def = ha || hb;
    if (ha && hb)
    {
        if (lb < la)
        {
            const t = la;
            la = lb;
            lb = t;
        }
        s = la;
        sp = lb == la ? 1 : lb - la;
    }
    else if (ha)
    {
        s = la;
        if (b.span) // span n / span name from the start line, forwards
            sp = b.name is null ? (b.n > 0 ? b.n : 1) : L.nth(b.name, b.n > 0 ? b.n : 1, la, 1, false) - la;
    }
    else if (hb)
    {
        if (a.span) // backwards from the end line
            sp = a.name is null ? (a.n > 0 ? a.n : 1) : lb - L.nth(a.name, a.n > 0 ? a.n : 1, lb, -1, false);
        s = lb - sp;
    }
    else
    {
        s = 0;
        // an automatic position: a span (a named one counts as one); two spans: the end one is ignored
        const g = a.span ? a : b.span ? b : a;
        sp = g.span && g.name is null && g.n > 0 ? g.n : 1;
    }
}

/// Round 2: an item's placement as a record: its `GridItem`, or its `cell()` data as one.
private GridItem itemOf(Elem e, in Decoded d, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (const r = ctx.itemOf!GridItem(e))
        return *r;
    GridItem g;
    g.colStart = GridLine(d.col);
    g.colEnd = GridLine(d.colEnd);
    g.rowStart = GridLine(d.row);
    g.rowEnd = GridLine(d.rowEnd);
    void spanOn(ref GridLine s, ref GridLine en, int n)
    {
        if (n <= 0)
            return;
        if (s.n != 0 && en.n != 0)
            return; // two lines win over a span
        if (s.n != 0 || en.n == 0)
            en = GridLine(n, null, true);
        else
            s = GridLine(n, null, true);
    }
    spanOn(g.colStart, g.colEnd, d.colSpan);
    spanOn(g.rowStart, g.rowEnd, d.rowSpan);
    g.justify = d.justify;
    g.align_ = d.align_;
    return g;
}

/**
Round 2 (css-grid-2 §10.1): an absolutely positioned child's containing block
is the grid area its placement names; an `auto` line, or one outside the
implicit grid, is the padding edge. A start line is the start of the track
after it, an end line the end of the track before it (a gutter is outside).
*/
private void placeAbsolute(in Grid p, ref GridOut o, Size inner, scope Child[] kids, scope ref LayoutCtx ctx,
    bool rtl, scope const(int)[] inhC = null, scope const(int)[] inhR = null, bool subCols = false, bool subRows = false) @safe pure nothrow @nogc
{
    const self = ctx.selfCss();
    const ins = ctx.insetOf(ctx.selfElem);
    // the padding box, in content-box coordinates
    const padL = ins.l - self.border.l, padT = ins.t - self.border.t;
    const padR = ins.r - self.border.r, padB = ins.b - self.border.b;
    const cols = cast(int) o.colSize.length, rows = cast(int) o.rowSize.length;
    const Lines LC = linesOf(p, true, o.repAtC, o.repNC, o.nC, inhC);
    const Lines LR = linesOf(p, false, o.repAtR, o.repNR, o.nR, inhR);
    // the containing block of abspos `e` (a child, or a descendant hoisted through static boxes)
    Rect areaFor(Elem e, out GridItem gi)
    {
        const d = decode(ctx.dataOf(e));
        gi = itemOf(e, d, ctx);
        // one axis: the containing block's start and end, content-box relative
        void axis(in GridLine a, in GridLine b, in Lines L, int off, int n, scope const(int)[] pos,
            scope const(int)[] size, scope const(GTrack)[] tr, int padS, int innerLen, int padE, bool sub, out int cs, out int ce)
        {
            int ls, le;
            bool hs, he;
            int at;
            if (lineOf(a, false, L, at)) { hs = true; ls = at; }
            if (lineOf(b, true, L, at)) { he = true; le = at; }
            if (hs && !he && b.span)
            {
                he = true;
                le = b.name is null ? ls + (b.n > 0 ? b.n : 1) : L.nth(b.name, b.n > 0 ? b.n : 1, ls, 1, false);
            }
            if (he && !hs && a.span)
            {
                hs = true;
                ls = a.name is null ? le - (a.n > 0 ? a.n : 1) : L.nth(a.name, a.n > 0 ? a.n : 1, le, -1, false);
            }
            if (hs && he && le < ls)
            {
                const t = ls;
                ls = le;
                le = t;
            }
            ls += off;
            le += off;
            // outside the implicit grid: auto
            if (hs && (ls < 0 || ls > n))
                hs = false;
            if (he && (le < 0 || le > n))
                he = false;
            // a collapsed (auto-fit) track's lines: a start line is the next live track's start, an end line
            // the previous live track's end (its gutters collapse with it)
            int startOf(int l)
            {
                foreach (k; l .. n)
                    if (!tr[k].collapsed)
                        return pos[k];
                foreach_reverse (k; 0 .. n)
                    if (!tr[k].collapsed)
                        return pos[k] + size[k];
                return 0;
            }
            int endOf(int l)
            {
                foreach_reverse (k; 0 .. l)
                    if (!tr[k].collapsed)
                        return pos[k] + size[k];
                foreach (k; 0 .. n)
                    if (!tr[k].collapsed)
                        return pos[k];
                return 0;
            }
            cs = !hs ? -padS : startOf(ls);
            ce = !he ? innerLen + padE : endOf(le);
            // Round 2: a subgrid's last line is its content edge, even where its last track starts past it
            // (`hostLines` holds such a track at its start: `abs-pos-002#2`)
            if (sub && he && le == n)
                ce = min(ce, innerLen);
            if (ce < cs)
                ce = cs;
        }
        int x0, x1, y0, y1;
        axis(gi.colStart, gi.colEnd, LC, o.offC, cols, o.colPos, o.colSize, o.colT, rtl ? padR : padL, inner.w,
            rtl ? padL : padR, subCols, x0, x1);
        axis(gi.rowStart, gi.rowEnd, LR, o.offR, rows, o.rowPos, o.rowSize, o.rowT, padT, inner.h, padB, subRows, y0, y1);
        if (rtl) // the columns mirror (line 1 on the right)
        {
            const a = inner.w - x1, b = inner.w - x0;
            x0 = a;
            x1 = b;
        }
        return Rect(x0, y0, x1 - x0, y1 - y0);
    }
    // Round 2: a static grid is no containing block: the core places its abspos children
    if (ctx.staticOf(ctx.selfElem))
        return;
    // Round 2: abspos descendants of static items take our grid areas too (css-grid-2 §10.1)
    void hoistFrom(Elem s)
    {
        foreach (j; 0 .. ctx.countOf(s))
        {
            const k = ctx.kidOf(s, j);
            GridItem gi;
            if (ctx.absoluteOf(k))
                ctx.hoist(k, areaFor(k, gi));
            else if (ctx.staticOf(k))
                hoistFrom(k);
        }
    }
    foreach (i; 0 .. kids.length)
    {
        const e = ctx.kid(i);
        if (!ctx.absoluteOf(e))
        {
            if (ctx.staticOf(e))
                hoistFrom(e);
            continue;
        }
        GridItem gi;
        const cb = areaFor(e, gi);
        const r = ctx.absoluteIn(i, cb, cast(ubyte) selfAxis(gi.justify, e, true, ctx),
            cast(ubyte) selfAxis(gi.align_, e, false, ctx), gi.justifySafe, gi.alignSafe, rtl);
        kids[i].x = r.x;
        kids[i].y = r.y;
        kids[i].w = r.w;
        kids[i].h = r.h;
        kids[i].definiteH = ctx.absDefiniteHOf(e); // Round 2: a percentage height inside resolves against it
    }
}

/// Round 2: a placement property's line alone (a line, not `auto` or a span), 0-based.
private bool lineOf(in GridLine g, bool isEnd, in Lines L, out int at) @safe pure nothrow @nogc
{
    if (g.span || g.isAuto)
        return false;
    if (g.name is null)
    {
        at = g.n > 0 ? g.n - 1 : L.count + 1 + g.n;
        return true;
    }
    if (g.n == 0)
    {
        const sfx = isEnd ? "-end" : "-start";
        at = L.any(g.name, sfx) ? L.nth(g.name, 1, 0, 1, true, sfx) : L.nth(g.name, 1, 0, 1, true);
        return true;
    }
    at = g.n > 0 ? L.nth(g.name, g.n, 0, 1, true) : L.nth(g.name, -g.n, L.count, -1, true);
    return true;
}

/// Round 2: `self-start`/`self-end` as `start`/`end` of the grid's axis (`cols`: its columns): the item's own
/// start in that physical axis (its inline or its block direction, whichever runs along it) against ours.
private GA selfAxis(GA a, Elem e, bool cols, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (a != GA.selfStart && a != GA.selfEnd)
        return a;
    const us = ctx.selfEnv(), it = ctx.envOf(e);
    const ours = cols ? inlineDir(us) : blockDir(us);
    const theirs = (inlineDir(it) >> 1) == (ours >> 1) ? inlineDir(it) : blockDir(it);
    const same = (theirs & 1) == (ours & 1);
    return (a == GA.selfStart) == same ? GA.start : GA.end;
}

/**
Round 2: subgrid line names (css-grid-2 §9). The host hands a subgrid, per
subgridded axis, the names of each line it spans: every name of the host's
own (template, auto-repeat, the areas' `-start`/`-end`, what its own host
handed it) carried as a hash, after the positions: `[len, (count, hash…)
per line]` per axis.
*/
private const(int)[] withNames(scope const(int)[] d, const(int)[] bc, const(int)[] br, scope ref LayoutCtx ctx)
    @safe pure nothrow @nogc
{
    auto out_ = ctx.alloc!int(d.length + 2 + bc.length + br.length);
    out_[0 .. d.length] = d[];
    out_[d.length] = cast(int) bc.length;
    out_[d.length + 1 .. d.length + 1 + bc.length] = bc[];
    out_[d.length + 1 + bc.length] = cast(int) br.length;
    out_[d.length + 2 + bc.length .. $] = br[];
    return out_;
}

/// The names of the `n + 1` lines from explicit line `s0` (0-based, may be < 0) of `inst`'s axis, as `[count, hash…]` each.
private const(int)[] nameBlock(in Inst inst, bool cols, int s0, int n, int repAt, int repN, int count,
    scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    ref const p = inst.p;
    const Lines L = linesOf(p, cols, repAt, repN, count, cols ? inst.inhC : inst.inhR);
    const off = 0;
    const names = cols ? p.colNames : p.rowNames;
    const rep = cols ? p.colRepeat : p.rowRepeat;
    const inh = cols ? inst.inhC : inst.inhR;
    // a generous bound: every candidate on every line
    size_t cand = 2 * Areas(p.areas).cells + rep.after.length;
    foreach (l; names)
        cand += l.length;
    foreach (l; rep.names)
        cand += l.length;
    foreach (l; cols ? p.colNamesPost : p.rowNamesPost)
        cand += l.length;
    cand += inh.length;
    auto out_ = ctx.alloc!int((n + 1) * (1 + cand));
    size_t m;
    foreach (j; 0 .. n + 1)
    {
        const line = s0 - off + j;
        const at = m++;
        int cnt;
        void add(int h)
        {
            out_[m++] = h;
            cnt++;
        }
        void tryName(scope const(char)[] s, scope const(char)[] sfx)
        {
            if (L.has(line, s, sfx))
                add(nameHash2(s, sfx));
        }
        foreach (l; names)
            foreach (s; l)
                tryName(s, null);
        foreach (l; rep.names)
            foreach (s; l)
                tryName(s, null);
        foreach (s; rep.after)
            tryName(s, null);
        foreach (l; cols ? p.colNamesPost : p.rowNamesPost)
            foreach (s; l)
                tryName(s, null);
        Areas(p.areas).eachName((scope const(char)[] a) { tryName(a, "-start"); tryName(a, "-end"); });
        // what our own host handed us on this line
        if (inh.length)
        {
            size_t q;
            foreach (k; 0 .. line + 1)
            {
                if (q >= inh.length || line < 0)
                    break;
                const c = inh[q];
                if (k == line)
                    foreach (h; inh[q + 1 .. q + 1 + c])
                        add(h);
                q += 1 + c;
            }
        }
        out_[at] = cnt;
    }
    return out_[0 .. m];
}

/**
Round 2: a subgrid's own line names over its `n` tracks: the list before a
`repeat(auto-fill, [names]…)`, the repeat as many whole times as fit in the
`n + 1` lines with the list after it, then that list (css-grid-2 §7.2.3).
*/
private Lines subgridLines(return scope ref const Grid p, bool cols, int n, return scope const(int)[] inh) @safe pure nothrow @nogc
{
    const pre = cols ? p.colNames : p.rowNames;
    const rep = cols ? p.colRepeat : p.rowRepeat;
    const post = cols ? p.colNamesPost : p.rowNamesPost;
    Lines L = Lines(pre, AutoRepeat.init, -1, 0, n, p.areas, cols, true, inh);
    if (rep.mode == RepeatMode.none || rep.tracks.length || rep.names.length == 0)
        return L;
    const fixed = cast(int) (pre.length + post.length), u = cast(int) rep.names.length;
    const k = n + 1 - fixed > 0 ? (n + 1 - fixed) / u : 0;
    L.rep = rep;
    L.repAt = cast(int) pre.length;
    L.repN = k * u;
    L.post = post;
    L.subRep = true;
    return L;
}

/// Round 2: the line names of `p`'s axis: a subgrid's names-only auto-fill repeat is fitted to its span.
private Lines linesOf(return scope ref const Grid p, bool cols, int repAt, int repN, int count,
    return scope const(int)[] inh) @safe pure nothrow @nogc
{
    const rep = cols ? p.colRepeat : p.rowRepeat;
    Lines L = rep.mode != RepeatMode.none && !rep.tracks.length && rep.names.length ? subgridLines(p, cols, count, inh)
        : cols ? Lines(p.colNames, p.colRepeat, repAt, repN, count, p.areas, true, templateValid(p, true), inh)
        : Lines(p.rowNames, p.rowRepeat, repAt, repN, count, p.areas, false, templateValid(p, false), inh);
    L.clampAreas = cols ? p.subCols : p.subRows;
    return L;
}

// ── Round 2: subgrids in another writing mode or direction (css-grid-2 §9) ──

/**
How a subgrid's own (logical) axes map to the frame of the grid `ctx` lays
out: `swap` when it is orthogonal (its rows run along our columns), and, per
our axis, whether its lines there run against ours.
*/
private struct SubMap
{
    bool swap, revC, revR;
}

/// A box's inline and block directions as `axis * 2 + negative` (axis 0: x, 1: y).
private int inlineDir(in Env v) @safe pure nothrow @nogc => (v.vertical ? 2 : 0) | (v.rtl ? 1 : 0);
private int blockDir(in Env v) @safe pure nothrow @nogc => v.vertical ? (v.vrl ? 1 : 0) : 2;

private SubMap subMap(Elem e, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const us = ctx.selfEnv(), it = ctx.envOf(e);
    const oc = inlineDir(us), or = blockDir(us);
    const swap = (inlineDir(it) >> 1) != (oc >> 1);
    const alongC = swap ? blockDir(it) : inlineDir(it), alongR = swap ? inlineDir(it) : blockDir(it);
    return SubMap(swap, (alongC & 1) != (oc & 1), (alongR & 1) != (or & 1));
}

/// Whether subgrid `sub` (mapped by `m`) subgrids our columns / our rows.
private bool subC(in Grid sub, in SubMap m) @safe pure nothrow @nogc => m.swap ? sub.subRows : sub.subCols;
private bool subR(in Grid sub, in SubMap m) @safe pure nothrow @nogc => m.swap ? sub.subCols : sub.subRows;
/// Its own gap along our columns / rows.
private ref const(Len) gapC(return ref const Grid sub, in SubMap m) @safe pure nothrow @nogc => m.swap ? sub.rowGap : sub.colGap;
private ref const(Len) gapR(return ref const Grid sub, in SubMap m) @safe pure nothrow @nogc => m.swap ? sub.colGap : sub.rowGap;

/// Name blocks (`[count, hash…]` per line) in reverse line order.
private const(int)[] reversedNames(return scope const(int)[] b, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (b.length == 0)
        return b;
    size_t lines;
    for (size_t q; q < b.length; q += 1 + b[q])
        lines++;
    auto starts = ctx.alloc!size_t(lines);
    size_t k;
    for (size_t q; q < b.length; q += 1 + b[q])
        starts[k++] = q;
    auto out_ = ctx.alloc!int(b.length);
    size_t m;
    foreach_reverse (q; starts)
    {
        out_[m .. m + 1 + b[q]] = b[q .. q + 1 + b[q]];
        m += 1 + b[q];
    }
    return out_;
}

/// The names we hand a subgrid (ours per our axis), in its own axes.
private void namesFor(in SubMap m, const(int)[] nc, const(int)[] nr, out const(int)[] ic, out const(int)[] ir,
    scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const c = m.revC ? reversedNames(nc, ctx) : nc, r = m.revR ? reversedNames(nr, ctx) : nr;
    ic = m.swap ? r : c;
    ir = m.swap ? c : r;
}

/**
Round 2: subgrid `sub`'s (participant `it`'s) children placed in its own axes
— fixed to our span in the axes it subgrids (`fixC`/`fixR`: ours), with the
names of the lines each nested participant spans — then mapped into our
frame. `nc`/`nr`: its track counts along our columns / rows.
*/
private Placed[] placeSub(ref const Grid sub, ref const Placed it, bool fixC, bool fixR, out int nc, out int nr,
    scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const m = subMap(it.e, ctx);
    const(int)[] ic, ir;
    namesFor(m, fixC ? it.namesC : null, fixR ? it.namesR : null, ic, ir, ctx);
    const si = Inst(arenaPtr(sub), it.e, null, ic, ir);
    const fc = m.swap ? fixR : fixC, fr = m.swap ? fixC : fixR; // in its axes
    const ar = Areas(sub.areas);
    int raC = -1, rnC, raR = -1, rnR;
    const cC = fc ? (m.swap ? it.rs : it.cs) : explicitCount(sub, true, -1, 0, ar.colCount, raC, rnC, it.e, ctx);
    const cR = fr ? (m.swap ? it.cs : it.rs) : explicitCount(sub, false, -1, 0, cast(int) ar.rows.length, raR, rnR, it.e, ctx);
    if (fc)
        raC = -1;
    if (fr)
        raR = -1;
    int oc, or, offC, offR;
    auto items = place(si, cC, cR, oc, or, offC, offR, fc, fr, ctx, raC, rnC, raR, rnR);
    foreach (ref q; items)
        if (q.part)
        {
            q.namesC = nameBlock(si, true, q.c0 - offC, q.cs, raC, rnC, cC, ctx);
            q.namesR = nameBlock(si, false, q.r0 - offR, q.rs, raR, rnR, cR, ctx);
        }
    nc = m.swap ? or : oc;
    nr = m.swap ? oc : or;
    mapItems(items, m, nc, nr, ctx);
    return items;
}

/// Round 2: placements in a subgrid's own axes mapped into ours (`nc`/`nr`: its track counts along ours).
private void mapItems(scope Placed[] items, in SubMap m, int nc, int nr, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if (!m.swap && !m.revC && !m.revR)
        return;
    foreach (ref q; items)
    {
        if (m.swap)
        {
            const c0 = q.c0, cs = q.cs, ja = q.justify, js = q.jSafe, n = q.namesC;
            q.c0 = q.r0;
            q.cs = q.rs;
            q.r0 = c0;
            q.rs = cs;
            q.justify = q.align_;
            q.align_ = ja;
            q.jSafe = q.aSafe;
            q.aSafe = js;
            q.namesC = q.namesR;
            q.namesR = n;
        }
        if (m.revC)
        {
            q.c0 = nc - q.c0 - q.cs;
            q.namesC = reversedNames(q.namesC, ctx);
        }
        if (m.revR)
        {
            q.r0 = nr - q.r0 - q.rs;
            q.namesR = reversedNames(q.namesR, ctx);
        }
    }
}

/**
Round 2: hands participant `it` our lines in the axes it subgrids (`n*`: their
counts, 0 for an axis it does not; `*Gap`: ours there), in its own axes: an
orthogonal subgrid's columns are our rows, and lines that run against ours are
listed from our far end.
*/
private void publishMapped(ref const Placed it, int ncols, int colGap, scope const(int)[] colSize, scope const(int)[] colPos,
    int nrows, int rowGap, scope const(int)[] rowSize, scope const(int)[] rowPos, scope ref LayoutCtx ctx)
    @safe pure nothrow @nogc
{
    const m = subMap(it.e, ctx);
    const nc = m.swap ? nrows : ncols, nr = m.swap ? ncols : nrows;
    auto d = ctx.alloc!int(4 + 2 * nc + 2 * nr);
    // Round 2: relative to its border box: inside its margins at the start and end of each of our axes
    const rtl = ctx.selfEnv().rtl;
    void axis(size_t at, int n, int gap, scope const(int)[] size, scope const(int)[] pos, int first, bool rev, bool rows)
    {
        d[at] = n;
        d[at + 1] = gap;
        if (n == 0)
            return;
        const p0 = pos[first] + startMar(it.m, rows, rtl);
        const total = pos[first + n - 1] + size[first + n - 1] - endMar(it.m, rows, rtl) - p0;
        foreach (k; 0 .. n)
        {
            const j = rev ? n - 1 - k : k;
            const s = pos[first + j] - p0, z = size[first + j];
            d[at + 2 + 2 * k] = rev ? total - s - z : s;
            // the track that ends its axis stops at its border box (the first starts before it, clipped there)
            d[at + 3 + 2 * k] = k + 1 < n || z < 0 ? z : max(0, z - (rev ? startMar(it.m, rows, rtl) : endMar(it.m, rows, rtl)));
        }
    }
    if (m.swap)
    {
        axis(0, nrows, rowGap, rowSize, rowPos, it.r0, m.revR, true);
        axis(2 + 2 * nc, ncols, colGap, colSize, colPos, it.c0, m.revC, false);
    }
    else
    {
        axis(0, ncols, colGap, colSize, colPos, it.c0, m.revC, false);
        axis(2 + 2 * nc, nrows, rowGap, rowSize, rowPos, it.r0, m.revR, true);
    }
    const(int)[] ic, ir;
    namesFor(m, ncols ? it.namesC : null, nrows ? it.namesR : null, ic, ir, ctx);
    ctx.publish(it.e, withNames(d, ic, ir, ctx));
}

/**
Round 2: a subgrid none of whose items (if it has any) sits at one of its edges: that edge's
layer (its margin, border and padding, and the layers outside it, `pad`) still sizes the edge track
alone, as an empty item there would (the three engines: `grid-gap-003`, `orthogonal-writing-mode-002#3`,
`subgrid-no-items-on-edges-001`). The spec's example instead spans a hypothetical item from the nearest
occupied track; no engine does, and the owner decided (2026-11-30) to follow the browsers:
`codex_subgrid_empty_edge_padding`, the override rejected).
*/
private void edgeLayers(scope const(Placed)[] subItems, ref const Placed it, int s, int span, long padS, long padE,
    bool rows, scope void delegate(AxisItem) @safe pure nothrow @nogc add) @safe pure nothrow @nogc
{
    bool atS, atE;
    foreach (ref c; subItems)
    {
        const c0 = rows ? c.r0 : c.c0, cs = rows ? c.rs : c.cs;
        atS = atS || c0 == 0;
        atE = atE || c0 + cs == span;
    }
    void one(int at, long ps, long pe)
    {
        AxisItem a;
        a.e = it.e;
        a.s = at;
        a.span = 1;
        a.padS = ps;
        a.padE = pe;
        a.fixedV = 0;
        add(a);
    }
    if (!atS && !atE && span == 1) // (an empty subgrid in one track: both layers on one empty item)
    {
        if (padS + padE > 0)
            one(s, padS, padE);
        return;
    }
    if (!atS && padS > 0)
        one(s, padS, 0);
    if (!atE && padE > 0)
        one(s + span - 1, 0, padE);
}

/**
Round 2: the row sizes of subgrid `sub` (participant `it`, its rows its own)
while our columns are sized, when its height is definite — fixed, or
stretched in rows of ours that are known (`rowSz`, `rowGap`), or its rows
all have fixed maxes — else null.
*/
private const(int)[] ownRowSizes(ref const Grid sub, ref const Placed it, scope const(int)[] rowSz, int rowGap,
    int placedRows, out int gapOut, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    int h = fixedIn(it.e, true, ctx);
    if (h < 0 && rowSz.length >= it.r0 + it.rs && ctx.heightOf(it.e).mode == SizeMode.fit
        && (it.align_ == GA.stretch || it.align_ == GA.normal) && !autoS(it.m, true) && !autoE(it.m, true))
    {
        h = rowGap * (it.rs - 1) - marS(it.m, true) - marE(it.m, true);
        foreach (k; it.r0 .. it.r0 + it.rs)
            h += rowSz[k];
    }
    if (h < 0) // an indefinite height: only rows with fixed maxes are known
    {
        bool fixedMax(in Track t) => t.max.kind == TF.fixed;
        if (sub.rows.length == 0 || sub.rowRepeat.mode != RepeatMode.none)
            return null;
        foreach (ref t; sub.rows)
            if (!fixedMax(t))
                return null;
        // (its implicit rows, when its items make any)
        if (placedRows > sub.rows.length && (!fixedMax(sub.autoRows) || sub.autoRowList.length))
            return null;
    }
    const ins = ctx.insetOf(it.e);
    auto fake = ctx.alloc!int(4 + 2 * it.cs); // our columns: their count, sizes unknown
    fake[0] = it.cs;
    fake[1] = 0;
    foreach (k; 0 .. it.cs)
    {
        fake[2 + 2 * k] = 0;
        fake[3 + 2 * k] = -1;
    }
    fake[2 + 2 * it.cs] = 0;
    fake[3 + 2 * it.cs] = 0;
    const si = Inst(arenaPtr(sub), it.e, withNames(fake, it.namesC, null, ctx), it.namesC, null);
    GridOut so;
    solve(so, si, -1, Cons.maxContent, h < 0 ? -1 : max(0, h - ins.t - ins.b), true, ctx);
    gapOut = so.rowGap;
    return so.rowSize;
}

/// Round 2: the margin at the start / end of an axis as it runs (columns in rtl: right to left; auto: 0).
private int startMar(in Margin m, bool rows, bool rtl) @safe pure nothrow @nogc
    => !rows && rtl ? marE(m, false) : marS(m, rows);
private int endMar(in Margin m, bool rows, bool rtl) @safe pure nothrow @nogc
    => !rows && rtl ? marS(m, false) : marE(m, rows);

/// Round 2: whether an item spanning tracks `t[s .. s + span]` cannot take part in baseline alignment
/// (css-grid-2 §11.6, css-align-3 §9.3): its baseline is synthesised from its edges (no content of
/// its own in a parallel writing mode), its size in the axis follows its area (a percentage size or
/// limit), and a spanned track is intrinsically sized (its own contribution would size it) or is a
/// flexible row (sized by its items under an indefinite height). A fixed track, or a flexible column,
/// breaks the cycle (the three engines agree). It aligns by its fallback and joins no group.
private bool cyclicArea(Elem e, bool rows, scope const(GTrack)[] t, int s, int span, scope ref LayoutCtx ctx)
    @safe pure nothrow @nogc
{
    if (!cyclicIn(e, rows, ctx) || ctx.ownBaselineOf(e))
        return false;
    static bool intr(TF k) @safe pure nothrow @nogc => k == TF.auto_ || k == TF.minContent || k == TF.maxContent || k == TF.fitContent;
    foreach (ref tr; t[s .. s + span])
        if (intr(tr.minK) || intr(tr.maxK) || (rows && tr.maxK == TF.flex))
            return true;
    return false;
}

/// Round 2: whether `e`'s size in an axis (`rows`: its height) follows its grid area's (a percentage size or limit).
private bool cyclicIn(Elem e, bool rows, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    if ((rows ? ctx.heightOf(e) : ctx.widthOf(e)).mode == SizeMode.percent)
        return true;
    if (!ctx.hasCss(e))
        return false;
    const css = ctx.cssOf(e);
    return (rows ? css.minH : css.minW).mode == SizeMode.percent || (rows ? css.maxH : css.maxW).mode == SizeMode.percent;
}

/// Round 2: whether any of the `n` children is an orthogonal flow.
private bool anyOrthogonal(size_t n, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (k; 0 .. n)
        if (ctx.orthogonalOf(ctx.kid(k)))
            return true;
    return false;
}
