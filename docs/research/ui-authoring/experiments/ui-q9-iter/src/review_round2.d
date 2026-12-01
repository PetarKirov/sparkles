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
        // Round 2: the core's own flow boxes switch axes in a vertical writing mode (a quarter of them)
        f.setDir = true;
        f.vertical = r.below(4) == 0;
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
    if (f.kind == 3)
        f.f = Flex(column: r.below(3) == 0, wrap: r.below(3) == 0, reverse: false, alignItems: cast(GA) r.below(6),
            justifyContent: cast(Content) r.below(8), alignContent: cast(Content) r.below(8), rowGap: r.below(4),
            colGap: r.below(4));
    foreach (_; 0 .. n)
        f.kids ~= rndTree(r, depth - 1, f.kind);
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

/// Round 2: the core's own flow boxes switch axes in a vertical writing mode: a column (the block flow)
/// runs left to right in vertical-lr and right to left in vertical-rl; a row runs down the inline axis.
@("review.round2.vertical.coreFlowAxes") @safe
unittest
{
    Rect[3] lay(Dir d, bool vrl)
    {
        auto up = new Ui;
        ref ui = *up;
        cast(void) ui.frame(Env(), ui.box(layout: Lay(dir: d, gap: 1, w: Sizing.fixed(40), h: Sizing.fixed(30)),
            env: EnvOverride(true, Env(vertical: true, vrl: vrl)), children:
            ui.box(layout: Lay(w: Sizing.fixed(10), h: Sizing.fixed(5))),
            ui.box(layout: Lay(w: Sizing.fixed(7), h: Sizing.fixed(4)))));
        ui.layOut(100, 100);
        return [ui.rectOf(Node(0)), ui.rectOf(Node(1)), ui.rectOf(Node(2))];
    }
    // vertical-lr: the block flow runs left to right, a gap apart
    auto r = lay(Dir.column, false);
    assert(r[1] == Rect(0, 0, 10, 5) && r[2] == Rect(11, 0, 7, 4), format("%s", r));
    // vertical-rl: right to left, from the box's right edge
    r = lay(Dir.column, true);
    assert(r[1] == Rect(30, 0, 10, 5) && r[2] == Rect(22, 0, 7, 4), format("%s", r));
    // a row runs along the inline axis: down
    r = lay(Dir.row, false);
    assert(r[1] == Rect(0, 0, 10, 5) && r[2] == Rect(0, 6, 7, 4), format("%s", r));
}

