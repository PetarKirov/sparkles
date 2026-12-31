/**
Pointers and selections over paragraphs a host sets in its own faces (`STX24`,
`STX26`, `docs/specs/ui/shaped-text.md`).

$(REF sourceOffsetAt, sparkles,ui,state) and $(REF selectionRects,
sparkles,ui,state) answer in cells, from the spans layout put in the frames.
A paragraph's frame has none: its host keeps where every cluster is painted.
The functions here ask it, and answer for a whole tree, its cells included, so
a caller passes the host of its measurer (null: cells alone) and asks once.
*/
module sparkles.ui.paragraph_state;

import sparkles.base.text.wrap_plan : ProvenanceKind, WrapAffinity;
import sparkles.ui.geometry : Point, Rect, SizeSpec;
import sparkles.ui.layout : childClipOf, Frame, unclipped;
import sparkles.ui.overlay.arena : floats;
import sparkles.ui.paragraph : ParagraphCluster, Paragraphs;
import sparkles.ui.state : cellOffsetAt = sourceOffsetAt, cellRects = selectionRects;
import sparkles.ui.widget : Visibility, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : spanPaintAdvance;

@safe:

/**
Keeps the paragraphs `frames` name for this frame: what shows a layout made
in an earlier one calls it before it paints. False where any of them is gone
(its fonts changed, or its room was needed), and the tree must be laid out.
*/
bool keepParagraphs(in Frame[] frames, Paragraphs host)
{
    bool all = true;
    foreach (ref const f; frames)
        if (f.paragraph && (host is null || !host.keep(f.paragraph)))
            all = false;
    return all;
}

/**
The source byte of what is at (`x`, `y`), in cells and parts of cells of the
document, or -1: $(REF sourceOffsetAt, sparkles,ui,state), and in a paragraph
the cluster painted there. `after` answers where that cluster ends.
*/
long sourceOffsetAt(in WidgetTree tree, in Frame[] frames, Paragraphs host, float x, float y,
    WrapAffinity affinity = WrapAffinity.before)
{
    long found = -1;
    paragraphAt(tree, frames, host, x, y, (in Widget node, in Rect inner, in ParagraphCluster c) {
        if (x >= inner.x + c.x && x < inner.x + c.x + c.width
            && y >= inner.y + c.top && y < inner.y + c.top + c.height)
        {
            const range = sourceRange(node, c);
            found = affinity == WrapAffinity.before ? range[0] : range[1];
        }
    });
    return found >= 0 ? found : cellOffsetAt(tree, frames, cellOf(x, y), affinity);
}

/**
The source boundary a drag at (`x`, `y`) selects to: in a paragraph the edge of
a cluster nearest on the line there, also past the line's end; elsewhere the
start of the cell's cluster. -1 where nothing with a source is.
*/
long sourceBoundaryAt(in WidgetTree tree, in Frame[] frames, Paragraphs host, float x, float y)
{
    long found = -1;
    // The last line that starts above, or the first; then the nearest edge.
    float top = -float.infinity, away = float.infinity;
    paragraphAt(tree, frames, host, x, y, (in Widget node, in Rect inner, in ParagraphCluster c) {
        const range = sourceRange(node, c);
        if (range[0] < 0)
            return;
        const lineTop = c.line ? inner.y + c.top : -float.max;
        if (lineTop > y || lineTop < top)
            return;
        if (lineTop > top)
        {
            top = lineTop;
            away = float.infinity;
        }
        const left = inner.x + c.x, right = left + c.width;
        void offer(float edge, long at)
        {
            const d = edge > x ? edge - x : x - edge;
            if (d < away)
            {
                away = d;
                found = at;
            }
        }
        offer(left, range[c.rtl ? 1 : 0]);
        offer(right, range[c.rtl ? 0 : 1]);
    });
    return found >= 0 ? found : cellOffsetAt(tree, frames, cellOf(x, y));
}

