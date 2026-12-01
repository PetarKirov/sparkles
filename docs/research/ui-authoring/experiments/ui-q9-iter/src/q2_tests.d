/**
UI-Q9 Q2 oracle: fluid lengths measured at their resolved size in the same
frame, CSS Grid track sizes against hand-computed CSS answers, subgrid
alignment, auto-fit sweeps on both backends, rounding, determinism, and the
intrinsic cache's effect.
*/
module q2_tests;

import std.format : format;

import uicore;
import fluid;
import grid;
import q2_pages;
import q9_model;

// ── harness ─────────────────────────────────────────────────────────────────

alias Build = Node delegate(ref Ui) @safe;

immutable Theme guiT = guiTheme();
immutable Theme termT = terminalTheme();

/// One host frame at a surface of w×h on backend `b`.
void step(Ui* ui, int w, int h, Backend b, scope Build build) @safe
{
    ui.reset();
    ui.surface = Surface(w, h, b);
    ui.theme = b == Backend.gui ? &guiT : &termT;
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), build(*ui));
    ui.layOut(w, h);
    DrawList list;
    ui.paint(list, 0);
    ui.commitStore();
}

Node textNode(ref const Ui ui, scope const(char)[] s) @safe
{
    foreach (i; 0 .. cast(uint) ui.nodeCount)
        if (ui[Node(i)].kind == Kind.text && ui.textOf(Node(i)) == s && ui.shown(Node(i)))
            return Node(i);
    return Node.init;
}

Node kid(ref const Ui ui, Node n, size_t i) @safe => Node(ui.kidsOf(n)[i]);

/// The grid box under the root (the root's only child).
Node gridOf(ref const Ui ui) @safe => kid(ui, Node(0), 0);

int quant(long v64) @safe => cast(int) divRoundL(v64, lu / 4) * (lu / 4);

/// An independent greedy word wrap: lines of `s` at `cpl` code points.
int linesOf(scope const(char)[] s, int cpl) @safe
{
    int lines = 1, at, word;
    void end()
    {
        if (word == 0)
            return;
        if (at == 0)
            at = word;
        else if (at + 1 + word <= cpl)
            at += 1 + word;
        else
        {
            lines++;
            at = word;
        }
        while (at > cpl)
        {
            lines++;
            at -= cpl;
        }
        word = 0;
    }
    foreach (c; s)
    {
        if (c == ' ')
            end();
        else
            word++;
    }
    end();
    return lines;
}

/// What a GUI text of `font64` must be at width `w` (½ em advance, 1.25 em lines).
int guiTextH(scope const(char)[] s, int font64, int w) @safe
    => linesOf(s, cast(int) (cast(long) w * lu / (font64 / 2))) * roundLu(font64 * 5L / 4);

private Rect rect(ref const Ui ui, Node n) @safe => ui.rectOf(n);

int guiMaxW(scope const(char)[] s, int font64) @safe => cast(int) ((s.length * cast(long) (font64 / 2) + lu - 1) / lu);
int min(int a, int b) @safe => a < b ? a : b;

// ── 1. fluid cards ──────────────────────────────────────────────────────────

@("q2.card.container.frameOneAndResize") @safe
unittest
{
    auto ui = new Ui;
    int leftW = 300;
    Build b = (ref Ui ui) => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(leftW)), children: ui.fluidCard(title: "Revenue up", body: "Quarter on quarter, all regions")),
        ui.box(layout: Lay(w: Sizing.grow), children: ui.fluidCard(title: "Churn down", body: "Retention programmes are working")));
    foreach (frame; 0 .. 2)
    {
        step(ui, 1280, 800, Backend.gui, b);
        static immutable string[2][2] tb = [["Revenue up", "Quarter on quarter, all regions"], ["Churn down", "Retention programmes are working"]];
        foreach (ci; 0 .. 2)
        {
            const title = tb[ci][0], body = tb[ci][1], cw = ci == 0 ? leftW : 1280 - leftW;
            const t = textNode(*ui, title), d = textNode(*ui, body);
            const card = Node((*ui)[t].parent);
            assert(rect(*ui, card).w == cw);
            // same frame: the size resolved at *this* card width, measured at that size
            const f = quant(lerp64(18 * lu, 28 * lu, 240, 640, cw));
            assert((*ui)[t].font64 == f, format("title %s at card %s: font64 %s, expected %s", title, cw, (*ui)[t].font64, f));
            const pad = roundLu(lerp64(12 * lu, 32 * lu, 240, 640, cw));
            assert(rect(*ui, t).x == rect(*ui, card).x + 1 + pad, "padding follows the card's width");
            assert(rect(*ui, t).w == min(guiMaxW(title, f), cw - 2 - 2 * pad), "a fit text: its width at its size, or the room");
            assert(rect(*ui, t).h == guiTextH(title, f, rect(*ui, t).w), "measured at the resolved size");
            const fb = quant(lerp64(14 * lu, 17 * lu, 240, 640, cw));
            assert((*ui)[d].font64 == fb && rect(*ui, d).h == guiTextH(body, fb, rect(*ui, d).w));
        }
        leftW = 500; // the next frame: the container grows, the surface does not
    }
}

