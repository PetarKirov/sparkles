/**
Which scroller a gesture belongs to in a document with scrollers inside it
(`SCV12`): the document itself, or a code block or a table that scrolls in
place.

Choosing per event — the innermost thing under the pointer — makes a drag
fight itself. The document moves, a block slides under the finger and takes
the scroll, reaches its edge and hands it back, the next block takes it.
Browsers settled this as $(I latching): the scroller is chosen where the
gesture starts and keeps the whole of it, fling included; one already at its
edge in the gesture's direction is passed over then, and nothing hands over
mid-gesture. A wheel turned after a pause starts a new gesture, so notch by
notch a block still scrolls to its edge and the next notch the document.

The latch owns a nested target's scroll as the one `SCV14` axis
(`ScrollAxis`): a drag follows, a notch eases, lifted fingers fling, and
`step` advances it every frame; the target it $(LREF ScrollLatch.adopt)s
decides whether it glides or steps whole cells. The document's own scroll,
and a windowed grid's (hue's `DSN4`), stay the caller's: `feed` reports
`false` for them.
*/
module sparkles.doc_view.scroll_latch;

import core.time : MonoTime, msecs;

import sparkles.input.capability : InputCapabilities;
import sparkles.input.events : WheelEvent;
import sparkles.ui.scroll_axis : ScrollAxis;
import sparkles.ui.scroll_motion : ScrollMotion;
import sparkles.ui.state : Axis;
import sparkles.ui.tokens : TargetCapabilities;

import sparkles.doc_view.viewer_model : ViewerModel;
version (unittest) import sparkles.ui.hit_ids : HitRegistry;

/// What a gesture is latched to.
enum LatchTarget : ubyte
{
    none,     /// no gesture yet
    document, /// the document's own scroll (the caller's)
    grid,     /// a windowed grid owning the vertical axis (the caller's)
    fence,    /// a code block's body
    table,    /// a table's interior
}

/// One gesture's scroller, and a nested one's motion (`SCV12`).
struct ScrollLatch
{
    /// What the current gesture scrolls.
    LatchTarget target;
    /// The fence's `bodyStart` or the table's `spanStart`.
    size_t id;
    /// The axis a nested target scrolls on.
    bool horizontal;
    /**
    A nested target's scroll on that axis (`SCV14`): its position, fraction
    included, and the momentum a lifted trackpad flings with. Until
    $(LREF adopt) says otherwise it glides, as a pixel target does.
    */
    ScrollAxis axis = gliding();
    /// A pause this long between events starts a new gesture, for a
    /// producer that cannot say where one begins.
    enum gap = 150.msecs;

    private MonoTime lastAt;

    /// The nested target's position: the axis's motion.
    ref inout(ScrollMotion) motion() inout return @safe pure nothrow @nogc
        => axis.motion;

    /**
    What the target can show (`SCV14`): one that paints between cells glides
    a block by the fraction, a cell target or one asking for reduced motion
    steps it whole cells at once. The consumer never sets `instant` itself.
    */
    void adopt(in TargetCapabilities target, in InputCapabilities input) @safe pure nothrow @nogc
    {
        axis.adopt(target, input);
    }

    // A pixel target's axis: the latch's default before any `adopt`.
    private static ScrollAxis gliding() @safe pure nothrow @nogc
    {
        ScrollAxis a = ScrollAxis(Axis.y);
        a.motion = ScrollMotion.init;
        return a;
    }

    /**
    A scroll of (`dx`, `dy`) cells over visual row `row`. On a gesture's
    first event — `begins`, a pause, or nothing latched — it picks the
    target: the code block or table under the pointer when it can move that
    way, else the grid when `gridOwnsVertical` and the scroll is vertical,
    else the document. A nested target takes the scroll (a drag `precise`
    followed, a notch eased) and `true` comes back; the document's and the
    grid's are the caller's.
    */
    bool feed(ref ViewerModel vm, long row, float dx, float dy, bool precise,
        bool begins, bool gridOwnsVertical = false) @system
        => feed(vm, row, WheelEvent(precise: precise, begins: begins), dx, dy,
            gridOwnsVertical);

