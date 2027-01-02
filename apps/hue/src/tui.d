// hue's terminal document viewer — the `workspace` split's right pane (and the
// whole screen when the explorer is hidden). Every view — the markdown
// preview, the twoslash overlay, and the raw highlighted source — renders
// through the composable widget pipeline. Painted into a `sparkles.tui.Grid`
// at the pane's origin; the workspace's `Terminal` cell-diffs each frame.
//
// Covers scrolling, a raw/preview toggle, live theme cycling, a cell scrollbar,
// mouse (wheel + scrollbar + drag-selection → OSC 52), incremental search,
// folding, and reflow on resize. Posix-only.
module tui;

version (Posix):

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.term_color : mix;
import sparkles.code_instrumentation : CoveragePlan;
import sparkles.diff.model : DiffDoc;
import sparkles.doc_view.diff_session : DiffSession, SessionEntry;
import sparkles.doc_view.diff_view : TypeOverlay;
import sparkles.source_view.markdown : FenceScroll, TableScroll;
import sparkles.doc_view.table_select : serializeTable, TableCopyFormat, TableRegion,
    tableSelection;
import selection_drag : ownTextDomain, Regime, SelectionDrag, SelectionHit;
import sparkles.ui.components.table : GridHit;
import sparkles.doc_view.scroll_latch : LatchTarget, ScrollLatch;
import sparkles.doc_view.view_ops : presentInPlace;
import sparkles.ui.pointer_affordance : Affordance;
import sparkles.ui.components.scroll_body : scrollSeconds;
import sparkles.ui.scroll_axis : ScrollAxis;
import std.math : round;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.doc_view.dsv_view : DsvCopy, serializeGridCopy;
import core.time : Duration, msecs;
import input_line : InputState, LineStep, Mode;
import keymap : Binding, bindingsAt, Chord, Command, InputMode, KeyContext;
import sparkles.ui.keymap : KeyCommand;
import gui_state : GuiCapture;
import lantern : defaultDelay, LanternState, ltnStep = step, ltnTick = tick,
    untilShown, LtnStepKind = StepKind;
import sparkles.ui.components.lantern_view : BoxLayout, LabelArena,
    LanternStyle, Placement,
    viewLantern;
import sparkles.doc_view.document : DiffEmphasis, DiffSides;
import forge : ReviewDraft;
import review_store : applySuggestionAtCursor, persistFolds, postComment, refreshLocalThreads,
    resolveCommentAtCursor, ReviewSession,
    toggleViewedAtCursor;
import sparkles.doc_view.conflict_view : Pick;
import staging : StageAction, stageResolvedFile;
import sparkles.ui.editor.field : FieldSetup, serveField = serveClipboard;
import sparkles.ui.editor.keys : EditorTarget;
import sparkles.base.text.writers : writeInteger;

/// The conflict view's keys in the terminal (`CFV3`, `CFV4`), said under its
/// header.
enum string conflictKeysHint =
    "} { move · o t b B take · u undo · E edit · Alt-S save · space stage · Esc leave";

import sparkles.syntax : ColorDepth, HighlightEvent, LabelSet, ResolvedTheme,
    RgbColor, toRgb;
import sparkles.ui.theme : Theme;
version (unittest) import sparkles.ui.themes : builtinDark;

import sparkles.syntax.md.model : MdBlock, MdBlockKind, Span;
import sparkles.syntax.ts.injection : TsConfigCache;
import sparkles.twoslash.protocol : NodeType, TwoslashReturn;
import sparkles.twoslash.render_widgets : viewHoverPopup, viewTwoslashDocument;
import sparkles.twoslash.signature_layout : ExpandedRegions;

import sparkles.base.term_style : TextAttr, UnderlineStyle;
import sparkles.input : EndOfInput, Event, isEndOfInput, Key, KeyEvent,
    match, PasteEvent, PointerAction, PointerButton, PointerEvent, ResizeEvent, WheelEvent;
import sparkles.ui.canvas : DrawOp;
import sparkles.ui.components.chrome : headerBar;
import sparkles.ui.display_list : buildDisplayList;
import sparkles.ui.geometry : Constraints, Point, Rect, SizeSpec;
import sparkles.ui.hit_ids : HitRegistry;
import sparkles.ui.layout : Frame, layout;
import sparkles.ui.paragraph : Paragraphs;
import sparkles.ui.paragraph_state : CellSpan, clampParagraphs, keepParagraphs, selectionSpans,
    sourceNearestAt;
import sparkles.ui.state : Axis, DisclosureState, DocRow, HoverTarget,
    ScrollbarState, scrollbarThumb,
    Timeline;
import sparkles.ui.style : Slot,
    TextStyle;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
import popup_trigger : TwoslashTrigger;
import sparkles.input.capability : cellPointer, InputCapabilities;
import sparkles.input.events : isDismiss, KeyAction;
import sparkles.input.gesture : PointF;
import sparkles.ui.overlay.policy : DismissReason, OpenCause;
import cell_target : GridTarget, isCellTarget;
import sparkles.ui_tui : Cell, CellStyle, Color, Grid;

import sparkles.doc_view.ansi_model : Attr, BackgroundMode;
import sparkles.doc_view.viewer_model : ViewerModel;
import format_preview : formatPreviewActive, formatSession, formatPreviewChip,
    formatPreviewCycle, formatPreviewNudge, formatPreviewPump,
    formatPreviewRulerCol, formatPreviewRulerDragging, formatPreviewRulerHits,
    formatPreviewRulerPointer, formatPreviewToggle;
import sparkles.doc_view.preview_model : PreviewModel, stripSgr;

private enum RgbColor fallbackFg = RgbColor(0xcc, 0xcc, 0xcc);
private enum RgbColor fallbackBg = RgbColor(0x1e, 0x1e, 0x1e);

// A cell style from the preview's neutral RgbColor + `Attr` bits (underline is a
// first-class field on the compact style, not a `TextAttr` bit).
private CellStyle cellStyle(RgbColor fg, bool hasBg, RgbColor bg, ubyte attrs)
    @safe pure nothrow @nogc
{
    TextAttr ta;
    if (attrs & Attr.bold)          ta = ta | TextAttr.bold;
    if (attrs & Attr.italic)        ta = ta | TextAttr.italic;
    if (attrs & Attr.strikethrough) ta = ta | TextAttr.strikethrough;
    return CellStyle(
        fg: Color.fromRgb(fg),
        bg: hasBg ? Color.fromRgb(bg) : Color.init,
        attrs: ta,
        underline: (attrs & Attr.underline) ? UnderlineStyle.single : UnderlineStyle.none);
}


/// The scrolling viewer state: the document (markdown model or raw source), the
/// theme list, and the current scroll / theme / view-mode. The active view's
/// widget tree is laid out once per theme / width / view change; each frame
/// paints its precomputed ops into a cell grid with a scroll offset.
struct PreviewTui
{
    /// The one document-pane Whole (`IXB5`): document, theme-resolved
    /// colors, the widget pipeline, folds, scroll and search live in the
    /// SAME model the GUI drives — this pane keeps only what is genuinely
    /// terminal-shaped (grid painting, key decode, OSC 52, the scrollbar
    /// machines, the search input buffer).
    ViewerModel vm;

    /// Embedded panes let `DockContainer` reserve, paint and drive their
    /// outer bars. A standalone viewer leaves this false and keeps the same
    /// self-contained component it has always been.
    bool externalScroll;

    /**
    Paint as a bare document: no status bar, no fold column (`PKL2`).

    An embedded preview is a WINDOW ONTO a document, not a viewer of one.
    Its status bar repeats what the panel's own header already says, its
    fold triangles offer an interaction the reader did not come here for,
    and both spend columns and a row that the document itself wants — in a
    pane that is already the narrower half of an overlay.
    */
    bool bareChrome;

    BackgroundMode background;      // (kept for the caller; the viewer paints full-bg)
    ColorDepth depth;               // (unused: the cell renderer emits truecolor)

    /**
    The document body's rect in pane-local cells (`SCV7`).

    An external bar owner must measure against the rows the document
    actually occupies, and those move with the pane's chrome: a bare pane
    has no header, so its body starts at row 0 and is one row taller. Hosts asked with a literal `Rect(0, 1, w, rows - 2)`
    before this, which put the horizontal bar two rows above the body's
    bottom the moment `bareChrome` was set.
    */
    Rect docBody() const @safe pure nothrow @nogc
        => Rect(0, bodyTop, width, bodyRows);

    /// The scroll extents an external bar owner reads (`SCV1`): the
    /// document's total visual rows and the body viewport — what the
    /// picker's preview needs to run the pane's own `vm.scroll` machines
    /// from outside.
    long docRows() const @safe pure nothrow @nogc => lineCount;
    /// ditto
    int docViewRows() const @safe pure nothrow @nogc => bodyRows();

    /// The vertical scrollbar machine — the model's ScrollView axis
    /// (SCV1: one value, both backends), kept under its pane-local name;
    /// the workspace reads `sb.dragging`/`sb.shape` for capture/pointers.
    ref inout(ScrollbarState) sb() inout return @safe pure nothrow @nogc
        => vm.scroll.v;
    private int width, height;      // pane size in cells
    /// Grid column of the pane's left edge — 0 when full-screen; the split
    /// workspace places the viewer right of the explorer. Pointer events are
    /// translated to pane-local coordinates by the caller.
    int originX;

    /// Whether this pane holds the workspace focus (a standalone viewer is
    /// always focused). The header title renders accented when focused,
    /// muted otherwise — the at-a-glance focus indicator.
    bool focused = true;

    /// Set by the `toggleInspector` command arm; the workspace drains it and
    /// flips the pane (the pane arrangement is the workspace's, not this
    /// viewer's — the `tree.picked` handoff pattern). A standalone viewer
    /// (no workspace) simply never reads it.
    bool inspectorToggleRequested;

    /// ditto — the `pickerFiles` command arm (`<leader>ff`): the corpus and
    /// the loader are the workspace's, so the pane reports the intent.
    bool pickerRequested;
    /// ditto — the `pickerGrep` arm (`<leader>/`, `PKS2`).
    bool grepRequested;
    /// ditto — the `pickDubConfiguration` arm (`<leader>cc`, `LIV10`).
    bool dubConfigRequested;

    /// ditto — the `toggleExplorer` arm (`e`, `<leader>e`): the pane split is
    /// the workspace's, so the pane reports the intent. This is what retired
    /// the workspace's hand-rolled `'e'` interception (its fourth copy of the
    /// policy) — and what makes `<leader>e` actually work in the terminal,
    /// which the interception never saw because the leader lives in the
    /// pane's own lantern.
    bool explorerToggleRequested;
    /// ditto — `Tab`/`Shift-Tab` (`KBD1`): which pane holds focus is
    /// the workspace's. Standalone, nothing drains it: one pane, nothing to
    /// cycle.
    bool focusCycleRequested;

    /// The source byte at pane-local `p`, else `-1` — the inspector's
    /// hover-sync feed. Char-precise through the identity channel where the
    /// point carries one; else the row's whole span (the TUI's granularity).
    long offsetAt(Point p) @system
    {
        const bodyRows = this.bodyRows();
        if (p.y < bodyTop || p.y >= bodyTop + bodyRows
            || vm.rows.length == 0)
            return -1;
        const line = vm.top + (p.y - bodyTop);
        if (line < 0 || line >= cast(long) vm.rows.length)
            return -1;
        // Pinned-aware (see `ViewerModel.pinnedCols`): a pointer over a gutter
        // strip addresses that strip, not the code scrolled underneath it.
        const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const pinned = hx > 0 ? vm.pinnedCols : 0;
        const off = vm.sourceAt((p.x - padX < pinned ? p.x - padX : p.x - padX + hx) + pointerWithin.x,
            line + pointerWithin.y);
        if (off >= 0)
            return off;
        const r = vm.rows[cast(size_t) line];
        return r.srcStart != size_t.max ? cast(long) r.srcStart : -1;
    }

    // The line-input bar (`/` search, the DSV filter prompt): the SAME
    // `InputState` the window drives, not a second one. The hand-rolled
    // `char[256]` this replaced wrote `cast(char) e.ch`, so a non-ASCII
    // keystroke truncated a code point into a stray byte and handed the
    // shared matcher a query the window could never have produced (`UIA13`:
    // one matcher is necessary, one input is what makes it sufficient).
    private InputState inp;

    // Selection (mouse drag) → the clipboard: a range of source bytes, or
    // cells of one table (`SEL1`, `TBL1`, `TBL4`); `selBg` tints what it
    // covers. Source bytes outlive a relayout, so a resize keeps it.
    private SelectionDrag sel;
    private RgbColor selBg;

    // Search-match tints, in cell space. The window paints translucent gold
    // over each match and a stronger orange over the current one
    // (`matchTint`/`currentMatchTint` in `gui.d`); a cell has no alpha, so the
    // same colours are pre-mixed against the page background at the window's
    // alphas — 70/255 and 130/255. This is `SCB2`-style degradation stated in
    // the code rather than left to drift: the same colour, reached the way a
    // grid can reach it.
    private RgbColor matchBg;
    private RgbColor curMatchBg;
    private SharedBuffer!char clip;
    private bool clipReady;

    /// `DST2`/`DST4`: the answer to the reviewer's last write action, shown
    /// in the toast, as the window shows it (`UIA13`); it reads back until
    /// the next keystroke. A write that reports nothing is indistinguishable
    /// from a key that is not bound.
    private string notice_;
    /// ditto
    private string notice() const @safe pure nothrow @nogc => notice_;
    /// ditto
    private void notice(string msg) @safe pure nothrow @nogc
    {
        notice_ = msg;
        if (msg.length)
            showToast(msg);
    }
    /// The key table and clipboard of the pane's fields (`EDK1`, `EDY5`):
    /// the terminal's by default, the window's where the workspace runs in
    /// one ($(LREF useFields)).
    private FieldSetup fieldSetup;
    /// The key table the document's editors start with (`DST5`, `DCM2`,
    /// `CFV4`).
    EditorTarget editorTarget = EditorTarget.terminal;

    /// Sets up the input line and the document's editors with `setup`.
    void useFields(FieldSetup setup) @safe pure nothrow @nogc
    {
        fieldSetup = setup;
        inp.setup = setup;
        editorTarget = setup.target;
    }

    // The open editor, set up as `useFields` said: its key table and what
    // the host's clipboard can do, before it sees a key.
    private void setUpEditor() @system pure nothrow @nogc
    {
        if (vm.conflictOpen && vm.conflict.editing)
            fieldSetup.applyTo(vm.conflict.result);
        else if (vm.composing)
            fieldSetup.applyTo(vm.composer);
        else if (vm.diffEditing)
            fieldSetup.applyTo(vm.diffEdit.field);
    }

    /**
    Does the clipboard work the open field asked for (`EDY5`): a copy, and
    a paste answered with `clipboard`'s text once the host has answered
    (`INP25`). A search the paste edited jumps, as a typed one does.
    */
    void serveClipboard(Clipboard)(in Clipboard clipboard) @system
    {
        if (vm.diffEditing || vm.composing || vm.conflictOpen && vm.conflict.editing)
        {
            setUpEditor();
            if (vm.conflictOpen && vm.conflict.editing)
                cast(void) serveField(vm.conflict.result, clipboard);
            else if (vm.composing)
                cast(void) serveField(vm.composer, clipboard);
            else
                vm.diffEditServe(clipboard);
        }
        else if (searching)
            searchStep(inp.serve(clipboard));
        else if (filtering || gotoing)
            cast(void) inp.serve(clipboard);
    }

    /// `DST4`: a discard is armed but not yet confirmed. Destroying work
    /// takes two deliberate keystrokes, and the second is `y` — never the
    /// same key again, so a repeated `X` cannot run away with the file.
    private bool discardArmed;
    /// The host's "the diff changed underneath us" hook: applying a patch
    /// invalidates the document, and only the host owns the loader that
    /// produced it.
    void delegate() @system onStaged;
    /// The repository the patches apply in (the host's working directory
    /// when empty).
    string repoRoot;

    /// The key guide's pending path (`LTN2`) — what `zPending` used to be,
    /// except it handles every prefix, three levels deep, and can say what
    /// follows.
    private LanternState lantern;

    /// The guide's taste settings (`CFG18`), config-owned: the reveal delay
    /// (`Duration.max` = disabled — sequences still resolve, the panel just
    /// never opens) and where the panel sits.
    Duration lanternDelay = defaultDelay;
    /// ditto
    Placement lanternPlacement = Placement.classic;

    /// How long until the guide's panel appears (`LTN4`); `Duration.max` when
    /// nothing is pending. The host uses it as its poll timeout, so the panel
    /// opens on time with no keystroke to wake it.
    Duration untilLanternShown() const @safe pure nothrow @nogc
        => .untilShown(lantern, lanternDelay);

    /// ditto — advances the clock when that wait expires.
    void tickLantern(Duration elapsed) @safe pure nothrow @nogc
    {
        ltnTick(lantern, elapsed, lanternDelay);
    }

    // ── In-app notification toast (e.g. copy feedback) ──────────────────────
    private Timeline toast;
    private string toastMsg;
    private bool toastSuccess;
    private static immutable Timeline.Config toastCfg = Timeline.Config(holdMs: 1600);

    /// Show an in-app notification box near the top right; a `success`
    /// wears the `✓`, as in the window.
    void showToast(string msg, bool success = false) @safe pure nothrow @nogc
    {
        toast = Timeline.triggered(toastCfg);
        toastMsg = msg;
        toastSuccess = success;
    }

    /// Whether the notification toast is currently visible.
    bool toastVisible() const @safe pure nothrow @nogc
        => toast.visible;

    /// Advances the notification toast clock.
    void tickToast(Duration elapsed) @safe pure nothrow @nogc
    {
        if (toast.visible)
            toast = toast.stepped(cast(int) elapsed.total!"msecs", toastCfg);
    }

    /// Whether a key sequence is in flight (`LTN1`): the workspace must not
    /// intercept a key that is the tail of one.
    bool lanternPending() const @safe pure nothrow @nogc
        => lantern.active;
    /// The guide's label arena, reused across frames (`NFR2`).
    private LabelArena ltnLabels;

    // Twoslash hover popups in the pane: the hover-typed node indices (for
    // `p` cycling) and the selected one (-1 = none; click toggles).
    private size_t[] hoverNodes;
    private int hoverSel = -1;
    // What opens and closes it on this terminal (`TRG1`, `DSM1`): hover where
    // bare motion was negotiated, a click that pins it where it was not.
    // `hoverSel` is derived from it by `syncHover`.
    // Until the host says otherwise, a terminal reports no bare motion: it is
    // off by default (`TRG11`).
    private TwoslashTrigger hoverTrig = TwoslashTrigger.on(() {
        auto c = cellPointer;
        c.hover = false;
        return c;
    }());
    private bool hoverAnnounced;
    // Where the open popup painted, in pane cells: hover hysteresis.
    private Rect hoverPopupRect;
    // A left press the popup took: its drags and its release are the
    // popup's too, never a selection in the text beneath.
    private bool popupGesture;
    // The popup as last painted, for a selection in it: its tree re-keyed
    // onto the text it shows (`ownTextDomain`), its frames, where it sat
    // (pane cells), and which node it answered.
    private WidgetTree popTree;
    private Frame[] popFrames;
    private Paragraphs popHost; // where its prose is set, in a window
    private string popText;
    private Point popAt;
    private long popNode = -1;
    // A selection in the popup, and whether a drag is extending it.
    private SelectionDrag popSel;
    private bool popDragging;
    // The popup was drawn by the last paint: an anchor scrolled out of the
    // text draws none, and what is not on screen takes no Back, Escape or
    // press (`LYR`, `DSM3`).
    private bool popupOnScreen;
    // The Back or Escape that closed a popup is still held: its repeats are
    // spent, not read as a second dismissal of something else.
    private bool dismissHeld;
    // A window has a frame clock: hover waits out its warm-up and lingers
    // through its cool-down there (`TRG6`); a terminal collapses both.
    private bool hoverFrameClock;
    private long hoverNowMs;
    // The pointer is on the popup drawn last: a lingering popup stays.
    private bool hoverOverPopup;
    // When the shown token became the shown one, on the frame clock: its
    // emphasis stroke fades in from there. `-1`: drawn whole (no clock, or
    // opened by the application).
    private long hotSinceMs = -1;
    // How long the stroke takes to fade in.
    private enum hotFadeMs = 300;

    /**
    The terminal's declared input (`TRG1`): resolves the popup's trigger
    against it, and toasts the substitution the first time it differs, so a
    reader without motion reporting learns that a click pins the popup
    (`TRG4`).
    */
    void inputCapabilities(in InputCapabilities caps, bool frameClock = false) @safe
    {
        auto next = TwoslashTrigger.on(caps, frameClock);
        if (next.triggers != hoverTrig.triggers || frameClock != hoverFrameClock)
        {
            next.open(hoverTrig.shown, hoverTrig.cause);
            hoverTrig = next;
            hoverFrameClock = frameClock;
            hoverAnnounced = false;
        }
        if (hoverAnnounced || !tw.code.length)
            return;
        hoverAnnounced = true;
        if (const msg = hoverTrig.notice)
            showToast(msg);
    }

    /// The pointer moved onto another pane: no token is under it, which
    /// ends a hover popup (`DSM7`).
    void pointerLeftText() @safe pure nothrow @nogc
    {
        hoverOverPopup = false;
        hoverTrig.hovered(0, false);
        syncHover();
    }

    /// The pointer left the pane: a block bar it lit drops the hover, and
    /// nothing here is under it (`INP29`).
    void pointerLeftPane() @system
    {
        hoverAffordance = Affordance.inert;
        blockBarHover(Point.init, false);
    }

    /// A left press or release routed off the document (a divider, another
    /// pane) is outside the popup: it arms and completes its dismissal
    /// (`DSM4`).
    /// `at` is the window cell: a release another pane's capture routed
    /// may still end on the popup, which then stays.
    void pointerOutsideText(PointerAction action, Point at) @safe
    {
        if (!showPreview || !tw.code.length)
            return;
        const local = Point(at.x - originX, at.y);
        const onPop = local.y >= 1 && local.y <= bodyRows() && hoverPopupRect.contains(local);
        // Over the text, the token there: a release over the trigger's own
        // token keeps its popup, as one routed through the document does.
        const node = local.y >= 1 && local.y <= bodyRows() && !onPop
            && local.x >= 0 && local.x < width ? hoverNodeAt(local) : 0;
        if (action == PointerAction.press)
            cast(void) hoverTrig.pressed(node, onPop);
        else if (action == PointerAction.release)
            cast(void) hoverTrig.released(node, onPop);
        syncHover();
    }

    /// A left press off the document (a divider, another pane) that a
    /// pinned popup's dismissal spends (`DSM5`): true when it was, and the
    /// dock must not see it.
    bool pressOffTextSpent(Point at) @safe pure nothrow @nogc
    {
        if (!showPreview || !tw.code.length)
            return false;
        const local = Point(at.x - originX, at.y);
        // Only a press on the text itself is the document's to route; the
        // scrollbars, like a divider, would act before the viewer sees it.
        if (local.x >= 0 && local.x < padX + contentWidth && local.y >= 1
            && local.y <= bodyRows())
            return false;
        // A popup scrolled out of the text still closes, but spends nothing
        // the reader could not see it take.
        if (!popupOnScreen || !hoverTrig.spends(0, false))
            return false;
        cast(void) hoverTrig.pressed(0, false);
        syncHover();
        return true;
    }

    /**
    Hover intent's clock (`TRG6`, `TRG10`): where there is a frame clock,
    what shows is decided at `nowMs`, once the warm-up has passed and until
    the cool-down has. Answers whether the popup on screen changed;
    `hoverWakeAfter` says when it next can on its own.
    */
    bool tickHover(long nowMs) @safe pure nothrow @nogc
    {
        if (!hoverFrameClock)
            return false;
        // A stroke that was fading changed too, the tick it ends on included.
        const wasFading = hotFading;
        hoverNowMs = nowMs;
        const was = hoverSel;
        syncHover();
        return hoverSel != was || wasFading || hotFading;
    }

    /// Milliseconds until hover intent next changes on its own, for the
    /// host's wake; `long.max` when nothing is armed (`TRG10`).
    long hoverWakeAfter() const @safe pure nothrow @nogc
        => !hoverFrameClock ? long.max
            : hotFading ? 16 : hoverTrig.wakeAfter(hoverNowMs);

    // Whether the shown token's stroke is still fading in.
    private bool hotFading() const @safe pure nothrow @nogc
        => hoverSel >= 0 && hotSinceMs >= 0 && hoverNowMs - hotSinceMs < hotFadeMs;

    // The stroke's opacity now: 0 when its token became the shown one,
    // whole `hotFadeMs` later.
    private ubyte hotStrokeAlpha() const @safe pure nothrow @nogc
    {
        if (hotSinceMs < 0 || hoverNowMs - hotSinceMs >= hotFadeMs)
            return 0xFF;
        const t = hoverNowMs - hotSinceMs;
        return cast(ubyte)((t < 0 ? 0 : t) * 0xFF / hotFadeMs);
    }

    /**
    Whether Back or Escape `k` is the popup's: it closes the popup drawn on
    screen ahead of anything else Back means (`DSM3`), and the repeats of
    the one that did are spent.
    */
    bool takesDismiss(in KeyEvent k) const @safe pure nothrow @nogc
        => (k.action == KeyAction.repeat && dismissHeld)
            || (isDismiss(k) && hoverSel >= 0 && popupOnScreen && !lantern.active);

    /// The popup's trigger state, for tests and the recording (`DSM2`).
    ref const(TwoslashTrigger) hoverTrigger() const return @safe pure nothrow @nogc
        => hoverTrig;

    // `hoverSel` from the trigger state: the index of the shown node.
    private void syncHover() @safe pure nothrow @nogc
    {
        const was = hoverSel;
        // Without a frame clock the timing collapsed, so what is open shows
        // on the event itself (`TRG6`); with one, as of the last tick.
        const vis = hoverTrig.visible(hoverNowMs, hoverOverPopup);
        hoverSel = -1;
        foreach (i, ni; hoverNodes)
            if (ni + 1 == vis)
                hoverSel = cast(int) i;
        if (hoverSel != was)
        {
            hoverExpanded = null;
            hotSinceMs = hoverSel >= 0 && hoverFrameClock ? hoverNowMs : -1;
        }
        if (hoverSel < 0)
            hoverPopupRect = Rect.init;
    }

    // The hover node (+1) at pane cell `pos`, or 0.
    private size_t hoverNodeAt(Point pos) @safe
    {
        const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        // The document starts `padX` columns in and `bodyTop` rows down;
        // scrolled sideways, the pinned gutter covers its first columns;
        // past its last, the scrollbar paints over what it lays out.
        if (pos.x < padX || pos.x - padX >= contentWidth
            || (hx > 0 && pos.x - padX < vm.pinnedCols))
            return 0;
        const off = vm.sourceAt(pos.x - padX + hx + pointerWithin.x,
            top + (pos.y - bodyTop) + pointerWithin.y);
        if (off >= 0)
            foreach (ni; hoverNodes)
                if (off >= cast(long) tw.nodes[ni].start
                    && off < cast(long)(tw.nodes[ni].start + tw.nodes[ni].length))
                    return ni + 1;
        return 0;
    }
    // Which collapsed runs of the focused popup's signature are open. Per
    // popup: moving to another node asks a fresh question.
    private ExpandedRegions hoverExpanded;

    // ── the model's vocabulary, forwarded (IXB5) ─────────────────────────────
    // The old field names keep working for the methods below and every host
    // and test; the storage is the model's — one copy, no disagreement.
    ref inout(string) title() inout return @safe pure nothrow @nogc => vm.title;
    ref inout(const(char)[]) source() inout return @safe pure nothrow @nogc => vm.source;
    ref inout(const(HighlightEvent)[]) events() inout return @safe pure nothrow @nogc => vm.events;
    ref inout(string) lang() inout return @safe pure nothrow @nogc => vm.lang;
    ref inout(PreviewModel) model() inout return @safe pure nothrow @nogc => vm.preview;
    ref inout(TwoslashReturn) tw() inout return @safe pure nothrow @nogc => vm.tw;
    ref inout(TsConfigCache*) cache() inout return @safe pure nothrow @nogc => vm.cache;
    ref inout(LabelSet) labels() inout return @safe pure nothrow @nogc => vm.labels;
    ref inout(const(string)[]) names() inout return @safe pure nothrow @nogc => vm.names;
    ref inout(immutable(Theme)[]) themes() inout return @safe pure nothrow @nogc => vm.themes;
    ref inout(int) tabWidth() inout return @safe pure nothrow @nogc => vm.tabWidth;
    ref inout(bool) listWhitespace() inout return @safe pure nothrow @nogc => vm.listWhitespace;
    ref inout(bool) codeLineNumbers() inout return @safe pure nothrow @nogc => vm.codeLineNumbers;

