/**
The state level (STM) of $(MREF sparkles,ui): presentation-free interaction
state machines fed the shared `sparkles:input` events — pure logic over
abstract input, producing state and derived geometry in abstract units, with
no draw calls and no device units.

Machines are advanced by transformations and are intended to be $(B Regular
values). Scalar and immutable-payload machines meet that contract;
`DisclosureState`'s exposed slice still needs the ownership/copy policy tracked
by `UI-O1`. They advance as `state.stepped(…) → state` (the caller assigns),
never by mutating shared locals — so behavior can be snapshotted, replayed and
diffed in tests. And
every machine exists $(B once): where behavior was written per backend it
diverged (two scrollbar thumb formulas scrolling the same document
differently; one copy affordance flashing on a timer while another held until
the next event), which is precisely the "correctness does not compose" defect
this level removes.

$(LIST
    * $(LREF HoverState) + $(LREF hoverTargets) — which element is hot (`STM4`)
    * $(LREF scrollbarThumb) + $(LREF ScrollState) — one thumb formula (`STM2`)
    * $(LREF Selection) — normalized anchor/focus, no `-1` sentinel (`STM3`)
    * $(LREF DisclosureState) — one opened/closed set for tree expansion
        $(I and) content folding (`STM5`)
    * $(LREF Timeline) — transient effects as modes, not bare counters (`STM6`)
    * $(LREF FocusState) — keyboard focus + deterministic traversal (`STM7`)
    * $(LREF SplitState) — a draggable pane divider (`STM8`)
    * $(LREF PressState) — press arms, release-over-the-same-target
        activates (`STM10`)
    * $(LREF CaptureState) — press owns the drag; one affordance holds the
        pointer until release (`STM11`)
)
*/
module sparkles.ui.state;

import sparkles.base.term_control : PointerShape;
import sparkles.base.text.wrap_plan : WrapAffinity, ProvenanceKind;
import sparkles.ui.wrap : eachRunCluster, spanPaintAdvance;
import sparkles.input : cellPointer, InputCapabilities, mousePointer,
    PointerAction, PointerEvent, touchPointer;
public import sparkles.base.geometry : Axis;
import sparkles.base.geometry : Side;
import sparkles.ui.geometry : Point, Rect;
import sparkles.ui.pointer_affordance : Affordance, shapeOf;
import sparkles.ui.overlay.arena : eachOverlay, floats;
import sparkles.ui.paragraph : ParagraphCluster, Paragraphs;
import sparkles.ui.layout : childClipOf, clipsX, clipsY, cullClipOf, Frame,
    unclipped;
import sparkles.ui.widget : TextSpan, Visibility, Widget, WidgetKind, WidgetTree;

@safe:

/// A hit-testable region: the node's frame plus the id reported when the pointer
/// is over it. `hitId == 0` means "not hit-testable" and is never reported hot.
struct HoverTarget
{
    Rect rect;
    size_t hitId;
    /// A modal overlay's cut (`MDL1`): the pointer reaches nothing listed
    /// before this entry, only what comes after it.
    bool blocks;

    /**
    Where a target inside a viewport scrolled by a fraction of a cell
    (`LAY7`) really is: painted (`dx`, `dy`) cells from `rect`, and only
    inside the scissor it paints under, in window cells (`[x0, x1) × [y0,
    y1)`). Both are the identity for a target no fractional scroll moves,
    whose `rect` is already clipped — so a whole-cell host keeps testing
    `rect` and a pixel host asks $(LREF contains) with the pointer's
    fractional cell.
    */
    float dx = 0;
    /// ditto
    float dy = 0;
    /// ditto
    float x0 = -float.infinity;
    /// ditto
    float y0 = -float.infinity;
    /// ditto
    float x1 = float.infinity;
    /// ditto
    float y1 = float.infinity;

    /// Whether the fractional window cell (`x`, `y`) hits this target: inside
    /// the scissor, and inside `rect` once the shift is undone.
    bool contains(float x, float y) const pure nothrow @nogc
    {
        if (x < x0 || x >= x1 || y < y0 || y >= y1)
            return false;
        const lx = x - dx, ly = y - dy;
        return lx >= rect.x && lx < rect.x + rect.width
            && ly >= rect.y && ly < rect.y + rect.height;
    }
}

/// The topmost target at the fractional window cell (`x`, `y`) — a pixel
/// pointer divided by the cell size, no flooring — or 0 for none. Later
/// targets win, as in $(LREF HoverState).
size_t hitAt(in HoverTarget[] targets, float x, float y) pure nothrow @nogc
{
    size_t hit;
    foreach (ref t; targets)
        if (t.contains(x, y))
            hit = t.hitId;
    return hit;
}

/**
Extracts the hit-testable regions of a laid-out tree, in paint order — the
topmost element comes last, matching $(LREF HoverState)'s later-wins rule — so
hit testing is computed $(B once) by the toolkit and every backend consumes the
result (`INP10`).

Invisible subtrees contribute nothing, and a clipping container clips its
descendants' targets through the same $(REF childClipOf, sparkles,ui,layout)
the display list scissors with — a token scrolled out of a viewport can
neither be painted nor be hot, by construction.
*/
HoverTarget[] hoverTargets(in WidgetTree tree, in Frame[] frames) pure nothrow
{
    if (!tree.nodes.length) return null;
    HoverTarget[] targets;

    // `clip` is in the node's own cells; (`sx`, `sy`) is how far its
    // viewports paint it from them, and `sc` the scissor it paints under,
    // in window cells — both only move once a fractional scroll is entered.
    static struct Scissor { float x0, y0, x1, y1; }

    void walk(uint idx, in Rect clip, float sx, float sy, Scissor sc)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        const rect = frames[idx].rect;
        if (node.hitId != 0)
        {
            const visible = rect.intersection(clip);
            if (!visible.empty)
            {
                auto t = HoverTarget(visible, node.hitId);
                if (sx != 0 || sy != 0)
                {
                    t.dx = sx;
                    t.dy = sy;
                    t.x0 = sc.x0;
                    t.y0 = sc.y0;
                    t.x1 = sc.x1;
                    t.y1 = sc.y1;
                }
                targets ~= t;
            }
        }
        const fx = clipsX(node) ? node.childOffsetFracX : 0;
        const fy = clipsY(node) ? node.childOffsetFracY : 0;
        const shifts = fx != 0 || fy != 0;
        if (shifts || sx != 0 || sy != 0)
        {
            // The scissor this node pushes, where it lands on the window.
            const c = childClipOf(node, rect, clip);
            if (clipsX(node))
            {
                sc.x0 = sc.x0 > c.x + sx ? sc.x0 : c.x + sx;
                sc.x1 = sc.x1 < c.x + c.width + sx ? sc.x1 : c.x + c.width + sx;
            }
            if (clipsY(node))
            {
                sc.y0 = sc.y0 > c.y + sy ? sc.y0 : c.y + sy;
                sc.y1 = sc.y1 < c.y + c.height + sy ? sc.y1 : c.y + c.height + sy;
            }
        }
        const childClip = shifts ? cullClipOf(node, rect, clip)
            : childClipOf(node, rect, clip);
        foreach (ci; node.children)
            if (!floats(tree, ci))
                walk(ci, childClip, sx - fx, sy - fy, sc);
    }

    enum noScissor = Scissor(-float.infinity, -float.infinity, float.infinity, float.infinity);
    walk(tree.root, unclipped(), 0, 0, noScissor);
    // The overlays come last, in paint order, so the topmost wins (`LYR1`);
    // each is clipped by nothing it escaped, and one closing takes no hits
    // (`LYR10`).
    eachOverlay!((uint idx, uint parent, bool closing) {
        if (closing)
            return;
        // A modal overlay cuts the list: nothing before it can be hit
        // (`MDL1`). Derived here from the open overlays, every frame (`MDL2`).
        if (tree.nodes[idx].overlay.modal)
            targets ~= HoverTarget(everywhere, 0, blocks: true);
        const gap = tree.nodes[idx].overlay.gap;
        const hit = tree.nodes[idx].hitId;
        if (gap > 0 && hit != 0 && !frames[idx].overlayHidden
            && tree.nodes[idx].visibility == Visibility.visible)
            targets ~= HoverTarget(corridor(frames[idx].rect, frames[idx].overlaySide, gap), hit);
        walk(idx, unclipped(), 0, 0, noScissor);
    })(tree, frames);
    return targets;
}

/// The whole plane: a modal overlay's cut covers every cell (`MDL1`).
private enum Rect everywhere = Rect(int.min / 4, int.min / 4, int.max / 2, int.max / 2);

/**
The travel corridor of an overlay `gap` cells off its anchor (`TRG12`): the
strip between the two, as wide as the overlay, on the overlay's side facing
the anchor. $(LREF hoverTargets) lists it under the overlay's own hit id, so
the pointer crossing the gap never leaves the overlay and `HoverState`'s
later-wins rule serves the crossing with no new predicate.
*/
Rect corridor(in Rect overlay, Side side, int gap) @safe pure nothrow @nogc
{
    final switch (side)
    {
        case Side.bottom: return Rect(overlay.x, overlay.y - gap, overlay.width, gap);
        case Side.top: return Rect(overlay.x, overlay.y + overlay.height, overlay.width, gap);
        case Side.right: return Rect(overlay.x - gap, overlay.y, gap, overlay.height);
        case Side.left: return Rect(overlay.x + overlay.width, overlay.y, gap, overlay.height);
    }
}

/// A gap is no hole in hover (`TRG12`): crossing from the anchor to an
/// overlay two cells below it stays on the overlay; with no gap there is no
/// corridor at all.
@("ui.state.hoverTargets.corridorSpansTheGap")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    WidgetTree treeWith(int gap)
    {
        auto b = Builder();
        const pop = b.add(Widget(kind: WidgetKind.popup, hitId: 9, overlay: OverlaySpec(gap: gap),
            children: [b.add(Widget(kind: WidgetKind.text, text: "card"))]));
        const anchor = b.add(Widget(kind: WidgetKind.row, hitId: 1,
            children: [b.add(Widget(kind: WidgetKind.text, text: "anchor")), pop]));
        return b.finish(b.add(Widget(kind: WidgetKind.column, children: [anchor,
            b.add(Widget(kind: WidgetKind.text, text: "below")),
            b.add(Widget(kind: WidgetKind.text, text: "below")),
            b.add(Widget(kind: WidgetKind.text, text: "below"))])));
    }

    auto gapped = treeWith(2);
    const frames = layout(gapped);
    const targets = hoverTargets(gapped, frames);
    // Row 0 is the anchor; rows 1–2 are the gap; the card starts on row 3.
    assert(hitAt(targets, 1, 0) == 1);
    assert(hitAt(targets, 1, 1) == 9 && hitAt(targets, 1, 2) == 9, "the gap is the card's");
    assert(hitAt(targets, 1, 3) == 9);

    auto flush = treeWith(0);
    const flushTargets = hoverTargets(flush, layout(flush));
    assert(flushTargets.length == targets.length - 1, "no gap, no corridor");
}

/// Empty views, including a final quit frame, have no hit targets.
@("ui.state.hoverTargets.emptyTree")
@safe pure nothrow unittest
{
    assert(hoverTargets(WidgetTree.init, null).length == 0);
}

@("ui.state.hoverTargets.subCellScrollHitsWhatIsPainted")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget;

    // A 2-row viewport over four one-row lines (hit 1..4), scrolled 1.5 rows:
    // "two" (2) is painted over [-0.5, 0.5), "three" (3) over [0.5, 1.5) and
    // "four" (4) over [1.5, 2.5), cut by the viewport at 2.
    auto b = Builder();
    uint[] lines;
    foreach (i, s; ["one", "two", "three", "four"])
        lines ~= b.add(Widget(kind: WidgetKind.text, text: s, hitId: i + 1));
    const col = b.container(WidgetKind.column, lines);
    auto view = Widget(kind: WidgetKind.column, children: [col], clipY: true,
        height: SizeSpec.fixed(2), childOffset: Point(0, 1));
    view.childOffsetFracY = 0.5;
    auto tree = b.finish(b.add(view));
    const targets = hoverTargets(tree, layout(tree));

    assert(targets.hitAt(0.5, 0.25) == 2);
    assert(targets.hitAt(0.5, 0.75) == 3);
    assert(targets.hitAt(0.5, 1.75) == 4, "the revealed row is hit");
    assert(targets.hitAt(0.5, 2.25) == 0, "nothing past the viewport");
    assert(targets.hitAt(0.5, -0.25) == 0, "nor before it");
    tree.nodes[tree.root].childOffsetFracY = -0.5;
    const leading = hoverTargets(tree, layout(tree));
    assert(leading.hitAt(0.5, 0.25) == 1, "a negative fraction reveals the leading row");
    assert(leading.hitAt(0.5, 0.75) == 2);
    assert(leading.hitAt(0.5, 1.75) == 3);
    assert(leading.hitAt(0.5, -0.25) == 0 && leading.hitAt(0.5, 2.25) == 0);
}

/// A keyed element and where it landed — `hoverTargets` for `Widget.key`
/// rather than `Widget.hitId`.
///
/// The two answer different questions. `hitId` says "which logical thing is
/// the pointer over", and several widgets share one; `key` names a single
/// element so its own state — a disclosure, a scroll offset — can be
/// addressed. A twoslash popup uses both at once: one `hitId` for the popup's
/// pointer hysteresis, and a `key` per collapsed region so a click expands the
/// one under the cursor.
struct KeyTarget
{
    Rect rect;
    size_t key;
    /// A modal overlay's cut (`MDL1`), as `HoverTarget.blocks`.
    bool blocks;
}

/// ditto
KeyTarget[] keyTargets(in WidgetTree tree, in Frame[] frames) pure nothrow
{
    KeyTarget[] targets;

    void walk(uint idx, in Rect clip)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        const rect = frames[idx].rect;
        if (node.key != 0)
        {
            const visible = rect.intersection(clip);
            if (!visible.empty)
                targets ~= KeyTarget(visible, node.key);
        }
        // Clipped exactly as the display list scissors, so an element scrolled
        // out of a viewport can no more be clicked than painted.
        const childClip = childClipOf(node, rect, clip);
        foreach (ci; node.children)
            if (!floats(tree, ci))
                walk(ci, childClip);
    }

    walk(tree.root, unclipped());
    // In the order the display list paints them, as `hoverTargets` (`LYR1`).
    eachOverlay!((uint idx, uint parent, bool closing) {
        if (closing)
            return;
        if (tree.nodes[idx].overlay.modal)
            targets ~= KeyTarget(everywhere, 0, blocks: true); // `MDL1`
        walk(idx, unclipped());
    })(tree, frames);
    return targets;
}

