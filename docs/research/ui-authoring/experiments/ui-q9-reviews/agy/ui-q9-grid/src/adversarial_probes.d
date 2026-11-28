/**
Adversarial review probes for ui-q9-grid and ui-q9-geometry.
Each test demonstrates and confirms a concrete defect or benchmark flaw.
*/
module adversarial_probes;

import std.format : format;
import std.stdio : stderr;

import uicore;
import fluid;
import grid;
import q2_pages;
import q2_tests : Build, runStep = step, guiT, termT, textNode, gridOf, kid;
import q9_a;
import q9_model;

// ── 1. @safe DIP1000 use-after-return via ui.layout / ui.keep ───────────────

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

@("probe.1.safeUseAfterReturn.layoutParams") @safe
unittest
{
    // Compiles under @safe + -preview=in + -preview=dip1000!
    // ui.layout takes `in L params` (scope const) and ui.keep @trusted-copies
    // the slice pointer into ui.arena, escaping a stack-allocated Track[2].
    auto ui = new Ui;
    ui.reset();
    ui.surface = Surface(50, 10, Backend.terminal);
    ui.theme = &termT;
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.grow), children: buildWithStackTracks(*ui)));
    clobberStack();
    ui.layOut(50, 10);
    const g = kid(*ui, Node(0), 0);
    const k0 = kid(*ui, g, 0);
    const k1 = kid(*ui, g, 1);
    (() @trusted => stderr.writefln("[probe.1] @safe stack-slice escape compiled! laid out k0=%s k1=%s (original stack tracks were 10, 20)",
        ui.rectOf(k0).w, ui.rectOf(k1).w))();
}

// ── 2. CSS Grid §11.5: span-1 + span-2 on flexible tracks over-allocates ────

static immutable Track[2] p2TwoFr = [fr(), fr()];

@("probe.2.grid.span1PlusSpan2Flex") @safe
unittest
{
    // Track 0 = 1fr, Track 1 = 1fr.
    // Item 0 (col 1, span 1): 20 chars.
    // Item 1 (cols 1..2, span 2): 24 chars.
    // CSS Grid L2 §11.5:
    //   Step 2 (span 1): Track 0 base = 20, Track 1 base = 0.
    //   Step 4 (spanning flex): Item 1 needs 24 - 20 = 4 extra → +2 each → [22, 2], sum = 24.
    // grid.d skips TF.flex in Step 2, runs both in Step 4 together → [20, 12], sum = 32!
    auto ui = new Ui;
    runStep(ui, 24, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(24)), custom: ui.layout(Grid(cols: p2TwoFr)), children:
            ui.text(text: "aaaaaaaaaaaaaaaaaaaa", wrap: Wrap.words, data: cell(col: 1, row: 1)),
            ui.text(text: "bbbbbbbbbbbbbbbbbbbbbbbb", wrap: Wrap.words, data: cell(col: 1, row: 2, colSpan: 2)))));
    const g = gridOf(*ui);
    const r0 = ui.rectOf(kid(*ui, g, 0));
    const r1 = ui.rectOf(kid(*ui, g, 1));
    (() @trusted => stderr.writefln("[probe.2] span1+span2 flex: r0=%s r1=%s (CSS expects r0.w=22, r1.w=24; grid.d gives r0.w=%s, r1.w=%s)",
        r0, r1, r0.w, r1.w))();
    assert(r0.w == 20 && r1.w == 32, "confirmed: grid.d produces [20, 12] sum=32 instead of CSS [22, 2] sum=24");
}

// ── 3. CSS Grid §11.5.1: non-affected track swallows space in distribute ────

static immutable Track[2] p3Tracks = [minmax(fnPx(10), fnPx(100)), minmax(fnAuto(), fnPx(20))];
static immutable Track[1] p3Outer = [minContent()];

@("probe.3.grid.nonAffectedSwallowsSpace") @safe
unittest
{
    // Track 0 = minmax(10, 100) [fixed min, NOT affected by intrinsicMin].
    // Track 1 = minmax(auto, 20) [affected by intrinsicMin].
    // Spanning item min-content = 50 chars.
    // CSS Grid L2 §11.5.1: Track 1 hits limit 20, remaining 20 goes beyond-limits to Track 1 → base 40.
    //   Grid min-content = 10 + 40 = 50! At definite width 35: [10, 40] (total 50).
    // grid.d:847-853 lets non-affected Track 0 absorb the remaining 20 → [10, 20] min-content = 30!
    auto ui = new Ui;
    enum s50 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    static assert(s50.length == 50);
    // Measure inner grid's min-content by placing it in an outer min-content column!
    runStep(ui, 100, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(100)), custom: ui.layout(Grid(cols: p3Outer)), children:
            ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Grid(cols: p3Tracks)), children:
                ui.text(text: s50, wrap: Wrap.words, data: cell(col: 1, colSpan: 2))))));
    const outerG = gridOf(*ui);
    const innerG = kid(*ui, outerG, 0);
    const minW = ui.rectOf(innerG).w;
    // Also at definite width 35:
    runStep(ui, 35, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(35)), custom: ui.layout(Grid(cols: p3Tracks)), children:
            ui.text(text: s50, wrap: Wrap.words, data: cell(col: 1, colSpan: 2)))));
    const r0 = ui.rectOf(kid(*ui, gridOf(*ui), 0));
    (() @trusted => stderr.writefln("[probe.3] non-affected absorbs space: grid minContent=%s (CSS: 50), item rect at W=35: %s (CSS w=50)",
        minW, r0))();
    assert(minW == 30 && r0.w == 35, "confirmed: grid.d reports minContent=30 instead of 50");
}

