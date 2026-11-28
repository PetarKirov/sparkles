/**
The builder core both prototypes share: the lazy-variadic, children-stack
builder of the lazy demo (`ui-api-demo-lazy/bench/src/lazystack.d`), grown
into something a widget library can stand on:

- **element types**: `box` (one element with Clay-style sub-config structs —
    `Lay` layout, `Scroll`, `Floating`, `border`, background, `Sem` semantics,
    `CustomLayout`, per-child `LayoutData`) and `text` (the one leaf that is
    measured and wraps), plus the `image` and `custom` (paint-only) escape
    hatches. The *hybrid* primitives (`Kind.toggle`, `textInput`,
    `scrollView`, `virtualList`) are core kinds too: every place the core
    dispatches on them is marked `HYBRID`.
- **a layout pass** after the build: fit sizes flow up at close (Clay's
    `CloseElement`), then `layout` runs top-down with the available size,
    resolving `fit`/`grow`/`fixed`/`percent`, height-for-width for text and
    custom layouts, scroll offsets, floating and anchored children, and calls a
    custom layout's `arrange` with its children's measured sizes.
- **after the frame**: paint (a draw list), hit testing, press routing,
    semantics, focus order, `find` by role and label, and an identity-keyed
    element store (scroll offsets, caret, last frame's bounds).

Views stay `@safe pure nothrow @nogc`; a layout or painter is a struct with
`static` functions, erased to `function` pointers over POD params copied into
the frame's arena.
*/
module uicore;

import core.interpolation : InterpolationFooter, InterpolationHeader;
import core.lifetime : emplace;
import std.traits : FunctionAttribute, functionAttributes, Parameters, ReturnType;

import sparkles.base.buffer : BoundedSink, InlineBuffer, UniqueBuffer;
import sparkles.base.text.enums : enumMemberName;
import sparkles.base.text.writers : writeText;

import rawbuf : RawBuffer, TextStore;
import fluid; // Q2

// ── forced named arguments ──────────────────────────────────────────────────

/// The sentinel in front of every attribute list, and again in front of
/// `children`, so a positional argument cannot fill `children` silently.
struct NamedOnly {}

// ── nodes, context, messages ────────────────────────────────────────────────

/// A handle to a node this frame built.
struct Node
{
    uint index = uint.max;

    /// An empty child: its argument position still counts.
    enum Node none = Node(uint.max - 1);

    bool isNone() const @safe pure nothrow @nogc => index == none.index;
    bool isSet() const @safe pure nothrow @nogc => index < none.index;
}

/// A child slot: a lazy subtree builder, `scope` so it allocates no closure.
alias ChildFn = Node delegate() @safe pure nothrow @nogc;

/// Semantic colour roles (the palette resolves them; never a colour here).
enum Slot : ubyte
{
    none, body, heading, dim, code, accent, controlOn, sunken, knob, border,
    surface, event, grid, caret, track, thumb
}

enum Density : ubyte { comfortable, compact }

/// Context pushed by an element and read by everything built inside it.
struct Env
{
    Density density;
    bool disabled;
    /// The theme's control height in cells (1 on a terminal, 2 on touch).
    ubyte controlRows = 1;

    EnvOverride withDensity(Density d) const @safe pure nothrow @nogc
        => EnvOverride(active: true, env: Env(density: d, disabled: disabled, controlRows: controlRows));
}

/// ditto
struct EnvOverride
{
    bool active;
    Env env;
}

/// An erased message: an index into the frame's message table.
struct MsgRef
{
    uint index = uint.max;
    bool isSet() const @safe pure nothrow @nogc => index != uint.max;
}

alias TextId = TextStore.Id;

package ulong fnv(scope const(char)[] s, ulong h = 0xcbf29ce484222325) @safe pure nothrow @nogc
{
    foreach (c; s)
    {
        h ^= c;
        h *= 0x100000001b3;
    }
    return h;
}

package ulong mix(ulong a, ulong b) @safe pure nothrow @nogc
{
    ulong h = a ^ (b + 0x9e3779b97f4a7c15 + (a << 6) + (a >> 2));
    h ^= h >> 31;
    h *= 0xbf58476d1ce4e5b9;
    return h ^ (h >> 29);
}

/// A type's identity for the message check.
enum ulong typeKey(T) = fnv(T.mangleof);

package enum uint none = uint.max;
private enum ulong keySalt = 0x9e3779b97f4a7c15; // Q9 fix: keeps key 0 off the unkeyed id

/// Q2:participation: the kind size-group members join.
enum ulong sizeGroupKind = fnv("Q2.sizeGroup");

/// Q9:B: `LayoutData.d` of a tracked B list whose rows `[a, a + kids)` feed
/// a retained height index of `b` rows, estimate `c`.
enum int indexRowsMagic = 0x1D3;

// ── element vocabulary ──────────────────────────────────────────────────────

enum Kind : ubyte
{
    box, text, image, custom, mapMsg, memo,
    // HYBRID: primitives kept for hot or semantically special widgets
    toggle, textInput, scrollView, virtualList,
}

/// How a box lays out its children.
enum Dir : ubyte
{
    column, /// top to bottom, `gap` between
    row,    /// left to right
    stack,  /// overlaid at the origin, aligned
    anchor, /// mechanism (d): each child at a fraction of the box (`anchorAt`)
}

enum SizeMode : ubyte { fit, grow, fixed, percent, group /* Q9:group */ }

/// One axis' sizing (LAY6's vocabulary, without min/max).
struct Sizing
{
    SizeMode mode;
    int value; // cells (fixed), percent, or grow weight

    static Sizing fit() @safe pure nothrow @nogc => Sizing(SizeMode.fit);
    static Sizing grow(int weight = 1) @safe pure nothrow @nogc => Sizing(SizeMode.grow, weight);
    static Sizing fixed(int cells) @safe pure nothrow @nogc => Sizing(SizeMode.fixed, cells);
    static Sizing percent(int p) @safe pure nothrow @nogc => Sizing(SizeMode.percent, p);
    /// Q9:group: the widest fit width among every element of size group `g` this frame.
    static Sizing group(int g) @safe pure nothrow @nogc => Sizing(SizeMode.group, g);
    /// Q2:len: a fixed size given as a length the layout evaluates (fluid, a token).
    static Sizing fixed(Len l) @safe pure nothrow @nogc => Sizing(SizeMode.fixed, 0, l);
    Len len; // Q2:len
}

enum Align : ubyte { start, center, end }

struct Pad
{
    ubyte l, t, r, b;
    static Pad all(ubyte n) @safe pure nothrow @nogc => Pad(n, n, n, n);
    static Pad xy(ubyte x, ubyte y) @safe pure nothrow @nogc => Pad(x, y, x, y);
}

/// A box's layout config (Clay's `Clay_LayoutConfig`).
struct Lay
{
    Dir dir;
    ushort gap;
    Pad pad;
    Sizing w, h;
    Align alignX, alignY;
    // Q2:len: lengths the layout evaluates (override `gap`/`pad` when set)
    Len gapL, padX, padY;
    /// Q2:container: a query container: `Basis.container` lengths inside resolve
    /// against its border-box width, and its own width does not depend on its
    /// content (CSS `container-type: inline-size`).
    bool container;
}

/// Clip and scroll per axis; the offset comes from the element store.
struct Scroll
{
    bool x, y;
    /// Q9:commit: the box's custom layout offsets its children itself (and
    /// commits any correction); the core applies no stored offset.
    bool layoutOffset;
    /// Q9:B: an offset the view computed at build (committed after layout).
    int setY = -1;
}

enum FloatTo : ubyte { parent, root }

/// Out of flow, at an offset from the parent's (or root's) origin.
struct Floating
{
    bool active;
    short x, y;
    short z;
    FloatTo to;
    /// Which edge of the parent `x` counts from (Clay's attach points, x only).
    Align attachX;
    /// Q9:overlay: placed by the post-flow solve against the parent (its
    /// anchor), emitted above the flow (AUT43/AUT44).
    bool overlay;
}

enum Role : ubyte
{
    none, group, text, heading, button, switch_, spinButton, textField,
    list, listItem, scrollArea, image, clock, timeline, calendar, event,
    tooltip, menu, menuItem, separator, toolbar, diagram // Q9
}

enum Checked : ubyte { none, off, on }

/// What assistive technology and tests see (`label` given here or merged).
struct Sem
{
    Role role;
    Checked checked;
    bool focusable;
    /// Take the label from the first text descendant (Flutter's
    /// `MergeSemantics`): a composite need not repeat its caption.
    bool merge;
    bool hasValue;
    int value;
}

/// Per-child data a parent's custom (or anchored) layout reads: Flutter's
/// `ParentData`/`LayoutId`, Compose's `parentData`, SwiftUI's `LayoutValueKey`.
struct LayoutData
{
    int a, b, c, d;
}

/// Anchored placement (mechanism d): the child's pivot (fractions of its own
/// size, ×10 000) at a fraction (×10 000) of the box's content.
LayoutData anchorAt(int fx, int fy, int pivotX = 5000, int pivotY = 5000) @safe pure nothrow @nogc
    => LayoutData(fx, fy, pivotX, pivotY);

// ── custom layouts and painters (mechanisms a and c) ────────────────────────

struct Size
{
    int w, h;
}

struct Rect
{
    int x, y, w, h;
    bool contains(int px, int py) const @safe pure nothrow @nogc
        => px >= x && py >= y && px < x + w && py < y + h;
}

/// The available size; `int.max` is unbounded.
struct Constraints
{
    int maxW = int.max, maxH = int.max;
    bool boundedW() const @safe pure nothrow @nogc => maxW != int.max;
}

/// One child as a custom layout sees it: measured (`fitW`/`fitH`, its
/// `data`) on the way in; `x`/`y` (relative to the content box) and `w`/`h`
/// (defaulting to the fit size) on the way out.
struct Child
{
    int fitW, fitH;
    LayoutData data;
    int x, y, w, h;
    bool hidden; // Q9:hide: out, not shown this frame (no paint, hit, semantics, focus)
    short z;     // Q9:z: out, > 0 paints (and hits) above its siblings
}

/// Q2:baseline: what `measure` returns — a size and, optionally, the first
/// baseline (from the top of the content box; −1: none, synthesised from the
/// bottom edge).
struct Measured
{
    int w, h;
    int baseline = -1;
}

/// Q2:intrinsic: which intrinsic width a layout is asked for.
enum Intrinsic : ubyte { minContent, maxContent }