    private ref inout(size_t) themeIdx() inout return @safe pure nothrow @nogc => vm.themeIdx;
    private ref inout(long) top() inout return @safe pure nothrow @nogc => vm.top;
    private ref inout(bool) showPreview() inout return @safe pure nothrow @nogc => vm.showPreview;
    private ref inout(ResolvedTheme) theme() inout return @safe pure nothrow @nogc => vm.current;
    private RgbColor pageFg() const @safe pure nothrow @nogc => vm.pageFg;
    private RgbColor pageBg() const @safe pure nothrow @nogc => vm.pageBg;
    private RgbColor gutterFg() const @safe pure nothrow @nogc => vm.gutterFg;
    private RgbColor sbTrack() const @safe pure nothrow @nogc => vm.sbTrack;
    private RgbColor sbThumb() const @safe pure nothrow @nogc => vm.sbThumb;
    private ref const(WidgetTree) mdTree() const return @safe pure nothrow @nogc => vm.tree;
    private const(Frame)[] mdFrames() const @safe pure nothrow @nogc => vm.frames;
    private const(DrawOp)[] mdOps() const @safe pure nothrow @nogc => vm.ops;
    private const(DocRow)[] mdRows() const @safe pure nothrow @nogc => vm.rows;
    private const(HoverTarget)[] mdTargets() const @safe pure nothrow @nogc => vm.targets;
    private alias FoldOp = ViewerModel.FoldOp;

    /**
    Asks `registry` for the document's hit blocks (`INP27`): call it on every
    frame the pane is shown, `instance` telling this pane from the
    application's other document panes.
    */
    void claimHits(ref HitRegistry registry, size_t instance = 0) @system
    {
        cast(void) vm.claimHits(registry, instance);
    }

    private const(char)[] query() const return @safe pure nothrow @nogc => inp.query;

    /// What the line-input bar currently holds — the query as the shared
    /// matcher will see it. Public so a parity test can assert that both
    /// hosts reach `findMatches` with the same bytes, not merely the same
    /// function.
    const(char)[] inputQuery() const return @safe pure nothrow @nogc => inp.query;
    private bool searching() const @safe pure nothrow @nogc => inp.mode == Mode.search;
    /// The filter prompt (`DSF1`) — the search prompt's twin, same bar.
    private bool filtering() const @safe pure nothrow @nogc => inp.mode == Mode.dsvFilter;
    private bool gotoing() const @safe pure nothrow @nogc => inp.mode == Mode.gotoLine;

    /// The pane is consuming typed text (the workspace must not steal keys).
    bool inputActive() const @safe pure nothrow @nogc => inp.mode != Mode.normal;

    /// Whether there is something for `copySelection` to copy: a selection,
    /// or the inspector's extent.
    bool hasSelection() const @system pure nothrow @nogc
        => sel.active || vm.hasInspectExtent;

    /// Selects the theme by index (the workspace initializes the pane; the
    /// first `relayout` resolves it).
    void setTheme(size_t idx) @safe pure nothrow @nogc
    {
        themeIdx = idx < names.length ? idx : 0;
    }

    /// The active theme index — the workspace watches it to re-skin the
    /// explorer pane when ←/→ cycles the theme (`XPL5`).
    size_t themeIndex() const @safe pure nothrow @nogc => themeIdx;

    /// The active selection, read-only — the workspace (and its tests)
    /// observe it to verify pointer-capture routing.
    SelectionDrag selection() const @safe pure nothrow @nogc => sel;

    /// Sets the active selection.
    void setSelection(SelectionDrag s) @safe pure nothrow @nogc
    {
        sel = s;
    }

    /// Selects visual lines `first` to `last` inclusive: the source they
    /// show, from the first content row's start to the last one's end.
    void selectLines(long first, long last) @safe pure nothrow @nogc
    {
        size_t a = size_t.max, b;
        foreach (i; (first < 0 ? 0 : first) .. last + 1)
        {
            if (i >= lineCount)
                break;
            const r = mdRows[cast(size_t) i];
            if (r.srcStart == size_t.max)
                continue; // a decoration row
            if (r.srcStart < a)
                a = r.srcStart;
            if (r.srcEnd > b)
                b = r.srcEnd;
        }
        sel = a < b ? SelectionDrag.ofSource(a, b) : SelectionDrag.init;
    }

    /// Sets the pane size in cells (the workspace arranges; `relayout` after).
    void resize(int w, int h) @safe pure nothrow @nogc
    {
        width = w;
        height = h;
    }

    /// The pane's width in cells, as last resized.
    int paneWidth() const @safe pure nothrow @nogc => width;

    /**
    Follows a new pane height without laying the document out again: the
    scroll space takes the new row count and `top` stays on a real row. A
    view's layout reads the height only to fit the preview's fences
    (`ViewerModel.buildsPreview`); every other view is the same at any
    height, so a window dragged taller keeps the rows it built.
    */
    void fitRows() @safe pure nothrow @nogc
    {
        vm.viewRows = bodyRows();
        clampTop();
    }

    /// The text waiting to reach the system clipboard, if any (cleared by the
    /// take). The frame hands it to the host, which knows how this target
    /// carries one — OSC 52 on a terminal, the window system's own call in a
    /// window. Empty when nothing was copied.
    const(char)[] takeClipboard() return @safe pure nothrow @nogc
    {
        if (!clipReady)
            return null;
        clipReady = false;
        return clip[];
    }

    /// Visual line count of the active view — the scroll/selection/search space.
    private long lineCount() const @safe pure nothrow @nogc
        => cast(long) mdRows.length;

    /// Rebuild the laid-out lines for the current theme / width / view mode (GC;
    /// run on a theme, resize, or toggle change — never per frame). One column
    /// narrower than the pane — the last column holds the scrollbar.
    void relayout() @system
    {
        // The placeholder's inline ▸ is the fallback affordance, not the
        // default one: with the icon channel on, the arrow is in the gutter on
        // both backends and an inline copy of it is a second thing to click.
        vm.foldColumn = vm.foldColumn && !bareChrome;
        vm.inlineFoldMarker = !vm.foldColumn;
        vm.widthCols = contentWidth < 8 ? 8 : contentWidth;
        vm.viewRows = bodyRows();
        vm.applyTheme(themeIdx);
        // Selection tint: toward the theme link color, like the scrollbars.
        const linkC = toRgb(theme[theme.labels.resolve("markup.link")].fg, pageFg);
        selBg = mix(pageBg, linkC, 0.4);
        matchBg = mix(pageBg, RgbColor(255, 215, 0), 70.0 / 255.0);
        curMatchBg = mix(pageBg, RgbColor(255, 145, 0), 130.0 / 255.0);
        refreshHover();
        clampTop();
    }

    // The twoslash hover-typed node indices (for `p` cycling) follow the
    // document; the model owns everything else the rebuild derives.
    private void refreshHover() @safe pure nothrow
    {
        hoverNodes.length = 0;
        if (tw.code.length && showPreview)
            foreach (ni, ref const n; tw.nodes)
                if (n.type == NodeType.hover)
                    hoverNodes ~= ni;
    }

    /**
    The grid row the document body starts on.

    `1` normally — under the header — and `0` when the pane is bare
    (`PKL2`): an embedded preview has no header, so the row it would have
    occupied belongs to the document. Every place that maps a document row
    to a grid row goes through this, because a pane that PAINTS from 0 and
    HIT-TESTS from 1 is off by one everywhere the pointer goes.
    */
    private int bodyTop() const @safe pure nothrow @nogc
        => bareChrome ? 0 : 1;

    /// The column the document starts on: one cell of page background
    /// before it, as in the window (`UIA13`), and none for a bare pane.
    private int padX() const @safe pure nothrow @nogc
        => bareChrome ? 0 : 1;

    /// Columns the document is laid out in: the pane, minus the left pad
    /// and the last column when the pane paints its own scrollbar.
    private int contentWidth() const @safe pure nothrow @nogc
        => (externalScroll ? width : width - 1) - padX;

    /// Rows the document body occupies: the pane, minus whatever chrome it
    /// is wearing (the header, or nothing). The last row is the document's:
    /// an open prompt's input line is drawn over it, as in the window.
    private int bodyRows() const @safe pure nothrow @nogc
    {
        const chromeRows = bareChrome ? 0 : 1;
        return height > chromeRows ? height - chromeRows : 1;
    }

    /// The body rows actually on screen: none when the chrome fills the pane
    /// (`bodyRows` keeps one there, for the scroll arithmetic).
    private int shownBodyRows() const @safe pure nothrow @nogc
        => height > (bareChrome ? 0 : 1) ? bodyRows() : 0;

    private long maxTop() const @safe pure nothrow @nogc
        => vm.maxTopFor(bodyRows());

    /**
    A wheel notch, in whichever axis it names.

    Sideways is a horizontal axis (`WheelEvent.dx` — the terminal has decoded
    SGR buttons 66/67 into it since mouse input went in) or Shift plus a
    vertical notch, the convention every browser answers to and the one a
    phone can actually produce: a touch translation layer emits vertical
    notches, and the modifier is a key the soft keyboard has.

    $(B The innermost thing under the pointer wins.) A fence body scrolls its
    own viewport (`COD`); only when there is no fence there, or it is already
    at that edge, does the notch reach the document's own offset (`IXB2`).
    That is the same rule the vertical axis already follows, and it is what
    makes a wide table inside a fence and a wide document behave alike.
    */
    private bool handleWheel(in WheelEvent w) @system
    {
        // `SCV14`: a precise trackpad's distance is fractional (`exactX`,
        // `exactY`), so the fingers move a block or the document by the pixel;
        // a notch's is whole.
        const dx = w.exactX + (w.mods.shift ? w.exactY : 0);
        if (dx == 0 && w.mods.shift && !w.ends)
            return true; // a shifted notch never scrolls vertically
        const dy = dx != 0 ? 0 : w.exactY;
        // The gesture belongs to what was under the pointer where it began
        // (`ScrollLatch`, `SCV12`): a fence or a table that could move that
        // way keeps it, edge included; a notch after a pause starts anew, so
        // notch by notch a block still scrolls to its edge and the next
        // reaches the document (the COD6/TBL8 rule). `DSN4`: a grid that
        // owns the vertical axis owns every notch inside the pane — a cell's
        // border carries no source identity a table lookup could find.
        // `SCV14`: a terminal steps whole cells, a window glides — the
        // target says which, never this pane.
        if (latch.feed(vm, top + (w.pos.y - bodyTop), w, dx, dy,
                gridOwnsVertical()))
            return true;
        if (latch.target == LatchTarget.grid)
        {
            cast(void) scrollGridV(wholeCells(dy, wheelRestY));
            return true;
        }
        if (dx != 0)
            vm.scrollHorizontal(wholeCells(dx, wheelRestX));
        else if (docAxis.motion.instant)
            vm.scrollVertical(wholeCells(dy, wheelRestY), bodyRows());
        else
        {
            syncAxis();
            docAxis.wheel(w, scrollSeconds());
            applyAxis();
        }
        return true;
    }

    // The wheel's scroller for this gesture; a cell target's until the host
    // adopts its own (`adoptTarget`), as the document's axis is.
    private ScrollLatch latch = ScrollLatch(axis: ScrollAxis(Axis.y));

    // The part of a cell a precise scroll has moved past the whole cells a
    // whole-cell scroller took: the next event carries it on.
    private float wheelRestX = 0, wheelRestY = 0;

    // `d` plus what `rest` carried, as the whole cells to move now; the
    // remainder stays in `rest`, so a trackpad moves a whole-cell scroller
    // once its fingers have covered a cell.
    private static int wholeCells(float d, ref float rest) @safe pure nothrow @nogc
    {
        const sum = rest + d;
        const whole = cast(int) sum; // toward zero
        rest = sum - whole;
        return whole;
    }

    /**
    The document's vertical scroll (`SCV14`): on a target that paints between
    rows a notch or a key glides and lifted fingers fling, and the window
    paints the fraction (`docFrac`); on a cell target it steps whole rows at
    once, as `vm.scrollVertical` always has. The target's capabilities decide,
    through $(LREF adoptTarget).
    */
    private ScrollAxis docAxis = ScrollAxis(Axis.y);
    private long axisTop = -1; // `top` as the axis last left it

    /// What the target can show and how it is pointed at (`SCV14`): the
    /// workspace passes its host's.
    void adoptTarget(in TargetCapabilities target, in InputCapabilities input) @safe pure nothrow @nogc
    {
        docAxis.adopt(target, input);
        latch.adopt(target, input);
        barInput = input;
    }

    private InputCapabilities barInput; // how the block bars are pointed at

    /// The fraction of a row past `top` the document is painted at (`LAY7`).
    float docFrac() const @safe pure nothrow @nogc
        => axisTop == top ? docAxis.frac : 0;

    // The axis takes up where something else (a key, a jump, a search, a
    // resize) left `top`.
    private void syncAxis() @safe pure nothrow @nogc
    {
        // A resize may have parked `top` past the last full viewport (`NAV5`):
        // the axis starts from there rather than snapping it back.
        const most = top > maxTop ? top : maxTop;
        docAxis.resize(most + bodyRows(), bodyRows());
        if (top != axisTop)
            docAxis.motion.jumpTo(top, docAxis.limit);
    }

    private void applyAxis() @safe pure nothrow @nogc
    {
        top = docAxis.offset;
        // The model's own clamp, which ends an overshoot once back inside.
        cast(void) vm.scrollVertical(0, bodyRows());
        axisTop = top;
    }

    /**
    One frame of `dt` seconds of the scrolls that move on their own: the
    document's glide or fling, and a code block's or a table's (`SCV12`).
    Once still, the document comes to rest on a whole row, so a pointer
    always lands on the row it shows. True while another frame is wanted.
    */
    bool tickScroll(float dt) @system
    {
        bool more = latch.step(vm, dt);
        // The block bar under the pointer, or held, eases wide; the one it
        // left eases back (`SCV13`, `SCV14`).
        if (auto sv = vm.activeBar())
        {
            const v = sv.vAnim.percent, h = sv.hAnim.percent;
            sv.easeV(barInput, dt);
            sv.easeH(barInput, dt);
            more |= sv.vAnim.percent != v || sv.hAnim.percent != h;
        }
        if (docAxis.motion.instant || axisTop != top && !docAxis.motion.active)
            return more;
        syncAxis();
        more |= docAxis.tick(dt);
        if (!docAxis.motion.active && docAxis.frac != 0)
        {
            docAxis.motion.scrollTo(round(docAxis.motion.pos), docAxis.limit);
            more = true;
        }
        applyAxis();
        return more;
    }

    // A press while the document glides: it stops on the nearest row first,
    // so the press lands where it is painted.
    private void settleScroll() @safe pure nothrow @nogc
    {
        if (docAxis.motion.instant || axisTop != top || !docAxis.motion.active && docAxis.frac == 0)
            return;
        syncAxis();
        docAxis.jumpTo(round(docAxis.motion.pos));
        applyAxis();
    }

    /// `DSN4`: does this document's grid own the vertical axis? True only
    /// for a windowed DSV view, where the document IS the window.
    private bool gridOwnsVertical() const @safe pure nothrow @nogc
        => vm.showPreview && dsvCopy.info.present
            && dsvCopy.info.windowRows != 0;

    /// Scrolls the grid by `delta` rows; false when this view has no grid,
    /// so the caller falls back to the document scroll.
    private bool scrollGridV(long delta) @system
        => gridOwnsVertical()
            && vm.scrollTableV(0, cast(int) clampToInt(delta));

    /// Saturates a row delta into the table API's `int` without wrapping —
    /// `long.max` (the "jump to the end" sentinel) must stay a big positive.
    private static long clampToInt(long v) @safe pure nothrow @nogc
        => v > int.max ? int.max : (v < int.min ? int.min : v);

    /// Jumps the grid to an absolute row (clamped); same contract.
    private bool scrollGridTo(long row) @system
    {
        if (!gridOwnsVertical())
            return false;
        const cur = vm.tableScrollAt.get(0, TableScroll(0, 0, 0));
        return vm.setTableScroll(0, cur.x, row);
    }

    /// `NAV3`: the safety clamp — `top` must address a real row. Filling the
    /// pane is `scrollVertical`'s job, not something to re-impose after every
    /// rebuild: that is what moved the first line on a resize (issue #299).
    private void clampTop() @safe pure nothrow @nogc
    {
        vm.clampView();
    }

    // Copy the selection's **original source** (`SEL4`): a text range is
    // `source[min .. max]` (SGR-stripped under `--ansi-copy strip`), a
    // table's cells serialize per `--table-copy` (`TBL2`), and the part of
    // one cell is its characters as they are. Clears the selection.
    private void copySelection() @system
    {
        if (vm.hasInspectExtent)
        {
            const s = vm.inspectStart;
            const e = vm.inspectEnd;
            if (s < e && e <= vm.source.length)
                writeClipboard(vm.source[s .. e]);
            vm.clearInspectExtent();
            sel = SelectionDrag.init;
            return;
        }
        // A selection in the type popup copies what the popup shows.
        if (popSel.active)
        {
            const a = cast(size_t) popSel.selMin, b = cast(size_t) popSel.selMax;
            popSel = SelectionDrag.init;
            if (b <= popText.length)
            {
                writeClipboard(popText[a .. b]);
                showToast("Copied to clipboard", success: true);
            }
            return;
        }
        if (!sel.active)
            return;
        const(char)[] txt;
        if (sel.regime == Regime.text)
        {
            // A diff's pane copies what it shows (`SEL9`).
            const shown = vm.selectedText(cast(size_t) sel.selMin, cast(size_t) sel.selMax);
            txt = ansiCopyStrip ? stripSgr(shown) : shown;
        }
        else
        {
            const ti = sel.selTable;
            const dims = vm.tableDims(ti);
            const reg = tableSelection(sel.tblAnchor, sel.tblHead, sel.tblShift,
                sel.tblAlt, dims.rows, dims.cols);
            const(char)[] cellText(size_t r, size_t c)
            {
                foreach (ref const mc; vm.cellList)
                    if (mc.table == ti && mc.row == r && mc.col == c
                        && mc.span.end <= vm.source.length)
                        return vm.source[mc.span.start .. mc.span.end];
                return "";
            }
            txt = serializeGridCopy(dsvCopy, reg, dims.rows, dims.cols,
                &cellText, tableFmt);
        }
        sel = SelectionDrag.init;
        if (!txt.length)
            return;
        writeClipboard(txt);
        showToast("Copied to clipboard", success: true);
    }

    // The source range of table `ti`'s cells `reg` covers, each as the
    // `[start, end)` of its bytes, for the tint.
    private void eachSelectedCell(scope void delegate(size_t lo, size_t hi) @system dg) @system
    {
        const ti = sel.selTable;
        const dims = vm.tableDims(ti);
        const reg = tableSelection(sel.tblAnchor, sel.tblHead, sel.tblShift,
            sel.tblAlt, dims.rows, dims.cols);
        foreach (ref const mc; vm.cellList)
        {
            if (mc.table != ti)
                continue;
            if (reg.subCell)
            {
                if (mc.row == reg.row && mc.col == reg.col)
                    dg(mc.span.start + reg.charLo, mc.span.start + reg.charHi);
            }
            else if (mc.row >= reg.rowLo && mc.row <= reg.rowHi
                && mc.col >= reg.colLo && mc.col <= reg.colHi)
                dg(mc.span.start, mc.span.end);
        }
    }

    // Queue `text` for the system clipboard. The PAYLOAD, not a sequence:
    // OSC 52 is how a terminal carries one, and the host owns that (`HST`)
    // because a window carries the same text a different way entirely.
    private void writeClipboard(scope const(char)[] text) @system
    {
        clip.clear();
        clip.put(text);
        clipReady = true;
    }

    // The nearest match from visual row `from` in the given direction
    // (wrapping); scrolls it to the top when found.
    //
    // The match SET comes from `vm.matches` — `sparkles.source_view.search`,
    // the one matcher both backends use (`UIA13`). This pane used to run its
    // own ASCII case-insensitive scan over `DocRow.sourceText`, which is how
    // the terminal and the window came to disagree about whether `Foo` matches
    // `foo`. Rows are reached through `vm.visualOfMatch`, so wrapping and folds
    // are the view model's problem here exactly as they are in the window.
    private void jumpMatch(long from, bool forward) @system
    {
        const n = lineCount;
        if (n == 0 || vm.matches.length == 0)
            return;
        foreach (step; 0 .. n)
        {
            const i = forward ? (from + step) % n : ((from - step) % n + n) % n;
            foreach (idx, ref const m; vm.matches)
                if (vm.visualOfMatch(m) == i)
                {
                    vm.curMatch = idx;
                    // A windowed document builds the window around the
                    // match, which makes its row exact.
                    vm.materializeAt(m.start);
                    vm.scrollTo(vm.visualOfMatch(m));
                    return;
                }
        }
    }

    // ── Painting into the cell grid ──────────────────────────────────────────

    /// Replaces the viewed document (the workspace's pane reuses the session):
    /// content swaps, scroll/search/selection/folds reset, layout rebuilds.
    /// `DSK5`: a per-document chrome note (the DSV dialect readout);
    /// cleared on every document swap, set by the host after `setDocument`.
    string docNote;
    /// `DSC2`: the DSV grid-copy state and the resolved `--table-copy`
    /// format — same lifecycle as `docNote`.
    DsvCopy dsvCopy;
    /// ditto
    TableCopyFormat tableFmt = TableCopyFormat.tsv;
    /// `--ansi-copy strip`: copying an ANSI fence or a selection drops its
    /// SGR sequences (`SEL7`), toggled by `<leader>uy` as in the window.
    bool ansiCopyStrip;
    /// The data browser's host hooks (`DSB`): the workspace owns the
    /// `DsvBrowser` and the reprojection; the viewer only reports intent
    /// (a header click, an applied filter query, a reset).
    void delegate(uint, bool) @system onDsvSort;
    /// ditto
    void delegate(string) @system onDsvFilterApply;
    /// ditto
    void delegate() @system onDsvReset;

    void setDocument(string title_, const(char)[] source_,
        const(HighlightEvent)[] events_, PreviewModel model_,
        bool startPreview, TwoslashReturn tw_ = TwoslashReturn.init,
        string lang_ = null, DiffDoc diff_ = DiffDoc.init,
        const(DiffSides)[] diffSides_ = null,
        DiffSession diffSession_ = DiffSession.init,
        DiffEmphasis diffEmphasis_ = DiffEmphasis.init,
        CoveragePlan coverage_ = CoveragePlan.init,
        bool hasCoverage_ = false) @system
    {
        docNote = null;
        dsvCopy = DsvCopy.init;
        tableFmt = TableCopyFormat.tsv;
        hoverTrig.anchorGone(); // `DSM8`: a new document
        hoverSel = -1;
        sel = SelectionDrag.init;
        inp.close();
        vm.inlineFoldMarker = true;
        vm.widthCols = width < 9 ? 8 : width - 1;
        vm.viewRows = bodyRows();
        if (vm.current.labels.length == 0 && themes.length)
            vm.applyTheme(themeIdx); // first document: resolve the theme once
        vm.setDocument(title_, null, source_, events_, model_, tw_, lang_,
            diff_, diffSides_, diffSession_, diffEmphasis_, coverage_, hasCoverage_);
        if (!startPreview && vm.showPreview)
        {
            vm.showPreview = false;
            vm.rebuild();
        }
        keepViewChoice();
        refreshHover();
        clampTop();
    }

    // The view the reader picked with `v`, carried to the next document they
    // open (`GNV3`): a declined preview stays declined, plain stays plain.
    // A document with no preview to decline says nothing about previews.
    private bool previewDeclined, plainChosen;

    private void noteViewChoice() @safe pure nothrow @nogc
    {
        if (vm.preview.present || vm.tw.code.length || vm.diff.files.length)
            previewDeclined = !vm.showPreview;
        plainChosen = vm.plainSyntax;
    }

    private void keepViewChoice() @system
    {
        const before = vm.showPreview, plainBefore = vm.plainSyntax;
        if (previewDeclined)
            vm.showPreview = false;
        if (!vm.showPreview)
            vm.plainSyntax = plainChosen;
        if (vm.showPreview != before || vm.plainSyntax != plainBefore)
            vm.rebuild();
    }

    /**
    Attaches a live twoslash payload to the open document (`PRJ12`/`PRJ14`):
    the source is unchanged, the decorations arrive. The pane switches to the
    document view, so every hover span shows its discoverability underline
    even while the types behind them are still lazy.
    */
    void attachTwoslash(TwoslashReturn tw_) @system
    {
        tw = tw_;
        hoverTrig.anchorGone();
        hoverSel = -1;
        showPreview = tw.code.length != 0 || model.present;
        relayout(); // clamps the scroll to the document view's row count
    }

    /// The payload the pane renders — the live oracle fills lazy hover nodes
    /// in it in place, and the next popup reads them (no relayout: the
    /// document body draws the spans, not their text).
    ref TwoslashReturn twoslashPayload() return @safe pure nothrow @nogc => tw;

    /// The node index of the hover popup the user opened (`p` cycles, a click
    /// toggles), or -1 — what the live oracle resolves on demand.
    long selectedHoverNode() const @safe pure nothrow @nogc
        => hoverSel >= 0 && hoverSel < cast(int) hoverNodes.length
            ? cast(long) hoverNodes[hoverSel] : -1;

    /// Paint the whole frame into `g` (immediate mode). The library diffs it
    /// against the last frame, so only changed cells reach the wire.
    void paint(ref Grid g) @system
    {
        auto target = GridTarget(&g);
        paint(target);
    }

    /// ditto, into any cell target (`isCellTarget`).
    void paint(T)(ref T g) @system
        if (isCellTarget!T)
    {
        // Fill the pane with the theme background (the full-screen look).
        g.fillRect(cast(ushort) originX, 0, cast(ushort) width,
            cast(ushort) height, cellStyle(pageFg, true, pageBg, 0));
        if (!bareChrome)
            paintHeader(g);

        paintMarkdown(g);
        paintFormatRuler(g);
        paintHoverPopup(g);
        if (!popupOnScreen)
            popSel = SelectionDrag.init; // nothing shown to copy from
        if (!externalScroll)
            paintScrollbar(g);
        if (!bareChrome)
            paintInputLine(g);
        paintLantern(g);
        paintToast(g);
    }

    /**
    The in-app notification, near the top right while it shows: the
    window's chip on both arms (hue plan `H3`) — a filled row under the
    header, two cells in from the edge, the ✓ only for a success.
    */
    private void paintToast(T)(ref T g) @system
    {
        if (!toast.visible || toastMsg.length == 0)
            return;
        const ushort iconCols = toastSuccess ? 2 : 0;
        const boxW = cast(ushort)(iconCols + toastMsg.length + 4);
        if (width < boxW + 2 || height < 3)
            return;
        const boxX = cast(ushort)(originX + width - boxW - 2);
        const boxY = cast(ushort) 1;

        CellStyle style;
        style.fg = Color.fromRgb(pageFg);
        style.bg = Color.fromRgb(mix(pageBg, pageFg, 0.15));
        g.fillRect(boxX, boxY, boxW, 1, style);
        if (toastSuccess)
            g.putText(cast(ushort)(boxX + 2), boxY, "✓ ", style);
        g.putText(cast(ushort)(boxX + 2 + iconCols), boxY, toastMsg, style);
    }

    /// A host-supplied status notice (workspace startup messages — e.g. a
    /// format-preview refusal). Null/empty leaves the bar unchanged.
    void showNotice(string msg) @safe pure nothrow @nogc
    {
        if (msg !is null && msg.length)
            notice = msg;
    }

    /// Pointer hover over the ruler, kept by the bare-move branch (`RUL6`)
    /// so the workspace's pane shapes can answer without a position.
    private bool rulerHover;

    /// The pane's shape contribution (`RUL3`): ew-resize while the ruler is
    /// hovered or dragged.
    bool rulerHovering() const @safe pure nothrow @nogc
        => formatPreviewActive(vm) && (rulerHover || formatSession(vm).rulerDrag);

    /// Pointer hover over a markdown link, kept by the same bare-move branch
    /// and for the same reason as `rulerHover`.
    private bool linkHover;

    /// The pane's other shape contribution (`MDP25`): the link hand while the
    /// pointer is over a link in the rendered preview.
    bool linkHovering() const @safe pure nothrow @nogc => linkHover;

