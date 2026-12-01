/**
Round 1: codex's review oracles, ported (REVIEW.md findings 1–32). Grid
cases that a browser can answer also live in `fixtures/review/` (Firefox
150 recordings); these are the cell-unit versions on the core directly.
Each test asserts the *correct* behaviour.
*/
module review_codex;

import std.format : format;
import fluid;
import grid;
import q2_tests : kid, gridOf, step;
import q9_a : virtualRows, overflowToolbar;
import q9_model;
import uicore;

private Rect item(Ui* ui, size_t i) @safe
    => ui.rectOf(kid(*ui, gridOf(*ui), i));

// ── grid (ui-q9-grid/src/review_grid_oracles.d) ─────────────────────────────

@("review.codex.13.fitContentAutomaticMinimum") @safe
unittest
{
    static immutable Track[1] cols = [fitContent(Len.px(4))];
    auto ui = new Ui;
    step(ui, 20, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(20)), custom: u.layout(Grid(cols: cols)), children:
            u.text(text: "abcdefghijklmnop", wrap: Wrap.words))));
    assert(item(ui, 0).w == 16, format("fit-content(4) with a min-content of 16: expected 16, got %s", item(ui, 0)));
}

@("review.codex.13.flexSpanHasZeroAutomaticMinimum") @safe
unittest
{
    static immutable Track[2] cols = [fr(), fr()];
    auto ui = new Ui;
    step(ui, 10, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(10)), custom: u.layout(Grid(cols: cols)), children:
            u.text(text: "abcdefghijklmnopqrst", wrap: Wrap.words, data: cell(col: 1, row: 1, colSpan: 2)),
            u.box(data: cell(col: 2, row: 2)))));
    assert(item(ui, 1).x == 5 && item(ui, 1).w == 5, format("spanning flex item: expected second track (5, 5), got %s", item(ui, 1)));
}

@("review.codex.18.largeFlexFactorPreservesSpace") @safe
unittest
{
    static immutable Track[1] cols = [minmax(fnPx(0), fnFr(1_000_000))];
    auto ui = new Ui;
    step(ui, 100, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(100)), custom: u.layout(Grid(cols: cols)), children: u.box())));
    assert(item(ui, 0).w == 100, format("single 10000fr track: expected 100, got %s", item(ui, 0)));
}

@("review.codex.14.definitePlacementBeforeRowLocked") @safe
unittest
{
    static immutable Track[2] cols = [px(4), px(4)];
    static immutable Track[1] rows = [px(1)];
    auto ui = new Ui;
    step(ui, 8, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(8)), custom: u.layout(Grid(cols: cols, rows: rows)), children:
            u.box(data: cell(row: 1)),
            u.box(data: cell(col: 1, row: 1)))));
    assert(item(ui, 0).x == 4, format("definite item reserves first cell: expected x=4, got %s", item(ui, 0)));
}

@("review.codex.18.zeroMinimumAutoFit") @safe
unittest
{
    static immutable Track[1] rep = [minmax(fnPx(0), fnFr())];
    auto ui = new Ui;
    step(ui, 4, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(4)), custom: u.layout(Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, rep))),
            children: u.box(), u.box())));
    assert(item(ui, 1).x == 2 && item(ui, 1).y == 0, format("two auto-fit items should share the first row, got %s", item(ui, 1)));
}

@("review.codex.2.subgridBothAxesCannotGrowImplicitTracks") @safe
unittest
{
    static immutable Track[1] cols = [px(4)];
    static immutable Track[1] rows = [px(2)];
    auto ui = new Ui;
    step(ui, 4, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(4)), custom: u.layout(Grid(cols: cols, rows: rows)), children:
            u.box(custom: u.layout(Grid(subCols: true, subRows: true)), children: u.box(), u.box()))));
    const subNode = kid(*ui, gridOf(*ui), 0);
    const first = ui.rectOf(kid(*ui, subNode, 0));
    const second = ui.rectOf(kid(*ui, subNode, 1));
    assert(first == second && first == Rect(0, 0, 4, 2), format("only one inherited cell: %s and %s", first, second));
}

