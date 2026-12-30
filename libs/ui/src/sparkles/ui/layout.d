/**
The layout level (LAY) of $(MREF sparkles,ui): $(LREF layout) turns a
$(REF WidgetTree, sparkles,ui,widget) into a $(LREF Frame) per node — an absolute
$(REF Rect, sparkles,ui,geometry) on the cell grid — in four `O(n)` passes, all
`@safe pure`:

$(NUMBERED_LIST
    * $(B natural width), bottom-up — each node's intrinsic extent with no bound,
    * $(B width allocation), top-down — the parent's content width resolves
        `grow`/`percent`, distributes leftover space and reclaims overflow,
    * $(B height for width), bottom-up — heights measured against the width each
        node was $(I actually allocated) (where wrapping text reports its line
        count), and
    * $(B height allocation + place), top-down — `column` distributes heights
        the way `row` distributed widths, and every node gets its absolute
        origin.
)

Splitting each axis into a measure and an allocation is GTK's
`measure(orientation, for_size)` protocol: the width↔height cycle ("wrapping
needs a width; the width comes from layout") is broken by $(I ordering), not
iteration. Every extent is an integer cell; leftover space is distributed with
`divmod` plus explicit remainder assignment so the parts always sum exactly to
the whole (see `docs/specs/ui/layout.md`, `LAY4`/`LAY6`).

Text uses the owned terminalKitty cell profile and retained rich cell plans.
Styled interface faces supply target widths and line heights without changing
the owned Unicode segmentation, source ledgers or terminal cell advances.
*/
module sparkles.ui.layout;

import sparkles.ui.canvas : FillAxis, RuleEdge;
import sparkles.base.text.grapheme : visibleWidth;
import sparkles.base.text.width : codepointWidth;
import sparkles.ui.geometry : Constraints, Insets, Point, Rect, Size, SizeSpec;
import sparkles.ui.image : cellPixelsOf, imageCells;
import sparkles.ui.overlay.arena : floats;
import sparkles.ui.paragraph : hasParagraphs, ParagraphId, Paragraphs;
import sparkles.base.geometry : Side;
import sparkles.ui.overlay.place : PlaceRequest, PlaceVerdict, solvePlacement = place;
import sparkles.ui.style : BorderStyle, FontRole, TextStyle, TypeStep, uiStepOf;
import sparkles.ui.widget : Align, Visibility, Widget, WidgetKind, WidgetTree;
import sparkles.ui.wrap : TextSpan, TextWrap, wrapLines, wrapSpans, sharedWrapSpans, spanLineWidth,
    clipSpanLines, sameSpanBrush, spanPaintAdvance, resolvedSpanStyle, beginWrapPass, endWrapPass;

@safe:

/// A node's resolved position + size, absolute on the cell grid. `layout`
/// returns one `Frame` per arena node, index-parallel to `tree.nodes`.
struct Frame
{
    Rect rect;

    /// Broken content lines, including mandatory breaks with `TextWrap.none`.
    /// Each line is a committed base projection; the display list fits its
    /// original slice without splitting graphemes.
    const(char)[][] lines;

    /// Every `rich` node's selected styled projection, including mandatory
    /// breaks with `TextWrap.none`, retained independently of visible clipping.
    const(TextSpan[])[] spanLines;

    /// For a text or rich node: the rows one of its lines occupies. A run in a
    /// face taller than the cell (a `FontRole.ui` title, design-system
    /// `GLY10`) takes more than one; the display list steps its lines by this.
    int lineRows = 1;
    /// Committed visible projection after frame fitting. Painting and hits
    /// share these spans; `spanLines` retains logical selection/source metadata.
    const(TextSpan[])[] paintSpanLines;

    /// For a text or rich node the host set in its own faces (`STX4`): the
    /// paragraph, laid out at the frame's content width. The node then has no
    /// `lines` and no spans here.
    ParagraphId paragraph;

    /// For an overlay (`sparkles.ui.overlay.arena`): the side of its anchor the
    /// placement resolved to, and the arrow's cell along the edge facing the
    /// anchor (`PLC10`), or `-1` when it has none or no room for one.
    Side overlaySide;
    /// ditto
    int overlayArrow = -1;
    /// For an overlay: its anchor is wholly clipped — scrolled out of a
    /// viewport — so it is not open this frame: not painted, not hit, not in
    /// the arena. Whether it is also dismissed is the view's policy.
    bool overlayHidden;
    /// For an overlay: no allowed adjustment brought it inside the boundary
    /// (`PlaceVerdict.refused`), so its rect is only the best attempt. The
    /// arena carries it, and the policy names it `unplaceable` (`DSM1`).
    bool overlayRefused;
}

/// Default cell-profile measurement. Backend cell-to-pixel metrics do not
/// override the owned terminalKitty text advance.
struct CellMeasure
{
    /// The display-column width of `s`.
    int width(scope const(char)[] s) const pure nothrow @nogc
        => cast(int) visibleWidth(s);
}

/// The text-measurer capability: `true` iff `T` reports a run's column width.
/// Deliberately unconstrained in attributes — a canvas-backed measurer may be
/// `@system`; the engine's attributes are inferred from the concrete type.
enum bool isTextMeasure(T) = __traits(compiles, (ref T m) {
    int w = m.width("x");
});

static assert(isTextMeasure!CellMeasure);

/**
The styled-measurer capability, optional on top of $(LREF isTextMeasure): `T`
also measures a run in its own style, and reports how many rows one line of
that style occupies. A target that draws faces other than the cell font — a
proportional interface face at its type step (design-system `GLY7`, `GLY10`) —
provides it; the layout then measures every text and rich node through it.
Widths stay whole cells: the measurer rounds a run's pixel extent up.
*/
enum bool isStyledTextMeasure(T) = isTextMeasure!T
    && __traits(compiles, (ref T m) @system {
        int w = m.width("x", TextStyle.init);
        int r = m.rows(TextStyle.init);
    });

/**
Optional complete-brush cursor. `brushMetrics(style).append(chunk)` returns
the cumulative whole-cell extent of a run after each whole-grapheme chunk,
without restarting measurement or rounding the chunks independently.
*/
enum bool isIncrementalTextMeasure(T) = isStyledTextMeasure!T
    && __traits(compiles, (ref T m) @system {
        auto run = m.brushMetrics(TextStyle.init);
        int width = run.append("x");
    });

/// Explicit certificate for pure whole-grapheme prefix measurements. Missing
/// certificates remain false: neither styling nor a cursor implies one.
template monotoneMeasurePrefixes(T)
{
    static if (__traits(compiles, { enum bool certified = T.monotonePrefixes; }))
        enum bool monotoneMeasurePrefixes = T.monotonePrefixes;
    else
        enum bool monotoneMeasurePrefixes = false;
}

/**
A text measurer behind two delegates, so a caller that names no backend can
still lay out in a host's faces (`GLY10`): a styled run asks the host, and with
no host a run is as wide as its cells and one row tall.
*/
struct DelegateMeasure
{
    int delegate(scope const(char)[], in TextStyle) @safe styledWidth; /// a run's cells in its style
    int delegate(in TextStyle) @safe styledRows; /// the rows one line of a style takes
    /// Its prefixes never measure wider than the runs they begin: cells with
    /// no host, and a host's measurer (`GuiMeasure`) certifies the same. The
    /// wrap solver needs the certificate for its linear search; without it a
    /// long paragraph (a licence text) took the exhaustive one and never ended.
    enum bool monotonePrefixes = true;
    /// The host's shaped paragraphs, where it sets prose in its own faces.
    Paragraphs paragraphs;

    /// The cell font's width of `s`.
    int width(scope const(char)[] s) const @safe pure nothrow @nogc => cast(int) visibleWidth(s);
    /// The width of `s` in `style`, in whole cells.
    int width(scope const(char)[] s, in TextStyle style) @safe
        => styledWidth is null ? cast(int) visibleWidth(s) : styledWidth(s, style);
    /// The rows one line in `style` occupies.
    int rows(in TextStyle style) @safe => styledRows is null ? 1 : styledRows(style);
    /// Whether a run in `style` is as wide as its cells: with no host, and in
    /// the cell font of a host that sets prose. Its lines are then planned in
    /// cells, without asking the host for every line they might be.
    bool inCells(in TextStyle style) const @safe pure nothrow @nogc
        => styledWidth is null || paragraphs !is null && (style.fontRole == FontRole.uiMono
            || uiStepOf(style.fontRole, style.typeStep, style.fontScale) < 0);
}

@("ui.layout.DelegateMeasure.fallsBackToCells")
@safe unittest
{
    static assert(isStyledTextMeasure!DelegateMeasure);
    DelegateMeasure m;
    assert(m.width("abc", TextStyle.init) == 3 && m.rows(TextStyle.init) == 1);
    m.styledWidth = (scope const(char)[] s, in TextStyle) => 1;
    assert(m.width("abc", TextStyle.init) == 1, "a host measures");
}

// Whether `tm` promises that a run in `style` measures as its cells.
private bool inCells(TM)(ref TM tm, in TextStyle style)
{
    static if (__traits(hasMember, TM, "inCells"))
        return tm.inCells(style);
    else
        return false;
}

// ditto, for every span of a rich `node`: it is laid out as cells lay it out,
// with the plans they share and without measuring a run cluster by cluster.
private bool inCells(TM)(ref TM tm, in Widget node)
{
    static if (!isStyledTextMeasure!TM)
        return true;
    else
    {
        foreach (ref span; node.spans)
            if (!inCells(tm, spanStyle(span, node.textStyle)))
                return false;
        return true;
    }
}

/// A run's width through `tm`, in `style` where the measurer reads styles.
int measureWidth(TM)(ref TM tm, scope const(char)[] s, in TextStyle style)
{
    static if (isStyledTextMeasure!TM)
        return tm.width(s, style);
    else
        return cast(int) visibleWidth(s);
}

/// The rows one line in `style` occupies through `tm` (one on a cell measurer).
int measureRows(TM)(ref TM tm, in TextStyle style)
{
    static if (isStyledTextMeasure!TM)
    {
        const r = tm.rows(style);
        return r < 1 ? 1 : r;
    }
    else
        return 1;
}

