/**
UI-Q9 cost: one host frame (reset, build, layout, paint, commit) per use
case under A and under B, at a realistic size, in steady state (B settled).
*/
module q9_bench;

import bench_compat : benchCaseOld;
import std.format : format;

import sparkles.test_runner.attributes : benchCases;
import sparkles.test_runner.bench : benchCase, blackBox, Metric, Unit;

import uicore;
import q9_model;
import q9_a;
import q9_b;
import q9_tests : makeRows;

private __gshared const(void)*[] keepAlive;

private struct Case
{
    Ui ui;
    DrawList list;
    Node delegate(ref Ui) build;
    int w, h;
    ulong hash;
    size_t nodes, ops;
}

private void hostFrame(Case* c) @system
{
    c.ui.reset();
    c.ui.expectMsg!Q9Msg;
    cast(void) c.ui.frame(Env(), c.build(c.ui));
    c.ui.layOut(c.w, c.h);
    c.list.clear();
    c.ui.paint(c.list, 0);
    c.ui.commitStore();
}

private void register(string useCase, string option, Case* c) @system
{
    foreach (_; 0 .. 6) // settle B, warm A's retained state
        hostFrame(c);
    c.hash = c.ui.layoutHash;
    c.nodes = c.ui.nodeCount;
    c.ops = c.list.length;
    auto timed = () {
        hostFrame(c);
        return blackBox(c.ui.nodeCount);
    };
    auto check = (ref size_t n) {
        if (n != c.nodes || c.ui.layoutHash != c.hash)
            throw new Exception(format("%s/%s: not steady (%s vs %s nodes)", useCase, option, n, c.nodes));
    };
    keepAlive ~= [cast(const(void)*) c, timed.ptr, check.ptr];
    benchCaseOld(name: option, labels: ["group": "q9", "case": useCase, "nodes": format("%s", c.nodes)],
        timed: timed, after: check, metrics: [Metric(Unit("node"), c.nodes, Metric.Mode.rate)]);
}

private Case* mk(int w, int h, Node delegate(ref Ui) b) @system
{
    auto c = new Case;
    c.w = w;
    c.h = h;
    c.build = b;
    return c;
}

@("ui.q9") @benchCases @system
unittest
{
    auto items = new Item[30];
    foreach (i, ref it; items)
        it = Item(i + 1, format("tool%s", i));
    register("1 toolbar-30", "A", mk(120, 10, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.overflowToolbar(items: items))));
    register("1 toolbar-30", "B", mk(120, 10, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.overflowToolbarB(items: items))));

    auto labels = new string[200];
    foreach (i, ref l; labels)
        l = format("label number %s with a tail", i);
    register("2 tooltips-200", "A", mk(20, 400, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow),
        children: labels.toUi(ui).mapByIndex!(l => ui.truncLabel(text: l)))));
    register("2 tooltips-200", "B", mk(20, 400, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow),
        children: labels.toUi(ui).mapByIndex!(l => ui.truncLabelB(text: l)))));

    auto paras = new string[100];
    foreach (i, ref p; paras)
        p = format("%s %s", i, "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod "[0 .. 20 + i % 50]);
    register("3 showMore-100", "A", mk(30, 600, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(30), h: Sizing.grow),
        children: paras.toUi(ui).mapByIndex!(p => ui.clampedText(text: p, lines: 2)))));
    register("3 showMore-100", "B", mk(30, 600, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(30), h: Sizing.grow),
        children: paras.toUi(ui).mapByIndex!(p => ui.clampedTextB(text: p, lines: 2)))));

    register("4 panels-100", "A", mk(60, 600, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: paras.toUi(ui).mapByIndex!(p => ui.responsivePanel(title: "Title", body: p)))));
    register("4 panels-100", "B", mk(60, 600, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: paras.toUi(ui).mapByIndex!(p => ui.responsivePanelB(title: "Title", body: p)))));

    register("5 autoScroll-100", "A", mk(30, 40, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.autoScroll(children: paras.toUi(ui).mapByIndex!(p => ui.text(text: p))))));
    register("5 autoScroll-100", "B", mk(30, 40, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.autoScrollB(children: paras.toUi(ui).mapByIndex!(p => ui.text(text: p))))));

    const rows = makeRows(100_000);
    register("6 virtual-1e5", "A", mk(20, 50, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow),
        children: ui.virtualRows(rows: rows, surfaceH: 50))));
    register("6 virtual-1e5", "B", mk(20, 50, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow),
        children: ui.virtualRowsB(rows: rows))));

    auto secRows = new string[50];
    foreach (i, ref r; secRows)
        r = format("row %s", i);
    auto secs = new Section[20];
    foreach (i, ref s; secs)
        s = Section(format("S%s", i), secRows);
    register("9 sticky-20x50", "A", mk(30, 40, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.stickySections(sections: secs))));
    register("9 sticky-20x50", "B", mk(30, 40, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.stickySectionsB(sections: secs))));

    auto dn = new DNode[200];
    foreach (i, ref n; dn)
        n = DNode(i + 1, cast(int) (i % 20) * 10, cast(int) (i / 20) * 5, format("n%s", i));
    auto de = new DEdge[400];
    foreach (i, ref e; de)
        e = DEdge(i % 200 + 1, (i * 7 + 3) % 200 + 1);
    register("10 diagram-200n-400e", "A", mk(220, 60, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.diagram(nodes: dn, edges: de))));
    register("10 diagram-200n-400e", "B", mk(220, 60, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.diagramB(nodes: dn, edges: de))));

    auto fields = new Field[10];
    foreach (i, ref f; fields)
        f = Field(format("label %s%s", i, "xxxxxxxx"[0 .. i % 8]), format("value %s", i));
    const(Field[])[] groups = [fields, fields, fields];
    register("11 form-3x10", "A", mk(60, 60, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.formGroup(title: "group", fields: fields), ui.formGroup(title: "group", fields: fields),
        ui.formGroup(title: "group", fields: fields))));
    register("11 form-3x10", "B", mk(60, 60, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow),
        children: ui.formB(groups: groups))));

    auto cards = new ulong[100];
    foreach (i, ref k; cards)
        k = i + 1;
    register("13 cards-100", "A anim", mk(30, 120, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(30), h: Sizing.grow),
        children: cards.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: "card")))));
    register("13 cards-100", "no anim", mk(30, 120, (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(30), h: Sizing.grow),
        children: cards.toUi(ui).mapKeyed!(k => k, k => ui.box(layout: Lay(pad: Pad.xy(1, 0), w: Sizing.grow),
            bg: Slot.surface, sem: Sem(role: Role.button, merge: true), children: ui.text(text: "card"))))));
}
