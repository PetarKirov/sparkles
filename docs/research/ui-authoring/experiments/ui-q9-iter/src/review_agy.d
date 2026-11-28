/**
Round 1: agy's adversarial probes (ui-review-agy REVIEW.md), each inverted
from "confirm the defect" into an assertion of the correct result. The CSS
probes (2–9, 15d) are browser fixtures in `fixtures/review/agy_*.html`
(`review_fixtures.d`); the rest are here.
*/
module review_agy;

import std.format : format;

import uicore;
import fluid;
import grid;
import q2_pages;
import q2_tests : Build, runStep = step, guiT, termT, textNode, gridOf, kid;
import q9_a;
import q9_model;

// ── 1. params must not carry stack memory ──────────────────────────────────

private Node buildWithStackTracks(ref Ui ui) @safe pure nothrow @nogc
{
    Track[2] localCols = [px(10), px(20)];
    return ui.box(layout: Lay(w: Sizing.fixed(50)), custom: ui.layout(Grid(cols: localCols[])), children:
        ui.text(text: "a"),
        ui.text(text: "b"));
}

private void clobberStack() @safe pure nothrow @nogc
{
    Track[16] junk;
    foreach (ref t; junk)
        t = px(123);
    int acc;
    foreach (ref t; junk)
        acc += t.min.len.min64;
    assert(acc > 0);
}

/// The rule (UI-Q8/AUT34 wording in NOTES): params are a value; the core
/// copies them and every array reachable from them into frame storage at
/// the call, so a slice of the caller's stack is read only during the call.
@("review.agy.1.paramsAreCopiedNotBorrowed") @safe
unittest
{
    auto ui = new Ui;
    ui.reset();
    ui.surface = Surface(50, 10, Backend.terminal);
    ui.theme = &termT;
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.grow), children: buildWithStackTracks(*ui)));
    clobberStack();
    ui.layOut(50, 10);
    const g = kid(*ui, Node(0), 0);
    assert(ui.rectOf(kid(*ui, g, 0)).w == 10 && ui.rectOf(kid(*ui, g, 1)).w == 20,
        format("%s %s", ui.rectOf(kid(*ui, g, 0)), ui.rectOf(kid(*ui, g, 1))));
}

private struct PtrParams
{
    int* p;
    static void arrange(in PtrParams p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc {}
}

private struct DelegateParams
{
    int delegate() @safe pure nothrow @nogc f;
    static void arrange(in DelegateParams p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc {}
}

private struct ClassParams
{
    Object o;
    static void arrange(in ClassParams p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc {}
}

@("review.agy.1.paramsWithPointersAreRejected") @safe
unittest
{
    auto ui = new Ui;
    assert(!__traits(compiles, (*ui).layout(PtrParams())), "a pointer in layout params");
    assert(!__traits(compiles, (*ui).layout(DelegateParams())), "a delegate in layout params");
    assert(!__traits(compiles, (*ui).layout(ClassParams())), "a class in layout params");
    assert(__traits(compiles, (*ui).layout(Grid())), "slices are copied, so Grid is accepted");
}

// ── 10. a one-axis subgrid's own columns use its own basis ──────────────────

static immutable Track[1] p9Outer = [px(300)];
static immutable Track[2] p10SubCols = [fr(), fr()];

@("review.agy.10.subgridRowsResolveOwnColumnsAtOwnBasis") @safe
unittest
{
    auto ui = new Ui;
    char[120] buf;
    buf[] = 'x';
    foreach (i; 1 .. 12) buf[i * 10] = ' ';
    const txt = buf.idup;
    const subG = Grid(cols: p10SubCols, colGap: Len.fluid(0, 200, 300, 1200, Basis.container), subRows: true);
    runStep(ui, 1200, 40, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(1200)), custom: ui.layout(Grid(cols: p9Outer)), children:
            ui.box(layout: Lay(w: Sizing.grow, container: true), custom: ui.layout(subG), data: cell(rowSpan: 1), children:
                ui.text(text: txt, wrap: Wrap.words),
                ui.text(text: "ok", wrap: Wrap.words)))));
    const sub = kid(*ui, gridOf(*ui), 0);
    const t0 = kid(*ui, sub, 0);
    assert(ui.rectOf(t0).w == 150 && ui.rectOf(sub).h == 1, format("t0=%s sub=%s", ui.rectOf(t0), ui.rectOf(sub)));
}

