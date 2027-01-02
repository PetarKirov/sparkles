/**
The editor's view (`EDR1`, `EDR2`, `EDR5`): an `EditorState` drawn through
the standard widget pipeline, alike on every backend.

Each logical line is one rich run. It is cut at every selection edge,
caret and read-only edge. Selected text paints on the `selection` slot,
read-only text on the read-only slot, and each caret is the `caret` slot's
`▏` where the primary range's head is, or every range's head with several.
Every span carries its source byte range, so the layout's hit test
(`sourceOffsetAt`) maps a pointer back to a text position, and the caret
is drawn where motion believes it is.

Specification: `docs/specs/ui/editor.md` §7.
*/
module sparkles.ui.components.editor;

import sparkles.base.term_style : UnderlineStyle;
import sparkles.input.events : CompositionStyle;
import sparkles.text_buffer.summary : Affinity;
import sparkles.text_buffer.text : Text;
import sparkles.ui.editor.selection : EditRange;
import core.time : MonoTime;
import sparkles.ui.editor.context : CaretTarget;
import sparkles.ui.editor.layout : LayoutContext, ParagraphLayout;
import sparkles.ui.editor.prose : ProseContext, proseLine;
import sparkles.ui.editor.state : EditorState, ReadOnlySpan;
import sparkles.ui.style : Slot;
import sparkles.ui.geometry : Point, SizeSpec;
import sparkles.ui.layout : Frame;
import sparkles.ui.widget : Builder, TextCaret, TextSpan, Widget, WidgetKind;

/// How an editor is drawn.
struct EditorViewOptions
{
    /// Draw carets: the editor has focus and the blink (`STM6`) is on.
    bool caretVisible = true;
    /// Shown, muted, while the text is empty.
    string placeholder;
    /// The editable text's slot.
    Slot textSlot = Slot.inherit;
    /// Read-only spans' slot, distinct from editable text (`EDR5`).
    Slot readOnlySlot = Slot.muted;
    /// Lines to show from `firstLine` (multi-line); 0 shows all.
    size_t visibleLines;
    /// The first line shown.
    size_t firstLine;
    /**
    Leave the caret to the host (ui-app `HST20`): no `▏` is inserted, so no
    character moves with the caret, and the caret line's node carries the
    primary caret's column in `caretColumn`. Only the primary caret is shown
    this way; while composing, the preedit's own caret is drawn as before.
    */
    bool hostCursor;
}

/// The caret glyph.
enum string caretGlyph = "▏";

/**
The spans of logical line `line` of `state`, or of its bytes `[from, to]`
only: a view drawing a few rows of a long line asks for their bytes, and
pays for them rather than for the line. While a composition is active the
whole line is produced, since a preedit stands for text wherever its range
begins. Text spans borrow nothing: they hold copies, so the tree outlives
the state.
*/
TextSpan[] editorLineSpans(in EditorState state, size_t line, in EditorViewOptions options,
    size_t from = 0, size_t to = size_t.max) @safe pure nothrow
{
    import sparkles.base.text.seek : nextGraphemeBoundary;

    const text = state.text;
    const lineStart = text.lineStart(line);
    const lineEnd = text.lineEnd(line);
    const whole = state.composition.active;
    const start = !whole && from > lineStart ? (from < lineEnd ? from : lineEnd) : lineStart;
    const end = !whole && to < lineEnd ? (to > start ? to : start) : lineEnd;
    // The line's own ranges; the others, however many, style nothing here.
    const near = state.selection.touching(start, end);
    const ranges = state.selection.ranges[near.first .. near.last];
    const several = state.selection.length > 1;
    const primaryIndex = state.selection.primaryIndex - near.first; // past `ranges` when elsewhere
    const composing = state.composition.active;

    // With the host's cursor (`HST20`) the primary caret needs no cut and
    // no glyph. A secondary caret marks the grapheme under it as a block, so
    // every caret is visible and still no character moves.
    bool secondaryBlock(size_t j, in EditRange r)
        => options.hostCursor && options.caretVisible && several && !composing && r.empty
            && j != primaryIndex && r.head < lineEnd;

    // Every place the styling can change, sorted and unique.
    size_t[] cuts = [start, end];
    foreach (j, r; ranges)
    {
        if (secondaryBlock(j, r))
            cuts ~= [r.head, nextGraphemeBoundary(text, r.head)];
        else if (!(options.hostCursor && r.empty))
            cuts ~= [r.start, r.end, r.head]; // the host's cursor needs no cut
    }
    foreach (span; state.readOnly[])
        cuts ~= [span.start, span.end];
    size_t[] inLine;
    foreach (c; cuts)
        if (c >= start && c <= end)
            inLine ~= c;
    sortUnique(inLine);

    // EDI3: while composing, each range shows the preedit in its place, and
    // the caret is the preedit's cursor (the host's, in host-cursor mode).
    TextSpan[] spans;
    foreach (i, at; inLine)
    {
        foreach (j, r; ranges)
            if (composing && r.start == at)
            {
                const caret = options.caretVisible && !options.hostCursor
                    && (several || j == primaryIndex);
                preeditSpans(state, options, caret, spans);
                break;
            }
            else if (!composing && options.caretVisible && !options.hostCursor && r.head == at
                && (several || j == primaryIndex))
            {
                spans ~= TextSpan(text: caretGlyph, slot: Slot.caret);
                break;
            }
        if (i + 1 == inLine.length)
            break;
        const next = inLine[i + 1];
        if (next == at || composing && insideRange(ranges, at, next))
            continue;
        auto bytes = new char[next - at];
        text.copyTo(at, next, bytes);
        auto span = TextSpan(text: bytes, slot: options.textSlot, srcStart: at, srcEnd: next);
        foreach (ro; state.readOnly[])
            if (at >= ro.start && next <= ro.end)
                span.slot = options.readOnlySlot;
        foreach (r; ranges)
            if (!r.empty && at >= r.start && next <= r.end)
            {
                span.slot = Slot.selection;
                span.paintBackground = true;
            }
        foreach (j, r; ranges)
            if (secondaryBlock(j, r) && at == r.head)
            {
                span.slot = Slot.caret;
                span.paintBackground = true;
            }
        spans ~= span;
    }
    return spans;
}

/// Whether `[from, to)` lies inside a non-empty range: text a composition
/// shows its preedit in place of.
private bool insideRange(scope const(EditRange)[] ranges, size_t from, size_t to)
    @safe pure nothrow @nogc
{
    foreach (r; ranges)
        if (!r.empty && from >= r.start && to <= r.end)
            return true;
    return false;
}

