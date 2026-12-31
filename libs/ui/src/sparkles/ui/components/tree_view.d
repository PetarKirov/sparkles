/**
The interactive tree view (`TRV1`–`TRV7`) — the interaction half of the tree
component, completing the three-layer split whose data and view halves live in
$(MREF sparkles,ui,components,tree_widget):

$(LIST
    * $(B data) — $(REF TreeData, sparkles,ui,components,tree_widget), the flat
        arena. Owned by the adapter, rebuilt at will.
    * $(B interaction) ($(LREF TreeViewState)) — the opened set, the cursor,
        the viewport and both scrollbars, and the live filter's editor: every
        piece of state a tree pane keeps between frames, as $(B one value).
    * $(B view) — $(REF treeView, sparkles,ui,components,tree_widget) over the
        $(LREF viewSlice) window this state selects.
)

Before this module the interaction layer existed three times — hue's explorer
pane, hue's GUI re-implementation of the same pane, and the gallery's tree
page each carried their own copy of "move through the $(I visible) rows",
"left closes, then climbs", and the scrollbar-grab-owns-the-pointer pointer
arms. The behaviors here are those, stated once:

$(LIST
    * The cursor moves by visible row, never by arena index — pressing down
        inside a closed folder cannot land on a node nobody can see.
    * $(LREF TreeViewState.clamp) couples the cursor and the viewport: the
        cursor stays in view, and the view never shows dead space below the
        last row.
    * $(LREF collapseOrUp) is the universal two-step Left: close an open
        node, else climb to its parent's row.
    * A press on a scrollbar is a grab, never a row click, and the grab owns
        the pointer until release wherever the drag strays (STM9's inverse
        mapping, same as the viewer's).
    * The live filter is an editor field (`EditorField`, editor `EDU4`); every edit asks
        the adapter to rebuild, because in broot's tree-as-search-result mode
        the tree $(I is) a function of the query.
)

What is deliberately $(B not) here: the node model and its rebuild policy
(lazy children, filtering predicates, git decoration — the adapter's), and
painting (a host slices with $(LREF viewSlice) and paints through its own
canvas). Mutations that invalidate the visible rows return
$(LREF TreeStep)`.rebuild` rather than calling anything: the adapter owns
rebuilding, the state only reports that it is needed.
*/
module sparkles.ui.components.tree_view;

import sparkles.base.term_color : RgbColor;
import sparkles.input : CompositionEvent, InputCapabilities, InputKey = Key, KeyEvent,
    PointerAction, PointerButton, PointerEvent, PointerShape, WheelEvent;
import sparkles.ui.hit_ids : HitBlock;
import sparkles.ui.components.chrome : hBar, ScrollbarView, vBar;
import sparkles.ui.components.scroll_view : scrollLayout, ScrollArea,
    ScrollAreaAxis, ScrollExtents, ScrollLayout, ScrollView;
import sparkles.ui.components.tree_widget : FlatTreeRow, nodeExpandable, treeWidgetSlots,
    TreeData, TreeGlyphs, treeView;
import sparkles.ui.geometry : Point, Rect;
import sparkles.ui.pointer_affordance : Affordance, PointerShapes;
import sparkles.ui.style : ScrollbarGlyphs, Slot;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui.editor.field : EditorField, FieldSetup, serveClipboard;
import sparkles.ui.state : CaptureState, DisclosureState,
    ScrollbarState;
import sparkles.ui.widget : Builder;

/**
Do the clipboard work `state`'s filter asked for (`EDY5`): a copy, and a
paste answered with `clipboard`'s text. Declared above the module's `@safe:`
so its safety follows the clipboard's.
*/
TreeStep filterServe(Key, Clipboard)(ref TreeViewState!Key state, in Clipboard clipboard)
{
    if (!state.filtering)
        return TreeStep.none;
    const result = serveClipboard(state.filter, clipboard);
    return state.filterResult(result.handled, result.changed, result.submitted,
        result.cancelled);
}

@safe:

/// What an interaction did, and what the caller owes it.
enum TreeStep : ubyte
{
    none,      /// not this component's — the caller may use the input itself
    handled,   /// consumed; the rows are still valid
    rebuild,   /// consumed; the opened set or filter changed — rebuild rows
    activated, /// a selected row was activated — the adapter decides what that means
}

/**
The tree pane's interaction state (`VMD2` + the viewport): one value a host
embeds, keyed by the adapter's node identity `Key` (a path for a filesystem
tree, a node index for an in-memory one) so the opened set survives rebuilds.

`sel`/`top` index the $(B visible rows), not the arena. `rows` is the cached
result of the adapter's last flatten — derived data stored here so every
motion and clamp can see how many rows exist without a callback.
*/
struct TreeViewState(Key)
{
    /// User intent (`VMD5`): which nodes should be open, keyed by identity.
    DisclosureState!Key open;
    /// The visible rows, as the adapter last rebuilt them.
    FlatTreeRow[] rows;
    /// Cursor row and first visible row (indices into `rows`).
    long sel;
    /// ditto
    long top;
    /// Both scrollbars' machines + easings as one value (SCV1).
    ScrollView scroll;
    /// Widest visible row in cells — the horizontal bar's content extent.
    int contentCols;
    /// The live filter's editor (`EDU4`): a single-line field, so the query
    /// edits like every other field — graphemes, words, kills and yanks.
    EditorField filter;
    /// The filter's key table and clipboard, applied each time it starts.
    FieldSetup filterSetup;
    /// Filter mode: the field owns the keyboard.
    bool filtering;
    /// The query as of the last edit, kept so readers borrow it for free.
    private string query_;
    /**
    The per-query transient fold overlay (`PRT29`): while a query is live,
    folding commands act here — visibility only, never on `open`, so
    clearing the filter restores the exact manual disclosure intent. Default-
    open polarity (a search result renders open); `filterStart` and a
    cancelled filter reset it, so the overlay dies with the query.
    */
    DisclosureState!Key searchFold = DisclosureState!Key(true, null);
    /// Pane geometry: outer size, and rows of pane chrome outside the tree
    /// (header + status/details; a chromeless pane sets 0). Prefer
    /// $(LREF resize) over assigning `height`: a pane that GREW must not
    /// scroll its content up to stay flush with the bottom.
    int width, height;
    /// True while a pane growth has legitimately parked `top` past the last
    /// full viewport, so $(LREF clampBounds) leaves it there. Any scroll or
    /// cursor move that lands back inside the clamp clears it.
    private bool grewPastClamp;
    /// ditto
    int chromeRows = 2;
    /// Chrome rows above the tree body's track origin. The remaining
    /// `chromeRows - headerRows` live below it.
    int headerRows = 1;
    /// Reserved scrollbar gutters and per-axis minimum thumb extents, in the
    /// track units this state is being driven with (`SCV7`).
    int scrollGutterV = 1, scrollGutterH = 1;
    /// ditto
    int scrollMinExtentV = 1, scrollMinExtentH = 1;
    // The pointer's shape (`INP29`): the element under it, and a held press.
    private PointerShapes shapes;
    private Affordance hovering;

