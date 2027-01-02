/**
Backend-agnostic WSI behavior checks.

Every property here is written once against the value-level WSI contract —
ordered sequences, ready metrics, typed handles, resize reporting, close
requests, generation-safe destruction, single-wait progress, and physical
keyboard delivery — and every backend must pass the same assertions. A
platform driver supplies the backend, the loop, and a `Hooks` value; Design by
Introspection over the hooks decides which optional properties run, so a
backend that cannot trigger a behavior out-of-band skips that check instead of
weakening it.

Hooks:
$(LIST
    * `void step(Duration timeout)` — advance the backend's single integrated
        or hosted Event Horizon wait once. Native drivers provide it; a pure
        model backend (the recording fake) omits it, which skips the
        environmental properties (wrong-thread rejection, expose/frame
        opportunities, timer/waker progress) and requires every remaining
        event to be observable synchronously.
)

Optional hooks (checked by presence):
$(LIST
    * `void requestResize(uint width, uint height)` — out-of-band resize; the
        property then requires a `SurfaceMetricsChangedEvent` for that size, or
        any changed size when the hook cannot promise exact dimensions
        (`enum resizeExact = false`).
    * `void requestClose()` — native close request; requires
        `CloseRequestedEvent`.
    * `void injectChord()` plus `enum uint chordShiftCode` and
        `enum uint chordKeyCode` — a left-shift-chorded key press/release. The
        property requires the shift press with `KeyLocation.left`, the chorded
        press, and the release; `enum chordModifierObserved = false` relaxes the
        modifier assertion where the injection path cannot populate real
        modifier state (Wine `SendMessage`), and `chordDeadline` extends the
        wait where injection is external to the process. An
        `enum dchar chordKeyCharacter` additionally requires the chorded key
        to carry that layout-derived unshifted `LogicalKey` character. An
        `enum string chordTypedText` requires the chord to type that text, a
        `TextCommittedEvent` (shift+a types `"A"`): a key no input method
        consumed types what the layout gives it, on every platform.
    * `void holdKey()` / `void releaseHold()` plus `enum uint holdKeyCode`
        — press a repeating key and hold it. The property requires a
        `KeyAction.repeat` for that physical key between its press and its
        release (the release is injected only after a repeat arrived).
        Shares the chord's `chordEnabled` runtime gate and `chordDeadline`.
    * `void injectImeCommit()` plus `enum string imeCommittedText` — press
        the platform IME channel's commit key; the property requires a
        `TextCommittedEvent` carrying exactly that text. Gated at runtime
        by `imeEnabled` (lanes must provide an input method) and paced by
        `chordDeadline`.
    * `void enterModalPhase()` / `void exitModalPhase()` — start a native
        modal phase (Win32 move/size loop, AppKit modal session) and end it.
        The property arms an Event Horizon timer first and requires its
        completion to fire during the phase; the completion callback is
        what calls `exitModalPhase` (which must be `nothrow @nogc`), so a
        starved loop cannot pass. `enterModalPhase` blocks until then.
    * `void injectMotionOutside()` — move the pointer to two distinct
        points beyond the window's border with no button held, and never
        position it inside first: without a grab no motion then reaches the
        window, which is what makes both properties discriminating. With
        explicit capture on, the property requires motion reported with
        outside coordinates; with confinement on, it requires the motion to
        report from inside the bounds (the clamped landing points differ,
        so the pointer moves). `void injectRelativeMotion()` — move the
        pointer inside the window; in relative mode the property requires a
        `RelativePointerEvent` with a non-zero delta. All three share the
        pointer runtime gate; a backend answering typed `unsupported` passes
        the property honestly.
    * `void onWindowReady(WindowId id)` — post-ready driver setup (e.g.
        mapping a buffer so a compositor will grant keyboard focus); the
        two-argument form also receives the ready metrics, so the buffer
        can match a compositor-imposed size.
    * `hooks.expectedScale` (a runtime `double`; `0` skips) — the
        environment's known scale factor: metrics must reach it with
        `physical == logical × scale`, waiting past ready because a
        compositor reports scale only once the surface maps.
    * `void checkCursorApplied(PointerShape shape)` — platform-observable
        confirmation that a successful `setCursor` took effect (the cursor
        property itself runs whenever the backend has `setCursor`).
    * `void injectDragOutside()` — a left press inside the window followed
        by motion and release beyond its bounds; the property requires the
        release to arrive with outside coordinates rather than being
        dropped at the border. Shares the pointer runtime gate.
    * `enum expectFocusEvent = true` — the chord property additionally
        requires a `FocusChangedEvent(true)` before the keys.
    * `void checkHandles(in NativeHandles handles)` — backend-specific handle
        validation beyond "the query succeeds".
    * `void injectClick()` — a left-button press/release at the pointer
        position the driver controls; `enum clickPosition` (a
        `PhysicalPosition`) additionally pins the press position, and
        `enum expectPointerMotion = true` requires an enter or motion event
        first. `void injectScroll()` — a downward wheel step; the property
        requires a `ScrollEvent` with positive vertical movement and a
        declared source. Both share the chord's `pointerEnabled`-style
        runtime gate (`chordEnabled` gates keys, `pointerEnabled` gates
        clicks and scrolls) and `chordDeadline`.
)
*/
module sparkles.wsi.conformance;

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;

