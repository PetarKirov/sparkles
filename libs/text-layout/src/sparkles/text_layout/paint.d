/**
What a painter draws for a line: its runs in visual order, each a slice of
the prepared text in one face at one bidi level, at an x offset from the
line's left edge.

Runs come out reordered by UAX #9 rules L1 and L2 over the line's pieces:
white space at the line's end takes the level of its bidi paragraph (in
`pre-wrap`, each newline starts one), and every maximal
sequence at or above each odd level from the highest down is reversed. A
soft-hyphen break's hyphen takes part at the level of the text it breaks.
A right-to-left run is drawn shaped right-to-left in `[x, x + width)`.
Pretext leaves this to the browser; a painter here gets it ready to draw.

Positions add up to the width $(REF nextLine, sparkles,text_layout,layout)
reports: an item's padding opens before its first visible run on the line
and closes after its last, and `pre-wrap` white space at a line's end takes
the room layout counted for it.

With a `justify` width, the line's inner spaces stretch to fill it (CSS
`text-align: justify`), or shrink to it when the line is wider (as an
optimal break may set it), each by its share of their width (as
$(REF OptimalBreaker, sparkles,text_layout,justify) stretches and shrinks
them), except on a line that ends at a forced break. A space shrinks by at
most `spaceShrink` of its width, the breaker's limit: a line that cannot
shrink into `justify` within it is drawn at its natural width, as the
breaker sets such a line overfull.
*/
module sparkles.text_layout.paint;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.text.unicode_tables : BidiClass, bidiClass;
import sparkles.base.text.utf : decodeToken, UtfMode;

import sparkles.text_layout.layout : LineRange;
import sparkles.text_layout.prepare : noFace, Piece, Prepared, SegmentFlag, SegmentKind;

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
    /// The run starts `paddedItem`'s part of this line: draw that item's
    /// leading padding before it.
    bool itemStart;
    /// The run ends `paddedItem`'s part of this line.
    bool itemEnd;
    /**
    The item whose padding (and decoration) the run sits in, which
    `itemStart` and `itemEnd` open and close: `item`, except for a
    soft-hyphen break's hyphen, drawn in its own item's font but inside the
    padding of the text it follows, as layout charges it.
    */
    size_t paddedItem;
    /// Where the run's source starts in the prepared text: `text`'s offset,
    /// and for a hyphen the end of the soft hyphen it stands for.
    uint start;

    /// Whether the run reads right to left.
    bool rtl() const scope @safe pure nothrow @nogc => (level & 1) != 0;
}