    /**
    ditto, for wheel event `w`, whose (`dx`, `dy`) the caller resolved (a
    shifted vertical scroll is a sideways one): a nested target moves as
    every `SCV14` scroller does (`ScrollMomentum`) — a notch eases, fingers on
    a trackpad are followed by the fraction and fling when they lift
    (`WheelEvent.ends`), and the platform's own inertia after the lift moves
    nothing, nor starts a gesture of its own.
    */
    bool feed(ref ViewerModel vm, long row, in WheelEvent w, float dx, float dy,
        bool gridOwnsVertical = false) @system
    {
        const now = MonoTime.currTime;
        const nested = target == LatchTarget.fence || target == LatchTarget.table;
        if (w.momentum)
            return nested;
        if (w.begins || target == LatchTarget.none || now - lastAt > gap)
            pick(vm, row, dx, dy, gridOwnsVertical);
        lastAt = now;
        if (target != LatchTarget.fence && target != LatchTarget.table)
            return false;
        // Off its axis a nested gesture moves nothing — and the document
        // does not take it either: the gesture is the block's.
        const d = horizontal ? dx : dy;
        if (d != 0 || w.precise && w.ends)
        {
            const seconds = now.ticks / cast(double) MonoTime.ticksPerSecond;
            fit(vm);
            if (axis.wheel(w, d, seconds))
                apply(vm);
        }
        return true;
    }

    /// One frame of a nested target's motion; true while it needs the next.
    bool step(ref ViewerModel vm, float dt) @system
    {
        if ((target != LatchTarget.fence && target != LatchTarget.table) || !axis.motion.active)
            return false;
        fit(vm);
        const more = axis.tick(dt);
        apply(vm);
        return more;
    }

    /// Ends the gesture: the next event picks again.
    void release() @safe pure nothrow @nogc
    {
        target = LatchTarget.none;
        axis.motion.stop();
    }

    // The axis's extents: the nested target's whole travel.
    private void fit(ref ViewerModel vm) @system
    {
        const most = max(vm);
        axis.resize(most > 0 ? cast(long) most : 0, 0);
    }

    private void pick(ref ViewerModel vm, long row, float dx, float dy,
        bool gridOwnsVertical) @system
    {
        const ax = dx < 0 ? -dx : dx, ay = dy < 0 ? -dy : dy;
        horizontal = ax > ay;
        const d = horizontal ? dx : dy;
        axis.motion.stop();
        const fb = vm.fenceBoxAtRow(row);
        if (fb != size_t.max && movable(vm.fenceScrollPos(fb, horizontal),
                vm.fenceScrollMax(fb, horizontal), d))
            return latch(LatchTarget.fence, fb, vm.fenceScrollPos(fb, horizontal),
                vm.fenceScrollMax(fb, horizontal));
        if (!horizontal && gridOwnsVertical)
        {
            target = LatchTarget.grid;
            return;
        }
        const tb = vm.tableBoxAtRow(row);
        if (tb != size_t.max && movable(vm.tableScrollPos(tb, horizontal),
                vm.tableScrollMax(tb, horizontal), d))
            return latch(LatchTarget.table, tb, vm.tableScrollPos(tb, horizontal),
                vm.tableScrollMax(tb, horizontal));
        target = LatchTarget.document;
    }

    private void latch(LatchTarget t, size_t at, double pos, double limit)
        @safe pure nothrow @nogc
    {
        target = t;
        id = at;
        axis.resize(limit > 0 ? cast(long) limit : 0, 0);
        axis.motion.jumpTo(pos, limit);
    }

    // Whether a scroller at `pos` of `limit` can move towards `d`'s sign.
    private static bool movable(double pos, double limit, float d)
        @safe pure nothrow @nogc
        => limit > 0 && (d > 0 ? pos < limit : d < 0 ? pos > 0 : false);

    private double max(ref ViewerModel vm) const @system
        => target == LatchTarget.fence ? vm.fenceScrollMax(id, horizontal)
            : vm.tableScrollMax(id, horizontal);

    private void apply(ref ViewerModel vm) @system
    {
        const p = axis.motion.instant ? cast(double) axis.offset : axis.motion.pos;
        // The latched axis moves; the other stays exactly where it is.
        if (target == LatchTarget.fence)
            cast(void) vm.setFenceScroll(id,
                horizontal ? p : vm.fenceScrollPos(id, true),
                horizontal ? vm.fenceScrollPos(id, false) : p);
        else
            cast(void) vm.setTableScroll(id,
                horizontal ? p : vm.tableScrollPos(id, true),
                horizontal ? vm.tableScrollPos(id, false) : p);
    }
}