alias MeasureFn = Measured function(scope const(void)[] params, Constraints c,
    scope const(Child)[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc; // Q9:ctx, Q2:baseline
alias IntrinsicFn = int function(scope const(void)[] params, Intrinsic which,
    scope const(Child)[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc; // Q2:intrinsic
alias ArrangeFn = void function(scope const(void)[] params, Size inner,
    scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc;
alias PaintFn = void function(scope const(void)[] params, Rect rect,
    ref DrawList list, scope ref const PaintCtx ctx) @safe pure nothrow @nogc; // Q9:paintctx
alias BuildFn = Node function(ref Ui ui, scope const(void)[] params, Size avail)
    @safe pure nothrow @nogc;

/// A box's custom layout: erased functions plus its params in the arena.
struct CustomLayout
{
    MeasureFn measure;
    ArrangeFn arrange;
    uint params = none, paramsLen;
    IntrinsicFn intrinsic; // Q2:intrinsic
    ulong kind;            // Q2:participation: typeKey of the params type
    ulong hostKind;        // Q2:participation: the kind of ancestor this one joins (0: none)
    bool rawKids;          // Q2: `Child.fitW/fitH` may be provisional; the layout queries
    bool active() const @safe pure nothrow @nogc => arrange !is null;
}

/// Q2:participation: an opaque handle to an element of this frame, for a
/// layout that sizes its participants' children (subgrid).
struct Elem
{
    uint n = uint.max;
}

/// A paint-only leaf's painter.
struct Painter
{
    PaintFn paint;
    uint params = none, paramsLen;
}

/// Q9:laidout: what a layout may learn about an element laid out earlier in
/// this frame (an ancestor, an earlier sibling's subtree, every flow element
/// once the overlay phase runs). `known` is false for anything not yet placed.
struct LaidOut
{
    bool known;
    Rect rect;
    bool hidden, truncated;
    int result; // what that element's own `arrange` published (`setResult`)
}

/// What `arrange` may ask the core while it runs.
struct LayoutCtx
{
    private Ui* ui;
    private const(uint)[] kidNodes;
    private uint self = none; // Q9: the box whose layout is running

    /// The height child `i` needs at width `w` (height-for-width, LAY4).
    int heightFor(size_t i, int w) scope @safe pure nothrow @nogc => ui.heightFor(kidNodes[i], w);

    /// Scratch ints, valid until `arrange` returns. One call per `arrange`.
    int[] ints(size_t n) return scope @safe pure nothrow @nogc => ui.scratchInts(n);

    // ── Q9:ctx (A's additions) ──────────────────────────────────────────────

    /// Q9:result: publish one int about this layout's decision (how many
    /// toolbar items fit) for layouts that run later this frame.
    void setResult(int v) scope @safe pure nothrow @nogc { if (self != none) ui.nodes[self].result = v; }

    /// Q9:laidout: an element laid out earlier this frame, by identity.
    LaidOut laidOut(ulong id) scope @safe pure nothrow @nogc => ui.laidOut(id);

    /// Q9:laidout: the identity of child `i` (to publish, or to key rows).
    ulong idOf(size_t i) scope @safe pure nothrow @nogc => ui.nodes[kidNodes[i]].id;
    ulong keyOf(size_t i) scope @safe pure nothrow @nogc => ui.nodes[kidNodes[i]].key;
    ulong selfId() scope @safe pure nothrow @nogc => ui.nodes[self].id;

    /// Q9:commit: correct this element's own scroll state; the host commits
    /// it after layout, so the next frame's build reads what this frame showed.
    void commitScroll(int scrollY) scope @safe pure nothrow @nogc
        => ui.queueWrite(StateWrite(ui.nodes[self].id, StateField.scrollY, scrollY));
    void commitAnchor(ulong key, int index, int offset) scope @safe pure nothrow @nogc
    {
        ui.queueWrite(StateWrite(ui.nodes[self].id, StateField.anchorKey, cast(long) key));
        ui.queueWrite(StateWrite(ui.nodes[self].id, StateField.anchorIdx, index));
        ui.queueWrite(StateWrite(ui.nodes[self].id, StateField.anchorOff, offset));
    }
    void commitRevealed(ulong key) scope @safe pure nothrow @nogc
        => ui.queueWrite(StateWrite(ui.nodes[self].id, StateField.revealed, cast(long) key));

    /// Q9:index: this element's retained height index (UI-Q3), sized to
    /// `count` rows with `estimate` for an unmeasured row. Core-owned:
    /// components never see it.
    HeightIndex* heightIndex(int count, int estimate) scope @safe pure nothrow @nogc
        => ui.indexFor(ui.nodes[self].id, count, estimate);

    // ── Q2 (UI-Q9 Q2's additions) ───────────────────────────────────────────

    /// Q2:intrinsic: child `i`'s min-/max-content width (cached per frame).
    int minContent(size_t i) scope @safe pure nothrow @nogc => ui.intrinsicW(kidNodes[i], true);
    int maxContent(size_t i) scope @safe pure nothrow @nogc => ui.intrinsicW(kidNodes[i], false);
    /// Q2:baseline: child `i`'s first baseline at width `w` (from its top).
    int baselineFor(size_t i, int w) scope @safe pure nothrow @nogc => ui.baselineFor(kidNodes[i], w);

    /// Q2:len: a length in this layout's params, resolved against this box's
    /// basis (its nearest container, or the surface), in whole units.
    int resolve(in Len l) scope @safe pure nothrow @nogc => ui.resolveLen(self, l);
    /// ditto, ×64 (fluid tracks keep their fraction until rounding).
    int resolve64(in Len l) scope @safe pure nothrow @nogc => ui.resolveLen64(self, l);
    /// The basis width `Basis.container` lengths of this box resolve against.
    int basisW() scope @safe pure nothrow @nogc => ui.basisWidth(self);
    /// Whether this box's height is definite (not `fit`): CSS definiteness.
    bool heightDefinite() scope @safe pure nothrow @nogc => ui.nodes[self].hMode != SizeMode.fit;
    /// The rounding rule of this backend's integer geometry.
    Rounding rounding() scope @safe pure nothrow @nogc => ui.rounding;

    /// Q2:scratch: stack scratch, valid until this `measure`/`arrange` returns
    /// (re-entrant: a nested measure stacks above it).
    /// (Not `scope`-returning: the memory is the core's and outlives the call
    /// by contract — the one `@trusted` promise a layout author relies on.)
    T[] alloc(T)(size_t n) scope @trusted pure nothrow @nogc => (cast(Ui*) ui).scratchStack.alloc!T(n);

    // Q2:participation: handles, so a host can size its participants' children.
    Elem selfElem() scope @safe pure nothrow @nogc => Elem(self);
    Elem kid(size_t i) scope @safe pure nothrow @nogc => Elem(kidNodes[i]);
    size_t countOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].childCount;
    Elem kidOf(Elem e, size_t j) scope @safe pure nothrow @nogc => Elem(ui.kids[ui.nodes[e.n].kidStart + j]);
    bool floatingOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].floating;
    LayoutData dataOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].data;
    int minContentOf(Elem e) scope @safe pure nothrow @nogc => ui.intrinsicW(e.n, true);
    int maxContentOf(Elem e) scope @safe pure nothrow @nogc => ui.intrinsicW(e.n, false);
    int heightForOf(Elem e, int w) scope @safe pure nothrow @nogc => ui.heightFor(e.n, w);
    int baselineOf(Elem e, int w) scope @safe pure nothrow @nogc => ui.baselineFor(e.n, w);
    /// A fixed width (`Sizing.fixed`), or −1.
    int fixedWOf(Elem e) scope @safe pure nothrow @nogc
        => ui.nodes[e.n].wMode == SizeMode.fixed ? ui.nodes[e.n].wValue : -1;
    int fixedHOf(Elem e) scope @safe pure nothrow @nogc
        => ui.nodes[e.n].hMode == SizeMode.fixed ? ui.nodes[e.n].hValue : -1;
    /// Padding plus border on each side.
    Pad insetOf(Elem e) scope @safe pure nothrow @nogc
    {
        const r = ui.nodes[e.n];
        return Pad(cast(ubyte) (r.pad.l + r.border), cast(ubyte) (r.pad.t + r.border),
            cast(ubyte) (r.pad.r + r.border), cast(ubyte) (r.pad.b + r.border));
    }
    /// Whether `e` joined `host` (it declared `hostKind` = host's kind and `host` is its nearest such ancestor).
    bool participantOf(Elem e, Elem host) scope @safe pure nothrow @nogc => ui.nodes[e.n].host == host.n;
    /// The layout params of `e` if its layout is a `P`, else null.
    const(P)* paramsOf(P)(Elem e) scope @trusted pure nothrow @nogc // the frame arena: valid all frame
        => cast(const(P)*) ui.paramsPtr(e.n, typeKey!P);
    /// Establishes `e`'s layout context at border-box width `outerW` before
    /// its children are queried: a container re-resolves its lengths.
    void enter(Elem e, int outerW) scope @safe pure nothrow @nogc => ui.rebase(e.n, outerW);
    /// Hands participant `e` data for its own layout (subgrid: the resolved
    /// track lines). Changed data invalidates `e`'s subtree caches.
    void publish(Elem e, scope const(int)[] data) scope @safe pure nothrow @nogc => ui.publish(e.n, data);
    /// What this box's host published to it (empty when none).
    const(int)[] fromHost() return scope @safe pure nothrow @nogc => ui.published(self);
}

/// Q9:paintctx: a painter runs after the whole frame is laid out, so it may
/// read any element's final rectangle.
struct PaintCtx
{
    private const(Ui)* ui;
    Rect rectOf(ulong id) const scope @safe pure nothrow @nogc => ui.rectById(id);
}

private const(T)* viewAs(T)(return scope const(void)[] bytes) @trusted
{
    assert(bytes.length == T.sizeof, "params of another type");
    return cast(const(T)*) bytes.ptr;
}

private Measured measureThunk(L)(scope const(void)[] p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
{
    static if (Parameters!(L.measure).length == 4) // Q9:ctx
        const m = L.measure(*viewAs!L(p), c, kids, ctx);
    else
        const m = L.measure(*viewAs!L(p), c, kids);
    static if (is(typeof(m) : const Measured)) // Q2:baseline
        return m;
    else
        return Measured(m.w, m.h);
}

private int intrinsicThunk(L)(scope const(void)[] p, Intrinsic which, scope const(Child)[] kids,
    scope ref LayoutCtx ctx) => L.intrinsic(*viewAs!L(p), which, kids, ctx); // Q2:intrinsic

private void arrangeThunk(L)(scope const(void)[] p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
    => L.arrange(*viewAs!L(p), inner, kids, ctx);

private void paintThunk(P)(scope const(void)[] p, Rect r, ref DrawList list, scope ref const PaintCtx ctx)
{
    static if (Parameters!(P.paint).length == 4) // Q9:paintctx
        P.paint(*viewAs!P(p), r, list, ctx);
    else
        P.paint(*viewAs!P(p), r, list);
}

private Node buildThunk(alias fn, P)(ref Ui ui, scope const(void)[] p, Size avail)
    => fn(ui, *viewAs!P(p), avail);

/**
A layout is a POD struct with `static void arrange(in L, Size inner, scope
Child[] kids, ref LayoutCtx)` and, optionally, `static Size measure(in L,
Constraints, scope const(Child)[] kids)` (design by introspection: without
it the box fills what it is given, Flutter's `getSize => constraints.biggest`).
*/
CustomLayout layout(L)(ref Ui ui, in L params)
{
    static assert(__traits(isPOD, L), "a layout's params are plain data: they are copied as bytes");
    CustomLayout c;
    static if (__traits(hasMember, L, "measure"))
        c.measure = &measureThunk!L;
    c.arrange = &arrangeThunk!L;
    c.params = ui.keep(params);
    c.paramsLen = L.sizeof;
    c.kind = typeKey!L; // Q2:participation
    static if (__traits(hasMember, L, "intrinsic"))
        c.intrinsic = &intrinsicThunk!L;
    static if (__traits(hasMember, L, "Host"))
        if (L.participates(params))
            c.hostKind = typeKey!(L.Host);
    static if (__traits(hasMember, L, "rawKids"))
        c.rawKids = L.rawKids;
    return c;
}

/// A painter is a POD struct with `static void paint(in P, Rect, ref DrawList)`.
Painter painter(P)(ref Ui ui, in P params)
{
    static assert(__traits(isPOD, P), "a painter's params are plain data");
    return Painter(&paintThunk!P, ui.keep(params), P.sizeof);
}

// ── paint output ────────────────────────────────────────────────────────────

enum OpKind : ubyte { rect, frame, text, line, image, clipPush, clipPop, caret }

struct DrawOp
{
    OpKind kind;
    Slot slot;
    int x, y, w, h;   // rect; a line's start is (x, y), its end (w, h)
    TextId text;
    uint node = none;
    string lit;       // a painter's static text (mechanism c has no text store)
    bool ellipsis;    // Q9:trunc: the text is cut, end it with "…"
    ubyte alpha = 255; // Q9:anim: an exiting element fades
}

/// The frame's draw commands (a display list), in paint order.
struct DrawList
{
    RawBuffer!DrawOp ops;
    @disable this(this);

    void rect(Rect r, Slot s, uint node = none) @safe pure nothrow @nogc
        { ops ~= DrawOp(OpKind.rect, s, r.x, r.y, r.w, r.h, node: node); }
    void frame(Rect r, Slot s, uint node = none) @safe pure nothrow @nogc
        { ops ~= DrawOp(OpKind.frame, s, r.x, r.y, r.w, r.h, node: node); }
    void line(int x0, int y0, int x1, int y1, Slot s) @safe pure nothrow @nogc
        { ops ~= DrawOp(OpKind.line, s, x0, y0, x1, y1); }
    void clear() @safe pure nothrow @nogc { ops.clear(); }
    size_t length() const @safe pure nothrow @nogc => ops.length;
}

// ── the element store (host-owned interaction state, by identity) ───────────

/// Per-element state that outlives a frame (WGT5): what the view reads while
/// building, and what the host writes back after layout.
struct ElemState
{
    int scrollX, scrollY;
    int caret = -1;
    bool focused;
    int lastW, lastH;      // last frame's laid-out size
    int contentW, contentH; // last frame's scrolled content extent

    // ── Q9: interaction state (A may read these at build) ──
    bool hover, open, pressed;
    int pointerX = -1, pointerY = -1; // the host's last pointer position over it
    bool dragging;
    ulong anchorKey;   // scroll anchor: the row key at the top of the viewport…
    int anchorIdx;     // …its index when it was last seen…
    int anchorOff;     // …and how far the viewport's top is into it
    ulong revealed;    // the selection a list last scrolled into view

    // ── Q9:B: lagged geometry (only B reads these at build) ──
    int lastX, lastY;
    int naturalH;      // a text's wrapped height at its width, before clamping
    bool truncated;
    int result;
}

/// Q9:commit: one store field a layout corrects for its own element.
enum StateField : ubyte { scrollY, anchorKey, anchorIdx, anchorOff, revealed }

/// ditto
struct StateWrite
{
    ulong id;
    StateField field;
    long value;
}

/**
Q9:index: a retained per-list height index (UI-Q3): each row's measured
height, 0 while unmeasured (counted as `estimate`), with a Fenwick tree for
`O(log n)` prefix sums. Owned by the core, keyed by the list's identity;
written by that list's `arrange` with this frame's measurements.
*/
struct HeightIndex
{
    private RawBuffer!int known;
    private RawBuffer!int tree; // 1-based Fenwick over effective heights
    int estimate = 1;
    int measured;
    @disable this(this);

    int count() const @safe pure nothrow @nogc => cast(int) known.length;

    void resize(int n, int est) @safe pure nothrow @nogc
    {
        if (n == count && est == estimate)
            return;
        known.clear();
        tree.clear();
        cast(void) known.extend(n);
        cast(void) tree.extend(n + 1);
        known[][] = 0;
        tree[][] = 0;
        estimate = est;
        measured = 0;
        foreach (i; 0 .. n)
            add(i, est);
    }

    private void add(int i, int delta) @safe pure nothrow @nogc
    {
        for (int k = i + 1; k <= count; k += k & -k)
            tree[k] += delta;
    }

    int height(int i) const @safe pure nothrow @nogc => known[i] ? known[i] : estimate;
    bool isKnown(int i) const @safe pure nothrow @nogc => known[i] != 0;

    void set(int i, int h) @safe pure nothrow @nogc
    {
        assert(h > 0, "a row is at least one cell");
        if (!known[i])
            measured++;
        add(i, h - height(i));
        known[i] = h;
    }

    /// The sum of rows `[0, i)`.
    int prefix(int i) const @safe pure nothrow @nogc
    {
        int s;
        for (int k = i; k > 0; k -= k & -k)
            s += tree[k];
        return s;
    }

    int total() const @safe pure nothrow @nogc => prefix(count);

    /// The row containing offset `y` (and `y` into it).
    int rowAt(int y, out int into) const @safe pure nothrow @nogc
    {
        int pos, rem = y;
        int step = 1;
        while (step * 2 <= count)
            step *= 2;
        for (; step; step /= 2)
            if (pos + step <= count && tree[pos + step] <= rem)
            {
                pos += step;
                rem -= tree[pos];
            }
        into = rem;
        return pos < count ? pos : count - 1;
    }
}

/// An open-addressing map id → `ElemState`; a stub of the real store.
struct ElementStore
{
    private static struct Entry { ulong id; ElemState state; }
    private RawBuffer!Entry entries;
    private size_t used;
    @disable this(this);

    ElemState get(ulong id) const @safe pure nothrow @nogc
    {
        if (entries.length == 0)
            return ElemState.init;
        const mask = entries.length - 1;
        for (size_t i = id & mask;; i = (i + 1) & mask)
        {
            if (entries[i].id == id)
                return entries[i].state;
            if (entries[i].id == 0)
                return ElemState.init;
        }
    }

    ref ElemState put(ulong id) return @safe pure nothrow @nogc
    {
        assert(id != 0, "id 0 is the empty slot");
        if ((used + 1) * 2 > entries.length)
            rehash(entries.length ? entries.length * 2 : 64);
        const mask = entries.length - 1;
        size_t i = id & mask;
        for (; entries[i].id != 0 && entries[i].id != id; i = (i + 1) & mask) {}
        if (entries[i].id == 0)
        {
            entries[i].id = id;
            used++;
        }
        return entries[i].state;
    }

    private void rehash(size_t n) @safe pure nothrow @nogc
    {
        RawBuffer!Entry old;
        foreach (ref e; entries[])
            old ~= e;
        entries.clear();
        cast(void) entries.extend(n);
        used = 0;
        foreach (ref e; old[])
            if (e.id != 0)
                put(e.id) = e.state;
    }
}

// ── Q9:anim: core-retained animation state ──────────────────────────────────

/**
FLIP and exit animation, owned by the core and keyed by an element's
`animKey` (a stable key that survives a reparent, unlike positional
identity). It is the one place the core keeps last frame's *geometry*: the
rectangle each animated element was painted at, and the draw commands of
each exit-animated one, so that an element that moved animates from where it
was and one that unmounted keeps painting while it fades. Components never
read any of it.
*/
struct AnimStore
{
    int duration = 200; // ms

    private static struct Entry { ulong key; Rect from, to; int start = -1; }
    private static struct Snap { ulong key; uint opStart, opLen; int start; }
    private RawBuffer!Entry entries;
    private RawBuffer!Snap[2] cand;     // this and last frame's exit snapshots
    private RawBuffer!DrawOp[2] candOps;
    private RawBuffer!char[2] candText;
    private int cur;
    private RawBuffer!Snap ghosts;
    private RawBuffer!DrawOp ghostOps;
    private RawBuffer!char ghostText;
    private RawBuffer!ulong present;
    @disable this(this);

    size_t liveGhosts(int now) const @safe pure nothrow @nogc
    {
        size_t n;
        foreach (ref g; ghosts[])
            n += now - g.start < duration;
        return n;
    }

    private static Rect lerp(Rect a, Rect b, int dt, int dur) @safe pure nothrow @nogc
        => Rect(a.x + (b.x - a.x) * dt / dur, a.y + (b.y - a.y) * dt / dur,
            a.w + (b.w - a.w) * dt / dur, a.h + (b.h - a.h) * dt / dur);

    /// Before a frame paints: last frame's exit snapshots whose key this
    /// frame lacks become ghosts, starting now.
    package void beginPaint(ref const Ui ui, int now) @safe pure nothrow @nogc
    {
        present.clear();
        foreach (ref r; ui.nodes[])
            if (r.animExit && !r.hidden)
                present ~= r.animKey;
        if (ghosts.length && liveGhosts(now) == 0)
        {
            ghosts.clear();
            ghostOps.clear();
            ghostText.clear();
        }
        foreach (ref s; cand[cur][])
        {
            bool still;
            foreach (k; present[])
                still = still || k == s.key;
            if (still)
                continue;
            const at = cast(uint) ghostOps.length;
            foreach (op; candOps[cur][s.opStart .. s.opStart + s.opLen])
            {
                if (op.text.isSet)
                {
                    const t = cast(uint) ghostText.length;
                    ghostText ~= candText[cur][op.text.start .. op.text.start + op.text.length];
                    op.text = TextId(t, op.text.length);
                }
                ghostOps ~= op;
            }
            ghosts ~= Snap(s.key, at, s.opLen, now);
        }
        cur ^= 1;
        cand[cur].clear();
        candOps[cur].clear();
        candText[cur].clear();
    }

    /// After an animated element painted its subtree into `list[opStart .. $]`.
    package void painted(ulong key, bool exit, Rect rect, ref DrawList list, size_t opStart, int now,
        ref const TextStore texts) @safe pure nothrow @nogc
    {
        size_t i;
        for (; i < entries.length && entries[i].key != key; i++) {}
        if (i == entries.length)
            entries ~= Entry(key, rect, rect, -1);
        ref e = entries[i];
        const running = e.start >= 0 && now - e.start < duration;
        if (e.to != rect) // it moved (or resized): FLIP from where it is drawn now
        {
            e.from = running ? lerp(e.from, e.to, now - e.start, duration) : e.to;
            e.to = rect;
            e.start = now;
        }
        if (e.start >= 0 && now - e.start < duration)
        {
            const at = lerp(e.from, e.to, now - e.start, duration);
            const dx = at.x - rect.x, dy = at.y - rect.y;
            foreach (ref op; list.ops[][opStart .. $])
            {
                op.x += dx;
                op.y += dy;
                if (op.kind == OpKind.line)
                {
                    op.w += dx;
                    op.h += dy;
                }
            }
        }
        if (exit)
        {
            const at = cast(uint) candOps[cur].length;
            foreach (op; list.ops[][opStart .. $])
            {
                if (op.text.isSet)
                {
                    const t = cast(uint) candText[cur].length;
                    candText[cur] ~= texts[op.text];
                    op.text = TextId(t, op.text.length);
                }
                op.node = none; // a ghost is no element: no hit target, no key target (AUT45)
                candOps[cur] ~= op;
            }
            cand[cur] ~= Snap(key, at, cast(uint) (list.length - opStart), 0);
        }
    }

    /// The fading ghosts, above everything (their text from the ghost store).
    package void paintGhosts(ref DrawList list, int now) @trusted pure nothrow @nogc
    {
        foreach (ref g; ghosts[])
        {
            const dt = now - g.start;
            if (dt >= duration)
                continue;
            foreach (op; ghostOps[g.opStart .. g.opStart + g.opLen])
            {
                if (op.text.isSet)
                {
                    op.lit = cast(string) ghostText[op.text.start .. op.text.start + op.text.length];
                    op.text = TextId.init;
                }
                op.alpha = cast(ubyte) (255 - 255 * dt / duration);
                list.ops ~= op;
            }
        }
    }
}

// ── records ─────────────────────────────────────────────────────────────────

/// One element, appended once at open and finished at close (fit size,
/// children), then given its rectangle by `layout`.
struct NodeRec
{
    Kind kind;
    Dir dir;
    Align alignX, alignY;
    SizeMode wMode, hMode;
    Role role;
    Checked checked;
    Slot slot;
    bool paintBg, clipX, clipY, focusable, mergeSem, floating, keyed, hasValue;
    ubyte border;
    FloatTo floatTo;
    Align attachX;
    ushort gap;
    Pad pad;
    int wValue, hValue;
    uint parent = none;
    uint kidStart, childCount; // `kids[kidStart .. kidStart + childCount]`
    uint position;
    ulong key, id;
    TextId text, label;
    MsgRef msg;
    int value;          // semantics value; a toggle's state; a list's row count
    short floatX, floatY, z;
    uint ext = none;    // index into `exts`
    LayoutData data;    // read by the parent's layout
    int caret = -1;
    Env env;            // the env this element's children see
    uint fitW, fitH;    // intrinsic size, at close
    int x, y, w, h;     // from `layout`, absolute
    int scrollX, scrollY; // from the element store, at build
    int contentW, contentH; // from `layout`, scroll extent
    // Q9
    bool hidden;      // Q9:hide: an `arrange` hid it this frame
    bool overlay;     // Q9:overlay
    bool placed;      // Q9:laidout: its rectangle is final
    bool truncated;   // Q9:trunc: a text cut short of its fit
    bool track;       // Q9:B: commit its rect to the store (what `ui.last` reads)
    bool animExit;    // Q9:anim: keep painting it after it unmounts
    short zOrder;     // Q9:z
    int result;       // Q9:result
    ulong animKey;    // Q9:anim: the FLIP/exit identity (survives a reparent)
    // Q2
    uint end;            // Q2: one past the last node of this subtree (pre-order range)
    uint basisNode = none; // Q2:container: the nearest container, itself included
    uint lens = none;    // Q2:len: index into `lensTab` (lengths to resolve, a text's hash)
    uint host = none;    // Q2:participation: the host this element joined
    uint pub = none;     // Q2:participation: index into `pubs` (what its host published)
    int basisW = -1;     // Q2:container: the width its lengths were last resolved at
    int font64;          // Q2:len: a text's resolved size (×64, quantised); 0 on a terminal
    bool container;      // Q2:container
    bool provisional;           // Q2: fit size at close is provisional (container lengths, groups below)
    bool words;          // Q2: a text wraps at spaces (min-content = longest word)
    bool sizeScope;      // Q2:participation: hosts size groups
    bool nowrap;         // Q2: a one-line text (its height is one line at its size)
}

/// Q2:len: an element's lengths, kept until layout resolves them.
struct LenRec
{
    Len w, gap, padX, padY, size;
    ulong textHash; // a text's content hash: the shaping cache's key
}

/// Q2:intrinsic: one element's per-frame measure cache (`LAY13`'s
/// `(node, axis, forSize)` key): both intrinsic widths and two
/// height-for-width entries with their first baselines.
struct ICache
{
    int minC = -1, maxC = -1;
    int w0 = -1, h0, b0 = -2, w1 = -1, h1, b1 = -2;
    ubyte next;
}

/// Q2:participation: an element that joined an ancestor of some kind.
struct PartRec
{
    uint host, node;
    ulong kind;
    int key;
}

/// Q2: per-frame counters of the intrinsic machinery.
struct LayoutStats
{
    ulong minQ, maxQ, heightQ, baseQ;   // queries
    ulong minC, maxC, heightC;          // computed (cache misses)
    ulong measures, rebases, publishes, invalidations, lensResolved;
}

/// Q2: the frame's surface, known before the build (so breakpoints and
/// surface-relative lengths resolve at build).
struct Surface
{
    int w, h;
    Backend backend;
}

/**
Q2: the text shaping cache, retained across frames: `(text hash, size)` →
measured extents. Shaping is what a real backend pays per miss; the hit rate
under a resize sweep is what quantising sizes protects.
*/
struct ShapeCache
{
    static struct Ext
    {
        int chars, longestWord; // what "shaping" produced (advances are per code point here)
    }
    private static struct Entry { ulong key; Ext ext; uint frame; }
    private RawBuffer!Entry entries;
    private size_t used;
    ulong hits, misses;
    /// Lookups of a key not yet used this frame (what a backend that keeps
    /// shaped runs per frame would ask its cache for).
    ulong firstUses;
    uint frame;
    @disable this(this);

    size_t length() const @safe pure nothrow @nogc => used;

    void clear() @safe pure nothrow @nogc
    {
        entries.clear();
        used = 0;
        hits = misses = firstUses = 0;
    }

    Ext get(ulong key, scope const(char)[] text) @safe pure nothrow @nogc
    {
        if (key == 0)
            key = 1;
        if (entries.length)
        {
            const mask = entries.length - 1;
            for (size_t i = key & mask; entries[i].key != 0; i = (i + 1) & mask)
                if (entries[i].key == key)
                {
                    hits++;
                    if (entries[i].frame != frame)
                    {
                        entries[i].frame = frame;
                        firstUses++;
                    }
                    return entries[i].ext;
                }
        }
        misses++;
        firstUses++;
        Ext e;
        int word;
        foreach (c; text)
        {
            if ((c & 0xC0) == 0x80)
                continue;
            e.chars++;
            word = c == ' ' ? 0 : word + 1;
            if (word > e.longestWord)
                e.longestWord = word;
        }
        put(key, e);
        return e;
    }

    private void put(ulong key, Ext e) @safe pure nothrow @nogc
    {
        if ((used + 1) * 2 > entries.length)
            rehash(entries.length ? entries.length * 2 : 256);
        const mask = entries.length - 1;
        size_t i = key & mask;
        for (; entries[i].key != 0; i = (i + 1) & mask) {}
        entries[i] = Entry(key, e, frame);
        used++;
    }

    private void rehash(size_t n) @safe pure nothrow @nogc
    {
        RawBuffer!Entry old;
        foreach (ref e; entries[])
            old ~= e;
        entries.clear();
        cast(void) entries.extend(n);
        used = 0;
        foreach (ref e; old[])
            if (e.key != 0)
                put(e.key, e.ext);
    }
}

/// Q2:scratch: a non-moving stack of 1 MiB chunks, retained across frames.
struct ScratchStack
{
    private enum chunk = 1 << 20;
    private RawBuffer!(ubyte*) chunks;
    private size_t cur, at;
    @disable this(this);

    ~this() @trusted pure nothrow @nogc
    {
        import core.memory : pureFree;
        foreach (p; chunks[])
            pureFree(p);
    }

    struct Mark { size_t cur, at; }
    Mark mark() const @safe pure nothrow @nogc => Mark(cur, at);
    void release(Mark m) @safe pure nothrow @nogc { cur = m.cur; at = m.at; }

    T[] alloc(T)(size_t n) @trusted pure nothrow @nogc
    {
        import core.memory : pureMalloc;
        const bytes = (n * T.sizeof + 15) & ~cast(size_t) 15;
        assert(bytes <= chunk, "scratch request too large");
        if (chunks.length == 0)
            chunks ~= cast(ubyte*) pureMalloc(chunk);
        if (at + bytes > chunk)
        {
            cur++;
            at = 0;
            if (cur == chunks.length)
                chunks ~= cast(ubyte*) pureMalloc(chunk);
        }
        auto p = cast(T*) (chunks[cur] + at);
        at += bytes;
        auto r = p[0 .. n];
        foreach (ref e; r)
            e = T.init;
        return r;
    }
}

private struct MapRec
{
    ulong from, to;
    ApplyThunk apply;
}

private alias ApplyThunk = void function(scope const(void)* from, scope void* to) @system;

/// A node's out-of-line extras: custom layout, painter, `mapMsg`, `memo`,
/// `layoutBuilder`.
private struct ExtRec
{
    CustomLayout custom;
    Painter painter;
    MapRec map;
    ulong memoKey;
    BuildFn build;
    uint buildParams = none, buildParamsLen;
}

private struct MsgRec
{
    ulong typeKey;
    uint value = none, valueLen;
    ApplyThunk payload;
    ulong payloadKey;
}

private struct OpenRec
{
    uint node;
    uint pendingBase;
    ulong id;
    uint savedContainer = none; // Q2:container
}

private struct Pending
{
    uint node;
    uint w, h;
    bool floating;
}

private enum maxDepth = 64;

/**
The frame's builder. Heap-own it (`new Ui`) for big frames: its tables are
malloc'd, but the struct is passed `ref` and never copied.
*/
struct Ui
{
    private RawBuffer!NodeRec nodes;
    private RawBuffer!ExtRec exts;
    private RawBuffer!MsgRec msgs;
    private RawBuffer!ubyte arena;     // POD params and constant messages, 16-aligned
    private TextStore texts;
    private InlineBuffer!(char, 1024) scratch;
    private OpenRec[maxDepth] stack;
    private uint depth;
    private RawBuffer!Pending pending;
    private RawBuffer!uint kids;
    private RawBuffer!Child childScratch;   // the running `arrange`'s children
    private RawBuffer!Child[48] measureScratch; // Q9:ctx: one per nesting depth (a measure may ask heightFor)
    private uint measureDepth;
    uint maxMeasureDepth; // Q2: how deep measure recursed this frame
    private RawBuffer!int intScratch;
    private bool intsTaken;
    private Env currentEnv;
    private ulong msgKey, appMsgKey;
    private uint nextPos;
    private bool nextKeyed;
    private ulong nextKey;
    private bool building;
    /// Host-owned state, kept across `reset`.
    ElementStore store;

    // ── Q9 ──
    private RawBuffer!uint overlayQueue;   // Q9:overlay: in placement order
    private RawBuffer!StateWrite writes;   // Q9:commit
    private RawBuffer!uint idMap;          // Q9:laidout: id → node, built on first lookup
    private bool idMapBuilt;
    private int[16] groupMax;              // Q9:group
    private int surfaceW, surfaceH;        // Q9:overlay: the default boundary
    private static struct IndexEntry { ulong id; HeightIndex* index; }
    private RawBuffer!IndexEntry indexes;  // Q9:index: retained across frames
    private static struct LastRead { ulong id; ulong hash; bool index; }
    private RawBuffer!LastRead reads;      // Q9:B: what `last` returned, for settling
    /// Q9:anim: core-retained animation state (see `commitAnim`).
    AnimStore anim;

    // ── Q2 ──
    /// The surface the host is about to build for (set before `frame`).
    Surface surface;
    /// The frame's theme (tokens: type steps, space); null: none.
    const(Theme)* theme;
    /// Rounding of fractional track sizes to whole units.
    Rounding rounding = Rounding.edges;
    /// Whether intrinsic queries are cached (off: to measure what the cache saves).
    bool intrinsicCache = true;
    LayoutStats stats;
    /// Retained across frames: the backend's text shaping cache.
    ShapeCache shapes;
    package ScratchStack scratchStack;
    private RawBuffer!LenRec lensTab;
    private RawBuffer!ICache icache;
    private RawBuffer!PartRec parts;
    private static struct GroupVal { uint host; int key; int value; }
    private RawBuffer!GroupVal groupVals;
    private static struct PubRec { uint at, len; }
    private RawBuffer!PubRec pubs;
    private RawBuffer!int pubArena;
    private uint currentContainer = none;

    @disable this(this);

    /// The context the elements open around the caller resolved.
    Env env() const @safe pure nothrow @nogc => currentEnv;

    /// The app's message type.
    void expectMsg(Msg)() { appMsgKey = typeKey!Msg; }

    /// Formats an IES into the frame's scratch (valid until `reset`).
    const(char)[] fmt(Args...)(InterpolationHeader header, Args args,
        InterpolationFooter footer) return
    {
        const start = scratch.length;
        const fits = scratch.tryWrite((scope ref BoundedSink!char w) {
            w.writeText(header, args, footer);
        });
        assert(fits, "the frame's text scratch is full");
        return scratch[start .. scratch.length];
    }

    // ── the frame ──────────────────────────────────────────────────────────

    /// Builds the root view under `env`.
    Node frame(Env env, scope ChildFn[] root...) @safe pure nothrow @nogc
    {
        assert(root.length == 1, "a frame has one root view");
        currentEnv = env;
        msgKey = appMsgKey;
        building = true;
        const r = evalChild(0, root[0]);
        building = false;
        return r;
    }

    /// Drops the frame, keeping the storage and the element store.
    void reset() @safe pure nothrow @nogc
    {
        nodes.clear();
        exts.clear();
        msgs.clear();
        arena.clear();
        texts.clear();
        pending.clear();
        kids.clear();
        scratch.clear();
        depth = 0;
        overlayQueue.clear(); // Q9
        writes.clear();
        idMapBuilt = false;
        groupMax[] = 0;
        reads.clear();
        lensTab.clear(); // Q2
        shapes.frame++;
        icache.clear();
        parts.clear();
        groupVals.clear();
        pubs.clear();
        pubArena.clear();
        currentContainer = none;
        stats = LayoutStats.init;
        maxMeasureDepth = 0;
    }

    size_t nodeCount() const @safe pure nothrow @nogc => nodes.length;
    ref const(NodeRec) opIndex(Node n) const return @safe pure nothrow @nogc => nodes[n.index];
    const(uint)[] kidsOf(Node n) const return @safe pure nothrow @nogc
        => kids[nodes[n.index].kidStart .. nodes[n.index].kidStart + nodes[n.index].childCount];
    const(char)[] textOf(Node n) const return @safe pure nothrow @nogc => texts[nodes[n.index].text];
    Rect rectOf(Node n) const @safe pure nothrow @nogc
        => Rect(nodes[n.index].x, nodes[n.index].y, nodes[n.index].w, nodes[n.index].h);

    // ── building ───────────────────────────────────────────────────────────

    package TextId intern(scope const(char)[] s) @safe pure nothrow @nogc => texts.intern(s);

    /// The id the element about to open in the current slot will get: what
    /// a composite reads its element-store state by, before it opens.
    ulong peekId() const @safe pure nothrow @nogc
    {
        const parentId = depth ? stack[depth - 1].id : 0;
        return nextKeyed ? mix(mix(parentId, nextPos), nextKey + keySalt) : mix(parentId, nextPos);
    }

    /// The element-store state of the element about to open.
    ElemState peekState() const @safe pure nothrow @nogc => store.get(peekId);

    private Node evalChild(uint pos, scope ChildFn child) @safe pure nothrow @nogc
    {
        nextPos = pos;
        return child();
    }

    pragma(inline, true)
    private uint append(ref NodeRec rec, EnvOverride over, bool disabled, out ulong id) @safe pure nothrow @nogc
    {
        const self = cast(uint) nodes.length;
        rec.position = nextPos;
        rec.keyed = nextKeyed;
        rec.key = nextKey;
        rec.env = over.active ? over.env : currentEnv;
        rec.env.disabled = rec.env.disabled || currentEnv.disabled || disabled;
        ulong parentId;
        if (depth)
        {
            rec.parent = stack[depth - 1].node;
            parentId = stack[depth - 1].id;
        }
        // Q9 fix: `key | 1` made keys 0 and 1 collide
        id = rec.keyed ? mix(mix(parentId, rec.position), rec.key + keySalt) : mix(parentId, rec.position);
        rec.id = id;
        rec.basisNode = rec.container ? self : currentContainer; // Q2:container
        rec.end = self + 1;
        nodes ~= rec;
        return self;
    }

    // ── Q2: lengths, text metrics, containers ──────────────────────────────

    /// The basis width for node `n`'s `Basis.container` lengths: its nearest
    /// container's border-box width, once layout gave it one (until then, the
    /// surface: a provisional value only `lazy` nodes see).
    package int basisWidth(uint n) const @safe pure nothrow @nogc
    {
        const b = n < nodes.length ? nodes[n].basisNode : currentContainer;
        return b != none && nodes[b].basisW >= 0 ? nodes[b].basisW : surface.w;
    }

    private int basisFor(uint basisNode) const @safe pure nothrow @nogc
        => basisNode != none && basisNode < nodes.length && nodes[basisNode].basisW >= 0
            ? nodes[basisNode].basisW : surface.w;

    package int resolveLen64(uint n, in Len l) @safe pure nothrow @nogc
    {
        stats.lensResolved++;
        return fluid.resolve64(l, l.basis == Basis.container ? basisWidth(n) : surface.w, theme);
    }

    package int resolveLen(uint n, in Len l) @safe pure nothrow @nogc => roundLu(resolveLen64(n, l));

    /// Writes `rec`'s lengths, resolved against basis node `b`, into its
    /// fields; a text's size and its one-line height too.
    private void applyLens(ref NodeRec rec, uint b) @safe pure nothrow @nogc
    {
        if (rec.lens == none)
            return;
        const L = lensTab[rec.lens];
        int at(in Len l)
        {
            stats.lensResolved++;
            return fluid.resolve64(l, l.basis == Basis.container ? basisFor(b) : surface.w, theme);
        }
        if (L.w.isSet)
            rec.wValue = roundLu(at(L.w));
        if (L.gap.isSet)
            rec.gap = cast(ushort) roundLu(at(L.gap));
        if (L.padX.isSet)
            rec.pad.l = rec.pad.r = cast(ubyte) roundLu(at(L.padX));
        if (L.padY.isSet)
            rec.pad.t = rec.pad.b = cast(ubyte) roundLu(at(L.padY));
        if (rec.kind == Kind.text && surface.backend == Backend.gui)
        {
            const q = theme !is null ? theme.fontQuantum : lu / 4;
            rec.font64 = quantise(L.size.isSet ? at(L.size) : (theme !is null ? theme.typeMin[2] : 16 * lu), q);
            if (rec.nowrap)
                rec.hValue = lineH(rec);
        }
    }

    private bool lensDependOnContainer(in LenRec l) const @safe pure nothrow @nogc
        => l.w.dependsOnContainer || l.gap.dependsOnContainer || l.padX.dependsOnContainer
            || l.padY.dependsOnContainer || (l.size.dependsOnContainer && surface.backend == Backend.gui);

    package uint addLens(LenRec l) @safe pure nothrow @nogc
    {
        const at = cast(uint) lensTab.length;
        lensTab ~= l;
        return at;
    }

    // text metrics: a pixel backend advances ½ em per code point, a line is
    // 1.25 em, the baseline 0.8 em down; a terminal is one cell per code point.

    private ShapeCache.Ext shaped(ref const NodeRec r) @safe pure nothrow @nogc
    {
        const s = texts[r.text];
        if (surface.backend == Backend.gui && r.lens != none)
            return shapes.get(mix(lensTab[r.lens].textHash, r.font64), s);
        ShapeCache.Ext e;
        int word;
        foreach (c; s)
        {
            if ((c & 0xC0) == 0x80)
                continue;
            e.chars++;
            word = c == ' ' ? 0 : word + 1;
            if (word > e.longestWord)
                e.longestWord = word;
        }
        return e;
    }

    private int adv64(ref const NodeRec r) const @safe pure nothrow @nogc
        => surface.backend == Backend.gui && r.font64 > 0 ? r.font64 / 2 : lu;

    private int lineH(ref const NodeRec r) const @safe pure nothrow @nogc
        => surface.backend == Backend.gui && r.font64 > 0 ? roundLu(r.font64 * 5L / 4) : 1;

    private int ascent(ref const NodeRec r) const @safe pure nothrow @nogc
        => surface.backend == Backend.gui && r.font64 > 0 ? roundLu(r.font64 * 4L / 5) : 1;

    private int textMaxW(ref const NodeRec r) @safe pure nothrow @nogc
    {
        if (surface.backend != Backend.gui || r.font64 == 0)
            return cast(int) cells(texts[r.text]);
        return cast(int) ((shaped(r).chars * cast(long) adv64(r) + lu - 1) / lu);
    }

    private int textMinW(ref const NodeRec r) @safe pure nothrow @nogc
    {
        if (r.nowrap)
            return textMaxW(r);
        const e = shaped(r);
        const n = r.words ? e.longestWord : (e.chars ? 1 : 0);
        return cast(int) ((n * cast(long) adv64(r) + lu - 1) / lu);
    }

    /// Lines of text `r` at width `w`: greedy, at spaces (`words`) or anywhere.
    private int textLines(ref const NodeRec r, int w) @safe pure nothrow @nogc
    {
        const cpl = w <= 0 ? int.max : cast(int) (cast(long) w * lu / adv64(r));
        if (cpl <= 0)
            return shaped(r).chars;
        if (!r.words)
        {
            // a terminal fit text's fit width is its cell count: no rescan
            const chars = surface.backend != Backend.gui && r.wMode == SizeMode.fit && !r.provisional
                ? cast(int) r.fitW : shaped(r).chars;
            return chars == 0 ? 1 : (chars + cpl - 1) / cpl;
        }
        cast(void) shaped(r); // the extents come from the shaper either way
        int lines = 1, at, word;
        void endWord()
        {
            if (word == 0)
                return;
            if (at == 0)
                at = word;
            else if (at + 1 + word <= cpl)
                at += 1 + word;
            else
            {
                lines++;
                at = word;
            }
            while (at > cpl) // an over-long word breaks anywhere
            {
                lines++;
                at -= cpl;
            }
            word = 0;
        }
        foreach (c; texts[r.text])
        {
            if ((c & 0xC0) == 0x80)
                continue;
            if (c == ' ')
                endWord();
            else
                word++;
        }
        endWord();
        return lines;
    }

    private int textHeight(ref const NodeRec r, int w) @safe pure nothrow @nogc
        => r.nowrap ? lineH(r) : textLines(r, w) * lineH(r);

    /**
    Q2:container: before container `c`'s children are measured or arranged
    at border-box width `outerW`, re-resolve every length whose basis it is
    and drop the measure caches of its subtree. A no-op at the same width.
    */
    package void rebase(uint c, int outerW) @safe pure nothrow @nogc
    {
        ref r = nodes[c];
        if (!r.container || r.basisW == outerW)
            return;
        r.basisW = outerW;
        stats.rebases++;
        foreach (i; c .. r.end)
            if (nodes[i].basisNode == c && nodes[i].lens != none)
                applyLens(nodes[i], c);
        invalidate(c + 1, r.end);
    }

    private void invalidate(uint from, uint to) @safe pure nothrow @nogc
    {
        stats.invalidations++;
        if (to > icache.length)
            to = cast(uint) icache.length;
        foreach (i; from .. to)
            icache[i] = ICache.init;
    }

    private ref ICache cacheOf(uint n) return @safe pure nothrow @nogc
    {
        if (icache.length < nodes.length)
            cast(void) icache.extend(nodes.length - icache.length);
        return icache[n];
    }

    /// Q2: at open (or a leaf's append), resolve the lengths that can be —
    /// surface-relative ones exactly, container-relative ones provisionally.
    private void prepare(ref NodeRec rec) @safe pure nothrow @nogc
    {
        if (rec.lens != none)
        {
            applyLens(rec, rec.container ? none : currentContainer);
            if (lensDependOnContainer(lensTab[rec.lens]))
                rec.provisional = true;
        }
        if (rec.container || rec.wMode == SizeMode.group)
            rec.provisional = true;
    }

    // ── Q2:participation ───────────────────────────────────────────────────

    /**
    Q2:participation, at build: an element whose layout declares a host kind
    joins its nearest open ancestor of that kind; a size-group member joins
    its nearest size scope (or the root). Only the joining element's record
    and a side table change (`AUT22`).
    */
    private void join(uint self) @safe pure nothrow @nogc
    {
        ref r = nodes[self];
        if (r.ext != none && exts[r.ext].custom.hostKind)
        {
            const h = openHost(exts[r.ext].custom.hostKind);
            if (h != none)
            {
                r.host = h;
                parts ~= PartRec(h, self, exts[r.ext].custom.hostKind, 0);
            }
        }
        if (r.wMode == SizeMode.group)
        {
            r.host = openScope();
            parts ~= PartRec(r.host, self, sizeGroupKind, r.wValue);
        }
    }

    /// The nearest open ancestor whose custom layout is of `kind` (the
    /// builder's open stack: the single top-down build makes it the ancestor chain).
    private uint openHost(ulong kind) const @safe pure nothrow @nogc
    {
        foreach_reverse (d; 0 .. depth)
        {
            const a = nodes[stack[d].node];
            if (a.ext != none && exts[a.ext].custom.kind == kind)
                return stack[d].node;
        }
        return none;
    }

    private uint openScope() const @safe pure nothrow @nogc
    {
        foreach_reverse (d; 0 .. depth)
            if (nodes[stack[d].node].sizeScope)
                return stack[d].node;
        return depth ? stack[0].node : none;
    }

    /// The layout params of node `n` if its layout's kind is `kind`.
    package const(void)* paramsPtr(uint n, ulong kind) const @trusted pure nothrow @nogc
    {
        const r = nodes[n];
        if (r.ext == none || exts[r.ext].custom.kind != kind)
            return null;
        return &arena[exts[r.ext].custom.params];
    }

    package void publish(uint n, scope const(int)[] data) @safe pure nothrow @nogc
    {
        stats.publishes++;
        ref r = nodes[n];
        if (r.pub != none)
        {
            const p = pubs[r.pub];
            if (pubArena[p.at .. p.at + p.len] == data)
                return;
        }
        const at = cast(uint) pubArena.length;
        pubArena ~= data;
        if (r.pub == none)
        {
            r.pub = cast(uint) pubs.length;
            pubs ~= PubRec(at, cast(uint) data.length);
        }
        else
            pubs[r.pub] = PubRec(at, cast(uint) data.length);
        invalidate(n, r.end); // its measures depended on what it was given
    }

    /// Tests: what node `n`'s host published to it.
    const(int)[] publishedOf(Node n) const return @safe pure nothrow @nogc => published(n.index);

    package const(int)[] published(uint n) const return @safe pure nothrow @nogc
    {
        if (nodes[n].pub == none)
            return null;
        const p = pubs[nodes[n].pub];
        return pubArena[p.at .. p.at + p.len];
    }

    /// Q2:group as participation: a member's width is the widest
    /// max-content width among its scope's members of the same group.
    private int groupWidth(uint n) @safe pure nothrow @nogc
    {
        const host = nodes[n].host, key = nodes[n].wValue;
        foreach (ref g; groupVals[])
            if (g.host == host && g.key == key)
                return g.value;
        int w;
        foreach (ref p; parts[])
            if (p.host == host && p.kind == sizeGroupKind && p.key == key)
            {
                const c = contentW(p.node, false);
                if (c > w)
                    w = c;
            }
        groupVals ~= GroupVal(host, key, w);
        return w;
    }

    // ── Q2:intrinsic ───────────────────────────────────────────────────────

    /// The width node `c` takes as a flow child at `fit` (and `group`).
    package int fitWOf(uint c) @safe pure nothrow @nogc
    {
        const k = nodes[c];
        if (k.wMode == SizeMode.group)
            return groupWidth(c);
        if (k.provisional && k.wMode == SizeMode.fit)
            return intrinsicW(c, false);
        return k.fitW;
    }

    /// Q2:intrinsic: node `n`'s min- or max-content width, cached per frame.
    package int intrinsicW(uint n, bool min) @safe pure nothrow @nogc
    {
        if (min)
            stats.minQ++;
        else
            stats.maxQ++;
        if (intrinsicCache)
        {
            const c = cacheOf(n);
            const v = min ? c.minC : c.maxC;
            if (v >= 0)
                return v;
        }
        if (min)
            stats.minC++;
        else
            stats.maxC++;
        const r = nodes[n];
        int v;
        if (r.wMode == SizeMode.fixed)
            v = r.wValue;
        else if (r.wMode == SizeMode.group)
            v = groupWidth(n);
        else
            v = contentW(n, min);
        if (intrinsicCache)
        {
            ref c = cacheOf(n);
            if (min)
                c.minC = v;
            else
                c.maxC = v;
        }
        return v;
    }

    /// The content's min-/max-content width, whatever the node's own sizing.
    private int contentW(uint n, bool min) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const inset = r.pad.l + r.pad.r + 2 * r.border;
        if (r.container) // inline-size containment: as if empty
            return inset;
        final switch (r.kind)
        {
            case Kind.text:
                return min ? textMinW(r) : textMaxW(r);
            case Kind.image, Kind.custom, Kind.toggle, Kind.textInput:
                return r.fitW;
            case Kind.box, Kind.mapMsg, Kind.memo, Kind.scrollView, Kind.virtualList:
                break;
        }
        if (r.ext != none && exts[r.ext].custom.active)
        {
            const c = exts[r.ext].custom;
            if (c.intrinsic !is null)
                return runIntrinsic(n, min ? Intrinsic.minContent : Intrinsic.maxContent) + inset;
            if (c.measure !is null)
                return measureNode(n, Constraints.init).w + inset;
            return r.fitW;
        }
        int along, across, flow;
        const row = r.dir == Dir.row;
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            if (nodes[c].floating)
                continue;
            const kw = intrinsicW(c, min);
            flow++;
            if (row && r.dir != Dir.stack)
                along += kw;
            else if (kw > across)
                across = kw;
        }
        if (row && flow > 1)
            along += r.gap * (flow - 1);
        return (row ? along : across) + inset;
    }

    private int runIntrinsic(uint n, Intrinsic which) @safe pure nothrow @nogc
    {
        assert(measureDepth < measureScratch.length, "measure nests too deep");
        stats.measures++;
        const r = nodes[n];
        const c = exts[r.ext].custom;
        const d = measureDepth++;
        const m = scratchStack.mark();
        fillChildren(measureScratch[d], n, c.rawKids);
        auto ctx = LayoutCtx(&this, kids[r.kidStart .. r.kidStart + r.childCount], n);
        const v = c.intrinsic(params(c.params, c.paramsLen), which, measureScratch[d][], ctx);
        scratchStack.release(m);
        measureDepth--;
        return v;
    }

    /// Q2:baseline: node `n`'s first baseline at width `w`, from its top.
    package int baselineFor(uint n, int w) @safe pure nothrow @nogc
    {
        stats.baseQ++;
        const r = nodes[n];
        const top = r.pad.t + r.border;
        if (r.kind == Kind.text)
            return ascent(r);
        const innerW = w - r.pad.l - r.pad.r - 2 * r.border;
        if (r.ext != none && exts[r.ext].custom.measure !is null)
        {
            if (intrinsicCache)
            {
                cast(void) heightFor(n, w); // fills the baseline slot
                const c = cacheOf(n);
                if (c.w0 == w && c.b0 != -2)
                    return c.b0;
                if (c.w1 == w && c.b1 != -2)
                    return c.b1;
            }
            const m = measureNode(n, Constraints(maxW: innerW));
            return m.baseline >= 0 ? m.baseline + top : heightFor(n, w);
        }
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            if (nodes[c].floating)
                continue;
            const kw = nodes[c].wMode == SizeMode.grow ? innerW : fitWOf(c) < innerW ? fitWOf(c) : innerW;
            return top + baselineFor(c, kw);
        }
        return heightFor(n, w); // synthesised from the bottom edge
    }

    pragma(inline, true)
    package uint open(NodeRec rec, EnvOverride over, bool disabled) @safe pure nothrow @nogc
    {
        ulong id;
        prepare(rec); // Q2
        const self = append(rec, over, disabled, id);
        join(self); // Q2:participation
        assert(depth < stack.length, "elements nest too deep");
        stack[depth++] = OpenRec(self, cast(uint) pending.length, id, currentContainer);
        if (rec.container) // Q2:container
            currentContainer = self;
        currentEnv = nodes[self].env;
        nextKeyed = false;
        return self;
    }

    /// Closes the innermost element: fit size from its children's run on the
    /// children stack (floating children excluded), run copied into `kids`.
    package void close(Env saved) @safe pure nothrow @nogc
    {
        const o = stack[--depth];
        const run = pending[o.pendingBase .. pending.length];
        ref rec = nodes[o.node];
        uint along, across, flow;
        rec.kidStart = cast(uint) kids.length;
        rec.childCount = cast(uint) run.length;
        const horizontal = rec.dir == Dir.row;
        const overlay = rec.dir == Dir.stack || rec.dir == Dir.anchor;
        foreach (ref c; run)
        {
            kids ~= c.node;
            if (nodes[c.node].provisional) // Q2: a provisional fit below makes this one provisional
                rec.provisional = true;
            if (c.floating)
                continue;
            flow++;
            const a = horizontal ? c.w : c.h;
            const b = horizontal ? c.h : c.w;
            if (overlay)
            {
                if (a > along) along = a;
            }
            else
                along += a;
            if (b > across)
                across = b;
        }
        if (flow > 1 && !overlay)
            along += rec.gap * (flow - 1);
        uint w = horizontal ? along : across;
        uint h = horizontal ? across : along;
        if (rec.ext != none && exts[rec.ext].custom.active)
        {
            // A custom layout's intrinsic size, only when an axis fits.
            const c = exts[rec.ext].custom;
            // Q2: not for a provisional box: its fit is a layout-time query (and measuring at
            // an unbounded width would resolve its containers at a width they never get)
            if (c.measure !is null && (rec.wMode == SizeMode.fit || rec.hMode == SizeMode.fit) && !rec.provisional)
            {
                const s = measureNode(o.node, Constraints.init); // Q9:ctx
                w = s.w;
                h = s.h;
            }
        }
        if (rec.kind == Kind.virtualList) // HYBRID: the list's extent is its rows'
            h = rec.value * rec.gap;
        rec.fitW = sizeOf(rec.wMode, rec.wValue, w + rec.pad.l + rec.pad.r + 2 * rec.border);
        rec.fitH = sizeOf(rec.hMode, rec.hValue, h + rec.pad.t + rec.pad.b + 2 * rec.border);
        if (rec.container) // Q2:container: its width does not depend on its content
            rec.fitW = sizeOf(rec.wMode, rec.wValue, rec.pad.l + rec.pad.r + 2 * rec.border);
        rec.end = cast(uint) nodes.length; // Q2
        currentContainer = o.savedContainer;
        pending.length = o.pendingBase;
        pending ~= Pending(o.node, rec.fitW, rec.fitH, rec.floating);
        currentEnv = saved;
    }

    private static uint sizeOf(SizeMode m, int v, uint fit) @safe pure nothrow @nogc
        => m == SizeMode.fixed ? v : m == SizeMode.fit || m == SizeMode.group ? fit : 0; // Q9:group

    /// Q9:group: a size group's width is its widest member's fit width,
    /// known once the build ends (fit widths flow up at close).
    private void noteGroup(ref const NodeRec rec) @safe pure nothrow @nogc
    {
        if (rec.wMode == SizeMode.group && cast(int) rec.fitW > groupMax[rec.wValue])
            groupMax[rec.wValue] = rec.fitW;
    }

    /// A container: open, evaluate each child slot in order, close.
    package Node container(NodeRec rec, EnvOverride over, bool disabled,
        scope ChildFn[] children) @safe pure nothrow @nogc
    {
        const saved = currentEnv;
        const self = open(rec, over, disabled);
        foreach (i, child; children)
            cast(void) evalChild(cast(uint) i, child);
        close(saved);
        return Node(self);
    }

    /// A leaf with its own content size.
    pragma(inline, true)
    package Node leaf(NodeRec rec, uint w, uint h) @safe pure nothrow @nogc
    {
        prepare(rec); // Q2
        if (rec.kind == Kind.text && surface.backend == Backend.gui) // Q2: measured at its size
        {
            w = textMaxW(rec);
            h = lineH(rec);
        }
        rec.fitW = sizeOf(rec.wMode, rec.wValue, w);
        rec.fitH = sizeOf(rec.hMode, rec.hValue, h);
        ulong id;
        const self = append(rec, EnvOverride.init, false, id);
        join(self); // Q2:participation
        nextKeyed = false;
        pending ~= Pending(self, rec.fitW, rec.fitH, rec.floating);
        return Node(self);
    }

    package uint addExt(ExtRec e) @safe pure nothrow @nogc
    {
        const self = cast(uint) exts.length;
        exts ~= e;
        return self;
    }

    package MsgRef addMsg(MsgRec rec) @safe pure nothrow @nogc
    {
        const self = MsgRef(cast(uint) msgs.length);
        msgs ~= rec;
        return self;
    }

    package void checkMsg(ulong got) @safe pure nothrow @nogc
    {
        assert(got == msgKey, "ui.on sends another message type than its mapMsg scope expects");
    }

    /// Copies POD `value` into the arena (16-aligned); returns its offset.
    package uint keep(T)(scope ref const T value)
    {
        const at = (arena.length + 15) & ~cast(size_t) 15;
        const padding = at - arena.length;
        auto block = arena.extend(padding + T.sizeof)[padding .. $];
        block[] = (() @trusted => (cast(const(ubyte)*) &value)[0 .. T.sizeof])();
        return cast(uint) at;
    }

    package const(void)[] params(uint at, uint len) const return @safe pure nothrow @nogc
        => at == none ? null : arena[at .. at + len];

    package int[] scratchInts(size_t n) return @safe pure nothrow @nogc
    {
        assert(!intsTaken, "LayoutCtx.ints: one request per arrange");
        intsTaken = true;
        intScratch.clear();
        return intScratch.extend(n);
    }

    private void fillChildren(ref RawBuffer!Child into, uint n, bool raw = false) @safe pure nothrow @nogc
    {
        into.clear();
        const r = nodes[n];
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            const k = nodes[c];
            // Q2: a lazy child's fit is a query (unless the layout queries itself)
            const fw = k.provisional && !raw ? fitWOf(c) : k.fitW;
            const fh = k.provisional && !raw && k.hMode == SizeMode.fit ? heightFor(c, fw) : k.fitH;
            into ~= Child(fw, fh, k.data, 0, 0, fw, fh);
        }
    }

    /// Runs node `n`'s custom `measure` (Q9:ctx: with a context, so it may
    /// ask a child's height-for-width, which may measure again: one scratch
    /// per depth; Q2: re-entrant, with stack scratch released on return).
    private Measured measureNode(uint n, Constraints cs) @safe pure nothrow @nogc
    {
        assert(measureDepth < measureScratch.length, "measure nests too deep");
        stats.measures++;
        const r = nodes[n];
        const c = exts[r.ext].custom;
        const d = measureDepth++;
        if (d + 1 > maxMeasureDepth)
            maxMeasureDepth = d + 1;
        const m = scratchStack.mark();
        fillChildren(measureScratch[d], n, c.rawKids);
        auto ctx = LayoutCtx(&this, kids[r.kidStart .. r.kidStart + r.childCount], n);
        const s = c.measure(params(c.params, c.paramsLen), cs, measureScratch[d][], ctx);
        scratchStack.release(m);
        measureDepth--;
        return s;
    }

    // ── layout: top-down, after the build ──────────────────────────────────

    /// Lays out the frame (root = node 0) in `avail` cells.
    void layOut(int availW, int availH) @safe pure nothrow @nogc
    {
        if (nodes.length == 0)
            return;
        surfaceW = availW; // Q9:overlay
        surfaceH = availH;
        overlayQueue.clear();
        idMapBuilt = false;
        icache.clear(); // Q2: what close measured is provisional (groups not yet complete)
        groupVals.clear();
        ref r = nodes[0];
        r.x = 0;
        r.y = 0;
        r.w = resolve(r.wMode, r.wValue, fitWOf(0), availW);
        r.h = resolve(r.hMode, r.hValue, r.hMode == SizeMode.fit ? heightFor(0, r.w) : r.fitH, availH);
        r.placed = true; // Q9:laidout
        arrangeNode(0);
        // Q9:overlay: the post-flow solve, in tree order; a nested overlay is
        // queued while its parent overlay is arranged, so it is placed after.
        for (size_t i = 0; i < overlayQueue.length; i++)
        {
            placeOverlay(overlayQueue[i]);
            arrangeNode(overlayQueue[i]);
        }
    }

    private int resolve(SizeMode m, int v, int fit, int avail) const @safe pure nothrow @nogc
    {
        final switch (m)
        {
            case SizeMode.fit: return fit;
            case SizeMode.fixed: return v;
            case SizeMode.percent: return avail * v / 100;
            case SizeMode.grow: return avail;
            case SizeMode.group: return fit; // Q2: callers pass `fitWOf`, the group width
        }
    }

    /// Q9:overlay: below the anchor (the parent), flipped above when it does
    /// not fit and above does, then shifted inside the surface (popup.md's
    /// `PLC` solve, reduced to one axis of flip and one of shift).
    private void placeOverlay(uint c) @safe pure nothrow @nogc
    {
        ref k = nodes[c];
        const a = nodes[k.parent];
        int w = k.wMode == SizeMode.fit ? fitWOf(c) : resolve(k.wMode, k.wValue, fitWOf(c), surfaceW);
        if (k.ext != none && exts[k.ext].custom.measure !is null && k.wMode == SizeMode.fit)
        {
            w = measureNode(c, Constraints(maxW: surfaceW)).w + k.pad.l + k.pad.r + 2 * k.border;
        }
        if (w > surfaceW)
            w = surfaceW;
        const h = k.hMode == SizeMode.fit ? heightFor(c, w) : resolve(k.hMode, k.hValue, k.fitH, surfaceH);
        int x = (k.attachX == Align.end ? a.x + a.w - w : a.x) + k.floatX;
        int y = a.y + a.h + k.floatY;
        if (y + h > surfaceH && a.y - h - k.floatY >= 0)
            y = a.y - h - k.floatY;
        if (x + w > surfaceW)
            x = surfaceW - w;
        if (x < 0)
            x = 0;
        k.x = x;
        k.y = y;
        k.w = w;
        k.h = h;
        k.placed = true;
    }

    /// The height node `n` needs at width `w`: text wraps (one cell per code
    /// point, broken anywhere), a custom layout measures, a column sums.
    /// Q2: cached per frame, two widths per node (`LAY13`).
    package int heightFor(uint n, int w) @safe pure nothrow @nogc
    {
        if (nodes[n].hMode == SizeMode.fixed)
            return nodes[n].hValue;
        stats.heightQ++;
        if (intrinsicCache)
        {
            const c = cacheOf(n);
            if (c.w0 == w)
                return c.h0;
            if (c.w1 == w)
                return c.h1;
        }
        stats.heightC++;
        int base = -2;
        const h = computeHeight(n, w, base);
        if (intrinsicCache)
        {
            ref c = cacheOf(n);
            if (c.next == 0)
            {
                c.w0 = w;
                c.h0 = h;
                c.b0 = base;
            }
            else
            {
                c.w1 = w;
                c.h1 = h;
                c.b1 = base;
            }
            c.next ^= 1;
        }
        return h;
    }

    private int computeHeight(uint n, int w, out int base) @safe pure nothrow @nogc
    {
        base = -2;
        if (nodes[n].container) // Q2:container: its lengths follow the width it is measured at
            rebase(n, w);
        ref const r = nodes[n];
        const custom = r.ext != none && exts[r.ext].custom.measure !is null;
        // Q9 fix: a grow box reports fit width 0, so the shortcut would skip its wrapping children
        if (!r.provisional && w >= cast(int) r.fitW && !custom
            && (r.kind == Kind.text || (r.wMode != SizeMode.grow && r.wMode != SizeMode.percent)))
            return r.fitH;
        if (r.kind == Kind.text)
            return w <= 0 ? r.fitH : textHeight(r, w);
        const innerW = w - r.pad.l - r.pad.r - 2 * r.border;
        const extra = r.pad.t + r.pad.b + 2 * r.border;
        if (custom)
        {
            const m = measureNode(n, Constraints(maxW: innerW)); // Q9:ctx
            base = m.baseline >= 0 ? m.baseline + r.pad.t + r.border : -1;
            return m.h + extra;
        }
        if (r.kind == Kind.box && r.dir == Dir.column)
        {
            int sum, flow;
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
            {
                if (nodes[c].floating)
                    continue;
                const fw = fitWOf(c);
                const kw = nodes[c].wMode == SizeMode.grow ? innerW : fw < innerW ? fw : innerW;
                sum += heightFor(c, kw);
                flow++;
            }
            return sum + (flow > 1 ? r.gap * (flow - 1) : 0) + extra;
        }
        if (r.kind == Kind.box && r.dir == Dir.row && (r.provisional || w < cast(int) r.fitW)) // Q2
            return rowHeight(n, innerW) + extra;
        if (r.kind == Kind.box && r.dir == Dir.stack && r.provisional) // Q2
        {
            int mh;
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
                if (!nodes[c].floating)
                {
                    const fw = fitWOf(c);
                    const hh = heightFor(c, nodes[c].wMode == SizeMode.grow || fw > innerW ? innerW : fw);
                    if (hh > mh)
                        mh = hh;
                }
            return mh + extra;
        }
        return r.fitH;
    }

    /// Q2: a row's height at inner width `innerW`: its children's widths as
    /// `arrangeFlow` gives them (fit, then the leftover to grow), the tallest.
    private int rowHeight(uint n, int innerW) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        int used, weight, flow;
        foreach (c; ks)
        {
            if (nodes[c].floating)
                continue;
            flow++;
            if (nodes[c].wMode == SizeMode.grow)
                weight += nodes[c].wValue > 0 ? nodes[c].wValue : 1;
            else
                used += resolve(nodes[c].wMode, nodes[c].wValue, fitWOf(c), innerW);
        }
        if (flow > 1)
            used += r.gap * (flow - 1);
        const left = innerW - used > 0 ? innerW - used : 0;
        int mh;
        foreach (c; ks)
        {
            if (nodes[c].floating)
                continue;
            const wt = nodes[c].wValue > 0 ? nodes[c].wValue : 1;
            const kw = nodes[c].wMode == SizeMode.grow ? left * wt / (weight ? weight : 1)
                : resolve(nodes[c].wMode, nodes[c].wValue, fitWOf(c), innerW);
            const hh = nodes[c].hMode == SizeMode.fit ? heightFor(c, kw) : nodes[c].fitH;
            if (hh > mh)
                mh = hh;
        }
        return mh;
    }

    private void arrangeNode(uint n) @safe pure nothrow @nogc
    {
        if (nodes[n].container) // Q2:container: resolve its lengths at the width it got
            rebase(n, nodes[n].w);
        const r = nodes[n];
        if (r.childCount == 0 && r.ext == none)
            return;
        const ox = r.x + r.pad.l + r.border, oy = r.y + r.pad.t + r.border;
        const innerW = r.w - r.pad.l - r.pad.r - 2 * r.border;
        const innerH = r.h - r.pad.t - r.pad.b - 2 * r.border;
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];

        if (r.ext != none && exts[r.ext].build !is null)
            buildDeferred(n, Size(innerW, innerH)); // mechanism (b'): build during layout
        const ks2 = kids[nodes[n].kidStart .. nodes[n].kidStart + nodes[n].childCount];

        if (r.ext != none && exts[r.ext].custom.active)
            arrangeCustom(n, ox, oy, innerW, innerH);
        else if (r.kind == Kind.virtualList) // HYBRID
            arrangeVirtual(n, ox, oy, innerW);
        else if (r.dir == Dir.row || r.dir == Dir.column)
            arrangeFlow(n, ox, oy, innerW, innerH);
        else
            arrangeOverlay(n, ox, oy, innerW, innerH);

        // floating children: out of flow, from the parent's or root's origin
        foreach (c; ks2)
        {
            ref k = nodes[c];
            if (!k.floating)
                continue;
            if (k.overlay) // Q9:overlay: solved after the flow
            {
                if (!k.hidden)
                    overlayQueue ~= c;
                continue;
            }
            k.w = resolve(k.wMode, k.wValue, fitWOf(c), innerW);
            k.h = resolve(k.hMode, k.hValue, k.fitH, innerH);
            const baseW = k.floatTo == FloatTo.root ? nodes[0].w : r.w;
            k.x = (k.floatTo == FloatTo.root ? 0 : r.x) + k.floatX
                + (k.attachX == Align.end ? baseW - k.w : k.attachX == Align.center ? (baseW - k.w) / 2 : 0);
            k.y = (k.floatTo == FloatTo.root ? 0 : r.y) + k.floatY;
        }
        // Q9:laidout: every in-flow child's rectangle is now final
        foreach (c; ks2)
        {
            ref k = nodes[c];
            if (k.overlay)
                continue;
            k.placed = true;
            if (k.kind == Kind.text && (k.provisional || surface.backend == Backend.gui)) // Q2: at its size
                k.truncated = k.nowrap ? k.w < textMaxW(k) : k.w > 0 && k.h < textHeight(k, k.w);
            else if (k.kind == Kind.text) // Q9:trunc
                k.truncated = k.hMode == SizeMode.fixed && k.hValue == 1 ? k.w < cast(int) k.fitW
                    : k.w > 0 && k.h < cast(int) ((k.fitW + k.w - 1) / k.w);
        }
        foreach (c; ks2)
            if (!nodes[c].hidden && !nodes[c].overlay) // Q9:hide, Q9:overlay
                arrangeNode(c);
        cast(void) ks;
    }

    private void arrangeFlow(uint n, int ox, int oy, int innerW, int innerH) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const row = r.dir == Dir.row;
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        const main = row ? innerW : innerH;
        const cross = row ? innerH : innerW;
        const scrollMain = row ? r.clipX : r.clipY;
        // widths first (height may depend on width), main-axis sizes, grow weights
        int used, weight, flow;
        foreach (c; ks)
        {
            ref k = nodes[c];
            if (k.floating)
                continue;
            flow++;
            if (row)
            {
                if (k.wMode == SizeMode.grow)
                {
                    weight += k.wValue > 0 ? k.wValue : 1;
                    k.w = 0;
                }
                else
                    k.w = resolve(k.wMode, k.wValue, fitWOf(c), innerW);
                used += k.w;
            }
            else
            {
                k.w = resolve(k.wMode, k.wValue, fitWOf(c), innerW);
                if (k.wMode == SizeMode.fit && k.w > innerW && !r.clipX)
                    k.w = innerW;
                if (k.hMode == SizeMode.grow)
                {
                    weight += k.hValue > 0 ? k.hValue : 1;
                    k.h = 0;
                }
                else
                    k.h = k.hMode == SizeMode.fit ? heightFor(c, k.w)
                        : resolve(k.hMode, k.hValue, k.fitH, innerH);
                used += k.h;
            }
        }
        if (flow > 1)
            used += r.gap * (flow - 1);
        int leftover = main - used;
        if (leftover < 0)
            leftover = 0;
        // grow: integer-exact share (LAY6), the remainder to the first ones
        if (weight)
        {
            const q = leftover / weight;
            int rem = leftover % weight;
            foreach (c; ks)
            {
                ref k = nodes[c];
                if (k.floating)
                    continue;
                const m = row ? k.wMode : k.hMode;
                if (m != SizeMode.grow)
                    continue;
                const wt = (row ? k.wValue : k.hValue) > 0 ? (row ? k.wValue : k.hValue) : 1;
                int s = q * wt;
                if (rem)
                {
                    const extra = rem < wt ? rem : wt;
                    s += extra;
                    rem -= extra;
                }
                if (row)
                    k.w = s;
                else
                    k.h = s;
            }
            leftover = 0;
        }
        const mainAlign = row ? r.alignX : r.alignY;
        int at = mainAlign == Align.center ? leftover / 2 : mainAlign == Align.end ? leftover : 0;
        int extent;
        foreach (c; ks)
        {
            ref k = nodes[c];
            if (k.floating)
                continue;
            // cross axis
            if (row)
                k.h = k.hMode == SizeMode.fit ? heightFor(c, k.w) : resolve(k.hMode, k.hValue, k.fitH, innerH);
            const ksize = row ? k.h : k.w;
            const crossAlign = row ? r.alignY : r.alignX;
            const slack = cross - ksize;
            const off = slack <= 0 ? 0 : crossAlign == Align.center ? slack / 2
                : crossAlign == Align.end ? slack : 0;
            if (row)
            {
                k.x = ox + at - r.scrollX;
                k.y = oy + off;
                at += k.w + r.gap;
            }
            else
            {
                k.x = ox + off;
                k.y = oy + at - r.scrollY;
                at += k.h + r.gap;
            }
        }
        extent = flow ? at - r.gap : 0;
        if (scrollMain)
        {
            if (row)
                nodes[n].contentW = extent;
            else
                nodes[n].contentH = extent;
        }
    }

    /// `stack` (aligned overlay) and `anchor` (mechanism d) children.
    private void arrangeOverlay(uint n, int ox, int oy, int innerW, int innerH) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            ref k = nodes[c];
            if (k.floating)
                continue;
            k.w = resolve(k.wMode, k.wValue, fitWOf(c), innerW);
            k.h = k.hMode == SizeMode.fit ? heightFor(c, k.w) : resolve(k.hMode, k.hValue, k.fitH, innerH);
            if (r.dir == Dir.anchor)
            {
                k.x = ox + divRound(innerW * k.data.a, 10_000) - divRound(k.w * k.data.c, 10_000);
                k.y = oy + divRound(innerH * k.data.b, 10_000) - divRound(k.h * k.data.d, 10_000);
            }
            else
            {
                const sx = innerW - k.w, sy = innerH - k.h;
                k.x = ox + (r.alignX == Align.center ? sx / 2 : r.alignX == Align.end ? sx : 0);
                k.y = oy + (r.alignY == Align.center ? sy / 2 : r.alignY == Align.end ? sy : 0);
            }
        }
    }

    /// Mechanism (a): the layout's `arrange` places the children.
    private void arrangeCustom(uint n, int ox, int oy, int innerW, int innerH) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const c = exts[r.ext].custom;
        fillChildren(childScratch, n, c.rawKids);
        auto ctx = LayoutCtx(&this, kids[r.kidStart .. r.kidStart + r.childCount], n);
        intsTaken = false;
        const mark = scratchStack.mark(); // Q2:scratch
        c.arrange(params(c.params, c.paramsLen), Size(innerW, innerH), childScratch[], ctx);
        scratchStack.release(mark);
        foreach (i, k; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            const ch = childScratch[i];
            nodes[k].x = ox + ch.x - r.scrollX;
            nodes[k].y = oy + ch.y - r.scrollY;
            nodes[k].w = ch.w;
            nodes[k].h = ch.h;
            nodes[k].hidden = ch.hidden; // Q9:hide
            nodes[k].zOrder = ch.z;      // Q9:z
        }
    }

    /// HYBRID: a virtual list's rows sit at `(first + i) × rowHeight`.
    private void arrangeVirtual(uint n, int ox, int oy, int innerW) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        foreach (i, c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            ref k = nodes[c];
            k.w = k.wMode == SizeMode.fit ? (k.fitW < innerW ? k.fitW : innerW) : resolve(k.wMode, k.wValue, k.fitW, innerW);
            k.h = r.gap;
            k.x = ox;
            k.y = oy + (r.data.a + cast(int) i) * r.gap - r.scrollY;
        }
        nodes[n].contentH = r.value * r.gap;
    }

    /// Mechanism (b'): `layoutBuilder` builds its subtree once its size is
    /// known — during layout, appending nodes after the main build's.
    private void buildDeferred(uint n, Size avail) @safe pure nothrow @nogc
    {
        const e = exts[nodes[n].ext];
        // Re-open `n` (its id and env) and build into it.
        const saved = currentEnv;
        currentEnv = nodes[n].env;
        depth = 0;
        stack[depth++] = OpenRec(n, cast(uint) pending.length, nodes[n].id);
        building = true;
        nextPos = 0;
        cast(void) e.build(this, params(e.buildParams, e.buildParamsLen), avail);
        building = false;
        // close: only the kid list (the parent's size is already decided)
        const o = stack[--depth];
        const run = pending[o.pendingBase .. pending.length];
        nodes[n].kidStart = cast(uint) kids.length;
        nodes[n].childCount = cast(uint) run.length;
        foreach (ref p; run)
            kids ~= p.node;
        pending.length = o.pendingBase;
        currentEnv = saved;
    }

    // ── after layout: the element store ────────────────────────────────────

    /// What the host writes back after layout: every scrolling or tracked
    /// element's size and content extent, by id (Clay's element data).
    void commitStore() @safe pure nothrow @nogc
    {
        foreach (ref r; nodes[])
            if (r.clipX || r.clipY || r.kind == Kind.scrollView || r.kind == Kind.virtualList
                || r.kind == Kind.textInput || r.role == Role.clock)
            {
                ref s = store.put(r.id);
                s.lastW = r.w;
                s.lastH = r.h;
                s.contentW = r.contentW;
                s.contentH = r.contentH;
            }
        // Q9:commit: the corrections layouts made to their own state
        foreach (ref wr; writes[])
        {
            ref s = store.put(wr.id);
            final switch (wr.field)
            {
                case StateField.scrollY: s.scrollY = cast(int) wr.value; break;
                case StateField.anchorKey: s.anchorKey = cast(ulong) wr.value; break;
                case StateField.anchorIdx: s.anchorIdx = cast(int) wr.value; break;
                case StateField.anchorOff: s.anchorOff = cast(int) wr.value; break;
                case StateField.revealed: s.revealed = cast(ulong) wr.value; break;
            }
        }
        writes.clear();
        // Q9:B: Clay's element data, for every element a view asked to track
        foreach (i, ref r; nodes[])
            if (r.track)
            {
                if (r.data.d == indexRowsMagic) // Q9:B: a B list's rows feed its index
                {
                    auto idx = indexFor(r.id, r.data.b, r.data.c);
                    foreach (j, k; kids[r.kidStart + 1 .. r.kidStart + r.childCount - 1])
                        if (nodes[k].h > 0)
                            idx.set(r.data.a + cast(int) j, nodes[k].h);
                }
                ref s = store.put(r.id);
                s.lastX = r.x;
                s.lastY = r.y;
                s.lastW = r.w;
                s.lastH = r.h;
                s.contentH = r.contentH;
                s.truncated = r.truncated;
                s.result = r.result;
                // a text's wrapped height at its width, whatever height it was given
                s.naturalH = r.kind == Kind.text && r.w > 0 ? cast(int) ((r.fitW + r.w - 1) / r.w) : r.h;
            }
    }

    // ── Q9:commit / Q9:laidout / Q9:index / Q9:B helpers ───────────────────

    package void queueWrite(StateWrite w) @safe pure nothrow @nogc { writes ~= w; }

    private uint nodeById(ulong id) @safe pure nothrow @nogc
    {
        if (!idMapBuilt)
        {
            size_t cap = 64;
            while (cap < nodes.length * 2)
                cap *= 2;
            idMap.clear();
            cast(void) idMap.extend(cap);
            idMap[][] = none;
            foreach (i, ref r; nodes[])
            {
                size_t j = r.id & (cap - 1);
                while (idMap[j] != none)
                    j = (j + 1) & (cap - 1);
                idMap[j] = cast(uint) i;
            }
            idMapBuilt = true;
        }
        const mask = idMap.length - 1;
        for (size_t j = id & mask; idMap[j] != none; j = (j + 1) & mask)
            if (nodes[idMap[j]].id == id)
                return idMap[j];
        return none;
    }

    /// Q9:laidout: an element of this frame by identity, if it is placed.
    package LaidOut laidOut(ulong id) @safe pure nothrow @nogc
    {
        const n = nodeById(id);
        if (n == none || !nodes[n].placed)
            return LaidOut.init;
        const r = nodes[n];
        return LaidOut(true, Rect(r.x, r.y, r.w, r.h), r.hidden, r.truncated, r.result);
    }

    /// Q9:paintctx: any element's final rectangle (paint runs after layout).
    package Rect rectById(ulong id) const @trusted pure nothrow @nogc
        => (cast(Ui*) &this).laidOut(id).rect; // the id map is a cache, not state

    package HeightIndex* indexFor(ulong id, int count, int estimate) @trusted pure nothrow @nogc
    {
        import core.memory : pureMalloc;
        foreach (ref e; indexes[])
            if (e.id == id)
            {
                e.index.resize(count, estimate);
                return e.index;
            }
        auto p = cast(HeightIndex*) pureMalloc(HeightIndex.sizeof);
        emplace(p);
        p.resize(count, estimate);
        indexes ~= IndexEntry(id, p);
        return p;
    }

    /// Q9:B: a retained index, read at build (B only: lagged geometry).
    const(HeightIndex)* peekIndex(ulong id)  @safe pure nothrow @nogc
    {
        foreach (ref e; indexes[])
            if (e.id == id)
            {
                reads ~= LastRead(id, e.index.total ^ (cast(ulong) e.index.measured << 32), true);
                return e.index;
            }
        reads ~= LastRead(id, ulong.max, true); // none yet: settled once one exists
        return null;
    }

    /// Q9:B: last frame's committed geometry of `id`, recorded so a host can
    /// tell whether re-running the frame would read something different.
    ElemState last(ulong id) @safe pure nothrow @nogc
    {
        const s = store.get(id);
        reads ~= LastRead(id, geomHash(s));
        return s;
    }

    private static ulong geomHash(in ElemState s) @safe pure nothrow @nogc
    {
        ulong h = 1469598103934665603UL;
        foreach (v; [s.lastX, s.lastY, s.lastW, s.lastH, s.contentH, s.naturalH, cast(int) s.truncated, s.result])
            h = (h ^ cast(uint) v) * 1099511628211UL;
        return h;
    }

    /// Q9:B: after `commitStore`, whether every `last` read this frame still
    /// holds (Clay-style "settle": otherwise the host re-runs the frame).
    bool readsSettled() const @safe pure nothrow @nogc
    {
        foreach (ref r; reads[])
        {
            if (r.index)
            {
                foreach (ref e; indexes[])
                    if (e.id == r.id && (e.index.total ^ (cast(ulong) e.index.measured << 32)) != r.hash)
                        return false;
            }
            else if (geomHash(store.get(r.id)) != r.hash)
                return false;
        }
        return true;
    }

    /// Q9:B, Q9:laidout: identities a component can name before opening.
    static ulong childId(ulong parent, uint pos) @safe pure nothrow @nogc => mix(parent, pos);
    static ulong childIdKeyed(ulong parent, uint pos, ulong key) @safe pure nothrow @nogc
        => mix(mix(parent, pos), key + keySalt);

    // ── paint ──────────────────────────────────────────────────────────────

    /// Paints the frame. `now` (ms) drives the core's animations (Q9:anim).
    void paint(ref DrawList list, int now = 0) @safe pure nothrow @nogc
    {
        if (nodes.length == 0)
            return;
        anim.beginPaint(this, now); // Q9:anim: unmounted exit-animated elements become ghosts
        paintNode(0, list, now);
        foreach (o; overlayQueue[]) // Q9:overlay: above the flow, outside every clip
            if (!nodes[o].hidden)
                paintNode(o, list, now);
        anim.paintGhosts(list, now); // Q9:anim
    }

    private void paintNode(uint n, ref DrawList list, int now) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const opStart = list.length; // Q9:anim
        const rect = Rect(r.x, r.y, r.w, r.h);
        if (r.paintBg)
            list.rect(rect, r.slot, n);
        if (r.border)
            list.frame(rect, Slot.border, n);
        final switch (r.kind)
        {
            case Kind.box, Kind.mapMsg, Kind.memo, Kind.scrollView, Kind.virtualList:
                break;
            case Kind.text:
                list.ops ~= DrawOp(OpKind.text, r.slot, r.x, r.y, r.w, r.h, r.text, n,
                    ellipsis: r.truncated); // Q9:trunc
                if (r.caret >= 0)
                    list.ops ~= DrawOp(OpKind.caret, Slot.caret, r.x + r.caret, r.y, 1, 1, node: n);
                break;
            case Kind.image:
                list.ops ~= DrawOp(OpKind.image, r.slot, r.x, r.y, r.w, r.h, r.label, n);
                break;
            case Kind.custom:
                const p = exts[r.ext].painter;
                const pctx = PaintCtx(&this); // Q9:paintctx
                p.paint(params(p.params, p.paramsLen), rect, list, pctx);
                break;
            case Kind.toggle: // HYBRID: the backend draws the switch
                list.rect(Rect(r.x, r.y, 4, r.h), r.value ? Slot.controlOn : Slot.sunken, n);
                list.rect(Rect(r.x + (r.value ? 2 : 0), r.y, 2, r.h), Slot.knob, n);
                list.ops ~= DrawOp(OpKind.text, Slot.body, r.x + 5, r.y, r.w - 5, r.h, r.text, n);
                break;
            case Kind.textInput: // HYBRID
                list.frame(rect, Slot.border, n);
                list.ops ~= DrawOp(OpKind.text, Slot.body, r.x + 1, r.y, r.w - 2, 1, r.text, n);
                if (r.caret >= 0)
                    list.ops ~= DrawOp(OpKind.caret, Slot.caret, r.x + 1 + r.caret, r.y, 1, 1, node: n);
                break;
        }
        const clips = r.clipX || r.clipY || r.kind == Kind.scrollView || r.kind == Kind.virtualList;
        if (clips)
            list.ops ~= DrawOp(OpKind.clipPush, Slot.none, r.x, r.y, r.w, r.h, node: n);
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        // Q9:hide, Q9:z, Q9:overlay: in flow, then raised, then floating; overlays later
        foreach (c; ks)
            if (!nodes[c].floating && !nodes[c].hidden && nodes[c].zOrder == 0)
                paintNode(c, list, now);
        foreach (c; ks)
            if (!nodes[c].floating && !nodes[c].hidden && nodes[c].zOrder > 0)
                paintNode(c, list, now);
        foreach (c; ks)
            if (nodes[c].floating && !nodes[c].hidden && !nodes[c].overlay)
                paintNode(c, list, now);
        if (clips)
            list.ops ~= DrawOp(OpKind.clipPop, node: n);
        if (r.kind == Kind.scrollView || r.kind == Kind.virtualList) // HYBRID: the bar
        {
            const content = r.contentH > r.h ? r.contentH : r.h;
            const thumbH = content ? r.h * r.h / content : r.h;
            list.rect(Rect(r.x + r.w - 1, r.y + (content ? r.scrollY * r.h / content : 0), 1,
                thumbH > 0 ? thumbH : 1), Slot.thumb, n);
        }
        if (r.animKey) // Q9:anim: FLIP from the retained rect; exit snapshot
            anim.painted(r.animKey, r.animExit, rect, list, opStart, now, texts);
    }

    // ── hit testing, focus, routing ─────────────────────────────────────────

    /// The deepest node under `(px, py)` (later siblings and floating ones on
    /// top), honouring clips.
    Node hitTest(int px, int py) const @safe pure nothrow @nogc
    {
        if (nodes.length == 0)
            return Node.init;
        foreach_reverse (o; overlayQueue[]) // Q9:overlay: the last painted answers first
            if (!nodes[o].hidden)
            {
                const h = hitFrom(o, px, py);
                if (h != none)
                    return Node(h);
            }
        return Node(hitFrom(0, px, py));
    }

    private uint hitFrom(uint n, int px, int py) const @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const inside = Rect(r.x, r.y, r.w, r.h).contains(px, py);
        const clips = r.clipX || r.clipY || r.kind == Kind.scrollView || r.kind == Kind.virtualList;
        if (!inside && clips)
            return none;
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        // Q9: hidden and overlay children never answer here; raised ones first
        foreach (pass; 0 .. 3)
            foreach_reverse (c; ks)
            {
                const k = nodes[c];
                if (k.hidden || k.overlay)
                    continue;
                if (pass == 0 ? !k.floating : pass == 1 ? k.floating || k.zOrder == 0 : k.floating || k.zOrder != 0)
                    continue;
                const h = hitFrom(c, px, py);
                if (h != none)
                    return h;
            }
        return inside ? n : none;
    }

    /// Where a press at `(px, py)` goes: the hit node or its nearest ancestor
    /// with a message (a composite's inner boxes bubble to its outer one).
    Node pressTarget(int px, int py) const @safe pure nothrow @nogc
    {
        for (uint n = hitTest(px, py).index; n != none && n < nodes.length; n = nodes[n].parent)
            if (nodes[n].msg.isSet && !nodes[n].env.disabled)
                return Node(n);
        return Node.init;
    }

    /// The role a node exposes; hybrid kinds imply theirs.
    Role roleOf(Node n) const @safe pure nothrow @nogc
    {
        const r = nodes[n.index];
        if (r.role != Role.none)
            return r.role;
        switch (r.kind) // HYBRID
        {
            case Kind.toggle: return Role.switch_;
            case Kind.textInput: return Role.textField;
            case Kind.scrollView: return Role.scrollArea;
            case Kind.virtualList: return Role.list;
            default: return Role.none;
        }
    }

    /// Whether a node takes focus (in tree order).
    bool focusableAt(Node n) const @safe pure nothrow @nogc
    {
        const r = nodes[n.index];
        return (r.focusable || r.kind == Kind.toggle || r.kind == Kind.textInput) && !r.env.disabled; // HYBRID
    }

    /// The label a node exposes: its own, its text (hybrid kinds), or its
    /// first text descendant's when it merges.
    const(char)[] labelOf(Node n) const return @safe pure nothrow @nogc
    {
        const r = nodes[n.index];
        if (r.label.isSet)
            return texts[r.label];
        if (r.kind == Kind.toggle || r.kind == Kind.text) // HYBRID: toggle
            return texts[r.text];
        if (r.mergeSem)
            return firstText(n.index);
        return null;
    }

    private const(char)[] firstText(uint n) const return @safe pure nothrow @nogc
    {
        const r = nodes[n];
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            if (nodes[c].kind == Kind.text)
                return texts[nodes[c].text];
            if (const t = firstText(c))
                return t;
        }
        return null;
    }

    /// Checked state: semantics, or a hybrid toggle's value.
    Checked checkedOf(Node n) const @safe pure nothrow @nogc
    {
        const r = nodes[n.index];
        if (r.kind == Kind.toggle) // HYBRID
            return r.value ? Checked.on : Checked.off;
        return r.checked;
    }


    /// Q9:hide: neither it nor an ancestor was hidden by a layout.
    bool shown(Node n) const @safe pure nothrow @nogc
    {
        for (uint i = n.index; i != none; i = nodes[i].parent)
            if (nodes[i].hidden)
                return false;
        return true;
    }
    /// The first node with `role` whose label is `label` (how a test finds
    /// "the toggle labelled X" in either library).

    Node find(Role role, scope const(char)[] label) const @safe pure nothrow @nogc
    {
        foreach (i; 0 .. cast(uint) nodes.length)
            if (roleOf(Node(i)) == role && labelOf(Node(i)) == label && shown(Node(i))) // Q9:hide
                return Node(i);
        return Node.init;
    }

    /// Focusable nodes in tree (pre-)order: the Tab order.
    void focusOrder(W)(scope W sink) const
    {
        if (nodes.length)
            focusFrom(0, sink);
    }

    private void focusFrom(W)(uint n, scope W sink) const
    {
        if (nodes[n].hidden) // Q9:hide
            return;
        if (focusableAt(Node(n)))
            sink(Node(n));
        foreach (c; kids[nodes[n].kidStart .. nodes[n].kidStart + nodes[n].childCount])
            focusFrom(c, sink);
    }

    /// The semantics tree: nodes with a role, under their nearest ancestor
    /// with one; a merging node hides its descendants.
    void semantics(W)(scope W write) const
    {
        if (nodes.length)
            semFrom(0, 0, write);
    }

    private void semFrom(W)(uint n, uint depth, scope W write) const
    {
        if (nodes[n].hidden) // Q9:hide
            return;
        const role = roleOf(Node(n));
        uint d = depth;
        if (role != Role.none)
        {
            UniqueBuffer!(char, 200) line;
            line.writeText(i"$(role.enumMemberName)");
            if (const l = labelOf(Node(n)))
                line.writeText(i` "$(l)"`);
            const ch = checkedOf(Node(n));
            if (ch != Checked.none)
                line.writeText(i" checked=$(ch.enumMemberName)");
            if (nodes[n].hasValue)
                line.writeText(i" value=$(nodes[n].value)");
            if (focusableAt(Node(n)))
                line.writeText(i" focusable");
            if (nodes[n].msg.isSet)
                line.writeText(i" [press]");
            line.writeText(i" @$(nodes[n].x),$(nodes[n].y) $(nodes[n].w)×$(nodes[n].h)");
            write(depth, line[]);
            d++;
            if (nodes[n].mergeSem || nodes[n].kind == Kind.toggle)
                return;
        }
        foreach (c; kids[nodes[n].kidStart .. nodes[n].kidStart + nodes[n].childCount])
            semFrom(c, d, write);
    }

    /// The tree, indented: kind, text, rect, `[msg]`.
    void dump(W)(scope W write) const
    {
        if (nodes.length)
            dumpFrom(0, 0, write);
    }

    private void dumpFrom(W)(uint n, uint depth, scope W write) const
    {
        const r = nodes[n];
        UniqueBuffer!(char, 200) line;
        line.writeText(i"$(r.kind.enumMemberName)");
        if (r.kind == Kind.box)
            line.writeText(i".$(r.dir.enumMemberName)");
        if (r.text.isSet)
            line.writeText(i` "$(texts[r.text])"`);
        line.writeText(i" @$(r.x),$(r.y) $(r.w)×$(r.h)");
        if (r.msg.isSet)
            line.writeText(i" [msg]");
        write(depth, line[]);
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
            dumpFrom(c, depth + 1, write);
    }

    /// Delivers the message `target` sends, as the app's `Msg`.
    void dispatch(Msg, P = int)(Node target, scope void delegate(Msg) @safe deliver, P payload = P.init)
    {
        align(16) ubyte[256] a, b;
        const m = msgs[nodes[target.index].msg.index];
        ulong key = m.typeKey;
        if (m.payload !is null)
        {
            assert(m.payloadKey == typeKey!P, "the payload is of another type"); // Q9:pointer
            (() @trusted => m.payload(&payload, &a[0]))();
        }
        else
            a[0 .. m.valueLen] = arena[m.value .. m.value + m.valueLen];
        for (uint n = nodes[target.index].parent; n != none; n = nodes[n].parent)
            if (nodes[n].kind == Kind.mapMsg)
            {
                const mr = exts[nodes[n].ext].map;
                assert(mr.from == key, "a message reached a mapMsg of another type");
                (() @trusted => mr.apply(&a[0], &b[0]))();
                a = b;
                key = mr.to;
            }
        assert(key == typeKey!Msg, "the message is not the app's Msg");
        deliver((() @trusted => *cast(Msg*) &a[0])());
    }

    /// Checksum of every node's kind, rect and child count (cross-checks).
    ulong layoutHash() const @safe pure nothrow @nogc
    {
        ulong h = 1469598103934665603UL;
        foreach (ref r; nodes[])
            foreach (v; [cast(int) r.kind, r.x, r.y, r.w, r.h, cast(int) r.childCount])
                h = (h ^ cast(uint) v) * 1099511628211UL;
        return h;
    }
}

