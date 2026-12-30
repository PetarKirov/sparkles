/**
Line layout over a prepared paragraph: pure arithmetic over its segment
widths, with no measuring, no allocation and no text copied.

Every operation is built on $(LREF nextLine): from a cursor, it fills one
line of a given width as CSS does with `overflow-wrap: break-word`: a line
ends at its last break opportunity that fits; spaces at its end hang past it
without counting; a soft hyphen it ends at shows a hyphen and counts it; a
word too wide for a line of its own breaks between grapheme clusters, where
shaping does not join them; an
atomic item or object too wide for any line overflows its own line. Widths
can change from line to line, which is how text flows around obstacles.

An advance can be negative (letter spacing tighter than the glyphs), and
moves the pen back. What fits is decided at break opportunities: a line
fits when its content up to the opportunity it ends at fits, even where a
segment before a negative one runs past the line on its own.

`layout` and `lineStats` count; `walkLines` reports every line; `lineText`
returns a line's bytes as a slice of the prepared text.
*/
module sparkles.text_layout.layout;

import sparkles.base.text.utf : decodeToken, UtfMode, UtfTokenKind;

import sparkles.text_layout.font : ignorable;
import sparkles.text_layout.prepare : noChunk, Prepared, SegmentFlag, SegmentKind, WhiteSpace;

/// A position in a prepared paragraph: a segment and a cluster within it.
struct Cursor
{
    uint segment;
    /// Grapheme clusters of `segment` already behind the cursor; 0 at a segment's start.
    uint cluster;

    /// Cursors order by position.
    int opCmp(in Cursor rhs) const @safe pure nothrow @nogc
        => segment != rhs.segment ? (segment < rhs.segment ? -1 : 1)
            : cluster != rhs.cluster ? (cluster < rhs.cluster ? -1 : 1) : 0;
}

/// One line: where it starts and ends, and how wide it is.
struct LineRange
{
    /// Inclusive start, exclusive end.
    Cursor start, end;
    /// The advance of what the line shows, in pixels: hanging spaces left
    /// out, a soft-hyphen break's hyphen and items' padding counted.
    float width = 0;
    /// The line ends at a soft hyphen, which shows as a hyphen.
    bool hyphenated;
    /// The line ends at a forced break (or the paragraph's end) rather than a wrap.
    bool forced;
}

/// A line count and the height it takes.
struct LayoutMetrics
{
    size_t lineCount;
    float height = 0;
}

/// A line count and the widest line.
struct LineStats
{
    size_t lineCount;
    float maxLineWidth = 0;
}

/// How far past `maxWidth` a line may run and still fit: rounding, not room.
enum float fitEpsilon = 1.0f / 128;

/**
Fills one line no wider than `maxWidth` from `start`. False when `start` is
at the paragraph's end: there is no line.

A line shows something, or ends at a forced break: a break opportunity
before anything visible (a zero-width space at a line's start) ends no line.
A NaN `maxWidth` fits nothing, as negative infinity does: each line holds
the least it may, one cluster or one piece that cannot break. `countLines`,
`layout`, `lineStats` and `walkLines` take widths the same way; the
optimal breaker refuses a width that is not finite.
*/
bool nextLine(ref const Prepared p, float maxWidth, Cursor start, out LineRange line) @safe pure nothrow @nogc
{
    if (maxWidth != maxWidth)
        maxWidth = -float.infinity; // NaN fits nothing
    // Fast path: whole chunks, one add and one compare each.
    if (start.cluster == 0 && start.segment < p.chunkOf_.length)
    {
        const first = p.chunkOf_[start.segment];
        // A chunk that starts with a collapsible space (after an atomic
        // item) cannot start a line with it, and one with nothing to show
        // (a zero-width space) cannot end one: the general path decides.
        if (first != noChunk && !(p.irregularChunks_
                && (p.kinds_[start.segment] == SegmentKind.space || p.chunks_[first].content == 0)))
        {
            const chunks = p.chunks_[];
            const limit = maxWidth + fitEpsilon;
            size_t i = first;
            float w = 0, shown = 0;
            while (i < chunks.length)
            {
                const c = chunks[i];
                const next = w + c.content;
                if (next > limit)
                    break;
                shown = next;
                w = next + c.trail;
                ++i;
            }
            if (i > first || first == chunks.length)
            {
                if (first == chunks.length)
                    return false;
                line.start = start;
                line.end = Cursor(p.chunkSegment_[i], 0);
                line.width = shown;
                line.forced = i == chunks.length;
                return true;
            }
            // A chunk wider than the line: the general path splits it.
        }
        else if (start.segment >= p.length)
            return false;
    }
    return nextLineGeneral(p, maxWidth, start, line);
}

