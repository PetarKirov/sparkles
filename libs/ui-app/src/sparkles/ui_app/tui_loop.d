/**
The terminal arm of the host (`APP4`, `HST6`, `HST9`).

$(B Two gates, and both are load-bearing.) `UiAppTui` says the configuration
brought `sparkles:ui-tui` — the `gui` configuration deliberately does not, so
without it this module cannot even resolve its import there. `Posix` says the
platform has a terminal session at all: `sparkles.ui_tui.session` imports
`Terminal` and `PosixEvents`, which exist only under `version (Posix)`, so
without it the `tui` and `full` configurations fail to type-check on Windows and
Android — the platform hue's APK targets.

Neither implies the other. A `gui`-configured build on Linux has `Posix` and not
`UiAppTui`; a `full` build on Windows has `UiAppTui` and not `Posix`.

$(B The repaint policy is the interesting part.) A terminal has no frame clock,
so this blocks on input rather than spinning: it draws, then waits. Two things
wake it besides input — an application that asked for another frame
($(REF HostState.requestFrame, sparkles,ui_app,host), what an animation needs on
a target that would otherwise sleep), and `RunConfig.idleTimeoutMs`, which is
how background work gets a turn without dropping keystrokes.

$(B Where a ring is available, event-horizon owns the wait) (its SPEC §15.3,
the TUI shape): stdin and `SIGWINCH` become daemon fibers feeding one
channel through `sparkles.ui_app.event_source`, the loop above runs in the
root fiber, and the thread's single blocking point is the ring wait — the
same repaint policy, expressed as a deadline on the channel take, with any
background fibers the application spawns sharing the wait. Where loop
creation fails (a seccomp'd sandbox with no io_uring and no kqueue shim),
the plain blocking arm below is the explicit fallback, selected once and
reported on `TuiHost.asyncLoop` — honest degradation, never a silent fork.
*/
module sparkles.ui_app.tui_loop;

version (UiAppTui):
version (Posix):

import sparkles.base.term_color : RgbColor;
import sparkles.ui.effect : EffectRegistry;
import sparkles.ui.geometry : Rect;
import sparkles.ui.image : ImageRegistry;
import sparkles.ui_tui.grid_canvas : EffectContext;
import sparkles.base.term_control : PointerShape;
import sparkles.input : Event, InputCapabilities, isEndOfInput, isNoEvent,
    NoEvent;
import sparkles.ui.canvas : DrawOp;
import sparkles.ui.geometry : Size;
import sparkles.ui_app.backend : Backend;
import sparkles.ui_app.host : FrameOps, HostState, isHost, modsOf, noDraw,
    noSetup, noShutdown, quitOnClose, RunConfig, withRealSize;
import sparkles.ui_tui.session : TerminalRequest, TerminalSession;

/**
The host an application sees on a terminal.

Borrows the session rather than owning it: the session restores the terminal on
scope exit, and a host that could outlive it would be able to paint into a
terminal already handed back.
*/
struct TuiHost
{
    mixin HostState;

    private TerminalSession* session;
    private Size size_;

    /// `true` when the event-horizon arm is driving (one ring wait);
    /// `false` on the blocking fallback (no ring available).
    bool asyncLoop;

    private void delegate(void delegate()) _spawnDaemon;
    private void delegate() _wake;

    /**
    Park a background fiber on the loop's own scope (`HST15`): a pty pump, a
    pipe-readiness watcher, a spawned child's drain. Daemons are reaped by
    the scope's exit — their parked operations cancelled in-ring — before
    the session restores the terminal.

    Returns `false` when no ring drives this run (the blocking fallback):
    the component keeps its polled path, which is the same code it needs for
    hosts without the errand at all.
    */
    bool spawnDaemon(void delegate() fiberBody) @system
    {
        if (_spawnDaemon is null)
            return false;
        _spawnDaemon(fiberBody);
        return true;
    }

