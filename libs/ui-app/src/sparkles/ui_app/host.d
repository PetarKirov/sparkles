/**
The host contract: what a frame loop hands an application (`HST`).

An application's loop is written once, against $(LREF isHost). The concrete host
is a $(B per-backend template instantiation), never an interface — so there is no
vtable in the frame path and `@safe`/`@nogc`/`nothrow` infer from the backend,
the same discipline `isCanvas` uses for drawing.

$(B Three render levels), mirroring the toolkit's own (`UIA2`), so an application
defers as much of the pipeline as it wants and none is forced through one it does
not need:

$(LIST
    $(LI $(B widgets) — hand over a tree and a theme; the host lays it out,
        builds the display list and paints it.)
    $(LI $(B display list) — append $(REF DrawOp, sparkles,ui,canvas)s into a
        buffer the host owns and reuses.)
    $(LI $(B canvas) — drive the backend's own primitives, for an application
        with a renderer of its own. This is why `apps/terminal` can migrate at
        all: its paint walks a terminal screen cell by cell and is benchmarked,
        so routing it through a display list would be a rewrite of a hot path.)
)

$(B Declining a frame is part of the contract), not an optimization a backend may
ignore. When nothing changed, `apps/terminal` polls input and paces the frame
$(I without swapping buffers), keeping the last frame on screen and idle CPU near
zero. A host that unconditionally began and ended a frame would erase that, so
$(LREF HostState.skipFrame) is something every target must honour.
*/
module sparkles.ui_app.host;

import core.stdc.stdarg : va_list;
import core.time : Duration;

import sparkles.base.app_identity : AppIdentity;
import sparkles.base.buffer : SharedBuffer;
import sparkles.base.term_color : RgbColor;
import sparkles.base.term_control : PointerShape;
import sparkles.input : CompositionEvent, Event, InputCapabilities, Mods, TextId;
import sparkles.ui.arena : FrameArena;
import sparkles.ui.canvas : DrawOp, fillRectOp;
import sparkles.ui.cmd_buffer : CmdBufferT;
import sparkles.ui.geometry : Size;
import sparkles.ui.style : Palette;
import sparkles.ui_app.backend : Backend;
import sparkles.ui_app.gui_options : GuiOptions, NativeOptions;

/// How many draw operations a host's per-frame buffer holds before it spills to
/// the heap. Sized for a full screen of decorated content; a frame that exceeds
/// it still works, it just allocates once.
enum size_t frameOpCapacity = 2048;

/**
What a host that draws nowhere reserves instead.

Inline storage for a full screen is the right trade for a host that paints a
real surface once per frame, and the wrong one for a host that is $(B created
per test), often several deep, on a thread whose stack the platform sizes
rather than the application: macOS gives a non-main thread 512 KiB. When an
operation was 656 bytes, two recorders alone exhausted that and the frame that
then ran walked off the guard page; at 64 the margin is wide, but the reason
stands — the recorder copies each frame's operations to the heap the moment it
has them, so the inline buffer bought it nothing to begin with.
*/
enum size_t recordedOpCapacity = 16;

/**
The per-frame display-list buffer a host owns and reuses (`HST4`), at a given
inline capacity — the operations $(I and) the arena their text and box chrome
live in, which is why it is one type and not two
($(MREF sparkles,ui,cmd_buffer)).

$(B The arena is a parameter) because one host needs a different answer. A live
host resets its buffer every frame, and its operations are painted before that
happens; the recorder $(I keeps) each frame's operations for a test to read
afterwards, so its text must outlive the frame that produced it. Giving it
$(REF GcArena, sparkles,ui,arena) is what makes a recorded frame a value the
collector owns rather than a window onto bytes the next frame overwrote.
*/
alias FrameOpsOf(size_t capacity, Arena = FrameArena!()) =
    CmdBufferT!(Arena, capacity);

/// ditto, at the capacity a host painting a real surface wants.
alias FrameOps = FrameOpsOf!frameOpCapacity;

