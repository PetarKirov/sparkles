/**
The picker's preview pane: another instance of the document pane.

Not a stripped-down "head of the file" renderer — a real `PreviewTui` fed by
the host's own document loader, so the preview has exactly what `hue view`
has: theme-aware tree-sitter highlighting, the markdown preview, scrollbars,
diff composition, and overlays. Both hosts embed this one struct (the
terminal paints its grid directly, the window blits it through the font set),
so the pane cannot fork per backend.

What is picker-specific is the pacing, and only the pacing:

$(UL
    $(LI a selection change $(B debounces) (`loadDelay`) before loading, so
    arrowing through the list never loads every file it passes;)
    $(LI overlays whose data already ships with the document (a twoslash
    payload the loader attaches) appear immediately, but the $(B live-types
    oracle) — a `dub`-driven analyzer subprocess — only starts after the
    selection has $(B dwelt) (`overlayDelay`, default 2 s, configurable), so
    browsing stays cheap and stopping on a file is what buys the analysis.)
)
*/
module picker_preview;

import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.searching : endsWith;

import sparkles.input.capability : cellPointer, InputCapabilities;
import sparkles.input.events : Event, KeyEvent, match, PointerAction,
    PointerEvent;
import sparkles.ui.components.scroll_view : ScrollArea, ScrollAreaAxis,
    ScrollLayout, scrollLayout;
import sparkles.ui.geometry : Rect;
import sparkles.ui.pointer_affordance : Affordance;
import sparkles.ui.state : CaptureState;
import sparkles.ui_tui : Grid;

import sparkles.doc_view.document : Document;
import live_types : applyTip, LiveTypesSession;
import project_state : dubBuildFor;
import settings : DubBuildSettings;
import picker_view : pickerOriginRow;
import tui : PreviewTui;

/// The host's own document loader — the same delegate `hue view` loads with.
alias PreviewLoader = Document delegate(string path) @system;

/// ditto
struct PickerDocPane
{
    PreviewTui pane;
    PreviewLoader load;
    /// Selection-movement debounce before a load happens at all.
    Duration loadDelay = 150.msecs;
    /// Dwell before the live-types oracle starts for the shown document.
    Duration overlayDelay = 2.seconds;
    /// Master switch for the dwell-started oracle (tests turn it off).
    bool liveOverlays = true;
    /// The global dub build (`dub` section); the shown document's package
    /// entry is laid over it per oracle (`PRJ19`). The host refreshes it on open.
    DubBuildSettings dubBuild;
    /// What the host's pointer can do — feeds the bars' hover/expand easing
    /// (`IXB10`). The window host overrides with its own profile.
    InputCapabilities caps = cellPointer;

    private Grid grid;
    private CaptureState barCap;
    private MonoTime lastEase;
    private bool easeArmed;
    private bool barsEasing;
    private string wantedPath;
    private string shownPath;
    private MonoTime wantedAt;
    private MonoTime shownAt;
    private bool loadPending;
    private bool liveStarted;
    private LiveTypesSession* live;

    /// The picker's selection landed on `path` (empty = nothing selected).
    void select(string path) @system
    {
        selectAt(path, 0, null);
    }

    /**
    ditto, landing on a position and highlighting a needle (`PKS2`).

    A grep preview that opens at the top of the file shows the reader the
    one part of the document they did not ask about. The row already knows
    where its hit is (`PKC3`), so the preview lands there and lights the
    match with the SAME `vm.search` the in-document search uses — the row's
    highlight and the preview's are then one implementation, which is the
    whole point of `FND`'s unification.

    Re-applied whenever the shown document changes, because the jump reads
    laid-out rows and those do not exist until the load has rebuilt them.
    */
    void selectAt(string path, uint line, const(char)[] needle) @system
    {
        const sameSpot = path == wantedPath && line == wantedLine
            && needle == wantedNeedle;
        if (sameSpot)
            return;
        wantedPath = path;
        wantedLine = line;
        wantedNeedle = needle.idup;
        wantedAt = MonoTime.currTime;
        // A move WITHIN the shown document needs no reload — only the jump.
        loadPending = path.length != 0 && path != shownPath;
        if (!loadPending && path.length && path == shownPath)
            applyLocation();
    }

    private uint wantedLine;
    private string wantedNeedle;

