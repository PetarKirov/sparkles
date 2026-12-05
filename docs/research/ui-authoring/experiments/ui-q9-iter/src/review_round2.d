/**
Round 2: fuzz coverage of the CSS box properties and layouts round 2 added —
margins (some `auto`, some percentages), min-/max-sizes (some intrinsic keywords), aspect ratios, size
keywords, percentage padding (some content-box), `direction`, absolutely positioned children,
named-line placement, multi-track auto tracks, the flex and block layouts and line boxes of atoms
— over random trees, with round 1's invariants:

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
import lines; // Round 2: line boxes of atoms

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
    int kind; // 0 core box, 1 text, 2 grid, 3 flex, 4 block, 5 lines (Round 2)
    Lines lines;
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
        default:
            if (r.below(3) == 0) // `calc(P% ± L)`, the length negative at times
            {
                const f = fnPctPlus((10 + r.below(40)) * 100, Len.px(r.below(30) - 10));
                return Track(f, f);
            }
            return pct(10 + r.below(40));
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
    if (r.below(10) == 0) // Round 2: an intrinsic keyword as a min or max size (`min-content` … `fit-content`)
    {
        const k = cast(SizeKey) (1 + r.below(3));
        final switch (r.below(4))
        {
            case 0: lay.minWKey = k; break;
            case 1: lay.maxWKey = k; break;
            case 2: lay.minHKey = k; break;
            case 3: lay.maxHKey = k; break;
        }
    }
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
    if (r.below(6) == 0) // Round 2: `box-sizing: content-box`: percentage padding widens fixed sizes and limits
        lay.contentBox = true;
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
    if (pick == 9 && r.below(2) == 0) // Round 2: a line box: words, atoms (any subtree) and breaks
    {
        f.kind = 5;
        Piece[] ps;
        foreach (_; 0 .. 1 + r.below(8))
        {
            const k = r.below(6);
            if (k < 3)
                ps ~= Piece(Piece.Kind.word, r.below(2) == 0, false, 1 + r.below(4));
            else if (k < 5)
            {
                ps ~= Piece(Piece.Kind.atom, r.below(2) == 0, r.below(2) == 0, cast(int) f.kids.length, r.below(4) - 1);
                f.kids ~= rndTree(r, depth - 1, 5);
            }
            else
            {
                ps ~= Piece(Piece.Kind.br, r.below(2) == 0, false, cast(int) f.kids.length);
                f.kids ~= new Fz;
            }
        }
        static immutable int[5] lhs = [-1, 0, 2, 3, 5];
        f.lines = Lines(ps.idup, 2, 2, 2, 1, lhs[r.below(5)], r.below(3));
        return f;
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
        case 5: return ui.box(layout: f.lay, data: f.data, item: item, env: env, custom: ui.layout(f.lines), children:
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
    const seed0 = fuzzSeedBase(); // Round 3: `UIQ9_FUZZ_SEED_BASE` runs a fresh range
    foreach (seed; seed0 .. seed0 + fuzzSeedCount(400))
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
                if (f.kind != 5) // a line box's pieces index its children
                {
                    f.kids = f.kids[0 .. i] ~ f.kids[i + 1 .. $];
                    if (fails()) { changed = true; break; }
                    f.kids = save;
                }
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
            tryReset(f.lay.contentBox, false);
            tryReset(f.lay.minWKey, SizeKey.init);
            tryReset(f.lay.maxWKey, SizeKey.init);
            tryReset(f.lay.minHKey, SizeKey.init);
            tryReset(f.lay.maxHKey, SizeKey.init);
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
            f.kind == 3 ? format(" flex=%s", f.f) : "", f.kind == 5 ? format(" lines=%s", f.lines) : "");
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
Round 2: the fuzzer's vertical-flow case, shrunk (seed 147): a vertical core box holding a box with a fixed
content-box height (its inline size) and a percentage top padding. The vertical box's inline size is an
intrinsic size, so the child's percentage padding counts as 0 there (cyclic); but the core loop read the
child's height as its last arrange had set it, padding included, so measuring again after the arrange
gave 41 where the arrange had sized the box at 40. The child itself still gets its padding and overflows.
*/
@("review.round2.vertical.pctPaddingIntrinsicInline") @safe
unittest
{
    auto up = new Ui;
    ref ui = *up;
    Lay l3;
    l3.h = Sizing.fixed(40);
    l3.padPctMask = Margin.T;
    l3.padPct = Pad(0, 6, 0, 0);
    l3.contentBox = true;
    Lay l2;
    l2.minW = Sizing.fixed(23);
    cast(void) ui.frame(Env(), ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(children:
            ui.box(layout: l2, env: EnvOverride(true, Env(vertical: true)), children:
                ui.box(layout: l3, children: ui.text(text: "f", wrap: Wrap.words))))));
    ui.layOut(40, 2000);
    assert(ui.rectOf(Node(2)).h == 40 && ui.rectOf(Node(3)).h == 41, format("%s %s", ui.rectOf(Node(2)), ui.rectOf(Node(3))));
    assert(ui.agreementViolations.length == 0, format("%s", ui.agreementViolations));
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