/**
What the caller wants of a run.

`idleTimeoutMs` is what lets a terminal host do background work — polling a
subprocess, refreshing a status — without dropping input: below zero it blocks
on input alone, and otherwise `present` is called on that interval even when
nothing arrived.
*/
struct RunConfig
{
    /**
    Who the application is (`AppIdentity`): the desktop's and the driver's
    name for it, and the title of a window that gives none.
    */
    AppIdentity app;
    string title;               /// window title, where there is one; empty: the app's name
    /**
    The colours of a window frame the host draws itself (`F13` — GNOME leaves
    the frame to the application): the `chrome` slot's background for the bar
    and its foreground for the title, the icons and the buttons' tint. Without
    one the frame takes Adwaita's header bar colours, light or dark as the
    launch background is.
    */
    Palette framePalette;
    bool hasFramePalette;       /// ditto
    GuiOptions gui;             /// the window/font/theme settings (`CLI`)
    NativeOptions native;       /// the native arm's window system and diagnostics (`CLI`)
    Backend backend;            /// `Backend.init` (gui) unless overridden; see `run`
    bool autoBackend = true;    /// ignore `backend` and pick one
    bool mouse = true;          /// ask the terminal for mouse reporting
    bool motion;                /// ...including bare motion (hover)
    /**
    Ask the GPU target for the terminal-grade keyboard: the full physical key
    set as press/repeat/release with the unshifted codepoint, typed text
    paired onto its keystroke. What a terminal emulator component needs
    (`INP15`); everything else leaves it off and gets the classic stream.
    A terminal honours it where it speaks the kitty keyboard protocol (flag
    2, negotiated after the probe), and keeps the classic stream elsewhere —
    `capabilities.keyRelease` says which.
    */
    bool keyRelease;
    /**
    GPU target: declare how touch contacts are interpreted on a touchscreen target:
    - `none`: emulated mouse (press, drag, release), no gestures.
    - `all`: gesture recogniser resolves all touches — single-finger drag is wheel steps (terminal).
    - `multiTouchOnly`: single touch emits pointer events for UI widgets; multi-touch emits pinch-zoom.
    */
    TouchGestures touchGestures = TouchGestures.none;
    /**
    GPU target, with `touchGestures` `all`: a finger that has long-pressed
    becomes the left button until it lifts — pressed where the long-press
    began, dragged as it moves — so a long-press starts a selection and the
    drag extends it, as on a target that reports the first finger as its
    mouse. Off by default: an application that reads the raw contacts
    (`touches`) for its own selection has no use for it.
    */
    bool longPressDrags;
    /**
    GPU target: deliver scrolls with their exact, fractional distance
    (`WheelEvent.fdx`/`fdy`) every frame they move — a wheel's, and a touch
    drag's on the axis it set off along — for an application that scrolls
    between cells (`LAY7`, `ScrollMotion`). Such events can carry 0 whole
    cells, so only an application that reads the fractions turns it on.
    */
    bool fractionalScroll;
    /**
    TUI: ask the terminal what it can do before the first frame (`CAP3`) — the
    query battery, fenced by DA1, bounded by a short timeout — so the target
    declares what the terminal answered: 24-bit colour, synchronized output,
    grapheme clustering, scheme reports, and images as pictures rather than
    cell rasters. On by default: without it the target is what the
    environment alone says, which cannot see any of those, and a cluster
    whose width it cannot vouch for is folded. Off, for a harness that owns
    the byte stream: the probe puts its queries on the wire at startup, and a
    peer that answers nothing costs the timeout (a second).
    */
    bool probeTerminal = true;
    /**
    TUI: the terminal's font carries the Nerd Font glyphs, so icons in the
    Private Use Area are painted rather than folded to their Unicode marks
    (`GLY4`). A terminal cannot be asked, so this is the application's
    configuration to give (design-system D29); off by default.
    */
    bool nerdFont;
    int targetFps = 60;         /// GPU pacing
    int idleTimeoutMs = -1;     /// TUI: wake `present` without input (< 0 = never)
    PointerUnit pointerUnit;    /// what pointer positions are measured in (`HST18`)

    /**
    A pixel font size to use verbatim, bypassing point resolution (`0` = off).

    What a reproducible capture needs (`CLI6`): the same pixels on any panel.
    Carried here rather than left to the arm because the application that
    wants it — a golden-frame harness — never sees the arm's request.
    */
    int fontSizePxOverride;

    /**
    Whether the interface face (`GLY10`) follows the cell font: its body step
    drawn at the cell font's size and the other steps in proportion, so a
    font zoom grows chrome text with the cells it is laid out in. Off, the
    steps keep their density-independent sizes. For an application whose
    chrome sits beside a user-sized monospace grid, such as a terminal.
    */
    bool uiFollowsCellFont;

    /**
    Painted as the window's first frame the moment it opens, before the
    fonts load: a slow first real frame then shows the application's
    background, not what the window held — on Android, the home screen seen
    through a surface nothing has drawn yet. Off unless `hasLaunchBackground`.
    */
    RgbColor launchBackground;
    /// ditto
    bool hasLaunchBackground;

    /// Extra directories to resolve faces from, ahead of fontconfig. An
    /// Android build passes its extracted asset directory and `/system/fonts`.
    string[] extraFontSources;

