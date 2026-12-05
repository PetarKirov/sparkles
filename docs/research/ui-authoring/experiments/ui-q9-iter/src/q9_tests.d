/**
UI-Q9 oracle: each use case under A (interaction state only; geometry
resolved after layout in the same frame) and under B (Clay-style lagged
`ui.last` reads), asserting frame one, a resize, and frames to settle.
*/
module q9_tests;

import std.format : format;
import std.sumtype : match;

import uicore;
import widgets_common : button, column, row;
import q9_model;
import q9_a;
import q9_b;

// ── harness ─────────────────────────────────────────────────────────────────

alias Build = Node delegate(ref Ui) @safe;

/// One host frame: build, lay out at w×h, paint (at `now` ms), commit.
private void step(Ui* ui, ref DrawList list, int w, int h, scope Build build, int now = 0) @safe
{
    ui.reset();
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), build(*ui));
    ui.layOut(w, h);
    list.clear();
    ui.paint(list, now);
    ui.commitStore();
}

/// B's "settle": re-run the frame while a `last` read changed; the number
/// of passes it took (`cap` when it never settled).
private int settle(Ui* ui, ref DrawList list, int w, int h, scope Build build, int cap = 8) @safe
{
    foreach (i; 0 .. cap)
    {
        step(ui, list, w, h, build);
        if (ui.readsSettled)
            return i + 1;
    }
    return cap;
}

private enum ulong rootId = Ui.childId(0, 0);

private bool shownWith(ref const Ui ui, Role role, string label) @safe => ui.find(role, label).isSet;

/// The first shown text node with exactly `s`.
private Node textNode(ref const Ui ui, scope const(char)[] s) @safe
{
    foreach (i; 0 .. cast(uint) ui.nodeCount)
        if (ui[Node(i)].kind == Kind.text && ui.textOf(Node(i)) == s && ui.shown(Node(i)))
            return Node(i);
    return Node.init;
}

private Node nodeById(ref const Ui ui, ulong id) @safe
{
    foreach (i; 0 .. cast(uint) ui.nodeCount)
        if (ui[Node(i)].id == id)
            return Node(i);
    return Node.init;
}

private void assertRect(ref const Ui ui, Node n, Rect want, string what) @safe
{
    assert(n.isSet, what ~ ": not found");
    assert(ui.rectOf(n) == want, format("%s: got %s, expected %s", what, ui.rectOf(n), want));
}

// ── 1. overflow toolbar ─────────────────────────────────────────────────────

private immutable Item[] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
    Item(5, "Redo"), Item(6, "Find")];
// widths: 6 7 5 6 6 6, gaps 1, all = 41; "»" = 3

private bool[6] buttonsShown(ref const Ui ui) @safe
{
    bool[6] r;
    foreach (i, t; tools)
        r[i] = shownWith(ui, Role.button, t.label);
    return r;
}

private bool[6] menuShown(ref const Ui ui) @safe
{
    bool[6] r;
    foreach (i, t; tools)
        r[i] = shownWith(ui, Role.menuItem, t.label);
    return r;
}

