/**
The recording target: a host with no window and no tty (`TST1`–`TST3`).

$(B This is the point of the package, not a test helper.) An application's frame
loop has never been testable — `apps/hue`'s GUI module is excluded from its test
build, `apps/terminal`'s entry point likewise — not because the logic is
untestable but because it sits next to a window. A host that satisfies the same
contract while recording instead of drawing removes that reason.

Scripted events go in; what the application $(I asked for) comes out — the frames
it drew, the operations in each, whether it skipped one, the pointer shapes and
clipboard writes it requested, whether it quit. A test asserts on intent, not on
pixels, which is both easier to write and more stable than a screenshot.

It is also the parity oracle (`TST3`): the same script driven through this and
through a live backend must produce the same operation stream, so "one definition,
three targets" is checkable at $(I session) scope rather than only per widget.
*/
module sparkles.ui_app.record;

import sparkles.ui_app.specimen_font : SpecimenFontRequest;

import sparkles.base.term_color : RgbColor;
import sparkles.ui.effect : EffectRegistry;
import sparkles.ui.image : ImageRegistry;
import sparkles.base.term_control : PointerShape;
import sparkles.input : Event, InputCapabilities, InputTextPool, cellPointer, match, ResizeEvent,
    TextId;
import sparkles.ui.arena : GcArena;
import sparkles.ui.canvas : DrawOp, RecordingCanvas;
import sparkles.ui.geometry : Size;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui.paragraph_state : CellSpan;
import sparkles.ui_app.backend : Backend;
import sparkles.ui_app.host : FrameOpsOf, HostState, canReadClipboard, isHost, modsOf,
    recordedOpCapacity, RunConfig, withRealSize;

/// One recorded frame: what the application drew, and whether it drew at all.
struct RecordedFrame
{
    import core.time : Duration;

    DrawOp[] ops;  /// the display list it produced
    bool skipped;  /// it declined to draw (`skipFrame`)
    bool requested; /// it asked for another frame after this one
    /// The timed-wake ask it made this frame (`HST16`); `Duration.max` when
    /// none. The recorder does not simulate time — the ask is captured as
    /// intent, which is the assertable half of the contract.
    Duration wakeAsk = Duration.max;
    /// The text cursor it asked for (`HST20`); hidden when it asked none.
    import sparkles.base.term_control : TextCursor;
    TextCursor cursor;
}

/**
A host that records instead of drawing.

Satisfies $(REF isHost, sparkles,ui_app,host), so an application's `present` and
`handle` are the same code here as against a live backend.
*/
struct RecordingHost
{
    // A recorder is the one host a test puts on the stack — by the dozen, and
    // on whatever thread the runner picked. `recordedOpCapacity` keeps it a
    // kilobyte rather than a screenful; every frame's operations are `dup`ed to
    // the heap on the line below anyway, so nothing here was ever served by
    // inline storage.
    // The recorder's frames outlive the frame that drew them (that is what a
    // recorder is for), so its operations' text must too — the collector's
    // arena, not the per-frame one. See `FrameOpsOf`.
    mixin HostState!(recordedOpCapacity, GcArena);

    // ── what the caller sets up ─────────────────────────────────────────────

    /// The surface size reported to the application.
    Size size = Size(80, 24);
    /// The capabilities it declares. A terminal by default, since that is the
    /// more constrained target and the one a test should default to proving
    /// against.
    InputCapabilities capabilities = cellPointer;
    /// The backend it claims to be.
    Backend backend = Backend.tui;
    /// Seconds per frame, for an application that animates.
    float frameSeconds = 1.0f / 60;

    // ── what the run produced ───────────────────────────────────────────────

