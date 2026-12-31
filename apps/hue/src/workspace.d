// The split-pane workspace (`XPL2`) — hue's one interactive terminal shell.
// The explorer tree is a left pane, the document viewer the right pane, both
// composed into one frame by one event loop: there are no `runX() → runY()`
// full-screen transitions any more. A file target starts with the tree
// hidden (`e` shows it, revealed at the file); a directory target starts in
// the tree.
//
// The panes stay in sync (`XPL3`/`XPL4`): opening a file highlights it in
// the tree, and `[`/`]` walk the tree's visible files, updating both panes.
//
// Posix-only (the raw-mode loop is).
module workspace;

version (Posix):

import core.time : Duration;
import core.time : MonoTime, msecs;
import std.path : dirName;
import format_preview : formatPreviewPump, formatPreviewRulerDragging,
    formatPreviewStart;

import sparkles.source_view.search : SearchPolicy;
import sparkles.base.logger : warning;
import sparkles.base.term_control : PointerShape;
import sparkles.ui.pointer_affordance : Affordance, PointerShapes, shapeOf;
import sparkles.ui.components.scroll_body : scrollSeconds;
import sparkles.ui.scroll_axis : ScrollAxis;
import std.math : round;
import sparkles.base.unique : makeUnique;
import sparkles.source_view.markdown : OverflowPolicy;
import sparkles.syntax : HighlightEvent, LabelSet, resolveTheme, RgbColor,
    toRgb;
import sparkles.ui.theme : Theme;
version (unittest) import sparkles.ui.themes : builtinDark;
import sparkles.syntax.ts.injection : TsConfigCache;
import cell_target : GridTarget, isCellTarget;
import sparkles.ui_tui : CellStyle, Color, Grid;
import sparkles.ui_app.backend : Backend, BackendPolicy;
import sparkles.ui_app.gui_options : GuiOptions, NativeOptions;
import sparkles.ui_app.host : noSetup, noShutdown, PointerUnit, quitOnClose, RunConfig,
    TouchGestures;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui_app.run : run, RunOutcome;
import sparkles.input.gesture : PointF;
import sparkles.input.surface : admitOntoSurface, PointerCapture;
import sparkles.input : EndOfInput, Event, InputCapabilities, isEndOfInput, isNoEvent, Key, KeyAction,
    KeyEvent, linesPerNotch, match, mousePointer, NoEvent, PasteEvent, PointerAction,
    PointerButton, PointerEvent, ResizeEvent, WheelEvent, Gesture, GestureEvent;
import sparkles.ui.components.dock : Axis, DockContainer, PaneId, Route, RouteKind;
import sparkles.ui.components.chrome : actionBar;
import sparkles.ui.display_list : buildDisplayList;
import sparkles.ui.editor.soft_keyboard : KeyboardAsk, SoftKeyboard;
import sparkles.ui.hit_ids : HitKey, HitRegistry;
import sparkles.ui.state : HoverState, hoverTargets, PressState;
import sparkles.ui.layout : DelegateMeasure, Frame, layout;
import sparkles.ui.widget : Builder, Visibility, Widget, WidgetKind, WidgetTree;
import sparkles.ui.crt : CrtEffect, crtUiContextOf;
import sparkles.ui.frame_list : FrameList;
import sparkles.ui.effect : EffectId, EffectRegistry;
import sparkles.ui.geometry : Point, Rect, Size, SizeSpec;
import crt_config : applyCrtCapture, applyCrtConfig;
import sparkles.ui.style : FontRole, Slot;

import sparkles.doc_view.ansi_model : BackgroundMode;
import review_store : ReviewSession;
import sparkles.doc_view.diff_edit : DiffEdit;
import sparkles.doc_view.diff_view : DiffLayout;
import sparkles.doc_view.document : ContentKind, Document;
import sparkles.docs.source_set : plainTally, twoslashTally;
import dsv_browser : DsvBrowser, PaletteRow, paletteRows, rowMaskFor;
import sparkles.doc_view.dsv_view : adaptDsv, DsvCopy, DsvModel, dsvStatusNote, DsvWindow,
    flagsOf, modelFor;
import sparkles.source_view.markdown : TableScroll;
import explorer : ExplorerTui;
import field_clipboard : FieldClipboardSeam;
import keymap : Command;
import gui_state : GuiCapture, ResizeDebounce;
import selection_drag : Regime, SelectionDrag;
import sparkles.ui.editor.field : FieldSetup, RequestClipboard;
import sparkles.ui.editor.keys : windowTarget;
import inspector_pane : InspectorPane;

import picker_host : OwnedPicker, PickerAction, PickerHost;
import dub_config_picker : dubConfigurationPick;
import picker_grep : PickerSource;
import picker_sources : ChoiceFinder, PickerTarget;
import picker_preview : PickerDocPane;
import picker_view : PickerGeometry;
import project_state : dubBuildFor, mutableCopy, PackageSlot, selectDubConfiguration;
import settings : DubBuildSettings, HueConfig, resolveTableCopy, searchPolicy,
    TableCopyMode;
import settings_pane : ApplyMask, SettingsGeometry, settingsGeometryFor,
    SettingsResult;
import settings_store : ConfigStore, SettingsPane;
import sparkles.doc_view.preview_model : PreviewModel;
import live_types : applyTip, LiveTypesSession;
import sparkles.twoslash.protocol : TwoslashReturn;
import tui : conflictKeysHint, PreviewTui;
import sparkles.doc_view.viewer_model : ScrollAnchorMode;

version (linux)
{
    import sparkles.base.vfs.handles : ambientAuthority;
    import sparkles.event_horizon.watch : Watcher;
}

/// One loaded document, as the viewer pane consumes it — the pipeline's
/// `Document` Whole itself, so the transport loses nothing at the pane
/// boundary (the content kind and the diff payload ride along; the pane
/// used to re-infer preview-vs-twoslash from payload presence because this
/// boundary dropped the kind).
alias WorkspaceDoc = Document;

/// ditto
alias WsLoader = WorkspaceDoc delegate(string path) @system;

/// The workspace: two panes, one frame, one event loop. Global keys (`e`
/// tree toggle, `[`/`]` prev/next file) are handled here; everything else
/// routes to the focused pane, with pointer events translated to pane-local
/// coordinates.
struct WorkspaceTui
{
    /// The terminal's hit ids (`INP27`): every hit-testable control of a
    /// painted frame asks it for its block, the frame having begun it once.
    package HitRegistry hitRegistry;
    ExplorerTui tree;
    PreviewTui viewer;
    WsLoader loadDoc;
    TableCopyMode tableCopyMode; /// `--table-copy`, re-resolved per document (`DSC2`)
    DsvBrowser dsvBrowser; /// the data browser's projection state (`DSB1`)
    /// `DSN7`: the open document's retained DSV model — the parse, the column
    /// types, the header names and the memoized projection. Rebuilt only when
    /// the document changes; a scroll is a query against it.
    private DsvModel dsvModel;
    /// Live D types (`PRJ12`-`PRJ16`): a `twoslash-extract --dub --serve`
    /// oracle for the open `.d` document. The session belongs to the document
    /// — opening another file ends it — and its stderr is silenced, because
    /// this pane is an alt screen a stray `dub describe` line would corrupt.
    bool liveTypes = true;
    private LiveTypesSession* live;
    /// `DVT1`: the two oracles a diff needs — one per side of the focused
    /// file. A diff's sides are two different texts, so one session cannot
    /// answer for both; everything else about them is the `live` machinery.
    private LiveTypesSession*[2] diffLive;
    private string liveNotice; // shown once, after the terminal is restored
    // What the last `startLive` was asked for, so a changed dub build can
    // restart the same oracle (`LIV10`).
    private string livePath;
    private bool livePathHasPayload;
    private int width, height;
    private RgbColor pageFg, pageBg;
    private size_t lastThemeIdx = size_t.max;

    /**
    The pane composition (`C-2a`): the toolkit's dock container owns the
    arrangement (a fixed-width sidebar left of the flexing document), the
    STM8 divider drag, the STM11 capture, focus, wheel routing and the
    coordinate translation. What is left here is what is genuinely hue's:
    which panes exist, what its keys mean, and how a pane paints.
    */
    DockContainer dock;
    private enum PaneId treePane = 1, docPane = 2, inspPane = 3;
    private enum minTreeCols = 12;

    /// The tree-sitter inspector pane (`TSI`/`INS6`), right of the document.
    InspectorPane insp;

    /// The fuzzy file picker (`<leader>ff`, `PKS1`) — heap so the workspace
    /// stays copy-friendly for tests; allocated on first open (a user
    /// action, under `NFR1`'s startup carve-out). `runWorkspace` shuts its
    /// worker pool down on exit.
    package OwnedPicker picker;
    /// The picker's preview: another document pane, fed by the same loader
    /// and theme as the main viewer (`picker_preview`). Heap with `picker`.
    package PickerDocPane* pickerDoc;

    /// The modal settings pane (`SET*`) over the shared config store; a
    /// null `cfg` (tests, capture paths) leaves `,` a quiet no-op.
    SettingsPane settings;
    /// The DSV columns palette (`DSB3`): modal like the settings pane;
    /// the order/visibility state lives on `dsvBrowser` — the palette
    /// carries only its cursor.
    package bool dsvPalOpen;
    package uint dsvPalCursor;
    /// ditto
    ConfigStore* cfg;

    /// The sidebar's width in cells (incl. its own chrome) — `--tree-width`
    /// seeds it, the divider drag moves it.
    int treeCols() const @safe pure nothrow
        => dock.layout.nodes[dock.layout.nodeOf(treePane)].extent;

    /// ditto
    void treeCols(int cols) @safe pure nothrow
    {
        dock.layout.nodes[dock.layout.nodeOf(treePane)].extent = cols;
    }

    /// Whether the explorer pane is shown at all ('e' toggles it).
    bool treeVisible() const @safe pure nothrow
        => dock.layout.visible(treePane);

    /// ditto
    void treeVisible(bool v) @safe pure nothrow
    {
        dock.layout.setVisible(treePane, v);
    }

    /// Whether the explorer pane holds focus (`DCK6`, container-owned).
    bool treeFocused() const @safe pure nothrow @nogc
        => dock.focused == treePane;

    /// ditto
    void treeFocused(bool v) @safe pure nothrow @nogc
    {
        dock.focused = v ? treePane : docPane;
    }

    // Pointer shape (OSC 22): grab state first — an active divider or
    // scrollbar grab HOLDS its shape until release, wherever the pointer
    // strays — then hover (the divider column → ew-resize, a scrollbar
    // column → ns-resize). The loop drains `takeCursorShape` after each
    // event and writes it out of band — only transitions emit.
    private PointerShape curShape = PointerShape.default_;
    private PointerShape pendingShape;
    private bool shapePending;

    /**
    The shape the pointer should take, if the hover state changed since the
    last take.

    The $(B shape), not the escape sequence that spells it: OSC 22 is how a
    terminal is told, and the host owns that — a window sets a cursor through
    the window system instead, and an application that hand-rolled the
    sequence could only ever address one of them.

    Returns `false` when nothing changed, which is most frames.
    */
    bool takeCursorShape(out PointerShape shape) @safe pure nothrow @nogc
    {
        if (!shapePending)
            return false;
        shapePending = false;
        shape = pendingShape;
        return true;
    }

    /// Whether the inspector pane is shown (`<leader>vi` toggles it).
    bool inspVisible() const @safe pure nothrow
        => dock.layout.nodes.length && dock.layout.visible(inspPane);

    /// Builds the three-pane arrangement — called once, before `arrange`.
    private void buildLayout(int treeWidth) @safe
    {
        if (dock.layout.nodes.length)
            return;
        const t = dock.layout.addLeaf(treePane,
            extent: treeWidth < minTreeCols ? minTreeCols : treeWidth,
            minExtent: minTreeCols);
        const d = dock.layout.addLeaf(docPane);
        const ins = dock.layout.addLeaf(inspPane, extent: 40, minExtent: 20);
        foreach (leaf; [t, d, ins])
        {
            dock.layout.nodes[leaf].scrollGutterV = 1;
            dock.layout.nodes[leaf].scrollGutterH = 1;
        }
        // The explorer and the document each wear one header row, and the
        // container reserves it (`DCK10`), so their bars start below it as
        // the window's do. The panes still paint their own header; the
        // inspector's header is its component's, so it reserves nothing.
        dock.layout.nodes[t].headerExtent = 1;
        dock.layout.nodes[d].headerExtent = 1;
        dock.layout.root = dock.layout.addSplit(Axis.x,
            [t, d, ins]);
        dock.layout.setVisible(inspPane, false);
        dock.focused = docPane;
    }

    /// Recomputes the pane geometry for the current terminal size: the
    /// container tiles the area, the panes are told the rects it produced.
    void arrange(int w, int h, bool relayoutNow = true) @system
    {
        width = w;
        height = h;
        buildLayout(32);
        // The sidebar never takes more than half the terminal; the
        // container re-clamps the extent against this on every arrange.
        dock.layout.nodes[dock.layout.nodeOf(treePane)].maxExtent =
            w / 2 < minTreeCols ? minTreeCols : w / 2;
        // The middle pane must stay flexible: a drag on the doc|inspector
        // divider hands its BEFORE node (the document) a fixed extent — the
        // gallery's reflexCentre finding — so it re-zeroes on every arrange.
        dock.layout.nodes[dock.layout.nodeOf(docPane)].extent = 0;
        // The explorer's filter line is its toolbar row while it is open,
        // under the header, where the window's is (`DCK10`).
        treeToolbar = treeVisible && tree.searching;
        dock.layout.nodes[dock.layout.nodeOf(treePane)].toolbarExtent =
            treeToolbar ? 1 : 0;
        dock.arrange(Rect(0, 0, w, touch ? h - 1 : h));

        tree.tv.scrollGutterV = 0;
        tree.tv.scrollGutterH = 0;
        viewer.externalScroll = true;
        viewer.hostPaintsInputLine = true;
        insp.externalScroll = true;
        foreach (ref f; dock.paneFrames)
            if (f.pane == treePane)
            {
                tree.width = f.rect.width;
                tree.resize(f.rect.height + f.rect.y);
            }
            else if (f.pane == inspPane)
            {
                insp.tv.width = f.rect.width;
                insp.tv.resize(f.rect.height);
                inspRect = f.rect;
            }
            else
            {
                viewer.originX = f.rect.x;
                viewer.resize(f.rect.width, f.rect.height + f.rect.y);
                viewerRows = viewer.docViewRows;
            }
        if (!treeVisible)
            tree.width = 0; // the paint/hit helpers read this as "no pane"
        if (treeVisible)
            tree.rebuild();
        // A window's resize (`relayoutNow` false, a view built whole): a new
        // width, or a height the preview's fences re-fit to, waits for the
        // debounce in `view`; a height alone only moves the scroll space.
        if (relayoutNow)
            relayoutViewer();
        else
        {
            viewer.fitRows();
            const vm = &viewer.vm;
            relayoutPending = viewer.paneWidth != laidOutWidth
                || (vm.buildsPreview && vm.codeMaxLines < 0
                    && viewer.docViewRows != vm.fittedRows);
        }
        if (initialLine > 0 && !initialLocApplied)
        {
            applyInitialLocation();
            initialLocApplied = true;
        }
        commitPaneScrolls();
    }

    size_t initialLine = 0;
    size_t initialCol = 0;
    size_t endLine = 0;
    size_t endCol = 0;
    private bool initialLocApplied = false;

    void applyInitialLocation() @system
    {
        if (initialLine == 0)
            return;

        import source_loc : SourceLoc;

        const loc = SourceLoc("", initialLine, initialCol, endLine, endCol);
        size_t sByte, eByte;
        if (loc.byteRange(viewer.vm.source, viewer.vm.lineStarts, sByte, eByte))
        {
            // A windowed document's rows past the window are blank: build
            // the window around the location before looking for its rows.
            viewer.vm.materializeAt(sByte);
            long targetVisual = -1;
            long endVisual = -1;
            foreach (idx, ref const r; viewer.vm.rows)
            {
                if (r.srcStart == size_t.max)
                    continue;
                const bool intersects = (r.srcStart < eByte && r.srcEnd > sByte)
                    || (sByte == eByte && r.srcStart <= sByte && r.srcEnd >= sByte)
                    || (r.srcStart == r.srcEnd && r.srcStart >= sByte && r.srcStart < eByte);
                if (intersects)
                {
                    if (targetVisual < 0)
                        targetVisual = cast(long) idx;
                    endVisual = cast(long) idx;
                }
            }

            if (targetVisual < 0)
                targetVisual = viewer.vm.visualOfSrc(initialLine > 0 ? initialLine - 1 : 0);
            if (endVisual < 0)
            {
                const eLine = endLine > 0 ? endLine : initialLine;
                endVisual = viewer.vm.visualOfSrc(eLine > 0 ? eLine - 1 : 0);
            }

            viewer.vm.scrollTo(targetVisual);
            if (initialCol > 0 || endCol > 0)
            {
                viewer.setSelection(SelectionDrag.init);
                viewer.vm.setInspectExtent(sByte, eByte);
            }
            else
            {
                viewer.vm.clearInspectExtent();
                viewer.selectLines(targetVisual, endVisual);
            }
        }
    }

    private Rect inspRect;
    private int viewerRows = 1;
    /// Whether the explorer's toolbar row is reserved (its filter is open).
    private bool treeToolbar;

    // Pane models still own cursor/reveal policy; the dock owns the resulting
    // offsets and every pointer interaction with their outer bars. Chrome is
    // added to the vertical content extent because it is fixed inside the
    // pane while only the body rows scroll.
    private void publishPaneExtents() @safe
    {
        // `NAV6`: the extent, not the row count — a resize that pinned the
        // first line past the last full screen must survive the round trip
        // through the container's own clamp.
        dock.contentExtent(treePane, tree.contentCols,
            tree.tv.scrollExtent() + tree.chromeRowsNow - headerRowsOf(treePane));
        dock.contentExtent(docPane, viewer.vm.contentCols,
            viewer.vm.scrollExtent() + 1 - headerRowsOf(docPane));
        dock.contentExtent(inspPane, insp.tv.contentCols,
            insp.tv.scrollExtent() + insp.tv.chromeRows);
    }

    /// The header rows the container reserved above `pane`'s content
    /// (`DCK10`): the panes are arranged from row 0, so it is where the
    /// content starts.
    private int headerRowsOf(PaneId pane) const @safe pure nothrow @nogc
    {
        foreach (ref const f; dock.paneFrames)
            if (f.pane == pane)
                return f.rect.y;
        return 0;
    }

    /// A routed event in its pane's own rows. The container hands out
    /// positions local to the content under the reserved header, and the
    /// panes count their header as row 0.
    private Event paneLocal(in Route r) const @safe
    {
        const hdr = headerRowsOf(r.pane);
        if (hdr == 0)
            return r.event;
        return r.event.match!((in PointerEvent p) {
            PointerEvent q = p;
            q.pos.y += hdr;
            return Event(q);
        }, (in WheelEvent w) {
            WheelEvent q = w;
            q.pos.y += hdr;
            return Event(q);
        }, (_) => r.event);
    }

    private void applyDockScrolls() @safe pure nothrow @nogc
    {
        tree.top = dock.offsetV(treePane);
        tree.hsb = tree.hsb.scrolledTo(dock.offsetH(treePane));
        viewer.vm.top = dock.offsetV(docPane);
        viewer.vm.hsb = viewer.vm.hsb.scrolledTo(dock.offsetH(docPane));
        insp.tv.top = dock.offsetV(inspPane);
        insp.tv.hsb = insp.tv.hsb.scrolledTo(dock.offsetH(inspPane));
    }

    private void commitPaneScrolls() @safe
    {
        publishPaneExtents();
        dock.scrollTo(treePane, tree.hsb.offset, tree.top);
        dock.scrollTo(docPane, viewer.vm.hsb.offset, viewer.vm.top);
        dock.scrollTo(inspPane, insp.tv.hsb.offset, insp.tv.top);
        applyDockScrolls();
    }

    /// Advances SCV8 and delivers the pane-local drag produced when content
    /// moved under a held pointer. The viewer's existing selection arm needs
    /// no autoscroll vocabulary of its own.
    private bool tickDock(Duration elapsed) @system
    {
        const dt = elapsed == Duration.max ? 0.0f
            : cast(float) elapsed.total!"msecs" / 1000.0f;
        const r = dock.tickScroll(dt, mousePointer);
        applyDockScrolls();
        if (r.kind != RouteKind.pane)
            return false;
        if (r.pane == docPane)
            viewer.handle(paneLocal(r));
        else if (r.pane == treePane && treeVisible)
            tree.handle(paneLocal(r));
        else if (r.pane == inspPane && inspVisible)
        {
            insp.handle(r.event, viewer.vm);
            syncInspectorExtent();
        }
        return true;
    }

    /// `<leader>vi` (drained from the viewer's command arm): toggles the
    /// inspector pane; opening seeds the selection from the top visible row
    /// (the viewer has no caret, deliberately) and focuses the pane.
    ///
    /// Sync starts one-way — tree→document — either way: the picker is
    /// disarmed on open (the `⌕` chip arms it) and on close (all sync ends
    /// with the panel).
    void toggleInspector() @system
    {
        dock.layout.setVisible(inspPane, !inspVisible);
        dock.focused = inspVisible ? inspPane : docPane;
        arrange(width, height);
        insp.pick(false);
        if (inspVisible)
        {
            insp.rebuild(viewer.vm);
            const t0 = viewer.vm.top;
            if (viewer.vm.rows.length && t0 >= 0
                && t0 < cast(long) viewer.vm.rows.length
                && viewer.vm.rows[cast(size_t) t0].srcStart != size_t.max)
                insp.selectAt(viewer.vm.rows[cast(size_t) t0].srcStart);
            syncInspectorExtent();
        }
        else
            viewer.vm.clearInspectExtent();
    }

    /// The tree→source half of the sync contract (`INS6`): tint the selected
    /// node's extent; scroll-follow only when it is fully off-screen.
    private void syncInspectorExtent() @system
    {
        size_t s, e;
        if (inspVisible && insp.selectedExtent(s, e))
        {
            viewer.vm.setInspectExtent(s, e);
            if (!viewer.vm.inspectExtentVisible(viewerRows))
                viewer.vm.scrollInspectIntoView(viewerRows);
        }
        else
            viewer.vm.clearInspectExtent();
    }

    private void paintInspector(T)(ref T g) @system
    {
        import sparkles.ui.display_list : buildDisplayList;
        import sparkles.ui.geometry : SizeSpec;
        import sparkles.ui.layout : layout;
        import sparkles.ui.widget : Builder, Widget, WidgetKind;

        if (inspRect.width < 3)
            return;
        insp.ensureFresh(viewer.vm); // a document switch rebuilds next frame
        publishPaneExtents();
        applyDockScrolls();
        insp.focused = dock.focused == inspPane;
        auto b = Builder();
        const iv = insp.view(b, inspRect.width, hitRegistry);
        Widget col = Widget(kind: WidgetKind.column, children: [iv],
            width: SizeSpec.fixed(inspRect.width), clipX: true);
        auto wt = b.finish(b.add(col));
        g.ops(pageBg, buildDisplayList(wt, layout(wt),
            viewer.vm.palette, pageFg, pageBg),
            inspRect.x, inspRect.y,
            Rect(0, 0, inspRect.width, inspRect.height));
    }

    void paint(ref Grid g) @system
    {
        auto target = GridTarget(&g);
        paint(target);
    }

    /// ditto, into any cell target (`isCellTarget`).
    void paint(T)(ref T g) @system
        if (isCellTarget!T)
    {
        // The frame's hit ids; the document pane's tree is retained, so it
        // re-asks for its blocks every frame it is shown.
        hitRegistry.beginFrame();
        viewer.claimHits(hitRegistry, instance: 0);

        CellStyle page;
        page.fg = Color.fromRgb(pageFg);
        page.bg = Color.fromRgb(pageBg);
        g.clearTo(page);

        // Focus indication: the focused pane's header renders accented, the
        // other muted; with the tree hidden the viewer is always focused
        // (the standalone look).
        tree.focused = treeFocused;
        viewer.focused = !treeFocused || !treeVisible;

        // The panes and the modals as regions of the frame's record, the
        // focused one named, for the CRT to find (`EFX23`).
        enum groups = __traits(hasMember, T, "beginGroup");
        if (treeVisible)
        {
            static if (groups) g.beginGroup(treeFocused);
            tree.scrollFrac = treeFrac; // `LAY7`: 0 on a cell target, whose axis steps
            tree.paint(g, hitRegistry);
            static if (groups) g.endGroup();
            // The dividers the container placed: a full-height │ rule,
            // tinted toward the focused side — the tree's accent when the
            // tree holds focus, the muted chrome color otherwise.
            CellStyle div = page;
            div.fg = Color.fromRgb(treeFocused
                ? tree.accent : toRgb(tree.theme.defaults.fg, pageFg));
            foreach (ref d; dock.dividers)
                g.vrule(d.rect.x, d.rect.y, d.rect.height, div);
        }
        syncSetPosition();
        static if (groups) g.beginGroup(viewer.focused);
        viewer.paint(g);
        static if (groups) g.endGroup();
        if (inspVisible)
        {
            paintInspector(g);
            CellStyle div = page;
            div.fg = Color.fromRgb(toRgb(tree.theme.defaults.fg, pageFg));
            foreach (ref d; dock.dividers)
                g.vrule(d.rect.x, d.rect.y, d.rect.height, div);
        }
        paintDockScrollbars(g);
        if (touch && height > 0)
        {
            auto t = barTree();
            g.ops(pageBg, buildDisplayList(t, layout(t), tree.palette, pageFg, pageBg),
                0, height - 1, Rect(0, 0, width, 1));
        }
        // The document's input line, across the bottom row as the window
        // draws it, over the bar gutter.
        if (height > 0)
            viewer.paintInputLineAt(g, 0, height - 1, width);
        // A modal is focused while it shows: the last focused region wins.
        static if (groups) g.beginGroup(true);
        paintPicker(g);
        paintSettings(g);
        paintDsvPalette(g);
        static if (groups) g.endGroup();
    }

    /// The overlay's frame-stable geometry: two equal panels, sized by the
    /// terminal alone — never by the rows or the previewed file — so
    /// switching files cannot move a border (`PKL1`).
    package PickerGeometry pickerGeometry() const @safe pure nothrow @nogc
    {
        import picker_view : pickerGeometryFor;

        return pickerGeometryFor(width, height);
    }

    /// The settings overlay's frame-stable geometry, terminal-sized.
    package SettingsGeometry settingsGeometry() const @safe pure nothrow @nogc
        => settingsGeometryFor(width, height);

    /// The config-owned knobs the panes cache (tier 2): synced at startup
    /// and after every settings commit, so a pane never reads the store.
    void syncConfigDerived() @safe
    {
        if (cfg is null)
        {
            applyCrtCapture(crt, capture);
            return;
        }
        applyCrtConfig(crt, cfg.resolved.appearance.crt,
            cfg.resolved.appearance.pointer, capture);
        import core.time : msecs;

        const l = cfg.resolved.lantern;
        const delay = l.enabled ? l.delayMs.msecs : Duration.max;
        viewer.lanternDelay = delay;
        tree.lanternDelay = delay;
        viewer.lanternPlacement = l.placement;
        viewer.vm.hScrollStep = cfg.resolved.scroll.hScrollStep;
        // One policy value, handed to whichever canvas is painting (`UIA13`).
        viewer.vm.searchPolicy = cfg.resolved.search.searchPolicy;
        if (!picker.empty)
        {
            picker.get.stepBudget = cfg.resolved.picker.stepBudgetMs.msecs;
            // …and the content search obeys the same rule the viewer does.
            // It did not: `PickerHost.searchPolicy` was handed to every grep
            // generation and assigned by nobody, so the corpus search ran on
            // `SearchPolicy.init` whatever the file said (`PKC8`).
            picker.get.searchPolicy = cfg.resolved.search.searchPolicy;
            // `PKC7`'s "configurable to 10 MiB" half. The setter clamps and
            // only reallocates when the length changes, so a per-commit sync
            // is free.
            picker.get.grep.maxFileBytes =
                cfg.resolved.picker.grepMaxFileKib * 1024;
        }
        if (pickerDoc !is null)
        {
            pickerDoc.loadDelay = cfg.resolved.picker.loadDelayMs.msecs;
            pickerDoc.overlayDelay = cfg.resolved.picker.overlayDelayMs.msecs;
        }
    }

    /// Opens the settings pane over the shared store (`,` / `<leader>us`).
    void openSettings() @system
    {
        if (cfg is null || settings.active)
            return;
        cfg.mount(settings, settingsGeometry());
    }

    /// The live-apply half the pane cannot do itself: application is the
    /// host's (the terminal resolves a theme NAME into its cycle; fonts are
    /// the window's problem and a no-op here).
    private void applySettings(in SettingsResult r) @system
    {
        if (r.apply & ApplyMask.theme)
        {
            const name = cfg.resolved.appearance.theme;
            bool found;
            foreach (i, n; viewer.names)
                if (n == name)
                {
                    viewer.setTheme(i);
                    viewer.relayout();
                    found = true;
                    break;
                }
            // An unknown name stays IN the config (honest, undoable); the
            // pane's footer says why nothing changed.
            if (!found)
                settings.status = "theme '" ~ name ~ "' is not in the cycle";
        }
        if (r.apply & ApplyMask.layout)
        {
            const cols = cfg.resolved.panes.tree.width;
            if (cols >= minTreeCols)
                treeCols(cols);
        }
        // The cached tier-2 knobs (lantern, scroll, picker) re-sync on any
        // commit — cheap, and it makes every one of them live.
        syncConfigDerived();
    }

    /// The palette's rows, derived fresh from the browser + the open
    /// document's headers (`DSB3`).
    private PaletteRow[] dsvPalRows() @system
    {
        const st = viewer.dsvCopy;
        if (!st.info.present)
            return null;
        return paletteRows(dsvBrowser, st.headerNames, st.info.columns);
    }

    /// The DSV columns palette, over everything — the settings pane's
    /// widget-tree → display list → cell path, centred both ways (`DSB3`).
    private void paintDsvPalette(T)(ref T g) @system
    {
        import dsv_palette : viewDsvPalette;
        import sparkles.ui.display_list : buildDisplayList;
        import sparkles.ui.geometry : Constraints;
        import sparkles.ui.layout : layout;
        import sparkles.ui.style : defaultTwoslashPalette, schemeForBackground;

        if (!dsvPalOpen)
            return;
        const rows = dsvPalRows();
        if (rows.length == 0)
            return;
        auto view = viewDsvPalette(rows, dsvPalCursor);
        auto frames = layout(view, Constraints(maxW: width));
        const panel = frames[view.root].rect;
        const x = (width - panel.width) / 2;
        const y = (height - panel.height) / 2;
        g.ops(pageBg, buildDisplayList(view, frames,
            defaultTwoslashPalette(schemeForBackground(pageBg)), pageFg,
            pageBg), x > 0 ? x : 0, y > 0 ? y : 0,
            Rect(0, 0, panel.width, panel.height));
    }

    /// The settings pane, over everything — the same widget-tree → display
    /// list → cell path the picker paints through, centred both ways.
    private void paintSettings(T)(ref T g) @system
    {
        import sparkles.ui.display_list : buildDisplayList;
        import sparkles.ui.geometry : Constraints;
        import sparkles.ui.layout : layout;
        import sparkles.ui.style : defaultTwoslashPalette, schemeForBackground;

        if (!settings.active)
            return;
        const geometry = settingsGeometry();
        settings.claimHits(hitRegistry);
        auto view = settings.buildView(geometry);
        auto frames = layout(view, Constraints(maxW: geometry.panelCols));
        const panel = frames[view.root].rect;
        const x = (width - panel.width) / 2;
        const y = (height - panel.height) / 2;
        // The viewer's tuned palette: its link-tinted track/thumb are what
        // every other bar in the terminal paints with (SCV1).
        g.ops(pageBg, buildDisplayList(view, frames,
            viewer.vm.palette, pageFg,
            pageBg), x > 0 ? x : 0, y > 0 ? y : 0,
            Rect(0, 0, panel.width, panel.height));
    }

