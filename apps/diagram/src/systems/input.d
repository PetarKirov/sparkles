/**
The input system (`IXN1`–`IXN6`): free functions over $(MREF world) and
$(MREF camera).

Every behaviour the pointer or keyboard can provoke is one of these functions
mutating a $(LREF World) (and its camera). The component's `handle` is a thin
adapter that builds an $(LREF InputView) from the host and calls
$(LREF systemInput) — so a scripted test asserts on $(B one) struct, and no
system keeps a little state of its own (`WLD4`, `DIA6`).

$(B Capture owns the drag.) The toolkit's $(REF CaptureState, sparkles,ui,state)
is the arbitration; $(LREF World.capture) is the same fact in the board's
vocabulary. A press that starts a create / marquee / move / pan / minimap scrub
captures, every subsequent motion and the release go to that owner wherever the
pointer strays, and the release frees both (`IXN1`).

$(B Settings) sits above the context menu (`GRD9` / `IXN1`): **Settings…**
opens the settings pane, Esc closes it — first step of the dismissal chain
(`IXN6`).

$(B Context menu) sits above every other layer (`IXN1` / `IXN5`): RMB opens it,
a click on an item runs it, a click outside or Esc closes it — first step of
the dismissal chain (`IXN6`).
*/
module systems.input;

import sparkles.input : Event, Gesture, GestureEvent, InputCapabilities, isDismiss,
    Key, KeyAction, KeyEvent, match, Mods, PointerAction, PointerButton,
    PointerEvent, PointerShape, WheelEvent;
import sparkles.ui.geometry : Point, Rect, Size;
import sparkles.ui.pointer_affordance : Affordance, shapeOf;
import sparkles.ui.state : CaptureState;
import sparkles.ui_app.backend : Backend;

import camera : Camera, contentBounds, fitContent, scaleBase, minimapDivisor,
    minimapToWorld;
import keymap : DiagramCommand, DiagramContext;
import lantern : ltnStep = step, StepKind;

import world : Capture, editKey, Entity, liveBounds, noEntity, Tool, World;

/// Toolkit capture ids — one per $(LREF Capture) owner, non-zero (`STM11`).
enum size_t capCreate = 1;
enum size_t capMarquee = 2;
enum size_t capMove = 3;
enum size_t capPan = 4;
enum size_t capMinimap = 5;

/// Wheel / pinch notch as a percent of the current magnification (`CAM2`).
enum int zoomInRatio = 110;
/// ditto — ×0.91, the inverse of a 10% step, integer-truncated.
enum int zoomOutRatio = 91;

/// Keyboard pan step, in screen cells (`IXN3`).
enum int panStepCells = 2;

/// Chrome sizes shared with the render systems (`RND1`): one toolbar row, one
/// status row, a fixed minimap panel in the board's bottom-right.
enum int toolbarRows = 1;
/// ditto
enum int statusRows = 1;
/// ditto
enum int minimapWidth = 20;
/// ditto
enum int minimapHeight = 10;

/**
What the input system needs of the surface for one event — everything that is
not the world or the camera.

Built once per event by the component from the host, so the free functions
never name a host and a pure test can hand them a literal.
*/
struct InputView
{
    Size viewport;                 /// surface size, in cells
    InputCapabilities capabilities; /// key-release, pointer precision, …
    Backend backend;               /// gui vs tui: which zoom path the wheel takes
    /**
    Natural cell size in pixels. Zero means pointer positions are already in
    cells (terminal, or a recorder that never opted into pixels). Non-zero is
    the GUI board's path: positions arrive in device pixels (`HST18`) and
    $(LREF Camera.pixelToCell) turns them into board cells at the drawn size.
    */
    int naturalCellW;
    /// ditto
    int naturalCellH;
}

/// The board area — everything below the toolbar and above the status row.
Rect boardArea(in Size viewport) @safe pure nothrow @nogc
{
    const h = viewport.height - toolbarRows - statusRows;
    return Rect(0, toolbarRows, viewport.width, h > 0 ? h : 0);
}

/// The minimap panel, bottom-right of the board (empty when the board is too
/// small to host it).
Rect minimapPanel(in Size viewport) @safe pure nothrow @nogc
{
    const board = boardArea(viewport);
    if (board.width < minimapWidth + 1 || board.height < minimapHeight + 1)
        return Rect.init;
    return Rect(
        board.x + board.width - minimapWidth,
        board.y + board.height - minimapHeight,
        minimapWidth, minimapHeight);
}

/// The toolbar strip across the top.
Rect toolbarArea(in Size viewport) @safe pure nothrow @nogc
    => Rect(0, 0, viewport.width, toolbarRows);

/// Tool chip hit rects inside the toolbar: select, rect, connect — three
/// three-cell buttons with a one-cell gap, so a click picks a tool without a
/// keyboard (`IXN1` / `IXN2`).
Rect toolButton(Tool t, in Size viewport) @safe pure nothrow @nogc
{
    const bar = toolbarArea(viewport);
    if (bar.empty)
        return Rect.init;
    const idx = cast(int) t; // select=0, rect=1, connect=2
    return Rect(bar.x + 1 + idx * 4, bar.y, 3, 1);
}

/// Context-menu entries (`IXN5`), top to bottom.
enum MenuItem : ubyte
{
    group,
    ungroup,
    label,
    connect,
    delete_,
    settings,
}

/// ditto
enum size_t menuItemCount = MenuItem.max + 1;
/// Width of the menu panel in cells.
enum int menuWidth = 12;
/// One row per item.
enum int menuRowH = 1;

/// The menu's screen-space panel, or empty when closed.
Rect menuPanel(ref const World w) @safe pure nothrow @nogc
{
    if (!w.menuOpen)
        return Rect.init;
    return Rect(w.menuAt.x, w.menuAt.y, menuWidth, cast(int) menuItemCount * menuRowH);
}

/// Hit rect for one menu item, or empty when the menu is closed.
Rect menuItemRect(ref const World w, MenuItem item) @safe pure nothrow @nogc
{
    if (!w.menuOpen)
        return Rect.init;
    return Rect(w.menuAt.x, w.menuAt.y + cast(int) item * menuRowH, menuWidth, menuRowH);
}

/// Label text for a menu item (for render + tests).
string menuItemLabel(MenuItem item) @safe pure nothrow @nogc
{
    final switch (item)
    {
        case MenuItem.group: return "Group";
        case MenuItem.ungroup: return "Ungroup";
        case MenuItem.label: return "Label…";
        case MenuItem.connect: return "Connect";
        case MenuItem.delete_: return "Delete";
        case MenuItem.settings: return "Settings…";
    }
}