/**
The preedit's spans (`EDR1`), cut at its styled runs and its cursor: an
`underline` run is underlined, a `converted` one underlined twice, and a
`selected` one painted as a selection.
*/
private void preeditSpans(in EditorState state, in EditorViewOptions options, bool caret,
    ref TextSpan[] spans) @safe pure nothrow
{
    const composition = state.composition;
    size_t[] cuts = [0, composition.preedit.length, composition.cursor];
    foreach (run; composition.styled)
        cuts ~= [run.start, run.start + run.length];
    sortUnique(cuts);
    foreach (i, at; cuts)
    {
        if (caret && at == composition.cursor)
            spans ~= TextSpan(text: caretGlyph, slot: Slot.caret);
        if (i + 1 == cuts.length)
            break;
        const next = cuts[i + 1];
        auto bytes = new char[next - at];
        composition.preedit.copyTo(at, next, bytes);
        auto span = TextSpan(text: bytes, slot: options.textSlot);
        foreach (run; composition.styled)
            if (at >= run.start && next <= run.start + run.length)
                final switch (run.style)
                {
                case CompositionStyle.none:
                    break;
                case CompositionStyle.underline:
                    span.textStyle.underline = UnderlineStyle.single;
                    break;
                case CompositionStyle.converted:
                    span.textStyle.underline = UnderlineStyle.double_;
                    break;
                case CompositionStyle.selected:
                    span.slot = Slot.selection;
                    span.paintBackground = true;
                    break;
                }
        spans ~= span;
    }
}

/// One visual row of a laid-out line, ready to draw (`EAP17`).
struct VisualRow
{
    /// The row's index in its paragraph.
    size_t row;
    /// Its spans, left to right.
    TextSpan[] spans;
    /// Inserted spans (carets, a preedit) as `[stop, cells, hidden]`, left to
    /// right: drawn cells that are not the layout's, and the layout cells of
    /// the text a preedit hides in their place.
    size_t[3][] inserted;
    /// The primary caret's drawn column on this row, for the host's cursor
    /// (`HST20`): after the row's inserted cells and a preedit's cursor; -1
    /// where the caret is on another row.
    int caretColumn = -1;
}

/**
The visual rows of one logical line: `logical` (from `editorLineSpans` or a
decorated form of it, such as highlighted spans) projected onto `layout`.

Each cluster draws with the styling of the span covering its source bytes, in
the row's visual order; a right-to-left cluster is its own span, and a lone
mirrored scalar draws its L4 mirror. Spans without source bytes — carets and
a preedit — are drawn at the caret stop of their position, on the side of a
soft wrap or bidi boundary that the range's affinity names. A preedit stands
at its range's start, in place of the selected text it replaces.
*/
VisualRow[] visualRows(scope const(TextSpan)[] logical, in ParagraphLayout layout, in EditorState state,
    size_t firstRow = 0, size_t rowLimit = size_t.max) @safe pure nothrow
{
    import sparkles.text_buffer.summary : Affinity;

    static struct Group { size_t position; size_t first, last; size_t row, stop, hidden; Affinity affinity; }
    Group[] groups;
    size_t[] textSpans;
    const composing = state.composition.active;
    // Spans may cover only the rows asked for (`editorLineSpans`' window): an
    // inserted span before the first text span stands where that span starts.
    // A composition's spans are the whole line's, its preedit perhaps first.
    size_t cursor = layout.start;
    if (!composing)
        foreach (ref span; logical)
            if (span.srcStart != size_t.max && span.srcEnd - span.srcStart == span.text.length)
            {
                cursor = span.srcStart;
                break;
            }
    foreach (i, ref span; logical)
    {
        if (span.srcStart != size_t.max && span.srcEnd - span.srcStart == span.text.length)
        {
            textSpans ~= i;
            cursor = span.srcEnd;
            continue;
        }
        // Adjacent inserted spans (a preedit and its cursor) are one group.
        if (groups.length && groups[$ - 1].last == i)
        {
            groups[$ - 1].last = i + 1;
            continue;
        }
        Group g = Group(cursor, i, i + 1);
        const near = state.selection.touching(cursor, cursor);
        foreach (j; near.first .. near.last)
        {
            const r = state.selection.ranges[j];
            const primary = j == state.selection.primaryIndex;
            if (composing && r.start == cursor)
            {
                // The preedit replaces `[start, end)`: drawn from its start.
                g.affinity = r.empty ? r.affinity : Affinity.before;
                if (!r.empty)
                {
                    foreach (c; layout.clusters[])
                        if (c.start >= r.start && c.end <= r.end) g.hidden += c.cells;
                    cursor = r.end;
                }
                break;
            }
            if (!composing && r.head == cursor && (primary || g.affinity == Affinity.before))
                g.affinity = r.affinity;
        }
        groups ~= g;
    }
    foreach (ref g; groups)
    {
        g.row = layout.rowOf(g.position, g.affinity);
        g.stop = layout.stopOf(g.row, g.position, g.affinity);
    }

    // Where the primary caret is drawn: a preedit stands at its range's start.
    const primary = state.selection.primary;
    const caretAt = composing ? primary.start : primary.head;
    const caretAffinity = composing && !primary.empty ? Affinity.before : primary.affinity;
    size_t caretRow = size_t.max, caretStop;
    long preeditCells;
    if (caretAt >= layout.start && caretAt <= layout.end)
    {
        caretRow = layout.rowOf(caretAt, caretAffinity);
        caretStop = layout.stopOf(caretRow, caretAt, caretAffinity);
        if (composing)
        {
            auto before = new char[state.composition.cursor];
            state.composition.preedit.copyTo(0, before.length, before);
            preeditCells = textCells(before);
        }
    }

    VisualRow[] rows;
    // Only the rows asked for are projected: a long paragraph costs its window.
    const rowCount = layout.rows.length;
    const beginRow = firstRow < rowCount ? firstRow : rowCount;
    const endRow = rowLimit < rowCount - beginRow ? beginRow + rowLimit : rowCount;
    foreach (r; beginRow .. endRow)
    {
        VisualRow row;
        row.row = r;
        const count = layout.rows[r].last - layout.rows[r].first;
        size_t previous = size_t.max; // the logical span the last emitted LTR run came from
        void insertAt(size_t k)
        {
            foreach (g; groups)
                if (g.row == r && g.stop == k)
                {
                    size_t cells;
                    foreach (s; logical[g.first .. g.last])
                    {
                        row.spans ~= s;
                        cells += textCells(s.text);
                    }
                    row.inserted ~= [k, cells, g.hidden];
                    previous = size_t.max;
                }
        }
        foreach (k; 0 .. count)
        {
            insertAt(k);
            const cluster = layout.visualCluster(r, k);
            // The text span covering the cluster's first byte: text spans are
            // in source order, so the last one starting at or before it.
            size_t covering = size_t.max;
            {
                size_t lo = 0, hi = textSpans.length;
                while (lo < hi)
                {
                    const mid = (lo + hi) / 2;
                    if (logical[textSpans[mid]].srcStart <= cluster.start) lo = mid + 1;
                    else hi = mid;
                }
                if (lo && cluster.start < logical[textSpans[lo - 1]].srcEnd)
                    covering = textSpans[lo - 1];
            }
            if (covering == size_t.max)
            {
                previous = size_t.max;
                continue; // hidden: a preedit replaces it
            }
            const span = logical[covering];
            if (!cluster.rtl && previous == covering && row.spans.length
                && row.spans[$ - 1].srcEnd == cluster.start && cluster.end <= span.srcEnd)
            {
                auto last = &row.spans[$ - 1];
                last.text = span.text[last.srcStart - span.srcStart .. cluster.end - span.srcStart];
                last.srcEnd = cluster.end;
                continue;
            }
            TextSpan drawn = span;
            drawn.srcStart = cluster.start;
            drawn.srcEnd = cluster.end;
            if (cluster.mirrored)
                drawn.text = encodeScalar(cluster.mirrored);
            else if (cluster.end <= span.srcEnd)
                drawn.text = span.text[cluster.start - span.srcStart .. cluster.end - span.srcStart];
            else
            {
                // A cluster split between spans draws whole, styled as its start.
                char[] bytes = span.text[cluster.start - span.srcStart .. $].dup;
                foreach (t; textSpans)
                    if (logical[t].srcStart > span.srcStart && logical[t].srcStart < cluster.end)
                        bytes ~= logical[t].text[0 .. (cluster.end < logical[t].srcEnd ? cluster.end : logical[t].srcEnd)
                            - logical[t].srcStart];
                drawn.text = bytes;
            }
            row.spans ~= drawn;
            previous = cluster.rtl ? size_t.max : covering;
        }
        insertAt(count);
        // The primary caret's drawn column: its stop's cells, the inserted
        // cells left of it, and while composing the preedit's cursor.
        if (r == caretRow)
        {
            long x = layout.stopCells(r, caretStop);
            foreach (inserted; row.inserted)
                if (inserted[0] < caretStop) x += cast(long) inserted[1] - cast(long) inserted[2];
            row.caretColumn = cast(int)(x + preeditCells);
        }
        rows ~= row;
    }
    return rows;
}