/// The topmost keyed element at `p`, or 0 for none. Later targets win: a child
/// paints over its parent, so it should also take the click.
size_t keyAt(in KeyTarget[] targets, Point p) pure nothrow @nogc
{
    size_t hit;
    foreach (t; targets)
        if (t.rect.contains(p))
            hit = t.key;
    return hit;
}


/// Tracks which target is currently under the pointer. Backend-agnostic: the GUI
/// feeds it `GetMousePosition`, the TUI feeds it terminal mouse reports.
struct HoverState
{
@safe pure nothrow @nogc:

    /// The hot target's id (0 = nothing hot).
    size_t hot;

    /**
    Recomputes `hot` from `ev` against `targets` (topmost — latest in the slice —
    wins on overlap). A `PointerAction.leave` event makes nothing hot — that is
    how "the pointer left the viewport" is spelled in the shared vocabulary.
    Returns `true` iff `hot` changed (the caller's cue to repaint).
    */
    bool update(in PointerEvent ev, scope const HoverTarget[] targets)
    {
        const size_t previous = hot;
        size_t found;
        if (ev.action != PointerAction.leave)
            foreach (t; targets)
                if (t.rect.contains(ev.pos) && (t.hitId != 0 || t.blocks))
                    found = t.hitId; // later target wins → topmost; a cut clears
        hot = found;
        return hot != previous;
    }

    /// `true` iff `id` is the hot target (and non-zero).
    bool isHot(size_t id) const scope
        => id != 0 && id == hot;
}

@("ui.state.hover.topmostWinsAndChangeDetect")
@safe
unittest
{
    const targets = [
        HoverTarget(Rect(0, 0, 10, 3), 1),
        HoverTarget(Rect(2, 1, 4, 1), 2), // overlaps target 1, added later ⇒ topmost
    ];

    HoverState h;
    assert(h.hot == 0);

    // Over the overlap region: the later (topmost) target wins.
    assert(h.update(PointerEvent(action: PointerAction.move, pos: Point(3, 1)), targets));
    assert(h.hot == 2 && h.isHot(2) && !h.isHot(1));

    // Move to a region only target 1 covers.
    assert(h.update(PointerEvent(action: PointerAction.move, pos: Point(8, 0)), targets));
    assert(h.hot == 1);

    // No change ⇒ returns false.
    assert(!h.update(PointerEvent(action: PointerAction.move, pos: Point(9, 2)), targets));
    assert(h.hot == 1);

    // Pointer leaves the viewport ⇒ nothing hot.
    assert(h.update(PointerEvent(action: PointerAction.leave, pos: Point(3, 1)), targets));
    assert(h.hot == 0);
}

@("ui.state.keyTargets.addressesElementsNotLogicalThings")
@safe unittest
{
    // `hitId` groups; `key` singles out. A row of markers sharing one hitId
    // must still be individually addressable, or a click cannot say *which*
    // one it meant.
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    const a = b.add(Widget(kind: WidgetKind.text, text: "aa", hitId: 7, key: 101));
    const c = b.add(Widget(kind: WidgetKind.text, text: "bbbb", hitId: 7, key: 202));
    const row = b.add(Widget(kind: WidgetKind.row, children: [a, c], hitId: 7));
    auto tree = b.finish(row);
    auto frames = layout(tree);

    const targets = keyTargets(tree, frames);
    assert(targets.length == 2, "one target per keyed element");

    assert(keyAt(targets, Point(0, 0)) == 101);
    assert(keyAt(targets, Point(3, 0)) == 202);
    assert(keyAt(targets, Point(99, 0)) == 0, "off the end names nothing");

    // The unkeyed container contributes nothing, even though it is hit-testable.
    foreach (t; targets)
        assert(t.key != 0);
}

@("ui.state.hoverTargets.pipelineRoundTrip")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    // A widget's hit identity survives the pipeline: two hover tokens in a
    // 2-row scrolled viewport — one visible, one scrolled out — plus a hidden
    // one. Only the visible token is hit-testable, and HoverState consumes
    // the result directly.
    auto b = Builder();
    const seen = b.add(Widget(kind: WidgetKind.text, text: "visible", hitId: 7));
    Widget hiddenW = Widget(kind: WidgetKind.text, text: "ghost", hitId: 8,
        visibility: Visibility.hidden);
    const hidden = b.add(hiddenW);
    const gone = b.add(Widget(kind: WidgetKind.text, text: "scrolled", hitId: 9));
    Widget viewW = Widget(kind: WidgetKind.column,
        children: [seen, hidden, gone],
        height: SizeSpec.fixed(2), clipY: true);
    const view = b.add(viewW);
    auto tree = b.finish(view);

    auto frames = layout(tree);
    const targets = hoverTargets(tree, frames);
    assert(targets.length == 1);
    assert(targets[0].hitId == 7);
    assert(targets[0].rect == Rect(0, 0, 7, 1));

    // The state machine's first real consumer: hover the visible token.
    HoverState h;
    assert(h.update(PointerEvent(action: PointerAction.move, pos: Point(2, 0)), targets));
    assert(h.isHot(7));
    // Row 2 belongs to the scrolled-out token — but it is clipped, so nothing.
    h.update(PointerEvent(action: PointerAction.move, pos: Point(2, 2)), targets);
    assert(h.hot == 0);
}

// ── Document rows (the identity channel, aggregated) ────────────────────────

/// One visual row of a laid-out document: its visible text and the source byte
/// range its content came from (for line-granular selection and copy) —
/// `TextSpan.srcStart` aggregated per row.
struct DocRow
{
    /// Everything the row renders, chrome included — line numbers, coverage
    /// counts, bullets, guides.
    const(char)[] text;

    /// Only the parts that carry source identity: the document's own content.
    ///
    /// What a search should look through by default. `text` mixes the chrome
    /// in, so searching a code view for `5` matches coverage counts and line
    /// numbers, and a blame channel would add commit hashes, authors and dates
    /// to the haystack. Scoping a search to particular channels is a later
    /// change; the seam is that a channel is addressable by its id, so the
    /// chrome can be re-admitted deliberately rather than by default.
    const(char)[] sourceText;

    size_t srcStart = size_t.max;
    size_t srcEnd;
}

/**
Aggregates a laid-out tree into per-visual-row text + source ranges: every
visible text/rich node contributes its (wrapped) lines at their frame rows.
Rows are indexed from the root's top; text appends in tree walk order (left to
right for a column-of-rows document). Synthetic spans (icons, bullets, guides,
every gutter channel) carry no source identity: they never widen a row's range
and never reach `DocRow.sourceText`, only `DocRow.text`. A paragraph set in
other faces is asked of the host that set it (`paragraphs`): each of its lines
is on the row it starts in.
*/
DocRow[] documentRows(in WidgetTree tree, in Frame[] frames, Paragraphs paragraphs = null)
{
    DocRowStore store;
    return documentRows(tree, frames, store, paragraphs: paragraphs);
}

/**
Storage `documentRows` reuses from one call to the next: the row array, its
per-row scratch and the rows' text. A model that rebuilds its rows on every
relayout keeps one, so a document's rows are allocated once, not once per
width.

$(B The rows a call returns, and their text, are overwritten by the next
call) on the same store.
*/
struct DocRowStore
{
    private DocRow[] rows;
    private size_t[] textAt, sourceAt, textStart, sourceStart;
    private char[] text, source;
}

// `a` at length `n`, every element `init`, in the block it already has.
private void refit(T)(ref T[] a, size_t n)
{
    a.length = n;
    () @trusted { a.assumeSafeAppend(); }();
    a[] = T.init;
}

/**
ditto — into `store`, reused across calls, and at least `minRows` rows long:
the rows past the tree's are blank. A windowed model's tree covers the
window, its rows the whole document.
*/
DocRow[] documentRows(in WidgetTree tree, in Frame[] frames, ref DocRowStore store,
    size_t minRows = 0, Paragraphs paragraphs = null)
{
    const height = frames.length ? frames[tree.root].rect.height : 0;
    const total = height > 0 ? cast(size_t) height : 0;
    refit(store.rows, total > minRows ? total : minRows);
    auto rows = store.rows[0 .. total];

    // The rows a vertical viewport shows: content it scrolls out of view is
    // laid out past its box — over the document's rows above and below —
    // and must not be credited to them (a code block's hidden lines made
    // the paragraph after it look like the block's body).
    int clipTop = int.min, clipBottom = int.max;

    // Two walks over the same spans: the first sizes each row and its source
    // range, the second copies the text into one buffer per channel. Appending
    // span by span grew every row a few bytes at a time — a 5k-line code view
    // is 220k spans, and the appends were most of this function's time.
    bool sizing = true;
    refit(store.textAt, total);
    refit(store.sourceAt, total);
    auto textAt = store.textAt, sourceAt = store.sourceAt;
    char[] textBuf, sourceBuf;

    void addText(int y, const(char)[] text, size_t srcStart, size_t srcEnd)
    {
        if (y < 0 || y >= cast(int) rows.length || y < clipTop || y >= clipBottom)
            return;
        const sourced = srcStart != size_t.max;
        if (sizing)
        {
            textAt[y] += text.length;
            if (sourced)
            {
                sourceAt[y] += text.length;
                if (srcStart < rows[y].srcStart)
                    rows[y].srcStart = srcStart;
                if (srcEnd > rows[y].srcEnd)
                    rows[y].srcEnd = srcEnd;
            }
            return;
        }
        textBuf[textAt[y] .. textAt[y] + text.length] = text[];
        textAt[y] += text.length;
        if (sourced)
        {
            sourceBuf[sourceAt[y] .. sourceAt[y] + text.length] = text[];
            sourceAt[y] += text.length;
        }
    }

    // One laid-out line of spans at row `y`. A line's spans usually slice one
    // buffer end to end (a code line's clusters), so a contiguous run is
    // copied once rather than cluster by cluster.
    void addSpans(int y, scope const(TextSpan)[] spans)
    {
        if (y < 0 || y >= cast(int) rows.length || y < clipTop || y >= clipBottom)
            return;
        if (sizing)
        {
            auto row = &rows[y];
            size_t text, source;
            foreach (ref const s; spans)
            {
                text += s.text.length;
                if (s.srcStart == size_t.max)
                    continue;
                source += s.text.length;
                if (s.srcStart < row.srcStart)
                    row.srcStart = s.srcStart;
                if (s.srcEnd > row.srcEnd)
                    row.srcEnd = s.srcEnd;
            }
            textAt[y] += text;
            sourceAt[y] += source;
            return;
        }
        size_t i;
        while (i < spans.length)
        {
            const sourced = spans[i].srcStart != size_t.max;
            const(char)[] run = spans[i].text;
            size_t j = i + 1;
            for (; j < spans.length; ++j)
            {
                const next = spans[j].text;
                if ((spans[j].srcStart != size_t.max) != sourced
                    || cast(size_t) next.ptr != cast(size_t) run.ptr + run.length)
                    break;
                // Adjacent slices: one slice over both.
                run = () @trusted { return run.ptr[0 .. run.length + next.length]; }();
            }
            addText(y, run, sourced ? 0 : size_t.max, 0);
            i = j;
        }
    }

    // Each row's length becomes its start in the channel's buffer.
    static char[] place(size_t[] at, ref char[] buf)
    {
        size_t total;
        foreach (ref a; at)
        {
            const length = a;
            a = total;
            total += length;
        }
        // Every byte is written by the second walk, so the block is not cleared.
        buf.length = total;
        () @trusted { buf.assumeSafeAppend(); }();
        return buf;
    }

    // A row nothing reached keeps a null text, as it always had.
    static const(char)[] slice(char[] buf, size_t start, size_t end)
        => end > start ? buf[start .. end] : null;

    void walk(uint idx)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        // Text rows start inside the node's padding (display-list parity).
        const inner = frames[idx].rect.deflate(node.padding);
        if (frames[idx].paragraph && paragraphs !is null)
        {
            foreach (ref const s; paragraphRows(node, frames[idx], inner, paragraphs))
                addText(s[0], node.kind == WidgetKind.text ? node.text[s[2] .. s[3]] : node.spans[s[1]].text[s[2] .. s[3]],
                    node.kind == WidgetKind.text || node.spans[s[1]].srcStart == size_t.max ? size_t.max
                        : node.spans[s[1]].srcStart + s[2],
                    node.kind == WidgetKind.text ? 0 : node.spans[s[1]].srcStart + s[3]);
            return;
        }
        final switch (node.kind) with (WidgetKind)
        {
            case text:
                if (frames[idx].lines.length)
                    foreach (li, ln; frames[idx].lines)
                        addText(inner.y + cast(int) li * frames[idx].lineRows, ln, size_t.max, 0);
                else
                    addText(inner.y, node.text, size_t.max, 0);
                break;
            case rich:
                if (frames[idx].spanLines.length)
                {
                    foreach (li, line; frames[idx].spanLines)
                        addSpans(inner.y + cast(int) li * frames[idx].lineRows, line);
                }
                else
                    addSpans(inner.y, node.spans);
                break;
            case glyph, line, scrollbar, fillSpan, box, image:
                break;
            case row, column, stack, panel, popup:
                const keepTop = clipTop, keepBottom = clipBottom;
                if (clipsY(node))
                {
                    const box_ = frames[idx].rect.deflate(node.padding);
                    if (box_.y > clipTop)
                        clipTop = box_.y;
                    if (box_.y + box_.height < clipBottom)
                        clipBottom = box_.y + box_.height;
                }
                foreach (ci; node.children) // an overlay is no row of the document
                    if (!floats(tree, ci))
                        walk(ci);
                clipTop = keepTop;
                clipBottom = keepBottom;
                break;
        }
    }

    walk(tree.root);
    textBuf = place(textAt, store.text);
    sourceBuf = place(sourceAt, store.source);
    refit(store.textStart, total);
    refit(store.sourceStart, total);
    auto textStart = store.textStart, sourceStart = store.sourceStart;
    textStart[] = textAt[];
    sourceStart[] = sourceAt[];
    sizing = false;
    walk(tree.root);
    foreach (y, ref row; rows)
    {
        row.text = slice(textBuf, textStart[y], textAt[y]);
        row.sourceText = slice(sourceBuf, sourceStart[y], sourceAt[y]);
    }
    return store.rows;
}

