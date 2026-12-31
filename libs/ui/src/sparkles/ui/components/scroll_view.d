/**
The scroll container (`SCV1`–`SCV3`, `SCV6`): one scrollable viewport's
whole scrolling interaction as $(B one value) — both axes' STM9 machines,
the px hover-expand easings, and the per-frame transition that owns
liveness, hover, clamping and the STM11 capture protocol. The application
supplies geometry and reads offsets back; it never runs a grab.

Before this, every pane assembled the same orchestration by hand — sync
the machine from the pane's offset, hit-test the hit zone, gate the press
on `capture.available`, route the drag by the machine's flag, release on
button-up, ease the width — once per axis, per pane, per backend. The
`ScrollView` is that orchestration written once. Offsets are content
units, so the SAME value serves a cell backend and a px backend: only
`ScrollPointer.trackPos` and `ScrollExtents.track` are in backend space.

The container does NOT route: which pane a wheel or pointer event belongs
to stays with the workspace/dock composition (`DCK7`/`DCK13`); a host
feeds this value only events it already routed here.
*/
module sparkles.ui.components.scroll_view;

import sparkles.base.term_control : PointerShape;
import sparkles.input : InputCapabilities, PointerAction, PointerButton, WheelEvent,
    PointerEvent;
import sparkles.ui.geometry : Point, Rect;
import sparkles.ui.scroll_axis : ScrollAxis;
import sparkles.ui.state : CaptureState, Axis, ScrollbarState;
import sparkles.ui.tokens : TargetCapabilities;

@safe:

/// The backend-neutral hover-expand animation state: a semantic percentage,
/// never a device width. Pixel backends resolve it against their cell extent;
/// cell backends threshold it through `scrollbarCellCount`.
struct ScrollbarAnim
{
    float percent = 0.0f;

    /// Eases `percent` toward idle (0) or expanded (100) at the shared 15/s rate.
    void step(bool expanded, float dt) pure nothrow @nogc
    {
        const target = expanded ? 100.0f : 0.0f;
        percent += (target - percent) * 15.0f * dt;
        if (percent < 0)
            percent = 0;
        if (percent > 100)
            percent = 100;
    }

    /// `percent` as `Scrollbar.expandPercent`, clamped to 0–100.
    ubyte percentByte() const pure nothrow @nogc
        => cast(ubyte)(percent < 0 ? 0 : percent > 100 ? 100 : percent);

    /// Transitional/device-backend resolution of the semantic percentage.
    float extent(float idle, float expanded) const pure nothrow @nogc
        => idle + (expanded - idle) * percent / 100.0f;

    /**
    The touch fade (`SCV13`): how visible the bar is, 0–100. A target with
    no hover has nothing to reveal the bar on demand, so it shows while the
    content moves or the thumb is held, and fades out `fadeAfter` seconds
    after both stop — the overlay bar Android and iOS draw. A target with
    hover keeps it (`visible` 100).
    */
    float visible = 100;
    /// ditto
    float idleFor = 0;
    /// Seconds an idle bar stays before it fades, and how long the fade takes.
    enum float fadeAfter = 0.8f, fadeSeconds = 0.25f;

    /// One frame of the fade: `active` while the content moved this frame
    /// or the thumb is held.
    void stepFade(bool active, float dt) pure nothrow @nogc
    {
        if (active)
        {
            visible = 100;
            idleFor = 0;
            return;
        }
        idleFor += dt;
        if (idleFor > fadeAfter)
            visible -= 100 * dt / fadeSeconds;
        if (visible < 0)
            visible = 0;
    }

    /// Whether the fade still needs frames.
    bool fading() const pure nothrow @nogc => visible > 0 && visible < 100
        || (visible == 100 && idleFor > 0 && idleFor <= fadeAfter);

    /// `visible` as `Scrollbar.fadePercent`.
    ubyte fadePercent() const pure nothrow @nogc
        => cast(ubyte)(visible < 0 ? 0 : visible > 100 ? 100 : visible);
}

/**
The overlay scrollbar's pointer half (`SCV13`): a vertical bar drawn in a
viewport's right inset, taking no content column, that a pointer can grab.

Geometry is the caller's — the backend resolves the track and thumb in its
pixels (`scrollbarRailPx` on the window) and hands them in, so what is hit is
what was painted. A finger is wider than a rail, so a press counts anywhere
in a band `zone` pixels wide along the track's outer edge (44 dp, `TOK11`);
on the thumb it grabs in place, elsewhere on the band it jumps the thumb's
middle there. While grabbed, the pointer's travel maps onto the position.
*/
struct OverlayBar
{
    /// The hover/fade animation (`ScrollbarAnim.stepFade` for touch).
    ScrollbarAnim anim;
    /// A pointer holds the thumb.
    bool grabbed;
    /// Where in the thumb it was taken, in pixels.
    int grabAt;

@safe pure nothrow @nogc:

    /// Whether (`x`, `y`) is in the grab band of a bar whose track is `track`
    /// (its right edge being the band's).
    static bool inZone(int x, int y, in Rect track, int zone)
        => track.height > 0 && y >= track.y && y < track.y + track.height
            && x < track.x + track.width && x >= track.x + track.width - zone;