// ── 11. cache on/off: baselines ────────────────────────────────────────────

static immutable Track[2] p11Cols = [px(100), px(100)];

@("review.agy.11.baselineSameWithCacheOnAndOff") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(200)), custom: ui.layout(Grid(cols: p11Cols, alignItems: GA.baseline)),
            children:
            ui.text(text: "Big", size: Len.px(32)),
            ui.aspectBox(16, 9)));
    ui.intrinsicCache = true;
    runStep(ui, 400, 200, Backend.gui, b);
    const hOn = ui.layoutHash;
    const rTextOn = ui.rectOf(kid(*ui, gridOf(*ui), 0));
    ui.intrinsicCache = false;
    runStep(ui, 400, 200, Backend.gui, b);
    const hOff = ui.layoutHash;
    const rTextOff = ui.rectOf(kid(*ui, gridOf(*ui), 0)), rAspOff = ui.rectOf(kid(*ui, gridOf(*ui), 1));
    ui.intrinsicCache = true;
    assert(hOn == hOff, format("on %s off %s", rTextOn, rTextOff));
    // text ascent 0.8 × 32 = 26 (rounded); the aspect box has none: its bottom edge, 56
    assert(rTextOff.y == 30 && rAspOff.y == 0, format("%s %s", rTextOff, rAspOff));
}

// ── 12. complexity with the cache on ───────────────────────────────────────

private struct Probe3Widths
{
    static Size measure(in Probe3Widths p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const w = c.boundedW ? c.maxW : 100;
        const h1 = ctx.heightFor(0, w);
        const h2 = ctx.heightFor(0, w - 1);
        const h3 = ctx.heightFor(0, w - 2);
        return Size(w, h1 > h2 ? (h1 > h3 ? h1 : h3) : (h2 > h3 ? h2 : h3));
    }
    static void arrange(in Probe3Widths p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        kids[0].w = inner.w;
        kids[0].h = ctx.heightFor(0, inner.w);
    }
}

private Node nested3W(ref Ui ui, int depth, bool withContainer) @safe pure nothrow @nogc
    => depth == 0
        ? ui.text(text: "some wrapping text here")
        : ui.box(layout: Lay(w: Sizing.grow, container: withContainer), custom: ui.layout(Probe3Widths()),
            children: nested3W(ui, depth - 1, withContainer));

private struct Probe2Widths
{
    static Size measure(in Probe2Widths p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const w = c.boundedW ? c.maxW : 100;
        const h1 = ctx.heightFor(0, w);
        const h2 = ctx.heightFor(0, w - 1);
        return Size(w, h1 > h2 ? h1 : h2);
    }
    static void arrange(in Probe2Widths p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        kids[0].w = inner.w;
        kids[0].h = ctx.heightFor(0, inner.w);
    }
}

private Node nestedContainer2W(ref Ui ui, int depth) @safe pure nothrow @nogc
    => depth == 0
        ? ui.text(text: "some wrapping text here")
        : ui.box(layout: Lay(w: Sizing.grow, container: true), custom: ui.layout(Probe2Widths()),
            children: nestedContainer2W(ui, depth - 1));