private struct PublishedWidth
{
    enum rawKids = true;
    static int intrinsic(in PublishedWidth p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const values = ctx.fromHost;
        return values.length ? values[0] : 1;
    }
    static void arrange(in PublishedWidth p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc {}
}

private struct PublishThroughWrapper
{
    enum rawKids = true;
    static void arrange(in PublishThroughWrapper p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const wrapper = ctx.kid(0);
        const participant = ctx.kidOf(wrapper, 0);
        ctx.publish(participant, [1]);
        ctx.setResult(ctx.maxContentOf(wrapper));
        ctx.publish(participant, [9]);
        kids[0].w = ctx.maxContentOf(wrapper);
    }
}

@("review.codex.8.publishInvalidatesAncestorDependency") @safe
unittest
{
    auto ui = new Ui;
    foreach (cached; [false, true])
    {
        ui.intrinsicCache = cached;
        step(ui, 20, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(custom: u.layout(PublishThroughWrapper()), children:
                u.box(children: u.box(custom: u.layout(PublishedWidth()))))));
        assert(item(ui, 0).w == 9, format("after publishing 9, cached=%s, got %s", cached, item(ui, 0)));
    }
}

private struct ThreeWidths
{
    enum rawKids = true;

    static Size measure(in ThreeWidths p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const w = c.boundedW ? c.maxW : 30;
        const a = ctx.heightFor(0, w);
        const b = ctx.heightFor(0, w + 1);
        const d = ctx.heightFor(0, w + 2);
        return Size(w, (a + b + d) / 3);
    }

    static void arrange(in ThreeWidths p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        kids[0].w = inner.w;
        kids[0].h = ctx.heightFor(0, inner.w);
    }
}

private Node widthChain(ref Ui u, int depth) @safe pure nothrow @nogc
{
    if (depth == 0)
        return u.text(text: "x");
    return u.box(custom: u.layout(ThreeWidths()), children: widthChain(u, depth - 1));
}

/// The bound the cache can prove: each distinct (node, width, context) is
/// computed at most once per frame. A three-width chain asks level k (from
/// the top, 1-based) at widths w … w + 2(k − 1): 2k − 1 distinct widths, so
/// Σ (2k − 1) = d² height computations for d levels below the root, and no
/// more. (Linear growth is impossible for this shape: the distinct
/// questions themselves grow quadratically.)
@("review.codex.12.threeWidthsOverDepth") @safe
unittest
{
    auto ui = new Ui;
    foreach (depth; [3, 5, 7])
    {
        step(ui, 30, 20, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: widthChain(u, depth)));
        // the chain's top is asked once by the root's flow (1 width) and once more by arrange (same width),
        // level k at 2k − 1 widths in measure; the leaf text likewise
        ulong distinct;
        foreach (k; 1 .. depth + 1) // the custom levels (the leaf text is not cached: `leafC`)
            distinct += 2 * k - 1;
        distinct += 1; // close measures the top directly (not a cached height query): its layout query is one more
        assert(ui.stats.heightC <= distinct, format("depth %s: %s height computations, %s distinct questions",
            depth, ui.stats.heightC, distinct));
    }
}

@("review.codex.1.occupancyBoundedByExtent") @safe
unittest
{
    static immutable Track[1] cols = [px(1)];
    immutable int[60] children;
    auto ui = new Ui;
    step(ui, 20, 20, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(custom: u.layout(Grid(cols: cols, autoRows: px(1))), children: children[].toUi(u).mapByIndex!(
            n => u.box(data: cell(col: 1, row: 2_000))))));
    assert(item(ui, 59).y == 1_999, format("row 2000: %s", item(ui, 59)));
    // beyond the implicit grid's limit (css-grid-2 §8.4: ±10000 lines) a line clamps, as browsers do
    step(ui, 20, 20, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(custom: u.layout(Grid(cols: cols, autoRows: px(1))), children: children[].toUi(u).mapByIndex!(
            n => u.box(data: cell(col: 1, row: 30_000))))));
    assert(item(ui, 59).y == 9_999, format("row 30000: %s", item(ui, 59)));
}

/// codex asked for `Len.px(33_554_432)` to resolve exactly; a length is ×64
/// in an `int`, so the representable range is ±(2³¹ − 1)/64 px. The fix is
/// that it saturates (stays positive) instead of wrapping negative.
@("review.codex.29.largeLengthsSaturate") @safe
unittest
{
    const v = roundLu(resolve64(Len.px(33_554_432), 0, null));
    assert(v > 0 && v >= 33_554_431, format("positive size should remain positive, got %s", v));
    assert(roundLu(resolve64(Len.px(-40_000_000), 0, null)) < 0);
}

