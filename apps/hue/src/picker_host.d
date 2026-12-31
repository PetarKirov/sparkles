/**
The picker's host glue, shared by the window and the terminal workspace.

`picker` owns the presentation-free state and the generation scheduler;
`picker_view` owns the widget tree; `picker_sources` owns the corpus. What a
host still needed was the plumbing between them — open/close, the modal key
policy, the per-frame poll, and the accept handshake — and writing it twice
is how the two backends would have drifted. Painting stays host-specific
(each interprets the shared widget tree through its own canvas); everything
that decides stays here.
*/
module picker_host;

import core.time : Duration, msecs;

import sparkles.base.unique : makeUnique, Unique;
import sparkles.event_horizon.raw_pool : RawPoolResult;
import sparkles.fuzzy : CandidateSnapshot, DefaultFuzzyCaps, FuzzyLimits,
    Location, MatchConfig, MatcherWorkspace, parseQuery, positions,
    RankedResult, TextRange;
import sparkles.input.capability : cellPointer, InputCapabilities;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.input.events : Event, Key, KeyEvent, match, PointerAction,
    PointerButton, PointerEvent, WheelEvent;
import sparkles.ui.focus : ScopeFocus;
import sparkles.ui.geometry : Constraints, Point, Rect;
import core.time : MonoTime;

import sparkles.ui.layout : Frame, layout;
import sparkles.ui.pointer_affordance : Affordance;
import sparkles.ui.widget : WidgetTree;

import keymap : Command, commandFor, KeyContext, Scope_;
import picker : PickerScheduler, PickerState;
import sparkles.source_view.search : SearchPolicy;

import picker_grep : GrepFinder, modeLabel, PickerSource, ScanStep;
import picker_sources : ChoiceFinder, collectFilesFinder, FilesFinder,
    PickerTarget;
import sparkles.ui.components.scroll_body : scrollSeconds;
import sparkles.ui.components.scroll_view : ScrollArea, ScrollAreaAxis,
    scrollLayout;
import sparkles.ui.state : CaptureState;

import picker_view : GrepRowText, pickerListBox, PickerHits,
    pickerMaxPanelRows;
import sparkles.ui.hit_ids : HitRegistry;
import picker_view : PickerGeometry, PickerLayout, pickerPreviewRect,
    pickerView, RowHighlight;

/// What a modal event did — the host acts on `accepted` (open the file),
/// hands `previewEvent` to the preview document pane on `preview`, and
/// repaints on the rest.
enum PickerAction : ubyte
{
    consumed, /// state changed (or the event was swallowed); still open
    closed,   /// the picker dismissed itself
    accepted, /// a row was accepted — `acceptedTarget` names where to go
    preview,  /// forward `previewEvent` to the preview document pane
}

/**
The most rows the list can paint at once — an array bound, not a policy.

The ACTUAL viewport is `pickerListBox(geometry).rows`, which follows the
panel. This is only the compile-time ceiling the per-row highlight arrays are
sized to, so it must cover the tallest panel `pickerMaxPanelRows` allows
minus its chrome. It was 16, which is why a forty-row panel painted sixteen
rows and left the rest empty.
*/
enum size_t pickerVisibleRows = pickerMaxPanelRows;

/// Ranked results the picker KEEPS — deeper than the viewport, so the list
/// scrolls through the ranking instead of the ranking being truncated to
/// whatever fits.
///
/// These were one number while every source was a file picker, where typing
/// refines faster than scrolling and a handful of top hits answer the
/// question. Grep does not behave that way: the wanted hit is routinely
/// past the first screen, and a query that cannot be narrowed further
/// (`PKC17`'s literal needle) leaves scrolling as the only move.
enum size_t pickerTopK = 128;

/**
A host's picker, owned off the collected heap.

`Unique` keeps the host address-stable and registers its pointer-bearing
metadata as a collector root so retained corpus snapshots and finder paths stay
reachable. The worker-plus-fallback matcher arenas and render-time positions
matcher are separately owned pointer-free allocations: their large arenas are
never part of the host's scanned root range.
*/
alias OwnedPicker = Unique!PickerHost;

/**
One host-owned picker: corpus, scheduler, state, and the modal key policy.

Non-copyable (the scheduler's generation slots are address-stable), so hosts
hold an $(LREF OwnedPicker) built on first open — a user action, under hue's
startup/shutdown allocation carve-out (`NFR1`). `shutdown` must run before
the host exits; it stops the worker pool.
*/
struct PickerHost
{
    @disable this(this);

    PickerState!pickerTopK state;
    /// The view's hit blocks, the ones its last tree was built with.
    PickerHits hits;

    /// Asks `registry` for the view's hit blocks (`INP27`): call it every
    /// frame the picker is shown, before $(LREF buildView).
    void claimHits(ref HitRegistry registry, size_t instance = 0) @safe pure nothrow @nogc
    {
        hits = PickerHits.claim(registry, instance);
    }
    PickerScheduler!(DefaultFuzzyCaps, pickerTopK) scheduler;
    FilesFinder finder;
    /**
    The content-search corpus, live when `source == PickerSource.grep`.

    Held BESIDE the files finder rather than selected by templating
    `PickerHost` on its source: the scheduler leases exclusive matcher scratch,
    and a template would duplicate it once per source. Dispatch is
    a `final switch`, so the compiler proves every arm
    is answered.
    */
    GrepFinder grep;
    /// The host-built value list, live when `source == PickerSource.choices`
    /// (`PKS11`). Ranked by the same scheduler as the files corpus.
    ChoiceFinder choices;
    /// Which corpus the open picker is showing.
    PickerSource source;
    /// Set with `acceptedTarget` when the accepted row is a choice: the value
    /// it picks (`null` for a row that picks "none").
    string acceptedChoice;
    /// Set by `handleKey` when it returns `PickerAction.accepted`.
    /// Where the accepted row goes (`PKC3`): a path when the source is
    /// file-backed, plus a line/column when the source has a position to
    /// name. `acceptedPath` remains as the file-only view of it.
    PickerTarget acceptedTarget;
    /// ditto — the path half, for hosts that only open files.
    string acceptedPath() const @safe pure nothrow @nogc
        => acceptedTarget.path;
    /// Which picker pane owns the keyboard (`FOC2`/`PKL7`) — the value
    /// `KeyContext.pickerFocus` carries into resolution, and the view reads
    /// for its chrome. Reset to the prompt on every open.
    ScopeFocus!Scope_ focus = ScopeFocus!Scope_(Scope_.pickerInput);
    /// Set when `handleKey`/`handleOverlay` return `PickerAction.preview`:
    /// the event the host must hand the preview document pane, with any
    /// position already pane-local.
    Event previewEvent;

    /// A press inside the preview hole grabs the pointer for the pane
    /// (`STM11`): drags and the release forward wherever they stray, so its
    /// scrollbar grabs survive leaving the hole.
    private bool previewGrab;

    /**
    One frame of the list (`SCV14`, `IXB10`): its glide or fling, through the
    list's own axis (`PickerState.tick`), and both bars' hover easing. Before
    the bars were stepped here, each had a live `hovered` flag and an
    animation nothing advanced, so they painted at a constant width.
    */
    private bool easeBars() @system
    {
        import core.time : MonoTime;

        if (!state.active)
            return false;
        const now = MonoTime.currTime;
        scope (exit) lastEase = now;
        if (!easeArmed)
        {
            easeArmed = true;
            return false;
        }
        const dt = cast(float)((now - lastEase).total!"hnsecs") / 10_000_000.0f;
        return state.tick(dt > 0.1f ? 0.1f : dt);
    }

    /**
    Takes the target's capabilities (`SCV14`): on a target that cannot show a
    fraction, or asks for reduced motion, the list steps whole rows at once;
    elsewhere a notch glides through the rows by the fraction, which the view
    paints (`PickerState.rowFrac`).
    */
    void adoptTarget(in TargetCapabilities target, in InputCapabilities input) @safe pure nothrow @nogc
    {
        state.adopt(target, input);
    }

    private MonoTime lastEase;
    private bool easeArmed;

    /// The monotonic seconds the list's wheel tracking reads: a seam a test
    /// drives, so a lift lands inside the fling window deterministically.
    double function() @safe nothrow @nogc clock = &scrollSeconds;

    // A fresh list starts still, at its top.
    private void resetList() @safe nothrow @nogc
    {
        cast(void) state.scrollRowsTo(0);
        state.settle();
    }

