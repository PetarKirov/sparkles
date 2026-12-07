/**
The overlay layer (`docs/specs/ui/popup.md` `LYR1`–`LYR12`, `POP3`, `POP6`,
`POP7`): which nodes of a tree are overlays, the order they paint and are hit
in, and the frame-built arena a container routes against.

$(B An overlay is authored as a child of its anchor) (`POP3`). A
$(REF_ALTTEXT `WidgetKind.popup`, WidgetKind, sparkles,ui,widget) node that is not the tree's root is
one: layout takes it out of its parent's flow (`LYR7`) and places it against
the parent's rect with $(REF place, sparkles,ui,overlay,place); only its
$(I emission) moves — the display list and the hit walks visit it after the
flow, in band order, outside every ancestor's clip. There is no reparenting
and no portal, and a root `popup` is just a surface: there is nothing for it
to float out of.

$(B Openness is membership) (`LYR1`, `LYR9`). An overlay is open for a frame
because its node is in that frame's tree; no record carries a visible flag,
and a closed overlay is one the view stopped building. $(LREF eachOverlay) is
the one ordering every walk uses, so the display list, $(REF hoverTargets,
sparkles,ui,state), $(REF keyTargets, sparkles,ui,state) and
$(LREF overlayArena) cannot disagree about which overlay is on top.

$(B Order.) Bands paint in the order `adorn`, `popup`, `hint`, `notify`
(`LYR2`); within a band, overlays paint in tree order, which puts a nested
overlay after the one it was authored in. An overlay inside another takes the
higher of the two bands, so a child never sorts below its parent and every
record's parent is strictly earlier in the arena (`LYR4`). Hits go the other
way: the last target wins (`LYR1`). An overlay that is closing still paints
but takes no hits (`LYR10`), nor does anything nested in it.
*/
module sparkles.ui.overlay.arena;

import sparkles.ui.geometry : Point, Rect;
import sparkles.base.geometry : Align, Side;
import sparkles.ui.overlay.place : Adjust, FlipRule;
import sparkles.ui.overlay.policy : DismissReason, OpenCause;
import sparkles.ui.widget : Visibility, WidgetKind, WidgetTree;

/**
The band an overlay paints in (`LYR2`, `LYR12`). The vocabulary is closed and
there is no integer priority: a caller names what an overlay $(I is), never
how far up it should go.
*/
enum OverlayBand : ubyte
{
    /// Adornments over the content: the dock's drop hint (`DCK5`). Never a
    /// dismissal parent, never focusable.
    adorn,
    /// Menus, dropdowns, context menus, dialogs: the only band in the
    /// dismissal stack.
    popup,
    /// Tooltips and hover cards: never a dismissal parent, never focusable.
    hint,
    /// Notifications (`WGT16`): visible and clickable over a modal overlay.
    notify,
}

/**
How an overlay takes keyboard focus (`MDL3`). There is no default shared
across surface kinds: a tooltip, a menu and a dialog each name theirs
(`sparkles.ui.overlay.surfaces`).
*/
enum OverlayFocus : ubyte
{
    none,    /// never focused: a tooltip, a hover card
    enter,   /// in the focus order right after its trigger; Tab leaves it (`MDL4`)
    contain, /// the whole focus order while open; Tab wraps inside it (a dialog)
}

/**
What a view declares about one overlay, on its node (`Widget.overlay`). Every
field is a value (`POP4`); the placement fields are $(REF PlaceRequest,
sparkles,ui,overlay,place)'s, and layout makes the request from them.
*/
struct OverlaySpec
{
    OverlayBand band = OverlayBand.popup; ///
    Side side = Side.bottom;              /// the side of the anchor asked for
    Align alignment = Align.start;        /// the gravity along the anchor's edge
    int gap;                              /// cells between the anchor and the overlay
    int shift;                            /// cells along the edge
    ubyte adjust = Adjust.standard;       /// which adjustments may fire
    FlipRule flipRule;                    ///
    /// Cover the anchor instead of sitting beside it: the overlay takes the
    /// anchor's rect exactly — an adornment such as the dock's drop hint.
    bool cover;
    /// Anchor to `anchor`, a rect in the parent's own cells (from its
    /// origin), instead of to the parent's whole rect.
    bool hasAnchor;
    /// ditto
    Rect anchor;
    /// The overlay is animating out (`LYR10`): it paints, and takes no hits.
    bool closing;
    /// What opened it (`TRG5`), for placement and timing alike.
    OpenCause cause;
    /// Why it is closing (`DSM2`): the reason the dismissal plan named, so a
    /// recording can assert the close as a value. `none` while open.
    DismissReason reason;
    /// Blocks the pointer from everything beneath it (`MDL1`): the hit lists
    /// cut below its entries. Derived from the open overlays each frame
    /// (`MDL2`), never held as a flag elsewhere.
    bool modal;
    /// How it takes keyboard focus (`MDL3`); each surface preset says.
    OverlayFocus focus;
}

