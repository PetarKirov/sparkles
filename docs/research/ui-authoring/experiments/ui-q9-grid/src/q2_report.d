/**
UI-Q9 Q2 numbers that are counts, not times (printed; `-i q2.report`):
intrinsic-query counts with and without the cache (the quadratic case),
shaping-cache hit rates over a resize sweep at three quantisations, the
per-frame length resolutions, and the record sizes.
*/
module q2_report;

import std.format : format;
import std.stdio : stderr;

import uicore;
import fluid;
import grid;
import q2_pages;
import q2_tests : Build, step, guiT, termT;
import q9_model;

private immutable Field[24] cards24 = () {
    Field[24] r;
    foreach (i, ref f; r)
        f = Field(["Revenue", "Churn", "Active users", "Latency", "Errors", "Spend"][i % 6],
            ["Quarter on quarter, all regions, net of refunds", "Down two points", "Daily actives, rolling seven days",
                "p99 under budget", "Five-hundreds per million requests served", "Cloud, month to date"][i % 6]);
    return r;
}();

@("q2.report.counts") @system
unittest
{
    auto ui = new Ui;
    stderr.writefln("\n## record sizes\nNodeRec %s B (Q9: 192), LenRec %s B, ICache %s B, Len %s B, Grid params %s B, Track %s B",
        NodeRec.sizeof, LenRec.sizeof, ICache.sizeof, Len.sizeof, Grid.sizeof, Track.sizeof);

    stderr.writefln("\n## nested grids: intrinsic queries per frame (terminal, 120 cells)");
    stderr.writefln("| nesting | depth | nodes | cached: queries / computed | uncached: computed | measures cached / uncached | max measure depth |");
    stderr.writefln("| --- | --- | --- | --- | --- | --- | --- |");
    foreach (sub; [false, true])
        foreach (depth; [1, 2, 3, 4, 5, 6, 7, 8])
        {
            Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.nestedGrids(depth, sub));
            ui.intrinsicCache = true;
            step(ui, 120, 400, Backend.terminal, b);
            const s1 = ui.stats;
            const d1 = ui.maxMeasureDepth;
            ui.intrinsicCache = false;
            step(ui, 120, 400, Backend.terminal, b);
            const s2 = ui.stats;
            stderr.writefln("| %s | %s | %s | %s / %s | %s | %s / %s | %s |", sub ? "subgrid" : "grid", depth, ui.nodeCount,
                s1.minQ + s1.maxQ + s1.heightQ, s1.minC + s1.maxC + s1.heightC, s2.minC + s2.maxC + s2.heightC,
                s1.measures, s2.measures, d1);
        }
    ui.intrinsicCache = true;

    stderr.writefln("\n## per-frame counters on the pages (GUI 1280 / terminal 120)");
    stderr.writefln("| page | nodes | lengths resolved | rebases | publishes | invalidations | min/max/height queries | computed | measures |");
    stderr.writefln("| --- | --- | --- | --- | --- | --- | --- | --- | --- |");
    static immutable string[6] nav = ["Overview", "Incidents", "Deployments", "Settings", "Billing", "Team"];
    static immutable string[4] events = ["Deploy 431 finished", "Alert cleared on api-7", "New user signups spiked", "Backup verified"];
    static immutable Item[8] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
        Item(5, "Redo"), Item(6, "Find"), Item(7, "Replace"), Item(8, "Share")];
    void row(string name, int w, Backend be, Build b)
    {
        step(ui, w, 900, be, b);
        step(ui, w, 900, be, b);
        const s = ui.stats;
        stderr.writefln("| %s | %s | %s | %s | %s | %s | %s/%s/%s | %s | %s |", name, ui.nodeCount, s.lensResolved, s.rebases,
            s.publishes, s.invalidations, s.minQ, s.maxQ, s.heightQ, s.minC + s.maxC + s.heightC, s.measures);
    }
    row("dashboard (grid)", 1280, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.dashboard(tools: tools, nav: nav, kpis: cards24[0 .. 6], events: events)));
    row("dashboard (rows/columns)", 1280, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.dashboardFlow(tools: tools, nav: nav, kpis: cards24[0 .. 6], events: events, navW: 160, sideW: 184)));
    row("24 fluid cards, auto-fit", 1280, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.fluidCardGrid(cards: cards24)));
    row("24 fluid cards, auto-fit (terminal)", 120, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow),
        children: ui.fluidCardGrid(cards: cards24)));
    row("form, subgrid fieldsets", 1280, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.subgridForm(sets: formSets)));
    row("form, size group", 1280, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.groupForm(sets: formSets)));
    row("12 subgrid cards", 1280, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.alignedCards(cards: cards12)));

    stderr.writefln("\n## shaping cache over a resize sweep (24 fluid cards + 12 subgrid cards, 320 → 1600 px, 1 px steps)");
    stderr.writefln("| text size quantum | lookups | hit rate (all lookups) | (text, size) uses per frame | misses per frame | hit rate per frame | entries at the end |");
    stderr.writefln("| --- | --- | --- | --- | --- | --- | --- |");
    foreach (q; [0, lu / 16, lu / 4, lu / 2, lu])
    {
        Theme t = guiT;
        t.fontQuantum = q;
        auto u = new Ui;
        u.shapes.clear();
        for (int W = 320; W <= 1600; W++)
        {
            u.reset();
            u.surface = Surface(W, 2000, Backend.gui);
            u.theme = &t;
            u.expectMsg!Q9Msg;
            cast(void) u.frame(Env(), (*u).box(layout: Lay(w: Sizing.grow), children:
                (*u).fluidCardGrid(cards: cards24), (*u).alignedCards(cards: cards12)));
            u.layOut(W, 2000);
        }
        const n = u.shapes.hits + u.shapes.misses;
        enum frames = 1600 - 320 + 1;
        stderr.writefln("| %s | %s | %.2f%% | %.1f | %.2f | %.1f%% | %s |", q == 0 ? "none (1/64 px)" : format("%s px", q / cast(double) lu),
            n, 100.0 * u.shapes.hits / n, u.shapes.firstUses / cast(double) frames, u.shapes.misses / cast(double) frames,
            100.0 * (u.shapes.firstUses - u.shapes.misses) / u.shapes.firstUses, u.shapes.length);
    }
}

private immutable Field[4] f1 = [Field("Name", "Ada Lovelace"), Field("Email address", "ada@example.org"),
    Field("Role", "Administrator"), Field("Team", "Analytical Engines")];
private immutable Field[3] f2 = [Field("Notification frequency", "Daily digest"), Field("Theme", "Dark"),
    Field("Language", "English (UK)")];
private immutable Field[3] f3 = [Field("Two-factor", "Enabled"), Field("Sessions", "3 active"),
    Field("Recovery codes", "Generated 2026-10-01")];
immutable FieldSet[3] formSets = [FieldSet("Account", f1), FieldSet("Preferences", f2), FieldSet("Security", f3)];

private immutable Item[2] acts = [Item(1, "Open"), Item(2, "Share")];
immutable CardData[12] cards12 = () {
    CardData[12] r;
    foreach (i, ref c; r)
        c = CardData(["Short", "A considerably longer card title that wraps", "Mid title here"][i % 3],
            ["One line.", "Body text that runs on for a while so that it wraps onto several lines at this width.",
                "Medium body, two lines perhaps."][i % 3], acts);
    return r;
}();
