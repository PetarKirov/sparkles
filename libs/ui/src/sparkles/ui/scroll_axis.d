/**
One scroll axis, the way every scroller in every application scrolls
(`SCV14`, `docs/specs/ui/containers.md`): the `SCV12` motion, the `STM9` grab of
its bar and the `SCV13` bar's hover and fade, as one value.

A consumer feeds it input — wheel events, keys, a finger's drag, the bar's
pointer — and once a frame calls $(LREF ScrollAxis.tick) with the target's
capabilities. It reads back the whole rows layout scrolls by, the fraction a
pixel target paints, and the bar's presentation. What used to be each
consumer's choice is derived from the capabilities instead: a cell target, or
one that asks for reduced motion, steps whole rows at once; a target with hover
widens the bar under the pointer and lights it; one without fades it when the
content is still.
*/
module sparkles.ui.scroll_axis;

import std.math : exp, isFinite;

import sparkles.input : InputCapabilities, WheelEvent;
import sparkles.ui.components.chrome : ScrollbarView;
import sparkles.ui.components.scroll_view : ScrollbarAnim, ScrollExtents, ScrollPointer, ScrollView;
import sparkles.ui.scroll_motion : ScrollMotion;
import sparkles.ui.state : Axis, CaptureState, ScrollbarState;
import sparkles.ui.style : ScrollbarGlyphs;
import sparkles.ui.tokens : TargetCapabilities;

@safe:

/// One scroll axis (`SCV14`).
struct ScrollAxis
{
    /// The position, in content units, fraction included (`SCV12`). Until
    /// `adopt` says otherwise it is a cell target's, as
    /// `TargetCapabilities.init` is: whole units, at once.
    ScrollMotion motion = ScrollMotion(instant: true);
    /// The bar's grab (`STM9`); its `offset` mirrors the position's whole
    /// units while the bar is not held.
    ScrollbarState bar;
    /// The bar's hover easing and touch fade (`SCV13`).
    ScrollbarAnim anim;
    /// The content's and the viewport's extents, as last laid out.
    long content, viewport;

    private bool hoverTarget = true;
    private bool dragging;
    private double pointer = 0, sampledAt = 0, dragVelocity = 0;
    private double wheelVelocity = 0, wheelSampledAt = 0, wheelMovedAt = -double.infinity;

@safe pure nothrow @nogc:

    /// An axis travelling along `axis` (`y` for the usual right-edge bar).
    this(Axis axis)
    {
        bar = ScrollbarState(axis);
    }

    /**
    Takes the target's capabilities: what the motion and the bar do follows
    from them, never from the consumer. A target that cannot show a fraction,
    or that asks for reduced motion, jumps in whole units; one without hover
    shows the bar while the content moves and fades it after.
    */
    void adopt(in TargetCapabilities target, in InputCapabilities input)
    {
        motion.instant = !target.subCellScroll || target.reducedMotion;
        hoverTarget = input.hover;
    }

    /// The largest position.
    double limit() const => content > viewport ? content - viewport : 0;

    /// New extents, the position kept within them.
    void resize(long content, long viewport)
    {
        this.content = content;
        this.viewport = viewport;
        if (motion.pos > limit)
            motion.jumpTo(limit, limit);
    }

    /// The whole units layout scrolls by.
    long offset() const => motion.whole;

    /// The fraction past `offset` a pixel target paints; 0 on a cell one.
    float frac() const => motion.frac;

    /**
    A wheel event at `seconds`, the caller's monotonic clock (`INP26`): a
    precise scroll follows the fingers and flings when they lift
    (`WheelEvent.ends`), a notch eases. The platform's own inertia
    (`WheelEvent.momentum`) is ignored, so the view coasts once.
    */
    void wheel(in WheelEvent w, double seconds)
    {
        if (w.momentum)
            return;
        const rows = bar.axis == Axis.x ? w.exactX : w.exactY;
        if (!w.precise)
        {
            motion.nudge(rows, limit);
            shown();
            return;
        }
        if (w.begins)
        {
            motion.stop();
            wheelVelocity = 0;
            wheelSampledAt = seconds;
        }
        if (rows != 0)
        {
            const before = motion.pos;
            motion.drag(rows, limit);
            const dt = seconds - wheelSampledAt;
            if (seconds.isFinite && dt > 0)
            {
                const weight = 1 - exp(-dt / 0.04);
                wheelVelocity += ((motion.pos - before) / dt - wheelVelocity) * weight;
            }
            wheelSampledAt = seconds;
            wheelMovedAt = seconds;
        }
        shown();
        // Fingers that rested before lifting release without momentum.
        if (w.ends && seconds.isFinite && seconds - wheelMovedAt <= 0.1)
            motion.fling(wheelVelocity);
        if (w.ends)
            wheelVelocity = 0;
    }