    /// The vertical/horizontal scrollbar machines, by their customary names.
    ref inout(ScrollbarState) sb() inout return pure nothrow @nogc
        => scroll.v;
    /// ditto
    ref inout(ScrollbarState) hsb() inout return pure nothrow @nogc
        => scroll.h;

    /// Rows available to tree content once chrome and a live horizontal bar
    /// have their share.
    int bodyRows() const pure nothrow @nogc
        => scrollFrame().content.height;

    /**
    The tree's one paint-and-hit frame (`SCV7`). `headerRows` establishes the
    body origin; the vertical gutter is stable, while the horizontal gutter is
    present only when wide content needs its bar. The bottom-right corner is
    therefore part of `vTrack`, never an overlapping hit zone.
    */
    ScrollLayout scrollFrame() const pure nothrow @nogc
    {
        const rawRows = height > chromeRows ? height - chromeRows : 1;
        const above = headerRows < 0 ? 0
            : headerRows > chromeRows ? chromeRows : headerRows;
        const vg = scrollGutterV > 0 && width > 0
            ? (scrollGutterV < width ? scrollGutterV : width) : 0;
        const viewportCols = width > vg ? width - vg : 0;
        const wide = contentCols > viewportCols && viewportCols > 0;
        const hg = wide && scrollGutterH > 0 && rawRows > 1
            ? (scrollGutterH < rawRows ? scrollGutterH : rawRows - 1) : 0;
        const viewportRows = rawRows - hg;
        return scrollLayout(ScrollArea(
            rect: Rect(0, above, width, rawRows),
            v: ScrollAreaAxis(content: rows.length, viewport: viewportRows,
                gutter: vg, minExtent: scrollMinExtentV),
            h: ScrollAreaAxis(content: contentCols, viewport: viewportCols,
                gutter: hg, minExtent: scrollMinExtentH),
        ));
    }

    /// The selected row's node, or `uint.max` when there is none.
    uint selectedNode() const pure nothrow @nogc
        => sel >= 0 && sel < cast(long) rows.length
            ? rows[cast(size_t) sel].node : uint.max;

    /// Whether the horizontal bar is live (content wider than the pane).
    bool hOverflows() const pure nothrow @nogc
        => scrollFrame().hLive;

    /// The pane is consuming typed text (a host must not steal keys).
    bool searching() const pure nothrow @nogc => filtering;

    /// The live-filter query (for a host that paints its own input line).
    const(char)[] filterQuery() const return scope pure nothrow @nogc
        => query_;

    /// Moves the cursor by `dy` visible rows (`±1` step, `±bodyRows` page),
    /// keeping it in view.
    void moveSel(long dy) pure nothrow @nogc
    {
        sel += dy;
        clamp();
    }

    /// Home / End, through the same clamp.
    void selHome() pure nothrow @nogc
    {
        sel = 0;
        clamp();
    }

    /// ditto
    void selEnd() pure nothrow @nogc
    {
        sel = cast(long) rows.length - 1;
        clamp();
    }

    /// Scrolls the viewport by `dy` rows (the wheel), leaving the cursor
    /// where it is; the next cursor move re-snaps the view to it.
    void scrollBy(long dy) pure nothrow @nogc
    {
        const maxTop = cast(long) rows.length - bodyRows;
        auto next = top + dy;
        // Inside a growth overshoot, down is refused rather than snapped —
        // the same rule the document view follows (hue issue #299).
        if (next > maxTop)
            next = grewPastClamp && top > maxTop
                ? (next > top ? top : next) : maxTop;
        if (next < 0)
            next = 0;
        top = next;
        if (top <= maxTop)
            grewPastClamp = false;
    }

    /**
    The row extent to publish to a scroll container (hue issue #299).

    Normally the row count; while a growth overshoot is live, the rows the
    view is actually parked over — otherwise the container's own clamp snaps
    the offset back the moment it round-trips through it.
    */
    long scrollExtent() const pure nothrow @nogc
    {
        const total = cast(long) rows.length;
        const reach = top + bodyRows;
        return grewPastClamp && reach > total ? reach : total;
    }

    /**
    Sets the pane height (hue issue #299).

    A pane that grew must only reveal more rows $(I below) the first visible
    one — pulling the view up so the last row stays flush with the bottom
    edge moves the row the reader is looking at, which is the one thing a
    resize must not do. Shrinking clamps normally: the offset has to stay
    addressable.
    */
    void resize(int height_) pure nothrow @nogc
    {
        const grew = height_ > height;
        height = height_;
        if (grew && top > cast(long) rows.length - bodyRows)
            grewPastClamp = true;
        else if (!grew)
            clampBounds();
    }

    /// Advances both scrollbar hover-expand animations from one target's
    /// declared input capabilities.
    void tick(in InputCapabilities caps, float dt) pure nothrow @nogc
    {
        scroll.easeV(caps, dt);
        scroll.easeH(caps, dt);
    }

