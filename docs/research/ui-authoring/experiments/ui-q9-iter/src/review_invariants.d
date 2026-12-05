/**
Round 1 invariants over every page and over fuzzed trees:

1. **Cache transparency.** The intrinsic cache changes how much work is
    done, never what is laid out or drawn: layout hash and draw-list hash are
    equal with the cache on and off.
2. **Measure/arrange agreement.** For every shown element whose height is
    `fit` and whose parent is a core flow box, `heightFor(arranged width)` is
    its arranged height; for every core flow box, its content extent is its
    arranged inner height (`Ui.agreementViolations`).
3. **Determinism.** The same input twice gives the same frame.
*/
module review_invariants;

import std.format : format;

import uicore;
import fluid;
import grid;
import q2_pages;
import q2_tests : guiT, termT;
import q9_a;
import q9_model;

private alias Build = Node delegate(ref Ui) @safe;

private ulong drawHash(ref const DrawList list) @safe
{
    ulong h = 1469598103934665603UL;
    foreach (ref op; list.ops[])
        foreach (v; [cast(int) op.kind, cast(int) op.slot, op.x, op.y, op.w, op.h, cast(int) op.alpha, cast(int) op.ellipsis])
            h = (h ^ cast(uint) v) * 1099511628211UL;
    return h;
}

private struct FrameSig
{
    ulong layout, draw;
    string[] violations;
}

private FrameSig run(Ui* ui, int w, int h, Backend b, scope Build build, bool cache) @safe
{
    ui.intrinsicCache = cache;
    ui.reset();
    ui.surface = Surface(w, h, b);
    ui.theme = b == Backend.gui ? &guiT : &termT;
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), build(*ui));
    ui.layOut(w, h);
    DrawList list;
    ui.paint(list, 0);
    FrameSig s = FrameSig(ui.layoutHash, drawHash(list), ui.agreementViolations);
    ui.commitStore();
    ui.intrinsicCache = true;
    return s;
}

private void checkPage(string name, int w, int h, Backend b, scope Build build) @safe
{
    auto ui = new Ui;
    const on = run(ui, w, h, b, build, true);
    auto ui2 = new Ui;
    const off = run(ui2, w, h, b, build, false);
    assert(on.layout == off.layout && on.draw == off.draw, format("%s at %s: cache on/off differ", name, w));
    assert(on.violations.length == 0, format("%s at %s: measure/arrange disagree:\n  %-(%s\n  %)", name, w, on.violations));
    const again = run(ui, w, h, b, build, true);
    assert(again.layout == on.layout && again.draw == on.draw, format("%s at %s: not deterministic", name, w));
}

private immutable Item[] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
    Item(5, "Redo"), Item(6, "Find")];
private immutable string[] navItems = ["Overview", "Alerts", "Hosts", "Settings"];
private immutable Field[] kpis = [Field("Revenue", "1.2 M"), Field("Users", "34 k"), Field("Errors", "0.1 %"),
    Field("Latency", "120 ms")];
private immutable string[] events = ["deploy finished on all hosts", "alert cleared", "backup ok"];
private immutable Field[] fields = [Field("Name", "Ada Lovelace"), Field("Occupation", "Mathematician and writer"),
    Field("Born", "1815")];
private immutable FieldSet[] sets = [FieldSet("Person", fields), FieldSet("Contact", fields[0 .. 2])];
private immutable Item[] acts = [Item(1, "Open"), Item(2, "Share")];
private immutable CardData[] cards = [CardData("Quarterly revenue up", "All regions grew", acts),
    CardData("Churn", "Retention programmes are working well across segments", acts),
    CardData("Latency", "p99 under budget", acts)];
private immutable string[] secRows = ["one", "two", "three"];
private immutable Section[] secs = [Section("A", secRows), Section("B", secRows), Section("C", secRows)];
private immutable DNode[] dnodes = [DNode(1, 0, 0, "a"), DNode(2, 10, 2, "b"), DNode(3, 20, 4, "c")];
private immutable DEdge[] dedges = [DEdge(1, 2), DEdge(2, 3)];

private immutable VRow[200] vrows = () {
    VRow[200] r;
    foreach (i; 0 .. 200)
        r[i] = VRow(i + 1, i % 3 ? "short row" : "a longer row that wraps over two or three lines at narrow widths");
    return r;
}();

