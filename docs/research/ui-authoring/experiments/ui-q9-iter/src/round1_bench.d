/**
Round 1 measurement.

1. **Ablation** of the Q2-on-Q9 cost: Q9's option-A pages, each under the
    same build's switches — the query cache off, statistics counters off,
    Q9's group table instead of participation, Q2's intrinsic dispatch off,
    and all three of the last together ("lean"). Every variant must present
    the same frame (presentation checksum: draw list, hit targets on a grid,
    focus order); a variant that does not is reported, not timed.
2. **An interaction trace**, replayed identically on every variant: a
    resize sweep, hover on and off (a tooltip), opening and closing the
    overflow menu (and a resize while open), a scroll jump, five rows
    inserted and deleted above the viewport, an animation started,
    retargeted mid-flight and an element exiting. Per variant: frames,
    passes (B settles: re-runs a frame while a lagged read changed), the
    worst passes-to-correct of a frame, per-presented-frame time (p50,
    p99), peak retained bytes, and whether every frame's checksum equals the
    reference variant's. Option A's variants must match A exactly; B and the
    reviewers' fairer B (stable gutter, logical anchor) are compared with A
    frame by frame after settling.

`-i round1` prints the tables (`results/round1-*.txt` keep them); under
`--bench --perf` every case is also a timed row with instruction counts.
*/
module round1_bench;

import bench_compat : benchCaseOld;
import std.format : format;
import std.algorithm : sort, maxElement;
import std.stdio : File, writeln;
import core.time : MonoTime;

import sparkles.test_runner.attributes : benchCases;
import sparkles.test_runner.bench : benchCase, blackBox, Metric, Unit;

import uicore;
import fluid : Backend;
import q9_model;
import q9_a;
import q9_b;
import q9_tests : makeRows;

private __gshared const(void)*[] keepAlive;

// ── variants ───────────────────────────────────────────────────────────────

private struct Variant
{
    string name;
    bool cache = true, counters = true, groupTable, q2Dispatch = true;
    bool dupCheck = true, focusCheck = true;
}

private immutable Variant[] ablations = [
    Variant("all on"),
    Variant("no cache", cache: false),
    Variant("no counters", counters: false),
    Variant("Q9 group table", groupTable: true),
    Variant("no Q2 dispatch", q2Dispatch: false),
    Variant("no AUT19 check", dupCheck: false),
    Variant("no focus reconcile", focusCheck: false),
    Variant("lean", counters: false, groupTable: true, q2Dispatch: false, dupCheck: false, focusCheck: false),
];

private void apply(ref Ui ui, in Variant v) @safe
{
    ui.intrinsicCache = v.cache;
    ui.countStats = v.counters;
    ui.groupsByTable = v.groupTable;
    ui.q2Dispatch = v.q2Dispatch;
    ui.checkDuplicateKeys = v.dupCheck;
    ui.reconcileFocusOnCommit = v.focusCheck;
}

/// What the user sees and can do: the draw list, the press target on a
/// grid of points, the focus order.
private ulong presentation(ref Ui ui, ref const DrawList list, int w, int h) @trusted
{
    ulong hsh = 1469598103934665603UL;
    void fold(ulong v) { hsh = (hsh ^ v) * 1099511628211UL; }
    foreach (ref op; list.ops[])
    {
        foreach (v; [cast(int) op.kind, cast(int) op.slot, op.x, op.y, op.w, op.h, cast(int) op.alpha, cast(int) op.ellipsis])
            fold(cast(uint) v);
        if (op.kind == OpKind.text)
            fold(hashOf(ui.opText(op)));
    }
    for (int y = 0; y < h; y += 2)
        for (int x = 0; x < w; x += 3)
        {
            const t = ui.pressTarget(x, y);
            fold(t.isSet ? ui[t].id : 0);
        }
    ui.focusOrder((Node n) { fold(ui[n].id); });
    return hsh;
}

// ── 1. ablation over Q9's pages ────────────────────────────────────────────

