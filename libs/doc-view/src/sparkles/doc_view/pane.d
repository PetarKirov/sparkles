/**
The document viewer as an embeddable GPU pane (`UIA14`, terminal `TDV5`–
`TDV8`): one file — source, markdown, DSV, a diff, or an image — loaded,
kept current, driven by keys and the wheel, and painted into any pixel rect
of a window: a `sparkles:ui-raylib` one, or any canvas that draws in device
pixels ($(LREF isPixelCanvas), `sparkles:ui-vulkan`'s).

The pane is a component the way a terminal pane is: the embedder owns where
it sits, the focus and the closing; the pane owns the document, its scroll,
its view toggles, folding and search, and paints only inside its rect. It
reuses everything hue's window paints from — the $(LREF ViewerModel), its
display list and $(REF emitVisibleOps, sparkles,doc_view,view_ops) — so a
file looks the same in hue and in an embedding application.

The raylib half (its canvas, its textures) compiles where the consumer links
`sparkles:ui-raylib`; the pixel-canvas half everywhere.
*/
module sparkles.doc_view.pane;

import core.time : Duration, MonoTime, msecs;
import std.datetime.systime : SysTime;

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.term_color : Color, mix, RgbColor;
import sparkles.input.events : Key, KeyEvent, WheelEvent;
import sparkles.syntax : GrammarRegistry, LabelSet, TsConfigCache;
import sparkles.ui.canvas : DrawOp, fillRectOp, isCanvas, popClipOp, pushClipOp,
    RuleEdge, Scrollbar;
import sparkles.ui.components.editor : EditorViewOptions, editorLineSpans;
import sparkles.ui.editor.field : EditorField, FieldClipboard, serveClipboard, useClipboard;
import sparkles.ui.editor.keys : windowTarget;
import sparkles.ui.geometry : Rect;
import sparkles.ui.hit_ids : HitRegistry;
import sparkles.ui.style : ColorScheme, schemeForBackground, Slot, Visual;
import sparkles.ui.theme : Theme;
import sparkles.ui.themes : builtinDark, builtinLight;
version (Have_sparkles_ui_raylib)
{
    import sparkles.ui_raylib : RaylibCanvas;
    import sparkles.ui_raylib.raylib_canvas : GuiMeasure;
}

import sparkles.doc_view.document : DocumentPipeline;
import sparkles.doc_view.kind : ViewKind, viewKindOf;
import sparkles.doc_view.view_ops : emitVisibleOps;
import sparkles.doc_view.viewer_model : ScrollAnchor, ViewerModel;
import sparkles.ui.components.scroll_body : ScrollBody;
import sparkles.ui.components.scroll_view : OverlayBar;
import sparkles.ui.scroll_motion : ScrollMotion;
import sparkles.doc_view.scroll_latch : ScrollLatch;
import sparkles.test_runner.attributes : benchCases;

/**
What every pane of one application shares: the grammars, the highlighting
cache and the loader. Heap-owned (the cache points at the registry), created
once by the embedder.
*/
struct DocViewEnv
{
    GrammarRegistry registry;
    TsConfigCache cache;
    LabelSet labels;
    DocumentPipeline pipeline;

    @disable this(this);

    /**
    An environment over `registry`. `read`, when given, serves every file the
    viewer opens or includes (APK assets). Markdown includes resolve
    (`VIW5`), confined to the document's docs tree and repository, or to
    `pipeline.includeRoot` for files `read` serves (`VIW7`).
    */
    static DocViewEnv* create(GrammarRegistry registry,
        string delegate(string path) @system read = null) @system
    {
        auto e = new DocViewEnv;
        e.registry = registry;
        e.labels = LabelSet.standard();
        e.cache = TsConfigCache.create(&e.registry, e.labels);
        e.pipeline = DocumentPipeline(&e.registry, &e.cache);
        e.pipeline.readFile = read;
        // `TDV9`: a viewer embedded in another application never fetches
        // what a document names; `fetchUrl` stays null.
        return e;
    }
}

/**
The theme a pane wears to match its embedder's chrome (`TDV7`): the built-in
dark or light syntax colours, chosen by the background's lightness, on the
embedder's own foreground and background.
*/
immutable(Theme) chromeTheme(RgbColor fg, RgbColor bg) @safe pure nothrow
{
    const base = schemeForBackground(bg) == ColorScheme.dark ? &builtinDark : &builtinLight;
    immutable Theme t = {
        name: "chrome", defaultFg: Color.fromRgb(fg), defaultBg: Color.fromRgb(bg),
        rules: base.rules,
    };
    return t;
}

/// What a key did to the pane.
enum PaneKey : ubyte
{
    ignored, /// not the pane's: the embedder may use it
    handled, /// consumed; repaint
    close,   /// `q` / `Esc` (`KBD1`): the embedder closes the pane
}

/// See the module header.
struct DocViewPane
{
    /// The document's model (null-document while `error` is set).
    ViewerModel vm;
    version (Have_sparkles_ui_raylib)
    {
        // The host's measurer the model lays out with, once a GUI host paints it.
        private GuiMeasure guiMeasure;
        private bool measured;
    }
    /// The path the pane shows (restore re-opens it, `TDV5`).
    string path;
    /// The file name, for the pane's title.
    string title;
    /// Why the document is not showing — a located error in place of it.
    string error;
    /// The file vanished after it was opened: the last content stays, with
    /// a banner (`TDV8`).
    bool deleted;
    /// The content kind, for the embedder's icon (`TDV5`).
    ViewKind kind;
    /**
    `open` reads nothing: the pane's first paint shows it empty and asks for
    another frame, and the next one reads, parses and lays the document out.
    A pane that is never painted (a hidden tab's) never reads it. Set before
    `open`.
    */
    bool deferLoad;

    private DocViewEnv* env;
    private SysTime mtime;
    private MonoTime lastPoll;
    private bool searching;

    /// The search line has the keyboard (`EDI9`).
    bool editing() const @safe pure nothrow @nogc => searching;

    /// The search line's editor (`EDU4`), and its text as of the last edit.
    private EditorField queryField;
    /// Where the search line copies to and pastes from (`EDY5`); unset, it
    /// offers neither.
    FieldClipboard!(void delegate(scope const(char)[]) @system, const(char)[] delegate() @system) clipboard;
    /// ditto
    private string query;
    private dchar pending; // `g` or `z`, awaiting its second key
    private int laidCols = -1;
    private int docRows = 1;
    private bool dirty = true;
    // Frames drawn since the last reflow.
    private int sinceReflow;
    // `deferLoad`: the document is still to be read, and the paints so far.
    private bool loadPending;
    private int pendingPaints;
    private SharedBuffer!(char, 4096) buf;
    version (Have_sparkles_ui_raylib)
        private ImageTexture image;
    // An image file on a pixel canvas: decoded once, in the pane's registry.
    private PaneImage picture;
    // The document's hit ids (`INP27`). The pane hit-tests only its own
    // targets — the embedder hands it keys and the wheel, never a press into
    // the document — so the pane's paint is the frame of this id space.
    private HitRegistry hits;

    @disable this(this);

    // ── opening ─────────────────────────────────────────────────────────

    /**
    Loads `path` in `theme`. False (with `error` set, and the pane still
    paintable) when it cannot be read or is not a kind the viewer shows.
    */
    bool open(DocViewEnv* env_, string path_, immutable(Theme) theme) @system
    {
        import std.path : baseName;

        env = env_;
        path = path_;
        title = path_.baseName;
        error = null;
        deleted = false;
        kind = viewKindOf(path_);
        vm.names = ["chrome"];
        vm.themes = [theme];
        // The window moves code blocks and tables as it paints: scrolling
        // one never rebuilds the document (`LAY7`).
        vm.paintsBlockScroll = true;
        vm.labels = env.labels;
        // Laid out as a window around the pane: a large document's resize
        // costs what the pane shows (`ViewerModel.windowed`).
        vm.windowed = true;
        vm.cache = &env.cache;
        vm.themeIdx = 0;
        static if (__traits(compiles, { import sparkles.doc_view.ansi_decode : decodeAnsi; }))
        {
            import sparkles.doc_view.ansi_decode : decodeAnsi;

            vm.decodeAnsi = (const(char)[] b) => decodeAnsi(b);
        }
        if (kind == ViewKind.image)
        {
            vm.applyTheme(0);
            mtime = modified(path_);
            dirty = true;
            return true;
        }
        if (kind == ViewKind.unsupported)
        {
            error = "not a kind of file this viewer shows";
            vm.applyTheme(0);
            return false;
        }
        if (deferLoad)
        {
            loadPending = true;
            pendingPaints = 0;
            dirty = true;
            return true;
        }
        return load(ScrollAnchor.init);
    }