    /**
    What the target can show and how it is pointed at (`SCV14`): on one that
    paints between rows a wheel notch glides and lifted fingers fling, on a
    cell target or one asking for reduced motion the view steps whole rows at
    once; without hover the bars fade when still. The host passes its own.
    */
    void adopt(in TargetCapabilities target, in InputCapabilities input) pure nothrow @nogc
    {
        scroll.adopt(target, input);
    }

    /**
    A wheel event at `seconds` (the caller's monotonic clock) over the tree
    (`SCV14`): it scrolls the view, not the cursor, through the axes — a
    sideways one the horizontal axis. Read `top` back at once and the
    fraction from $(LREF frac); $(LREF tickScroll) moves the rest.
    */
    void wheel(in WheelEvent w, double seconds) pure nothrow @nogc
    {
        const f = scrollFrame();
        takeScroll();
        if (w.exactX != 0 && w.exactY == 0)
            scroll.wheelH(w, seconds, f.hExtents);
        else
            scroll.wheelV(w, seconds, vExtents(f));
        applyScroll();
    }

    /**
    One frame of `dt` seconds (`SCV14`): the view's glide or fling, coming
    to rest on a whole row, and the bars' hover easing or touch fade through
    the axes, from the capabilities $(LREF adopt) took. True while another
    frame is wanted.
    */
    bool tickScroll(float dt) pure nothrow @nogc
    {
        const f = scrollFrame();
        takeScroll();
        const more = scroll.tick(dt, vExtents(f), f.hExtents);
        applyScroll();
        return more;
    }

    /// The fraction of a row past `top` a pixel target paints the rows at
    /// (`LAY7`): 0 on a cell target and at rest.
    float frac() const pure nothrow @nogc
        => scroll.v.offset == top ? scroll.fracV : 0;

    /// The rows a view paints: `bodyRows`, and one more while the fraction
    /// reveals part of the next.
    int paintedRows() const pure nothrow @nogc => bodyRows + (frac > 0 ? 1 : 0);

    /// The vertical bar's presentation: lit, held, widened and gliding as
    /// the axis is (`SCV14`).
    ScrollbarView vBarView(ScrollbarGlyphs glyphs = ScrollbarGlyphs.init, size_t hitId = 0) const
        pure nothrow @nogc
        => vBar(scroll, top, glyphs, hitId);

    /// ditto, the horizontal bar.
    ScrollbarView hBarView(ScrollbarGlyphs glyphs = ScrollbarGlyphs.init, size_t hitId = 0) const
        pure nothrow @nogc
        => hBar(scroll, hsb.offset, glyphs, hitId);

    /**
    The kind of element at `p`, in pane-local track units (`INP29`): a bar
    scrolls, a row activates, anything else is inert.
    */
    Affordance affordanceAt(in Point p) const pure nothrow @nogc
    {
        const f = scrollFrame();
        if (f.hLive && f.hTrack.contains(p))
            return Affordance.scrollX;
        if (f.vLive && f.vTrack.contains(p))
            return Affordance.scrollY;
        if (f.content.contains(p))
        {
            const i = top + (p.y - f.content.y);
            if (i >= 0 && i < cast(long) rows.length)
                return Affordance.activate;
        }
        return Affordance.inert;
    }

    /// The pointer shape the tree wants this frame (`INP29`): a held press's
    /// until release, else the element under the pointer's.
    PointerShape shape() const pure nothrow @nogc => shapes.wanted(hovering);

    // The view's vertical extents, a growth overshoot included.
    private ScrollExtents vExtents(in ScrollLayout f) const pure nothrow @nogc
        => ScrollExtents(scrollExtent, f.vExtents.viewport, f.vExtents.track,
            f.vExtents.minExtent);

    // The axis takes up from `top`, wherever a key, a cursor or a resize left it.
    private void takeScroll() pure nothrow @nogc
    {
        scroll.v = scroll.v.scrolledTo(top);
    }

    private void applyScroll() pure nothrow @nogc
    {
        top = scroll.v.offset;
        scrollBy(0);
    }

    /// Couples cursor and viewport: the cursor stays valid and in view, and
    /// the view never leaves dead space below the last row (a reveal before
    /// the pane had its real height can overshoot; the next sized clamp
    /// pulls back).
    void clamp() pure nothrow @nogc
    {
        const n = cast(long) rows.length;
        if (sel >= n) sel = n ? n - 1 : 0;
        if (sel < 0) sel = 0;
        if (sel < top) top = sel;
        if (sel >= top + bodyRows) top = sel - bodyRows + 1;
        const maxTop = n - bodyRows;
        if (top > maxTop) top = maxTop;
        if (top < 0) top = 0;
        // A cursor move re-couples the view: whatever the resize parked, the
        // cursor is now what the viewport follows.
        grewPastClamp = false;
    }

    /**
    Bounds-only clamp: keeps `sel` and `top` $(I valid) without pulling the
    viewport back to the cursor.

    This is what a $(B per-frame) re-clamp needs. $(LREF clamp) couples the
    two on purpose — a cursor move should drag the view along — but a
    scrollbar grab and a wheel notch deliberately leave the cursor behind,
    and re-running the coupling clamp while painting snaps the view straight
    back to it. That was a real defect: hue's inspector pane re-clamped in its
    `view`, and its scrollbar and wheel looked inert because every scroll was
    undone before it reached the screen.
    */
    void clampBounds() pure nothrow @nogc
    {
        const n = cast(long) rows.length;
        if (sel >= n) sel = n ? n - 1 : 0;
        if (sel < 0) sel = 0;
        const maxTop = n - bodyRows;
        // A growth overshoot is legal (`resize`); `top` must still address a
        // real row, so the row count remains a hard bound.
        if (grewPastClamp && top > maxTop)
        {
            if (top >= n) top = n ? n - 1 : 0;
        }
        else if (top > maxTop)
            top = maxTop;
        if (top < 0) top = 0;
    }

