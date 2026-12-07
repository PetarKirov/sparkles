/**
The Overlays page (`POP8`): the anchored-overlay layer, exercised where it
earns its keep — a dropdown that hangs out of the pane it was written in.

The files pane is narrow; its actions menu is wider and hangs over the
divider into the preview. Layout places the menu against its button and
paints it above both panes. The page reports the painted menu to the dock as
a top layer, so the click that lands on the part over the preview still goes
to the files pane, whose menu it is. Without that, the dock would find the
pane by its rect and hand the click to the preview.

The menu also closes the way a menu does (`DSM1`): its button toggles it, a
click that begins and ends outside it closes it and is spent doing so
(`DSM4`, `DSM5`), and choosing an item closes it. Every close goes through
one evaluator, and the page shows the reason it returned (`DSM2`).
*/
module pages.overlays_page;

import sparkles.input : Event, Point, PointerAction, PointerButton, PointerEvent;
import sparkles.ui.components.dock : Axis, DockContainer, DockKind, DockLayout,
    PaneId, RouteKind, TopLayer;
import sparkles.ui.geometry : Insets, Rect, SizeSpec;
import sparkles.ui.hit_ids : HitKey;
import sparkles.ui.layout : Frame;
import sparkles.ui.overlay : Align, DismissInput, dismissal, DismissReason, menuDismissal,
    OpenCause, OverlayBand, overlayArena, OverlaySpec, placementCause, Side;
import sparkles.ui.state : hitAt, hoverTargets;
import sparkles.ui.style : BorderStyle, Decoration, Slot, TextStyle;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
import kit;
import scrollbars : rectOf;
import state : GalleryState, hitOf;

@safe:

/// The demo's panes.
enum PaneId filesPane = 1, previewPane = 2;

/// The demo's height in cells, and the files pane's width: narrower than the
/// menu, which is the point.
enum int demoRows = 8, filesCols = 14;

/// The menu's items, in order.
immutable string[] menuItems = ["rename", "duplicate", "move to trash"];

/// The demo area's hit key — its origin, as on the Dock page — and the menu
/// items' block (`INP27`).
enum HitKey areaKey = HitKey("gallery.overlays.area");
/// ditto
enum HitKey menuKey = HitKey("gallery.overlays.menu");
/// ditto — the menu's own key, which finds its record in the arena.
enum size_t menuNodeKey = 0x0E_7A_11;
/// ditto — the button the menu hangs from, which toggles it.
enum HitKey buttonKey = HitKey("gallery.overlays.button");

/// The page's `claimHits` hook.
void claimHits(ref GalleryState s) pure nothrow @nogc
{
    s.hits.block(areaKey);
    s.hits.block(menuKey, menuItems.length);
    s.hits.block(buttonKey);
}

/// A frame was painted: a menu opened before it is on screen now, and a
/// press can be told inside it from outside (`DSM9`). The shell calls it
/// from its paint, never from a pointer event's rebuild of the view.
void painted(ref GalleryState s) pure nothrow @nogc
{
    s.overlayMenuFresh = false;
}

/**
The one way the menu closes (`DSM1`): the cause through the menu's policy,
the reason the plan names kept for the readout (`DSM2`). Answers whether it
closed. A mandatory cause closes it whatever the policy says.
*/
bool closeMenu(ref GalleryState s, DismissReason cause) pure nothrow @nogc
{
    if (!s.overlayMenuOpen)
        return false;
    const plan = dismissal(menuDismissal, DismissInput(cause, openedThisFrame: s.overlayMenuFresh));
    if (!plan.close)
        return false;
    s.overlayMenuOpen = false;
    s.overlayMenuClosed = plan.reason;
    return true;
}

/// The words the readout uses for a reason.
string reasonName(DismissReason r) pure nothrow @nogc
{
    final switch (r)
    {
        case DismissReason.none: return "—";
        case DismissReason.closeRequest: return "close request";
        case DismissReason.outsidePress: return "outside press";
        case DismissReason.triggerToggled: return "its button again";
        case DismissReason.hoverExit: return "the pointer left";
        case DismissReason.focusLeft: return "focus left";
        case DismissReason.windowDeactivated: return "the window lost focus";
        case DismissReason.pointerLeftWindow: return "the pointer left the window";
        case DismissReason.anchorGone: return "its anchor is gone";
        case DismissReason.unplaceable: return "no room to place it";
        case DismissReason.application: return "an item was chosen";
    }
}