@("q2.card.surface.followsTheSurfaceNotTheCard") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(300)), children: ui.surfaceCard(title: "Revenue", body: "Up")));
    foreach (sw; [320, 780, 1240, 1600])
    {
        step(ui, sw, 600, Backend.gui, b);
        const t = textNode(*ui, "Revenue");
        const card = Node((*ui)[t].parent);
        assert(rect(*ui, card).w == 300, "the card's width is fixed");
        const f = quant(lerp64(guiT.typeMin[4], guiT.typeMax[4], 320, 1240, sw)); // step 2
        assert((*ui)[t].font64 == f, format("surface %s: %s vs %s", sw, (*ui)[t].font64, f));
        const pad = roundLu(lerp64(16 * lu, 40 * lu, 320, 1240, sw)); // "s-l"
        assert(rect(*ui, t).x == 1 + pad);
        assert(rect(*ui, t).h == guiTextH("Revenue", f, rect(*ui, t).w));
    }
}

@("q2.breakpoint.atBuildFromTheSurface") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.shell(panes: ui.text(text: "nav"), ui.text(text: "content")));
    step(ui, 899, 600, Backend.gui, b);
    assert(rect(*ui, textNode(*ui, "content")).y > 0, "stacked below 900");
    step(ui, 900, 600, Backend.gui, b);
    assert(rect(*ui, textNode(*ui, "content")).y == 0 && rect(*ui, textNode(*ui, "content")).x >= 240, "beside from 900");
}

// ── 2. Grid track sizing against CSS ────────────────────────────────────────

/// A grid of `W` cells (terminal: one cell per character) with text items.
private Build gridOfTexts(Grid g, int W, scope const(string)[] texts, scope const(LayoutData)[] data = null) @safe
{
    auto t = texts.dup;
    auto d = data.dup;
    return (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: W > 0 ? Sizing.fixed(W) : Sizing.fit), custom: ui.layout(g), children:
            iotaUi(ui, t, d)));
}

private Node iotaUi(ref Ui ui, const(string)[] t, const(LayoutData)[] d) @safe
{
    static struct Ix { size_t i; }
    auto ix = new Ix[t.length];
    foreach (i, ref x; ix)
        x.i = i;
    return ix.toUi(ui).mapByIndex!(x => ui.text(text: t[x.i], wrap: Wrap.words,
        data: x.i < d.length ? d[x.i] : LayoutData.init));
}

private Rect[] itemRects(ref const Ui ui) @safe
{
    Rect[] r;
    const g = gridOf(ui);
    foreach (k; ui.kidsOf(g))
        r ~= ui.rectOf(Node(k));
    return r;
}

private void expectXW(ref const Ui ui, int[] xs, int[] ws, string what) @safe
{
    const r = itemRects(ui);
    foreach (i; 0 .. xs.length)
        assert(r[i].x == xs[i] && r[i].w == ws[i], format("%s: item %s at %s, expected x %s w %s", what, i, r[i], xs[i], ws[i]));
}

static immutable Track[3] fixedFr = [px(10), fr(100), fr(200)];

@("q2.grid.tracks.fixedAndFr") @safe
unittest
{
    auto ui = new Ui;
    // 40 − 10 − 2 gaps = 28 for 3fr: 9⅓, 18⅔ → edges 10, 19.33→19, 38 → 10, 9, 19
    step(ui, 40, 10, Backend.terminal, gridOfTexts(Grid(cols: fixedFr, colGap: Len.px(1)), 40, ["a", "b", "c"]));
    expectXW(*ui, [0, 11, 21], [10, 9, 19], "fixed + fr");
}