    /// `/`: enter filter mode. Every filter mutation reports `rebuild` —
    /// the tree is a function of the query.
    TreeStep filterStart() pure nothrow
    {
        filter = filterSetup.singleLine();
        filtering = true;
        query_ = null;
        searchFold = DisclosureState!Key(true, null);
        return TreeStep.rebuild;
    }

    /// One key while the filter owns the keyboard: it edits the query, Enter
    /// keeps the filtered tree, Esc clears it. `none` for keys the editor
    /// declines (a host may route them elsewhere or drop them).
    TreeStep filterKey(in KeyEvent e) pure nothrow
    {
        if (!filtering)
            return TreeStep.none;
        const result = filter.key(e);
        return filterResult(result.handled, result.changed, result.submitted, result.cancelled);
    }

    /// Text pasted while the filter owns the keyboard (`EDI4`), or the answer
    /// to its clipboard read when `request` is not 0 (`EDY5`).
    TreeStep filterPaste(scope const(char)[] text, uint request = 0) pure nothrow
    {
        if (!filtering)
            return TreeStep.none;
        const result = filter.paste(text, request);
        return filterResult(result.handled, result.changed, result.submitted, result.cancelled);
    }

    /// An input method's composition while the filter owns the keyboard
    /// (`EDI3`), its preedit read from the host's pool.
    TreeStep filterCompose(in CompositionEvent update, scope const(char)[] preedit) pure nothrow
    {
        if (!filtering)
            return TreeStep.none;
        const result = filter.compose(update, preedit);
        return result.handled ? TreeStep.handled : TreeStep.none;
    }

    /// Leave filter mode and clear the query.
    TreeStep filterCancel() pure nothrow
    {
        filter = filterSetup.singleLine();
        filtering = false;
        query_ = null;
        searchFold = DisclosureState!Key(true, null);
        return TreeStep.rebuild;
    }

    private TreeStep filterResult(bool handled, bool changed, bool submitted, bool cancelled)
        pure nothrow
    {
        if (!handled)
            return TreeStep.none;
        if (cancelled)
            return filterCancel();
        if (submitted)
        {
            filtering = false;
            return TreeStep.handled;
        }
        if (!changed)
            return TreeStep.handled;
        query_ = filter.text;
        return TreeStep.rebuild;
    }

    /**
    One pointer event, in pane-local track units. The precedence is load-bearing
    and shared by every consumer:

    $(OL
        $(LI the horizontal bar's row, then the vertical bar's column — a
            press there is a grab, never a row click, and an existing grab
            owns the pointer wherever the drag strays;)
        $(LI a press on a body row selects it; a press on the $(I already)
            selected row activates it (the caller runs its meaning); a held
            drag updates the row without activating, including `SCV8`'s
            synthetic drag after autoscroll.)
    )
    */
    TreeStep pointer(in PointerEvent p, ref CaptureState capture,
        size_t capBase) pure nothrow @nogc
    {
        // `INP29`: the element under the pointer, and a press's shape kept
        // until release wherever the drag strays.
        hovering = p.action == PointerAction.leave ? Affordance.inert : affordanceAt(p.pos);
        if (p.button == PointerButton.left && p.action == PointerAction.press)
        {
            // A press while the view glides lands on the row it shows.
            takeScroll();
            scroll.settle();
            applyScroll();
            hovering = affordanceAt(p.pos);
            if (capture.isFree)
                shapes.pressed(hovering);
        }
        else if (p.button == PointerButton.left && p.action == PointerAction.release)
            shapes.released();
        const frame = scrollFrame();
        const hGrabbed = hsb.dragging;
        const vGrabbed = sb.dragging;
        capture = scroll.stepH(capture, capBase, p, hsb.offset, frame);
        capture = scroll.stepV(capture, capBase + 1, p, top, frame);
        top = sb.offset;
        scrollBy(0); // clamp top without moving the selection

        const hp = frame.hPointer(p);
        const vp = frame.vPointer(p);
        const barConsumed = hGrabbed || vGrabbed || hsb.dragging || sb.dragging
            || (p.action == PointerAction.press && p.button == PointerButton.left
                && (hp.over || vp.over));
        if (p.action == PointerAction.release && p.button == PointerButton.left)
            capture = capture.released();
        if (barConsumed)
            return TreeStep.handled;

        const rowPress = p.action == PointerAction.press && capture.isFree;
        const rowDrag = p.action == PointerAction.drag;
        if ((rowPress || rowDrag) && p.button == PointerButton.left
            && frame.content.contains(p.pos))
        {
            const i = top + (p.pos.y - frame.content.y);
            if (i >= 0 && i < cast(long) rows.length)
            {
                const already = i == sel;
                sel = i;
                if (rowPress && already)
                    return TreeStep.activated;
            }
        }
        return TreeStep.handled;
    }

}

/**
The universal two-step Left (`TRV3`): close the selected node when it is open,
else move the cursor to its parent's row. `keyOf` maps a node index to the
adapter's disclosure key.

Returns `rebuild` when the opened set changed (the adapter re-flattens),
`handled` otherwise.
*/
TreeStep collapseOrUp(Key, T, KeyOf)(ref TreeViewState!Key s,
    in TreeData!T data, scope KeyOf keyOf)
{
    if (s.sel >= cast(long) s.rows.length)
        return TreeStep.handled;
    const node = s.rows[cast(size_t) s.sel].node;
    if (nodeExpandable(data, node) && s.open.isOpen(keyOf(node)))
    {
        s.open = s.open.closed(keyOf(node));
        return TreeStep.rebuild;
    }
    const p = data.nodes[node].parent;
    if (p == uint.max)
        return TreeStep.handled;
    foreach (i, ref const r; s.rows)
        if (r.node == p)
        {
            s.sel = cast(long) i;
            break;
        }
    s.clamp();
    return TreeStep.handled;
}

