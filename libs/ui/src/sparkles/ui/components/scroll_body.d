/** Shared scroll position, spring/fling motion, touch tracking and overlay-bar state. */
module sparkles.ui.components.scroll_body;

import sparkles.input : InputCapabilities, PointerAction, PointerEvent, PointerShape, WheelEvent;
import sparkles.ui.components.chrome : scrollbar, ScrollbarSpec;
import sparkles.ui.components.scroll_view : OverlayBar;
import sparkles.ui.geometry : Rect, SizeSpec;
import sparkles.ui.widget : Builder, Widget, WidgetKind;
import sparkles.ui.pointer_affordance : Affordance, shapeOf;
import sparkles.ui.scroll_axis : ScrollAxis;
import sparkles.ui.scroll_motion : ScrollMotion;
import sparkles.ui.state : Axis;
import sparkles.ui.tokens : TargetCapabilities;

/// The monotonic clock, in seconds: what a caller of
/// `ScrollBody.scroll(w, seconds)` and the drag methods passes. The body
/// itself reads no clock, so its tests can drive time.
double scrollSeconds() @safe nothrow @nogc
{
    import core.time : MonoTime;

    return MonoTime.currTime.ticks / cast(double) MonoTime.ticksPerSecond;
}

// A body's axis before `adopt`: it eases, as a body always has.
private ScrollAxis easedAxis() @safe pure nothrow @nogc
{
    auto a = ScrollAxis(Axis.y);
    a.motion.instant = false;
    return a;
}

/**
One vertical scroll body, in caller-chosen content units: a view of one
`SCV14` $(REF ScrollAxis, sparkles,ui,scroll_axis) for a consumer that paints
its own bar node and grabs it in pixels (`OverlayBar`). The axis holds the
motion, the momentum, the extents and the bar's hover, hold, easing and fade;
the body adds the pixel grab, the bar's node, and the touch user's width
preference. It takes its target's capabilities through $(LREF
ScrollBody.adopt), and under the pointer its bar widens, lights and wants its
axis's resize shape (`SCV13`, `INP29`).
*/
struct ScrollBody
{
    /// The axis this body is a view of (`SCV14`, `SA2`).
    ScrollAxis axis = easedAxis();
    /// The bar's pixel grab (`OverlayBar.press`, `dragTo`, `release`). Its
    /// `anim` is unused: the axis eases and fades the bar
    /// ($(LREF ScrollBody.expandPercent), $(LREF ScrollBody.fadePercent)).
    OverlayBar bar;
    /// The bar's node in the last tree (`uint.max`: none).
    uint barNode = uint.max;
    /// Draw the bar at its full width on any target.
    bool wide;
    /// On a target without hover, draw the thin rail rather than the full
    /// width such a target otherwise gets: a touch user's preference
    /// (`scrollbar.touchWidth = thin` in the terminal, `SCV13`).
    bool thinOnTouch;
    private bool touch_;

@safe pure nothrow @nogc:

    /// The position, in content units: the axis's.
    ref inout(ScrollMotion) motion() inout return => axis.motion;
    /// The content's and the viewport's heights, as last laid out.
    ref inout(long) content() inout return => axis.content;
    /// ditto
    ref inout(long) viewport() inout return => axis.viewport;

    /// A target without hover (a touch screen): the bar stays wide and fades
    /// when idle. Only `adopt` sets it.
    bool touch() const => touch_;

    /// The pointer is over the bar (`hover`).
    bool hovered() const => axis.bar.hovered;

    /**
    Takes the target's capabilities (`SCV14`): a target that cannot show a
    fraction, or that asks for reduced motion, jumps in whole units; one
    without hover fades its bar. A consumer never sets these itself.
    */
    void adopt(in TargetCapabilities target, in InputCapabilities input)
    {
        axis.adopt(target, input);
        touch_ = !input.hover;
        if (touch_)
            axis.bar.hovered = false;
    }

    /// Whether the pointer is over the bar, from the consumer's hit test.
    void hover(bool over)
    {
        axis.bar.hovered = over && !touch_;
    }

    /// The bar is lit: under the pointer, or held (`scrollbar.thumb.hover`).
    bool lit() const => axis.bar.hovered || bar.grabbed;

    /// The bar is held (`scrollbar.thumb.pressed`).
    bool held() const => bar.grabbed;

