/**
Round 2: fuzz coverage of the CSS box properties and layouts round 2 added —
margins (some `auto`, some percentages), min-/max-sizes, aspect ratios, size
keywords, percentage padding, `direction`, absolutely positioned children,
named-line placement, multi-track auto tracks, and the flex and block
layouts — over random trees, with round 1's invariants:

1. the query cache on and off give the same layout and draw list;
2. every core flow box's measure agrees with its arrange;
3. a second layout of the same frame is identical;
4. no crash, and every rectangle is finite.
*/
module review_round2;

import std.format : format;

import uicore;
import fluid;
import grid;
import flexbox;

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
    int kind; // 0 core box, 1 text, 2 grid, 3 flex, 4 block
    Lay lay;
    GridItem item;
    LayoutData data;
    string text;
    Grid g;
    Flex f;
    bool rtl, setDir, vertical;
    Fz[] kids;
}

private immutable string[] wordsPool = ["a", "bb", "ccc", "dddd", "the", "quick", "fox"];
private immutable string[] names = ["a", "b", "c"];

private Sizing rndLimit(ref Rng r) @safe
{
    switch (r.below(5))
    {
        case 0: return Sizing.fixed(r.below(40));
        case 1: return Sizing.percent(10 + r.below(90));
        default: return Sizing.fit;
    }
}

private Track rndTrack(ref Rng r) @safe
{
    switch (r.below(7))
    {
        case 0: return px(1 + r.below(30));
        case 1: return fr(50 + r.below(200));
        case 2: return autoTrack();
        case 3: return minContent();
        case 4: return fitContent(Len.px(5 + r.below(30)));
        case 5: return minmax(fnPx(r.below(10)), fnFr());
        default: return pct(10 + r.below(40));
    }
}

private GridLine rndLine(ref Rng r) @safe
{
    switch (r.below(6))
    {
        case 0: return GridLine(1 + r.below(3));
        case 1: return GridLine(0, names[r.below(3)]);
        case 2: return GridLine(1 + r.below(2), null, true);
        case 3: return GridLine(-1 - r.below(2));
        default: return GridLine.init;
    }
}

private void rndBox(ref Rng r, ref Lay lay) @safe
{
    lay.borderBox = true;
    if (r.below(3) == 0)
    {
        lay.margin = Margin(r.below(6), r.below(6), r.below(6), r.below(6));
        if (r.below(3) == 0)
            lay.margin.autos = cast(ubyte) r.below(16);
        if (r.below(4) == 0)
            lay.margin.pcts = cast(ubyte) r.below(16);
    }
    if (r.below(3) == 0) lay.minW = rndLimit(r);
    if (r.below(3) == 0) lay.maxW = rndLimit(r);
    if (r.below(4) == 0) lay.minH = rndLimit(r);
    if (r.below(4) == 0) lay.maxH = rndLimit(r);
    if (r.below(6) == 0) lay.aspect = Ratio(1 + r.below(3), 1 + r.below(3));
    if (r.below(8) == 0) lay.wKey = cast(SizeKey) (1 + r.below(4));
    if (r.below(6) == 0)
    {
        lay.padPctMask = cast(ubyte) r.below(16);
        lay.padPct = Pad(cast(ushort) r.below(10), cast(ushort) r.below(10), cast(ushort) r.below(10), cast(ushort) r.below(10));
    }
    lay.pad = Pad(cast(ushort) r.below(3), cast(ushort) r.below(3), cast(ushort) r.below(3), cast(ushort) r.below(3));
    switch (r.below(6))
    {
        case 0: lay.w = Sizing.fixed(5 + r.below(60)); break;
        case 1: lay.w = Sizing.percent(20 + r.below(80)); break;
        default: break;
    }
    if (r.below(5) == 0)
        lay.h = Sizing.fixed(5 + r.below(40));
}