/**
Enter / a second click (`TRV7`): a node with children toggles its disclosure
(`rebuild`); a leaf reports `activated` — its meaning (open the file, pick
the CST node) is the adapter's. An adapter whose expandability is not
"has children" (an empty directory still toggles) supplies `expandable`.
*/
TreeStep activate(Key, T, KeyOf)(ref TreeViewState!Key s,
    in TreeData!T data, scope KeyOf keyOf)
{
    const node = s.selectedNode;
    if (node == uint.max)
        return TreeStep.handled;
    if (nodeExpandable(data, node))
    {
        s.open = s.open.toggled(keyOf(node));
        return TreeStep.rebuild;
    }
    return TreeStep.activated;
}

/// The next/prev row (cyclic, in tree order) whose node satisfies `pred` —
/// hue's `]g`/`[g` change navigation, generalized. No-op when none matches.
void jumpMatching(Key, Pred)(ref TreeViewState!Key s, int dir, scope Pred pred)
{
    const n = cast(long) s.rows.length;
    if (n == 0)
        return;
    foreach (step; 1 .. n + 1)
    {
        const i = ((s.sel + dir * step) % n + n) % n;
        if (pred(s.rows[cast(size_t) i].node))
        {
            s.sel = i;
            s.clamp();
            return;
        }
    }
}

/**
Recomputes the widest visible row in cells (`contentCols`) from the same
node capabilities the renderer reads: per-depth guide cells (3), the marker
column (3), the label, and a badge's two cells when one is present.
*/
void measureContent(Key, T)(ref TreeViewState!Key s, in TreeData!T data)
{
    import sparkles.base.text.grapheme : visibleWidth;

    s.contentCols = 0;
    foreach (ref const r; s.rows)
    {
        ref const v = data.nodes[r.node].value;
        static if (__traits(compiles, { const(char)[] l = v.label; }))
            const(char)[] label = v.label;
        else
            const(char)[] label = v;
        int w = r.depth * 3 + 3 + cast(int) visibleWidth(label);
        static if (__traits(compiles, { const(char)[] bt = v.badge; }))
            w += v.badge.length ? 2 : 0;
        if (w > s.contentCols)
            s.contentCols = w;
    }
    s.hsb = s.hsb.scrolledTo(s.hsb.offset); // clamp happens at paint/drag
}

/**
The viewport slice both backends were computing by hand: the `[top ..
top + bodyRows)` window of the visible rows, rendered through
$(REF treeView, sparkles,ui,components,tree_widget) with the selection
carried across (guides are per-row, so slicing is safe). While the view glides
(`SCV14`) it takes one row more, the one the fraction reveals below.
*/
/// The slots this component's views reference (design-system `TOK6`): the
/// selected row's tint, plus everything the rows it composes from
/// `treeView` declare (guides, markers). Composition counts — a consumer
/// sees the union. The tests assert every tree it builds stays inside it.
enum Slot[] treeViewSlots = [Slot.selection] ~ treeWidgetSlots;

uint viewSlice(Key, T)(ref Builder b, in TreeData!T data,
    in TreeViewState!Key s, scope bool delegate(uint) @safe isOpen,
    TreeGlyphs glyphs = TreeGlyphs.init,
    RgbColor selectionBg = RgbColor.init, bool hasSelectionBg = false,
    HitBlock hits = HitBlock.init)
{
    const first = cast(size_t)(s.top < 0 ? 0 : s.top);
    const last = first + s.paintedRows > s.rows.length ? s.rows.length
        : first + s.paintedRows;
    return treeView(b, data, s.rows[first < last ? first : last .. last],
        isOpen, s.selectedNode, glyphs, selectionBg, hasSelectionBg, hits);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.input : Point;
    import sparkles.ui.components.tree_widget : flatten;

    // src/{app.d, ui/{widget.d, layout.d}}, docs — keyed by node index.
    private TreeData!string sample() pure nothrow
    {
        TreeData!string t;
        const src = t.add("src");
        t.add("app.d", src);
        const ui = t.add("ui", src);
        t.add("widget.d", ui);
        t.add("layout.d", ui);
        t.add("docs");
        return t;
    }

    private void rebuild(ref TreeViewState!uint s, in TreeData!string data)
    {
        // The adapter in miniature: rows are a function of (data, open).
        auto open = s.open;
        s.rows = flatten(data, (uint n) => open.isOpen(n));
        s.measureContent(data);
        s.clamp();
    }
}

@("ui.tree_view.cursorMovesThroughVisibleRowsAndClamps")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 6; // bodyRows = 4 < 6 rows
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);
    assert(s.rows.length == 6);

    // Step, page, home/end — all clamped to the visible rows.
    s.moveSel(1);
    assert(s.sel == 1 && s.top == 0);
    s.selEnd();
    assert(s.sel == 5, "End lands on the last row");
    assert(s.top == 2, "…and the viewport follows the cursor");
    s.moveSel(100);
    assert(s.sel == 5, "over-stepping clamps");
    s.selHome();
    assert(s.sel == 0 && s.top == 0);

    // Closing a subtree: the hidden rows are unreachable by construction.
    s.open = s.open.closed(2); // ui/
    rebuild(s, data);
    assert(s.rows.length == 4);
    s.sel = 2; // ui/ row
    s.moveSel(1);
    assert(s.rows[cast(size_t) s.sel].node == 5,
        "down from a closed node lands on the next VISIBLE row");
}

@("ui.tree_view.clampNeverLeavesDeadSpaceBelow")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 12; // bodyRows = 10 > 6 rows: everything fits
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);

    s.top = 4; // an overshoot (e.g. a reveal before the pane was sized)
    s.clamp();
    assert(s.top == 0, "a viewport taller than the content shows it all");

    s.height = 5; // bodyRows = 3
    s.scrollBy(100);
    assert(s.top == 3, "scroll clamps to the last full viewport");
}

