/**
The ui-primitives prototype (`../ui-primitives/`) behind the waist: its
Stats pane (pure and hybrid widgets), its settings page and its custom
layouts, on its own core, unchanged.

This core is cell-only: it measures a code point a cell and has no pixel
backend, so it asks nothing of `TextMeasure` and lays out in cells on both
arms (the window draws the cells in the cell font). It is the smallest adapter
the waist allows: build, lay out, paint, lower the `DrawOp`s, tag the nodes.
*/
module adapter;

import core.time : MonoTime;
import std.sumtype : match;

import sparkles.input : Event, Key, KeyEvent, PointerAction, PointerButton, PointerEvent, WheelEvent;

import waist : Box, Clock, FrameReport, PageInfo, Rgba, Scene, TextMeasure, Unit, nextCodePoint;
static import waist;

import uicore;
import model;
static import layouts;
static import views_pure, views_hybrid;

private enum uint none = uint.max;

private enum Page : ubyte { statsPure, statsHybrid, settings, clock, timeline, calendar }

private static immutable PageInfo[] pageList = [
    PageInfo("stats", "The Stats pane, on the pure widget library (box + text)", [Unit.cells]),
    PageInfo("stats-hybrid", "The Stats pane, on the hybrid library (backend-drawn toggles and fields)", [Unit.cells]),
    PageInfo("settings", "The settings page: a scroll view and a virtual list", [Unit.cells]),
    PageInfo("clock", "Custom layout (a)+(c): a clock face", [Unit.cells]),
    PageInfo("timeline", "Custom layout (a): a timeline with lanes", [Unit.cells]),
    PageInfo("calendar", "Custom layout (a): a day calendar", [Unit.cells]),
];

private immutable MemberRow[] memberRows = () {
    MemberRow[] r;
    foreach (i; 0 .. 1000)
    {
        import std.format : format;
        r ~= MemberRow(format("row%06d", i), format("value-%06d", i));
    }
    return r;
}();

private static immutable layouts.Event[5] tlEvents = [layouts.Event(0, 10, "a"), layouts.Event(5, 20, "b"),
    layouts.Event(12, 15, "long label"), layouts.Event(16, 18, "d"), layouts.Event(21, 30, "c")];
private static immutable layouts.CalEvent[5] calEvents = [layouts.CalEvent(0, 540, 600, "Standup"),
    layouts.CalEvent(0, 570, 660, "Review"), layouts.CalEvent(0, 630, 690, "Pairing"),
    layouts.CalEvent(0, 720, 780, "Lunch"), layouts.CalEvent(1, 540, 600, "Planning")];

/// The ui-primitives prototype, as the viewer hosts it.
struct Proto
{
    enum string name = "primitives";
    static const(PageInfo)[] pages() @safe pure nothrow @nogc => pageList;

    private Ui* ui;
    private DrawList list;
    private Page page;
    private bool built;
    private Stats stats = Stats(true, 300);
    private Settings settings;

    bool open(string name)
    {
        foreach (i, p; pageList)
            if (p.name == name)
            {
                page = cast(Page) i;
                ui = new Ui;
                built = false;
                settings.flags = [true, false, true, false, true, false, false, true];
                settings.numbers = [4, 13, 120, 300, 1000, 80, 30, 8];
                settings.name = "sparkles";
                return true;
            }
        return false;
    }

    private Node build(ref Ui ui, int w)
    {
        const ids = IdsView(false, "", memberRows[0 .. 40]);
        final switch (page)
        {
            case Page.statsPure: return views_pure.statsPane(ui, stats, ids);
            case Page.statsHybrid: return views_hybrid.statsPane(ui, stats, ids);
            case Page.settings: return views_pure.settingsPage(ui, settings, IdsView(false, "", memberRows));
            case Page.clock: return layouts.clockFace(ui, hour: 3);
            case Page.timeline: return layouts.timelineView(ui, tlEvents, 0, 30, w > 4 ? w - 4 : 1);
            case Page.calendar: return layouts.calendarView(ui, calEvents, w > 4 ? w - 4 : 1, 2);
        }
    }

    private void press(Node t)
    {
        if (!t.isSet || !(*ui)[t].msg.isSet)
            return;
        if (page == Page.statsPure || page == Page.statsHybrid)
            ui.dispatch!StatsMsg(t, (StatsMsg m) @trusted {
                m.match!((ToggleHash _) { stats.hashOnEdit = !stats.hashOnEdit; }, (_) {});
            });
        else if (page == Page.settings)
            ui.dispatch!SettingsMsg(t, (SettingsMsg m) @trusted {
                m.match!((ToggleFlag f) { settings.flags[f.index] = !settings.flags[f.index]; }, (_) {});
            });
    }