/**
The layout column under drawn column `column` of `row`: inserted cells to
its left are not the layout's, text a preedit hides is, and a column inside
an inserted span is the stop it was inserted at.
*/
size_t layoutColumn(in VisualRow row, in ParagraphLayout layout, size_t column) @safe pure nothrow @nogc
    => layoutColumn(row.row, row.inserted, layout, column);

/// ditto, for row `row` of `layout` drawn with `inserted` (`VisualRow.inserted`).
size_t layoutColumn(size_t row, scope const(size_t[3])[] inserted, in ParagraphLayout layout, size_t column)
    @safe pure nothrow @nogc
{
    long shift; // drawn minus layout cells left of the column
    foreach (span; inserted)
    {
        const at = cast(long) layout.stopCells(row, span[0]) + shift;
        if (column < at)
            break;
        if (column < at + cast(long) span[1])
            return cast(size_t)(at - shift);
        shift += cast(long) span[1] - cast(long) span[2];
    }
    const result = cast(long) column - shift;
    return result < 0 ? 0 : cast(size_t) result;
}

/// One painted visual row (`EAP17`): its widget node, logical line, row in
/// that line's layout, inserted cells and the primary caret's column.
struct PaintedRow
{
    /// The row's node in the painted tree.
    size_t node;
    /// The logical line and its visual row.
    size_t line, row;
    /// `VisualRow.inserted`: drawn cells that are not the layout's.
    const(size_t[3])[] inserted;
    /// The primary caret's drawn column on this row, or -1 (`VisualRow.caretColumn`).
    int caretColumn = -1;
}

/**
The visual rows an editor painted, kept beside the committed frame so a
pointer or the input method is answered from what is on screen rather than
a second layout (`EAP17`, `EAP20`). The ledger answers only for the text and
wrap width it was laid out at (`answersFor`): a hit on rows of an older
revision would move the caret to a byte the user did not see.

A view that projects rows with `visualRows` records each with `add`; the
host keeps the ledger with the frames it lays out and asks `caretAtPoint`
for a press or drag, and `caretCell` for the input method's area.
*/
struct PaintedRows
{
    /// The rows, top to bottom.
    PaintedRow[] rows;
    /// The text and wrap width the rows were laid out at.
    Text source;
    /// ditto
    size_t wrapCells;

    /// Start a ledger for `source` laid out at `wrapCells`.
    static PaintedRows of(in Text source, size_t wrapCells) @safe pure nothrow @nogc
    {
        PaintedRows ledger;
        ledger.source = Text(source);
        ledger.wrapCells = wrapCells;
        return ledger;
    }

    /// Record `row` of logical line `line`, painted as tree node `node`.
    void add(size_t node, size_t line, in VisualRow row) @safe pure nothrow
    {
        rows ~= PaintedRow(node, line, row.row, row.inserted.dup, row.caretColumn);
    }

    /// Whether the rows were laid out for `text` at `wrapCells`.
    bool answersFor(in Text text, size_t wrapCells) const @safe pure nothrow @nogc
        => this.wrapCells == wrapCells && source == text;

    /**
    The index of the row nearest `point` vertically in `frames`, or
    `size_t.max`. With `exact` the point must lie on a row's band: a press
    lands on a row, a drag beyond the rows follows the nearest one.
    */
    size_t rowAt(scope const Frame[] frames, Point point, bool exact = false) const @safe pure nothrow @nogc
    {
        size_t chosen = size_t.max;
        long nearest = long.max;
        foreach (i, row; rows)
        {
            if (row.node >= frames.length) continue;
            const rect = frames[row.node].rect;
            const top = rect.origin.y, bottom = rect.origin.y + rect.size.height;
            const distance = point.y < top ? top - point.y : point.y >= bottom ? point.y - bottom + 1 : 0;
            if (distance < nearest) { nearest = distance; chosen = i; }
        }
        return chosen == size_t.max || nearest && exact ? size_t.max : chosen;
    }

    /**
    The caret under `point` (`EAP17`): the nearest painted row, its drawn
    column less the cells inserted left of it, and `context.caretAt` on
    that layout row, with the affinity that draws the caret on the hit's
    side of a soft wrap or bidi boundary. `false` when no row answers (see
    `rowAt`). The caller checks `answersFor` first.
    */
    bool caretAtPoint(ref LayoutContext context, in Text text, scope const Frame[] frames, Point point,
        bool exact, out CaretTarget at) const @safe pure nothrow @nogc
    {
        const index = rowAt(frames, point, exact);
        if (index == size_t.max) return false;
        const shown = rows[index];
        const origin = frames[shown.node].rect.origin;
        ref layout = context.paragraph(text, shown.line);
        const column = point.x <= origin.x ? 0 : layoutColumn(shown.row, shown.inserted, layout, point.x - origin.x);
        at = context.caretAt(text, layout.rows[shown.row].line, column);
        return true;
    }