/// Each distinct question is answered once: a 3-width chain asks level k at
/// 2k − 1 widths (quadratic in depth, the minimum for this shape), and a
/// 2-width chain of containers at k widths — never exponentially.
@("review.agy.12.cachedWorkIsBoundedByDistinctQuestions") @safe
unittest
{
    auto ui = new Ui;
    foreach (d; [2, 4, 6, 8])
    {
        runStep(ui, 60, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(60), h: Sizing.fixed(20)),
            children: nested3W(ui, d, false)));
        const three = ui.stats.heightC;
        runStep(ui, 60, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(60), h: Sizing.fixed(20)),
            children: nestedContainer2W(ui, d)));
        const two = ui.stats.heightC;
        ulong q3, q2;
        foreach (k; 1 .. d + 1) // the custom levels (the leaf text is not cached: `leafC`)
        {
            q3 += 2 * k - 1;
            q2 += k;
        }
        // the 3-width chain is fit-height and not provisional, so close measures it too (at 100):
        // the same questions at a second width; the containers are provisional: layout only
        assert(three <= 2 * q3 && two <= q2, format("d=%s: 3-width %s (≤ %s), 2-width containers %s (≤ %s)",
            d, three, 2 * q3, two, q2));
    }
}

// ── 13. size groups: rebased containers, hidden branches ───────────────────

@("review.agy.13.sizeGroupFollowsContainerAndIgnoresHidden") @safe
unittest
{
    auto ui = new Ui;
    const fLen = Len.fluid(14, 28, 300, 1280, Basis.container);
    runStep(ui, 1280, 400, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(400)), children:
        ui.autoScroll(children:
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, container: true), sizeScope: true, children:
                ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                    ui.text(text: "Username", w: Sizing.group(1), wrap: Wrap.none, size: fLen),
                    ui.text(text: "Ada", wrap: Wrap.none, size: fLen))))));
    const u = textNode(*ui, "Username");
    const cw = ui.rectOf(Node((*ui)[Node((*ui)[u].parent)].parent)).w;
    const f = (*ui)[u].font64;
    assert(ui.rectOf(u).w == (8 * (f / 2) + lu - 1) / lu, format("container %s font64=%s group w=%s", cw, f, ui.rectOf(u).w));

    runStep(ui, 30, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), sizeScope: true, children:
        ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ChooseByWidth(40)), children:
            ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                ui.text(text: "VERY LONG HIDDEN LABEL", w: Sizing.group(1), wrap: Wrap.none),
                ui.text(text: "val")),
            ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                ui.text(text: "Hi", w: Sizing.group(1), wrap: Wrap.none),
                ui.text(text: "val")))));
    const hi = textNode(*ui, "Hi");
    assert(ui.rectOf(hi).w == 2, format("a hidden branch does not widen the group: %s", ui.rectOf(hi)));
}

/// codex 10: a member nested in another member of its own group.
@("review.codex.10.nestedGroupMembersTerminate") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 40, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), sizeScope: true,
        children:
        ui.box(layout: Lay(w: Sizing.group(1)), children: ui.text(text: "inner-label", w: Sizing.group(1), wrap: Wrap.none)),
        ui.text(text: "x", w: Sizing.group(1), wrap: Wrap.none)));
    const x = textNode(*ui, "x");
    assert(ui.rectOf(x).w == 11, format("the group is its widest member: %s", ui.rectOf(x)));
}

// ── 14. memo and mapMsg are transparent to layout ──────────────────────────

private Node memoSubgrid(ref Ui ui) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Grid(subCols: true)), data: cell(col: 1, colEnd: -1),
        children:
        ui.text(text: "Long Label Here", data: cell(col: 1), wrap: Wrap.none),
        ui.text(text: "Val", data: cell(col: 2), wrap: Wrap.none));

private Q9Msg idMsg(Q9Msg m) @safe pure nothrow @nogc => m;

@("review.agy.14.memoAndMapMsgAreTransparent") @safe
unittest
{
    auto ui = new Ui;
    static immutable Track[2] cols = [maxContent, fr()];
    runStep(ui, 80, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(80)), custom: ui.layout(Grid(cols: cols)), children:
            ui.memo!memoSubgrid(),
            ui.mapMsg!idMsg(ui.text(text: "PlacedInRow2", data: cell(col: 2, row: 2))))));
    const g = gridOf(*ui);
    assert(ui.kidsOf(g).length == 2, "no wrapper nodes");
    const subNode = kid(*ui, g, 0);
    assert(ui.publishedOf(subNode).length > 0, "the memoised subgrid joined its grid");
    const placed = kid(*ui, g, 1);
    assert(ui.textOf(placed) == "PlacedInRow2" && ui.rectOf(placed).y == 1, format("%s", ui.rectOf(placed)));
}