/// The most overlays one frame holds (`POP7`). An overlay past it is not in
/// the arena, is not painted and takes no hits; $(LREF OverlayArena.overflowed)
/// says it happened.
enum size_t maxOverlays = 16;

/// Whether node `idx` of `tree` is an overlay: a `popup` that is not the root.
bool floats(in WidgetTree tree, uint idx) @safe pure nothrow @nogc
    => idx != tree.root && idx < tree.nodes.length && tree.nodes[idx].kind == WidgetKind.popup;

/// Whether `tree` has any overlay at all — the walks' fast path.
bool hasOverlays(in WidgetTree tree) @safe pure nothrow @nogc
{
    foreach (i, ref n; tree.nodes)
        if (n.kind == WidgetKind.popup && i != tree.root)
            return true;
    return false;
}

/// "No enclosing overlay", as $(LREF eachOverlay) reports a parent.
enum uint noOverlay = uint.max;

/**
Calls `visit(idx, parent, closing)` for each open overlay of `tree`, as
`frames` laid it out, in paint order
(`LYR1`): band by band, in tree order within a band, at most
$(LREF maxOverlays) of them. `parent` is the node of the nearest enclosing
overlay, or $(LREF noOverlay); `closing` is whether this overlay or one it
is nested in is closing (`LYR10`). An overlay under a node that is not
visible is not open, nor is one whose anchor layout found scrolled out of
view (`Frame.overlayHidden`): either way its anchor is not drawn, and neither
is anything nested in it.

Every walk that visits overlays — the display list, the hit and key targets,
the arena — goes through this, so they agree on the order and on the cap.
*/
void eachOverlay(alias visit, F)(in WidgetTree tree, in F[] frames)
{
    if (!tree.nodes.length || !hasOverlays(tree))
        return;
    size_t count;
    foreach (band; OverlayBand.min .. OverlayBand.max + 1)
    {
        void walk(uint idx, int enclosing, uint parent, bool closing)
        {
            foreach (ci; tree.nodes[idx].children)
            {
                ref const child = tree.nodes[ci];
                if (child.visibility != Visibility.visible)
                    continue;
                if (floats(tree, ci))
                {
                    if (frames[ci].overlayHidden)
                        continue;
                    const own = cast(int) child.overlay.band;
                    const eff = own > enclosing ? own : enclosing;
                    const shut = closing || child.overlay.closing;
                    if (eff == band && count < maxOverlays)
                    {
                        ++count;
                        visit(ci, parent, shut);
                    }
                    walk(ci, eff, ci, shut);
                }
                else
                    walk(ci, enclosing, parent, closing);
            }
        }
        walk(tree.root, -1, noOverlay, false);
    }
}

/// How many overlays `tree` has open, cap or no cap.
private size_t openOverlays(F)(in WidgetTree tree, in F[] frames)
{
    if (!tree.nodes.length || !hasOverlays(tree))
        return 0;
    size_t count;
    void walk(uint idx)
    {
        foreach (ci; tree.nodes[idx].children)
        {
            if (tree.nodes[ci].visibility != Visibility.visible)
                continue;
            if (floats(tree, ci))
            {
                if (frames[ci].overlayHidden)
                    continue;
                ++count;
            }
            walk(ci);
        }
    }
    walk(tree.root);
    return count;
}

/**
A handle on one overlay of one frame (`LYR3`): its slot in the arena and the
arena's generation. A handle from an earlier frame names a generation the
arena no longer has, so it is told apart from a live one rather than silently
naming whatever overlay took its slot. `gen == 0` is no overlay.
*/
struct OverlayId
{
    uint slot; ///
    uint gen;  ///

    /// Whether this names an overlay at all.
    bool opCast(T : bool)() const @safe pure nothrow @nogc => gen != 0;
}