    /// Every frame, in order.
    RecordedFrame[] frames;
    /// Pointer shapes requested, in order.
    PointerShape[] shapes;
    /// Clipboard writes, window titles, and out-of-band terminal writes.
    string[] clipboardWrites;
    /// ditto
    string[] titles;
    /// ditto
    string[] outOfBand;
    /// Clipboard reads requested (`INP25`), in order; a test answers one by
    /// feeding `PasteEvent`s carrying its number.
    uint[] clipboardReads;
    /// Caret areas a text field reported (`EDI6`), in cells, in order.
    int[4][] textInputAreas;
    /// ditto
    CellSpan[] textInputBoxes;
    /// Whether the application asked for fullscreen at any point.
    bool fullscreenToggled;

@safe:

    /// The canvas an application reaches for at the third render level. A
    /// recorder, so even a hand-written renderer is checkable here.
    RecordingCanvas canvas;

    /**
    Declares the target a test proves against (`CAP1`), as a live loop
    declares its own when it opens: a window's, say, that paints between
    rows (`subCellScroll`, `SCV14`), where the recorder's own is a
    terminal's. A narrowing ($(LREF narrowTarget)) still meets it.
    */
    void declare(in TargetCapabilities target) pure nothrow @nogc
    {
        declareTarget(target);
    }

    /// ditto, a window's pixels: the recorder's target, painting between rows.
    void declarePixels() pure nothrow @nogc
    {
        auto t = declaredTarget;
        t.subCellScroll = true;
        declareTarget(t);
    }

    void pointerShape(PointerShape s) pure nothrow { shapes ~= s; }
    void clipboard(scope const(char)[] text) pure nothrow { clipboardWrites ~= text.idup; }
    /// Records where a text field's caret is, in cells.
    void textInputArea(int column, int row, int columns, int rows) pure nothrow
        { textInputAreas ~= [column, row, columns, rows]; }
    /// ditto, for a caret in prose
    void textInputArea(in CellSpan box) pure nothrow { textInputBoxes ~= box; }
    void readClipboard(uint request) pure nothrow { clipboardReads ~= request; }
    void title(scope const(char)[] t) pure nothrow { titles ~= t.idup; }
    void writeOutOfBand(scope const(char)[] seq) pure nothrow { outOfBand ~= seq.idup; }

    /// The texts a recorded `CompositionEvent` names (`INP24`): a recording
    /// carries them beside its events, and `holdTexts` puts them here.
    ref InputTextPool inputTexts() return @safe pure nothrow
    {
        if (inputTexts_ is null)
            inputTexts_ = new InputTextPool;
        return *inputTexts_;
    }

    /**
    Interns a recording's texts in order, so the `n`th is named by
    $(LREF recordedText)`(n)`: what a scripted `CompositionEvent` names.
    */
    void holdTexts(in string[] texts) @safe pure nothrow
    {
        foreach (i, text; texts)
        {
            const id = inputTexts.intern(text);
            assert(id.hasValue && id.value == recordedText(i), "a recording's texts are interned first");
        }
    }

    private InputTextPool* inputTexts_;

    /// Kept, as the terminal arm keeps it: a recording host paints nothing,
    /// but whoever paints its op stream afterwards (a `--render`) resolves the
    /// handles in it through $(LREF imageRegistry).
    void images(const(ImageRegistry)* registry) @safe pure nothrow @nogc
    {
        imageRegistry = registry;
    }

    /// The registry the application bound (borrowed), or `null`.
    const(ImageRegistry)* imageRegistry;

    /// Accepted and dropped: a recording host keeps the op stream, brackets
    /// included, and applies nothing. A test that wants to check an effect
    /// asserts on the ops.
    void effects(const(EffectRegistry)*, RgbColor) @safe pure nothrow @nogc {}

    /// Reported `false`, matching a terminal and Android — a test that assumes
    /// fullscreen exists should have to say so.
    bool fullscreenSupported() const pure nothrow @nogc => false;
    /// ditto
    void toggleFullscreen() pure nothrow { fullscreenToggled = true; }