private struct Pressed {}

private Node memoReadsStore(ref Ui ui, int n) @safe pure nothrow @nogc
    => ui.box(bg: ui.peekState.hover ? Slot.accent : Slot.none, children: ui.text(text: "m"));

/// A memo site records what its function read from the store; a store
/// write to one of those reads makes it non-reusable (AUT3 soundness).
@("review.agy.14.memoKeyCoversStoreReads") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(children: ui.memo!memoReadsStore(1));
    runStep(ui, 20, 5, Backend.terminal, b);
    const m = kid(*ui, Node(0), 0);
    assert(ui.memoReusable(m), "nothing changed");
    ui.store.put((*ui)[m].id).hover = true;
    assert(!ui.memoReusable(m), "it read hover, which changed");
    runStep(ui, 20, 5, Backend.terminal, b);
    assert(ui.memoReusable(kid(*ui, Node(0), 0)));
    ui.surface = Surface(21, 5, Backend.terminal);
    assert(!ui.memoReusable(kid(*ui, Node(0), 0)), "the surface is part of the key");
}

// ── 15. measure agrees with arrange ────────────────────────────────────────

@("review.agy.15.measureAgreesWithArrange") @safe
unittest
{
    auto ui = new Ui;
    enum s50 = "01234567890123456789012345678901234567890123456789";
    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40)), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            ui.text(text: s50, w: Sizing.percent(50)),
            ui.text(text: s50, w: Sizing.grow))));
    const col = kid(*ui, Node(0), 0);
    assert(ui.rectOf(kid(*ui, col, 0)) == Rect(0, 0, 20, 3) && ui.rectOf(kid(*ui, col, 1)) == Rect(0, 3, 40, 2),
        format("%s %s", ui.rectOf(kid(*ui, col, 0)), ui.rectOf(kid(*ui, col, 1))));
    assert(ui.rectOf(col).h == 5);

    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40)), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            ui.box(layout: Lay(w: Sizing.percent(50)), children: ui.text(text: s50)))));
    const col2 = kid(*ui, Node(0), 0);
    assert(ui.rectOf(col2).h == 3 && ui.rectOf(kid(*ui, col2, 0)).h == 3);

    runStep(ui, 20, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20)), children:
        ui.box(layout: Lay(dir: Dir.stack, w: Sizing.grow), children:
            ui.box(layout: Lay(w: Sizing.grow), children: ui.text(text: s50)))));
    const st = kid(*ui, Node(0), 0);
    assert(ui.rectOf(st).h == 3 && ui.rectOf(kid(*ui, st, 0)).h == 3);
}

// ── 16. boundaries ─────────────────────────────────────────────────────────

