/**
What the terminal shows over its panes: confirmations, menus and pages on a
stack, the topmost owning the keyboard (`TKM4`), and toasts that come and go
on their own (docs/specs/terminal/design.md).

A surface is a small class behind the $(LREF Surface) interface: it builds its
widget tree for the room it is given, says where it goes, and answers its own
hits and its cancel. The stack places them each frame — a card anchored at its
subject, or a bottom sheet, as `ui.overlayStyle` says (`TCF10`) — and routes
taps and the overlay keys to the top one.

$(B Hit ids are issued, never chosen) (`INP27`): a surface asks the
application's registry for its blocks under keys of its own each time it
builds, keeps the blocks it was given, and decodes a hit against them. Every
surface on the stack builds every frame, so the blocks a hit is decoded
against are the ones the painted frame carried.

$(B An anchored card never covers its subject) — the line, link or selection
it is about — nor the keyboard or the extra keys: it goes above the subject,
else below it, and when neither fits that occurrence is a sheet instead.
*/
module surfaces;

import core.time : Duration, MonoTime, seconds;

import sparkles.input : InputCapabilities, mousePointer;
import sparkles.input.events : KeyEvent, PointerAction, PointerEvent, Point, WheelEvent;
import sparkles.ui.pointer_affordance : Affordance;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui.layout : Frame;
import sparkles.ui.geometry : Rect, Size;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.widget : WidgetTree;

import chrome : ChromeTheme, Layer, paintLayer, place, Place;
import settings : ButtonLabels, OverlayStyle;
import page_kit : ScrollBody;

/// What a surface is laid out against.
struct SurfaceContext
{
    /// The area the panes take, in pixels, and the cell size.
    Rect area;
    /// ditto
    int cellW = 1, cellH = 1;
    /// What the surface is about, in pixels (the cursor line, a link) — an
    /// empty rect for a surface about nothing in particular.
    Rect subject;
    /// `ui.buttonLabels` and `ui.overlayStyle`.
    ButtonLabels labels;
    /// ditto
    OverlayStyle style;
    /// How many rows a button takes to be a touch target (`TOK7`).
    int targetRows = 1;
    /// What the host paints for and how its pointer behaves: the scrollers
    /// adopt them (`SCV14`) — a target that shows a fraction glides, one
    /// without hover fades its bars. The terminal paints pixels on every arm.
    TargetCapabilities target = pixelTarget;
    /// ditto
    InputCapabilities input = mousePointer;
    /// A touch screen — a pointer without hover: search fields sit at the
    /// bottom, within reach of the keyboard (`TSS13`).
    bool touch() const @safe pure nothrow @nogc => !input.hover;
    /// Where a `panel` goes: beside the tab rail, or below the tab pill.
    Rect panelArea;
    /// The panel takes all of `panelArea`'s height — the tree slid out beside
    /// the rail (mockup E) — rather than floating below the pill.
    bool panelFull;
    /// The width of a rule between chrome and the panes, in pixels: a full
    /// panel's edge is one.
    int ruleWidth = 1;
    /// Overlay scrollbars at their full width on a touch screen
    /// (`scrollbar.touchWidth`, `SCV13`).
    bool wideBars;
    /// Where a `page` goes: the whole workspace, the tab pill or rail included
    /// — a page is full screen, as the page mockups draw it (D49). Empty: `area`.
    Rect pageArea;
}

/// What every arm of the terminal paints for until its host says (`SCV14`):
/// a window's pixels, which show a list scrolled between cells (`LAY7`).
TargetCapabilities pixelTarget() @safe pure nothrow @nogc
{
    TargetCapabilities t;
    t.subCellScroll = true;
    return t;
}

/// Where a surface goes.
enum Placement : ubyte
{
    sheet,    /// a band along the bottom of the area
    anchored, /// a card at the subject (a sheet when none fits)
    page,     /// the whole area
    panel,    /// the tab tree's place: `SurfaceContext.panelArea`
}