/// The style a rich node's `span` is measured and drawn in: its own, or the
/// node's when the span declares none (the display list's rule).
TextStyle spanStyle(in TextSpan span, in TextStyle nodeStyle) @safe pure nothrow @nogc
    => resolvedSpanStyle(span, nodeStyle);

// Printable ASCII is already a complete, single-line owned projection: no
// formatting, hard breaks, tabs, malformed bytes or cross-scalar graphemes.
// Borrow it for measurement rather than allocating an unbounded wrap graph.
private bool printableAsciiLine(scope const(char)[] text) pure nothrow @nogc
{
    foreach (ubyte c; cast(const(ubyte)[]) text)
        if (c < 0x20 || c > 0x7E) return false;
    return true;
}

private bool retainedSpanRow(scope const(TextSpan)[] spans) pure nothrow @nogc
{
    if (!spans.length || spans[0].wrapPlan is null) return false;
    foreach (ref const span; spans)
        if (span.wrapPlan !is spans[0].wrapPlan || span.wrapLine != spans[0].wrapLine)
            return false;
    return true;
}

private size_t spanGroupEnd(scope const(TextSpan)[] spans, size_t start)
    pure nothrow @nogc
{
    size_t end = start + 1;
    while (end < spans.length && spans[start].logicalGroup != ulong.max
        && spans[end].wrapPlan is spans[start].wrapPlan
        && spans[end].wrapLine == spans[start].wrapLine
        && spans[end].logicalGroup == spans[start].logicalGroup)
        ++end;
    return end;
}

// A target rounds a complete brush run once, not each isolated glyph. Prefix
// differences assign that exact extent to whole clusters for paint and hits.
private int commitSpanMetrics(TM, Row)(ref TM tm, Row spans, in TextStyle nodeStyle)
{
    import std.exception : enforce;
    static if (!isStyledTextMeasure!TM)
        return spanLineWidth(spans);
    else
    {
        foreach (ref span; spans) span.paintAdvance = 0;
        long width;
        size_t i;
        while (i < spans.length)
        {
            if (spans[i].formatting || !spans[i].clusterText.length)
            { ++i; continue; }
            const start = i;
            size_t runEnd = spanGroupEnd(spans, i);
            size_t logicalEnd = spans[i].logicalEnd;
            while (runEnd < spans.length && spans[start].clusterTextBorrowed
                && spans[runEnd].clusterTextBorrowed
                && spans[runEnd].wrapPlan is spans[start].wrapPlan
                && spans[runEnd].wrapLine == spans[start].wrapLine
                && spans[runEnd].logicalStart == logicalEnd
                && sameSpanBrush(spans[start], spans[runEnd]))
            {
                logicalEnd = spans[runEnd].logicalEnd;
                runEnd = spanGroupEnd(spans, runEnd);
            }
            const style = spanStyle(spans[start], nodeStyle);
            static if (isIncrementalTextMeasure!TM)
                auto metrics = tm.brushMetrics(style);
            size_t chunkStart = spans[start].logicalStart;
            int previous;
            while (i < runEnd)
            {
                const end = spanGroupEnd(spans, i);
                static if (isIncrementalTextMeasure!TM)
                {
                    const chunk = spans[start].clusterTextBorrowed
                        ? spans[start].wrapPlan.source.bytes[chunkStart .. spans[i].logicalEnd]
                        : spans[i].clusterText;
                    previous = metrics.append(chunk);
                }
                else
                {
                    const text = spans[start].clusterTextBorrowed
                        ? spans[start].wrapPlan.source.bytes[spans[start].logicalStart .. spans[i].logicalEnd]
                        : spans[i].clusterText;
                    previous = measureWidth(tm, text, style);
                }
                enforce(previous >= 0, "negative UI brush extent");
                chunkStart = spans[i].logicalEnd;
                spans[i].paintAdvance = previous;
                foreach (ref continuation; spans[i + 1 .. end])
                    continuation.paintAdvance = -1;
                i = end;
            }
            // A callback need not certify monotonicity. A backwards-moving
            // prefix cannot be a hit boundary; use the suffix-min envelope to
            // distribute that movement backwards, preserving the exact final
            // run extent rather than throwing or inflating it to a prefix max.
            long next = previous;
            foreach_reverse (ref span; spans[start .. runEnd])
            {
                if (span.paintAdvance < 0) continue;
                if (span.paintAdvance < next) next = span.paintAdvance;
                span.paintAdvance = next;
            }
            long boundary;
            foreach (ref span; spans[start .. runEnd])
            {
                if (span.paintAdvance < 0)
                { span.paintAdvance = 0; continue; }
                const cumulative = span.paintAdvance;
                span.paintAdvance = cumulative - boundary;
                boundary = cumulative;
            }
            width += previous;
            enforce(width <= int.max, "UI target extent exhausted");
        }
        return cast(int) width;
    }
}

private const(TextSpan[])[] fitSpanMetrics(TM)(ref TM tm, const(TextSpan[])[] lines,
    size_t maximum, int hangIndent, in TextStyle nodeStyle, bool clip, bool inGrid)
{
    import sparkles.base.text.wrap_plan : ProvenanceKind;
    // Cells commit nothing, so an unclipped row paints as it was laid out.
    if (inGrid && !clip)
        return lines;
    auto output = new TextSpan[][](lines.length);
    foreach (li, line; lines)
    {
        auto row = line.dup;
        if (!inGrid)
            commitSpanMetrics(tm, row, nodeStyle);
        if (clip)
        {
            if (!inGrid)
            {
                const capacity = li ? (maximum > hangIndent ? maximum - hangIndent : 0) : maximum;
                long target, cells;
                size_t i;
                while (i < row.length)
                {
                    const end = spanGroupEnd(row, i);
                    long advance, cellAdvance;
                    foreach (ref const span; row[i .. end])
                    { advance += spanPaintAdvance(span); cellAdvance += span.cellAdvance; }
                    if (advance > cast(long) capacity - target) break;
                    target += advance;
                    cells += cellAdvance;
                    i = end;
                }
                row = clipSpanLines([row], cast(size_t) cells)[0];
                foreach (ref span; row)
                    if (span.projectionRelation == ProvenanceKind.omission)
                        span.paintAdvance = 0;
            }
            else
                row = clipSpanLines([row],
                    li ? (maximum > hangIndent ? maximum - hangIndent : 0) : maximum)[0];
        }
        output[li] = row;
    }
    return output;
}

/// Lays `tree` out within `c`, returning a `Frame` per node. An unbounded axis
/// (`int.max`, the default) sizes the root to its content; a bounded one is the
/// viewport the root resolves against (`fit` clamps, `grow` fills, `percent`
/// takes its share). `tm` supplies backend styled text and image metrics.
Frame[] layout(TM = CellMeasure)(
    in WidgetTree tree, in Constraints c = Constraints.init, TM tm = TM.init)
if (isTextMeasure!TM)
{
    LayoutStore store;
    return layout(tree, c, tm, store);
}

/**
Storage `layout` reuses from one call to the next: its per-node scratch and
the frames it returns. A model that lays its tree out on every relayout
keeps one, so the frames are allocated once, not once per width.

$(B The frames a call returns are overwritten by the next call) on the same
store.
*/
struct LayoutStore
{
    private int[] natW, alloW, natH;
    private Frame[] frames;
}

// `a` at length `n`, every element `init`, in the block it already has.
private void refit(T)(ref T[] a, size_t n)
{
    a.length = n;
    () @trusted { a.assumeSafeAppend(); }();
    a[] = T.init;
}

/// ditto, into `store`, reused across calls.
Frame[] layout(TM = CellMeasure)(in WidgetTree tree, in Constraints c, TM tm,
    ref LayoutStore store)