private DockLayout demoLayout()
{
    DockLayout l;
    const f = l.addLeaf(filesPane, extent: filesCols, minExtent: 8);
    const p = l.addLeaf(previewPane);
    l.root = l.addSplit(Axis.x, [f, p]);
    return l;
}

private void ensure(ref GalleryState s)
{
    if (!s.overlayDock.layout.nodes.length)
        s.overlayDock.layout = demoLayout();
    s.overlayDock.arrange(Rect(0, 0, s.contentWidth, demoRows));
}

/// The view: total over a default state, like every page.
uint view(ref Builder b, in GalleryState s)
{
    if (s.overlayDock.layout.nodes.length)
        return viewWith(b, s.overlayDock, s);
    DockContainer fresh;
    fresh.layout = demoLayout();
    fresh.arrange(Rect(0, 0, s.contentWidth, demoRows));
    return viewWith(b, fresh, s);
}

private uint viewWith(ref Builder b, in DockContainer c, in GalleryState s)
{
    const w = s.contentWidth;

    uint[] body_;
    body_ ~= heading(b, "Overlays · anchored, out of flow, on top");
    body_ ~= spacer(b);
    body_ ~= para(b,
        "A popup is written as a child of what it hangs off. Layout takes it "
        ~ "out of its parent's flow and places it against the parent; the "
        ~ "display list paints it after everything else, outside every clip "
        ~ "it was written inside; and the hit list puts it last, so it wins "
        ~ "the cells it covers.", w);
    body_ ~= spacer(b);

    // The two panes, side by side, under one hit id at the container's origin;
    // the files pane as wide as the arrangement says (a divider drag moves it).
    int filesExtent = filesCols;
    foreach (ref n; c.layout.nodes)
        if (n.kind == DockKind.leaf && n.pane == filesPane && n.extent > 0)
            filesExtent = n.extent;
    uint[] panes = [
        filesBox(b, s, filesExtent),
        divider(b),
        previewBox(b),
    ];
    const arrangement = b.add(Widget(kind: WidgetKind.row, children: panes,
        width: SizeSpec.grow(), height: SizeSpec.fixed(demoRows),
        hitId: s.hitOf(areaKey)));
    body_ ~= section(b, "a menu wider than its pane", [arrangement]);
    body_ ~= spacer(b);

    const clicked = s.overlayClickPane == filesPane ? "the files pane"
        : s.overlayClickPane == previewPane ? "the preview pane" : "nothing yet";
    body_ ~= section(b, "the last click", [
        kv(b, "went to", clicked, 16, Slot.chromeAccent),
        kv(b, "item", s.overlayClickItem < menuItems.length
            ? menuItems[s.overlayClickItem] : "—", 16),
        kv(b, "menu", s.overlayMenuOpen ? "open" : "closed", 16),
        kv(b, "last closed by", reasonName(s.overlayMenuClosed), 16, Slot.chromeAccent),
    ]);
    body_ ~= spacer(b);

    body_ ~= section(b, "the bands, bottom to top", [
        kv(b, "adorn", "decoration over content: the dock's drop hint", 16, Slot.docs),
        kv(b, "popup", "menus, dropdowns, dialogs; the dismissal stack", 16, Slot.docs),
        kv(b, "hint", "tooltips and hover cards", 16, Slot.docs),
        kv(b, "notify", "notifications, clickable over a modal", 16, Slot.docs),
    ]);
    body_ ~= spacer(b);
    body_ ~= para(b,
        "The dock finds a pane by its rect, so the part of the menu over the "
        ~ "preview would be the preview's. This page tells the dock where the "
        ~ "menu painted; the dock tests that first, and the click goes to the "
        ~ "files pane.", w);

    return b.add(Widget(kind: WidgetKind.column, children: body_));
}

