/**
Round 2: line boxes of atoms and Ahem text (css-inline-3, CSS 2 §10.8), as a custom layout.

A `Lines` box is an inline formatting context reduced to what the CSS Grid corpora need: its content is
a sequence of pieces, each a word of Ahem glyphs (each glyph one advance square), an atomic inline-level
child (an `inline-block`, `inline-grid` or `inline-flex` box, laid out by its own layout) or a forced
break (`<br>`, a child of no size). A collapsible space may precede a piece; every piece boundary is a
soft wrap opportunity (spaces, U+200B, and either side of an atom, which line breaking treats as an
ideograph). Lines fill greedily; a space at a line's start is dropped and one at its end hangs.

Each line box holds the strut (the box's own font: `ascent`/`descent` around the baseline, `lineH` with
half the leading above, CSS 2 §10.8.1) and its atoms, each at `vertical-align: baseline` shifted by its
`shift` (a `<length>`: positive raises). An atom's baseline is its own (an `inline-block`'s last, the
others' first, css-inline-3 §4.1) or, without one, its margin box's line-under edge (CSS 2 §10.8.1); with
a central dominant baseline (a vertical writing mode with `text-orientation: mixed`) the strut's em box
and a synthesised atom baseline are centred instead (css-inline-3 §3). Text shares the strut's font, so
it adds nothing to a line's height. The box's height is the sum of its lines'; its first and last
baselines are its first and last lines' (with `clamp`, css-overflow-4 `line-clamp`, the clamp line's
and the height through it).

The layout runs logically (the core transposes a vertical writing mode); the line-over side is the block
start except in `vertical-lr`, where the lines are mirrored within themselves. Not covered (the owner's
scope, 2026-11-30): non-atomic inline boxes, other `vertical-align` values, `text-align`, bidi
reordering (rtl places pieces from the right in logical order), fonts other than the strut's.
*/
module lines;

import uicore;
import flexbox : marL, marR, marT, marB, crossContribution;

@safe pure nothrow @nogc:

/// One piece of a line's content.
struct Piece
{
    enum Kind : ubyte { word, atom, br }
    Kind kind;
    bool space;    /// a collapsible space precedes it
    bool lastBase; /// an atom aligned by its last baseline (`inline-block`), else its first
    int n;         /// a word's glyph count; an atom's or a break's child index
    int shift;     /// an atom's `vertical-align` length (layout units; positive raises)
}

/// The params of an inline formatting context (layout units).
struct Lines
{
    immutable(Piece)[] pieces;
    int glyph;            /// a glyph's advance (Ahem: the font size)
    int space;            /// a collapsible space's advance
    int ascent, descent;  /// the strut's font metrics, from the baseline
    int lineH = -1;       /// the used `line-height` (−1: `normal`, the ascent plus the descent)
    int clamp;            /// `line-clamp`: the lines that count for the height and the last baseline (0: all)

    enum rawKids = true;
    enum blockContainer = true;

    static Measured measure(in Lines p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const w = c.boundedW ? c.maxW : intrinsic(p, Intrinsic.maxContent, kids, ctx);
        // Round 3: under a line budget (`LayoutCtx.lineBudget`) the clamp is the smaller of its own and the budget
        const b = ctx.lineBudget;
        if (b == 0)
        {
            ctx.linesUsed(0);
            return Measured(w, 0, -1, -1);
        }
        const clamp = b > 0 && (p.clamp <= 0 || b < p.clamp) ? b : p.clamp;
        LineOut o;
        run(p, w, ctx, null, o, clamp);
        ctx.linesUsed(clamp > 0 && o.count > clamp ? clamp : o.count);
        return Measured(w, o.height, o.first, o.last);
    }

    static int intrinsic(in Lines p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        long line, mx;
        bool content;
        foreach (ref q; p.pieces)
        {
            if (q.kind == Piece.Kind.br)
            {
                line = 0;
                content = false;
                continue;
            }
            const w = q.kind == Piece.Kind.word ? cast(long) q.n * p.glyph : atomContribution(ctx.kid(q.n), which, ctx);
            if (which == Intrinsic.minContent)
                line = w; // every piece boundary is a break opportunity
            else
            {
                line += (q.space && content ? p.space : 0) + w;
                content = true;
            }
            if (line > mx)
                mx = line;
        }
        return mx > int.max ? int.max : cast(int) mx;
    }

    static void arrange(in Lines p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        LineOut o;
        run(p, inner.w, ctx, kids, o, p.clamp);
        ctx.setResult(o.count); // the line count (the oracle's `lines`)
    }
}

/// What a run of the line layout found.
struct LineOut
{
    int height, first = -1, last = -1, count;
}

private int min(int a, int b) => a < b ? a : b;
private int max(int a, int b) => a > b ? a : b;

/// An atom's inline-axis margin-box contribution for `which`.
private int atomContribution(Elem e, Intrinsic which, scope ref LayoutCtx ctx)
{
    const mg = ctx.cssOf(e).margin.resolved(-1);
    return crossContribution(e, which, ctx) + marL(mg) + marR(mg);
}

/// An atom's border-box width in a line of `room`: fixed, a percentage of it, a keyword, else
/// shrink-to-fit (CSS 2 §10.3.9), clamped.
private int atomWidth(Elem e, int room, scope ref LayoutCtx ctx)
{
    ctx.cbOf(e, room);
    const css = ctx.cssOf(e);
    const mg = css.margin.resolved(room);
    const s = ctx.widthOf(e);
    const avail = room - marL(mg) - marR(mg);
    int w;
    if (s.mode == SizeMode.fixed)
        w = s.value;
    else if (s.mode == SizeMode.percent)
        w = cast(int) (cast(long) room * s.value / 100);
    else if (css.wKey == SizeKey.minContent)
        w = ctx.minContentOf(e);
    else if (css.wKey == SizeKey.maxContent)
        w = ctx.maxContentOf(e);
    else
        w = min(ctx.maxContentOf(e), max(ctx.minContentOf(e), avail));
    return ctx.clampOf(e, false, w, room);
}