private Fz rndTree(ref Rng r, int depth, int parentKind) @safe
{
    auto f = new Fz;
    const pick = depth <= 0 ? 1 : r.below(10);
    if (parentKind == 2)
    {
        f.item = GridItem(rndLine(r), rndLine(r), rndLine(r), rndLine(r), cast(GA) r.below(8), cast(GA) r.below(6),
            r.below(4) == 0, r.below(4) == 0);
        if (r.below(8) == 0) // absolutely positioned in a grid area
        {
            f.lay.absolute = true;
            f.lay.inset = Inset(r.below(10), r.below(10), r.below(10), r.below(10), cast(ubyte) r.below(16));
        }
    }
    if (parentKind == 3)
        f.data = flexItem(r.below(3) * 100, r.below(3) * 100, r.below(4) == 0 ? r.below(40) : -1, cast(GA) r.below(6));
    if (r.below(10) == 0)
    {
        f.setDir = true;
        f.rtl = r.below(2) == 0;
        f.vertical = r.below(3) == 0; // a vertical writing mode (orthogonal to its parent, or not)
    }
    if (pick < 3)
    {
        f.kind = 1;
        string t;
        foreach (i; 0 .. 1 + r.below(5))
            t ~= (i ? " " : "") ~ wordsPool[r.below(cast(int) wordsPool.length)];
        f.text = t;
        rndBox(r, f.lay);
        return f;
    }
    rndBox(r, f.lay);
    const n = 1 + r.below(4);
    f.kind = pick < 5 ? 0 : pick < 8 ? 2 : pick < 9 ? 3 : 4;
    if (f.kind == 0)
    {
        f.lay.dir = cast(Dir) r.below(3);
        // the core's own flow boxes do not transpose: they stay horizontal (an orthogonal flow when
        // inside a vertical layout), only custom layouts and text leaves take a vertical writing mode
        f.setDir = true;
        f.vertical = false;
    }
    if (f.kind == 2)
    {
        Track[] cols, rows;
        foreach (_; 0 .. 1 + r.below(3))
            cols ~= rndTrack(r);
        foreach (_; 0 .. r.below(3))
            rows ~= rndTrack(r);
        const(string[])[] cn;
        foreach (k; 0 .. cols.length + 1)
            cn ~= r.below(3) == 0 ? [names[r.below(3)]] : null;
        f.g = Grid(cols: cols.idup, rows: rows.idup, colGap: Len.px(r.below(4)), rowGap: Len.px(r.below(4)),
            flow: cast(Flow) r.below(4), alignItems: r.below(4) == 0 ? GA.baseline : GA.normal,
            justifyContent: cast(Content) r.below(8));
        f.g.colNames = cn;
        if (r.below(4) == 0)
            f.g.autoColList = [px(3 + r.below(10)), autoTrack()].idup;
        if (r.below(5) == 0)
            f.g.colGapPct = r.below(1000);
    }
    if (f.kind >= 2) // vertical containers: covered by the browser fixtures, not fuzzed yet (see NOTES)
        f.vertical = false;
    if (f.kind == 3)
        f.f = Flex(column: r.below(3) == 0, wrap: r.below(3) == 0, reverse: false, alignItems: cast(GA) r.below(6),
            justifyContent: cast(Content) r.below(8), alignContent: cast(Content) r.below(8), rowGap: r.below(4),
            colGap: r.below(4));
    foreach (_; 0 .. n)
        f.kids ~= rndTree(r, f.setDir && f.vertical ? 0 : depth - 1, f.kind); // a vertical layout holds leaves (see NOTES: core flows do not transpose)
    return f;
}

private Node buildFz(ref Ui ui, const(Fz) f) @safe pure nothrow @nogc
{
    const env = f.setDir ? EnvOverride(true, Env(rtl: f.rtl, vertical: f.vertical)) : EnvOverride.init;
    const item = ui.itemData(f.item);
    final switch (f.kind)
    {
        case 0: return ui.box(layout: f.lay, data: f.data, item: item, env: env, children:
            f.kids.toUi(ui).mapByIndex!(k => buildFz(ui, k)));
        case 1: return ui.box(layout: f.lay, data: f.data, item: item, env: env, children: ui.text(text: f.text, wrap: Wrap.words));
        case 2: return ui.box(layout: f.lay, data: f.data, item: item, env: env, custom: ui.layout(f.g), children:
            f.kids.toUi(ui).mapByIndex!(k => buildFz(ui, k)));
        case 3: return ui.box(layout: f.lay, data: f.data, item: item, env: env, custom: ui.layout(f.f), children:
            f.kids.toUi(ui).mapByIndex!(k => buildFz(ui, k)));
        case 4: return ui.box(layout: f.lay, data: f.data, item: item, env: env, custom: ui.layout(Block()), children:
            f.kids.toUi(ui).mapByIndex!(k => buildFz(ui, k)));
    }
}

private struct Sig
{
    ulong layout, draw;
    string[] violations;
    bool finite;
}

private Sig run(Ui* ui, int w, scope Node delegate(ref Ui) @safe build, bool cache) @safe
{
    ui.intrinsicCache = cache;
    ui.reset();
    ui.surface = Surface(w, 2000, Backend.terminal);
    ui.theme = null;
    cast(void) ui.frame(Env(), build(*ui));
    ui.layOut(w, 2000);
    DrawList list;
    ui.paint(list, 0);
    ulong d = 1469598103934665603UL;
    foreach (ref op; list.ops[])
        foreach (v; [cast(int) op.kind, op.x, op.y, op.w, op.h])
            d = (d ^ cast(uint) v) * 1099511628211UL;
    bool finite = true;
    foreach (i; 0 .. ui.nodeCount)
    {
        const r = ui.rectOf(Node(cast(uint) i));
        finite = finite && r.w >= 0 && r.h >= 0 && r.w < 1_000_000 && r.h < 1_000_000;
    }
    auto s = Sig(ui.layoutHash, d, ui.agreementViolations, finite);
    ui.intrinsicCache = true;
    return s;
}