private struct Page
{
    string name;
    int w, h;
    Node delegate(ref Ui) @safe build;
}

private Page[] q9Pages() @safe
{
    auto items = new Item[30];
    foreach (i, ref it; items)
        it = Item(i + 1, format("tool%s", i));
    auto labels = new string[200];
    foreach (i, ref l; labels)
        l = format("label number %s with a tail", i);
    auto paras = new string[100];
    foreach (i, ref p; paras)
        p = format("%s %s", i, "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod "[0 .. 20 + i % 50]);
    const rows = makeRows(100_000);
    auto secRows = new string[50];
    foreach (i, ref r; secRows)
        r = format("row %s", i);
    auto secs = new Section[20];
    foreach (i, ref s; secs)
        s = Section(format("S%s", i), secRows);
    auto dn = new DNode[200];
    foreach (i, ref n; dn)
        n = DNode(i + 1, cast(int) (i % 20) * 10, cast(int) (i / 20) * 5, format("n%s", i));
    auto de = new DEdge[400];
    foreach (i, ref e; de)
        e = DEdge(i % 200 + 1, (i * 7 + 3) % 200 + 1);
    auto fields = new Field[10];
    foreach (i, ref f; fields)
        f = Field(format("label %s%s", i, "xxxxxxxx"[0 .. i % 8]), format("value %s", i));
    return [
        Page("1 toolbar-30", 120, 10, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
            children: ui.overflowToolbar(items: items))),
        Page("2 tooltips-200", 20, 400, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow),
            children: labels.toUi(ui).mapByIndex!(l => ui.truncLabel(text: l)))),
        Page("3 showMore-100", 30, 600, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(30), h: Sizing.grow),
            children: paras.toUi(ui).mapByIndex!(p => ui.clampedText(text: p, lines: 2)))),
        Page("4 panels-100", 60, 600, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
            children: paras.toUi(ui).mapByIndex!(p => ui.responsivePanel(title: "Title", body: p)))),
        Page("5 autoScroll-100", 30, 40, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
            children: ui.autoScroll(children: paras.toUi(ui).mapByIndex!(p => ui.text(text: p))))),
        Page("6 virtual-1e5", 20, 50, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow),
            children: ui.virtualRows(rows: rows, surfaceH: 50))),
        Page("9 sticky-20x50", 30, 40, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
            children: ui.stickySections(sections: secs))),
        Page("10 diagram-200n-400e", 220, 60, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
            children: ui.diagram(nodes: dn, edges: de))),
        Page("11 form-3x10", 60, 60, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
            ui.formGroup(title: "group", fields: fields), ui.formGroup(title: "group", fields: fields),
            ui.formGroup(title: "group", fields: fields))),
    ];
}

private struct Host
{
    Ui ui;
    DrawList list;
}

private void frame(Host* c, int w, int h, scope Node delegate(ref Ui) @safe build, int now = 0) @trusted
{
    c.ui.reset();
    c.ui.surface = Surface(w, h, Backend.terminal);
    c.ui.theme = null;
    c.ui.expectMsg!Q9Msg;
    cast(void) c.ui.frame(Env(), build(c.ui));
    c.ui.layOut(w, h);
    c.list.clear();
    c.ui.paint(c.list, now);
    c.ui.commitStore();
}

@("round1.ablation") @benchCases @system
unittest
{
    string report = "| Q9 page (option A) | " ~ format("%-(%s | %)", ablations.length ? names() : null) ~ " |\n";
    foreach (pg; q9Pages())
    {
        ulong reference;
        string line = "| " ~ pg.name;
        foreach (vi, v; ablations)
        {
            auto c = new Host;
            apply(c.ui, v);
            foreach (_; 0 .. 4)
                frame(c, pg.w, pg.h, pg.build);
            const sig = presentation(c.ui, c.list, pg.w, pg.h);
            if (vi == 0)
                reference = sig;
            line ~= sig == reference ? " | same" : " | DIFFERS";
            if (sig != reference)
                continue; // a variant that changes what is presented is not a cost ablation
            registerPage(c, pg, v.name);
        }
        report ~= line ~ " |\n";
    }
    writeln("\n## Round 1 ablation: presentation equal to all-on?\n", report);
}