private uint filesBox(ref Builder b, in GalleryState s, int extent)
{
    uint[] items;
    foreach (i, item; menuItems)
        items ~= b.add(Widget(kind: WidgetKind.text, text: item, slot: Slot.code,
            width: SizeSpec.grow(), hitId: s.hitOf(menuKey, i)));
    const menu = b.add(Widget(
        kind: WidgetKind.popup,
        children: [b.add(Widget(kind: WidgetKind.column, children: items,
            width: SizeSpec.grow()))],
        slot: Slot.surface,
        paintBackground: true,
        padding: Insets.all(1),
        width: SizeSpec.fixed(22),
        decoration: Decoration(borderWidth: Insets.all(1), borderStyle: BorderStyle.solid,
            borderSlot: Slot.border, borderRadius: 4, shadow: true, arrow: true),
        overlay: OverlaySpec(band: OverlayBand.popup, side: Side.bottom,
            alignment: Align.start, cause: OpenCause.activate),
        key: menuNodeKey,
    ));
    uint[] buttonKids = [label(b, s.overlayMenuOpen ? "▾ actions" : "▸ actions",
        Slot.chromeAccent)];
    if (s.overlayMenuOpen)
        buttonKids ~= menu;
    const button = b.add(Widget(kind: WidgetKind.row, children: buttonKids,
        hitId: s.hitOf(buttonKey)));
    return b.add(Widget(
        kind: WidgetKind.panel,
        children: [b.add(Widget(kind: WidgetKind.column, children: [
            label(b, "files", Slot.gutter, TextStyle(bold: true)),
            button,
        ]))],
        slot: Slot.surface,
        paintBackground: true,
        clipX: true,
        width: SizeSpec.fixed(extent > 0 ? extent : filesCols),
        height: SizeSpec.fixed(demoRows),
    ));
}

private uint previewBox(ref Builder b)
    => b.add(Widget(
        kind: WidgetKind.panel,
        children: [b.add(Widget(kind: WidgetKind.column, children: [
            label(b, "preview", Slot.gutter, TextStyle(bold: true)),
            label(b, "the neighbouring pane", Slot.muted),
        ]))],
        slot: Slot.surfaceBase,
        width: SizeSpec.grow(),
        height: SizeSpec.fixed(demoRows),
    ));

private uint divider(ref Builder b)
{
    auto cells = new uint[](demoRows);
    foreach (ref c; cells)
        c = b.add(Widget(kind: WidgetKind.glyph, glyph: '│', slot: Slot.border));
    return b.add(Widget(kind: WidgetKind.column, children: cells));
}