@("invariants.pages.cacheAndAgreement") @safe
unittest
{
    Build[string] pages = [
        "fluidCard": (ref Ui u) => u.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(300)), children: u.fluidCard(title: "Revenue up", body: "Quarter on quarter")),
            u.box(layout: Lay(w: Sizing.grow), children: u.fluidCard(title: "Churn down", body: "Retention works"))),
        "surfaceCard": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.surfaceCard(title: "Revenue", body: "Up")),
        "shell": (ref Ui u) => u.shell(panes: u.text(text: "side"), u.text(text: "main content here")),
        "dashboard": (ref Ui u) => u.dashboard(tools: tools, nav: navItems, kpis: kpis, events: events),
        "dashboardFlow": (ref Ui u) => u.dashboardFlow(tools: tools, nav: navItems, kpis: kpis, events: events),
        "subgridForm": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.subgridForm(sets: sets)),
        "groupForm": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.groupForm(sets: sets)),
        "alignedCards": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.alignedCards(cards: cards)),
        "fluidCardGrid": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.fluidCardGrid(cards: kpis)),
        "toolbarInGrid": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.toolbarInGrid(tools: tools)),
        "nestedGrids": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: nestedGrids(u, 4)),
        "nestedSubgrids": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: nestedGrids(u, 4, true)),
        "toolbar": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children: u.overflowToolbar(items: tools)),
        "truncLabel": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.truncLabel(text: "a label that may be cut")),
        "clampedText": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.clampedText(text: "a paragraph of text that is long enough to need more than three lines at narrow widths, surely")),
        "responsivePanel": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.responsivePanel(title: "Title", body: "the body of the panel")),
        "autoScroll": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(6)), children:
            u.autoScroll(children: u.text(text: "words words words words words words words words words words"))),
        "virtualRows": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
            u.virtualRows(rows: vrows[], surfaceH: 20)),
        "stickySections": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(8)), children:
            u.stickySections(sections: secs)),
        "diagram": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children: u.diagram(nodes: dnodes, edges: dedges)),
        "reorderList": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.reorderList(items: tools)),
        "formGroup": (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: u.formGroup(title: "T", fields: fields)),
    ];
    foreach (name, b; pages)
    {
        foreach (w; [12, 40, 80, 120])
            checkPage(name, w, 30, Backend.terminal, b);
        foreach (w; [320, 700, 1280])
            checkPage(name, w, 900, Backend.gui, b);
    }
}

// ── fuzzed trees ───────────────────────────────────────────────────────────

private struct Rng
{
    ulong s;
    uint next() @safe pure nothrow @nogc
    {
        s = s * 6364136223846793005UL + 1442695040888963407UL;
        return cast(uint) (s >> 33);
    }
    int below(int n) @safe pure nothrow @nogc => cast(int) (next() % cast(uint) n);
}

private final class Fz
{
    int kind; // 0 box, 1 text, 2 grid
    Lay lay;
    LayoutData data;
    bool sizeScope;
    string text;
    Wrap wrap;
    Sizing tw;
    Len tsize;
    Grid g;
    Fz[] kids;
}

private immutable string[] wordsPool = ["a", "bb", "ccc", "dddd", "eeeee", "ffffff", "ggggggggg", "the", "quick", "fox"];

private Sizing rndSizing(ref Rng r, bool lens) @safe
{
    switch (r.below(lens ? 6 : 5))
    {
        case 0, 1: return Sizing.fit;
        case 2: return Sizing.grow(1 + r.below(2));
        case 3: return Sizing.fixed(1 + r.below(30));
        case 4: return Sizing.percent(10 + r.below(90));
        default: return Sizing.fixed(Len.fluid(4, 20, 10, 60, Basis.container));
    }
}

private Track rndTrack(ref Rng r) @safe
{
    switch (r.below(8))
    {
        case 0: return px(1 + r.below(12));
        case 1: return fr(50 + r.below(200));
        case 2: return autoTrack();
        case 3: return minContent();
        case 4: return maxContent();
        case 5: return fitContent(Len.px(2 + r.below(10)));
        case 6: return minmax(fnPx(r.below(6)), fnFr());
        default: return pct(10 + r.below(40));
    }
}