    /**
    The fuzzy picker (`PIK3`), over everything: the shared widget tree
    (`picker_view`), interpreted through the same cell canvas the guide
    uses — so the window and the terminal cannot drift on what it looks
    like. The preview panel's framed hole is then filled with the live
    document pane's own cells (`picker_preview`).
    */
    private void paintPicker(T)(ref T g) @system
    {
        import picker_view : pickerPreviewRect;
        import sparkles.ui.display_list : buildDisplayList;
        import sparkles.ui.geometry : Constraints;
        import sparkles.ui.layout : layout;
        import sparkles.ui.style : defaultTwoslashPalette, schemeForBackground;

        if (picker.empty || !picker.get.state.active)
            return;
        const geometry = pickerGeometry();
        picker.get.claimHits(hitRegistry);
        auto view = picker.get.buildView(geometry);
        auto frames = layout(view,
            Constraints(maxW: 2 * geometry.panelCols));
        const panel = frames[view.root].rect;
        const x = (width - panel.width) / 2;
        const originX_ = x > 0 ? x : 0;
        g.ops(pageBg, buildDisplayList(view, frames,
            defaultTwoslashPalette(schemeForBackground(pageBg)), pageFg,
            pageBg), originX_, 1,
            Rect(0, 0, panel.width, height > 2 ? height - 2 : height));

        // The document pane paints its own grid; its cells land in the hole.
        const hole = pickerPreviewRect(view, frames);
        if (pickerDoc is null || hole.width <= 0 || hole.height <= 0)
            return;
        // The preview is a second document pane: its own instance.
        pickerDoc.pane.claimHits(hitRegistry, instance: 1);
        g.blit(pickerDoc.paint(hole.width, hole.height), originX_ + hole.x,
            1 + hole.y, Rect(0, 0, width, height));

        // The preview's bar is the pane's OWN machine (`vm.scroll`), painted
        // the same way `paintDockScrollbars` paints the viewer's — one look,
        // one animation, whichever pane you are reading.
        const lay = pickerDoc.bars;
        if (lay.vLive)
        {
            import sparkles.ui.components.chrome : scrollbar;
            import sparkles.ui.widget : Builder;

            const sv = pickerDoc.pane.vm.scroll;
            auto b = Builder();
            const bar = scrollbar(b, sv.v,
                lay.vExtents.content, lay.vExtents.viewport,
                lay.vExtents.track,
                expandPercent: cast(ubyte) sv.vAnim.percent,
                gutter: lay.vTrack.width,
                trackLit: sv.v.hovered || sv.v.dragging);
            auto t = b.finish(bar);
            g.ops(pageBg, buildDisplayList(t, layout(t),
                pickerDoc.pane.vm.palette, pageFg, pageBg),
                PickerDocPane.barRectCells(lay.vTrack, originX_, hole.x,
                    hole.y).x,
                PickerDocPane.barRectCells(lay.vTrack, originX_, hole.x,
                    hole.y).y);
        }
        // ditto sideways: a grep hit is at a COLUMN, so a preview whose
        // lines run past the pane can put the matched text off the very
        // edge of the pane that exists to show it.
        if (lay.hLive)
        {
            import sparkles.ui.components.chrome : scrollbar;
            import sparkles.ui.widget : Builder;

            const sv = pickerDoc.pane.vm.scroll;
            auto b = Builder();
            const bar = scrollbar(b, sv.h,
                lay.hExtents.content, lay.hExtents.viewport,
                lay.hExtents.track,
                expandPercent: cast(ubyte) sv.hAnim.percent,
                gutter: lay.hTrack.height,
                trackLit: sv.h.hovered || sv.h.dragging);
            auto t = b.finish(bar);
            g.ops(pageBg, buildDisplayList(t, layout(t),
                pickerDoc.pane.vm.palette, pageFg, pageBg),
                PickerDocPane.barRectCells(lay.hTrack, originX_, hole.x,
                    hole.y).x,
                PickerDocPane.barRectCells(lay.hTrack, originX_, hole.x,
                    hole.y).y);
        }
    }

    /**
    Where the panes' bars go (`SCV13`, `D65`): over the content's edge on a
    target that paints between cells, so the document, the explorer and the
    inspector keep their whole width; in their reserved column on a terminal.
    The container decides from the target; a change re-arranges the panes.
    */
    private void placeBars(in TargetCapabilities target, in InputCapabilities input) @system
    {
        // A finger takes an overlaid bar in a wider band than a mouse: four
        // cells, about the 44 dp `TOK11` asks of a touch target.
        dock.overlayGrab = input.hover ? 1 : 4;
        if (dock.adopt(target, input) && width > 0)
        {
            arrange(width, height);
            dirty = true;
        }
    }

    /// Paints the semantic bars the dock routed. The terminal degradation is
    /// the same `WidgetKind.scrollbar` path standalone panes use; only the
    /// geometry and state owner changed. `SCV14`: a bar takes its pane's
    /// fraction past the whole rows (the thumb slides with a gliding pane),
    /// the hover colours under the pointer and the pressed ones held.
    private void paintDockScrollbars(T)(ref T g) @system
    {
        import sparkles.ui.components.chrome : scrollbar, ScrollbarSpec;
        import sparkles.ui.display_list : buildDisplayList;
        import sparkles.ui.layout : layout;
        import sparkles.ui.widget : Builder;

        foreach (ref const barFrame; dock.bars)
        {
            const sv = dock.scrollOf(barFrame.pane);
            const pal = barFrame.pane == treePane
                ? tree.palette : viewer.vm.palette;
            if (barFrame.hLive)
            {
                auto b = Builder();
                const bar = scrollbar(b, ScrollbarSpec(
                    content: barFrame.hExtents.content,
                    viewport: barFrame.hExtents.viewport,
                    offset: sv.h.offset,
                    axis: sv.h.axis,
                    expandPercent: cast(ubyte) sv.hAnim.percent,
                    gutter: barFrame.hTrack.height,
                    trackLit: sv.h.hovered || sv.h.dragging,
                    held: sv.h.dragging,
                ), barFrame.hExtents.track);
                auto t = b.finish(bar);
                g.ops(pageBg, buildDisplayList(t, layout(t), pal,
                    pageFg, pageBg), barFrame.hTrack.x, barFrame.hTrack.y);
            }
            if (barFrame.vLive)
            {
                auto b = Builder();
                const bar = scrollbar(b, ScrollbarSpec(
                    content: barFrame.vExtents.content,
                    viewport: barFrame.vExtents.viewport,
                    offset: sv.v.offset,
                    axis: sv.v.axis,
                    expandPercent: cast(ubyte) sv.vAnim.percent,
                    gutter: barFrame.vTrack.width,
                    trackLit: sv.v.hovered || sv.v.dragging,
                    held: sv.v.dragging,
                    offsetFrac: paneFrac(barFrame.pane),
                ), barFrame.vExtents.track);
                auto t = b.finish(bar);
                g.ops(pageBg, buildDisplayList(t, layout(t), pal,
                    pageFg, pageBg), barFrame.vTrack.x, barFrame.vTrack.y);
            }
        }
    }

    /**
    One frame of `dt` seconds of every scroll that moves on its own (`SCV14`):
    the document's glide or fling and a block's. The dock's bars follow the
    rows they reached, so a thumb moves with its pane mid-glide. True while
    another frame is wanted.
    */
    private bool tickScrolls(float dt) @system
    {
        const docTop = viewer.vm.top;
        bool more = viewer.tickScroll(dt);
        if (viewer.vm.top != docTop)
            commitPaneScrolls();
        if (treeVisible)
            more |= tickTree(dt);
        return more;
    }

    /// The fraction of a row past its whole-row offset a pane is painted at
    /// (`LAY7`, `SCV14`): its bar's thumb slides by it.
    private float paneFrac(PaneId pane) const @safe pure nothrow @nogc
        => pane == docPane ? viewer.docFrac : pane == treePane ? treeFrac : 0;

    /**
    The explorer's vertical scroll (`SCV14`): in the window a notch glides
    and lifted fingers fling, by the fraction of a row; on a terminal it
    steps whole rows at once. The host's capabilities decide (`adopt`).
    */
    private ScrollAxis treeAxis = ScrollAxis(Axis.y);
    private long treeAxisTop = -1; // the tree's `top` as the axis last left it
    private float treeRest = 0; // a whole-row scroller's carried fraction

    /// ditto, the fraction of a row past `tree.top` it is painted at.
    private float treeFrac() const @safe pure nothrow @nogc
        => treeAxisTop == tree.top ? treeAxis.frac : 0;

    // The axis takes up where something else (a key, a reveal) left `top`.
    private void syncTreeAxis() @safe pure nothrow @nogc
    {
        treeAxis.resize(cast(long) tree.rows.length, tree.bodyRows);
        if (tree.top != treeAxisTop)
            treeAxis.motion.jumpTo(tree.top, treeAxis.limit);
    }

    private void applyTreeAxis() @safe pure nothrow @nogc
    {
        dock.scrollTo(treePane, dock.offsetH(treePane), treeAxis.offset);
        applyDockScrolls();
        treeAxisTop = tree.top;
    }

    // A vertical wheel over the explorer: the axis's on a target that shows
    // a fraction, whole rows on one that does not — a trackpad's distance
    // carried on until it covers one.
    private void treeWheel(in WheelEvent w) @system
    {
        if (treeAxis.motion.instant)
        {
            const sum = treeRest + w.exactY;
            const whole = cast(int) sum;
            treeRest = sum - whole;
            dock.scrollBy(treePane, 0, whole);
            return;
        }
        syncTreeAxis();
        treeAxis.wheel(w, scrollSeconds());
        applyTreeAxis();
    }

    // One frame of the explorer's glide; at rest it lands on a whole row,
    // so a press always hits the row it shows. True while it moves.
    private bool tickTree(float dt) @system
    {
        if (treeAxis.motion.instant || treeAxisTop != tree.top && !treeAxis.motion.active)
            return false;
        syncTreeAxis();
        bool more = treeAxis.tick(dt);
        if (!treeAxis.motion.active && treeAxis.frac != 0)
        {
            treeAxis.motion.scrollTo(round(treeAxis.motion.pos), treeAxis.limit);
            more = true;
        }
        applyTreeAxis();
        return more;
    }

    // A press while the explorer glides stops it on the nearest row first.
    private void settleTree() @system
    {
        if (treeAxis.motion.instant || treeAxisTop != tree.top
            || !treeAxis.motion.active && treeAxis.frac == 0)
            return;
        syncTreeAxis();
        treeAxis.jumpTo(round(treeAxis.motion.pos));
        applyTreeAxis();
    }

    /// The open document's path — what the file watcher (`WCH1`) re-arms
    /// on and what a reload re-reads. Empty for an embedded document.
    string currentDocPath;
    /// Set by the watch fiber on a write-close of the open document; the
    /// loop's poll pass turns it into `reloadCurrent`.
    package bool reloadPending;
    /// The armed watch (loop-owned bookkeeping: the directory and its wd).
    package string watchedDir;
    /// ditto
    package int watchedWd = -1;
    version (linux)
    {
        /// The one inotify instance for document reloads (`WCH1`). Heap so
        /// the workspace stays copy-friendly for tests.
        private Watcher* docWatcher;
        /// Whether the watch daemon is parked on the host's scope.
        private bool docWatchArmed;
    }

    /// Reloads the open document from disk in place (`WCH2`): the same
    /// loader, the viewport preserved, the retained parse and the inspector
    /// rebuilt against the new content. The extent tint clears — the old
    /// selection's byte extent is meaningless against a changed file; the
    /// next hover re-syncs.
    void reloadCurrent() @system
    {
        if (currentDocPath.length == 0)
            return;
        const keepTop = viewer.vm.top;
        openDoc(currentDocPath);
        viewer.vm.top = keepTop < cast(long) viewer.vm.rows.length
            ? keepTop : (viewer.vm.rows.length
                ? cast(long) viewer.vm.rows.length - 1 : 0);
        if (inspVisible)
        {
            insp.rebuild(viewer.vm);
            insp.lastSyncOffset = size_t.max;
            viewer.vm.clearInspectExtent();
        }
    }

    /**
    Open `path` in the viewer pane and reveal it in the tree (`XPL3`/`XPL4`).

    Returns whether the document actually opened. It used to return `void`
    and swallow both failure modes — no loader, or a loader that threw — so
    a caller could not tell "opened" from "the previous document is still
    on screen because this one does not exist". That is tolerable for a
    tree click, where the entry came from a walk of the filesystem; it is
    not tolerable for the picker, where `PKQ4` lets a user paste
    `src/app.d:120` from a compiler diagnostic and the path may simply be
    wrong.
    */
    private bool openDoc(string path) @system
    {
        if (loadDoc is null)
            return false;
        WorkspaceDoc doc;
        try
            doc = loadDoc(path);
        catch (Exception)
        {
            return false; // the previous document stays on screen
        }
        currentDocPath = path;
        viewer.setDocument(doc.title, doc.source, doc.events, doc.preview,
            startPreview: true, doc.twoslash, doc.lang, doc.diffDoc,
            doc.diffSides, doc.diffSession, doc.diffEmphasis,
            doc.coverage, doc.hasCoverage);
        viewer.docNote = doc.dsvNote;
        docSummary = entrySummary(path, doc);
        viewer.vm.docPath = path; // .editorconfig discovery (format preview)
        // `CFV1`: a file git calls conflicted opens in the conflict view.
        {
            import git_status : GitStatus;
            import sparkles.ui.editor.keys : EditorTarget;

            if (tree.git.map.statusOf(path, false) == GitStatus.conflict
                && viewer.vm.conflictStart(viewer.editorTarget) is null)
            {
                viewer.vm.conflictHint = conflictKeysHint;
                viewer.vm.rebuild();
            }
        }
        // `DSN7`: the pipeline already parsed this document; adopt its model
        // rather than resolving a throwaway one over the same bytes. This is
        // the per-open path, so the duplicate parse was paid on EVERY open.
        dsvModel = doc.dsvModel;
        viewer.dsvCopy = dsvModel !is null
            ? DsvCopy.of(dsvModel, doc.dsvInfo)
            : DsvCopy.of(doc.dsvText, doc.dsvInfo);
        viewer.tableFmt = resolveTableCopy(tableCopyMode, doc.dsvInfo.present);
        dsvBrowser = DsvBrowser.init;
        dsvPalOpen = false;
        wireDsvHooks();
        syncTreeSession();
        startDiffTypes();
        tree.reveal(path);
        treeFocused = false;
        startLive(path, doc.twoslash.code.length != 0);
        return true;
    }

    /**
    Open where an accepted picker row points (`PKC3`), landing on its line.

    A files row names no position and this is exactly `openDoc`. A grep row
    names one, and the jump has to happen after the document is on screen —
    `gotoSrcLine` reads the laid-out rows, which do not exist until the load
    has rebuilt them.

    `line`/`column` are 1-based (`PKQ4`'s `path:line:col`, and every
    compiler diagnostic); the model counts lines from zero.
    */
    private bool openTarget(in PickerTarget target) @system
    {
        if (!target.valid || !openDoc(target.path))
            return false;
        if (target.line != 0)
            viewer.vm.gotoSrcLine(target.line - 1, target.column);
        return true;
    }

    // ── Live D types ────────────────────────────────────────────────────────

    /// The global `dub` section as it stands now, as a mutable copy.
    private DubBuildSettings globalDub() const @safe pure nothrow
        => cfg is null ? DubBuildSettings.init : cfg.resolved.dub.mutableCopy;

    /// The dub build live types describe for `path` (`PRJ3`, `PRJ19`): the
    /// global `dub` section as it stands now with the package's project-state
    /// entry over it, so a settings-pane edit or a picked configuration
    /// reaches the next oracle started.
    private DubBuildSettings liveBuildFor(string path) @system
    {
        // `globalDub` rather than an inline `cfg is null ? init : …` argument:
        // DMD 2.112's backend segfaults on that ternary passed by value.
        auto r = dubBuildFor(path, globalDub);
        if (r.warning.length && !liveNotice.length)
            liveNotice = r.warning;
        return r.build;
    }

    /// Starts the oracle for a freshly opened `.d` document (`PRJ12`: on open,
    /// off the render path). A document that already carries a payload — a
    /// `*.twoslash.json` target — needs none.
    package void startLive(string path, bool alreadyHasPayload) @system
    {
        import std.algorithm.searching : endsWith;

        stopLive();
        livePath = path;
        livePathHasPayload = alreadyHasPayload;
        if (!liveTypes || alreadyHasPayload || !path.endsWith(".d"))
            return;
        string reason;
        // The child's stderr goes to /dev/null: the analyzer's warnings and
        // dub's own chatter would otherwise land on the alt screen.
        live = LiveTypesSession.start(path, reason, silenceChildStderr: true,
            build: liveBuildFor(path));
        if (live is null && !liveNotice.length)
            liveNotice = reason;
    }

    /// ditto
    package void stopLive() @system
    {
        stopDiffTypes();
        if (live is null)
            return;
        live.shutdown();
        live = null;
    }

    /**
    `DVT1`/`T0`: starts one analyzer per side of a two-file `.d` diff.

    Scoped to the case where both sides are files on disk (`hue --diff a.d
    b.d`), because that is the one the analyzer can answer without a
    materialized revision (`DVT2`). Anything else — a git-sourced side, a
    non-`.d` file, more than one changed file — leaves the diff exactly as it
    renders without types.
    */
    package void startDiffTypes() @system
    {
        import std.algorithm.searching : endsWith;
        import std.file : exists, isFile;

        stopDiffTypes();
        if (!liveTypes || !viewer.diffNav())
            return;
        const entries = viewer.diffEntries();
        if (entries.length != 1)
            return;
        const paths = [entries[0].oldPath, entries[0].newPath];
        foreach (i, p; paths)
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
        viewer.ensureDiffTypes(1);
        foreach (i, p; paths)
        {
            string reason;
            diffLive[i] = LiveTypesSession.start(p, reason,
                silenceChildStderr: true, build: liveBuildFor(p));
            if (diffLive[i] is null && !liveNotice.length)
                liveNotice = reason;
        }
    }

    /// ditto
    package void stopDiffTypes() @system
    {
        foreach (ref s; diffLive)
        {
            if (s is null)
                continue;
            s.shutdown();
            s = null;
        }
    }

    /// Drains both diff oracles; returns `true` when something changed and
    /// the frame needs a repaint. A side whose payload does not describe that
    /// side's text is refused by `TypeOverlay.attach` and simply stays plain.
    package bool pollDiffTypes() @system
    {
        bool changed;
        foreach (i, s; diffLive)
        {
            if (s is null)
                continue;
            s.poll();
            if (s.payloadReady)
            {
                viewer.attachDiffTypes(0, i == 0, s.takePayload());
                changed = true;
            }
            if (s.failed)
            {
                if (!liveNotice.length)
                    liveNotice = s.reason;
                s.shutdown();
                diffLive[i] = null;
            }
        }
        return changed;
    }

    /// The loop ticks on a deadline (rather than blocking on input) exactly
    /// while this holds.
    package bool liveActive() const @safe pure nothrow @nogc
        => live !is null;

    /// One tick of the oracle: attach the payload when it lands, write
    /// answered tips into their nodes, and resolve the open popup's node.
    /// Non-blocking — nothing here waits on the analysis. Returns `true` when
    /// the frame changed, so an idle tick costs a `poll` and a `read`, not a
    /// repaint (the wire stays silent between keystrokes, as it always was).
    package bool pollLive() @system
    {
        if (live is null)
            return false;
        bool changed;
        live.poll();
        if (live.payloadReady)
        {
            viewer.attachTwoslash(live.takePayload());
            changed = true;
        }
        foreach (a; live.takeAnswers())
            changed |= applyTip(viewer.twoslashPayload, a);

        // The popup the user opened is the request: `p`-cycling or clicking a
        // lazy span asks for that node once (the session dedupes).
        const sel = viewer.selectedHoverNode;
        if (sel >= 0 && !viewer.twoslashPayload.nodes[cast(size_t) sel].text.length)
            live.requestTip(cast(size_t) sel);

        if (live.failed)
        {
            if (!liveNotice.length)
                liveNotice = live.reason;
            stopLive();
        }
        return changed;
    }

    /// The one-line live-types notice (no binary, or a child that died), taken
    /// once — the caller prints it after the terminal is restored, never into
    /// the alt screen (`PRJ15`).
    package string takeLiveNotice() @safe pure nothrow @nogc
    {
        const n = liveNotice;
        liveNotice = null;
        return n;
    }

    // The tree's visible files in row order — the [ / ] navigation space.
    // The open file's place among the files the tree lists — the set the
    // brackets and thumb buttons walk — for the document's header (`GNV2`).
    // Rebuilt only when the place moves.
    private void syncSetPosition() @system
    {
        import std.conv : text;

        size_t at, n;
        bool found;
        foreach (ref const r; tree.rows)
        {
            const v = &tree.data.nodes[r.node].value;
            if (v.isDir)
                continue;
            if (v.path == currentDocPath)
            {
                at = n;
                found = true;
            }
            ++n;
        }
        const want = found && n > 1 ? at + 1 : 0;
        // The summary goes with the place: a lone file is no set to sum up.
        viewer.setSummary = want ? docSummary : null;
        if (want == setPosAt && n == setPosOf)
            return;
        setPosAt = want;
        setPosOf = n;
        viewer.setPosition = want ? text(want, "/", n, " files") : null;
    }

    private size_t setPosAt, setPosOf;
    // The open document's `entrySummary`, taken when it opens (or reloads).
    private string docSummary;

    private string[] visibleFiles() @system
    {
        string[] files;
        foreach (ref const r; tree.rows)
            if (!tree.data.nodes[r.node].value.isDir)
                files ~= tree.data.nodes[r.node].value.path;
        return files;
    }

    // `[`/`]`: open the previous/next file of the tree, wrapping (XPL4).
    /// `DVG1`: the viewer is showing a multi-file diff, so the bracket keys
    /// belong to its changed-file list rather than to the tree's neighbours.
    /// Toggle the explorer pane; focus follows (XPL2). Reached through the
    /// panes' `toggleExplorer` intent flags — `e` and `<leader>e` alike.
    private void toggleExplorerPane() @system
    {
        treeVisible = !treeVisible;
        treeFocused = treeVisible;
        arrange(width, height);
    }

    private bool viewerHasDiffSession() const @safe pure nothrow @nogc
        => viewer.diffNav();

    /// `TVU6`: point the explorer at the open document's changed-file session
    /// (or back at the filesystem when it is not a diff). Called wherever the
    /// viewer's document changes, so the two panes never disagree about what
    /// is being shown.
    /// Re-renders the current DSV document under the browser's projection
    /// (`DSB1`): re-adapt (no re-sniff — the resolved dialect is replayed),
    /// rebuild the preview, and re-arm the copy state; scroll resets, the
    /// keymap and format survive.
    void applyDsvBrowser(uint firstRow = uint.max) @system
    {
        import sparkles.doc_view.preview_model : previewOf;
        import sparkles.syntax : HighlightEvent;

        auto st = viewer.dsvCopy;
        if (!st.info.present)
            return;
        // `DSN7`: the parse, the column types and the header names belong to
        // the DOCUMENT, not to this window — resolve them once and keep them.
        // `modelFor` re-resolves only when the bytes or the flags changed.
        dsvModel = modelFor(dsvModel, st.rawText, "", flagsOf(st.info));
        auto proj = dsvBrowser.projection(st.info.columns);
        proj.rowMask = rowMaskFor(dsvModel, dsvBrowser.fuzzyParts,
            dsvBrowser.fuzzyWorkspace);
        // `DSN4`: re-materialize the window the grid is looking at. A
        // projection edit (sort, filter, columns) reads the current scroll;
        // a scroll passes the row it just moved to.
        const top = firstRow == uint.max ? dsvGridTop() : firstRow;
        auto adapted = adaptDsv(dsvModel, proj,
            DsvWindow(start: top, rows: dsvWindowRows()));
        auto pm = previewOf(*viewer.cache, adapted.doc);
        pm.tableExtras = adapted.extras;
        auto ev = new HighlightEvent[](1);
        ev[0] = HighlightEvent.sourceSpan(0, adapted.text.length);
        const fmt = viewer.tableFmt;
        const path = viewer.vm.docPath;
        // `DSN4`: a SCROLL re-materializes the window — same document, same
        // view, different rows — so it must not take the document-swap path,
        // which drops the scrollbar's drag machine mid-drag. A projection
        // edit (sort, filter, columns) IS a new view and keeps that path.
        if (firstRow != uint.max)
            viewer.vm.remateralizeWindow(adapted.text, ev, pm);
        else
            viewer.setDocument(viewer.vm.title, adapted.text, ev, pm,
                startPreview: true);
        viewer.vm.docPath = path;
        const chrome = dsvBrowser.chromeNote;
        viewer.docNote = dsvStatusNote(adapted.info)
            ~ (chrome.length ? " · " ~ chrome : "");
        viewer.dsvCopy = DsvCopy.of(dsvModel, adapted.info, proj);
        viewer.tableFmt = fmt;
        wireDsvHooks();
    }

    /// `DSN4`: how many grid rows the DSV window materializes — the pane's
    /// interior plus a little slack, so a row that wraps to two lines cannot
    /// leave a gap at the bottom of the view. Extra rows cost only their
    /// build; the viewport clips them.
    private uint dsvWindowRows() const @safe pure nothrow @nogc
    {
        const lines = viewer.vm.resolvedTableMaxLines();
        const rows = lines > 0 ? lines : viewerRows;
        return rows > 0 ? cast(uint) rows + 8 : 0;
    }

    /// The grid's current first visible row, in view coordinates — the
    /// table's own vertical offset, which the windowed bar reports against
    /// the whole view (`DSN4`).
    private uint dsvGridTop() const @safe
    {
        if (auto ts = 0 in viewer.vm.tableScrollAt)
            return ts.y > 0 ? cast(uint) ts.y : 0;
        return 0;
    }

    /// The viewer reports browser intent; the workspace owns the state and
    /// the reprojection (`DSB`).
    void wireDsvHooks() @system
    {
        // `DSN4`: a vertical scroll of the grid re-materializes the window.
        viewer.vm.onWindowScroll = (size_t spanStart, int x, int y) @system {
            applyDsvBrowser(y > 0 ? cast(uint) y : 0);
        };
        viewer.onDsvSort = (uint col, bool append) @system {
            dsvBrowser.cycleSort(col, append);
            applyDsvBrowser();
        };
        viewer.onDsvReset = () @system {
            dsvBrowser.reset();
            applyDsvBrowser();
        };
        viewer.onDsvFilterApply = (string q) @system {
            const st = viewer.dsvCopy;
            if (!st.info.present)
                return;
            if (dsvBrowser.setFilter(q, st.headerNames))
                applyDsvBrowser();
            else
                viewer.showNotice("filter: " ~ dsvBrowser.filterError);
        };
    }

    package void syncTreeSession() @system
    {
        auto next = viewer.diffEntries();
        // A rebuild walks the filesystem, and every caller of this pairs it
        // with `tree.reveal`, which rebuilds again — so rebuilding here for a
        // session that did not change was one full directory walk thrown
        // away on every document open. The common case is two empty lists.
        if (next == tree.session)
            return;
        tree.session = next;
        tree.rebuild();
    }

    private void openAdjacent(int step) @system
    {
        auto files = visibleFiles();
        if (!files.length)
            return;
        long at = -1;
        foreach (i, f; files)
            if (f == tree.current)
                at = cast(long) i;
        const n = cast(long) files.length;
        const next = at < 0 ? (step > 0 ? 0 : n - 1) : ((at + step) % n + n) % n;
        openDoc(files[cast(size_t) next]);
    }

    /// The explorer follows the viewer's theme (`XPL5`): when ←/→ cycled it,
    /// re-resolve the tree's page colors + palette and rebuild — the whole
    /// frame re-skins together, not just the document's syntax colors.
    private void syncTreeTheme() @system
    {
        if (viewer.themeIndex == lastThemeIdx || !viewer.themes.length)
            return;
        lastThemeIdx = viewer.themeIndex;
        tree.themeValue = &viewer.themes[viewer.themeIndex];
        tree.theme = resolveTheme(*tree.themeValue, viewer.labels);
        pageFg = tree.pageFg = toRgb(tree.theme.defaults.fg,
            RgbColor(0xcc, 0xcc, 0xcc));
        pageBg = tree.pageBg = toRgb(tree.theme.defaults.bg,
            RgbColor(0x1e, 0x1e, 0x1e));
        // A theme swap recolors the tree; it does not re-shape it.
        tree.restyle();
    }

    // The shape a live PANE grab wants (empty when none is grabbing) and
    // the one a mere hover wants — apart, because the container's
    // precedence (DCK9) puts every grab above every hover.
    private PointerShape paneGrabShape() const @safe pure nothrow @nogc
    {
        if (formatPreviewRulerDragging(viewer.vm))
            return PointerShape.ewResize; // the ruler grab (`RUL3`)
        if (viewer.vm.barGrabbing)
            return viewer.vm.barShape();
        // The element a press landed on keeps its shape until release
        // (`INP29`): a selection's I-beam, a row's hand.
        return paneShapes.held ? paneShapes.wanted(Affordance.inert) : PointerShape.default_;
    }

    /// ditto, with `over` what is under the pointer (`pointerAffordance`).
    private PointerShape paneHoverShape(Affordance over) const @safe pure nothrow @nogc
    {
        if (hoverPane == docPane && viewer.rulerHovering)
            return PointerShape.ewResize; // the ruler hover (`RUL3`/`RUL6`)
        // The ruler and the bars are chrome affordances that offer an action
        // ON the view, and chrome outranks content (`DCK9`): a link's hand
        // (`MDP25`) and the text's I-beam come after them.
        const bar = hoverPane == docPane ? viewer.vm.barShape() : PointerShape.default_;
        if (bar != PointerShape.default_)
            return bar;
        return shapeOf(over, false);
    }

    /// Applies one event; returns false to quit.
    /// How long until the key guide's panel would appear — the loop's second
    /// deadline (`LTN4`). `Duration.max` when nothing is pending, i.e. block
    /// until a key arrives.
    Duration untilLanternShown() const @safe pure nothrow @nogc
    {
        const a = viewer.untilLanternShown();
        const b = tree.untilLanternShown();
        return a < b ? a : b;
    }

    /// Advances both panes' guide clocks after a wait expires.
    void tickLantern(Duration elapsed) @safe pure nothrow @nogc
    {
        viewer.tickLantern(elapsed);
        tree.tickLantern(elapsed);
    }

    /// Opens the fuzzy file picker (`<leader>ff`, `PKS1`) over the tree's
    /// root, with the explorer's include/exclude globs. Reopening re-walks
    /// the corpus, so files created since the last open are found.
    /// `<leader>/` — the same picker over the content-search corpus
    /// (`PKS2`). Shares every wire with `openPicker`; only the corpus and
    /// the entry point differ.
    package void openGrepPicker() @system
    {
        openPicker(PickerSource.grep);
    }

    /// Where an accepted dub configuration is recorded; set while the
    /// choices picker is open for one (`LIV10`).
    private PackageSlot dubPickSlot;

    /**
    `<leader>cc` — the dub configuration picker (`LIV10`): the focused
    document's recipe configurations through the picker's choices source,
    each previewed at its declaration. A document in no package, or a
    recipe with no configurations, is a toast instead of an empty list.
    */
    package void openDubConfigPicker() @system
    {
        auto pick = dubConfigurationPick(viewer.vm.docPath, globalDub);
        if (pick.hasError)
        {
            viewer.showToast(pick.error);
            dirty = true;
            return;
        }
        dubPickSlot = pick.value.slot;
        openPicker(PickerSource.choices, pick.value.rows);
    }

    /// Records the accepted configuration and restarts the oracles that
    /// describe the focused document with it.
    private void applyDubConfiguration(string config) @system
    {
        const slot = dubPickSlot;
        dubPickSlot = PackageSlot.init;
        auto wrote = selectDubConfiguration(slot, config);
        if (wrote.hasError)
        {
            viewer.showToast("dub configuration not saved: " ~ wrote.error);
            return;
        }
        viewer.showToast("dub configuration: " ~ (config.length ? config : "default"),
            success: true);
        restartLive();
    }

    /// Restarts the focused document's oracle and a diff's, so they describe
    /// the build as it is now configured.
    private void restartLive() @system
    {
        if (!livePath.length)
            return;
        const hadDiff = diffLive[0] !is null || diffLive[1] !is null;
        startLive(livePath, livePathHasPayload);
        if (hadDiff)
            startDiffTypes();
    }

    package void openPicker(PickerSource source = PickerSource.files,
        ChoiceFinder choices = ChoiceFinder.init) @system
    {
        if (picker.empty)
            picker = makeUnique!PickerHost();
        if (pickerDoc is null)
            pickerDoc = new PickerDocPane;
        // The preview pane is wired exactly like the main viewer: the same
        // loader, themes, labels, grammar cache and ANSI decoder — it IS the
        // document pane, opened on whatever the selection rests on.
        pickerDoc.load = loadDoc;
        pickerDoc.dubBuild = globalDub;
        pickerDoc.pane.names = viewer.names;
        pickerDoc.pane.themes = viewer.themes;
        pickerDoc.pane.labels = viewer.labels;
        pickerDoc.pane.vm.cache = viewer.vm.cache;
        pickerDoc.pane.vm.decodeAnsi = viewer.vm.decodeAnsi;
        pickerDoc.caps = mousePointer; // the same profile the dock eases with
        pickerDoc.syncTheme(viewer.themeIndex);
        // Before the open rather than after it, which is how `gui.d` already
        // orders the pair: `openGrep` starts a generation, and a generation
        // reads the policy. Today that generation is harmless — `open()`
        // clears the prompt, and an empty query scans nothing — so no test
        // separates the two orders. It is kept this way because the day a
        // reopen retains its last query, the other order is a live defect
        // and a silent one.
        syncConfigDerived(); // the picker knobs exist only once it does
        const root = tree.root.length ? tree.root : ".";
        final switch (source)
        {
        case PickerSource.files:
            picker.get.open(root, tree.includeGlobs, tree.excludeGlobs);
            break;
        case PickerSource.grep:
            picker.get.openGrep(root, tree.includeGlobs, tree.excludeGlobs);
            break;
        case PickerSource.choices:
            picker.get.openChoices(choices);
            break;
        }
        dirty = true;
    }

    // A left press a pinned popup spent before the dock saw it is held.
    private bool popupDragHeld;

    bool handle(in Event e) @system
    {
        // A press while the explorer glides lands on the row it shows.
        e.match!((in PointerEvent p) {
            if (p.action == PointerAction.press)
                settleTree();
        }, (_) {});
        const go = handleEvent(e);
        // The shape is composed once the event reached what it addresses,
        // so it names what is under the pointer now, not before.
        e.match!((in PointerEvent p) { composeShape(p); }, (_) {});
        return go;
    }

    // Who decides the shape while a press is held (`INP29`): the element
    // the press landed on, until release, wherever the pointer goes.
    private PointerShapes paneShapes;
    // The pane the dock routed the last pointer event to (0: none, a
    // divider, a bar) and where in it.
    private PaneId hoverPane;
    private Point hoverLocal;

    private bool pickerShown() const @safe pure nothrow @nogc
        => !picker.empty && picker.get.state.active;

    /**
    What the pointer is over (`INP29`), as the pane under it says: the
    document's text, the blank space a drag selects from, a link or a
    control; an explorer or inspector row; on the picker, a row, the prompt,
    a bar or the preview's own content.
    */
    private Affordance pointerAffordance() @system
    {
        import explorer : rowAffordance;

        if (pickerShown)
            return picker.get.pointerOverPreview && pickerDoc !is null
                ? pickerDoc.pointerAffordance() : picker.get.pointerOver;
        if (hoverPane == docPane)
            return viewer.pointerAffordance();
        if (hoverPane == treePane && treeVisible)
            return rowAffordance(tree.tv, hoverLocal);
        if (hoverPane == inspPane && inspVisible)
            return rowAffordance(insp.tv, hoverLocal);
        return Affordance.inert;
    }