/// One timed row (a function, so each closure captures its own page: a
/// loop's closures share the loop's variables).
private void registerPage(Host* c, Page pg, string variant) @system
{
    auto timed = () { frame(c, pg.w, pg.h, pg.build); return blackBox(c.ui.layoutHash); };
    const want = c.ui.layoutHash;
    auto check = (ref ulong hsh) {
        if (hsh != want)
            throw new Exception("not steady");
    };
    keepAlive ~= [cast(const(void)*) c, timed.ptr, check.ptr];
    benchCaseOld(name: variant, labels: ["group": "round1", "case": pg.name, "nodes": format("%s", c.ui.nodeCount)],
        timed: timed, after: check, metrics: [Metric(Unit("node"), c.ui.nodeCount, Metric.Mode.rate)]);
}

private string[] names() @safe
{
    string[] r;
    foreach (v; ablations)
        r ~= v.name;
    return r;
}

// ── 2. the interaction trace ───────────────────────────────────────────────

private enum Flavour { a, b, bFair }

private struct App
{
    Flavour flavour;
    Item[] tools;
    string[] labels;
    string[] paras;
    VRow[] rows;
    ulong[] cards;
}

private Node appView(ref Ui ui, const(App)* app) @safe pure nothrow @nogc
{
    const fl = app.flavour;
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: Sizing.grow), children:
        fl == Flavour.a ? ui.overflowToolbar(items: app.tools) : ui.overflowToolbarB(items: app.tools),
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            app.labels.toUi(ui).mapByIndex!(l => fl == Flavour.a ? ui.truncLabel(text: l) : ui.truncLabelB(text: l))),
        ui.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(12)), children:
            fl == Flavour.a ? ui.autoScroll(children: app.paras.toUi(ui).mapByIndex!(p => ui.text(text: p)))
            : fl == Flavour.b ? ui.autoScrollB(children: app.paras.toUi(ui).mapByIndex!(p => ui.text(text: p)))
            : ui.autoScrollBFair(children: app.paras.toUi(ui).mapByIndex!(p => ui.text(text: p)))),
        ui.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(20)), children:
            fl == Flavour.a ? ui.virtualRows(rows: app.rows, surfaceH: 60)
            : fl == Flavour.b ? ui.virtualRowsB(rows: app.rows)
            : ui.virtualRowsBFair(rows: app.rows)),
        ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
            app.cards.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: "card"))));
}

/// One step of the trace: what the host does before the frame.
private struct Step
{
    string what;
    int w = -1;          // resize
    int hover = -1;      // label index to hover (−2: unhover all)
    int menu = -1;       // 1 open, 0 close
    int jump = -1;       // anchor row index to jump to
    int insert, remove;  // rows above the viewport
    int cards = -1;      // card permutation id
    int dt = 16;         // ms since the last frame
}

private Step[] trace() @safe
{
    Step[] t;
    foreach (w; 0 .. 21)
        t ~= Step("resize", w: 80 + 4 * w);
    t ~= Step("hover", hover: 3);
    t ~= Step("hover held");
    t ~= Step("unhover", hover: -2);
    t ~= Step("open menu", w: 60, menu: 1);
    t ~= Step("menu: resize", w: 70);
    t ~= Step("menu: resize", w: 50);
    t ~= Step("close menu", menu: 0);
    t ~= Step("scroll jump", jump: 5000);
    t ~= Step("jump settle");
    t ~= Step("insert above", insert: 5);
    t ~= Step("delete above", remove: 5);
    t ~= Step("anim start", cards: 1);
    foreach (_; 0 .. 5)
        t ~= Step("anim run");
    t ~= Step("anim retarget", cards: 2);
    foreach (_; 0 .. 5)
        t ~= Step("anim run");
    t ~= Step("anim exit", cards: 3);
    foreach (_; 0 .. 14)
        t ~= Step("anim run");
    return t;
}

