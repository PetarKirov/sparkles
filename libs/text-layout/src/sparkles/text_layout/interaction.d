/**
Where the text of a line is: its grapheme clusters in visual order, the caret
stops at their edges, and the stop nearest a point (text-layout SPEC TL-023 to
TL-025, TL-055).

Everything here is read from the paragraph and the lines broken from it, the
ones its painter draws; nothing is measured. Offsets are bytes of
`Prepared.text`; $(REF Prepared.sourceOf, sparkles,text_layout,prepare) says
which bytes of an item's own text those are.

A boundary between two clusters is one offset and up to two places: where a
line wraps, or where the direction of the text turns. $(REF WrapAffinity,
sparkles,base,text,wrap) tells them apart: `before` is the edge of the cluster
that ends at the offset, `after` the edge of the one that starts there.
*/
module sparkles.text_layout.interaction;

import sparkles.base.text.wrap : WrapAffinity;

import sparkles.text_layout.layout : LineRange;
import sparkles.text_layout.paint : LineRun, lineRuns, PaintOptions;
import sparkles.text_layout.prepare : noFace, Prepared, SegmentKind;

/// A grapheme cluster, or an object, on a line.
struct CaretCluster
{
    /// Its bytes in the prepared text.
    uint start, end;
    /// Its item, and its bidi level.
    size_t item;
    ubyte level; /// ditto
    /// Its left edge from the line's, and its advance, in pixels.
    float x = 0, width = 0;
    /// Whether an edge of it is a share of a glyph it has with another
    /// cluster (a ligature's, a kerned pair's) and not a place the face gave.
    bool estimated;

@safe pure nothrow @nogc const:

    /// Whether it reads right to left.
    bool rtl() => (level & 1) != 0;
    /// The edge it is read from, and the one it is read to.
    float leading() => rtl ? x + width : x;
    float trailing() => rtl ? x : x + width; /// ditto
}

/**
Calls `onCluster(CaretCluster)` for each cluster `line` shows, left to right:
its white space too, but what hangs at its end, and not a hyphen it broke at.
`options` as the painter gave `lineRuns`. Returns the line's visual width.
*/
float caretClusters(alias onCluster)(ref const Prepared p, in LineRange line, PaintOptions options = PaintOptions.init)
{
    options.keepSpaces = true;
    return lineRuns!((scope LineRun r) {
        if (r.hyphen)
            return;
        if (r.box)
            return onCluster(CaretCluster(r.start, p.itemInfo[r.item].end, r.item, r.level, r.x, r.width));
        const end = cast(uint)(r.start + r.text.length);
        if (r.face == noFace)
        {
            // White space: a tab, or spaces of one width.
            const each = r.width / r.text.length;
            foreach (k; 0 .. cast(uint) r.text.length)
            {
                const at = r.rtl ? end - 1 - k : r.start + k;
                onCluster(CaretCluster(at, at + 1, r.item, r.level, r.x + k * each, each));
            }
            return;
        }
        // The segment it is in, and its first cluster of it.
        size_t lo = 0, hi = p.length;
        while (lo + 1 < hi)
        {
            const mid = (lo + hi) / 2;
            if (p.starts[mid] <= r.start)
                lo = mid;
            else
                hi = mid;
        }
        const s = lo;
        // The first of its clusters that starts at `at` or later.
        uint clusterAt(uint at)
        {
            uint low = 0, high = p.clusterCount(s);
            while (low < high)
            {
                const mid = (low + high) / 2;
                if (p.clusterStart(s, mid) < at)
                    low = mid + 1;
                else
                    high = mid;
            }
            return low;
        }
        const first = clusterAt(r.start), last = clusterAt(end);
        const from = p.clusterPrefix(s, first);
        // A space separator hanging at the line's end has the room it is given.
        const whole = p.clusterPrefix(s, last) - from;
        const share = whole != 0 ? r.width / whole : 1;
        foreach (k; 0 .. last - first)
        {
            const c = r.rtl ? last - 1 - k : first + k;
            const a = (p.clusterPrefix(s, c) - from) * share, b = (p.clusterPrefix(s, c + 1) - from) * share;
            onCluster(CaretCluster(p.clusterStart(s, c), p.clusterStart(s, c + 1), r.item, r.level,
                r.x + (r.rtl ? r.width - b : a), b - a,
                !p.clusterBreakSafe(s, c) || !p.clusterBreakSafe(s, c + 1)));
        }
    })(p, line, options);
}

/// A caret stop: a boundary, which of its places, and where that is.
struct CaretStop
{
    uint at;                                  /// the offset
    WrapAffinity affinity = WrapAffinity.after; /// which cluster's edge
    float x = 0;                              /// from the line's left edge, in pixels
    ubyte level;                              /// the level of that cluster
    bool estimated;                           /// a share of a glyph, not a place the face gave
}

/**
The stop of `line` nearest `x`: of two as near, the left one, then the first
in the text. A line with nothing on it has one, at its start.
*/
CaretStop nearestStop(ref const Prepared p, in LineRange line, float x, PaintOptions options = PaintOptions.init)
    @safe nothrow @nogc
{
    auto best = emptyStop(p, line);
    float away = float.infinity;
    void offer(in CaretStop s)
    {
        const d = s.x > x ? s.x - x : x - s.x;
        if (d < away || d == away && (s.x < best.x || s.x == best.x && s.at < best.at))
        {
            best = s;
            away = d;
        }
    }
    cast(void) caretClusters!((CaretCluster c) {
        offer(CaretStop(c.start, WrapAffinity.after, c.leading, c.level, c.estimated));
        offer(CaretStop(c.end, WrapAffinity.before, c.trailing, c.level, c.estimated));
    })(p, line, options);
    return best;
}