    /// The font errand (`HST14`), recorded: each request is captured and
    /// becomes the reported size — a test asserts both the asks and the value
    /// the application then reads back. The cell `size` does not change (the
    /// recorder has no real glyphs to re-measure).
    int fontSizePx() const pure nothrow @nogc => fontSizePxValue;
    /// ditto
    void fontSize(int px) pure nothrow
    {
        fontSizePxValue = px;
        fontSizeRequests ~= px;
    }

    /// ditto
    int fontSizePxValue = 18;
    /// ditto
    int[] fontSizeRequests;

    /// Independent specimen requests, retained by value including coordinates.
    SpecimenFontRequest[] specimenFontRequests;
    private SpecimenFontRequest specimenSelection;
    private bool specimenDrawing;

    /// Records a successful exact preview selection independently of UI size.
    bool specimenFont(const SpecimenFontRequest request) @safe pure nothrow
    {
        specimenSelection = request;
        specimenSelection.coordinates = request.coordinates.dup;
        specimenSelection.fallbacks = request.fallbacks.dup;
        specimenFontRequests ~= specimenSelection;
        return true;
    }
    /// ditto
    SpecimenFontRequest specimenFont() const @safe pure nothrow => specimenSelection;
    /// A recorder cannot measure faces; these are deterministic grid estimates.
    int specimenCellWidth() const @safe pure nothrow @nogc => specimenSelection.px / 2;
    /// ditto
    int specimenCellHeight() const @safe pure nothrow @nogc => specimenSelection.px;
    /// Recording uses one device pixel per logical pixel.
    double fontDensity() const @safe pure nothrow @nogc => 1;
    /// No runtime face is resolved by the backend-free recorder.
    string fontPath() const @safe pure nothrow @nogc => null;
    /// Opens the same scope the native canvas offers.
    bool beginSpecimen() @safe pure nothrow @nogc
    {
        if (specimenDrawing || !specimenFontRequests.length)
            return false;
        specimenDrawing = true;
        return true;
    }
    /// Restores recording of the interface.
    void endSpecimen() @safe pure nothrow @nogc { specimenDrawing = false; }
    /// Counts preview rendering requests without requiring a concrete backend.
    void specimenTextRendering(T)(in T settings) { ++specimenRenderingRequests; }
    /// ditto
    size_t specimenRenderingRequests;

    /**
    The `HST15` errands, recorded. The recorder runs no fibers: each
    `spawnDaemon` ask is counted and `false` returned, so a component keeps
    its synchronous fallback — which is exactly what makes a recorded run
    deterministic. Wakes are counted too; a scripted run has no park to
    interrupt.
    */
    size_t daemonAsks;
    /// ditto
    bool spawnDaemon(scope void delegate() fiberBody) pure nothrow
    {
        ++daemonAsks;
        return false;
    }

    /// ditto — the signal for other threads is there too (`HST23`): a test raises it,
    /// and each scripted event's frame is the pass that takes it.
    size_t wakes;
    /// ditto
    void wake() pure nothrow { ++wakes; }

    /// The operations of the last frame, for the common single-frame assertion.
    const(DrawOp)[] lastOps() const pure nothrow @nogc
        => frames.length ? frames[$ - 1].ops : null;

    /// Frames actually drawn — a skipped one is not a frame the user saw.
    size_t drawnFrames() const pure nothrow @nogc
    {
        size_t n;
        foreach (ref f; frames)
            if (!f.skipped)
                ++n;
        return n;
    }
}

static assert(isHost!RecordingHost, "the recorder must satisfy the same"
    ~ " contract as a live host — that is the whole point of it");
static assert(canReadClipboard!RecordingHost);

