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

/// What the demo holds of a left press in flight, dropped: the press ended
/// somewhere it never saw, or the window lost the pointer or its focus.
void forgetPress(ref GalleryState s) pure nothrow @nogc
{
    s.overlayPressItem = size_t.max;
    s.overlayButtonArmed = false;
    s.overlayPressSpent = false;
    s.overlayPressInDemo = false;
    s.overlayOutside = typeof(s.overlayOutside).init;
}

/// The press cancelled — the window lost the pointer or its focus — with
/// the demo's dock told too: a pane or a divider may hold the capture of a
/// press whose release will never come, and it lets go only on a release.
void cancelPress(ref GalleryState s)
{
    if (s.overlayPressInDemo)
        cast(void) s.overlayDock.handle(cast(const) Event(PointerEvent(
            action: PointerAction.release, button: PointerButton.left, pos: Point(-1, -1))));
    forgetPress(s);
}

/// A frame was painted: a menu opened before it is on screen now, and a
/// press can be told inside it from outside (`DSM9`). The shell calls it
/// from its paint, never from a pointer event's rebuild of the view.
void painted(ref GalleryState s) pure nothrow @nogc
{
    s.overlayMenuFresh = false;
}

/// Ditto, with what the frame showed: whether the menu was in it, which a
/// menu on another page, or one whose anchor scrolled away, is not.
void painted(ref GalleryState s, in WidgetTree tree, in Frame[] frames)
{
    painted(s);
    const inFrame = cast(bool) overlayArena(tree, frames).idOf(menuNodeKey);
    s.overlayMenuShown = s.overlayMenuOpen && inFrame;
    s.overlayMenuHidden = s.overlayMenuOpen && !inFrame;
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

/// The menu item under `pos` on the given frame, `size_t.max` for none. A
/// menu opened since the last paint has no items yet: the tree is rebuilt
/// for each event, but the reader still sees what was under it.
private size_t menuItemAt(in GalleryState s, in WidgetTree tree, in Frame[] frames, Point pos)
{
    // An item the reader cannot see is not pressed: the menu opened since
    // the last paint, or that paint hid it.
    if (!s.overlayMenuOpen || s.overlayMenuFresh || s.overlayMenuHidden)
        return size_t.max;
    const hit = hitAt(hoverTargets(tree, frames), pos.x + 0.5f, pos.y + 0.5f);
    foreach (i, _; menuItems)
        if (hit != 0 && hit == s.hitOf(menuKey, i))
            return i;
    return size_t.max;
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

    // The item a left press began on, wherever it began: a press on the
    // prose dragged onto an item and released there chooses nothing.
    size_t pressItem = size_t.max;
    if (p.button == PointerButton.left && p.action == PointerAction.press)
        s.overlayPressItem = menuItemAt(s, tree, frames, p.pos);
    else if (p.button == PointerButton.left && p.action == PointerAction.release)
    {
        pressItem = s.overlayPressItem;
        s.overlayPressItem = size_t.max;
    }
    // A pointer that left the window cancels its press, here as in the
    // shell, wherever the leave says it was: the release that comes back
    // chooses nothing and toggles nothing.
    if (p.action == PointerAction.leave)
        cancelPress(s);
    // Outside the demo is the page's, except the menu once painted, which
    // may hang past it (flipped above a trigger near the window's foot),
    // and the release of a press that began here, wherever it lands.
    // A menu the last paint did not show — opened since, or hidden by it —
    // is not yet on screen: the reader sees what is under it.
    const unseen = s.overlayMenuFresh || s.overlayMenuHidden;
    const menuAt = arena.idOf(menuNodeKey);
    const inDemo = area.width > 0 && area.contains(p.pos);
    // Only once painted: before that the reader sees what is under it.
    const onMenuRect = menuAt && !unseen && arena[menuAt].rect.contains(p.pos);
    const isRelease = p.button == PointerButton.left && p.action == PointerAction.release;
    if (p.button == PointerButton.left && p.action == PointerAction.press)
        s.overlayPressInDemo = inDemo || onMenuRect;
    const ours = isRelease && s.overlayPressInDemo;
    if (isRelease)
        s.overlayPressInDemo = false;
    if (!inDemo && !onMenuRect && !ours)
    {
        // A press out here is the page's: what the demo kept of an earlier
        // one goes, or a release would act on a press that ended long ago.
        if (p.button == PointerButton.left && p.action == PointerAction.press)
            forgetPress(s);
        return false;
    }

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
            // A press before the menu is painted is on what the reader sees
            // instead, never outside the menu (`DSM9`), even if the paint
            // comes before its release.
            s.overlayOutside = s.overlayOutside.pressed(onMenu || onButton || unseen);
            // A press on the button is the button's: its release elsewhere,
            // on an item included, activates nothing.
            s.overlayPressSpent = onButton;
            if (onButton)
                return true;
            // The press that will dismiss the menu is the menu's from its
            // down edge (`DSM5`): the dock never sees it, so it never grabs
            // a divider whose release the close then swallows.
            if (s.overlayMenuOpen && !onMenu && !unseen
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
    // Not before it is painted: until then the reader sees what is under it.
    const menu = unseen ? typeof(arena.idOf(menuNodeKey)).init : arena.idOf(menuNodeKey);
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
    // A click is a press and its release both on the demo: one that ends
    // past it only completes the pane's gesture, and one that began past
    // it is no click of the demo's.
    if (p.action == PointerAction.release && p.button == PointerButton.left
        && ours && (inDemo || onMenuRect))
    {
        s.overlayClickPane = r.pane;
        s.overlayClickItem = size_t.max;
        if (r.pane == filesPane)
        {
            const i = menuItemAt(s, tree, frames, p.pos);
            if (i != size_t.max && i == pressItem)
            {
                s.overlayClickItem = i;
                closeMenu(s, DismissReason.application);
            }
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

    // A menu hanging past the demo (flipped above a trigger near the
    // window's foot) still takes its clicks: the demo ends above the item.
    auto cut = layout(tree, Constraints(maxW: s.contentWidth));
    foreach (i, ref node; tree.nodes)
        if (node.hitId == s.hitOf(areaKey))
            cut[i].rect.size.height = item.y - area.y;
    assert(!rectOf(tree, cut, s.hitOf(areaKey)).contains(at));
    s.overlayMenuOpen = true; // the click below closed it; the tree still has it
    // Not yet painted, the reader sees the page there: the demo takes nothing.
    s.overlayMenuFresh = true;
    s.overlayClickPane = previewPane;
    press.pos = at;
    release.pos = at;
    handlePointer(s, press, tree, cut);
    handlePointer(s, release, tree, cut);
    assert(s.overlayClickPane == previewPane, "a menu not yet on screen took the click");
    forgetPress(s);
    s.overlayMenuFresh = false;
    s.overlayClickItem = size_t.max;
    assert(handlePointer(s, press, tree, cut));
    assert(handlePointer(s, release, tree, cut));
    assert(s.overlayClickItem == 1, "an item past the demo");
    // The prose above pressed, released on that part of the menu: the demo
    // never had the press, so its readout keeps the last click (marked
    // here, so a release that chose the item again would show) and the
    // menu stays open.
    s.overlayMenuOpen = true;
    s.overlayClickPane = previewPane;
    s.overlayClickItem = size_t.max;
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(area.x, area.y - 1)), tree, cut);
    handlePointer(s, release, tree, cut);
    assert(s.overlayClickPane == previewPane && s.overlayClickItem == size_t.max,
        "a press it never had");
    assert(s.overlayMenuOpen, "nor does it close the menu");

    // A press on the preview cancelled (the window lost focus) leaves the
    // dock no capture: once the menu opens, a click on it over the preview
    // is the menu's.
    s.overlayMenuOpen = false;
    s.overlayMenuFresh = false;
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: below), tree, frames);
    cancelPress(s);
    const trigger = rectOf(tree, frames, s.hitOf(buttonKey));
    foreach (a; [PointerAction.press, PointerAction.release])
        handlePointer(s, PointerEvent(action: a, button: PointerButton.left,
            pos: Point(trigger.x, trigger.y)), tree, frames);
    assert(s.overlayMenuOpen);
    painted(s);
    s.overlayClickPane = previewPane;
    s.overlayClickItem = size_t.max;
    handlePointer(s, press, tree, frames);
    handlePointer(s, release, tree, frames);
    assert(s.overlayClickPane == filesPane && s.overlayClickItem == 1, "no stale capture");

    // A paint shows the menu only if the frame has it: its anchor scrolled
    // out of view, layout hides it, and window deactivation leaves it be.
    s.overlayMenuOpen = true;
    auto scrolled = layout(tree, Constraints(maxW: s.contentWidth));
    foreach (i, ref node; tree.nodes)
        if (node.key == menuNodeKey)
            scrolled[i].overlayHidden = true;
    painted(s, tree, scrolled);
    assert(!s.overlayMenuShown, "its anchor scrolled away");
    // Scrolled back by an event before the next paint: the item the press
    // lands on was not on screen, so the click chooses nothing.
    s.overlayClickItem = size_t.max;
    s.overlayClickPane = filesPane;
    handlePointer(s, press, tree, frames);
    handlePointer(s, release, tree, frames);
    assert(s.overlayClickItem == size_t.max, "an item the last paint hid");
    assert(s.overlayClickPane == previewPane, "the preview under it, which the reader saw");
    painted(s, tree, frames);
    assert(s.overlayMenuShown && !s.overlayMenuHidden);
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

    // A press on the prose outside the demo, dragged onto an item and
    // released there, chooses nothing: the item never had the press.
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(area.x, area.y + area.height + 1)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: Point(item.x, item.y)), tree, frames);
    assert(s.overlayMenuOpen && s.overlayClickItem != 2, "a release alone chooses no item");

    // A press on one item released on another chooses neither.
    const firstItem = rectOf(tree, frames, s.hitOf(menuKey, 0));
    s.overlayClickItem = size_t.max;
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(firstItem.x, firstItem.y)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: Point(item.x, item.y)), tree, frames);
    assert(s.overlayMenuOpen && s.overlayClickItem == size_t.max, "a different item's press");

    // A press on the item, the pointer out of the window and back, and a
    // release on the same item: the leave cancelled the press.
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(item.x, item.y)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.leave, pos: Point(-1, -1)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: Point(item.x, item.y)), tree, frames);
    assert(s.overlayMenuOpen && s.overlayClickItem == size_t.max, "a press the leave cancelled");

    // With the menu shut: the trigger pressed and released over the prose
    // below, then the prose pressed and released over the trigger. Neither
    // is a click on the trigger, so it stays shut.
    s.overlayMenuOpen = false;
    frame();
    const prose = Point(area.x, area.y + area.height + 1);
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(button.x, button.y)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: prose), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: prose), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: Point(button.x, button.y)), tree, frames);
    assert(!s.overlayMenuOpen, "a release over the trigger opened it from a finished press");
    // A leave, at the trigger as Wayland reports it, cancels its press.
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(button.x, button.y)), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.leave, pos: Point(button.x, button.y)),
        tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: Point(button.x, button.y)), tree, frames);
    assert(!s.overlayMenuOpen, "a leave cancelled the trigger's press");

    // With the menu open: the preview pressed and released over the prose
    // is a click outside the menu, and closes it, wherever it lands; the
    // prose's own click afterwards, released on the preview, is nothing.
    click(Point(button.x, button.y));
    painted(s);
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: preview), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: prose), tree, frames);
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.outsidePress,
        "a click outside the menu that ends past the demo");
    click(Point(button.x, button.y));
    painted(s);
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: prose), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: preview), tree, frames);
    assert(s.overlayMenuOpen, "a press past the demo released inside it closes nothing");

    // With it shut, the preview pressed and released over the prose: the
    // pane's gesture ends, but no click is recorded.
    s.overlayMenuOpen = false;
    frame();
    s.overlayClickPane = 0;
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: preview), tree, frames);
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: prose), tree, frames);
    assert(s.overlayClickPane == 0, "a release past the demo is no click");
    s.overlayMenuOpen = true;

    // A press the demo spent, then one on the prose: that click is the
    // page's, release and all.
    s.overlayPressSpent = true;
    assert(!handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: prose), tree, frames));
    assert(!handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: prose), tree, frames), "the prose's release is the prose's");
    s.overlayMenuOpen = false;
    click(Point(button.x, button.y)); // open again, for what follows
    painted(s);
    frame();

    // Choosing an item closes it.
    click(Point(item.x, item.y));
    assert(!s.overlayMenuOpen && s.overlayMenuClosed == DismissReason.application);
    assert(s.overlayClickItem == 2);

    // Reopened but not yet painted: a click where an item will be is on
    // what the reader still sees, so it chooses nothing.
    click(Point(button.x, button.y));
    assert(s.overlayMenuOpen && s.overlayMenuFresh);
    s.overlayClickItem = size_t.max;
    click(Point(item.x, item.y));
    assert(s.overlayMenuOpen && s.overlayClickItem == size_t.max, "an unpainted item");
    // Where it will hang over the preview, the preview the reader sees.
    click(Point(area.x + filesCols + 3, item.y));
    assert(s.overlayMenuOpen && s.overlayClickPane == previewPane, "the preview under it");
    painted(s);
    click(Point(item.x, item.y));
    assert(!s.overlayMenuOpen && s.overlayClickItem == 2, "painted, it is chosen");

    // Reopened, a press on the preview before the paint and its release
    // after it: the press was on what the reader saw, never outside.
    click(Point(button.x, button.y));
    assert(s.overlayMenuOpen && s.overlayMenuFresh);
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: preview), tree, frames);
    painted(s);
    frame();
    handlePointer(s, PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: preview), tree, frames);
    assert(s.overlayMenuOpen, "a press from before the paint closes nothing");

    // A frame older than the open lacks the menu: that is no anchor gone,
    // and the next frame shows it.
    s.overlayMenuOpen = false;
    frame(); // built shut
    s.overlayMenuOpen = true;
    assert(!overlayArena(tree, frames).idOf(menuNodeKey), "precondition: the frame has no menu");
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