private Fz rndTree(ref Rng r, int depth, bool inGrid, bool canSub) @safe
{
    auto f = new Fz;
    const pick = depth <= 0 ? 1 : r.below(10);
    if (inGrid && r.below(3) == 0)
        f.data = cell(col: cast(short) r.below(4), row: cast(short) r.below(3), colSpan: cast(ubyte) r.below(3),
            rowSpan: cast(ubyte) r.below(2));
    if (pick < 4)
    {
        f.kind = 1;
        string t;
        foreach (i; 0 .. 1 + r.below(6))
            t ~= (i ? " " : "") ~ wordsPool[r.below(cast(int) wordsPool.length)];
        f.text = t;
        f.wrap = cast(Wrap) r.below(3);
        f.tw = r.below(4) == 0 ? rndSizing(r, false) : Sizing.fit;
        if (f.tw.mode == SizeMode.fixed && f.tw.len.isSet)
            f.tw = Sizing.fit;
        if (r.below(4) == 0)
            f.tsize = Len.fluid(10, 24, 10, 60, Basis.container);
        return f;
    }
    f.lay.w = rndSizing(r, true);
    f.lay.h = r.below(6) == 0 ? Sizing.fixed(1 + r.below(10)) : Sizing.fit;
    f.lay.pad = Pad(cast(ubyte) r.below(2), cast(ubyte) r.below(2), cast(ubyte) r.below(2), cast(ubyte) r.below(2));
    f.lay.gap = cast(ushort) r.below(2);
    f.lay.container = r.below(5) == 0;
    if (f.lay.container && r.below(2) == 0)
        f.lay.padX = Len.fluid(0, 4, 10, 60, Basis.container);
    f.sizeScope = r.below(8) == 0;
    const n = 1 + r.below(4);
    if (pick >= 8)
    {
        f.kind = 2;
        Track[] cols, rows;
        foreach (_; 0 .. 1 + r.below(3))
            cols ~= rndTrack(r);
        foreach (_; 0 .. r.below(3))
            rows ~= rndTrack(r);
        const sub = canSub && inGrid && r.below(3) == 0;
        f.g = Grid(cols: sub && r.below(2) ? null : cols.idup, rows: rows.idup, colGap: Len.px(r.below(2)),
            rowGap: Len.px(r.below(2)), flow: cast(Flow) r.below(4), subCols: sub && r.below(2) == 0,
            subRows: sub && r.below(3) == 0, alignItems: r.below(4) == 0 ? GA.baseline : GA.normal);
        if (r.below(4) == 0)
        {
            static immutable Track[1] rep = [minmax(fnPx(4), fnFr())];
            f.g.colRepeat = AutoRepeat(r.below(2) ? RepeatMode.autoFit : RepeatMode.autoFill, 0, rep);
        }
        foreach (_; 0 .. n)
            f.kids ~= rndTree(r, depth - 1, true, true);
        return f;
    }
    f.kind = 0;
    f.lay.dir = cast(Dir) r.below(3);
    foreach (_; 0 .. n)
    {
        auto k = rndTree(r, depth - 1, false, false);
        if (r.below(10) == 0 && k.kind == 1)
            k.tw = Sizing.group(1);
        f.kids ~= k;
    }
    return f;
}

private Node buildFz(ref Ui ui, const(Fz) f) @safe pure nothrow @nogc
{
    final switch (f.kind)
    {
        case 0: return ui.box(layout: f.lay, data: f.data, sizeScope: f.sizeScope, children:
            f.kids.toUi(ui).mapByIndex!(k => buildFz(ui, k)));
        case 1: return ui.text(text: f.text, wrap: f.wrap, w: f.tw, data: f.data, size: f.tsize);
        case 2: return ui.box(layout: f.lay, data: f.data, custom: ui.layout(f.g), children:
            f.kids.toUi(ui).mapByIndex!(k => buildFz(ui, k)));
    }
}

@("invariants.fuzz.cacheAndAgreement") @safe
unittest
{
    const seed0 = fuzzSeedBase(); // Round 3: `UIQ9_FUZZ_SEED_BASE` runs a fresh range
    foreach (seed; seed0 .. seed0 + fuzzSeedCount(300))
    {
        auto r = Rng(seed * 7919 + 1);
        const tree = rndTree(r, 4, false, false);
        Build b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), sizeScope: true, children: buildFz(u, tree));
        foreach (w; [7, 23, 61])
        {
            auto ui = new Ui;
            const on = run(ui, w, 40, Backend.terminal, b, true);
            auto ui2 = new Ui;
            const off = run(ui2, w, 40, Backend.terminal, b, false);
            assert(on.layout == off.layout && on.draw == off.draw, format("seed %s w %s: cache on/off differ", seed, w));
            assert(on.violations.length == 0, format("seed %s w %s: measure/arrange disagree:\n  %-(%s\n  %)",
                seed, w, on.violations));
        }
        foreach (w; [200, 900])
        {
            auto ui = new Ui;
            const on = run(ui, w, 900, Backend.gui, b, true);
            auto ui2 = new Ui;
            const off = run(ui2, w, 900, Backend.gui, b, false);
            assert(on.layout == off.layout && on.draw == off.draw, format("seed %s gui w %s: cache on/off differ", seed, w));
            assert(on.violations.length == 0, format("seed %s gui w %s: measure/arrange disagree:\n  %-(%s\n  %)",
                seed, w, on.violations));
        }
    }
}