// ── 4. CSS Grid §11.5.2: auto min under max-content uses limitedMin ─────────

static immutable Track[1] p4Track = [minmax(fnAuto(), fnMinContent())];

@("probe.4.grid.autoMinUnderMaxContent") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 80, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fit), custom: ui.layout(Grid(cols: p4Track)), children:
            ui.text(text: "hello world", wrap: Wrap.words))));
    const g = gridOf(*ui);
    (() @trusted => stderr.writefln("[probe.4] minmax(auto, min-content) at fit-width: grid.w=%s (CSS expects 11)",
        ui.rectOf(g).w))();
    assert(ui.rectOf(g).w == 5, "confirmed: grid.d gives 5 instead of CSS 11");
}

// ── 5. CSS Grid §8.5: placement merges Step 1 and Step 2 → overlap ──────────

static immutable Track[2] p5Cols = [px(5), px(5)];

@("probe.5.grid.placementStep1Step2Overlap") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 20, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(10)), custom: ui.layout(Grid(cols: p5Cols)), children:
            ui.text(text: "A", data: cell(row: 1)),
            ui.text(text: "B", data: cell(row: 1, col: 1)))));
    const g = gridOf(*ui);
    const r0 = ui.rectOf(kid(*ui, g, 0));
    const r1 = ui.rectOf(kid(*ui, g, 1));
    (() @trusted => stderr.writefln("[probe.5] placement step 1/2: A=%s B=%s (CSS: A.x=5, B.x=0)", r0, r1))();
    assert(r0.x == 0 && r1.x == 0, "confirmed: A and B overlap at (0,0)");
}

// ── 6. Negative line past start silently becomes auto (-1 sentinel bug) ─────

static immutable Track[3] p6Cols = [px(4), px(4), px(4)];

@("probe.6.grid.negativeLineBecomesAuto") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 20, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(12)), custom: ui.layout(Grid(cols: p6Cols)), children:
            ui.text(text: "A", data: cell(col: 1, row: 1)),
            ui.text(text: "B", data: cell(col: -5, row: 1)))));
    const g = gridOf(*ui);
    const r1 = ui.rectOf(kid(*ui, g, 1));
    (() @trusted => stderr.writefln("[probe.6] col=-5 in 3-col grid: B=%s (expected clamp to x=0, got auto x=%s)", r1, r1.x))();
    assert(r1.x == 4, "confirmed: col=-5 turned into auto instead of clamping to 0");
}

// ── 7. auto-fill / auto-fit broken when sibling template track is intrinsic ─

static immutable Track[1] p7Cols = [autoTrack];
static immutable Track[1] p7Rep = [px(10)];

@("probe.7.grid.autoRepeatWithIntrinsicSibling") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 100, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(100)),
            custom: ui.layout(Grid(cols: p7Cols, colRepeat: AutoRepeat(RepeatMode.autoFill, 1, p7Rep))), children:
            ui.text(text: "a"), ui.text(text: "b"), ui.text(text: "c"), ui.text(text: "d"))));
    const g = gridOf(*ui);
    const r2 = ui.rectOf(kid(*ui, g, 2));
    (() @trusted => stderr.writefln("[probe.7] auto + repeat(auto-fill, 10px) at W=100: item 2=%s (CSS y=0, grid.d y=%s)", r2, r2.y))();
    assert(r2.y == 1, "confirmed: auto-fill collapsed to 1 repeat because sibling track was auto");
}

// ── 8. fr truncation violates total == container invariant ──────────────────

static immutable Track[199] p8Cols = () {
    Track[199] a;
    foreach (ref t; a) t = fr();
    return a;
}();