@("q9.A.1.toolbar.frameOneAndResize") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.overflowToolbar(items: tools));
    step(ui, list, 30, 10, b);
    // frame one: room 30 − 3 − 1 = 26 holds Copy, Paste, Cut (6+1+7+1+5 = 20; +1+6 = 27)
    assert(buttonsShown(*ui) == [true, true, true, false, false, false]);
    int focusable;
    ui.focusOrder((Node n) { focusable++; });
    assert(focusable == 4, "hidden buttons leave the Tab order: Copy, Paste, Cut, »");
    // Round 3: "»" follows the last item shown (it sat at the row's end, 27): Cut ends at 20, a gap, then »
    assert(ui.pressTarget(25, 0) == Node.init, "nothing answers where Undo would be, past »");
    const more = ui.find(Role.button, "»");
    assertRect(*ui, more, Rect(21, 0, 3, 1), "»");
    // open the menu (the host writes interaction state): exactly the hidden items
    const moreId = (*ui)[more].id;
    ui.store.put(moreId).open = true;
    step(ui, list, 30, 10, b);
    assert(menuShown(*ui) == [false, false, false, true, true, true]);
    const undo = ui.find(Role.menuItem, "Undo");
    assertRect(*ui, undo, Rect(18, 1, 6, 1), "menu Undo, under » and right-aligned");
    const findId = (*ui)[ui.find(Role.menuItem, "Find")].id;
    // resize: Undo now fits; the same frame's menu drops it
    step(ui, list, 36, 10, b);
    assert(buttonsShown(*ui) == [true, true, true, true, false, false]);
    assert(menuShown(*ui) == [false, false, false, false, true, true]);
    assert((*ui)[ui.find(Role.menuItem, "Find")].id == findId, "a menu row keeps its identity");
    // everything fits: no », no menu
    step(ui, list, 45, 10, b);
    assert(buttonsShown(*ui) == [true, true, true, true, true, true]);
    assert(!ui.find(Role.button, "»").isSet && menuShown(*ui) == [false, false, false, false, false, false]);
    // the press of a menu row reaches the app (dispatch against this painted frame);
    // Round 1: the "»" hiding at 45 closed the menu, so the host opens it again
    ui.store.put(moreId).open = true;
    step(ui, list, 30, 10, b);
    ulong got;
    const r = ui.rectOf(ui.find(Role.menuItem, "Redo"));
    ui.dispatch!Q9Msg(ui.pressTarget(r.x, r.y), (Q9Msg m) { m.match!((PressItem p) { got = p.key; }, (_) {}); });
    assert(got == 5);
}

@("q9.B.1.toolbar.lagsAndSettles") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.overflowToolbarB(items: tools));
    step(ui, list, 30, 10, b);
    assert(buttonsShown(*ui) == [true, true, true, true, true, true], "frame one: no width yet, all built");
    assert(!ui.readsSettled);
    step(ui, list, 30, 10, b);
    assert(buttonsShown(*ui) == [true, true, true, false, false, false], "frame two");
    step(ui, list, 36, 10, b);
    assert(buttonsShown(*ui) == [true, true, true, false, false, false], "resize: one frame late");
    step(ui, list, 36, 10, b);
    assert(buttonsShown(*ui)[3]);
    auto fresh = new Ui;
    assert(settle(fresh, list, 30, 10, b) == 2);
    assert(settle(fresh, list, 45, 10, b) == 2);
}

// ── 2. tooltip only when truncated ─────────────────────────────────────────

private enum longLabel = "a rather long label"; // 19 cells

@("q9.A.2.tooltip.onlyWhenTruncated") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int w = 12;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(w), h: Sizing.grow), children:
        ui.truncLabel(text: longLabel));
    // the pointer already rests on the label in the frame it first appears
    ui.store.put(Ui.childId(rootId, 0)).hover = true;
    step(ui, list, 40, 10, b);
    const t = ui.find(Role.tooltip, longLabel);
    assertRect(*ui, t, Rect(0, 1, 21, 1), "tooltip, frame one");
    const label = textNode(*ui, longLabel);
    assert((*ui)[label].truncated);
    bool ellipsis;
    foreach (op; list.ops[])
        ellipsis = ellipsis || (op.node == label.index && op.ellipsis);
    assert(ellipsis, "the cut label paints an ellipsis");
    w = 30; // wide enough: the same frame has no tooltip
    step(ui, list, 40, 10, b);
    assert(!ui.find(Role.tooltip, longLabel).isSet);
}

@("q9.B.2.tooltip.lags") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int w = 12;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(w), h: Sizing.grow), children:
        ui.truncLabelB(text: longLabel));
    ui.store.put(Ui.childId(rootId, 0)).hover = true;
    step(ui, list, 40, 10, b);
    assert(!ui.find(Role.tooltip, longLabel).isSet, "frame one: truncation unknown");
    step(ui, list, 40, 10, b);
    assert(ui.find(Role.tooltip, longLabel).isSet);
    w = 30;
    step(ui, list, 40, 10, b);
    assert(ui.find(Role.tooltip, longLabel).isSet, "resize: a stale tooltip for one frame");
    step(ui, list, 40, 10, b);
    assert(!ui.find(Role.tooltip, longLabel).isSet);
}

// ── 3. "Show more" ─────────────────────────────────────────────────────────