/// Toolkit capture id for a board capture owner, or `0` for none.
size_t captureIdOf(Capture c) @safe pure nothrow @nogc
{
    final switch (c)
    {
        case Capture.none: return 0;
        case Capture.create: return capCreate;
        case Capture.marquee: return capMarquee;
        case Capture.move: return capMove;
        case Capture.pan: return capPan;
        case Capture.minimapScrub: return capMinimap;
    }
}

/**
Drives one event into the board.

Returns `true` when the run should end (`q`, the dismissal chain's tail, or
end-of-input). The caller is the only place that knows how to quit a host.
*/
bool systemInput(ref World w, ref Camera cam, ref CaptureState cap, in Event e,
    in InputView view) @safe pure nothrow @nogc
{
    return e.match!(
        (in KeyEvent k) => onKey(w, cam, cap, k, view),
        (in PointerEvent p) { onPointer(w, cam, cap, p, view); return false; },
        (in WheelEvent wh) { onWheel(w, cam, wh, view); return false; },
        (in GestureEvent g) { onGesture(w, cam, g, view); return false; },
        (in _) => false,
    );
}

// ── keys (`IXN2`–`IXN4`, dismissal) ─────────────────────────────────────────

/**
Dispatches one key through the board's table (`IXN2`–`IXN4`, dismissal).

The policy is $(MREF keymap); this is only the effects. What used to be the
chain's shape — a label edit claiming the keyboard, settings taking first
refusal, the tools and camera below them — is now scope order in the table,
and what used to be `'v' || 'V'` at every row is normalisation done once.
*/
private bool onKey(ref World w, ref Camera cam, ref CaptureState cap,
    in KeyEvent k, in InputView view) @safe pure nothrow @nogc
{
    // Space release only when the target reports it — otherwise Space is a
    // sticky arm (see `World.spaceDown`). A release is not table business.
    if (k.action == KeyAction.release)
    {
        if (view.capabilities.keyRelease && isSpace(k))
            w.spaceDown = false;
        return false;
    }

    const ctx = DiagramContext(isEditing: w.isEditing,
        settingsOpen: w.settingsOpen);

    // Escape closes the guide before it means anything else — otherwise
    // dismissing the panel would walk the chain underneath it, and on an
    // empty board that chain ends in quitting (`IXN6`, `LTN9`).
    if (w.lantern.shown && !w.lantern.active && isDismiss(k))
    {
        w.lantern.reset();
        return false;
    }

    // Every key goes through the guide (`LTN`): it answers the panel's own
    // keys, descends a prefix, or hands back the command the table resolved.
    const st = ltnStep(w.lantern, k, ctx);
    if (st.kind != StepKind.execute)
    {
        // `unbound` means "do whatever you would have done" — which, in a
        // label edit, is to hand the RAW key (not the case-folded one the
        // table matched against) to the draft's editor (`IXN5`): text,
        // words, kills, yanks and motion.
        if (st.kind == StepKind.unbound && w.isEditing)
            cast(void) editKey(w, k);
        return false;
    }
    const c = st.cmd;

    final switch (c.cmd) with (DiagramCommand)
    {
        case none:
            return false;

        case showGuide:
            // A `reveal` row never reaches here: the guide consumes it and
            // opens the panel itself. The arm exists so the switch stays
            // `final` — and so adding a guide command is a compile error
            // rather than a silent no-op.
            return false;

        case quit:
            return true;
        case dismiss:
            return .dismiss(w, cap);

        // Tool switch cancels a pending connect half and any open drag.
        case toolSelect:
            setTool(w, cap, Tool.select);
            return false;
        case toolRect:
            setTool(w, cap, Tool.rect);
            return false;
        case toolConnect:
            setTool(w, cap, Tool.connect);
            return false;

        case fitAll:
            .fitAll(w, cam, view.viewport);
            return false;
        case zoomReset:
            cam.resetZoom();
            return false;
        case zoomIn:
            cam.zoomAt(1, boardPivot(view.viewport));
            return false;
        case zoomOut:
            cam.zoomAt(-1, boardPivot(view.viewport));
            return false;
        case panUp:
            cam.panBy(0, panStepCells);
            return false;
        case panDown:
            cam.panBy(0, -panStepCells);
            return false;
        case panLeft:
            cam.panBy(panStepCells, 0);
            return false;
        case panRight:
            cam.panBy(-panStepCells, 0);
            return false;
        case panArm:
            // Hold where releases exist; sticky toggle where they do not.
            if (view.capabilities.keyRelease)
                w.spaceDown = true;
            else
                w.spaceDown = !w.spaceDown;
            return false;

        case toggleMinimap:
            w.minimapVisible = !w.minimapVisible;
            return false;
        case groupSelection:
            cast(void) w.groupSelection();
            return false;
        case ungroupSelection:
            w.ungroupSelection();
            return false;
        case deleteSelection:
            if (w.selectionCount > 0)
                w.deleteSelection();
            return false;

        case editCommit:
            w.editCommit();
            return false;
        case editCancel:
            w.editCancel();
            return false; // cancel the edit, do not climb the rest of the chain
        case editErase:
            cast(void) editKey(w, k); // Backspace, to the draft's editor
            return false;

        // The settings pane (`SET1`, `SET2`). Opening it is the board's
        // business; everything the pane does is the pane's, and none of it
        // can arrive here — those rows live in a scope that is unreachable
        // while the pane is closed, and while it is open the event never
        // reaches this system at all.
        case settingsOpen:
            w.settingsOpen = true;
            return false;
        case settingsClose:
        case settingsUp: case settingsDown:
        case settingsPageUp: case settingsPageDown:
        case settingsHome: case settingsEnd:
        case settingsCollapse: case settingsExpand: case settingsActivate:
        case settingsDec: case settingsInc:
        case settingsPreview:
        case settingsUndo: case settingsRedo: case settingsReset:
        case settingsFilter: case settingsMatchNext: case settingsMatchPrev:
        case settingsReveal:
        case settingsSave:
        case gridPreset:
            return false;
    }
}

/**
Esc dismissal chain (`IXN6`): menu → label edit → pending connect → capture →
selection → quit. `q` bypasses the chain and quits directly.

$(B The settings pane is deliberately not the chain's head.) It was, while it
was a first-refusal panel; now it is modal (`SET2`), so an Escape aimed at it
resolves to the pane's own close in a scope that hides this one, and never
arrives here. A branch for it would be a line that cannot run — and, worse, a
reader's evidence for a chain order that no longer exists.
*/
private bool dismiss(ref World w, ref CaptureState cap) @safe pure nothrow @nogc
{
    if (w.menuOpen)
    {
        closeMenu(w);
        return false;
    }
    if (w.isEditing)
    {
        w.editCancel();
        return false;
    }
    if (w.connectFrom != noEntity)
    {
        w.connectFrom = noEntity;
        return false;
    }
    if (w.capture != Capture.none)
    {
        cancelCapture(w, cap);
        return false;
    }
    if (w.selectionCount > 0)
    {
        w.clearSelection();
        return false;
    }
    return true; // quit
}