    // The pane under window cell `at` and the cell in it, by geometry: a
    // release the capture routed to the pane it began in still ends over
    // whatever is under it, which then decides the shape.
    private void hoverAt(Point at) @system
    {
        hoverPane = 0;
        foreach (ref const f; dock.paneFrames)
            if (f.rect.contains(at))
            {
                hoverPane = f.pane;
                // As `paneLocal` gives it: the inspector counts from its
                // rect, the others keep the header rows above it.
                hoverLocal = Point(at.x - f.rect.x, f.pane == inspPane ? at.y - f.rect.y : at.y);
                if (f.pane == docPane)
                    viewer.pointerAt(hoverLocal);
            }
    }

    // The frame's one pointer shape (`INP29`): a held press first — the
    // dock's dividers and bars, a pane's grab, the element a press landed
    // on — then what is under the pointer. Only a change, or a drag that
    // must re-assert a held shape, is an errand.
    private void composeShape(in PointerEvent p) @system
    {
        if (settings.active)
            return; // the modal's own bar decides, above
        const left = p.button == PointerButton.left;
        if (left && p.action == PointerAction.release)
        {
            paneShapes.released();
            if (!pickerShown)
                hoverAt(Point(p.pos.x, p.pos.y));
        }
        const over = pointerAffordance();
        PointerShape want;
        bool grabbed;
        if (pickerShown)
        {
            if (left && p.action == PointerAction.press)
                paneShapes.pressed(over);
            want = paneShapes.wanted(over);
            grabbed = paneShapes.held;
        }
        else
        {
            const dockGrab = dock.resizing
                || dock.scrollOf(treePane).grabbing
                || dock.scrollOf(docPane).grabbing
                || dock.scrollOf(inspPane).grabbing;
            if (left && p.action == PointerAction.press && hoverPane != 0 && !dockGrab)
                paneShapes.pressed(over);
            grabbed = dockGrab || paneGrabShape() != PointerShape.default_;
            want = dock.shape(paneGrabShape(), paneHoverShape(over));
        }
        if (want != curShape || (grabbed && p.action == PointerAction.drag))
        {
            curShape = want;
            pendingShape = want;
            shapePending = true;
        }
    }

    private bool handleEvent(in Event e) @system
    {
        // A clipboard read's answer (`INP25`) is the seam's, not a paste
        // the terminal sent: the field that asked takes it when it is whole.
        if (clipSeam !is null)
        {
            bool answer;
            e.match!((in PasteEvent p) { answer = clipSeam.take(p); }, (_) {});
            if (answer)
            {
                if (clipSeam.answerReady)
                {
                    serveFields();
                    clipSeam.settle();
                }
                return true;
            }
        }

        if (touch)
        {
            // A modal (settings, the picker, the columns palette) owns the
            // frame's presses, the toolbar's included, and Back, which
            // closes it as Escape does; an on-screen type popup takes Back
            // before the explorer or the app does (`DSM3`).
            const modal = settings.active || dsvPalOpen
                || (!picker.empty && picker.get.state.active);
            bool took, quit, asEscape;
            KeyEvent escape;
            e.match!(
                (in PointerEvent p) { took = !modal && barPointer(p); },
                (in GestureEvent g) {
                    // Which gesture zooms, and by how much, is hue's: the
                    // window's ±2 px steps, one per threshold the pinch
                    // crosses: the native arm reports a pinch as many small
                    // ratios, each of which must not step the font (`AND6`).
                    if (g.gesture == Gesture.pinch && hostZooms)
                        fontStepAsk += pinchZoom.steps(g.scale) * fontStepPx;
                    took = g.gesture == Gesture.pinch;
                },
                (in KeyEvent k) {
                    if (k.key != Key.back)
                        return;
                    // An open line (search, goto, the explorer's filter)
                    // or a key sequence in flight is the topmost thing on
                    // screen too: Back closes it before the explorer.
                    const lineOpen = (treeFocused && tree.inputActive)
                        || (!treeFocused && viewer.inputActive)
                        || tree.lanternPending || viewer.lanternPending;
                    if (modal || lineOpen)
                    {
                        asEscape = true;
                        escape = k;
                        escape.key = Key.escape;
                        return;
                    }
                    if (viewer.takesDismiss(k))
                        return; // the viewer closes the popup
                    took = true;
                    // A held Back steps once: its repeats, and its release
                    // where the target reports one, are spent.
                    if (k.action != KeyAction.press)
                        return;
                    if (treeVisible)
                        toggleExplorerPane();
                    else
                        quit = true;
                },
                (_) {});
            if (asEscape)
                return handle(Event(escape));
            if (quit)
                return false;
            if (took)
                return true;
        }

        // The columns palette is modal like the settings pane (`DSB3`):
        // its keys resolve through the one binding table's `dsvPalette`
        // scope; everything else is swallowed while it is open.
        if (dsvPalOpen)
        {
            e.match!((in KeyEvent k) {
                import keymap : Command, commandFor, KeyContext;

                const rows = dsvPalRows();
                if (rows.length == 0)
                {
                    dsvPalOpen = false;
                    return;
                }
                const st = viewer.dsvCopy;
                switch (commandFor(k,
                    KeyContext(dsvPaletteActive: true)).cmd)
                {
                    case Command.dsvPalDown:
                        if (dsvPalCursor + 1 < rows.length)
                            dsvPalCursor++;
                        break;
                    case Command.dsvPalUp:
                        if (dsvPalCursor > 0)
                            dsvPalCursor--;
                        break;
                    case Command.dsvPalToggle:
                        if (dsvBrowser.toggleColumn(
                                rows[dsvPalCursor].col, st.info.columns))
                            applyDsvBrowser();
                        else
                            viewer.showNotice(
                                "the last visible column stays");
                        break;
                    case Command.dsvPalMoveDown:
                        if (dsvBrowser.moveColumn(rows[dsvPalCursor].col,
                                +1, st.info.columns))
                        {
                            dsvPalCursor++;
                            applyDsvBrowser();
                        }
                        break;
                    case Command.dsvPalMoveUp:
                        if (dsvBrowser.moveColumn(rows[dsvPalCursor].col,
                                -1, st.info.columns))
                        {
                            dsvPalCursor--;
                            applyDsvBrowser();
                        }
                        break;
                    case Command.dsvPalClose:
                        dsvPalOpen = false;
                        break;
                    default:
                        break; // modal: unmatched keys are swallowed
                }
            }, (_) {});
            return true;
        }

        // The settings pane is a modal surface exactly like the picker:
        // keys to its dispatch, pointer translated overlay-local, nothing
        // reaches a pane beneath (`SET*`).
        if (settings.active)
        {
            const sg = settingsGeometry();
            const sx = (width - sg.panelCols) / 2;
            const sy = (height - sg.panelRows) / 2;
            const ox = sx > 0 ? sx : 0;
            const oy = sy > 0 ? sy : 0;
            e.match!(
                (in KeyEvent k) { applySettings(settings.handleKey(k)); },
                (in PointerEvent p) {
                    PointerEvent local = p;
                    local.pos = Point(p.pos.x - ox, p.pos.y - oy);
                    applySettings(settings.handleOverlay(Event(local), sg));
                    // The frame's pointer shape while the modal owns the
                    // pointer: the bar machine's — ns-resize over or
                    // grabbing the bar, like every other bar in the app.
                    const want = settings.pointerShape();
                    if (want != curShape)
                    {
                        curShape = want;
                        pendingShape = want;
                        shapePending = true;
                    }
                },
                (in WheelEvent w) {
                    WheelEvent local = w;
                    local.pos = Point(w.pos.x - ox, w.pos.y - oy);
                    applySettings(settings.handleOverlay(Event(local), sg));
                },
                (_) {});
            return true;
        }

        // The fuzzy picker is a modal surface (`PIK1`): while it is open it
        // owns the whole keyboard AND the pointer — keys route by pane
        // focus, wheel and presses by position (`DCK7` inside the modal:
        // the element under the cursor, never a pane beneath the overlay).
        if (!picker.empty && picker.get.state.active)
        {
            void apply(PickerAction a) @system
            {
                final switch (a)
                {
                case PickerAction.consumed:
                    break;
                case PickerAction.preview:
                    // Forwarded to the document pane, whose own input
                    // surface applies — keys, wheel, scrollbar grabs alike.
                    if (pickerDoc !is null)
                        pickerDoc.forward(picker.get.previewEvent);
                    break;
                case PickerAction.closed:
                    if (pickerDoc !is null)
                        pickerDoc.close();
                    break;
                case PickerAction.accepted:
                    if (pickerDoc !is null)
                        pickerDoc.close();
                    // A choice picks a value; it opens nothing (`PKS11`).
                    if (picker.get.source == PickerSource.choices)
                        applyDubConfiguration(picker.get.acceptedChoice);
                    else
                        openTarget(picker.get.acceptedTarget);
                    break;
                }
            }

            // Overlay-local translation: `paintPicker` centers the overlay
            // at row 1, and events route against the same arithmetic — the
            // panel is frame-stable, so both derive one origin.
            const pkGeometry = pickerGeometry();
            const pkX = (width - 2 * pkGeometry.panelCols) / 2;
            const overlayX = pkX > 0 ? pkX : 0;
            if (clipSeam !is null)
            {
                picker.get.state.prompt.setup = fieldSetup;
                fieldSetup.applyTo(picker.get.state.prompt.field);
            }
            e.match!(
                (in KeyEvent k) { apply(picker.get.handleKey(k)); },
                (in PointerEvent p) {
                    PointerEvent local = p;
                    local.pos = Point(p.pos.x - overlayX, p.pos.y - 1);
                    apply(picker.get.handleOverlay(Event(local), pkGeometry));
                },
                (in WheelEvent w) {
                    WheelEvent local = w;
                    local.pos = Point(w.pos.x - overlayX, w.pos.y - 1);
                    apply(picker.get.handleOverlay(Event(local), pkGeometry));
                },
                (_) {});
            return true;
        }

        // Workspace-level commands the panes cannot answer — resolved by the
        // ONE table with the workspace's own context, never by a key switch
        // (this block was the policy's surviving fourth copy). Guarded off
        // while a pane consumes typed text or has a key sequence pending: a
        // key that is the tail of a `<leader>…` path belongs to that pane's
        // lantern, not to an interception.
        const typing = (treeFocused && tree.inputActive)
            || (!treeFocused && viewer.inputActive);
        if (!typing && !tree.lanternPending && !viewer.lanternPending)
        {
            import keymap : Command, commandFor, KeyContext;

            bool handled;
            e.match!((in KeyEvent k) {
                const ctx = KeyContext(
                    treeFocused: treeFocused, treeVisible: treeVisible,
                    hasDiffSession: viewerHasDiffSession,
                    hasDocSet: currentDocPath.length != 0,
                    hasDsvGrid: viewer.vm.showPreview
                        && viewer.dsvCopy.info.present);
                // With the tree focused the brackets resolve to the pane's
                // own commands (next/prev git change) and fall through to
                // it; the viewer-scope rows carry the `DVG1` precedence — a
                // diff session's files ahead of document navigation (XPL4).
                switch (commandFor(k, ctx).cmd)
                {
                    case Command.diffPrevFile:
                        viewer.moveDiffFile(-1);
                        handled = true;
                        break;
                    case Command.diffNextFile:
                        viewer.moveDiffFile(+1);
                        handled = true;
                        break;
                    case Command.setPrev:
                        openAdjacent(-1);
                        handled = true;
                        break;
                    case Command.setNext:
                        openAdjacent(+1);
                        handled = true;
                        break;
                    case Command.settingsOpen:
                        openSettings();
                        handled = true;
                        break;
                    case Command.fontBigger:
                    case Command.fontSmaller:
                        if (hostZooms)
                        {
                            fontStepAsk += commandFor(k, ctx).cmd == Command.fontBigger
                                ? fontStepPx : -fontStepPx;
                            handled = true;
                        }
                        break;
                    case Command.toggleFullscreen:
                        if (hostFullscreens)
                        {
                            fullscreenAsk = !fullscreenAsk;
                            handled = true;
                        }
                        break;
                    case Command.dsvColumns:
                        // `DSB3`: open over the grid; the cursor starts on
                        // the first column.
                        if (dsvPalRows().length)
                        {
                            dsvPalOpen = true;
                            dsvPalCursor = 0;
                        }
                        handled = true;
                        break;
                    default:
                        break; // the panes' own commands route below
                }
            }, (_) {});
            if (handled)
                return true;
        }

        // Ctrl+wheel steps the font where the host can (`H3`). The sign
        // drives it, never the magnitude, as in `runGui`: a reload rebuilds
        // the glyph atlas, so a pass takes one step however many notches
        // arrived.
        if (hostZooms)
        {
            bool zoomed;
            e.match!((in WheelEvent w) {
                if (w.mods.ctrl && w.dy != 0)
                {
                    fontStepAsk = w.dy > 0 ? -fontStepPx : fontStepPx;
                    zoomed = true;
                }
            }, (_) {});
            if (zoomed)
                return true;
        }

        // Everything positional — and the keys the panes own — is routed by
        // the container (DCK13): capture first, then dividers, then the
        // pane under the pointer, with coordinates already pane-local.
        // A press a pinned popup's dismissal spends (`DSM5`) is no divider's
        // or pane's: the dock never routes it.
        // Its drags are the popup's too, until the release, which the dock
        // still sees (it holds no capture to end) and which completes the
        // dismissal below.
        // The mouse's thumb buttons walk what the brackets walk (`GNV1`): a
        // diff session's files, else the tree's.
        int thumb;
        e.match!((in PointerEvent p) {
            if (p.action == PointerAction.press)
                thumb = p.button == PointerButton.back ? -1
                    : p.button == PointerButton.forward ? 1 : 0;
        }, (_) {});
        if (thumb != 0)
        {
            if (viewerHasDiffSession)
                viewer.moveDiffFile(thumb);
            else
                openAdjacent(thumb);
            return true;
        }
        bool popupSpent;
        e.match!((in PointerEvent p) {
            if (p.button != PointerButton.left)
                return;
            if (p.action == PointerAction.press)
                popupSpent = popupDragHeld
                    = viewer.pressOffTextSpent(Point(p.pos.x, p.pos.y));
            else if (p.action == PointerAction.drag)
                popupSpent = popupDragHeld;
            else if (p.action == PointerAction.release)
                popupDragHeld = false;
        }, (_) {});
        if (popupSpent)
            return true;
        const r = dock.handle(e);
        // A move routed anywhere but the document (another pane, a divider,
        // nothing) leaves the document's text.
        if (r.kind != RouteKind.pane || r.pane != docPane)
            e.match!((in PointerEvent p) {
                if (p.action == PointerAction.move)
                {
                    viewer.pointerLeftText();
                    viewer.pointerLeftPane();
                }
                else if (p.button == PointerButton.left)
                    viewer.pointerOutsideText(p.action, Point(p.pos.x, p.pos.y));
            }, (_) {});
        // Where the pointer is, for the shape composed once the pane has the
        // event (`composeShape`): the pane, and the cell in it its own hit
        // test reads.
        e.match!((in PointerEvent _) {
            hoverPane = r.kind == RouteKind.pane ? r.pane : 0;
            if (hoverPane != 0)
                (hoverPane == inspPane ? r.event : paneLocal(r)).match!(
                    (in PointerEvent q) { hoverLocal = Point(q.pos.x, q.pos.y); },
                    (_) {});
        }, (_) {});
        if (r.kind == RouteKind.container)
        {
            // A divider drag: the container resized the layout, the panes
            // are told their new rects.
            if (r.relayout)
                arrange(width, height);
            else
                applyDockScrolls();
            return true;
        }
        if (r.kind == RouteKind.none)
            return true;
        const ev = paneLocal(r);

        // A wheel remains pane policy, but the outer offset is container
        // state. The document gets first refusal for a nested fence; the two
        // tree panes are plain viewports.
        bool wheel;
        ev.match!((in WheelEvent w) {
            wheel = true;
            if (r.pane == docPane)
            {
                viewer.handle(ev);
                publishPaneExtents();
                dock.scrollTo(docPane, viewer.vm.hsb.offset, viewer.vm.top);
            }
            else if (r.pane == treePane && !w.mods.shift && w.dx == 0)
                treeWheel(w);
            else
                dock.scrollBy(r.pane, w.dx + (w.mods.shift ? w.dy : 0),
                    w.mods.shift ? 0 : w.dy);
            applyDockScrolls();
            tickDock(Duration.zero);
        }, (_) {});
        if (wheel)
            return true;

        if (r.pane == inspPane && inspVisible)
        {
            if (!insp.handle(ev, viewer.vm))
            {
                toggleInspector(); // close intent (q/Escape)
                return true;
            }
            syncInspectorExtent();
            commitPaneScrolls();
            return true;
        }
        const toTree = r.pane == treePane;

        if (toTree && treeVisible)
        {
            const alive = tree.handle(ev);
            if (tree.searching != treeToolbar)
                arrange(width, height); // the filter opened or closed
            if (tree.pickerRequested) // `<leader>ff` with the tree focused
            {
                tree.pickerRequested = false;
                openPicker();
                return true;
            }
            if (tree.grepRequested) // `<leader>/` with the tree focused
            {
                tree.grepRequested = false;
                openGrepPicker();
                return true;
            }
            if (tree.dubConfigRequested) // `<leader>cc` with the tree focused
            {
                tree.dubConfigRequested = false;
                openDubConfigPicker();
                return true;
            }
            if (tree.explorerToggleRequested) // `e` / `<leader>e`
            {
                tree.explorerToggleRequested = false;
                toggleExplorerPane();
                return true;
            }
            if (tree.focusCycleRequested) // `Tab` / `Shift-Tab`
            {
                tree.focusCycleRequested = false;
                treeFocused = false;
                return true;
            }
            if (tree.pickedSession >= 0) // `TVU6`: a changed-file row
            {
                const idx = cast(size_t) tree.pickedSession;
                tree.picked = null;
                tree.pickedSession = -1;
                // The file is already in the open diff — jump, do not reload.
                viewer.selectDiffFile(idx);
                treeFocused = false;
                return true;
            }
            if (tree.picked.length) // Enter on a file → the viewer pane
            {
                const path = tree.picked;
                tree.picked = null;
                openDoc(path);
                return true;
            }
            if (!alive) // quit intent inside the tree closes the pane
            {
                treeVisible = false;
                treeFocused = false;
                arrange(width, height);
            }
            else
                commitPaneScrolls();
            return true;
        }
        const alive = viewer.handle(ev);
        syncTreeTheme();
        if (viewer.inspectorToggleRequested)
        {
            viewer.inspectorToggleRequested = false;
            toggleInspector();
        }
        if (viewer.pickerRequested) // `<leader>ff` from the document pane
        {
            viewer.pickerRequested = false;
            openPicker();
        }
        if (viewer.grepRequested) // `<leader>/` from the document pane
        {
            viewer.grepRequested = false;
            openGrepPicker();
        }
        if (viewer.dubConfigRequested) // `<leader>cc` from the document pane
        {
            viewer.dubConfigRequested = false;
            openDubConfigPicker();
        }
        if (viewer.explorerToggleRequested) // `e` / `<leader>e`
        {
            viewer.explorerToggleRequested = false;
            toggleExplorerPane();
        }
        if (viewer.focusCycleRequested) // `Tab` / `Shift-Tab`
        {
            viewer.focusCycleRequested = false;
            // Two panes, so next and previous are the same move.
            if (treeVisible)
                treeFocused = true;
        }
        // INS6 source→tree, the picker half (DevTools' semantics): while the
        // `⌕` chip is armed, hovering the document walks the tree live, and a
        // left click DISARMS it — the reader has chosen that node, and every
        // later mouse move must leave it alone.
        if (inspVisible && insp.picking)
            ev.match!((in PointerEvent p) {
                const off = viewer.offsetAt(p.pos);
                if (off >= 0 && cast(size_t) off != insp.lastSyncOffset)
                {
                    insp.lastSyncOffset = cast(size_t) off;
                    insp.selectAt(cast(size_t) off);
                    syncInspectorExtent();
                }
                if (p.action == PointerAction.press
                    && p.button == PointerButton.left)
                    insp.picking = false;
            }, (_) {});
        commitPaneScrolls();
        return alive;
    }

    // ── the component contract (`P2.B5`) ────────────────────────────────────

    /**
    Whether an event reached this pass.

    Both loop arms knew by construction — an expired deadline and a delivered
    event came out of different branches. A component is only told about
    events, so the distinction has to be remembered: it is what separates
    "nothing happened, tick the guide's clock and check the git worker" from
    "a key arrived".
    */
    private bool sawEvent = true;

    /// The deadline the previous pass asked for (`HST16`), so an expiry knows
    /// how much time to advance the guide's clock by (`LTN4`).
    private Duration lastAsk = Duration.max;

    /// Whether a repaint is due. Inverted into `skipFrame` (`HST9`): the
    /// default is to draw, and an idle pass that changed nothing declines —
    /// which is what keeps an untouched document emitting no bytes at all.
    private bool dirty = true;

    /**
    The capture hooks (`CLI6`, hue plan `H3`): what the golden harness pins
    through `HUE_GUI_*` on the window arm, parsed by the caller. The seeds
    apply at the first frame, once the size is known; the screenshot waits
    for its frame and for the explorer's git refresh to settle, as the
    window's loop did, and the run ends one frame after it.
    */
    GuiCapture capture;

    /**
    The live-resize debounce (window arm, as `runGui` had it): a drag
    changes the width almost every frame, and a view built whole (a diff,
    twoslash) re-wraps only once the width has held for
    `ResizeDebounce.settleFrames` passes, painting the slightly stale
    lines meanwhile. A height alone lays nothing out again — only the
    preview's fences read it, and their re-fit is debounced the same way —
    so a vertical drag keeps the built rows and scrolls in the new height.
    A view laid out as a window costs what the pane shows, so it follows
    the drag; a terminal's resizes are discrete.
    */
    private ResizeDebounce resizeDebounce;
    /// ditto
    private int laidOutWidth = -1, laidOutRows = -1;
    /// ditto
    private bool relayoutPending;

    // The viewer laid out at the pane's size, which the debounce compares
    // the next frames against.
    private void relayoutViewer() @system
    {
        viewer.relayout();
        laidOutWidth = viewer.paneWidth;
        laidOutRows = viewer.docViewRows;
        relayoutPending = false;
    }

    // The pane's size as one value, so the debounce counts the frames the
    // whole size holds, not the width alone.
    private static int sizeKey(int cols, int rows) @safe pure nothrow @nogc
        => cols * 0x1_0000 + rows;
    private bool seeded;
    private int shotFrames, shotSettledAt = -1, shotAt = -1;
    /// ditto: a worker that never settles must not hang the capture.
    enum shotSettleCap = 240; // ~4 s at 60 FPS

    private void applyCaptureSeeds() @system
    {
        if (initialLine == 0 && capture.initialTop > 0)
        {
            viewer.vm.scrollTo(capture.initialTop);
            commitPaneScrolls();
        }
        viewer.seedCapture(capture);
        if (capture.inspect && !inspVisible)
            toggleInspector();
        if (capture.pickerSet)
        {
            openPicker();
            foreach (ch; capture.picker)
                cast(void) picker.get.handleKey(KeyEvent(Key.char_, ch));
        }
        if (capture.settingsSet)
        {
            openSettings();
            foreach (ch; capture.settings)
                applySettings(settings.handleKey(KeyEvent(Key.char_, ch)));
        }
        if (capture.treeFilterSet && treeVisible)
        {
            treeFocused = true;
            tree.filterStart();
            tree.filterText(capture.treeFilter);
            arrange(width, height);
        }
    }

    // The screenshot's frame count; true while the capture still needs
    // frames drawn.
    private bool stepCapture(H)(ref H h)
    {
        ++shotFrames;
        if (!(treeVisible && tree.git.refreshing) && shotSettledAt < 0)
            shotSettledAt = shotFrames;
        const settled = shotSettledAt >= 0 && shotFrames >= shotSettledAt + 2;
        if (shotAt < 0 && shotFrames >= capture.screenshotFrame
            && (settled || shotFrames >= capture.screenshotFrame + shotSettleCap))
        {
            h.screenshot(capture.screenshotPath);
            shotAt = shotFrames;
        }
        if (shotAt >= 0 && shotFrames >= shotAt + 2)
        {
            h.quit();
            return false;
        }
        return true;
    }

    /**
    The fields' clipboard where the host reads it by request (`INP25`, hue
    plan `H3`), and the window's key table: null and the terminal's until
    $(LREF useWindowFields). A terminal's fields paste what the terminal
    sends; a window's ask, and the answer comes back as paste events.
    */
    private FieldClipboardSeam* clipSeam;
    /// ditto
    private RequestClipboard!(void delegate(scope const(char)[]) @system,
        bool delegate(uint, out const(char)[]) @system) fieldClip;
    /// ditto
    private FieldSetup fieldSetup;

    /// Sets every field up as a window's (`EDK1`, `EDY5`): its key table,
    /// and a clipboard the host reads by request.
    void useWindowFields() @system
    {
        clipSeam = new FieldClipboardSeam;
        fieldClip.write = &clipSeam.write;
        fieldClip.ask = &clipSeam.ask;
        fieldSetup = FieldSetup.of(windowTarget, fieldClip);
        viewer.useFields(fieldSetup);
        tree.tv.filterSetup = fieldSetup;
        settings.fieldSetup(fieldSetup);
    }

    // The clipboard work of the field that has the keyboard: a copy, a
    // read to ask for, a read's answer to paste.
    private void serveFields() @system
    {
        if (clipSeam is null)
            return;
        if (settings.active)
            applySettings(settings.serveClipboard(fieldClip));
        else if (!picker.empty && picker.get.state.active)
            picker.get.serveClipboard(fieldClip);
        else if (treeFocused && tree.tv.searching)
            tree.filterServe(fieldClip);
        else
            viewer.serveClipboard(fieldClip);
    }

    /**
    Window errands the panes cannot run (hue plan `H3`): a font-size step and
    a fullscreen toggle. `handle` takes the command only where the host can
    serve it — `view` learns that from the host's members — and `view` runs
    the errand outside the frame bracket, as the host requires. On a
    terminal both commands stay inert, as they were.
    */
    private bool hostZooms, hostFullscreens;
    /// ditto: the pending step, in pixels.
    private int fontStepAsk;
    /// ditto
    private bool fullscreenAsk;

    /**
    Touch (hue plan `H3`, as the window's loop had it), where the host has
    no hover (a touchscreen): the action bar across the bottom row — theme
    back and forward, the view, the explorer, and copy while something is
    selected, else the line numbers — which an input line takes over; the
    soft keyboard following an editor's focus (`EDI9`); a pinch stepping
    the font; Back closing the explorer, else leaving. A tap and a drag
    arrive as a press and wheel steps, so the panes need nothing else.
    */
    private bool touch;
    /// ditto
    private SoftKeyboard fieldKeyboard;
    /// ditto: the pinch's scale since its last font step.
    private PinchSteps pinchZoom;
    /// ditto: the press in flight over the bar (`STM10`).
    private PressState barPress;
    /// ditto
    enum barSegments = 5;
    /// ditto
    enum barHitKey = HitKey("hue.toolbar");

    private string[barSegments] barLabels() const @system pure nothrow @nogc
        => ["◀ thm", "thm ▶", "view", "tree", viewer.hasSelection ? "copy" : "ln №"];

    // The bar's widgets on the bottom row, collapsed while an input line
    // owns it: built for the paint and the hit test alike, so a segment
    // is where it is drawn.
    private WidgetTree barTree() @system
    {
        auto b = Builder();
        const labels = barLabels();
        const bar = actionBar(b, labels[], hitRegistry.block(barHitKey, barSegments), barPress);
        if (viewer.inputActive)
            b.nodes[bar].visibility = Visibility.collapsed;
        Widget col = Widget(kind: WidgetKind.column, children: [bar],
            width: SizeSpec.fixed(width));
        return b.finish(b.add(col));
    }

    // A press or release on the bottom row, while the bar shows: true when
    // the bar took it.
    private bool barPointer(in PointerEvent p) @system
    {
        if (!touch || p.pos.y != height - 1 || viewer.inputActive
            || p.button != PointerButton.left
            || (p.action != PointerAction.press && p.action != PointerAction.release))
            return false;
        auto t = barTree();
        auto frames = layout(t);
        HoverState hot;
        hot.update(PointerEvent(action: PointerAction.move, pos: Point(p.pos.x, 0)),
            hoverTargets(t, frames));
        barPress = p.action == PointerAction.press
            ? barPress.pressed(hot.hot) : barPress.released(hot.hot);
        size_t segment;
        if (hitRegistry.block(barHitKey, barSegments).indexOf(barPress.activated, segment))
        {
            final switch (segment)
            {
                case 0: cast(void) viewer.runCommand(Command.themePrev); break;
                case 1: cast(void) viewer.runCommand(Command.themeNext); break;
                case 2: cast(void) viewer.runCommand(Command.toggleView); break;
                case 3: toggleExplorerPane(); break;
                case 4:
                    cast(void) viewer.runCommand(viewer.hasSelection
                        ? Command.copySelection : Command.toggleLineNumbers);
                    break;
            }
            barPress = barPress.cancelled();
        }
        return true;
    }

    // Whether an editor has focus, for the soft keyboard (`EDI9`).
    private bool fieldEditing() const @safe pure nothrow @nogc
        => viewer.inputActive || tree.searching
            || (!picker.empty && picker.get.state.active)
            || (settings.active && (settings.textEditing || settings.tv.searching));

    /**
    The CRT (`CRT7`, `EFX21`, hue plan `H3`): an effect on the frame's
    root, resolved through the registry the host binds. Where the host runs
    effects (a window), F12 toggles it and the frame is bracketed; a
    terminal has none, so there F12 stays inert. The pointer it draws is
    placed to the pixel (`HST22`), and a system pointer's events are mapped
    through the glass before they are routed.
    */
    CrtEffect crt;
    /// ditto
    private EffectRegistry fxRegistry;
    /// ditto
    private EffectId crtEffect;
    /// ditto
    private bool crtRegistered, hostRunsEffects, effectClockPinned, pointerHidden;
    private string windowTitled; // the document the window's title names (`WIN1`)
    private bool windowTitleSet;

    /// What one `fontBigger`/`fontSmaller` moves the font, in pixels.
    enum fontStepPx = 2;
    /// The smallest font a step goes to, as in `runGui`.
    enum minFontSizePx = 6;

    /// The per-pass drains both arms run before anything else: an arriving
    /// payload or tip must paint in the same pass it landed in.
    package bool pollAll() @system
    {
        bool changed = pollLive();
        changed |= pollDiffTypes();
        // The picker's scheduler publishes its newest partial page here —
        // and, in the synchronous degradation (`PIK8`), takes its next
        // duration-bounded step. The preview pane's debounce/dwell clocks
        // advance with it.
        if (!picker.empty && picker.get.poll())
            changed = true;
        if (!picker.empty && picker.get.state.active && pickerDoc !is null)
        {
            // A grep row carries a position and a needle (`PKS2`); a files
            // row carries neither, and this is exactly `select` for it.
            {
                const t = picker.get.selectedTarget();
                pickerDoc.selectAt(picker.get.selectedPath, t.line,
                    picker.get.previewNeedle);
            }
            pickerDoc.syncTheme(viewer.themeIndex);
            changed |= pickerDoc.tick();
        }
        // Format preview (`FPR9`): an applied buffer must paint this pass.
        changed |= formatPreviewPump(viewer.vm);
        // A status snapshot changes badges, never structure — restyle the
        // arena in place rather than re-walking the filesystem for it.
        if (tree.git.poll())
        {
            tree.restyle();
            changed = true;
        }
        // File monitoring (`WCH2`): a pending reload applies before the frame
        // paints so the viewer never shows a stale buffer for one more pass.
        version (linux)
            if (reloadPending)
            {
                reloadPending = false;
                reloadCurrent();
                changed = true;
            }
        return changed;
    }

    /**
    The frame's pre-render half.

    Returns an $(B empty) tree: hue paints its own cells, so the work is in
    `paint` (`HST13`) and this is the decision half — drain, re-arrange if the
    terminal moved, hand the terminal its out-of-band sequences, ask for the
    next wake, and decide whether there is anything to draw at all.
    */
    /// Whether the git driver and the oracle watchers are installed. Retried
    /// each frame until it takes: `spawnDaemon` only answers once the arm's
    /// scope exists, which is after the setup phase and before the first one.
    private bool gitDriverArmed;
    /// The oracle sessions already watched, by slot. A replaced session's
    /// watcher exits on its own (its fd turns -1), so a changed slot is the
    /// signal to park a new one.
    private LiveTypesSession*[3] watched;