    /**
    A press at (`x`, `y`): grabs and returns `true` when it is in the band.
    On the thumb it grabs in place; elsewhere the thumb's middle moves under
    the pointer, and the new position comes back through `pos`.
    */
    bool press(int x, int y, in Rect track, in Rect thumb, int zone,
        long content, long viewport, ref double pos)
    {
        if (!inZone(x, y, track, zone))
            return false;
        grabbed = true;
        if (y >= thumb.y && y < thumb.y + thumb.height)
            grabAt = y - thumb.y;
        else
        {
            grabAt = thumb.height / 2;
            pos = dragTo(y, track, thumb, content, viewport);
        }
        anim.stepFade(true, 0);
        return true;
    }

    /// The position a grabbed thumb dragged to `y` puts the view at.
    double dragTo(int y, in Rect track, in Rect thumb, long content, long viewport) const
    {
        const span = track.height - thumb.height;
        const most = content - viewport;
        if (span <= 0 || most <= 0)
            return 0;
        double t = cast(double)(y - grabAt - track.y) / span;
        t = t < 0 ? 0 : (t > 1 ? 1 : t);
        return t * most;
    }

    /// The pointer let go.
    void release()
    {
        grabbed = false;
    }

    /// How expanded to draw it (`Scrollbar.expandPercent`): fully when
    /// `wide`, else as far as hovering has eased it (`anim.step`).
    ubyte expandPercent(bool wide) const
        => wide ? 100 : cast(ubyte)(anim.percent < 0 ? 0 : anim.percent > 100 ? 100 : anim.percent);
}

@("ui.scroll_view.overlayBar.aWideBandGrabsAndMapsTravel")
@safe pure nothrow @nogc
unittest
{
    // A 4 px rail at x 196..200 over a 400 px track; the thumb is 40 px.
    const track = Rect(196, 0, 4, 400);
    const thumb = Rect(196, 180, 4, 40);
    OverlayBar bar;
    double pos = 45;
    assert(!bar.press(100, 190, track, thumb, 44, 100, 10, pos), "outside the band");
    assert(bar.press(170, 190, track, thumb, 44, 100, 10, pos) && pos == 45,
        "on the thumb, 30 px off the rail: grabbed in place");
    assert(bar.grabAt == 10);
    assert(bar.dragTo(10, track, thumb, 100, 10) == 0);
    assert(bar.dragTo(370, track, thumb, 100, 10) == 90);
    bar.release();
    assert(bar.press(199, 0, track, thumb, 44, 100, 10, pos) && pos == 0,
        "the track jumps the thumb's middle to the pointer, clamped");
}

@("ui.scroll_view.overlayBar.aSecondClickWhereTheThumbLandedHoldsIt")
@safe pure nothrow @nogc
unittest
{
    // Jump to the spot: the thumb's middle lands under the pointer, so the
    // next press there is on the thumb and grabs it where it is.
    const track = Rect(196, 0, 4, 400);
    OverlayBar bar;
    double pos = 0;
    assert(bar.press(198, 300, track, Rect(196, 0, 4, 40), 44, 100, 10, pos));
    bar.release();
    // Where `pos` puts the thumb: 360 px of travel over 90 rows.
    const start = cast(int)(pos / 90 * 360);
    const landed = Rect(196, start, 4, 40);
    assert(300 >= landed.y && 300 < landed.y + landed.height, "under the pointer");
    const before = pos;
    assert(bar.press(198, 300, track, landed, 44, 100, 10, pos));
    assert(pos == before && bar.grabAt == 300 - landed.y, "held, not moved");
}

@("ui.scroll_view.scrollbarAnim.touchFadeShowsWhileMovingThenFades")
@safe pure nothrow @nogc
unittest
{
    ScrollbarAnim a;
    a.visible = 0;
    a.stepFade(true, 0.016f);
    assert(a.fadePercent == 100, "moving shows it at once");
    foreach (_; 0 .. 40) // 0.64 s idle: still shown
        a.stepFade(false, 0.016f);
    assert(a.fadePercent == 100 && a.fading);
    foreach (_; 0 .. 40) // past 0.8 s, then a 0.25 s fade
        a.stepFade(false, 0.016f);
    assert(a.fadePercent == 0 && !a.fading);
}

/// The pointer input one axis consumes for one frame (`SCV3`) —
/// backend-neutral: the host derives it from its pointer source (the
/// folded frame input on the GPU host, decoded events on the terminal)
/// and its own hit-zone geometry.
struct ScrollPointer
{
    bool over;     /// the pointer is inside the bar's hit zone
    bool thumb;    /// the backend-confirmed painted handle contains the press
    bool pressed;  /// the primary button went down this frame
    bool released; /// the primary button came up this frame
    int trackPos;  /// pointer position along the track, in track units
}

/// The extents one axis scrolls over (`SCV2`): content and viewport in
/// content units, the track length in the backend's track units, and the
/// smallest grabbable thumb.
struct ScrollExtents
{
    long content;
    long viewport;
    int track;
    int minExtent = 1;
}

/// One axis' content-space extents and device-space scrollbar policy.
///
/// `content`/`viewport` are content units. `gutter` and `minExtent` are in
/// this axis' track units: cells for a terminal layout, pixels for a window
/// layout. Keeping them per axis is intentional — a document may use pixels
/// vertically and cells horizontally without either axis losing precision.
struct ScrollAreaAxis
{
    long content;
    long viewport;
    int gutter;
    int minExtent = 1;
}