// `nextLine` segment by segment: every case the chunks do not cover.
private bool nextLineGeneral(ref const Prepared p, float maxWidth, Cursor start, out LineRange line)
    @safe pure nothrow @nogc
{
    const n = p.length;
    const widths = p.widths;
    const kinds = p.kinds;
    const flags = p.flags;
    const limit = maxWidth + fitEpsilon;
    const pre = p.options.whiteSpace == WhiteSpace.preWrap;
    uint i = start.segment;
    uint c = start.cluster;
    if (c == 0)
        while (i < n && kinds[i] == SegmentKind.space) // collapsible spaces never start a line
            ++i;
    if (i >= n)
        return false;
    line.start = Cursor(i, c);

    float w = 0;          // everything so far, trailing spaces included
    float shown = 0;      // without the spaces that would hang
    Cursor brk = Cursor(uint.max, 0);
    float brkWidth = 0;
    bool brkHyphen;
    size_t lastItem = size_t.max;
    bool content;         // the line holds something visible
    bool held;            // or preserved white space, which shows too

    // The width a line ending at a forced break or the paragraph's end
    // reports. Pre-wrap white space there hangs conditionally (CSS Text 3
    // §4.1.3): it counts while it fits. Where a line wraps it hangs
    // whatever the mode, and the line reports `shown` (see `brkWidth`).
    float hangWidth() => pre ? (w <= limit ? w : (shown > maxWidth ? shown : maxWidth)) : shown;

    // Ends a line whose last piece overflows it at segment `j`. White space
    // (tabs too) and invisible segments (zero-width spaces, soft hyphens) after the
    // piece hang on the line, as after content that fits, up to a break
    // after them; a hard break or the paragraph's end after that ends the
    // line with it, rather than making an empty line of its own. A soft
    // hyphen there hangs too, its break taken without a hyphen: on the next
    // line, with nothing before it, it would show a hyphen alone. A hanging
    // space separator that opens a padded item does not hang its padding:
    // after a break, it starts the next line; with none before it, it stays,
    // and the line counts its padding.
    void endOverfull(uint j)
    {
        uint e = j;
        size_t item = p.itemOf(j - 1);
        while (e < n && (kinds[e] == SegmentKind.space || kinds[e] == SegmentKind.preservedSpace
                || kinds[e] == SegmentKind.tab || kinds[e] == SegmentKind.zeroWidthBreak
                || kinds[e] == SegmentKind.softHyphen || flags[e] & SegmentFlag.hangs))
        {
            if (flags[e] & SegmentFlag.hangs && p.itemOf(e) != item)
            {
                item = p.itemOf(e);
                if (p.itemInfo[item].extraWidth != 0 && flags[e - 1] & SegmentFlag.breakAfter)
                    break;
            }
            ++e;
        }
        if (e < n && kinds[e] == SegmentKind.hardBreak)
            ++e;
        else if (e < n) // up to the last break among them, if any
            while (e > j && !(flags[e - 1] & SegmentFlag.breakAfter))
                --e;
        line.end = Cursor(e, 0);
        line.forced = e >= n || (flags[e - 1] & SegmentFlag.mandatory) != 0;
        // The padding of the separators kept, and all before it: only their
        // glyphs hang, as in a line that fits.
        item = p.itemOf(j - 1);
        float through = line.width;
        foreach (s; j .. e)
        {
            if (flags[s] & SegmentFlag.hangs && p.itemOf(s) != item)
            {
                item = p.itemOf(s);
                if (p.itemInfo[item].extraWidth != 0)
                    line.width = through += p.itemInfo[item].extraWidth;
            }
            if (kinds[s] == SegmentKind.tab)
                through = p.tabEnd(through);
            else if (kinds[s] != SegmentKind.hardBreak)
                through += widths[s];
        }
    }

    // Through what boundary a segment past the line still fits (see `fitsAhead`).
    uint fitsThrough = 0;

    for (; i < n; ++i, c = 0)
    {
        const kind = kinds[i];
        const f = flags[i];
        final switch (kind)
        {
        case SegmentKind.hardBreak:
            line.end = Cursor(i + 1, 0);
            line.width = hangWidth();
            line.forced = true;
            return true;
        case SegmentKind.space:
            w += widths[i];
            break;
        case SegmentKind.preservedSpace:
            w += widths[i];
            held = true;
            break;
        case SegmentKind.tab:
            w = p.tabEnd(w);
            held = true;
            break;
        case SegmentKind.zeroWidthBreak:
            break;
        case SegmentKind.softHyphen:
            // A break here shows a hyphen: never on a line with nothing before it.
            if (f & SegmentFlag.breakAfter && content)
            {
                const hyphen = p.itemInfo[p.itemOf(i)].hyphenWidth;
                if (shown + hyphen <= limit)
                {
                    brk = Cursor(i + 1, 0);
                    brkWidth = shown + hyphen;
                    brkHyphen = true;
                }
            }
            continue;
        case SegmentKind.text:
        case SegmentKind.box:
            const item = p.itemOf(i);
            const extra = item != lastItem ? p.itemInfo[item].extraWidth : 0;
            const segW = c ? widths[i] - p.clusterPrefix(i, c) : widths[i];
            if (f & SegmentFlag.hangs)
            {
                // U+3000 and its kind: shown once something follows, and
                // hanging, as a pre-wrap space does, at the line's end. Only
                // the glyph hangs (CSS Text 3 §4.1.3): the padding of an item
                // it opens is the line's like any content, and must fit. If
                // it does not, the line ends at its last break, or before
                // the separator after content with none; on a line with
                // nothing before it, it overflows.
                if (extra != 0)
                {
                    const through = w + extra;
                    if (!(through <= limit || i < fitsThrough
                            || (fitsThrough = fitsAhead(p, i, through, limit, segW)) > i))
                    {
                        if (brk.segment != uint.max)
                        {
                            line.end = brk;
                            line.width = brkWidth;
                            line.hyphenated = brkHyphen;
                            return true;
                        }
                        if (content)
                        {
                            line.end = Cursor(i, c);
                            line.width = shown;
                            return true;
                        }
                    }
                    shown = w = through;
                }
                w += segW;
                lastItem = item;
                held = true;
                break;
            }
            const through = w + extra + segW;
            // What shows nothing (a bidi control, a joiner) ends no line on
            // its own: before anything visible it is held, whatever its
            // advance, with what follows it.
            const hidden = kind == SegmentKind.text && (f & SegmentFlag.hidden
                || c && !content && !showsSomething(p.text[p.clusterStart(i, c) .. p.starts[i + 1]]));
            if (hidden && !content || through <= limit || i < fitsThrough
                || (fitsThrough = fitsAhead(p, i, through, limit)) > i)
            {
                w += extra + segW;
                shown = w;
                lastItem = item;
                content |= !hidden;
                break;
            }
            // It does not fit.
            if (brk.segment != uint.max)
            {
                line.end = brk;
                line.width = brkWidth;
                line.hyphenated = brkHyphen;
                return true;
            }
            if (f & SegmentFlag.splittable)
            {
                // Break between clusters: as many as fit, where shaping lets
                // the word break (never inside a kerned pair or a ligature,
                // whose sides drawn apart are not the widths measured); on an
                // empty line, up to the first such place at least. A cluster
                // can move the pen back — letter spacing tighter than the
                // glyphs, or a negative advance the face itself supplies —
                // and a longer prefix fit where a shorter one did not: in a
                // segment whose measured advances do (`pullsBack`), past the
                // first that does not fit every place is tried. Elsewhere the
                // prefixes only grow, and the scan stops there, so a long
                // word costs time linear in its length.
                const base = p.clusterPrefix(i, c);
                const count = p.clusterCount(i);
                uint k = c, fit = c;
                while (k < count && w + extra + p.clusterPrefix(i, k + 1) - base <= limit)
                    if (p.clusterBreakSafe(i, ++k))
                        fit = k;
                if (k < count && f & SegmentFlag.pullsBack)
                    for (++k; k < count; ++k)
                        if (w + extra + p.clusterPrefix(i, k) - base <= limit && p.clusterBreakSafe(i, k))
                            fit = k;
                if (!content)
                {
                    // A line shows something: it holds at least the first
                    // cluster that does (the clusters before it show nothing).
                    uint shows = c;
                    while (shows + 1 < count
                            && !showsSomething(p.text[p.clusterStart(i, shows) .. p.clusterStart(i, shows + 1)]))
                        ++shows;
                    if (fit <= shows)
                        for (fit = shows + 1; fit < count && !p.clusterBreakSafe(i, fit);)
                            ++fit;
                }
                if (fit > c)
                {
                    line.width = w + extra + p.clusterPrefix(i, fit) - base;
                    if (fit >= count)
                        endOverfull(i + 1);
                    else
                        line.end = Cursor(i, fit);
                    return true;
                }
            }
            else if (!content)
            {
                // An unbreakable piece wider than any line: it overflows its own.
                line.width = w + extra + segW;
                endOverfull(i + 1);
                return true;
            }
            line.end = Cursor(i, c);
            line.width = shown;
            return true;
        }
        if (f & SegmentFlag.mandatory)
        {
            line.end = Cursor(i + 1, 0);
            line.width = hangWidth();
            line.forced = true;
            return true;
        }
        // A break before anything to show would end an empty line. White
        // space before a wrap hangs unconditionally, pre-wrap spaces and
        // tabs too: the line reports what it shows.
        if (f & SegmentFlag.breakAfter && (content || held))
        {
            brk = Cursor(i + 1, 0);
            brkWidth = shown;
            brkHyphen = false;
        }
    }
    line.end = Cursor(cast(uint) n, 0);
    line.width = hangWidth();
    line.forced = true;
    return true;
}

// Whether `bytes` show something: a scalar shaping does not hide, or a
// malformed sequence (drawn as U+FFFD). Asked only off the walker's path:
// at a line's start, of a word that does not fit.
pragma(inline, false)
private bool showsSomething(scope const(char)[] bytes) @safe pure nothrow @nogc
{
    while (bytes.length)
    {
        const d = decodeToken(bytes, UtfMode.replacement);
        if (d.token.kind != UtfTokenKind.scalar || !ignorable(d.token.scalar))
            return true;
        bytes = bytes[d.result.consumed ? d.result.consumed : 1 .. $];
    }
    return false;
}

/*
A line fits when its content up to each break opportunity fits, which a
segment that runs past the line can still do when a later negative advance
(letter spacing tighter than the glyphs) brings the pen back before the next
opportunity: as the chunks measure it. Segment `j` brings the line's advance
to `through`, and `hung` more that hangs (a space separator's glyph, after
its item's padding); returns the boundary after the opportunity that ends
what fits, or 0. Asked only once a segment does not fit: with no negative
advance, nothing after it fits either. Kept out of line, off the walker's
path.
*/
pragma(inline, false)
private uint fitsAhead(ref const Prepared p, uint j, float through, float limit, float hung = 0) @safe pure nothrow @nogc
{
    const n = p.length;
    float s = through + hung, content = through;
    size_t item = p.itemOf(j);
    for (;;)
    {
        if (p.flags[j] & (SegmentFlag.breakAfter | SegmentFlag.mandatory) || j + 1 >= n)
            return content <= limit ? j + 1 : 0;
        ++j;
        switch (p.kinds[j])
        {
        case SegmentKind.text:
        case SegmentKind.box:
            // An item's padding is content; a hanging separator's glyph is not.
            const next = p.itemOf(j);
            if (next != item && p.itemInfo[next].extraWidth != 0)
                content = s += p.itemInfo[next].extraWidth;
            s += p.widths[j];
            item = next;
            if (!(p.flags[j] & SegmentFlag.hangs))
                content = s;
            break;
        case SegmentKind.space:
        case SegmentKind.preservedSpace:
            s += p.widths[j];
            break;
        case SegmentKind.zeroWidthBreak:
            break;
        default:
            return 0; // a tab, soft hyphen or hard break: no chunk holds one
        }
    }
}

/// The line count at `maxWidth`, and its height at `lineHeight` per line.
LayoutMetrics layout(ref const Prepared p, float maxWidth, float lineHeight) @safe pure nothrow @nogc
{
    const lines = countLines(p, maxWidth);
    return LayoutMetrics(lines, lines * lineHeight);
}

