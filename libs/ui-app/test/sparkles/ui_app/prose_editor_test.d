/// Editing text the host sets in the bundled proportional faces (`STX26`,
/// `EDT7`): motion, clicks, the caret and a composition agree with what is
/// painted.
module sparkles.ui_app.prose_editor_test;

version (unittest):

import std.algorithm.searching : canFind;

import sparkles.input.events : CompositionEvent, CompositionRun, CompositionStyle;
import sparkles.text_buffer.summary : Affinity;
import sparkles.ui.components.editor : EditorViewOptions, proseEditorView;
import sparkles.ui.editor.command : Boundary, EditCommand;
import sparkles.ui.editor.context : CaretTarget;
import sparkles.ui.editor.field : EditorFieldOf;
import sparkles.ui.editor.prose : caretNear, ProseContext;
import sparkles.ui.editor.selection : EditRange, SelectionSet;
import sparkles.ui.geometry : Constraints;
import sparkles.ui.layout : DelegateMeasure, Frame, layout;
import sparkles.ui.paragraph_state : caretSpan, CellSpan, selectionSpans;
import sparkles.ui.widget : Builder, WidgetTree;
import sparkles.ui_app.paragraph_store : ParagraphStore;
import sparkles.ui_app.prose_fonts : ProseFonts;
import sparkles.ui_app.prose_fonts_test : testCell, testFonts;

private struct Screen
{
    EditorFieldOf!ProseContext field;
    ProseFonts fonts;
    ParagraphStore store;
    WidgetTree tree;
    Frame[] frames;
    uint[] lines;

    this(string text, int cells) @system
    {
        fonts = testFonts(real_: true);
        store = fonts.store;
        field = typeof(field).make(text);
        field.context.layouts.host = store;
        field.context.options.wrapCells = cells;
        paint();
    }

    void paint() @safe
    {
        Builder b;
        tree = b.finish(proseEditorView(b, field.state, field.context, EditorViewOptions.init, lines));
        DelegateMeasure m;
        m.paragraphs = store;
        frames = layout(tree, Constraints(cast(int) field.context.options.wrapCells, 99), m);
    }

    CellSpan caret() @safe
    {
        paint();
        foreach (i; 0 .. tree.nodes.length)
        {
            CellSpan box;
            if (caretSpan(tree, frames, store, i, box))
                return box;
        }
        assert(0, "no caret");
    }

    void run(EditCommand c) @safe { cast(void) field.run(c); }
    size_t head() const @safe => field.state.selection.primary.head;
}

private enum mixed = "AVATAR office, an ordinary wrapped line. Then שלום עולם, and back.\n\nLast";

/// Right goes over every letter, always rightwards on a line and down to the
/// next, and each place it stops at is one a click there finds.
@("ui.prose_editor.right.visitsWhatAClickFinds")
@system unittest
{
    auto s = Screen(mixed, 16);
    s.run(EditCommand.setRange(0, 0));
    CellSpan before = s.caret;
    size_t stops;
    for (; stops < 200; ++stops)
    {
        const was = s.field.state.selection.primary;
        s.run(EditCommand.grapheme(1));
        const now = s.field.state.selection.primary;
        if (now.head == was.head && now.affinity == was.affinity)
            break;
        const box = s.caret;
        assert(box.y > before.y + before.height / 2 || box.x > before.x - 1e-3f, "rightwards");
        const line = s.field.state.text.lineOf(now.head);
        const at = s.frames[s.lines[line]].rect;
        const hit = caretNear(s.field.context, s.field.state.text, line, box.x - at.x,
            box.y + box.height / 2 - at.y);
        s.field.state.selection = SelectionSet.single(EditRange(hit.position, hit.position, hit.affinity));
        const again = s.caret;
        assert(again.y == box.y && again.x - box.x < 0.1f && box.x - again.x < 0.1f, "the click");
        s.field.state.selection = SelectionSet.single(now);
        before = box;
    }
    assert(s.head == s.field.state.text.length && stops > 60);
}

/// Down keeps to the letters under the caret, through an empty line, and Home
/// and End reach a line's edges.
@("ui.prose_editor.lines")
@system unittest
{
    auto s = Screen("iiiiiiiiiiii WWWW\n\nWWWWWWWWWW", 30);
    s.run(EditCommand.setRange(12, 12));
    const from = s.caret;
    s.run(EditCommand.line(1));
    assert(s.head == 18 && s.caret.x == 0 && s.caret.y > from.y, "the empty line");
    s.run(EditCommand.line(1));
    const to = s.caret;
    assert(s.head > 19 && s.head < 19 + 12 && to.x - from.x < 1 && from.x - to.x < 1,
        "by how far, not by how many letters");
    assert(s.head - 19 < 8);
    s.run(EditCommand.lineBoundary(Boundary.end));
    assert(s.head == s.field.state.text.length);
    s.run(EditCommand.lineBoundary(Boundary.start));
    assert(s.head == 19 && s.caret.x == 0);
}