private void setTool(ref World w, ref CaptureState cap, Tool t)
    @safe pure nothrow @nogc
{
    cancelCapture(w, cap);
    w.connectFrom = noEntity;
    closeMenu(w);
    w.tool = t;
}

private void closeMenu(ref World w) @safe pure nothrow @nogc
{
    w.menuOpen = false;
}

private void openMenu(ref World w, in Point screen) @safe pure nothrow @nogc
{
    w.menuOpen = true;
    w.menuAt = screen;
}

// ── pointer (`IXN1`–`IXN3`) ─────────────────────────────────────────────────

private void onPointer(ref World w, ref Camera cam, ref CaptureState cap,
    in PointerEvent p, in InputView view) @safe pure nothrow @nogc
{
    // A capture owner holds the drag to the end, wherever the pointer goes.
    if (w.capture != Capture.none)
    {
        driveCapture(w, cam, cap, p, view);
        return;
    }

    if (p.action == PointerAction.leave)
    {
        w.hovered = noEntity;
        return;
    }

    // Hover tracking on bare motion (no button).
    if (p.action == PointerAction.move ||
        (p.action == PointerAction.drag && p.button == PointerButton.none))
    {
        const world = pointerToWorld(cam, p.pos, view);
        w.hovered = w.pick(world);
        return;
    }

    if (p.action == PointerAction.press)
        pressFree(w, cam, cap, p, view);
    else if (p.action == PointerAction.release)
    {
        // A release with no capture is a no-op for the board; chrome may
        // still have used it, but nothing is armed here.
    }
}

private void pressFree(ref World w, ref Camera cam, ref CaptureState cap,
    in PointerEvent p, in InputView view) @safe pure nothrow @nogc
{
    // Layered hit order, topmost first (`IXN1`): menu → toolbar → minimap →
    // board. The settings pane sits above all of them, and never gets here:
    // it is modal, so `DiagramApp` routes the event to it first (`SET2`).
    if (hitMenu(w, cam, cap, p, view))
        return;
    // RMB opens the context menu on the board (after the menu itself has had
    // a chance to consume the click when already open).
    if (p.button == PointerButton.right && p.action == PointerAction.press)
    {
        openContextMenu(w, cam, p, view);
        return;
    }
    if (hitToolbar(w, cap, p, view))
        return;
    if (w.minimapVisible && hitMinimap(w, cam, cap, p, view))
        return;
    hitBoard(w, cam, cap, p, view);
}

/**
What the pointer is over at surface position `pos` (`INP29`), topmost first
as a press resolves it: a menu item or a tool chip activates; the minimap is
dragged around; on the board an entity the select tool would move drags, and
so does the whole board while Space is held (it pans). Anything else —
blank board under the select or rect tool, the status row — is inert.
*/
Affordance affordanceAt(ref const World w, in Camera cam, Point pos, in InputView view)
    @safe pure nothrow @nogc
{
    const cell = surfaceCell(pos, view);
    if (w.menuOpen && menuPanel(w).contains(cell))
    {
        foreach (i; 0 .. menuItemCount)
            if (menuItemRect(w, cast(MenuItem) i).contains(cell))
                return Affordance.activate;
        return Affordance.inert;
    }
    if (toolbarArea(view.viewport).contains(cell))
    {
        foreach (t; [Tool.select, Tool.rect, Tool.connect])
            if (toolButton(t, view.viewport).contains(cell))
                return Affordance.activate;
        return Affordance.inert;
    }
    if (w.minimapVisible)
    {
        const panel = minimapPanel(view.viewport);
        if (!panel.empty && panel.contains(cell))
            return Affordance.drag;
    }
    const board = boardArea(view.viewport);
    if (!board.contains(cell))
        return Affordance.inert;
    if (w.spaceDown)
        return Affordance.drag;
    if (w.tool == Tool.select && w.pick(pointerToWorld(cam, pos, view)) != noEntity)
        return Affordance.drag;
    return Affordance.inert;
}

/**
The board's one wanted pointer shape this frame (`INP29`): a drag the board
holds keeps its shape until release, wherever the pointer goes — a pan or a
move is `grabbing`, a minimap scrub too, a marquee or a new rectangle the
press's default — and otherwise the element at `pos` decides.
*/
PointerShape boardShape(ref const World w, in Camera cam, Point pos, bool pointerIn,
    in InputView view) @safe pure nothrow @nogc
{
    final switch (w.capture)
    {
        case Capture.pan:
        case Capture.move:
        case Capture.minimapScrub:
            return shapeOf(Affordance.drag, true);
        case Capture.create:
        case Capture.marquee:
            return shapeOf(Affordance.inert, true);
        case Capture.none:
            break;
    }
    return pointerIn ? shapeOf(affordanceAt(w, cam, pos, view), false)
        : PointerShape.default_;
}

/// `true` when the event was about the menu (open or closed by the click).
private bool hitMenu(ref World w, ref Camera cam, ref CaptureState cap,
    in PointerEvent p, in InputView view) @safe pure nothrow @nogc
{
    if (!w.menuOpen)
        return false;
    const cell = surfaceCell(p.pos, view);
    const panel = menuPanel(w);
    if (p.action != PointerAction.press)
        return true; // swallow motion over an open menu

    if (!panel.contains(cell))
    {
        // Click outside: dismiss, then let the same press fall through only
        // for non-right buttons so a left click both closes and acts. RMB
        // reopens at the new place via the caller.
        closeMenu(w);
        return p.button == PointerButton.right;
    }

    if (p.button != PointerButton.left)
        return true;

    foreach (i; 0 .. menuItemCount)
    {
        const item = cast(MenuItem) i;
        if (menuItemRect(w, item).contains(cell))
        {
            runMenuItem(w, cam, cap, item, view);
            closeMenu(w);
            return true;
        }
    }
    closeMenu(w);
    return true;
}

private void openContextMenu(ref World w, ref Camera cam, in PointerEvent p,
    in InputView view) @safe pure nothrow @nogc
{
    const cell = surfaceCell(p.pos, view);
    const board = boardArea(view.viewport);
    if (board.contains(cell))
    {
        const local = Point(cell.x - board.x, cell.y - board.y);
        const world = cam.screenToWorld(local);
        const hit = w.pick(world);
        if (hit != noEntity && !w.selected(hit))
            w.selectOnly(hit);
    }
    // Clamp so the panel stays on-screen.
    int x = cell.x;
    int y = cell.y;
    if (x + menuWidth > view.viewport.width)
        x = view.viewport.width - menuWidth;
    if (y + cast(int) menuItemCount * menuRowH > view.viewport.height)
        y = view.viewport.height - cast(int) menuItemCount * menuRowH;
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    openMenu(w, Point(x, y));
}