    /// The pointer shape the bar wants (`INP29`): the vertical resize shape
    /// under the pointer and through a drag.
    PointerShape shape() const
        => lit ? shapeOf(Affordance.scrollY, held) : PointerShape.default_;

    /**
    How expanded to draw the bar (`Scrollbar.expandPercent`): a target
    without hover draws it wide (`IXB10`) — or thin, by $(LREF
    ScrollBody.thinOnTouch) — and one with hover as far as the pointer has
    eased it; `wide` is full width anywhere.
    */
    ubyte expandPercent() const
        => wide || (touch_ && !thinOnTouch) ? 100 : touch_ ? 0 : axis.anim.percentByte;

    /// How visible the bar is (`Scrollbar.fadePercent`): on a target without
    /// hover it fades once the content is still; with hover it stays.
    ubyte fadePercent() const => touch_ ? axis.fadePercent : 100;

    /// The content moved by the consumer's own hand: a fading bar shows again.
    void reveal()
    {
        axis.anim.stepFade(true, 0);
    }

    /// Begins a content drag; pointer coordinates use the same units as pos.
    /// Times are monotonic seconds supplied by the caller, with no clock owned here.
    void beginDrag(double at, double seconds)
    {
        axis.beginDrag(at, seconds);
    }

    /// Follows the finger exactly, retaining a filtered actual-content velocity.
    void dragTo(double at, double seconds)
    {
        axis.dragTo(at, seconds);
    }

    /// Releases into a fling; a held/stale contact releases without momentum.
    void endDrag(double seconds)
    {
        axis.endDrag(seconds);
    }

    /// Cancels a contact without releasing a fling (capture went to an editor).
    void cancelDrag()
    {
        axis.cancelDrag();
    }

    /// The largest position.
    double limit() const => axis.limit;

    /// A wheel notch eases, a drag follows (`WheelEvent.precise`), with no
    /// momentum: `scroll(w, seconds)` is the one that flings.
    void scroll(in WheelEvent w)
    {
        if (w.precise)
            motion.drag(w.exactY, limit);
        else
            motion.nudge(w.exactY, limit);
        reveal();
    }

    /**
    A wheel event at `seconds` (monotonic, the caller's clock), with the
    axis's momentum (`INP26`, `ScrollMomentum.wheel`): a precise scroll
    follows the fingers and flings when they lift, a notch eases.
    */
    void scroll(in WheelEvent w, double seconds)
    {
        axis.wheel(w, seconds);
    }

    /// A key moved the view `rows`: eased, or at once on an instant target.
    void by(double rows)
    {
        axis.by(rows);
    }

    /// The bar dragged the view to `pos` rows: at once.
    void barTo(double pos)
    {
        axis.jumpTo(pos);
    }