    /**
    The primary caret's drawn cell, `[column, row, 1, 1]` in the frames'
    cells (`EDI6`, `EAP20`, ui-app `HST20`): the painted row carrying the
    host's cursor, so candidates sit beside the cursor as drawn, after any
    inserted cells and at a preedit's cursor. `false` when the caret's row
    is not painted.
    */
    bool caretCell(scope const Frame[] frames, out int[4] area) const @safe pure nothrow @nogc
    {
        foreach (shown; rows)
            if (shown.caretColumn >= 0 && shown.node < frames.length)
            {
                const origin = frames[shown.node].rect.origin;
                area = [origin.x + shown.caretColumn, origin.y, 1, 1];
                return true;
            }
        return false;
    }
}

/**
Press-and-drag selection (`EAP17`): a press fixes the anchor (the primary
range's own with `extend`, as Shift does) and every move selects from it
to the caret under the pointer, the caret keeping the hit's affinity.
*/
struct DragSelection
{
    /// A press began a selection that moves follow.
    bool active;
    /// Where the selection is anchored.
    size_t anchor;

    /// Begin at `at`; `extend` keeps `state`'s primary anchor.
    void press(in EditorState state, CaretTarget at, bool extend) @safe pure nothrow @nogc
    {
        anchor = extend ? state.selection.primary.anchor : at.position;
        active = true;
    }

    /// End the selection; later moves change nothing.
    void release() @safe pure nothrow @nogc { active = false; }

    /**
    Select from the anchor to `at` in `field` (an `EditorFieldOf`), placing
    the head on `at`'s side of a soft wrap or bidi boundary. Returns whether
    a selection was active.
    */
    bool moveTo(Field)(ref Field field, CaretTarget at, MonoTime now = MonoTime.init)
    {
        import sparkles.ui.editor.command : EditCommand;
        import sparkles.ui.editor.selection : SelectionSet;

        if (!active) return false;
        field.run(EditCommand.setRange(anchor, at.position), now);
        auto placed = field.state.selection.primary;
        if (field.state.selection.length == 1 && placed.head == at.position)
        {
            placed.affinity = at.affinity;
            field.state.selection = SelectionSet.single(placed);
        }
        return true;
    }
}

version (unittest)
{
    /// A field of `text` at `wrap` cells, painted row by row as the rows
    /// of one column; the ledger and the frames.
    private struct PaintedFixture
    {
        import sparkles.ui.editor.field : EditorFieldOf;

        EditorFieldOf!LayoutContext field;
        PaintedRows painted;
        Frame[] frames;

        static PaintedFixture of(string text, size_t wrap) @safe
        {
            import sparkles.ui.layout : layout;

            PaintedFixture f;
            f.field = typeof(f.field).make(text);
            f.field.context.options.wrapCells = wrap;
            Builder b;
            uint[] nodes;
            f.painted = PaintedRows.of(f.field.state.text, wrap);
            const options = EditorViewOptions(hostCursor: true);
            foreach (line; 0 .. f.field.state.text.lineCount)
            {
                ref paragraph = f.field.context.paragraph(f.field.state.text, line);
                foreach (row; visualRows(editorLineSpans(f.field.state, line, options), paragraph, f.field.state))
                {
                    const node = b.add(Widget(kind: WidgetKind.rich, spans: row.spans,
                        height: SizeSpec.fixed(1), caretColumn: row.caretColumn));
                    f.painted.add(node, line, row);
                    nodes ~= node;
                }
            }
            f.frames = layout(b.finish(b.add(Widget(kind: WidgetKind.column, children: nodes))));
            return f;
        }

        Point cell(size_t index, int column) const @safe pure nothrow @nogc
        {
            const origin = frames[painted.rows[index].node].rect.origin;
            return Point(origin.x + column, origin.y);
        }
    }
}

/// A click on a wrapped row resolves through that row's layout; a press
/// below the rows misses, a drag there follows the last row.
@("editor.view.paintedRows.caretAtPoint")
@safe unittest
{
    auto f = PaintedFixture.of("alpha beta gamma delta", 12);
    assert(f.painted.rows.length == 2 && f.painted.answersFor(f.field.state.text, 12));
    assert(!f.painted.answersFor(f.field.state.text, 13));
    CaretTarget at;
    assert(f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, f.cell(1, 2), true, at));
    assert(at.position == 13, "column 2 of `gamma delta`");
    const below = Point(f.cell(1, 0).x, f.cell(1, 0).y + 3);
    assert(!f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, below, true, at));
    assert(f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, below, false, at));
    assert(at.position == 11);
}

/// Right-to-left text: the hit's side of the bidi boundary decides the caret.
@("editor.view.paintedRows.bidi")
@safe unittest
{
    auto f = PaintedFixture.of("ab אב", 0);
    CaretTarget at;
    // Drawn `ab בא`: cell 4 is Alef, its left edge is after Bet (byte 5).
    assert(f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, f.cell(0, 4), true, at));
    assert(at.position == 5);
}

/// A press anchors, a drag extends, Shift keeps the old anchor, release ends.
@("editor.view.dragSelection")
@safe unittest
{
    auto f = PaintedFixture.of("alpha beta", 0);
    DragSelection drag;
    CaretTarget at;
    f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, f.cell(0, 1), true, at);
    drag.press(f.field.state, at, false);
    assert(drag.moveTo(f.field, at));
    f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, f.cell(0, 5), false, at);
    drag.moveTo(f.field, at);
    assert(f.field.state.selection.primary.anchor == 1 && f.field.state.selection.primary.head == 5);
    drag.release();
    f.painted.caretAtPoint(f.field.context, f.field.state.text, f.frames, f.cell(0, 8), true, at);
    assert(!drag.moveTo(f.field, at) && f.field.state.selection.primary.head == 5);
    drag.press(f.field.state, at, true);
    drag.moveTo(f.field, at);
    assert(f.field.state.selection.primary.anchor == 1 && f.field.state.selection.primary.head == 8);
}

/// The input method's cell is the host cursor's column on its painted row.
@("editor.view.paintedRows.caretCell")
@safe unittest
{
    auto f = PaintedFixture.of("alpha beta gamma", 8);
    int[4] area;
    assert(f.painted.caretCell(f.frames, area), "the caret ends the text");
    const last = f.painted.rows[$ - 1];
    const origin = f.frames[last.node].rect.origin;
    assert(area == [origin.x + last.caretColumn, origin.y, 1, 1] && last.caretColumn == 5);
    assert(!PaintedRows.init.caretCell(f.frames, area));
}