    /// What the host's pointer can do — feeds the bar's hover easing.
    InputCapabilities caps = cellPointer;

    /// Capture for the list's horizontal bar (`STM11`). A grab owns the
    /// pointer until release, so a drag that strays off the track keeps
    /// scrolling rather than falling into the row-selection arm.
    private CaptureState barCap;

    /// The capture id the list's bar arbitrates under — distinct from the
    /// preview pane's, which runs its own.
    private enum size_t listBarCapId = 2;
    /// ditto, for the vertical bar — a distinct id so the two arbitrate
    /// separately and a grab on one never claims the other.
    private enum size_t listVBarCapId = 3;

    /// The pane order `Tab` cycles (`pickerFocusNext`/`Prev`).
    static immutable Scope_[3] paneOrder =
        [Scope_.pickerInput, Scope_.pickerList, Scope_.pickerPreview];

    private alias Pool = typeof(scheduler).Pool;
    private Pool pool;
    private bool poolLive;
    private bool poolTried;

    // Render-time decor, refreshed when the rows change: fuzzy-match byte
    // ranges per visible row (the positions-on-demand doctrine — never
    // stored on results), and the resolved selected path the hosts feed
    // their preview document pane with.
    private Unique!(MatcherWorkspace!DefaultFuzzyCaps) positionsWorkspace;
    // Indexed by PAINTED row, not by ranked row: highlights are only worth
    // deriving for what the reader can see, and with the kept top-K deeper
    // than the viewport, deriving all of them would run the positions tier
    // over rows nobody is looking at.
    private TextRange[maxRowRanges][pickerVisibleRows + 1] rowRanges; // + the row a fraction reveals
    private size_t[pickerVisibleRows + 1] rowRangeCounts;
    private size_t selectedIndex_ = size_t.max;
    private string selectedPath_;

    private enum size_t maxRowRanges = 8;

    /// One duration-bounded search step per request/poll (`PIK5`);
    /// config-owned (`picker.stepBudgetMs`), seeded with the historical 4.
    Duration stepBudget = 4.msecs;

    /**
    Re-walk `root` (fresh corpus — the picker must see files created since
    the last open), reset the prompt, and rank the whole corpus under the
    empty query. The walk is the documented synchronous seam of `PKS1`;
    the streaming walk is later picker work.
    */
    void open(string root, const(string)[] includeGlobs = null,
        const(string)[] excludeGlobs = null) @system
    {
        source = PickerSource.files;
        startPool();
        scheduler.cancel(); // running generations retire against the old corpus
        finder = collectFilesFinder(root, includeGlobs, excludeGlobs);
        state.viewRows = pickerVisibleRows; // paint 16, keep `pickerTopK`
        state.open();
        resetList();
        focus = ScopeFocus!Scope_(Scope_.pickerInput);
        selectedIndex_ = size_t.max;
        selectedPath_ = null;
        refreshHighlights();
        request();
    }

    // The scheduler's setup, shared by every source the fuzzy scheduler ranks.
    private void startPool() @system
    {
        initializeWorkspaces();
        if (!poolTried)
        {
            // One worker plus an exclusive UI-fallback arena. The search is
            // chunked and cancellable; startup or submission failure is the
            // documented degradation (`PIK8`), taking the same bounded step
            // synchronously rather than sharing a worker's active scratch.
            poolTried = true;
            poolLive = Pool.start(pool, 1) == RawPoolResult.accepted;
            if (poolLive)
                scheduler.attach(pool);
        }
        scheduler.initialize();
    }

    /**
    Open the **grep** source over `root` (`PKS2`).

    Same shape as `open`, and deliberately a separate entry point rather
    than a flag: the two sources disagree about what a generation IS — the
    files corpus is walked once and searched repeatedly, while grep re-walks
    nothing and re-reads per query — so sharing one function would mean a
    branch in every line of it.
    */
    void openGrep(string root, const(string)[] includeGlobs = null,
        const(string)[] excludeGlobs = null) @system
    {
        source = PickerSource.grep;
        initializeWorkspaces();
        scheduler.cancel(); // the fuzzy scheduler owns nothing here
        grep.openCorpus(root, includeGlobs, excludeGlobs);
        state.viewRows = pickerVisibleRows;
        state.open();
        resetList();
        focus = ScopeFocus!Scope_(Scope_.pickerInput);
        selectedIndex_ = size_t.max;
        selectedPath_ = null;
        rowRangeCounts[] = 0;
        request();
    }

    /**
    Open the **choices** source over `rows` (`PKS11`): a short list the host
    built, ranked like the files corpus. The preview follows each row's
    target, and accepting one sets `acceptedChoice`.
    */
    void openChoices(ChoiceFinder rows) @system
    {
        source = PickerSource.choices;
        startPool();
        scheduler.cancel();
        choices = rows;
        state.viewRows = pickerVisibleRows;
        state.open();
        resetList();
        focus = ScopeFocus!Scope_(Scope_.pickerInput);
        selectedIndex_ = size_t.max;
        selectedPath_ = null;
        refreshHighlights();
        request();
    }

    /// ditto
    void close() @safe nothrow @nogc
    {
        state.close();
        resetList();
        scheduler.cancel();
    }

    /// Stops the worker pool. Call once, when the host exits.
    void shutdown() @system
    {
        close();
        if (poolLive)
        {
            cast(void) pool.shutdown(true);
            poolLive = false;
        }
    }

    /// The immutable corpus generation the rows index into — the same value
    /// the scheduler searches, so the view cannot resolve rows against a
    /// different snapshot.
    CandidateSnapshot snapshot() const @trusted pure nothrow @nogc
    {
        // A grep row resolves through `GrepFinder`, not through a candidate
        // snapshot — its rows are lines, and a snapshot describes paths.
        // The view reads `grepRows` for those, and never indexes this.
        final switch (source)
        {
        case PickerSource.files: return finder.snapshot();
        case PickerSource.choices: return choices.snapshot();
        case PickerSource.grep: return CandidateSnapshot.init;
        }
    }

    /// Whether the loop must keep ticking to make progress (a running or
    /// pending generation) rather than blocking on input.
    bool busy() const @safe nothrow @nogc
        => state.active && (state.searching || scheduler.hasInFlight
            || grep.searching || state.scrolling);

    /// Documents scanned per frame in grep mode. A budget in FILES rather
    /// than milliseconds: the scan is clock-free so it can run on the pool,
    /// and the host already ticks once per frame.
    enum size_t grepDocsPerFrame = 64;

    /// The case rule both the viewer and the picker obey (`FND`).
    SearchPolicy searchPolicy;

    /**
    Dispatch completions and publish the newest partial page. Call once per
    frame/pass; returns whether anything the host renders changed.
    */
    bool poll() @system
    {
        if (!state.active && !scheduler.hasInFlight)
            return false;
        // The list's glide and the bars' easing step every pass, whatever else
        // changed, so a coast keeps its pace while results stream in.
        const ticked = easeBars();
        const before = fingerprint();
        final switch (source)
        {
        case PickerSource.files:
        case PickerSource.choices:
            scheduler.poll(state);
            break;
        case PickerSource.grep:
            // One frame's worth of documents, then publish what is admitted
            // so far — the list grows rather than appearing all at once.
            if (grep.searching)
            {
                cast(void) grep.step(grepDocsPerFrame);
                publishGrep();
            }
            break;
        }
        const changed = fingerprint() != before;
        if (changed)
            refreshHighlights();
        return changed || ticked;
    }

    /// The selected row's resolved absolute path (null when nothing is
    /// selected) — what the hosts feed their preview document pane.
    string selectedPath() @system
    {
        const index = state.selectedCorpusIndex;
        if (index != selectedIndex_)
        {
            selectedIndex_ = index;
            final switch (source)
            {
            case PickerSource.files:
                selectedPath_ = finder.resolve(index).path;
                break;
            case PickerSource.choices:
                selectedPath_ = choices.resolve(index).path;
                break;
            case PickerSource.grep:
                selectedPath_ = grep.resolve(index).path;
                break;
            }
        }
        return selectedPath_;
    }