/// One open overlay of a frame.
struct OverlayRecord
{
    OverlayId id;             ///
    uint node;                /// its node in the frame's tree
    /// The record of the nearest enclosing overlay — always earlier in the
    /// arena (`LYR4`) — or `-1`.
    int parent = -1;
    OverlayBand band;         /// the band it paints in: its own, or its parent's if higher
    Rect rect;                /// where layout placed it
    bool closing;             /// animating out: paints, takes no hits (`LYR10`)
    size_t key;               /// its node's `Widget.key`, for finding it next frame
    OpenCause cause;          /// what opened it (`TRG5`)
    DismissReason reason;     /// why it is closing (`DSM2`); `none` while open
    bool modal;               /// it blocks what lies beneath it (`MDL1`)
    /// Placement refused it: `rect` is the best attempt (`Frame.overlayRefused`).
    bool refused;
    /// The band it asked for; `band` may be a parent's, higher. Keys go by
    /// this one: a tooltip inside a notification is still a tooltip.
    OverlayBand ownBand;
}

/**
The overlays one frame has open, in paint order (`LYR1`): index order is paint
order, and hit order is the reverse. Built from a laid-out tree by
$(LREF overlayArena); a container keeps the last painted frame's and routes
against it (`LYR5`). Bounded (`POP7`): no allocation, ever.
*/
struct OverlayArena
{
    private OverlayRecord[maxOverlays] store;
    private uint count;
    uint gen = 1;    /// this frame's generation (`LYR3`)
    bool overflowed; /// the tree declared more than `maxOverlays` open overlays

@safe pure nothrow @nogc:

    /// The records, in paint order.
    inout(OverlayRecord)[] opSlice() inout return => store[0 .. count];

    /// How many overlays are open.
    size_t length() const => count;

    /// Whether `id` names an overlay of this frame.
    bool isOpen(OverlayId id) const => id.gen != 0 && id.gen == gen && id.slot < count;

    /// The record `id` names; `id` must be open.
    ref const(OverlayRecord) opIndex(OverlayId id) const return
    in (isOpen(id), "a stale or empty overlay handle")
        => store[id.slot];

    /// The overlay keyed `key` this frame, or no overlay.
    OverlayId idOf(size_t key) const
    {
        if (key != 0)
            foreach (ref r; store[0 .. count])
                if (r.key == key)
                    return r.id;
        return OverlayId.init;
    }

    /// The overlay at node `node` this frame, or no overlay.
    OverlayId idOfNode(uint node) const
    {
        foreach (ref r; store[0 .. count])
            if (r.node == node)
                return r.id;
        return OverlayId.init;
    }

    /// Whether `candidate` is `ancestor` or nested in it (`LYR4`): a walk up
    /// the parent links, which only ever point earlier.
    bool isWithin(OverlayId ancestor, OverlayId candidate) const
    {
        if (!isOpen(ancestor) || !isOpen(candidate))
            return false;
        for (int i = cast(int) candidate.slot; i >= 0; i = store[i].parent)
            if (i == cast(int) ancestor.slot)
                return true;
        return false;
    }

    /// The topmost open overlay in `band`, or no overlay.
    OverlayId topmost(OverlayBand band) const
    {
        foreach_reverse (ref r; store[0 .. count])
            if (r.band == band)
                return r.id;
        return OverlayId.init;
    }

    /**
    The topmost overlay under `p` that takes hits, or no overlay — the
    top-layers rung of the routing precedence (`LYR5`, `DCK13`): front to
    back, so a point an overlay covers is its overlay's however far the
    overlay strayed from the pane it was authored in. A closing overlay is
    passed over (`LYR10`).
    */
    OverlayId at(Point p) const
    {
        foreach_reverse (ref r; store[0 .. count])
            if (!r.closing && r.rect.contains(p))
                return r.id;
        return OverlayId.init;
    }
}

/**
The arena of the overlays `tree` has open, as `frames` laid them out: the
records in paint order, each with its parent, band and rect. `gen` is the
frame's generation; a host counting frames passes its count, so a handle kept
from an earlier frame reads as stale.
*/
// A frame type without the verdict (a test's bare rects) was never refused.
private bool refusedOf(F)(in F f)
{
    static if (__traits(hasMember, F, "overlayRefused"))
        return f.overlayRefused;
    else
        return false;
}