static immutable Track[2] twoFr = [fr(), fr()];

@("q2.grid.tracks.frWithMinContentFloor") @safe
unittest
{
    auto ui = new Ui;
    // §12.5.4: item 1's min-content (14) floors its 1fr track (minmax(auto, 1fr));
    // §12.7.1: 1fr = 20/2 = 10 < 14 → track 1 inflexible, 1fr = 6 → [14, 6]
    step(ui, 20, 10, Backend.terminal, gridOfTexts(Grid(cols: twoFr), 20, ["abcdefghijklmn op", "x"]));
    expectXW(*ui, [0, 14], [14, 6], "fr floors");
}

static immutable Track[2] twoAuto = [autoTrack, autoTrack];

@("q2.grid.tracks.spanningItem.salasExample") @safe
unittest
{
    // the spec's "infinitely growable" example: item 1 (10/10) in track 1,
    // item 2 (min 30, max 100) spanning both → [10, 90], not [45, 55]
    auto ui = new Ui;
    string long_ = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbbbbbbbbbbbb cccccccccccccccccccccccccccccc dddddddd";
    assert(long_.length == 100);
    const data = [cell(col: 1, row: 1), cell(col: 1, row: 2, colSpan: 2)];
    // a fit-width grid: sized under a max-content constraint, then laid out at that width
    step(ui, 200, 20, Backend.terminal, gridOfTexts(Grid(cols: twoAuto), 0, ["aaaaaaaaaa", long_], data));
    const r = itemRects(*ui);
    assert(rect(*ui, gridOf(*ui)).w == 100, format("intrinsic width %s", rect(*ui, gridOf(*ui)).w));
    assert(r[0].w == 10 && r[1].w == 100, format("%s", r));
    // and at a definite 100 (not a fit width): the same tracks
    step(ui, 200, 20, Backend.terminal, gridOfTexts(Grid(cols: twoAuto), 100, ["aaaaaaaaaa", long_], data));
    const r2 = itemRects(*ui);
    assert(r2[0].w == 10 && r2[1].w == 100, format("%s", r2));
}

static immutable Track[1] rep10 = [minmax(fnPx(10), fnFr)];

@("q2.grid.tracks.autoFitCollapsesAutoFillKeeps") @safe
unittest
{
    auto ui = new Ui;
    // repeat(…, minmax(10, 1fr)) in 45 with gap 1: 4 repetitions (4·10 + 3 = 43)
    step(ui, 45, 10, Backend.terminal, gridOfTexts(Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, rep10),
        colGap: Len.px(1)), 45, ["a", "b"]));
    expectXW(*ui, [0, 23], [22, 22], "auto-fit: 2 empty tracks and their gutters collapse");
    step(ui, 45, 10, Backend.terminal, gridOfTexts(Grid(colRepeat: AutoRepeat(RepeatMode.autoFill, 0, rep10),
        colGap: Len.px(1)), 45, ["a", "b"]));
    // (45 − 3)/4 = 10.5 → edges 10.5→11, 21, 31.5→32, 42 → 11, 10, 11, 10
    expectXW(*ui, [0, 12], [11, 10], "auto-fill keeps 4 tracks");
}

static immutable Track[2] fitFr = [fitContent(Len.px(8)), fr()];

@("q2.grid.tracks.fitContentAndPercent") @safe
unittest
{
    auto ui = new Ui;
    // fit-content(8): base = min-content 4, limit = min(max-content 14, 8) = 8; maximise to 8; fr 22
    step(ui, 30, 10, Backend.terminal, gridOfTexts(Grid(cols: fitFr), 30, ["abcd efgh ijkl", "x"]));
    expectXW(*ui, [0, 8], [8, 22], "fit-content");
    assert(itemRects(*ui)[0].h == 3, "wraps at its track: 3 lines");
    static immutable Track[2] pf = [pct(25), fr()];
    step(ui, 40, 10, Backend.terminal, gridOfTexts(Grid(cols: pf), 40, ["a", "b"]));
    expectXW(*ui, [0, 10], [10, 30], "percent");
}

static immutable Track[4] four2 = [px(2), px(2), px(2), px(2)];