    // Reads the document and swaps it in; `keep` names the source LINE (and
    // the rows above it) to put back at the top — see `lineAnchor`.
    private bool load(ScrollAnchor keep) @system
    {
        import sparkles.doc_view.document : Document;

        Document doc;
        try
            doc = env.pipeline.load(path);
        catch (Exception e)
        {
            error = e.msg;
            vm.applyTheme(0);
            dirty = true;
            return false;
        }
        error = null;
        claimHits();
        vm.setDocument(doc.title, doc.dsvNote, doc.source, doc.events,
            doc.preview, doc.twoslash, doc.lang, doc.diffDoc, doc.diffSides,
            doc.diffSession, doc.diffEmphasis, doc.coverage, doc.hasCoverage);
        vm.docPath = path;
        vm.applyTheme(vm.themeIdx);
        if (keep.valid && keep.src < vm.lineStarts.length)
            vm.restoreAnchor(ScrollAnchor(vm.lineStarts[keep.src], keep.rowsAbove));
        mtime = modified(path);
        dirty = true;
        return true;
    }

    /// Re-themes the pane (`TDV7`: the embedder's light/dark switch).
    void setTheme(immutable(Theme) theme) @system
    {
        vm.themes = [theme];
        vm.applyTheme(0);
        dirty = true;
    }

    /**
    `TDV8`: reloads a file that changed on disk, keeping the first visible
    source line where it was; a deleted file keeps its content under a
    banner. Checks at most once a second; true when the pane must repaint.
    */
    bool poll() @system
    {
        const now = MonoTime.currTime;
        if (loadPending || now - lastPoll < 1000.msecs || path.length == 0 || isAsset(path))
            return false;
        lastPoll = now;
        const m = modified(path);
        if (m == SysTime.init)
        {
            if (!deleted && mtime != SysTime.init)
            {
                deleted = true;
                dirty = true;
            }
            return dirty;
        }
        if (deleted || m != mtime)
        {
            deleted = false;
            if (kind == ViewKind.image)
            {
                release();
                mtime = m;
                dirty = true;
                return true;
            }
            cast(void) load(lineAnchor());
        }
        return dirty;
    }

    // The top row's source LINE (not byte): a reload that inserted text above
    // must keep the same line in view, not the same offset.
    private ScrollAnchor lineAnchor() const @safe
    {
        const a = vm.captureAnchor();
        if (!a.valid || vm.lineStarts.length == 0)
            return a;
        size_t line;
        foreach (i, s; vm.lineStarts)
            if (s <= a.src)
                line = i;
        return ScrollAnchor(src: line, rowsAbove: a.rowsAbove);
    }

    /// Whether the pane changed since it last painted.
    bool needsPaint() const @safe pure nothrow @nogc => dirty;

    /**
    `deferLoad`'s step, once per paint: false on the first, which leaves the
    pane to the host's background and asks for another frame; the second
    reads the document, so the window's first frame never waits for it.
    Nothing is laid out before then, so the document's first build is still
    the one that lays out only the screen. True when the pane paints.
    */
    bool loadedForPaint() @system
    {
        if (!loadPending)
            return true;
        if (pendingPaints++ == 0)
        {
            dirty = true;
            return false;
        }
        loadPending = false;
        cast(void) load(ScrollAnchor.init);
        return true;
    }

    /// Frees the GPU texture of an image pane. Call while the window lives.
    void release() @system
    {
        version (Have_sparkles_ui_raylib)
            image.release();
        picture.release();
    }

    // ── input (`TDV6`) ──────────────────────────────────────────────────

    /// Scrolls by `rows` (a wheel or a touch drag); true when it moved.
    bool scrollBy(long rows) @system
    {
        if (error.length || kind == ViewKind.image || rows == 0)
            return false;
        const moved = vm.scrollVertical(rows, docRows);
        dirty |= moved;
        return moved;
    }

    // ── scrolling between rows (`SCV12`) ────────────────────────────────

    /**
    The document's scroller (`SCV14`): its motion, in visual rows — `vm.top`
    is its whole part, and a pixel target paints its fraction (`LAY7`) — and
    the overlay bar's grab, hover, hold, easing and fade (`SCV13`), when the
    host gives the pane a band for it (`paint`'s `barBand`). The host adopts
    its target and pointer into it (`ScrollBody.adopt`) and says when the
    pointer is over the bar (`ScrollBody.hover`).
    */
    ScrollBody scroller;
    /// The document's motion: the scroller's.
    ref inout(ScrollMotion) motion() inout return @safe pure nothrow @nogc => scroller.motion;
    /// The overlay bar's pixel grab: the scroller's.
    ref inout(OverlayBar) bar() inout return @safe pure nothrow @nogc => scroller.bar;

    /// Which scroller the current gesture belongs to (`SCV12`).
    ScrollLatch latch;
    private float frac = 0;      // painted past `vm.top`
    private long movedTop = -1;  // the `vm.top` the motion last wrote

    // Where the document rows were painted, for a pointer: window pixels.
    private int docX, docY, docW, cellH_ = 1, cellW_ = 1;
    private Rect barBand_;

    /// The largest position: the last that fills the pane — or, while a
    /// resize keeps the reader past it (`NAV5`), where it is.
    private double limit() const @safe pure nothrow @nogc
    {
        const m = vm.maxTopFor(docRows);
        return vm.anchorOvershoot && vm.top > m ? vm.top : m;
    }

    // A key, a search, a goto moved `vm.top` itself: the motion starts there.
    // The scroller's extents say the pane's limit, overshoot included.
    private void syncMotion() @safe pure nothrow @nogc
    {
        scroller.viewport = docRows;
        scroller.content = docRows + cast(long) limit;
        if (vm.top == movedTop)
            return;
        frac = 0;
        motion.jumpTo(vm.top, limit);
        movedTop = vm.top;
    }

    private bool applyMotion() @safe pure nothrow @nogc
    {
        const w = motion.whole;
        const f = motion.frac;
        const moved = w != vm.top || f != frac;
        vm.top = w;
        frac = f;
        if (vm.top <= vm.maxTopFor(docRows))
            vm.anchorOvershoot = false;
        movedTop = vm.top;
        dirty |= moved;
        return moved;
    }

    /**
    A wheel notch or a drag at window pixel (`x`, `y`). The gesture belongs
    to what was under the pointer where it began (`ScrollLatch`): a code
    block or a table that could move that way keeps it to the end, edge
    included; otherwise the document has it. Either way a drag is followed
    and a notch eased, between rows and cells (`SCV12`). True when anything
    moved.
    */
    bool wheel(int x, int y, in WheelEvent w) @system
    {
        if (error.length || kind == ViewKind.image)
            return false;
        syncMotion();
        const dx = w.exactX + (w.mods.shift ? w.exactY : 0);
        const dy = w.mods.shift ? 0 : w.exactY;
        const row = vm.top + cast(long)((y - docY + frac * cellH_) / cellH_);
        // The gesture's scroller, chosen where it starts (`SCV12`): a block
        // keeps it to the end, between cells; the document's is ours.
        if (latch.feed(vm, row, dx, dy, w.precise, w.begins))
        {
            dirty = true;
            return true;
        }
        if (dy == 0)
            return false;
        if (w.precise)
            motion.drag(dy, limit);
        else
            motion.nudge(dy, limit);
        scroller.reveal();
        return applyMotion();
    }

    /**
    One frame of the motion and the bar, `dt` seconds (`ScrollBody.animate`):
    the document glides, the bar eases wide under the pointer or while held,
    and on a target without hover fades once still. True while it needs the
    next.
    */
    bool animate(float dt) @system
    {
        if (error.length || kind == ViewKind.image)
            return false;
        syncMotion();
        const nestedMoving = latch.step(vm, dt);
        dirty |= nestedMoving;
        const more = scroller.animate(dt);
        cast(void) applyMotion();
        dirty |= more; // the bar's easing and fade are painted too
        return more || nestedMoving;
    }

