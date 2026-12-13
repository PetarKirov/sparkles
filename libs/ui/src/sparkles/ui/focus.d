/**
Keyboard focus and routing values (`FOC`) — the pieces of the input-routing
chain that applications kept hand-rolling as booleans and statement order.

The routing doctrine, extending `DCK13` from pointers to keys: a key is
offered to, in order,

$(OL
    $(LI an active $(B grab) ($(LREF KeyGrab)) — an exclusive consumer such
    as an embedded terminal, with declared release chords and a pass-through
    allowlist;)
    $(LI the $(B modal / focused scopes), which are not a separate mechanism
    at all — a modal surface is a context in which the app's `reachable`
    hook answers `false` for everything below it, and the focused scope is
    a $(LREF ScopeFocus) value that same hook reads;)
    $(LI the $(B keymap) ($(MREF sparkles,ui,keymap), stepped through
    $(MREF sparkles,ui,lantern) when prefixes exist);)
    $(LI the application's $(B fallback) — whatever an `unbound` key means
    to the pane that owns it (typing into a prompt, forwarding to an
    embedded view).)
)

Everything here is a Regular value, `@safe pure nothrow @nogc`, testable
without a backend — the `STM` discipline.

$(B Edge-aware element traversal) (`MDL5`): `FocusState.next`/`previous`
always wrap, and cannot express "the edge was reached, leave this order" —
which nested focus orders (an overlay spliced into its trigger's order, a
pane handing focus back to its container) need. $(LREF move) is the additive
answer: the same traversal, reporting the crossing instead of performing it.
*/
module sparkles.ui.focus;

import sparkles.input.events : Key, KeyEvent;

import sparkles.ui.keymap : Chord, matches;
import sparkles.input.capability : InputCapabilities;
import sparkles.ui.overlay.arena : eachOverlay, floats, OverlayFocus;
import sparkles.ui.state : FocusState;
import sparkles.ui.geometry : Rect;
import sparkles.ui.layout : clipsX, clipsY, unclipped;
import std.math : ceil, floor;
import sparkles.ui.widget : Visibility, WidgetKind, WidgetTree;
import sparkles.base.text.wrap_plan : ProvenanceKind;
import sparkles.ui.wrap : spanPaintAdvance;

// ---------------------------------------------------------------------------
// Edge-aware traversal over an element order (MDL5).
// ---------------------------------------------------------------------------

/// The result of an edge-aware traversal: the state to adopt when the move
/// stays inside the order, and whether it tried to cross the edge instead.
struct FocusMove
{
    FocusState state;
    /// The move ran off the order's edge. `state` is unchanged from the
    /// input — the caller decides what lies beyond (a parent order, a wrap,
    /// nothing).
    bool leftEdge;
}

/**
Moves focus through `order` $(B without wrapping) — the edge is reported, not
jumped. With nothing focused (or the focused id absent from `order`), a
forward move enters at the first element and a backward move at the last,
exactly as the wrapping traversal does.
*/
FocusMove move(in FocusState f, scope const size_t[] order, int step)
    @safe pure nothrow @nogc
{
    if (order.length == 0)
        return FocusMove(FocusState(0), leftEdge: true);
    ptrdiff_t at = -1;
    foreach (i, id; order)
        if (id == f.focused)
        {
            at = i;
            break;
        }
    const n = cast(ptrdiff_t) order.length;
    if (at < 0)
        return FocusMove(FocusState(order[step > 0 ? 0 : n - 1]));
    const to = at + step;
    if (to < 0 || to >= n)
        return FocusMove(FocusState(f.focused), leftEdge: true);
    return FocusMove(FocusState(order[to]));
}


// ---------------------------------------------------------------------------
// The focus order a tree implies, with its overlays spliced in (MDL4).
// ---------------------------------------------------------------------------

/**
The focus order of `tree` (`MDL4`): every visible `focusable` widget's
`hitId`, in tree order, with each open overlay that takes focus spliced in
immediately after its trigger — the nearest focusable widget it hangs from.
So an overlay can be appended last in the tree without breaking Tab: Tab from
the trigger enters it, and Tab off its last element leaves it for whatever
followed the trigger.

An overlay whose `OverlaySpec.focus` is `contain` (a dialog) is a scope of its
own: while the frontmost such overlay is open, the order is its elements
only, and Tab wraps inside it (`MDL3`). A modal overlay is one too, whatever
its focus: what it blocks takes no keys (`MDL1`), so Tab cannot land there.
*/
size_t[] focusTargets(F)(in WidgetTree tree, in F[] frames)
{
    if (!tree.nodes.length)
        return null;
    // Only the overlays the frame has open — the arena's walk, which drops
    // one whose anchor scrolled away and one past the cap — take focus, and
    // the frontmost containing one owns the whole order.
    auto open = new bool[](tree.nodes.length);
    uint scope_ = tree.root;
    eachOverlay!((uint idx, uint parent, bool closing) {
        open[idx] = !closing;
        if (!closing && (tree.nodes[idx].overlay.focus == OverlayFocus.contain
                || tree.nodes[idx].overlay.modal))
            scope_ = idx;
    })(tree, frames);
    auto order = orderUnder(tree, scope_, open);
    auto ids = new size_t[](order.length);
    foreach (i, idx; order)
        ids[i] = tree.nodes[idx].hitId;
    return ids;
}

// The focus order as node indices: what Tab visits, and the one place that
// decides it, for $(LREF focusTargets) and $(LREF revealSteps) alike.
private uint[] orderUnder(in WidgetTree tree, uint root, scope const bool[] open)
    @safe pure nothrow
{

    static struct Splice
    {
        ptrdiff_t after; // index in `order` of the trigger; -1 = before all
        uint overlay;
    }

    uint[] order;
    Splice[] splices;

    void walk(uint idx, ptrdiff_t trigger)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        if (node.focusable && node.hitId != 0)
        {
            order ~= idx;
            trigger = cast(ptrdiff_t) order.length - 1;
        }
        foreach (ci; node.children)
        {
            if (!floats(tree, ci))
                walk(ci, trigger);
            else if (open[ci] && tree.nodes[ci].overlay.focus == OverlayFocus.enter)
                splices ~= Splice(trigger, ci);
        }
    }

    walk(root, -1);
    // Insert from the back so earlier indices hold. A stable sort keeps the
    // overlays of one trigger in tree order; inserting them last-first at the
    // same index then leaves the first of them first.
    foreach (i; 1 .. splices.length) // insertion sort: stable, and a handful
        for (size_t j = i; j > 0 && splices[j - 1].after > splices[j].after; --j)
        {
            const t = splices[j - 1];
            splices[j - 1] = splices[j];
            splices[j] = t;
        }
    foreach_reverse (s; splices)
    {
        const at = cast(size_t)(s.after + 1);
        order = order[0 .. at] ~ orderUnder(tree, s.overlay, open) ~ order[at .. $];
    }
    return order;
}

/// No window for $(LREF revealSteps): only the tree's containers clip.
enum Rect noSurface = Rect(0, 0, -1, -1);

/// One viewport's move that brings a focused element into view: add
/// (`dx`, `dy`) to the `Widget.childOffset` of the node at index `node`.
/// `key` is that node's `Widget.key`, for a view whose viewports have keys
/// of their own; `node` tells apart viewports that share one.
struct RevealStep
{
    uint node; /// the viewport's index in the tree
    size_t key; /// its `Widget.key`
    int dx; /// cells to add to its `childOffset.x`
    int dy; /// ditto, `childOffset.y`
}

