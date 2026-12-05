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
    surface, event, grid, caret, track, thumb,
    spaceMargin, spacePadding, // Round 2: the utopia demo's "show space" tints
}

enum Density : ubyte { comfortable, compact }

/// Context pushed by an element and read by everything built inside it.
struct Env
{
    Density density;
    bool disabled;
    /// The theme's control height in cells (1 on a terminal, 2 on touch).
    ubyte controlRows = 1;
    /// Round 2: `direction: rtl`, inherited (a grid's line 1 on the right, flex rows reversed).
    bool rtl;
    /// Round 2: a vertical writing mode (`vertical-lr`/`-rl`), inherited: the inline axis is vertical.
    bool vertical;
    /// Round 2: `vertical-rl`: blocks advance right to left.
    bool vrl;
    /// Round 2: a vertical mode whose dominant baseline is central (`text-orientation: mixed` or
    /// `upright`, inherited): a baseline synthesised from a box is halfway across it.
    bool central;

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
    ushort l, t, r, b; // Round 1: was ubyte (a 260 px padding wrapped to 4)
    static Pad all(ushort n) @safe pure nothrow @nogc => Pad(n, n, n, n);
    static Pad xy(ushort x, ushort y) @safe pure nothrow @nogc => Pad(x, y, x, y);
}

/// Round 2: margins (CSS Box Model §6); any side may be `auto` (the
/// alignment of a grid or flex item absorbs free space into it).
struct Margin
{
    int l, t, r, b;  // cells / px; may be negative
    ubyte autos;     // bit 0 left, 1 top, 2 right, 3 bottom
    ubyte pcts;      // the same bits: the value is a percentage of the containing block's width

    enum ubyte L = 1, T = 2, R = 4, B = 8;
    static Margin all(int v) @safe pure nothrow @nogc => Margin(v, v, v, v);
    bool any() const @safe pure nothrow @nogc => l || t || r || b || autos;
    /// Percentages resolved against containing-block width `cbW` (−1: indefinite, 0).
    Margin resolved(int cbW) const @safe pure nothrow @nogc
    {
        if (!pcts)
            return this;
        Margin m = this;
        int r1(int v, ubyte bit) => pcts & bit ? (cbW < 0 ? 0 : cast(int) (cast(long) cbW * v / 100)) : v;
        m.l = r1(l, L);
        m.t = r1(t, T);
        m.r = r1(r, R);
        m.b = r1(b, B);
        m.pcts = 0;
        return m;
    }
}

/// Round 2: a preferred aspect ratio (`aspect-ratio: w / h`); `w == 0`: none.
struct Ratio
{
    int w, h;
    bool active() const @safe pure nothrow @nogc => w > 0 && h > 0;
}

/// Round 2: CSS insets (`left`/`top`/`right`/`bottom`) of an absolutely
/// positioned box; `set` has the bits of the sides given (Margin's bits).
struct Inset
{
    int l, t, r, b;
    ubyte set, pcts;
}

/// Round 2: an intrinsic size keyword for `width`/`height` (with `Sizing.fit`).
enum SizeKey : ubyte { none, minContent, maxContent, fitContent, stretch }

/// Round 2: the CSS box properties a node carries out of line (`NodeRec.css`).
struct CssBox
{
    Margin margin;
    Sizing minW, maxW, minH, maxH; // `fit`: min `auto` / max `none`; `fixed`; `percent` of the containing block
    Ratio aspect;
    Inset inset;
    Pad border;     // how much of the padding is border, per side (the padding box: an abspos containing block)
    SizeKey wKey, hKey; // `width: min-content` …
    /// `min-width: min-content` …: an intrinsic size keyword as a min/max size (`minW` … stay `fit`)
    SizeKey minWKey, maxWKey, minHKey, maxHKey;
    Pad gutter;     // the part of `pad` (and `border`) that is a scrollbar gutter: no floor of the size
    bool staticPos; // `position: static`: no containing block for absolutely positioned descendants
    ubyte jSelf, aSelf; // `justify-self`/`align-self` (0 normal, 1 start, 2 end, 3 center, 4 stretch) where the core places it
    bool jSafe, aSafe;  // their `safe` keyword: an overflowing box goes to the inset-modified containing block's start
    Rect hoistCb;   // (layout) a hoisted abspos box's containing block, absolute, set by an ancestor grid
    bool hoistSet;
    Pad padPct;     // percentage paddings (of the containing block's width), on the sides in `padPctMask`
    ubyte padPctMask;
    Pad padBase;    // the padding without them (border, gutters)
    bool absolute;  // `position: absolute`: out of flow, placed by its parent's layout in a containing block
    bool borderBox; // CSS sizing: a used size is never below the padding and border
    /// `box-sizing: content-box` (`Lay.contentBox`): a percentage padding resolved against the containing
    /// block widens a fixed `w`/`h` (`wBase`/`hBase` before it) and a fixed min/max; a percentage min/max adds
    /// the whole padding and border
    bool contentBox;
    int wBase = -1, hBase = -1;
    bool any() const @safe pure nothrow @nogc
        => borderBox || contentBox || minWKey || maxWKey || minHKey || maxHKey || staticPos || jSelf || aSelf || jSafe || aSafe || border != Pad.init || gutter != Pad.init || padPctMask || wKey || hKey || margin.any || minW.mode != SizeMode.fit || maxW.mode != SizeMode.fit || minH.mode != SizeMode.fit
            || maxH.mode != SizeMode.fit || aspect.active || inset.set || absolute;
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
    Len padTop, padBottom, padLeft, padRight; // Round 2: override `padY`/`padX` on one side
    /// Q2:container: a query container: `Basis.container` lengths inside resolve
    /// against its border-box width, and its own width does not depend on its
    /// content (CSS `container-type: inline-size`).
    bool container;
    // Round 2: CSS box properties (out of line: `NodeRec.css`)
    Margin margin;
    Sizing minW, maxW, minH, maxH;
    Ratio aspect;
    Inset inset;
    bool absolute;
    bool borderBox;
    Pad border; // Round 2: the part of `pad` that is border (CSS: the padding box)
    SizeKey wKey, hKey; // Round 2: an intrinsic size keyword (`w`/`h` stay `fit`)
    SizeKey minWKey, maxWKey, minHKey, maxHKey; // Round 2: ditto as a min/max size (`minW` … stay `fit`)
    Pad gutter; // Round 2: scrollbar gutters inside `pad` (a box smaller than them squeezes them)
    Pad padPct; // Round 2: percentage paddings (`padPctMask` sides; `pad` holds the rest there)
    ubyte padPctMask;
    bool staticPos;     // Round 2: `position: static`
    ubyte jSelf, aSelf; // Round 2: self-alignment where the core places the box (an abspos box)
    bool jSafe, aSafe;  // Round 2: and their `safe` keyword
    /// Round 2: `box-sizing: content-box` for what the builder cannot add up front: `w`, `h` and the fixed
    /// min/max sizes hold the fixed padding and border already; a percentage padding and a percentage
    /// min/max size's padding and border are added when they resolve (`CssBox.contentBox`)
    bool contentBox;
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
    /// Round 2: out, its height is definite for its own layout (CSS: a stretched grid item, a flex
    /// item once its line is sized): percentages inside resolve against it, its rows are sized in it.
    bool definiteH;
}

/// Q2:baseline: what `measure` returns — a size and, optionally, the first
/// baseline (from the top of the content box; −1: none, synthesised from the
/// bottom edge).
struct Measured
{
    int w, h;
    int baseline = -1;
    int lastBaseline = -1; // Round 2: the last baseline (from the top of the content box; −1: none)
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
    bool placesAbsolute;   // Round 2: it places its absolutely positioned children (a grid: in grid areas)
    /// Round 2: the axes of its own (logical: 1 its inline, 2 its block) that the host it joined sizes, so
    /// its own size there is ignored (a subgrid's subgridded axes: its extent is its area's, css-grid-2 §9)
    ubyte hostSized;
    /// Round 2: a block container (block flow, line boxes): as a scroll container its baselines are still its
    /// content's in grid and flex alignment (a flex or grid container's are synthesised; an `inline-block`'s
    /// in a line is its margin edge, CSS 2 §10.8.1, which `Lines` applies)
    bool blockContainer;
    bool active() const @safe pure nothrow @nogc => arrange !is null;
}

/// Q2:participation: an opaque handle to an element of this frame, for a
/// layout that sizes its participants' children (subgrid).
struct Elem
{
    uint n = uint.max;
}

/// Round 2: a typed, owned record a child carries for its parent's layout
/// (`ui.itemData(GridItem(…))`): `LayoutData`'s four ints, unbounded.
struct ItemRef
{
    uint params = none, len;
    ulong kind;
    bool isSet() const @safe pure nothrow @nogc => params != none;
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
    bool resultKnown; // Round 1: its own `arrange` has run (`result` is published), not just its rect
}

/// What `arrange` may ask the core while it runs.
struct LayoutCtx
{
    private Ui* ui;
    private const(uint)[] kidNodes;
    private uint self = none; // Q9: the box whose layout is running
    /// Round 3: its writing mode, read once (every logical accessor asked it: two loads and a test each)
    private bool vmF, vrlF;

    /// The height child `i` needs at width `w` (height-for-width, LAY4).
    int heightFor(size_t i, int w) scope @safe pure nothrow @nogc => ui.heightFor(kidNodes[i], w);

    /// Scratch ints, valid until `arrange` returns. One call per `arrange`.
    int[] ints(size_t n) return scope @safe pure nothrow @nogc => ui.scratchInts(n);

    // ── Q9:ctx (A's additions) ──────────────────────────────────────────────

    /// Q9:result: publish one int about this layout's decision (how many
    /// toolbar items fit) for layouts that run later this frame.
    void setResult(int v) scope @safe pure nothrow @nogc { if (self != none) ui.nodes[self].result = v; }

    /// Round 1: this element shows nothing this frame (an empty overlay layer).
    void hideSelf() scope @safe pure nothrow @nogc { ui.nodes[self].hidden = true; }

    /// Round 1: close (or open) child `i`'s overlay state (a "»" layout hid).
    void commitOpen(size_t i, bool open) scope @safe pure nothrow @nogc
        => ui.queueWrite(StateWrite(ui.nodes[kidNodes[i]].id, StateField.open, open));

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
    bool heightDefinite() scope @safe pure nothrow @nogc
        => vm ? ui.nodes[self].wMode != SizeMode.fit // Round 2: logical (vm: the block size is the width)
            : ui.nodes[self].hMode != SizeMode.fit || ui.nodes[self].definiteH; // Round 2: or its parent made it so
    /// The rounding rule of this backend's integer geometry.
    Rounding rounding() scope @safe pure nothrow @nogc => ui.rounding;

    /// Q2:scratch: stack scratch, valid until this `measure`/`arrange` returns
    /// (re-entrant: a nested measure stacks above it).
    /// (Not `scope`-returning: the memory is the core's and outlives the call
    /// by contract — the one `@trusted` promise a layout author relies on.)
    T[] alloc(T)(size_t n) scope @trusted pure nothrow @nogc => (cast(Ui*) ui).scratchStack.alloc!T(n);
    /// Round 3: the same, not initialised, for plain data the caller assigns whole before reading (a grid's
    /// axis items: it allocates for the worst case, twice what it fills).
    T[] allocUninit(T)(size_t n) scope @trusted pure nothrow @nogc
    {
        import std.traits : hasIndirections;
        static assert(!hasIndirections!T, "allocUninit: only for plain data");
        return (cast(Ui*) ui).scratchStack.alloc!(T, false)(n);
    }

