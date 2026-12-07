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
import sparkles.ui.widget : Visibility, WidgetTree;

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
    return orderUnder(tree, scope_, open);
}

private size_t[] orderUnder(in WidgetTree tree, uint root, scope const bool[] open)
    @safe pure nothrow
{

    static struct Splice
    {
        ptrdiff_t after; // index in `order` of the trigger; -1 = before all
        uint overlay;
    }

    size_t[] order;
    Splice[] splices;

    void walk(uint idx, ptrdiff_t trigger)
    {
        const node = tree.nodes[idx];
        if (node.visibility != Visibility.visible)
            return;
        if (node.focusable && node.hitId != 0)
        {
            order ~= node.hitId;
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