int divRound(int a, int b) @safe pure nothrow @nogc
    => a >= 0 ? (a + b / 2) / b : -((-a + b / 2) / b);

/// Display width of UTF-8 text: one cell per code point.
uint cells(scope const(char)[] s) @safe pure nothrow @nogc
{
    uint n;
    foreach (c; s)
        n += (c & 0xC0) != 0x80;
    return n;
}

uint digits(int v) @safe pure nothrow @nogc
{
    uint n = v < 0 ? 2 : 1;
    for (v /= 10; v; v /= 10)
        n++;
    return n;
}

// ── the element types ───────────────────────────────────────────────────────

private NodeRec boxRec(ref Ui ui, Kind kind, in Lay layout, Slot bg, ubyte border, Scroll scroll,
    Floating floating, Sem sem, scope const(char)[] label, MsgRef onPress, LayoutData data) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = kind;
    r.dir = layout.dir;
    r.gap = layout.gap;
    r.pad = layout.pad;
    r.wMode = layout.w.mode;
    r.wValue = layout.w.value;
    r.hMode = layout.h.mode;
    r.hValue = layout.h.value;
    r.alignX = layout.alignX;
    r.alignY = layout.alignY;
    r.slot = bg;
    r.paintBg = bg != Slot.none;
    r.border = border;
    r.clipX = scroll.x;
    r.clipY = scroll.y;
    r.floating = floating.active;
    r.floatX = floating.x;
    r.floatY = floating.y;
    r.z = floating.z;
    r.floatTo = floating.to;
    r.attachX = floating.attachX;
    r.overlay = floating.overlay; // Q9:overlay
    r.role = sem.role;
    r.checked = sem.checked;
    r.focusable = sem.focusable;
    r.mergeSem = sem.merge;
    r.hasValue = sem.hasValue;
    r.value = sem.value;
    r.label = ui.intern(label);
    r.msg = onPress;
    r.data = data;
    r.container = layout.container; // Q2:container
    if (layout.gapL.isSet || layout.padX.isSet || layout.padY.isSet || layout.w.len.isSet) // Q2:len
        r.lens = ui.addLens(LenRec(w: layout.w.len, gap: layout.gapL, padX: layout.padX, padY: layout.padY));
    if ((scroll.x || scroll.y) && !scroll.layoutOffset) // Q9:commit
    {
        const s = ui.peekState;
        r.scrollX = scroll.x ? s.scrollX : 0;
        r.scrollY = scroll.y ? s.scrollY : 0;
        if (scroll.setY >= 0) // Q9:B
        {
            r.scrollY = scroll.setY;
            ui.queueWrite(StateWrite(ui.peekId, StateField.scrollY, scroll.setY));
        }
    }
    return r;
}