/// A source range painted over a line's text; see `sparkles.ui.editor.presentation`.
public import sparkles.ui.editor.presentation : TextMark;

/**
`logical` with `marks` painted: text spans are cut at mark edges and the
marked part fills its mark's background, keeping its syntax ink. Selected
text and carets keep their own slot, so a selection stays legible over a
match; where marks overlap, the later one wins. Inserted spans pass through.
*/
TextSpan[] markSpans(scope const(TextSpan)[] logical, scope const(TextMark)[] marks)
    @safe pure nothrow
{
    TextSpan[] result;
    foreach (ref span; logical)
    {
        const isText = span.srcStart != size_t.max && span.srcEnd - span.srcStart == span.text.length;
        bool touched;
        foreach (m; marks)
            touched |= m.start < m.end && m.start < span.srcEnd && m.end > span.srcStart;
        if (!isText || !touched || span.slot == Slot.selection || span.slot == Slot.caret)
        {
            result ~= span;
            continue;
        }
        size_t[] cuts = [span.srcStart, span.srcEnd];
        foreach (m; marks)
        {
            if (m.start > span.srcStart && m.start < span.srcEnd) cuts ~= m.start;
            if (m.end > span.srcStart && m.end < span.srcEnd) cuts ~= m.end;
        }
        sortUnique(cuts);
        foreach (i; 0 .. cuts.length - 1)
        {
            TextSpan piece = span;
            piece.text = span.text[cuts[i] - span.srcStart .. cuts[i + 1] - span.srcStart];
            piece.srcStart = cuts[i];
            piece.srcEnd = cuts[i + 1];
            foreach (m; marks)
                if (m.start < m.end && m.start <= cuts[i] && cuts[i + 1] <= m.end)
                {
                    piece.slot = m.slot;
                    piece.paintBackground = true;
                    piece.hasBg = false;
                }
            result ~= piece;
        }
    }
    return result;
}

/// A match paints its bytes and keeps syntax ink; a selection stays on top.
@("editor.view.markSpans")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.testing : parse;
    auto state = parse("[ab]cdef|");
    TextMark[2] marks = [TextMark(1, 3), TextMark(4, 5, Slot.error)];
    auto logical = editorLineSpans(state, 0, EditorViewOptions(hostCursor: true));
    logical[$ - 1].hasFg = true;
    const spans = markSpans(logical, marks[]);
    string drawn;
    foreach (s; spans)
        drawn ~= s.slot == Slot.selection ? "[" ~ s.text ~ "]"
            : s.slot == Slot.highlight ? "{" ~ s.text ~ "}"
            : s.slot == Slot.error ? "<" ~ s.text ~ ">" : s.text;
    assert(drawn == "[ab]{c}d<e>f", drawn);
    foreach (s; spans)
        if (s.slot == Slot.error) assert(s.hasFg && s.paintBackground);
}

/**
Indentation guides on the first row of a left-to-right line (`EAP5`): each
leading space at an indentation stop (`0`, `width`, `2 * width`, …) before the
line's first other character draws `glyph` in `slot`. The glyph is one cell
and keeps its source bytes, so no text moves and hits are unchanged. A tab, a
preedit or any other character ends the leading run.
*/
void drawIndentGuides(ref VisualRow row, in ParagraphLayout layout, size_t width,
    Slot slot = Slot.textDisabled, string glyph = "│") @safe pure nothrow
{
    if (row.row != 0 || layout.rtl || width == 0)
        return;
    TextSpan[] spans;
    size_t column;
    bool leading = true;
    foreach (ref span; row.spans)
    {
        if (!leading || span.srcStart == size_t.max || span.srcEnd - span.srcStart != span.text.length)
        {
            leading = false;
            spans ~= span;
            continue;
        }
        size_t blanks;
        while (blanks < span.text.length && span.text[blanks] == ' ') ++blanks;
        size_t from;
        foreach (i; 0 .. blanks)
        {
            if ((column + i) % width != 0)
                continue;
            if (i > from)
                spans ~= piece(span, from, i);
            auto guide = piece(span, i, i + 1);
            guide.text = glyph;
            guide.slot = slot;
            guide.hasFg = false;
            guide.srcEnd = guide.srcStart + 1;
            spans ~= guide;
            from = i + 1;
        }
        if (from < span.text.length)
            spans ~= piece(span, from, span.text.length);
        column += blanks;
        leading = blanks == span.text.length;
    }
    row.spans = spans;
}

private TextSpan piece(return scope const TextSpan span, size_t from, size_t to) @safe pure nothrow @nogc
{
    TextSpan result = span;
    result.text = span.text[from .. to];
    result.srcStart = span.srcStart + from;
    result.srcEnd = span.srcStart + to;
    return result;
}

/// Spans for only the bytes of the rows drawn draw those rows as the whole
/// line's spans do: selections and carets cut at row edges, caret glyphs
/// and the host's caret column alike.
@("editor.view.windowedSpansDrawTheSameRows")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.selection : SelectionSet;
    import sparkles.ui.editor.testing : parse;
    import std.conv : text;

    static string drawn(in VisualRow[] rows)
    {
        string result;
        foreach (ref row; rows)
        {
            result ~= "|";
            foreach (s; row.spans)
                result ~= s.slot == Slot.selection ? "[" ~ s.text ~ "]"
                    : s.slot == Slot.caret ? "<" ~ s.text ~ ">" : s.text;
            foreach (i; row.inserted)
                result ~= text("@", i[0], ",", i[1], ",", i[2]);
            if (row.caretColumn >= 0)
                result ~= text("^", row.caretColumn);
        }
        return result;
    }

    // A caret at every byte, a row's first among them, and selections across
    // row edges.
    enum line = "alpha beta gamma delta epsilon zeta eta theta";
    string[] cases = ["alpha beta [gamma delta] epsilon| zeta eta| theta iota kappa lambda",
        "alpha [beta gamma delta epsilon zeta eta theta] iota"];
    foreach (at; 0 .. line.length + 1)
        cases ~= line[0 .. at] ~ "|" ~ line[at .. $];
    foreach (marked; cases)
        foreach (hostCursor; [false, true])
        foreach (affinity; [Affinity.before, Affinity.after])
        {
            auto state = parse(marked);
            // `after` puts a caret at a soft wrap on the next row: at the
            // first byte of a window that starts there.
            EditRange[] ranges = state.selection.ranges.dup;
            foreach (ref r; ranges)
                r.affinity = affinity;
            state.selection = SelectionSet.of(ranges, state.selection.primaryIndex);
            const options = EditorViewOptions(hostCursor: hostCursor, caretVisible: true);
            const layout = ParagraphLayout.of(state.text, 0, LayoutOptions(wrapCells: 8));
            assert(layout.rows.length > 4);
            const whole = editorLineSpans(state, 0, options);
            foreach (first; 0 .. layout.rows.length)
                foreach (limit; 1 .. layout.rows.length - first + 1)
                {
                    const window = layout.rowBytes(first, limit);
                    const part = editorLineSpans(state, 0, options, window[0], window[1]);
                    // The spans hold only the window's bytes, each at most once.
                    size_t bytes;
                    foreach (ref span; part)
                        if (span.srcStart != size_t.max)
                        {
                            assert(window[0] <= span.srcStart && span.srcEnd <= window[1], marked);
                            bytes += span.srcEnd - span.srcStart;
                        }
                    assert(bytes <= window[1] - window[0], marked);
                    assert(drawn(visualRows(part, layout, state, first, limit))
                        == drawn(visualRows(whole, layout, state, first, limit)), marked);
                }
        }
}

