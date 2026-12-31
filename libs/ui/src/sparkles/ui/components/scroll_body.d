/** Shared scroll position, spring/fling motion, touch tracking and overlay-bar state. */
module sparkles.ui.components.scroll_body;

import sparkles.input : InputCapabilities, PointerAction, PointerEvent, PointerShape, WheelEvent;
import sparkles.ui.components.scroll_view : OverlayBar;
import sparkles.ui.scroll_motion : ScrollMomentum, ScrollMotion;
import sparkles.ui.tokens : TargetCapabilities;

/// The monotonic clock, in seconds: what a caller of
/// `ScrollBody.scroll(w, seconds)` and the drag methods passes. The body
/// itself reads no clock, so its tests can drive time.
double scrollSeconds() @safe nothrow @nogc
{
    import core.time : MonoTime;

    return MonoTime.currTime.ticks / cast(double) MonoTime.ticksPerSecond;
}

/**
One vertical scroll body, in caller-chosen content units: one `SCV14` axis for
a consumer that paints its own bar node. It moves as `ScrollAxis` does (the
same `ScrollMomentum`), takes its target's capabilities through $(LREF
ScrollBody.adopt), and under the pointer its bar widens, lights and wants its
axis's resize shape (`SCV13`, `INP29`).
*/
struct ScrollBody
{
    /// The position, in content units.
    ScrollMotion motion;
    /// The bar's grab and fade.
    OverlayBar bar;
    /// The content's and the viewport's heights, as last laid out.
    long content, viewport;
    /// The bar's node in the last tree (`uint.max`: none).
    uint barNode = uint.max;
    /// A target without hover (a touch screen): the bar stays wide and fades
    /// when idle. `adopt` sets it.
    bool touch;
    /// Draw the bar at its full width (`scrollbar.touchWidth`).
    bool wide;
    /// The pointer is over the bar (`hover`).
    bool hovered;
    private ScrollMomentum momentum;

    /**
    Takes the target's capabilities (`SCV14`): a target that cannot show a
    fraction, or that asks for reduced motion, jumps in whole units; one
    without hover fades its bar. A consumer never sets these itself.
    */
    void adopt(in TargetCapabilities target, in InputCapabilities input) @safe pure nothrow @nogc
    {
        motion.instant = !target.subCellScroll || target.reducedMotion;
        touch = !input.hover;
    }

    /// Whether the pointer is over the bar, from the consumer's hit test.
    void hover(bool over) @safe pure nothrow @nogc
    {
        hovered = over && !touch;
    }

    /// The bar is lit: under the pointer, or held (`scrollbar.thumb.hover`).
    bool lit() const @safe pure nothrow @nogc => hovered || bar.grabbed;

    /// The bar is held (`scrollbar.thumb.pressed`).
    bool held() const @safe pure nothrow @nogc => bar.grabbed;

    /// The pointer shape the bar wants (`INP29`): the vertical resize shape
    /// under the pointer and through a drag.
    PointerShape shape() const @safe pure nothrow @nogc
        => lit ? PointerShape.nsResize : PointerShape.default_;

    /// Begins a content drag; pointer coordinates use the same units as pos.
    /// Times are monotonic seconds supplied by the caller, with no clock owned here.
    void beginDrag(double at, double seconds) @safe pure nothrow @nogc
    {
        momentum.beginDrag(motion, at, seconds);
        if (momentum.dragging)
            bar.anim.stepFade(true, 0);
    }

    /// Follows the finger exactly, retaining a filtered actual-content velocity.
    void dragTo(double at, double seconds) @safe pure nothrow @nogc
    {
        if (momentum.dragTo(motion, limit, at, seconds))
            bar.anim.stepFade(true, 0);
    }

    /// Releases into a fling; a held/stale contact releases without momentum.
    void endDrag(double seconds) @safe pure nothrow @nogc
    {
        momentum.endDrag(motion, seconds);
    }

    /// Cancels a contact without releasing a fling (capture went to an editor).
    void cancelDrag() @safe pure nothrow @nogc
    {
        momentum.cancelDrag();
    }

    /// The largest position.
    double limit() const @safe pure nothrow @nogc
        => content > viewport ? content - viewport : 0;