    /**
    Build this frame's widget tree — the shared view plus the host-derived
    decor (match highlights, the preview panel's heading). Both canvases
    interpret one tree, so the two backends cannot drift.
    */
    WidgetTree buildView(PickerGeometry geometry,
        PickerLayout preset = PickerLayout.default_) @system
    {
        import std.path : baseName;

        RowHighlight[pickerVisibleRows + 1] highlights;
        const shown = state.painted.length;
        foreach (i; 0 .. shown)
            highlights[i] = RowHighlight(rowRanges[i][0 .. rowRangeCounts[i]]);
        const path = selectedPath();

        // Grep rows and their mode indicator, for the grep source only. The
        // view takes plain data, so it never learns what a scanner is.
        GrepRowText[pickerVisibleRows + 1] rows;
        const(char)[] mode;
        final switch (source)
        {
        case PickerSource.files:
        case PickerSource.choices:
            break;
        case PickerSource.grep:
            foreach (i, ranked; state.painted)
                rows[i] = grep.rowText(ranked.corpusIndex);
            mode = modeLabel(grep.grepMode, grep.fellBack);
            break;
        }

        // Both viewports from ONE derivation of the panel's content box.
        // They were a constant 16 rows and a `panelCols - 2` guess before:
        // the list painted sixteen rows however tall the panel grew, and
        // the horizontal scroll stopped two columns short of the longest
        // row because the guess forgot one of the two padding columns.
        const listBox = pickerListBox(geometry);
        state.viewCols = listBox.cols;
        state.viewRows = listBox.rows > pickerVisibleRows
            ? pickerVisibleRows : listBox.rows;
        auto tree = pickerView(state, snapshot,
            highlights[0 .. shown],
            path.length ? baseName(path) : null, geometry, preset,
            focus.focused,
            source == PickerSource.grep ? rows[0 .. shown] : null, mode, hits);

        // The list's extent, measured off the tree that was just built
        // rather than re-derived — the rendered spans ARE the row, so
        // nothing can drift between what is painted and what the bar
        // describes. Rows are trimmed by exactly `hOffset` cells, so adding
        // it back recovers the untrimmed width of the widest one.
        {
            import sparkles.source_view.search : columnWidth;
            import sparkles.ui.widget : WidgetKind;

            size_t widest;
            foreach (ref const node; tree.nodes)
            {
                if (node.kind != WidgetKind.rich)
                    continue;
                size_t w;
                foreach (ref const sp; node.spans)
                    w += columnWidth(sp.text);
                if (w > widest)
                    widest = w;
            }
            state.contentCols = widest == 0 ? 0 : widest + state.hOffset;
        }
        return tree;
    }

    /// The `:line[:col]` suffix the prompt currently carries (`PKQ4`), or
    /// an absent `Location`. Parsed on acceptance only — never per
    /// keystroke, where the search path already parses the query.
    private Location promptLocation() @system
    {
        auto parsed = parseQuery(state.prompt.text,
            positionsWorkspace.get.textWorkspace);
        return parsed.hasError ? Location.init : parsed.value.location;
    }

    /// The resolution context the picker's keys live in: the modal flag plus
    /// the focused pane (`FOC4` — modality is context gating).
    KeyContext keyContext() const @safe pure nothrow @nogc
        => KeyContext(pickerActive: true, pickerFocus: focus.focused,
            grepActive: source == PickerSource.grep);

    /// Do the clipboard work the prompt asked for (`EDY5`), searching again
    /// when a paste changed the query.
    void serveClipboard(Clipboard)(in Clipboard clipboard)
    {
        if (state.prompt.serve(clipboard))
            request();
    }

    /**
    The modal key policy, identical in both hosts — and, since `PKL7`, table
    rows rather than a hand-written waterfall: the `picker*` scopes of
    `hueBindings` resolve the chords, the focused pane selects which rows are
    reachable, and this dispatch only answers the picker's own commands.

    The fallback rung (`FOC4`) is what an $(I unbound) key means per pane:
    prompt text in the input pane, a refocus-and-type from the list (a
    printable is always a query edit — snacks.picker's affordance), and a
    forwarded key in the preview, where the document pane's whole keymap
    (scrolling, search, wrap) applies unmodified. Every key is consumed
    while the picker is open — it is a modal surface (`PIK1`).
    */
    PickerAction handleKey(in KeyEvent k) @system
    {
        state.settle(); // a key takes the list from a coast, onto a whole row
        switch (commandFor(k, keyContext()).cmd)
        {
        case Command.pickerClose:
            close();
            return PickerAction.closed;
        case Command.pickerAccept:
            const index = state.selectedCorpusIndex;
            auto target = resolveRow(index);
            if (!target.valid)
                return PickerAction.consumed; // nothing to accept yet
            // `PKQ4`: the query language has always parsed a trailing
            // `:line[:col]`, and nothing consumed it — pasting
            // `src/app.d:120` from a compiler diagnostic narrowed the list
            // and then opened at the top of the file. A position the row
            // already carries wins, since a grep hit knows better than the
            // prompt where it is.
            if (target.line == 0)
            {
                const loc = promptLocation();
                if (loc.present)
                {
                    target.line = loc.startLine;
                    target.column = loc.hasColumn ? loc.startColumn : 0;
                }
            }
            acceptedTarget = target;
            acceptedChoice = source == PickerSource.choices ? choices.value(index) : null;
            close();
            return PickerAction.accepted;
        case Command.pickerScrollLeft:
        case Command.pickerScrollRight:
            // `PKL8`. Eight cells a step: one is too slow across a deep
            // path, and a whole panel loses the reader's place.
            cast(void) state.scrollHorizontal(
                commandFor(k, keyContext()).cmd == Command.pickerScrollLeft
                    ? -8 : 8);
            return PickerAction.consumed;
        case Command.pickerCycleMode:
            // `PKL5`. Gated to the grep source by `CtxFlag.grepActive`, so
            // the same chord still reverses the pane focus everywhere else
            // and the guide lists whichever one applies.
            grep.cycleMode();
            request();
            return PickerAction.consumed;
        case Command.pickerErase:
            if (state.prompt.key(k).changed)
                request();
            return PickerAction.consumed;
        case Command.pickerUp:
            state.moveSelection(-1);
            return PickerAction.consumed;
        case Command.pickerDown:
            state.moveSelection(1);
            return PickerAction.consumed;
        case Command.pickerPageUp:
            state.moveSelection(-cast(long) pickerVisibleRows / 2);
            return PickerAction.consumed;
        case Command.pickerPageDown:
            state.moveSelection(pickerVisibleRows / 2);
            return PickerAction.consumed;
        case Command.pickerTop:
            state.moveSelection(-cast(long) state.rowCount);
            return PickerAction.consumed;
        case Command.pickerBottom:
            state.moveSelection(state.rowCount);
            return PickerAction.consumed;
        case Command.pickerFocusNext:
            focus = focus.cycled(paneOrder[], 1);
            return PickerAction.consumed;
        case Command.pickerFocusPrev:
            focus = focus.cycled(paneOrder[], -1);
            return PickerAction.consumed;
        case Command.pickerToggleScore:
            state.toggleScoreDebug();
            return PickerAction.consumed;
        case Command.pickerPreviewDown:
            previewEvent = Event(KeyEvent(key: Key.pageDown));
            return PickerAction.preview;
        case Command.pickerPreviewUp:
            previewEvent = Event(KeyEvent(key: Key.pageUp));
            return PickerAction.preview;
        default:
            break; // unbound here — the pane fallback below
        }
        if (focus.isFocused(Scope_.pickerPreview))
        {
            previewEvent = Event(k);
            return PickerAction.preview;
        }
        // A printable refocuses the prompt (the list never swallows a query
        // edit); in the input pane the prompt's editor takes every key the
        // picker does not bind — words, kills, yanks, motion.
        if (k.key == Key.char_ && !k.mods.ctrl && !k.mods.alt && k.ch >= 0x20)
            focus = ScopeFocus!Scope_(Scope_.pickerInput);
        if (focus.isFocused(Scope_.pickerInput) && state.prompt.key(k).changed)
            request();
        return PickerAction.consumed;
    }