/// The line count at `maxWidth`, and the widest line.
LineStats lineStats(ref const Prepared p, float maxWidth) @safe pure nothrow @nogc
{
    LineStats s;
    LineRange line;
    for (Cursor at; nextLine(p, maxWidth, at, line); at = line.end)
    {
        ++s.lineCount;
        if (line.width > s.maxLineWidth)
            s.maxLineWidth = line.width;
    }
    return s;
}

/// The line count at `maxWidth`.
size_t countLines(ref const Prepared p, float maxWidth) @safe pure nothrow @nogc
    => countLines(p, maxWidth, size_t.max);

/**
The line count at `maxWidth`, stopping at `budget` lines: the count, or
`budget` when the paragraph has at least that many (ask for one more line
than a clamp allows to learn whether it is cut). The work is bounded by the
budget, not the paragraph: the chunk fast path and the general walker it
falls back to share one early exit, after each line they count.
*/
size_t countLines(ref const Prepared p, float maxWidth, size_t budget) @safe pure nothrow @nogc
{
    size_t lines;
    if (budget == 0)
        return 0;
    // The one early exit, after every line counted: the fast path's and the walker's.
    pragma(inline, true) bool full() => ++lines >= budget;
    if (p.chunked)
    {
        // The hot loop: a line is chunks while their content fits.
        const chunks = p.chunks_[];
        const n = chunks.length;
        const limit = maxWidth + fitEpsilon;
        // Too wide is `!(x <= limit)`: true for a NaN width, which fits
        // nothing here either, as in `nextLine`.
        const irregular = p.irregularChunks_;
        size_t i;
        while (i < n)
        {
            float w = chunks[i].content;
            if (!(w <= limit) || irregular && (w == 0 || p.kinds_[p.chunkSegment_[i]] == SegmentKind.space))
            {
                // Too wide for any line, nothing to show (a zero-width
                // space, which cannot end a line on its own), or a line
                // would start with a space: segment by segment, until a
                // line ends on a chunk again.
                Cursor at = Cursor(p.chunkSegment_[i], 0);
                LineRange line;
                do
                {
                    if (!nextLineGeneral(p, maxWidth, at, line))
                        return lines;
                    if (full())
                        return lines;
                    at = line.end;
                }
                while (at.cluster != 0 || at.segment < p.length && p.chunkOf_[at.segment] == noChunk);
                i = at.segment < p.length ? p.chunkOf_[at.segment] : n;
                continue;
            }
            if (full())
                return lines;
            w += chunks[i].trail;
            ++i;
            while (i < n)
            {
                const next = w + chunks[i].content;
                if (!(next <= limit))
                    break;
                w = next + chunks[i].trail;
                ++i;
            }
        }
        return lines;
    }
    LineRange line;
    for (Cursor at; nextLine(p, maxWidth, at, line); at = line.end)
        if (full())
            break;
    return lines;
}

/**
The first baseline of a line box `lineHeight` pixels tall set in a font
`ascent` above and `descent` below its baseline (both positive), from the
box's top: CSS 2 §10.8.1's half-leading model, the leading (`lineHeight -
(ascent + descent)`, negative when the line is shorter than the font)
split evenly above and below the content area. Line `k`'s baseline is
`k * lineHeight` lower. The font's metrics come from
`TextEngine.ascent(font)` and `descent(font)`.
*/
float baseline(float ascent, float descent, float lineHeight) @safe pure nothrow @nogc
    => (lineHeight - (ascent + descent)) / 2 + ascent;

///
@("text_layout.layout.baseline")
@safe pure nothrow @nogc unittest
{
    assert(baseline(8, 2, 10) == 8);        // line-height = the content area: the ascent
    assert(baseline(8, 2, 12.5f) == 9.25f); // half the leading above
    assert(baseline(8, 2, 6) == 6);         // negative leading
}

/**
Calls `onLine(line)` for every line at `maxWidth`, in order; returns the
line count. Attributes infer from `onLine`.
*/
size_t walkLines(alias onLine)(ref const Prepared p, float maxWidth)
{
    size_t lines;
    LineRange line;
    for (Cursor at; nextLine(p, maxWidth, at, line); at = line.end)
    {
        ++lines;
        onLine(line);
    }
    return lines;
}

/**
The width of the widest line when only forced breaks apply (CSS
max-content), as an unbounded line reports it: collapsible spaces at a
line's end hang and do not count, nor do those a forced break leaves at the
next line's start; pre-wrap spaces and tabs before a newline do.
*/
float naturalWidth(ref const Prepared p) @safe pure nothrow @nogc
{
    const pre = p.options.whiteSpace == WhiteSpace.preWrap;
    float best = 0, w = 0, shown = 0;
    size_t lastItem = size_t.max;
    bool lineStart = true; // collapsible spaces never start a line, as in `nextLine`
    foreach (i; 0 .. p.length)
    {
        if (lineStart && p.kinds[i] == SegmentKind.space)
            continue;
        lineStart = false;
        final switch (p.kinds[i])
        {
        case SegmentKind.hardBreak:
            break;
        case SegmentKind.space:
        case SegmentKind.preservedSpace:
            w += p.widths[i];
            break;
        case SegmentKind.tab:
            w = p.tabEnd(w);
            break;
        case SegmentKind.zeroWidthBreak:
        case SegmentKind.softHyphen:
            break;
        case SegmentKind.text:
        case SegmentKind.box:
            const item = p.itemOf(i);
            // An item's padding shows, before a hanging space separator
            // too; the separator itself is shown once something follows.
            if (item != lastItem && p.itemInfo[item].extraWidth != 0)
                shown = w += p.itemInfo[item].extraWidth;
            lastItem = item;
            w += p.widths[i];
            if (!(p.flags[i] & SegmentFlag.hangs))
                shown = w;
            break;
        }
        if (p.kinds[i] == SegmentKind.hardBreak || p.flags[i] & SegmentFlag.mandatory)
        {
            const line = pre ? w : shown;
            if (line > best)
                best = line;
            w = shown = 0;
            lineStart = true;
            lastItem = size_t.max;
        }
    }
    const line = pre ? w : shown;
    return line > best ? line : best;
}

/**
The bytes `line` shows: a slice of the prepared text, hanging white space
and the break itself left out. A hyphenated line's hyphen is not in it
(`line.hyphenated` says to draw one).
*/
const(char)[] lineText(return ref const Prepared p, in LineRange line) @safe pure nothrow @nogc
{
    const from = p.clusterStart(line.start.segment, line.start.cluster);
    size_t endSeg = line.end.segment;
    uint to = line.end.cluster ? p.clusterStart(endSeg, line.end.cluster) : p.starts[endSeg];
    // Drop what hangs or is invisible at the end.
    while (endSeg > line.start.segment && line.end.cluster == 0)
    {
        const k = p.kinds[endSeg - 1];
        const hangs = k == SegmentKind.space || k == SegmentKind.hardBreak || k == SegmentKind.softHyphen
            || k == SegmentKind.zeroWidthBreak || ((k == SegmentKind.preservedSpace
            || p.flags[endSeg - 1] & SegmentFlag.hangs) && !line.forced);
        if (!hangs)
            break;
        --endSeg;
        to = p.starts[endSeg];
    }
    return p.text[from .. to > from ? to : from];
}

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.prepare : InlineItem, prepare, prepareInline, PrepareOptions;

    // Lines of `text` at `width`, joined with '|' into `out_`.
    private const(char)[] lines(ref TextEngine e, ref Prepared p, float width, return ref char[256] out_)
        @safe nothrow @nogc
    {
        size_t n;
        LineRange line;
        for (Cursor at; nextLine(p, width, at, line); at = line.end)
        {
            if (n)
                out_[n++] = '|';
            const t = lineText(p, line);
            out_[n .. n + t.length] = t[];
            n += t.length;
            if (line.hyphenated)
                out_[n++] = '-';
        }
        return out_[0 .. n];
    }
}

@("text_layout.layout.greedy")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar
    Prepared p;
    assert(prepare(e, p, "the quick brown fox", f).hasValue);
    char[256] buf;
    assert(lines(e, p, 50, buf) == "the quick|brown fox");
    assert(lines(e, p, 45, buf) == "the quick|brown fox");
    assert(lines(e, p, 44, buf) == "the|quick|brown|fox");
    assert(layout(p, 50, 20) == LayoutMetrics(2, 40));
    const s = lineStats(p, 50);
    assert(s.lineCount == 2 && s.maxLineWidth == 45);
    assert(naturalWidth(p) == 95);
}

