/**
A pointer selection in hue's viewer (`SEL1`, `TBL1`, `TBL4`): which regime a
drag runs, and the anchors it keeps.

A drag starting on text selects a half-open range of source bytes: each end
is the byte under the pointer, or, over a decoration with no byte of its
own, its row's whole span. A drag starting on a table cell selects in that
table's grid: a character range inside one cell, else a rectangle of
cells, which Shift and Alt snap to whole rows or columns. The regime is
fixed when the drag starts, so a text drag that crosses a table selects it
character by character, like any other text.

Nothing here knows about pixels or cells: the viewer resolves what lies
under the pointer to a $(LREF SelectionHit) and hands it over.
*/
module selection_drag;

import sparkles.ui.components.table : GridHit;
import sparkles.ui.widget : WidgetTree;

/// Which selection regime a drag runs (`SEL`/`TBL`).
enum Regime
{
    none,
    text,
    table,
}

/// What lies under the pointer, as a selection sees it.
struct SelectionHit
{
    /// Something selectable is there.
    bool ok;
    /// It is a table cell; `tableIdx` and `cell` say which.
    bool table;
    /// The source bytes under the pointer, `[lo, hi)`; a character is
    /// the empty range at its first byte.
    long lo, hi;
    /// ditto
    int tableIdx;
    /// ditto
    GridHit cell;
}

/// The mouse selection: its regime, the live anchors, and the modifier
/// snapshot a table drag copies with.
struct SelectionDrag
{
    Regime regime;
    long anchorLo, anchorHi, headLo, headHi;
    int selTable = -1;
    GridHit tblAnchor, tblHead;
    bool tblShift, tblAlt;

    /// The selected source range's start.
    long selMin() const @safe pure nothrow @nogc
        => anchorLo < headLo ? anchorLo : headLo;

    /// ditto, its end
    long selMax() const @safe pure nothrow @nogc
        => anchorHi > headHi ? anchorHi : headHi;

    /// Whether there is a selection to copy: a non-empty source range, or
    /// cells in a table.
    bool active() const @safe pure nothrow @nogc
        => regime == Regime.text ? selMax > selMin
            : regime == Regime.table && selTable >= 0;

    /// A text selection of the source bytes `[lo, hi)`.
    static SelectionDrag ofSource(long lo, long hi) @safe pure nothrow @nogc
    {
        SelectionDrag d;
        d.regime = Regime.text;
        d.anchorLo = d.anchorHi = lo;
        d.headLo = d.headHi = hi;
        return d;
    }

    /**
    Begins a drag from the press's hit: `true` when a drag actually
    starts. The regime and anchors come from what was under the pointer;
    a miss clears the selection.
    */
    bool begin(in SelectionHit h) @safe pure nothrow @nogc
    {
        this = SelectionDrag.init;
        if (h.table)
        {
            regime = Regime.table;
            selTable = h.tableIdx;
            tblAnchor = tblHead = h.cell;
        }
        else if (h.ok)
        {
            regime = Regime.text;
            anchorLo = headLo = h.lo;
            anchorHi = headHi = h.hi;
        }
        return h.ok;
    }

    /// Extends the running drag with the hit now under the pointer. A
    /// table drag follows hits in $(B its own) table only and keeps the
    /// modifiers it copies with; a text drag extends over anything with a
    /// source span, a table's cells included, so a drag from outside
    /// sweeps across it.
    void extend(in SelectionHit h, bool shift, bool alt) @safe pure nothrow @nogc
    {
        if (regime == Regime.table && h.table && h.tableIdx == selTable)
        {
            tblHead = h.cell;
            tblShift = shift;
            tblAlt = alt;
        }
        else if (regime == Regime.text && h.ok)
        {
            headLo = h.lo;
            headHi = h.hi;
        }
    }
}

@("selection_drag.SelectionDrag.beginPicksTheRegime")
@safe pure nothrow @nogc
unittest
{
    SelectionDrag d;

    // A text hit: the anchors collapse onto the hit's span.
    assert(d.begin(SelectionHit(ok: true, lo: 10, hi: 14)));
    assert(d.regime == Regime.text);
    assert(d.selMin == 10 && d.selMax == 14);

    // A table hit: the drag binds to that table, modifiers reset.
    d.tblShift = true;
    assert(d.begin(SelectionHit(ok: true, table: true, tableIdx: 2,
        cell: GridHit(row: 1, col: 3))));
    assert(d.regime == Regime.table);
    assert(d.selTable == 2);
    assert(!d.tblShift && !d.tblAlt);

    // A miss clears it.
    assert(!d.begin(SelectionHit()));
    assert(d.regime == Regime.none && !d.active);
}

@("selection_drag.SelectionDrag.extendFollowsItsRegime")
@safe pure nothrow @nogc
unittest
{
    SelectionDrag d;

    // A table drag ignores hits in other tables...
    cast(void) d.begin(SelectionHit(ok: true, table: true, tableIdx: 1,
        cell: GridHit(row: 0, col: 0)));
    d.extend(SelectionHit(ok: true, table: true, tableIdx: 7,
        cell: GridHit(row: 9, col: 9)), true, false);
    assert(d.tblHead == GridHit(row: 0, col: 0) && !d.tblShift);
    // ...and follows its own, keeping the modifiers.
    d.extend(SelectionHit(ok: true, table: true, tableIdx: 1,
        cell: GridHit(row: 2, col: 4)), true, true);
    assert(d.tblHead == GridHit(row: 2, col: 4));
    assert(d.tblShift && d.tblAlt);

    // A text drag extends over any source span, a table's cells too.
    cast(void) d.begin(SelectionHit(ok: true, lo: 5, hi: 8));
    d.extend(SelectionHit(ok: true, table: true, tableIdx: 3, lo: 40, hi: 44),
        false, false);
    assert(d.selMax == 44, "a text drag sweeps across a table from outside");
}