/**
A pointer event over the demo: the page reports the menu the last frame
painted to the dock as a top layer (`LYR5`), lets the dock route the event,
and records where a completed click went and which item it hit.
*/
bool handlePointer(ref GalleryState s, in PointerEvent p, in WidgetTree tree,
    in Frame[] frames)
{
    ensure(s);
    // The demo container stands for the host's window: outside it is the
    // gallery's own chrome (the page list), which a menu in a demo must not
    // take a click from, so the outside test is scoped to the container.
    const area = rectOf(tree, frames, s.hitOf(areaKey));

    // The host's half of the rung: where its panes' overlays painted, in the
    // container's cells. The menu is the files pane's.
    const arena = overlayArena(tree, frames);

    // The mandatory closes (`DSM1`). The button the menu hangs from missing
    // from the frame is an anchor gone (`DSM8`); a menu the frame lacks is
    // not, since that frame may predate the open, or its anchor may have
    // scrolled away, which hides it. A menu placement refused is
    // unplaceable.
    if (s.overlayMenuOpen && rectOf(tree, frames, s.hitOf(buttonKey)).width <= 0)
        closeMenu(s, DismissReason.anchorGone);
    if (const id = arena.idOf(menuNodeKey))
        if (arena[id].refused)
            closeMenu(s, placementCause(arena[id].refused));
    if (area.width <= 0 || !area.contains(p.pos))
        return false;

    // The button toggles it; a click that begins and ends outside both
    // closes it, and a menu spends that click (`DSM4`, `DSM5`).
    if (p.button == PointerButton.left
        && (p.action == PointerAction.press || p.action == PointerAction.release))
    {
        const hit = hitAt(hoverTargets(tree, frames), p.pos.x + 0.5f, p.pos.y + 0.5f);
        const menuId = arena.idOf(menuNodeKey);
        const onMenu = menuId && arena[menuId].rect.contains(p.pos);
        const onButton = hit != 0 && hit == s.hitOf(buttonKey) && !onMenu;
        if (p.action == PointerAction.press)
        {
            s.overlayButtonArmed = onButton;
            s.overlayOutside = s.overlayOutside.pressed(onMenu || onButton);
            // A press on the button is the button's: its release elsewhere,
            // on an item included, activates nothing.
            s.overlayPressSpent = onButton;
            if (onButton)
                return true;
            // The press that will dismiss the menu is the menu's from its
            // down edge (`DSM5`): the dock never sees it, so it never grabs
            // a divider whose release the close then swallows.
            if (s.overlayMenuOpen && !onMenu && !s.overlayMenuFresh
                && !menuDismissal.passOutsidePress)
                return s.overlayPressSpent = true;
        }
        else
        {
            const armed = s.overlayButtonArmed;
            s.overlayButtonArmed = false;
            // A press the dock took (the menu was new, or passes outside
            // presses) keeps its release: the dock may hold a grab on it.
            const pressSpent = s.overlayPressSpent;
            s.overlayPressSpent = false;
            s.overlayOutside = s.overlayOutside.released(onMenu || onButton);
            if (onButton && armed)
            {
                if (!closeMenu(s, DismissReason.triggerToggled))
                {
                    s.overlayMenuOpen = true;
                    s.overlayMenuFresh = true;
                }
                return true;
            }
            if (s.overlayOutside.fired && s.overlayMenuOpen)
            {
                const plan = dismissal(menuDismissal, DismissInput(DismissReason.outsidePress,
                    openedThisFrame: s.overlayMenuFresh));
                if (closeMenu(s, DismissReason.outsidePress) && !plan.passThrough
                    && pressSpent)
                    return true;
            }
            // The release of an outside press the menu spent is the menu's
            // wherever it lands: dragged onto an item, it activates none.
            if (pressSpent)
                return true;
        }
    }
    TopLayer[1] layers;
    size_t n;
    const menu = arena.idOf(menuNodeKey);
    if (menu)
    {
        const r = arena[menu].rect;
        layers[n++] = TopLayer(filesPane, Rect(r.x - area.x, r.y - area.y, r.width, r.height));
    }
    s.overlayDock.paintedTopLayers(layers[0 .. n]);

    PointerEvent q = p;
    q.pos = Point(p.pos.x - area.x, p.pos.y - area.y);
    const r = s.overlayDock.handle(cast(const) Event(q));
    if (r.kind != RouteKind.pane)
        return r.kind != RouteKind.none;
    if (p.action == PointerAction.release && p.button == PointerButton.left)
    {
        s.overlayClickPane = r.pane;
        s.overlayClickItem = size_t.max;
        if (r.pane == filesPane)
        {
            const hit = hitAt(hoverTargets(tree, frames), p.pos.x + 0.5f, p.pos.y + 0.5f);
            foreach (i, item; menuItems)
                if (hit != 0 && hit == s.hitOf(menuKey, i))
                    s.overlayClickItem = i;
            if (s.overlayClickItem != size_t.max)
                closeMenu(s, DismissReason.application);
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// The page's whole point, asserted on its own tree: the menu hangs past the
/// files pane, and a click on that part reaches the files pane and its item.
@("ui_gallery.pages.overlaysMenuTakesTheClickPastItsPane")
@safe unittest
{
    import sparkles.ui.geometry : Constraints, Size;
    import sparkles.ui.layout : layout;

    GalleryState s;
    s.surface = Size(100, 40);
    claimHits(s);
    ensure(s);
    auto b = Builder();
    auto tree = b.finish(view(b, s));
    const frames = layout(tree, Constraints(maxW: s.contentWidth));

    const area = rectOf(tree, frames, s.hitOf(areaKey));
    const item = rectOf(tree, frames, s.hitOf(menuKey, 1));
    import std.conv : text;
    assert(item.x + item.width > area.x + filesCols + 1, text("the menu hangs past the divider: ",
        item, " in ", area, " at width ", s.contentWidth));

    const at = Point(area.x + filesCols + 3, item.y);
    PointerEvent press = PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: at);
    PointerEvent release = press;
    release.action = PointerAction.release;
    assert(handlePointer(s, press, tree, frames));
    assert(handlePointer(s, release, tree, frames));
    assert(s.overlayClickPane == filesPane, "the menu's pane, not the one under it");
    assert(s.overlayClickItem == 1, "duplicate");

    // Below the menu, the preview is the preview's.
    const below = Point(area.x + filesCols + 3, area.y + demoRows - 1);
    press.pos = below;
    release.pos = below;
    handlePointer(s, press, tree, frames);
    handlePointer(s, release, tree, frames);
    assert(s.overlayClickPane == previewPane && s.overlayClickItem == size_t.max);
}

/// Every close the page can produce, each with the reason the evaluator
/// returned (`DSM1`, `DSM2`): the button again, an outside click (spent:
/// the preview never sees it), a drag out of the menu (not a close), a
/// chosen item, and the mandatory anchor-gone a policy cannot refuse.
@("ui_gallery.pages.overlaysMenuCloseReasons")
@safe unittest
{
    import sparkles.ui.geometry : Constraints, Size;
    import sparkles.ui.layout : layout;

    GalleryState s;
    s.surface = Size(100, 40);
    claimHits(s);
    ensure(s);
    WidgetTree tree;
    Frame[] frames;
    void frame()
    {
        auto b = Builder();
        tree = b.finish(view(b, s));
        frames = layout(tree, Constraints(maxW: s.contentWidth));
    }
    void click(Point at)
    {
        frame();
        handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
            pos: at), tree, frames);
        handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
            pos: at), tree, frames);
    }

    frame();
    const area = rectOf(tree, frames, s.hitOf(areaKey));
    const button = rectOf(tree, frames, s.hitOf(buttonKey));
    const item = rectOf(tree, frames, s.hitOf(menuKey, 2));
    const preview = Point(area.x + area.width - 2, area.y + demoRows - 1);
    assert(s.overlayMenuOpen && button.width > 0);

    // The button again.
    click(Point(button.x, button.y));
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.triggerToggled);
    click(Point(button.x, button.y));
    assert(s.overlayMenuOpen, "and it reopens");
    click(preview);
    assert(s.overlayMenuOpen, "a click before it was ever painted is no outside press (`DSM9`)");
    painted(s);

    // A click outside closes it, and a menu spends that click.
    s.overlayClickPane = 0;
    click(preview);
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.outsidePress);
    assert(s.overlayClickPane == 0, "the preview never saw the click that closed the menu");
    click(preview);
    assert(s.overlayClickPane == previewPane, "with the menu shut, the next one is the preview's");

    // A press that began on the menu and ended outside is a drag, not a close.
    click(Point(button.x, button.y));
    painted(s);
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(item.x, item.y)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: preview), tree, frames);
    assert(s.overlayMenuOpen, "began inside");

    // Choosing an item closes it.
    click(Point(item.x, item.y));
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.application);
    assert(s.overlayClickItem == 2);

    // A frame older than the open lacks the menu: that is no anchor gone,
    // and the next frame shows it.
    frame(); // built shut
    s.overlayMenuOpen = true;
    handlePointer(s, PointerEvent(action: PointerAction.move, pos: preview), tree, frames);
    assert(s.overlayMenuOpen, "a stale frame closes nothing");

    // The button it hangs from gone from the frame: mandatory (`DSM8`).
    auto other = Builder();
    auto bare = other.finish(other.add(Widget(kind: WidgetKind.text, text: "another view")));
    handlePointer(s, PointerEvent(action: PointerAction.move, pos: preview), bare, layout(bare));
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.anchorGone);

    // Placement refused it: unplaceable, though the menu's policy holds no
    // such bit (`DSM1`). Layout's half, setting the flag, is
    // `overlay.arena.recordsRefusedPlacement`; this is the page's.
    s.overlayMenuOpen = true;
    frame();
    {
        const id = overlayArena(tree, frames).idOf(menuNodeKey);
        assert(id && !overlayArena(tree, frames)[id].refused, "the menu fits here");
        frames[overlayArena(tree, frames)[id].node].overlayRefused = true;
    }
    handlePointer(s, PointerEvent(action: PointerAction.move, pos: preview), tree, frames);
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.unplaceable);
    s.overlayMenuOpen = true;
    assert(!closeMenu(s, DismissReason.hoverExit) && s.overlayMenuOpen,
        "a cause outside the policy leaves it open");
}