    // Q2:participation: handles, so a host can size its participants' children.
    Elem selfElem() scope @safe pure nothrow @nogc => Elem(self);
    Elem kid(size_t i) scope @safe pure nothrow @nogc => Elem(kidNodes[i]);
    size_t countOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].childCount;
    Elem kidOf(Elem e, size_t j) scope @safe pure nothrow @nogc => Elem(ui.kids[ui.nodes[e.n].kidStart + j]);
    bool floatingOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].floating;
    LayoutData dataOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].data;
    // Round 2: in a vertical writing mode (`vm`) a layout runs logically: "width" is the inline size
    // (physical height), "height" the block size (physical width); the core transposes its rectangles.
    private bool vm() const scope @safe pure nothrow @nogc => vmF;
    private bool vrl() const scope @safe pure nothrow @nogc => vrlF;
    int minContentOf(Elem e) scope @safe pure nothrow @nogc => !vm ? ui.intrinsicW(e.n, true) : logicalInline(e, true);
    int maxContentOf(Elem e) scope @safe pure nothrow @nogc => !vm ? ui.intrinsicW(e.n, false) : logicalInline(e, false);
    int heightForOf(Elem e, int w) scope @safe pure nothrow @nogc
        => !vm ? ui.heightFor(e.n, w) : ui.nodes[e.n].env.vertical ? ui.blockSizeAt(e.n, w)
            : ui.intrinsicW(e.n, false) + pctPadW(e, ui.nodes[e.n].cbW); // (an orthogonal horizontal child: its width,
            // max-content in an indefinite room; Round 3: plus its percentage padding at its containing block as now
            // set, as its arrange resolves it: fuzz seed 117267, a text −1 wide)
    // (Round 2: a vertical box's percentage padding at its containing block as it is now set: 0 while it is
    // indefinite, the area's once a grid places it)
    private int logicalInline(Elem e, bool min) scope @safe pure nothrow @nogc
        => ui.nodes[e.n].env.vertical ? (ui.nodes[e.n].hMode == SizeMode.fixed ? ui.clampSize(e.n, true, ui.nodes[e.n].hValue)
            : ui.clampSize(e.n, true, ui.inlineSize(e.n, min) + pctPadH(e, ui.nodes[e.n].cbW))) : ui.heightFor(e.n, ui.intrinsicW(e.n, min));
    private int pctPadW(Elem e, int cb) scope @safe pure nothrow @nogc // Round 3: ditto, left and right
    {
        if (cb < 0 || ui.nodes[e.n].css == none)
            return 0;
        ref const b = ui.cssTab[ui.nodes[e.n].css];
        int side(ubyte bit, ushort pct) => b.padPctMask & bit ? cast(int) (cast(long) cb * pct / 100) : 0;
        return side(Margin.L, b.padPct.l) + side(Margin.R, b.padPct.r);
    }
    private int pctPadH(Elem e, int cb) scope @safe pure nothrow @nogc
    {
        if (cb < 0 || ui.nodes[e.n].css == none)
            return 0;
        ref const b = ui.cssTab[ui.nodes[e.n].css];
        int side(ubyte bit, ushort pct) => b.padPctMask & bit ? cast(int) (cast(long) cb * pct / 100) : 0;
        return side(Margin.T, b.padPct.t) + side(Margin.B, b.padPct.b);
    }
    /// `e`'s first baseline at width `w`, from its top (none: its bottom edge). Round 2: across writing
    /// modes, in this layout's (logical) block axis: an item with no baseline there (an orthogonal one, or
    /// a vertical one without in-flow content) synthesises it at the line-under edge, which is the block
    /// end in horizontal-tb and vertical-rl and the block start in vertical-lr (css-align-3 §9.1); a
    /// vertical item in a vertical layout has its own, along its block axis (`blockBaselineAt`).
    int baselineOf(Elem e, int w) scope @safe pure nothrow @nogc => crossBaseline(e, w, false);
    /// Round 2: `e`'s last baseline at width `w`, from its top (none: its bottom edge), as `baselineOf`.
    int lastBaselineOf(Elem e, int w) scope @safe pure nothrow @nogc => crossBaseline(e, w, true);
    private int crossBaseline(Elem e, int w, bool last) scope @safe pure nothrow @nogc
    {
        const ie = ui.nodes[e.n].env;
        if (!vm && !ie.vertical)
            return last ? ui.lastBaselineFor(e.n, w) : ui.baselineFor(e.n, w);
        const under = !vm || vrl ? heightForOf(e, w) : 0; // the line-under edge
        if (!vm || !ie.vertical)
            return under;
        const b = ui.blockBaselineAt(e.n, w, last);
        if (b < 0 && ui.nodes[self].env.central) // (css-align-3 §9.1: the central baseline, halfway)
            return heightForOf(e, w) / 2;
        return b < 0 ? under : b; // (from the block start: the right in vertical-rl, as the logical view has it)
    }
    /// A fixed width (`Sizing.fixed`), or −1.
    int fixedWOf(Elem e) scope @safe pure nothrow @nogc
        => ui.nodes[e.n].wMode == SizeMode.fixed ? ui.nodes[e.n].wValue : -1;
    int fixedHOf(Elem e) scope @safe pure nothrow @nogc
        => ui.nodes[e.n].hMode == SizeMode.fixed ? ui.nodes[e.n].hValue : -1;
    /// Padding plus border on each side.
    Pad insetOf(Elem e) scope @safe pure nothrow @nogc
    {
        ref const r = ui.nodes[e.n];
        if (vm && vrl) // Round 2: logical (inline start = top, block start = right in vertical-rl)
            return Pad(sat16(r.pad.t + r.border), sat16(r.pad.r + r.border), sat16(r.pad.b + r.border), sat16(r.pad.l + r.border));
        if (vm) // Round 2: logical (inline start = top, block start = left)
            return Pad(sat16(r.pad.t + r.border), sat16(r.pad.l + r.border), sat16(r.pad.b + r.border), sat16(r.pad.r + r.border));
        return Pad(sat16(r.pad.l + r.border), sat16(r.pad.t + r.border), sat16(r.pad.r + r.border), sat16(r.pad.b + r.border));
    }
    /// Round 3: `insetOf` with a container `e`'s own lengths (its fluid padding) at border-box width `outerW`
    /// (−1: provisional), as its own queries read them, not at whatever basis the last context left (a grid
    /// sizing its columns read a container item's padding as its arrange had committed it: fuzz seed 109215)
    Pad insetAt(Elem e, int outerW) scope @safe pure nothrow @nogc
    {
        if (!ui.nodes[e.n].container || ui.nodes[e.n].basisW == outerW || ui.nodes[e.n].lens == none)
            return insetOf(e);
        // (its padding lengths only: re-basing its whole subtree, twice an item a solve, cost the grid pages
        // up to 12 %)
        ref const L = ui.lensTab[ui.nodes[e.n].lens];
        bool cb(in Len l) => l.isSet && l.basis == Basis.container;
        if (!cb(L.padX) && !cb(L.padY) && !cb(L.padT) && !cb(L.padB) && !cb(L.padL) && !cb(L.padR))
            return insetOf(e); // (no padding of its own basis)
        const savedPad = ui.nodes[e.n].pad;
        ui.lensPad(ui.nodes[e.n].pad, ui.lensTab[ui.nodes[e.n].lens], outerW >= 0 ? outerW : ui.surface.w);
        const p = insetOf(e);
        ui.nodes[e.n].pad = savedPad;
        return p;
    }
    /// Round 1: a length in `e`'s params resolved against `e`'s basis (a
    /// host solving a participant's own tracks).
    int resolveOf(Elem e, in Len l) scope @safe pure nothrow @nogc => ui.resolveLen(e.n, l);
    int resolve64Of(Elem e, in Len l) scope @safe pure nothrow @nogc => ui.resolveLen64(e.n, l);
    /// Round 1: `e`'s width and height sizing (a percent resolves against its grid area).
    Sizing widthOf(Elem e) scope @safe pure nothrow @nogc => vm ? Sizing(ui.nodes[e.n].hMode, ui.nodes[e.n].hValue)
        : Sizing(ui.nodes[e.n].wMode, ui.nodes[e.n].wValue);
    Sizing heightOf(Elem e) scope @safe pure nothrow @nogc => vm ? Sizing(ui.nodes[e.n].wMode, ui.nodes[e.n].wValue)
        : Sizing(ui.nodes[e.n].hMode, ui.nodes[e.n].hValue);
    /// Round 1: whether `e` clips (a scroll container: its automatic minimum is 0, CSS Grid §6.6).
    bool clipsOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].clipX || ui.nodes[e.n].clipY;
    /// Round 2: what a percentage size of `e` resolves against (`height`: its parent's known or fixed
    /// content height; else the containing-block width its parent set, or its parent's fixed content
    /// width); −1: indefinite.
    int pctBaseOf(Elem e, bool height) scope @safe pure nothrow @nogc
    {
        ref const r = ui.nodes[e.n];
        if (r.parent == none)
            return height ? -1 : r.cbW;
        if (height)
            return ui.knownHeight(r.parent);
        ref const p = ui.nodes[r.parent];
        return r.cbW >= 0 ? r.cbW : p.wMode == SizeMode.fixed
            ? ui.clampSize(r.parent, false, p.wValue, -1, -1, false) - p.pad.l - p.pad.r - 2 * p.border : -1;
    }
    /// Round 2: whether `e` has a baseline of its own in this layout's block axis (text, or in-flow
    /// content, in a parallel writing mode, and no scroll container): else it is synthesised from an edge.
    bool ownBaselineOf(Elem e) scope @safe pure nothrow @nogc
    {
        ref const r = ui.nodes[e.n];
        if (r.env.vertical != ui.nodes[self].env.vertical || (r.css != none && (r.clipX || r.clipY)))
            return false;
        if (r.kind == Kind.text)
            return true;
        foreach (c; ui.kids[r.kidStart .. r.kidStart + r.childCount])
            if (!ui.nodes[c].floating)
                return true;
        return false;
    }

    // ── Round 2: CSS box properties ─────────────────────────────────────────

    /// `e`'s margins, min/max sizes, aspect ratio, insets (defaults when none).
    CssBox cssOf(Elem e) scope @safe pure nothrow @nogc => vm ? transposed(ui.cssOf(e.n), vrl) : ui.cssOf(e.n);
    CssBox selfCss() scope @safe pure nothrow @nogc => vm ? transposed(ui.cssOf(self), vrl) : ui.cssOf(self);
    /// Round 2: single properties, without copying the record (the hot paths ask these).
    bool hasCss(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css != none;
    SizeKey wKeyOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css == none ? SizeKey.none
        : vm ? ui.cssTab[ui.nodes[e.n].css].hKey : ui.cssTab[ui.nodes[e.n].css].wKey;
    SizeKey hKeyOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css == none ? SizeKey.none
        : vm ? ui.cssTab[ui.nodes[e.n].css].wKey : ui.cssTab[ui.nodes[e.n].css].hKey;
    Ratio aspectOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css == none ? Ratio.init
        : vm ? Ratio(ui.cssTab[ui.nodes[e.n].css].aspect.h, ui.cssTab[ui.nodes[e.n].css].aspect.w) : ui.cssTab[ui.nodes[e.n].css].aspect;
    Margin marginOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css == none ? Margin.init
        : vm ? transposed(ui.cssTab[ui.nodes[e.n].css].margin, vrl) : ui.cssTab[ui.nodes[e.n].css].margin;
    /// Round 2: `e`'s min (`isMax`: max) size in an axis, border box (`Ui.limitSize`): `dflt` when `auto`/`none`.
    int limitOf(Elem e, bool height, bool isMax, int cb, int dflt, bool keys = true) scope @safe pure nothrow @nogc
        => ui.limitSize(e.n, height != vm, isMax, cb, dflt, -1, keys);
    /// `v` clamped by `e`'s min-/max-width (`height`: -height), percentages of `cb` (−1: indefinite);
    /// Round 2: an intrinsic keyword min/max height is its content height at width `w` (−1: unknown).
    int clampOf(Elem e, bool height, int v, int cb = -1, int w = -1) scope @safe pure nothrow @nogc
        => ui.clampSize(e.n, height != vm, v, cb, vm ? -1 : w);
    /// `e`'s content min-/max-content width, whatever its own width (a flex item's content size suggestion).
    int contentWOf(Elem e, bool min) scope @safe pure nothrow @nogc => ui.contentWidth(e.n, min);
    /// Round 2: whether absolutely positioned `e`'s height is definite for its content: not `auto`, or
    /// both block-axis insets set (css-position-3 §4: the inset-modified containing block sizes it).
    bool absDefiniteHOf(Elem e) scope @safe pure nothrow @nogc
        => ui.nodes[e.n].hMode != SizeMode.fit || (!vm && ui.nodes[e.n].css != none
            && (ui.cssTab[ui.nodes[e.n].css].inset.set & (Margin.T | Margin.B)) == (Margin.T | Margin.B));
    /// Round 2: absolutely positioned child `i`'s border box in containing block `cb` (content-box
    /// coordinates), with self-alignments (`GA` order: 0 normal, 1 start, 2 end, 3 center, 4 stretch).
    Rect absoluteIn(size_t i, Rect cb, ubyte ja, ubyte aa, bool jSafe = false, bool aSafe = false, bool rtl = false)
        scope @safe pure nothrow @nogc
    {
        if (!vm)
            return ui.absoluteRect(kidNodes[i], cb, ja, aa, jSafe, aSafe, rtl);
        // (vertical-rl: the logical block axis, physical x, runs right to left)
        const r = ui.absoluteRect(kidNodes[i], Rect(cb.y, cb.x, cb.h, cb.w), aa, ja, aSafe, jSafe, false, Rect(0, 0, -1, -1), vrl);
        return Rect(r.y, r.x, r.h, r.w); // (vm: logical in, logical out)
    }
    /// Round 2: the inherited direction of this box (`Env.rtl`) and of `e`.
    bool rtl() scope @safe pure nothrow @nogc => ui.nodes[self].env.rtl;
    bool rtlOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].env.rtl;
    /// Round 2: `e`'s environment (its writing mode and direction), and this box's.
    Env envOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].env;
    Env selfEnv() scope @safe pure nothrow @nogc => ui.nodes[self].env;
    /// Round 2: `e`'s percentage padding resolves against containing-block width `cbW` (set it before
    /// querying or arranging `e`; −1: indefinite).
    void cbOf(Elem e, int cbW) scope @safe pure nothrow @nogc => ui.setCb(e.n, cbW);
    /// Round 2: `e`'s percentage padding along our inline axis at containing-block width `cb` (its intrinsic
    /// sizes count it as 0, cyclic).
    int pctPadWOf(Elem e, int cb) scope @safe pure nothrow @nogc
    {
        if (cb < 0 || ui.nodes[e.n].css == none)
            return 0;
        ref const b = ui.cssTab[ui.nodes[e.n].css];
        int side(ubyte bit, ushort pct) => b.padPctMask & bit ? cast(int) (cast(long) cb * pct / 100) : 0;
        return vm ? 0 : side(Margin.L, b.padPct.l) + side(Margin.R, b.padPct.r); // (vm: `logicalInline` adds it)
    }
    /// Round 2: `e`'s relative offsets resolve their percentages against a `w` × `h` box (its grid area).
    void relativeCbOf(Elem e, int w, int h) scope @safe pure nothrow @nogc
    {
        ui.nodes[e.n].relCbW = vm ? h : w;
        ui.nodes[e.n].relCbH = vm ? w : h;
    }
    /// Round 2: whether `e`'s width may follow its height (an aspect ratio under a percentage height chain).
    bool heightDepOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].heightDep;
    /// Round 2: `e`'s min-/max-content width when its border-box height is `h`.
    int intrinsicAtHeight(Elem e, bool min, int h) scope @safe pure nothrow @nogc
    {
        ref const r = ui.nodes[e.n];
        return ui.intrinsicWAtHeight(e.n, min, h - r.pad.t - r.pad.b - 2 * r.border);
    }
    /// Round 2: `e` is an orthogonal flow here (its writing mode's inline axis is not ours).
    bool orthogonalOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].env.vertical != ui.nodes[self].env.vertical;
    /// Round 2: a vertical `e`'s block size (width) given inline room `inl` (height; int.max: none).
    int blockSizeOf(Elem e, int inl) scope @safe pure nothrow @nogc
        => vm ? ui.heightFor(e.n, fitInline(e, inl)) : ui.blockSizeAt(e.n, inl); // (vm: e is horizontal, ours vertical)
    /// Round 2: an orthogonal (vertical) `e`'s first/last baseline in inline room `inl` (its border box),
    /// from its block-start edge (the right in vertical-rl); −1: none. In a vertical layout's view, a
    /// horizontal `e`'s from its top at physical width `inl` (none: its bottom edge).
    int blockBaselineOf(Elem e, int inl, bool last) scope @safe pure nothrow @nogc
        => vm ? (last ? ui.lastBaselineFor(e.n, fitInline(e, inl)) : ui.baselineFor(e.n, fitInline(e, inl)))
            : ui.blockBaselineAt(e.n, inl, last);
    /**
    Round 2: in a vertical layout, a horizontal `e`'s physical width in inline room `inl`: fit-content
    (css-writing-modes-4 §7.3: an orthogonal flow is as wide as its max-content inline size in an
    indefinite room, int.max). Taking the room itself as its width let an aspect ratio turn an
    indefinite room into an unbounded height (the fuzzer: a vertical box over horizontal grids).
    */
    private int fitInline(Elem e, int inl) scope @safe pure nothrow @nogc
    {
        const mx = ui.intrinsicW(e.n, false);
        if (inl >= mx)
            return mx;
        const mn = ui.intrinsicW(e.n, true);
        return inl > mn ? inl : mn;
    }
    /// Round 2: a vertical `e`'s min-/max-content inline size (height).
    int inlineSizeOf(Elem e, bool min) scope @safe pure nothrow @nogc
        => vm ? ui.intrinsicW(e.n, min) : ui.clampSize(e.n, true, ui.inlineSize(e.n, min));
    /// Round 2: whether `e` is `position: static` (no containing block for abspos descendants).
    bool staticOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css != none && ui.cssTab[ui.nodes[e.n].css].staticPos;
    /// Round 2: hand abspos descendant `d`, hoisted through static boxes, its containing block `rel`
    /// (this grid's content-box coordinates).
    void hoist(Elem d, Rect rel) scope @safe pure nothrow @nogc => ui.setHoistCb(self, d.n, rel);
    /// Whether `e` is out of flow (absolutely positioned: its parent's layout places it).
    bool absoluteOf(Elem e) scope @safe pure nothrow @nogc => ui.nodes[e.n].css != none && ui.cssTab[ui.nodes[e.n].css].absolute;

    /// Whether `e` joined `host` (it declared `hostKind` = host's kind and `host` is its nearest such ancestor).
    bool participantOf(Elem e, Elem host) scope @safe pure nothrow @nogc => ui.nodes[e.n].host == host.n;
    /// The layout params of `e` if its layout is a `P`, else null.
    const(P)* paramsOf(P)(Elem e) scope @trusted pure nothrow @nogc // the frame arena: valid all frame
        => cast(const(P)*) ui.paramsPtr(e.n, typeKey!P);
    /// Round 2: `e`'s item record (`ui.itemData`) if it is a `P`, else null.
    const(P)* itemOf(P)(Elem e) scope @trusted pure nothrow @nogc // the frame arena: valid all frame
        => cast(const(P)*) ui.itemPtr(e.n, typeKey!P);
    /// Establishes `e`'s layout context at border-box width `outerW` before
    /// its children are queried: a container re-resolves its lengths.
    /// Round 1: until this `measure`/`arrange`/`intrinsic` call returns.
    void enter(Elem e, int outerW) scope @safe pure nothrow @nogc => ui.pushBasis(e.n, outerW);
    /// Hands participant `e` data for its own layout (subgrid: the resolved
    /// track lines). Changed data invalidates `e`'s subtree caches.
    void publish(Elem e, scope const(int)[] data) scope @safe pure nothrow @nogc => ui.publish(e.n, data);
    /// Round 3: the line-budget protocol (css-overflow-4 §4.1: a line clamp's lines run on through nested
    /// blocks). `e`'s height at width `w` when at most `budget` (≥ 0) of its lines count, and how many it
    /// consumed; the budget is part of the query's key. A negative budget is none (a plain `heightForOf`).
    int heightForBudget(Elem e, int w, int budget, out int consumed) scope @safe pure nothrow @nogc
    {
        if (budget < 0 || vm || ui.nodes[e.n].env.vertical) // (horizontal block flow only)
        {
            consumed = 0;
            return heightForOf(e, w);
        }
        ui.consumedNow = 0;
        ui.budgetNow = budget;
        const h = heightForOf(e, w);
        ui.budgetNow = -1; // (a fixed height asks no query)
        consumed = ui.consumedNow;
        return h;
    }
    /// Round 3: `e`'s last baseline at width `w` under line budget `budget` (the clamp line's).
    int lastBaselineBudget(Elem e, int w, int budget) scope @safe pure nothrow @nogc
    {
        if (budget < 0 || ui.nodes[e.n].env.vertical || vm)
            return lastBaselineOf(e, w);
        ui.budgetNow = budget;
        const b = lastBaselineOf(e, w);
        ui.budgetNow = -1;
        return b;
    }
    /// Round 3: the line budget this layout runs under (−1: none): the one its height (or last baseline) was
    /// asked under, or, arranging, the one its parent's arrange handed it (`handBudget`).
    int lineBudget() const scope @safe pure nothrow @nogc => ui.budgetNode == self ? ui.budgetSelf : -1;
    /// Round 3: the lines this layout used of its budget.
    void linesUsed(int n) scope @safe pure nothrow @nogc
    {
        if (ui.budgetNode == self)
            ui.consumedSelf = n;
    }
    /// Round 3: arranging, hands child `i` the line budget its height was asked under, so it ends at the
    /// clamp line when it lays itself out.
    void handBudget(size_t i, int budget) scope @safe pure nothrow @nogc
    {
        if (budget >= 0)
            ui.armBudgets ~= Ui.ArmBudget(kidNodes[i], budget);
    }

    /// Round 3: a per-frame memo for a layout's own intermediate results about `e` (Grid: its placement),
    /// keyed by everything they depend on. `memoOf` is valid until the next `memoize`; copy it out.
    const(ubyte)[] memoOf(Elem e, ulong key) return scope @safe pure nothrow @nogc
    {
        auto m = ui.memoGet(e.n, key);
        ui.count(m is null ? ui.stats.memoMisses : ui.stats.memoHits);
        return m;
    }
    void memoize(Elem e, ulong key, scope const(ubyte)[] data, scope const(ubyte)[] more = null) scope @safe pure nothrow @nogc
        => ui.memoPut(e.n, key, data, more);
    /// Round 2: whether the measure running was asked for its last baseline (`Measured.lastBaseline`; else it
    /// may leave it −1)
    bool wantsLastBaseline() scope @safe pure nothrow @nogc => ui.wantLast;
    /// What this box's host published to it (empty when none). Round 2: a copy in this call's scratch: the
    /// publication store grows (and moves) when this layout publishes to its own participants, which left a
    /// slice into it dangling (`subgrid-baseline-009`: a nested subgrid read its host's tracks as garbage).
    const(int)[] fromHost() scope @safe pure nothrow @nogc
    {
        const src = ui.published(self);
        if (src.length == 0)
            return null;
        auto copy = alloc!int(src.length);
        copy[] = src[];
        return copy;
    }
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
    static assert(__traits(isPOD, L) && ownable!L, "a layout's params are plain data the frame owns: arrays are copied, "
        ~ "pointers, classes and delegates are rejected");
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
    static if (__traits(hasMember, L, "placesAbsolute"))
        c.placesAbsolute = L.placesAbsolute;
    static if (__traits(hasMember, L, "blockContainer"))
        c.blockContainer = L.blockContainer;
    static if (__traits(hasMember, L, "hostSized"))
        if (L.participates(params))
            c.hostSized = L.hostSized(params);
    return c;
}

/// Round 2: a child's item record for its parent's layout (`ctx.itemOf!P`): owned like params.
ItemRef itemData(P)(ref Ui ui, in P record)
{
    static assert(__traits(isPOD, P) && ownable!P, "an item record is plain data the frame owns");
    return ItemRef(ui.keep(record), P.sizeof, typeKey!P);
}

