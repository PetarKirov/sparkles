/**
The widget level (WGT) of $(MREF sparkles,ui): a $(LREF Widget) is currently a
tagged record in a flat arena, each container referencing its children by an
explicit index list — not a class hierarchy. `WGT3` / `UI-O2` replace the record
with the required closed sum. The whole tree is one relocatable buffer
($(LREF WidgetTree)), cheap to diff and (later) `SharedBuffer`-back for `@nogc`.

A widget names a semantic $(REF Slot, sparkles,ui,style), $(B never) a concrete
color, keeping presentation out of the tree (the palette resolves slots during
$(MREF sparkles,ui,display_list) construction). Build a tree with $(LREF Builder)
— add each child (getting its index back), then a container over the child-index
list. An explicit list (rather than a contiguous `[first, count)` range) lets a
container's siblings be containers in their own right, whose descendants
interleave in the arena.
*/
module sparkles.ui.widget;

import sparkles.base.term_color : RgbColor;
import sparkles.base.text.wrap : WhitespaceMode;
import sparkles.ui.canvas : FillAxis, LineStyle, RuleEdge;
public import sparkles.base.geometry : Align;
import sparkles.ui.geometry : Insets, Point, Size, SizeSpec;
import sparkles.ui.style : Decoration, Slot, StateSet, TextStyle;
import sparkles.ui.wrap : TextWrap;
import sparkles.ui.effect : EffectId;
import sparkles.ui.image : ImageFit, ImageHandle;
import sparkles.ui.overlay.arena : OverlaySpec;

@safe:

/// Tri-state visibility (`LAY11`), so chrome can toggle without a layout jump.
enum Visibility : ubyte
{
    visible,   /// laid out and painted (the default)
    hidden,    /// laid out (occupies space) but not painted — CSS `visibility:hidden`
    collapsed, /// removed from flow entirely — CSS `display:none`
}

/// The kind of a $(LREF Widget) node.
enum WidgetKind : ubyte
{
    box,    /// a leaf rectangle (optionally with a slot background)
    text,   /// a text run
    rich,   /// a text run of styled spans (`spans` payload; `WGT6`)
    glyph,  /// a single glyph
    image,  /// raster content addressed by handle (`IMG2`)
    line,   /// a stroked line (connector / underline)
    scrollbar, /// a semantic scrollbar leaf (content units + expansion)
    fillSpan,  /// a fill of part of its box, between two fractions (`GLY8`)
    row,    /// horizontal container (children left→right, `gap` between)
    column, /// vertical container (children top→bottom, `gap` between)
    stack,  /// overlay container (children share the origin; z = order)
    panel,  /// a `box` container with padding + a slot background/border
    /// An overlay (`POP6`): a `panel` that layout takes out of its parent's
    /// flow and places against the parent's rect, painted and hit above
    /// everything in its band (`Widget.overlay`; `sparkles.ui.overlay.arena`).
    /// As a tree's root it is just a surface: there is nothing to float out of.
    popup,
}

/// One styled span of a $(D WidgetKind.rich) run (`WGT6`) — defined in
/// $(MREF sparkles,ui,wrap) beside its line breaker, re-exported here.
public import sparkles.ui.wrap : TextSpan;

/// A caret in a node's text: at byte `at` of span `span`, on the side of the
/// cluster `before` it or after, where a soft wrap or a change of direction
/// parts the two.
struct TextCaret
{
    int span = -1; ///
    size_t at;     ///
    bool before;   ///
}

/**
One node in the widget arena. All fields default, so DIP1030 named-argument
construction reads declaratively:
---
Widget(kind: WidgetKind.text, text: "title: string", slot: Slot.code)
---
Containers (`row`/`column`/`stack`/`panel`/`popup`) address their children
through the `children` index list; leaves leave it empty.
*/
struct Widget
{
    WidgetKind kind;
    Slot slot = Slot.inherit; /// semantic role (color comes from the palette)
    /// The interaction states this node is in (`TOK4`): the view sets them
    /// from its machines (hovered, pressed, focused, …) and slot resolution
    /// applies the theme's per-state overlays. Empty is `rest`.
    StateSet states;

