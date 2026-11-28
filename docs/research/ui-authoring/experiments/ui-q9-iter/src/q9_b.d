/**
UI-Q9, option **B**: Clay-style lagged geometry. A component may read
`ui.last(id)` — last frame's rectangle, content extent, natural height,
truncation — of any identity it can name, and decide what to build from it.
Each read is wrong on the first frame and one frame late after a change; a
host may "settle" by re-running the frame while a read value changed
(`Ui.readsSettled`).

The same use cases as `q9_a`, written the way B invites.
*/
module q9_b;

import uicore;
import widgets_common : button;
import q9_model;
import q9_a : listRow, findKey;

private int max(int a, int b) @safe pure nothrow @nogc => a > b ? a : b;
private int min(int a, int b) @safe pure nothrow @nogc => a < b ? a : b;
private int clamp(int v, int lo, int hi) @safe pure nothrow @nogc => v < lo ? lo : v > hi ? hi : v;

// ── 1. overflow toolbar ─────────────────────────────────────────────────────

/// The view needs each button's width to decide what to build, so it
/// measures the labels itself (cells + padding): last frame's rects cannot
/// say how wide a button it did not build would be.
Node overflowToolbarB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] items = null)
    @safe pure nothrow @nogc
    => toolbarBAt(ui, ui.last(ui.peekId), items);

private int fitting(in ElemState last, scope const(Item)[] items) @safe pure nothrow @nogc
{
    const n = cast(int) items.length;
    if (last.lastW == 0)
        return n; // frame one: no width yet
    int all;
    foreach (i, it; items)
        all += cast(int) cells(it.label) + 2 + (i ? 1 : 0);
    if (all <= last.lastW)
        return n;
    const room = last.lastW - 3 - 1;
    int used, shown;
    for (; shown < n && used + (shown ? 1 : 0) + cast(int) cells(items[shown].label) + 2 <= room; shown++)
        used += (shown ? 1 : 0) + cast(int) cells(items[shown].label) + 2;
    return shown;
}

private Node toolbarBAt(ref Ui ui, in ElemState last, scope const(Item)[] items) @safe pure nothrow @nogc
    => toolbarBShown(ui, items, fitting(last, items));

private Node toolbarBShown(ref Ui ui, scope const(Item)[] items, int shown) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.row, gap: 1, w: Sizing.grow), track: true, sem: Sem(role: Role.toolbar), children:
        items[0 .. shown].toUi(ui).mapKeyed!(it => it.key, it => ui.button(label: it.label, onPress: ui.on(Q9Msg(PressItem(it.key))))),
        shown < items.length ? moreButtonB(ui, items[shown .. $]) : Node.none);

private Node moreButtonB(ref Ui ui, scope const(Item)[] rest) @safe pure nothrow @nogc
    => moreButtonBAt(ui, ui.peekState, rest);

private Node moreButtonBAt(ref Ui ui, in ElemState s, scope const(Item)[] rest) @safe pure nothrow @nogc
    => ui.box(layout: Lay(pad: Pad.xy(1, 0)), bg: Slot.surface,
        sem: Sem(role: Role.button, focusable: true), label: "»", onPress: ui.on(Q9Msg(ToggleMore())), children:
        ui.text(text: "»"),
        s.open
            ? ui.box(layout: Lay(dir: Dir.column), floating: Floating(active: true, overlay: true, attachX: Align.end),
                bg: Slot.surface, sem: Sem(role: Role.menu), children:
                rest.toUi(ui).mapKeyed!(it => it.key, it => ui.box(layout: Lay(pad: Pad.xy(1, 0), w: Sizing.grow),
                    sem: Sem(role: Role.menuItem, merge: true), onPress: ui.on(Q9Msg(PressItem(it.key))),
                    children: ui.text(text: it.label))))
            : Node.none);

// ── 2. tooltip only when truncated ─────────────────────────────────────────

Node truncLabelB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null) @safe pure nothrow @nogc
    => truncLabelBAt(ui, ui.peekState, ui.last(Ui.childId(ui.peekId, 0)), text);

private Node truncLabelBAt(ref Ui ui, in ElemState s, in ElemState t, scope const(char)[] text) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), label: text, sem: Sem(role: Role.text), children:
        ui.text(text: text, wrap: Wrap.none, track: true),
        s.hover && t.truncated
            ? ui.box(layout: Lay(pad: Pad.xy(1, 0)), floating: Floating(active: true, overlay: true), bg: Slot.surface,
                sem: Sem(role: Role.tooltip, merge: true), children: ui.text(text: text))
            : Node.none);