/**
The source boundary a press or a drag at (`x`, `y`) anchors to, wherever in the
document it is (`SEL12`): $(LREF sourceBoundaryAt) over text; elsewhere the
nearest line's edge. On a line's row, beside it or in a gap of it, the edge
of the line nearer the pointer; between lines or past the last, the end of
the line above; above the first, the start of the line below. -1 only where
nothing shown has a source.

A selection domain (`SEL9`: one pane of a split diff) is the source range
`[domainLo, domainHi]`: only what is shown from it is found, so a press beside
the other pane's text, or a drag that strays into it, still anchors in this one.
*/
long sourceNearestAt(in WidgetTree tree, in Frame[] frames, Paragraphs host, float x, float y,
    size_t domainLo = 0, size_t domainHi = size_t.max)
{
    const direct = sourceBoundaryAt(tree, frames, host, x, y);
    if (direct >= 0 && direct >= domainLo && direct <= domainHi)
        return direct;
    long onRow = -1, above = -1, below = -1;
    float nearest = float.infinity;
    float aboveBottom = -float.infinity, aboveRight = -float.infinity;
    float belowTop = float.infinity, belowLeft = float.infinity;
    eachSourceLine(tree, frames, host, (in SourceLine l) {
        if (l.lo < domainLo || l.hi > domainHi)
            return;
        if (y >= l.top && y < l.bottom)
        {
            const away = x < l.left ? l.left - x : x > l.right ? x - l.right : 0;
            if (away < nearest)
            {
                nearest = away;
                onRow = x * 2 < l.left + l.right ? l.lo : l.hi;
            }
        }
        else if (l.bottom <= y)
        {
            if (l.bottom > aboveBottom || l.bottom == aboveBottom && l.right > aboveRight)
            {
                aboveBottom = l.bottom;
                aboveRight = l.right;
                above = l.hi;
            }
        }
        else if (l.top < belowTop || l.top == belowTop && l.left < belowLeft)
        {
            belowTop = l.top;
            belowLeft = l.left;
            below = l.lo;
        }
    });
    return onRow >= 0 ? onRow : above >= 0 ? above : below;
}

// One shown line of what has a source: its box, as much as shows, and the
// source bytes it starts and ends at.
private struct SourceLine
{
    float left = 0, right = 0, top = 0, bottom = 0;
    long lo = -1, hi = -1;
}

// Every line shown with a source: a cell node's wrapped lines, and the lines a
// paragraph `host` set.
private void eachSourceLine(in WidgetTree tree, in Frame[] frames, Paragraphs host,
    scope void delegate(in SourceLine) @safe sink)
{
    void offer(SourceLine l, in Rect clip)
    {
        l.left = l.left > clip.x ? l.left : clip.x;
        l.top = l.top > clip.y ? l.top : clip.y;
        l.right = l.right < float(clip.x) + clip.width ? l.right : float(clip.x) + clip.width;
        l.bottom = l.bottom < float(clip.y) + clip.height ? l.bottom : float(clip.y) + clip.height;
        if (l.lo >= 0 && l.right >= l.left && l.bottom > l.top)
            sink(l);
    }

    void at(uint idx, Rect clip)
    {
        ref const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible || frames[idx].overlayHidden)
            return;
        const inner = frames[idx].rect.deflate(node.padding);
        if (frames[idx].paragraph && host !is null)
        {
            SourceLine l;
            bool open;
            uint line;
            host.eachCluster(frames[idx].paragraph, inner.width, inner.height, node.alignX,
                (in ParagraphCluster c) {
                    if (open && c.line != line)
                    {
                        offer(l, clip);
                        l = SourceLine.init;
                    }
                    open = true;
                    line = c.line;
                    const range = sourceRange(node, c);
                    if (range[0] < 0)
                        return;
                    const left = inner.x + c.x, right = left + c.width;
                    if (l.lo < 0)
                        l = SourceLine(left, right, inner.y + c.top, inner.y + c.top + c.height,
                            range[0], range[1]);
                    l.left = left < l.left ? left : l.left;
                    l.right = right > l.right ? right : l.right;
                    l.lo = range[0] < l.lo ? range[0] : l.lo;
                    l.hi = range[1] > l.hi ? range[1] : l.hi;
                });
            if (open)
                offer(l, clip);
        }
        else if (node.kind == WidgetKind.rich)
            foreach (li, spans; frames[idx].paintSpanLines)
            {
                const x0 = inner.x + (li ? node.hangIndent : 0);
                const y0 = inner.y + cast(int) li * frames[idx].lineRows;
                SourceLine l = SourceLine(x0, x0, y0, y0 + frames[idx].lineRows);
                long width;
                foreach (ref const s; spans)
                {
                    width += spanPaintAdvance(s);
                    if (s.srcStart == size_t.max)
                        continue;
                    if (l.lo < 0 || cast(long) s.srcStart < l.lo)
                        l.lo = cast(long) s.srcStart;
                    if (cast(long) s.srcEnd > l.hi)
                        l.hi = cast(long) s.srcEnd;
                }
                l.right = x0 + width;
                offer(l, clip);
            }
        const childClip = childClipOf(node, frames[idx].rect, clip);
        foreach (ci; node.children)
            at(ci, floats(tree, ci) ? unclipped() : childClip);
    }

    if (tree.nodes.length)
        at(tree.root, unclipped());
}