    /**
    Route a pointer or wheel event whose position is $(B overlay-local) — in
    cells, relative to the overlay's top-left corner (the hosts translate
    from their own screen space). The `DCK7` doctrine, inside the modal: the
    wheel scrolls the element $(I under the cursor) — the list moves its
    selection, the preview scrolls its document — never a pane beneath the
    overlay. A press selects the row it lands on (and focuses the list), or
    focuses the preview and forwards, so the document pane's own scrollbars
    are draggable.

    Hit geometry is derived from the same tree the hosts paint
    (`buildView` + `layout`), never registered — `INP10`.
    */
    PickerAction handleOverlay(in Event e, PickerGeometry geometry) @system
    {
        // A press while the list glides stops it on a whole row first, so
        // the row hit is the row painted under the pointer (`SCV14`).
        if (e.match!((in PointerEvent p) => p.action == PointerAction.press, _ => false))
            state.settle();
        auto tree = buildView(geometry);
        auto frames = layout(tree, Constraints(maxW: 2 * geometry.panelCols));
        const hole = pickerPreviewRect(tree, frames);

        PickerAction result = PickerAction.consumed;
        e.match!(
            (in WheelEvent w) {
                if (hole.contains(w.pos))
                {
                    WheelEvent local = w;
                    local.pos = Point(w.pos.x - hole.x, w.pos.y - hole.y);
                    previewEvent = Event(local);
                    result = PickerAction.preview;
                    return;
                }
                if (w.pos.x < geometry.panelCols)
                {
                    // The view moves by the scroll's distance, in rows (web
                    // sign: positive is down), and the selection follows
                    // into it: through the list's axis, gliding where the
                    // target paints between rows (`SCV14`).
                    cast(void) state.wheel(w, clock());
                }
            },
            (in PointerEvent p) {
                pointerOver = affordanceAt(p.pos, tree, frames, hole);
                // An active preview grab keeps every motion (`STM11`),
                // wherever the pointer strays; the release ends it.
                const press = p.action == PointerAction.press
                    && p.button == PointerButton.left;
                if (previewGrab || (press && hole.contains(p.pos)))
                {
                    if (press)
                    {
                        previewGrab = true;
                        focus = ScopeFocus!Scope_(Scope_.pickerPreview);
                    }
                    if (p.action == PointerAction.release)
                        previewGrab = false;
                    PointerEvent local = p;
                    local.pos = Point(p.pos.x - hole.x, p.pos.y - hole.y);
                    previewEvent = Event(local);
                    result = PickerAction.preview;
                    return;
                }
                // Bare motion over the hole forwards too (pane-local, no
                // focus change), so the pane's hover affordances — its
                // scrollbar's hot/expand feedback — work under the overlay.
                if (p.action == PointerAction.move && hole.contains(p.pos))
                {
                    PointerEvent local = p;
                    local.pos = Point(p.pos.x - hole.x, p.pos.y - hole.y);
                    previewEvent = Event(local);
                    result = PickerAction.preview;
                    return;
                }
                // The bar rung first (`DCK13`'s shape, and the same order
                // `picker_preview` uses for the preview's own bars): a
                // pointer on the track — or owned by a live grab — drives
                // the list's `ScrollView`, and nothing below sees it.
                if (stepListBars(p, tree, frames))
                {
                    if (p.action == PointerAction.release)
                        barCap = barCap.released(); // the central release
                    return;
                }
                if (!press)
                    return;
                // A press on a ranked row selects it and focuses the list;
                // a row's id decodes to its corpus index.
                import sparkles.ui.state : hoverTargets;

                foreach (t; hoverTargets(tree, frames))
                {
                    size_t corpusIndex;
                    if (!t.rect.contains(p.pos) || !hits.rows.indexOf(t.hitId, corpusIndex))
                        continue;
                    foreach (i; 0 .. state.rowCount)
                        if (state.rows[i].corpusIndex == corpusIndex)
                        {
                            state.selection = i;
                            focus = ScopeFocus!Scope_(Scope_.pickerList);
                            return;
                        }
                }
                // Anywhere else on the files side is the prompt's.
                if (p.pos.x < geometry.panelCols)
                    focus = ScopeFocus!Scope_(Scope_.pickerInput);
            },
            (_) {},
        );
        return result;
    }

    /**
    What the pointer was last over on the overlay (`INP29`): a ranked row is
    a control a click activates, the prompt and the preview are text (the
    host asks the preview's own pane which), a bar a scrollbar, and the rest
    of the panel nothing.
    */
    Affordance pointerOver;

    /// Whether the pointer was last over the preview, whose pane says what is
    /// under it.
    bool pointerOverPreview;

private:
    // ditto, at overlay cell `at`.
    Affordance affordanceAt(Point at, in WidgetTree tree, scope const(Frame)[] frames,
        Rect hole) @system
    {
        import sparkles.ui.state : hoverTargets;

        pointerOverPreview = hole.contains(at);
        if (pointerOverPreview)
            return Affordance.text;
        Affordance over;
        foreach (t; hoverTargets(tree, frames))
        {
            if (!t.rect.contains(at) || t.hitId == 0)
                continue;
            if (hits.rows.contains(t.hitId))
                over = Affordance.activate;
            else if (t.hitId == hits.vBar.id)
                over = Affordance.scrollY;
            else if (t.hitId == hits.hBar.id)
                over = Affordance.scrollX;
            else if (t.hitId == hits.prompt.id)
                over = Affordance.text;
        }
        return over;
    }

    // The owner contains the actual slices/pool roots; the large pointer-free
    // render arena has its own unscanned allocation and never joins a worker.
    void initializeWorkspaces() @safe pure nothrow @nogc
    {
        if (positionsWorkspace.empty)
            positionsWorkspace = makeUnique!(MatcherWorkspace!DefaultFuzzyCaps)();
        assert(!positionsWorkspace.empty, "PickerHost: workspace allocation failed");
    }

    /**
    Derive each visible row's fuzzy-match byte ranges by re-running the
    positions tier against the same defaults the search admitted with — the
    shared typo-verification rule guarantees the two tiers agree on the set.
    */
    void refreshHighlights() @system
    {
        rowRangeCounts[] = 0;
        if (!state.active || state.rowCount == 0
            || state.prompt.length == 0)
            return;
        auto parsed = parseQuery(state.prompt.text,
            positionsWorkspace.get.textWorkspace);
        if (parsed.hasError)
            return;
        auto snap = finder.snapshot();
        // The window and the row past it, which a glide's fraction shows
        // half (`PickerState.painted`) without a new ranking to refresh for.
        const first = state.firstRow;
        const stop = first + state.viewRows + 1 < state.rowCount
            ? first + state.viewRows + 1 : state.rowCount;
        foreach (i, ref const shownRow; state.rows[first .. stop])
        {
            if (i >= rowRanges.length)
                break;
            const index = shownRow.corpusIndex;
            if (index >= snap.candidates.length)
                continue;
            TextRange[64] buffer = void;
            auto found = positions(parsed.value, snap.candidates[index],
                MatchConfig.init, FuzzyLimits.init, positionsWorkspace.get,
                buffer);
            if (found.hasError)
                continue; // an over-long range set simply shows unhighlighted
            const count = found.value < maxRowRanges
                ? found.value : maxRowRanges;
            foreach (k; 0 .. count)
                rowRanges[i][k] = buffer[k];
            rowRangeCounts[i] = count;
        }
    }

    void request() @system
    {
        // A prompt edit restarts the list at its top pick (`PIK10`). The
        // grep source made this visible in the worst way — its rows were
        // identified by INDEX, so the preserving lookup matched an unrelated
        // hit and the cursor landed mid-list — but the rule holds for every
        // source: the reader is asking a new question.
        state.restartSelection();
        final switch (source)
        {
        case PickerSource.files:
        case PickerSource.choices:
            auto requested = scheduler.request(state.prompt.text,
                snapshot(), stepBudget);
            if (requested.hasError)
            {
                state.error = requested.error;
                state.searching = false;
            }
            return;
        case PickerSource.grep:
            grep.begin(state.prompt.text, searchPolicy);
            state.searching = grep.searching;
            state.corpusTotal = grep.corpusTotal;
            state.matchedTotal = 0;
            publishGrep();
            return;
        }
    }

    /**
    Drive the list's horizontal bar from a pointer event (`PKL8`).

    Geometry comes from `scrollLayout` over the SAME rect the bar was
    painted into, which is `SCV7`'s rule: one derivation, so paint and hit
    cannot drift. The `hitId` the view stamps on the node is what makes
    that rect findable rather than re-derived from magic offsets — the
    failure the scrollbar audit found at six other sites.
    */
    /// The rect a bar with `id` was PAINTED into, or an empty rect.
    private Rect barRect(size_t id, in WidgetTree tree,
        scope const(Frame)[] frames) @system
    {
        import sparkles.ui.state : hoverTargets;

        if (id == 0)
            return Rect.init; // no block claimed: the bar is not hit-testable
        foreach (t; hoverTargets(tree, frames))
            if (t.hitId == id)
                return t.rect;
        return Rect.init;
    }