/**
One scrollable rectangle before its reserved gutters are carved (`SCV7`).

The rectangle's x coordinates are horizontal track units and its y coordinates
are vertical track units. That makes mixed-unit panes explicit rather than
pretending both axes have the same resolution.
*/
struct ScrollArea
{
    Rect rect;
    ScrollAreaAxis v;
    ScrollAreaAxis h;
    /**
    The bars overlay the content (`SCV13`): each track lies over the
    content's edge instead of in a gutter carved from it, so the content
    keeps the whole rectangle and a bar costs it no column.
    */
    bool overlay;
}

/**
Continuous near-edge autoscroll policy (`SCV8`).

`band` is the hot inset on every edge of the content viewport. Inside its
dead centre the answer is zero; crossing into a band ramps linearly to
`maxRate`, and positions at or beyond the edge saturate. Axes are independent,
so a diagonal drag can scroll both. The result is in content units for this
tick; the owning `ScrollView` performs the end clamp.
*/
struct AutoScroll
{
    int band = 3;
    float maxRate = 60.0f;

    Point tick(in Rect content, in Point pointer, float dt) const
        pure nothrow @nogc
    {
        if (band <= 0 || maxRate <= 0 || dt <= 0 || content.empty)
            return Point.init;

        static float deflection(int p, int lo, int hi, int band)
            pure nothrow @nogc
        {
            if (p < lo)
                return -1;
            if (p >= hi)
                return 1;
            const leftEnd = lo + band;
            const rightStart = hi - band;
            if (p < leftEnd)
                return -cast(float)(leftEnd - p) / band;
            if (p >= rightStart)
                return cast(float)(p - rightStart + 1) / band;
            return 0;
        }
        static int rounded(float v) pure nothrow @nogc
            => v > 0 ? cast(int)(v + 0.5f)
                : v < 0 ? cast(int)(v - 0.5f) : 0;

        const bx = band < content.width ? band : content.width;
        const by = band < content.height ? band : content.height;
        return Point(
            rounded(deflection(pointer.x, content.x, content.right, bx)
                * maxRate * dt),
            rounded(deflection(pointer.y, content.y, content.bottom, by)
                * maxRate * dt),
        );
    }
}

/**
The one resolved geometry value painters and pointer routing share (`SCV7`).

The vertical gutter is carved from the right for the full height. The
horizontal gutter is then carved from the bottom of the remainder, so the
bottom-right corner belongs to the vertical bar. Gutters remain reserved when
an axis is dormant; liveness controls interaction and painting, not reflow.
An overlaid area (`ScrollArea.overlay`, `SCV13`) places the same tracks over
the content's edges and carves nothing: `content` is the whole rectangle.
*/
struct ScrollLayout
{
    Rect content;
    Rect vTrack;
    Rect hTrack;
    bool vLive;
    bool hLive;
    ScrollExtents vExtents;
    ScrollExtents hExtents;

pure nothrow @nogc:

    /// Converts a pointer event through the exact vertical track painters use.
    ScrollPointer vPointer(in PointerEvent p) const
        => barPointer(p, vTrack, Axis.y, vLive);

    /// ditto for the horizontal track.
    ScrollPointer hPointer(in PointerEvent p) const
        => barPointer(p, hTrack, Axis.x, hLive);
}

/**
One axis' pointer input against $(B any) track rect (`SCV11`).

$(LREF ScrollLayout)'s `vPointer`/`hPointer` are the two bindings of this to a
frame's own reserved lanes. A bar the caller placed elsewhere — on a panel
border, in an overlay band, in a contextual gizmo — passes the rect it was
$(I painted) at instead, recovered by its `Widget.key` through
$(REF rectOfKey, sparkles,ui,state). That is what keeps arbitrary placement
honest rather than a special case: the hit zone is derived from the frames the
painter used, so it cannot drift from the drawing (`IXR27`), and the backends
already resolve the thumb from the same rect.
*/
ScrollPointer barPointer(in PointerEvent p, in Rect track, Axis axis,
    bool live) pure nothrow @nogc
{
    const primary = p.button == PointerButton.left;
    const vertical = axis == Axis.y;
    return ScrollPointer(
        over: live && p.action != PointerAction.leave
            && track.contains(p.pos),
        pressed: primary && p.action == PointerAction.press,
        released: primary && p.action == PointerAction.release,
        trackPos: vertical ? p.pos.y - track.y : p.pos.x - track.x,
    );
}

/// Resolves one area's content and both reserved scrollbar tracks (`SCV7`).
ScrollLayout scrollLayout(in ScrollArea area) pure nothrow @nogc
{
    static int reserve(int requested, int available)
        pure nothrow @nogc
    {
        if (requested <= 0 || available <= 0)
            return 0;
        return requested < available ? requested : available;
    }

    const vg = reserve(area.v.gutter, area.rect.width);
    const hg = reserve(area.h.gutter, area.rect.height);
    const contentW = area.rect.width - vg;
    const contentH = area.rect.height - hg;
    const vTrack = Rect(area.rect.right - vg, area.rect.y,
        vg, area.rect.height);
    const hTrack = Rect(area.rect.x, area.rect.bottom - hg,
        contentW, hg);
    const vExtents = ScrollExtents(area.v.content, area.v.viewport,
        vTrack.height, area.v.minExtent);
    const hExtents = ScrollExtents(area.h.content, area.h.viewport,
        hTrack.width, area.h.minExtent);
    return ScrollLayout(
        content: area.overlay ? area.rect
            : Rect(area.rect.x, area.rect.y, contentW, contentH),
        vTrack: vTrack,
        hTrack: hTrack,
        vLive: area.v.content > area.v.viewport && vTrack.width > 0
            && vTrack.height > 0,
        hLive: area.h.content > area.h.viewport && hTrack.width > 0
            && hTrack.height > 0,
        vExtents: vExtents,
        hExtents: hExtents,
    );
}