    /**
    The vertical bar over `content` rows, `viewport` shown, in `rect`
    (`SCV13`, `SCV14`): the scroller's position, fraction included, its
    width, its fade, and the theme's thumb lit with its track under the
    pointer and pressed while held.
    */
    Scrollbar barOp(in Rect rect, int content, int viewport) const @safe pure nothrow @nogc
    {
        import sparkles.ui.components.chrome : fracByte;
        import sparkles.ui.style : InteractionState, resolveSlot, StateSet;

        const states = scroller.held ? StateSet.of(InteractionState.pressed)
            : scroller.lit ? StateSet.of(InteractionState.hover) : StateSet.init;
        const thumb = resolveSlot(vm.palette, Slot.thumb, vm.pageFg, vm.pageBg, states);
        const track = resolveSlot(vm.palette, Slot.track, vm.pageFg, vm.pageBg, states);
        return Scrollbar(
            rect: rect,
            content: content,
            viewport: viewport,
            offset: cast(int) vm.top,
            fg: thumb.fg,
            fgAlpha: thumb.fgAlpha,
            trackColor: track.fg,
            trackAlpha: track.fgAlpha,
            trackLit: scroller.lit,
            edge: RuleEdge.right,
            trackGlyph: '│',
            thumbGlyph: '█',
            slot: Slot.thumb,
            offsetFrac: fracByte(frac),
            fadePercent: scroller.fadePercent,
            expandPercent: scroller.expandPercent,
        );
    }

    /// The bar dragged the document to `pos` rows.
    void barTo(double pos) @system
    {
        syncMotion();
        scroller.barTo(pos);
        cast(void) applyMotion();
    }

    /// The overlay bar's band, its content and viewport in rows, as last
    /// painted — for a press on it (`SCV13`). False when it has none.
    bool barGeometry(out Rect band, out long content, out long viewport) const @safe pure nothrow @nogc
    {
        band = barBand_;
        content = vm.scrollExtent(docRows);
        viewport = docRows;
        return band.width > 0 && content > viewport;
    }

    /// One key: the viewer's own bindings, `q`/`Esc` asking to close.
    PaneKey key(in KeyEvent k) @system
    {
        import sparkles.input.events : KeyAction;

        if (k.action == KeyAction.release)
            return PaneKey.ignored;
        dirty = true;
        if (searching)
            return searchKey(k);
        const c = k.key == Key.char_ ? k.ch : dchar.init;
        if (k.mods.ctrl || k.mods.alt || k.mods.super_)
        {
            if (k.mods.ctrl && (c == 'd' || c == 'u'))
                return scrolled(c == 'd' ? docRows / 2 : -docRows / 2);
            dirty = false;
            return PaneKey.ignored;
        }
        if (pending != dchar.init)
        {
            const p = pending;
            pending = dchar.init;
            if (p == 'g' && c == 'g')
                return top(0);
            if (p == 'z')
                return foldKey(c);
            // An unknown second key cancels the prefix and is otherwise dropped.
            return PaneKey.handled;
        }
        switch (k.key)
        {
            case Key.escape:
                return PaneKey.close;
            case Key.down:
                return scrolled(1);
            case Key.up:
                return scrolled(-1);
            case Key.pageDown:
                return scrolled(docRows);
            case Key.pageUp:
                return scrolled(-docRows);
            case Key.home:
                if (k.mods.shift)
                    return sideways(long.min);
                return top(0);
            case Key.end:
                if (k.mods.shift)
                    return sideways(long.max);
                return top(long.max);
            case Key.left:
                return k.mods.shift ? sideways(-vm.hScrollStep) : PaneKey.ignored;
            case Key.right:
                return k.mods.shift ? sideways(vm.hScrollStep) : PaneKey.ignored;
            case Key.char_:
                break;
            default:
                dirty = false;
                return PaneKey.ignored;
        }
        switch (c)
        {
            case 'q':
                return PaneKey.close;
            case 'j':
                return scrolled(1);
            case 'k':
                return scrolled(-1);
            case ' ':
                return scrolled(docRows);
            case 'G':
                return top(long.max);
            case 'g':
            case 'z':
                pending = c;
                return PaneKey.handled;
            // `v`, as in hue: Tab is focus (design-system `KBD1`).
            case 'v':
                vm.cycleView();
                relayoutNow();
                return PaneKey.handled;
            case 'l':
                vm.lineNumbers = !vm.lineNumbers;
                relayoutNow();
                return PaneKey.handled;
            case 'c':
                vm.codeLineNumbers = !vm.codeLineNumbers;
                relayoutNow();
                return PaneKey.handled;
            case '/':
                searching = true;
                queryField = EditorField.singleLine("", windowTarget);
                useClipboard(queryField, clipboard);
                query = null;
                vm.clearSearch();
                return PaneKey.handled;
            case 'n':
                jumpToMatch(vm.curMatch + 1);
                return PaneKey.handled;
            case 'N':
                jumpToMatch(vm.curMatch + vm.matches.length - 1);
                return PaneKey.handled;
            default:
                dirty = false;
                return PaneKey.ignored;
        }
    }

    private PaneKey scrolled(long rows) @system
    {
        cast(void) vm.scrollVertical(rows, docRows);
        return PaneKey.handled;
    }

    private PaneKey top(long row) @system
    {
        vm.scrollTo(row == long.max ? vm.maxTopFor(docRows) : row);
        return PaneKey.handled;
    }

    private PaneKey sideways(long cols) @system
    {
        if (cols == long.min)
            cast(void) vm.scrollHomeHorizontal();
        else if (cols == long.max)
            cast(void) vm.scrollEndHorizontal();
        else
            cast(void) vm.scrollHorizontal(cols);
        return PaneKey.handled;
    }

    // The `z` family (`FLD5`), with the top row as the cursor — the viewer has
    // no caret — plus `zh`/`zl`.
    private PaneKey foldKey(dchar c) @system
    {
        switch (c)
        {
            case 'a':
            case 'z':
                foldAtTop(ViewerModel.FoldOp.toggle);
                break;
            case 'c':
                foldAtTop(ViewerModel.FoldOp.close);
                break;
            case 'o':
                foldAtTop(ViewerModel.FoldOp.open);
                break;
            case 'r':
                vm.setAllFolds(false);
                break;
            case 'm':
                vm.setAllFolds(true);
                break;
            case 'h':
                return sideways(-vm.hScrollStep);
            case 'l':
                return sideways(vm.hScrollStep);
            default:
                if (c >= '1' && c <= '9')
                    vm.foldToLevel(c - '0');
        }
        return PaneKey.handled;
    }

    private void foldAtTop(ViewerModel.FoldOp op) @system
    {
        if (!vm.rows.length)
            return;
        const t0 = cast(size_t)(vm.top >= 0 && vm.top < cast(long) vm.rows.length ? vm.top : 0);
        if (vm.rows[t0].srcStart != size_t.max)
            vm.foldAt(cast(long) vm.rows[t0].srcStart, op);
    }

    private PaneKey searchKey(in KeyEvent k) @system
    {
        // The search line is an editor field (`EDU4`): it takes the keys,
        // Enter keeps the matches, Esc clears them. A chord the editor
        // declines is still the search line's while it is open.
        const r = serveClipboard(queryField, queryField.key(k), clipboard);
        if (r.cancelled)
        {
            searching = false;
            queryField = EditorField.init;
            query = null;
            vm.clearSearch();
            return PaneKey.handled;
        }
        if (r.submitted)
        {
            searching = false;
            return PaneKey.handled;
        }
        if (!r.changed)
            return PaneKey.handled;
        query = queryField.text;
        vm.search(query);
        if (vm.matches.length)
        {
            // The first match at or below the top, like an incremental search.
            size_t first;
            foreach (i, ref m; vm.matches)
                if (vm.visualOfMatch(m) >= vm.top)
                {
                    first = i;
                    break;
                }
            jumpToMatch(first);
        }
        return PaneKey.handled;
    }

    private void jumpToMatch(size_t i) @system
    {
        if (vm.matches.length == 0)
            return;
        vm.curMatch = i % vm.matches.length;
        vm.revealOffset(vm.matches[vm.curMatch].start);
        vm.scrollTo(vm.visualOfMatch(vm.matches[vm.curMatch]) - docRows / 2);
    }

    private void relayoutNow() @system
    {
        if (laidCols > 0)
            vm.relayout(laidCols);
    }

    // A frame of the pane's ids: the model asks for its blocks again.
    private void claimHits() @system
    {
        hits.beginFrame();
        cast(void) vm.claimHits(hits);
    }

    // ── painting ────────────────────────────────────────────────────────