/// A box in cells and parts of cells.
struct CellSpan
{
    float x = 0, y = 0, width = 0, height = 0;

    /// The whole cells it touches.
    Rect cells() const pure nothrow @nogc
    {
        // Float noise at an edge takes no cell.
        static int down(float v) => v >= 0 ? cast(int)(v + 1e-3f) : -cast(int)(1 - 1e-3f - v);
        static int up(float v) => -down(-v);
        return Rect(down(x), down(y), up(x + width) - down(x), up(y + height) - down(y));
    }
}

/**
Where the source bytes `[lo, hi)` are shown: $(REF selectionRects,
sparkles,ui,state), and in a paragraph the box of each stretch of a line, as
wide as its clusters are painted. Clipped as they are.
*/
CellSpan[] selectionSpans(in WidgetTree tree, in Frame[] frames, Paragraphs host, size_t lo, size_t hi)
{
    CellSpan[][1] result;
    selectionSpans(tree, frames, host, [[lo, hi]], result[]);
    return result[0];
}

/// ditto, for many `ranges` in one pass over the clusters: `result[i]` is the
/// boxes of `ranges[i]`. They are in order, none inside another.
void selectionSpans(in WidgetTree tree, in Frame[] frames, Paragraphs host, scope const(size_t[2])[] ranges,
    scope CellSpan[][] result)
in (ranges.length == result.length)
{
    foreach (i, ref const r; ranges)
    {
        result[i] = null;
        foreach (rect; cellRects(tree, frames, r[0], r[1]))
            result[i] ~= CellSpan(rect.x, rect.y, rect.width, rect.height);
    }
    if (host is null)
        return;
    // Each cluster shown has a number, one after the one it follows on its
    // line: a range's box grows by a cluster that follows its last.
    auto last = new size_t[ranges.length];
    size_t number = 1;
    uint line;
    eachParagraph(tree, frames, host, (in Widget node, in Rect inner, in Rect clip, in ParagraphCluster c) {
        if (c.line != line)
            ++number;
        line = c.line;
        if (c.width <= 0)
            return;
        ++number;
        const range = sourceRange(node, c);
        if (range[0] < 0)
            return;
        float left = inner.x + c.x, right = left + c.width, top = inner.y + c.top, bottom = top + c.height;
        left = left > clip.x ? left : clip.x;
        top = top > clip.y ? top : clip.y;
        right = right < float(clip.x) + clip.width ? right : float(clip.x) + clip.width;
        bottom = bottom < float(clip.y) + clip.height ? bottom : float(clip.y) + clip.height;
        if (right <= left || bottom <= top)
            return;
        // The first range that ends past it.
        size_t low = 0, high = ranges.length;
        while (low < high)
        {
            const mid = (low + high) / 2;
            if (cast(long) ranges[mid][1] <= range[0])
                low = mid + 1;
            else
                high = mid;
        }
        foreach (i; low .. ranges.length)
        {
            if (cast(long) ranges[i][0] >= range[1])
                break;
            if (ranges[i][0] >= ranges[i][1])
                continue;
            if (last[i] && last[i] + 1 == number)
                result[i][$ - 1].width = right - result[i][$ - 1].x;
            else
                result[i] ~= CellSpan(left, top, right - left, bottom - top);
            last[i] = number;
        }
    }, () { ++number; });
}

