/**
The Text page: three wrap strategies at one width, and the width authority.

The three modes side by side is the only way `balanced` justifies itself — on a
paragraph whose greedy last line is a single orphan word, the minimum-squared-
slack pass visibly evens the block out, and on most paragraphs it does nothing.

The second half compares the owned terminalKitty `visibleWidth` cell profile
with byte counts. Extended graphemes stay whole; font appearance is a backend
property, not a second cell-width authority.
*/
module pages.text_page;

import std.conv : text;

import sparkles.input : Key, KeyEvent, PointerEvent, PointerAction, PointerButton;
import sparkles.base.text.grapheme : visibleWidth;
import sparkles.ui.components.editor : EditorViewOptions, proseEditorView;
import sparkles.ui.editor.prose : caretNear;
import sparkles.ui.hit_ids : HitKey;
import sparkles.ui.geometry : Insets, SizeSpec;
import sparkles.ui.style : FontRole, Slot, TextStyle, TypeStep;
import sparkles.ui.layout : Frame;
import sparkles.ui.state : hitAt, hoverTargets;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : TextSpan, TextWrap;

import kit;
import keymap : GalleryCommand;
import state : GalleryState, hitOf, TextDemo;

@safe:

/// ditto
// The page's keys are `galleryBindings` rows in `GalleryScope.pageText`.

/// The specimen paragraph. Chosen for a greedy break that leaves a short last
/// line at the page's default width, so `balanced` has something to do.
private enum sample =
    "A widget names a semantic slot, never a concrete colour, and the palette "
    ~ "resolves it while the display list is built.";

/// The note one may edit, until it is edited.
private enum noteText = "Click here, or press e, and type. The caret stands between "
    ~ "letters, AVATAR and office alike, and שלום עולם reads its own way.\n\n"
    ~ "Escape leaves the note.";

/// The note's hit block.
private enum HitKey noteKey = HitKey("gallery.text-note");

/// The page's `claimHits` hook: claims, and writes the note the first time.
void claimHits(ref GalleryState s)
{
    s.hits.block(noteKey);
    if (!s.textDemo.noteBegun)
        s.textDemo.note.setText(noteText);
    s.textDemo.noteBegun = true;
}

/// The cells across the note's text.
int noteWidth(in GalleryState s) => clampWidth(s.contentWidth, s.contentWidth) - 2;

/// ditto
uint view(ref Builder b, in GalleryState s)
{
    const w = s.contentWidth;
    ref const d = s.textDemo;
    const col = clampWidth(d.width, w);

    uint[] body_;
    body_ ~= heading(b, "Text · wrapping and measurement");
    body_ ~= spacer(b);
    body_ ~= para(b,
        "Wrapping retains a source ledger and selected projection. Painting, "
        ~ "cell hits and copy consume that same plan; source bytes stay available.", w);
    body_ ~= spacer(b);
    body_ ~= row(b, [
        label(b, "column", Slot.muted),
        label(b, text(col, " cells"), Slot.chromeAccent),
        label(b, "hang", Slot.muted),
        label(b, d.hangIndent.text, Slot.chromeAccent),
    ]);
    body_ ~= spacer(b);

    body_ ~= section(b, "none — one line, clipped by whatever contains it", [
        wrapped(b, TextWrap.none, col, 0),
    ]);
    body_ ~= spacer(b);
    body_ ~= section(b, "greedy — break as late as possible", [
        wrapped(b, TextWrap.greedy, col, 0),
    ]);
    body_ ~= spacer(b);
    body_ ~= section(b, "balanced — minimum squared slack over all but the last line", [
        wrapped(b, TextWrap.balanced, col, 0),
    ]);
    body_ ~= spacer(b);
    body_ ~= section(b, "hang indent — continuation lines indent under the text", [
        wrapped(b, TextWrap.greedy, col, d.hangIndent, "• "),
    ]);
    body_ ~= spacer(b);

    body_ ~= section(b, "type scale — the interface face (GLY10)", [
        typed(b, "Settings", TypeStep.title, bold: true),
        typed(b, "Follow system light/dark", TypeStep.body),
        typed(b, "Switch colours with the system scheme", TypeStep.caption),
        typed(b, "✓ info · ⌕ source ▾ · ⚙ Settings", TypeStep.label),
    ]);
    body_ ~= spacer(b);
    body_ ~= para(b,
        "In a window these draw in the interface face — the system's sans, or "
        ~ "the bundled Roboto — at 17, 14, 12 and 13 density-independent "
        ~ "pixels; a title takes as many rows as its line needs. Icons the "
        ~ "face lacks come from the cell font at the same size. A terminal "
        ~ "keeps the cell font in the same rows and columns and reports "
        ~ "monospace-ui.", w);
    body_ ~= spacer(b);

    body_ ~= section(b, "prose — the body role (GLY7), beside its cells", [
        proseBeside(b, TypeStep.body, col, w),
        proseBeside(b, TypeStep.caption, col, w),
        proseBeside(b, TypeStep.label, col, w),
        proseBeside(b, TypeStep.title, col, w),
    ]);
    body_ ~= spacer(b);
    body_ ~= para(b,
        "On the left, a paragraph a window sets in its proportional face: "
        ~ "broken where its own words end, code and emphasis inside it, and "
        ~ "drawn from the glyphs it was measured with. On the right, the same "
        ~ "spans in cells — what a terminal shows on both sides, and reports "
        ~ "as monospace-docs.", w);
    body_ ~= spacer(b);

    uint[] lines;
    const note = proseEditorView(b, d.note.state, d.note.context,
        EditorViewOptions(caretVisible: d.editing, placeholder: "An empty note"), lines);
    body_ ~= section(b, "a note to edit — prose under a caret (STX26)", [
        b.add(Widget(kind: WidgetKind.column, children: [note], hitId: s.hitOf(noteKey),
            slot: Slot.code, paintBackground: true, padding: Insets(0, 1, 0, 1),
            width: SizeSpec.fixed(noteWidth(s) + 2))),
    ]);
    body_ ~= spacer(b);

    body_ ~= section(b, "visibleWidth — the one width authority", [
        measured(b, "ascii"),
        measured(b, "a — b"),
        measured(b, "→ ✓ ◆"),
        measured(b, "日本語"),
        measured(b, "👍🏽"),
        measured(b, "❤️ e\u0301"),
        measured(b, "👩‍💻 🇺🇸"),
    ]);
    body_ ~= spacer(b);
    body_ ~= para(b,
        "visibleWidth uses the shared terminalKitty cell profile: CJK occupies "
        ~ "two columns, accents remain attached, and flags and emoji sequences "
        ~ "advance as whole graphemes. Layout, clipping, and cell painting use "
        ~ "these same advances rather than counting UTF-8 bytes or scalars.", w);
    body_ ~= spacer(b);
    body_ ~= para(b,
        "The grid retains complete grapheme bytes and marks wide continuation "
        ~ "cells. These measurements describe terminalKitty revision 1; actual "
        ~ "terminal compatibility depends on the host's grapheme support and "
        ~ "negotiated capabilities, not on replacing an emoji with its leading "
        ~ "code point.", w);

    return column(b, body_);
}