@("ui.tree_view.clampBoundsLeavesTheViewportWhereTheScrollPutIt")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 5; // bodyRows = 3 < 6 rows
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);

    // A wheel notch (or a bar grab) scrolls away from the cursor…
    s.scrollBy(3);
    assert(s.top == 3 && s.sel == 0);
    s.clampBounds();
    assert(s.top == 3, "a per-frame re-clamp must not chase the cursor");
    assert(s.sel == 0, "…nor move it");

    // …while the coupling clamp is still the one a cursor move runs.
    s.clamp();
    assert(s.top == 0, "clamp() couples the viewport to the cursor");

    // Bounds are still enforced: an overshoot and a stale cursor both snap in.
    s.top = 99;
    s.sel = 99;
    s.clampBounds();
    assert(s.top == 3 && s.sel == 5);
}

@("ui.tree_view.collapseOrUpClosesThenClimbs")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 10;
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);

    // On an open dir: closes (and asks for a rebuild).
    s.sel = 2; // ui/
    assert(collapseOrUp(s, data, (uint n) => n) == TreeStep.rebuild);
    assert(!s.open.isOpen(2));
    rebuild(s, data);

    // On the now-closed dir: climbs to the parent's row.
    assert(s.rows[cast(size_t) s.sel].node == 2);
    assert(collapseOrUp(s, data, (uint n) => n) == TreeStep.handled);
    assert(s.rows[cast(size_t) s.sel].node == 0, "climbed to src");

    // src is itself still open, so Left closes it too…
    assert(collapseOrUp(s, data, (uint n) => n) == TreeStep.rebuild);
    rebuild(s, data);

    // …and on a CLOSED root with no parent, Left is a no-op.
    assert(s.rows[cast(size_t) s.sel].node == 0);
    assert(collapseOrUp(s, data, (uint n) => n) == TreeStep.handled);
    assert(s.rows[cast(size_t) s.sel].node == 0);
}

@("ui.tree_view.activateTogglesParentsAndReportsLeaves")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 10;
    rebuild(s, data); // everything closed: two roots visible

    s.sel = 0; // src (has children)
    assert(activate(s, data, (uint n) => n) == TreeStep.rebuild);
    assert(s.open.isOpen(0));
    rebuild(s, data);

    s.sel = 1; // app.d — a leaf
    assert(activate(s, data, (uint n) => n) == TreeStep.activated);
}

@("ui.tree_view.filterMachineReportsRebuilds")
@safe unittest
{
    TreeViewState!uint s;
    assert(s.filterStart() == TreeStep.rebuild);
    assert(s.searching);
    assert(s.filterKey(KeyEvent(InputKey.char_, 'a')) == TreeStep.rebuild);
    assert(s.filterQuery == "a");
    assert(s.filterKey(KeyEvent(InputKey.backspace)) == TreeStep.rebuild);
    assert(s.filterKey(KeyEvent(InputKey.enter)) == TreeStep.handled);
    assert(!s.searching, "Enter keeps the tree and leaves input mode");
    assert(s.filterStart() == TreeStep.rebuild);
    assert(s.filterKey(KeyEvent(InputKey.escape)) == TreeStep.rebuild);
    assert(!s.searching && s.filterQuery.length == 0, "Esc clears");
    assert(s.filterKey(KeyEvent(InputKey.f5)) == TreeStep.none,
        "keys that are not the editor's are declined, not eaten");
}

@("ui.tree_view.scrollbarGrabIsNotARowClick")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 5; // bodyRows = 3 < 6 rows: the bar is live
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);
    CaptureState capture;
    enum size_t capBase = 1;

    // A press on the track jumps the view; the selection stays put.
    assert(s.pointer(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(29, 3)), capture, capBase)
        == TreeStep.handled);
    assert(s.sb.dragging);
    assert(s.sel == 0, "a scrollbar press never selects a row");
    assert(s.top > 0, "a track press jumped to the pointer");

    // The grab owns the pointer off the column; release ends it.
    const grabbed = s.top;
    assert(s.pointer(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(10, 1)), capture, capBase)
        == TreeStep.handled);
    assert(s.top < grabbed && s.sel == 0);
    s.pointer(PointerEvent(button: PointerButton.left,
        action: PointerAction.release, pos: Point(10, 1)), capture, capBase);
    assert(!s.sb.dragging);

    // Off the bars, a press selects; a second press on the same row activates.
    const want = s.top + 1;
    assert(s.pointer(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(5, 2)), capture, capBase)
        == TreeStep.handled);
    assert(s.sel == want);
    assert(s.pointer(PointerEvent(button: PointerButton.left,
        action: PointerAction.press, pos: Point(5, 2)), capture, capBase)
        == TreeStep.activated);

    // A held row drag follows newly exposed content without triggering the
    // activation meaning of a second press (`SCV8`'s synthetic-drag seam).
    assert(s.pointer(PointerEvent(button: PointerButton.left,
        action: PointerAction.drag, pos: Point(5, 3)), capture, capBase)
        == TreeStep.handled);
    assert(s.sel == s.top + 2);
}

@("ui.tree_view.sharedFrameRoutesBothAxesAndCapture")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 12;
    s.height = 7;
    s.chromeRows = 3; // two above, one below
    s.headerRows = 2;
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);
    s.contentCols = 40;

    const frame = s.scrollFrame();
    assert(frame.content == Rect(0, 2, 11, 3));
    assert(frame.vTrack == Rect(11, 2, 1, 4));
    assert(frame.hTrack == Rect(0, 5, 11, 1));
    assert(frame.vLive && frame.hLive);

    // A foreign affordance blocks both bars even when the press lands on
    // their painted geometry.
    auto capture = CaptureState().capturedBy(99);
    s.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(frame.vTrack.x, frame.vTrack.bottom - 1)), capture, 40);
    assert(!s.sb.dragging && !s.hsb.dragging && s.top == 0);

    // With the pointer free, H owns its non-corner remainder and takes the
    // first id from the caller's range.
    capture = CaptureState();
    s.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(frame.hTrack.right - 1, frame.hTrack.y)), capture, 40);
    assert(s.hsb.dragging && !s.sb.dragging && capture.ownedBy(40));
    assert(s.sel == 0, "a horizontal bar press is not a row click");
    s.pointer(PointerEvent(action: PointerAction.release,
        button: PointerButton.left,
        pos: Point(frame.hTrack.right - 1, frame.hTrack.y)), capture, 40);
    assert(capture.isFree && !s.hsb.dragging);

    // V owns the corner and the next capture id.
    s.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(frame.vTrack.right - 1, frame.vTrack.bottom - 1)),
        capture, 40);
    assert(s.sb.dragging && capture.ownedBy(41) && s.top > 0);
}