/// Options for `lineRuns`.
struct PaintOptions
{
    /// Stretch (or shrink) inner spaces so the line is this wide; NaN for none.
    float justify = float.nan;
    /// How far a space may shrink, as a fraction of its width: the
    /// breaker's `JustifyOptions.spaceShrink`, ⅓ by default. A line that
    /// cannot shrink to `justify` within it keeps its natural width.
    float spaceShrink = 1.0f / 3;
    /// Report runs of white space too (e.g. to draw selection or debug
    /// overlays): inner spaces and tabs, and the `pre-wrap` white space a
    /// line's width counts at its end, never spaces that hang.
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
        bool hyphen; // the hyphen a soft-hyphen break shows
    }
    UniqueBuffer!(Span, 32) spans;

    // 1. The line's pieces, clipped to its cursors, in logical order.
    foreach (s; line.start.segment .. (line.end.cluster ? line.end.segment + 1 : line.end.segment))
    {
        const kind = p.kinds[s];
        if (kind == SegmentKind.hardBreak || kind == SegmentKind.softHyphen || kind == SegmentKind.zeroWidthBreak)
            continue;
        const c0 = s == line.start.segment ? line.start.cluster : 0;
        const c1 = s == line.end.segment ? line.end.cluster : p.clusterCount(s);
        const space = kind == SegmentKind.space || kind == SegmentKind.preservedSpace || kind == SegmentKind.tab;
        const np = p.pieceCount(s);
        // From the piece that holds the line's first cluster of it, to the
        // last: a long word may have as many pieces as letters.
        size_t k0 = 0;
        for (size_t past = np; kind == SegmentKind.text && k0 + 1 < past;)
        {
            const mid = (k0 + past) / 2;
            if (p.piece(s, mid).firstCluster <= c0)
                k0 = mid;
            else
                past = mid;
        }
        foreach (k; k0 .. np)
        {
            const pc = p.piece(s, k);
            if (kind == SegmentKind.text && pc.firstCluster >= c1)
                break;
            const pEnd = k + 1 < np ? p.piece(s, k + 1).firstCluster : p.clusterCount(s);
            const a = pc.firstCluster > c0 ? pc.firstCluster : c0;
            const b = pEnd < c1 ? pEnd : c1;
            if (a >= b && !(space || kind == SegmentKind.box))
                continue;
            if (kind == SegmentKind.text)
            {
                // A piece measured in several shaping calls is drawn as a
                // run per call, cut where measurement's calls ended, so each
                // run a painter shapes alone is what was measured.
                uint seam = p.nextShapingSeam(s, a, b);
                if (seam < b)
                {
                    for (uint x0 = a; x0 < b; seam = p.nextShapingSeam(s, seam, b))
                    {
                        spans ~= Span(s, x0, seam, cast(uint) k, pc.level, false,
                            p.clusterPrefix(s, seam) - p.clusterPrefix(s, x0));
                        x0 = seam;
                    }
                    continue;
                }
            }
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
    // White space after the last visible span: collapsible spaces hang, and
    // count for nothing, as in layout; pre-wrap spaces, tabs and hanging
    // space separators (U+3000) count as far as layout counts them (trimmed
    // below), except before a hyphen, whose line ends at its content. The
    // padding of an item a hanging separator opens counts, before a hyphen
    // too, and so does all before it: only the separator's glyph hangs.
    size_t count = spans.length;
    while (count && (spans[count - 1].space || p.flags[spans[count - 1].segment] & SegmentFlag.hangs))
        --count;
    size_t total = count;
    size_t padded; // past the last such separator, or 0
    {
        size_t opened = count ? p.itemOf(spans[count - 1].segment) : size_t.max;
        foreach (k; count .. spans.length)
            if (!spans[k].space && p.itemOf(spans[k].segment) != opened)
            {
                opened = p.itemOf(spans[k].segment);
                if (p.itemInfo[opened].extraWidth != 0)
                    total = padded = k + 1;
            }
    }
    if (!line.hyphenated)
        while (total < spans.length && p.kinds[spans[total].segment] != SegmentKind.space)
            ++total;
    spans.length = total;
    size_t innerSpaces;
    foreach (ref sp; spans[0 .. count])
        if (sp.space && p.kinds[sp.segment] != SegmentKind.tab)
            ++innerSpaces;

    // Tabs advance to stops, in logical order; what trails takes no more
    // than the room layout gave it.
    {
        float x = 0;
        size_t lastItem = size_t.max;
        foreach (i, ref sp; spans[0 .. total])
        {
            if (i == count && total > count)
            {
                // Layout's width past the content is the room the trailing
                // white space takes (a hyphen's aside).
                float room = line.width - x
                    - (line.hyphenated ? p.itemInfo[p.itemOf(line.end.segment - 1)].hyphenWidth : 0);
                foreach (k, ref t; spans[count .. total])
                {
                    // A space separator (U+3000) there hangs, but the padding
                    // of an item it opens does not: layout counts it.
                    if (!t.space)
                    {
                        const item = p.itemOf(t.segment);
                        if (item != lastItem)
                        {
                            const extra = p.itemInfo[item].extraWidth;
                            x += extra;
                            room -= extra;
                        }
                        lastItem = item;
                    }
                    if (p.kinds[t.segment] == SegmentKind.tab)
                    {
                        t.width = p.tabEnd(x) - x;
                    }
                    // Toward the room, never past it nor past zero: white
                    // space narrowed past zero (letter spacing tighter than a
                    // space) moves the pen back only as far as layout
                    // counted it, and hangs (takes nothing) where it did not.
                    // Before a padded separator, layout counts it whole.
                    if (count + k + 1 >= padded)
                        t.width = t.width >= 0 ? (t.width < room ? t.width : room > 0 ? room : 0)
                            : (t.width > room ? t.width : room < 0 ? room : 0);
                    room -= t.width;
                    x += t.width;
                }
                break;
            }
            const kind = p.kinds[sp.segment];
            if (kind == SegmentKind.tab)
            {
                sp.width = p.tabEnd(x) - x;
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

    // A soft-hyphen break's hyphen: the line's last span logically, at the
    // level of the text it breaks, so reordering puts it beside that text.
    const base = p.baseLevelAt(line.start.segment);
    if (line.hyphenated)
    {
        const shy = line.end.segment - 1;
        spans ~= Span(shy, 0, 0, 0, count ? spans[count - 1].level : base, false,
            p.itemInfo[p.itemOf(shy)].hyphenWidth, true);
    }

    // 2. L1: a segment separator (a tab) and a paragraph separator take the
    // paragraph's level, and so does the white space before one and at the
    // line's end (with isolates and removed formatting characters); a text
    // span holding both kinds is split where its levels part. L2: reverse.
    {
        // Text span `i`, from its end back, `reset` holding while what
        // follows is such white space: returns how many spans it added.
        size_t resetText(size_t i, ref bool reset)
        {
            const sp = spans[i];
            const s = sp.segment;
            if (sp.fromCluster >= sp.toCluster)
                return 0;
            if (!reset)
            {
                // Separators are ASCII controls, U+0085 and U+2029.
                bool candidate;
                foreach (b; p.text[p.clusterStart(s, sp.fromCluster) .. p.clusterStart(s, sp.toCluster)])
                    candidate |= b < 0x20 || b == 0xC2 || b == 0xE2;
                if (!candidate)
                    return 0;
            }
            // Runs of clusters at one level, last first: (first cluster, to base).
            UniqueBuffer!(uint, 8) cuts;
            UniqueBuffer!(bool, 8) based;
            for (uint k = sp.toCluster; k-- > sp.fromCluster;)
            {
                bool white = true, separator;
                const(char)[] cluster = p.text[p.clusterStart(s, k) .. p.clusterStart(s, k + 1)];
                while (cluster.length)
                {
                    const d = decodeToken(cluster, UtfMode.replacement);
                    const c = d.token.scalar;
                    const bc = c == ' ' ? BidiClass.WS : bidiClass(c);
                    separator |= bc == BidiClass.S || bc == BidiClass.B;
                    white &= bc == BidiClass.WS || bc == BidiClass.BN || bc == BidiClass.FSI
                        || bc == BidiClass.LRI || bc == BidiClass.RLI || bc == BidiClass.PDI
                        || bc == BidiClass.LRE || bc == BidiClass.RLE || bc == BidiClass.LRO
                        || bc == BidiClass.RLO || bc == BidiClass.PDF;
                    cluster = cluster[d.result.consumed ? d.result.consumed : 1 .. $];
                }
                if (separator)
                    reset = true;
                else if (!white)
                    reset = false;
                const toBase = reset;
                if (!based.length || based[$ - 1] != toBase)
                {
                    cuts ~= k;
                    based ~= toBase;
                }
                else
                    cuts[$ - 1] = k;
            }
            // A span already at the paragraph's level keeps it whole: cut,
            // its parts would be drawn as runs of their own, each shaped
            // apart from the other, where measurement shaped them together.
            if (sp.level == base)
                return 0;
            if (based.length == 1)
            {
                if (based[0])
                    spans[i].level = base;
                return 0;
            }
            // Split, in logical order: the last part keeps what the others
            // leave of the span's width.
            const parts = based.length, add = parts - 1;
            spans.length = spans.length + add;
            for (size_t j = spans.length - 1; j > i + add; --j)
                spans[j] = spans[j - add];
            float left = sp.width;
            foreach (q; 0 .. parts)
            {
                const r = parts - 1 - q;
                const a = cuts[r], b = r ? cuts[r - 1] : sp.toCluster;
                Span part = sp;
                part.fromCluster = a;
                part.toCluster = b;
                part.level = based[r] ? base : sp.level;
                part.width = q + 1 < parts ? p.clusterPrefix(s, b) - p.clusterPrefix(s, a) : left;
                left -= part.width;
                spans[i + q] = part;
            }
            return add;
        }

        bool reset = !line.hyphenated;
        for (size_t i = total; i-- > 0;)
        {
            const kind = p.kinds[spans[i].segment];
            if (kind == SegmentKind.tab)
            {
                spans[i].level = base;
                reset = true;
            }
            else if (spans[i].space)
            {
                if (reset)
                    spans[i].level = base;
            }
            // Not in a paragraph prepared without resolving bidi: its pieces
            // are all at level 0, measured whole, and a cut here would draw a
            // run of a piece apart from the rest of it.
            else if (kind == SegmentKind.text && p.hasBidi && p.options.resolveBidi)
            {
                const added = resetText(i, reset);
                count += added; // a text span is before `count`
                total += added;
            }
            else
                reset = false;
        }
    }
    const n = spans.length;
    ubyte highest = base, lowestOdd = ubyte.max;
    foreach (ref sp; spans[0 .. n])
    {
        if (sp.level > highest)
            highest = sp.level;
        if ((sp.level & 1) && sp.level < lowestOdd)
            lowestOdd = sp.level;
    }
    UniqueBuffer!(uint, 32) order;
    foreach (i; 0 .. n)
        order ~= cast(uint) i;
    if (p.hasBidi && lowestOdd != ubyte.max)
    {
        for (int level = highest; level >= lowestOdd; --level)
        {
            size_t i;
            while (i < n)
            {
                if (spans[order[i]].level < level)
                {
                    ++i;
                    continue;
                }
                size_t j = i;
                while (j < n && spans[order[j]].level >= level)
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
    // Inner spaces stretch and shrink each by its share of their width, as
    // the optimal breaker's glue does (alike, when none has width), so none
    // goes past zero and the pen never moves back.
    float stretch = 0, grow = 0, shrink = 0;
    if (options.justify == options.justify && !line.forced && innerSpaces)
    {
        float spaceWidth = 0;
        foreach (ref sp; spans[0 .. count])
            if (sp.space && p.kinds[sp.segment] != SegmentKind.tab)
                spaceWidth += sp.width;
        const room = options.justify - line.width;
        if (room >= 0 && spaceWidth > 0)
            grow = room / spaceWidth;
        else if (room >= 0)
            stretch = room / innerSpaces;
        else if (spaceWidth > 0)
        {
            // The breaker's limit, out-of-range values clamped to [0, 1]. A
            // line past it (within the breaker's fixed-point rounding) is
            // one the breaker set overfull at its natural width.
            const limit = options.spaceShrink >= 0 ? (options.spaceShrink < 1 ? options.spaceShrink : 1) : 0;
            const asked = -room / spaceWidth;
            if (asked <= limit)
                shrink = asked;
            else if (-room <= spaceWidth * limit + 1e-3f)
                shrink = limit;
        }
    }
    // The item whose padding a visible span sits in: a hyphen, which layout
    // charges no padding of its own, sits in that of the text it follows, or
    // in none on a line that shows nothing else.
    enum size_t noPadding = size_t.max - 1;
    const hyphenPadding = count ? p.itemOf(spans[count - 1].segment) : noPadding;
    size_t paddedBy(ref const Span sp) => sp.hyphen ? hyphenPadding : p.itemOf(sp.segment);
    // An item's padding opens before its first visible span on the line, in
    // visual order, and closes after its last (as CSS pads an inline box that
    // bidi reordering splits): once per line, as layout charges it, and white
    // space between takes no part. The line's items are a contiguous range.
    size_t minItem = size_t.max, maxItem = 0;
    foreach (ref sp; spans[0 .. n])
    {
        const item = sp.space ? noPadding : paddedBy(sp);
        if (item == noPadding)
            continue;
        minItem = item < minItem ? item : minItem;
        maxItem = item > maxItem ? item : maxItem;
    }
    UniqueBuffer!(uint, 16) firstLast; // per item: its first and last visual index
    if (minItem <= maxItem)
    {
        firstLast.length = 2 * (maxItem - minItem + 1);
        firstLast[][] = uint.max;
        foreach (vi; 0 .. n)
        {
            const sp = spans[order[vi]];
            const item = sp.space ? noPadding : paddedBy(sp);
            if (item == noPadding)
                continue;
            const k = 2 * (item - minItem);
            if (firstLast[k] == uint.max)
                firstLast[k] = cast(uint) vi;
            firstLast[k + 1] = cast(uint) vi;
        }
    }
    float x = 0;
    foreach (vi; 0 .. n)
    {
        const sp = spans[order[vi]];
        const item = p.itemOf(sp.segment);
        if (sp.space)
        {
            const kind = p.kinds[sp.segment];
            const inner = order[vi] < count && kind != SegmentKind.tab;
            const w = inner ? sp.width + stretch + sp.width * (grow - shrink) : sp.width;
            if (options.keepSpaces)
                onRun(LineRun(p.text[p.piece(sp.segment, sp.piece).start .. p.piece(sp.segment, sp.piece).end], item,
                    noFace, sp.level, x, w, false, false, false, false, item, p.piece(sp.segment, sp.piece).start));
            x += w;
            continue;
        }
        const padding = paddedBy(sp);
        const extra = padding == noPadding ? 0 : p.itemInfo[padding].extraWidth;
        const starts = padding != noPadding && firstLast[2 * (padding - minItem)] == vi;
        const ends = padding != noPadding && firstLast[2 * (padding - minItem) + 1] == vi;
        const owner = padding == noPadding ? item : padding;
        if (starts)
            x += extra / 2;
        if (sp.hyphen)
            onRun(LineRun("-", item, p.itemInfo[item].hyphenFace, sp.level, x, sp.width, false, true, starts, ends,
                owner, p.clusterStart(sp.segment + 1, 0)));
        else
        {
            const box = p.kinds[sp.segment] == SegmentKind.box;
            const from = p.clusterStart(sp.segment, sp.fromCluster);
            const to = p.clusterStart(sp.segment, sp.toCluster);
            const pc = p.piece(sp.segment, sp.piece);
            const a = from > pc.start ? from : pc.start;
            const b = to < pc.end ? to : pc.end;
            onRun(LineRun(box ? null : p.text[a .. b > a ? b : a], item, pc.face, sp.level, x, sp.width, box, false,
                starts, ends, owner, a));
        }
        x += sp.width;
        if (ends)
            x += extra / 2;
    }
    return x;
}

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.layout : Cursor, lineText, nextLine;
    import sparkles.text_layout.prepare : InlineItem, prepare, prepareInline, PrepareOptions, WhiteSpace;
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

// UAX #9 L1 inside a line: a tab, a segment separator, takes the paragraph's
// level, and so does the white space before it, so reordering never carries
// text across it. "אב\t12" resolves to levels 1, 1, 1, 2, 2; reversing the
// tab with them would put "12" at the left edge.
/// A word of many pieces, cut into lines: each line's runs are its own
/// letters, whichever piece it starts in.
@("text_layout.paint.lineRuns.manyPieces")
@system unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    string word;
    foreach (_; 0 .. 30)
        word ~= "aא";
    assert(prepare(e, p, word, f).hasValue);
    foreach (width; [10, 15, 35, 1000])
    {
        LineRange line;
        size_t bytes;
        for (Cursor at; nextLine(p, width, at, line); at = line.end)
        {
            const from = bytes;
            uint low = uint.max, high;
            const drawn = lineRuns!((LineRun r) {
                bytes += r.text.length;
                low = r.start < low ? r.start : low;
                const end = cast(uint)(r.start + r.text.length);
                high = end > high ? end : high;
            })(p, line);
            assert(drawn == line.width && low == from && high == bytes);
        }
        assert(bytes == word.length);
    }
}

@("text_layout.paint.lineRuns.tabResetsLevel")
@safe nothrow @nogc unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    const options = PrepareOptions(whiteSpace: WhiteSpace.preWrap, direction: BidiDirection.ltr);
    foreach (text; ["אב\t12", "אב \t12"])
    {
        assert(prepare(e, p, text, f, options).hasValue);
        LineRange line;
        assert(nextLine(p, 1000, Cursor.init, line));
        static immutable string[2] expected = ["אב", "12"];
        float[2] xs;
        size_t n;
        bool same = true;
        lineRuns!((LineRun r) {
            assert(n < 2);
            same &= r.text == expected[n];
            xs[n++] = r.x;
        })(p, line);
        assert(n == 2 && same, text);
        assert(xs[0] == 0 && xs[1] == 40, text); // the tab ends at the first stop
    }
}

// L1 at the end of a line reaches white space outside a space segment too:
// in a right-to-left paragraph, an em space ending a left-to-right line
// takes the paragraph's level and is drawn at the line's left, before the
// word. It hangs (CSS Text 3 §4.1.3), so it takes no room there.
@("text_layout.paint.lineRuns.trailingWhiteSpaceInText")
@safe nothrow @nogc unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "ab\u2003cd", f, PrepareOptions(direction: BidiDirection.rtl)).hasValue);
    LineRange line;
    assert(nextLine(p, 15, Cursor.init, line) && line.end.segment == 2 && line.width == 10); // "ab\u2003"
    static immutable string[2] expected = ["\u2003", "ab"];
    float[2] xs, ws;
    size_t n;
    bool same = true;
    const w = lineRuns!((LineRun r) {
        assert(n < 2);
        same &= r.text == expected[n];
        xs[n] = r.x;
        ws[n++] = r.width;
    })(p, line);
    assert(n == 2 && same && xs == [0f, 0] && ws == [0f, 10] && w == 10);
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

// A soft hyphen ending a right-to-left line takes its place in the visual
// order at the level of the text it breaks, beside it, not over the line's
// leftmost run.
@("text_layout.paint.lineRuns.rtlHyphen")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "אב\u00ADגד", f).hasValue);
    LineRange line;
    assert(nextLine(p, 15, Cursor.init, line) && line.hyphenated && line.width == 15);
    float[4] xs;
    bool[4] hyphens;
    size_t n;
    const w = lineRuns!((LineRun r) { hyphens[n] = r.hyphen; xs[n++] = r.x; })(p, line);
    assert(n == 2 && hyphens[0 .. 2] == [true, false] && xs[0 .. 2] == [0f, 5] && w == 15);

    // A left-to-right word hyphenated in a right-to-left paragraph: the
    // hyphen follows the word.
    assert(prepare(e, p, "גד ab\u00ADcd", f).hasValue);
    assert(nextLine(p, 30, Cursor.init, line) && line.hyphenated && line.width == 30);
    n = 0;
    const w2 = lineRuns!((LineRun r) { hyphens[n] = r.hyphen; xs[n++] = r.x; })(p, line);
    assert(n == 3 && hyphens[0 .. 3] == [false, true, false] && xs[0 .. 3] == [0f, 10, 20] && w2 == 30);

    // A line that shows only the hyphen pays no padding for it, as in layout.
    InlineItem[1] items = [InlineItem.of("ab\u00ADcd", f, false, 4)];
    assert(prepareInline(e, p, items[]).hasValue);
    for (Cursor at; nextLine(p, 5, at, line); at = line.end)
        assert(lineRuns!((LineRun r) {})(p, line) == line.width);
    // Neither breaker sets a line of a hyphen alone; a caller's own range
    // (from the soft hyphen through its break) can be one.
    uint shy;
    while (p.kinds[shy] != SegmentKind.softHyphen)
        ++shy;
    line = LineRange(Cursor(shy, 0), Cursor(shy + 1, 0), 5, hyphenated: true);
    assert(lineRuns!((LineRun r) {})(p, line) == 5);
}