    SizeSpec width = SizeSpec.fit_;  /// horizontal sizing
    SizeSpec height = SizeSpec.fit_; /// vertical sizing
    Insets padding;                  /// inner padding (containers)
    int gap;                         /// inter-child gap (row/column)
    Align alignX;                /// children's horizontal alignment (`LAY8`)
    Align alignY;                /// children's vertical alignment (`LAY8`)
    Visibility visibility;           /// tri-state visibility (`LAY11`)

    const(char)[] text;      /// `text` payload (borrowed — must outlive the tree)
    TextSpan[] spans;        /// `rich` payload: styled spans of one run
    /// How the `text` run breaks into lines when its allocated width is
    /// narrower than its content (`none` keeps it a single line).
    TextWrap wrap;
    /// Whitespace realization for uncommitted rich paragraphs. Prose collapses
    /// by default; code preserves authored indentation and trailing spaces.
    /// Already-realized rich rows retain their committed projection.
    WhitespaceMode whitespace = WhitespaceMode.collapse;
    /// Wrapped continuation lines indent by this many cells (a leader's hang —
    /// list items align under their text, not under the bullet).
    int hangIndent;
    dchar glyph;             /// `glyph` payload

    /// `image` payload (`IMG2`): which registered image, how it fills its
    /// box, and the extent it was decoded at.
    ///
    /// $(B The pixel size is on the node, not looked up.) `layout` is a pure
    /// function of the tree and must stay one; a view that registered the
    /// image already knows its extent, and layout converts that to cells
    /// through the measurer's metrics. So the registry never enters the
    /// layout pass — only the backend that finally paints resolves the handle.
    /// The node's `text` is the image's alt text (`IMG4`).
    ImageHandle image;
    /// ditto
    Size imagePixels;
    /// ditto
    ImageFit imageFit = ImageFit.contain;
    LineStyle lineStyle;     /// `line` stroke style
    Point lineTo;            /// `line` end, relative to the node origin

    // `scrollbar` payload. Its axis is encoded by `barEdge`: left/right/
    // centerX are vertical, top/bottom/centerY horizontal.
    long barContent;
    long barViewport;
    long barOffset;
    RuleEdge barEdge = RuleEdge.right;
    ubyte barExpandPercent;
    bool barTrackLit;
    /// The bar owns its rule, so every target paints the track even when idle
    /// (`SCV11`) — a bar mounted on a panel border IS that border.
    bool barPaintsIdleTrack;
    /// The bar's characters; `dchar.init` takes the theme's (`GLY1`).
    dchar barTrackGlyph;
    dchar barThumbGlyph; /// ditto
    RgbColor barTrackFgOverride;
    bool hasBarTrackFgOverride;
    /// The view's fraction past `barOffset`, in 256ths (`LAY7`), and the
    /// bar's visibility, 0–100 (`SCV13`) — `Scrollbar.offsetFrac`/`fadePercent`.
    ubyte barOffsetFrac;
    /// ditto
    ubyte barFadePercent = 100;
    /// `fillSpan` payload: the filled part of the box, as fractions of its
    /// extent along `fillAxis`, `0 <= fillFrom <= fillTo <= 1` (`GLY8`). The
    /// colour is the slot's foreground.
    float fillFrom = 0;
    /// ditto
    float fillTo = 0;
    /// ditto
    FillAxis fillAxis;

    /// The effect applied to this node and its subtree (`EFX4`), or the null
    /// id for none.
    ///
    /// $(B The tree stores the id, never an implementation.) Four bytes, so
    /// the arena stays flat; what the id means is the registry's business and
    /// is resolved when the frame paints, not when it is built. At most one
    /// per node — nesting is how effects compose (`EFX2`), and a node that
    /// wants two wraps itself in a node that wants one.
    EffectId effect;