/// One surface on the stack.
interface Surface
{
    /// Its widget tree, at most `cols` wide, its targets numbered from the
    /// blocks it asks `hits` for.
    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe;
    /// Where it goes; `anchored` defers to `ui.overlayStyle`.
    Placement placement() const @safe;
    /// A hit on `id`, an id of a block the last build was given; true when
    /// the surface is done (and leaves the stack).
    bool activate(size_t id) @system;
    /// The primary action (Enter); true when done.
    bool confirm() @system;
    /// Escape, Back or a tap outside: the safe answer.
    void cancel() @system;
    /// A key nothing bound — typing into a search field, moving a
    /// selection; true when the surface used it.
    bool key(in KeyEvent k) @system;
}

/// Optional continuous pointer input. Events use pixels relative to the surface;
/// frames use cells, converted with cellPixels. Capture continues outside.
interface PointerSurface
{
    bool pointer(in PointerEvent p, in WidgetTree tree,
        scope const(Frame)[] frames, Size cellPixels = Size(1, 1)) @system;
    /// Focus loss abandons the current preview and releases capture.
    void cancelPointer() @system;
}

/**
A surface with a text field takes pastes (`EDI4`): the whole paste at once,
assembled from its chunks by the host. Optional: a surface that is not one
leaves the paste to the focused pane.
*/
interface Pasteable
{
    /// `text` pasted while the surface is on top; true when used.
    bool paste(scope const(char)[] text) @system;
}

/**
A surface whose text field can have the keyboard: a touch host shows the
soft keyboard while `editing` is true of the top surface and hides it when
it turns false (`EDI9`).
*/
interface TextInputSurface
{
    /// A field on this surface has the keyboard.
    bool editing() const @safe pure nothrow @nogc;
}

/**
A surface about something other than the cursor line — a link, a selection —
says where it is, in pixels; an anchored card goes above or below that
instead (`TCF10`). Optional: a surface that is not one anchors at the cursor.
*/
interface Anchored
{
    /// The subject's pixel rect.
    Rect anchor() const @safe;
}

/**
A surface that places itself: a menu at the pointer, the selection menu clear
of its selection and handles (`TSE6`). An empty layer falls back to its
`placement`.
*/
interface SelfPlaced
{
    /// Its layer for this frame.
    Layer placeIn(in SurfaceContext ctx, ref HitRegistry hits) @safe;
}

/// A surface whose content scrolls: a wheel notch, or a drag on a touch
/// screen, reaches it while it is on top (`w.exactY` > 0 moves the content
/// up; a drag is `w.precise` and followed 1:1, a notch eased — `SCV12`).
interface Scrollable
{
    /// ditto
    void scroll(in WheelEvent w) @system;
    /// One frame of its motion and its bar's fade, `dt` seconds; true while
    /// it needs the next frame.
    bool animate(float dt) @system;
    /// Its body's scroll and overlay bar, for a press on the bar (`SCV13`);
    /// null when it has none.
    ScrollBody* scrolling() @safe;
}

/**
A surface whose targets are not all controls a click activates (`INP29`):
a text field wants the I-beam, a panel's background that only swallows a tap
wants nothing. Optional: on any other surface every target is a control.
*/
interface PointerAffordances
{
    /// What kind of element target `id` — an id of the last build's — is.
    Affordance affordanceOf(size_t id) const @safe;
}

/// A transient line: a refusal, "Copied by …", "Saved".
struct Toast
{
    string text;
    MonoTime until;
}

/// The stack and the toasts.
struct Surfaces
{
    Surface[] stack;
    Toast[] toasts;
    private Layer[] layers; // `stack`, placed this frame, bottom to top
    private Layer toastLayer;
    private bool pointerClaimed;
    /// Set when something was shown, closed or expired: the frame must
    /// repaint. The host clears it.
    bool changed;