    /**
    Paints the pane at window pixels (`px`, `py`), `pw` × `ph`, through a
    canvas of the host's (its fonts, effect backend and images). `focused`
    lights the header.
    */
    version (Have_sparkles_ui_raylib)
    void paint(ref RaylibCanvas host, int px, int py, int pw, int ph, bool focused,
        in Rect barBand = Rect.init) @system
    {
        if (pw <= 0 || ph <= 0)
            return;
        dirty = false;
        if (!loadedForPaint())
            return;
        const cw = host.cellW > 0 ? host.cellW : 1, ch = host.cellH > 0 ? host.cellH : 1;
        auto c = RaylibCanvas(host.fonts, &buf, cw, ch, px, py);
        c.fx = host.fx;
        c.images = host.images;
        // The host's interface faces, density and capabilities: prose set in
        // `FontRole.ui`
        // (`MdViewOptions.proseRole`) draws in the faces, radii scale with the screen.
        c.uiFonts = host.uiFonts;
        c.density = host.density;
        c.minThumbPx = host.minThumbPx;
        c.capabilities = host.capabilities;
        // The model lays out in the faces that draw it (`GLY10`): a prose run
        // in the interface face is as wide as it draws, not as its cells.
        guiMeasure = GuiMeasure(host.capabilities.proportionalText ? host.uiFonts : null, cw, ch);
        if (!measured && host.capabilities.proportionalText && host.uiFonts !is null)
        {
            import sparkles.ui.style : UiStyle = TextStyle;

            vm.measure.styledWidth = (scope const(char)[] t, in UiStyle st) @safe
                => guiMeasure.width(t, st);
            vm.measure.styledRows = (in UiStyle st) @safe => guiMeasure.rows(st);
            measured = true;
            vm.rebuild();
        }
        paintOn(c, px, py, pw, ph, cw, ch, focused, barBand);
    }

    /**
    ditto, through a canvas that draws in device pixels (`sparkles:ui-vulkan`'s
    `VulkanCanvas`): its cells are `cw` × `ch` pixels, and the pane is drawn
    under a pixel offset to (`px`, `py`), so the toolkit's cell operations land
    in the pane. An image file is a PNG decoded into the pane's own registry.
    */
    void paint(C)(C* canvas, int cw, int ch, int px, int py, int pw, int ph, bool focused,
        in Rect barBand = Rect.init) @system
    if (isPixelCanvas!C)
    {
        if (canvas is null || pw <= 0 || ph <= 0)
            return;
        dirty = false;
        if (!loadedForPaint())
            return;
        canvas.pushOffsetPx(px, py);
        scope (exit) canvas.popOffsetPx();
        paintOn(*canvas, px, py, pw, ph, cw > 0 ? cw : 1, ch > 0 ? ch : 1, focused, barBand);
    }

    // The pane on canvas `c`, whose cell (0, 0) is the pane's top-left
    // pixel (`px`, `py`): what both arms share.
    private void paintOn(C)(ref C c, int px, int py, int pw, int ph, int cw, int ch,
        bool focused, in Rect barBand) @system
    {
        import sparkles.ui.components.chrome : headerBar;
        import sparkles.ui.display_list : buildDisplayList;
        import sparkles.ui.geometry : SizeSpec;
        import sparkles.ui.interp.immediate : paint;
        import sparkles.ui.layout : layout;
        import sparkles.ui.style : TextStyle;
        import sparkles.ui.widget : Builder, Widget, WidgetKind;

        const cols = pw / cw, rows = ph / ch;
        fillPane(c, px, py, 0, 0, pw, ph, vm.pageBg);
        if (cols < 4 || rows < 2)
            return;

        void emit(in DrawOp op, int dx = 0, int dy = 0)
        {
            DrawOp o = op;
            o.translate(dx, dy);
            paint(c, (() @trusted => (&o)[0 .. 1])());
        }

        c.pushClip(Rect(0, 0, cols, rows));
        scope (exit) c.popClip();

        // The header: the file, the view, the position — the shared chrome.
        {
            auto b = Builder();
            const name = b.add(Widget(kind: WidgetKind.text, text: title,
                slot: focused ? Slot.chromeAccent : Slot.gutter,
                textStyle: TextStyle(bold: focused)));
            uint[] mid, tail;
            mid ~= b.add(Widget(kind: WidgetKind.text, text: modeLabel, slot: Slot.gutter));
            tail ~= b.add(Widget(kind: WidgetKind.text, text: positionLabel, slot: Slot.gutter));
            const bar = headerBar(b, [name], mid, tail, focused);
            auto wt = b.finish(b.add(Widget(kind: WidgetKind.column, children: [bar],
                width: SizeSpec.fixed(cols))));
            foreach (ref op; buildDisplayList(wt, layout(wt), vm.palette, vm.pageFg, vm.pageBg))
                emit(op);
        }

        const bannerRows = deleted ? 1 : 0;
        const inputRows = searching ? 1 : 0;
        const y0 = 1 + bannerRows;
        docRows = rows - y0 - inputRows;
        if (docRows < 1)
            docRows = 1;
        if (deleted)
            textLine(c, 1, cols, "deleted on disk — showing the last content",
                mix(vm.pageBg, RgbColor(0xd0, 0x40, 0x40), 0.35));

        if (error.length)
        {
            textLine(c, y0, cols, "cannot show " ~ path ~ ":", vm.pageBg);
            textLine(c, y0 + 1, cols, error, vm.pageBg);
            return;
        }
        if (kind == ViewKind.image)
        {
            drawImage(c, px, py, 0, y0 * ch, pw, ph - y0 * ch, y0, cols);
            return;
        }

        // Lay out for the width (one column for the bar, unless the host
        // gave it a band outside the pane — `SCV13`), then keep the viewport
        // inside the document.
        const overlay = barBand.width > 0;
        const barCols = overlay ? 0 : 1;
        const width = cols - barCols > 8 ? cols - barCols : 8;
        docX = px;
        docY = py + y0 * ch;
        docW = pw;
        cellW_ = cw;
        cellH_ = ch;
        barBand_ = overlay ? Rect(barBand.x, docY, barBand.width, docRows * ch) : Rect.init;
        vm.viewRows = docRows;
        claimHits();
        if (width != laidCols || vm.widthCols != width)
        {
            const keep = vm.captureAnchor();
            laidCols = width;
            vm.relayout(width);
            vm.restoreAnchor(keep);
            sinceReflow = 0;
        }
        else
        {
            // The window follows the pane; estimated segments are measured
            // once the width has held a few frames (a drag's next width
            // makes them estimates again).
            vm.settleLayout(++sinceReflow > 4 ? 3.msecs : Duration.zero);
        }
        // Ask for the frames that settling still needs.
        if (vm.layoutPending)
            dirty = true;
        vm.clampView();

        // The document: two passes when scrolled sideways past a pinned
        // gutter (as in hue's window), otherwise one.
        const pinned = vm.hsb.offset > 0 ? vm.pinnedCols : 0;
        const dhx = cast(int) vm.hsb.offset;
        // Scrolled between rows (`LAY7`): inside the clip, the rows move up
        // by the fraction — and `emitVisibleOps` keeps the one it reveals.
        syncMotion();
        void pass(int dx, in Rect clip)
        {
            const dy = y0 - cast(int) vm.top;
            emit(pushClipOp(clip), dx, dy);
            if (frac > 0)
                c.pushShift(0, -frac);
            emitVisibleOps(vm, docRows, (ref DrawOp op) { emit(op, dx, dy); });
            if (frac > 0)
                c.popShift();
            emit(popClipOp());
        }
        if (pinned > 0)
            pass(0, Rect(0, cast(int) vm.top, pinned, docRows));
        pass(-dhx, Rect(pinned + dhx, cast(int) vm.top, width - pinned, docRows));

        // Search matches, through the identity channel (raw views) — under
        // the document's clip and shift, so they sit on the rows they mark.
        c.pushClip(Rect(0, y0, width, docRows));
        if (frac > 0)
            c.pushShift(0, -frac);
        if (!vm.showPreview)
            foreach (i, rects; vm.matchRects)
                foreach (ref const span; rects)
                {
                    const r = span.cells;
                    const row = r.y - vm.top;
                    if (row < 0 || row >= docRows)
                        continue;
                    auto x0 = r.x - dhx;
                    if (x0 < pinned)
                        x0 = pinned;
                    const x1 = r.x - dhx + r.width > width ? width : r.x - dhx + r.width;
                    if (x1 <= x0)
                        continue;
                    emit(fillRectOp(Rect(x0, y0 + cast(int) row, x1 - x0, 1), Slot.inherit,
                        Visual(bg: i == vm.curMatch ? RgbColor(255, 145, 0) : RgbColor(255, 215, 0),
                            bgAlpha: i == vm.curMatch ? 130 : 70, hasBg: true)));
                }
        if (frac > 0)
            c.popShift();
        c.popClip();

        // The vertical bar: in the host's band (the overlay bar, `SCV13`),
        // else in the pane's last column.
        const extent = vm.scrollExtent(docRows);
        if (extent > docRows)
        {
            auto sb = barOp(Rect(cols - 1, y0, 1, docRows),
                cast(int)(extent > int.max ? int.max : extent), docRows);
            if (overlay)
            {
                c.popClip(); // the band is outside the pane
                overlayBar(c, px, py, barBand_, sb, cw);
                c.pushClip(Rect(0, 0, cols, rows));
            }
            else
                emit(DrawOp(sb));
        }

        if (searching)
        {
            // The query with the caret where its editor has it (`EDR1`).
            string shown = "/";
            foreach (span; editorLineSpans(queryField.state, 0, EditorViewOptions.init))
                shown ~= span.text;
            textLine(c, rows - 1, cols, shown, mix(vm.pageBg, vm.pageFg, 0.12));
        }
    }