@("selection_drag.SelectionDrag.backwardsDragNormalizes")
@safe pure nothrow @nogc
unittest
{
    // Dragging upward runs the anchors backwards; the range is
    // normalized when read, never by moving the anchors.
    SelectionDrag d;
    d.regime = Regime.text;
    d.anchorLo = 40; d.anchorHi = 45;
    d.headLo = 10; d.headHi = 15;
    assert(d.selMin == 10 && d.selMax == 45);

    // An empty range (a click without a drag) is no selection.
    assert(SelectionDrag.ofSource(7, 7).regime == Regime.text);
    assert(!SelectionDrag.ofSource(7, 7).active);
    assert(SelectionDrag.ofSource(7, 9).active);
}

/**
Gives a tree that has no one source a text domain of its own, and answers
that text.

A type popup's signature, docs and tags each point into a string of their
own, so their offsets cannot be compared. This re-keys every span that has a
source onto the text it shows, appended in paint order, so the identity
channel (`sourceOffsetAt`, `selectionRects`) selects in the popup character
by character, in whatever face it is drawn, and a selection copies a slice
of the result. A widget starts a new line unless it continues a row of
widgets, after a space where the row leaves a gap between them (one effect
chip and the next). A span with no source (a bullet, a collapsed run's marker) stays
out of it, as decorations stay out of a document's selection (`SEL2`).
*/
string ownTextDomain(ref WidgetTree tree) @safe pure nothrow
{
    import sparkles.ui.widget : WidgetKind;
    import sparkles.base.text.wrap : ProvenanceKind;

    char[] text;
    long lastParent = -1;
    void walk(uint idx, long parent, bool inRow, bool gapped)
    {
        auto node = &tree.nodes[idx];
        if (node.kind == WidgetKind.rich)
        {
            bool sourced;
            foreach (ref const s; node.spans)
                sourced = sourced || s.srcStart != size_t.max;
            if (sourced)
            {
                const continues = inRow && parent == lastParent;
                if (text.length)
                    text ~= continues ? (gapped ? " " : "") : "\n";
                auto spans = node.spans.dup;
                foreach (ref s; spans)
                    if (s.srcStart != size_t.max)
                    {
                        s.srcStart = text.length;
                        text ~= s.text;
                        s.srcEnd = text.length;
                        s.sourceRelation = ProvenanceKind.original;
                    }
                node.spans = spans;
                lastParent = parent;
            }
        }
        foreach (ci; node.children)
            walk(ci, idx, node.kind == WidgetKind.row, node.gap > 0);
    }
    if (tree.nodes.length)
        walk(tree.root, -1, false, false);
    return text.idup;
}

@("selection_drag.ownTextDomain.rekeysWhatIsShown")
@safe unittest
{
    import sparkles.ui.geometry : Point;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : selectionRects, sourceOffsetAt;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;
    import sparkles.ui.wrap : TextSpan;

    // A signature keyed into one string and docs into another, a bullet
    // with no source, and a row continued by a second run.
    auto b = Builder();
    const sig = b.add(Widget(kind: WidgetKind.rich, spans: [
        TextSpan("int ", srcStart: 0, srcEnd: 4),
        TextSpan("twice", srcStart: 4, srcEnd: 9)]));
    const bullet = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("• ")]));
    const a = b.add(Widget(kind: WidgetKind.rich, spans: [
        TextSpan("Doubles", srcStart: 120, srcEnd: 127)]));
    const c = b.add(Widget(kind: WidgetKind.rich, spans: [
        TextSpan(" it", srcStart: 300, srcEnd: 303)]));
    const docs = b.container(WidgetKind.row, [bullet, a, c]);
    auto tree = b.finish(b.container(WidgetKind.column, [sig, docs]));

    const text = ownTextDomain(tree);
    assert(text == "int twice\nDoubles it", text);

    auto frames = layout(tree);
    // Row 0 is the signature, row 1 the bullet and the docs run after it.
    assert(sourceOffsetAt(tree, frames, Point(4, 0)) == 4, "'t' of twice");
    assert(sourceOffsetAt(tree, frames, Point(2, 1)) == 10, "'D', past the bullet");
    assert(sourceOffsetAt(tree, frames, Point(0, 1)) == -1, "the bullet has none");
    const rs = selectionRects(tree, frames, 4, 13);
    assert(rs.length == 2 && rs[0].y == 0 && rs[1].y == 1);
    assert(text[4 .. 13] == "twice\nDou");
}

@("selection_drag.ownTextDomain.aGapIsASpace")
@safe unittest
{
    import sparkles.ui.widget : Builder, Widget, WidgetKind;
    import sparkles.ui.wrap : TextSpan;

    // Chips stand apart by the row's gap, not by a space of their own, so
    // the text puts one between them: a copy reads `@safe ✓ pure`.
    auto b = Builder();
    const safe = b.add(Widget(kind: WidgetKind.rich, spans: [
        TextSpan("@safe", srcStart: 0, srcEnd: 5)]));
    const pure_ = b.add(Widget(kind: WidgetKind.rich, spans: [
        TextSpan("✓ pure", srcStart: 0, srcEnd: 8)]));
    auto tree = b.finish(b.container(WidgetKind.row, [safe, pure_], gap: 1));
    assert(ownTextDomain(tree) == "@safe ✓ pure", ownTextDomain(tree));
}