@("text_layout.layout.breakWord")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "a supercalifragilistic b", f).hasValue);
    char[256] buf;
    // The long word moves to its own line first, then breaks between clusters.
    assert(lines(e, p, 30, buf) == "a|superc|alifra|gilist|ic b");
    // Narrower than one cluster: one per line, never an empty line.
    assert(lines(e, p, 1, buf) == "a|s|u|p|e|r|c|a|l|i|f|r|a|g|i|l|i|s|t|i|c|b");
}

@("text_layout.layout.softHyphen")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "aa hy­phen­ation", f).hasValue);
    char[256] buf;
    assert(lines(e, p, 45, buf) == "aa hy-|phen\u00ADation");
    assert(lines(e, p, 40, buf) == "aa hy-|phen-|ation");
    LineRange first;
    assert(nextLine(p, 45, Cursor.init, first) && first.hyphenated && first.width == 30);
}

@("text_layout.layout.preWrap")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    assert(prepare(e, p, "ab  cd\n\nx\ty", f, o).hasValue);
    char[256] buf;
    assert(lines(e, p, 100, buf) == "ab  cd||x\ty");
    assert(countLines(p, 100) == 3);
    // A tab advances to the next stop: 8 spaces of 5 px.
    LineRange line;
    Cursor at;
    foreach (_; 0 .. 3)
    {
        assert(nextLine(p, 100, at, line));
        at = line.end;
    }
    assert(line.width == 45);
}

@("text_layout.layout.variableWidths")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "one two three four five", f).hasValue);
    // Narrow first line (an obstacle), wide afterwards.
    LineRange a, b;
    assert(nextLine(p, 20, Cursor.init, a) && lineText(p, a) == "one");
    assert(nextLine(p, 200, a.end, b) && lineText(p, b) == "two three four five");
    assert(!nextLine(p, 200, b.end, b));
}

@("text_layout.layout.inlineExtra")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    InlineItem[3] items = [InlineItem.of("ab ", f), InlineItem.of("chip", f, true, 10), InlineItem.of(" cd", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    LineRange line;
    assert(nextLine(p, 1000, Cursor.init, line) && line.width == 10 + 5 + 30 + 5 + 10);
    char[256] buf;
    assert(lines(e, p, 45, buf) == "ab chip|cd");
    assert(lines(e, p, 20, buf) == "ab|chip|cd"); // the chip overflows its own line whole
}

@("text_layout.layout.fastPathAgrees")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared fast, slow;
    enum text = "A paragraph with supercalifragilisticexpialidocious words, 春天到了 and "
        ~ "punctuation ! (brackets) “quotes” — dashes — 1,234.5 numbers, and more words.";
    assert(prepare(e, fast, text, f).hasValue && fast.chunked);
    assert(prepare(e, slow, text, f).hasValue);
    slow.dropChunkIndex(); // the general path only
    foreach (w; 1 .. 500)
    {
        LineRange a, b;
        Cursor at;
        for (;;)
        {
            const more = nextLine(fast, w * 0.75f, at, a);
            assert(more == nextLine(slow, w * 0.75f, at, b));
            if (!more)
                break;
            assert(a.end == b.end && a.width == b.width && a.forced == b.forced);
            at = a.end;
        }
        size_t general;
        for (Cursor c; nextLine(slow, w * 0.75f, c, b); c = b.end)
            ++general;
        assert(countLines(fast, w * 0.75f) == general);
    }
}

// An atomic item too wide for its line, then an ordinary space: the space
// starts no line of its own. The chunks agree with the general path, and
// `countLines` with both.
@("text_layout.layout.nextLine.atomicThenSpace")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared fast, slow;
    static immutable string[3] seconds = ["  b", " b c", " !b"];
    foreach (second; seconds)
    {
        InlineItem[2] items = [InlineItem.of("a", f, true), InlineItem.of(second, f)];
        assert(prepareInline(e, fast, items[]).hasValue && fast.chunked);
        assert(prepareInline(e, slow, items[]).hasValue);
        slow.dropChunkIndex(); // the general path only
        foreach (w; [4f, 5, 9, 10, 14, 15, 100])
        {
            LineRange a, b;
            size_t count;
            for (Cursor at;; at = a.end)
            {
                const more = nextLine(fast, w, at, a);
                assert(more == nextLine(slow, w, at, b));
                if (!more)
                    break;
                assert(a.start == b.start && a.end == b.end && a.width == b.width && a.forced == b.forced);
                assert(lineText(fast, a).length, "no blank line");
                ++count;
            }
            assert(countLines(fast, w) == count);
        }
    }
    char[256] buf;
    InlineItem[2] items = [InlineItem.of("a", f, true), InlineItem.of(" b", f)];
    assert(prepareInline(e, fast, items[]).hasValue);
    assert(lines(e, fast, 4, buf) == "a|b");
}

// A grapheme too wide for its line, right before a hard break: the break
// ends that line, rather than making an empty one of its own; pre-wrap
// spaces between hang on it.
@("text_layout.layout.nextLine.overfullBeforeHardBreak")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    char[256] buf;
    assert(prepare(e, p, "A\nB", f, o).hasValue);
    assert(lines(e, p, 4, buf) == "A|B");
    assert(countLines(p, 4) == 2);
    LineRange line;
    assert(nextLine(p, 4, Cursor.init, line) && line.forced && line.width == 5);
    // The last cluster of a word split between clusters.
    assert(prepare(e, p, "AB\nC", f, o).hasValue);
    assert(lines(e, p, 4, buf) == "A|B|C");
    // An unbreakable atomic item.
    InlineItem[2] items = [InlineItem.of("AB", f, true), InlineItem.of("\nC", f)];
    assert(prepareInline(e, p, items[], o).hasValue);
    assert(lines(e, p, 4, buf) == "AB|C");
    // Spaces between the grapheme and the break hang on its line (kept in
    // its text, as before any newline, but not counted).
    assert(prepare(e, p, "A  \nB", f, o).hasValue);
    assert(lines(e, p, 4, buf) == "A  |B");
    assert(nextLine(p, 4, Cursor.init, line) && line.forced && line.width == 5);
    // And where the line wraps after them: no line of spaces alone.
    assert(prepare(e, p, "A  B", f, o).hasValue);
    assert(lines(e, p, 4, buf) == "A|B");
    assert(nextLine(p, 4, Cursor.init, line) && !line.forced && line.width == 5);
    // A blank line the text asks for stays.
    assert(prepare(e, p, "A\n\nB", f, o).hasValue);
    assert(lines(e, p, 4, buf) == "A||B");
}

// Clusters shaping joins (a kerned pair, a ligature) stay on one line when a
// word breaks between clusters: drawn apart, they would not be the widths
// layout measured. On a line too narrow for the pair, it overflows whole.
@("text_layout.layout.nextLine.breakWordKeepsJoinedClusters")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "abcdef", f).hasValue);
    char[256] buf;
    assert(lines(e, p, 12, buf) == "ab|cd|ef");
    assert(lines(e, p, 1, buf) == "a|b|c|d|e|f");
    // As a face that kerns "ab" and "cd" would measure them.
    p.join(0);
    p.join(2);
    assert(!p.clusterBreakSafe(0, 1) && p.clusterBreakSafe(0, 2) && !p.clusterBreakSafe(0, 3));
    assert(lines(e, p, 12, buf) == "ab|cd|ef");
    assert(lines(e, p, 17, buf) == "ab|cde|f");
    assert(lines(e, p, 1, buf) == "ab|cd|e|f");
    LineRange line;
    assert(nextLine(p, 1, Cursor.init, line) && line.width == 10 && line.end == Cursor(0, 2));
    assert(countLines(p, 1) == 4);
}

