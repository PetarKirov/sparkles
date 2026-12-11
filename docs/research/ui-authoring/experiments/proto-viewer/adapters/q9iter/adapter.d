/**
The q9-grid prototype (`../ui-q9-grid/`) behind the waist.

The prototype's core is used as it is, plus the hooks `sync.d` inserts
(`Ui.measure`, `textBaseline`, `trackLog`); its pages are built exactly as its
tests and benchmarks build them. What this module adds is host-side, as a real
host's would be:

$(LIST
    $(LI $(B input) — hover on the hit node and its ancestors (CSS `:hover`),
        presses routed by `pressTarget` and `dispatch`, drags by
        `dispatchPointer` against the captured node, the wheel to the nearest
        scroll area or list, Tab focus over `focusOrder` (the core keeps focus
        nowhere, so the ring is drawn here);)
    $(LI $(B the page models) — the state a page's messages change (`ToggleMore`
        opens the menu it came from, `ToggleExpand` the clamp above it,
        `SetSplit` the splitter's fraction, a press on an animated card moves it);)
    $(LI $(B lowering) — the core's `DrawOp`s to scene ops: slots to colours,
        and a text op to its lines, broken by the same `waist.wrapLines` the
        core measured with.)
)
*/
module adapter;

import core.time : MonoTime;
import std.sumtype : match;

import sparkles.input : Event, Key, KeyEvent, PointerAction, PointerButton, PointerEvent, WheelEvent;

import waist : Box, Clock, FrameReport, GuideKind, LineSpan, PageInfo, Rgba, Scene, TextMeasure, Unit,
    ceil64, eachWordSpan, nextCodePoint, withAlpha, wrapLines;
static import waist;

import uicore;
import fluid;
import grid;
import q2_pages;
import q9_model;
import q9_a;
import utopia_page; // Round 2
static import model;
static import views_pure;

// ── the pages ───────────────────────────────────────────────────────────────

private enum Page : ubyte
{
    dashboard, cards, subgridCards, forms, toolbarGrid, nested, stats,
    toolbar, popups, virtualList, scroll, flip, splitter,
    utopia, utopiaSpace, // Round 2: the utopia.fyi demo (space hidden / shown at start)
}

private static immutable PageInfo[] pageList = [
    PageInfo("dashboard", "Q2 dashboard: grid areas, fit-content side, auto-fit KPIs, toolbar in the head", [Unit.px, Unit.cells]),
    PageInfo("cards", "Auto-fit fluid cards: type and space by container width", [Unit.px, Unit.cells]),
    PageInfo("subgrid-cards", "Subgrid cards: title, body and actions rows aligned across cards", [Unit.px, Unit.cells]),
    PageInfo("forms", "The subgrid form above the Sizing.group form", [Unit.px, Unit.cells]),
    PageInfo("toolbar-grid", "An overflow toolbar in a 1fr grid cell", [Unit.px, Unit.cells]),
    PageInfo("nested", "Nested grids, three deep", [Unit.px, Unit.cells]),
    PageInfo("stats", "The primitives experiment's Stats pane (pure widgets, on the Q2 core)", [Unit.cells, Unit.px]),
    PageInfo("toolbar", "Q9: overflow toolbar, hide-by-layout and the » menu", [Unit.cells, Unit.px]),
    PageInfo("popups", "Q9: menu popup, a tooltip only when truncated, show-more", [Unit.cells, Unit.px]),
    PageInfo("virtual", "Q9: a virtual list of 100 000 variable-height rows", [Unit.cells, Unit.px]),
    PageInfo("scroll", "Q9: a scroll view whose bar appears only on overflow", [Unit.cells, Unit.px]),
    PageInfo("flip", "Q9: FLIP between parents and exit fades (click a card; x removes)", [Unit.cells, Unit.px]),
    PageInfo("splitter", "Q9: a splitter (drag the handle)", [Unit.cells, Unit.px]),
    PageInfo("utopia", "The utopia.fyi demo on fluid lengths: [ ] set its viewport (210–767), 0 the window's, s shows space", [Unit.px]),
    PageInfo("utopia-space", "The utopia.fyi demo with its space shown", [Unit.px]),
];

private immutable Theme guiT = guiTheme();
private immutable Theme termT = terminalTheme();

private static immutable string[6] nav = ["Overview", "Incidents", "Deployments", "Settings", "Billing", "Team"];
private static immutable string[4] events = ["Deploy 431 finished", "Alert cleared on api-7",
    "New user signups spiked", "Backup verified"];
private static immutable Item[8] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
    Item(5, "Redo"), Item(6, "Find"), Item(7, "Replace"), Item(8, "Share")];