    /// One frame (`ScrollAxis.tick`): the motion advances; with hover the
    /// bar eases toward wide under the pointer or while held, without it the
    /// bar fades once the content is still. True while anything needs the
    /// next frame.
    bool animate(float dt)
    {
        axis.bar.dragging = bar.grabbed;
        return axis.tick(dt);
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
    assert(b.expandPercent == 100, "hovered, it widens");
    b.hover(false);
    b.bar.grabbed = true;
    assert(b.held && b.lit && b.shape == PointerShape.nsResize, "held, it keeps the shape");
    b.bar.release();
    foreach (_; 0 .. 30)
        cast(void) b.animate(1.0f / 30);
    assert(b.expandPercent == 0 && b.shape == PointerShape.default_);

    TargetCapabilities px;
    px.subCellScroll = true;
    b.adopt(px, InputCapabilities(hover: false));
    assert(!b.motion.instant && b.touch);
    b.hover(true);
    assert(!b.lit, "a finger is not a hover");
}

/// `SCV14`'s oracles through the body: over the bar the expand percent rises
/// and the bar is lit, held it is pressed; a touch target's bar is wide (thin
/// only when its user asks) and fades once still; a notch mid-ease leaves a
/// fraction on a pixel target and none on a cell one.
@("ui.scroll_body.isAViewOfItsAxis")
@safe pure nothrow @nogc unittest
{
    TargetCapabilities px;
    px.subCellScroll = true;
    ScrollBody b;
    b.content = 100;
    b.viewport = 10;
    b.adopt(px, InputCapabilities.init);
    b.hover(true);
    cast(void) b.animate(0.05f);
    assert(b.expandPercent > 0 && b.lit && b.axis.view.lit, "the axis lights it");
    b.bar.grabbed = true;
    cast(void) b.animate(0.05f);
    assert(b.held && b.axis.view.held, "held, the axis presses it");
    b.bar.release();
    b.hover(false);

    b.scroll(WheelEvent(dy: 3), 0);
    cast(void) b.animate(0.05f);
    assert(b.motion.frac > 0, "a notch mid-ease leaves a fraction on a pixel target");

    ScrollBody cells;
    cells.content = 100;
    cells.viewport = 10;
    cells.adopt(TargetCapabilities.init, InputCapabilities.init);
    cells.scroll(WheelEvent(dy: 3), 0);
    cast(void) cells.animate(0.05f);
    assert(cells.motion.frac == 0 && cells.motion.whole == 3, "and none on a cell one");

    ScrollBody phone;
    phone.content = 100;
    phone.viewport = 10;
    phone.adopt(px, InputCapabilities(hover: false));
    assert(phone.expandPercent == 100, "a touch target's bar is wide");
    phone.thinOnTouch = true;
    assert(phone.expandPercent == 0, "unless its user asks for the rail");
    phone.by(5);
    foreach (_; 0 .. 90)
        cast(void) phone.animate(1.0f / 30);
    assert(phone.fadePercent == 0, "and it fades once the content is still");
    phone.reveal();
    assert(phone.fadePercent == 100, "moved by hand, it shows again");
}

/**
The overlay bar `body` asks for (`SCV13`): its extent and offset, as wide as
the body says, lit, held and faded as it says, and a target of its own,
`hitId`, while the content overflows. Plain data, so a view that takes its
options by value (a palette) can carry it.
*/
ScrollbarSpec barSpec(in ScrollBody body, size_t hitId) @safe pure nothrow @nogc
    => ScrollbarSpec(axis: Axis.y, content: body.content, viewport: body.viewport,
        offset: body.motion.whole, offsetFrac: body.motion.frac,
        expandPercent: body.expandPercent, trackLit: body.lit, held: body.held,
        fadePercent: body.fadePercent, hitId: body.content > body.viewport ? hitId : 0);

/**
`content`, a viewport `track` cells tall, with the overlay bar `spec` floating
over its right edge (`SCV13`, `D65`): a `stack`, so the content keeps its
width and its wrap. The bar's node is `bar`.
*/
uint overlayBar(ref Builder b, in ScrollbarSpec spec, uint content, int track, out uint bar)
    @safe
{
    bar = scrollbar(b, spec, track);
    const lane = b.add(Widget(kind: WidgetKind.row,
        children: [b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow())), bar],
        width: SizeSpec.grow(), height: SizeSpec.fixed(track > 0 ? track : 0)));
    return b.add(Widget(kind: WidgetKind.stack, children: [content, lane],
        width: SizeSpec.grow(), height: b.nodes[content].height));
}

/// ditto — `body`'s bar (`barSpec`); its node becomes `body.barNode`.
uint overlayBar(ref Builder b, ref ScrollBody body, uint content, int track, size_t hitId)
    @safe
{
    uint bar;
    const stack = overlayBar(b, barSpec(body, hitId), content, track, bar);
    body.barNode = bar;
    return stack;
}

/**
One pointer event on `body`'s overlay bar, laid out at `track` (the bar
node's rect, in the event's units) — `SCV13`'s grab, for a consumer whose bar
is a widget: over the bar it hovers; a left press on it grabs, on the thumb
in place and elsewhere moving the thumb's middle there; a drag while held
moves the view at once, wherever the pointer strays; a release lets go. True
when the bar took the event.
*/
bool barPointer(ref ScrollBody body, in PointerEvent p, in Rect track) @safe pure nothrow @nogc
{
    import sparkles.input : PointerButton;
    import sparkles.ui.state : scrollbarThumb;

    const overflows = body.content > body.viewport;
    const over = overflows && p.action != PointerAction.leave && track.contains(p.pos);
    body.hover(over);
    const t = scrollbarThumb(body.content, body.viewport, body.motion.whole, track.height);
    const thumb = Rect(track.x, track.y + t.start, track.width, t.extent);
    if (body.held)
    {
        if (p.action == PointerAction.drag || p.action == PointerAction.move)
            body.barTo(body.bar.dragTo(p.pos.y, track, thumb, body.content, body.viewport));
        else if (p.action == PointerAction.release)
            body.bar.release();
        return true;
    }
    // A faded bar on a touch screen is not there to take (`SCV13`).
    if (p.action != PointerAction.press || p.button != PointerButton.left || !over
        || (body.touch && body.fadePercent == 0))
        return false;
    double pos = body.motion.pos;
    if (!body.bar.press(p.pos.x, p.pos.y, track, thumb, track.width, body.content,
            body.viewport, pos))
        return false;
    if (pos != body.motion.pos)
        body.barTo(pos);
    return true;
}