@("review.agy.16.boundaries") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 800, 100, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(600), padX: Len.px(260)), children: ui.text(text: "hi"))));
    const inner = kid(*ui, kid(*ui, Node(0), 0), 0);
    assert(ui.rectOf(inner).x == 260, format("padX 260: %s", ui.rectOf(inner)));

    runStep(ui, 800, 100, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(600), padX: Len.px(-4)), children: ui.text(text: "hi"))));
    assert(ui.rectOf(kid(*ui, kid(*ui, Node(0), 0), 0)).x == 0, "a negative padding is 0");

    // fromW == toW: a step at that width
    assert(fluid.resolve64(Len.fluid(10, 20, 500, 500), 499, null) == 10 * lu);
    assert(fluid.resolve64(Len.fluid(10, 20, 500, 500), 500, null) == 20 * lu);
    // type steps outside the scale clamp to its ends
    const t = guiTheme();
    assert(fluid.resolve64(step(9), 320, &t) == t.typeMin[7] && fluid.resolve64(step(-7), 320, &t) == t.typeMin[0]);

    runStep(ui, 20, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(5), h: Sizing.fixed(9)), children:
        ui.autoScroll(children: ui.aspectBox(1, 2))));
    const sc = kid(*ui, Node(0), 0);
    assert(ui.rectOf(kid(*ui, sc, 1)).h <= 9, format("thumb %s", ui.rectOf(kid(*ui, sc, 1))));
    runStep(ui, 1, 1, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(1), h: Sizing.fixed(1)), children:
        ui.autoScroll(children: ui.aspectBox(1, 2)))); // no division by zero

    auto rows = new VRow[100_000];
    foreach (i, ref r; rows)
        r = VRow(i + 1, "row");
    const listId = Ui.childId(Ui.childId(0, 0), 0);
    ui.store.put(listId).anchorKey = hashOf(rows[95_000].key);
    ui.store.put(listId).anchorIdx = 95_000;
    ui.store.put(listId).anchorOff = 0;
    runStep(ui, 400, 1000, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(400), h: Sizing.fixed(1000)),
        children: ui.virtualRows(rows: rows, surfaceH: 1000, minRowH: 20, estimate: 24)));
    const vlist = kid(*ui, Node(0), 0);
    const vthumb = kid(*ui, vlist, ui.kidsOf(vlist).length - 1);
    assert(ui.rectOf(vthumb).y > 900, format("thumb at 95%%: %s", ui.rectOf(vthumb)));
}

// ── 17. z ──────────────────────────────────────────────────────────────────

private struct ZLayout
{
    static void arrange(in ZLayout p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        foreach (i, ref k; kids)
        {
            k.x = 0; k.y = 0; k.w = 10; k.h = 2;
        }
        kids[0].z = -1;
        kids[1].z = 2;
        kids[2].z = 1;
    }
}

@("review.agy.17.zOrderPaintsAndHitsAlike") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    ui.reset();
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(10)),
        custom: (*ui).layout(ZLayout()), children:
        (*ui).box(bg: Slot.accent), (*ui).box(bg: Slot.surface), (*ui).box(bg: Slot.thumb)));
    ui.layOut(20, 10);
    ui.paint(list, 0);
    Slot[3] order;
    size_t n;
    foreach (op; list.ops[])
        if (op.kind == OpKind.rect)
            order[n++] = op.slot;
    assert(n == 3 && order == [Slot.accent, Slot.thumb, Slot.surface], format("paint order %s", order));
    assert(ui.hitTest(2, 0) == Node(ui.kidsOf(Node(0))[1]), "the topmost painted (z = 2) answers");
}

// ── 18. animation: resize interpolates, ghosts below overlays ─────────────

@("review.agy.18.flipInterpolatesSizeAndGhostsStayBelowOverlays") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int cardW = 10;
    Build flipResize = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40), h: Sizing.fixed(10)), children:
        ui.box(layout: Lay(w: Sizing.fixed(cardW), h: Sizing.fixed(2)), bg: Slot.surface, animKey: 99, animExit: true,
            children: ui.text(text: "box")),
        ui.box(floating: Floating(active: true, overlay: true), bg: Slot.accent,
            children: ui.text(text: "MODAL")));
    void frameAt(Build b, int now)
    {
        ui.reset();
        ui.expectMsg!Q9Msg;
        cast(void) ui.frame(Env(), b(*ui));
        ui.layOut(40, 10);
        list.clear();
        ui.paint(list, now);
        ui.commitStore();
    }
    frameAt(flipResize, 0);
    cardW = 30;
    frameAt(flipResize, 1000);
    frameAt(flipResize, 1100);
    int paintedW;
    foreach (op; list.ops[])
        if (op.kind == OpKind.rect && op.slot == Slot.surface)
            paintedW = op.w;
    assert(paintedW == 20, format("halfway: %s", paintedW));

    frameAt((ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40), h: Sizing.fixed(10)), children:
        Node.none,
        ui.box(floating: Floating(active: true, overlay: true), bg: Slot.accent,
            children: ui.text(text: "MODAL"))), 1200);
    size_t modalIdx = size_t.max, ghostIdx = size_t.max;
    foreach (idx, op; list.ops[])
    {
        if (op.kind == OpKind.text && op.node != uint.max && ui.textOf(Node(op.node)) == "MODAL")
            modalIdx = idx;
        if (op.kind == OpKind.text && op.node == uint.max)
            ghostIdx = idx;
    }
    assert(ghostIdx != size_t.max && ghostIdx < modalIdx, format("ghost %s modal %s", ghostIdx, modalIdx));
    // the ghost's text is in the frame's text store (no dangling literal)
    foreach (op; list.ops[])
        assert(op.lit.length == 0);
}