    /// `HST15`: make the loop run another frame pass soon — callable from a
    /// daemon fiber, which is the point (the fiber saw readability; the loop
    /// does the draining). A no-op on the blocking arm, whose poll deadline
    /// is the only wake it has.
    void wake() @system
    {
        if (_wake !is null)
            _wake();
    }

    /// The surface, in cells.
    Size size() const @safe pure nothrow @nogc => size_;

    /// What the session declared for input: hover and one whole-cell
    /// pointer, and focus, paste and key-release events where it negotiated
    /// them. The declaration, not a narrowed preview of it: a release the
    /// terminal sends arrives whatever the preview shows.
    InputCapabilities capabilities() const @safe pure nothrow @nogc
        => declaredTarget.input;

    /// ditto
    Backend backend() const @safe pure nothrow @nogc => Backend.tui;

    /// A terminal has no frame clock; an application animating here drives
    /// itself with `requestFrame` and its own timing.
    float frameSeconds() const @safe pure nothrow @nogc => 0;

    /**
    The pointer shape, as OSC 22.

    Out-of-band, like everything below it: these address the terminal itself,
    not the cell surface, so the retained diff must never see them.

    A `final switch` over the enum rather than concatenation, so each sequence
    is a compile-time string and setting a shape allocates nothing — this is
    called once a frame by a host that composes shapes from hover state.

    Sent only where the target declares `pointerShape` — the terminal named
    itself as one known to draw it (D42) — so a terminal that would drop it
    is not handed a sequence a frame. A narrowed target (a profile preview)
    sends none either: what a preview shows is what that terminal would do.

    `@safe`: the one write to the terminal is trusted — a compile-time
    sequence, handed to the session this host borrows for its run.
    */
    void pointerShape(PointerShape s) @safe
    {
        if (!target.pointerShape)
            return;
        final switch (s)
        {
            static foreach (m; __traits(allMembers, PointerShape))
            {
                case __traits(getMember, PointerShape, m):
                    enum string seq = "\x1b]22;"
                        ~ cast(string) __traits(getMember, PointerShape, m) ~ "\x1b\\";
                    (() @trusted => session.writeOutOfBand(seq))();
                    return;
            }
        }
    }

    /**
    The system clipboard, as OSC 52 — the only portable in-band route a
    terminal has. Base64 by the protocol, not by choice.

    Sent whether or not the target declares `clipboard`: a terminal that
    keeps OSC 52 writes may not have named itself (Alacritty answers no
    `XTVERSION`), and one that does not keep them drops the sequence. The
    declaration says whether the copy is $(I known) to land — an application
    tells its user so ($(B hue): "sent — this terminal may not keep it").
    */
    void clipboard(scope const(char)[] text) @system
    {
        import std.base64 : Base64;
        import sparkles.base.buffer : SharedBuffer;

        SharedBuffer!(char, 512) buf;
        buf ~= "\x1b]52;c;";
        Base64.encode(cast(const(ubyte)[]) text, buf);
        buf ~= "\x07";
        session.writeOutOfBand(buf[]);
    }

    /// The window title, as OSC 2. A terminal emulator shows it as the tab or
    /// window name; one that does not simply ignores the sequence.
    void title(scope const(char)[] t) @system
    {
        import sparkles.base.buffer : SharedBuffer;

        SharedBuffer!(char, 256) buf;
        buf ~= "\x1b]2;";
        buf ~= t;
        buf ~= "\x07";
        session.writeOutOfBand(buf[]);
    }

    /// ditto
    void writeOutOfBand(scope const(char)[] seq) @system => session.writeOutOfBand(seq);

    /**
    Binds the image registry the grid resolves handles against (`IMG3`), so
    each image is drawn down `GLY9`'s cell ladder — a block raster at the
    target's `blocks` tier, else braille — instead of its alt text.

    Borrowed: the application owns the registry, and it must outlive the run.
    A host never given one paints `IMG4`'s placeholder for every image.
    */
    void images(const(ImageRegistry)* registry) @safe pure nothrow @nogc
    {
        imageRegistry = registry;
    }