    /// Whether a surface owns the keyboard.
    bool modal() const @safe pure nothrow @nogc => stack.length != 0;

    /// Whether the top surface is a full-screen page (D49).
    bool pageShown() const @safe => stack.length && stack[$ - 1].placement == Placement.page;

    /// Shows `s` on top.
    void push(Surface s) @safe pure nothrow
    {
        stack ~= s;
        changed = true;
    }

    /// Shows `text` for `forDuration`.
    void toast(string text, Duration forDuration = 3.seconds) @safe nothrow
    {
        toasts ~= Toast(text, MonoTime.currTime + forDuration);
        changed = true;
    }

    /// Whether anything is showing or about to stop showing (the frame must
    /// repaint).
    bool active() const @safe pure nothrow @nogc => stack.length || toasts.length;

    /// Drops expired toasts; true when one went (the frame must repaint).
    bool expire() @safe nothrow
    {
        import std.algorithm.mutation : remove;

        const now = MonoTime.currTime;
        const before = toasts.length;
        toasts = toasts.remove!(t => t.until <= now);
        changed |= toasts.length != before;
        return toasts.length != before;
    }

    /// The time until the next toast expires; `Duration.max` with none.
    Duration nextExpiry() const @safe nothrow
    {
        Duration d = Duration.max;
        const now = MonoTime.currTime;
        foreach (ref t; toasts)
            if (t.until - now < d)
                d = t.until - now;
        return d < Duration.zero ? Duration.zero : d;
    }

