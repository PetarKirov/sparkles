/**
Application-chrome widget views (`WGT9`/`WGT10`/`WGT17`/`WGT18`): the scroll
view, scrollbar, header/status bar and line-number gutter every hue backend
currently hand-rolls — expressed $(B once) as widget subtrees over the layout
engine's viewport primitive and the state level's machines.

Each function is a pure view: it appends a subtree to a
$(REF Builder, sparkles,ui,widget) and returns its root index. Behavior lives
in $(MREF sparkles,ui,state) (the scroll offset, the thumb formula); these own
only slots, glyphs and arrangement.
*/
module sparkles.ui.components.chrome;

import std.conv : text;

import sparkles.base.term_color : RgbColor;
import sparkles.ui.canvas : RuleEdge;
import sparkles.base.text.grapheme : visibleWidth;
import sparkles.ui.geometry : Insets, Point, SizeSpec;
import sparkles.ui.hit_ids : HitBlock;
import sparkles.ui.components.dock : DockDrag, dockHintRect;
import sparkles.ui.overlay.arena : OverlayBand, OverlaySpec;
import sparkles.ui.components.scroll_view : ScrollLayout, ScrollView;
import sparkles.ui.state : PressState, Axis, ScrollbarState, ScrollState,
    scrollbarThumb;
import sparkles.ui.style : InteractionState, Slot, StateSet, TextStyle;
/// The bar's charset is theme data (`GLY1`); unset glyphs take the theme's.
public import sparkles.ui.style : ScrollbarGlyphs;
import sparkles.ui.widget : Align, Builder, Visibility, Widget, WidgetKind;

@safe:

/**
A vertical scroll view (`WGT9`): a viewport of `height` rows that clips
`content` and shifts it by `scroll.offset` — the `LAY7` primitive with the
scroll state machine plugged in. `key` addresses the element's state across
rebuilds (`WGT5`); pass the view's stable identity when the offset must
survive a rebuild. `offsetFracY` is the fraction of a row past the offset a
pixel target paints the content at while it glides (`SCV14`, `LAY7`).
*/
/// The slots this component's views reference (design-system `TOK6`); bands, the focused band, accented text, rules, the bar's thumb, numbers.
/// The tests assert every tree it builds stays inside this set.
enum Slot[] chromeSlots = [Slot.chrome, Slot.chromeFocused, Slot.chromeAccent, Slot.border, Slot.thumb, Slot.gutter];

uint scrollView(ref Builder b, uint content, int height,
    in ScrollState scroll, size_t key = 0, float offsetFracY = 0)
{
    return b.add(Widget(
        kind: WidgetKind.column,
        children: [content],
        height: SizeSpec.fixed(height),
        clipY: true,
        childOffset: Point(0, cast(int) scroll.offset),
        childOffsetFracY: offsetFracY,
        key: key,
    ));
}


/**
The widget-level semantic scrollbar payload. Content stays in content units;
backends resolve the thumb in their own track units.

$(B Named arguments are forced) — see the
$(LINK2 ../../../../../docs/guidelines/idioms/forced-named-arguments/index.md,
idiom). Six of these fields are `bool` and five of them sit adjacent, so a
positional call could swap `trackLit` for `paintsIdleTrack` and compile
silently. Every call site already names its arguments; the sentinel makes that
convention enforced rather than observed, which is what keeps adding a field
here from being a hazard.

The idiom's four-byte cost is affordable precisely here and not on its
neighbours: this value is a stack temporary built per bar and immediately
consumed, whereas `Widget` is a flat-arena element measured in thousands per
frame and `DrawOp` sits exactly at its 64-byte budget.
*/
struct ScrollbarSpec
{
    private struct NamedOnly {}
    NamedOnly _ = NamedOnly.init;

    long content;
    long viewport;
    long offset;
    Axis axis = Axis.y; /// the axis the bar travels along: `y` is the usual right-edge bar
    ubyte expandPercent;
    int gutter = 1;
    /// The pointer is over the bar or holds it: the track is lit and the thumb
    /// takes the theme's hover colours (`SCV14`).
    bool trackLit;
    /// The pointer holds the thumb: its pressed colours.
    bool held;
    ScrollbarGlyphs glyphs;
    RuleEdge edge;
    bool hasEdge;
    size_t hitId;
    /**
    Element identity (`WGT5`), so a bar the caller placed can be found again.

    A bar in a reserved lane needs none — its rect is the frame's `vTrack`. One
    mounted on a border or dropped into a gizmo has no such lane, so it is
    named here and its painted rect recovered through
    $(REF rectOfKey, sparkles,ui,state) to route against (`SCV11`).
    */
    size_t key;
    /// The view's fraction past `offset`, `0 ≤ f < 1` (`LAY7`): the thumb
    /// slides with content a pixel target scrolls between cells.
    float offsetFrac = 0;
    /// How visible the bar is, 0–100: a touch target fades an idle bar out
    /// (`SCV13`).
    ubyte fadePercent = 100;
    /**
    Paint the track even when the bar is idle.

    The two canvases differ here for a reason, and the reason is placement. A
    bar in a reserved lane leaves this clear: the cell target fills its gutter
    column regardless, and the pixel target's rail appearing only under the
    pointer is the intended look (`SCB2`). A bar mounted on a panel border
    $(I is) that border, so it must survive the pointer leaving — set this and
    both targets paint the track always.
    */
    bool paintsIdleTrack;
    RgbColor trackFg;
    bool hasTrackFg;
    RgbColor thumbFg;
    bool hasThumbFg;
}