/// Debugging aid: greedily shrinks seed `seed`'s tree at width `w` while it still fails, and prints it.
void shrinkSeed(int seed, int w) @system
{
    import std.stdio : writeln;
    auto r = Rng(seed * 104_729 + 7);
    auto tree = rndTree(r, 4, -1);
    bool fails()
    {
        Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: buildFz(u, tree));
        auto ui = new Ui;
        const on = run(ui, w, b, true);
        auto ui2 = new Ui;
        const off = run(ui2, w, b, false);
        return !on.finite || on.violations.length || on.layout != off.layout || on.draw != off.draw;
    }
    assert(fails());
    Fz[] all()
    {
        Fz[] o;
        void go(Fz f) { o ~= f; foreach (k; f.kids) go(k); }
        go(tree);
        return o;
    }
    bool changed = true;
    while (changed)
    {
        changed = false;
        foreach (f; all())
        {
            foreach (i; 0 .. f.kids.length)
            {
                auto save = f.kids;
                f.kids = f.kids[0 .. i] ~ f.kids[i + 1 .. $];
                if (fails()) { changed = true; break; }
                f.kids = save;
                // hoist a grandchild
                auto k = save[i];
                foreach (j; 0 .. k.kids.length)
                {
                    f.kids = save.dup;
                    f.kids[i] = k.kids[j];
                    if (k.kids[j].kind != 1 || true)
                    {
                        auto ki = k.kids[j].item;
                        k.kids[j].item = k.item;
                        if (fails()) { changed = true; break; }
                        k.kids[j].item = ki;
                    }
                    f.kids = save;
                }
                if (changed) break;
            }
            if (changed) break;
            void tryReset(T)(ref T field, T v)
            {
                if (changed || field == v) return;
                auto s = field;
                field = v;
                if (fails()) changed = true; else field = s;
            }
            tryReset(f.lay.margin, Margin.init);
            tryReset(f.lay.minW, Sizing.init);
            tryReset(f.lay.maxW, Sizing.init);
            tryReset(f.lay.minH, Sizing.init);
            tryReset(f.lay.maxH, Sizing.init);
            tryReset(f.lay.aspect, Ratio.init);
            tryReset(f.lay.wKey, SizeKey.init);
            tryReset(f.lay.padPctMask, ubyte(0));
            tryReset(f.lay.pad, Pad.init);
            tryReset(f.lay.w, Sizing.init);
            tryReset(f.lay.h, Sizing.init);
            tryReset(f.lay.dir, Dir.init);
            tryReset(f.lay.absolute, false);
            tryReset(f.item, GridItem.init);
            tryReset(f.rtl, false);
            tryReset(f.g.colGap, Len.init);
            tryReset(f.g.rowGap, Len.init);
            tryReset(f.g.justifyContent, Content.init);
            tryReset(f.g.alignItems, GA.normal);
            tryReset(f.g.colGapPct, -1);
            tryReset(f.g.flow, Flow.row);
            tryReset(f.g.colNames, null);
            tryReset(f.g.autoColList, null);
            tryReset(f.g.alignItems, GA.normal);
            tryReset(f.data, LayoutData.init);
            if (!f.vertical)
                tryReset(f.setDir, false);
            foreach (side; [Margin.L, Margin.T, Margin.R, Margin.B])
                tryReset(f.lay.padPctMask, cast(ubyte) (f.lay.padPctMask & ~side));
            foreach (i; 0 .. f.g.cols.length)
                if (!changed && f.g.cols.length > 1)
                    tryReset(f.g.cols, f.g.cols[0 .. i] ~ f.g.cols[i + 1 .. $]);
            foreach (i; 0 .. f.g.rows.length)
                if (!changed)
                    tryReset(f.g.rows, f.g.rows[0 .. i] ~ f.g.rows[i + 1 .. $]);
            foreach (i; 0 .. f.g.cols.length)
                if (!changed)
                    tryReset(f.g.cols, f.g.cols[0 .. i] ~ autoTrack() ~ f.g.cols[i + 1 .. $]);
            if (f.kind == 1)
            {
                import std.string : lastIndexOf;
                const sp = f.text.lastIndexOf(' ');
                if (sp > 0)
                    tryReset(f.text, f.text[0 .. sp]);
                if (f.text.length > 1)
                    tryReset(f.text, f.text[0 .. 1]);
            }
            if (changed) break;
        }
    }
    void show(const(Fz) f, int d)
    {
        import std.range : repeat;
        import std.array : join;
        writeln("  ".repeat(d).join, "kind=", f.kind, " vert=", f.vertical, " setDir=", f.setDir, " rtl=", f.rtl,
            " w=", f.lay.w.mode, ":", f.lay.w.value, " h=", f.lay.h.mode, ":", f.lay.h.value, " pad=", f.lay.pad,
            " pct=", f.lay.padPctMask, ":", f.lay.padPct, " m=", f.lay.margin, " minW=", f.lay.minW.mode, ":", f.lay.minW.value,
            " maxW=", f.lay.maxW.mode, ":", f.lay.maxW.value, " minH=", f.lay.minH.mode, ":", f.lay.minH.value,
            " maxH=", f.lay.maxH.mode, ":", f.lay.maxH.value, " asp=", f.lay.aspect, " key=", f.lay.wKey, " abs=", f.lay.absolute,
            " dir=", f.lay.dir, " item=", f.item, " data=", f.data,
            f.kind == 1 ? " text=" ~ f.text : "",
            f.kind == 2 ? format(" cols=%s rows=%s flow=%s gaps=%s/%s/%s jc=%s ai=%s names=%s autoCols=%s",
                f.g.cols, f.g.rows, f.g.flow, f.g.colGap, f.g.rowGap, f.g.colGapPct, f.g.justifyContent, f.g.alignItems,
                f.g.colNames, f.g.autoColList) : "",
            f.kind == 3 ? format(" flex=%s", f.f) : "");
        foreach (k; f.kids)
            show(k, d + 1);
    }
    show(tree, 0);
    Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children: buildFz(u, tree));
    auto ui = new Ui;
    const s = run(ui, w, b, true);
    ui.dump((uint d, scope const(char)[] t) { import std.range : repeat; import std.array : join; writeln("  ".repeat(d).join, t); });
    writeln(s.violations);
}