    /**
    What the pointer is over in this pane (`INP29`), for the workspace to
    compose the one shape: a link, a fold, a copy button or a code tab is a
    control a click activates; a block's bar is a scrollbar; the rest of the
    body — the text and the blank space a drag selects from (`SEL12`) — is
    text; the header and the status line are inert.
    */
    Affordance pointerAffordance() const @safe pure nothrow @nogc => hoverAffordance;

    private Affordance hoverAffordance;

    /// The pointer is at pane cell `at` (a release its capture routed here
    /// from elsewhere): what is under it now.
    void pointerAt(Point at) @system
    {
        hoverAffordance = affordanceAt(at);
    }

    // ditto, at pane cell `at`.
    private Affordance affordanceAt(Point at) @system
    {
        if (at.y < bodyTop || at.y >= bodyTop + shownBodyRows || at.x < 0 || at.x >= width)
            return Affordance.inert;
        const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const p = Point(at.x - padX + hx, cast(int)(top + (at.y - bodyTop)));
        foreach_reverse (ref const t; mdTargets)
        {
            if (!t.rect.contains(p))
                continue;
            size_t owner;
            bool horizontal, isFence;
            if (vm.hits.barOf(t.hitId, owner, horizontal, isFence))
                return horizontal ? Affordance.scrollX : Affordance.scrollY;
            if (vm.hits.fold.contains(t.hitId) || vm.hits.fence.contains(t.hitId)
                || vm.hits.codeTab.contains(t.hitId) || vm.hits.tableCopy.contains(t.hitId))
                return Affordance.activate;
        }
        if (showPreview && vm.linkAt(docPointOf(at), pointerWithin) !is null)
            return Affordance.activate;
        return Affordance.text;
    }

    /// A pane cell → the document point the identity channel is indexed by:
    /// the body starts at row 1 under the header, and the content is shifted
    /// left by the horizontal bar's offset when it overflows (`IXB2`).
    private Point docPointOf(in Point paneCell) const @safe pure nothrow @nogc
        => Point(paneCell.x - padX + (vm.hOverflows() ? cast(int) vm.hsb.offset : 0),
            cast(int)(top + (paneCell.y - 1)));

    /// The format-preview ruler (`RUL1`). A vertical `rule` op is a silent
    /// no-op in the cell canvas, so each cell is a `ruleCell`: `│` into
    /// blank cells, a fg accent where a glyph already sits — the
    /// column stays readable under the mark.
    private void paintFormatRuler(T)(ref T g) @system
    {
        const col = formatPreviewRulerCol(vm);
        if (col < 0)
            return;
        const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const x = originX + padX + col - hx;
        // Scrolled sideways, the pinned gutter keeps its columns: the ruler
        // is the document's, so it shows only right of them.
        const pinned = hx > 0 ? vm.pinnedCols : 0;
        if (x < originX + padX + pinned || x >= originX + padX + contentWidth)
            return;
        // No body rows when the header fills the pane (`bodyRows` is at
        // least one, for the scroll arithmetic).
        const rows = shownBodyRows;
        CellStyle ruler = cellStyle(pageFg, true, pageBg, 0);
        ruler.fg = Color.fromRgb(mix(pageBg, pageFg, 0.5));
        foreach (y; bodyTop .. bodyTop + rows)
        {
            g.ruleCell(x, y, ruler);
        }
    }

    /**
    The key guide (`LTN5`), over everything and along the bottom edge.

    The same widget tree the window paints — `viewLantern` builds it, the
    cell canvas interprets it — so the two backends cannot drift the way the
    scrollbars and the selection tint did. Nothing here measures a label or
    divides a width.
    */
    private void paintLantern(T)(ref T g) @system
    {
        if (!lantern.shown)
            return;
        SharedBuffer!(Binding, 128) listed;
        bindingsAt(listed, keyContext(), lantern.pending[]);
        if (listed.length == 0)
            return;

        Builder b;
        BoxLayout box;
        const root = viewLantern(b, ltnLabels, listed[],
            lantern.pending.length, width, box, lanternPlacement,
            LanternStyle.init, scroll: lantern.scroll);
        auto tree = b.finish(root);
        auto frames = layout(tree, Constraints(maxW: width));
        const panel = frames[tree.root].rect;
        const y = height - panel.height;
        g.ops(pageBg, buildDisplayList(tree, frames,
            vm.palette, pageFg, pageBg),
            originX, y > 0 ? y : 0, Rect(0, 0, width, panel.height));
    }

    // Paint the markdown widget tree's precomputed ops with a scroll offset:
    // ops are in document cell coordinates, the viewport shows doc rows
    // `top .. top+rows` at grid rows `1 ..`, and the base clip keeps the body
    // out of the chrome rows. Selection tints the painted rows in place.
    private void paintMarkdown(T)(ref T g) @system
    {
        // `SCV14`: a code block or a table as this frame shows it — scrolled
        // between cells, its bar sliding by the fraction, widened, lit or
        // held — without a rebuild.
        presentInPlace(vm);
        // `bodyRows` is at least one, for the scroll arithmetic; a pane its
        // header fills paints no body at all.
        const rows = shownBodyRows;
        const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const pinned = hx > 0 ? vm.pinnedCols : 0;
        // Two passes when the content is scrolled sideways past a pinned
        // gutter: the chrome is inside the document tree, so panning the whole
        // op list would carry the line numbers off the left edge with the code.
        // The clips partition the ops — `[0, pinned)` is chrome, everything
        // from `pinned` on is document — so neither pass filters anything. With
        // `hx == 0`, `pinned` is 0 and this is the single pass it was.
        // The chrome pass gets no more than the pane has: a clip past it
        // would paint into whatever lies beside the pane.
        const chromeCols = pinned < contentWidth ? pinned : contentWidth;
        // `LAY7`/`SCV14`: between rows, a window paints the document a
        // fraction up, inside the body's clip, and the row it reveals below.
        static if (__traits(hasMember, T, "pushShift"))
            const frac = rows > 0 ? docFrac : 0;
        else
            enum frac = 0.0f;
        const painted = frac > 0 ? rows + 1 : rows;
        static if (__traits(hasMember, T, "pushShift"))
            if (frac > 0)
            {
                g.pushClip(Rect(originX + padX, bodyTop, contentWidth, rows));
                g.pushShift(0, -frac);
            }
        if (chromeCols > 0 && rows > 0)
            g.ops(pageBg, mdOps, originX + padX, cast(int)(bodyTop - top),
                Rect(0, cast(int) top, chromeCols, painted));
        // An empty clip means "unclipped" to a target, so a pane the pinned
        // chrome fills has no document pass at all, rather than one painted
        // over the chrome and past the pane.
        if (contentWidth > pinned && rows > 0)
            g.ops(pageBg, mdOps, originX + padX - hx, cast(int)(bodyTop - top),
                Rect(pinned + hx, cast(int) top, contentWidth - pinned, painted));

        paintDocTints(g, rows, painted, hx, pinned);
        static if (__traits(hasMember, T, "pushShift"))
            if (frac > 0)
            {
                g.popShift();
                g.popClip();
            }

        // The horizontal bar (IXB2): the last body row, when wide content
        // (a fence line, a table) clips — the same component/machine as
        // the vertical bar, horizontal axis.
        if (!externalScroll && vm.hOverflows() && rows > 0)
        {
            import sparkles.ui.components.chrome : scrollbar;

            auto hb = Builder();
            const bar = scrollbar(hb, vm.hsb, vm.contentCols, vm.widthCols,
                contentWidth);
            auto hbt = hb.finish(bar);
            g.ops(pageBg, buildDisplayList(hbt, layout(hbt),
                vm.palette, pageFg, pageBg), originX + padX, bodyTop + rows - 1);
        }
    }

    // The tints over the document — the inspector's extent, the search
    // matches, the selection — through the identity channel, over the
    // `painted` rows the document took.
    private void paintDocTints(T)(ref T g, int rows, int painted, int hx, int pinned) @system
    {
        // A box of the document's, tinted where it shows right of column `from`.
        void tintDoc(CellSpan r, Color fill, Slot slot, int from)
        {
            r.x += originX + padX - hx;
            r.y += bodyTop - top;
            g.tintSpan(r, Rect(originX + padX + from, bodyTop, contentWidth - from, painted), fill, slot);
        }

        // The inspector's extent tint (TSI2): the selected CST node's rects,
        // through the same identity channel the search matches use — a
        // char-precise band.
        if (vm.inspectRects.length)
        {
            const inspFill = Color.fromRgb(selBg);
            foreach (ref const r; vm.inspectRects)
                tintDoc(r, inspFill, Slot.inherit, pinned);
        }

        // Search matches (`FND2`), through the same identity channel: the
        // window derives these rects and paints them, and until now this pane
        // resolved nothing and painted nothing — its search was jump-only, and
        // `tui.md`'s parity map claimed a tint that did not exist.
        //
        // Painted in every view, not just the raw one. The rects come from
        // `selectionRects` over the widget tree, and the preview's blocks carry
        // the same source anchors — which is why the inspector tint above is
        // already painted in every view.
        foreach (mi, ref const rects; vm.matchRects)
        {
            const fill = Color.fromRgb(mi == vm.curMatch ? curMatchBg : matchBg);
            // Not under the pinned gutter: what scrolled beneath it is
            // hidden, and so is its tint.
            foreach (ref const r; rects)
                tintDoc(r, fill, Slot.inherit, pinned);
        }

        // The selection (`SEL4`, `TBL2`): the rects of the source it covers,
        // char-precise, through the identity channel once more. A table's
        // cells tint by their own bytes, the part of one cell by its
        // characters.
        if (!sel.active)
            return;
        const selFill = Color.fromRgb(selBg);
        void tintSource(size_t lo, size_t hi)
        {
            if (hi <= lo)
                return;
            foreach (ref const r; vm.spansOf(lo, hi))
                tintDoc(r, selFill, Slot.selection, 0);
        }
        if (sel.regime == Regime.text)
            tintSource(cast(size_t) sel.selMin, cast(size_t) sel.selMax);
        else
            eachSelectedCell(&tintSource);
    }

    // The selected hover token's popup (twoslash documents), composited over
    // the pane below the token — the shared viewHoverPopup chrome. The token
    // rect comes from the identity channel.
    /// Open every collapsed run of the focused popup, or close them all if
    /// they are already open. Answers whether there was a popup to act on.
    private bool toggleHoverRegions() @safe
    {
        if (hoverSel < 0 || hoverSel >= cast(int) hoverNodes.length)
            return false;
        const ni = hoverNodes[hoverSel];
        const abbrevs = tw.nodes[ni].signature.abbrevs.length;
        if (abbrevs == 0)
            return false;
        bool anyClosed;
        foreach (r; 0 .. abbrevs)
            if (!hoverExpanded.get(r, false))
                anyClosed = true;
        foreach (r; 0 .. abbrevs)
            hoverExpanded[r] = anyClosed;
        return true;
    }

    private void paintHoverPopup(T)(ref T g) @system
    {
        popupOnScreen = false;
        if (hoverSel < 0 || hoverSel >= cast(int) hoverNodes.length)
            return;
        import sparkles.twoslash.overlay : withoutQuickinfoPrefix;
        import sparkles.source_view.markdown : highlightedFenceRenderer,
            MdViewTheme;
        import sparkles.twoslash.render_widgets : effectivePopupWidth,
            HoverViewOptions, signatureSpans;
        import sparkles.ui.geometry : Rect;
        import sparkles.ui.overlay.place : Adjust, place, PlaceRequest;
        import sparkles.ui.widget : TextSpan;

        const n = tw.nodes[hoverNodes[hoverSel]];
        Rect[] rs;
        foreach (ref const span; vm.spansOf(n.start, n.start + n.length))
            rs ~= span.cells;
        if (!rs.length)
            return;
        // An anchor scrolled out of the document's rows draws no popup, as
        // the arena drops one (`LYR`): it is not on screen, so it takes
        // nothing, until scrolled back.
        // So across: scrolled sideways, the anchor moves with the document,
        // and one under the pinned gutter or past the pane's right is gone.
        const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const ax = cast(int) rs[0].x - hx;
        const pinned = hx > 0 ? vm.pinnedCols : 0;
        // What of the token shows lies between the gutter and the right
        // edge; with none of it there (a gutter that fills the pane), none.
        const shownFrom = ax > pinned ? ax : pinned;
        const shownTo = ax + cast(int) rs[0].width < contentWidth
            ? ax + cast(int) rs[0].width : contentWidth;
        if (rs[0].y < top || rs[0].y >= top + shownBodyRows || shownFrom >= shownTo)
        {
            hoverPopupRect = Rect.init;
            return;
        }
        // The shown token's emphasis (`TRG13`'s fade): a stroke under it in
        // the hover underline's colour at full strength, fading in on the
        // frame clock, so the token the popup answers stands out from its
        // dotted neighbours. Only a window draws a line that fine.
        static if (__traits(hasMember, T, "strokeUnder"))
        {
            import sparkles.ui.style : resolveSlot;

            const stroke = resolveSlot(vm.palette,
                Slot.hoverUnderline, pageFg, pageBg).fg;
            const shx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
            foreach (ref const r; rs)
            {
                const gy = bodyTop + r.y - top;
                if (gy < bodyTop || gy >= bodyTop + bodyRows())
                    continue;
                g.strokeUnder(originX + padX + r.x - shx, cast(int) gy, r.width,
                    stroke, hotStrokeAlpha);
            }
        }
        // With a grammar cache the signature renders as resolved-color spans
        // inside the widget model (the same mapping the GUI uses).
        TextSpan[] sig = cache !is null
            ? signatureSpans(*cache, tw.effectiveLanguage,
                (() @trusted => &vm.current)(), pageFg,
                withoutQuickinfoPrefix(n.text)) : null;
        // The room actually left at the anchor, capped by the theme's ceiling.
        // Without this the popup grows to whatever the signature measures and
        // walks off the pane.
        const pal = vm.palette;
        const avail = width - (shownFrom + padX) - 1;
        // Through the *registry* overload: the ddoc is markdown, and without
        // it the popup shows `### Examples` and fence markers as literal text
        // while the document one pane over renders them properly. The theme
        // and fence highlighter are the same ones the preview uses, so a
        // documented unittest arrives with its `unittest` fence label.
        auto opts = HoverViewOptions(
            maxWidth: effectivePopupWidth(pal, avail), sigSpans: sig,
            expanded: hoverExpanded, nodeKey: hoverNodes[hoverSel] + 1,
            mdTheme: MdViewTheme.derive(vm.current, pageFg, pageBg),
            fenceRenderer: highlightedFenceRenderer(cache,
                (() @trusted => &vm.current)(), pageFg),
            windowed: __traits(hasMember, T, "measure"));
        auto tree = cache !is null
            ? viewHoverPopup(tw, hoverNodes[hoverSel], cache.registry, opts)
            : viewHoverPopup(tw, hoverNodes[hoverSel], opts);
        // A lazy hover span (live types: underlined, type not yet resolved)
        // views as an empty tree — nothing to paint until the answer lands.
        if (!tree.nodes.length)
            return;
        // In the faces the target draws: a window's docs face is
        // proportional, and wraps where it runs out, not where as many cells
        // would (`GLY10`). A terminal's target measures in cells.
        static if (__traits(hasMember, T, "measure"))
            auto tm = g.measure;
        else
        {
            import sparkles.ui.layout : CellMeasure;

            CellMeasure tm;
        }
        // Its own text domain, so a drag selects in it character by
        // character and a copy takes what it shows.
        popText = ownTextDomain(tree);
        auto frames = layout(tree, Constraints.init, tm);

        // Keep it inside the pane on both axes: slide left rather than shrink
        // when it would overhang the right edge (a narrower popup would only
        // move the problem into the text), and clip so it can never spill
        // across the divider into the explorer — `ops` clips in
        // canvas-local cells, so the rect is expressed relative to the origin.
        // The popup sits one row below the anchor's row (`PLC4`: the slide
        // stops at the pane's edge).
        // Anchored to the part of the token that shows.
        auto placed() => place(PlaceRequest(anchor: Rect(shownFrom + padX, cast(int)(rs[0].y - top),
            shownTo - shownFrom, 1),
            content: frames[tree.root].rect.size, gap: 1, adjust: Adjust.slide), Rect(0, 0, width, height));
        auto at = placed();
        // Taller than the rows there, it is cut at the pane's edge: the
        // paragraph the edge crosses ends in an ellipsis over it.
        if (clampParagraphs(tree, frames, height - at.rect.y))
        {
            frames = layout(tree, Constraints.init, tm);
            at = placed();
        }
        auto ops = buildDisplayList(tree, frames, pal, pageFg, pageBg, tm);
        const ox = at.rect.x, oy = at.rect.y;
        // Pane-local, as the pointer events the dock delivers are.
        hoverPopupRect = Rect(ox, oy, at.rect.width, at.rect.height);
        hoverTrig.painted(); // `DSM9`: a press can now be told inside from out
        popupOnScreen = true;
        g.ops(pageBg, ops, originX + ox, oy,
            Rect(-ox, -oy, width, height));

        const node = cast(long) hoverNodes[hoverSel];
        if (node != popNode)
            popSel = SelectionDrag.init; // another popup's text
        popNode = node;
        popTree = tree;
        popFrames = frames;
        static if (is(typeof(tm.paragraphs) : Paragraphs))
            popHost = tm.paragraphs;
        popAt = Point(ox, oy);
        // The popup's selection, tinted as the document's is (`SEL4`).
        if (popSel.active)
        {
            const fill = Color.fromRgb(selBg);
            foreach (r; selectionSpans(tree, frames, popHost,
                    cast(size_t) popSel.selMin, cast(size_t) popSel.selMax))
            {
                r.x += originX + ox;
                r.y += oy;
                g.tintSpan(r, Rect(originX, 0, width, height), fill, Slot.selection);
            }
        }
    }

    // Paint a one-row chrome bar (the shared WGT17 headerBar view) at grid row
    // `y` through the full widget pipeline: view → layout → display list →
    // the ui-tui GridCanvas. The slots resolve against the theme's palette.
    private void paintBar(T)(ref T g, int y, uint[] leading, uint[] center,
        uint[] trailing, ref Builder b, bool focusedBar = false) @system
    {
        const bar = headerBar(b, leading, center, trailing, focusedBar);
        Widget colW = Widget(kind: WidgetKind.column, children: [bar],
            width: SizeSpec.fixed(width));
        const col = b.add(colW);
        auto tree = b.finish(col);
        auto ops = buildDisplayList(tree, layout(tree),
            vm.palette, pageFg, pageBg);
        g.ops(pageBg, ops, originX, y);
    }

    /// Where the document stands in the set its host walks with `[`/`]`
    /// (`GNV2`), as `i/n files`; empty, the header shows only the line.
    string setPosition;
    /// The open entry's one-line summary in that set (`GNV2`, `GAL8`): a
    /// twoslash payload's node tally, else the language and line count. The
    /// header shows it beside the name; empty, only the name.
    string setSummary;

    private void paintHeader(T)(ref T g) @system
    {
        import std.conv : text;

        import std.range : walkLength;

        // The window's centre segment (`UIA13`): the theme, then the format
        // preview's chip (`FMV7`), a DSV grid's `DSK5` readout, or the mode.
        const fchip = formatPreviewChip(vm);
        const preview = showPreview && model.present;
        const midText = text(names[themeIdx], " · ",
            fchip.length ? fchip
            : preview && docNote.length ? docNote
            : preview ? "preview"
            : vm.plainSyntax ? "plain" : "raw");
        const posText = setPosition.length
            ? text(setPosition, " · ", top + 1, "/", lineCount)
            : text(top + 1, "/", lineCount);
        // The summary is the first thing a narrow pane gives up: shown only
        // where the whole bar still fits — its padding, the five gaps
        // between six children, and every segment unclipped.
        const fits = setSummary.length && 2 + 5 + title.walkLength
            + setSummary.walkLength + midText.walkLength + posText.walkLength
            <= width;

        auto b = Builder();
        uint[] leading = [b.add(Widget(kind: WidgetKind.text, text: title,
            slot: focused ? Slot.chromeAccent : Slot.gutter,
            textStyle: TextStyle(bold: focused)))];
        if (fits)
            leading ~= b.add(Widget(kind: WidgetKind.text, text: setSummary,
                slot: Slot.gutter));
        const mid = b.add(Widget(kind: WidgetKind.text, text: midText,
            slot: Slot.gutter));
        const pos = b.add(Widget(kind: WidgetKind.text, text: posText,
            slot: Slot.gutter));
        paintBar(g, 0, leading, [mid], [pos], b, focused);
    }

    /// Whether the host draws the input line ($(LREF paintInputLineAt))
    /// across its own bottom row, as the window does across its width.
    bool hostPaintsInputLine;

    /// The input line, over the pane's last row while a prompt is open —
    /// `/query` and its match count, `:line`, the DSV filter's `⌕` — as
    /// the window draws it: the gutter colour behind the page's. With no
    /// prompt the row is the document's.
    private void paintInputLine(T)(ref T g) @system
    {
        if (!hostPaintsInputLine && height >= 2)
            paintInputLineAt(g, originX, height - 1, width);
    }

    /// ditto, `cols` wide at cell (`x`, `y`) of `g`.
    void paintInputLineAt(T)(ref T g, int x, int y, int cols) @system
    {
        import std.conv : text, to;
        import std.range : take;

        if (!(searching || filtering || gotoing) || cols <= 0)
            return;
        const line = filtering ? text("⌕ ", inp.shown)
            : gotoing ? text(":", inp.shown)
            : text("/", inp.shown, "   ", vm.matches.length, " matches");
        const bar = cellStyle(pageBg, true, vm.gutterFg, 0);
        g.fillRect(cast(ushort) x, cast(ushort) y, cast(ushort) cols, 1, bar);
        g.putText(cast(ushort) x, cast(ushort) y, line.take(cols).to!string, bar);
    }

    // A cell scrollbar in the last column across the body rows, sized/positioned
    // to the visible fraction. Only shown when the document overflows the viewport.
    private void paintScrollbar(T)(ref T g) @system
    {
        const rows = bodyRows();
        if (lineCount <= rows || g.cols < 2 || originX + width > g.cols)
            return;
        // The one component (WGT10) over the one machine (STM9), tinted by
        // the palette's track/thumb entries (B-1) — the GUI renders the
        // same state through its animated px painter.
        import sparkles.ui.components.chrome : scrollbar;

        auto vb = Builder();
        const vbar = scrollbar(vb, sb.scrolledTo(top),
            cast(size_t) lineCount, rows, rows);
        auto vbt = vb.finish(vbar);
        g.ops(pageBg, buildDisplayList(vbt, layout(vbt), vm.palette,
            pageFg, pageBg), originX + width - 1, 1);
    }

    // ── Input ────────────────────────────────────────────────────────────────

    // Copy a fence's raw body to the clipboard (OSC 52), resolved from its
    // source-anchored hit id, and rebuild so its header shows the ✔ glyph.
    private void copyFenceAt(size_t bodyStart) @system
    {
        foreach (ref const f; vm.fences)
            if (f.body.start == bodyStart)
            {
                // The body as CODE — a quoted fence's `> ` prefixes dropped.
                writeClipboard(ansiCopyStrip && f.isAnsi ? stripSgr(f.text) : f.text);
                vm.markCopied(bodyStart);
                return;
            }
    }

    // Copy a whole table (TBL6) as TSV, resolved from the top-border
    // cutout's source-anchored hit id; the cutout then shows the ✔ glyph.
    private void copyTableAt(size_t spanStart) @system
    {
        const ti = vm.tableIndexOfSpan(spanStart);
        if (ti < 0)
            return;
        const dims = vm.tableDims(ti);
        TableRegion reg = {
            rowLo: 0, colLo: 0,
            rowHi: dims.rows ? dims.rows - 1 : 0,
            colHi: dims.cols ? dims.cols - 1 : 0,
        };
        const(char)[] cellText(size_t r, size_t c)
        {
            foreach (ref const mc; vm.cellList)
                if (mc.table == ti && mc.row == r && mc.col == c
                    && mc.span.end <= vm.source.length)
                    return vm.source[mc.span.start .. mc.span.end];
            return "";
        }

        const txt = serializeGridCopy(dsvCopy, reg, dims.rows, dims.cols,
            &cellText, tableFmt);
        if (txt.length)
            writeClipboard(txt);
        vm.markTableCopied(spanStart);
    }

    // The pointer moved to document point `p` (`inBody` false off the body):
    // the block bar under it takes the hover, and the one it left drops it —
    // unless a grab holds it, which keeps it lit until release (`SCV14`).
    private void blockBarHover(Point p, bool inBody) @system
    {
        if (vm.barGrabbing)
            return;
        size_t owner;
        bool isH, isFence, over;
        if (inBody)
            foreach_reverse (ref const t; mdTargets)
                if (t.rect.contains(p) && vm.hits.barOf(t.hitId, owner, isH, isFence))
                {
                    over = true;
                    break;
                }
        if (auto sv = vm.activeBar())
        {
            sv.v = sv.v.hoveredNow(false);
            sv.h = sv.h.hoveredNow(false);
        }
        if (over)
        {
            auto sv = &vm.activateBar(isFence ? ViewerModel.fenceBarKey(owner)
                : ViewerModel.tableBarKey(owner));
            if (isH)
                sv.h = sv.h.hoveredNow(true);
            else
                sv.v = sv.v.hoveredNow(true);
        }
        vm.syncFenceHot(); // the thumb's colour follows
    }

    // Press on a fence or table scrollbar (`COD6`/`TBL7`): the same
    // ScrollbarState math the pane bars use, on the owner's per-bar machine
    // (`SCV5`). The semantic h-bar target is already the corner-free track.
    private void barPress(in HoverTarget t, Point p) @system
    {
        size_t owner;
        bool isH, isFence;
        if (!vm.hits.barOf(t.hitId, owner, isH, isFence))
            return;
        if (!isFence)
        {
            auto sv = &vm.activateBar(ViewerModel.tableBarKey(owner));
            const ex = vm.tableExtent(owner);
            const cur = vm.tableScrollAt.get(owner, TableScroll(owner, 0, 0));
            if (isH)
            {
                sv.h = sv.h.pressed(p.x - t.rect.x,
                    ex.content, ex.viewport, t.rect.width);
                vm.setTableScroll(owner, sv.h.offset, cur.y);
            }
            else
            {
                sv.v = sv.v.pressed(p.y - t.rect.y,
                    ex.lines, ex.shownLines, t.rect.height);
                vm.setTableScroll(owner, cur.x, sv.v.offset);
            }
        }
        else
        {
            auto sv = &vm.activateBar(ViewerModel.fenceBarKey(owner));
            const ex = vm.fenceExtent(owner);
            const cur = vm.fenceScrollAt.get(owner, FenceScroll(owner, 0, 0));
            if (isH)
            {
                sv.h = sv.h.pressed(p.x - t.rect.x,
                    ex.widest, ex.innerW, t.rect.width);
                vm.setFenceScroll(owner, sv.h.offset, cur.y);
            }
            else
            {
                sv.v = sv.v.pressed(p.y - t.rect.y,
                    ex.lines, ex.shownRows, t.rect.height);
                vm.setFenceScroll(owner, cur.x, sv.v.offset);
            }
        }
        vm.syncFenceHot(); // grab feedback even when the offset didn't move
    }

    /// ditto — the drag tracks wherever the pointer strays until release,
    /// decoding the grabbed owner's space from the active bar key.
    private void barDrag(Point p) @system
    {
        auto sv = vm.activeBar();
        if (sv is null)
            return;
        const isH = sv.h.dragging;
        const tOwner = vm.activeTableOwner;
        if (tOwner != size_t.max)
        {
            const wantId = (isH ? vm.hits.tableHBar : vm.hits.tableVBar)[tOwner];
            foreach (ref const t; mdTargets)
            {
                if (wantId == 0 || t.hitId != wantId)
                    continue;
                const ex = vm.tableExtent(tOwner);
                const cur = vm.tableScrollAt.get(tOwner,
                    TableScroll(tOwner, 0, 0));
                if (isH)
                {
                    sv.h = sv.h.dragged(p.x - t.rect.x,
                        ex.content, ex.viewport, t.rect.width);
                    vm.setTableScroll(tOwner, sv.h.offset, cur.y);
                }
                else
                {
                    sv.v = sv.v.dragged(p.y - t.rect.y,
                        ex.lines, ex.shownLines, t.rect.height);
                    vm.setTableScroll(tOwner, cur.x, sv.v.offset);
                }
                return;
            }
            return;
        }
        const owner = vm.activeFenceOwner;
        if (owner == size_t.max)
            return;
        const wantId = (isH ? vm.hits.fenceHBar : vm.hits.fenceVBar)[owner];
        foreach (ref const t; mdTargets)
        {
            if (wantId == 0 || t.hitId != wantId)
                continue;
            const ex = vm.fenceExtent(owner);
            const cur = vm.fenceScrollAt.get(owner, FenceScroll(owner, 0, 0));
            if (isH)
            {
                sv.h = sv.h.dragged(p.x - t.rect.x,
                    ex.widest, ex.innerW, t.rect.width);
                vm.setFenceScroll(owner, sv.h.offset, cur.y);
            }
            else
            {
                sv.v = sv.v.dragged(p.y - t.rect.y,
                    ex.lines, ex.shownRows, t.rect.height);
                vm.setFenceScroll(owner, cur.x, sv.v.offset);
            }
            return;
        }
    }