// Invisible segments (a zero-width space, a soft hyphen) between an overfull
// piece and a hard break hang on its line as spaces do: the break ends that
// line, rather than an empty line of its own. A blank line the text asks
// for stays.
@("text_layout.layout.nextLine.overfullInvisibleBeforeHardBreak")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    PrepareOptions o = { whiteSpace: WhiteSpace.preWrap };
    char[256] buf;
    static immutable string[4] texts = ["A\u200B\nB", "A\u00AD\nB", "A\u200B \u200B\nB", "AB\u200B\nC"];
    static immutable string[4] expected = ["A|B", "A|B", "A\u200B |B", "A|B|C"];
    static immutable size_t[4] counts = [2, 2, 2, 3];
    foreach (i, text; texts)
    {
        assert(prepare(e, p, text, f, o).hasValue);
        assert(lines(e, p, 4, buf) == expected[i]);
        assert(countLines(p, 4) == counts[i]);
        LineRange line;
        assert(nextLine(p, 4, Cursor.init, line) && line.forced == (i != 3) && line.width == 5);
    }
    assert(prepare(e, p, "A\u200B\n\nB", f, o).hasValue);
    assert(lines(e, p, 4, buf) == "A||B");
    // Collapsible white space: a zero-width space and a space after the
    // overfull piece hang on its line, where it wraps.
    assert(prepare(e, p, "A\u200B B", f).hasValue);
    assert(lines(e, p, 4, buf) == "A|B");
    assert(countLines(p, 4) == 2);
}

/*
Negative advances (letter spacing tighter than the glyphs): a line fits
when its content up to each break opportunity fits, so a segment past the
line's end that a later negative advance brings back before the next
opportunity stays on it. The chunks and the general path agree.
*/
@("text_layout.layout.nextLine.negativeAdvances")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f, back;
    fixedSetup(e, f); // 5 px per scalar
    back = f;
    back.letterSpacing = -10; // −5 px per scalar
    Prepared fast, slow;
    InlineItem[4] items = [InlineItem.of("a", f), InlineItem.of("b", back), InlineItem.of(" cc", f),
        InlineItem.of("d dd", back)];
    assert(prepareInline(e, fast, items[]).hasValue && fast.chunked);
    assert(prepareInline(e, slow, items[]).hasValue);
    slow.dropChunkIndex(); // the general path only
    foreach (w; [0f, 1, 4, 5, 9, 10, 14, 15, 20, 100])
    {
        LineRange a, b;
        size_t count;
        for (Cursor at;; at = a.end)
        {
            const more = nextLine(fast, w, at, a);
            assert(more == nextLine(slow, w, at, b));
            if (!more)
                break;
            assert(a.start == b.start && a.end == b.end && a.width == b.width && a.forced == b.forced);
            ++count;
        }
        assert(countLines(fast, w) == count);
    }
    LineRange line;
    assert(nextLine(slow, 1, Cursor.init, line) && line.end == Cursor(3, 0) && line.width == 0);
}

// A mandatory separator (U+2029, U+2028, U+0085, a vertical tab) ends its
// line and, like a pre-wrap newline, takes no room and shows nothing: the
// line is its content alone, never a line of the separator's own.
@("text_layout.layout.nextLine.separatorTakesNoWidth")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns, PaintOptions;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    char[256] buf;
    static immutable string[4] texts = ["a\u2029ב", "a\u2028ב", "a\u0085ב", "a\vב"];
    foreach (text; texts)
        foreach (ws; [WhiteSpace.normal, WhiteSpace.preWrap, WhiteSpace.preLine])
        {
            assert(prepare(e, p, text, f, PrepareOptions(whiteSpace: ws)).hasValue, text);
            assert(lines(e, p, 5, buf) == "a|ב", text);
            assert(lines(e, p, 100, buf) == "a|ב", text);
            assert(countLines(p, 5) == 2 && naturalWidth(p) == 5, text);
            LineRange line;
            assert(nextLine(p, 5, Cursor.init, line) && line.forced && line.width == 5, text);
            size_t runs;
            bool onlyA = true;
            const w = lineRuns!((LineRun r) { ++runs; onlyA &= r.text == "a"; })(p, line,
                PaintOptions(keepSpaces: true));
            assert(runs == 1 && onlyA && w == 5, text);
        }
}

// A tab after a piece too wide for its line hangs on that line as spaces
// do, at any tab size: a newline after it ends that line, and a wrap after
// it leaves no line of the tab alone.
@("text_layout.layout.nextLine.overfullTabBeforeBreak")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    char[256] buf;
    foreach (tabSize; [0f, 8])
    {
        const o = PrepareOptions(whiteSpace: WhiteSpace.preWrap, tabSize: tabSize);
        LineRange line;
        assert(prepare(e, p, "A\t\nB", f, o).hasValue);
        assert(lines(e, p, 4, buf) == "A\t|B");
        assert(countLines(p, 4) == 2);
        assert(nextLine(p, 4, Cursor.init, line) && line.forced && line.width == 5);
        assert(lineRuns!((LineRun r) {})(p, line) == 5);
        assert(prepare(e, p, "A\tB", f, o).hasValue);
        assert(lines(e, p, 4, buf) == "A\t|B");
        assert(countLines(p, 4) == 2);
        assert(nextLine(p, 4, Cursor.init, line) && !line.forced && line.width == 5);
        assert(lineRuns!((LineRun r) {})(p, line) == 5);
    }
}

// A negative advance the face itself supplies (a GPOS adjustment), with no
// letter spacing: the longest prefix that fits is still kept. The fixed face
// has no such advance of its own, so the test prepares with tight letter
// spacing and then takes the spacing out of the item's font: the advances
// are as measured, and the font no longer says to expect them.
@("text_layout.layout.nextLine.breakWordFaceNegativeAdvance")
@system nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : ItemInfo, WordBreak;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a letter, 10 px an ideograph
    f.letterSpacing = -7; // clusters of 3, −2 and 3 px
    Prepared p;
    assert(prepare(e, p, "中a中", f, PrepareOptions(wordBreak: WordBreak.keepAll)).hasValue);
    (cast(ItemInfo[]) p.itemInfo_)[0].font.letterSpacing = 0;
    assert(p.length == 1 && p.flags[0] & SegmentFlag.pullsBack);
    char[256] buf;
    assert(lines(e, p, 2, buf) == "中a|中");
    LineRange line;
    assert(nextLine(p, 2, Cursor.init, line) && line.width == 1 && line.end == Cursor(0, 2));
    assert(countLines(p, 2) == 2);
    // Advances that only grow mark no segment: its scan stops at the first
    // prefix that does not fit.
    f.letterSpacing = 0;
    assert(prepare(e, p, "中a中", f, PrepareOptions(wordBreak: WordBreak.keepAll)).hasValue);
    assert(p.flags[0] & SegmentFlag.splittable && !(p.flags[0] & SegmentFlag.pullsBack));
}

// Advances that can be negative (letter spacing tighter than the glyphs):
// a word broken between clusters keeps the longest prefix that fits, even
// past a shorter one that does not.
@("text_layout.layout.nextLine.breakWordNegativeAdvance")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.prepare : WordBreak;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a letter, 10 px an ideograph
    f.letterSpacing = -7; // clusters of 3, −2 and 3 px
    Prepared p;
    assert(prepare(e, p, "中a中", f, PrepareOptions(wordBreak: WordBreak.keepAll)).hasValue);
    assert(p.length == 1);
    char[256] buf;
    assert(lines(e, p, 2, buf) == "中a|中");
    LineRange line;
    assert(nextLine(p, 2, Cursor.init, line) && line.width == 1 && line.end == Cursor(0, 2));
    assert(countLines(p, 2) == 2);
}

// A soft hyphen after a piece too wide for its line shows no hyphen alone:
// no line is a hyphen and nothing else.
@("text_layout.layout.nextLine.noLoneHyphen")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 10 px an ideograph, 5 px a hyphen
    Prepared p;
    char[256] buf;
    assert(prepare(e, p, "中\u00AD文", f).hasValue);
    assert(lines(e, p, 5, buf) == "中|文");
    assert(countLines(p, 5) == 2);
    // A line that starts on a soft hyphen after a newline takes no break
    // there either: the word after it breaks between clusters.
    assert(prepare(e, p, "a\n\u00ADbbbbbb", f, PrepareOptions(whiteSpace: WhiteSpace.preWrap)).hasValue);
    assert(lines(e, p, 20, buf) == "a|\u00ADbbbb|bb");
    assert(countLines(p, 20) == 3);
}