    /// A key moved the view `units`: eased, or at once on an instant target.
    void by(double units)
    {
        motion.nudge(units, limit);
        shown();
    }

    /// Straight to `pos`, a jump (a search hit, a go-to line).
    void jumpTo(double pos)
    {
        motion.jumpTo(pos, limit);
        shown();
    }

    /// A finger took the content at `at` (the position's units): it follows
    /// exactly until `endDrag`.
    void beginDrag(double at, double seconds)
    {
        if (!at.isFinite || !seconds.isFinite)
            return;
        motion.stop();
        dragging = true;
        pointer = at;
        sampledAt = seconds;
        dragVelocity = 0;
        shown();
    }

    /// ditto, moved to `at`.
    void dragTo(double at, double seconds)
    {
        if (!dragging || !at.isFinite || !seconds.isFinite || at == pointer)
            return;
        const before = motion.pos;
        motion.drag(pointer - at, limit);
        const dt = seconds - sampledAt;
        if (dt > 0)
        {
            const weight = 1 - exp(-dt / 0.04);
            dragVelocity += ((motion.pos - before) / dt - dragVelocity) * weight;
            sampledAt = seconds;
        }
        pointer = at;
        shown();
    }

    /// ditto, lifted: it flings, unless the finger rested first.
    void endDrag(double seconds)
    {
        if (!dragging)
            return;
        dragging = false;
        if (seconds.isFinite && seconds >= sampledAt && seconds - sampledAt <= 0.1)
            motion.fling(dragVelocity);
        dragVelocity = 0;
    }

    /// ditto, taken away (the capture went elsewhere): no fling.
    void cancelDrag()
    {
        dragging = false;
        dragVelocity = 0;
    }

    /**
    The bar's pointer for one event (`STM9`, through the container-issued
    capture id, `STM11`): hover, a press on the thumb or the track, a drag, a
    release. A grab moves the position at once. `live` false — the content
    fits, or the bar is hidden — drops hover and any grab.
    */
    CaptureState pointerOnBar(CaptureState capture, size_t capId, bool live,
        in ScrollPointer p, in ScrollExtents e)
    {
        const before = bar.offset;
        bar = ScrollView.run(bar, capture, capId, live, p, motion.whole, e);
        if (bar.dragging || bar.offset != before)
            if (bar.offset != motion.whole)
            {
                motion.jumpTo(bar.offset, limit);
                shown();
            }
        return capture;
    }

    /**
    One frame of `dt` seconds: the motion advances, the bar eases toward
    wide under the pointer (or while held), and on a target without hover it
    fades once the content is still. True while anything needs another frame.
    */
    bool tick(float dt)
    {
        if (dragging)
            motion.drag(0, limit);
        const moving = !dragging && motion.step(dt, limit);
        bar = bar.scrolledTo(motion.whole);
        const caps = InputCapabilities(hover: hoverTarget);
        const wasPercent = anim.percent;
        anim.step(bar.expanded(caps), dt);
        const easing = anim.percent != wasPercent && anim.percent > 0.5f && anim.percent < 99.5f;
        if (hoverTarget)
            return moving || easing;
        anim.stepFade(moving || dragging || bar.dragging, dt);
        return moving || easing || anim.fading;
    }

    /// The bar's presentation (`SCV10`): its offset and fraction, how far it
    /// has widened, lit and held.
    ScrollbarView view(ScrollbarGlyphs glyphs = ScrollbarGlyphs.init, size_t hitId = 0) const
        => ScrollbarView(offset: motion.whole,
            expandPercent: cast(ubyte)(anim.percent < 0 ? 0 : anim.percent > 100 ? 100 : anim.percent),
            lit: bar.hovered || bar.dragging, glyphs: glyphs, hitId: hitId,
            held: bar.dragging, offsetFrac: motion.frac);

    /// How visible the bar is, 0–100 (`Scrollbar.fadePercent`).
    ubyte fadePercent() const => anim.fadePercent;

    // The content moved: a fading bar shows again.
    private void shown()
    {
        anim.stepFade(true, 0);
    }
}

version (unittest)
{
    import sparkles.ui.geometry : Point;

    private TargetCapabilities pixels() pure nothrow @nogc
    {
        TargetCapabilities t;
        t.subCellScroll = true;
        return t;
    }

    private WheelEvent notch(int rows) pure nothrow @nogc => WheelEvent(dy: rows);
}