    private const(ImageRegistry)* imageRegistry;

    /**
    Binds the effect registry this host's grid resolves ids against (`EFX9`).

    The terminal is the arm that HONOURS this — tier-0 is a per-cell colour
    transform and a cell grid can run it — which is the inversion `EFX24`
    predicts and the whole point of tiering by readable input.

    `pageFg` is what a `default`/`unset` cell foreground concretizes to before
    the transform sees it; an effect rewrites a colour the grid already holds,
    so unlike every other paint it has to ask what `default` means.
    */
    void effects(const(EffectRegistry)* registry, RgbColor pageFg) @system
    {
        effectContext = EffectContext(registry, pageFg);
    }

    private EffectContext effectContext;

    /// A terminal has no fullscreen of its own — the emulator owns that.
    bool fullscreenSupported() const @safe pure nothrow @nogc => false;
    /// ditto
    void toggleFullscreen() @safe pure nothrow @nogc {}

    /// A terminal has no font of its own either (`HST14`) — the emulator owns
    /// the glyphs. Accepted and dropped, like the window's out-of-band writes,
    /// so an application does not branch on the target.
    int fontSizePx() const @safe pure nothrow @nogc => 0;
    /// ditto
    void fontSize(int) @safe pure nothrow @nogc {}

    /// The cell grid, for an application still painting some chrome by hand.
    ref auto grid() @system => session.grid;

    /// The frame's OSC 8 URI table (see `TerminalSession.links`): an
    /// application that paints hyperlinked cells by hand sets it here, and the
    /// diff emits the hyperlinks around them.
    ref auto links() @system => session.links;

    /// The canvas over that grid (`HST3`) — the terminal counterpart of
    /// `GuiHost.canvas`, so a component that paints through `host.canvas` in
    /// its draw phase (`HST13`) instantiates on both arms instead of needing
    /// a per-target branch.
    auto canvas() @system
    {
        import sparkles.base.term_color : RgbColor;
        import sparkles.ui_tui.grid_canvas : GridCanvas;

        auto c = GridCanvas(&session.grid, RgbColor(0, 0, 0),
            capabilities: target);
        c.images = imageRegistry;
        return c;
    }
}

static assert(isHost!TuiHost);