/// A selection is a background: the runs and their places stay as they were.
@("ui.prose_editor.selection.movesNoLetter")
@system unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : DrawOp, OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.style : Palette;

    static struct Run
    {
        string text;
        float x;
        float top;
    }
    auto s = Screen("AVAVAV سلام fine", 40);
    Run[] letters(out float marked)
    {
        s.paint();
        DelegateMeasure m;
        m.paragraphs = s.store;
        Run[] all;
        marked = 0;
        foreach (ref op; buildDisplayList(s.tree, s.frames, Palette.init, RgbColor.init, RgbColor.init, m))
            if (op.kind == OpKind.glyphRun && op.glyphLine.glyphs.length)
                all ~= Run(op.glyphLine.text.idup, op.glyphLine.x, op.glyphLine.top);
            else if (op.kind == OpKind.glyphRun)
                marked += op.glyphLine.width;
        return all;
    }
    float none, some;
    s.run(EditCommand.setRange(0, 0));
    const plain = letters(none);
    foreach (to; [1, 3, 9, 11, 15])
    {
        s.run(EditCommand.setRange(0, to));
        assert(letters(some) == plain && none == 0 && some > 0);
    }
    s.run(EditCommand.setRange(1, 2));
    cast(void) letters(some);
    const spans = selectionSpans(s.tree, s.frames, s.store, 1, 2);
    assert(spans.length == 1 && spans[0].width * 9 - some < 0.01f && some - spans[0].width * 9 < 0.01f,
        "as wide as its letters");
}

/// While composing, the caret is the preedit's, and the text after it moves on.
@("ui.prose_editor.compose")
@system unittest
{
    auto s = Screen("ab", 40);
    s.run(EditCommand.setRange(1, 1));
    const before = s.caret;
    CompositionEvent update;
    update.cursor = "WW".length;
    cast(void) s.field.compose(update, "WWi");
    const during = s.caret;
    // Underlined, as an input method shows it, it is prose all the same.
    update.runs[0] = CompositionRun(0, 3, CompositionStyle.underline);
    update.runCount = 1;
    cast(void) s.field.compose(update, "WWi");
    assert(s.caret == during);
    assert(during.x > before.x && during.y == before.y);
    const area = s.field.context.caretArea(s.field.state.text, CaretTarget(1, Affinity.before),
        s.field.context.extentOf(s.field.state.composition.preedit, 2));
    const off = area.x / 64.0f - during.x;
    assert(off < 0.1f && off > -0.1f, "the area the step reports is where the caret is");
    cast(void) s.field.insert("世");
    assert(!s.field.state.composition.active && s.field.text == "a世b" && s.caret.x > before.x);
}

/// Without a host it is the cell editor.
@("ui.prose_editor.inCellsWithoutAHost")
@safe unittest
{
    import sparkles.ui.editor.layout : LayoutContext;

    auto prose = EditorFieldOf!ProseContext.make(mixed);
    auto cells = EditorFieldOf!LayoutContext.make(mixed);
    prose.context.options.wrapCells = cells.context.options.wrapCells = 16;
    static immutable EditCommand[] commands = [EditCommand.line(-1), EditCommand.grapheme(-1),
        EditCommand.lineBoundary(Boundary.start), EditCommand.line(-1), EditCommand.grapheme(1),
        EditCommand.line(-1), EditCommand.lineBoundary(Boundary.end)];
    foreach (_; 0 .. 4)
        foreach (c; commands)
        {
            cast(void) prose.run(c);
            cast(void) cells.run(c);
            assert(prose.state.selection.primary == cells.state.selection.primary);
        }
}

/// The host is told where the caret stands, between cells.
@("ui.prose_editor.caretReachesTheHost")
@system unittest
{
    import sparkles.ui.style : Palette;
    import sparkles.ui_app.record : RecordingHost;
    import sparkles.ui_app.run_app : placeTextCursor;

    auto s = Screen("iiiii", 20);
    s.run(EditCommand.setRange(3, 3));
    const box = s.caret;
    RecordingHost h;
    placeTextCursor(h, s.tree, s.frames, Palette.init, s.store);
    assert(h.textInputBoxes == [box] && h.textCursorBox == box && h.textCursorAsk.visible);
    assert(box.x > 0.5f && box.x < 2.5f && h.textCursorAsk.x == cast(int) box.x);
}

/// A space or a tab at the end of a line moves the caret, as any letter does.
@("ui.prose_editor.spaceAtTheEndMovesTheCaret")
@system unittest
{
    foreach (text; ["ab ", "ab  \ncd", "ab\t"])
    {
        auto s = Screen(text, 40);
        s.run(EditCommand.setRange(2, 2));
        const before = s.caret;
        s.run(EditCommand.grapheme(1));
        assert(s.head == 3 && s.caret.x > before.x + 0.1f && s.caret.y == before.y, text);
    }
}

/// Every space that hangs at a wrap is a place of its own to be.
@("ui.prose_editor.hangingSpacesAreEachAStop")
@system unittest
{
    auto s = Screen("iiii    iiii", 4);
    s.run(EditCommand.setRange(0, 0));
    size_t[] heads;
    foreach (_; 0 .. 12)
    {
        heads ~= s.head;
        const box = s.caret;
        const area = s.field.context.caretArea(s.field.state.text, CaretTarget(s.head, s.field.state.selection.primary.affinity), 0);
        const off = area.x / 64.0f - box.x;
        assert(off < 0.1f && off > -0.1f, "motion and paint agree");
        s.run(EditCommand.grapheme(1));
    }
    foreach (at; 0 .. 12)
        assert(heads.canFind(at));
}

/// A long line that reads right to left costs no more than one that does not.
@("ui.prose_editor.longRightToLeftLine")
@system unittest
{
    import std.array : replicate;

    auto s = Screen("שלום ".replicate(4000), 0);
    s.run(EditCommand.setRange(0, 0));
    ref const p = s.field.context.paragraph(s.field.state.text, 0);
    assert(p.rows.length == 1 && p.clusters.length == 20_000);
    foreach (k; 1 .. p.order.length)
        assert(p.order[k] < p.order[k - 1]);
}
