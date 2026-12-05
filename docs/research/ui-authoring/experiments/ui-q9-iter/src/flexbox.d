/**
Round 2: CSS Flexbox (Level 1, §9) and CSS block flow as custom layouts, so
grid items' own contents lay out as a browser lays them out.

They exist for the CSS Grid corpora: a Taffy fixture's grid items are
`display: flex` boxes (the gentest stylesheet's default) or blocks, often
with children of their own. Both follow their specs closely enough for those
corpora: flexbox's line breaking, flexible-length resolution with min/max
violations, `align-items`/`-self` with stretch and auto margins,
`justify-content`, `align-content`, gaps; block flow's fill-available widths,
auto-margin centring and sibling margin collapsing. Neither is a
general-purpose implementation (no `order`, no `*-reverse` cross axes, no
baseline in a column, no margin collapsing through a parent).

Every size is border-box; min-/max-sizes and margins come from the core's
CSS box record (`ctx.cssOf`).
*/
module flexbox;

import uicore;
import fluid;
import grid : GA, Content;

// ── flexbox ─────────────────────────────────────────────────────────────────

/// A flex item's properties (its `LayoutData`): `flex-grow`, `flex-shrink` (×100),
/// `flex-basis` (px; −1 `auto`, −2 a percentage `basisPct`), `align-self`.
LayoutData flexItem(int grow100 = 0, int shrink100 = 100, int basis = -1, GA alignSelf = GA.normal)
    @safe pure nothrow @nogc
    => LayoutData(grow100, shrink100, basis, alignSelf);

/// A flex container's params.
struct Flex
{
    bool column, wrap, reverse;
    GA alignItems;               // normal: stretch
    Content justifyContent, alignContent;
    int rowGap, colGap;          // px
    bool columnReverse;          // Round 2: `column-reverse`: a column from the bottom (`column` is set too)
    bool wrapReverse;            // Round 2: `wrap-reverse`: lines from the cross end (`wrap` is set too)

    enum rawKids = true;

    static Measured measure(in Flex p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        FlexOut o;
        const w = c.boundedW ? c.maxW : intrinsic(p, Intrinsic.maxContent, kids, ctx);
        // Round 2: a column's fixed height is its main size when measured too (its lines wrap in it)
        const hs = ctx.heightOf(ctx.selfElem);
        const ins = ctx.insetOf(ctx.selfElem);
        run(p, o, w, p.column && hs.mode == SizeMode.fixed ? max(0, ctx.clampOf(ctx.selfElem, true, hs.value) - ins.t - ins.b) : -1, ctx);
        return Measured(w, o.height, o.baseline, o.last);
    }

    static int intrinsic(in Flex p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const n = kids.length;
        long sum, mx;
        int count;
        foreach (i; 0 .. n)
        {
            const e = ctx.kid(i);
            if (ctx.floatingOf(e))
                continue;
            const css = ctx.cssOf(e);
            const m = marL(css.margin.resolved(-1)) + marR(css.margin.resolved(-1));
            int v;
            if (p.column)
                v = crossContribution(e, which, ctx) + m;
            else
            {
                // css-flexbox §9.9.1: the larger of its outer min-/max-content size and its preferred size
                // (when not auto), clamped by its min/max main size
                const d = ctx.dataOf(e);
                const s = ctx.widthOf(e);
                v = which == Intrinsic.minContent ? ctx.minContentOf(e) : ctx.maxContentOf(e);
                const pref = d.c >= 0 ? d.c : s.mode == SizeMode.fixed ? s.value : -1;
                if (pref > v)
                    v = pref;
                v = ctx.clampOf(e, false, v) + m;
            }
            count++;
            sum += v;
            if (v > mx)
                mx = v;
        }
        const gap = p.column ? 0 : p.colGap;
        if (p.column || (p.wrap && which == Intrinsic.minContent))
            return cast(int) mx;
        return cast(int) (sum + (count > 1 ? cast(long) gap * (count - 1) : 0));
    }

    static void arrange(in Flex p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        FlexOut o;
        run(p, o, inner.w, ctx.heightDefinite || p.column ? inner.h : -1, ctx, kids);
    }
}

private int min(int a, int b) @safe pure nothrow @nogc => a < b ? a : b;
private int max(int a, int b) @safe pure nothrow @nogc => a > b ? a : b;