/// A notch on a target that shows fractions glides: midway it leaves a
/// fraction for the content and the thumb alike, and it arrives whole. On a
/// cell target, or one that asks for reduced motion, the same notch jumps.
@("ui.scrollAxis.aNotchGlidesWhereFractionsShow")
@safe pure nothrow @nogc
unittest
{
    auto a = ScrollAxis(Axis.y);
    a.resize(100, 10);
    a.adopt(pixels(), InputCapabilities.init);
    a.wheel(notch(3), 0);
    assert(a.tick(0.05f), "mid-glide it wants frames");
    assert(a.frac > 0 && a.view.offsetFrac > 0, "the thumb slides by the fraction");
    foreach (_; 0 .. 60)
        cast(void) a.tick(1.0f / 60);
    assert(a.offset == 3 && a.frac == 0);

    auto cells = ScrollAxis(Axis.y);
    cells.resize(100, 10);
    cells.adopt(TargetCapabilities.init, InputCapabilities.init);
    cells.wheel(notch(3), 0);
    assert(cells.offset == 3 && cells.frac == 0, "a cell target jumps");

    auto calm = ScrollAxis(Axis.y);
    calm.resize(100, 10);
    auto reduced = pixels();
    reduced.reducedMotion = true;
    calm.adopt(reduced, InputCapabilities.init);
    calm.wheel(notch(3), 0);
    assert(calm.offset == 3 && calm.frac == 0, "and so does reduced motion");
}

/// Lifted fingers fling: a precise scroll that ends keeps moving after the
/// release, and stops at the edge.
@("ui.scrollAxis.liftedFingersFling")
@safe pure nothrow @nogc
unittest
{
    auto a = ScrollAxis(Axis.y);
    a.resize(1000, 10);
    a.adopt(pixels(), InputCapabilities.init);
    a.wheel(WheelEvent(dy: 0, fdy: 0.5f, precise: true, begins: true), 0);
    foreach (i; 1 .. 6)
        a.wheel(WheelEvent(dy: 0, fdy: 0.5f, precise: true), i * 0.01);
    a.wheel(WheelEvent(dy: 0, fdy: 0.5f, precise: true, ends: true), 0.06);
    const released = a.motion.pos;
    assert(a.tick(1.0f / 60) && a.motion.pos > released, "it coasts on");

    auto finger = ScrollAxis(Axis.y);
    finger.resize(1000, 10);
    finger.adopt(pixels(), InputCapabilities(hover: false));
    finger.beginDrag(50, 0);
    foreach (i; 1 .. 6)
        finger.dragTo(50 - i * 2, i * 0.01);
    finger.endDrag(0.05);
    const lifted = finger.motion.pos;
    assert(finger.tick(1.0f / 60) && finger.motion.pos > lifted, "a finger flings too");
}

/// Under a pointer the bar widens and is lit, held it is pressed; on a
/// target without hover it stays wide and fades when the content is still.
@("ui.scrollAxis.theBarWidensLightsAndFades")
@safe pure nothrow @nogc
unittest
{
    const e = ScrollExtents(content: 100, viewport: 10, track: 100, minExtent: 4);
    auto a = ScrollAxis(Axis.y);
    a.resize(100, 10);
    a.adopt(pixels(), InputCapabilities.init);
    CaptureState capture;
    assert(a.view.expandPercent == 0 && !a.view.lit);
    capture = a.pointerOnBar(capture, 7, true, ScrollPointer(over: true, trackPos: 50), e);
    cast(void) a.tick(0.05f);
    assert(a.view.expandPercent > 0 && a.view.lit, "hovered, it widens and lights");
    capture = a.pointerOnBar(capture, 7, true,
        ScrollPointer(over: true, pressed: true, trackPos: 80), e);
    assert(a.view.held, "held, it is pressed");
    assert(a.offset > 0, "a press on the track moves the view at once");
    capture = a.pointerOnBar(capture, 7, true, ScrollPointer(released: true), e);
    capture = a.pointerOnBar(capture, 7, true, ScrollPointer(), e);
    foreach (_; 0 .. 30)
        cast(void) a.tick(1.0f / 30);
    assert(a.view.expandPercent == 0 && !a.view.lit && !a.view.held, "and back");

    auto touch = ScrollAxis(Axis.y);
    touch.resize(100, 10);
    touch.adopt(pixels(), InputCapabilities(hover: false));
    touch.by(5);
    foreach (_; 0 .. 30)
        cast(void) touch.tick(1.0f / 30);
    assert(touch.view.expandPercent == 100, "a touch target's bar stays wide");
    foreach (_; 0 .. 60)
        cast(void) touch.tick(1.0f / 30);
    assert(touch.fadePercent == 0, "and fades once the content is still");
}