@("review.agy.14b.animationStateDoesNotLeak") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    foreach (i; 0 .. 50)
    {
        ui.reset();
        ui.expectMsg!Q9Msg;
        const k = cast(ulong) i + 1;
        cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.fixed(40), h: Sizing.fixed(10)), children:
            (*ui).box(layout: Lay(w: Sizing.fixed(4), h: Sizing.fixed(1)), bg: Slot.surface, animKey: k, animExit: true)));
        ui.layOut(40, 10);
        list.clear();
        ui.paint(list, i * 100); // a new key every 100 ms: some ghost is always live
        ui.commitStore();
    }
    assert(ui.anim.entryCount <= 4 && ui.anim.ghostCount <= 3, format("entries %s ghosts %s",
        ui.anim.entryCount, ui.anim.ghostCount));
}

// ── 19. the layout-only bench resets what a frame resets ───────────────────

@("review.agy.19.layoutOnlyRepeatsTheFrameWork") @safe
unittest
{
    static immutable Field[24] cards24 = () {
        Field[24] r;
        foreach (i, ref f; r)
            f = Field("Title", "Body text that wraps across a few lines");
        return r;
    }();
    auto ui = new Ui;
    ui.reset();
    ui.surface = Surface(1280, 2000, Backend.gui);
    ui.theme = &guiT;
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.grow), children: (*ui).fluidCardGrid(cards: cards24)));
    ui.stats = LayoutStats.init;
    ui.dropLayoutCache();
    ui.layOut(1280, 2000);
    const sFirst = ui.stats;
    ui.stats = LayoutStats.init;
    ui.dropLayoutCache(); // what the layout-only bench does before each iteration
    ui.layOut(1280, 2000);
    const sRepeat = ui.stats;
    assert(sFirst.rebases == sRepeat.rebases && sFirst.lensResolved == sRepeat.lensResolved,
        format("first %s repeat %s", sFirst, sRepeat));
}

// ── 21/12 option A: focus follows a container query ────────────────────────

@("review.agy.21.focusFollowsTheShownBranch") @safe
unittest
{
    auto ui = new Ui;
    int w = 50;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(w)), children:
        ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ChooseByWidth(40)), children:
            ui.box(layout: Lay(dir: Dir.row), sem: Sem(role: Role.button, focusable: true), label: "Save",
                children: ui.text(text: "Save")),
            ui.box(layout: Lay(dir: Dir.column), sem: Sem(role: Role.button, focusable: true), label: "Save",
                children: ui.text(text: "Save"))));
    runStep(ui, 60, 10, Backend.terminal, b);
    const wideId = (*ui)[ui.find(Role.button, "Save")].id;
    ui.store.put(wideId).focused = true;
    w = 30;
    runStep(ui, 60, 10, Backend.terminal, b);
    const compactId = (*ui)[ui.find(Role.button, "Save")].id;
    assert(wideId != compactId && !ui.store.get(wideId).focused && ui.store.get(compactId).focused,
        "focus moves to the next focusable element in Tab order");
}

// ── 22. an overlay that shows nothing is not open ──────────────────────────

@("review.agy.22.emptyOverlayIsHidden") @safe
unittest
{
    auto ui = new Ui;
    const rootId = Ui.childId(0, 0);
    ui.store.put(Ui.childId(rootId, 0)).hover = true;
    runStep(ui, 40, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.truncLabel(text: "hi")));
    const lblBox = kid(*ui, Node(0), 0);
    const overlayBox = kid(*ui, lblBox, 1);
    assert((*ui)[overlayBox].hidden, "the tooltip layer hides itself when its target is not cut");
}