    /// Lays every surface out for this frame.
    void place(in SurfaceContext ctx, ref HitRegistry hits) @safe
    {
        layers.length = 0;
        foreach (s; stack)
        {
            SurfaceContext own = ctx;
            if (auto a = cast(Anchored) s)
                own.subject = a.anchor;
            layers ~= placeOne(s, own, hits);
        }
        toastLayer = Layer.init;
        if (toasts.length)
        {
            import chrome : band;
            import sparkles.ui.geometry : SizeSpec;
            import sparkles.ui.style : FontRole, Slot, TextStyle, TypeStep;
            import sparkles.ui.widget : Builder, Widget, WidgetKind;
            import sparkles.ui.wrap : TextWrap;

            // A long toast wraps rather than running off the screen: at most
            // 60 columns, less on a narrow one.
            const cols = ctx.area.width / ctx.cellW;
            SizeSpec width;
            width.max = cols - 4 < 60 ? (cols - 4 > 8 ? cols - 4 : 8) : 60;
            Builder b;
            uint[] lines;
            foreach (ref t; toasts)
                lines ~= b.add(Widget(kind: WidgetKind.text, text: t.text,
                    slot: Slot.textPrimary, wrap: TextWrap.greedy, width: width,
                    textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.body)));
            toastLayer = .place(b.finish(band(b, lines, fullWidth: false)), cols,
                ctx.area.height / ctx.cellH, ctx.area.x + ctx.cellW, ctx.area.y,
                ctx.cellW, ctx.cellH, Place.top);
            // Top-right: clear of the prompt, which a terminal keeps at the left.
            toastLayer.x = ctx.area.x + ctx.area.width
                - (toastLayer.bounds.width + 1) * ctx.cellW;
        }
    }

    // A placed page covers the entire workspace, even under a sheet.
    private size_t opaquePageIndex() const @safe pure nothrow @nogc
    {
        foreach_reverse (i, ref l; layers)
            if (l.opaque && !l.empty)
                return i;
        return layers.length;
    }

    /// Whether this frame's layers hide the workspace.
    bool coversWorkspace() const @safe pure nothrow @nogc => opaquePageIndex < layers.length;

    /// Paint the visible stack bottom to top, then the toasts.
    void paint(H)(ref H h, in ChromeTheme theme) @system
    {
        const start = opaquePageIndex;
        foreach (ref l; layers[start == layers.length ? 0 : start .. $])
            paintLayer(h, l, theme);
        paintLayer(h, toastLayer, theme);
    }

    /**
    A tap or click at pixel (`x`, `y`): true when a surface took it. A hit on
    the top surface activates it; a tap elsewhere while one is modal cancels
    it (the scrim).
    */
    bool tap(int x, int y) @system
    {
        if (pointerClaimed)
        {
            pointerClaimed = false;
            return true;
        }
        if (!stack.length || !layers.length)
            return false;
        auto top = &layers[$ - 1];
        if (top.contains(x, y))
        {
            const id = top.hitAt(x, y);
            auto hit = stack[$ - 1];
            if (id && hit.activate(id))
                remove(hit);
            return true;
        }
        stack[$ - 1].cancel();
        pop();
        return true;
    }

    /**
    What the pointer at pixel (`x`, `y`) is over on the top surface
    (`INP29`): a target is a control unless the surface says otherwise
    ($(LREF PointerAffordances)); its blank space, and the scrim around it,
    are inert. The bar is the caller's to test, which knows where it is drawn.
    */
    Affordance affordanceAt(int x, int y) @system
    {
        if (!stack.length || !layers.length)
            return Affordance.inert;
        auto top = &layers[$ - 1];
        if (!top.contains(x, y))
            return Affordance.inert;
        const id = top.hitAt(x, y);
        if (id == 0)
            return Affordance.inert;
        if (auto a = cast(PointerAffordances) stack[$ - 1])
            return a.affordanceOf(id);
        return Affordance.activate;
    }

    /// Delivers raw pointer phases before discrete tap or scroll handling.
    bool pointer(in PointerEvent p) @system
    {
        if (!stack.length || !layers.length)
            return false;
        auto target = cast(PointerSurface) stack[$ - 1];
        if (target is null)
            return false;
        if (p.action == PointerAction.press)
            pointerClaimed = false;
        ref layer = layers[$ - 1];
        if (layer.cellW <= 0 || layer.cellH <= 0)
            return false;
        PointerEvent local = p;
        local.pos = Point(p.pos.x - layer.x, p.pos.y - layer.y);
        const used = target.pointer(local, layer.tree, layer.frames, Size(layer.cellW, layer.cellH));
        pointerClaimed |= used;
        changed |= used;
        return used;
    }

    /// Cancels previews when the window loses focus.
    void cancelPointer() @system
    {
        if (stack.length)
            if (auto target = cast(PointerSurface) stack[$ - 1])
                target.cancelPointer();
        pointerClaimed = false;
        changed = true;
    }

    /// Enter on the top surface.
    void confirm() @system
    {
        if (!stack.length)
            return;
        auto top = stack[$ - 1];
        if (top.confirm())
            remove(top);
    }

    /// A key nothing bound, to the top surface; true when it used it.
    bool key(in KeyEvent k) @system
    {
        if (!stack.length)
            return false;
        const used = stack[$ - 1].key(k);
        changed |= used;
        return used;
    }

    /// A paste while a surface is modal: to the top surface when it takes
    /// pastes (`Pasteable`); true when used.
    bool paste(scope const(char)[] text) @system
    {
        if (!stack.length)
            return false;
        auto target = cast(Pasteable) stack[$ - 1];
        if (target is null)
            return false;
        const used = target.paste(text);
        changed |= used;
        return used;
    }

    /// Whether the top surface has a field with the keyboard (`EDI9`).
    bool editing() const @system
    {
        if (stack.length == 0)
            return false;
        auto top = cast(const TextInputSurface) stack[$ - 1];
        return top !is null && top.editing;
    }

    /**
    A wheel or a drag while a surface is modal: to the top surface when it
    scrolls. True whenever one is modal — nothing beneath scrolls then.
    */
    /// Whether the top surface scrolls itself (`Scrollable`).
    bool topScrolls() @safe => stack.length && cast(Scrollable) stack[$ - 1] !is null;

    bool scroll(in WheelEvent w) @system
    {
        if (!stack.length)
            return false;
        if (auto s = cast(Scrollable) stack[$ - 1])
        {
            s.scroll(w);
            changed = true;
        }
        return true;
    }

    /// One frame of the top surface's scroll motion; true while it needs
    /// the next frame.
    bool animate(float dt) @system
    {
        if (!stack.length)
            return false;
        if (auto s = cast(Scrollable) stack[$ - 1])
            if (s.animate(dt))
            {
                changed = true;
                return true;
            }
        return false;
    }

    /// The top surface's scroll body and its layer this frame, for a press
    /// on its bar; null when it has none.
    ScrollBody* topScrolling(out Layer layer) @safe
    {
        if (!stack.length || layers.length != stack.length)
            return null;
        if (auto s = cast(Scrollable) stack[$ - 1])
        {
            layer = layers[$ - 1];
            return s.scrolling();
        }
        return null;
    }

    /// Escape or Back: the top surface's safe answer.
    void cancel() @system
    {
        if (!stack.length)
            return;
        stack[$ - 1].cancel();
        pop();
    }

    /**
    Removes `s` without asking it, wherever it now is: an action may push a surface of
    its own (Paste raises the paste guard) before the one it ran on closes, and popping
    the top would close the new one instead. Also for one whose question is over.
    */
    void remove(Surface s) @safe pure nothrow
    {
        foreach_reverse (i, t; stack)
            if (t is s)
            {
                stack = stack[0 .. i] ~ stack[i + 1 .. $];
                if (layers.length > i)
                    layers = layers[0 .. i] ~ layers[i + 1 .. $];
                changed = true;
                return;
            }
    }

    private void pop() @safe pure nothrow
    {
        stack = stack[0 .. $ - 1];
        changed = true;
        if (layers.length > stack.length)
            layers = layers[0 .. stack.length];
    }
}