/// A line's atom, measured.
private struct Atom
{
    int w, h;      // border box
    int mS, mE, mT, mB; // margins: inline start/end, block (over/under: logical top/bottom)
    int base;      // its baseline from its margin box's line-over edge
}

/// Lays the pieces out in lines `room` wide; with `kids`, places the atoms and breaks.
private void run(in Lines p, int room, scope ref LayoutCtx ctx, scope Child[] kids, out LineOut o, int clamp)
{
    const env = ctx.selfEnv();
    const flip = env.vertical && !env.vrl; // vertical-lr: the line-over side is the block end
    const central = env.central;
    const rtl = ctx.rtl;
    const n = p.pieces.length;
    auto at = ctx.alloc!int(n);   // each piece's inline start (its margin box's), from the line start
    auto atoms = ctx.alloc!Atom(n);
    // the strut, around the baseline (over is negative): its font's metrics, then half the leading
    const a0 = central ? (p.ascent + p.descent) / 2 : p.ascent;
    const d0 = p.ascent + p.descent - a0;
    const lh = p.lineH >= 0 ? p.lineH : p.ascent + p.descent;
    const lead = lh - a0 - d0;
    const halfLead = lead / 2; // (truncated, as Blink divides a LayoutUnit)
    const strutTop = -(a0 + halfLead), strutBottom = strutTop + lh;
    // each atom's size and baseline (its width depends only on the room)
    foreach (i, ref q; p.pieces)
    {
        if (q.kind != Piece.Kind.atom)
            continue;
        const e = ctx.kid(q.n);
        ref A = atoms[i];
        A.w = atomWidth(e, room, ctx);
        const mg = ctx.cssOf(e).margin.resolved(room);
        A.mS = rtl ? marR(mg) : marL(mg);
        A.mE = rtl ? marL(mg) : marR(mg);
        A.mT = flip ? marB(mg) : marT(mg); // (logical top: block start; line-over in o coordinates)
        A.mB = flip ? marT(mg) : marB(mg);
        const hs = ctx.heightOf(e);
        A.h = hs.mode == SizeMode.fixed ? ctx.clampOf(e, true, hs.value) : ctx.heightForOf(e, A.w);
        // its baseline, from its border box's block start, then from its margin box's line-over edge
        int b;
        if (!ctx.ownBaselineOf(e))
            b = -1;
        else
        {
            b = q.lastBase ? ctx.lastBaselineOf(e, A.w) : ctx.baselineOf(e, A.w);
            if (flip && b >= 0)
                b = A.h - b;
        }
        if (b < 0) // synthesised: the margin box's line-under edge, or its centre (a central baseline)
            A.base = central ? (A.h + A.mT + A.mB) / 2 : A.h + A.mT + A.mB;
        else
            A.base = A.mT + b;
    }
    int y; // the next line's block start
    size_t start;
    int x;
    bool content;
    int count;
    void flush(size_t s, size_t e, int brAt)
    {
        int top = strutTop, bottom = strutBottom;
        foreach (i; s .. e)
            if (p.pieces[i].kind == Piece.Kind.atom)
            {
                const t = -atoms[i].base - p.pieces[i].shift;
                top = min(top, t);
                bottom = max(bottom, t + atoms[i].h + atoms[i].mT + atoms[i].mB);
            }
        const h = bottom - top, base = -top; // the baseline, from the line-over edge
        if (kids !is null)
            foreach (i; s .. e)
            {
                const q = p.pieces[i];
                if (q.kind == Piece.Kind.atom)
                {
                    const A = atoms[i];
                    const o0 = base - A.base - q.shift + A.mT; // its border box's over edge
                    const st = at[i] + A.mS;
                    ref k = kids[q.n];
                    k.x = rtl ? room - st - A.w : st;
                    k.y = y + (flip ? h - o0 - A.h : o0);
                    k.w = A.w;
                    k.h = A.h;
                }
                else if (q.kind == Piece.Kind.br) // no size: the strut's content area, at the line's end
                {
                    const o0 = base - a0;
                    ref k = kids[q.n];
                    k.x = rtl ? room - brAt : brAt;
                    k.y = y + (flip ? h - o0 - (a0 + d0) : o0);
                    k.w = 0;
                    k.h = a0 + d0;
                }
            }
        const bl = y + (flip ? h - base : base);
        if (o.first < 0)
            o.first = bl;
        if (clamp <= 0 || count < clamp)
        {
            o.last = bl;
            o.height = y + h;
        }
        y += h;
        count++;
    }
    foreach (i, ref q; p.pieces)
    {
        if (q.kind == Piece.Kind.br)
        {
            at[i] = x;
            flush(start, i + 1, x);
            start = i + 1;
            x = 0;
            content = false;
            continue;
        }
        const w = q.kind == Piece.Kind.word ? q.n * p.glyph : atoms[i].w + atoms[i].mS + atoms[i].mE;
        int sp = q.space && content ? p.space : 0;
        if (content && x + sp + w > room)
        {
            flush(start, i, x);
            start = i;
            x = 0;
            sp = 0;
        }
        at[i] = x + sp;
        x += sp + w;
        content = true;
    }
    if (content)
        flush(start, n, x);
    o.count = count;
}