/// ditto, as the cells they touch.
Rect[] selectionRects(in WidgetTree tree, in Frame[] frames, Paragraphs host, size_t lo, size_t hi)
{
    if (host is null)
        return cellRects(tree, frames, lo, hi);
    Rect[] result;
    foreach (ref const s; selectionSpans(tree, frames, host, lo, hi))
        result ~= s.cells;
    return result;
}

/**
Where the $(REF TextCaret, sparkles,ui,widget) of node `index`, a paragraph
`host` set, stands: a box of no width, a line high. False where the node shows
none, or it is scrolled or clipped out of sight.
*/
bool caretSpan(in WidgetTree tree, in Frame[] frames, Paragraphs host, size_t index, out CellSpan box)
{
    if (host is null || index >= frames.length || tree.nodes[index].caret.span < 0 || !frames[index].paragraph)
        return false;
    ref const node = tree.nodes[index];
    const caret = node.caret;
    const inner = frames[index].rect.deflate(node.padding);
    // An empty paragraph has no cluster: its start, a row high.
    box = CellSpan(inner.x, inner.y, 0, 1);
    int best;
    host.eachCluster(frames[index].paragraph, inner.width, inner.height, node.alignX, (in ParagraphCluster c) {
        void offer(int rank, bool right)
        {
            if (rank <= best)
                return;
            best = rank;
            box = CellSpan(inner.x + c.x + (right ? c.width : 0), inner.y + c.top, 0, c.height);
        }
        const item = cast(int) c.item;
        if (item == caret.span && c.from == caret.at)
            offer(caret.before ? 3 : 4, c.rtl);
        if (item == caret.span && c.to == caret.at)
            offer(caret.before ? 4 : 3, !c.rtl);
        // Between two spans, the one before has the edge; past what hangs at
        // a line's end, the last cluster before it.
        else if (item < caret.span || item == caret.span && c.to < caret.at)
        {
            best = best < 2 ? 0 : best;
            offer(1, !c.rtl);
        }
    });
    Rect clip;
    if (!clipAt(tree, frames, index, clip) || box.x < clip.x || box.x > clip.x + clip.width)
        return false;
    // As much of its height as shows.
    const bottom = box.y + box.height < clip.y + clip.height ? box.y + box.height : clip.y + clip.height;
    box.y = box.y > clip.y ? box.y : clip.y;
    box.height = bottom - box.y;
    return box.height > 0;
}

/**
Gives each paragraph that crosses row `rows` of the surface only the rows above
it, so that, laid out again, its last line there ends in an ellipsis (`STX17`):
for a box shown in less room than it takes. False where none does.
*/
bool clampParagraphs(ref WidgetTree tree, in Frame[] frames, int rows) pure nothrow @nogc
{
    bool any;
    foreach (i, ref const f; frames)
        if (f.paragraph && f.rect.y < rows && f.rect.y + f.rect.height > rows)
        {
            tree.nodes[i].height = SizeSpec.fixed(rows - f.rect.y);
            any = true;
        }
    return any;
}

/// What of the surface node `index` may paint on, as its ancestors clip it;
/// false for one that is not shown.
bool clipAt(in WidgetTree tree, in Frame[] frames, size_t index, out Rect clip) pure nothrow @nogc
{
    bool at(uint idx, Rect outer)
    {
        ref const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible || frames[idx].overlayHidden)
            return false;
        if (idx == index)
        {
            clip = outer;
            return true;
        }
        const childClip = childClipOf(node, frames[idx].rect, outer);
        foreach (ci; node.children)
            if (at(ci, floats(tree, ci) ? unclipped() : childClip))
                return true;
        return false;
    }

    return tree.nodes.length && at(tree.root, unclipped());
}