/// codex wanted the middle of three `1fr` tracks to keep its cell when the
/// grid widens from 1 to 2 units. No rule gives that *and* edges within ½
/// unit of exact (exact edges at w = 2 are 0, ⅔, 1⅓, 2): the brief's rule is
/// cumulative edges with total == container, which is what is asserted.
@("review.codex.29.threeFrEdgesWithinHalf") @safe
unittest
{
    static immutable Track[3] cols = [fr(), fr(), fr()];
    auto ui = new Ui;
    foreach (w; [1, 2, 7, 10])
    {
        step(ui, w, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(w)), custom: u.layout(Grid(cols: cols)), children: u.box(), u.box(), u.box())));
        int total;
        foreach (i; 0 .. 3)
        {
            const exactEdge64 = cast(long) w * lu * (i + 1) / 3;
            const edge = item(ui, i).x + item(ui, i).w;
            assert(edge == roundLu(exactEdge64), format("w=%s edge %s = %s", w, i, edge));
            total += item(ui, i).w;
        }
        assert(total == w);
    }
}

private struct NoExplicitBaseline
{
    static Size measure(in NoExplicitBaseline p, Constraints c, scope const(Child)[] kids)
        @safe pure nothrow @nogc => Size(2, 3);

    static void arrange(in NoExplicitBaseline p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc {}
}

@("review.codex.16.baselineCachePreservesFallback") @safe
unittest
{
    static immutable Track[2] cols = [px(4), px(4)];
    auto ui = new Ui;
    foreach (cached; [false, true])
    {
        ui.intrinsicCache = cached;
        step(ui, 8, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(8)), custom: u.layout(Grid(cols: cols, alignItems: GA.baseline)), children:
                u.box(custom: u.layout(NoExplicitBaseline())), u.text(text: "x"))));
        assert(item(ui, 0).y == 0 && item(ui, 1).y == 2,
            format("bottom-edge fallback at y=3, cached=%s, got %s and %s", cached, item(ui, 0), item(ui, 1)));
    }
    ui.intrinsicCache = true;
}

private struct RepeatedContainerProbe
{
    enum rawKids = true;
    static void arrange(in RepeatedContainerProbe p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        cast(void) ctx.heightFor(0, 10);
        cast(void) ctx.heightFor(0, 20);
        cast(void) ctx.heightFor(0, 10);
        const content = ctx.kidOf(ctx.kid(0), 0);
        kids[0].w = ctx.maxContentOf(content);
        kids[0].h = 20;
    }
}

/// codex expected 10 (the context the last query left). Round 1 makes
/// queries side-effect free instead: each establishes its container's width
/// and undoes it on return, so what a later read sees is the committed
/// context — here, before the container is arranged, the provisional basis
/// (the 40-px surface: font 20, "xx" = 20) — with the cache on or off alike.
@("review.codex.9.queriesLeaveNoContext") @safe
unittest
{
    enum font = Len.fluid(10, 20, 10, 20, Basis.container);
    auto ui = new Ui;
    foreach (cached; [false, true])
    {
        ui.intrinsicCache = cached;
        step(ui, 40, 30, Backend.gui, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(custom: u.layout(RepeatedContainerProbe()), children:
                u.box(layout: Lay(w: Sizing.grow, container: true), children: u.text(text: "xx", size: font)))));
        assert(item(ui, 0).w == 20, format("queried at 10, 20, 10; cached=%s; expected the committed context's 20, got %s", cached, item(ui, 0)));
    }
    ui.intrinsicCache = true;
}

@("review.codex.29.fractionalGapsNeedCumulativeRounding") @safe
unittest
{
    static immutable Track[3] cols = [px(1), px(1), px(1)];
    auto ui = new Ui;
    step(ui, 6, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(6)), custom: u.layout(Grid(cols: cols, colGap: Len.px64(32))), children:
            u.box(), u.box(), u.box())));
    assert(item(ui, 2).x == 3, format("third edge exact is 1+.5+1+.5=3, got %s", item(ui, 2)));
}