/**
Places `s` (`TCF10`): a page fills the area; a sheet runs along its bottom; an
anchored card goes above its subject, else below it — never over it — and
becomes a sheet when it fits neither side or `ui.overlayStyle` is `sheet`.
*/
/// The widest a page or a sheet gets, in columns (`TPG19`, D47).
enum maxSurfaceCols = 100;

Layer placeOne(Surface s, in SurfaceContext ctx, ref HitRegistry hits) @safe
{
    if (auto p = cast(SelfPlaced) s)
    {
        auto l = p.placeIn(ctx, hits);
        if (!l.empty)
            return l;
    }
    const cols = ctx.area.width / ctx.cellW, rows = ctx.area.height / ctx.cellH;
    // A page or a sheet stops at `maxSurfaceCols`, centred (`TPG19`): on a
    // tablet a full-width settings row put its control 2,900 px from its label.
    const capped = cols > maxSurfaceCols ? maxSurfaceCols : cols;
    const x = ctx.area.x + (cols - capped) / 2 * ctx.cellW;
    final switch (s.placement)
    {
        case Placement.page:
        {
            // Full screen: the pill or the rail is covered too (D49).
            const pa = ctx.pageArea.width > 0 ? ctx.pageArea : ctx.area;
            const pcols = pa.width / ctx.cellW, prows = pa.height / ctx.cellH;
            const pcap = pcols > maxSurfaceCols ? maxSurfaceCols : pcols;
            // The page builds for the area it fills: built for the panes'
            // area, it left the opener's rows blank at its foot.
            SurfaceContext pctx = ctx;
            pctx.area = pa;
            auto page = place(s.build(pctx, pcap, hits), pcap, prows,
                pa.x + (pcols - pcap) / 2 * ctx.cellW, pa.y, ctx.cellW, ctx.cellH, Place.top);
            page.opaque = true; // the panes and the opener do not show through
            page.backdrop = pa;
            return page;
        }
        case Placement.panel:
            const pc = ctx.panelArea.width / ctx.cellW, pr = ctx.panelArea.height / ctx.cellH;
            auto panel = place(s.build(ctx, pc, hits), pc, pr, ctx.panelArea.x, ctx.panelArea.y,
                ctx.cellW, ctx.cellH, Place.top);
            // Beside the rail the panel is its whole area — the pixels its
            // whole cells leave over too — with a rule against the panes.
            if (ctx.panelFull)
            {
                panel.panel = ctx.panelArea;
                panel.edgeWidth = ctx.ruleWidth;
            }
            return panel;
        case Placement.sheet:
            return place(s.build(ctx, capped, hits), capped, rows, x, ctx.area.y, ctx.cellW,
                ctx.cellH, Place.bottom);
        case Placement.anchored:
            if (ctx.style == OverlayStyle.anchored && ctx.subject.height > 0)
            {
                Layer card;
                if (anchor(s, ctx, hits, card))
                    return card;
            }
            return place(s.build(ctx, capped, hits), capped, rows, x, ctx.area.y, ctx.cellW,
                ctx.cellH, Place.bottom);
    }
}

