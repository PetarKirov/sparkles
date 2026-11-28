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
whole tracks with the backend's rule. Deviations are listed in README.md.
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
    TrackFn fnPct(int p) => TrackFn(TF.percent, Len.init, p);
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
}

/// `grid-auto-flow`.
enum Flow : ubyte { row, column, rowDense, columnDense }

/// `justify-items`/`align-items`/`-self` (normal: inherit, then stretch).
enum GA : ubyte { normal, start, end, center, stretch, baseline }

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

/// A CSS grid's params (POD: slices into caller-owned, frame-stable arrays).
struct Grid
{
    const(Track)[] cols, rows;            // grid-template-columns / -rows
    AutoRepeat colRepeat, rowRepeat;      // the one auto-repeat per axis
    Track autoCols, autoRows;             // grid-auto-columns / -rows (auto)
    const(string)[] areas;                // grid-template-areas: "a a b", "c c b"
    Len colGap, rowGap;                   // gaps (px, fluid or tokens)
    Flow flow;
    GA justifyItems, alignItems;
    Content justifyContent, alignContent;
    bool subCols, subRows;                // grid-template-columns/-rows: subgrid

    /// Q2:participation: a subgrid joins its nearest `Grid` ancestor.
    alias Host = Grid;
    static bool participates(in Grid p) @safe pure nothrow @nogc => p.subCols || p.subRows;
    /// Children's fit sizes are not read: the grid asks min/max-content itself.
    enum rawKids = true;

    static Measured measure(in Grid p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        GridOut o;
        const w = c.boundedW ? c.maxW : -1;
        solve(o, Inst(p, ctx.selfElem, ctx.fromHost), w, w < 0 ? Cons.maxContent : Cons.definite, -1, true, ctx);
        return Measured(c.boundedW ? c.maxW : o.width, o.height, o.baseline);
    }

    static int intrinsic(in Grid p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        GridOut o;
        solve(o, Inst(p, ctx.selfElem, ctx.fromHost), -1,
            which == Intrinsic.minContent ? Cons.minContent : Cons.maxContent, -1, false, ctx);
        return o.width;
    }

    static void arrange(in Grid p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        GridOut o;
        const inst = Inst(p, ctx.selfElem, ctx.fromHost);
        solve(o, inst, inner.w, Cons.definite, ctx.heightDefinite ? inner.h : -1, true, ctx);
        // direct children: place in their areas, align
        size_t k;
        foreach (ref it; o.items)
        {
            while (k < kids.length && ctx.floatingOf(ctx.kid(k)))
                k++;
            if (k >= kids.length)
                break;
            const i = k++;
            const ax = o.colPos[it.c0], aw = o.colPos[it.c0 + it.cs - 1] + o.colSize[it.c0 + it.cs - 1] - ax;
            const ay = o.rowPos[it.r0], ah = o.rowPos[it.r0 + it.rs - 1] + o.rowSize[it.r0 + it.rs - 1] - ay;
            const e = it.e;
            if (it.part) // a subgrid fills its area and is handed its tracks
            {
                kids[i].x = ax;
                kids[i].y = ay;
                kids[i].w = aw;
                kids[i].h = ah;
                publishTo(o, it, ctx);
                continue;
            }
            const ja = it.justify, al = it.align_;
            const fw = ctx.fixedWOf(e);
            int w = fw >= 0 ? fw : ja == GA.stretch ? aw : min(ctx.maxContentOf(e), aw);
            const fh = ctx.fixedHOf(e);
            int h = fh >= 0 ? fh : al == GA.stretch ? ah : ctx.heightForOf(e, w);
            kids[i].w = w;
            kids[i].h = h;
            kids[i].x = ax + (ja == GA.end ? aw - w : ja == GA.center ? (aw - w) / 2 : 0);
            kids[i].y = ay + (al == GA.end ? ah - h : al == GA.center ? (ah - h) / 2
                : al == GA.baseline ? cast(int) (it.shim / lu) : 0);
        }
    }
}

// ── the solver ──────────────────────────────────────────────────────────────

private enum long inf = long.max / 8;

private enum Cons : ubyte { definite, minContent, maxContent }

/// One grid being solved: its params, its element, what its host gave it.
private struct Inst
{
    Grid p;
    Elem self;
    const(int)[] host; // [nc, (start, size)×nc, nr, (start, size)×nr], border-box relative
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
}

/// An item as one axis' sizing sees it.
private struct AxisItem
{
    Elem e;
    int s, span;
    long padS, padE;      // a subgrid's inset at its edges (§9), ×64
    int otherW = -1;      // rows: the width its height is measured at
    int fixedV = -1;      // an explicit size in this axis
    long shim;
    long minC = -1, maxC = -1; // contributions without pads, ×64 (cached for this solve)
    bool crossesFlex, spansAutoMin;
    long fixedMaxSum = inf; // §6.6 / limited contributions: Σ fixed maxes when it spans only such
}

private struct GridOut
{
    GTrack[] colT, rowT;
    int[] colSize, colPos, rowSize, rowPos;
    Placed[] items;
    int width, height, baseline = -1;
    int colGap, rowGap;
}

private int min(int a, int b) @safe pure nothrow @nogc => a < b ? a : b;
private long minL(long a, long b) @safe pure nothrow @nogc => a < b ? a : b;
private long maxL(long a, long b) @safe pure nothrow @nogc => a > b ? a : b;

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
    => f.kind == TF.percent && avail < 0 ? TrackFn(TF.auto_) : f; // % of an indefinite size behaves as auto