    /**
    Where the backend's own trace log goes (`NFR7`).

    Installed $(B before) the window opens, because the interesting lines are
    emitted during creation — a sink attached afterwards misses exactly the
    ones worth having when creation is what failed. Which is also why it
    cannot be a `setup` errand: by then it is too late.
    */
    BackendTraceSink traceSink;

    /**
    When the window arm draws: on demand, or every refresh (`FramePacing`).
    Last, so a positional initialiser written before it existed still
    fills the fields it named.
    */
    FramePacing pacing;
}

/**
Where a backend's own trace output goes, spelled without naming one.

Structurally the GPU backend's `TraceLogSink`, redeclared here so `RunConfig`
— which every configuration compiles, including the ones with no window in the
closure — can carry it. A function pointer converts across the two names
because they are the same type.
*/
alias BackendTraceSink = extern (C) void function(int, const(char)*, va_list)
    @nogc nothrow;

/**
The unit an application reads pointer positions in (`HST18`).

Cells are the default and the toolkit's own unit: a widget's rect is in cells,
so a hit test against a laid-out tree wants a cell. But the third render level
exists precisely for applications that paint their own pixels (`HST3`), and
those hit-test in pixels — a text selection lands mid-glyph, a popup's close
box is 14 px across, and quantising to a cell would move both.

Only pointer and wheel $(B positions) change; sizes stay in cells (an
application still reasons about its surface in the toolkit's unit) and so does
the resize event, which is about the surface rather than the pointer. The GPU
arm implements this by handing its synthesizer a 1×1 cell — the divisor it
already applies — so nothing on the path learns a second coordinate system. The
terminal arm ignores it: a cell is the only unit a tty reports.
*/
enum PointerUnit : ubyte
{
    cells,  /// the toolkit's unit, and what a widget tree is laid out in
    pixels, /// device pixels, for an application painting its own surface
}

/**
When a window arm ticks the application.

`events` is the default and what a terminal emulator or an editor wants on a
battery: nothing is drawn until something happens — input, a resize, a
`requestFrame`, a `wakeIn` deadline — and an idle window costs nothing. Each
of those draws a frame, so a burst of pointer motion draws a burst of frames,
as many as the window system delivers events (capped by the display's pacing).

`display` is the classic game loop, for animation: one frame every refresh
the window can present, whether or not anything changed. Input received
between two refreshes is handed to the application before the next frame
and draws no frame of its own, so over a run the frame rate is the
display's, whatever the input does. The CPU then races to sleep until the
next refresh.

What paces the loop decides how closely a tick follows a refresh. The
compositor's frame callbacks (Wayland), or a present wait for the last
present to be shown (X11 with `VK_KHR_present_wait`), give one tick per
refresh. Without either, X11 falls back to a FIFO swapchain, which paces by
its queue: the loop runs ahead by as many frames as the swapchain has images
free to acquire, then one frame a refresh. Ticks and frame counts then lead
the refreshes shown by up to that queue's depth, so on that path a frame
count measures time only to within those frames.

The raylib window arm ticks at `RunConfig.targetFps` under either pacing;
`display` there refuses `skipFrame`, so every tick with a surface is drawn.

The terminal arm ignores it: a terminal is always paced by its input.
*/
enum FramePacing : ubyte
{
    events,  /// draw when something happens (the default)
    display, /// draw every refresh, input folded into the next frame
}

/**
Whether the raylib window arm's frame draws whatever the application asks
($(LREF HostState.skipFrame) refused): the first frame onto a surface that
was not there the frame before, and, under `FramePacing.display`, every
frame with a surface. That arm already ticks once a refresh (at
`RunConfig.targetFps`); `display` is what keeps each tick a drawn frame.
*/
package bool raylibFrameMustDraw(FramePacing pacing, bool surface, bool hadSurface)
    @safe pure nothrow @nogc
    => surface && (!hadSurface || pacing == FramePacing.display);

///
@("ui_app.host.raylibFrameMustDraw")
@safe pure nothrow @nogc
unittest
{
    // On demand: only a fresh surface's first frame must draw.
    assert(raylibFrameMustDraw(FramePacing.events, surface: true, hadSurface: false));
    assert(!raylibFrameMustDraw(FramePacing.events, surface: true, hadSurface: true));
    // Every refresh: every frame with a surface draws.
    assert(raylibFrameMustDraw(FramePacing.display, surface: true, hadSurface: true));
    // No surface, nothing to draw on, whatever the pacing.
    assert(!raylibFrameMustDraw(FramePacing.display, surface: false, hadSurface: true));
}