if (isTextMeasure!TM)
{
    // The wrap cache keeps rows by the width of the layout that used them: a
    // pane's rows stay while it keeps its width, a drag's go with each width.
    beginWrapPass(cast(size_t) cast(uint) c.maxW + 1);
    scope (exit) endWrapPass();
    const n = tree.nodes.length;
    refit(store.natW, n);  // pass 1: natural widths (bottom-up)
    refit(store.alloW, n); // pass 2: allocated widths (top-down)
    refit(store.natH, n);  // pass 3: heights for allocated width (bottom-up)
    refit(store.frames, n);
    auto natW = store.natW, alloW = store.alloW, natH = store.natH;
    auto frames = store.frames;
    int surfaceW; // the root's width: the widest an overlay may be (set below)

    // The paragraphs the host sets itself, prepared before any pass measures
    // (`STX3`): the passes below only ask for widths and rows.
    static if (hasParagraphs!TM)
    {
        Paragraphs shaped = tm.paragraphs;
        if (shaped !is null)
            foreach (i, id; shaped.prepare(tree))
                frames[i].paragraph = id;
    }

    // -- shared helpers ------------------------------------------------------

    // A `collapsed` child is removed from flow (LAY11): zero extent, no gap.
    // So is an overlay (`LYR7`): it is sized and placed on its own, after the
    // flow, and an open dropdown neither grows nor moves the box it hangs off.
    bool isCollapsed(uint ci)
        => tree.nodes[ci].visibility == Visibility.collapsed || floats(tree, ci);

    // The offset aligning a child within `slack` leftover cells (LAY8).
    static int alignOffset(Align a, int slack)
    {
        if (slack <= 0)
            return 0;
        final switch (a) with (Align)
        {
            case start: return 0;
            case center: return slack / 2;
            case end: return slack;
        }
    }

    // A child's extent within `avail` cells of parent content, on the axis
    // where no leftover distribution happens (the cross axis, or the root).
    // On a *clipped* axis (`unclampedFit`) a `fit` child keeps its natural
    // extent — overflowing the viewport is the point; painting clips it.
    int resolveAgainst(in SizeSpec spec, int natural, int avail,
        bool unclampedFit = false)
    {
        int v;
        final switch (spec.kind) with (SizeSpec.Kind)
        {
            case fit:
                v = natural <= avail || unclampedFit ? natural : avail;
                break;
            case fixed:
                v = spec.value;
                break;
            case grow:
                v = avail;
                break;
            case percent:
                v = avail * spec.value / 100;
                break;
        }
        return spec.clamp(v);
    }

    // The natural (unbounded) resolution of `spec`: `grow`/`percent` have no
    // extent to take a share of, so their natural size is their content.
    static int resolveNatural(in SizeSpec spec, int content)
    {
        const v = spec.kind == SizeSpec.Kind.fixed ? spec.value : content;
        return spec.clamp(v);
    }

    // The root against one viewport axis: unbounded keeps the natural size.
    int resolveRoot(in SizeSpec spec, int natural, int avail)
        => avail == int.max ? resolveNatural(spec, natural)
            : resolveAgainst(spec, natural, avail);

    // Main-axis distribution (`row` widths / `column` heights): children start
    // from their base extent (`fixed`/`percent` as declared, `fit`/`grow` at
    // natural), leftover space goes to `grow` children by weight — integer
    // divmod, the remaining cells one each to the first growers — and overflow
    // is reclaimed from non-`fixed` children in proportion to their slack above
    // `min`. The parts always sum exactly to the whole while no clamp binds.
    // A clipping container (`noShrink`) skips the reclaim: its content is
    // *meant* to overflow, scrolled by `childOffset` and clipped by paint.
    void distributeMain(
        scope const(uint)[] children, bool horizontal, int avail, int gap,
        scope int[] extents, bool noShrink = false)
    {
        int used;
        int totalWeight;
        bool first = true;

        foreach (k, ci; children)
        {
            if (isCollapsed(ci))
            {
                extents[k] = 0; // out of flow: no extent, no gap
                continue;
            }
            const child = tree.nodes[ci];
            const spec = horizontal ? child.width : child.height;
            const natural = horizontal ? natW[ci] : natH[ci];
            final switch (spec.kind) with (SizeSpec.Kind)
            {
                case fit, grow:
                    extents[k] = spec.clamp(natural);
                    break;
                case fixed:
                    extents[k] = spec.clamp(spec.value);
                    break;
                case percent:
                    extents[k] = spec.clamp(avail * spec.value / 100);
                    break;
            }
            used += extents[k] + (first ? 0 : gap);
            first = false;
            if (spec.kind == SizeSpec.Kind.grow)
                totalWeight += spec.value > 0 ? spec.value : 1;
        }

        if (used < avail && totalWeight > 0)
        {
            // Leftover to the growers: floor share by weight, then the
            // remainder one cell each to the first growers in order.
            const leftover = avail - used;
            int handedOut;
            foreach (k, ci; children)
            {
                const spec = horizontal ? tree.nodes[ci].width : tree.nodes[ci].height;
                if (spec.kind != SizeSpec.Kind.grow || isCollapsed(ci))
                    continue;
                const weight = spec.value > 0 ? spec.value : 1;
                const share = leftover * weight / totalWeight;
                extents[k] = spec.clamp(extents[k] + share);
                handedOut += share;
            }
            int remainder = leftover - handedOut;
            foreach (k, ci; children)
            {
                if (remainder == 0)
                    break;
                const spec = horizontal ? tree.nodes[ci].width : tree.nodes[ci].height;
                if (spec.kind != SizeSpec.Kind.grow || isCollapsed(ci))
                    continue;
                extents[k] = spec.clamp(extents[k] + 1);
                remainder--;
            }
        }
        else if (used > avail && !noShrink)
        {
            // Overflow: reclaim from non-`fixed` children in proportion to
            // their slack above `min` (divmod again; if total slack cannot
            // cover the deficit, the row genuinely overflows and painting
            // clips downstream).
            int deficit = used - avail;
            int totalSlack;
            foreach (k, ci; children)
            {
                const spec = horizontal ? tree.nodes[ci].width : tree.nodes[ci].height;
                if (spec.kind != SizeSpec.Kind.fixed && !spec.rigid)
                    totalSlack += extents[k] > spec.min ? extents[k] - spec.min : 0;
            }
            if (deficit > totalSlack)
                deficit = totalSlack;
            if (deficit > 0)
            {
                int reclaimed;
                foreach (k, ci; children)
                {
                    const spec = horizontal ? tree.nodes[ci].width : tree.nodes[ci].height;
                    if (spec.kind == SizeSpec.Kind.fixed || spec.rigid)
                        continue;
                    const slack = extents[k] > spec.min ? extents[k] - spec.min : 0;
                    const give = deficit * slack / totalSlack;
                    extents[k] -= give;
                    reclaimed += give;
                }
                int remainder = deficit - reclaimed;
                foreach (k, ci; children)
                {
                    if (remainder == 0)
                        break;
                    const spec = horizontal ? tree.nodes[ci].width : tree.nodes[ci].height;
                    if (spec.kind == SizeSpec.Kind.fixed || spec.rigid || extents[k] <= spec.min)
                        continue;
                    extents[k]--;
                    remainder--;
                }
            }
        }
    }

    // -- pass 1: natural width, bottom-up -------------------------------------
    // A `Builder` adds children before their container, so a forward walk sees
    // every child measured before the parent that aggregates it.

    int naturalWidth(uint idx)
    {
        ref const node = tree.nodes[idx];
        int content;
        final switch (node.kind) with (WidgetKind)
        {
            case text:
                static if (hasParagraphs!TM)
                    if (frames[idx].paragraph)
                    {
                        content = shaped.naturalCells(frames[idx].paragraph);
                        break;
                    }
                if (printableAsciiLine(node.text))
                    frames[idx].lines = [node.text];
                else
                    frames[idx].lines = wrapLines(node.text, int.max, TextWrap.none);
                foreach (line; frames[idx].lines)
                {
                    const width = measureWidth(tm, line, node.textStyle);
                    if (width > content) content = width;
                }
                break;
            case rich:
                static if (hasParagraphs!TM)
                    if (frames[idx].paragraph)
                    {
                        content = shaped.naturalCells(frames[idx].paragraph);
                        break;
                    }
                bool retained = node.spans.length > 0 && node.spans[0].wrapPlan !is null;
                foreach (ref const span; node.spans)
                    retained = retained && span.wrapPlan is node.spans[0].wrapPlan
                        && span.wrapLine == node.spans[0].wrapLine;
                // A run that wraps is replanned at its allocated width by
                // `naturalHeight`; on a cell measurer its natural width, when
                // every span is printable ASCII, is its byte count, so the
                // unbounded plan here would only be thrown away.
                const cells = inCells(tm, node);
                if (cells && !retained && node.wrap != TextWrap.none)
                    {
                        // Unwrapped, a newline is a hard break: the width is
                        // the widest segment between them, spans joined,
                        // with hanging indentation on each continuation.
                        size_t segment, widest;
                        bool ascii = true;
                        foreach (ref const span; node.spans)
                            foreach (ubyte c; cast(const(ubyte)[]) span.text)
                            {
                                if (c == '\n')
                                {
                                    segment = node.hangIndent > 0 ? node.hangIndent : 0;
                                    if (segment > widest)
                                        widest = segment;
                                    continue;
                                }
                                if (c < 0x20 || c > 0x7E)
                                {
                                    ascii = false;
                                    break;
                                }
                                if (++segment > widest)
                                    widest = segment;
                            }
                        if (ascii)
                        {
                            content = cast(int)(widest < int.max ? widest : int.max);
                            break;
                        }
                    }
                // Tables/source views already committed these projections.
                // Replanning their emitted bytes would destroy source relations.
                // A styled measurer commits advances into its rows, so they
                // are its own; cells only read them, so they may be the wrap
                // cache's.
                void widest(int li, int width)
                {
                    width += li ? node.hangIndent : 0;
                    if (width > content)
                        content = width;
                }
                if (cells)
                {
                    const(TextSpan[])[] lines;
                    if (retained)
                        lines = [node.spans.dup];
                    else
                        lines = sharedWrapSpans(node.spans, int.max, 0, TextWrap.none);
                    frames[idx].spanLines = lines;
                    foreach (li, line; lines)
                        widest(cast(int) li, spanLineWidth(line));
                }
                else
                {
                    auto committed = retained ? [node.spans.dup]
                        : wrapSpans(node.spans, int.max, 0, TextWrap.none);
                    frames[idx].spanLines = committed;
                    foreach (li, line; committed)
                        widest(cast(int) li, commitSpanMetrics(tm, line, node.textStyle));
                }
                break;
            case glyph:
                content = codepointWidth(node.glyph);
                break;
            case scrollbar:
                content = node.barEdge == RuleEdge.left
                        || node.barEdge == RuleEdge.right
                        || node.barEdge == RuleEdge.centerX ? 1 : 0;
                break;
            case fillSpan:
                // `GLY8`: a span takes the width its parent gives it; one
                // that fills upward is a column of one cell.
                content = node.fillAxis == FillAxis.up ? 1 : 0;
                break;
            case line:
                content = absInt(node.lineTo.x);
                break;
            case image:
                // `IMG2`: an intrinsic box like any other, its extent the
                // image's pixels converted through the measurer's cell
                // metrics. The registry is not consulted — the node carries
                // the pixel size, so this pass stays pure.
                content = imageCells(node.imagePixels, cellPixelsOf(tm)).width;
                break;
            case box:
                break;
            case row:
                bool first = true;
                foreach (ci; node.children)
                {
                    if (isCollapsed(ci))
                        continue;
                    content += natW[ci] + (first ? 0 : node.gap);
                    first = false;
                }
                break;
            case column, stack, panel, popup:
                foreach (ci; node.children)
                    if (!isCollapsed(ci) && natW[ci] > content)
                        content = natW[ci];
                break;
        }
        return resolveNatural(node.width, content + node.padding.horizontal);
    }

    // -- pass 2: width allocation, top-down ------------------------------------

    void allocWidth(uint idx, int allocated)
    {
        alloW[idx] = allocated;
        ref const node = tree.nodes[idx];
        if (node.children.length == 0)
            return;
        auto content = allocated - node.padding.horizontal;
        if (content < 0)
            content = 0;

        if (node.kind == WidgetKind.row)
        {
            auto widths = new int[](node.children.length);
            distributeMain(node.children, true, content, node.gap, widths,
                node.clipX);
            foreach (k, ci; node.children)
                allocWidth(ci, widths[k]);
        }
        else // column/stack/panel/popup: the cross axis
        {
            foreach (ci; node.children)
            {
                if (isCollapsed(ci))
                {
                    allocWidth(ci, 0);
                    continue;
                }
                const child = tree.nodes[ci];
                auto cw = resolveAgainst(child.width, natW[ci], content,
                    node.clipX);
                // Cross-axis stretch: widen the child's box to the content
                // width (full-width dividers/sections); its own descendants
                // stay start-aligned at their natural widths.
                if (child.stretch && cw < content)
                    cw = content;
                allocWidth(ci, cw);
            }
        }
        // An overlay's width is its own: the anchor's when it covers it, else
        // its natural width, as wide as the surface allows (`PLC9`).
        foreach (ci; node.children)
            if (floats(tree, ci))
            {
                const spec = tree.nodes[ci].overlay;
                allocWidth(ci, spec.cover ? (spec.hasAnchor ? spec.anchor.width : allocated)
                    : resolveAgainst(tree.nodes[ci].width, natW[ci], surfaceW));
            }
    }

    // -- pass 3: height for allocated width, bottom-up -------------------------

    // The rows of a paragraph the host sets, at the width allocated to it.
    bool shapedRows(uint idx, ref int content)
    {
        static if (hasParagraphs!TM)
            if (frames[idx].paragraph)
            {
                const avail = alloW[idx] - tree.nodes[idx].padding.horizontal;
                const rows = shaped.rows(frames[idx].paragraph, avail > 0 ? avail : 0);
                content = rows > 1 ? rows : 1;
                return true;
            }
        return false;
    }

    int naturalHeight(uint idx)
    {
        ref const node = tree.nodes[idx];
        int content;
        final switch (node.kind) with (WidgetKind)
        {
            case text:
                if (shapedRows(idx, content))
                    break;
                if (node.wrap != TextWrap.none)
                {
                    // The cross-axis measure: break against the width this
                    // node was *allocated* (LAY4's forSize), not a guess.
                    auto avail = alloW[idx] - node.padding.horizontal;
                    if (avail < 0)
                        avail = 0;
                    if (inCells(tm, node.textStyle))
                        frames[idx].lines = wrapLines(node.text, avail, node.wrap);
                    else static if (isStyledTextMeasure!TM)
                        frames[idx].lines = wrapLines(node.text, avail, node.wrap, -1,
                            (scope const(char)[] s, in TextStyle st)
                                => measureWidth(tm, s, node.textStyle), monotoneMeasurePrefixes!TM);
                    else
                        frames[idx].lines = wrapLines(node.text, avail, node.wrap);
                }
                content = cast(int) frames[idx].lines.length;
                if (content < 1)
                    content = 1;
                frames[idx].lineRows = measureRows(tm, node.textStyle);
                content *= frames[idx].lineRows;
                break;
            case rich:
                if (shapedRows(idx, content))
                    break;
                {
                    auto avail = alloW[idx] - node.padding.horizontal;
                    if (avail < 0)
                        avail = 0;
                    if (node.wrap != TextWrap.none && !retainedSpanRow(node.spans))
                    {
                        if (inCells(tm, node))
                            frames[idx].spanLines = sharedWrapSpans(node.spans, avail,
                                node.hangIndent, node.wrap, node.whitespace);
                        else static if (isStyledTextMeasure!TM)
                            frames[idx].spanLines = wrapSpans(node.spans, avail,
                                node.hangIndent, node.wrap, node.whitespace, false,
                                (scope const(char)[] s, in TextStyle st)
                                    => measureWidth(tm, s, st), node.textStyle, monotoneMeasurePrefixes!TM);
                    }
                    content = cast(int) frames[idx].spanLines.length;
                    if (content < 1)
                        content = 1;
                }
                {
                    // A line is as tall as its tallest span.
                    int rows = 1;
                    foreach (ref span; node.spans)
                    {
                        const r = measureRows(tm, spanStyle(span, node.textStyle));
                        if (r > rows)
                            rows = r;
                    }
                    frames[idx].lineRows = rows;
                    content *= rows;
                }
                break;
            case glyph:
                content = 1;
                break;
            case scrollbar:
                content = node.barEdge == RuleEdge.top
                        || node.barEdge == RuleEdge.bottom
                        || node.barEdge == RuleEdge.centerY ? 1 : 0;
                break;
            case fillSpan:
                content = node.fillAxis == FillAxis.across ? 1 : 0;
                break;
            case line:
                content = node.lineTo.y == 0 ? 1 : absInt(node.lineTo.y);
                break;
            case image:
                content = imageCells(node.imagePixels, cellPixelsOf(tm)).height;
                break;
            case box:
                break;
            case row:
                foreach (ci; node.children)
                    if (!isCollapsed(ci) && natH[ci] > content)
                        content = natH[ci];
                break;
            case column:
                bool first = true;
                foreach (ci; node.children)
                {
                    if (isCollapsed(ci))
                        continue;
                    content += natH[ci] + (first ? 0 : node.gap);
                    first = false;
                }
                break;
            case stack, panel, popup:
                foreach (ci; node.children)
                    if (!isCollapsed(ci) && natH[ci] > content)
                        content = natH[ci];
                break;
        }
        return resolveNatural(node.height, content + node.padding.vertical);
    }

    // -- pass 4: height allocation + place, top-down ---------------------------

    void place(uint idx, in Point origin, int allocatedH)
    {
        frames[idx].rect = Rect(origin, Size(alloW[idx], allocatedH));
        ref const node = tree.nodes[idx];
        if (node.children.length == 0)
            return;

        // The scroll offset shifts every child (LAY7); painting clips at this
        // node's content box when it also sets `clipX`/`clipY`.
        const contentX = origin.x + node.padding.left - node.childOffset.x;
        const contentY = origin.y + node.padding.top - node.childOffset.y;
        auto contentW = alloW[idx] - node.padding.horizontal;
        if (contentW < 0)
            contentW = 0;
        auto contentH = allocatedH - node.padding.vertical;
        if (contentH < 0)
            contentH = 0;

        final switch (node.kind) with (WidgetKind)
        {
            case text, rich, glyph, line, scrollbar, fillSpan, box, image:
                break; // leaves (children.length == 0 already returned)
            case row:
            {
                // Main-axis alignment shifts the whole run in the leftover.
                int used;
                bool first = true;
                foreach (ci; node.children)
                {
                    if (isCollapsed(ci))
                        continue;
                    used += alloW[ci] + (first ? 0 : node.gap);
                    first = false;
                }
                int x = contentX + alignOffset(node.alignX, contentW - used);
                first = true;
                foreach (ci; node.children)
                {
                    if (isCollapsed(ci))
                    {
                        place(ci, Point(contentX, contentY), 0);
                        continue;
                    }
                    if (!first)
                        x += node.gap;
                    first = false;
                    const child = tree.nodes[ci];
                    auto ch = resolveAgainst(child.height, natH[ci], contentH,
                        node.clipY);
                    if (child.stretch && ch < contentH)
                        ch = contentH;
                    place(ci, Point(x,
                        contentY + alignOffset(node.alignY, contentH - ch)), ch);
                    x += alloW[ci];
                }
                break;
            }
            case column:
            {
                auto heights = new int[](node.children.length);
                distributeMain(node.children, false, contentH, node.gap, heights,
                    node.clipY);
                int used;
                bool first = true;
                foreach (k, ci; node.children)
                {
                    if (isCollapsed(ci))
                        continue;
                    used += heights[k] + (first ? 0 : node.gap);
                    first = false;
                }
                int y = contentY + alignOffset(node.alignY, contentH - used);
                first = true;
                foreach (k, ci; node.children)
                {
                    if (isCollapsed(ci))
                    {
                        place(ci, Point(contentX, contentY), 0);
                        continue;
                    }
                    if (!first)
                        y += node.gap;
                    first = false;
                    place(ci, Point(
                        contentX + alignOffset(node.alignX, contentW - alloW[ci]),
                        y), heights[k]);
                    y += heights[k];
                }
                break;
            }
            case stack, panel, popup:
                foreach (ci; node.children)
                {
                    if (isCollapsed(ci))
                    {
                        place(ci, Point(contentX, contentY), 0);
                        continue;
                    }
                    const child = tree.nodes[ci];
                    auto ch = resolveAgainst(child.height, natH[ci], contentH,
                        node.clipY);
                    if (child.stretch && ch < contentH)
                        ch = contentH;
                    place(ci, Point(
                        contentX + alignOffset(node.alignX, contentW - alloW[ci]),
                        contentY + alignOffset(node.alignY, contentH - ch)), ch);
                }
                break;
        }
    }

    // -- run the passes ---------------------------------------------------------

    foreach (i; 0 .. n)
        natW[i] = naturalWidth(cast(uint) i);

    surfaceW = resolveRoot(tree.rootNode.width, natW[tree.root], c.maxW);
    allocWidth(tree.root, surfaceW);

    foreach (i; 0 .. n)
        natH[i] = naturalHeight(cast(uint) i);

    place(tree.root, Point(0, 0),
        resolveRoot(tree.rootNode.height, natH[tree.root], c.maxH));

    // -- overlays: placed against their anchors, after the flow ----------------
    // Tree order, so an overlay nested in another is placed once the one it
    // hangs off has its rect. The boundary is the surface — the root's frame.

    void float_(uint parent, uint ci, in Rect clip)
    {
        const spec = tree.nodes[ci].overlay;
        const pr = frames[parent].rect;
        const anchor = spec.hasAnchor
            ? Rect(pr.x + spec.anchor.x, pr.y + spec.anchor.y, spec.anchor.width, spec.anchor.height)
            : pr;
        const boundary = frames[tree.root].rect;
        Rect at;
        if (spec.cover)
        {
            at = anchor;
            frames[ci].overlaySide = spec.side;
            frames[ci].overlayHidden = anchor.intersection(clip).empty && !anchor.empty;
        }
        else
        {
            const h = resolveAgainst(tree.nodes[ci].height, natH[ci], boundary.height);
            const g = solvePlacement(PlaceRequest(anchor: anchor, content: Size(alloW[ci], h),
                side: spec.side, alignment: spec.alignment, gap: spec.gap, shift: spec.shift,
                adjust: spec.adjust, flipRule: spec.flipRule,
                arrow: tree.nodes[ci].decoration.arrow, anchorClip: clip), boundary);
            at = g.rect;
            frames[ci].overlayHidden = g.anchorHidden;
            frames[ci].overlayRefused = g.verdict == PlaceVerdict.refused;
            frames[ci].overlaySide = g.side;
            if (g.hasArrow)
                frames[ci].overlayArrow = g.arrow;
        }
        // A resize narrows the box; its content keeps the width it was laid
        // out at and its clip, if any, cuts it.
        if (at.width < alloW[ci])
            alloW[ci] = at.width;
        place(ci, at.origin, at.height);
    }

    // `clip` is the clip the node's children paint under — the one an
    // overlay's anchor is seen through, and what says it scrolled away.
    void floatAll(uint idx, in Rect clip)
    {
        const childClip = childClipOf(tree.nodes[idx], frames[idx].rect, clip);
        foreach (ci; tree.nodes[idx].children)
        {
            if (floats(tree, ci))
            {
                float_(idx, ci, childClip);
                floatAll(ci, unclipped());
            }
            else
                floatAll(ci, childClip);
        }
    }
    floatAll(tree.root, unclipped());
    // Commit once, outside the no-allocation paint/hit paths. A viewport keeps
    // the complete logical width for scrolling; uncontained rows fit the frame
    // through the same base projection used by string/widget table fields.
    void commitPaint(uint idx, bool overflowX)
    {
        ref const node = tree.nodes[idx];
        if (node.kind == WidgetKind.rich)
        {
            const inner = frames[idx].rect.deflate(node.padding);
            frames[idx].paintSpanLines = fitSpanMetrics(tm, frames[idx].spanLines,
                cast(size_t)(inner.width > 0 ? inner.width : 0), node.hangIndent,
                node.textStyle, !(overflowX || node.scrollsX), inCells(tm, node));
        }
        foreach (child; node.children)
            commitPaint(child, !floats(tree, child)
                && (overflowX || node.scrollsX || clipsX(node)));
    }
    commitPaint(tree.root, false);


    return frames;
}