private void initTrack(ref GTrack t, in Track tr, int avail, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const mn = resolvedFn(tr.min, avail), mx = resolvedFn(tr.max, avail);
    t.minK = mn.kind == TF.flex ? TF.auto_ : mn.kind; // a flexible min is invalid: auto
    t.maxK = mx.kind;
    long val(in TrackFn f)
    {
        if (f.kind == TF.fixed || f.kind == TF.fitContent)
            return ctx.resolve64(f.len);
        if (f.kind == TF.percent)
            return cast(long) avail * lu * f.value / 100;
        return 0;
    }
    t.minV = val(mn);
    t.maxV = val(mx);
    t.flex = mx.kind == TF.flex ? mx.value : 0;
}

/// Expands one axis' template (auto-repeat count from `avail`, or `forced`
/// tracks handed down by a host) and appends implicit tracks up to `total`.
private int explicitCount(in Grid p, bool colsAxis, int avail, long gap64, int areaCount,
    out int repAt, out int repN, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const tmpl = colsAxis ? p.cols : p.rows;
    const rep = colsAxis ? p.colRepeat : p.rowRepeat;
    repAt = -1;
    repN = 0;
    int n = cast(int) tmpl.length;
    if (rep.mode != RepeatMode.none && rep.tracks.length)
    {
        int count = 1;
        if (avail >= 0)
        {
            // §7.2.3.2: each track at its max if definite, else its min; others likewise
            long one;
            bool definite = true;
            long sizeOf(in Track t)
            {
                GTrack g;
                initTrack(g, t, avail, ctx);
                const maxDef = g.maxK == TF.fixed || g.maxK == TF.percent;
                const minDef = g.minK == TF.fixed || g.minK == TF.percent;
                if (maxDef)
                    return minDef && g.minV > g.maxV ? g.minV : g.maxV;
                if (minDef)
                    return g.minV;
                definite = false;
                return 0;
            }
            foreach (ref t; rep.tracks)
                one += sizeOf(t);
            long others;
            foreach (ref t; tmpl)
                others += sizeOf(t);
            if (definite && one > 0)
            {
                const nr = cast(long) rep.tracks.length;
                count = 0;
                for (;;)
                {
                    const c = count + 1;
                    const tracks = tmpl.length + c * nr;
                    const total = others + c * one + (tracks - 1) * gap64;
                    if (total > cast(long) avail * lu)
                        break;
                    count = c;
                    if (count > 1000)
                        break;
                }
                if (count < 1)
                    count = 1;
            }
        }
        repAt = rep.at;
        repN = count * cast(int) rep.tracks.length;
        n += repN;
    }
    return n > areaCount ? n : areaCount;
}

private Track templateTrack(in Grid p, bool colsAxis, int k, int repAt, int repN) @safe pure nothrow @nogc
{
    const tmpl = colsAxis ? p.cols : p.rows;
    const rep = colsAxis ? p.colRepeat : p.rowRepeat;
    if (repAt >= 0 && k >= repAt && k < repAt + repN)
        return rep.tracks[(k - repAt) % rep.tracks.length];
    const j = repAt >= 0 && k >= repAt + repN ? k - repN : k;
    if (j < tmpl.length)
        return tmpl[j];
    return colsAxis ? p.autoCols : p.autoRows;
}

/// `[n, (start, size)×n]` from a host's data for one axis, or null.
private const(int)[] hostAxis(scope return const(int)[] host, bool colsAxis) @safe pure nothrow @nogc
{
    if (host.length == 0)
        return null;
    const nc = host[0];
    if (colsAxis)
        return nc ? host[0 .. 1 + 2 * nc] : null;
    const at = 1 + 2 * nc;
    const nr = host[at];
    return nr ? host[at .. at + 1 + 2 * nr] : null;
}