// What a paragraph shows, in reading order: a row, a span, and the bytes of its
// text there.
private int[4][] paragraphRows(in Widget node, in Frame frame, in Rect inner, Paragraphs host) @safe
{
    import std.algorithm.sorting : sort;

    int[4][] pieces;
    size_t lineStart;
    uint line;
    void endLine()
    {
        // The line in reading order, each stretch of a span once.
        auto shown = pieces[lineStart .. $];
        shown.sort!((a, b) => a[1] < b[1] || a[1] == b[1] && a[2] < b[2]);
        size_t kept;
        foreach (p; shown)
            if (kept && shown[kept - 1][1] == p[1] && shown[kept - 1][3] == p[2])
                shown[kept - 1][3] = p[3];
            else
                shown[kept++] = p;
        pieces.length = lineStart + kept;
        () @trusted { pieces.assumeSafeAppend(); }();
        lineStart = pieces.length;
    }
    host.eachCluster(frame.paragraph, inner.width, inner.height, node.alignX, (in ParagraphCluster c) {
        if (c.line != line)
            endLine();
        line = c.line;
        pieces ~= [inner.y + cast(int) c.top, cast(int) c.item, cast(int) c.from, cast(int) c.to];
    });
    endLine();
    return pieces;
}

/**
The char-precise inverse of the identity channel: the source byte offset of
the content cell at document coordinate `p`, or `-1` when nothing with source
identity is there. Mirrors the display list's span placement (padding inset,
the frame's row pitch per wrapped line, hang indent on continuations, and
committed whole-grapheme paint advances), so a pointer hit maps to an authored source boundary.
Wide interiors and zero-width ties use explicit affinity.
The topmost (latest-painted) content under the point wins.
*/
long sourceOffsetAt(in WidgetTree tree, in Frame[] frames, Point p,
    WrapAffinity affinity = WrapAffinity.before) nothrow @nogc
{
    long found = -1;

    void checkRow(scope const TextSpan[] spans, int x, int y, int height) nothrow @nogc
    {

        if (p.y < y || p.y - y >= height)
            return;
        // One cluster's box at `x`, then past it: whether the search ends.
        bool box(long width, size_t sourceStart, size_t sourceEnd, bool exact) nothrow @nogc
        {
            bool stop;
            if (sourceStart != size_t.max && p.x >= x && p.x <= x + width)
            {
                if (!exact)
                    found = cast(long)(affinity == WrapAffinity.before ? sourceStart : sourceEnd);
                else if (p.x == x && width > 0)
                    found = cast(long) sourceStart;
                else if (p.x == x + width && width > 0)
                    found = cast(long) sourceEnd;
                else
                    found = cast(long)(affinity == WrapAffinity.before ? sourceStart : sourceEnd);
                // Past what stands for other text, what follows it says better.
                stop = p.x < x + width || exact && affinity == WrapAffinity.before;
            }
            x += cast(int) width;
            return stop;
        }
        size_t i;
        while (i < spans.length)
        {
            ref const s = spans[i];
            // A run's clusters are boxes of their own, as one-cluster spans.
            if (s.runClusters > 1)
            {
                bool stop;
                const exact = s.sourceRelation == ProvenanceKind.original;
                eachRunCluster!((size_t logicalStart, size_t logicalEnd, size_t start, size_t end, long cells) {
                    stop = stop || box(cells, start, end, exact);
                })(s);
                if (stop)
                    return;
                ++i;
                continue;
            }
            size_t end = i + 1, sourceStart = s.srcStart, sourceEnd = s.srcEnd;
            long width = spanPaintAdvance(s);
            bool exact = s.sourceRelation == ProvenanceKind.original;
            while (end < spans.length && s.wrapPlan !is null
                && spans[end].wrapPlan is s.wrapPlan && spans[end].wrapLine == s.wrapLine
                && s.logicalGroup != ulong.max && spans[end].logicalGroup == s.logicalGroup)
            {
                ref const piece = spans[end++];
                width += spanPaintAdvance(piece);
                exact = exact && piece.sourceRelation == ProvenanceKind.original;
                if (piece.srcStart != size_t.max)
                {
                    if (sourceStart == size_t.max || piece.srcStart < sourceStart)
                        sourceStart = piece.srcStart;
                    if (piece.srcEnd > sourceEnd) sourceEnd = piece.srcEnd;
                }
            }
            if (box(width, sourceStart, sourceEnd, exact))
                return;
            i = end;
        }
    }

    void walk(uint idx, Rect clip) nothrow @nogc
    {
        ref const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible || frames[idx].overlayHidden)
            return;
        const inner = frames[idx].rect.deflate(node.padding);
        if (node.kind == WidgetKind.rich && clip.contains(p))
        {
            foreach (li, line; frames[idx].paintSpanLines)
                checkRow(line, inner.x + (li ? node.hangIndent : 0),
                    inner.y + cast(int) li * frames[idx].lineRows, frames[idx].lineRows);
        }
        const childClip = childClipOf(node, frames[idx].rect, clip);
        foreach (ci; node.children)
            walk(ci, floats(tree, ci) ? unclipped() : childClip);
    }

    walk(tree.root, unclipped());
    return found;
}

/**
Char-precise selection geometry: the line-height cell rects covering source bytes
`[lo, hi)` in a laid-out tree — the paint side of the identity channel, one
rect per covered span segment per wrapped row (same placement rules as
$(LREF sourceOffsetAt)). Backends tint these; none re-derives byte→column.
*/
Rect[] selectionRects(in WidgetTree tree, in Frame[] frames,
    size_t lo, size_t hi)
{
    Rect[] result;

    void checkRow(scope const TextSpan[] spans, int x, int y, int height, Rect clip)
    {
        // One cluster's box at `x`, then past it.
        void box(long width, bool selected)
        {
            if (selected && width > 0)
            {
                const visible = Rect(x, y, cast(int) width, height).intersection(clip);
                if (!visible.empty)
                {
                    if (result.length && result[$ - 1].y == visible.y
                        && result[$ - 1].x + result[$ - 1].width == visible.x)
                        result[$ - 1].size.width += visible.width;
                    else result ~= visible;
                }
            }
            x += cast(int) width;
        }
        size_t i;
        while (i < spans.length)
        {
            ref const s = spans[i];
            // A run's clusters are boxes of their own, as one-cluster spans.
            if (s.runClusters > 1)
            {
                eachRunCluster!((size_t logicalStart, size_t logicalEnd, size_t start, size_t end, long cells) {
                    box(cells, end > lo && start < hi);
                })(s);
                ++i;
                continue;
            }
            size_t end = i + 1;
            long width = spanPaintAdvance(s);
            bool selected = s.srcStart != size_t.max && s.srcEnd > lo && s.srcStart < hi;
            while (end < spans.length && s.wrapPlan !is null
                && spans[end].wrapPlan is s.wrapPlan && spans[end].wrapLine == s.wrapLine
                && s.logicalGroup != ulong.max && spans[end].logicalGroup == s.logicalGroup)
            {
                ref const piece = spans[end++];
                width += spanPaintAdvance(piece);
                selected = selected || (piece.srcStart != size_t.max
                    && piece.srcEnd > lo && piece.srcStart < hi);
            }
            box(width, selected);
            i = end;
        }
    }

    void walk(uint idx, Rect clip)
    {
        ref const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible || frames[idx].overlayHidden)
            return;
        const inner = frames[idx].rect.deflate(node.padding);
        if (node.kind == WidgetKind.rich)
        {
            foreach (li, line; frames[idx].paintSpanLines)
                checkRow(line, inner.x + (li ? node.hangIndent : 0),
                    inner.y + cast(int) li * frames[idx].lineRows, frames[idx].lineRows, clip);
        }
        const childClip = childClipOf(node, frames[idx].rect, clip);
        foreach (ci; node.children)
            walk(ci, floats(tree, ci) ? unclipped() : childClip);
    }

    walk(tree.root, unclipped());
    return result;
}

@("ui.state.selectionRects.charPrecise")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;
    import sparkles.ui.wrap : TextWrap;

    auto b = Builder();
    Widget para = Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
        TextSpan("alpha beta", srcStart: 50, srcEnd: 60),
    ]);
    para.width.max = 5;
    const t = b.add(para);
    auto tree = b.finish(b.container(WidgetKind.column, [t]));
    auto frames = layout(tree);

    // Select "pha be" (bytes 52..58): tail of row 0, head of row 1.
    const rects = selectionRects(tree, frames, 52, 58);
    assert(rects.length == 2);
    assert(rects[0] == Rect(2, 0, 3, 1)); // "pha"
    assert(rects[1] == Rect(0, 1, 2, 1)); // "be"
}

@("ui.state.styledSelectionUsesPaintAdvanceAndLineHeight")
@safe unittest
{
    import sparkles.base.text.grapheme : visibleWidth;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : layout;
    import sparkles.ui.style : FontRole, TextStyle, TypeStep;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;
    import sparkles.ui.wrap : TextWrap;

    struct TallMeasure
    {
        int width(scope const(char)[] s) const @safe pure nothrow @nogc
            => cast(int) visibleWidth(s);

        int width(scope const(char)[] s, in TextStyle style) const @safe pure nothrow @nogc
            => style.fontRole == FontRole.ui ? 2 * cast(int) visibleWidth(s) : cast(int) visibleWidth(s);

        int rows(in TextStyle style) const @safe pure nothrow @nogc
            => style.fontRole == FontRole.ui && style.typeStep == TypeStep.title ? 2 : 1;
    }

    auto b = Builder();
    Widget para = Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
        TextSpan(text: "ab cd", srcStart: 40, srcEnd: 45,
            textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.title)),
    ]);
    para.width.max = 4;
    const t = b.add(para);
    auto tree = b.finish(b.container(WidgetKind.column, [t]));
    const frames = layout(tree, Constraints.init, TallMeasure());

    // Both rows of each tall line hit the same authored cluster. The styled
    // paint width, not its terminal cell advance, chooses the horizontal hit.
    foreach (y; 0 .. 2)
    {
        assert(sourceOffsetAt(tree, frames, Point(3, y)) == 41);
        assert(sourceOffsetAt(tree, frames, Point(3, y), WrapAffinity.after) == 42);
    }
    foreach (y; 2 .. 4)
    {
        assert(sourceOffsetAt(tree, frames, Point(1, y)) == 43);
        assert(sourceOffsetAt(tree, frames, Point(1, y), WrapAffinity.after) == 44);
    }
    assert(sourceOffsetAt(tree, frames, Point(1, 4)) == -1);
    const rects = selectionRects(tree, frames, 41, 44);
    assert(rects == [Rect(2, 0, 2, 2), Rect(0, 2, 2, 2)]);
    assert(documentRows(tree, frames)[2].sourceText == "cd");
}

/// A keyed node's identity + laid-out geometry (see $(LREF keyedRects)).
struct KeyedRect
{
    size_t key;
    Rect rect;
}

/// All keyed visible nodes' `(key, frame rect)` in paint order — the geometry
/// side of widget identity: a view stamps domain keys (e.g. source-anchored
/// table cells) and a backend resolves them back to document structure
/// without re-deriving the tree shape.
KeyedRect[] keyedRects(in WidgetTree tree, in Frame[] frames) pure nothrow
{
    KeyedRect[] result;

    void walk(uint idx)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        if (node.key != 0)
            result ~= KeyedRect(node.key, frames[idx].rect);
        foreach (ci; node.children)
            walk(ci);
    }

    walk(tree.root);
    return result;
}

/**
The answer to "where is the element named `key`?" (`ANC7`, `ANC3`).

The three ways a lookup fails to yield one honest rect are kept apart, because
a caller that cannot tell them apart writes a silent bug for each: the key
names nothing, it names $(I several) elements, or it names one that is scrolled
entirely out of a clipping ancestor. `ANC7` settles the middle case — a
duplicate is an ambiguity with no positional fallback, never a contest the
last-painted element wins — and `ANC3` names the last one, which `keyTargets`
alone cannot express because it drops fully-clipped entries and so reads
"scrolled out" as "gone".
*/
struct KeyLookup
{
    /// How many visible nodes carried the key this frame.
    size_t count;
    /// The clip-intersected rect when exactly one did; empty otherwise.
    Rect rect;
    /// One element carried it and every part of it is clipped away.
    bool clipped;

@safe pure nothrow @nogc const:

    /// Exactly one element, with some of it on screen: `rect` is usable.
    bool ok() => count == 1 && !clipped;
    /// The key named nothing this frame.
    bool missing() => count == 0;
    /// The key named more than one element — refuse, never pick (`ANC7`).
    bool ambiguous() => count > 1;
}

/**
The rect of the element named `key`, through the same clip rule the display
list scissors with, over the frames the painter used (the `IXR27` invariant).

This is the single-rect narrowing of $(LREF keyTargets): where that returns
every match, this one answers only when the name is unambiguous, and reports
the ambiguity otherwise. Key `0` is "unkeyed" and therefore not a name.
*/
KeyLookup rectOfKey(in WidgetTree tree, in Frame[] frames, size_t key)
    pure nothrow @nogc
in (frames.length == tree.nodes.length,
    "frames must be the layout of exactly this tree")
{
    KeyLookup found;
    if (key == 0)
        return found;

    void walk(uint idx, in Rect clip)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        const rect = frames[idx].rect;
        if (node.key == key)
        {
            if (found.count == 0)
            {
                const visible = rect.intersection(clip);
                found.rect = visible;
                found.clipped = visible.empty;
            }
            ++found.count;
        }
        const childClip = childClipOf(node, rect, clip);
        foreach (ci; node.children)
            walk(ci, floats(tree, ci) ? unclipped() : childClip);
    }

    walk(tree.root, unclipped());
    return found;
}