/// One line in the interface face at `step`.
private uint typed(ref Builder b, string text_, TypeStep step, bool bold = false)
    => b.add(Widget(kind: WidgetKind.text, text: text_,
        textStyle: TextStyle(fontRole: FontRole.ui, typeStep: step, bold: bold)));

/// One paragraph in the body role at `step`, and the same spans in cells.
private uint proseBeside(ref Builder b, TypeStep step, int col, int pane)
{
    // The pane's width shared, or one above the other where a half holds no text.
    enum gap = 3;
    const half = (pane - 6 - gap) / 2;
    const stacked = half < 20;
    const each = stacked || col < half ? col : half;
    uint set(FontRole role)
    {
        TextStyle style(bool bold = false, bool italic = false)
            => TextStyle(fontRole: role, typeStep: step, bold: bold, italic: italic);
        return b.add(Widget(
            kind: WidgetKind.rich,
            width: SizeSpec.fixed(each),
            wrap: TextWrap.greedy,
            textStyle: style,
            spans: [
                TextSpan("A widget names a "),
                TextSpan("semantic slot", textStyle: style(bold: true)),
                TextSpan(", never a concrete colour; "),
                TextSpan("resolveVisual", slot: Slot.code, textStyle: TextStyle(fontRole: FontRole.code)),
                TextSpan(" asks the palette while the display list is built. Office, AVATAR, naïve — "),
                TextSpan("日本語", textStyle: style),
                TextSpan(" and ✓ too."),
            ],
        ));
    }

    return b.add(Widget(kind: stacked ? WidgetKind.column : WidgetKind.row, gap: stacked ? 1 : gap,
        children: [set(FontRole.body), set(FontRole.inherit)]));
}

/// The sample, wrapped one way.
private uint wrapped(ref Builder b, TextWrap mode, int col, int hang,
    string leader = "")
{
    const run = b.add(Widget(
        kind: WidgetKind.text,
        text: leader.length ? leader ~ sample : sample,
        slot: Slot.code,
        width: SizeSpec.fixed(col),
        wrap: mode,
        hangIndent: hang,
    ));
    // `clipX` clips a node's CHILDREN, and a text node has none — so an
    // unwrapped run needs a clipping container around it or it draws straight
    // through the panel border beside it. Which is precisely the specimen: a
    // `none` run is clipped by whatever contains it, and here that is this.
    return b.add(Widget(
        kind: WidgetKind.column,
        children: [run],
        width: SizeSpec.fixed(col),
        clipX: true,
    ));
}

/// A string beside its two measurements: what `visibleWidth` says, and how many
/// bytes it is. The gap between them is why `.length` is never the answer.
private uint measured(ref Builder b, string sample_)
{
    const specimen_ = b.add(Widget(
        kind: WidgetKind.text,
        text: sample_,
        slot: Slot.code,
        width: SizeSpec.fixed(10),
    ));
    return b.add(Widget(
        kind: WidgetKind.row,
        children: [
            specimen_,
            label(b, text("visibleWidth ", visibleWidth(sample_)), Slot.chromeAccent),
            label(b, text("bytes ", sample_.length), Slot.muted),
        ],
        gap: 2,
    ));
}

