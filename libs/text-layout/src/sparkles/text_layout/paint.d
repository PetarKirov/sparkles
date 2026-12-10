/**
What a painter draws for a line: its runs in visual order, each a slice of
the prepared text in one face at one bidi level, at an x offset from the
line's left edge.

Runs come out reordered by UAX #9 rules L1 and L2 over the line's pieces:
white space at the line's end takes the paragraph level, and every maximal
sequence at or above each odd level from the highest down is reversed. A
right-to-left run is drawn shaped right-to-left in `[x, x + width)`.
Pretext leaves this to the browser; a painter here gets it ready to draw.

With a `justify` width, the line's inner spaces stretch alike to fill it (CSS
`text-align: justify`), or shrink to it when the line is wider (as an
optimal break may set it), each by its share of their width, except on a
line that ends at a forced break.
*/
module sparkles.text_layout.paint;

import sparkles.base.buffer : UniqueBuffer;

import sparkles.text_layout.layout : LineRange;
import sparkles.text_layout.prepare : noFace, Piece, Prepared, SegmentKind;

/// One drawable run of a line.
struct LineRun
{
    /// The bytes to draw (empty for an object or a hyphen's place-holder).
    const(char)[] text;
    /// The item the run belongs to.
    size_t item;
    /// Position in the item font's stack; `noFace` for an object.
    ubyte face;
    /// UAX #9 level: odd is right-to-left.
    ubyte level;
    /// Left edge from the line's left edge, and advance, in pixels.
    float x = 0, width = 0;
    /// An inline object (draw the item's box at `x`).
    bool box;
    /// The hyphen a soft-hyphen break shows (its text is "-").
    bool hyphen;
    /// The run starts its item's part of this line: draw the item's leading padding before it.
    bool itemStart;
    /// The run ends its item's part of this line.
    bool itemEnd;

    /// Whether the run reads right to left.
    bool rtl() const @safe pure nothrow @nogc => (level & 1) != 0;
}

/// Options for `lineRuns`.
struct PaintOptions
{
    /// Stretch (or shrink) inner spaces so the line is this wide; NaN for none.
    float justify = float.nan;
    /// Keep runs of white space (e.g. to draw selection or debug overlays).
    bool keepSpaces;
}