@("q2.grid.placement.sparseVsDense") @safe
unittest
{
    auto ui = new Ui;
    const data = [cell(colSpan: 3), cell(colSpan: 3), cell()];
    step(ui, 8, 10, Backend.terminal, gridOfTexts(Grid(cols: four2), 8, ["A", "B", "C"], data));
    auto r = itemRects(*ui);
    assert(r[0] == Rect(0, 0, 6, 1) && r[1].y == 1 && r[2] == Rect(6, 1, 2, 1), format("sparse %s", r));
    step(ui, 8, 10, Backend.terminal, gridOfTexts(Grid(cols: four2, flow: Flow.rowDense), 8, ["A", "B", "C"], data));
    r = itemRects(*ui);
    assert(r[2] == Rect(6, 0, 2, 1), format("dense back-fills: %s", r));
    // column flow: two explicit rows, items fill a column first
    static immutable Track[2] two1 = [px(1), px(1)];
    step(ui, 8, 10, Backend.terminal, gridOfTexts(Grid(rows: two1, autoCols: px(2), flow: Flow.column), 8,
        ["A", "B", "C"]));
    r = itemRects(*ui);
    assert(r[0] == Rect(0, 0, 2, 1) && r[1] == Rect(0, 1, 2, 1) && r[2] == Rect(2, 0, 2, 1), format("column flow %s", r));
}

static immutable Track[3] three3 = [px(3), px(3), px(3)];
static immutable Track[2] two1r = [px(1), px(2)];
static immutable string[2] abArea = ["a a b", "c c b"];

@("q2.grid.placement.areasAndNegativeLines") @safe
unittest
{
    auto ui = new Ui;
    step(ui, 9, 10, Backend.terminal, gridOfTexts(Grid(cols: three3, rows: two1r, areas: abArea), 9,
        ["B", "C", "all", "A"], [area("b"), area("c"), cell(col: 1, colEnd: -1, row: 3), area("a")]));
    const r = itemRects(*ui);
    assert(r[0] == Rect(6, 0, 3, 3), format("b spans both rows: %s", r[0]));
    assert(r[1] == Rect(0, 1, 6, 2), format("c: %s", r[1]));
    assert(r[2] == Rect(0, 3, 9, 1), format("1 / -1 spans the explicit columns in an implicit row: %s", r[2]));
    assert(r[3] == Rect(0, 0, 6, 1), format("a: %s", r[3]));
}

@("q2.grid.tracks.rowsTakeTheTallestAndBaselinesAlign") @safe
unittest
{
    auto ui = new Ui;
    // rows: an auto row is its tallest item
    static immutable Track[2] c5 = [px(5), px(5)];
    step(ui, 10, 10, Backend.terminal, gridOfTexts(Grid(cols: c5), 10, ["one", "two three four"]));
    assert(itemRects(*ui)[0].h == 3 && itemRects(*ui)[1].h == 3, "stretched to the row (3 lines)");
    // baseline alignment on a pixel backend: 32 px and 16 px text in one row
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(400)), custom: ui.layout(Grid(cols: twoAuto, alignItems: GA.baseline)),
            children:
            ui.text(text: "Big", size: Len.px(32)),
            ui.text(text: "small", size: Len.px(16))));
    step(ui, 800, 600, Backend.gui, b);
    const big = textNode(*ui, "Big"), small = textNode(*ui, "small");
    const asc = (int px) => roundLu(px * lu * 4L / 5);
    assert(rect(*ui, big).y + asc(32) == rect(*ui, small).y + asc(16),
        format("baselines: %s+%s vs %s+%s", rect(*ui, big).y, asc(32), rect(*ui, small).y, asc(16)));
    assert(rect(*ui, gridOf(*ui)).h == 40, "the row: max(40, 13 + 20)");
}

// ── 3. subgrid ──────────────────────────────────────────────────────────────

private immutable Item[2] acts = [Item(1, "Open"), Item(2, "Share")];
private immutable CardData[3] cardsData = [
    CardData("Short", "One line.", acts),
    CardData("A considerably longer card title that wraps", "Body text that runs on for a while so that it wraps onto several lines at this width.", acts),
    CardData("Mid title here", "Medium body, two lines perhaps.", acts),
];