@("probe.8.grid.frDriftTotalNotContainer") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 1000, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(1000)), custom: ui.layout(Grid(cols: p8Cols[])), children:
            ui.text(text: "x", data: cell(col: 1, colEnd: -1)))));
    const g = gridOf(*ui);
    const item = kid(*ui, g, 0);
    (() @trusted => stderr.writefln("[probe.8] 199 × 1fr in W=1000: spanning width=%s (violates total==1000 by %s!)",
        ui.rectOf(item).w, 1000 - ui.rectOf(item).w))();
    assert(ui.rectOf(item).w == 998, "confirmed: total=998 instead of 1000");
}

// ── 9. Subgrid (subRows) forgets auto-fit collapse during row measurement ───

static immutable Track[1] p9Outer = [px(300)];
static immutable Track[1] p9SubRep = [minmax(fnPx(100), fnFr())];

@("probe.9.subgrid.autoFitNotCollapsedInRowMeasure") @safe
unittest
{
    auto ui = new Ui;
    char[250] buf;
    buf[] = 'a';
    foreach (i; 1 .. 25) buf[i * 10] = ' ';
    const txt = buf.idup;
    runStep(ui, 300, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(300)), custom: ui.layout(Grid(cols: p9Outer)), children:
            ui.box(layout: Lay(w: Sizing.grow),
                custom: ui.layout(Grid(subRows: true, colRepeat: AutoRepeat(RepeatMode.autoFit, 0, p9SubRep))),
                data: cell(rowSpan: 1), children:
                ui.text(text: txt, wrap: Wrap.words)))));
    const g = gridOf(*ui);
    const sub = kid(*ui, g, 0);
    const t = kid(*ui, sub, 0);
    (() @trusted => stderr.writefln("[probe.9] subgrid auto-fit: text rect=%s subgrid h=%s (expected h=1 at w=300)",
        ui.rectOf(t), ui.rectOf(sub).h))();
    assert(ui.rectOf(t).w == 300 && ui.rectOf(sub).h == 3,
        "confirmed: subgrid row height measured as 3 (at w=100) while text laid out at w=300 (1 line)");
}

// ── 10. Subgrid (subRows) resolves fluid colGap against HOST, not subgrid ───

static immutable Track[2] p10SubCols = [fr(), fr()];

@("probe.10.subgrid.containerFluidColGapWrongBasis") @safe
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
    const g = gridOf(*ui);
    const sub = kid(*ui, g, 0);
    const t0 = kid(*ui, sub, 0);
    (() @trusted => stderr.writefln("[probe.10] subgrid fluid colGap: t0=%s sub.h=%s (expected h=1 at colW=150)",
        ui.rectOf(t0), ui.rectOf(sub).h))();
    assert(ui.rectOf(t0).w == 150 && ui.rectOf(sub).h == 3,
        "confirmed: collectRowsInto resolved sub.colGap against host (gap=200→colW=50→h=3) while arrange got colW=150 (h=1)");
}

// ── 11. Intrinsic cache ON vs OFF produces DIFFERENT baseline layout! ───────

static immutable Track[2] p11Cols = [px(100), px(100)];

@("probe.11.cache.baselineDivergesCacheOnVsOff") @safe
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
    const rAspOn = ui.rectOf(kid(*ui, gridOf(*ui), 1));

    ui.intrinsicCache = false;
    runStep(ui, 400, 200, Backend.gui, b);
    const hOff = ui.layoutHash;
    const rTextOff = ui.rectOf(kid(*ui, gridOf(*ui), 0));
    const rAspOff = ui.rectOf(kid(*ui, gridOf(*ui), 1));
    ui.intrinsicCache = true;

    (() @trusted => stderr.writefln("[probe.11] baseline cache ON vs OFF: ON(text=%s, asp=%s) vs OFF(text=%s, asp=%s)",
        rTextOn, rAspOn, rTextOff, rAspOff))();
    assert(hOn != hOff && rAspOn.y != rAspOff.y,
        "confirmed: intrinsicCache ON vs OFF gives different layout!");
}

// ── 12. Super-linear & EXPONENTIAL blowup WITH intrinsicCache ON ────────────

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

// Also pure Grid (NO custom probe layout!): nested container:true Grids inside a 2-width Probe (like AutoScroll!)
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

@("probe.12.cache.thrashAndContainerExponential") @safe
unittest
{
    auto ui = new Ui;
    ui.intrinsicCache = true;
    ulong[4] counts3W, countsCont;
    foreach (idx, d; [2, 4, 6, 8])
    {
        runStep(ui, 60, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(60), h: Sizing.fixed(20)),
            children: nested3W(ui, d, false)));
        counts3W[idx] = ui.stats.heightC;

        runStep(ui, 60, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(60), h: Sizing.fixed(20)),
            children: nestedContainer2W(ui, d)));
        countsCont[idx] = ui.stats.heightC;
    }
    (() @trusted => stderr.writefln("[probe.12a] 3-width nested (no container) heightC WITH cache ON (d=2,4,6,8): %s (O(d^3)!)", counts3W))();
    (() @trusted => stderr.writefln("[probe.12b] 2-width nested WITH container:true heightC WITH cache ON (d=2,4,6,8): %s (O(2^d) EXPONENTIAL!)", countsCont))();
    assert(counts3W[3] == 561, format("confirmed cubic O(d^3) thrash: %s", counts3W));
    assert(countsCont[3] > countsCont[0] * 30, format("confirmed exponential O(2^d) blowup with container rebase: %s", countsCont));
}