/**
Calls `onRun(run)` for each run of `line` in visual order, left to right.
Returns the line's visual width (with justification applied).
*/
float lineRuns(alias onRun)(return ref const Prepared p, in LineRange line, in PaintOptions options = PaintOptions.init)
{
    static struct Span
    {
        uint segment;
        uint fromCluster, toCluster;
        uint piece;
        ubyte level;
        bool space;
        float width;
    }
    UniqueBuffer!(Span, 32) spans;

    // 1. The line's pieces, clipped to its cursors, in logical order.
    const last = line.end.cluster ? line.end.segment : line.end.segment - 1;
    size_t innerSpaces;
    foreach (s; line.start.segment .. (line.end.cluster ? line.end.segment + 1 : line.end.segment))
    {
        const kind = p.kinds[s];
        if (kind == SegmentKind.hardBreak || kind == SegmentKind.softHyphen || kind == SegmentKind.zeroWidthBreak)
            continue;
        const c0 = s == line.start.segment ? line.start.cluster : 0;
        const c1 = s == line.end.segment ? line.end.cluster : p.clusterCount(s);
        const space = kind == SegmentKind.space || kind == SegmentKind.preservedSpace || kind == SegmentKind.tab;
        const np = p.pieceCount(s);
        foreach (k; 0 .. np)
        {
            const pc = p.piece(s, k);
            const pEnd = k + 1 < np ? p.piece(s, k + 1).firstCluster : p.clusterCount(s);
            const a = pc.firstCluster > c0 ? pc.firstCluster : c0;
            const b = pEnd < c1 ? pEnd : c1;
            if (a >= b && !(space || kind == SegmentKind.box))
                continue;
            float w;
            if (kind == SegmentKind.tab)
                w = 0; // placed below, by stop
            else if (a == pc.firstCluster && b == pEnd)
                w = pc.width;
            else
                w = p.clusterPrefix(s, b) - p.clusterPrefix(s, a);
            spans ~= Span(s, a, b, cast(uint) k, pc.level, space, w);
        }
    }
    // Trailing white space hangs: drop it, unless kept.
    size_t count = spans.length;
    while (count && spans[count - 1].space)
        --count;
    foreach (ref sp; spans[0 .. count])
        if (sp.space && p.kinds[sp.segment] != SegmentKind.tab)
            ++innerSpaces;

    // Tabs advance to stops, in logical order.
    {
        float x = 0;
        size_t lastItem = size_t.max;
        foreach (ref sp; spans[0 .. count])
        {
            const kind = p.kinds[sp.segment];
            if (kind == SegmentKind.tab)
            {
                const stop = p.tabStop;
                const next = stop > 0 ? (cast(int) ((x + 1.0f / 128) / stop) + 1) * stop : x;
                sp.width = next - x;
            }
            if (!sp.space)
            {
                const item = p.itemOf(sp.segment);
                if (item != lastItem)
                    x += p.itemInfo[item].extraWidth;
                lastItem = item;
            }
            x += sp.width;
        }
    }

    // 2. L1: what remains at the end at the paragraph level; L2: reverse.
    const base = p.baseLevel;
    {
        size_t k = count;
        while (k && spans[k - 1].space)
            spans[--k].level = base;
    }
    ubyte highest = base, lowestOdd = ubyte.max;
    foreach (ref sp; spans[0 .. count])
    {
        if (sp.level > highest)
            highest = sp.level;
        if ((sp.level & 1) && sp.level < lowestOdd)
            lowestOdd = sp.level;
    }
    UniqueBuffer!(uint, 32) order;
    foreach (i; 0 .. count)
        order ~= cast(uint) i;
    if (p.hasBidi && lowestOdd != ubyte.max)
    {
        for (int level = highest; level >= lowestOdd; --level)
        {
            size_t i;
            while (i < count)
            {
                if (spans[order[i]].level < level)
                {
                    ++i;
                    continue;
                }
                size_t j = i;
                while (j < count && spans[order[j]].level >= level)
                    ++j;
                // reverse order[i .. j]
                for (size_t a = i, b = j - 1; a < b; ++a, --b)
                {
                    const t = order[a];
                    order[a] = order[b];
                    order[b] = t;
                }
                i = j;
            }
        }
    }

    // 3. Positions, left to right, with padding per item run and justification.
    // Inner spaces stretch alike; they shrink each by its share of their
    // width, so none goes past zero and the pen never moves back.
    float stretch = 0, shrink = 0;
    if (options.justify == options.justify && !line.forced && innerSpaces)
    {
        float spaceWidth = 0;
        foreach (ref sp; spans[0 .. count])
            if (sp.space && p.kinds[sp.segment] != SegmentKind.tab)
                spaceWidth += sp.width;
        const room = options.justify - line.width;
        if (room >= 0)
            stretch = room / innerSpaces;
        else if (spaceWidth > 0)
            shrink = room > -spaceWidth ? -room / spaceWidth : 1;
    }
    float x = 0;
    foreach (vi; 0 .. count)
    {
        const sp = spans[order[vi]];
        const item = p.itemOf(sp.segment);
        const prevItem = vi ? p.itemOf(spans[order[vi - 1]].segment) : size_t.max;
        const nextItem = vi + 1 < count ? p.itemOf(spans[order[vi + 1]].segment) : size_t.max;
        const extra = p.itemInfo[item].extraWidth;
        if (sp.space)
        {
            const kind = p.kinds[sp.segment];
            const w = kind == SegmentKind.tab ? sp.width : sp.width + stretch - sp.width * shrink;
            if (options.keepSpaces)
                onRun(LineRun(p.text[p.piece(sp.segment, sp.piece).start .. p.piece(sp.segment, sp.piece).end], item,
                    noFace, sp.level,
                    x, w, false, false, false, false));
            x += w;
            continue;
        }
        const starts = item != prevItem;
        const ends = item != nextItem;
        if (starts)
            x += extra / 2;
        const box = p.kinds[sp.segment] == SegmentKind.box;
        const from = p.clusterStart(sp.segment, sp.fromCluster);
        const to = p.clusterStart(sp.segment, sp.toCluster);
        const pc = p.piece(sp.segment, sp.piece);
        const a = from > pc.start ? from : pc.start;
        const b = to < pc.end ? to : pc.end;
        onRun(LineRun(box ? null : p.text[a .. b > a ? b : a], item, pc.face, sp.level, x, sp.width, box, false,
            starts, ends));
        x += sp.width;
        if (ends)
            x += extra / 2;
    }
    if (line.hyphenated)
    {
        const item = p.itemOf(line.end.segment - 1);
        const w = p.itemInfo[item].hyphenWidth;
        onRun(LineRun("-", item, 0, base, base & 1 ? 0 : x, w, false, true, false, false));
        x += w;
    }
    return x;
}

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.layout : Cursor, nextLine;
    import sparkles.text_layout.prepare : InlineItem, prepare, prepareInline;
}