private void runMenuItem(ref World w, ref Camera, ref CaptureState cap,
    MenuItem item, in InputView) @safe pure nothrow @nogc
{
    final switch (item)
    {
        case MenuItem.group:
            cast(void) w.groupSelection();
            return;
        case MenuItem.ungroup:
            w.ungroupSelection();
            return;
        case MenuItem.label:
            if (w.selectionCount >= 1)
                w.beginEdit(w.selection[0]);
            return;
        case MenuItem.connect:
            setTool(w, cap, Tool.connect);
            if (w.selectionCount >= 1)
                w.connectFrom = w.selection[0];
            return;
        case MenuItem.delete_:
            w.deleteSelection();
            return;
        case MenuItem.settings:
            w.settingsOpen = true;
            return;
    }
}

private bool hitToolbar(ref World w, ref CaptureState cap, in PointerEvent p,
    in InputView view) @safe pure nothrow @nogc
{
    // Toolbar is in surface cells, not board cells — convert via the surface
    // only (no camera).
    const cell = surfaceCell(p.pos, view);
    if (!toolbarArea(view.viewport).contains(cell))
        return false;

    if (p.button != PointerButton.left)
        return true; // consume, do not fall through to the board

    foreach (t; [Tool.select, Tool.rect, Tool.connect])
        if (toolButton(t, view.viewport).contains(cell))
        {
            setTool(w, cap, t);
            return true;
        }
    return true;
}

private bool hitMinimap(ref World w, ref Camera cam, ref CaptureState cap,
    in PointerEvent p, in InputView view) @safe pure nothrow @nogc
{
    const cell = surfaceCell(p.pos, view);
    const panel = minimapPanel(view.viewport);
    if (panel.empty || !panel.contains(cell))
        return false;

    // Middle button still pans the board even over the minimap — the minimap
    // is an overview, not a modal.
    if (p.button == PointerButton.middle ||
        (p.button == PointerButton.left && w.spaceDown))
    {
        beginCapture(w, cap, Capture.pan, cell);
        return true;
    }

    if (p.button != PointerButton.left)
        return true;

    scrubMinimapTo(w, cam, cell, view);
    beginCapture(w, cap, Capture.minimapScrub, cell);
    return true;
}

private void hitBoard(ref World w, ref Camera cam, ref CaptureState cap,
    in PointerEvent p, in InputView view) @safe pure nothrow @nogc
{
    const screen = surfaceCell(p.pos, view);
    const board = boardArea(view.viewport);
    // A press outside the board (status row, …) is ignored.
    if (!board.contains(screen) && p.button != PointerButton.middle)
        return;

    const local = Point(screen.x - board.x, screen.y - board.y);
    const world = cam.screenToWorld(local);

    // Pan: middle-drag, or Space+LMB (`IXN3`).
    if (p.button == PointerButton.middle ||
        (p.button == PointerButton.left && w.spaceDown))
    {
        beginCapture(w, cap, Capture.pan, screen);
        return;
    }

    if (p.button != PointerButton.left)
        return;

    final switch (w.tool)
    {
        case Tool.rect:
            w.dragStart = world;
            w.dragNow = world;
            beginCapture(w, cap, Capture.create, world);
            return;

        case Tool.connect:
            const hit = w.pick(world);
            if (hit == noEntity)
            {
                w.connectFrom = noEntity;
                return;
            }
            if (w.connectFrom == noEntity)
            {
                w.connectFrom = hit;
                w.selectOnly(hit);
                return;
            }
            if (hit != w.connectFrom)
                cast(void) w.connect(w.connectFrom, hit);
            w.connectFrom = noEntity;
            return;

        case Tool.select:
            const hit = w.pick(world);
            w.hovered = hit;
            if (hit == noEntity)
            {
                if (!p.mods.shift)
                    w.clearSelection();
                w.dragStart = world;
                w.dragNow = world;
                beginCapture(w, cap, Capture.marquee, world);
                return;
            }
            if (p.mods.shift)
            {
                w.toggleSelect(hit);
                return;
            }
            if (!w.selected(hit))
                w.selectOnly(hit);
            w.dragStart = world;
            w.dragNow = world;
            beginCapture(w, cap, Capture.move, world);
            return;
    }
}

private void driveCapture(ref World w, ref Camera cam, ref CaptureState cap,
    in PointerEvent p, in InputView view) @safe pure nothrow @nogc
{
    const id = captureIdOf(w.capture);
    if (!cap.ownedBy(id) && !cap.isFree)
        return; // another owner somehow — do not interfere

    final switch (w.capture)
    {
        case Capture.none:
            return;

        case Capture.create:
            if (p.action == PointerAction.drag || p.action == PointerAction.move
                || p.action == PointerAction.press)
            {
                w.dragNow = pointerToWorld(cam, p.pos, view);
            }
            else if (p.action == PointerAction.release)
            {
                w.dragNow = pointerToWorld(cam, p.pos, view);
                const r = w.dragRect;
                // A real box: refuse the degenerate empty that a cancel would
                // leave. One cell is enough to pick and move later.
                if (r.width > 0 && r.height > 0)
                {
                    const e = w.spawn(r);
                    if (e != noEntity)
                        w.selectOnly(e);
                }
                endCapture(w, cap);
            }
            return;

        case Capture.marquee:
            if (p.action == PointerAction.drag || p.action == PointerAction.move
                || p.action == PointerAction.press)
            {
                w.dragNow = pointerToWorld(cam, p.pos, view);
            }
            else if (p.action == PointerAction.release)
            {
                w.dragNow = pointerToWorld(cam, p.pos, view);
                w.selectWithin(w.dragRect);
                endCapture(w, cap);
            }
            return;

        case Capture.move:
            if (p.action == PointerAction.drag || p.action == PointerAction.move
                || p.action == PointerAction.press)
            {
                const now = pointerToWorld(cam, p.pos, view);
                w.moveSelectionBy(now.x - w.dragNow.x, now.y - w.dragNow.y);
                w.dragNow = now;
            }
            else if (p.action == PointerAction.release)
            {
                // Sticky Space on a no-release target disarms with the pan;
                // for move it stays so the next drag can still pan if armed.
                endCapture(w, cap);
            }
            return;

        case Capture.pan:
            if (p.action == PointerAction.drag || p.action == PointerAction.move
                || p.action == PointerAction.press)
            {
                const now = surfaceCell(p.pos, view);
                cam.panBy(now.x - w.dragNow.x, now.y - w.dragNow.y);
                w.dragNow = now;
            }
            else if (p.action == PointerAction.release)
            {
                endCapture(w, cap);
                // One-shot Space arm on targets without releases: a completed
                // pan spends the arm so the next LMB is a normal click again.
                if (!view.capabilities.keyRelease)
                    w.spaceDown = false;
            }
            return;

        case Capture.minimapScrub:
            if (p.action == PointerAction.drag || p.action == PointerAction.move
                || p.action == PointerAction.press)
            {
                scrubMinimapTo(w, cam, surfaceCell(p.pos, view), view);
                w.dragNow = surfaceCell(p.pos, view);
            }
            else if (p.action == PointerAction.release)
                endCapture(w, cap);
            return;
    }
}