/**
What brings the element `hitId` into view (`MDL4`): one step per viewport
(`Widget.clipX`/`clipY`) between it and the root of its layer that must
scroll, innermost first. Empty when it is already in view, when no steps
bring it in, or when it is not in the tree.

$(LREF focusTargets) keeps an element scrolled out of its viewport in the
order, as the web and native toolkits do, so the keyboard reaches all of
it; the view applies these steps when focus moves, to bring focus into
sight wherever scrolling can. Each viewport steps toward what the containers
outside it show, aligning the near edge (or the leading edge of an element
larger than it), no further than its content reaches; passes repeat, each
viewport aiming given the steps the others took, until none moves. A
container that clips through its border alone cannot scroll but still
hides what lies past it. A viewport's reach is the content the tree
holds: the view clamps each step to the scroll range it knows, and a
long list that builds only the rows its box shows gets no step past them
(build the focused row's neighbours too, or scroll it yourself). Every
node but a line reaches at least its whole box, painted or not — a container, or a
label taller than its text, whose box may carry a background. Text also
reaches as far as its lines paint; plain text, whose advances need the
target's metrics, reaches across no further than its box, and each line
of it up to its last non-empty one counts down, fitted to the box or not.
A line reaches as a cell grid draws it: along its origin's row (a slanted
one too), or down its column when vertical, and not at all pointing back or
hidden; never its box, whatever the box carries (canvases fill and edge it
differently: put a box around the line to make that content). The
element shown is its frame: one laid
out with no area gets no step, whatever its text paints past it.

The search is a best effort, not an optimum, and bounded: its passes stop
at twice the number of viewports and one more, though another might show
more. Within that, each viewport aims at what
the ones outside it show now, so it shows as much of the element as whole
cells can (a sub-cell offset may leave a sliver clipped) through one
viewport, and through nested ones whenever no outer one must first step
away from it. Where one must (an inner viewport that can bring the
element only to the edge of what an outer one shows), the steps may show
part of the element, or none of it; focus then stays partly or wholly
out of sight, as before this existed. So does an element no scrolling can
show: one in a viewport whose padding leaves it no room.

Two reaches are also approximate. Plain text whose frame lies outside
what the other axis shows reaches nothing, even where a wrapped line
paints past that frame into view. And content a viewport scrolling the
other axis holds counts while any of that viewport's box shows, whether
or not its scroll range can bring that content in; the step then falls
to that inner viewport, and an outer one that could show the element
may get none.

`subCell` says the target paints a viewport's `childOffsetFrac` (its
`TargetCapabilities.subCellScroll`); a cell target shows whole cells, so
the fractions are ignored there, as its canvas ignores them.

`surface` is what the window shows, in the frames' cells: it hides what
lies past it as a clipping container would, and never scrolls; a window
that shows nothing gets no steps. Left out ($(LREF noSurface)), only the
tree's clipping containers hide anything, and a viewport the window cuts
off counts as wholly shown.
*/
RevealStep[] revealSteps(F)(in WidgetTree tree, in F[] frames, size_t hitId,
    bool subCell = false, in Rect surface = noSurface)
{
    if (!tree.nodes.length || hitId == 0)
        return null;
    // The element is the first in the order $(LREF focusTargets) gives
    // with this hit id, the one Tab reaches: from the frontmost dialog or
    // modal overlay when one is open, entering only the open overlays that
    // take focus (one whose anchor scrolled away is not painted).
    auto open = new bool[](tree.nodes.length);
    uint scope_ = tree.root;
    eachOverlay!((uint idx, uint parent, bool closing) {
        open[idx] = !closing;
        if (!closing && (tree.nodes[idx].overlay.focus == OverlayFocus.contain
                || tree.nodes[idx].overlay.modal))
            scope_ = idx;
    })(tree, frames);
    uint want = uint.max;
    foreach (idx; orderUnder(tree, scope_, open))
        if (tree.nodes[idx].hitId == hitId)
        {
            want = idx;
            break;
        }
    if (want == uint.max)
        return null;
    // The clipping containers above the target, outermost first. An overlay
    // escapes every clip it hangs under (`LYR1`), so entering one starts
    // afresh.
    uint[] chain, clippers;
    uint target = uint.max;
    bool find(uint idx)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return false;
        if (idx == want)
        {
            target = idx;
            clippers = chain.dup;
            return true;
        }
        const clips = clipsX(node) || clipsY(node);
        if (clips)
            chain ~= idx;
        foreach (ci; node.children)
        {
            if (floats(tree, ci))
            {
                if (!open[ci] || tree.nodes[ci].overlay.focus != OverlayFocus.enter)
                    continue;
                auto outer = chain;
                chain = null;
                const hit = find(ci);
                chain = outer;
                if (hit)
                    return true;
            }
            else if (find(ci))
                return true;
        }
        if (clips)
            chain = chain[0 .. $ - 1];
        return false;
    }
    // An overlay escapes every clip above it, so a search from one starts
    // with no clipping containers.
    if (!find(scope_))
        return null;
    // The window edge, outside everything: a container that never scrolls.
    enum uint windowEdge = uint.max;
    if (surface != noSurface)
    {
        if (surface.width <= 0 || surface.height <= 0)
            return null; // nothing shows, so nothing scrolls into view
        clippers = windowEdge ~ clippers;
    }

    // How far a span [lo, hi), as painted, moves in whole cells to show the
    // most of it in [vlo, vhi), within [dmin, dmax] (how far the viewport
    // can scroll). The candidates are not moving and the steps that bring
    // either edge to either side of the viewport's (a sub-cell scroll
    // leaves a whole-cell step short or over), each held to the limit. Among
    // those showing equally much, the one leaving the span nearest the
    // window when none of it shows; then a span longer than the viewport
    // keeps its leading edge nearest the viewport's, and any other moves
    // least. Not moving is always a
    // candidate, so revealing twice never moves it back.
    static int along(double lo, double hi, double vlo, double vhi, int dmin, int dmax) pure nothrow @nogc
    {
        static double shown(double a, double b, double va, double vb) pure nothrow @nogc
        {
            const s = (b < vb ? b : vb) - (a > va ? a : va);
            return s > 0 ? s : 0;
        }
        static double gap(double v) pure nothrow @nogc => v < 0 ? -v : v;
        // How far the span is from the window when none of it shows: a
        // viewport outside may close the rest.
        static double away(double a, double b, double va, double vb) pure nothrow @nogc
            => va - b > 0 ? va - b : a - vb > 0 ? a - vb : 0;
        const longer = hi - lo > vhi - vlo;
        const int[5] candidates = [0, cast(int) floor(lo - vlo), cast(int) ceil(lo - vlo),
            cast(int) floor(hi - vhi), cast(int) ceil(hi - vhi)];
        int best = 0;
        double bestShown = shown(lo, hi, vlo, vhi);
        double bestGap = longer ? gap(lo - vlo) : 0;
        double bestAway = away(lo, hi, vlo, vhi);
        foreach (want; candidates[1 .. $])
        {
            // A step past the limit is the limit: it shows what it can, or
            // comes as near as it can.
            const d = want < dmin ? dmin : want > dmax ? dmax : want;
            const s = shown(lo - d, hi - d, vlo, vhi);
            const a = away(lo - d, hi - d, vlo, vhi);
            const g = longer ? gap(lo - d - vlo) : gap(d);
            const better = s > bestShown + 1e-4 || (s > bestShown - 1e-4
                && (a < bestAway - 1e-4 || (a < bestAway + 1e-4 && g < bestGap - 1e-4)));
            if (better)
            {
                best = d;
                bestShown = s;
                bestAway = a;
                bestGap = g;
            }
        }
        return best;
    }

    // Per axis, in one coordinate system: everything as painted. A
    // clipping container's box moves by the scroll of every one outside it
    // (sub-cell and the steps taken so far); the target, by all of them.
    const n = clippers.length;
    auto frac = new double[2][](n);
    auto taken = new int[2][](n);
    auto box = new double[4][](n); // lo x, hi x, lo y, hi y, as laid out
    auto clips = new bool[2][](n), scrolls = new bool[2][](n);
    auto limit = new int[2][2][](n); // per axis: the least and most a viewport can step
    foreach (i, v; clippers)
    {
        if (v == windowEdge)
        {
            clips[i] = [true, true];
            frac[i] = [0, 0]; // a double array starts NaN
            box[i] = [surface.x, double(surface.x) + surface.width,
                surface.y, double(surface.y) + surface.height];
            continue;
        }
        const node = tree.nodes[v];
        clips[i] = [clipsX(node), clipsY(node)];
        scrolls[i] = [node.clipX, node.clipY];
        frac[i] = [subCell && clips[i][0] ? node.childOffsetFracX : 0,
            subCell && clips[i][1] ? node.childOffsetFracY : 0];
        // Its content box on the axes it clips, not cut by the finite
        // `unclipped` bounds: a viewport far down a long document still has
        // one. The axes it does not clip keep those bounds.
        const d = frames[v].rect.deflate(node.padding), u = unclipped();
        box[i] = [
            clips[i][0] ? double(d.x) : u.x, clips[i][0] ? double(d.x) + d.width : double(u.x) + u.width,
            clips[i][1] ? double(d.y) : u.y, clips[i][1] ? double(d.y) + d.height : double(u.y) + u.height,
        ];
        // How far it can scroll: as far as its content reaches past its
        // box, in whole cells. Content on an axis is every frame down to the
        // next container that clips that axis, whose content beyond is its
        // own to scroll; a collapsed subtree is no content, and a hidden one
        // only its own box (it keeps its place, and paints nothing). A rich
        // line laid out unwrapped reaches as far as its spans, past its box.
        foreach (axis; 0 .. 2)
        {
            double lo = double.max, hi = -double.max;
            // `olo .. ohi`: what the clips around a node leave showing on
            // the other axis, for good — a border's, or a clip with no room;
            // a viewport's own scrolls and narrows nothing.
            void reach(uint idx, double olo, double ohi)
            {
                foreach (ci; tree.nodes[idx].children)
                {
                    const child = tree.nodes[ci];
                    if (floats(tree, ci) || child.visibility == Visibility.collapsed)
                        continue;
                    const c = frames[ci].rect;
                    // Its box wholly outside that paints nowhere, but what it
                    // holds may paint past it (a line's stroke, an unwrapped
                    // line, a child of a container that does not clip), so
                    // only the box itself drops out.
                    bool boxShows = true;
                    {
                        const plo = axis ? double(c.x) : double(c.y);
                        const phi = plo + (axis ? c.width : c.height);
                        boxShows = !(phi > plo ? phi <= olo || plo >= ohi : plo < olo || plo >= ohi);
                    }
                    // As painted and hit-tested: each line from the content
                    // box, a continuation from its hanging indent, by the
                    // spans' committed advances. Only a visible one paints.
                    double right = boxShows ? c.x + c.width : -double.max;
                    double bottom = boxShows ? c.y + c.height : -double.max;
                    // Its leading edges, as far as what shows of it starts.
                    double left = boxShows ? c.x : double.max, topEdge = boxShows ? c.y : double.max;
                    // Plain text paints only where padding leaves it
                    // columns: with none, every line is fitted to nothing.
                    // Rich spans unwrapped under a viewport paint past it.
                    const shows = c.width - child.padding.left - child.padding.right > 0;
                    static if (__traits(hasMember, F, "paintSpanLines"))
                        if (child.visibility == Visibility.visible)
                            foreach (li, line; frames[ci].paintSpanLines)
                            {
                                // As the painter: formatting markers and spans
                                // the fit omitted take no cells, and a line
                                // left with nothing paints nothing.
                                const start = double(c.x) + child.padding.left + (li ? child.hangIndent : 0);
                                double end = start;
                                bool paints;
                                foreach (ref const s; line)
                                    if (!s.formatting && s.projectionRelation != ProvenanceKind.omission)
                                    {
                                        end += spanPaintAdvance(s);
                                        paints = true;
                                    }
                                if (!paints)
                                    continue;
                                const below = double(c.y) + child.padding.top
                                    + (li + 1) * frames[ci].lineRows;
                                // A line the fixed clips hide on the other axis
                                // paints nowhere, however much of its box shows.
                                const llo = axis ? start : below - frames[ci].lineRows;
                                const lhi = axis ? end : below;
                                if (lhi <= olo || llo >= ohi)
                                    continue;
                                right = end > right ? end : right;
                                left = start < left ? start : left;
                                const rowTop = below - frames[ci].lineRows;
                                topEdge = rowTop < topEdge ? rowTop : topEdge;
                                bottom = below > bottom ? below : bottom;
                            }
                    // Plain text the same way down, one `lineRows` a line;
                    // across, its advances need the target's metrics, so
                    // its frame stands for it, and a line counts though a
                    // glyph too wide for the box paints none of it.
                    static if (__traits(hasMember, F, "lines"))
                        if (child.visibility == Visibility.visible && shows && boxShows)
                        {
                            // Trailing empty lines paint nothing.
                            size_t painted = frames[ci].lines.length;
                            while (painted && !frames[ci].lines[painted - 1].length)
                                --painted;
                            const below = double(c.y) + child.padding.top
                                + painted * frames[ci].lineRows;
                            if (painted)
                                bottom = below > bottom ? below : bottom;
                        }
                    // A line is its stroke, as a cell grid draws it, and never
                    // its box: a rule along its origin's row, from the
                    // origin's column to `lineTo.x` (half-open), unless it is
                    // vertical, down its origin's column to `lineTo.y`. A
                    // slanted one is a rule; one pointing back, or hidden,
                    // paints no stroke and reaches nowhere. What its box may
                    // carry (a fill, a border) differs by canvas, so it is
                    // not content: put a box around the line for that.
                    if (child.kind == WidgetKind.line)
                    {
                        const vertical = child.lineTo.x == 0 && child.lineTo.y != 0;
                        const run = vertical ? child.lineTo.y : child.lineTo.x;
                        if (run <= 0 || child.visibility != Visibility.visible)
                            continue;
                        // Its stroke must show on the other axis: a rule's one
                        // row, or its run across; a vertical one's column, or
                        // its run down.
                        const slo = axis ? double(c.x) : double(c.y);
                        const shi = slo + (axis ? (vertical ? 1 : run) : (vertical ? run : 1));
                        if (shi <= olo || slo >= ohi)
                            continue;
                        right = vertical ? double(c.x) + 1 : double(c.x) + run;
                        bottom = vertical ? double(c.y) + run : double(c.y) + 1;
                        left = c.x;
                        topEdge = c.y;
                    }
                    if (right > -double.max && bottom > -double.max)
                    {
                        const clo = axis ? topEdge : left, chi = axis ? bottom : right;
                        lo = lo < clo ? lo : clo;
                        hi = hi > chi ? hi : chi;
                    }
                    // Inside it, a clip on the other axis that cannot scroll
                    // (a border), or that leaves no room, narrows that window.
                    double nlo = olo, nhi = ohi;
                    const other = c.deflate(child.padding);
                    const olen = axis ? other.width : other.height;
                    const clipsOther = axis ? clipsX(child) : clipsY(child);
                    const ol = axis ? double(other.x) : double(other.y);
                    const oh = ol + (olen > 0 ? olen : 0);
                    if (clipsOther && (!(axis ? child.clipX : child.clipY) || olen <= 0))
                    {
                        nlo = ol > nlo ? ol : nlo;
                        nhi = oh < nhi ? oh : nhi;
                    }
                    // One that scrolls there shows its content only through
                    // its box: hidden, nothing in it shows; showing, its
                    // scroll can bring any of it in.
                    else if (clipsOther)
                    {
                        if ((oh < nhi ? oh : nhi) <= (ol > nlo ? ol : nlo))
                            nhi = nlo;
                        else
                        {
                            nlo = -double.max;
                            nhi = double.max;
                        }
                    }
                    // Into its content's coordinates: a sub-cell offset there
                    // shifts what shows by as much.
                    if (subCell && clipsOther)
                    {
                        const f = axis ? child.childOffsetFracX : child.childOffsetFracY;
                        nlo += f;
                        nhi += f;
                    }
                    if (child.visibility == Visibility.visible && nhi > nlo
                        && !(axis ? clipsY(child) : clipsX(child)))
                        reach(ci, nlo, nhi);
                }
            }
            // What of its content shows for good on the other axis: the
            // clips around it that cannot scroll there (a border, the window
            // edge) or leave no room, its own included, out to the first
            // that scrolls there, which can bring the rest in. In its
            // content's coordinates, sub-cell offsets included.
            const oa = 1 - axis;
            double vlo = -double.max, vhi = double.max;
            double inner = 0;
            foreach (o; 0 .. i + 1)
                inner += frac[o][oa];
            foreach_reverse (o; 0 .. i + 1)
            {
                const len = box[o][2 * oa + 1] - box[o][2 * oa];
                if (scrolls[o][oa] && len > 0)
                    break;
                if (!clips[o][oa])
                    continue;
                double outer = 0;
                foreach (p; 0 .. o)
                    outer += frac[p][oa];
                const plo = box[o][2 * oa] - outer + inner, phi = box[o][2 * oa + 1] - outer + inner;
                vlo = plo > vlo ? plo : vlo;
                vhi = phi < vhi ? phi : vhi;
            }
            if (vhi > vlo)
                reach(v, vlo, vhi);
            int least, most;
            if (lo <= hi)
            {
                // Outward, as far as the tree can tell: it may hold only
                // part of the content (a long list builds the rows near its
                // window), so the caller clamps a step to the scroll range
                // it knows.
                least = cast(int) floor(lo - frac[i][axis] - box[i][2 * axis]);
                most = cast(int) ceil(hi - frac[i][axis] - box[i][2 * axis + 1]);
            }
            limit[i][axis] = [least < 0 ? least : 0, most > 0 ? most : 0];
        }
    }
    const r = frames[target].rect;
    const double[4] laid = [r.x, r.x + r.width, r.y, r.y + r.height];

    // Where container `j`'s box, or the target (`j == n`), paints now.
    double shift(size_t j, size_t axis)
    {
        double s = 0;
        foreach (o; 0 .. j)
            s += frac[o][axis] + taken[o][axis];
        return s;
    }
    // The target's painted span on an axis, narrowed by the boxes of the
    // containers from `first` inward that clip it. Empty when they hide it.
    double[2] spanFrom(size_t first, size_t axis)
    {
        const s = shift(n, axis);
        double lo = laid[2 * axis] - s, hi = laid[2 * axis + 1] - s;
        foreach (j; first .. n)
            if (clips[j][axis])
            {
                const bs = shift(j, axis);
                lo = lo > box[j][2 * axis] - bs ? lo : box[j][2 * axis] - bs;
                hi = hi < box[j][2 * axis + 1] - bs ? hi : box[j][2 * axis + 1] - bs;
            }
        return [lo, hi];
    }
    // What the reader sees of viewport `i` on an axis: its box cut by the
    // clipping containers outside it, from the nearest out, for as long as
    // something still shows. When one hides the rest altogether, what
    // showed inside it: the viewports outside bring that in, and the clips
    // up to there still apply.
    double[2] window(size_t i, size_t axis)
    {
        const bs = shift(i, axis);
        double lo = box[i][2 * axis] - bs, hi = box[i][2 * axis + 1] - bs;
        foreach_reverse (o; 0 .. i)
        {
            if (!clips[o][axis])
                continue;
            const os = shift(o, axis);
            const nlo = lo > box[o][2 * axis] - os ? lo : box[o][2 * axis] - os;
            const nhi = hi < box[o][2 * axis + 1] - os ? hi : box[o][2 * axis + 1] - os;
            if (nhi <= nlo)
                break;
            lo = nlo;
            hi = nhi;
        }
        return [lo, hi];
    }

    // Each viewport, innermost first, steps toward its window, given what the
    // others have taken; the passes repeat until none moves, as an outer
    // viewport's step can open a window an inner one aims into.
    foreach (pass; 0 .. 2 * n + 1)
    {
        bool moved;
        foreach_reverse (i; 0 .. n)
            foreach (axis; 0 .. 2)
            {
                if (!scrolls[i][axis])
                    continue;
                const span = spanFrom(i + 1, axis);
                const win = window(i, axis);
                if (span[1] <= span[0] || win[1] <= win[0])
                    continue;
                const d = along(span[0], span[1], win[0], win[1],
                    limit[i][axis][0] - taken[i][axis], limit[i][axis][1] - taken[i][axis]);
                if (d != 0)
                {
                    taken[i][axis] += d;
                    moved = true;
                }
            }
        if (!moved)
            break;
    }

    // Steps that leave the target out of sight help nobody.
    foreach (axis; 0 .. 2)
    {
        const shown = spanFrom(0, axis);
        if (shown[1] <= shown[0])
            return null;
    }
    RevealStep[] steps;
    foreach_reverse (i; 0 .. n)
        if (clippers[i] != windowEdge && (taken[i][0] != 0 || taken[i][1] != 0))
            steps ~= RevealStep(clippers[i], tree.nodes[clippers[i]].key, taken[i][0], taken[i][1]);
    return steps;
}