/**
The one element type: a rectangle that lays out its children, with optional
sub-configs as named attributes (Clay's `CLAY({ .layout, .backgroundColor,
.border, .clip, .floating, .custom })`, plus semantics and a press message).
*/
Node box(ref Ui ui, NamedOnly _ = NamedOnly.init, Lay layout = Lay.init, Slot bg = Slot.none,
    ubyte border = 0, Scroll scroll = Scroll.init, Floating floating = Floating.init,
    Sem sem = Sem.init, scope const(char)[] label = null, MsgRef onPress = MsgRef.init,
    CustomLayout custom = CustomLayout.init, LayoutData data = LayoutData.init,
    EnvOverride env = EnvOverride.init, bool disabled = false,
    bool track = false, ulong animKey = 0, bool animExit = false, // Q9:B, Q9:anim
    bool sizeScope = false, // Q2:participation: hosts the size groups below it
    NamedOnly _children = NamedOnly.init, scope ChildFn[] children...) @safe pure nothrow @nogc
{
    auto r = boxRec(ui, Kind.box, layout, bg, border, scroll, floating, sem, label, onPress, data);
    r.track = track;
    r.animKey = animKey;
    r.animExit = animExit;
    r.sizeScope = sizeScope;
    if (custom.active)
    {
        ExtRec e;
        e.custom = custom;
        r.ext = ui.addExt(e);
    }
    return ui.container(r, env, disabled, children);
}