    /**
    Drive the list's VERTICAL bar (`PKL8`).

    The one input that moves the view without moving the cursor, so the
    selection is pulled along rather than left off screen.
    */
    private bool stepListVBar(in PointerEvent p, in WidgetTree tree,
        scope const(Frame)[] frames) @system
    {
        if (state.rowCount <= state.viewRows && !state.scroll.v.dragging)
            return false;
        const rect = barRect(hits.vBar.id, tree, frames);
        if (rect.height == 0 && !state.scroll.v.dragging)
            return false;

        const lay = scrollLayout(ScrollArea(
            rect: rect,
            v: ScrollAreaAxis(content: cast(long) state.rowCount,
                viewport: cast(long) state.viewRows, gutter: 1),
            h: ScrollAreaAxis(content: 0, viewport: 0, gutter: 0)));
        const over = lay.vPointer(p).over;
        const wasGrab = state.scroll.v.dragging;
        barCap = state.scroll.stepV(barCap, listVBarCapId, p,
            cast(long) state.firstRow, lay);
        cast(void) state.scrollRowsTo(state.scroll.v.offset);
        return over || wasGrab || state.scroll.v.dragging;
    }

    /// Both list bars, vertical first — a press inside the vertical gutter
    /// is never also inside the horizontal one, and checking the taller
    /// target first keeps the corner cell predictable.
    private bool stepListBars(in PointerEvent p, in WidgetTree tree,
        scope const(Frame)[] frames) @system
    {
        if (stepListVBar(p, tree, frames))
            return true;
        return stepListBar(p, tree, frames);
    }

    private bool stepListBar(in PointerEvent p, in WidgetTree tree,
        scope const(Frame)[] frames) @system
    {
        if (!state.hOverflows && !state.scroll.h.dragging)
            return false;

        // The rect the bar was PAINTED into, found by the identity the view
        // stamped on it — not a rect derived here from panel arithmetic.
        // The first version of this computed its own `Rect(1, 1, …)` and was
        // inert against the real layout: the bar is a child of the panel's
        // body flow, so its row is wherever the rows above it ended, which
        // no arithmetic outside the layout can know. That is `SCV7`
        // precisely — one derivation, or paint and hit disagree — and its
        // test passed only because the test picked the same wrong rect.
        const hRect = barRect(hits.hBar.id, tree, frames);
        if (hRect.width == 0 && !state.scroll.h.dragging)
            return false;

        const lay = scrollLayout(ScrollArea(
            rect: hRect,
            v: ScrollAreaAxis(content: 0, viewport: 0, gutter: 0),
            h: ScrollAreaAxis(content: cast(long) state.contentCols,
                viewport: cast(long) state.viewCols, gutter: 1)));
        const over = lay.hPointer(p).over;
        const wasGrab = state.scroll.h.dragging;
        barCap = state.scroll.stepH(barCap, listBarCapId, p,
            state.scroll.h.offset, lay);
        return over || wasGrab || state.scroll.h.dragging;
    }

public:
    /**
    Where the SELECTED row points, for the preview (`PKS2`).

    A files row names no position and no needle, so the preview opens as it
    always has. A grep row names both, and a preview that ignored them would
    show the reader the one part of the document they did not ask about.
    */
    PickerTarget selectedTarget() @system
    {
        final switch (source)
        {
        case PickerSource.files: return PickerTarget.init;
        case PickerSource.choices: return choices.resolve(state.selectedCorpusIndex);
        case PickerSource.grep: return grep.resolve(state.selectedCorpusIndex);
        }
    }

    /// The needle the preview should light — the prompt, minus anything the
    /// query language consumed. Empty for the files source, whose matches
    /// are against the PATH and already drawn on the row.
    const(char)[] previewNeedle() @system
    {
        final switch (source)
        {
        case PickerSource.files: return null;
        case PickerSource.choices: return null;
        case PickerSource.grep: return state.prompt.text;
        }
    }

private:
    /// Where the row at `index` goes, whichever source produced it.
    PickerTarget resolveRow(size_t index) @system
    {
        final switch (source)
        {
        case PickerSource.files: return finder.resolve(index);
        case PickerSource.choices: return choices.resolve(index);
        case PickerSource.grep: return grep.resolve(index);
        }
    }

    /// Publish the grep scan's current page into the shared state.
    private void publishGrep() @system
    {
        RankedResult[pickerTopK] page = void;
        const n = grep.page(page[]);
        state.publish(page[0 .. n], state.generation + 1, grep.searching);
        state.matchedTotal = grep.hitCount;
        state.corpusTotal = grep.corpusTotal;
    }

    /// Everything the view reads, folded into one comparable value so `poll`
    /// can report "changed" without the host diffing rows itself.
    ulong fingerprint() const @safe pure nothrow @nogc
    {
        ulong result = state.generation;
        result = result * 31 + state.rowCount;
        result = result * 31 + state.selection;
        result = result * 31 + state.firstRow; // a scrolled window highlights its own rows
        result = result * 31 + (state.searching ? 1 : 0);
        result = result * 31 + state.error.code;
        foreach (ref row; state.rows)
            result = result * 31 + row.id.low;
        return result;
    }
}

version (unittest)
{
    import sparkles.input.events : Mods;

    import sparkles.test_utils.tmpfs : TmpFS;

    /// A three-file corpus under a fresh root. The fixture owns the tree, so
    /// the caller has to keep it alive for the length of the test.
    ///
    /// `stem` only names the tree — `TmpFS` appends a pid and an ordinal, so
    /// it is what makes the directory unique. Without a stem the default
    /// `__FUNCTION__` prefix would label all seven callers after this helper.
    private TmpFS pickerFixture(string stem) @system
    {
        auto fixture = TmpFS.create(stem);
        fixture.writeFileAt("src/app.d", "void main() {}\n");
        fixture.writeFileAt("src/lib.d", "int x;\n");
        fixture.writeFileAt("readme.md", "hi\n");
        return fixture;
    }

    private void drain(ref PickerHost host) @system
    {
        import core.thread : Thread;

        foreach (_; 0 .. 100_000)
        {
            cast(void) host.poll();
            if (!host.busy)
                return;
            Thread.yield();
        }
    }
}

@("picker.host.openTypeAcceptRoundTrip")
@system
unittest
{
    import std.path : buildPath;

    auto fixture = pickerFixture("hue-picker-host");
    const root = fixture.dir;

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    assert(host.state.active);
    drain(*host);
    assert(host.state.error.code == 0);
    assert(host.state.rowCount == 3, "the empty prompt ranks the whole corpus");

    // Typing narrows per keystroke; `lib` keeps exactly one file.
    foreach (ch; "lib")
        assert(host.handleKey(KeyEvent(Key.char_, ch))
            == PickerAction.consumed);
    drain(*host);
    assert(host.state.rowCount == 1);

    assert(host.handleKey(KeyEvent(Key.enter)) == PickerAction.accepted);
    assert(host.acceptedPath == buildPath(root, "src/lib.d"));
    assert(!host.state.active);

    // Reopening re-walks and resets the prompt.
    host.open(root);
    drain(*host);
    assert(host.state.prompt.length == 0 && host.state.rowCount == 3);
    assert(host.handleKey(KeyEvent(Key.escape)) == PickerAction.closed);
    assert(!host.state.active);
}

@("picker.host.modalKeysSelectAndToggleDebug")
@system
unittest
{
    auto fixture = pickerFixture("hue-picker-host-keys");
    const root = fixture.dir;

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    drain(*host);
    assert(host.state.rowCount == 3);

    assert(host.handleKey(KeyEvent(Key.down)) == PickerAction.consumed);
    assert(host.state.selection == 1);
    assert(host.handleKey(KeyEvent(Key.up)) == PickerAction.consumed);
    assert(host.state.selection == 0);

    assert(host.handleKey(KeyEvent(Key.char_, 'b', Mods(ctrl: true)))
        == PickerAction.consumed);
    assert(host.state.showScoreDebug && host.state.debugScore.present);

    // A letter that matches nothing empties the rows; Enter then has nothing
    // to accept and must not close the picker.
    foreach (ch; "zzzz")
        cast(void) host.handleKey(KeyEvent(Key.char_, ch));
    drain(*host);
    assert(host.state.rowCount == 0);
    assert(host.handleKey(KeyEvent(Key.enter)) == PickerAction.consumed);
    assert(host.state.active);
}