/**
Round 2: the fuzzer's unbounded case, shrunk (seed 57): a vertical box over a vertical grid whose fr
column holds an empty horizontal item with an aspect ratio. The grid's inline size is indefinite, so
the item's width in its rows' indefinite room is fit-content (its max-content width, 0), not the room
itself; taken as its width, the room became an unbounded height through the ratio.
*/
@("review.round2.vertical.orthogonalRatioBounded") @safe
unittest
{
    foreach (rows; [[fitContent(Len.px(27))], cast(Track[]) []])
        foreach (w; [40, 160])
        {
            auto up = new Ui;
            ref ui = *up;
            Lay il;
            il.aspect = Ratio(1, 3);
            cast(void) ui.frame(Env(), ui.box(layout: Lay(w: Sizing.grow), children:
                ui.box(env: EnvOverride(true, Env(vertical: true)), children:
                    ui.box(custom: ui.layout(Grid(cols: [fr(229)].idup, rows: rows.idup)), children:
                        ui.box(layout: il, env: EnvOverride(true, Env()))))));
            ui.layOut(w, 2000);
            foreach (n; 1 .. 4)
                assert(ui.rectOf(Node(n)) == Rect(0, 0, 0, 0), format("%s: %s", n, ui.rectOf(Node(n))));
            assert(ui.agreementViolations.length == 0);
        }
}

/**
Round 2: the fuzzer's vertical-grid case, shrunk (seed 358): a vertical grid holding a vertical grid with a
percentage inline-end padding. A vertical item's inline contribution read its percentage padding at the
containing block as last set, so once an arrange had set it to the item's area, measuring the outer grid
again counted the padding (26) where the arrange had sized the column with it at 0 (25). Its columns are
now sized with the padding at 0 whatever was set before (cyclic, as a horizontal item's are); the
arrange still resolves it against the area, inside the item stretched to its column.
*/
@("review.round2.vertical.pctPaddingColumnSizing") @safe
unittest
{
    foreach (w; [40, 160, 700])
    {
        auto up = new Ui;
        ref ui = *up;
        ui.surface = Surface(w, 2000, Backend.terminal);
        ui.theme = null;
        Lay bb;
        bb.borderBox = true;
        Lay inner = bb;
        inner.padPctMask = Margin.B;
        inner.padPct = Pad(0, 0, 0, 4);
        Lay marg = bb;
        marg.margin = Margin(1, 5, 1, 2);
        cast(void) ui.frame(Env(), ui.box(layout: Lay(w: Sizing.grow), children:
            ui.box(layout: bb, children:
                ui.box(layout: bb, env: EnvOverride(true, Env(vertical: true)), custom: ui.layout(Grid(cols: [autoTrack()].idup)), children:
                    ui.box(layout: inner, custom: ui.layout(Grid(cols: [autoTrack(), autoTrack()].idup)), children:
                        ui.box(layout: bb, children: ui.text(text: "a bb dddd", wrap: Wrap.words)),
                        ui.box(layout: marg, children: ui.text(text: "fox quick", wrap: Wrap.words)))))));
        ui.layOut(w, 2000);
        assert(ui.agreementViolations.length == 0, format("%s: %s", w, ui.agreementViolations));
        // the outer grid's column (its height) is the inner grid's content, 25; the item stretches to it, padding inside
        assert(ui.rectOf(Node(2)).h == 25 && ui.rectOf(Node(3)).h == 25, format("%s: %s %s", w, ui.rectOf(Node(2)), ui.rectOf(Node(3))));
    }
}