    // Applies `op` at the selection (else the top row), over the row's
    // source identity — the model owns the innermost-region policy (FLD5).
    /// `DVG1`/`DVG3`: whether the diff session is the thing the fold and
    /// bracket keys should act on — only while the diff view is showing, since
    /// Tab drops to the raw patch text where a file is not a navigable unit.
    bool diffNav() const @safe pure nothrow @nogc
        => vm.showPreview && !vm.diffSession.empty;

    private void foldAt(FoldOp op) @system
    {
        if (diffNav())
        {
            // A diff has no CST fold ranges; its fold unit is the file.
            vm.diffToggleFile();
            notice = persistFolds(vm, review);
            clampTop();
            return;
        }
        // At the selection's start, else the top row's.
        if (sel.active && sel.regime == Regime.text)
            vm.foldAt(sel.selMin, op);
        else
        {
            if (top < 0 || top >= cast(long) mdRows.length
                || mdRows[cast(size_t) top].srcStart == size_t.max)
                return;
            vm.foldAt(cast(long) mdRows[cast(size_t) top].srcStart, op);
        }
        clampTop();
    }

    // `zR` / `zM`: open every fold, or fold every foldable region.
    private void setAllFolds(bool folded) @system
    {
        if (diffNav())
        {
            vm.diffSetAllFiles(folded);
            notice = persistFolds(vm, review);
        }
        else
            vm.setAllFolds(folded);
        clampTop();
    }

    /// `DVG1`: `[`/`]` walk the session's changed files.
    void moveDiffFile(int delta) @system
    {
        if (!diffNav())
            return;
        vm.diffMoveFile(delta);
        clampTop();
    }

    /// `DVT1`: makes room for `n` files' type overlays (idempotent).
    void ensureDiffTypes(size_t n) @safe
    {
        if (vm.diffTypes.length < n)
            vm.diffTypes.length = n;
    }

    /// `DVT1`: attaches one side's payload to file `fileIndex`, then rebuilds
    /// so the decorations appear. The attach itself enforces the anchoring
    /// contract, so a payload that does not describe that side is a no-op.
    void attachDiffTypes(size_t fileIndex, bool oldSide, TwoslashReturn tw) @system
    {
        if (fileIndex >= vm.diffTypes.length || fileIndex >= vm.diffSides.length)
            return;
        const sideText = oldSide
            ? vm.diffSides[fileIndex].oldText : vm.diffSides[fileIndex].newText;
        auto overlay = TypeOverlay.attach(tw, sideText);
        if (oldSide)
            vm.diffTypes[fileIndex].old_ = overlay;
        else
            vm.diffTypes[fileIndex].new_ = overlay;
        vm.rebuild();
    }

    /// `TVU6`: jump to a session file the explorer picked.
    void selectDiffFile(size_t i) @system
    {
        if (!diffNav())
            return;
        vm.diffSelectFile(i);
        clampTop();
    }

    /// The session the explorer's changed-files tree lists (`TVU6`); empty
    /// when the open document is not a diff.
    const(SessionEntry)[] diffEntries() const @safe pure nothrow @nogc
        => diffNav() ? vm.diffSession.entries : null;

    /**
    `DST2`/`DST4`: stage, unstage or discard the hunk under the cursor.

    The host supplies `onStaged`, because applying a patch changes the diff
    the reviewer is looking at and only the host can re-run the loader that
    produced it. Without the hook the keys are inert rather than misleading.

    A discard destroys work, so it asks first — `DST4`'s explicit
    confirmation, and the reason it is never the same keystroke as a stage.
    */
    void applyStaging(StageAction action) @system
    {
        import staging : applyPatch;

        if (!diffNav())
            return;
        scope (exit) discardArmed = action == StageAction.discard && discardArmed;
        if (!vm.diffSession.stageable)
        {
            notice = "this diff has no index to stage into";
            return;
        }
        const patch = vm.diffCursorPatch();
        if (patch.length == 0)
        {
            notice = "nothing to stage here";
            return;
        }
        if (action == StageAction.discard && !discardArmed)
        {
            discardArmed = true;
            notice = "discard this hunk? press y to confirm";
            return;
        }

        discardArmed = false;
        auto res = applyPatch(patch, action, repoRoot);
        if (res.hasError)
        {
            notice = res.error.detail;
            return;
        }
        notice = action == StageAction.stage ? "staged this hunk"
            : action == StageAction.unstage ? "unstaged this hunk"
            : "discarded this hunk";
        if (onStaged !is null)
            onStaged(); // the diff changed underneath us
    }


    // ── `DCM1`/`DCM2`/`DCM5`: local review comments ──────────────────────

    /// The review state of the repository this diff is in; `null` when it
    /// is in none, and comments are then kept for this run only.
    ReviewSession review;
    /// `DCM6`: a submission waits for its confirming key.
    private bool submitArmed;
    /// `CFV4`: the resolved file was saved, so staging it means something.
    private bool conflictSaved;

    /// A paste's chunks so far, for the diff editor (`EDI4`).
    private char[] editPaste;

    /**
    `DST5`: once an edit that was saved closes, the diff on screen is stale,
    as after a stage, so the host produces it again.
    */
    private void reloadAfterEdit() @system
    {
        if (vm.diffEditOpen || !vm.diffEditSaved)
            return;
        vm.diffEditSaved = false;
        if (onStaged !is null)
            onStaged();
    }

    /// `DVG2`: expand or re-fold the one unchanged region in view.
    void toggleDiffGap() @system
    {
        if (!diffNav())
            return;
        vm.diffToggleGapNearCursor();
        clampTop();
    }

    /// `DVG2`: expand or re-fold the unchanged regions between hunks.
    void toggleDiffContext() @system
    {
        if (!diffNav())
            return;
        vm.diffToggleContext();
        clampTop();
    }

    /// `DVL3`: switch between the unified and split layouts.
    void toggleDiffLayout() @system
    {
        if (!diffNav())
            return;
        vm.diffToggleLayout();
        clampTop();
    }

    /// `DVN2`: show or fold the formatting-only hunks.
    void toggleFormattingHunks() @system
    {
        if (!diffNav())
            return;
        vm.diffToggleFormatting();
        clampTop();
    }

    /// `DVG1`: `{`/`}` step hunk to hunk across the whole session.
    void moveDiffHunk(int delta) @system
    {
        if (!diffNav())
            return;
        vm.diffMoveHunk(delta);
        clampTop();
    }

    // `z1`-`z9`: fold to nesting level (vim's foldlevel).
    private void foldToLevel(int level) @system
    {
        vm.foldToLevel(level);
        clampTop();
    }

    /**
    The pane's capture seeds (`CLI6`, hue plan `H3`): the states that exist
    only between keystrokes, set before the first frame so a screenshot
    holds them — the raw view pinned, a search (its prompt left open or
    not), the key guide's pending keys, a toast.
    */
    void seedCapture(in GuiCapture c) @system
    {
        if (c.preview == "0" && showPreview)
        {
            showPreview = false; // as the window pins it
            vm.rebuild();
            relayout();
        }
        if (c.search.length)
        {
            inp.open(Mode.search);
            searchStep(inp.type(c.search));
            if (!c.searchOpen)
                inp.mode = Mode.normal; // the query and its matches stay
        }
        else if (c.searchOpen)
            inp.open(Mode.search);
        if (c.lanternSet)
        {
            foreach (ch; c.lantern)
                lantern.pending ~= Chord(key: Key.char_, ch: ch);
            lantern.shown = true;
        }
        if (c.toast.length)
            showToast(c.toast, success: true);
        // `HUE_GUI_HOVER`: the Nth hover span's popup, open.
        // Opened by the application, not a trigger: no hover exit closes it.
        if (c.forceHover >= 0 && c.forceHover < cast(int) hoverNodes.length)
        {
            hoverTrig.open(hoverNodes[c.forceHover] + 1, OpenCause.none);
            syncHover();
            hotSinceMs = -1; // a capture photographs it whole
        }
    }

    /// Apply an event; returns false to quit.
    bool handle(in Event e) @system
    {
        if (vm.copiedFenceSrc != size_t.max)
            vm.clearCopied(); // the copy flash lasts until the next event
        if (searching)
            return handleSearch(e);
        if (filtering)
            return handleFilterPrompt(e);
        if (gotoing)
            return handleGotoPrompt(e);
        // `DST5`/`DCM2`: while the file's editor or the comment composer has
        // the keyboard it sees keys and pastes first; what it declines (a
        // save, a post) goes on to the table.
        if (vm.diffEditing || vm.composing || vm.conflictOpen && vm.conflict.editing)
        {
            setUpEditor();
            bool taken;
            e.match!(
                (in KeyEvent k) {
                    taken = vm.conflictOpen && vm.conflict.editing ? vm.conflictKey(k)
                        : vm.composing ? vm.commentKey(k) : vm.diffEditKey(k);
                },
                (in PasteEvent p) {
                    editPaste ~= p.text[];
                    if (p.last)
                    {
                        if (vm.composing)
                            cast(void) vm.commentPaste(editPaste, p.request);
                        else
                            cast(void) vm.diffEditPaste(editPaste, p.request);
                        editPaste = null;
                    }
                    taken = true;
                },
                (in _) {},
            );
            if (taken)
            {
                reloadAfterEdit();
                return true;
            }
        }
        return e.match!(
            (in PointerEvent p) => handlePointer(p),
            (in WheelEvent w) => handleWheel(w),
            (in KeyEvent k) => handleKey(k),
            (in EndOfInput _) => false,
            _ => true,
        );
    }

    /**
    The viewer's keys — resolved by the ONE table (`KEY1`), not a switch.

    What was here before was hue's third copy of the keyboard policy, and it
    had drifted from the other two: `g`/`G` meant top/bottom while the GUI's
    `g` started go-to-line, `y` copied where the GUI toggled a mode, and `q`
    quit only here. Those are resolved in the table now (vim-correct: `gg`,
    `Shift-G`, `gl`, `y` copies, `q` quits everywhere), so this is a dispatch
    and nothing else.

    Keys arrive through `lantern.step`, so the terminal gets the prefix
    machine and the guide for free — `z`, `g` and `<leader>` behave here
    exactly as they do in the window, because they are the same table walked
    by the same code.
    */
    private bool handleKey(in KeyEvent e) @system
    {
        // `DST4`: an armed discard is answered before anything else looks at
        // the key. `y` goes through; ANY other key disarms, so a reviewer who
        // reaches for something else has already said no.
        if (discardArmed)
        {
            const confirmed = e.key == Key.char_ && e.ch == 'y';
            discardArmed = false;
            notice = null;
            if (confirmed)
            {
                discardArmed = true; // the second pass performs it
                applyStaging(StageAction.discard);
                return true;
            }
        }
        // `DCM6`: an armed submission, answered like a discard. Sending a
        // review is outward-facing and cannot be taken back, so it takes a
        // second, deliberate key.
        if (submitArmed)
        {
            const confirmed = e.key == Key.char_ && e.ch == 'y';
            submitArmed = false;
            notice = null;
            if (confirmed)
            {
                import forge_client : submitPullRequestReview;

                notice = review.submit((string target, in ReviewDraft draft)
                    => submitPullRequestReview(target, draft));
                refreshLocalThreads(vm, review);
                return true;
            }
        }
        // A notice answers the previous keystroke, not this one.
        notice = null;

        // `CFV3`: Escape leaves the conflict view before it means anything else.
        if (vm.conflictOpen && e.key == Key.escape)
        {
            vm.conflictClose();
            return true;
        }

        // Escape closes an open popup before it means anything else; the
        // guide only sees it when there is nothing to close.
        if (takesDismiss(e))
        {
            if (e.action != KeyAction.repeat)
            {
                hoverTrig.closeRequested(); // `DSM3`
                syncHover();
            }
            dismissHeld = true; // its repeats are spent too
            return true;
        }
        dismissHeld = false;

        const st = ltnStep(lantern, e, keyContext());
        if (st.kind != LtnStepKind.execute)
            return true;

        return runCommand(st.cmd);
    }

    /**
    Runs one bound command, as a key bound to it would (`false`: quit).
    The keys reach it through the key guide; the touch action bar
    (hue plan `H3`) calls it with the command a segment stands for.
    */
    bool runCommand(in KeyCommand!Command c) @system
    {
        const rows = bodyRows();
        final switch (c.cmd)
        {
            case Command.none:
            case Command.dismiss:
            case Command.inputBackspace:
            case Command.inputAccept:
            case Command.inputCancel:
            case Command.toggleFullscreen:
            case Command.lanternAll:
                break;

            // The explorer pane owns these; a focused tree never routes here.
            case Command.treeDown:  case Command.treeUp:
            case Command.treeHome:  case Command.treeEnd:
            case Command.treePageDown: case Command.treePageUp:
            case Command.treeActivate: case Command.treeRefresh:
            case Command.treeReroot: case Command.treeToggleIgnored:
            case Command.treeParent: case Command.treeNextChange:
            case Command.treePrevChange: case Command.treeCloseAll:
            case Command.treeToggleHidden: case Command.treeCollapseOrUp:
            case Command.treeFilter:
                break;

            case Command.toggleExplorer:
                // The pane split is the workspace's; report the intent — the
                // `pickerRequested` shape. Standalone (no workspace), nothing
                // drains it, and there is no explorer to toggle anyway.
                explorerToggleRequested = true;
                break;
            case Command.focusNext:
            case Command.focusPrev:
                focusCycleRequested = true;
                break;

            case Command.toggleInspector:
                inspectorToggleRequested = true;
                break;

            case Command.pickerFiles:
                // The workspace owns the corpus and the loader; the pane only
                // reports the intent — the `inspectorToggleRequested` shape.
                pickerRequested = true;
                break;
            case Command.pickerGrep:
                grepRequested = true;
                break;
            case Command.pickDubConfiguration:
                dubConfigRequested = true;
                break;
            case Command.pickerCycleMode:
                // Only reachable while the grep picker is up, which is a
                // workspace surface — this pane never sees it.
                break;
            case Command.pickerScrollLeft:
            case Command.pickerScrollRight:
                // ditto — the picker's own modal scope answers these.
                break;

            case Command.quit: return false;

            // `DSN4`: the DSV grid is a WINDOW onto a longer view, so the
            // document under it is only a screenful and has nothing to
            // scroll — the vertical keys drive the grid's own viewport, the
            // same one the wheel and the bar already move.
            case Command.viewDown:
                if (!scrollGridV(1)) vm.scrollVertical(1, rows);
                break;
            case Command.viewUp:
                if (!scrollGridV(-1)) vm.scrollVertical(-1, rows);
                break;
            case Command.viewPageDown:
                if (!scrollGridV(rows)) vm.scrollVertical(rows, rows);
                break;
            case Command.viewPageUp:
                if (!scrollGridV(-rows)) vm.scrollVertical(-rows, rows);
                break;
            case Command.viewHome:
            case Command.viewTop:
                if (!scrollGridTo(0)) vm.scrollTo(0);
                break;
            case Command.viewEnd:
            case Command.viewBottom:
                if (!scrollGridTo(long.max)) vm.scrollTo(maxTop);
                break;

            case Command.themePrev:
                themeIdx = themeIdx == 0 ? names.length - 1 : themeIdx - 1;
                relayout();
                break;
            case Command.themeNext:
                themeIdx = themeIdx + 1 == names.length ? 0 : themeIdx + 1;
                relayout();
                break;

            case Command.toggleView:
                vm.cycleView();
                noteViewChoice();
                relayout();
                break;

            case Command.toggleHoverRegions:
                if (!toggleHoverRegions())
                {
                    // Nothing to expand: Enter/Space fall back to page-down,
                    // which is what a reader pressing Space actually wants.
                    vm.scrollVertical(rows, rows);
                }
                break;
            case Command.cycleHoverPopup:
                if (hoverNodes.length)
                {
                    hoverTrig.open(hoverNodes[(hoverSel + 1) % cast(int) hoverNodes.length] + 1,
                        OpenCause.focusVisible);
                    syncHover();
                }
                break;

            // Opening the bar starts from nothing — query AND matches, so a
            // fresh `/` never shows the previous search's tint (`FND5`).
            case Command.startSearch:
                inp.open(Mode.search);
                vm.clearSearch();
                break;
            case Command.dsvFilter:
                inp.open(Mode.dsvFilter);
                break;
            case Command.dsvReset:
                if (onDsvReset !is null)
                    onDsvReset();
                break;
            // The columns palette is the workspace's modal surface
            // (`DSB3`); its scope never routes here (`KEY11`).
            case Command.dsvColumns:
            case Command.dsvPalDown: case Command.dsvPalUp:
            case Command.dsvPalToggle:
            case Command.dsvPalMoveUp: case Command.dsvPalMoveDown:
            case Command.dsvPalClose:
                break;
            case Command.startGoto:   inp.open(Mode.gotoLine); break;
            case Command.matchNext:   jumpMatch(top + 1, true); break;
            case Command.matchPrev:   jumpMatch(top - 1, false); break;

            case Command.copySelection: copySelection(); break;

            // The gutter is the terminal's now too, so its channels toggle
            // here rather than being inert (`GUT5`).
            case Command.toggleLineNumbers:
                vm.lineNumbers = !vm.lineNumbers;
                relayout();
                vm.rebuild();
                return true;
            case Command.toggleGutterIcons:
                vm.foldColumn = !vm.foldColumn;
                relayout();
                vm.rebuild();
                return true;

            // The copy modes and the code blocks' numbering: the window's
            // toggles, with its toasts (`UIA13`).
            case Command.toggleCodeLineNumbers:
                vm.codeLineNumbers = !vm.codeLineNumbers;
                relayout();
                vm.rebuild();
                return true;
            case Command.toggleAnsiCopy:
                ansiCopyStrip = !ansiCopyStrip;
                showToast(ansiCopyStrip ? "ansi-copy: strip" : "ansi-copy: raw");
                break;
            case Command.toggleTableCopy:
                // DSV documents cycle through their own dialect too.
                tableFmt = tableFmt == TableCopyFormat.tsv
                    ? TableCopyFormat.markdown
                    : tableFmt == TableCopyFormat.markdown && dsvCopy.info.present
                    ? TableCopyFormat.source : TableCopyFormat.tsv;
                showToast(tableFmt == TableCopyFormat.tsv
                    ? "table-copy: tsv"
                    : tableFmt == TableCopyFormat.markdown
                    ? "table-copy: markdown" : "table-copy: source");
                break;

            // Settings the terminal viewer does not own (the workspace and
            // the window do), reachable from the guide but inert here.
            case Command.fontBigger: case Command.fontSmaller:
            case Command.setNext: case Command.setPrev: case Command.setIndex:
                break;

            case Command.foldToggle:   foldAt(FoldOp.toggle); break;
            case Command.foldClose:    foldAt(FoldOp.close); break;
            case Command.foldOpen:     foldAt(FoldOp.open); break;
            case Command.foldOpenAll:  setAllFolds(false); break;
            case Command.foldCloseAll: setAllFolds(true); break;
            case Command.foldLevel:    foldToLevel(c.arg); break;

            case Command.diffToggleLayout:     toggleDiffLayout(); break;
            case Command.diffToggleGap:        toggleDiffGap(); break;
            case Command.diffStage:   applyStaging(StageAction.stage); break;
            case Command.diffUnstage: applyStaging(StageAction.unstage); break;
            case Command.diffDiscard: applyStaging(StageAction.discard); break;
            case Command.diffEdit:
                if (diffNav())
                    notice = vm.diffEditStart(editorTarget);
                break;
            case Command.diffRowDown:
                if (diffNav())
                    cast(void) vm.diffMoveRow(1);
                break;
            case Command.diffRowUp:
                if (diffNav())
                    cast(void) vm.diffMoveRow(-1);
                break;
            case Command.diffComment:
                if (diffNav())
                {
                    notice = vm.commentStart(editorTarget);
                    vm.composerHint = "Alt-S posts · Esc drops it";
                    vm.rebuild();
                }
                break;
            case Command.diffSuggest:
                if (diffNav())
                {
                    notice = vm.commentStart(editorTarget, suggest: true);
                    vm.composerHint = "edit the line · Alt-S posts the suggestion · Esc drops it";
                    vm.rebuild();
                }
                break;
            case Command.diffApplySuggestion:
                if (diffNav())
                {
                    string said;
                    const applied = applySuggestionAtCursor(vm, review, said);
                    notice = said;
                    if (applied && onStaged !is null)
                        onStaged(); // the working tree changed under the diff
                }
                break;
            case Command.conflictResolve:
                notice = vm.conflictStart(editorTarget);
                vm.conflictHint = conflictKeysHint;
                vm.rebuild();
                break;
            case Command.conflictNext:  cast(void) vm.conflictMove(1); break;
            case Command.conflictPrev:  cast(void) vm.conflictMove(-1); break;
            case Command.conflictOurs:  cast(void) vm.conflictPick(Pick.ours); break;
            case Command.conflictTheirs: cast(void) vm.conflictPick(Pick.theirs); break;
            case Command.conflictBoth:  cast(void) vm.conflictPick(Pick.both); break;
            case Command.conflictBothReversed: cast(void) vm.conflictPick(Pick.bothReversed); break;
            case Command.conflictUndo:
                if (!vm.conflictUndo())
                    notice = "nothing to undo";
                break;
            case Command.conflictEdit:  vm.conflictEdit(); break;
            case Command.conflictSave:
                notice = vm.conflictSave();
                conflictSaved = notice is null;
                if (conflictSaved)
                    notice = "saved " ~ vm.conflict.path;
                break;
            case Command.conflictStage:
                notice = stageResolvedFile(vm.conflict.path, conflictSaved, repoRoot);
                break;
            case Command.diffSubmitReview:
                if (review is null || review.target.length == 0)
                    notice = "only a forge's pull request takes a review";
                else if (review.drafts == 0)
                    notice = "no drafts to submit";
                else
                {
                    import std.conv : text;

                    submitArmed = true;
                    notice = text("submit ", review.drafts, " draft comments to ",
                        review.target, "? press y to send");
                }
                break;
            case Command.diffResolve:
                if (diffNav())
                    notice = resolveCommentAtCursor(vm, review);
                break;
            case Command.diffMarkViewed:
                if (diffNav())
                    notice = toggleViewedAtCursor(vm, review);
                break;
            case Command.diffSave:
                if (vm.composing)
                    notice = postComment(vm, review);
                else if (!vm.diffEditOpen)
                    notice = "nothing is being edited";
                else if (const failure = vm.diffEditSave())
                    notice = failure;
                else
                    notice = "saved " ~ vm.diffEdit.newPath;
                break;

            // The picker's modal surface answers these; its scopes are
            // unreachable while a pane dispatches.
            case Command.pickerClose: case Command.pickerAccept:
            case Command.pickerErase:
            case Command.pickerUp: case Command.pickerDown:
            case Command.pickerPageUp: case Command.pickerPageDown:
            case Command.pickerTop: case Command.pickerBottom:
            case Command.pickerFocusNext: case Command.pickerFocusPrev:
            case Command.pickerToggleScore:
            case Command.pickerPreviewDown: case Command.pickerPreviewUp:
                break;

            // The settings pane's dispatch answers these; its scope is
            // unreachable while a pane dispatches (KEY11).
            case Command.settingsOpen: case Command.settingsClose:
            case Command.settingsDown: case Command.settingsUp:
            case Command.settingsPageDown: case Command.settingsPageUp:
            case Command.settingsHome: case Command.settingsEnd:
            case Command.settingsExpand: case Command.settingsCollapse:
            case Command.settingsActivate:
            case Command.settingsInc: case Command.settingsDec:
            case Command.settingsPreview:
            case Command.settingsUndo: case Command.settingsRedo:
            case Command.settingsFilter:
            case Command.settingsMatchNext: case Command.settingsMatchPrev:
            case Command.settingsReveal:
            case Command.settingsOpenAll: case Command.settingsCloseAll:
            case Command.settingsReset:
                break;


            // The inspector pane answers these; its scope is unreachable
            // while a pane dispatches.
            case Command.inspDown: case Command.inspUp:
            case Command.inspPageDown: case Command.inspPageUp:
            case Command.inspHome: case Command.inspEnd:
            case Command.inspCollapse: case Command.inspExpand:
            case Command.inspActivate: case Command.inspClose:
            case Command.inspToggleAnonymous: case Command.inspTogglePick:
                break;
            case Command.diffToggleContext:    toggleDiffContext(); break;
            case Command.diffToggleFormatting: toggleFormattingHunks(); break;
            case Command.diffToggleStructural: vm.diffToggleStructural(); break;

            case Command.toggleFormatPreview:
                notice = formatPreviewToggle(vm);
                clampTop();
                break;
            case Command.formatterNext:
                notice = formatPreviewCycle(vm);
                break;
            case Command.formatWidthNarrower: formatPreviewNudge(vm, -2); break;
            case Command.formatWidthWider:    formatPreviewNudge(vm, +2); break;
            case Command.viewScrollLeft:  vm.scrollHorizontal(-vm.hScrollStep); break;
            case Command.viewScrollRight: vm.scrollHorizontal(vm.hScrollStep); break;
            case Command.viewScrollHome:  vm.scrollHomeHorizontal(); break;
            case Command.viewScrollEnd:   vm.scrollEndHorizontal(); break;
            case Command.diffPrevFile: moveDiffFile(-1); break;
            case Command.diffNextFile: moveDiffFile(+1); break;
            case Command.diffPrevHunk: moveDiffHunk(-1); break;
            case Command.diffNextHunk: moveDiffHunk(+1); break;
            case Command.diffToggleFile:
            case Command.diffCollapseAll:
            case Command.diffExpandAll:
                break; // the file list lives in the workspace, not here
        }
        return true;
    }

    /// ditto
    bool runCommand(Command c) @system => runCommand(KeyCommand!Command(c));

    /// The facts the table may consult, assembled from this viewer's state.
    /// One place, so a binding's gate cannot mean something different here
    /// than it does in the window.
    private KeyContext keyContext() const @safe pure nothrow @nogc
        => KeyContext(
            mode: gotoing ? InputMode.gotoLine
                : searching || filtering ? InputMode.search : InputMode.normal,
            // The terminal viewer searches line-by-line rather than
            // materialising a match list, so a live query IS the
            // condition `n`/`N` are gated on.
            hasMatches: inp.query.length > 0,
            hasDiffSession: vm.showPreview && !vm.diffSession.empty && !vm.conflictOpen,
            conflictOpen: vm.conflictOpen,
            showPreview: vm.showPreview,
            formatPreviewActive: formatPreviewActive(vm),
            hasDsvGrid: vm.showPreview && dsvCopy.info.present,
        );