/// How touch contacts are interpreted on a touchscreen target.
enum TouchGestures : ubyte
{
    none,           /// Emulated mouse: single contact emits PointerEvent (press, drag, release), no gestures.
    all,            /// Terminal-style: gesture recogniser resolves all touches (drag is wheel scroll, pinch is zoom).
    multiTouchOnly, /// GUI-style: single-touch emits PointerEvent for UI widgets (sliders, buttons); multi-touch emits gestures (pinch).
}

/**
The bookkeeping every host shares: what the application asked of this frame.

Mixed into each concrete host so the three targets cannot drift on the meaning
of "quit", "another frame please" or "do not draw this one".

`opCapacity` is how much of the per-frame buffer the host carries inline —
$(LREF frameOpCapacity) for a host that paints, $(LREF recordedOpCapacity) for
one that does not. The name is qualified because a template mixin's body is
looked up at the point it is mixed in, and a host module should not have to
import the spelling of a member it never names — with a `static import` of
this module travelling alongside, since qualification on its own has not
reached an unimported module since DIP22.
*/
/// The title a run's window opens with: its own, else the application's name,
/// else `app`.
const(char)[] windowTitle(return ref const RunConfig cfg) @safe pure nothrow @nogc
    => cfg.title.length ? cfg.title : cfg.app.name.length ? cfg.app.name[] : "app";

///
@("ui_app.host.windowTitle.titleThenNameThenApp")
@safe pure nothrow @nogc
unittest
{
    RunConfig cfg;
    assert(cfg.windowTitle == "app");
    assert(cfg.app.name.assign("Text Lab"));
    assert(cfg.windowTitle == "Text Lab");
    cfg.title = "notes.md — Text Lab";
    assert(cfg.windowTitle == "notes.md — Text Lab");
}