private enum para = "0123456789012345678901234567890123456789"; // 40 cells

@("q9.A.3.showMore.frameOne") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int w = 10;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(w), h: Sizing.grow), children:
        ui.clampedText(text: para, lines: 3));
    step(ui, list, 40, 20, b);
    assertRect(*ui, textNode(*ui, para), Rect(0, 0, 10, 3), "clamped to 3 of 4 lines");
    assertRect(*ui, ui.find(Role.button, "Show more"), Rect(0, 3, 11, 1), "Show more");
    w = 20; // two lines: no button, same frame
    step(ui, list, 40, 20, b);
    assertRect(*ui, textNode(*ui, para), Rect(0, 0, 20, 2), "two lines");
    assert(!ui.find(Role.button, "Show more").isSet);
    w = 10;
    ui.store.put(Ui.childId(rootId, 0)).open = true; // expanded (interaction state)
    step(ui, list, 40, 20, b);
    assertRect(*ui, textNode(*ui, para), Rect(0, 0, 10, 4), "expanded");
    assert(ui.find(Role.button, "Show less").isSet);
}

@("q9.B.3.showMore.lags") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int w = 10;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(w), h: Sizing.grow), children:
        ui.clampedTextB(text: para, lines: 3));
    step(ui, list, 40, 20, b);
    assert(ui.rectOf(textNode(*ui, para)).h == 4 && !ui.find(Role.button, "Show more").isSet, "frame one");
    step(ui, list, 40, 20, b);
    assert(ui.rectOf(textNode(*ui, para)).h == 3 && ui.find(Role.button, "Show more").isSet, "frame two");
    w = 20;
    step(ui, list, 40, 20, b);
    assert(ui.find(Role.button, "Show more").isSet, "resize: stale button");
    step(ui, list, 40, 20, b);
    assert(!ui.find(Role.button, "Show more").isSet);
}

// ── 4. container query ──────────────────────────────────────────────────────

private enum body = "body text";

@("q9.A.4.containerQuery.parentWidthNotWindow") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int side = 20;
    Build b = (ref Ui ui) => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, h: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(side))),
        ui.box(layout: Lay(w: Sizing.grow), children: ui.responsivePanel(title: "Title", body: body)));
    step(ui, list, 60, 20, b);
    assertRect(*ui, textNode(*ui, body), Rect(38, 0, 9, 1), "full at 40: body beside the title");
    side = 25; // the window is unchanged; the panel's parent narrows to 35
    step(ui, list, 60, 20, b);
    assertRect(*ui, textNode(*ui, body), Rect(25, 1, 9, 1), "compact at 35: body under the title");
}

@("q9.B.4.containerQuery.lags") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int side = 20;
    Build b = (ref Ui ui) => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, h: Sizing.grow), children:
        ui.box(layout: Lay(w: Sizing.fixed(side))),
        ui.box(layout: Lay(w: Sizing.grow), children: ui.responsivePanelB(title: "Title", body: body)));
    step(ui, list, 60, 20, b);
    assert(ui.rectOf(textNode(*ui, body)).y == 1, "frame one: compact (width unknown)");
    step(ui, list, 60, 20, b);
    assert(ui.rectOf(textNode(*ui, body)) == Rect(38, 0, 9, 1));
    side = 25;
    step(ui, list, 60, 20, b);
    assert(ui.rectOf(textNode(*ui, body)).y == 0, "resize: still full for one frame");
    auto fresh = new Ui;
    assert(settle(fresh, list, 60, 20, b) == 2);
}

// ── 5. scrollbar only when content overflows ───────────────────────────────

private enum p30 = "012345678901234567890123456789";

private bool barShown(ref const Ui ui) @safe
{
    foreach (i; 0 .. cast(uint) ui.nodeCount)
        if (ui[Node(i)].slot == Slot.thumb && ui[Node(i)].paintBg && ui.shown(Node(i)) && ui.rectOf(Node(i)).h > 0)
            return true;
    return false;
}