/// The card above the subject, else below it; false when it fits neither.
private bool anchor(Surface s, in SurfaceContext ctx, ref HitRegistry hits, out Layer card) @safe
{
    const cols = ctx.area.width / ctx.cellW;
    const width = cols - 2 > 20 ? (cols - 2 < 60 ? cols - 2 : 60) : cols;
    auto l = place(s.build(ctx, width, hits), width, ctx.area.height / ctx.cellH, 0, 0,
        ctx.cellW, ctx.cellH, Place.top);
    const h = l.bounds.height * ctx.cellH, w = l.bounds.width * ctx.cellW;

    // Horizontally: start at the subject, slid back inside the area.
    int x = ctx.subject.x;
    if (x + w > ctx.area.x + ctx.area.width)
        x = ctx.area.x + ctx.area.width - w;
    if (x < ctx.area.x)
        x = ctx.area.x;

    const above = ctx.subject.y - h;
    const below = ctx.subject.y + ctx.subject.height;
    if (above >= ctx.area.y)
        l.y = above;
    else if (below + h <= ctx.area.y + ctx.area.height)
        l.y = below;
    else
        return false;
    l.x = x;
    card = l;
    return true;
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    private final class Probe : Surface, PointerSurface
    {
        Placement where;
        int lines;
        bool cancelled, confirmed;
        size_t activated;
        int builtCols; // the width `build` was given
        Rect builtArea; // the area `build` was given
        Surfaces* host;     // where `activate` pushes `next`
        Surface next;
        bool capturePointer, pointerCancelled;
        PointerEvent lastPointer;
        Size lastCellPixels;
        HitBlock ok; // its button's block, as the last build was given it

        this(Placement where, int lines) @safe pure nothrow
        {
            this.where = where;
            this.lines = lines;
        }

        WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe
        {
            import chrome : band, button, label;
            import sparkles.ui.widget : Builder;

            builtCols = cols;
            builtArea = ctx.area;
            Builder b;
            uint[] rows;
            foreach (_; 0 .. lines - 1)
                rows ~= label(b, "line");
            ok = hits.block(HitKey("surfaces.probe"));
            rows ~= button(b, "✓", "OK", ctx.labels, ok.id);
            return b.finish(band(b, rows, fullWidth: false));
        }

        Placement placement() const @safe => where;
        bool activate(size_t id) @system
        {
            activated = id;
            if (next !is null)
                host.push(next);
            return true;
        }
        bool confirm() @system { confirmed = true; return true; }
        void cancel() @system { cancelled = true; }
        bool key(in KeyEvent k) @system { return false; }
        bool pointer(in PointerEvent p, in WidgetTree tree,
            scope const(Frame)[] frames, Size cellPixels = Size(1, 1)) @system
        {
            lastPointer = p;
            lastCellPixels = cellPixels;
            return capturePointer;
        }
        void cancelPointer() @system { pointerCancelled = true; }
    }
}