@("review.round2.fuzz.cssInvariants") @safe
unittest
{
    foreach (seed; 0 .. 400)
    {
        auto r = Rng(seed * 104_729 + 7);
        const tree = rndTree(r, 4, -1);
        Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: buildFz(u, tree));
        foreach (w; [40, 160, 700])
        {
            auto ui = new Ui;
            const on = run(ui, w, b, true);
            auto ui2 = new Ui;
            const off = run(ui2, w, b, false);
            assert(on.layout == off.layout && on.draw == off.draw, format("seed %s w %s: cache on/off differ", seed, w));
            assert(on.violations.length == 0, format("seed %s w %s: measure/arrange disagree:\n  %-(%s\n  %)",
                seed, w, on.violations));
            assert(on.finite, format("seed %s w %s: a rectangle is negative or unbounded", seed, w));
            const again = run(ui, w, b, true);
            assert(again.layout == on.layout && again.draw == on.draw, format("seed %s w %s: not deterministic", seed, w));
        }
    }
}

/// Debugging aid: lays out seed `seed` at width `w` and prints the tree and its violations.
void debugSeed(int seed, int w) @system
{
    import std.stdio : writeln;
    auto r = Rng(seed * 104_729 + 7);
    const tree = rndTree(r, 4, -1);
    void show(const(Fz) f, int d)
    {
        import std.range : repeat;
        import std.array : join;
        writeln("  ".repeat(d).join, f.kind, " w=", f.lay.w, " h=", f.lay.h, " m=", f.lay.margin, " min=", f.lay.minH,
            " max=", f.lay.maxH, " pad=", f.lay.pad, " pct=", f.lay.padPctMask, " asp=", f.lay.aspect, " key=", f.lay.wKey,
            " abs=", f.lay.absolute, " dir=", f.lay.dir, " vert=", f.vertical, " kind=", f.kind);
        foreach (k; f.kids)
            show(k, d + 1);
    }
    show(tree, 0);
    Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: buildFz(u, tree));
    auto ui = new Ui;
    const s = run(ui, w, b, true);
    ui.dump((uint d, scope const(char)[] t) { import std.range : repeat; import std.array : join; writeln("  ".repeat(d).join, t); });
    writeln(s.violations);
    foreach (i; 0 .. cast(uint) ui.nodeCount)
        if (ui.rectOf(Node(i)).w < 0 || ui.rectOf(Node(i)).h < 0 || ui.rectOf(Node(i)).w >= 1_000_000 || ui.rectOf(Node(i)).h >= 1_000_000)
            writeln("BAD node ", i, " ", ui.rectOf(Node(i)), " vert ", (*ui)[Node(i)].env.vertical, " kind ", (*ui)[Node(i)].kind, " pkind ", (*ui)[Node((*ui)[Node(i)].parent)].kind, " pvert ", (*ui)[Node((*ui)[Node(i)].parent)].env.vertical);
    {
        const r53 = ui.layoutRectOf(Node(1));
        cast(void) r53;
    }
    foreach (i; [1u])
    {
        const q = (*ui)[Node(i)];
        writeln("node ", i, " kind ", q.kind, " dir ", q.dir, " vert ", q.env.vertical, " parent ", q.parent, " pvert ", (*ui)[Node(q.parent)].env.vertical, " pkind ", (*ui)[Node(q.parent)].kind, " pdir ", (*ui)[Node(q.parent)].dir, " h ", q.h, " pad ", q.pad, " css ", q.css != uint.max, " clip ", q.clipY);
        foreach (k; ui.kidsOf(Node(i)))
            writeln("  kid ", k, " ", (*ui)[Node(k)].kind, " h ", (*ui)[Node(k)].h, " float ", (*ui)[Node(k)].floating, " vert ", (*ui)[Node(k)].env.vertical);
    }
}

/// Round 2: last-baseline alignment over several lines: the one-line item's
/// last baseline meets the two-line item's second line, at the row's end.
@("review.round2.lastBaseline.multiline") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div id="test-root" style="display: grid; width: 200px; grid-template-columns: 100px 100px; `
        ~ `align-items: last baseline;"><div style="width: 10px;">H H</div><div>H</div></div>`;
    double[4][] want = [[0, 0, 200, 20], [0, 0, 10, 20], [100, 10, 100, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}