private int absInt(int v) nothrow @nogc pure => v < 0 ? -v : v;

/// "No clip yet": a practically-infinite rectangle.
Rect unclipped() pure nothrow @nogc
    => Rect(int.min / 2, int.min / 2, int.max, int.max);

/**
Whether `node`'s children paint (and hit-test) inside its padded content box
on the x / y axis: where it sets `clipX`/`clipY` (`LAY7`), and where it draws
a border side across that axis (`LAY15`).

A border is the edge of the box the eye reads, so what is inside must stay
inside. Layout lets a row's spans overflow the frame it was given (a content
line, scrolled by an enclosing clip) — without this, a tree row in a bordered
panel ran straight through the panel's right edge. The clip is the padded box,
not the box inside the border: a pane with no padding on its bordered side
keeps whatever it deliberately puts in that column (the gallery sidebar's bar).
*/
bool clipsX(in Widget node) pure nothrow @nogc
    => node.clipX || (node.decoration.borderStyle != BorderStyle.none
        && (node.decoration.borderWidth.left || node.decoration.borderWidth.right));

/// ditto
bool clipsY(in Widget node) pure nothrow @nogc
    => node.clipY || (node.decoration.borderStyle != BorderStyle.none
        && (node.decoration.borderWidth.top || node.decoration.borderWidth.bottom));