/// Raw phases retain every pixel, outside positions, and suppress discrete taps.
@("surfaces.Surfaces.pointerCaptureAndFocusLoss")
@system unittest
{
    import sparkles.input.events : PointerButton;

    SurfaceContext ctx = {area: Rect(20, 40, 800, 480), cellW: 10, cellH: 20};
    HitRegistry hits;
    Surfaces s;
    auto probe = new Probe(Placement.sheet, 2);
    probe.capturePointer = true;
    s.push(probe);
    s.place(ctx, hits);
    const layer = s.layers[$ - 1];
    assert(s.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(layer.x + 20, layer.y + 20))));
    assert(probe.lastPointer.pos == Point(20, 20));
    assert(probe.lastCellPixels == Size(10, 20));
    assert(s.pointer(PointerEvent(action: PointerAction.drag,
        button: PointerButton.left, pos: Point(layer.x + 21, layer.y + 21))));
    assert(probe.lastPointer.pos == Point(21, 21), "sub-cell pixels survive routing");
    assert(s.pointer(PointerEvent(action: PointerAction.drag,
        button: PointerButton.left, pos: Point(layer.x - 20, layer.y - 20))));
    assert(probe.lastPointer.pos == Point(-20, -20), "capture receives outside positions");
    assert(s.tap(layer.x + 20, layer.y + 20) && probe.activated == 0);
    s.cancelPointer();
    assert(probe.pointerCancelled && s.modal);
}

@("surfaces.anchor.neverCoversTheSubject")
@safe unittest
{
    // An 80×24 area of 10×20 cells; the subject is a line near the bottom.
    SurfaceContext ctx = {area: Rect(0, 0, 800, 480), cellW: 10, cellH: 20,
        subject: Rect(50, 400, 300, 20)};
    HitRegistry hits;
    auto p = new Probe(Placement.anchored, 3);

    const above = placeOne(p, ctx, hits);
    assert(above.y + above.bounds.height * 20 <= 400, "above the subject");

    // Near the top: no room above, so below.
    ctx.subject = Rect(50, 20, 300, 20);
    const below = placeOne(p, ctx, hits);
    assert(below.y >= 40, "below the subject, not over it");

    // A subject filling the middle of a short area: neither fits — a sheet.
    ctx.area = Rect(0, 0, 800, 100);
    ctx.subject = Rect(0, 40, 800, 20);
    const sheet = placeOne(p, ctx, hits);
    assert(sheet.x == 0 && sheet.y + sheet.bounds.height * 20 == 100, "the sheet fallback");

    // `ui.overlayStyle = sheet` always sheets.
    ctx.area = Rect(0, 0, 800, 480);
    ctx.subject = Rect(50, 400, 300, 20);
    ctx.style = OverlayStyle.sheet;
    const forced = placeOne(p, ctx, hits);
    assert(forced.y + forced.bounds.height * 20 == 480);
}

@("surfaces.Surfaces.tapsAndKeysReachTheTop")
@system unittest
{
    SurfaceContext ctx = {area: Rect(0, 0, 800, 480), cellW: 10, cellH: 20};
    HitRegistry hits;
    Surfaces s;
    auto a = new Probe(Placement.sheet, 2);
    s.push(a);
    s.place(ctx, hits);
    assert(s.modal);

    // A tap outside the sheet cancels it (the scrim).
    assert(s.tap(5, 5));
    assert(a.cancelled && !s.modal);

    auto b = new Probe(Placement.sheet, 2);
    s.push(b);
    s.place(ctx, hits);
    // The button is on the sheet's last row, one cell in.
    assert(s.tap(15, 470));
    assert(b.activated == b.ok.id && !s.modal);

    auto c = new Probe(Placement.sheet, 1);
    s.push(c);
    s.confirm();
    assert(c.confirmed && !s.modal);
}