/**
Where focus goes when an overlay closes (`MDL6`): back to `trigger`, but only
if focus is still inside the closing overlay (`inside` is its order, from
$(LREF focusTargets) of its subtree) or nowhere. If the application already
moved it elsewhere, the toolkit leaves it there.
*/
FocusState restoredFocus(in FocusState current, scope const size_t[] inside, size_t trigger)
    @safe pure nothrow @nogc
{
    if (current.focused == 0)
        return FocusState(trigger);
    foreach (id; inside)
        if (id == current.focused)
            return FocusState(trigger);
    return current;
}

/**
Whether an overlay opening now takes initial focus (`MDL7`). Never for a
touch-opened one: focusing a text field in it would raise the soft keyboard,
which takes the room the overlay was just placed in. `byPointer` says the
opening gesture was a pointer's, not a key's.
*/
bool takesInitialFocus(OverlayFocus policy, bool byPointer, in InputCapabilities caps)
    @safe pure nothrow @nogc
    => policy != OverlayFocus.none && !(byPointer && !caps.hover);
// ---------------------------------------------------------------------------
// Scope-level keyboard focus.
// ---------------------------------------------------------------------------

/**
Which of an application's keymap scopes owns the keyboard — the value the
context's `reachable` hook reads, replacing the per-app booleans
(`treeFocused`, a picker's pane enum, a gallery's `Region`) that all encode
the same idea.

The scope enum is the app's own ($(MREF sparkles,ui,keymap)'s `Binding`
parameter), so "focus selects the keymap" needs no translation layer: the
focused scope is reachable, its siblings are not, and the table does the
rest.
*/
struct ScopeFocus(Scope)
if (is(Scope == enum))
{
    Scope focused;

@safe pure nothrow @nogc:

    /// `true` iff `s` holds focus.
    bool isFocused(Scope s) const => s == focused;

    /**
    Focus cycled through `order` — the app's reachable panes, in the order a
    cycle key should visit them (wrapping; an absent current scope enters at
    the first/last element; an empty order leaves focus where it is).
    */
    ScopeFocus cycled(scope const Scope[] order, int step = 1) const
    {
        if (order.length == 0)
            return this;
        ptrdiff_t at = -1;
        foreach (i, s; order)
            if (s == focused)
            {
                at = i;
                break;
            }
        const n = cast(ptrdiff_t) order.length;
        if (at < 0)
            return ScopeFocus(order[step > 0 ? 0 : n - 1]);
        return ScopeFocus(order[((at + step) % n + n) % n]);
    }
}

// ---------------------------------------------------------------------------
// Exclusive keyboard capture.
// ---------------------------------------------------------------------------

/**
What an active grab's policy declares: how to get out, and what passes
through. Chords rather than raw comparisons, so the four terminal spellings
of one release chord are four table entries, not a hand-written predicate.
*/
struct GrabPolicy
{
    /// Chords that end the grab (the key is consumed by the release).
    const(Chord)[] release;
    /// Chords the grab lets through to the rest of the chain (scrollback
    /// paging while a terminal owns the keyboard).
    const(Chord)[] passthrough;
}

/// What $(LREF checkGrab) decided about one key.
enum GrabVerdict : ubyte
{
    none,        /// no grab is active — route normally
    forward,     /// the grab owns this key — deliver it to the owner
    released,    /// a release chord ended the grab; the key is spent
    passthrough, /// the grab is active but lets this key through the chain
}

/**
Exclusive keyboard capture as a value — the first rung of the routing chain.

`owner` is a caller-chosen non-zero id (the same convention as `hitId`), so a
host can tell $(I which) surface holds the grab and can drive focus-in/out
edges (an embedded terminal's DECSET 1004 reporting) off `active`
transitions.
*/
struct KeyGrab
{
    size_t owner;

@safe pure nothrow @nogc:

    /// Whether any surface holds the grab.
    bool active() const => owner != 0;

    /// Takes the grab for `id` (non-zero).
    void take(size_t id)
    in (id != 0, "a grab owner must be addressable")
    {
        owner = id;
    }

    /// Releases it.
    void release()
    {
        owner = 0;
    }
}

/**
Routes one key against the grab: release chords end it, pass-through chords
skip it, anything else is the owner's. A caller switches on the verdict
before consulting anything else — which is the whole routing rule the
statement order used to carry.
*/
GrabVerdict checkGrab(ref KeyGrab g, in KeyEvent k, in GrabPolicy p)
    @safe pure nothrow @nogc
{
    if (!g.active)
        return GrabVerdict.none;
    foreach (ref c; p.release)
        if (matches(c, k))
        {
            g.release();
            return GrabVerdict.released;
        }
    foreach (ref c; p.passthrough)
        if (matches(c, k))
            return GrabVerdict.passthrough;
    return GrabVerdict.forward;
}

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

@("ui.focus.moveReportsTheEdgeInsteadOfWrapping")
@safe pure nothrow @nogc
unittest
{
    static immutable size_t[] order = [7, 3, 9];

    // Entry mirrors the wrapping traversal: first forward, last backward.
    auto m = move(FocusState.cleared, order, 1);
    assert(m.state.isFocused(7) && !m.leftEdge);
    m = move(FocusState.cleared, order, -1);
    assert(m.state.isFocused(9) && !m.leftEdge);

    // Inside the order it moves; at the edge it reports and stays.
    m = move(FocusState(7), order, 1);
    assert(m.state.isFocused(3));
    m = move(FocusState(9), order, 1);
    assert(m.leftEdge && m.state.isFocused(9), "the edge is not a wrap");
    m = move(FocusState(7), order, -1);
    assert(m.leftEdge && m.state.isFocused(7));

    // An empty order has only edges.
    assert(move(FocusState(7), null, 1).leftEdge);
}