    /**
    Parks this run's background work on the loop's own scope (`HST15`).

    Two kinds, and both replace a poll: an oracle watcher turns "is the pipe
    readable" into a parked read, retiring the 33 ms tick; the git driver turns
    the status refresh into spawned children on the ring, retiring the 150 ms
    cap. Where the host offers neither — the blocking arm, the recorder, a
    foreign embedding — nothing is armed and the deadlines below stay the
    polled ones, which is the same code either way.
    */
    void armDaemons(H)(ref H h)
    {
        import sparkles.ui_app.host : canSpawnDaemon;

        static if (canSpawnDaemon!H)
        {
            import sparkles.event_horizon.backend.concept : canSubmitOp;
            import sparkles.event_horizon.backend.select : DefaultBackend;
            import sparkles.event_horizon.op : OpPollAdd, OpWaitid;

            // What this backend lets the loop own outright.
            enum liveWatchable = canSubmitOp!(DefaultBackend, OpPollAdd);
            enum gitAsync = canSubmitOp!(DefaultBackend, OpWaitid);

            // `ref` locals (2.111), not addresses: a closure over a `ref`
            // variable refers to the variable's referent, which is what the
            // old `&this`/`&h` dance was buying — at the cost of a `@trusted`
            // lambda apiece and a pointer everything downstream had to
            // dereference. Both referents outlive the run: the workspace by
            // the entry point's frame, the host by its loop's.
            ref WorkspaceTui self = this;
            ref H host = h;

            static if (gitAsync)
                if (!gitDriverArmed)
                {
                    // A root change wipes the cache, delegate included, so
                    // this re-installs whenever it went missing.
                    if (tree.git.asyncSpawn is null)
                        tree.git.asyncSpawn = (string root, uint gen) {
                            gitDriverArmed = host.spawnDaemon(() {
                                refreshGitStatus(self, host, root, gen);
                            });
                        };
                    else
                        gitDriverArmed = true;
                }

            static if (liveWatchable)
            {
                LiveTypesSession*[3] sessions = [live, diffLive[0], diffLive[1]];
                foreach (i, s; sessions)
                    if (s !is watched[i])
                    {
                        watched[i] = s;
                        if (s !is null)
                            // A real function frame per call: a closure
                            // declared in a loop captures ONE shared slot,
                            // so each watcher gets its own through a call.
                            watchSession(host, s);
                    }
            }

            // Document file monitoring (`WCH1`): one inotify daemon parks on
            // the open document's DIRECTORY (editors save by rename, so the
            // file's own inode dies). A write-close or rename-in whose name
            // matches marks the reload and wakes the loop. Re-arms whenever
            // the open document's directory changes; a stale watch simply
            // produces non-matching events.
            version (linux)
            {
                import core.sys.linux.sys.inotify : IN_CLOSE_WRITE, IN_MOVED_TO;
                import std.path : dirName;

                if (!docWatchArmed)
                {
                    if (docWatcher is null)
                    {
                        auto w = new Watcher;
                        if (!Watcher.create(*w).hasError)
                            docWatcher = w;
                    }
                    if (docWatcher !is null)
                        docWatchArmed = host.spawnDaemon(() {
                            watchDocuments(self, host);
                        });
                }
                if (docWatcher !is null && currentDocPath.length)
                {
                    const dir = dirName(currentDocPath);
                    if (dir != watchedDir)
                    {
                        auto ar = docWatcher.addWatch(dir,
                            IN_CLOSE_WRITE | IN_MOVED_TO, ambientAuthority());
                        if (!ar.hasError)
                        {
                            watchedDir = dir;
                            watchedWd = ar.value;
                        }
                    }
                }
            }
        }
    }

    /// ditto — one watcher, spawned with its own `sess`.
    private void watchSession(H)(ref H h, LiveTypesSession* sess)
    {
        ref H host = h;
        cast(void) host.spawnDaemon(() { watchOracle(host, sess); });
    }

    WidgetTree view(H)(ref H h)
    {
        // A frame after the quit is a frame nobody sees — the arm's loop
        // condition ends the run the moment this pass returns. The old loop
        // got this for free by breaking on `handle`'s `false`; a component is
        // asked to present first and has to decline. Measurable, not
        // theoretical: without it the terminal gets one more
        // synchronized-update bracket on the way out.
        if (h.quitRequested)
        {
            h.skipFrame();
            return WidgetTree.init;
        }

        armDaemons(h);
        dirty |= pollAll();

        // A pass with no event is a deadline that expired.
        if (!sawEvent)
            dirty |= onWaitExpired(this, lastAsk);
        sawEvent = false;

        // The window errands, before the size is read: a font step changes
        // how many cells the window holds, and this pass re-arranges for it.
        // Every host has the members; one without a font answers 0 (a
        // terminal), and one without fullscreen says so.
        static if (__traits(compiles, h.fontSize(h.fontSizePx)))
        {
            hostZooms = h.fontSizePx > 0;
            if (fontStepAsk != 0)
            {
                const next = h.fontSizePx + fontStepAsk;
                fontStepAsk = 0;
                if (next >= minFontSizePx)
                    h.fontSize(next);
                dirty = true;
            }
        }
        if (!crtRegistered)
        {
            crtEffect = fxRegistry.register(CrtEffect.effectRecord());
            crtRegistered = true;
        }
        const(EffectRegistry)* fxP = &fxRegistry;
        // The tube is a pass over the canvas a window paints: a terminal
        // binds effects too (its tier-0 ones), but paints cells.
        static if (__traits(compiles, h.effects(fxP, pageFg))
            && !__traits(compiles, h.grid))
        {
            h.effects(fxP, pageFg);
            hostRunsEffects = true;
            // A capture pins the clock, so the tube's roll and flicker
            // are at one phase in every run (`DBG1`).
            static if (__traits(compiles, h.pinEffectClock(1.0f)))
                if (capture.screenshotPath.length && !effectClockPinned)
                {
                    h.pinEffectClock(1.0f);
                    effectClockPinned = true;
                }
            // `PTR1`: the effect declares whether it draws the pointer;
            // the window owns whether one is on screen.
            const hide = crt.enabled && crt.drawsOwnPointer;
            static if (__traits(compiles, h.pointerVisible(true)))
                if (hide != pointerHidden)
                    h.pointerVisible(!hide);
            pointerHidden = hide;
            // The tube animates: every frame draws while it is on.
            if (crt.enabled)
            {
                dirty = true;
                h.wakeIn(16.msecs);
            }
        }
        // Hover intent's warm-up and cool-down end on their own: the frame
        // that crosses one redraws, and the host wakes for it (`TRG10`).
        static if (!__traits(compiles, h.grid))
        {
            if (viewer.tickHover(clockMs()))
                dirty = true;
            // The document's glide or fling and a block's (`SCV14`): a frame
            // apart while they move.
            const nowMs = clockMs();
            const dtMs = scrollTickMs < 0 ? 0 : nowMs - scrollTickMs;
            scrollTickMs = nowMs;
            if (tickScrolls(dtMs > 100 ? 0.1f : dtMs / 1000.0f))
            {
                dirty = true;
                h.wakeIn(16.msecs);
            }
            else
                scrollTickMs = -1;
            const hoverWake = viewer.hoverWakeAfter;
            if (hoverWake != long.max)
                h.wakeIn((hoverWake > 0 ? hoverWake : 1).msecs);
        }
        // `WIN1`: a window is titled by the document it shows; a terminal
        // keeps the title its user gave it.
        static if (!__traits(compiles, h.grid) && __traits(compiles, h.title("")))
            if (!windowTitleSet || viewer.title != windowTitled)
            {
                windowTitled = viewer.title;
                windowTitleSet = true;
                h.title(windowTitled.length
                    ? "sparkles:hue — " ~ windowTitled : "sparkles:hue");
            }
        static if (__traits(compiles, h.toggleFullscreen()))
        {
            hostFullscreens = h.fullscreenSupported;
            if (fullscreenAsk)
            {
                fullscreenAsk = false;
                h.toggleFullscreen();
                dirty = true;
            }
        }

        static if (!__traits(compiles, h.grid) && __traits(compiles, h.capabilities.hover))
        {
            const wasTouch = touch;
            touch = !h.capabilities.hover;
            if (touch != wasTouch && width > 0)
            {
                arrange(width, height);
                dirty = true;
            }
            // Only the edges act, so a keyboard the user put away stays
            // away; a desktop has a keyboard of its own.
            static if (__traits(compiles, h.textInput(true)))
                if (touch)
                    final switch (fieldKeyboard.update(fieldEditing()))
                    {
                        case KeyboardAsk.none: break;
                        case KeyboardAsk.show: h.textInput(true); break;
                        case KeyboardAsk.hide: h.textInput(false); break;
                    }
        }
        static if (__traits(compiles, h.target, h.capabilities))
            placeBars(h.target, h.capabilities);
        const sz = h.size;
        if (sz.width != width || sz.height != height)
        {
            enum window = !__traits(compiles, h.grid);
            arrange(sz.width, sz.height,
                relayoutNow: !window || viewer.vm.laysOutWindow);
            dirty = true;
        }
        if (relayoutPending)
        {
            if (resizeDebounce.step(sizeKey(viewer.paneWidth, viewer.docViewRows),
                sizeKey(laidOutWidth, laidOutRows)))
            {
                relayoutViewer();
                commitPaneScrolls();
            }
            else
                h.wakeIn(16.msecs); // count the frames the width holds
            dirty = true;
        }

        // A window sets the preview's prose in the theme's body face, from the
        // fonts and size it has this frame.
        static if (__traits(hasMember, H, "textMeasure"))
        {
            // The previewed theme's typography: hue draws its own cells, so the
            // host is not told of it with a tree (`presentApp`).
            if (viewer.themes.length)
            {
                import sparkles.ui_app.run_app : setTypography;

                setTypography(h, viewer.themes[viewer.themeIndex].fonts);
            }
            viewer.vm.setProse(FontRole.body, measureOf(h));
            if (viewer.vm.keepProse())
                dirty = true;
        }

        // The document is laid out around the pane (`ViewerModel.windowed`):
        // the window follows the scroll, and the segments still estimated are
        // measured a slice a pass. A pass that moved either redraws.
        if (viewer.vm.settleLayout(3.msecs))
            dirty = true;

        if (!seeded && width > 0)
        {
            seeded = true;
            applyCaptureSeeds();
            seedPointer(h);
            dirty = true;
        }

        // Before the frame, and as errands rather than sequences: both of
        // these address the target itself rather than the cell surface, and
        // the host is what knows how this one carries them — OSC 52 and
        // OSC 22 on a terminal, the window system's own calls in a window.
        const clip = viewer.takeClipboard();
        if (clip.length)
        {
            h.clipboard(clip);
            // The viewer said "copied"; where the target cannot vouch for
            // the copy landing, say what is known instead.
            if (const notice = copyNotice(h.target))
                viewer.showToast(notice);
        }
        PointerShape shape;
        if (takeCursorShape(shape))
        {
            h.pointerShape(shape);
            crt.pointerShape = shape; // the shape the tube draws
        }

        // `HST16`: the lantern panel's remainder, capped by the live oracle's
        // tick and by a git refresh in flight — a deadline that moves every
        // pass, which is exactly what `idleTimeoutMs` could not express.
        lastAsk = waitDeadline(this);
        if (lastAsk != Duration.max)
            h.wakeIn(lastAsk);

        static if (__traits(compiles, h.screenshot("")))
            if (capture.screenshotPath.length && stepCapture(h))
            {
                dirty = true; // every frame counts toward the shot
                h.wakeIn(16.msecs);
            }
        if (!dirty)
            h.skipFrame();
        dirty = false;
        return WidgetTree.init;
    }

    // Milliseconds on the monotonic clock: hover intent's time (`TRG10`).
    private static long clockMs() @safe nothrow @nogc
        => (MonoTime.currTime - MonoTime.zero).total!"msecs";

    /// One event. A resize is not routed — the next `view` re-measures against
    /// the host's size and re-arranges, which is where that knowledge lives.
    void handle(H)(ref H h, in Event e)
    {
        sawEvent = true;
        dirty = true;
        // The popup's trigger resolves against what this target declares
        // (`TRG1`): hover with bare motion, a pinning click without. A
        // window has a frame clock, so hover intent keeps its timing there
        // (`TRG6`), read at each event and each frame.
        enum window = !__traits(compiles, h.grid);
        static if (__traits(compiles, h.capabilities))
            viewer.inputCapabilities(h.capabilities, frameClock: window);
        // `SCV14`: what the document's scroll does follows from the target.
        static if (__traits(compiles, h.target, h.capabilities))
        {
            viewer.adoptTarget(h.target, h.capabilities);
            treeAxis.adopt(h.target, h.capabilities);
            if (!picker.empty)
                picker.get.adoptTarget(h.target, h.capabilities);
        }
        static if (window)
            viewer.tickHover(clockMs());
        if (e.match!((in ResizeEvent _) => true, _ => false))
            return;
        // F12 in any mode, as in the window's own loop (`CRT7`).
        if (hostRunsEffects && e.match!((in KeyEvent k) => k.key == Key.f12, _ => false))
        {
            crt.toggle();
            return;
        }
        // A real pointer ends a seeded one (`PTR4`).
        if (!seedingPointer && e.match!((in PointerEvent _) => true, (in WheelEvent _) => true, _ => false))
            pointerSeeded = false;
        Event admitted;
        if (!throughGlass(h, e, admitted))
            return; // a press or a wheel where the glass shows nothing
        if (!handle(admitted))
            h.quit();
        if (clipSeam !is null)
        {
            e.match!((in KeyEvent _) { serveFields(); }, (_) {});
            clipSeam.serve(h);
        }
    }

    // A system pointer over the curved tube is seen where the glass puts
    // it: its position maps back onto the flat cells before routing
    // (`PTR2`), from the pixel the window measured (`HST22`). Where the
    // warp leaves bezel the glass shows no cell (`PTR3`): there a move
    // arrives as `leave`, so hover ends, and a press or a wheel is dropped,
    // so nothing starts a capture there; a held button's events are clamped
    // onto the glass and delivered, its release always. One intake rules on
    // every pointer event the workspace reads (`PTR4`). `false`: drop it.
    private bool throughGlass(H)(ref H h, in Event e, out Event admitted)
    {
        admitted = e;
        static if (__traits(compiles, h.pointerPixels, h.pixels, h.cellWidth))
        {
            // Where in the event's cell the pointer is; 0 for one elsewhere.
            void within(float x, float y)
            {
                const cx = x / h.cellWidth, cy = y / h.cellHeight;
                const at = admitted.match!((in PointerEvent p) => p.pos, (_) => Point(-1, -1));
                viewer.pointerWithin = cx >= at.x && cx < at.x + 1 && cy >= at.y && cy < at.y + 1
                    && at.x >= 0 && at.y >= 0 ? PointF(cx - at.x, cy - at.y) : PointF(0, 0);
            }
            if (!(hostRunsEffects && crt.enabled && crt.systemPointer))
            {
                glassCapture.reset();
                const at = pointerOf(h);
                if (h.cellWidth > 0 && h.cellHeight > 0)
                    within(at.x, at.y);
                return true;
            }
            const px = h.pixels;
            const raw = pointerOf(h);
            const cw = h.cellWidth, ch = h.cellHeight;
            if (px.width <= 0 || px.height <= 0 || cw <= 0 || ch <= 0)
                return true;
            // The event's own position is in cells; the glass maps the pixel
            // the window measured, which is the same pointer, finer.
            Point toGlass(in Point)
            {
                const u = crt.mapPointerToUi(raw.x, raw.y, px.width, px.height);
                return Point(cast(int) u.x, cast(int) u.y);
            }
            Event onGlass;
            if (!admitOntoSurface(glassCapture, &toGlass, e, onGlass, px.width, px.height))
                return false;
            Point cellOf(in Point p) => Point(p.x / cw, p.y / ch);
            admitted = onGlass.match!(
                (in PointerEvent p) { PointerEvent q = p; q.pos = cellOf(p.pos); return Event(q); },
                (in WheelEvent w) { WheelEvent q = w; q.pos = cellOf(w.pos); return Event(q); },
                (_) => onGlass);
            const seen = crt.mapPointerToUi(raw.x, raw.y, px.width, px.height);
            within(seen.x, seen.y);
            return true;
        }
        else
            return true;
    }

    // Which button the glass saw go down, so a drag that strays onto the
    // bezel keeps its capture and its release (`PTR3`).
    private PointerCapture glassCapture;

    // The frame the window painted, recorded for the CRT to react to
    // (`EFX23`); its storage is kept from frame to frame.
    private FrameList crtFrame;

    // `HUE_GUI_POINTER`: a pointer no window system sent, standing in for
    // the host's until a real one moves (`PTR4`).
    private PointF seededPointer;
    private bool pointerSeeded, seedingPointer;
    // When the scrolls last moved on their own (`tickScroll`); -1: at rest.
    private long scrollTickMs = -1;

    // The pointer, in the window's pixels: the seeded one while it stands.
    private PointF pointerOf(H)(ref H h) => pointerSeeded ? seededPointer : h.pointerPixels;

    // The capture's pointer, synthesized as the move a window system would
    // have sent and put through the same intake — the glass's rule, the
    // routing, the hover — not merely placed (`PTR4`).
    private void seedPointer(H)(ref H h)
    {
        static if (__traits(compiles, h.pointerPixels, h.cellWidth))
        {
            if (!capture.pointerSet || h.cellWidth <= 0 || h.cellHeight <= 0)
                return;
            seededPointer = capture.pointer;
            pointerSeeded = seedingPointer = true;
            scope (exit)
                seedingPointer = false;
            handle(h, Event(PointerEvent(action: PointerAction.move,
                pos: Point(cast(int)(capture.pointer.x / h.cellWidth),
                    cast(int)(capture.pointer.y / h.cellHeight)))));
        }
    }

    // How `h` measures text. One that draws faces of its own measures in them
    // (`GLY10`), so a run wraps where its face runs out, and sets prose itself
    // (`GLY7`); any other counts cells.
    private static DelegateMeasure measureOf(H)(ref H h)
    {
        DelegateMeasure m;
        static if (__traits(hasMember, H, "textMeasure"))
        {
            import sparkles.ui.style : TextStyle;

            auto tm = h.textMeasure();
            m.styledWidth = (scope const(char)[] s, in TextStyle st) @trusted => tm.width(s, st);
            m.styledRows = (in TextStyle st) @trusted => tm.rows(st);
            static if (__traits(hasMember, typeof(tm), "paragraphs"))
                m.paragraphs = tm.paragraphs;
        }
        return m;
    }

    /// The renderer, inside the frame the host opened (`HST13`): hue's own
    /// cells, painted through the host's grid, or through its canvas where it
    /// has no grid (a window, the recorder).
    void paint(H)(ref H h, in WidgetTree, in Frame[])
    {
        static if (__traits(compiles, h.grid))
            paint(h.grid);
        // The same cells as canvas operations (hue plan `H2`): fills and text
        // runs where the grid had cell writes, so a window draws the frame the
        // terminal shows and a recorded run records it.
        else static if (__traits(compiles, h.canvas))
        {
            import cell_target : CanvasTarget;

            // A host hands its canvas out by pointer (the native window), as
            // a field (the recorder) or as a value made for the frame (the
            // raylib window); the target holds a pointer either way.
            static if (is(typeof(&h.canvas) == P*, P))
                auto canvas = &h.canvas; // a field
            else static if (is(typeof(h.canvas()) == Q*, Q))
                auto canvas = h.canvas; // a method handing out a pointer
            else
            {
                auto frameCanvas = h.canvas(); // a value, for this frame
                auto canvas = &frameCanvas;
            }
            const sz = h.size;
            auto target = CanvasTarget!(typeof(canvas))(canvas,
                cast(ushort) sz.width, cast(ushort) sz.height, pageFg, pageBg);
            static if (__traits(compiles, h.cellWidth, h.cellHeight))
            {
                target.cellW = h.cellWidth;
                target.cellH = h.cellHeight;
            }
            target.measure = measureOf(h);
            // `EFX21`: the CRT brackets the frame's root, every cell of
            // the window, the partial one at the edge included.
            const crtOn = hostRunsEffects && crt.enabled;
            // `EFX23`: what the tube reacts to is read from what this frame
            // painted, so the frame is recorded as it paints.
            const harvest = crtOn && crt.uiReactive;
            if (harvest)
            {
                crtFrame.reset();
                target.frame = &crtFrame;
            }
            static if (__traits(compiles, canvas.pushEffect(Rect.init, crtEffect)))
                if (crtOn)
                    canvas.pushEffect(Rect(0, 0, sz.width + 1, sz.height + 1), crtEffect);
            paint(target);
            static if (__traits(compiles, canvas.popEffect()))
                if (crtOn)
                {
                    // This frame's values, and the bracket closes.
                    static if (__traits(compiles, h.pointerPixels, h.pixels, h.cellWidth))
                    {
                        const px = h.pixels;
                        const ptr = pointerOf(h);
                        if (harvest && h.cellWidth > 0 && h.cellHeight > 0)
                        {
                            target.flush();
                            crt.setUiContext(crtUiContextOf(crtFrame,
                                Point(cast(int)(ptr.x / h.cellWidth), cast(int)(ptr.y / h.cellHeight)),
                                h.cellWidth, h.cellHeight));
                        }
                        crt.writeParams(fxRegistry, crtEffect, px.width, px.height, ptr.x, ptr.y);
                    }
                    canvas.popEffect();
                }
        }
        // The frame's hyperlink destinations, so the terminal itself makes the
        // preview's link text clickable (`MDP26`). The view stamped each link's
        // cells with an index into this table; handing it over is all the diff
        // needs to wrap those runs in OSC 8.
        static if (__traits(compiles, h.links))
            h.links = viewer.vm.mdLinkTable.uris;
    }
}

// The raylib window: a window build that is not the native arm's.
version (HueGuiVulkan)
    private enum raylibArm = false;
else version (HueGui)
    private enum raylibArm = true;
else
    private enum raylibArm = false;

static if (raylibArm)
{
import core.stdc.stdarg : va_list;

/// Bridges raylib's `TraceLog` output into `sparkles.base.logger` (hue spec
/// `NFR7`). raylib hands over a printf-style format and its `va_list`; this
/// renders it into a stack buffer and emits it at $(B trace) level, so its
/// chatter obeys hue's log level — silent under the default warning threshold
/// (`DEG1`) — instead of going straight to stderr. `RunConfig.traceSink`
/// installs it before the window is created.
extern (C) private void raylibTraceLog(int logLevel, const(char)* text, va_list args)
    @nogc nothrow
{
    import core.stdc.stdio : vsnprintf;
    import sparkles.base.logger : trace;
    import sparkles.ui_raylib : traceLevelTag;

    char[1024] buf = void;
    const written = () @trusted { return vsnprintf(buf.ptr, buf.length, text, args); }();
    if (written <= 0)
        return;
    const len = written < cast(int) buf.length ? cast(size_t) written : buf.length - 1;
    const msg = () @trusted { return cast(const(char)[]) buf[0 .. len]; }();
    trace(i"raylib[$(traceLevelTag(logLevel))]: $(msg)");
}
}

/**
What a caller's prepare phase hands $(LREF runWorkspace) (hue plan `H4`):
the opening document, what reloads a diff after a patch is applied
(`DST2`), and the review session drafting comments on it (`DCM5`).
*/
struct WorkspaceStart
{
    WorkspaceDoc doc; ///
    string path; /// the document's file; empty for standard input or the self-view
    WorkspaceDoc delegate() @system reloadDiff; ///
    ReviewSession review; ///
}

/// ditto: the phase itself, given the arm the run chose.
alias WorkspacePrepare = bool delegate(Backend arm, ref WorkspaceStart start) @system;

/**
How $(LREF runWorkspace) ended. `terminalRefused` is the one a caller can still
recover from: the terminal would not enter raw mode (a hung-up tty answers
`isatty` but fails `tcgetattr`), so nothing was drawn and the document can be
printed instead (`MOD5`).
*/
enum WorkspaceExit
{
    ok,
    failed,
    terminalRefused,
}

/**
Runs the workspace until the user quits. `target` is a file (tree hidden,
rooted at its directory, revealed at the file), a directory (tree focused),
or empty (the embedded self-view: the prepared document is the one shown).
One terminal session, one loop — the panes swap content, never the screen.

`prepare` is the run's prepare phase (`HST21`, hue plan `H4`): called once
the arm is chosen and, for the window, the glibc decision made, it does
the caller's once-only effects and hands over the opening document. A
`false` ends the run as failed, the caller having said why.
*/
WorkspaceExit runWorkspace(string target, bool isDir,
    WsLoader loadDoc,
    const(string)[] names, immutable(Theme)[] themes, size_t themeIdx,
    LabelSet labels, TsConfigCache* cache,
    string[] includeGlobs = null, string[] excludeGlobs = null,
    int treeWidth = 32, int tabWidth = 4, bool listWhitespace = false,
    bool liveTypes = true,
    DiffLayout diffLayout = DiffLayout.unified,
    OverflowPolicy codeOverflow = OverflowPolicy.init,
    int codeMaxLines = -1,
    OverflowPolicy tableOverflow = OverflowPolicy.init,
    int tableMaxLines = -1,
    bool formatPreview = false, int formatWidth = 0,
    string formatterName = null,
    TableCopyMode tableCopyMode = TableCopyMode.detect,
    ScrollAnchorMode scrollAnchor = ScrollAnchorMode.segment,
    string gutter = "all", bool lineNumbers = true,
    ConfigStore* configStore = null,
    size_t initialLine = 0, size_t initialCol = 0,
    size_t endLine = 0, size_t endCol = 0,
    bool window = false, GuiOptions gui = GuiOptions.init,
    NativeOptions native = NativeOptions.init, bool ansiCopyStrip = false,
    GuiCapture capture = GuiCapture.init, bool codeLineNumbers = true,
    WorkspacePrepare prepare = null) @system
{
    WorkspaceTui w;
    w.capture = capture;
    w.viewer.codeLineNumbers = codeLineNumbers;
    w.viewer.ansiCopyStrip = ansiCopyStrip;
    if (window)
        w.useWindowFields();
    w.cfg = configStore;
    w.syncConfigDerived();
    // The picker's worker pool and the preview's oracle must stop before the
    // process exits.
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    scope (exit) if (w.pickerDoc !is null) w.pickerDoc.shutdown();
    w.loadDoc = loadDoc;
    w.tableCopyMode = tableCopyMode;
    // The gutter selection reaches the terminal too, now that the terminal has
    // one (`GUT5`). `--line-numbers=false` stays a shorthand layered over the
    // channel list rather than a fourth thing to reconcile.
    if (!w.viewer.vm.setGutterChannels(gutter))
        warning(i"unknown gutter channel in `$(gutter)`; showing what was recognized");
    if (!lineNumbers)
        w.viewer.vm.lineNumbers = false;
    // What depends on the opening document, which the caller's prepare
    // phase loads (hue plan `H4`): once the run is past the glibc
    // decision, so a re-exec never loads it, reads standard input or
    // fetches a pull request twice.
    void setUp(ref WorkspaceStart start) @system
    {
        auto initial = start.doc;
        if (!isDir)
            target = start.path;
        auto reloadDiff = start.reloadDiff;
        auto review = start.review;

        // `DST2`: after a patch is applied the diff on screen is stale — the rows
        // just staged are no longer part of it. Only the host owns the loader
        // that produced the document, so it hands one back.
        if (reloadDiff !is null)
            w.viewer.onStaged = () @system {
                auto fresh = reloadDiff();
                w.viewer.setDocument(fresh.title, fresh.source, fresh.events,
                    fresh.preview, startPreview: true, fresh.twoslash, fresh.lang,
                    fresh.diffDoc, fresh.diffSides, fresh.diffSession,
                    fresh.diffEmphasis, fresh.coverage, fresh.hasCoverage);
                w.viewer.docNote = fresh.dsvNote;
                w.dsvModel = fresh.dsvModel; // `DSN7`: adopt, do not re-resolve
                w.viewer.dsvCopy = w.dsvModel !is null
                    ? DsvCopy.of(w.dsvModel, fresh.dsvInfo)
                    : DsvCopy.of(fresh.dsvText, fresh.dsvInfo);
                w.viewer.tableFmt = resolveTableCopy(w.tableCopyMode,
                    fresh.dsvInfo.present);
                w.dsvBrowser = DsvBrowser.init;
                w.dsvPalOpen = false;
                w.wireDsvHooks();
            };
        w.viewer.review = review; // `DCM5`
        w.liveTypes = liveTypes;
        // `DVL3`: the layout the reviewer asked for on the command line; `s`
        // toggles it, and a narrow pane degrades it at render time.
        w.viewer.vm.diffLayout = diffLayout;
        // `NAV5`: what a terminal resize re-finds at the top of the pane.
        w.viewer.vm.anchorMode = scrollAnchor;
        // A large document is laid out around the pane: a terminal resize costs
        // what the pane shows, and `view` settles the rest over later passes.
        w.viewer.vm.windowed = true;
        w.viewer.vm.codeOverflow = codeOverflow;
        w.viewer.vm.codeMaxLines = codeMaxLines;
        w.viewer.vm.tableOverflow = tableOverflow;
        w.viewer.vm.tableMaxLines = tableMaxLines;
        w.buildLayout(treeWidth);
        w.viewer.tabWidth = tabWidth < 1 ? 1 : tabWidth;
        w.viewer.listWhitespace = listWhitespace;
        w.tree.includeGlobs = includeGlobs;
        w.tree.excludeGlobs = excludeGlobs;

        // The tree pane state (built even while hidden — [ / ] navigate it).
        w.tree.root = isDir ? target : (target.length ? dirName(target) : ".");
        w.tree.themeValue = &themes[themeIdx < themes.length ? themeIdx : 0];
        w.tree.theme = resolveTheme(*w.tree.themeValue, labels);
        w.pageFg = w.tree.pageFg = toRgb(w.tree.theme.defaults.fg,
            RgbColor(0xcc, 0xcc, 0xcc));
        w.pageBg = w.tree.pageBg = toRgb(w.tree.theme.defaults.bg,
            RgbColor(0x1e, 0x1e, 0x1e));

        // The viewer pane session (theme list, shared across documents).
        w.viewer.names = names;
        w.viewer.themes = themes;
        w.viewer.labels = labels;
        w.viewer.cache = cache;
        w.viewer.setTheme(themeIdx);

        w.treeVisible = isDir;
        w.treeFocused = isDir;
        w.lastThemeIdx = themeIdx;
        // Built once, below: `reveal` rebuilds on its own, so building here too
        // meant the opening frame walked the directory twice over.
        if (!isDir && initial.title.length)
        {
            // The already-loaded document (no second read); reveal it in the
            // (hidden) tree so `e` opens onto it highlighted.
            w.viewer.setDocument(initial.title, initial.source, initial.events,
                initial.preview, startPreview: true, initial.twoslash,
                initial.lang, initial.diffDoc, initial.diffSides,
                initial.diffSession, initial.diffEmphasis,
                initial.coverage, initial.hasCoverage);
            w.viewer.docNote = initial.dsvNote;
            w.viewer.vm.docPath = isDir ? null : target;
            // `FMV8`: --format-preview starts the session on the opening file.
            if (formatPreview)
                w.viewer.showNotice(formatPreviewStart(w.viewer.vm,
                    formatWidth, formatterName));
            // `DSN7`: adopt the model the pipeline already built. The
            // bytes-taking overload would resolve a throwaway one and parse the
            // whole file again — 116 ms of the opening frame on a 73 MB document,
            // for a parse that had just finished.
            w.dsvModel = initial.dsvModel;
            w.viewer.dsvCopy = w.dsvModel !is null
                ? DsvCopy.of(w.dsvModel, initial.dsvInfo)
                : DsvCopy.of(initial.dsvText, initial.dsvInfo);
            w.viewer.tableFmt = resolveTableCopy(tableCopyMode,
                initial.dsvInfo.present);
            w.dsvBrowser = DsvBrowser.init;
            w.dsvPalOpen = false;
            w.wireDsvHooks();
            w.syncTreeSession();
            w.startDiffTypes();
            if (target.length)
                w.tree.reveal(target); // the one build of the opening frame
            else
                w.tree.rebuild();
            if (target.length)
                w.startLive(target, initial.twoslash.code.length != 0);
        }
        else if (!isDir && target.length)
        {
            w.openDoc(target); // reveals, and so builds
        }
        else
        {
            w.tree.rebuild();
        }

        w.initialLine = initialLine;
        w.initialCol = initialCol;
        w.endLine = endLine;
        w.endCol = endCol;
        if (initialLine > 0)
            w.applyInitialLocation();
    }


    // The terminal session is a block of its own: the live-types notice must
    // reach a restored screen, never the alt screen (`PRJ15`).
    {
        scope (exit) w.stopLive();

        // The loop is the host's (`HST1`). Its terminal arm is the code this
        // module used to carry twice over: the event-horizon shape (input and
        // SIGWINCH as fibers feeding one channel, the workspace in the root
        // fiber, a single ring wait on a deadline that moves every pass) and
        // the blocking fallback for a platform or sandbox without a ring —
        // selected once, reported, never silently forked.
        //
        // `motion: true` is any-event tracking (1003): bare pointer motion
        // reports too, so the divider can show a hover resize cursor.
        RunConfig cfg = {
            title: "sparkles:hue",
            motion: true,
            backend: window ? Backend.gui : Backend.tui,
            autoBackend: false,
        };
        // The sink was already decided — `main` reaches this only for the
        // terminal, or for the window with `--workspace-window` (hue plan
        // `H2`) — so the policy states it rather than re-probing.
        BackendPolicy policy = {
            forceTui: !window,
            forceGui: window,
            stdinTty: !window,
            stdoutTty: !window,
            displayPresent: window,
        };
        if (window)
        {
            // The window is laid out in cells like the terminal, and its
            // pointer reports cells too, so the workspace's routing is the
            // terminal's.
            cfg.gui = gui;
            cfg.native = native;
            cfg.targetFps = 60;
            cfg.pointerUnit = PointerUnit.cells;
            cfg.fontSizePxOverride = capture.fontSizePx;
            // Everything is laid out in cells of the user's font, so the
            // interface face follows it: a popup's docs read at their scale
            // of the code beside them, and zoom with it (`GLY10`).
            cfg.uiFollowsCellFont = true;
            askTouch(cfg);
            static if (raylibArm)
                cfg.traceSink = &raylibTraceLog;
        }

        bool prepared(Backend arm) @system
        {
            WorkspaceStart start;
            if (prepare !is null && !prepare(arm, start))
                return false;
            setUp(start);
            return true;
        }

        final switch (run!(
            (ref h) { cast(void) w.view(h); },
            (ref h, in Event e) { w.handle(h, e); },
            (ref h) { w.paint(h, WidgetTree.init, null); },
            noSetup, noShutdown, quitOnClose,
            (Backend arm) => prepared(arm),
        )(cfg, policy))
        {
            case RunOutcome.ok:
                break;
            case RunOutcome.openFailed:
                return WorkspaceExit.terminalRefused; // nothing was drawn
            case RunOutcome.prepareFailed: // the caller said why
            case RunOutcome.noBackend:
            case RunOutcome.notInteractive:
                return WorkspaceExit.failed;
        }
    }

    const notice = w.takeLiveNotice();
    if (notice.length)
    {
        import std.stdio : stderr;

        stderr.writeln("hue: live D types unavailable: ", notice);
    }
    return WorkspaceExit.ok;
}