import sparkles.event_horizon.loop : DefaultLoop;
import sparkles.event_horizon.op : Completion;
import sparkles.input.events : KeyAction, PointerButton;
import sparkles.input.pointer : PointerShape;
import sparkles.wsi.connection : ConnectionId, requiresBorrow;
import sparkles.wsi.events;
import sparkles.wsi.types;

private void timerComplete(void* context, ref Completion completion)
    nothrow @nogc
{
    *cast(bool*) context = completion.res == 0;
}

/// What one conformance run exercised.
struct ConformanceOutcome
{
    uint checked;
    uint skipped;
    /// The frame the backend reported (`F13`), if it reported one.
    bool stateReported;
    WindowState state; /// ditto
}

/// Everything the shared drain observes about the window under test.
private struct Observed
{
    ulong lastSequence;
    bool ready;
    SurfaceMetrics readyMetrics;
    bool exposed;
    bool frameReady;
    bool metricsChanged;
    SurfaceMetrics lastMetrics;
    bool focusGained;
    bool closeRequested;
    bool destroyed;
    bool shiftLeftPress;
    bool chordedPress;
    bool chordedPressAnyMods;
    bool chordReleased;
    bool chordTyped;
    bool heldPress;
    bool heldRepeat;
    bool heldRelease;
    bool imeCommitted;
    bool pointerEntered;
    bool pointerMoved;
    bool leftPressed;
    PhysicalPosition pressPosition;
    bool leftReleased;
    bool scrolledDown;
    ScrollSource scrollSource;
    bool dragPressed;
    bool outsideRelease;
    bool relativeMotion;
    bool motionInside;
    bool motionOutside;
    bool stateReported;
    bool stateBeforeReady;
    WindowState state;
}