OverlayArena overlayArena(F)(in WidgetTree tree, in F[] frames, uint gen = 1)
if (__traits(compiles, (in F f) { Rect r = f.rect; }))
in (frames.length == tree.nodes.length, "frames must be the layout of exactly this tree")
{
    OverlayArena a;
    a.gen = gen == 0 ? 1 : gen;
    eachOverlay!((uint idx, uint parent, bool closing) {
        int p = -1;
        if (parent != noOverlay)
            foreach (k, ref r; a.store[0 .. a.count])
                if (r.node == parent)
                    p = cast(int) k;
        assert(parent == noOverlay || p >= 0, "a parent is always earlier (LYR4)");
        const own = tree.nodes[idx].overlay.band;
        const band = p >= 0 && a.store[p].band > own ? a.store[p].band : own;
        a.store[a.count] = OverlayRecord(OverlayId(a.count, a.gen), idx, p, band,
            frames[idx].rect, closing, tree.nodes[idx].key, tree.nodes[idx].overlay.cause,
            tree.nodes[idx].overlay.reason, tree.nodes[idx].overlay.modal,
            refusedOf(frames[idx]), own);
        ++a.count;
    })(tree, frames);
    a.overflowed = openOverlays(tree, frames) > a.count;
    return a;
}

/**
The overlays a key is offered to, front to back, before the base view
(`LYR11`), written to `into`; returns how many.

First refusal: the frontmost overlay sees the key first, and one that does
not bind it passes it to the next, and the last to the base view, so an
unbound key falls through instead of being swallowed. Only the bands that
take focus are offered keys (`popup`, `notify`): a tooltip or an adornment
never sees one, nor does an overlay animating out (`LYR10`). A modal overlay
ends the order: nothing beneath it, the base view included, is offered the
key, and `cutByModal` says so.
*/
size_t keyOrder(in OverlayArena arena, ref OverlayId[maxOverlays] into, out bool cutByModal)
    @safe pure nothrow @nogc
{
    size_t n;
    foreach_reverse (ref r; arena[])
    {
        if (r.closing)
            continue;
        // A modal overlay cuts the order whatever its band, as it cuts the
        // hit lists (`MDL1`); only a band that takes focus is offered keys.
        if (r.ownBand == OverlayBand.popup || r.ownBand == OverlayBand.notify)
            into[n++] = r.id;
        if (r.modal)
        {
            cutByModal = true;
            break;
        }
    }
    return n;
}

// ---------------------------------------------------------------------------
// Tests: the overlay layer end to end — layout, paint, hits, the arena.
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.ui.widget : Builder, Widget;

    // A column of `rows` one-cell rows, the second of which carries `over`
    // as an overlay child; `clipRows` > 0 makes the column a viewport that
    // tall, inside a ten-row surface. Returns the tree; the anchor row is
    // node `anchorOut`.
    private WidgetTree anchoredTree(ref Builder b, uint[] over, out uint anchorOut,
        int rows = 4, int clipRows = 0, int scroll = 0) @safe
    {
        import sparkles.ui.geometry : SizeSpec;
        uint[] col;
        foreach (i; 0 .. rows)
        {
            uint[] kids = [b.add(Widget(kind: WidgetKind.text, text: "row"))];
            if (i == 1)
                kids ~= over;
            const r = b.add(Widget(kind: WidgetKind.row, children: kids, hitId: 100 + i));
            if (i == 1)
                anchorOut = r;
            col ~= r;
        }
        if (!clipRows)
            return b.finish(b.add(Widget(kind: WidgetKind.column, children: col,
                width: SizeSpec.fixed(40))));
        const viewport = b.add(Widget(kind: WidgetKind.column, children: col,
            width: SizeSpec.fixed(40), height: SizeSpec.fixed(clipRows), clipY: true,
            childOffset: Point(0, scroll)));
        return b.finish(b.add(Widget(kind: WidgetKind.column, children: [viewport],
            width: SizeSpec.fixed(40), height: SizeSpec.fixed(10))));
    }

    private uint popupOf(ref Builder b, string text, OverlaySpec spec = OverlaySpec.init,
        size_t hit = 0, size_t key = 0) @safe
        => b.add(Widget(kind: WidgetKind.popup, overlay: spec, hitId: hit, key: key,
            children: [b.add(Widget(kind: WidgetKind.text, text: text))]));
}