/// A painter is a POD struct with `static void paint(in P, Rect, ref DrawList)`.
Painter painter(P)(ref Ui ui, in P params)
{
    static assert(__traits(isPOD, P) && ownable!P, "a painter's params are plain data the frame owns");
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
enum StateField : ubyte { scrollY, anchorKey, anchorIdx, anchorOff, revealed, open }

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
    /// Round 1: a hash of every (row, known height): B's settle check compared total and count,
    /// so heights [1, 3] becoming [3, 1] looked settled.
    ulong contentHash;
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
        contentHash = 0;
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
        else
            contentHash ^= mix(i + 1, known[i]);
        contentHash ^= mix(i + 1, h);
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
    package RawBuffer!Entry entries;
    private size_t used;
    @disable this(this);

    size_t bytes() const @safe pure nothrow @nogc => entries.capacityBytes;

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

    private static struct Entry { ulong key; Rect from, to; int start = -1; uint seen; }
    private static struct Snap { ulong key; uint opStart, opLen; int start; Rect clip; }
    private RawBuffer!Entry entries;
    private RawBuffer!Snap[2] cand;     // this and last frame's exit snapshots
    private RawBuffer!DrawOp[2] candOps;
    private RawBuffer!char[2] candText;
    private int cur;
    private RawBuffer!Snap ghosts;
    private RawBuffer!DrawOp ghostOps;
    private RawBuffer!char ghostText;
    private RawBuffer!ulong present;
    private uint seq; // paints so far (Round 1: an entry unseen and settled is dropped)
    @disable this(this);

    size_t entryCount() const @safe pure nothrow @nogc => entries.length;
    size_t bytes() const @safe pure nothrow @nogc => entries.capacityBytes + cand[0].capacityBytes + cand[1].capacityBytes
        + candOps[0].capacityBytes + candOps[1].capacityBytes + candText[0].capacityBytes + candText[1].capacityBytes
        + ghosts.capacityBytes + ghostOps.capacityBytes + ghostText.capacityBytes + present.capacityBytes;
    size_t ghostCount() const @safe pure nothrow @nogc => ghosts.length;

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
    /// frame lacks become ghosts, starting now. Round 1: finished ghosts and
    /// settled entries not painted last frame are reclaimed one by one.
    package void beginPaint(ref const Ui ui, int now) @safe pure nothrow @nogc
    {
        seq++;
        present.clear();
        foreach (ref r; ui.nodes[])
            if (r.animExit && !r.hidden)
                present ~= r.animKey;
        // compact: live ghosts keep their ops and text, in order
        {
            size_t keep, opAt, textAt;
            foreach (i; 0 .. ghosts.length)
            {
                auto g = ghosts[i];
                if (now - g.start >= duration)
                    continue;
                const ops = g.opStart;
                foreach (k; 0 .. g.opLen)
                {
                    auto op = ghostOps[ops + k];
                    if (op.text.isSet)
                    {
                        foreach (c; 0 .. op.text.length)
                            ghostText[textAt + c] = ghostText[op.text.start + c];
                        op.text = TextId(cast(uint) textAt, op.text.length);
                        textAt += op.text.length;
                    }
                    ghostOps[opAt + k] = op;
                }
                g.opStart = cast(uint) opAt;
                opAt += g.opLen;
                ghosts[keep++] = g;
            }
            ghosts.length = keep;
            ghostOps.length = opAt;
            ghostText.length = textAt;
        }
        {
            size_t keep;
            foreach (i; 0 .. entries.length)
            {
                const e = entries[i];
                const running = e.start >= 0 && now - e.start < duration;
                if (e.seen + 1 >= seq || running)
                    entries[keep++] = e;
            }
            entries.length = keep;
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
            ghosts ~= Snap(s.key, at, s.opLen, now, s.clip);
        }
        cur ^= 1;
        cand[cur].clear();
        candOps[cur].clear();
        candText[cur].clear();
    }

    /// After an animated element painted its subtree into `list[opStart .. $]`;
    /// returns the rect it is presented at (Round 1: hit testing uses it).
    /// The element's own background and frame take the interpolated size;
    /// its content moves with it.
    package Rect painted(ulong key, bool exit, Rect rect, uint node, ref DrawList list, size_t opStart, int now,
        ref const TextStore texts, Rect clip) @safe pure nothrow @nogc
    {
        size_t i;
        for (; i < entries.length && entries[i].key != key; i++) {}
        if (i == entries.length)
            entries ~= Entry(key, rect, rect, -1);
        ref e = entries[i];
        e.seen = seq;
        const running = e.start >= 0 && now - e.start < duration;
        if (e.to != rect) // it moved (or resized): FLIP from where it is drawn now
        {
            e.from = running ? lerp(e.from, e.to, now - e.start, duration) : e.to;
            e.to = rect;
            e.start = now;
        }
        Rect at = rect;
        if (e.start >= 0 && now - e.start < duration)
        {
            at = lerp(e.from, e.to, now - e.start, duration);
            const dx = at.x - rect.x, dy = at.y - rect.y;
            foreach (ref op; list.ops[][opStart .. $])
            {
                if (op.node == node && (op.kind == OpKind.rect || op.kind == OpKind.frame))
                {
                    op.x = at.x;
                    op.y = at.y;
                    op.w = at.w;
                    op.h = at.h;
                    continue;
                }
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
            const ca = cast(uint) candOps[cur].length;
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
            cand[cur] ~= Snap(key, ca, cast(uint) (list.length - opStart), 0, clip);
        }
        return at;
    }

    /// The fading ghosts, in the clip they were painted in; their text goes
    /// into the frame's text store (Round 1: no literal aliasing ghost storage).
    package void paintGhosts(ref DrawList list, int now, ref TextStore texts) @safe pure nothrow @nogc
    {
        foreach (ref g; ghosts[])
        {
            const dt = now - g.start;
            if (dt >= duration)
                continue;
            const clipped = g.clip.w < (1 << 30);
            if (clipped)
                list.ops ~= DrawOp(OpKind.clipPush, Slot.none, g.clip.x, g.clip.y, g.clip.w, g.clip.h);
            foreach (op; ghostOps[g.opStart .. g.opStart + g.opLen])
            {
                if (op.text.isSet)
                    op.text = texts.intern(ghostText[op.text.start .. op.text.start + op.text.length]);
                op.alpha = cast(ubyte) (255 - 255 * dt / duration);
                list.ops ~= op;
            }
            if (clipped)
                list.ops ~= DrawOp(OpKind.clipPop);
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
    bool revMain; // Round 2: a row placed right to left (a block flow in `vertical-rl`)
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
    // Round 1
    uint groupScope = none; // the size scope a `Sizing.group` member joined
    uint outerBasis = none; // a container's own enclosing container (its width resolves there)
    bool groupBelow;     // it or a descendant is a size-group member (its answers depend on the group)
    bool fitStable;      // at any width ≥ its fit width, its height is its close-time fit height
    bool arranged;       // its own `arrange` has run (what it published is final)
    bool presented;      // painted away from its layout rect (a FLIP): hit at presX…
    int presX, presY, presW, presH;
    // Round 2
    uint css = none;     // index into `cssTab` (margins, min/max sizes, aspect ratio, insets)
    int cbW = -1;        // the containing-block width its percentage padding resolved against (`setCb`)
    int knownH = -1;     // a content-box height known while its intrinsic width is asked (`pushKnownH`)
    bool heightDep;      // it or a descendant has an aspect ratio and a percentage height (its width may follow a height)
    int relCbW = -1, relCbH = -1; // Round 2: the box its relative offsets' percentages resolve against (a grid area), −1: the parent's content box
    bool definiteH;      // its parent's layout made its height definite (`Child.definiteH`)
    // Round 3
    bool kidsCss;        // a child has CSS box properties (`css`): else its flow loops skip their margin and clamp tests
}

/// Q2:len: an element's lengths, kept until layout resolves them.
struct LenRec
{
    Len w, gap, padX, padY, size;
    ulong textHash;
    Len h, padT, padB, padL, padR; // Round 2: a fluid height; a side's padding of its own // a text's content hash: the shaping cache's key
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
    ulong duplicateKeys; // Round 1: sibling keys seen twice this frame (AUT19)
    ulong leafC;         // Round 1: leaf heights computed (uncached: a scan is cheaper than a lookup)
    ulong memoHits, memoMisses; // Round 3: layouts' per-frame memos (Grid's placement)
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

    private void put(ulong key, Ext e, uint stamp = uint.max) @safe pure nothrow @nogc
    {
        if ((used + 1) * 2 > entries.length)
            rehash(entries.length ? entries.length * 2 : 256);
        const mask = entries.length - 1;
        size_t i = key & mask;
        for (; entries[i].key != 0; i = (i + 1) & mask) {}
        entries[i] = Entry(key, e, stamp == uint.max ? frame : stamp);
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
                put(e.key, e.ext, e.frame); // Round 1: keep the use stamps (rehashing marked them all as used now)
    }
}

/**
Round 1: the frame's non-moving store for what params and messages point
at. `Ui.keep` copies a value and then every array reachable from it here, so
the stored value owns its data for the frame: nothing the caller owns (its
stack, a mutable array it may change before layout) is read after the call.
Chunks are kept across frames; a request larger than a chunk gets its own.
*/
struct FrameStore
{
    private enum chunk = 64 << 10;
    private RawBuffer!(ubyte*) chunks, big;
    private size_t cur, at;
    @disable this(this);

    ~this() @trusted pure nothrow @nogc
    {
        import core.memory : pureFree;
        foreach (p; chunks[])
            pureFree(p);
        foreach (p; big[])
            pureFree(p);
    }

    size_t bytes() const @safe pure nothrow @nogc => chunks.length * chunk;

    void reset() @trusted pure nothrow @nogc
    {
        import core.memory : pureFree;
        cur = at = 0;
        foreach (p; big[])
            pureFree(p);
        big.clear();
    }

    void[] alloc(size_t bytes) @trusted pure nothrow @nogc
    {
        import core.memory : pureMalloc;
        bytes = (bytes + 15) & ~cast(size_t) 15;
        if (bytes > chunk)
        {
            auto p = cast(ubyte*) pureMalloc(bytes);
            assert(p !is null, "out of memory");
            big ~= p;
            return p[0 .. bytes];
        }
        if (chunks.length == 0 || at + bytes > chunk)
        {
            if (chunks.length)
                cur++;
            at = 0;
            if (cur == chunks.length)
            {
                auto p = cast(ubyte*) pureMalloc(chunk);
                assert(p !is null, "out of memory");
                chunks ~= p;
            }
        }
        auto r = chunks[cur][at .. at + bytes];
        at += bytes;
        return r;
    }
}

/// Round 1: whether `T` can be owned by the frame: plain data whose only
/// indirections are arrays (copied, recursively). Pointers, classes,
/// delegates, associative arrays and unions holding indirections cannot.
template ownable(T)
{
    import std.traits : isPointer, isAssociativeArray, hasIndirections, isDelegate, isFunctionPointer;
    import std.sumtype : isSumType;
    static if (is(T == class) || is(T == interface) || isPointer!T || isAssociativeArray!T || isDelegate!T)
        enum ownable = false;
    else static if (isFunctionPointer!T)
        enum ownable = true; // code, not data: lives forever
    else static if (isSumType!T)
        enum ownable = allOwnable!(T.Types);
    else static if (is(T == union))
        enum ownable = !hasIndirections!T;
    else static if (is(T == struct))
        enum ownable = allOwnable!(typeof(T.tupleof));
    else static if (is(T : E[n], E, size_t n))
        enum ownable = ownable!E;
    else static if (is(T : E[], E))
        enum ownable = ownable!E;
    else
        enum ownable = true;
}

private template allOwnable(Ts...)
{
    static if (Ts.length == 0)
        enum allOwnable = true;
    else
        enum allOwnable = ownable!(Ts[0]) && allOwnable!(Ts[1 .. $]);
}

/// Copies every array reachable from `v` into `store` and points `v` at the copies.
package void own(T)(ref FrameStore store, ref T v) @trusted
{
    import std.traits : Unqual;
    import std.sumtype : isSumType, match;
    static assert(ownable!T, T.stringof ~ " holds a pointer, class, delegate or associative array");
    static if (isSumType!T)
    {
        alias U = Unqual!T;
        auto u = cast(U*) &v;
        *u = (*u).match!((ref x) { auto y = x; own(store, y); return U(y); });
    }
    else static if (is(T == struct))
    {
        foreach (ref f; (*cast(Unqual!T*) &v).tupleof)
            own(store, f);
    }
    else static if (is(T : E[n], E, size_t n))
    {
        foreach (ref e; *cast(Unqual!E[n]*) &v)
            own(store, e);
    }
    else static if (is(T : E[], E))
    {
        alias M = Unqual!E;
        if (v.length == 0)
        {
            *cast(M[]*) &v = null;
            return;
        }
        auto mem = cast(M[]) (store.alloc(M.sizeof * v.length)[0 .. M.sizeof * v.length]);
        const bytes = M.sizeof * v.length;
        if (bytes <= 64) // Round 3: most are short (a line name, a track list): a loop, not a library call each
            foreach (i; 0 .. bytes)
                (cast(ubyte*) mem.ptr)[i] = (cast(const(ubyte)*) v.ptr)[i];
        else
            (cast(ubyte[]) mem)[] = (cast(const(ubyte)*) v.ptr)[0 .. bytes];
        foreach (ref e; mem)
            own(store, e);
        *cast(M[]*) &v = mem;
    }
}

/// Q2:scratch: a non-moving stack of 1 MiB chunks, retained across frames.
struct ScratchStack
{
    private enum chunk = 1 << 20;
    private RawBuffer!(ubyte*) chunks;
    private RawBuffer!(ubyte*) bigs; // Round 1: requests beyond a chunk get their own block (was an assert)
    private size_t cur, at;
    @disable this(this);

    ~this() @trusted pure nothrow @nogc
    {
        import core.memory : pureFree;
        foreach (p; chunks[])
            pureFree(p);
        foreach (p; bigs[])
            pureFree(p);
    }

    struct Mark { size_t cur, at, bigs; }
    Mark mark() const @safe pure nothrow @nogc => Mark(cur, at, bigs.length);
    size_t bytes() const @safe pure nothrow @nogc => chunks.length * chunk;
    void release(Mark m) @trusted pure nothrow @nogc
    {
        import core.memory : pureFree;
        cur = m.cur;
        at = m.at;
        foreach (p; bigs[][m.bigs .. $])
            pureFree(p);
        bigs.length = m.bigs;
    }

    T[] alloc(T, bool initialise = true)(size_t n) @trusted pure nothrow @nogc
    {
        import core.memory : pureMalloc;
        assert(n <= size_t.max / T.sizeof / 2, "scratch request overflows");
        const bytes = (n * T.sizeof + 15) & ~cast(size_t) 15;
        if (bytes > chunk)
        {
            auto big = cast(T*) pureMalloc(bytes);
            assert(big !is null, "out of memory");
            bigs ~= cast(ubyte*) big;
            auto rb = big[0 .. n];
            static if (initialise)
                foreach (ref e; rb)
                    e = T.init;
            return rb;
        }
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
        static if (initialise)
            foreach (ref e; r)
                e = T.init;
        return r;
    }
}

private struct MapRec
{
    ulong from, to;
    ApplyThunk apply;
    uint parent = none; // Round 1: the enclosing mapMsg scope
}

/// Round 1: a store read made inside a memo site.
private struct MemoDep { ulong id, hash; }

/// Round 1: a memo site: its root, its key, its recorded reads.
private struct MemoRec
{
    uint node;
    ulong key;
    uint depsFrom, depsTo;
    Surface surface;
    const(Theme)* theme;
}

private alias ApplyThunk = void function(scope const(void)* from, scope void* to) @system;

/// A node's out-of-line extras: custom layout, painter, `mapMsg`, `memo`,
/// `layoutBuilder`.
private struct ExtRec
{
    CustomLayout custom;
    ItemRef item; // Round 2: a typed record its parent's layout reads (a grid item's placement)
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
    uint map = none; // Round 1: the mapMsg chain it was created under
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
    /// Round 2: layout units per unit (1: whole units; 64: 1/64 px, as a browser's LayoutUnit).
    /// Lengths given to the core are then in layout units; `rectOf` rounds edges back.
    int layoutScale = 1;
    /// Whether intrinsic queries are cached (off: to measure what the cache saves).
    bool intrinsicCache = true;
    // Round 1: same-build ablation switches (the bench attributes the Q2-on-Q9 cost with them)
    /// Count `stats` (off: no instrumentation).
    bool countStats = true;
    /// Q2's dispatch: provisional fits answered by intrinsic queries (off: Q9's close-time fit only —
    /// valid for pages without container lengths or groups, the ablation checks the output is equal).
    bool q2Dispatch = true;
    /// Size groups by Q9's frame-global table (widest member fit at close) instead of participation.
    bool groupsByTable;
    /// Round 1's duplicate-key check at close (AUT19) and focus reconciliation at commit.
    bool checkDuplicateKeys = true, reconcileFocusOnCommit = true;

    pragma(inline, true) private void count(ref ulong c) @safe pure nothrow @nogc
    {
        if (countStats)
            c++;
    }
    LayoutStats stats;
    /// Retained across frames: the backend's text shaping cache.
    ShapeCache shapes;
    package ScratchStack scratchStack;
    private FrameStore frameStore; // Round 1: what kept params and messages point at
    private RawBuffer!LenRec lensTab;
    private RawBuffer!CssBox cssTab; // Round 2
    private RawBuffer!PartRec parts;
    private static struct GroupVal { uint host; int key; int value; ulong epoch; bool computing; }
    // Round 1: the query cache, and the undo stacks that keep queries free of side effects
    // (Round 3: `c`, the lines a height consumed under a line budget, sits in what was padding)
    private static struct QEntry { uint node = none; uint kind; int w; int c; ulong ctx; int v, b; }
    static assert(QEntry.sizeof == 32);
    // Round 3: the line-budget protocol (`LayoutCtx.heightForBudget`): the budget the next height or last-baseline
    // query runs under (−1: none); the node whose layout runs under `budgetSelf` and reports the lines it used
    // in `consumedSelf`; the lines the last budgeted answer consumed; the budgets arranges handed down
    private int budgetNow = -1, budgetSelf = -1, consumedNow, consumedSelf;
    private uint budgetNode = none;
    package static struct ArmBudget { uint node; int budget; }
    package RawBuffer!ArmBudget armBudgets;
    private RawBuffer!QEntry qmap;
    private size_t qused;
    // Round 3: layouts' per-frame memos (`LayoutCtx.memo`): a key's bytes in `memoBytes`
    private static struct MemoEntry { ulong key; uint node = none; uint at, len; }
    private RawBuffer!MemoEntry memoMap;
    private RawBuffer!ubyte memoBytes;
    private size_t memoUsed;
    private RawBuffer!ulong subPub; // XOR of the publication hashes in each subtree
    private static struct BasisUndo { uint node; int w; ubyte kind; } // Round 2: kind 1: a containing-block width (percentage padding); 2: a known height
    private uint knownDepth; // Round 2: known heights pushed (intrinsic answers then depend on them: uncached)
    private RawBuffer!BasisUndo basisUndo;
    private static struct PubUndo { uint node; uint pub; }
    private RawBuffer!PubUndo pubUndo;
    private uint specDepth;  // > 0 while measuring (publications are speculative)
    /// Round 2: a last baseline was asked for (`lastBaselineFor`): a layout computes `Measured.lastBaseline`
    /// only then (a grid asks its last item's, which nested grids made exponential); heights never need it
    package bool wantLast;
    private ulong epoch;     // bumped by every change of a basis, a publication or a visibility
    /// AUT25: a capacity was exceeded this frame (measure nesting); the frame degraded instead of crashing.
    bool capacityExceeded;
    private RawBuffer!GroupVal groupVals;
    private static struct PubRec { uint at, len; }
    private RawBuffer!PubRec pubs;
    private RawBuffer!int pubArena;
    private uint currentContainer = none;
    // Round 1
    private RawBuffer!MapRec maps;
    package uint currentMap = none;
    package RawBuffer!MemoDep memoDeps;
    package uint memoActive;
    private RawBuffer!MemoRec memos;
    private Rect clipNow;
    private RawBuffer!ulong dupSeen;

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
        frameStore.reset(); // Round 1
        maps.clear();
        currentMap = none;
        memoDeps.clear();
        memoActive = 0;
        memos.clear();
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
        cssTab.clear(); // Round 2
        shapes.frame++;
        qmap.clear();
        qused = 0;
        dropMemos(); // Round 3
        subPub.clear();
        basisUndo.clear();
        pubUndo.clear();
        capacityExceeded = false;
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
    /// A text op's text (this frame's store, or a painter's literal).
    const(char)[] opText(return const DrawOp op) const return @safe pure nothrow @nogc => op.text.isSet ? texts[op.text] : op.lit;
    /// A node's rectangle in whole units. Round 2: with `layoutScale` > 1 layout runs in finer units
    /// (1/64 px: positions keep their fractions through nested layout) and this rounds each *edge*
    /// (never a width) to the nearest unit, half up: what components and painters see stays integer.
    Rect rectOf(Node n) const @safe pure nothrow @nogc
    {
        ref const r = nodes[n.index];
        if (layoutScale <= 1)
            return Rect(r.x, r.y, r.w, r.h);
        int e(int v) => cast(int) ((cast(long) v + layoutScale / 2 + (cast(long) layoutScale << 32)) / layoutScale
            - (1L << 32));
        const x0 = e(r.x), y0 = e(r.y);
        return Rect(x0, y0, e(r.x + r.w) - x0, e(r.y + r.h) - y0);
    }

    /// Round 2: a node's rectangle in layout units (finer than `rectOf`'s when `layoutScale` > 1).
    Rect layoutRectOf(Node n) const @safe pure nothrow @nogc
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

    /// The element-store state of the element about to open. Round 1: a
    /// read inside a memo site is recorded as that site's dependency.
    ElemState peekState() @safe pure nothrow @nogc
    {
        const id = peekId;
        const s = store.get(id);
        if (memoActive)
            memoDeps ~= MemoDep(id, hashOf(s));
        return s;
    }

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
        // Round 2: in a vertical writing mode a flow box's axes are logical: its row runs along the inline
        // axis (down), its column (the block flow) across, right to left in vertical-rl
        if (rec.env.vertical && rec.kind == Kind.box && (rec.dir == Dir.row || rec.dir == Dir.column))
        {
            rec.revMain = rec.dir == Dir.column && rec.env.vrl;
            rec.dir = rec.dir == Dir.row ? Dir.column : Dir.row;
        }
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
        rec.outerBasis = currentContainer; // Round 1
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
        count(stats.lensResolved);
        return fluid.resolve64(l, l.basis == Basis.container ? basisWidth(n) : surface.w, theme);
    }

    package int resolveLen(uint n, in Len l) @safe pure nothrow @nogc => roundLu(resolveLen64(n, l));

    /// Writes `rec`'s lengths, resolved against basis node `b`, into its
    /// fields; a text's size and its one-line height too.
    /// Round 3: the padding lengths of `L` resolved at container basis `cbasis` into `pad` (the sides it does not
    /// set keep their value); `applyLens`'s, and `LayoutCtx.insetAt`'s at another basis.
    pragma(inline, true)
    package void lensPad(ref Pad pad, ref const LenRec L, int cbasis) @safe pure nothrow @nogc
    {
        int at(in Len l)
        {
            count(stats.lensResolved);
            return fluid.resolve64(l, l.basis == Basis.container ? cbasis : surface.w, theme);
        }
        // Round 1: saturate to [0, 65535]: a negative padding is 0, a huge one does not wrap
        if (L.padX.isSet)
            pad.l = pad.r = sat16(roundLu(at(L.padX)));
        if (L.padY.isSet)
            pad.t = pad.b = sat16(roundLu(at(L.padY)));
        // Round 2: a side of its own; a border width (`Len.a == 1`) snaps down to whole units as
        // browsers draw borders (one unit at least, when not zero)
        int side(in Len l)
        {
            int v = roundLu(at(l));
            if (l.a == 1 && layoutScale > 1 && v > 0)
                v = v < layoutScale ? layoutScale : v - v % layoutScale;
            return v;
        }
        if (L.padT.isSet)
            pad.t = sat16(side(L.padT));
        if (L.padB.isSet)
            pad.b = sat16(side(L.padB));
        if (L.padL.isSet)
            pad.l = sat16(side(L.padL));
        if (L.padR.isSet)
            pad.r = sat16(side(L.padR));
    }

    private void applyLens(ref NodeRec rec, uint b) @safe pure nothrow @nogc
    {
        if (rec.lens == none)
            return;
        ref const L = lensTab[rec.lens];
        int at(in Len l)
        {
            count(stats.lensResolved);
            return fluid.resolve64(l, l.basis == Basis.container ? basisFor(b) : surface.w, theme);
        }
        if (L.w.isSet) // Round 1: a container's own width against the container outside it (else circular)
            rec.wValue = roundLu(rec.container ? fluid.resolve64(L.w, L.w.basis == Basis.container
                ? basisFor(rec.outerBasis) : surface.w, theme) : at(L.w));
        // Round 1: saturate to [0, 65535]: a negative padding is 0, a huge one does not wrap
        if (L.gap.isSet)
            rec.gap = sat16(roundLu(at(L.gap)));
        lensPad(rec.pad, L, basisFor(b));
        if (L.h.isSet)
            rec.hValue = roundLu(at(L.h));
        if (rec.kind == Kind.text && surface.backend == Backend.gui)
        {
            const q = theme !is null ? theme.fontQuantum : lu / 4;
            rec.font64 = quantise(L.size.isSet ? at(L.size) : (theme !is null ? theme.typeMin[2] : 16 * lu), q);
            if (rec.nowrap)
                rec.hValue = lineH(rec);
        }
    }

    private bool lensDependOnContainer(in LenRec l) const @safe pure nothrow @nogc
        => l.h.dependsOnContainer || l.padT.dependsOnContainer || l.padB.dependsOnContainer
            || l.padL.dependsOnContainer || l.padR.dependsOnContainer
            || l.w.dependsOnContainer || l.gap.dependsOnContainer || l.padX.dependsOnContainer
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
        const cpl = w <= 0 ? 0 : cast(int) (cast(long) w * lu / adv64(r)); // Round 1: no room: one code point per line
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
    Q2:container: (re-)resolves every length whose basis is container `c`
    at border-box width `outerW` (−1: provisional, the surface).

    Round 1: this is *state*, and a query leaves none behind. A height query
    of a container (and `ctx.enter`) establishes its width with `pushBasis`
    and the core `unwind`s it when that query (or the custom call that
    entered) returns; only `arrangeNode` commits a width. So no answer
    depends on which queries ran before it, cached or not, and the cache is
    keyed by the context instead of being invalidated.
    */
    package void rebase(uint c, int outerW) @safe pure nothrow @nogc
    {
        ref r = nodes[c];
        if (!r.container || r.basisW == outerW)
            return;
        r.basisW = outerW;
        count(stats.rebases);
        epoch++;
        foreach (i; c .. r.end)
            if ((nodes[i].basisNode == c || (nodes[i].container && nodes[i].outerBasis == c && i != c)) && nodes[i].lens != none)
                applyLens(nodes[i], nodes[i].container ? i : c); // an inner container: only its width follows us
    }

    /**
    Round 2: percentage padding. Node `c`'s percentage paddings resolve
    against containing-block width `cbW` (−1: indefinite, they are 0: CSS
    Sizing's cyclic percentages in intrinsic contributions). Its parent's
    layout sets it before querying or arranging `c`; while measuring it is
    undone with the query (`force`: always), while arranging it commits.
    */
    pragma(inline, true)
    package void setCb(uint c, int cbW, bool force = false) @safe pure nothrow @nogc
    {
        if (nodes[c].css != none) // the common case costs one test
            setCbSlow(c, cbW, force);
    }

    private void setCbSlow(uint c, int cbW, bool force) @safe pure nothrow @nogc
    {
        if (nodes[c].css == none || !cssTab[nodes[c].css].padPctMask || nodes[c].cbW == cbW)
            return;
        if (specDepth > 0 || force)
            basisUndo ~= BasisUndo(c, nodes[c].cbW, true);
        applyCb(c, cbW);
    }

    private void applyCb(uint c, int cbW) @safe pure nothrow @nogc
    {
        ref r = nodes[c];
        ref const b = cssTab[r.css];
        r.cbW = cbW;
        ushort side(ubyte bit, ushort base, ushort pct) => b.padPctMask & bit
            ? sat16(cbW < 0 ? base : base + cast(long) cbW * pct / 100) : base;
        r.pad = Pad(side(Margin.L, b.padBase.l, b.padPct.l), side(Margin.T, b.padBase.t, b.padPct.t),
            side(Margin.R, b.padBase.r, b.padPct.r), side(Margin.B, b.padBase.b, b.padPct.b));
        if (b.contentBox) // a fixed content-box size grows by its resolved percentage padding (css-box-4 §5.1)
        {
            if (b.wBase >= 0 && r.wMode == SizeMode.fixed)
                r.wValue = b.wBase + pctPadOn(r, b, false);
            if (b.hBase >= 0 && r.hMode == SizeMode.fixed)
                r.hValue = b.hBase + pctPadOn(r, b, true);
        }
        epoch++;
    }

    /// Round 1: container `c` at width `w` until the enclosing `unwind`.
    package void pushBasis(uint c, int w) @safe pure nothrow @nogc
    {
        basisUndo ~= BasisUndo(c, nodes[c].basisW);
        rebase(c, w);
    }

    /// Round 1: undoes the contexts and speculative publications above the marks.
    /// Round 3: the common case (nothing to undo) inline; round 2's kinds made the loop too big to inline.
    pragma(inline, true)
    private void unwind(size_t basisMark, size_t pubMark) @safe pure nothrow @nogc
    {
        if (basisUndo.length > basisMark || pubUndo.length > pubMark)
            unwindSlow(basisMark, pubMark);
    }

    private void unwindSlow(size_t basisMark, size_t pubMark) @safe pure nothrow @nogc
    {
        while (basisUndo.length > basisMark)
        {
            const u = basisUndo[basisUndo.length - 1];
            basisUndo.length = basisUndo.length - 1;
            if (u.kind == 1)
                applyCb(u.node, u.w);
            else if (u.kind == 2)
            {
                nodes[u.node].knownH = u.w;
                knownDepth--;
            }
            else
                rebase(u.node, u.w);
        }
        while (pubUndo.length > pubMark)
        {
            const u = pubUndo[pubUndo.length - 1];
            pubUndo.length = pubUndo.length - 1;
            setPub(u.node, u.pub);
        }
    }

    // ── Round 1: the query cache ────────────────────────────────────────────

    /// The context a query of `n` depends on beyond its own subtree: the
    /// basis width of its container (none for a container's height: the
    /// query sets it) and what was published into its subtree.
    private ulong ctxKey(uint n, bool height) const @safe pure nothrow @nogc
    {
        // a subtree with no container length does not depend on a basis
        const k = mix(height && nodes[n].container || !nodes[n].provisional ? 0 : cast(ulong) (basisWidth(n) + 2),
            n < subPub.length ? subPub[n] : 0);
        // Round 2: its percentage padding's basis (Round 3: only a node with CSS has one: its `cbW` is −1 else)
        return nodes[n].css == none ? k : mix(k, cast(ulong) (nodes[n].cbW + 2));
    }

    private static size_t qslot(uint n, uint kind, int w, ulong ctx) @safe pure nothrow @nogc
        => cast(size_t) mix(mix(n, kind + (cast(ulong) cast(uint) w << 8)), ctx);

    private bool qget(uint n, uint kind, int w, ulong ctx, out int v, out int b) const @safe pure nothrow @nogc
    {
        int c;
        return qget(n, kind, w, ctx, v, b, c);
    }

    /// Round 3: with the lines the height consumed under its line budget (`c`).
    private bool qget(uint n, uint kind, int w, ulong ctx, out int v, out int b, out int c) const @safe pure nothrow @nogc
    {
        if (qmap.length == 0)
            return false;
        const mask = qmap.length - 1;
        for (size_t i = qslot(n, kind, w, ctx) & mask; qmap[i].node != none; i = (i + 1) & mask)
        {
            const e = qmap[i];
            if (e.node == n && e.kind == kind && e.w == w && e.ctx == ctx)
            {
                v = e.v;
                b = e.b;
                c = e.c;
                return true;
            }
        }
        return false;
    }

    private void qput(uint n, uint kind, int w, ulong ctx, int v, int b, int c = 0) @safe pure nothrow @nogc
    {
        if ((qused + 1) * 2 > qmap.length)
        {
            RawBuffer!QEntry old;
            foreach (ref e; qmap[])
                if (e.node != none)
                    old ~= e;
            const cap = qmap.length ? qmap.length * 2 : 256;
            qmap.clear();
            cast(void) qmap.extend(cap);
            qused = 0;
            foreach (ref e; old[])
                qput(e.node, e.kind, e.w, e.ctx, e.v, e.b, e.c);
        }
        const mask = qmap.length - 1;
        size_t i = qslot(n, kind, w, ctx) & mask;
        while (qmap[i].node != none)
            i = (i + 1) & mask;
        qmap[i] = QEntry(n, kind, w, c, ctx, v, b);
        qused++;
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
        if (r.wMode == SizeMode.group) // Round 1: its own field, so a subgrid can also be a group member
        {
            r.groupScope = openScope();
            parts ~= PartRec(r.groupScope, self, sizeGroupKind, r.wValue);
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

    /// Round 2: node `n`'s item record if its kind is `kind`.
    package const(void)* itemPtr(uint n, ulong kind) const @trusted pure nothrow @nogc
    {
        ref const r = nodes[n];
        if (r.ext == none || !exts[r.ext].item.isSet || exts[r.ext].item.kind != kind)
            return null;
        return &arena[exts[r.ext].item.params];
    }

    /// The layout params of node `n` if its layout's kind is `kind`.
    package const(void)* paramsPtr(uint n, ulong kind) const @trusted pure nothrow @nogc
    {
        ref const r = nodes[n];
        if (r.ext == none || exts[r.ext].custom.kind != kind)
            return null;
        return &arena[exts[r.ext].custom.params];
    }

    /// Round 1: a publication made while measuring is speculative (undone
    /// when that measure returns); one made while arranging commits.
    package void publish(uint n, scope const(int)[] data) @safe pure nothrow @nogc
    {
        count(stats.publishes);
        if (nodes[n].pub != none)
        {
            const p = pubs[nodes[n].pub];
            if (pubArena[p.at .. p.at + p.len] == data)
                return;
        }
        const at = cast(uint) pubArena.length;
        pubArena ~= data;
        const idx = cast(uint) pubs.length;
        pubs ~= PubRec(at, cast(uint) data.length);
        if (specDepth)
            pubUndo ~= PubUndo(n, nodes[n].pub);
        setPub(n, idx);
    }

    private ulong pubHash(uint i) const @safe pure nothrow @nogc
    {
        if (i == none)
            return 0;
        ulong h = 0x84222325cbf29ce4;
        foreach (v; pubArena[pubs[i].at .. pubs[i].at + pubs[i].len])
            h = mix(h, cast(uint) v);
        return h | 1;
    }

    /// Points `n` at publication `idx`, folding the change into the
    /// publication hash of `n` and of every ancestor (their answers depend on it).
    private void setPub(uint n, uint idx) @safe pure nothrow @nogc
    {
        const old = nodes[n].pub;
        if (old == idx)
            return;
        const delta = pubHash(old) ^ pubHash(idx);
        nodes[n].pub = idx;
        epoch++;
        count(stats.invalidations);
        if (subPub.length < nodes.length)
            cast(void) subPub.extend(nodes.length - subPub.length);
        for (uint a = n; a != none; a = nodes[a].parent)
            subPub[a] ^= delta;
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
        const host = nodes[n].groupScope, key = nodes[n].wValue;
        size_t at = size_t.max;
        foreach (i, ref g; groupVals[])
            if (g.host == host && g.key == key)
            {
                if (g.computing) // Round 1: a member inside a member of its group: its own width breaks the cycle
                    return contentW(n, false);
                if (g.epoch == epoch)
                    return g.value;
                at = i;
            }
        if (at == size_t.max)
        {
            at = groupVals.length;
            groupVals ~= GroupVal(host, key, 0);
        }
        groupVals[at].computing = true;
        int w;
        foreach (ref p; parts[])
            if (p.host == host && p.kind == sizeGroupKind && p.key == key && shown(Node(p.node))) // Round 1: hidden members do not count
            {
                // Round 3: a member's lengths at its container's provisional basis, as an intrinsic width reads a
                // container's own: read at whatever basis the last context left, the group was one width while its
                // members were arranged and another after (fuzz seed 117105: a text sized by its container)
                const b = nodes[p.node].basisNode;
                int c;
                if (b != none && b < nodes.length && nodes[b].basisW != -1)
                {
                    const bm = basisUndo.length;
                    pushBasis(b, -1);
                    c = contentW(p.node, false);
                    unwind(bm, pubUndo.length);
                }
                else
                    c = contentW(p.node, false);
                if (c > w)
                    w = c;
            }
        groupVals[at].value = w;
        groupVals[at].epoch = epoch;
        groupVals[at].computing = false;
        return w;
    }

    // ── Q2:intrinsic ───────────────────────────────────────────────────────

    /// The width node `c` takes as a flow child at `fit` (and `group`).
    package int fitWOf(uint c) @safe pure nothrow @nogc
    {
        ref const k = nodes[c];
        if (k.wMode == SizeMode.group)
            return groupsByTable ? groupMax[k.wValue & 15] : groupWidth(c);
        if (!q2Dispatch)
            return k.fitW;
        if (k.provisional && k.wMode == SizeMode.fit)
            return intrinsicW(c, false);
        return k.fitW;
    }

    /// Q2:intrinsic: node `n`'s min- or max-content width, cached per frame.
    package int intrinsicW(uint n, bool min) @safe pure nothrow @nogc
    {
        // Round 2: an intrinsic contribution resolves percentage padding against zero (cyclic)
        if (nodes[n].css != none && cssTab[nodes[n].css].padPctMask && nodes[n].cbW != -1)
        {
            const bm = basisUndo.length;
            setCb(n, -1, true);
            const v = intrinsicW0(n, min);
            unwind(bm, pubUndo.length);
            return v;
        }
        return intrinsicW0(n, min);
    }

    /**
    Round 2: whether the host `n` joined (its parent) sizes its height, so its own `height` is ignored: a
    subgrid of its parent's rows (an orthogonal one: of its columns) takes its area's height, and an aspect
    ratio transfers nothing from the height it declares (`subgrid-rows-ignore-aspect-ratio-transfers-to-columns`).
    */
    package bool hostSizedH(uint n) const @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        if (r.host == none || r.host != r.parent || r.ext == none)
            return false;
        const s = exts[r.ext].custom.hostSized;
        return (s & (r.env.vertical ? 1 : 2)) != 0;
    }

    private int intrinsicW0(uint n, bool min) @safe pure nothrow @nogc
    {
        if (min)
            count(stats.minQ);
        else
            count(stats.maxQ);
        ref const r = nodes[n];
        const cache = intrinsicCache && !r.groupBelow && r.wMode != SizeMode.group && knownDepth == 0;
        const key = cache ? ctxKey(n, false) : 0;
        int v, b;
        if (cache && qget(n, min ? 0 : 1, 0, key, v, b))
            return v;
        if (min)
            count(stats.minC);
        else
            count(stats.maxC);
        if (r.wMode == SizeMode.fixed)
            v = r.wValue;
        else if (r.wMode == SizeMode.group)
            v = groupWidth(n);
        else if (r.env.vertical && r.parent != none && !nodes[r.parent].env.vertical)
            v = blockSizeAt(n, int.max); // Round 2: an orthogonal flow's width is its block size
        else if (r.hMode == SizeMode.percent && r.parent != none && knownHeight(r.parent) >= 0 && !hostSizedH(n))
            v = percentHeightW(n, min);
        else if (r.css != none && cssTab[r.css].aspect.active && r.hMode == SizeMode.fixed && !hostSizedH(n))
        {
            // Round 2: a width transferred from a definite height through the aspect ratio; the
            // automatic minimum keeps it at least the min-content width (no scroll container)
            const a = cssTab[r.css].aspect;
            v = cast(int) (cast(long) clampSize(n, true, r.hValue) * a.w / a.h);
            if (!r.clipX)
            {
                const m = contentW(n, true);
                if (m > v)
                    v = m;
            }
        }
        else if (r.css != none && cssTab[r.css].wKey == SizeKey.minContent)
            v = contentW(n, true); // Round 2: `width: min-content` is its min-content width either way
        else if (r.css != none && cssTab[r.css].wKey == SizeKey.maxContent)
            v = contentW(n, false);
        else
            v = contentW(n, min);
        v = clampSize(n, false, v); // Round 2: min-/max-width (definite lengths; a percentage is cyclic here)
        if (cache)
            qput(n, min ? 0 : 1, 0, key, v, 0);
        return v;
    }

    package int contentWidth(uint n, bool min) @safe pure nothrow @nogc => contentW(n, min);

    /// The content's min-/max-content width, whatever the node's own sizing.
    private int contentW(uint n, bool min) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        const inset = r.pad.l + r.pad.r + 2 * r.border;
        if (r.container) // inline-size containment: as if empty
        {
            // Round 1: its own lengths follow its own width, so read them at the provisional basis:
            // its intrinsic width must not depend on whether it has been arranged yet
            if (r.basisW == -1)
                return inset;
            const bm = basisUndo.length;
            pushBasis(n, -1);
            const v = nodes[n].pad.l + nodes[n].pad.r + 2 * nodes[n].border;
            unwind(bm, pubUndo.length);
            return v;
        }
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
            ref const c = exts[r.ext].custom;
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
            const kw = intrinsicW(c, min) + marginH(c, -1); // Round 2: its outer contribution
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
        if (measureDepth >= measureScratch.length) // AUT25: a capacity failure the host can read, not a crash
        {
            capacityExceeded = true;
            return nodes[n].fitW;
        }
        count(stats.measures);
        ref const r = nodes[n];
        ref const c = exts[r.ext].custom;
        const d = measureDepth++;
        specDepth++;
        const bm = basisUndo.length, pm = pubUndo.length;
        const m = scratchStack.mark();
        // Round 2: an intrinsic size resolves its children's percentage padding against zero (cyclic), whatever
        // an earlier arrange set (a vertical child's inline contribution reads it as set: `logicalInline`);
        // a layout that knows a basis while it measures (Grid's rows) sets it again. Undone with the query.
        foreach (k; kids[r.kidStart .. r.kidStart + r.childCount])
            setCb(k, -1);
        fillChildren(measureScratch[d], n, c.rawKids);
        auto ctx = LayoutCtx(&this, kids[r.kidStart .. r.kidStart + r.childCount], n, r.env.vertical, r.env.vrl);
        const v = c.intrinsic(params(c.params, c.paramsLen), which, measureScratch[d][], ctx);
        scratchStack.release(m);
        unwind(bm, pm);
        specDepth--;
        measureDepth--;
        return v;
    }

    /// Q2:baseline: node `n`'s first baseline at width `w`, from its top
    /// (Round 1: one fallback everywhere: none means the bottom edge).
    package int baselineFor(uint n, int w) @safe pure nothrow @nogc
    {
        count(stats.baseQ);
        const r = nodes[n];
        if (r.kind == Kind.text)
            return ascent(r);
        // Round 2: a (CSS) flex or grid scroll container's is synthesised (css-align-3 §9.2); a block container's is its content's
        if (r.css != none && (r.clipX || r.clipY) && r.ext != none && exts[r.ext].custom.measure !is null
            && !exts[r.ext].custom.blockContainer)
            return heightFor(n, w);
        if (r.ext != none && exts[r.ext].custom.measure !is null)
        {
            int b;
            cast(void) heightBase(n, w, b);
            // Round 2: none is synthesised from the border box's bottom edge (its used height: a fixed one too)
            return b >= 0 ? b : heightFor(n, w);
        }
        const bm = basisUndo.length, pm = pubUndo.length;
        if (r.container)
            pushBasis(n, w);
        const r2 = nodes[n];
        const top = r2.pad.t + r2.border;
        const innerW = w - r2.pad.l - r2.pad.r - 2 * r2.border;
        int b = -1;
        foreach (c; kids[r2.kidStart .. r2.kidStart + r2.childCount])
        {
            if (nodes[c].floating)
                continue;
            b = top + baselineFor(c, flowChildW(n, c, innerW));
            break;
        }
        if (b < 0)
            b = heightFor(n, w); // synthesised from the bottom edge
        unwind(bm, pm);
        return b;
    }

    /// Round 2: node `n`'s last baseline at width `w`, from its top: a text's last line; a custom
    /// layout's (`Measured.lastBaseline`); a column's last in-flow child's; a row's or stack's first
    /// child's; none (or a scroll container) is the bottom edge.
    package int lastBaselineFor(uint n, int w) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        if (r.kind == Kind.text)
            return heightFor(n, w) - lineH(r) + ascent(r);
        if (r.css != none && (r.clipX || r.clipY) && !(r.ext != none && exts[r.ext].custom.measure !is null
            && exts[r.ext].custom.blockContainer))
            return heightFor(n, w);
        const top = r.pad.t + r.border;
        const innerW = w - r.pad.l - r.pad.r - 2 * r.border;
        if (r.ext != none && exts[r.ext].custom.measure !is null)
        {
            // Round 2: cached as heights are (a grid asks its last item's on every measure: uncached, nested
            // grids measured their subtrees again at every level)
            const cache = intrinsicCache && !r.groupBelow;
            // Round 3: under a line budget (the clamp line's baseline) the budget is in the key, and the layout reads it
            const budget = budgetNow;
            budgetNow = -1;
            const key = cache ? (budget >= 0 ? mix(ctxKey(n, true), cast(ulong) budget + 2) : ctxKey(n, true)) : 0;
            int v, unused;
            if (cache && qget(n, 3, w, key, v, unused))
                return v;
            const wl = wantLast;
            wantLast = true;
            const savedNode = budgetNode, savedBudget = budgetSelf, savedConsumed = consumedSelf;
            if (budget >= 0)
            {
                budgetNode = n;
                budgetSelf = budget;
            }
            const m = measureNode(n, Constraints(maxW: innerW));
            budgetNode = savedNode;
            budgetSelf = savedBudget;
            consumedSelf = savedConsumed;
            wantLast = wl;
            if (m.lastBaseline < 0)
                budgetNow = budget; // (its height under the same budget)
            v = m.lastBaseline >= 0 ? m.lastBaseline + top : heightFor(n, w);
            budgetNow = -1;
            if (cache)
                qput(n, 3, w, key, v, 0);
            return v;
        }
        const bm = basisUndo.length, pm = pubUndo.length;
        if (r.container)
            pushBasis(n, w);
        int b = -1, y = top, flow;
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            if (nodes[c].floating)
                continue;
            const cw = flowChildW(n, c, innerW);
            if (r.dir == Dir.column)
            {
                if (flow++)
                    y += r.gap;
                y += marginT(c, innerW);
                b = y + lastBaselineFor(c, cw);
                y += heightFor(c, cw) + marginV(c, innerW) - marginT(c, innerW);
            }
            else if (b < 0)
                b = top + marginT(c, innerW) + lastBaselineFor(c, cw);
        }
        if (b < 0)
            b = heightFor(n, w);
        unwind(bm, pm);
        return b;
    }

    pragma(inline, true)
    package uint open(ref NodeRec rec, EnvOverride over, bool disabled) @safe pure nothrow @nogc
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
        bool kidsStable = true;
        foreach (ref c; run)
        {
            kids ~= c.node;
            ref const k = nodes[c.node];
            if (k.provisional) // Q2: a provisional fit below makes this one provisional
                rec.provisional = true;
            if (k.groupBelow || k.wMode == SizeMode.group) // Round 1
                rec.groupBelow = true;
            if (k.heightDep) // Round 2
                rec.heightDep = true;
            if (k.css != none) // Round 3
                rec.kidsCss = true;
            if (c.floating)
                continue;
            if (!k.fitStable && (k.hMode != SizeMode.fixed || k.css != none)) // Round 2: a fixed height may clamp
                kidsStable = false;
            flow++;
            // Round 2: a child's outer size (its margins; a percentage is 0 until layout)
            const css = k.css != none; // Round 3: one test, not four
            // Round 3: so a percentage margin makes this box's close-time height no answer at any width (it
            // resolves against the width layout gives; fuzz seed 108181)
            if (css && cssTab[k.css].margin.pcts)
                kidsStable = false;
            const mh = css ? marginH(c.node, -1) : 0, mv = css ? marginV(c.node, -1) : 0;
            const cw = css ? clampSize(c.node, false, c.w) : c.w, chh = css ? clampSize(c.node, true, c.h) : c.h; // its min/max apply
            const a = horizontal ? cw + mh : chh + mv;
            const b = horizontal ? chh + mv : cw + mh;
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
        if (run.length > 1 && checkDuplicateKeys)
        {
            bool anyKeyed;
            foreach (ref c; run)
                anyKeyed = anyKeyed || nodes[c.node].keyed;
            if (anyKeyed)
                disambiguate(o.node); // Round 1: AUT19
        }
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
                // Round 2: a vertical layout measures logically (inline = height)
                w = rec.env.vertical ? s.h : s.w;
                h = rec.env.vertical ? s.w : s.h;
            }
        }
        if (rec.kind == Kind.virtualList) // HYBRID: the list's extent is its rows'
            h = rec.value * rec.gap;
        const contentFitW = w + rec.pad.l + rec.pad.r + 2 * rec.border;
        rec.fitW = sizeOf(rec.wMode, rec.wValue, contentFitW);
        rec.fitH = sizeOf(rec.hMode, rec.hValue, h + rec.pad.t + rec.pad.b + 2 * rec.border);
        // Round 1: whether the close-time height holds at every width ≥ the fit width
        // (Round 2: not with percentage padding: it resolves only in layout)
        rec.fitStable = kidsStable && !rec.provisional && rec.kind == Kind.box && rec.hMode == SizeMode.fit
            && !(rec.css != none && sizeDependent(cssTab[rec.css])) && !rec.env.vertical
            && !(rec.ext != none && (exts[rec.ext].custom.active || exts[rec.ext].build !is null))
            && (rec.wMode == SizeMode.fit || rec.wMode == SizeMode.group
                || (rec.wMode == SizeMode.fixed && contentFitW <= rec.wValue));
        if (rec.container) // Q2:container: its width does not depend on its content
            rec.fitW = sizeOf(rec.wMode, rec.wValue, rec.pad.l + rec.pad.r + 2 * rec.border);
        if (rec.css != none && cssTab[rec.css].aspect.active && rec.hMode == SizeMode.percent) // Round 2
            rec.heightDep = true;
        rec.end = cast(uint) nodes.length; // Q2
        noteGroup(rec); // the ablation's Q9 table
        currentContainer = o.savedContainer;
        pending.length = o.pendingBase;
        pending ~= Pending(o.node, rec.fitW, rec.fitH, rec.floating);
        currentEnv = saved;
    }

    /**
    Round 1 (AUT19): two children of `parent` with one identity (a key
    repeated in a keyed run) would share element-store state. Each repeat
    is counted in `stats.duplicateKeys` and given a distinct identity (the
    identity mixed with its occurrence), with its subtree re-identified.
    */
    private void disambiguate(uint parent) @safe pure nothrow @nogc
    {
        const r = nodes[parent];
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        size_t cap = 16;
        while (cap < ks.length * 2)
            cap *= 2;
        dupSeen.clear();
        cast(void) dupSeen.extend(cap);
        foreach (c; ks)
        {
            if (!nodes[c].keyed)
                continue;
            ulong id = nodes[c].id;
            for (uint occurrence = 1;; occurrence++)
            {
                size_t j = id & (cap - 1);
                bool dup;
                for (; dupSeen[j] != 0; j = (j + 1) & (cap - 1))
                    if (dupSeen[j] == id)
                    {
                        dup = true;
                        break;
                    }
                if (!dup)
                {
                    dupSeen[j] = id;
                    break;
                }
                if (occurrence == 1)
                    count(stats.duplicateKeys);
                id = mix(nodes[c].id, occurrence);
            }
            if (id != nodes[c].id)
                reidentify(c, id);
        }
    }

    private void reidentify(uint n, ulong id) @safe pure nothrow @nogc
    {
        nodes[n].id = id;
        foreach (i; n + 1 .. nodes[n].end)
        {
            ref k = nodes[i];
            const pid = nodes[k.parent].id;
            k.id = k.keyed ? mix(mix(pid, k.position), k.key + keySalt) : mix(pid, k.position);
        }
    }

    private static uint sizeOf(SizeMode m, int v, uint fit) @safe pure nothrow @nogc
        => m == SizeMode.fixed ? v : m == SizeMode.fit || m == SizeMode.group ? fit : 0; // Q9:group

    /// Q9:group: a size group's width is its widest member's fit width,
    /// known once the build ends (fit widths flow up at close).
    private void noteGroup(ref const NodeRec rec) @safe pure nothrow @nogc
    {
        if (groupsByTable && rec.wMode == SizeMode.group && cast(int) rec.fitW > groupMax[rec.wValue & 15])
            groupMax[rec.wValue & 15] = rec.fitW;
    }

    /// A container: open, evaluate each child slot in order, close.
    package Node container(ref NodeRec rec, EnvOverride over, bool disabled,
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
    package Node leaf(ref NodeRec rec, uint w, uint h) @safe pure nothrow @nogc
    {
        prepare(rec); // Q2
        if (rec.kind == Kind.text && surface.backend == Backend.gui) // Q2: measured at its size
        {
            w = textMaxW(rec);
            h = lineH(rec);
        }
        rec.fitW = sizeOf(rec.wMode, rec.wValue, w);
        rec.fitH = sizeOf(rec.hMode, rec.hValue, h);
        // Round 1: a leaf's close-time height holds at its fit width and wider
        rec.fitStable = rec.kind == Kind.text ? rec.wMode == SizeMode.fit && rec.hMode == SizeMode.fit && !rec.provisional
            : rec.hMode == SizeMode.fit && rec.wMode == SizeMode.fit;
        if ((rec.css != none && sizeDependent(cssTab[rec.css])) || currentEnv.vertical) // Round 2
            rec.fitStable = false;
        rec.groupBelow = rec.wMode == SizeMode.group;
        rec.heightDep = rec.css != none && cssTab[rec.css].aspect.active && rec.hMode == SizeMode.percent; // Round 2
        noteGroup(rec);
        ulong id;
        const self = append(rec, EnvOverride.init, false, id);
        join(self); // Q2:participation
        nextKeyed = false;
        pending ~= Pending(self, rec.fitW, rec.fitH, rec.floating);
        return Node(self);
    }

    package uint addMap(MapRec m) @safe pure nothrow @nogc
    {
        maps ~= m;
        return cast(uint) maps.length - 1;
    }

    package void addMemo(MemoRec m) @safe pure nothrow @nogc { memos ~= m; }

    /// Round 1: children in the caller's slot: one child is evaluated as if
    /// the caller had built it there; several form a `fragment`.
    package Node spliceChildren(scope ChildFn[] children) @safe pure nothrow @nogc
    {
        if (children.length == 1)
            return evalChild(nextPos, children[0]);
        return fragment(this, NamedOnly.init, children);
    }

    /// Round 2: whether a box's height may differ from its close-time fit height at any wider width:
    /// percentage padding, an aspect ratio, min-/max-sizes or size keywords.
    private static bool sizeDependent(in CssBox b) @safe pure nothrow @nogc
        => b.padPctMask || b.aspect.active || b.minH.mode != SizeMode.fit || b.maxH.mode != SizeMode.fit
            || b.minW.mode != SizeMode.fit || b.maxW.mode != SizeMode.fit || b.wKey || b.hKey
            || b.minWKey || b.maxWKey || b.minHKey || b.maxHKey;

    /// Round 2: a node's CSS box properties (the defaults when it has none).
    package uint addCss(in CssBox b) @safe pure nothrow @nogc
    {
        cssTab ~= b;
        return cast(uint) cssTab.length - 1;
    }

    package CssBox cssOf(uint n) const @safe pure nothrow @nogc
        => nodes[n].css == none ? CssBox.init : cssTab[nodes[n].css];

    package uint addExt(ExtRec e) @safe pure nothrow @nogc
    {
        const self = cast(uint) exts.length;
        exts ~= e;
        return self;
    }

    package MsgRef addMsg(MsgRec rec) @safe pure nothrow @nogc
    {
        const self = MsgRef(cast(uint) msgs.length);
        rec.map = currentMap; // Round 1
        msgs ~= rec;
        return self;
    }

    package void checkMsg(ulong got) @safe pure nothrow @nogc
    {
        assert(got == msgKey, "ui.on sends another message type than its mapMsg scope expects");
    }

    /// Copies `value` into the arena (16-aligned) and every array it
    /// reaches into the frame store (Round 1: params and messages are owned
    /// values, `ownable`); returns its offset.
    package uint keep(T)(scope ref const T value)
    {
        static assert(ownable!T, T.stringof ~ ": params and messages may hold arrays (copied), never pointers, "
            ~ "classes, delegates or associative arrays");
        const at = (arena.length + 15) & ~cast(size_t) 15;
        const padding = at - arena.length;
        auto block = arena.extend(padding + T.sizeof)[padding .. $];
        block[] = (() @trusted => (cast(const(ubyte)*) &value)[0 .. T.sizeof])();
        (() @trusted => own(frameStore, *cast(T*) block.ptr))();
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
        ref const r = nodes[n];
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            ref const k = nodes[c];
            // Q2: a lazy child's fit is a query (unless the layout queries itself)
            const fw = k.provisional && !raw && q2Dispatch ? fitWOf(c) : k.fitW;
            // Round 1: only where the fit width means something (a grow child's is 0: measuring it there
            // was wasted work and, before queries undid their context, poisoned its container)
            const fh = k.provisional && !raw && k.hMode == SizeMode.fit && k.wMode != SizeMode.grow
                && k.wMode != SizeMode.percent ? heightFor(c, fw) : k.fitH;
            into ~= Child(fw, fh, k.data, 0, 0, fw, fh);
        }
    }

    /// Runs node `n`'s custom `measure` (Q9:ctx: with a context, so it may
    /// ask a child's height-for-width, which may measure again: one scratch
    /// per depth; Q2: re-entrant, with stack scratch released on return).
    private Measured measureNode(uint n, Constraints cs) @safe pure nothrow @nogc
    {
        if (measureDepth >= measureScratch.length) // AUT25: a capacity failure the host can read, not a crash
        {
            capacityExceeded = true;
            return Measured(nodes[n].fitW, nodes[n].fitH);
        }
        count(stats.measures);
        ref const r = nodes[n];
        ref const c = exts[r.ext].custom;
        const d = measureDepth++;
        if (d + 1 > maxMeasureDepth)
            maxMeasureDepth = d + 1;
        specDepth++;
        const bm = basisUndo.length, pm = pubUndo.length;
        const m = scratchStack.mark();
        fillChildren(measureScratch[d], n, c.rawKids);
        auto ctx = LayoutCtx(&this, kids[r.kidStart .. r.kidStart + r.childCount], n, r.env.vertical, r.env.vrl);
        const s = c.measure(params(c.params, c.paramsLen), cs, measureScratch[d][], ctx);
        scratchStack.release(m);
        unwind(bm, pm);
        specDepth--;
        measureDepth--;
        return s;
    }

    // ── layout: top-down, after the build ──────────────────────────────────

    /// Tests: `heightFor` from outside, and whether a node has a custom layout.
    int measuredHeight(Node n, int w) @safe pure nothrow @nogc => heightFor(n.index, w);
    /// Round 3: tests: node `n`'s min-content width (a text's longest word).
    int minContentWidth(Node n) @safe pure nothrow @nogc => intrinsicW(n.index, true);
    bool isCustom(Node n) const @safe pure nothrow @nogc => nodes[n.index].ext != none && exts[nodes[n.index].ext].custom.active;

    /// Round 1: forget every cached answer (the layout-only bench measures a cold layout).
    void dropLayoutCache() @safe pure nothrow @nogc
    {
        qmap.clear();
        qused = 0;
        dropMemos(); // Round 3
    }

    // ── Round 3: a layout's per-frame memo ─────────────────────────────────────

    private void dropMemos() @safe pure nothrow @nogc
    {
        memoMap.clear();
        memoBytes.clear();
        memoUsed = 0;
    }

    /// What a layout memoised for node `n` under `key` this frame (null: nothing). Valid until the next
    /// `memoPut`: a caller copies it out. Off with the query cache (`intrinsicCache`: its ablation
    /// recomputes everything).
    package const(ubyte)[] memoGet(uint n, ulong key) const return @safe pure nothrow @nogc
    {
        if (!intrinsicCache || memoMap.length == 0)
            return null;
        const mask = memoMap.length - 1;
        for (size_t i = cast(size_t) mix(n, key) & mask; memoMap[i].node != none; i = (i + 1) & mask)
            if (memoMap[i].node == n && memoMap[i].key == key)
                return memoBytes[memoMap[i].at .. memoMap[i].at + memoMap[i].len];
        return null;
    }

    package void memoPut(uint n, ulong key, scope const(ubyte)[] data, scope const(ubyte)[] more = null) @safe pure nothrow @nogc
    {
        if (!intrinsicCache)
            return;
        if ((memoUsed + 1) * 2 > memoMap.length)
        {
            RawBuffer!MemoEntry old;
            foreach (ref e; memoMap[])
                if (e.node != none)
                    old ~= e;
            const cap = memoMap.length ? memoMap.length * 2 : 64;
            memoMap.clear();
            cast(void) memoMap.extend(cap);
            foreach (ref e; old[])
            {
                const mask = memoMap.length - 1;
                size_t i = cast(size_t) mix(e.node, e.key) & mask;
                while (memoMap[i].node != none)
                    i = (i + 1) & mask;
                memoMap[i] = e;
            }
        }
        const mask = memoMap.length - 1;
        size_t i = cast(size_t) mix(n, key) & mask;
        while (memoMap[i].node != none)
            i = (i + 1) & mask;
        memoMap[i] = MemoEntry(key, n, cast(uint) memoBytes.length, cast(uint) (data.length + more.length));
        memoBytes ~= data;
        memoBytes ~= more;
        memoUsed++;
    }

    /// Lays out the frame (root = node 0) in `avail` cells.
    void layOut(int availW, int availH) @safe pure nothrow @nogc
    {
        if (nodes.length == 0)
            return;
        surfaceW = availW; // Q9:overlay
        surfaceH = availH;
        overlayQueue.clear();
        idMapBuilt = false;
        armBudgets.clear(); // Round 3
        // Round 1: every layOut starts from the built frame, so layOut is repeatable. The query
        // cache is kept: its entries are keyed by their whole context, so the answers close computed
        // while building stay valid (`dropLayoutCache` forgets them: a cold layout).
        groupVals.clear();
        pubs.clear();
        pubArena.clear();
        foreach (ref r; nodes[])
        {
            r.pub = none;
            r.hidden = false;
            r.placed = false;
            r.arranged = false;
            r.definiteH = false;
        }
        const keep = stats; // undoing the last layOut is not this one's work
        foreach (i; 0 .. cast(uint) nodes.length)
        {
            if (nodes[i].container)
                rebase(i, -1);
            if (nodes[i].css != none && cssTab[nodes[i].css].padPctMask) // Round 2
                applyCb(i, -1);
            if (nodes[i].css != none)
                cssTab[nodes[i].css].hoistSet = false;
        }
        stats = keep;
        subPub.clear();
        cast(void) subPub.extend(nodes.length);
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
            if (!nodes[overlayQueue[i]].hidden)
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
        // Round 1: an anchor clipped out of sight (or hidden) leaves no overlay: not painted, no hit, no focus
        {
            Rect vis = Rect(a.x, a.y, a.w, a.h);
            bool gone = !shown(Node(k.parent));
            for (uint p = a.parent; p != none && !gone; p = nodes[p].parent)
            {
                const q = nodes[p];
                if (q.clipX || q.clipY || q.kind == Kind.scrollView || q.kind == Kind.virtualList)
                    vis = intersect(vis, Rect(q.x, q.y, q.w, q.h));
            }
            if (gone || vis.w <= 0 || vis.h <= 0)
            {
                k.hidden = true;
                return;
            }
        }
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
    /// Round 1: cached per frame by (node, width, context), every distinct
    /// question computed once; a container's width is this query's context.
    package int heightFor(uint n, int w) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        if (r.css != none || r.env.vertical) // Round 3: the CSS and writing-mode cases out of line
            return heightForSlow(n, w);
        if (r.hMode == SizeMode.fixed)
            return r.hValue;
        int b;
        return heightBase(n, w, b);
    }

    private int heightForSlow(uint n, int w) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        if (r.env.vertical && r.parent != none && !nodes[r.parent].env.vertical)
            return verticalHeight(n, w);
        if (r.css == none)
        {
            if (r.hMode == SizeMode.fixed)
                return r.hValue;
            int b;
            return heightBase(n, w, b);
        }
        // Round 2: min-/max-height, and an aspect ratio for an auto height
        int h;
        const a = cssTab[r.css].aspect;
        if (r.hMode == SizeMode.fixed)
            h = r.hValue;
        else if (a.active)
        {
            h = cast(int) (cast(long) w * a.h / a.w);
            int b;
            if (!r.clipY && cssTab[r.css].minH.mode == SizeMode.fit && !cssTab[r.css].minHKey)
            {
                const c = heightBase(n, w, b); // the automatic minimum: its content
                if (c > h)
                    h = c;
            }
        }
        else
        {
            int b;
            h = heightBase(n, w, b);
        }
        return clampSize(n, true, h, -1, w); // (`w`: an intrinsic keyword min/max height is its content height)
    }

    /// Round 2: node `n`'s padding box, absolute.
    private Rect paddingBox(uint n) const @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        const pb = r.css != none ? cssTab[r.css].border : Pad.init;
        return Rect(r.x + r.border + pb.l, r.y + r.border + pb.t, r.w - 2 * r.border - pb.l - pb.r, r.h - 2 * r.border - pb.t - pb.b);
    }

    /// Round 2: an ancestor grid gives abspos descendant `d` (hoisted through static boxes) its
    /// containing block, `rel` in content-box coordinates of the grid `g`.
    package void setHoistCb(uint g, uint d, Rect rel) @safe pure nothrow @nogc
    {
        const r = nodes[g];
        ref b = cssTab[nodes[d].css];
        b.hoistCb = Rect(r.x + r.pad.l + r.border + rel.x, r.y + r.pad.t + r.border + rel.y, rel.w, rel.h);
        b.hoistSet = true;
    }

    /**
    Round 2: CSS 2 §10.3.7/§10.6.4 with css-position-3's alignment: the border
    box of absolutely positioned `c` in containing block `cb` (any coordinate
    space; the result is in it). Insets narrow it (the inset-modified
    containing block; percentages of its size); an auto size with both insets
    set stretches (unless aligned otherwise), else shrinks to fit; auto margins
    absorb free space; `ja`/`aa` are self-alignments (`Self`: 0 normal, 1 start,
    2 end, 3 center, 4 stretch), `safe` keeps an overflow at the start.
    */
    package Rect absoluteRect(uint c, Rect cb, ubyte ja, ubyte aa, bool jSafe, bool aSafe, bool rtl = false,
        Rect stat = Rect(0, 0, -1, -1), bool mirrorX = false) @safe pure nothrow @nogc
    {
        // Round 2: an axis with both insets auto aligns in the static-position rectangle `stat` (default: `cb`)
        if (stat.w < 0)
            stat = cb;
        const k = nodes[c];
        const b = k.css != none ? cssTab[k.css] : CssBox.init;
        const m = b.margin;
        static int ins(in Inset i, ubyte bit, int v, int len) => i.pcts & bit ? cast(int) (cast(long) len * v / 100) : v;
        static int marg(in Margin mg, ubyte bit, int v, int cbw) => mg.autos & bit ? 0 : mg.pcts & bit ? cast(int) (cast(long) cbw * v / 100) : v;
        // one axis: start, size
        void axis(bool vert, int cbS, int cbLen, ubyte al, bool safe, int size, bool sizeAuto, out int pos, out int outSize,
            scope int delegate(int avail) @safe pure nothrow @nogc fit)
        {
            // (Round 2: `mirrorX`: the horizontal axis runs right to left, so `right` is its start side)
            const flipX = !vert && mirrorX;
            const ubyte bs = vert ? Margin.T : flipX ? Margin.R : Margin.L, be = vert ? Margin.B : flipX ? Margin.L : Margin.R;
            static int side(ubyte bit, int l, int t, int r, int bb) => bit == Margin.L ? l : bit == Margin.T ? t : bit == Margin.R ? r : bb;
            const hasS = (b.inset.set & bs) != 0, hasE = (b.inset.set & be) != 0;
            const s = hasS ? ins(b.inset, bs, side(bs, b.inset.l, b.inset.t, b.inset.r, b.inset.b), cbLen) : 0;
            const e = hasE ? ins(b.inset, be, side(be, b.inset.l, b.inset.t, b.inset.r, b.inset.b), cbLen) : 0;
            const ms = marg(m, bs, side(bs, m.l, m.t, m.r, m.b), cb.w), me = marg(m, be, side(be, m.l, m.t, m.r, m.b), cb.w);
            const statAxis = !hasS && !hasE;
            int imS = cbS + s, imLen = cbLen - s - e;
            if (statAxis)
            {
                // css-position-3 §4.1: both insets auto, so the inset-modified containing block runs from
                // the static-position rectangle's edge on the alignment's side to the far edge of the
                // containing block; centred, it is centred on the rectangle and reaches the nearer edge
                const p0 = vert ? stat.y : stat.x, p1 = p0 + (vert ? stat.h : stat.w), c1 = cbS + cbLen;
                const flip = rtl && !vert; // start is the right
                const lowSide = al == 3 ? 0 : (al == 2) == flip ? 1 : 2; // 1: the low edge, 2: the high
                if (lowSide == 1)
                {
                    imS = p0;
                    imLen = c1 - p0;
                }
                else if (lowSide == 2)
                {
                    imS = cbS;
                    imLen = p1 - cbS;
                }
                else
                {
                    const mid2 = p0 + p1; // twice the centre
                    const half2 = mid2 - 2 * cbS < 2 * c1 - mid2 ? mid2 - 2 * cbS : 2 * c1 - mid2;
                    imS = (mid2 - half2) / 2;
                    imLen = half2;
                }
            }
            const avail = imLen - ms - me;
            int sz;
            if (!sizeAuto)
                sz = size;
            else if (hasS && hasE && (al == 0 || al == 4) && !(m.autos & (bs | be)) && !(vert && b.aspect.active))
                sz = avail; // (an aspect ratio's height follows the width instead)
            else
                sz = fit(avail);
            sz = clampSize(c, vert, sz, cbLen);
            outSize = sz;
            const free = imLen - sz - ms - me;
            const aS = (m.autos & bs) != 0, aE = (m.autos & be) != 0;
            if (hasS && hasE && (aS || aE))
            {
                // auto margins absorb the free space (CSS 2: a negative one goes to the end margin)
                pos = imS + ms + (free <= 0 ? (aS && !aE ? free : 0) : aS && aE ? free / 2 : aS ? free : 0);
                return;
            }
            // one inset set: against it; else aligned in the (inset-modified) containing block
            ubyte a = al;
            if (hasS != hasE) // Round 2: one inset set: against it, whatever the self-alignment (as every engine does)
                a = hasS ? 1 : 2;
            else
            {
                // Round 2: an abspos box takes no part in baseline alignment: `baseline` is `start`, `last
                // baseline` `end` (css-align-3 §4.2); `self-start`/`-end` are taken as `start`/`end`
                if (a == 5 || a == 6)
                    a = 1;
                else if (a == 7 || a == 8)
                    a = 2;
                if (a == 0 || a == 4)
                    a = rtl && !vert ? 2 : 1;
                else if (rtl && !vert && (a == 1 || a == 2)) // start and end are logical
                    a = a == 1 ? 2 : 1;
                if (safe && free < 0)
                    a = rtl && !vert ? 2 : 1;
            }
            pos = imS + ms + (a == 2 ? free : a == 3 ? free / 2 : 0);
        }
        int x, w, y, h;
        const wAuto = k.wMode != SizeMode.fixed && k.wMode != SizeMode.percent;
        const wv = k.wMode == SizeMode.fixed ? k.wValue : k.wMode == SizeMode.percent
            ? cast(int) (cast(long) cb.w * k.wValue / 100) : 0;
        const hAuto = k.hMode != SizeMode.fixed && k.hMode != SizeMode.percent;
        const hv = k.hMode == SizeMode.fixed ? k.hValue : k.hMode == SizeMode.percent
            ? cast(int) (cast(long) cb.h * k.hValue / 100) : 0;
        // an auto width with an aspect ratio and a definite height (or stretched one) follows the height
        const bothV = (b.inset.set & Margin.T) && (b.inset.set & Margin.B);
        const bothH = (b.inset.set & Margin.L) && (b.inset.set & Margin.R);
        if (wAuto && b.aspect.active && (!hAuto || (bothV && (aa == 0 || aa == 4) && !(bothH && (ja == 0 || ja == 4)))))
        {
            int hh;
            axis(true, cb.y, cb.h, aa, aSafe, hv, hAuto, y, hh, (int avail) => avail);
            const tw = cast(int) (cast(long) hh * b.aspect.w / b.aspect.h);
            axis(false, cb.x, cb.w, ja, jSafe, tw, false, x, w, (int avail) => avail);
            h = hh;
            return Rect(x, y, w, h);
        }
        if (k.env.vertical) // Round 2: a vertical box: shrink-to-fit in its inline axis (the height), then its block size
        {
            axis(true, cb.y, cb.h, aa, aSafe, hv, hAuto, y, h,
                (int avail) { const mn = clampSize(c, true, inlineSize(c, true)), mx = clampSize(c, true, inlineSize(c, false));
                    return mx < (avail > mn ? avail : mn) ? mx : (avail > mn ? avail : mn); });
            axis(false, cb.x, cb.w, ja, jSafe, wv, wAuto, x, w, (int avail) => blockSizeAt(c, h));
            return Rect(x, y, w, h);
        }
        axis(false, cb.x, cb.w, ja, jSafe, wv, wAuto, x, w,
            (int avail) { const mn = intrinsicW(c, true), mx = intrinsicW(c, false);
                return mx < (avail > mn ? avail : mn) ? mx : (avail > mn ? avail : mn); });
        axis(true, cb.y, cb.h, aa, aSafe, hv, hAuto, y, h, (int avail) => heightFor(c, w));
        return Rect(x, y, w, h);
    }

    /// Round 2: node `n`'s horizontal (vertical) margins in a core flow box, percentages of `cbW`
    /// (−1: 0); `auto` is 0 there. (Grid, Flex and Block read the margins themselves.)
    pragma(inline, true)
    package int marginH(uint n, int cbW) const @safe pure nothrow @nogc
    {
        if (nodes[n].css == none)
            return 0;
        const m = cssTab[nodes[n].css].margin.resolved(cbW);
        return (m.autos & Margin.L ? 0 : m.l) + (m.autos & Margin.R ? 0 : m.r);
    }
    pragma(inline, true)
    package int marginV(uint n, int cbW) const @safe pure nothrow @nogc
    {
        if (nodes[n].css == none)
            return 0;
        const m = cssTab[nodes[n].css].margin.resolved(cbW);
        return (m.autos & Margin.T ? 0 : m.t) + (m.autos & Margin.B ? 0 : m.b);
    }
    pragma(inline, true)
    package int marginL(uint n, int cbW) const @safe pure nothrow @nogc
        => nodes[n].css == none ? 0 : (cssTab[nodes[n].css].margin.autos & Margin.L ? 0 : cssTab[nodes[n].css].margin.resolved(cbW).l);
    pragma(inline, true)
    package int marginT(uint n, int cbW) const @safe pure nothrow @nogc
        => nodes[n].css == none ? 0 : (cssTab[nodes[n].css].margin.autos & Margin.T ? 0 : cssTab[nodes[n].css].margin.resolved(cbW).t);

    // Round 3: the same, compiled out where a parent knows none of its children has CSS (`kidsCss`)
    pragma(inline, true)
    private int marginAx(bool css, bool vertical)(uint c, int cbW) const @safe pure nothrow @nogc
    {
        static if (!css)
            return 0;
        else static if (vertical)
            return marginV(c, cbW);
        else
            return marginH(c, cbW);
    }
    pragma(inline, true)
    private int marginSide(bool css, bool left)(uint c, int cbW) const @safe pure nothrow @nogc
    {
        static if (!css)
            return 0;
        else static if (left)
            return marginL(c, cbW);
        else
            return marginT(c, cbW);
    }
    pragma(inline, true)
    private int clampT(bool css)(uint n, bool height, int v, int cb = -1, int w = -1) @safe pure nothrow @nogc
    {
        static if (!css)
            return v;
        else
            return clampSize(n, height, v, cb, w);
    }

    // ── Round 2: vertical writing modes (an orthogonal flow inside a horizontal parent) ─────────
    // A layout measures logically (`measure`: inline size in, block size out); for a vertical node
    // the core reads its inline size as its height and its block size as its width.

    /// The block size (physical width) of vertical node `n` given inline (vertical) room `inl`.
    package int blockSizeAt(uint n, int inl) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        if (r.wMode == SizeMode.fixed)
            return clampSize(n, false, r.wValue);
        const insB = r.pad.l + r.pad.r + 2 * r.border, insI = r.pad.t + r.pad.b + 2 * r.border;
        const room = r.hMode == SizeMode.fixed ? clampSize(n, true, r.hValue) - insI : inl >= int.max / 2 ? int.max : inl - insI;
        int v;
        if (r.kind == Kind.text)
            v = (textLines(r, room) * lineH(r));
        else if (r.ext != none && exts[r.ext].custom.measure !is null)
            v = measureNode(n, room >= int.max / 2 ? Constraints.init : Constraints(maxW: room)).h;
        else
        {
            int flow;
            // Round 3: each child's percentage padding against the inline room (indefinite: 0), as its
            // arrange resolves it, not as the last context left it (fuzz seed 112304: cache on ≠ off)
            const bm = basisUndo.length;
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
            {
                if (nodes[c].floating)
                    continue;
                setCb(c, room >= int.max / 2 ? -1 : room, true);
                const b = blockSizeAt(c, room);
                v = r.dir == Dir.column ? v + b + (flow ? r.gap : 0) : (b > v ? b : v);
                flow++;
            }
            unwind(bm, pubUndo.length);
        }
        return clampSize(n, false, v + insB);
    }

    /// The min-/max-content inline size (physical height) of vertical node `n`.
    package int inlineSize(uint n, bool min) @safe pure nothrow @nogc
    {
        // an intrinsic size: percentage padding against zero, as `intrinsicW`
        if (nodes[n].css != none && cssTab[nodes[n].css].padPctMask && nodes[n].cbW != -1)
        {
            const bm = basisUndo.length;
            setCb(n, -1, true);
            const v = inlineSize(n, min);
            unwind(bm, pubUndo.length);
            return v;
        }
        const r = nodes[n];
        const insI = r.pad.t + r.pad.b + 2 * r.border;
        int v;
        if (r.kind == Kind.text)
            v = min ? textMinW(r) : textMaxW(r);
        else if (r.ext != none && exts[r.ext].custom.intrinsic !is null)
            v = runIntrinsic(n, min ? Intrinsic.minContent : Intrinsic.maxContent);
        else
        {
            // an intrinsic size: the children's percentage padding against zero (cyclic), whatever an
            // arrange set (a fixed content-box height grows by it: the fuzzer, seed 147), as `runIntrinsic`
            const bm = basisUndo.length;
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
                setCb(c, -1, true);
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
            {
                if (nodes[c].floating)
                    continue;
                const s = nodes[c].hMode == SizeMode.fixed ? nodes[c].hValue : inlineSize(c, min);
                v = r.dir == Dir.row ? v + s : (s > v ? s : v);
            }
            unwind(bm, pubUndo.length);
        }
        return v + insI;
    }

    /// Round 2: vertical node `n`'s first (`last`: last) baseline given inline room `inl` (its border
    /// box), from its block-start border edge (the right in vertical-rl) along its block axis; −1: none
    /// (a scroll container's, or a box without in-flow content, is synthesised by the aligner).
    package int blockBaselineAt(uint n, int inl, bool last) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        if (r.kind == Kind.text || (r.css != none && (r.clipX || r.clipY) && (r.ext == none
            || exts[r.ext].custom.measure is null || !exts[r.ext].custom.blockContainer)))
            return -1;
        const insI = r.pad.t + r.pad.b + 2 * r.border;
        const room = r.hMode == SizeMode.fixed ? clampSize(n, true, r.hValue) - insI : inl >= int.max / 2 ? int.max : inl - insI;
        const start = (r.env.vrl ? r.pad.r : r.pad.l) + r.border;
        if (r.ext != none && exts[r.ext].custom.measure !is null)
        {
            const wl = wantLast;
            wantLast = last;
            const m = measureNode(n, room >= int.max / 2 ? Constraints.init : Constraints(maxW: room));
            wantLast = wl;
            const b = last ? m.lastBaseline : m.baseline;
            return b >= 0 ? start + b : -1;
        }
        int at = start, b = -1, flow;
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            if (nodes[c].floating)
                continue;
            if (r.dir == Dir.column && flow++)
                at += r.gap;
            const cb = blockBaselineAt(c, room, last);
            if (cb >= 0)
                b = at + cb;
            if (!last && b >= 0)
                break;
            if (r.dir == Dir.column)
                at += blockSizeAt(c, room);
        }
        return b;
    }

    /// A vertical node's height in a horizontal parent: its inline size (fit-content against an
    /// indefinite room: max-content; an aspect ratio from the width, floored by its min-content).
    private int verticalHeight(uint n, int w) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        int h;
        if (r.hMode == SizeMode.fixed)
            h = r.hValue;
        else if (r.css != none && cssTab[r.css].aspect.active)
        {
            const a = cssTab[r.css].aspect;
            h = cast(int) (cast(long) w * a.h / a.w);
            if (!r.clipY && cssTab[r.css].minH.mode == SizeMode.fit && !cssTab[r.css].minHKey)
            {
                const m = inlineSize(n, true);
                if (m > h)
                    h = m;
            }
        }
        else
            h = inlineSize(n, false);
        return clampSize(n, true, h);
    }

    /// Round 2: node `p`'s content-box height while an intrinsic width below it is asked: pushed
    /// (`pushKnownH`), or a fixed height; −1: unknown.
    private int knownHeight(uint p) @safe pure nothrow @nogc
    {
        ref const r = nodes[p];
        // a grid's items resolve percentages against their grid areas (the grid pushes those itself)
        if (r.ext != none && exts[r.ext].custom.placesAbsolute)
            return -1;
        if (r.knownH >= 0)
            return r.knownH;
        if (r.hMode == SizeMode.fixed)
            return clampSize(p, true, r.hValue, -1, -1, false) - r.pad.t - r.pad.b - 2 * r.border;
        return -1;
    }

    /// Round 2: `p`'s content height is `h` until the enclosing `unwind`.
    package void pushKnownH(uint p, int h) @safe pure nothrow @nogc
    {
        basisUndo ~= BasisUndo(p, nodes[p].knownH, 2);
        nodes[p].knownH = h;
        knownDepth++;
    }

    /// Round 2: the min-/max-content width of `n` when its content-box height is `h` (a percentage
    /// height chain below it to an aspect ratio resolves against it).
    package int intrinsicWAtHeight(uint n, bool min, int h) @safe pure nothrow @nogc
    {
        const bm = basisUndo.length;
        pushKnownH(n, h);
        const v = intrinsicW(n, min);
        unwind(bm, pubUndo.length);
        return v;
    }

    /// Round 2: a percentage-height node's intrinsic width while its parent's height is known: an
    /// aspect ratio transfers it; otherwise its content sees its resolved height.
    private int percentHeightW(uint n, bool min) @safe pure nothrow @nogc
    {
        const r = nodes[n];
        const ph = knownHeight(r.parent);
        const h = clampSize(n, true, cast(int) (cast(long) ph * r.hValue / 100), ph);
        if (r.css != none && cssTab[r.css].aspect.active)
        {
            const a = cssTab[r.css].aspect;
            int v = cast(int) (cast(long) h * a.w / a.h);
            if (!r.clipX)
            {
                const m = contentW(n, true);
                if (m > v)
                    v = m;
            }
            return v;
        }
        const bm = basisUndo.length;
        pushKnownH(n, h - r.pad.t - r.pad.b - 2 * r.border);
        const v = contentW(n, min);
        unwind(bm, pubUndo.length);
        return v;
    }

    /// Round 2: `v` (a border-box size of node `n`) clamped by its min-/max-width
    /// (`height`: -height); percentages resolve against `cb` (−1: indefinite, then
    /// they behave as `auto`/`none`). Never below its padding and border. Round 2: `w`, the
    /// width `n` is laid out at, resolves an intrinsic keyword min/max height (−1: unknown, `auto`/`none`);
    /// `keys = false` ignores intrinsic keywords (a percentage basis: they depend on the content it sizes).
    pragma(inline, true)
    package int clampSize(uint n, bool height, int v, int cb = -1, int w = -1, bool keys = true) @safe pure nothrow @nogc
        => nodes[n].css == none ? v : clampSlow(n, height, v, cb, w, keys);

    private int clampSlow(uint n, bool height, int v, int cb, int w, bool keys) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        ref const b = cssTab[r.css];
        // Round 2: a percentage min/max height resolves against the parent's known or fixed height
        if (height && cb < 0 && r.parent != none && (b.maxH.mode == SizeMode.percent || b.minH.mode == SizeMode.percent))
            cb = knownHeight(r.parent);
        const inset = (height ? r.pad.t + r.pad.b - b.gutter.t - b.gutter.b : r.pad.l + r.pad.r - b.gutter.l - b.gutter.r)
            + 2 * r.border;
        {
            int hi = limitSize(n, height, true, cb, int.max, w, keys), lo = limitSize(n, height, false, cb, 0, w, keys);
            // Round 2: an aspect ratio transfers the other axis' definite min/max (css-sizing-4 §5.1)
            if (b.aspect.active && (height ? r.hMode : r.wMode) != SizeMode.fixed)
            {
                const oHi = limitSize(n, !height, true, -1, -1, -1, false), oLo = limitSize(n, !height, false, -1, 0, -1, false);
                long tr(int v) => height ? cast(long) v * b.aspect.h / b.aspect.w : cast(long) v * b.aspect.w / b.aspect.h;
                if (oHi >= 0 && tr(oHi) < hi)
                    hi = cast(int) tr(oHi);
                if (oLo > 0 && tr(oLo) > lo)
                    lo = cast(int) tr(oLo);
            }
            if (v > hi)
                v = hi;
            if (v < lo)
                v = lo;
        }
        return v < inset ? inset : v;
    }

    /**
    Round 2: node `n`'s min (`isMax`: max) width (`height`: height) as a border-box size: a fixed one; a
    percentage of `cb`; `dflt` for `auto`/`none` or a percentage of an indefinite `cb` (−1). With
    `box-sizing: content-box` (`CssBox.contentBox`) a fixed one grows by the resolved percentage padding
    and a percentage one adds the padding and border (css-sizing-3 §3.1, css-box-4 §5.1).

    An intrinsic keyword (`keys`) is the box's own intrinsic size (css-sizing-3 §3.2): in the inline
    axis its min-content or max-content width, or for `fit-content` the max-content width clamped below by
    the min-content one to the room `cb` leaves beside its margins (max-content when `cb` is indefinite);
    in the block axis every keyword is the automatic block size, its content height at width `w` (`dflt`
    while `w` is unknown, −1). A layout asking for its own limits while it sizes itself passes `keys =
    false`: the keyword would ask that same sizing.
    */
    package int limitSize(uint n, bool height, bool isMax, int cb, int dflt, int w = -1, bool keys = true)
        @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        if (r.css == none)
            return dflt;
        ref const b = cssTab[r.css];
        if (const key = height ? (isMax ? b.maxHKey : b.minHKey) : (isMax ? b.maxWKey : b.minWKey))
        {
            if (!keys || r.env.vertical) // (a vertical box's keywords: not lowered)
                return dflt;
            if (height)
            {
                int base;
                return w >= 0 ? heightBase(n, w, base) : dflt;
            }
            const mn = contentW(n, true);
            if (key == SizeKey.minContent)
                return mn;
            const mx = contentW(n, false);
            if (key == SizeKey.maxContent || cb < 0)
                return mx;
            const room = cb - marginH(n, cb);
            return mx < room ? mx : mn > room ? mn : room;
        }
        const s = height ? (isMax ? b.maxH : b.minH) : (isMax ? b.maxW : b.minW);
        if (s.mode == SizeMode.fixed)
            return b.contentBox ? s.value + pctPadOn(r, b, height) : s.value;
        if (s.mode != SizeMode.percent || cb < 0)
            return dflt;
        const v = cast(int) (cast(long) cb * s.value / 100);
        return b.contentBox ? v + (height ? r.pad.t + r.pad.b - b.gutter.t - b.gutter.b
            : r.pad.l + r.pad.r - b.gutter.l - b.gutter.r) + 2 * r.border : v;
    }

    /// Round 2: the part of node `r`'s padding in an axis that is resolved percentage padding.
    private static int pctPadOn(in NodeRec r, in CssBox b, bool height) @safe pure nothrow @nogc
        => height ? r.pad.t + r.pad.b - b.padBase.t - b.padBase.b : r.pad.l + r.pad.r - b.padBase.l - b.padBase.r;

    /// Height and first baseline (from the top; the bottom edge when it has none).
    private int heightBase(uint n, int w, out int base) @safe pure nothrow @nogc
    {
        // Round 3: a height asked under a line budget (rare: a line clamp above) takes the protocol's path
        if (budgetNow >= 0)
            return heightBaseBudget(n, w, base);
        count(stats.heightQ);
        // Round 1: a leaf (a text: one scan) is cheaper to recompute than to look up
        const leaf = !nodes[n].childCount && nodes[n].ext == none;
        const cache = intrinsicCache && !nodes[n].groupBelow && !leaf;
        const key = cache ? ctxKey(n, true) : 0;
        int h;
        if (cache && qget(n, 2, w, key, h, base))
            return h;
        h = heightRun(n, w, base, leaf);
        if (cache)
            qput(n, 2, w, key, h, base);
        return h;
    }

    /// Round 3: the line-budget protocol's height: the budget (`budgetNow`) is in the key, node `n`'s own
    /// layout reads it (`LayoutCtx.lineBudget`), and the lines its answer consumed are cached with it and
    /// handed back (`consumedNow`).
    private int heightBaseBudget(uint n, int w, out int base) @safe pure nothrow @nogc
    {
        const budget = budgetNow;
        budgetNow = -1;
        count(stats.heightQ);
        const leaf = !nodes[n].childCount && nodes[n].ext == none;
        const cache = intrinsicCache && !nodes[n].groupBelow && !leaf;
        const key = cache ? mix(ctxKey(n, true), cast(ulong) budget + 2) : 0;
        int h, used;
        if (cache && qget(n, 2, w, key, h, base, used))
        {
            consumedNow = used;
            return h;
        }
        const savedNode = budgetNode, savedBudget = budgetSelf, savedConsumed = consumedSelf;
        budgetNode = n;
        budgetSelf = budget;
        consumedSelf = 0;
        h = heightRun(n, w, base, leaf);
        used = consumedSelf;
        budgetNode = savedNode;
        budgetSelf = savedBudget;
        consumedSelf = savedConsumed;
        consumedNow = used;
        if (cache)
            qput(n, 2, w, key, h, base, used);
        return h;
    }

    /// Round 3: a height query's work once its cache missed (both paths above).
    pragma(inline, true)
    private int heightRun(uint n, int w, out int base, bool leaf) @safe pure nothrow @nogc
    {
        if (leaf)
            count(stats.leafC);
        else
            count(stats.heightC);
        const bm = basisUndo.length, pm = pubUndo.length;
        if (nodes[n].container)
            pushBasis(n, w);
        const wl = wantLast; // Round 2: a height never needs a last baseline
        wantLast = false;
        const h = computeHeight(n, w, base);
        wantLast = wl;
        unwind(bm, pm);
        return h;
    }

    /// Round 1: the width a core flow box `p` gives child `c` from inner
    /// width `innerW` — the one rule `arrangeFlow`/`arrangeOverlay` and the
    /// height queries share, so measure and arrange agree.
    /// Round 3: a child without CSS box properties takes round 1's rule (no margins, clamps or padding basis).
    pragma(inline, true)
    private int flowChildW(uint p, uint c, int innerW) @safe pure nothrow @nogc
        => nodes[c].css == none ? flowChildWT!false(p, c, innerW) : flowChildWT!true(p, c, innerW);

    pragma(inline, true) // Round 3: as round 1 had it (the CSS calls grew it past the inliner's budget)
    private int flowChildWT(bool css)(uint p, uint c, int innerW) @safe pure nothrow @nogc
    {
        static if (css)
            setCb(c, innerW); // Round 2: its percentage padding
        ref const r = nodes[p];
        ref const k = nodes[c];
        int w = clampT!css(c, false, resolve(k.wMode, k.wValue, fitWOf(c), innerW), innerW);
        const room = innerW - marginAx!(css, false)(c, innerW); // Round 2: less its margins
        if (r.dir == Dir.column && (k.wMode == SizeMode.fit || k.wMode == SizeMode.group) && w > room && !r.clipX)
            w = clampT!css(c, false, room, innerW);
        return w;
    }

    /// Round 1: whether child `c` of box `p` takes its content height (a
    /// percent height against an indefinite, `fit`, height is `auto`).
    private bool contentHeight(uint p, uint c) const @safe pure nothrow @nogc
        => nodes[c].hMode == SizeMode.fit || (nodes[c].hMode == SizeMode.percent && nodes[p].hMode == SizeMode.fit
            && !nodes[p].definiteH);

    private int computeHeight(uint n, int w, out int base) @safe pure nothrow @nogc
    {
        base = -2;
        ref const r = nodes[n];
        const custom = r.ext != none && exts[r.ext].custom.measure !is null;
        if (r.kind == Kind.text)
        {
            base = ascent(r);
            return r.fitStable && w >= cast(int) r.fitW ? r.fitH : textHeight(r, w);
        }
        const innerW = w - r.pad.l - r.pad.r - 2 * r.border;
        const extra = r.pad.t + r.pad.b + 2 * r.border;
        if (custom)
        {
            const m = measureNode(n, Constraints(maxW: innerW)); // Q9:ctx
            base = m.baseline >= 0 ? m.baseline + r.pad.t + r.border : -1; // Round 2: none (synthesised by the caller)
            return m.h + extra;
        }
        if (r.fitStable && w >= cast(int) r.fitW) // Round 1: every width below is its fit: the close-time height holds
            return r.fitH;
        if (r.kind == Kind.box && r.dir == Dir.column)
        {
            int sum, flow;
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
            {
                if (nodes[c].floating)
                    continue;
                sum += heightFor(c, flowChildW(n, c, innerW)) + marginV(c, innerW);
                flow++;
            }
            return sum + (flow > 1 ? r.gap * (flow - 1) : 0) + extra;
        }
        if (r.kind == Kind.box && r.dir == Dir.row)
            return rowHeight(n, innerW) + extra;
        if (r.kind == Kind.box && (r.dir == Dir.stack || r.dir == Dir.anchor))
        {
            int mh;
            foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
                if (!nodes[c].floating)
                {
                    const hh = heightFor(c, flowChildW(n, c, innerW)) + marginV(c, innerW);
                    if (hh > mh)
                        mh = hh;
                }
            return mh + extra;
        }
        return r.fitH;
    }

    /// Q2: a row's height at inner width `innerW`: its children's widths as
    /// `arrangeFlow` gives them (fit, then the leftover to grow, integer-exact), the tallest.
    private int rowHeight(uint n, int innerW) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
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
                used += flowChildW(n, c, innerW);
            used += marginH(c, innerW);
        }
        if (flow > 1)
            used += r.gap * (flow - 1);
        const left = innerW - used > 0 ? innerW - used : 0;
        const q = weight ? left / weight : 0;
        int rem = weight ? left % weight : 0;
        int mh;
        foreach (c; ks)
        {
            if (nodes[c].floating)
                continue;
            int kw;
            if (nodes[c].wMode == SizeMode.grow)
            {
                const wt = nodes[c].wValue > 0 ? nodes[c].wValue : 1;
                kw = q * wt;
                if (rem)
                {
                    const e = rem < wt ? rem : wt;
                    kw += e;
                    rem -= e;
                }
            }
            else
                kw = flowChildW(n, c, innerW);
            const hh = heightFor(c, kw) + marginV(c, innerW);
            if (hh > mh)
                mh = hh;
        }
        return mh;
    }

    private void arrangeNode(uint n) @safe pure nothrow @nogc
    {
        if (nodes[n].container) // Q2:container: resolve its lengths at the width it got
            rebase(n, nodes[n].w);
        if (nodes[n].childCount == 0 && nodes[n].ext == none)
        {
            nodes[n].arranged = true;
            return;
        }
        if (nodes[n].ext != none && exts[nodes[n].ext].build !is null)
        {
            ref const b = nodes[n];
            buildDeferred(n, Size(b.w - b.pad.l - b.pad.r - 2 * b.border, b.h - b.pad.t - b.pad.b - 2 * b.border)); // mechanism (b'): build during layout
        }
        // Round 3: by reference from here on (a copy of the record cost ~40 instructions a node): only a
        // deferred build (above) appends to the node table, and this node's children arrange last
        ref const r = nodes[n];
        const ox = r.x + r.pad.l + r.border, oy = r.y + r.pad.t + r.border;
        const innerW = r.w - r.pad.l - r.pad.r - 2 * r.border;
        const innerH = r.h - r.pad.t - r.pad.b - 2 * r.border;
        const ks2 = kids[r.kidStart .. r.kidStart + r.childCount];

        // Round 2: a definite height below which a width follows a height (an aspect ratio under a
        // percentage chain) is known to the intrinsic queries its layout asks
        const knownMark = basisUndo.length;
        if (r.heightDep && (r.hMode == SizeMode.fixed || r.definiteH))
            pushKnownH(n, innerH);
        if (r.ext != none && exts[r.ext].custom.active)
            arrangeCustom(n, ox, oy, innerW, innerH);
        else if (r.kind == Kind.virtualList) // HYBRID
            arrangeVirtual(n, ox, oy, innerW);
        else if (r.dir == Dir.row || r.dir == Dir.column)
            arrangeFlow(n, ox, oy, innerW, innerH);
        else
            arrangeOverlay(n, ox, oy, innerW, innerH);
        unwind(knownMark, pubUndo.length);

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
            if (k.css != none && cssTab[k.css].absolute) // Round 2: CSS `position: absolute`
            {
                const pStatic = r.css != none && cssTab[r.css].staticPos;
                if (!pStatic && r.ext != none && exts[r.ext].custom.placesAbsolute)
                    continue; // its parent's layout placed it in a containing block (a grid area)
                // the containing block: the nearest positioned ancestor's padding box, or (hoisted through
                // static boxes) the grid area an ancestor grid gave it; a static parent's content box is the
                // static-position rectangle (css-grid-2 §10.2)
                ref const kb = cssTab[k.css];
                Rect cb;
                if (pStatic && kb.hoistSet)
                    cb = kb.hoistCb;
                else
                {
                    uint an = n;
                    while (an != none && nodes[an].css != none && cssTab[nodes[an].css].staticPos && nodes[an].parent != none)
                        an = nodes[an].parent;
                    cb = paddingBox(an);
                }
                const stat = pStatic ? Rect(r.x + r.pad.l + r.border, r.y + r.pad.t + r.border, innerW, innerH) : Rect(0, 0, -1, -1);
                const a = absoluteRect(c, cb, kb.jSelf, kb.aSelf, kb.jSafe, kb.aSafe, r.env.rtl, stat);
                const bd = kb.border;
                k.x = a.x;
                k.y = a.y;
                k.w = a.w;
                k.h = a.h;
                cast(void) bd;
                continue;
            }
            k.w = resolve(k.wMode, k.wValue, fitWOf(c), innerW);
            k.h = resolve(k.hMode, k.hValue, k.fitH, innerH);
            const baseW = k.floatTo == FloatTo.root ? nodes[0].w : r.w;
            k.x = (k.floatTo == FloatTo.root ? 0 : r.x) + k.floatX
                + (k.attachX == Align.end ? baseW - k.w : k.attachX == Align.center ? (baseW - k.w) / 2 : 0);
            k.y = (k.floatTo == FloatTo.root ? 0 : r.y) + k.floatY;
        }
        // Q9:laidout: every in-flow child's rectangle is now final (Round 3: one pass with the relative offsets)
        foreach (c; ks2)
        {
            ref k = nodes[c];
            if (!k.floating && k.css != none)
                relativeOffset(k, innerW, innerH);
            if (k.overlay)
                continue;
            k.placed = true;
            if (k.kind == Kind.text && (k.provisional || surface.backend == Backend.gui)) // Q2: at its size
                k.truncated = k.nowrap ? k.w < textMaxW(k) : k.w > 0 && k.h < textHeight(k, k.w);
            else if (k.kind == Kind.text) // Q9:trunc
                k.truncated = k.hMode == SizeMode.fixed && k.hValue == 1 ? k.w < cast(int) k.fitW
                    : k.w > 0 && k.h < cast(int) ((k.fitW + k.w - 1) / k.w);
        }
        nodes[n].arranged = true; // Round 1: what it published (setResult) is final
        if (nodes[n].hidden) // Round 1: its layout hid it (`hideSelf`)
            return;
        // (by index: a child's deferred build appends to `kids`, which may move; `r` is not read again)
        const kidStart = r.kidStart, kidCount = r.childCount;
        foreach (i; 0 .. kidCount)
        {
            const c = kids[kidStart + i];
            if (!nodes[c].hidden && !nodes[c].overlay) // Q9:hide, Q9:overlay
                arrangeNode(c);
        }
    }

    /// Round 2: CSS `position: relative` offsets move in-flow child `k` after its parent placed it (left
    /// wins over right, top over bottom; percentages of the content box, or of the grid area it was given).
    private void relativeOffset(ref NodeRec k, int innerW, int innerH) @safe pure nothrow @nogc
    {
        if (cssTab[k.css].absolute || !cssTab[k.css].inset.set)
            return;
        const ins = cssTab[k.css].inset;
        int pv(int v, ubyte bit, int len) => ins.pcts & bit ? cast(int) (cast(long) len * v / 100) : v;
        const cw = k.relCbW >= 0 ? k.relCbW : innerW, ch = k.relCbH >= 0 ? k.relCbH : innerH;
        k.relCbW = k.relCbH = -1;
        k.x += ins.set & Margin.L ? pv(ins.l, Margin.L, cw) : ins.set & Margin.R ? -pv(ins.r, Margin.R, cw) : 0;
        k.y += ins.set & Margin.T ? pv(ins.t, Margin.T, ch) : ins.set & Margin.B ? -pv(ins.b, Margin.B, ch) : 0;
    }

    /// Round 3: one body, two instances: a box none of whose children has CSS box properties (`kidsCss`)
    /// runs round 1's loops, without a margin, clamp or containing-block test per child and helper.
    private void arrangeFlow(uint n, int ox, int oy, int innerW, int innerH) @safe pure nothrow @nogc
        => nodes[n].kidsCss ? arrangeFlowT!true(n, ox, oy, innerW, innerH) : arrangeFlowT!false(n, ox, oy, innerW, innerH);

    private void arrangeFlowT(bool css)(uint n, int ox, int oy, int innerW, int innerH) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        const row = r.dir == Dir.row;
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        const main = row ? innerW : innerH;
        const cross = row ? innerH : innerW;
        const scrollMain = row ? r.clipX : r.clipY;
        // widths first (height may depend on width), main-axis sizes, grow weights
        int used, weight, flow;
        static if (css)
            foreach (c; ks)
                if (!nodes[c].floating)
                    setCb(c, innerW); // Round 2: percentage padding against our content box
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
                    k.w = clampT!css(c, false, resolve(k.wMode, k.wValue, fitWOf(c), innerW), innerW);
                used += k.w + marginAx!(css, false)(c, innerW); // Round 2: its outer size
            }
            else
            {
                k.w = flowChildWT!css(n, c, innerW);
                if (k.hMode == SizeMode.grow)
                {
                    weight += k.hValue > 0 ? k.hValue : 1;
                    k.h = 0;
                }
                else
                    k.h = contentHeight(n, c) ? heightFor(c, k.w) : clampT!css(c, true, resolve(k.hMode, k.hValue, k.fitH, innerH), nodes[n].hMode != SizeMode.fit || nodes[n].definiteH ? innerH : -1, k.w);
                used += k.h + marginAx!(css, true)(c, innerW);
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
                k.h = contentHeight(n, c) ? heightFor(c, k.w) : clampT!css(c, true, resolve(k.hMode, k.hValue, k.fitH, innerH), nodes[n].hMode != SizeMode.fit || nodes[n].definiteH ? innerH : -1, k.w);
            const ksize = row ? k.h + marginAx!(css, true)(c, innerW) : k.w + marginAx!(css, false)(c, innerW); // Round 2: outer
            const crossAlign = row ? r.alignY : r.alignX;
            const slack = cross - ksize;
            const off = slack <= 0 ? 0 : crossAlign == Align.center ? slack / 2
                : crossAlign == Align.end ? slack : 0;
            const ml = marginSide!(css, true)(c, innerW), mt = marginSide!(css, false)(c, innerW);
            if (row)
            {
                k.x = r.revMain ? ox + innerW - at - (marginAx!(css, false)(c, innerW) - ml) - k.w + r.scrollX : ox + at + ml - r.scrollX;
                k.y = oy + off + mt;
                at += k.w + marginAx!(css, false)(c, innerW) + r.gap;
            }
            else
            {
                k.x = ox + off + ml;
                k.y = oy + at + mt - r.scrollY;
                at += k.h + marginAx!(css, true)(c, innerW) + r.gap;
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
        ref const r = nodes[n];
        foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            ref k = nodes[c];
            if (k.floating)
                continue;
            k.w = flowChildW(n, c, innerW);
            k.h = contentHeight(n, c) ? heightFor(c, k.w) : clampSize(c, true, resolve(k.hMode, k.hValue, k.fitH, innerH), nodes[n].hMode != SizeMode.fit || nodes[n].definiteH ? innerH : -1, k.w);
            if (r.dir == Dir.anchor)
            {
                k.x = ox + divRound(innerW * k.data.a, 10_000) - divRound(k.w * k.data.c, 10_000);
                k.y = oy + divRound(innerH * k.data.b, 10_000) - divRound(k.h * k.data.d, 10_000);
            }
            else
            {
                const sx = innerW - k.w - marginH(c, innerW), sy = innerH - k.h - marginV(c, innerW); // Round 2: outer
                k.x = ox + marginL(c, innerW) + (r.alignX == Align.center ? sx / 2 : r.alignX == Align.end ? sx : 0);
                k.y = oy + marginT(c, innerW) + (r.alignY == Align.center ? sy / 2 : r.alignY == Align.end ? sy : 0);
            }
        }
    }

    /// Mechanism (a): the layout's `arrange` places the children.
    private void arrangeCustom(uint n, int ox, int oy, int innerW, int innerH) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        ref const c = exts[r.ext].custom;
        fillChildren(childScratch, n, c.rawKids);
        auto ctx = LayoutCtx(&this, kids[r.kidStart .. r.kidStart + r.childCount], n, r.env.vertical, r.env.vrl);
        intsTaken = false;
        const mark = scratchStack.mark(); // Q2:scratch
        const bm = basisUndo.length;
        const vert = r.env.vertical; // Round 2: a vertical layout runs logically (inline = vertical)
        // Round 3: the line budget its parent's arrange handed it (`LayoutCtx.handBudget`), if any
        const savedNode = budgetNode, savedBudget = budgetSelf;
        if (armBudgets.length)
            foreach_reverse (ref a; armBudgets[])
                if (a.node == n)
                {
                    budgetNode = n;
                    budgetSelf = a.budget;
                    break;
                }
        c.arrange(params(c.params, c.paramsLen), vert ? Size(innerH, innerW) : Size(innerW, innerH), childScratch[], ctx);
        budgetNode = savedNode;
        budgetSelf = savedBudget;
        if (vert)
            foreach (ref ch; childScratch[])
            {
                const t = ch;
                ch.x = t.y;
                ch.y = t.x;
                ch.w = t.h;
                ch.h = t.w;
                if (r.env.vrl) // vertical-rl: block start is the right
                    ch.x = innerW - ch.x - ch.w;
            }
        unwind(bm, pubUndo.length); // the contexts it entered; what it published while arranging commits
        scratchStack.release(mark);
        foreach (i, k; kids[r.kidStart .. r.kidStart + r.childCount])
        {
            const ch = childScratch[i];
            nodes[k].x = ox + ch.x - r.scrollX;
            nodes[k].y = oy + ch.y - r.scrollY;
            nodes[k].w = ch.w;
            nodes[k].h = ch.h;
            if (ch.hidden && !nodes[k].hidden)
                epoch++; // Round 1: a size group no longer counts it
            nodes[k].hidden = ch.hidden; // Q9:hide
            nodes[k].zOrder = ch.z;      // Q9:z
            nodes[k].definiteH = ch.definiteH; // Round 2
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
        nodes[n].kidsCss = false;
        foreach (ref p; run)
        {
            kids ~= p.node;
            if (nodes[p.node].css != none) // Round 3
                nodes[n].kidsCss = true;
        }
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
                case StateField.open: s.open = wr.value != 0; break;
            }
        }
        writes.clear();
        if (reconcileFocusOnCommit)
            reconcileFocus(); // Round 1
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

    /**
    Round 1: focus never rests on what cannot take it. An element that is
    focused in the store but hidden, collapsed or disabled this frame hands
    focus to the next focusable element in Tab order (else the previous),
    so Enter after a resize reaches what the user sees.
    */
    private void reconcileFocus() @safe pure nothrow @nogc
    {
        // the store holds few entries: find what it says is focused, then that element (O(store + nodes))
        ulong fid;
        foreach (ref e; store.entries[])
            if (e.id && e.state.focused)
            {
                fid = e.id;
                break;
            }
        if (fid == 0)
            return;
        const at = nodeById(fid);
        foreach (i; at == none ? 0 : at .. at == none ? 0 : at + 1)
        {
            if (shown(Node(i)) && focusableAt(Node(i)))
                continue;
            store.put(nodes[i].id).focused = false;
            uint to = none;
            foreach (j; i + 1 .. cast(uint) nodes.length)
                if (shown(Node(j)) && focusableAt(Node(j)))
                {
                    to = j;
                    break;
                }
            if (to == none)
                foreach_reverse (j; 0 .. i)
                    if (shown(Node(j)) && focusableAt(Node(j)))
                    {
                        to = j;
                        break;
                    }
            if (to != none)
                store.put(nodes[to].id).focused = true;
            return; // one focus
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
        ref const r = nodes[n];
        return LaidOut(true, Rect(r.x, r.y, r.w, r.h), r.hidden, r.truncated, r.result, r.arranged);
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
                reads ~= LastRead(id, mix(e.index.contentHash, e.index.total), true);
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
                    if (e.id == r.id && (mix(e.index.contentHash, e.index.total)) != r.hash)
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
    /// Round 1: exit ghosts paint above the flow and below the overlays (a
    /// modal stays on top), each inside the clip it was painted in.
    void paint(ref DrawList list, int now = 0) @safe pure nothrow @nogc
    {
        if (nodes.length == 0)
            return;
        anim.beginPaint(this, now); // Q9:anim: unmounted exit-animated elements become ghosts
        clipNow = unclipped;
        paintNode(0, list, now);
        anim.paintGhosts(list, now, texts);
        foreach (o; overlayQueue[]) // Q9:overlay: above the flow, outside every clip
            if (!nodes[o].hidden)
            {
                clipNow = unclipped;
                paintNode(o, list, now);
            }
    }

    private enum Rect unclipped = Rect(-(1 << 29), -(1 << 29), 1 << 30, 1 << 30);

    private static Rect intersect(Rect a, Rect b) @safe pure nothrow @nogc
    {
        const x0 = a.x > b.x ? a.x : b.x, y0 = a.y > b.y ? a.y : b.y;
        const x1 = a.x + a.w < b.x + b.w ? a.x + a.w : b.x + b.w, y1 = a.y + a.h < b.y + b.h ? a.y + a.h : b.y + b.h;
        return Rect(x0, y0, x1 > x0 ? x1 - x0 : 0, y1 > y0 ? y1 - y0 : 0);
    }

    /// Round 1: in-flow children by `z` (ascending, stable), then floating
    /// ones: paint order; hit testing walks it backwards.
    private void zOrdered(uint n, scope void delegate(uint) @safe pure nothrow @nogc visit, bool reverse) const
        @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
        const ks = kids[r.kidStart .. r.kidStart + r.childCount];
        int lo = int.max, hi = int.min;
        foreach (c; ks)
            if (!nodes[c].floating && !nodes[c].hidden)
            {
                if (nodes[c].zOrder < lo) lo = nodes[c].zOrder;
                if (nodes[c].zOrder > hi) hi = nodes[c].zOrder;
            }
        void level(int z)
        {
            if (reverse)
            {
                foreach_reverse (c; ks)
                    if (!nodes[c].floating && !nodes[c].hidden && nodes[c].zOrder == z)
                        visit(c);
            }
            else
                foreach (c; ks)
                    if (!nodes[c].floating && !nodes[c].hidden && nodes[c].zOrder == z)
                        visit(c);
        }
        int nextAbove(int z)
        {
            int best = int.max;
            foreach (c; ks)
                if (!nodes[c].floating && !nodes[c].hidden && nodes[c].zOrder > z && nodes[c].zOrder < best)
                    best = nodes[c].zOrder;
            return best;
        }
        int nextBelow(int z)
        {
            int best = int.min;
            foreach (c; ks)
                if (!nodes[c].floating && !nodes[c].hidden && nodes[c].zOrder < z && nodes[c].zOrder > best)
                    best = nodes[c].zOrder;
            return best;
        }
        if (reverse)
        {
            foreach_reverse (c; ks)
                if (nodes[c].floating && !nodes[c].hidden && !nodes[c].overlay)
                    visit(c);
            if (lo != int.max)
                for (int z = hi; ; z = nextBelow(z))
                {
                    level(z);
                    if (z == lo)
                        break;
                }
        }
        else
        {
            if (lo != int.max)
                for (int z = lo; ; z = nextAbove(z))
                {
                    level(z);
                    if (z == hi)
                        break;
                }
            foreach (c; ks)
                if (nodes[c].floating && !nodes[c].hidden && !nodes[c].overlay)
                    visit(c);
        }
    }

    private void paintNode(uint n, ref DrawList list, int now) @safe pure nothrow @nogc
    {
        ref const r = nodes[n];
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
        const savedClip = clipNow;
        if (clips)
        {
            list.ops ~= DrawOp(OpKind.clipPush, Slot.none, r.x, r.y, r.w, r.h, node: n);
            clipNow = intersect(clipNow, rect);
        }
        // Q9:hide, Q9:z, Q9:overlay: in flow by z, then floating; overlays later
        zOrdered(n, (uint c) { paintNode(c, list, now); }, false);
        if (clips)
            list.ops ~= DrawOp(OpKind.clipPop, node: n);
        clipNow = savedClip;
        if (r.kind == Kind.scrollView || r.kind == Kind.virtualList) // HYBRID: the bar
        {
            const content = r.contentH > r.h ? r.contentH : r.h;
            const thumbH = content ? cast(int) (cast(long) r.h * r.h / content) : r.h;
            list.rect(Rect(r.x + r.w - 1, r.y + (content ? cast(int) (cast(long) r.scrollY * r.h / content) : 0), 1,
                thumbH > 0 ? thumbH : 1), Slot.thumb, n);
        }
        if (r.animKey) // Q9:anim: FLIP from the retained rect; exit snapshot
        {
            const at = anim.painted(r.animKey, r.animExit, rect, n, list, opStart, now, texts, clipNow);
            ref w = nodes[n];
            w.presented = at != rect; // Round 1: input hits what is painted (AUT7)
            w.presX = at.x;
            w.presY = at.y;
            w.presW = at.w;
            w.presH = at.h;
        }
    }

    // ── hit testing, focus, routing ─────────────────────────────────────────

    /// The deepest node under `(px, py)` (later siblings and floating ones on
    /// top), honouring clips. Round 1: an element in a FLIP is hit where it
    /// is painted this frame (the presented rect; its subtree moves with it).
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
        ref const r = nodes[n];
        const rect = r.presented ? Rect(r.presX, r.presY, r.presW, r.presH) : Rect(r.x, r.y, r.w, r.h);
        const dx = r.presented ? r.presX - r.x : 0, dy = r.presented ? r.presY - r.y : 0;
        const inside = rect.contains(px, py);
        const clips = r.clipX || r.clipY || r.kind == Kind.scrollView || r.kind == Kind.virtualList;
        if (!inside && clips)
            return none;
        uint found = none;
        zOrdered(n, (uint c) {
            if (found == none)
                found = hitFrom(c, px - dx, py - dy);
        }, true);
        if (found != none)
            return found;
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
        ref const r = nodes[n];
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
        // Round 1: what is hidden or disabled this frame receives nothing (focus may point at it)
        if (!target.isSet || !nodes[target.index].msg.isSet || !shown(target) || nodes[target.index].env.disabled)
            return;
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
        for (uint mi = m.map; mi != none; mi = maps[mi].parent) // Round 1: the chain the message was created under
        {
            const mr = maps[mi];
            assert(mr.from == key, "a message reached a mapMsg of another type");
            (() @trusted => mr.apply(&a[0], &b[0]))();
            a = b;
            key = mr.to;
        }
        assert(key == typeKey!Msg, "the message is not the app's Msg");
        deliver((() @trusted => *cast(Msg*) &a[0])());
    }

    /// Round 1: whether memo site `n` could be reused (its recorded inputs unchanged).
    bool memoReusable(Node n) const @safe pure nothrow @nogc
    {
        foreach (ref m; memos[])
            if (m.node == n.index)
            {
                if (m.surface != surface || m.theme !is theme)
                    return false;
                foreach (ref d; memoDeps[m.depsFrom .. m.depsTo])
                    if (hashOf(store.get(d.id)) != d.hash)
                        return false;
                return true;
            }
        return false;
    }

    /// Round 1: measure/arrange agreement over the laid-out frame (tests):
    /// every shown `fit`-height child of a core flow box has the height
    /// `heightFor` gives at its arranged width, and every `fit`-height flow
    /// box's content fills its inner height exactly.
    string[] agreementViolations() @safe
    {
        import std.format : format;
        string[] bad;
        foreach (i; 0 .. cast(uint) nodes.length)
        {
            const r = nodes[i];
            if (!shown(Node(i)) || r.floating || r.parent == none)
                continue;
            const p = nodes[r.parent];
            const flowParent = p.kind == Kind.box && !(p.ext != none && exts[p.ext].custom.active)
                && (p.dir == Dir.row || p.dir == Dir.column || p.dir == Dir.stack);
            if (flowParent && r.hMode == SizeMode.fit && r.kind != Kind.virtualList)
            {
                const want = heightFor(i, r.w);
                if (want != r.h)
                    bad ~= format("node %s (%s): heightFor(%s) = %s, arranged h = %s", i, r.kind, r.w, want, r.h);
            }
            const flow = r.kind == Kind.box && !(r.ext != none && exts[r.ext].custom.active)
                && (r.dir == Dir.row || r.dir == Dir.column || r.dir == Dir.stack);
            // (a custom parent may give it any height: a grid stretches items to their row; Round 2: a min-/max-
            // height or an aspect ratio may make it taller or shorter than its content)
            const clamped = r.css != none && (cssTab[r.css].minH.mode != SizeMode.fit || cssTab[r.css].maxH.mode != SizeMode.fit
                || cssTab[r.css].aspect.active || cssTab[r.css].hKey || cssTab[r.css].minHKey || cssTab[r.css].maxHKey)
                || r.env.vertical || p.env.vertical; // (Round 2: a core flow box does not transpose: vertical content is measured logically)
            if (flow && flowParent && r.hMode == SizeMode.fit && !r.clipY && !clamped)
            {
                int ext, flowN;
                foreach (c; kids[r.kidStart .. r.kidStart + r.childCount])
                {
                    if (nodes[c].floating)
                        continue;
                    flowN++;
                    const iw = r.w - r.pad.l - r.pad.r - 2 * r.border;
                    const hh = nodes[c].h + marginV(c, iw);
                    if (r.dir == Dir.column)
                        ext += hh;
                    else if (hh > ext)
                        ext = hh;
                }
                if (r.dir == Dir.column && flowN > 1)
                    ext += r.gap * (flowN - 1);
                const inner = r.h - r.pad.t - r.pad.b - 2 * r.border;
                if (ext != inner)
                    bad ~= format("node %s (box %s): content %s, inner height %s", i, r.dir, ext, inner);
            }
        }
        return bad;
    }

    /// Round 1: what this `Ui` holds on to (capacity of its tables, store,
    /// caches and scratch), in bytes: the bench's peak-memory column.
    size_t retainedBytes() const @safe pure nothrow @nogc
        => nodes.capacityBytes + exts.capacityBytes + msgs.capacityBytes + arena.capacityBytes + pending.capacityBytes
            + kids.capacityBytes + childScratch.capacityBytes + overlayQueue.capacityBytes + writes.capacityBytes
            + idMap.capacityBytes + lensTab.capacityBytes + parts.capacityBytes + groupVals.capacityBytes
            + pubs.capacityBytes + pubArena.capacityBytes + qmap.capacityBytes + subPub.capacityBytes
            + basisUndo.capacityBytes + pubUndo.capacityBytes + maps.capacityBytes + memoDeps.capacityBytes
            + memos.capacityBytes + scratchStack.bytes + frameStore.bytes + store.bytes + anim.bytes + texts.heldBytes;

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