    /// A wheel notch eases, a drag follows (`WheelEvent.precise`), with no
    /// momentum: `scroll(w, seconds)` is the one that flings.
    void scroll(in WheelEvent w) @safe pure nothrow @nogc
    {
        if (w.precise)
            motion.drag(w.exactY, limit);
        else
            motion.nudge(w.exactY, limit);
        bar.anim.stepFade(true, 0);
    }

    /**
    A wheel event at `seconds` (monotonic, the caller's clock), with this
    body's own momentum (`INP26`, `ScrollMomentum.wheel`): a precise scroll
    follows the fingers and flings when they lift, a notch eases.
    */
    void scroll(in WheelEvent w, double seconds) @safe pure nothrow @nogc
    {
        if (momentum.wheel(motion, limit, w, w.exactY, seconds))
            bar.anim.stepFade(true, 0);
    }

    /// A key moved the view `rows`: eased.
    void by(double rows) @safe pure nothrow @nogc
    {
        motion.nudge(rows, limit);
        bar.anim.stepFade(true, 0);
    }

    /// The bar dragged the view to `pos` rows: at once.
    void barTo(double pos) @safe pure nothrow @nogc
    {
        motion.jumpTo(pos, limit);
        bar.anim.stepFade(true, 0);
    }

    /// One frame: the motion advances; with hover the bar eases toward wide
    /// under the pointer or while held, without it the bar fades once the
    /// content is still. True while anything needs the next frame.
    bool animate(float dt) @safe pure nothrow @nogc
    {
        const dragging = momentum.dragging;
        if (dragging) motion.drag(0, limit);
        const moving = !dragging && motion.step(dt, limit);
        if (!touch)
        {
            const was = bar.anim.percent;
            bar.anim.step(lit, dt);
            return moving || bar.anim.percent != was;
        }
        bar.anim.stepFade(moving || dragging || bar.grabbed, dt);
        return moving || bar.anim.fading;
    }
}

/// Under the pointer the bar widens, lights and wants the resize shape;
/// held it stays so wherever the pointer goes; a touch target never hovers.
@("ui.scroll_body.theBarHoversAndHolds")
@safe pure nothrow @nogc unittest
{
    ScrollBody b;
    b.content = 100;
    b.viewport = 10;
    b.adopt(TargetCapabilities.init, InputCapabilities.init);
    assert(b.motion.instant && !b.touch, "a cell target with hover");
    b.hover(true);
    assert(b.lit && b.shape == PointerShape.nsResize);
    foreach (_; 0 .. 30)
        cast(void) b.animate(1.0f / 30);
    assert(b.bar.expandPercent(false) == 100, "hovered, it widens");
    b.hover(false);
    b.bar.grabbed = true;
    assert(b.held && b.lit && b.shape == PointerShape.nsResize, "held, it keeps the shape");
    b.bar.release();
    foreach (_; 0 .. 30)
        cast(void) b.animate(1.0f / 30);
    assert(b.bar.expandPercent(false) == 0 && b.shape == PointerShape.default_);

    TargetCapabilities px;
    px.subCellScroll = true;
    b.adopt(px, InputCapabilities(hover: false));
    assert(!b.motion.instant && b.touch);
    b.hover(true);
    assert(!b.lit, "a finger is not a hover");
}

/// What one pointer event did to a $(LREF TouchPan).
enum TouchStep : ubyte
{
    ignored,   /// Not the captured touch, or none is captured.
    holding,   /// Still undecided: within the slop, or travelling sideways.
    panning,   /// The drag scrolls the body.
    tapped,    /// Released within the slop: the press was a tap.
    cancelled, /// Left the surface, or lifted after travelling too far sideways.
}

/**
One finger on a $(LREF ScrollBody): the press captures it, a drag that travels
`slop` vertically (and more vertically than sideways) pans the body under the
finger and flings on release, and a release that stayed within `slop` on both
axes is a tap. Positions are the pointer's own units; `rowUnits` of them make
one of the body's content units.
*/
struct TouchPan
{
    private PointerEvent press_;
    private bool active_, panning_;

    /// A touch is captured.
    bool active() const @safe pure nothrow @nogc => active_;

    /// The captured touch pans the body.
    bool panning() const @safe pure nothrow @nogc => panning_;