@("invariants.fuzz.debugOne") @system
unittest
{
    import std.process : environment;
    import std.conv : to;
    import std.stdio : writeln;
    const seedS = environment.get("FUZZ_SEED");
    if (seedS is null)
        return;
    const seed = seedS.to!int, w = environment.get("FUZZ_W", "23").to!int;
    auto r = Rng(seed * 7919 + 1);
    const tree = rndTree(r, 4, false, false);
    Build b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), sizeScope: true, children: buildFz(u, tree));
    auto ui = new Ui;
    const s = run(ui, w, 40, Backend.terminal, b, true);
    run(ui, w, 40, Backend.terminal, b, true);
    ui.dump((uint depth, scope const(char)[] line) {
        string pad; foreach (_; 0 .. depth) pad ~= "  ";
        writeln(pad, line);
    });
    writeln(s.violations);
    foreach (i; 0 .. cast(uint) ui.nodeCount)
    {
        const q = (*ui)[Node(i)];
        writeln(i, " kind=", q.kind, " dir=", q.dir, " w=", q.wMode, ":", q.wValue, " h=", q.hMode, ":", q.hValue,
            " rect=", ui.rectOf(Node(i)), " hf=", ui.measuredHeight(Node(i), q.w), " parent=", q.parent,
            " custom=", ui.isCustom(Node(i)), " stable=", q.fitStable, " fit=", q.fitW, "x", q.fitH);
    }
}

/// C12/C19's flat data grid: one row of N auto columns, one item each, all
/// baseline-aligned. Queries grow linearly (×4 items → ≤ ×4.5 queries), and
/// so do the solver's own loops (bucketed by track, span and row).
@("invariants.complexity.flatGrid") @safe
unittest
{
    import q2_tests : step;
    ulong[2] queries;
    long[2] micros;
    foreach (i, n; [500, 2000])
    {
        auto ui = new Ui;
        auto tracks = new Track[n];
        foreach (ref t; tracks)
            t = autoTrack();
        const g = Grid(cols: tracks, alignItems: GA.baseline);
        auto items = new int[n];
        import core.time : MonoTime;
        const t0 = (() @trusted => MonoTime.currTime)();
        step(ui, 100_000, 40, Backend.terminal, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.box(custom: u.layout(g), children: items.toUi(u).mapByIndex!(k => u.text(text: "cell")))));
        micros[i] = (() @trusted => (MonoTime.currTime - t0).total!"usecs")();
        queries[i] = ui.stats.minQ + ui.stats.maxQ + ui.stats.heightQ + ui.stats.baseQ;
    }
    assert(queries[1] <= queries[0] * 9 / 2, format("queries %s", queries));
    assert(micros[1] <= micros[0] * 12 + 2000, format("time %s µs (×4 items)", micros));
}

/// Round 3: the first fuzz seed (`UIQ9_FUZZ_SEED_BASE`, default 0): a fresh range after a change.
private int fuzzSeedBase() @trusted
{
    import std.process : environment;
    import std.conv : to;
    return environment.get("UIQ9_FUZZ_SEED_BASE", "0").to!int;
}

/// Round 3: how many seeds (`UIQ9_FUZZ_SEEDS`, default `dflt`).
private int fuzzSeedCount(int dflt) @trusted
{
    import std.process : environment;
    import std.conv : to;
    return environment.get("UIQ9_FUZZ_SEEDS", dflt.to!string).to!int;
}