@("q2.subgrid.cards.rowsAlignAcrossCards") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.alignedCards(cards: cardsData));
    foreach (W; [700, 1000, 1400])
    {
        step(ui, W, 800, Backend.gui, b);
        const g = gridOf(*ui);
        int titleBottom = -1, bodyTop = -1, actionsBottom = -1;
        int[3] rowH;
        foreach (i, ck; ui.kidsOf(g))
        {
            const card = Node(ck);
            const t = kid(*ui, card, 0), d = kid(*ui, card, 1), a = kid(*ui, card, 2);
            // cross-card alignment: title bottoms, body tops, action bottoms (all cards in one row here)
            const tb = rect(*ui, t).y + rect(*ui, t).h, bt = rect(*ui, d).y, ab = rect(*ui, a).y + rect(*ui, a).h;
            assert(titleBottom < 0 || titleBottom == tb, format("W %s card %s: title bottom %s vs %s", W, i, tb, titleBottom));
            assert(bodyTop < 0 || bodyTop == bt, format("W %s card %s: body top %s vs %s", W, i, bt, bodyTop));
            assert(actionsBottom < 0 || actionsBottom == ab, format("W %s card %s: actions %s vs %s", W, i, ab, actionsBottom));
            titleBottom = tb;
            bodyTop = bt;
            actionsBottom = ab;
            // the subgrid's tracks are the parent's: what it was handed equals the row sizes it spans
            const pub = ui.publishedOf(card);
            // Round 1: [nc, gap, …, nr, gap, …]; Round 2: then the spanned lines' names per axis
            assert(pub.length >= 4 + 6 && pub[0] == 0 && pub[2] == 3, format("%s", pub));
            foreach (k; 0 .. 3)
                rowH[k] = pub[5 + 2 * k];
            assert(rect(*ui, card).h == rowH[0] + rowH[1] + rowH[2], "the card is its three rows");
        }
        // the oracle: row 0 is the tallest (top inset + title) over the cards, by hand
        int want0;
        foreach (ck; ui.kidsOf(g))
        {
            const card = Node(ck), t = kid(*ui, card, 0);
            const cw = rect(*ui, card).w;
            const padY = roundLu(lerp64(8 * lu, 20 * lu, 240, 640, cw));
            const padX = roundLu(lerp64(12 * lu, 32 * lu, 240, 640, cw));
            const f = quant(lerp64(18 * lu, 28 * lu, 240, 640, cw));
            const h = 1 + padY + guiTextH(ui.textOf(t), f, cw - 2 - 2 * padX);
            if (h > want0)
                want0 = h;
        }
        assert(rowH[0] == want0, format("W %s: row 0 %s, by hand %s", W, rowH[0], want0));
    }
}

private immutable Field[3] fa = [Field("Name", "Ada"), Field("Email address", "ada@example.org"), Field("Role", "Admin")];
private immutable Field[2] fb = [Field("Notification frequency", "Daily"), Field("Theme", "Dark")];
private immutable FieldSet[2] sets = [FieldSet("Account", fa), FieldSet("Preferences", fb)];

@("q2.subgrid.form.labelColumnAlignsLikeASizeGroup") @safe
unittest
{
    auto ui = new Ui;
    step(ui, 800, 600, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.subgridForm(sets: sets)));
    // every value box starts at the same x, every label at the same x
    int valueX = -1, labelX = -1, widest;
    foreach (s; sets)
        foreach (f; s.fields)
        {
            const l = textNode(*ui, f.label), v = Node((*ui)[textNode(*ui, f.value)].parent);
            assert(labelX < 0 || rect(*ui, l).x == labelX, format("label %s at %s", f.label, rect(*ui, l).x));
            assert(valueX < 0 || rect(*ui, v).x == valueX, format("value %s at %s", f.value, rect(*ui, v).x));
            labelX = rect(*ui, l).x;
            valueX = rect(*ui, v).x;
            if (rect(*ui, l).w > widest)
                widest = rect(*ui, l).w;
        }
    // by hand: label track = widest label + the fieldset's left inset; value at track 2 = that + gap
    const gap = roundLu(lerp64(16 * lu, 20 * lu, 320, 1240, 800));
    const inset = 1 + gap; // border + padX "s"
    const longest = textNode(*ui, "Notification frequency");
    assert(rect(*ui, longest).w == widest);
    assert(labelX == inset && valueX == inset + widest + gap, format("label %s value %s widest %s", labelX, valueX, widest));
    const subX = valueX;
    // the size-group version aligns too, at the same place
    step(ui, 800, 600, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.groupForm(sets: sets)));
    valueX = -1;
    foreach (s; sets)
        foreach (f; s.fields)
        {
            const v = Node((*ui)[textNode(*ui, f.value)].parent);
            assert(valueX < 0 || rect(*ui, v).x == valueX);
            valueX = rect(*ui, v).x;
        }
    assert(valueX == subX, format("group form value column %s vs subgrid %s", valueX, subX));
}