/**
Runs `present`/`handle` on a terminal until the application quits or input ends.

`draw` is the post-display-list phase (`HST13`): called after the host's
operations painted into the grid and before the cell diff, so an application
painting cells of its own lands on top of the display list and still gets
diffed. A skipped frame skips it too.

An ungrabbed Ctrl+C calls `close`, whose default approves immediately. An
application may defer approval through the same callback as native closure.
Input loss still tears the loop down and runs `shutdown` without waiting for
a decision on a closed input channel.

Returns `false` when the terminal could not be put into raw mode, which is the
caller's cue to fall back rather than paint into nothing.
*/
bool runTui(alias present, alias handle, alias draw = noDraw,
    alias setup = noSetup, alias shutdown = noShutdown, alias close = quitOnClose)(in RunConfig cfg)
{
    import sparkles.ui.style : defaultTwoslashPalette;
    import sparkles.ui_tui.grid_canvas : paintGrid;
    import sparkles.ui.image : defaultCellPixels;
    import sparkles.base.term_color : RgbColor;

    auto session = TerminalSession.open(TerminalRequest(
        mouse: cfg.mouse, motion: cfg.motion, probe: cfg.probeTerminal, keyRelease: cfg.keyRelease,
        nerdFont: cfg.nerdFont));
    if (!session.active)
        return false;

    TuiHost host;
    host.session = &session;
    host.declareTarget(session.target);
    scope (exit) shutdown(host);
    // `HST19`. The size is the frame's to read (it re-queries every pass), so
    // seed it here too: a setup phase that saw a zero surface would lay out
    // against nothing, which is exactly what it exists to avoid.
    host.size_ = () {
        const sz = session.resizeToTerminal();
        return Size(sz.width, sz.height);
    }();
    setup(host);

    void frame()
    {
        const sz = session.resizeToTerminal();
        host.size_ = Size(sz.width, sz.height);
        host.beginFrameState();

        present(host);

        // `HST6`: a declined frame presents nothing and leaves the last one up.
        if (host.frameSkipped)
            return;

        const target = host.target;
        // A terminal that draws kitty or sixel images gets them as
        // placements beside the grid (`IMG5`), worked out at its real cell
        // size; any other gets them rastered into it.
        session.placements.length = 0;
        const px = session.cellPixels();
        paintGrid(session.grid, RgbColor(0, 0, 0), host.ops()[], caps: target,
            effects: host.effectContext, images: host.imageRegistry,
            placements: &session.placements,
            cellPixels: px.width > 0 && px.height > 0 ? px : defaultCellPixels);
        draw(host); // `HST13`: the application's own cells, before the diff
        // The grid holds RGB; the depth it goes out at is the target's — the
        // declared one, or a narrowed preview's (`CAP5`).
        session.colorDepth(target.colorDepth);
        session.present(host.textCursorAsk); // `HST20`: after the cells
    }

    frame(); // an application draws before anything happens to it

    // The event-horizon arm (its SPEC §15.3): fibers need UI-sized stacks.
    // The original reason was a `FrameOps` temporary costing a quarter of a
    // megabyte in a debug build — gone now that an operation is 64 bytes and
    // its text lives in an arena — but a frame still runs arbitrary
    // application paint code (widget arenas, layout passes), and the 64 KiB
    // I/O-sized default is not a UI budget. Virtual memory is lazily paged,
    // so 1 MiB × few fibers costs what it touches.
    import sparkles.event_horizon.sched : Sched, SchedOptions;

    SchedOptions schedOpts;
    schedOpts.stackSize = 1024 * 1024;
    schedOpts.maxFibers = 64;

    Sched sched;
    if (!Sched.create(sched, schedOpts).hasError)
    {
        scope (exit) sched.destroy();
        host.asyncLoop = true;

        import core.time : msecs;

        import sparkles.event_horizon.errors : IoError;
        import sparkles.event_horizon.scope_ : withDeadline, withScope;
        import sparkles.ui_app.event_source : EventChannel, pumpTerminalInput;

        // Block SIGWINCH into a signalfd BEFORE any ring wait: resize must
        // be an event, never an EINTR side effect. Linux-only (signalfd);
        // the kqueue platforms apply a resize on the next event until their
        // EVFILT_SIGNAL lowering lands (event-horizon O26's sibling).
        version (linux)
        {
            import sparkles.event_horizon.signals : SignalFd;
            import sparkles.ui_app.event_source : pumpResizeSignals;

            enum int SIGWINCH = 28; // absent from druntime's posix.signal
            SignalFd winch;
            const winchOk = !SignalFd.create(winch, [SIGWINCH]).hasError;
        }

        EventChannel events;
        import core.time : MonoTime;
        import sparkles.base.sync : AutoResetEvent, WaitStatus;

        AutoResetEvent signalled; // outlives the fiber that waits for it
        auto signalledP = (() @trusted => &signalled)();
        // What arrived during the capability probe goes to the pump first.
        auto typedAhead = session.takeTypedAhead();
        // `cfg` is a scope parameter — closures must not capture it (a
        // captured parameter slot, not the referent); everything the
        // fibers touch below is a plain local of this frame, which
        // provably outlives them (sched.run blocks here).
        const idleTimeoutMs = cfg.idleTimeoutMs;

        sched.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawnDaemon(() { pumpTerminalInput(sched, events, 0, typedAhead); });
                version (linux)
                    if (winchOk)
                        sc.spawnDaemon(() { pumpResizeSignals(sched, events, winch); });

                // The `HST15` errands, live for this run: application
                // daemons ride the same scope as the pumps, and a wake is a
                // no-op event into the same channel the loop parks on.
                // `sc` is a `ref` parameter — closures capture the slot,
                // never the referent, so its address goes through a local.
                auto scP = (() @trusted => &sc)();
                host._spawnDaemon = (void delegate() b) { scP.spawnDaemon(b); };
                host._wake = () { cast(void) events.tryPut(Event(NoEvent())); };
                // Another thread's signal (`HST23`) comes through a fiber, since
                // the channel belongs to this thread.
                auto signal = host.wakeSignal;
                sc.spawnDaemon(() {
                    while (signalledP.waitUntil(MonoTime.max, true) == WaitStatus.ok)
                        host._wake();
                });
                signal.attach(() nothrow @nogc { signalledP.set(); });
                scope (exit)
                {
                    signal.detach();
                    host._spawnDaemon = null;
                    host._wake = null;
                }

                while (!host.quitRequested)
                {
                    // The park deadline: the application's per-frame ask
                    // (`HST16`) against the caller's fixed idle interval —
                    // whichever is sooner; `Duration.max` blocks on input
                    // alone.
                    import core.time : Duration;

                    Duration deadline = host.wakeAsk;
                    if (idleTimeoutMs >= 0 && idleTimeoutMs.msecs < deadline)
                        deadline = idleTimeoutMs.msecs;

                    Event e;
                    bool haveEvent = true;
                    if (host.frameRequested)
                    {
                        // An animation frame: do not block; drain one event
                        // if one is already queued.
                        haveEvent = events.tryTake(e);
                    }
                    else if (deadline != Duration.max)
                    {
                        // Out-variable shape: the deadline body must not
                        // return an Expected (the scope would double-wrap).
                        Event taken;
                        bool gotOne;
                        auto o = withDeadline!((ref _) {
                            auto t = events.take(sched);
                            if (!t.hasError)
                            {
                                taken = t.value;
                                gotOne = true;
                            }
                        })(sched, deadline);
                        if (o.hasError)
                        {
                            if (!o.error.isTimeout)
                                return; // teardown
                            haveEvent = false; // idle turn: re-present only
                        }
                        else if (gotOne)
                            e = taken;
                        else
                            return; // channel closed: input ended
                    }
                    else
                    {
                        auto taken = events.take(sched);
                        if (taken.hasError)
                            return; // channel closed / teardown
                        e = taken.value;
                    }

                    if (haveEvent)
                    {
                        if (e.isEndOfInput)
                            return;
                        // A `NoEvent` is a wake (`HST15`), not input: the
                        // frame pass below does the work, and `handle`
                        // never sees it.
                        if (!e.isNoEvent)
                        {
                            // `HST7`: the size the application reads is
                            // the one the host has. `HST17`: a tty has no
                            // modifier poll, so the stream is the level.
                            host.noteModifiers(modsOf(e, host.modifiers));
                            if (interrupts(e, host.keyboardGrabbed))
                                close(host);
                            else
                                handle(host, withRealSize(e, host.size));
                        }
                    }
                    frame();
                }
            }, IoError)(sched);
            // Scope exit reaps the daemon pumps: their parked reads are
            // cancelled in-ring before the session restores the terminal.
        });
        return true;
    }

    // The blocking fallback arm: same protocol over session reads.
    while (!host.quitRequested)
    {
        // Block unless the application asked for another frame, or the caller
        // wants a turn on an interval, or the application asked for a timed
        // wake this frame (`HST16`) — a terminal has no clock of its own, so
        // "wait for something to happen" is the whole scheduling policy.
        import core.time : Duration;

        int timeout = cfg.idleTimeoutMs;
        const ask = host.wakeAsk;
        if (ask != Duration.max)
        {
            const askMs = cast(int) ask.total!"msecs";
            if (timeout < 0 || askMs < timeout)
                timeout = askMs;
        }
        if (host.frameRequested)
            timeout = 0;
        auto e = session.next(timeout);

        if (e.isEndOfInput)
            break;

        // `HST7`: the size an application reads is the one the host has.
        // `HST17`: a tty has no modifier poll, so the stream is the level.
        host.noteModifiers(modsOf(e, host.modifiers));
        if (interrupts(e, host.keyboardGrabbed))
            close(host);
        else
            handle(host, withRealSize(e, host.size));
        frame();
    }
    return true;
}