enum Wrap : ubyte { chars, none, words /* Q2 */ }

/// The one measured leaf: a run of text (wraps at any code point).
Node text(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null,
    Slot slot = Slot.body, Wrap wrap = Wrap.chars, Sizing w = Sizing.fit, Sizing h = Sizing.fit,
    LayoutData data = LayoutData.init, Floating floating = Floating.init, int caret = -1,
    Role role = Role.none, bool track = false, // Q9:B
    Len size = Len.init) @safe pure nothrow @nogc // Q2:len: the text size (type step, fluid); a no-op on a terminal
{
    NodeRec r;
    r.track = track;
    r.kind = Kind.text;
    r.words = wrap == Wrap.words; // Q2
    r.nowrap = wrap == Wrap.none && h.mode == SizeMode.fit;
    if (size.isSet || w.len.isSet || ui.surface.backend == Backend.gui)
        r.lens = ui.addLens(LenRec(w: w.len, size: size, textHash: fnv(text)));
    r.slot = slot;
    r.text = ui.intern(text);
    r.wMode = w.mode;
    r.wValue = w.value;
    r.hMode = wrap == Wrap.none && h.mode == SizeMode.fit ? SizeMode.fixed : h.mode;
    r.hValue = wrap == Wrap.none && h.mode == SizeMode.fit ? 1 : h.value;
    r.data = data;
    r.floating = floating.active;
    r.floatX = floating.x;
    r.floatY = floating.y;
    r.floatTo = floating.to;
    r.attachX = floating.attachX;
    r.caret = caret;
    r.role = role;
    return ui.leaf(r, text.cells, 1);
}