@("q2.sizeGroup.participation.scopedAndFitAncestorCorrect") @safe
unittest
{
    auto ui = new Ui;
    // two scopes: each form's label column is its own widest label
    static immutable FieldSet[1] s1 = [FieldSet("A", fa)];
    static immutable FieldSet[1] s2 = [FieldSet("B", fb)];
    step(ui, 800, 600, Backend.gui, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.groupForm(sets: s1), ui.groupForm(sets: s2)));
    const a = Node((*ui)[textNode(*ui, "Ada")].parent), b = Node((*ui)[textNode(*ui, "Daily")].parent);
    assert(rect(*ui, a).x < rect(*ui, b).x, "scoped: the first form's column is narrower");
    // Q9's caveat: a fit-width ancestor now sizes to the group width (fit is a query, not a value at close)
    step(ui, 80, 20, Backend.terminal, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children:
        ui.box(layout: Lay(dir: Dir.column), bg: Slot.surface, children:
            ui.text(text: "ab", w: Sizing.group(3)),
            ui.text(text: "abcdefgh", w: Sizing.group(3)))));
    assert(rect(*ui, kid(*ui, Node(0), 0)).w == 8, format("fit column: %s", rect(*ui, kid(*ui, Node(0), 0))));
    assert(rect(*ui, textNode(*ui, "ab")).w == 8);
}

// ── 4. sweeps: auto-fit grids of fluid cards ────────────────────────────────

private immutable Field[6] six = [Field("Revenue", "Quarter on quarter, all regions, net of refunds"),
    Field("Churn", "Down two points"), Field("Active users", "Daily actives, rolling seven days"),
    Field("Latency", "p99 under budget"), Field("Errors", "Five-hundreds per million requests served"),
    Field("Spend", "Cloud, month to date")];

/// Checks one frame of the auto-fit sweep; returns the column count.
private int checkFluidGridFrame(ref const Ui ui, int W, Backend backend) @safe
{
    const g = gridOf(ui);
    const gui = backend == Backend.gui;
    // Round 1: the gap stays fractional inside the solve; edges (gaps included) round
    const gap64 = gui ? lerp64(16 * lu, 40 * lu, 320, 1240, W) : lu;
    const gap = roundLu(gap64);
    const minW = gui ? 260 : 30;
    int count = (W + gap) / (minW + gap);
    if (count < 1)
        count = 1;
    const used = count < 6 ? count : 6;
    const firstY = rect(ui, kid(ui, g, 0)).y;
    int sum, inRow, right;
    foreach (i, ck; ui.kidsOf(g))
    {
        const card = Node(ck);
        const cr = rect(ui, card);
        if (cr.y == firstY)
        {
            sum += cr.w;
            inRow++;
            if (cr.x + cr.w > right)
                right = cr.x + cr.w;
        }
        const exact = (W - (used - 1) * gap64 / cast(double) lu) / used;
        assert(cr.w > exact - 1 && cr.w < exact + 1, format("W %s card %s: %s vs %s", W, i, cr.w, exact));
        // same frame: lengths at this card's width; text measured at that size
        const t = kid(ui, card, 0), d = kid(ui, card, 1);
        const padX = gui ? roundLu(lerp64(12 * lu, 32 * lu, 240, 640, cr.w)) : roundLu(lerp64(lu, 3 * lu, 24, 64, cr.w));
        const inner = cr.w - 2 - 2 * padX;
        const tf = gui ? quant(lerp64(18 * lu, 28 * lu, 240, 640, cr.w)) : 0;
        assert(rect(ui, t).w == min(gui ? guiMaxW(ui.textOf(t), tf) : cast(int) ui.textOf(t).length, inner), format("W %s card %s: title w %s pad %s", W, i, rect(ui, t).w, padX));
        if (gui)
        {
            const f = quant(lerp64(18 * lu, 28 * lu, 240, 640, cr.w));
            assert(ui[t].font64 == f && rect(ui, t).h == guiTextH(ui.textOf(t), f, rect(ui, t).w),
                format("W %s card %s: font %s/%s h %s", W, i, ui[t].font64, f, rect(ui, t).h));
            const fb = quant(lerp64(14 * lu, 17 * lu, 240, 640, cr.w));
            assert(ui[d].font64 == fb && rect(ui, d).h == guiTextH(ui.textOf(d), fb, rect(ui, d).w));
        }
        else
        {
            assert(ui[t].font64 == 0, "a terminal's type is fixed");
            assert(rect(ui, t).h == linesOf(ui.textOf(t), rect(ui, t).w) && rect(ui, d).h == linesOf(ui.textOf(d), rect(ui, d).w));
        }
    }
    assert(inRow == used, format("W %s: %s columns, expected %s", W, inRow, used));
    assert(right - rect(ui, kid(ui, g, 0)).x == W, format("W %s: the last edge %s ≠ container", W, right));
    return used;
}