@("picker.host.focusCyclesAndRoutesKeys")
@system
unittest
{
    auto fixture = pickerFixture("hue-picker-host-focus");
    const root = fixture.dir;

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    drain(*host);
    assert(host.focus.isFocused(Scope_.pickerInput), "the prompt opens focused");

    // Tab cycles input → list → preview → input; Shift-Tab reverses.
    assert(host.handleKey(KeyEvent(Key.tab)) == PickerAction.consumed);
    assert(host.focus.isFocused(Scope_.pickerList));
    assert(host.handleKey(KeyEvent(Key.tab)) == PickerAction.consumed);
    assert(host.focus.isFocused(Scope_.pickerPreview));
    assert(host.handleKey(KeyEvent(Key.tab)) == PickerAction.consumed);
    assert(host.focus.isFocused(Scope_.pickerInput));
    import sparkles.input.events : Mods;

    assert(host.handleKey(KeyEvent(Key.tab, 0, Mods(shift: true)))
        == PickerAction.consumed);
    assert(host.focus.isFocused(Scope_.pickerPreview), "Shift-Tab reverses");

    // While the preview holds focus, an unbound key forwards to the pane…
    auto r = host.handleKey(KeyEvent(Key.char_, 'j'));
    assert(r == PickerAction.preview
        && host.previewEvent.match!((in KeyEvent fk) => fk.ch, _ => dchar(0))
            == 'j',
        "preview keys belong to the document pane");
    // …the shared picker keys still resolve…
    assert(host.handleKey(KeyEvent(Key.escape)) == PickerAction.closed);
    assert(!host.state.active);

    // Reopening resets the focus to the prompt.
    host.open(root);
    drain(*host);
    assert(host.focus.isFocused(Scope_.pickerInput));

    // The focused list navigates with letters, and a printable refocuses the
    // prompt and types instead of being swallowed.
    cast(void) host.handleKey(KeyEvent(Key.tab));
    assert(host.handleKey(KeyEvent(Key.char_, 'j')) == PickerAction.consumed);
    assert(host.state.selection == 1 && host.focus.isFocused(Scope_.pickerList));
    assert(host.handleKey(KeyEvent(Key.char_, 'G', Mods(shift: true)))
        == PickerAction.consumed);
    assert(host.state.selection + 1 == host.state.rowCount, "G hits the last row");
    assert(host.handleKey(KeyEvent(Key.char_, 'l')) == PickerAction.consumed);
    assert(host.focus.isFocused(Scope_.pickerInput),
        "a printable is a query edit, never list chrome");
    assert(host.state.prompt.text == "l");

    // Ctrl-D scrolls the preview from any pane — the translated page key.
    r = host.handleKey(KeyEvent(Key.char_, 'd', Mods(ctrl: true)));
    assert(r == PickerAction.preview
        && host.previewEvent.match!((in KeyEvent fk) => fk.key, _ => Key.none)
            == Key.pageDown);
}

@("picker.host.overlayRoutesWheelAndPointerByPosition")
@system
unittest
{
    import sparkles.ui.state : hoverTargets;

    auto fixture = pickerFixture("hue-picker-host-overlay");
    const root = fixture.dir;

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    drain(*host);
    assert(host.state.rowCount == 3);

    // Derive the geometry the router derives — the same tree, the same
    // frames (`INP10`), so the test cannot disagree with the routing about
    // where anything is.
    const geometry = PickerGeometry(panelCols: 40, panelRows: 12);
    auto tree = host.buildView(geometry);
    auto frames = layout(tree, Constraints(maxW: 2 * geometry.panelCols));
    const hole = pickerPreviewRect(tree, frames);
    assert(hole.width > 0);

    // The wheel scrolls the element under the cursor (`DCK7` inside the
    // modal): over the list it is the list's — three rows fit, so nothing
    // moves…
    assert(host.handleOverlay(Event(WheelEvent(dy: 1, pos: Point(3, 3))),
        geometry) == PickerAction.consumed);
    assert(host.state.firstRow == 0 && host.state.selection == 0);

    // …over the preview hole it forwards, position made pane-local.
    assert(host.handleOverlay(Event(WheelEvent(dy: 2,
        pos: Point(hole.x + 2, hole.y + 1))), geometry)
        == PickerAction.preview);
    const fw = host.previewEvent.match!(
        (in WheelEvent w) => w, _ => WheelEvent.init);
    assert(fw.dy == 2 && fw.pos == Point(2, 1), "the position is pane-local");

    // A press on a ranked row selects it and focuses the list.
    Rect rowRect;
    foreach (t; hoverTargets(tree, frames))
        if (t.hitId == host.hits.rows[host.state.rows[0].corpusIndex])
            rowRect = t.rect;
    assert(rowRect.width > 0, "the rows are hit-testable");
    assert(host.handleOverlay(Event(PointerEvent(
        pos: Point(rowRect.x + 1, rowRect.y),
        action: PointerAction.press, button: PointerButton.left)), geometry)
        == PickerAction.consumed);
    assert(host.state.selection == 0);
    assert(host.focus.isFocused(Scope_.pickerList), "a click focuses the list");

    // A press in the hole focuses the preview, forwards pane-local, and
    // grabs (`STM11`): drags forward wherever they stray until the release,
    // which is what keeps the document pane's scrollbar drags alive.
    assert(host.handleOverlay(Event(PointerEvent(
        pos: Point(hole.x + 1, hole.y + 2),
        action: PointerAction.press, button: PointerButton.left)), geometry)
        == PickerAction.preview);
    assert(host.focus.isFocused(Scope_.pickerPreview));
    assert(host.handleOverlay(Event(PointerEvent(pos: Point(0, 0),
        action: PointerAction.drag, button: PointerButton.left)), geometry)
        == PickerAction.preview, "a grab keeps every motion");
    assert(host.handleOverlay(Event(PointerEvent(pos: Point(0, 0),
        action: PointerAction.release, button: PointerButton.left)), geometry)
        == PickerAction.preview);
    assert(host.handleOverlay(Event(PointerEvent(pos: Point(0, 0),
        action: PointerAction.drag, button: PointerButton.left)), geometry)
        == PickerAction.consumed, "the release ended the grab");
}

@("picker.host.locationSuffixReachesTheAcceptedTarget")
@system
unittest
{
    // `PKQ4` — the whole point of parsing a trailing `:line[:col]`. The
    // query language had parsed it since the parser landed, and NOTHING
    // consumed it: pasting `src/app.d:120` from a compiler diagnostic
    // narrowed the list correctly and then opened at the top of the file,
    // which looks like the feature working right up until you look at where
    // the cursor is.
    import std.path : buildPath;

    auto fixture = pickerFixture("hue-picker-loc");
    const root = fixture.dir;

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    drain(*host);

    foreach (ch; "lib:12:5")
        host.handleKey(KeyEvent(Key.char_, ch));
    drain(*host);
    assert(host.state.rowCount == 1,
        "the location suffix must not be matched as part of the path");

    assert(host.handleKey(KeyEvent(Key.enter)) == PickerAction.accepted);
    assert(host.acceptedTarget.path == buildPath(root, "src/lib.d"));
    assert(host.acceptedTarget.line == 12, "the line suffix was dropped");
    assert(host.acceptedTarget.column == 5, "the column suffix was dropped");

    // A bare path still names no position, so the viewer keeps its scroll.
    auto owner2 = makeUnique!PickerHost();
    auto plain = &owner2.get();
    scope (exit) plain.shutdown();
    plain.open(root);
    drain(*plain);
    foreach (ch; "lib")
        plain.handleKey(KeyEvent(Key.char_, ch));
    drain(*plain);
    assert(plain.handleKey(KeyEvent(Key.enter)) == PickerAction.accepted);
    assert(plain.acceptedTarget.line == 0,
        "a query with no suffix must not invent a position");
}