@("ui.focus.scopeFocusCyclesTheSuppliedOrder")
@safe pure nothrow @nogc
unittest
{
    enum P : ubyte
    {
        input,
        list,
        preview,
    }

    static immutable P[] order = [P.input, P.list, P.preview];
    auto f = ScopeFocus!P(P.input);
    assert(f.isFocused(P.input));
    f = f.cycled(order);
    assert(f.isFocused(P.list));
    f = f.cycled(order);
    f = f.cycled(order);
    assert(f.isFocused(P.input), "the cycle wraps");
    f = f.cycled(order, -1);
    assert(f.isFocused(P.preview), "…in both directions");
    assert(f.cycled(null).isFocused(P.preview), "an empty order is inert");
}

@("ui.focus.grabRoutesReleaseAndPassthroughByChord")
@safe pure nothrow @nogc
unittest
{
    import sparkles.input.events : Mods;
    import sparkles.ui.keymap : chord, ShiftReq;

    // The embedded-terminal shape: several spellings of one release chord,
    // and shifted paging passing through to the host.
    static immutable Chord[] release = [
        Chord(key: Key.char_, ch: ']', ctrl: true),
        Chord(key: Key.char_, ch: '`', ctrl: true),
    ];
    static immutable Chord[] pass = [
        chord(Key.pageUp, ShiftReq.yes),
        chord(Key.pageDown, ShiftReq.yes),
    ];
    const policy = GrabPolicy(release, pass);

    KeyGrab g;
    assert(checkGrab(g, KeyEvent(Key.char_, 'x'), policy) == GrabVerdict.none,
        "no grab, no routing");

    g.take(42);
    assert(g.active && g.owner == 42);
    assert(checkGrab(g, KeyEvent(Key.char_, 'x'), policy)
        == GrabVerdict.forward, "the grab owns ordinary keys");
    assert(checkGrab(g, KeyEvent(Key.pageUp, 0, Mods(shift: true)), policy)
        == GrabVerdict.passthrough, "…except the declared allowlist");
    assert(g.active, "a pass-through does not end the grab");
    assert(checkGrab(g, KeyEvent(Key.char_, ']', Mods(ctrl: true)), policy)
        == GrabVerdict.released);
    assert(!g.active, "a release chord ends it, consuming the key");
}

/// The V3 gate (`MDL4`, `MDL5`): a menu written last in the tree is spliced
/// into the focus order right after its trigger. Tab from the trigger enters
/// it, Tab off its last item leaves it for what followed the trigger, and
/// Shift-Tab walks back the same way.
@("ui.focus.focusTargets.overlaySplicedAfterItsTrigger")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    WidgetTree treeWith(OverlayFocus focus)
    {
        auto b = Builder();
        uint item(string t, size_t id)
            => b.add(Widget(kind: WidgetKind.text, text: t, hitId: id, focusable: true));
        const menu = b.add(Widget(kind: WidgetKind.popup, overlay: OverlaySpec(focus: focus),
            children: [b.add(Widget(kind: WidgetKind.column,
                children: [item("rename", 21), item("delete", 22)]))]));
        // The trigger holds the menu as its child; the menu paints last.
        const trigger = b.add(Widget(kind: WidgetKind.row, hitId: 2, focusable: true,
            children: [b.add(Widget(kind: WidgetKind.text, text: "actions")), menu]));
        return b.finish(b.add(Widget(kind: WidgetKind.column, children: [
            item("first", 1), trigger, item("after", 3),
            b.add(Widget(kind: WidgetKind.text, text: "not focusable", hitId: 4))])));
    }

    auto closed = treeWith(OverlayFocus.none);
    assert(focusTargets(closed, layout(closed)) == [1, 2, 3], "a non-focusing overlay adds nothing");

    auto open = treeWith(OverlayFocus.enter);
    const order = focusTargets(open, layout(open));
    assert(order == [1, 2, 21, 22, 3], "spliced right after its trigger");

    FocusState f = FocusState(2);
    f = move(f, order, +1).state;
    assert(f.focused == 21, "Tab from the trigger enters the menu");
    f = move(f, order, +1).state;
    f = move(f, order, +1).state;
    assert(f.focused == 3, "and Tab off its last item leaves it");
    f = move(f, order, -1).state;
    assert(f.focused == 22, "Shift-Tab goes back in");
    f = move(move(f, order, -1).state, order, -1).state;
    assert(f.focused == 2, "and back out to the trigger");
}

/// A containing overlay is the whole order while it is open (`MDL3`): Tab
/// wraps among its buttons and never reaches the page beneath.
/// Two menus on one trigger keep their tree order, even when a nested
/// trigger's menu comes between them in the walk; and a menu the frame does
/// not show, its anchor scrolled out of view, takes no focus (`MDL4`).
@("ui.focus.focusTargets.splicesKeepTreeOrderAndFollowTheFrame")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    uint item(string t, size_t id)
        => b.add(Widget(kind: WidgetKind.text, text: t, hitId: id, focusable: true));
    uint menu(string t, size_t id)
        => b.add(Widget(kind: WidgetKind.popup, overlay: OverlaySpec(focus: OverlayFocus.enter),
            children: [item(t, id)]));
    const inner = b.add(Widget(kind: WidgetKind.row, hitId: 2, focusable: true,
        children: [b.add(Widget(kind: WidgetKind.text, text: "inner")), menu("in", 20)]));
    const outer = b.add(Widget(kind: WidgetKind.row, hitId: 1, focusable: true,
        children: [inner, menu("first", 30), menu("second", 40)]));
    // A trigger scrolled out of a one-row viewport: its menu is hidden.
    const gone = b.add(Widget(kind: WidgetKind.row, hitId: 5, focusable: true,
        children: [b.add(Widget(kind: WidgetKind.text, text: "below")), menu("hidden", 50)]));
    const viewport = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1), clipY: true,
        children: [b.add(Widget(kind: WidgetKind.text, text: "visible row")), gone]));
    auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [outer, viewport])));
    assert(focusTargets(tree, layout(tree)) == [1, 30, 40, 2, 20, 5]);
}

/// Tab still reaches a control scrolled out of its viewport, and
/// $(LREF revealSteps) says how far the viewport must scroll to show it:
/// down to the last row, back up to the first, nothing for one in view,
/// and the inner viewport before the outer when they nest.
@("ui.focus.revealSteps.scrollsTheFocusedControlIntoView")
@safe unittest
{
    import sparkles.ui.geometry : Point, SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    WidgetTree treeAt(int offset)
    {
        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 6)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 10 + i,
                focusable: true));
        const body_ = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3),
            clipY: true, key: 7, childOffset: Point(0, offset), children: rows));
        return b.finish(b.add(Widget(kind: WidgetKind.column,
            children: [b.add(Widget(kind: WidgetKind.text, text: "title")), body_])));
    }

    auto top = treeAt(0);
    const frames = layout(top);
    assert(focusTargets(top, frames) == [10, 11, 12, 13, 14, 15], "all of it is reachable");
    assert(revealSteps(top, frames, 11).length == 0, "in view: nothing moves");
    const down = revealSteps(top, frames, 15);
    assert(down.length == 1 && down[0].key == 7 && down[0].dx == 0 && down[0].dy == 3,
        "the last row comes up to the bottom edge");

    auto scrolled = treeAt(3);
    const up = revealSteps(scrolled, layout(scrolled), 10);
    assert(up.length == 1 && up[0].dy == -3, "the first row comes back to the top");
    assert(revealSteps(top, frames, 99).length == 0, "not in the tree");
}

/// Nested viewports: the inner one scrolls first, and the outer one then
/// moves by what is still hidden.
@("ui.focus.revealSteps.innerViewportFirst")
@safe unittest
{
    import sparkles.ui.geometry : SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    uint[] rows;
    foreach (i; 0 .. 4)
        rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 20 + i, focusable: true));
    const inner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
        clipY: true, key: 2, children: rows));
    const outer = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
        key: 1, children: [b.add(Widget(kind: WidgetKind.text, text: "a")),
            b.add(Widget(kind: WidgetKind.text, text: "b")), inner]));
    auto tree = b.finish(outer);
    const steps = revealSteps(tree, layout(tree), 23);
    assert(steps.length == 2);
    assert(steps[0].key == 2 && steps[0].dy == 2, "the inner body brings row 3 to its bottom");
    assert(steps[1].key == 1 && steps[1].dy == 2, "then the outer one brings the body in");
}