mixin template HostState(size_t opCapacity = frameOpCapacity,
    Arena = FrameArena!())
{
    // A mixin template resolves names at its instantiation site, so the
    // imports must travel with it rather than rely on this module's.
    private import core.time : Duration;
    private import sparkles.input : Mods;
    private import sparkles.base.term_control : CursorShape, TextCursor;
    private import sparkles.ui.paragraph_state : CellSpan;
    private import sparkles.base.term_color : RgbColor;
    private import sparkles.ui_app.wake : WakeSignal;
    private import sparkles.ui.tokens : capabilitiesOf, meet, Profile,
        TargetCapabilities;

    // …and that includes the module the qualified alias below names. A
    // fully-qualified name has not been able to reach a module the site did
    // not import since DIP22 (deprecated in 2.071), so the qualification
    // alone resolves the symbol and then warns about it on every host, in
    // every build. The `static` form imports no names — which is the point:
    // it makes `sparkles.ui_app.host.X` legal without putting `X` anywhere.
    private static import sparkles.ui_app.host;

    /// The per-frame buffer's type at this host's inline capacity.
    private alias HostOps = sparkles.ui_app.host.FrameOpsOf!(opCapacity, Arena);

    private bool _quit;
    private bool _frameRequested;
    private bool _skipFrame;
    private bool _mustDraw;
    private HostOps _ops;

    /// End the loop after this frame.
    void quit() @safe pure nothrow @nogc { _quit = true; }

    /// `true` once $(LREF quit) was called.
    bool quitRequested() const @safe pure nothrow @nogc => _quit;

    /**
    Whether the application holds the keyboard for something that must
    receive every key — an embedded shell (design-system `KBD3`). The
    terminal host turns `Ctrl-C` into $(LREF quit), as an interrupt, except
    while a grab is held: then `Ctrl-C` is delivered like any key. An
    application sets it each frame from its own focus state.
    */
    void grabKeyboard(bool held) @safe pure nothrow @nogc { _keyboardGrabbed = held; }

    /// ditto
    bool keyboardGrabbed() const @safe pure nothrow @nogc => _keyboardGrabbed;

    private bool _keyboardGrabbed;

    /**
    Whether the application has captured the pointer for a continuous drag
    (such as a slider or resize handle). While captured on a touch target,
    other touch contacts (e.g. accidental multi-finger taps or gestures)
    are ignored so the drag is not interrupted.
    */
    void capturePointer(bool held) @safe pure nothrow @nogc { _pointerCaptured = held; }

    /// ditto
    bool pointerCaptured() const @safe pure nothrow @nogc => _pointerCaptured;

    private bool _pointerCaptured;

    /**
    Ask for one more frame after this one, even with no input.

    What an animation or an eased transition needs on a target that otherwise
    blocks. It is a $(B request for one frame), not a mode: a continuing
    animation asks again each time, so a finished one stops costing anything
    without having to remember to turn itself off.
    */
    void requestFrame() @safe pure nothrow @nogc { _frameRequested = true; }

    /// ditto
    bool frameRequested() const @safe pure nothrow @nogc => _frameRequested;

    /**
    Decline to draw this frame: present nothing and leave the last frame up.

    The terminal skips its cell diff; the GPU target skips the buffer swap.

    Refused on a frame with no last frame to leave up — the first one onto a
    surface the platform has just (re)attached, such as an Android activity
    returning from the background. Its buffer holds nothing the application
    drew, so the frame draws whatever the application decided.
    */
    void skipFrame() @safe pure nothrow @nogc
    {
        if (!_mustDraw)
            _skipFrame = true;
    }

    /// ditto
    bool frameSkipped() const @safe pure nothrow @nogc => _skipFrame;

    /**
    Ask to be woken within `d` even if no input arrives (`HST16`).

    `RunConfig.idleTimeoutMs` is fixed at startup, but an application's next
    self-imposed deadline moves every frame — a panel due to open, a poll
    whose cap survives on some backend. Like `requestFrame` this is an ask,
    re-armed each frame it is still wanted (the frame bracket clears it);
    repeated asks keep the soonest. The expiry is observable as the same
    idle wake `idleTimeoutMs` produces: a frame pass with no event. The
    terminal arm's park deadline becomes the minimum of the two; a GPU arm
    at a fixed cadence subsumes it; the recorder records it per frame.
    */
    void wakeIn(Duration d) @safe pure nothrow @nogc
    {
        if (d < _wakeIn)
            _wakeIn = d;
    }

    /// The soonest ask this frame, `Duration.max` when none was made.
    Duration wakeAsk() const @safe pure nothrow @nogc => _wakeIn;

    private Duration _wakeIn = Duration.max;

    /**
    The signal that makes a frame pass due from any thread (`HST23`). The same one for
    the whole run; it outlives the host, and a raise after the run does nothing.

    Empty a queue that another thread fills in each frame, and have that thread raise the
    signal after it has put something: nothing waits for a deadline then. Call this on
    the loop's thread.
    */
    WakeSignal wakeSignal() @safe pure nothrow
    {
        if (_wakeSignal is null)
            _wakeSignal = new WakeSignal;
        return _wakeSignal;
    }

    private WakeSignal _wakeSignal;

    /**
    The modifier keys held right now (`HST17`).

    A level, not an edge, and deliberately not folded from the event stream:
    an application asking "is Shift down?" while dragging a stationary mouse
    gets no event to fold, and would read a stale answer forever. The arms
    refresh it once per frame from whatever their target can say — the GPU
    arm from the synthesizer's live poll, the others from the last event that
    carried one, which is the best that target has.
    */
    Mods modifiers() const @safe pure nothrow @nogc => _mods;

    /// Called by the loop, not the app.
    private void noteModifiers(Mods m) @safe pure nothrow @nogc { _mods = m; }

    private Mods _mods;

    /**
    What this host's target declares (`CAP1`) — the terminal's snapshot, the
    window's constants — set by its loop when it opens. A recorder, which has
    no target, declares everything a terminal can show.
    */
    TargetCapabilities declaredTarget() const @safe pure nothrow @nogc => _declared;

    /// Called by the loop, not the app.
    private void declareTarget(in TargetCapabilities c) @safe pure nothrow @nogc
    {
        _declared = c;
    }

    /**
    Paint as if the target could show no more than `ceiling`, from the next
    frame on (`CAP5`): the effective $(LREF target) becomes the declaration
    met with the ceiling, so a narrowing can take capabilities away but never
    add one the target lacks. How an application previews its own
    degradation live — `ui-gallery`'s profile switch.
    */
    void narrowTarget(in TargetCapabilities ceiling) @safe pure nothrow @nogc
    {
        _ceiling = ceiling;
        _narrowed = true;
    }

    /// Undo $(LREF narrowTarget): paint for the full declaration again.
    void widenTarget() @safe pure nothrow @nogc { _narrowed = false; }

    /// What the host paints for: the declaration, narrowed if asked to be.
    TargetCapabilities target() const @safe pure nothrow @nogc
        => _narrowed ? meet(_declared, _ceiling) : _declared;

    private TargetCapabilities _declared = capabilitiesOf(Profile.full);
    private TargetCapabilities _ceiling;
    private bool _narrowed;

    /**
    Show the platform's text cursor at cell `(x, y)` of this frame, as `shape`
    (`HST20`): the terminal's own cursor, which blinks as its user set, or a
    caret the GPU arm paints in `color`. The ask is per frame: one that makes
    none hides the cursor. `runApp` makes it from a laid-out widget's
    `caretColumn`, so a component rarely calls this itself.
    */
    void textCursor(int x, int y, CursorShape shape = CursorShape.bar,
        RgbColor color = RgbColor.init, bool hasColor = false) @safe pure nothrow @nogc
    {
        _textCursor = TextCursor(true, x, y, shape);
        _textCursorColor = color;
        _textCursorHasColor = hasColor;
        _textCursorBox = CellSpan.init;
    }

    /// ditto, as a bar at the left of `box`, in cells and parts of cells: a
    /// caret among letters set in a proportional face. A target that draws
    /// cells shows it at the one it is in.
    void textCursor(CellSpan box, RgbColor color = RgbColor.init, bool hasColor = false)
        @safe pure nothrow @nogc
    {
        const at = box.cells;
        textCursor(at.x, at.y, CursorShape.bar, color, hasColor);
        _textCursorBox = box;
    }

    /// Where the caret asked for by box stands; no height for one asked for by cell.
    CellSpan textCursorBox() const @safe pure nothrow @nogc => _textCursorBox;

    /// Hide the text cursor this frame (the default).
    void noTextCursor() @safe pure nothrow @nogc { _textCursor = TextCursor.init; }

    /// This frame's text cursor ask.
    TextCursor textCursorAsk() const @safe pure nothrow @nogc => _textCursor;

    /// The colour asked for a painted caret, when one was (`hasColor`).
    RgbColor textCursorColor() const @safe pure nothrow @nogc => _textCursorColor;
    /// ditto
    bool textCursorHasColor() const @safe pure nothrow @nogc => _textCursorHasColor;

    private TextCursor _textCursor;
    private RgbColor _textCursorColor;
    private bool _textCursorHasColor;
    private CellSpan _textCursorBox;

    /// The per-frame display list, owned and reused by the host (`HST4`). An
    /// application appends; it never sizes or clears one.
    ref HostOps ops() return @safe pure nothrow @nogc => _ops;

    /// Clears the per-frame flags and buffer. Called by the loop, not the app;
    /// `mustDraw` marks a frame onto a fresh surface ($(LREF skipFrame)).
    private void beginFrameState(bool mustDraw = false) @safe pure nothrow @nogc
    {
        if (_wakeSignal !is null)
            _wakeSignal.beginPass();
        _frameRequested = false;
        _skipFrame = false;
        _mustDraw = mustDraw;
        _wakeIn = Duration.max;
        _textCursor = TextCursor.init;
        // Drops last frame's operations and the bytes they pointed at, keeping
        // both capacities — a host never re-sizes its buffer.
        _ops.reset();
    }
}