private static immutable Field[24] cards24 = () {
    Field[24] r;
    foreach (i, ref f; r)
        f = Field(["Revenue", "Churn", "Active users", "Latency", "Errors", "Spend"][i % 6],
            ["Quarter on quarter, all regions, net of refunds", "Down two points", "Daily actives, rolling seven days",
                "p99 under budget", "Five-hundreds per million requests served", "Cloud, month to date"][i % 6]);
    return r;
}();

private static immutable Field[4] f1 = [Field("Name", "Ada Lovelace"), Field("Email address", "ada@example.org"),
    Field("Role", "Administrator"), Field("Team", "Analytical Engines")];
private static immutable Field[3] f2 = [Field("Language", "English"), Field("Time zone", "Europe/London"),
    Field("Notifications", "Daily digest")];
private static immutable Field[2] f3 = [Field("Two-factor authentication", "Enabled"),
    Field("Recovery codes", "8 remaining")];
private static immutable FieldSet[3] formSets = [FieldSet("Account", f1), FieldSet("Preferences", f2),
    FieldSet("Security", f3)];

private static immutable Item[2] acts = [Item(1, "Open"), Item(2, "Share")];
private static immutable CardData[12] cards12 = () {
    CardData[12] r;
    foreach (i, ref c; r)
        c = CardData(["Short", "A considerably longer card title that wraps", "Mid title here"][i % 3],
            ["One line.", "Body text that runs on for a while so that it wraps onto several lines at this width.",
                "Medium body, two lines perhaps."][i % 3], acts);
    return r;
}();

private static immutable Item[6] tools6 = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
    Item(5, "Redo"), Item(6, "Find")];
private enum longLabel = "a rather long label that the column cuts short";
private enum para = "Layout decides what fits: this paragraph is clamped to three lines at the width it is "
    ~ "given, and the button below it appears only when the clamp actually hides something.";
/// The scroll page's paragraphs: about scrolling (`para` is the popups
/// page's clamped paragraph, and it says so).
static immutable string[3] scrollParas = [
    "This area scrolls when its content is taller than the window: then a bar appears at its right "
        ~ "edge, and the wheel moves the content under it.",
    "The bar is decided once, at the full width: when the content overflows there, the bar stays, and "
        ~ "the text wraps a little narrower beside it.",
    "Below is a 16:9 box. Its height follows its width, so a wider window makes it taller: the case where "
        ~ "a bar decided at the narrower width would flicker on and off.",
];

private immutable model.MemberRow[] memberRows = () {
    model.MemberRow[] r;
    foreach (i; 0 .. 40)
    {
        import std.format : format;
        r ~= model.MemberRow(format("member_%02d", i), format("value %d", i * 37 % 101));
    }
    return r;
}();

private VRow[] makeRows(int n)
{
    import std.format : format;
    auto rs = new VRow[n];
    static immutable string words = "lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor "
        ~ "incididunt ut labore et dolore magna aliqua ut enim ad minim veniam quis nostrud";
    foreach (i, ref r; rs)
    {
        const len = 10 + cast(int) (i * 7) % 60;
        r = VRow(1 + i, format("row %d: %s", i, words[0 .. len]));
    }
    return rs;
}

/// The core's "no node" index (`package` there).
private enum uint none = uint.max;

// ── the adapter ─────────────────────────────────────────────────────────────

/// The q9-iter prototype, as the viewer hosts it.
struct Proto
{
    enum string name = "q9-iter";
    static const(PageInfo)[] pages() @safe pure nothrow @nogc => pageList;

    private Ui* ui;
    private DrawList list;
    private Page page;
    private int demoW = -1, lastW; // Round 2: the utopia demo's viewport override (−1: the window's)
    private bool showSpace;
    private bool built;     // a frame is laid out (input resolves against it)
    private Unit unit;
    // interaction
    private ulong focusId;
    private Node captured;
    private ulong[] hovered;
    // page models
    private int split = 5000;
    private ulong[] flipLeft, flipRight, flipGone;
    private int flipNextAt;
    private model.Stats stats = model.Stats(true, 300);
    private static VRow[] rows;
    /// Record grid tracks for the inspector.
    bool inspecting;

    /// Selects page `name`; false when there is none.
    bool open(string name)
    {
        foreach (i, p; pageList)
            if (p.name == name)
            {
                page = cast(Page) i;
                ui = new Ui;
                built = false;
                focusId = 0;
                captured = Node.init;
                hovered = null;
                split = 5000;
                flipLeft = [1, 2, 3];
                flipRight = [4];
                flipGone = null;
                flipNextAt = 600;
                if (page == Page.virtualList && rows is null)
                    rows = makeRows(100_000);
                return true;
            }
        return false;
    }