// ── 3. "Show more" ─────────────────────────────────────────────────────────

Node clampedTextB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null, int lines = 3,
    int index = 0) @safe pure nothrow @nogc
    => clampedTextBAt(ui, ui.peekState, ui.last(Ui.childId(ui.peekId, 0)), text, lines, index);

private Node clampedTextBAt(ref Ui ui, in ElemState s, in ElemState t, scope const(char)[] text, int lines, int index)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
        ui.text(text: text, track: true, h: t.naturalH > lines && !s.open ? Sizing.fixed(lines) : Sizing.fit),
        t.naturalH > lines
            ? ui.button(label: s.open ? "Show less" : "Show more", onPress: ui.on(Q9Msg(ToggleExpand(index))))
            : Node.none);

// ── 4. container query ──────────────────────────────────────────────────────

Node responsivePanelB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(char)[] body = null) @safe pure nothrow @nogc
    => panelBAt(ui, ui.last(ui.peekId), title, body);

private Node panelBAt(ref Ui ui, in ElemState s, scope const(char)[] title, scope const(char)[] body)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), track: true, children:
        s.lastW >= 40
            ? ui.box(layout: Lay(dir: Dir.row, gap: 2, w: Sizing.grow), children:
                ui.text(text: title, slot: Slot.heading, w: Sizing.fixed(16), wrap: Wrap.none),
                ui.box(layout: Lay(w: Sizing.grow), children: ui.text(text: body)))
            : ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
                ui.text(text: title, slot: Slot.heading, wrap: Wrap.none),
                ui.text(text: body)));

// ── 5. scrollbar only when content overflows ───────────────────────────────

/// The bar from last frame's extent: content taller than the box.
Node autoScrollB(ref Ui ui, NamedOnly _ = NamedOnly.init, Sizing h = Sizing.grow,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] children...) @safe pure nothrow @nogc
    => autoScrollBAt(ui, ui.last(ui.peekId), h, children);

private Node autoScrollBAt(ref Ui ui, in ElemState s, Sizing h, scope ChildFn[] children) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: h, pad: Pad(0, 0, s.contentH > s.lastH ? 1 : 0, 0)),
        scroll: Scroll(y: true), track: true, sem: Sem(role: Role.scrollArea), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children: children),
        s.contentH > s.lastH
            ? ui.box(layout: Lay(w: Sizing.fixed(1), h: Sizing.fixed(max(1, s.lastH * s.lastH / s.contentH))),
                bg: Slot.thumb, floating: Floating(active: true, attachX: Align.end))
            : Node.none);

// ── 6–8. virtual list over pixel scroll, Clay-style ────────────────────────

/**
Pixel `scrollY` (the store's), the viewport from last frame's height (or
`fallbackRows`), and the rows' heights from the retained index as last
frame left it (estimate for unmeasured rows). `reveal` scrolls the row with
that key into view, computed at build from those same lagged heights.
*/
Node virtualRowsB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(VRow)[] rows = null,
    int fallbackRows = 20, ulong reveal = 0, int estimate = 2) @safe pure nothrow @nogc
{
    const id = ui.peekId;
    const s = ui.last(id);
    const idx = ui.peekIndex(id);
    const n = cast(int) rows.length;
    const useIdx = idx !is null && idx.count == n;
    int hOf(int i) => useIdx ? idx.height(i) : estimate;
    int pre(int i) => useIdx ? idx.prefix(i) : i * estimate;
    const view = s.lastH ? s.lastH : fallbackRows * estimate;
    int sy = s.scrollY;
    if (reveal)
    {
        const r = findKey(rows, hashOf(reveal), 0);
        if (pre(r) < sy)
            sy = pre(r);
        else if (pre(r) + hOf(r) > sy + view)
            sy = pre(r) + hOf(r) - view;
    }
    const total = pre(n);
    sy = clamp(sy, 0, max(0, total - view));
    int into;
    int first = useIdx ? idx.rowAt(sy, into) : min(n, sy / estimate);
    int last = first;
    while (last < n && pre(last) < sy + view)
        last++;
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true, setY: sy),
        track: true, data: LayoutData(first, n, estimate, indexRowsMagic), sem: Sem(role: Role.list), children:
        ui.box(layout: Lay(h: Sizing.fixed(pre(first)))),
        rows[first .. last].toUi(ui).mapKeyed!(r => r.key, r => listRow(ui, r.text, r.key == reveal)),
        ui.box(layout: Lay(h: Sizing.fixed(total - pre(last)))));
}