/// Escape hatch: a raster by handle, at a fixed size, with alt text.
Node image(ref Ui ui, NamedOnly _ = NamedOnly.init, uint handle = 0, int w = 1, int h = 1,
    scope const(char)[] alt = null, LayoutData data = LayoutData.init) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = Kind.image;
    r.value = handle;
    r.role = Role.image;
    r.label = ui.intern(alt);
    r.wMode = SizeMode.fixed;
    r.wValue = w;
    r.hMode = SizeMode.fixed;
    r.hValue = h;
    r.data = data;
    return ui.leaf(r, w, h);
}

/// Escape hatch (mechanism c): a paint-only leaf whose painter emits draw
/// commands into the rectangle layout gives it.
Node custom(ref Ui ui, NamedOnly _ = NamedOnly.init, Painter paint = Painter.init,
    Sizing w = Sizing.grow, Sizing h = Sizing.grow, LayoutData data = LayoutData.init,
    Sem sem = Sem.init, scope const(char)[] label = null) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = Kind.custom;
    r.wMode = w.mode;
    r.wValue = w.value;
    r.hMode = h.mode;
    r.hValue = h.value;
    r.data = data;
    r.role = sem.role;
    r.label = ui.intern(label);
    ExtRec e;
    e.painter = paint;
    r.ext = ui.addExt(e);
    return ui.leaf(r, 0, 0);
}