    Decoration decoration;   /// box chrome (border/radius/shadow/arrow) — slot-referencing
    /// A `popup`'s placement, band and state (`POP3`): where it goes against
    /// the node it is a child of, and what it paints over. Read only on a
    /// `popup` that is not the root.
    OverlaySpec overlay;
    TextStyle textStyle;     /// text chrome (font role/size, bold/italic/underline)

    uint[] children;         /// child node indices (empty for leaves)
    size_t hitId;            /// hover/hit id (0 = not hit-testable)
    /// Keyboard focus can rest here (`MDL4`): its `hitId` joins the focus
    /// order `focusTargets` derives, in tree order.
    bool focusable;
    /// The column, in cells from the node's left edge, of the text cursor this
    /// node shows (`EDR1` with the host cursor, ui-app `HST20`); `-1` for none.
    /// The host places its own cursor there once the tree is laid out.
    int caretColumn = -1;
    /// The text cursor of a node the host sets in its own faces (`STX26`),
    /// where a column of cells says nothing; no span for none.
    TextCaret caret;
    /// Source byte ranges shown selected there, under its text, which they
    /// never cut into other runs.
    const(size_t[2])[] marks;
    /// Element identity (`WGT5`; 0 = anonymous): the renderer's per-element
    /// state store is addressed by this key, so scroll offsets, focus and
    /// animation phase survive a rebuild. $(B Identity) decides "is this the
    /// same element" (state carries over); $(B equality) decides "may I skip
    /// repainting" — element state lives in the store, never in this value,
    /// which keeps backend-owned state out of structural equality. Totality and
    /// copy independence still require every payload to satisfy `PRN6`.
    size_t key;

    /// Scroll offset subtracted from every child's origin, in cells (`LAY7`).
    /// The *value* is written by the view; the scroll position it mirrors is
    /// interaction state and lives in a state machine, never in the arena.
    Point childOffset;
    /// The sub-cell part of the scroll offset, in fractions of a cell on each
    /// axis (`-1 < v < 1`; `LAY7`). Layout ignores it — children land on the
    /// whole cells `childOffset` gives them — and the display list paints the
    /// children that much further along, inside this node's clip, on a target
    /// that can place between cells (`subCellScroll`). A cell target shows
    /// the whole-cell position.
    float childOffsetFracX = 0;
    /// ditto
    float childOffsetFracY = 0;
    /// Emit this viewport's shift pair even at a fraction of 0, carrying
    /// `key`: a painter that tracks the scroll by that key then sets the
    /// fraction as it paints, and moving between cells needs no rebuild —
    /// a document's code blocks and tables (`LAY7`).
    bool shiftBracket;
    /// Clip painting of the subtree to this node's padded content box, per
    /// axis (`LAY7`) — the display list brackets the children in scissor ops
    /// and culls children that fall fully outside. A clipping container plus
    /// `childOffset` is a viewport.
    bool clipX;
    /// ditto
    bool clipY;
    /// This node's content scrolls sideways under a clip its $(I host)
    /// applies (`LAY16`): its rich rows keep their full width in the display
    /// list, past the node's frame, so whoever shows it can size a horizontal
    /// bar from them and scroll them into view — hue's document. Without it,
    /// or an ancestor that clips on x, a rich row is cut to its frame.
    bool scrollsX;

    bool paintBackground;    /// fill `slot`'s background (box/panel/popup)
    /// The background is a scrim at this opacity (`MDL9`): it dims what lies
    /// under it, glyphs included, on every target. 0 = not a scrim.
    ubyte scrimAlpha;

    /// The theme's syntax channel at node level (the widget twin of
    /// `TextSpan.fg`): $(B resolved) colors that bypass slot resolution, for
    /// document-derived chrome — heading bands, code panels, callout accents —
    /// whose colors come from the content's resolved theme, not the palette.
    /// Each is gated by its flag; `bgOverride` fills only with `paintBackground`.
    RgbColor fgOverride;
    /// ditto
    bool hasFgOverride;
    /// ditto
    RgbColor bgOverride;
    /// ditto
    bool hasBgOverride;
    /// ditto — recolors the `decoration` border
    RgbColor borderOverride;
    /// ditto
    bool hasBorderOverride;
    /// In a `column`, widen to the column's content width (cross-axis stretch —
    /// full-width section dividers); the child's descendants stay left-aligned.
    bool stretch;
}