/**
One scrollable viewport (`SCV1`). Owned by the scrollable $(B model), not
by a host: both backends step the same value, so the machines cannot fork
per target.
*/
struct ScrollView
{
    /**
    Each axis as the one `SCV14` value (`SA2`): its bar's grab, its hover
    easing and fade, and its motion. `v`/`h` and `vAnim`/`hAnim` are views of
    them, so a consumer that drives the bars as before keeps working, and one
    that $(LREF adopt)s its target and feeds $(LREF wheelV) glides by the
    pixel where the target can show it.
    */
    ScrollAxis vAxis = ScrollAxis(Axis.y);
    /// ditto
    ScrollAxis hAxis = ScrollAxis(Axis.x);

pure nothrow @nogc:

    /// A view whose bars start as `v` and `h` (the gallery's specimens).
    this(ScrollbarState v, ScrollbarState h = ScrollbarState(Axis.x))
    {
        vAxis = ScrollAxis(Axis.y);
        hAxis = ScrollAxis(Axis.x);
        vAxis.bar = v;
        hAxis.bar = h;
        vAxis.motion.jumpTo(v.offset, double.max);
        hAxis.motion.jumpTo(h.offset, double.max);
    }

    /// The vertical bar's machine (`STM9`): the vertical axis's bar.
    ref inout(ScrollbarState) v() inout return => vAxis.bar;
    /// ditto, horizontal.
    ref inout(ScrollbarState) h() inout return => hAxis.bar;
    /// The vertical bar's hover easing (`SCV13`): the vertical axis's.
    ref inout(ScrollbarAnim) vAnim() inout return => vAxis.anim;
    /// ditto, horizontal.
    ref inout(ScrollbarAnim) hAnim() inout return => hAxis.anim;

    /**
    Takes the target's capabilities for both axes (`SCV14`): a target that
    can show a fraction glides, a cell one or one asking for reduced motion
    jumps whole units; one without hover fades its bars when still.
    */
    void adopt(in TargetCapabilities target, in InputCapabilities input)
    {
        vAxis.adopt(target, input);
        hAxis.adopt(target, input);
    }

    /**
    A routed wheel event at `seconds` (the caller's monotonic clock) on the
    vertical axis (`SCV14`): a notch eases and a precise scroll follows and
    flings where the target shows fractions, and both jump whole units on a
    cell target. `v.offset` reads back the whole units at once; the
    fraction is $(LREF fracV), and $(LREF tick) moves the rest.
    */
    void wheelV(in WheelEvent w, double seconds, in ScrollExtents e)
    {
        take(vAxis, e);
        vAxis.wheel(w, seconds);
        mirror(vAxis);
    }

    /// ditto, horizontal.
    void wheelH(in WheelEvent w, double seconds, in ScrollExtents e)
    {
        take(hAxis, e);
        hAxis.wheel(w, seconds);
        mirror(hAxis);
    }

    /// A key moved the vertical axis `units`: eased, or at once (`SCV14`).
    void byV(double units, in ScrollExtents e)
    {
        take(vAxis, e);
        vAxis.by(units);
        mirror(vAxis);
    }

    /// ditto, horizontal.
    void byH(double units, in ScrollExtents e)
    {
        take(hAxis, e);
        hAxis.by(units);
        mirror(hAxis);
    }

    /// A press while the content glides: both axes stop on a whole unit.
    void settle()
    {
        settleAxis(vAxis);
        settleAxis(hAxis);
    }

    private static void settleAxis(ref ScrollAxis a)
    {
        // A bar moved since by something else shows nothing of the glide.
        if (a.offset != a.bar.offset)
            return;
        a.settle();
        mirror(a);
    }

    /**
    One frame of `dt` seconds (`SCV14`): each axis's glide or fling, coming
    to rest on a whole unit, and its bar's hover easing (or touch fade) from
    the capabilities $(LREF adopt) took. Something that moved `v.offset` or
    `h.offset` since (a grab, `wheeledV`, a reveal) is where the axis takes
    up from. True while another frame is wanted.
    */
    bool tick(float dt, in ScrollExtents ve, in ScrollExtents he)
    {
        take(vAxis, ve);
        take(hAxis, he);
        const vm = vAxis.tickRows(dt);
        const hm = hAxis.tickRows(dt);
        return vm || hm;
    }

    /// ditto, with the extents of the layout paint and hit share.
    bool tick(float dt, in ScrollLayout layout)
        => tick(dt, layout.vExtents, layout.hExtents);

    /// The fraction past `v.offset` a pixel target paints the content and
    /// the thumb at (`LAY7`); 0 on a cell target.
    float fracV() const => vAxis.offset == v.offset ? vAxis.frac : 0;