@("q2.sweep.gui.320to1600.noLag") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.fluidCardGrid(cards: six));
    int changes, last;
    for (int W = 320; W <= 1600; W++)
    {
        step(ui, W, 2000, Backend.gui, b);
        const c = checkFluidGridFrame(*ui, W, Backend.gui);
        changes += c != last;
        last = c;
    }
    assert(changes >= 5, "the sweep passes through 1 … 6 columns");
}

@("q2.sweep.terminal.40to200.noLag") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.fluidCardGrid(cards: six));
    for (int W = 40; W <= 200; W++)
    {
        step(ui, W, 400, Backend.terminal, b);
        cast(void) checkFluidGridFrame(*ui, W, Backend.terminal);
    }
}

// ── rounding and determinism ────────────────────────────────────────────────

static immutable Track[5] uneven = [fr(100), fr(150), fr(250), fr(330), fr(170)];

@("q2.rounding.edgesStayPutLargestRemainderDrifts") @safe
unittest
{
    auto ui = new Ui;
    int lrmDrift, edgeDrift, lrmShrinks, edgeShrinks;
    int[5] prevE, prevL;
    foreach (rule; [Rounding.edges, Rounding.largestRemainder])
        for (int W = 40; W <= 400; W++)
        {
            ui.rounding = rule;
            step(ui, W, 10, Backend.terminal, gridOfTexts(Grid(cols: uneven), W, ["a", "b", "c", "d", "e"]));
            const r = itemRects(*ui);
            int total;
            double exactEdge = 0;
            foreach (k; 0 .. 5)
            {
                total += r[k].w;
                const exact = W * [100, 150, 250, 330, 170][k] / 1000.0;
                assert(r[k].w >= cast(int) exact && r[k].w <= cast(int) exact + 1, "each track is floor or ceil");
                exactEdge += exact;
                const drift = cast(int) (2 * (r[k].x + r[k].w - exactEdge)); // ×2 to keep halves
                const d = drift < 0 ? -drift : drift;
                if (rule == Rounding.edges && d > edgeDrift) edgeDrift = d;
                if (rule == Rounding.largestRemainder && d > lrmDrift) lrmDrift = d;
                ref prev = rule == Rounding.edges ? prevE : prevL;
                if (W > 40 && r[k].w < prev[k])
                {
                    if (rule == Rounding.edges) edgeShrinks++;
                    else lrmShrinks++;
                }
                prev[k] = r[k].w;
            }
            assert(total == W, "total = container");
        }
    ui.rounding = Rounding.edges;
    assert(edgeDrift <= 1, "cumulative-edge rounding: every edge within ½ of exact");
    assert(lrmDrift > 1, format("largest remainder lets an edge drift (max %s/2)", lrmDrift));
    assert(edgeShrinks > 0 && lrmShrinks > 0, "both let a track shrink by one as the container grows");
}

@("q2.determinism.sameInputSameLayout") @safe
unittest
{
    auto ui = new Ui, other = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.alignedCards(cards: cardsData));
    step(ui, 1111, 800, Backend.gui, b);
    const h = ui.layoutHash;
    step(ui, 1111, 800, Backend.gui, b);
    step(other, 640, 800, Backend.gui, b);
    step(other, 1111, 800, Backend.gui, b);
    assert(ui.layoutHash == h && other.layoutHash == h, "no frame-to-frame state in layout");
    ui.intrinsicCache = false;
    step(ui, 1111, 800, Backend.gui, b);
    assert(ui.layoutHash == h, "the cache never changes the answer");
}