private struct TraceResult
{
    string variant;
    size_t frames, passes, worstPasses;
    long p50, p99, total; // ns per presented frame
    size_t peakBytes;
    ulong[] sigs;
    size_t matching; // frames whose settled checksum equals the reference's
    size_t firstPassCorrect; // frames whose first pass already presented what settling ends at
    long[] stepTimes;
}

private ulong findId(ref const Ui ui, Role role, string label) @safe
{
    const n = ui.find(role, label);
    return n.isSet ? ui[n].id : 0;
}

private __gshared App proto;
private __gshared VRow[] inserted;

private void prepareProto() @trusted
{
    if (proto.rows.length)
        return;
    proto.tools = new Item[30];
    foreach (i, ref it; proto.tools)
        it = Item(i + 1, format("tool%s", i));
    foreach (i; 0 .. 10)
        proto.labels ~= format("a label that is cut at some widths %s", i);
    foreach (i; 0 .. 30)
        proto.paras ~= format("paragraph %s of the scrolled text, long enough to wrap", i);
    proto.rows = makeRows(10_000);
    inserted = makeRows(5, 1_000_000);
}

private TraceResult replay(Flavour fl, in Variant v, string name) @trusted
{
    prepareProto();
    auto app = new App;
    *app = proto;
    app.flavour = fl;
    app.cards = [1, 2, 3, 4, 5, 6];
    auto c = new Host;
    apply(c.ui, v);
    TraceResult r;
    r.variant = name;
    int w = 80, now = 0;
    const h = 60;
    const(App)* ap = app;
    Node delegate(ref Ui) @safe build = (ref Ui ui) => appView(ui, ap);
    long[] times;
    foreach (st; trace())
    {
        // the host's input, by identity, before the frame (what A and B both read from the store)
        if (st.w >= 0)
            w = st.w;
        if (st.hover >= 0 || st.hover == -2)
            foreach (i; 0 .. app.labels.length)
            {
                const labelId = Ui.childIdKeyed(Ui.childId(Ui.childId(0, 0), 1), 0, i);
                c.ui.store.put(labelId).hover = st.hover == cast(int) i;
            }
        if (st.menu >= 0)
        {
            const m = findId(c.ui, Role.button, "»");
            if (m)
                c.ui.store.put(m).open = st.menu == 1;
        }
        const listId = Ui.childId(Ui.childId(Ui.childId(0, 0), 3), 0);
        if (st.jump >= 0)
        {
            ref s = c.ui.store.put(listId);
            s.anchorIdx = st.jump;
            s.anchorKey = 0;
            s.anchorOff = 0;
            s.scrollY = st.jump * 2;
        }
        if (st.insert)
            app.rows = inserted[0 .. st.insert] ~ app.rows;
        if (st.remove)
            app.rows = app.rows[st.remove .. $];
        if (st.cards == 1)
            app.cards = [2, 1, 3, 4, 6, 5];
        if (st.cards == 2)
            app.cards = [6, 5, 4, 3, 2, 1];
        if (st.cards == 3)
            app.cards = [6, 5, 3, 2, 1];
        now += st.dt;
        long spent; // the frames' own time (the checksums below are not the host's work)
        size_t passes;
        ulong firstSig;
        for (;;)
        {
            const t0 = MonoTime.currTime;
            frame(c, w, h, build, now);
            spent += (MonoTime.currTime - t0).total!"nsecs";
            passes++;
            if (passes == 1)
                firstSig = presentation(c.ui, c.list, w, h);
            if (fl == Flavour.a || c.ui.readsSettled || passes >= 8)
                break;
        }
        times ~= spent;
        r.frames++;
        r.passes += passes;
        if (passes > r.worstPasses)
            r.worstPasses = passes;
        const bytes = c.ui.retainedBytes;
        if (bytes > r.peakBytes)
            r.peakBytes = bytes;
        r.sigs ~= presentation(c.ui, c.list, w, h);
        r.firstPassCorrect += r.sigs[$ - 1] == firstSig;
    }
    r.stepTimes = times;
    return r;
}