@("q9.A.5.scrollbar.text.frameOne") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(5)), children:
        ui.autoScroll(children: ui.text(text: p30), ui.text(text: p30), ui.text(text: p30)));
    step(ui, list, 40, 20, b);
    assert(barShown(*ui));
    assert(ui.rectOf(textNode(*ui, p30)).w == 19, "content narrowed by the bar on frame one");
}

@("q9.A.5.scrollbar.aspect.terminates") @safe
unittest
{
    // 16:9 content: at 80 wide it is 45 tall (> 44: overflow); with the bar,
    // 79 wide, it is 44 (fits). A decides at the full width: the bar stays.
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(80), h: Sizing.fixed(44)), children:
        ui.autoScroll(children: ui.aspectBox()));
    foreach (f; 0 .. 6)
    {
        step(ui, list, 100, 50, b);
        assert(barShown(*ui), format("frame %s", f));
    }
}

@("q9.B.5.scrollbar.aspect.oscillates") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(80), h: Sizing.fixed(44)), children:
        ui.autoScrollB(children: ui.aspectBox()));
    bool[6] bars;
    foreach (f; 0 .. 6)
    {
        step(ui, list, 100, 50, b);
        bars[f] = barShown(*ui);
    }
    assert(bars == [false, true, false, true, false, true], format("%s", bars));
    auto fresh = new Ui;
    assert(settle(fresh, list, 100, 50, b) == 8, "settling never converges: the cap ends it");
    // text content (narrower = taller) converges in two
    Build t = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(5)), children:
        ui.autoScrollB(children: ui.text(text: p30), ui.text(text: p30), ui.text(text: p30)));
    auto ui2 = new Ui;
    assert(settle(ui2, list, 40, 20, t) == 2);
}

// ── 6–8. virtual list ──────────────────────────────────────────────────────

/// 10⁵ rows of 10–39 cells: 1–3 lines at 19 wide (the list is 20, bar 1).
VRow[] makeRows(int n, ulong keyBase = 1) @safe
{
    auto rs = new VRow[n];
    foreach (i, ref r; rs)
    {
        const len = 10 + cast(int) (i * 7) % 30;
        char[] t = new char[len];
        t[] = 'x';
        const head = format("r%d ", i);
        t[0 .. head.length] = head;
        r = VRow(keyBase + i, t.idup);
    }
    return rs;
}

/// A row's height at 19 wide (`makeRows`).
private int rowLines(int i) @safe => (10 + (i * 7) % 30 + 18) / 19;

/// The list's shown rows, in order: (top, bottom) relative to the list.
private int[2][] rowSpans(ref const Ui ui, Node listN) @safe
{
    int[2][] spans;
    foreach (c; ui.kidsOf(listN))
        if (ui[Node(c)].role == Role.listItem && ui.shown(Node(c)))
            spans ~= [ui.rectOf(Node(c)).y - ui.rectOf(listN).y, ui.rectOf(Node(c)).y + ui.rectOf(Node(c)).h - ui.rectOf(listN).y];
    return spans;
}

/// Whether the shown rows tile `[0, h)` without a gap.
private bool covers(const(int[2])[] spans, int h) @safe
{
    if (spans.length == 0 || spans[0][0] > 0)
        return false;
    foreach (i; 1 .. spans.length)
        if (spans[i][0] != spans[i - 1][1])
            return false;
    return spans[$ - 1][1] >= h;
}

@("q9.A.6.virtual.frameOneAndResize") @safe
unittest
{
    const rows = makeRows(100_000);
    auto ui = new Ui;
    DrawList list;
    int h = 40;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.virtualRows(rows: rows, surfaceH: h));
    step(ui, list, 20, h, b);
    const listN = nodeById(*ui, Ui.childId(rootId, 0));
    assert(covers(rowSpans(*ui, listN), 40), format("frame one: %s", rowSpans(*ui, listN)));
    assert(ui.nodeCount < 100, "only a window is built");
    h = 120;
    step(ui, list, 20, h, b);
    assert(covers(rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0))), 120), "resize: covered the same frame");
    // the host's wheel, against the last painted frame's measurements
    wheel(*ui, Ui.childId(rootId, 0), 7);
    h = 40;
    step(ui, list, 20, h, b);
    const sp = rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0)));
    assert(covers(sp, 40) && sp[0][0] <= 0);
}