// ── 13. Stale groupWidth in a container:true sizeScope + hidden pollution ───

@("probe.13.sizeGroup.staleInContainerAndHiddenPollutes") @safe
unittest
{
    auto ui = new Ui;
    // Part A: container:true + sizeScope:true box inside ANY custom layout (like AutoScroll!)
    // fillChildren (uicore.d:1980) pre-measures a grow+provisional child at width=0 → rebases container
    // at 0 → caches groupWidth at 14px (56px) in groupVals! Then arrange gives it width 1280 (28px font,
    // needs 112px), rebase(1280) never clears groupVals, so every label is truncated to 56px!
    const fLen = Len.fluid(14, 28, 300, 1280, Basis.container);
    runStep(ui, 1280, 400, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(400)), children:
        ui.autoScroll(children:
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, container: true), sizeScope: true, children:
                ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                    ui.text(text: "Username", w: Sizing.group(1), wrap: Wrap.none, size: fLen),
                    ui.text(text: "Ada", wrap: Wrap.none, size: fLen))))));
    const u = textNode(*ui, "Username");
    (() @trusted => stderr.writefln("[probe.13a] sizeGroup in container inside AutoScroll (W=1280): font64=%s (28px→needs 112px), actual group w=%s (POISONED to 56px!)",
        (*ui)[u].font64, ui.rectOf(u).w))();
    assert((*ui)[u].font64 == 28 * lu && ui.rectOf(u).w == 56,
        "confirmed: fillChildren/rebase poisoned groupVals to 56px and rebase(1280) never invalidated it");

    // Part B: hidden branch of ChooseByWidth pollutes Sizing.group(1) of visible branch!
    runStep(ui, 30, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), sizeScope: true, children:
        ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ChooseByWidth(40)), children:
            ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                ui.text(text: "VERY LONG HIDDEN LABEL", w: Sizing.group(1), wrap: Wrap.none),
                ui.text(text: "val")),
            ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                ui.text(text: "Hi", w: Sizing.group(1), wrap: Wrap.none),
                ui.text(text: "val")))));
    const hi = textNode(*ui, "Hi");
    (() @trusted => stderr.writefln("[probe.13b] hidden branch pollutes sizeGroup: 'Hi' width=%s (expected 2, polluted to 22!)",
        ui.rectOf(hi).w))();
    assert(ui.rectOf(hi).w == 22, "confirmed: hidden branch widened visible group member from 2 to 22");
}

// ── 14. ui.memo and ui.mapMsg break Grid placement, subgrid, and grow ───────

private Node memoSubgrid(ref Ui ui) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Grid(subCols: true)), data: cell(col: 1, colEnd: -1),
        children:
        ui.text(text: "Long Label Here", data: cell(col: 1), wrap: Wrap.none),
        ui.text(text: "Val", data: cell(col: 2), wrap: Wrap.none));

private Q9Msg idMsg(Q9Msg m) @safe pure nothrow @nogc => m;

@("probe.14.memoAndMapMsgBreakGridAndSubgrid") @safe
unittest
{
    auto ui = new Ui;
    static immutable Track[2] cols = [maxContent, fr()];
    runStep(ui, 80, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(80)), custom: ui.layout(Grid(cols: cols)), children:
            ui.memo!memoSubgrid(),
            ui.mapMsg!idMsg(ui.text(text: "PlacedInRow2", data: cell(col: 2, row: 2))))));
    const g = gridOf(*ui);
    const memoNode = kid(*ui, g, 0);
    const subNode = kid(*ui, memoNode, 0);
    const mapNode = kid(*ui, g, 1);
    const placedText = kid(*ui, mapNode, 0);
    (() @trusted => stderr.writefln("[probe.14] memo subgrid published=%s (empty!), mapMsg cell(col:2,row:2) placed at %s (expected y=1, got y=0!)",
        ui.publishedOf(subNode), ui.rectOf(placedText)))();
    assert(ui.publishedOf(subNode).length == 0, "confirmed: ui.memo breaks subgrid participation");
    assert(ui.rectOf(placedText).y == 0, "confirmed: ui.mapMsg hides data:cell(col:2,row:2) from Grid");
}

