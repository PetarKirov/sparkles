/// The scrollbars and the pointer over the editor, recorded (`FXU14`, `FXU15`).
module bars_test;

import std.array : split;
import std.conv : text;
import std.string : indexOf;

import sparkles.base.term_control : PointerShape;
import sparkles.input : Event, PointerAction, PointerButton, PointerEvent, Point;
import sparkles.ui.geometry : Size;
import std.typecons : tuple;

import sparkles.ui.geometry : Constraints;
import sparkles.ui.layout : layout;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui.widget : Widget, WidgetKind, WidgetTree;
import sparkles.input : WheelEvent;
import sparkles.ui_app.host : RunConfig;
import sparkles.ui_app.record : RecordingHost;
import sparkles.ui_app.run_app : runAppRecorded;

import sparkles.fileset_tools.evaluate : Root;
import explorer : ExplorerApp;
import render : renderFrame;

private enum screen = Size(100, 24);

private ExplorerApp* longTree()
{
    import std.format : format;

    string literal;
    foreach (i; 0 .. 300)
        literal ~= format("f%02d.txt = x\n", i);
    return new ExplorerApp(Root(literal: literal, name: "t"), "**");
}

private auto run(ref ExplorerApp app, Event[] script)
    => runAppRecorded(app, RunConfig.init, script, (ref RecordingHost h) @safe { h.size = screen; });

private Event at(PointerAction action, Point p, PointerButton button = PointerButton.none)
    => Event(PointerEvent(action, button, p));

/// FXU14: a long tree draws a bar sized to it, and dragging its thumb to the
/// bottom scrolls the tree to its end.
@("fileset_explorer.FXU14.treeBar")
@system unittest
{
    auto app = longTree();
    RecordingHost h;
    h.size = screen;
    const t = app.view(h);
    bool found;
    foreach (ref n; t.nodes)
        if (n.kind == WidgetKind.scrollbar && n.hitId == app.hitIds.find(ExplorerApp.barsHitKey)[ExplorerApp.Bar.tree])
        {
            found = true;
            assert(n.barContent == app.tv.rows.length && n.barViewport == app.tv.bodyRows,
                text(n.barContent, "/", n.barViewport, " for ", app.tv.rows.length, "/", app.tv.bodyRows));
        }
    assert(found, "the tree draws its bar");

    run(*app, null);
    const r = app.barRect(ExplorerApp.Bar.tree);
    assert(r.height == app.tv.bodyRows && r.width == 1, text(r));
    run(*app, [at(PointerAction.press, Point(r.x, r.y), PointerButton.left),
        at(PointerAction.drag, Point(r.x, r.y + r.height + 3), PointerButton.left),
        at(PointerAction.release, Point(r.x, r.y + r.height + 3), PointerButton.left)]);
    assert(app.tv.top == app.tv.rows.length - app.tv.bodyRows,
        text(app.tv.top, " of ", app.tv.rows.length - app.tv.bodyRows));
    assert(app.tv.sel == 0, "the bar leaves the cursor where it was");
}

/// FXU15: the I-beam over the query, a hand over a tab and over a tree row
/// tree; a click on the query puts the caret under it.
@("fileset_explorer.FXU15.pointerOverTheEditor")
@system unittest
{
    auto app = longTree();
    run(*app, null);
    const q = app.queryArea;
    assert(q.height > 0, "the query's lines are drawn");
    Point help;
    foreach (y, line; renderFrame(*app, "", screen).split('\n'))
        if (line.indexOf("Help") >= 0 && help == Point.init)
        {
            import std.utf : count;

            help = Point(cast(int) line[0 .. line.indexOf("Help")].count, cast(int) y);
        }
    const r = app.barRect(ExplorerApp.Bar.tree);
    auto rec = run(*app, [at(PointerAction.move, Point(q.x + 3, q.y)), at(PointerAction.move, help),
        at(PointerAction.move, Point(r.x - 5, r.y + 2))]);
    assert(rec.shapes == [PointerShape.text, PointerShape.pointer], text("a tree row is a hand too: ", rec.shapes));

    // The fifth column: past the two-cell prompt, before the third character.
    run(*app, [at(PointerAction.press, Point(q.x + 4, q.y), PointerButton.left),
        at(PointerAction.release, Point(q.x + 4, q.y), PointerButton.left)]);
    assert(app.query.state.selection.primary.head == 2, text(app.query.state.selection.primary.head));
}