// A space at the end of a padded item, before the next item, leaves the
// item's closing padding where layout counts it; an item that reordering
// splits is padded once, around its visual extent.
@("text_layout.paint.lineRuns.paddingBeforeSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[2] items = [InlineItem.of("a ", f, false, 4), InlineItem.of("b", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line) && line.width == 19);
    float[4] xs;
    size_t n;
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line);
    assert(n == 2 && xs[0 .. 2] == [2f, 14] && w == 19);

    // "גד" opens the padded item, visually before "אב" of the item before it.
    items = [InlineItem.of("ab אב", f), InlineItem.of(" גד cd", f, false, 4)];
    assert(prepareInline(e, p, items[]).hasValue);
    assert(nextLine(p, 1000, Cursor.init, line) && line.width == 59);
    n = 0;
    const split = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line);
    assert(n == 4 && xs == [0f, 17, 32, 47] && split == 59);
}

// Pre-wrap spaces that layout counts at a line's end (before a forced
// break) are painted, and counted, as far as layout counts them; where the
// line wraps they hang, and take none.
@("text_layout.paint.lineRuns.preWrapTrailingSpaces")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    assert(prepare(e, p, "a  \n", f, o).hasValue);
    LineRange line;
    assert(nextLine(p, 100, Cursor.init, line) && line.forced && line.width == 15);
    assert(lineRuns!((LineRun r) {})(p, line) == 15);
    float[2] xs = 0, ws = 0;
    size_t n;
    const kept = lineRuns!((LineRun r) { xs[n] = r.x; ws[n++] = r.width; })(p, line, PaintOptions(keepSpaces: true));
    assert(n == 2 && xs == [0f, 5] && ws == [5f, 10] && kept == 15);

    // Before a forced break past the line's width: up to it, no further.
    assert(nextLine(p, 10, Cursor.init, line) && line.forced && line.width == 10);
    n = 0;
    const clipped = lineRuns!((LineRun r) { xs[n] = r.x; ws[n++] = r.width; })(p, line,
        PaintOptions(keepSpaces: true));
    assert(n == 2 && xs == [0f, 5] && ws == [5f, 5] && clipped == 10);

    // Wrapped: the spaces hang, and take no room.
    assert(prepare(e, p, "ab   cd", f, o).hasValue);
    assert(nextLine(p, 20, Cursor.init, line) && !line.forced && line.width == 10);
    n = 0;
    const wrapped = lineRuns!((LineRun r) { xs[n] = r.x; ws[n++] = r.width; })(p, line,
        PaintOptions(keepSpaces: true));
    assert(n == 2 && xs == [0f, 10] && ws == [10f, 0] && wrapped == 10);
}