/// Recording owns coordinates and a preview request preserves the interface size.
@("ui_app.record.specimenIndependentAndOwnsCoordinates")
@safe pure nothrow unittest
{
    import sparkles.font : Tag, UserCoordinate;
    RecordingHost host;
    UserCoordinate[] coordinates = [UserCoordinate(Tag("wght"), 700 << 16)];
    auto request = SpecimenFontRequest("fixture.ttc", 2, 30, coordinates);
    assert(host.specimenFont(request));
    coordinates[0].value = 100 << 16;
    assert(host.specimenFontRequests[0].coordinates[0].value == 700 << 16);
    assert(host.fontSizePx == 18);
    assert(host.beginSpecimen());
    assert(!host.beginSpecimen());
    host.endSpecimen();
    assert(host.beginSpecimen());
    host.endSpecimen();
}


/**
Drives `present`/`handle` over a scripted event list and returns the record.

One frame per event, plus a first frame before any input (an application draws
before it is touched) and one more for each `requestFrame`. The loop ends when
the script runs out or the application quits — whichever comes first, so a test
for "does `q` quit" does not have to pad its script.

Params:
    cfg = the run configuration the application would have been given
    present = called to build each frame
    handle = called per event
    script = the events to deliver, in order
    setup = the `HST19` setup phase: configure the host (size, capabilities)
        and run whatever the application does once the surface exists, before
        the first frame. Optional — pass `null` for an application whose first
        frame is its first contact with the surface.
    shutdown = called after the final frame, including when a callback throws.
*/
RecordingHost runRecorded(Present, Handle, Shutdown = typeof(null))(
    in RunConfig cfg, scope Present present, scope Handle handle,
    in Event[] script, scope void delegate(ref RecordingHost) @safe setup = null,
    scope Shutdown shutdown = null)
{
    RecordingHost h;
    scope (exit)
    {
        static if (!is(Shutdown == typeof(null)))
            shutdown(h);
    }
    if (setup !is null)
        setup(h);

    void frame()
    {
        h.beginFrameState();
        present(h);
        h.frames ~= RecordedFrame(
            ops: h.ops()[].dup,
            skipped: h.frameSkipped,
            requested: h.frameRequested,
            wakeAsk: h.wakeAsk,
            cursor: h.textCursorAsk,
        );
    }

    frame(); // an application draws before anything happens to it

    foreach (e; script)
    {
        if (h.quitRequested)
            break;
        // `HST17`: the script is the only evidence a recorder has.
        h.noteModifiers(modsOf(e, h.modifiers));
        // A resize with a size is the surface's new size, as on a live host
        // (`RES40`); a zero one is normalized to the size it has (`HST7`).
        e.match!((in ResizeEvent r) {
            if (r.size.width > 0 && r.size.height > 0)
                h.size = r.size;
        }, (in _) {});
        handle(h, withRealSize(e, h.size));
        frame();
    }

    // Honour the last frame's request, so an animation's final step is recorded
    // rather than cut off by the script ending.
    while (!h.quitRequested && h.frames.length && h.frames[$ - 1].requested)
        frame();

    return h;
}

// ---------------------------------------------------------------------------
// Tests — the contract, asserted with no window and no tty.
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.ui.canvas : fillRectOp, OpKind;
    import sparkles.ui.geometry : Rect;
    import sparkles.input : charEvent, Key, keyEvent, PointerAction,
        PointerButton, PointerEvent, Point, ResizeEvent;

    // Attributes are explicit: a non-templated helper does NOT infer them, so
    // an unannotated one is `@system` and makes every lambda calling it
    // `@system` too — which then cannot be called from a `@safe` unittest.
    private DrawOp fill(int x) @safe pure nothrow
        => fillRectOp(Rect(x, 0, 1, 1));
}

@("ui_app.record.framesAndOps")
@safe
unittest
{
    // The shape every application has: draw in `present`, react in `handle`.
    int marks;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) { h.ops() ~= fill(marks); },
        (ref RecordingHost h, in Event e) { ++marks; },
        [charEvent('a'), charEvent('b')]);

    // One frame before input, then one per event.
    assert(rec.frames.length == 3);
    assert(rec.frames[0].ops.length == 1 && rec.frames[0].ops[0].rect.x == 0);
    assert(rec.frames[1].ops[0].rect.x == 1);
    assert(rec.frames[2].ops[0].rect.x == 2);
    assert(rec.drawnFrames == 3);
}