    // A solid rectangle at pane pixel (`x`, `y`): raylib's canvas places it
    // in window pixels, a pixel canvas under the pane's offset.
    private static void fillPane(C)(ref C c, int px, int py, int x, int y, int w, int h,
        RgbColor colour) @system
    {
        static if (isPixelCanvas!C)
            c.fillPx(x, y, w, h, rgbaOf(colour));
        else
            c.fillPixels(px + x, py + y, w, h, colour);
    }

    // The overlay bar in `windowBand`, window pixels outside the document's
    // columns (`SCV13`): its rail and thumb, as the shared geometry places them.
    private static void overlayBar(C)(ref C c, int px, int py, in Rect windowBand,
        in Scrollbar op, int cw) @system
    {
        static if (isPixelCanvas!C)
        {
            const band = Rect(windowBand.x - px, windowBand.y - py, windowBand.width,
                windowBand.height);
            import sparkles.ui.pixel_geometry : railExpandedPx, railIdlePx,
                scrollbarMinExtentPx, scrollbarRailPx;

            const idle = railIdlePx(cw);
            const thickness = idle + (railExpandedPx(cw) - idle) * op.expandPercent / 100;
            if (op.fadePercent == 0)
                return;
            const r = scrollbarRailPx(band, op.edge, op.content, op.viewport, op.offset,
                op.offsetFrac, thickness, scrollbarMinExtentPx);
            if (!r.live)
                return;
            if (op.trackLit)
                c.fillPx(r.track.x, r.track.y, r.track.width, r.track.height,
                    rgbaOf(op.trackColor, cast(ubyte)(op.trackAlpha * op.fadePercent / 100)));
            c.fillPx(r.thumb.x, r.thumb.y, r.thumb.width, r.thumb.height,
                rgbaOf(op.fg, cast(ubyte)(op.fgAlpha * op.fadePercent / 100)));
        }
        else
            cast(void) c.scrollbarPx(windowBand, op);
    }

    // An image file in the box at pane pixel (`x`, `y`), `w` × `h`: scaled to
    // fit, centred, never enlarged past 1:1.
    private void drawImage(C)(ref C c, int px, int py, int x, int y, int w, int h, int row,
        int cols) @system
    {
        static if (isPixelCanvas!C)
        {
            if (!picture.load(path))
            {
                textLine(c, row, cols, picture.error, vm.pageBg);
                return;
            }
            int dw, dh;
            fitWithin(picture.width, picture.height, w, h, dw, dh);
            const found = c.boundImages;
            c.images(&picture.registry);
            scope (exit) c.images(found);
            c.imageSourcePx(picture.handle, x + (w - dw) / 2, y + (h - dh) / 2, dw, dh, 0, 0,
                picture.width, picture.height);
        }
        else
            image.draw(path, px + x, py + y, w, h);
    }

    private void textLine(C)(ref C c, int row, int cols, string text, RgbColor bg) @system
    {
        import sparkles.ui.canvas : textRunOp;
        import sparkles.ui.interp.immediate : paint;

        DrawOp[2] ops = [
            fillRectOp(Rect(0, row, cols, 1), Slot.inherit, Visual(bg: bg, hasBg: true)),
            textRunOp(Rect(1, row, cols - 1, 1), text, Slot.inherit, Visual(fg: vm.pageFg)),
        ];
        paint(c, ops[]);
    }

    /// The view the header names: preview, highlighted or plain.
    string modeLabel() const @safe pure nothrow
    {
        if (error.length)
            return "error";
        final switch (kind)
        {
            case ViewKind.image:
                return "image";
            case ViewKind.unsupported:
                return "unsupported";
            case ViewKind.code, ViewKind.markdown, ViewKind.dsv, ViewKind.diff,
                ViewKind.twoslash, ViewKind.text:
                return vm.showPreview ? (vm.summary.length ? vm.summary : "preview")
                    : vm.plainSyntax ? "plain" : "raw";
        }
    }

    private string positionLabel() const @safe
    {
        import std.conv : text;

        if (error.length || kind == ViewKind.image)
            return "";
        return text(vm.top + 1, "/", vm.rows.length);
    }
}

// ── image files ─────────────────────────────────────────────────────────────

// A decoded image file as a texture, loaded on first paint (the GL context is
// the paint's) and scaled to fit, centred, never enlarged past 1:1.
version (Have_sparkles_ui_raylib)
private struct ImageTexture
{
    import raylib : Texture2D;

    Texture2D tex;
    bool loaded, failed;

    void draw(string path, int x, int y, int w, int h) @system
    {
        import raylib : Color, DrawTexturePro, LoadTexture, Rectangle,
            SetTextureFilter, TextureFilter, Vector2;
        import std.string : toStringz;

        if (!loaded && !failed)
        {
            tex = LoadTexture(path.toStringz);
            loaded = tex.id != 0;
            failed = !loaded;
            if (loaded)
                SetTextureFilter(tex, TextureFilter.TEXTURE_FILTER_BILINEAR);
        }
        if (!loaded || w <= 0 || h <= 0)
            return;
        float s = cast(float) w / tex.width;
        if (cast(float) h / tex.height < s)
            s = cast(float) h / tex.height;
        if (s > 1)
            s = 1;
        const dw = tex.width * s, dh = tex.height * s;
        DrawTexturePro(tex, Rectangle(0, 0, tex.width, tex.height),
            Rectangle(x + (w - dw) / 2, y + (h - dh) / 2, dw, dh),
            Vector2(0, 0), 0, Color(255, 255, 255, 255));
    }

    void release() @system
    {
        import raylib : UnloadTexture;

        if (loaded)
            UnloadTexture(tex);
        loaded = failed = false;
    }
}

/**
Whether `C` draws in device pixels the way the pane needs to embed in a
window: a toolkit canvas with pixel fills, a pixel offset that moves its
cell operations, and images from a registry it binds (`sparkles:ui-vulkan`'s
`VulkanCanvas`).
*/
enum bool isPixelCanvas(C) = isCanvas!C && __traits(compiles, (ref C c) {
    import sparkles.shaders : v4;
    import sparkles.ui.image : ImageHandle, ImageRegistry;

    c.fillPx(0, 0, 1, 1, v4(0, 0, 0, 0));
    c.pushOffsetPx(0, 0);
    c.popOffsetPx();
    const(ImageRegistry)* r = c.boundImages;
    c.images(r);
    c.imageSourcePx(ImageHandle.init, 0, 0, 1, 1, 0, 0, 1, 1);
});

private auto rgbaOf(RgbColor c, ubyte alpha = 255) @safe pure nothrow @nogc
{
    import sparkles.shaders : v4;

    return v4(c.r / 255.0f, c.g / 255.0f, c.b / 255.0f, alpha / 255.0f);
}

// The size an image of `iw` × `ih` takes in a `w` × `h` box: scaled to fit,
// never enlarged past 1:1.
private void fitWithin(int iw, int ih, int w, int h, out int dw, out int dh)
    @safe pure nothrow @nogc
{
    if (iw <= 0 || ih <= 0 || w <= 0 || h <= 0)
        return;
    double s = cast(double) w / iw;
    if (cast(double) h / ih < s)
        s = cast(double) h / ih;
    if (s > 1)
        s = 1;
    // At least a pixel each way: a 4000×1 rule scaled to a 100-pixel pane
    // is still a line, not nothing.
    dw = cast(int)(iw * s);
    dh = cast(int)(ih * s);
    if (dw < 1)
        dw = 1;
    if (dh < 1)
        dh = 1;
}

@("pane.fitWithin.anExtremeAspectKeepsAPixel")
@safe pure nothrow @nogc unittest
{
    int w, h;
    fitWithin(4000, 1, 100, 100, w, h);
    assert(w == 100 && h == 1);
    fitWithin(1, 4000, 100, 100, w, h);
    assert(w == 1 && h == 100);
}