    /// ditto, horizontal.
    float fracH() const => hAxis.offset == h.offset ? hAxis.frac : 0;

    // The axis takes up from the bar's offset, within `e`.
    private static void take(ref ScrollAxis a, in ScrollExtents e)
    {
        a.resize(e.content, e.viewport);
        a.follow(a.bar.offset);
    }

    // The bar mirrors the axis's whole units.
    private static void mirror(ref ScrollAxis a)
    {
        a.bar = a.bar.scrolledTo(a.offset);
    }

    /// `offset` clamped into `[0, content − viewport]` (`SCV2`).
    static long clampOffset(long offset, long content, long viewport)
    {
        const max = content > viewport ? content - viewport : 0;
        return offset < 0 ? 0 : (offset > max ? max : offset);
    }

    /**
    One frame of one axis: sync from the pane's `offset` (clamped), hover
    from the host's hit test, then the whole press-grab-drag-release
    interaction gated through the container-issued capture id. A press
    takes the capture; button-up ends the grab (the host's central
    `capture.released()` frees ownership). When `live` is false — the
    content fits, or an input mode suppresses the bar — the axis drops
    hover and any grab. Read the result back from `v.offset` / `h.offset`.
    */
    CaptureState stepV(CaptureState capture, size_t capId, bool live,
        in ScrollPointer p, long offset, in ScrollExtents e)
    {
        v = run(v, capture, capId, live, p, offset, e);
        return capture;
    }

    /// ditto
    CaptureState stepH(CaptureState capture, size_t capId, bool live,
        in ScrollPointer p, long offset, in ScrollExtents e)
    {
        h = run(h, capture, capId, live, p, offset, e);
        return capture;
    }

    /// One vertical step consuming the exact layout used for paint and hit.
    CaptureState stepV(CaptureState capture, size_t capId,
        in PointerEvent p, long offset, in ScrollLayout layout)
    {
        return stepV(capture, capId, layout.vLive, layout.vPointer(p),
            offset, layout.vExtents);
    }

    /// ditto for the horizontal axis.
    CaptureState stepH(CaptureState capture, size_t capId,
        in PointerEvent p, long offset, in ScrollLayout layout)
    {
        return stepH(capture, capId, layout.hLive, layout.hPointer(p),
            offset, layout.hExtents);
    }

    /// A routed wheel/keys scroll in content units, clamped (`SCV3`).
    /// (Routing itself is the composition's job, `DCK7`.)
    void wheeledV(long delta, in ScrollExtents e)
    {
        v = v.scrolledTo(clampOffset(v.offset + delta, e.content, e.viewport));
    }

    /// ditto
    void wheeledH(long delta, in ScrollExtents e)
    {
        h = h.scrolledTo(clampOffset(h.offset + delta, e.content, e.viewport));
    }

    /// Eases the px extents toward expanded/idle per the axis' state and
    /// the target's declared capabilities (`IXB10`) — no-hover targets
    /// stay permanently expanded.
    void easeV(in InputCapabilities caps, float dt)
    {
        vAnim.step(v.expanded(caps), dt);
    }

    /// ditto
    void easeH(in InputCapabilities caps, float dt)
    {
        hAnim.step(h.expanded(caps), dt);
    }

    /// `true` while either axis owns the pointer. Hosts composing shapes
    /// need grab and hover apart, because a grab outranks every hover —
    /// including one belonging to a different affordance (`DCK9`).
    bool grabbing() const => v.dragging || h.dragging;

    /// The one pointer shape this viewport wants (`SCV6`): a live grab
    /// outranks hover, vertical outranks horizontal on ties.
    PointerShape shape() const
        => v.dragging ? v.shape()
            : h.dragging ? h.shape()
                : v.hovered ? v.shape()
                    : h.hovered ? h.shape() : PointerShape.default_;