/**
The host capability concept: `true` iff `T` offers what an application's frame
loop is written against.

Attributes are deliberately not constrained — a recording host is `@safe`, a GPU
host is `@system`, and both satisfy this.
*/
enum bool isHost(T) = __traits(compiles, (ref T h) {
    Size sz = h.size;
    InputCapabilities caps = h.capabilities;
    Backend b = h.backend;
    h.quit();
    h.requestFrame();
    h.skipFrame();
    DrawOp op;
    h.ops() ~= op;
    h.pointerShape(PointerShape.default_);
    // The font errand (`HST14`): the GPU host reloads and re-measures; the
    // terminal accepts and drops (the emulator owns the glyphs there).
    int fs = h.fontSizePx;
    h.fontSize(fs + 2);
    // The modifier level (`HST17`) — `HostState` carries it, so every host
    // that mixes the state in satisfies this for free.
    Mods m = h.modifiers;
    h.capturePointer(true);
    bool cap = h.pointerCaptured;
});

/**
The optional `HST15` errands, capability-by-presence — the ladder's shape,
like `isCanvas`'s optional primitives: a component probes with these and
keeps its polled fallback where a host offers neither (a foreign embedding,
an older host). Presence is compile-time; availability is per-run —
`spawnDaemon` returns `false` where no ring drives this run (the blocking
fallback arms, the recorder), and that is the same cue.
*/
enum bool canSpawnDaemon(H) = __traits(compiles, (ref H h) {
    bool live = h.spawnDaemon(delegate void() {});
});

/// ditto
enum bool canWake(H) = __traits(compiles, (ref H h) { h.wake(); });

/// Whether a host has the signal that other threads raise (`HST23`).
enum bool canSignal(H) = __traits(compiles, (ref H h) { h.wakeSignal.raise(); });