@("ui_app.record.modifierLevelSurvivesAnEventThatCarriesNone")
@safe
unittest
{
    import sparkles.input : Mods;

    // `HST17` as a recorder can see it: a level, held across the events that
    // do not report one. The GPU arm re-polls instead — this is the answer for
    // every target that cannot.
    Mods[] seen;
    cast(void) runRecorded(RunConfig.init,
        (ref RecordingHost h) { seen ~= h.modifiers; },
        (ref RecordingHost h, in Event e) {},
        [
            charEvent('a', Mods(shift: true)),
            Event(ResizeEvent(Size(80, 24))),
            charEvent('b'),
        ]);

    assert(seen.length == 4);
    assert(!seen[0].shift, "nothing has happened yet");
    assert(seen[1].shift, "the key reported the level");
    assert(seen[2].shift, "a resize is not evidence Shift was let go");
    assert(!seen[3].shift, "a key without it is");
}

@("ui_app.record.quitStopsTheRun")
@safe
unittest
{
    // A test for "does `q` quit" should not have to pad its script: the loop
    // ends at the quit, and the remaining events are not delivered.
    int handled;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {},
        (ref RecordingHost h, in Event e) {
            ++handled;
            h.quit();
        },
        [charEvent('q'), charEvent('x'), charEvent('y')]);

    assert(rec.quitRequested);
    assert(handled == 1, "events after the quit are not delivered");
    assert(rec.frames.length == 2, "the frame the quit happened in is recorded");
}

@("ui_app.record.skippedFramesAreVisible")
@safe
unittest
{
    // `skipFrame` is part of the contract, so a test can assert an application
    // declines to draw when nothing changed — the property `apps/terminal`'s
    // near-zero idle CPU depends on.
    bool dirty = true;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {
            if (!dirty)
                return h.skipFrame();
            h.ops() ~= fill(0);
            dirty = false;
        },
        (ref RecordingHost h, in Event e) {},
        [charEvent('a'), charEvent('b')]);

    assert(rec.frames.length == 3);
    assert(!rec.frames[0].skipped && rec.frames[1].skipped && rec.frames[2].skipped);
    assert(rec.drawnFrames == 1, "a skipped frame is not one the user saw");
}

@("ui_app.record.requestedFramesAreDelivered")
@safe
unittest
{
    // An animation asks for one more frame at a time; the run keeps going until
    // it stops asking, rather than being cut off when the script ends.
    int steps = 3;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {
            if (--steps > 0)
                h.requestFrame();
        },
        (ref RecordingHost h, in Event e) {},
        Event[].init);

    assert(rec.frames.length == 3, "the animation ran to its own end");
    assert(!rec.frames[$ - 1].requested, "and stopped asking");
}

@("ui_app.record.platformCallsAreCaptured")
@safe
unittest
{
    // The errands an application performs on its host are recorded as intent,
    // which is what makes them assertable at all — a real run writes them to a
    // terminal or a window manager and leaves nothing to check.
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) { h.pointerShape(PointerShape.pointer); },
        (ref RecordingHost h, in Event e) {
            h.clipboard("copied");
            h.readClipboard(4);
            h.title("new title");
            h.writeOutOfBand("\x1b]52;c;…\x07");
            h.toggleFullscreen();
        },
        [charEvent('y')]);

    assert(rec.shapes == [PointerShape.pointer, PointerShape.pointer]);
    assert(rec.clipboardWrites == ["copied"]);
    assert(rec.clipboardReads == [4]);
    assert(rec.titles == ["new title"]);
    assert(rec.outOfBand.length == 1);
    assert(rec.fullscreenToggled);

    // Fullscreen is reported unsupported by default — a terminal and Android
    // both lack it, so a test that assumes otherwise has to say so.
    assert(!rec.fullscreenSupported);
}