/// Firefox 150 returns 6 here; the spec's hypothetical edge item gives 9
/// (6 + 5 of padding − the 2-cell first track). Round 1 follows the spec
/// (NOTES: "Firefox disagreements").
@("review.codex.32.subgridUnoccupiedEdgeStillContributesPadding") @safe
unittest
{
    import sparkles.test_runner.skip : skipTest;
    import grid : subgridEdgeHypothetical;
    if (!subgridEdgeHypothetical) // Round 2: the engine follows the three-engine majority until the owner decides
        skipTest("css-grid-2 §9 hypothetical edge items are off (`codex_subgrid_empty_edge_padding` awaits the owner)");
    static immutable Track[2] cols = [px(2), autoTrack()];
    auto ui = new Ui;
    step(ui, 20, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(20)), custom: u.layout(Grid(cols: cols, justifyContent: Content.start)), children:
            u.box(layout: Lay(pad: Pad(5, 0, 0, 0)), custom: u.layout(Grid(subCols: true)),
                data: cell(col: 1, row: 1, colSpan: 2), children:
                u.text(text: "abcdef", data: cell(col: 2))),
            u.box(data: cell(col: 2, row: 2)))));
    assert(item(ui, 1).w == 9, format("second track must fit 6 cells and 3 cells of excess subgrid padding, got %s", item(ui, 1)));
}

@("review.codex.17.subgridAlignsInStandaloneAxis") @safe
unittest
{
    static immutable Track[1] cols = [px(12)];
    static immutable Track[1] rows = [px(2)];
    static immutable Track[1] subRows = [px(1)];
    auto ui = new Ui;
    step(ui, 12, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(12)), custom: u.layout(Grid(cols: cols, rows: rows)), children:
            u.box(layout: Lay(w: Sizing.fixed(4)), custom: u.layout(Grid(rows: subRows, subRows: true)),
                data: cell(justify: GA.end), children: u.text(text: "x")))));
    assert(item(ui, 0) == Rect(8, 0, 4, 2), format("only inherited rows stretch; expected (8,0,4,2), got %s", item(ui, 0)));
}

/// RTL (finding 32): line 1 is on the right.
@("review.codex.32.rtlMirrorsColumns") @safe
unittest
{
    static immutable Track[2] cols = [px(4), px(8)];
    auto ui = new Ui;
    step(ui, 12, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(12)), custom: u.layout(Grid(cols: cols, rtl: true)), children:
            u.box(data: cell(col: 1, row: 1)), u.box(data: cell(col: 2, row: 1)))));
    assert(item(ui, 0) == Rect(8, 0, 4, 0) && item(ui, 1) == Rect(0, 0, 8, 0), format("%s %s", item(ui, 0), item(ui, 1)));
}

// ── geometry (ui-q9-geometry/src/review_geometry_oracles.d) ────────────────

private void frame(Ui* ui, ref DrawList list, int w, int h, scope Node delegate(ref Ui) @safe build, int now = 0) @safe
{
    ui.reset();
    ui.surface = Surface(w, h, Backend.terminal);
    ui.theme = null;
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), build(*ui));
    ui.layOut(w, h);
    list.clear();
    ui.paint(list, now);
    ui.commitStore();
}

@("review.codex.3.emptyListWithStaleSelection") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    frame(ui, list, 20, 10, (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
        u.virtualRows(rows: null, surfaceH: 10, selected: 42)));
    assert(ui.kidsOf(Node(ui.kidsOf(Node(0))[0])).length == 1, "only the bar");
}

@("review.codex.7.anchorOffsetAfterWidthChange") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    VRow[50] rows;
    foreach (i, ref row; rows)
        row = VRow(i + 1, i == 10 ? "abcdefghijklmnopqrstuvwxyzabcdefghijklmn" : "x");
    const listId = Ui.childId(Ui.childId(0, 0), 0);
    ui.store.put(listId).anchorIdx = 10;
    ui.store.put(listId).anchorOff = 30;
    foreach (w; [2, 100])
    {
        frame(ui, list, w, 10, (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
            u.virtualRows(rows: rows[], surfaceH: 10)));
        const n = Node(ui.kidsOf(Node(0))[0]);
        int visible;
        foreach (k; ui.kidsOf(n)[0 .. $ - 1])
            visible += ui.shown(Node(k));
        assert(visible > 0, format("resize to %s: expected visible rows, got %s", w, visible));
    }
}

/// AUT7 + the animation survey (comparison.md, "Hit testing must pick a
/// geometry"): pointer input hits the *presented* rect.
@("review.codex.4.flipPointerMatchesVisibleButton") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int x = 0;
    foreach (now; [0, 1000])
    {
        frame(ui, list, 40, 10, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(4), h: Sizing.fixed(1)), bg: Slot.surface,
                floating: Floating(active: true, x: cast(short) x), animKey: 77,
                onPress: u.on(Q9Msg(PressItem(77))))), now);
        bool paintedAtOrigin;
        foreach (op; list.ops[])
            paintedAtOrigin |= op.kind == OpKind.rect && op.x == 0 && op.y == 0 && op.w == 4;
        assert(paintedAtOrigin);
        assert(ui.pressTarget(0, 0).isSet, format("at %s ms, painted at x=0 but x=0 has no press target", now));
        if (now == 1000)
            assert(!ui.pressTarget(20, 0).isSet, "nothing is painted at its target yet");
        x = 20;
    }
}