    private bool handlePointer(in PointerEvent e) @system
    {
        // A press while the document glides lands on the row it shows.
        if (e.action == PointerAction.press)
            settleScroll();
        // What the pointer is over, hovered or pressed (`INP29`).
        if (e.action == PointerAction.move || e.action == PointerAction.press)
            hoverAffordance = affordanceAt(Point(e.pos.x, e.pos.y));
        const rows = bodyRows();

        // The format-preview ruler (`RUL2`/`RUL6`): pane cell → document
        // column is the only TUI-side arithmetic; tolerance, drag state and
        // the clamp are the session's (`RUL8`). A bare move — which every
        // other branch here ignores — arms the hover shape; a press on the
        // ruler grabs; the grab's drag/release retarget the width.
        const cx = e.pos.x - padX; // the pane cell's document column
        const rulerHx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const rulerColF = cast(double)(cx + rulerHx);
        // Scrolled sideways, the pinned gutter covers the document's first
        // columns: the ruler is not painted there, so it is not grabbed
        // there either.
        // Nor off the body's rows: a pane the header fills paints none.
        const bodyRowsNow = shownBodyRows;
        const overGutter = (rulerHx > 0 && cx < vm.pinnedCols) || cx >= contentWidth
            || e.pos.y < bodyTop || e.pos.y >= bodyTop + bodyRowsNow;
        if (e.button == PointerButton.none && e.action == PointerAction.move)
        {
            rulerHover = !overGutter && formatPreviewRulerHits(vm, rulerColF);
            // A link under the pointer wants the hand (`MDP25`), kept here for
            // the same reason the ruler's hover is: the workspace composes
            // pane shapes without a position.
            linkHover = showPreview && vm.linkAt(docPointOf(e.pos), pointerWithin) !is null;
            // A code block's or a table's bar under the pointer lights and
            // widens (`SCV14`), as every bar does.
            blockBarHover(Point(cx + rulerHx, cast(int)(top + (e.pos.y - bodyTop))),
                !overGutter);
            // Bare motion is hover here (`TRG11`): the popup follows it, and
            // stays while the pointer is on the popup itself.
            // Off the text rows (the header, the status line) no token is
            // under it, which ends hover too.
            if (showPreview && tw.code.length && hoverTrig.hoverServed)
            {
                const p = Point(e.pos.x, e.pos.y);
                const onText = e.pos.y >= 1 && e.pos.y <= rows;
                // The status line paints over the popup's foot.
                hoverOverPopup = onText && hoverPopupRect.contains(p);
                hoverTrig.hovered(onText ? hoverNodeAt(p) : 0, hoverOverPopup);
                syncHover();
            }
        }
        // The release that completes an outside press (`DSM4`): one that
        // began outside the popup and ends outside it closes it.
        if (e.button == PointerButton.left && e.action == PointerAction.release
            && showPreview && tw.code.length)
        {
            const p = Point(e.pos.x, e.pos.y);
            // The header and the status line paint over the popup.
            const onText = e.pos.y >= 1 && e.pos.y <= rows;
            if (hoverTrig.released(onText ? hoverNodeAt(p) : 0,
                    onText && hoverPopupRect.contains(p)))
                syncHover();
        }
        // A fresh press ends whatever gesture the popup held: its release
        // may have gone to a modal.
        if (e.button == PointerButton.left && e.action == PointerAction.press)
        {
            popupGesture = false;
            // Off the text rows (the header, the status line) is outside the
            // popup too: the press arms its dismissal (`DSM4`).
            if (showPreview && tw.code.length && (e.pos.y < 1 || e.pos.y > rows))
            {
                // A popup not on screen closes, but spends nothing.
                const spent = hoverTrig.pressed(0, false) && popupOnScreen;
                syncHover();
                if (spent)
                    return popupGesture = true; // its drag is the popup's too
            }
        }
        if (popupGesture && e.button == PointerButton.left)
        {
            if (popDragging && (e.action == PointerAction.drag
                    || e.action == PointerAction.release))
                popSel.extend(popupHitAt(Point(e.pos.x, e.pos.y)), false, false);
            if (e.action == PointerAction.release)
                popupGesture = popDragging = false;
            if (e.action == PointerAction.drag || e.action == PointerAction.release)
                return true;
        }
        if (formatPreviewRulerDragging(vm) && e.button == PointerButton.left
            && (e.action == PointerAction.drag
                || e.action == PointerAction.release))
        {
            formatPreviewRulerPointer(vm, e.action, rulerColF);
            return true;
        }
        if (e.button == PointerButton.left && e.action == PointerAction.press && !overGutter
            && formatPreviewRulerPointer(vm, PointerAction.press, rulerColF))
        {
            rulerHover = true;
            return true;
        }
        if (e.button == PointerButton.left
            && e.action == PointerAction.release)
        {
            if (!externalScroll)
            {
                sb = sb.released();
                vm.hsb = vm.hsb.released();
            }
            if (auto sv = vm.activeBar())
            {
                sv.h = sv.h.released();
                sv.v = sv.v.released();
            }
            vm.syncFenceHot(); // the thumb's accent feedback follows
            return true;
        }
        // The fence scrollbars (`COD6`): a grab owns the pointer; the drag
        // tracks wherever it strays, like every scrollbar grab.
        if (e.button == PointerButton.left
            && e.action == PointerAction.drag
            && vm.barGrabbing)
        {
            barDrag(Point(cx + (vm.hOverflows()
                ? cast(int) vm.hsb.offset : 0),
                cast(int)(top + (e.pos.y - bodyTop))));
            return true;
        }
        // The horizontal bar (IXB2): its row is the last body row; the
        // grab owns the pointer, like every scrollbar grab.
        if (!externalScroll && e.button == PointerButton.left
            && ((e.action == PointerAction.press && vm.hOverflows()
                    && e.pos.y == rows && cx >= 0 && cx < contentWidth)
                || (e.action == PointerAction.drag && vm.hsb.dragging)))
        {
            vm.hsb = e.action == PointerAction.press && !vm.hsb.dragging
                ? vm.hsb.pressed(cx, vm.contentCols, vm.widthCols,
                    contentWidth)
                : vm.hsb.dragged(cx, vm.contentCols, vm.widthCols,
                    contentWidth);
            return true;
        }
        // A scrollbar grab OWNS the pointer: the press must land on the
        // last column, but the drag tracks wherever the pointer strays
        // (never falling into the selection branch) until release —
        // and symmetrically, a selection drag crossing the last column
        // never jumps the scroll.
        if (!externalScroll && e.button == PointerButton.left
            && ((e.action == PointerAction.press && e.pos.x == width - 1
                    && e.pos.y >= 1 && e.pos.y <= rows)
                || (e.action == PointerAction.drag && sb.dragging)))
        {
            // The one scrollbar machine (STM9): a press on the handle grabs
            // in place, on the track it jumps; drags move grab-relative and
            // own the pointer until release.
            sb = e.action == PointerAction.press && !sb.dragging
                ? sb.scrolledTo(top).pressed(e.pos.y - 1,
                    cast(size_t) lineCount, rows, rows)
                : sb.scrolledTo(top).dragged(e.pos.y - 1,
                    cast(size_t) lineCount, rows, rows);
            vm.scrollTo(sb.offset);
            return true;
        }
        // 0-based cells: row 0 is the header, the body spans rows 1 .. rows.
        if (e.button == PointerButton.left
            && (e.action == PointerAction.press || e.action == PointerAction.drag)
            && e.pos.y >= 1 && e.pos.y <= rows)
        {
            // Body — a click on a fence header band copies its body (and
            // doesn't select): the hit targets are in document cell
            // coordinates, topmost last, and a fence's id encodes its
            // body's source offset. Otherwise start (press) or extend
            // (drag) a selection.
            const line = top + (e.pos.y - 1);
            // Content hits live in the (possibly) horizontally scrolled
            // space — the paint shifts left by the bar's offset (IXB2).
            const hx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
            if (showPreview && e.action == PointerAction.press
                && tw.code.length)
            {
                // Tap-to-pin where hover is not served (`TRG3`); a click
                // elsewhere arms an outside press the release completes
                // (`DSM4`), spent on it only where the popup was pinned
                // (`DSM5`).
                const p = Point(e.pos.x, e.pos.y);
                const node = hoverNodeAt(p);
                // An outside press against a popup not on screen closes it,
                // but spends nothing the reader could not see it take.
                const spent = hoverTrig.pressed(node, hoverPopupRect.contains(p))
                    && (popupOnScreen || node != 0);
                syncHover();
                // A press on the popup is the popup's: it sits over the
                // text, which must not take it as a selection's start.
                if (spent || (hoverSel >= 0 && hoverPopupRect.contains(p)))
                {
                    popupGesture = true;
                    // On the popup it starts a selection in the popup's
                    // own text, and ends the document's.
                    popDragging = false;
                    if (popupOnScreen && hoverPopupRect.contains(p))
                    {
                        sel = SelectionDrag.init;
                        popDragging = popSel.begin(popupHitAt(p));
                    }
                    return true;
                }
            }
            if (e.action == PointerAction.press)
            {
                const p = Point(cx + hx, cast(int) line);
                // Each kind of control is its own block of the registry's,
                // so a target's id decodes to one kind and one source offset.
                foreach_reverse (ref const t; mdTargets)
                {
                    if (!t.rect.contains(p))
                        continue;
                    size_t at;
                    if (vm.hits.fold.indexOf(t.hitId, at))
                    {
                        vm.folds = vm.folds.toggled(at);
                        vm.rebuild();
                        return true;
                    }
                    if (vm.hits.fence.indexOf(t.hitId, at))
                    {
                        copyFenceAt(at);
                        return true;
                    }
                    if (vm.hits.codeTab.indexOf(t.hitId, at))
                    {
                        vm.activateCodeTab(at);
                        return true;
                    }
                    if (vm.hits.tableCopy.indexOf(t.hitId, at))
                    {
                        copyTableAt(at);
                        return true;
                    }
                    // The fence and table scrollbars (COD6/TBL7/TBL8): press
                    // grabs, the border line is the track (track-click jumps
                    // included).
                    bool horizontal, isFence;
                    if (vm.hits.barOf(t.hitId, at, horizontal, isFence))
                    {
                        barPress(t, p);
                        return true;
                    }
                }
                // `DSS1`: a press on a DSV grid's header cell cycles that
                // column as the primary sort key — Shift appends it as the
                // next key instead (the workspace reprojects).
                if (dsvHeaderSortAt(p, e.mods.shift))
                    return true;
            }
            // A pinned gutter strip addresses itself, not the code scrolled
            // under it (see `ViewerModel.pinnedCols`).
            const pinned = hx > 0 ? vm.pinnedCols : 0;
            const hit = selectionHitAt(Point(cx < pinned ? cx : cx + hx, cast(int) line),
                press: e.action == PointerAction.press);
            if (e.action == PointerAction.press)
            {
                vm.clearInspectExtent();
                cast(void) sel.begin(hit);
                popSel = SelectionDrag.init;
            }
            else
                sel.extend(hit, e.mods.shift, e.mods.alt);
        }
        return true;
    }

    // What a selection finds at document cell `p` (`SEL1`, `TBL4`): a
    // table cell, with the character in it; else the source byte there;
    // else, over a decoration, its row's whole source span.
    /// Where in its cell the pointer is, from 0 to 1 each way: what a letter
    /// of a proportional face is found by. A terminal leaves it 0.
    PointF pointerWithin;

    // What lies under pane cell `p` in the popup's own text: a drag there
    // past the popup's edge holds at its nearest character, as a drag
    // past a document's text does.
    private SelectionHit popupHitAt(Point p) @system
    {
        SelectionHit h;
        // Nothing until it is painted again, where its fonts changed since.
        if (!popTree.nodes.length || !keepParagraphs(popFrames, popHost))
            return h;
        const box = popFrames[popTree.root].rect;
        const local = Point(
            p.x - popAt.x < box.x ? box.x : p.x - popAt.x >= box.x + box.width
                ? box.x + box.width - 1 : p.x - popAt.x,
            p.y - popAt.y < box.y ? box.y : p.y - popAt.y >= box.y + box.height
                ? box.y + box.height - 1 : p.y - popAt.y);
        // `SEL12`: off its text — a margin, past a line's end, the line
        // between blocks — the nearest boundary, so a press anywhere on the
        // popup starts its selection.
        const off = sourceNearestAt(popTree, popFrames, popHost,
            local.x + pointerWithin.x, local.y + pointerWithin.y);
        if (off >= 0)
        {
            h.ok = true;
            h.lo = h.hi = off;
        }
        return h;
    }

    // What a press (`press`), or the drag it started, finds at document cell
    // `p`: a drag stays in the selection domain it started in (`SEL9`, one
    // pane of a split diff), a press starts in the one under the pointer.
    private SelectionHit selectionHitAt(Point p, bool press) @system
    {
        SelectionHit h;
        const x = p.x + pointerWithin.x, y = p.y + pointerWithin.y;
        const domain = press ? vm.selectionDomainAt(x, y) : vm.selectionDomainOf(sel.anchorLo);
        bool inDomain(long off)
            => off >= 0 && off >= domain[0] && off <= domain[1];
        if (p.y < 0 || p.y >= cast(long) mdRows.length)
        {
            // Past the document's end, the end of its last line.
            const near = vm.nearestAt(x, y, domain);
            if (near >= 0)
            {
                h.ok = true;
                h.lo = h.hi = near;
            }
            return h;
        }
        const off = vm.boundaryAt(x, y);
        foreach (ref const kr; vm.cells)
            if (kr.rect.contains(p))
            {
                const cellStart = kr.key - ViewerModel.tableKeyBase;
                foreach (ref const mc; vm.cellList)
                    if (mc.span.start == cellStart)
                    {
                        h.ok = h.table = true;
                        h.tableIdx = mc.table;
                        h.cell = GridHit(mc.row, mc.col,
                            off >= cast(long) cellStart ? cast(size_t)(off - cellStart) : 0);
                        h.lo = h.hi = off >= 0 ? off : cast(long) cellStart;
                        return h;
                    }
                break;
            }
        // `SEL12`: off the text — a blank row, a margin, past a line's end —
        // a press still anchors, at the nearest line's edge.
        const near = inDomain(off) ? off : vm.nearestAt(x, y, domain);
        if (near >= 0)
        {
            h.ok = true;
            h.lo = h.hi = near;
            return h;
        }
        const r = mdRows[cast(size_t) p.y];
        if (r.srcStart != size_t.max && inDomain(cast(long) r.srcStart))
        {
            h.ok = true;
            h.lo = cast(long) r.srcStart;
            h.hi = cast(long) r.srcEnd;
        }
        return h;
    }

    version (unittest)
    {
        /// Test helper: the on-screen x of a header cell whose text is
        /// `name`, resolved through the keyed rects (−1 = not found).
        package int headerCellX(string name) @system
        {
            foreach (ref const mc; vm.cellList)
                if (mc.row == 0 && mc.span.end <= vm.source.length
                    && vm.source[mc.span.start .. mc.span.end] == name)
                    foreach (ref const kr; vm.cells)
                        if (kr.key == mc.span.start + ViewerModel.tableKeyBase)
                            return kr.rect.x + 1;
            return -1;
        }
    }

    /// `DSS1` via the mouse: resolve a document-space point to a table
    /// cell (the keyed rects the selection machinery already maintains);
    /// a header-row hit on a data column reports a sort-cycle intent.
    private bool dsvHeaderSortAt(Point p, bool append) @system
    {
        if (!dsvCopy.info.present || onDsvSort is null)
            return false;
        foreach (ref const kr; vm.cells)
        {
            if (!kr.rect.contains(p))
                continue;
            foreach (ref const mc; vm.cellList)
                if (mc.span.start + ViewerModel.tableKeyBase == kr.key)
                {
                    if (mc.row == 0 && mc.col > 0)
                    {
                        onDsvSort(cast(uint)(mc.col - 1), append);
                        return true;
                    }
                    return false; // a body cell: fall through to selection
                }
            return false;
        }
        return false;
    }

    // Key handling while typing a search query (`/…`): the bar's editor takes
    // the keys and pastes, Enter commits, Esc cancels; the view live-jumps to
    // the first match as the query changes.
    private bool handleSearch(in Event ev) @system
    {
        return ev.match!((in PasteEvent p) {
            searchStep(inp.paste(p.text[]));
            return true;
        }, (in KeyEvent e) {
            searchStep(inp.key(e));
            return true;
        }, (in EndOfInput _) => false, _ => true);
    }

    /// The DSV filter prompt (`DSF1`): type, Enter applies through the
    /// workspace hook (`DSF5` errors surface as a notice there), Esc cancels.
    private bool handleFilterPrompt(in Event ev) @system
    {
        void step(LineStep s)
        {
            if (s == LineStep.submitted)
            {
                const q = query.idup;
                inp.close();
                if (onDsvFilterApply !is null)
                    onDsvFilterApply(q);
            }
            else if (s == LineStep.cancelled)
                inp.close();
        }

        return ev.match!((in PasteEvent p) {
            step(inp.paste(p.text[]));
            return true;
        }, (in KeyEvent e) {
            step(inp.key(e));
            return true;
        }, (in EndOfInput _) => false, _ => true);
    }

    /// The go-to prompt (`:n`): digits only (the bar's editor), Enter jumps to
    /// that source line, Esc cancels — the window's prompt, in both backends.
    private bool handleGotoPrompt(in Event ev) @system
    {
        import gui_state : parseGotoLine;

        void step(LineStep s)
        {
            if (s == LineStep.submitted)
            {
                const line = parseGotoLine(inp.query);
                inp.close();
                if (line >= 0)
                    vm.gotoSrcLine(cast(size_t) line);
            }
            else if (s == LineStep.cancelled)
                inp.close();
        }

        return ev.match!((in PasteEvent p) {
            step(inp.paste(p.text[]));
            return true;
        }, (in KeyEvent e) {
            step(inp.key(e));
            return true;
        }, (in EndOfInput _) => false, _ => true);
    }

    private void searchKey(in KeyEvent e) @system => searchStep(inp.key(e));

    private void searchStep(LineStep s) @system
    {
        final switch (s)
        {
            case LineStep.none:
            case LineStep.handled:
                break;
            case LineStep.edited:
                vm.search(query); // the one matcher (`UIA13`)
                jumpMatch(top, true);
                break;
            case LineStep.submitted:
                inp.mode = Mode.normal; // the query and its matches stay
                jumpMatch(top + 1, true); // move off the current match
                break;
            case LineStep.cancelled:
                inp.close();
                // Cancelling drops the matches, not just the query (`FND5`).
                // Clearing `qlen` alone left `vm.matches` populated, so `n`
                // kept cycling a search the reviewer had already abandoned —
                // and the count in the status bar outlived its query.
                vm.clearSearch();
                break;
        }
    }
}

@("tui.paint.rawGridContent")
@system
unittest
{
    import sparkles.syntax : HighlightEvent, LabelSet;
    import std.algorithm.searching : canFind;

    static immutable src = "hello\nworld\n";
    static HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.title = "doc.md";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 60;
    t.height = 6;
    t.relayout(); // raw view (no markdown model present)

    Grid g;
    g.resize(60, 6);
    t.paint(g);

    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }

    assert(row(0).canFind("doc.md"), row(0)); // header: title
    assert(row(0).canFind("dark"), row(0));   // header: theme name
    assert(row(0).canFind("raw"), row(0));    // header: view mode
    assert(row(1).canFind("hello"), row(1));  // first source line, painted into the grid
    assert(row(2).canFind("world"), row(2));  // second source line
}

@("tui.pointer.scrollbarGrabOwnsThePointer")
@system
unittest
{
    import sparkles.syntax : HighlightEvent, LabelSet;

    string src;
    foreach (i; 0 .. 40)
        src ~= "line\n";
    HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.title = "doc.d";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 60;
    t.height = 6; // bodyRows = 4
    t.relayout();

    // A press on the scrollbar column grabs the thumb...
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(59, 3)))));
    assert(t.sb.dragging);
    const grabbed = t.top;
    assert(!t.sel.active, "a scrollbar press never starts a selection");

    // ...and the drag keeps scrolling even off the column — no selection.
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(10, 4)))));
    assert(t.top > grabbed, "the drag kept scrolling off the column");
    assert(!t.sel.active, "a scrollbar drag never selects text");
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(10, 4)))));
    assert(!t.sb.dragging);

    // Symmetrically: a selection drag crossing the scrollbar column keeps
    // selecting and never jumps the scroll.
    const topBefore = t.top;
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(5, 2)))));
    assert(t.sel.regime == Regime.text, "a press on text starts a selection");
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(59, 3)))));
    assert(t.sel.active && t.sel.selMax > t.sel.selMin, "the selection extended");
    assert(t.top == topBefore, "a selection drag never scrolls the thumb");
}

@("tui.pointer.horizontalBarScrollsWideContent")
@system
unittest
{
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc,
        MdInline, MdInlineKind, Span, LabelSet;

    // A paragraph whose 120-cell unbreakable word overflows a 40-column
    // pane: the laid-out frames extend past it and the model reports
    // horizontal overflow (IXB2). (A wide FENCE no longer qualifies — its
    // body scrolls inside its own panel viewport, `COD` — and neither does a
    // wide TABLE, which self-clips behind its framed viewport, `TBL7`.)
    string src = "wide\n";
    foreach (i; 0 .. 120)
        src ~= "x";
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 4))]),
        MdBlock(kind: MdBlockKind.paragraph, span: Span(5, src.length),
            inlines: [MdInline(kind: MdInlineKind.text,
                span: Span(5, src.length))]),
    ]), src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 8; // bodyRows = 7; the h-bar row is y == 7
    t.relayout();

    // Markdown documents in preview mode suppress document-level horizontal scroll:
    t.setDocument("wide.md", src, null, PreviewModel(present: true, doc: doc),
        startPreview: true);
    assert(!t.vm.hOverflows(), "markdown preview suppresses horizontal scroll");

    // In raw mode, overflowing lines report horizontal overflow and show the bar:
    t.setDocument("wide.txt", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        startPreview: false);
    assert(t.vm.hOverflows(), "the 120-cell line overflows the pane in raw view");

    // A press on the bar's row grabs it; the drag scrolls the columns and
    // owns the pointer; release ends the grab.
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(2, 7)))));
    assert(t.vm.hsb.dragging);
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(30, 3)))));
    assert(t.vm.hsb.offset > 0, "the drag scrolled the columns");
    assert(!t.selection.active, "a bar grab never selects text");
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(30, 3)))));
    assert(!t.vm.hsb.dragging);
}

@("tui.windowed.aJumpBuildsTheWindowAroundItsMatch")
@system
unittest
{
    import core.time : Duration;
    import std.algorithm : canFind;
    import std.conv : text;
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc, MdInline, MdInlineKind, Span, LabelSet;

    // A document laid out around the pane, as the workspace lays its viewer
    // out: the rows past the window are blank, so a search's jump builds the
    // window around its match before scrolling to it.
    string src;
    MdBlock[] blocks;
    foreach (i; 0 .. 400)
    {
        const start = src.length;
        src ~= text("paragraph ", i, i == 390 ? " holds the needle" : " is filler",
            " with enough words to wrap in a narrow pane\n\n");
        const end = src.length - 2;
        blocks ~= MdBlock(kind: MdBlockKind.paragraph, span: Span(start, end),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(start, end))]);
    }
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: blocks), src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.vm.windowed = true;
    t.relayout();
    t.setDocument("long.md", src, null, PreviewModel(present: true, doc: doc), startPreview: true);
    assert(t.vm.laysOutWindow, "laid out around the pane");
    assert(t.vm.layoutPending, "the rest still to measure");

    t.vm.search("needle");
    assert(t.vm.matches.length == 1);
    t.jumpMatch(0, true);
    const row = t.vm.visualOfMatch(t.vm.matches[0]);
    assert(row >= t.vm.top && row < t.vm.top + t.bodyRows, text("row ", row, ", top ", t.vm.top));
    assert(t.vm.rows[cast(size_t) row].text.canFind("needle"), "the row on screen holds the match");

    while (t.vm.settleLayout(Duration.max)) {}
    assert(!t.vm.layoutPending, "settled");
}

@("tui.pointer.tableBarScrollsWideTable")
@system
unittest
{
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc,
        MdInline, MdInlineKind, Span, LabelSet;

    // The wide table that used to drive the document bar now carries its own
    // bottom-border scrollbar (TBL7): press + drag moves the table's offset,
    // and a sideways wheel over it scrolls IT, never the document.
    string src;
    foreach (_; 0 .. 60)
        src ~= "a";
    foreach (_; 0 .. 60)
        src ~= "b";
    static MdBlock tcell(size_t s, size_t e)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(s, e),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(s, e))]);
    auto trow = MdBlock(kind: MdBlockKind.tableRow, span: Span(0, 120),
        children: [tcell(0, 60), tcell(60, 120)]);
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, 120),
            children: [trow, trow]),
    ]), src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    HitRegistry hits; // the frame's ids: the copy band and bars carry them
    hits.beginFrame();
    t.claimHits(hits);
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.relayout();
    t.setDocument("wide.md", src, null, PreviewModel(present: true, doc: doc),
        startPreview: true);
    assert(!t.vm.hOverflows(),
        "the framed table stays out of the document bar");

    // The table's bottom-border bar is an ordinary hit target.
    Rect bar;
    bool found;
    foreach (ref const tgt; t.vm.targets)
        if (tgt.hitId == t.vm.hits.tableHBar[0])
        {
            bar = tgt.rect;
            found = true;
        }
    assert(found, "the wide table grew a bottom-border h bar");

    // Press grabs; the drag scrolls the table's own offset; release frees.
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press,
        pos: Point(bar.x + 1, bar.y + 1)))));
    assert(t.vm.barGrabbing, "the press grabbed the table bar");
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag,
        pos: Point(bar.x + 12, bar.y + 1)))));
    assert(t.vm.tableScrollAt.get(0, TableScroll(0, 0, 0)).x > 0,
        "the drag scrolled the table");
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(bar.x + 12, bar.y + 1)))));
    assert(!t.vm.barGrabbing);

    // A sideways wheel over the table scrolls the table, not the document.
    const before = t.vm.tableScrollAt.get(0, TableScroll(0, 0, 0)).x;
    assert(t.handle(Event(WheelEvent(dx: 3, pos: Point(5, 2)))));
    assert(t.vm.tableScrollAt.get(0, TableScroll(0, 0, 0)).x == before + 3);
    assert(t.vm.hsb.offset == 0, "the document bar never engaged");
}

@("tui.pointer.aBlockBarGlidesLightsWidensAndHolds")
@system
unittest
{
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc,
        MdInline, MdInlineKind, Span, LabelSet;
    import sparkles.input.capability : InputCapabilities;
    import sparkles.ui.canvas : Scrollbar;
    import sparkles.base.term_control : PointerShape;
    import sparkles.ui.style : InteractionState, resolveSlot, StateSet;
    import sparkles.ui.tokens : TargetCapabilities;

    // `SCV14`, a table's bar: in the window a sideways notch glides and the
    // thumb slides by the fraction; under the pointer the bar widens and its
    // thumb takes the theme's hover colour, held its pressed one through a
    // drag off the bar; let go and left, it eases back to how it was built.
    string src;
    foreach (_; 0 .. 60)
        src ~= "a";
    foreach (_; 0 .. 60)
        src ~= "b";
    static MdBlock tcell(size_t s, size_t e)
        => MdBlock(kind: MdBlockKind.tableCell, span: Span(s, e),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(s, e))]);
    auto trow = MdBlock(kind: MdBlockKind.tableRow, span: Span(0, 120),
        children: [tcell(0, 60), tcell(60, 120)]);
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.table, span: Span(0, 120),
            children: [trow, trow]),
    ]), src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    HitRegistry hits;
    hits.beginFrame();
    t.claimHits(hits);
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.relayout();
    t.setDocument("wide.md", src, null, PreviewModel(present: true, doc: doc),
        startPreview: true);
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    t.adoptTarget(pixels, InputCapabilities.init);

    Rect bar;
    foreach (ref const tgt; t.vm.targets)
        if (tgt.hitId == t.vm.hits.tableHBar[0])
            bar = tgt.rect;
    assert(bar.width > 0, "the wide table has a bottom-border bar");
    Grid g;
    g.resize(40, 12);
    Scrollbar shown()
    {
        t.paint(g);
        foreach (ref op; t.vm.ops)
        {
            Scrollbar found;
            bool hit;
            op.payload.match!((ref Scrollbar b) {
                if (b.rect == bar) { found = b; hit = true; }
            }, (ref _) {});
            if (hit)
                return found;
        }
        assert(0, "the bar is painted");
    }
    const rest = shown();
    const pal = t.vm.palette;
    const hoverFg = resolveSlot(pal, Slot.thumb, t.vm.pageFg, t.vm.pageBg,
        StateSet.of(InteractionState.hover)).fg;
    assert(rest.fg != hoverFg && rest.expandPercent == 0 && !rest.trackLit);

    // A notch glides: mid-ease the thumb is between cells.
    assert(t.handle(Event(WheelEvent(dx: 3, pos: Point(5, 2)))));
    assert(t.tickScroll(0.05f), "mid-glide it wants frames");
    assert(shown().offsetFrac > 0, "the thumb slides by the fraction");
    while (t.tickScroll(1.0f / 60)) {}
    assert(shown().offsetFrac == 0 && t.vm.tableScrollPos(0, true) == 3);

    // Hovered: it widens and lights.
    const at = Point(bar.x + 2, bar.y + 1); // the pane cell: one header row, one pad column
    t.handle(Event(PointerEvent(action: PointerAction.move, pos: at)));
    foreach (_; 0 .. 30)
        cast(void) t.tickScroll(1.0f / 60);
    auto lit = shown();
    assert(lit.expandPercent > 0 && lit.trackLit, "under the pointer it widens and lights");
    assert(lit.fg == hoverFg, "its thumb takes the theme's hover colour");
    assert(t.vm.barShape == PointerShape.ewResize, "and it wants the resize shape");

    // Held and dragged off the bar, it keeps the pressed colour.
    t.handle(Event(PointerEvent(button: PointerButton.left, action: PointerAction.press, pos: at)));
    t.handle(Event(PointerEvent(button: PointerButton.left, action: PointerAction.drag,
        pos: Point(at.x + 4, at.y + 3))));
    const pressedFg = resolveSlot(pal, Slot.thumb, t.vm.pageFg, t.vm.pageBg,
        StateSet.of(InteractionState.pressed)).fg;
    auto held = shown();
    assert(held.trackLit && held.fg == pressedFg, "held, the pressed colour");

    // Let go and left: it eases back to as built.
    t.handle(Event(PointerEvent(button: PointerButton.left, action: PointerAction.release,
        pos: Point(at.x + 4, at.y + 3))));
    t.handle(Event(PointerEvent(action: PointerAction.move, pos: Point(at.x + 4, at.y + 3))));
    foreach (_; 0 .. 60)
        cast(void) t.tickScroll(1.0f / 60);
    auto after = shown();
    assert(after.expandPercent == 0 && !after.trackLit && after.fg == rest.fg);

    // On a terminal a hover still lights it.
    t.adoptTarget(TargetCapabilities.init, InputCapabilities.init);
    t.handle(Event(PointerEvent(action: PointerAction.move, pos: at)));
    assert(shown().trackLit, "a terminal's bar lights under the pointer");
}