/// Guides stand at each stop of the leading spaces; text keeps its columns.
@("editor.view.indentGuides")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.testing : parse;
    auto state = parse("|      x  y");
    const layout = ParagraphLayout.of(state.text, 0, LayoutOptions.init);
    auto rows = visualRows(editorLineSpans(state, 0, EditorViewOptions(hostCursor: true)), layout, state);
    drawIndentGuides(rows[0], layout, 4);
    string drawn;
    size_t cells;
    foreach (s; rows[0].spans)
    {
        drawn ~= s.text;
        cells += s.srcEnd - s.srcStart;
    }
    assert(drawn == "│   │ x  y", drawn);
    assert(cells == 10);
}

/// A preedit replacing selected text: hits past it land on the text after
/// the hidden selection.
@("editor.view.visualRows.compositionHidesSelection")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.testing : parse;

    auto state = parse("a[bc]d");
    state.composition.preedit = Text("にほ");
    state.composition.cursor = 3;
    const layout = ParagraphLayout.of(state.text, 0, LayoutOptions.init);
    const rows = visualRows(editorLineSpans(state, 0, EditorViewOptions.init), layout, state);
    string drawn;
    foreach (s; rows[0].spans) drawn ~= s.text;
    assert(drawn == "aに" ~ caretGlyph ~ "ほd", drawn);
    assert(rows[0].inserted == [[1, 5, 2]]);
    // Drawn cell 6 is `d`: layout column 3.
    assert(layoutColumn(rows[0], layout, 6) == 3);
    assert(layoutColumn(rows[0], layout, 3) == 1, "inside the preedit: its stop");
}

private size_t textCells(scope const(char)[] text) @safe pure nothrow
{
    import sparkles.base.text.seek : nextGraphemeBoundary;
    import sparkles.ui.editor.context : clusterCells;

    const whole = Text(text);
    size_t cells;
    for (size_t at; at < text.length;)
    {
        const next = nextGraphemeBoundary(text, at);
        cells += clusterCells(whole, at, next);
        at = next;
    }
    return cells;
}

private string encodeScalar(dchar c) @safe pure nothrow
{
    char[] bytes;
    if (c < 0x80)
        bytes = [cast(char) c];
    else if (c < 0x800)
        bytes = [cast(char)(0xC0 | c >> 6), cast(char)(0x80 | c & 0x3F)];
    else if (c < 0x10000)
        bytes = [cast(char)(0xE0 | c >> 12), cast(char)(0x80 | c >> 6 & 0x3F), cast(char)(0x80 | c & 0x3F)];
    else
        bytes = [cast(char)(0xF0 | c >> 18), cast(char)(0x80 | c >> 12 & 0x3F),
            cast(char)(0x80 | c >> 6 & 0x3F), cast(char)(0x80 | c & 0x3F)];
    return (() @trusted => cast(string) bytes)(); // unique and never written again
}

/// A mixed row draws Bet left of Alef, and the caret at its affinity's side.
@("editor.view.visualRows.mixed")
@safe pure nothrow unittest
{
    import sparkles.text_buffer.summary : Affinity;
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.selection : SelectionSet;

    auto state = EditorState.create("ab אב");
    state.selection = SelectionSet.single(EditRange(3, 3, Affinity.after));
    const layout = ParagraphLayout.of(state.text, 0, LayoutOptions.init);
    const rows = visualRows(editorLineSpans(state, 0, EditorViewOptions.init), layout, state);
    assert(rows.length == 1);
    string drawn;
    foreach (s; rows[0].spans)
        drawn ~= s.text;
    // Byte 3 after: before Alef, which is drawn rightmost.
    assert(drawn == "ab בא" ~ caretGlyph, drawn);
    assert(rows[0].inserted == [[5, 1, 0]]);
    assert(layoutColumn(rows[0], layout, 6) == 5);
    // Before: after the space.
    state.selection = SelectionSet.single(EditRange(3, 3, Affinity.before));
    drawn = null;
    foreach (s; visualRows(editorLineSpans(state, 0, EditorViewOptions.init), layout, state)[0].spans)
        drawn ~= s.text;
    assert(drawn == "ab " ~ caretGlyph ~ "בא", drawn);
}

/// Wrapped rows each draw their own clusters; selection styling follows the bytes.
@("editor.view.visualRows.wrapped")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.selection : SelectionSet;

    auto state = EditorState.create("aaa bbb");
    state.selection = SelectionSet.single(EditRange(2, 5));
    const layout = ParagraphLayout.of(state.text, 0, LayoutOptions(4));
    const rows = visualRows(editorLineSpans(state, 0, EditorViewOptions.init), layout, state);
    assert(rows.length == 2);
    string first, second;
    foreach (s; rows[0].spans) first ~= s.text ~ (s.slot == Slot.selection ? "#" : "") ~ "|";
    foreach (s; rows[1].spans) second ~= s.text ~ (s.slot == Slot.selection ? "#" : "") ~ "|";
    assert(first == "aa|a #|", first);
    assert(second == "b#|" ~ caretGlyph ~ "|bb|", second);
}