    /// The press that started the captured touch.
    PointerEvent press() const @safe pure nothrow @nogc => press_;

    /// Whether `event` belongs to the captured touch.
    bool captures(in PointerEvent event) const @safe pure nothrow @nogc
        => active_ && event.pointerId == press_.pointerId;

    /// Capture the touch `press` and begin dragging `body` (touch fading, smooth motion).
    void begin(ref ScrollBody body, in PointerEvent press, int rowUnits, double seconds)
        @safe pure nothrow @nogc
    {
        active_ = true;
        panning_ = false;
        press_ = press;
        body.touch = true;
        body.motion.instant = false;
        body.beginDrag(press.pos.y / cast(double) unit(rowUnits), seconds);
    }

    /// Release the captured touch without a fling or a tap.
    void cancel(ref ScrollBody body) @safe pure nothrow @nogc
    {
        active_ = panning_ = false;
        body.cancelDrag();
    }

    /// Feed a later event; only the captured touch's events are taken.
    TouchStep track(ref ScrollBody body, in PointerEvent event, int rowUnits, int slop, double seconds)
        @safe pure nothrow @nogc
    {
        if (!captures(event)) return TouchStep.ignored;
        if (event.action == PointerAction.leave)
        {
            cancel(body);
            return TouchStep.cancelled;
        }
        const dx = event.pos.x - press_.pos.x, dy = event.pos.y - press_.pos.y;
        const ax = dx < 0 ? -dx : dx, ay = dy < 0 ? -dy : dy;
        if (!panning_ && ay >= slop && ay > ax) panning_ = true;
        if (panning_)
        {
            body.dragTo(event.pos.y / cast(double) unit(rowUnits), seconds);
            if (event.action == PointerAction.release)
            {
                body.endDrag(seconds);
                active_ = panning_ = false;
            }
            return TouchStep.panning;
        }
        if (event.action != PointerAction.release) return TouchStep.holding;
        cancel(body);
        return ax < slop && ay < slop ? TouchStep.tapped : TouchStep.cancelled;
    }

    private static int unit(int rowUnits) @safe pure nothrow @nogc => rowUnits > 0 ? rowUnits : 1;
}

/// A short touch taps, a vertical drag pans and flings, a sideways one does neither.
@("ui.scroll_body.touchPan")
@safe pure nothrow @nogc unittest
{
    import sparkles.input : Point;
    ScrollBody body;
    body.content = 100;
    body.viewport = 10;
    TouchPan pan;
    static PointerEvent at(PointerAction action, int x, int y, ubyte id = 0)
        => PointerEvent(action, pos: Point(x, y), pointerId: id);

    pan.begin(body, at(PointerAction.press, 50, 100), 10, 0);
    assert(pan.active && body.touch);
    assert(pan.track(body, at(PointerAction.drag, 52, 102, 7), 10, 4, 0.01) == TouchStep.ignored);
    assert(pan.track(body, at(PointerAction.drag, 52, 102), 10, 4, 0.01) == TouchStep.holding);
    assert(pan.track(body, at(PointerAction.release, 52, 102), 10, 4, 0.02) == TouchStep.tapped);
    assert(!pan.active && body.motion.pos == 0);

    pan.begin(body, at(PointerAction.press, 50, 100), 10, 1);
    assert(pan.track(body, at(PointerAction.drag, 50, 80), 10, 4, 1.01) == TouchStep.panning);
    assert(pan.panning && body.motion.pos == 2);
    assert(pan.track(body, at(PointerAction.release, 50, 70), 10, 4, 1.02) == TouchStep.panning);
    assert(!pan.active && body.motion.active, "a moving release flings");

    pan.begin(body, at(PointerAction.press, 50, 100), 10, 2);
    assert(pan.track(body, at(PointerAction.drag, 80, 103), 10, 4, 2.01) == TouchStep.holding);
    assert(pan.track(body, at(PointerAction.release, 80, 103), 10, 4, 2.02) == TouchStep.cancelled);
    pan.begin(body, at(PointerAction.press, 50, 100), 10, 3);
    assert(pan.track(body, at(PointerAction.leave, 50, 100), 10, 4, 3.01) == TouchStep.cancelled);
    assert(!pan.active);
}

