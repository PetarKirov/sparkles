/**
The overlay surfaces the toolkit presets (`docs/specs/ui/popup.md` `MDL3`,
`MDL8`, `MDL12`, `MDL13`): a tooltip, and a dialog.

Each preset is a spec and a builder; neither owns a layer, a focus trap or a
dismissal rule of its own. A tooltip is a `hint`-band overlay whose content is
$(I text): the builder takes a string, so a tooltip cannot hold a button, and
it contributes no hit entry. A dialog is an ordinary `popup`-band overlay:
modal by the hit-list filter, containing focus, closed by the dialog policy.
What makes it a dialog is only its layout: a title, a body and a row of
buttons, centred in the window over a scrim.
*/
module sparkles.ui.overlay.surfaces;

import sparkles.base.geometry : Align, Side;
import sparkles.ui.geometry : Insets, SizeSpec;
import sparkles.ui.overlay.arena : OverlayArena, OverlayBand, OverlayFocus, OverlayId,
    OverlaySpec;
import sparkles.ui.overlay.policy : DismissReason;
import sparkles.ui.style : BorderStyle, Decoration, Slot, TextStyle;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;

@safe:

/// A tooltip's spec (`MDL3`): the hint band, no focus, never modal.
enum OverlaySpec tooltipSpec = OverlaySpec(band: OverlayBand.hint, side: Side.top,
    alignment: Align.center, focus: OverlayFocus.none);

/// A menu's spec: the popup band; focus enters it and Tab leaves it.
enum OverlaySpec menuSpec = OverlaySpec(band: OverlayBand.popup, side: Side.bottom,
    alignment: Align.start, focus: OverlayFocus.enter);

/// A dialog's spec (`MDL12`): the popup band, covering its anchor — the
/// window — modal, and containing focus.
enum OverlaySpec dialogSpec = OverlaySpec(band: OverlayBand.popup, cover: true,
    modal: true, focus: OverlayFocus.contain);

/**
A tooltip hanging from the widget it is added to as a child (`MDL8`). Its
content is `text`, never a subtree, and it has no `hitId`: the pointer passes
through it, and nothing in it can take focus. A hover surface that needs a
button is a different widget, not a tooltip.
*/
uint tooltip(ref Builder b, string text, OverlaySpec spec = tooltipSpec)
in (spec.focus == OverlayFocus.none && !spec.modal, "a tooltip takes no focus and blocks nothing")
{
    spec.band = OverlayBand.hint;
    return b.add(Widget(kind: WidgetKind.popup, overlay: spec,
        slot: Slot.surface, paintBackground: true, padding: Insets(0, 1, 0, 1),
        decoration: Decoration(borderWidth: Insets.all(1), borderStyle: BorderStyle.solid,
            borderSlot: Slot.border, borderRadius: 4, shadow: true),
        children: [b.add(Widget(kind: WidgetKind.text, text: text, slot: Slot.docs))]));
}

/**
A dialog (`MDL12`), added as a child of the window's root: a scrim over the
whole window, modal, with a box centred in it holding `title`, `body` and one
button per entry of `buttons`. The buttons are focusable, with hit ids
`buttonHit(i)`, so Tab cycles among them and nothing else (`MDL3`).

`key` names the dialog's record in the arena, which is its handle
($(LREF dialogHandle)).
*/
uint dialog(ref Builder b, string title, uint body_, in string[] buttons,
    scope size_t delegate(size_t) @safe pure nothrow buttonHit, size_t key,
    ubyte scrimAlpha = 0x99)
{
    uint[] row;
    foreach (i, label; buttons)
    {
        if (i)
            row ~= b.add(Widget(kind: WidgetKind.text, text: "  "));
        row ~= b.add(Widget(kind: WidgetKind.text, text: "[ " ~ label ~ " ]",
            slot: Slot.chromeAccent, hitId: buttonHit(i), focusable: true));
    }
    const box = b.add(Widget(kind: WidgetKind.panel,
        slot: Slot.surface, paintBackground: true, padding: Insets.all(1),
        decoration: Decoration(borderWidth: Insets.all(1), borderStyle: BorderStyle.solid,
            borderSlot: Slot.border, borderRadius: 6, shadow: true),
        children: [b.add(Widget(kind: WidgetKind.column, gap: 1, children: [
            b.add(Widget(kind: WidgetKind.text, text: title, textStyle: TextStyle(bold: true))),
            body_,
            b.add(Widget(kind: WidgetKind.row, children: row, alignX: Align.end,
                width: SizeSpec.grow())),
        ]))]));
    return b.add(Widget(kind: WidgetKind.popup, overlay: dialogSpec, key: key,
        slot: Slot.surfaceBase, paintBackground: true, scrimAlpha: scrimAlpha,
        alignX: Align.center, alignY: Align.center,
        children: [box]));
}

/**
A reply from a dialog (`MDL13`): which button, and the handle of the dialog it
came from, with that dialog's key. The overlay layer drops a reply whose
dialog is no longer open, so a click aimed at a closed dialog never answers
the one opened after it — even when the new one took the same arena slot,
which is why the key travels too: give each dialog you open a fresh key.
*/
struct DialogReply
{
    OverlayId dialog; ///
    size_t key;       /// the dialog's `Widget.key` when the reply was made
    size_t button;    /// the button pressed; meaningless when `dismissed` is set
    /// The dismissal that answered it instead of a button (`DSM2`): a close
    /// request, say. `none` for a button's reply.
    DismissReason dismissed;
}