/**
Round 3: fuzz seed 100208 (round 1's fuzzer, width 61), shrunk. A subgrid that is also a container
(inline-size containment, a fluid padding of its own basis) inside a grid in a stack. Its host, when
it sized its columns, read its padding at the basis its last arrange had committed, so the grid
around it measured one height while the stack arranged it and another once it had been: measure ≠ arrange.
*/
@("invariants.fuzz.seed100208.subgridContainerBasis") @safe
unittest
{
    static immutable Track[2] outer = [pct(11), maxContent];
    static immutable Track[1] inner = [minContent];
    Build b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), sizeScope: true, children:
        u.box(layout: Lay(dir: Dir.stack, w: Sizing.grow), children:
            u.box(custom: u.layout(Grid(cols: outer, colGap: Len.px(0), rowGap: Len.px(0), flow: Flow.rowDense)), children:
                u.box(layout: Lay(w: Sizing.grow(2), container: true, padX: Len.fluid(0, 4, 10, 60, Basis.container)),
                    custom: u.layout(Grid(colGap: Len.px(0), rowGap: Len.px(0), subCols: true, flow: Flow.columnDense)), children:
                    u.box(layout: Lay(w: Sizing.grow(2)), custom: u.layout(Grid(cols: inner, colGap: Len.px(0), rowGap: Len.px(1), flow: Flow.column)),
                        children: u.text(text: "quick a", data: cell(col: 3, row: 2, colSpan: 2, rowSpan: 1)))))));
    foreach (w; [7, 23, 40, 61])
    {
        auto ui = new Ui;
        const on = run(ui, w, 40, Backend.terminal, b, true);
        assert(on.violations.length == 0, format("w %s: measure/arrange disagree:\n  %-(%s\n  %)", w, on.violations));
        auto ui2 = new Ui;
        const off = run(ui2, w, 40, Backend.terminal, b, false);
        assert(on.layout == off.layout, format("w %s: cache on/off differ", w));
    }
}

/**
Round 3: fuzz seed 109215 (round 1's fuzzer, width 61), shrunk. A grid (`auto`, `2.4fr`) holding a row of
wrapping texts and, across both columns, a container grid with a fluid padding of its own basis, holding a
text and an empty row subgrid: measure ≠ arrange.
*/
@("invariants.fuzz.seed109215") @safe
unittest
{
    static immutable Track[2] outer = [autoTrack, fr(240)];
    Build b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), sizeScope: true, children:
        u.box(children:
            u.box(custom: u.layout(Grid(cols: outer, colGap: Len.px(0), rowGap: Len.px(0))), children:
                u.box(layout: Lay(dir: Dir.row), children:
                    u.text(text: "dddd"), u.text(text: "ffffff ggggggggg the ffffff ffffff"), u.text(text: "ffffff eeeee fox fox")),
                u.box(layout: Lay(container: true, padX: Len.fluid(0, 4, 10, 60, Basis.container)), data: cell(col: 2, colSpan: 2),
                    custom: u.layout(Grid(colGap: Len.px(0), rowGap: Len.px(0))), children:
                    u.text(text: "dddd"),
                    u.box(custom: u.layout(Grid(colGap: Len.px(0), rowGap: Len.px(0), subRows: true)))))));
    foreach (w; [7, 23, 40, 61])
    {
        auto ui = new Ui;
        const on = run(ui, w, 40, Backend.terminal, b, true);
        assert(on.violations.length == 0, format("w %s: measure/arrange disagree:\n  %-(%s\n  %)", w, on.violations));
        auto ui2 = new Ui;
        const off = run(ui2, w, 40, Backend.terminal, b, false);
        assert(on.layout == off.layout, format("w %s: cache on/off differ", w));
    }
}

/**
Round 3: fuzz seed 117105 (round 1's fuzzer, gui, width 200), as generated (a hand-shrunk tree did not
reproduce it: it needs the cache's and the group's state as this tree leaves them). A size group one of
whose members is a text sized by its container (a fluid size of the container's basis), under nested
stacks: the group's width read that member at whatever basis its container had last been given, so a
stack holding the group measured 1,004 high after layout where its arrange had given it 984.
*/
@("invariants.fuzz.seed117105.groupMemberInContainer") @safe
unittest
{
    auto r = Rng(117_105 * 7919 + 1);
    const tree = rndTree(r, 4, false, false);
    Build b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), sizeScope: true, children: buildFz(u, tree));
    foreach (w; [200, 900])
    {
        auto ui = new Ui;
        const on = run(ui, w, 900, Backend.gui, b, true);
        assert(on.violations.length == 0, format("w %s: measure/arrange disagree:\n  %-(%s\n  %)", w, on.violations));
        auto ui2 = new Ui;
        const off = run(ui2, w, 900, Backend.gui, b, false);
        assert(on.layout == off.layout && on.draw == off.draw, format("w %s: cache on/off differ", w));
    }
}