/**
§8.5 placement: definite items first (locked to a major line), then the rest
with the auto-placement cursor, sparse or dense. `nMinor` is fixed (explicit,
definite positions, the largest span); the major axis grows.
*/
private Placed[] place(in Inst inst, int nCols, int nRows, out int outCols, out int outRows,
    bool fixedCols, bool fixedRows, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const p = inst.p;
    const n = ctx.countOf(inst.self);
    size_t items;
    foreach (i; 0 .. n)
        if (!ctx.floatingOf(ctx.kidOf(inst.self, i)))
            items++;
    auto pl = ctx.alloc!Placed(items);
    const colMajor = p.flow == Flow.column || p.flow == Flow.columnDense;
    const dense = p.flow == Flow.rowDense || p.flow == Flow.columnDense;
    const ar = Areas(p.areas);
    // resolve definite lines: s, span per axis; -1 = auto
    auto ms = ctx.alloc!int(items), mspan = ctx.alloc!int(items), ns = ctx.alloc!int(items), nspan = ctx.alloc!int(items);
    void lines(short a, short b, int span, int count, out int s, out int sp)
    {
        const nl = count + 1;
        int ls = a > 0 ? a - 1 : a < 0 ? nl + a : -1;
        int le = b > 0 ? b - 1 : b < 0 ? nl + b : -1;
        sp = span > 0 ? span : 1;
        if (ls >= 0 && le >= 0)
        {
            if (le < ls)
            {
                const t = ls;
                ls = le;
                le = t;
            }
            sp = le == ls ? 1 : le - ls;
            s = ls;
        }
        else if (ls >= 0)
            s = ls;
        else if (le >= 0)
            s = le - sp < 0 ? 0 : le - sp;
        else
            s = -1;
        if (s < -1)
            s = 0;
    }
    size_t j;
    int minorCount = colMajor ? nRows : nCols;
    foreach (i; 0 .. n)
    {
        const e = ctx.kidOf(inst.self, i);
        if (ctx.floatingOf(e))
            continue;
        const d = decode(ctx.dataOf(e));
        int cs, csp, rs, rsp;
        if (d.isArea)
        {
            int r0, r1, c0, c1;
            if (ar.find(d.area, r0, r1, c0, c1))
            {
                cs = c0;
                csp = c1 - c0;
                rs = r0;
                rsp = r1 - r0;
            }
            else
            {
                cs = rs = -1;
                csp = rsp = 1;
            }
        }
        else
        {
            lines(d.col, d.colEnd, d.colSpan, nCols, cs, csp);
            lines(d.row, d.rowEnd, d.rowSpan, nRows, rs, rsp);
        }
        if (fixedCols)
        {
            if (csp > nCols) csp = nCols;
            if (cs >= 0 && cs + csp > nCols) cs = nCols - csp;
        }
        if (fixedRows)
        {
            if (rsp > nRows) rsp = nRows;
            if (rs >= 0 && rs + rsp > nRows) rs = nRows - rsp;
        }
        pl[j] = Placed(e, 0, csp, 0, rsp, d.justify != GA.normal ? d.justify : p.justifyItems != GA.normal ? p.justifyItems : GA.stretch,
            d.align_ != GA.normal ? d.align_ : p.alignItems != GA.normal ? p.alignItems : GA.stretch,
            ctx.participantOf(e, inst.self));
        if (colMajor)
        {
            ms[j] = cs; mspan[j] = csp; ns[j] = rs; nspan[j] = rsp;
        }
        else
        {
            ms[j] = rs; mspan[j] = rsp; ns[j] = cs; nspan[j] = csp;
        }
        if (ns[j] >= 0 && ns[j] + nspan[j] > minorCount)
            minorCount = ns[j] + nspan[j];
        if (nspan[j] > minorCount)
            minorCount = nspan[j];
        j++;
    }
    if (minorCount < 1)
        minorCount = 1;
    // occupancy: majorMax × minorCount
    int majorMax = colMajor ? nCols : nRows;
    foreach (k; 0 .. items)
        majorMax += (ms[k] >= 0 ? ms[k] : 0) + mspan[k];
    if (majorMax < 1)
        majorMax = 1;
    auto occ = ctx.alloc!bool(cast(size_t) majorMax * minorCount);
    bool free(int ma, int mi, int maSp, int miSp)
    {
        if (mi + miSp > minorCount || ma + maSp > majorMax)
            return false;
        foreach (a; ma .. ma + maSp)
            foreach (b; mi .. mi + miSp)
                if (occ[a * minorCount + b])
                    return false;
        return true;
    }
    void mark(size_t k, int ma, int mi)
    {
        foreach (a; ma .. ma + mspan[k])
            foreach (b; mi .. mi + nspan[k])
                occ[a * minorCount + b] = true;
        ms[k] = ma;
        ns[k] = mi;
    }
    // 1. items locked to a major line
    auto rowCursor = ctx.alloc!int(majorMax);
    foreach (k; 0 .. items)
    {
        if (ms[k] < 0)
            continue;
        if (ns[k] >= 0)
        {
            mark(k, ms[k], ns[k]);
            continue;
        }
        int c = dense ? 0 : rowCursor[ms[k]];
        while (c + nspan[k] <= minorCount && !free(ms[k], c, mspan[k], nspan[k]))
            c++;
        if (c + nspan[k] > minorCount)
            c = 0; // no room: overlap at the start (deviation: no implicit minor tracks here)
        mark(k, ms[k], c);
        rowCursor[ms[k]] = c + nspan[k];
    }
    // 3. the rest, by the cursor
    int curMa = 0, curMi = 0;
    foreach (k; 0 .. items)
    {
        if (ms[k] >= 0)
            continue;
        if (ns[k] >= 0)
        {
            if (dense)
                curMa = 0;
            else if (ns[k] < curMi)
                curMa++;
            curMi = ns[k];
            while (!free(curMa, curMi, mspan[k], nspan[k]) && curMa + mspan[k] < majorMax)
                curMa++;
            mark(k, curMa, curMi);
            continue;
        }
        if (dense)
        {
            curMa = 0;
            curMi = 0;
        }
        for (;;)
        {
            while (curMi + nspan[k] <= minorCount && !free(curMa, curMi, mspan[k], nspan[k]))
                curMi++;
            if (curMi + nspan[k] <= minorCount)
                break;
            curMa++;
            curMi = 0;
            if (curMa + mspan[k] > majorMax)
            {
                curMa = majorMax - mspan[k];
                break;
            }
        }
        mark(k, curMa, curMi);
        curMi += nspan[k];
    }
    int majorExt = colMajor ? nCols : nRows;
    foreach (k; 0 .. items)
        if (ms[k] + mspan[k] > majorExt)
            majorExt = ms[k] + mspan[k];
    foreach (k; 0 .. items)
    {
        if (colMajor)
        {
            pl[k].c0 = ms[k]; pl[k].cs = mspan[k]; pl[k].r0 = ns[k]; pl[k].rs = nspan[k];
        }
        else
        {
            pl[k].r0 = ms[k]; pl[k].rs = mspan[k]; pl[k].c0 = ns[k]; pl[k].cs = nspan[k];
        }
    }
    outCols = colMajor ? majorExt : minorCount;
    outRows = colMajor ? minorCount : majorExt;
    return pl;
}