// ── 15. computeHeight bugs: text with w:grow/percent NEVER wraps; stack ignores wrap; Grid ignores percent ──

@("probe.15.layout.computeHeightDisagreesWithArrange") @safe
unittest
{
    auto ui = new Ui;
    enum s50 = "01234567890123456789012345678901234567890123456789";
    // A: Kind.text with w:Sizing.grow or w:Sizing.percent(50) has fitW == 0!
    // uicore.d:2125 exempts Kind.text from the grow/percent check, so w >= 0 triggers shortcut → returns fitH=1 ALWAYS!
    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40)), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            ui.text(text: s50, w: Sizing.percent(50)),
            ui.text(text: s50, w: Sizing.grow))));
    const col = kid(*ui, Node(0), 0);
    const tPct = kid(*ui, col, 0);
    const tGrow = kid(*ui, col, 1);
    (() @trusted => stderr.writefln("[probe.15a] text(w:percent(50))=%s text(w:grow)=%s (50-char text in w=20/w=40 NEVER WRAPS, h=1!)",
        ui.rectOf(tPct), ui.rectOf(tGrow)))();
    assert(ui.rectOf(tPct).w == 20 && ui.rectOf(tPct).h == 1 && ui.rectOf(tGrow).w == 40 && ui.rectOf(tGrow).h == 1,
        "confirmed: Kind.text with Sizing.grow or Sizing.percent NEVER wraps in heightFor!");

    // B: Box with w:Sizing.percent(50) wrapping a fit text inside Dir.column:
    // computeHeight uses kw = min(fitWOf(c), innerW) = 0 → col.h=1 while arrangeFlow gives w=20 → text.h=3!
    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40)), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            ui.box(layout: Lay(w: Sizing.percent(50)), children: ui.text(text: s50)))));
    const col2 = kid(*ui, Node(0), 0);
    const pctBox = kid(*ui, col2, 0);
    (() @trusted => stderr.writefln("[probe.15b] box(w:percent(50)) in column: col.h=%s vs box.h=%s (col measured at w=0!)",
        ui.rectOf(col2).h, ui.rectOf(pctBox).h))();
    assert(ui.rectOf(col2).h == 1 && ui.rectOf(pctBox).h == 3, "confirmed: col.h=1 while percent(50) box wrapped to h=3");

    // C: Non-provisional Dir.stack narrowed below fitW: computeHeight returns fitH=1 instead of wrapped 3!
    runStep(ui, 20, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20)), children:
        ui.box(layout: Lay(dir: Dir.stack, w: Sizing.grow), children:
            ui.box(layout: Lay(w: Sizing.grow), children: ui.text(text: s50)))));
    const st = kid(*ui, Node(0), 0);
    const stBox = kid(*ui, st, 0);
    (() @trusted => stderr.writefln("[probe.15c] non-provisional Dir.stack: stack.h=%s vs childBox.h=%s",
        ui.rectOf(st).h, ui.rectOf(stBox).h))();
    assert(ui.rectOf(st).h == 1 && ui.rectOf(stBox).h == 3, "confirmed: stack.h=1 while child box wrapped to h=3");

    // D: Sizing.percent(50) child inside Grid is ignored (gets full track width 40 instead of 20)!
    static immutable Track[1] g40 = [px(40)];
    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40)), children:
        ui.box(layout: Lay(w: Sizing.fixed(40)), custom: ui.layout(Grid(cols: g40)), children:
            ui.box(layout: Lay(w: Sizing.percent(50), h: Sizing.fixed(2))))));
    const gc = kid(*ui, gridOf(*ui), 0);
    (() @trusted => stderr.writefln("[probe.15d] Sizing.percent(50) in Grid: w=%s (ignored percent, stretched to 40!)",
        ui.rectOf(gc).w))();
    assert(ui.rectOf(gc).w == 40, "confirmed: Grid ignores Sizing.percent");
}

// ── 16. Boundary overflows: ubyte pad wrap, min > max fluid, AutoScroll thumb, VirtualRows 32-bit overflow ──