private void beginCapture(ref World w, ref CaptureState cap, Capture c, in Point at)
    @safe pure nothrow @nogc
{
    const id = captureIdOf(c);
    if (!cap.available(id))
        return;
    cap = cap.capturedBy(id);
    w.capture = c;
    w.dragStart = at;
    w.dragNow = at;
}

private void endCapture(ref World w, ref CaptureState cap) @safe pure nothrow @nogc
{
    cap = cap.released();
    w.capture = Capture.none;
}

private void cancelCapture(ref World w, ref CaptureState cap) @safe pure nothrow @nogc
{
    // Create/marquee cancel drops the in-progress rect without committing.
    endCapture(w, cap);
}

// ── wheel + pinch (`IXN4`) ──────────────────────────────────────────────────

private void onWheel(ref World w, ref Camera cam, in WheelEvent wh,
    in InputView view) @safe pure nothrow @nogc
{
    // Scroll up (negative dy) zooms in — the map convention, not the document
    // one. Horizontal notches are ignored: a board has no horizontal zoom.
    if (wh.dy == 0)
        return;
    const pivot = boardLocalCell(surfaceCell(wh.pos, view), view.viewport);
    if (view.backend == Backend.gui)
    {
        // Continuous: one ratio step per notch sign. A multi-line wheel event
        // is still one gesture step — the producer already folded notches.
        const ratio = wh.dy < 0 ? zoomInRatio : zoomOutRatio;
        cast(void) cam.zoomByRatio(ratio, pivot);
    }
    else
    {
        // Terminal: octaves only — a cell cannot express the mantissa.
        cam.zoomAt(wh.dy < 0 ? 1 : -1, pivot);
    }
}

private void onGesture(ref World w, ref Camera cam, in GestureEvent g,
    in InputView view) @safe pure nothrow @nogc
{
    if (g.gesture != Gesture.pinch)
        return;
    // `scale` is a ratio around 1.0; convert to the integer percent
    // `zoomByRatio` takes. A 1.0 is a no-op; clamp the absurd.
    int ratio = cast(int)(g.scale * scaleBase + 0.5f);
    if (ratio < 1)
        ratio = 1;
    if (ratio > 400)
        ratio = 400;
    const pivot = boardLocalCell(surfaceCell(g.pos, view), view.viewport);
    if (view.backend == Backend.gui)
        cast(void) cam.zoomByRatio(ratio, pivot);
    else
    {
        // A terminal still receives pinch only if some producer synthesised
        // one; step by the sign of the ratio around 1.
        if (ratio > scaleBase)
            cam.zoomAt(1, pivot);
        else if (ratio < scaleBase)
            cam.zoomAt(-1, pivot);
    }
}

// ── minimap scrub + fit ─────────────────────────────────────────────────────

private void scrubMinimapTo(ref World w, ref Camera cam, in Point screenCell,
    in InputView view) @safe pure nothrow @nogc
{
    const panel = minimapPanel(view.viewport);
    if (panel.empty)
        return;
    const local = Point(screenCell.x - panel.x, screenCell.y - panel.y);

    Rect[64] buf = void;
    // Prefer a small stack buffer; fall back to measuring via high-water when
    // the board is denser than the buffer (still correct, just truncated fit).
    const n = liveBounds(w, buf[]);
    const content = contentBounds(buf[0 .. n]);
    if (content.empty)
        return;
    const board = boardArea(view.viewport);
    const d = minimapDivisor(content, Size(panel.width, panel.height));
    const world = minimapToWorld(local, content, d);
    cam.lookAt(world, Size(board.width, board.height));
}

private void fitAll(ref World w, ref Camera cam, in Size viewport)
    @safe pure nothrow @nogc
{
    Rect[64] buf = void;
    const n = liveBounds(w, buf[]);
    const content = contentBounds(buf[0 .. n]);
    const board = boardArea(viewport);
    fitContent(cam, content, Size(board.width, board.height));
}

// ── coordinate helpers ──────────────────────────────────────────────────────

/// Pointer position → surface cell (toolbar / minimap / board share this grid).
/// Pointer position → surface cell. Pixel positions (`HST18`) divide by the
/// natural cell; cell positions pass through. Public because a modal overlay
/// outside this system — the settings pane — needs the same conversion.
Point surfaceCell(in Point pos, in InputView view) @safe pure nothrow @nogc
{
    if (view.naturalCellW > 0 && view.naturalCellH > 0)
    {
        // Pixel mode: the surface is a cell grid of the natural (chrome) size.
        // The board's drawn cell size only applies inside the board, via
        // `pointerToWorld`.
        return Point(
            divFloorPx(pos.x, view.naturalCellW),
            divFloorPx(pos.y, view.naturalCellH));
    }
    return pos;
}

/// Surface cell → board-local cell (origin at the board's top-left).
private Point boardLocalCell(in Point surface, in Size viewport)
    @safe pure nothrow @nogc
{
    const board = boardArea(viewport);
    return Point(surface.x - board.x, surface.y - board.y);
}

/// Pointer position → world cell under the board camera.
private Point pointerToWorld(in Camera cam, in Point pos, in InputView view)
    @safe pure nothrow @nogc
{
    const board = boardArea(view.viewport);
    if (view.naturalCellW > 0 && view.naturalCellH > 0)
    {
        // Board cells are drawn at the mantissa-scaled size; chrome is not.
        const cW = cam.cellPixels(view.naturalCellW);
        const cH = cam.cellPixels(view.naturalCellH);
        const originPx = Point(board.x * view.naturalCellW, board.y * view.naturalCellH);
        const local = cam.pixelToCell(pos, originPx, cW, cH);
        return cam.screenToWorld(local);
    }
    const screen = surfaceCell(pos, view);
    return cam.screenToWorld(boardLocalCell(screen, view.viewport));
}