// ── 9. sticky headers from last frame's section rects ──────────────────────

/// Sections in a plain scrolled column; the stuck header is a floating
/// copy of the current section's header, placed from last frame's rects.
Node stickySectionsB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Section)[] sections = null)
    @safe pure nothrow @nogc
{
    const id = ui.peekId;
    const list = ui.last(id);
    int cur = -1, y = 0;
    foreach (i; 0 .. sections.length)
    {
        const sec = ui.last(Ui.childIdKeyed(id, 0, i));
        if (sec.lastH && sec.lastY < list.lastY && sec.lastY + sec.lastH > list.lastY)
        {
            cur = cast(int) i;
            y = min(0, sec.lastY + sec.lastH - list.lastY - 1);
        }
    }
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true),
        track: true, sem: Sem(role: Role.list), children:
        sections.toUi(ui).mapByIndex!(sec => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), track: true,
            children:
            ui.box(layout: Lay(w: Sizing.grow), bg: Slot.surface, sem: Sem(role: Role.heading, merge: true),
                children: ui.text(text: sec.title)),
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
                sec.rows.toUi(ui).mapByIndex!(r => ui.text(text: r))))),
        cur >= 0
            ? ui.box(layout: Lay(w: Sizing.grow), bg: Slot.surface, floating: Floating(active: true, y: cast(short) y),
                children: ui.text(text: sections[cur].title))
            : Node.none);
}

// ── 10. diagram edges from last frame's node rects ─────────────────────────

struct LineB
{
    int x0, y0, x1, y1;
    static void paint(in LineB p, Rect r, ref DrawList list) @safe pure nothrow @nogc
        => list.line(p.x0, p.y0, p.x1, p.y1, Slot.border);
}

Node diagramB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(DNode)[] nodes = null,
    scope const(DEdge)[] edges = null) @safe pure nothrow @nogc
    => diagramBAt(ui, ui.peekId, nodes, edges);

private Node edgeB(ref Ui ui, in ElemState a, in ElemState b) @safe pure nothrow @nogc
    => ui.custom(paint: ui.painter(LineB(a.lastX + a.lastW, a.lastY + a.lastH / 2, b.lastX - 1, b.lastY + b.lastH / 2)));

private Node diagramBAt(ref Ui ui, ulong board, scope const(DNode)[] nodes, scope const(DEdge)[] edges)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.stack, w: Sizing.grow, h: Sizing.grow), sem: Sem(role: Role.diagram), children:
        edges.toUi(ui).mapByIndex!(e => edgeB(ui, ui.last(Ui.childIdKeyed(board, 1, hashOf(e.from))),
            ui.last(Ui.childIdKeyed(board, 1, hashOf(e.to))))),
        nodes.toUi(ui).mapKeyed!(n => n.key, n => ui.box(layout: Lay(pad: Pad.xy(1, 0)), border: 1, track: true,
            floating: Floating(active: true, x: cast(short) n.x, y: cast(short) n.y),
            sem: Sem(role: Role.button, merge: true), children: ui.text(text: n.label))));

/// The drop index from last frame's item rects; the indicator floats there.
Node reorderListB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] items = null) @safe pure nothrow @nogc
{
    const id = ui.peekId;
    const s = ui.peekState;
    int drop = cast(int) items.length, at = 0;
    foreach (i, it; items)
    {
        const r = ui.last(Ui.childIdKeyed(id, 0, hashOf(it.key)));
        if (drop < items.length)
            continue;
        if (s.pointerY < r.lastY + (r.lastH + 1) / 2)
        {
            drop = cast(int) i;
            at = r.lastY - ui.last(id).lastY;
        }
        else
            at = r.lastY + r.lastH - ui.last(id).lastY;
    }
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), track: true, sem: Sem(role: Role.list), children:
        items.toUi(ui).mapKeyed!(it => it.key, it => ui.box(layout: Lay(w: Sizing.grow), track: true,
            sem: Sem(role: Role.listItem, merge: true), children: ui.text(text: it.label))),
        s.dragging
            ? ui.box(layout: Lay(w: Sizing.grow, h: Sizing.fixed(1)), bg: Slot.accent,
                floating: Floating(active: true, y: cast(short) at))
            : Node.none);
}