@("ui.tree_view.jumpMatchingIsCyclicAndClamped")
@safe unittest
{
    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 10;
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);

    // Nodes 1 and 4 "match"; the scan cycles and skips everything else.
    bool hit(uint n) @safe => n == 1 || n == 4;
    s.jumpMatching(1, &hit);
    assert(s.rows[cast(size_t) s.sel].node == 1);
    s.jumpMatching(1, &hit);
    assert(s.rows[cast(size_t) s.sel].node == 4);
    s.jumpMatching(1, &hit);
    assert(s.rows[cast(size_t) s.sel].node == 1, "wraps around");
    s.jumpMatching(-1, &hit);
    assert(s.rows[cast(size_t) s.sel].node == 4, "…both ways");

    // With no match the cursor does not move.
    s.sel = 0;
    s.jumpMatching(1, (uint) @safe => false);
    assert(s.sel == 0);
}

@("ui.tree_view.viewSliceWindowsTheRows")
@safe unittest
{
    import sparkles.ui.widget : WidgetKind;

    auto data = sample();
    TreeViewState!uint s;
    s.width = 30;
    s.height = 5; // bodyRows = 3
    s.open = DisclosureState!uint.allOpen;
    rebuild(s, data);
    s.sel = 4;
    s.clamp(); // top = 2

    auto b = Builder();
    const col = viewSlice(b, data, s, (uint) @safe => true);
    auto wt = b.finish(col);
    {
        import sparkles.ui.tokens : firstUndeclaredSlot;
        assert(firstUndeclaredSlot(wt, treeViewSlots) == Slot.inherit, "TOK6: an undeclared slot");
    }
    assert(wt.nodes[col].children.length == 3, "exactly the viewport's rows");

    // The selected row is inside the slice and is `selected` (the palette
    // tints it, D46).
    import sparkles.ui.style : InteractionState, Slot;

    bool sawSelection;
    foreach (c; wt.nodes[col].children)
        sawSelection |= wt.nodes[c].states.has(InteractionState.selected);
    assert(sawSelection);
}

@("tree_view.resize.aTallerPaneRevealsMoreBelow")
@safe pure nothrow
unittest
{
    // hue issue #299 for a row-list pane: growing it must only change how
    // many rows follow the first visible one.
    // Heap rows: the state's field editor gives it a destructor, so a local
    // state cannot hold a borrow of a local array.
    auto pool = new FlatTreeRow[12];
    TreeViewState!size_t s;
    s.rows = pool;
    s.chromeRows = 0;
    s.height = 4;
    s.scrollBy(100);
    const parked = s.top;
    assert(parked == 12 - s.bodyRows);

    s.resize(20); // the whole tree now fits
    s.clampBounds();
    assert(s.top == parked, "a taller pane scrolled the tree up to fill itself");

    // Down is refused inside the overshoot; up works and restores the clamp.
    s.scrollBy(3);
    assert(s.top == parked);
    s.scrollBy(-parked);
    assert(s.top == 0);
    s.clampBounds();
    assert(s.top == 0);

    // Shrinking still clamps: the offset must stay addressable.
    s.resize(4);
    s.scrollBy(100);
    assert(s.top == 12 - s.bodyRows);
}

@("ui.tree_view.collapseOrUpClosesALazyComposite")
@safe unittest
{
    // The other half of the PRT12 defect: Left on a closed-but-expandable
    // node whose children were never materialised must close it (report
    // rebuild via the opened set), not climb past it.
    static struct Lazy
    {
        string label;
        bool expandable;
    }

    TreeData!Lazy data;
    data.add(Lazy("root", true));

    TreeViewState!uint s;
    s.width = 30;
    s.height = 6;
    s.open = s.open.opened(0); // intent: open — children just aren't built
    s.rows = flatten(data, (uint n) => s.open.isOpen(n));

    assert(collapseOrUp(s, data, (uint n) => n) == TreeStep.rebuild,
        "an open lazy composite closes");
    assert(!s.open.isOpen(0));
}

@("ui.tree_view.searchFoldDiesWithTheQuery")
@safe unittest
{
    TreeViewState!uint s;
    assert(s.searchFold.isOpen(7), "default polarity is open");

    s.filterStart();
    s.searchFold = s.searchFold.closed(7); // fold a context subtree mid-search
    assert(!s.searchFold.isOpen(7));
    assert(s.open == DisclosureState!uint.init,
        "the overlay never touches base disclosure");

    s.filterKey(KeyEvent(InputKey.escape));
    assert(s.searchFold.isOpen(7), "Esc discards the overlay with the query");

    s.filterStart();
    s.searchFold = s.searchFold.closed(3);
    s.filterStart();
    assert(s.searchFold.isOpen(3), "a new query starts with a fresh overlay");
}

@("ui.tree_view.filterServesItsClipboard")
@safe unittest
{
    import sparkles.input.events : Key, KeyEvent, Mods;
    import sparkles.ui.editor.field : fieldClipboard, FieldSetup;
    import sparkles.ui.editor.keys : EditorTarget;

    string board = "needle";
    auto clipboard = fieldClipboard((scope const(char)[] t) { board = t.idup; }, () => board);
    TreeViewState!uint s;
    s.filterSetup = FieldSetup.of(EditorTarget.window, clipboard);
    s.filterStart();
    assert(s.filterKey(KeyEvent(Key.char_, 'v', Mods(ctrl: true))) == TreeStep.handled,
        "the paste waits for the host");
    assert(s.filterServe(clipboard) == TreeStep.rebuild && s.filterQuery == "needle");
    s.filterCancel();
    s.filterStart();
    s.filterKey(KeyEvent(Key.char_, 'v', Mods(ctrl: true)));
    assert(s.filterServe(clipboard) == TreeStep.rebuild, "a restarted filter keeps its setup");
}