/// The edges: a sub-cell scroll counts where the row is painted; an outer
/// viewport moves only for what the inner one shows; a viewport its padding
/// leaves no cell asks for nothing; and a popup the frame hides scrolls
/// nothing.
@("ui.focus.revealSteps.edges")
@safe unittest
{
    import sparkles.ui.geometry : Insets, SizeSpec;
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    {
        // Two viewports each scrolled three quarters of a row: the first
        // row paints a row and a half above the outer one's top.
        auto b = Builder();
        const row = b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 40, focusable: true));
        const inner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 2, childOffsetFracY: 0.75f, children: [row]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3),
            clipY: true, key: 1, childOffsetFracY: 0.75f, children: [inner])));
        const frames = layout(tree);
        const steps = revealSteps(tree, frames, 40, subCell: true);
        assert(steps.length == 2 && steps[0].key == 2 && steps[0].dy == -1
            && steps[1].key == 1 && steps[1].dy == -1, "both scroll back a row");
        assert(revealSteps(tree, frames, 40).length == 0,
            "a cell target paints no fraction: the row is in view there");
    }
    {
        // Outer rows [0, 2), inner [2, 3) scrolled a quarter row; the row
        // laid out at [2, 3) paints at [1.75, 2.75), three quarters shown
        // by the inner one. A whole-row inner step would show a quarter, so
        // it is not taken; the shown slice [2, 2.75) needs the outer one.
        auto b = Builder();
        const row = b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 41, focusable: true));
        const inner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1), clipY: true,
            key: 2, childOffsetFracY: 0.25f, children: [row]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, key: 1, children: [b.add(Widget(kind: WidgetKind.text, text: "a")),
                b.add(Widget(kind: WidgetKind.text, text: "b")), inner])));
        const steps = revealSteps(tree, layout(tree), 41, subCell: true);
        assert(steps.length == 1 && steps[0].key == 1 && steps[0].dy == 1,
            "the painted slice counts, and no step shows less of it");
    }
    {
        // A one-row viewport a quarter scrolled: its row, three quarters
        // shown, stays; a step either way would show less, and revealing
        // again asks for nothing, so it never alternates.
        auto b = Builder();
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 1, childOffsetFracY: 0.25f, children: [
                b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 43, focusable: true))])));
        assert(revealSteps(tree, layout(tree), 43, subCell: true).length == 0);
    }
    {
        // Three quarters scrolled, the third row paints at [1.25, 2.25)
        // under a one-row viewport: one row up shows three quarters of it,
        // two rows a quarter. The step is the one that shows the most.
        auto b = Builder();
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 1, childOffsetFracY: 0.75f, children: [
                b.add(Widget(kind: WidgetKind.text, text: "a")),
                b.add(Widget(kind: WidgetKind.text, text: "b")),
                b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 46, focusable: true))])));
        const frames = layout(tree);
        const steps = revealSteps(tree, frames, 46, subCell: true);
        assert(steps.length == 1 && steps[0].dy == 1, "the step that shows the most");
    }
    {
        // A control with no width cannot be shown: nothing scrolls for it.
        auto b = Builder();
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 1, children: [b.add(Widget(kind: WidgetKind.text, text: "a")),
                b.add(Widget(kind: WidgetKind.text, text: "", hitId: 47, focusable: true,
                    width: SizeSpec.fixed(0)))])));
        assert(revealSteps(tree, layout(tree), 47).length == 0);
    }
    {
        // A label shares the button's hit id and comes first; Tab lands on
        // the button, so the button is what scrolls into view.
        auto b = Builder();
        const label = b.add(Widget(kind: WidgetKind.text, text: "label", hitId: 44));
        const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1), clipY: true,
            key: 1, children: [b.add(Widget(kind: WidgetKind.text, text: "a")),
                b.add(Widget(kind: WidgetKind.text, text: "button", hitId: 44, focusable: true))]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [label, list])));
        const steps = revealSteps(tree, layout(tree), 44);
        assert(steps.length == 1 && steps[0].key == 1 && steps[0].dy == 1);
    }
    {
        // A scrolling list inside an outer viewport its padding leaves no
        // row: nothing can show the item, so nothing scrolls.
        auto b = Builder();
        const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1), clipY: true,
            key: 2, children: [b.add(Widget(kind: WidgetKind.text, text: "a")),
                b.add(Widget(kind: WidgetKind.text, text: "b", hitId: 45, focusable: true))]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, key: 1, padding: Insets(1, 0, 1, 0), children: [list])));
        assert(revealSteps(tree, layout(tree), 45).length == 0);
    }
    {
        // A bordered column clips without scrolling: of a two-row control
        // at [2, 4) it shows [2, 3), which the outer [0, 3) already shows.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        const tall = b.add(Widget(kind: WidgetKind.text, text: "tall", hitId: 42, focusable: true,
            height: SizeSpec.fixed(2)));
        const boxed = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [b.add(Widget(kind: WidgetKind.text, text: "x")), tall]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3),
            clipY: true, key: 1, children: [boxed])));
        const frames = layout(tree);
        assert(revealSteps(tree, frames, 42).length == 0, "the border hides the rest");
    }
    {
        // A three-row list inside a container whose border leaves one row:
        // the third control fits the list but not the border, so the list
        // scrolls it into the row the border shows.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 5)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 70 + i, focusable: true));
        const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 3, children: rows));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [list])));
        const frames = layout(tree);
        const steps = revealSteps(tree, frames, 72);
        assert(steps.length == 1 && steps[0].key == 3 && steps[0].dy == 1,
            "into the row the border shows");
    }
    {
        // A three-column horizontal list in a two-column panel that
        // scrolls only vertically and clips sideways through its border:
        // the panel still narrows what the list aims at.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        uint[] cols;
        foreach (i; 0 .. 5)
            cols ~= b.add(Widget(kind: WidgetKind.text, text: "c", hitId: 80 + i, focusable: true));
        const list = b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(3), clipX: true,
            key: 4, children: cols));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(2),
            clipY: true, key: 5,
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 1, 0, 0)),
            children: [list])));
        const steps = revealSteps(tree, layout(tree), 82);
        assert(steps.length == 1 && steps[0].key == 4 && steps[0].dx == 1,
            "into the columns the panel shows");
    }
    {
        // A five-row list showing three, alone in a viewport as tall as it,
        // in a two-row bordered container: the outer viewport has nothing
        // to scroll, so the list takes the whole step.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 5)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 90 + i, focusable: true));
        const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 6, children: rows));
        const outer = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 7, children: [list]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [outer])));
        const steps = revealSteps(tree, layout(tree), 92);
        assert(steps.length == 1 && steps[0].key == 6 && steps[0].dy == 1,
            "the list, which can scroll, takes it");
    }
    {
        // A four-row viewport whose content ends two rows past it, in a
        // two-row container, focused on a three-row control at [3, 6): the
        // ideal step is past the limit, so it takes the limit, which shows
        // one row of it.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [b.add(Widget(kind: WidgetKind.column,
                height: SizeSpec.fixed(4), clipY: true, key: 8, children: [
                    b.add(Widget(kind: WidgetKind.text, text: "a")),
                    b.add(Widget(kind: WidgetKind.text, text: "b")),
                    b.add(Widget(kind: WidgetKind.text, text: "c")),
                    b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3),
                        width: SizeSpec.fixed(1), hitId: 100, focusable: true)),
                    // Collapsed, its child is no content, though layout
                    // still gives it a frame.
                    b.add(Widget(kind: WidgetKind.column, visibility: Visibility.collapsed,
                        children: [b.add(Widget(kind: WidgetKind.column,
                            height: SizeSpec.fixed(10)))]))]))])));
        const steps = revealSteps(tree, layout(tree), 100);
        assert(steps.length == 1 && steps[0].key == 8 && steps[0].dy == 2, "as far as it can");
    }
    {
        // An inner viewport inside a bordered container, both scrolled out
        // of the outer viewport: the inner one aims at what the border
        // shows, and the outer one then brings the border in.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 4)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", hitId: 110 + i, focusable: true));
        const inner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 10, children: rows));
        const framed = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [inner]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, key: 9, children: [b.add(Widget(kind: WidgetKind.text, text: "a")),
                b.add(Widget(kind: WidgetKind.text, text: "b")),
                b.add(Widget(kind: WidgetKind.text, text: "c")), framed])));
        const steps = revealSteps(tree, layout(tree), 112);
        assert(steps.length == 2 && steps[0].key == 10 && steps[0].dy == 1
            && steps[1].key == 9 && steps[1].dy == 3, "inside the border, then the border in");
    }
    {
        // Content overflowing a wrapper that does not clip is still content
        // the viewport scrolls.
        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 3)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", height: SizeSpec.fixed(1),
                hitId: 120 + i, focusable: true));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, key: 11, children: [b.add(Widget(kind: WidgetKind.column,
                height: SizeSpec.fixed(2), children: rows))])));
        const steps = revealSteps(tree, layout(tree), 122);
        assert(steps.length == 1 && steps[0].key == 11 && steps[0].dy == 1,
            "through the wrapper");
    }
    {
        // A list scrolled wholly out of sight inside an outer viewport,
        // under a two-row border: the outer one scrolls as far as it can,
        // and the list then brings the row into what that shows.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        uint[] items;
        foreach (i; 0 .. 5)
            items ~= b.add(Widget(kind: WidgetKind.text, text: "item", height: SizeSpec.fixed(1),
                hitId: 130 + i, focusable: true));
        uint[] content;
        foreach (i; 0 .. 4)
            content ~= b.add(Widget(kind: WidgetKind.text, text: "f", height: SizeSpec.fixed(1)));
        content ~= b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 13, children: items));
        const outer = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(4), clipY: true,
            key: 12, children: content));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [outer])));
        const steps = revealSteps(tree, layout(tree), 132);
        assert(steps.length == 2 && steps[0].key == 13 && steps[0].dy == 2
            && steps[1].key == 12 && steps[1].dy == 3, "the outer as far as it goes, then the list");
    }
    {
        // A row that clips vertically inside a horizontal viewport: its
        // overflowing columns are still the viewport's to scroll.
        auto b = Builder();
        uint[] cols;
        foreach (i; 0 .. 3)
            cols ~= b.add(Widget(kind: WidgetKind.text, text: "c", width: SizeSpec.fixed(1),
                hitId: 140 + i, focusable: true));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(2),
            clipX: true, key: 14, children: [b.add(Widget(kind: WidgetKind.row,
                width: SizeSpec.fixed(2), clipY: true, children: cols))])));
        const steps = revealSteps(tree, layout(tree), 142);
        assert(steps.length == 1 && steps[0].key == 14 && steps[0].dx == 1,
            "past the row that clips the other axis");
    }
    {
        // Far down a long document: edges past 2^24 still tell rows apart.
        enum far = 16_777_216;
        auto b = Builder();
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 19, children: [
                b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(far))),
                b.add(Widget(kind: WidgetKind.text, text: "row", height: SizeSpec.fixed(1),
                    hitId: 170, focusable: true))])));
        const steps = revealSteps(tree, layout(tree), 170);
        assert(steps.length == 1 && steps[0].key == 19 && steps[0].dy == far, "a row that far down");
    }
    {
        // The same hit id beneath a modal overlay and inside it: the one
        // Tab reaches is the overlay's, so that viewport scrolls.
        import sparkles.ui.overlay.arena : OverlaySpec;

        auto b = Builder();
        uint list(size_t key)
        {
            uint[] rows = [
                b.add(Widget(kind: WidgetKind.text, text: "a", height: SizeSpec.fixed(1))),
                b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1),
                    hitId: 180, focusable: true)),
            ];
            return b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1), clipY: true,
                key: key, children: rows));
        }
        const dialog = b.add(Widget(kind: WidgetKind.popup, overlay: OverlaySpec(modal: true),
            children: [list(22)]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [list(21), dialog])));
        const steps = revealSteps(tree, layout(tree), 180);
        assert(steps.length == 1 && steps[0].key == 22 && steps[0].dy == 1, "the dialog's own");

        // And a popup that takes no focus, before the page's list: Tab
        // reaches the page's row, so the page's list scrolls.
        import sparkles.ui.overlay.arena : OverlayFocus;

        auto c = Builder();
        b = c;
        const hint = b.add(Widget(kind: WidgetKind.popup,
            overlay: OverlaySpec(focus: OverlayFocus.none), children: [list(26)]));
        auto page = b.finish(b.add(Widget(kind: WidgetKind.column, children: [hint, list(25)])));
        assert(focusTargets(page, layout(page)) == [180]);
        const pageSteps = revealSteps(page, layout(page), 180);
        assert(pageSteps.length == 1 && pageSteps[0].key == 25, "the one Tab reaches");

        // A menu spliced after its trigger comes before the trigger's own
        // children in the order: its entry is the one Tab reaches, and it
        // shows, so nothing scrolls.
        auto d = Builder();
        b = d;
        const menu = b.add(Widget(kind: WidgetKind.popup,
            overlay: OverlaySpec(focus: OverlayFocus.enter), children: [b.add(Widget(
                kind: WidgetKind.text, text: "m", hitId: 180, focusable: true))]));
        const trigger = b.add(Widget(kind: WidgetKind.column, hitId: 27, focusable: true,
            children: [list(28), menu]));
        auto spliced = b.finish(b.add(Widget(kind: WidgetKind.column, children: [trigger])));
        assert(focusTargets(spliced, layout(spliced)) == [27, 180, 180]);
        assert(revealSteps(spliced, layout(spliced), 180).length == 0, "the menu's entry");
    }
    {
        // A viewport past 2^30 rows, inside another: its box is still there.
        enum far = 1 << 30;
        auto b = Builder();
        uint[] rows = [
            b.add(Widget(kind: WidgetKind.text, text: "a", height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1),
                hitId: 190, focusable: true)),
        ];
        const inner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1), clipY: true,
            key: 24, children: rows));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 23, children: [
                b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(far))), inner])));
        const steps = revealSteps(tree, layout(tree), 190);
        assert(steps.length == 2 && steps[0].key == 24 && steps[0].dy == 1
            && steps[1].key == 23 && steps[1].dy == far, "a viewport that far down");
    }
    {
        // A one-row bordered container just below a one-row outer viewport,
        // holding a viewport that holds another: the innermost aims at the
        // row the border shows, though the viewport between them hides
        // nothing, and the outer one then brings the border in.
        import sparkles.ui.style : BorderStyle, Decoration;

        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 3)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", height: SizeSpec.fixed(1),
                hitId: 160 + i, focusable: true));
        const inner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 18, children: rows));
        const middle = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 17, children: [inner]));
        const framed = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(1, 0, 0, 0)),
            children: [middle]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 16, children: [b.add(Widget(kind: WidgetKind.text, text: "a",
                height: SizeSpec.fixed(1))), framed])));
        const steps = revealSteps(tree, layout(tree), 161);
        assert(steps.length == 2 && steps[0].key == 18 && steps[0].dy == 1
            && steps[1].key == 16 && steps[1].dy == 1, "into the border's row, then the border in");
    }
    {
        // A control wider than its viewport, scrolled two columns into it:
        // the step brings back its leading edge.
        import sparkles.ui.geometry : Point;

        auto b = Builder();
        const wide = b.add(Widget(kind: WidgetKind.text, text: "abcdefgh",
            width: SizeSpec.fixed(8), hitId: 32, focusable: true));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(3),
            clipX: true, key: 31, childOffset: Point(2, 0), children: [wide])));
        const steps = revealSteps(tree, layout(tree), 32);
        assert(steps.length == 1 && steps[0].key == 31 && steps[0].dx == -2, "its leading edge");
    }
    {
        // A three-row window, two header rows, then a two-row list whose
        // second row the window's edge cuts off: no container clips there,
        // so only `surface` says it is out of sight.
        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 3)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", height: SizeSpec.fixed(1),
                hitId: 200 + i, focusable: true));
        const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 33, children: rows));
        uint header() => b.add(Widget(kind: WidgetKind.text, text: "h", height: SizeSpec.fixed(1)));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column,
            children: [header(), header(), list])));
        const frames = layout(tree);
        assert(revealSteps(tree, frames, 201).length == 0, "no container hides it");
        const steps = revealSteps(tree, frames, 201, subCell: false, surface: Rect(0, 0, 10, 3));
        assert(steps.length == 1 && steps[0].key == 33 && steps[0].dy == 1, "the window's edge");
        assert(revealSteps(tree, frames, 201, subCell: false, surface: Rect(0, 0, 10, 0)).length == 0,
            "a window that shows nothing");
    }
    {
        // An eight-column viewport holding a twelve-column rich line laid
        // out unwrapped, and a button at column 7, in a six-column window:
        // the line's spans are content, so the viewport can step right.
        import sparkles.ui.widget : TextSpan;
        import sparkles.ui.wrap : TextWrap;

        auto b = Builder();
        const rich = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none, width: SizeSpec.fixed(8),
            spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]));
        const button = b.add(Widget(kind: WidgetKind.row, children: [
            b.add(Widget(kind: WidgetKind.text, text: "       ", width: SizeSpec.fixed(7))),
            b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 220,
                focusable: true))]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
            clipX: true, key: 34, children: [rich, button])));
        const frames = layout(tree);
        assert(frames[rich].rect.width == 8, "the line runs past its box");
        const steps = revealSteps(tree, frames, 220, subCell: false, surface: Rect(0, 0, 6, 10));
        assert(steps.length == 1 && steps[0].key == 34 && steps[0].dx == 2, "past the box, to the line's end");

        // The same line two cells in, by its padding: it paints through
        // column 14, and a three-column window needs five steps.
        auto p = Builder();
        b = p;
        const padded = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
            width: SizeSpec.fixed(8), padding: Insets(0, 0, 0, 2),
            spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]));
        const button2 = b.add(Widget(kind: WidgetKind.row, children: [
            b.add(Widget(kind: WidgetKind.text, text: "       ", width: SizeSpec.fixed(7))),
            b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 221,
                focusable: true))]));
        auto ptree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
            clipX: true, key: 37, children: [padded, button2])));
        const psteps = revealSteps(ptree, layout(ptree), 221, subCell: false,
            surface: Rect(0, 0, 3, 10));
        assert(psteps.length == 1 && psteps[0].key == 37 && psteps[0].dx == 5, "from its padding");

        // Padding that leaves no columns still paints the unwrapped line,
        // through column 14: a six-column window steps two.
        auto zr = Builder();
        b = zr;
        const zrich = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
            width: SizeSpec.fixed(8), padding: Insets(0, 6, 0, 2),
            spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]));
        const zbutton = b.add(Widget(kind: WidgetKind.row, children: [
            b.add(Widget(kind: WidgetKind.text, text: "       ", width: SizeSpec.fixed(7))),
            b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 228,
                focusable: true))]));
        auto zrtree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
            clipX: true, key: 48, children: [zrich, zbutton])));
        const zrsteps = revealSteps(zrtree, layout(zrtree), 228, subCell: false,
            surface: Rect(0, 0, 6, 10));
        assert(zrsteps.length == 1 && zrsteps[0].key == 48 && zrsteps[0].dx == 2, "no columns, still painted");

        // Hidden, the line paints nothing and reaches nowhere: the outer
        // viewport takes the step.
        auto h = Builder();
        b = h;
        const ghost = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
            width: SizeSpec.fixed(8), visibility: Visibility.hidden,
            spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]));
        const button3 = b.add(Widget(kind: WidgetKind.row, children: [
            b.add(Widget(kind: WidgetKind.text, text: "       ", width: SizeSpec.fixed(7))),
            b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 222,
                focusable: true))]));
        const inner = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8), clipX: true,
            key: 38, children: [ghost, button3]));
        auto htree = b.finish(b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(6),
            clipX: true, key: 39, children: [inner])));
        const hsteps = revealSteps(htree, layout(htree), 222);
        assert(hsteps.length == 1 && hsteps[0].key == 39 && hsteps[0].dx == 2, "not the hidden line");

        // Six lines in a four-row box run two rows below it: beside them a
        // button on row 3, through a two-row window, is two steps down.
        auto v = Builder();
        b = v;
        const tall = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
            height: SizeSpec.fixed(4), spans: [TextSpan("a\nb\nc\nd\ne\nf", srcStart: 0, srcEnd: 11)]));
        const side = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1), hitId: 223,
                focusable: true))]));
        auto vtree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(4),
            clipY: true, key: 40, children: [b.add(Widget(kind: WidgetKind.row,
                children: [tall, side]))])));
        const vframes = layout(vtree);
        assert(vframes[tall].paintSpanLines.length == 6 && vframes[tall].rect.height == 4,
            "the lines run past the box");
        const vsteps = revealSteps(vtree, vframes, 223, subCell: false, surface: Rect(0, 0, 10, 2));
        assert(vsteps.length == 1 && vsteps[0].key == 40 && vsteps[0].dy == 2, "below the box");

        // The same for plain text wrapped to six rows in a four-row box.
        auto pt = Builder();
        b = pt;
        const plain = b.add(Widget(kind: WidgetKind.text, text: "aaa bbb ccc ddd eee fff", wrap: TextWrap.greedy,
            width: SizeSpec.fixed(3), height: SizeSpec.fixed(4)));
        const pside = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1), hitId: 225,
                focusable: true))]));
        auto pttree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(4),
            clipY: true, key: 43, children: [b.add(Widget(kind: WidgetKind.row,
                children: [plain, pside]))])));
        const ptframes = layout(pttree);
        assert(ptframes[plain].lines.length == 6 && ptframes[plain].rect.height == 4,
            "the text runs past its box");
        const ptsteps = revealSteps(pttree, ptframes, 225, subCell: false, surface: Rect(0, 0, 10, 2));
        assert(ptsteps.length == 1 && ptsteps[0].key == 43 && ptsteps[0].dy == 2, "plain text below");

        // Trailing empty lines paint nothing: the inner viewport's content
        // fits it, so the outer one takes the step.
        auto tl = Builder();
        b = tl;
        const label = b.add(Widget(kind: WidgetKind.text, text: "a\n\n", height: SizeSpec.fixed(2)));
        const tside = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1), hitId: 226,
                focusable: true))]));
        const tinner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 44, children: [b.add(Widget(kind: WidgetKind.row, children: [label, tside]))]));
        auto tltree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 45, children: [tinner])));
        const tlframes = layout(tltree);
        assert(tlframes[label].lines.length == 3, "precondition: two empty lines after the text");
        const tlsteps = revealSteps(tltree, tlframes, 226);
        assert(tlsteps.length == 1 && tlsteps[0].key == 45 && tlsteps[0].dy == 1, "not the empty lines");

        // A label whose padding leaves no columns paints none of its lines.
        auto zw = Builder();
        b = zw;
        const squeezed = b.add(Widget(kind: WidgetKind.text, text: "a\nb\nc",
            width: SizeSpec.fixed(2), height: SizeSpec.fixed(2), padding: Insets(0, 1, 0, 1)));
        const zside = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1), hitId: 227,
                focusable: true))]));
        const zinner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 46, children: [b.add(Widget(kind: WidgetKind.row, children: [squeezed, zside]))]));
        auto zwtree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 47, children: [zinner])));
        const zwframes = layout(zwtree);
        assert(zwframes[squeezed].lines.length == 3, "precondition: three lines laid out");
        const zwsteps = revealSteps(zwtree, zwframes, 227);
        assert(zwsteps.length == 1 && zwsteps[0].key == 47 && zwsteps[0].dy == 1, "not the unpainted lines");

        // The same for rich text: with no columns and no sideways viewport,
        // the fit omits every span, and the painter skips them.
        auto zrr = Builder();
        b = zrr;
        const rsqueezed = b.add(Widget(kind: WidgetKind.rich, width: SizeSpec.fixed(2),
            height: SizeSpec.fixed(2), padding: Insets(0, 1, 0, 1),
            spans: [TextSpan("a\nb\nc", srcStart: 0, srcEnd: 5)]));
        const rside = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1), hitId: 229,
                focusable: true))]));
        const rinner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 49, children: [b.add(Widget(kind: WidgetKind.row, children: [rsqueezed, rside]))]));
        auto rrtree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 50, children: [rinner])));
        const rrframes = layout(rrtree);
        assert(rrframes[rsqueezed].paintSpanLines.length == 3, "precondition: three lines laid out");
        const rrsteps = revealSteps(rrtree, rrframes, 229);
        assert(rrsteps.length == 1 && rrsteps[0].key == 50 && rrsteps[0].dy == 1, "not the omitted spans");

        // An unwrapped run in a face two rows tall paints both rows, past a
        // one-row frame: its viewport scrolls that far.
        auto ut = Builder();
        b = ut;
        const title = b.add(Widget(kind: WidgetKind.text, text: "Logs", wrap: TextWrap.none,
            height: SizeSpec.fixed(1)));
        const uside = b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1),
            hitId: 230, focusable: true));
        const uspacer = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1)));
        auto uttree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, key: 51, children: [uspacer,
                b.add(Widget(kind: WidgetKind.row, children: [title, uside]))])));
        auto utframes = layout(uttree);
        assert(utframes[title].lines.length == 1 && utframes[title].rect.height == 1,
            "precondition: one unwrapped line in a one-row frame");
        utframes[title].lineRows = 2; // as a title face measures
        const utsteps = revealSteps(uttree, utframes, 230, subCell: false, surface: Rect(0, 0, 10, 1));
        assert(utsteps.length == 1 && utsteps[0].key == 51 && utsteps[0].dy == 1, "the run's second row");

        // A line paints to `origin + lineTo`, past its one-column frame: its
        // viewport scrolls that far.
        auto ln = Builder();
        b = ln;
        auto lineW = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(1), height: SizeSpec.fixed(1));
        import sparkles.ui.geometry : Point;
        lineW.lineTo = Point(2, 0);
        const rule = b.add(lineW);
        auto lntree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(2),
            clipX: true, key: 52, children: [
                b.add(Widget(kind: WidgetKind.row, children: [
                    b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(1))),
                    b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1),
                        hitId: 231, focusable: true))])),
                b.add(Widget(kind: WidgetKind.row, children: [
                    b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(1))), rule]))])));
        const lnframes = layout(lntree);
        assert(lnframes[rule].rect.x == 1 && lnframes[rule].rect.width == 1, "precondition: the line's frame");
        const lnsteps = revealSteps(lntree, lnframes, 231, subCell: false, surface: Rect(0, 0, 1, 10));
        assert(lnsteps.length == 1 && lnsteps[0].key == 52 && lnsteps[0].dx == 1, "to the line's end");

        // A slanted line is a rule along its origin's row on a cell grid: it
        // reaches no lower, so the outer viewport takes the step.
        auto sl = Builder();
        b = sl;
        auto slantW = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(1), height: SizeSpec.fixed(1));
        slantW.lineTo = Point(1, 2);
        const slant = b.add(slantW);
        const slinner = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2), clipY: true,
            key: 53, children: [
                b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
                b.add(Widget(kind: WidgetKind.row, children: [slant,
                    b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1),
                        hitId: 232, focusable: true))]))]));
        auto sltree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 54, children: [slinner])));
        const slsteps = revealSteps(sltree, layout(sltree), 232);
        assert(slsteps.length == 1 && slsteps[0].key == 54 && slsteps[0].dy == 1, "a slanted line's row");

        // A rule paints its origin's row though its frame has no height.
        auto zl = Builder();
        b = zl;
        auto flatW = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(2), height: SizeSpec.fixed(0));
        flatW.lineTo = Point(2, 0);
        const flat = b.add(flatW);
        auto zltree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, key: 55, children: [
                b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
                b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1), hitId: 233,
                    focusable: true)), flat])));
        const zlframes = layout(zltree);
        assert(zlframes[flat].rect.y == 2 && zlframes[flat].rect.height == 0, "precondition: a flat frame");
        const zlsteps = revealSteps(zltree, zlframes, 233, subCell: false, surface: Rect(0, 0, 10, 1));
        assert(zlsteps.length == 1 && zlsteps[0].key == 55 && zlsteps[0].dy == 1, "the rule's row");

        // A line pointing back paints nothing: its five-row frame is no
        // content, so the inner stack fits, and the outer viewport steps.
        auto bl = Builder();
        b = bl;
        auto backW = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(1), height: SizeSpec.fixed(5));
        backW.lineTo = Point(0, -5);
        const back = b.add(backW);
        const list = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.text, text: "a", height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "c", height: SizeSpec.fixed(1), hitId: 234,
                focusable: true))]));
        const stack = b.add(Widget(kind: WidgetKind.row, height: SizeSpec.fixed(3), clipY: true,
            key: 56, children: [list, back]));
        auto bltree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 57, children: [stack])));
        const blframes = layout(bltree);
        assert(blframes[back].rect.height == 5, "precondition: the frame runs past the stack");
        const blsteps = revealSteps(bltree, blframes, 234);
        assert(blsteps.length == 1 && blsteps[0].key == 57 && blsteps[0].dy == 2, "not the empty frame");

        // Nor with a background: a line is its stroke, never its box, which
        // canvases fill differently. The stack fits, and the window cannot
        // scroll.
        import sparkles.ui.style : BorderStyle, Slot;
        auto bg = Builder();
        b = bg;
        auto filledW = backW;
        filledW.paintBackground = true;
        filledW.slot = Slot.surface;
        const filled = b.add(filledW);
        const list2 = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.text, text: "a", height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1))),
            b.add(Widget(kind: WidgetKind.text, text: "c", height: SizeSpec.fixed(1), hitId: 235,
                focusable: true))]));
        auto bgtree = b.finish(b.add(Widget(kind: WidgetKind.row, height: SizeSpec.fixed(3),
            clipY: true, key: 58, children: [list2, filled])));
        const bgsteps = revealSteps(bgtree, layout(bgtree), 235, subCell: false,
            surface: Rect(0, 0, 10, 1));
        assert(!bgsteps.length, "a line's filled box is no content");

        // A container clipped to no rows paints none of its subtree: a long
        // line in it adds no columns to scroll through.
        auto sh = Builder();
        b = sh;
        const longLine = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
            spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]));
        const shutBox = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
            height: SizeSpec.fixed(2), clipY: true,
            padding: Insets(1, 0, 1, 0), children: [longLine]));
        auto shtree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
            clipX: true, key: 61, children: [shutBox,
                b.add(Widget(kind: WidgetKind.row, children: [
                    b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(5))),
                    b.add(Widget(kind: WidgetKind.text, text: "bbb", width: SizeSpec.fixed(3),
                        hitId: 237, focusable: true))]))])));
        const shsteps = revealSteps(shtree, layout(shtree), 237, subCell: false,
            surface: Rect(0, 0, 6, 10));
        assert(!shsteps.length, "no columns from a subtree that paints nowhere");

        // So for a rule below what a border lets show: a border's clip does
        // not scroll, so the rule never paints, and adds no columns.
        {
            import sparkles.ui.style : Decoration;
            auto bd = Builder();
            b = bd;
            auto longRule = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(1), height: SizeSpec.fixed(1));
            longRule.lineTo = Point(12, 0);
            const bordered = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                height: SizeSpec.fixed(2), padding: Insets(0, 0, 1, 0),
                decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0)),
                children: [b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
                    b.add(longRule)]));
            auto bdtree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                clipX: true, key: 62, children: [bordered,
                    b.add(Widget(kind: WidgetKind.row, children: [
                        b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(5))),
                        b.add(Widget(kind: WidgetKind.text, text: "bbb", width: SizeSpec.fixed(3),
                            hitId: 238, focusable: true))]))])));
            const bdsteps = revealSteps(bdtree, layout(bdtree), 238, subCell: false,
                surface: Rect(0, 0, 6, 10));
            assert(!bdsteps.length, "no columns from a rule a border hides");

            // The same when the border is the viewport's own.
            auto vb = Builder();
            b = vb;
            auto ownRule = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(1), height: SizeSpec.fixed(1));
            ownRule.lineTo = Point(12, 0);
            auto vbtree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                height: SizeSpec.fixed(2), clipX: true, key: 63, padding: Insets(0, 0, 1, 0),
                decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0)),
                children: [
                    b.add(Widget(kind: WidgetKind.row, height: SizeSpec.fixed(1), children: [
                        b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(5))),
                        b.add(Widget(kind: WidgetKind.text, text: "bbb", width: SizeSpec.fixed(3),
                            hitId: 239, focusable: true))])),
                    b.add(ownRule)])));
            const vbsteps = revealSteps(vbtree, layout(vbtree), 239, subCell: false,
                surface: Rect(0, 0, 6, 10));
            assert(!vbsteps.length, "no columns from a rule the viewport's border hides");

            // A rich frame partly shown: only the lines that show reach. Its
            // hidden long line gives the inner viewport no range, so the
            // outer one takes the step.
            auto rl = Builder();
            b = rl;
            const twoLines = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none, width: SizeSpec.fixed(8),
                spans: [TextSpan("ab\nabcdefghijkl", srcStart: 0, srcEnd: 15)]));
            const cut = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                height: SizeSpec.fixed(2), padding: Insets(0, 0, 1, 0),
                decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0)),
                children: [twoLines]));
            const rinner2 = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8), clipX: true,
                key: 65, children: [cut,
                    b.add(Widget(kind: WidgetKind.row, children: [
                        b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(5))),
                        b.add(Widget(kind: WidgetKind.text, text: "bbb", width: SizeSpec.fixed(3),
                            hitId: 240, focusable: true))]))]));
            auto rltree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(6),
                clipX: true, key: 64, children: [rinner2])));
            const rlframes = layout(rltree);
            assert(rlframes[twoLines].paintSpanLines.length == 2, "precondition: two lines");
            const rlsteps = revealSteps(rltree, rlframes, 240);
            assert(rlsteps.length == 1 && rlsteps[0].key == 64 && rlsteps[0].dx == 2,
                "not the hidden line's columns");

            // A fixed clip outside the viewport bounds it too: a bordered
            // wrapper showing row 0 hides the inner viewport's row 1 for
            // good, so its long rule gives the inner viewport no range.
            Widget focusRow() => Widget(kind: WidgetKind.row, height: SizeSpec.fixed(1));
            auto aw = Builder();
            b = aw;
            auto hiddenRule = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(1), height: SizeSpec.fixed(1));
            hiddenRule.lineTo = Point(12, 0);
            auto row0 = focusRow();
            row0.children = [
                b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(7))),
                b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 241,
                    focusable: true))];
            const awInner = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8), clipX: true,
                key: 66, children: [b.add(row0), b.add(hiddenRule)]));
            const wrapper = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                height: SizeSpec.fixed(2), padding: Insets(0, 0, 1, 0),
                decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0)),
                children: [awInner]));
            auto awtree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(6),
                clipX: true, key: 67, children: [wrapper])));
            const awsteps = revealSteps(awtree, layout(awtree), 241);
            assert(awsteps.length == 1 && awsteps[0].key == 67 && awsteps[0].dx == 2,
                "not the rule the wrapper's border hides");

            // Shifted half a row by a sub-cell offset, the viewport shows
            // half of its row 1 above its border: that row's long line
            // paints, and the viewport scrolls through it.
            auto sc = Builder();
            b = sc;
            auto row0s = focusRow();
            row0s.children = [
                b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(7))),
                b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 242,
                    focusable: true))];
            auto halfRow = Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8), height: SizeSpec.fixed(2),
                clipX: true, key: 68, padding: Insets(0, 0, 1, 0),
                decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0)));
            halfRow.childOffsetFracY = 0.5;
            halfRow.children = [b.add(row0s), b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
                spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]))];
            auto sctree = b.finish(b.add(halfRow));
            const scsteps = revealSteps(sctree, layout(sctree), 242, subCell: true,
                surface: Rect(0, 0, 6, 10));
            assert(scsteps.length == 1 && scsteps[0].key == 68 && scsteps[0].dx == 2,
                "the half row's line, shifted into view");

            // The same through a bordered child of the viewport, shifted
            // by its own sub-cell offset.
            auto nc = Builder();
            b = nc;
            auto nested = Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8), height: SizeSpec.fixed(2),
                padding: Insets(0, 0, 1, 0),
                decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0)));
            nested.childOffsetFracY = 0.5;
            nested.children = [b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none, width: SizeSpec.fixed(8),
                spans: [TextSpan("ab\nabcdefghijkl", srcStart: 0, srcEnd: 15)]))];
            auto row0n = focusRow();
            row0n.children = [
                b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(7))),
                b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 243,
                    focusable: true))];
            auto nctree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                clipX: true, key: 69, children: [b.add(nested), b.add(row0n)])));
            const ncsteps = revealSteps(nctree, layout(nctree), 243, subCell: true,
                surface: Rect(0, 0, 6, 10));
            assert(ncsteps.length == 1 && ncsteps[0].key == 69 && ncsteps[0].dx == 2,
                "the nested half row's line");

            // A line's frame may sit outside what shows while its stroke
            // crosses in: a zero-size vertical rule on row 0 runs into the
            // window's row 1, one column past the viewport.
            auto zs = Builder();
            b = zs;
            auto downRule = Widget(kind: WidgetKind.line, width: SizeSpec.fixed(0), height: SizeSpec.fixed(0));
            downRule.lineTo = Point(0, 2);
            const down = b.add(downRule);
            auto top = focusRow();
            top.children = [b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8))), down];
            auto bottomRow = focusRow();
            bottomRow.children = [
                b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(7))),
                b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 244,
                    focusable: true))];
            auto zstree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                clipX: true, key: 70, children: [b.add(top), b.add(bottomRow)])));
            const zsframes = layout(zstree);
            assert(zsframes[down].rect.origin == Point(8, 0), "precondition: the rule at (8, 0)");
            const zssteps = revealSteps(zstree, zsframes, 244, subCell: false, surface: Rect(0, 1, 7, 1));
            assert(zssteps.length == 1 && zssteps[0].key == 70 && zssteps[0].dx == 1, "the stroke's column");

            // A scroller across the other axis shows its content only
            // through its box: on a row the window hides, its long line
            // adds no columns, however it scrolls.
            auto ps = Builder();
            b = ps;
            const scroller = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                height: SizeSpec.fixed(1), clipY: true, key: 72, children: [
                    b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1))),
                    b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
                        spans: [TextSpan("abcdefghijkl", srcStart: 0, srcEnd: 12)]))]));
            auto row1p = focusRow();
            row1p.children = [
                b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(7))),
                b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 245,
                    focusable: true))];
            auto pstree = b.finish(b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8),
                clipX: true, key: 71, children: [scroller, b.add(row1p)])));
            const pssteps = revealSteps(pstree, layout(pstree), 245, subCell: false,
                surface: Rect(0, 1, 6, 1));
            assert(!pssteps.length, "no columns from a scroller the window hides");
        }

        // Hidden, the bare line keeps no place: the outer viewport steps.
        // So for one whose border has widths but no stroke, and one that
        // fills its box from `inherit`, which resolves to no background.
        // And one whose filled box has no width.
        foreach (variant; 0 .. 4)
        {
            const strokeless = variant == 1;
            auto hl = Builder();
            b = hl;
            auto hiddenW = backW;
            if (strokeless)
            {
                import sparkles.ui.style : Decoration;
                hiddenW.decoration = Decoration(borderWidth: Insets(1, 1, 1, 1), borderStyle: BorderStyle.none);
            }
            else if (variant == 2)
                hiddenW.paintBackground = true; // slot: inherit
            else if (variant == 3)
            {
                hiddenW.paintBackground = true;
                hiddenW.slot = Slot.surface;
                hiddenW.width = SizeSpec.fixed(0);
            }
            else
                hiddenW.visibility = Visibility.hidden;
            const hline = b.add(hiddenW);
            const list3 = b.add(Widget(kind: WidgetKind.column, children: [
                b.add(Widget(kind: WidgetKind.text, text: "a", height: SizeSpec.fixed(1))),
                b.add(Widget(kind: WidgetKind.text, text: "b", height: SizeSpec.fixed(1))),
                b.add(Widget(kind: WidgetKind.text, text: "c", height: SizeSpec.fixed(1), hitId: 236,
                    focusable: true))]));
            const hstack = b.add(Widget(kind: WidgetKind.row, height: SizeSpec.fixed(3), clipY: true,
                key: 59, children: [list3, hline]));
            auto hltree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
                clipY: true, key: 60, children: [hstack])));
            const hlsteps = revealSteps(hltree, layout(hltree), 236);
            assert(hlsteps.length == 1 && hlsteps[0].key == 60 && hlsteps[0].dy == 2,
                ["a hidden line", "a strokeless border", "an inherited fill", "a zero-width fill"][variant]);
        }

        // An unwrapped label of fixed width still has its one line laid out
        // (every node's natural width is measured), so its rows count.
        auto fw = Builder();
        b = fw;
        const fixedTitle = b.add(Widget(kind: WidgetKind.text, text: "Logs", wrap: TextWrap.none,
            width: SizeSpec.fixed(4), height: SizeSpec.fixed(1)));
        auto fwtree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(2),
            clipY: true, children: [fixedTitle])));
        assert(layout(fwtree)[fixedTitle].lines == ["Logs"], "a fixed-width unwrapped line is laid out");

        // Empty continuations paint nothing, however far they hang.
        auto e = Builder();
        b = e;
        Widget hanging = Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
            width: SizeSpec.fixed(8), spans: [TextSpan("a\n\n", srcStart: 0, srcEnd: 3)]);
        hanging.hangIndent = 12;
        const empty = b.add(hanging);
        const button4 = b.add(Widget(kind: WidgetKind.row, children: [
            b.add(Widget(kind: WidgetKind.text, text: "       ", width: SizeSpec.fixed(7))),
            b.add(Widget(kind: WidgetKind.text, text: "b", width: SizeSpec.fixed(1), hitId: 224,
                focusable: true))]));
        const einner = b.add(Widget(kind: WidgetKind.column, width: SizeSpec.fixed(8), clipX: true,
            key: 41, children: [empty, button4]));
        auto etree = b.finish(b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(6),
            clipX: true, key: 42, children: [einner])));
        const esteps = revealSteps(etree, layout(etree), 224);
        assert(esteps.length == 1 && esteps[0].key == 42 && esteps[0].dx == 2, "not the empty lines");
    }
    {
        // A three-row list in a one-row viewport, with a hidden child whose
        // descendant runs eight rows: hidden paints nothing, so the list
        // cannot scroll into it, and the outer viewport takes the step.
        auto b = Builder();
        uint[] rows;
        foreach (i; 0 .. 3)
            rows ~= b.add(Widget(kind: WidgetKind.text, text: "row", height: SizeSpec.fixed(1),
                hitId: 210 + i, focusable: true));
        rows ~= b.add(Widget(kind: WidgetKind.stack, height: SizeSpec.fixed(0),
            visibility: Visibility.hidden, children: [
                b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(8)))]));
        const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(3), clipY: true,
            key: 35, children: rows));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
            clipY: true, key: 36, children: [list])));
        const steps = revealSteps(tree, layout(tree), 212);
        assert(steps.length == 1 && steps[0].key == 36 && steps[0].dy == 2, "the outer one");
    }
    {
        // Outer shows columns [0, 6), inner [2, 5); the control spans
        // [2, 10). What the inner one shows already fits the outer one.
        auto b = Builder();
        const wide = b.add(Widget(kind: WidgetKind.text, text: "abcdefgh", hitId: 30,
            focusable: true, width: SizeSpec.fixed(8)));
        const inner = b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(3), clipX: true,
            key: 2, children: [wide]));
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.row, width: SizeSpec.fixed(6),
            clipX: true, key: 1, children: [b.add(Widget(kind: WidgetKind.text, text: "ab",
                width: SizeSpec.fixed(2))), inner])));
        assert(revealSteps(tree, layout(tree), 30).length == 0);
    }
    {
        // Two rows of height, both padding: the viewport shows no cell, on
        // either axis, so a control past its right edge asks for nothing.
        auto b = Builder();
        auto tree = b.finish(b.add(Widget(kind: WidgetKind.row, height: SizeSpec.fixed(2),
            width: SizeSpec.fixed(2), clipX: true, clipY: true, padding: Insets(1, 0, 1, 0),
            children: [b.add(Widget(kind: WidgetKind.text, text: "ab", width: SizeSpec.fixed(2))),
                b.add(Widget(kind: WidgetKind.text, text: "c", hitId: 50, focusable: true,
                    width: SizeSpec.fixed(1)))])));
        assert(revealSteps(tree, layout(tree), 50).length == 0);
    }
    {
        // A popup whose list scrolls; its trigger first in view, then
        // scrolled out of a one-row viewport, which hides the popup.
        WidgetTree treeWith(bool triggerFirst)
        {
            auto b = Builder();
            const list = b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
                clipY: true, key: 9, children: [b.add(Widget(kind: WidgetKind.text, text: "x")),
                    b.add(Widget(kind: WidgetKind.text, text: "y", hitId: 60, focusable: true))]));
            const popup = b.add(Widget(kind: WidgetKind.popup,
                overlay: OverlaySpec(focus: OverlayFocus.enter), children: [list]));
            const trigger = b.add(Widget(kind: WidgetKind.row, hitId: 5, focusable: true,
                children: [b.add(Widget(kind: WidgetKind.text, text: "menu")), popup]));
            const filler = b.add(Widget(kind: WidgetKind.text, text: "filler"));
            return b.finish(b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1),
                clipY: true, children: triggerFirst ? [trigger, filler] : [filler, trigger])));
        }
        auto shown = treeWith(true);
        const steps = revealSteps(shown, layout(shown), 60);
        assert(steps.length == 1 && steps[0].key == 9 && steps[0].dy == 1, "an open popup's list scrolls");
        auto hidden = treeWith(false);
        assert(revealSteps(hidden, layout(hidden), 60).length == 0, "a hidden one's does not");
    }
}