@("picker.host.grepSourceOpensSearchesAndAcceptsALocation")
@system
unittest
{
    // The mount: the engine stops being dead code here. Everything below
    // goes through the host's real entry points — `openGrep`, typed keys,
    // `poll`, Enter — because the seam worth testing is the one the
    // workspace actually calls.
    import sparkles.test_utils.tmpfs : TmpFS;
    import std.path : buildPath;

    auto fixture = TmpFS.create();
    const root = fixture.dir;
    fixture.writeFileAt("src/widget.d", "struct Widget\n{\n}\n");
    fixture.writeFileAt("src/use.d", "    Widget w;\n");

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();

    host.openGrep(root);
    assert(host.source == PickerSource.grep);
    assert(host.state.active);

    foreach (ch; "Widget")
        assert(host.handleKey(KeyEvent(Key.char_, ch))
            == PickerAction.consumed);
    // Drive the scan to completion through the frame entry point.
    foreach (_; 0 .. 64)
        if (!host.busy)
            break;
        else
            cast(void) host.poll();

    assert(host.state.rowCount == 2, "one declaration, one mention");

    // `PKC13`: the declaration is first.
    const top = host.grep.rowText(host.state.rows[0].corpusIndex);
    assert(top.definition, "the declaration outranks the mention");
    assert(top.label == "src/widget.d");

    // `PKC3`: accepting names a LOCATION, and the host reports it.
    assert(host.handleKey(KeyEvent(Key.enter)) == PickerAction.accepted);
    assert(host.acceptedTarget.path == buildPath(root, "src/widget.d"));
    assert(host.acceptedTarget.line == 1);
    assert(host.acceptedTarget.column == 8, "`struct ` is 7 bytes");
    assert(host.acceptedTarget.handle.valid);

    // The files source still works from the same host — the two corpora
    // live side by side rather than one replacing the other.
    host.open(root);
    assert(host.source == PickerSource.files);
    drain(*host);
    assert(host.state.rowCount >= 2);
    assert(host.acceptedTarget.line == 1,
        "a files row leaves the previous target alone until one is accepted");
}

@("picker.host.theListBarTakesAMouseDrag")
@system
unittest
{
    // The bug this exists to prevent: the first version of the list's
    // horizontal bar was a hand-drawn string of glyphs with no `hitId` and
    // no `ScrollbarState`. It painted correctly and the arrow keys drove
    // it, so every test passed — and it was inert to the pointer, because
    // nothing routed events to a decoration. Keys are not a substitute for
    // a bar; a reader who reaches for the mouse finds nothing there.
    auto fixture = pickerFixture("hue-picker-bar");
    const root = fixture.dir;
    fixture.writeFileAt("docs/research/window-system/os-apis/distinctive.d",
        "void f() { needleHere(); }\n");

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.openGrep(root);
    foreach (ch; "needleHere")
        host.handleKey(KeyEvent(Key.char_, ch));
    foreach (_; 0 .. 64)
        if (!host.busy) break; else cast(void) host.poll();
    assert(host.state.rowCount == 1);

    // Find where the bar was actually PAINTED, by the identity the view
    // stamps on it. The first version of this test hardcoded a row derived
    // from the panel height — the same wrong arithmetic the code used — so
    // it passed against a bar that was nowhere near there. A test that
    // re-derives the geometry under test cannot catch the geometry being
    // wrong (`SCV7`).
    import sparkles.ui.state : hoverTargets;

    const geometry = PickerGeometry(panelCols: 30, panelRows: 12);
    auto tree = host.buildView(geometry);
    auto frames = layout(tree, Constraints(maxW: 2 * geometry.panelCols));
    assert(host.state.hOverflows, "the row is wider than the panel");
    assert(host.state.hOffset == 0);

    Rect bar;
    foreach (t; hoverTargets(tree, frames))
        if (t.hitId == host.hits.hBar.id)
            bar = t.rect;
    assert(bar.width > 0, "the bar must be findable by its identity");

    // A press on the TRACK, right of the thumb, jumps toward it — the
    // machine's semantics, which a hand-rolled bar would have had to
    // reinvent (press-on-thumb grabs in place; press-on-track jumps).
    const barY = bar.y;
    assert(host.handleOverlay(Event(PointerEvent(
        pos: Point(bar.x + bar.width - 2, barY),
        action: PointerAction.press, button: PointerButton.left)), geometry)
        == PickerAction.consumed);
    const afterPress = host.state.hOffset;
    assert(afterPress > 0, "a press on the track scrolls the list");
    assert(host.state.scroll.h.dragging, "and begins a grab");

    // The grab OWNS the pointer: a drag that strays off the track keeps
    // scrolling rather than falling into the row-selection arm.
    cast(void) host.handleOverlay(Event(PointerEvent(
        pos: Point(bar.x, barY + 40),
        action: PointerAction.drag, button: PointerButton.left)), geometry);
    assert(host.state.hOffset < afterPress,
        "dragging back left scrolls back, even off the track");
    assert(host.state.selection == 0, "and never selected a row");

    // Release ends the grab.
    cast(void) host.handleOverlay(Event(PointerEvent(pos: Point(bar.x, barY),
        action: PointerAction.release, button: PointerButton.left)), geometry);
    assert(!host.state.scroll.h.dragging, "the grab ended");
}

@("picker.host.theListsVerticalBarTakesAMouseDrag")
@system
unittest
{
    // The vertical bar was emitted as a widget and never routed a pointer
    // event — the same omission as the horizontal one, one commit later.
    // It is the ONE input that moves the view without moving the cursor,
    // so it also has to pull the selection along: a picker whose
    // highlighted row is off screen has lost the reader's place, and Enter
    // would open something they cannot see.
    import sparkles.ui.state : hoverTargets;
    import std.conv : to;

    auto fixture = pickerFixture("hue-picker-vbar");
    const root = fixture.dir;
    foreach (i; 0 .. 40)
        fixture.writeFileAt("zeta" ~ i.to!string ~ ".d", "int x;\n");

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    foreach (ch; "zeta")
        host.handleKey(KeyEvent(Key.char_, ch));
    drain(*host);

    const geometry = PickerGeometry(panelCols: 34, panelRows: 14);
    auto tree = host.buildView(geometry);
    auto frames = layout(tree, Constraints(maxW: 2 * geometry.panelCols));
    assert(host.state.rowCount > host.state.viewRows,
        "the ranking is deeper than the pane");

    Rect bar;
    foreach (t; hoverTargets(tree, frames))
        if (t.hitId == host.hits.vBar.id)
            bar = t.rect;
    assert(bar.height > 0, "the vertical bar is findable by its identity");
    assert(host.state.firstRow == 0);

    // A press low on the track scrolls the view down.
    assert(host.handleOverlay(Event(PointerEvent(
        pos: Point(bar.x, bar.y + bar.height - 1),
        action: PointerAction.press, button: PointerButton.left)), geometry)
        == PickerAction.consumed);
    assert(host.state.firstRow > 0, "a press on the track scrolls the list");
    assert(host.state.scroll.v.dragging, "and begins a grab");

    // The selection came with it rather than being left off screen.
    assert(host.state.selection >= host.state.firstRow
        && host.state.selection < host.state.firstRow + host.state.viewRows,
        "the cursor stays inside the window the bar moved to");

    // The grab owns the pointer: a drag back up scrolls back, even off track.
    const low = host.state.firstRow;
    cast(void) host.handleOverlay(Event(PointerEvent(pos: Point(bar.x + 40, bar.y),
        action: PointerAction.drag, button: PointerButton.left)), geometry);
    assert(host.state.firstRow < low, "dragging up scrolls back");

    cast(void) host.handleOverlay(Event(PointerEvent(pos: Point(bar.x, bar.y),
        action: PointerAction.release, button: PointerButton.left)), geometry);
    assert(!host.state.scroll.v.dragging, "the grab ended");
}

@("picker.host.aNotchStepsOnATerminalAndEasesInTheWindow")
@system
unittest
{
    import std.conv : to;

    // `SCV14`: the target decides — on a terminal a notch moves the list its
    // whole rows at once; in the window it eases there.
    auto fixture = pickerFixture("hue-picker-notch");
    foreach (i; 0 .. 40)
        fixture.writeFileAt("zeta" ~ i.to!string ~ ".d", "int x;\n");
    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry;
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(fixture.dir);
    foreach (ch; "zeta")
        host.handleKey(KeyEvent(Key.char_, ch));
    drain(*host);
    const geometry = PickerGeometry(panelCols: 34, panelRows: 14);
    cast(void) host.buildView(geometry);
    assert(host.state.rowCount > host.state.viewRows);
    const notch = Event(WheelEvent(dy: 3, pos: Point(3, 3)));

    host.adoptTarget(TargetCapabilities.init, InputCapabilities.init);
    cast(void) host.handleOverlay(notch, geometry);
    assert(host.state.firstRow == 3 && !host.state.scrolling,
        "a terminal steps at once");

    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    host.adoptTarget(pixels, InputCapabilities.init);
    cast(void) host.handleOverlay(notch, geometry);
    assert(host.state.firstRow == 3 && host.state.scrolling, "the window eases");
}