@("review.codex.5.hiddenFocusCannotDispatch") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Node focused;
    immutable Item[2] items = [Item(1, "alpha"), Item(2, "beta")];
    foreach (w; [30, 5])
    {
        frame(ui, list, w, 10, (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
            u.overflowToolbar(items: items[])));
        const bar = Node(ui.kidsOf(Node(0))[0]);
        focused = Node(ui.kidsOf(bar)[1]);
        if (w == 5)
            assert(!ui.shown(focused));
        bool delivered;
        ui.dispatch!Q9Msg(focused, (Q9Msg msg) { delivered = true; });
        assert(delivered == (w == 30), format("focused button at width %s: delivered=%s", w, delivered));
    }
}

/// Focus moves off an element that layout hid (to the next focusable in
/// Tab order: the toolbar's "»").
@("review.codex.5.focusReconciledOnHide") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    immutable Item[2] items = [Item(1, "alpha"), Item(2, "beta")];
    Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
        u.overflowToolbar(items: items[]));
    frame(ui, list, 30, 10, b);
    const bar = Node(ui.kidsOf(Node(0))[0]);
    const betaId = (*ui)[Node(ui.kidsOf(bar)[1])].id;
    ui.store.put(betaId).focused = true;
    frame(ui, list, 5, 10, b);
    const more = ui.find(Role.button, "»");
    assert(!ui.store.get(betaId).focused && ui.store.get((*ui)[more].id).focused, "focus moved to »");
}

@("review.codex.6.clippedAnchorCannotActivateOverlay") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    frame(ui, list, 20, 10, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(8), h: Sizing.fixed(1)), scroll: Scroll(y: true), children:
            u.box(layout: Lay(w: Sizing.fixed(6), h: Sizing.fixed(2))),
            u.box(layout: Lay(w: Sizing.fixed(6), h: Sizing.fixed(1)), children:
                u.box(layout: Lay(w: Sizing.fixed(6), h: Sizing.fixed(1)), floating: Floating(active: true, overlay: true),
                    bg: Slot.surface, onPress: u.on(Q9Msg(PressItem(5))))))));
    assert(!ui.pressTarget(0, 3).isSet, "an overlay attached to a fully clipped trigger answered outside the scrollport");
    foreach (op; list.ops[])
        assert(!(op.kind == OpKind.rect && op.slot == Slot.surface), "and it is not painted");
}

@("review.codex.15.duplicateKeysCannotShareState") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    immutable int[2] repeated = [7, 7];
    frame(ui, list, 20, 10, (ref Ui u) => u.box(children: repeated[].toUi(u).mapKeyed!(k => k, k => u.box(children: u.box()))));
    const children = ui.kidsOf(Node(0));
    assert((*ui)[Node(children[0])].id != (*ui)[Node(children[1])].id, "two sibling keys alias the element store");
    const g0 = (*ui)[Node(ui.kidsOf(Node(children[0]))[0])].id, g1 = (*ui)[Node(ui.kidsOf(Node(children[1]))[0])].id;
    assert(g0 != g1, "nor do their descendants");
    assert(ui.stats.duplicateKeys == 1, "and the frame reports it (AUT19)");
}

// finding 11: rect readiness is not result readiness

private struct ReadsLater
{
    ulong source;
    static void arrange(in ReadsLater p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        const s = ctx.laidOut(p.source);
        ctx.setResult(s.resultKnown ? 1 : 0);
    }
}

@("review.codex.11.placedIsNotPublished") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    immutable Item[3] items = [Item(1, "a"), Item(2, "b"), Item(3, "c")];
    const root = Ui.childId(0, 0);
    frame(ui, list, 40, 10, (ref Ui u) => u.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(1)), custom: u.layout(ReadsLater(Ui.childId(root, 1)))),
        u.overflowToolbar(items: items[])));
    assert((*ui)[Node(ui.kidsOf(Node(0))[0])].result == 0, "a later sibling's result is not known before it arranges");
}