    /// Light the needle and scroll to the wanted line, in that order: the
    /// search rebuilds match rects the jump does not disturb, and the jump
    /// reads rows the search does not move.
    private void applyLocation() @system
    {
        if (wantedNeedle.length)
            pane.vm.search(wantedNeedle);
        else
            pane.vm.clearSearch();
        if (wantedLine != 0)
            pane.vm.gotoSrcLine(wantedLine - 1);
    }

    /// Follow the host's theme; a real change relayouts the shown document.
    void syncTheme(size_t index) @system
    {
        if (pane.themeIndex == index || index >= pane.themes.length)
            return;
        pane.setTheme(index);
        if (shownPath.length)
            pane.relayout();
    }

    /**
    Advance the debounce/dwell clocks and drain the oracle. Call once per
    frame/pass; returns whether the pane's picture changed.
    */
    bool tick() @system
    {
        bool changed;
        const now = MonoTime.currTime;
        if (loadPending && now - wantedAt >= loadDelay)
        {
            loadPending = false;
            stopLive();
            liveStarted = false;
            shownPath = null;
            if (load !is null && wantedPath.length)
            {
                Document doc;
                bool loaded;
                try
                {
                    doc = load(wantedPath);
                    loaded = true;
                }
                catch (Exception)
                {
                }
                if (loaded)
                {
                    pane.setDocument(doc.title, doc.source, doc.events,
                        doc.preview, startPreview: true, doc.twoslash,
                        doc.lang, doc.diffDoc, doc.diffSides, doc.diffSession,
                        doc.diffEmphasis);
                    shownPath = wantedPath;
                    shownAt = now;
                    // After the load, never before: the jump reads laid-out
                    // rows, which do not exist until `setDocument` has
                    // rebuilt them.
                    applyLocation();
                }
                changed = true;
            }
        }
        if (!loadPending && liveOverlays && !liveStarted && shownPath.length
            && now - shownAt >= overlayDelay)
        {
            liveStarted = true;
            startLive();
        }
        // The bars' hover/expand easing (`IXB10`) — run on the pane's OWN
        // machines (`vm.scroll`), so the hosts paint the preview's bars
        // exactly as they paint the main document pane's and the two cannot
        // look different again.
        if (easeArmed && pane.themes.length)
        {
            const vBefore = pane.vm.scroll.vAnim.percent;
            const hBefore = pane.vm.scroll.hAnim.percent;
            const dt = cast(float)((now - lastEase).total!"hnsecs")
                / 10_000_000.0f;
            pane.vm.scroll.easeV(caps, dt);
            pane.vm.scroll.easeH(caps, dt);
            barsEasing = pane.vm.scroll.vAnim.percent != vBefore
                || pane.vm.scroll.hAnim.percent != hBefore;
            changed |= barsEasing;
        }
        lastEase = now;
        easeArmed = true;
        changed |= pollLive();
        return changed;
    }

    /// How soon the host must wake this pane again (`Duration.max` = idle).
    /// The terminal host folds this into its input-wait deadline.
    Duration nextDeadline() @system
    {
        const now = MonoTime.currTime;
        Duration result = barsEasing ? 33.msecs : Duration.max;
        if (loadPending)
        {
            const elapsed = now - wantedAt;
            result = elapsed >= loadDelay ? 1.msecs : loadDelay - elapsed;
        }
        else if (liveOverlays && !liveStarted && shownPath.length)
        {
            const elapsed = now - shownAt;
            const wait = elapsed >= overlayDelay ? 1.msecs
                : overlayDelay - elapsed;
            if (wait < result)
                result = wait;
        }
        if (live !is null && 33.msecs < result)
            result = 33.msecs; // the oracle's poll cadence (`liveTick`)
        return result;
    }