// ---- `SCV14`, `INP29`: every bar is one axis, and every element a shape ----

// A window's target: it paints between rows. The recorder's own is a
// terminal's, which cannot.
private struct PixelHost
{
    RecordingHost rec;
    alias rec this;

    TargetCapabilities target() const @safe pure nothrow @nogc
    {
        auto t = rec.target;
        t.subCellScroll = true;
        return t;
    }
}

// One frame of `app` on `h`: its view, laid out on the screen, and painted.
private WidgetTree frame(H)(ref ExplorerApp app, ref H h)
{
    auto t = app.view(h);
    auto frames = layout(t, Constraints(h.size.width, h.size.height));
    app.paint(h, t, frames);
    return t;
}

// The tree's bar node in `t`.
private const(Widget) treeBar(ref ExplorerApp app, in WidgetTree t)
{
    foreach (ref n; t.nodes)
        if (n.kind == WidgetKind.scrollbar && n.hitId == app.hitIds.find(ExplorerApp.barsHitKey)[ExplorerApp.Bar.tree])
            return n;
    assert(false, "the tree draws its bar");
}

// `script` into `app` on `h`, a frame after each event, then `settle` more.
private WidgetTree drive(H)(ref ExplorerApp app, ref H h, Event[] script, int settle = 0)
{
    h.size = screen;
    auto t = frame(app, h);
    foreach (e; script)
    {
        app.handle(h, e);
        t = frame(app, h);
    }
    foreach (_; 0 .. settle)
        t = frame(app, h);
    return t;
}

/// SCV14: on a target that paints between rows a wheel notch glides: one
/// frame in, the tree is a fraction past a row and its thumb slides with
/// it; on a terminal the same notch steps whole rows at once.
@("fileset_explorer.SCV14.aNotchGlidesInAWindowAndStepsInATerminal")
@system unittest
{
    auto window = longTree();
    PixelHost px;
    drive(*window, px, null);
    const r = window.barRect(ExplorerApp.Bar.tree);
    const notch = Event(WheelEvent(dy: 1, pos: Point(r.x - 5, r.y + 2)));
    const mid = drive(*window, px, [notch]);
    assert(window.treeScroll.motion.frac > 0, text(window.treeScroll.motion.pos));
    assert(treeBar(*window, mid).barOffsetFrac > 0, "the thumb slides by the pixel");
    drive(*window, px, null, 60);
    assert(window.tv.top == ExplorerApp.notchRows && window.treeScroll.motion.frac == 0);

    auto terminal = longTree();
    RecordingHost cell;
    const stepped = drive(*terminal, cell, [notch]);
    assert(terminal.tv.top == ExplorerApp.notchRows && terminal.treeScroll.motion.frac == 0,
        "a terminal steps at once");
    assert(treeBar(*terminal, stepped).barOffsetFrac == 0);
}

/// SCV14: a trackpad's lifted fingers fling the tree on in a window; a
/// terminal, which cannot ease, stops where they lifted.
@("fileset_explorer.SCV14.liftedFingersFling")
@system unittest
{
    Event[] swipe(Point at)
    {
        Event[] s = [Event(WheelEvent(precise: true, fdy: 0.5f, begins: true, pos: at))];
        foreach (_; 0 .. 5)
            s ~= Event(WheelEvent(precise: true, fdy: 0.5f, pos: at));
        return s ~ Event(WheelEvent(precise: true, ends: true, pos: at));
    }
    auto window = longTree();
    PixelHost px;
    drive(*window, px, null);
    const r = window.barRect(ExplorerApp.Bar.tree);
    const at = Point(r.x - 5, r.y + 2);
    foreach (e; swipe(at))
        window.handle(px, e);
    const lifted = window.treeScroll.motion.pos;
    assert(window.treeScroll.motion.active, "the lift flings");
    drive(*window, px, null, 5);
    assert(window.treeScroll.motion.pos > lifted, "and the fling carries the tree on");

    auto terminal = longTree();
    RecordingHost cell;
    drive(*terminal, cell, null);
    foreach (e; swipe(at))
        terminal.handle(cell, e);
    assert(!terminal.treeScroll.motion.active);
}