/**
Mechanism (b'): a box whose children are built *during layout*, once its
size is known (Flutter's `LayoutBuilder`, Compose's `BoxWithConstraints`).
`fn(ref Ui, in P params, Size avail)` must not capture: its data is `params`.
*/
Node layoutBuilder(alias fn, P)(ref Ui ui, NamedOnly _ = NamedOnly.init, in P params = P.init,
    Lay layout = Lay.init, Sem sem = Sem.init)
{
    auto r = boxRec(ui, Kind.box, layout, Slot.none, 0, Scroll.init, Floating.init, sem, null,
        MsgRef.init, LayoutData.init);
    ExtRec e;
    e.build = &buildThunk!(fn, P);
    e.buildParams = ui.keep(params);
    e.buildParamsLen = P.sizeof;
    r.ext = ui.addExt(e);
    return ui.container(r, EnvOverride.init, false, null);
}

// ── HYBRID primitives (the hybrid widget library's only extra surface) ──────

/// A switch as one leaf: track, knob and label drawn by the backend.
Node toggleLeaf(ref Ui ui, bool on, scope const(char)[] label, MsgRef onPress) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = Kind.toggle;
    r.value = on;
    r.text = ui.intern(label);
    r.msg = onPress;
    return ui.leaf(r, 5 + label.cells, ui.env.controlRows);
}