/// Emits one semantic scrollbar leaf, reserving `gutter` across its axis.
uint scrollbar(ref Builder b, in ScrollbarSpec spec, int track)
{
    const vertical = spec.axis == Axis.y;
    const edge = spec.hasEdge ? spec.edge
        : vertical ? RuleEdge.right : RuleEdge.bottom;
    const gutter = spec.gutter > 0 ? spec.gutter : 1;
    return b.add(Widget(
        kind: WidgetKind.scrollbar,
        slot: Slot.thumb,
        width: SizeSpec.fixed(vertical ? gutter : (track > 0 ? track : 0)),
        height: SizeSpec.fixed(vertical ? (track > 0 ? track : 0) : gutter),
        barContent: spec.content,
        barViewport: spec.viewport,
        barOffset: spec.offset,
        barEdge: edge,
        barExpandPercent: spec.expandPercent,
        barTrackLit: spec.trackLit,
        states: spec.held ? StateSet.of(InteractionState.pressed)
            : spec.trackLit ? StateSet.of(InteractionState.hover) : StateSet.init,
        barPaintsIdleTrack: spec.paintsIdleTrack,
        barTrackGlyph: spec.glyphs.track,
        barThumbGlyph: spec.glyphs.thumb,
        barTrackFgOverride: spec.trackFg,
        hasBarTrackFgOverride: spec.hasTrackFg,
        fgOverride: spec.thumbFg,
        hasFgOverride: spec.hasThumbFg,
        hitId: spec.hitId,
        key: spec.key,
        barOffsetFrac: fracByte(spec.offsetFrac),
        barFadePercent: spec.fadePercent,
    ));
}

/// A fraction `0 ≤ f < 1` in 256ths, as `Scrollbar.offsetFrac` carries it.
ubyte fracByte(float f) pure nothrow @nogc
    => f <= 0 ? 0 : (f >= 255.0f / 256 ? 255 : cast(ubyte)(f * 256));

/**
A vertical scrollbar (`WGT10`): a one-column track of `track` rows whose thumb
comes from the $(B one) thumb formula ($(REF scrollbarThumb, sparkles,ui,state))
— every backend renders this; none re-derives the geometry.
*/
uint scrollbar(ref Builder b, long content, long viewport, long offset,
    int track, in ScrollbarGlyphs glyphs = ScrollbarGlyphs.init)
{
    return scrollbar(b, ScrollbarSpec(
        content: content,
        viewport: viewport,
        offset: offset,
        axis: Axis.y,
        glyphs: glyphs,
    ), track);
}

/// ditto — driven by the whole machine (`STM9`/`IXB1`): the state carries
/// the offset and the axis picks the container (a column for a vertical
/// bar, a row for a horizontal one; the theme picks each axis' glyphs).
uint scrollbar(ref Builder b, in ScrollbarState sb, long content,
    long viewport, int track, in ScrollbarGlyphs glyphs = ScrollbarGlyphs.init,
    ubyte expandPercent = 0, int gutter = 1, bool trackLit = false,
    size_t hitId = 0)
{
    return scrollbar(b, ScrollbarSpec(
        content: content,
        viewport: viewport,
        offset: sb.offset,
        axis: sb.axis,
        expandPercent: expandPercent,
        gutter: gutter,
        trackLit: trackLit,
        glyphs: glyphs,
        hitId: hitId,
    ), track);
}

/**
One axis' bar presentation for a frame (`SCV4`): where the pane is actually
scrolled to, how far its hover-expand easing has run, whether the track is lit,
and the charset to paint it with.

The offset is passed rather than read off the machine because the machine's
copy is a $(I mirror): a pane whose authority is its own `top` syncs the bar in
its pointer step, so between a wheel notch and the next pointer event
`ScrollbarState.offset` legitimately lags. Building this value from
$(LREF vBar)/$(LREF hBar) keeps the "lit" rule — hovered $(B or) dragging —
written once instead of at every bar.
*/
struct ScrollbarView
{
    long offset;
    ubyte expandPercent;
    bool lit;
    ScrollbarGlyphs glyphs;
    size_t hitId;
    /// The thumb is held: it takes the pressed colours (`SCV14`).
    bool held;
    /// The fraction past `offset` a pixel target slides the thumb by (`SCV13`).
    float offsetFrac = 0;
}

/// The vertical bar's presentation, read off the machine that animates it:
/// lit under the pointer or held, pressed while held, and the fraction the
/// view glides between rows (`SCV14`) when `offset` is where it is.
ScrollbarView vBar(in ScrollView sv, long offset,
    ScrollbarGlyphs glyphs = ScrollbarGlyphs.init, size_t hitId = 0)
    pure nothrow @nogc
    => ScrollbarView(offset, sv.vAnim.percentByte,
        sv.v.hovered || sv.v.dragging, glyphs, hitId, sv.v.dragging,
        offset == sv.v.offset ? sv.fracV : 0);

/// ditto, for the horizontal bar.
ScrollbarView hBar(in ScrollView sv, long offset,
    ScrollbarGlyphs glyphs = ScrollbarGlyphs.init, size_t hitId = 0)
    pure nothrow @nogc
    => ScrollbarView(offset, sv.hAnim.percentByte,
        sv.h.hovered || sv.h.dragging, glyphs, hitId, sv.h.dragging,
        offset == sv.h.offset ? sv.fracH : 0);