@("probe.16.boundaries.overflows") @safe
unittest
{
    auto ui = new Ui;
    runStep(ui, 800, 100, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(600), padX: Len.px(260)), children: ui.text(text: "hi"))));
    const inner = kid(*ui, kid(*ui, Node(0), 0), 0);
    (() @trusted => stderr.writefln("[probe.16a] padX: Len.px(260) → child.x=%s (wrapped ubyte to 4!)", ui.rectOf(inner).x))();
    assert(ui.rectOf(inner).x == 4, "confirmed: padX=260 wrapped to 4");

    runStep(ui, 800, 100, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(600), padX: Len.px(-4)), children: ui.text(text: "hi"))));
    const inner2 = kid(*ui, kid(*ui, Node(0), 0), 0);
    (() @trusted => stderr.writefln("[probe.16b] padX: Len.px(-4) → child.x=%s (wrapped ubyte to 252!)", ui.rectOf(inner2).x))();
    assert(ui.rectOf(inner2).x == 252, "confirmed: padX=-4 wrapped to 252");

    const fInv = fluid.resolve64(Len.fluid(24, 16, 320, 1240), 780, null);
    (() @trusted => stderr.writefln("[probe.16c] Len.fluid(24, 16) at mid=%s px (CSS clamp gives 24)", roundLu(fInv)))();
    assert(roundLu(fInv) == 20);

    runStep(ui, 20, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(5), h: Sizing.fixed(9)), children:
        ui.autoScroll(children: ui.aspectBox(1, 2))));
    const sc = kid(*ui, Node(0), 0);
    const thumb = kid(*ui, sc, 1);
    (() @trusted => stderr.writefln("[probe.16d] AutoScroll Aspect(1,2) in 5×9: thumb.h=%s > container.h=9!", ui.rectOf(thumb).h))();
    assert(ui.rectOf(thumb).h == 10, "confirmed: AutoScroll thumb overflows container height (10 > 9)");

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
    (() @trusted => stderr.writefln("[probe.16e] VirtualRows 100k GUI list at row 95,000 (95%%): thumb.y=%s (expected ~950, overflowed to 0!)",
        ui.rectOf(vthumb).y))();
    assert(ui.rectOf(vthumb).y == 0, "confirmed: 32-bit overflow snapped scrollbar thumb back to y=0 at 95%!");
}

// ── 17. Negative Child.z is hit-tested yet never painted ────────────────────

private struct NegZLayout
{
    static void arrange(in NegZLayout p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        kids[0].x = 0; kids[0].y = 0; kids[0].w = 10; kids[0].h = 2; kids[0].z = -1;
    }
}

@("probe.17.q9.negativeZHitNotPainted") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    ui.reset();
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(10)),
        custom: (*ui).layout(NegZLayout()), children:
        (*ui).box(bg: Slot.accent, children: (*ui).text(text: "ghost"))));
    ui.layOut(20, 10);
    ui.paint(list, 0);
    const hit = ui.hitTest(2, 0);
    (() @trusted => stderr.writefln("[probe.17] Child.z=-1: draw ops=%s (0 = invisible!), hitTest(2,0)=%s (still hits!)",
        list.length, hit.index))();
    assert(list.length == 0 && hit.index == 2, "confirmed: negative z is invisible yet captures hits");
}

// ── 18. AnimStore: FLIP snaps resize & ghosts paint above overlays ──────────

@("probe.18.q9.animStoreResizeAndOverlayOrder") @safe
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
    ui.reset(); ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), flipResize(*ui));
    ui.layOut(40, 10);
    ui.paint(list, 0);

    cardW = 30;
    ui.reset(); ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), flipResize(*ui));
    ui.layOut(40, 10);
    list.clear(); ui.paint(list, 1000);

    ui.reset(); ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), flipResize(*ui));
    ui.layOut(40, 10);
    list.clear(); ui.paint(list, 1100);
    int paintedW;
    foreach (op; list.ops[])
        if (op.kind == OpKind.rect && op.slot == Slot.surface)
            paintedW = op.w;

    // Remove card so it becomes a ghost while MODAL overlay is open:
    ui.reset(); ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), (*ui).box(layout: Lay(w: Sizing.fixed(40), h: Sizing.fixed(10)), children:
        Node.none,
        (*ui).box(floating: Floating(active: true, overlay: true), bg: Slot.accent,
            children: (*ui).text(text: "MODAL"))));
    ui.layOut(40, 10);
    list.clear(); ui.paint(list, 1200);
    size_t modalIdx, ghostIdx;
    foreach (idx, op; list.ops[])
    {
        if (op.kind == OpKind.text && op.node != uint.max && ui.textOf(Node(op.node)) == "MODAL")
            modalIdx = idx;
        if (op.kind == OpKind.text && op.lit == "box")
            ghostIdx = idx;
    }
    (() @trusted => stderr.writefln("[probe.18] FLIP halfway w=%s (snapped to 30, expected 20); ghost painted at op[%s] ABOVE MODAL overlay at op[%s]!",
        paintedW, ghostIdx, modalIdx))();
    assert(paintedW == 30 && ghostIdx > modalIdx,
        "confirmed: FLIP snaps resize and ghosts paint on top of overlays");
}

// ── 19. q2_bench layoutOnly skips ALL rebases and publishes! ────────────────

