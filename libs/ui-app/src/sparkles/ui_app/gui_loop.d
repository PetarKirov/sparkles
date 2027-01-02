/**
The GPU arm of the host (`APP4`, `HST6`, `HST9`).

The mirror of the terminal arm, and different from it in exactly one way that
matters: a window $(B has) a frame clock, so this paces rather than blocks. The
application is asked to present every frame and decides whether anything
changed.

$(B Declining a frame skips the buffer swap, not just the drawing.) That is the
whole point of `HST6`: a terminal emulator with nothing to redraw polls input,
paces to its frame rate and leaves the last frame on screen — swapping an
identically-redrawn buffer would cost the same as drawing it. Beginning and
ending a frame unconditionally would erase the property.

$(B Where a ring is available, event-horizon owns the cadence) (its SPEC
§15.3, the GUI shape): raylib's own pacing is disabled and the loop runs
in the root fiber over a `Ticker` — absolute frame deadlines, missed
frames skipped — parking in the $(B ring) between frames, where any
subprocess, watch, and timer fibers the application spawns run. Raylib is
thereby demoted to render + window + input sampling. Where loop creation
fails, raylib keeps its own pacing — the explicit fallback arm, selected
once and reported on `GuiHost.asyncLoop`.
*/
module sparkles.ui_app.gui_loop;

version (UiAppGui):

import core.time : msecs;

import sparkles.base.term_control : CursorShape, PointerShape, TextCursor;
import sparkles.base.buffer : SharedBuffer;
import sparkles.input : Event, InputCapabilities, Mods, mousePointer, pasteChunks,
    touchPointer;
import sparkles.ui.canvas : DrawOp;
import sparkles.ui.geometry : Size;
import sparkles.ui_app.backend : Backend;
import sparkles.ui_app.gui_setup : GuiRequest, GuiSession, openGuiSession;
import sparkles.ui_app.host : FrameOps, HostState, canReadClipboard, isHost, noDraw, noSetup,
    noShutdown, PointerUnit, raylibFrameMustDraw, RunConfig, TouchGestures, withRealSize;
import sparkles.base.term_color : RgbColor;
import raylib : GetTime;
import sparkles.ui.effect : EffectRegistry;
import sparkles.ui.image : ImageRegistry;
import sparkles.ui_raylib.effect_gpu : EffectGpu;
import sparkles.ui_raylib.image_textures : ImageTextures;
import sparkles.ui_raylib.raylib_canvas : GuiMeasure, raylibCapabilities, RaylibCanvas;
import sparkles.ui_raylib.events : RaylibEvents;
import sparkles.ui_raylib.window : Window;

/// The host an application sees in a window.
struct GuiHost
{
    mixin HostState;

    private GuiSession* session;
    private SharedBuffer!(char, 4096) drawScratch;
    private ImageTextures imageTextures;
    private EffectGpu effectGpu;
    private float pinnedClock = -1; /// `pinEffectClock`; negative = live

    /// `true` when the event-horizon arm paces (raylib never sleeps);
    /// `false` on the raylib-paced fallback (no ring available).
    bool asyncLoop;

    private void delegate(void delegate()) _spawnDaemon;

    /**
    Park a background fiber on the loop's own scope (`HST15`): between
    frames the thread parks in the ring, which is where the daemon runs.
    Returns `false` on the raylib-paced fallback (no ring): the component
    keeps its polled path.
    */
    bool spawnDaemon(void delegate() fiberBody) @system
    {
        if (_spawnDaemon is null)
            return false;
        _spawnDaemon(fiberBody);
        return true;
    }

    /// `HST15`: on a paced arm the next frame is already coming, so a wake
    /// asks for nothing — it exists so a component wakes its host without
    /// branching on the target.
    void wake() @safe pure nothrow @nogc {}

    /// The surface, in cells — pixels divided by the loaded cell metrics, so an
    /// application reasons in the same unit on both targets.
    Size size() const @system
        => Size(session.window.width / session.cellW,
                session.window.height / session.cellH);

    /// A window is a mouse target on the desktop and a touch target on a phone;
    /// the difference is not observable until a contact arrives, so the loop
    /// declares it rather than guessing.
    InputCapabilities capabilities;