/**
The scroll-frame composition (`SCV10`): `content` clipped to the frame's
content box, with the machine-driven bars in the gutters `scrollLayout` already
reserved.

$(B This is the one place the composition is written.) Every pane that
scrolls had assembled it by hand — a fixed-size `clipX`/`clipY` box, a bar
sibling per live axis, the expand percent cast out of the easing, the lit flag
recomputed from hover-or-drag — once per pane, per axis, and the copies had
drifted: some passed no `expandPercent` and never animated, some set no
`trackLit` and never lit. Geometry comes from the $(I same) `ScrollLayout` the
pointer routing consumes, so paint and hit cannot disagree (`SCV7`).

A gutter of zero width is an axis this frame does not paint, and the box
degrades to the bare content — an embedded listing keeps its plain column.

$(B `contentOffset` is `LAY7`'s child offset, not a parameter producers read)
(`GUT1`). Pass `Point.init` when the caller already sliced its children to the
window, which is what a row-slicing tree view does.

$(B Pinned chrome must be a sibling, never a child) (`GUT10`): everything
inside the box scrolls with the content, so a line-number gutter placed within
it travels off the left edge. Compose it beside the box instead.

`contentFracY` is the fraction of a row past the offset a pixel target paints
the content at while it glides (`SCV14`, `LAY7`): `v.offsetFrac` for a view
whose bar and content move together. A caller that slices its rows paints one
more row while it is not 0, so the row it reveals below is there.
*/
uint scrollBox(ref Builder b, uint content, in ScrollLayout frame,
    in ScrollbarView v, in ScrollbarView h,
    Point contentOffset = Point.init, size_t key = 0, float contentFracY = 0)
{
    const box = b.add(Widget(
        kind: WidgetKind.column,
        children: [content],
        width: SizeSpec.fixed(frame.content.width),
        height: SizeSpec.fixed(frame.content.height),
        clipX: true,
        clipY: true,
        childOffset: contentOffset,
        childOffsetFracY: contentFracY,
    ));

    uint body_ = box;
    if (frame.hTrack.height > 0)
    {
        const bar = scrollbar(b, ScrollbarSpec(
            content: frame.hExtents.content,
            viewport: frame.hExtents.viewport,
            offset: h.offset,
            axis: Axis.x,
            expandPercent: h.expandPercent,
            gutter: frame.hTrack.height,
            trackLit: h.lit,
            held: h.held,
            offsetFrac: h.offsetFrac,
            glyphs: h.glyphs,
            hitId: h.hitId,
        ), frame.hExtents.track);
        body_ = b.add(Widget(
            kind: WidgetKind.column,
            children: [box, bar],
            width: SizeSpec.fixed(frame.content.width),
            height: SizeSpec.fixed(frame.vTrack.height),
        ));
    }

    if (frame.vTrack.width <= 0)
    {
        if (key != 0)
            b.nodes[body_].key = key;
        return body_;
    }

    const bar = scrollbar(b, ScrollbarSpec(
        content: frame.vExtents.content,
        viewport: frame.vExtents.viewport,
        offset: v.offset,
        axis: Axis.y,
        expandPercent: v.expandPercent,
        gutter: frame.vTrack.width,
        trackLit: v.lit,
        held: v.held,
        offsetFrac: v.offsetFrac,
        glyphs: v.glyphs,
        hitId: v.hitId,
    ), frame.vExtents.track);
    return b.add(Widget(
        kind: WidgetKind.row,
        children: [body_, bar],
        width: SizeSpec.fixed(frame.content.width + frame.vTrack.width),
        height: SizeSpec.fixed(frame.vTrack.height),
        key: key,
    ));
}

/**
A header / status bar (`WGT17`): a full-width band (the `chrome` slot) with
leading, center and trailing segment groups separated by `grow` spacers — the
spelling `LAY8` prescribes for distribution. Any of the groups may be empty.
*/
uint headerBar(ref Builder b, uint[] leading, uint[] center = null,
    uint[] trailing = null, bool focused = false)
{
    const s1 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    const s2 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    return b.add(Widget(
        kind: WidgetKind.row,
        children: leading ~ s1 ~ center ~ s2 ~ trailing,
        // A focused pane's bar renders on the accented band, so the pane
        // holding the input focus is visible at a glance — the palette's
        // `chrome` + `focused` (D46).
        slot: Slot.chrome,
        states: focused ? StateSet.of(InteractionState.focused) : StateSet.init,
        paintBackground: true,
        stretch: true, // span the parent column edge-to-edge
        padding: Insets.symmetric(0, 1),
        gap: 1,
    ));
}

/**
A line-number gutter (`WGT18`): `count` rows starting at `firstLine`,
right-aligned in a `width`-cell column via the container's own `LAY8`
alignment (no hand-padded strings).
*/
uint gutter(ref Builder b, long firstLine, int count, int width)
{
    auto rows = new uint[](count > 0 ? count : 0);
    foreach (i; 0 .. rows.length)
        rows[i] = b.add(Widget(
            kind: WidgetKind.text,
            text: text(firstLine + i),
            slot: Slot.gutter,
        ));
    return b.add(Widget(
        kind: WidgetKind.column,
        children: rows,
        width: SizeSpec.fixed(width),
        alignX: Align.end,
    ));
}

/**
A segmented action bar (`WGT15` in part, `IXB9`): equal-width tappable
segments across the parent's width, each addressed by a hit id.

The point is not that a bar is hard to draw — it is that a hand-rolled one
computes its geometry $(B twice), once to paint and once to hit-test, and the
two drift. Here the segments are laid out once and the hit rects come from
$(REF hoverTargets, sparkles,ui,state) over those same frames, so
painted-and-tappable cannot disagree:

$(LIST
    * $(B invisible but live) is unrepresentable — `Visibility.collapsed`
        removes a node from flow $(I and) from `hoverTargets`, so hiding the
        bar disarms it; the host cannot forget the second gate.
    * $(B overlapping owners) resolve deterministically — hit ids arbitrate
        topmost-wins, instead of two affordances both consuming one press
        because one block happened to run first.
    * $(B mis-centred labels) cannot occur — the layout engine centres via
        `LAY8` alignment over `visibleWidth`, so no host measures a UTF-8 label
        with `.length` and pushes it off-centre.
)

`hits` is the host's block (`INP27`); segment `i` gets `hits[i]`, so a host maps an
activation back with `hits.indexOf`. Pass the `press` state to render the
armed segment pressed. A `label` that is empty renders an empty segment,
which still takes its share of the width — a bar's segments stay aligned
across rebuilds even when one has nothing to say.
*/
uint actionBar(ref Builder b, scope const(string)[] labels, in HitBlock hits,
    in PressState press = PressState.init)
{
    auto segs = new uint[](labels.length);
    foreach (i, label; labels)
    {
        const id = hits[i];
        const caption = b.add(Widget(
            kind: WidgetKind.text,
            // `string`, not `const(char)[]`: this is built every frame by a
            // GUI host, and taking immutable labels keeps that path free of a
            // per-segment `idup`.
            text: label,
            slot: Slot.chrome, // pressed: the accent, on the focused band (D46)
            states: press.isArmed(id) ? StateSet.of(InteractionState.pressed) : StateSet.init,
        ));
        segs[i] = b.add(Widget(
            kind: WidgetKind.column,
            children: [caption],
            // Equal shares of the bar: every segment grows with weight 1, so
            // the split is the layout engine's, not `width / count` computed
            // by each caller.
            width: SizeSpec.grow(),
            // LAY8 centring — the reason a host never measures a label.
            alignX: Align.center,
            // The whole segment is the target, not just the glyphs: a fingertip
            // lands between labels as often as on one.
            hitId: id,
            slot: Slot.chrome,
            states: press.isArmed(id) ? StateSet.of(InteractionState.pressed) : StateSet.init,
            paintBackground: true,
        ));
    }
    return b.add(Widget(
        kind: WidgetKind.row,
        children: segs,
        slot: Slot.chrome,
        paintBackground: true,
        stretch: true,
        height: SizeSpec.fixed(1),
    ));
}