/// The open dialog `key` names in `arena`, or a null handle (`MDL13`).
OverlayId dialogHandle(in OverlayArena arena, size_t key) pure nothrow @nogc
    => arena.idOf(key);

/// A reply to the dialog `key` names, from button `button`.
DialogReply replyFrom(in OverlayArena arena, size_t key, size_t button) pure nothrow @nogc
    => DialogReply(arena.idOf(key), key, button);

/// A reply to the dialog `key` names that a dismissal made: Escape, say.
DialogReply replyDismissed(in OverlayArena arena, size_t key, DismissReason why) pure nothrow @nogc
    => DialogReply(arena.idOf(key), key, 0, why);

/// Whether `reply` still answers an open dialog. A stale one is dropped, and
/// so is one for a dialog already animating out (`LYR10`): it answered once.
bool accepts(in OverlayArena arena, in DialogReply reply) pure nothrow @nogc
    => arena.isOpen(reply.dialog) && !arena[reply.dialog].closing
        && arena[reply.dialog].key == reply.key;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A tooltip is text and nothing else (`MDL8`): no hit entry, nothing to
/// focus, and the pointer passes through it to what is beneath.
@("overlay.surfaces.tooltipIsInert")
@safe unittest
{
    import sparkles.ui.focus : focusTargets;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : hitAt, hoverTargets;

    auto b = Builder();
    const tip = tooltip(b, "Copies the selection");
    const button = b.add(Widget(kind: WidgetKind.text, text: "copy", hitId: 5, focusable: true));
    const row = b.add(Widget(kind: WidgetKind.row, children: [button, tip]));
    auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [
        b.add(Widget(kind: WidgetKind.text, text: "under the tip", hitId: 1)), row])));
    const frames = layout(tree);
    assert(tree.nodes[tip].overlay.band == OverlayBand.hint);
    foreach (t; hoverTargets(tree, frames))
        assert(t.hitId == 1 || t.hitId == 5, "the tooltip adds no hit entry");
    // The tip sits above the button, over row 0: the row beneath stays hit.
    const r = frames[tip].rect;
    assert(hitAt(hoverTargets(tree, frames), r.x + 0.5f, r.y + r.height - 0.5f) == 1
        || r.y + r.height <= 0, "the pointer passes through it");
    assert(focusTargets(tree, frames) == [5]);
    static assert(!__traits(compiles, tooltip(b, b.add(Widget.init))),
        "a tooltip's content is text, never a subtree");
}

/// A dialog is an ordinary overlay with a preset (`MDL12`): modal by the hit
/// list, containing focus among its buttons, closed by the dialog policy.
@("overlay.surfaces.dialogPreset")
@safe unittest
{
    import sparkles.ui.focus : focusTargets;
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : overlayArena;
    import sparkles.ui.overlay.policy : dialogDismissal, DismissInput, dismissal, DismissReason;
    import sparkles.ui.state : hitAt, hoverTargets;

    auto b = Builder();
    const body_ = b.add(Widget(kind: WidgetKind.text, text: "Discard the draft?"));
    const dlg = dialog(b, "Discard", body_, ["keep", "discard"], (i) => 40 + i, key: 77);
    const page = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(40),
        height: SizeSpec.fixed(12), children: [
            b.add(Widget(kind: WidgetKind.text, text: "page", hitId: 1, focusable: true)), dlg]));
    auto tree = b.finish(page);
    const frames = layout(tree);

    const arena = overlayArena(tree, frames);
    const id = dialogHandle(arena, 77);
    assert(id && arena[id].modal);
    assert(frames[dlg].rect == frames[page].rect, "the scrim covers its anchor, the window");
    assert(hitAt(hoverTargets(tree, frames), 0.5f, 0.5f) == 0, "the page is cut off beneath it");
    assert(focusTargets(tree, frames) == [40, 41], "Tab stays among its buttons");
    assert(!dismissal(dialogDismissal, DismissInput(DismissReason.outsidePress)).close);
}

/// A reply carries its dialog's handle and key, and the layer drops one whose
/// dialog has closed, even when a new one took its slot (`MDL13`).
@("overlay.surfaces.staleReplyDropped")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : overlayArena;

    WidgetTree withDialog(size_t key)
    {
        auto b = Builder();
        const dlg = dialog(b, "Q", b.add(Widget(kind: WidgetKind.text, text: "?")), ["ok"],
            (i) => 50 + i, key: key);
        return b.finish(b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.text, text: "page")), dlg])));
    }

    auto first = withDialog(1);
    const a = overlayArena(first, layout(first));
    const reply = replyFrom(a, 1, 0);
    assert(accepts(a, reply));

    auto second = withDialog(2); // the first closed; another opened in its slot
    const next = overlayArena(second, layout(second));
    assert(next.isOpen(reply.dialog), "the slot is open again…");
    assert(!accepts(next, reply), "…but not by the dialog that reply answers");
    assert(accepts(next, replyFrom(next, 2, 0)));

    // A dismissal answers it too, carrying the same handle.
    const shut = replyDismissed(next, 2, DismissReason.closeRequest);
    assert(accepts(next, shut) && shut.dismissed == DismissReason.closeRequest);

    // Once it animates out, it has answered: nothing more is accepted.
    second.nodes[next[shut.dialog].node].overlay.closing = true;
    const exiting = overlayArena(second, layout(second));
    assert(exiting.isOpen(shut.dialog) && exiting[shut.dialog].closing);
    assert(!accepts(exiting, replyFrom(next, 2, 0)), "a closing dialog takes no reply");
}
