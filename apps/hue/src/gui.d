// `hue --gui` — the window, on whichever arm draws it (`gui_surface`).
//
// A third consumer of hue's (source, events, theme) triple: instead of folding
// the highlight-event stream into ANSI escapes or HTML markup, it folds it into
// canvas operations — "styled runs as data", the GPU backend sparkles:syntax was
// designed for (docs/specs/syntax §2). A read-only, windowed, syntax-highlighted
// view with a live theme previewer, mirroring hue's terminal Previewer on the GPU.
//
// Compiled only by the windowed configurations (version(HueGui)): the default
// (`application`, the native Vulkan arm) and `raylib`; `no-gui` leaves it out.
//
// The raylib scaffolding here (FontSet, glyph fallback, the draw primitive) is a
// deliberate COPY of apps/terminal's text-rendering core, authored in the shape
// the shared sparkles:raylib-text library will own (issue #121 M5) so the
// extraction is a move, not a redesign. The pure text-layout logic lives in the
// raylib-free `sparkles.source_view.search` module.
module gui;

version (HueGui):


import core.stdc.stdarg : va_list; // for the TraceLogCallback bridge (NFR7)
import core.time : dur, Duration, MonoTime, usecs;

// The shared raylib text core (extracted in M5). Pulls raylib-d + libs
// "raylib" transitively, so it is present only in the `gui` build.

// The shared scroll-step convention: this file is a wheel PRODUCER, so it
// applies the notch multiplier itself (INP12).
import sparkles.base.term_control : PointerShape;
import sparkles.code_instrumentation : CoveragePlan;
import sparkles.input.events : Event, FocusEvent, GestureEvent, Key, KeyAction, KeyEvent,
    linesPerNotch, match, Mods, Point, PointerAction, PointerButton,
    PasteEvent, PointerEvent, WheelEvent;
import sparkles.input.frame : InputFrame, foldFrame;
import sparkles.input.gesture : PointF;
import keymap : Binding, bindingsAt, Chord, Command, commandFor, InputMode,
    KeyContext;
import dub_config_picker : dubConfigurationPick;
import picker_grep : PickerSource;
import picker_host : OwnedPicker, PickerAction, PickerHost;
import forge : ReviewDraft;
import sparkles.doc_view.conflict_view : Pick;
import staging : stageResolvedFile;
import review_store : applySuggestionAtCursor, persistFolds, postComment, refreshLocalThreads,
    resolveCommentAtCursor, ReviewSession,
    toggleViewedAtCursor;
import picker_sources : ChoiceFinder;
import picker_preview : PickerDocPane;
import picker_view : pickerGeometryFor, pickerOriginCol, pickerOriginRow,
    pickerPreviewRect;
import sparkles.input.surface : admitOntoSurface, PointerCapture;
import sparkles.ui_tui : Cell, Grid;
import lantern : defaultDelay, LanternState, ltnStep = step, ltnTick = tick,
    LtnStepKind = StepKind;
import sparkles.ui.components.lantern_view : BoxLayout, LabelArena,
    LanternStyle, Placement,
    viewLantern;
import sparkles.input.capability : InputCapabilities, mousePointer;
import sparkles.input.events : isDismiss;
import popup_trigger : twoslashTriggers, TwoslashTrigger;
import sparkles.ui.overlay.policy : revealTimeline;

// hue-specific viewport/search layout (raylib-free, so it stays testable).
import sparkles.source_view.search : Match;

// Markdown-preview model (raylib-free) and the ANSI-fence decoder.
import sparkles.doc_view.diff_session : DiffSession;
import sparkles.doc_view.diff_view : TypeOverlay;
import sparkles.doc_view.document : DiffEmphasis, DiffSides, Document;
import sparkles.doc_view.preview_model : PreviewModel, stripSgr;
import sparkles.diff.model : DiffDoc;
import sparkles.doc_view.ansi_decode : decodeAnsi;
import sparkles.doc_view.viewer_model : Dims, MdCell, MdFence, ScrollAnchorMode, ViewerModel;
import sparkles.doc_view.view_ops : emitVisibleOps;
import sparkles.doc_view.scroll_latch : LatchTarget, ScrollLatch;
import format_preview : formatPreviewActive, formatPreviewChip,
    formatPreviewCycle, formatPreviewNudge, formatPreviewPump,
    formatPreviewRulerCol, formatPreviewRulerDragging, formatPreviewRulerHits,
    formatPreviewRulerPointer, formatPreviewStart, formatPreviewToggle;

// The composable markdown view (M10): the preview is one widget tree; the

// The explorer pane (XPL2): the same tree model the TUI workspace uses.
import explorer : ExplorerTui, explorerGlyphs, explorerRowHits;
import sparkles.ui.hit_ids : HitKey, HitRegistry;
import sparkles.ui.components.tree_view : viewSlice;

// 2D table grid selection (TBL): pure region/serialize logic over grid hits.
import sparkles.ui.components.table : GridHit;
import sparkles.doc_view.table_select : TableRegion, TableCopyFormat, tableSelection, serializeTable;
import dsv_browser : DsvBrowser, PaletteRow, paletteRows, rowMaskFor;
import sparkles.doc_view.dsv_view : adaptDsv, DsvCopy, DsvInfo, DsvModel, dsvStatusNote,
    DsvWindow, modelFor,
    flagsOf, serializeGridCopy;

// Selective import avoids sparkles.syntax.Color clashing with raylib.Color:
// bare `Color` is unambiguously raylib's; the theme color type is reached only
// through StyleSpec.fg/bg (never named here).
import sparkles.syntax : HighlightEvent, LabelId, LabelSet, StyleSpec, TextAttr, UnderlineStyle,
    ResolvedTheme, RgbColor, toRgb;
import sparkles.ui.theme : Theme;
import sparkles.base.buffer : SharedBuffer;
import sparkles.base.logger : warning;
import sparkles.base.text.cstring : writeStringz;
import sparkles.base.term_color : mix;
import sparkles.base.unique : makeUnique;

import sparkles.source_view.markdown : FenceScroll, OverflowPolicy,
    TableScroll;
import sparkles.syntax.ts.injection : TsConfigCache;
import sparkles.twoslash.protocol : Completion, Node, NodeType, TwoslashReturn;
import sparkles.twoslash.overlay : withoutQuickinfoPrefix;
import sparkles.twoslash.render_widgets : abbrevRegion, viewHoverPopup;
import sparkles.twoslash.signature_layout : ExpandedRegions;

// The shared visual language: the twoslash palette is the single source for the
// error/warn/tag/highlight colors this backend used to hand-copy as literals, and
// the widget views drive the hover popup (so the GUI matches the TUI/HTML chrome).
import sparkles.ui.style : defaultTwoslashPalette, Palette, Visual,
    resolveSlot, schemeForBackground, Slot, UiTextStyle = TextStyle;
import sparkles.ui.components.chrome : actionBar, headerBar;
import sparkles.ui.components.dock : Axis, DockContainer, PaneId, RouteKind;
import sparkles.ui.geometry : Constraints, Point, Rect;
import sparkles.ui.canvas : DrawOp, fillRectOp, LineStyle, match, OpKind,
    popClipOp, popEffectOp, pushClipOp, pushEffectOp, RuleEdge, ruleOp,
    Scrollbar;
import sparkles.ui.effect : EffectRegistry;
import sparkles.ui.frame_list : FrameList;
import sparkles.ui.cmd_buffer : CmdBufferT;
import sparkles.ui.arena : FrameArena;
import sparkles.ui.layout : Frame, layout;
import sparkles.ui.components.scroll_view : ScrollExtents, ScrollPointer;
import sparkles.ui.editor.field : FieldSetup, RequestClipboard, serveClipboard;
import sparkles.ui.editor.keys : windowTarget;
import sparkles.ui.editor.soft_keyboard : KeyboardAsk, SoftKeyboard;
import sparkles.ui.state : CaptureState, hoverTargets, HoverState, HoverTarget,
    keyAt, keyTargets, KeyTarget, PressState, Axis, ScrollbarState,
    selectionRects, sourceOffsetAt, wantedPointerShape,
    SplitState, Timeline;
import sparkles.ui.display_list : buildDisplayList, buildDisplayListInto;
import sparkles.ui.widget : Builder, WidgetTree;
import sparkles.ui.interp.immediate : paint;
import sparkles.ui_app.backend : BackendPolicy;
import sparkles.ui_app.gui_options : GuiOptions, NativeOptions;
import sparkles.ui_app.host : PointerUnit, RunConfig, TouchGestures;
import sparkles.ui_app.run : run, RunOutcome;
// The arm hue draws through (`gui_surface`): the raylib window, or the
// native Vulkan host. The CRT is the same effect record on both.
import gui_surface : GuiCanvas, GuiSurface;
import sparkles.ui.crt : CrtEffect, CrtUiContext, crtUiContextOf;
version (HueGuiVulkan)
    import sparkles.ui_app.native_loop : NativeCanvas;
else
    import sparkles.ui_raylib : traceLevelTag;


// Live D types (`PRJ12`-`PRJ16`): the `twoslash-extract --serve` oracle beside
// the window. A subprocess, never a link-time dependency (`PRJ13`).
import live_types : applyTip, LiveTypesSession;

// The multi-document set the twoslash view navigates with `[`/`]` (`GNV1`), plus
// the two entry points a navigation reload needs.
import sparkles.docs.source_set : SourceEntry, SourceSet;
import gui_state;
import crt_config : applyCrtCapture, applyCrtConfig;
import project_state : dubBuildFor, mutableCopy, PackageSlot, selectDubConfiguration;
import settings : DubBuildSettings, HueConfig, PointerMode, resolveTableCopy,
    searchPolicy, TableCopyMode;
import settings_pane : ApplyMask, SettingsGeometry, settingsGeometryFor,
    SettingsResult;
import settings_store : ConfigStore, SettingsPane;
import sparkles.twoslash.ingest : loadTwoslashFile;
import sparkles.syntax.ts.highlighter : highlightInjected;


/// The window's default font size in pixels (Ctrl-±/theme cycling arrive in M3).
private enum defaultFontSize = 18;


version (HueGuiVulkan) {} else
{
/// Bridges raylib's `TraceLog` output into `sparkles.base.logger` (hue spec
/// `NFR7`). raylib hands us a printf-style format + `va_list`; we render it
/// into a stack buffer and emit through the logger at $(B trace) level, so its
/// chatter obeys hue's log level — silent under the default warning threshold
/// (`DEG1`) — instead of going straight to stderr. `extern(C) @nogc nothrow`
/// to match `TraceLogCallback`; installed before `InitWindow`.
extern (C) private void raylibTraceLog(int logLevel, const(char)* text, va_list args)
    @nogc nothrow
{
    import core.stdc.stdio : vsnprintf;
    import sparkles.base.logger : trace;

    char[1024] buf = void;
    const written = () @trusted { return vsnprintf(buf.ptr, buf.length, text, args); }();
    if (written <= 0)
        return;
    const len = written < cast(int) buf.length ? cast(size_t) written : buf.length - 1;
    const msg = () @trusted { return cast(const(char)[]) buf[0 .. len]; }();
    trace(i"raylib[$(traceLevelTag(logLevel))]: $(msg)");
}
}

/// Sane concrete fallbacks when a theme leaves the page fore-/background unset
/// (the GPU has no "terminal default" to defer to, unlike the ANSI backend).
private enum RgbColor hardFallbackFg = RgbColor(0xcd, 0xd6, 0xf4);
private enum RgbColor hardFallbackBg = RgbColor(0x1e, 0x1e, 0x2e);

/// Translucent overlays for search matches: all matches, and the current one.
/// A translucent overlay colour: RGB plus its own alpha, so the constants
/// below need no backend type (`UIA7`).
private struct Tint { RgbColor rgb; ubyte alpha; }
private enum Tint matchTint = Tint(RgbColor(255, 215, 0), 70);
private enum Tint currentMatchTint = Tint(RgbColor(255, 145, 0), 130);
/// The inspector's extent tint (TSI2) — a cool band, so it never reads as a
/// search match.
private enum Tint inspectTint = Tint(RgbColor(80, 160, 255), 70);


/// A loaded document — the pipeline's `Document` Whole itself, so the
/// navigation boundary loses nothing (content kind and diff payload ride
/// along; this transport used to drop the kind, forcing payload-presence
/// inference in the viewer).
alias LoadedDoc = Document;

/// Loads a document by path. Supplied by `app.d`, which owns the grammar registry
/// and cache, so the GUI navigates a set (`GNV1`) without duplicating that
/// pipeline — the same delegate seam `sparkles.docs.page_shell.writeGallery` uses.
alias DocLoader = LoadedDoc delegate(string path) @system;

/**
Opens the raylib window and paints the highlighted file. M1 draws the whole
file with the initially selected theme; scrolling/gutter (M2), sizing/resize
and live theme cycling (M3), and search (M4) build on top.

`names`/`themes` are the sorted, parallel built-in theme arrays; `startIdx` is
the initially selected theme. Returns a process exit code.
*/
/// Everything one GUI run is given (`P2.B4` first slice): the 39 parameters
/// as one value, so the loop-to-component migration moves a struct instead
/// of a signature. Field names are the old parameter names — the body reads
/// them through `with`.
struct GuiArgs
{
    string title;
    const(char)[] source;
    const(HighlightEvent)[] events;
    LabelSet labels;
    const(string)[] names;
    immutable(Theme)[] themes;
    size_t startIdx;
    PreviewModel preview = PreviewModel.init;
    // The window/font/theme settings, in the shared shape (`CLI`): one value
    // instead of the six fields this used to unpack them into, so `--font-dir`
    // and `--font-codepoint-map` reach the request without hue re-declaring
    // them — the desktop build was dropping both.
    GuiOptions gui;
    NativeOptions native; /// the native arm's window system and diagnostics
    bool lineNumbers = true;
    string gutter = "all";
    bool codeLineNumbers = true;
    bool ansiCopyStrip = false;          // --ansi-copy=strip (SEL7/CLI10); default raw
    TableCopyFormat tableCopy = TableCopyFormat.tsv; // --table-copy (TBL2/CLI11), resolved
    TableCopyMode tableCopyMode;         // the flag's mode, re-resolved on doc swap (DSC2)
    string dsvText;                      // DSV: the original bytes (DSC2/DSC4)
    DsvInfo dsvInfo;                     // DSV: dialect/header/chrome facts
    string dsvNote;                      // DSV: the DSK5 status readout
    OverflowPolicy codeOverflow; // --code-overflow
    int codeMaxLines = -1;               // --code-max-lines (COD6; -1 = auto)
    OverflowPolicy tableOverflow;        // --table-overflow (TBL7)
    int tableMaxLines = -1;              // --table-max-lines (TBL8; -1 = auto)
    SourceSet* set = null;               // the document set to navigate (GNV1)
    DocLoader loadDoc = null;            // loads a set entry (supplied by app.d)
    /// `DST2`/`DST5`: produces the diff on screen again after a save.
    Document delegate() @system reloadDiff = null;
    /// `DCM5`: the review state of the diff's repository, or `null`.
    ReviewSession review = null;
    TsConfigCache* tsCache = null;       // fence highlighting for the widget view
    TwoslashReturn twoslash = TwoslashReturn.init; // twoslash document payload
    string docPath = null;               // on-disk path (reveal in the tree)
    bool startInTree = false;            // a directory target opens in the tree
    string treeRoot = null;              // explorer root (default: docPath's dir)
    string docLang = null;               // canonical language (CST folds)
    string[] includeGlobs = null;        // explorer globs (XPF2)
    string[] excludeGlobs = null;        // ditto
    bool formatPreview = false;          // FMV8: start in the format preview
    int formatWidth = 0;                 // ruler column (0 = discover)
    string formatterName = null;         // preferred formatter
    ScrollAnchorMode scrollAnchor = ScrollAnchorMode.segment; // NAV5
    int treeWidth = 32;                  // explorer pane width in cells
    int tabWidth = 4;                    // tab stops in the raw view
    bool listWhitespace = false;         // vim 'list' whitespace glyphs
    bool liveTypes = true;               // live D types via the oracle (PRJ12)
    DiffDoc initialDiff = DiffDoc.init;  // diff document payload (ContentKind.diff)
    DiffSides[] initialDiffSides = null; // per-file side texts (DVM5)
    DiffSession initialDiffSession = DiffSession.init; // changed-file session (DVS4)
    CoveragePlan initialCoverage = CoveragePlan.init; // gutter overlay (COV2)
    bool initialHasCoverage = false;     // ditto
    GuiCapture capture = GuiCapture.init; // deterministic-capture hooks (CLI6)
    ConfigStore* configStore = null;     // the shared runtime config (SET*)
    size_t initialLine = 0;              // 1-based initial line (RNG4)
    size_t initialCol = 0;               // 1-based initial column (RNG4)
    size_t initialEndLine = 0;           // 1-based initial end line (RNG4)
    size_t initialEndCol = 0;            // 1-based initial end column (RNG4)
}
/// The GUI run's whole mutable state (`P2.B4` second slice): every
/// loop-carried group as one value — the fields the component will own when
/// the loop moves onto the host. The pieces are `gui_state`'s tested types;
/// this is only their aggregation.
struct GuiRunState
{
    /// The window's hit ids (`INP27`): every hit-testable control of a frame
    /// asks it for its block, the frame having begun it once.
    HitRegistry hitRegistry;
    ViewerModel vm;
    /// The document wheel's scroller for the current gesture (`SCV12`).
    ScrollLatch docLatch;
    ResizeDebounce rd;
    /// The pane-height re-fit's debounce: the preview's fences follow the
    /// height once it holds, as the wrap follows the width.
    ResizeDebounce refit;
    Panes pn;
    InputState inp;
    Flashes flash;
    HoverPopup pop;
    SelectionDrag drag;
    CopyModes cm;
}

/**
The one clipboard seam: writes go to the arm's window (`GuiSurface.clipboard`,
which on the raylib APK is the JNI bridge), reads are requests it answers.
*/
private struct ClipboardSeam
{
    GuiSurface* surface; // its window once open

    void write(scope const(char)[] text) @system => surface.clipboard(text);

    // Reads by request (`INP25`), where the arm answers one with an event:
    // the field's read becomes one host read, whose `PasteEvent`s gather
    // here until the last; the frame then serves the fields again and the
    // one still waiting pastes it (`RequestClipboard`).
    private uint forwarded;   // the field's read passed on
    private uint hostRequest; // the host read it became (0: none in flight)
    private uint issued;
    private char[] gathered;
    private bool ready;

    /// `RequestClipboard.ask`: the answer when it is in hand, else false
    /// (asking the host the first time `request` is seen). An arm that reads
    /// at once answers at once.
    bool ask(uint request, out const(char)[] text) @system
    {
        static if (__traits(hasMember, GuiSurface, "readClipboard"))
        {
            if (ready)
            {
                text = gathered;
                ready = false;
                forwarded = 0;
                return true;
            }
            if (request != forwarded)
            {
                forwarded = request;
                hostRequest = ++issued;
                gathered = null;
                surface.readClipboard(hostRequest);
            }
            return false;
        }
        else
        {
            text = surface.clipboardText();
            return true;
        }
    }

    /// Takes `p` when it is (part of) this seam's answer.
    bool take(in PasteEvent p) @system
    {
        if (p.request == 0 || p.request != hostRequest)
            return false;
        gathered ~= p.text[];
        if (p.last)
        {
            ready = true;
            hostRequest = 0;
        }
        return true;
    }

    /// An answer waits for the field that asked.
    bool answerReady() const @safe pure nothrow @nogc => ready;

    /// The frame is over: an answer no field took (its field lost the
    /// focus) is dropped rather than pasted somewhere else later.
    void settle() @safe pure nothrow @nogc
    {
        if (ready)
        {
            ready = false;
            forwarded = 0;
        }
    }
}

/// The frame's geometry (`P2.B4` third slice): every per-frame value the view
/// half computes and the paint half reads. The list is not an estimate — hoisting
/// `paintWindowFrame` out of the loop turned each captured local into an
/// "undefined identifier", so the compiler enumerated the seam exactly. This is
/// what the component's `view` phase will hand its `paint` phase (`HST13`).
/**
The document column a pane pixel names, honouring the pinned gutter.

The horizontal camera is split (see `ViewerModel.pinnedCols`), so the inverse
mapping is too: a pointer over a pinned strip addresses that strip, not the code
scrolled underneath it. Without the split a click on the line numbers of a
sideways-scrolled document resolves to whatever column the code had panned to.
*/
int contentColOf(int px, int gutterPx, int cellW, int dhx, int pinned)
    @safe pure nothrow @nogc
{
    const c = (px - gutterPx) / cellW;
    return pinned > 0 && c < pinned ? c : c + dhx;
}

@("gui.contentColOf.pinnedStripsAddressThemselves")
@safe pure nothrow @nogc
unittest
{
    // Unscrolled: the identity mapping, whatever the gutter is.
    assert(contentColOf(100, 20, 10, 0, 0) == 8);
    assert(contentColOf(100, 20, 10, 0, 5) == 8);

    // Scrolled by 12 with a 5-cell gutter: the first five columns are the
    // chrome and name themselves; the sixth onward is code, offset.
    assert(contentColOf(20, 20, 10, 12, 5) == 0);
    assert(contentColOf(60, 20, 10, 12, 5) == 4);
    assert(contentColOf(70, 20, 10, 12, 5) == 17);
}

struct FrameGeom
{
    // Cell and window metrics, from the font set and the window.
    int cellW;           // glyph cell width, pixels
    int cellH;           // ditto, height
    int screenW;         // window width, pixels
    int screenH;         // ditto, height
    int visibleRows;     // screenH / cellH
    int screenCols;      // screenW / cellW
    int screenRows;      // screenH / cellH, computed at the other end of the loop

    // The document pane, in cells and in pixels.
    int docRows;         // content rows of the document pane
    int docY0;           // pixel Y of the document's first row
    int hdrY;            // ditto for the header row above it
    int gcols;           // gutter width in cells (line numbers)
    int gutterPx;        // pixel X where document text starts
    // Pixel X of the document pane's right edge — less than screenW once the
    // inspector pane is open. Its bars, clip and tints all end here.
    int docRight;
    int rightPad;        // scrollbar gutter reserved on the right
    int dhx;             // horizontal scroll offset, cells
    // Leading columns the horizontal scroll must not move: the gutter channels,
    // which live inside the document tree and would otherwise pan off the left
    // edge with the code. Zero unless the content is actually scrolled sideways,
    // so the unscrolled case stays exactly one paint pass and one hit mapping.
    int pinned;
    size_t total;        // total document rows
    size_t topLine;      // first visible document row
    long maxTop;         // the document's last legal top

    // The explorer pane.
    int treeTopRows;     // rows above the tree body (the set header)
    int treePaneRows;    // the tree body's row count
    long treeMaxTop;     // the tree's last legal top

    // Input state the chrome renders.
    bool inputMode;      // a prompt is open (inp.mode != Mode.normal)
    KeyContext kctx;     // the binding context the lantern lists

    // The touch action bar (`IXB`), which only a touch target has (`touch`).
    // Its tree is built and hit-tested in the view half and painted in the
    // paint half, so it is per-frame data exactly like the fields above.
    bool touch;          // the target is a touchscreen: the bar is up
    WidgetTree barTree;  // the bar's widgets, already hit-tested
    Frame[] barFrames;   // ...and their layout
    int toolbarY;        // pixel Y of the bar's row
}