    /**
    Paint into the pane's own grid at `cols`×`rows` and return it. The host
    places those cells — the terminal copies them into its frame grid, the
    window draws them through the font set — so the pane itself never needs
    a paint origin.
    */
    ref Grid paint(int cols, int rows) @system
    {
        import sparkles.ui_tui : CellStyle, Color;

        grid.resize(cast(ushort)(cols > 0 ? cols : 1),
            cast(ushort)(rows > 0 ? rows : 1));
        if (pane.themes.length == 0)
            return grid; // unwired (nothing opened yet); an empty grid
        const resized = colsShown != cols || rowsShown != rows;
        colsShown = cols;
        rowsShown = rows;
        pane.originX = 0;
        // The host owns the bar (parity with the main document pane): the
        // pane paints no bar of its own, and the last column is its
        // reserved gutter — background here, the host's bar over it.
        pane.externalScroll = true;
        // A preview is a window onto a document, not a viewer of one
        // (`PKL2`): the panel's header already names the file, so the
        // pane's own status bar repeats it, and its fold column offers an
        // interaction nobody came to the picker for. Both cost space the
        // narrower half of an overlay does not have.
        pane.bareChrome = true;
        const paneCols = cols > 1 ? cols - 1 : cols;
        pane.resize(paneCols, rows);
        if (resized && shownPath.length)
            pane.relayout();
        pane.paint(grid);
        if (cols > 1)
            grid.fillRect(cast(ushort)(cols - 1), 0, 1,
                cast(ushort)(rows > 0 ? rows : 1),
                CellStyle(bg: Color.fromRgb(pane.vm.pageBg)));
        return grid;
    }

    /**
    The bar geometry the hosts paint and this pane routes pointers through
    (`SCV7`) — hole-local, one derivation for both, over the pane's own
    `vm.scroll` machines. Vertical only: the preview is a glance, and its
    horizontal overflow stays on the keys (`zh`/`zl`) and the shifted wheel.
    */
    ScrollLayout bars() @system
    {
        // The pane's own body rect, not an arithmetic guess at it. The
        // literal this replaced (`Rect(0, 1, cols, rows - 2)`) encoded a
        // header and a status bar that `bareChrome` removes, so the
        // horizontal bar sat two rows above the document's last line.
        // Vertical extent from the pane, horizontal from the hole: the pane
        // is sized to `cols - 1` because the host RESERVES the last column
        // as the bar's gutter, so the pane's own width is one short of the
        // lane the bar lives in.
        return scrollLayout(ScrollArea(
            rect: Rect(0, pane.docBody.y, colsShown, pane.docBody.height),
            v: ScrollAreaAxis(content: pane.docRows,
                viewport: pane.docViewRows, gutter: 1),
            // The horizontal axis was declared dead here, with the reasoning
            // that the preview "is a glance" and its sideways overflow could
            // live on the keys. That holds for a files picker, where the
            // preview is orientation. It does not hold for grep: the hit is
            // at a COLUMN, and a document whose lines run past the pane puts
            // the matched text off the right edge of the very pane that
            // exists to show it.
            h: ScrollAreaAxis(content: pane.vm.contentCols,
                viewport: pane.vm.widthCols, gutter: 1)));
    }

    private int colsShown, rowsShown;

    /**
    A preview track rect in overlay-absolute $(B cells) (`SCV7`).

    Named, and returning cells, because the alternative is what shipped: the
    window multiplied the same expression by `cellW`/`cellH` before handing
    it to a canvas that scales cells to pixels itself, so the bar was drawn
    at roughly `cellW` times its intended offset — far outside the window.
    Hit-testing used the cell rect and was correct, which is why the bars
    were $(B functional but invisible): clicking where they should have been
    scrolled the pane.

    Both hosts now ask for the rect instead of composing it, so neither can
    disagree with the canvas about the unit.
    */
    static Rect barRectCells(in Rect track, int originX, int holeX, int holeY)
        @safe pure nothrow @nogc
        => Rect(originX + holeX + track.x, pickerOriginRow + holeY + track.y,
            track.width, track.height);

    /**
    An event the picker's routing forwarded (`PKL7`) — a key while the
    preview holds the focus, or a pointer/wheel event over the hole with its
    position already pane-local. The document pane's whole input surface
    applies — scrolling, search, wrap, the `z` folds, its own scrollbar
    grabs — but host-level intents must not escape a preview. `quit` is
    swallowed (the return value is dropped) and the pane's intent flags are
    cleared, so a `<leader>ff` typed $(I into the preview) cannot re-open
    the picker.
    */
    void forward(in Event e) @system
    {
        // The bar rung first (`DCK13`'s shape): a pointer over the gutter —
        // or owned by a bar grab — drives the pane's own `vm.scroll`
        // machines through the shared step, exactly as the dock drives the
        // main pane's; everything else is the pane's.
        bool routed;
        e.match!(
            (in PointerEvent p) { routed = stepBars(p); },
            (_) {});
        if (!routed)
            cast(void) pane.handle(e);
        pane.pickerRequested = false;
        pane.inspectorToggleRequested = false;
    }