/// SCV14, INP29: under the pointer the tree's bar widens and lights, and
/// wants the vertical resize shape; held, it is pressed and keeps the shape
/// wherever the pointer goes; let go and left, it narrows and nothing stays.
@("fileset_explorer.SCV14.theBarHoversAndHolds")
@system unittest
{
    import sparkles.ui.style : InteractionState;

    auto app = longTree();
    RecordingHost h;
    drive(*app, h, null);
    const r = app.barRect(ExplorerApp.Bar.tree);
    const onBar = Point(r.x, r.y + 1), offBar = Point(r.x - 5, r.y + 1);
    const easing = drive(*app, h, [at(PointerAction.move, onBar)]);
    const ep = treeBar(*app, easing).barExpandPercent;
    assert(ep > 0 && ep < 100, text("it eases open, not snaps: ", ep));
    const hovered = drive(*app, h, null, 5);
    const hb = treeBar(*app, hovered);
    assert(hb.barExpandPercent > 0 && hb.barTrackLit && hb.states.has(InteractionState.hover),
        text(hb.barExpandPercent));
    assert(h.shapes[$ - 1] == PointerShape.nsResize);

    const held = drive(*app, h, [at(PointerAction.press, onBar, PointerButton.left),
        at(PointerAction.drag, offBar, PointerButton.left)]);
    assert(treeBar(*app, held).states.has(InteractionState.pressed), "held, its pressed colours");
    assert(h.shapes[$ - 1] == PointerShape.nsResize, "held off the bar, it keeps the shape");

    const let = drive(*app, h, [at(PointerAction.release, offBar, PointerButton.left),
        at(PointerAction.move, Point(0, screen.height - 1))], 60);
    const lb = treeBar(*app, let);
    assert(lb.barExpandPercent == 0 && !lb.barTrackLit && lb.states.empty, text(lb.barExpandPercent));
    assert(h.shapes[$ - 1] == PointerShape.default_);
}

/// INP29: each kind of element names its shape — the query's lines the
/// I-beam, a tab and a tree row the hand, a bar the resize arrows, the key
/// hints nothing.
@("fileset_explorer.INP29.eachElementItsShape")
@system unittest
{
    auto app = longTree();
    RecordingHost h;
    drive(*app, h, null);
    const q = app.queryArea;
    const r = app.barRect(ExplorerApp.Bar.tree);
    Point help;
    foreach (y, line; renderFrame(*app, "", screen).split('\n'))
        if (line.indexOf("Help") >= 0 && help == Point.init)
        {
            import std.utf : count;

            help = Point(cast(int) line[0 .. line.indexOf("Help")].count, cast(int) y);
        }
    const cases = [
        tuple(Point(q.x + 3, q.y), PointerShape.text),
        tuple(help, PointerShape.pointer),
        tuple(Point(r.x - 5, r.y + 2), PointerShape.pointer),
        tuple(Point(r.x, r.y + 2), PointerShape.nsResize),
        tuple(Point(1, screen.height - 1), PointerShape.default_),
    ];
    foreach (c; cases)
    {
        drive(*app, h, [at(PointerAction.move, c[0])]);
        assert(h.shapes.length && h.shapes[$ - 1] == c[1], text(c[0], ": ", h.shapes));
    }
}

/// SEL12: a press anywhere on the query's lines, past the line's end
/// included, anchors a selection that a drag extends.
@("fileset_explorer.SEL12.aPressOnTheQueryStartsASelection")
@system unittest
{
    auto app = longTree();
    RecordingHost h;
    drive(*app, h, null);
    const q = app.queryArea;
    drive(*app, h, [at(PointerAction.press, Point(q.x + 30, q.y), PointerButton.left),
        at(PointerAction.drag, Point(q.x + 2, q.y), PointerButton.left),
        at(PointerAction.release, Point(q.x + 2, q.y), PointerButton.left)]);
    const s = app.query.state.selection.primary;
    assert(s.anchor == 2 && s.head == 0, text(s.anchor, "..", s.head));
}