@("ui_app.record.fontSizeErrandIsCaptured")
@safe
unittest
{
    // The font errand (`HST14`): each ask is recorded, and the value the
    // application reads back is the one it set — a Ctrl+= handler's whole
    // observable contract, with no window and no atlas.
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {},
        (ref RecordingHost h, in Event e) { h.fontSize(h.fontSizePx + 2); },
        [charEvent('+'), charEvent('+')]);

    assert(rec.fontSizeRequests == [20, 22]);
    assert(rec.fontSizePx == 22);
}

@("ui_app.record.daemonAsksAreCountedAndRefused")
@safe
unittest
{
    import sparkles.ui_app.host : canSpawnDaemon, canWake;

    // `HST15` is capability-by-presence, and the recorder presents it — a
    // component's ring branch type-checks headlessly...
    static assert(canSpawnDaemon!RecordingHost && canWake!RecordingHost);

    // ...but the answer at run time is `false`: no fibers run here, the
    // component keeps its synchronous fallback, and the test still sees
    // that the ask was made.
    bool ringPath;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {
            ringPath = h.spawnDaemon(delegate void() {
                assert(false, "the recorder must never run a daemon");
            });
        },
        (ref RecordingHost h, in Event e) { h.wake(); },
        [charEvent('a')]);

    assert(!ringPath, "the recorder refuses, so the sync path stays taken");
    assert(rec.daemonAsks == 2, "one ask per frame, both captured");
    assert(rec.wakes == 1);
}

@("ui_app.record.aSignalStandsUntilTheNextPass")
@safe unittest
{
    import sparkles.ui_app.host : canSignal;
    import sparkles.ui_app.wake : WakeSignal;

    static assert(canSignal!RecordingHost);
    WakeSignal kept;
    bool[] raised;
    cast(void) runRecorded(RunConfig.init,
        (ref RecordingHost h) {
            kept = h.wakeSignal;
            raised ~= kept.isRaised;
        },
        (ref RecordingHost h, in Event e) {
            h.wakeSignal.raise();
            assert(h.wakeSignal is kept && kept.isRaised);
        },
        [charEvent('a')]);
    assert(raised == [false, false], "the pass took it before the application's frame");
    kept.raise(); // the run is over
}

@("ui_app.record.wakeAsksAreRecordedPerFrame")
@safe
unittest
{
    import core.time : Duration, msecs;

    // `HST16`: the timed-wake ask is per-frame intent, captured like ops and
    // skips — a component's "poll me again in 150 ms while refreshing" is
    // assertable with no clock and no tty.
    bool refreshing = true;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {
            if (refreshing)
                h.wakeIn(150.msecs);
        },
        (ref RecordingHost h, in Event e) { refreshing = false; },
        [charEvent('a')]);

    assert(rec.frames.length == 2);
    assert(rec.frames[0].wakeAsk == 150.msecs, "the ask while refreshing");
    assert(rec.frames[1].wakeAsk == Duration.max,
        "no ask once the work is done — the wake stops costing by itself");
}

@("ui_app.record.resizeIsNormalized")
@safe
unittest
{
    // `HST7`: the producer's zero-size resize never reaches the application.
    Size seen;
    auto rec = runRecorded(RunConfig.init,
        (ref RecordingHost h) {},
        (ref RecordingHost h, in Event e) {
            import sparkles.input : match;
            e.match!(
                (in ResizeEvent r) { seen = r.size; },
                (in _) {},
            );
        },
        [Event(ResizeEvent())],
        (ref RecordingHost h) { h.size = Size(120, 40); });

    assert(seen == Size(120, 40), "the application never sees a zero resize");
}