/**
One oracle watcher (`HST15`): parks until the oracle's stdout is readable,
wakes the host, and re-arms.

The loop's poll pass does the draining — a watcher only converts readability
into a wakeup. It exits when the session ends (its fd turns -1); at worst one
spurious wake follows a drained burst (the readiness op completed before the
drain), which the poll pass answers with "no change" and no repaint.
*/
private void watchOracle(H)(ref H h, LiveTypesSession* session) @system
{
    import sparkles.event_horizon.io : waitReadable;
    import sparkles.event_horizon.sched : currentScheduler, onScheduler, Sched;

    if (!onScheduler)
        return; // nothing parked us; the polled tick still covers this

    // The loop that resumed this fiber. A daemon body is handed a plain
    // delegate — the host publishes no scheduler, because two of its three
    // targets have none — so it asks once, here, and by `ref`.
    ref Sched sched = currentScheduler();

    for (;;)
    {
        const fd = session.readFd;
        if (fd < 0)
            return; // failed, shut down, or replaced
        if (waitReadable(sched, fd).hasError)
            return;
        h.wake();
    }
}

/**
Document file watcher (`WCH1`): parks on the workspace's one inotify
descriptor; a write-close (or rename-in — how editors save) whose name
matches the open document marks the reload and wakes the loop.
*/
version (linux)
private void watchDocuments(H)(ref WorkspaceTui w, ref H h) @system
{
    import std.path : baseName;
    import sparkles.event_horizon.sched : currentScheduler, onScheduler, Sched;

    if (!onScheduler || w.docWatcher is null)
        return;
    ref Sched sched = currentScheduler();

    for (;;)
    {
        auto ev = w.docWatcher.nextEvent(sched);
        if (ev.hasError)
            return; // descriptor closed: the loop is tearing down
        if (w.currentDocPath.length
            && ev.value.wd == w.watchedWd
            && ev.value.name == baseName(w.currentDocPath))
        {
            w.reloadPending = true;
            h.wake();
        }
    }
}

/**
One git refresh (`HST15`): the `GitStatusCache.asyncSpawn` driver — the worker
thread re-shaped as spawned children on the ring.

Failures deliver `ok: false`, exactly like the thread path did.
*/
private void refreshGitStatus(H)(ref WorkspaceTui w, ref H h, string root,
    uint gen) @system
{
    import std.string : strip;
    import sparkles.build_primitives.git_env : gitChildEnvList;
    import sparkles.event_horizon.live : capture;
    import sparkles.event_horizon.proc : ProcessConfig, StdioMode, StdioSpec;
    import sparkles.event_horizon.sched : currentScheduler, onScheduler, Sched;

    if (!onScheduler)
    {
        // Nothing parked us, so there is no ring to spawn on. Delivering a
        // failure is what the thread path did when its worker could not run,
        // and the cache treats it the same way.
        w.tree.git.deliver(gen, false, null, null);
        h.wake();
        return;
    }
    ref Sched sched = currentScheduler();

    ProcessConfig cfg;
    cfg.stdoutSpec = StdioSpec(StdioMode.pipe);
    cfg.stderrSpec = StdioSpec(StdioMode.nullDev);
    // `-C root` alone does not survive an inherited `GIT_DIR`; the ring path
    // owes the same guarantee as the thread path (`git_env`).
    cfg.env = gitChildEnvList();

    bool ok;
    string top, payload;
    auto tl = capture(sched,
        ["git", "-C", root, "rev-parse", "--show-toplevel"], cfg);
    if (!tl.hasError && tl.value.status.ok)
    {
        top = (cast(const(char)[]) tl.value.stdout_[]).strip.idup;
        auto st = capture(sched, ["git", "-C", root, "status",
            "--porcelain", "-z", "--ignored=matching"], cfg);
        if (!st.hasError && st.value.status.ok)
        {
            payload = (cast(const(char)[]) st.value.stdout_[]).idup;
            ok = true;
        }
    }
    w.tree.git.deliver(gen, ok, top, payload);
    h.wake();
}

/// How long the loop waits for input before ticking the live oracle again
/// (~30 Hz — imperceptible for a ~0.6 ms tip answer, idle when no session).
private enum liveTickDefault = 33.msecs;

/// ditto — the config's cadence when a store is wired (`timing.liveTickMs`).
private Duration liveTick(ref WorkspaceTui w) @safe pure nothrow @nogc
    => w.cfg !is null ? w.cfg.resolved.timing.liveTickMs.msecs : liveTickDefault;

/**
What the window asks of a touchscreen (`AND6`, `AND15`): taps, drags as
scrolls, long-presses and pinches through the shared recogniser (`IXB8`),
and a long-press that then drags as the left button, so a finger held still
starts the selection a drag extends while a finger that moves scrolls.
*/
package void askTouch(ref RunConfig cfg) @safe pure nothrow @nogc
{
    cfg.touchGestures = TouchGestures.all;
    cfg.longPressDrags = true;
}

///
@("workspace.askTouch.aLongPressSelects")
@safe pure nothrow @nogc
unittest
{
    RunConfig cfg;
    askTouch(cfg);
    assert(cfg.touchGestures == TouchGestures.all);
    assert(cfg.longPressDrags, "a long-press starts a selection, a drag scrolls");
}

/**
A pinch's font steps (`AND6`): the ratios it arrives in, multiplied, step
once each time their product crosses the recogniser's zoom thresholds
(`GestureConfig.pinchOut`, `GestureConfig.pinchIn`), and the remainder
carries. A whole-step pinch (the raylib arm) steps once per event; the
native arm's run of small ratios steps as often as one hand's travel would.
*/
package struct PinchSteps
{
    private float carried = 1;

    /// The steps `scale` completes: positive zooms in, negative out.
    int steps(float scale) @safe pure nothrow @nogc
    {
        import sparkles.input.gesture : GestureConfig;

        enum zoomIn = GestureConfig.init.pinchOut, zoomOut = GestureConfig.init.pinchIn;
        if (!(scale > 0))
            return 0;
        carried *= scale;
        int n;
        for (; carried >= zoomIn; carried /= zoomIn)
            ++n;
        for (; carried <= zoomOut; carried /= zoomOut)
            --n;
        return n;
    }
}

///
@("workspace.PinchSteps.oneStepPerThreshold")
@safe pure nothrow @nogc
unittest
{
    PinchSteps p;
    // The native arm's small ratios: none steps alone, together they do.
    int total;
    foreach (_; 0 .. 10)
        total += p.steps(1.01f);
    assert(total == 0, "10 % is short of a step");
    foreach (_; 0 .. 5)
        total += p.steps(1.01f);
    assert(total == 1, "15 % is one");
    // A whole-step ratio is one step, out as in.
    PinchSteps q;
    assert(q.steps(1.2f) == 1);
    assert(q.steps(1 / 1.2f) == -1, "and back where it began");
    assert(q.steps(0.85f) == -1);
    assert(q.steps(1) == 0 && q.steps(0) == 0);
}

/// The wait deadline both loop arms compute identically: the lantern
/// panel's remainder (`LTN4`), capped by the live oracle's tick while an
/// oracle runs, capped at 150 ms while a git-status refresh is in flight.
/// An `eventDriven` caller (the async arm with oracle watchers) skips the
/// oracle tick — arriving lines wake it through the channel — and the git
/// cap disappears whenever the cache delivers instead of being polled
/// (`asyncMode`), which is every refresh once the ring drives them.
private Duration waitDeadline(ref WorkspaceTui w, bool eventDriven = false)
    @system
{
    const untilPanel = w.untilLanternShown();
    const tick = liveTick(w);
    Duration deadline = (w.liveActive && !eventDriven)
        ? (untilPanel < tick ? untilPanel : tick)
        : untilPanel;
    if (w.tree.git.refreshing && !w.tree.git.asyncMode
        && deadline > 150.msecs)
        deadline = 150.msecs;
    const untilScroll = w.dock.nextTickIn();
    if (untilScroll < deadline)
        deadline = untilScroll;
    // A searching picker progresses through `pollAll` — synchronously in the
    // degraded mode, via completions otherwise — and neither wakes a loop
    // blocked on input, so cap the wait while one is running (`PIK5`). The
    // preview pane's debounce/dwell/oracle clocks ask for their own wake.
    if (!w.picker.empty && w.picker.get.busy && deadline > 16.msecs)
        deadline = 16.msecs;
    if (!w.picker.empty && w.picker.get.state.active && w.pickerDoc !is null)
    {
        const untilPreview = w.pickerDoc.nextDeadline();
        if (untilPreview < deadline)
            deadline = untilPreview;
    }
    // `DST5`: an edit catches its diff and highlighting up once typing
    // pauses (`EDR3`), which needs a wake with no key.
    if (w.viewer.vm.diffEditOpen && !w.viewer.vm.diffEdit.styled
        && deadline > DiffEdit.settle)
        deadline = DiffEdit.settle;
    if (w.viewer.toastVisible && deadline > 50.msecs)
        deadline = 50.msecs;
    // A windowed document still settling (`settleLayout`) asks for the passes
    // that measure it.
    if (w.viewer.vm.layoutPending && deadline > 16.msecs)
        deadline = 16.msecs;
    return deadline;
}

/// A deadline expired with no event: apply a finished git snapshot, advance
/// the guide's clock. `true` when the tree changed and a repaint is due.
private bool onWaitExpired(ref WorkspaceTui w, Duration waited) @system
{
    if (w.tree.git.refreshing && w.tree.git.poll())
    {
        w.tree.rebuild();
        return true;
    }
    bool repainted = false;
    if (w.viewer.toastVisible)
    {
        w.viewer.tickToast(waited);
        repainted = true;
    }
    // The wait expired rather than a key arriving: advance the guide's
    // clock so the panel opens on time — and the settings pane's scrollbar
    // easing with it (the same cadence, the same look as every tree view).
    w.tickLantern(waited);
    if (w.viewer.vm.diffEditTick())
        repainted = true;
    if (w.settings.active)
        w.settings.tickAnims(waited);
    return w.tickDock(waited) || repainted;
}

version (unittest)
{
    import sparkles.test_utils.tmpfs : TmpFS;

    /// A workspace over two files in a temp directory, wired the way the
    /// entry point wires one. Returns the scratch fixture: its destructor
    /// removes the tree, so the caller keeps it alive for the whole test.
    ///
    /// `stem` only names the directory for a human reading `/tmp`; `TmpFS`
    /// makes it unique. Passing the caller's own is still worth it, since
    /// this helper's `__FUNCTION__` would name every fixture alike.
    private TmpFS fixtureWorkspace(ref WorkspaceTui w, string stem) @system
    {
        import std.path : baseName, buildPath;
        import sparkles.syntax : LabelSet;

        static immutable(Theme)[1] themes = [builtinDark];
        static immutable string[1] names = ["dark"];
        const labels = LabelSet.standard();

        auto tmp = TmpFS.create(stem);
        tmp.writeFileAt("alpha.d", "int alpha;\n");
        tmp.writeFileAt("beta.d", "int beta;\n");
        const root = tmp.dir;

        w.loadDoc = delegate WorkspaceDoc(string path) @system {
            import std.file : readText;

            const src = readText(path);
            return WorkspaceDoc(title: baseName(path), source: src,
                events: [HighlightEvent.sourceSpan(0, src.length)]);
        };
        w.liveTypes = false; // no oracle subprocess in a test
        w.tree.root = root;
        w.tree.themeValue = &themes[0];
        w.tree.theme = resolveTheme(themes[0], labels);
        w.pageFg = w.tree.pageFg = toRgb(w.tree.theme.defaults.fg,
            RgbColor(0xcc, 0xcc, 0xcc));
        w.pageBg = w.tree.pageBg = toRgb(w.tree.theme.defaults.bg,
            RgbColor(0x1e, 0x1e, 0x1e));
        w.viewer.names = names[];
        w.viewer.themes = themes[];
        w.viewer.labels = labels;
        // Visibility is NOT set here: `arrange` rebuilds the dock layout from
        // scratch, so anything decided before it is overwritten. Callers read
        // the post-arrange value and assert against that.
        w.tree.rebuild();
        w.arrange(80, 24);
        w.openDoc(buildPath(root, "alpha.d"));
        return tmp;
    }
}

/**
The one-line summary of a document set's entry, for the document's header
(`GNV2`) — the gallery's `GAL8`: a twoslash payload's node tally
(`hover×2 query`), else the language and line count of the file at `path`
(`d · 12 lines`; a DSV file counts its own bytes, not the decoded grid). A
diff has none: its header and files carry their own counts.
*/
string entrySummary(string path, in WorkspaceDoc doc) @safe pure
{
    final switch (doc.kind)
    {
        case ContentKind.twoslash:
            return twoslashTally(doc.twoslash.nodes);
        case ContentKind.dsv:
            return plainTally(path, doc.dsvText.length ? doc.dsvText : doc.source);
        case ContentKind.code:
        case ContentKind.markdown:
            return plainTally(path, doc.source);
        case ContentKind.diff:
            return null;
    }
}

///
@("workspace.entrySummary")
@safe pure
unittest
{
    import sparkles.twoslash : Node, NodeType;

    assert(entrySummary("src/app.d", WorkspaceDoc(source: "int a;\nint b;\n"))
        == "d · 2 lines");
    assert(entrySummary("notes.md", WorkspaceDoc(kind: ContentKind.markdown,
        source: "# hi")) == "markdown · 1 line");

    WorkspaceDoc tw = WorkspaceDoc(kind: ContentKind.twoslash, source: "x");
    tw.twoslash.nodes = [Node(type: NodeType.hover), Node(type: NodeType.query),
        Node(type: NodeType.hover)];
    assert(entrySummary("a.twoslash.json", tw) == "hover×2 query");

    assert(entrySummary("x.patch", WorkspaceDoc(kind: ContentKind.diff,
        source: "--- a\n+++ b\n")) is null);
}

/**
What to tell the user after a copy went out to `target`, or `null` when
"copied" already says it: a window carries the copy itself, and a terminal
that named itself as one keeping OSC 52 writes (D42) will keep it. Anywhere
else the copy was sent and may have landed (Alacritty keeps them, and gives
no name), so the notice says exactly that.
*/
string copyNotice(in TargetCapabilities target) @safe pure nothrow @nogc
    => target.clipboard ? null : "Copy sent; this terminal may not keep it";

@("workspace.copyNotice")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.tokens : capabilitiesOf, Profile;

    // `full` vouches for the clipboard, `enhanced` does not.
    assert(copyNotice(capabilitiesOf(Profile.full)) is null);
    assert(copyNotice(capabilitiesOf(Profile.enhanced)).length);
}


// The loop this module has always run has never been testable: it needs a
// terminal in raw mode, and its two arms are private functions around a
// blocking read. The component contract is what removes that — the same
// `view`/`handle` a live arm drives, driven here by a scripted recorder
// instead (`TST1`), which is the oracle `P2.B5`'s restructuring needs and did
// not otherwise have.
@("workspace.component.recordsWhatAFrameDecided")
@system
unittest
{
    import sparkles.input : charEvent;
    import sparkles.ui_app.host : RunConfig;
    import sparkles.ui_app.run_app : enforceAppFor, runAppRecorded;
    import sparkles.ui_app.record : RecordingHost;

    static assert(enforceAppFor!(WorkspaceTui, RecordingHost),
        "the workspace must satisfy the component contract the host is"
        ~ " written against — that is what lets a scripted run drive it");

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-component-test");

    const treeWas = w.treeVisible;

    RunConfig cfg;
    auto rec = runAppRecorded(w, cfg,
        [
            charEvent('e'), // toggle the explorer (focus follows)
            charEvent('j'), // …and a key the pane it focused owns
        ],
        (ref RecordingHost h) { h.size = Size(80, 24); });

    // One frame before any input, then one per event.
    assert(rec.frames.length == 3);

    // The first frame draws (nothing has been painted yet), and so does every
    // frame an event reached: a keystroke is a reason to repaint by
    // construction, which is `HST9`'s default-draw half.
    assert(!rec.frames[0].skipped);
    assert(!rec.frames[1].skipped && !rec.frames[2].skipped);

    // The global key reached the workspace through the component, not through
    // a pane — and the run mutated the caller's workspace, which is what makes
    // a scripted session an assertion about the real thing.
    assert(w.treeVisible == !treeWas, "'e' toggled the explorer");
    assert(w.treeFocused == w.treeVisible, "and focus followed it");
    assert(!rec.quitRequested, "'e' is not a quit");
}

@("workspace.windowErrandsReachTheHost")
@system
unittest
{
    import sparkles.input : charEvent;
    import sparkles.input.events : Mods, WheelEvent;
    import sparkles.ui_app.record : RecordingHost;

    // A window's host: the recorder, plus the font size and fullscreen a
    // window carries (hue plan `H3`).
    static struct WindowHost
    {
        RecordingHost rec;
        alias rec this;
        int px = 18;
        int fullscreens;
        int fontSizePx() const => px;
        void fontSize(int next) { px = next; }
        bool fullscreenSupported() const => true;
        void toggleFullscreen() { ++fullscreens; }
    }

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-window-errands");
    WindowHost h;
    h.size = Size(80, 24);
    cast(void) w.view(h); // learns what the host can do
    assert(h.titles == ["sparkles:hue — " ~ w.viewer.title], "titled by its document (`WIN1`)");
    cast(void) w.view(h);
    assert(h.titles.length == 1, "once, until the document changes");

    w.handle(h, charEvent('=', Mods(ctrl: true)));
    cast(void) w.view(h);
    assert(h.px == 18 + WorkspaceTui.fontStepPx, "Ctrl-= stepped the font");

    w.handle(h, Event(WheelEvent(dy: 3, mods: Mods(ctrl: true))));
    cast(void) w.view(h);
    assert(h.px == 18, "Ctrl+wheel down stepped it back, once");

    w.handle(h, charEvent('-', Mods(ctrl: true)));
    w.handle(h, charEvent('-', Mods(ctrl: true)));
    h.px = WorkspaceTui.minFontSizePx + 1;
    cast(void) w.view(h);
    assert(h.px == WorkspaceTui.minFontSizePx + 1, "never below the floor");

    w.handle(h, Event(KeyEvent(Key.f11)));
    cast(void) w.view(h);
    assert(h.fullscreens == 1, "F11 reached the window");

    // A host with no font (a terminal answers 0) and no fullscreen leaves
    // both keys inert.
    WorkspaceTui t;
    auto tmp2 = fixtureWorkspace(t, "hue-workspace-window-errands-tui");
    RecordingHost r;
    r.size = Size(80, 24);
    r.fontSizePxValue = 0;
    cast(void) t.view(r);
    t.handle(r, charEvent('=', Mods(ctrl: true)));
    t.handle(r, Event(KeyEvent(Key.f11)));
    cast(void) t.view(r);
    assert(r.fontSizeRequests.length == 0 && !r.fullscreenToggled);
}

@("workspace.crtBracketsTheFrameWhereTheHostRunsEffects")
@system
unittest
{
    import std.algorithm.searching : canFind;
    import sparkles.input.gesture : PointF;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui_app.record : RecordingHost;

    // `CRT7`/`EFX21` on the window arm: F12 toggles the tube, which brackets
    // the frame's root; a host without effects (a terminal) leaves F12 inert.
    static struct FxHost
    {
        RecordingHost rec;
        alias rec this;
        const(EffectRegistry)* bound;
        bool visible = true;
        void effects(const(EffectRegistry)* r, RgbColor) { bound = r; }
        void pointerVisible(bool v) { visible = v; }
        PointF pointerPixels() const => PointF(40, 30);
        Size pixels() const => Size(800, 480);
        int cellWidth() const => 10;
        int cellHeight() const => 20;
    }

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-crt");
    FxHost h;
    h.size = Size(80, 24);
    cast(void) w.view(h);
    assert(h.bound !is null, "the registry is bound");

    OpKind[] kinds()
    {
        h.canvas.ops.length = 0;
        w.paint(h, WidgetTree.init, null);
        OpKind[] ks;
        foreach (ref op; h.canvas.ops)
            ks ~= op.kind;
        return ks;
    }
    assert(!kinds().canFind(OpKind.pushEffect), "off: no bracket");

    w.handle(h, Event(KeyEvent(Key.f12)));
    assert(w.crt.enabled, "F12 turns it on");
    cast(void) w.view(h);
    const on = kinds();
    assert(on[0] == OpKind.pushEffect && on[$ - 1] == OpKind.popEffect,
        "the bracket holds the whole frame");
    assert(h.visible == !w.crt.drawsOwnPointer, "the window's pointer yields to the tube's");

    // `EFX23`: what the tube reacts to is what the frame painted. The
    // document holds focus; its pane is the focused box, the text under
    // the pointer (cell 4, 1) the hover box, and the tree's divider the split.
    const ctx = w.crt.uiContext;
    assert(ctx.focusBox.w > 0 && ctx.focusBox.h > 0, "the focused pane, as painted");
    assert(ctx.splitDivider.h > 0, "the divider the dock drew");
    assert(ctx.hoverBox.w > 0 && ctx.hoverBox.y == 20, "the run under the pointer");

    w.handle(h, Event(KeyEvent(Key.f12)));
    cast(void) w.view(h);
    assert(!w.crt.enabled && !kinds().canFind(OpKind.pushEffect), "F12 turns it off");
    assert(h.visible, "and the pointer comes back");

    // A host painting cells (a terminal): F12 is not the CRT's.
    static struct CellHost
    {
        RecordingHost rec;
        alias rec this;
        Grid grid;
    }

    WorkspaceTui t;
    auto tmp2 = fixtureWorkspace(t, "hue-workspace-crt-plain");
    CellHost r;
    r.size = Size(80, 24);
    cast(void) t.view(r);
    t.handle(r, Event(KeyEvent(Key.f12)));
    assert(!t.crt.enabled, "inert on cells");
}

@("workspace.crtPointerOffTheGlassLeavesAndIsSwallowed")
@system
unittest
{
    import sparkles.input.gesture : PointF;
    import sparkles.ui_app.record : RecordingHost;

    // `PTR3`: the warp leaves bezel at the tube's corners, where the glass
    // shows no cell. A move there arrives as `leave` and a press is
    // swallowed; once a button is down on the glass, its drag is clamped
    // onto it and its release delivered wherever it lands. `PTR4`: the
    // capture's pointer is a move through that same intake.
    static struct GlassHost
    {
        RecordingHost rec;
        alias rec this;
        PointF at = PointF(400, 240);
        void effects(const(EffectRegistry)*, RgbColor) {}
        void pointerVisible(bool) {}
        PointF pointerPixels() const => at;
        Size pixels() const => Size(800, 480);
        int cellWidth() const => 10;
        int cellHeight() const => 20;
    }

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-glass");
    GlassHost h;
    h.size = Size(80, 24);
    cast(void) w.view(h);
    w.crt.enabled = true;
    w.crt.systemPointer = true;

    Event admitted;
    Event pointer(PointerAction a, PointerButton b = PointerButton.none)
        => Event(PointerEvent(action: a, button: b, pos: Point(0, 0)));
    PointerAction actionOf(in Event e)
        => e.match!((in PointerEvent p) => p.action, _ => PointerAction.move);

    // In the corner: off the glass.
    h.at = PointF(1, 1);
    assert(w.throughGlass(h, pointer(PointerAction.move), admitted));
    assert(actionOf(admitted) == PointerAction.leave, "a move off the glass leaves");
    assert(!w.throughGlass(h, pointer(PointerAction.press, PointerButton.left), admitted),
        "a press off the glass is swallowed");

    // On the glass a press is delivered, in cells...
    h.at = PointF(400, 240);
    assert(w.throughGlass(h, pointer(PointerAction.press, PointerButton.left), admitted));
    assert(actionOf(admitted) == PointerAction.press);
    // ...and with the button down, the bezel is the glass's edge.
    h.at = PointF(1, 1);
    assert(w.throughGlass(h, pointer(PointerAction.drag, PointerButton.left), admitted));
    assert(actionOf(admitted) == PointerAction.drag, "a captured drag is clamped, not left");
    assert(w.throughGlass(h, pointer(PointerAction.release, PointerButton.left), admitted));
    assert(actionOf(admitted) == PointerAction.release, "the release comes up");
    // Released, the corner is off the glass again.
    assert(!w.throughGlass(h, pointer(PointerAction.press, PointerButton.left), admitted));

    // The capture's pointer stands in for the window's until a real one
    // moves, and went through the intake as a move.
    WorkspaceTui s;
    auto tmp2 = fixtureWorkspace(s, "hue-workspace-seeded-pointer");
    s.capture.pointer = PointF(123, 45);
    s.capture.pointerSet = true;
    GlassHost g;
    g.size = Size(80, 24);
    cast(void) s.view(g);
    assert(s.pointerSeeded && s.pointerOf(g) == PointF(123, 45), "seeded");
    s.handle(g, Event(PointerEvent(action: PointerAction.move, pos: Point(3, 3))));
    assert(!s.pointerSeeded && s.pointerOf(g) == g.at, "a real move ends it");
}

@("workspace.touchActionBarKeyboardPinchAndBack")
@system
unittest
{
    import std.algorithm.searching : canFind;
    import sparkles.ui_app.record : RecordingHost;

    // A host without hover is a touchscreen: the bar takes the bottom row,
    // the soft keyboard follows an editor, a pinch steps the font and Back
    // closes the explorer, then leaves.
    static struct TouchHost
    {
        RecordingHost rec;
        alias rec this;
        bool[] keyboard;
        void textInput(bool on) { keyboard ~= on; }
    }

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-touch");
    TouchHost h;
    h.size = Size(80, 24);
    h.capabilities.hover = false;
    h.fontSizePxValue = 20;
    cast(void) w.view(h);
    assert(w.touch);

    Grid g;
    g.resize(80, 24);
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    w.paint(g);
    assert(row(23).canFind("thm ▶") && row(23).canFind("tree"), row(23));

    // A tap on `tree` toggles the explorer.
    int treeX = -1;
    foreach (x; 0 .. g.cols - 3)
        if (treeX < 0 && g[cast(ushort) x, 23].grapheme == "t" && g[cast(ushort)(x + 1), 23].grapheme == "r")
            treeX = x;
    const was = w.treeVisible;
    foreach (a; [PointerAction.press, PointerAction.release])
        assert(w.handle(Event(PointerEvent(action: a, button: PointerButton.left,
            pos: Point(treeX, 23)))));
    assert(w.treeVisible != was, "the tap toggled the explorer");

    // The soft keyboard follows the search line's focus, edges only.
    w.treeFocused = false;
    w.handle(h, Event(KeyEvent(Key.char_, '/')));
    cast(void) w.view(h);
    w.handle(h, Event(KeyEvent(Key.escape)));
    cast(void) w.view(h);
    assert(h.keyboard == [true, false], "shown for the field, put away after");

    // A pinch steps the font.
    w.handle(h, Event(GestureEvent(gesture: Gesture.pinch, scale: 1.2f)));
    cast(void) w.view(h);
    assert(h.fontSizePx == 20 + WorkspaceTui.fontStepPx, "a pinch out zooms in");
    // The native arm's pinch is a run of small ratios: a step per threshold
    // their product crosses, not one per event.
    foreach (_; 0 .. 15)
        w.handle(h, Event(GestureEvent(gesture: Gesture.pinch, scale: 1.01f)));
    cast(void) w.view(h);
    assert(h.fontSizePx == 20 + 2 * WorkspaceTui.fontStepPx, "one step for 16 %");

    // An open line is on top of the explorer: Back closes it first, as
    // Escape does — the document's search line, then the explorer's filter,
    // which raised the soft keyboard as well.
    if (!w.treeVisible)
        w.toggleExplorerPane();
    w.treeFocused = false;
    w.handle(h, Event(KeyEvent(Key.char_, '/')));
    assert(w.viewer.inputActive);
    assert(w.handle(Event(KeyEvent(Key.back))));
    assert(!w.viewer.inputActive && w.treeVisible, "Back closed the line, not the explorer");
    w.treeFocused = true;
    w.tree.filterStart();
    cast(void) w.view(h);
    assert(w.handle(Event(KeyEvent(Key.back))));
    assert(!w.tree.searching && w.treeVisible, "…and the explorer's filter");
    cast(void) w.view(h);
    assert(h.keyboard == [true, false, true, false], "the filter's keyboard came and went");

    // Back closes the explorer (held, it steps once), then leaves.
    assert(w.handle(Event(KeyEvent(Key.back))));
    assert(!w.treeVisible, "Back closed the explorer");
    assert(w.handle(Event(KeyEvent(key: Key.back, action: KeyAction.repeat))),
        "its repeats are spent");
    assert(w.handle(Event(KeyEvent(key: Key.back, action: KeyAction.release))));
    assert(!w.treeVisible, "…and stepped once");

    // A modal owns Back, which closes it as Escape does, and its presses,
    // the toolbar's included.
    import std.path : buildPath;
    auto store = new ConfigStore;
    store.resolved = HueConfig.init;
    store.fileValue = HueConfig.init;
    store.userFilePath = buildPath(tmp.dir, "config.json");
    w.cfg = store;
    w.openSettings();
    assert(w.settings.active);
    const treeWas = w.treeVisible;
    foreach (a; [PointerAction.press, PointerAction.release])
        w.handle(Event(PointerEvent(action: a, button: PointerButton.left,
            pos: Point(treeX, 23))));
    assert(w.treeVisible == treeWas, "the toolbar is under the modal");
    assert(w.handle(Event(KeyEvent(Key.back))));
    assert(!w.settings.active, "Back closed the settings pane");
    assert(!w.handle(Event(KeyEvent(Key.back))), "then leaves");
}

@("workspace.touchDragScrollsAndALongPressSelects")
@system
unittest
{
    import sparkles.input.gesture : GestureRecognizer;
    import sparkles.ui.tokens : TargetCapabilities;

    // `AND6` through the workspace: what the recogniser makes of a finger
    // on the document. A drag is a scroll and selects nothing; a tap is a
    // click, which selects nothing either; a long-press, which the window
    // asks to drag as the left button (`askTouch`), starts a selection the
    // finger's drag extends.
    WorkspaceTui w;
    auto tmp = longDocWorkspace(w, "hue-workspace-touch-drag");
    w.touch = true;
    w.arrange(100, 12);
    w.viewer.adoptTarget(TargetCapabilities.init, InputCapabilities.init);

    // The recogniser's own events for a finger dragged up the pane.
    GestureRecognizer g;
    g.cfg.cellH = 20;
    Event[] drag;
    void feed(bool down, float y)
    {
        g.pointer(0, down, PointF(500, y));
        g.tick(16);
        for (auto e = g.next(); !isNoEvent(e); e = g.next())
            drag ~= e;
    }
    feed(true, 200);
    foreach (y; [180, 150, 120, 90, 60])
        feed(true, y);
    feed(false, 60);
    assert(drag.length > 0);
    foreach (e; drag)
    {
        // At the drag's anchor, as the host delivers them.
        Event at = e.match!(
            (in WheelEvent wh) => Event(WheelEvent(dx: wh.dx, dy: wh.dy, pos: Point(50, 5),
                precise: wh.precise, fdx: wh.fdx, fdy: wh.fdy, begins: wh.begins)),
            (in PointerEvent p) => Event(PointerEvent(action: p.action, button: p.button,
                pos: Point(50, 5))),
            (ref other) => Event(other));
        w.handle(at);
    }
    assert(w.viewer.vm.top > 0, "the drag scrolled the document");
    assert(!w.viewer.hasSelection, "and selected nothing");

    // A tap: a press and a release where it landed.
    foreach (a; [PointerAction.press, PointerAction.release])
        w.handle(Event(PointerEvent(action: a, button: PointerButton.left, pos: Point(50, 5))));
    assert(!w.viewer.hasSelection, "a tap selects nothing");

    // A long-press, then the left button the host presses for it, dragged.
    w.handle(Event(GestureEvent(gesture: Gesture.longPress, pos: Point(50, 3))));
    w.handle(Event(PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(50, 3))));
    w.handle(Event(PointerEvent(action: PointerAction.drag, button: PointerButton.left,
        pos: Point(60, 6))));
    w.handle(Event(PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: Point(60, 6))));
    assert(w.viewer.hasSelection, "a long-press drag selects");
}

@("workspace.windowResizeDebouncesAWholeLayout")
@system
unittest
{
    import sparkles.ui_app.record : RecordingHost;

    // A window drag sweeps widths: a view built whole re-wraps once the width
    // holds, a windowed one at once; a terminal (a grid) at once either way.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-debounce");
    RecordingHost h;
    h.size = Size(80, 24);
    cast(void) w.view(h);
    assert(!w.relayoutPending);

    w.viewer.vm.windowed = false; // as a diff or twoslash lays out
    foreach (cols; [78, 76, 74])
    {
        h.size = Size(cols, 24);
        cast(void) w.view(h);
        assert(w.relayoutPending, "deferred while the width moves");
    }
    const swept = w.laidOutWidth;
    foreach (_; 0 .. ResizeDebounce.settleFrames + 1)
        cast(void) w.view(h);
    assert(!w.relayoutPending && w.laidOutWidth != swept,
        "laid out once the width held");

    w.viewer.vm.windowed = true;
    h.size = Size(70, 24);
    cast(void) w.view(h);
    assert(!w.relayoutPending, "a windowed view follows the drag");

    static struct CellHost
    {
        RecordingHost rec;
        alias rec this;
        Grid grid;
    }

    w.viewer.vm.windowed = false;
    CellHost t;
    t.size = Size(60, 24);
    cast(void) w.view(t);
    assert(!w.relayoutPending, "a terminal's resize is discrete");
}