/// A complete widget tree: the arena plus the index of the root node.
struct WidgetTree
{
    Widget[] nodes;
    uint root;

    /// The root node.
    const(Widget) rootNode() const scope pure nothrow @nogc => nodes[root];
}

/**
Accumulates $(LREF Widget)s into an arena. Add each child (keeping its index),
then a container over the child-index list:
---
auto b = Builder();
const sig  = b.add(Widget(kind: WidgetKind.text, text: "title: string", slot: Slot.code));
const docs = b.add(Widget(kind: WidgetKind.text, text: "The title.",     slot: Slot.docs));
const panel = b.container(WidgetKind.popup, [sig, docs],
    slot: Slot.surface, padding: Insets.all(1));
auto tree = b.finish(panel);
---
Uses a GC array in U1 (matching `gui_preview.d`'s `PreviewLine[]`); the node type
is chosen so a later `SharedBuffer!Widget` swap is non-breaking.
*/
struct Builder
{
    Widget[] nodes;

@safe:

    /// Appends `w`; returns its arena index.
    uint add(Widget w)
    {
        nodes ~= w;
        return cast(uint)(nodes.length - 1);
    }

    /// Appends a container over the child nodes named by `children`.
    uint container(WidgetKind kind, uint[] children,
        Slot slot = Slot.inherit, Insets padding = Insets.init, int gap = 0,
        bool paintBackground = false, Decoration decoration = Decoration.init)
    {
        return add(Widget(
            kind: kind,
            slot: slot,
            padding: padding,
            gap: gap,
            decoration: decoration,
            children: children,
            paintBackground: paintBackground,
        ));
    }

    /// Freezes the arena into a tree rooted at `root`.
    WidgetTree finish(uint root)
        => WidgetTree(nodes, root);

    /**
    Empties the arena while $(B keeping its storage), so a builder held across
    frames asks the GC for nothing in the steady state.

    A view that rebuilds every frame otherwise pays for its whole arena every
    frame: hue's DSV grid builds 3307 nodes for one 48-row window, and a
    `Widget` is 256 bytes, so a fresh `Builder` per frame is ~850 KB of
    garbage per scroll notch — enough, on its own, to run a collection every
    few frames and put a multi-millisecond pause inside a 4 ms budget.

    $(B The previously finished tree is invalidated.) Its `nodes` alias this
    arena, and the next `add` overwrites them, so reset only once the last
    reader of the outgoing tree is done — a rebuild's first act, never its
    last.
    */
    void reset()
    {
        nodes.length = 0;
        () @trusted { nodes.assumeSafeAppend(); }();
    }

    /// Sizes the arena for `n` nodes up front, so a build of known shape
    /// neither grows nor copies. Never shrinks.
    void reserve(size_t n)
    {
        if (n > nodes.capacity)
            nodes.reserve(n);
    }
}

@("ui.widget.builder.childList")
@safe unittest
{
    auto b = Builder();
    const sig = b.add(Widget(kind: WidgetKind.text, text: "title: string", slot: Slot.code));
    const docs = b.add(Widget(kind: WidgetKind.text, text: "The title.", slot: Slot.docs));
    const panel = b.container(WidgetKind.popup, [sig, docs],
        slot: Slot.surface, padding: Insets.all(1), paintBackground: true);
    auto tree = b.finish(panel);

    assert(tree.nodes.length == 3);
    assert(tree.root == panel);
    assert(tree.rootNode.kind == WidgetKind.popup);
    assert(tree.rootNode.children == [sig, docs]);
    assert(tree.nodes[sig].slot == Slot.code);
    assert(tree.nodes[docs].slot == Slot.docs);
    assert(tree.rootNode.paintBackground);
}
