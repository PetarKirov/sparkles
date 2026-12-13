/**
BDD integration tests for selection copy (`SEL4` / `TSL2`).

Tests that the copy keys (`y`, and Cmd+C in its producer encodings) reliably copy
the selected source text. The window runs the same viewer as the terminal (hue
plan `H4`), so one adapter covers both arms.
*/
module test.selection.copy;

version (unittest):

import std.algorithm.searching : canFind;

import sparkles.input.events : Event, Key, KeyAction, KeyEvent, Mods, Point,
    PointerAction, PointerButton, PointerEvent;
import sparkles.syntax : LabelSet, MdBlock, MdBlockKind, MdDoc, MdInline,
    MdInlineKind, Span;
import sparkles.ui.theme : Theme;
import sparkles.ui.themes : builtinDark;

import sparkles.doc_view.preview_model : PreviewModel;
import tui : PreviewTui;

/// Common interface adapter for TUI mode.
struct TuiModeAdapter
{
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    string clip;
    bool clipReady;

    void open(string text)
    {
        auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.paragraph, inlines: [
                MdInline(kind: MdInlineKind.text, span: Span(0, text.length))]),
        ]), text);

        t.title = "sample.md";
        t.source = text;
        t.model = PreviewModel(present: true, doc: doc);
        t.labels = LabelSet.standard();
        t.names = names[];
        t.themes = themes[];
        t.vm.showPreview = true;
        t.resize(80, 24);
        t.relayout();
    }

    void select(long minOffset, long maxOffset)
    {
        // The paragraph is one line on content row 1, one column in (the
        // pad): drag from the first offset's cell to the last one's.
        t.handle(Event(PointerEvent(action: PointerAction.press,
            button: PointerButton.left, pos: Point(1 + cast(int) minOffset, 1))));
        t.handle(Event(PointerEvent(action: PointerAction.drag,
            button: PointerButton.left, pos: Point(1 + cast(int) maxOffset, 1))));
    }

    bool sendKey(in KeyEvent k)
    {
        const handled = t.handle(Event(k));
        const c = t.takeClipboard();
        if (c.length > 0)
        {
            clip = c.dup;
            clipReady = true;
        }
        return handled;
    }

    string clipboard() const => clip;
}

/// Common interface adapter for GUI mode.
/// Replayable test body for selection copy across producers (`SEL4` / `TSL2`).
void testSelectionCopyAcrossProducers(Mode)()
{
    static immutable string sample = "Hello, world! Selection copy test line.";

    // The copy keys, in the spellings they arrive in across backends and
    // producers. Ctrl+C is not one: it is the host's interrupt (`KBD3`).
    KeyEvent[3] copySpellings = [
        // 1. `y`, the universal copy (`TKB2`)
        KeyEvent(Key.char_, 'y'),
        // 2. macOS Cmd+C (super_ modifier, e.g. from CSI u over SSH)
        KeyEvent(Key.char_, 'c', Mods(super_: true)),
        // 3. macOS Cmd+C with unshifted codepoint
        KeyEvent(Key.char_, 0, Mods(super_: true), KeyAction.press, 'c'),
    ];

    foreach (k; copySpellings)
    {
        Mode mode;
        mode.open(sample);
        mode.select(0, 13);
        mode.sendKey(k);
        assert(mode.clipReady, "copySelection was not triggered for copy event");
        assert(mode.clipboard.canFind("Hello, world!"),
            "Clipboard did not contain the expected selected text");
    }
}

@("selection.copy.tui")
unittest
{
    testSelectionCopyAcrossProducers!TuiModeAdapter();
}

@("selection.copy.notificationBox")
unittest
{
    import core.time : msecs;
    import sparkles.ui_tui : Grid;

    TuiModeAdapter adapter;
    adapter.open("Hello notification test!");
    adapter.select(0, 5);
    adapter.sendKey(KeyEvent(Key.char_, 'y'));

    assert(adapter.clipReady);
    assert(adapter.t.toastVisible, "toast should be visible after copying");

    Grid g;
    g.resize(80, 24);
    adapter.t.paint(g);

    // The window's chip at the top right: one filled row under the
    // header, the ✓ beside the message, no frame.
    bool foundMessage = false;
    bool foundFrame = false;
    foreach (y; 0 .. 5)
    {
        string rowText;
        foreach (x; 40 .. 80)
            rowText ~= g[cast(ushort) x, cast(ushort) y].grapheme;
        if (rowText.canFind("Copied to clipboard") && rowText.canFind("✓"))
            foundMessage = true;
        if (rowText.canFind("┌") || rowText.canFind("└"))
            foundFrame = true;
    }
    assert(foundMessage, "Notification box content with 'Copied to clipboard' was not found near top right");
    assert(!foundFrame, "the chip has no frame");

    // Advance toast past hold duration
    adapter.t.tickToast(2000.msecs);
    assert(!adapter.t.toastVisible, "toast should expire after its duration");
}