/**
The clipboard read errand (`INP25`, `HST8`), capability-by-presence: a host
that can read the system clipboard takes `readClipboard(request)` and
answers at its next poll with `PasteEvent`s carrying `request`. Presence is
compile-time; `InputCapabilities.clipboardRead` says whether this run can.
*/
enum bool canReadClipboard(H) = __traits(compiles, (ref H h) { h.readClipboard(1u); });

/**
The host's input text pool (`INP24`): `h.inputTexts` resolves the `TextId` a
`CompositionEvent` names, until the host's next poll. Presence is
compile-time; `InputCapabilities.composition` says whether this run delivers
composition at all.
*/
enum bool hasInputTexts(H) = __traits(compiles, (ref H h) {
    h.inputTexts.withText(TextId.init, (scope const(char)[] s) {});
});

/**
Calls `fn(preedit)` with the preedit `update` names, borrowed from `h`'s
pool for the call: empty when the update ends the composition, when `h`
keeps no pool, or when the text is gone.
*/
void withPreedit(H, Fn)(ref H h, in CompositionEvent update, scope Fn fn)
{
    static if (hasInputTexts!H)
        if (!update.ends && !h.inputTexts.withText(update.preedit, fn).hasError)
            return;
    fn("");
}

/**
The default draw phase: nothing.

The loop's third callback (`HST13`) — the post-display-list slot inside the
frame bracket where an application with a renderer of its own paints through
the host's canvas. Most applications have no such renderer, so the arms take
this no-op by default and it costs nothing (an empty template instantiation).
*/
void noDraw(Host)(ref Host) {}

/**
The default `setup` phase (`HST19`): nothing to do once the surface exists.

An application whose first frame is its first contact with the surface needs
no such phase — it lays out against `size` and draws. One that computes a
layout $(B before) the loop does: the surface's real size, and the cell
metrics the loaded font settled on, are not knowable until the arm has opened
it, and nothing before that point can be measured against them. Called once,
after the arm opens and before the first frame, with the same host every other
phase gets.
*/
void noSetup(Host)(ref Host) {}

/**
The default `prepare` phase (`HST21`): nothing to do once the arm is chosen.

`run` calls the phase after it has chosen the arm and made the glibc decision
that can restart the program, and before the arm opens. An application's
effects that must happen once (starting child processes, reading standard
input, writing files, connecting to a bus) go there: everything before `run`
may run twice. It gets the arm, not a host, because no surface exists yet; it
returns `false` to stop the run (`RunOutcome.prepareFailed`), having said why.
*/
bool noPrepare(Arm)(Arm) => true;

/// Default end-of-run phase, before the host's surface and resources close.
void noShutdown(Host)(ref Host) {}

/// Default native close policy: approve closure immediately.
void quitOnClose(Host)(ref Host host) { host.quit(); }

/// The default leaves ordinary applications' window-close behavior unchanged.
@("ui_app.host.quitOnClose")
@safe pure nothrow @nogc unittest
{
    static struct Host { mixin HostState; }
    Host host;
    quitOnClose(host);
    assert(host.quitRequested);
}

/**
Normalizes a resize event to carry the surface size the host actually has
(`HST7`).

The GPU event synthesizer emits `ResizeEvent()` with a $(B zero) size by design —
the caller is expected to re-query — which is a reasonable producer contract and
a trap for every consumer. The host absorbs it once, here, so no application
learns it the hard way.
*/
Event withRealSize(Event e, Size sz) @safe
{
    import sparkles.input : match, ResizeEvent;

    return e.match!(
        (ResizeEvent _) => Event(ResizeEvent(sz)),
        _ => e,
    );
}

/**
The modifier level `e` reports, or `fallback` where it reports none (`HST17`).

What an arm with no live modifier poll refreshes its host from: four of the
event kinds carry a level, and everything else — focus, resize, end of input —
leaves the last one standing rather than clearing it, since none of them is
evidence a key was let go.
*/
Mods modsOf(in Event e, Mods fallback) @safe
{
    import sparkles.input : GestureEvent, KeyEvent, match, PointerEvent,
        WheelEvent;

    return e.match!(
        (in KeyEvent k) => k.mods,
        (in PointerEvent p) => p.mods,
        (in WheelEvent w) => w.mods,
        (in GestureEvent g) => g.mods,
        (in _) => fallback,
    );
}

version (unittest)
{
    private struct FullFake
    {
        mixin HostState!recordedOpCapacity;
        Size size;
        InputCapabilities capabilities;
        Backend backend;
        void pointerShape(PointerShape) @safe pure nothrow @nogc {}
        int fontSizePx() const @safe pure nothrow @nogc => 18;
        void fontSize(int) @safe pure nothrow @nogc {}
    }

    static assert(isHost!FullFake, "the concept must accept a complete host");
}