/**
A tab strip (`WGT23`): a row of labelled tabs, one $(B active), over shared
content that only the active tab supplies.

The same discipline as $(LREF actionBar) — segments laid out once, hit rects
from $(REF hoverTargets, sparkles,ui,state) over those very frames, so painted
and tappable cannot drift — plus the one thing a bar does not have: a
$(I selected) segment, which is a different state from an $(I armed) one. A
press arms, a release over the same tab activates (`STM10`), and the active
tab stays lit after the pointer leaves; conflating the two is why hand-rolled
strips flicker the wrong tab during a drag.

Tabs are as wide as what they say (`fitLabels`, the usual look — a file name
should not be padded to a fifth of the window); with `fitLabels: false` each
tab instead takes its label plus an equal share of the leftover width, the
$(LREF actionBar) behaviour, for callers that want a segmented control.
Either way the widths come from `visibleWidth`, so a UTF-8 label is measured in
cells and never by `.length`.

Consumers are deliberately unrelated: an application selecting one of several
documents, and a markdown renderer showing one of a code group's fences. That
is the test of whether this belongs in the toolkit at all.

`hits` is the host's block (`INP27`); tab `i` gets `hits[i]`, so an activation maps
back with `hits.indexOf`. Pass `ids` instead when the caller has its own
identity scheme — a source-anchored one, say — and the strip uses those
verbatim.
*/
/// Border caps for a strip embedded IN a border line (the markdown fence
/// header): `left` leads the strip, `separator` stands between tabs, and
/// `right` closes it into the continuing line — all in `Slot.border` — so
/// the tabs read as a boxed part of the border, not chrome floating on it:
/// `│ tab │ tab ├──`. The caller typically stacks a matching top-border
/// row (`╭──┬──╮`) above; $(LREF tabStripTopBorder) builds it from the
/// same widths.
struct TabCaps
{
    string left;
    string separator;
    string right;

    /// A resolved background for the strip's BOX-DRAWING cells (the walls
    /// and the matching top-border row), gated by `hasBandBg` — so the
    /// strip's line work sits on the same surface as the panel it borders
    /// while the tab captions keep their own fills. The markdown view pins
    /// its code panel's exact background here (the theme channel resolves
    /// outside the slot vocabulary, like a span's `fg`/`hasFg`).
    RgbColor bandBg;
    bool hasBandBg; /// ditto
}

/// A tab's states: `selected` when it is the one showing, `pressed` while the
/// pointer is down on it — both at once on a press of the active tab, where
/// `pressed` wins (`TOK5`).
private StateSet tabStates(bool active, bool armed)
{
    StateSet s;
    if (active)
        s = s.with_(InteractionState.selected);
    if (armed)
        s = s.with_(InteractionState.pressed);
    return s;
}

/// A border cap / top-border cell: `Slot.border` line work, over the caps'
/// band background when one is pinned.
private Widget bandedGlyph(string g, in TabCaps caps)
{
    Widget w = Widget(kind: WidgetKind.text, text: g, slot: Slot.border);
    if (caps.hasBandBg)
    {
        w.paintBackground = true;
        w.bgOverride = caps.bandBg;
        w.hasBgOverride = true;
    }
    return w;
}

/// The `╭──┬──╮` row that boxes a capped strip from above: corners at the
/// strip's edges, a `┬` over each separator — junctioning into the capped
/// row's `│`s below. Widths follow the strip's own tab sizing.
uint tabStripTopBorder(ref Builder b, scope const(string)[] labels,
    TabCaps caps = TabCaps.init)
{
    string line = "╭";
    foreach (i, label; labels)
    {
        foreach (_; 0 .. visibleWidth(label) + 2)
            line ~= "─";
        line ~= i + 1 < labels.length ? "┬" : "╮";
    }
    return b.add(bandedGlyph(line, caps));
}