/**
Round 2: a `calc(P% + L)` gap (`grid-positioned-items-gaps-002#2`): the grid adds the percentage of its
content box and the length (css-values-4 §10.12; css-grid-2 §10.1 gutters). In a 400 px grid
`calc(10% + 25px)` is 65 px between columns; against a 100 px height `calc(10% + 5px)` is 15 between rows.
A `max-content` grid sizes itself with the percentage at 0 (25: 350 px wide), then lays its tracks out with
it resolved against that box (css-align-3 §8.1): 35 + 25 = 60.
*/
@("review.round2.gap.calcPercentPlusLength") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum kids = `<div></div><div></div><div></div><div></div>`;
    enum html = `<div style="display: grid; width: 400px; height: 100px; grid-template-columns: 100px 100px 100px; `
        ~ `grid-template-rows: 20px 20px; column-gap: calc(10% + 25px); row-gap: calc(10% + 5px);">` ~ kids ~ `</div>`;
    double[4][] want = [[0.0, 0, 400, 100], [0.0, 0, 100, 20], [165.0, 0, 100, 20], [330.0, 0, 100, 20], [0.0, 35, 100, 20]];
    auto ui = new Ui;
    auto r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
    enum fit = `<div style="display: grid; width: max-content; height: 20px; grid-template-columns: 100px 100px 100px; `
        ~ `column-gap: calc(10% + 25px);"><div></div><div></div><div></div></div>`;
    double[4][] wantFit = [[0.0, 0, 350, 20], [0.0, 0, 100, 20], [160.0, 0, 100, 20], [320.0, 0, 100, 20]];
    r = runFixture(fit, (const(FxD) d) => wantFit, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: a `calc(P% ± L)` track is the percentage of the grid's content box plus the length
(css-values-4 §10.12, css-grid-2 §7.2). Against a definite 200 px height `calc(25% + 10px)` is 60 and
`calc(50% - 20px)` 80. Against an indefinite height the whole sum is `auto` while the grid is sized (an
item 50 px tall makes it 50: css-grid-2 §7.2.1), and then resolves against that height: 50% of 50 + 10 =
35, which a stretched item fills (`grid-percentage-auto-rows-indefinite-height-003#4`).
*/
@("review.round2.track.calcPercentPlusLength") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum definite = `<div style="display: grid; width: 100px; height: 200px; `
        ~ `grid-template-rows: calc(25% + 10px) calc(50% - 20px);"><div></div><div></div></div>`;
    double[4][] want = [[0.0, 0, 100, 200], [0.0, 0, 100, 60], [0.0, 60, 100, 80]];
    auto ui = new Ui;
    auto r = runFixture(definite, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
    enum indefinite = `<div style="display: grid; width: 200px; grid-template-columns: 100px 100px; `
        ~ `grid-auto-rows: calc(50% + 10px);"><div style="height: 50px;"></div><div></div></div>`;
    double[4][] wantAuto = [[0.0, 0, 200, 50], [0.0, 0, 100, 50], [100.0, 0, 100, 35]];
    r = runFixture(indefinite, (const(FxD) d) => wantAuto, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: `ch` (`subgrid-own-column-gap-does-not-inflate-intrinsic-width`'s `max-width: 70ch`) is the
advance of "0" in the element's font (css-values-4 §6.1.1): 1 em in Ahem, 0.6021 em in `monospace`
(DejaVu Sans Mono) and 1303/2048 em in DejaVu Sans.
*/
@("review.round2.length.ch") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div style="display: grid; width: 200px; justify-items: start; grid-template-rows: 10px 10px 10px;">`
        ~ `<div style="font-family: Ahem; font-size: 20px; width: 3ch;"></div>`
        ~ `<div style="font-family: monospace; font-size: 10px; width: 10ch;"></div>`
        ~ `<div style="font-family: &quot;DejaVu Sans&quot;; font-size: 16px; width: 10ch;"></div></div>`;
    double[4][] want = [[0.0, 0, 200, 30], [0.0, 0, 60, 10], [0.0, 10, 60.21, 10], [0.0, 20, 101.8, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, false, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: `float` and `clear` on a grid item do nothing (css-grid-2 §3.1; `grid-float-002`): the items are
placed as if they were not set. On a block's child they would float, which the harness does not lay out:
that fixture is still skipped, naming `float`.
*/
@("review.round2.float.gridItemIgnoresFloat") @system
unittest
{
    import std.algorithm : canFind;
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div style="display: grid; width: 100px; grid-template-columns: 50px 50px;">`
        ~ `<div style="float: right; width: 50px; height: 50px;"></div>`
        ~ `<div style="float: left; clear: both; width: 50px; height: 50px;"></div></div>`;
    double[4][] want = [[0.0, 0, 100, 50], [0.0, 0, 50, 50], [50.0, 0, 50, 50]];
    auto ui = new Ui;
    auto r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
    enum block = `<div style="display: block; width: 100px;"><div style="float: left; width: 10px; height: 10px;"></div></div>`;
    r = runFixture(block, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.skip && r.why.canFind("float"), r.why);
}

/**
Round 2: a vertical viewport (`grid-row-axis-self-baseline-synthesized-005`): the block around the root is
an orthogonal flow in the page, so its inline size, the height, is its fit-content size there
(css-writing-modes-4 §7.3): the root's max-content inline size, 150 (its one column). The root inherits
the writing mode, so its columns run down and its rows across: 20 + 50 = 70 wide, from the left in
`vertical-lr` and from the right in `vertical-rl`. The viewport's own 100 px width is its block size.
*/
@("review.round2.vertical.viewport") @system
unittest
{
    import std.json : parseJSON;
    import css_fixtures : runOracleFixture, FxResult;
    foreach (wm; ["vertical-lr", "vertical-rl"])
    {
        const edges = wm == "vertical-lr" ? `[[0,0,70,150],[0,0,20,120],[20,0,70,50]]` : `[[0,0,70,150],[50,0,70,120],[0,0,50,50]]`;
        const fx = parseJSON(`{"name": "vertical-viewport", "status": "agreed", "exact": true, "base": "ua",
            "viewport": {"style": [["display", "block"], ["position", "relative"], ["width", "100px"], ["writing-mode", "` ~ wm ~ `"]]},
            "fixture": {"style": [["display", "grid"], ["grid-template-columns", "150px"]], "children": [
                {"style": [["width", "20px"], ["height", "120px"]]},
                {"style": [["width", "50px"], ["height", "50px"], ["grid-row-start", "2"]]}]},
            "expected": {"edges": ` ~ edges ~ `}}`);
        auto ui = new Ui;
        const r = runOracleFixture(fx, ui);
        assert(r.status == FxResult.Status.pass, wm ~ ":" ~ r.why);
    }
}

/**
Round 2: `box-sizing: content-box` with what resolves only at layout (css-box-4 §5.1, css-sizing-3 §3.1;
`grid-items-percentage-paddings-margins-writing-modes-001`, `grid-item-min-width-margin-box-001#10`):
a percentage padding (of the 200 px grid area's width) widens a fixed content box, `width: 0; padding: 10%`
being 40 × 40 and `10px × 5px` with `padding: 5% 10px` 30 × 25; a percentage `min-width` adds the padding
and border, `50%` with 10 px each side and a 5 px border being 125.
*/
@("review.round2.contentBox.percentages") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div style="display: grid; width: 200px; grid-template-columns: 200px; justify-items: start; align-items: start;">`
        ~ `<div style="box-sizing: content-box; width: 0px; height: 0px; padding: 10%;"></div>`
        ~ `<div style="box-sizing: content-box; width: 10px; height: 5px; padding: 5% 10px;"></div>`
        ~ `<div style="box-sizing: content-box; min-width: 50%; height: 10px; padding: 0 10px; border-left-width: 5px;"></div></div>`;
    double[4][] want = [[0.0, 0, 200, 75], [0.0, 0, 40, 40], [0.0, 40, 30, 25], [0.0, 65, 125, 10]];
    foreach (cache; [true, false])
    {
        auto ui = new Ui;
        ui.intrinsicCache = cache;
        const r = runFixture(html, (const(FxD) d) => want, true, ui);
        assert(r.status == FxResult.Status.pass, r.why);
        assert(ui.agreementViolations.length == 0);
    }
}

/**
Round 2: intrinsic keywords as min/max sizes (css-sizing-3 §3.2; `grid-item-min-width-margin-box-001`,
`flex-sizing-*-min-max-*-001`, `standalone-axis-size-007`). Ahem "XX XXX" at 10 px is 30 wide at
min-content and 60 at max-content; the grid area is 100 wide. `min-width: min-content` lifts a 10 px width
to 30 (two lines), `max-content` to 60; `max-width: fit-content` brings 150 down to min(60, max(30, 100)),
`min-content` to 30. In the block axis every keyword is the content height at the box's width:
`min-height: max-content` lifts 5 px to the two lines' 20, `max-height: min-content` brings 50 down to 10.
*/
@("review.round2.limits.intrinsicKeywords") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum item = `<div style="display: block; `;
    enum html = `<div style="display: grid; width: 200px; grid-template-columns: 100px; justify-items: start; `
        ~ `align-items: start; font-size: 10px; line-height: 1;">`
        ~ item ~ `width: 10px; min-width: min-content;">XX XXX</div>`
        ~ item ~ `width: 10px; min-width: max-content;">XX XXX</div>`
        ~ item ~ `width: 150px; max-width: fit-content;">XX XXX</div>`
        ~ item ~ `width: 150px; max-width: min-content;">XX XXX</div>`
        ~ item ~ `width: 30px; height: 5px; min-height: max-content;">XX XXX</div>`
        ~ item ~ `width: 60px; height: 50px; max-height: min-content;">XX XXX</div></div>`;
    double[4][] want = [[0.0, 0, 200, 90], [0.0, 0, 30, 20], [0.0, 20, 60, 10], [0.0, 30, 60, 10], [0.0, 40, 30, 20],
        [0.0, 60, 30, 20], [0.0, 80, 60, 10]];
    foreach (cache; [true, false])
    {
        auto ui = new Ui;
        ui.intrinsicCache = cache;
        const r = runFixture(html, (const(FxD) d) => want, true, ui);
        assert(r.status == FxResult.Status.pass, r.why);
        assert(ui.agreementViolations.length == 0, format("%s", ui.agreementViolations));
    }
}

/// Round 2: a line box of atoms (`lines.Lines`): empty `inline-block`s, separated by collapsible spaces,
/// wrap greedily; each sits on the baseline (its bottom margin edge, having no line of its own), so a
/// line holds the strut's 2 px descent below the atoms (Ahem 10 px, `line-height: 1`: 12 px lines).
@("review.round2.lines.atomsWrapOnTheBaseline") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum atom = `<div style="display: inline-block; width: 30px; height: 10px;"></div>`;
    enum html = `<div id="test-root" style="display: block; width: 100px; line-height: 1;">` ~ atom ~ " " ~ atom
        ~ " " ~ atom ~ " " ~ atom ~ `</div>`;
    double[4][] want = [[0, 0, 100, 24], [0, 0, 30, 10], [40, 0, 30, 10], [0, 12, 30, 10], [40, 12, 30, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/// Round 2: `<br>` ends a line; it has no inline size and the strut's content area, at the end of the
/// line's text (a space before it hangs).
@("review.round2.lines.brIsAForcedBreak") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div id="test-root" style="display: block; width: 100px; line-height: 1;">XX <br>X XXX<br></div>`;
    double[4][] want = [[0, 0, 100, 20], [20, 0, 0, 10], [50, 10, 0, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/// Round 2: `-webkit-line-clamp` (css-overflow-4 §4.1, its legacy `-webkit-box` form): the box's height
/// ends after its second line; the third is laid out below it (and clipped).
@("review.round2.lines.lineClamp") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div id="test-root" style="display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; `
        ~ `width: 100px; line-height: 1; overflow: hidden;">X<br>X<br>X</div>`;
    double[4][] want = [[0, 0, 100, 20], [10, 0, 0, 10], [10, 10, 0, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: on a `"ua"` page `font-size` is the `medium` keyword until an element sets it, and `medium` in
the `monospace` family is 13 px (every engine's default fixed size): `auto-track-sizing-001` sets
`font: 16px/1 monospace` on `html`, which the harvest leaves out as the default, so the browsers lay its
text out at 13 px. A lone run of such text is laid out with DejaVu Sans Mono's advance at that size
(0.6021 em, a layout unit per glyph: 7.828 px), and a set size is used as it is: five `0`s are 39.14 px
at 13 px and 60.23 px at 20 px.
*/
@("review.round2.font.monospaceMedium") @system
unittest
{
    import std.json : parseJSON;
    import css_fixtures : runOracleFixture, FxResult;
    enum fx = `{"name": "t", "status": "agreed", "base": "ua", "exact": true,
        "fixture": {"attrs": [["id", "test-root"]], "style": [["display", "grid"], ["width", "200px"],
            ["justify-items", "start"], ["font-family", "monospace"], ["line-height", "16px"]],
            "children": [{"children": ["00000"]}, {"style": [["font-size", "20px"]], "children": ["00000"]}]},
        "expected": {"edges": [[0, 0, 200, 32], [0, 0, 39, 16], [0, 16, 60, 32]]}}`;
    auto ui = new Ui;
    const r = runOracleFixture(parseJSON(fx), ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: a subgrid of its parent's rows sizes its own columns, and its items contribute to the parent's
rows at the widths those give them, even past the subgrid's content box (an `auto` column is at least its
item's min-content). Measured at the content box's 50 px, "XXXX X X" in 20 px Ahem breaks into three
lines; in its 80 px column it takes two, and the parent's row is 40 px, as the arrange lays it out
(`auto-track-sizing-001#2`, `#3`; the edge tracks of subgridded columns still lose the subgrid's insets).
*/
@("review.round2.subgrid.ownColumnsOverflowContentBox") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div style="display: grid; width: 200px; grid-template-columns: 50px; font-family: Ahem; font-size: 20px; line-height: 1;">`
        ~ `<div style="display: grid; grid-template-rows: subgrid;"><div>XXXX X X</div></div></div>`;
    double[4][] want = [[0.0, 0, 200, 40], [0.0, 0, 50, 40], [0.0, 0, 80, 40]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: a vertical grid aligns its items' baselines along its columns (`justify-self: baseline`, the
inline axis). An item in the grid's own vertical writing mode has no baseline across that axis, so it
synthesises one (css-align-3 §9.1); its dominant baseline is central (`text-orientation: mixed`), so it
is halfway across it, not at an edge. Beside a horizontal Ahem "X" (20 px, baseline 16 px down) a
10 px vertical box is 11 px down (`grid-justify-baseline-003`, `-004`).
*/
@("review.round2.baseline.justifyCentralSynthesised") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div style="display: grid; writing-mode: vertical-lr; width: 100px; grid-template-columns: 120px; `
        ~ `justify-items: baseline; align-content: start; align-items: start; font-family: Ahem; font-size: 20px; line-height: 1;">`
        ~ `<div style="writing-mode: horizontal-tb;">X</div><div style="width: 10px; height: 10px;"></div></div>`;
    double[4][] want = [[0.0, 0, 100, 120], [0.0, 0, 20, 20], [20.0, 11, 10, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: `-webkit-text-orientation` is `text-orientation`'s legacy alias (css-writing-modes-4 §5.1), so
`sideways` there keeps a vertical item's dominant baseline alphabetic: in vertical-lr its line-over side
is the right, and a 20 px Ahem line's baseline is 4 px from its left, not 10 (central). A box with no
baseline in that axis, below it in the same column, is shifted 4 px to match
(`grid-self-baseline-two-dimensional#11`, `#12`).
*/
@("review.round2.baseline.webkitTextOrientationSideways") @system
unittest
{
    import css_fixtures : runFixture, FxD, FxResult;
    enum html = `<div style="display: grid; width: 100px; grid-template-columns: 100px; justify-items: baseline; `
        ~ `-webkit-text-orientation: sideways; font-family: Ahem; font-size: 20px; line-height: 1;">`
        ~ `<div style="display: block; writing-mode: vertical-lr;">X<br>X</div><div style="width: 10px; height: 10px;"></div></div>`;
    double[4][] want = [[0.0, 0, 100, 30], [0.0, 0, 40, 20], [0.0, 20, 20, 0], [4.0, 20, 10, 10]];
    auto ui = new Ui;
    const r = runFixture(html, (const(FxD) d) => want, true, ui);
    assert(r.status == FxResult.Status.pass, r.why);
}

/**
Round 2: a layout reads what its host published (`LayoutCtx.fromHost`) after it has published to its own
participants. Those publications grow the store, which can move, so a slice into it dangled: a nested
subgrid (`subgrid-baseline-009`: subgrids of subgrids, both axes) read its host's tracks as garbage and
crashed. `fromHost` now copies the record into the call's scratch; `hostAxis` asserts it is well formed.
*/
@("review.round2.subgrid.hostDataSurvivesPublishing") @system
unittest
{
    import std.algorithm : canFind;
    import std.file : dirEntries, exists, readText, SpanMode;
    import std.json : JSONValue, parseJSON;
    import std.string : lineSplitter;
    import css_fixtures : fixtureDir, runOracleFixture;
    const dir = fixtureDir ~ "oracle/wpt-subgrid";
    assert(exists(dir), dir);
    size_t found;
    foreach (string f; dirEntries(dir, "shard-*.jsonl", SpanMode.shallow))
        foreach (line; readText(f).lineSplitter)
            if (line.canFind(`"name": "css-grid/subgrid/subgrid-baseline-009"`))
            {
                auto fx = parseJSON(line);
                fx["expected"] = JSONValue(["edges": JSONValue(cast(JSONValue[]) [])]); // (disputed: any golden)
                auto ui = new Ui;
                const r = runOracleFixture(fx, ui);
                assert(!r.why.canFind("crash"), r.why);
                found++;
            }
    assert(found == 1);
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
Round 3: fuzz seed 108181 (round 2's CSS fuzzer, width 40), shrunk. A fit-width column holding a box with
percentage margins. At close a percentage margin is indefinite (0), so the column's close-time height left
the 5 % bottom margin out, and the column, taken as stable at any width above its fit, answered that
height in layout, where the margin resolves against its width: content 4 in an inner height of 3.
*/
@("review.round2.fuzz.seed108181.percentMarginNotStable") @safe
unittest
{
    Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(borderBox: true), children:
            u.box(layout: Lay(pad: Pad(2, 0, 1, 2), borderBox: true, margin: Margin(0, 0, 3, 5, 0, Margin.L | Margin.T | Margin.B)),
                children: u.text(text: "bb dddd the ccc", wrap: Wrap.words))));
    foreach (w; [40, 160, 700])
    {
        auto ui = new Ui;
        const on = run(ui, w, b, true);
        assert(on.violations.length == 0, format("w %s: measure/arrange disagree:\n  %-(%s\n  %)", w, on.violations));
        auto ui2 = new Ui;
        const off = run(ui2, w, b, false);
        assert(on.layout == off.layout && on.draw == off.draw, format("w %s: cache on/off differ", w));
    }
}

/**
Round 3: fuzz seed 112304 (round 2's CSS fuzzer, width 40), shrunk: cache on ≠ off. A grid item (a row,
self-aligned) holding a vertical box over a box with a percentage right padding and a text.
*/
@("review.round2.fuzz.seed112304") @safe
unittest
{
    static immutable Track[1] cols = [autoTrack];
    Lay inner = Lay(borderBox: true, padPctMask: Margin.R, padPct: Pad(1, 7, 8, 3));
    const item = GridItem(GridLine.init, GridLine(0, "a"), GridLine(2, null, true), GridLine(2), GA.selfEnd, GA.center, false, true);
    Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(borderBox: true), custom: u.layout(Grid(cols: cols)), children:
            u.box(layout: Lay(dir: Dir.row, borderBox: true), item: u.itemData(item), children:
                u.box(layout: Lay(borderBox: true), env: EnvOverride(true, Env(vertical: true)), children:
                    u.box(layout: inner, children: u.text(text: "bb fox quick dddd", wrap: Wrap.words))))));
    foreach (w; [40, 160, 700])
    {
        auto ui = new Ui;
        const on = run(ui, w, b, true);
        assert(on.violations.length == 0, format("w %s: measure/arrange disagree:\n  %-(%s\n  %)", w, on.violations));
        auto ui2 = new Ui;
        const off = run(ui2, w, b, false);
        assert(on.layout == off.layout && on.draw == off.draw, format("w %s: cache on/off differ", w));
        const again = run(ui, w, b, true);
        assert(again.layout == on.layout, format("w %s: not deterministic", w));
    }
}

/**
Round 3: fuzz seed 117267 (round 2's CSS fuzzer, width 40), shrunk: a negative rectangle. A vertical line box
holding a horizontal atom with a percentage left padding: its text got a width of −1.
*/
@("review.round2.fuzz.seed117267.orthogonalAtomPadding") @safe
unittest
{
    static immutable Piece[8] ps = [Piece(Piece.Kind.word, true, false, 2, 0), Piece(Piece.Kind.word, true, false, 1, 0),
        Piece(Piece.Kind.atom, true, true, 0, 2), Piece(Piece.Kind.word, false, false, 4, 0), Piece(Piece.Kind.word, true, false, 1, 0),
        Piece(Piece.Kind.atom, true, true, 1, 2), Piece(Piece.Kind.atom, true, true, 2, 1), Piece(Piece.Kind.atom, false, true, 3, -1)];
    const lines = Lines(ps[], 2, 2, 2, 1, 5, 0);
    const pctL = Lay(borderBox: true, padPctMask: Margin.L, padPct: Pad(9, 7, 0, 7));
    Node delegate(ref Ui) @safe b = (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
        u.box(layout: Lay(borderBox: true), env: EnvOverride(true, Env(vertical: true)), children:
            u.box(layout: Lay(borderBox: true), custom: u.layout(lines), children:
                u.box(layout: pctL, env: EnvOverride(true, Env()), children: u.text(text: "q", wrap: Wrap.words)),
                u.box(layout: Lay(borderBox: true), children: u.text(text: "d", wrap: Wrap.words)),
                u.box(layout: Lay(borderBox: true), children: u.text(text: "b", wrap: Wrap.words)),
                u.box(layout: Lay(borderBox: true), children: u.text(text: "f", wrap: Wrap.words)))));
    foreach (w; [40, 160, 700])
    {
        auto ui = new Ui;
        const on = run(ui, w, b, true);
        assert(on.finite, format("w %s: a rectangle is negative or unbounded", w));
        assert(on.violations.length == 0, format("w %s: measure/arrange disagree:\n  %-(%s\n  %)", w, on.violations));
        auto ui2 = new Ui;
        const off = run(ui2, w, b, false);
        assert(on.layout == off.layout && on.draw == off.draw, format("w %s: cache on/off differ", w));
    }
}

/**
Round 3: the line-budget protocol. A block with `line-clamp: 3` holding a block holding five lines: the
clamp's lines run on through the nested block, so all three end at the third line — the clamp container
(asked its height under no budget), the middle block (asked under 3, and arranged under the 3 its parent
handed it) and the lines themselves (arranged in the height the middle block gave them); the lines after
the clamp are still laid out (they overflow).
*/
@("review.round2.lineBudget.nestedBlocks") @safe
unittest
{
    static immutable Piece[5] ps = [Piece(Piece.Kind.word, false, false, 1), Piece(Piece.Kind.word, true, false, 1),
        Piece(Piece.Kind.word, true, false, 1), Piece(Piece.Kind.word, true, false, 1), Piece(Piece.Kind.word, true, false, 1)];
    const lines = Lines(ps[], 10, 10, 8, 2);
    foreach (cache; [true, false])
    {
        auto up = new Ui;
        ref ui = *up;
        ui.intrinsicCache = cache;
        cast(void) ui.frame(Env(), ui.box(layout: Lay(w: Sizing.fixed(10)), custom: ui.layout(Block(false, 3)), children:
            ui.box(custom: ui.layout(Block()), children:
                ui.box(custom: ui.layout(lines)))));
        ui.layOut(100, 100);
        foreach (n; 0 .. 3)
            assert(ui.rectOf(Node(n)).h == 30, format("cache %s node %s: %s", cache, n, ui.rectOf(Node(n))));
        assert(ui.measuredHeight(Node(0), 10) == 30);
        // without the clamp, all five lines
        auto up2 = new Ui;
        ref ui2 = *up2;
        cast(void) ui2.frame(Env(), ui2.box(layout: Lay(w: Sizing.fixed(10)), custom: ui2.layout(Block()), children:
            ui2.box(custom: ui2.layout(Block()), children:
                ui2.box(custom: ui2.layout(lines)))));
        ui2.layOut(100, 100);
        assert(ui2.rectOf(Node(0)).h == 50 && ui2.rectOf(Node(2)).h == 50, format("%s", ui2.rectOf(Node(2))));
    }
}