/**
The stop at offset `at` of `line`, on the side `affinity` asks for where it has
two. An offset inside a cluster is its start's; one in white space that hangs
is the end of what the line shows. Null `found` where `at` is not on the line.
*/
CaretStop caretStop(ref const Prepared p, in LineRange line, uint at, WrapAffinity affinity, out bool found,
    PaintOptions options = PaintOptions.init) @safe nothrow @nogc
{
    auto best = emptyStop(p, line);
    const from = p.clusterStart(line.start.segment, line.start.cluster);
    const to = line.end.segment < p.length ? p.clusterStart(line.end.segment, line.end.cluster)
        : cast(uint) p.text.length;
    if (at < from || at > to)
        return best;
    found = true;
    // How well a stop answers: its own side, the other side, the last before.
    int rank;
    uint last;
    void offer(int r, in CaretStop s)
    {
        if (r > rank || r == 1 && rank == 1 && s.at >= last)
        {
            rank = r;
            last = s.at;
            best = s;
        }
    }
    cast(void) caretClusters!((CaretCluster c) {
        const leading = CaretStop(c.start, WrapAffinity.after, c.leading, c.level, c.estimated);
        const trailing = CaretStop(c.end, WrapAffinity.before, c.trailing, c.level, c.estimated);
        if (c.start <= at && at < c.end)
            offer(affinity == WrapAffinity.after ? 3 : 2, leading);
        if (c.end == at)
            offer(affinity == WrapAffinity.before ? 3 : 2, trailing);
        else if (c.end < at)
            offer(1, trailing);
    })(p, line, options);
    return best;
}

/**
Calls `onSpan(float left, float right)` for each stretch of `line` that shows
some of the bytes `from .. to`, left to right: more than one where the text
turns direction. White space that hangs shows nothing.
*/
void selectedSpans(alias onSpan)(ref const Prepared p, in LineRange line, uint from, uint to,
    PaintOptions options = PaintOptions.init)
{
    if (from >= to)
        return;
    float left = 0, right = 0;
    bool open;
    cast(void) caretClusters!((CaretCluster c) {
        const selected = c.start < to && c.end > from && c.width > 0;
        if (selected && open)
            right = c.x + c.width;
        else if (selected)
        {
            open = true;
            left = c.x;
            right = c.x + c.width;
        }
        else if (open && c.width > 0)
        {
            onSpan(left, right);
            open = false;
        }
    })(p, line, options);
    if (open)
        onSpan(left, right);
}

private CaretStop emptyStop(ref const Prepared p, in LineRange line) @safe pure nothrow @nogc
{
    const at = line.start.segment < p.length ? p.clusterStart(line.start.segment, line.start.cluster) : 0;
    return CaretStop(at, WrapAffinity.after, 0, p.length ? p.baseLevelAt(line.start.segment < p.length
        ? line.start.segment : p.length - 1) : p.baseLevel);
}

version (unittest)
{
    import sparkles.text_layout.font : fixedSetup, Font, TextEngine;
    import sparkles.text_layout.layout : Cursor, nextLine;
    import sparkles.text_layout.prepare : InlineItem, prepare, prepareInline, PrepareOptions, WhiteSpace;
}

///
@("text_layout.interaction.nearestStop")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f); // 5 px a letter
    Prepared p;
    assert(prepare(e, p, "ab cd", f).hasValue);
    LineRange line;
    assert(nextLine(p, 100, Cursor.init, line));
    assert(nearestStop(p, line, -9).at == 0 && nearestStop(p, line, 99).at == 5);
    assert(nearestStop(p, line, 7).at == 1 && nearestStop(p, line, 8).at == 2);
    assert(nearestStop(p, line, 7.5f).at == 1, "a tie is the left one's");

    // Where a line wraps, its last boundary is the next one's first.
    assert(nextLine(p, 10, Cursor.init, line));
    const end = nearestStop(p, line, 99);
    assert(end.at == 2 && end.affinity == WrapAffinity.before && end.x == 10);
}

/// Where the direction turns, one boundary is two places.
@("text_layout.interaction.bidiStops")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    assert(prepare(e, p, "ab אב", f).hasValue); // shown: a b _ ב א
    LineRange line;
    assert(nextLine(p, 100, Cursor.init, line));
    bool found;
    const before = caretStop(p, line, 3, WrapAffinity.before, found);
    assert(found && before.x == 15);
    const after = caretStop(p, line, 3, WrapAffinity.after, found);
    assert(found && after.x == 25 && after.level == 1);
    assert(caretStop(p, line, 5, WrapAffinity.after, found).x == 20);
    assert(nearestStop(p, line, 24).at == 3);

    // Selected across the turn: two stretches.
    float[2][3] spans;
    size_t n;
    selectedSpans!((float a, float b) { spans[n++] = [a, b]; })(p, line, 1, 5);
    assert(n == 2 && spans[0] == [5f, 15] && spans[1] == [20f, 25]);
}

@("text_layout.interaction.emptyAndHanging")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    const pre = PrepareOptions(whiteSpace: WhiteSpace.preWrap);
    assert(prepare(e, p, "a\n\nb", f, pre).hasValue);
    LineRange line;
    assert(nextLine(p, 100, Cursor.init, line) && nextLine(p, 100, line.end, line));
    const stop = nearestStop(p, line, 40);
    assert(stop.at == 2 && stop.x == 0, "a line with nothing on it");

    // In the white space a wrapped line hangs: at the end of what it shows.
    assert(prepare(e, p, "ab    cd", f, pre).hasValue);
    assert(nextLine(p, 10, Cursor.init, line));
    bool found;
    assert(caretStop(p, line, 4, WrapAffinity.after, found).x == 10 && found);
    cast(void) caretStop(p, line, 7, WrapAffinity.after, found);
    assert(!found, "the next line's");
}