@("q9.B.6.virtual.resizeGap") @safe
unittest
{
    const rows = makeRows(100_000);
    auto ui = new Ui;
    DrawList list;
    int h = 40;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.virtualRowsB(rows: rows));
    // cold: frame one guesses (fallback viewport, estimated heights), frame
    // two still estimates the rows it newly reached; count until covered
    int frames = 1;
    for (step(ui, list, 20, h, b); !covers(rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0))), 40); frames++)
        step(ui, list, 20, h, b);
    assert(frames == 3, format("cold: covered after %s frames", frames));
    h = 120;
    step(ui, list, 20, h, b);
    assert(!covers(rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0))), 120), "resize: a gap at the bottom");
    frames = 1;
    for (; !covers(rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0))), 120); frames++)
        step(ui, list, 20, h, b);
    assert(frames == 4, format("resize: covered after %s frames", frames));
}

/// The selected row's (top, bottom) relative to the list.
private int[2] selSpan(ref const Ui ui, string text) @safe
{
    const t = textNode(ui, text);
    const listTop = ui.rectOf(nodeById(ui, Ui.childId(rootId, 0))).y;
    return [ui.rectOf(t).y - listTop, ui.rectOf(t).y + ui.rectOf(t).h - listTop];
}

@("q9.A.7.virtual.revealBelowViewport") @safe
unittest
{
    const rows = makeRows(1000);
    auto ui = new Ui;
    DrawList list;
    ulong sel;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.virtualRows(rows: rows, surfaceH: 10, selected: sel));
    step(ui, list, 20, 10, b);
    // keyboard down past the viewport: the first row not wholly visible, plus one
    const spans = rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0)));
    const next = cast(int) spans.length + (spans[$ - 1][1] > 10 ? 0 : 1);
    sel = rows[next].key;
    step(ui, list, 20, 10, b);
    assert(selSpan(*ui, rows[next].text)[1] == 10, format("in view, at the bottom, this frame: %s", selSpan(*ui, rows[next].text)));
    step(ui, list, 20, 10, b);
    assert(selSpan(*ui, rows[next].text)[1] == 10, "and it stays (the anchor was committed)");
    // a jump far below (End): built and shown the same frame
    sel = rows[900].key;
    step(ui, list, 20, 10, b);
    assert(selSpan(*ui, rows[900].text)[1] == 10);
}

@("q9.B.7.virtual.revealFromLaggedHeights") @safe
unittest
{
    const rows = makeRows(1000);
    auto ui = new Ui;
    DrawList list;
    ulong sel;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.virtualRowsB(rows: rows, reveal: sel, estimate: 1));
    step(ui, list, 20, 10, b);
    step(ui, list, 20, 10, b);
    const spans = rowSpans(*ui, nodeById(*ui, Ui.childId(rootId, 0)));
    // keyboard down onto the first row not yet measured (taller than the estimate, 1)
    const idx = (*ui).peekIndex(Ui.childId(rootId, 0));
    int next = cast(int) spans.length;
    while (idx.isKnown(next) || rowLines(next) == 1)
        next++;
    sel = rows[next].key;
    step(ui, list, 20, 10, b);
    const first = selSpan(*ui, rows[next].text);
    int frames = 1;
    while (selSpan(*ui, rows[next].text)[1] != 10 && frames < 8)
    {
        step(ui, list, 20, 10, b);
        frames++;
    }
    assert(first[1] != 10, format("the change frame used estimated heights: %s", first));
    assert(frames == 2, format("settled after %s frames", frames));
}

@("q9.A.8.virtual.anchorSurvivesInsertAbove") @safe
unittest
{
    auto rows = makeRows(1000);
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.virtualRows(rows: rows, surfaceH: 10));
    // scrolled to row 50, one cell into it (what the wheel leaves behind)
    ref s = ui.store.put(Ui.childId(rootId, 0));
    s.anchorKey = hashOf(rows[50].key);
    s.anchorIdx = 50;
    s.anchorOff = 1;
    step(ui, list, 20, 10, b);
    assert(selSpan(*ui, rows[50].text)[0] == -1);
    rows = makeRows(5, 1_000_000) ~ rows; // five rows inserted above
    step(ui, list, 20, 10, b);
    assert(selSpan(*ui, rows[55].text)[0] == -1, "the anchored row did not move");
}