// The natural width leaves out collapsible spaces hanging at a line's end,
// as an unbounded line does; pre-wrap spaces count.
@("text_layout.layout.naturalWidth.trailingSpaces")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    // A collapsible space a hard break leaves at the start of a line does
    // not start it.
    foreach (text; ["a ", "a \u2029b", "a  ", "ab \nc", "a b", "a\u2029 b", "a\u2029  bb", "a\n \u200Bb"])
    {
        assert(prepare(e, p, text, f).hasValue, text);
        LineRange line;
        float widest = 0;
        for (Cursor at; nextLine(p, float.infinity, at, line); at = line.end)
            widest = line.width > widest ? line.width : widest;
        assert(naturalWidth(p) == widest, text);
    }
    assert(prepare(e, p, "a ", f).hasValue && naturalWidth(p) == 5);
    assert(prepare(e, p, "a ", f, PrepareOptions(whiteSpace: WhiteSpace.preWrap)).hasValue
        && naturalWidth(p) == 10);
    assert(prepare(e, p, "a\u2029 b", f).hasValue && naturalWidth(p) == 5);
}

// A break opportunity before anything visible ends no line: a zero-width
// space (or a collapsible space after one) at a line's start makes no empty
// line before a word too wide for it, which breaks between clusters
// instead. The chunks, the general path and `countLines` agree.
@("text_layout.layout.nextLine.noEmptyLineBeforeContent")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar
    Prepared fast, slow;
    char[256] buf;
    static immutable texts = ["\u200Bbbbb", "a \u200B bbbb", "aa\u2029\u200Bbbbb", "\u200B\u200Bbbbb cc"];
    foreach (text; texts)
    {
        assert(prepare(e, fast, text, f).hasValue, text);
        assert(prepare(e, slow, text, f).hasValue, text);
        slow.dropChunkIndex();
        LineRange a, b;
        Cursor at;
        size_t general;
        for (;; ++general)
        {
            const more = nextLine(fast, 10, at, a);
            assert(more == nextLine(slow, 10, at, b), text);
            if (!more)
                break;
            assert(a.end == b.end && a.width == b.width && a.forced == b.forced, text);
            assert(lineText(fast, a).length && a.width > 0, text);
            at = a.end;
        }
        assert(countLines(fast, 10) == general, text);
    }
    assert(prepare(e, fast, "\u200Bbbbb", f).hasValue);
    assert(lines(e, fast, 10, buf) == "\u200Bbb|bb");
    assert(countLines(fast, 10) == 2);
    // Pre-wrap spaces are something to show: a break after them ends a
    // line, which they hang past (it reports no width).
    assert(prepare(e, fast, "  bbbb", f, PrepareOptions(whiteSpace: WhiteSpace.preWrap)).hasValue);
    LineRange line;
    assert(nextLine(fast, 15, Cursor.init, line) && line.end == Cursor(1, 0) && line.width == 0);
    assert(countLines(fast, 15) == 3);
}

// A NaN width fits nothing, as negative infinity: every path sets the least
// each line may hold, one cluster or one unbreakable piece.
@("text_layout.layout.nextLine.nanWidth")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared fast, slow;
    char[256] buf;
    assert(prepare(e, fast, "ab cd", f).hasValue && fast.chunked);
    assert(prepare(e, slow, "ab cd", f).hasValue);
    slow.dropChunkIndex();
    assert(lines(e, fast, float.nan, buf) == "a|b|c|d");
    assert(lines(e, slow, float.nan, buf) == "a|b|c|d");
    assert(countLines(fast, float.nan) == 4);
    assert(lineStats(fast, float.nan).lineCount == 4);
    assert(countLines(fast, -float.infinity) == 4);
    // A pre-wrap line's width stays a number.
    assert(prepare(e, slow, "a  b", f, PrepareOptions(whiteSpace: WhiteSpace.preWrap)).hasValue);
    LineRange line;
    for (Cursor at; nextLine(slow, float.nan, at, line); at = line.end)
        assert(line.width == line.width);
}

/*
Pre-wrap white space at a line's end hangs as CSS Text 3 §4.1.3 hangs it:
unconditionally where the line wraps (spaces and tabs alike, and a line of
nothing else reports no width), conditionally before a forced break or at
the paragraph's end, where it counts as far as it fits. Chromium and
Firefox both do: right-aligned, a wrapped line ends at its last letter,
and a line before a newline keeps its spaces' room.
*/
@("text_layout.layout.nextLine.preWrapSpacesHangAtWrap")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar
    Prepared p;
    const o = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    char[256] buf;
    LineRange line;
    // Spaces before a wrap: the line reports "abc" alone.
    assert(prepare(e, p, "abc   defgh", f, o).hasValue);
    assert(lines(e, p, 40, buf) == "abc|defgh");
    assert(nextLine(p, 40, Cursor.init, line) && !line.forced && line.width == 15);
    assert(lineRuns!((LineRun r) {})(p, line) == 15);
    assert(lineStats(p, 40).maxLineWidth == 25);
    // More spaces than the line is wide: the same.
    assert(prepare(e, p, "abc            defgh", f, o).hasValue);
    assert(nextLine(p, 40, Cursor.init, line) && line.end == Cursor(2, 0) && line.width == 15);
    // A tab before a wrap hangs too.
    assert(prepare(e, p, "abc\tdefghijk", f, o).hasValue);
    assert(nextLine(p, 50, Cursor.init, line) && !line.forced && line.width == 15);
    assert(lineRuns!((LineRun r) {})(p, line) == 15);
    // A line of spaces alone, wrapped: nothing to show, no width.
    assert(prepare(e, p, "  bbbb", f, o).hasValue);
    assert(nextLine(p, 15, Cursor.init, line) && line.end == Cursor(1, 0) && line.width == 0);
    // Before a newline, and at the paragraph's end, spaces count while they fit.
    assert(prepare(e, p, "abc   \nx", f, o).hasValue);
    assert(nextLine(p, 100, Cursor.init, line) && line.forced && line.width == 30);
    assert(nextLine(p, 20, Cursor.init, line) && line.forced && line.width == 20);
    assert(prepare(e, p, "abc   ", f, o).hasValue);
    assert(nextLine(p, 100, Cursor.init, line) && line.width == 30);
    assert(naturalWidth(p) == 30);
}

/*
A tab whose next stop is less than half a space away goes to the stop after
it, as Chromium and WebKit place tabs. (CSS Text 3 §4.2 and Firefox take
0.5ch; the fixed face's `0` is as wide as its space. The real-font test
`tabMinimumAdvanceIsHalfASpace` tells the two apart.)
*/
@("text_layout.layout.tabMinimumAdvance")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar: half a space is 2.5 px
    Prepared p;
    LineRange line;
    // Stops every 11.25 px: "ab" ends 1.25 px short of the first.
    assert(prepare(e, p, "ab\tc", f, PrepareOptions(whiteSpace: WhiteSpace.preWrap, tabSize: 2.25)).hasValue);
    assert(p.tabEnd(10) == 22.5 && p.tabEnd(8.75) == 11.25 && p.tabEnd(8.76) == 22.5 && p.tabEnd(0) == 11.25);
    assert(nextLine(p, 100, Cursor.init, line) && line.width == 27.5);
    assert(naturalWidth(p) == 27.5);
    assert(lineRuns!((LineRun r) {})(p, line) == 27.5);
}

// A pen exactly half a space short of a stop, give or take rounding, reaches
// it: `lineRuns` sums the pen in another order than layout, and picked the
// stop after where layout did not. (The property tests' case: 5.1 px
// scalars and stops every 12.75 px put a tab 10.2 px in, half a space short.)
@("text_layout.layout.tabMinimumAdvanceRounding")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar: half a space is 2.5 px
    Prepared p;
    assert(prepare(e, p, "ab\tc", f, PrepareOptions(whiteSpace: WhiteSpace.preWrap, tabSize: 2.5)).hasValue);
    assert(p.tabEnd(10) == 12.5);
    assert(p.tabEnd(10 + 1e-4f) == 12.5 && p.tabEnd(10 - 1e-4f) == 12.5);
    assert(p.tabEnd(10.1f) == 25);
}