/// ditto
int runGui(GuiArgs guiArgs) @system
{
    with (guiArgs)
    {
    import std.stdio : stderr;
    // The run's whole mutable state (`P2.B4` second slice): one value —
    // the fields the component will own; the body reads the old local names
    // through `with`.
    GuiRunState gs;
    DsvCopy dsvCopy; // the current document's grid-copy state (DSC2/DSC4)
    DsvBrowser dsvBrowser; // the data-browser projection state (DSB)
    // `DSN7`: the open document's retained DSV model — parse, column types,
    // header names and the memoized projection. A scroll queries it.
    DsvModel dsvModel;
    bool dsvPalOpen;   // the columns palette (DSB3), modal while open
    uint dsvPalCursor; // ditto: the selected palette row
    CrtEffect crt;
    if (configStore !is null)
    {
        applyCrtConfig(crt, configStore.resolved.appearance.crt,
            configStore.resolved.appearance.pointer, capture);
    }
    else
        applyCrtCapture(crt, capture);

    // `EFX21`: the CRT is an effect on the frame's root, resolved through a
    // registry like any other rather than a pass wrapped around the frame.
    // Registered once; `CrtEffect.writeParams` updates its values every frame.
    EffectRegistry fxRegistry;
    const crtEffect = fxRegistry.register(CrtEffect.effectRecord());
    // The host's effect backend — every canvas this window paints through
    // takes it, so a scissor inside the bracket is placed in the bracket's
    // texture, not on the screen.
    PointF rawPointerPos;
    with (gs)

    {

    import std.string : toStringz;
    import std.process : environment;
    import std.conv : to, text;

    // The deterministic-capture hooks (`CLI6`): parsed by the caller from the
    // environment (`GuiCapture.fromEnv` in `main`'s path, Android path
    // anchoring included) — this frame code never reads the environment.
    const shotPath = capture.screenshotPath;
    // The ghosting discriminator: alternate the clear color every ~0.5 s and
    // skip the pane fill. If the background flashes everywhere but stale text
    // rides on vm.top, the ghost is DRAWN each frame; any region that does
    // NOT flash is not being cleared/presented.
    const flashDebug = capture.flash;
    // The delayed capture (default frame 20), so a QA harness can drive
    // synthetic input first.
    const shotFrame = capture.screenshotFrame;
    // Capture bookkeeping: when the git worker was first seen idle, when the
    // shot was taken, and how long we will wait for the former.
    int settledAt = -1;
    int shotAt = -1;
    enum shotSettleCap = 240; // ~4 s at 60 FPS
    // `--font-size` arrives in points; convert to pixels (96-DPI, 1pt = 1/72in)
    // exactly like apps/terminal so both raylib apps size a font identically —
    // the resolution, the capture's pixel override, and the clamp are all
    // `openGuiSession`'s now (`CLI5`/`CLI6`).
    const initialTop = capture.initialTop;

    // What the run asks of the host (`P2.B4`): the window and the fonts open
    // inside `run`, the frame cadence is the arm's ticker (which is the code
    // hue's own `Sched`/`pumpUntilFrame` used to be), and the pacing fallback
    // where no ring exists — Android's app seccomp blocks io_uring — is the
    // arm's too. `pointerUnit: pixels` is the one thing hue must say out loud
    // (`HST18`): its chrome is positioned to the pixel, and cell-quantised
    // positions would move every hit test in the module.
    RunConfig cfg = {
        title: "sparkles:hue — " ~ title,
        gui: gui,
        targetFps: 60,
        pointerUnit: PointerUnit.pixels,
        native: native,
        fontSizePxOverride: capture.fontSizePx,
    };
    version (HueGuiVulkan)
    {
        // Touch through the shared recogniser (`IXB8`): taps, drags as
        // scrolls, long-presses and pinches, which the touch block below
        // consumes; a long-press then drags as the left button, so the
        // selection it starts follows the finger. A desktop window has no
        // touchscreen to resolve. The raylib arm keeps the pointer emulation
        // its APK was verified with.
        cfg.touchGestures = TouchGestures.all;
        cfg.longPressDrags = true;
    }
    else
        cfg.traceSink = &raylibTraceLog;
    version (Android)
    {
        import android_glue : androidDataDir;
        import android_paths : fontsDir;

        cfg.extraFontSources = [fontsDir(androidDataDir()), "/system/fonts"];
    }

    // The window and the face set, published by the setup phase (`HST19`) the
    // moment the arm has opened them. Every downstream `window`/`fonts` use is
    // written exactly as it was; what changed is who owns the session.
    GuiSurface surface;
    ref GuiSurface window() return => surface;
    ref GuiSurface fonts() return => surface;

    // The document pipeline's Whole (PRN1 / the C1 diagnosis): one value owns
    // the document, its theme-resolved colors, widget pipeline, folding,
    // document scroll and search. Window resources and the still-separate
    // interaction groups remain here until HUE-O1 consolidates their ownership.
    vm.names = names;
    vm.themes = themes;
    vm.labels = labels;
    vm.cache = tsCache;
    // A large preview is laid out around the pane: a resize costs what the
    // pane shows, and `settleLayout` finishes the rest over later frames.
    vm.windowed = true;
    vm.decodeAnsi = (const(char)[] b) => decodeAnsi(b);
    vm.themeIdx = startIdx;
    vm.tabWidth = tabWidth < 1 ? 1 : tabWidth;
    vm.listWhitespace = listWhitespace;
    vm.codeLineNumbers = codeLineNumbers;
    vm.codeOverflow = codeOverflow;
    vm.codeMaxLines = codeMaxLines;
    if (configStore !is null)
    {
        vm.hScrollStep = configStore.resolved.scroll.hScrollStep;
        // The same case rule the workspace's viewer reads (`UIA13`). The
        // window never read it: `search.smart_case` moved one of hue's three
        // searches, and this is one of the two lines that was missing.
        vm.searchPolicy = configStore.resolved.search.searchPolicy;
    }
    vm.tableOverflow = tableOverflow;

    vm.tableMaxLines = tableMaxLines;
    vm.fenceHotGlyphs = true; // resolves the semantic bar's hot thumb color


    // The line-number column is a gutter channel inside the document's widget
    // tree (`NUM1`-`NUM3`), not a band this backend paints beside it — so the
    // backend reserves no cells for it and the tree is laid out at the full
    // pane width. `gutterPx` is now just the tree pane plus the left padding.
    int gutterCols() => 0;

    // Two structural columns contain the animated 1.5-cell rail at every font
    // size. The dock carves them before content layout, live or dormant.
    enum int scrollGutterColsV = 2;

    // Preview columns available for the vm.current window/font: the screen minus the
    // 1-cell left text padding, the scrollbar gutter on the right, and the line-
    // number gutter. Re-laying-out on change keeps wrapping correct.
    // The explorer pane (XPL2): tree left, document right — the TUI
    // workspace's model, painted through RaylibCanvas. 'e' toggles it.
    import std.path : dirName;

    pn.tree.includeGlobs = includeGlobs;
    pn.tree.excludeGlobs = excludeGlobs;
    // The pane arrangement is the toolkit's dock container (C-2a), run in
    // CELLS exactly as the terminal host runs it — the pointer is
    // converted at the boundary, which is the only difference a pixel
    // target makes here. --tree-width seeds the sidebar's extent; the
    // container's STM8 divider drag moves it.
    {
        const t = pn.dock.layout.addLeaf(treePane,
            extent: treeWidth < 12 ? 12 : treeWidth, minExtent: 12);
        const d = pn.dock.layout.addLeaf(docPane);
        const ins = pn.dock.layout.addLeaf(inspPane, extent: 40,
            minExtent: 20);
        pn.dock.layout.root = pn.dock.layout.addSplit(Axis.x,
            [t, d, ins]);
    }
    pn.treeVisible = startInTree;
    pn.treeFocused = startInTree;
    pn.inspVisible = false;

    // The container's frames, refreshed only when an input to them moves —
    // the arrangement is read many times a frame and changes rarely.
    void arrangePanes()
    {
        const cw = fonts.cellW();
        const ch = fonts.cellH();
        pn.dock.cellW = cw;
        pn.dock.cellH = ch;
        pn.dock.paintedScrollbarMinExtent = 24;
        auto tn = pn.dock.layout.nodeOf(treePane);
        pn.dock.layout.nodes[tn].maxExtent =
            (window.width / cw) / 2 < 12 ? 12 : (window.width / cw) / 2;
        // Each pane wears one header row, and the container reserves it
        // (DCK10): the content rects below already exclude it, which is
        // what lets the hit tests stop subtracting chrome by hand.
        pn.dock.layout.nodes[tn].headerExtent = 1;
        pn.dock.layout.nodes[pn.dock.layout.nodeOf(docPane)].headerExtent = 1;
        // The inspector pane draws its own header (the component's, with
        // the toggle chips), so the container reserves nothing for it.
        pn.dock.layout.nodes[pn.dock.layout.nodeOf(inspPane)]
            .headerExtent = 0;
        // The live filter's input line is the tree pane's toolbar while it
        // is open — under the header, where it reads against the pane's
        // chrome rather than against the horizontal bar — so the tree rows
        // and both bars start below it instead of being painted over.
        pn.dock.layout.nodes[tn].toolbarExtent = pn.tree.searching ? 1 : 0;
        foreach (pane; [treePane, docPane, inspPane])
        {
            auto n = pn.dock.layout.nodeOf(pane);
            pn.dock.layout.nodes[n].scrollGutterV = scrollGutterColsV;
            pn.dock.layout.nodes[n].scrollGutterH = 1;
            pn.dock.layout.nodes[n].scrollMinExtentV = 1;
            pn.dock.layout.nodes[n].scrollMinExtentH = 1;
        }
        pn.tree.scrollGutterV = 0;
        pn.tree.scrollGutterH = 0;
        pn.insp.externalScroll = true;
        // The middle pane must stay flexible: a drag on the doc|inspector
        // divider hands its BEFORE node (the document) a fixed extent — the
        // gallery's reflexCentre finding — so it re-zeroes here, on every
        // arrange.
        pn.dock.layout.nodes[pn.dock.layout.nodeOf(docPane)].extent = 0;
        // The document-set bar spans BOTH panes, so it is not a pane's
        // header: the container's area simply starts below it.
        const setRows = set !is null && !set.empty ? 1 : 0;
        pn.dock.arrange(Rect(0, setRows, window.width / cw,
            window.height / ch - setRows));
    }

    /// A pane's content rect in cells (empty when the pane is hidden) —
    /// the container's answer, not a hand-subtracted one.
    Rect paneContent(PaneId p)
    {
        foreach (ref f; pn.dock.paneFrames)
            if (f.pane == p)
                return f.rect;
        return Rect.init;
    }

    int treeCols() => pn.dock.paneExtent(treePane);
    int treeBodyCols() => paneContent(treePane).width;
    int treePx() => pn.dock.paneOrigin(docPane) * fonts.cellW();

    /// The inspector pane's width in cells (0 when hidden).
    int inspCols() => pn.inspVisible ? pn.dock.paneExtent(inspPane) : 0;

    /// The document pane's right edge in px. Everything right of it belongs
    /// to the inspector pane — including the scrollbar gutter, which is why
    /// the document's bars are laid out and hit-tested against THIS and not
    /// the window's edge (they overlapped the panel's own bar before).
    int docRightPx() => window.width - inspCols() * fonts.cellW();

    int widthCols()
    {
        const w = paneContent(docPane).width - 1;
        return w < 8 ? 8 : w;
    }

    void publishDockExtents()
    {
        pn.dock.contentExtent(treePane, pn.tree.contentCols,
            pn.tree.tv.scrollExtent());
        // `NAV6`: the extent, not the row count — a resize that pinned the
        // first line past the last full screen must not be clamped back by
        // the container the moment the offset round-trips through it.
        pn.dock.contentExtent(docPane, vm.contentCols, vm.scrollExtent());
        pn.dock.contentExtent(inspPane, pn.insp.tv.contentCols,
            pn.insp.tv.scrollExtent() + pn.insp.tv.chromeRows);
    }

    void commitDockOffsets()
    {
        publishDockExtents();
        pn.dock.scrollTo(treePane, pn.tree.hsb.offset, pn.tree.top);
        pn.dock.scrollTo(docPane, vm.hsb.offset, vm.top);
        pn.dock.scrollTo(inspPane, pn.insp.tv.hsb.offset, pn.insp.tv.top);
    }

    void applyDockOffsets()
    {
        pn.tree.top = pn.dock.offsetV(treePane);
        pn.tree.hsb = pn.tree.hsb.scrolledTo(pn.dock.offsetH(treePane));
        vm.top = pn.dock.offsetV(docPane);
        vm.hsb = vm.hsb.scrolledTo(pn.dock.offsetH(docPane));
        pn.insp.tv.top = pn.dock.offsetV(inspPane);
        pn.insp.tv.hsb = pn.insp.tv.hsb.scrolledTo(
            pn.dock.offsetH(inspPane));
    }

    // Input routing (search/goto line input, pointer capture, the per-frame
    // event fold); the match set and its rects live in `vm`.

    // Every view reflows on resize: the model lays the active widget tree
    // out to the new width (raw source rows wrap greedily; line numbers
    // derive from each row's source range).
    void relayout()
    {
        vm.relayout(widthCols());
    }

    // Ctrl-± / pinch zoom: reload every face at the new size and reflow (the
    // cell size — and thus the column count — changed).
    void bumpFontSize(int delta)
    {
        const next = fonts.size() + delta;
        if (next < 6)
            return;
        fonts.reload(next);
        relayout();
    }

    // 'e' / the toolbar: toggle the explorer pane (XPL2); focus follows.
    void toggleExplorer()
    {
        pn.treeVisible = !pn.treeVisible;
        pn.treeFocused = pn.treeVisible;
        vm.widthCols = -1;
        relayout();
    }

    // The tree→source half of the sync contract: tint the selected node's
    // extent; scroll-follow only when it is fully off-screen (INS6).
    void syncInspectorExtent()
    {
        size_t s, e;
        if (pn.inspVisible && pn.insp.selectedExtent(s, e))
        {
            vm.setInspectExtent(s, e);
            const visRows = (window.height / fonts.cellH()) - 2;
            if (!vm.inspectExtentVisible(visRows))
                vm.scrollInspectIntoView(visRows);
        }
        else
            vm.clearInspectExtent();
    }

    // <leader>vi: the tree-sitter inspector pane (TSI/INS6); focus follows.
    // Opening seeds the selection from the foldAtCursor idiom (the text
    // selection's low offset, else the top visible row) — the viewer has no
    // caret, deliberately.
    void toggleInspectorPane()
    {
        pn.inspVisible = !pn.inspVisible;
        pn.inspFocused = pn.inspVisible;
        // Sync starts one-way — tree→document — and ends with the panel: the
        // `⌕` chip is what arms the document→tree direction.
        pn.insp.pick(false);
        if (pn.inspVisible)
        {
            pn.insp.rebuild(vm);
            long off = -1;
            if (drag.regime == Regime.text && drag.selMax() > drag.selMin())
                off = drag.selMin();
            else if (vm.rows.length && vm.top >= 0
                && vm.top < cast(long) vm.rows.length
                && vm.rows[cast(size_t) vm.top].srcStart != size_t.max)
                off = cast(long) vm.rows[cast(size_t) vm.top].srcStart;
            if (off >= 0)
                pn.insp.selectAt(cast(size_t) off);
            syncInspectorExtent();
        }
        else
            vm.clearInspectExtent();
        vm.widthCols = -1;
        relayout();
    }

    // Tab / the toolbar: the view cycle (VIW) — preview → highlighted →
    // plain where a preview exists, highlighted ↔ plain where not.
    void toggleView()
    {
        vm.cycleView();
        vm.widthCols = -1; // force a reflow on next frame
        relayout();
    }

    void applyTheme(size_t i)
    {
        vm.widthCols = widthCols();
        vm.applyTheme(i);
        window.title(text(
            i"sparkles:hue — $(title) — $(names[i]) ($(i + 1)/$(names.length))"));
        // The explorer pane follows the theme too — page colors and the
        // palette its slots resolve against, not just the syntax colors.
        pn.tree.theme = vm.current;
        pn.tree.themeValue = &themes[i];
        pn.tree.pageFg = vm.pageFg;
        pn.tree.pageBg = vm.pageBg;
        if (pn.tree.root.length)
            pn.tree.rebuild();
    }


    SharedBuffer!(char, 4096) buf; // reused, NUL-terminated for raylib

    // Live D types (`PRJ12`): a `.d` file that arrived without a payload gets a
    // `twoslash-extract --dub --serve` oracle of its own. The session is per
    // open document — opening another file ends the previous one — and the
    // notice (no binary, or a child that died) is printed once per window.
    LiveTypesSession* liveSession;
    /// `DVT1`: the two oracles a diff needs — one per side of the focused
    /// file. A diff's sides are two different texts, so one session cannot
    /// answer for both.
    LiveTypesSession*[2] diffLive;
    bool liveNoticeShown;

    // The global `dub` section as it stands now, as a mutable copy. Callers
    // pass this rather than an inline `configStore is null ? init : …`
    // argument: DMD 2.112's backend segfaults on that ternary passed by value.
    DubBuildSettings globalDub()
        => configStore is null ? DubBuildSettings.init : configStore.resolved.dub.mutableCopy;

    // The dub build live types describe for `path` (`PRJ3`, `PRJ19`): the
    // global `dub` section as it stands now with the package's project-state
    // entry over it, so a settings-pane edit or a picked configuration reaches
    // the next oracle started.
    DubBuildSettings liveBuildFor(string path)
    {
        auto r = dubBuildFor(path, globalDub);
        if (r.warning.length)
            stderr.writeln("hue: project state ignored: ", r.warning);
        return r.build;
    }

    void noteLive(string why)
    {
        if (liveNoticeShown)
            return;
        liveNoticeShown = true;
        stderr.writeln("hue: live D types unavailable: ", why);
    }

    void stopDiffTypes()
    {
        foreach (ref s; diffLive)
        {
            if (s is null)
                continue;
            s.shutdown();
            s = null;
        }
    }

    void stopLive()
    {
        stopDiffTypes();
        if (liveSession is null)
            return;
        liveSession.shutdown();
        liveSession = null;
    }

    /// `DVT1`/`T0`: one analyzer per side of a two-file `.d` diff — the same
    /// scope the terminal workspace uses, against the same shared model, so
    /// the two backends cannot drift on when types appear.
    void startDiffTypes()
    {
        import std.algorithm.searching : endsWith;
        import std.file : exists, isFile;

        stopDiffTypes();
        if (!liveTypes || !vm.showPreview || vm.diffSession.empty
            || vm.diffSession.entries.length != 1)
            return;
        const paths = [vm.diffSession.entries[0].oldPath,
            vm.diffSession.entries[0].newPath];
        foreach (p; paths)
        {
            if (!p.endsWith(".d"))
                return;
            bool ok;
            try
                ok = p.exists && p.isFile;
            catch (Exception)
                ok = false;
            if (!ok)
                return;
        }
        if (vm.diffTypes.length < 1)
            vm.diffTypes.length = 1;
        foreach (i, p; paths)
        {
            string reason;
            diffLive[i] = LiveTypesSession.start(p, reason, build: liveBuildFor(p));
            if (diffLive[i] is null)
                noteLive(reason);
        }
    }

    // What the last `startLive` was asked for, so a changed dub build can
    // restart the same oracle (`LIV10`).
    string livePath;
    bool livePathHasPayload;

    // `PRJ12`: triggered by the document open, never from the render path.
    void startLive(string path, bool alreadyHasPayload)
    {
        import std.algorithm.searching : endsWith;

        stopLive();
        livePath = path;
        livePathHasPayload = alreadyHasPayload;
        if (!liveTypes || alreadyHasPayload || !path.endsWith(".d"))
            return;
        string reason;
        liveSession = LiveTypesSession.start(path, reason, build: liveBuildFor(path));
        if (liveSession is null)
            noteLive(reason);
    }

    scope (exit) stopLive();


    /// Loads the set's currently-selected document in place (`GNV1`): re-read,
    /// re-highlight, rebuild the preview model, relayout. Scroll and search reset;
    /// the theme and the view toggles persist (`GNV3`). A document that fails to
    /// load is reported and the previous one stays on screen.
    bool openPath(string path, string name, string summary)
    {
        if (loadDoc is null)
            return false;
        LoadedDoc doc;
        try
            doc = loadDoc(path);
        catch (Exception ex)
        {
            stderr.writeln("hue: ", path, ": ", ex.msg);
            return false;
        }

        vm.widthCols = widthCols();
        vm.setDocument(name, doc.dsvNote.length ? doc.dsvNote : summary,
            doc.source, doc.events, doc.preview,
            doc.twoslash, doc.lang, doc.diffDoc, doc.diffSides, doc.diffSession,
            doc.diffEmphasis, doc.coverage, doc.hasCoverage);
        vm.docPath = path; // .editorconfig discovery + {path} (format preview)
        // `DSN7`: a new document is a new model; the old one's parse and memo
        // describe bytes that are no longer open.
        // `DSN7`: adopt the pipeline's model rather than resolving a second
        // one over the same bytes.
        dsvModel = doc.dsvModel;
        dsvCopy = dsvModel !is null
            ? DsvCopy.of(dsvModel, doc.dsvInfo) : DsvCopy.of(doc.dsvText, doc.dsvInfo);
        dsvBrowser = DsvBrowser.init; // a new document starts unprojected (DSB2)
        dsvPalOpen = false;
        cm.tableFmt = resolveTableCopy(tableCopyMode, doc.dsvInfo.present);
        inp.close();
        window.title(text(i"sparkles:hue — $(name)"));
        pn.tree.reveal(path); // the explorer follows the open document (XPL3/4)
        startLive(path, vm.tw.code.length != 0);
        return true;
    }

    /// `DSB1` in the GUI: re-render the current DSV document under the
    /// browser's projection — re-adapt (no re-sniff: the resolved dialect is
    /// replayed), rebuild the preview, re-arm the copy state, and compose the
    /// `DSK5` chrome into the status bar's summary segment. Scroll and search
    /// reset; the copy format and document identity survive.
    void applyDsvBrowser(uint firstRow = uint.max)
    {
        import sparkles.doc_view.preview_model : previewOf;

        auto st = dsvCopy;
        if (!st.info.present)
            return;
        // `DSN7`: the document's model is resolved once and kept; a scroll is
        // a query against it, not a re-derivation of it.
        dsvModel = modelFor(dsvModel, st.rawText, "", flagsOf(st.info));
        auto proj = dsvBrowser.projection(st.info.columns);
        proj.rowMask = rowMaskFor(dsvModel, dsvBrowser.fuzzyParts,
            dsvBrowser.fuzzyWorkspace);
        // `DSN4`: re-materialize the window the grid is looking at.
        const gridTop = firstRow != uint.max ? firstRow
            : ((0 in vm.tableScrollAt) ? cast(uint) (*(0 in vm.tableScrollAt)).y : 0);
        const paneLines = vm.resolvedTableMaxLines();
        auto adapted = adaptDsv(dsvModel, proj,
            DsvWindow(start: gridTop,
                rows: paneLines > 0 ? cast(uint) paneLines + 8 : 0));
        auto pm = previewOf(*vm.cache, adapted.doc);
        pm.tableExtras = adapted.extras;
        auto ev = new HighlightEvent[](1);
        ev[0] = HighlightEvent.sourceSpan(0, adapted.text.length);
        const fmt = cm.tableFmt;
        const path = vm.docPath;
        const chrome = dsvBrowser.chromeNote;
        // `DSN4`: see the workspace — a scroll re-materializes, it does not
        // swap the document (which would drop the bar's drag machine).
        if (firstRow != uint.max)
            vm.remateralizeWindow(adapted.text, ev, pm);
        else
            vm.setDocument(vm.title,
                dsvStatusNote(adapted.info)
                    ~ (chrome.length ? " · " ~ chrome : ""),
                adapted.text, ev, pm, TwoslashReturn.init);
        vm.docPath = path;
        dsvCopy = DsvCopy.of(dsvModel, adapted.info, proj);
        cm.tableFmt = fmt;
    }

    /// Does this document's grid own the vertical axis? (`DSN4`)
    bool gridOwnsVertical()
        => vm.showPreview && dsvCopy.info.present
            && dsvCopy.info.windowRows != 0;

    /// Scrolls the grid by `delta` rows; false when there is no grid, so the
    /// caller falls back to the document scroll.
    bool scrollGridV(long delta)
        => gridOwnsVertical()
            && vm.scrollTableV(0, cast(int)(delta > int.max ? int.max
                : (delta < int.min ? int.min : delta)));

    /// `DSN4`: the grid's viewport may have moved this frame — by a key, a
    /// wheel notch or the bar — and the window it names then has to be
    /// re-materialized before the next paint. The GUI reconciles per frame
    /// rather than through `onWindowScroll`: its frame locals include
    /// scoped-destruction values, so the loop cannot host a closure.
    void syncGridWindow()
    {
        if (!gridOwnsVertical())
            return;
        auto cur = 0 in vm.tableScrollAt;
        const want = cur && cur.y > 0 ? cast(uint) cur.y : 0;
        if (want != dsvCopy.info.windowStart)
            applyDsvBrowser(want);
    }

    /// Jumps the grid to an absolute row (clamped); same contract.
    bool scrollGridTo(int row)
    {
        if (!gridOwnsVertical())
            return false;
        auto cur = 0 in vm.tableScrollAt;
        return vm.setTableScroll(0, cur ? cur.x : 0, row);
    }

    /// The palette's rows (`DSB3`), derived fresh from the browser + the
    /// open document's headers.
    PaletteRow[] dsvPalRows()
    {
        if (!dsvCopy.present)
            return null;
        return paletteRows(dsvBrowser, dsvCopy.headerNames,
            dsvCopy.info.columns);
    }

    // Enter/l/double-click on a tree row opens a file (or toggles a dir).
    void activateTree()
    {
        if (pn.tree.sel >= cast(long) pn.tree.rows.length)
            return;
        if (!pn.tree.activate() && pn.tree.picked.length)
        {
            import std.path : baseName;

            const path = pn.tree.picked;
            pn.tree.picked = null;
            if (openPath(path, baseName(path), ""))
                pn.treeFocused = false;
        }
    }

    // The fuzzy file picker (`<leader>ff`, `PKS1`) — heap because the host
    // is non-copyable (address-stable scheduler slots), allocated on first
    // open (a user action, under `NFR1`'s startup carve-out). Reopening
    // re-walks the corpus over the explorer's root and globs. The preview
    // pane (`picker_preview`) is a real document pane wired with the same
    // loader, themes, grammar cache and ANSI decoder as the main view.
    OwnedPicker filePicker;
    PickerDocPane* filePickerDoc;

    // The modal settings pane (`SET*`) — the same component the workspace
    // mounts, over the same shared store.
    SettingsPane settingsPane;
    bool submitArmed; // `DCM6`: a review submission waits for `y`
    bool conflictSaved; // `CFV4`: the resolved file was saved
    // Editor focus, for the soft keyboard's edges on a touch target (`EDI9`).
    SoftKeyboard fieldKeyboard;

    void openSettingsPane() @system
    {
        if (configStore is null || settingsPane.active)
            return;
        // Geometry is the frame's (it needs the live cell metrics): the
        // first frame's `ensureSettingsGeometry` sizes the rows.
        configStore.mount(settingsPane);
    }

    SettingsGeometry lastSettingsG;

    // The guide's taste settings (`CFG18`), read live so a settings-pane
    // commit applies on the very next frame.
    Duration guiLanternDelay() @system
        => configStore is null ? defaultDelay
            : configStore.resolved.lantern.enabled
                ? dur!"msecs"(configStore.resolved.lantern.delayMs)
                : Duration.max;

    Placement guiLanternPlacement() @system
        => configStore is null ? Placement.classic
            : configStore.resolved.lantern.placement;

    // The tier-2 knobs the models cache; synced at startup, after a settings
    // commit, and when the picker first exists.
    void syncConfigDerived() @system
    {
        if (configStore is null)
            return;
        vm.hScrollStep = configStore.resolved.scroll.hScrollStep;
        vm.searchPolicy = configStore.resolved.search.searchPolicy;
        applyCrtConfig(crt, configStore.resolved.appearance.crt,
            configStore.resolved.appearance.pointer, capture);
        if (!filePicker.empty)
        {
            filePicker.get.stepBudget =
                dur!"msecs"(configStore.resolved.picker.stepBudgetMs);
            filePicker.get.searchPolicy =
                configStore.resolved.search.searchPolicy;
            filePicker.get.grep.maxFileBytes =
                configStore.resolved.picker.grepMaxFileKib * 1024;
        }
        if (filePickerDoc !is null)
        {
            filePickerDoc.loadDelay =
                dur!"msecs"(configStore.resolved.picker.loadDelayMs);
            filePickerDoc.overlayDelay =
                dur!"msecs"(configStore.resolved.picker.overlayDelayMs);
        }
    }

    // The live-apply half: the window resolves a theme name into its cycle;
    // a live font reload needs the pt→px setup path and stays a next-launch
    // note in v1; a panes commit re-widths the tree dock.
    void applySettingsResult(in SettingsResult r) @system
    {
        if (r.apply & ApplyMask.theme)
        {
            const name = configStore.resolved.appearance.theme;
            bool found;
            foreach (i, n; names)
                if (n == name)
                {
                    applyTheme(i);
                    found = true;
                    break;
                }
            if (!found)
                settingsPane.status = "theme '" ~ name
                    ~ "' is not in the cycle";
        }
        if (r.apply & ApplyMask.font)
            settingsPane.status = "font changes apply at next launch";
        if (r.apply & ApplyMask.layout)
        {
            const cols = configStore.resolved.panes.tree.width;
            if (cols >= 12)
            {
                pn.dock.layout.nodes[pn.dock.layout.nodeOf(treePane)]
                    .extent = cols;
                arrangePanes();
            }
        }
        syncConfigDerived();
    }


    void openFilePicker(PickerSource source = PickerSource.files,
        ChoiceFinder choices = ChoiceFinder.init)
    {
        if (filePicker.empty)
            filePicker = makeUnique!PickerHost();
        if (filePickerDoc is null)
            filePickerDoc = new PickerDocPane;
        filePickerDoc.load = loadDoc;
        filePickerDoc.dubBuild = globalDub;
        filePickerDoc.pane.names = names;
        filePickerDoc.pane.themes = themes;
        filePickerDoc.pane.labels = labels;
        filePickerDoc.pane.vm.cache = tsCache;
        filePickerDoc.pane.vm.decodeAnsi = (const(char)[] b) => decodeAnsi(b);
        filePickerDoc.syncTheme(vm.themeIdx);
        syncConfigDerived(); // the picker knobs exist only once it does
        const pickRoot = pn.tree.root.length ? pn.tree.root : ".";
        final switch (source)
        {
        case PickerSource.files:
            filePicker.get.open(pickRoot,
                pn.tree.includeGlobs, pn.tree.excludeGlobs);
            break;
        case PickerSource.grep:
            filePicker.get.openGrep(pickRoot,
                pn.tree.includeGlobs, pn.tree.excludeGlobs);
            break;
        case PickerSource.choices:
            filePicker.get.openChoices(choices);
            break;
        }
    }

    /// `<leader>/` — the same picker over the content-search corpus (`PKS2`).
    void openGrepPicker() { openFilePicker(PickerSource.grep); }

    scope (exit) if (!filePicker.empty) filePicker.get.shutdown();
    scope (exit) if (filePickerDoc !is null) filePickerDoc.shutdown();

    /// ditto — the set's currently-selected entry (`GNV1`).
    bool loadSelected()
    {
        if (set is null || set.empty)
            return false;
        return openPath(set.current.path, set.current.name, set.current.summary);
    }

    // Center the given match in the viewport (as far as clamping allows) —
    // unfolding any region that hides it first (`FLD6`).
    void jumpToMatch(size_t i, int visibleRows)
    {
        if (vm.matches.length == 0)
            return;
        vm.curMatch = i % vm.matches.length;
        vm.revealOffset(vm.matches[vm.curMatch].start);
        vm.materializeAt(vm.matches[vm.curMatch].start);
        vm.scrollTo(vm.visualOfMatch(vm.matches[vm.curMatch]) - visibleRows / 2);
    }



    // The drain, filled by the host's `handle` (IXB7/UIA7): the arm owns the
    // one synthesizer, hue accumulates its events and the view half folds them
    // into the flags the sites below read. hue names no raylib input call, and
    // now no event source either.
    //
    // Positions arrive in PIXELS, which is the unit hue's chrome works in —
    // asked for by `RunConfig.pointerUnit` (`HST18`) rather than by the 1×1
    // cell this used to pass the synthesizer directly.
    Event[] evBuf;
    KeyEvent[] keyBuf;

    // The frame's geometry, computed by the view half and read by the paint
    // half. One value, because the two halves are now separate callbacks.
    FrameGeom geom;

    // `PTR2`/`PTR3`: with the window system drawing the pointer, input arrives
    // in SCREEN space while the UI lives in texture space, so every position
    // has to be translated — and the positions that translate to nothing (the
    // bezel the warp leaves) have to be ruled on. Both happen HERE, at the one
    // seam every consumer reads through: `rawPointerPos`, the frame fold and
    // the dock's own drain all take `evBuf`, so a translation applied per
    // consumer is three chances for them to disagree about where the mouse is.
    //
    // `geom` is the previous frame's, which is the right one: it describes the
    // image the user is actually pointing at.
    PointerCapture ptrCapture;


    bool admitEvent(in Event e, out Event admitted)
    {
        admitted = e;
        if (!crt.enabled || !crt.systemPointer || geom.screenW <= 0 || geom.screenH <= 0)
            return true;

        const w = geom.screenW, h = geom.screenH;
        Point toUi(in Point p)
        {
            const u = crt.mapPointerToUi(cast(float) p.x, cast(float) p.y, w, h);
            return Point(cast(int) u.x, cast(int) u.y);
        }
        return admitOntoSurface(ptrCapture, &toUi, e, admitted, w, h);
    }

    // Whether a frame has been painted. The post-present tail below belongs to
    // the PREVIOUS frame — the host owns the bracket, so what used to run right
    // after `endFrame` runs at the top of the next view half instead, and on
    // the first pass there is no previous frame to finish.
    bool painted;

    // The key guide's per-frame scratch, hoisted out of the loop so a panel
    // that is up every frame costs no allocation to repaint: the label arena
    // and the display-list sink are cleared and refilled, never regrown
    // (`NFR2`, via `buildDisplayListInto`).
    LabelArena ltnLabels;
    // The guide panel's operations and the arena their text lives in: reused
    // every frame, so a panel that is up costs no allocation to repaint.
    CmdBufferT!(FrameArena!(), 256) ltnOps;
    // The same, for the window chrome built op by op (the header and input
    // bars, the toast, the picker preview's cells).
    CmdBufferT!(FrameArena!(), 256) chromeOps;

    // `EFX23`: the frame's widget drawing as ONE op stream in absolute cells.
    // Every paint site whose origin is a whole cell emits into it, which
    // paints the operation at once — the order against the pixel chrome
    // below is exactly what it was — and leaves it there to be read: the
    // CRT's focus, selection, divider, hover and thumb are harvested from
    // it (`crtUiContextOf`) instead of re-derived.
    FrameList frameList;

    // The canvas every emitted operation paints through: origin 0, because
    // the operations already carry their absolute cells.
    GuiCanvas uiCanvas() => surface.canvasAt(0, 0, effects: true);

    // A paint site's origin in cells. Every widget origin in this window is
    // a whole number of cells (the tree's width, the one-cell pad, the
    // header rows); one that is not must not be silently rounded into the
    // wrong place, so it is refused loudly instead.
    static int pixelCellOffset(long px, int cell) pure nothrow @nogc
    {
        assert(px % cell == 0, "a widget origin that is not a whole cell");
        return cast(int)(px / cell);
    }

    // A paint site anchored to a window PIXEL rather than a cell — a panel
    // hung off the bottom edge of a window whose height is not a whole
    // number of cells, a toast inset from the corner. Its operations still
    // go into the frame list, so what the list says is under the pointer
    // (the CRT's hover) agrees with what is on screen: they are recorded at
    // the cell that holds the anchor, and painted through a canvas whose
    // origin carries the remaining sub-cell pixels. The list's geometry is
    // therefore off by less than a cell, and the pixels are exact.
    void emitAtPixel(in DrawOp[] ops, int px, int py)
    {
        const cw = fonts.cellW();
        const ch = fonts.cellH();
        static int floorDiv(int a, int b) pure nothrow @nogc
            => a >= 0 ? a / b : -((b - 1 - a) / b);
        const col = floorDiv(px, cw);
        const row = floorDiv(py, ch);
        auto c = surface.canvasAt(cast(float)(px - col * cw), cast(float)(py - row * ch));
        frameList.emit(c, ops, col, row);
    }

    // A modal's shade over the whole window, as an operation in the frame
    // list rather than a pixel fill beside it: what the list says is
    // visible — the CRT's hover — must agree with the eye, and nothing
    // under the shade is what the pointer is over.
    void emitModalDimmer(ref GuiCanvas c)
    {
        const cw = fonts.cellW();
        const ch = fonts.cellH();
        frameList.emit(c, fillRectOp(Rect(0, 0, (window.width + cw - 1) / cw,
            (window.height + ch - 1) / ch), Slot.inherit,
            Visual(bg: RgbColor(0, 0, 0), bgAlpha: 128, hasBg: true)));
    }

    // The picker preview's cells: the document pane paints a `Grid` (exactly
    // what the terminal shows), and this turns those cells into operations
    // in the frame list — background runs coalesced, each glyph with its real
    // bold/italic face — so the pane needs no second GUI painter, and the
    // preview's text is text the CRT's hover can find.
    void emitPaneGrid(ref GuiCanvas c, ref Grid src, int col, int row)
    {
        import sparkles.base.term_style : TextAttr, UnderlineStyle;
        import sparkles.base.buffer : UniqueBuffer;
        import sparkles.base.text.utf : decodeToken, UtfMode, UtfStatus;

        alias TColor = typeof(Cell.init.style.fg());
        static RgbColor cellColor(in TColor value, RgbColor fallback)
            @safe pure nothrow @nogc
            => value.kind == TColor.Kind.rgb ? value.rgb : fallback;

        chromeOps.reset();
        foreach (y; 0 .. src.rows)
        {
            // Coalesce equal-background runs into one fill each.
            int runStart;
            RgbColor runBg;
            bool haveRun;
            void flush(int endX)
            {
                if (haveRun)
                    chromeOps.fillRect(Rect(runStart, y, endX - runStart, 1),
                        Slot.inherit, Visual(bg: runBg, hasBg: true));
                haveRun = false;
            }

            foreach (x; 0 .. src.cols)
            {
                const cell = src[cast(ushort) x, cast(ushort) y];
                const bg = cellColor(cell.style.bg, vm.pageBg);
                if (!haveRun || bg != runBg)
                {
                    flush(x);
                    runStart = x;
                    runBg = bg;
                    haveRun = true;
                }
            }
            flush(src.cols);

            // Glyphs, coalesced into runs: a word is one operation, so the
            // text under the pointer is a word rather than a letter, and the
            // spaces between words belong to the run they sit inside. Only a
            // one-cell, one-codepoint glyph joins a run — the canvas draws a
            // run one codepoint per column — and anything else (a wide glyph,
            // a combining sequence) keeps an operation of its own.
            UniqueBuffer!(char, 256) run;
            int runX = -1;     // the run's first cell, or -1 when none is open
            int inkEnd;        // one past its last non-space cell
            size_t inkLength;  // its text up to that cell
            Visual runV;
            void flushRun()
            {
                if (runX >= 0)
                    chromeOps.textRun(Rect(runX, y, inkEnd - runX, 1),
                        run[][0 .. inkLength], Slot.inherit, runV);
                runX = -1;
                run.clear();
            }

            foreach (x; 0 .. src.cols)
            {
                const cell = src[cast(ushort) x, cast(ushort) y];
                if (cell.width == 0) // a wide glyph's continuation cell
                    continue;
                const g = cell.grapheme;
                const attrs = cell.style.attrs;
                const v = Visual(fg: cellColor(cell.style.fg, vm.pageFg),
                    styleBits: cast(ushort)(attrs.bits
                        & (TextAttr.bold.bits | TextAttr.italic.bits
                            | TextAttr.strikethrough.bits)),
                    underline: cell.style.underline);
                if (g.length == 0 || g == " ")
                {
                    // A space draws nothing unless it is underlined or
                    // struck through, and then only in its own style.
                    const plain = !(runV.styleBits & TextAttr.strikethrough.bits)
                        && runV.underline == UnderlineStyle.none;
                    if (runX >= 0 && (plain || v == runV))
                        run ~= ' ';
                    else
                        flushRun();
                    continue;
                }
                bool singleScalar;
                if (cell.width == 1)
                {
                    const decoded = decodeToken(g, UtfMode.strict);
                    singleScalar = decoded.result.status == UtfStatus.ok
                        && decoded.result.consumed == g.length;
                }
                if (!singleScalar)
                {
                    flushRun();
                    chromeOps.textRun(Rect(x, y, cell.width, 1), g,
                        Slot.inherit, v);
                    continue;
                }
                if (runX < 0 || v != runV)
                {
                    flushRun();
                    runX = x;
                    runV = v;
                }
                run ~= g;
                inkEnd = x + 1;
                inkLength = run.length;
            }
            flushRun();
        }
        frameList.emit(c, chromeOps[], col, row);
    }

    // Pointer capture (STM11, closing IXR6's GUI half). Every draggable
    // affordance takes an id and asks `inp.capture.available(id)` — "free, or
    // already mine" — in place of the allow-list of negations it used to
    // carry (`!split.dragging && !docSb.dragging && !treeVSb.dragging && …`),
    // which every NEW affordance had to be added to inside every OTHER
    // affordance's condition. The Android toolbar became a fourth owner of
    // one screen row and that list did not grow with it.
    //
    // These are the WITHIN-pane affordances. Pane- and chrome-level
    // ownership (which pane the pointer is in, the divider between them)
    // is the container's own capture — the same two levels the terminal
    // host has, where a pane's grabs live inside its `handle`.
    enum size_t capSelection = 1, capFenceSb = 2, capFormatRuler = 3;

    pop.forceHover = capture.forceHover;

    // Mouse selection has two regimes (a drag stays in the one it starts in, TBL4):
    //  • text  (SEL): a source byte range [drag.selMin, drag.selMax). Prose/code map a click
    //    char-precisely; an ANSI body line selects its whole fence-body span (SEL6).
    //  • table (TBL): a 2D grid selection inside one table, resolved from anchor +
    //    head cells (from the table map) under Shift/Alt.

    cm = CopyModes(ansiStrip: ansiCopyStrip, tableFmt: tableCopy);
    dsvCopy = DsvCopy.of(dsvText, dsvInfo);

    // The text-regime selection as a source range [drag.selMin, drag.selMax) — the union of
    // the anchor and head spans (a char point is a zero-width span).

    // The one clipboard seam (`ClipboardSeam`), on the heap so the fields'
    // clipboard can hold its methods without closing over this frame.
    auto clipSeam = new ClipboardSeam(&surface);
    void copyToClipboard(scope const(char)[] text) => clipSeam.write(text);

    // The fields' clipboard (`EDY5`): copies go through the seam; reads are
    // requests the seam passes to the window and answers when the window
    // does (`INP25`), where the arm can read it at all: one that only
    // writes (the raylib APK's bridge) leaves a field no paste chord
    // (`EDI5`). The fields take the window key table (`EDK1`).
    RequestClipboard!(void delegate(scope const(char)[]) @system,
        bool delegate(uint, out const(char)[]) @system) fieldClip;
    fieldClip.write = &clipSeam.write;
    static if (GuiSurface.clipboardReadable)
        fieldClip.ask = &clipSeam.ask;
    const fieldSetup = FieldSetup.of(windowTarget, fieldClip);
    inp.setup = fieldSetup;
    pn.tree.tv.filterSetup = fieldSetup;

    void showToast(string msg, bool success = false)
    {
        flash.copyModeMsg = msg;
        flash.toastSuccess = success;
        flash.toast = Timeline.triggered(toastCfg);
    }

    /// `DST5`: writes the edited file, saying how it went.
    void saveDiffEdit() @system
    {
        const failure = vm.diffEditSave();
        showToast(failure is null ? "saved " ~ vm.diffEdit.newPath : failure, failure is null);
    }

    /// `CFV4`: writes the resolved file, saying how it went.
    void saveConflict() @system
    {
        const failure = vm.conflictSave();
        conflictSaved = failure is null;
        showToast(failure is null ? "saved " ~ vm.conflict.path : failure, failure is null);
    }

    // Where an accepted dub configuration is recorded; set while the choices
    // picker is open for one (`LIV10`).
    PackageSlot dubPickSlot;

    // `<leader>cc` — the dub configuration picker (`LIV10`); see the TUI
    // host's `openDubConfigPicker`, which this mirrors.
    void openDubConfigPicker()
    {
        auto pick = dubConfigurationPick(vm.docPath, globalDub);
        if (pick.hasError)
        {
            showToast(pick.error);
            return;
        }
        dubPickSlot = pick.value.slot;
        openFilePicker(PickerSource.choices, pick.value.rows);
    }

    // Records the accepted configuration and restarts the oracles that
    // describe the focused document with it.
    void applyDubConfiguration(string config)
    {
        const slot = dubPickSlot;
        dubPickSlot = PackageSlot.init;
        auto wrote = selectDubConfiguration(slot, config);
        if (wrote.hasError)
        {
            showToast("dub configuration not saved: " ~ wrote.error);
            return;
        }
        showToast("dub configuration: " ~ (config.length ? config : "default"), success: true);
        if (!livePath.length)
            return;
        const hadDiff = diffLive[0] !is null || diffLive[1] !is null;
        startLive(livePath, livePathHasPayload);
        if (hadDiff)
            startDiffTypes();
    }

    // Copy the current selection: a text range → `vm.source[min..max]`
    // (SGR-stripped when `cm.ansiStrip`); a table region → TSV / markdown cells
    // (SEL7/TBL2). Always slices `vm.source` — the DISPLAYED document — not
    // the `source` parameter hue launched with: after navigating a set or
    // opening a file from the explorer the two differ, and the selection/
    // fence offsets belong to the current document.
    void copySelection()
    {
        if (drag.regime == Regime.text && drag.selMax() > drag.selMin()
            && drag.selMax() <= vm.source.length)
        {
            auto txt = vm.source[cast(size_t) drag.selMin() .. cast(size_t) drag.selMax()];
            copyToClipboard(cm.ansiStrip ? stripSgr(txt) : txt);
            showToast("Copied to clipboard", success: true);
        }
        else if (drag.regime == Regime.table && drag.selTable >= 0)
        {
            // Cell content = its raw source slice (through the cell spans the
            // document walk collected — the same identity the tint uses).
            const dims = vm.tableDims(drag.selTable);
            const reg = tableSelection(drag.tblAnchor, drag.tblHead, drag.tblShift, drag.tblAlt,
                dims.rows, dims.cols);
            const(char)[] cellText(size_t r, size_t c)
            {
                foreach (ref const mc; vm.cellList)
                    if (mc.table == drag.selTable && mc.row == r && mc.col == c
                        && mc.span.end <= vm.source.length)
                        return vm.source[mc.span.start .. mc.span.end];
                return "";
            }
            const txt = serializeGridCopy(dsvCopy, reg, dims.rows, dims.cols,
                &cellText, cm.tableFmt);
            if (txt.length)
            {
                copyToClipboard(txt);
                showToast("Copied to clipboard", success: true);
            }
        }
    }

    // 'z': toggle the innermost fold at the text selection (else the top
    // visible row) — the model owns the region choice and the rebuild.
    void foldAtCursor(ViewerModel.FoldOp op)
    {
        long off = -1;
        if (drag.regime == Regime.text && drag.selMax() > drag.selMin())
            off = drag.selMin();
        else if (vm.rows.length)
        {
            const t0 = cast(size_t)(vm.top >= 0
                && vm.top < cast(long) vm.rows.length ? vm.top : 0);
            if (vm.rows[t0].srcStart != size_t.max)
                off = cast(long) vm.rows[t0].srcStart;
        }
        vm.foldAt(off, op);
    }

    // A pane's header bar through the SHARED chrome component (the same
    // headerBar + Slot.chromeFocused + bold title the TUI paints): built
    // fresh per frame, painted at pixel (x, y) spanning widthCols cells.
    void drawChromeBar(int x, int y, int widthCols_, string title_,
        string center, string trailing, bool focused)
    {
        import sparkles.ui.geometry : SizeSpec;
        import sparkles.ui.widget : Builder, Widget, WidgetKind;

        auto b = Builder();
        const name = b.add(Widget(kind: WidgetKind.text, text: title_,
            slot: focused ? Slot.chromeAccent : Slot.gutter,
            textStyle: UiTextStyle(bold: focused)));
        uint[] mid;
        if (center.length)
            mid ~= b.add(Widget(kind: WidgetKind.text, text: center,
                slot: Slot.gutter));
        uint[] tail;
        if (trailing.length)
            tail ~= b.add(Widget(kind: WidgetKind.text, text: trailing,
                slot: Slot.gutter));
        const bar = headerBar(b, [name], mid, tail, focused);
        Widget colW = Widget(kind: WidgetKind.column, children: [bar],
            width: SizeSpec.fixed(widthCols_));
        auto wt = b.finish(b.add(colW));
        auto ops = buildDisplayList(wt, layout(wt),
            themes[vm.themeIdx].effectivePalette, vm.pageFg, vm.pageBg);
        auto c = uiCanvas();
        frameList.emit(c, ops, pixelCellOffset(x, fonts.cellW()), pixelCellOffset(y, fonts.cellH()));
    }


    int frame = 0;
    // What this target's input actually offers (IXB10/TGT5), as the arm
    // declares it once its window is open (`setupPhase`): components ask the
    // capability, not the platform, so a hover-driven affordance degrades by
    // declaration instead of by a `version (Android)` at every site.
    InputCapabilities caps = mousePointer;
    // A touchscreen: no pointer rests anywhere, so hue puts up the action bar,
    // reads taps and long-presses for clicks, and asks for the soft keyboard.
    bool touchTarget() => !caps.hover;

    // Touch interaction: the arm's events carry what `sparkles:input`'s
    // recogniser (IXB8) resolved — taps, drag-scrolls, long-presses and
    // pinches — and hue only consumes the result. A mouse target is
    // untouched: the helpers below are the only seam.
    bool touchTap, touchLongPress;
    float touchPinch = 0;
    // This frame's press went to the type popup: the press that dismisses a
    // pinned popup is spent on it, so no pane under it acts on it (`DSM5`).
    bool pressSpent;
    // As the frame began, before its keys ran: a modal owned the pointer;
    // a type popup was on screen.
    bool pointerModal, popupWasOnScreen;
    // The Back that closed a popup is still held: its repeats are spent.
    bool backHeldByPopup;
    // The pixel row below the document's last text row, this frame.
    int popupDocBottom = int.max;
    // The last pointer event left the window: no token is under it.
    bool pointerOut;

    // A tap is the touch spelling of a click; a long-press starts a
    // selection (drag-extends via the existing machinery).
    //
    // KNOWN LIMITATION: a tap resolves on RELEASE, so the scrollbar thumb
    // drags never engage on touch — `isDragging` is set and cleared in the
    // same frame, because the release is reported then too. A tap in the
    // track still jumps the viewport via the track-click branch. Fixing it
    // needs a press-down seam distinct from "a tap happened", which is what
    // the shared scrollbar component (IXB1) will provide; adding a second
    // ad-hoc one here is what the component exists to stop.
    // Neither a press the popup spent nor one an open modal owns (`pointerModal`)
    // reaches the frame-level readers.
    bool clickPressed() => !pressSpent && !pointerModal
        && (touchTarget ? touchTap : inp.fin.leftPressed);
    bool selectStartPressed() => !pressSpent && !pointerModal
        && (touchTarget ? touchLongPress : inp.fin.leftPressed);

    // The popup's token belongs to one twoslash document: another one (the
    // explorer opened a file, `]` stepped to the next) means its anchor is
    // gone (`DSM8`). Checked before every use of the node index.
    void syncPopupDoc()
    {
        if (vm.tw.code.ptr !is pop.doc.ptr || vm.tw.code.length != pop.doc.length)
        {
            pop.trig.anchorGone();
            pop.hotNode = 0;
            pop.havePopup = false;
        }
        pop.doc = vm.tw.code;
    }

    // The twoslash hover node under pixel `mp` (+1; 0 = none): pointer →
    // byte (the identity channel) → hover node.
    size_t twoslashNodeAt(in PointF mp, int gutterPx, int cellW, int cellH,
        int dhx, int pinned, int docY0)
    {
        size_t over = 0;
        // The gutter, the header above the first row, and the scrollbar
        // gutter past the text's right clip edge hold no token.
        // The right edge in whole cells, as the renderer clips the text.
        const textRight = gutterPx
            + (docRightPx() - scrollGutterColsV * cellW - gutterPx) / cellW * cellW;
        if (mp.x < gutterPx || mp.y < docY0 || mp.x >= textRight
            || mp.y >= popupDocBottom)
            return 0;
        const off = sourceOffsetAt(vm.tree, vm.frames,
            Point(contentColOf(cast(int) mp.x, gutterPx, cellW, dhx, pinned),
                cast(int)(vm.top + cast(long)((mp.y - docY0) / cellH))));
        if (off >= 0)
            foreach (ni, ref const n; vm.tw.nodes)
                if (n.type == NodeType.hover && off >= cast(long) n.start
                    && off < cast(long)(n.start + n.length))
                    over = ni + 1;
        return over;
    }

    // Whether the type popup can be on screen: only the twoslash preview
    // shows it, so a popup pinned there and hidden by another view neither
    // takes a press nor answers Back.
    bool popupShowing() => vm.showPreview && vm.tw.code.length && tsCache !is null;
    // Whether a popup was actually drawn last frame: what Back and Escape
    // close. A pinned token whose tip is still pending draws nothing.
    bool popupOnScreen() => popupShowing() && pop.havePopup;
    // Whether the popup routes the pointer this frame: modal settings and
    // the picker own it first, and a touch long-press starts a selection.
    bool popupTakesPointer() => popupShowing() && !settingsPane.active
        && !(!filePicker.empty && filePicker.get.state.active)
        && !(touchTarget && inp.fin.longPress);

    // The twoslash node under the window pixel `at`, with the document's
    // current geometry: what the event drain and the bar's look-ahead share.
    size_t popupNodeAt(in PointF at, int docY0)
    {
        const cw = fonts.cellW(), ch = fonts.cellH();
        const dhx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        return twoslashNodeAt(at, treePx() + cw + gutterCols() * cw, cw, ch,
            dhx, dhx > 0 ? vm.pinnedCols : 0, docY0);
    }

    // The type popup's pass over the frame's drain, ahead of every other
    // pointer reader — the bar, the dock, the frame-level click readers —
    // at each event's own position. Where the popup was pinned, the press
    // that dismisses it is spent on it (`DSM5`): `evSpent` marks it for the
    // dock's drain to skip, `pressSpent` keeps the frame-level readers off
    // it when it was the drain's last press, and the answer says whether the
    // last press on the bar (at or below `barTop`) was spent. Releases
    // complete the outside press (`DSM4`).
    bool[] evSpent;
    bool popupRouted; // whether this frame's pass routed the pointer
    // A left press the modal guard dropped, or an open modal took, is still
    // held: once no modal is open, its drags reach nothing beneath.
    bool modalPressDropped;
    bool routePopupPointer(int docY0, int barTop)
    {
        pressSpent = false;
        pointerModal = settingsPane.active
            || (!filePicker.empty && filePicker.get.state.active);
        popupWasOnScreen = popupOnScreen();
        evSpent.length = evBuf.length;
        evSpent[] = false;
        syncPopupDoc();
        popupRouted = popupTakesPointer();
        if (!popupRouted)
        {
            foreach (e; evBuf)
                e.match!((in PointerEvent p) { pointerOut = p.action == PointerAction.leave; },
                    (_) {});
            return false;
        }
        bool barSpent;
        foreach (i, e; evBuf)
            e.match!((in PointerEvent p) {
                // The pointer left the window: nothing is hovered (`DSM7`).
                pointerOut = p.action == PointerAction.leave;
                if (p.button != PointerButton.left)
                    return;
                const at = PointF(p.pos.x, p.pos.y);
                const onBar = p.pos.y >= barTop;
                // The bar paints over a popup's foot: there it is the bar.
                const onPop = !onBar && pop.onPopup(at);
                const node = onBar ? 0 : popupNodeAt(at, docY0);
                if (p.action == PointerAction.press)
                {
                    // A popup scrolled out of the window still closes, but
                    // spends nothing the reader could not see it take.
                    const s = pop.trig.pressed(node, onPop) && popupWasOnScreen;
                    evSpent[i] = s;
                    pressSpent = s;
                    if (onBar)
                        barSpent = s;
                }
                else if (p.action == PointerAction.release)
                    pop.trig.released(node, onPop);
            }, (_) {});
        return barSpent;
    }

    // The bottom toolbar's product policy: which segments exist and what
    // they do. The geometry, the hit test and the press contract are the
    // toolkit's `actionBar` + `PressState` (IXB9), so nothing here knows
    // where a segment sits.
    enum toolbarSegments = 5;

    // What this bar's hit block is asked for under (`INP27`): segment `i`
    // is the block's `i`-th id, and an activation decodes back through it.
    enum toolbarHitKey = HitKey("hue.toolbar");

    // The press in flight over the bar, across frames: a press arms a
    // segment, a release over the SAME segment activates it (STM10).
    PressState toolbarPress;

    // The last segment is context-sensitive: with a live selection there
    // is otherwise NO touch route to copy it (a long-press-drag creates a
    // selection, and Ctrl-C is the only caller of copySelection), which
    // made the spec's "Copy … works" true only with a keyboard attached.
    bool hasSelection() =>
        (drag.regime == Regime.text && drag.selMax() > drag.selMin()) ||
        (drag.regime == Regime.table && drag.selTable >= 0);

    string[toolbarSegments] toolbarLabels() => [
        "◀ thm", "thm ▶", "view", "tree", hasSelection() ? "copy" : "ln №",
    ];

    // The frame's paint half (`P2.B4`): everything inside the window bracket —
    // the `HST13` seam the component's paint phase will absorb. It sits outside
    // the loop on purpose: a closure over the loop body would have hidden its
    // inputs, and lifting it made the compiler name every one of them. What is
    // left captured is run-scoped (the window, the fonts, `gs`), which is
    // exactly the split between the component's fields and its per-frame value.
    void paintWindowFrame(in FrameGeom geom)
    {
        with (geom)
        {
        // The chrome fills below go through the backend adapter, not raylib
        // (UIA7). Pixel-space because hue's chrome is pixel-positioned — a
        // 1 px divider, a `cellH - 1` band — and quantising to cells would
        // move it. Chrome that can become a widget should (UIA2); this is the
        // seam for what has not yet.
        auto chrome = surface.canvasAt();
        // Every emitted operation paints through this one (see `frameList`).
        auto ui = uiCanvas();

        static int barInt(long value) pure nothrow @nogc
            => value < int.min ? int.min
                : value > int.max ? int.max : cast(int) value;
        static ubyte barPercent(float value) pure nothrow @nogc
            => value <= 0 ? 0 : value >= 100 ? 100 : cast(ubyte) value;
        void drawBar(in Rect rect, RuleEdge edge, long content, long viewport,
            long offset, float expand, bool trackLit, in RgbColor trackColor,
            in RgbColor thumbColor, dchar trackGlyph = '│',
            dchar thumbGlyph = '█', Slot slot = Slot.inherit)
        {
            frameList.emit(ui, DrawOp(Scrollbar(
                rect: rect,
                content: barInt(content),
                viewport: barInt(viewport),
                offset: barInt(offset),
                fg: thumbColor,
                trackColor: trackColor,
                trackLit: trackLit,
                expandPercent: barPercent(expand),
                edge: edge,
                trackGlyph: trackGlyph,
                thumbGlyph: thumbGlyph,
                slot: slot,
            )));
        }
        // GL scissor state is global; a scissor leaked from any earlier path
        // (or left over across the buffer swap) would CLIP the clear below —
        // exactly the "documents ghost over each other" failure. Start every
        // frame from a clean state so the clear always covers the window.
        window.resetClip();
        frameList.reset();

        // `EFX21`: the CRT brackets the frame's ROOT — one more effect in the
        // op stream, over every cell of the window (the partial cell at the
        // edge included; the canvas sizes the bracket to the surface).
        const crtOn = crt.enabled;
        if (crtOn)
            frameList.emit(ui, pushEffectOp(Rect(0, 0,
                (screenW + cellW - 1) / cellW, (screenH + cellH - 1) / cellH),
                crtEffect));

        if (flashDebug)
            window.clear((frame / 30) % 2 == 0
                ? RgbColor(70, 20, 20) : RgbColor(20, 20, 70));
        else
        {
            window.clear(vm.pageBg);
            // Panes own their background: an explicit fill over the document
            // region every frame, so its pixels never depend on the clear
            // alone (the tree pane and header fill their own rects).
            chrome.fillPixels(treePx(), 0, screenW - treePx(), screenH, vm.pageBg);
        }

        // The document pane, as one named region (`EFX23`): its header, its
        // content passes and its tints, focused exactly when its header says.
        const docFocused = !pn.treeFocused || !pn.treeVisible;
        frameList.beginGroup(focused: docFocused);

        // The document pane's header — the SHARED chrome (headerBar +
        // Slot.chromeFocused + bold title), same look as the TUI's.
        {
            import std.conv : text;

            const fchip = formatPreviewChip(vm);
            drawChromeBar(treePx(), hdrY, (docRight - treePx()) / cellW,
                vm.title,
                text(names[vm.themeIdx], " · ",
                    fchip.length ? fchip
                    // A DSV grid's mode segment is the `DSK5` readout (plus
                    // the browser chrome once projected) — carried on the
                    // summary — rather than the generic "preview".
                    : vm.showPreview && dsvCopy.present && vm.summary.length
                    ? vm.summary
                    : vm.showPreview ? "preview"
                    : vm.plainSyntax ? "plain" : "raw"),
                text(vm.top + 1, "/", total),
                focused: docFocused);
        }

        // The one painter: the active tree's precomputed ops through the
        // raylib canvas, offset by the scroll position and culled to the
        // viewport rows (raylib clips px; the cull skips dead draw calls).
        //
        // Two passes when the content is scrolled sideways past a pinned
        // gutter (`pinned`), because the chrome is inside the document tree
        // and panning the whole list would carry the line numbers off the
        // left edge with the code. The clips do the partitioning — the chrome
        // pass sees only `[0, pinned)` and the document pass only what starts
        // at `pinned`, so neither needs to know which ops are whose. With no
        // horizontal scroll `pinned` is 0 and this is the single pass it was.
        void paintOps(int originPx, in Rect clip)
        {
            const dx = pixelCellOffset(originPx, cellW);
            const dy = pixelCellOffset(docY0, cellH) - cast(int) vm.top;
            frameList.emit(ui, pushClipOp(clip), dx, dy);
            // The culling and the in-document bars' animation are the
            // library's, shared with every embedded pane (`UIA14`).
            emitVisibleOps(vm, docRows, (ref DrawOp op) {
                frameList.emit(ui, op, dx, dy);
            });
            frameList.emit(ui, popClipOp());
        }
        {
            // The pane's base clip: content (an unwrappable code line inside
            // a fence, a wide table) never bleeds past the pane or under the
            // header — the same rule the tree pane follows.
            const visCols = (docRight - rightPad - gutterPx) / cellW;
            if (pinned > 0)
                paintOps(gutterPx, Rect(0, cast(int) vm.top, pinned, docRows));
            paintOps(gutterPx - dhx * cellW,
                Rect(pinned + dhx, cast(int) vm.top, visCols - pinned, docRows));
        }

        flash.copiedFlash = flash.copiedFlash.stepped(frameMs(window.frameSeconds), copiedCfg);
        // Every document tint — selection, search match, the inspector's
        // extent — lands through this one clip. All three built the same
        // content-anchored rect, and none of them stopped at the pane: a
        // wide table's tint bled into the inspector panel, which is exactly
        // where the document's own glyphs were bleeding too.
        void tintCells(int xStartCol, long screenRow, int wCols, in Visual v,
            Slot slot = Slot.inherit)
        {
            if (screenRow < 0 || screenRow >= docRows || wCols <= 0)
                return;
            // Content-anchored and whole-cell, so it says so: the gutter
            // and the first document row are both cell multiples (UIA2). Panned
            // with the code, and stopped at the pinned gutter — a tint that
            // ignored the horizontal scroll sat under the wrong columns, and one
            // that ignored the pin painted over the line numbers.
            auto start = xStartCol - dhx;
            const end = start + wCols;
            if (start < pinned)
                start = pinned;
            const base = gutterPx / cellW;
            const lastCol = (docRight - rightPad) / cellW;
            const x0 = base + start;
            const x1 = base + end > lastCol ? lastCol : base + end;
            if (x1 <= x0)
                return;
            frameList.emit(ui, fillRectOp(Rect(x0,
                cast(int)(docY0 / cellH + screenRow), x1 - x0, 1), slot, v));
        }
        // Selection highlight — a translucent tint. `tintRow` takes content columns
        // (0 = the content origin, i.e. after `gutterPx`).
        // `Slot.selection`, so the CRT's selection glow finds it by name.
        void tintRow(long screenRow, int xStartCol, int xEndCol)
            => tintCells(xStartCol, screenRow, xEndCol - xStartCol,
                Visual(bg: vm.quoteBars[1], bgAlpha: 80, hasBg: true),
                Slot.selection);
        // Tint a source byte range on the widget path: the toolkit derives the
        // char-precise rects (document cell coordinates) once for any backend.
        void tintSrcRange(long lo, long hi)
        {
            if (hi <= lo)
                return;
            foreach (r; selectionRects(vm.tree, vm.frames,
                cast(size_t) lo, cast(size_t) hi))
                tintRow(r.y - vm.top, r.x, r.x + r.width);
        }
        if (drag.regime == Regime.text && drag.selMax() > drag.selMin())
            // One pass covers prose, code and table cells alike — every
            // span with source identity inside [smin, smax) tints.
            tintSrcRange(drag.selMin(), drag.selMax());
        else if (drag.regime == Regime.table && drag.selTable >= 0)
        {
            const dims = vm.tableDims(drag.selTable);
            const reg = tableSelection(drag.tblAnchor, drag.tblHead, drag.tblShift, drag.tblAlt,
                dims.rows, dims.cols);
            foreach (ref const mc; vm.cellList)
            {
                if (mc.table != drag.selTable)
                    continue;
                if (reg.subCell)
                {
                    if (mc.row == reg.row && mc.col == reg.col)
                        tintSrcRange(cast(long)(mc.span.start + reg.charLo),
                            cast(long)(mc.span.start + reg.charHi));
                }
                else if (mc.row >= reg.rowLo && mc.row <= reg.rowHi
                    && mc.col >= reg.colLo && mc.col <= reg.colHi)
                    tintSrcRange(cast(long) mc.span.start, cast(long) mc.span.end);
            }
        }

        // Search-match overlay (raw view only): a translucent tint over each
        // visible match, its rects derived once from the identity channel
        // (the vm.current match brighter).
        if (!vm.showPreview)
            foreach (i, rects; vm.matchRects)
                foreach (ref const r; rects)
                {
                    const row = r.y - vm.top;
                    if (row < 0 || row >= docRows)
                        continue;
                    const t = i == vm.curMatch ? currentMatchTint : matchTint;
                    tintCells(r.x, row, r.width,
                        Visual(bg: t.rgb, bgAlpha: t.alpha, hasBg: true));
                }

        // The inspector's extent tint (TSI2), through the same identity
        // channel — painted in every view (the preview's blocks carry the
        // same source anchors).
        if (pn.inspVisible)
            foreach (ref const r; vm.inspectRects)
            {
                const row = r.y - vm.top;
                if (row < 0 || row >= docRows)
                    continue;
                tintCells(r.x, row, r.width,
                    Visual(bg: inspectTint.rgb, bgAlpha: inspectTint.alpha,
                        hasBg: true));
            }

        // The format-preview ruler (`RUL1`): a one-device-pixel hairline at
        // the soft-max column, over the text it constrains.
        if (formatPreviewActive(vm))
        {
            const rpx = gutterPx + (formatPreviewRulerCol(vm) - dhx) * cellW;
            if (rpx >= gutterPx && rpx < docRight)
                chrome.fillPixels(rpx, docY0, 1, screenH - docY0, vm.gutterFg);
        }

        // Twoslash hover: pointer → byte (the identity channel) → hover node;
        // the token's dotted underline fades in and the popup (the shared
        // viewHoverPopup chrome via drawPopup) draws on vm.top, with pointer
        // hysteresis so moving down into the open popup keeps it open.
        if (vm.showPreview && vm.tw.code.length && tsCache !is null)
        {
            syncPopupDoc(); // the frame's input may have opened another document
            const mp = inp.fin.pos;
            size_t overNode = pointerOut ? 0
                : twoslashNodeAt(mp, gutterPx, cellW, cellH, dhx, pinned, docY0);
            // The resolved trigger decides (`TRG1`): the pointer where hover
            // is served — moving down into the open popup keeps it — and a
            // tap that pins it where it is not (`TRG3`), which the first
            // twoslash frame toasts (`TRG4`).
            if (!pop.announced)
            {
                pop.announced = true;
                if (const msg = pop.trig.notice)
                    showToast(msg);
            }
            // Presses were the trigger's before any pane saw them
            // (`stepFrame`); what is left here is hover.
            pop.trig.hovered(overNode, !pointerOut && pop.onPopup(mp));
            // Hover intent (`TRG6`): a hover-opened popup shows once its
            // warm-up passes and lingers through its cool-down.
            overNode = pop.trig.visible(nowMs(), !pointerOut && pop.onPopup(mp));
            bool forced = false;
            if (pop.forceHover >= 0)
            {
                int seen = 0;
                foreach (ni, ref const n; vm.tw.nodes)
                    if (n.type == NodeType.hover && seen++ == pop.forceHover)
                    {
                        overNode = ni + 1;
                        forced = true;
                        break;
                    }
            }
            if (overNode != pop.hotNode)
                pop.fade = Timeline.init;
            pop.hotNode = overNode;
            // A lazy span (underlined, no text yet) resolves on demand: ask the
            // oracle for this node's tip. The request is deduped per node, so
            // holding the pointer still costs one round trip (~0.6 ms warm);
            // the popup stays empty until the answer lands a frame or two later.
            if (liveSession !is null && pop.hotNode != 0
                && !vm.tw.nodes[pop.hotNode - 1].text.length)
                liveSession.requestTip(pop.hotNode - 1);
            if (pop.hotNode != 0)
            {
                if (!pop.fade.visible)
                    pop.fade = Timeline.triggered(fadeCfg);
                pop.fade = forced ? Timeline(Timeline.Phase.hold, 0)
                    : pop.fade.stepped(frameMs(window.frameSeconds), fadeCfg);
            }
            pop.havePopup = false;
            if (pop.hotNode != 0)
            {
                // The token's geometry through the identity channel.
                const n = vm.tw.nodes[pop.hotNode - 1];
                auto rects = selectionRects(vm.tree, vm.frames,
                    n.start, n.start + n.length);
                // An anchor scrolled out of the document's rows draws no
                // popup, as the arena drops one (`LYR`): it is not on
                // screen, so it takes nothing, until scrolled back.
                // The text pans by this frame's offset past the pinned
                // columns, as the document paints it (`dhx`, `pinned`); a
                // token panned behind them or past the whole-cell right
                // clip draws none.
                const tokenCol = rects.length ? rects[0].x : 0;
                const sx = tokenCol < pinned ? tokenCol : tokenCol - dhx;
                const textCols = (docRight - cast(int) rightPad - gutterPx) / cellW;
                if (rects.length && rects[0].y >= vm.top
                    && cast(int)(docY0 + (rects[0].y - vm.top) * cellH) < popupDocBottom
                    && (tokenCol < pinned || tokenCol + rects[0].width > dhx + pinned)
                    && sx < textCols)
                {
                    const r = rects[0];
                    const hx = gutterPx + (sx > pinned || tokenCol < pinned ? sx : pinned) * cellW;
                    const hy = cast(int)(docY0 + (r.y - vm.top) * cellH);
                    const hw = r.width * cellW;
                    const uy = hy + cellH - 2;
                    // The hot token's emphasis stroke: the same hue as the
                    // always-on `Slot.hoverUnderline` marker under every hover
                    // span, but at the fade's full strength so the pointed-at
                    // token stands out from its neighbours.
                    const uv = resolveSlot(
                        defaultTwoslashPalette(schemeForBackground(vm.pageBg)),
                        Slot.hoverUnderline, vm.pageFg, vm.pageBg);
                    const ua = cast(ubyte)(pop.fade.alphaPercent(fadeCfg) * 255 / 100);
                    for (int i = 0; i + 2 <= hw; i += 4)
                        chrome.fillPixels(hx + i, uy, 2, 1, uv.fg, ua);
                    // Room from the anchor to the document pane's right edge,
                    // in cells — the popup is capped to it and, failing that,
                    // slid left inside it.
                    const availCells = (screenW - cast(int) rightPad - hx) / cellW;
                    // A different token is a different question: drop what the
                    // last popup had opened.
                    if (pop.popupNode != pop.hotNode)
                    {
                        pop.expandedRegions = null;
                        pop.popupNode = pop.hotNode;
                    }
                    pop.hotPopup = drawPopup(surface, vm.tw, pop.hotNode - 1,
                        cast(float) hx, cast(float)(hy + cellH),
                        cellW, cellH, vm.current, *tsCache,
                        defaultTwoslashPalette(schemeForBackground(vm.pageBg)),
                        vm.pageFg, vm.pageBg, availCells,
                        pop.expandedRegions, pop.popupKeys);
                    // Zero width ⇒ a lazy node drew no popup (nothing to keep
                    // the pointer inside yet).
                    // …and one wholly outside the window (scrolled past)
                    // is not on screen for Back or Escape to close.
                    // The touch toolbar paints over the window's foot.
                    const visH = touchTarget && !inputMode ? screenH - cellH : screenH;
                    pop.havePopup = pop.hotPopup.width > 0
                        && pop.hotPopup.x < screenW && pop.hotPopup.x + pop.hotPopup.width > 0
                        && pop.hotPopup.y < visH && pop.hotPopup.y + pop.hotPopup.height > 0;
                    if (pop.havePopup)
                        pop.trig.painted(); // `DSM9`: its rect is current
                }
            }
        }

        frameList.endGroup(); // the document pane

        // The explorer pane (XPL2): the tree's widget view painted through
        // RaylibCanvas at the window's left edge, viewport-sliced, with a
        // hairline divider. The whole pane clips at its own width.
        if (pn.treeVisible && pn.tree.git.poll())
            pn.tree.rebuild(); // a finished async git refresh paints this frame
        if (pn.treeVisible)
        {
            // `/` and Esc land between the frame's arrange and this paint;
            // re-arrange when the filter's toolbar row is stale.
            if (pn.dock.toolbarOf(treePane).empty == pn.tree.searching)
            {
                arrangePanes();
                commitDockOffsets();
            }
            // The container's content rect: below the header and the filter
            // line, above the horizontal bar's gutter. Sizing it from the
            // window instead put the last tree row under the bar.
            pn.tree.resize(paneContent(treePane).height);
            pn.tree.width = treeCols; // the shared overflow check uses it
            pn.tree.scrollBy(0); // bounds only — never yank the view to the cursor
            chrome.fillPixels(0, 0, treeCols * cellW, screenH, mix(vm.pageBg, vm.pageFg, 0.03));
            // The divider rule, in the toolkit's vocabulary (UIA2): hue
            // names the column and the edge, the backend decides how thin a
            // hairline is on this display. `Slot.border` names it as THE
            // split, for the CRT's divider tension.
            frameList.emit(ui, ruleOp(Rect(treeCols, 0, 1, screenRows),
                RuleEdge.centerX, Slot.border, Visual(fg: vm.gutterFg)));

            frameList.beginGroup(focused: pn.treeFocused);

            // The explorer pane's header — the shared chrome, focused when
            // the tree holds the input focus.
            {
                import std.conv : text;
                import std.path : baseName;

                drawChromeBar(0, hdrY, treeCols, baseName(pn.tree.root),
                    null,
                    text(pn.tree.rows.length ? pn.tree.sel + 1 : 0, "/",
                        pn.tree.rows.length),
                    focused: pn.treeFocused);
            }

            import sparkles.ui.geometry : SizeSpec;
            import sparkles.ui.widget : Builder, Widget, WidgetKind;

            auto tb = Builder();
            const tv = viewSlice(tb, pn.tree.data, pn.tree.tv,
                (uint i) @safe => pn.tree.open.isOpen(pn.tree.data.nodes[i].value.path),
                explorerGlyphs(vm.palette.glyphs), pn.tree.selBg, hasSelectionBg: true,
                hits: explorerRowHits(hitRegistry, pn.tree.data.nodes.length));
            Widget paneW = Widget(kind: WidgetKind.column, children: [tv],
                width: SizeSpec.fixed(treeBodyCols), clipX: true);
            auto wt = tb.finish(tb.add(paneW));
            auto tOps = buildDisplayList(wt, layout(wt),
                themes[vm.themeIdx].effectivePalette, vm.pageFg, vm.pageBg);
            const thx = pn.tree.hOverflows() ? cast(int) pn.tree.hsb.offset : 0;
            // The body starts where the container says — under the header,
            // and under the filter line while it is open.
            const tdy = paneContent(treePane).y;
            frameList.emit(ui, pushClipOp(Rect(thx, 0, treeBodyCols - thx,
                pn.tree.bodyRows)), -thx, tdy);
            frameList.emit(ui, tOps, -thx, tdy);
            frameList.emit(ui, popClipOp());
            frameList.endGroup(); // the explorer pane

            // The live-filter input line, in the toolbar row the dock reserved
            // for it (the GUI pane has no status bar; the TUI shows it there).
            const filterRow = pn.dock.toolbarOf(treePane);
            if (pn.tree.searching && !filterRow.empty)
            {
                frameList.emit(ui, fillRectOp(filterRow, Slot.inherit,
                    Visual(bg: vm.gutterFg, hasBg: true)));
                buf.clear();
                buf ~= "/";
                buf ~= pn.tree.filterQuery;
                buf ~= "▏";
                chromeOps.reset();
                chromeOps.textRun(Point(0, 0), buf[], Visual(fg: vm.pageBg));
                emitAtPixel(chromeOps[], filterRow.x * cellW + 4,
                    filterRow.y * cellH);
            }
        }

        // The tree-sitter inspector pane (TSI/INS): the shared component's
        // view at the frame the container arranged, painted like the tree —
        // one widget pipeline, clipped to the pane.
        if (pn.inspVisible)
        {
            const ir = paneContent(inspPane);
            if (ir.width > 2)
            {
                pn.insp.ensureFresh(vm); // a document switch rebuilds next frame
                pn.insp.tv.width = ir.width;
                pn.insp.tv.resize(ir.height);
                pn.insp.focused = pn.inspFocused;

                // The pane's left divider, in the toolkit's vocabulary.
                frameList.emit(ui, ruleOp(Rect(ir.x - 1, ir.y, 1, ir.height),
                    RuleEdge.centerX, Slot.inherit, Visual(fg: vm.gutterFg)));

                import sparkles.ui.geometry : SizeSpec;
                import sparkles.ui.widget : Builder, Widget, WidgetKind;

                auto ib = Builder();
                const iv = pn.insp.view(ib, ir.width, hitRegistry);
                Widget ipane = Widget(kind: WidgetKind.column,
                    children: [iv], width: SizeSpec.fixed(ir.width),
                    clipX: true);
                auto iwt = ib.finish(ib.add(ipane));
                // vm.palette, not the raw theme palette: it carries the
                // link-tinted sbTrack/sbThumb every other bar in the window
                // is painted with — one scrollbar look (SCV1).
                auto iOps = buildDisplayList(iwt, layout(iwt),
                    vm.palette, vm.pageFg, vm.pageBg);
                frameList.beginGroup(focused: pn.inspFocused);
                frameList.emit(ui, pushClipOp(Rect(0, 0, ir.width, ir.height)),
                    ir.x, ir.y);
                frameList.emit(ui, iOps, ir.x, ir.y);
                frameList.emit(ui, popClipOp());
                frameList.endGroup();
            }
        }

        // All outer pane bars come from the dock frame that routed them.
        foreach (ref const bf; pn.dock.bars)
        {
            const sv = pn.dock.scrollOf(bf.pane);
            const track = bf.pane == treePane ? pn.tree.sbTrack : vm.sbTrack;
            const thumb = bf.pane == treePane ? pn.tree.sbThumb : vm.sbThumb;
            if (bf.hLive)
                drawBar(bf.hTrack, RuleEdge.bottom, bf.hExtents.content,
                    bf.hExtents.viewport, sv.h.offset, sv.hAnim.percent,
                    sv.h.hovered || sv.h.dragging, track, thumb, '─', '━');
            if (bf.vLive)
                drawBar(bf.vTrack, RuleEdge.right, bf.vExtents.content,
                    bf.vExtents.viewport, sv.v.offset, sv.vAnim.percent,
                    sv.v.hovered || sv.v.dragging, track, thumb, '│', '█',
                    // The document's own bar is the one the CRT flares.
                    bf.pane == docPane ? Slot.thumb : Slot.inherit);
        }

        // A header bar when navigating a document set (`GNV2`): the entry name and
        // summary on the left, the set position + keys on the right. Drawn over the
        // vm.top row so scrolled content passes under it.
        if (set !is null && !set.empty && loadDoc !is null)
        {
            // In the frame list, so the bar hides what scrolls under it
            // from the CRT's hover as it does from the eye.
            const left = vm.summary.length ? vm.title ~ "  " ~ vm.summary : vm.title;
            chromeOps.reset();
            chromeOps.fillRect(Rect(0, 0, (screenW + cellW - 1) / cellW, 1),
                Slot.inherit, Visual(bg: mix(vm.pageBg, vm.pageFg, 0.12),
                    hasBg: true));
            chromeOps.rule(Rect(0, 0, screenCols, 1), RuleEdge.bottom,
                Slot.inherit, Visual(fg: vm.gutterFg));
            chromeOps.textRun(Point(1, 0), left, Visual(fg: vm.pageFg));
            frameList.emit(ui, chromeOps[], 0, 0);
            // The position hangs off the window's right PIXEL edge.
            const pos = text(set.index + 1, "/", set.length, "   [ ] prev/next   i index");
            chromeOps.reset();
            chromeOps.textRun(Point(0, 0), pos, Visual(fg: vm.gutterFg));
            emitAtPixel(chromeOps[],
                screenW - cast(int)((pos.length + 1) * cellW), 0);
        }

        // Bottom toolbar (a touch target's): the SAME tree and frames the tap
        // handler hit-tested at the top of the loop, painted through the
        // arm's canvas (IXB9). Nothing here measures a label or divides a
        // width — a collapsed bar simply produces no ops, which is also what
        // made it untappable.
        if (touch)
        {
            frameList.emit(ui, ruleOp(Rect(0, toolbarY / cellH - 1, screenCols, 1),
                RuleEdge.bottom, Slot.inherit, Visual(fg: vm.gutterFg)));
            auto barOps = buildDisplayList(barTree, barFrames,
                themes[vm.themeIdx].effectivePalette, vm.pageFg, vm.pageBg);
            // The bar hangs off the window's PIXEL bottom edge
            // (`toolbarY = screenH - cellH`), which is not a whole cell
            // unless the window happens to be.
            emitAtPixel(barOps, 0, toolbarY);
        }

        // Input line at the bottom: '/query' while searching, ':n' while going
        // to a line. Shows a match count for searches.
        if (inputMode)
        {
            const barY = screenH - cellH;
            auto lineText = inp.mode == Mode.search
                ? text("/", inp.shown, "   ", vm.matches.length, " matches")
                : inp.mode == Mode.dsvFilter
                ? text("⌕ ", inp.shown)
                : text(":", inp.shown);
            chromeOps.reset();
            chromeOps.fillRect(Rect(0, 0, (screenW + cellW - 1) / cellW, 1),
                Slot.inherit, Visual(bg: vm.gutterFg, hasBg: true));
            emitAtPixel(chromeOps[], 0, barY);
            chromeOps.reset();
            chromeOps.textRun(Point(0, 0), lineText, Visual(fg: vm.pageBg));
            emitAtPixel(chromeOps[], 4, barY);
        }
        // In-app notification toast (flashes near top right).
        if (flash.toast.visible)
        {
            flash.toast = flash.toast.stepped(frameMs(window.frameSeconds), toastCfg);
            const msg = flash.copyModeMsg;
            const iconCols = flash.toastSuccess ? 2 : 0;
            const boxW = cast(int)((iconCols + msg.length + 4) * cellW);
            const boxH = cast(int)(cellH + 12);
            const boxX = cast(int)(screenW - boxW - 20);
            const boxY = cast(int)(cellH + 8);
            if (boxX > 0)
            {
                // `boxW` is whole cells and `boxH` is not: the box is one
                // cell tall, filled twice, the second time `boxH - cellH`
                // pixels lower.
                const box = Visual(bg: mix(vm.pageBg, vm.pageFg, 0.15),
                    hasBg: true);
                chromeOps.reset();
                chromeOps.fillRect(Rect(0, 0, boxW / cellW, 1), Slot.inherit,
                    box);
                emitAtPixel(chromeOps[], boxX, boxY);
                emitAtPixel(chromeOps[], boxX, boxY + boxH - cellH);
                chromeOps.reset();
                if (flash.toastSuccess)
                    chromeOps.textRun(Point(0, 0), "✓ ", Visual(fg: vm.pageFg));
                chromeOps.textRun(Point(iconCols, 0), msg, Visual(fg: vm.pageFg));
                emitAtPixel(chromeOps[], boxX + 12, boxY + 6);
            }
        }

        // The key guide (`LTN5`), last so it sits over everything — it is a
        // transient answer to "what can I press", not part of the document.
        if (pn.lantern.shown)
        {
            SharedBuffer!(Binding, 128) listed;
            bindingsAt(listed, kctx, pn.lantern.pending[]);
            if (listed.length)
            {
                Builder ltnBuilder;
                BoxLayout ltnBox;
                const ltnRoot = viewLantern(ltnBuilder, ltnLabels, listed[],
                    pn.lantern.pending.length, screenW / cellW, ltnBox,
                    guiLanternPlacement(), LanternStyle.init,
                    scroll: pn.lantern.scroll);
                auto ltnTree = ltnBuilder.finish(ltnRoot);
                // Bounded to the window, so a `classic` panel actually
                // spans it rather than shrinking to its content.
                auto ltnFrames = layout(ltnTree,
                    Constraints(maxW: screenW / cellW));
                const panel = ltnFrames[ltnTree.root].rect;

                const panelY = screenH - panel.height * cellH
                    - (inputMode ? cellH : 0);
                // The panel hangs off the window's PIXEL bottom edge, which
                // is not a whole cell. A reused sink, so a panel that is up every frame costs no
                // allocation to repaint (`NFR2`).
                // A scissor from the viewer pane is still live at this
                // point; the panel is chrome over everything, not content
                // inside a pane.
                window.resetClip();
                ltnOps.reset();
                buildDisplayListInto(ltnTree, ltnFrames,
                    themes[vm.themeIdx].effectivePalette, vm.pageFg, vm.pageBg,
                    ltnOps);
                emitAtPixel(ltnOps[], 0, panelY);
            }
        }

        // The fuzzy picker (`PIK3`), over everything: the same shared widget
        // tree the terminal paints, centered and one row down — then the
        // preview panel's framed hole is filled with the live document
        // pane's cells, drawn through the font set.
        // Each modal below is a focused region of the frame list: the halo
        // outlines what the modal's operations actually painted (`EFX23`).
        if (!filePicker.empty && filePicker.get.state.active)
        {
            const cellsW = screenW / cellW;
            const cellsH = screenH / cellH;
            const pkGeometry = pickerGeometryFor(cellsW, cellsH);
            filePicker.get.claimHits(hitRegistry);
            auto pkTree = filePicker.get.buildView(pkGeometry);
            auto pkFrames = layout(pkTree,
                Constraints(maxW: 2 * pkGeometry.panelCols));
            const pkPanel = pkFrames[pkTree.root].rect;
            const pkOriginX = pickerOriginCol(cellsW, pkPanel.width);
            window.resetClip();
            emitModalDimmer(ui);
            ltnOps.reset(); // sequential reuse of the guide's sink (`NFR2`)
            buildDisplayListInto(pkTree, pkFrames,
                themes[vm.themeIdx].effectivePalette, vm.pageFg, vm.pageBg,
                ltnOps);
            frameList.beginGroup(focused: true);
            frameList.emit(ui, ltnOps[], pkOriginX, pickerOriginRow);

            const hole = pickerPreviewRect(pkTree, pkFrames);
            if (filePickerDoc !is null && hole.width > 0 && hole.height > 0)
            {
                // The preview is a second document pane: its own instance.
                filePickerDoc.pane.claimHits(hitRegistry, instance: 1);
                auto paneGrid = &filePickerDoc.paint(hole.width, hole.height);
                emitPaneGrid(ui, *paneGrid, pkOriginX + hole.x,
                    pickerOriginRow + hole.y);

                // The preview's bar is the pane's OWN machine (`vm.scroll`),
                // drawn through the same animated px painter as the document
                // pane's — one look, one animation, whichever pane you read.
                const lay = filePickerDoc.bars;
                if (lay.vLive)
                {
                    const sv = filePickerDoc.pane.vm.scroll;
                    drawBar(PickerDocPane.barRectCells(lay.vTrack,
                        pkOriginX, hole.x, hole.y),
                        RuleEdge.right, lay.vExtents.content,
                        lay.vExtents.viewport, sv.v.offset,
                        sv.vAnim.percent,
                        sv.v.hovered || sv.v.dragging,
                        vm.sbTrack, vm.sbThumb);
                }
                // ditto sideways (`PKS2`): a grep hit is at a column, and a
                // preview whose lines overflow can hide the matched text off
                // the edge of the pane that exists to show it.
                if (lay.hLive)
                {
                    const sv = filePickerDoc.pane.vm.scroll;
                    drawBar(PickerDocPane.barRectCells(lay.hTrack,
                        pkOriginX, hole.x, hole.y),
                        RuleEdge.bottom, lay.hExtents.content,
                        lay.hExtents.viewport, sv.h.offset,
                        sv.hAnim.percent,
                        sv.h.hovered || sv.h.dragging,
                        vm.sbTrack, vm.sbThumb);
                }
            }
            frameList.endGroup(); // the picker
        }

        // The settings pane, over everything — the same widget tree the
        // terminal paints, centred both ways (`SET*`).
        if (settingsPane.active)
        {
            const cellsW = screenW / cellW;
            const cellsH = screenH / cellH;
            // Same function of the screen size the input path keeps rows
            // sized to; paint itself never resizes.
            const sg = settingsGeometryFor(cellsW, cellsH);
            settingsPane.claimHits(hitRegistry);
            auto sTree = settingsPane.buildView(sg);
            auto sFrames = layout(sTree, Constraints(maxW: sg.panelCols));
            const sPanel = sFrames[sTree.root].rect;
            const sX = (cellsW - sPanel.width) / 2;
            const sY = (cellsH - sPanel.height) / 2;
            window.resetClip();
            emitModalDimmer(ui);
            ltnOps.reset();
            // vm.palette for the same reason as the inspector's: the bar
            // must be the same chrome as every other bar in the window.
            buildDisplayListInto(sTree, sFrames,
                vm.palette, vm.pageFg, vm.pageBg, ltnOps);
            frameList.beginGroup(focused: true);
            frameList.emit(ui, ltnOps[], sX > 0 ? sX : 0, sY > 0 ? sY : 0);
            frameList.endGroup(); // the settings pane
        }

        // The DSV columns palette (`DSB3`) — the same shared widget tree
        // the terminal paints, centred both ways.
        if (dsvPalOpen)
        {
            import dsv_palette : viewDsvPalette;

            const rows = dsvPalRows();
            if (rows.length)
            {
                const cellsW = screenW / cellW;
                const cellsH = screenH / cellH;
                auto pTree = viewDsvPalette(rows, dsvPalCursor);
                auto pFrames = layout(pTree, Constraints(maxW: cellsW));
                const pPanel = pFrames[pTree.root].rect;
                const pX = (cellsW - pPanel.width) / 2;
                const pY = (cellsH - pPanel.height) / 2;
                window.resetClip();
                ltnOps.reset();
                buildDisplayListInto(pTree, pFrames,
                    themes[vm.themeIdx].effectivePalette, vm.pageFg,
                    vm.pageBg, ltnOps);
                frameList.beginGroup(focused: true);
                frameList.emit(ui, ltnOps[], pX > 0 ? pX : 0, pY > 0 ? pY : 0);
                frameList.endGroup(); // the DSV palette
            }
        }

        window.resetClip(); // never let a scissor survive the frame

        if (crtOn)
        {
            // `EFX23`: everything the CRT reacts to, harvested from what this
            // frame emitted — the focused region, the selection, the split,
            // the text under the pointer, the document's thumb — not
            // re-derived.
            if (crt.uiReactive)
            {
                const pointerCell = Point(cast(int)(rawPointerPos.x / cellW),
                    cast(int)(rawPointerPos.y / cellH));
                crt.setUiContext(crtUiContextOf(frameList, pointerCell, cellW, cellH));
            }
            // Then this frame's values, and the bracket closes: the backend
            // runs the four passes and composites the tube onto the window.
            crt.writeParams(fxRegistry, crtEffect, screenW, screenH,
                rawPointerPos.x, rawPointerPos.y);
            frameList.emit(ui, popEffectOp());
        }
        }
        painted = true;
    }


    // What used to sit below `endFrame`, now that the bracket is the arm's.
    // Returns false when the capture is finished and the run is over.
    bool frameTail()
    {
        // `DSN4`: reconcile the grid's window with wherever its viewport
        // ended up this frame (a key, a wheel notch, a bar drag).
        syncGridWindow();

        // On-demand atlas growth: drawText requests any covered-but-unrasterized
        // codepoints (emoji, CJK, higher-plane icons) as it draws; grow the atlas
        // after the frame ends so the reupload never lands mid-frame.
        fonts.flushPending();

        ++frame;
        if (!shotPath.length)
            return true;

        // Warm up for a number of frames before capturing: the glyph atlas
        // uploads over the first frames, and under a headless GL context the
        // framebuffer swap lags the draw, so an early TakeScreenshot grabs a
        // black frame. ~20 frames is reliably past both.
        //
        // Then WAIT OUT the async git-status worker. Its landing rebuilds
        // the tree, so a capture that races it is not reproducible: four
        // runs of one binary produced two different images, differing in
        // the explorer's selection — which quietly made this fixture
        // useless as a regression oracle. Two frames after it settles,
        // the rebuild it triggered has been laid out and painted.
        if (!(pn.treeVisible && pn.tree.git.refreshing) && settledAt < 0)
            settledAt = frame;
        const settled = settledAt >= 0 && frame >= settledAt + 2;
        // A worker that never finishes must not hang the capture: past
        // the cap, shoot anyway and let the diff say so.
        if (shotAt < 0 && frame >= shotFrame
            && (settled || frame >= shotFrame + shotSettleCap))
        {
            window.screenshot(shotPath);
            shotAt = frame;
        }
        return !(shotAt >= 0 && frame >= shotAt + 1);
    }

    // The frame's view half (`P2.B4`): the previous frame's tail, then fold,
    // dispatch, derive — everything the host calls `present`. Returns false
    // when the run is over, which the caller turns into `quit` + `skipFrame`.
    // How long frames keep coming after the last input (`stepFrame`):
    // longer than the bars' expand easing, the one transition input starts
    // with no `Timeline` of its own to ask by.
    enum settleAfterInput = dur!"msecs"(600);
    // What a frame spends measuring a windowed preview's estimated segments.
    enum settleBudget = dur!"msecs"(3);
    // The frame the last reflow ran on.
    int reflowedAt;
    MonoTime settleUntil;

    bool stepFrame(H)(ref H h, out FrameGeom geom)
    {
        // The action bar crosses from the view half to the paint half like any
        // other per-frame value, but the block that builds it is nested — so
        // its three outputs are declared out here, where the geometry the
        // frame hands on can reach them.
        WidgetTree barTree;
        Frame[] barFrames;
        int toolbarY;

        // The previous frame's tail: the host's bracket closed after the paint
        // half ran (`HST13`), so everything that used to sit below `endFrame`
        // resolves here instead — the same point in the sequence, one call
        // later. Nothing to finish before the first frame.
        if (painted && !frameTail())
            return false;

        // The frame's hit ids: a block not asked for since the last frame
        // began is freed, and the document asks for its blocks first — its
        // tree is retained, so it re-asks every frame it is shown.
        hitRegistry.beginFrame();
        cast(void) vm.claimHits(hitRegistry, instance: 0);

        // Fold. `inp.fin` carries the button LEVEL across frames, which an
        // event stream reports only as transitions; `handle` filled `evBuf`
        // during the arm's drain, and the gesture thresholds it fed the
        // recogniser are the host's to scale now (`HST17` note).
        keyBuf.length = 0;
        const hadInput = evBuf.length != 0;
        foreach (e; evBuf)
            e.match!((in KeyEvent k) { keyBuf ~= k; },
                // A clipboard read's answer (`INP25`), for the field that asked.
                (in PasteEvent p) { cast(void) clipSeam.take(p); },
                (in _) {});

        // `DST5`: an edit catches its diff and highlighting up once typing
        // pauses (`EDR3`); once a saved edit closes, the session on screen is
        // stale and is produced again from its source.
        cast(void) vm.diffEditTick();
        if (!vm.diffEditOpen && vm.diffEditSaved && reloadDiff !is null)
        {
            vm.diffEditSaved = false;
            vm.setDocument(reloadDiff());
        }

        // The soft keyboard follows an editor's focus (`EDI9`): the search,
        // goto and filter bar, the explorer's filter, the picker's prompt and
        // the settings pane's fields. Only the edges act, so a keyboard the
        // user put away stays away; its text arrives as key events like any
        // other. A touch target's alone: a desktop has a keyboard of its own.
        if (touchTarget)
        {
            const editing = inp.mode != Mode.normal || pn.tree.searching || vm.diffEditing
                || vm.composing || vm.conflictOpen && vm.conflict.editing
                || !filePicker.empty && filePicker.get.state.active
                || settingsPane.active && (settingsPane.textEditing || settingsPane.tv.searching);
            final switch (fieldKeyboard.update(editing))
            {
                case KeyboardAsk.none:
                    break;
                case KeyboardAsk.show:
                    surface.softKeyboard(true);
                    break;
                case KeyboardAsk.hide:
                    surface.softKeyboard(false);
                    break;
            }
        }

        // `HUE_GUI_POINTER` parks the PHYSICAL pointer. It stands in for a
        // window-system event nobody sent, so it is SYNTHESIZED as one and put
        // through `admitEvent` like any other — routing included, not just the
        // coordinate map (`PTR4`). Routed to `leave` or dropped, it leaves the
        // previous position standing, which is what an unreachable park means.
        if (capture.pointerSet)
        {
            Event parked;
            const synthetic = Event(PointerEvent(PointerAction.move,
                PointerButton.none,
                Point(cast(int) capture.pointer.x, cast(int) capture.pointer.y)));
            if (admitEvent(synthetic, parked))
                parked.match!(
                    (in PointerEvent p) {
                        if (p.action != PointerAction.leave)
                            rawPointerPos = PointF(cast(float) p.pos.x, cast(float) p.pos.y);
                    },
                    (in _) {});
        }
        else
        {
            foreach (e; evBuf)
            {
                e.match!(
                    (in PointerEvent p) { rawPointerPos = PointF(cast(float) p.pos.x, cast(float) p.pos.y); },
                    (in _) {}
                );
            }
        }

        inp.fin = foldFrame(evBuf, inp.fin);
        // Deterministic GUI captures need to park the pointer on sub-cell
        // chrome without synthesising a live window-system event. Override
        // only the position; button levels and edges still come from the
        // folded stream.
        if (capture.pointerSet)
            inp.fin.pos = rawPointerPos;
        // The dock drains these real events below, after its current geometry
        // and content extents have been published. The frame fold above is a
        // read, not ownership transfer.

        // Live D types (`PRJ12`/`PRJ14`): drain the oracle's non-blocking
        // output. The lazy payload attaches to the open document (every hover
        // span gets its underline); each tip answer fills one node in place —
        // the popup is rebuilt from `vm.tw` every frame, so a resolved hover
        // simply appears, with no relayout.
        // Format preview (`FPR9`): drain the worker's completions. An applied
        // buffer already rebuilt the model; this frame paints it below.
        formatPreviewPump(vm);

        if (liveSession !is null)
        {
            liveSession.poll();
            if (liveSession.payloadReady)
            {
                vm.tw = liveSession.takePayload();
                vm.showPreview = true;
                vm.widthCols = -1; // force the relayout at an unchanged width
                relayout();
            }
            foreach (a; liveSession.takeAnswers())
                applyTip(vm.tw, a);
            if (liveSession.failed)
            {
                noteLive(liveSession.reason);
                stopLive();
            }
        }

        // `DVT1`: the diff's two side oracles. A payload that does not
        // describe its side is refused by `TypeOverlay.attach`, so a stale
        // one leaves that side plain rather than mis-anchored.
        foreach (i, sess; diffLive)
        {
            if (sess is null)
                continue;
            sess.poll();
            if (sess.payloadReady && i < vm.diffSides.length + 1
                && vm.diffTypes.length >= 1 && vm.diffSides.length >= 1)
            {
                const sideText = i == 0
                    ? vm.diffSides[0].oldText : vm.diffSides[0].newText;
                auto overlay = TypeOverlay.attach(sess.takePayload(), sideText);
                if (i == 0)
                    vm.diffTypes[0].old_ = overlay;
                else
                    vm.diffTypes[0].new_ = overlay;
                vm.widthCols = -1; // force the relayout at an unchanged width
                relayout();
            }
            if (sess.failed)
            {
                noteLive(sess.reason);
                sess.shutdown();
                diffLive[i] = null;
            }
        }

        const cellW = fonts.cellW();
        const cellH = fonts.cellH();
        const screenW = window.width;
        // The soft keyboard covers the window's bottom; the layout ends above
        // it, so the input bar stays in view (`EDI9`).
        const screenH = window.visibleHeight(fieldKeyboard.editing);
        // The same surface in the toolkit's unit: chrome that names cells
        // and edges (UIA2) rather than pixels reads these.
        const screenCols = screenW / cellW;
        const screenRows = screenH / cellH;
        const visibleRows = screenH / cellH;
        // With a set header bar, BOTH panes start under it (nothing hides
        // beneath the bar any more); the panes are docRows tall.
        const treeTopRows = set !is null && !set.empty ? 1 : 0;
        // Each pane renders the shared headerBar chrome on its first row
        // (title + focus indication — the same component the TUI paints),
        // and the CONTAINER reserved that row: these three come from the
        // frames it produced rather than from chrome arithmetic repeated
        // at every site that needed them (DCK10/DCK11).
        const docCells = paneContent(docPane);
        const docRows = docCells.height;
        // Auto `--code-max-lines` follows the pane height (COD6): a tall
        // fence's fixed viewport re-fits when the pane's row count changes.
        // Only the preview has fences; any other view would rebuild the
        // whole document for nothing. The re-fit is debounced like the
        // reflow: a vertical drag rebuilt the preview on every frame of it,
        // while scrolling follows the new height at once.
        vm.viewRows = docRows;
        const refits = vm.laysOutWindow ? docRows != vm.fittedRows
            : refit.step(docRows, vm.fittedRows);
        if (refits && vm.codeMaxLines < 0 && vm.widthCols > 0 && vm.buildsPreview)
            vm.rebuild();
        const docY0 = docCells.y * cellH;
        const hdrY = (docCells.y - 1) * cellH;

        // Hoisted above the touch block on purpose: the touch toolbar's tap
        // handler lives there and must obey the SAME gate as the toolbar's
        // paint (which is `if (!inputMode)`), or the bar stays live while the
        // '/' search line covers it. `mode` is not written between here and
        // the block's old position, so this is a pure move.
        const inputMode = inp.mode != Mode.normal;

        // The type popup routes the drain's presses before anything below
        // reads one (see `routePopupPointer`).
        popupDocBottom = docY0 + docRows * cellH; // below it: the scrollbar gutter
        const barPressSpent = routePopupPointer(docY0,
            touchTarget && !inputMode ? screenH - cellH : int.max);

        // The bottom band a touch target's toolbar owns while it is drawn. Both
        // panes' horizontal scrollbars anchor above it, so one press cannot
        // be consumed by two handlers: their zone (`screenH - hIdleH - 4`)
        // otherwise sits INSIDE the toolbar row, they are evaluated first,
        // and the toolbar is drawn last — so a tap on `◀ thm` both started an
        // h-scroll drag and cycled the theme. (The general answer is IXB3's
        // pointer ownership in the shared workspace shell; this is the local
        // one until that lands.)
        if (touchTarget)
        {
            // The toolbar, built ONCE per frame (IXB9). The tap handler below
            // hit-tests these frames and the painter at the end of the loop
            // draws them — so "where is segment 3" has a single answer, where
            // it used to be `screenW / 5` computed independently at each end,
            // ~1200 lines apart (IXR27).
            //
            // `collapsed` while an input line owns the row: that one
            // assignment governs both paint and hit test, because
            // `hoverTargets` skips non-visible nodes. The old code needed the
            // `!inputMode` gate repeated at both ends and had it at only one.
            import sparkles.ui.geometry : SizeSpec;
            import sparkles.ui.widget : Builder, Visibility, Widget, WidgetKind;

            auto barB = Builder();
            const barLabels = toolbarLabels();
            const toolbarHits = hitRegistry.block(toolbarHitKey, toolbarSegments);
            const barRoot = actionBar(barB, barLabels[], toolbarHits,
                toolbarPress);
            if (inputMode)
                barB.nodes[barRoot].visibility = Visibility.collapsed;
            Widget barColW = Widget(kind: WidgetKind.column, children: [barRoot],
                width: SizeSpec.fixed(screenW / cellW));
            barTree = barB.finish(barB.add(barColW));
            barFrames = layout(barTree);
            const barTargets = hoverTargets(barTree, barFrames);
            // `toolbarY`, not `barY`: the input-line blocks below already own
            // that name for the same row.
            toolbarY = screenH - cellH;

            // The gesture ANCHOR in the bar's cell space: a tap is a release
            // within the slop radius of its press, and slop can exceed half a
            // segment on a narrow screen, so the anchor is what was aimed at.
            // Floored, so a press just above the bar is row -1, not row 0.
            Point barCell(in PointF p) => Point(cast(int)(p.x / cellW),
                p.y < toolbarY ? -1 : cast(int)((p.y - toolbarY) / cellH));

            // hue no longer DRIVES a recogniser — the arm's event source
            // (`RaylibEvents`, `WsiInput`) owns the one in `sparkles:input`, and a second would recognise every gesture
            // twice. What remains here is hue's policy over resolved results.
            //
            // A tap is a press+release pair inside ONE drain, so the toolbar's
            // STM10 contract sees both edges of the same frame: a press that
            // travelled off its segment before release does not activate it
            // (IXB9). Positions carry the gesture ANCHOR — the event source
            // stamps it — so a tap acts where it began, not where slop left it.
            if (inp.fin.leftPressed || inp.fin.leftReleased)
            {
                const cell = barCell(inp.fin.pos);
                HoverState hh;
                hh.update(PointerEvent(action: PointerAction.move,
                    pos: cell), barTargets);
                // A press a pinned popup spent is not the bar's (`DSM5`), and
                // modal settings or the picker own the pointer while open.
                if (pointerModal)
                    toolbarPress = toolbarPress.cancelled();
                else
                {
                    if (inp.fin.leftPressed && !barPressSpent)
                        toolbarPress = toolbarPress.pressed(hh.hot);
                    if (inp.fin.leftReleased)
                        toolbarPress = toolbarPress.released(hh.hot);
                }
            }

            // A long-press that drags presses the left button too: that press
            // starts a selection, and is no tap.
            touchTap = inp.fin.leftPressed && !inp.fin.longPress;
            touchLongPress = inp.fin.longPress;
            touchPinch = inp.fin.pinch;

            // Pinch → font size. Which gesture means "zoom", and by how much,
            // is hue's decision; that a pinch happened is the framework's.
            //
            // Fixed ±2 px steps: coarse, since the Android font size is
            // DPI-scaled (a 420 dpi panel puts it near 49 px, so a step is
            // ~4 %), and each pays a full atlas rebuild. Left alone until
            // pinch is exercised on hardware (AND6).
            if (touchPinch > 1)
                bumpFontSize(2);
            else if (touchPinch != 0 && touchPinch < 1)
                bumpFontSize(-2);

            // Drag/fling need no case of their own any more: the recogniser
            // resolves them to `WheelEvent`s on the shared stream, and the
            // wheel block above already routes those by the pane under
            // `inp.fin.pos` — which for a gesture IS the anchor, because
            // the arm's event source stamps resolved events with it. One routing rule,
            // one code path, touch and wheel alike.

            // Which segments exist and what they do is hue's policy; that a
            // press on one of them activated is the toolkit's (IXB9). No
            // geometry here at all — and no `!inputMode` gate, because a
            // collapsed bar contributes no hit targets, so `activated` cannot
            // fire while an input line owns the row.
            size_t segment;
            if (toolbarHits.indexOf(toolbarPress.activated, segment))
            {
                switch (segment)
                {
                    case 0: applyTheme(vm.themeIdx == 0 ? themes.length - 1 : vm.themeIdx - 1); break;
                    case 1: applyTheme(vm.themeIdx + 1 == themes.length ? 0 : vm.themeIdx + 1); break;
                    case 2: toggleView(); break;
                    case 3: toggleExplorer(); break;
                    default:
                        if (hasSelection())
                            copySelection();
                        else
                        {
                            vm.lineNumbers = !vm.lineNumbers;
                            vm.widthCols = -1;
                            relayout();
                        }
                        break;
                }
                touchTap = false; // consumed — never reaches the panes
                toolbarPress = toolbarPress.cancelled();
            }
        }

        // The system back button, where the target has one: close an open
        // type popup first (`DSM3`), then the explorer, else leave (the
        // activity finishes).
        // A popup on screen when the frame began takes Back, even if a tap in
        // the same drain has closed it since: the reader aimed Back at it.
        // A modal in front of it takes Back first.
        // Back acts on its press, and on a repeat only while no popup it
        // closed holds it: a hold that closed a popup does not go on to
        // close the explorer or leave. Its release ends that hold.
        bool backPressed, backRepeated, backReleased;
        foreach (k; keyBuf)
            if (k.key == Key.back)
            {
                backPressed |= k.action == KeyAction.press;
                backRepeated |= k.action == KeyAction.repeat;
                backReleased |= k.action == KeyAction.release;
            }
        if (backPressed)
            backHeldByPopup = false;
        const backNow = backPressed || (backRepeated && !backHeldByPopup);
        if (backNow && popupWasOnScreen && !pointerModal)
        {
            pop.trig.closeRequested();
            backHeldByPopup = true;
        }
        else if (backNow && !pointerModal)
        {
            if (pn.treeVisible)
                toggleExplorer();
            else
                // The same exit `Command.quit` takes: from inside the view
                // half this is a value the loop reads, not a jump.
                return false;
        }
        if (backReleased)
            backHeldByPopup = false;


        // Reflow when the window width in columns changes. A view laid out as
        // a window (the preview, the source) costs what the pane shows, so it
        // follows a drag frame by frame. One built whole (a diff, twoslash)
        // is debounced: only once the width has held steady for
        // `settleFrames` frames, so a drag that sweeps many widths re-wraps
        // once at the end, the (slightly stale) wrapped lines painting
        // meanwhile.
        const wc = widthCols();
        if (vm.laysOutWindow ? wc != vm.widthCols : rd.step(wc, vm.widthCols))
        {
            relayout();
            reflowedAt = frame;
        }
        // The windowed preview's share of this frame: the window follows the
        // pane, and estimated segments are measured within the budget — once
        // the width has held a few frames, since a drag's next width makes
        // every height an estimate again.
        vm.settleLayout(frame - reflowedAt > ResizeDebounce.settleFrames
            ? settleBudget : Duration.zero);
        // The one visual-line space (scroll/selection/search): the active
        // widget tree's rows, whichever view kind built it.
        const total = vm.rows.length;
        const maxTop = total > docRows ? cast(long)(total - docRows) : 0;
        const dhx = vm.hOverflows() ? cast(int) vm.hsb.offset : 0;
        const pinned = dhx > 0 ? vm.pinnedCols : 0;

        // F11 toggles borderless fullscreen on the window's vm.current monitor;
        // active in any input mode. Reflow-on-resize keeps working because the
        // screen size changes.
        if (keyBuf.hasKey(Key.f11))
        {
            // The window owns the manoeuvre AND the saved geometry, and is a
            // no-op where the target has no fullscreen concept — which is what
            // stops this running on Android, where the surface is already the
            // screen and the dance had nothing to act on.
            window.toggleFullscreen();
        }

        // F12 toggles the CRT post-processing shader; active in any input mode (`CRT7`).
        if (keyBuf.hasKey(Key.f12))
        {
            crt.enabled = !crt.enabled;
        }

        // Hoisted out of the normal-mode branch below: the paint pass
        // enumerates the guide's items against the SAME context the keys
        // resolved through, so what the panel lists cannot disagree with what
        // a press would do.
        KeyContext kctx;

        // The picker's scheduler publishes its newest partial page each
        // frame — and, in the synchronous degradation (`PIK8`), takes its
        // next duration-bounded step here on the frame's own budget. The
        // preview document pane's debounce/dwell clocks advance with it.
        if (!filePicker.empty)
            cast(void) filePicker.get.poll();
        if (!filePicker.empty && filePicker.get.state.active
            && filePickerDoc !is null)
        {
            // A grep row carries a position and a needle (`PKS2`); a files
            // row carries neither, and this is exactly `select` for it.
            {
                const t = filePicker.get.selectedTarget();
                filePickerDoc.selectAt(filePicker.get.selectedPath, t.line,
                    filePicker.get.previewNeedle);
            }
            filePickerDoc.syncTheme(vm.themeIdx);
            filePickerDoc.caps = caps; // the same profile the dock eases with
            cast(void) filePickerDoc.tick();
        }

        // What a modal step decided — shared by the key routing below and
        // the pointer/wheel routing in the event drain further down, so the
        // two cannot disagree on what accept or close means.
        void applyPickerAction(PickerAction a) @system
        {
            import std.path : baseName;

            final switch (a)
            {
            case PickerAction.consumed:
                break;
            case PickerAction.preview:
                // Forwarded to the document pane, whose own input surface
                // applies — keys, wheel, scrollbar grabs alike.
                if (filePickerDoc !is null)
                    filePickerDoc.forward(filePicker.get.previewEvent);
                break;
            case PickerAction.closed:
                filePickerDoc.close();
                break;
            case PickerAction.accepted:
                filePickerDoc.close();
                // A choice picks a value; it opens nothing (`PKS11`).
                if (filePicker.get.source == PickerSource.choices)
                    applyDubConfiguration(filePicker.get.acceptedChoice);
                else
                    cast(void) openPath(filePicker.get.acceptedPath,
                        baseName(filePicker.get.acceptedPath), "");
                break;
            }
        }

        // A pointer or wheel event while the picker is open (`DCK7` inside
        // the modal: the element under the cursor, never a pane beneath the
        // overlay). Pixel positions become overlay-local cells against the
        // same centered-at-row-1 arithmetic the paint pass uses — the panel
        // is frame-stable, so both derive one origin.
        // Rows re-window only when the frame's cell metrics actually
        // changed — resize() rebuilds, so it must not run per frame.
        SettingsGeometry currentSettingsGeometry() @system
        {
            const cellsW = screenW / cellW;
            const cellsH = screenH / cellH;
            const sg = settingsGeometryFor(cellsW, cellsH);
            if (sg != lastSettingsG)
            {
                lastSettingsG = sg;
                settingsPane.resize(sg);
            }
            return sg;
        }

        void routeSettingsOverlay(in Event ev) @system
        {
            const cellsW = screenW / cellW;
            const cellsH = screenH / cellH;
            const sg = currentSettingsGeometry();
            const sx = (cellsW - sg.panelCols) / 2;
            const sy = (cellsH - sg.panelRows) / 2;
            const ox = sx > 0 ? sx : 0;
            const oy = sy > 0 ? sy : 0;
            ev.match!(
                (in PointerEvent p) {
                    PointerEvent local = p;
                    local.pos = Point(cast(int)(p.pos.x / cellW) - ox,
                        cast(int)(p.pos.y / cellH) - oy);
                    applySettingsResult(
                        settingsPane.handleOverlay(Event(local), sg));
                },
                (in WheelEvent w) {
                    WheelEvent local = w;
                    local.pos = Point(cast(int)(w.pos.x / cellW) - ox,
                        cast(int)(w.pos.y / cellH) - oy);
                    applySettingsResult(
                        settingsPane.handleOverlay(Event(local), sg));
                },
                (_) {},
            );
        }

        void routePickerOverlay(in Event ev) @system
        {
            const cellsW = screenW / cellW;
            const cellsH = screenH / cellH;
            const pkGeometry = pickerGeometryFor(cellsW, cellsH);
            const pkX = (cellsW - 2 * pkGeometry.panelCols) / 2;
            const overlayX = pkX > 0 ? pkX : 0;
            ev.match!(
                (in PointerEvent p) {
                    PointerEvent local = p;
                    local.pos = Point(
                        cast(int)(p.pos.x / cellW) - overlayX,
                        cast(int)(p.pos.y / cellH) - 1);
                    applyPickerAction(filePicker.get.handleOverlay(
                        Event(local), pkGeometry));
                },
                (in WheelEvent w) {
                    WheelEvent local = w;
                    local.pos = Point(
                        cast(int)(w.pos.x / cellW) - overlayX,
                        cast(int)(w.pos.y / cellH) - 1);
                    applyPickerAction(filePicker.get.handleOverlay(
                        Event(local), pkGeometry));
                },
                (_) {},
            );
        }

        if (settingsPane.active)
        {
            // The settings pane is modal exactly like the picker (`SET*`).
            cast(void) currentSettingsGeometry();
            // Bar hover comes from the FOLDED pointer, per frame: the window
            // host synthesizes no bare motion events (RaylibEvents emits
            // edges, drags and wheel only), so the machine's hover — the
            // trackLit and the expand easing — must be fed the way the dock
            // feeds its own bars. This is also what HUE_GUI_POINTER
            // overrides, so a hover is photographable.
            if (!inp.fin.buttons[PointerButton.left].down)
            {
                PointerEvent hover;
                hover.action = PointerAction.move;
                hover.pos = Point(cast(int) inp.fin.pos.x,
                    cast(int) inp.fin.pos.y);
                routeSettingsOverlay(Event(hover));
            }
            settingsPane.tickAnims(dur!"msecs"(frameMs(window.frameSeconds)));
            settingsPane.fieldSetup(fieldSetup);
            foreach (k; keyBuf)
            {
                applySettingsResult(settingsPane.handleKey(k));
                applySettingsResult(settingsPane.serveClipboard(fieldClip));
            }
            if (clipSeam.answerReady) // a paste the window answered
                applySettingsResult(settingsPane.serveClipboard(fieldClip));
        }
        else if (!filePicker.empty && filePicker.get.state.active)
        {
            // The fuzzy picker is a modal surface (`PIK1`): while it is
            // open it owns the whole keyboard.
            filePicker.get.state.prompt.setup = fieldSetup;
            fieldSetup.applyTo(filePicker.get.state.prompt.field);
            foreach (k; keyBuf)
            {
                applyPickerAction(filePicker.get.handleKey(k));
                if (filePicker.get.state.active)
                    filePicker.get.serveClipboard(fieldClip);
            }
            if (clipSeam.answerReady && filePicker.get.state.active)
                filePicker.get.serveClipboard(fieldClip);
        }
        else if (pn.inspVisible && pn.inspFocused)
        {
            // The inspector pane owns the keys while focused (its own
            // neovim-parity set); q/Escape close it and return the focus.
            bool close;
            foreach (k; keyBuf)
                if (!pn.insp.handle(Event(k), vm))
                    close = true;
            if (close)
                toggleInspectorPane();
            else
                syncInspectorExtent();
        }
        else if (pn.treeFocused && pn.tree.searching)
        {
            // The tree pane's live filter (broot mode) is an editor field:
            // every key edits the query; Enter keeps the filtered tree, Esc
            // clears it. The `/` that opened it is still in this frame's keys.
            foreach (k; keyBuf)
                if (!(k.key == Key.char_ && k.ch == '/'))
                {
                    pn.tree.filterKey(k);
                    pn.tree.filterServe(fieldClip);
                }
            if (clipSeam.answerReady)
                pn.tree.filterServe(fieldClip);
        }
        else if (vm.diffEditing || vm.composing || vm.conflictOpen && vm.conflict.editing)
        {
            // `DST5`/`DCM2`/`CFV4`: the diff's editor, the comment composer or
            // the conflict's editor has the keyboard. Its clipboard is the
            // window's; Ctrl-S (Cmd-S on macOS) or Alt-S saves the edit, posts
            // the comment or saves the resolved file, and Escape gives the
            // keyboard back.
            const resolving = vm.conflictOpen && vm.conflict.editing;
            if (resolving)
                fieldSetup.applyTo(vm.conflict.result);
            else if (vm.composing)
                fieldSetup.applyTo(vm.composer);
            else
                fieldSetup.applyTo(vm.diffEdit.field);
            if (clipSeam.answerReady) // a paste the window answered
            {
                if (resolving)
                    cast(void) serveClipboard(vm.conflict.result, fieldClip);
                else if (vm.composing)
                    cast(void) serveClipboard(vm.composer, fieldClip);
                else
                    vm.diffEditServe(fieldClip);
            }
            foreach (k; keyBuf)
            {
                const taken = resolving ? vm.conflictKey(k)
                    : vm.composing ? vm.commentKey(k) : vm.diffEditKey(k);
                if (taken)
                {
                    if (resolving)
                        cast(void) serveClipboard(vm.conflict.result, fieldClip);
                    else if (vm.composing)
                        cast(void) serveClipboard(vm.composer, fieldClip);
                    else
                        vm.diffEditServe(fieldClip);
                    continue;
                }
                version (OSX)
                    const saveChord = k.mods.super_ || k.mods.alt;
                else
                    const saveChord = k.mods.ctrl || k.mods.alt;
                if (k.key == Key.char_ && k.ch == 's' && saveChord)
                {
                    if (resolving)
                        saveConflict();
                    else if (vm.composing)
                        showToast(postComment(vm, review));
                    else
                        saveDiffEdit();
                }
            }
        }
        else if (inputMode)
        {
            // Typing a search query or a goto-line number: the bar's editor
            // takes the keys (`input_line`, tested); what stays here is the
            // live re-search, which is the view model's, and each mode's Enter.
            void submitPrompt()
            {
                if (inp.mode == Mode.search)
                {
                    // Jump to the first match at/after the current top —
                    // the tested `firstMatchAtOrAfter` decision, wrap included.
                    jumpToMatch(firstMatchAtOrAfter!(
                        i => vm.visualOfMatch(vm.matches[i]))(
                        vm.matches.length, vm.top), visibleRows);
                    inp.mode = Mode.normal; // the query and its matches stay
                    return;
                }
                if (inp.mode == Mode.dsvFilter)
                {
                    // `DSF1`/`DSF5`: apply through the browser; a parse error
                    // keeps the previous filter and surfaces as a toast.
                    if (dsvBrowser.setFilter(inp.query.idup, dsvCopy.headerNames))
                        applyDsvBrowser();
                    else
                        showToast("filter: " ~ dsvBrowser.filterError);
                }
                else if (inp.query.length) // gotoLine → the source line's visual row
                {
                    // The parse half is the tested `parseGotoLine`; the jump
                    // half stays here with the view model.
                    const parsed = parseGotoLine(inp.query);
                    try
                    {
                        if (parsed >= 0)
                            vm.gotoSrcLine(cast(size_t) parsed);
                    }
                    catch (Exception)
                    {
                    }
                }
                inp.close();
            }

            // A paste the window answered (`INP25`) edits the query.
            if (clipSeam.answerReady && inp.serve(fieldClip) == LineStep.edited
                && inp.mode == Mode.search)
                vm.search(inp.query);
            foreach (k; keyBuf)
            {
                auto step = inp.key(k);
                if (step == LineStep.handled && inp.serve(fieldClip) == LineStep.edited)
                    step = LineStep.edited; // a paste the window answered
                final switch (step)
                {
                    case LineStep.none:
                    case LineStep.handled:
                        break;
                    case LineStep.edited:
                        if (inp.mode == Mode.search)
                            vm.search(inp.query);
                        break;
                    case LineStep.submitted:
                        submitPrompt();
                        break;
                    case LineStep.cancelled:
                        // Cancelling clears the query and the search
                        // highlights: `clearSearch` drops the RECTS too.
                        // Nulling `matches` alone left `matchRects` populated,
                        // and the overlay paints from the rects — so Esc
                        // cleared the count and kept the tint.
                        inp.close();
                        vm.clearSearch();
                        break;
                }
                if (inp.mode == Mode.normal)
                    break; // the rest of this frame's keys are not the bar's
            }
        }
        else
        {
            // Normal mode. The ~45 `IsKeyPressed` sites this replaced are now
            // one tested table (`keymap.commandFor`) plus one dispatch — and
            // the dispatch is a `final switch`, so the compiler proves every
            // command has an arm. Each arm's body is the original body,
            // unchanged; what moved is the DECISION, which is the part that
            // was untestable.
            // Set exactly where the original did — the tree arms below read
            // it through `clamp`, and they only fire with the tree focused.
            if (pn.treeFocused && pn.treeVisible)
                pn.tree.resize(visibleRows);

            kctx = KeyContext(
                mode: InputMode.normal,
                treeFocused: pn.treeFocused,
                treeVisible: pn.treeVisible,
                hasMatches: vm.matches.length > 0,
                hasDocSet: set !is null && !set.empty && loadDoc !is null,
                // Only while the diff view is actually showing: Tab drops to
                // the raw patch text, where files are not a navigable unit.
                hasDiffSession: vm.showPreview && !vm.diffSession.empty && !vm.conflictOpen,
                conflictOpen: vm.conflictOpen,
                showPreview: vm.showPreview,
                formatPreviewActive: formatPreviewActive(vm),
                hasDsvGrid: vm.showPreview && dsvCopy.present,
                dsvPaletteActive: dsvPalOpen,
            );

            // The key sequence's delay runs on wall time, not a frame count:
            // `lantern` owns the pending path, and the panel's appearance must
            // not depend on how fast this machine renders.
            ltnTick(pn.lantern, dur!"msecs"(frameMs(window.frameSeconds)),
                guiLanternDelay());

            foreach (kev; keyBuf)
            {
                // `CFV3`: Escape leaves the conflict view first.
                if (vm.conflictOpen && kev.key == Key.escape)
                {
                    vm.conflictClose();
                    continue;
                }
                // Escape or back closes an open type popup before it means
                // anything else (`DSM3`).
                if (isDismiss(kev) && popupOnScreen() && pop.trig.closeRequested())
                    continue;
                // `DCM6`: an armed submission takes `y`; any other key
                // disarms it, as a discard does in the terminal.
                if (submitArmed)
                {
                    submitArmed = false;
                    if (kev.key == Key.char_ && kev.ch == 'y')
                    {
                        import forge_client : submitPullRequestReview;

                        showToast(review.submit((string target, in ReviewDraft draft)
                            => submitPullRequestReview(target, draft)), true);
                        refreshLocalThreads(vm, review);
                        continue;
                    }
                }
                // `lantern` owns the pending key path (`LTN2`): a prefix
                // descends and nothing runs, a leaf resolves. Only `execute`
                // reaches the dispatch below, so the arms are unchanged.
                const st = ltnStep(pn.lantern, kev, kctx);
                if (st.kind != LtnStepKind.execute)
                    continue;
                const kc = st.cmd;
                final switch (kc.cmd)
                {
                case Command.none:
                    break;

                case Command.toggleFullscreen:
                    break; // handled before the mode branches, with the window

                case Command.dismiss:
                    // Android's Back runs its chain before the mode branches,
                    // alongside the window handling — a second arm here would
                    // fire it twice, because `IsKeyPressed` reads per-frame
                    // state while `GetKeyPressed` drains a queue and both see
                    // the same press.
                    break;

                case Command.inputBackspace:
                case Command.inputAccept:
                case Command.inputCancel:
                    break; // unreachable in normal mode

                // ── explorer pane ────────────────────────────────────────
                case Command.treeDown:
                    pn.tree.moveSel(1);
                    break;
                case Command.treeUp:
                    pn.tree.moveSel(-1);
                    break;
                case Command.treePageDown:
                    pn.tree.moveSel(pn.tree.bodyRows);
                    break;
                case Command.treePageUp:
                    pn.tree.moveSel(-pn.tree.bodyRows);
                    break;
                case Command.treeHome:
                    pn.tree.selHome();
                    break;
                case Command.treeEnd:
                    pn.tree.selEnd();
                    break;
                case Command.treeActivate:
                    activateTree();
                    break;
                case Command.treeRefresh:
                    pn.tree.refreshNow(); // XPF4
                    break;
                case Command.treeReroot:
                    pn.tree.rerootSel(); // XPF3
                    break;
                case Command.treeToggleIgnored:
                    pn.tree.toggleIgnored(); // XPF2
                    break;
                case Command.treeParent:
                    pn.tree.rerootParent(); // XPF3
                    break;
                case Command.treeNextChange:
                    pn.tree.jumpChange(1); // XPF1
                    break;
                case Command.treePrevChange:
                    pn.tree.jumpChange(-1); // XPF1
                    break;
                case Command.treeCloseAll:
                    pn.tree.closeAll(); // XPF3
                    break;
                case Command.treeToggleHidden:
                    pn.tree.toggleHidden(); // XPF2
                    break;
                case Command.treeCollapseOrUp:
                    // The universal two-step Left — the explorer's own,
                    // not a re-implementation of it.
                    pn.tree.collapseOrUp();
                    break;
                case Command.treeFilter:
                    pn.tree.filterStart();
                    break;

                // ── viewer ───────────────────────────────────────────────
                // `DSN4`: a DSV grid is a WINDOW onto a longer view, so the
                // document under it has nothing to scroll — the vertical
                // keys drive the grid's viewport, as in the TUI.
                case Command.viewDown:
                    if (!scrollGridV(1))
                        vm.scrollVertical(1, docRows);
                    break;
                case Command.viewUp:
                    if (!scrollGridV(-1))
                        vm.scrollVertical(-1, docRows);
                    break;
                case Command.viewHome:
                case Command.viewTop:
                    if (!scrollGridTo(0))
                        vm.scrollTo(0);
                    break;
                case Command.viewEnd:
                case Command.viewBottom:
                    if (!scrollGridTo(int.max))
                        vm.scrollTo(maxTop);
                    break;
                case Command.quit:
                    // The TUI has always had `q`; the GUI gains it here so one
                    // table describes both. The window close path is the same
                    // one `shouldClose` drives. This used to leave `runGui`
                    // outright; from inside the view half it reports the run is
                    // over and the loop returns, which is the shape the host's
                    // loop needs anyway — it, not the app, owns the exit.
                    return false;
                case Command.toggleHoverRegions:
                case Command.cycleHoverPopup:
                    // TUI-only affordances so far: the terminal has no pointer
                    // to name a twoslash signature run, so Enter opens the
                    // popup whole and `p` steps between them. The GUI reaches
                    // both with the mouse, so the keys resolve to nothing here
                    // rather than growing a second, worse spelling of hover.
                    break;
                case Command.viewPageDown:
                    if (!scrollGridV(visibleRows))
                        vm.scrollVertical(visibleRows, docRows);
                    break;
                case Command.viewPageUp:
                    if (!scrollGridV(-visibleRows))
                        vm.scrollVertical(-visibleRows, docRows);
                    break;

                // ── shared, normal mode ──────────────────────────────────
                case Command.toggleInspector:
                    toggleInspectorPane();
                    break;

                case Command.toggleExplorer:
                    toggleExplorer(); // XPL2
                    break;
                case Command.themeNext:
                    applyTheme(vm.themeIdx + 1 == themes.length ? 0 : vm.themeIdx + 1);
                    break;
                case Command.themePrev:
                    applyTheme(vm.themeIdx == 0 ? themes.length - 1 : vm.themeIdx - 1);
                    break;
                case Command.fontBigger:
                    bumpFontSize(2);
                    break;
                case Command.fontSmaller:
                    bumpFontSize(-2);
                    break;
                case Command.matchNext:
                    jumpToMatch(vm.curMatch + 1, visibleRows);
                    break;
                case Command.matchPrev:
                    jumpToMatch(vm.curMatch + vm.matches.length - 1, visibleRows);
                    break;
                case Command.setPrev:
                    if (set.move(-1))
                        loadSelected();
                    break;
                case Command.setNext:
                    if (set.move(1))
                        loadSelected();
                    break;
                // Two panes, so next and previous are the same move.
                case Command.focusNext:
                case Command.focusPrev:
                    if (pn.treeVisible)
                        pn.treeFocused = !pn.treeFocused;
                    break;
                case Command.setIndex:
                    pn.treeVisible = true;
                    pn.treeFocused = true;
                    vm.widthCols = -1;
                    relayout();
                    break;
                // The diff session (`DVG1`/`DVG3`): the model owns the
                // selection, the fold state and the scroll that follows them.
                case Command.diffNextFile:    vm.diffMoveFile(1);  break;
                case Command.diffPrevFile:    vm.diffMoveFile(-1); break;
                case Command.diffNextHunk:    vm.diffMoveHunk(1);  break;
                case Command.diffPrevHunk:    vm.diffMoveHunk(-1); break;
                case Command.diffToggleFile:
                    vm.diffToggleFile();
                    cast(void) persistFolds(vm, review);
                    break;
                case Command.diffCollapseAll:
                    vm.diffSetAllFiles(true);
                    cast(void) persistFolds(vm, review);
                    break;
                case Command.diffExpandAll:
                    vm.diffSetAllFiles(false);
                    cast(void) persistFolds(vm, review);
                    break;
                case Command.diffToggleStructural:
                    vm.diffToggleStructural();
                    break;
                case Command.diffToggleFormatting:
                    vm.diffToggleFormatting();
                    break;
                case Command.diffToggleLayout:
                    vm.diffToggleLayout();
                    break;
                case Command.diffToggleContext:
                    vm.diffToggleContext();
                    break;
                case Command.diffToggleGap:
                    vm.diffToggleGapNearCursor();
                    break;
                case Command.viewScrollLeft:
                    vm.scrollHorizontal(-vm.hScrollStep);
                    break;
                case Command.viewScrollRight:
                    vm.scrollHorizontal(vm.hScrollStep);
                    break;
                case Command.viewScrollHome:
                    vm.scrollHomeHorizontal();
                    break;
                case Command.viewScrollEnd:
                    vm.scrollEndHorizontal();
                    break;
                // `DST2`/`DST4`: the write surface is terminal-only for now —
                // the GUI has no place to put a discard confirmation yet, and
                // offering stage without it would be lopsided.
                case Command.diffRowDown: cast(void) vm.diffMoveRow(1); break;
                case Command.diffRowUp:   cast(void) vm.diffMoveRow(-1); break;
                case Command.diffComment:
                    if (const why = vm.commentStart(windowTarget))
                        showToast(why);
                    else
                    {
                        vm.composerHint = "Ctrl-S posts · Esc drops it";
                        vm.rebuild();
                    }
                    break;
                case Command.diffSuggest:
                    if (const why = vm.commentStart(windowTarget, suggest: true))
                        showToast(why);
                    else
                    {
                        vm.composerHint = "edit the line · Ctrl-S posts the suggestion · Esc drops it";
                        vm.rebuild();
                    }
                    break;
                case Command.diffApplySuggestion:
                {
                    string said;
                    const applied = applySuggestionAtCursor(vm, review, said);
                    showToast(said, applied);
                    if (applied && reloadDiff !is null)
                        vm.setDocument(reloadDiff());
                    break;
                }
                case Command.conflictResolve:
                    if (const why = vm.conflictStart(windowTarget))
                        showToast(why);
                    else
                    {
                        vm.conflictHint = "} { move · o t b B take · u undo · E edit · Ctrl-S save · space stage · Esc leave";
                        vm.rebuild();
                    }
                    break;
                case Command.conflictNext:  cast(void) vm.conflictMove(1); break;
                case Command.conflictPrev:  cast(void) vm.conflictMove(-1); break;
                case Command.conflictOurs:  cast(void) vm.conflictPick(Pick.ours); break;
                case Command.conflictTheirs: cast(void) vm.conflictPick(Pick.theirs); break;
                case Command.conflictBoth:  cast(void) vm.conflictPick(Pick.both); break;
                case Command.conflictBothReversed: cast(void) vm.conflictPick(Pick.bothReversed); break;
                case Command.conflictUndo:  cast(void) vm.conflictUndo(); break;
                case Command.conflictEdit:  vm.conflictEdit(); break;
                case Command.conflictSave:  saveConflict(); break;
                case Command.conflictStage:
                    showToast(stageResolvedFile(vm.conflict.path, conflictSaved, null));
                    break;
                case Command.diffSubmitReview:
                    if (review is null || review.target.length == 0)
                        showToast("only a forge's pull request takes a review");
                    else if (review.drafts == 0)
                        showToast("no drafts to submit");
                    else
                    {
                        import std.conv : text;

                        submitArmed = true;
                        showToast(text("submit ", review.drafts, " draft comments to ",
                            review.target, "? press y to send"));
                    }
                    break;
                case Command.diffResolve:
                    if (const said = resolveCommentAtCursor(vm, review))
                        showToast(said);
                    break;
                case Command.diffMarkViewed:
                    if (const said = toggleViewedAtCursor(vm, review))
                        showToast(said);
                    break;
                case Command.diffEdit:
                    if (const why = vm.diffEditStart(windowTarget))
                        showToast(why);
                    break;
                case Command.diffSave:
                    saveDiffEdit();
                    break;
                case Command.diffStage:
                case Command.diffUnstage:
                case Command.diffDiscard:
                    break;

                // The picker's modal surface answers these; its scopes are
                // unreachable while this dispatch runs.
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
            case Command.settingsOpen:
                openSettingsPane();
                break;
            case Command.settingsClose:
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
                // while this dispatch runs.
                case Command.inspDown: case Command.inspUp:
                case Command.inspPageDown: case Command.inspPageUp:
                case Command.inspHome: case Command.inspEnd:
                case Command.inspCollapse: case Command.inspExpand:
                case Command.inspActivate: case Command.inspClose:
                case Command.inspToggleAnonymous: case Command.inspTogglePick:
                    break;
                case Command.toggleView:
                    toggleView();
                    break;
                case Command.copySelection:
                    copySelection();
                    break;
                case Command.toggleLineNumbers:
                    vm.lineNumbers = !vm.lineNumbers;
                    vm.widthCols = -1; // the channel appears/disappears → reflow
                    relayout();
                    break;
                case Command.toggleGutterIcons:
                    vm.foldColumn = !vm.foldColumn;
                    vm.inlineFoldMarker = !vm.foldColumn; // one affordance, not two
                    vm.widthCols = -1;
                    relayout();
                    break;
                case Command.toggleCodeLineNumbers:
                    codeLineNumbers = !codeLineNumbers;
                    vm.codeLineNumbers = codeLineNumbers;
                    vm.widthCols = -1;
                    relayout();
                    break;
                case Command.toggleFormatPreview:
                    if (const msg = formatPreviewToggle(vm))
                        showToast(msg);
                    break;
                case Command.formatterNext:
                    if (const msg = formatPreviewCycle(vm))
                        showToast(msg);
                    break;
                case Command.formatWidthNarrower:


                    formatPreviewNudge(vm, -2);
                    break;
                case Command.formatWidthWider:
                    formatPreviewNudge(vm, +2);
                    break;
                case Command.toggleAnsiCopy:
                    cm.ansiStrip = !cm.ansiStrip;
                    showToast(cm.ansiStrip ? "ansi-copy: strip" : "ansi-copy: raw");
                    break;
                case Command.toggleTableCopy:
                    // DSV documents cycle through their own dialect too.
                    cm.tableFmt = cm.tableFmt == TableCopyFormat.tsv
                        ? TableCopyFormat.markdown
                        : cm.tableFmt == TableCopyFormat.markdown && dsvCopy.present
                        ? TableCopyFormat.source : TableCopyFormat.tsv;
                    showToast(cm.tableFmt == TableCopyFormat.tsv
                        ? "table-copy: tsv"
                        : cm.tableFmt == TableCopyFormat.markdown
                        ? "table-copy: markdown" : "table-copy: source");
                    break;
                case Command.dsvFilter:
                    inp.open(Mode.dsvFilter);
                    break;
                case Command.dsvReset:
                    dsvBrowser.reset();
                    applyDsvBrowser();
                    break;
                case Command.dsvColumns:
                    // `DSB3`: open over the grid; cursor on the first row.
                    if (dsvPalRows().length)
                    {
                        dsvPalOpen = true;
                        dsvPalCursor = 0;
                    }
                    break;
                case Command.dsvPalDown:
                    if (dsvPalCursor + 1 < dsvPalRows().length)
                        dsvPalCursor++;
                    break;
                case Command.dsvPalUp:
                    if (dsvPalCursor > 0)
                        dsvPalCursor--;
                    break;
                case Command.dsvPalToggle:
                {
                    const rows = dsvPalRows();
                    if (dsvPalCursor < rows.length && dsvBrowser.toggleColumn(
                            rows[dsvPalCursor].col, dsvCopy.info.columns))
                        applyDsvBrowser();
                    break;
                }
                case Command.dsvPalMoveDown:
                {
                    const rows = dsvPalRows();
                    if (dsvPalCursor < rows.length && dsvBrowser.moveColumn(
                            rows[dsvPalCursor].col, +1, dsvCopy.info.columns))
                    {
                        dsvPalCursor++;
                        applyDsvBrowser();
                    }
                    break;
                }
                case Command.dsvPalMoveUp:
                {
                    const rows = dsvPalRows();
                    if (dsvPalCursor < rows.length && dsvBrowser.moveColumn(
                            rows[dsvPalCursor].col, -1, dsvCopy.info.columns))
                    {
                        dsvPalCursor--;
                        applyDsvBrowser();
                    }
                    break;
                }
                case Command.dsvPalClose:
                    dsvPalOpen = false;
                    break;
                case Command.startSearch:
                    inp.open(Mode.search);
                    vm.clearSearch();
                    break;
                case Command.startGoto:
                    inp.open(Mode.gotoLine);
                    break;
                case Command.lanternAll:
                    // `lantern` shows the panel itself and never hands this
                    // one out as a command to run.
                    break;
                case Command.pickerFiles:
                    openFilePicker();
                    break;
                case Command.pickerGrep:
                    openGrepPicker();
                    break;
                case Command.pickDubConfiguration:
                    openDubConfigPicker();
                    break;
                case Command.pickerCycleMode:
                case Command.pickerScrollLeft:
                case Command.pickerScrollRight:
                    // Resolved inside the picker's own modal scope, which
                    // `handleKey` answers before this dispatch is reached.
                    break;

                // ── the `z` fold sequence (FLD5) ─────────────────────────
                case Command.foldToggle:
                    foldAtCursor(ViewerModel.FoldOp.toggle);
                    break;
                case Command.foldClose:
                    foldAtCursor(ViewerModel.FoldOp.close);
                    break;
                case Command.foldOpen:
                    foldAtCursor(ViewerModel.FoldOp.open);
                    break;
                case Command.foldOpenAll:
                    vm.setAllFolds(false);
                    break;
                case Command.foldCloseAll:
                    vm.setAllFolds(true);
                    break;
                case Command.foldLevel:
                    vm.foldToLevel(kc.arg); // z1–z9, vim's foldlevel
                    break;
                }
            }
        }

        // ── not keyboard, so not the keymap's business ───────────────
        //
        // …and therefore not the keyboard-FOCUS chain's business either.
        // Both blocks below used to sit inside the `else` above, so a pane
        // that took focus — clicking the inspector is enough — silenced the
        // wheel and the mouse's back/forward buttons for the whole window.
        // A pointer affordance nested in a focus branch is the bug; the
        // container already routes the wheel under the pointer regardless of
        // focus (`DCK7`), and this is where that answer becomes reachable.
        // `DCK14` removes the nesting for good by making the bars container
        // state rather than host code.

        // The wheel scrolls the pane under the cursor (tree or document).
        // High-resolution wheels deliver FRACTIONAL deltas; accumulate to
        // whole rows so gentle scrolling is never truncated to nothing.
        // The producer owns BOTH the notch→cells multiplication (INP12)
        // and the fractional accumulation (M14's `wheelSteps`), so hue's
        // own accumulator is gone: multiplying again here is precisely the
        // double-scaling `frame_input`'s wheel test pins.
        //
        // The sign also moves with it. `GetMouseWheelMove` is POSITIVE
        // scrolling up; `WheelEvent.dy` follows the web's `deltaY`, where
        // up is NEGATIVE. So the two subtractions below become additions —
        // the same direction, expressed against the other convention.
        // Ctrl carves the zoom out of that (`FNT3`), the way every
        // document viewer spells it: up grows, down shrinks. Reading
        // `mods` — a LEVEL, "as of the last event that carried one" —
        // is sound here only because hue's producer stamps ONE
        // `currentMods()` snapshot on every event it emits in a frame
        // (`RaylibEvents.poll`), so no later key or pointer event can
        // clobber the wheel's modifiers with a different value.
        //
        // The SIGN drives the step, never the magnitude: `fonts.reload`
        // rebuilds the whole glyph atlas, so a frame gets one ±2 step
        // however many notches it accumulated — which is also exactly
        // the step `Ctrl-=` and Android's pinch take.
        if (inp.fin.wheelCells != 0 && inp.fin.mods.ctrl)
        {
            bumpFontSize(inp.fin.wheelCells > 0 ? -2 : 2);
        }

        // The mouse back/forward buttons walk the document set regardless
        // of which pane has focus — the keyboard's `[`/`]` are focus
        // dependent and go through the keymap above.
        if (set !is null && !set.empty && loadDoc !is null)
        {
            const back = inp.fin.backPressed;
            const fwd = inp.fin.forwardPressed;
            if ((back || fwd) && set.move(back ? -1 : 1))
                loadSelected();
        }

        // The pane divider (STM8): hovering it shows the resize cursor; a
        // grab drags the split live. The drag owns the pointer, so nothing
        // below starts a selection or a scrollbar drag mid-resize.
        // One release frees the pointer for everyone (STM11). Central on
        // purpose: a per-affordance release is how a capture leaks — the one
        // that forgets leaves the pointer owned and every other affordance
        // dead until the process restarts.
        if (inp.fin.leftReleased)
            inp.capture = inp.capture.released();

        // One unconditional drain through the container. Positions remain in
        // pixels: `cellW`/`cellH` convert pane routing while bar grabs retain
        // every device position inside a cell (DCK14).
        arrangePanes();
        pn.tree.width = treeBodyCols();
        pn.tree.resize(paneContent(treePane).height);
        pn.insp.ensureFresh(vm);
        commitDockOffsets();
        bool dockPressConsumed;
        PaneId dockPressPane;
        foreach (ei, e; evBuf)
        {
            // A press the type popup spent (`routePopupPointer`) is no pane's.
            if (ei < evSpent.length && evSpent[ei])
                continue;
            // A press or a wheel notch a modal owned when the frame began goes
            // nowhere if a key in the same drain has closed the modal since:
            // it was aimed at the modal, not at what lies beneath it. Moves
            // and releases still pass, so a drag the dock holds can end.
            // The drag of a left press dropped so goes with it, across frames,
            // until that button's release, which passes.
            const modalGone = !settingsPane.active
                && !(!filePicker.empty && filePicker.get.state.active);
            if (e.match!((in PointerEvent p) {
                    if (p.button == PointerButton.left && p.action == PointerAction.release)
                        return modalPressDropped = false;
                    if (modalPressDropped && modalGone && p.action == PointerAction.drag)
                        return true;
                    if (!pointerModal || !modalGone || p.action != PointerAction.press)
                    {
                        // A fresh left press means the earlier one ended, its
                        // release perhaps lost to another window. One an open
                        // modal takes is the modal's: should the modal close
                        // while it is held, its drags reach nothing beneath.
                        if (p.button == PointerButton.left && p.action == PointerAction.press)
                            modalPressDropped = !modalGone;
                        return false;
                    }
                    if (p.button == PointerButton.left)
                        modalPressDropped = true;
                    return true;
                }, (in WheelEvent w) => pointerModal && modalGone, (_) => false))
                continue;
            // The settings pane is modal: its overlay owns every pointer
            // and wheel event before the dock can route one beneath it.
            if (settingsPane.active)
            {
                const settingsBound = e.match!(
                    (in PointerEvent p) => true,
                    (in WheelEvent w) => true,
                    (_) => false);
                if (settingsBound)
                {
                    routeSettingsOverlay(e);
                    continue;
                }
            }
            // The picker is modal (`PIK1`): its overlay owns every pointer
            // and wheel event before the dock can route one to a pane
            // beneath it.
            if (!filePicker.empty && filePicker.get.state.active)
            {
                const overlayBound = e.match!(
                    (in PointerEvent p) => true,
                    (in WheelEvent w) => true,
                    (_) => false);
                if (overlayBound)
                {
                    routePickerOverlay(e);
                    continue;
                }
            }
            const route = pn.dock.handle(e);
            if (route.relayout)
            {
                arrangePanes();
                commitDockOffsets();
            }
            e.match!((in PointerEvent p) {
                if (p.action == PointerAction.press
                    && p.button == PointerButton.left)
                {
                    dockPressConsumed = route.kind == RouteKind.container;
                    dockPressPane = route.kind == RouteKind.pane
                        ? route.pane : PaneId.init;
                }
                if (route.kind == RouteKind.pane
                    && route.pane == inspPane)
                {
                    pn.insp.handle(route.event, vm);
                    syncInspectorExtent();
                }
            }, (in WheelEvent w) {
                if (w.mods.ctrl || route.kind != RouteKind.pane)
                    return;
                const dx = w.dx + (w.mods.shift ? w.dy : 0);
                const dy = w.mods.shift ? 0 : w.dy;
                if (route.pane != docPane)
                    pn.dock.scrollBy(route.pane, dx, dy);
                else
                {
                    bool nested;
                    route.event.match!((in WheelEvent local) {
                        // The gesture belongs to what was under the pointer
                        // where it began (`ScrollLatch`, `SCV12`): a code
                        // block or a table that could move that way keeps
                        // it, edge included — chosen per notch, they and the
                        // document took turns as the document carried
                        // blocks under the pointer. `DSN4`: a grid owning the
                        // vertical axis owns every notch in the pane (a cell
                        // border carries no source identity a table lookup
                        // could find).
                        const row = vm.top + local.pos.y;
                        docLatch.motion.instant = true; // hue steps whole cells
                        nested = docLatch.feed(vm, row, dx, dy, local.precise,
                            local.begins, gridOwnsVertical());
                        if (docLatch.target == LatchTarget.grid && dy != 0)
                            cast(void) scrollGridV(dy);
                    }, (_) {});
                    if (!nested)
                        pn.dock.scrollBy(docPane, dx, dy);
                }
            }, (_){ });
        }
        evBuf.length = 0;
        clipSeam.settle();
        applyDockOffsets();
        const scrollRoute = pn.dock.tickScroll(window.frameSeconds, caps);
        // Edge autoscroll changed the container after the ordinary event
        // drain. Publish that offset before the level-driven selection arm
        // below re-hits the stationary pointer, and deliver the same
        // synthetic drag to tree-shaped panes (`SCV8`).
        applyDockOffsets();
        if (scrollRoute.kind == RouteKind.pane)
        {
            if (scrollRoute.pane == treePane && pn.treeVisible)
                pn.tree.handle(scrollRoute.event);
            else if (scrollRoute.pane == inspPane && pn.inspVisible)
            {
                pn.insp.handle(scrollRoute.event, vm);
                syncInspectorExtent();
            }
        }
        // One-cell background padding on the left, the scrollbar gutter on the
        // right, plus the optional line-number gutter; text starts at `contentX`.
        const padX = cellW;
        const rightPad = scrollGutterColsV * cellW;
        const gcols = gutterCols();
        // Text starts after the tree pane (when visible), the 1-cell left
        // padding, and the line-number gutter.
        const gutterPx = treePx() + padX + gcols * cellW;


        // The format-preview ruler's shape contribution (`RUL3`): pixel →
        // fractional document column is the only GUI-side arithmetic; hover
        // tolerance and drag state are the session's (`RUL8`). Composed into
        // the frame's ONE pointer-shape call (`DCK9`).
        double rulerColF() => (cast(double) inp.fin.pos.x - gutterPx) / cellW + dhx;
        const rulerGrabbing = inp.capture.ownedBy(capFormatRuler)
            && formatPreviewRulerDragging(vm);
        const rulerHovering = rulerGrabbing
            || (inp.capture.isFree && inp.fin.pos.x >= gutterPx
                && formatPreviewRulerHits(vm, rulerColF()));

        const fenceShape = vm.barShape();
        // A link in the rendered preview wants the hand (`MDP25`), resolved
        // through the identity channel like every other sub-widget hit. It is
        // the LAST hover contribution: the ruler and the bars are chrome
        // affordances offering an action on the view, and chrome outranks
        // content (`DCK9`).
        PointerShape hoverShape()
        {
            if (rulerHovering)
                return PointerShape.ewResize;
            if (fenceShape != PointerShape.default_)
                return fenceShape;
            if (!vm.showPreview || !inp.capture.isFree
                || inp.fin.pos.x < gutterPx)
                return PointerShape.default_;
            return vm.linkShape(Point(
                contentColOf(cast(int) inp.fin.pos.x, gutterPx, cellW, dhx, pinned),
                cast(int)(vm.top + cast(long)((inp.fin.pos.y - docY0) / cellH))));
        }

        // The settings pane is modal: while it owns the pointer, the frame's
        // one shape call reports ITS bar machine, not the chrome beneath.
        const curShape = settingsPane.active
            ? settingsPane.pointerShape()
            : pn.dock.shape(
                rulerGrabbing ? PointerShape.ewResize
                : vm.barGrabbing ? fenceShape : PointerShape.default_,
                hoverShape());
        window.pointerShape(curShape);
        crt.pointerShape = curShape;
        // A touchscreen has no pointer for the tube to draw, whatever the
        // settings say, and a finger touches the glass: a tap lands where it
        // is seen, mapped out of screen space as the system pointer is.
        if (touchTarget)
            crt.systemPointer = true;
        // `PTR1`: the pass declares whether it draws a pointer; the window owns
        // whether one is on screen. Asked every frame, so disabling the effect
        // — or switching to the system pointer — hands the cursor straight back.
        window.pointerVisible(!crt.drawsOwnPointer);

        const treePaneRows = pn.tree.bodyRows;
        const treeMaxTop = cast(long) pn.tree.rows.length - treePaneRows;

        // `NAV3`: the frame clamp keeps `top` addressing a real row and
        // nothing more — enforcing `maxTop` here is what used to pull the
        // first line up when the window grew (issue #299).
        vm.clampView();
        const topLine = cast(size_t) vm.top;

        // M16: every input block runs BEFORE the frame draws — the
        // painter renders the post-input state (one frame less input
        // latency, and the M17 event drain slots in here wholesale).


        // The ✔ glyph lives in the widget tree: rebuild when the flash ends so
        // the header reverts to the copy affordance.
        if (flash.copiedShown && !flash.copiedFlash.visible)
        {
            flash.copiedShown = false;
            vm.clearCopied(); // fence header / table cutout revert + rebuild
        }

        bool copyClicked; // a click landing on a copy button is not a selection

        // Per-fence/per-table horizontal scroll (`COD6`/`TBL7`): a sideways
        // wheel notch — a horizontal axis or Shift+wheel, folded into
        // `wheelCellsX` — over a fence body or a framed table scrolls THAT
        // viewport.
        if (inp.fin.wheelCellsX != 0)
        {
            const mpw = inp.fin.pos;
            if (mpw.x >= gutterPx && mpw.y >= docY0)
            {
                const row = vm.top + cast(long)((mpw.y - docY0) / cellH);
                const fb = vm.fenceBodyAtRow(row);
                if (fb != size_t.max)
                    vm.scrollFence(fb, inp.fin.wheelCellsX);
                else
                {
                    const tb = vm.tableAtRow(row);
                    if (tb != size_t.max)
                        vm.scrollTable(tb, inp.fin.wheelCellsX);
                }
            }
        }

        // The fence scrollbars (`COD6`): press/drag/track-click through the
        // shared STM9 machine, exactly like the pane bars — the bar rows are
        // hit targets, so their rects come from the same list every other
        // affordance uses. One machine: a single pointer drags one bar.
        {
            import sparkles.ui.components.scroll_view : ScrollExtents, ScrollPointer;

            const mpf = inp.fin.pos;
            const dpf = Point(contentColOf(cast(int) mpf.x, gutterPx, cellW, dhx, pinned),
                cast(int)(vm.top + cast(long)((mpf.y - docY0) / cellH)));

            // The bar this frame concerns: the grabbed owner's, else the
            // one under the pointer. Fence and table bars are blocks of
            // their own, one per axis (`ViewerHits`).
            const(HoverTarget)* hTgt, vTgt;
            const grabbedSv = vm.activeBar();
            const hDragging = grabbedSv !is null && grabbedSv.h.dragging;
            const vDragging = grabbedSv !is null && grabbedSv.v.dragging;
            const fenceGrab = vm.activeFenceOwner, tableGrab = vm.activeTableOwner;
            const grabbedH = fenceGrab != size_t.max
                ? vm.hits.fenceHBar[fenceGrab] : vm.hits.tableHBar[tableGrab];
            const grabbedV = fenceGrab != size_t.max
                ? vm.hits.fenceVBar[fenceGrab] : vm.hits.tableVBar[tableGrab];
            foreach (ref const t; vm.targets)
            {
                size_t barOwner;
                bool horizontal, onFence;
                if (!vm.hits.barOf(t.hitId, barOwner, horizontal, onFence))
                    continue;
                if (horizontal && (hDragging ? t.hitId == grabbedH
                        : t.rect.contains(dpf)))
                    hTgt = &t;
                if (!horizontal && (vDragging ? t.hitId == grabbedV
                        : t.rect.contains(dpf)))
                    vTgt = &t;
            }
            // The owner and kind of a bar target the scan above found.
            size_t barOwnerOf(in HoverTarget* t, out bool onFence)
            {
                size_t barOwner;
                bool horizontal;
                cast(void) vm.hits.barOf(t.hitId, barOwner, horizontal, onFence);
                return barOwner;
            }

            // (Hover-while-foreign-owned is gated inside the machine now —
            // STM11 covers hover as well as the press, for every bar.)
            if (hTgt !is null && !vDragging)
            {
                bool onFence;
                const owner = barOwnerOf(hTgt, onFence);
                if (!onFence)
                {
                    auto sv = &vm.activateBar(ViewerModel.tableBarKey(owner));
                    const e = vm.tableExtent(owner);
                    const cur = vm.tableScrollAt.get(owner,
                        TableScroll(owner, 0, 0));
                    inp.capture = sv.stepH(inp.capture, capFenceSb,
                        true,
                        ScrollPointer(over: hTgt.rect.contains(dpf),
                            pressed: clickPressed(),
                            released: inp.fin.leftReleased,
                            trackPos: dpf.x - hTgt.rect.x),
                        cur.x, ScrollExtents(e.content, e.viewport,
                            hTgt.rect.width));
                    if (sv.h.dragging && clickPressed())
                        copyClicked = true; // a bar press is not a selection
                    if (sv.h.offset != cur.x)
                        vm.setTableScroll(owner, sv.h.offset, cur.y);
                }
                else
                {
                    auto sv = &vm.activateBar(ViewerModel.fenceBarKey(owner));
                    const e = vm.fenceExtent(owner);
                    const cur = vm.fenceScrollAt.get(owner,
                        FenceScroll(owner, 0, 0));
                    // The semantic target is exactly the corner-free track.
                    inp.capture = sv.stepH(inp.capture, capFenceSb,
                        true,
                        ScrollPointer(over: hTgt.rect.contains(dpf),
                            pressed: clickPressed(),
                            released: inp.fin.leftReleased,
                            trackPos: dpf.x - hTgt.rect.x),
                        cur.x, ScrollExtents(e.widest, e.innerW,
                            hTgt.rect.width));
                    if (sv.h.dragging && clickPressed())
                        copyClicked = true; // a bar press is not a selection
                    if (sv.h.offset != cur.x)
                        vm.setFenceScroll(owner, sv.h.offset, cur.y);
                }
            }
            else if (vTgt !is null)
            {
                bool onFence;
                const owner = barOwnerOf(vTgt, onFence);
                if (!onFence)
                {
                    auto sv = &vm.activateBar(ViewerModel.tableBarKey(owner));
                    const e = vm.tableExtent(owner);
                    const cur = vm.tableScrollAt.get(owner,
                        TableScroll(owner, 0, 0));
                    inp.capture = sv.stepV(inp.capture, capFenceSb,
                        true,
                        ScrollPointer(over: vTgt.rect.contains(dpf),
                            pressed: clickPressed(),
                            released: inp.fin.leftReleased,
                            trackPos: dpf.y - vTgt.rect.y),
                        cur.y, ScrollExtents(e.lines, e.shownLines,
                            vTgt.rect.height));
                    if (sv.v.dragging && clickPressed())
                        copyClicked = true;
                    if (sv.v.offset != cur.y)
                        vm.setTableScroll(owner, cur.x, sv.v.offset);
                }
                else
                {
                    auto sv = &vm.activateBar(ViewerModel.fenceBarKey(owner));
                    const e = vm.fenceExtent(owner);
                    const cur = vm.fenceScrollAt.get(owner,
                        FenceScroll(owner, 0, 0));
                    inp.capture = sv.stepV(inp.capture, capFenceSb,
                        true,
                        ScrollPointer(over: vTgt.rect.contains(dpf),
                            pressed: clickPressed(),
                            released: inp.fin.leftReleased,
                            trackPos: dpf.y - vTgt.rect.y),
                        cur.y, ScrollExtents(e.lines, e.shownRows,
                            vTgt.rect.height));
                    if (sv.v.dragging && clickPressed())
                        copyClicked = true;
                    if (sv.v.offset != cur.y)
                        vm.setFenceScroll(owner, cur.x, sv.v.offset);
                }
            }
            // The pointer left a bar: a dead step drops its hover (a grab
            // never lands here — the grabbed bar stays the target above).
            if (auto sv = vm.activeBar())
            {
                if (hTgt is null && sv.h.hovered)
                    inp.capture = sv.stepH(inp.capture, capFenceSb,
                        false, ScrollPointer(), 0, ScrollExtents(1, 1, 1));
                if (vTgt is null && sv.v.hovered)
                    inp.capture = sv.stepV(inp.capture, capFenceSb,
                        false, ScrollPointer(), 0, ScrollExtents(1, 1, 1));
            }
            // Hover/grab transitions repaint the thumbs' accent feedback.
            vm.syncFenceHot();
        }


        // The fence copy affordance: the header band is the hit target (its
        // source-anchored id resolves the fence body); a click copies and the
        // ✔ glyph — part of the widget tree — holds for the flash duration.
        // (Views without hit targets — raw, twoslash — have an empty list.)
        {
            const mp = inp.fin.pos;
            const dp = Point(contentColOf(cast(int) mp.x, gutterPx, cellW, dhx, pinned),
                cast(int)(vm.top + cast(long)((mp.y - docY0) / cellH)));
            if (mp.x >= gutterPx && clickPressed())
                foreach_reverse (ref const tgt; vm.targets)
                {
                    if (!tgt.rect.contains(dp))
                        continue;
                    // Both fold affordances, one path: the gutter's icon cell
                    // and the folded placeholder's inline marker carry the same
                    // `hits.fold[key]` id, so the column needs no hit test of
                    // its own (it used to have one, keyed on pixels).
                    size_t at;
                    if (vm.hits.fold.indexOf(tgt.hitId, at))
                    {
                        vm.folds = vm.folds.toggled(at);
                        vm.rebuild();
                        copyClicked = true; // not a selection either
                        break;
                    }
                    if (vm.hits.codeTab.indexOf(tgt.hitId, at))
                    {
                        vm.activateCodeTab(at);
                        copyClicked = true; // not a selection either
                        break;
                    }
                    if (vm.hits.fence.indexOf(tgt.hitId, at))
                    {
                        const bodyStart = at;
                        foreach (ref const f; vm.fences)
                            if (f.body.start == bodyStart)
                            {
                                // The body as CODE (a quoted fence's `> `
                                // prefixes dropped), from the DISPLAYED
                                // document's model.
                                auto fbody = f.text;
                                // Match the selection copy mode (SEL7).
                                const txt = (cm.ansiStrip && f.isAnsi)
                                    ? stripSgr(fbody) : fbody;
                                copyToClipboard(txt);
                                flash.copiedFlash = Timeline.triggered(copiedCfg);
                                flash.copiedShown = true;
                                copyClicked = true;
                                vm.markCopied(bodyStart); // header shows the ✔
                                break;
                            }
                        break;
                    }
                    // The whole-table copy button in the top-border cutout
                    // (TBL6): serialize the full grid per `--table-copy`.
                    if (vm.hits.tableCopy.indexOf(tgt.hitId, at))
                    {
                        const spanStart = at;
                        const ti = vm.tableIndexOfSpan(spanStart);
                        if (ti >= 0)
                        {
                            const dims = vm.tableDims(ti);
                            TableRegion reg = {
                                rowLo: 0, colLo: 0,
                                rowHi: dims.rows ? dims.rows - 1 : 0,
                                colHi: dims.cols ? dims.cols - 1 : 0,
                            };
                            const(char)[] cellText(size_t r, size_t c)
                            {
                                foreach (ref const mc; vm.cellList)
                                    if (mc.table == ti && mc.row == r
                                        && mc.col == c
                                        && mc.span.end <= vm.source.length)
                                        return vm.source[mc.span.start
                                            .. mc.span.end];
                                return "";
                            }
                            const txt = serializeGridCopy(dsvCopy, reg,
                                dims.rows, dims.cols, &cellText, cm.tableFmt);
                            if (txt.length)
                                copyToClipboard(txt);
                            flash.copiedFlash = Timeline.triggered(copiedCfg);
                            flash.copiedShown = true;
                            copyClicked = true;
                            vm.markTableCopied(spanStart); // cutout shows ✔
                        }
                        break;
                    }
                }
        }

        // Mouse selection (both views). `hitAt` classifies the cursor: over a
        // table → a grid cell (`TBL`); else a source byte span (`SEL`) — a
        // char point for prose/code (through the identity channel on the
        // widget path), or a decoration row's whole source span.
        struct Hit { bool ok, table; long lo, hi; int tableIdx; GridHit cell; }
        Hit hitAt(float mx, float my)
        {
            Hit h;
            if (my < 0)
                return h;
            const cx = contentColOf(cast(int) mx, gutterPx, cellW, dhx, pinned);
            const cy = vm.top + cast(long)((my - docY0) / cellH);
            if (mx < gutterPx || cy < 0 || cy >= cast(long) vm.rows.length)
                return h; // left of the content (tree/gutter) hits nothing
            const p = Point(cx, cast(int) cy);
            const off = sourceOffsetAt(vm.tree, vm.frames, p);
            // Inside a keyed table cell: a grid hit (2-D drag.regime anchor),
            // with the char offset relative to the cell's source span.
            foreach (ref const kr; vm.cells)
                if (kr.rect.contains(p))
                {
                    const cellStart = kr.key - vm.tableKeyBase;
                    foreach (mi, ref const mc; vm.cellList)
                        if (mc.span.start == cellStart)
                        {
                            h.table = true;
                            h.tableIdx = mc.table;
                            h.cell = GridHit(mc.row, mc.col,
                                off >= cast(long) cellStart
                                    ? cast(size_t)(off - cellStart) : 0);
                            h.lo = h.hi = off >= 0 ? off : cast(long) cellStart;
                            h.ok = true;
                            return h;
                        }
                    break;
                }
            if (off >= 0) // char-precise content
            {
                h.ok = true;
                h.lo = h.hi = off;
                return h;
            }
            // Decoration under the cursor (band/border/pre-styled ANSI):
            // fall back to the row's whole source span (block-granular).
            if (vm.rows[cast(size_t) cy].srcStart != size_t.max)
            {
                h.ok = true;
                h.lo = cast(long) vm.rows[cast(size_t) cy].srcStart;
                h.hi = cast(long) vm.rows[cast(size_t) cy].srcEnd;
            }
            return h;
        }

        // INS6 source→tree, the picker half (DevTools' semantics): while the
        // `⌕` chip is armed, hovering the document walks the tree live, and a
        // left click DISARMS it — the reader has chosen that node, and every
        // later mouse move must leave it alone.
        if (pn.inspVisible && pn.insp.picking && inp.mode == Mode.normal)
        {
            const smp = inp.fin.pos;
            if (!(pn.treeVisible && smp.x < treeCols * cellW)
                && smp.x < docRightPx())
            {
                const hit = hitAt(smp.x, smp.y);
                if (hit.ok && hit.lo >= 0
                    && cast(size_t) hit.lo != pn.insp.lastSyncOffset)
                {
                    pn.insp.lastSyncOffset = cast(size_t) hit.lo;
                    pn.insp.selectAt(cast(size_t) hit.lo);
                    syncInspectorExtent();
                }
                if (clickPressed())
                    pn.insp.picking = false;
            }
        }

        {
            const mp = inp.fin.pos;
            const overTree = pn.treeVisible && mp.x < treeCols * cellW;
            if (auto sv = vm.activeBar())
            {
                sv.easeH(caps, window.frameSeconds);
                sv.easeV(caps, window.frameSeconds);
            }
            // A row click is not a drag, so it takes no id — it only needs
            // the pointer to be unowned. Focus is NOT set here: the press
            // already moved it to the pane it landed in, which is the
            // container's click-to-focus (DCK6).
            if (overTree && dockPressPane == treePane && !dockPressConsumed
                && inp.capture.isFree && clickPressed())
            {
                // The container answers which of the pane's CONTENT cells
                // this is (DCK11) — the row cannot drift from the header
                // above it, and a screenshot could never have told us if
                // it had.
                Point tcell;
                const inTree = pn.dock.contentCell(
                    Point(cast(int)(mp.x / cellW), cast(int)(mp.y / cellH)),
                    treePane, tcell);
                const row = pn.tree.top + tcell.y;
                if (inTree && row >= 0 && row < cast(long) pn.tree.rows.length)
                {
                    const again = row == pn.tree.sel;
                    pn.tree.sel = row;
                    pn.tree.clamp();
                    if (again)
                        activateTree();
                }
            }
            // A click on a collapsed `\u2026` in the open popup opens that one run.
            // The popup's geometry is last frame's, which is what the reader
            // aimed at; keys are cell-relative to the box.
            bool popupClicked;
            if (popupRouted && pop.havePopup && pop.popupKeys.length && clickPressed()
                && mp.x >= pop.hotPopup.x && mp.x <= pop.hotPopup.x + pop.hotPopup.width
                && mp.y >= pop.hotPopup.y && mp.y <= pop.hotPopup.y + pop.hotPopup.height)
            {
                popupClicked = true; // never a selection, hit or miss
                const k = keyAt(pop.popupKeys,
                    Point(cast(int)((mp.x - pop.hotPopup.x) / cellW),
                        cast(int)((mp.y - pop.hotPopup.y) / cellH)));
                if (k != 0)
                {
                    const r = abbrevRegion(k);
                    pop.expandedRegions[r] = !pop.expandedRegions.get(r, false);
                }
            }
            // Levels, not edges (`HST17`): a drag that stops moving still
            // gets no event when Shift goes down, so this is a reading the
            // host takes each frame, not something folded from `evBuf`.
            const shiftMod = h.modifiers.shift;
            const altMod = h.modifiers.alt;
            // The format-preview ruler drag (`RUL2`/`RUL4`): a press on the
            // ruler captures the pointer under its own id (`STM11`); the
            // drag retargets the width live (the session's machine coalesces
            // and clamps); the release is the central one every affordance
            // shares. Claimed BEFORE the selection arm, so a ruler press can
            // never also start a selection.
            if (clickPressed() && dockPressPane == docPane && !dockPressConsumed
                && inp.capture.available(capFormatRuler)
                && formatPreviewRulerPointer(vm, PointerAction.press, rulerColF()))
                inp.capture = inp.capture.capturedBy(capFormatRuler);
            else if (formatPreviewRulerDragging(vm))
                formatPreviewRulerPointer(vm,
                    inp.fin.leftReleased ? PointerAction.release : PointerAction.drag,
                    rulerColF());
            // The five-term negation chain this replaces was the clearest
            // instance of the allow-list defect: every new draggable had to be
            // added here, and to every other affordance's condition. A popup
            // click is not a draggable — it consumes the press outright.
            if (selectStartPressed() && dockPressPane == docPane
                && !dockPressConsumed
                && !copyClicked
                && !popupClicked && inp.capture.available(capSelection))
            {
                // The lifecycle decisions live on the state (`gui_state`,
                // tested); what stays here is the capture, which is the
                // frame's to take.
                const phit = hitAt(mp.x, mp.y);
                // `DSS1` via the mouse: a header-row hit on a data column
                // cycles that column's sort (Shift appends); body cells fall
                // through to selection, exactly as in the TUI.
                if (dsvCopy.present && phit.table && phit.cell.row == 0
                    && phit.cell.col > 0)
                {
                    dsvBrowser.cycleSort(cast(uint)(phit.cell.col - 1),
                        shiftMod);
                    applyDsvBrowser();
                }
                else if (drag.begin(phit))
                    inp.capture = inp.capture.capturedBy(capSelection);
            }
            if (drag.selecting && inp.fin.leftDown)
                drag.extend(hitAt(mp.x, mp.y), shiftMod, altMod);
            if (inp.fin.leftReleased)
                drag.selecting = false;
        }
        geom = FrameGeom(
            cellW: cellW, cellH: cellH, screenW: screenW, screenH: screenH,
            visibleRows: visibleRows, screenCols: screenCols, screenRows: screenRows,
            docRows: docRows, docY0: docY0, hdrY: hdrY,
            gcols: gcols, gutterPx: gutterPx, docRight: docRightPx(),
            rightPad: rightPad, dhx: dhx, pinned: pinned,
            total: total, topLine: topLine, maxTop: maxTop,
            treeTopRows: treeTopRows, treePaneRows: treePaneRows,
            treeMaxTop: treeMaxTop,
            inputMode: inputMode, kctx: kctx,
            touch: touchTarget, barTree: barTree, barFrames: barFrames,
            toolbarY: toolbarY,
        );

        // An arm that draws only when asked (the native one, `HST16`) must be
        // asked for what this frame leaves unfinished. Input is handled after
        // the layout the paint half reads was taken, so a key that opened the
        // search line or a tap that toggled the tree shows on the next frame;
        // and the bars ease, the toast and the copy flash fade, and the CRT
        // animates over several. A frame that took input asks for frames
        // until the easing has settled; an animation asks while it runs. An
        // arm drawing at a fixed cadence (raylib's) draws them anyway.
        static if (__traits(hasMember, H, "requestFrame"))
        {
            if (hadInput)
                settleUntil = MonoTime.currTime + settleAfterInput;
            if (MonoTime.currTime < settleUntil || crt.enabled || vm.layoutPending
                || flash.toast.visible || flash.copiedFlash.visible || pop.fade.visible
                || pop.trig.wakeAfter(nowMs()) != long.max)
                h.requestFrame();
        }
        return true;
    }

    // The setup phase (`HST19`): the arm has opened the window and settled the
    // face set on a cell size, so the layout that must exist before the first
    // frame can finally be built against a real surface. Every statement below
    // ran inline before the loop; what moved is only the point at which there
    // is something to measure.
    void setupPhase(H)(ref H h)
    {
        // A window and a face set exist on the windowed arm alone, and `run`
        // type-checks the callbacks against every arm it could dispatch to —
        // so the terminal instantiation must compile even though hue's `main`
        // never reaches it (`--tui`, `--html` and `--ansi` are dispatched
        // before a loop is asked for at all).
        version (HueGuiVulkan)
            enum windowed = is(typeof(h.canvas()) : NativeCanvas*);
        else
            enum windowed = __traits(compiles, { auto w = &(h.window()); });
        static if (windowed)
        {
            version (HueGuiVulkan)
                surface = GuiSurface((() @trusted => &h)());
            else
                surface = GuiSurface(&(h.window()), h.canvas.fonts, h.canvas.fx,
                    (() @trusted => &buf)());
            // What the target's input offers, now that it is open: a
            // touchscreen puts up the action bar and the soft keyboard.
            caps = surface.capabilities;
            pop.trig = TwoslashTrigger.on(caps, frameClock: true);

            // The registry the CRT's id resolves in, bound once: the host
            // borrows it for the run.
            auto fxP = (() @trusted => &fxRegistry)();
            h.effects(fxP, vm.pageFg);
            // `DBG1`: a capture of an animated effect is reproducible only if
            // its clock is. The host pins it for every effect, the CRT's
            // jitter, roll and flicker included.
            static if (__traits(hasMember, H, "pinEffectClock"))
                if (capture.screenshotPath.length)
                    h.pinEffectClock(1.0f);
        }

        pn.tree.chromeRows = 0; // the GUI pane is all tree rows
        pn.tree.headerRows = 0;
        pn.tree.root = treeRoot.length ? treeRoot
            : (docPath.length ? dirName(docPath) : ".");
        // The frames must exist before the first layout: everything below reads
        // the document pane's width through the container, and an unarranged
        // container reports nothing.
        arrangePanes();
        applyTheme(vm.themeIdx); // resolves the theme before the first document
        vm.anchorMode = scrollAnchor; // `NAV5`: what a resize re-finds
        // `NUM2`: the CLI's initial state for the line-number channel, which
        // the model owns now that the column lives in the widget tree.
        // The channel selection first, then `--line-numbers` as the shorthand
        // layered over it (`GUT5`).
        if (!vm.setGutterChannels(gutter))
            warning(i"unknown gutter channel in `$(gutter)`; showing what was recognized");
        vm.lineNumbers = vm.lineNumbers && lineNumbers;
        vm.setDocument(title, dsvNote.length ? dsvNote
            : set !is null && !set.empty ? set.current.summary : "",
            source, events, preview, twoslash, docLang, initialDiff,
            initialDiffSides, initialDiffSession, DiffEmphasis.init,
            initialCoverage, initialHasCoverage);
        vm.docPath = docPath;
        // `FMV8`: --format-preview starts the session on the opening file.
        if (formatPreview)
            if (const msg = formatPreviewStart(vm, formatWidth, formatterName))
                showToast(msg);
        // A markdown file opens in preview by default; Tab toggles to the raw
        // highlighted-source view. The capture's preview pin ("0") fixes the
        // initial mode for deterministic goldens.
        if (capture.preview == "0" && vm.showPreview)
        {
            vm.showPreview = false;
            vm.rebuild();
        }
        if (initialLine > 0)
        {
            const startLine = initialLine > 0 ? initialLine - 1 : 0;
            if (startLine < vm.lineStarts.length)
                vm.materializeAt(vm.lineStarts[startLine]);
            const targetVisual = vm.visualOfSrc(startLine);
            vm.scrollTo(targetVisual);

            import source_loc : SourceLoc;
            const loc = SourceLoc("", initialLine, initialCol, initialEndLine, initialEndCol);
            size_t sByte, eByte;
            if (loc.byteRange(vm.source, vm.lineStarts, sByte, eByte))
            {
                drag.regime = Regime.text;
                drag.anchorLo = sByte;
                drag.anchorHi = sByte;
                drag.headLo = eByte;
                drag.headHi = eByte;
            }
        }
        else
            vm.scrollTo(initialTop);
        if (docPath.length)
            pn.tree.reveal(docPath);

        // The document hue opened with (a payload target needs no oracle).
        if (docPath.length)
            startLive(docPath, vm.tw.code.length != 0);
        startDiffTypes();

        // Debug/CI: the tree-sitter panel, open before the first frame — the
        // pane arrangement (its scrollbar beside the document's) is only
        // visible in a photograph.
        if (capture.inspect)
            toggleInspectorPane();

        // Debug/CI: a preselected search (highlights + jump to the first match)
        // so a golden capture exercises the match overlay.
        if (capture.search.length)
        {
            // The query is set with the bar closed, as a golden expects.
            inp.open(Mode.search);
            cast(void) inp.type(capture.search);
            inp.mode = Mode.normal;
        }
        if (inp.query.length)
        {
            vm.search(inp.query);
            if (vm.matches.length)
            {
                vm.materializeAt(vm.matches[0].start);
                vm.scrollTo(vm.visualOfMatch(vm.matches[0]));
            }
        }

        // Debug/CI: the lantern seed opens the guide's pending path at once, so a
        // golden capture can hold the panel open — there is otherwise no way to
        // photograph something that only exists between two keystrokes. An empty
        // (but set) value shows the root listing.
        if (capture.lanternSet)
        {
            foreach (ch; capture.lantern)
                pn.lantern.pending ~= Chord(key: Key.char_, ch: ch);
            pn.lantern.shown = true;
        }

        // Debug/CI: the picker seed opens the fuzzy file picker with a typed
        // prompt, for the same reason — a golden capture cannot press
        // `<leader>ff`. An empty (but set) value ranks the whole corpus.
        if (capture.pickerSet)
        {
            openFilePicker();
            foreach (ch; capture.picker)
                cast(void) filePicker.get.handleKey(KeyEvent(Key.char_, ch));
        }

        // Debug/CI: the settings pane, open before the first frame, with the
        // seed's keys typed — the modal's scroll geometry only exists while
        // it shows.
        if (capture.settingsSet)
        {
            openSettingsPane();
            foreach (ch; capture.settings)
                cast(void) settingsPane.handleKey(KeyEvent(Key.char_, ch));
        }

        // Debug/CI: the explorer's live filter, open with the seed typed —
        // its input line has a toolbar row of its own under the header.
        if (capture.treeFilterSet && pn.treeVisible)
        {
            pn.treeFocused = true;
            pn.tree.filterStart();
            pn.tree.filterText(capture.treeFilter);
        }

        // Debug/CI: the prompts and notices that otherwise only exist
        // between keystrokes — the search line, and a toast.
        if (capture.searchOpen)
            inp.mode = Mode.search;
        if (capture.toast.length)
            showToast(capture.toast, success: true);
    }

    // The loop is the host's (`HST1`). Its ticker arm IS the code hue used to
    // carry: park in the ring until the frame deadline, dispatch whatever
    // completed there, skip missed frames rather than replay them — and fall
    // back to raylib's own pacing where no ring exists (Android's app seccomp
    // blocks io_uring). `Sched`, `pumpUntilFrame` and the `targetFps: 0`
    // handshake are deleted here because they exist there, once, for every
    // application.
    //
    // The three phases are the ones the frame was already cut into: `handle`
    // collects the drain the view half folds, `present` is the view half, and
    // `draw` is the paint half — inside the arm's bracket (`HST13`), which is
    // the only place a canvas call is valid.
    BackendPolicy policy = { forceGui: true, displayPresent: true };
    final switch (run!(
        (ref h) {
            // Ending the run is a value the view half returns; the host is
            // told twice on purpose — `quit` stops the loop, and `skipFrame`
            // keeps the bracket from opening for a frame nobody asked for.
            if (!stepFrame(h, geom))
            {
                h.quit();
                h.skipFrame();
            }
        },
        (ref h, in Event e) {
            Event admitted;
            if (admitEvent(e, admitted))
                evBuf ~= admitted;
        },
        (ref h) { paintWindowFrame(geom); },
        setupPhase,
    )(cfg, policy))
    {
        case RunOutcome.ok:
            return 0;
        case RunOutcome.openFailed:
            // The arm has said why, just above: no window system, no device,
            // no font, or a scripted run that presented nothing.
            stderr.writeln("hue --gui: the window did not open");
            return 1;
        case RunOutcome.prepareFailed: // no prepare phase
            return 1;
        case RunOutcome.noBackend:
        case RunOutcome.notInteractive:
            stderr.writeln("hue --gui: this build has no window backend");
            return 1;
    }
    }
    }
}