// Each pre-wrap paragraph keeps its own direction: a right-to-left one
// after a left-to-right one puts its trailing spaces on its left (L1 at its
// own level), and its hyphen beside its text.
@("text_layout.paint.lineRuns.paragraphLevels")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    assert(prepare(e, p, "a\nאב  ", f, o).hasValue);
    assert(p.baseLevel == 0 && p.baseLevelAt(0) == 0 && p.baseLevelAt(p.length - 1) == 1);
    LineRange line;
    assert(nextLine(p, 100, Cursor.init, line));
    assert(nextLine(p, 100, line.end, line) && line.width == 20);
    float[2] xs = -1;
    size_t n;
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line);
    assert(n == 1 && xs[0] == 10 && w == 20);
    n = 0;
    lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(keepSpaces: true));
    assert(n == 2 && xs == [0f, 10]);

    // And the other way round: a left-to-right paragraph after a
    // right-to-left one is laid out left to right.
    assert(prepare(e, p, "אב\nab  ", f, o).hasValue);
    assert(p.baseLevel == 1 && p.baseLevelAt(p.length - 1) == 0);
    assert(nextLine(p, 100, Cursor.init, line));
    assert(nextLine(p, 100, line.end, line));
    n = 0;
    lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(keepSpaces: true));
    assert(n == 2 && xs == [0f, 10]);

    // A hyphen on a line that shows nothing else takes its paragraph's level.
    InlineItem[2] items = [InlineItem.of("a\n", f), InlineItem.of("אב­גד", f, false, 4)];
    assert(prepareInline(e, p, items[], o).hasValue);
    // (Neither breaker sets such a line; a caller's range can be one.)
    uint shy;
    while (p.kinds[shy] != SegmentKind.softHyphen)
        ++shy;
    line = LineRange(Cursor(shy, 0), Cursor(shy + 1, 0), 5, hyphenated: true);
    assert(lineText(p, line).length == 0);
    ubyte level = ubyte.max;
    lineRuns!((LineRun r) { level = r.level; })(p, line);
    assert(level == 1);
}