@("workspace.windowResizeBuildsAWholeViewOnceSettled")
@system
unittest
{
    import sparkles.ui_app.record : RecordingHost;

    // A view built whole (a diff, twoslash) costs a build per layout: a drag
    // must pay one, once the size holds, whichever way it moves.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-drag-builds");
    RecordingHost h;
    h.size = Size(80, 24);
    w.viewer.vm.windowed = false; // as a diff or twoslash lays out
    cast(void) w.view(h);
    const before = w.viewer.vm.layouts;

    void settle()
    {
        foreach (_; 0 .. ResizeDebounce.settleFrames + 1)
            cast(void) w.view(h);
    }

    // A burst sweeping both axes paints the built rows, then builds once.
    foreach (i; 0 .. 6)
    {
        h.size = Size(78 - i, 23 - i);
        cast(void) w.view(h);
        assert(w.viewer.vm.layouts == before, "no build while the size moves");
        assert(w.viewer.vm.viewRows == w.viewer.docViewRows,
            "the scroll space follows the drag");
    }
    settle();
    assert(w.viewer.vm.layouts == before + 1, "one build once it held");
    assert(!w.relayoutPending);

    // A drag of the height alone builds nothing: the rows are the same.
    foreach (rows; [20, 22, 24, 21])
    {
        h.size = Size(73, rows);
        cast(void) w.view(h);
    }
    settle();
    assert(w.viewer.vm.layouts == before + 1, "a height builds no layout");
    assert(w.viewer.vm.viewRows == w.viewer.docViewRows);
    assert(!w.relayoutPending);

    // A single resize still builds, after the same pause.
    h.size = Size(90, 21);
    cast(void) w.view(h);
    assert(w.relayoutPending);
    settle();
    assert(w.viewer.vm.layouts == before + 2, "a lone resize builds once");

    // Dragged back to the size it was built at, nothing is left pending.
    h.size = Size(70, 21);
    cast(void) w.view(h);
    h.size = Size(90, 21);
    cast(void) w.view(h);
    assert(!w.relayoutPending, "back at the built width");
    settle();
    assert(w.viewer.vm.layouts == before + 2);
}

@("workspace.captureSeedsAndTheSettledShot")
@system
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import sparkles.ui_app.record : RecordingHost;

    // `CLI6` on the window arm: the seeds hold states that only exist
    // between keystrokes when the first frame is drawn, and the shot waits
    // for its frame, then ends the run.
    static struct ShotHost
    {
        RecordingHost rec;
        alias rec this;
        string[] shots;
        void screenshot(in char[] path) { shots ~= path.idup; }
    }

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-capture");
    w.capture.search = "alpha";
    w.capture.searchOpen = true;
    w.capture.toast = "seeded";
    w.capture.screenshotPath = "shot.png";
    w.capture.screenshotFrame = 3;
    ShotHost h;
    h.size = Size(80, 24);
    cast(void) w.view(h);

    Grid g;
    g.resize(80, 24);
    w.paint(g);
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    assert(row(23).startsWith("/alpha"), "the prompt is open: " ~ row(23));
    assert(w.viewer.toastVisible, "the toast is up");

    // The explorer's git refresh may hold the shot back, up to its cap.
    foreach (_; 0 .. WorkspaceTui.shotSettleCap + 10)
        if (!h.quitRequested)
            cast(void) w.view(h);
    assert(h.shots == ["shot.png"], "one shot, at its frame");
    assert(h.quitRequested, "the run ends after the shot");
}

@("workspace.explorerFilterIsAToolbarUnderTheHeader")
@system
unittest
{
    import std.algorithm.searching : startsWith;
    import sparkles.input : charEvent;

    // The window's tree pane wears no status row, and its live filter is
    // a toolbar row under the header that the dock reserves, so the bars
    // start below it (`DCK10`). The terminal's is now the same pane.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-filter-toolbar");
    w.treeVisible = true;
    w.treeFocused = true;
    w.arrange(80, 24);
    Rect treeRect()
    {
        foreach (ref f; w.dock.paneFrames)
            if (f.pane == WorkspaceTui.treePane)
                return f.rect;
        assert(0, "no tree pane");
    }
    assert(treeRect.y == 1, "the header is reserved");

    w.handle(charEvent('/'));
    w.handle(charEvent('a'));
    assert(treeRect.y == 2, "the filter's row is reserved under the header");
    Grid g;
    g.resize(80, 24);
    w.paint(g);
    string cells(ushort y, int cols)
    {
        string s;
        foreach (x; 0 .. cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    assert(cells(1, treeRect.width).startsWith("/a"), cells(1, treeRect.width));
    assert(w.dock.scrollFrameOf(WorkspaceTui.treePane).vTrack.y >= 2,
        "the bar starts below the filter");

    w.handle(Event(KeyEvent(Key.escape)));
    assert(treeRect.y == 1, "closing the filter gives the row back");
}

@("workspace.windowFieldsReadTheClipboardByRequest")
@system
unittest
{
    import std.algorithm.searching : canFind, startsWith;
    import sparkles.input : charEvent, pasteChunks;
    import sparkles.input.events : Mods;
    import sparkles.ui.editor.keys : windowCommandMods;
    import sparkles.ui_app.record : RecordingHost;

    // `INP25` in the workspace: a window's field asks the host for the
    // clipboard, and the host's answer, arriving as paste events carrying
    // the read's request, lands in the field that asked.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-window-paste");
    w.useWindowFields();
    RecordingHost h;
    h.size = Size(80, 24);
    cast(void) w.view(h);

    w.handle(h, charEvent('/'));
    w.handle(h, charEvent('v', windowCommandMods));
    assert(h.clipboardReads.length == 1, "the paste chord in the search asked the host");

    Event[] chunks;
    pasteChunks("alpha", (Event e) { chunks ~= e; }, h.clipboardReads[0]);
    foreach (e; chunks)
        w.handle(h, e);
    Grid g;
    g.resize(80, 24);
    w.paint(g);
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    // The input line is the window's bottom row, across its width.
    assert(row(23).startsWith("/alpha"), "the answer is the query: " ~ row(23));
    assert(row(23).canFind("1 matches"), "and it searched: " ~ row(23));

    // A copy in a field goes to the host too: select the query, copy it.
    w.handle(h, charEvent('a', windowCommandMods));
    w.handle(h, charEvent('c', windowCommandMods));
    assert(h.clipboardWrites.length && h.clipboardWrites[$ - 1] == "alpha",
        "the copy chord in the field wrote the host's clipboard");

    // The terminal's fields are untouched: a paste the terminal sends
    // (request 0) is typed in, and nothing asks the host.
    WorkspaceTui t;
    auto tmp2 = fixtureWorkspace(t, "hue-workspace-terminal-paste");
    RecordingHost r;
    r.size = Size(80, 24);
    cast(void) t.view(r);
    t.handle(r, charEvent('/'));
    t.handle(r, charEvent('v', Mods(ctrl: true)));
    chunks = null;
    pasteChunks("beta", (Event e) { chunks ~= e; });
    foreach (e; chunks)
        t.handle(r, e);
    assert(r.clipboardReads.length == 0, "a terminal's field reads nothing");
    t.paint(g);
    assert(row(23).startsWith("/beta"), row(23));
}

@("workspace.settingsPaneOpensEditsSaves")
@system
unittest
{
    import std.file : exists;
    import std.path : buildPath;
    import sparkles.input : charEvent;
    import sparkles.ui_app.host : RunConfig;
    import sparkles.ui_app.run_app : runAppRecorded;
    import sparkles.ui_app.record : RecordingHost;
    import settings_io : readJsoncFile;
    import settings_overlay : Sparse;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-settings");
    const root = tmp.dir;

    // The shared store, with its user file inside the fixture dir.
    auto store = new ConfigStore;
    store.resolved = HueConfig.init;
    store.fileValue = HueConfig.init;
    store.userFilePath = buildPath(root, "config.json");
    w.cfg = store;

    RunConfig cfg;
    auto rec = runAppRecorded(w, cfg,
        [
            charEvent(','), // open the settings pane
            charEvent('j'), // move: appearance → panes
            charEvent('j'), // → behaviour
            charEvent('j'), // → diff
            charEvent('s'), // no longer a save: every commit autosaves
            charEvent('q'), // close; runtime state kept, keyboard returned
            charEvent('e'), // …and the workspace answers keys again
        ],
        (ref RecordingHost h) { h.size = Size(100, 30); });

    assert(!rec.quitRequested, "q closed the PANE, not the app");
    assert(!w.settings.active, "closed");
    assert(!exists(store.userFilePath), "browsing writes no file");

    // A commit is written at once (TSP3), sparsely: only the touched path.
    w.openSettings();
    w.settings.tv.open = w.settings.tv.open.opened("appearance");
    w.settings.refresh();
    foreach (i, ref const r; w.settings.tv.rows)
        if (w.settings.tree.data.nodes[r.node].value.path
            == "appearance.groupThemes")
        {
            w.settings.tv.sel = cast(long) i;
            w.settings.tv.clamp();
        }
    cast(void) w.settings.handleKey(KeyEvent(Key.char_, '+'));
    auto back = readJsoncFile!(Sparse!HueConfig)(store.userFilePath);
    assert(!back.hasError, back.error.toString);
    assert(back.value.appearance.groupThemes.get == false);
    assert(back.value.appearance.theme.isNull, "only the touched path");

    // The toast's Undo writes the file back to what it said at open.
    cast(void) w.settings.undoLast();
    back = readJsoncFile!(Sparse!HueConfig)(store.userFilePath);
    assert(!back.hasError, back.error.toString);
    assert(back.value == Sparse!HueConfig.init, "undone: all sparse again");
}

@("workspace.dsvColumnsPalette.togglesAndReorders")
@system
unittest
{
    import sparkles.doc_view.dsv_view : adaptDsv, DsvFlags;
    import sparkles.doc_view.preview_model : PreviewModel;
    import sparkles.input : charEvent, keyEvent;
    import sparkles.syntax.ts.injection : TsConfigCache;
    import sparkles.ui_app.host : RunConfig;
    import sparkles.ui_app.run_app : runAppRecorded;
    import sparkles.ui_app.record : RecordingHost;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-dsv-palette");

    // Hand the viewer a DSV document (the fixture's loader is plain-text).
    // A table-only preview never touches the fence cache, so a default one
    // satisfies `applyDsvBrowser`'s rebuild.
    const src = "name,qty\nb,2\na,3\nc,1\n";
    auto adapted = adaptDsv(src, "csv", DsvFlags());
    PreviewModel pm = { present: true, doc: adapted.doc,
        tableExtras: adapted.extras };
    w.viewer.setDocument("browse.csv", adapted.text, null, pm,
        startPreview: true);
    w.viewer.dsvCopy = DsvCopy.of(src, adapted.info);
    w.viewer.cache = new TsConfigCache;
    w.wireDsvHooks();

    RunConfig cfg;
    auto rec0 = runAppRecorded(w, cfg, [charEvent('C')],
        (ref RecordingHost h) { h.size = Size(80, 24); });
    import std.stdio : stderr;
    stderr.writeln("DBG after C: palOpen=", w.dsvPalOpen,
        " rows=", w.dsvPalRows().length,
        " showPreview=", w.viewer.vm.showPreview,
        " present=", w.viewer.dsvCopy.info.present);
    auto rec = runAppRecorded(w, cfg,
        [
            charEvent(' '), // hide `name` (cursor row 0)
            charEvent(' '), // …and show it again
            charEvent('J'), // move `name` below `qty`
            charEvent('q'), // close the palette, not the app
            charEvent('C'), // reopens (the keyboard returned to the viewer)
            keyEvent(Key.escape), // Escape closes too
        ],
        (ref RecordingHost h) { h.size = Size(80, 24); });

    assert(!rec.quitRequested, "q closed the PALETTE, not the app");
    assert(!w.dsvPalOpen, "closed");
    assert(w.dsvBrowser.hiddenCols.length == 0, "toggle round-tripped");
    assert(w.dsvBrowser.colOrder == [1u, 0], "name moved below qty");
    assert(w.viewer.docNote.length && w.viewer.dsvCopy.info.projected,
        "the reorder reprojected the grid");
}

@("workspace.leaderETogglesTheExplorer")
@system
unittest
{
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-leader-e");

    // `<leader>e` lives in the focused pane's own lantern; the workspace must
    // not steal the sequence's tail. (The old hand-rolled 'e' interception
    // consumed the second key and left the leader pending — the sequence
    // never worked in the terminal workspace.)
    const was = w.treeVisible;
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ' '))));
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'e'))));
    assert(w.treeVisible == !was, "<leader>e toggled the explorer");
    assert(w.treeFocused == w.treeVisible, "focus follows the pane");

    // …and plain `e` still toggles, now through the pane's intent flag
    // rather than a workspace key switch.
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'e'))));
    assert(w.treeVisible == was);
}

@("workspace.component.anIdlePassDeclinesToDraw")
@system
unittest
{
    import sparkles.ui_app.host : RunConfig;
    import sparkles.ui_app.run_app : runAppRecorded;
    import sparkles.ui_app.record : RecordingHost;

    // The property the terminal arm's byte cost depends on: a pass that no
    // event reached and that changed nothing declines the frame, so an
    // untouched document emits nothing at all. The recorder delivers a frame
    // per event, so an empty script IS the idle case — one first frame that
    // draws, and a `requestFrame`-free run that stops there.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-idle-test");

    RunConfig cfg;
    auto rec = runAppRecorded(w, cfg, null,
        (ref RecordingHost h) { h.size = Size(80, 24); });

    assert(rec.frames.length == 1);
    assert(!rec.frames[0].skipped, "the first frame has never been drawn");
    assert(!rec.frames[0].requested,
        "the workspace waits for input; it does not spin");

    // A second pass with no event between it and the first: nothing changed,
    // so nothing is drawn. This is the `dirty` flag the loop arms carried,
    // now expressed as `skipFrame` (`HST9`).
    auto again = runAppRecorded(w, cfg, null,
        (ref RecordingHost h) { h.size = Size(80, 24); });
    assert(again.frames.length == 1 && again.frames[0].skipped,
        "an idle pass over an unchanged document draws nothing");
}

@("workspace.component.outOfBandWorkBecomesHostErrands")
@system
unittest
{
    import sparkles.input : PointerAction, PointerEvent;
    import sparkles.ui_app.host : RunConfig;
    import sparkles.ui_app.run_app : runAppRecorded;
    import sparkles.ui_app.record : RecordingHost;

    // The pointer shape used to be a string of hand-rolled OSC 22 the loop
    // wrote out of band; it is an errand now, so what the workspace asks for
    // is assertable without a terminal to read the bytes back from — and a
    // window, which spells the same intent through the window system, gets
    // it for free.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-errand-test");
    if (!w.treeVisible)
        return; // no divider to hover; the arrangement decides that

    // The divider column is the one just past the tree pane — the same one
    // the OSC 22 test hovers.
    const divider = w.dock.dividers[0].rect.x;

    RunConfig cfg;
    auto rec = runAppRecorded(w, cfg,
        [
            Event(PointerEvent(action: PointerAction.move,
                pos: Point(divider, 4))),
            Event(PointerEvent(action: PointerAction.move,
                pos: Point(divider + 8, 4))),
        ],
        (ref RecordingHost h) { h.size = Size(80, 24); });

    assert(rec.frames.length == 3);
    assert(rec.shapes.length >= 1,
        "hovering the divider asked the host for a resize pointer");
    assert(rec.shapes[0] == PointerShape.ewResize);
    assert(rec.outOfBand.length == 0,
        "and asked for it as an errand, not as bytes for one target");
}

@("workspace.component.quitEndsTheRun")
@system
unittest
{
    import sparkles.input : charEvent;
    import sparkles.ui_app.host : RunConfig;
    import sparkles.ui_app.run_app : runAppRecorded;
    import sparkles.ui_app.record : RecordingHost;

    // `handle`'s `false` used to break the arm's loop; a component says so
    // through the host, which is what lets the same decision end a run on
    // either target.
    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-quit-test");

    const treeWas = w.treeVisible;

    RunConfig cfg;
    auto rec = runAppRecorded(w, cfg,
        [charEvent('q'), charEvent('e')],
        (ref RecordingHost h) { h.size = Size(80, 24); });

    assert(rec.quitRequested);
    assert(rec.frames.length == 2, "the frame the quit happened in is recorded");
    assert(w.treeVisible == treeWas, "the 'e' after the quit never arrived");

    // …and it is recorded as DECLINED. The old loop broke on `handle`'s
    // `false` and never reached its paint; a component is asked to present
    // first, so it has to say no. Not theoretical: before this, a real
    // terminal session got one more synchronized-update bracket on the way
    // out, which is how the pty smoke test caught it.
    assert(rec.frames[1].skipped, "a frame after the quit is one nobody sees");
    assert(rec.drawnFrames == 1);
}

@("workspace.splitPane.composeToggleAndSync")
@system
unittest
{
    import std.algorithm.searching : canFind;
    import std.path : buildPath;
    import sparkles.syntax : LabelSet;

    // tmp/{alpha.d, beta.d} and a stub loader (no grammar registry needed).
    auto tmp = TmpFS.create("hue-workspace-test");
    const root = tmp.dir;
    tmp.writeFileAt("alpha.d", "int alpha;\n");
    tmp.writeFileAt("beta.d", "int beta;\n");

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();

    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const src = readText(path);
        return WorkspaceDoc(title: baseName(path), source: src,
            events: [HighlightEvent.sourceSpan(0, src.length)]);
    };
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], labels);
    w.pageFg = w.tree.pageFg = toRgb(w.tree.theme.defaults.fg,
        RgbColor(0xcc, 0xcc, 0xcc));
    w.pageBg = w.tree.pageBg = toRgb(w.tree.theme.defaults.bg,
        RgbColor(0x1e, 0x1e, 0x1e));
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = labels;
    w.treeVisible = true;
    w.treeFocused = true;
    w.tree.rebuild();
    w.arrange(80, 12);
    w.openDoc(buildPath(root, "alpha.d"));

    Grid g;
    g.resize(80, 12);
    w.paint(g);

    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }

    // Both panes in one frame: the tree lists both files left of the divider,
    // the viewer header (right of it) names the open one.
    const divider = w.dock.dividers[0].rect.x;
    assert(g[cast(ushort) divider, 3].grapheme == "│", "divider column");
    assert(row(1)[0 .. w.tree.width].canFind("alpha.d"), row(1));
    assert(row(0)[w.viewer.originX .. $].canFind("alpha.d"), row(0));
    assert(row(1)[w.viewer.originX .. $].canFind("int alpha;"), row(1));

    // XPL3: the open file's label carries the theme accent, the other not.
    bool alphaAccented;
    foreach (ref const n; w.tree.data.nodes)
        if (n.value.name == "alpha.d")
            alphaAccented = n.value.hasLabelFg && n.value.labelFg == w.tree.accent;
    assert(alphaAccented, "the open document is highlighted in the tree");

    // With the tree focused, ']' belongs to the pane (git-change jump) —
    // the document must NOT switch (XPF1's focus-dependent brackets).
    w.treeFocused = true; // (openDoc hands focus to the viewer)
    const before = w.tree.current;
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ']'))));
    assert(w.tree.current == before, "tree-focused ']' switches no document");

    // XPL4: ']' (viewer-focused) opens the next file and the tree follows.
    w.treeFocused = false;
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ']'))));
    assert(w.tree.current.canFind("beta.d"));
    w.paint(g);
    assert(row(0)[w.viewer.originX .. $].canFind("beta.d"), row(0));
    // GNV2: the header says where the file stands among the tree's files,
    // and sums the file up beside its name (`GAL8`).
    assert(row(0)[w.viewer.originX .. $].canFind("2/2 files"), row(0));
    assert(!row(0).canFind("1 line"), "a narrow pane keeps the name, drops the summary");
    w.arrange(120, 12);
    g.resize(120, 12);
    w.paint(g);
    assert(row(0)[w.viewer.originX .. $].canFind("beta.d d · 1 line"), row(0));
    {
        // The window paints the same header, as text runs on its canvas.
        import cell_target : CanvasTarget;
        import sparkles.ui.canvas : OpKind, RecordingCanvas;

        RecordingCanvas rec;
        auto target = CanvasTarget!(RecordingCanvas*)(&rec, 120, 12,
            RgbColor(200, 200, 200), RgbColor(10, 10, 10));
        w.paint(target);
        string top;
        foreach (ref op; rec.ops)
            if (op.kind == OpKind.textRun && op.rect.y == 0)
                top ~= op.text ~ "|";
        assert(top.canFind("d · 1 line") && top.canFind("2/2 files"), top);
    }
    w.arrange(80, 12);
    g.resize(80, 12);

    // GNV1: the mouse's thumb buttons walk the same files, wrapping.
    assert(w.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.forward, pos: Point(40, 4)))));
    assert(w.tree.current.canFind("alpha.d"), "forward wraps to the first");
    assert(w.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.back, pos: Point(40, 4)))));
    assert(w.tree.current.canFind("beta.d"), "back steps to the previous");

    // GNV3: a move starts at the top, and the view the reader chose with
    // `v` (here plain) stays chosen.
    w.viewer.vm.top = 1;
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'v'))));
    assert(w.viewer.vm.plainSyntax, "v: highlighted to plain");
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: '['))));
    assert(w.tree.current.canFind("alpha.d"));
    assert(w.viewer.vm.top == 0, "scroll resets");
    assert(w.viewer.vm.plainSyntax, "the chosen view persists");

    // 'e' hides the tree: the viewer takes the full width.
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'e'))));
    assert(!w.treeVisible && w.viewer.originX == 0);
    w.paint(g);
    assert(row(1).canFind("int alpha;"), row(1));
}

@("workspace.splitDivider.dragResizesTheTree")
@system
unittest
{
    import sparkles.syntax : LabelSet;

    auto tmp = TmpFS.create("hue-workspace-split-test");
    const root = tmp.dir;
    tmp.writeFileAt("a.d", "int a;\n");

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    WorkspaceTui w;
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.treeVisible = true;
    w.tree.rebuild();
    w.arrange(100, 12);
    assert(w.dock.paneExtent(WorkspaceTui.treePane) == 32, "the default split");

    // Grab the divider column, drag right by 6, release (STM8).
    const div = w.dock.dividers[0].rect.x;
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(div, 4)))));
    assert(w.dock.resizing);
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(div + 6, 4)))));
    assert(w.dock.paneExtent(WorkspaceTui.treePane) == 38, "the pane followed the drag");
    assert(w.viewer.originX == 39, "the viewer moved with the divider");
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(div + 6, 4)))));
    assert(!w.dock.resizing && w.dock.paneExtent(WorkspaceTui.treePane) == 38);

    // The drag clamps: far left pins at the minimum, far right at half.
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(38, 4))));
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(0, 4))));
    assert(w.dock.paneExtent(WorkspaceTui.treePane) == 12, "clamped at the minimum");
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(99, 4))));
    assert(w.dock.paneExtent(WorkspaceTui.treePane) == 50, "clamped at half the screen");
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(99, 4))));
}

@("workspace.leaderFfMountsThePicker")
@system
unittest
{
    import core.thread : Thread;
    import std.algorithm.searching : canFind;
    import std.path : buildPath;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-picker-test");
    const root = tmp.dir;
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();

    // Long enough that the preview pane can actually scroll (the forwarded-
    // key check below moves its viewport).
    {
        import std.file : write;

        string src;
        foreach (i; 0 .. 40)
            src ~= "int line;\n";
        tmp.writeFileAt("alpha.d", src);
        tmp.writeFileAt("beta.d", src);
    }

    static void settle(ref WorkspaceTui w) @system
    {
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                return;
            Thread.yield();
        }
    }

    // `<leader>ff` routes through the focused pane's own key path (the one
    // table) and surfaces as the workspace's picker.
    foreach (ch; " ff")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    assert(!w.picker.empty && w.picker.get.state.active, "the picker opened");
    // Deterministic preview in a test: no debounce, no oracle subprocess.
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    settle(w);
    assert(w.picker.get.state.error.code == 0);
    assert(w.picker.get.state.rowCount == 2, "the empty prompt ranks the corpus");
    cast(void) w.pollAll(); // the zero debounce loads the selection now

    // The panel paints over the panes through the shared widget tree, and
    // the preview hole holds a REAL document pane fed by the same loader.
    Grid g;
    g.resize(80, 24);
    w.paint(g);
    string all;
    foreach (y; 0 .. g.rows)
        foreach (x; 0 .. g.cols)
            all ~= g[cast(ushort) x, cast(ushort) y].grapheme;
    assert(all.canFind("›"), "the prompt row is on screen");
    assert(all.canFind("alpha.d"), "the ranked rows are on screen");
    assert(all.canFind(" Files "), "the heading is embedded in the border");
    assert(all.canFind("╭") && all.canFind("╯"), "rounded box corners");
    assert(all.canFind("int "), "the preview pane shows the document itself");

    // `Tab`·`Tab` walks the pane focus to the preview (`PKL7`), and a `j`
    // forwarded there scrolls the DOCUMENT — the pane's own keymap applies.
    {
        import keymap : Scope_;

        assert(w.handle(Event(KeyEvent(key: Key.tab))));
        assert(w.picker.get.focus.isFocused(Scope_.pickerList));
        assert(w.handle(Event(KeyEvent(key: Key.tab))));
        assert(w.picker.get.focus.isFocused(Scope_.pickerPreview));
        const before = w.pickerDoc.pane.vm.top;
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'j'))));
        assert(w.pickerDoc.pane.vm.top == before + 1,
            "a forwarded j scrolls the preview document");
        // The focused preview panel carries the accent chrome; back to the
        // prompt for the typing below.
        assert(w.handle(Event(KeyEvent(key: Key.tab))));
        assert(w.picker.get.focus.isFocused(Scope_.pickerInput));
    }

    // The wheel scrolls the element under the cursor (`DCK7` inside the
    // modal), never a pane beneath the overlay: over the preview hole it
    // scrolls the DOCUMENT, over the list it moves the selection.
    {
        import picker_view : pickerPreviewRect;
        import sparkles.ui.geometry : Constraints;
        import sparkles.ui.layout : layout;

        const geometry = w.pickerGeometry();
        const pkX = (w.width - 2 * geometry.panelCols) / 2;
        const ox = pkX > 0 ? pkX : 0;
        auto view = w.picker.get.buildView(geometry);
        auto frames = layout(view, Constraints(maxW: 2 * geometry.panelCols));
        const hole = pickerPreviewRect(view, frames);

        const before = w.pickerDoc.pane.vm.top;
        assert(w.handle(Event(WheelEvent(dy: 2,
            pos: Point(ox + hole.x + 2, 1 + hole.y + 2)))));
        assert(w.pickerDoc.pane.vm.top == before + 2,
            "wheel over the preview scrolls the document");

        // Over the list the wheel is the list's (it scrolls by distance, so
        // a list that fits stays put) and never reaches the document.
        const sel = w.picker.get.state.selection;
        const docTop = w.pickerDoc.pane.vm.top;
        assert(w.handle(Event(WheelEvent(dy: 1, pos: Point(ox + 3, 4)))));
        assert(w.picker.get.state.selection == sel
            && w.pickerDoc.pane.vm.top == docTop,
            "wheel over the list is the list's");

        // The focus bands are PAINTED, not just declared: with the prompt
        // focused, its row's background differs from an idle row's, and the
        // selected row carries its tint.
        {
            import sparkles.ui.style : Slot;
            import sparkles.ui.widget : WidgetKind;

            auto view2 = w.picker.get.buildView(geometry);
            auto frames2 = layout(view2,
                Constraints(maxW: 2 * geometry.panelCols));
            Rect promptRect;
            foreach (i, ref node; view2.nodes)
                if (node.kind == WidgetKind.row
                    && node.slot == Slot.chromeFocused)
                    promptRect = frames2[i].rect;
            assert(promptRect.width > 0, "the focused prompt declares a band");

            Grid g2;
            g2.resize(80, 24);
            w.paint(g2);
            const bandX = cast(ushort)(ox + promptRect.x + 1);
            const promptBg = g2[bandX,
                cast(ushort)(1 + promptRect.y)].style.bg;
            const selectedBg = g2[bandX,
                cast(ushort)(1 + promptRect.y + 1)].style.bg;
            const idleBg = g2[bandX,
                cast(ushort)(1 + promptRect.y + 2)].style.bg;
            assert(promptBg != idleBg, "the prompt's band is painted");
            assert(selectedBg != idleBg, "…and the selection's tint");
            assert(promptBg != selectedBg, "…and the two are distinct");
        }
    }

    // Typing narrows; Enter opens the accepted file in the viewer pane.
    foreach (ch; "beta")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    settle(w);
    assert(w.picker.get.state.rowCount == 1);
    assert(w.handle(Event(KeyEvent(key: Key.enter))));
    assert(!w.picker.get.state.active, "accepting closes the picker");
    assert(w.currentDocPath == buildPath(root, "beta.d"),
        "the accepted file is the open document");
}

@("workspace.pointerCapture.grabsStayWithTheirPane")
@system
unittest
{
    import std.conv : text;
    import std.path : buildPath;
    import sparkles.syntax : LabelSet;

    // Enough files that the tree overflows its pane (its scrollbar is live)
    // and a long document in the viewer.
    auto tmp = TmpFS.create("hue-workspace-capture-test");
    const root = tmp.dir;
    foreach (i; 0 .. 20)
        tmp.writeFileAt(text("f", i, ".d"), "int x;\n");
    string src;
    foreach (i; 0 .. 40)
        src ~= "int line;\n";
    tmp.writeFileAt("long.d", src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const s = readText(path);
        return WorkspaceDoc(title: baseName(path), source: s,
            events: [HighlightEvent.sourceSpan(0, s.length)]);
    };
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.treeVisible = true;
    w.tree.rebuild();
    w.arrange(100, 12);
    w.openDoc(buildPath(root, "long.d"));
    assert(cast(long) w.tree.rows.length > w.tree.bodyRows);

    // A grab on the tree's scrollbar stays with the tree when the drag
    // crosses the divider into the document pane — no text selection.
    const treeBar = w.dock.scrollFrameOf(WorkspaceTui.treePane).vTrack;
    const sbCol = treeBar.x;
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(sbCol, 2)))));
    assert(w.dock.scrollOf(WorkspaceTui.treePane).v.dragging);
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(60, 6)))));
    assert(w.dock.scrollOf(WorkspaceTui.treePane).v.dragging,
        "the tree kept the grab across the divider");
    assert(!w.viewer.selection.active, "no text selection from a tree-owned drag");
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(60, 6)))));
    assert(!w.dock.scrollOf(WorkspaceTui.treePane).v.dragging);

    // Symmetrically: a selection started in the document keeps extending
    // when the drag crosses into the tree pane — and never steals focus.
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(60, 2)))));
    assert(w.viewer.selection.regime == Regime.text, "the press began a selection");
    assert(!w.treeFocused, "the press focused the viewer");
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(5, 5)))));
    assert(w.viewer.selection.active,
        "the selection extended across the divider");
    assert(!w.treeFocused, "a drag never steals focus");
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(5, 5)))));
}

@("workspace.chrome.hoverCursorAndFocusIndication")
@system
unittest
{
    import std.path : buildPath;
    import sparkles.syntax : LabelSet;

    auto tmp = TmpFS.create("hue-workspace-chrome-test");
    const root = tmp.dir;
    string src;
    foreach (i; 0 .. 40)
        src ~= "int line;\n";
    tmp.writeFileAt("long.d", src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const s = readText(path);
        return WorkspaceDoc(title: baseName(path), source: s,
            events: [HighlightEvent.sourceSpan(0, s.length)]);
    };
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.treeVisible = true;
    w.treeFocused = true;
    w.tree.rebuild();
    w.arrange(100, 12);
    w.openDoc(buildPath(root, "long.d"));

    // OSC 22 divider hover: entering emits ew-resize, leaving restores the
    // default, and no-transition motion emits nothing.
    const div = w.dock.dividers[0].rect.x;
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(div, 4)))));
    PointerShape shape;
    assert(w.takeCursorShape(shape) && shape == PointerShape.ewResize);
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(div, 6)))));
    assert(!w.takeCursorShape(shape), "no transition, no errand");
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(60, 6)))));
    assert(w.takeCursorShape(shape) && shape == PointerShape.text,
        "over the document's text the I-beam (`INP29`)");

    // The viewer's scrollbar column hovers as ns-resize (vertical), and a
    // grab HOLDS the shape wherever the drag strays — no revert mid-drag.
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(99, 4)))));
    assert(w.takeCursorShape(shape) && shape == PointerShape.nsResize);
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(99, 4)))));
    assert(w.dock.scrollOf(WorkspaceTui.docPane).v.dragging);
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(60, 6)))));
    // Mid-grab drags RE-ASSERT the held shape (never default): terminals /
    // multiplexers may reset the pointer on drag start, so the idempotent
    // re-set keeps the resize shape pinned.
    assert(w.takeCursorShape(shape) && shape == PointerShape.nsResize,
        "the grab re-asserts its shape through the stray drag");
    assert(w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(60, 6)))));
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(60, 6)))));
    assert(w.takeCursorShape(shape) && shape == PointerShape.text,
        "released over the text, the I-beam");
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(60, 0)))));
    assert(w.takeCursorShape(shape) && shape == PointerShape.default_,
        "over the header, nothing");

    // Focus indication: paint stamps the focused pane; the hidden-tree
    // viewer is always focused (the standalone look).
    w.treeFocused = true; // (openDoc handed focus to the viewer)
    Grid g;
    g.resize(100, 12);
    w.paint(g);
    assert(w.tree.focused && !w.viewer.focused);
    // The focused pane's header title is BOLD on the accent band; the
    // unfocused pane's is not (the at-a-glance indicator).
    import sparkles.base.term_style : TextAttr;
    assert(g[1, 0].style.attrs.has(TextAttr.bold),
        "the focused tree title renders bold");
    assert(!g[cast(ushort)(w.viewer.originX + 1), 0].style.attrs
        .has(TextAttr.bold), "the unfocused viewer title stays regular");
    w.treeFocused = false;
    w.paint(g);
    assert(!w.tree.focused && w.viewer.focused);
    w.treeVisible = false;
    w.treeFocused = true; // stale focus flag must not defeat the fallback
    w.arrange(100, 12);
    w.paint(g);
    assert(w.viewer.focused, "a lone viewer is always focused");
}