/// The effective clip a node's children paint (and hit-test) under: the
/// ancestor `clip`, narrowed on each axis this node clips to its padded
/// content box ($(LREF clipsX), `LAY7`/`LAY15`). Shared by the display list's
/// scissor emission and the hit-target extraction, so painting and hit
/// testing can never disagree about visibility.
Rect childClipOf(in Widget node, in Rect rect, in Rect clip) pure nothrow @nogc
{
    const cx = clipsX(node);
    const cy = clipsY(node);
    if (!cx && !cy)
        return clip;
    const box_ = rect.deflate(node.padding);
    Rect mine = clip;
    if (cx)
    {
        mine.origin.x = box_.x;
        mine.size.width = box_.width;
    }
    if (cy)
    {
        mine.origin.y = box_.y;
        mine.size.height = box_.height;
    }
    return clip.intersection(mine);
}

/**
What a node's children are culled and hit-tested against, in their own
(unshifted) cells: $(LREF childClipOf), grown by one cell on the trailing edge
for a positive fraction, or the leading edge for a negative fraction (`LAY7`). Content painted
`childOffsetFrac` further along shows part of the cell past the clip's end, so
that row (the N+1th) must still be emitted. The scissor itself stays
$(LREF childClipOf).
*/
Rect cullClipOf(in Widget node, in Rect rect, in Rect clip) pure nothrow @nogc
{
    auto c = childClipOf(node, rect, clip);
    if (c.empty)
        return c;
    // A viewport whose fraction a painter sets (`shiftBracket`) may show
    // one at any frame, so its trailing row always stays.
    if ((node.childOffsetFracX > 0 || node.shiftBracket) && clipsX(node))
        c.size.width = c.width + 1;
    if ((node.childOffsetFracY > 0 || node.shiftBracket) && clipsY(node))
        c.size.height = c.height + 1;
    if (node.childOffsetFracX < 0 && clipsX(node))
    {
        c.origin.x -= 1;
        c.size.width += 1;
    }
    if (node.childOffsetFracY < 0 && clipsY(node))
    {
        c.origin.y -= 1;
        c.size.height += 1;
    }
    return c;
}

/// A store keeps one block of frames across calls, and every call lays out
/// as a fresh one would.
@("ui.layout.LayoutStore.reusesItsFrames")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    auto a = Builder();
    const wrapped = a.add(Widget(kind: WidgetKind.text, text: "one two three four", wrap: TextWrap.greedy));
    const plain = a.add(Widget(kind: WidgetKind.text, text: "five"));
    auto big = a.finish(a.container(WidgetKind.column, [wrapped, plain]));
    auto b = Builder();
    const lone = b.add(Widget(kind: WidgetKind.text, text: "six"));
    auto small = b.finish(b.container(WidgetKind.column, [lone]));

    LayoutStore store;
    const first = layout(big, Constraints(maxW: 8), CellMeasure.init, store);
    assert(first == layout(big, Constraints(maxW: 8)));
    const block = &first[0];
    const second = layout(small, Constraints(maxW: 8), CellMeasure.init, store);
    assert(&second[0] is block, "the same block");
    assert(second == layout(small, Constraints(maxW: 8)), "nothing left from the first");
}

@("ui.layout.cullClipOf.keepsTheRowAFractionReveals")
@safe pure nothrow @nogc
unittest
{
    Widget w = Widget(kind: WidgetKind.column, clipY: true);
    const rect = Rect(0, 2, 10, 5);
    assert(cullClipOf(w, rect, unclipped()) == childClipOf(w, rect, unclipped()));
    w.childOffsetFracY = 0.5;
    const grown = cullClipOf(w, rect, unclipped());
    assert(grown.y == 2 && grown.height == 6);
    // An axis the node does not clip has no edge to grow.
    w.childOffsetFracX = 0.5;
    assert(cullClipOf(w, rect, unclipped()).width == unclipped().width);
}

/**
Serializes a laid-out tree to `w`, one depth-indented line per node — kind,
resolved rectangle, slot, and the payload/flags that explain a layout at a
glance (`LAY12`; the tiling-WM catalog calls an introspectable tree the
highest-leverage layout-debugging investment):

---
column 11×2 @(0,0)
    text 5×1 @(0,0) "short"
    text 11×1 @(0,1) "much longer"
---
*/
void dumpTree(Writer)(ref Writer w, in WidgetTree tree, in Frame[] frames)
{
    import std.conv : to;
    import std.range.primitives : put;
    import sparkles.base.text.writers : writeInteger;
    import sparkles.ui.style : Slot;

    void num(int v)
    {
        if (v < 0)
        {
            put(w, '-');
            v = -v;
        }
        writeInteger(w, cast(uint) v);
    }

    void rec(uint idx, int depth)
    {
        const node = tree.nodes[idx];
        const r = frames[idx].rect;
        foreach (_; 0 .. depth * 4)
            put(w, ' ');
        put(w, node.kind.to!string);
        put(w, ' ');
        num(r.width);
        put(w, '×');
        num(r.height);
        put(w, " @(");
        num(r.x);
        put(w, ',');
        num(r.y);
        put(w, ')');
        if (node.slot != Slot.inherit)
        {
            put(w, " slot=");
            put(w, node.slot.to!string);
        }
        if (node.visibility != Visibility.visible)
        {
            put(w, ' ');
            put(w, node.visibility.to!string);
        }
        if (node.clipX || node.clipY)
        {
            put(w, " clip=");
            if (node.clipX)
                put(w, 'x');
            if (node.clipY)
                put(w, 'y');
        }
        if (frames[idx].lines.length > 1)
        {
            put(w, " lines=");
            writeInteger(w, frames[idx].lines.length);
        }
        if (node.kind == WidgetKind.text)
        {
            put(w, " \"");
            const t = node.text;
            size_t cut = t.length <= 32 ? t.length : 32;
            while (cut < t.length && cut > 0 && (t[cut] & 0xC0) == 0x80)
                cut--; // don't split a codepoint
            put(w, t[0 .. cut]);
            if (cut < t.length)
                put(w, "…");
            put(w, '"');
        }
        put(w, '\n');
        foreach (ci; node.children)
            rec(ci, depth + 1);
    }

    rec(tree.root, 0);
}

/// ditto
string dumpTree(in WidgetTree tree, in Frame[] frames)
{
    import std.array : appender;

    auto w = appender!string;
    dumpTree(w, tree, frames);
    return w[];
}

// In every build: `display_list`'s tests use it too, and a dependent's
// `-unittest` compile must see what the library has (build-graph BGV4).

// A measurer for a target with an interface face (design-system `GLY10`):
// a `ui` run is twice as wide as the cell measure, and a title takes two
// rows. Everything else measures as cells.
struct StyledMeasure
{
    int width(scope const(char)[] s) const pure nothrow @nogc
        => cast(int) visibleWidth(s);

    int width(scope const(char)[] s, in TextStyle st) const pure nothrow @nogc
        => st.fontRole == FontRole.ui ? 2 * cast(int) visibleWidth(s) : cast(int) visibleWidth(s);

    int rows(in TextStyle st) const pure nothrow @nogc
        => st.fontRole == FontRole.ui && st.typeStep == TypeStep.title ? 2 : 1;
}