@("pane.fitWithin.scalesDownNeverUp")
@safe pure nothrow @nogc unittest
{
    int w, h;
    fitWithin(400, 200, 100, 100, w, h);
    assert(w == 100 && h == 50);
    fitWithin(40, 20, 100, 100, w, h);
    assert(w == 40 && h == 20, "never enlarged");
    fitWithin(100, 400, 100, 100, w, h);
    assert(w == 25 && h == 100);
}

// An image file decoded for a pixel canvas: a PNG (`sparkles:image`), held in
// a registry of the pane's own that it binds while it draws, so the
// embedder's images stay its own (`UVX11`).
private struct PaneImage
{
    import sparkles.ui.image : ImageHandle, ImageRegistry;

    ImageRegistry registry;
    ImageHandle handle;
    int width, height;
    string error;
    private bool tried;

    @disable this(this);

    // Decodes `path` once; false (with `error`) when it is not a PNG this
    // canvas can draw.
    bool load(string path) @system
    {
        import std.file : read;
        import sparkles.image.png : decodePngAlloc;
        import sparkles.ui.geometry : Size;

        if (tried)
            return error.length == 0;
        tried = true;
        const(ubyte)[] bytes;
        try
            bytes = cast(const(ubyte)[]) read(path);
        catch (Exception e)
        {
            error = e.msg;
            return false;
        }
        auto png = decodePngAlloc(bytes);
        if (png.hasError)
        {
            error = "only PNG images draw here";
            return false;
        }
        width = cast(int) png.value.width;
        height = cast(int) png.value.height;
        handle = registry.register(png.value.rgba, Size(width, height));
        return true;
    }

    // Forgets the image: a changed file decodes again on the next paint.
    void release() @safe nothrow
    {
        if (handle.valid)
            registry.remove(handle);
        handle = handle.init;
        error = null;
        tried = false;
    }
}

private bool isAsset(string path) @safe pure nothrow @nogc
{
    import std.algorithm.searching : startsWith;

    return path.startsWith("asset:");
}