@("round1.trace") @benchCases @system
unittest
{
    // each variant replayed 15 times; per step the fastest replay's time (the trace's noise floor)
    TraceResult best(Flavour fl, in Variant v, string name)
    {
        TraceResult r = replay(fl, v, name);
        long[] mins = r.stepTimes.dup;
        foreach (_; 1 .. 15)
        {
            const again = replay(fl, v, name);
            foreach (i, t; again.stepTimes)
                if (t < mins[i])
                    mins[i] = t;
        }
        auto s = mins.dup;
        sort(s);
        r.p50 = s[$ / 2];
        r.p99 = s[$ - 1 - $ / 100];
        r.total = 0;
        foreach (t; mins)
            r.total += t;
        return r;
    }
    TraceResult[] rs;
    foreach (v; ablations)
        rs ~= best(Flavour.a, v, "A, " ~ v.name);
    rs ~= best(Flavour.b, ablations[0], "B");
    rs ~= best(Flavour.bFair, ablations[0], "B, stable gutter + logical anchor");
    const refSigs = rs[0].sigs;
    foreach (ref r; rs)
        foreach (i, sg; r.sigs)
            r.matching += sg == refSigs[i];
    foreach (ref r; rs[0 .. ablations.length])
        assert(r.matching == r.frames, format("%s presents a different frame than all-on (%s of %s equal)",
            r.variant, r.matching, r.frames));
    string t = "| variant | frames | passes | worst passes/frame | first pass correct | p50 µs/frame | max µs/frame | trace ms | peak retained KiB | frames equal to A all-on |\n"
        ~ "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n";
    foreach (ref r; rs)
        t ~= format("| %s | %s | %s | %s | %s | %.1f | %.1f | %.2f | %s | %s |\n", r.variant, r.frames, r.passes,
            r.worstPasses, r.firstPassCorrect, r.p50 / 1000.0, r.p99 / 1000.0, r.total / 1e6, r.peakBytes / 1024,
            r.variant[0] == 'A' ? format("%s of %s", r.matching, r.frames) : "— (another tree)");
    writeln("\n## Round 1 interaction trace (", trace().length, " steps)\n", t);
    // timed rows: the whole trace per variant (instructions under --perf)
    foreach (vi, v; ablations)
    {
        const vv = v;
        auto timed = () => blackBox(replay(Flavour.a, vv, vv.name).sigs.length);
        auto none = (ref size_t n) {};
        keepAlive ~= [timed.ptr];
        benchCaseOld(name: "A, " ~ v.name, labels: ["group": "round1", "case": "trace"], timed: timed, after: none);
    }
    foreach (fl; [Flavour.b, Flavour.bFair])
    {
        const f = fl;
        auto timed = () => blackBox(replay(f, ablations[0], "").sigs.length);
        auto none = (ref size_t n) {};
        keepAlive ~= [timed.ptr];
        benchCaseOld(name: f == Flavour.b ? "B" : "B fair", labels: ["group": "round1", "case": "trace"], timed: timed, after: none);
    }
}

// ── 3. the shaping cache under a realistic session ─────────────────────────