@("tui.pointer.nestedFenceScrollsToTheEnd")
@system
unittest
{
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc,
        MdInline, MdInlineKind, Span, LabelSet;

    // A 120-cell code line, once top-level and once inside a BLOCK QUOTE,
    // in a 40-column pane. The quote card narrows the fence's box (2 left
    // + 1 right), and the x clamp must know that REAL interior — computed
    // against the top-level width it stops 3 columns short of the end.
    string src;
    foreach (i; 0 .. 120)
        src ~= "x";
    src ~= "\n";
    MdBlock fence() => MdBlock(kind: MdBlockKind.codeFence,
        span: Span(0, src.length), codeBody: Span(0, src.length));

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    HitRegistry hits; // the frame's ids: the copy band and bars carry them
    hits.beginFrame();
    t.claimHits(hits);
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 10;
    t.relayout();

    t.setDocument("top.md", src, null, PreviewModel(present: true,
        doc: MdDoc(MdBlock(kind: MdBlockKind.document,
            children: [fence()]), src)), startPreview: true);
    const top = t.vm.fenceExtent(0);
    assert(top.widest == 120 && top.innerW > 0);

    t.setDocument("quoted.md", src, null, PreviewModel(present: true,
        doc: MdDoc(MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.blockQuote, children: [fence()]),
        ]), src)), startPreview: true);
    const quoted = t.vm.fenceExtent(0);
    assert(quoted.innerW == top.innerW - 3,
        "the clamp reflects the card's 2-left + 1-right insets");
    assert(t.vm.setFenceScroll(0, double.max, 0));
    assert(t.vm.fenceScrollAt[0].x == quoted.widest - quoted.innerW,
        "the quoted fence scrolls all the way to its last column");
}

@("tui.paint.markdownWidgets.fenceCopy")
@system
unittest
{
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc,
        MdInline, MdInlineKind, Span, LabelSet;
    import std.algorithm.searching : canFind;

    // A markdown model with one paragraph and one fence, rendered in preview
    // mode through the widget tree (no grammar / no highlight cache needed).
    static immutable src = "hello there\nlet x = 1\nlet y = 2";
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 11))]),
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            codeBody: Span(12, src.length)),
    ]), src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    HitRegistry hits; // the frame's ids: the copy band and bars carry them
    hits.beginFrame();
    t.claimHits(hits);
    t.title = "t.md";
    t.source = src;
    t.model = PreviewModel(present: true, doc: doc);
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.showPreview = true;
    t.relayout();

    Grid g;
    g.resize(40, 12);
    t.paint(g);

    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }

    // Prose, the fence header's copy affordance (), and the fence body all
    // render through the widget path.
    assert(row(1).canFind("hello there"), row(1));
    int hdrY = -1;
    foreach (y; 0 .. g.rows)
        if (row(cast(ushort) y).canFind("\U0000F0C5"))
            hdrY = y;
    assert(hdrY > 0, "fence header copy affordance not painted");
    bool sawBody;
    foreach (y; 0 .. g.rows)
        if (row(cast(ushort) y).canFind("let x = 1"))
            sawBody = true;
    assert(sawBody, "fence body not painted");

    // Search runs the SHARED matcher and jumps to a match's row (shrink the
    // viewport so the document overflows and the jump sticks). `vm.search` is
    // the step that used to be a private per-row scan in this module.
    t.inp.open(Mode.search);
    cast(void) t.inp.type("y = 2");
    t.height = 5;
    t.vm.search(t.query);
    t.jumpMatch(0, true);
    assert(t.top > 0, "search did not jump to the fence's second line");
    t.top = 0;
    t.inp.close();
    t.height = 12;

    // A click on the top-border copy cutout (` ⧉ ` before the corner)
    // copies the fence body (OSC 52) and flips the affordance to the ✔
    // glyph until the next event. The click lands on the hit target's own
    // rect — the affordance is the cutout, not the whole border row.
    int ix = -1, iy = -1;
    foreach (ref const tg; t.vm.targets)
        if (tg.hitId == t.vm.hits.fence[12])
        {
            ix = tg.rect.x + 1;           // the icon cell inside the cutout
            iy = cast(int) tg.rect.y + 1; // content starts on pane row 1
        }
    assert(ix > 0, "no copy target on the top border");
    const clicked = t.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(ix, iy))));
    assert(clicked && t.clipReady);
    // The PAYLOAD, not an OSC 52 sequence: how a target carries a clipboard
    // write is the host's to know (`HST`), and a window carries the same
    // text a different way entirely.
    assert((cast(string) t.clip[]).canFind(src[12 .. $]));
    t.paint(g);
    assert(row(cast(ushort) hdrY).canFind("\U0000F00C"),
        "copied feedback glyph not shown");

    // Drag-selecting the paragraph row (past its end: `SEL12`) and pressing
    // `y` copies its source.
    t.clipReady = false;
    t.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(1, 1))));
    t.handle(Event(PointerEvent(action: PointerAction.drag,
        button: PointerButton.left, pos: Point(30, 1))));
    t.copySelection();
    assert(t.clipReady);
    assert((cast(string) t.clip[]).canFind(src[0 .. 11]), cast(string) t.clip[]);
}

@("tui.fold.zTogglesInnermostRegion")
@system
unittest
{
    import sparkles.syntax : MdBlock, MdBlockKind, MdDoc,
        MdInline, MdInlineKind, Span, LabelSet;

    // A paragraph + a 3-line fence; folding at the fence collapses it to one
    // placeholder row, and toggling again restores it.
    static immutable src = "hello there\n```d\na\nb\nc\n```";
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
        MdBlock(kind: MdBlockKind.paragraph, span: Span(0, 11), inlines: [
            MdInline(kind: MdInlineKind.text, span: Span(0, 11))]),
        MdBlock(kind: MdBlockKind.codeFence, infoLang: "d",
            span: Span(12, src.length), codeBody: Span(17, 23)),
    ]), src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.title = "t.md";
    t.source = src;
    t.model = PreviewModel(present: true, doc: doc);
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 14;
    t.showPreview = true;
    t.relayout();

    const openRows = t.mdRows.length;
    assert(openRows > 4, "fence body rows expected");

    // Select a row inside the fence body and fold ('z').
    long bodyRow = -1;
    foreach (i, r; t.mdRows)
        if (r.srcStart >= 17 && r.srcStart != size_t.max && r.srcEnd <= 23)
            bodyRow = i;
    assert(bodyRow > 0);
    t.selectLines(bodyRow, bodyRow);
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'z')));
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'z')));
    assert(t.mdRows.length < openRows, "the fold collapsed the fence");

    // The placeholder row carries the region's identity; 'z' on it unfolds.
    long ph = -1;
    foreach (i, r; t.mdRows)
        if (r.srcStart == 12)
            ph = i;
    assert(ph >= 0, "placeholder row with the fold's source identity");
    t.selectLines(ph, ph);
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'z')));
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'a'))); // za, like zz
    assert(t.mdRows.length == openRows, "the fold reopened");

    // zM folds every foldable region; zR opens them all again (FLD5).
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'z')));
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'M')));
    assert(t.mdRows.length < openRows, "zM folded the fence");
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'z')));
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'R')));
    assert(t.mdRows.length == openRows, "zR reopened everything");
}

@("tui.keys.resolvedDivergencesFromTheGuiTable")
@system
unittest
{
    import sparkles.input : Mods;
    import sparkles.syntax : HighlightEvent, LabelSet;

    // Before this, the terminal viewer had its own copy of the keyboard
    // policy and had drifted: `g`/`G` were top/bottom while the window's `g`
    // started go-to-line, and `q` quit only here. Both now come from the one
    // table, and this pins the resolution so it cannot drift back.
    static immutable src = "l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\n";
    static HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.title = "d.txt";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 6;
    t.relayout();

    KeyEvent k(dchar c, bool shift = false)
        => KeyEvent(key: Key.char_, ch: c, mods: Mods(shift: shift));

    // `gg` goes to the top, `Shift-G` to the bottom — vim's motions, and the
    // first key of `gg` must do nothing on its own.
    t.handle(Event(k('j')));
    t.handle(Event(k('j')));
    assert(t.top == 2);
    t.handle(Event(k('g')));
    assert(t.top == 2, "a lone `g` is a prefix, not a motion");
    t.handle(Event(k('g')));
    assert(t.top == 0, "gg jumps to the top");
    t.handle(Event(k('g', true)));
    assert(t.top == t.maxTop, "Shift-G jumps to the bottom");

    // `q` quits — `handle` returning false is how this viewer says so.
    assert(!t.handle(Event(k('q'))), "q quits");

    // …and an unbound key is still unbound rather than swallowed.
    assert(t.handle(Event(k('w'))));
}

@("tui.lantern.panelPaintsIntoTheCellGrid")
@system
unittest
{
    import core.time : msecs;
    import sparkles.input : Mods;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import std.algorithm.searching : canFind;

    // `UIA2`'s claim is that one widget tree serves both backends. That is
    // only worth anything if the terminal actually paints it, so: press the
    // prefix, let the delay elapse, and read the cells back.
    static immutable src = "alpha\nbeta\ngamma\n";
    static HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.title = "d.txt";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 70;
    t.height = 20;
    t.relayout();

    // Nothing pending: no panel, and nothing asking to be woken.
    assert(t.untilLanternShown == Duration.max);

    t.handle(Event(KeyEvent(key: Key.char_, ch: 'z')));
    assert(t.untilLanternShown < Duration.max,
        "a prefix must give the loop a deadline to wait on");

    Grid g;
    g.resize(70, 20);
    t.paint(g);
    assert(!panelText(g).canFind("close fold"),
        "the panel must not appear before the delay elapses");

    t.tickLantern(500.msecs);
    g.resize(70, 20);
    t.paint(g);
    const shown = panelText(g);
    assert(shown.canFind("close fold"), "zc must be listed once the delay is up");
    assert(shown.canFind("open fold"), "…and so must its siblings");
}

version (unittest)
{
    /// The grid's bottom rows as text — where the `classic` panel lands.
    private string panelText(ref Grid g) @system
    {
        string s;
        foreach (y; 0 .. g.rows)
        {
            foreach (x; 0 .. g.cols)
                s ~= g[cast(ushort) x, cast(ushort) y].grapheme;
            s ~= '\n';
        }
        return s;
    }
}

@("tui.twoslash.paneRendersAndPopups")
@system
unittest
{
    import sparkles.syntax : LabelSet;
    import sparkles.twoslash.protocol : Node;
    import std.algorithm.searching : canFind;

    // A twoslash document in the viewer pane: squiggle + message + a hover
    // token whose popup toggles by 'p' and by click.
    const code = "const b = a\n";
    TwoslashReturn tw = {code: code, nodes: [
        Node(type: NodeType.error, start: 10, length: 1, line: 0,
            character: 10, text: "Cannot find name 'a'.", level: "error"),
        Node(type: NodeType.hover, start: 6, length: 1, line: 0,
            character: 6, text: "const b: any"),
    ]};

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(60, 14);
    t.setDocument("x.twoslash.json", code,
        [HighlightEvent.sourceSpan(0, code.length)], PreviewModel.init,
        startPreview: true, tw);

    Grid g;
    g.resize(60, 14);
    t.paint(g);

    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    assert(row(1).canFind("const b = a"), row(1));
    assert(row(3).canFind("Cannot find name 'a'."), row(3));

    // 'p' cycles the hover popups: the signature composites over the pane.
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'p')));
    t.paint(g);
    bool sawSig;
    foreach (y; 0 .. g.rows)
        if (row(cast(ushort) y).canFind("const b: any"))
            sawSig = true;
    assert(sawSig, "hover popup signature composited");

    // Esc dismisses the popup first (and only then would quit).
    assert(t.handle(Event(KeyEvent(key: Key.escape))));
    t.paint(g);
    sawSig = false;
    foreach (y; 0 .. g.rows)
        if (row(cast(ushort) y).canFind("const b: any"))
            sawSig = true;
    assert(!sawSig, "popup dismissed");
    assert(t.hoverTrigger.lastReason == DismissReason.closeRequest);

    bool popupShown()
    {
        t.paint(g);
        foreach (y; 0 .. g.rows)
            if (row(cast(ushort) y).canFind("const b: any"))
                return true;
        return false;
    }
    import std.string : indexOf;
    const tokenAt = Point(cast(int) row(1).indexOf("b ="), 1);
    const away = Point(tokenAt.x + 6, 1);
    Event at(PointerButton b, PointerAction a, Point p)
        => Event(PointerEvent(button: b, action: a, pos: p));

    // `IXR26`, without bare motion: hover resolves to a click that pins the
    // popup, and the toast says so (`TRG3`, `TRG4`).
    auto noMotion = cellPointer;
    noMotion.hover = false;
    t.inputCapabilities(noMotion);
    assert(t.toastVisible && t.toastMsg == "type popups: hover → tap to pin", t.toastMsg);
    import core.time : seconds;
    t.tickToast(30.seconds); // it would cover the popup this test reads
    t.handle(at(PointerButton.none, PointerAction.move, tokenAt));
    assert(!popupShown, "motion the terminal never reports cannot open it");
    assert(t.handle(at(PointerButton.left, PointerAction.press, tokenAt)));
    assert(popupShown && t.hoverTrigger.cause == OpenCause.activate);
    t.handle(at(PointerButton.left, PointerAction.release, tokenAt));
    assert(t.handle(at(PointerButton.left, PointerAction.press, tokenAt)));
    assert(!popupShown && t.hoverTrigger.lastReason == DismissReason.triggerToggled);
    t.handle(at(PointerButton.left, PointerAction.release, tokenAt));
    t.handle(at(PointerButton.left, PointerAction.press, tokenAt));
    t.handle(at(PointerButton.left, PointerAction.release, tokenAt));
    assert(popupShown);
    assert(t.handle(at(PointerButton.left, PointerAction.press, away)), "spent closing");
    t.handle(at(PointerButton.left, PointerAction.release, tokenAt));
    assert(popupShown, "a press dragged back onto its token does not close it (`DSM4`)");
    assert(t.handle(at(PointerButton.left, PointerAction.press, away)));
    t.handle(at(PointerButton.left, PointerAction.release, away));
    assert(!popupShown && t.hoverTrigger.lastReason == DismissReason.outsidePress);

    // With bare motion negotiated the same popup opens by hover, and
    // leaving the token closes it (`TRG11`, `DSM7`).
    t.inputCapabilities(cellPointer);
    assert(t.hoverTrigger.timing.collapsed, "no frame clock: no delays, and it says so");
    t.handle(at(PointerButton.none, PointerAction.move, tokenAt));
    assert(popupShown && t.hoverTrigger.cause == OpenCause.hover);
    t.handle(at(PointerButton.none, PointerAction.move, away));
    assert(!popupShown && t.hoverTrigger.lastReason == DismissReason.hoverExit);
}