version (unittest)
{
    // A paragraph row, a wide table (two rows) in a 30-cell pane, another
    // paragraph row: the table scrolls sideways, the document does not.
    private ViewerModel wideTable() @system
    {
        import sparkles.syntax : MdDoc, MdInline, MdInlineKind;
        import sparkles.syntax.md.model : MdBlock, MdBlockKind, Span;
        import sparkles.twoslash.protocol : TwoslashReturn;
        import sparkles.ui.themes : builtinDark;
        import sparkles.doc_view.preview_model : PreviewModel;

        ViewerModel vm;
        vm.themes = [builtinDark];
        vm.names = ["dark"];
        vm.widthCols = 30;
        vm.applyTheme(0);
        // The bars are measured by their hit ids: the viewer needs its blocks.
        HitRegistry registry;
        registry.beginFrame();
        vm.claimHits(registry);
        string src;
        foreach (_; 0 .. 25)
            src ~= "a";
        foreach (_; 0 .. 25)
            src ~= "b";
        static MdBlock tcell(size_t s, size_t e)
            => MdBlock(kind: MdBlockKind.tableCell, span: Span(s, e),
                inlines: [MdInline(kind: MdInlineKind.text, span: Span(s, e))]);
        auto trow = MdBlock(kind: MdBlockKind.tableRow, span: Span(0, 50),
            children: [tcell(0, 25), tcell(25, 50)]);
        auto md = MdDoc(MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.table, span: Span(0, 50),
                children: [trow, trow]),
        ]), src);
        vm.setDocument("wide.md", "", src, null,
            PreviewModel(present: true, doc: md), TwoslashReturn.init, "markdown");
        return vm;
    }

    private long tableRow(ref ViewerModel vm) @system
    {
        foreach (row; 0 .. cast(long) vm.rows.length)
            if (vm.tableAtRow(row) == 0)
                return row;
        assert(0, "no table row");
    }
}

@("scroll_latch.aGestureOverATableStaysTheTables")
@system unittest
{
    auto vm = wideTable();
    const row = tableRow(vm);
    ScrollLatch l;

    // A sideways drag over the table: the table's, between cells.
    assert(l.feed(vm, row, 2.5f, 0, precise: true, begins: true));
    assert(l.target == LatchTarget.table);
    assert(vm.tableScrollPos(0, true) == 2.5, "followed 1:1, fraction kept");

    // Pushed past its edge, it stops there: the gesture never hands over.
    assert(l.feed(vm, row, 500, 0, precise: true, begins: false));
    assert(vm.tableScrollPos(0, true) == vm.tableScrollMax(0, true));
    assert(l.target == LatchTarget.table);

    // A new gesture the same way finds it at its edge: the document's.
    assert(!l.feed(vm, row, 1, 0, precise: true, begins: true));
    assert(l.target == LatchTarget.document);
    // And one started elsewhere stays the document's over the table too.
    assert(!l.feed(vm, row, -1, 0, precise: true, begins: false));
    assert(l.target == LatchTarget.document);
}

@("scroll_latch.aNotchOverABlockEases")
@system unittest
{
    auto vm = wideTable();
    const row = tableRow(vm);
    ScrollLatch l;
    assert(l.feed(vm, row, 3, 0, precise: false, begins: true));
    assert(vm.tableScrollPos(0, true) == 0, "a notch eases: nothing yet");
    while (l.step(vm, 1.0f / 60)) {}
    assert(vm.tableScrollPos(0, true) == 3, "then arrives");
}