/// The wrap column, kept inside the pane and wide enough to break at all.
int clampWidth(int want, int pane) pure nothrow @nogc
{
    const hi = pane - 6 > 12 ? pane - 6 : 12;
    return want < 12 ? 12 : (want > hi ? hi : want);
}

/// A press in the note edits it and places the caret, a drag selects; a press
/// anywhere else leaves it.
bool handlePointer(ref GalleryState s, in PointerEvent p, in WidgetTree tree, in Frame[] frames)
{
    auto d = &s.textDemo;
    if (p.action == PointerAction.release && d.drag.active)
    {
        d.drag.release();
        return true;
    }
    const press = p.action == PointerAction.press && p.button == PointerButton.left;
    if (!press && !(p.action == PointerAction.drag && d.drag.active))
        return false;
    const id = s.hitOf(noteKey);
    if (press && hitAt(hoverTargets(tree, frames), p.pos.x, p.pos.y) != id)
    {
        d.editing = false;
        return false;
    }
    // The line on screen holds the preedit, and the text does not: a press
    // waits until the input method is done.
    if (d.note.state.composition.active)
        return true;
    // Where the pointer is within its cell, on a target that says.
    const x = s.guiPointerX == int.min || s.guiCellW <= 0 ? p.pos.x : s.guiPointerX / cast(float) s.guiCellW;
    const y = s.guiPointerY == int.min || s.guiCellH <= 0 ? p.pos.y : s.guiPointerY / cast(float) s.guiCellH;
    foreach (ref const node; tree.nodes)
    {
        if (node.hitId != id)
            continue;
        const lines = tree.nodes[node.children[0]].children;
        size_t line;
        foreach (i, n; lines)
            if (frames[n].rect.y <= y)
                line = i;
        const at = frames[lines[line]].rect;
        const caret = caretNear(d.note.context, d.note.state.text, line, x - at.x, y - at.y);
        if (press)
            d.drag.press(d.note.state, caret, p.mods.shift);
        d.editing = true;
        return d.drag.moveTo(d.note, caret);
    }
    return false;
}

/// ditto
bool handleCommand(ref GalleryState s, GalleryCommand cmd, ubyte arg)
{
    switch (cmd)
    {
        case GalleryCommand.textGrow:
            s.textDemo.width += 2;
            return true;
        case GalleryCommand.textShrink:
            s.textDemo.width = s.textDemo.width > 12 ? s.textDemo.width - 2 : 12;
            return true;
        case GalleryCommand.textHang:
            s.textDemo.hangIndent = (s.textDemo.hangIndent + 1) % 5;
            return true;
        case GalleryCommand.textEdit:
            s.textDemo.editing = true;
            return true;
        default: return false;
    }
}


@("ui_gallery.pages.textWidthKnobStaysInsideThePane")
@safe unittest
{
    // The column can never exceed the pane it is drawn in — a wrap width wider
    // than the surface is a paragraph clipped rather than wrapped.
    foreach (pane; [20, 57, 120])
        foreach (want; [-5, 0, 12, 40, 400])
        {
            const c = clampWidth(want, pane);
            assert(c >= 12);
            assert(c <= pane || c == 12, "wider than the pane only when the pane is tiny");
        }
}

@("ui_gallery.pages.textNoteIsEdited")
@safe unittest
{
    import std.algorithm.searching : startsWith;
    import sparkles.ui.geometry : Constraints, Point;
    import sparkles.ui.layout : layout;
    import scrollbars : rectOf;

    GalleryState s;
    claimHits(s);
    s.textDemo.note.context.options.wrapCells = noteWidth(s);
    auto b = Builder();
    auto tree = b.finish(view(b, s));
    const frames = layout(tree, Constraints(maxW: s.contentWidth));
    const at = rectOf(tree, frames, s.hitOf(noteKey));

    bool send(PointerAction action, int x, int y)
        => handlePointer(s, PointerEvent(action: action, button: PointerButton.left, pos: Point(x, y)), tree, frames);
    assert(send(PointerAction.press, at.x + 1 + 5, at.y) && s.textDemo.editing);
    assert(s.textDemo.note.state.selection.primary.head == 5);
    assert(send(PointerAction.drag, at.x + 1 + 10, at.y) && send(PointerAction.release, at.x + 11, at.y));
    assert(s.textDemo.note.state.selection.primary.anchor == 5 && s.textDemo.note.state.selection.primary.head == 10);
    assert(!send(PointerAction.drag, at.x + 1, at.y), "the drag ended");
    cast(void) s.textDemo.note.insert("ed");
    assert(s.textDemo.note.text.startsWith("Clicked, or"));
    assert(!send(PointerAction.press, at.x, at.y - 2) && !s.textDemo.editing);

    // Emptied, its placeholder takes the press.
    s.textDemo.note.setText("");
    b = Builder();
    tree = b.finish(view(b, s));
    assert(handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(at.x + 4, at.y)), tree, layout(tree, Constraints(maxW: s.contentWidth))) && s.textDemo.editing);
}