private Point cellOf(float x, float y) pure nothrow @nogc
{
    static int down(float v) => v >= 0 ? cast(int) v : -cast(int)(-v) - (cast(int)(-v) < -v);
    return Point(down(x), down(y));
}

// The source bytes `c` shows of a span of `node`: its own where the span is a
// slice of the source, else the span's. -1 for one with none.
private long[2] sourceRange(in Widget node, in ParagraphCluster c) pure nothrow @nogc
{
    if (c.item >= node.spans.length)
        return [-1, -1];
    ref const s = node.spans[c.item];
    if (s.srcStart == size_t.max)
        return [-1, -1];
    if (s.sourceRelation == ProvenanceKind.original && s.srcEnd - s.srcStart == s.text.length)
        return [cast(long)(s.srcStart + c.from), cast(long)(s.srcStart + c.to)];
    return [cast(long) s.srcStart, cast(long) s.srcEnd];
}

// The clusters of the last painted paragraph whose rect holds (`x`, `y`).
private void paragraphAt(in WidgetTree tree, in Frame[] frames, Paragraphs host, float x, float y,
    scope void delegate(in Widget, in Rect inner, in ParagraphCluster) @safe sink)
{
    if (host is null)
        return;
    const p = cellOf(x, y);
    uint hit = uint.max;
    walk(tree, frames, (uint idx, in Rect inner, in Rect clip) {
        if (inner.contains(p) && clip.contains(p))
            hit = idx;
    });
    if (hit == uint.max)
        return;
    ref const node = tree.nodes[hit];
    const inner = frames[hit].rect.deflate(node.padding);
    host.eachCluster(frames[hit].paragraph, inner.width, inner.height, node.alignX,
        (in ParagraphCluster c) => sink(node, inner, c));
}

private void eachParagraph(in WidgetTree tree, in Frame[] frames, Paragraphs host,
    scope void delegate(in Widget, in Rect inner, in Rect clip, in ParagraphCluster) @safe sink,
    scope void delegate() @safe begin)
{
    walk(tree, frames, (uint idx, in Rect inner, in Rect clip) {
        // Only what may show, of what has a source.
        const visible = inner.intersection(clip);
        if (visible.empty)
            return;
        ref const node = tree.nodes[idx];
        bool sourced;
        foreach (ref const s; node.spans)
            sourced = sourced || s.srcStart != size_t.max;
        if (!sourced)
            return;
        begin();
        host.eachCluster(frames[idx].paragraph, inner.width, inner.height, node.alignX,
            (in ParagraphCluster c) => sink(node, inner, visible, c));
    });
}

// The paragraphs shown, in paint order, with their content rects and clips.
private void walk(in WidgetTree tree, in Frame[] frames,
    scope void delegate(uint idx, in Rect inner, in Rect clip) @safe visit)
{
    void at(uint idx, Rect clip)
    {
        ref const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible || frames[idx].overlayHidden)
            return;
        if (frames[idx].paragraph)
            visit(idx, frames[idx].rect.deflate(node.padding), clip);
        const childClip = childClipOf(node, frames[idx].rect, clip);
        foreach (ci; node.children)
            at(ci, floats(tree, ci) ? unclipped() : childClip);
    }

    if (tree.nodes.length)
        at(tree.root, unclipped());
}

