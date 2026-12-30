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
import sparkles.ui.geometry : Point, Rect;
import sparkles.ui.layout : childClipOf, Frame, unclipped;
import sparkles.ui.overlay.arena : floats;
import sparkles.ui.paragraph : ParagraphCluster, Paragraphs;
import sparkles.ui.state : cellOffsetAt = sourceOffsetAt, cellRects = selectionRects;
import sparkles.ui.widget : Visibility, Widget, WidgetTree;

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
    CellSpan[] result;
    foreach (r; cellRects(tree, frames, lo, hi))
        result ~= CellSpan(r.x, r.y, r.width, r.height);
    if (host is null || hi <= lo)
        return result;
    bool joins; // the cluster before was selected, on the same line of the same node
    uint line;
    eachParagraph(tree, frames, host, (in Widget node, in Rect inner, in Rect clip, in ParagraphCluster c) {
        if (c.line != line)
            joins = false;
        line = c.line;
        const range = sourceRange(node, c);
        if (range[0] < 0 || range[1] <= cast(long) lo || range[0] >= cast(long) hi)
        {
            joins = joins && c.width <= 0;
            return;
        }
        float left = inner.x + c.x, right = left + c.width, top = inner.y + c.top, bottom = top + c.height;
        left = left > clip.x ? left : clip.x;
        top = top > clip.y ? top : clip.y;
        right = right < float(clip.x) + clip.width ? right : float(clip.x) + clip.width;
        bottom = bottom < float(clip.y) + clip.height ? bottom : float(clip.y) + clip.height;
        if (right <= left || bottom <= top)
            return;
        if (joins)
            result[$ - 1].width = right - result[$ - 1].x;
        else
            result ~= CellSpan(left, top, right - left, bottom - top);
        joins = true;
    }, () { joins = false; });
    return result;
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
            (in ParagraphCluster c) => sink(node, inner, clip, c));
    });
}

// The paragraphs shown, in paint order, with their content rects and clips.
private void walk(in WidgetTree tree, in Frame[] frames,
    scope void delegate(uint idx, in Rect inner, in Rect clip) @safe visit)
{
    void at(uint idx, Rect clip)
    {
        ref const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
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
    import sparkles.ui.widget : Align, Builder, WidgetKind;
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