/// An overlay leaves its parent's flow (`LYR7`) and hangs off the parent's
/// rect (`POP3`): the rows below it do not move, and it sits under its anchor.
@("overlay.arena.outOfFlowAndAnchored")
@safe unittest
{
    import sparkles.ui.layout : layout;

    auto b = Builder();
    uint anchor;
    const pop = popupOf(b, "menu item");
    auto tree = anchoredTree(b, [pop], anchor);
    const frames = layout(tree);

    auto plain = Builder();
    uint plainAnchor;
    auto bare = anchoredTree(plain, [], plainAnchor);
    const bareFrames = layout(bare);
    foreach (i; 0 .. tree.nodes[tree.root].children.length)
        assert(frames[tree.nodes[tree.root].children[i]].rect
            == bareFrames[bare.nodes[bare.root].children[i]].rect, "the flow is untouched");
    assert(frames[anchor].rect.width == 3, "the anchor does not grow to hold it");
    assert(frames[pop].rect == Rect(0, 2, 9, 1), "below its anchor, at the anchor's start");
}

/// An overlay escapes every ancestor's clip, in paint and in hits (`LYR5`,
/// `LYR8`): it paints after the flow, outside the viewport's scissor, and its
/// target is whole and last, so it wins the point it covers.
@("overlay.arena.escapesTheClipItWasAuthoredIn")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : hitAt, hoverTargets;
    import sparkles.ui.style : defaultTwoslashPalette, Slot;

    auto b = Builder();
    uint anchor;
    const pop = b.add(Widget(kind: WidgetKind.popup, slot: Slot.surface, paintBackground: true,
        hitId: 7, children: [b.add(Widget(kind: WidgetKind.text, text: "a\nb\nc"))]));
    // A two-row viewport: the anchor is its second row, the popup hangs three
    // rows below it — past the viewport's bottom.
    auto tree = anchoredTree(b, [pop], anchor, rows: 4, clipRows: 2);
    const frames = layout(tree);
    assert(frames[pop].rect == Rect(0, 2, 1, 3));

    const ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    size_t fill = size_t.max, popClip = size_t.max;
    foreach (i, ref op; ops)
    {
        if (op.kind == OpKind.popClip)
            popClip = i;
        if (op.kind == OpKind.fillRect && op.rect == frames[pop].rect)
            fill = i;
    }
    assert(fill != size_t.max && popClip != size_t.max && fill > popClip,
        "painted after the viewport's scissor is popped");

    const targets = hoverTargets(tree, frames);
    assert(targets[$ - 1].hitId == 7 && targets[$ - 1].rect == frames[pop].rect,
        "the last target, unclipped");
    assert(hitAt(targets, 0.5f, 2.5f) == 7, "over the row it covers, it wins");
    assert(hitAt(targets, 2.5f, 2.5f) == 0, "past its edge, the clipped row is not hit");
}

/// Bands order the arena whatever the tree order, a nested overlay takes the
/// higher band and follows its parent, and the parent link only points back
/// (`LYR1`, `LYR2`, `LYR4`).
@("overlay.arena.bandsOrderAndParents")
@safe unittest
{
    import sparkles.ui.layout : layout;

    auto b = Builder();
    const inner = popupOf(b, "inner", OverlaySpec(band: OverlayBand.adorn), key: 3);
    const note = b.add(Widget(kind: WidgetKind.popup, key: 2,
        overlay: OverlaySpec(band: OverlayBand.notify),
        children: [b.add(Widget(kind: WidgetKind.text, text: "note")), inner]));
    const tip = popupOf(b, "tip", OverlaySpec(band: OverlayBand.hint), key: 1);
    const menu = popupOf(b, "menu", OverlaySpec(band: OverlayBand.popup), key: 4);
    uint anchor;
    auto tree = anchoredTree(b, [note, tip, menu], anchor);
    const a = overlayArena(tree, layout(tree));

    assert(a.length == 4);
    assert(a[][0].node == menu && a[][1].node == tip && a[][2].node == note
        && a[][3].node == inner, "popup, hint, notify; the nested one after its parent");
    assert(a[][3].band == OverlayBand.notify, "an adorn inside a notify paints as a notify");
    assert(a[][3].parent == 2 && a[][2].parent == -1);
    assert(a.isWithin(a.idOf(2), a.idOf(3)) && !a.isWithin(a.idOf(3), a.idOf(2)));
    assert(a.topmost(OverlayBand.hint) == a.idOf(1));
    assert(!a.topmost(OverlayBand.adorn), "nothing paints in adorn");

    // Keys go by the band it asked for: the adorn still takes none.
    OverlayId[maxOverlays] order;
    bool cut;
    const n = keyOrder(a, order, cut);
    assert(n == 2 && order[0] == a.idOf(2) && order[1] == a.idOf(4),
        "the notify and the menu take keys; the adorn and the hint do not");
}