/**
Drives `wsi` through the shared behavior properties.

The window is created, exercised, and destroyed inside this call. Assertion
failures name the property that broke; the returned outcome counts which
optional properties ran.
*/
ConformanceOutcome checkWsiConformance(Backend, Hooks)(ref Backend wsi,
    ref DefaultLoop loop, ref Hooks hooks, string backendName)
{
    ConformanceOutcome outcome;
    Observed seen;

    void drainAll()
    {
        // Property: sequences are strictly increasing across every event the
        // backend ever queues, whatever the check currently running.
        auto drained = wsi.drain((WindowEvent event) {
            assert(event.sequence > seen.lastSequence,
                "event sequence did not increase");
            seen.lastSequence = event.sequence;
            event.payload.match!(
                (in ReadyEvent value) {
                    seen.ready = true;
                    seen.readyMetrics = value.metrics;
                    seen.lastMetrics = value.metrics;
                },
                (in SurfaceMetricsChangedEvent value) {
                    seen.metricsChanged = true;
                    seen.lastMetrics = value.metrics;
                },
                (in WindowStateChangedEvent value) {
                    if (!seen.stateReported)
                        seen.stateBeforeReady = !seen.ready;
                    seen.stateReported = true;
                    seen.state = value.state;
                },
                (in ExposedEvent _) { seen.exposed = true; },
                (in FrameReadyEvent _) { seen.frameReady = true; },
                (in FocusChangedEvent value) {
                    seen.focusGained |= value.focused;
                },
                (in CloseRequestedEvent _) { seen.closeRequested = true; },
                (in DestroyedEvent _) { seen.destroyed = true; },
                (in KeyboardEvent value) { observeKey(hooks, seen, value); },
                (in TextCommittedEvent value) {
                    observeCommit(wsi, hooks, seen, value);
                },
                (in PointerEvent value) { observePointer(seen, value); },
                (in RelativePointerEvent value) {
                    seen.relativeMotion |= value.dx != 0 || value.dy != 0;
                },
                (in ScrollEvent value) {
                    if (value.discreteY > 0 || value.dy > 0)
                    {
                        seen.scrolledDown = true;
                        seen.scrollSource = value.source;
                    }
                },
                (_) {});
        });
        assert(!drained.hasError, "draining the event queue failed");
    }

    enum hasStep = is(typeof(hooks.step(Duration.init)));

    void driveUntil(scope bool delegate() satisfied, string what,
        Duration limit = 5.seconds)
    {
        const deadline = MonoTime.currTime + limit;
        drainAll();
        while (!satisfied())
        {
            static if (hasStep)
            {
                assert(MonoTime.currTime < deadline, what);
                hooks.step(2.seconds);
                drainAll();
            }
            else
                assert(false, what);
        }
    }

    // Property: a backend names its connection before it has any window, and
    // the handles of its windows name the same one.
    static if (namesItsConnection!Backend)
    {
        const connection = checkConnectionValue(wsi);
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: creation reaches ready with the requested logical size and a
    // positive physical size.
    WindowConfig config;
    assert(config.title.assign(backendName));
    config.logicalSize = LogicalSize(480, 320);
    const id = wsi.createWindow(config).value;
    ++outcome.checked;
    driveUntil(() => seen.ready, "no ReadyEvent after createWindow");
    // A compositor that owns the initial size (a kiosk shell) reports its
    // own dimensions; `readySizeExact = false` keeps the positive-size
    // requirement while dropping the equality.
    bool readySizeExact = true;
    static if (is(typeof(hooks.readySizeExact)))
        readySizeExact = hooks.readySizeExact;
    if (readySizeExact)
        assert(seen.readyMetrics.logicalSize == config.logicalSize,
            "ready metrics do not match the requested logical size");
    assert(seen.readyMetrics.physicalSize.width > 0
        && seen.readyMetrics.physicalSize.height > 0,
        "ready physical size is empty");
    ++outcome.checked;

    // Property: a backend that reports the frame (`F13`) reports it before
    // ready, so an application insetting its content for a title bar lays
    // out once, against the metrics that follow.
    if (seen.stateReported)
    {
        assert(seen.stateBeforeReady, "the window state arrived after ReadyEvent");
        outcome.stateReported = true;
        outcome.state = seen.state;
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: a client frame's extents (`F13`) grow the surface by the
    // margin on every side, reported as one metrics change with the margin,
    // and taking them back returns the surface to the window's size.
    static if (is(typeof(wsi.setFrameExtents(id, FrameExtents.init))))
    {
        if (seen.stateReported && seen.state.decorations == DecorationMode.client
            && !seen.state.has(ToplevelState.maximized)
            && !seen.state.has(ToplevelState.fullscreen))
        {
            const window = seen.lastMetrics.logicalSize;
            const scale = seen.lastMetrics.scale.value;
            assert(!wsi.setFrameExtents(id, FrameExtents(margin: 20, resize: 12, radius: 15))
                .hasError, "setFrameExtents failed");
            driveUntil(() => seen.lastMetrics.frameMargin.left > 0,
                "frame extents did not change the metrics");
            assert(seen.lastMetrics.logicalSize
                == LogicalSize(window.width + 40, window.height + 40),
                "the surface is not the window and its margin");
            assert(seen.lastMetrics.frameMargin.top == cast(uint)(20 * scale)
                && seen.lastMetrics.frameMargin.right == seen.lastMetrics.frameMargin.top,
                "the margin is not reported on every side");
            assert(!wsi.setFrameExtents(id, FrameExtents.init).hasError);
            driveUntil(() => seen.lastMetrics.frameMargin.left == 0,
                "taking the extents back did not change the metrics");
            assert(seen.lastMetrics.logicalSize == window);
            assert(wsi.setFrameExtents(id, FrameExtents(margin: 4, resize: 12)).hasError,
                "a resize border wider than its margin is refused");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }

    static if (is(typeof(hooks.onWindowReady(id, SurfaceMetrics.init))))
        hooks.onWindowReady(id, seen.readyMetrics);
    else static if (is(typeof(hooks.onWindowReady(id))))
        hooks.onWindowReady(id);

    // Property: after ready every backend eventually offers an expose and a
    // frame opportunity — a window that can never be painted is not ready.
    static if (hasStep)
    {
        driveUntil(() => seen.exposed && seen.frameReady,
            "no expose/frame opportunity after ready");
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: the environment's declared scale becomes one atomic metrics
    // observation — the scale factor matches and the physical size is the
    // logical size times it. The scale may arrive only after the surface
    // maps (Wayland output enter), so this waits rather than reads.
    static if (is(typeof(hooks.expectedScale)))
    {
        if (hooks.expectedScale > 0)
        {
            const wantScale = hooks.expectedScale;
            bool scaleReached()
            {
                const metrics = seen.lastMetrics;
                return metrics.scale.value == wantScale
                    && metrics.physicalSize.width
                        == cast(int)(metrics.logicalSize.width * wantScale)
                    && metrics.physicalSize.height
                        == cast(int)(metrics.logicalSize.height * wantScale);
            }

            driveUntil(&scaleReached,
                "metrics never reached the environment's scale");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: the owner-thread rule rejects any other thread with a typed
    // wrongThread error, never a crash or a silent success. The closure
    // captures are heap-allocated and the join orders the write.
    static if (hasStep)
    {
        WsiErrorKind fromOtherThread;
        auto wsiPointer = &wsi;
        auto probe = new Thread({
            auto queried = wsiPointer.nativeHandles(id);
            if (queried.hasError)
                fromOtherThread = queried.error.kind;
        });
        probe.start();
        probe.join();
        assert(fromOtherThread == WsiErrorKind.wrongThread,
            "a non-owner thread was not rejected with wrongThread");
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: typed native handles are queryable while the window lives —
    // or explicitly `unsupported`, never garbage. A driver that supplies
    // `checkHandles` promises real handles and validates their backend.
    static if (is(typeof(hooks.checkHandles(NativeHandles.init))))
    {
        hooks.checkHandles(wsi.nativeHandles(id).value);
        ++outcome.checked;
    }
    else
    {
        auto handles = wsi.nativeHandles(id);
        assert(!handles.hasError
            || handles.error.kind == WsiErrorKind.unsupported,
            "handle query failed with something other than unsupported");
        ++outcome.checked;
    }

    static if (namesItsConnection!Backend)
        assert(wsi.nativeHandles(id).value.connection == connection,
            "a window's handles name another connection than its backend does");

    // Property: an out-of-band resize is reported as an ordered
    // SurfaceMetricsChangedEvent, never silently absorbed.
    static if (is(typeof(hooks.requestResize(0, 0))))
    {
        bool runResize = true;
        static if (is(typeof(hooks.resizeEnabled)))
            runResize = hooks.resizeEnabled;
        if (runResize)
        {
            const before = seen.lastMetrics;
            seen.metricsChanged = false;
            hooks.requestResize(640, 480);
            static if (is(typeof(Hooks.resizeExact)) && !Hooks.resizeExact)
                driveUntil(() => seen.metricsChanged
                    && seen.lastMetrics != before,
                    "no metrics change after the resize request");
            else
                driveUntil(() => seen.metricsChanged
                    && seen.lastMetrics.physicalSize == PhysicalSize(640, 480),
                    "no metrics change to the requested size");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: a shift-chorded key press arrives in order with physical
    // identity, left-hand location, chord modifier state, and its release.
    static if (is(typeof(hooks.injectChord())))
    {
        // `chordEnabled` is a runtime gate for drivers whose injection is
        // external to the process and only present in some lanes.
        bool runChord = true;
        static if (is(typeof(hooks.chordEnabled)))
            runChord = hooks.chordEnabled;
        if (runChord)
        {
            static if (is(typeof(Hooks.chordDeadline)))
                const chordLimit = Hooks.chordDeadline;
            else
                const chordLimit = 5.seconds;
            hooks.injectChord();
            driveUntil(() => seen.shiftLeftPress && seen.chordedPress
                && seen.chordReleased,
                "the injected key chord never arrived", chordLimit);
            static if (is(typeof(Hooks.chordTypedText)))
                driveUntil(() => seen.chordTyped,
                    "the chord never typed its text", chordLimit);
            static if (is(typeof(Hooks.expectFocusEvent))
                && Hooks.expectFocusEvent)
                assert(seen.focusGained, "keyboard focus was never reported");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: a held repeating key auto-repeats — between its press and
    // its release the backend delivers KeyAction.repeat for the same
    // physical key. X11 surfaces the server's detectable auto-repeat,
    // Win32 the system repeat bit, AppKit isARepeat; Wayland synthesizes
    // repeats client-side from the compositor's repeat_info schedule.
    static if (is(typeof(hooks.holdKey())) && is(typeof(hooks.releaseHold())))
    {
        bool runHold = true;
        static if (is(typeof(hooks.chordEnabled)))
            runHold = hooks.chordEnabled;
        if (runHold)
        {
            static if (is(typeof(Hooks.chordDeadline)))
                const holdLimit = Hooks.chordDeadline;
            else
                const holdLimit = 5.seconds;
            // The chord property may already have exercised this key; the
            // hold lifecycle starts fresh at its own injection.
            seen.heldPress = false;
            seen.heldRepeat = false;
            seen.heldRelease = false;
            hooks.holdKey();
            driveUntil(() => seen.heldPress && seen.heldRepeat,
                "the held key never auto-repeated", holdLimit);
            assert(!seen.heldRelease,
                "the held key released before any repeat");
            hooks.releaseHold();
            driveUntil(() => seen.heldRelease,
                "the held key's release never arrived", holdLimit);
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: a key routed through the platform IME channel arrives as
    // the input method's committed text — a TextCommittedEvent carrying
    // the declared string — because the IME consumed the key instead of
    // the window seeing a bare key press.
    static if (is(typeof(hooks.injectImeCommit()))
        && is(typeof(Hooks.imeCommittedText)))
    {
        bool runIme = true;
        static if (is(typeof(hooks.imeEnabled)))
            runIme = hooks.imeEnabled;
        if (runIme)
        {
            static if (is(typeof(Hooks.chordDeadline)))
                const imeLimit = Hooks.chordDeadline;
            else
                const imeLimit = 5.seconds;
            hooks.injectImeCommit();
            driveUntil(() => seen.imeCommitted,
                "the IME never committed the expected text", imeLimit);
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: Event Horizon keeps making progress while the backend sits
    // inside a native modal phase (a move/size loop, a modal session): a
    // timer armed before the phase must fire during it — and its completion
    // is what asks the driver to end the phase, so a starved loop cannot
    // pass by accident.
    static if (is(typeof(hooks.enterModalPhase()))
        && is(typeof(hooks.exitModalPhase())))
    {
        static struct ModalProbe
        {
            bool fired;
            Hooks* hooks;
        }

        static void onModalTimer(void* context, ref Completion done)
            nothrow @nogc
        {
            auto probe = cast(ModalProbe*) context;
            if (done.res != 0)
                return;
            probe.fired = true;
            probe.hooks.exitModalPhase();
        }

        ModalProbe modalProbe;
        modalProbe.hooks = &hooks;
        auto armed = loop.submitAfter(150.msecs, &onModalTimer,
            &modalProbe);
        assert(!armed.hasError, "arming the modal-phase timer failed");
        // One explicit hosted step between arming and the phase — the shape
        // a real app has, whose loop was waiting before the user started a
        // drag. The wait is where the host learns which loop drives it
        // (`noteHostLoop`) and where a change-list backend (kqueue) hands
        // the armed timer to the kernel; a backend whose earlier properties
        // were all satisfied synchronously has done neither yet.
        static if (hasStep)
            hooks.step(Duration.zero);
        hooks.enterModalPhase();
        // enterModalPhase blocks for the phase's whole duration, and only
        // the timer's completion ends it — so returning without the flag
        // means no modal loop ever ran (or it ended by itself), which
        // would make this property vacuous.
        assert(modalProbe.fired,
            "the native modal phase ended without the timer's completion");
        drainAll();
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: an injected left click arrives in order — optionally after
    // an enter/motion event — as a press at the declared position and its
    // release, never a release first.
    static if (is(typeof(hooks.injectClick())))
    {
        bool runClick = true;
        static if (is(typeof(hooks.pointerEnabled)))
            runClick = hooks.pointerEnabled;
        if (runClick)
        {
            static if (is(typeof(Hooks.chordDeadline)))
                const clickLimit = Hooks.chordDeadline;
            else
                const clickLimit = 5.seconds;
            hooks.injectClick();
            driveUntil(() => seen.leftPressed && seen.leftReleased,
                "the injected click never arrived", clickLimit);
            static if (is(typeof(Hooks.clickPosition)))
                assert(seen.pressPosition == Hooks.clickPosition,
                    "the press landed at the wrong position");
            static if (is(typeof(Hooks.expectPointerMotion))
                && Hooks.expectPointerMotion)
                assert(seen.pointerEntered || seen.pointerMoved,
                    "no pointer enter/motion before the click");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: an injected downward wheel step arrives as a ScrollEvent
    // with positive vertical movement and a declared source.
    static if (is(typeof(hooks.injectScroll())))
    {
        bool runScroll = true;
        static if (is(typeof(hooks.pointerEnabled)))
            runScroll = hooks.pointerEnabled;
        if (runScroll)
        {
            static if (is(typeof(Hooks.chordDeadline)))
                const scrollLimit = Hooks.chordDeadline;
            else
                const scrollLimit = 5.seconds;
            hooks.injectScroll();
            driveUntil(() => seen.scrolledDown,
                "the injected scroll never arrived", scrollLimit);
            assert(seen.scrollSource != ScrollSource.unknown,
                "the scroll arrived without a source");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: a drag that leaves the window keeps reporting — the press
    // lands inside, and its release still arrives with coordinates outside
    // the window bounds instead of being silently dropped at the border.
    static if (is(typeof(hooks.injectDragOutside())))
    {
        bool runDrag = true;
        static if (is(typeof(hooks.pointerEnabled)))
            runDrag = hooks.pointerEnabled;
        if (runDrag)
        {
            seen.dragPressed = false;
            seen.outsideRelease = false;
            hooks.injectDragOutside();
            driveUntil(() => seen.outsideRelease,
                "the outside release never arrived");
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: explicit capture routes pointer motion to the window even
    // when the pointer is outside its content, with no button held — the
    // distinct-capability half of F10 that implicit drag capture does not
    // cover. Backends without explicit capture report typed unsupported.
    static if (is(typeof(wsi.setPointerCapture(WindowId.init,
            PointerCaptureMode.init)))
        && is(typeof(hooks.injectMotionOutside())))
    {
        bool runCapture = true;
        static if (is(typeof(hooks.pointerEnabled)))
            runCapture = hooks.pointerEnabled;
        if (runCapture)
        {
            auto captured = wsi.setPointerCapture(id, PointerCaptureMode.capture);
            assert(!captured.hasError
                || captured.error.kind == WsiErrorKind.unsupported,
                "setPointerCapture(capture) failed with something other than typed unsupported");
            if (!captured.hasError)
            {
                seen.motionOutside = false;
                hooks.injectMotionOutside();
                driveUntil(() => seen.motionOutside,
                    "captured pointer motion outside the window never arrived");
                assert(!wsi.setPointerCapture(id, PointerCaptureMode.none)
                    .hasError, "releasing explicit capture failed");
            }
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: confinement keeps the pointer inside the content area — a
    // move aimed beyond the border still reports from inside the bounds.
    // Without confinement the same moves reach no window of ours at all,
    // so the drive times out rather than passing vacuously.
    static if (is(typeof(wsi.setPointerCapture(WindowId.init,
            PointerCaptureMode.init)))
        && is(typeof(hooks.injectMotionOutside())))
    {
        bool runConfine = true;
        static if (is(typeof(hooks.pointerEnabled)))
            runConfine = hooks.pointerEnabled;
        if (runConfine)
        {
            auto confined = wsi.setPointerCapture(id, PointerCaptureMode.confine);
            assert(!confined.hasError
                || confined.error.kind == WsiErrorKind.unsupported,
                "setPointerCapture(confine) failed with something other than typed unsupported");
            if (!confined.hasError)
            {
                seen.motionInside = false;
                seen.motionOutside = false;
                hooks.injectMotionOutside();
                driveUntil(() => seen.motionInside || seen.motionOutside,
                    "no motion arrived while confined");
                assert(!seen.motionOutside,
                    "a confined pointer reported motion outside the window");
                assert(!wsi.setPointerCapture(id, PointerCaptureMode.none)
                    .hasError, "releasing confinement failed");
            }
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: relative mode delivers RelativePointerEvent deltas for
    // motion — the raw-motion capability, distinct from capture.
    static if (is(typeof(wsi.setRelativePointer(WindowId.init, true)))
        && is(typeof(hooks.injectRelativeMotion())))
    {
        bool runRelative = true;
        static if (is(typeof(hooks.pointerEnabled)))
            runRelative = hooks.pointerEnabled;
        if (runRelative)
        {
            auto relative = wsi.setRelativePointer(id, true);
            assert(!relative.hasError
                || relative.error.kind == WsiErrorKind.unsupported,
                "setRelativePointer failed with something other than typed unsupported");
            if (!relative.hasError)
            {
                seen.relativeMotion = false;
                hooks.injectRelativeMotion();
                driveUntil(() => seen.relativeMotion,
                    "no relative pointer motion arrived in relative mode");
                assert(!wsi.setRelativePointer(id, false).hasError,
                    "leaving relative mode failed");
            }
            ++outcome.checked;
        }
        else
            ++outcome.skipped;
    }
    else
        ++outcome.skipped;

    // Property: a standard cursor shape applies through the shared
    // PointerShape or fails with a typed unsupported — never silently —
    // and cursor visibility round-trips where the backend has it.
    static if (is(typeof(wsi.setCursor(WindowId.init, PointerShape.init))))
    {
        auto shaped = wsi.setCursor(id, PointerShape.text);
        assert(!shaped.hasError
            || shaped.error.kind == WsiErrorKind.unsupported,
            "setCursor failed with something other than typed unsupported");
        static if (is(typeof(hooks.checkCursorApplied(PointerShape.init))))
            if (!shaped.hasError)
                hooks.checkCursorApplied(PointerShape.text);
        static if (is(typeof(wsi.setCursorVisible(WindowId.init, true))))
        {
            assert(!wsi.setCursorVisible(id, false).hasError,
                "hiding the cursor failed");
            assert(!wsi.setCursorVisible(id, true).hasError,
                "showing the cursor failed");
        }
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: Event Horizon work still progresses through the backend's
    // single wait — a timer and a foreign-thread waker both land. The timer
    // callback runs on the owner thread inside step(), so no sharing.
    static if (hasStep)
    {
        bool timerFired;
        auto fired = loop.submitAfter(25.msecs, &timerComplete, &timerFired);
        assert(!fired.hasError, "arming the conformance timer failed");
        auto waker = loop.waker().value;
        auto worker = new Thread({
            Thread.sleep(10.msecs);
            waker.wake();
        });
        worker.start();
        driveUntil(() => timerFired,
            "the timer never fired through the shared wait");
        worker.join();
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: a native close request surfaces as CloseRequestedEvent and
    // does not destroy the window by itself.
    static if (is(typeof(hooks.requestClose())))
    {
        hooks.requestClose();
        driveUntil(() => seen.closeRequested,
            "no CloseRequestedEvent after the close request");
        assert(!seen.destroyed,
            "a close request must not destroy the window by itself");
        ++outcome.checked;
    }
    else
        ++outcome.skipped;

    // Property: destruction reports DestroyedEvent and the id becomes stale —
    // never reusable, never a crash.
    {
        assert(!wsi.destroyWindow(id).hasError, "destroyWindow failed");
        driveUntil(() => seen.destroyed,
            "no DestroyedEvent after destroyWindow");
        auto stale = wsi.nativeHandles(id);
        assert(stale.hasError && stale.error.kind == WsiErrorKind.staleId,
            "a destroyed window id was not reported stale");
        ++outcome.checked;
    }

    return outcome;
}

private void observePointer(ref Observed seen, in PointerEvent event)
    @safe pure nothrow @nogc
{
    final switch (event.phase)
    {
        case PointerPhase.entered:
            seen.pointerEntered = true;
            break;
        case PointerPhase.moved:
            seen.pointerMoved = true;
            {
                const bounds = seen.lastMetrics.logicalSize;
                const outside = event.logicalPosition.x < 0
                    || event.logicalPosition.y < 0
                    || event.logicalPosition.x >= bounds.width
                    || event.logicalPosition.y >= bounds.height;
                seen.motionOutside |= outside;
                seen.motionInside |= !outside;
            }
            break;
        case PointerPhase.pressed:
            if (event.button == PointerButton.left)
            {
                seen.leftPressed = true;
                seen.pressPosition = event.physicalPosition;
                seen.dragPressed = true;
            }
            break;
        case PointerPhase.released:
            if (event.button == PointerButton.left)
            {
                assert(seen.leftPressed, "a release arrived without a press");
                seen.leftReleased = true;
                const bounds = seen.lastMetrics.logicalSize;
                if (seen.dragPressed
                    && (event.logicalPosition.x < 0
                        || event.logicalPosition.y < 0
                        || event.logicalPosition.x >= bounds.width
                        || event.logicalPosition.y >= bounds.height))
                    seen.outsideRelease = true;
            }
            break;
        case PointerPhase.left:
            break;
    }
}

private void observeKey(Hooks)(ref Hooks hooks, ref Observed seen,
    in KeyboardEvent event)
{
    static if (is(typeof(Hooks.chordShiftCode)))
    {
        if (event.physical.nativeCode == Hooks.chordShiftCode
            && event.action == KeyAction.press)
        {
            assert(event.location == KeyLocation.left,
                "the left shift key did not report KeyLocation.left");
            seen.shiftLeftPress = true;
        }
        if (event.physical.nativeCode == Hooks.chordKeyCode)
        {
            assert(event.location == KeyLocation.standard,
                "a plain key did not report KeyLocation.standard");
            static if (is(typeof(Hooks.chordKeyCharacter)))
            {
                assert(event.logical.kind == LogicalKeyKind.character,
                    "the chorded key carried no layout-derived character");
                assert(event.logical.character == Hooks.chordKeyCharacter,
                    "the chorded key spelled the wrong unshifted character");
            }
            if (event.action == KeyAction.press)
            {
                seen.chordedPressAnyMods = true;
                static if (is(typeof(Hooks.chordModifierObserved))
                    && !Hooks.chordModifierObserved)
                    seen.chordedPress = true;
                else
                    seen.chordedPress |= event.modifiers.shift;
            }
            else if (event.action == KeyAction.release)
                seen.chordReleased = true;
        }
    }
    static if (is(typeof(Hooks.holdKeyCode)))
    {
        if (event.physical.nativeCode == Hooks.holdKeyCode)
        {
            if (event.action == KeyAction.press)
                seen.heldPress = true;
            else if (event.action == KeyAction.repeat)
                seen.heldRepeat |= seen.heldPress;
            else if (event.action == KeyAction.release)
                seen.heldRelease = true;
        }
    }
}

// Called from inside the drain: event text is readable only there (`ED8`).
private void observeCommit(Backend, Hooks)(ref Backend wsi, ref Hooks hooks,
    ref Observed seen, in TextCommittedEvent event)
{
    static if (is(typeof(Hooks.imeCommittedText)))
        assert(!wsi.withText(event.text, (scope const(char)[] text) {
            seen.imeCommitted |= text == Hooks.imeCommittedText;
        }).hasError, "committed text is readable during its drain");
    static if (is(typeof(Hooks.chordTypedText)))
        assert(!wsi.withText(event.text, (scope const(char)[] text) {
            seen.chordTyped |= text == Hooks.chordTypedText;
        }).hasError, "committed text is readable during its drain");
}

private enum namesItsConnection(Backend) =
    is(typeof((ref Backend b) => b.connection()))
        || is(typeof((ref Backend b) => b.beginNativeIo()));

// What `connection`, or a borrow, has to be on every backend.
private ConnectionId checkConnectionValue(Backend)(ref Backend wsi)
{
    static if (is(typeof(wsi.beginNativeIo())))
    {
        auto made = wsi.beginNativeIo();
        assert(!made.hasError, "the connection could not be borrowed");
        const value = made.value;
        assert(value.ready && value.readyFor(value.id));
        assert(requiresBorrow(value.id.backend), "a needless borrow");
        assert(wsi.beginNativeIo().error.kind == WsiErrorKind.reentrant,
            "a second borrow was made while one was out");
        assert(!wsi.endNativeIo(value).hasError);
        assert(!value.ready, "the borrow outlived its end");
        assert(wsi.endNativeIo(value).error.kind == WsiErrorKind.invalidArgument);
    }
    else
    {
        auto made = wsi.connection();
        assert(!made.hasError, "the backend does not name its connection");
        const value = made.value;
        assert(value.ready && value.readyFor(value.id));
        assert(!requiresBorrow(value.id.backend), "a token where a borrow is needed");
        assert(wsi.connection().value == value);
    }
    return value.id;
}

@("wsi.conformance.recordingBackendPassesTheValueContract")
@system
unittest
{
    import sparkles.wsi.loop : RecordingWsi;

    // No step hook: the environmental properties skip and the loop is never
    // touched, so an unopened DefaultLoop value suffices.
    DefaultLoop loop;

    RecordingWsi!() wsi;
    static struct RecordingHooks
    {
        RecordingWsi!()* wsi;
        WindowId id;

        void onWindowReady(WindowId ready) { id = ready; }

        void requestResize(uint width, uint height)
        {
            const metrics = SurfaceMetrics(LogicalSize(width, height),
                PhysicalSize(width, height), ScaleFactor(1));
            assert(!wsi.setMetrics(id, metrics).hasError);
        }

        void requestClose() { assert(!wsi.requestClose(id).hasError); }
    }

    auto hooks = RecordingHooks(&wsi);
    const outcome = checkWsiConformance(wsi, loop, hooks,
        "sparkles:wsi recording conformance");
    assert(outcome.checked == 6 && outcome.skipped == 17);
}