@("q9.B.8.virtual.insertAboveJumps") @safe
unittest
{
    auto rows = makeRows(1000);
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children:
        ui.virtualRowsB(rows: rows, reveal: rows[50].key));
    foreach (_; 0 .. 4)
        step(ui, list, 20, 10, b);
    const before = selSpan(*ui, rows[50].text);
    rows = makeRows(5, 1_000_000) ~ rows;
    b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.grow), children: ui.virtualRowsB(rows: rows));
    step(ui, list, 20, 10, b);
    const t = textNode(*ui, rows[55].text);
    assert(!t.isSet || selSpan(*ui, rows[55].text) != before, "pixel offset kept: the content jumped");
}

// ── 9. sticky headers ───────────────────────────────────────────────────────

private immutable string[] six = ["a", "b", "c", "d", "e", "f"];
private immutable Section[] sections = [Section("S0", six), Section("S1", six), Section("S2", six),
    Section("S3", six), Section("S4", six)]; // 7 rows each: header + 6

/// The title painted last on the list's top row (what the user sees there).
private string topTitle(ref const Ui ui, ref const DrawList list) @safe
{
    string t;
    foreach (op; list.ops[])
        if (op.kind == OpKind.text && op.y == 0 && op.node != uint.max && ui.textOf(Node(op.node)).length == 2)
            t = ui.textOf(Node(op.node)).idup;
    return t;
}

@("q9.A.9.sticky.sameFrame") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(8)), children:
        ui.stickySections(sections: sections));
    ui.store.put(Ui.childId(rootId, 0)).scrollY = 2;
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) == "S0");
    ui.store.put(Ui.childId(rootId, 0)).scrollY = 9; // S1's header (at 7) is above the top
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) == "S1", "stuck in the scroll's own frame");
    assert(ui.rectOf(textNode(*ui, "S2")).y == 5);
    ui.store.put(Ui.childId(rootId, 0)).scrollY = 14; // S2 reaches the top: S1 is pushed off
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) == "S2");
}

@("q9.B.9.sticky.lags") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.fixed(20), h: Sizing.fixed(8)), children:
        ui.stickySectionsB(sections: sections));
    ui.store.put(Ui.childId(rootId, 0)).scrollY = 2;
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) != "S0", "frame one: no rects, nothing stuck");
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) == "S0");
    ui.store.put(Ui.childId(rootId, 0)).scrollY = 9;
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) == "S0", "the scroll frame shows the previous section's header");
    step(ui, list, 20, 8, b);
    assert(topTitle(*ui, list) == "S1");
}

// ── 10. diagram edges, drag-reorder ────────────────────────────────────────

private int[4] edgeLine(ref const DrawList list) @safe
{
    foreach (op; list.ops[])
        if (op.kind == OpKind.line)
            return [op.x, op.y, op.w, op.h];
    return [0, 0, 0, 0];
}

@("q9.A.10.diagram.edgesFromFinalRects") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    DNode[] nodes = [DNode(1, 0, 0, "A"), DNode(2, 10, 4, "B")];
    const edges = [DEdge(1, 2)];
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.diagram(nodes: nodes, edges: edges));
    step(ui, list, 40, 20, b);
    assert(edgeLine(list) == [5, 1, 9, 5], format("%s", edgeLine(list))); // A is 5×3 at 0,0
    nodes[0].label = "Alpha"; // wider: the same frame's edge starts at its new right edge
    nodes[1].x = 14;          // dragged
    step(ui, list, 40, 20, b);
    assert(edgeLine(list) == [9, 1, 13, 5], format("%s", edgeLine(list)));
}

@("q9.B.10.diagram.edgesLag") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    DNode[] nodes = [DNode(1, 0, 0, "A"), DNode(2, 10, 4, "B")];
    const edges = [DEdge(1, 2)];
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.diagramB(nodes: nodes, edges: edges));
    step(ui, list, 40, 20, b);
    assert(edgeLine(list) != [5, 1, 9, 5], "frame one: no rects");
    step(ui, list, 40, 20, b);
    assert(edgeLine(list) == [5, 1, 9, 5]);
    nodes[0].label = "Alpha";
    nodes[1].x = 14;
    step(ui, list, 40, 20, b);
    assert(edgeLine(list) == [5, 1, 9, 5], "the edge trails the drag by a frame");
    step(ui, list, 40, 20, b);
    assert(edgeLine(list) == [9, 1, 13, 5]);
}