@("ui_app.host.frameStateIsPerFrame")
@safe pure nothrow @nogc
unittest
{
    static struct Fake
    {
        mixin HostState!recordedOpCapacity;
        void newFrame() { beginFrameState(); }
    }

    Fake h;
    assert(!h.quitRequested && !h.frameRequested && !h.frameSkipped);

    h.requestFrame();
    h.skipFrame();
    h.quit();
    assert(h.frameRequested && h.frameSkipped && h.quitRequested);

    // The per-frame flags reset; quit does NOT — it ends the run rather than
    // describing one frame.
    h.newFrame();
    assert(!h.frameRequested && !h.frameSkipped);
    assert(h.quitRequested, "quit outlives the frame it was asked in");
}

@("ui_app.host.skipFrameIsRefusedOntoAFreshSurface")
@safe pure nothrow @nogc
unittest
{
    static struct Fake
    {
        mixin HostState!recordedOpCapacity;
        void newFrame(bool mustDraw = false) { beginFrameState(mustDraw); }
    }

    Fake h;
    h.newFrame(mustDraw: true);
    h.skipFrame();
    assert(!h.frameSkipped, "a fresh surface has no last frame to leave up");

    // Only that frame: the next one may skip again.
    h.newFrame();
    h.skipFrame();
    assert(h.frameSkipped);
}

@("ui_app.host.wakeInKeepsTheSoonestAskPerFrame")
@safe pure nothrow @nogc
unittest
{
    import core.time : msecs;

    static struct Fake
    {
        mixin HostState;
        void newFrame() { beginFrameState(); }
    }

    Fake h;
    assert(h.wakeAsk == Duration.max, "no ask until the application makes one");

    // Repeated asks keep the soonest — a later, longer one must not push the
    // wake back past a deadline already promised.
    h.wakeIn(150.msecs);
    h.wakeIn(33.msecs);
    h.wakeIn(500.msecs);
    assert(h.wakeAsk == 33.msecs);

    // An ask is per-frame, like requestFrame: re-armed each frame it is
    // still wanted, so a lapsed deadline stops costing wakeups by itself.
    h.newFrame();
    assert(h.wakeAsk == Duration.max);
}

@("ui_app.host.opsBufferIsReused")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.geometry : Rect;

    static struct Fake
    {
        mixin HostState!recordedOpCapacity;
        void newFrame() { beginFrameState(); }
    }

    Fake h;
    foreach (i; 0 .. 10)
        h.ops().fillRect(Rect(i, 0, 1, 1));
    assert(h.ops().length == 10);

    // The next frame starts empty but keeps the buffer — an application never
    // sizes or clears one, and a per-frame rebuild does not allocate again.
    h.newFrame();
    assert(h.ops().length == 0);
}

@("ui_app.host.modsOfKeepsTheLastLevelWhereAnEventCarriesNone")
@safe
unittest
{
    import sparkles.input : charEvent, EndOfInput, FocusEvent, PointerAction,
        PointerButton, PointerEvent, Point, ResizeEvent;

    const shift = Mods(shift: true);
    const ctrl = Mods(ctrl: true);

    // The four kinds that carry a level report it.
    assert(modsOf(charEvent('a', shift), Mods.init) == shift);
    assert(modsOf(Event(PointerEvent(PointerAction.press, PointerButton.left,
        Point(3, 4), ctrl)), Mods.init) == ctrl);

    // Everything else leaves the last one standing. A focus change or a resize
    // is not evidence a key was let go, and clearing on one would drop Shift
    // out from under a drag the moment the window was resized.
    assert(modsOf(Event(FocusEvent(true)), shift) == shift);
    assert(modsOf(Event(ResizeEvent(Size(80, 24))), shift) == shift);
    assert(modsOf(Event(EndOfInput()), shift) == shift);
}

@("ui_app.host.resizeCarriesTheRealSize")
@safe
unittest
{
    import sparkles.input : match, PointerAction, PointerEvent, Point,
        ResizeEvent;

    // The producer's zero-size resize is filled in.
    const fixed = withRealSize(Event(ResizeEvent()), Size(120, 40));
    fixed.match!(
        (in ResizeEvent r) { assert(r.size == Size(120, 40)); },
        (in _) { assert(false, "still a resize"); },
    );

    // Everything else passes through untouched.
    const p = Event(PointerEvent(action: PointerAction.press, pos: Point(3, 4)));
    assert(withRealSize(p, Size(120, 40)) == p);
}