/// Fractional contact motion, release inertia, interruption and bounds share
/// one state regardless of the app's input adapter.
@("ui.scroll_body.touchDragAndMomentum")
@safe pure nothrow @nogc unittest
{
    ScrollBody body;
    body.content = 100;
    body.viewport = 10;
    body.beginDrag(10, 0);
    body.dragTo(9.25, 0.02);
    assert(body.motion.pos == 0.75 && body.motion.frac == 0.75);
    assert(!body.animate(0.016f), "a held drag has no autonomous motion");
    body.endDrag(0.02);
    assert(body.animate(0.016f) && body.motion.pos > 0.75);
    body.beginDrag(9.25, 0.04);
    const stopped = body.motion.pos;
    assert(!body.animate(0.016f) && body.motion.pos == stopped);
    body.dragTo(8.25, 0.06);
    body.dragTo(8.25, 0.3); // release events repeat the last pointer position
    body.endDrag(0.3);
    assert(!body.motion.active, "holding before release suppresses stale velocity");
    body.beginDrag(10, 1);
    body.dragTo(0, 1.02);
    body.cancelDrag();
    assert(!body.motion.active, "capture transferred without a fling");
    body.motion.jumpTo(89, body.limit);
    body.beginDrag(10, 2);
    body.dragTo(0, 2.02);
    body.endDrag(2.02);
    cast(void) body.animate(0.1f);
    assert(body.motion.pos == 90 && !body.motion.active);
    body.content = 5;
    body.beginDrag(10, 3);
    cast(void) body.animate(0.016f);
    assert(body.motion.pos == 0);
    body.cancelDrag();
}

/// Wheel notches accumulate an eased target; precise deltas follow directly.
@("ui.scroll_body.wheelAndInstantTargets")
@safe pure nothrow @nogc unittest
{
    ScrollBody body;
    body.content = 100;
    body.viewport = 10;
    body.by(3);
    body.by(3);
    assert(body.motion.target == 6 && body.motion.pos == 0);
    foreach (i; 0 .. 180) cast(void) body.animate(1.0f / 60);
    assert(body.motion.pos == 6 && !body.motion.active);
    body.scroll(WheelEvent(dy: 0, precise: true, fdy: 0.25));
    assert(body.motion.pos == 6.25);
    body.motion.instant = true;
    body.by(3);
    assert(body.motion.pos == 9 && !body.motion.active);
}

/// A trackpad flings when its fingers lift, from the velocity they had; the
/// platform's own inertia after the lift scrolls nothing (`INP26`).
@("ui.scroll_body.trackpadFlingsOnLift")
@safe pure nothrow @nogc unittest
{
    ScrollBody body;
    body.content = 1000;
    body.viewport = 10;
    body.scroll(WheelEvent(precise: true, fdy: 0.5, begins: true), 0);
    foreach (i; 1 .. 6)
        body.scroll(WheelEvent(precise: true, fdy: 0.5), i * 0.01);
    const lifted = body.motion.pos;
    assert(lifted == 3, "the fingers are followed exactly");
    body.scroll(WheelEvent(precise: true, ends: true), 0.06);
    assert(body.motion.active, "the lift flings");
    foreach (_; 0 .. 4)
        body.scroll(WheelEvent(precise: true, fdy: 5, momentum: true), 0.07);
    assert(body.motion.pos == lifted, "the platform's inertia is not applied too");
    cast(void) body.animate(0.016f);
    assert(body.motion.pos > lifted, "the fling carries the view on");

    // A new touch stops the coast.
    body.scroll(WheelEvent(precise: true, begins: true), 0.2);
    assert(!body.motion.active);

    // Fingers that rest before lifting do not fling.
    const rested = body.motion.pos;
    body.scroll(WheelEvent(precise: true, fdy: 0.5), 0.21);
    body.scroll(WheelEvent(precise: true, ends: true), 0.5);
    assert(!body.motion.active && body.motion.pos == rested + 0.5);

    // A source that never ends (a touch recognizer's tail) just scrolls,
    // and leaves nothing that holds later notches back.
    body.scroll(WheelEvent(precise: true, fdy: 1, begins: true), 1);
    body.scroll(WheelEvent(dy: 3), 1.1);
    assert(body.motion.target == body.motion.pos + 3 || body.motion.active);
}