@("surfaces.placeOne.aPageIsFullScreen")
@safe unittest
{
    // The panes sit under a 3-row pill band; a page takes the band too, a
    // sheet stays in the panes' area (D49).
    SurfaceContext ctx = {area: Rect(0, 60, 400, 600), pageArea: Rect(0, 0, 400, 660),
        cellW: 10, cellH: 20};
    HitRegistry hits;
    auto probe = new Probe(Placement.page, 3);
    const page = placeOne(probe, ctx, hits);
    assert(page.y == 0 && page.backdrop == Rect(0, 0, 400, 660));
    // It builds for the rows it fills, not the panes' (a blank foot).
    assert(probe.builtArea == Rect(0, 0, 400, 660));
    const sheet = placeOne(new Probe(Placement.sheet, 2), ctx, hits);
    assert(sheet.y + sheet.bounds.height * 20 == 660 && sheet.y > 60);
}

@("surfaces.Surfaces.anActionThatPushesKeepsWhatItPushed")
@system unittest
{
    // Paste in the selection menu raises the paste guard before the menu
    // closes: closing the menu must not close the guard.
    SurfaceContext ctx = {area: Rect(0, 0, 800, 480), cellW: 10, cellH: 20};
    Surfaces s;
    HitRegistry hits;
    auto menu = new Probe(Placement.sheet, 2);
    auto guard = new Probe(Placement.sheet, 2);
    menu.host = &s;
    menu.next = guard;
    s.push(menu);
    s.place(ctx, hits);
    assert(s.tap(15, 470));
    assert(menu.activated == menu.ok.id);
    assert(s.stack.length == 1 && s.stack[0] is guard, "the guard is up, the menu gone");
}

@("surfaces.Surfaces.toastsExpire")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;

    Surfaces s;
    s.toast("Copied by nvim", 30.msecs);
    assert(s.active && !s.modal);
    assert(!s.expire());
    Thread.sleep(40.msecs);
    assert(s.expire() && !s.active);
}

@("surfaces.placeOne.aWideScreenCapsPagesAndSheets")
@safe unittest
{
    // A tablet: 300 columns of 10-pixel cells. A page and a sheet get 100,
    // centred; the page still hides the panes beside it (`TPG19`).
    SurfaceContext ctx = {area: Rect(0, 0, 3000, 480), cellW: 10, cellH: 20};
    auto page = new Probe(Placement.page, 3);
    HitRegistry hits;
    const p = placeOne(page, ctx, hits);
    assert(page.builtCols == maxSurfaceCols && p.x == 1000);
    assert(p.opaque && p.backdrop == ctx.area);

    auto sheet = new Probe(Placement.sheet, 3);
    const s = placeOne(sheet, ctx, hits);
    assert(sheet.builtCols == maxSurfaceCols && s.x == 1000);

    // A phone's 50 columns are not touched.
    ctx.area = Rect(0, 0, 500, 480);
    const narrow = placeOne(page, ctx, hits);
    assert(page.builtCols == 50 && narrow.x == 0);
}

@("surfaces.Surfaces.opaquePageStillCoversWorkspaceUnderSheet")
@safe unittest
{
    SurfaceContext ctx = {area: Rect(0, 0, 800, 480), cellW: 10, cellH: 20};
    HitRegistry hits;
    Surfaces s;
    s.push(new Probe(Placement.sheet, 2));
    s.place(ctx, hits);
    assert(!s.coversWorkspace);
    s.push(new Probe(Placement.page, 3));
    s.push(new Probe(Placement.sheet, 1));
    s.place(ctx, hits);
    assert(s.coversWorkspace && s.opaquePageIndex == 1);
    s.pop();
    assert(s.coversWorkspace);
    s.pop();
    assert(!s.coversWorkspace);
}