/**
Whether `e` is the interrupt the host answers itself (design-system `KBD3`):
`Ctrl-C`, which raw mode delivers as a key rather than a signal, requests closure — unless
the application holds the keyboard for an embedded shell
(`HostState.grabKeyboard`), which must receive it. No application binds it.
*/
bool interrupts(in Event e, bool grabbed) @safe
{
    import sparkles.input : KeyAction, KeyEvent, match;

    if (grabbed)
        return false;
    return e.match!(
        (in KeyEvent k) => k.action != KeyAction.release && k.mods.ctrl
            && (k.ch == 'c' || k.unshifted == 'c'),
        (_) => false);
}

@("ui_app.tui_loop.ctrlCInterruptsUnlessGrabbed")
@safe unittest
{
    import sparkles.input : charEvent, Mods;

    const ctrlC = charEvent('c', Mods(ctrl: true));
    assert(interrupts(ctrlC, false));
    assert(!interrupts(charEvent('c'), false), "a plain c is a key");
    assert(!interrupts(ctrlC, true), "an embedded shell receives it");
    TuiHost h;
    h.grabKeyboard(true);
    assert(h.keyboardGrabbed);
}

/// A component composes its pointer shape in `@safe` code and writes it here
/// without trusting anything itself (`INP29`, `HST8`): the host's one write
/// is the trusted call, and a target that cannot draw the shape is sent none.
@("ui_app.tui_loop.pointerShapeIsSafe")
@safe unittest
{
    import sparkles.ui.tokens : capabilitiesOf, Profile;

    TuiHost bare;
    bare.narrowTarget(capabilitiesOf(Profile.enhanced));
    bare.pointerShape(PointerShape.text);
}