private immutable Item[] five = [Item(1, "one"), Item(2, "two"), Item(3, "three"), Item(4, "four"), Item(5, "five")];

private int indicatorY(ref const Ui ui) @safe
{
    foreach (i; 0 .. cast(uint) ui.nodeCount)
        if (ui[Node(i)].slot == Slot.accent && ui.shown(Node(i)))
            return ui.rectOf(Node(i)).y;
    return -1;
}

@("q9.A.10.reorder.dropIndex") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int header = 1;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.box(layout: Lay(h: Sizing.fixed(header))),
        ui.reorderList(items: five));
    const listId = Ui.childId(rootId, 1);
    ref s = ui.store.put(listId);
    s.dragging = true;
    s.pointerY = 1 + 3; // over "four"
    step(ui, list, 20, 10, b);
    assert(indicatorY(*ui) == 4);
    assert((*ui)[nodeById(*ui, listId)].result == 3, "the drop handler reads 3 from the painted frame");
    header = 3; // the list moves down under a still pointer: the drop index follows this frame
    step(ui, list, 20, 10, b);
    assert((*ui)[nodeById(*ui, listId)].result == 1 && indicatorY(*ui) == 4);
}

@("q9.B.10.reorder.lagsWhenTheListMoves") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int header = 1;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.box(layout: Lay(h: Sizing.fixed(header))),
        ui.reorderListB(items: five));
    ref s = ui.store.put(Ui.childId(rootId, 1));
    s.dragging = true;
    s.pointerY = 1 + 3;
    step(ui, list, 20, 10, b);
    step(ui, list, 20, 10, b);
    assert(indicatorY(*ui) == 4);
    header = 3;
    step(ui, list, 20, 10, b);
    assert(indicatorY(*ui) == 6, "stale: drawn at the old gap, moved with the list");
    step(ui, list, 20, 10, b);
    assert(indicatorY(*ui) == 4);
}

// ── 11. aligned label column ────────────────────────────────────────────────

private immutable Field[] g1 = [Field("Name", "Ada"), Field("Email address", "ada@x")];
private immutable Field[] g2 = [Field("Phone", "123")];

@("q9.A.11.labelColumn.frameOne") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    Build b = (ref Ui ui) => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: Sizing.grow), children:
        ui.formGroup(title: "Person", fields: g1),
        ui.formGroup(title: "Contact", fields: g2));
    step(ui, list, 40, 20, b);
    assert(ui.rectOf(textNode(*ui, "Ada")).x == 16 && ui.rectOf(textNode(*ui, "123")).x == 16,
        format("%s %s", ui.rectOf(textNode(*ui, "Ada")), ui.rectOf(textNode(*ui, "123"))));
}

@("q9.B.11.labelColumn.lags") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    const groups = [g1, g2];
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.formB(groups: groups));
    step(ui, list, 40, 20, b);
    assert(ui.rectOf(textNode(*ui, "123")).x == 8, "frame one: each label at its own width");
    step(ui, list, 40, 20, b);
    assert(ui.rectOf(textNode(*ui, "Ada")).x == 16 && ui.rectOf(textNode(*ui, "123")).x == 16);
}

// ── 12. splitter ────────────────────────────────────────────────────────────

@("q9.A.12.splitter.dragAndResize") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int fraction = 5000, w = 100;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.splitter(fraction: fraction, panes: ui.text(text: "left"), ui.text(text: "right")));
    step(ui, list, w, 10, b);
    const handle = ui.hitTest(50, 0);
    assert(ui.rectOf(handle) == Rect(50, 0, 1, 10));
    // the drag: the handle captured, the pointer at x = 30, against the frame the user saw
    (*ui).dispatchPointer!Q9Msg(ui.pressTarget(50, 0), 30, 0, (Q9Msg m) {
        m.match!((SetSplit s) { fraction = s.fraction; }, (_) {});
    });
    step(ui, list, w, 10, b);
    assert(ui.rectOf(ui.hitTest(30, 0)) == Rect(30, 0, 1, 10));
    w = 200; // a resize keeps the fraction in the same frame
    step(ui, list, w, 10, b);
    assert(ui.rectOf(ui.hitTest(60, 0)) == Rect(60, 0, 1, 10));
}