/// A handle is generational (`LYR3`): one kept from an earlier frame is stale,
/// not a name for whatever overlay took its slot.
@("overlay.arena.handlesGoStale")
@safe unittest
{
    import sparkles.ui.layout : layout;

    auto b = Builder();
    uint anchor;
    auto tree = anchoredTree(b, [popupOf(b, "x", key: 9)], anchor);
    const frames = layout(tree);
    const first = overlayArena(tree, frames, gen: 1);
    const id = first.idOf(9);
    assert(first.isOpen(id) && first[id].key == 9);
    const next = overlayArena(tree, frames, gen: 2);
    assert(!next.isOpen(id), "last frame's handle");
    assert(next.isOpen(next.idOf(9)) && next.idOf(9).slot == id.slot);
}

/// Open is membership (`LYR9`): an overlay the view hid, or one under a hidden
/// node, is not in the arena and paints nothing.
@("overlay.arena.openIsMembership")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Visibility;

    auto b = Builder();
    const hidden = b.add(Widget(kind: WidgetKind.popup, visibility: Visibility.collapsed,
        children: [b.add(Widget(kind: WidgetKind.text, text: "gone"))]));
    const under = b.add(Widget(kind: WidgetKind.box, visibility: Visibility.hidden,
        children: [popupOf(b, "under a hidden node")]));
    uint anchor;
    auto tree = anchoredTree(b, [hidden, under], anchor);
    assert(overlayArena(tree, layout(tree)).length == 0);
}

/// An overlay whose anchor scrolled out of its viewport is not open: it does
/// not slide into view over content it does not belong to.
@("overlay.arena.anchorScrolledAwayIsNotOpen")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : hoverTargets;
    import sparkles.ui.style : defaultTwoslashPalette, Slot;

    foreach (scroll; [0, 3])
    {
        auto b = Builder();
        uint anchor;
        const pop = b.add(Widget(kind: WidgetKind.popup, slot: Slot.surface,
            paintBackground: true, hitId: 7,
            children: [b.add(Widget(kind: WidgetKind.text, text: "menu"))]));
        auto tree = anchoredTree(b, [pop], anchor, rows: 6, clipRows: 2, scroll: scroll);
        const frames = layout(tree);
        const open = scroll == 0;
        assert(frames[pop].overlayHidden == !open);
        assert(overlayArena(tree, frames).length == (open ? 1 : 0));
        bool hit;
        foreach (t; hoverTargets(tree, frames))
            hit |= t.hitId == 7;
        assert(hit == open);
        const ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
            RgbColor(0, 0, 0), RgbColor(255, 255, 255));
        bool painted;
        foreach (ref op; ops)
            painted |= op.rect == frames[pop].rect && !op.rect.empty;
        assert(painted == open);
    }
}

/// An overlay that is closing still paints, and neither it nor anything
/// nested in it takes a hit (`LYR10`).
@("overlay.arena.closingPaintsButTakesNoHits")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : hoverTargets, keyTargets;
    import sparkles.ui.style : defaultTwoslashPalette, Slot;

    auto b = Builder();
    const nested = popupOf(b, "sub", hit: 6, key: 6);
    const closing = b.add(Widget(kind: WidgetKind.popup, slot: Slot.surface, paintBackground: true,
        hitId: 5, key: 5, overlay: OverlaySpec(closing: true),
        children: [b.add(Widget(kind: WidgetKind.text, text: "fading")), nested]));
    uint anchor;
    auto tree = anchoredTree(b, [closing], anchor);
    const frames = layout(tree);

    const ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    bool painted;
    foreach (ref op; ops)
        painted |= op.kind == OpKind.fillRect && op.rect == frames[closing].rect;
    assert(painted, "it still paints");
    foreach (t; hoverTargets(tree, frames))
        assert(t.hitId != 5 && t.hitId != 6, "no hit for it or its child");
    foreach (t; keyTargets(tree, frames))
        assert(t.key != 5 && t.key != 6);
    const a = overlayArena(tree, frames);
    assert(a.length == 2 && a[][1].closing, "the nested one is closing with it");
    assert(!a.at(frames[closing].rect.origin), "the routing rung passes it over");
}