@("ui.layout.styledMeasure.uiRunsTakeTheirWidthAndRows")
@safe unittest
{
    import sparkles.ui.style : FontRole, TypeStep;
    import sparkles.ui.widget : Builder;

    static assert(isStyledTextMeasure!StyledMeasure);
    static assert(!isStyledTextMeasure!CellMeasure);

    auto b = Builder();
    const title = b.add(Widget(kind: WidgetKind.text, text: "Logs",
        textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.title)));
    const mono = b.add(Widget(kind: WidgetKind.text, text: "ab"));
    const col = b.container(WidgetKind.column, [title, mono]);
    auto tree = b.finish(col);

    auto frames = layout(tree, Constraints.init, StyledMeasure());
    assert(frames[title].rect == Rect(0, 0, 8, 2), "4 letters at 2 cells, 2 rows");
    assert(frames[title].lineRows == 2);
    assert(frames[mono].rect == Rect(0, 2, 2, 1));
    assert(frames[mono].lineRows == 1);

    // On a cell target the same tree keeps one row a line, one cell a letter.
    auto cells = layout(tree);
    assert(cells[title].rect == Rect(0, 0, 4, 1) && cells[title].lineRows == 1);
}

/// A run in the cell font of a host that sets prose is as wide as its cells:
/// laying out a wide table's row asks the host nothing.
@("ui.layout.DelegateMeasure.cellRunsAskTheHostNothing")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    size_t asked;
    DelegateMeasure m;
    m.styledWidth = (scope const(char)[] s, in TextStyle) { ++asked; return cast(int) visibleWidth(s); };
    m.paragraphs = new class Paragraphs
    {
        import sparkles.ui.canvas : GlyphLine;
        import sparkles.ui.paragraph : ParagraphCluster;

        const(ParagraphId)[] prepare(in WidgetTree tree) => new ParagraphId[tree.nodes.length];
        int naturalCells(ParagraphId) => 0;
        int rows(ParagraphId, int) => 0;
        void eachRun(ParagraphId, int, int, Align, scope void delegate(size_t, in GlyphLine) @safe) {}
        void eachMark(ParagraphId, int, int, Align, size_t, size_t, size_t, scope void delegate(in GlyphLine) @safe) {}
        void eachCluster(ParagraphId, int, int, Align, scope void delegate(in ParagraphCluster) @safe) {}
        bool keep(ParagraphId) => true;
    };
    foreach (wrap; [TextWrap.none, TextWrap.greedy])
    {
        auto b = Builder();
        b.add(Widget(kind: WidgetKind.rich, wrap: wrap, spans: [TextSpan("│ naïve │ 日本語"),
            TextSpan(" cell │", textStyle: TextStyle(bold: true))]));
        auto tree = b.finish(0);
        const shaped = layout(tree, Constraints(maxW: 12), m);
        const cells = layout(tree, Constraints(maxW: 12));
        assert(asked == 0);
        assert(shaped[0].rect == cells[0].rect);
        assert(shaped[0].paintSpanLines.length == cells[0].paintSpanLines.length);
        foreach (li, line; cells[0].paintSpanLines)
            foreach (i, ref span; line)
            {
                ref const other = shaped[0].paintSpanLines[li][i];
                assert(other.text == span.text && spanPaintAdvance(other) == spanPaintAdvance(span));
            }
    }
}

@("ui.layout.styledMeasure.richLineIsItsTallestSpan")
@safe unittest
{
    import sparkles.ui.style : FontRole, TypeStep;
    import sparkles.ui.widget : Builder;
    import sparkles.ui.wrap : TextSpan;

    auto b = Builder();
    auto spans = [
        TextSpan(text: "Font", textStyle: TextStyle(fontRole: FontRole.ui,
            typeStep: TypeStep.title)),
        TextSpan(text: " ●"),
    ];
    const r = b.add(Widget(kind: WidgetKind.rich, spans: spans));
    auto tree = b.finish(r);

    auto frames = layout(tree, Constraints.init, StyledMeasure());
    assert(frames[r].rect == Rect(0, 0, 8 + 2, 2));
    assert(frames[r].lineRows == 2);
}

@("ui.layout.styledMeasure.commitFitsWholeClustersWithFullRunRounding")
@safe unittest
{
    import sparkles.ui.style : FontRole, TypeStep;
    import sparkles.ui.widget : Builder;
    import sparkles.base.text.wrap_plan : ProvenanceKind;

    struct FractionalMeasure
    {
        int width(scope const(char)[] s) const pure nothrow @nogc
            => cast(int) visibleWidth(s);
        int width(scope const(char)[] s, in TextStyle st) const pure nothrow @nogc
            => st.fontRole == FontRole.ui
                ? (cast(int) visibleWidth(s) + 1) / 2 : cast(int) visibleWidth(s);
        int rows(in TextStyle st) const pure nothrow @nogc
            => st.typeStep == TypeStep.title ? 2 : 1;
        Cursor brushMetrics(in TextStyle st) const pure nothrow @nogc
            => Cursor(st.fontRole == FontRole.ui);
        struct Cursor
        {
            bool ui;
            int cells;
            int append(scope const(char)[] s) pure nothrow @nogc
            {
                cells += cast(int) visibleWidth(s);
                return ui ? (cells + 1) / 2 : cells;
            }
        }
    }
    auto b = Builder();
    const rich = b.add(Widget(kind: WidgetKind.rich,
        spans: [TextSpan("e", srcStart: 0, srcEnd: 1),
            TextSpan("\u0301abcd", srcStart: 1, srcEnd: 7)],
        textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.title),
        width: SizeSpec.fixed(2)));
    const frames = layout(b.finish(rich), Constraints.init, FractionalMeasure());
    assert(frames[rich].rect == Rect(0, 0, 2, 2));
    assert(spanLineWidth(frames[rich].spanLines[0]) == 5,
        "logical terminal advances remain independent of the target face");
    long advance;
    string visible;
    bool omitted;
    foreach (ref const span; frames[rich].paintSpanLines[0])
    {
        advance += spanPaintAdvance(span);
        visible ~= span.clusterText;
        omitted |= span.projectionRelation == ProvenanceKind.omission;
    }
    assert(advance == 2 && visible == "e\u0301abc" && omitted,
        "fit uses full-run rounding and never splits a cross-span grapheme");
}

@("ui.layout.styledMeasure.decreasingPrefixesKeepFinalExtentAndWholeClusterFit")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    struct NonmonotoneMeasure
    {
        int width(scope const(char)[] s) const pure nothrow @nogc
            => cast(int) visibleWidth(s);
        int width(scope const(char)[] s, in TextStyle st) const pure nothrow @nogc
            => s.length == 1 ? 4 : s.length == 2 ? 1 : cast(int) s.length;
        int rows(in TextStyle st) const pure nothrow @nogc => 1;
    }
    auto b = Builder();
    const full = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("abc")]));
    const fitted = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("abc")],
        width: SizeSpec.fixed(1)));
    const root = b.container(WidgetKind.column, [full, fitted]);
    const frames = layout(b.finish(root), Constraints.init, NonmonotoneMeasure());
    assert(frames[full].rect.width == 3,
        "a wider intermediate prefix must not inflate the complete run extent");
    long fullAdvance, fittedAdvance;
    foreach (ref const span; frames[full].paintSpanLines[0])
        fullAdvance += spanPaintAdvance(span);
    string visible;
    foreach (ref const span; frames[fitted].paintSpanLines[0])
    {
        fittedAdvance += spanPaintAdvance(span);
        visible ~= span.clusterText;
    }
    assert(fullAdvance == 3 && fittedAdvance == 1 && visible == "ab",
        "backwards movement is distributed without crashing or cutting a cluster");
}

@("ui.layout.styledMeasure.rejectsNegativeExtent")
@safe unittest
{
    import std.exception : assertThrown;
    import sparkles.ui.widget : Builder;
    struct InvalidMeasure
    {
        int width(scope const(char)[] s) const pure nothrow @nogc => 1;
        int width(scope const(char)[] s, in TextStyle st) const pure nothrow @nogc => -1;
        int rows(in TextStyle st) const pure nothrow @nogc => 1;
    }
    auto b = Builder();
    const rich = b.add(Widget(kind: WidgetKind.rich, spans: [TextSpan("x")]));
    assertThrown!Exception(layout(b.finish(rich), Constraints.init, InvalidMeasure()));
}

@("ui.layout.rowFlowWithGap")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // Two text runs in a row with a 1-cell gap.
    auto b = Builder();
    const a0 = b.add(Widget(kind: WidgetKind.text, text: "abc")); // 3×1
    const a1 = b.add(Widget(kind: WidgetKind.text, text: "de"));  // 2×1
    const row = b.container(WidgetKind.row, [a0, a1], gap: 1);
    auto tree = b.finish(row);

    auto frames = layout(tree);
    assert(frames[row].rect == Rect(0, 0, 6, 1)); // 3 + 1 gap + 2
    assert(frames[a0].rect == Rect(0, 0, 3, 1));
    assert(frames[a1].rect == Rect(4, 0, 2, 1));  // after 3 + gap 1
}

@("ui.layout.columnFlowWidestWins")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    auto b = Builder();
    const r0 = b.add(Widget(kind: WidgetKind.text, text: "short"));       // 5×1
    const r1 = b.add(Widget(kind: WidgetKind.text, text: "much longer")); // 11×1
    const col = b.container(WidgetKind.column, [r0, r1]);
    auto tree = b.finish(col);

    auto frames = layout(tree);
    assert(frames[col].rect == Rect(0, 0, 11, 2)); // widest child, stacked heights
    assert(frames[r0].rect == Rect(0, 0, 5, 1));
    assert(frames[r1].rect == Rect(0, 1, 11, 1));  // second row below the first
}

@("ui.layout.columnStretchWidensChild")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // A narrow `stretch` row above a wide row in a column: the narrow one widens to
    // the column's content width (so its border/background spans full-width), while
    // its own descendants stay left-aligned.
    auto b = Builder();
    const narrow = b.add(Widget(kind: WidgetKind.text, text: "ab")); // 2×1
    Widget stretchRow = Widget(kind: WidgetKind.column, children: [narrow], stretch: true);
    const sec = b.add(stretchRow);
    const wide = b.add(Widget(kind: WidgetKind.text, text: "wide content")); // 12×1
    const col = b.container(WidgetKind.column, [sec, wide]);
    auto tree = b.finish(col);

    auto frames = layout(tree);
    assert(frames[col].rect.width == 12);
    assert(frames[sec].rect.width == 12); // stretched from its intrinsic 2 to the column width
    assert(frames[narrow].rect.width == 2); // the descendant keeps its own width, left-aligned
}