/// The editor as one node: a rich run for a single line, else a column of
/// them from `options.firstLine`.
uint editorView(ref Builder b, in EditorState state, EditorViewOptions options = EditorViewOptions.init)
    @safe
{
    if (state.text.length == 0 && !state.composition.active && options.placeholder.length)
    {
        TextSpan[] spans;
        if (options.caretVisible && !options.hostCursor)
            spans ~= TextSpan(text: caretGlyph, slot: Slot.caret);
        spans ~= TextSpan(text: options.placeholder, slot: Slot.muted);
        // The host's cursor stands before the placeholder, at column 0.
        return b.add(Widget(kind: WidgetKind.rich, spans: spans, width: SizeSpec.grow(),
            caretColumn: options.hostCursor && options.caretVisible ? 0 : -1));
    }
    const lines = state.text.lineCount;
    const caretLine = state.text.lineOf(state.selection.primary.head);
    // The host's cursor (`HST20`) goes on the caret's line, at its column.
    Widget row(size_t line)
    {
        auto w = Widget(kind: WidgetKind.rich, spans: editorLineSpans(state, line, options),
            width: SizeSpec.grow());
        if (options.hostCursor && options.caretVisible && !state.composition.active
            && line == caretLine)
            w.caretColumn = caretColumnOf(state);
        return w;
    }

    if (lines == 1)
        return b.add(row(0));
    const first = options.firstLine < lines ? options.firstLine : lines - 1;
    const last = options.visibleLines && first + options.visibleLines < lines
        ? first + options.visibleLines : lines;
    uint[] rows;
    foreach (line; first .. last)
        rows ~= b.add(row(line));
    return b.add(Widget(kind: WidgetKind.column, children: rows, width: SizeSpec.grow()));
}

/**
An editor's text as prose (`STX26`): a column with a node for each logical line,
set as `context.layouts` says. The primary caret is the host's cursor and the
selection a background, so neither moves a letter. Where `context` has no host
the rows are those of a cell editor, `context.options.wrapCells` wide.

Node `proseLines[i]` shows line `i`, for `caretNear`.
*/
uint proseEditorView(ref Builder b, in EditorState state, in ProseContext context,
    EditorViewOptions options, out uint[] proseLines) @safe
{
    options.hostCursor = true;
    const text = state.text;
    const primary = state.selection.primary;
    const composing = state.composition.active;
    if (!text.length && !composing && options.placeholder.length)
    {
        auto w = proseLine([TextSpan(options.placeholder, Slot.muted)], context.layouts.style);
        if (options.caretVisible && context.layouts.host is null)
            w.caretColumn = 0;
        else if (options.caretVisible)
            w.caret = TextCaret(span: 0);
        proseLines = [b.add(w)];
        return b.add(Widget(kind: WidgetKind.column, children: proseLines.dup, width: SizeSpec.grow()));
    }
    LayoutContext cells;
    cells.options = context.options;
    foreach (line; 0 .. text.lineCount)
    {
        if (context.layouts.host is null)
        {
            uint[] rows;
            foreach (row; visualRows(editorLineSpans(state, line, options), cells.paragraph(text, line), state))
                rows ~= b.add(Widget(kind: WidgetKind.rich, spans: row.spans, width: SizeSpec.grow(),
                    height: SizeSpec.fixed(1), caretColumn: options.caretVisible ? row.caretColumn : -1));
            proseLines ~= b.add(Widget(kind: WidgetKind.column, children: rows, width: SizeSpec.grow()));
            continue;
        }
        const start = text.lineStart(line), end = text.lineEnd(line);
        TextSpan[] spans;
        void shown(size_t from, size_t to)
        {
            auto bytes = new char[to - from];
            text.copyTo(from, to, bytes);
            spans ~= TextSpan(text: bytes, slot: options.textSlot, srcStart: from, srcEnd: to);
        }
        TextCaret caret;
        size_t at = start;
        if (composing)
            foreach (i, r; state.selection.ranges)
            {
                if (r.start < start || r.start > end)
                    continue;
                if (at < r.start)
                    shown(at, r.start);
                const first = spans.length;
                preeditSpans(state, options, false, spans);
                // In the note's own face, with the underline it was given.
                foreach (ref s; spans[first .. $])
                {
                    const underline = s.textStyle.underline;
                    s.textStyle = context.layouts.style;
                    s.textStyle.underline = underline;
                }
                at = r.end < end ? r.end : end;
                if (i != state.selection.primaryIndex)
                    continue;
                size_t left = state.composition.cursor;
                foreach (k, ref const s; spans[first .. $])
                {
                    if (left <= s.text.length)
                    {
                        caret = TextCaret(cast(int)(first + k), left, true);
                        break;
                    }
                    left -= s.text.length;
                }
            }
        else if (primary.head >= start && primary.head <= end)
            caret = TextCaret(0, primary.head - start, primary.affinity == Affinity.before);
        if (at < end || !spans.length)
            shown(at, end);
        auto w = proseLine(spans, context.layouts.style);
        if (options.caretVisible)
            w.caret = caret;
        if (!composing)
            foreach (r; state.selection.ranges)
                if (!r.empty && r.start < end && r.end > start)
                    w.marks ~= [r.start, r.end];
        proseLines ~= b.add(w);
    }
    return b.add(Widget(kind: WidgetKind.column, children: proseLines.dup, width: SizeSpec.grow()));
}

/// The primary caret's column in its line, in cells: the display width of
/// the line's text before it.
int caretColumnOf(in EditorState state) @safe pure nothrow
{
    import sparkles.base.text.grapheme : visibleWidth;

    const head = state.selection.primary.head;
    const start = state.text.lineStart(state.text.lineOf(head));
    auto bytes = new char[head - start];
    state.text.copyTo(start, head, bytes);
    return cast(int) visibleWidth(bytes);
}

/// The host-cursor mode inserts nothing and reports the caret's column, so
/// moving the caret moves no character.
@("editor.view.hostCursor")
@safe
unittest
{
    import sparkles.ui.editor.testing : parse;

    EditorViewOptions host;
    host.hostCursor = true;
    assert(spansOf("ab|cd", host) == "abcd", "one span: no caret, no cut");
    assert(spansOf("a|bcd", host) == spansOf("abc|d", host), "the line is the same wherever the caret is");
    assert(caretColumnOf(parse("日本|語")) == 4, "wide characters count two cells");

    auto b = Builder();
    const tree = b.finish(editorView(b, parse("one\ntw|o"), host));
    int columns;
    foreach (ref n; tree.nodes)
        if (n.caretColumn >= 0)
            columns += n.caretColumn + 100;
    assert(columns == 102, "only the caret's line carries it, at column 2");
}

/**
The first line to show so the primary caret stays in view (`EDR2`, on
`scrollToPrimary`): unchanged while the caret's line is inside
`[firstLine, firstLine + visibleLines)`, else the nearest start that brings it in.
*/
size_t scrollToPrimary(in EditorState state, size_t firstLine, size_t visibleLines)
    @safe pure nothrow @nogc
{
    if (visibleLines == 0)
        return 0;
    const line = state.text.lineOf(state.selection.primary.head);
    if (line < firstLine)
        return line;
    if (line >= firstLine + visibleLines)
        return line + 1 - visibleLines;
    return firstLine;
}