// The file's modification time, or `SysTime.init` when it is gone.
private SysTime modified(string path) @system
{
    import std.file : timeLastModified;

    if (isAsset(path))
        return SysTime.init;
    try
        return timeLastModified(path);
    catch (Exception)
        return SysTime.init;
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests (no window: the input half and the theme).
// ─────────────────────────────────────────────────────────────────────────────

@("pane.chromeTheme.followsTheBackground")
@safe unittest
{
    const dark = chromeTheme(RgbColor(0xee, 0xee, 0xee), RgbColor(0x10, 0x10, 0x10));
    const light = chromeTheme(RgbColor(0x10, 0x10, 0x10), RgbColor(0xf8, 0xf8, 0xf8));
    assert(dark.rules is builtinDark.rules && light.rules is builtinLight.rules);
    assert(dark.defaultBg == Color.fromRgb(RgbColor(0x10, 0x10, 0x10)));
}

version (unittest)
{
    private KeyEvent ch(dchar c, bool ctrl = false)
    {
        import sparkles.input.events : Mods;
        import sparkles.base.text.utf : encodeScalar, UtfStatus;

        KeyEvent k;
        k.key = Key.char_;
        k.ch = c;
        k.mods = Mods(ctrl: ctrl);
        char[4] b;
        const encoded = encodeScalar(c, b[]);
        assert(encoded.status == UtfStatus.ok);
        k.text = b[0 .. encoded.written];
        return k;
    }

    private KeyEvent named(Key key)
    {
        KeyEvent k;
        k.key = key;
        return k;
    }

    private string fixture(string name, string content) @system
    {
        import std.file : tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;
        import std.conv : text;

        const p = buildPath(tempDir, text("doc-view-pane-", thisProcessID, "-", name));
        write(p, content);
        return p;
    }
}

@("pane.key.viewerBindingsAndClose")
@system unittest
{
    import std.array : replicate;
    import std.file : remove;

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    const p = fixture("keys.txt", "line\n".replicate(200));
    scope (exit) remove(p);
    auto pane = new DocViewPane;
    assert(pane.open(env, p, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    pane.vm.relayout(60);
    pane.docRows = 20;

    assert(pane.key(ch('j')) == PaneKey.handled && pane.vm.top == 1);
    assert(pane.key(ch('G')) == PaneKey.handled && pane.vm.top == pane.vm.maxTopFor(20));
    assert(pane.key(ch('g')) == PaneKey.handled && pane.key(ch('g')) == PaneKey.handled);
    assert(pane.vm.top == 0, "gg goes to the top");
    assert(pane.key(ch('d', ctrl: true)) == PaneKey.handled && pane.vm.top == 10);
    assert(pane.key(ch('x', ctrl: true)) == PaneKey.ignored, "the embedder's chords pass");

    // `l` toggles the line-number channel.
    const before = pane.vm.lineNumbers;
    cast(void) pane.key(ch('l'));
    assert(pane.vm.lineNumbers != before);

    // Search: typed incrementally, Esc clears it without closing the pane.
    cast(void) pane.key(ch('/'));
    foreach (c; "line")
        cast(void) pane.key(ch(c));
    assert(pane.vm.matches.length == 200);
    assert(pane.key(named(Key.escape)) == PaneKey.handled && pane.vm.matches.length == 0);

    assert(pane.key(ch('q')) == PaneKey.close);
    assert(pane.key(named(Key.escape)) == PaneKey.close);
}

/// `SCV14`: the document's bar is its scroller's — under the pointer it
/// widens and lights with its track, held it is pressed, on a touch target
/// it is wide and fades once the document is still — and a notch mid-ease
/// leaves a fraction on a pixel target and none on a cell one.
@("pane.scroller.theBarLightsHoldsAndFades")
@system unittest
{
    import std.array : replicate;
    import std.file : remove;
    import sparkles.input : InputCapabilities;
    import sparkles.ui.style : InteractionState, resolveSlot, StateSet;
    import sparkles.ui.tokens : TargetCapabilities;

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    const p = fixture("scroller.txt", "line\n".replicate(200));
    scope (exit) remove(p);
    auto pane = new DocViewPane;
    assert(pane.open(env, p, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    pane.vm.relayout(60);
    pane.docRows = 20;
    TargetCapabilities px;
    px.subCellScroll = true;
    pane.scroller.adopt(px, InputCapabilities.init);

    const rest = pane.barOp(Rect.init, 200, 20);
    assert(!rest.trackLit && rest.expandPercent == 0);
    pane.scroller.hover(true);
    foreach (_; 0 .. 3)
        cast(void) pane.animate(1.0f / 30);
    const lit = pane.barOp(Rect.init, 200, 20);
    assert(lit.trackLit && lit.expandPercent > 0, "hovered, it widens and lights");
    pane.bar.grabbed = true;
    const held = pane.barOp(Rect.init, 200, 20);
    assert(held.fg == resolveSlot(pane.vm.palette, Slot.thumb, pane.vm.pageFg, pane.vm.pageBg,
        StateSet.of(InteractionState.pressed)).fg, "held, it is pressed");
    pane.bar.release();
    pane.scroller.hover(false);

    cast(void) pane.wheel(0, 0, WheelEvent(dy: 3));
    cast(void) pane.animate(0.05f);
    assert(pane.motion.frac > 0, "a notch mid-ease leaves a fraction on a pixel target");
    foreach (_; 0 .. 60)
        cast(void) pane.animate(1.0f / 60);

    pane.scroller.adopt(TargetCapabilities.init, InputCapabilities.init);
    cast(void) pane.wheel(0, 0, WheelEvent(dy: 3));
    cast(void) pane.animate(0.05f);
    assert(pane.motion.frac == 0, "and none on a cell one");

    pane.scroller.adopt(px, InputCapabilities(hover: false));
    assert(pane.barOp(Rect.init, 200, 20).expandPercent == 100, "a touch target's bar is wide");
    cast(void) pane.wheel(0, 0, WheelEvent(dy: 3));
    foreach (_; 0 .. 90)
        cast(void) pane.animate(1.0f / 30);
    assert(pane.barOp(Rect.init, 200, 20).fadePercent == 0, "and fades once still");
}

@("pane.poll.reloadsKeepingTheLine")
@system unittest
{
    import core.thread : Thread;
    import std.array : replicate;
    import std.file : remove, setTimes, write;
    import std.datetime.systime : Clock;
    import core.time : seconds;

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    const p = fixture("reload.txt", "a\n".replicate(100) ~ "MARK\n" ~ "b\n".replicate(100));
    scope (exit) remove(p);
    auto pane = new DocViewPane;
    assert(pane.open(env, p, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    pane.vm.relayout(60);
    pane.docRows = 20;
    pane.vm.scrollTo(100);
    assert(pane.vm.source[pane.vm.rows[100].srcStart .. $][0 .. 4] == "MARK");

    // Ten lines inserted above: the top is still source line 101 — the
    // reader keeps their place in the file, as a pager does.
    write(p, "new\n".replicate(10) ~ "a\n".replicate(100) ~ "MARK\n" ~ "b\n".replicate(100));
    const later = Clock.currTime + 5.seconds;
    setTimes(p, later, later);
    pane.lastPoll = MonoTime.init;
    assert(pane.poll());
    const t = cast(size_t) pane.vm.top;
    assert(pane.vm.rows[t].srcStart == pane.vm.lineStarts[100]);
    assert(pane.vm.source[pane.vm.lineStarts[110] .. $][0 .. 4] == "MARK");

    // Deleted: the content stays, flagged.
    remove(p);
    pane.lastPoll = MonoTime.init;
    cast(void) pane.poll();
    assert(pane.deleted && pane.vm.source.length);
    write(p, "back\n");
}

@("pane.open.refusesWhatItCannotShow")
@system unittest
{
    import std.file : remove;

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto pane = new DocViewPane;
    assert(!pane.open(env, "/nonexistent/x.md", chromeTheme(RgbColor(0, 0, 0), RgbColor(255, 255, 255))));
    assert(pane.error.length, "a located error, not a crash");
}

@("pane.open.aLongDocumentLaysOutPromptly")
@system unittest
{
    import core.time : MonoTime, seconds;

    // The credits, opened in preview as a phone restores them, laid out at
    // phone widths: measuring through the host's faces made each layout take
    // minutes in the wrap search, and the app hung on its first frame.
    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto pane = new DocViewPane;
    const start = MonoTime.currTime;
    import std.path : buildPath, dirName;

    // The repository root: six directories up from this file.
    const root = __FILE_FULL_PATH__.dirName.dirName.dirName.dirName.dirName.dirName;
    assert(pane.open(env, buildPath(root, "docs", "credits", "terminal.md"),
        chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    assert(pane.vm.showPreview, "a markdown document opens in preview");
    foreach (w; [60, 40, 30, 20])
        pane.vm.relayout(w);
    assert(MonoTime.currTime - start < 20.seconds, "a few seconds at most, not minutes");
}

@("pane.open.deferLoad.readsOnTheSecondPaint")
@system unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;

    const file = buildPath(tempDir, "sparkles-pane-defer.md");
    write(file, "# Deferred\n\nRead on the second paint.\n");
    scope (exit) remove(file);
    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto pane = new DocViewPane;
    pane.deferLoad = true;
    assert(pane.open(env, file, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    assert(pane.vm.source.length == 0, "open reads nothing");
    assert(pane.needsPaint && !pane.poll(), "it asks to be painted, and has nothing to reload");
    assert(!pane.loadedForPaint() && pane.vm.source.length == 0, "the first paint draws nothing");
    assert(pane.needsPaint, "and asks for the next");
    assert(pane.loadedForPaint() && pane.vm.source.length > 0, "the second reads the document");
    assert(pane.vm.widthCols < 0, "unlaid out, so its first build is the screen's");
    assert(pane.loadedForPaint());
}

version (unittest)
{
    // A pixel canvas that records: the toolkit's operations, and the pixel
    // calls the pane makes around them.
    private struct PixelRecorder
    {
        import sparkles.shaders : vec4;
        import sparkles.ui.canvas : RecordingCanvas;
        import sparkles.ui.image : ImageHandle, ImageRegistry;

        RecordingCanvas rec;
        alias rec this;
        string[] calls;
        const(ImageRegistry)* bound;
        ImageHandle drawn;
        int[4] drawnBox;

        void fillPx(int x, int y, int w, int h, vec4) @safe
        {
            import std.conv : text;

            calls ~= text("fill ", x, " ", y, " ", w, " ", h);
        }

        void pushOffsetPx(int dx, int dy) @safe
        {
            import std.conv : text;

            calls ~= text("offset ", dx, " ", dy);
        }

        void popOffsetPx() @safe { calls ~= "unoffset"; }

        const(ImageRegistry)* boundImages() const @safe pure nothrow @nogc => bound;

        void images(const(ImageRegistry)* r) @safe pure nothrow @nogc { bound = r; }

        void imageSourcePx(ImageHandle h, int x, int y, int w, int ht, int, int, int, int) @safe
        {
            drawn = h;
            drawnBox = [x, y, w, ht];
            calls ~= bound is null ? "image, none bound" : "image";
        }
    }

    static assert(isPixelCanvas!PixelRecorder);
}

@("pane.paint.aPixelCanvasDrawsThePaneUnderItsOffset")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.file : remove;
    import std.sumtype : match;
    import sparkles.ui.canvas : TextRun;

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    const p = fixture("pixels.md", "# Title\n\nHello pixel world\n");
    scope (exit) remove(p);
    auto pane = new DocViewPane;
    assert(pane.open(env, p, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    PixelRecorder c;
    pane.paint(&c, 10, 20, 100, 50, 400, 300, focused: true);
    assert(c.calls[0] == "offset 100 50" && c.calls[$ - 1] == "unoffset",
        "everything the pane draws is under its offset");
    assert(c.calls[1] == "fill 0 0 400 300", "its background fills its box, from its corner");
    string[] runs;
    foreach (ref op; c.ops)
        op.payload.match!((in TextRun t) { runs ~= t.text.idup; }, (in _) {});
    assert(runs.canFind!(r => r.canFind("Title")) && runs.canFind!(r => r.canFind("Hello pixel world")),
        "the document's text reaches the canvas");
    assert(pane.docRows == 300 / 20 - 1, "the rows under the header");
}

@("pane.paint.aPngFileDrawsFromThePanesOwnRegistry")
@system unittest
{
    import std.file : remove, write;
    import sparkles.image.png : encodePng;
    import sparkles.ui.image : ImageRegistry;

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    const p = fixture("picture.png", "");
    write(p, encodePng(new ubyte[400 * 100 * 4], 400, 100));
    scope (exit) remove(p);
    auto pane = new DocViewPane;
    assert(pane.open(env, p, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    ImageRegistry embedders;
    PixelRecorder c;
    c.bound = &embedders;
    pane.paint(&c, 10, 20, 0, 0, 200, 220, focused: false);
    assert(c.drawn.valid && c.calls.canFindImage, "the image, from a registry bound for it");
    assert(c.bound is &embedders, "the embedder's registry is put back");
    // Under the header row: 200 px wide, so half its size, centred.
    assert(c.drawnBox == [0, 20 + (200 - 50) / 2, 200, 50]);

    const q = fixture("notpng.png", "not a png");
    scope (exit) remove(q);
    auto bad = new DocViewPane;
    assert(bad.open(env, q, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    PixelRecorder d;
    bad.paint(&d, 10, 20, 0, 0, 200, 220, focused: false);
    assert(!d.drawn.valid && bad.picture.error.length, "a located message instead");
}

version (unittest)
    private bool canFindImage(string[] calls) @safe pure nothrow
{
    foreach (c; calls)
        if (c == "image")
            return true;
    return false;
}

version (unittest)
{
    // Every relayout lays out some rows; `path` names the document when not.
    private void checkRowsLaidOut(size_t rows, string path) @safe
    {
        import std.conv : text;

        assert(rows > 0, text("no rows laid out for ", path));
    }

    // One relayout per timed call, alternating between two widths the way a
    // drag that settles back and forth would. The pane is opened before the
    // case is registered; the case holds it by pointer.
    private static struct RelayoutCase
    {
        DocViewPane* pane;
        string path;
        int width = 100;
        // Each call at a width no earlier call used: a drag settles on a new
        // width, so a cache warmed by the last two must not answer for it.
        bool freshWidths;
        // A windowed preview's relayout settled to the end: every segment
        // measured, as the frames after the resize would.
        bool settled;

        size_t timed() @system
        {
            import core.time : Duration;
            import sparkles.test_runner.bench : blackBox;

            width = freshWidths ? (width < 60 || width >= 160 ? 60 : width + 1)
                : width == 93 ? 107 : 93;
            pane.vm.relayout(width);
            if (settled)
                while (pane.vm.settleLayout(Duration.max)) {}
            return blackBox(pane.vm.rows.length);
        }

        void after(ref size_t rows) @safe => checkRowsLaidOut(rows, path);
    }

    // A windowed model scrolled a third of the document each call: the
    // pane leaves the window, which is built again where it now is.
    private static struct ScrollCase
    {
        DocViewPane* pane;
        string path;
        long step;

        size_t timed() @system
        {
            import core.time : Duration;
            import sparkles.test_runner.bench : blackBox;

            auto vm = &pane.vm;
            const total = cast(long) vm.rows.length;
            vm.top = (vm.top + step) % (total > vm.viewRows ? total - vm.viewRows : 1);
            vm.settleLayout(Duration.zero);
            return blackBox(vm.rows.length);
        }

        void after(ref size_t rows) @safe => checkRowsLaidOut(rows, path);
    }
}

// The window-resize reflow of a large source file in the raw code view: what
// a GUI host re-runs once a drag settles on a new width. Opening (reading,
// highlighting, parsing) is setup; only the relayout is timed. The file is
// hue's own window module (5k lines), or `HUE_BENCH_FILE`.
@("pane.relayout.largeCodeFile")
@benchCases
@system unittest
{
    import std.file : exists;
    import std.path : baseName, buildPath, dirName;
    import std.process : environment;
    import sparkles.test_runner.bench : benchCase;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
    // The repository root: six directories up from this file.
    const root = __FILE_FULL_PATH__.dirName.dirName.dirName.dirName.dirName.dirName;
    const path = environment.get("HUE_BENCH_FILE", buildPath(root, "apps", "hue", "src", "gui.d"));
    if (!path.exists)
        skipTest("bench file not found: " ~ path ~ " (set HUE_BENCH_FILE)");

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto st = RelayoutCase(new DocViewPane, path);
    assert(st.pane.open(env, path, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    assert(!st.pane.vm.showPreview, "the raw code view");
    // The whole document's relayout, the baseline the windowed ones beat.
    st.pane.vm.windowed = false;
    st.pane.vm.relayout(st.width);
    // Mid-document, so the scroll anchor has a real line to keep.
    st.pane.vm.top = cast(long) st.pane.vm.rows.length / 2;
    benchCase(st, name: path.baseName, labels: ["op": "relayout"]);
}

// The same reflow in the markdown preview of a large document: the paragraphs
// re-wrap at the new width, which the code view's tree reuse does not reach.
// The document is the event-horizon spec (2.7k lines), or `HUE_BENCH_MD_FILE`.
@("pane.relayout.largeMarkdownFile")
@benchCases
@system unittest
{
    import std.file : exists;
    import std.path : baseName, buildPath, dirName;
    import std.process : environment;
    import sparkles.test_runner.bench : benchCase;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
    // The repository root: six directories up from this file.
    const root = __FILE_FULL_PATH__.dirName.dirName.dirName.dirName.dirName.dirName;
    const path = environment.get("HUE_BENCH_MD_FILE",
        buildPath(root, "docs", "specs", "event-horizon", "SPEC.md"));
    if (!path.exists)
        skipTest("bench file not found: " ~ path ~ " (set HUE_BENCH_MD_FILE)");

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto st = RelayoutCase(new DocViewPane, path, freshWidths: true);
    assert(st.pane.open(env, path, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    assert(st.pane.vm.showPreview && st.pane.vm.preview.present, "the markdown preview");
    // The whole document's relayout, the baseline the windowed ones beat.
    st.pane.vm.windowed = false;
    st.pane.vm.relayout(st.width);
    // Mid-document, so the scroll anchor has a real line to keep.
    st.pane.vm.top = cast(long) st.pane.vm.rows.length / 2;
    benchCase(st, name: path.baseName, labels: ["op": "relayout"]);
}

// The same reflow with the preview laid out as a window around the pane
// (`ViewerModel.windowed`, 50 rows): the frame a resize costs, and the
// work it leaves to the frames after it, settled to the end.
@("pane.relayout.largeMarkdownFileWindowed")
@benchCases
@system unittest
{
    import core.time : Duration;
    import std.file : exists;
    import std.path : baseName, buildPath, dirName;
    import std.process : environment;
    import sparkles.test_runner.bench : benchCase;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
    const root = __FILE_FULL_PATH__.dirName.dirName.dirName.dirName.dirName.dirName;
    const path = environment.get("HUE_BENCH_MD_FILE",
        buildPath(root, "docs", "specs", "event-horizon", "SPEC.md"));
    if (!path.exists)
        skipTest("bench file not found: " ~ path ~ " (set HUE_BENCH_MD_FILE)");

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    foreach (settled; [false, true])
    {
        auto st = RelayoutCase(new DocViewPane, path, freshWidths: true, settled: settled);
        assert(st.pane.open(env, path, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
        st.pane.vm.windowed = true;
        st.pane.vm.viewRows = 50;
        st.pane.vm.relayout(st.width);
        while (st.pane.vm.settleLayout(Duration.max)) {}
        st.pane.vm.top = cast(long) st.pane.vm.rows.length / 2;
        st.pane.vm.settleLayout(Duration.zero);
        benchCase(st, name: path.baseName, labels: ["op": settled ? "settled" : "resize"]);
        if (!settled)
            continue;
        // Scrolls the settled case's pane, measured after it.
        benchCase(ScrollCase(st.pane, path, cast(long) st.pane.vm.rows.length / 3),
            name: path.baseName, labels: ["op": "scroll"]);
    }
}

// A windowed preview dragged across forty widths keeps the wrapped rows
// of its last few, not of every width it passed: the rows (a span per
// cluster, each pointing back at its plan) were most of the live heap the
// collector scanned while a drag ran.
@("pane.relayout.aDragKeepsTheRowsOfItsLastWidths")
@system unittest
{
    import core.time : Duration;
    import std.conv : text;
    import std.file : exists;
    import std.path : buildPath, dirName;
    import std.process : environment;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.ui.wrap : clearWrapCache, wrapCacheRetainedSpans;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
    const root = __FILE_FULL_PATH__.dirName.dirName.dirName.dirName.dirName.dirName;
    const path = buildPath(root, "docs", "specs", "event-horizon", "SPEC.md");
    if (!path.exists)
        skipTest("document not found: " ~ path);

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto pane = new DocViewPane;
    assert(pane.open(env, path, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    pane.vm.windowed = true;
    pane.vm.viewRows = 50;
    clearWrapCache();
    pane.vm.relayout(60);
    pane.vm.settleLayout(Duration.zero);
    const oneWidth = wrapCacheRetainedSpans;
    assert(oneWidth > 0);
    foreach (width; 61 .. 85)
    {
        pane.vm.relayout(width);
        pane.vm.settleLayout(Duration.zero);
    }
    assert(wrapCacheRetainedSpans < 12 * oneWidth,
        text(wrapCacheRetainedSpans, " spans kept after a drag; one width keeps ", oneWidth));
    clearWrapCache();
}

// The raw code view's reflow with the source laid out as a window around a
// 50-row pane: what a resize costs on hue's own window module.
@("pane.relayout.largeCodeFileWindowed")
@benchCases
@system unittest
{
    import core.time : Duration;
    import std.file : exists;
    import std.path : baseName, buildPath, dirName;
    import std.process : environment;
    import sparkles.test_runner.bench : benchCase;
    import sparkles.test_runner.skip : skipTest;

    if (environment.get("SPARKLES_TS_GRAMMAR_PATH", "").length == 0)
        skipTest("SPARKLES_TS_GRAMMAR_PATH not set (enter `nix develop`)");
    const root = __FILE_FULL_PATH__.dirName.dirName.dirName.dirName.dirName.dirName;
    const path = environment.get("HUE_BENCH_FILE", buildPath(root, "apps", "hue", "src", "gui.d"));
    if (!path.exists)
        skipTest("bench file not found: " ~ path ~ " (set HUE_BENCH_FILE)");

    auto env = DocViewEnv.create(GrammarRegistry.fromEnvironment());
    auto st = RelayoutCase(new DocViewPane, path, freshWidths: true);
    assert(st.pane.open(env, path, chromeTheme(RgbColor(200, 200, 200), RgbColor(20, 20, 20))));
    assert(!st.pane.vm.showPreview, "the raw code view");
    st.pane.vm.windowed = true;
    st.pane.vm.viewRows = 50;
    st.pane.vm.relayout(st.width);
    st.pane.vm.top = cast(long) st.pane.vm.rows.length / 2;
    st.pane.vm.settleLayout(Duration.zero);
    benchCase(st, name: path.baseName, labels: ["op": "resize"]);
    // Scrolls the resize case's pane, measured after it.
    benchCase(ScrollCase(st.pane, path, cast(long) st.pane.vm.rows.length / 3),
        name: path.baseName, labels: ["op": "scroll"]);
}