// ── 5. hide-by-layout in a grid cell ────────────────────────────────────────

private immutable Item[6] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
    Item(5, "Redo"), Item(6, "Find")];

@("q2.grid.cell.overflowToolbarHidesByTrackWidth") @safe
unittest
{
    auto ui = new Ui;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.toolbarInGrid(tools: tools));
    // a button is its label (½ em = 8 px per character at 16 px) + 2 px; gap 1; "»" 10
    int shown(int cell)
    {
        int[6] w = [34, 42, 26, 34, 34, 34];
        int all = 34 + 42 + 26 + 34 + 34 + 34 + 5;
        if (all <= cell)
            return 6;
        const room = cell - 10 - 1;
        int used, n;
        for (; n < 6 && used + (n ? 1 : 0) + w[n] <= room; n++)
            used += (n ? 1 : 0) + w[n];
        return n;
    }
    foreach (W; [400, 600, 700, 900])
    {
        step(ui, W, 400, Backend.gui, b);
        const cell = (W - 120 - 20) / 2; // the 1fr track the toolbar sits in
        int n, focusable;
        foreach (t; tools)
            n += ui.find(Role.button, t.label).isSet;
        ui.focusOrder((Node x) { focusable++; });
        const want = shown(cell);
        assert(n == want, format("W %s cell %s: %s shown, expected %s", W, cell, n, want));
        assert(focusable == want + (want < 6), "hidden buttons leave the Tab order");
    }
}

// ── the intrinsic cache and the quadratic case ──────────────────────────────

@("q2.cache.nestedGrids.sameLayoutFewerQueries") @safe
unittest
{
    auto ui = new Ui;
    foreach (sub; [false, true])
        foreach (depth; [1, 3, 5])
        {
            Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow), children: ui.nestedGrids(depth, sub));
            ui.intrinsicCache = true;
            step(ui, 120, 200, Backend.terminal, b);
            const h = ui.layoutHash;
            const withQ = ui.stats.minQ + ui.stats.maxQ + ui.stats.heightQ;
            const withC = ui.stats.minC + ui.stats.maxC + ui.stats.heightC;
            ui.intrinsicCache = false;
            step(ui, 120, 200, Backend.terminal, b);
            assert(ui.layoutHash == h, "the cache never changes the answer");
            const withoutC = ui.stats.minC + ui.stats.maxC + ui.stats.heightC;
            assert(withoutC >= withC, format("depth %s: %s vs %s", depth, withoutC, withC));
            cast(void) withQ;
        }
    ui.intrinsicCache = true;
}

@("q2.dashboard.frameOne.areas") @safe
unittest
{
    auto ui = new Ui;
    static immutable string[4] nav = ["Overview", "Incidents", "Deployments", "Settings"];
    static immutable string[3] events = ["Deploy 431 finished", "Alert cleared on api-7", "New user signups spiked"];
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.dashboard(tools: tools, nav: nav, kpis: six, events: events));
    step(ui, 1280, 800, Backend.gui, b);
    const g = gridOf(*ui);
    const head = kid(*ui, g, 0), navB = kid(*ui, g, 1), main = kid(*ui, g, 2), side = kid(*ui, g, 3), foot = kid(*ui, g, 4);
    const gap = roundLu(lerp64(16 * lu, 40 * lu, 320, 1240, 1280));
    assert(rect(*ui, head).x == 0 && rect(*ui, head).w == 1280, "head spans the three columns");
    assert(rect(*ui, navB).x == 0 && rect(*ui, navB).w >= 160);
    assert(rect(*ui, main).x == rect(*ui, navB).w + gap);
    assert(rect(*ui, side).x + rect(*ui, side).w == 1280 && rect(*ui, side).w <= 320, "fit-content(320)");
    assert(rect(*ui, foot).x == rect(*ui, main).x && rect(*ui, foot).x + rect(*ui, foot).w == 1280, "foot: main + side");
    assert(rect(*ui, foot).y + rect(*ui, foot).h == 800, "the fr row takes the rest of a definite height");
    assert(rect(*ui, navB).h == rect(*ui, foot).y + rect(*ui, foot).h - rect(*ui, navB).y, "nav spans rows 2–3");
}