@("ui.state.rectOfKey.namesAtMostOneElement")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    const a = b.add(Widget(kind: WidgetKind.text, text: "alpha", key: 7));
    const c = b.add(Widget(kind: WidgetKind.text, text: "beta", key: 9));
    const col = b.add(Widget(kind: WidgetKind.column, children: [a, c]));
    auto tree = b.finish(col);
    auto frames = layout(tree);

    const hit = rectOfKey(tree, frames, 7);
    assert(hit.ok && !hit.ambiguous && !hit.missing);
    assert(hit.rect == frames[a].rect, "the rect the painter used (IXR27)");
    assert(rectOfKey(tree, frames, 9).rect == frames[c].rect);

    // 0 is "unkeyed", never a name — otherwise every plain widget answers.
    assert(rectOfKey(tree, frames, 0).missing);
    assert(rectOfKey(tree, frames, 1234).missing);
}

@("ui.state.rectOfKey.duplicatesAreAmbiguousNotAContest")
@safe unittest
{
    // `ANC7`: adopting `keyAt`'s last-in-paint-order-wins would reproduce
    // CSS's N-instances-resolve-to-the-last failure. A duplicate must be
    // reported, and `ok` must be false so no caller can act on a guess.
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    const one = b.add(Widget(kind: WidgetKind.text, text: "first", key: 3));
    const two = b.add(Widget(kind: WidgetKind.text, text: "second", key: 3));
    const col = b.add(Widget(kind: WidgetKind.column, children: [one, two]));
    auto tree = b.finish(col);
    auto frames = layout(tree);

    const hit = rectOfKey(tree, frames, 3);
    assert(hit.ambiguous && hit.count == 2);
    assert(!hit.ok, "no positional fallback — the caller must refuse");
}

@("ui.state.rectOfKey.scrolledOutIsNotGone")
@safe unittest
{
    // `ANC3`: a keyed row scrolled out of its viewport is found-but-clipped,
    // which is a different answer from "no such key" — an anchor that cannot
    // tell them apart either re-places to a stale rect or vanishes silently.
    import sparkles.ui.geometry : Point, SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    uint[] rows;
    foreach (i, t; ["zero", "one", "two", "three"])
        rows ~= b.add(Widget(kind: WidgetKind.text, text: t,
            key: cast(size_t)(100 + i)));
    const inner = b.add(Widget(kind: WidgetKind.column, children: rows));
    // A two-row viewport scrolled down by three: only "three" is on screen.
    const vp = b.add(Widget(kind: WidgetKind.column, children: [inner],
        height: SizeSpec.fixed(2), clipY: true, childOffset: Point(0, 3)));
    auto tree = b.finish(vp);
    auto frames = layout(tree);

    const shown = rectOfKey(tree, frames, 103);
    assert(shown.ok, "the row inside the viewport resolves normally");

    const scrolledOut = rectOfKey(tree, frames, 100);
    assert(scrolledOut.count == 1 && scrolledOut.clipped);
    assert(!scrolledOut.ok && !scrolledOut.missing,
        "found, but nothing of it is on screen — not the same as absent");
}

@("ui.state.sourceOffsetAt.charPreciseThroughWrap")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;
    import sparkles.ui.wrap : TextWrap;

    // "alpha beta" wrapped at 7 → "alpha" / "beta"; identity at bytes 50..60.
    auto b = Builder();
    Widget para = Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
        TextSpan("• ", noBreak: true),               // synthetic leader
        TextSpan("alpha beta", srcStart: 50, srcEnd: 60),
    ]);
    para.width.max = 7;
    para.hangIndent = 2;
    const t = b.add(para);
    auto tree = b.finish(b.container(WidgetKind.column, [t]));
    auto frames = layout(tree);

    assert(sourceOffsetAt(tree, frames, Point(0, 0)) == -1);      // the leader
    assert(sourceOffsetAt(tree, frames, Point(2, 0)) == 50);      // 'a'lpha
    assert(sourceOffsetAt(tree, frames, Point(4, 0)) == 52);      // al'p'ha
    assert(sourceOffsetAt(tree, frames, Point(2, 1)) == 56);      // 'b'eta (hang)
    assert(sourceOffsetAt(tree, frames, Point(1, 1)) == -1);      // hang gutter
    assert(sourceOffsetAt(tree, frames, Point(30, 0)) == -1);     // past the text
}

@("ui.state.runs.answerAsOneClusterSpansDo")
@safe unittest
{
    import std.conv : text;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.layout : layout;
    import sparkles.ui.style : Palette, TextStyle;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;
    import sparkles.ui.wrap : TextWrap, wrapRuns;
    import sparkles.base.term_color : RgbColor;

    // Rows a cell layout reads merge simple clusters into runs; hit tests,
    // selection, the rows' text and the display list answer exactly as the
    // same rows of one-cluster spans do: a leader with no source, plain and
    // emphasized text, wide and combining clusters, a tab, and a span whose
    // source does not map byte for byte.
    Widget para = Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
        TextSpan("• ", noBreak: true),
        TextSpan("plain words 日本語 café and more ", srcStart: 10, srcEnd: 47),
        TextSpan("emphasized text", srcStart: 47, srcEnd: 62, textStyle: TextStyle(bold: true)),
        TextSpan(" then\ta tab and the end", srcStart: 62, srcEnd: 85),
        TextSpan(" replaced", srcStart: 85, srcEnd: 90),
    ]);
    para.hangIndent = 2;
    const pal = Palette.init;
    // Unwrapped, a row runs past a narrow box and is clipped by cluster.
    foreach (wrap; [TextWrap.greedy, TextWrap.none])
    foreach (width; 6 .. 40)
    {
        para.wrap = wrap;
        para.width.max = width;
        WidgetTree[2] trees;
        Frame[][2] frameSets;
        foreach (k, runs; [true, false])
        {
            wrapRuns = runs;
            scope (exit) wrapRuns = true;
            auto b = Builder();
            const t = b.add(para);
            trees[k] = b.finish(b.container(WidgetKind.column, [t]));
            frameSets[k] = layout(trees[k]);
        }
        size_t runSpans;
        foreach (ref const f; frameSets[0])
            foreach (line; f.paintSpanLines)
                foreach (ref const s; line)
                    runSpans += s.runClusters > 1;
        assert(runSpans > 0 || wrap == TextWrap.none, text("runs at ", width));
        foreach (y; 0 .. 12)
            foreach (x; 0 .. width + 3)
                foreach (affinity; [WrapAffinity.before, WrapAffinity.after])
                    assert(sourceOffsetAt(trees[0], frameSets[0], Point(x, y), affinity)
                        == sourceOffsetAt(trees[1], frameSets[1], Point(x, y), affinity),
                        text("hit at ", x, ",", y, " width ", width));
        foreach (lo; 8 .. 92)
            foreach (hi; lo + 1 .. 93)
                assert(selectionRects(trees[0], frameSets[0], lo, hi)
                    == selectionRects(trees[1], frameSets[1], lo, hi),
                    text("selection ", lo, "..", hi, " width ", width));
        assert(documentRows(trees[0], frameSets[0]) == documentRows(trees[1], frameSets[1]));
        assert(buildDisplayList(trees[0], frameSets[0], pal, RgbColor(200, 200, 200), RgbColor(0, 0, 0))
            == buildDisplayList(trees[1], frameSets[1], pal, RgbColor(200, 200, 200), RgbColor(0, 0, 0)),
            text("display list at ", width));
    }
}

@("ui.state.documentRows.textAndSourceRanges")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;
    import sparkles.ui.wrap : TextWrap;

    // A wrapped rich paragraph with source identity + a synthetic leader.
    auto b = Builder();
    Widget para = Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
        TextSpan("• ", noBreak: true),                    // synthetic
        TextSpan("alpha beta gamma", srcStart: 100, srcEnd: 116),
    ]);
    para.width.max = 9;
    const t = b.add(para);
    auto tree = b.finish(b.container(WidgetKind.column, [t]));
    auto frames = layout(tree);

    auto rows = documentRows(tree, frames);
    assert(rows.length >= 2);
    assert(rows[0].text == "• alpha" || rows[0].text == "• alpha ");
    assert(rows[0].srcStart == 100);           // the leader added no identity
    assert(rows[1].srcStart > 100 && rows[1].srcEnd <= 116);
}


@("ui.state.documentRows.rowsJoinInWalkOrderAndBlankRowsStayNull")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;

    // Row 0: a chrome cell, then a line whose source spans a synthetic marker
    // interrupts. Row 1: a spacer nothing writes to. Row 2: one more line.
    auto b = Builder();
    const num = b.add(Widget(kind: WidgetKind.text, text: "7 "));
    const line = b.add(Widget(kind: WidgetKind.rich, spans: [
        TextSpan("ab", srcStart: 10, srcEnd: 12),
        TextSpan("·"),
        TextSpan("cd", srcStart: 12, srcEnd: 14),
    ]));
    const first = b.container(WidgetKind.row, [num, line]);
    Widget gap = Widget(kind: WidgetKind.box);
    gap.height = SizeSpec.fixed(1);
    const spacer = b.add(gap);
    const last = b.add(Widget(kind: WidgetKind.rich,
        spans: [TextSpan("ef", srcStart: 20, srcEnd: 22)]));
    auto tree = b.finish(b.container(WidgetKind.column, [first, spacer, last]));

    const rows = documentRows(tree, layout(tree));
    assert(rows.length == 3);
    assert(rows[0].text == "7 ab·cd" && rows[0].sourceText == "abcd");
    assert(rows[0].srcStart == 10 && rows[0].srcEnd == 14);
    assert(rows[1].text is null && rows[1].sourceText is null);
    assert(rows[1].srcStart == size_t.max);
    assert(rows[2].text == "ef" && rows[2].sourceText == "ef");
}

/// A store keeps one block across calls, pads to `minRows`, and blanks what
/// the last call left behind, its text included.
@("ui.state.documentRows.aStoreIsReusedAndPadded")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;

    auto b = Builder();
    const one = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("ab", srcStart: 0, srcEnd: 2)]));
    const two = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("cd", srcStart: 3, srcEnd: 5)]));
    auto tall = b.finish(b.container(WidgetKind.column, [one, two]));
    const tallFrames = layout(tall);
    auto c = Builder();
    const lone = c.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("ef", srcStart: 6, srcEnd: 8)]));
    auto short_ = c.finish(c.container(WidgetKind.column, [lone]));
    const shortFrames = layout(short_);

    DocRowStore store;
    const first = documentRows(tall, tallFrames, store, minRows: 5);
    assert(first.length == 5);
    assert(first[1].text == "cd" && first[4].srcStart == size_t.max);
    const block = &first[0];
    const text = &first[0].text[0];

    const second = documentRows(short_, shortFrames, store, minRows: 4);
    assert(&second[0] is block, "the same block");
    assert(second.length == 4);
    assert(second[0].text == "ef" && second[0].srcStart == 6);
    assert(&second[0].text[0] is text, "the same text block");
    assert(second[1].text is null && second[1].srcStart == size_t.max, "blanked");
}

// ── Scrollbar (STM2)─────────────────────────────────────────────────────────

/// A scrollbar thumb's resolved geometry on its track, in abstract units.
struct ThumbGeometry
{
    int start;  /// offset of the thumb's leading edge within the track
    int extent; /// thumb length (≥ 1 whenever the track is non-empty)
}

/**
The one thumb formula (`STM2`) — every backend renders this; none owns its own.
`content`/`viewport` are in content units (lines, cells); `track` is the
scrollbar's length in the backend's track units — cells for the TUI, pixels
for the GUI, whose grabbable-minimum thumb is `minExtent` (1 cell vs ~24 px).
Integer-exact: the thumb spans the whole track when everything fits, never
leaves it, and reaches the far end exactly at `offset == content - viewport`.
*/
ThumbGeometry scrollbarThumb(long content, long viewport, long offset, int track,
    int minExtent = 1) pure nothrow @nogc
{
    if (track <= 0)
        return ThumbGeometry(0, 0);
    if (content <= viewport || content <= 0)
        return ThumbGeometry(0, track); // everything visible: thumb = track

    auto extent = cast(int) (cast(long) track * viewport / content);
    if (extent < minExtent)
        extent = minExtent;
    if (extent < 1)
        extent = 1;
    if (extent > track)
        extent = track;

    const maxOffset = content - viewport;
    auto clamped = offset < 0 ? 0 : (offset > maxOffset ? maxOffset : offset);
    const start = cast(int) (cast(long) (track - extent) * clamped / maxOffset);
    return ThumbGeometry(start, extent);
}

/**
Whether one cell intersects the thumb painted at pixel resolution.

A cell-position input backend discards the pointer's sub-cell remainder, while
a pixel canvas may paint a proportional thumb across part of two cells. Both
cells must count as the handle: otherwise clicking the visible half in the
second cell is misclassified as a track press and jumps the document.
*/
bool scrollbarThumbIntersectsCell(long content, long viewport, long offset,
    int trackCells, int at, int cellPixels, int minExtentPixels)
    pure nothrow @nogc
{
    if (trackCells <= 0 || at < 0 || at >= trackCells || cellPixels <= 0)
        return false;
    const long pixelTrack_ = cast(long) trackCells * cellPixels;
    const pixelTrack = pixelTrack_ > int.max ? int.max : cast(int) pixelTrack_;
    const thumb = scrollbarThumb(content, viewport, offset, pixelTrack,
        minExtentPixels);
    const long cellStart = cast(long) at * cellPixels;
    const long cellEnd = cellStart + cellPixels;
    return cellStart < cast(long) thumb.start + thumb.extent
        && cellEnd > thumb.start;
}

/**
Scroll position as a value (`STM2`): the offset of the first visible content
unit, advanced by transformations that clamp against `content`/`viewport` —
the caller assigns the result and reads `offset` back into `Widget.childOffset`.
*/
struct ScrollState
{
    long offset;

@safe pure nothrow @nogc:

    /// The largest valid offset for this content/viewport pair.
    static long maxOffset(long content, long viewport)
        => content > viewport ? content - viewport : 0;