/// The source (physical) line containing byte `off` — a binary search over the
/// line-start offsets (the preview gutter's row → line number mapping).
private size_t srcLineOf(scope const size_t[] lineStarts, size_t off)
    @safe pure nothrow @nogc
{
    size_t lo = 0, hi = lineStarts.length;
    while (lo + 1 < hi)
    {
        const mid = (lo + hi) / 2;
        if (lineStarts[mid] <= off)
            lo = mid;
        else
            hi = mid;
    }
    return lo;
}

/// An RGB triple as a raylib color with an explicit alpha (for overlays).

/// The floating hover popup, built from the shared `viewHoverPopup` widget view
/// (surface panel + docs + `@param` chips — the same chrome as the TUI/HTML) and
/// painted through `RaylibCanvas`. The type signature renders as resolved
/// syntax-colored spans (`signatureSpans`) inside the widget model itself, so
/// nothing overpaints the toolkit's output.
private PixelRect drawPopup(ref GuiSurface surface,
    in TwoslashReturn tw, size_t nodeIndex, float x, float y, int cellW, int cellH,
    in ResolvedTheme theme, ref TsConfigCache cache, in Palette pal,
    RgbColor pageFg, RgbColor pageBg, int availCells,
    ExpandedRegions expanded, out KeyTarget[] keys) @system
{
    import sparkles.twoslash.render_widgets : effectivePopupWidth,
        HoverViewOptions, signatureSpans;
    import sparkles.ui.geometry : Rect, Size;
    import sparkles.ui.overlay.place : Adjust, place, PlaceRequest;

    // Render JSDoc docs as markdown (bold/italic/code/links/lists/fences), via the
    // grammar registry — falls back to plain lines without it.
    auto sig = signatureSpans(cache, tw.effectiveLanguage,
        (() @trusted => &theme)(), pageFg,
        withoutQuickinfoPrefix(tw.nodes[nodeIndex].text));
    // The docs are markdown, and the theme + fence highlighter are the ones
    // the preview uses — so a fence in a tooltip gets the same chrome as one
    // in the document, including the `unittest` label on a runnable example.
    import sparkles.source_view.markdown : highlightedFenceRenderer,
        MdViewTheme;

    auto tree = viewHoverPopup(tw, nodeIndex, cache.registry,
        HoverViewOptions(maxWidth: effectivePopupWidth(pal, availCells),
            sigSpans: sig, expanded: expanded, nodeKey: nodeIndex + 1,
            mdTheme: MdViewTheme.derive(theme, pageFg, pageBg),
            fenceRenderer: highlightedFenceRenderer(&cache,
                (() @trusted => &theme)(), pageFg)));
    // A lazy hover span (live types: the underline is up, the type has not
    // arrived yet) views as an EMPTY tree — there is nothing to lay out, and
    // the zero rect tells the caller there is no popup to keep the pointer in.
    if (!tree.nodes.length)
        return PixelRect(x, y, 0, 0);
    auto frames = layout(tree);
    auto ops = buildDisplayList(tree, frames, pal, pageFg, pageBg);

    // A popup anchored near the right edge slides left rather than being
    // squeezed into a two-word column (`PLC4`). The solve runs in cells, here
    // relative to the anchor's cell: the boundary is the whole cells left of
    // it and `availCells` to its right, so the popup stops at the window edge.
    const box = frames[tree.root].rect;
    float px = x;
    if (availCells > 0)
    {
        const leftCells = cast(int)(x / cellW);
        const g = place(PlaceRequest(anchor: Rect(0, 0, 1, 1), content: Size(box.width, box.height),
            adjust: Adjust.slide), Rect(-leftCells, 0, leftCells + availCells, box.height + 1));
        px = x + g.rect.x * cellW;
    }

    auto canvas = surface.canvasAt(px, y);
    paint(canvas, ops);

    // Where each collapsible run landed, in cells relative to the popup — the
    // caller turns a click into the region under it.
    keys = keyTargets(tree, frames);

    // The popup's on-screen rect (px), for the caller's pointer hysteresis —
    // the drawn rect, not the anchor, or the pointer leaves a shifted popup
    // the moment it moves onto it.
    return PixelRect(px, y, cast(float)(box.width * cellW),
        cast(float)(box.height * cellH));
}