/*
U+3000 IDEOGRAPHIC SPACE (and the other breaking space separators) at a
line's end hangs, as CSS Text 3 §4.1.3 hangs them: unconditionally where
the line wraps, so the ideograph before it (no break before U+3000, class
BA) stays on the line, and in `normal` at the paragraph's end too;
conditionally in `pre-wrap` before a forced break or at the paragraph's
end. Anywhere else it is shown: a paragraph's leading U+3000 indents it.
The chunks, the general path and `countLines` agree.
*/
@("text_layout.layout.nextLine.ideographicSpaceHangs")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 10 px an ideograph, U+3000 too
    Prepared fast, slow;
    char[256] buf;
    LineRange line;
    assert(prepare(e, fast, "中中　中中", f).hasValue && fast.chunked);
    assert(lines(e, fast, 25, buf) == "中中|中中");
    assert(nextLine(fast, 25, Cursor.init, line) && line.width == 20);
    assert(lineRuns!((LineRun r) {})(fast, line) == 20);
    assert(countLines(fast, 25) == 2);
    // At the paragraph's end, in `normal`: it hangs.
    assert(prepare(e, fast, "中　", f).hasValue);
    assert(nextLine(fast, 100, Cursor.init, line) && line.width == 10);
    assert(naturalWidth(fast) == 10);
    // At a line's start: shown.
    assert(prepare(e, fast, "　中", f).hasValue);
    assert(nextLine(fast, 100, Cursor.init, line) && line.width == 20);
    assert(naturalWidth(fast) == 20);
    // In `pre-wrap`: it hangs at a wrap, and counts while it fits at the end.
    const o = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    assert(prepare(e, slow, "中中　中中", f, o).hasValue);
    assert(lines(e, slow, 25, buf) == "中中|中中");
    assert(nextLine(slow, 25, Cursor.init, line) && line.width == 20);
    assert(prepare(e, slow, "中　", f, o).hasValue);
    assert(nextLine(slow, 100, Cursor.init, line) && line.width == 20);
    assert(nextLine(slow, 15, Cursor.init, line) && line.width == 15);
    assert(lineRuns!((LineRun r) {})(slow, line) == 15);
    // The chunks and the general path agree.
    static immutable texts = ["中中　中中　　中 a　b", "　中中　中", "a 　中　　",
        "中　」中"];
    foreach (text; texts)
    {
        assert(prepare(e, fast, text, f).hasValue && fast.chunked, text);
        assert(prepare(e, slow, text, f).hasValue, text);
        slow.dropChunkIndex();
        foreach (w; 1 .. 80)
        {
            LineRange a, b;
            size_t count;
            for (Cursor at;; at = a.end)
            {
                const more = nextLine(fast, w, at, a);
                assert(more == nextLine(slow, w, at, b), text);
                if (!more)
                    break;
                assert(a.start == b.start && a.end == b.end && a.width == b.width && a.forced == b.forced, text);
                assert(lineRuns!((LineRun r) {})(fast, a) == a.width, text);
                ++count;
            }
            assert(countLines(fast, w) == count, text);
            assert(lineStats(fast, w).lineCount == count, text);
        }
    }
}

// A line that wraps shows something. A hidden scalar (a bidi control, a
// variation selector), which may still advance, is held with what follows
// it before anything visible, whether it is a cluster of a word, a segment
// or an item of its own. (The property tests' minimised cases.)
@("text_layout.layout.nextLine.hiddenScalarsEndNoLine")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, hidden ones too
    Prepared p;
    char[256] buf;
    assert(prepare(e, p, "\u202A\u3002", f).hasValue);
    assert(lines(e, p, 0, buf) == "\u202A\u3002");
    InlineItem[2] items = [InlineItem.of("\uFE0F", f), InlineItem.of("\u092E", f)];
    assert(prepareInline(e, p, items[]).hasValue && p.flags[0] & SegmentFlag.hidden);
    assert(lines(e, p, 0, buf) == "\uFE0F\u092E");
    items = [InlineItem.of("\u2066", f), InlineItem.of("w", f)];
    assert(prepareInline(e, p, items[]).hasValue);
    assert(countLines(p, 0) == 1 && lineStats(p, 0).lineCount == 1);
    // After something visible, the line still ends where it may.
    assert(prepare(e, p, "a \u2066b", f).hasValue);
    assert(lines(e, p, 0, buf) == "a|\u2066b");
    // A hidden segment keeps a paragraph off the chunks, whose lines would end after it.
    assert(prepare(e, p, "a \u2066 b", f).hasValue && !p.chunked);
    assert(lines(e, p, 0, buf) == "a|\u2066 b");
}

/*
A hanging space separator's glyph hangs; the padding of an item it opens
does not (CSS Text 3 §4.1.3 hangs glyphs, never box decorations): the line
counts it wherever it sits, at a wrap, at the paragraph's end, before a tab.
`nextLine`, `naturalWidth` and `lineRuns` agree. (The property tests'
minimised cases: layout once charged the padding where `naturalWidth` did
not, and `lineRuns` placed a tab after the separator from a pen without it.)
*/
@("text_layout.layout.nextLine.hangingSeparatorPadding")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns, PaintOptions;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, 10 px an ideograph and U+3000
    Prepared p;
    LineRange line;
    const pre = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    float painted(in LineRange l) => lineRuns!((LineRun r) {})(p, l, PaintOptions(keepSpaces: true));
    // After an overflowing "e" and a break: the padded item starts the next line.
    InlineItem[2] wrapped = [InlineItem.of("e ", f), InlineItem.of("\u3000\u05E9", f, false, 40)];
    assert(prepareInline(e, p, wrapped[]).hasValue);
    assert(nextLine(p, 0, Cursor.init, line) && line.width == 5 && painted(line) == 5);
    assert(line.end == Cursor(2, 0));
    // After an overflowing ideograph with no break before it: it stays, and
    // the line counts the thin space before its padding too.
    InlineItem[2] kept = [InlineItem.of("文 ", f), InlineItem.of("　", f, false, 7.5)];
    assert(prepareInline(e, p, kept[]).hasValue);
    assert(nextLine(p, 0, Cursor.init, line) && line.width == 22.5 && painted(line) == 22.5);
    // Before a soft hyphen's hyphen, the padding counts too.
    InlineItem[2] hyphened = [InlineItem.of("́", f), InlineItem.of("　­د", f, false, 1)];
    assert(prepareInline(e, p, hyphened[]).hasValue);
    assert(nextLine(p, 15, Cursor.init, line) && line.hyphenated && line.width == 11 && painted(line) == 11);
    // White space narrowed past zero before the padding counts whole, as
    // anything before content does.
    Font tight = f;
    tight.letterSpacing = -12;
    InlineItem[2] narrowed = [InlineItem.of("oi ", tight), InlineItem.of("　", tight, false, 40)];
    assert(prepareInline(e, p, narrowed[]).hasValue);
    // "oi" -14, the space -7, the padding 40; U+3000 (-2) hangs.
    assert(nextLine(p, float.infinity, Cursor.init, line) && line.width == 19 && painted(line) == 19);
    // At the paragraph's end: the glyph hangs, the padding counts.
    InlineItem[1] alone = [InlineItem.of("\u3000", f, false, 1)];
    assert(prepareInline(e, p, alone[]).hasValue);
    assert(nextLine(p, float.infinity, Cursor.init, line) && line.width == 1 && painted(line) == 1);
    assert(naturalWidth(p) == 1);
    // Counted while it fits at a pre-wrap paragraph's end, the padding too.
    InlineItem[2] counted = [InlineItem.of("a", f), InlineItem.of("\u3000", f, false, 40)];
    assert(prepareInline(e, p, counted[], pre).hasValue);
    assert(nextLine(p, 100, Cursor.init, line) && line.width == 55 && painted(line) == 55);
    // Followed by a tab: its padding before it moving the tab's stop.
    InlineItem[1] tabbed = [InlineItem.of("\u3000\t\u0301", f, false, 7.5)];
    assert(prepareInline(e, p, tabbed[], pre).hasValue);
    assert(nextLine(p, 0, Cursor.init, line) && line.width == 45 && painted(line) == 45);
    assert(naturalWidth(p) == 45);
}