/// Builds an axis' tracks: template, repeats, implicit; fixed from a host.
private GTrack[] makeTracks(in Grid p, bool colsAxis, int count, int avail, int repAt, int repN,
    scope const(int)[] host, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    auto t = ctx.alloc!GTrack(count);
    foreach (k; 0 .. count)
    {
        if (host.length)
        {
            const v = cast(long) host[2 + 2 * k] * lu;
            t[k] = GTrack(TF.fixed, TF.fixed, v, v);
            continue;
        }
        initTrack(t[k], templateTrack(p, colsAxis, k, repAt, repN), avail, ctx);
        t[k].repeated = repAt >= 0 && k >= repAt && k < repAt + repN;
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

private enum CK : ubyte { minimum, minContent, maxContent, limitedMin, limitedMax }

/// Selectors of §12.5's sub-steps.
private enum Sel : ubyte { intrinsicMin, contentMin, autoOrMaxMin, maxMin, intrinsicMax, maxContentMax }

private bool sel(Sel s, ref const GTrack t) @safe pure nothrow @nogc
{
    final switch (s)
    {
        case Sel.intrinsicMin: return t.minK == TF.auto_ || t.minK == TF.minContent || t.minK == TF.maxContent;
        case Sel.contentMin: return t.minK == TF.minContent || t.minK == TF.maxContent;
        case Sel.autoOrMaxMin: return t.minK == TF.auto_ || t.minK == TF.maxContent;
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
    long gap;        // ×64
}

/// An item's contribution of kind `k` (×64), pads and shim included.
private long contrib(ref Axis ax, ref AxisItem it, CK k, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const extra = it.padS + it.padE + it.shim;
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
        if (k != CK.maxContent && k != CK.limitedMax && it.minC < 0)
            it.minC = cast(long) ctx.minContentOf(it.e) * lu;
        if ((k == CK.maxContent || k == CK.limitedMax) && it.maxC < 0)
            it.maxC = cast(long) ctx.maxContentOf(it.e) * lu;
        minC = it.minC;
        maxC = it.maxC;
    }
    // §6.6: the automatic minimum is the content-based minimum, only when it
    // spans an auto-min track, clamped by the fixed maxes it spans if only such.
    long minimum = it.fixedV >= 0 ? minC : it.spansAutoMin ? minL(minC + extra, it.fixedMaxSum) - extra : 0;
    if (minimum < 0)
        minimum = 0;
    final switch (k)
    {
        case CK.minimum: return minimum + extra;
        case CK.minContent: return minC + extra;
        case CK.maxContent: return maxC + extra;
        case CK.limitedMin: return maxL(minL(minC + extra, it.fixedMaxSum), minimum + extra);
        case CK.limitedMax: return maxL(minL(maxC + extra, it.fixedMaxSum), minimum + extra);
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
            const room = unlimited ? inf : limitOf(t, base) - (affectedSize(t, base) + t.inc);
            const give = share < room ? share : room;
            if (give > 0)
            {
                t.inc += give;
                given += give;
            }
            if (!unlimited && give >= room)
                t.frozen = true;
        }
        if (given == 0) // shares rounded to zero: hand out single units in order
        {
            foreach (ref t; sp)
            {
                if (t.frozen || given >= space)
                    continue;
                const room = unlimited ? inf : limitOf(t, base) - (affectedSize(t, base) + t.inc);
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
    foreach (ref t; ax.t)
    {
        t.planned = 0;
        t.touched = false;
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
        long flexSum;
        if (flexOnly)
            foreach (ref t; sp)
                if (t.affected)
                    flexSum += t.flex;
        bool affectedOnly(ref const GTrack t) => t.affected;
        // up to limits (flex: by ratio when the factors sum to ≥ 1)
        if (flexOnly && flexSum > 0 && flexSum < 100)
        {
            const byRatio = space * flexSum / 100;
            space = space - byRatio + fill(sp, byRatio, base, true, false, &affectedOnly);
        }
        space = fill(sp, space, base, flexOnly && flexSum >= 100, false, &affectedOnly);
        // non-affected tracks absorb what they can before limits are violated
        if (space > 0)
            foreach (ref t; sp)
                if (!t.affected && !t.collapsed)
                {
                    const room = limitOf(t, base) - affectedSize(t, base);
                    space -= room > space ? space : room > 0 ? room : 0;
                }
        // beyond limits
        if (space > 0)
        {
            bool beyondMaxContent = k == CK.maxContent || k == CK.limitedMax;
            bool pick(ref const GTrack t)
            {
                if (!t.affected)
                    return false;
                if (!base || !beyondMaxContent)
                    return intrinsicK(t.maxK) && (t.maxK != TF.fitContent || affectedSize(t, base) + t.inc < t.maxV);
                return (t.maxK == TF.maxContent || t.maxK == TF.auto_
                    || (t.maxK == TF.fitContent && affectedSize(t, base) + t.inc < t.maxV));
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
    foreach (ref t; ax.t)
    {
        if (!t.touched)
            continue;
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
    }
}

/// §12.7.1: the size of 1fr (×64) over `sp` filling `space`.
private long findFr(GTrack[] sp, long space) @safe pure nothrow @nogc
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
            flex = 100;
        const hyp = left * 100 / flex;
        bool again;
        foreach (ref t; sp)
            if (!t.inflexible && hyp * t.flex / 100 < t.base)
            {
                t.inflexible = true;
                again = true;
            }
        if (!again)
            return hyp > 0 ? hyp : 0;
    }
    return 0;
}

/// §12.3–§12.8 for one axis.
private void sizeAxis(ref Axis ax, Content content, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    auto t = ax.t;
    const n = cast(int) t.length;
    // 12.4 initialise (done in makeTracks); fixed bases, infinite limits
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
        long fm;
        bool onlyFixed = true;
        foreach (k; it.s .. it.s + it.span)
        {
            it.crossesFlex = it.crossesFlex || t[k].maxK == TF.flex;
            it.spansAutoMin = it.spansAutoMin || t[k].minK == TF.auto_;
            if (t[k].maxK == TF.fixed || t[k].maxK == TF.percent || t[k].maxK == TF.fitContent)
                fm += t[k].maxV;
            else
                onlyFixed = false;
        }
        it.fixedMaxSum = onlyFixed ? fm + gapsIn(t, it.s, it.s + it.span, ax.gap) : inf;
        if (it.span > maxSpan)
            maxSpan = it.span;
    }
    const constrained = ax.cons != Cons.definite;
    // 12.5.2 non-spanning items
    foreach (k; 0 .. n)
    {
        ref tr = t[k];
        if (tr.collapsed || tr.maxK == TF.flex || (!intrinsicK(tr.minK) && !intrinsicK(tr.maxK)))
            continue;
        long mMin = -1, mMax = -1, mMinimum = -1, mLim = -1;
        foreach (ref it; ax.items)
        {
            if (it.span != 1 || it.s != k)
                continue;
            if (tr.minK == TF.minContent || tr.maxK == TF.minContent)
                mMin = maxL(mMin, contrib(ax, it, CK.minContent, ctx));
            if (tr.minK == TF.maxContent || sel(Sel.maxContentMax, tr))
                mMax = maxL(mMax, contrib(ax, it, CK.maxContent, ctx));
            if (tr.minK == TF.auto_)
            {
                if (constrained)
                    mLim = maxL(mLim, contrib(ax, it, CK.limitedMin, ctx));
                else
                    mMinimum = maxL(mMinimum, contrib(ax, it, CK.minimum, ctx));
            }
        }
        if (tr.minK == TF.minContent && mMin >= 0) tr.base = mMin;
        if (tr.minK == TF.maxContent && mMax >= 0) tr.base = mMax;
        if (tr.minK == TF.auto_)
        {
            const v = constrained ? mLim : mMinimum;
            if (v >= 0) tr.base = v;
        }
        if (tr.maxK == TF.minContent && mMin >= 0) tr.limit = mMin;
        if ((tr.maxK == TF.maxContent || tr.maxK == TF.auto_) && mMax >= 0) tr.limit = mMax;
        if (tr.maxK == TF.fitContent && mMax >= 0) tr.limit = minL(mMax, tr.maxV);
        if (tr.limit < tr.base)
            tr.limit = tr.base;
    }
    // 12.5.3 spanning items not crossing flexible tracks, by span
    auto group = ctx.alloc!size_t(ax.items.length);
    void steps(scope const(size_t)[] g, bool flexOnly)
    {
        distribute(ax, g, true, Sel.intrinsicMin, constrained ? CK.limitedMin : CK.minimum, flexOnly, false, ctx);
        distribute(ax, g, true, Sel.contentMin, CK.minContent, flexOnly, false, ctx);
        if (ax.cons == Cons.maxContent)
            distribute(ax, g, true, Sel.autoOrMaxMin, CK.limitedMax, flexOnly, false, ctx);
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
    foreach (s; 2 .. maxSpan + 1)
    {
        size_t m;
        foreach (i, ref it; ax.items)
            if (it.span == s && !it.crossesFlex)
                group[m++] = i;
        if (m)
            steps(group[0 .. m], false);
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
    if (ax.cons == Cons.maxContent)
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
    // 12.7 expand flexible tracks
    bool hasFlex;
    foreach (ref tr; t)
        hasFlex = hasFlex || (tr.maxK == TF.flex && !tr.collapsed);
    if (hasFlex && ax.cons != Cons.minContent)
    {
        long fraction;
        if (ax.cons == Cons.definite)
        {
            if (ax.avail - sumBase() - gaps > 0)
                fraction = findFr(t, ax.avail - gaps);
        }
        else
        {
            foreach (ref tr; t)
                if (tr.maxK == TF.flex && !tr.collapsed)
                    fraction = maxL(fraction, tr.flex > 100 ? tr.base * 100 / tr.flex : tr.base);
            foreach (ref it; ax.items)
                if (it.crossesFlex)
                    fraction = maxL(fraction, findFr(t[it.s .. it.s + it.span],
                        contrib(ax, it, CK.maxContent, ctx) - gapsIn(t, it.s, it.s + it.span, ax.gap)));
        }
        foreach (ref tr; t)
            if (tr.maxK == TF.flex && !tr.collapsed && fraction * tr.flex / 100 > tr.base)
                tr.base = fraction * tr.flex / 100;
    }
    // 12.8 stretch auto tracks
    if ((content == Content.normal || content == Content.stretch) && ax.cons == Cons.definite)
    {
        const free = ax.avail - sumBase() - gaps;
        int autos;
        foreach (ref tr; t)
            autos += tr.maxK == TF.auto_ && !tr.collapsed;
        if (free > 0 && autos)
        {
            long left = free;
            int seen;
            foreach (ref tr; t)
                if (tr.maxK == TF.auto_ && !tr.collapsed)
                {
                    const share = ++seen == autos ? left : free / autos;
                    tr.base += share;
                    left -= share;
                }
        }
    }
}

/// Rounds `t` to whole units and lays the lines out with content alignment.
private void positions(scope const(GTrack)[] t, int gap, int avail, Content content, Rounding rnd,
    scope int[] size, scope int[] pos, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    auto exact = ctx.alloc!long(t.length);
    foreach (k, ref tr; t)
        exact[k] = tr.collapsed ? 0 : tr.base;
    roundSizes(rnd, exact, size);
    int used, live;
    foreach (k, ref tr; t)
        if (!tr.collapsed)
        {
            used += size[k];
            live++;
        }
    used += live > 1 ? (live - 1) * gap : 0;
    const free = avail >= 0 && avail > used ? avail - used : 0;
    int at, between, rem;
    switch (content)
    {
        case Content.end: at = free; break;
        case Content.center: at = free / 2; break;
        case Content.spaceBetween:
            between = live > 1 ? free / (live - 1) : 0;
            rem = live > 1 ? free % (live - 1) : 0;
            break;
        case Content.spaceAround:
            between = live ? free / live : 0;
            at = between / 2;
            break;
        case Content.spaceEvenly:
            between = free / (live + 1);
            at = between;
            break;
        default: break;
    }
    bool first = true;
    foreach (k, ref tr; t)
    {
        if (tr.collapsed)
        {
            pos[k] = at;
            continue;
        }
        if (!first)
        {
            at += gap + between;
            if (rem > 0)
            {
                at++;
                rem--;
            }
        }
        first = false;
        pos[k] = at;
        at += size[k];
    }
}

/// Where a host's track list (`[n, (start, size)×n]`) puts this grid's own
/// lines: relative to its content box (so the inset is subtracted).
private void hostLines(scope const(int)[] h, int insetS, int insetE, scope int[] size, scope int[] pos)
    @safe pure nothrow @nogc
{
    const n = h[0];
    const extent = h[1 + 2 * (n - 1)] + h[2 + 2 * (n - 1)] - insetS - insetE; // our content box
    foreach (k; 0 .. n)
    {
        // an edge track reaches into our inset (§9: the inset is the edge items' margin): clip it
        int s = h[1 + 2 * k] - insetS, e = s + h[2 + 2 * k];
        s = s < 0 ? 0 : s > extent ? extent : s;
        e = e < s ? s : e > extent ? extent : e;
        pos[k] = s;
        size[k] = e - s;
    }
}

/**
Solves `inst`: placement, columns (at `availW`, or under a min-/max-content
constraint), and, when `doRows`, rows (at `availH`, or indefinite). Subgrid
participants' children join the sizing of the axes they subgrid.
*/
private void solve(ref GridOut o, in Inst inst, int availW, Cons colCons, int availH, bool doRows,
    scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const p = inst.p;
    const hc = hostAxis(inst.host, true), hr = hostAxis(inst.host, false);
    const inset = ctx.insetOf(inst.self);
    o.colGap = ctx.resolve(p.colGap);
    o.rowGap = ctx.resolve(p.rowGap);
    const ar = Areas(p.areas);
    int repAtC, repNC, repAtR, repNR;
    const nC = hc.length ? hc[0] : explicitCount(p, true, availW, cast(long) o.colGap * lu, ar.colCount, repAtC, repNC, ctx);
    const nR = hr.length ? hr[0] : explicitCount(p, false, availH, cast(long) o.rowGap * lu, cast(int) ar.rows.length,
        repAtR, repNR, ctx);
    if (hc.length)
        repAtC = -1;
    if (hr.length)
        repAtR = -1;
    int cols, rows;
    o.items = place(inst, nC, nR, cols, rows, hc.length > 0, hr.length > 0, ctx);
    o.colT = makeTracks(p, true, cols, availW, repAtC, repNC, hc, ctx);
    o.rowT = makeTracks(p, false, rows, availH, repAtR, repNR, hr, ctx);
    // auto-fit: empty repeated tracks collapse (and their gutters)
    void collapse(GTrack[] t, bool colsAxis)
    {
        if ((colsAxis ? p.colRepeat : p.rowRepeat).mode != RepeatMode.autoFit)
            return;
        foreach (k, ref tr; t)
        {
            if (!tr.repeated)
                continue;
            bool used;
            foreach (ref it; o.items)
            {
                const s = colsAxis ? it.c0 : it.r0, e = s + (colsAxis ? it.cs : it.rs);
                used = used || (k >= s && k < e);
            }
            tr.collapsed = !used;
        }
    }
    collapse(o.colT, true);
    collapse(o.rowT, false);
    o.colSize = ctx.alloc!int(cols);
    o.colPos = ctx.alloc!int(cols);
    o.rowSize = ctx.alloc!int(rows);
    o.rowPos = ctx.alloc!int(rows);

    // ── columns ──
    if (hc.length)
        hostLines(hc, inset.l, inset.r, o.colSize, o.colPos);
    else
    {
        Axis ax;
        ax.t = o.colT;
        ax.cons = colCons;
        ax.avail = availW >= 0 ? cast(long) availW * lu : -1;
        ax.gap = cast(long) o.colGap * lu;
        ax.items = collectCols(o.items, inst, 0, Pad.init, false, false, cols, ctx);
        sizeAxis(ax, p.justifyContent, ctx);
        positions(o.colT, o.colGap, colCons == Cons.definite ? availW : -1, p.justifyContent, ctx.rounding,
            o.colSize, o.colPos, ctx);
    }
    o.width = cols ? o.colPos[cols - 1] + o.colSize[cols - 1] : 0;
    if (hc.length)
        o.width = availW >= 0 ? availW : o.width;
    if (!doRows)
        return;

    // ── rows ──
    if (hr.length)
        hostLines(hr, inset.t, inset.b, o.rowSize, o.rowPos);
    else
    {
        Axis ax;
        ax.t = o.rowT;
        ax.rows = true;
        ax.cons = availH >= 0 ? Cons.definite : Cons.maxContent; // an indefinite height: rows at max-content
        ax.avail = availH >= 0 ? cast(long) availH * lu : -1;
        ax.gap = cast(long) o.rowGap * lu;
        ax.items = collectRows(o, inst, availW, ctx);
        sizeAxis(ax, p.alignContent, ctx);
        positions(o.rowT, o.rowGap, availH, p.alignContent, ctx.rounding, o.rowSize, o.rowPos, ctx);
        // the shims the rows were sized with place the items
        foreach (ref ai; ax.items)
            foreach (ref it; o.items)
                if (it.e.n == ai.e.n)
                    it.shim = ai.shim;
    }
    o.height = rows ? o.rowPos[rows - 1] + o.rowSize[rows - 1] : 0;
    if (hr.length && availH >= 0)
        o.height = availH;
    // the grid's first baseline: the first baseline-aligned item in row 0, else the first item there
    Placed* first;
    foreach (ref it; o.items)
        if (it.r0 == 0 && !it.part && (first is null || (it.align_ == GA.baseline && first.align_ != GA.baseline)
            || (it.align_ == first.align_ && it.c0 < first.c0)))
            first = &it;
    if (first !is null)
    {
        const aw = o.colPos[first.c0 + first.cs - 1] + o.colSize[first.c0 + first.cs - 1] - o.colPos[first.c0];
        o.baseline = o.rowPos[0] + cast(int) (first.shim / lu) + ctx.baselineOf(first.e, itemW(*first, aw, ctx));
    }
}

private int itemW(ref const Placed it, int aw, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const fw = ctx.fixedWOf(it.e);
    return fw >= 0 ? fw : it.justify == GA.stretch || it.part ? aw : min(ctx.maxContentOf(it.e), aw);
}

/// The subgrid params of participant `it`, or null.
private const(Grid)* subOf(ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    => it.part ? ctx.paramsOf!Grid(it.e) : null;

/**
Column-axis items of `items` (placed in a grid whose first column is
`offset` in the grid being sized): a subgrid that subgrids columns
contributes its own children instead, each at its edge carrying the
subgrid's inset (§9 "subgrid items participate in the parent's sizing").
*/
private AxisItem[] collectCols(scope Placed[] items, in Inst inst, int offset, Pad edge, bool atStart, bool atEnd,
    int span, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const count = items.length + deepCount(items, ctx);
    auto out_ = ctx.alloc!AxisItem(count);
    size_t m;
    void add(AxisItem a)
    {
        out_[m++] = a;
    }
    collectColsInto(items, offset, edge, span, &add, ctx);
    return out_[0 .. m];
}

private void collectColsInto(scope Placed[] items, int offset, Pad edge, int span,
    scope void delegate(AxisItem) @safe pure nothrow @nogc add, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (ref it; items)
    {
        const sub = subOf(it, ctx);
        const padS = it.c0 == 0 ? edge.l : 0, padE = it.c0 + it.cs == span ? edge.r : 0;
        if (sub !is null && sub.subCols)
        {
            int nc, nr;
            const si = Inst(*sub, it.e, null);
            int ra, rn;
            const ar = Areas(sub.areas);
            const er = explicitCount(*sub, false, -1, 0, cast(int) ar.rows.length, ra, rn, ctx);
            auto subItems = place(si, it.cs, er, nc, nr, true, false, ctx);
            const ins = ctx.insetOf(it.e);
            collectColsInto(subItems, offset + it.c0,
                Pad(cast(ubyte) (ins.l + padS), 0, cast(ubyte) (ins.r + padE), 0), it.cs, add, ctx);
            continue;
        }
        AxisItem a;
        a.e = it.e;
        a.s = offset + it.c0;
        a.span = it.cs;
        a.padS = cast(long) padS * lu;
        a.padE = cast(long) padE * lu;
        a.fixedV = ctx.fixedWOf(it.e);
        add(a);
    }
}

/// Row-axis items: each at the width the columns give it; a subgrid that
/// subgrids rows contributes its children (at its own columns' widths).
private AxisItem[] collectRows(ref GridOut o, in Inst inst, int availW, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const count = o.items.length + deepCount(o.items, ctx);
    auto out_ = ctx.alloc!AxisItem(count);
    size_t m;
    void add(AxisItem a)
    {
        out_[m++] = a;
    }
    collectRowsInto(o.items, o.colSize, o.colPos, 0, Pad.init, o.items.length ? int.max : 0, &add, o, ctx);
    auto items = out_[0 .. m];
    // baseline shims (span-1 items of a row sharing baseline alignment)
    bool anyBase;
    foreach (ref it; o.items)
        anyBase = anyBase || it.align_ == GA.baseline;
    if (anyBase)
        foreach (ref a; items)
        {
            const pa = placedOf(o, a.e);
            if (pa is null || pa.align_ != GA.baseline || a.span != 1)
                continue;
            long maxB;
            foreach (ref b; items)
            {
                const pb = placedOf(o, b.e);
                if (pb !is null && pb.align_ == GA.baseline && b.span == 1 && b.s == a.s)
                    maxB = maxL(maxB, cast(long) ctx.baselineOf(b.e, b.otherW) * lu + b.padS);
            }
            a.shim = maxB - (cast(long) ctx.baselineOf(a.e, a.otherW) * lu + a.padS);
        }
    return items;
}

private const(Placed)* placedOf(ref const GridOut o, Elem e) @safe pure nothrow @nogc
{
    foreach (ref it; o.items)
        if (it.e.n == e.n)
            return &it;
    return null;
}

private void collectRowsInto(scope Placed[] items, scope const(int)[] colSize, scope const(int)[] colPos,
    int offset, Pad edge, int span, scope void delegate(AxisItem) @safe pure nothrow @nogc add,
    ref GridOut o, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    foreach (ref it; items)
    {
        const ax = colPos[it.c0];
        const aw = colPos[it.c0 + it.cs - 1] + colSize[it.c0 + it.cs - 1] - ax;
        const padS = it.r0 == 0 ? edge.t : 0, padE = it.r0 + it.rs == span ? edge.b : 0;
        const sub = subOf(it, ctx);
        if (sub !is null && sub.subCols && !sub.subRows)
            publishCols(it, colSize, colPos, ctx); // its rows are its own: it measures on our columns
        if (sub !is null && sub.subRows)
        {
            ctx.enter(it.e, aw);
            const ins = ctx.insetOf(it.e);
            // the subgrid's own columns at its content width (or ours, when it subgrids both)
            GridOut so;
            int[] cs, cp;
            const si = Inst(*sub, it.e, null);
            int sc, sr;
            if (sub.subCols)
            {
                so.items = place(si, it.cs, it.rs, sc, sr, true, true, ctx);
                cs = ctx.alloc!int(it.cs);
                cp = ctx.alloc!int(it.cs);
                foreach (k; 0 .. it.cs)
                {
                    cp[k] = colPos[it.c0 + k] - ax - ins.l;
                    cs[k] = colSize[it.c0 + k];
                }
            }
            else
            {
                // rows forced to our span; columns its own at its inner width
                int ra, rn;
                const ar = Areas(sub.areas);
                const innerW = aw - ins.l - ins.r;
                const ncE = explicitCount(*sub, true, innerW, cast(long) ctx.resolve(sub.colGap) * lu, ar.colCount, ra, rn, ctx);
                so.items = place(si, ncE, it.rs, sc, sr, false, true, ctx);
                auto ct = makeTracks(*sub, true, sc, innerW, ra, rn, null, ctx);
                Axis cax;
                cax.t = ct;
                cax.cons = Cons.definite;
                cax.avail = cast(long) innerW * lu;
                cax.gap = cast(long) ctx.resolve(sub.colGap) * lu;
                cax.items = collectCols(so.items, si, 0, Pad.init, false, false, sc, ctx);
                sizeAxis(cax, sub.justifyContent, ctx);
                cs = ctx.alloc!int(sc);
                cp = ctx.alloc!int(sc);
                positions(ct, ctx.resolve(sub.colGap), innerW, sub.justifyContent, ctx.rounding, cs, cp, ctx);
            }
            // clip to the subgrid's content box
            const innerW2 = aw - ins.l - ins.r;
            int[] ccs = ctx.alloc!int(cs.length), ccp = ctx.alloc!int(cp.length);
            foreach (k; 0 .. cs.length)
            {
                int s = cp[k] < 0 ? 0 : cp[k];
                int e = cp[k] + cs[k] > innerW2 ? innerW2 : cp[k] + cs[k];
                ccp[k] = s;
                ccs[k] = e > s ? e - s : 0;
            }
            collectRowsInto(so.items, ccs, ccp, offset + it.r0,
                Pad(0, cast(ubyte) (ins.t + padS), 0, cast(ubyte) (ins.b + padE)), it.rs, add, o, ctx);
            continue;
        }
        AxisItem a;
        a.e = it.e;
        a.s = offset + it.r0;
        a.span = it.rs;
        a.padS = cast(long) padS * lu;
        a.padE = cast(long) padE * lu;
        a.fixedV = ctx.fixedHOf(it.e);
        a.otherW = itemW(it, aw, ctx);
        add(a);
    }
}

/// Publishes our spanned columns to a subgrid (border-box relative).
private void publishCols(ref const Placed it, scope const(int)[] colSize, scope const(int)[] colPos,
    scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    auto d = ctx.alloc!int(2 + 2 * it.cs);
    d[0] = it.cs;
    foreach (k; 0 .. it.cs)
    {
        d[1 + 2 * k] = colPos[it.c0 + k] - colPos[it.c0];
        d[2 + 2 * k] = colSize[it.c0 + k];
    }
    d[1 + 2 * it.cs] = 0;
    ctx.publish(it.e, d);
}

/// In arrange: hand a subgrid the lines of every axis it subgrids.
private void publishTo(ref GridOut o, ref const Placed it, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const sub = subOf(it, ctx);
    if (sub is null)
        return;
    const nc = sub.subCols ? it.cs : 0, nr = sub.subRows ? it.rs : 0;
    auto d = ctx.alloc!int(2 + 2 * nc + 2 * nr);
    d[0] = nc;
    foreach (k; 0 .. nc)
    {
        d[1 + 2 * k] = o.colPos[it.c0 + k] - o.colPos[it.c0];
        d[2 + 2 * k] = o.colSize[it.c0 + k];
    }
    d[1 + 2 * nc] = nr;
    foreach (k; 0 .. nr)
    {
        d[2 + 2 * nc + 2 * k] = o.rowPos[it.r0 + k] - o.rowPos[it.r0];
        d[3 + 2 * nc + 2 * k] = o.rowSize[it.r0 + k];
    }
    ctx.publish(it.e, d);
}

/// Every descendant a subgrid chain below `items` could contribute.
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
        n += 1 + descendants(ctx.kidOf(e, j), ctx);
    return n;
}