@("tui.twoslash.popupSelectsCharacters")
@system
unittest
{
    import sparkles.syntax : GrammarRegistry, LabelSet;
    import sparkles.twoslash.protocol : Node;
    import sparkles.test_runner.skip : skipTest;
    import std.process : environment;
    import std.string : indexOf;

    if (!environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    // A drag on the type popup selects the popup's own text, character by
    // character — its signature and its docs as one text — and a copy
    // takes what it shows, never the document beneath.
    const code = "int twice(int x) => 2 * x;\n";
    TwoslashReturn tw = {code: code, nodes: [
        Node(type: NodeType.hover, start: 4, length: 5, line: 0, character: 4,
            text: "int twice(int x)", docs: "Doubles a number."),
    ]};
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();
    auto registry = GrammarRegistry.fromEnvironment();
    auto cache = TsConfigCache.create(&registry, labels);
    PreviewTui t;
    t.labels = labels;
    t.names = names[];
    t.themes = themes[];
    t.cache = &cache;
    t.resize(60, 14);
    t.setDocument("x.twoslash.json", code,
        [HighlightEvent.sourceSpan(0, code.length)], PreviewModel.init,
        startPreview: true, tw);

    Grid g;
    g.resize(60, 14);
    string row(ushort y)
    {
        import std.conv : to;

        dchar[] s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme.to!(dchar[]);
        return s.to!string;
    }
    // A column in cells, as the pointer counts them.
    int cellOf(string r, string needle)
    {
        import std.utf : count;

        const at = r.indexOf(needle);
        return at < 0 ? -1 : cast(int) r[0 .. at].count;
    }

    t.handle(Event(KeyEvent(key: Key.char_, ch: 'p')));
    t.paint(g);
    int docsY = -1, sigY = -1;
    foreach (ushort y; 2 .. g.rows)
    {
        if (sigY < 0 && cellOf(row(y), "int twice") >= 0)
            sigY = y;
        if (docsY < 0 && cellOf(row(y), "Doubles") >= 0)
            docsY = y;
    }
    assert(sigY > 0 && docsY > sigY, "the popup shows both");
    const dx = cellOf(row(cast(ushort) docsY), "Doubles");

    Event at(PointerAction a, int x, int y)
        => Event(PointerEvent(button: PointerButton.left, action: a, pos: Point(x, y)));

    // Within the docs: "Doubles", and the document keeps no selection.
    assert(t.handle(at(PointerAction.press, dx, docsY)));
    t.handle(at(PointerAction.drag, dx + 7, docsY));
    t.handle(at(PointerAction.release, dx + 7, docsY));
    assert(!t.sel.active && t.popSel.active);
    t.paint(g);
    assert(g[cast(ushort)(dx + 1), cast(ushort) docsY].style.bg != g[cast(ushort)(dx + 9),
        cast(ushort) docsY].style.bg, "the selection is tinted");
    t.copySelection();
    assert(t.takeClipboard() == "Doubles", t.takeClipboard());

    // From the signature into the docs: one text, a line between them.
    const sx = cellOf(row(cast(ushort) sigY), "twice");
    t.paint(g);
    t.handle(at(PointerAction.press, sx, sigY));
    t.handle(at(PointerAction.drag, dx + 3, docsY));
    t.handle(at(PointerAction.release, dx + 3, docsY));
    t.copySelection();
    assert(t.takeClipboard() == "twice(int x)\nDou");

    // `SEL12`: from the popup's blank past the signature's end, too — the
    // nearest boundary is that line's end.
    const sigEnd = cellOf(row(cast(ushort) sigY), "int twice") + cast(int) "int twice(int x)".length;
    t.paint(g);
    t.handle(at(PointerAction.press, sigEnd + 1, sigY));
    t.handle(at(PointerAction.drag, dx + 3, docsY));
    t.handle(at(PointerAction.release, dx + 3, docsY));
    assert(!t.sel.active && t.popSel.active, "a press past the text starts the popup's selection");
    t.copySelection();
    assert(t.takeClipboard() == "\nDou");

    // A click on the popup selects nothing, and a press in the document
    // ends a popup selection.
    t.paint(g);
    t.handle(at(PointerAction.press, dx, docsY));
    t.handle(at(PointerAction.release, dx, docsY));
    assert(!t.popSel.active, "a click is no selection");
}

@("tui.twoslash.popupChipsAreSelectable")
@system
unittest
{
    import sparkles.syntax : GrammarRegistry, LabelSet;
    import sparkles.twoslash.protocol : EffectSpan, Effects, Node, SignatureLayout;
    import sparkles.test_runner.skip : skipTest;
    import std.process : environment;
    import std.string : indexOf;

    if (!environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    // The effect chips and a tag's `@name` are the popup's text as much as
    // its signature (`SEL11`): a drag across them selects them, and a copy
    // reads them apart, as they are drawn.
    const code = "int twice(int x) @safe => 2 * x;\n";
    auto sig = SignatureLayout(effects: Effects(trust: "@safe", isPure: true,
        spans: [EffectSpan(17, 5)]));
    TwoslashReturn tw = {code: code, nodes: [
        Node(type: NodeType.hover, start: 4, length: 5, line: 0, character: 4,
            text: "int twice(int x) @safe", signature: sig,
            tags: [["returns", "twice x"]]),
    ]};
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();
    auto registry = GrammarRegistry.fromEnvironment();
    auto cache = TsConfigCache.create(&registry, labels);
    PreviewTui t;
    t.labels = labels;
    t.names = names[];
    t.themes = themes[];
    t.cache = &cache;
    t.resize(70, 14);
    t.setDocument("x.twoslash.json", code,
        [HighlightEvent.sourceSpan(0, code.length)], PreviewModel.init,
        startPreview: true, tw);

    Grid g;
    g.resize(70, 14);
    string row(ushort y)
    {
        import std.conv : to;

        dchar[] s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme.to!(dchar[]);
        return s.to!string;
    }
    int cellOf(string r, string needle)
    {
        import std.utf : count;

        const at = r.indexOf(needle);
        return at < 0 ? -1 : cast(int) r[0 .. at].count;
    }
    Event at(PointerAction a, int x, int y)
        => Event(PointerEvent(button: PointerButton.left, action: a, pos: Point(x, y)));

    t.handle(Event(KeyEvent(key: Key.char_, ch: 'p')));
    t.paint(g);
    int chipY = -1, tagY = -1;
    foreach (ushort y; 2 .. g.rows)
    {
        if (chipY < 0 && cellOf(row(y), "nothrow") >= 0)
            chipY = y;
        if (tagY < 0 && cellOf(row(y), "@returns") >= 0)
            tagY = y;
    }
    assert(chipY > 0 && tagY > chipY, "the popup shows the chips and the tag");

    // Across the chips, from `@safe` to the end of `nothrow`.
    const from = cellOf(row(cast(ushort) chipY), "@safe");
    const to = cellOf(row(cast(ushort) chipY), "nothrow") + cast(int) "nothrow".length;
    t.handle(at(PointerAction.press, from, chipY));
    t.handle(at(PointerAction.drag, to, chipY));
    t.handle(at(PointerAction.release, to, chipY));
    assert(!t.sel.active && t.popSel.active);
    t.copySelection();
    const chips = t.takeClipboard();
    assert(chips.indexOf("@safe ") == 0 && chips.indexOf(" pure ") > 0
        && chips.indexOf("nothrow") > 0, chips);

    // A tag's `@name` and its value, as one line.
    const tx = cellOf(row(cast(ushort) tagY), "@returns");
    const te = cellOf(row(cast(ushort) tagY), "twice x") + cast(int) "twice x".length;
    t.paint(g);
    t.handle(at(PointerAction.press, tx, tagY));
    t.handle(at(PointerAction.drag, te, tagY));
    t.handle(at(PointerAction.release, te, tagY));
    t.copySelection();
    assert(t.takeClipboard() == "@returns twice x", t.takeClipboard());
}

version (unittest)
{
    import sparkles.ui.canvas : GlyphLine;
    import sparkles.ui.paragraph : ParagraphCluster, ParagraphId;
    import sparkles.ui.widget : Align;

    // A window's prose, half a cell a byte on one line, for the docs alone.
    private final class NarrowProse : Paragraphs
    {
        const(char)[][] texts;
        int tall = 1;  // its rows
        int given;     // those it was last drawn in

        const(ParagraphId)[] prepare(in WidgetTree tree) @trusted
        {
            import std.algorithm.searching : startsWith;

            auto ids = new ParagraphId[tree.nodes.length];
            texts = new const(char)[][tree.nodes.length];
            foreach (i, ref n; tree.nodes)
                if (n.kind == WidgetKind.rich && n.spans.length == 1 && n.spans[0].text.startsWith("Doubles"))
                {
                    ids[i] = ParagraphId(cast(uint) i, 1);
                    texts[i] = n.spans[0].text;
                }
            return ids;
        }
        int naturalCells(ParagraphId id) => cast(int)(texts[id.slot].length + 1) / 2;
        int rows(ParagraphId, int) => tall;
        void eachRun(ParagraphId, int, int rows, Align, scope void delegate(size_t, in GlyphLine) @safe) { given = rows; }
        void eachMark(ParagraphId, int, int, Align, size_t, size_t, size_t, scope void delegate(in GlyphLine) @safe) {}
        void eachCluster(ParagraphId id, int, int, Align, scope void delegate(in ParagraphCluster) @safe sink)
        {
            foreach (uint k; 0 .. cast(uint) texts[id.slot].length)
                sink(ParagraphCluster(0, k, k + 1, 0, k / 2f, 0.5f, 0, 1));
        }
        bool keep(ParagraphId) => true;
    }

    // A canvas that keeps where it was asked to fill in pixels.
    private struct PixelCanvas
    {
        import sparkles.shaders : vec4;
        import sparkles.ui.canvas : RecordingCanvas;

        RecordingCanvas rec;
        alias rec this;
        Rect[] filled;

        void fillPx(int x, int y, int w, int h, vec4) @safe { filled ~= Rect(x, y, w, h); }
    }
}

@("tui.twoslash.popupSelectsProseByTheLetter")
@system
unittest
{
    import cell_target : CanvasTarget;
    import sparkles.syntax : GrammarRegistry, LabelSet;
    import sparkles.twoslash.protocol : Node;
    import sparkles.test_runner.skip : skipTest;
    import std.process : environment;

    if (!environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    // In a window the docs are set in a proportional face, where a cell holds
    // more or less than a letter: a drag goes by the pointer's pixel.
    const code = "int twice(int x) => 2 * x;\n";
    TwoslashReturn tw = {code: code, nodes: [
        Node(type: NodeType.hover, start: 4, length: 5, line: 0, character: 4,
            text: "int twice(int x)", docs: "Doubles a number."),
    ]};
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();
    auto registry = GrammarRegistry.fromEnvironment();
    auto cache = TsConfigCache.create(&registry, labels);
    PreviewTui t;
    t.labels = labels;
    t.names = names[];
    t.themes = themes[];
    t.cache = &cache;
    t.resize(60, 14);
    t.setDocument("x.twoslash.json", code,
        [HighlightEvent.sourceSpan(0, code.length)], PreviewModel.init,
        startPreview: true, tw);

    PixelCanvas canvas;
    auto target = CanvasTarget!(PixelCanvas*)(&canvas, 60, 14, RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    target.cellW = 10;
    target.cellH = 20;
    auto prose = new NarrowProse;
    target.measure.paragraphs = prose;
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'p')));
    t.paint(target);
    int docs = -1;
    foreach (i, ref const f; t.popFrames)
        if (f.paragraph)
            docs = cast(int) i;
    assert(docs >= 0, "the host sets the docs");
    const box = t.popFrames[docs].rect.deflate(t.popTree.nodes[docs].padding);
    const at = Point(t.popAt.x + box.x, t.popAt.y + box.y);

    void drag(PointerAction a, float letter)
    {
        const x = letter / 2;
        t.pointerWithin = PointF(x - cast(int) x, 0.5);
        t.handle(Event(PointerEvent(button: PointerButton.left, action: a,
            pos: Point(at.x + cast(int) x, at.y))));
    }
    drag(PointerAction.press, 1.1);
    drag(PointerAction.drag, 6.8);
    drag(PointerAction.release, 6.8);
    canvas.filled = null;
    t.paint(target);
    assert(canvas.filled == [Rect(at.x * 10 + 5, at.y * 20, 30, 20)], "as wide as the letters");
    t.copySelection();
    assert(t.takeClipboard() == "oubles");

    // Taller than the pane, the docs are given the rows that show, so that
    // their last line there ends in an ellipsis.
    assert(prose.given == 1);
    prose.tall = 40;
    t.paint(target);
    assert(prose.given == t.height - t.popAt.y - t.popFrames[docs].rect.y && prose.given > 0);
}

@("tui.twoslash.noHoverUnderThePinnedGutter")
@system
unittest
{
    import sparkles.syntax : LabelSet;
    import sparkles.twoslash.protocol : Node;
    import std.array : replicate;

    // Scrolled sideways, the pinned gutter covers the document's first
    // columns: a hover token under it is not hovered there.
    const code = "const bbbb = a" ~ "Z".replicate(200) ~ "\n";
    TwoslashReturn tw = {code: code, nodes: [
        Node(type: NodeType.hover, start: 6, length: 4, line: 0,
            character: 6, text: "const bbbb: any"),
    ]};
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(40, 8);
    t.setDocument("x.twoslash.json", code,
        [HighlightEvent.sourceSpan(0, code.length)], PreviewModel.init,
        startPreview: true, tw);
    assert(t.vm.hOverflows() && t.vm.pinnedCols > 0, "precondition: a wide line, a gutter");

    int at = -1;
    foreach (x; 0 .. 40)
        if (at < 0 && t.hoverNodeAt(Point(x, t.bodyTop)))
            at = x;
    assert(at > t.padX, "precondition: the token is hovered unscrolled");

    // Its first column under the scrollbar, the scrollbar does not hover it.
    assert(!t.externalScroll, "precondition: the pane paints its scrollbar");
    t.width = at + 1;
    t.relayout();
    assert(t.contentWidth == at - t.padX, "precondition: the scrollbar covers it");
    assert(!t.hoverNodeAt(Point(at, t.bodyTop)), "the scrollbar hovers no hidden token");
    t.width = 40;
    t.relayout();

    // Its popup, cycled open, follows the token across a sideways scroll.
    Grid g;
    g.resize(40, 8);
    t.handle(Event(KeyEvent(key: Key.char_, ch: 'p')));
    t.paint(g);
    assert(t.hoverPopupRect != Rect.init, "precondition: the popup shows");
    // A pane its header fills shows no document row, nor the popup.
    t.height = 1;
    t.relayout();
    Grid flat;
    flat.resize(40, 1);
    t.popupOnScreen = false;
    t.paint(flat);
    assert(t.hoverPopupRect == Rect.init && !t.popupOnScreen, "no popup in a header-only pane");
    t.height = 8;
    t.relayout();
    t.paint(g);
    assert(t.hoverPopupRect != Rect.init, "precondition: the popup shows again");
    const x0 = t.hoverPopupRect.x;
    assert(t.vm.scrollHorizontal(1));
    t.paint(g);
    assert(t.hoverPopupRect.x == x0 - 1, "the popup moves with its token");
    // Half under the gutter, it hangs from the half that shows.
    {
        const half = (at - t.padX) - (t.vm.pinnedCols - 2);
        t.vm.scrollHorizontal(half - cast(long) t.vm.hsb.offset);
        t.paint(g);
        assert(t.hoverPopupRect.x >= t.padX + t.vm.pinnedCols, "from the shown half");
        t.vm.scrollHorizontal(1 - cast(long) t.vm.hsb.offset);
    }

    // Wholly under the gutter: its last column at the gutter's last.
    const under = (at - t.padX) - (t.vm.pinnedCols - 4);
    assert(t.vm.scrollHorizontal(under - cast(long) t.vm.hsb.offset), "precondition: it scrolls");
    assert(!t.hoverNodeAt(Point(t.padX, t.bodyTop)), "the gutter hovers no hidden token");
    t.paint(g);
    assert(t.hoverPopupRect == Rect.init, "no popup for a token under the gutter");

    // A pane the gutter fills shows none of a token straddling its edge.
    const pinned = t.vm.pinnedCols;
    t.width = pinned + 1 + t.padX;
    t.relayout();
    assert(t.contentWidth == pinned, "precondition: the gutter fills the pane");
    const want = (at - t.padX) - (pinned - 1); // the token from one column left of the edge
    t.vm.scrollHorizontal(want - cast(long) t.vm.hsb.offset);
    assert(t.vm.hsb.offset == want, "precondition: the token straddles the gutter's edge");
    Grid narrow;
    narrow.resize(cast(ushort) t.width, 8);
    t.paint(narrow);
    assert(t.hoverPopupRect == Rect.init, "no popup for a token the pane cannot show");
}

@("tui.twoslash.popupTimingRepeatsAndHiddenAnchor")
@system
unittest
{
    import sparkles.syntax : LabelSet;
    import sparkles.twoslash.protocol : Node;
    import std.algorithm.searching : canFind;
    import std.array : replicate;
    import std.string : indexOf;

    // The popup's window behaviour, held by the viewer the window runs:
    // hover intent keeps its timing where there is a frame clock (`TRG6`),
    // the repeats of the Escape that closed it are spent, and an anchor
    // scrolled out of the text draws no popup and takes no Escape.
    const code = "const b = 1;\n" ~ "int x;\n".replicate(40);
    TwoslashReturn tw = {code: code, nodes: [
        Node(type: NodeType.hover, start: 6, length: 1, line: 0,
            character: 6, text: "const b: int"),
    ]};
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(60, 14);
    t.setDocument("x.twoslash.json", code,
        [HighlightEvent.sourceSpan(0, code.length)], PreviewModel.init,
        startPreview: true, tw);
    Grid g;
    g.resize(60, 14);
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    bool popupShown()
    {
        t.paint(g);
        foreach (y; 0 .. g.rows)
            if (row(cast(ushort) y).canFind("const b: int"))
                return true;
        return false;
    }
    t.paint(g);
    const tokenAt = Point(cast(int) row(1).indexOf("b ="), 1);
    assert(tokenAt.x > 0, row(1));

    // A window: hover is served and the frame clock keeps the warm-up.
    t.inputCapabilities(cellPointer, frameClock: true);
    assert(!t.hoverTrigger.timing.collapsed);
    assert(!t.tickHover(1000));
    t.handle(Event(PointerEvent(action: PointerAction.move, pos: tokenAt)));
    assert(!popupShown, "warming: not on screen yet");
    assert(t.hoverWakeAfter <= 300, "the host is asked to wake for the warm-up");
    assert(t.tickHover(1000 + 300), "the warm-up passed");
    assert(popupShown);

    // The token's stroke fades in from there (`TRG13`): transparent when it
    // shows, half way at 150 ms, whole at 300, with the host asked for
    // frames until it is — the tick it ends on repaints too.
    assert(t.hotStrokeAlpha == 0);
    assert(t.hoverWakeAfter == 16, "a fading stroke wants frames");
    assert(t.tickHover(1000 + 450));
    assert(t.hotStrokeAlpha > 0x70 && t.hotStrokeAlpha < 0x90);
    assert(t.tickHover(1000 + 600), "the tick the fade ends on repaints");
    assert(t.hotStrokeAlpha == 0xFF);
    assert(!t.tickHover(1000 + 616), "and then nothing changes");
    assert(t.hoverWakeAfter > 16);

    // Escape closes it; held, its repeats are spent rather than read as a
    // second Escape; the release ends the hold.
    const esc = KeyEvent(Key.escape);
    assert(t.takesDismiss(esc));
    assert(t.handle(Event(esc)));
    assert(!popupShown);
    const held = KeyEvent(key: Key.escape, action: KeyAction.repeat);
    assert(t.takesDismiss(held) && t.handle(Event(held)));
    t.handle(Event(KeyEvent(key: Key.escape, action: KeyAction.release)));
    assert(!t.takesDismiss(held));

    // `p` opens it; scrolled away from its anchor it draws nothing and
    // takes no Escape, and scrolled back it shows again.
    t.handle(Event(KeyEvent(Key.char_, 'p')));
    assert(popupShown);
    t.vm.scrollTo(20);
    assert(!popupShown, "its anchor is out of the text");
    assert(!t.takesDismiss(esc));
    t.vm.scrollTo(0);
    assert(popupShown, "scrolled back");
}

@("tui.wheel.horizontalNotchesAndShiftScrollSideways")
@system unittest
{
    import sparkles.syntax : ColAlign, LabelSet, MdBlock,
        MdBlockKind, MdDoc, MdInline, MdInlineKind, Span;
    import sparkles.input.events : Mods, WheelEvent;

    // The terminal has decoded horizontal wheel since SGR-1006 went in
    // (buttons 66/67 → `dx`); the viewer's handler dropped it on the floor.
    // A wide unbreakable PARAGRAPH, repeated until the page is also tall, so
    // the two axes can be told apart. Not a fence (its body scrolls its own
    // viewport, `COD`) and not a table (it self-clips too, `TBL7`).
    string line;
    foreach (_; 0 .. 60)
        line ~= "a";
    foreach (_; 0 .. 60)
        line ~= "b";
    string src;
    foreach (_; 0 .. 20)
        src ~= line ~ "\n";
    MdBlock[] paras;
    foreach (li; 0 .. 20)
        paras ~= MdBlock(kind: MdBlockKind.paragraph, span: Span(li * 121, li * 121 + 120),
            inlines: [MdInline(kind: MdInlineKind.text, span: Span(li * 121, li * 121 + 120))]);
    auto doc = MdDoc(MdBlock(kind: MdBlockKind.document, children: paras),
        src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 8;
    t.relayout();

    // In preview mode, markdown documents suppress document-level horizontal scroll:
    t.setDocument("wide.md", src, null, PreviewModel(present: true, doc: doc),
        startPreview: true);
    assert(!t.vm.hOverflows(), "markdown preview suppresses horizontal scroll");

    // In raw mode, overflowing lines report horizontal overflow and allow wheel scroll:
    t.setDocument("wide.txt", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        startPreview: false);
    assert(t.vm.hOverflows(), "precondition: the content overflows in raw view");

    assert(t.handle(Event(WheelEvent(dx: 6))));
    assert(t.vm.hsb.offset == 6, "a sideways notch scrolls sideways");
    assert(t.handle(Event(WheelEvent(dx: -6))));
    assert(t.vm.hsb.offset == 0);

    // Shift + a vertical notch does the same — the convention every browser
    // answers to, and the one a phone can actually produce.
    const before = t.vm.top;
    assert(t.handle(Event(WheelEvent(dy: 4, mods: Mods(shift: true)))));
    assert(t.vm.hsb.offset == 4, "shift redirects the wheel sideways");
    assert(t.vm.top == before, "and must not also scroll down");

    // Without the modifier it still scrolls vertically, as it always did.
    assert(t.handle(Event(WheelEvent(dy: 2))));
    assert(t.vm.hsb.offset == 4 && t.vm.top != before);
}

version (HueDmdFmt)
@("tui.formatRuler.paintHoverDrag")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;

    import sparkles.syntax : LabelSet;

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 80;
    t.height = 10;
    t.relayout();
    enum src = "int  a;\nint  b;\n";
    t.setDocument("t.d", src, [HighlightEvent.sourceSpan(0, src.length)],
        PreviewModel.init, startPreview: false, TwoslashReturn.init, "d");

    // Toggle on, pin a width inside the pane, wait for the buffer to apply.
    assert(formatPreviewToggle(t.vm) is null);
    formatSession(t.vm).requestWidth(t.vm, 60);
    foreach (_; 0 .. 2500)
    {
        formatPreviewPump(t.vm);
        if (formatSession(t.vm).flow.shownCol == 60)
            break;
        Thread.sleep(2.msecs);
    }
    assert(t.vm.source == "int a;\nint b;\n");

    // RUL1: the ruler column paints — `│` in a blank cell at doc column 60,
    // which is pane cell 61 behind the left pad.
    Grid g;
    g.resize(80, 10);
    t.paint(g);
    assert(g[61, 1].grapheme == "│", "no ruler glyph at the width column");
    {
        // A pane the header fills has no body for the ruler to cross.
        const tall = t.height;
        t.height = 1;
        t.relayout();
        Grid one;
        one.resize(80, 1);
        t.paint(one);
        // A bare pane has no header: its one row is body, and the ruler
        // crosses it there, at row 0.
        t.bareChrome = true;
        t.relayout();
        Grid bare;
        bare.resize(80, 1);
        t.paint(bare);
        const bareX = t.originX + t.padX + formatPreviewRulerCol(t.vm);
        assert(bare[cast(ushort) bareX, 0].grapheme == "│", "the ruler on a bare pane's one row");
        t.bareChrome = false;
        t.height = tall;
        t.relayout();
    }
    {
        // Scrolled sideways so the ruler's column lies under the pinned
        // gutter: the gutter keeps its cells, and the ruler shows nowhere.
        const ruler = formatPreviewRulerCol(t.vm);
        assert(t.vm.pinnedCols > 0, "precondition: a gutter to pin");
        t.vm.contentCols = 400;
        assert(t.vm.scrollHorizontal(ruler), "precondition: it scrolls");
        Grid pan;
        pan.resize(80, 10);
        t.paint(pan);
        foreach (y; 1 .. 10)
            assert(pan[cast(ushort)(t.originX + t.padX), cast(ushort) y].grapheme != "│",
                "no ruler in the gutter");
        // Nor is it hovered or grabbed there.
        const gutterCell = Point(t.originX + t.padX, 2);
        t.handle(Event(PointerEvent(button: PointerButton.none, action: PointerAction.move,
            pos: gutterCell)));
        assert(!t.rulerHovering, "no hover over the gutter");
        t.handle(Event(PointerEvent(button: PointerButton.left, action: PointerAction.press,
            pos: gutterCell)));
        assert(!formatPreviewRulerDragging(t.vm), "no grab over the gutter");
        t.handle(Event(PointerEvent(button: PointerButton.left, action: PointerAction.release,
            pos: gutterCell)));
        // Scrolled so the ruler's column lands on the scrollbar's, past the
        // document's right edge: not painted there, so not hovered there.
        {
            const wide = t.width;
            t.width = ruler / 2; // narrower than the ruler's column
            t.relayout();
            const edge = t.contentWidth;
            t.vm.contentCols = 400;
            t.vm.scrollHorizontal(ruler - edge - cast(long) t.vm.hsb.offset);
            assert(t.vm.hsb.offset == ruler - edge, "precondition: the ruler at the edge");
            t.handle(Event(PointerEvent(button: PointerButton.none, action: PointerAction.move,
                pos: Point(t.originX + t.padX + edge, 2))));
            assert(!t.rulerHovering, "no ruler over the scrollbar");
            t.width = wide;
            t.relayout();
            t.vm.contentCols = 400;
            t.vm.scrollHorizontal(ruler - cast(long) t.vm.hsb.offset);
        }
        t.vm.scrollHorizontal(-ruler);
        // Unscrolled, its column on the header row is no ruler either; on
        // the body it is.
        t.handle(Event(PointerEvent(button: PointerButton.none, action: PointerAction.move,
            pos: Point(t.originX + t.padX + ruler, 0))));
        assert(!t.rulerHovering, "no hover on the header");
        t.handle(Event(PointerEvent(button: PointerButton.none, action: PointerAction.move,
            pos: Point(t.originX + t.padX + ruler, 2))));
        assert(t.rulerHovering, "on the body, the ruler");
        t.handle(Event(PointerEvent(button: PointerButton.none, action: PointerAction.move,
            pos: Point(20, 2))));
    }

    // RUL6: a bare move over the ruler arms the hover shape; off it, not.
    assert(t.handle(Event(PointerEvent(button: PointerButton.none,
        action: PointerAction.move, pos: Point(61, 2)))));
    assert(t.rulerHovering);
    t.handle(Event(PointerEvent(button: PointerButton.none,
        action: PointerAction.move, pos: Point(20, 2))));
    assert(!t.rulerHovering);

    // RUL2: press on the ruler grabs; the drag retargets through the clamp;
    // release ends the grab.
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(61, 2)))));
    assert(formatPreviewRulerDragging(t.vm));
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(51, 2)))));
    assert(formatSession(t.vm).rulerCol == 50);
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(50, 2)))));
    assert(!formatPreviewRulerDragging(t.vm));

    formatPreviewToggle(t.vm); // off restores
    assert(t.vm.source is src);
    formatSession(t.vm).service.shutdown();
}

@("tui.dsv.headerClickSortsAndFilterPromptApplies")
@system unittest
{
    import sparkles.doc_view.dsv_view : adaptDsv, DsvCopy, DsvFlags;
    import sparkles.input : Mods;
    import sparkles.syntax : LabelSet;

    const src = "name,qty\nb,2\na,3\nc,1\n";
    auto adapted = adaptDsv(src, "csv", DsvFlags());
    PreviewModel pm = { present: true, doc: adapted.doc,
        tableExtras: adapted.extras };

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.relayout();
    t.setDocument("browse.csv", adapted.text, null, pm, startPreview: true);
    t.dsvCopy = DsvCopy.of(src, adapted.info);

    uint sorted = uint.max;
    bool appended;
    t.onDsvSort = (uint col, bool append) { sorted = col; appended = append; };
    string applied;
    t.onDsvFilterApply = (string q) { applied = q; };

    // The header row is document line 1 (line 0 is the top border): screen
    // y = 2 with the header bar on y 0. The qty header sits right of the
    // gutter + name columns.
    const hx = t.headerCellX("qty");
    assert(hx >= 0, "qty header cell not found in the keyed rects");
    assert(t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(hx, 2)))));
    assert(sorted == 1, "the qty header click should report data column 1");
    assert(!appended);

    // Shift+click appends as the next key (`DSS1`).
    t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(hx, 2),
        mods: Mods(shift: true))));
    assert(appended);

    // A body-cell press falls through to selection, never a sort.
    sorted = uint.max;
    t.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(hx, 4))));
    assert(sorted == uint.max);

    // `/` over the grid opens the filter prompt (hasDsvGrid routes it);
    // typing + Enter reports the applied query.
    assert(t.handle(Event(KeyEvent(key: Key.char_, ch: '/'))));
    assert(t.inputActive, "the filter prompt should own the keyboard");
    foreach (ch; "qty:>1")
        t.handle(Event(KeyEvent(key: Key.char_, ch: ch)));
    t.handle(Event(KeyEvent(key: Key.enter)));
    assert(applied == "qty:>1");
    assert(!t.inputActive);
}

version (unittest)
{
    import sparkles.input : Mods;

    // A left press, drag or release at pane cell (x, y), with `mods`.
    private Event leftAt(PointerAction a, int x, int y, Mods mods = Mods.init) @safe pure nothrow @nogc
        => Event(PointerEvent(button: PointerButton.left, action: a,
            pos: Point(x, y), mods: mods));
}

@("tui.selection.dragSelectsCharacters")
@system unittest
{
    import sparkles.syntax : HighlightEvent, LabelSet;

    // `SEL1`: a drag selects the source bytes between its ends, not whole
    // lines, and only those are tinted and copied.
    const src = "alpha beta gamma\nsecond line\n";
    HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.title = "doc.txt";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 6;
    t.relayout();

    // The text starts one column in (the pad), on row 1 under the header:
    // `b` of "beta" is at x 7, the space after it at x 11.
    t.handle(leftAt(PointerAction.press, 7, 1));
    t.handle(leftAt(PointerAction.drag, 11, 1));
    t.handle(leftAt(PointerAction.release, 11, 1));
    assert(t.vm.source[t.sel.selMin .. t.sel.selMax] == "beta",
        t.vm.source[t.sel.selMin .. t.sel.selMax]);

    Grid g;
    g.resize(40, 6);
    t.paint(g);
    const plain = g[cast(ushort) 1, cast(ushort) 1].style.bg;
    assert(g[cast(ushort) 7, cast(ushort) 1].style.bg != plain, "the selected cells are tinted");
    assert(g[cast(ushort) 10, cast(ushort) 1].style.bg != plain);
    assert(g[cast(ushort) 11, cast(ushort) 1].style.bg == plain, "and only those");
    assert(g[cast(ushort) 1, cast(ushort) 2].style.bg == plain, "the next line is not");

    // Backwards, across a line break, it is the same kind of range.
    t.handle(leftAt(PointerAction.press, 3, 2));
    t.handle(leftAt(PointerAction.drag, 13, 1));
    assert(t.vm.source[t.sel.selMin .. t.sel.selMax] == "amma\nse",
        t.vm.source[t.sel.selMin .. t.sel.selMax]);

    assert(t.runCommand(Command.copySelection));
    assert(t.takeClipboard == "amma\nse");
    assert(!t.sel.active, "a copy clears the selection");
}

@("tui.selection.aDragInATableSelectsItsCells")
@system unittest
{
    import sparkles.doc_view.dsv_view : adaptDsv, DsvCopy, DsvFlags;
    import sparkles.syntax : LabelSet;

    // `TBL1`: a drag that starts on a table cell selects in the grid: within
    // one cell its characters, across cells a rectangle of whole cells,
    // which Shift widens to whole rows.
    const src = "name,qty\nbanana,2\napple,3\ncherry,1\n";
    auto adapted = adaptDsv(src, "csv", DsvFlags());
    PreviewModel pm = { present: true, doc: adapted.doc,
        tableExtras: adapted.extras };
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.relayout();
    t.setDocument("fruit.csv", adapted.text, null, pm, startPreview: true);
    t.dsvCopy = DsvCopy.of(src, adapted.info);

    // The screen row of the first body cell whose text is `text`.
    int rowOf(string text)
    {
        foreach (ref const mc; t.vm.cellList)
            if (t.vm.source[mc.span.start .. mc.span.end] == text)
                foreach (ref const span; t.vm.spansOf(mc.span.start, mc.span.end))
                    return 1 + span.cells.y - cast(int) t.top;
        assert(0, text);
    }
    const nameX = t.headerCellX("name"), qtyX = t.headerCellX("qty");
    assert(nameX >= 0 && qtyX >= 0);
    const yBanana = rowOf("banana"), yApple = rowOf("apple");

    // Within "banana": its first three characters. `headerCellX` is the
    // cell's first column, its padding; the text starts one further in.
    t.handle(leftAt(PointerAction.press, nameX + 1, yBanana));
    t.handle(leftAt(PointerAction.drag, nameX + 4, yBanana));
    assert(t.sel.regime == Regime.table);
    assert(t.runCommand(Command.copySelection));
    assert(t.takeClipboard == "ban");

    // From "banana" to apple's quantity: the four cells between.
    t.handle(leftAt(PointerAction.press, nameX, yBanana));
    t.handle(leftAt(PointerAction.drag, qtyX, yApple));
    assert(t.runCommand(Command.copySelection));
    const rect = t.takeClipboard.idup;
    assert(rect == "banana\t2\napple\t3", rect);

    // Shift snaps one cell's drag to its whole row.
    t.handle(leftAt(PointerAction.press, nameX, yApple));
    t.handle(leftAt(PointerAction.drag, nameX + 1, yApple, Mods(shift: true)));
    assert(t.runCommand(Command.copySelection));
    const row = t.takeClipboard.idup;
    assert(row == "apple\t3", row);
}

@("tui.scroll.aWindowGlidesAndATerminalSteps")
@system unittest
{
    import cell_target : CanvasTarget;
    import sparkles.base.term_color : RgbColor;
    import sparkles.input.capability : InputCapabilities;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.ui.canvas : OpKind, RecordingCanvas;
    import sparkles.ui.tokens : TargetCapabilities;
    import std.conv : text;

    // `SCV14`: on a target that paints between rows a notch glides — mid-way
    // the document is a fraction past `top` and painted shifted by it — and
    // comes to rest on a whole row; on a terminal the same notch steps at once.
    string src;
    foreach (i; 0 .. 200)
        src ~= text("line ", i, "\n");
    PreviewTui make()
    {
        static immutable(Theme)[1] themes = [builtinDark];
        static immutable string[1] names = ["dark"];
        PreviewTui t;
        t.title = "lines.txt";
        t.source = src;
        t.events = [HighlightEvent.sourceSpan(0, src.length)];
        t.labels = LabelSet.standard();
        t.names = names[];
        t.themes = themes[];
        t.width = 40;
        t.height = 12;
        t.relayout();
        return t;
    }
    const notch = Event(WheelEvent(dy: 3, pos: Point(5, 5)));

    auto window = make();
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    window.adoptTarget(pixels, InputCapabilities.init);
    window.handle(notch);
    assert(window.tickScroll(0.05f), "mid-glide it wants frames");
    assert(window.docFrac > 0, "between rows");
    RecordingCanvas rec;
    auto target = CanvasTarget!(RecordingCanvas*)(&rec, 40, 12,
        RgbColor(200, 200, 200), RgbColor(10, 10, 10));
    window.paint(target);
    bool shifted;
    foreach (ref op; rec.ops)
        shifted = shifted || op.kind == OpKind.pushShift;
    assert(shifted, "painted a fraction up");
    foreach (_; 0 .. 60)
        cast(void) window.tickScroll(1.0f / 60);
    assert(window.top == 3 && window.docFrac == 0, text(window.top, " ", window.docFrac));

    auto terminal = make();
    terminal.adoptTarget(TargetCapabilities.init, InputCapabilities.init);
    terminal.handle(notch);
    assert(terminal.top == 3 && terminal.docFrac == 0, "a terminal steps at once");
    assert(!terminal.tickScroll(1.0f / 60));

    // A precise trackpad moves the window's document by its fraction, not
    // by whole notches, and coasts on once the fingers lift.
    auto pad = make();
    pad.adoptTarget(pixels, InputCapabilities.init);
    pad.handle(Event(WheelEvent(precise: true, begins: true, fdy: 0.25f, pos: Point(5, 5))));
    assert(pad.top == 0 && pad.docFrac == 0.25f, text(pad.top, " ", pad.docFrac));
    foreach (_; 0 .. 5)
        pad.handle(Event(WheelEvent(precise: true, fdy: 0.5f, pos: Point(5, 5))));
    pad.handle(Event(WheelEvent(precise: true, ends: true, pos: Point(5, 5))));
    const lifted = pad.top + pad.docFrac;
    assert(pad.tickScroll(1.0f / 60) && pad.top + pad.docFrac > lifted, "it coasts on");

    // On a terminal the same fingers move whole rows once they cover one.
    auto cells = make();
    cells.adoptTarget(TargetCapabilities.init, InputCapabilities.init);
    foreach (_; 0 .. 3)
        cells.handle(Event(WheelEvent(precise: true, fdy: 0.5f, pos: Point(5, 5))));
    assert(cells.top == 1 && cells.docFrac == 0, text(cells.top));
}

@("tui.selection.aDragStartsAnywhereInTheCodeView")
@system unittest
{
    import sparkles.syntax : HighlightEvent, LabelSet;
    import std.string : indexOf;

    // `SEL12` in the code view: past a line's end, in the line numbers and
    // below the last line, a press starts a selection at the nearest
    // boundary, as it does in the rendered document.
    const src = "alpha beta\nxy\ngamma delta\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.title = "lines.txt";
    t.source = src;
    t.events = [HighlightEvent.sourceSpan(0, src.length)];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 12;
    t.relayout();
    Grid g;
    g.resize(40, 12);
    t.paint(g);
    Point at(string needle)
    {
        import std.conv : to;

        foreach (y; 0 .. g.rows)
        {
            dchar[] s;
            foreach (x; 0 .. g.cols)
                s ~= g[cast(ushort) x, cast(ushort) y].grapheme.to!(dchar[]);
            const r = s.to!string;
            const i = r.indexOf(needle);
            if (i >= 0)
                return Point(cast(int) i, y);
        }
        assert(0, needle);
    }
    string dragged(Point from, Point to)
    {
        t.handle(leftAt(PointerAction.press, from.x, from.y));
        t.handle(leftAt(PointerAction.drag, to.x, to.y));
        t.handle(leftAt(PointerAction.release, to.x, to.y));
        return t.sel.active ? t.vm.source[t.sel.selMin .. t.sel.selMax].idup : null;
    }
    const alpha = at("alpha"), be = at("xy"), gamma = at("gamma");
    assert(be.y == alpha.y + 1 && gamma.y == be.y + 1);

    // Past "xy"'s end, on to inside "gamma".
    assert(dragged(Point(be.x + 20, be.y), Point(gamma.x + 3, gamma.y)) == "\ngam",
        dragged(Point(be.x + 20, be.y), Point(gamma.x + 3, gamma.y)));
    // From the line numbers, into the line.
    if (alpha.x > 0)
        assert(dragged(Point(0, alpha.y), Point(alpha.x + 5, alpha.y)) == "alpha",
            dragged(Point(0, alpha.y), Point(alpha.x + 5, alpha.y)));
    // From below the last line, up into it.
    assert(dragged(Point(gamma.x, gamma.y + 4), Point(gamma.x + 6, gamma.y)).length,
        "a drag from below the end selects");
}