@("ui.layout.panelPadding")
@safe unittest
{
    import sparkles.ui.widget : Builder;
    import sparkles.ui.style : Slot;

    auto b = Builder();
    const t = b.add(Widget(kind: WidgetKind.text, text: "hello")); // 5×1
    const panel = b.container(WidgetKind.popup, [t],
        slot: Slot.surface, padding: Insets.all(1), paintBackground: true);
    auto tree = b.finish(panel);

    auto frames = layout(tree);
    // Popup grows by padding on all sides: 5+2 × 1+2.
    assert(frames[panel].rect == Rect(0, 0, 7, 3));
    // Child sits at the padded content origin.
    assert(frames[t].rect == Rect(1, 1, 5, 1));
}

@("ui.layout.growDistributionIsIntegerExact")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // Three equal growers in a 10-cell row: 10 = 3+3+3 with the 1 leftover cell
    // handed to the first grower — 4, 3, 3. The parts always sum to the whole.
    auto b = Builder();
    const g0 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    const g1 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    const g2 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    Widget rowW = Widget(kind: WidgetKind.row, children: [g0, g1, g2],
        width: SizeSpec.fixed(10), height: SizeSpec.fixed(1));
    const row = b.add(rowW);
    auto tree = b.finish(row);

    auto frames = layout(tree);
    assert(frames[g0].rect.width == 4);
    assert(frames[g1].rect.width == 3);
    assert(frames[g2].rect.width == 3);
    assert(frames[g0].rect.x == 0 && frames[g1].rect.x == 4 && frames[g2].rect.x == 7);

    // The exactness property at every width: the parts sum to the whole.
    foreach (w; 1 .. 32)
    {
        auto b2 = Builder();
        const c0 = b2.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow(2)));
        const c1 = b2.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow(3)));
        const c2 = b2.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
        Widget r = Widget(kind: WidgetKind.row, children: [c0, c1, c2],
            width: SizeSpec.fixed(w));
        const ri = b2.add(r);
        auto fr = layout(b2.finish(ri));
        assert(fr[c0].rect.width + fr[c1].rect.width + fr[c2].rect.width == w);
    }
}

@("ui.layout.growSharesLeftoverAfterFixedContent")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // A text label and a grower in a 20-cell row: the grower takes exactly the
    // leftover (20 - 5 - 1 gap = 14).
    auto b = Builder();
    const label = b.add(Widget(kind: WidgetKind.text, text: "hello")); // 5×1
    const fill = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    Widget rowW = Widget(kind: WidgetKind.row, children: [label, fill],
        width: SizeSpec.fixed(20), gap: 1);
    const row = b.add(rowW);
    auto tree = b.finish(row);

    auto frames = layout(tree);
    assert(frames[label].rect == Rect(0, 0, 5, 1));
    assert(frames[fill].rect.x == 6 && frames[fill].rect.width == 14);
}

@("ui.layout.percentOfParentContent")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // percent resolves against the parent's *content* extent (after padding).
    auto b = Builder();
    const half = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.percent(50)));
    Widget colW = Widget(kind: WidgetKind.column, children: [half],
        width: SizeSpec.fixed(22), padding: Insets.symmetric(0, 1));
    const col = b.add(colW);
    auto tree = b.finish(col);

    auto frames = layout(tree);
    assert(frames[col].rect.width == 22);
    assert(frames[half].rect.width == 10); // 50% of 22 - 2 padding = 20
    assert(frames[half].rect.x == 1);      // at the padded content origin
}

@("ui.layout.rootConstraintsBoundFitAndFillGrow")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // A fit column wider than the viewport clamps to it; a grow child fills it.
    auto b = Builder();
    const wide = b.add(Widget(kind: WidgetKind.text,
        text: "this text is much wider than the viewport"));
    const bar = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.grow()));
    const col = b.container(WidgetKind.column, [wide, bar]);
    auto tree = b.finish(col);

    auto frames = layout(tree, Constraints(maxW: 10));
    assert(frames[col].rect.width == 10);  // fit clamped by the viewport
    assert(frames[bar].rect.width == 10);  // grow fills the column's content
    // The overlong text is allocated the content width (clipping is paint's job).
    assert(frames[wide].rect.width == 10);
}

@("ui.layout.overflowShrinksProportionallyToSlack")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // Two fit texts (8 + 6 = 14) in a 10-cell row: the 4-cell deficit is
    // reclaimed in proportion to slack above min — and the parts still sum to
    // the whole. A `min` clamp is honored: a child at min gives nothing more.
    auto b = Builder();
    const t0 = b.add(Widget(kind: WidgetKind.text, text: "eight!!!"));  // 8×1
    Widget keep = Widget(kind: WidgetKind.text, text: "sixsix");        // 6×1
    keep.width.min = 6;                                                 // incompressible
    const t1 = b.add(keep);
    Widget rowW = Widget(kind: WidgetKind.row, children: [t0, t1],
        width: SizeSpec.fixed(10));
    const row = b.add(rowW);
    auto tree = b.finish(row);

    auto frames = layout(tree);
    assert(frames[t1].rect.width == 6);                     // held at min
    assert(frames[t0].rect.width == 4);                     // absorbed the deficit
    assert(frames[t0].rect.width + frames[t1].rect.width == 10);
}


@("ui.layout.rigidKeepsItsContentWidth")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // A rigid fit child keeps its content's width in a crowded row; the other
    // child absorbs the whole deficit — without a `min` spelled in cells.
    auto b = Builder();
    const t0 = b.add(Widget(kind: WidgetKind.text, text: "eight!!!"));
    const t1 = b.add(Widget(kind: WidgetKind.text, text: "sixsix", width: SizeSpec.rigid_));
    const row = b.add(Widget(kind: WidgetKind.row, children: [t0, t1],
        width: SizeSpec.fixed(10)));
    auto tree = b.finish(row);

    auto frames = layout(tree);
    assert(frames[t1].rect.width == 6);
    assert(frames[t0].rect.width == 4);
}
@("ui.layout.wrappingTextReportsItsLineCount")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // A wrapping run in a 10-column viewport: the height-for-width pass breaks
    // it and the frame carries both the line count and the line slices.
    auto b = Builder();
    Widget para = Widget(kind: WidgetKind.text,
        text: "the quick brown fox", wrap: TextWrap.greedy);
    const t = b.add(para);
    const col = b.container(WidgetKind.column, [t]);
    auto tree = b.finish(col);

    auto frames = layout(tree, Constraints(maxW: 10));
    assert(frames[t].lines == ["the quick", "brown fox"]);
    assert(frames[t].rect == Rect(0, 0, 10, 2));  // two rows tall
    assert(frames[col].rect.height == 2);         // the container grew with it

    // Unconstrained, the same tree stays a single line.
    auto loose = layout(tree);
    assert(loose[t].lines == ["the quick brown fox"]);
    assert(loose[t].rect == Rect(0, 0, 19, 1));
}

@("ui.layout.alignmentOffsetsWithinTheBand")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // A 1-cell glyph centered in a 3-row row band, and a short text
    // right-aligned in a 12-cell column.
    auto b = Builder();
    const tall = b.add(Widget(kind: WidgetKind.box,
        width: SizeSpec.fixed(1), height: SizeSpec.fixed(3)));
    const dot = b.add(Widget(kind: WidgetKind.glyph, glyph: '•'));
    Widget rowW = Widget(kind: WidgetKind.row, children: [tall, dot],
        alignY: Align.center);
    const row = b.add(rowW);
    auto tree = b.finish(row);

    auto frames = layout(tree);
    assert(frames[row].rect.height == 3);
    assert(frames[dot].rect == Rect(1, 1, 1, 1)); // centered in the 3-row band

    auto b2 = Builder();
    const t = b2.add(Widget(kind: WidgetKind.text, text: "end"));
    Widget colW = Widget(kind: WidgetKind.column, children: [t],
        width: SizeSpec.fixed(12), alignX: Align.end);
    const col = b2.add(colW);
    auto fr2 = layout(b2.finish(col));
    assert(fr2[t].rect == Rect(9, 0, 3, 1)); // flush right in 12 cells
}

@("ui.layout.mainAxisAlignmentShiftsTheRun")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // Two 2-cell boxes centered in a 10-cell row: the 4-cell leftover splits
    // around the run (integer floor: offset 2).
    auto b = Builder();
    const c0 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.fixed(2)));
    const c1 = b.add(Widget(kind: WidgetKind.box, width: SizeSpec.fixed(2)));
    Widget rowW = Widget(kind: WidgetKind.row, children: [c0, c1],
        width: SizeSpec.fixed(10), gap: 1, alignX: Align.center);
    const row = b.add(rowW);
    auto frames = layout(b.finish(row));
    assert(frames[c0].rect.x == 2 && frames[c1].rect.x == 5);
}

@("ui.layout.visibilityTriState")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    // hidden keeps its space; collapsed leaves the flow (including its gap).
    auto b = Builder();
    const a0 = b.add(Widget(kind: WidgetKind.text, text: "aa"));
    Widget hid = Widget(kind: WidgetKind.text, text: "bb",
        visibility: Visibility.hidden);
    const a1 = b.add(hid);
    Widget gone = Widget(kind: WidgetKind.text, text: "cc",
        visibility: Visibility.collapsed);
    const a2 = b.add(gone);
    const a3 = b.add(Widget(kind: WidgetKind.text, text: "dd"));
    const row = b.container(WidgetKind.row, [a0, a1, a2, a3], gap: 1);
    auto tree = b.finish(row);

    auto frames = layout(tree);
    // aa | (hidden bb) | dd — the collapsed cc contributes no width and no gap.
    assert(frames[row].rect.width == 8); // 2+1+2+1+2
    assert(frames[a1].rect == Rect(3, 0, 2, 1)); // hidden still occupies space
    assert(frames[a2].rect.size == Size(0, 0));  // collapsed has no extent
    assert(frames[a3].rect.x == 6);

    // The display list paints neither the hidden nor the collapsed run.
    import sparkles.ui.display_list : buildDisplayList;
    import sparkles.ui.style : defaultTwoslashPalette;
    import sparkles.base.term_color : RgbColor;

    auto ops = buildDisplayList(tree, frames, defaultTwoslashPalette(),
        RgbColor(0, 0, 0), RgbColor(255, 255, 255));
    assert(ops.length == 2);
    assert(ops[0].text == "aa" && ops[1].text == "dd");
}

