module review_geometry_oracles;

import std.format : format;
import q9_a : virtualRows;
import q9_model;
import uicore;

private void frame(Ui* ui, ref DrawList list, int w, int h, scope Node delegate(ref Ui) @safe build, int now = 0) @safe
{
    ui.reset();
    ui.expectMsg!Q9Msg;
    cast(void) ui.frame(Env(), build(*ui));
    ui.layOut(w, h);
    list.clear();
    ui.paint(list, now);
    ui.commitStore();
}

@("review.geometry.emptyListWithStaleSelection") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    frame(ui, list, 20, 10, (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
        u.virtualRows(rows: null, surfaceH: 10, selected: 42)));
}

@("review.geometry.anchorOffsetAfterWidthChange") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    VRow[50] rows;
    foreach (i, ref row; rows)
        row = VRow(i + 1, i == 10 ? "abcdefghijklmnopqrstuvwxyzabcdefghijklmn" : "x");
    const listId = Ui.childId(Ui.childId(0, 0), 0);
    ui.store.put(listId).anchorIdx = 10;
    ui.store.put(listId).anchorOff = 30;
    foreach (w; [2, 100])
    {
        frame(ui, list, w, 10, (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
            u.virtualRows(rows: rows[], surfaceH: 10)));
        const n = Node(ui.kidsOf(Node(0))[0]);
        int visible;
        foreach (k; ui.kidsOf(n)[0 .. $ - 1])
            visible += ui.shown(Node(k));
        assert(visible > 0, format("resize to %s: expected visible rows, got %s", w, visible));
    }
}

@("review.geometry.flipPointerMatchesVisibleButton") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    int x = 0;
    foreach (now; [0, 1000])
    {
        frame(ui, list, 40, 10, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
            u.box(layout: Lay(w: Sizing.fixed(4), h: Sizing.fixed(1)), bg: Slot.surface,
                floating: Floating(active: true, x: cast(short) x), animKey: 77,
                onPress: u.on(Q9Msg(PressItem(77))))), now);
        bool paintedAtOrigin;
        foreach (op; list.ops[])
            paintedAtOrigin |= op.kind == OpKind.rect && op.x == 0 && op.y == 0 && op.w == 4;
        assert(paintedAtOrigin);
        assert(ui.pressTarget(0, 0).isSet, format("at %s ms, painted at x=0 but x=0 has no press target", now));
        x = 20;
    }
}

@("review.geometry.hiddenFocusCannotDispatch") @safe
unittest
{
    import q9_a : overflowToolbar;
    auto ui = new Ui;
    DrawList list;
    Node focused;
    immutable Item[2] items = [Item(1, "alpha"), Item(2, "beta")];
    foreach (w; [30, 5])
    {
        frame(ui, list, w, 10, (ref Ui u) => u.box(layout: Lay(h: Sizing.grow, w: Sizing.grow), children:
            u.overflowToolbar(items: items[])));
        const bar = Node(ui.kidsOf(Node(0))[0]);
        focused = Node(ui.kidsOf(bar)[1]);
        if (w == 5)
            assert(!ui.shown(focused));
        bool delivered;
        ui.dispatch!Q9Msg(focused, (Q9Msg msg) { delivered = true; });
        assert(delivered == (w == 30), format("focused button at width %s: delivered=%s", w, delivered));
    }
}

@("review.geometry.clippedAnchorCannotActivateOverlay") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    frame(ui, list, 20, 10, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        u.box(layout: Lay(w: Sizing.fixed(8), h: Sizing.fixed(1)), scroll: Scroll(y: true), children:
            u.box(layout: Lay(w: Sizing.fixed(6), h: Sizing.fixed(2))),
            u.box(layout: Lay(w: Sizing.fixed(6), h: Sizing.fixed(1)), children:
                u.box(layout: Lay(w: Sizing.fixed(6), h: Sizing.fixed(1)), floating: Floating(active: true, overlay: true),
                    bg: Slot.surface, onPress: u.on(Q9Msg(PressItem(5))))))));
    assert(!ui.pressTarget(0, 3).isSet, "an overlay attached to a fully clipped trigger answered outside the scrollport");
}

@("review.geometry.duplicateKeysCannotShareState") @safe
unittest
{
    auto ui = new Ui;
    DrawList list;
    immutable int[2] repeated = [7, 7];
    frame(ui, list, 20, 10, (ref Ui u) => u.box(children: repeated[].toUi(u).mapKeyed!(k => k, k => u.box())));
    const children = ui.kidsOf(Node(0));
    assert((*ui)[Node(children[0])].id != (*ui)[Node(children[1])].id, "two sibling keys alias the element store");
}