@("scroll_latch.liftedFingersFlingABlock")
@system unittest
{
    // `SCV14`: a trackpad's fingers over a block are followed, and when they
    // lift the block coasts on, as the document does; the platform's own
    // inertia after the lift moves nothing.
    auto vm = wideTable();
    const row = tableRow(vm);
    ScrollLatch l;
    assert(l.feed(vm, row, WheelEvent(precise: true, begins: true, fdx: 0.5f), 0.5f, 0));
    assert(l.target == LatchTarget.table);
    foreach (_; 0 .. 3)
        assert(l.feed(vm, row, WheelEvent(precise: true, fdx: 0.5f), 0.5f, 0));
    assert(vm.tableScrollPos(0, true) == 2, "followed by the fraction");
    assert(l.feed(vm, row, WheelEvent(precise: true, ends: true), 0, 0));
    const lifted = vm.tableScrollPos(0, true);
    assert(l.step(vm, 1.0f / 60) && vm.tableScrollPos(0, true) > lifted, "it coasts on");
    while (l.step(vm, 1.0f / 60)) {}
    const rested = vm.tableScrollPos(0, true);
    assert(l.feed(vm, row, WheelEvent(precise: true, momentum: true, fdx: -5), -5, 0),
        "the platform's inertia stays the block's");
    assert(vm.tableScrollPos(0, true) == rested, "and moves nothing");
}

@("scroll_latch.withinACellOnlyThePaintedFractionMoves")
@system unittest
{
    import sparkles.ui.canvas : DrawOp, match, OpKind, PushShift;
    import sparkles.doc_view.view_ops : emitVisibleOps;

    auto vm = wideTable();
    const row = tableRow(vm);
    ScrollLatch l;
    assert(l.feed(vm, row, 2, 0, precise: true, begins: true));
    const built = vm.ops.length;
    const before = vm.layouts;
    // A quarter of a cell further: no rebuild, the painted shift says it.
    assert(l.feed(vm, row, 0.25f, 0, precise: true, begins: false));
    assert(vm.layouts == before && vm.ops.length == built, "the layout stands");
    float dx = 1;
    emitVisibleOps(vm, 50, (ref DrawOp op) {
        op.payload.match!((ref PushShift s) { if (s.key && (s.axes & 1)) dx = s.dx; },
            (ref _) {});
    });
    assert(dx == -0.25f, "the table's scrolled parts are painted a quarter cell on");
}

@("scroll_latch.aBlockScrollingBothWaysMovesOneAxisAtATime")
@system unittest
{
    import sparkles.syntax : MdDoc;
    import sparkles.syntax.md.model : MdBlock, MdBlockKind, Span;
    import sparkles.twoslash.protocol : TwoslashReturn;
    import sparkles.ui.themes : builtinDark;
    import sparkles.doc_view.preview_model : PreviewModel;

    // Twelve 80-cell lines in a 30-cell pane, five lines shown: the block
    // overflows on both axes.
    string src;
    foreach (_; 0 .. 12)
    {
        foreach (c; 0 .. 80)
            src ~= "x";
        src ~= "\n";
    }
    ViewerModel vm;
    vm.themes = [builtinDark];
    vm.names = ["dark"];
    vm.widthCols = 30;
    vm.codeMaxLines = 5;
    vm.applyTheme(0);
    HitRegistry registry;
    registry.beginFrame();
    vm.claimHits(registry);
    vm.setDocument("code.md", "", src, null, PreviewModel(present: true,
        doc: MdDoc(MdBlock(kind: MdBlockKind.document, children: [
            MdBlock(kind: MdBlockKind.codeFence, span: Span(0, src.length),
                codeBody: Span(0, src.length))]), src)),
        TwoslashReturn.init, "markdown");
    long row = -1;
    foreach (r; 0 .. cast(long) vm.rows.length)
        if (vm.fenceBodyAtRow(r) != size_t.max)
        {
            row = r;
            break;
        }
    assert(row >= 0, "precondition: a fence body row");
    const fb = vm.fenceBodyAtRow(row);
    assert(vm.fenceScrollMax(fb, true) > 0 && vm.fenceScrollMax(fb, false) > 0,
        "precondition: it scrolls both ways");

    ScrollLatch l;
    assert(l.feed(vm, row, 0, 2.5f, precise: true, begins: true));
    assert(vm.fenceScrollPos(fb, false) == 2.5 && vm.fenceScrollPos(fb, true) == 0,
        "down only");
    assert(l.feed(vm, row, 7.25f, 0, precise: true, begins: true));
    assert(vm.fenceScrollPos(fb, true) == 7.25 && vm.fenceScrollPos(fb, false) == 2.5,
        "across only — down stays where it was");
    assert(l.feed(vm, row, 1, 0, precise: true, begins: false));
    assert(vm.fenceScrollPos(fb, true) == 8.25 && vm.fenceScrollPos(fb, false) == 2.5);
}