    /// What the pointer is over in the preview (`INP29`): its bars, else
    /// whatever the document pane says — its text, a link, a control.
    Affordance pointerAffordance() const @safe pure nothrow @nogc
        => overBar != Affordance.inert ? overBar : pane.pointerAffordance();

    private Affordance overBar;

    private bool stepBars(in PointerEvent p) @system
    {
        const lay = bars();
        const overV = lay.vPointer(p).over;
        const overH = lay.hPointer(p).over;
        overBar = overV ? Affordance.scrollY : overH ? Affordance.scrollX : Affordance.inert;
        const wasGrab = pane.vm.scroll.grabbing;
        barCap = pane.vm.scroll.stepV(barCap, 1, p, pane.vm.top, lay);
        barCap = pane.vm.scroll.stepH(barCap, 2, p,
            pane.vm.hsb.offset, lay);
        if (p.action == PointerAction.release)
            barCap = barCap.released(); // the central release (`STM11`)
        pane.vm.top = pane.vm.scroll.v.offset;
        pane.vm.hsb = pane.vm.scroll.h;
        return overV || overH || wasGrab || pane.vm.scroll.grabbing;
    }

    /// ditto
    void forwardKey(in KeyEvent k) @system
    {
        forward(Event(k));
    }

    /// The picker closed: stop the oracle, keep the document (a reopen on
    /// the same selection shows instantly).
    void close() @system
    {
        loadPending = false;
        stopLive();
        liveStarted = false;
    }

    /// ditto — and the host is exiting.
    void shutdown() @system
    {
        close();
    }

private:
    // The same shape the workspace runs for its main pane (`PRJ12`), minus
    // the diff-side oracles: one session for the shown document, silenced
    // stderr, dropped on failure without a notice — a preview must never
    // interrupt the host to explain itself.
    void startLive() @system
    {
        if (!shownPath.endsWith(".d") || pane.twoslashPayload.code.length)
            return;
        string reason;
        live = LiveTypesSession.start(shownPath, reason,
            silenceChildStderr: true, build: dubBuildFor(shownPath, dubBuild).build);
    }

    void stopLive() @system
    {
        if (live is null)
            return;
        live.shutdown();
        live = null;
    }

    bool pollLive() @system
    {
        if (live is null)
            return false;
        bool changed;
        live.poll();
        if (live.payloadReady)
        {
            pane.attachTwoslash(live.takePayload());
            changed = true;
        }
        foreach (answer; live.takeAnswers())
            changed |= applyTip(pane.twoslashPayload, answer);
        if (live.failed)
            stopLive();
        return changed;
    }
}

@("picker.preview.debounceLoadsOnlyTheDwelledSelection")
@system
unittest
{
    import core.time : Duration;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.ui.theme : Theme;
    import sparkles.ui.themes : builtinDark;

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PickerDocPane preview;
    preview.liveOverlays = false;
    preview.loadDelay = Duration.zero;
    preview.pane.names = names[];
    preview.pane.themes = themes[];
    preview.pane.labels = LabelSet.standard();

    string[] loads;
    preview.load = delegate Document(string path) @system {
        loads ~= path;
        Document doc;
        doc.title = path;
        doc.source = "int x;\n";
        doc.events = [HighlightEvent.sourceSpan(0, doc.source.length)];
        return doc;
    };

    // Same selection twice: one load. A zero debounce loads on the next tick.
    preview.select("a.d");
    preview.select("a.d");
    assert(preview.tick());
    assert(loads == ["a.d"]);
    assert(!preview.tick(), "an unchanged selection re-loads nothing");

    // The pane paints its document into its own grid at any size.
    auto g = &preview.paint(40, 8);
    string all;
    foreach (y; 0 .. g.rows)
        foreach (x; 0 .. g.cols)
            all ~= (*g)[cast(ushort) x, cast(ushort) y].grapheme;
    import std.algorithm.searching : canFind;

    assert(all.canFind("int x;"), all);

    preview.select("b.d");
    assert(preview.tick());
    assert(loads == ["a.d", "b.d"]);
    preview.shutdown();
}

