/**
UI-Q9 Q2 cost: one host frame (reset, build, layout, paint, commit), and
the layout pass alone, per page; grid against the same page in rows and
columns; with and without the intrinsic cache; nested grids and subgrids;
and the cost of resolving one length.
*/
module q2_bench;

import bench_compat : benchCaseOld;
import std.format : format;

import sparkles.test_runner.attributes : benchCases;
import sparkles.test_runner.bench : benchCase, blackBox, Metric, Unit;

import uicore;
import fluid;
import grid;
import q2_pages;
import q2_report : formSets, cards12;
import q2_tests : guiT, termT;
import q9_model;

private __gshared const(void)*[] keepAlive;

private struct Case
{
    Ui ui;
    DrawList list;
    Node delegate(ref Ui) build;
    int w, h;
    Backend backend;
    ulong hash;
    size_t nodes;
}

private void hostFrame(Case* c) @system
{
    c.ui.reset();
    c.ui.surface = Surface(c.w, c.h, c.backend);
    c.ui.theme = c.backend == Backend.gui ? &guiT : &termT;
    c.ui.expectMsg!Q9Msg;
    cast(void) c.ui.frame(Env(), c.build(c.ui));
    c.ui.layOut(c.w, c.h);
    c.list.clear();
    c.ui.paint(c.list, 0);
    c.ui.commitStore();
}

private void register(string useCase, string option, Case* c, bool layoutOnly = false) @system
{
    foreach (_; 0 .. 4)
        hostFrame(c);
    c.hash = c.ui.layoutHash;
    c.nodes = c.ui.nodeCount;
    // Round 1: the layout-only case drops the query cache, and layOut undoes the last layOut's
    // committed state (container widths, publications, visibility), so each iteration redoes a frame's work
    auto timed = layoutOnly
        ? () { c.ui.dropLayoutCache(); c.ui.layOut(c.w, c.h); return blackBox(c.ui.layoutHash); }
        : () { hostFrame(c); return blackBox(c.ui.layoutHash); };
    auto check = (ref ulong h) {
        if (h != c.hash || c.ui.nodeCount != c.nodes)
            throw new Exception(format("%s/%s: not steady", useCase, option));
    };
    keepAlive ~= [cast(const(void)*) c, timed.ptr, check.ptr];
    benchCaseOld(name: option ~ (layoutOnly ? " (layout)" : ""), labels: ["group": "q2", "case": useCase,
        "nodes": format("%s", c.nodes)], timed: timed, after: check,
        metrics: [Metric(Unit("node"), c.nodes, Metric.Mode.rate)]);
}

private Case* mk(int w, int h, Backend b, Node delegate(ref Ui) build, bool cache = true) @system
{
    auto c = new Case;
    c.w = w;
    c.h = h;
    c.backend = b;
    c.build = build;
    c.ui.intrinsicCache = cache;
    return c;
}

private immutable Field[24] cards24 = () {
    Field[24] r;
    foreach (i, ref f; r)
        f = Field(["Revenue", "Churn", "Active users", "Latency", "Errors", "Spend"][i % 6],
            ["Quarter on quarter, all regions, net of refunds", "Down two points", "Daily actives, rolling seven days",
                "p99 under budget", "Five-hundreds per million requests served", "Cloud, month to date"][i % 6]);
    return r;
}();