    /// ditto
    Backend backend() const @safe pure nothrow @nogc => Backend.gui;

    /// Seconds the last frame took — the clock every animation reads.
    float frameSeconds() const @system => session.window.frameSeconds;

    /// The font pixel size, and the errand changing it (`HST14`): reloads the
    /// face set and re-measures the cell metrics, so `size` changes on its
    /// next read. Call from `handle` — it runs outside the frame bracket,
    /// where the reload's texture upload is safe.
    int fontSizePx() const @system => session.fontSizePx;
    /// ditto
    void fontSize(int px) @system => session.setFontSize(px);

    /// The pointer's shape over the window (`INP30`); the one write is trusted.
    void pointerShape(PointerShape s) @safe
        => (() @trusted => session.window.pointerShape(s))();

    /**
    Captures the frame about to be presented into `path`, an errand only the
    GPU arm can serve — hence probed with `__traits(hasMember)` rather than
    required of every host (`SPEC` §3.1: absence degrades, never breaks).

    Deferred to the swap by `Window.screenshot`; a component may therefore call
    it from `frame`, outside the drawing bracket, which is the only place it
    has a host to call.
    */
    void screenshot(in char[] path) @safe => session.window.screenshot(path);

    void clipboard(in char[] text) @safe => session.window.clipboard(text);

    /**
    Reads the system clipboard for request `request` (`INP25`). The answer
    arrives after the next poll as `PasteEvent`s carrying `request`, so the
    read never blocks a step and a late answer is recognisable.
    */
    void readClipboard(uint request) @safe
    {
        pendingClipboard = session.window.clipboardText();
        pendingRequest = request;
    }

    /// The clipboard answer waiting for the next poll, and its request.
    private string pendingClipboard;
    /// ditto
    private uint pendingRequest;

    void title(in char[] t) @safe => session.window.title(t);

    /**
    Binds the image registry this host's canvas resolves handles against
    (`IMG3`), uploading each image on the first frame that draws it.

    Borrowed: the application owns the registry, and it must outlive the run.
    A host that is never given one paints `IMG4`'s placeholder for every
    image, which is also what the terminal and headless arms do — so calling
    this is how a GUI gains pixels, not how an application gains images.
    */
    void images(const(ImageRegistry)* registry) @system
        => imageTextures.attach(registry);

    /**
    Binds the effect registry this host's canvas resolves ids against
    (`EFX11`, `EFX13`).

    An effect with a GLSL twin is compiled on first use and its subtree is
    rendered through a texture the size of the bracket; one without degrades
    to unaffected per `EFX3`. `pageFg` is unused here — a GPU canvas paints
    already-resolved colours and never has to ask what `default` means — and
    is accepted so an application binds its registry identically on every arm.
    */
    void effects(const(EffectRegistry)* registry, RgbColor) @system
        => effectGpu.attach(registry);

    /**
    Pins the clock every effect's `uTime` reads to `seconds`, for the rest of
    the run; a negative value unpins it (`DBG1`).

    An animated effect — the CRT's jitter, roll and flicker — makes two
    captures of the same frame differ, and a byte-comparison of them then
    reports a change under test that is not there. A capture hook pins the
    clock once, before the first frame, and every effect's animation is
    frozen at the same phase in every run.
    */
    void pinEffectClock(float seconds) @safe pure nothrow @nogc
    {
        pinnedClock = seconds;
    }

    /// A window has no out-of-band channel: the terminal's escape sequences
    /// address a terminal. Accepted and dropped so an application does not have
    /// to branch on the target for something the other one needs.
    void writeOutOfBand(scope const(char)[]) @safe pure nothrow @nogc {}

    bool fullscreenSupported() const @system => session.window.fullscreenSupported;
    /// ditto
    void toggleFullscreen() @system => session.window.toggleFullscreen();

    /**
    The text measurer layout and the display list use on this target
    (`GLY10`): interface runs in their face while the target draws it, cell
    metrics otherwise — so a narrowed preview lays out as the terminal would.
    */
    GuiMeasure textMeasure() @system
        => GuiMeasure(target.proportionalText ? &session.uiFonts : null,
            session.cellW, session.cellH);