/*
Where a hanging space separator opens a padded item and the padding does
not fit, the line breaks before the item, as Chromium, Firefox and WebKit
do; were the padding to hang with the separator, the line would keep both.
Where it fits, the line counts it, the separator hanging after it.
*/
@("text_layout.layout.nextLine.hangingSeparatorPaddingFits")
@safe nothrow @nogc unittest
{
    import sparkles.text_layout.paint : LineRun, lineRuns;

    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, 10 px U+3000
    Prepared p;
    char[256] buf;
    InlineItem[2] items = [InlineItem.of("ab ", f), InlineItem.of("\u3000cd", f, false, 20)];
    assert(prepareInline(e, p, items[]).hasValue);
    // 15 + 20 > 30: "ab" alone, then the padding and the separator, then
    // "cd" with the padding again (it is charged on every line).
    assert(lines(e, p, 30, buf) == "ab||cd"); // a hanging separator is not in a line's text
    LineRange line;
    assert(nextLine(p, 30, Cursor.init, line) && line.width == 10);
    assert(nextLine(p, 30, line.end, line) && line.width == 20);
    assert(nextLine(p, 30, line.end, line) && line.width == 30);
    // 15 + 20 <= 40: the padding counts, the separator hangs.
    assert(lines(e, p, 40, buf) == "ab|cd");
    assert(nextLine(p, 40, Cursor.init, line) && line.width == 35);
    assert(lineRuns!((LineRun r) {})(p, line) == 35);
    assert(lineStats(p, 40) == LineStats(2, 35) && countLines(p, 30) == 3);
    // Without "cd", the padding counts at the paragraph's end too.
    InlineItem[2] last = [InlineItem.of("ab ", f), InlineItem.of("\u3000", f, false, 20)];
    assert(prepareInline(e, p, last[]).hasValue);
    assert(naturalWidth(p) == 35);
    assert(lines(e, p, 30, buf) == "ab|\u3000");
    // An ideograph before it allows no break before U+3000: the line
    // breaks at the opportunity before the ideograph.
    InlineItem[2] cjk = [InlineItem.of("\u4e2d\u4e2d", f), InlineItem.of("\u3000\u4e2d", f, false, 20)];
    assert(prepareInline(e, p, cjk[]).hasValue);
    assert(lines(e, p, 35, buf) == "\u4e2d|\u4e2d|\u4e2d");
    assert(lines(e, p, 40, buf) == "\u4e2d\u4e2d|\u4e2d");
}

/*
Min-content is the widest run between break opportunities: at that width no
line needs an emergency break (none ends inside a segment, none is wider),
and just below it one does. White space hanging at a wrap does not count, a
hanging separator's glyph neither, its item's padding does; a run of hidden
scalars, which ends no line, counts with the run after it.
*/
@("text_layout.prepare.minContent")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, 10 px an ideograph and U+3000
    Prepared p;
    // At `minContent` every line fits whole; 1 px less, some line does not.
    void fitsExactly(string what)
    {
        const m = p.minContent;
        LineRange line;
        for (Cursor at; nextLine(p, m, at, line); at = line.end)
            assert(line.end.cluster == 0 && line.width <= m, what);
        bool split;
        for (Cursor at; nextLine(p, m - 1, at, line); at = line.end)
            split |= line.end.cluster != 0 || line.width > m - 1;
        assert(split, what);
    }
    assert(prepare(e, p, "the quick brown fox", f).hasValue);
    assert(p.minContent == 25);
    assert(lineStats(p, 0).maxLineWidth == 5, "at 0 every word breaks between clusters");
    assert(prepare(e, p, "  lead  and trail  ", f).hasValue && p.minContent == 25);
    assert(prepare(e, p, "hy\u00ADphen\u00ADation", f).hasValue && p.minContent == 25); // "phen-"
    const pre = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    assert(prepare(e, p, "ab  cd", f, pre).hasValue && p.minContent == 10);
    // A tab before a wrap hangs, as pre-wrap spaces do.
    assert(prepare(e, p, "a\tb", f, pre).hasValue && p.minContent == 5);
    assert(prepare(e, p, "", f).hasValue && p.minContent == 0);
    InlineItem[2] items = [InlineItem.of("ab", f, true, 6), InlineItem.of(" cdef", f)];
    assert(prepareInline(e, p, items[]).hasValue && p.minContent == 20);
    fitsExactly("padded atom");
    // U+3000 hangs; the padding of the item it opens counts, on the line it
    // opens and again on the next ("cd" after the padding: 30).
    InlineItem[2] hanging = [InlineItem.of("ab ", f), InlineItem.of("\u3000cd", f, false, 20)];
    assert(prepareInline(e, p, hanging[]).hasValue && p.minContent == 30);
    fitsExactly("hanging separator");
    assert(prepare(e, p, "ab\u3000\u3000cdef", f).hasValue && p.minContent == 20);
    // A hidden scalar ends no line: it counts with what follows it.
    InlineItem[2] hidden = [InlineItem.of("\u2066", f), InlineItem.of("w", f)];
    assert(prepareInline(e, p, hidden[]).hasValue && p.minContent == 10);
    fitsExactly("hidden");
    // After white space alone, it joins that line, the white space then shown;
    // after a soft hyphen with nothing shown before it, no break is taken.
    // (The property tests' minimised cases.)
    assert(prepare(e, p, "\u2009 \u202C", f).hasValue && p.minContent == 15);
    fitsExactly("separator, space, hidden");
    assert(prepare(e, p, " \u2066", f, pre).hasValue && p.minContent == 10);
    fitsExactly("pre-wrap space, hidden");
    assert(prepare(e, p, "\t\u00ADl", f, pre).hasValue && p.minContent == 45);
    fitsExactly("tab, soft hyphen");
    // White space, then what shows nothing: the line goes on past every break.
    assert(prepare(e, p, " \u00AD\u202D", f, pre).hasValue);
    fitsExactly("pre-wrap space, soft hyphen, hidden");
    assert(prepare(e, p, "\t \t\u202D", f, pre).hasValue);
    fitsExactly("tabs, hidden");
    InlineItem[2] heldHidden = [InlineItem.of(" \u3000", f), InlineItem.of("\u200F", f)];
    assert(prepareInline(e, p, heldHidden[], pre).hasValue && p.minContent == 20);
    fitsExactly("space, ideographic space, hidden");
    // A line may start at a hidden segment after held white space, or after a
    // zero-width space: what follows counts from there.
    InlineItem[2] flag = [InlineItem.of("\u6587 \t \u202C", f), InlineItem.of("\U0001F1F8", f)];
    assert(prepareInline(e, p, flag[], PrepareOptions(whiteSpace: WhiteSpace.preWrap, tabSize: 0.001)).hasValue);
    assert(p.minContent == 15);
    fitsExactly("tab, hidden, flag");
    assert(prepare(e, p, "fie\u6587\u3072 \t\u200B\uFE0F\u200B\u00A0e\u0301\u0416eff", f, pre).hasValue);
    fitsExactly("tab, zero-width spaces, hidden");
    assert(prepare(e, p, "\u0915 \u3000 \u061C\rVy", f).hasValue);
    fitsExactly("ideographic space, hidden, carriage return");
    static immutable string[5] texts = ["a bb ccc dddd", "x\u200Bverylong y", "jump\u00ADing frogs",
        "\u4E2D\u6587\u3000ab cd\u3000", "a \u2066bcd e"];
    foreach (text; texts)
    {
        assert(prepare(e, p, text, f).hasValue);
        fitsExactly(text);
        assert(prepare(e, p, text, f, pre).hasValue);
        fitsExactly(text);
    }
}

/*
A budgeted count is the full count cut at the budget: on the chunk fast
path, on the general walker alone, and where the fast path hands lines to
the walker (a word wider than the line, a leading hanging separator, a
hidden scalar) and takes the next one back; in `pre-wrap`, on the walker.
*/
@("text_layout.layout.countLines.budget")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px per scalar, 10 px an ideograph and U+3000
    static immutable string[6] texts = ["the quick brown fox jumps over the lazy dog",
        "a extraordinarily long words interleave with short ones",
        "x\u200By\u200Bz overlongwordoverlongword q", "one",
        "\u4E2D\u4E2D\u3000\u4E2D\u4E2D\u3000\u3000\u4E2D a\u3000b", "a \u2066bcd efghijklmn \u2066 o"];
    static immutable PrepareOptions[2] modes = [PrepareOptions.init,
        PrepareOptions(whiteSpace: WhiteSpace.preWrap)];
    foreach (mode; modes)
        foreach (text; texts)
        {
            Prepared fast, slow;
            assert(prepare(e, fast, text, f, mode).hasValue);
            assert(prepare(e, slow, text, f, mode).hasValue);
            slow.dropChunkIndex();
            foreach (w; [0f, 7, 20, 33, 50, 64, 1000])
            {
                // The general walker alone, line by line (`nextLine` without the chunk index).
                size_t walked(size_t budget)
                {
                    size_t k;
                    LineRange line;
                    for (Cursor at; k < budget && nextLine(slow, w, at, line); at = line.end)
                        ++k;
                    return k;
                }
                const total = countLines(fast, w);
                assert(walked(size_t.max) == total, text);
                foreach (budget; 0 .. total + 3)
                {
                    const want = budget < total ? budget : total;
                    assert(countLines(fast, w, budget) == want, text);
                    assert(walked(budget) == want, text);
                }
            }
        }
}
