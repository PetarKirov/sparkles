module review_grid_oracles;

import std.format : format;
import fluid;
import grid;
import q2_tests : kid, gridOf, step;
import uicore;

private Rect item(Ui* ui, size_t i) @safe
    => ui.rectOf(kid(*ui, gridOf(*ui), i));

@("review.grid.fitContentAutomaticMinimum") @safe
unittest
{
    enum g = Grid(cols: [fitContent(Len.px(4))]);
    auto ui = new Ui;
    step(ui, 20, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(20)), custom: u.layout(g), children:
            u.text(text: "abcdefghijklmnop", wrap: Wrap.words))));
    assert(item(ui, 0).w == 16, format("fit-content(4) with a min-content of 16: expected 16, got %s", item(ui, 0)));
}

@("review.grid.flexSpanHasZeroAutomaticMinimum") @safe
unittest
{
    enum g = Grid(cols: [fr(), fr()]);
    auto ui = new Ui;
    step(ui, 10, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(10)), custom: u.layout(g), children:
            u.text(text: "abcdefghijklmnopqrst", wrap: Wrap.words, data: cell(col: 1, row: 1, colSpan: 2)),
            u.box(data: cell(col: 2, row: 2)))));
    assert(item(ui, 1).x == 5 && item(ui, 1).w == 5, format("spanning flex item: expected second track (5, 5), got %s", item(ui, 1)));
}

@("review.grid.largeFlexFactorPreservesSpace") @safe
unittest
{
    enum g = Grid(cols: [minmax(fnPx(0), fnFr(1_000_000))]);
    auto ui = new Ui;
    step(ui, 100, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(100)), custom: u.layout(g), children: u.box())));
    assert(item(ui, 0).w == 100, format("single 10000fr track: expected 100, got %s", item(ui, 0)));
}

@("review.grid.definitePlacementBeforeRowLocked") @safe
unittest
{
    enum g = Grid(cols: [px(4), px(4)], rows: [px(1)]);
    auto ui = new Ui;
    step(ui, 8, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(8)), custom: u.layout(g), children:
            u.box(data: cell(row: 1)),
            u.box(data: cell(col: 1, row: 1)))));
    assert(item(ui, 0).x == 4, format("definite item reserves first cell: expected x=4, got %s", item(ui, 0)));
}

@("review.grid.zeroMinimumAutoFit") @safe
unittest
{
    enum g = Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, [minmax(fnPx(0), fnFr())]));
    auto ui = new Ui;
    step(ui, 4, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(4)), custom: u.layout(g), children: u.box(), u.box())));
    assert(item(ui, 1).x == 2 && item(ui, 1).y == 0, format("two auto-fit items should share the first row, got %s", item(ui, 1)));
}

@("review.grid.subgridBothAxesCannotGrowImplicitTracks") @safe
unittest
{
    enum host = Grid(cols: [px(4)], rows: [px(2)]);
    enum sub = Grid(subCols: true, subRows: true);
    auto ui = new Ui;
    step(ui, 4, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(4)), custom: u.layout(host), children:
            u.box(custom: u.layout(sub), children: u.box(), u.box()))));
    const subNode = kid(*ui, gridOf(*ui), 0);
    const first = ui.rectOf(kid(*ui, subNode, 0));
    const second = ui.rectOf(kid(*ui, subNode, 1));
    assert(first == second, format("only one inherited cell: %s and %s", first, second));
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

@("review.cache.publishInvalidatesAncestorDependency") @safe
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

@("review.cache.threeWidthsOverDepth") @safe
unittest
{
    auto ui = new Ui;
    ulong[3] counts;
    foreach (i, depth; [3, 5, 7])
    {
        step(ui, 30, 20, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: widthChain(u, depth)));
        counts[i] = ui.stats.heightC;
    }
    import std.stdio : writeln;
    writeln("three-width chain height computations with cache enabled at depths 3,5,7: ", counts);
    assert(counts[2] - counts[1] == counts[1] - counts[0], format("height computations grow superlinearly: %s", counts));
}