@("ui_app.record.capabilitiesReachTheApplication")
@safe
unittest
{
    // A held-key affordance must ask before using it (`INP16`), and this is
    // where that branch becomes testable: the same application code, two
    // declared targets, two paths.
    bool usedHeldKeys;
    auto run(InputCapabilities caps)
    {
        usedHeldKeys = false;
        return runRecorded(RunConfig.init,
            (ref RecordingHost h) { usedHeldKeys = h.capabilities.keyRelease; },
            (ref RecordingHost h, in Event e) {},
            Event[].init,
            (ref RecordingHost h) { h.capabilities = caps; });
    }

    run(cellPointer);
    assert(!usedHeldKeys, "a terminal cannot report key-up");

    run(InputCapabilities(keyRelease: true));
    assert(usedHeldKeys);
}

@("ui_app.record.narrowTarget")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.tokens : capabilitiesOf, meet, Profile;

    // A narrowing takes away and never adds (`CAP5`), and widening restores
    // the declaration exactly.
    RecordingHost h;
    const declared = h.declaredTarget;
    assert(h.target == declared);
    h.narrowTarget(capabilitiesOf(Profile.baseline));
    assert(h.target == meet(declared, capabilitiesOf(Profile.baseline)));
    assert(!h.target.unicode && h.declaredTarget == declared);
    h.widenTarget();
    assert(h.target == declared);
}

@("ui_app.record.declaresAWindowsTarget")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.tokens : capabilitiesOf, meet, Profile;

    // A test proves against a window's pixels as a live loop would declare
    // them (`SCV14`), and a narrowing still meets the declaration (`CAP5`).
    RecordingHost h;
    assert(!h.target.subCellScroll, "the recorder's own target is a terminal's");
    h.declarePixels();
    assert(h.target.subCellScroll && h.declaredTarget.subCellScroll);
    h.narrowTarget(capabilitiesOf(Profile.baseline));
    assert(h.target == meet(h.declaredTarget, capabilitiesOf(Profile.baseline)));
    h.widenTarget();
    auto t = h.declaredTarget;
    t.reducedMotion = true;
    h.declare(t);
    assert(h.target.reducedMotion && h.target.subCellScroll);
}

/// The id a recording's `n`th text has once `RecordingHost.holdTexts` interns it.
TextId recordedText(size_t n) @safe pure nothrow @nogc => TextId(cast(uint) n, 1);

@("ui_app.record.recordingCarriesItsTexts")
@safe pure nothrow
unittest
{
    import sparkles.input : CompositionEvent;
    import sparkles.ui_app.host : hasInputTexts, withPreedit;

    // `INP24`: a recording names its preedits by id and carries the texts.
    static assert(hasInputTexts!RecordingHost);
    RecordingHost h;
    h.holdTexts(["にほ", "ん"]);
    CompositionEvent update;
    update.preedit = recordedText(1);
    string seen;
    withPreedit(h, update, (scope const(char)[] s) { seen = s.idup; });
    assert(seen == "ん");
    withPreedit(h, CompositionEvent.init, (scope const(char)[] s) { seen = s.idup; });
    assert(seen == "", "an ending update has no preedit");
}

/// Caller mutations cannot change a recorded fallback-list snapshot.
@("ui_app.record.specimenFallbackSnapshot")
@safe pure nothrow unittest
{
    import sparkles.ui_app.specimen_font : SpecimenFallbackFace;
    ubyte[] bytes = [1, 2, 3];
    auto fallbacks = [SpecimenFallbackFace(bytes, 0, 42)];
    RecordingHost host;
    assert(host.specimenFont(SpecimenFontRequest(fallbacks: fallbacks)));
    fallbacks[0].faceIndex = 1;
    assert(host.specimenFont().fallbacks[0].faceIndex == 0);
    assert(host.specimenFontRequests[0].fallbacks[0].faceIndex == 0);
}