@("ui.q2") @benchCases @system
unittest
{
    static immutable string[6] nav = ["Overview", "Incidents", "Deployments", "Settings", "Billing", "Team"];
    static immutable string[4] events = ["Deploy 431 finished", "Alert cleared on api-7", "New user signups spiked",
        "Backup verified"];
    static immutable Item[8] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
        Item(5, "Redo"), Item(6, "Find"), Item(7, "Replace"), Item(8, "Share")];
    Node delegate(ref Ui) dash = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.dashboard(tools: tools, nav: nav, kpis: cards24[0 .. 12], events: events));
    Node delegate(ref Ui) dashFlow = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.dashboardFlow(tools: tools, nav: nav, kpis: cards24[0 .. 12], events: events, navW: 160, sideW: 184, perRow: 4));
    foreach (lo; [false, true])
    {
        register("dashboard 1280", "grid", mk(1280, 900, Backend.gui, dash), lo);
        register("dashboard 1280", "rows/columns", mk(1280, 900, Backend.gui, dashFlow), lo);
        register("dashboard 1280", "grid, no cache", mk(1280, 900, Backend.gui, dash, false), lo);
    }

    Node delegate(ref Ui) subForm = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.subgridForm(sets: formSets));
    Node delegate(ref Ui) grpForm = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.groupForm(sets: formSets));
    register("form 1280", "subgrid", mk(1280, 900, Backend.gui, subForm));
    register("form 1280", "size group", mk(1280, 900, Backend.gui, grpForm));
    register("form 1280", "subgrid, no cache", mk(1280, 900, Backend.gui, subForm, false));

    Node delegate(ref Ui) subCards = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.alignedCards(cards: cards12));
    register("12 cards 1280", "subgrid rows", mk(1280, 900, Backend.gui, subCards));
    register("12 cards 1280", "subgrid rows, no cache", mk(1280, 900, Backend.gui, subCards, false));
    register("12 cards 1280", "plain auto-fit cards", mk(1280, 900, Backend.gui,
        delegate(ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.fluidCardGrid(cards: cards24[0 .. 12]))));

    Node delegate(ref Ui) fluid24 = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.fluidCardGrid(cards: cards24));
    foreach (lo; [false, true])
    {
        register("24 fluid cards", "gui 1280", mk(1280, 2000, Backend.gui, fluid24), lo);
        register("24 fluid cards", "gui 1280, no cache", mk(1280, 2000, Backend.gui, fluid24, false), lo);
        register("24 fluid cards", "terminal 120", mk(120, 400, Backend.terminal, fluid24), lo);
    }

    foreach (d; [2, 4, 6])
    {
        auto ng = nestBuild(d, false), ns = nestBuild(d, true);
        register(format("nested depth %s", d), "grids", mk(120, 400, Backend.terminal, ng));
        register(format("nested depth %s", d), "grids, no cache", mk(120, 400, Backend.terminal, ng, false));
        register(format("nested depth %s", d), "subgrids", mk(120, 400, Backend.terminal, ns));
        register(format("nested depth %s", d), "subgrids, no cache", mk(120, 400, Backend.terminal, ns, false));
    }

    // one length, 1000 times (per-field cost)
    static Len[1000] fixedL, fluidL, tokenL;
    foreach (i; 0 .. 1000)
    {
        fixedL[i] = Len.px(i % 40);
        fluidL[i] = Len.fluid(12 + i % 5, 32 + i % 7, 240, 640, Basis.container);
        tokenL[i] = i % 2 ? step(i % 6 - 2) : space(Space.s, Space.l);
    }
    foreach (name, arr; ["fixed": fixedL[], "fluid": fluidL[], "token": tokenL[]])
    {
        auto a = arr;
        int want;
        foreach (i, ref l; a)
            want += fluid.resolve64(l, 200 + cast(int) i, &guiT);
        // Round 1: the inputs pass through blackBox and the sum is returned and checked (no dead code)
        auto timed = () {
            int s;
            auto b = blackBox(a);
            foreach (i, ref l; b)
                s += fluid.resolve64(l, blackBox(200) + cast(int) i, &guiT);
            return blackBox(s);
        };
        auto none = (ref int s) {
            if (s != want)
                throw new Exception("length checksum");
        };
        keepAlive ~= [timed.ptr];
        benchCaseOld(name: name, labels: ["group": "q2", "case": "1000 lengths", "nodes": "1000"], timed: timed, after: none,
            metrics: [Metric(Unit("len"), 1000, Metric.Mode.rate)]);
    }
}

private Node delegate(ref Ui) nestBuild(int d, bool sub) @safe
    => (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.nestedGrids(d, sub));