private Point boardPivot(in Size viewport) @safe pure nothrow @nogc
{
    const board = boardArea(viewport);
    return Point(board.width / 2, board.height / 2);
}

private bool isSpace(in KeyEvent k) @safe pure nothrow @nogc
    => k.key == Key.char_ && k.ch == ' ';

private int divFloorPx(int a, int b) @safe pure nothrow @nogc
{
    if (b <= 0)
        return a;
    const q = a / b;
    return (a % b != 0 && ((a < 0) != (b < 0))) ? q - 1 : q;
}

// ---------------------------------------------------------------------------
// Pure tests — no host, no frame. Scripted sessions live on the component.
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.input : charEvent, keyEvent, Point;

    private InputView tuiView(int w = 80, int h = 24) @safe pure nothrow @nogc
        => InputView(Size(w, h), InputCapabilities.init, Backend.tui);

    private InputView guiView(int w = 80, int h = 24) @safe pure nothrow @nogc
        => InputView(Size(w, h), InputCapabilities(keyRelease: true), Backend.gui);

    private Event pressAt(int x, int y, PointerButton b = PointerButton.left,
        Mods m = Mods.init) @safe pure nothrow @nogc
        => Event(PointerEvent(action: PointerAction.press, button: b,
            pos: Point(x, y), mods: m));

    private Event dragAt(int x, int y, PointerButton b = PointerButton.left)
        @safe pure nothrow @nogc
        => Event(PointerEvent(action: PointerAction.drag, button: b,
            pos: Point(x, y)));

    private Event releaseAt(int x, int y, PointerButton b = PointerButton.left)
        @safe pure nothrow @nogc
        => Event(PointerEvent(action: PointerAction.release, button: b,
            pos: Point(x, y)));

    private void drive(ref World w, ref Camera cam, ref CaptureState cap,
        in InputView view, in Event[] script) @safe pure nothrow @nogc
    {
        foreach (e; script)
            cast(void) systemInput(w, cam, cap, e, view);
    }
}

@("diagram.input.toolsSwitchOnKeys")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();

    assert(w.tool == Tool.select);
    cast(void) systemInput(w, cam, cap, charEvent('r'), view);
    assert(w.tool == Tool.rect);
    cast(void) systemInput(w, cam, cap, charEvent('c'), view);
    assert(w.tool == Tool.connect);
    cast(void) systemInput(w, cam, cap, charEvent('v'), view);
    assert(w.tool == Tool.select);
}

@("diagram.input.rectToolCreatesOnDrag")
@safe pure nothrow @nogc
unittest
{
    // `IXN2`: drag out a box; the new entity is selected.
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    auto view = tuiView();
    cast(void) systemInput(w, cam, cap, charEvent('r'), view);

    // Board starts at y = toolbarRows. World (0,0) is screen (0, 1) at zoom 0.
    drive(w, cam, cap, view, [
        pressAt(2, 1 + 2),
        dragAt(8, 1 + 6),
        releaseAt(8, 1 + 6),
    ]);

    assert(w.capture == Capture.none && cap.isFree);
    assert(w.count == 1);
    assert(w.bounds[0] == Rect(2, 2, 7, 5), "drag rect is inclusive");
    assert(w.selectionCount == 1 && w.selected(0));
}

@("diagram.input.selectClickAndShiftToggleAndMarquee")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const a = w.spawn(Rect(2, 2, 4, 2));
    const b = w.spawn(Rect(10, 2, 4, 2));
    const c = w.spawn(Rect(2, 10, 4, 2));

    // Click selects only.
    drive(w, cam, cap, view, [pressAt(3, 1 + 3), releaseAt(3, 1 + 3)]);
    assert(w.selectionCount == 1 && w.selected(a));

    // Shift-click toggles another in.
    drive(w, cam, cap, view, [
        pressAt(11, 1 + 3, PointerButton.left, Mods(shift: true)),
        releaseAt(11, 1 + 3, PointerButton.left),
    ]);
    assert(w.selectionCount == 2 && w.selected(b));

    // Marquee over a and c (clear first by plain click on empty? marquee on
    // empty with no shift clears then selects within).
    drive(w, cam, cap, view, [
        pressAt(1, 1 + 1),
        dragAt(8, 1 + 14),
        releaseAt(8, 1 + 14),
    ]);
    assert(w.selected(a) && w.selected(c) && !w.selected(b));
}

@("diagram.input.moveDragsTheSelection")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const e = w.spawn(Rect(4, 4, 3, 2));
    w.selectOnly(e);

    drive(w, cam, cap, view, [
        pressAt(5, 1 + 5),
        dragAt(9, 1 + 8),
        releaseAt(9, 1 + 8),
    ]);
    assert(w.bounds[e] == Rect(8, 7, 3, 2));
    assert(w.capture == Capture.none);
}

@("diagram.input.moveDoesNotDoubleMoveAGroup")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const a = w.spawn(Rect(0, 0, 2, 2));
    const b = w.spawn(Rect(4, 0, 2, 2));
    w.select(a);
    w.select(b);
    assert(w.groupSelection() != 0);

    // Press on a, drag by (+3, 0). Both must move by 3, not 6.
    drive(w, cam, cap, view, [
        pressAt(1, 1 + 1),
        dragAt(4, 1 + 1),
        releaseAt(4, 1 + 1),
    ]);
    assert(w.bounds[a] == Rect(3, 0, 2, 2));
    assert(w.bounds[b] == Rect(7, 0, 2, 2));
}

@("diagram.input.connectCompletesAnEdgeAndEscCancels")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    cast(void) systemInput(w, cam, cap, charEvent('c'), view);
    const a = w.spawn(Rect(2, 2, 3, 2));
    const b = w.spawn(Rect(12, 2, 3, 2));

    // First click arms, Esc cancels.
    drive(w, cam, cap, view, [pressAt(3, 1 + 3), releaseAt(3, 1 + 3)]);
    assert(w.connectFrom == a);
    assert(!systemInput(w, cam, cap, keyEvent(Key.escape), view));
    assert(w.connectFrom == noEntity);

    // Full connect.
    drive(w, cam, cap, view, [
        pressAt(3, 1 + 3), releaseAt(3, 1 + 3),
        pressAt(13, 1 + 3), releaseAt(13, 1 + 3),
    ]);
    assert(w.edgeCount == 1);
    assert(w.edgeFrom(0) == a && w.edgeTo(0) == b);
    assert(w.connectFrom == noEntity);
}