/// Round 1: an int clamped into a `ushort` (lengths into padding and gaps).
ushort sat16(long v) @safe pure nothrow @nogc => cast(ushort) (v < 0 ? 0 : v > ushort.max ? ushort.max : v);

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

/// Round 3: whether `Lay`'s CSS fields (`margin` … `contentBox`, contiguous) are all zero bytes: then it has none
/// (every one of them defaults to zero). A nonzero byte (a set field, or padding a literal left) falls
/// through to the field-by-field test, so the answer never differs from it.
private bool cssFieldsZero(in Lay l) @trusted pure nothrow @nogc
{
    enum from = Lay.margin.offsetof, to = Lay.contentBox.offsetof + bool.sizeof;
    static assert(Lay.init.margin == Margin.init && Lay.init.contentBox == false);
    const p = cast(const(ubyte)*) &l;
    ulong acc;
    size_t i = from;
    for (; i + 8 <= to; i += 8)
        acc |= *cast(const(ulong)*) (p + i);
    for (; i < to; i++)
        acc |= p[i];
    return acc == 0;
}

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
    // Round 2: CSS box properties, out of line (checked field by field: most boxes have none).
    // Round 3: first as one block: the CSS fields are contiguous in `Lay` and all zero by default
    if (!cssFieldsZero(layout) && (layout.borderBox || layout.margin.any || layout.minW.mode || layout.maxW.mode || layout.minH.mode || layout.maxH.mode
        || layout.aspect.active || layout.inset.set || layout.absolute || layout.border != Pad.init || layout.gutter != Pad.init
        || layout.padPctMask || layout.wKey || layout.hKey || layout.staticPos || layout.jSelf || layout.aSelf || layout.jSafe || layout.aSafe
        || layout.contentBox || layout.minWKey || layout.maxWKey || layout.minHKey || layout.maxHKey))
    {
        const cb = CssBox(margin: layout.margin, minW: layout.minW, maxW: layout.maxW, minH: layout.minH, maxH: layout.maxH,
            aspect: layout.aspect, inset: layout.inset, border: layout.border, wKey: layout.wKey, hKey: layout.hKey,
            gutter: layout.gutter, staticPos: layout.staticPos, jSelf: layout.jSelf, aSelf: layout.aSelf, jSafe: layout.jSafe, aSafe: layout.aSafe,
            padPct: layout.padPct, padPctMask: layout.padPctMask, padBase: layout.pad, absolute: layout.absolute,
            borderBox: layout.borderBox, contentBox: layout.contentBox, minWKey: layout.minWKey, maxWKey: layout.maxWKey,
            minHKey: layout.minHKey, maxHKey: layout.maxHKey,
            wBase: layout.w.mode == SizeMode.fixed && !layout.w.len.isSet ? layout.w.value : -1,
            hBase: layout.h.mode == SizeMode.fixed && !layout.h.len.isSet ? layout.h.value : -1);
        {
            r.css = ui.addCss(cb);
            r.floating = r.floating || cb.absolute;
        }
    }
    if (layout.gapL.isSet || layout.padX.isSet || layout.padY.isSet || layout.w.len.isSet || layout.h.len.isSet
        || layout.padTop.isSet || layout.padBottom.isSet || layout.padLeft.isSet || layout.padRight.isSet) // Q2:len (Round 2: height, sides)
        r.lens = ui.addLens(LenRec(w: layout.w.len, gap: layout.gapL, padX: layout.padX, padY: layout.padY,
            h: layout.h.len, padT: layout.padTop, padB: layout.padBottom, padL: layout.padLeft, padR: layout.padRight));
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
Node box(ref Ui ui, NamedOnly _ = NamedOnly.init, in Lay layout = Lay.init, Slot bg = Slot.none,
    ubyte border = 0, Scroll scroll = Scroll.init, Floating floating = Floating.init,
    Sem sem = Sem.init, scope const(char)[] label = null, MsgRef onPress = MsgRef.init,
    CustomLayout custom = CustomLayout.init, LayoutData data = LayoutData.init, ItemRef item = ItemRef.init,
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
    if (custom.active || item.isSet)
    {
        ExtRec e;
        e.custom = custom;
        e.item = item; // Round 2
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
    static assert(__traits(isPOD, M) && ownable!M, "a message is plain data the frame owns: it is copied, with its arrays");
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

/// Lifts every message its child sends with `fn`. Round 1: a scope, not a
/// node: the messages created inside carry the mapping chain, and the
/// children are its caller's children (a layout sees them directly).
Node mapMsg(alias fn)(ref Ui ui, scope ChildFn[] children...)
{
    alias From = Parameters!fn[0];
    alias To = ReturnType!fn;
    assert(typeKey!To == ui.msgKey, "mapMsg lifts into another type than its scope expects");
    const savedKey = ui.msgKey;
    const savedMap = ui.currentMap;
    ui.currentMap = ui.addMap(MapRec(typeKey!From, typeKey!To, &applyErased!fn, savedMap));
    ui.msgKey = typeKey!From;
    const r = ui.spliceChildren(children);
    ui.msgKey = savedKey;
    ui.currentMap = savedMap;
    return r;
}

private void applyErased(alias fn)(scope const(void)* from, scope void* to) @system
{
    alias Src = const Parameters!fn[0];
    alias Dst = ReturnType!fn;
    emplace(cast(Dst*) to, fn(*cast(Src*) from));
}

/**
A memo site: `fn(ui, args)` evaluated in the caller's slot (Round 1: no
wrapper node), recorded with its key — `fn`, `args`, the env, the surface
and the theme — and every element-store state `fn` read (`peekState`), so a
host splicing last frame's subtree can check `memoReusable` first.
*/
Node memo(alias fn, Args...)(ref Ui ui, auto ref const Args args)
{
    static assert(functionAttributes!fn & FunctionAttribute.pure_, "a memoised composite must be `pure`");
    ulong key = mix(hashOf(ui.currentEnv), cast(ulong) &fn);
    static foreach (i; 0 .. Args.length)
        key = mix(key, hashOf(args[i]));
    const depsAt = cast(uint) ui.memoDeps.length;
    ui.memoActive++;
    const n = ui.evalChild(ui.nextPos, () => fn(ui, args));
    ui.memoActive--;
    ui.addMemo(MemoRec(n.index, key, depsAt, cast(uint) ui.memoDeps.length, ui.surface, ui.theme));
    return n;
}

/// Round 1: children spliced into the caller's slot, in order (a component
/// returning several siblings: label and value, header and body). Each
/// keeps an identity under the slot (keyed by its index), and tree order —
/// so Tab and the semantics tree — is argument order.
Node fragment(ref Ui ui, NamedOnly _children = NamedOnly.init, scope ChildFn[] children...) @safe pure nothrow @nogc
{
    const pos = ui.nextPos;
    const keyed = ui.nextKeyed;
    const key = ui.nextKey;
    foreach (i, child; children)
    {
        ui.nextKeyed = true;
        ui.nextKey = keyed ? mix(key, i + 1) : i;
        cast(void) ui.evalChild(pos, child);
    }
    ui.nextKeyed = false;
    return Node.none;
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

/// Round 2: a CSS record seen in a vertical writing mode's logical axes (inline = vertical; `vrl`: the block
/// start is the right side).
CssBox transposed(in CssBox b, bool vrl = false) @safe pure nothrow @nogc
{
    CssBox t = b;
    t.margin = transposed(b.margin, vrl);
    t.minW = b.minH;
    t.maxW = b.maxH;
    t.minH = b.minW;
    t.maxH = b.maxW;
    t.aspect = Ratio(b.aspect.h, b.aspect.w);
    t.wKey = b.hKey;
    t.hKey = b.wKey;
    t.minWKey = b.minHKey;
    t.maxWKey = b.maxHKey;
    t.minHKey = b.minWKey;
    t.maxHKey = b.maxWKey;
    t.jSelf = b.aSelf;
    t.aSelf = b.jSelf;
    t.jSafe = b.aSafe;
    t.aSafe = b.jSafe;
    t.border = vrl ? Pad(b.border.t, b.border.r, b.border.b, b.border.l) : Pad(b.border.t, b.border.l, b.border.b, b.border.r);
    t.gutter = vrl ? Pad(b.gutter.t, b.gutter.r, b.gutter.b, b.gutter.l) : Pad(b.gutter.t, b.gutter.l, b.gutter.b, b.gutter.r);
    t.inset = vrl ? Inset(b.inset.t, b.inset.r, b.inset.b, b.inset.l, cast(ubyte) transposed(Margin(0, 0, 0, 0, b.inset.set), true).autos,
        cast(ubyte) transposed(Margin(0, 0, 0, 0, b.inset.pcts), true).autos)
        : Inset(b.inset.t, b.inset.l, b.inset.b, b.inset.r, cast(ubyte) transposed(Margin(0, 0, 0, 0, b.inset.set)).autos,
        cast(ubyte) transposed(Margin(0, 0, 0, 0, b.inset.pcts)).autos);
    return t;
}

/// ditto, margins: inline start/end = top/bottom, block start/end = left/right.
Margin transposed(in Margin m, bool vrl = false) @safe pure nothrow @nogc
{
    static ubyte bits(ubyte v) => cast(ubyte) ((v & Margin.L ? Margin.T : 0) | (v & Margin.T ? Margin.L : 0)
        | (v & Margin.R ? Margin.B : 0) | (v & Margin.B ? Margin.R : 0));
    // vertical-rl: block start (logical top) is the right side
    static ubyte bitsRl(ubyte v) => cast(ubyte) ((v & Margin.L ? Margin.B : 0) | (v & Margin.T ? Margin.L : 0)
        | (v & Margin.R ? Margin.T : 0) | (v & Margin.B ? Margin.R : 0));
    return vrl ? Margin(m.t, m.r, m.b, m.l, bitsRl(m.autos), bitsRl(m.pcts)) : Margin(m.t, m.l, m.b, m.r, bits(m.autos), bits(m.pcts));
}