@("tui.selection.splitDiffPanesAreDomains")
@system unittest
{
    import sparkles.diff : diffText;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.doc_view.diff_view : DiffLayout;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import std.string : indexOf;

    // `SEL9`: each pane of a split diff is a selection domain of its own. A
    // press anywhere in a pane starts a selection in it (`SEL12`), a drag
    // that strays into the other pane stays in its own, and a copy takes
    // that pane's text alone.
    enum before = "keep\nalpha one\ngone\nshared\n", after = "keep\nalpha two\nshared\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    auto dd = diffText(before, after, "f.txt", "f.txt");
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(120, 20);
    t.setDocument("diff", "", [HighlightEvent.sourceSpan(0, 0)], PreviewModel.init,
        startPreview: true, TwoslashReturn.init, "diff", dd,
        [DiffSides("", before, after)], buildDiffSession(dd));
    t.relayout();
    assert(t.vm.diffToggleLayout() && t.vm.diffLayout == DiffLayout.split);
    t.relayout();

    Grid g;
    g.resize(120, 20);
    t.paint(g);
    string row(int y)
    {
        import std.conv : to;

        dchar[] s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, cast(ushort) y].grapheme.to!(dchar[]);
        return s.to!string;
    }
    // The screen cell of `needle`'s first character at or right of `minX`.
    Point at(string needle, int minX = 0)
    {
        import std.utf : count;

        foreach (y; 0 .. g.rows)
        {
            const r = row(y);
            foreach (i; 0 .. r.length)
            {
                const j = r[i .. $].indexOf(needle);
                if (j < 0)
                    break;
                const x = cast(int) r[0 .. i + j].count;
                if (x >= minX)
                    return Point(x, y);
                i += j;
            }
        }
        assert(0, needle);
    }
    string dragged(Point from, Point to)
    {
        t.handle(leftAt(PointerAction.press, from.x, from.y));
        t.handle(leftAt(PointerAction.drag, to.x, to.y));
        t.handle(leftAt(PointerAction.release, to.x, to.y));
        return t.sel.active ? t.vm.selectedText(t.sel.selMin, t.sel.selMax).idup : null;
    }

    const oldAlpha = at("alpha one"), newAlpha = at("alpha two");
    const newKeep = at("keep", 60), newShared = at("shared", 60), oldShared = at("shared");
    const gone = at("gone");
    assert(oldAlpha.x < 60 && newAlpha.x >= 60 && oldShared.x < 60, "two panes");

    const oldBg = g[cast(ushort)(oldAlpha.x + 2), cast(ushort) oldAlpha.y].style.bg;
    const newBg = g[cast(ushort)(newAlpha.x + 2), cast(ushort) newAlpha.y].style.bg;
    // From "alpha one" into the new pane: the old pane's line, and only it.
    assert(dragged(oldAlpha, Point(newAlpha.x + 5, newAlpha.y)) == "alpha one",
        dragged(oldAlpha, Point(newAlpha.x + 5, newAlpha.y)));
    t.paint(g);
    assert(g[cast(ushort)(oldAlpha.x + 2), cast(ushort) oldAlpha.y].style.bg != oldBg,
        "the old pane's text is tinted");
    assert(g[cast(ushort)(newAlpha.x + 2), cast(ushort) newAlpha.y].style.bg == newBg,
        "the new pane's is not");
    assert(t.runCommand(Command.copySelection));
    assert(t.takeClipboard() == "alpha one", "a copy takes the old pane's text");

    // From past the new "keep"'s end, back across into the old pane: the new
    // pane's text down to where the pointer's row starts in it.
    assert(dragged(Point(newKeep.x + 20, newKeep.y), Point(oldShared.x + 3, oldShared.y))
        == "\nalpha two\n",
        dragged(Point(newKeep.x + 20, newKeep.y), Point(oldShared.x + 3, oldShared.y)));

    // Beside the old pane's "gone", where the new pane has no line: the press
    // is the new pane's, at the end of its line above.
    assert(dragged(Point(newAlpha.x + 30, gone.y), Point(newShared.x + 3, newShared.y))
        == "\nsha", dragged(Point(newAlpha.x + 30, gone.y), Point(newShared.x + 3, newShared.y)));

    // The pointer over either pane is over text (`INP29`).
    t.pointerAt(Point(newAlpha.x + 30, gone.y));
    assert(t.pointerAffordance == Affordance.text);
    t.pointerAt(Point(oldAlpha.x + 1, oldAlpha.y));
    assert(t.pointerAffordance == Affordance.text);

    // Unified, the one column is one domain: a drag reads in its order.
    assert(t.vm.diffToggleLayout() && t.vm.diffLayout == DiffLayout.unified);
    t.relayout();
    t.paint(g);
    const one = at("alpha one"), two = at("alpha two");
    assert(dragged(one, Point(two.x + 9, two.y)) == "alpha one\ngone\nalpha two",
        dragged(one, Point(two.x + 9, two.y)));
}

@("tui.selection.aDragStartsAnywhereInTheView")
@system unittest
{
    import sparkles.syntax : extractMarkdown, GrammarRegistry, LabelSet;
    import sparkles.test_runner.skip : skipTest;
    import std.string : indexOf;

    // `SEL12`: a press anywhere in the document starts a selection, not only
    // one on text — on the blank row between blocks, past a heading's end,
    // in a table cell beside its text — anchored at the nearest boundary in
    // reading order, so a drag from there to a letter selects what lies
    // between.
    auto registry = GrammarRegistry.fromEnvironment();
    if (registry.grammar("markdown").hasError)
        skipTest("no Markdown grammar: $SPARKLES_TS_GRAMMAR_PATH is unset");
    const src = "# Title\n\nFirst paragraph.\n\nSecond one.\n\n"
        ~ "| name | n |\n| ---- | - |\n| long cell text | x |\n";
    auto doc = extractMarkdown(registry, src);
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 50;
    t.height = 24;
    t.relayout();
    t.setDocument("doc.md", src, null, PreviewModel(present: true, doc: doc),
        startPreview: true);

    Grid g;
    g.resize(50, 24);
    t.paint(g);
    string row(int y)
    {
        import std.conv : to;

        dchar[] s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, cast(ushort) y].grapheme.to!(dchar[]);
        return s.to!string;
    }
    // The screen cell of `needle`'s first character.
    Point at(string needle)
    {
        import std.utf : count;

        foreach (y; 0 .. g.rows)
        {
            const r = row(y);
            const i = r.indexOf(needle);
            if (i >= 0)
                return Point(cast(int) r[0 .. i].count, y);
        }
        assert(0, needle);
    }
    string dragged(Point from, Point to)
    {
        t.handle(leftAt(PointerAction.press, from.x, from.y));
        t.handle(leftAt(PointerAction.drag, to.x, to.y));
        t.handle(leftAt(PointerAction.release, to.x, to.y));
        return t.sel.active ? t.vm.source[t.sel.selMin .. t.sel.selMax].idup : null;
    }

    const first = at("First"), second = at("Second"), title = at("Title");
    assert(second.y > first.y + 1, "a blank row between the paragraphs");

    // From the blank row between them, to the end of "Second".
    const blank = Point(first.x + 3, first.y + 1);
    const tail = Point(second.x + 6, second.y);
    assert(dragged(blank, tail) == "\n\nSecond", dragged(blank, tail));

    // From past the heading's end, back into it.
    const pastTitle = Point(title.x + 20, title.y);
    assert(dragged(pastTitle, Point(title.x + 2, title.y)) == "tle",
        dragged(pastTitle, Point(title.x + 2, title.y)));

    // From the blank margin left of a paragraph, to inside it.
    assert(dragged(Point(0, first.y), Point(first.x + 5, first.y)) == "First",
        dragged(Point(0, first.y), Point(first.x + 5, first.y)));

    // In the table: from beside "x" in its cell, still a selection.
    const cellRow = at("long cell text");
    Point x = cellRow;
    {
        import std.utf : count;

        const r = row(cellRow.y);
        const from = r.indexOf("text") + 4;
        const i = r[from .. $].indexOf("x");
        assert(i >= 0, r);
        x.x = cast(int) r[0 .. from + i].count;
    }
    t.handle(leftAt(PointerAction.press, x.x + 2, x.y));
    t.handle(leftAt(PointerAction.drag, x.x - 4, x.y));
    assert(t.sel.active, "a drag from a cell's empty part selects");

    // Below the document's last line, too.
    const below = Point(first.x, x.y + 3);
    assert(dragged(below, x).length, "a drag from below the end selects");
}

// ── the resize contract (`NAV5`/`NAV6`, issue #299) ──────────────────────────

@("tui.resize.keepsTheFirstLineInPlace")
@system unittest
{
    import sparkles.syntax : HighlightEvent, LabelSet;

    // The end-to-end shape of issue #299 through the pane that owns the
    // terminal's geometry: narrowing re-wraps, and the row the reader was on
    // must still be the row the reader is on.
    static immutable src =
        "alpha beta gamma delta epsilon zeta eta theta iota kappa\n"
        ~ "second line\n"
        ~ "third line that is also quite long and will certainly wrap\n"
        ~ "fourth\nfifth\nsixth\nseventh\neighth\nninth\ntenth\n";
    static HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.title = "doc.d";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 70;
    t.height = 8;
    t.relayout();

    t.vm.scrollTo(4);
    const anchor = t.vm.rows[4].srcStart;
    assert(anchor != size_t.max);

    t.width = 30; // a narrower terminal: the long lines wrap
    t.relayout();
    assert(t.vm.rows[cast(size_t) t.top].srcStart == anchor,
        "narrowing the terminal moved the first visible line");

    t.width = 70; // …and back
    t.relayout();
    assert(t.vm.rows[cast(size_t) t.top].srcStart == anchor);
}

@("tui.resize.aTallerTerminalRevealsMoreBelow")
@system unittest
{
    import sparkles.syntax : HighlightEvent, LabelSet;

    // Growing the window must only change how much of the file is visible
    // AFTER the first line — never which line that is.
    static immutable src = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n";
    static HighlightEvent[1] ev = [HighlightEvent.sourceSpan(0, src.length)];
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.title = "doc.d";
    t.source = src;
    t.events = ev[];
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 6;
    t.relayout();

    t.handle(Event(KeyEvent(key: Key.end))); // Shift-G / End: to the bottom
    const parked = t.top;
    assert(parked > 0);

    t.height = 20; // the whole document now fits in the pane
    t.relayout();
    assert(t.top == parked,
        "a taller terminal scrolled the document back to fill itself");
}

@("tui.gutter.pinnedChannelsSurviveHorizontalScroll")
@system
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import std.array : replicate;
    import sparkles.syntax : HighlightEvent, LabelSet;

    // The gutter lives inside the document tree, so a host that pans the whole
    // display list takes the line numbers off the left edge with the code —
    // the one thing a line-number gutter must never do. This is that case: a
    // token too long to wrap, so the document genuinely overflows sideways.
    const src = "alpha\nbeta\n" ~ "Z".replicate(200) ~ "\ndelta\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 8;
    t.relayout();
    t.setDocument("wide.d", src, [HighlightEvent.sourceSpan(0, src.length)],
        PreviewModel.init, startPreview: false);

    assert(t.vm.hOverflows(), "precondition: the long token overflows the pane");
    assert(t.vm.pinnedCols > 0, "precondition: there is chrome to pin");

    Grid g;
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }

    g.resize(40, 8);
    t.paint(g);
    assert(row(1).startsWith(" 1 "), row(1));
    assert(row(3).canFind("ZZZ"), row(3));

    // Scroll past the whole gutter and then some. The numbers stay put; the
    // code underneath them does not.
    assert(t.handle(Event(WheelEvent(dx: 12))));
    assert(t.vm.hsb.offset == 12, "the document scrolled sideways");

    g.resize(40, 8);
    t.paint(g);
    assert(row(1).startsWith(" 1 "), row(1));
    assert(row(2).startsWith(" 2 "), row(2));
    assert(row(3).startsWith(" 3 "), row(3));
    // And the chrome is chrome, not a stale copy of it: the code beside the
    // numbers is the scrolled text, so the two cameras really are separate.
    assert(row(3).canFind("ZZZ"), row(3));
    assert(!row(1).canFind("alpha"), "line 1's text scrolled out from under it");
    // A search match scrolled beneath the gutter is hidden, tint and all:
    // line 3's number cells look like line 2's.
    t.vm.search("ZZZZ");
    assert(t.vm.matchRects.length, "precondition: the long token matches");
    g.resize(40, 8);
    t.paint(g);
    foreach (x; 0 .. t.vm.pinnedCols)
        assert(g[cast(ushort) x, 3].style.bg == g[cast(ushort) x, 2].style.bg,
            "a hidden match tinted the gutter");
    t.vm.search("");

    // A pane so narrow the pinned chrome fills it: the document pass has no
    // room, so it paints nothing (an empty clip would have meant none).
    t.width = 3;
    t.relayout();
    assert(t.vm.hsb.offset > 0 && t.contentWidth <= t.vm.pinnedCols,
        "precondition: the gutter fills the pane");
    g.resize(3, 8);
    t.paint(g);
    assert(row(3).canFind("3") && !row(3).canFind("Z"), row(3));
    // On a wider target, nothing lands past the pane's own columns.
    g.resize(12, 8);
    t.paint(g);
    foreach (y; 0 .. 8)
        foreach (x; 3 .. 12)
            assert(g[cast(ushort) x, cast(ushort) y].grapheme == " ", row(cast(ushort) y));

    // A pane its header fills paints no document body below it, and no
    // horizontal bar over the header. (The vertical scrollbar in the last
    // column sizes itself apart, as on main.)
    t.width = 40;
    t.height = 1;
    t.relayout();
    g.resize(40, 4);
    t.paint(g);
    assert(!row(0).canFind("━") && !row(0).canFind("─"), row(0));
    foreach (y; 1 .. 4)
        foreach (x; 0 .. 39)
            assert(g[cast(ushort) x, cast(ushort) y].grapheme == " ", row(cast(ushort) y));
}

@("tui.search.matchesArePainted")
@system
unittest
{
    // `FND2` in the terminal. Until this landed, `tui.md`'s parity map claimed
    // matches showed "via reverse-video / tint" and the pane painted none —
    // search was jump-only.
    //
    // The document carries ONE `sourceSpan` event covering the whole file,
    // which is what every hue document has: `Document.highlight` synthesizes
    // exactly that whenever a grammar is missing or the language is plain
    // text, so this is the plain-file case and not a contrived one. It
    // matters because `buildCodeWidgets` treats a line with no styled run as
    // BLANK — one `" "` with a zero-width anchor — so a caller that passes no
    // events at all gets a document whose text is invisible and whose
    // identity channel resolves nothing. That trap is real, but it is a
    // library precondition, not this pane's behaviour.
    import sparkles.source_view.search : SearchPolicy;
    import sparkles.syntax : HighlightEvent, LabelSet;

    static immutable src = "alpha\nbeta alpha\ngamma\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    auto events = [HighlightEvent.sourceSpan(0, src.length)];

    PreviewTui t;
    t.title = "t.txt";
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(30, 10);
    t.vm.searchPolicy = SearchPolicy.init;
    t.setDocument("t.txt", src, events, PreviewModel.init, startPreview: false);
    t.relayout();

    Grid g;
    g.resize(30, 10);
    t.paint(g);
    const plain = g[cast(ushort) 1, cast(ushort) 1].style.bg;

    t.vm.search("alpha");
    assert(t.vm.matches.length == 2, "expected two matches");
    size_t rectCount;
    foreach (ref const rs; t.vm.matchRects)
        rectCount += rs.length;
    assert(rectCount == 2, "the identity channel resolved no rects");

    g.resize(30, 10);
    t.paint(g);

    // Both matches must be tinted, and the CURRENT one differently from the
    // other — a single flat highlight would pass a "something changed" check
    // while losing the only cue that says which match `n` is sitting on.
    size_t tinted;
    bool sawCurrent, sawOther;
    foreach (mi, ref const rects; t.vm.matchRects)
        foreach (ref const r; rects)
            foreach (x; r.cells.x .. r.cells.x + r.cells.width)
            {
                const bg = g[cast(ushort)(t.originX + x),
                    cast(ushort)(1 + r.cells.y - t.top)].style.bg;
                if (bg == plain)
                    continue;
                ++tinted;
                if (mi == t.vm.curMatch)
                    sawCurrent = true;
                else
                    sawOther = true;
            }
    assert(tinted > 0, "no match cell was tinted");
    assert(sawCurrent && sawOther, "the current match is not distinguished");
}

@("tui.bareChrome.paintsWithinItsGridAtEveryRow")
@system
unittest
{
    // The crash this pins: `bareChrome` moved the body's first row from 1 to
    // 0, and three tint loops kept guarding `gy < 1 || gy > rows` — written
    // when the body occupied rows 1..rows. At `bodyTop == 0` that guard
    // REJECTS the first valid row and ADMITS one past the last, so the very
    // first paint with a selection indexed the grid out of bounds.
    //
    // `hue --tui` aborted on opening the grep picker. The unit tests did not
    // catch it because none of them painted a bare pane that had a
    // selection, which is the only combination that reaches those loops.
    import sparkles.source_view.search : SearchPolicy;
    import sparkles.syntax : HighlightEvent, LabelSet;

    // Taller than the pane on purpose: the guard only misbehaves at the
    // body's edges, so a document that fits never reaches the bad row.
    static immutable src =
        "alpha\nbeta alpha\ngamma\ndelta alpha\nepsilon\nzeta alpha\n"
        ~ "eta\ntheta alpha\niota\nkappa alpha\nlambda\nmu alpha\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    auto events = [HighlightEvent.sourceSpan(0, src.length)];

    foreach (bare; [false, true])
    {
        PreviewTui t;
        t.title = "t.txt";
        t.labels = LabelSet.standard();
        t.names = names[];
        t.themes = themes[];
        t.bareChrome = bare;
        t.externalScroll = bare; // as the picker's preview is wired
        t.resize(30, 6);
        t.vm.searchPolicy = SearchPolicy.init;
        t.setDocument("t.txt", src, events, PreviewModel.init,
            startPreview: false);
        t.relayout();

        // A selection AND matches: both drive the tint loops whose guards
        // were wrong, and both are ordinary picker-preview state.
        t.vm.search("alpha");
        // Across the pane's bottom edge, which is where `gy == rows`.
        t.selectLines(0, 9);

        Grid g;
        g.resize(30, 6);
        t.paint(g); // out-of-bounds here before the fix
    }
}

@("tui.diff.editTheWorktreeSideAndSave")
@system
unittest
{
    import sparkles.diff : diffText;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.input.events : Mods;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import std.file : readText, remove, tempDir, write;
    import std.path : buildPath;

    // `DST5`: `Shift-E` opens the worktree side in the editor, keys edit it,
    // `Alt-S` saves it, and Escape closes the clean edit and reloads.
    enum before = "a\nb\nc\n", after = "a\nB\nc\n";
    const path = buildPath(tempDir, "tui-dst5.txt");
    write(path, after);
    scope (exit)
        remove(path);
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    auto dd = diffText(before, after, "tui-dst5.txt", "tui-dst5.txt");
    auto session = buildDiffSession(dd);
    session.editable = true;
    session.editRoot = tempDir;

    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(60, 20);
    t.setDocument("diff", "", [HighlightEvent.sourceSpan(0, 0)], PreviewModel.init,
        startPreview: true, TwoslashReturn.init, "diff", dd,
        [DiffSides("", before, after)], session);
    t.relayout();
    bool reloaded;
    t.onStaged = () { reloaded = true; };

    assert(t.handle(Event(KeyEvent(Key.char_, 'E', Mods(shift: true)))));
    assert(t.vm.diffEditing, t.notice);
    t.handle(Event(KeyEvent(Key.end)));
    t.handle(Event(KeyEvent(Key.char_, '!')));
    assert(t.vm.diffEdit.text == "a\nB!\nc\n");
    const ks = KeyEvent(Key.char_, 's', Mods(alt: true));
    t.handle(Event(ks));
    assert(readText(path) == "a\nB!\nc\n", t.notice);
    assert(!reloaded, "the edit is still open");
    t.handle(Event(KeyEvent(Key.escape)));
    assert(!t.vm.diffEditing && reloaded, "closing a saved edit reloads the diff");
}

@("tui.diff.commentsPersistInTheReviewRef")
@system
unittest
{
    import review_store : readReview, ReviewData;
    import sparkles.build_primitives.testing : gitAvailable, TmpGitRepo;
    import sparkles.diff : diffText;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.input.events : Mods;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.syntax.md.model : MdDoc;
    import sparkles.test_runner.skip : skipTest;

    // `DCM1`/`DCM2`/`DCM5`: `a` opens a comment on the cursor's row, `Alt-S`
    // posts it to `refs/hue/data`, `d` resolves it and `m` marks the file
    // viewed, each saved as it happens.
    if (!gitAvailable)
        return skipTest("git is not installed");
    auto repo = TmpGitRepo.create();
    repo.useTestIdentity();
    auto review = new ReviewSession;
    review.root = repo.dir;
    review.author = "me";
    review.parse = (string md) => MdDoc.init;

    enum before = "a\nb\nc\n", after = "a\nB\nc\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    auto dd = diffText(before, after, "f.txt", "f.txt");
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(60, 20);
    t.setDocument("diff", "", [HighlightEvent.sourceSpan(0, 0)], PreviewModel.init,
        startPreview: true, TwoslashReturn.init, "diff", dd,
        [DiffSides("", before, after)], buildDiffSession(dd));
    t.relayout();
    t.review = review;

    t.handle(Event(KeyEvent(Key.char_, 'a')));
    assert(t.vm.composing, t.notice);
    foreach (ch; "why?")
        t.handle(Event(KeyEvent(Key.char_, ch)));
    t.handle(Event(KeyEvent(Key.char_, 's', Mods(alt: true))));
    assert(!t.vm.composing, t.notice);
    ReviewData stored;
    assert(readReview(repo.dir, stored) is null);
    assert(stored.comments.length == 1 && stored.comments[0].body_ == "why?");
    size_t local;
    foreach (ref th; t.vm.diffSession.threads)
        local += th.localId.length != 0;
    assert(local == 1, "the comment hangs in the diff");

    t.handle(Event(KeyEvent(Key.char_, 'd')));
    assert(readReview(repo.dir, stored) is null && stored.comments[0].resolved, t.notice);
    t.handle(Event(KeyEvent(Key.char_, 'm')));
    assert(t.vm.diffSession.entries[0].viewed);
    assert(readReview(repo.dir, stored) is null && stored.viewed.length == 1);
}

@("tui.diff.suggestionAppliesToTheWorktree")
@system
unittest
{
    import sparkles.build_primitives.testing : gitAvailable, TmpGitRepo;
    import sparkles.diff : diffText;
    import sparkles.doc_view.diff_session : buildDiffSession;
    import sparkles.input.events : Mods;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.syntax.md.model : MdDoc;
    import sparkles.test_runner.skip : skipTest;
    import std.file : readText;
    import std.path : buildPath;

    // `DCM3`/`DCM4`: `Shift-A` edits the cursor's line as a suggestion,
    // `Alt-S` posts it, and `Alt-A` applies it to the working tree.
    if (!gitAvailable)
        return skipTest("git is not installed");
    enum before = "a\nb\nc\n", after = "a\nB\nc\n";
    auto repo = TmpGitRepo.create();
    repo.useTestIdentity();
    repo.writeFile("f.txt", before);
    repo.commitAll();
    repo.writeFile("f.txt", after);
    auto review = new ReviewSession;
    review.root = repo.dir;
    review.author = "me";
    review.parse = (string md) => MdDoc.init;

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    auto dd = diffText(before, after, "f.txt", "f.txt");
    auto session = buildDiffSession(dd);
    session.editable = true;
    session.editRoot = repo.dir;
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(60, 20);
    t.setDocument("diff", "", [HighlightEvent.sourceSpan(0, 0)], PreviewModel.init,
        startPreview: true, TwoslashReturn.init, "diff", dd,
        [DiffSides("", before, after)], session);
    t.relayout();
    t.review = review;
    bool reloaded;
    t.onStaged = () { reloaded = true; };

    // The cursor starts on the hunk's first change, the removed `b`; the
    // suggestion goes on the line that replaced it.
    t.handle(Event(KeyEvent(Key.char_, 'J', Mods(shift: true))));
    t.handle(Event(KeyEvent(Key.char_, 'A', Mods(shift: true))));
    assert(t.vm.composing && t.vm.composer.text == "B", t.notice);
    t.handle(Event(KeyEvent(Key.char_, '!')));
    t.handle(Event(KeyEvent(Key.char_, 's', Mods(alt: true))));
    assert(review.data.comments.length == 1 && review.data.comments[0].suggestion.text == "B!",
        t.notice);
    bool drawn;
    foreach (ref th; t.vm.diffSession.threads)
        drawn = drawn || th.hasSuggestion && th.suggestedFrom == "B" && th.suggestedTo == "B!";
    assert(drawn, "the thread carries its mini-diff");

    t.handle(Event(KeyEvent(Key.char_, 'a', Mods(alt: true))));
    assert(readText(buildPath(repo.dir, "f.txt")) == "a\nB!\nc\n", t.notice);
    assert(reloaded, "the diff is produced again");
}

@("tui.conflict.pickUndoSaveStage")
@system
unittest
{
    import sparkles.build_primitives.testing : gitAvailable, TmpGitRepo;
    import sparkles.input.events : Mods;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.test_runner.skip : skipTest;
    import std.file : readText;
    import std.path : buildPath;

    // `CFV3`/`CFV4` in the terminal: `}` moves, `t`/`b` take sides, `u`
    // undoes, `Alt-S` saves once none remain, space stages, Esc leaves.
    if (!gitAvailable)
        return skipTest("git is not installed");
    enum text = "<<<<<<< ours\na\n=======\nA\n>>>>>>> theirs\nmid\n"
        ~ "<<<<<<< ours\nb\n=======\nB\n>>>>>>> theirs\n";
    auto repo = TmpGitRepo.create();
    const path = repo.writeFile("f.txt", text);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.resize(100, 30);
    t.repoRoot = repo.dir;
    t.setDocument("f.txt", text, [HighlightEvent.sourceSpan(0, text.length)],
        PreviewModel.init, startPreview: false);
    t.vm.docPath = path;
    t.relayout();
    assert(t.vm.conflictStart() is null && t.vm.conflict.remaining == 2);

    t.handle(Event(KeyEvent(Key.char_, 't')));
    assert(t.vm.conflict.remaining == 1);
    t.handle(Event(KeyEvent(Key.char_, 'u')));
    assert(t.vm.conflict.remaining == 2, "undone");
    t.handle(Event(KeyEvent(Key.char_, 't')));
    t.handle(Event(KeyEvent(Key.char_, 's', Mods(alt: true))));
    assert(t.notice == "1 conflict remains");
    t.handle(Event(KeyEvent(Key.char_, 'b')));
    t.handle(Event(KeyEvent(Key.char_, 's', Mods(alt: true))));
    assert(readText(path) == "A\nmid\nb\nB\n", t.notice);
    t.handle(Event(KeyEvent(Key.char_, ' ')));
    assert(t.notice == "staged " ~ path, t.notice);
    t.handle(Event(KeyEvent(Key.escape)));
    assert(!t.vm.conflictOpen);
}

@("tui.handle.gotoLineAndCopyModes")
@system
unittest
{
    import sparkles.input : charEvent;
    import sparkles.syntax : LabelSet;

    // Forty plain lines, ten rows tall: the document overflows, so a jump
    // shows as a scroll.
    string src;
    foreach (i; 0 .. 40)
        src ~= "line\n";
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    PreviewTui t;
    t.title = "t.txt";
    t.source = src;
    t.labels = LabelSet.standard();
    t.names = names[];
    t.themes = themes[];
    t.width = 40;
    t.height = 10;
    t.relayout();

    // `gl` opens the window's go-to prompt; digits and Enter jump.
    foreach (ch; "gl")
        assert(t.handle(charEvent(ch)));
    assert(t.inp.mode == Mode.gotoLine, "gl opened the go-to prompt");
    foreach (ch; "21")
        assert(t.handle(charEvent(ch)));
    assert(t.handle(Event(KeyEvent(Key.enter))));
    assert(t.inp.mode == Mode.normal);
    assert(t.top > 0, "the jump scrolled to line 21");

    // Esc leaves the view where it was.
    const at = t.top;
    foreach (ch; "gl9")
        assert(t.handle(charEvent(ch)));
    assert(t.handle(Event(KeyEvent(Key.escape))));
    assert(t.inp.mode == Mode.normal && t.top == at);

    // The copy-mode toggles answer here as they do in the window.
    assert(!t.ansiCopyStrip);
    foreach (ch; " uy")
        assert(t.handle(charEvent(ch)));
    assert(t.ansiCopyStrip, "<leader>uy toggled the ANSI copy mode");
    assert(t.tableFmt == TableCopyFormat.tsv);
    assert(t.handle(charEvent('t')));
    assert(t.tableFmt == TableCopyFormat.markdown, "t cycled the table copy mode");
}