@("picker.preview.hostOwnedBarsDriveThePane")
@system
unittest
{
    import core.time : Duration;
    import sparkles.input.events : PointerButton;
    import sparkles.syntax : HighlightEvent, LabelSet;
    import sparkles.ui.theme : Theme;
    import sparkles.ui.themes : builtinDark;
    import sparkles.ui.geometry : Point;

    static immutable(Theme)[1] themes = [builtinDark];
    static immutable string[1] names = ["dark"];

    PickerDocPane preview;
    preview.liveOverlays = false;
    preview.loadDelay = Duration.zero;
    preview.pane.names = names[];
    preview.pane.themes = themes[];
    preview.pane.labels = LabelSet.standard();
    preview.load = delegate Document(string path) @system {
        Document doc;
        doc.title = path;
        foreach (i; 0 .. 40)
            doc.source ~= "int line;\n";
        doc.events = [HighlightEvent.sourceSpan(0, doc.source.length)];
        return doc;
    };
    preview.select("long.d");
    assert(preview.tick());
    cast(void) preview.paint(40, 12);

    // The bar geometry is host-shared and hole-local: the reserved gutter is
    // the last column, spanning the body rows.
    //
    // A preview is BARE (`PKL2`) — no header, no status bar — so its body is
    // the whole pane: rows 0..11 of twelve, not 1..10. This assertion read
    // `Rect(39, 1, 1, 10)` while `bars()` derived the rect from a literal
    // that encoded the two chrome rows, and the two agreed with each other
    // and not with the pane, which is how the horizontal bar came to sit two
    // rows above the document's last line.
    const lay = preview.bars;
    assert(lay.vLive, "an overflowing document has a live bar");
    assert(lay.vTrack == Rect(39, 0, 1, 12));
    assert(lay.vTrack.y == preview.pane.docBody.y
        && lay.vTrack.height == preview.pane.docBody.height,
        "and it spans exactly the rows the pane's body occupies");

    // A press on the thumb and a drag scroll the DOCUMENT, through the
    // pane's own `vm.scroll` machine — the same one the main document pane
    // runs, which is the whole parity point.
    const before = preview.pane.vm.top;
    preview.forward(Event(PointerEvent(pos: Point(39, 0),
        action: PointerAction.press, button: PointerButton.left)));
    assert(preview.pane.vm.scroll.grabbing, "a thumb press grabs");
    preview.forward(Event(PointerEvent(pos: Point(39, 6),
        action: PointerAction.drag, button: PointerButton.left)));
    assert(preview.pane.vm.top > before, "a bar drag scrolls the document");
    preview.forward(Event(PointerEvent(pos: Point(39, 6),
        action: PointerAction.release, button: PointerButton.left)));
    assert(!preview.pane.vm.scroll.grabbing, "the release ends the grab");

    // The easing clock runs on the pane's own anim machines, so the hosts
    // can paint the same hover/expand animation the document pane has.
    preview.pane.vm.scroll.v = preview.pane.vm.scroll.v.hoveredNow(true);
    cast(void) preview.tick(); // arms the clock
    import core.thread : Thread;
    import core.time : msecs;

    Thread.sleep(20.msecs);
    cast(void) preview.tick();
    assert(preview.pane.vm.scroll.vAnim.percent > 0,
        "the hover expansion eases");
    preview.shutdown();
}

@("picker_preview.barRectIsCellsNotPixels")
@safe pure nothrow @nogc
unittest
{
    // The bug this pins shipped and was reported twice: the window composed
    // this rect itself and multiplied it by `cellW`/`cellH` before handing it
    // to a canvas that scales cells to pixels on its own. The bar was then
    // drawn about `cellW` times further out than intended — off the window
    // entirely — while hit-testing used the unscaled cell rect and worked.
    // "Not visible, though functional" is the exact signature of a unit
    // mismatch between the paint path and the hit path.
    const track = Rect(29, 3, 1, 16);
    const r = PickerDocPane.barRectCells(track, originX: 12, holeX: 31,
        holeY: 1);

    // Cells: the sum of the origins, not a pixel product of them.
    assert(r.x == 12 + 31 + 29);
    assert(r.y == 1 + 1 + 3);
    assert(r.width == 1 && r.height == 16,
        "the track's own extent passes through unscaled");

    // The guard that matters: a plausible cell coordinate stays small. A
    // pixel-space rect for the same track would be in the thousands, which
    // is how it left the window.
    assert(r.x < 1000 && r.y < 1000);
}