// ── 11. aligned labels from last frame's label widths ──────────────────────

/// Each label is sized to the widest label last frame laid out (one read
/// per label, by the identity the form can compute).
Node formB(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(string)[] titles = null,
    scope const(Field[])[] groups = null) @safe pure nothrow @nogc
{
    const form = ui.peekId;
    int w;
    foreach (g, fields; groups)
        foreach (f; 0 .. fields.length)
            w = max(w, ui.last(Ui.childId(Ui.childIdKeyed(Ui.childIdKeyed(form, 0, g), 1, f), 0)).lastW);
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
        groups.toUi(ui).mapByIndex!(fields => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, pad: Pad.all(1)),
            border: 1, children:
            ui.text(text: "group", slot: Slot.heading),
            fields.toUi(ui).mapByIndex!(f => ui.box(layout: Lay(dir: Dir.row, gap: 1, w: Sizing.grow), children:
                // measured at fit (tracked) until a width is known, then the lagged maximum
                ui.text(text: f.label, slot: Slot.dim, wrap: Wrap.none, track: true,
                    w: w ? Sizing.fixed(max(w, cast(int) cells(f.label))) : Sizing.fit),
                ui.text(text: f.value))))));
}

// ── 12. splitter from last frame's width ───────────────────────────────────

Node splitterB(ref Ui ui, NamedOnly _ = NamedOnly.init, int fraction = 5000,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] panes...) @safe pure nothrow @nogc
    => splitterBAt(ui, ui.last(ui.peekId), fraction, panes);

private Node splitterBAt(ref Ui ui, in ElemState s, int fraction, scope ChildFn[] panes) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, h: Sizing.grow), track: true, children:
        ui.box(layout: Lay(w: Sizing.fixed(divRound(max(0, s.lastW - 1) * fraction, 10_000)),
            h: Sizing.grow), children: panes[0]()),
        ui.box(layout: Lay(w: Sizing.fixed(1), h: Sizing.grow), bg: Slot.border, sem: Sem(role: Role.separator)),
        ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children: panes[1]()));

// ── Round 1: B's fairer variants (the reviewers' "stable gutter / logical anchor") ──

/// B with a stable gutter: the bar's column is always reserved, so the bar
/// appearing never changes the content width — B's oscillation is gone; the
/// bar itself still appears one frame late.
Node autoScrollBFair(ref Ui ui, NamedOnly _ = NamedOnly.init, Sizing h = Sizing.grow,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] children...) @safe pure nothrow @nogc
    => autoScrollBFairAt(ui, ui.last(ui.peekId), h, children);

private Node autoScrollBFairAt(ref Ui ui, in ElemState s, Sizing h, scope ChildFn[] children) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: h, pad: Pad(0, 0, 1, 0)),
        scroll: Scroll(y: true), track: true, sem: Sem(role: Role.scrollArea), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children: children),
        s.contentH > s.lastH
            ? ui.box(layout: Lay(w: Sizing.fixed(1), h: Sizing.fixed(max(1, s.lastH * s.lastH / s.contentH))),
                bg: Slot.thumb, floating: Floating(active: true, attachX: Align.end))
            : Node.none);

/// B with a logical anchor: the scroll position is A's (anchor key and
/// offset, interaction state), placed by A's layout; only the window size
/// comes from last frame's viewport height (the lagged read B allows).
Node virtualRowsBFair(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(VRow)[] rows = null,
    int fallbackRows = 20, int minRowH = 1, int estimate = 2) @safe pure nothrow @nogc
{
    import q9_a : VirtualRows;
    const id = ui.peekId;
    const s = ui.peekState;
    const last = ui.last(id);
    const n = cast(int) rows.length;
    const anchor = findKey(rows, s.anchorKey, s.anchorIdx);
    const view = last.lastH ? last.lastH : fallbackRows;
    const cap = view / minRowH + 1;
    int first = anchor;
    const lastRow = min(n, anchor + cap);
    if (lastRow == n)
        first = max(0, min(first, n - cap));
    return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true, layoutOffset: true), track: true,
        custom: ui.layout(VirtualRows(first, anchor, s.anchorOff, -1, n, estimate, s.anchorKey)),
        sem: Sem(role: Role.list), children:
        rows[first .. lastRow].toUi(ui).mapKeyed!(r => r.key, r => listRow(ui, r.text, false)),
        ui.box(bg: Slot.thumb));
}