    /// The canvas, for an application with a renderer of its own (`HST3`) —
    /// `apps/terminal` paints a VT screen cell by cell and would not survive
    /// being routed through a display list.
    RaylibCanvas canvas() @system
    {
        auto c = RaylibCanvas(&session.fonts, &drawScratch,
            session.cellW, session.cellH, capabilities: target);
        c.uiFonts = &session.uiFonts;
        c.density = session.uiScale;
        // A thumb a finger can take where there is no pointer (`SCV13`).
        if (!capabilities.hover)
            c.minThumbPx = cast(int)(48 * session.uiScale + 0.5f);
        c.images = &imageTextures;
        c.fx = &effectGpu;
        return c;
    }

    /**
    The window, the `HST3` companion to $(LREF canvas).

    A renderer of its own needs more than a canvas: the pixel size (cells are
    a truncating division of it, so an application positioning chrome to the
    pixel cannot recover it), the scissor, the clear colour, the screenshot.
    Each is a $(B window) operation rather than a drawing one, and inventing a
    host errand per call would only rename them.

    $(B Not the frame bracket.) `beginFrame`/`endFrame` belong to the arm —
    calling them from `present` or the draw phase nests a bracket inside the
    one already open, and `HST6`'s declined frame stops meaning anything.
    */
    ref Window window() @system => session.window;
}

static assert(isHost!GuiHost);

/**
Paints the frame's text cursor (`HST20`) over the drawn frame: a window has
no cursor of its own to place, so the caret is a bar two device pixels wide
at the cell's left edge (or the whole cell, or a line under it).
*/
private void paintTextCursor(in TextCursor c, int cellW, int cellH, float scale, RgbColor color)
    @system
{
    import raylib : Color, DrawRectangle;

    if (!c.visible)
        return;
    const x = c.x * cellW, y = c.y * cellH;
    const thin = scale > 1 ? cast(int)(2 * scale + 0.5f) : 2;
    const rgba = Color(color.r, color.g, color.b, 255);
    final switch (c.shape)
    {
        case CursorShape.bar: DrawRectangle(x, y, thin, cellH, rgba); break;
        case CursorShape.block: DrawRectangle(x, y, cellW, cellH, Color(color.r, color.g, color.b, 128)); break;
        case CursorShape.underline: DrawRectangle(x, y + cellH - thin, cellW, thin, rgba); break;
    }
}
static assert(canReadClipboard!GuiHost);