@("diagram.input.middleDragAndSpaceLmbPan")
@safe pure nothrow @nogc
unittest
{
    // `IXN3`: middle-drag and Space+LMB both pan; WASD/arrows step.
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    auto view = guiView(); // key releases available

    drive(w, cam, cap, view, [
        pressAt(20, 10, PointerButton.middle),
        dragAt(10, 10, PointerButton.middle),
        releaseAt(10, 10, PointerButton.middle),
    ]);
    assert(cam.origin.x == 10, "middle-drag pans by the screen delta");

    cam.origin = Point.init;
    cast(void) systemInput(w, cam, cap, charEvent(' '), view);
    assert(w.spaceDown);
    drive(w, cam, cap, view, [
        pressAt(20, 12),
        dragAt(20, 4),
        releaseAt(20, 4),
    ]);
    assert(cam.origin.y == 8);
    // Release Space.
    auto up = charEvent(' ');
    // charEvent defaults to press; build a release.
    import sparkles.input : KeyEvent;
    cast(void) systemInput(w, cam, cap,
        Event(KeyEvent(Key.char_, ' ', Mods.init, KeyAction.release)), view);
    assert(!w.spaceDown);

    // Keyboard pan steps, identical on both targets. `d` looks right, so
    // the origin advances; left looks left, and they cancel.
    cam.origin = Point.init;
    cast(void) systemInput(w, cam, cap, charEvent('d'), view);
    assert(cam.origin.x == panStepCells);
    cast(void) systemInput(w, cam, cap, keyEvent(Key.left), view);
    assert(cam.origin.x == 0);
}

@("diagram.input.spaceIsStickyWithoutKeyRelease")
@safe pure nothrow @nogc
unittest
{
    // Terminal route: Space toggles the arm; a completed pan spends it.
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView(); // keyRelease = false

    cast(void) systemInput(w, cam, cap, charEvent(' '), view);
    assert(w.spaceDown);
    drive(w, cam, cap, view, [
        pressAt(20, 12),
        dragAt(10, 12),
        releaseAt(10, 12),
    ]);
    assert(cam.origin.x == 10);
    assert(!w.spaceDown, "the pan spent the sticky arm");
}

@("diagram.input.wheelZoomsTowardPointer")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const pivotScreen = Point(30, 1 + 10);
    const board = boardArea(Size(80, 24));
    const pivot = Point(pivotScreen.x - board.x, pivotScreen.y - board.y);

    // Terminal: octave step, pivot stable.
    auto tui = tuiView();
    const before = cam.screenToWorld(pivot);
    cast(void) systemInput(w, cam, cap,
        Event(WheelEvent(dy: -3, pos: pivotScreen)), tui);
    assert(cam.zoom == 1);
    assert(cam.screenToWorld(pivot) == before);

    // GUI: ratio step moves the mantissa first.
    cam = Camera.init;
    auto gui = guiView();
    cast(void) systemInput(w, cam, cap,
        Event(WheelEvent(dy: -3, pos: pivotScreen)), gui);
    assert(cam.zoom == 0 && cam.scalePercent == zoomInRatio);
}

@("diagram.input.keyboardZoomAndResetAndMinimapToggle")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();

    cast(void) systemInput(w, cam, cap, charEvent('+'), view);
    assert(cam.zoom == 1);
    cast(void) systemInput(w, cam, cap, charEvent('-'), view);
    assert(cam.zoom == 0);
    cam.scalePercent = 150;
    cam.zoom = 2;
    cast(void) systemInput(w, cam, cap, charEvent('0'), view);
    assert(cam.zoom == 0 && cam.scalePercent == scaleBase);

    assert(w.minimapVisible);
    cast(void) systemInput(w, cam, cap, charEvent('m'), view);
    assert(!w.minimapVisible);
}

@("diagram.input.fitAllFramesContent")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    cast(void) w.spawn(Rect(0, 0, 4, 4));
    cast(void) w.spawn(Rect(100, 50, 4, 4));

    cast(void) systemInput(w, cam, cap, charEvent('f'), view);
    const board = boardArea(view.viewport);
    const vis = cam.visibleWorldRect(Size(board.width, board.height));
    assert(vis.width >= 104 && vis.height >= 54, "content fits with padding");
}

@("diagram.input.minimapScrubRecentres")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    cast(void) w.spawn(Rect(0, 0, 10, 10));
    cast(void) w.spawn(Rect(200, 100, 10, 10));

    const panel = minimapPanel(view.viewport);
    assert(!panel.empty);
    // Click near the bottom-right of the minimap — should look toward the
    // far content, not the origin.
    const at = Point(panel.x + panel.width - 2, panel.y + panel.height - 2);
    drive(w, cam, cap, view, [pressAt(at.x, at.y), releaseAt(at.x, at.y)]);
    assert(cam.origin.x > 0 || cam.origin.y > 0, "scrub moved the camera");
}

@("diagram.input.captureHoldsAcrossChrome")
@safe pure nothrow @nogc
unittest
{
    // `IXN1`: a create drag that wanders over the minimap still belongs to
    // create — the press owns the drag.
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    cast(void) systemInput(w, cam, cap, charEvent('r'), view);

    const panel = minimapPanel(view.viewport);
    drive(w, cam, cap, view, [
        pressAt(2, 1 + 2),
        dragAt(panel.x + 1, panel.y + 1),
        releaseAt(panel.x + 1, panel.y + 1),
    ]);
    assert(w.count == 1, "create committed, not a minimap scrub");
    assert(w.capture == Capture.none && cap.isFree);
}

@("diagram.input.dismissChainOrder")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    cast(void) w.spawn(Rect(2, 2, 2, 2));

    // Menu first (`IXN6`).
    drive(w, cam, cap, view, [
        Event(PointerEvent(action: PointerAction.press,
            button: PointerButton.right, pos: Point(3, 1 + 3))),
    ]);
    assert(w.menuOpen);
    assert(!systemInput(w, cam, cap, keyEvent(Key.escape), view));
    assert(!w.menuOpen);

    cast(void) systemInput(w, cam, cap, charEvent('c'), view);
    drive(w, cam, cap, view, [pressAt(2, 1 + 2), releaseAt(2, 1 + 2)]);
    assert(w.connectFrom != noEntity);

    // Cancel connect
    assert(!systemInput(w, cam, cap, keyEvent(Key.escape), view));
    assert(w.connectFrom == noEntity);

    // Arm a selection, then dismiss clears it before quitting.
    w.selectOnly(0);
    assert(!systemInput(w, cam, cap, keyEvent(Key.escape), view));
    assert(w.selectionCount == 0);

    // Empty board: Esc quits.
    assert(systemInput(w, cam, cap, keyEvent(Key.escape), view));
}