private void sortUnique(ref size_t[] values) @safe pure nothrow
{
    foreach (i; 1 .. values.length)
    {
        const v = values[i];
        size_t j = i;
        while (j > 0 && values[j - 1] > v)
        {
            values[j] = values[j - 1];
            --j;
        }
        values[j] = v;
    }
    size_t n;
    foreach (i, v; values)
        if (i == 0 || v != values[n - 1])
            values[n++] = v;
    values = values[0 .. n];
}

version (unittest)
{
    import sparkles.ui.editor.testing : parse;

    /// The spans of `marked`'s first line, as `text/slot` pairs joined by `|`.
    private string spansOf(string marked, EditorViewOptions options = EditorViewOptions.init)
        @safe pure nothrow
    {
        const state = parse(marked);
        string result;
        foreach (i, s; editorLineSpans(state, 0, options))
        {
            if (i)
                result ~= " ";
            result ~= s.text;
            if (s.slot == Slot.selection)
                result ~= "#sel";
            else if (s.slot == Slot.caret)
                result ~= "#caret";
            else if (s.slot == Slot.muted)
                result ~= "#ro";
        }
        return result;
    }
}

/// EDR1: text, selection and caret as spans; the caret at the range's head.
@("editor.view.spans")
@safe pure nothrow
unittest
{
    assert(spansOf("ab|cd") == "ab ▏#caret cd");
    assert(spansOf("a[bc]d") == "a bc#sel ▏#caret d");
    assert(spansOf("a]bc[d") == "a ▏#caret bc#sel d");
    EditorViewOptions blinkOff;
    blinkOff.caretVisible = false;
    assert(spansOf("ab|cd", blinkOff) == "ab cd");
}

/// EDR1: with several ranges every head shows a caret.
@("editor.view.everyCaret")
@safe pure nothrow
unittest
{
    assert(spansOf("a|b|c") == "a ▏#caret b ▏#caret c");
}

/// EDR5: read-only spans draw on their own slot.
@("editor.view.readOnlyDistinct")
@safe pure nothrow
unittest
{
    auto state = parse("ab|cdef");
    state.readOnly.put(ReadOnlySpan(4, 6));
    string shown;
    foreach (s; editorLineSpans(state, 0, EditorViewOptions.init))
        shown ~= s.text ~ (s.slot == Slot.muted ? "#ro " : " ");
    assert(shown == "ab ▏ cd ef#ro ");
}

/// Spans carry their source bytes, so a hit maps back to a text position.
@("editor.view.sourceRanges")
@safe pure nothrow
unittest
{
    const state = parse("a[bc]d");
    foreach (s; editorLineSpans(state, 0, EditorViewOptions.init))
        if (s.slot != Slot.caret)
        {
            char[8] bytes;
            state.text.copyTo(s.srcStart, s.srcEnd, bytes[0 .. s.srcEnd - s.srcStart]);
            assert(bytes[0 .. s.srcEnd - s.srcStart] == s.text);
        }
}

/// EDR2: the view scrolls just enough to keep the primary caret in view.
@("editor.view.scrollToPrimary")
@safe pure nothrow
unittest
{
    const state = parse("0\n1\n2\n3\n4|\n5");
    assert(scrollToPrimary(state, 0, 3) == 2);
    assert(scrollToPrimary(state, 2, 3) == 2);
    assert(scrollToPrimary(state, 5, 3) == 4);
}

/// EDR1 and EDI3: a preedit shows in place of each range, styled by its runs,
/// with the caret at its cursor; the hidden selection is not drawn.
@("editor.view.composition")
@safe pure nothrow
unittest
{
    import sparkles.base.term_style : UnderlineStyle;
    import sparkles.input.events : CompositionRun, CompositionStyle;
    import sparkles.ui.editor.testing : parse;

    auto state = parse("a[bc]d");
    state.composition.preedit = Text("にほ");
    state.composition.cursor = 3;
    state.composition.runs[0] = CompositionRun(0, 3, CompositionStyle.selected);
    state.composition.runs[1] = CompositionRun(3, 3, CompositionStyle.underline);
    state.composition.runCount = 2;
    string shown;
    UnderlineStyle[] underlines;
    foreach (s; editorLineSpans(state, 0, EditorViewOptions.init))
    {
        shown ~= s.text;
        shown ~= s.slot == Slot.selection ? "#sel " : s.slot == Slot.caret ? "#caret " : " ";
        underlines ~= s.textStyle.underline;
    }
    assert(shown == "a に#sel ▏#caret ほ d ", shown);
    assert(underlines[3] == UnderlineStyle.single);
}

/// Host-cursor rows insert nothing: the primary caret is a column, a
/// secondary one a block on its grapheme, and the text is the same wherever
/// the carets are (`HST20`).
@("editor.view.visualRows.hostCursor")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.selection : SelectionSet;

    EditorViewOptions host;
    host.hostCursor = true;
    auto state = EditorState.create("abcd");
    EditRange[2] carets = [EditRange.caret(1), EditRange.caret(3)];
    state.selection = SelectionSet.of(carets[], 0);
    const layout = ParagraphLayout.of(state.text, 0, LayoutOptions.init);
    const rows = visualRows(editorLineSpans(state, 0, host), layout, state);
    string drawn;
    foreach (s; rows[0].spans)
        drawn ~= s.text ~ (s.slot == Slot.caret ? "#" : "") ~ "|";
    assert(drawn == "abc|d#|", drawn);
    assert(rows[0].caretColumn == 1 && rows[0].inserted.length == 0);
    // Moving the primary caret changes only the column.
    carets = [EditRange.caret(2), EditRange.caret(3)];
    state.selection = SelectionSet.of(carets[], 0);
    const moved = visualRows(editorLineSpans(state, 0, host), layout, state);
    assert(moved[0].caretColumn == 2);
}

/// A row window projects exactly the rows a full projection has there.
@("editor.view.visualRows.window")
@safe pure nothrow unittest
{
    import sparkles.ui.editor.layout : LayoutOptions, ParagraphLayout;
    import sparkles.ui.editor.testing : parse;
    auto state = parse("aaaa bbbb cccc dddd eeee|");
    LayoutOptions options;
    options.wrapCells = 5;
    const layout = ParagraphLayout.of(state.text, 0, options);
    const logical = editorLineSpans(state, 0, EditorViewOptions(hostCursor: true));
    const all = visualRows(logical, layout, state);
    assert(all.length == 5);
    const window = visualRows(logical, layout, state, 2, 2);
    assert(window.length == 2 && window[0].row == 2 && window[1].row == 3);
    assert(window[0].spans == all[2].spans && window[1].caretColumn == all[3].caretColumn);
    assert(visualRows(logical, layout, state, 4, 10).length == 1);
    assert(visualRows(logical, layout, state, 9, 1).length == 0);
    assert(visualRows(logical, layout, state, 4, 10)[0].caretColumn == all[4].caretColumn);
}