/**
Runs `present`/`handle` in a window until the application quits or the platform
closes it.

`draw` is the post-display-list phase (`HST13`): called $(B inside) the frame
bracket, after the host's operations painted — the only place a canvas call is
valid, which is why an application with a renderer of its own cannot paint from
`present`. A skipped frame skips it with the rest of the bracket.

Returns `false` when the window opened but no font resolved — the caller reports
which family it asked for, since a window painting without a font is a blank one.
*/
bool runGui(alias present, alias handle, alias draw = noDraw,
    alias setup = noSetup, alias shutdown = noShutdown)(in RunConfig cfg, in GuiRequest req)
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.interp.immediate : paint;

    GuiSession session;
    if (!openGuiSession(req, session))
        return false;

    GuiHost host;
    host.session = &session;
    // The window's constants, plus the interface face when it loaded (`GLY10`).
    auto declared = raylibCapabilities;
    declared.proportionalText = session.uiFonts.present;
    host.declareTarget(declared);
    host.capabilities = mousePointer;
    version (Android)
        if (cfg.touchGestures != TouchGestures.none)
        {
            host.capabilities = touchPointer;
            host.capabilities.gestures = true; // `TRG2`: the recogniser is wired
        }
    // The terminal-grade keyboard, where the application asked for it: the
    // capability declaration IS the switch — RaylibEvents reads it back.
    host.capabilities.keyRelease = cfg.keyRelease;
    // Frames come at a fixed rate here, so a signal has nobody to wake (`HST23`).
    auto signal = host.wakeSignal;
    signal.attach(null);
    scope (exit)
        signal.detach();
    host.capabilities.clipboardRead = true; // `readClipboard` answers at the next poll

    // Uploaded textures are GL objects: free them here, while the context is
    // still up. A destructor would run at an unspecified point relative to
    // the window's own teardown, which is the classic way to leak or to free
    // against a dead context.
    scope (exit) host.imageTextures.release();
    scope (exit) host.effectGpu.release();
    scope (exit) shutdown(host);

    // `HST19`: the window exists and the font has settled on a cell size, so
    // an application that lays out before its first frame can now do it.
    setup(host);

    RaylibEvents events;
    events.capabilities = host.capabilities;

    // Whether the last frame had a surface to draw on; `false` at start, so
    // the first frame always draws.
    bool hadSurface;

    // One frame: sample input, present, swap unless declined (`HST6`).
    void oneFrame()
    {
        // Gesture thresholds are PHYSICAL, so they track the cell size — a
        // pinch or a font-size change moves it, and the recogniser's own
        // defaults (12 px slop, a 16 px row) describe no font we ship. Set
        // per frame, before the drain, because the drain is what advances the
        // recogniser. This is the host's job by construction: `cfg` is public
        // so the side that knows the rendered cell size sets it.
        const slop = session.cellH / 2.0f;
        events.gestures.cfg.slopPx = slop > 8 ? slop : 8;
        events.gestures.cfg.cellH = session.cellH;
        events.gestures.cfg.cellW = session.cellW;
        events.gestures.cfg.fractional = cfg.fractionalScroll;
        events.fractionalWheel = cfg.fractionalScroll;

        // Input first: the frame an application presents should reflect what
        // just happened, not what happened before it. `HST18`: a 1×1 cell is
        // how "positions in pixels" is spelled — the synthesizer's divisor,
        // set to the identity.
        const unit = cfg.pointerUnit == PointerUnit.pixels
            ? 1 : session.cellW;
        const unitH = cfg.pointerUnit == PointerUnit.pixels
            ? 1 : session.cellH;
        events.poll((Event e) { handle(host, withRealSize(e, host.size)); },
            unit, unitH);
        // `HST17`: the live level, not the last event's — read after the
        // drain, so a frame sees the modifiers it was actually held under.
        host.noteModifiers(events.modifiers);
        // `INP25`: a clipboard read asked for during the last frame is
        // answered now, after this frame's input, as a tagged paste.
        if (host.pendingRequest)
        {
            const request = host.pendingRequest;
            const text = host.pendingClipboard;
            host.pendingRequest = 0;
            host.pendingClipboard = null;
            Event[] answer;
            pasteChunks(text, (Event e) @safe { answer ~= e; }, request);
            foreach (e; answer)
                handle(host, e);
        }

        if (host.quitRequested)
            return;

        // A surface that was not there last frame (Android re-attaching the
        // activity's window) holds nothing the application drew: its first
        // frame draws even if the application would skip it (`skipFrame`),
        // and so does every frame `FramePacing.display` paces.
        const surface = session.window.surfaceReady;
        host.beginFrameState(mustDraw: raylibFrameMustDraw(cfg.pacing, surface, hadSurface));
        hadSurface = surface;
        present(host);

        // `HST6`: no swap, no clear — the last frame stays up. The window
        // system still gets its input pump (endFrame does it implicitly on
        // the drawing path).
        //
        // A window with no surface (an Android activity while stopped) takes
        // the same path: the application's non-drawing work — a terminal's
        // pty drain — ran in `present`, and there is nothing to swap to.
        if (host.frameSkipped || !surface)
        {
            session.window.pumpEvents();
            return;
        }

        session.window.beginFrame();
        session.window.resetClip();
        session.window.clear(RgbColor(0, 0, 0));
        host.effectGpu.clock(host.pinnedClock >= 0
            ? host.pinnedClock : cast(float) GetTime());
        auto canvas = host.canvas;
        paint(canvas, host.ops()[]);
        draw(host); // `HST13`: the application's own renderer, inside the bracket
        paintTextCursor(host.textCursorAsk, session.cellW, session.cellH, session.uiScale,
            host.textCursorHasColor ? host.textCursorColor : RgbColor(0xc0, 0xca, 0xf5));
        session.window.endFrame();
    }

    // The event-horizon arm (its SPEC §15.3, the GUI shape): the Ticker owns
    // the cadence; between frames the thread parks in the ring, where the
    // application's async fibers run. UI-sized fiber stacks — frames run
    // arbitrary paint code. (The `FrameOps`-sized stack temporaries that first
    // forced this are gone: an operation is 64 bytes now, and its text lives
    // in an arena. A UI budget is still not an I/O one.)
    import sparkles.event_horizon.sched : Sched, SchedOptions;

    SchedOptions schedOpts;
    schedOpts.stackSize = 1024 * 1024;
    schedOpts.maxFibers = 64;

    Sched sched;
    if (!Sched.create(sched, schedOpts).hasError)
    {
        scope (exit) sched.destroy();
        host.asyncLoop = true;
        session.window.targetFps(0); // the frame clock owns the cadence

        import core.time : usecs;

        import sparkles.event_horizon.errors : IoError;
        import sparkles.event_horizon.io : Ticker;
        import sparkles.event_horizon.scope_ : withScope;

        const fps = cfg.targetFps > 0 ? cfg.targetFps : 60;
        sched.run(() {
            // The scope is what lets the application park daemons on this
            // loop (`HST15`); its exit reaps them — parked operations
            // cancelled in-ring — before the window closes.
            cast(void) withScope!((ref sc) {
                // `sc` is a `ref` parameter — closures capture the slot,
                // never the referent, so its address goes through a local.
                auto scP = (() @trusted => &sc)();
                host._spawnDaemon = (void delegate() b) { scP.spawnDaemon(b); };
                scope (exit) host._spawnDaemon = null;

                const period = (1_000_000 / fps).usecs;
                auto ticker = Ticker.start(sched, period);
                while (!session.window.shouldClose && !host.quitRequested)
                {
                    // Surfaceless (an Android app in the background): keep
                    // pumping — input, lifecycle, the application's own work —
                    // at a pace that costs no battery to speak of, and take
                    // the full rate back the tick after the surface returns.
                    ticker.reschedule(session.window.surfaceReady
                        ? period : hiddenFramePeriod);
                    // Park in the ring until the frame is due: async work
                    // runs here, costing no frames and dropping no input
                    // (HST9).
                    cast(void) ticker.tick(sched);
                    oneFrame();
                }
            }, IoError)(sched);
        });
        return true;
    }

    // The raylib-paced fallback arm: endFrame sleeps to targetFps.
    while (!session.window.shouldClose && !host.quitRequested)
        oneFrame();
    return true;
}