version (unittest)
{
    // Forty leaves in a 10-row pane: room to glide.
    private TreeViewState!uint longTree(ref TreeData!string data)
    {
        foreach (i; 0 .. 40)
            data.add("leaf");
        TreeViewState!uint s;
        s.width = 20;
        s.height = 12;
        rebuild(s, data);
        return s;
    }

    private TargetCapabilities pixelTarget() pure nothrow @nogc
    {
        TargetCapabilities t;
        t.subCellScroll = true;
        return t;
    }
}

/// `SCV14`: on a pixel target a notch glides — mid-ease the rows and the
/// thumb are a fraction past `top` and the view paints one row more — and it
/// rests on a whole row; on a cell target the same notch steps at once.
@("ui.tree_view.aNotchGlidesWhereFractionsShow")
@safe unittest
{
    import sparkles.ui.widget : WidgetKind;

    TreeData!string data;
    auto s = longTree(data);
    s.adopt(pixelTarget(), InputCapabilities.init);
    s.wheel(WheelEvent(dy: 3), 0);
    assert(s.tickScroll(0.05f), "mid-glide it wants frames");
    assert(s.frac > 0 && s.vBarView.offsetFrac > 0, "between rows, the thumb too");
    assert(s.paintedRows == s.bodyRows + 1, "the row the fraction reveals is painted");
    Builder b;
    const slice = viewSlice(b, data, s, (uint _) => false);
    assert(b.nodes[slice].children.length == s.bodyRows + 1);
    foreach (_; 0 .. 60)
        cast(void) s.tickScroll(1.0f / 60);
    assert(s.top == 3 && s.frac == 0 && s.sel == 0, "rests on a row, the cursor stays");

    TreeData!string cellData;
    auto cells = longTree(cellData);
    cells.adopt(TargetCapabilities.init, InputCapabilities.init);
    cells.wheel(WheelEvent(dy: 3), 0);
    assert(cells.top == 3 && cells.frac == 0 && cells.vBarView.offsetFrac == 0,
        "a cell target steps at once");
}

/// `SCV14`: lifted fingers fling, and a press mid-glide lands on a row.
@("ui.tree_view.liftedFingersFling")
@safe unittest
{
    TreeData!string data;
    auto s = longTree(data);
    s.adopt(pixelTarget(), InputCapabilities.init);
    s.wheel(WheelEvent(fdy: 0.5f, precise: true, begins: true), 0);
    foreach (i; 1 .. 6)
        s.wheel(WheelEvent(fdy: 0.5f, precise: true), i * 0.01);
    s.wheel(WheelEvent(fdy: 0.5f, precise: true, ends: true), 0.06);
    const released = s.scroll.vAxis.motion.pos;
    assert(s.tickScroll(1.0f / 60) && s.scroll.vAxis.motion.pos > released, "it coasts on");
    CaptureState capture;
    cast(void) s.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(2, 3)), capture, 10);
    assert(s.frac == 0 && !s.scroll.vAxis.motion.active, "a press stops it on a row");
}

/// `SCV14`: over the bar it widens, lights and takes the hover colours;
/// held, the pressed ones.
@("ui.tree_view.theBarWidensAndLightsUnderThePointer")
@safe unittest
{
    import sparkles.ui.components.chrome : scrollBox;
    import sparkles.ui.widget : WidgetKind;

    TreeData!string data;
    auto s = longTree(data);
    s.adopt(pixelTarget(), InputCapabilities.init);
    const bar = s.scrollFrame().vTrack;
    CaptureState capture;
    cast(void) s.pointer(PointerEvent(action: PointerAction.move,
        pos: Point(bar.x, bar.y + 5)), capture, 10);
    cast(void) s.tickScroll(0.05f);
    assert(s.vBarView.expandPercent > 0 && s.vBarView.lit, "hovered, it widens and lights");
    Builder b;
    const root = scrollBox(b, viewSlice(b, data, s, (uint _) => false), s.scrollFrame(),
        s.vBarView, s.hBarView, contentFracY: s.frac);
    bool lit;
    foreach (ref n; b.nodes)
        lit = lit || n.kind == WidgetKind.scrollbar && n.barTrackLit;
    assert(lit, "the bar node carries the hover state the theme resolves");
    cast(void) root;
    cast(void) s.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: Point(bar.x, bar.y + 5)), capture, 10);
    assert(s.vBarView.held, "held, it is pressed");
}

/// `INP31`: the tree's pointer shapes, hovered and held — a row activates, a
/// bar scrolls, blank space is inert; a held press keeps its shape off the
/// element and the frame after release and leave is `default`.
@("ui.tree_view.pointerShapes")
@safe unittest
{
    TreeData!string data;
    auto s = longTree(data);
    CaptureState capture;
    const bar = s.scrollFrame().vTrack;
    void at(PointerAction a, int x, int y)
    {
        cast(void) s.pointer(PointerEvent(action: a, button: a == PointerAction.move
            || a == PointerAction.leave ? PointerButton.none : PointerButton.left,
            pos: Point(x, y)), capture, 10);
    }
    at(PointerAction.move, 2, 3);
    assert(s.shape == PointerShape.pointer, "a row activates");
    at(PointerAction.move, bar.x, bar.y + 2);
    assert(s.shape == PointerShape.nsResize, "the bar scrolls");
    at(PointerAction.press, bar.x, bar.y + 2);
    at(PointerAction.drag, 2, 3);
    assert(s.shape == PointerShape.nsResize, "held, the bar's shape outlasts it");
    at(PointerAction.release, 2, 3);
    assert(s.shape == PointerShape.pointer);
    at(PointerAction.leave, 2, 3);
    assert(s.shape == PointerShape.default_, "nothing stays after leave");
}