uint tabStrip(ref Builder b, scope const(string)[] labels, size_t active,
    in HitBlock hits, in PressState press = PressState.init,
    bool fitLabels = true, scope const(size_t)[] ids = null,
    TabCaps caps = TabCaps.init)
{
    const capped = caps.left.length != 0;
    uint capGlyph(string g) => b.add(bandedGlyph(g, caps));

    auto segs = new uint[](0);
    segs.reserve(labels.length + 1);
    foreach (i, label; labels)
    {
        // Ids default to `hits[i]`, but a caller with its own identity
        // scheme supplies them: a markdown code group anchors each tab to
        // its fence's source offset, so two groups on one page cannot mint
        // the same id and a re-parse cannot renumber them.
        const id = i < ids.length ? ids[i] : hits[i];
        const isActive = i == active;
        const armed = press.isArmed(id);
        const caption = b.add(Widget(
            kind: WidgetKind.text,
            text: label,
            // Three distinct states, because they mean three things: this
            // one is showing (`selected`: the accent, bold), this one is
            // being pressed (`pressed`: the focused band), this one is idle —
            // the palette's `gutter` overrides (D46).
            slot: Slot.gutter,
            states: tabStates(isActive, armed),
        ));
        const body = b.add(Widget(
            kind: WidgetKind.column,
            children: [caption],
            // A tab is its label plus one cell of breathing room either
            // side; growing shares the leftover instead.
            width: fitLabels
                ? SizeSpec.fixed(cast(int) visibleWidth(label) + 2)
                : SizeSpec.grow(),
            alignX: Align.center,
            // The whole tab is the target, not just the glyphs.
            hitId: id,
            // A CAPPED strip is line-drawn: solid bands under hairline
            // walls read as floating blocks (the GUI especially), so only
            // the active tab keeps a fill inside its walls — the ACCENT
            // tint, distinct from the panel surface below it. The variant
            // picks the base slot (D46): a capped body is `chrome.accent`,
            // filled only when selected; an uncapped one is the `chrome`
            // band, whose `selected` override is the focused band.
            slot: capped ? Slot.chromeAccent : Slot.chrome,
            states: isActive ? StateSet.of(InteractionState.selected) : StateSet.init,
            paintBackground: !capped || isActive,
        ));
        if (caps.left.length)
        {
            // Capped: `│` walls between the tabs, the trailing cap
            // junctioning the strip into the continuing border line.
            if (i == 0)
                segs ~= capGlyph(caps.left);
            segs ~= body;
            segs ~= capGlyph(i + 1 < labels.length
                ? caps.separator : caps.right);
        }
        else
            segs ~= body;
    }
    // A filler tail so the strip's background spans the full width even when
    // the tabs do not — and so nothing beyond the last tab is hit-testable.
    // A CAPPED strip skips it: the surrounding border line is the filler.
    if (!caps.left.length)
        segs ~= b.add(Widget(
            kind: WidgetKind.column,
            width: SizeSpec.grow(),
            slot: Slot.chrome,
            paintBackground: true,
        ));
    return b.add(Widget(
        kind: WidgetKind.row,
        children: segs,
        slot: Slot.chrome,
        paintBackground: !caps.left.length,
        stretch: true,
        height: SizeSpec.fixed(1),
    ));
}