@("review.grid.occupancyUsesSumOfCoordinates") @safe
unittest
{
    enum g = Grid(cols: [px(1)], autoRows: px(1));
    immutable int[60] children;
    auto ui = new Ui;
    step(ui, 20, 20, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(custom: u.layout(g), children: children[].toUi(u).mapByIndex!(
            n => u.box(data: cell(col: 1, row: 20_000))))));
}

@("review.fluid.wrapsLargePositiveLengths") @safe
unittest
{
    const v = roundLu(resolve64(Len.px(33_554_432), 0, null));
    assert(v == 33_554_432, format("positive size should remain positive, got %s", v));
}

@("review.rounding.middleTrackShrinks") @safe
unittest
{
    enum g = Grid(cols: [fr(), fr(), fr()]);
    auto ui = new Ui;
    foreach (w; [1, 2])
    {
        step(ui, w, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(w)), custom: u.layout(g), children: u.box(), u.box(), u.box())));
        assert(item(ui, 1).w == 1, format("middle track should keep its cell when widening to %s, got %s", w, item(ui, 1)));
    }
}

private struct NoExplicitBaseline
{
    static Size measure(in NoExplicitBaseline p, Constraints c, scope const(Child)[] kids)
        @safe pure nothrow @nogc => Size(2, 3);

    static void arrange(in NoExplicitBaseline p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc {}
}

@("review.grid.baselineCachePreservesFallback") @safe
unittest
{
    enum g = Grid(cols: [px(4), px(4)], alignItems: GA.baseline);
    auto ui = new Ui;
    foreach (cached; [false, true])
    {
        ui.intrinsicCache = cached;
        step(ui, 8, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(8)), custom: u.layout(g), children:
                u.box(custom: u.layout(NoExplicitBaseline())), u.text(text: "x"))));
        assert(item(ui, 0).y == 0 && item(ui, 1).y == 2,
            format("bottom-edge fallback at y=3, cached=%s, got %s and %s", cached, item(ui, 0), item(ui, 1)));
    }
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

@("review.cache.heightHitLeavesWrongContainerBasis") @safe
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
        assert(item(ui, 0).w == 10, format("queried at 10, 20, 10; cached=%s; expected text max-content=10, got %s", cached, item(ui, 0)));
    }
}

@("review.grid.fractionalGapsNeedCumulativeRounding") @safe
unittest
{
    enum g = Grid(cols: [px(1), px(1), px(1)], colGap: Len.px64(32));
    auto ui = new Ui;
    step(ui, 6, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(6)), custom: u.layout(g), children: u.box(), u.box(), u.box())));
    assert(item(ui, 2).x == 3, format("third edge exact is 1+.5+1+.5=3, got %s", item(ui, 2)));
}

@("review.grid.subgridUnoccupiedEdgeStillContributesPadding") @safe
unittest
{
    enum host = Grid(cols: [px(2), autoTrack()], justifyContent: Content.start);
    enum sub = Grid(subCols: true);
    auto ui = new Ui;
    step(ui, 20, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(20)), custom: u.layout(host), children:
            u.box(layout: Lay(pad: Pad(5, 0, 0, 0)), custom: u.layout(sub),
                data: cell(col: 1, row: 1, colSpan: 2), children:
                u.text(text: "abcdef", data: cell(col: 2))),
            u.box(data: cell(col: 2, row: 2)))));
    assert(item(ui, 1).w == 9, format("second track must fit 6 cells and 3 cells of excess subgrid padding, got %s", item(ui, 1)));
}

@("review.grid.subgridAlignsInStandaloneAxis") @safe
unittest
{
    enum host = Grid(cols: [px(12)], rows: [px(2)]);
    enum sub = Grid(rows: [px(1)], subRows: true);
    auto ui = new Ui;
    step(ui, 12, 8, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(12)), custom: u.layout(host), children:
            u.box(layout: Lay(w: Sizing.fixed(4)), custom: u.layout(sub),
                data: cell(justify: GA.end), children: u.text(text: "x")))));
    assert(item(ui, 0) == Rect(8, 0, 4, 2), format("only inherited rows stretch; expected (8,0,4,2), got %s", item(ui, 0)));
}