@("diagram.input.contextMenuDelete")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const e = w.spawn(Rect(2, 2, 3, 2));
    w.selectOnly(e);

    // RMB opens; click Delete.
    drive(w, cam, cap, view, [
        Event(PointerEvent(action: PointerAction.press,
            button: PointerButton.right, pos: Point(3, 1 + 3))),
    ]);
    assert(w.menuOpen);
    const del = menuItemRect(w, MenuItem.delete_);
    drive(w, cam, cap, view, [
        pressAt(del.x + 1, del.y),
        releaseAt(del.x + 1, del.y),
    ]);
    assert(!w.menuOpen && !w.alive(e) && w.count == 0);
}

@("diagram.input.groupUngroupFromKeysAndMenu")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const a = w.spawn(Rect(0, 0, 2, 2));
    const b = w.spawn(Rect(4, 0, 2, 2));
    w.select(a);
    w.select(b);
    cast(void) systemInput(w, cam, cap, charEvent('g'), view);
    assert(w.group[a] != 0 && w.group[a] == w.group[b]);
    cast(void) systemInput(w, cam, cap, charEvent('u'), view);
    assert(w.group[a] == 0 && w.group[b] == 0);
}

@("diagram.input.labelEditFromMenu")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const e = w.spawn(Rect(2, 2, 8, 2));
    w.selectOnly(e);

    drive(w, cam, cap, view, [
        Event(PointerEvent(action: PointerAction.press,
            button: PointerButton.right, pos: Point(3, 1 + 3))),
    ]);
    const lab = menuItemRect(w, MenuItem.label);
    drive(w, cam, cap, view, [pressAt(lab.x + 1, lab.y)]);
    assert(w.isEditing && w.editing == e);

    cast(void) systemInput(w, cam, cap, charEvent('H'), view);
    cast(void) systemInput(w, cam, cap, charEvent('i'), view);
    cast(void) systemInput(w, cam, cap, keyEvent(Key.enter), view);
    assert(!w.isEditing && w.labelOf(e) == "Hi");
}

@("diagram.input.theMenuAndTheCommaKeyBothOpenTheSettingsPane")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();

    // Route one: the context menu's own entry (`GRD9`'s "reachable from
    // chrome").
    drive(w, cam, cap, view, [
        Event(PointerEvent(action: PointerAction.press,
            button: PointerButton.right, pos: Point(3, 1 + 3))),
    ]);
    const item = menuItemRect(w, MenuItem.settings);
    drive(w, cam, cap, view, [pressAt(item.x + 1, item.y)]);
    assert(w.settingsOpen);
    w.settingsOpen = false;

    // Route two: the keyboard.
    cast(void) systemInput(w, cam, cap, charEvent(','), view);
    assert(w.settingsOpen);

    // Closing is NOT this system's job: Esc resolves in the pane's own scope,
    // which hides the board's, so it never reaches the dismissal chain. The
    // round trip is asserted where the routing lives — `diagram_app`.
    cast(void) systemInput(w, cam, cap, keyEvent(Key.escape), view);
    assert(w.settingsOpen, "the board does not close a modal it does not own");
}

@("diagram.input.thePaneOwnsTheKeyboardSoTheBoardSeesNothing")
@safe pure nothrow @nogc
unittest
{
    // While the pane is open the app routes keys to it, so this system never
    // sees them. What this asserts is the other half of that contract: even
    // if one arrives, the board must not act on it — the modal scope hides
    // the board's rows, so `d` does not pan and `q` does not quit (`SET2`).
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();

    cast(void) systemInput(w, cam, cap, charEvent(','), view);
    assert(w.settingsOpen);

    const before = cam.origin;
    assert(!systemInput(w, cam, cap, charEvent('d'), view), "no pan");
    assert(!systemInput(w, cam, cap, charEvent('q'), view), "and no quit");
    assert(cam.origin == before);
    assert(w.tool == Tool.select, "…and no tool switch from `v`/`r`");
}

@("diagram.input.toolbarPicksTheTool")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();

    const rectBtn = toolButton(Tool.rect, view.viewport);
    drive(w, cam, cap, view, [
        pressAt(rectBtn.x + 1, rectBtn.y),
        releaseAt(rectBtn.x + 1, rectBtn.y),
    ]);
    assert(w.tool == Tool.rect);
}

@("diagram.camera.fitContentAndLookAt")
@safe pure nothrow @nogc
unittest
{
    // Camera helpers added for `IXN4` — pure, so they live with the camera.
    auto cam = Camera(Point(0, 0), 0);
    const content = Rect(10, 10, 20, 10);
    fitContent(cam, content, Size(80, 24), 2);
    assert(cam.scalePercent == scaleBase);
    const vis = cam.visibleWorldRect(Size(80, 24));
    assert(vis.width >= content.width && vis.height >= content.height);

    cam.lookAt(Point(100, 50), Size(80, 24));
    const mid = cam.screenToWorld(Point(40, 12));
    assert(mid.x <= 100 && mid.x + cam.worldPerCell > 100 - cam.worldPerCell);
}

/// `INP31`: the board's pointer shapes, hovered and held — a tool chip
/// activates; an entity the select tool moves and the board under Space are
/// grabbed, and held they are `grabbing` wherever the drag strays; the
/// frame after release is the element under the pointer's, after leave
/// `default`.
@("diagram.input.pointerShapes")
@safe pure nothrow @nogc
unittest
{
    auto wOwner = World.create();
    ref World w() => wOwner.get();
    Camera cam;
    CaptureState cap;
    const view = tuiView();
    const e = w.spawn(Rect(4, 4, 3, 2));
    w.selectOnly(e);
    PointerShape at(int x, int y) => boardShape(w, cam, Point(x, y), true, view);

    const chip = toolButton(Tool.rect, view.viewport);
    assert(at(chip.x, chip.y) == PointerShape.pointer, "a tool chip activates");
    assert(at(5, 1 + 5) == PointerShape.grab, "an entity under the select tool moves");
    assert(at(30, 1 + 12) == PointerShape.default_, "blank board is inert");

    drive(w, cam, cap, view, [pressAt(5, 1 + 5), dragAt(30, 1 + 12)]);
    assert(at(30, 1 + 12) == PointerShape.grabbing, "held, the move keeps its hand");
    drive(w, cam, cap, view, [releaseAt(30, 1 + 12)]);
    assert(at(30, 1 + 12) == PointerShape.grab, "released, over the entity it moved");

    drive(w, cam, cap, view, [pressAt(50, 1 + 15, PointerButton.middle)]);
    assert(at(chip.x, chip.y) == PointerShape.grabbing, "a pan holds over the toolbar");
    drive(w, cam, cap, view, [releaseAt(50, 1 + 15, PointerButton.middle)]);
    assert(boardShape(w, cam, Point(50, 1 + 15), false, view) == PointerShape.default_,
        "after leave, nothing");

    w.spaceDown = true;
    assert(at(50, 1 + 15) == PointerShape.grab, "with Space held the board pans");
}