@("ui.focus.focusTargets.containingOverlayOwnsTheOrder")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    uint item(string t, size_t id)
        => b.add(Widget(kind: WidgetKind.text, text: t, hitId: id, focusable: true));
    const dlg = b.add(Widget(kind: WidgetKind.popup, overlay: OverlaySpec(focus: OverlayFocus.contain),
        children: [b.add(Widget(kind: WidgetKind.row, children: [item("ok", 31), item("cancel", 32)]))]));
    const page = b.add(Widget(kind: WidgetKind.row, children: [item("page", 1), dlg]));
    auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [page, item("more", 2)])));
    const order = focusTargets(tree, layout(tree));
    assert(order == [31, 32]);
    assert(FocusState(32).next(order).focused == 31, "Tab wraps inside it");
}

/// A modal overlay scopes the order whatever its focus (`MDL1`): Tab never
/// lands on what it blocks.
@("ui.focus.focusTargets.modalOverlayOwnsTheOrder")
@safe unittest
{
    import sparkles.ui.layout : layout;
    import sparkles.ui.overlay.arena : OverlaySpec;
    import sparkles.ui.widget : Builder, Widget, WidgetKind;

    auto b = Builder();
    uint item(string t, size_t id)
        => b.add(Widget(kind: WidgetKind.text, text: t, hitId: id, focusable: true));
    const hint = b.add(Widget(kind: WidgetKind.popup, overlay: OverlaySpec(modal: true),
        children: [b.add(Widget(kind: WidgetKind.text, text: "wait"))]));
    const page = b.add(Widget(kind: WidgetKind.row, children: [item("page", 1), hint]));
    auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [page, item("more", 2)])));
    assert(focusTargets(tree, layout(tree)).length == 0, "nothing beneath it takes focus");
}

/// Restoration is guarded (`MDL6`): focus returns to the trigger only if it
/// was still inside the closing overlay, or nowhere.
@("ui.focus.restoredFocus.onlyFromInside")
@safe pure nothrow @nogc
unittest
{
    static immutable size_t[2] inside = [21, 22];
    assert(restoredFocus(FocusState(22), inside[], 2).focused == 2);
    assert(restoredFocus(FocusState(0), inside[], 2).focused == 2);
    assert(restoredFocus(FocusState(7), inside[], 2).focused == 7,
        "the application moved it: the toolkit does not fight it");
}

/// A touch-opened overlay takes no initial focus (`MDL7`): no soft keyboard
/// eats the room it was just placed in.
@("ui.focus.takesInitialFocus.notOnTouch")
@safe pure nothrow @nogc
unittest
{
    import sparkles.input.capability : mousePointer, touchPointer;

    assert(takesInitialFocus(OverlayFocus.contain, true, mousePointer));
    assert(!takesInitialFocus(OverlayFocus.contain, true, touchPointer));
    assert(takesInitialFocus(OverlayFocus.contain, false, touchPointer), "a key opened it");
    assert(!takesInitialFocus(OverlayFocus.none, false, mousePointer));
}