/// `SCV13`, `SCV14`: a body's overlay bar floats over its content — the
/// content keeps its width — lights under the pointer, grabs, drags the view
/// and lets go, and takes no hit while the content fits.
@("ui.scroll_body.overlayBarFloatsGrabsAndLetsGo")
@safe unittest
{
    import sparkles.input : Point, PointerButton;
    import sparkles.ui.layout : layout;

    ScrollBody body;
    body.content = 100;
    body.viewport = 10;
    body.adopt(TargetCapabilities.init, InputCapabilities.init);
    Builder b;
    const text = b.add(Widget(kind: WidgetKind.text, text: "x", width: SizeSpec.fixed(10),
        height: SizeSpec.fixed(10)));
    const root = overlayBar(b, body, text, 10, 42);
    auto tree = b.finish(root);
    const frames = layout(tree);
    assert(frames[text].rect.width == frames[root].rect.width, "the content keeps its width");
    const track = frames[body.barNode].rect;
    assert(track.width == 1 && track.x + 1 == frames[root].rect.width && tree.nodes[body.barNode].hitId == 42);

    static PointerEvent at(PointerAction a, int x, int y)
        => PointerEvent(a, a == PointerAction.press ? PointerButton.left : PointerButton.none,
            Point(x, y));
    assert(!barPointer(body, at(PointerAction.move, track.x, 5), track) && body.lit,
        "over the bar it lights");
    assert(barPointer(body, at(PointerAction.press, track.x, 8), track) && body.held,
        "a press on the track grabs");
    const jumped = body.motion.pos;
    assert(jumped > 0, "and moves the thumb's middle there");
    assert(barPointer(body, at(PointerAction.drag, 0, 2), track) && body.motion.pos < jumped,
        "held, a drag off the bar moves the view");
    assert(barPointer(body, at(PointerAction.release, 0, 2), track) && !body.held);
    assert(!barPointer(body, at(PointerAction.move, 0, 2), track) && !body.lit);

    body.content = 5;
    Builder fits;
    const small = fits.add(Widget(kind: WidgetKind.text, text: "x", height: SizeSpec.fixed(10)));
    cast(void) overlayBar(fits, body, small, 10, 42);
    assert(fits.nodes[body.barNode].hitId == 0, "content that fits takes no hit on the bar");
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

    /// Capture the touch `press` and begin dragging `body`. How the body
    /// moves and fades is its adopted target's (`ScrollBody.adopt`, `SCV14`),
    /// never the gesture's.
    void begin(ref ScrollBody body, in PointerEvent press, int rowUnits, double seconds)
        @safe pure nothrow @nogc
    {
        active_ = true;
        panning_ = false;
        press_ = press;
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

    TargetCapabilities px;
    px.subCellScroll = true;
    body.adopt(px, InputCapabilities(hover: false));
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

/// A pan moves the body as its target does (`SCV14`): a press under a mouse
/// on a cell target neither makes it a touch target nor gives it a glide.
@("ui.scroll_body.touchPanTakesTheAdoptedTarget")
@safe pure nothrow @nogc unittest
{
    import sparkles.input : Point;

    ScrollBody body;
    body.content = 100;
    body.viewport = 10;
    body.adopt(TargetCapabilities.init, InputCapabilities.init);
    TouchPan pan;
    pan.begin(body, PointerEvent(PointerAction.press, pos: Point(5, 50)), 10, 0);
    assert(!body.touch && body.motion.instant, "the capabilities decide, not the gesture");
    assert(body.expandPercent == 0 && body.fadePercent == 100);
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