/// The arena is bounded (`POP7`): past `maxOverlays`, overlays are dropped
/// from it — and from paint and hits, which walk the same order — and the
/// arena says so.
@("overlay.arena.boundedCapacity")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.state : hoverTargets;

    auto b = Builder();
    uint[] many;
    foreach (i; 0 .. maxOverlays + 3)
        many ~= popupOf(b, "o", hit: 1000 + i);
    uint anchor;
    auto tree = anchoredTree(b, many, anchor);
    const frames = layout(tree);
    const a = overlayArena(tree, frames);
    assert(a.length == maxOverlays && a.overflowed);
    size_t overlayTargets;
    foreach (t; hoverTargets(tree, frames))
        overlayTargets += t.hitId >= 1000;
    assert(overlayTargets == maxOverlays);
}

/// The routing rung (`LYR5`): `at` answers front to back, so where two
/// overlays overlap the later one takes the point.
@("overlay.arena.atIsFrontToBack")
@safe unittest
{
    import sparkles.ui.geometry : Point;
    import sparkles.ui.layout : layout;

    auto b = Builder();
    const under = popupOf(b, "underneath", key: 1);
    const over = popupOf(b, "over", OverlaySpec(band: OverlayBand.hint), key: 2);
    uint anchor;
    auto tree = anchoredTree(b, [over, under], anchor);
    const a = overlayArena(tree, layout(tree));
    assert(a.at(Point(1, 2)) == a.idOf(2), "the hint is on top where they overlap");
    assert(a.at(Point(7, 2)) == a.idOf(1), "past the hint, the popup");
    assert(!a.at(Point(30, 0)));
}

/// The arrow follows the placement (`PLC10`): on the edge facing the anchor, at
/// the anchor's cell — and on the other edge once the overlay flips.
@("overlay.arena.arrowFollowsThePlacement")
@safe unittest
{
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.geometry : Insets, SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.style : BorderStyle, Decoration, defaultTwoslashPalette, Slot;

    foreach (anchorRow; [1, 4])
    {
        auto b = Builder();
        const pop = b.add(Widget(kind: WidgetKind.popup, slot: Slot.surface,
            decoration: Decoration(borderWidth: Insets.all(1), borderStyle: BorderStyle.solid,
                arrow: true),
            overlay: OverlaySpec(alignment: Align.center, hasAnchor: true,
                anchor: Rect(2, 0, 1, 1)),
            children: [b.add(Widget(kind: WidgetKind.text, text: "abcdefgh"))]));
        // A five-row surface; the anchor is a row near the top, or the last one.
        uint[] col;
        uint anchor;
        foreach (i; 0 .. 5)
        {
            uint[] kids = [b.add(Widget(kind: WidgetKind.text, text: "row"))];
            if (i == anchorRow)
                kids ~= pop;
            const r = b.add(Widget(kind: WidgetKind.row, children: kids));
            if (i == anchorRow)
                anchor = r;
            col ~= r;
        }
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: col,
            width: SizeSpec.fixed(20))));
        const frames = layout(tree);
        const ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
            RgbColor(0, 0, 0), RgbColor(255, 255, 255));
        bool seen;
        foreach (ref op; ops)
            if (op.kind == OpKind.fillRect && op.rect == frames[pop].rect)
            {
                seen = true;
                const v = op.visual;
                assert(v.arrow && v.arrowOffset == 2, "at the anchor's column");
                assert(v.arrowEdge == (anchorRow == 1 ? Side.top : Side.bottom),
                    "facing the anchor, above or below");
            }
        assert(seen);
    }
}

/// Closing an overlay closes what opened inside it, and nothing beside it
/// (`DSM6`).
@("overlay.arena.cascadeTruncates")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.policy : cascade;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    uint pop(string text, size_t key, uint[] inner = null)
        => b.add(Widget(kind: WidgetKind.popup, key: key, overlay: OverlaySpec(),
            children: [b.add(Widget(kind: WidgetKind.text, text: text))] ~ inner));
    const sub = pop("submenu", 2, [pop("subsub", 3)]);
    const menu = pop("menu", 1, [sub]);
    const tip = pop("tip", 4);
    const anchor = b.add(Widget(kind: WidgetKind.row,
        children: [b.add(Widget(kind: WidgetKind.text, text: "anchor")), menu, tip]));
    auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [anchor])));
    const a = overlayArena(tree, layout(tree));
    assert(a.length == 4);

    OverlayId[maxOverlays] closing;
    const n = cascade(a, a.idOf(2), closing);
    assert(n == 2 && closing[0] == a.idOf(2) && closing[1] == a.idOf(3),
        "the submenu and what opened inside it");
    assert(cascade(a, a.idOf(1), closing) == 3, "the whole menu tree, not the tip");
    assert(cascade(a, a.idOf(4), closing) == 1);
    assert(cascade(a, OverlayId.init, closing) == 0, "a stale handle closes nothing");
}