@("review.agy.22.menuClosesWhenItsButtonHides") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    immutable Item[3] items = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut")];
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children: ui.overflowToolbar(items: items[]));
    runStep(ui, 10, 10, Backend.terminal, b);
    const moreId = (*ui)[ui.find(Role.button, "»")].id;
    ui.store.put(moreId).open = true;
    runStep(ui, 40, 10, Backend.terminal, b); // everything fits: » hides
    assert(!ui.store.get(moreId).open, "a hidden » leaves its menu closed");
}

// ── 23. fragments keep reading order ───────────────────────────────────────

@("review.agy.23.fragmentsKeepLabelValueOrder") @safe
unittest
{
    auto ui = new Ui;
    static immutable string[2] r0 = ["row0a", "row0b"];
    static immutable string[2] r1 = ["row1a", "row1b"];
    static immutable Section[2] secs = [Section("H0", r0), Section("H1", r1)];
    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40), h: Sizing.fixed(20)),
        children: ui.stickySections(sections: secs)));
    const listN = kid(*ui, Node(0), 0);
    assert(ui.labelOf(kid(*ui, listN, 0)) == "H0" && ui.labelOf(kid(*ui, listN, 2)) == "H1",
        "header, body, header, body");

    static immutable Field[2] ff = [Field("First", "v1"), Field("Second", "v2")];
    static immutable FieldSet[1] fs = [FieldSet("Sec", ff)];
    runStep(ui, 600, 200, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow),
        children: ui.subgridForm(sets: fs)));
    const fset = kid(*ui, gridOf(*ui), 0);
    string[] order;
    foreach (k; ui.kidsOf(fset)[1 .. $])
        order ~= ui.textOf(kid(*ui, Node(k), 0)).idup;
    assert(order == ["First", "v1", "Second", "v2"], format("%s", order));
    // and the layout is the same as before: labels in column 1, values in column 2
    const l0 = textNode(*ui, "First"), v0 = textNode(*ui, "v1"), l1 = textNode(*ui, "Second");
    assert(ui.rectOf(v0).y == ui.rectOf(l0).y && ui.rectOf(l1).y > ui.rectOf(l0).y && ui.rectOf(v0).x > ui.rectOf(l1).x);
}

// ── 24. one element, two participations ────────────────────────────────────

@("review.agy.24.subgridAndSizeGroupBoth") @safe
unittest
{
    auto ui = new Ui;
    static immutable Track[2] cols = [maxContent, fr()];
    runStep(ui, 80, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), sizeScope: true, children:
        ui.box(layout: Lay(w: Sizing.fixed(80)), custom: ui.layout(Grid(cols: cols)), children:
            ui.box(layout: Lay(w: Sizing.group(1)), custom: ui.layout(Grid(subCols: true)), data: cell(col: 1, colEnd: -1),
                children: ui.text(text: "lbl", data: cell(col: 1)), ui.text(text: "val", data: cell(col: 2))))));
    const g = gridOf(*ui);
    const sub = kid(*ui, g, 0);
    assert((*ui)[sub].host == g.index && ui.publishedOf(sub).length > 0);
}

// ── 25. a deleted anchor re-commits ────────────────────────────────────────

@("review.agy.25.deletedAnchorRecommits") @safe
unittest
{
    auto ui = new Ui;
    auto rows = new VRow[100];
    foreach (i, ref r; rows)
        r = VRow(i + 1, "row");
    const listId = Ui.childId(Ui.childId(0, 0), 0);
    ui.store.put(listId).anchorKey = hashOf(rows[50].key);
    ui.store.put(listId).anchorIdx = 50;
    ui.store.put(listId).anchorOff = 0;
    rows = rows[0 .. 50] ~ rows[51 .. $];
    runStep(ui, 20, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(10)),
        children: ui.virtualRows(rows: rows, surfaceH: 10)));
    assert(ui.store.get(listId).anchorKey == hashOf(rows[50].key), "the row now at the anchor's index is the new anchor");
}