version (unittest)
{
    import sparkles.ui.canvas : GlyphLine;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : DelegateMeasure, layout;
    import sparkles.ui.paragraph : ParagraphId;
    import sparkles.ui.state : documentRows;
    import sparkles.ui.widget : Align, Builder;
    import sparkles.ui.wrap : TextSpan, TextWrap;

    // A host that sets every wrapping rich node: half a cell a byte, broken
    // anywhere, on lines a row and a half apart.
    private final class HalfCells : Paragraphs
    {
        const(TextSpan)[][] spans;
        bool gone;

        const(ParagraphId)[] prepare(in WidgetTree tree)
        {
            auto ids = new ParagraphId[tree.nodes.length];
            spans = new const(TextSpan)[][tree.nodes.length];
            foreach (i, ref n; tree.nodes)
                if (n.kind == WidgetKind.rich && n.wrap != TextWrap.none)
                {
                    ids[i] = ParagraphId(cast(uint) i, 1);
                    foreach (ref const s; n.spans)
                        spans[i] ~= TextSpan(text: s.text.idup);
                }
            return ids;
        }

        private size_t bytes(ParagraphId id) const
        {
            size_t n;
            foreach (ref const s; spans[id.slot])
                n += s.text.length;
            return n;
        }

        int naturalCells(ParagraphId id) => cast(int)(bytes(id) + 1) / 2;
        int rows(ParagraphId id, int cells)
        {
            const lines = (bytes(id) + cells * 2 - 1) / (cells * 2);
            return cast(int)(lines * 3 + 1) / 2;
        }
        void eachRun(ParagraphId, int, int, Align, scope void delegate(size_t, in GlyphLine) @safe) {}
        void eachMark(ParagraphId, int, int, Align, size_t, size_t, size_t, scope void delegate(in GlyphLine) @safe) {}
        void eachCluster(ParagraphId id, int cells, int, Align, scope void delegate(in ParagraphCluster) @safe sink)
        {
            uint n;
            foreach (item, ref const s; spans[id.slot])
                foreach (uint k; 0 .. cast(uint) s.text.length)
                {
                    const line = n / (cells * 2);
                    sink(ParagraphCluster(item, k, k + 1, line, n % (cells * 2) / 2f, 0.5f, line * 1.5f, 1.5f));
                    ++n;
                }
        }
        bool keep(ParagraphId) => !gone;
    }

    // "abcdef" from byte 10, a synthetic mark, "ghij" from byte 20, above a
    // row of cells from byte 40.
    private WidgetTree sourced() @safe
    {
        auto b = Builder();
        const prose = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
            TextSpan(text: "abcdef", srcStart: 10, srcEnd: 16), TextSpan(text: "--"),
            TextSpan(text: "ghij", srcStart: 20, srcEnd: 24),
        ]));
        const cells = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan(text: "cells", srcStart: 40, srcEnd: 45)]));
        return b.finish(b.container(WidgetKind.column, [prose, cells]));
    }
}

@("ui.paragraphState.hitsAndSelections")
@safe unittest
{
    auto host = new HalfCells;
    DelegateMeasure m;
    m.paragraphs = host;
    const tree = sourced();
    // Four cells: "abcdef--" on the first line, "ghij" on the second, at row 1.5.
    const frames = layout(tree, Constraints(4, 20), m);

    assert(sourceOffsetAt(tree, frames, host, 1.1f, 0) == 12, "the letter, not its cell");
    assert(sourceOffsetAt(tree, frames, host, 1.6f, 0) == 13);
    assert(sourceOffsetAt(tree, frames, host, 1.6f, 0, WrapAffinity.after) == 14);
    assert(sourceOffsetAt(tree, frames, host, 0.1f, 1.6f) == 20, "the second line, where it starts");
    assert(sourceOffsetAt(tree, frames, host, 3.2f, 0) == -1, "a mark with no source");
    assert(sourceOffsetAt(tree, frames, host, 1.5f, 3.2f) == 41, "cells as ever");
    assert(sourceOffsetAt(tree, frames, null, 1.5f, 3.2f) == 41);

    // A drag selects to the nearest edge, and past a line's end to that end.
    assert(sourceBoundaryAt(tree, frames, host, 1.1f, 0) == 12);
    assert(sourceBoundaryAt(tree, frames, host, 1.4f, 0) == 13);
    assert(sourceBoundaryAt(tree, frames, host, 3.9f, 0) == 16, "past the mark");
    assert(sourceBoundaryAt(tree, frames, host, 3.9f, 2) == 24);

    // One box a line, as wide as its letters; what has no source parts it.
    assert(selectionSpans(tree, frames, host, 13, 22)
        == [CellSpan(1.5f, 0, 1.5f, 1.5f), CellSpan(0, 1.5f, 1, 1.5f)]);
    assert(selectionRects(tree, frames, host, 13, 16) == [Rect(1, 0, 2, 2)], "the cells it touches");
    assert(selectionSpans(tree, frames, host, 41, 43) == [CellSpan(1, 3, 2, 1)]);
    assert(selectionSpans(tree, frames, host, 13, 13) == null);

    // Many in one pass, as each alone; two that touch are two boxes.
    const size_t[2][] ranges = [[12, 14], [14, 15], [15, 22], [41, 43]];
    CellSpan[][4] all;
    selectionSpans(tree, frames, host, ranges, all[]);
    foreach (i, r; ranges)
        assert(all[i].length && all[i] == selectionSpans(tree, frames, host, r[0], r[1]));
}