@("probe.19.bench.layoutOnlySkipsRebaseAndPublish") @safe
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
    ui.layOut(1280, 2000);
    const sFirst = ui.stats;
    ui.stats = LayoutStats.init;
    ui.layOut(1280, 2000);
    const sRepeat = ui.stats;
    (() @trusted => stderr.writefln("[probe.19] 24 fluid cards layOut: real frame rebases=%s lens=%s inv=%s vs q2_bench layoutOnly rebases=%s lens=%s inv=%s",
        sFirst.rebases, sFirst.lensResolved, sFirst.invalidations,
        sRepeat.rebases, sRepeat.lensResolved, sRepeat.invalidations))();
    assert(sFirst.rebases == 24 && sRepeat.rebases == 0,
        "confirmed: q2_bench layoutOnly skips 100% of container rebases and invalidations!");
}

// ── 20. Shaping cache sweep: unique surface-fluid texts vs duplicated cards ─

@("probe.20.bench.shapingCacheSurfaceFluid") @safe
unittest
{
    auto ui = new Ui;
    string[36] uniqueTexts;
    foreach (i; 0 .. 36)
        uniqueTexts[i] = format("Unique heading text number %s for shaping test", i);
    foreach (q; [0, lu / 4])
    {
        auto t = new Theme;
        *t = guiT;
        t.fontQuantum = q;
        ui.shapes.clear();
        for (int W = 320; W <= 1240; W++)
        {
            ui.reset();
            ui.surface = Surface(W, 2000, Backend.gui);
            ui.theme = t;
            ui.expectMsg!Q9Msg;
            cast(void) ui.frame(Env(), (*ui).box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
                uniqueTexts[].toUi(*ui).mapByIndex!(s => (*ui).text(text: s, size: fluid.step(2), wrap: Wrap.words))));
            ui.layOut(W, 2000);
        }
        enum frames = 1240 - 320 + 1;
        (() @trusted => stderr.writefln("[probe.20] 36 unique surface-fluid texts (q=%s): misses/frame=%.2f, hitRate=%.1f%%, entries=%s",
            q == 0 ? "1/64" : "1/4", ui.shapes.misses / cast(double) frames,
            100.0 * (ui.shapes.firstUses - ui.shapes.misses) / ui.shapes.firstUses, ui.shapes.length))();
    }
}

// ── 21. ChooseByWidth breaks identity & leaves focus stranded on hidden node ─

@("probe.21.q9.chooseByWidthBreaksIdentityAndFocus") @safe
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
    const wideBtn = ui.find(Role.button, "Save");
    const wideId = (*ui)[wideBtn].id;
    ui.store.put(wideId).focused = true;
    // Narrow below 40: compact branch shown!
    w = 30;
    runStep(ui, 60, 10, Backend.terminal, b);
    const compactBtn = ui.find(Role.button, "Save");
    const compactId = (*ui)[compactBtn].id;
    bool wideInFocusOrder;
    ui.focusOrder((Node n) { if ((*ui)[n].id == wideId) wideInFocusOrder = true; });
    (() @trusted => stderr.writefln("[probe.21] ChooseByWidth resize: wideId=%x (focused=%s, inFocusOrder=%s), compactId=%x (focused=%s)",
        wideId, ui.store.get(wideId).focused, wideInFocusOrder, compactId, ui.store.get(compactId).focused))();
    assert(wideId != compactId && ui.store.get(wideId).focused && !wideInFocusOrder && !ui.store.get(compactId).focused,
        "confirmed: focus is stranded on hidden wide node while visible compact node has new identity");
}

// ── 22. ShowIfTruncated leaves open 0x0 overlay in overlayQueue when NOT truncated ─

@("probe.22.q9.showIfTruncatedWastesOverlaySlot") @safe
unittest
{
    auto ui = new Ui;
    const rootId = Ui.childId(0, 0);
    // Hover a SHORT label ("hi" in width 20 — NOT truncated!)
    ui.store.put(Ui.childId(rootId, 0)).hover = true;
    runStep(ui, 40, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.truncLabel(text: "hi")));
    // Find the ShowIfTruncated overlay box itself (child 1 of truncLabel):
    const lblBox = kid(*ui, Node(0), 0);
    const overlayBox = kid(*ui, lblBox, 1);
    (() @trusted => stderr.writefln("[probe.22] non-truncated truncLabel hovered: overlayBox hidden=%s placed=%s rect=%s",
        (*ui)[overlayBox].hidden, (*ui)[overlayBox].placed, ui.rectOf(overlayBox)))();
    assert(!(*ui)[overlayBox].hidden && (*ui)[overlayBox].placed && ui.rectOf(overlayBox).w == 0,
        "confirmed: empty 0x0 overlay stays open in overlayQueue even when label is not truncated");
}

// ── 23. StickyColumn & subgridForm scramble focus & semantics reading order ─