@("ui.layout.dumpTreeReadsAtAGlance")
@safe unittest
{
    import sparkles.ui.widget : Builder;

    auto b = Builder();
    const r0 = b.add(Widget(kind: WidgetKind.text, text: "short"));
    const r1 = b.add(Widget(kind: WidgetKind.text, text: "much longer"));
    const col = b.container(WidgetKind.column, [r0, r1]);
    auto tree = b.finish(col);
    auto frames = layout(tree);

    assert(dumpTree(tree, frames) ==
        "column 11×2 @(0,0)\n" ~
        "    text 5×1 @(0,0) \"short\"\n" ~
        "    text 11×1 @(0,1) \"much longer\"\n");
}

/// Hanging indentation contributes to the natural width of continuation lines.
@("ui.layout.wrappingAsciiRichRunKeepsHangingIndent")
@safe unittest
{
    import sparkles.ui.widget : Builder, TextSpan;
    import sparkles.ui.wrap : explodeRuns;

    auto b = Builder();
    const t = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy,
        spans: [TextSpan("a\nbbbb")], hangIndent: 3));
    const tree = b.finish(t);
    const frames = layout(tree);

    assert(frames[t].rect.width == 7);
    assert(frames[t].paintSpanLines.length == 2);
    // One run of four clusters; split back, a span per cluster.
    const continuation = explodeRuns(frames[t].paintSpanLines[1]);
    assert(continuation.length == 4);
    foreach (ref const span; continuation)
        assert(span.text == "b" && span.cellAdvance == 1);
}

/// Natural width joins spans, indents only continuations, and counts empty lines.
@("ui.layout.wrappingAsciiRichRunHangingIndentWidthCases")
@safe unittest
{
    import sparkles.ui.widget : Builder, TextSpan;

    struct Case
    {
        TextSpan[] spans;
        int indent, width;
    }
    const cases = [
        Case([TextSpan("a\n"), TextSpan("bb"), TextSpan("bb")], 3, 7),
        Case([TextSpan("a"), TextSpan("\n"), TextSpan("bbbb")], 3, 7),
        Case([TextSpan("a\nbbbb")], 0, 4),
        Case([TextSpan("abcdefgh\nb")], 3, 8),
        Case([TextSpan("a\n")], 3, 3),
        Case([TextSpan("abcd")], 3, 4),
    ];
    foreach (ref const c; cases)
    {
        auto b = Builder();
        const t = b.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy,
            spans: c.spans.dup, hangIndent: c.indent));
        const tree = b.finish(t);
        const frames = layout(tree);
        assert(frames[t].rect.width == c.width);
    }
}

@("ui.layout.wrappingRichRunReportsItsLineCount")
@safe unittest
{
    import sparkles.ui.widget : Builder, TextSpan;

    // A styled run with an unbreakable pill, wrapped by the engine itself —
    // the WGT6 + LAY10 composition that retires view-side word packing.
    auto b = Builder();
    Widget para = Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy, spans: [
        TextSpan("use the "),
        TextSpan("run", noBreak: true),
        TextSpan(" helper today"),
    ]);
    para.width.max = 14; // a style metric, not a packing loop
    const t = b.add(para);
    auto tree = b.finish(t);

    auto frames = layout(tree);
    assert(frames[t].rect.height == 2);
    assert(frames[t].spanLines.length == 2);
}

@("ui.layout.cellRowsAreSharedNotCopied")
@safe unittest
{
    import sparkles.ui.widget : Builder, TextSpan;

    // A code line: unwrapped, scrolled sideways rather than clipped. Measuring
    // in cells reads its rows and never commits into them, so laying the same
    // spans out again (a gutter pass, then the final one; every resize) reuses
    // the planned rows, and painting reuses the laid-out ones.
    auto b = Builder();
    Widget line = Widget(kind: WidgetKind.rich, wrap: TextWrap.none,
        spans: [TextSpan("int x = 1;", srcStart: 0, srcEnd: 10)]);
    line.scrollsX = true;
    const t = b.add(line);
    const tree = b.finish(t);

    const first = layout(tree, Constraints(maxW: 40));
    const second = layout(tree, Constraints(maxW: 7));
    assert(first[t].spanLines.length == 1);
    assert(first[t].spanLines[0] is second[t].spanLines[0], "planned once");
    assert(first[t].paintSpanLines[0] is first[t].spanLines[0], "painted as laid out");
    assert(spanLineWidth(second[t].paintSpanLines[0]) == 10, "unclipped, so whole");
}

@("ui.layout.styledMeasure.proseFitsTheWidthItMeasures")
@safe unittest
{
    import sparkles.ui.style : FontRole;
    import sparkles.ui.widget : Builder;
    import sparkles.ui.wrap : TextSpan, TextWrap;

    // A face that rounds each measured run up to whole cells: a line of
    // prose measures as one run, so its words are not each rounded up. Laid
    // out at the width it measured, it must fit on one line: the wrap and
    // the measure agree on what one run is (`GLY10`). A space the collapse
    // left as it was is the source's own byte, so it does not split the run.
    struct HalfWidth
    {
        enum bool monotonePrefixes = true;
        int width(scope const(char)[] s) const pure nothrow @nogc
            => cast(int) visibleWidth(s);
        int width(scope const(char)[] s, in TextStyle st) const pure nothrow @nogc
            => st.fontRole == FontRole.body
                ? (cast(int) visibleWidth(s) + 1) / 2 : cast(int) visibleWidth(s);
        int rows(in TextStyle) const pure nothrow @nogc => 1;
    }
    auto b = Builder();
    const st = TextStyle(fontRole: FontRole.body);
    auto w = Widget(kind: WidgetKind.rich,
        spans: [TextSpan("Doubles a number, the ddoc travels into the hover popup.", textStyle: st)],
        textStyle: st, wrap: TextWrap.greedy);
    w.width.max = 56;
    const rich = b.add(w);
    const frames = layout(b.finish(b.container(WidgetKind.column, [rich])),
        Constraints.init, HalfWidth());
    assert(frames[rich].rect.width == 28, "56 characters at half a cell each");
    assert(frames[rich].spanLines.length == 1, "and they fit the width they measured");
}

@("ui.layout.paragraphs.areMeasuredByTheirHost")
@safe unittest
{
    import sparkles.ui.canvas : GlyphLine;
    import sparkles.ui.paragraph : ParagraphCluster;
    import sparkles.ui.widget : Builder;

    // A host that sets every wrapping text itself: half a cell a byte, two
    // rows a line.
    static final class Host : Paragraphs
    {
        const(char)[][] texts;
        ParagraphId[] ids;
        size_t prepared;
        const(ParagraphId)[] prepare(in WidgetTree tree)
        {
            ++prepared;
            ids = new ParagraphId[tree.nodes.length];
            texts = new const(char)[][tree.nodes.length];
            foreach (i, ref n; tree.nodes)
                if (n.kind == WidgetKind.text && n.wrap != TextWrap.none)
                {
                    ids[i] = ParagraphId(cast(uint) i, 1);
                    texts[i] = n.text.idup;
                }
            return ids;
        }
        int naturalCells(ParagraphId id) => cast(int)(texts[id.slot].length + 1) / 2;
        int rows(ParagraphId id, int cells)
            => 2 * (cells > 0 ? (naturalCells(id) + cells - 1) / cells : 1);
        void eachRun(ParagraphId, int, int, Align, scope void delegate(size_t, in GlyphLine) @safe) {}
        void eachCluster(ParagraphId, int, int, Align, scope void delegate(in ParagraphCluster) @safe) {}
        void eachMark(ParagraphId, int, int, Align, size_t, size_t, size_t, scope void delegate(in GlyphLine) @safe) {}
        bool keep(ParagraphId) => true;
    }

    auto b = Builder();
    const prose = b.add(Widget(kind: WidgetKind.text, text: "twenty bytes of text", wrap: TextWrap.greedy));
    const label = b.add(Widget(kind: WidgetKind.text, text: "label"));
    auto tree = b.finish(b.container(WidgetKind.column, [prose, label]));

    auto host = new Host;
    DelegateMeasure m;
    m.paragraphs = host;
    auto wide = layout(tree, Constraints(40, 20), m);
    assert(wide[prose].rect == Rect(0, 0, 10, 2) && wide[prose].paragraph && !wide[prose].lines.length);
    assert(wide[label].rect == Rect(0, 2, 5, 1) && !wide[label].paragraph, "cells beside it");
    auto narrow = layout(tree, Constraints(5, 20), m);
    assert(narrow[prose].rect == Rect(0, 0, 5, 4) && narrow[label].rect.y == 4);
    assert(host.prepared == 2, "once a layout, before its passes");

    // What the host's cell font draws wraps by its cells: it is asked for the
    // whole run alone, not for each line it might be.
    size_t[FontRole.max + 1] asked;
    m.styledWidth = (scope const(char)[] s, in TextStyle st)
    {
        ++asked[st.fontRole];
        return cast(int) s.length;
    };
    auto c = Builder();
    foreach (role; [FontRole.code, FontRole.ui])
        c.add(Widget(kind: WidgetKind.rich, wrap: TextWrap.greedy,
            spans: [TextSpan("some words of code", textStyle: TextStyle(fontRole: role))]));
    const code = c.finish(c.container(WidgetKind.column, [0, 1]));
    const lines = layout(code, Constraints(10, 20), m);
    assert(lines[0].spanLines.length == 2 && lines[1].spanLines.length == 2);
    assert(asked[FontRole.ui] > asked[FontRole.code]);
    m.styledWidth = null;
    m.paragraphs = null;
    assert(layout(tree, Constraints(40, 20), m)[prose].rect == Rect(0, 0, 20, 1), "no host: cells");
}