@("text_layout.paint.ltrRuns")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "ab cd ef", f).hasValue);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line));
    float[3] xs;
    size_t n;
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line);
    assert(n == 3 && xs == [0f, 15, 30] && w == 40);
    // Justified to 60, the one inner space takes the 35 px left over.
    LineRange wrapped;
    assert(nextLine(p, 30, Cursor.init, wrapped)); // "ab cd"
    n = 0;
    lineRuns!((LineRun r) { xs[n++] = r.x; })(p, wrapped, PaintOptions(60));
    assert(n == 2 && xs[0 .. 2] == [0f, 50]);
}

@("text_layout.paint.bidiOrder")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "ab אב גד cd", f).hasValue);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line));
    // The Hebrew words swap places; the Latin ones keep theirs.
    static immutable string[4] expected = ["ab", "גד", "אב", "cd"];
    float[4] xs;
    size_t n;
    bool same = true;
    lineRuns!((LineRun r) { same &= r.text == expected[n]; xs[n++] = r.x; })(p, line);
    assert(n == 4 && same);
    assert(xs == [0f, 15, 30, 45]);
}

@("text_layout.paint.inlinePadding")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[3] items = [InlineItem.of("ab ", f), InlineItem.of("chip", f, true, 10), InlineItem.of(" cd", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line));
    float[3] xs;
    size_t n;
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line);
    assert(xs == [0f, 20, 50] && w == line.width);
}

// Shrinking spaces of different sizes takes from each in proportion to its
// width: none goes negative, and the pen never moves backwards.
@("text_layout.paint.lineRuns.justifyShrinksInProportion")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font small;
    fixedSetup(e, small, 2); // 1 px per scalar
    const big = Font(small.stack, 10); // 5 px per scalar
    Prepared p;
    InlineItem[2] items = [InlineItem.of("a ", small), InlineItem.of("b c d", big)];
    assert(prepareInline(e, p, items[]).hasValue);
    LineRange line;
    assert(nextLine(p, 17, Cursor.init, line) && line.width == 17); // "a b c"
    float[3] xs;
    size_t n;
    // 3 px of the 6 px of space taken: half of each space.
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(14));
    assert(n == 3 && xs == [0f, 1.5f, 9] && w == 14);
    // All of it: the spaces close up, none past zero.
    n = 0;
    const tight = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(11));
    assert(n == 3 && xs == [0f, 1, 6] && tight == 11);
}