// A soft hyphen that is an item of its own, after a padded item: the
// hyphen sits in the padding of the text it follows, and its run says so,
// while its glyph stays in its own item's font.
@("text_layout.paint.lineRuns.hyphenPaddingOwner")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[3] items = [InlineItem.of("a", f, false, 4), InlineItem.of("­", f), InlineItem.of("bbb", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    LineRange line;
    assert(nextLine(p, 14, Cursor.init, line) && line.hyphenated && line.width == 14);
    LineRun[2] runs;
    size_t n;
    // Every field but the text, which borrows from `p`.
    const w = lineRuns!((LineRun r) {
        runs[n++] = LineRun(null, r.item, r.face, r.level, r.x, r.width, r.box, r.hyphen, r.itemStart, r.itemEnd,
            r.paddedItem);
    })(p, line);
    assert(n == 2 && w == 14);
    assert(runs[0].item == 0 && runs[0].paddedItem == 0 && runs[0].itemStart && !runs[0].itemEnd);
    // The hyphen closes item 0's padding, in item 1's font.
    assert(runs[1].hyphen && runs[1].item == 1 && runs[1].paddedItem == 0 && !runs[1].itemStart && runs[1].itemEnd);
    assert(runs[0].x == 2 && runs[1].x == 7);
}

// Shrinking spaces of different sizes takes from each in proportion to its
// width: none goes negative, and the pen never moves backwards. No space
// shrinks past `spaceShrink`: a line that would must keep its natural width.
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
    const w = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(justify: 14, spaceShrink: 0.5f));
    assert(n == 3 && xs == [0f, 1.5f, 9] && w == 14);
    // All of it: the spaces close up, none past zero.
    n = 0;
    const tight = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(justify: 11, spaceShrink: 1));
    assert(n == 3 && xs == [0f, 1, 6] && tight == 11);
    // A third of each, the default: 2 px fits, 3 px does not and the line
    // keeps its natural width.
    n = 0;
    const third = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(15));
    assert(n == 3 && xs[1] > 1.666f && xs[1] < 1.667f && xs[2] > 9.999f && xs[2] < 10.001f);
    assert(third > 14.999f && third < 15.001f);
    n = 0;
    const natural = lineRuns!((LineRun r) { xs[n++] = r.x; })(p, line, PaintOptions(14));
    assert(n == 3 && xs == [0f, 2, 12] && natural == 17);
}