@("scroll_latch.aTablesBordersAreTheTables")
@system unittest
{
    // The rows of the table's frame carry no source; a scroll on one is
    // still the table's.
    auto vm = wideTable();
    long[] borders;
    foreach (r; 0 .. cast(long) vm.rows.length)
        if (vm.tableAtRow(r) == size_t.max && vm.tableBoxAtRow(r) == 0)
            borders ~= r;
    assert(borders.length >= 2, "the top and bottom borders at least");
    foreach (r; borders)
    {
        ScrollLatch l;
        assert(l.feed(vm, r, 1, 0, precise: true, begins: true));
        assert(l.target == LatchTarget.table);
        vm.tableScrollAt.clear();
    }
}

@("scroll_latch.aBlocksBarSlidesWithItsFraction")
@system unittest
{
    import sparkles.ui.canvas : DrawOp, match, Scrollbar;
    import sparkles.doc_view.view_ops : emitVisibleOps;

    auto vm = wideTable();
    ScrollLatch l;
    assert(l.feed(vm, tableRow(vm), 2.25f, 0, precise: true, begins: true));
    int whole = -1;
    ubyte frac;
    emitVisibleOps(vm, 50, (ref DrawOp op) {
        op.payload.match!((ref Scrollbar b) { whole = b.offset; frac = b.offsetFrac; },
            (ref _) {});
    });
    assert(whole == 2 && frac == 64, "the thumb a quarter cell past 2, like the content");
}

@("scroll_latch.aPaintedBlockScrollsWithoutARebuild")
@system unittest
{
    import sparkles.ui.canvas : DrawOp, match, PushShift, Scrollbar;
    import sparkles.doc_view.view_ops : emitVisibleOps;

    // A host that paints block scroll: crossing whole cells rebuilds
    // nothing; the shift carries the whole distance, the bar the position.
    auto vm = wideTable();
    vm.paintsBlockScroll = true;
    vm.rebuild();
    const before = vm.layouts;
    ScrollLatch l;
    assert(l.feed(vm, tableRow(vm), 3.5f, 0, precise: true, begins: true));
    assert(vm.layouts == before, "three and a half cells, no rebuild");
    float dx = 0;
    int whole = -1;
    emitVisibleOps(vm, 50, (ref DrawOp op) {
        op.payload.match!((ref PushShift s) { if (s.key && (s.axes & 1)) dx = s.dx; },
            (ref Scrollbar b) { whole = b.offset; }, (ref _) {});
    });
    assert(dx == -3.5f && whole == 3);
}

@("scroll_latch.aBlockScrollsAsItsTargetDoes")
@system unittest
{
    import sparkles.ui.canvas : DrawOp, match, Scrollbar;
    import sparkles.doc_view.view_ops : emitVisibleOps;

    // `SCV14`: the block's axis takes the target. On one that paints between
    // cells a notch glides, and midway the block and its thumb sit a
    // fraction past a whole cell; on a cell target the same notch steps at
    // once, whole cells, no fraction.
    TargetCapabilities pixels;
    pixels.subCellScroll = true;
    auto vm = wideTable();
    const row = tableRow(vm);
    ScrollLatch l;
    l.adopt(pixels, InputCapabilities.init);
    assert(l.feed(vm, row, WheelEvent(dx: 3), 3, 0));
    assert(l.step(vm, 0.05f), "mid-glide it wants frames");
    const pos = vm.tableScrollPos(0, true);
    assert(pos > 0 && pos < 3 && pos != cast(long) pos, "between cells");
    ubyte frac;
    emitVisibleOps(vm, 50, (ref DrawOp op) {
        op.payload.match!((ref Scrollbar b) { frac = b.offsetFrac; }, (ref _) {});
    });
    assert(frac > 0, "the thumb slides by the fraction");

    auto cells = wideTable();
    ScrollLatch c;
    c.adopt(TargetCapabilities.init, InputCapabilities.init);
    assert(c.feed(cells, row, WheelEvent(dx: 3), 3, 0));
    assert(cells.tableScrollPos(0, true) == 3 && !c.step(cells, 0.05f),
        "a cell target steps at once");
    emitVisibleOps(cells, 50, (ref DrawOp op) {
        op.payload.match!((ref Scrollbar b) { frac = b.offsetFrac; }, (ref _) {});
    });
    assert(frac == 0, "and its thumb shows no fraction");
}
