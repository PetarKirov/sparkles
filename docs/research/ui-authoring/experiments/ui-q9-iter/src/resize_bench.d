/**
Round 3: nested grids and subgrids under a window resize. The `q2` bench
lays a page out at one width, frame after frame; here the width changes
every frame — one pixel at a time over 360 → 1280 px, and in jumps across
that range — with the intrinsic cache on, against a frame repeated at one
width, a cold first frame (a fresh `Ui`) and the same frame with the cache
off. Instructions per frame come from the benchmark rows; the query and
cache-miss counts per frame (deterministic) are printed as a table first.

The query cache lives for one frame (`Ui.reset` drops it, in round 1 as
now), so a resized frame cannot reuse an answer from the frame before: it
should cost what a frame repeated at its width costs, not what a frame
without the cache costs.

Written against round 1's API too, so the same file measures both trees.
*/
module resize_bench;

import bench_compat : benchCaseOld;
import std.format : format;

import sparkles.test_runner.attributes : benchCases;
import sparkles.test_runner.bench : blackBox, Metric, Unit;

import uicore;
import fluid;
import grid;
import q2_pages : nestedGrids;
import q2_tests : guiT;
import q9_model;

private __gshared const(void)*[] keepAlive;

private struct Sweep
{
    Ui ui;
    DrawList list;
    Node delegate(ref Ui) build;
    const(int)[] widths;
    size_t at;
}

private void frameAt(Sweep* s, int w) @system
{
    s.ui.reset();
    s.ui.surface = Surface(w, 900, Backend.gui);
    s.ui.theme = &guiT;
    s.ui.expectMsg!Q9Msg;
    cast(void) s.ui.frame(Env(), s.build(s.ui));
    s.ui.layOut(w, 900);
    s.list.clear();
    s.ui.paint(s.list, 0);
    s.ui.commitStore();
}

private int nextWidth(Sweep* s) @system
{
    const w = s.widths[s.at];
    s.at = (s.at + 1) % s.widths.length;
    return w;
}

/// Per-frame query and miss counts over one pass of `widths` (after a warm-up pass).
private LayoutStats perFrame(Node delegate(ref Ui) build, const(int)[] widths, bool cache, bool cold) @system
{
    auto s = new Sweep;
    s.build = build;
    s.widths = widths;
    s.ui.intrinsicCache = cache;
    if (!cold)
        foreach (w; widths)
            frameAt(s, w);
    LayoutStats sum;
    foreach (w; widths)
    {
        if (cold)
        {
            s = new Sweep;
            s.build = build;
            s.ui.intrinsicCache = cache;
        }
        frameAt(s, w);
        const a = s.ui.stats; // (a frame's own: `layOut` starts them afresh)
        sum.minQ += a.minQ;
        sum.minC += a.minC;
        sum.maxQ += a.maxQ;
        sum.maxC += a.maxC;
        sum.heightQ += a.heightQ;
        sum.heightC += a.heightC;
    }
    const n = widths.length;
    foreach (ref v; [&sum.minQ, &sum.minC, &sum.maxQ, &sum.maxC, &sum.heightQ, &sum.heightC])
        *v = (*v + n / 2) / n;
    return sum;
}

@("ui.resize") @benchCases @system
unittest
{
    import std.stdio : writefln;

    static int[] steps()
    {
        int[] r;
        foreach (w; 360 .. 1281)
            r ~= w;
        return r;
    }
    static immutable int[] step1 = steps();
    // jumps across the range, no width twice in a row (a window snapped, rotated, docked)
    static immutable int[16] jumps = [1280, 360, 1024, 412, 1180, 530, 860, 1270, 375, 700, 1110, 480, 960, 640, 1200, 768];
    static immutable int[1] steady = [1280];
    static immutable int[1] first = [360];

    writefln("resize sweep: per frame, min-content queries/misses, max-content queries/misses, height queries/misses");
    foreach (d; [2, 4, 6])
        foreach (sub; [false, true])
        {
            const page = format("resize %s depth %s", sub ? "subgrids" : "grids", d);
            auto b = nestBuild(d, sub);
            static struct Row { string name; const(int)[] ws; bool cache, cold; }
            foreach (row; [Row("cold first frame 360", first[], true, true), Row("steady 1280", steady[], true, false),
                Row("1 px steps 360-1280", step1[], true, false), Row("jumps 360-1280", jumps[], true, false),
                Row("steady 1280, no cache", steady[], false, false), Row("1 px steps, no cache", step1[], false, false)])
            {
                const st = perFrame(b, row.ws, row.cache, row.cold);
                writefln("| %s | %s | %s / %s | %s / %s | %s / %s |", page, row.name, st.minQ, st.minC, st.maxQ, st.maxC,
                    st.heightQ, st.heightC);
                register(page, row.name, b, row.ws, row.cache, row.cold);
            }
        }
}

private Node delegate(ref Ui) nestBuild(int d, bool sub) @safe
    => (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.nestedGrids(d, sub));

// (its own function: closures made in a loop would share the loop's variables)
private void register(string page, string name, Node delegate(ref Ui) b, const(int)[] ws, bool cache, bool cold) @system
{
    auto s = new Sweep;
    s.build = b;
    s.widths = ws;
    s.ui.intrinsicCache = cache;
    foreach (w; ws)
        frameAt(s, w);
    auto timed = () {
        if (cold)
        {
            s.ui = Ui.init;
            s.ui.intrinsicCache = true;
        }
        frameAt(s, nextWidth(s));
        return blackBox(s.ui.layoutHash);
    };
    keepAlive ~= [cast(const(void)*) s, timed.ptr];
    benchCaseOld(name: name, labels: ["group": "resize", "case": page], timed: timed,
        after: (ref ulong h) {}, metrics: [Metric(Unit("frame"), 1, Metric.Mode.rate)]);
}