@("q9.B.12.splitter.lags") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int w = 100;
    Build b = (ref Ui ui) => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        ui.splitterB(fraction: 3030, panes: ui.text(text: "left"), ui.text(text: "right")));
    step(ui, list, w, 10, b);
    assert(ui.rectOf(ui.find(Role.separator, null)).x == 0, "frame one: width unknown");
    step(ui, list, w, 10, b);
    assert(ui.rectOf(ui.find(Role.separator, null)).x == 30);
    w = 200;
    step(ui, list, w, 10, b);
    assert(ui.rectOf(ui.find(Role.separator, null)).x == 30, "resize: one frame at the old width");
    step(ui, list, w, 10, b);
    assert(ui.rectOf(ui.find(Role.separator, null)).x == 60);
}

// ── 13–14. FLIP and exit ────────────────────────────────────────────────────

/// Where the card labelled `label` was painted (its background op).
private Rect paintedAt(ref const Ui ui, ref const DrawList list, string label, out ubyte alpha) @safe
{
    foreach (op; list.ops[])
        if (op.kind == OpKind.text && ui.opText(op) == label)
        {
            alpha = op.alpha;
            return Rect(op.x, op.y, op.w, op.h);
        }
    return Rect(-1, -1, -1, -1);
}

@("q9.A.13.flip.betweenParents") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    ulong[] left = [1, 2], right = [3];
    static immutable string[4] names = ["", "c1", "c2", "c3"];
    Build b = (ref Ui ui) => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, h: Sizing.grow), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.fixed(20)), children:
            left.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: names[k]))),
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.fixed(20)), children:
            right.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: names[k]))));
    ubyte a;
    step(ui, list, 40, 10, b, 0);
    assert(paintedAt(*ui, list, "c2", a) == Rect(1, 1, 2, 1));
    left = [1];
    right = [3, 2]; // reparented: new identity, same animKey
    step(ui, list, 40, 10, b, 1000);
    assert(paintedAt(*ui, list, "c2", a) == Rect(1, 1, 2, 1), "the move frame paints where it was");
    assert(ui.rectOf(textNode(*ui, "c2")) == Rect(21, 1, 2, 1), "its layout (and hit target) is already the new one");
    step(ui, list, 40, 10, b, 1100);
    assert(paintedAt(*ui, list, "c2", a) == Rect(11, 1, 2, 1), "halfway");
    step(ui, list, 40, 10, b, 1200);
    assert(paintedAt(*ui, list, "c2", a) == Rect(21, 1, 2, 1));
}

@("q9.A.14.exit.fadesWhereItWas") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    ulong[] keys = [1, 2];
    static immutable string[3] names = ["", "c1", "c2"];
    Build b = (ref Ui ui) => ui.box(layout: Lay(dir: Dir.column, w: Sizing.fixed(20), h: Sizing.grow), children:
        keys.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: names[k])));
    ubyte a;
    step(ui, list, 40, 10, b, 0);
    keys = [2];
    step(ui, list, 40, 10, b, 1000);
    assert(paintedAt(*ui, list, "c1", a) == Rect(1, 0, 2, 1) && a == 255, "the removal frame still paints it");
    assert(!textNode(*ui, "c1").isSet, "it is not in the tree: no hit target, no semantics");
    assert(paintedAt(*ui, list, "c2", a) == Rect(1, 1, 2, 1), "its neighbour FLIPs up from where it was");
    step(ui, list, 40, 10, b, 1100);
    assert(paintedAt(*ui, list, "c1", a) == Rect(1, 0, 2, 1) && a == 128, format("fading: %s", a));
    step(ui, list, 40, 10, b, 1200);
    assert(paintedAt(*ui, list, "c1", a) == Rect(-1, -1, -1, -1), "gone");
}