/// A single-line text field; the caret comes from the element store.
Node textInputLeaf(ref Ui ui, scope const(char)[] value, int width, MsgRef onEdit) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = Kind.textInput;
    r.text = ui.intern(value);
    r.hasValue = false;
    r.msg = onEdit;
    r.caret = ui.peekState.caret;
    r.wMode = SizeMode.fixed;
    r.wValue = width;
    return ui.leaf(r, width, 1);
}

/// A clipped, scrolled column with a bar; the offset from the element store.
Node scrollViewBox(ref Ui ui, Sizing h, scope ChildFn[] children) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = Kind.scrollView;
    r.dir = Dir.column;
    r.wMode = SizeMode.grow;
    r.hMode = h.mode;
    r.hValue = h.value;
    r.clipY = true;
    r.pad.r = 1; // the bar's gutter
    r.scrollY = ui.peekState.scrollY;
    return ui.container(r, EnvOverride.init, false, children);
}

/// A virtual list: only the rows `[first, last)` are built (by the caller).
Node virtualListOpen(ref Ui ui, int count, int rowHeight, int first, Sizing h,
    scope ChildFn[] rows...) @safe pure nothrow @nogc
{
    NodeRec r;
    r.kind = Kind.virtualList;
    r.dir = Dir.column;
    r.wMode = SizeMode.grow;
    r.hMode = h.mode;
    r.hValue = h.value;
    r.value = count;
    r.gap = cast(ushort) rowHeight;
    r.data.a = first;
    r.pad.r = 1;
    r.scrollY = ui.peekState.scrollY;
    return ui.container(r, EnvOverride.init, false, rows);
}

// ── lists: keys are mandatory ───────────────────────────────────────────────

/// A range bound to the builder; offers `mapKeyed`/`mapByIndex`, no `map`.
struct UiRange(R)
{
    R range;
    Ui* ui;
}

/// ditto
auto toUi(R)(R r, return ref Ui ui) => UiRange!R(r, &ui);

/// Splices one keyed row per element into the argument position it occupies.
Node mapKeyed(alias key, alias row, R)(UiRange!R r)
{
    auto ui = r.ui;
    const pos = ui.nextPos;
    foreach (ref e; r.range)
    {
        ui.nextKeyed = true;
        ui.nextKey = hashOf(key(e));
        cast(void) ui.evalChild(pos, () => row(e));
    }
    ui.nextKeyed = false;
    return Node.none;
}

/// ditto, position as the key (static or append-only lists).
Node mapByIndex(alias row, R)(UiRange!R r)
{
    auto ui = r.ui;
    const pos = ui.nextPos;
    ulong i;
    foreach (ref e; r.range)
    {
        ui.nextKeyed = true;
        ui.nextKey = i++;
        cast(void) ui.evalChild(pos, () => row(e));
    }
    ui.nextKeyed = false;
    return Node.none;
}

// ── messages ────────────────────────────────────────────────────────────────

/// A constant message, copied into the frame's arena.
MsgRef on(M)(ref Ui ui, M value)
{
    static assert(__traits(isPOD, M), "a message is plain data: it is copied as bytes");
    ui.checkMsg(typeKey!M);
    return ui.addMsg(MsgRec(typeKey: typeKey!M, value: ui.keep(value), valueLen: M.sizeof));
}

/// A message built from a component's `int` payload. `fn` may not capture.
MsgRef on(alias fn)(ref Ui ui)
{
    ui.checkMsg(typeKey!(ReturnType!fn));
    return ui.addMsg(MsgRec(typeKey: typeKey!(ReturnType!fn), payload: &applyErased!fn,
        payloadKey: typeKey!(Parameters!fn[0])));
}

/// Lifts every message its child sends with `fn`.
Node mapMsg(alias fn)(ref Ui ui, scope ChildFn[] children...)
{
    alias From = Parameters!fn[0];
    alias To = ReturnType!fn;
    assert(typeKey!To == ui.msgKey, "mapMsg lifts into another type than its scope expects");
    const saved = ui.currentEnv;
    const savedKey = ui.msgKey;
    ExtRec e;
    e.map = MapRec(typeKey!From, typeKey!To, &applyErased!fn);
    NodeRec r;
    r.kind = Kind.mapMsg;
    r.ext = ui.addExt(e);
    const self = ui.open(r, EnvOverride.init, false);
    ui.msgKey = typeKey!From;
    foreach (i, child; children)
        cast(void) ui.evalChild(cast(uint) i, child);
    ui.msgKey = savedKey;
    ui.close(saved);
    return Node(self);
}

private void applyErased(alias fn)(scope const(void)* from, scope void* to) @system
{
    alias Src = const Parameters!fn[0];
    alias Dst = ReturnType!fn;
    emplace(cast(Dst*) to, fn(*cast(Src*) from));
}

/// A memo site keyed by `fn`'s arguments and the env (the seam a host uses
/// to splice last frame's subtree when the key is unchanged).
Node memo(alias fn, Args...)(ref Ui ui, auto ref const Args args)
{
    static assert(functionAttributes!fn & FunctionAttribute.pure_, "a memoised composite must be `pure`");
    ulong key = hashOf(ui.currentEnv);
    static foreach (i; 0 .. Args.length)
        key = mix(key, hashOf(args[i]));
    const saved = ui.currentEnv;
    ExtRec e;
    e.memoKey = key;
    NodeRec r;
    r.kind = Kind.memo;
    r.ext = ui.addExt(e);
    const self = ui.open(r, EnvOverride.init, false);
    cast(void) ui.evalChild(0, () => fn(ui, args));
    ui.close(saved);
    return Node(self);
}

// ── Q9:pointer: a pointer event resolved against the last painted frame ─────

/// What a drag handler's payload function receives (AUT7: the rectangles
/// are the ones the user saw).
struct PointerEvent
{
    int x, y;
    Rect target, parent;
}

/// Q9:pointer: delivers the message of `t` (the element a drag captured, in
/// the frame last painted) with the pointer and the target's (and its
/// parent's) rectangle as payload.
void dispatchPointer(Msg)(ref Ui ui, Node t, int px, int py, scope void delegate(Msg) @safe deliver)
{
    assert(t.isSet, "no captured element");
    const parent = ui[t].parent;
    ui.dispatch!(Msg, PointerEvent)(t, deliver,
        PointerEvent(px, py, ui.rectOf(t), parent == none ? Rect.init : ui.rectOf(Node(parent))));
}