/**
Round 1's redo of the quantisation study. A session of 2,000 frames: a
drag that resizes back and forth (not one monotone sweep) with jitter, 20
static labels at three fluid type steps, a chat of messages that grows by
one every five frames (40 shown), and six container-relative cards whose
widths follow the grid. Per quantum: misses per frame, entries at the end
(no eviction: the memory a session accumulates), and — codex's
"invisible" question — the frames on which any text's line count differs
from the unquantised layout.
*/
@("round1.shaping") @system
unittest
{
    import fluid;
    import q2_pages : fluidCard;
    static immutable string[24] words = ["the", "deploy", "finished", "on", "all", "hosts", "alert", "cleared",
        "latency", "under", "budget", "for", "users", "in", "Europe", "and", "Asia", "après", "naïve", "über",
        "configuration", "rolled", "back", "again"];
    ulong rng = 12345;
    uint next() { rng = rng * 6364136223846793005UL + 1442695040888963407UL; return cast(uint) (rng >> 33); }
    string sentence(int n)
    {
        string s;
        foreach (i; 0 .. n)
            s ~= (i ? " " : "") ~ words[next() % words.length];
        return s;
    }
    string[] labels, chat;
    foreach (i; 0 .. 20)
        labels ~= sentence(2 + i % 4);
    foreach (i; 0 .. 400)
        chat ~= sentence(5 + i % 17);
    enum frames = 2000;
    int[frames] widths;
    {
        int w = 900;
        foreach (f; 0 .. frames)
        {
            // a drag: 300 frames out, 300 back, with ±3 px jitter
            const phase = (f / 300) % 2;
            w += phase ? -2 : 2;
            widths[f] = w + cast(int) (next() % 7) - 3;
        }
    }
    static immutable Field[6] cards = [Field("Revenue", "Quarter on quarter"), Field("Churn", "Down two points"),
        Field("Users", "Daily actives"), Field("Latency", "p99 under budget"), Field("Errors", "Per million"),
        Field("Spend", "Month to date")];
    Node delegate(ref Ui) @safe view(int f) @safe
    {
        const shown = 20 + f / 5;
        const from = shown > 40 ? shown - 40 : 0;
        const msgs = chat[from .. shown < chat.length ? shown : chat.length];
        return (ref Ui ui) => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            labels.toUi(ui).mapByIndex!(l => ui.text(text: l, wrap: Wrap.words, size: step(cast(int) (l.length % 3) - 1))),
            ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
                cards[].toUi(ui).mapByIndex!(c => ui.fluidCard(title: c.label, body: c.value))),
            msgs.toUi(ui).mapByIndex!(m => ui.text(text: m, wrap: Wrap.words, size: step(0))));
    }
    static immutable int[5] quanta = [0, lu / 16, lu / 4, lu / 2, lu];
    static immutable string[5] qname = ["none (1/64 px)", "1/16 px", "1/4 px", "1/2 px", "1 px"];
    ulong[][5] lines; // per quantum, per frame: a hash of every text's line count
    string table = "| size quantum | misses per frame | hit rate per frame | entries after 2,000 frames | frames whose line breaks differ from unquantised |\n| --- | --- | --- | --- | --- |\n";
    foreach (qi, q; quanta)
    {
        auto t = new Theme;
        *t = guiTheme();
        t.fontQuantum = q;
        auto ui = new Ui;
        foreach (f; 0 .. frames)
        {
            ui.reset();
            ui.surface = Surface(widths[f], 4000, Backend.gui);
            ui.theme = t;
            ui.expectMsg!Q9Msg;
            cast(void) ui.frame(Env(), view(f)(*ui));
            ui.layOut(widths[f], 4000);
            ulong h = 1469598103934665603UL;
            foreach (i; 0 .. cast(uint) ui.nodeCount)
                if ((*ui)[Node(i)].kind == Kind.text)
                    h = (h ^ (ui.rectOf(Node(i)).h / ((*ui)[Node(i)].font64 > 0 ? roundLu((*ui)[Node(i)].font64 * 5L / 4) : 1))) * 1099511628211UL;
            lines[qi] ~= h;
        }
        size_t differ;
        foreach (f; 0 .. frames)
            differ += lines[qi][f] != lines[0][f];
        table ~= format("| %s | %.2f | %.1f%% | %s | %s of %s |\n", qname[qi], ui.shapes.misses / cast(double) frames,
            100.0 * (ui.shapes.firstUses - ui.shapes.misses) / ui.shapes.firstUses, ui.shapes.length, differ, frames);
    }
    writeln("\n## Round 1 shaping cache (realistic session)\n", table);
}