    FrameReport frame(in waist.Surface s, scope const(Event)[] evs, in Clock clock, ref const TextMeasure tm,
        ref Scene scene)
    {
        if (built)
            foreach (ref e; evs)
                e.match!(
                    (PointerEvent p) {
                        if (p.action == PointerAction.press && p.button == PointerButton.left)
                            press(ui.pressTarget(p.pos.x, p.pos.y));
                    },
                    (WheelEvent w) {
                        // the nearest scroll view under the pointer
                        for (uint i = ui.hitTest(w.pos.x, w.pos.y).index; i != none && i < ui.nodeCount;
                            i = (*ui)[Node(i)].parent)
                            if ((*ui)[Node(i)].kind == Kind.scrollView || (*ui)[Node(i)].kind == Kind.virtualList)
                            {
                                ref st = ui.store.put((*ui)[Node(i)].id);
                                st.scrollY = st.scrollY + 3 * w.dy < 0 ? 0 : st.scrollY + 3 * w.dy;
                                break;
                            }
                    },
                    (_) {});
        const t0 = MonoTime.currTime;
        ui.reset();
        final switch (page)
        {
            case Page.statsPure, Page.statsHybrid: ui.expectMsg!StatsMsg; break;
            case Page.settings: ui.expectMsg!SettingsMsg; break;
            case Page.clock, Page.timeline, Page.calendar: ui.expectMsg!(layouts.CustomMsg); break;
        }
        cast(void) ui.frame(Env(), build(*ui, s.w));
        const t1 = MonoTime.currTime;
        ui.layOut(s.w, s.h);
        const t2 = MonoTime.currTime;
        list.clear();
        ui.paint(list);
        ui.commitStore();
        built = true;
        lower(scene);
        const t3 = MonoTime.currTime;
        return FrameReport(false, cast(uint) ui.nodeCount, (t1 - t0).total!"nsecs", (t2 - t1).total!"nsecs",
            (t3 - t2).total!"nsecs");
    }

    private static Rgba colour(Slot s, bool background) @safe pure nothrow @nogc
    {
        switch (s)
        {
            case Slot.heading: return 0xffffffff;
            case Slot.dim: return 0x8f93a8ff;
            case Slot.accent: return 0x82aaffff;
            case Slot.controlOn: return background ? 0x2e7d32ff : 0x4caf50ff;
            case Slot.sunken: return background ? 0x15161dff : 0x9a9aaaff;
            case Slot.knob: return 0xeeeeeeff;
            case Slot.border: return 0x5c6178ff;
            case Slot.surface: return background ? 0x2a2e3eff : 0xd8dae5ff;
            case Slot.thumb: return 0x80859cff;
            case Slot.caret: return 0xffcc00ff;
            default: return background ? 0x30344aff : 0xd8dae5ff;
        }
    }

    private void lower(ref Scene scene)
    {
        foreach (ref op; list.ops[])
        {
            const b = Box(op.x, op.y, op.w, op.h);
            final switch (op.kind)
            {
                case OpKind.rect: scene.fill(b, colour(op.slot, true), op.node); break;
                case OpKind.frame: scene.stroke(b, colour(Slot.border, false), 1, op.node); break;
                case OpKind.line: scene.line(op.x, op.y, op.w, op.h, colour(op.slot, false)); break;
                case OpKind.clipPush: scene.pushClip(b); break;
                case OpKind.clipPop: scene.popClip(); break;
                case OpKind.caret: scene.fill(Box(op.x, op.y, 1, 1), colour(Slot.caret, true), op.node); break;
                case OpKind.image: scene.fill(b, 0x30344aff, op.node); break;
                case OpKind.text:
                    const t = op.lit.length ? op.lit
                        : op.node < ui.nodeCount ? ui.textOf(Node(op.node)) : "";
                    // a code point a cell, cut every `w` cells (the core's wrap)
                    int line;
                    for (size_t i; i < t.length && line < (op.h > 0 ? op.h : 1); line++)
                    {
                        size_t j = i;
                        foreach (_; 0 .. op.w > 0 ? op.w : 1)
                            if (j < t.length)
                                j = nextCodePoint(t, j);
                        scene.text(op.x, op.y + line, 0, t[i .. j], 64, colour(op.slot, false), op.node);
                        i = j;
                    }
                    break;
            }
        }
        foreach (i; 0 .. cast(uint) ui.nodeCount)
        {
            const ref r = (*ui)[Node(i)];
            if (r.w <= 0 || r.h <= 0)
                continue;
            scene.tag(i, r.id, Box(r.x, r.y, r.w, r.h), Box(r.x + r.pad.l + r.border, r.y + r.pad.t + r.border,
                r.w - r.pad.l - r.pad.r - 2 * r.border, r.h - r.pad.t - r.pad.b - 2 * r.border), r.gap);
        }
    }

    void describe(uint i, scope void delegate(const(char)[]) sink)
    {
        import std.format : format;
        if (i >= ui.nodeCount)
            return;
        const ref r = (*ui)[Node(i)];
        sink(format("#%s id %016x  %s", i, r.id, r.kind));
        sink(format("rect %s,%s %sx%s   fit %sx%s", r.x, r.y, r.w, r.h, r.fitW, r.fitH));
        sink(format("w: %s %s   h: %s %s   pad %s %s %s %s  gap %s", r.wMode, r.wValue, r.hMode, r.hValue,
            r.pad.l, r.pad.t, r.pad.r, r.pad.b, r.gap));
    }
}