    private Node build(ref Ui ui, int w, int h)
    {
        lastW = w;
        final switch (page)
        {
            case Page.dashboard:
                return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
                    ui.dashboard(tools: tools, nav: nav, kpis: cards24[0 .. 12], events: events));
            case Page.cards:
                return ui.box(layout: Lay(w: Sizing.grow), children: ui.fluidCardGrid(cards: cards24));
            case Page.subgridCards:
                return ui.box(layout: Lay(w: Sizing.grow), children: ui.alignedCards(cards: cards12));
            case Page.forms:
                return ui.box(layout: Lay(dir: Dir.column, gap: cast(ushort) (unit == Unit.px ? 24 : 1),
                    w: Sizing.grow), children:
                    ui.text(text: "Subgrid fieldsets", slot: Slot.heading, wrap: Wrap.none),
                    ui.subgridForm(sets: formSets),
                    ui.text(text: "Sizing.group fieldsets", slot: Slot.heading, wrap: Wrap.none),
                    ui.groupForm(sets: formSets));
            case Page.toolbarGrid:
                return ui.box(layout: Lay(w: Sizing.grow), children: ui.toolbarInGrid(tools: tools));
            case Page.utopia, Page.utopiaSpace: // Round 2: the window's width drives it, or [ ] in a fixed window
                return ui.box(layout: Lay(w: Sizing.grow, alignX: Align.center), children:
                    ui.utopiaDemo(demoW > 0 ? demoW : w, showSpace != (page == Page.utopiaSpace)));
            case Page.nested:
                return ui.box(layout: Lay(w: Sizing.grow), children: ui.nestedGrids(3));
            case Page.stats:
                return ui.box(layout: Lay(w: Sizing.grow), children:
                    views_pure.statsPane(ui, stats, model.IdsView(false, "", memberRows)));
            case Page.toolbar:
                return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
                    ui.overflowToolbar(items: tools6));
            case Page.popups:
                return ui.box(layout: Lay(dir: Dir.column, gap: cast(ushort) (unit == Unit.px ? 16 : 1),
                    w: Sizing.grow, h: Sizing.grow), children:
                    ui.overflowToolbar(items: tools6),
                    ui.box(layout: Lay(w: Sizing.fixed(unit == Unit.px ? 220 : 20)), children: ui.truncLabel(text: longLabel)),
                    ui.box(layout: Lay(w: Sizing.fixed(unit == Unit.px ? 420 : 40)), children: ui.clampedText(text: para, lines: 3)));
            case Page.virtualList:
                return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
                    ui.virtualRows(rows: rows, surfaceH: h, minRowH: unit == Unit.px ? 16 : 1,
                        estimate: unit == Unit.px ? 40 : 2));
            case Page.scroll:
                // the window is the scroll area: the text wraps at its width, the bar is at its edge
                return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
                    ui.autoScroll(children: ui.box(layout: Lay(dir: Dir.column,
                        gap: cast(ushort) (unit == Unit.px ? 12 : 1), w: Sizing.grow), children:
                        ui.text(text: scrollParas[0], wrap: Wrap.words), ui.text(text: scrollParas[1], wrap: Wrap.words),
                        ui.text(text: scrollParas[2], wrap: Wrap.words), ui.aspectBox())));
            case Page.flip:
                return ui.box(layout: Lay(dir: Dir.row, gap: cast(ushort) (unit == Unit.px ? 24 : 2),
                    w: Sizing.grow, h: Sizing.grow), children:
                    ui.box(layout: Lay(dir: Dir.column, gap: cast(ushort) (unit == Unit.px ? 8 : 0),
                        w: Sizing.percent(40)), children:
                        flipLeft.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: cardName(k)))),
                    ui.box(layout: Lay(dir: Dir.column, gap: cast(ushort) (unit == Unit.px ? 8 : 0),
                        w: Sizing.percent(40)), children:
                        flipRight.toUi(ui).mapKeyed!(k => k, k => ui.animatedCard(key: k, label: cardName(k)))));
            case Page.splitter:
                return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
                    ui.splitter(fraction: split, panes: ui.text(text: para, wrap: Wrap.words),
                        ui.text(text: para, wrap: Wrap.words)));
        }
    }

    private static string cardName(ulong k) @safe pure nothrow @nogc
    {
        static immutable string[6] n = ["", "card one", "card two", "card three", "card four", "card five"];
        return k < n.length ? n[k] : "card";
    }

    // ── input ───────────────────────────────────────────────────────────────

    private void deliver(Msg)(Msg m, Node from)
    {
        static if (is(Msg == Q9Msg))
            m.match!(
                (ToggleMore t) { ui.store.put((*ui)[from].id).open ^= true; },
                (ToggleExpand t) {
                    const p = (*ui)[from].parent;
                    if (p != none)
                        ui.store.put((*ui)[Node(p)].id).open ^= true;
                },
                (SetSplit s) { split = s.fraction; },
                (PressItem p) {
                    // a menu item closes its menu
                    for (uint n = (*ui)[from].parent; n != none; n = (*ui)[Node(n)].parent)
                        if (ui.roleOf(Node(n)) == Role.menu)
                        {
                            const owner = (*ui)[Node(n)].parent;
                            if (owner != none)
                                ui.store.put((*ui)[Node(owner)].id).open = false;
                        }
                },
                (_) {});
        else static if (is(Msg == model.StatsMsg))
            m.match!(
                (model.ToggleHash t) { stats.hashOnEdit = !stats.hashOnEdit; },
                (model.SetDebounce s) { stats.debounceMs = s.ms; },
                (_) {});
    }

    private void press(Node t)
    {
        if (!t.isSet || !(*ui)[t].msg.isSet)
            return;
        if (page == Page.stats)
            ui.dispatch!(model.StatsMsg)(t, (model.StatsMsg m) @trusted { deliver(m, t); });
        else if (page == Page.splitter)
            {} // the handle's message carries a pointer payload: drags only
        else
            ui.dispatch!Q9Msg(t, (Q9Msg m) @trusted { deliver(m, t); });
    }

    private Node ancestorWithRole(Node n, Role a, Role b = Role.none)
    {
        for (uint i = n.isSet ? n.index : none; i != none; i = (*ui)[Node(i)].parent)
        {
            const r = ui.roleOf(Node(i));
            if (r == a || (b != Role.none && r == b))
                return Node(i);
        }
        return Node.init;
    }

    private void apply(scope const(Event)[] evs, int lineStep)
    {
        if (!built)
            return;
        foreach (ref e; evs)
            e.match!(
                (PointerEvent p) {
                    const x = p.pos.x, y = p.pos.y;
                    if (p.action == PointerAction.move || p.action == PointerAction.drag
                        || p.action == PointerAction.leave)
                        setHover(p.action == PointerAction.leave ? Node.init : ui.hitTest(x, y));
                    if (p.action == PointerAction.press && p.button == PointerButton.left)
                    {
                        const t = ui.pressTarget(x, y);
                        captured = t;
                        if (page == Page.flip)
                            moveCard(ui.hitTest(x, y));
                        else if (page != Page.splitter)
                            press(t);
                    }
                    if (p.action == PointerAction.drag && captured.isSet && page == Page.splitter)
                        (*ui).dispatchPointer!Q9Msg(captured, x, y, (Q9Msg m) @trusted { deliver(m, captured); });
                    if (p.action == PointerAction.release)
                        captured = Node.init;
                },
                (WheelEvent w) {
                    const at = ui.hitTest(w.pos.x, w.pos.y);
                    const target = ancestorWithRole(at, Role.list, Role.scrollArea);
                    if (!target.isSet)
                        return;
                    const delta = w.dy * lineStep;
                    if (ui.roleOf(target) == Role.list)
                        wheel(*ui, (*ui)[target].id, delta);
                    else
                    {
                        ref s = ui.store.put((*ui)[target].id);
                        s.scrollY = s.scrollY + delta < 0 ? 0 : s.scrollY + delta;
                    }
                },
                (KeyEvent k) {
                    if (k.key == Key.tab)
                        moveFocus(k.mods.shift ? -1 : 1);
                    else if ((k.key == Key.enter || (k.key == Key.char_ && k.ch == ' ')) && focusId)
                        press(nodeOf(focusId));
                    else if (k.key == Key.char_ && k.ch == 'x' && page == Page.flip)
                        removeCard();
                    else if (k.key == Key.char_ && (page == Page.utopia || page == Page.utopiaSpace))
                    {
                        // the demo viewport, as the page's slider: 210 … 767 px
                        const cur = demoW > 0 ? demoW : lastW;
                        if (k.ch == '[' || k.ch == ']')
                        {
                            const v = cur + (k.ch == ']' ? 10 : -10);
                            demoW = v < 210 ? 210 : v > 767 ? 767 : v;
                        }
                        else if (k.ch == '0')
                            demoW = -1;
                        else if (k.ch == 's')
                            showSpace = !showSpace;
                    }
                },
                (_) {});
    }

    private Node nodeOf(ulong id)
    {
        foreach (i; 0 .. cast(uint) ui.nodeCount)
            if ((*ui)[Node(i)].id == id)
                return Node(i);
        return Node.init;
    }

    private void setHover(Node n)
    {
        foreach (id; hovered)
            ui.store.put(id).hover = false;
        hovered.length = 0;
        for (uint i = n.isSet ? n.index : none; i != none; i = (*ui)[Node(i)].parent)
        {
            hovered ~= (*ui)[Node(i)].id;
            ui.store.put((*ui)[Node(i)].id).hover = true;
        }
    }

    private void moveFocus(int by)
    {
        Node[] order;
        ui.focusOrder((Node n) { order ~= n; });
        if (!order.length)
            return;
        ptrdiff_t at = -1;
        foreach (i, n; order)
            if ((*ui)[n].id == focusId)
                at = i;
        const next = at < 0 ? (by > 0 ? 0 : order.length - 1) : (at + by + order.length) % order.length;
        if (focusId)
            ui.store.put(focusId).focused = false;
        focusId = (*ui)[order[next]].id;
        ui.store.put(focusId).focused = true;
    }

    private void moveCard(Node hit)
    {
        const card = ancestorWithRole(hit, Role.button);
        if (!card.isSet || !(*ui)[card].animKey)
            return;
        const key = (*ui)[card].animKey - 1;
        moveKey(key);
    }

    private void moveKey(ulong key)
    {
        import std.algorithm : countUntil, remove;
        const l = flipLeft.countUntil(key), r = flipRight.countUntil(key);
        if (l >= 0)
        {
            flipLeft = flipLeft.remove(l);
            flipRight = [key] ~ flipRight;
        }
        else if (r >= 0)
        {
            flipRight = flipRight.remove(r);
            flipLeft ~= key;
        }
    }

    private void removeCard()
    {
        if (flipLeft.length)
        {
            flipGone ~= flipLeft[0];
            flipLeft = flipLeft[1 .. $];
        }
        else if (flipGone.length)
        {
            flipLeft ~= flipGone;
            flipGone = null;
        }
    }

    // ── the frame ───────────────────────────────────────────────────────────

    /// One frame: input against the last frame, build, lay out, paint, lower.
    FrameReport frame(in waist.Surface s, scope const(Event)[] evs, in Clock clock, ref const TextMeasure tm,
        ref Scene scene)
    {
        unit = s.unit;
        const px = s.unit == Unit.px;
        apply(evs, px ? 48 : 3);
        // The flip page plays itself: a card changes column every 1.2 s of the clock.
        if (page == Page.flip && clock.nowMs >= flipNextAt)
        {
            static immutable ulong[6] order = [2, 4, 1, 2, 3, 4];
            moveKey(order[(flipNextAt / 1200) % order.length]);
            flipNextAt += 1200;
        }

        const t0 = MonoTime.currTime;
        ui.reset();
        ui.surface = Surface(s.w, s.h, px ? Backend.gui : Backend.terminal);
        ui.theme = px ? &guiT : &termT;
        ui.measure = px && tm.isSet ? &tm : null;
        ui.logTracks = inspecting;
        if (page == Page.stats)
            ui.expectMsg!(model.StatsMsg);
        else
            ui.expectMsg!Q9Msg;
        cast(void) ui.frame(Env(), build(*ui, s.w, s.h));
        const t1 = MonoTime.currTime;
        ui.layOut(s.w, s.h);
        const t2 = MonoTime.currTime;
        list.clear();
        ui.paint(list, clock.nowMs);
        ui.commitStore();
        built = true;
        lower(tm, px, scene);
        const t3 = MonoTime.currTime;

        FrameReport r;
        r.nodes = cast(uint) ui.nodeCount;
        r.buildNs = (t1 - t0).total!"nsecs";
        r.layoutNs = (t2 - t1).total!"nsecs";
        r.paintNs = (t3 - t2).total!"nsecs";
        r.animating = ui.anim.liveGhosts(clock.nowMs) > 0 || page == Page.flip || animatingFlip(clock.nowMs);
        return r;
    }

    private bool animatingFlip(int now) => false;

    // ── lowering ────────────────────────────────────────────────────────────

    private static Rgba fg(Slot s) @safe pure nothrow @nogc
    {
        final switch (s)
        {
            case Slot.none, Slot.body: return 0xd8dae5ff;
            case Slot.heading: return 0xffffffff;
            case Slot.dim: return 0x8f93a8ff;
            case Slot.code: return 0xc3e88dff;
            case Slot.accent: return 0x82aaffff;
            case Slot.controlOn: return 0x4caf50ff;
            case Slot.sunken: return 0x9a9aaaff;
            case Slot.knob: return 0xeeeeeeff;
            case Slot.border: return 0x5c6178ff;
            case Slot.surface: return 0xd8dae5ff;
            case Slot.event: return 0xffffffff;
            case Slot.grid: return 0x3a3e50ff;
            case Slot.caret: return 0xffcc00ff;
            case Slot.track: return 0x44485aff;
            case Slot.thumb: return 0x80859cff;
            case Slot.spaceMargin: return 0xe49a2cff;  // rgba(228, 154, 44): the demo's margin borders
            case Slot.spacePadding: return 0xa9439aff; // rgba(169, 67, 154): its padding borders
        }
    }

    private static Rgba bg(Slot s) @safe pure nothrow @nogc
    {
        switch (s)
        {
            case Slot.surface: return 0x2a2e3eff;
            case Slot.sunken: return 0x15161dff;
            case Slot.controlOn: return 0x2e7d32ff;
            case Slot.event: return 0x3d5a80ff;
            case Slot.accent: return 0x82aaffff;
            default: return fg(s);
        }
    }

    private void lower(ref const TextMeasure tm, bool px, ref Scene scene)
    {
        foreach (ref op; list.ops[])
        {
            const a = op.alpha;
            const b = Box(op.x, op.y, op.w, op.h);
            final switch (op.kind)
            {
                case OpKind.rect:
                    scene.fill(b, withAlpha(bg(op.slot), a), op.node);
                    break;
                case OpKind.frame:
                    scene.stroke(b, withAlpha(fg(Slot.border), a), 1, op.node);
                    break;
                case OpKind.line:
                    scene.line(op.x, op.y, op.w, op.h, withAlpha(fg(op.slot), a));
                    break;
                case OpKind.clipPush:
                    scene.pushClip(b);
                    break;
                case OpKind.clipPop:
                    scene.popClip();
                    break;
                case OpKind.caret:
                    scene.fill(Box(op.x, op.y, px ? 2 : 1, op.h), fg(Slot.caret), op.node);
                    break;
                case OpKind.image:
                    scene.fill(b, 0x30344aff, op.node);
                    break;
                case OpKind.text:
                    lowerText(op, tm, px, scene);
                    break;
            }
        }
        // the focus ring: the core draws none
        if (focusId)
        {
            const n = nodeOf(focusId);
            if (n.isSet && ui.shown(n))
            {
                const r = ui.rectOf(n);
                scene.stroke(px ? Box(r.x - 2, r.y - 2, r.w + 4, r.h + 4) : Box(r.x, r.y, r.w, r.h),
                    0xffcc00ff, px ? 2 : 1);
            }
        }
        // the inspector's tags and guides
        foreach (i; 0 .. cast(uint) ui.nodeCount)
        {
            const n = Node(i);
            const ref r = (*ui)[n];
            if (!ui.shown(n) || r.w <= 0 || r.h <= 0)
                continue;
            const inset = Box(r.x + r.pad.l + r.border, r.y + r.pad.t + r.border,
                r.w - r.pad.l - r.pad.r - 2 * r.border, r.h - r.pad.t - r.pad.b - 2 * r.border);
            scene.tag(i, r.id, Box(r.x, r.y, r.w, r.h), inset, r.childCount > 1 ? r.gap : 0);
            if (r.kind == Kind.text)
            {
                const base = r.y + ui.textBaseline(n);
                scene.guide(GuideKind.baseline, r.x, base, r.x + r.w, base, i);
            }
            // a flow box's gaps: between consecutive in-flow children (a custom
            // layout's are its own business; a grid's come from its tracks)
            if (r.gap > 0 && r.ext == none && (r.dir == Dir.row || r.dir == Dir.column))
            {
                bool have;
                Rect prev;
                foreach (c; ui.kidsOf(n))
                {
                    const k = Node(c);
                    if ((*ui)[k].floating || !ui.shown(k))
                        continue;
                    const kr = ui.rectOf(k);
                    if (have)
                    {
                        if (r.dir == Dir.row && kr.x > prev.x + prev.w)
                            scene.put(waist.SceneOp(waist.OpCode.guide, GuideKind.gap, x: prev.x + prev.w, y: inset.y,
                                w: kr.x - prev.x - prev.w, h: inset.h, node: i));
                        else if (r.dir == Dir.column && kr.y > prev.y + prev.h)
                            scene.put(waist.SceneOp(waist.OpCode.guide, GuideKind.gap, x: inset.x, y: prev.y + prev.h,
                                w: inset.w, h: kr.y - prev.y - prev.h, node: i));
                    }
                    prev = kr;
                    have = true;
                }
            }
        }
        const log = ui.trackLog;
        for (size_t at; at < log.length; )
        {
            const n = Node(cast(uint) log[at++]);
            const ref r = (*ui)[n];
            const ox = r.x + r.pad.l + r.border, oy = r.y + r.pad.t + r.border;
            const nc = log[at++];
            const cols = log[at .. at + 2 * nc];
            at += 2 * nc;
            const nr = log[at++];
            const rowsT = log[at .. at + 2 * nr];
            at += 2 * nr;
            at += 2; // gaps
            const top = oy, bottom = oy + (nr ? rowsT[2 * nr - 2] + rowsT[2 * nr - 1] : r.h);
            const left = ox, right = ox + (nc ? cols[2 * nc - 2] + cols[2 * nc - 1] : r.w);
            // the gutters between tracks
            foreach (k; 1 .. nc)
            {
                const g0 = cols[2 * k - 2] + cols[2 * k - 1], g1 = cols[2 * k];
                if (g1 > g0)
                    scene.put(waist.SceneOp(waist.OpCode.guide, GuideKind.gap, x: ox + g0, y: top, w: g1 - g0,
                        h: bottom - top, node: n.index));
            }
            foreach (k; 1 .. nr)
            {
                const g0 = rowsT[2 * k - 2] + rowsT[2 * k - 1], g1 = rowsT[2 * k];
                if (g1 > g0)
                    scene.put(waist.SceneOp(waist.OpCode.guide, GuideKind.gap, x: left, y: oy + g0, w: right - left,
                        h: g1 - g0, node: n.index));
            }
            foreach (k; 0 .. nc)
            {
                scene.guide(GuideKind.track, ox + cols[2 * k], top, ox + cols[2 * k], bottom, n.index);
                scene.guide(GuideKind.track, ox + cols[2 * k] + cols[2 * k + 1], top,
                    ox + cols[2 * k] + cols[2 * k + 1], bottom, n.index);
            }
            foreach (k; 0 .. nr)
            {
                scene.guide(GuideKind.track, left, oy + rowsT[2 * k], right, oy + rowsT[2 * k], n.index);
                scene.guide(GuideKind.track, left, oy + rowsT[2 * k] + rowsT[2 * k + 1], right,
                    oy + rowsT[2 * k] + rowsT[2 * k + 1], n.index);
            }
        }
    }

    private void lowerText(ref const DrawOp op, ref const TextMeasure tm, bool px, ref Scene scene)
    {
        const isNode = op.node != none && op.node < ui.nodeCount;
        const s = op.lit.length ? op.lit : isNode ? ui.textOf(Node(op.node)) : "";
        if (!s.length || op.w <= 0)
            return;
        const colour = withAlpha(fg(op.slot), op.alpha);
        const r = isNode ? &(*ui)[Node(op.node)] : null;
        const font64 = r !is null && r.kind == Kind.text ? r.font64 : 0;
        if (px && font64 > 0 && tm.isSet)
        {
            const lineH = ui.textLineHeight(Node(op.node));
            const base64 = ui.textBaseline(Node(op.node)) * 64;
            scene.pushClip(Box(op.x, op.y, op.w, op.h));
            if (r.nowrap || (op.ellipsis && op.h <= lineH))
            {
                // one line, cut with "…" when it does not fit
                const fits = waist.maxContent64(tm, s, font64) <= op.w * 64;
                scene.text(op.x, op.y, base64, fits ? s : cutToFit(tm, s, font64, op.w * 64), font64, colour,
                    op.node, !fits);
            }
            else
            {
                int line;
                wrapLines(tm, s, font64, op.w * 64, (LineSpan l) @trusted {
                    const y = op.y + line++ * lineH;
                    if (y < op.y + op.h)
                        scene.text(op.x, y, base64, s[l.from .. l.to], font64, colour, op.node);
                });
            }
            scene.popClip();
            return;
        }
        // cells: one code point a cell, the core's breaking
        const words = r !is null && r.words;
        const nowrap = r is null || r.nowrap || op.h <= 1;
        if (nowrap)
        {
            const fits = waist.codePoints(s) <= op.w;
            scene.text(op.x, op.y, 0, fits ? s : cutCells(s, op.w), 64, colour, op.node, !fits && op.ellipsis);
            return;
        }
        int line;
        eachCellLine(s, op.w, words, (scope const(char)[] l) @trusted {
            if (line < op.h)
                scene.text(op.x, op.y + line, 0, l, 64, colour, op.node);
            line++;
        });
    }

    // The longest prefix of `s` that fits `max64` with "…" after it, and the "…".
    private static const(char)[] cutToFit(ref const TextMeasure tm, const(char)[] s, int size64, int max64)
    {
        static char[512] buf;
        const ell = tm.advance64("…", size64);
        size_t j;
        for (size_t i; i < s.length; )
        {
            const k = nextCodePoint(s, i);
            if (tm.advance64(s[0 .. k], size64) + ell > max64)
                break;
            j = i = k;
        }
        const n = j < buf.length - 3 ? j : buf.length - 3;
        buf[0 .. n] = s[0 .. n];
        buf[n .. n + 3] = "…";
        return buf[0 .. n + 3].idup;
    }

    private static const(char)[] cutCells(const(char)[] s, int w)
    {
        if (w <= 1)
            return "…";
        size_t i;
        foreach (_; 0 .. w - 1)
            if (i < s.length)
                i = nextCodePoint(s, i);
        return (s[0 .. i] ~ "…").idup;
    }

    // The core's cell breaking: at spaces (`words`), else every `w` code points.
    private static void eachCellLine(const(char)[] s, int w, bool words,
        scope void delegate(scope const(char)[]) sink)
    {
        if (!words)
        {
            for (size_t i; i < s.length; )
            {
                size_t j = i;
                foreach (_; 0 .. w)
                    if (j < s.length)
                        j = nextCodePoint(s, j);
                sink(s[i .. j]);
                i = j;
            }
            return;
        }
        size_t from = size_t.max, to;
        int at;
        eachWordSpan(s, (size_t a, size_t b) @trusted {
            int n = cast(int) waist.codePoints(s[a .. b]);
            if (from != size_t.max && at + 1 + n <= w)
            {
                to = b;
                at += 1 + n;
                return;
            }
            if (from != size_t.max)
                sink(s[from .. to]);
            from = a;
            while (n > w) // an over-long word breaks anywhere
            {
                size_t j = from;
                foreach (_; 0 .. w)
                    j = nextCodePoint(s, j);
                sink(s[from .. j]);
                from = j;
                n -= w;
            }
            to = b;
            at = n;
        });
        if (from != size_t.max)
            sink(s[from .. to]);
    }

    // ── the inspector's and the dump's questions ────────────────────────────

    /// A node's description for the inspector's hover card.
    void describe(uint i, scope void delegate(const(char)[]) sink)
    {
        import std.format : format;
        if (i >= ui.nodeCount)
            return;
        const ref r = (*ui)[Node(i)];
        sink(format("#%s id %016x  %s%s", i, r.id, r.kind, ui.roleOf(Node(i)) != Role.none
            ? format(" (%s)", ui.roleOf(Node(i))) : ""));
        sink(format("rect %s,%s %sx%s   fit %sx%s%s", r.x, r.y, r.w, r.h, r.fitW, r.fitH,
            r.provisional ? " (provisional)" : ""));
        sink(format("w: %s %s   h: %s %s", r.wMode, r.wValue, r.hMode, r.hValue));
        sink(format("pad %s %s %s %s  border %s  gap %s  dir %s", r.pad.l, r.pad.t, r.pad.r, r.pad.b,
            r.border, r.gap, r.dir));
        if (r.kind == Kind.text)
            sink(format("text %s%s%s%s: \"%s\"", r.font64 ? format("%.2f px", r.font64 / 64.0) : "in cells", r.words ? " words" : "",
                r.nowrap ? " nowrap" : "", r.truncated ? " truncated" : "",
                ui.textOf(Node(i)).length > 40 ? ui.textOf(Node(i))[0 .. 40] ~ "…" : ui.textOf(Node(i))));
        if (r.container)
            sink(format("container, basis width %s", r.basisW));
        if (r.hidden)
            sink("hidden by its parent's layout");
    }

    /// The frame's layout as JSON: every node's border box, absolute and
    /// relative to its parent, and its tree path.
    void dumpLayout(scope void delegate(const(char)[]) sink)
    {
        import std.format : format;
        sink("[");
        foreach (i; 0 .. cast(uint) ui.nodeCount)
        {
            const ref r = (*ui)[Node(i)];
            const px = r.parent == none ? 0 : (*ui)[Node(r.parent)].x;
            const py = r.parent == none ? 0 : (*ui)[Node(r.parent)].y;
            sink(format(`%s{"i":%s,"path":"%s","parent":%s,"kind":"%s","x":%s,"y":%s,"w":%s,"h":%s,"rx":%s,"ry":%s,"shown":%s}`,
                i ? "," : "", i, pathOf(i), r.parent == none ? -1 : cast(int) r.parent, r.kind,
                r.x, r.y, r.w, r.h, r.x - px, r.y - py, ui.shown(Node(i))));
        }
        sink("]");
    }

    /// The node at tree path `path` ("0/2/1": child indices from the root's
    /// children), or uint.max.
    uint nodeAt(scope const(char)[] path)
    {
        import std.algorithm : splitter;
        import std.conv : to;
        if (!ui.nodeCount)
            return uint.max;
        uint n = 0;
        if (path.length)
            foreach (part; path.splitter('/'))
            {
                const k = ui.kidsOf(Node(n));
                const j = part.to!uint;
                if (j >= k.length)
                    return uint.max;
                n = k[j];
            }
        return n;
    }

    /// Node `i`'s border box, and its parent's (the surface's for the root).
    Box rectOf(uint i)
    {
        const r = ui.rectOf(Node(i));
        return Box(r.x, r.y, r.w, r.h);
    }

    /// ditto
    Box parentRect(uint i)
    {
        const p = (*ui)[Node(i)].parent;
        return p == none ? Box(0, 0, ui.surface.w, ui.surface.h) : rectOf(p);
    }

    /// Node `i`'s tree path.
    string pathOf(uint i)
    {
        import std.conv : to;
        string p;
        for (uint n = i; (*ui)[Node(n)].parent != none; n = (*ui)[Node(n)].parent)
        {
            const parent = (*ui)[Node(n)].parent;
            foreach (j, c; ui.kidsOf(Node(parent)))
                if (c == n)
                    p = j.to!string ~ (p.length ? "/" ~ p : "");
        }
        return p;
    }
}