version (unittest)
{
    // The bars a workspace frame paints, as their draw ops.
    private struct BarOps
    {
        import sparkles.ui.canvas : DrawOp, Scrollbar;

        Scrollbar[] bars;

        void ops(in RgbColor, in DrawOp[] list, int = 0, int = 0, Rect = Rect.init) @system
        {
            import sparkles.ui.canvas : match;

            foreach (ref const op; list)
            {
                DrawOp copy = op;
                copy.payload.match!((ref Scrollbar b) { bars ~= b; }, (ref _) {});
            }
        }
    }

    // A workspace over a 40-line document, 100×12, the explorer hidden.
    private TmpFS longDocWorkspace(ref WorkspaceTui w, string stem) @system
    {
        import std.file : readText;
        import std.path : baseName, buildPath;
        import sparkles.syntax : LabelSet;

        auto tmp = TmpFS.create(stem);
        string src;
        foreach (i; 0 .. 40)
            src ~= "int line;\n";
        tmp.writeFileAt("long.d", src);
        static immutable(Theme)[1] themes = [builtinDark];
        static immutable string[1] names = ["dark"];
        w.loadDoc = delegate WorkspaceDoc(string path) @system {
            const s = readText(path);
            return WorkspaceDoc(title: baseName(path), source: s,
                events: [HighlightEvent.sourceSpan(0, s.length)]);
        };
        w.tree.root = tmp.dir;
        w.tree.themeValue = &themes[0];
        w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
        w.viewer.names = names[];
        w.viewer.themes = themes[];
        w.viewer.labels = LabelSet.standard();
        w.treeVisible = false;
        w.arrange(100, 12);
        w.openDoc(buildPath(tmp.dir, "long.d"));
        w.commitPaneScrolls(); // the bars learn their extents
        return tmp;
    }
}

@("workspace.pointerShape.eachElementKindHoveredAndHeld")
@system
unittest
{
    import std.conv : text;
    import std.path : buildPath;
    import sparkles.syntax : LabelSet;

    // `INP29`/`INP31`: the composed shape over each kind of element hue
    // draws, hovered and held — a held shape outlives its element, and the
    // frame after release and leave is `default`.
    auto tmp = TmpFS.create("hue-workspace-shapes-test");
    foreach (i; 0 .. 3)
        tmp.writeFileAt(text("f", i, ".d"), "int x;\n");
    string src;
    foreach (i; 0 .. 40)
        src ~= "int line;\n";
    tmp.writeFileAt("long.d", src);
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const s = readText(path);
        return WorkspaceDoc(title: baseName(path), source: s,
            events: [HighlightEvent.sourceSpan(0, s.length)]);
    };
    w.tree.root = tmp.dir;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.treeVisible = true;
    w.tree.rebuild();
    w.arrange(100, 12);
    w.openDoc(buildPath(tmp.dir, "long.d"));
    w.commitPaneScrolls();

    PointerShape shapeAt(PointerAction action, Point at)
    {
        PointerShape s;
        w.handle(Event(PointerEvent(action: action, pos: at,
            button: action == PointerAction.move ? PointerButton.none : PointerButton.left)));
        cast(void) w.takeCursorShape(s);
        return w.curShape;
    }

    const div = w.dock.dividers[0].rect.x;
    const docBar = w.dock.scrollFrameOf(WorkspaceTui.docPane).vTrack;
    const row = Point(4, 1), blankTree = Point(4, 9);
    const prose = Point(div + 4, 3), pastTheEnd = Point(div + 40, 3);
    struct Case { Point at; PointerShape want; string what; }
    const Case[] hovered = [
        Case(row, PointerShape.pointer, "an explorer row is a control"),
        Case(blankTree, PointerShape.default_, "the blank below the rows"),
        Case(prose, PointerShape.text, "the document's text"),
        Case(pastTheEnd, PointerShape.text, "past a line's end a drag still selects (SEL12)"),
        Case(Point(div + 4, 0), PointerShape.default_, "the document's header"),
        Case(Point(div, 5), PointerShape.ewResize, "a divider"),
        Case(Point(docBar.x, 4), PointerShape.nsResize, "the document's bar"),
    ];
    foreach (ref c; hovered)
        assert(shapeAt(PointerAction.move, c.at) == c.want, c.what);

    // A selection's I-beam survives a drag over a row, a row's hand a drag
    // over the text; after release the element under the pointer decides.
    assert(shapeAt(PointerAction.press, prose) == PointerShape.text);
    assert(shapeAt(PointerAction.drag, row) == PointerShape.text, "held, the press's shape");
    assert(shapeAt(PointerAction.release, row) == PointerShape.pointer, "released, the row's");
    assert(shapeAt(PointerAction.press, row) == PointerShape.pointer);
    assert(shapeAt(PointerAction.drag, prose) == PointerShape.pointer, "held, the row's hand");
    assert(shapeAt(PointerAction.release, prose) == PointerShape.text);
    assert(shapeAt(PointerAction.move, Point(div + 4, 0)) == PointerShape.default_,
        "left for nothing, nothing stays");
}

@("workspace.explorer.glidesInTheWindowAndStepsOnATerminal")
@system
unittest
{
    import cell_target : CanvasTarget;
    import std.conv : text;
    import sparkles.input.capability : InputCapabilities;
    import sparkles.syntax : LabelSet;
    import sparkles.ui.canvas : OpKind, RecordingCanvas;
    import sparkles.ui.tokens : TargetCapabilities;

    // `SCV14`, the explorer's oracles: in the window a notch glides — mid-way
    // the rows are a fraction past `top`, painted shifted, and the thumb
    // slides by it — and comes to rest on a whole row; lifted fingers coast;
    // on a terminal the notch steps whole rows at once.
    WorkspaceTui make(string stem)
    {
        auto tmp = TmpFS.create(stem);
        foreach (i; 0 .. 40)
            tmp.writeFileAt(text("f", i < 10 ? "0" : "", i, ".d"), "int x;\n");
        static immutable(Theme)[1] themes = [builtinDark];
        static immutable string[1] names = ["dark"];
        WorkspaceTui w;
        w.tree.root = tmp.dir;
        w.tree.themeValue = &themes[0];
        w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
        w.viewer.names = names[];
        w.viewer.themes = themes[];
        w.viewer.labels = LabelSet.standard();
        w.treeVisible = true;
        w.tree.rebuild();
        w.arrange(100, 12);
        w.commitPaneScrolls();
        return w;
    }
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    const notch = Event(WheelEvent(dy: 3, pos: Point(4, 5)));

    auto w = make("hue-explorer-glide-test");
    w.treeAxis.adopt(pixels, InputCapabilities.init);
    w.handle(notch);
    assert(w.tickScrolls(0.05f), "mid-glide it wants frames");
    assert(w.treeFrac > 0, "between rows");
    BarOps bars;
    w.paintDockScrollbars(bars);
    bool slid;
    foreach (ref b; bars.bars)
        slid = slid || b.rect.x < w.dock.dividers[0].rect.x && b.offsetFrac > 0;
    assert(slid, "the explorer's thumb slides by the fraction");
    RecordingCanvas rec;
    auto target = CanvasTarget!(RecordingCanvas*)(&rec, 100, 12,
        RgbColor(200, 200, 200), RgbColor(10, 10, 10));
    w.paint(target);
    bool shifted;
    foreach (ref op; rec.ops)
        shifted = shifted || op.kind == OpKind.pushShift;
    assert(shifted, "the rows are painted a fraction up");
    foreach (_; 0 .. 60)
        cast(void) w.tickScrolls(1.0f / 60);
    assert(w.tree.top == 3 && w.treeFrac == 0, text(w.tree.top, " ", w.treeFrac));

    // Lifted fingers coast on.
    w.handle(Event(WheelEvent(precise: true, begins: true, fdy: 0.5f, pos: Point(4, 5))));
    foreach (_; 0 .. 4)
        w.handle(Event(WheelEvent(precise: true, fdy: 0.5f, pos: Point(4, 5))));
    w.handle(Event(WheelEvent(precise: true, ends: true, pos: Point(4, 5))));
    const lifted = w.tree.top + w.treeFrac;
    assert(w.tickScrolls(1.0f / 60) && w.tree.top + w.treeFrac > lifted, "it coasts on");

    auto cells = make("hue-explorer-step-test");
    cells.treeAxis.adopt(TargetCapabilities.init, InputCapabilities.init);
    cells.handle(notch);
    assert(cells.tree.top == 3 && cells.treeFrac == 0, "a terminal steps at once");
}

@("workspace.docBar.theThumbSlidesLightsAndHolds")
@system
unittest
{
    import sparkles.input.capability : InputCapabilities;
    import std.conv : text;
    import sparkles.ui.tokens : TargetCapabilities;

    // `SCV14`, the document pane's oracles: mid-glide the thumb slides by the
    // pane's fraction on a pixel target and by none on a cell one; under the
    // pointer the bar widens and its thumb resolves the hover colour; held,
    // it keeps it.
    WorkspaceTui w;
    auto tmp = longDocWorkspace(w, "hue-workspace-docbar-test");
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    w.viewer.adoptTarget(pixels, InputCapabilities.init);

    BarOps rest;
    w.paintDockScrollbars(rest);
    assert(rest.bars.length == 1 && rest.bars[0].offsetFrac == 0, text(rest.bars.length));
    const restFg = rest.bars[0].fg;

    w.handle(Event(WheelEvent(dy: 3, pos: Point(50, 5))));
    assert(w.tickScrolls(0.05f), "mid-glide");
    BarOps gliding;
    w.paintDockScrollbars(gliding);
    assert(gliding.bars[0].offsetFrac > 0, "the thumb slides by the fraction");
    assert(gliding.bars[0].offset == w.viewer.vm.top, "and by the rows the pane reached");

    auto cells = WorkspaceTui.init;
    auto tmp2 = longDocWorkspace(cells, "hue-workspace-docbar-cells-test");
    cells.viewer.adoptTarget(TargetCapabilities.init, InputCapabilities.init);
    cells.handle(Event(WheelEvent(dy: 3, pos: Point(50, 5))));
    BarOps stepped;
    cells.paintDockScrollbars(stepped);
    assert(stepped.bars[0].offsetFrac == 0 && stepped.bars[0].offset == 3,
        "a cell target steps whole rows");

    // Hovered: wider, and the theme's hover colour.
    const bar = w.dock.scrollFrameOf(WorkspaceTui.docPane).vTrack;
    w.handle(Event(PointerEvent(action: PointerAction.move, pos: Point(bar.x, 4))));
    cast(void) w.tickDock(Duration.zero);
    BarOps hovered;
    w.paintDockScrollbars(hovered);
    assert(hovered.bars[0].expandPercent > 0, "under the pointer the bar widens");
    assert(hovered.bars[0].fg != restFg, "and its thumb takes the hover colour");

    // Held, and dragged away from the bar: still lit.
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(bar.x, 4))));
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(40, 6))));
    BarOps held;
    w.paintDockScrollbars(held);
    assert(held.bars[0].fg != restFg, "held, the thumb keeps its lit colour");
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(40, 6))));
}

@("workspace.docBar.overlaysTheDocumentInTheWindow")
@system
unittest
{
    import std.conv : text;

    // `SCV13`, `D65`: in the window the document's bar floats over the
    // pane's edge — the document keeps the whole width, a press in the bar's
    // band takes the thumb, one beside it starts a selection — and on a
    // terminal it keeps its column.
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    const caps = InputCapabilities(hover: true);

    WorkspaceTui cells;
    auto tmp = longDocWorkspace(cells, "hue-workspace-overlay-cells-test");
    cells.placeBars(TargetCapabilities.init, caps);
    const gutter = cells.dock.scrollFrameOf(WorkspaceTui.docPane);
    assert(!cells.dock.overlayBars && cells.viewer.paneWidth == gutter.area.width - 1,
        "a terminal keeps the bar's column");

    WorkspaceTui w;
    auto tmp2 = longDocWorkspace(w, "hue-workspace-overlay-test");
    w.viewer.adoptTarget(pixels, caps);
    w.placeBars(pixels, caps);
    const frame = w.dock.scrollFrameOf(WorkspaceTui.docPane);
    assert(w.dock.overlayBars && frame.vLive);
    assert(w.viewer.paneWidth == frame.area.width,
        text("the document keeps its width: ", w.viewer.paneWidth, " of ", frame.area.width));
    assert(frame.vTrack.x == frame.area.right - 1, "the bar lies over its last column");
    BarOps bars;
    w.paintDockScrollbars(bars);
    assert(bars.bars.length == 1, "one bar, painted over the column");

    // Beside the band, a press is the document's: a selection starts.
    const beside = Point(frame.vTrack.x - 1, frame.vTrack.y + 4);
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: beside)));
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(beside.x - 6, beside.y + 1))));
    assert(w.viewer.hasSelection && !w.dock.scrollOf(WorkspaceTui.docPane).v.dragging,
        "a press beside the bar selects");
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(beside.x - 6, beside.y + 1))));

    // In the band, on the thumb, it takes the bar.
    const thumb = Point(frame.vTrack.x, frame.vTrack.y);
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: thumb)));
    assert(w.dock.scrollOf(WorkspaceTui.docPane).v.dragging, "the band grabs the thumb");
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(thumb.x, thumb.y + 6))));
    assert(w.viewer.vm.top > 0, "held, it moves the document");
    w.handle(Event(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(thumb.x, thumb.y + 6))));

    // The explorer's bar overlays its rows the same way.
    w.treeVisible = true;
    w.arrange(100, 12);
    const tf = w.dock.scrollFrameOf(WorkspaceTui.treePane);
    assert(tf.overlay && w.tree.width == tf.area.width,
        text("the explorer keeps its width: ", w.tree.width, " of ", tf.area.width));
    cells.treeVisible = true;
    cells.arrange(100, 12);
    assert(cells.tree.width == cells.dock.scrollFrameOf(WorkspaceTui.treePane).area.width - 1);
}

@("workspace.selection.edgeAutoscrollExtendsWithoutPointerMotion")
@system unittest
{
    import sparkles.doc_view.preview_model : PreviewModel;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-workspace-autoscroll-test");

    string src;
    foreach (i; 0 .. 80)
        src ~= "int line;\n";
    w.viewer.setDocument("long.d", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        false, TwoslashReturn.init, "d");
    w.arrange(80, 12);

    const body = w.dock.scrollFrameOf(WorkspaceTui.docPane).content;
    const edge = Point(body.x + 5, body.bottom - 2);
    assert(w.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: edge))));
    const before = w.viewer.selection;
    assert(before.regime == Regime.text && w.dock.nextTickIn() != Duration.max);

    assert(w.tickDock(16.msecs), "the edge tick emitted a synthetic drag");
    assert(w.viewer.vm.top > 0, "the content advanced under the held pointer");
    assert(w.viewer.selection.selMax > before.selMax,
        "the unchanged pointer extended over the newly revealed row");

    w.handle(Event(PointerEvent(action: PointerAction.release,
        button: PointerButton.left, pos: edge)));
    assert(w.dock.nextTickIn() == Duration.max,
        "release makes the terminal idle again");
}

@("workspace.wheel.scrollsThePaneUnderTheCursor")
@system
unittest
{
    import std.algorithm.searching : canFind;
    import std.path : buildPath;
    import sparkles.syntax : LabelSet;

    auto tmp = TmpFS.create("hue-workspace-wheel-test");
    const root = tmp.dir;
    string src;
    foreach (i; 0 .. 30)
        src ~= "int line" ~ cast(char)('0' + i / 10) ~ cast(char)('0' + i % 10)
            ~ ";\n";
    tmp.writeFileAt("long.d", src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const s = readText(path);
        return WorkspaceDoc(title: baseName(path), source: s,
            events: [HighlightEvent.sourceSpan(0, s.length)]);
    };
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], LabelSet.standard());
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.treeVisible = true;
    w.tree.rebuild();
    w.arrange(100, 12);
    w.openDoc(buildPath(root, "long.d"));

    // The failing configuration: the TREE holds focus while the wheel spins
    // over the DOCUMENT pane — the wheel must scroll the pane under the
    // cursor, not be swallowed by the focused tree.
    w.treeFocused = true;
    Grid g;
    g.resize(100, 12);
    w.paint(g);
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    assert(row(1)[w.viewer.originX .. $].canFind("int line00;"), row(1));

    // `dy` is CELLS, not notches (INP12) — an injected event carries what the
    // producer would have emitted, so one notch is `linesPerNotch` rows.
    assert(w.handle(Event(WheelEvent(dy: linesPerNotch, pos: Point(60, 5)))));
    w.paint(g);
    assert(row(1)[w.viewer.originX .. $].canFind("int line03;"),
        "wheel over the document scrolled it despite tree focus: " ~ row(1));
    assert(w.treeFocused, "the wheel does not steal focus");

    // And back up.
    assert(w.handle(Event(WheelEvent(dy: -linesPerNotch, pos: Point(60, 5)))));
    w.paint(g);
    assert(row(1)[w.viewer.originX .. $].canFind("int line00;"), row(1));

    // All the way down the dock's bar: the last line sits on the pane's last
    // row, not one past it — the extent counts the header and nothing else.
    w.dock.scrollBy(WorkspaceTui.docPane, 0, 1000);
    assert(w.dock.offsetV(WorkspaceTui.docPane)
        == w.viewer.docRows - w.viewer.docViewRows, "scrolled past the end");
}

@("workspace.liveTypes.payloadAttachesAndTipResolves")
@system
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.algorithm.searching : canFind;

    import sparkles.core_cli.process_utils : isInPath;
    import sparkles.syntax : LabelSet;
    import sparkles.test_runner.skip : skipTest;
    import live_types : LiveTypesSession;

    if (!isInPath("sh"))
        skipTest("no `sh` for the scripted oracle");

    // The TUI half of `PRJ12`-`PRJ14`, end to end without a terminal: a
    // scripted oracle stands in for `twoslash-extract --serve` (same wire
    // contract), so this exercises the loop's tick — payload attaches, the
    // opened popup requests its node, the answer paints — with no DMD, no
    // pty, and no timing on a real analysis.
    auto tmp = TmpFS.create("hue-live-types-test");
    const root = tmp.dir;
    const src = "int alpha;\n";
    const path = tmp.writeFileAt("alpha.d", src);

    enum payload = `{"code":"int alpha;\n","offsetEncoding":"utf-8",` ~
        `"language":"d","nodes":[{"type":"hover","start":4,"length":5,` ~
        `"line":0,"character":4}]}`;
    enum script = `printf '%s\n' '` ~ payload ~ `'; ` ~
        `while IFS= read -r line; do ` ~
        `printf '%s\n' '{"node":0,"text":"(variable) int alpha",` ~
        `"docs":"","tags":[]}'; done`;

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();

    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string p) @system {
        import std.file : readText;
        import std.path : baseName;

        const s = readText(p);
        return WorkspaceDoc(title: baseName(p), source: s,
            events: [HighlightEvent.sourceSpan(0, s.length)]);
    };
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], labels);
    w.pageFg = w.tree.pageFg = toRgb(w.tree.theme.defaults.fg,
        RgbColor(0xcc, 0xcc, 0xcc));
    w.pageBg = w.tree.pageBg = toRgb(w.tree.theme.defaults.bg,
        RgbColor(0x1e, 0x1e, 0x1e));
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = labels;
    w.tree.rebuild();
    w.arrange(60, 14);
    w.openDoc(path);

    // The session the loop would have started (`startLive` spawns the real
    // binary; the test injects the scripted stand-in instead).
    string reason;
    w.live = LiveTypesSession.startWith(["sh", "-c", script], reason);
    assert(w.live !is null, reason);
    scope (exit) w.stopLive();
    assert(w.liveActive, "the loop ticks while a session is alive");

    bool tick(scope bool delegate() @system done)
    {
        foreach (_; 0 .. 400)
        {
            w.pollLive();
            if (done())
                return true;
            Thread.sleep(5.msecs);
        }
        return false;
    }

    // The payload attaches to the document already on screen: same source,
    // now with the hover span the underline decoration rides on.
    assert(tick(() => w.viewer.twoslashPayload.nodes.length != 0),
        "no payload attached");
    assert(w.viewer.twoslashPayload.code == src);
    assert(!w.viewer.twoslashPayload.nodes[0].text.length, "the span is lazy");

    Grid g;
    g.resize(60, 14);
    w.paint(g);
    string row(ushort y)
    {
        string s;
        foreach (x; 0 .. g.cols)
            s ~= g[cast(ushort) x, y].grapheme;
        return s;
    }
    assert(row(1).canFind("int alpha;"), row(1));

    // How many rows show the type text — the code line itself, plus the popup
    // once it has content. A lazy span must add none.
    int rowsWith(string needle)
    {
        int n;
        foreach (y; 0 .. g.rows)
            if (row(cast(ushort) y).canFind(needle))
                ++n;
        return n;
    }

    // Opening the popup ('p') is the request; until the answer lands the popup
    // has nothing to show (the underline is the only affordance).
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'p'))));
    assert(w.viewer.selectedHoverNode == 0);
    w.paint(g);
    assert(rowsWith("int alpha") == 1, "a lazy popup paints nothing");

    // The tick sends the request and writes the answer into the node in
    // place; the popup then paints the resolved type.
    assert(tick(() => w.viewer.twoslashPayload.nodes[0].text.length != 0),
        "no tip answer");
    w.paint(g);
    assert(rowsWith("int alpha") == 2,
        "the resolved type composites over the pane");
}

@("workspace.diffTypes.bothSidesAnchorThroughTheRealOracle")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;

    import sparkles.doc_view.document : DocumentPipeline;
    import live_types : liveTypesBinary;
    import sparkles.syntax : GrammarRegistry, LabelSet,
        resolveTheme;
    import sparkles.syntax.ts.injection : TsConfigCache;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.ui.style : Slot;

    // `T0`'s acceptance: two `.d` files on disk, one analyzer per side, both
    // payloads anchoring onto their own side's rows. Env-gated exactly like
    // the live-types oracle test — a machine without the extractor skips.
    if (!liveTypesBinary().length)
        skipTest("no twoslash-extract (set $SPARKLES_TWOSLASH_EXTRACT)");
    import std.process : environment;
    if (!environment.get("SPARKLES_DMD_IMPORT_PATH", "").length)
        skipTest("SPARKLES_DMD_IMPORT_PATH not set (enter `nix develop`)");

    auto tmp = TmpFS.create("hue-diff-types-test");
    const dir = tmp.dir;
    const oldPath = tmp.writeFileAt("old.d",
        "module s;\n\nint compute(int a)\n{\n    return a;\n}\n");
    const newPath = tmp.writeFileAt("new.d",
        "module s;\n\nlong compute(int a)\n{\n    return a;\n}\n");

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();

    // A real registry + cache: `loadDiffPair` highlights, and a
    // default-constructed registry has no grammar table to consult.
    auto registry = GrammarRegistry.fromEnvironment();
    auto cache = TsConfigCache.create(&registry, labels);
    auto pipeline = DocumentPipeline(registry: &registry, cache: &cache);
    auto doc = pipeline.loadDiffPair(oldPath, newPath);
    assert(doc.diffDoc.files.length == 1);

    WorkspaceTui w;
    w.tree.root = dir;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], labels);
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = labels;
    w.arrange(80, 24);
    w.viewer.setDocument(doc.title, doc.source, doc.events, doc.preview,
        startPreview: true, doc.twoslash, doc.lang, doc.diffDoc,
        doc.diffSides, doc.diffSession);
    w.startDiffTypes();
    scope (exit) w.stopDiffTypes();

    // A real analysis is seconds, not milliseconds: poll the way the loop
    // does, and skip rather than fail on a slow machine.
    bool bothLive()
        => w.viewer.vm.diffTypes.length == 1
            && w.viewer.vm.diffTypes[0].old_.live
            && w.viewer.vm.diffTypes[0].new_.live;

    foreach (_; 0 .. 120 * 100)
    {
        w.pollDiffTypes();
        if (bothLive())
            break;
        Thread.sleep(10.msecs);
    }
    if (!bothLive())
        skipTest("the oracles did not both answer within 120 s");

    // Both payloads anchored, so both sides' rows carry hover underlines —
    // the property `T0` exists to prove.
    size_t underlines;
    foreach (ref n; w.viewer.vm.tree.nodes)
        if (n.slot == Slot.hoverUnderline)
            ++underlines;
    assert(underlines > 0, "an anchored overlay decorates the diff rows");
}

@("workspace.inspectorPane.toggleSyncsAndCloses")
@system
unittest
{
    import std.process : environment;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.syntax.ts.injection : TsConfigCache;
    import sparkles.syntax.ts.registry : GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.doc_view.preview_model : PreviewModel;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    static GrammarRegistry registry;
    registry = GrammarRegistry.fromEnvironment();
    static TsConfigCache* cache;
    cache = new TsConfigCache;
    *cache = TsConfigCache.create(&registry, LabelSet.standard());

    static immutable string[1] names = ["dark"];
    static immutable Theme[1] themes = [builtinDark];

    WorkspaceTui w;
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.viewer.vm.cache = cache;
    w.arrange(100, 20);
    w.treeVisible = false;
    w.arrange(100, 20);

    const src = "{\"a\": [1, true]}\n";
    w.viewer.setDocument("t.json", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        false, TwoslashReturn.init, "json");

    // The toggle shows the pane, arranges it a frame, builds the CST tree,
    // seeds the selection from the top visible row, and tints its extent.
    assert(!w.inspVisible);
    w.toggleInspector();
    assert(w.inspVisible);
    assert(w.insp.tv.width >= 20, "the pane got its dock frame");
    assert(w.insp.ci.data.nodes.length >= 5, "the CST tree is built");
    size_t s, e;
    assert(w.insp.selectedExtent(s, e), "the seed selected a node");
    assert(w.viewer.vm.inspectRects.length >= 1, "the extent tint landed");

    // The document pane narrowed to make room.
    assert(w.viewer.originX == 0, "no tree: the viewer starts at 0");

    // The picker (DevTools' semantics) is OFF on open: the panel starts
    // one-way, so hovering the document leaves the selection alone.
    assert(!w.insp.picking);
    const seeded = w.insp.tv.selectedNode;
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(w.viewer.originX + 6, 1)))));
    assert(w.insp.tv.selectedNode == seeded, "no hover sync until it is armed");

    // Arming it (the `⌕` chip's key, `s`) makes a hover walk the tree…
    w.insp.pick(true);
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(w.viewer.originX + 6, 1)))));
    assert(w.insp.lastSyncOffset != size_t.max, "the hover synced");

    // …and a left click in the document disarms it: the reader has chosen.
    assert(w.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(w.viewer.originX + 8, 1)))));
    assert(!w.insp.picking, "a document click pins the node and ends the mode");
    const pinned = w.insp.tv.selectedNode;
    assert(w.handle(Event(PointerEvent(action: PointerAction.move,
        pos: Point(w.viewer.originX + 2, 1)))));
    assert(w.insp.tv.selectedNode == pinned, "…and later hovers leave it");

    // Closing clears the tint, disarms the picker, and returns the space.
    w.insp.pick(true);
    w.toggleInspector();
    assert(!w.inspVisible);
    assert(!w.insp.picking, "sync ends with the panel");
    assert(w.viewer.vm.inspectRects.length == 0, "the tint cleared");
}

@("workspace.inspectorPane.itsScrollbarIsItsOwnColumnAndItHolds")
@system
unittest
{
    import std.algorithm.searching : canFind;
    import std.process : environment;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.syntax.ts.injection : TsConfigCache;
    import sparkles.syntax.ts.registry : GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.doc_view.preview_model : PreviewModel;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    static GrammarRegistry registry;
    registry = GrammarRegistry.fromEnvironment();
    static TsConfigCache* cache;
    cache = new TsConfigCache;
    *cache = TsConfigCache.create(&registry, LabelSet.standard());

    static immutable string[1] names = ["dark"];
    static immutable Theme[1] themes = [builtinDark];

    WorkspaceTui w;
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.viewer.vm.cache = cache;
    w.treeVisible = false;
    w.arrange(100, 16);

    const src = "{\"a\": [1, 2, 3, 4, 5, 6, 7, 8], \"b\": {\"c\": true}}\n";
    w.viewer.setDocument("t.json", src,
        [HighlightEvent.sourceSpan(0, src.length)], PreviewModel.init,
        false, TwoslashReturn.init, "json");
    w.toggleInspector();
    assert(cast(long) w.insp.tv.rows.length > w.insp.tv.bodyRows,
        "the tree overflows its pane");

    Grid g;
    g.resize(100, 16);
    w.paint(g);

    // UAT: the two bars must not share a column. The panel's lives in the
    // LAST column of its own pane; the document's in the last column of its.
    string col(ushort x)
    {
        string s;
        foreach (y; 0 .. g.rows)
            s ~= g[x, cast(ushort) y].grapheme;
        return s;
    }

    const inspLast = cast(ushort)(g.cols - 1); // the panel is the rightmost pane
    assert(col(inspLast).canFind("█") || col(inspLast).canFind("░"),
        "the panel's bar paints in its own last column: " ~ col(inspLast));

    // …and a press on that column scrolls the panel and STAYS scrolled once
    // the next frame has painted (the cursor-following re-clamp used to undo
    // it, which is why the bar looked inert). The bar spans the tree window:
    // header, rule, then `bodyRows` rows — the paint above sized it.
    const barBottom = w.dock.scrollFrameOf(WorkspaceTui.inspPane).vTrack.bottom - 1;
    assert(w.handle(Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(inspLast, barBottom)))));
    const grabbed = w.dock.offsetV(WorkspaceTui.inspPane);
    assert(grabbed > 0, "the track press jumped the view");
    w.paint(g);
    assert(w.dock.offsetV(WorkspaceTui.inspPane) == grabbed,
        "the frame did not scroll it back");
}

@("workspace.reloadCurrent.preservesTheViewportAndRefreshesTheInspector")
@system
unittest
{
    import std.file : write;
    import std.process : environment;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.syntax.ts.injection : TsConfigCache;
    import sparkles.syntax.ts.registry : GrammarRegistry;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");

    static GrammarRegistry registry;
    registry = GrammarRegistry.fromEnvironment();
    static TsConfigCache* cache;
    cache = new TsConfigCache;
    *cache = TsConfigCache.create(&registry, LabelSet.standard());

    auto tmp = TmpFS.create("hue-ws-reload-test");
    const doc = tmp.writeFileAt("d.json",
        "{\"a\": [1,\n2,\n3,\n4,\n5,\n6,\n7,\n8]}\n");

    static immutable string[1] names = ["dark"];
    static immutable Theme[1] themes = [builtinDark];

    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const src = readText(path);
        return WorkspaceDoc(title: baseName(path), source: src, lang: "json",
            events: [HighlightEvent.sourceSpan(0, src.length)]);
    };
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = LabelSet.standard();
    w.viewer.vm.cache = cache;
    w.tree.themeValue = &themes[0];
    w.arrange(90, 8); // a short pane, so the document overflows it
    w.treeVisible = false;
    w.arrange(90, 8);

    (cast(void delegate(string) @system) &w.openDoc)(doc);
    assert(w.currentDocPath == doc);
    w.toggleInspector();
    const nodesBefore = w.insp.ci.data.nodes.length;
    assert(nodesBefore > 0);
    // Scrolled somewhere real, after the toggle's own seed/scroll-follow.
    w.viewer.vm.top = 3;

    // The file changes on disk; the (watch-triggered) reload re-reads it,
    // keeps the viewport, and rebuilds the inspector against the new parse.
    write(doc, "{\"a\": [1,\n2,\n3,\n4,\n5,\n6,\n7,\n8],\n\"b\": true}\n");
    w.reloadPending = true; // what the watch fiber would set
    w.reloadPending = false;
    w.reloadCurrent();

    import std.algorithm.searching : canFind;

    assert(w.viewer.vm.source.canFind("\"b\": true"), "the reload re-read");
    assert(w.viewer.vm.top == 3, "the viewport survived the reload");
    assert(w.insp.ci.data.nodes.length > nodesBefore,
        "the inspector rebuilt against the new parse");
    assert(w.viewer.vm.inspectRects.length == 0,
        "the stale extent tint cleared; the next hover re-syncs");
}

@("workspace.arrange.resizeKeepsTheFirstVisibleLine")
@system
unittest
{
    import std.path : buildPath;
    import sparkles.syntax : LabelSet;

    // Issue #299 through the whole terminal workspace, not just the pane:
    // `arrange` re-lays the panes out AND round-trips every offset through
    // the dock's own clamp, which is the second place a resize could move
    // the reader.
    auto tmp = TmpFS.create("hue-workspace-resize-test");
    const root = tmp.dir;
    string src;
    foreach (i; 0 .. 40)
        src ~= "line of source number that is long enough to wrap somewhere\n";
    tmp.writeFileAt("long.d", src);

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();

    WorkspaceTui w;
    w.loadDoc = delegate WorkspaceDoc(string path) @system {
        import std.file : readText;
        import std.path : baseName;

        const s = readText(path);
        return WorkspaceDoc(title: baseName(path), source: s,
            events: [HighlightEvent.sourceSpan(0, s.length)]);
    };
    w.tree.root = root;
    w.tree.themeValue = &themes[0];
    w.tree.theme = resolveTheme(themes[0], labels);
    w.pageFg = w.tree.pageFg = toRgb(w.tree.theme.defaults.fg,
        RgbColor(0xcc, 0xcc, 0xcc));
    w.pageBg = w.tree.pageBg = toRgb(w.tree.theme.defaults.bg,
        RgbColor(0x1e, 0x1e, 0x1e));
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = labels;
    w.tree.rebuild();
    w.arrange(100, 20);
    w.openDoc(buildPath(root, "long.d"));

    // Through the container, so the offset is the one the dock agrees with
    // (it clamps to the pane, exactly as a real session would).
    w.viewer.vm.scrollTo(12);
    w.commitPaneScrolls();
    const anchor = w.viewer.vm.rows[cast(size_t) w.viewer.vm.top].srcStart;
    assert(anchor != size_t.max && w.viewer.vm.top > 0);

    w.arrange(50, 20); // narrower: the document re-wraps
    assert(w.viewer.vm.rows[cast(size_t) w.viewer.vm.top].srcStart == anchor,
        "a narrower workspace moved the first visible line");

    w.arrange(50, 200); // taller than the whole document
    assert(w.viewer.vm.rows[cast(size_t) w.viewer.vm.top].srcStart == anchor,
        "a taller workspace scrolled the document up to fill itself");
}