    /// Scrolled by `delta` units (positive = towards the end), clamped.
    ScrollState scrolledBy(long delta, long content, long viewport) const
    {
        auto o = offset + delta;
        const limit = maxOffset(content, viewport);
        if (o < 0)
            o = 0;
        if (o > limit)
            o = limit;
        return ScrollState(o);
    }

    /// Jumped so the thumb's leading edge lands at `trackPos - grab` — the
    /// inverse mapping a click/drag on the scrollbar needs. `grab` is the
    /// pointer's offset within the thumb from $(LREF pressedAt), so a drag
    /// moves the thumb relative to where it was grabbed instead of snapping
    /// its leading edge under the pointer.
    ScrollState draggedTo(int trackPos, long content, long viewport,
        int track, int grab = 0, int minExtent = 1) const
    {
        const limit = maxOffset(content, viewport);
        const thumb = scrollbarThumb(content, viewport, offset, track,
            minExtent);
        const span = track - thumb.extent;
        if (span <= 0 || limit == 0)
            return ScrollState(0);
        const at = trackPos - grab;
        auto p = at < 0 ? 0 : (at > span ? span : at);
        return ScrollState(cast(long) p * limit / span);
    }

    /// A scrollbar press: $(B inside the thumb) it grabs in place — the
    /// state is unchanged and `grab` receives the pointer's offset within
    /// the thumb (a click on the handle must not move it); $(B on the
    /// track) it jumps the thumb's leading edge to the pointer (`grab` 0).
    ScrollState pressedAt(int trackPos, long content, long viewport,
        int track, out int grab, int minExtent = 1) const
    {
        const thumb = scrollbarThumb(content, viewport, offset, track,
            minExtent);
        if (trackPos >= thumb.start && trackPos < thumb.start + thumb.extent)
        {
            grab = trackPos - thumb.start;
            return this;
        }
        grab = 0;
        return draggedTo(trackPos, content, viewport, track,
            minExtent: minExtent);
    }
}

@("ui.state.scrollbarThumb.propertyWithinTrack")
@safe pure nothrow @nogc
unittest
{
    // At every (content, viewport, offset), the thumb stays within the track,
    // has extent ≥ 1, starts at 0 for offset 0, and ends flush at max offset.
    foreach (content; [1L, 5L, 40L, 1000L])
        foreach (viewport; [1L, 10L, 40L])
            foreach (track; [1, 3, 10, 25])
            {
                const limit = ScrollState.maxOffset(content, viewport);
                foreach (offset; [0L, 1L, limit / 2, limit])
                {
                    const t = scrollbarThumb(content, viewport, offset, track);
                    assert(t.extent >= 1 && t.extent <= track);
                    assert(t.start >= 0 && t.start + t.extent <= track);
                    if (offset == 0)
                        assert(t.start == 0);
                    if (offset == limit)
                        assert(t.start + t.extent == track); // flush at the end
                }
            }
}

@("ui.state.scrollbarThumb.pixelHandleCoversEveryIntersectedInputCell")
@safe pure nothrow @nogc unittest
{
    // At offset 47 the one-cell formula starts at cell 2, while Raylib's
    // 24px thumb starts at px 60 and ends at 84: it visibly occupies parts of
    // both 24px input cells 2 and 3. Either cell is therefore the handle.
    const logical = scrollbarThumb(100, 6, 47, 6);
    assert(logical.start == 2 && logical.extent == 1);
    assert(scrollbarThumbIntersectsCell(100, 6, 47, 6, 2, 24, 24));
    assert(scrollbarThumbIntersectsCell(100, 6, 47, 6, 3, 24, 24));
    assert(!scrollbarThumbIntersectsCell(100, 6, 47, 6, 4, 24, 24));
}

@("ui.state.scrollState.clampAndDrag")
@safe pure nothrow @nogc
unittest
{
    // 100 lines in a 10-line viewport.
    auto s = ScrollState(0).scrolledBy(-5, 100, 10);
    assert(s.offset == 0);                       // clamped at the top
    s = s.scrolledBy(1000, 100, 10);
    assert(s.offset == 90);                      // clamped at the bottom
    // Dragging the thumb to the top / bottom of a 10-cell track.
    assert(s.draggedTo(0, 100, 10, 10).offset == 0);
    assert(ScrollState(0).draggedTo(10, 100, 10, 10).offset == 90);
}

@("ui.state.scrollState.thumbPressGrabsInPlace")
@safe pure nothrow @nogc
unittest
{
    // 40 units in a 10-unit viewport on a 10-cell track: thumb extent
    // 10*10/40 = 2, at offset 12 it starts at 12*8/30 = 3 → cells [3, 5).
    const s = ScrollState(12);
    int grab;

    // A press INSIDE the thumb grabs in place — the offset must not move.
    assert(s.pressedAt(4, 40, 10, 10, grab).offset == 12);
    assert(grab == 1);
    // The drag then moves the thumb relative to the grab point: one cell
    // down lands the leading edge at 4 → 4*30/8 = 15.
    assert(s.draggedTo(5, 40, 10, 10, grab).offset == 15);

    // A press on the TRACK jumps the leading edge to the pointer.
    assert(s.pressedAt(8, 40, 10, 10, grab).offset == 30);
    assert(grab == 0);
    assert(s.pressedAt(0, 40, 10, 10, grab).offset == 0);
}

// ── Selection (STM3) ─────────────────────────────────────────────────────────


/**
The whole scrollbar as one machine (`STM9`, `IXB1`): geometry (`STM2`),
the grab-relative interaction (a press on the handle grabs in place, on the
track jumps; drags move relative to the grab; the grab owns the pointer
until release), hover, and the wanted pointer shape — axis-aware, so a
vertical and a horizontal bar run the same logic in every backend.

Positions are track-relative units along the bar's axis (cells or px — the
machine is unit-agnostic like `SplitState`). External scrolls (wheel, keys)
keep the machine in sync by assigning `offset` through $(LREF scrolledTo).
*/
struct ScrollbarState
{
    Axis axis = Axis.y; /// the axis the bar travels along: `y` is the usual right-edge bar
    long offset;   /// first visible content unit (the pane reads this back)
    bool dragging; /// a live grab owns the pointer until `released`
    bool hovered;  /// the pointer sits on the bar (hover chrome / shape)
    private int grab; // pointer offset within the grabbed thumb
    private int dragAt; // track position where this grab began
    private int dragStart; // thumb leading edge established by the press
    private long dragOffset; // exact offset at that position

@safe pure nothrow @nogc:

    /// A press at `trackPos`: on the thumb it grabs in place, on the track
    /// it jumps the leading edge there; either way the grab begins.
    ScrollbarState pressed(int trackPos, long content, long viewport,
        int track, int minExtent = 1) const
    {
        const thumb = scrollbarThumb(content, viewport, offset, track,
            minExtent);
        const onThumb = trackPos >= thumb.start
            && trackPos < thumb.start + thumb.extent;
        int g;
        const next = ScrollState(offset)
            .pressedAt(trackPos, content, viewport, track, g, minExtent);
        const span = track - thumb.extent;
        int start = onThumb ? thumb.start : trackPos;
        if (start < 0)
            start = 0;
        if (start > span)
            start = span;
        return ScrollbarState(axis: axis, offset: next.offset,
            dragging: true, hovered: hovered, grab: g,
            dragAt: trackPos, dragStart: start, dragOffset: next.offset);
    }

    /// Grabs a backend-confirmed painted-thumb hit without moving the offset.
    ScrollbarState pressedThumb(int trackPos, long content, long viewport,
        int track, int minExtent = 1) const
    {
        const thumb = scrollbarThumb(content, viewport, offset, track,
            minExtent);
        return ScrollbarState(axis: axis, offset: offset, dragging: true,
            hovered: hovered, dragAt: trackPos, dragStart: thumb.start,
            dragOffset: offset);
    }

    /// A drag while grabbed: the thumb follows relative to the grab point,
    /// wherever the pointer strays. A no-op unless dragging.
    ScrollbarState dragged(int trackPos, long content, long viewport,
        int track, int minExtent = 1) const
    {
        if (!dragging)
            return this;
        const limit = ScrollState.maxOffset(content, viewport);
        const thumb = scrollbarThumb(content, viewport, dragOffset, track,
            minExtent);
        const span = track - thumb.extent;
        if (span <= 0 || limit == 0)
            return ScrollbarState(axis: axis, offset: dragOffset,
                dragging: true,
                hovered: hovered, grab: grab, dragAt: dragAt,
                dragStart: dragStart, dragOffset: dragOffset);

        // Anchor the drag to the exact offset captured on press. Re-running
        // the lossy thumb→offset inverse at the same track coordinate can
        // otherwise change the offset before the pointer has moved at all.
        const delta = trackPos - dragAt;
        long next = dragOffset;
        if (delta != 0)
        {
            int start = dragStart + delta;
            if (start < 0)
                start = 0;
            if (start > span)
                start = span;
            next = cast(long) start * limit / span;
        }
        return ScrollbarState(axis: axis, offset: next, dragging: true,
            hovered: hovered, grab: grab, dragAt: dragAt,
            dragStart: dragStart, dragOffset: dragOffset);
    }

    /// Released: the offset stays, the grab ends.
    ScrollbarState released() const
        => ScrollbarState(axis: axis, offset: offset, hovered: hovered);

    /// Hover state from a hit test (the bar's own rect, backend-measured).
    ScrollbarState hoveredNow(bool over) const
        => ScrollbarState(axis: axis, offset: offset, dragging: dragging,
            hovered: over, grab: grab, dragAt: dragAt, dragStart: dragStart,
            dragOffset: dragOffset);

    /// An external scroll (wheel, keys, a reveal) moved the pane.
    ScrollbarState scrolledTo(long offset_) const
        => ScrollbarState(axis: axis, offset: offset_, dragging: dragging,
            hovered: hovered, grab: grab, dragAt: dragAt,
            dragStart: dragStart, dragOffset: dragOffset);

    /// The thumb for a `track`-unit-long bar (STM2's one formula).
    ThumbGeometry thumb(long content, long viewport, int track,
        int minExtent = 1) const
        => scrollbarThumb(content, viewport, offset, track, minExtent);

    /// The pointer shape this bar wants while hovered or grabbed: its axis's
    /// scroll affordance from the `INP29` table; `default_` when idle. A live
    /// grab outranks hover — hosts re-assert it every drag (terminals may
    /// reset the pointer when a drag starts).
    PointerShape shape() const
        => dragging || hovered
            ? shapeOf(axis == Axis.y ? Affordance.scrollY : Affordance.scrollX, dragging)
            : PointerShape.default_;

    /**
    Whether the bar should render at its expanded width (`IXB10`).

    Hover-expand is an affordance that presumes a pointer can rest on the bar.
    Where the target declares `hover: false` there is no such thing, and the
    honest rendering is $(B permanently expanded) — a bar wide enough to grab
    with a fingertip — rather than a thin rail easing open on a hover that
    never occurs. Hosts asked `hovered || dragging` directly before this, which
    on a touchscreen animated against the stale position of the last tap
    (`IXR26`).
    */
    bool expanded(in InputCapabilities caps) const
        => dragging || hovered || !caps.hover;
}

@("ui.state.scrollbarState.expandedWithoutHover")
@safe pure nothrow @nogc
unittest
{
    const idle = ScrollbarState(Axis.y);

    // With a mouse the bar is a thin rail until hovered or grabbed.
    assert(!idle.expanded(mousePointer));
    assert(idle.hoveredNow(true).expanded(mousePointer));
    assert(idle.pressed(0, 100, 10, 50).expanded(mousePointer));

    // Without hover it is always grabbable: the affordance cannot be revealed,
    // so it is never hidden. This is the assertion that makes IXR26
    // unrepresentable rather than fixed per host.
    assert(idle.expanded(touchPointer));

    // A cell target has hover, so it keeps the reveal.
    assert(!idle.expanded(cellPointer));
}

@("ui.state.scrollbarState.grabDragReleaseAndShape")
@safe pure nothrow @nogc
unittest
{
    // 40 units in a 10-unit viewport, 10-cell track: thumb [3, 5) at 12.
    auto sb = ScrollbarState(Axis.y, 12);
    assert(sb.shape == PointerShape.default_);

    // A press on the handle grabs in place; the drag moves grab-relative.
    sb = sb.pressed(4, 40, 10, 10);
    assert(sb.dragging && sb.offset == 12);
    assert(sb.shape == PointerShape.nsResize);
    sb = sb.dragged(4, 40, 10, 10);
    assert(sb.offset == 12, "a stationary captured pointer cannot scroll");
    sb = sb.dragged(5, 40, 10, 10);
    assert(sb.offset == 15);
    sb = sb.released();
    assert(!sb.dragging && sb.offset == 15);

    // A track press jumps the leading edge to the pointer.
    sb = sb.pressed(0, 40, 10, 10);
    assert(sb.offset == 0);
    sb = sb.released();

    // Drags without a grab are no-ops; a horizontal bar wants ew-resize.
    assert(sb.dragged(9, 40, 10, 10) == sb);
    auto hb = ScrollbarState(Axis.x).hoveredNow(true);
    assert(hb.shape == PointerShape.ewResize);

    // External scrolls keep the machine in sync.
    assert(sb.scrolledTo(30).thumb(40, 10, 10).start == 8);
}

/**
The one pointer-shape decision (`IXB4`): what the terminal/window pointer
should look like given the workspace's interaction state. Live grabs
outrank hover — a divider drag holds `ew-resize` and a grabbed bar holds
its axis shape wherever the pointer strays — then divider hover, then any
hovered bar's shape. Pass the bars in priority order (horizontal before
vertical keeps `ew-resize` winning ties, matching both shipped hosts).

Every host consumes this ONE function: the TUI writes the result as
OSC 22 (re-asserting mid-grab — terminals may reset the pointer when a
drag starts), the GUI maps it to the window cursor. Each shape comes from
the `INP29` table (`shapeOf`): the split is a column divider (`divideX`),
each bar its axis's scroll affordance.
*/
PointerShape wantedPointerShape(in SplitState split, bool overDivider,
    scope const(ScrollbarState)[] bars...) @safe pure nothrow @nogc
{
    if (split.dragging)
        return shapeOf(Affordance.divideX, true);
    foreach (ref const b; bars)
        if (b.dragging)
            return b.shape;
    if (overDivider)
        return shapeOf(Affordance.divideX, false);
    foreach (ref const b; bars)
        if (b.hovered)
            return b.shape;
    return PointerShape.default_;
}