    package(sparkles.ui) static ScrollbarState run(ScrollbarState bar,
        ref CaptureState capture, size_t capId, bool live,
        in ScrollPointer p, long offset, in ScrollExtents e)
    {
        if (!live)
            // An outer container may own the painted bar while this view still
            // consumes row pointer events. Keep its shadow machine synced so
            // the pointer path cannot write a stale pre-scroll offset back.
            return bar.scrolledTo(clampOffset(offset, e.content, e.viewport))
                .hoveredNow(false).released();
        // Hover is capture-gated like the press (STM11): while another
        // affordance owns the pointer — a different bar's drag straying
        // over this one — the crossing is not a hover, so no bar lights
        // its expand feedback mid-drag but the one being dragged.
        bar = bar.scrolledTo(clampOffset(offset, e.content, e.viewport))
            .hoveredNow((p.over && capture.available(capId)) || bar.dragging);
        if (p.over && p.pressed && capture.available(capId))
        {
            bar = p.thumb ? bar.pressedThumb(p.trackPos, e.content,
                e.viewport, e.track, e.minExtent)
                : bar.pressed(p.trackPos, e.content, e.viewport, e.track,
                    e.minExtent);
            capture = capture.capturedBy(capId);
        }
        else if (bar.dragging)
            bar = p.released
                ? bar.released()
                : bar.dragged(p.trackPos, e.content, e.viewport, e.track,
                    e.minExtent);
        return bar;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

@("ui.scrollView.animationIsSemanticPercent")
@safe pure nothrow @nogc
unittest
{
    ScrollbarAnim a;
    a.step(true, 1.0f / 60);
    assert(a.percent > 0 && a.percent < 100);
    assert(a.extent(2, 14) > 2 && a.extent(2, 14) < 14);
    a.step(true, 1);
    assert(a.percent == 100, "large frame deltas saturate at expanded");
    a.step(false, 1);
    assert(a.percent == 0, "large frame deltas saturate at idle");
}

@("ui.scrollView.layoutIsThePaintAndHitAuthority")
@safe pure nothrow @nogc
unittest
{
    import sparkles.input : Point;

    const area = ScrollArea(
        rect: Rect(10, 20, 40, 15),
        v: ScrollAreaAxis(content: 200, viewport: 13, gutter: 2,
            minExtent: 4),
        h: ScrollAreaAxis(content: 80, viewport: 38, gutter: 1,
            minExtent: 3),
    );
    const frame = scrollLayout(area);

    assert(frame.content == Rect(10, 20, 38, 14));
    assert(frame.vTrack == Rect(48, 20, 2, 15),
        "the vertical bar owns the bottom-right corner");
    assert(frame.hTrack == Rect(10, 34, 38, 1));
    assert(frame.vLive && frame.hLive);
    assert(frame.vExtents == ScrollExtents(200, 13, 15, 4));
    assert(frame.hExtents == ScrollExtents(80, 38, 38, 3));

    const vp = frame.vPointer(PointerEvent(
        action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(49, 27)));
    assert(vp.over && vp.pressed && vp.trackPos == 7);
    const hp = frame.hPointer(PointerEvent(
        action: PointerAction.drag,
        button: PointerButton.left,
        pos: Point(17, 34)));
    assert(hp.over && !hp.pressed && hp.trackPos == 7);
}

@("ui.scrollView.layoutReservesDormantGutters")
@safe pure nothrow @nogc
unittest
{
    const area = ScrollArea(
        rect: Rect(0, 0, 8, 4),
        v: ScrollAreaAxis(content: 3, viewport: 3, gutter: 2),
        h: ScrollAreaAxis(content: 6, viewport: 6, gutter: 1),
    );
    const frame = scrollLayout(area);
    assert(!frame.vLive && !frame.hLive);
    assert(frame.content == Rect(0, 0, 6, 3),
        "liveness never makes neighboring content reflow");
    assert(frame.vTrack == Rect(6, 0, 2, 4));
    assert(frame.hTrack == Rect(0, 3, 6, 1));
}

@("ui.scrollView.layoutClampsOversizedGutters")
@safe pure nothrow @nogc
unittest
{
    const frame = scrollLayout(ScrollArea(
        rect: Rect(4, 5, 2, 1),
        v: ScrollAreaAxis(content: 10, viewport: 1, gutter: 9),
        h: ScrollAreaAxis(content: 10, viewport: 1, gutter: 9),
    ));
    assert(frame.content == Rect(4, 5, 0, 0));
    assert(frame.vTrack == Rect(4, 5, 2, 1));
    assert(frame.hTrack == Rect(4, 5, 0, 1));
    assert(frame.vLive && !frame.hLive);
}

@("ui.scrollView.grabLifecycleWithCapture")
@safe pure nothrow @nogc
unittest
{
    // 400 rows in a 100-row viewport over a 400-unit track: 1 track unit
    // per row, so positions map 1:1 and the math is readable.
    const e = ScrollExtents(content: 400, viewport: 100, track: 400);
    ScrollView sv;
    CaptureState cap;
    enum id = 7;

    // A press on the track jumps the leading edge and takes the capture.
    cap = sv.stepV(cap, id, true,
        ScrollPointer(over: true, pressed: true, trackPos: 200), 0, e);
    assert(sv.v.dragging);
    assert(!cap.available(3)); // some other affordance may not act
    assert(cap.available(id)); // already mine

    // The drag tracks wherever the pointer strays; over is irrelevant now.
    cap = sv.stepV(cap, id, true,
        ScrollPointer(over: false, trackPos: 300), sv.v.offset, e);
    const grabbed = sv.v.offset;
    assert(sv.v.dragging && grabbed > 0);

    // Button-up ends the grab; the host frees the capture centrally.
    cap = sv.stepV(cap, id, true,
        ScrollPointer(over: false, released: true, trackPos: 300),
        sv.v.offset, e);
    cap = cap.released();
    assert(!sv.v.dragging && sv.v.offset == grabbed);
    assert(cap.isFree);
}

@("ui.scrollView.livenessAndClamp")
@safe pure nothrow @nogc
unittest
{
    const e = ScrollExtents(content: 50, viewport: 100, track: 100);
    ScrollView sv;
    CaptureState cap;

    // Content fits: not live — hover and grabs drop, presses do nothing.
    sv.h = sv.h.hoveredNow(true);
    cap = sv.stepH(cap, 1, false,
        ScrollPointer(over: true, pressed: true, trackPos: 10), 0, e);
    assert(!sv.h.hovered && !sv.h.dragging && cap.isFree);

    // The synced offset clamps into [0, content − viewport] (SCV2).
    const wide = ScrollExtents(content: 300, viewport: 100, track: 100);
    cap = sv.stepH(cap, 1, true, ScrollPointer(), 999, wide);
    assert(sv.h.offset == 200);
    assert(ScrollView.clampOffset(-5, 300, 100) == 0);

    // A routed wheel scroll clamps the same way (SCV3).
    sv.wheeledH(1000, wide);
    assert(sv.h.offset == 200);
    sv.wheeledH(-1000, wide);
    assert(sv.h.offset == 0);
}

@("ui.scrollView.captureArbitration")
@safe pure nothrow @nogc
unittest
{
    // While another affordance owns the pointer, a press over the bar must
    // not grab — the negation-chain bug made unrepresentable (STM11).
    const e = ScrollExtents(content: 400, viewport: 100, track: 400);
    ScrollView sv;
    auto cap = CaptureState().capturedBy(99);
    cap = sv.stepV(cap, 7, true,
        ScrollPointer(over: true, pressed: true, trackPos: 200), 0, e);
    assert(!sv.v.dragging && sv.v.offset == 0);
    // Nor is the crossing a HOVER: a foreign drag straying over the bar
    // must not light its expand feedback.
    assert(!sv.v.hovered);
    // With the pointer free again, the same crossing hovers normally.
    cap = CaptureState();
    cap = sv.stepV(cap, 7, true, ScrollPointer(over: true), 0, e);
    assert(sv.v.hovered);
}

@("ui.scrollView.foreignDragCrossesQuietly")
@safe pure nothrow @nogc
unittest
{
    // The reported pairing, both directions: a DOCUMENT bar and a FENCE
    // bar share one pointer. Dragging either must leave the other inert —
    // no hover feedback, no grab, no movement — until release frees the
    // pointer again.
    const e = ScrollExtents(content: 400, viewport: 100, track: 400);
    ScrollView doc, fence;
    CaptureState cap;
    enum docId = 1, fenceId = 2;

    // The fence bar grabs.
    cap = fence.stepV(cap, fenceId, true,
        ScrollPointer(over: true, pressed: true, trackPos: 100), 0, e);
    assert(fence.v.dragging);

    // The drag strays over the document bar (hosts step every bar each
    // frame): the doc bar sees `over`, but the crossing is not a hover,
    // not a press, not a move.
    cap = doc.stepV(cap, docId, true,
        ScrollPointer(over: true, pressed: false, trackPos: 300), 0, e);
    assert(!doc.v.hovered && !doc.v.dragging && doc.v.offset == 0);

    // Even a press mid-stray does nothing (a well-formed stream cannot
    // press without a release, but the machine must not care).
    cap = doc.stepV(cap, docId, true,
        ScrollPointer(over: true, pressed: true, trackPos: 300), 0, e);
    assert(!doc.v.hovered && !doc.v.dragging && doc.v.offset == 0);

    // Meanwhile the fence drag keeps tracking.
    cap = fence.stepV(cap, fenceId, true,
        ScrollPointer(over: false, trackPos: 260), fence.v.offset, e);
    assert(fence.v.dragging && fence.v.offset > 0);

    // Release frees the pointer; the same crossing now hovers.
    cap = fence.stepV(cap, fenceId, true,
        ScrollPointer(released: true), fence.v.offset, e);
    cap = cap.released();
    assert(!fence.v.dragging);
    cap = doc.stepV(cap, docId, true, ScrollPointer(over: true),
        0, e);
    assert(doc.v.hovered);
}

@("ui.scrollView.pointerShapePriority")
@safe pure nothrow @nogc
unittest
{
    ScrollView sv;
    assert(sv.shape() == PointerShape.default_);
    sv.h = sv.h.hoveredNow(true);
    assert(sv.shape() == PointerShape.ewResize);
    // A vertical grab outranks the horizontal hover.
    sv.v = sv.v.pressed(0, 400, 100, 400);
    assert(sv.shape() == PointerShape.nsResize);
}

@("ui.scrollView.autoScrollDeadZoneRampAndAxes")
@safe pure nothrow @nogc
unittest
{
    const a = AutoScroll(band: 4, maxRate: 8);
    const r = Rect(10, 20, 20, 12);
    assert(a.tick(r, Point(20, 26), 1) == Point.init,
        "the centre is a dead zone");
    assert(a.tick(r, Point(10, 26), 0.5f) == Point(-4, 0));
    assert(a.tick(r, Point(11, 26), 0.5f).x == -3,
        "deflection decreases monotonically toward the dead zone");
    assert(a.tick(r, Point(29, 31), 0.5f) == Point(4, 4),
        "both axes saturate independently at their last reachable cell");
    assert(a.tick(r, Point(40, 10), 0.25f) == Point(2, -2),
        "outside positions saturate, and rate is linear in dt");
    assert(a.tick(r, Point(40, 10), 0.5f) == Point(4, -4));
}

@("ui.scrollView.aPlacedBarRoutesAgainstThePaintedRect")
@safe unittest
{
    // `SCV11`: a bar the caller put somewhere of its own choosing — here
    // indented behind a spacer, as a border-mounted or gizmo-mounted bar would
    // be — is routed from the rect it was PAINTED at, recovered by its key.
    // Nothing re-derives that geometry, so paint and hit cannot drift
    // (`IXR27`), and the container never learns that this placement exists.
    import sparkles.ui.components.chrome : scrollbar, ScrollbarSpec;
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : rectOfKey, Axis;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    enum size_t barKey = 4242;
    const e = ScrollExtents(content: 400, viewport: 100, track: 10);

    auto b = Builder();
    const spacer = b.add(Widget(kind: WidgetKind.box,
        width: SizeSpec.fixed(7), height: SizeSpec.fixed(10)));
    const bar = scrollbar(b, ScrollbarSpec(
        content: e.content, viewport: e.viewport, offset: 0,
        axis: Axis.y, key: barKey), e.track);
    const root = b.add(Widget(kind: WidgetKind.row, children: [spacer, bar]));
    auto tree = b.finish(root);
    auto frames = layout(tree);

    const at = rectOfKey(tree, frames, barKey);
    assert(at.ok, "the placed bar is addressable by name (`ANC7`)");
    assert(at.rect.x == 7, "…wherever the caller put it");

    // A press two rows down the track, in surface coordinates.
    PointerEvent press;
    press.action = PointerAction.press;
    press.button = PointerButton.left;
    press.pos = Point(at.rect.x, at.rect.y + 2);

    const sp = barPointer(press, at.rect, Axis.y, true);
    assert(sp.over && sp.pressed);
    assert(sp.trackPos == 2, "track position is relative to the painted rect");

    ScrollView sv;
    CaptureState cap;
    cap = sv.stepV(cap, 1, true, sp, 0, e);
    assert(sv.v.dragging, "the machine grabs a bar it never placed");

    // The same press one column left of the bar is not over it — the hit zone
    // is the painted rect, not the pane's right edge.
    PointerEvent beside = press;
    beside.pos = Point(at.rect.x - 1, at.rect.y + 2);
    assert(!barPointer(beside, at.rect, Axis.y, true).over);
}

version (unittest)
{
    private TargetCapabilities pixelTarget() pure nothrow @nogc
    {
        TargetCapabilities t;
        t.subCellScroll = true;
        return t;
    }
}

/// `SA2`: a `ScrollView` is two `ScrollAxis` values. On a pixel target a
/// notch glides — mid-ease a fraction for the content and the thumb — and
/// comes to rest on a whole row; on a cell target it jumps at once; lifted
/// fingers fling; the old machine fields still read and write the same bar.
@("ui.scrollView.glidesThroughItsAxes")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.components.chrome : vBar;

    const e = ScrollExtents(content: 100, viewport: 10, track: 10);
    ScrollView sv;
    sv.adopt(pixelTarget(), InputCapabilities.init);
    sv.wheelV(WheelEvent(dy: 3), 0, e);
    assert(sv.tick(0.05f, e, ScrollExtents.init), "mid-glide it wants frames");
    assert(sv.fracV > 0 && vBar(sv, sv.v.offset).offsetFrac > 0,
        "the content and the thumb are between rows");
    foreach (_; 0 .. 60)
        cast(void) sv.tick(1.0f / 60, e, ScrollExtents.init);
    assert(sv.v.offset == 3 && sv.fracV == 0, "and arrive on a whole row");

    ScrollView cells;
    cells.adopt(TargetCapabilities.init, InputCapabilities.init);
    cells.wheelV(WheelEvent(dy: 3), 0, e);
    assert(cells.v.offset == 3 && cells.fracV == 0, "a cell target jumps");
    assert(vBar(cells, cells.v.offset).offsetFrac == 0);

    ScrollView pad;
    pad.adopt(pixelTarget(), InputCapabilities.init);
    pad.wheelV(WheelEvent(fdy: 0.5f, precise: true, begins: true), 0, e);
    foreach (i; 1 .. 6)
        pad.wheelV(WheelEvent(fdy: 0.5f, precise: true), i * 0.01, e);
    pad.wheelV(WheelEvent(fdy: 0.5f, precise: true, ends: true), 0.06, e);
    const released = pad.vAxis.motion.pos;
    assert(pad.tick(1.0f / 60, e, ScrollExtents.init) && pad.vAxis.motion.pos > released,
        "a precise scroll that ends keeps moving");

    // The machine fields are the axis's own.
    sv.v = sv.v.scrolledTo(7);
    cast(void) sv.tick(1.0f / 60, e, ScrollExtents.init);
    assert(sv.v.offset == 7 && sv.vAxis.offset == 7, "a write to the bar is where it takes up");
}

/// `SA2`: with the pointer over the bar, `tick` widens and lights it through
/// the axis, and the bar's spec carries the hover state the theme resolves.
@("ui.scrollView.hoverWidensAndLightsThroughTheAxis")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.components.chrome : vBar;

    const e = ScrollExtents(content: 100, viewport: 10, track: 10);
    ScrollView sv;
    sv.adopt(pixelTarget(), InputCapabilities.init);
    CaptureState capture;
    capture = sv.stepV(capture, 3, true, ScrollPointer(over: true, trackPos: 5), 0, e);
    cast(void) sv.tick(0.05f, e, ScrollExtents.init);
    const bar = vBar(sv, sv.v.offset);
    assert(bar.expandPercent > 0 && bar.lit && !bar.held, "hovered, it widens and lights");
    capture = sv.stepV(capture, 3, true,
        ScrollPointer(over: true, pressed: true, thumb: true, trackPos: 0), 0, e);
    assert(vBar(sv, sv.v.offset).held, "held, it is pressed");
}