/// A press off the text anchors to the nearest line's edge: beside a line on
/// its row, the end nearer; between lines and below the last, the end of the
/// line above; above the first, the start of the line below (`SEL12`).
@("ui.paragraphState.sourceNearestAt")
@safe unittest
{
    import sparkles.ui.geometry : Insets;

    auto b = Builder();
    const one = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan(text: "one", srcStart: 0, srcEnd: 3)]));
    const two = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan(text: "two", srcStart: 10, srcEnd: 13)]));
    auto tree = b.finish(b.container(WidgetKind.column, [one, two], padding: Insets(1, 0, 0, 2), gap: 1));
    DelegateMeasure m;
    const frames = layout(tree, Constraints(10, 10), m);
    // "one" at (2, 1), "two" at (2, 3).
    assert(sourceNearestAt(tree, frames, null, 3, 1) == 1, "on the text, as ever");
    assert(sourceNearestAt(tree, frames, null, 8, 1) == 3, "past its end");
    assert(sourceNearestAt(tree, frames, null, 0, 3) == 10, "before its start");
    assert(sourceNearestAt(tree, frames, null, 4, 2) == 3, "between, the line above's end");
    assert(sourceNearestAt(tree, frames, null, 4, 8) == 13, "below the last");
    assert(sourceNearestAt(tree, frames, null, 4, 0) == 0, "above the first");

    // In prose a host set, its lines as it set them: "ghij" ends at 2.
    auto host = new HalfCells;
    m.paragraphs = host;
    const prose = sourced();
    const set = layout(prose, Constraints(4, 20), m);
    assert(sourceNearestAt(prose, set, host, 3.5f, 2) == 24, "past a set line's end");
    assert(sourceNearestAt(prose, set, host, 1, 9) == 45, "below everything");
}

/// Within a selection domain (`SEL9`) only its own lines are found: beside
/// "one", in the domain of "two", the nearest is "two"'s start.
@("ui.paragraphState.sourceNearestAt.domain")
@safe unittest
{
    auto b = Builder();
    const one = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan(text: "one", srcStart: 0, srcEnd: 3)]));
    const two = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan(text: "two", srcStart: 10, srcEnd: 13)]));
    auto tree = b.finish(b.container(WidgetKind.row, [one, two], gap: 2));
    DelegateMeasure m;
    const frames = layout(tree, Constraints(20, 4), m);
    // "one" at x 0 .. 3, "two" at x 5 .. 8, on one row.
    assert(sourceNearestAt(tree, frames, null, 1, 0) == 1, "on its text, unconfined");
    assert(sourceNearestAt(tree, frames, null, 1, 0, 10, 13) == 10, "the other domain's text is not found");
    assert(sourceNearestAt(tree, frames, null, 6, 0, 0, 3) == 3, "from either side");
    assert(sourceNearestAt(tree, frames, null, 6, 0, 20, 30) == -1, "a domain nothing shows");
}