@("picker.host.theListGlidesInTheWindowAndStepsOnATerminal")
@system
unittest
{
    import std.conv : text, to;
    import sparkles.ui.widget : WidgetKind;

    // `SCV14`, the picker's oracles: in the window a notch mid-ease leaves
    // the rows a fraction past their whole offset — painted one row more and
    // shifted up by it — and the thumb sliding with them, while the list
    // keeps its height; on a terminal the same notch leaves no fraction.
    auto fixture = pickerFixture("hue-picker-glide");
    foreach (i; 0 .. 40)
        fixture.writeFileAt("zeta" ~ i.to!string ~ ".d", "int x;\n");
    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry;
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(fixture.dir);
    foreach (ch; "zeta")
        host.handleKey(KeyEvent(Key.char_, ch));
    drain(*host);
    const geometry = PickerGeometry(panelCols: 34, panelRows: 14);
    cast(void) host.buildView(geometry);
    const notch = Event(WheelEvent(dy: 3, pos: Point(3, 3)));

    struct Painted { size_t rows; float shift = 0; ubyte thumbFrac; int barHeight; }
    Painted paint()
    {
        auto tree = host.buildView(geometry);
        Painted p;
        foreach (ref const n; tree.nodes)
        {
            if (n.kind == WidgetKind.rich && n.hitId != 0)
                ++p.rows;
            if (n.kind == WidgetKind.column && n.childOffsetFracY != 0)
                p.shift = n.childOffsetFracY;
            if (n.kind == WidgetKind.scrollbar && n.barViewport == host.state.viewRows)
            {
                p.thumbFrac = n.barOffsetFrac;
                p.barHeight = n.height.value;
            }
        }
        return p;
    }
    const rest = paint();

    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    host.adoptTarget(pixels, InputCapabilities.init);
    cast(void) host.handleOverlay(notch, geometry);
    assert(host.state.tick(0.05f), "mid-glide it wants frames");
    const gliding = paint();
    assert(gliding.shift > 0 && gliding.thumbFrac > 0,
        text("the rows and the thumb sit between rows: ", gliding));
    assert(gliding.rows == rest.rows + 1, text("one more row is painted: ", gliding, rest));
    assert(gliding.barHeight == rest.barHeight, "and the list keeps its height");
    foreach (_; 0 .. 120)
        cast(void) host.state.tick(1.0f / 60);
    assert(host.state.firstRow == 3 && paint().shift == 0, "it rests on a whole row");

    host.adoptTarget(TargetCapabilities.init, InputCapabilities.init);
    cast(void) host.handleOverlay(notch, geometry);
    const stepped = paint();
    assert(host.state.firstRow == 6 && stepped.shift == 0 && stepped.thumbFrac == 0
        && stepped.rows == rest.rows, "a terminal steps whole rows");
}

@("picker.host.aTrackpadScrollsTheListByDistance")
@system
unittest
{
    // A trackpad sends many small precise events. Each one used to step the
    // selection by its whole rows, so a gentle swipe ran the list away; the
    // view now moves by the distance the fingers travel, the selection
    // follows into it, the lift flings, and a key takes the list back.
    import std.conv : to;

    auto fixture = pickerFixture("hue-picker-trackpad");
    const root = fixture.dir;
    foreach (i; 0 .. 40)
        fixture.writeFileAt("zeta" ~ i.to!string ~ ".d", "int x;\n");

    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(root);
    foreach (ch; "zeta")
        host.handleKey(KeyEvent(Key.char_, ch));
    drain(*host);

    const geometry = PickerGeometry(panelCols: 34, panelRows: 14);
    cast(void) host.buildView(geometry); // sizes the list's window
    assert(host.state.rowCount > host.state.viewRows);
    // In the window, whose list follows the fingers by the fraction (`SCV14`).
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    host.adoptTarget(pixels, InputCapabilities.init);
    // A swipe 10 ms apart per event, on a clock the test owns.
    static double now = 100;
    host.clock = () => now;
    // Ten events of 0.3 rows: three rows of travel, not ten.
    foreach (i; 0 .. 10)
    {
        now += 0.01;
        assert(host.handleOverlay(Event(WheelEvent(precise: true, fdy: 0.3f,
            begins: i == 0, pos: Point(3, 3))), geometry) == PickerAction.consumed);
    }
    now += 0.01;
    assert(host.state.firstRow == 3, "the view moved by the distance");
    assert(host.state.selection >= host.state.firstRow
        && host.state.selection < host.state.firstRow + host.state.viewRows,
        "the selection followed into the view");

    // The lift releases into the list's own fling; the platform's inertia
    // after it moves nothing.
    assert(host.handleOverlay(Event(WheelEvent(precise: true, ends: true,
        pos: Point(3, 3))), geometry) == PickerAction.consumed);
    assert(host.state.scrolling, "the lift flings");
    assert(host.busy, "a coasting list keeps the loop ticking");
    const coasting = host.state.firstRow;
    cast(void) host.handleOverlay(Event(WheelEvent(precise: true, fdy: 5,
        momentum: true, pos: Point(3, 3))), geometry);
    assert(host.state.firstRow == coasting, "platform inertia is ignored");

    // A key stops the coast and moves the selection, as before.
    const sel = host.state.selection;
    host.handleKey(KeyEvent(key: Key.down));
    assert(!host.state.scrolling, "a key takes the list from a coast");
    assert(host.state.selection == sel + 1);
}

@("picker_host.PickerHost.namesWhatThePointerIsOver")
@system unittest
{
    import sparkles.ui.state : hoverTargets;

    // `INP29`: over a ranked row the pointer is a control's hand, over the
    // prompt an I-beam, over the preview the preview's own content, and over
    // the rest of the panel nothing.
    auto fixture = pickerFixture("hue-picker-shapes");
    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry;
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.open(fixture.dir);
    drain(*host);
    const geometry = PickerGeometry(panelCols: 30, panelRows: 12);
    auto tree = host.buildView(geometry);
    auto frames = layout(tree, Constraints(maxW: 2 * geometry.panelCols));
    Rect row, prompt;
    foreach (t; hoverTargets(tree, frames))
        if (host.hits.rows.contains(t.hitId))
            row = t.rect;
        else if (t.hitId == host.hits.prompt.id)
            prompt = t.rect;
    assert(row.width > 0 && prompt.width > 0, "both carry their identity");
    Affordance over(Point at)
    {
        cast(void) host.handleOverlay(Event(PointerEvent(action: PointerAction.move, pos: at)),
            geometry);
        return host.pointerOver;
    }
    assert(over(Point(row.x + 1, row.y)) == Affordance.activate);
    assert(over(Point(prompt.x + 1, prompt.y)) == Affordance.text);
    assert(over(Point(0, 0)) == Affordance.inert);
    const hole = pickerPreviewRect(tree, frames);
    cast(void) over(Point(hole.x + 1, hole.y + 1));
    assert(host.pointerOverPreview, "the preview's pane says what is under it");
}

@("picker_host.PickerHost.servesThePromptClipboard")
@system unittest
{
    import sparkles.input.events : Mods;
    import sparkles.ui.editor.field : FieldClipboard, FieldSetup;
    import sparkles.ui.editor.keys : EditorTarget;

    // `EDY5`: Ctrl-V in the prompt asks for the clipboard; the host's answer
    // becomes the query and searches again.
    auto fixture = pickerFixture("hue-picker-clipboard");
    string board = "lib";
    FieldClipboard!(void delegate(scope const(char)[]) @system, string delegate() @system) clipboard;
    clipboard.write = (scope const(char)[] t) { board = t.idup; };
    clipboard.read = () => board;
    auto owner = makeUnique!PickerHost();
    auto host = &owner.get();
    HitRegistry registry; // the frame the view is built in (`INP27`)
    registry.beginFrame();
    host.claimHits(registry);
    scope (exit) host.shutdown();
    host.state.prompt.setup = FieldSetup.of(EditorTarget.window, clipboard);
    host.open(fixture.dir);
    drain(*host);
    assert(host.handleKey(KeyEvent(Key.char_, 'v', Mods(ctrl: true))) == PickerAction.consumed);
    host.serveClipboard(clipboard);
    drain(*host);
    assert(host.state.prompt.text == "lib" && host.state.rowCount == 1);
}