/// The frame period of a loop whose window has no surface ($(REF
/// surfaceReady, sparkles,ui_raylib,window)): slow enough to cost nothing,
/// fast enough that output a background terminal produced is drained well
/// before its pty buffer fills.
enum hiddenFramePeriod = 250.msecs;

// A template arm is analysed only where it is instantiated, and this package
// has no application — so without this the whole GPU loop could be broken and
// `dub test :ui-app` would still pass.
@("ui_app.gui_loop.instantiates")
@system
unittest
{
    // Not inside `__traits(compiles)`: a failure there reports only that the
    // arm broke, and the reason — which is the useful half — is swallowed.
    RunConfig cfg;
    GuiRequest req;
    cast(void) &runGui!((ref GuiHost h) { h.ops() ~= DrawOp.init; },
            (ref GuiHost h, in Event e) { h.quit(); });

    // Compiled for real, never called, so a failure is the
    // compiler's own diagnostic rather than a gagged `__traits(compiles)`.
    static void typeCheck1(ref GuiHost h)
    {
        h.pointerShape(PointerShape.grab);
        h.clipboard("copied");
        h.title("a title");
        h.writeOutOfBand("ignored here");
        h.toggleFullscreen();
        h.fontSize(h.fontSizePx + 2);
        auto c = h.canvas;
        cast(void) h.window.width; // the `HST3` window handle
        Mods m = h.modifiers;
    }

    // The optional `HST15` errands are present on this host, and refused
    // (false) outside a live async arm — the raylib-paced-fallback answer.
    import sparkles.ui_app.host : canSpawnDaemon, canWake;

    static assert(canSpawnDaemon!GuiHost && canWake!GuiHost);
    GuiHost bare;
    assert(!bare.spawnDaemon(delegate void() {}),
        "no ring paces a bare host — the component keeps its polled path");
    bare.wake(); // free on a paced arm
}