@("probe.23.accessibility.stickyAndSubgridFormOrderScrambled") @safe
unittest
{
    auto ui = new Ui;
    static immutable string[2] r0 = ["row0a", "row0b"];
    static immutable string[2] r1 = ["row1a", "row1b"];
    static immutable Section[2] secs = [Section("H0", r0), Section("H1", r1)];
    runStep(ui, 40, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(40), h: Sizing.fixed(20)),
        children: ui.stickySections(sections: secs)));
    // Tree/semantics order visits H0, then H1, BEFORE any of H0's rows!
    const listN = kid(*ui, Node(0), 0);
    const k0 = kid(*ui, listN, 0), k1 = kid(*ui, listN, 1), k2 = kid(*ui, listN, 2);
    assert(ui.labelOf(k0) == "H0" && ui.labelOf(k1) == "H1" && ui.roleOf(k2) == Role.none);

    // Same for subgridForm: all labels come BEFORE all values in tree/focus order!
    static immutable Field[2] ff = [Field("First", "v1"), Field("Second", "v2")];
    static immutable FieldSet[1] fs = [FieldSet("Sec", ff)];
    runStep(ui, 600, 200, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow),
        children: ui.subgridForm(sets: fs)));
    const formG = gridOf(*ui);
    const fset = kid(*ui, formG, 0);
    // fset kids: [legend, label0, label1, value0, value1] — NOT [legend, label0, value0, label1, value1]!
    const c1 = kid(*ui, fset, 1), c2 = kid(*ui, fset, 2), c3 = kid(*ui, fset, 3);
    const t1 = ui.textOf(kid(*ui, c1, 0));
    const t2 = ui.textOf(kid(*ui, c2, 0));
    const t3 = ui.textOf(kid(*ui, c3, 0));
    (() @trusted => stderr.writefln("[probe.23] subgridForm tree order: [%s, %s, %s, ...] (all labels before all values!)", t1, t2, t3))();
    assert(t1 == "First" && t2 == "Second" && t3 == "v1",
        "confirmed: subgridForm scrambles label/value reading & focus order");
}

// ── 24. Single NodeRec.host clobbered when subgrid uses Sizing.group ────────

@("probe.24.participation.singleHostClobbered") @safe
unittest
{
    auto ui = new Ui;
    static immutable Track[2] cols = [maxContent, fr()];
    // A subgrid box that also has w: Sizing.group(1): join() sets r.host = grid, then overwrites r.host = sizeScope!
    runStep(ui, 80, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), sizeScope: true, children:
        ui.box(layout: Lay(w: Sizing.fixed(80)), custom: ui.layout(Grid(cols: cols)), children:
            ui.box(layout: Lay(w: Sizing.group(1)), custom: ui.layout(Grid(subCols: true)), data: cell(col: 1, colEnd: -1),
                children: ui.text(text: "lbl", data: cell(col: 1)), ui.text(text: "val", data: cell(col: 2))))));
    const g = gridOf(*ui);
    const sub = kid(*ui, g, 0);
    (() @trusted => stderr.writefln("[probe.24] subgrid with w:Sizing.group(1): sub.host=%s (expected grid=%s), published=%s",
        (*ui)[sub].host, g.index, ui.publishedOf(sub)))();
    assert((*ui)[sub].host != g.index && ui.publishedOf(sub).length == 0,
        "confirmed: Sizing.group overwrote NodeRec.host and broke subgrid participation");
}

// ── 25. VirtualRows: deleted anchor row never re-commits key → O(N) every frame ─

@("probe.25.q9.virtualRowsDeletedAnchorNeverRecommits") @safe
unittest
{
    auto ui = new Ui;
    auto rows = new VRow[100];
    foreach (i, ref r; rows)
        r = VRow(i + 1, "row");
    const listId = Ui.childId(Ui.childId(0, 0), 0);
    // Anchor at row 50 (key = 51)
    ui.store.put(listId).anchorKey = hashOf(rows[50].key);
    ui.store.put(listId).anchorIdx = 50;
    ui.store.put(listId).anchorOff = 0;
    // Delete row 50!
    rows = rows[0 .. 50] ~ rows[51 .. $];
    runStep(ui, 20, 10, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(10)),
        children: ui.virtualRows(rows: rows, surfaceH: 10)));
    const committedKey = ui.store.get(listId).anchorKey;
    (() @trusted => stderr.writefln("[probe.25] after deleting anchor row 50 (hash=%x): store.anchorKey=%x (new row50 hash=%x) — STALE FOREVER!",
        hashOf(ulong(51)), committedKey, hashOf(rows[50].key)))();
    assert(committedKey == hashOf(ulong(51)) && committedKey != hashOf(rows[50].key),
        "confirmed: deleted anchorKey is never replaced, causing O(N) full scan on every frame forever");
}