// A template arm is only analysed where it is instantiated, so a broken one
// costs nothing until an application tries to use it — and this package has no
// application. Instantiating it here, without running it, is what makes the
// terminal loop compile-checked by `dub test :ui-app` at all.
@("ui_app.tui_loop.instantiates")
@system
unittest
{
    // the terminal arm must compile against the host contract — compiled for real, never called, so a failure is the
    // compiler's own diagnostic rather than a gagged `__traits(compiles)`.
    static void typeCheck4()
    {
        RunConfig cfg;
        runTui!((ref TuiHost h) { h.ops() ~= DrawOp.init; },
                (ref TuiHost h, in Event e) { h.quit(); })(cfg);
    }

    // The errands, likewise: each is a separate template instantiation the
    // frame loop never reaches.
    // Compiled for real, never called, so a failure is the
    // compiler's own diagnostic rather than a gagged `__traits(compiles)`.
    static void typeCheck5(ref TuiHost h)
    {
        h.pointerShape(PointerShape.grab);
        h.clipboard("copied");
        h.title("a title");
        h.writeOutOfBand("\x1b[0m");
        h.toggleFullscreen();
        h.fontSize(h.fontSizePx + 2);
    }

    // The optional `HST15` errands are present on this host, and refused
    // (false) outside a live async arm — the blocking-fallback answer.
    import sparkles.ui_app.host : canSpawnDaemon, canWake;

    static assert(canSpawnDaemon!TuiHost && canWake!TuiHost);
    TuiHost bare;
    assert(!bare.spawnDaemon(delegate void() {}),
        "no ring drives a bare host — the component keeps its polled path");
    bare.wake(); // and a wake asks nothing

    // A target with no pointer shape is sent no OSC 22: narrowed to
    // `enhanced`, the bare host — which has no terminal to write to —
    // returns before it would write.
    import sparkles.ui.tokens : capabilitiesOf, Profile;

    bare.narrowTarget(capabilitiesOf(Profile.enhanced));
    assert(!bare.target.pointerShape);
    bare.pointerShape(PointerShape.grab);
}