// Layout is the source of truth for a line's width: painted, every line of
// padded items, soft hyphens, right-to-left text and pre-wrap white space
// is as wide as layout says, its runs never overlap, and justified it is
// as wide as asked.
@("text_layout.paint.lineRuns.agreesWithLayout")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    static immutable string[3] texts = ["ab  cd\tef  \ngh אב\u00ADגד ij\u00ADkl   \n  mn", "שלום ab\u00ADcd עולם ef",
        "one two\u00ADthree  four\u200Bfive"];
    foreach (text; texts)
        foreach (ws; [WhiteSpace.normal, WhiteSpace.preWrap])
            foreach (padding; [0f, 4])
            {
                Prepared p;
                // Three items, split on scalar boundaries.
                static size_t boundary(string s, size_t i)
                {
                    while (i < s.length && (s[i] & 0xC0) == 0x80)
                        ++i;
                    return i;
                }
                const a = boundary(text, 9), b = boundary(text, 20);
                InlineItem[3] items = [InlineItem.of(text[0 .. a], f, false, padding),
                    InlineItem.of(text[a .. b], f), InlineItem.of(text[b .. $], f, false, padding)];
                PrepareOptions o = { whiteSpace: ws };
                assert(prepareInline(e, p, items[], o).hasValue);
                foreach (w; 1 .. 160)
                {
                    LineRange line;
                    for (Cursor at; nextLine(p, w, at, line); at = line.end)
                    {
                        float end = 0;
                        bool ordered = true;
                        const painted = lineRuns!((LineRun r) {
                            ordered &= r.x >= end - 1e-3f && r.width >= 0;
                            end = r.x + r.width;
                        })(p, line, PaintOptions(keepSpaces: true));
                        assert(ordered);
                        assert(painted > line.width - 1e-3f && painted < line.width + 1e-3f);
                        const justified = lineRuns!((LineRun r) {})(p, line, PaintOptions(w));
                        assert(line.forced || line.width > w || justified == painted
                            || justified > w - 1e-3f && justified < w + 1e-3f);
                    }
                }
            }
}