/// The record carries what opened the overlay and, once it is closing, why
/// (`TRG5`, `DSM2`): the close is a value a recording reads back.
@("overlay.arena.recordsCauseAndReason")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.policy : DismissReason, OpenCause;

    auto b = Builder();
    uint anchor;
    const open = popupOf(b, "open", OverlaySpec(cause: OpenCause.hover), key: 1);
    const leaving = popupOf(b, "leaving", OverlaySpec(cause: OpenCause.activate, closing: true,
        reason: DismissReason.outsidePress), key: 2);
    auto tree = anchoredTree(b, [open, leaving], anchor);
    const a = overlayArena(tree, layout(tree));
    assert(a[a.idOf(1)].cause == OpenCause.hover && a[a.idOf(1)].reason == DismissReason.none);
    assert(a[a.idOf(2)].closing && a[a.idOf(2)].reason == DismissReason.outsidePress);
}

/// Keys go to the frontmost overlay first and fall through to the next and
/// then the base view (`LYR11`); tooltips never see them, and a modal
/// overlay ends the order.
@("overlay.arena.keyOrderFirstRefusal")
@safe unittest
{
    import sparkles.ui.layout : layout;

    auto b = Builder();
    uint anchor;
    const menu = popupOf(b, "menu", OverlaySpec(band: OverlayBand.popup), key: 1);
    const tip = popupOf(b, "tip", OverlaySpec(band: OverlayBand.hint), key: 2);
    const toast = popupOf(b, "toast", OverlaySpec(band: OverlayBand.notify), key: 3);
    auto tree = anchoredTree(b, [menu, tip, toast], anchor);
    const a = overlayArena(tree, layout(tree));

    OverlayId[maxOverlays] order;
    bool cut;
    const n = keyOrder(a, order, cut);
    assert(n == 2 && order[0] == a.idOf(3) && order[1] == a.idOf(1), "front to back, no tooltip");
    assert(!cut, "the base view is offered what nobody binds");

    auto b2 = Builder();
    uint anchor2;
    const under = popupOf(b2, "menu", OverlaySpec(band: OverlayBand.popup), key: 1);
    const dlg = popupOf(b2, "dialog", OverlaySpec(band: OverlayBand.popup, modal: true), key: 4);
    auto tree2 = anchoredTree(b2, [under, dlg], anchor2);
    const a2 = overlayArena(tree2, layout(tree2));
    const n2 = keyOrder(a2, order, cut);
    assert(n2 == 1 && order[0] == a2.idOf(4) && cut, "nothing beneath a modal one");

    // A modal hint takes no keys, but cuts the order as it cuts the hit lists.
    auto b3 = Builder();
    uint anchor3;
    const below = popupOf(b3, "menu", OverlaySpec(band: OverlayBand.popup), key: 1);
    const veil = popupOf(b3, "veil", OverlaySpec(band: OverlayBand.hint, modal: true), key: 5);
    auto tree3 = anchoredTree(b3, [below, veil], anchor3);
    const a3 = overlayArena(tree3, layout(tree3));
    assert(keyOrder(a3, order, cut) == 0 && cut, "a modal hint offers nothing beneath it");
}

/// A placement no adjustment can fit is recorded as refused, which the
/// policy names `unplaceable` (`DSM1`).
@("overlay.arena.recordsRefusedPlacement")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.overlay.policy : placementCause;

    auto b = Builder();
    uint anchor;
    const fits = popupOf(b, "ok", OverlaySpec.init, key: 1);
    const wide = b.add(Widget(kind: WidgetKind.popup, key: 2,
        overlay: OverlaySpec(adjust: Adjust.none), width: SizeSpec.fixed(400),
        children: [b.add(Widget(kind: WidgetKind.text, text: "far too wide"))]));
    auto tree = anchoredTree(b, [fits, wide], anchor);
    const a = overlayArena(tree, layout(tree));
    assert(!a[a.idOf(1)].refused && placementCause(a[a.idOf(1)].refused) == DismissReason.none);
    assert(a[a.idOf(2)].refused && placementCause(a[a.idOf(2)].refused) == DismissReason.unplaceable);
}