/// The widest entry name in cells — the index view's summary column offset.
private size_t maxNameCols(scope const SourceEntry[] entries) @safe pure nothrow
{
    size_t w;
    foreach (ref const e; entries)
        if (e.name.length > w)
            w = e.name.length;
    return w;
}


// Transient-effect configs (STM6): the copy-✔ flash, the copy-mode toast, and
// the hover-underline fade — one Timeline machine, three configurations. The
// TUI runs the same machine with `holdUntilDismissed` (no frame clock).
private enum copiedCfg = Timeline.Config(holdMs: 1200);
private enum toastCfg = Timeline.Config(holdMs: 1600);
// Hover-opened, so it holds until dismissed (`TRG13`).
private enum fadeCfg = revealTimeline(Timeline.Config(fadeInMs: 300), twoslashTriggers);

/// A frame duration in Timeline milliseconds. Takes the seconds rather than
/// reading a clock, so it stays a pure conversion and the window stays the one
/// thing that knows how long a frame took.
// The monotonic clock in milliseconds: hover intent's deadlines are on it.
private long nowMs() @safe nothrow @nogc => (MonoTime.currTime - MonoTime.zero).total!"msecs";

private int frameMs(float seconds) @safe pure nothrow @nogc
    => cast(int)(seconds * 1000);

/// Formats `v` into a thread-local buffer as decimal digits (no allocation).
private char[] uintToBuf(size_t v) @safe nothrow
{
    static char[20] buf;
    if (v == 0)
    {
        buf[0] = '0';
        return buf[0 .. 1];
    }
    size_t i = buf.length;
    while (v)
    {
        buf[--i] = cast(char)('0' + v % 10);
        v /= 10;
    }
    return buf[i .. $];
}

/// Copies `s` into `buf` with a trailing NUL, returning the NUL-terminated
/// slice (excluding the NUL) that raylib's `DrawTextEx` can read directly.
private const(char)[] cstrOf(ref SharedBuffer!(char, 4096) buf, scope const(char)[] s) @safe
{
    buf.clear();
    buf.writeStringz(s);
    return buf[][0 .. $ - 1];
}
/// `true` iff this frame's keys include `k` — the edge query the input-mode
/// blocks want, over the drained stream rather than a second poll.
private bool hasKey(scope const KeyEvent[] keys, Key k) @safe pure nothrow @nogc
{
    foreach (e; keys)
        if (e.key == k)
            return true;
    return false;
}