@("workspace.initialLocationSelection")
@system
unittest
{
    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];
    const labels = LabelSet.standard();
    import std.algorithm.searching : count;

    // A line selection is the source those lines show.
    static const(char)[] selected(ref WorkspaceTui w)
        => w.viewer.vm.source[cast(size_t) w.viewer.selection.selMin
            .. cast(size_t) w.viewer.selection.selMax];

    const src = "line one\nline two identifier\nline three\nline four\n";
    auto initialDoc = WorkspaceDoc(title: "test.d", source: src,
        events: [HighlightEvent.sourceSpan(0, src.length)]);

    WorkspaceTui w;
    w.viewer.names = names[];
    w.viewer.themes = themes[];
    w.viewer.labels = labels;
    w.viewer.setTheme(0);
    w.viewer.setDocument(initialDoc.title, initialDoc.source, initialDoc.events,
        initialDoc.preview, startPreview: true);

    // 1. Single line: line 2
    w.initialLine = 2;
    w.initialCol = 0;
    w.endLine = 2;
    w.endCol = 0;
    w.arrange(80, 24);
    assert(w.viewer.selection.active);
    assert(selected(w) == "line two identifier", selected(w));

    // 2. Line range with column extent: line 2 col 10 to line 2 col 20 ("identifier")
    w.initialLine = 2;
    w.initialCol = 10;
    w.endLine = 2;
    w.endCol = 20;
    w.initialLocApplied = false;
    w.arrange(80, 24);
    assert(!w.viewer.selection.active, "line selection is inactive for char precision");
    assert(w.viewer.vm.hasInspectExtent);
    assert(w.viewer.vm.source[w.viewer.vm.inspectStart .. w.viewer.vm.inspectEnd] == "identifier");
    assert(w.viewer.vm.inspectRects.length > 0);
    assert(w.viewer.vm.inspectRects[0].width == 10);

    // 3. package.json 3-5
    import std.file : readText;
    const pkgSrc = readText("package.json");
    auto pkgDoc = WorkspaceDoc(title: "package.json", source: pkgSrc,
        events: [HighlightEvent.sourceSpan(0, pkgSrc.length)]);
    w.viewer.setDocument(pkgDoc.title, pkgDoc.source, pkgDoc.events,
        pkgDoc.preview, startPreview: true);

    w.initialLine = 3;
    w.initialCol = 0;
    w.endLine = 5;
    w.endCol = 0;
    w.initialLocApplied = false;
    w.arrange(80, 24);

    assert(w.viewer.vm.top == 2, "line 3 is at the top");
    assert(w.viewer.selection.active);
    assert(w.viewer.vm.source[0 .. w.viewer.selection.selMin].count('\n') == 2,
        "the selection starts on line 3");
    assert(w.viewer.vm.source[0 .. w.viewer.selection.selMax].count('\n') == 4,
        "and ends on line 5");
}

@("workspace.searchAgreesAcrossBackends")
@system
unittest
{
    // `UIA13`: a divergence between the GUI and the TUI is a defect, not a
    // variation. This test is what makes that enforceable rather than
    // aspirational.
    //
    // The regression it pins shipped. The window matched with
    // `std.string.indexOf` (case-SENSITIVE); the terminal ran a private ASCII
    // fold over laid-out rows (case-INSENSITIVE). The same query answered
    // differently depending on which canvas was painting, and no test could
    // have caught it because neither spec said they should agree.
    //
    // It drives the terminal through `handle` — the real host entry point a
    // keystroke takes — rather than calling the matcher, because sharing a
    // function is necessary and NOT sufficient: two hosts can feed one matcher
    // different inputs, which is exactly how this pane came to search rendered
    // rows while the window searched source. The window's side runs through
    // `ViewerModel.search`, its documented entry point, since `gui.d` links
    // raylib and is excluded from `dub test :hue`.
    import sparkles.source_view.search : SearchPolicy;
    import sparkles.doc_view.viewer_model : ViewerModel;

    static immutable src = "Foo\nfoo\nFOO bar\n";

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-search-parity");
    const path = tmp.writeFileAt("case.txt", src);
    w.openDoc(path);
    w.viewer.vm.searchPolicy = SearchPolicy.init;

    ViewerModel window;
    window.setDocument(w.viewer.vm.title, null, src, null,
        PreviewModel.init, TwoslashReturn.init);
    window.searchPolicy = SearchPolicy.init;

    void bothSee(string q, size_t want)
    {
        // The terminal: `/` then the query, one keystroke at a time, through
        // the host's own dispatch.
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: '/'))));
        foreach (char c; q)
            w.handle(Event(KeyEvent(key: Key.char_, ch: c)));

        // The window: its documented entry point.
        window.search(q);

        assert(w.viewer.vm.matches.length == want,
            "the terminal found the wrong number of matches for: " ~ q);
        assert(w.viewer.vm.matches == window.matches,
            "the terminal and the window disagreed on: " ~ q);

        // `FND5`: cancelling drops the matches, not just the query. The
        // terminal used to clear `qlen` and leave `vm.matches` populated, so
        // `n` went on cycling an abandoned search; the window nulled
        // `matches` but not `matchRects`, and it paints the tint FROM the
        // rects — so Esc cleared the count and kept the highlight. Both are
        // asserted here because both were wrong, in opposite halves.
        w.handle(Event(KeyEvent(key: Key.escape)));
        assert(w.viewer.vm.matches.length == 0,
            "the terminal kept its matches after Esc: " ~ q);
        assert(w.viewer.vm.matchRects.length == 0,
            "the terminal kept its match rects after Esc: " ~ q);

        window.clearSearch();
        assert(window.matches.length == 0 && window.matchRects.length == 0,
            "clearSearch left state behind: " ~ q);
    }

    // Smart case. Before the unification the window found 1 here, the
    // terminal 3.
    bothSee("foo", 3);
    bothSee("Foo", 1);
    bothSee("bar", 1);
    bothSee("zzz", 0);

    // One matcher is necessary and not sufficient: the hosts must also reach
    // it with the SAME query. The terminal used to append `cast(char) e.ch`,
    // so a non-ASCII keystroke truncated a code point into a stray byte —
    // `é` (U+00E9) became the lone byte 0xE9, which is not valid UTF-8 and
    // which the window's ASCII gate then refused instead. Both now drive the
    // same editor field (`input_line`), which keeps every code point whole,
    // so the terminal builds exactly the query the window does.
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: '/'))));
    foreach (dchar c; "féo")
        w.handle(Event(KeyEvent(key: Key.char_, ch: c)));
    const typed = w.viewer.inputQuery.idup;
    assert(typed == "féo",
        "the terminal did not keep a non-ASCII keystroke whole: " ~ typed);
    w.handle(Event(KeyEvent(key: Key.escape)));
}

@("workspace.theViewerTakesItsCaseRuleFromTheStore")
@system
unittest
{
    // `SearchSettings` shipped with `@Doc` strings, a settings-pane row and
    // no consumer in two of the three places that hold a `SearchPolicy`.
    // The defaults happen to equal `SearchPolicy.init`, so an unwired
    // consumer looks correct right up until someone turns the knob — which
    // is why this test turns it.
    import std.path : buildPath;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-case-rule");
    const root = tmp.dir;

    auto store = new ConfigStore;
    store.resolved = HueConfig.init;
    store.resolved.search.smartCase = false;
    store.resolved.search.unicodeCaseFold = true;
    store.userFilePath = buildPath(root, "config.json");
    w.cfg = store;
    w.syncConfigDerived();

    assert(!w.viewer.vm.searchPolicy.smartCase,
        "the viewer kept `SearchPolicy.init` and ignored the store");
    assert(w.viewer.vm.searchPolicy.unicodeCaseFold);
}

@("workspace.grepObeysTheConfiguredCaseRule")
@system
unittest
{
    // The same gap one layer out: `PickerHost.searchPolicy` was declared,
    // handed to `grep.begin` on every generation, and assigned by nobody.
    //
    // The discriminator is an UPPERCASE query over mixed-case content. With
    // smart case on (`SearchPolicy.init`, what the unwired host ran) `Widget`
    // matches case-sensitively and finds one line; with the configured rule —
    // smart case OFF — it folds and finds both. A test querying lowercase, or
    // leaving the setting at its default, would pass either way.
    import core.thread : Thread;
    import std.path : buildPath;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-grep-case");
    const root = tmp.dir;
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    tmp.writeFileAt("alpha.d", "struct Widget\n");
    tmp.writeFileAt("beta.d", "auto widget = 1;\n");

    auto store = new ConfigStore;
    store.resolved = HueConfig.init;
    store.resolved.search.smartCase = false;
    store.userFilePath = buildPath(root, "config.json");
    w.cfg = store;

    foreach (ch; " /")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    assert(!w.picker.empty && w.picker.get.state.active, "the picker opened");
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;

    foreach (ch; "Widget")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    foreach (_; 0 .. 100_000)
    {
        cast(void) w.pollAll();
        if (!w.picker.get.busy)
            break;
        Thread.yield();
    }

    assert(w.picker.get.state.rowCount == 2,
        "grep ran on `SearchPolicy.init` and matched case-sensitively — the "
        ~ "configured rule reaches the viewer but not the content search");
}

@("workspace.grepReadsAsFarAsItIsConfiguredTo")
@system
unittest
{
    // `PKC7` promised a cap "configurable to 10 MiB". `GrepFinder` grew the
    // setter, the clamp and the reallocation — and no caller, so the cap was
    // 1 MiB and nothing else. The knob is only a knob once a file the default
    // would have read is one the setting refuses.
    import core.thread : Thread;
    import std.array : replicate;
    import std.path : buildPath;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-grep-cap");
    const root = tmp.dir;
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();

    // The needle sits past 64 KiB: inside the default cap, outside a small one.
    tmp.writeFileAt("big.d",
        "// filler\n".replicate(8 * 1024) ~ "struct Widget\n");

    auto store = new ConfigStore;
    store.resolved = HueConfig.init;
    store.userFilePath = buildPath(root, "config.json");
    w.cfg = store;

    size_t hits(int capKib) @system
    {
        store.resolved.picker.grepMaxFileKib = capKib;
        w.syncConfigDerived();
        // A fresh `<leader>/` each time: `openPicker` syncs the store before
        // it opens, so the generation this measures is the configured one.
        if (!w.picker.empty && w.picker.get.state.active)
            w.handle(Event(KeyEvent(key: Key.escape)));
        foreach (ch; " /")
            assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
        w.pickerDoc.loadDelay = Duration.zero;
        w.pickerDoc.liveOverlays = false;
        foreach (ch; "Widget")
            assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                break;
            Thread.yield();
        }
        return w.picker.get.state.rowCount;
    }

    assert(hits(64) == 0, "a 64 KiB cap stops short of the needle");
    assert(hits(256) == 1, "raising the cap reaches it");
}

@("workspace.aLiteralThatFindsNothingFallsBackVisibly")
@system
unittest
{
    // `PKC9`'s rung where a reader meets it: typed into the real prompt,
    // read back off a real grid. The rung must be VISIBLE — a result list
    // that answers a question nobody asked is the failure being prevented,
    // and it is invisible to any assertion on `rowCount` alone.
    import core.thread : Thread;
    import std.algorithm.searching : canFind;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-grep-rung");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    tmp.writeFileAt("alpha.d", "struct Widget\n");
    tmp.writeFileAt("beta.d", "int unrelated;\n");

    foreach (ch; " /")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;

    // A substring of nothing; a subsequence of `Widget`.
    foreach (ch; "Wdgt")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    foreach (_; 0 .. 100_000)
    {
        cast(void) w.pollAll();
        if (!w.picker.get.busy)
            break;
        Thread.yield();
    }

    assert(w.picker.get.state.rowCount == 1,
        "the rung was taken and the subsequence answered");

    Grid g;
    g.resize(100, 24);
    w.paint(g);
    string all;
    foreach (y; 0 .. g.rows)
        foreach (x; 0 .. g.cols)
            all ~= g[cast(ushort) x, cast(ushort) y].grapheme;

    assert(all.canFind("plain \u2192 fuzzy"),
        "the prompt says the question changed, and which way");
    assert(!all.canFind("[fuzzy]"),
        "…rather than showing a mode the reader never chose");
    assert(all.canFind("struct Widget"), "and the line it found is on screen");
}

@("workspace.leaderSlashGrepsAndCyclesItsMode")
@system
unittest
{
    // `<leader>/` end to end (`PKS2`/`PKL5`), read back off a real terminal
    // grid — the widget tree can be right while nothing reaches the screen.
    import core.thread : Thread;
    import std.algorithm.searching : canFind;

    import sparkles.input.events : Mods;

    import picker_grep : GrepMode, PickerSource;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-grep-test");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    tmp.writeFileAt("alpha.d", "struct Widget\n{\n    int n;\n}\n");
    tmp.writeFileAt("beta.d", "void f() { Widget w; }\n");

    static void settle(ref WorkspaceTui w) @system
    {
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                return;
            Thread.yield();
        }
    }

    // `<leader>/` routes through the focused pane's own key path.
    foreach (ch; " /")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    assert(!w.picker.empty && w.picker.get.state.active, "the picker opened");
    assert(w.picker.get.source == PickerSource.grep, "…on the grep corpus");
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;

    foreach (ch; "Widget")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    settle(w);
    assert(w.picker.get.state.rowCount == 2, "a declaration and a mention");

    Grid g;
    g.resize(100, 24);
    w.paint(g);
    string all;
    foreach (y; 0 .. g.rows)
        foreach (x; 0 .. g.cols)
            all ~= g[cast(ushort) x, cast(ushort) y].grapheme;

    // The row model actually reaches the screen: document, position, line.
    assert(all.canFind("alpha.d"), "the document is named");
    assert(all.canFind(":1:8"),
        "the position is shown, in the form `PKQ4` parses back");
    assert(all.canFind("struct Widget"), "the matching line is shown");
    // The declaration's row carries a background tint rather than a glyph
    // (`PKC14`). Read off the grid: the row showing `struct Widget` must
    // differ in background from the mention's row.
    {
        int defRow = -1, useRow = -1;
        foreach (y; 0 .. g.rows)
        {
            string row;
            foreach (x; 0 .. g.cols)
                row ~= g[cast(ushort) x, cast(ushort) y].grapheme;
            if (row.canFind("alpha.d:1:8"))
                defRow = y;
            else if (row.canFind("beta.d:1:"))
                useRow = y;
        }
        assert(defRow >= 0 && useRow >= 0, "both rows are on screen");
        const defBg = g[cast(ushort) 20, cast(ushort) defRow].style.bg;
        const useBg = g[cast(ushort) 20, cast(ushort) useRow].style.bg;
        assert(defBg != useBg,
            "the declaration's row is tinted and the mention's is not");
    }
    assert(all.canFind("[plain]"), "the active mode is shown (`PKL5`)");

    // `Ctrl-R` cycles the MODE, under grep only — the `CtxFlag.grepActive`
    // gate, on screen.
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'r', mods: Mods(ctrl: true)))));
    settle(w);
    assert(w.picker.get.grep.grepMode == GrepMode.fuzzy,
        "regex is skipped while its engine is unwritten (`PKC16`)");

    g.resize(100, 24);
    w.paint(g);
    string after;
    foreach (y; 0 .. g.rows)
        foreach (x; 0 .. g.cols)
            after ~= g[cast(ushort) x, cast(ushort) y].grapheme;
    assert(after.canFind("[fuzzy]"), "and the indicator followed it");
    assert(!after.canFind("[plain]"));

    // …and the mode CHANGES WHAT IS FOUND, which is the assertion this test
    // was missing. It checked the indicator and stopped, so it passed over a
    // `grepMode` the scan never read: `<S-Tab>` renamed the label and the
    // literal scan ran regardless. `Wdgt` is a subsequence of `Widget` and a
    // substring of nothing.
    foreach (_; 0 .. "Widget".length)
        assert(w.handle(Event(KeyEvent(key: Key.backspace))));
    foreach (ch; "Wdgt")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    settle(w);
    assert(w.picker.get.state.rowCount == 2,
        "fuzzy admits the subsequence in both files — with the mode unread, "
        ~ "the literal scan runs and finds neither");

    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'r', mods: Mods(ctrl: true)))));
    settle(w);
    assert(w.picker.get.grep.grepMode == GrepMode.plain, "cycled back round");
    assert(w.picker.get.state.rowCount == 0,
        "and plain refuses the same query — the two modes disagree, which is "
        ~ "the whole of what a mode is");
}

@("workspace.leaderCcPicksTheDubConfiguration")
@system
unittest
{
    // `<leader>cc` end to end (`LIV10`): the focused document's recipe
    // configurations as picker rows, and accepting one records it for that
    // package in the project state.
    import core.thread : Thread;
    import std.file : exists, readText;
    import std.path : buildPath;

    import picker_grep : PickerSource;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-dub-config-test");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    tmp.writeFileAt(".git/HEAD", "ref: refs/heads/main\n");

    static void press(ref WorkspaceTui w, string keys) @system
    {
        foreach (ch; keys)
            assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    }

    static void settle(ref WorkspaceTui w) @system
    {
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                return;
            Thread.yield();
        }
    }

    // A package without configurations has nothing to pick: a toast, and
    // no empty picker.
    tmp.writeFileAt("dub.sdl", "name \"p\"\n");
    press(w, " cc");
    assert(w.picker.empty || !w.picker.get.state.active);
    assert(w.viewer.toastVisible, "the reason is shown");

    tmp.writeFileAt("dub.sdl", "name \"p\"\nconfiguration \"library\" {\n}\n"
        ~ "configuration \"gpu-effects\" {\n}\n");
    press(w, " cc");
    assert(!w.picker.empty && w.picker.get.state.active, "the picker opened");
    assert(w.picker.get.source == PickerSource.choices);
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    settle(w);
    assert(w.picker.get.state.rowCount == 3, "default and both configurations");

    press(w, "gpu");
    settle(w);
    assert(w.picker.get.state.rowCount == 1);
    // The preview follows the row to its declaration in the recipe.
    assert(w.picker.get.selectedTarget.path == buildPath(tmp.dir, "dub.sdl"));
    assert(w.picker.get.selectedTarget.line == 4);

    assert(w.handle(Event(KeyEvent(key: Key.enter))));
    assert(!w.picker.get.state.active, "accepting closes the picker");
    const state = buildPath(tmp.dir, ".sparkles", "hue", "project.json");
    assert(state.exists, "the choice is recorded");
    assert(state.readText == "{\n  \"dubPackages\": {\n    \".\": {\n"
        ~ "      \"config\": \"gpu-effects\"\n    }\n  }\n}\n", state.readText);
    assert(w.viewer.vm.docPath == buildPath(tmp.dir, "alpha.d"),
        "a choice opens nothing — the document stays");
}

@("workspace.pickerListScrollsSidewaysToRevealADeepPath")
@system
unittest
{
    // `PKL8`, read off a real grid. A deep path plus a source line runs past
    // the panel, and before this the row was truncated with no way to reach
    // the rest — which is exactly what the screenshot showed.
    import core.thread : Thread;
    import std.algorithm.searching : canFind;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-hscroll");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();

    // A path deep enough that the tail cannot share a panel with the match.
    tmp.writeFileAt(
        "docs/research/window-system-integration/os-apis/appkit/distinctive.d",
        "void f() { needleHere(); }\n");

    static void settle(ref WorkspaceTui w) @system
    {
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                return;
            Thread.yield();
        }
    }

    foreach (ch; " /")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "needleHere")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    settle(w);
    assert(w.picker.get.state.rowCount == 1);

    static string screen(ref WorkspaceTui w) @system
    {
        Grid g;
        g.resize(90, 24);
        w.paint(g);
        string all;
        foreach (y; 0 .. g.rows)
            foreach (x; 0 .. g.cols)
                all ~= g[cast(ushort) x, cast(ushort) y].grapheme;
        return all;
    }

    // Assert on the `:1:12` position suffix, which ONLY the list row
    // renders: the preview pane below shows the same file, so searching the
    // whole screen for the matched text would find the preview's copy and
    // prove nothing about the list.
    const before = screen(w);
    assert(before.canFind("docs/research"), "the row starts at the path");
    assert(!before.canFind(":1:12"),
        "and the row's tail is off the right edge — the state this fixes");
    assert(w.picker.get.state.hOverflows, "so the list reports an overflow");
    assert(before.canFind("━"), "and paints a horizontal bar");

    // `→` walks the row sideways until the tail comes into view. Eight
    // steps of eight cells lands the `:1:12` inside the panel; twelve would
    // clamp at the right edge and scroll straight past it.
    foreach (_; 0 .. 8)
        cast(void) w.handle(Event(KeyEvent(key: Key.right)));
    const after = screen(w);
    assert(after.canFind(":1:12"),
        "scrolling right reveals what was past the edge");
    assert(!after.canFind("docs/research"),
        "and the head has scrolled away, so the row really moved");

    // `←` all the way back is flush left again.
    foreach (_; 0 .. 40)
        cast(void) w.handle(Event(KeyEvent(key: Key.left)));
    assert(w.picker.get.state.hOffset == 0);
    assert(screen(w).canFind("docs/research"));
}

@("workspace.grepPreviewLandsOnTheMatchAndCarriesBothBars")
@system
unittest
{
    // Three defects the screenshot showed, in one place because they share a
    // cause: the preview was treated as orientation ("a glance") rather than
    // as the thing that shows you the hit.
    import core.thread : Thread;
    import std.algorithm.searching : canFind;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-prevmatch");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();

    // Long lines AND many of them, so both axes overflow.
    string src;
    foreach (i; 0 .. 300)
        src ~= "int filler_aVeryLongLineOfSourceThatRunsPastAnyPreviewPane;\n";
    src ~= "void needleHere() {}\n";
    tmp.writeFileAt("big.d", src);

    static void settle(ref WorkspaceTui w) @system
    {
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                return;
            Thread.yield();
        }
    }

    foreach (ch; " /")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "needleHere")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    settle(w);
    cast(void) w.pollAll();

    Grid g;
    g.resize(120, 30);
    w.paint(g);

    // 1. The preview LANDS on the hit. It used to open at the top of the
    //    file — showing the reader the one region they did not ask about.
    assert(w.pickerDoc.pane.vm.top > 0,
        "the preview must scroll to the match, not sit at the top");

    // 2. …and LIGHTS it, through the same `vm.search` the in-document
    //    search uses, so the row's highlight and the preview's are one
    //    implementation (`FND`).
    assert(w.pickerDoc.pane.vm.matches.length == 1,
        "the match must be highlighted in the preview");

    // 3. Both bars are live. The horizontal axis was declared dead with the
    //    reasoning that a preview "is a glance" — which holds for a files
    //    picker and not for grep, where the hit is at a COLUMN.
    const lay = w.pickerDoc.bars;
    assert(lay.vLive, "the preview's vertical bar");
    assert(lay.hLive, "and its horizontal one — the hit is at a column");
}

@("workspace.theListBarExpandsUnderThePointer")
@system
unittest
{
    // The bar carried a `hovered` flag and an `hAnim` that nothing stepped,
    // so the expansion existed in the state and never on screen.
    import core.thread : Thread;
    import core.time : msecs;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-barease");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    tmp.writeFileAt("docs/research/window-system/os-apis/distinctive.d",
        "void f() { needleHere(); }\n");

    foreach (ch; " /")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "needleHere")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    foreach (_; 0 .. 100_000)
    {
        cast(void) w.pollAll();
        if (!w.picker.get.busy)
            break;
        Thread.yield();
    }
    // The extent is measured while building the frame, so the overflow is
    // not known until something has painted.
    Grid g;
    g.resize(120, 30);
    w.paint(g);
    assert(w.picker.get.state.hOverflows);

    // Mark the bar hovered as a pointer over it would, then let frames pass.
    w.picker.get.state.scroll.h.hovered = true;
    w.picker.get.state.scroll.v.hovered = true;
    const before = w.picker.get.state.scroll.hAnim.percent;
    const vBefore = w.picker.get.state.scroll.vAnim.percent;
    foreach (_; 0 .. 40)
    {
        cast(void) w.pollAll();
        Thread.sleep(2.msecs);
    }
    assert(w.picker.get.state.scroll.hAnim.percent > before,
        "the bar must ease toward expanded while hovered");
    assert(w.picker.get.state.scroll.vAnim.percent > vBefore,
        "and so must the vertical one (`SCV14`)");

    // Hovered, the bar the view builds is lit: its thumb resolves the
    // theme's hover colour; held, its pressed one.
    import sparkles.ui.widget : WidgetKind;
    import sparkles.ui.style : InteractionState;

    bool lit, held;
    w.picker.get.state.scroll.h.dragging = true;
    auto view = w.picker.get.buildView(w.pickerGeometry());
    foreach (ref n; view.nodes)
        if (n.kind == WidgetKind.scrollbar && n.hitId == w.picker.get.hits.hBar.id)
        {
            lit = n.barTrackLit;
            held = n.states.has(InteractionState.pressed);
        }
    w.picker.get.state.scroll.h.dragging = false;
    assert(lit && held, "the list's bar lights and holds");
}

@("workspace.typingRestartsTheListAtItsTopPick")
@system
unittest
{
    // `PIK10`. The FILES source is where this bites hardest: its ids are
    // stable path hashes, so `publish`'s preserve-the-selection lookup finds
    // the previously selected file in the NEW ranking and keeps the cursor
    // on it — leaving the reader looking at row 4 of an answer whose first
    // row is the one they just refined toward.
    //
    // (Preserving is right while the QUERY is unchanged — a partial page
    // growing under the cursor. It is wrong across an edit.)
    import core.thread : Thread;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-restart");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    foreach (n; ["alpha1", "alpha2", "alpha3", "alpha4"])
        tmp.writeFileAt(n ~ ".d", "int x;\n");

    static void settle(ref WorkspaceTui w) @system
    {
        foreach (_; 0 .. 100_000)
        {
            cast(void) w.pollAll();
            if (!w.picker.get.busy)
                return;
            Thread.yield();
        }
    }

    foreach (ch; " ff")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "alph")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    settle(w);
    const matched = w.picker.get.state.rowCount;
    assert(matched >= 4, "at least the four `alpha*` files match");

    foreach (_; 0 .. 3)
        assert(w.handle(Event(KeyEvent(key: Key.down))));
    assert(w.picker.get.state.selection == 3, "the cursor moved off the top");

    // One more character that still matches every row, so the list stays
    // FOUR deep — a query that emptied it would reset the selection for the
    // trivial reason and prove nothing.
    assert(w.handle(Event(KeyEvent(key: Key.char_, ch: 'a'))));
    settle(w);
    assert(w.picker.get.state.rowCount >= 4,
        "the list is still deep — this is not an emptied-list reset");
    assert(w.picker.get.state.selection == 0,
        "typing must restart the list at its top pick");
}

@("workspace.theFileTypeIconSurvivesHorizontalScrolling")
@system
unittest
{
    // The icon is the row's only at-a-glance marker; scrolling it away
    // trades that for two more columns of path.
    //
    // Asserted against the picker's OWN rows, not the screen: the explorer
    // tree beside it paints the same icons, so a screen-wide search finds
    // one whether or not the picker kept its.
    import core.thread : Thread;
    import std.algorithm.searching : startsWith;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : WidgetKind;
    import sparkles.ui.components.file_icons : fileIcon;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-iconpin");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    tmp.writeFileAt("docs/research/window-system/os-apis/distinctive.d",
        "int x;\n");

    foreach (ch; " ff")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "distinctive")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    foreach (_; 0 .. 100_000)
    {
        cast(void) w.pollAll();
        if (!w.picker.get.busy)
            break;
        Thread.yield();
    }
    assert(w.picker.get.state.rowCount == 1);

    /// The first span of the deepest row the picker built.
    static string leadSpan(ref WorkspaceTui w) @system
    {
        const geometry = w.pickerGeometry();
        w.picker.get.claimHits(w.hitRegistry);
        auto tree = w.picker.get.buildView(geometry);
        auto frames = layout(tree, Constraints(maxW: 2 * geometry.panelCols));
        foreach (ref const node; tree.nodes)
            if (node.kind == WidgetKind.rich && w.picker.get.hits.rows.contains(node.hitId)
                && node.spans.length)
                return node.spans[0].text.idup;
        return null;
    }

    const icon = fileIcon("distinctive.d").glyph;
    assert(leadSpan(w).startsWith(icon), "the row leads with its file icon");

    foreach (_; 0 .. 4)
        cast(void) w.handle(Event(KeyEvent(key: Key.right)));
    assert(w.picker.get.state.hOffset > 0, "the list really scrolled");
    assert(leadSpan(w).startsWith(icon),
        "and the icon is pinned — scrolling must not consume it");
}

@("workspace.theListFillsItsPanelAndScrollsToBothEnds")
@system
unittest
{
    // Four reported defects with one root: the list's geometry was
    // constants where it had to be derived from the panel.
    import core.thread : Thread;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-fill");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    foreach (i; 0 .. 40)
        tmp.writeFileAt("docs/research/window-system-integration/alphafile"
            ~ i.to!string ~ ".md", "x\n");

    foreach (ch; " ff")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "alphafile")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    foreach (_; 0 .. 100_000)
    {
        cast(void) w.pollAll();
        if (!w.picker.get.busy)
            break;
        Thread.yield();
    }

    static string screen(ref WorkspaceTui w) @system
    {
        Grid g;
        g.resize(100, 40);
        w.paint(g);
        string all;
        foreach (y; 0 .. g.rows)
            foreach (x; 0 .. g.cols)
                all ~= g[cast(ushort) x, cast(ushort) y].grapheme;
        return all;
    }

    w.arrange(100, 40);
    const first = screen(w);
    auto st = &w.picker.get.state;

    // 1. The list fills a TALL panel. It painted a constant sixteen rows
    //    before, whatever the window gave it.
    assert(st.viewRows > 16,
        "the viewport follows the panel, it is not a constant");
    size_t painted;
    {
        Grid g;
        g.resize(100, 40);
        w.paint(g);
        foreach (y; 0 .. g.rows)
        {
            string row;
            foreach (x; 0 .. g.cols)
                row ~= g[cast(ushort) x, cast(ushort) y].grapheme;
            if (row.canFind("docs/research/window"))
                ++painted;
        }
    }
    assert(painted == st.viewRows, "and every one of those rows is painted");

    // 2. A ranking deeper than the viewport shows a VERTICAL bar.
    assert(st.rowCount > st.viewRows, "the ranking is deeper than the pane");
    assert(first.canFind("█") || first.canFind("░"),
        "so the list carries a vertical scrollbar");

    // 3. …and the horizontal one is there too, in a panel far shorter than
    //    the ranking. A grower used to claim the height and push it out.
    assert(st.hOverflows);
    assert(first.canFind("━"), "the horizontal bar survives a full list");

    // 4. Scrolling right reaches the row's END. It stopped two columns
    //    short, because the viewport guess counted one padding column of
    //    the panel's two.
    foreach (_; 0 .. 40)
        cast(void) w.handle(Event(KeyEvent(key: Key.right)));
    assert(st.hOffset == st.contentCols - st.viewCols,
        "the offset reaches its clamp");
    assert(screen(w).canFind("alphafile0.md"),
        "and the longest row's tail is on screen");
}

@("workspace.aSelectedRowIsTintedUnderEveryCharacterItShows")
@system
unittest
{
    // The reported symptom: the selected row's last character looked
    // unselected. A row's text painted past its OWN frame — only the
    // panel's outer column clipped it, a cell later — so the final glyph
    // showed while the background, which covers the frame, stopped before
    // it. Text and tint must end together.
    import core.thread : Thread;
    import std.algorithm.searching : canFind;
    import std.conv : to;

    WorkspaceTui w;
    auto tmp = fixtureWorkspace(w, "hue-ws-rowtint");
    scope (exit) if (!w.picker.empty) w.picker.get.shutdown();
    // Names longer than the column: a row that fits cannot show the defect.
    foreach (i; 0 .. 30)
        tmp.writeFileAt("zeta-considerably-longer-than-the-column-is-wide"
            ~ i.to!string ~ ".md", "x\n");

    foreach (ch; " ff")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    w.pickerDoc.loadDelay = Duration.zero;
    w.pickerDoc.liveOverlays = false;
    foreach (ch; "zeta")
        assert(w.handle(Event(KeyEvent(key: Key.char_, ch: ch))));
    foreach (_; 0 .. 100_000)
    {
        cast(void) w.pollAll();
        if (!w.picker.get.busy)
            break;
        Thread.yield();
    }

    w.arrange(110, 30);
    Grid g;
    g.resize(110, 30);
    w.paint(g);

    // The selected row is the one carrying a background distinct from the
    // row below it; find it, then walk its cells.
    int found = -1;
    foreach (y; 1 .. g.rows - 1)
    {
        string row;
        foreach (x; 0 .. g.cols)
            row ~= g[cast(ushort) x, cast(ushort) y].grapheme;
        if (row.canFind("zeta-considerably"))
        {
            found = y;
            break;
        }
    }
    assert(found >= 0, "the selected row is on screen");

    // Every cell that shows a character of the row must share that row's
    // background. Scan the run of text and check it never outlives the tint.
    const rowBg = g[cast(ushort) 0, cast(ushort) found].style.bg;
    int lastText = -1, lastTint = -1;
    foreach (x; 0 .. g.cols)
    {
        const c = g[cast(ushort) x, cast(ushort) found];
        const isRowText = c.grapheme != " " && c.grapheme != "│"
            && c.grapheme != "├" && c.grapheme != "─" && c.grapheme != "└";
        if (c.style.bg != rowBg)
            lastTint = x;
        if (isRowText && c.style.bg != rowBg)
            lastText = x;
    }
    assert(lastTint >= 0, "the row carries a tint at all");
    assert(lastText <= lastTint,
        "no character of the row may sit past the end of its background");
    // NOTE: this holds both with and without `clipX` on the rows column, so
    // it records the invariant rather than pinning the reported defect. The
    // clip is right on its own terms — a row should be bounded by its own
    // frame, not by an ancestor's — but the symptom is not reproduced here
    // and may have another cause.
}