/// A caret scrolled or hidden out of sight is nowhere, and a paragraph cut at
/// a row is given what is above it.
@("ui.paragraphState.caretInSightAndClamp")
@safe unittest
{
    import sparkles.ui.widget : TextCaret, Visibility;

    auto host = new HalfCells;
    DelegateMeasure m;
    m.paragraphs = host;
    WidgetTree build(int scrolled)
    {
        Builder b;
        const line = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, caret: TextCaret(0, 1),
            spans: [TextSpan("abcdefgh", srcStart: 0, srcEnd: 8)]));
        return b.finish(b.add(Widget(kind: WidgetKind.column, children: [line], height: SizeSpec.fixed(3),
            clipY: true, childOffset: Point(0, scrolled))));
    }
    CellSpan box;
    auto tree = build(0);
    size_t line = tree.nodes[tree.root].children[0];
    assert(caretSpan(tree, layout(tree, Constraints(4, 20), m), host, line, box) && box.x == 0.5f);
    // Half of its line above the edge: the half that shows.
    auto half = build(1);
    assert(caretSpan(half, layout(half, Constraints(4, 20), m), host, line, box)
        && box.y == 0 && box.height == 0.5f);
    auto frames_ = layout(tree, Constraints(4, 20), m);
    frames_[tree.root].overlayHidden = true;
    assert(!caretSpan(tree, frames_, host, line, box) && sourceOffsetAt(tree, frames_, host, 0, 0) < 0);
    // Nor is a hidden overlay's row of cells anywhere.
    auto cells = sourced();
    auto shown = layout(cells, Constraints(4, 20), m);
    assert(sourceOffsetAt(cells, shown, host, 1.5f, 3.2f) == 41 && selectionSpans(cells, shown, host, 41, 43).length);
    shown[cells.root].overlayHidden = true;
    assert(sourceOffsetAt(cells, shown, host, 1.5f, 3.2f) < 0 && !selectionSpans(cells, shown, host, 41, 43).length);
    auto away = build(3);
    assert(!caretSpan(away, layout(away, Constraints(4, 20), m), host, line, box));
    tree.nodes[tree.root].visibility = Visibility.hidden;
    assert(!caretSpan(tree, layout(tree, Constraints(4, 20), m), host, line, box));

    auto tall = build(0);
    tall.nodes[tall.root].height = SizeSpec.init;
    const frames = layout(tall, Constraints(2, 20), m);
    const rows = frames[line].rect.height;
    assert(rows > 1 && !clampParagraphs(tall, frames, rows) && clampParagraphs(tall, frames, rows - 1));
    assert(layout(tall, Constraints(2, 20), m)[line].rect.height == rows - 1);
}

@("ui.paragraphState.documentRows")
@safe unittest
{
    auto host = new HalfCells;
    DelegateMeasure m;
    m.paragraphs = host;
    const tree = sourced();
    const frames = layout(tree, Constraints(4, 20), m);
    const rows = documentRows(tree, frames, host);
    assert(rows.length == 4);
    assert(rows[0].text == "abcdef--" && rows[0].sourceText == "abcdef");
    assert(rows[0].srcStart == 10 && rows[0].srcEnd == 16);
    assert(rows[1].text == "ghij" && rows[1].srcStart == 20 && rows[1].srcEnd == 24);
    assert(rows[2].text.length == 0 && rows[3].text == "cells");
}

@("ui.paragraphState.keepParagraphs")
@safe unittest
{
    auto host = new HalfCells;
    DelegateMeasure m;
    m.paragraphs = host;
    const frames = layout(sourced(), Constraints(4, 20), m);
    assert(keepParagraphs(frames, host));
    host.gone = true;
    assert(!keepParagraphs(frames, host) && !keepParagraphs(frames, null));
    assert(keepParagraphs(layout(sourced(), Constraints(4, 20)), null), "cells need no host");
}

@("ui.paragraphState.CellSpan.cells")
@safe pure nothrow @nogc unittest
{
    assert(CellSpan(1.5f, 0, 1, 1.5f).cells == Rect(1, 0, 2, 2));
    assert(CellSpan(2, 3, 4, 1).cells == Rect(2, 3, 4, 1));
    assert(CellSpan(-0.5f, 0, 1, 1).cells == Rect(-1, 0, 2, 1));
    assert(cellOf(-0.5f, 2.9f) == Point(-1, 2) && cellOf(-1, 0) == Point(-1, 0));
}