int marL(in Margin m) @safe pure nothrow @nogc => m.autos & Margin.L ? 0 : m.l;
int marR(in Margin m) @safe pure nothrow @nogc => m.autos & Margin.R ? 0 : m.r;
int marT(in Margin m) @safe pure nothrow @nogc => m.autos & Margin.T ? 0 : m.t;
int marB(in Margin m) @safe pure nothrow @nogc => m.autos & Margin.B ? 0 : m.b;

/// A box's width contribution for `which` (fixed, else content), clamped.
int crossContribution(Elem e, Intrinsic which, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const s = ctx.widthOf(e);
    const v = s.mode == SizeMode.fixed ? s.value
        : which == Intrinsic.minContent ? ctx.minContentOf(e) : ctx.maxContentOf(e);
    return ctx.clampOf(e, false, v);
}

/// css-flexbox §4.5: an item's automatic minimum main size (0 for a scroll container,
/// else its content size suggestion, capped by a definite main size), or a specified one.
private int minMain(Elem e, bool column, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
{
    const css = ctx.cssOf(e);
    const mn = column ? css.minH : css.minW;
    if (mn.mode == SizeMode.fixed)
        return ctx.limitOf(e, column, false, -1, 0); // (content-box: with its percentage padding)
    // Round 2: `min-width: min-content` …: its intrinsic size (in a column: auto while its width is unknown)
    const kMin = (column ? css.minHKey : css.minWKey) ? ctx.limitOf(e, column, false, -1, -1) : -1;
    if (kMin >= 0)
        return kMin;
    if (mn.mode != SizeMode.fit || ctx.clipsOf(e))
        return 0;
    const s = column ? ctx.heightOf(e) : ctx.widthOf(e);
    int content = column ? -1 : ctx.minContentOf(e);
    if (column)
        content = -1; // filled by the caller (needs the cross size)
    if (s.mode == SizeMode.fixed && (content < 0 || s.value < content))
        content = s.value;
    return content < 0 ? 0 : ctx.clampOf(e, column, content);
}

private struct FItem
{
    Elem e;
    size_t kid;
    int base, hypo, target, minM, maxM;  // main sizes (border box)
    int mS, mE, cS, cE;                  // margins: main start/end, cross start/end (auto: 0)
    bool aMS, aME, aCS, aCE;             // auto margins
    int grow, shrink;                    // ×100
    bool frozen;
    int cross;                           // border-box cross size
    int x, y;                            // main/cross offsets within the content box
    GA align_;
    int baseline;
}

private struct FlexOut
{
    int height = 0, baseline = -1;
    int last = -1; // Round 2
}

/// The flex layout algorithm (css-flexbox-1 §9) over the content box `innerW` × `innerH`
/// (`innerH` −1: indefinite). With `kids`, it also writes the children's rectangles.
private void run(in Flex p, ref FlexOut o, int innerW, int innerH, scope ref LayoutCtx ctx,
    scope Child[] kids = null) @safe pure nothrow @nogc
{
    const col = p.column;
    const n = ctx.countOf(ctx.selfElem);
    auto items = ctx.alloc!FItem(n);
    size_t m;
    const mainAvail = col ? innerH : innerW;
    const crossAvail = col ? innerW : innerH;
    const mainGap = col ? p.rowGap : p.colGap, crossGap = col ? p.colGap : p.rowGap;
    foreach (i; 0 .. n)
    {
        const e = ctx.kid(i);
        if (ctx.floatingOf(e))
            continue;
        ref it = items[m++];
        it.e = e;
        it.kid = i;
        ctx.cbOf(e, innerW); // Round 2: percentage padding against the container's width
        const css = ctx.cssOf(e);
        const mg = css.margin.resolved(innerW); // Round 2: percentages of the container's width
        it.mS = col ? marT(mg) : marL(mg);
        it.mE = col ? marB(mg) : marR(mg);
        it.cS = col ? marL(mg) : marT(mg);
        it.cE = col ? marR(mg) : marB(mg);
        it.aMS = (mg.autos & (col ? Margin.T : Margin.L)) != 0;
        it.aME = (mg.autos & (col ? Margin.B : Margin.R)) != 0;
        it.aCS = (mg.autos & (col ? Margin.L : Margin.T)) != 0;
        it.aCE = (mg.autos & (col ? Margin.R : Margin.B)) != 0;
        const d = ctx.dataOf(e);
        it.grow = d.a;
        it.shrink = d.b;
        const sa = cast(GA) d.d;
        it.align_ = sa != GA.normal ? sa : p.alignItems != GA.normal ? p.alignItems : GA.stretch;
        // the cross size an item is measured at (a column's items: their width)
        int crossFor()
        {
            const s = ctx.widthOf(e);
            const room = crossAvail - it.cS - it.cE;
            if (s.mode == SizeMode.fixed)
                return ctx.clampOf(e, false, s.value, crossAvail);
            if (s.mode == SizeMode.percent && crossAvail >= 0)
                return ctx.clampOf(e, false, cast(int) (cast(long) crossAvail * s.value / 100), crossAvail);
            if (it.align_ == GA.stretch && !it.aCS && !it.aCE && crossAvail >= 0)
                return ctx.clampOf(e, false, room, crossAvail);
            const fit = crossAvail >= 0 ? min(ctx.maxContentOf(e), max(ctx.minContentOf(e), room)) : ctx.maxContentOf(e);
            return ctx.clampOf(e, false, fit, crossAvail);
        }
        const ms = col ? ctx.heightOf(e) : ctx.widthOf(e);
        int content()
            => col ? ctx.heightForOf(e, crossFor()) : ctx.maxContentOf(e);
        // flex base size (§9.2.3)
        if (d.c >= 0)
            it.base = d.c;
        else if (ms.mode == SizeMode.fixed)
            it.base = ms.value;
        else if (ms.mode == SizeMode.percent && mainAvail >= 0)
            it.base = cast(int) (cast(long) mainAvail * ms.value / 100);
        else
            it.base = content();
        // min/max main
        const mnS = col ? css.minH : css.minW;
        it.maxM = ctx.limitOf(e, col, true, mainAvail, int.max);
        // Round 2: an intrinsic keyword min is its intrinsic size (`limitOf`; −1 in a column, as auto)
        const kMin = (col ? css.minHKey : css.minWKey) ? ctx.limitOf(e, col, false, mainAvail, -1) : -1;
        if (kMin >= 0)
            it.minM = kMin;
        else if (mnS.mode == SizeMode.fit && !ctx.clipsOf(e))
        {
            // §4.5 automatic minimum: the content size suggestion (min-content), capped by a definite size
            int cmin = col ? ctx.heightForOf(e, crossFor()) : ctx.contentWOf(e, true);
            if (ms.mode == SizeMode.fixed && ms.value < cmin)
                cmin = ms.value;
            if (cmin > it.maxM)
                cmin = it.maxM;
            it.minM = cmin;
        }
        else
            it.minM = ctx.limitOf(e, col, false, mainAvail, 0);
        const ins = ctx.insetOf(e);
        const inset = col ? ins.t + ins.b : ins.l + ins.r;
        if (it.minM < inset)
            it.minM = inset;
        it.hypo = clamp(it.base, it.minM, it.maxM);
    }
    auto list = items[0 .. m];
    // lines (§9.3)
    auto lineStart = ctx.alloc!size_t(m + 1);
    size_t lines;
    {
        size_t i;
        while (i < m)
        {
            lineStart[lines++] = i;
            long used;
            size_t j = i;
            for (; j < m; j++)
            {
                const outer = list[j].hypo + list[j].mS + list[j].mE;
                const add = (j > i ? mainGap : 0) + outer;
                if (p.wrap && mainAvail >= 0 && j > i && used + add > mainAvail)
                    break;
                used += add;
            }
            i = j;
        }
        lineStart[lines] = m;
    }
    if (m == 0)
        lines = 0;
    auto lineCross = ctx.alloc!int(lines > 0 ? lines : 1);
    auto lineBase = ctx.alloc!int(lines > 0 ? lines : 1);
    auto lineBelowL = ctx.alloc!int(lines > 0 ? lines : 1); // Round 2: below the shared last baseline
    // resolve flexible lengths (§9.7) and cross sizes, line by line
    foreach (li; 0 .. lines)
    {
        auto line = list[lineStart[li] .. lineStart[li + 1]];
        if (mainAvail >= 0)
            resolveFlexible(line, mainAvail, mainGap);
        else
            foreach (ref it; line)
                it.target = it.hypo;
        // hypothetical cross sizes (§9.4)
        int lc, maxAbove, maxBelow, maxAboveL, maxBelowL;
        foreach (ref it; line)
        {
            const cs = col ? ctx.widthOf(it.e) : ctx.heightOf(it.e);
            if (col)
            {
                const s = ctx.widthOf(it.e);
                const room = crossAvail - it.cS - it.cE;
                if (s.mode == SizeMode.fixed)
                    it.cross = ctx.clampOf(it.e, false, s.value, crossAvail);
                else if (s.mode == SizeMode.percent && crossAvail >= 0)
                    it.cross = ctx.clampOf(it.e, false, cast(int) (cast(long) crossAvail * s.value / 100), crossAvail);
                else if (crossAvail >= 0)
                    it.cross = ctx.clampOf(it.e, false, min(ctx.maxContentOf(it.e), max(ctx.minContentOf(it.e), room)), crossAvail);
                else
                    it.cross = ctx.clampOf(it.e, false, ctx.maxContentOf(it.e));
            }
            else if (cs.mode == SizeMode.fixed)
                it.cross = ctx.clampOf(it.e, true, cs.value, crossAvail);
            else if (cs.mode == SizeMode.percent && crossAvail >= 0)
                it.cross = ctx.clampOf(it.e, true, cast(int) (cast(long) crossAvail * cs.value / 100), crossAvail);
            else
                it.cross = ctx.clampOf(it.e, true, ctx.heightForOf(it.e, it.target), crossAvail);
            const outer = it.cross + it.cS + it.cE;
            if (!col && it.align_ == GA.baseline && !it.aCS && !it.aCE)
            {
                it.baseline = ctx.baselineOf(it.e, it.target) + it.cS;
                maxAbove = max(maxAbove, it.baseline);
                maxBelow = max(maxBelow, outer - it.baseline);
            }
            else if (!col && it.align_ == GA.lastBaseline && !it.aCS && !it.aCE) // Round 2: `last baseline`
            {
                it.baseline = ctx.lastBaselineOf(it.e, it.target) + it.cS;
                maxAboveL = max(maxAboveL, it.baseline);
                maxBelowL = max(maxBelowL, outer - it.baseline);
            }
            lc = max(lc, outer);
        }
        lc = max(lc, max(maxAbove + maxBelow, maxAboveL + maxBelowL));
        lineCross[li] = lc;
        lineBase[li] = maxAbove;
        lineBelowL[li] = maxBelowL;
    }
    // a single line in a definite cross size takes it all (§9.4 step 8)
    if (lines == 1 && !p.wrap && crossAvail >= 0)
        lineCross[0] = crossAvail;
    // align-content (§9.4 step 13 / §9.6): stretch the lines, then distribute
    long totalCross;
    foreach (li; 0 .. lines)
        totalCross += lineCross[li];
    totalCross += lines > 1 ? cast(long) crossGap * (lines - 1) : 0;
    int crossFree = crossAvail >= 0 ? cast(int) (crossAvail - totalCross) : 0;
    Content ac = p.alignContent;
    if (p.wrap && (ac == Content.normal || ac == Content.stretch) && crossFree > 0 && lines)
    {
        foreach (li; 0 .. lines)
            lineCross[li] += crossFree / cast(int) lines + (li < crossFree % lines ? 1 : 0);
        crossFree = 0;
    }
    // stretch items (§9.4 step 11), then main-axis alignment and cross positions
    int lineAt = p.wrap ? contentOffset(ac, crossFree, cast(int) lines, 0) : 0;
    int firstBaseline = -1;
    int lastBaseline = -1; // Round 2: css-flexbox-1 §8.5
    foreach (li; 0 .. lines)
    {
        auto line = list[lineStart[li] .. lineStart[li + 1]];
        const lc = lineCross[li];
        foreach (ref it; line)
        {
            const cs = col ? ctx.widthOf(it.e) : ctx.heightOf(it.e);
            if (it.align_ == GA.stretch && cs.mode == SizeMode.fit && !it.aCS && !it.aCE)
            {
                it.cross = ctx.clampOf(it.e, !col, max(0, lc - it.cS - it.cE), crossAvail);
            }
        }
        // main axis: auto margins, then justify-content (§9.5)
        long used;
        int autos;
        foreach (ref it; line)
        {
            used += it.target + it.mS + it.mE;
            autos += it.aMS + it.aME;
        }
        used += line.length > 1 ? cast(long) mainGap * (line.length - 1) : 0;
        const free = mainAvail >= 0 ? cast(int) (mainAvail - used) : 0;
        int at = 0, between = 0, autoEach = 0, autoRem = 0;
        if (autos && free > 0)
        {
            autoEach = free / autos;
            autoRem = free % autos;
        }
        else
        {
            const jc = p.justifyContent;
            const k = cast(int) line.length;
            if (free > 0 || jc == Content.center || jc == Content.end)
            {
                switch (jc)
                {
                    case Content.end: at = free; break;
                    case Content.center: at = free / 2; break;
                    case Content.spaceBetween: between = k > 1 && free > 0 ? free : 0; break;
                    case Content.spaceAround: at = free > 0 ? free / (2 * k) : free / 2; between = free > 0 ? free : 0; break;
                    case Content.spaceEvenly: at = free > 0 ? free / (k + 1) : free / 2; between = free > 0 ? free : 0; break;
                    default: break;
                }
            }
        }
        long pos = at;
        foreach (idx, ref it; line)
        {
            if (it.aMS)
            {
                pos += autoEach + (autoRem > 0 ? 1 : 0);
                if (autoRem > 0) autoRem--;
            }
            pos += it.mS;
            it.x = cast(int) pos;
            pos += it.target + it.mE;
            if (it.aME)
            {
                pos += autoEach + (autoRem > 0 ? 1 : 0);
                if (autoRem > 0) autoRem--;
            }
            pos += mainGap;
            if (between && idx + 1 < line.length)
            {
                const k = cast(long) line.length;
                if (p.justifyContent == Content.spaceBetween)
                    pos += between * (idx + 1) / (k - 1) - between * idx / (k - 1);
                else if (p.justifyContent == Content.spaceAround)
                    pos += between * (2 * idx + 3) / (2 * k) - between * (2 * idx + 1) / (2 * k);
                else
                    pos += between * (idx + 2) / (k + 1) - between * (idx + 1) / (k + 1);
            }
            // cross axis (§9.6): auto margins, then align-self
            const cfree = lc - it.cross - it.cS - it.cE;
            int cy;
            if ((it.aCS || it.aCE) && cfree > 0)
                cy = it.cS + (it.aCS && it.aCE ? cfree / 2 : it.aCS ? cfree : 0);
            else
            {
                const a = it.align_;
                cy = it.cS + (a == GA.end ? cfree : a == GA.center ? cfree / 2
                    : a == GA.baseline && !col ? lineBase[li] - it.baseline
                    : a == GA.lastBaseline && !col ? lc - lineBelowL[li] - it.baseline : 0); // Round 2: flush to the end
            }
            it.y = lineAt + cy;
        }
        lineAt += lc + crossGap;
        if (p.wrap && li + 1 < lines)
            lineAt += contentGap(ac, crossFree, cast(int) lines, cast(int) li);
    }
    const crossTotal = lines ? lineAt - crossGap : 0;
    if (col)
    {
        long mainUsed;
        foreach (li; 0 .. lines)
        {
            long u;
            auto line = list[lineStart[li] .. lineStart[li + 1]];
            foreach (ref it; line)
                u += it.target + it.mS + it.mE;
            u += line.length > 1 ? cast(long) mainGap * (line.length - 1) : 0;
            if (u > mainUsed)
                mainUsed = u;
        }
        o.height = mainAvail >= 0 ? mainAvail : cast(int) mainUsed;
    }
    else
        o.height = innerH >= 0 ? innerH : crossTotal;
    containerBaselines(p, list, lineStart, lines, o.height, firstBaseline, lastBaseline, ctx, ctx.wantsLastBaseline);
    o.baseline = firstBaseline;
    o.last = lastBaseline;
    if (kids is null)
        return;
    foreach (ref it; list)
    {
        ref k = kids[it.kid];
        if (col)
        {
            k.x = ctx.rtl != p.wrapReverse ? innerW - it.y - it.cross : it.y; // Round 2: a column's cross start is the right in rtl
            k.y = p.columnReverse ? o.height - it.x - it.target : it.x; // Round 2: `column-reverse` mirrors the main axis
            k.w = it.cross;
            k.h = it.target;
        }
        else
        {
            k.x = p.reverse != ctx.rtl ? innerW - it.x - it.target : it.x; // Round 2: rtl reverses a row
            k.y = p.wrapReverse ? o.height - it.y - it.cross : it.y; // Round 2
            k.w = it.target;
            k.h = it.cross;
        }
        k.definiteH = true; // a flex item's sizes are definite once its line is sized (as browsers do)
    }
}

/**
Round 2: a flex container's first and last baselines (css-flexbox-1 §8.5), from its lines in physical
order (`wrap-reverse` puts the last line first): a row's first line's shared baseline (its `baseline`
group, else its `last baseline` group), else the line's physically first item's (in `row-reverse` the
last in order) first baseline; the last baseline likewise from the physically last line, preferring its
`last baseline` group. A column takes the physically first and last items (in `column-reverse` the last
and first in order). Positions are `run`'s, mirrored where `wrap-reverse` or `column-reverse` mirrors
the children.
*/
private void containerBaselines(in Flex p, scope const(FItem)[] list, scope const(size_t)[] lineStart, size_t lines,
    int H, ref int first, ref int last, scope ref LayoutCtx ctx, bool wantLast) @safe pure nothrow @nogc
{
    if (lines == 0)
        return;
    const col = p.column;
    // an item's border-box top, and its main position, as arranged
    int top(ref const FItem it) => p.wrapReverse && !col ? H - it.y - it.cross : it.y;
    int mainAt(ref const FItem it) => p.columnReverse ? H - it.x - it.target : it.x;
    int baseAt(ref const FItem it, bool lst)
        => col ? mainAt(it) + (lst ? ctx.lastBaselineOf(it.e, it.cross) : ctx.baselineOf(it.e, it.cross))
            : top(it) + (lst ? ctx.lastBaselineOf(it.e, it.target) : ctx.baselineOf(it.e, it.target));
    bool sharer(ref const FItem it, GA g) => !col && it.align_ == g && !it.aCS && !it.aCE;
    foreach (pass; 0 .. wantLast ? 2 : 1)
    {
        const lst = pass == 1;
        // the physically first (last) line
        const li = (lst != p.wrapReverse) ? lines - 1 : 0;
        auto line = list[lineStart[li] .. lineStart[li + 1]];
        int v = -1;
        foreach (k; 0 .. 2)
        {
            const g = (k == 0) == lst ? GA.lastBaseline : GA.baseline;
            foreach (ref it; line)
                if (sharer(it, g))
                {
                    v = baseAt(it, g == GA.lastBaseline);
                    break;
                }
            if (v >= 0)
                break;
        }
        if (v < 0)
        {
            // the physically first (last) item: a reversed main axis puts the last in order first
            const rev = col ? p.columnReverse : p.reverse;
            v = baseAt((lst != rev) ? line[$ - 1] : line[0], lst);
        }
        (lst ? last : first) = v;
    }
}

private int clamp(int v, int lo, int hi) @safe pure nothrow @nogc
{
    if (v > hi)
        v = hi;
    return v < lo ? lo : v;
}

private int contentOffset(Content c, int free, int lines, int unused) @safe pure nothrow @nogc
{
    if (free <= 0)
        return c == Content.center ? free / 2 : c == Content.end ? free : 0;
    switch (c)
    {
        case Content.end: return free;
        case Content.center: return free / 2;
        case Content.spaceAround: return free / (2 * lines);
        case Content.spaceEvenly: return free / (lines + 1);
        default: return 0;
    }
}

private int contentGap(Content c, int free, int lines, int li) @safe pure nothrow @nogc
{
    if (free <= 0)
        return 0;
    switch (c)
    {
        case Content.spaceBetween: return lines > 1 ? free / (lines - 1) : 0;
        case Content.spaceAround: return free / lines;
        case Content.spaceEvenly: return free / (lines + 1);
        default: return 0;
    }
}

/// §9.7: resolve the flexible lengths of one line into `target`.
private void resolveFlexible(scope FItem[] line, int avail, int gap) @safe pure nothrow @nogc
{
    const gaps = line.length > 1 ? cast(long) gap * (line.length - 1) : 0;
    long sumHypo = gaps;
    foreach (ref it; line)
        sumHypo += it.hypo + it.mS + it.mE;
    const growing = sumHypo < avail;
    // 2–3: inflexible items are frozen at their hypothetical size
    foreach (ref it; line)
    {
        it.frozen = (growing ? it.grow == 0 : it.shrink == 0) || (growing && it.base > it.hypo)
            || (!growing && it.base < it.hypo);
        it.target = it.hypo;
    }
    long space(bool initial)
    {
        long used = gaps;
        foreach (ref it; line)
            used += (it.frozen ? it.target : it.base) + it.mS + it.mE;
        return avail - used;
    }
    const initialFree = space(true);
    foreach (_; 0 .. line.length + 1)
    {
        bool any;
        long factors, scaled;
        foreach (ref it; line)
            if (!it.frozen)
            {
                any = true;
                factors += growing ? it.grow : it.shrink;
                scaled += cast(long) it.shrink * it.base;
            }
        if (!any)
            break;
        long free = space(false);
        if (factors < 100)
        {
            const lim = initialFree * factors / 100;
            if ((lim < 0 ? -lim : lim) < (free < 0 ? -free : free))
                free = lim;
        }
        // distribute exactly (cumulative shares)
        long acc, prev, total;
        foreach (ref it; line)
        {
            if (it.frozen)
                continue;
            long t = it.base;
            if (growing && factors > 0)
            {
                acc += it.grow;
                const cur = free * acc / factors;
                t += cur - prev;
                prev = cur;
            }
            else if (!growing && scaled > 0)
            {
                acc += cast(long) it.shrink * it.base;
                const cur = free * acc / scaled;
                t += cur - prev;
                prev = cur;
            }
            const c = clamp(cast(int) t, it.minM, it.maxM);
            it.x = c > t ? 1 : c < t ? -1 : 0; // the violation's sign (x is free until positioning)
            total += c - t;
            it.target = c;
        }
        // freeze: all (no violation), the min violations (positive), the max ones (negative)
        foreach (ref it; line)
        {
            if (it.frozen)
                continue;
            if (total == 0 || (total > 0 && it.x > 0) || (total < 0 && it.x < 0))
                it.frozen = true;
        }
        if (total == 0)
            break;
    }
}

// ── block flow ──────────────────────────────────────────────────────────────

/// A block container's params (CSS 2 §10: fill-available widths, stacked
/// children, adjacent sibling margins collapsing).
struct Block
{
    /// Round 2: not a formatting-context root: its first child's top margin (with no top padding or border
    /// between) and its last child's bottom one (with an auto height) collapse through it, out of its box
    bool collapseThrough;
    /// Round 3: `line-clamp` (its legacy `-webkit-line-clamp`): its height ends after its Nth line, counted
    /// through its nested blocks in order (css-overflow-4 §4.1; 0: none)
    int clamp;
    enum rawKids = true;
    enum blockContainer = true; // Round 2

    static Measured measure(in Block p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const w = c.boundedW ? c.maxW : intrinsic(p, Intrinsic.maxContent, kids, ctx);
        int base, last = -1;
        const h = flow(w, -1, ctx, null, base, p.collapseThrough, ctx.wantsLastBaseline ? &last : null, p.clamp);
        return Measured(w, h, base, last);
    }

    static int intrinsic(in Block p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        int mx;
        foreach (i; 0 .. kids.length)
        {
            const e = ctx.kid(i);
            if (ctx.floatingOf(e))
                continue;
            const css = ctx.cssOf(e);
            mx = max(mx, crossContribution(e, which, ctx) + marL(css.margin.resolved(-1)) + marR(css.margin.resolved(-1)));
        }
        return mx;
    }

    static void arrange(in Block p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        int base;
        cast(void) flow(inner.w, ctx.heightDefinite ? inner.h : -1, ctx, kids, base, p.collapseThrough, null, p.clamp);
    }
}

private int flow(int innerW, int innerH, scope ref LayoutCtx ctx, scope Child[] kids, out int baseline,
    bool through = false, scope int* lastBaseline = null, int clamp = 0) @safe pure nothrow @nogc
{
    // Round 3: a line clamp (its own, or the budget its height was asked under) runs on through its children
    // in order: each one's height is asked under the lines left, and its content ends after the child that
    // used the last one (css-overflow-4 §4.1); the children after it are laid out as they are (overflow)
    const own = ctx.lineBudget;
    const budget = clamp > 0 && (own < 0 || clamp < own) ? clamp : own;
    int left = budget, endY = -1, lastBudget = -1;
    const ins = ctx.insetOf(ctx.selfElem);
    const throughT = through && ins.t == 0, throughB = through && ins.b == 0 && ctx.heightOf(ctx.selfElem).mode == SizeMode.fit;
    const n = ctx.countOf(ctx.selfElem);
    int y;
    int prevMB;
    bool first = true;
    baseline = -1;
    Elem lastE;
    int lastY, lastW;
    foreach (i; 0 .. n)
    {
        const e = ctx.kid(i);
        if (ctx.floatingOf(e))
            continue;
        ctx.cbOf(e, innerW); // Round 2: percentage padding
        const css = ctx.cssOf(e);
        const mg = css.margin.resolved(innerW); // Round 2: percentages of the container's width
        const s = ctx.widthOf(e);
        const room = innerW - marL(mg) - marR(mg);
        int w;
        if (s.mode == SizeMode.fixed)
            w = s.value;
        else if (s.mode == SizeMode.percent)
            w = cast(int) (cast(long) innerW * s.value / 100);
        else if (css.wKey == SizeKey.minContent)
            w = ctx.minContentOf(e);
        else if (css.wKey == SizeKey.maxContent)
            w = ctx.maxContentOf(e);
        else if (css.wKey == SizeKey.fitContent)
            w = min(ctx.maxContentOf(e), max(ctx.minContentOf(e), room));
        else if (ctx.orthogonalOf(e)) // Round 2: an orthogonal child's width is its block size, laid out in
        {                            // the inline room its height (or ours) gives
            const hs0 = ctx.heightOf(e);
            const inl = hs0.mode == SizeMode.fixed ? ctx.clampOf(e, true, hs0.value, innerH)
                : hs0.mode == SizeMode.percent && innerH >= 0 ? cast(int) (cast(long) innerH * hs0.value / 100)
                : innerH >= 0 ? innerH - marT(mg) - marB(mg) : int.max;
            w = ctx.blockSizeOf(e, inl);
        }
        else
            w = room;
        w = ctx.clampOf(e, false, w, innerW);
        int x = marL(mg);
        const free = innerW - w - marL(mg) - marR(mg);
        const al = (mg.autos & Margin.L) != 0, ar = (mg.autos & Margin.R) != 0;
        if (free > 0 && (al || ar))
            x += al && ar ? free / 2 : al ? free : 0;
        const hs = ctx.heightOf(e);
        // a percentage of a definite height (else auto)
        int used; // Round 3: the lines it used of those left
        const h = hs.mode == SizeMode.fixed ? ctx.clampOf(e, true, hs.value, innerH)
            : hs.mode == SizeMode.percent && innerH >= 0 ? ctx.clampOf(e, true, cast(int) (cast(long) innerH * hs.value / 100), innerH)
            : left > 0 ? ctx.heightForBudget(e, w, left, used) : ctx.heightForOf(e, w);
        if (kids !is null)
            kids[i].definiteH = hs.mode == SizeMode.fixed || (hs.mode == SizeMode.percent && innerH >= 0);
        const before = left;
        if (kids !is null && left > 0)
            ctx.handBudget(i, left); // (its own arrange ends at the clamp line too)
        left -= used;
        // collapse with the previous sibling's bottom margin
        const mt = marT(mg);
        if (!first)
        {
            const collapsed = collapse(prevMB, mt);
            y += collapsed - prevMB;
        }
        else if (!throughT)
            y += mt;
        if (baseline < 0)
            baseline = y + ctx.baselineOf(e, w);
        if (lastBaseline !is null && before != 0) // Round 2: the last in-flow child's last baseline (css-align-3 §9.1), asked once below
        {                                         // (Round 3: under a clamp, the child holding the clamp line's)
            lastE = e;
            lastY = y;
            lastW = w;
            lastBudget = before;
        }
        if (kids !is null)
        {
            kids[i].x = ctx.rtl ? innerW - x - w : x; // Round 2: rtl mirrors a block's children
            kids[i].y = y;
            kids[i].w = w;
            kids[i].h = h;
        }
        if (before > 0 && left == 0 && endY < 0)
            endY = y + h;
        y += h + marB(mg);
        prevMB = marB(mg);
        first = false;
    }
    if (budget >= 0)
        ctx.linesUsed(budget - (left > 0 ? left : 0));
    if (lastBaseline !is null && lastE.n != uint.max)
        *lastBaseline = lastY + ctx.lastBaselineBudget(lastE, lastW, lastBudget);
    if (endY >= 0)
        return endY;
    return throughB && !first ? y - prevMB : y;
}

/// Two adjoining margins collapse (CSS 2 §8.3.1): the largest positive plus the most negative.
private int collapse(int a, int b) @safe pure nothrow @nogc
{
    const pos = max(max(a, b), 0), neg = min(min(a, b), 0);
    return pos + neg;
}