@("ui.state.wantedPointerShape.priority")
@safe pure nothrow @nogc
unittest
{
    const idleV = ScrollbarState(Axis.y);
    const idleH = ScrollbarState(Axis.x);
    const split = SplitState(32);

    assert(wantedPointerShape(split, false, idleH, idleV)
        == PointerShape.default_);
    // A live divider drag outranks everything.
    assert(wantedPointerShape(split.started(32), true,
        idleH.hoveredNow(true), idleV) == PointerShape.ewResize);
    // A grabbed bar outranks divider hover; its axis picks the shape.
    const grabbedV = idleV.pressed(0, 100, 10, 10);
    assert(wantedPointerShape(split, true, idleH, grabbedV)
        == PointerShape.nsResize);
    // Divider hover outranks bar hover; bar hover wins over idle.
    assert(wantedPointerShape(split, true, idleH.hoveredNow(true), idleV)
        == PointerShape.ewResize);
    assert(wantedPointerShape(split, false, idleH, idleV.hoveredNow(true))
        == PointerShape.nsResize);
}

/**
A selection as one Regular value (`STM3`): an `anchor` (where it started) and a
`focus` (where it is now) over any ordered position type — `long` line numbers,
byte offsets, or a comparable (line, column) pair. "No selection" is a $(B mode)
(`active == false`), not a `-1` sentinel, and `lo`/`hi` present the normalized
bounds so consumers never re-derive min/max.
*/
struct Selection(T)
{
    bool active;
    T anchor;
    T focus;

@safe pure nothrow @nogc:

    /// A selection started at `at` (anchor = focus; empty but active).
    static Selection started(T at) => Selection(true, at, at);

    /// This selection extended to `to` (starts one if inactive).
    Selection extended(T to) const
        => active ? Selection(true, anchor, to) : started(to);

    /// The empty, inactive selection.
    static Selection cleared() => Selection.init;

    /// Normalized bounds (`lo <= hi`); meaningful only while `active`.
    T lo() const => focus < anchor ? focus : anchor;
    /// ditto
    T hi() const => anchor < focus ? focus : anchor;

    /// `true` iff `pos` lies within the (inclusive) selected range.
    bool contains(T pos) const
        => active && !(pos < lo) && !(hi < pos);
}

@("ui.state.selection.anchorFocusNormalization")
@safe pure nothrow @nogc
unittest
{
    alias Sel = Selection!long;
    auto s = Sel.started(7);
    assert(s.active && s.lo == 7 && s.hi == 7 && s.contains(7));

    s = s.extended(3); // dragged upward: focus < anchor still normalizes
    assert(s.lo == 3 && s.hi == 7);
    assert(s.contains(3) && s.contains(5) && s.contains(7) && !s.contains(8));

    assert(!Sel.cleared.active);
    assert(!Sel.cleared.contains(0)); // inactive contains nothing
    // Extending an inactive selection starts one.
    assert(Sel.cleared.extended(4) == Sel.started(4));
}

// ── Disclosure (STM5) ────────────────────────────────────────────────────────

/**
One opened/collapsed machine (`STM5`) serving $(B both) tree expand/collapse
and content folding — the same question over different keys. The state is a
default polarity plus a sorted set of $(B exceptions), so a tree (default
closed, opening nodes) and a folded document (default open, closing regions)
share the machine, and "open all" / "close all" are O(1) resets rather than
enumerations.

Transformations return new values and copy the exception set on change, so the
public operations support snapshot/replay without mutating an earlier state.
The exposed D slice still aliases under a default struct copy; `UI-O1` tracks
the representation work required before this type can claim full Regular value
semantics.
*/
struct DisclosureState(Key)
{
    /// What a key not in `exceptions` is.
    bool defaultOpen;
    /// Sorted, unique keys that differ from the default.
    Key[] exceptions;

@safe pure nothrow:

    /// `true` iff `k` is open under the current polarity + exceptions.
    bool isOpen(in Key k) const @nogc
        => defaultOpen != inExceptions(k);

    /// This state with `k` toggled.
    DisclosureState toggled(Key k) const
        => DisclosureState(defaultOpen,
            inExceptions(k) ? without(k) : withKey(k));

    /// This state with `k` forced open / closed.
    DisclosureState opened(Key k) const
        => isOpen(k) ? DisclosureState(defaultOpen, exceptions.dup) : toggled(k);
    /// ditto
    DisclosureState closed(Key k) const
        => isOpen(k) ? toggled(k) : DisclosureState(defaultOpen, exceptions.dup);

    /// Everything open / everything closed (`zR` / `zM`): a polarity reset.
    static DisclosureState allOpen() => DisclosureState(true, null);
    /// ditto
    static DisclosureState allClosed() => DisclosureState(false, null);

    private bool inExceptions(in Key k) const @nogc
    {
        size_t lo = 0, hi = exceptions.length;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            if (exceptions[mid] < k)
                lo = mid + 1;
            else
                hi = mid;
        }
        return lo < exceptions.length && !(k < exceptions[lo]) && !(exceptions[lo] < k);
    }

    private Key[] withKey(Key k) const
    {
        size_t lo = 0, hi = exceptions.length;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            if (exceptions[mid] < k)
                lo = mid + 1;
            else
                hi = mid;
        }
        auto result = new Key[](exceptions.length + 1);
        result[0 .. lo] = exceptions[0 .. lo];
        result[lo] = k;
        result[lo + 1 .. $] = exceptions[lo .. $];
        return result;
    }

    private Key[] without(in Key k) const
    {
        Key[] result;
        result.reserve(exceptions.length);
        foreach (e; exceptions)
            if (e < k || k < e)
                result ~= e;
        return result;
    }
}

@("ui.state.disclosure.servesTreeAndFolding")
@safe pure nothrow
unittest
{
    // A tree: default closed, the user opens nodes (keyed here by id).
    alias Tree = DisclosureState!int;
    auto t = Tree.allClosed;
    assert(!t.isOpen(3));
    t = t.toggled(3);
    assert(t.isOpen(3) && !t.isOpen(4));
    t = t.opened(5).opened(1);
    assert(t.exceptions == [1, 3, 5]); // sorted, unique
    t = t.closed(3);
    assert(!t.isOpen(3) && t.isOpen(1) && t.isOpen(5));

    // A folded document: default open, folds are closed regions (keyed by
    // source span start — any orderable key works).
    alias Folds = DisclosureState!size_t;
    auto f = Folds.allOpen;
    assert(f.isOpen(120));
    f = f.closed(120);
    assert(!f.isOpen(120) && f.isOpen(300));
    assert(Folds.allOpen.isOpen(120)); // zR: O(1) reset, not an enumeration

    // Functional updates compare and leave the earlier snapshot unchanged.
    const snapshot = f;
    f = f.toggled(300);
    assert(snapshot != f && !snapshot.isOpen(120) && snapshot.isOpen(300));
}

// ── Timeline (STM6) ──────────────────────────────────────────────────────────

/**
Transient-effect timing as a mode machine (`STM6`): `idle → fadeIn → hold →
fadeOut → idle`, advanced by $(D stepped(dtMs, config)) — replacing the four
hand-decremented `float` timers in the GUI. A backend with no frame clock (the
event-driven TUI) collapses it without changing the caller: configure
`holdUntilDismissed` and call $(LREF Timeline.dismissed) on the next event.
*/
struct Timeline
{
    /// The phase of the effect.
    enum Phase : ubyte
    {
        idle,    /// not showing
        fadeIn,  /// appearing
        hold,    /// fully visible
        fadeOut, /// disappearing
    }

    /// Phase durations. `holdUntilDismissed` is the event-scoped mode: `hold`
    /// persists until $(LREF dismissed) — a mode, not a magic duration.
    static struct Config
    {
        int fadeInMs;
        int holdMs = 1200;
        int fadeOutMs;
        bool holdUntilDismissed;
    }

    Phase phase = Phase.idle;
    int elapsedMs;

@safe pure nothrow @nogc:

    /// A freshly-triggered effect (restarts if already running).
    static Timeline triggered(in Config cfg)
        => Timeline(cfg.fadeInMs > 0 ? Phase.fadeIn : Phase.hold, 0);

    /// Advanced by `dtMs` milliseconds.
    Timeline stepped(int dtMs, in Config cfg) const
    {
        auto t = Timeline(phase, elapsedMs + (dtMs > 0 ? dtMs : 0));
        for (;;)
        {
            const limit = t.phase == Phase.fadeIn ? cfg.fadeInMs
                : t.phase == Phase.hold ? (cfg.holdUntilDismissed ? int.max : cfg.holdMs)
                : t.phase == Phase.fadeOut ? cfg.fadeOutMs
                : int.max;
            if (t.phase == Phase.idle || t.elapsedMs < limit || limit == int.max)
                return t;
            const next = t.phase == Phase.fadeIn ? Phase.hold
                : t.phase == Phase.hold ? Phase.fadeOut : Phase.idle;
            t = Timeline(next, t.elapsedMs - limit);
        }
    }

    /// Dismissed by an event (the no-frame-clock collapse): holding ends now.
    Timeline dismissed(in Config cfg) const
        => phase == Phase.hold || phase == Phase.fadeIn
            ? Timeline(cfg.fadeOutMs > 0 ? Phase.fadeOut : Phase.idle, 0)
            : this;

    /// `true` while anything should be painted.
    bool visible() const => phase != Phase.idle;

    /// Opacity in percent (fades ramp linearly; `hold` is 100, `idle` 0).
    int alphaPercent(in Config cfg) const
    {
        final switch (phase) with (Phase)
        {
            case idle: return 0;
            case hold: return 100;
            case fadeIn:
                return cfg.fadeInMs <= 0 ? 100 : 100 * elapsedMs / cfg.fadeInMs;
            case fadeOut:
                return cfg.fadeOutMs <= 0 ? 0
                    : 100 - 100 * elapsedMs / cfg.fadeOutMs;
        }
    }
}

// ---------------------------------------------------------------------------
// Hover intent: warm-up, rest and cool-down (`STM14`, popup `TRG6`–`TRG10`).
// ---------------------------------------------------------------------------

/**
The hover-intent machine (`STM14`): a warm-up before an overlay opens, and a
cool-down before it closes.

It is not `Timeline` (`TRG6`). A warming overlay must be $(I absent) — out of
the display and hit lists — and `Timeline.fadeIn` already reports
`visible`; a warm-up cancelled from `fadeIn` would play a full-opacity fade
out; and on a terminal nothing steps a `Timeline` at all. So the reveal fade
starts only once this machine says `open`.

Every deadline is absolute (`TRG9`): the instant a phase was armed plus its
delay, never "now plus the delay" recomputed each step. The rest gate is
hit-id stability: the pointer moving inside the anchor keeps the warm-up
armed; moving to another anchor re-arms it. Time is a parameter, never read
(`TRG10`), so a test asserts which deadline was armed.
*/
struct DwellState
{
    /// Where the machine is.
    enum Phase : ubyte
    {
        idle,    /// nothing hovered, nothing open
        warming, /// resting on `hit`; opens at the deadline
        open,    /// the overlay for `hit` is open
        cooling, /// the pointer left `hit`'s open overlay; closes at the deadline
    }

    /// The delays, in milliseconds. Zero disables a phase outright rather
    /// than arming a zero-length timer (`TRG8`).
    struct Config
    {
        int warmupMs = 500;  ///
        int cooldownMs = 300; ///
    }

    Phase phase;   ///
    size_t hit;    /// the anchor this phase is about
    long armedAt;  /// when the current timer was armed

@safe pure nothrow @nogc:

    /// Whether the overlay is in the display and hit lists.
    bool visible() const => phase == Phase.open || phase == Phase.cooling;

    /// The armed deadline, absolute; `long.max` when nothing is armed.
    long deadline(in Config cfg) const
    {
        final switch (phase)
        {
            case Phase.idle, Phase.open: return long.max;
            case Phase.warming: return armedAt + cfg.warmupMs;
            case Phase.cooling: return armedAt + cfg.cooldownMs;
        }
    }

    /**
    The pointer rests on `hitId` (0 = no anchor) at `nowMs`. `skipWarmup` is
    the cool-down arbiter's answer ($(LREF WarmupArbiter)): a neighbour closed
    a moment ago, so this one opens at once.
    */
    DwellState hovered(size_t hitId, long nowMs, in Config cfg, bool skipWarmup = false) const
    {
        final switch (phase)
        {
            case Phase.idle:
                if (hitId == 0)
                    return this;
                if (cfg.warmupMs <= 0 || skipWarmup)
                    return DwellState(Phase.open, hitId, nowMs);
                return DwellState(Phase.warming, hitId, nowMs);
            case Phase.warming:
                if (hitId == hit)
                    return this; // the rest gate holds: the deadline stands
                return DwellState.init.hovered(hitId, nowMs, cfg, skipWarmup);
            case Phase.open:
                if (hitId == hit)
                    return this;
                // Straight onto another anchor: it hands over at once, as it
                // would from `cooling` — the reader is already reading tips.
                // Cooling here would drop the new anchor, and a pointer
                // holding still on it sends nothing more to recover it.
                if (hitId != 0)
                    return DwellState(Phase.open, hitId, nowMs);
                if (cfg.cooldownMs <= 0)
                    return DwellState.init;
                return DwellState(Phase.cooling, hit, nowMs);
            case Phase.cooling:
                if (hitId == hit)
                    return DwellState(Phase.open, hit, armedAt); // back before it closed
                if (hitId == 0)
                    return this;
                // Another anchor while this one cools: it hands over at once.
                return DwellState(Phase.open, hitId, nowMs);
        }
    }

    /// Time reached `nowMs`: a deadline that has passed fires.
    DwellState ticked(long nowMs, in Config cfg) const
    {
        if (nowMs < deadline(cfg))
            return this;
        final switch (phase)
        {
            case Phase.idle, Phase.open: return this;
            case Phase.warming: return DwellState(Phase.open, hit, deadline(cfg));
            case Phase.cooling: return DwellState.init;
        }
    }