// Controls that UAX #9 removes (X9: an empty embedding's LRE and PDF) split
// no run: they take the level of the scalar before them, so the right-to-
// left letters around them reverse as one, as base's visual order has them.
@("text_layout.paint.lineRuns.removedControlsSplitNoRun")
@safe nothrow @nogc unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    foreach (text; ["א\u202A\u202Cב", "א\u202B\u202Cב", "א\u2066\u2069ב"])
    {
        assert(prepare(e, p, text, f, PrepareOptions(direction: BidiDirection.ltr)).hasValue);
        LineRange line;
        assert(nextLine(p, 1000, Cursor.init, line));
        // The second bytes of the Hebrew letters (א is D7 90, ב is D7 91), as drawn left to right.
        char[4] seen;
        size_t n;
        lineRuns!((LineRun r) {
            char[4] run;
            size_t m;
            foreach (i; 1 .. r.text.length)
                if (r.text[i - 1] == 0xD7)
                    run[m++] = r.text[i];
            foreach (k; 0 .. m)
                seen[n++] = run[r.rtl ? m - 1 - k : k];
        })(p, line);
        assert(seen[0 .. n] == "\x91\x90", text);
    }
}

// A soft-hyphen break's hyphen is drawn in the face it was measured in: the
// first of the stack that maps it, as for any other cluster, not the primary.
@("text_layout.paint.lineRuns.hyphenFace")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.font : FaceRole, FontStack;

    TextEngine e;
    // An emoji face first: text, the hyphen included, falls back to the second.
    const emoji = e.fixedFace(600, 1000, FaceRole.emoji).value;
    const text = e.fixedFace(500).value;
    const f = Font(FontStack(emoji, text), 10);
    Prepared p;
    assert(prepare(e, p, "aa­bbbb", f).hasValue);
    LineRange line;
    assert(nextLine(p, 15, Cursor.init, line) && line.hyphenated && line.width == 15);
    ubyte hyphenFace = noFace, textFace = noFace;
    float hyphenWidth = 0;
    lineRuns!((LineRun r) {
        if (r.hyphen)
        {
            hyphenFace = r.face;
            hyphenWidth = r.width;
        }
        else
            textFace = r.face;
    })(p, line);
    assert(textFace == 1 && hyphenFace == 1 && hyphenWidth == 5);
}