/**
The drag-to-redock preview (`DCK5`): a panel over exactly the region a
release would fill, on the `adorn` band (`LYR12`).

A view, not a painter, so every target shows the same promise from the same
`DockDrag` the drop will act on — a host that computed the region itself
could show one thing and do another, which is the whole failure this
container exists to prevent. It is an overlay covering
`dockHintRect`'s rect, so the toolkit places it: make it a child of the node
whose rect is the container's area, and layout puts it over the panes and
the paint puts it above them, with no arithmetic in the host. Never hit:
the drag owns the pointer. Emits nothing when there is nothing to promise,
so a caller may build it unconditionally.
*/
uint dockHint(ref Builder b, in DockDrag drag)
{
    if (!drag.willDock)
        return b.add(Widget(kind: WidgetKind.column,
            visibility: Visibility.collapsed));
    return b.add(Widget(
        kind: WidgetKind.popup,
        slot: Slot.chromeFocused,
        paintBackground: true,
        overlay: OverlaySpec(band: OverlayBand.adorn, cover: true, hasAnchor: true,
            anchor: dockHintRect(drag.targetRect, drag.zone)),
        hitId: 0,
    ));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

version (unittest)
{
    import sparkles.ui.canvas : OpKind;
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.layout : layout;
    import sparkles.ui.style : defaultTwoslashPalette;
    import sparkles.base.term_color : RgbColor;
}

@("ui.components.chrome.scrollbarRendersTheOneThumbFormula")
@safe unittest
{
    // 30 lines in a 10-line viewport on a 6-cell track: thumb extent 2.
    auto b = Builder();
    const bar = scrollbar(b, 30, 10, 10, 6);
    auto tree = b.finish(bar);
    {
        import sparkles.ui.tokens : firstUndeclaredSlot;
        assert(firstUndeclaredSlot(tree, chromeSlots) == Slot.inherit, "TOK6: an undeclared slot");
    }
    auto frames = layout(tree);
    assert(frames[bar].rect.width == 1 && frames[bar].rect.height == 6);

    auto ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    assert(ops.length == 1);
    assert(ops[0].kind == OpKind.scrollbar);
    assert(ops[0].barContent == 30 && ops[0].barViewport == 10);
    assert(ops[0].barOffset == 10 && ops[0].slot == Slot.thumb);
}

@("ui.components.chrome.actionBarHitsMatchPaint")
@safe unittest
{
    import sparkles.ui.state : hoverTargets, HoverState;
    import sparkles.input : PointerAction, PointerEvent;

    // Five segments across 30 cells, ids 100..104 — hue's toolbar shape.
    enum base = HitBlock(100, 5);
    auto b = Builder();
    const bar = actionBar(b, ["◀ thm", "thm ▶", "view", "tree", "ln №"], base);
    Widget colW = Widget(kind: WidgetKind.column, children: [bar],
        width: SizeSpec.fixed(30));
    const col = b.add(colW);
    auto tree = b.finish(col);
    {
        import sparkles.ui.tokens : firstUndeclaredSlot;
        assert(firstUndeclaredSlot(tree, chromeSlots) == Slot.inherit, "TOK6: an undeclared slot");
    }
    auto frames = layout(tree);

    // The hit rects come from the SAME frames the painter uses — this is the
    // invariant the hand-rolled bar could not state, having computed
    // `screenW / 5` independently at each end, ~1200 lines apart (IXR27).
    const targets = hoverTargets(tree, frames);
    HoverState h;
    foreach (i; 0 .. 5)
    {
        // A point inside segment i resolves to segment i's id.
        const x = cast(int)(i * 6 + 3);
        h.update(PointerEvent(action: PointerAction.move, pos: Point(x, 0)),
            targets);
        assert(h.hot == base[i], "segment hit mismatch");
    }

    // The segments TILE the bar: each starts where the previous ended, and
    // together they span it exactly — no gap a press falls into, no overlap
    // two segments both claim.
    const segs = tree.nodes[bar].children;
    assert(segs.length == 5);
    int edge = frames[bar].rect.x;
    foreach (s; segs)
    {
        assert(frames[s].rect.x == edge, "segments must be contiguous");
        edge += frames[s].rect.width;
    }
    assert(edge == frames[bar].rect.x + frames[bar].rect.width,
        "segments must span the bar exactly");

    // Centring is the engine's, over display COLUMNS. "◀ thm" is 7 bytes and
    // 5 columns; measuring it with `.length` (which is what the hand-rolled
    // bar did) makes the label ~40 % too wide and pushes it off-centre. Each
    // caption must sit within its own segment, and centred in it.
    foreach (i, s; segs)
    {
        const cap = frames[tree.nodes[s].children[0]].rect;
        const seg = frames[s].rect;
        assert(cap.x >= seg.x && cap.x + cap.width <= seg.x + seg.width,
            "a caption escaped its segment");
        // Centred: the slack is shared between the two sides, ±1 for an odd
        // remainder.
        const before = cap.x - seg.x;
        const after = (seg.x + seg.width) - (cap.x + cap.width);
        assert(before - after <= 1 && after - before <= 1,
            "caption is not centred in its segment");
    }
}

@("ui.components.chrome.actionBarCollapsedIsNotTappable")
@safe unittest
{
    import sparkles.ui.state : hoverTargets;

    // The defect this makes unrepresentable: hue's bar was painted under an
    // `!inputMode` gate while its tap handler had no such gate, so during a
    // '/' search the bar was invisible and still live. `hoverTargets` skips
    // any non-visible node, so one visibility assignment governs both — the
    // host cannot set the paint gate and forget the hit gate.
    //
    // (`hidden` behaves identically here; `collapsed` additionally drops the
    // bar from layout flow, which is what a host wants for a bar that yields
    // its row rather than one that merely goes quiet.)
    auto b = Builder();
    const bar = actionBar(b, ["a", "b"], HitBlock(7, 2));
    b.nodes[bar].visibility = Visibility.collapsed;
    Widget colW = Widget(kind: WidgetKind.column, children: [bar],
        width: SizeSpec.fixed(10));
    const col = b.add(colW);
    auto tree = b.finish(col);
    auto frames = layout(tree);

    assert(hoverTargets(tree, frames).length == 0,
        "a collapsed bar must not be hit-testable");
}

@("ui.components.chrome.actionBarArmedSegmentPaintsPressed")
@safe unittest
{
    // Arming is visible: the armed segment is `pressed`, which the palette
    // resolves to the focused band (D46), so a press has feedback without the
    // host tracking which one it pressed.
    auto b = Builder();
    const press = PressState.init.pressed(21);
    const bar = actionBar(b, ["x", "y", "z"], HitBlock(20, 3), press);
    auto tree = b.finish(bar);

    const segs = tree.nodes[bar].children;
    assert(tree.nodes[segs[0]].states.empty && tree.nodes[segs[2]].states.empty);
    assert(tree.nodes[segs[1]].states.has(InteractionState.pressed)); // id 21
    assert(seen(tree.nodes[segs[1]]).bg == seen(Widget(slot: Slot.chromeFocused)).bg);
    assert(seen(tree.nodes[segs[0]]).bg == seen(Widget(slot: Slot.chrome)).bg);
}

version (unittest)
{
    import sparkles.base.term_style : TextAttr;
    import sparkles.ui.style : Visual;
}

version (unittest)
{
    // What a node resolves to against the shipped palette — the test's view
    // of a state, now that states, not swapped slots, carry the meaning.
    private Visual seen(in Widget w)
    {
        import sparkles.ui.style : defaultTwoslashPalette, resolveVisual;

        const fg = RgbColor(200, 200, 200), bg = RgbColor(20, 20, 20);
        return resolveVisual(defaultTwoslashPalette(), w.slot, w.decoration,
            w.textStyle, fg, bg, w.states);
    }
}

@("ui.components.chrome.headerBarDistributesSegments")
@safe unittest
{
    // title …spacer… center …spacer… hint, in a 30-cell column.
    auto b = Builder();
    const title = b.add(Widget(kind: WidgetKind.text, text: "hue",
        slot: Slot.chromeAccent));
    const mid = b.add(Widget(kind: WidgetKind.text, text: "file.d"));
    const hint = b.add(Widget(kind: WidgetKind.text, text: "q quit"));
    const bar = headerBar(b, [title], [mid], [hint]);
    Widget colW = Widget(kind: WidgetKind.column, children: [bar],
        width: SizeSpec.fixed(30));
    const col = b.add(colW);
    auto frames = layout(b.finish(col));

    assert(frames[bar].rect.width == 30);            // stretch spans the column
    assert(frames[title].rect.x == 1);               // after the band padding
    assert(frames[hint].rect.right == 29);           // flush right, before padding
    // The center segment sits between the spacers, near the middle.
    const cx = frames[mid].rect.x + frames[mid].rect.width / 2;
    assert(cx >= 13 && cx <= 17);
}

@("ui.components.chrome.gutterRightAlignsNumbers")
@safe unittest
{
    auto b = Builder();
    const g = gutter(b, 98, 3, 4); // 98, 99, 100 in 4 cells
    auto tree = b.finish(g);
    auto frames = layout(tree);

    assert(frames[g].rect.width == 4);
    const rows = tree.nodes[g].children;
    assert(tree.nodes[rows[0]].text == "98" && frames[rows[0]].rect.x == 2);
    assert(tree.nodes[rows[2]].text == "100" && frames[rows[2]].rect.x == 1);
}

@("ui.components.chrome.scrollViewClipsAndKeys")
@safe unittest
{
    import sparkles.ui.state : ElementStore, elementKeys;

    auto b = Builder();
    uint[] rows;
    foreach (t; ["zero", "one", "two", "three"])
        rows ~= b.add(Widget(kind: WidgetKind.text, text: t));
    const content = b.container(WidgetKind.column, rows);
    const view = scrollView(b, content, 2, ScrollState(1), key: 42);
    auto tree = b.finish(view);

    auto frames = layout(tree);
    assert(frames[view].rect.height == 2);
    assert(frames[rows[0]].rect.y == -1); // scrolled above the viewport

    auto ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    // pushClip + the two visible rows + popClip.
    size_t textOps;
    foreach (op; ops)
        textOps += op.kind == OpKind.textRun;
    assert(textOps == 2);

    // The view's element identity is in the tree for the state store.
    assert(elementKeys(tree) == [42]);
}

@("ui.components.chrome.tabStripFitsLabelsAndHitsMatchPaint")
@safe unittest
{
    import sparkles.ui.state : hoverTargets, HoverState;
    import sparkles.input : PointerAction, PointerEvent;

    // Three tabs sized to their labels, the second one showing.
    enum base = HitBlock(200, 3);
    auto b = Builder();
    const strip = tabStrip(b, ["config.js", "config.ts", "π.md"], 1, base);
    const col = b.add(Widget(kind: WidgetKind.column, children: [strip],
        width: SizeSpec.fixed(40)));
    auto tree = b.finish(col);
    {
        import sparkles.ui.tokens : firstUndeclaredSlot;
        assert(firstUndeclaredSlot(tree, chromeSlots) == Slot.inherit, "TOK6: an undeclared slot");
    }
    auto frames = layout(tree);

    // Widths are label CELLS plus one either side — "π.md" is 4 cells, not
    // the 5 bytes a `.length` measurement would have produced.
    const tabs = tree.nodes[strip].children;
    assert(frames[tabs[0]].rect.width == 11);
    assert(frames[tabs[1]].rect.width == 11);
    assert(frames[tabs[2]].rect.width == 6);
    // The filler tail takes the remainder, so the strip spans the full width.
    assert(frames[tabs[3]].rect.width == 12);

    // Hits come from those same frames (the IXR27 invariant).
    const targets = hoverTargets(tree, frames);
    HoverState h;
    h.update(PointerEvent(action: PointerAction.move, pos: Point(5, 0)),
        targets);
    assert(h.hot == base[0]);
    h.update(PointerEvent(action: PointerAction.move, pos: Point(15, 0)),
        targets);
    assert(h.hot == base[1]);
    h.update(PointerEvent(action: PointerAction.move, pos: Point(24, 0)),
        targets);
    assert(h.hot == base[2]);
    // Past the last tab is filler: hit-testable by nothing.
    h.update(PointerEvent(action: PointerAction.move, pos: Point(35, 0)),
        targets);
    assert(h.hot == 0, "the tail is not a tab");
}

@("ui.components.chrome.tabStripDistinguishesActiveFromArmed")
@safe unittest
{
    // Active and armed are different states: the showing tab stays lit while
    // a DIFFERENT one is held down, which is what a strip that conflates
    // them gets wrong mid-press.
    auto b = Builder();
    const strip = tabStrip(b, ["one", "two"], 0, HitBlock(10, 2),
        PressState.init.pressed(11));
    auto tree = b.finish(strip);
    const tabs = tree.nodes[strip].children;
    const focusedBand = seen(Widget(slot: Slot.chromeFocused));
    assert(seen(tree.nodes[tabs[0]]).bg == focusedBand.bg, "active tab");
    const label0 = seen(tree.nodes[tree.nodes[tabs[0]].children[0]]);
    assert((label0.styleBits & TextAttr.bold.bits) != 0);
    assert(label0.fg == seen(Widget(slot: Slot.chromeAccent)).fg);
    assert(seen(tree.nodes[tabs[1]]).bg == seen(Widget(slot: Slot.chrome)).bg,
        "armed is not active");
    assert(seen(tree.nodes[tree.nodes[tabs[1]].children[0]]).fg == focusedBand.fg,
        "…but the armed label is lit");

    // `fitLabels: false` grows instead: every segment takes its label plus
    // the SAME share of the leftover, so the strip tiles exactly (the
    // actionBar behaviour — not equal widths, which unequal labels forbid).
    auto e = Builder();
    const seg = tabStrip(e, ["a", "bbbbb"], 0, HitBlock(10, 2), PressState.init,
        fitLabels: false);
    const col = e.add(Widget(kind: WidgetKind.column, children: [seg],
        width: SizeSpec.fixed(30)));
    auto etree = e.finish(col);
    auto eframes = layout(etree);
    const segs = etree.nodes[seg].children;
    const share0 = eframes[segs[0]].rect.width - 1; // minus "a"
    const share1 = eframes[segs[1]].rect.width - 5; // minus "bbbbb"
    assert(share0 == share1, "the leftover is shared equally");
    int total;
    foreach (sgi; segs)
        total += eframes[sgi].rect.width;
    assert(total == 30, "the segments tile the strip");
}

@("ui.components.chrome.dockHintShowsTheDropAndNothingOtherwise")
@safe unittest
{
    import sparkles.ui.components.dock : DockZone;
    import sparkles.ui.geometry : Rect;

    // A drag over the east band of a 40×30 target: the panel covers the
    // half a release would fill, sized from the SAME zone the drop acts on,
    // and placed by layout — the container's area is a 60×60 box at (3, 4),
    // and the hint hangs off it on the adorn band.
    DockDrag d;
    d.active = true;
    d.pane = 1;
    d.target = 2;
    d.zone = DockZone.right;
    d.targetRect = Rect(10, 20, 40, 30);
    auto b = Builder();
    const hint = dockHint(b, d);
    const area = b.add(Widget(kind: WidgetKind.column, children: [hint],
        width: SizeSpec.fixed(60), height: SizeSpec.fixed(60)));
    auto tree = b.finish(b.add(Widget(kind: WidgetKind.column, children: [area],
        padding: Insets(4, 0, 0, 3))));
    {
        import sparkles.ui.tokens : firstUndeclaredSlot;
        assert(firstUndeclaredSlot(tree, chromeSlots) == Slot.inherit, "TOK6: an undeclared slot");
    }
    auto frames = layout(tree);
    assert(frames[area].rect.origin == Point(3, 4));
    assert(frames[hint].rect == Rect(33, 24, 20, 30), "the drop's region, offset by the area");
    assert(frames[area].rect.width == 60 && frames[area].rect.height == 60,
        "and the area does not grow to hold it");
    assert(tree.nodes[hint].slot == Slot.chromeFocused);
    {
        import sparkles.ui.overlay.arena : overlayArena;
        import sparkles.ui.state : hoverTargets;
        const a = overlayArena(tree, frames);
        assert(a.length == 1 && a[][0].band == OverlayBand.adorn);
        assert(hoverTargets(tree, frames).length == 0, "the drag owns the pointer");
    }

    // Nothing to promise ⇒ nothing painted AND nothing hit-testable, so a
    // caller may build it unconditionally (the IXB9 invariant: invisible
    // and live is unrepresentable).
    DockDrag idle;
    auto e = Builder();
    const none = dockHint(e, idle);
    auto etree = e.finish(none);
    assert(etree.nodes[none].visibility == Visibility.collapsed);
    import sparkles.ui.state : hoverTargets;
    assert(hoverTargets(etree, layout(etree)).length == 0);
}

@("ui.components.chrome.scrollBox.framesContentBesideItsBars")
@safe unittest
{
    import sparkles.ui.components.scroll_view : scrollLayout, ScrollArea,
        ScrollAreaAxis;
    import sparkles.ui.geometry : Rect;
    import sparkles.ui.layout : layout;

    // 200 rows in a 12-row window, 80 columns in 38: both axes live.
    const frame = scrollLayout(ScrollArea(
        rect: Rect(0, 0, 40, 13),
        v: ScrollAreaAxis(content: 200, viewport: 12, gutter: 2),
        h: ScrollAreaAxis(content: 80, viewport: 38, gutter: 1),
    ));

    ScrollView sv;
    sv.v = sv.v.hoveredNow(true);
    sv.vAnim.percent = 40; // mid-easing, as a hover would leave it

    auto b = Builder();
    const rows = b.add(Widget(kind: WidgetKind.column));
    const root = scrollBox(b, rows, frame, vBar(sv, 7), hBar(sv, 3), key: 55);
    auto tree = b.finish(root);
    {
        import sparkles.ui.tokens : firstUndeclaredSlot;
        assert(firstUndeclaredSlot(tree, chromeSlots) == Slot.inherit, "TOK6: an undeclared slot");
    }
    auto frames = layout(tree);

    assert(tree.nodes[root].kind == WidgetKind.row, "content beside the bar");
    assert(tree.nodes[root].key == 55, "the frame is addressable by name");

    uint vSeen, hSeen;
    foreach (i, ref const node; tree.nodes)
        if (node.kind == WidgetKind.scrollbar)
        {
            if (node.barEdge == RuleEdge.right)
            {
                ++vSeen;
                assert(node.barContent == 200 && node.barViewport == 12);
                assert(node.barOffset == 7, "the pane's authority, not the mirror");
                assert(node.barExpandPercent == 40, "the easing reaches the leaf");
                assert(node.barTrackLit, "hovered lights the track");
            }
            else
            {
                ++hSeen;
                assert(node.barContent == 80 && node.barViewport == 38);
                assert(node.barOffset == 3);
                assert(!node.barTrackLit, "the idle axis stays unlit");
            }
        }
    assert(vSeen == 1 && hSeen == 1, "one bar per reserved gutter");

    // The clip box is the frame's content rect — the same rect the pointer
    // routing hit-tests against (`SCV7`), so paint and hit cannot disagree.
    bool sawBox;
    foreach (i, ref const node; tree.nodes)
        if (node.clipX && node.clipY)
        {
            sawBox = true;
            assert(frames[i].rect.width == frame.content.width);
            assert(frames[i].rect.height == frame.content.height);
        }
    assert(sawBox);
}

@("ui.components.chrome.scrollBox.noGutterKeepsTheBareContent")
@safe unittest
{
    import sparkles.ui.components.scroll_view : scrollLayout, ScrollArea,
        ScrollAreaAxis;
    import sparkles.ui.geometry : Rect;

    // An embedded listing reserves nothing: no bar is painted and the
    // composition degrades to the content box alone.
    const frame = scrollLayout(ScrollArea(
        rect: Rect(0, 0, 20, 5),
        v: ScrollAreaAxis(content: 100, viewport: 5, gutter: 0),
        h: ScrollAreaAxis(content: 100, viewport: 20, gutter: 0),
    ));

    ScrollView sv;
    auto b = Builder();
    const rows = b.add(Widget(kind: WidgetKind.column));
    const root = scrollBox(b, rows, frame, vBar(sv, 0), hBar(sv, 0));
    auto tree = b.finish(root);

    foreach (ref const node; tree.nodes)
        assert(node.kind != WidgetKind.scrollbar,
            "a dormant gutter paints nothing, but an absent one emits nothing");
    assert(tree.nodes[root].kind == WidgetKind.column);
}

@("ui.components.chrome.scrollBox.litFollowsHoverOrDrag")
@safe unittest
{
    // The rule every hand-rolled site recomputed, written once: a grab lights
    // the track even when the pointer has strayed off it.
    ScrollView sv;
    assert(!vBar(sv, 0).lit);
    sv.v = sv.v.hoveredNow(true);
    assert(vBar(sv, 0).lit, "hover lights it");
    sv.v = sv.v.hoveredNow(false).pressed(0, 400, 100, 400);
    assert(sv.v.dragging && !sv.v.hovered);
    assert(vBar(sv, 0).lit, "so does a grab with the pointer elsewhere");
}

@("ui.components.chrome.scrollbarSpecIsNamedOnly")
@safe unittest
{
    // The forced-named-arguments idiom, asserted rather than assumed: six of
    // `ScrollbarSpec`'s fields are `bool` and five are adjacent, so a
    // positional call is a swap waiting to happen — `trackLit` for
    // `paintsIdleTrack` compiles fine and paints wrong.
    static assert(__traits(compiles,
        ScrollbarSpec(content: 100, viewport: 10, trackLit: true)),
        "named construction must keep working");
    static assert(!__traits(compiles, ScrollbarSpec(100, 10)),
        "positional construction must be rejected outside this module");
}