    /// How long until the armed deadline, for the host's wake (`wakeIn`);
    /// `long.max` when nothing is armed.
    long wakeAfter(long nowMs, in Config cfg) const
    {
        const d = deadline(cfg);
        return d == long.max ? long.max : (d > nowMs ? d - nowMs : 0);
    }
}

/**
The cross-instance cool-down (`TRG7`): two integers, no per-widget state.
After one hover overlay closes, another opened within `skipWindowMs` skips
its warm-up, so a reader sweeping along a toolbar sees each tip at once.
*/
struct WarmupArbiter
{
    long lastClosedMs = long.min; /// when the last overlay closed
    int skipWindowMs = 300;       /// zero disables the skip (`TRG8`)

@safe pure nothrow @nogc:

    /// Whether an overlay opening at `nowMs` skips its warm-up.
    bool skips(long nowMs) const
        => skipWindowMs > 0 && lastClosedMs != long.min && nowMs - lastClosedMs < skipWindowMs;

    /// An overlay closed at `nowMs`.
    WarmupArbiter closed(long nowMs) const => WarmupArbiter(nowMs, skipWindowMs);
}

/**
The timing a target can honour (`TRG6`): with no frame clock, as on a
terminal, every timed behaviour collapses to its event-scoped equivalent —
open on the hover event, close on the leave event, no fade — and the
collapse is declared, not hidden.
*/
struct DwellTiming
{
    DwellState.Config dwell;  ///
    Timeline.Config reveal;   ///
    bool collapsed;           /// the delays were zeroed: there is no clock to run them

    /// The timing for a target with or without a frame clock.
    static DwellTiming on(bool frameClock, DwellState.Config dwell, Timeline.Config reveal)
        @safe pure nothrow @nogc
    {
        if (frameClock)
            return DwellTiming(dwell, reveal, false);
        reveal.fadeInMs = 0;
        reveal.fadeOutMs = 0;
        return DwellTiming(DwellState.Config(0, 0), reveal, true);
    }
}

/// The warm-up is an armed, absolute deadline (`TRG6`, `TRG9`, `TRG10`):
/// asserted as a value, with time a parameter, so nothing has to wait.
@("ui.state.dwell.warmupIsAnArmedDeadline")
@safe pure nothrow @nogc
unittest
{
    const cfg = DwellState.Config(warmupMs: 500, cooldownMs: 300);
    auto d = DwellState.init.hovered(7, 1000, cfg);
    assert(d.phase == DwellState.Phase.warming && !d.visible, "warming is absent, not faded in");
    assert(d.deadline(cfg) == 1500 && d.wakeAfter(1000, cfg) == 500, "the host is asked to wake then");

    // Resting on the same anchor does not re-arm it: the deadline is absolute.
    d = d.hovered(7, 1400, cfg);
    assert(d.deadline(cfg) == 1500);
    assert(d.ticked(1499, cfg).phase == DwellState.Phase.warming);
    d = d.ticked(1500, cfg);
    assert(d.phase == DwellState.Phase.open && d.visible);

    // Leaving arms the cool-down; coming back before it fires cancels it.
    d = d.hovered(0, 2000, cfg);
    assert(d.phase == DwellState.Phase.cooling && d.visible && d.deadline(cfg) == 2300);
    assert(d.hovered(7, 2100, cfg).phase == DwellState.Phase.open);
    assert(d.ticked(2300, cfg).phase == DwellState.Phase.idle);

    // The rest gate is hit-id stability: another anchor re-arms from now.
    auto w = DwellState.init.hovered(7, 0, cfg).hovered(8, 200, cfg);
    assert(w.hit == 8 && w.deadline(cfg) == 700);
    // Leaving while warming cancels with nothing shown: no fade-out to play.
    assert(w.hovered(0, 300, cfg) == DwellState.init);

    // From one open anchor straight onto another, the pointer then still:
    // the new one is open, with no event left to deliver.
    auto o = DwellState.init.hovered(7, 0, cfg).ticked(500, cfg).hovered(8, 900, cfg);
    assert(o.phase == DwellState.Phase.open && o.hit == 8);
    assert(o.ticked(5000, cfg) == o, "nothing armed takes it away");
}

/// Zero disables a phase; it never arms a zero-length timer (`TRG8`).
@("ui.state.dwell.zeroDisables")
@safe pure nothrow @nogc
unittest
{
    const instant = DwellState.Config(warmupMs: 0, cooldownMs: 0);
    auto d = DwellState.init.hovered(3, 50, instant);
    assert(d.phase == DwellState.Phase.open && d.deadline(instant) == long.max);
    assert(d.hovered(0, 60, instant) == DwellState.init, "closes on the leave event itself");
}

/// The cross-instance cool-down is two integers (`TRG7`): a neighbour that
/// closed a moment ago lets the next one skip its warm-up.
@("ui.state.dwell.arbiterSkipsWarmup")
@safe pure nothrow @nogc
unittest
{
    const cfg = DwellState.Config(warmupMs: 500, cooldownMs: 0);
    WarmupArbiter arb;
    assert(!arb.skips(0), "nothing has closed yet");
    arb = arb.closed(1000);
    assert(arb.skips(1200) && !arb.skips(1300));
    assert(DwellState.init.hovered(4, 1200, cfg, arb.skips(1200)).phase == DwellState.Phase.open);
    assert(!WarmupArbiter(1000, 0).skips(1001), "a zero window is no skip (`TRG8`)");
    static assert(WarmupArbiter.sizeof == long.sizeof + long.sizeof, "two integers, no more");
}

/// Without a frame clock every timed behaviour collapses to its event, and
/// says so (`TRG6`): the terminal opens on the hover event and closes on the
/// leave event, with no fade.
@("ui.state.dwell.terminalCollapsesTiming")
@safe pure nothrow @nogc
unittest
{
    const dwell = DwellState.Config(warmupMs: 500, cooldownMs: 300);
    const reveal = Timeline.Config(fadeInMs: 150, fadeOutMs: 150, holdUntilDismissed: true);
    const gui = DwellTiming.on(true, dwell, reveal);
    assert(!gui.collapsed && gui.dwell == dwell && gui.reveal == reveal);
    const tui = DwellTiming.on(false, dwell, reveal);
    assert(tui.collapsed, "declared, not silent");
    assert(tui.dwell.warmupMs == 0 && tui.dwell.cooldownMs == 0);
    assert(tui.reveal.fadeInMs == 0 && tui.reveal.fadeOutMs == 0 && tui.reveal.holdUntilDismissed);
    const d = DwellState.init.hovered(9, 0, tui.dwell);
    assert(d.visible && d.deadline(tui.dwell) == long.max, "nothing armed: nothing to wake for");
}

/// A modal overlay cuts both hit lists (`MDL1`, `MDL2`): beneath it nothing
/// takes the pointer or a click, and the cut is gone with the overlay.
@("ui.state.hoverTargets.modalCutsBelow")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    WidgetTree treeWith(bool modal, bool closing = false)
    {
        auto b = Builder();
        const pop = b.add(Widget(kind: WidgetKind.popup, hitId: 9, key: 90,
            overlay: OverlaySpec(modal: modal, closing: closing),
            children: [b.add(Widget(kind: WidgetKind.text, text: "dialog"))]));
        const under = b.add(Widget(kind: WidgetKind.text, text: "under the dialog",
            hitId: 1, key: 10));
        const anchor = b.add(Widget(kind: WidgetKind.row, children: [
            b.add(Widget(kind: WidgetKind.text, text: "a")), pop]));
        return b.finish(b.add(Widget(kind: WidgetKind.column, children: [anchor, under,
            b.add(Widget(kind: WidgetKind.text, text: "below")),
            b.add(Widget(kind: WidgetKind.text, text: "below"))])));
    }

    // The base text sits on row 1, beside the overlay (which covers x 0..5).
    enum x = 10, y = 1;
    auto plain = treeWith(false);
    auto plainFrames = layout(plain);
    assert(hitAt(hoverTargets(plain, plainFrames), x, y) == 1);
    assert(keyAt(keyTargets(plain, plainFrames), Point(x, y)) == 10);

    auto modal = treeWith(true);
    auto modalFrames = layout(modal);
    const targets = hoverTargets(modal, modalFrames);
    assert(hitAt(targets, x, y) == 0, "beneath a modal overlay nothing is hot");
    assert(keyAt(keyTargets(modal, modalFrames), Point(x, y)) == 0);
    HoverState h;
    h.update(PointerEvent(action: PointerAction.move, pos: Point(x, y)),
        hoverTargets(plain, plainFrames));
    assert(h.hot == 1, "without the modal the same point is hot");
    h.update(PointerEvent(action: PointerAction.move, pos: Point(x, y)), targets);
    assert(h.hot == 0, "HoverState honours the cut too");
    assert(hitAt(targets, 1, 1) == 9 || hitAt(targets, 1, 2) == 9, "the overlay itself is hit");

    auto leaving = treeWith(true, closing: true);
    assert(hitAt(hoverTargets(leaving, layout(leaving)), x, y) == 1, "a closing one cuts nothing");
}

@("ui.state.timeline.timedFlash")
@safe pure nothrow @nogc
unittest
{
    // The GUI copy ✔: no fades, 1200 ms hold.
    const cfg = Timeline.Config();
    auto t = Timeline.triggered(cfg);
    assert(t.visible && t.phase == Timeline.Phase.hold && t.alphaPercent(cfg) == 100);
    t = t.stepped(1000, cfg);
    assert(t.visible);
    t = t.stepped(300, cfg); // 1300 ms total > 1200 hold, no fadeOut → idle
    assert(!t.visible && t.alphaPercent(cfg) == 0);
}

@("ui.state.timeline.eventScopedCollapse")
@safe pure nothrow @nogc
unittest
{
    // The TUI copy ✔: event-driven, no frame clock — hold until dismissed.
    const cfg = Timeline.Config(holdUntilDismissed: true);
    auto t = Timeline.triggered(cfg);
    t = t.stepped(1_000_000, cfg); // however long: still held
    assert(t.visible);
    t = t.dismissed(cfg); // the next event ends it
    assert(!t.visible);
}

@("ui.state.timeline.fadePhases")
@safe pure nothrow @nogc
unittest
{
    const cfg = Timeline.Config(fadeInMs: 100, holdMs: 200, fadeOutMs: 100);
    auto t = Timeline.triggered(cfg);
    assert(t.phase == Timeline.Phase.fadeIn && t.alphaPercent(cfg) == 0);
    t = t.stepped(50, cfg);
    assert(t.alphaPercent(cfg) == 50);
    t = t.stepped(100, cfg); // 50 ms into hold — carry crosses the boundary
    assert(t.phase == Timeline.Phase.hold && t.alphaPercent(cfg) == 100);
    t = t.stepped(200, cfg); // 50 ms into fadeOut
    assert(t.phase == Timeline.Phase.fadeOut && t.alphaPercent(cfg) == 50);
    t = t.stepped(60, cfg);
    assert(t.phase == Timeline.Phase.idle);
}

// ── Focus (STM7) ─────────────────────────────────────────────────────────────

/**
Keyboard focus as a value (`STM7`): which element (by hit identity) holds
focus, with traversal defined $(B once) over the caller-supplied order — the
same identity space as $(LREF hoverTargets), so a view's focus order is its
paint order unless it says otherwise. `0` means "nothing focused" (the same
"not addressable" convention as `hitId`).
*/
struct FocusState
{
    size_t focused;

@safe pure nothrow @nogc:

    /// `true` iff `id` (non-zero) holds focus.
    bool isFocused(size_t id) const
        => id != 0 && id == focused;

    /// Focus moved forward / backward through `order` (wrapping; focuses the
    /// first/last element when nothing is focused; empty order clears).
    FocusState next(scope const size_t[] order) const
        => moved(order, 1);
    /// ditto
    FocusState previous(scope const size_t[] order) const
        => moved(order, -1);

    /// Focus cleared.
    static FocusState cleared() => FocusState(0);

    private FocusState moved(scope const size_t[] order, int step) const
    {
        if (order.length == 0)
            return FocusState(0);
        ptrdiff_t at = -1;
        foreach (i, id; order)
            if (id == focused)
            {
                at = i;
                break;
            }
        const n = cast(ptrdiff_t) order.length;
        if (at < 0)
            return FocusState(order[step > 0 ? 0 : n - 1]);
        return FocusState(order[((at + step) % n + n) % n]);
    }
}

@("ui.state.focus.deterministicTraversal")
@safe pure nothrow @nogc
unittest
{
    static immutable size_t[] order = [7, 3, 9];
    auto f = FocusState.cleared;
    assert(!f.isFocused(7));
    f = f.next(order);
    assert(f.isFocused(7)); // nothing focused → first
    f = f.next(order);
    assert(f.isFocused(3));
    f = f.previous(order);
    assert(f.isFocused(7));
    f = f.previous(order); // wraps to the end
    assert(f.isFocused(9));
    assert(!FocusState.cleared.next(null).isFocused(7)); // empty order clears
}

// ── Press / activation (STM10) ───────────────────────────────────────────────

/**
A press in flight over an addressable target (`STM10`, `IXB9`): the
press-arms / release-activates contract every button, toolbar segment and
menu item shares.

A press $(B arms) a target; a release $(B over the same target) activates it;
a release anywhere else cancels. That third case is the whole reason this is a
machine rather than a boolean — "pressed here, released elsewhere" must not
fire, and it is the case an ad-hoc `if (clicked && inRect)` always forgets.

Ids are $(REF HoverTarget, sparkles,ui,state) hit ids, so the armed target is
addressed by the same identity the layout pass hands the hit test — a segment
cannot be armed by one geometry and activated by another. `0` means "nothing",
matching `hitId`'s own convention.

$(LREF activated) is $(B transient): set by the release that fired it, cleared
by the next press. A host reads it once per event and switches on it.
*/
struct PressState
{
    size_t armed;     /// the hit id holding the press (0 = nothing armed)
    size_t activated; /// the hit id the last release fired (0 = none)

@safe pure nothrow @nogc:

    /// A press landed on `hitId` (0 = pressed on nothing, which disarms).
    /// Any pending activation is consumed here, so it is visible for exactly
    /// the span between a release and the next press.
    PressState pressed(size_t hitId) const
        => PressState(hitId, 0);

    /**
    A release landed on `hitId`. Activates iff it matches the armed target —
    press and release on the same thing — and disarms either way.

    Feeding a release with no press in flight is a no-op rather than an error,
    so a host can route every release unconditionally.
    */
    PressState released(size_t hitId) const
        => PressState(0, (armed != 0 && hitId == armed) ? armed : 0);

    /// The press was taken away (the pointer left, a gesture was reclassified,
    /// a modal opened): disarm without activating.
    PressState cancelled() const
        => PressState(0, 0);

    /// `true` iff `id` is armed — the cue to paint a segment pressed.
    bool isArmed(size_t id) const
        => id != 0 && id == armed;
}

@("ui.state.press.armActivateCancel")
@safe pure nothrow @nogc
unittest
{
    const idle = PressState.init;
    assert(idle.armed == 0 && idle.activated == 0);

    // Press arms; nothing has fired yet.
    const down = idle.pressed(3);
    assert(down.isArmed(3) && !down.isArmed(4) && down.activated == 0);

    // Release over the SAME target activates and disarms.
    const fired = down.released(3);
    assert(fired.activated == 3 && fired.armed == 0);

    // Release ELSEWHERE cancels — the case an ad-hoc hit test forgets.
    assert(down.released(4).activated == 0);
    assert(down.released(0).activated == 0);

    // An explicit cancel never fires.
    assert(down.cancelled().activated == 0 && down.cancelled().armed == 0);

    // A release with no press in flight is a no-op, so hosts can route every
    // release unconditionally.
    assert(idle.released(3).activated == 0);

    // `activated` is transient: the next press consumes it.
    assert(fired.pressed(5).activated == 0);

    // Nothing is never armed, so a press on empty space cannot activate.
    assert(!idle.pressed(0).isArmed(0));
    assert(idle.pressed(0).released(0).activated == 0);
}

// ── Pointer capture (STM11) ──────────────────────────────────────────────────

/**
Which affordance owns the pointer for the duration of a drag (`STM11`,
`IXB3`, closing `IXR6`).

The rule is $(B press owns the drag): whatever the press landed on keeps every
subsequent motion and the release, wherever the pointer strays — a scrollbar
thumb dragged off its track, a divider dragged past a pane edge, a selection
extended out of the window. Without it a drag silently changes owner mid-gesture
whenever the pointer crosses another affordance.

The two hosts had two different answers. The TUI recorded a press and a single
"was it on the tree" bit; the GUI wrote an $(B allow-list) of negations —
`!split.dragging && !sb.isDragging && !treeSb.dragging && …` — that every new
affordance had to be added to, in every other affordance's condition. The
Android toolbar became the fourth owner of one screen row and the list did not
grow with it, which is `IXR27`'s overlap defect seen from the other side.

$(LREF available) is the whole interface an affordance needs: $(I may I act on
this press?) — true when the pointer is free or already mine. A new affordance
takes an id and participates; nothing else changes, which is exactly what an
allow-list cannot offer.

Ids are the caller's — hit ids, or any stable non-zero token per affordance.
`0` means "nobody", matching `hitId`'s convention.
*/
struct CaptureState
{
    size_t owner; /// the affordance holding the pointer (0 = free)

@safe pure nothrow @nogc:

    /**
    A press landed on `id`, which now owns the pointer until release.

    Capture does $(B not) transfer: a press while another affordance holds the
    pointer is ignored, because a press cannot occur without an intervening
    release in a well-formed stream, and honouring one would reintroduce the
    mid-drag owner change this exists to prevent.
    */
    CaptureState capturedBy(size_t id) const
        => owner == 0 ? CaptureState(id) : this;

    /// The pointer was released: ownership ends.
    CaptureState released() const
        => CaptureState(0);

    /// `true` iff nobody holds the pointer.
    bool isFree() const => owner == 0;

    /// `true` iff `id` holds the pointer.
    bool ownedBy(size_t id) const => id != 0 && owner == id;

    /**
    $(I May `id` act on this pointer?) — free, or already its own.

    This replaces the negation chain: an affordance asks about itself instead
    of enumerating everything that might be dragging.
    */
    bool available(size_t id) const => isFree || ownedBy(id);
}

@("ui.state.capture.pressOwnsTheDrag")
@safe pure nothrow @nogc
unittest
{
    enum divider = 1, scrollbar = 2, selection = 3;

    // Free: every affordance may act.
    const free = CaptureState.init;
    assert(free.isFree);
    assert(free.available(divider) && free.available(scrollbar));

    // A press captures. The owner may act; nobody else may — this is the one
    // assertion the GUI's allow-list was hand-maintaining.
    const held = free.capturedBy(divider);
    assert(held.ownedBy(divider) && held.available(divider));
    assert(!held.available(scrollbar) && !held.available(selection));

    // Capture does not transfer mid-drag: a stray press cannot steal the
    // pointer from the affordance that owns it.
    assert(held.capturedBy(scrollbar).ownedBy(divider));

    // Release frees it for anyone.
    const done = held.released();
    assert(done.isFree && done.available(scrollbar));

    // `0` owns nothing and is never available as an owner, so an affordance
    // that forgot to take an id cannot accidentally capture.
    assert(!held.ownedBy(0));
    assert(free.capturedBy(0).isFree);

    // A NEW affordance needs no edit anywhere else: it is available exactly
    // when the pointer is free, purely by asking.
    enum newlyAdded = 99;
    assert(free.available(newlyAdded));
    assert(!held.available(newlyAdded));
}

// ── Pane splitter (STM8) ─────────────────────────────────────────────────────

/**
A draggable divider between two panes as a value (`STM8`): the leading
pane's size plus the drag in progress, advanced by transformations that
clamp against the host's `[minSize, maxSize]` — the workspace's
tree/document split, or any two-pane layout. Units are the caller's (cells
or pixels); the machine only does arithmetic on them, so both a cell grid
and a pixel canvas run the same drag.
*/
struct SplitState
{
    int size;      /// the leading pane's current size
    bool dragging;
    private int grabPos;  // pointer position at grab
    private int grabSize; // pane size at grab

@safe pure nothrow @nogc:

    /// Grabs the divider at pointer position `pos`.
    SplitState started(int pos) const
        => SplitState(size, true, pos, size);

    /// Dragged to pointer position `pos`: the pane resizes by the pointer's
    /// delta since the grab, clamped to `[minSize, maxSize]`. A no-op
    /// unless dragging — hosts can feed every motion event unconditionally.
    SplitState draggedTo(int pos, int minSize, int maxSize) const
    {
        if (!dragging)
            return this;
        auto s = grabSize + (pos - grabPos);
        if (s < minSize)
            s = minSize;
        if (s > maxSize)
            s = maxSize;
        return SplitState(s, true, grabPos, grabSize);
    }

    /// Released: the size stays, the drag ends.
    SplitState released() const => SplitState(size);

    /// Clamped into `[minSize, maxSize]` — e.g. after a window resize
    /// shrinks the space the pane may occupy.
    SplitState clamped(int minSize, int maxSize) const
    {
        auto s = size < minSize ? minSize : (size > maxSize ? maxSize : size);
        return SplitState(s, dragging, grabPos, grabSize);
    }
}

@("ui.state.split.dragClampAndRelease")
@safe pure nothrow @nogc
unittest
{
    // Grab at 32, drag right by 8, left past the minimum, release.
    auto sp = SplitState(32).started(32);
    assert(sp.dragging && sp.size == 32);
    sp = sp.draggedTo(40, 12, 60);
    assert(sp.size == 40);
    sp = sp.draggedTo(0, 12, 60);
    assert(sp.size == 12);          // clamped at the minimum
    sp = sp.draggedTo(100, 12, 60);
    assert(sp.size == 60);          // clamped at the maximum
    sp = sp.released();
    assert(!sp.dragging && sp.size == 60);

    // Not dragging ⇒ motion is a no-op; clamped() still applies bounds.
    assert(sp.draggedTo(5, 12, 60).size == 60);
    assert(sp.clamped(12, 40).size == 40);

    // The delta is grab-relative, so a grab away from the divider's exact
    // column drags without a jump.
    auto off = SplitState(32).started(33).draggedTo(41, 12, 60);
    assert(off.size == 40);
}

// ── Element state (WGT5) ─────────────────────────────────────────────────────

/**
Per-element state addressed by `Widget.key` (`WGT5`): scroll offsets, focus
and animation phase survive a view rebuild because $(B identity) — not
equality — decides which element is "the same one" across frames. Element
state lives here, never in the widget value, which is what keeps widget
equality total (and conflating the two is the classic reconciliation bug).

One store per state type; a view steps the state it `require`s and writes the
derived values (e.g. `ScrollState.offset` → `Widget.childOffset`) back into
the tree it builds. After a rebuild, $(LREF ElementStore.retain) sweeps state
whose element no longer exists.
*/
struct ElementStore(S)
{
    private size_t[] keys;
    private S[] states;

@safe:

    /// The state for `key`, created as `initial` on first sight. Returns a
    /// reference so the caller steps it in place.
    ref S require(size_t key, S initial = S.init) return
    {
        foreach (i, k; keys)
            if (k == key)
                return states[i];
        keys ~= key;
        states ~= initial;
        return states[$ - 1];
    }

    /// The state for `key`, or `null` when the element has none yet.
    inout(S)* find(size_t key) inout return
    {
        foreach (i, k; keys)
            if (k == key)
                return &states[i];
        return null;
    }

    /// Drops state whose key is not in `live` — call after a rebuild with the
    /// new tree's keys so vanished elements don't leak state (or resurrect it).
    void retain(scope const size_t[] live)
    {
        size_t kept;
        foreach (i, k; keys)
        {
            bool found;
            foreach (l; live)
                if (l == k)
                {
                    found = true;
                    break;
                }
            if (found)
            {
                keys[kept] = keys[i];
                states[kept] = states[i];
                kept++;
            }
        }
        keys = keys[0 .. kept];
        states = states[0 .. kept];
    }

    /// Number of live elements.
    size_t length() const pure nothrow @nogc => keys.length;
}

/// The keys present in `tree`, in arena order — `ElementStore.retain`'s input.
size_t[] elementKeys(in WidgetTree tree) pure nothrow
{
    size_t[] keys;
    foreach (ref node; tree.nodes)
        if (node.key != 0)
            keys ~= node.key;
    return keys;
}

@("ui.state.elementStore.identityCarriesStateAcrossRebuilds")
@safe unittest
{
    ElementStore!ScrollState store;

    // Frame 1: a scroll view keyed 42 scrolls down.
    store.require(42) = store.require(42).scrolledBy(7, 100, 10);
    assert(store.require(42).offset == 7);

    // Frame 2 (a rebuild): the same key finds the same state.
    assert(store.find(42) !is null && store.find(42).offset == 7);
    assert(store.find(99) is null);

    // The element vanishes from the tree: retain sweeps its state, so a later
    // element reusing the key starts fresh instead of resurrecting it.
    store.require(99);
    store.retain([99]);
    assert(store.length == 1 && store.find(42) is null);
    assert(store.require(42).offset == 0);
}

@("ui.state.elementKeys.collectsKeyedNodes")
@safe unittest
{
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    Widget viewport = Widget(kind: WidgetKind.column, key: 42, clipY: true);
    const v = b.add(viewport);
    const t = b.add(Widget(kind: WidgetKind.text, text: "anonymous"));
    const root = b.container(WidgetKind.column, [v, t]);
    auto tree = b.finish(root);

    assert(elementKeys(tree) == [42]); // key 0 nodes are anonymous
}

@("ui.state.documentRows.aViewportsHiddenLinesBelongToNoRow")
@system unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;

    // A paragraph, a two-row viewport scrolled one line into four, a
    // paragraph: the viewport's hidden lines lie over the paragraphs' rows
    // in layout, and must not be credited to them.
    auto b = Builder();
    uint line(string s, size_t at)
        => b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan(s, srcStart: at,
            srcEnd: at + 1)]));
    const a = line("a", 0);
    uint[] lines;
    foreach (i; 0 .. 4)
        lines ~= line("x", 10 + i);
    const port = b.add(Widget(kind: WidgetKind.column, children: lines, clipY: true,
        height: SizeSpec.fixed(2), childOffset: Point(0, 1)));
    const z = line("b", 20);
    auto tree = b.finish(b.container(WidgetKind.column, [a, port, z]));
    const rows = documentRows(tree, layout(tree));
    assert(rows.length == 4);
    assert(rows[0].srcStart == 0, "the line scrolled above is not the paragraph's");
    assert(rows[1].srcStart == 11 && rows[2].srcStart == 12, "the two it shows");
    assert(rows[3].srcStart == 20, "nor the line below it the next paragraph's");
}

@("ui.state.documentRows.sourceTextExcludesChrome")
@safe unittest
{
    import sparkles.ui.components.gutter : cellOf, GutterChannel, withGutter;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, TextSpan, Widget, WidgetKind;

    // A code row behind a two-channel gutter. `text` is what the row renders;
    // `sourceText` is what a search should look through — otherwise searching
    // for `5` in this document matches the coverage count, and a blame channel
    // would put hashes and author names in the haystack.
    auto nums = [cellOf("12", 2)];
    auto covs = [cellOf("5", 3)];
    const chans = [
        GutterChannel(id: "line", width: 2, cells: nums),
        GutterChannel(id: "cov", width: 3, cells: covs),
    ];

    auto b = Builder();
    TextSpan[] spans = [TextSpan("return a + b;", srcStart: 40, srcEnd: 53)];
    const code = b.add(Widget(kind: WidgetKind.rich, spans: spans));
    auto tree = b.finish(withGutter(b, chans, 0, code));
    auto frames = layout(tree, Constraints(maxW: 40));

    const rows = documentRows(tree, frames);
    assert(rows.length == 1);
    assert(rows[0].sourceText == "return a + b;", "content only");
    assert(rows[0].text.length > rows[0].sourceText.length, "chrome renders too");
    assert(rows[0].srcStart == 40 && rows[0].srcEnd == 53,
        "the chrome never widens the row's source range");
}