// `pre-wrap` white space narrowed past zero (letter spacing of -12 px on a
// 5 px space) at a line's end is drawn as layout counts it: moving the pen
// back where the line's width counts it, hanging where it does not. (The
// property tests' minimised cases.)
@("text_layout.paint.lineRuns.negativeTrailingWhiteSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Font tight = f;
    tight.letterSpacing = -12;
    const pre = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    Prepared p;
    LineRange line;
    // Alone, the space is the line: -7 px.
    InlineItem[1] alone = [InlineItem.of(" ", tight)];
    assert(prepareInline(e, p, alone[], pre).hasValue);
    assert(nextLine(p, 0, Cursor.init, line) && line.width == -7);
    assert(lineRuns!((LineRun r) {})(p, line, PaintOptions(keepSpaces: true)) == -7);
    // After a box too wide for the line, it hangs: the line is the box.
    InlineItem[2] boxed = [InlineItem.object(3, f), InlineItem.of(" ", tight)];
    assert(prepareInline(e, p, boxed[], pre).hasValue);
    assert(nextLine(p, 0, Cursor.init, line) && line.width == 3);
    assert(lineRuns!((LineRun r) {})(p, line, PaintOptions(keepSpaces: true)) == 3);
}

// Rule L1 puts white space and isolate initiators at a line's end at the
// paragraph's level. A span already at that level is not cut there: its
// parts, drawn as runs of their own, would each be shaped alone where
// measurement shaped them together (Roboto kerns "T" with the space after
// it; `realFonts.l1KeepsABaseLevelSpanWhole` measures it).
@("text_layout.paint.lineRuns.l1KeepsABaseLevelSpanWhole")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[1] items = [InlineItem.of("T \u2067\n\u2028", f, true)];
    assert(prepareInline(e, p, items[]).hasValue && p.hasBidi);
    LineRange line;
    assert(nextLine(p, 0, Cursor.init, line));
    // The piece at level 0 is one run, the space the isolate holds another.
    bool whole;
    size_t n;
    lineRuns!((LineRun r) { whole |= n++ == 0 && r.text == "T \u2067"; })(p, line);
    assert(n == 2 && whole);
}

// A paragraph prepared without resolving bidi has every piece at level 0,
// measured whole, even in a right-to-left paragraph: rule L1 cuts none of
// them at a tab. (The property tests' minimised case: an atomic `pre-wrap`
// item of a tab and a combining mark, whose mark drawn alone takes a dotted
// circle; `realFonts.unresolvedBidiCutsNoRunAtATab` measures it.)
@("text_layout.paint.lineRuns.unresolvedBidiCutsNoRunAtATab")
@safe nothrow @nogc unittest
{
    import sparkles.base.text.bidi : BidiDirection;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[1] items = [InlineItem.of("\t\u0308", f, true)];
    const o = PrepareOptions(whiteSpace: WhiteSpace.preWrap, direction: BidiDirection.rtl, resolveBidi: false);
    assert(prepareInline(e, p, items[], o).hasValue);
    LineRange line;
    assert(nextLine(p, 0, Cursor.init, line));
    size_t n;
    bool whole;
    lineRuns!((LineRun r) { whole |= n++ == 0 && r.text == "\t\u0308" && r.level == 0; })(p, line);
    assert(n == 1 && whole);
}