/**
Round 2: the same stale basis through a custom layout's intrinsic size (seed 373, shrunk): a vertical grid
over a vertical column flexbox holding one with a percentage inline-end padding, around a fixed inline
size of 39. The outer flexbox's intrinsic inline size read that padding at the width its arrange had set
(40, not 39); an intrinsic size now resolves its children's percentage padding against zero (cyclic).
The arrange resolves it against the flexbox's inline size, so the inner one is 40 and overflows, aligned
to the end.
*/
@("review.round2.vertical.pctPaddingIntrinsic") @safe
unittest
{
    foreach (w; [40, 160, 700])
    {
        auto up = new Ui;
        ref ui = *up;
        ui.surface = Surface(w, 2000, Backend.terminal);
        ui.theme = null;
        Lay bb;
        bb.borderBox = true;
        Lay inner = bb;
        inner.padPctMask = Margin.B;
        inner.padPct = Pad(0, 0, 0, 5);
        Lay leaf = bb;
        leaf.h = Sizing.fixed(39);
        cast(void) ui.frame(Env(), ui.box(layout: Lay(w: Sizing.grow), children:
            ui.box(layout: bb, env: EnvOverride(true, Env(vertical: true)), custom: ui.layout(Grid(cols: [autoTrack()].idup)), children:
                ui.box(layout: bb, custom: ui.layout(Flex(column: true, alignItems: GA.end, justifyContent: Content.center,
                    alignContent: Content.end, rowGap: 2)), children:
                    ui.box(layout: inner, custom: ui.layout(Flex(column: true, justifyContent: Content.center,
                        alignContent: Content.stretch, rowGap: 3, colGap: 2)), children:
                        ui.box(layout: leaf, children: ui.text(text: "a", wrap: Wrap.words)))))));
        ui.layOut(w, 2000);
        assert(ui.agreementViolations.length == 0, format("%s: %s", w, ui.agreementViolations));
        assert(ui.rectOf(Node(1)).h == 39 && ui.rectOf(Node(3)) == Rect(0, -1, 1, 40),
            format("%s: %s %s", w, ui.rectOf(Node(1)), ui.rectOf(Node(3))));
    }
}

/**
Round 2: `safe` self-alignment of an abspos box whose parent grid is `position: static`
(`grid_absolute_safe_static_outer_cb_tentative`, the approved override; css-position-3 §4.1, §4.3, §5.2).
The containing block is the root's padding box (x 3..203, y 3..28) and the static-position rectangle the
grid's content box (x 5..35, y 6..31), the grid area ignored. With both insets auto, end alignment makes
the inset-modified containing block x 3..35, and centring y 9..28 (centred on the rectangle, out to the
nearer edge). `safe` aligns an overflowing box to that block's start: (3, 9); with `top: 20px`, y 23; a
15 × 10 box fits: (20, 13.5); margins 2px 4px put the margin box there: (7, 11); `unsafe`: (−10, 1).
*/
@("review.round2.abspos.safeStaticOuterCb") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum item = `<div style="position: absolute; grid-area: 2 / 2 / 3 / 3; width: 45px; height: 35px; `;
    enum html = `<div id="test-root" style="display: block; position: relative; width: 200px; height: 25px; `
        ~ `border: 3px solid blue; box-sizing: content-box;">`
        ~ `<div style="display: grid; position: static; width: 30px; height: 25px; padding: 2px 1px; `
        ~ `border: 1px solid black; grid-template-rows: 3px 14px 3px; grid-template-columns: 2px 20px 2px; box-sizing: content-box;">`
        ~ item ~ `justify-self: safe end; align-self: safe center;"></div>`
        ~ item ~ `top: 20px; justify-self: safe end; align-self: safe center;"></div>`
        ~ `<div style="position: absolute; grid-area: 2 / 2 / 3 / 3; width: 15px; height: 10px; justify-self: safe end; align-self: safe center;"></div>`
        ~ item ~ `margin: 2px 4px; justify-self: safe end; align-self: safe center;"></div>`
        ~ item ~ `justify-self: unsafe end; align-self: unsafe center;"></div>`
        ~ `</div></div>`;
    double[4][] want = [[0.0, 0, 206, 31], [3.0, 3, 34, 31], [3.0, 9, 45, 35], [3.0, 23, 45, 35], [20, 13.5, 15, 10],
        [7.0, 11, 45, 35], [-10.0, 1, 45, 35]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}
