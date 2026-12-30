/**
The canvas's batcher: the toolkit's drawing operations in, quad records and
draw runs out, with no device in sight.

A $(LREF Painter) satisfies `isCanvas` with every optional method (`UVK1`).
Each operation becomes the $(REF Instance, sparkles,ui_vulkan,shading)s it
needs, appended in the order the operations arrive, so a later operation is
always drawn over an earlier one (`UVK5`). The records are grouped into
$(LREF DrawRun)s: a run ends only where the scissor or a bound image changes,
never by reordering. Pixels come from `sparkles:ui`'s pixel geometry
(`UVK10`), cells map to pixels as `UVK8` says, and clips and shifts are
resolved to a scissor per run (`UVK13`, `UVK14`).

What the canvas cannot draw it counts in a $(LREF FrameReport) instead of
approximating (`UVK16`): until glyphs arrive (plan slice V3) every text
operation draws nothing and counts as `glyphMiss`, and an interface run
counts as `missingFace` too (`UVK17`).

The Vulkan canvas wraps a painter and records its output at `endFrame`;
keeping the two apart is what lets the operation-to-record mapping be tested
without a driver.
*/
module sparkles.ui_vulkan.painter;

import sparkles.font.cluster_shaping : ClusterDirection, hiddenByShaping;

import std.traits : EnumMembers;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.base.term_color : RgbColor;
import sparkles.base.term_style : TextAttr, UnderlineStyle;
import sparkles.base.text.grapheme : byGraphemeCluster, ClusterMeasure, emojiPresentation, visibleWidth;
import sparkles.base.text.utf : convertPrefix, UtfMode;
import sparkles.base.text.width : codepointWidth;
import sparkles.shaders : v4, vec4;
import sparkles.ui.canvas : GlyphLine, GlyphRecord, FillSpan, isCanvas, LineStyle, RuleEdge, Scrollbar;
import sparkles.ui.effect : EffectId;
import sparkles.ui.geometry : Point, Rect, Size;
import sparkles.ui.image : fitRect, ImageFit, ImageHandle;
import sparkles.ui.interp.immediate : paintImagePlaceholder;
import sparkles.ui.pixel_geometry : arrowTriangle, borderRects, centredSpan, ClipEntry, fillInsideBorder, insetSpan, insideGlyphFrame,
    cornerRadiusPx, densityPx, fillSpanRect, lineRects, roundedBorderPx, ruleRect, ScissorBox,
    scissorBoxOfStack, scrollbarMinExtentPx, scrollbarRail, shadowRect, shiftPx;
import sparkles.ui.style : FontRole, Visual;
import sparkles.ui.overlay.arrow : arrowCell, ArrowCell;
import sparkles.base.geometry : Side;
import sparkles.ui_vulkan.shading : Instance, mappedBoxCollapses, mappedHalfX, mappedHalfY, mappedOutsets,
    QuadKind;
import sparkles.ui_vulkan.text_rendering : TextRendering;

import std.algorithm.comparison : max, min;
import std.math : cos, sin, sqrt;

/// Which way an arrow on box edge `edge` points, as the arrow record's
/// `shape.y` carries it to the shading: 0 up, 1 down, 2 left, 3 right.
private float arrowDirection(Side edge) @safe pure nothrow @nogc
{
    final switch (edge)
    {
        case Side.top: return 0;
        case Side.bottom: return 1;
        case Side.left: return 2;
        case Side.right: return 3;
    }
}

/// Why an operation was drawn differently from its specification (`UVK16`).
enum Degradation : ubyte
{
    effect,          /// an effect bracket drew its contents unaffected (`UVK15`)
    missingFace,     /// a text run's font role had no face (`UVK17`)
    glyphMiss,       /// a glyph was not available in time (`UVK22`)
    unshapedCluster, /// a cluster needing shaping drew its first codepoint (`UVK19`)
    noGlyph,         /// neither the cell font nor a fallback face has a glyph for a codepoint (`UVX12`)
    imageDeferred,   /// an image waited for a later frame's upload budget (`UVK25`)
    imageTooLarge,   /// an image exceeded the device's largest image (`UVK25`)
    srgbBlending,    /// the target is sRGB: partial coverage blends in linear light (`UVK7`)
}

/// One frame's degradation report: a count per cause, and whether the frame
/// asks for another to complete what it skipped.
struct FrameReport
{
    uint[EnumMembers!Degradation.length] counts; /// indexed by `Degradation`
    bool anotherFrame; ///

@safe pure nothrow @nogc:

    /// The count for `d`.
    uint opIndex(Degradation d) const => counts[d];

    /// Counts one more operation drawn differently for `d`.
    void count(Degradation d)
    {
        ++counts[d];
    }

    /// Whether the frame was drawn exactly as specified.
    bool empty() const
    {
        foreach (c; counts)
            if (c)
                return false;
        return !anotherFrame;
    }
}

/// How the frame's cells map to its pixels (`UVK3`, `UVK8`).
struct FrameMetrics
{
    int cellW = 1;     /// one cell's width, in pixels
    int cellH = 1;     /// one cell's height, in pixels
    int originX;       /// the pixel of cell column 0
    int originY;       /// the pixel of cell row 0
    float density = 1; /// device pixels per CSS pixel
}

/// The images a draw run binds: an atlas page of each kind and an image,
/// each by its holder's number; 0 is the placeholder the holder binds for
/// none.
struct BoundImages
{
    uint coveragePage; ///
    uint colourPage;   ///
    uint image;        ///
}

/// Records drawn with one call: a range of the frame's instances under one
/// scissor, one set of bound images and one blend.
struct DrawRun
{
    uint first;          /// the first instance
    uint count;          /// how many
    ScissorBox scissor;  /// in target pixels
    BoundImages images;  ///
    /// The records erase rather than paint: the destination is kept by
    /// `1 − α` of each and nothing is added (`UVK41`).
    bool erase;
}

/**
An effect bracket: the draw runs between its push and its pop, the pixels it
covers, and the brackets nested in it (`UVK15`, `EFX11`). The canvas runs the
effect's passes over those runs, the nested brackets' results among them, or
draws them unaffected and says so.
*/
struct EffectBracket
{
    EffectId id;        ///
    uint firstRun;      /// the first of its runs
    uint endRun;        /// one past its last
    ScissorBox rect;    /// in display pixels, within the target
    Size cells;         /// its size in cells, as the bracket named it
    /// One past its last descendant in `Painter.brackets`, which lists
    /// brackets in the order they open: those nested in it follow it.
    uint endBracket;
}

/// How deep brackets nest before one more draws its contents unaffected and
/// counts: each level the canvas runs holds a target-sized image.
enum maxEffectDepth = 8;

/// What became of an image a painter asked for.
enum ImageOutcome : ubyte
{
    drawn,    /// resident, or uploaded this frame: draw it from `slot`
    missing,  /// no pixels under the handle: the placeholder, uncounted (`IMG4`)
    tooLarge, /// larger than the device's largest image (`UVK25`)
    deferred, /// over this frame's upload budget; it uploads in a later one (`UVK25`)
}

/**
Whether `S` resolves images for a painter: `resolve(handle, slot, size)`
reports what became of the image and, when it is drawn, the number its
draw runs bind it by and its size in pixels.
*/
enum bool isImageSource(S) = is(typeof((ref S s, ImageHandle h) {
    uint slot;
    Size size;
    ImageOutcome o = s.resolve(h, slot, size);
}));


/// What became of a glyph a painter asked for.
enum GlyphOutcome : ubyte
{
    drawn,   /// in an atlas page: draw it from the `GlyphQuad`
    blank,   /// no ink (a space): nothing to draw, nothing to count
    noGlyph, /// no face has a glyph for the codepoint (`noGlyph`)
    refused, /// the rasterizer refused it (`glyphMiss`)
    full,    /// the atlas is full this frame; it starts over (`glyphMiss`, another frame)
}

/// A glyph drawn from an atlas page: where its texels are, and where its box
/// sits from the pen and the baseline.
struct GlyphQuad
{
    uint page;             /// the page, numbered from 1 as draw runs bind it
    bool colour;           /// a colour page's premultiplied RGBA, drawn in its own colours
    vec4 texRect;          /// its texels' (u0, v0, u1, v1) in the page
    int width, height;     /// its box, in pixels
    int bearingX;          /// pixels from the pen to the box's left edge
    int bearingY;          /// pixels from the baseline up to the box's top edge
    /// For one glyph of a shaped cluster: pixels from the cluster's pen to
    /// this glyph's, and up from the baseline (its shaped offset).
    int dx, dy;
}

/// Owned diagnostic metadata for the glyph serving a specimen position.
struct GlyphInspection
{
    bool found, shaped, fallback, colour;
    string faceName, glyphName;
    uint glyph, faceIndex, faceSerial, flags;
    uint[] glyphs; /// all glyph IDs in the source grapheme/ligature span
    size_t cluster; /// the selected glyph's raw shaper UTF-8 cluster offset
    size_t start, end; /// source UTF-8 span, expanded to whole graphemes
    double advance = 0, xOffset = 0, yOffset = 0, ppem = 0;
}

/// The cell font's vertical metrics, in pixels from a cell's top.
struct TextMetrics
{
    bool present;          /// a cell font is bound; without one, text misses
    int ascent;            /// the baseline
    int underlineY;        /// the underline's top
    int underlineHeight;   /// its thickness
    int strikeY;           /// the strikethrough's top
}

/// Which of the cell font's faces a run draws in, from its bold and italic bits.
enum FaceStyle : ubyte
{
    regular,    ///
    bold,       ///
    italic,     ///
    boldItalic, ///
}

/// The face `v` asks for.
FaceStyle faceStyleOf(in Visual v) @safe pure nothrow @nogc
    => faceStyle((v.styleBits & TextAttr.bold.bits) != 0, (v.styleBits & TextAttr.italic.bits) != 0);

/// ditto, from the two flags
FaceStyle faceStyle(bool bold, bool italic) @safe pure nothrow @nogc
    => bold ? (italic ? FaceStyle.boldItalic : FaceStyle.bold)
        : italic ? FaceStyle.italic : FaceStyle.regular;

/// A glyph a painter asks for: a cluster's first codepoint, the face style its
/// run asks for, whether the cluster presents as an emoji, and the text's colour
/// (straight RGBA), which colour layers drawn in the foreground take.
struct GlyphRequest
{
    dchar cp;           ///
    FaceStyle style;    ///
    bool emoji;         /// the cluster presents as an emoji: an emoji face first
    vec4 colour = v4(1, 1, 1, 1); ///
    /// What is under the text, straight RGBA, `w` 1 when the painter knows it:
    /// coverage glyphs composite against it (`Compositing`).
    vec4 background = v4(0, 0, 0, 0);
    /// The cells the cluster takes, in pixels: a colour glyph larger than them
    /// is drawn smaller to fit, as the raylib arm fits it. 0 fits nothing.
    int fitWidth, fitHeight;
    /// The interface face's step the cluster draws in (`UVK20`) — a type
    /// step, a free size or a flow face's size — or -1 for the cell font and
    /// its fallbacks.
    short interfaceStep = -1;
}

/// The most glyphs one cluster is drawn as: the font seam's cap
/// (`sparkles.font.cluster_shaping.maxClusterGlyphs`), which the canvas
/// asserts against where both are visible.
enum size_t maxClusterQuads = 64;

/// A cluster a painter asks a glyph source to shape (T3): its codepoints and
/// what a `GlyphRequest` carries for its first.
struct ClusterRequest
{
    const(uint)[] cps;  ///
    GlyphRequest first; /// style, presentation, colours and cells, as for one glyph
    double* advance; /// optional synchronous result: natural run advance in pixels
    bool measureOnly; /// shape and measure without rasterizing or emitting quads
    ClusterDirection direction; /// resolved paragraph direction, or automatic
    /**
    Letter spacing: pixels after each grapheme of the run, in its
    direction, laid between the run's shaped glyphs (so its shaping —
    Arabic joining, kerning — is the unspaced run's) and counted in
    `advance`. A glyph cluster holding several graphemes (a ligature) takes
    their spacing after it whole.
    */
    double spacing = 0;
}

/**
Whether `S` shapes clusters: `resolveCluster(request, quads, count)` writes
the cluster's glyphs, each placed from the cluster's pen, into `quads`.
`drawn` with none written is a cluster with no ink; any other outcome leaves
the painter to draw the first codepoint, unshaped.
*/
enum bool shapesClusters(S) = is(typeof((ref S s) {
    GlyphQuad[4] q;
    size_t n;
    GlyphOutcome o = s.resolveCluster(ClusterRequest.init, q[], n);
}));

/**
Whether `S` supplies glyphs too: `resolveGlyph(request, quad)` for a
codepoint in the cell font's face of that style or a fallback face, and
`textMetrics` for where it sits in a cell. A source without them draws no
text (every run counts `glyphMiss`).
*/
enum bool isGlyphSource(S) = is(typeof((ref S s) {
    GlyphQuad q;
    GlyphOutcome o = s.resolveGlyph(GlyphRequest(dchar('a')), q);
    TextMetrics m = s.textMetrics;
}));

/**
One step of the interface face as a glyph source draws it (`UVK20`,
design-system `GLY10`): its glyph box and baseline in pixels, and whether a
bold face backs bold runs. Not `present`: no interface face, and an interface
run draws in the cell font.
*/
struct InterfaceStep
{
    bool present; ///
    int size;     /// the glyph box, ascender to descender, in pixels
    int ascent;   /// the baseline, in pixels below the box's top
    bool bold;    /// a bold face: without one, bold is a doubled stroke
}

/**
Whether `S` draws interface runs in a proportional face (`UVK20`):
`interfaceStep(step)` describes the face at a type step, and
`interfaceMaps(step, bold, cp)` says whether that face has a glyph for `cp`.
Such a source shapes too (`shapesClusters`): a cluster request whose
`interfaceStep` is set is shaped in the interface face, whole.
*/
enum bool hasInterfaceFace(S) = shapesClusters!S && is(typeof((ref S s) {
    InterfaceStep st = s.interfaceStep(0);
    bool mapped = s.interfaceMaps(0, false, dchar('a'));
}));

/**
Whether `S` draws a face's glyphs by id: `resolveGlyphId(glyph, request,
quad)` in the face of the step `request.interfaceStep` names, the glyphs a
layout measured with, never shaped here.
*/
enum bool drawsGlyphIds(S) = hasInterfaceFace!S && is(typeof((ref S s) {
    GlyphQuad q;
    GlyphOutcome o = s.resolveGlyphId(0u, GlyphRequest.init, q);
}));

/// Whether `cp` shows ink of its own: not a scalar the shaper hides
/// (`hiddenByShaping`: a joiner, a variation selector, a tag, a bidi
/// control, …), which only joins glyphs, picks their face or steers
/// reordering. Each still reaches the shaper, which draws none of them; a
/// face need not map one. Text layout reads the same policy, so a run it
/// measured whole is drawn whole.
bool shownCodepoint(uint cp) @safe pure nothrow @nogc => !hiddenByShaping(cast(dchar) cp);

/**
`direction`, or — where it is `automatic` — `rtl` when the first strong
character of `text` (bidi class `L`, `R` or `AL`) is right to left: the
direction a flow run is shaped and laid out in. Otherwise `automatic`, which
leaves each piece's direction to the shaper's script guess.
*/
ClusterDirection resolvedFlowDirection(scope const(char)[] text, ClusterDirection direction)
    @safe pure nothrow @nogc
{
    import sparkles.base.text.unicode_tables : BidiClass, bidiClass;
    import sparkles.base.text.utf : decodeToken;

    if (direction != ClusterDirection.automatic)
        return direction;
    while (text.length)
    {
        const decoded = decodeToken(text);
        if (!decoded.result.consumed)
            break;
        const cls = bidiClass(cast(dchar) decoded.token.scalar);
        if (cls == BidiClass.L)
            break;
        if (cls == BidiClass.R || cls == BidiClass.AL)
            return ClusterDirection.rtl;
        text = text[decoded.result.consumed .. $];
    }
    return ClusterDirection.automatic;
}

///
@("ui_vulkan.painter.resolvedFlowDirection")
@safe pure nothrow @nogc
unittest
{
    assert(resolvedFlowDirection("hello", ClusterDirection.automatic) == ClusterDirection.automatic);
    assert(resolvedFlowDirection("123 مرحبا", ClusterDirection.automatic)
        == ClusterDirection.rtl, "digits are weak: Arabic is the first strong character");
    assert(resolvedFlowDirection("שלום", ClusterDirection.automatic) == ClusterDirection.rtl);
    assert(resolvedFlowDirection("abc ש", ClusterDirection.automatic) == ClusterDirection.automatic);
    assert(resolvedFlowDirection("ש", ClusterDirection.ltr) == ClusterDirection.ltr);
}

/// An image source with no images: every image is the placeholder.
struct NoImages
{
    /// Always `missing`.
    ImageOutcome resolve(ImageHandle, out uint, out Size) const @safe pure nothrow @nogc
        => ImageOutcome.missing;
}

static assert(isImageSource!NoImages);

/// A colour and an 8-bit alpha as the shading's straight RGBA.
vec4 rgba(RgbColor c, ubyte a) @safe pure nothrow @nogc
    => v4(c.r / 255.0f, c.g / 255.0f, c.b / 255.0f, a / 255.0f);

/**
The batcher. `begin` starts a frame for a target of `target` pixels; the
canvas methods append records; `instances` and `runs` are the frame's.
Not copyable: it owns its buffers.
*/
struct Painter(Images)
if (isImageSource!Images)
{
    /// Where image draws are resolved: the source itself, or a pointer to
    /// one, which may be null for none.
    Images images;

    /// How coverage glyphs composite (`Compositing`), and their contrast.
    TextRendering textRendering;

    // The source behind `images`, and whether it supplies glyphs too
    // (`isGlyphSource`).
    static if (is(Images == U*, U))
        private alias GlyphSource = U;
    else
        private alias GlyphSource = Images;
    private enum bool drawsText = isGlyphSource!GlyphSource;

    /// The shortest a scrollbar's thumb is drawn, in device pixels (`SCV13`).
    int minThumbPx = scrollbarMinExtentPx;

    /// Whether interface runs draw in the source's interface face where it has
    /// one (`UVK20`); off, they draw in the cell font, as on a target narrowed
    /// to no `proportionalText`.
    bool interfaceFaces = true;

    /// The frame's degradation report so far.
    FrameReport report;

    private static struct ShiftEntry
    {
        int x;
        int y;
        bool pixel; // true: a device-pixel offset; false: a cell shift
    }

    private FrameMetrics m_;
    private Size target_;
    private UniqueBuffer!Instance instances_;
    private UniqueBuffer!DrawRun runs_;
    private UniqueBuffer!EffectBracket brackets_;
    private uint effectDepth_;
    // Each open level's bracket, or `noBracket` where it records none.
    private uint[maxEffectDepth] open_;
    private enum noBracket = uint.max;
    private bool breakRun_;    // the next record starts a run
    private UniqueBuffer!ClipEntry clips_;
    private UniqueBuffer!ShiftEntry shifts_;
    private int shiftX_, shiftY_;
    private ScissorBox scissor_;
    private bool clipped_; // nothing survives the clip stack
    private bool hasPixelClip_;
    private ScissorBox pixelClip_;

    @disable this(this);

    /// Starts a frame: no records, no clip, no shift, an empty report.
    void begin(Size target, in FrameMetrics metrics)
    {
        m_ = metrics;
        target_ = target;
        instances_.clear();
        runs_.clear();
        brackets_.clear();
        effectDepth_ = 0;
        breakRun_ = false;
        clips_.clear();
        shifts_.clear();
        shiftX_ = shiftY_ = 0;
        hasPixelClip_ = false;
        report = FrameReport.init;
        updateScissor();
    }

    /// The frame's records, in drawing order.
    const(Instance)[] instances() const return => instances_[];

    /// The frame's draw runs, in drawing order.
    const(DrawRun)[] runs() const return => runs_[];

    /// The frame's effect brackets, in the order they open, so a bracket's
    /// nested ones follow it; one left open ends with the frame.
    const(EffectBracket)[] brackets() return
    {
        foreach_reverse (level; 0 .. effectDepth_ < maxEffectDepth ? effectDepth_ : maxEffectDepth)
            if (open_[level] != noBracket)
                close(open_[level]);
        effectDepth_ = 0;
        return brackets_[];
    }

    private void close(uint bracket)
    {
        auto b = &brackets_[][bracket];
        b.endRun = cast(uint) runs_.length;
        b.endBracket = cast(uint) brackets_.length;
    }

    /// The frame's metrics.
    ref const(FrameMetrics) metrics() const return => m_;

    /// Changes the font grid without discarding this frame's recorded draws.
    void fontMetrics(in FrameMetrics metrics) @safe pure nothrow @nogc
    {
        m_ = metrics;
    }

    // -------------------------------------------------------------------
    // The canvas concept
    // -------------------------------------------------------------------

    /**
    A box: its shadow behind it, its background, its border and its popup
    arrow, each only where the visual asks for it — the reference canvas's
    order. A plain fill is one solid record over exactly its pixels (`UVK9`).
    */
    void fillRect(in Rect r, in Visual visual)
    {
        if (visual.cellsOnly) // a glyph frame this target draws as a shape
            return;
        const v = densityScaled(visual);
        int x = px(r.x), w = r.width * m_.cellW;
        centredSpan(x, w, v.drawWidth);
        int y = py(r.y), h = r.height * m_.cellH;
        centredSpan(y, h, v.drawHeight);
        insetSpan(x, w, v.drawInset);
        insetSpan(y, h, v.drawInset);
        // Inside a glyph frame: inset to the glyphs' lines.
        const box = v.insideGlyphFrame ? insideGlyphFrame(Rect(x, y, w, h), m_.cellW, m_.cellH)
            : Rect(x, y, w, h);
        w = box.width;
        h = box.height;

        if (v.shadow.any)
        {
            const s = v.shadow;
            const sr = shadowRect(box, s);
            if (v.borderRadius > 0)
                rounded(sr, cornerRadiusPx(v.borderRadius, sr.width, sr.height),
                    rgba(s.color, s.alpha), v4(0), 0);
            else
                solid(sr, rgba(s.color, s.alpha));
        }

        const fill = v.hasBg ? rgba(v.bg, v.bgAlpha) : v4(0);
        const edge = v.border.any ? rgba(v.border.color, v.border.alpha) : v4(0);
        // A glyph frame's border, drawn here in its glyphs' place, is one
        // ring at their lines, square or rounded.
        if (v.borderRadius > 0 || (v.insideGlyphFrame && v.border.any))
        {
            // Background and outline in one record: the ring lies outside
            // the box, so drawing it over the fill is all the order there is.
            if (v.hasBg || v.border.any)
                rounded(box, cornerRadiusPx(v.borderRadius, w, h), fill, edge,
                    v.border.any ? roundedBorderPx(v.border.width, m_.density) : 0);
        }
        else
        {
            if (v.hasBg) // stopping at a glyph-like border's lines
                solid(v.border.any ? fillInsideBorder(box, v.border.width, v.border.style,
                    m_.cellW, m_.cellH) : box, fill);
            if (v.border.any)
                borderRects(box, v.border.width, v.border.style, m_.cellW, m_.cellH,
                    (Rect e) { solid(e, edge); });
        }

        // The arrow, on the edge facing the anchor, in the cell every target
        // agrees on (`PLC10`); the quad bounds the triangle and `shape.y` says
        // which way it points.
        const ac = v.arrow ? arrowCell(v.arrowEdge, v.arrowOffset, r.width, r.height) : ArrowCell.init;
        if (ac.visible)
        {
            const t = arrowTriangle(box, ac.edge, ac.along, m_.cellW, m_.cellH);
            const x0 = min(t.apex[0], t.left[0], t.right[0]), x1 = max(t.apex[0], t.left[0], t.right[0]);
            const y0 = min(t.apex[1], t.left[1], t.right[1]), y1 = max(t.apex[1], t.left[1], t.right[1]);
            emit(record(v4(x0, y0, x1 - x0, y1 - y0), fill, edge,
                v4(QuadKind.arrow, arrowDirection(ac.edge), 0, 1)));
        }
    }

    /**
    A cell text run from cell `at`: each grapheme cluster takes the cells its
    display width gives and draws its first codepoint's glyph from the cell
    font (`UVK19`, `UVK21`); a cluster of several codepoints counts as
    `unshapedCluster` until the font library shapes. Underline and
    strikethrough are rules at the cell font's positions. Without a glyph
    source, the run draws nothing and counts as `glyphMiss`.
    */
    void textRun(in Point at, scope const(char)[] text, in Visual v)
    {
        if (v.cellsOnly)
            return;
        cellText(px(at.x), py(at.y), text, v);
    }

    /**
    ditto, in its cell rect `r`. An interface run (`FontRole.ui`, and
    `FontRole.body`) draws in the source's interface face at its type step
    where the source has one (`UVK20`, design-system `GLY10`): placed by the
    face's advances, aligned across the rect as the run asks, its glyph box
    centred in the rows the layout gave it. A cluster the face lacks draws
    from the cell font's faces on the same baseline.

    Without an interface face the run has no face of its own, so it counts as
    `missingFace` and falls back to the cell font (`UVK17`), centred in its
    rows as an interface face is: a touch target's label sits in the middle
    of its several rows.
    */
    void textRunIn(in Rect r, scope const(char)[] text, in Visual v)
    {
        if (v.cellsOnly)
            return;
        static if (drawsText && hasInterfaceFace!GlyphSource)
            if (interfaceRunIn(r, text, v))
                return;
        if (text.length && (v.fontRole == FontRole.ui || v.fontRole == FontRole.uiMono
                || v.fontRole == FontRole.body))
            report.count(Degradation.missingFace);
        const dy = r.height > 1 ? (r.height - 1) * m_.cellH / 2 : 0;
        cellText(px(r.x), py(r.y) + dy, text, v);
    }

    /// One glyph at cell `at`, in the cell font.
    void glyph(in Point at, dchar g, in Visual v)
    {
        if (v.cellsOnly)
            return;
        static if (drawsText)
        {
            if (!textReady)
                return report.count(Degradation.glyphMiss);
            uint[1] cps = [g];
            clusterAt(px(at.x), py(at.y), cps[], faceStyleOf(v), rgba(v.fg, v.fgAlpha), backgroundOf(v),
                (codepointWidth(g) > 1 ? 2 : 1) * m_.cellW, m_.cellH);
        }
        else if (g != ' ')
            report.count(Degradation.glyphMiss);
    }

    /**
    A cluster in device pixels, for a painter that lays out its own cells
    (the terminal): `cps` drawn in the box at (`x`, `y`) `w` × `h`, its glyph
    on the box's baseline. Offsets apply; clips are the caller's.
    */
    void clusterPx(scope const(uint)[] cps, bool bold, bool italic, int x, int y, int w, int h,
        vec4 colour, vec4 background = v4(0, 0, 0, 0))
    {
        if (!cps.length)
            return;
        static if (drawsText)
        {
            if (!textReady)
                return report.count(Degradation.glyphMiss);
            clusterAt(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, cps, faceStyle(bold, italic),
                colour, background, w, h);
        }
        else
            report.count(Degradation.glyphMiss);
    }

    /**
    Shapes a short specimen line with its natural glyph advances, in pixels.
    Lines beyond the shaper's bounded run size, or without a covering face,
    retain the grid rendering and report the shaping degradation.
    */
    int naturalTextPx(scope const(char)[] text, int x, int y, vec4 colour,
        vec4 background = v4(0, 0, 0, 0), bool bold = false, bool italic = false,
        ClusterDirection direction = ClusterDirection.automatic)
    {
        static if (drawsText && shapesClusters!GlyphSource)
        {
            dchar[maxClusterQuads] cps;
            const decoded = convertPrefix(text, cps[], UtfMode.replacement);
            if (decoded.consumed == text.length && decoded.written)
            {
                const request = GlyphRequest(cast(dchar) cps[0], faceStyle(bold, italic),
                    emojiPresentation(cast(const(uint)[]) cps[0 .. decoded.written]),
                    colour, background);
                double advance;
                if (shapedAt(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y,
                        m_.cellH, ClusterRequest(cast(const(uint)[]) cps[0 .. decoded.written], request,
                            &advance, false, direction)))
                    return cast(int)(advance + 0.5);
            }
            report.count(Degradation.unshapedCluster);
        }
        labelPx(text, x, y, colour, background);
        return labelSizePx(text)[0];
    }

    /// Natural short-line advance without rasterization or painting.
    int naturalTextWidthPx(scope const(char)[] text, bool bold = false, bool italic = false,
        ClusterDirection direction = ClusterDirection.automatic)
    {
        static if (drawsText && shapesClusters!GlyphSource)
        {
            dchar[maxClusterQuads] cps;
            const decoded = convertPrefix(text, cps[], UtfMode.replacement);
            if (decoded.consumed == text.length && decoded.written)
            {
                double advance;
                GlyphQuad[1] unused;
                size_t count;
                const request = GlyphRequest(cast(dchar) cps[0], faceStyle(bold, italic),
                    emojiPresentation(cast(const(uint)[]) cps[0 .. decoded.written]));
                if (images.resolveCluster(ClusterRequest(cast(const(uint)[]) cps[0 .. decoded.written],
                        request, &advance, true, direction), unused[], count) == GlyphOutcome.drawn)
                    return cast(int)(advance + 0.5);
            }
        }
        return labelSizePx(text)[0];
    }

    /**
    The width `text` takes in the interface face at type step `step`, in
    pixels, unrounded — what `textRunIn` places it by, and so what a layout
    measuring interface runs reads (`GLY10`). Negative when the source has no
    interface face at that step: the run is then as wide as its cells.
    */
    double interfaceWidthPx(scope const(char)[] text, int step, bool bold)
    {
        static if (drawsText && hasInterfaceFace!GlyphSource)
        {
            if (interfaceFaces && textReady && step >= 0)
            {
                const s = images.interfaceStep(step);
                if (s.present)
                    return interfaceRun(text, step, s, bold, 0, 0, v4(0), v4(0), draw: false);
            }
        }
        return -1;
    }

    /**
    `text` in the interface face at `step`, its glyph box's top-left at
    (`x`, `top`) device pixels from the frame origin plus any open offset:
    `interfaceWidthPx`'s run, drawn. Returns its advance, unrounded, or -1
    where the source has no interface face at `step` (nothing is drawn).
    For a painter that places proportional text itself, at a free size
    (`VulkanCanvas.interfaceSizeStep`).
    */
    double interfaceTextPx(scope const(char)[] text, int step, bool bold, int x, int top, vec4 colour)
    {
        static if (drawsText && hasInterfaceFace!GlyphSource)
        {
            if (interfaceFaces && textReady && step >= 0)
            {
                const s = images.interfaceStep(step);
                if (s.present)
                    return interfaceRun(text, step, s, bold, m_.originX + shiftX_ + x,
                        m_.originY + shiftY_ + top, colour, v4(0), draw: true);
            }
        }
        return -1;
    }

    /// The interface face at type step `step`, as the source describes it;
    /// not `present` where there is none.
    InterfaceStep interfaceStep(int step)
    {
        static if (drawsText && hasInterfaceFace!GlyphSource)
            if (interfaceFaces && textReady && step >= 0)
                return images.interfaceStep(step);
        return InterfaceStep.init;
    }

    /**
    The width `text` takes in the face of flow step `step`
    (`VulkanCanvas.flowSizeStep`), in pixels, unrounded: the sum of the
    advances its pieces are shaped to, in `direction` (`automatic` resolves
    to right to left where the text's first strong character is, as
    `resolvedFlowDirection` says). Unlike `interfaceWidthPx` it ignores
    `interfaceFaces`: a flow face is asked for by name. `spacing` is letter
    spacing, pixels after each grapheme (`ClusterRequest.spacing`), counted
    in the width. Negative when the source has no such step or no cell font
    is bound.
    */
    double flowWidthPx(int step, scope const(char)[] text,
        ClusterDirection direction = ClusterDirection.automatic, double spacing = 0)
    {
        static if (drawsText && hasInterfaceFace!GlyphSource)
        {
            if (textReady && step >= 0)
            {
                const s = images.interfaceStep(step);
                if (s.present)
                    return interfaceRun(text, step, s, false, 0, 0, v4(0), v4(0), draw: false,
                        resolvedFlowDirection(text, direction), spacing);
            }
        }
        return -1;
    }

    /**
    `text` in the face of flow step `step`, drawn as `flowWidthPx` measures
    it: its glyph box's top-left at (`x`, `top`) device pixels from the frame
    origin plus any open offset, its baseline `interfaceStep(step).ascent`
    below `top`. Right to left, its glyphs occupy [`x`, `x` + advance) in
    visual order. `spacing` is letter spacing, laid between the glyphs the
    run shaped to, as `flowWidthPx` counts it. Returns the advance,
    unrounded, or -1 where nothing is drawn.
    */
    double flowTextPx(int step, scope const(char)[] text, int x, int top, vec4 colour,
        ClusterDirection direction = ClusterDirection.automatic, double spacing = 0)
    {
        static if (drawsText && hasInterfaceFace!GlyphSource)
        {
            if (textReady && step >= 0)
            {
                const s = images.interfaceStep(step);
                if (s.present)
                    return interfaceRun(text, step, s, false, m_.originX + shiftX_ + x,
                        m_.originY + shiftY_ + top, colour, v4(0), draw: true,
                        resolvedFlowDirection(text, direction), spacing);
            }
        }
        return -1;
    }

    /**
    `glyphs` of flow step `step`'s face, each at its own place from (`x`,
    `baseline`) device pixels from the frame origin plus any open offset,
    rounded once to the pixel. Nothing is shaped. False where the source
    has no such step or draws no glyph ids: nothing is drawn.
    */
    bool flowGlyphsPx(int step, scope const(GlyphRecord)[] glyphs, float x, int baseline, vec4 colour)
        => placeGlyphs(step, glyphs, double(m_.originX + shiftX_) + x, m_.originY + shiftY_ + baseline, colour,
            v4(0));

    /**
    A paragraph's run (`GlyphRun`) in flow step `step`'s face: its background
    over its line's height, its glyphs, and its underline and strike at the
    cell font's distances from its baseline. One with no glyphs (a mark, white
    space) needs no face. False, and nothing drawn, where `flowGlyphsPx` draws
    nothing.
    */
    bool glyphRunIn(int step, in Rect r, in GlyphLine line, in Visual v)
    {
        static if (drawsText && drawsGlyphIds!GlyphSource)
        {
            if (!textReady || line.glyphs.length && (step < 0 || !images.interfaceStep(step).present))
                return false;
            static int nearest(double v) => cast(int)(v >= 0 ? v + 0.5 : v - 0.5);
            const box = pixelsOf(r);
            const left = nearest(double(box.x) + line.x), right = nearest(double(box.x) + line.x + line.width);
            const baseline = box.y + nearest(line.baseline);
            const colour = rgba(v.fg, v.fgAlpha);
            if (v.hasBg)
            {
                const top = box.y + nearest(line.top);
                solid(Rect(left, top, right - left, box.y + nearest(line.top + line.height) - top),
                    rgba(v.bg, v.bgAlpha));
            }
            if (line.glyphs.length)
                cast(void) placeGlyphs(step, line.glyphs, double(box.x) + line.x, baseline, colour, backgroundOf(v));
            const metrics = images.textMetrics;
            if (v.underline != UnderlineStyle.none)
                solid(Rect(left, baseline + metrics.underlineY - metrics.ascent, right - left,
                    metrics.underlineHeight), colour);
            if (v.styleBits & TextAttr.strikethrough.bits)
                solid(Rect(left, baseline - line.face.size64 / 256, right - left, metrics.underlineHeight), colour);
            return true;
        }
        else
            return false;
    }

    // `glyphs` from the pixel (`x`, `baseline`) of the target.
    private bool placeGlyphs(int step, scope const(GlyphRecord)[] glyphs, double x, int baseline, vec4 colour,
        vec4 background)
    {
        static if (drawsText && drawsGlyphIds!GlyphSource)
        {
            if (!textReady || step < 0)
                return false;
            const s = images.interfaceStep(step);
            if (!s.present)
                return false;
            static int nearest(double v) => cast(int)(v >= 0 ? v + 0.5 : v - 0.5);
            auto request = GlyphRequest(cp: 0, style: FaceStyle.regular, emoji: false, colour: colour,
                background: background);
            request.interfaceStep = cast(short) step;
            foreach (ref g; glyphs)
            {
                GlyphQuad q;
                const outcome = images.resolveGlyphId(g.glyph, request, q);
                if (outcome == GlyphOutcome.drawn)
                {
                    q.dy = nearest(g.y);
                    emitQuad(nearest(x + g.x), baseline - s.ascent, s.size, q, request, s.ascent);
                }
                else
                    countUndrawn(outcome);
            }
            return true;
        }
        else
            return false;
    }

    /// A label in device pixels from (`x`, `y`), one cell per cluster.
    void labelPx(scope const(char)[] text, int x, int y, vec4 colour, vec4 background = v4(0, 0, 0, 0))
    {
        static if (drawsText)
        {
            if (!textReady)
                return report.count(Degradation.glyphMiss);
            int pen = m_.originX + shiftX_ + x;
            foreach (c; byGraphemeCluster(text))
            {
                if (c.isEscape)
                    continue;
                textCluster(pen, m_.originY + shiftY_ + y, c, FaceStyle.regular, colour, background);
                pen += (c.width > 0 ? c.width : 1) * m_.cellW;
            }
        }
        else if (text.length)
            report.count(Degradation.glyphMiss);
    }

    /// The label's size in device pixels, as `labelPx` lays it out.
    int[2] labelSizePx(scope const(char)[] text) const
    {
        int cells;
        foreach (c; byGraphemeCluster(text))
            if (!c.isEscape)
                cells += c.width > 0 ? c.width : 1;
        return [cells * m_.cellW, m_.cellH];
    }

    // A run of cells from the pixel (`x`, `y`) of its first cell's top-left.
    private void cellText(int x, int y, scope const(char)[] text, in Visual v)
    {
        if (!text.length)
            return;
        static if (drawsText)
        {
            if (!textReady)
                return report.count(Degradation.glyphMiss);
            const colour = rgba(v.fg, v.fgAlpha);
            const style = faceStyleOf(v);
            const background = backgroundOf(v);
            int cells;
            foreach (c; byGraphemeCluster(text))
            {
                if (c.isEscape)
                    continue;
                textCluster(x + cells * m_.cellW, y, c, style, colour, background);
                cells += c.width > 0 ? c.width : 0;
            }
            const metrics = images.textMetrics;
            if (v.underline != UnderlineStyle.none)
                solid(Rect(x, y + metrics.underlineY, cells * m_.cellW, metrics.underlineHeight),
                    colour);
            if (v.styleBits & TextAttr.strikethrough.bits)
                solid(Rect(x, y + metrics.strikeY, cells * m_.cellW, metrics.underlineHeight),
                    colour);
        }
        else
            report.count(Degradation.glyphMiss);
    }

    static if (drawsText)
    {
        // Whether the source has a cell font to draw with.
        private bool textReady()
        {
            static if (is(Images == U*, U))
                if (images is null)
                    return false;
            return images.textMetrics.present;
        }

        // A cluster of text at its cell's top-left.
        private void textCluster(int penX, int top, in ClusterMeasure c, FaceStyle style, vec4 colour,
            vec4 background)
        {
            dchar[16] cps; // a longer cluster draws its first glyph all the same
            const decoded = convertPrefix(c.slice, cps[], UtfMode.replacement);
            clusterAt(penX, top, cast(const(uint)[]) cps[0 .. decoded.written], style, colour, background,
                (c.width > 0 ? c.width : 1) * m_.cellW, m_.cellH);
        }

        /*
        A cluster's glyphs. A single codepoint, or one with only variation
        selectors (which pick a face, not glyphs), draws its glyph, from an
        emoji face first when the cluster presents as one. A cluster that
        needs shaping — a combining mark, a joiner sequence, a flag, a keycap —
        is shaped by a source that shapes, when the text rendering asks for
        it; otherwise it draws its first codepoint's glyph and counts as
        `unshapedCluster` (`UVK19`).
        */
        private void clusterAt(int penX, int top, scope const(uint)[] cps, FaceStyle style, vec4 colour,
            vec4 background, int boxW, int boxH)
        {
            if (!cps.length)
                return;
            const request = GlyphRequest(cast(dchar) cps[0], style, emojiPresentation(cps), colour,
                background, boxW, boxH);
            bool needsShaping;
            foreach (cp; cps[1 .. $])
                needsShaping |= cp != 0xFE0E && cp != 0xFE0F;
            if (!needsShaping)
                return glyphAt(penX, top, boxH, request);
            static if (shapesClusters!GlyphSource)
                if (textRendering.shaping && shapedAt(penX, top, boxH, ClusterRequest(cps, request)))
                    return;
            report.count(Degradation.unshapedCluster);
            glyphAt(penX, top, boxH, request);
        }

        // One glyph with its pen at `penX` in cells whose top is `top` and
        // height `boxH`, its bitmap's origin on whole pixels (`UVK21`): a
        // coverage glyph tinted with the text's colour on the baseline, or a
        // colour glyph in its own colours, centred in the cells' height as the
        // raylib arm centres it.
        // One drawn glyph: a coverage glyph on the baseline, tinted with the
        // text's colour and composited against its background, or a colour
        // glyph in its own colours centred in the cells' height; a shaped
        // glyph moved by its offsets. The baseline is `ascent` below `top`:
        // the cell font's unless an interface run names its own.
        private void emitQuad(int penX, int top, int boxH, in GlyphQuad q, in GlyphRequest request,
            int ascent = int.min)
        {
            const base = ascent == int.min ? images.textMetrics.ascent : ascent;
            const y = q.colour ? top + (boxH - q.height) / 2 - q.dy
                : top + base - q.bearingY - q.dy;
            const box = v4(penX + q.dx + q.bearingX, y, q.width, q.height);
            if (q.colour)
                emit(record(box, request.colour, v4(0), v4(QuadKind.colourGlyph, 0, 0, 0), q.texRect),
                    BoundImages(colourPage: q.page));
            else
                emit(record(box, request.colour, request.background, v4(QuadKind.coverageGlyph,
                    textRendering.compositing, textRendering.contrast, 0), q.texRect),
                    BoundImages(coveragePage: q.page));
        }

        // A cluster shaped by the source: true when it drew (or had no ink),
        // false to draw it unshaped.
        private bool shapedAt(int penX, int top, int boxH, in ClusterRequest r)
        {
            static if (shapesClusters!GlyphSource)
            {
                GlyphQuad[maxClusterQuads] quads;
                size_t n;
                if (images.resolveCluster(r, quads[], n) != GlyphOutcome.drawn)
                    return false;
                foreach (ref q; quads[0 .. n])
                    emitQuad(penX, top, boxH, q, r.first);
                return true;
            }
            else
                return false;
        }

        private void glyphAt(int penX, int top, int boxH, in GlyphRequest request,
            int ascent = int.min)
        {
            GlyphQuad q;
            const outcome = images.resolveGlyph(request, q);
            if (outcome == GlyphOutcome.drawn)
                emitQuad(penX, top, boxH, q, request, ascent);
            else
                countUndrawn(outcome);
        }

        // What a glyph that did not draw counts as.
        private void countUndrawn(GlyphOutcome outcome)
        {
            final switch (outcome)
            {
                case GlyphOutcome.drawn:
                case GlyphOutcome.blank:
                    break;
                case GlyphOutcome.noGlyph:
                    report.count(Degradation.noGlyph);
                    break;
                case GlyphOutcome.refused:
                    report.count(Degradation.glyphMiss);
                    break;
                case GlyphOutcome.full:
                    report.count(Degradation.glyphMiss);
                    report.anotherFrame = true;
                    break;
            }
        }

        static if (hasInterfaceFace!GlyphSource)
        {
            // An interface run in its cell rect (`textRunIn`): false when it
            // is not one, or the source has no face for it.
            private bool interfaceRunIn(in Rect r, scope const(char)[] text, in Visual v)
            {
                import sparkles.ui.pixel_geometry : alignOffsetPx;
                import sparkles.ui.style : uiStepOf;

                // A value, a path, a chord: the cell font (`D64`).
                if (!interfaceFaces || !text.length || v.fontRole == FontRole.uiMono || !textReady)
                    return false;
                const step = uiStepOf(v.fontRole, v.typeStep, v.fontScale);
                if (step < 0)
                    return false;
                const s = images.interfaceStep(step);
                if (!s.present)
                    return false;
                const bold = (v.styleBits & TextAttr.bold.bits) != 0;
                const box = pixelsOf(r);
                const runPx = v.textAlign == 0 ? 0
                    : interfaceRun(text, step, s, bold, 0, 0, v4(0), v4(0), draw: false);
                const x = box.x + cast(int) alignOffsetPx(v.textAlign, box.width, runPx);
                // The glyph box in the middle of the rows the layout gave it.
                const y = box.y + (box.height > s.size ? (box.height - s.size) / 2 : 0);
                const colour = rgba(v.fg, v.fgAlpha);
                const width = interfaceRun(text, step, s, bold, x, y, colour, backgroundOf(v),
                    draw: true);
                // The cell font's decorations, at their distance from its
                // baseline, from the run's.
                const metrics = images.textMetrics;
                const w = cast(int)(width + 0.5);
                if (v.underline != UnderlineStyle.none)
                    solid(Rect(x, y + s.ascent + metrics.underlineY - metrics.ascent, w,
                        metrics.underlineHeight), colour);
                if (v.styleBits & TextAttr.strikethrough.bits)
                    solid(Rect(x, y + s.ascent - s.size / 4, w, metrics.underlineHeight), colour);
                return true;
            }

            /*
            `text` in the interface face at `step`, its glyph box's top-left at
            (`x`, `top`); drawn when `draw`, else only measured. Returns its
            advance in pixels, unrounded. Clusters the face maps are shaped in
            runs of up to `maxClusterQuads` code points, so kerning holds
            within each; a longer run is cut after its last space where it
            has one, else at a cluster boundary; a run one call cannot
            shape whole (more glyphs than it holds) is shaped again in
            halves, between its clusters. One it lacks — an icon, a
            script it does not cover — is shaped alone in the cell font's
            faces and their fallbacks, on the run's baseline, advancing by its
            own advance. Bold without a bold face is the regular face drawn
            twice, a pixel apart. `direction` is the shaping direction of
            every piece; right to left, the pieces are laid from the run's
            right end leftwards, so the run still occupies
            [`x`, `x` + advance) in visual order. `spacing` follows each
            grapheme, inside the shaped pieces (`ClusterRequest.spacing`) and
            after a cluster drawn in the cell font alike.
            */
            private double interfaceRun(scope const(char)[] text, int step, in InterfaceStep s,
                bool bold, int x, int top, vec4 colour, vec4 background, bool draw,
                ClusterDirection direction = ClusterDirection.automatic, double spacing = 0)
            {
                const style = bold ? FaceStyle.bold : FaceStyle.regular;
                const doubled = draw && bold && !s.bold;
                // Right to left, each piece is placed from the run's end:
                // its total is measured first.
                // That pass is a measurement for this one, which counts what
                // it degrades: its own counts are not kept.
                const mirrored = draw && direction == ClusterDirection.rtl;
                double total = 0;
                if (mirrored)
                {
                    const counted = report;
                    total = interfaceRun(text, step, s, bold, 0, 0, colour, background,
                        false, direction, spacing);
                    report = counted;
                }
                double pen = 0;
                static int nearest(double v) => cast(int)(v >= 0 ? v + 0.5 : v - 0.5);
                // The left edge of a piece `width` wide at the pen.
                int leftOf(double width) => x + nearest(mirrored ? total - pen - width : pen);

                // `cps` shaped through `request`'s faces from the pen: what
                // became of it, the pen moved only when it was drawn.
                GlyphOutcome place(scope const(uint)[] cps, in GlyphRequest request)
                {
                    double advance = 0;
                    GlyphQuad[maxClusterQuads] quads;
                    size_t count;
                    const outcome = images.resolveCluster(ClusterRequest(cps, request, &advance,
                        !draw, direction, spacing), quads[], count);
                    if (outcome == GlyphOutcome.full)
                        report.anotherFrame = true;
                    if (outcome != GlyphOutcome.drawn)
                        return outcome;
                    if (draw)
                    {
                        const at = leftOf(advance);
                        foreach (ref q; quads[0 .. count])
                        {
                            emitQuad(at, top, s.size, q, request, s.ascent);
                            if (doubled && !q.colour)
                                emitQuad(at + 1, top, s.size, q, request, s.ascent);
                        }
                    }
                    pen += advance;
                    return GlyphOutcome.drawn;
                }

                uint[maxClusterQuads] run;
                size_t n;
                size_t cut; // the run's length after its last space, or 0
                size_t[maxClusterQuads] clusterAt; // where each of the run's clusters starts in it
                size_t clusters;

                // The run's clusters [c0, c1), ending at code point `to`,
                // shaped as one call; one the source cannot shape (more
                // glyphs than a call holds: a leading mark's dotted circle)
                // is shaped again in halves, split between its clusters.
                void placeClusters(size_t c0, size_t c1, size_t to)
                {
                    const from = clusterAt[c0];
                    auto request = GlyphRequest(cast(dchar) run[from], style, false, colour, background);
                    request.interfaceStep = cast(short) step;
                    const outcome = place(run[from .. to], request);
                    if (outcome == GlyphOutcome.drawn)
                        return;
                    if (outcome != GlyphOutcome.full && c1 - c0 > 1)
                    {
                        const mid = c0 + (c1 - c0) / 2;
                        placeClusters(c0, mid, clusterAt[mid]);
                        placeClusters(mid, c1, to);
                        return;
                    }
                    report.count(Degradation.glyphMiss);
                }

                void flushFirst(size_t count)
                {
                    if (!count)
                        return;
                    size_t k; // the clusters in run[0 .. count]
                    while (k < clusters && clusterAt[k] < count)
                        ++k;
                    placeClusters(0, k, count);
                    foreach (i; count .. n)
                        run[i - count] = run[i];
                    n -= count;
                    foreach (i; k .. clusters)
                        clusterAt[i - k] = clusterAt[i] - count;
                    clusters -= k;
                    cut = 0;
                }
                void flush() { flushFirst(n); }

                foreach (c; byGraphemeCluster(text))
                {
                    if (c.isEscape)
                        continue;
                    // One cluster may take a whole shaping call; a longer
                    // one, which no call shapes, draws its first code point
                    // unshaped, counted (`UVK19`).
                    dchar[maxClusterQuads] decoded;
                    const got = convertPrefix(c.slice, decoded[], UtfMode.replacement);
                    const cps = cast(const(uint)[]) decoded[0 .. got.written];
                    if (!cps.length)
                        continue;
                    const whole = got.consumed == c.slice.length;
                    bool mapped = whole;
                    foreach (cp; cps)
                        mapped &= !shownCodepoint(cp) || images.interfaceMaps(step, bold, cast(dchar) cp);
                    if (mapped)
                    {
                        if (n + cps.length > run.length)
                        {
                            // After the last space, so a word shapes whole.
                            flushFirst(cut ? cut : n);
                            if (n + cps.length > run.length)
                                flush();
                        }
                        clusterAt[clusters++] = n;
                        run[n .. n + cps.length] = cps[];
                        n += cps.length;
                        if (cps.length == 1 && cps[0] == ' ')
                            cut = n;
                        continue;
                    }
                    flush();
                    const cellsPx = (c.width > 0 ? c.width : 1) * m_.cellW;
                    const request = GlyphRequest(cast(dchar) cps[0], style, emojiPresentation(cps),
                        colour, background, cellsPx, s.size);
                    if (!whole)
                        report.count(Degradation.unshapedCluster);
                    else if (place(cps, request) == GlyphOutcome.drawn)
                        continue;
                    // One grapheme, its spacing after it in the run's direction:
                    // the glyph at the pen either way (right to left, the
                    // spacing is the slot's left part).
                    if (draw)
                        glyphAt(leftOf(cellsPx), top, s.size, request, s.ascent);
                    pen += cellsPx + spacing;
                }
                flush();
                return pen;
            }
        }
    }

    /// A line's pixels, from `lineRects`.
    void line(in Point from, in Point to, in Visual v, LineStyle style)
    {
        if (v.cellsOnly)
            return;
        const c = rgba(v.fg, v.fgAlpha);
        lineRects(px(from.x), py(from.y), px(to.x), style == LineStyle.wavy, m_.cellH,
            (Rect r) { solid(r, c); });
    }

    /// A one-pixel rule along `edge` of `rect` (`UIA2`).
    void rule(in Rect rect, RuleEdge edge, in Visual v)
    {
        if (v.cellsOnly)
            return;
        solid(ruleRect(pixelsOf(rect), edge), rgba(v.fg, v.fgAlpha));
    }

    /// A fill span to the pixel (`GLY8`): one solid rectangle at the
    /// fractions of its rect, from `fillSpanRect`.
    void fillSpan(in FillSpan s)
    {
        solid(fillSpanRect(pixelsOf(s.rect), s.from, s.to, s.axis), rgba(s.fg, s.fgAlpha));
    }

    /// A scrollbar's rail and thumb, from `scrollbarRail`; a bar that owns
    /// its rule shows that rule while idle.
    void scrollbar(in Scrollbar op)
    {
        const r = scrollbarRail(op, m_.cellW, m_.cellH, m_.originX + shiftX_,
            m_.originY + shiftY_, minThumbPx);
        if (!r.live)
            return;
        if (op.trackLit)
            solid(r.track, rgba(op.trackColor, cast(ubyte)(op.trackAlpha * op.fadePercent / 100)));
        else if (op.paintsIdleTrack)
            solid(ruleRect(pixelsOf(op.rect), op.edge), rgba(op.trackColor, op.trackAlpha));
        solid(r.thumb, rgba(op.fg, cast(ubyte)(op.fgAlpha * op.fadePercent / 100)));
    }

    /**
    The image `handle` placed in `r` by `fitRect`, clipped to `r` for
    `cover`, its texels times the foreground alpha (`UVK24`). An image the
    source cannot draw is the placeholder every canvas draws (`IMG4`),
    counted when it was too large or deferred (`UVK25`).
    */
    void image(in Rect r, ImageHandle handle, ImageFit fit, scope const(char)[] alt,
        in Visual v)
    {
        uint slot;
        Size size;
        static if (is(Images == U*, U))
            const outcome = images is null ? ImageOutcome.missing : images.resolve(handle, slot, size);
        else
            const outcome = images.resolve(handle, slot, size);
        if (outcome != ImageOutcome.drawn)
        {
            if (outcome == ImageOutcome.tooLarge)
                report.count(Degradation.imageTooLarge);
            else if (outcome == ImageOutcome.deferred)
            {
                report.count(Degradation.imageDeferred);
                report.anotherFrame = true;
            }
            paintImagePlaceholder(this, r, alt, v);
            return;
        }
        const placed = fitRect(pixelsOf(r), size, fit);
        const clipped = fit == ImageFit.cover;
        if (clipped)
            pushClip(r);
        emit(record(v4(placed.x, placed.y, placed.width, placed.height),
            v4(1, 1, 1, v.fgAlpha / 255.0f), v4(0), v4(QuadKind.image, 0, 0, 0), v4(0, 0, 1, 1)),
            BoundImages(image: slot));
        if (clipped)
            popClip();
    }

    /// Clips what follows to `r` intersected with every enclosing clip,
    /// where `r` lies under the shifts open now (`UVK13`).
    void pushClip(in Rect r)
    {
        clips_.put(ClipEntry(r, shiftX_, shiftY_));
        updateScissor();
    }

    /// ditto
    void popClip()
    {
        if (clips_.length)
            clips_.popBack();
        updateScissor();
    }

    /// Drops every clip open now, cell and pixel alike: for a client whose
    /// other renderer has one global scissor and resets it before painting
    /// chrome over a pane that clipped (`resetClip` in hue's raylib arm).
    void resetClips()
    {
        clips_.clear();
        hasPixelClip_ = false;
        updateScissor();
    }

    /// Moves what follows by `dx` and `dy` cells, each rounded to whole
    /// pixels half away from zero (`UVK14`).
    void pushShift(float dx, float dy)
    {
        const x = shiftPx(dx, m_.cellW), y = shiftPx(dy, m_.cellH);
        shifts_.put(ShiftEntry(x, y, false));
        shiftX_ += x;
        shiftY_ += y;
    }

    /// ditto — removes the nearest enclosing cell shift, even under a
    /// pixel offset: the entries above it keep their contribution, so a
    /// crossed pop cannot unbalance the stack for the rest of the frame.
    void popShift()
    {
        popKind(false);
    }

    private void popKind(bool pixel)
    {
        auto all = shifts_[];
        foreach_reverse (i, ref e; all)
            if (e.pixel == pixel)
            {
                shiftX_ -= e.x;
                shiftY_ -= e.y;
                foreach (j; i + 1 .. all.length)
                    all[j - 1] = all[j];
                shifts_.popBack();
                return;
            }
    }

    // -------------------------------------------------------------------
    // Pixel space, for a painter that already works in device pixels
    // (the terminal). Reuses the instance batcher; does not scale by cells.
    // -------------------------------------------------------------------

    /// A solid rectangle in device pixels, blended over what is there.
    /// `(x, y)` is relative to the frame origin plus any open pixel offset.
    void fillPx(int x, int y, int w, int h, vec4 colour)
    {
        solid(Rect(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, w, h), colour);
    }

    /// A rounded rectangle in device pixels, filled; `radius` pixels at each
    /// corner, half the shorter side making a circle or a pill.
    void roundedPx(int x, int y, int w, int h, float radius, vec4 colour)
    {
        if (colour.array[3] > 0)
            rounded(Rect(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, w, h), radius,
                colour, v4(0), 0);
    }

    /**
    The drop shadow of the rounded box at (`x`, `y`), `w` × `h` device
    pixels with corners of `radius`, as CSS's `box-shadow` draws one: the
    box grown by `spread` and moved by (`dx`, `dy`), blurred by `blur` (the
    CSS blur radius, twice the Gaussian's standard deviation), in `colour` —
    and only outside the box, which it never darkens (`UVK40`).
    */
    void shadowPx(int x, int y, int w, int h, float radius, float blur, float spread,
        vec4 colour, float dx = 0, float dy = 0)
    {
        if (colour.array[3] <= 0 || w <= 0 || h <= 0)
            return;
        const sigma = blur * 0.5f;
        const ox = dx < 0 ? -dx : dx, oy = dy < 0 ? -dy : dy;
        const reach = spread + 3.0f * sigma + (ox > oy ? ox : oy) + 1.0f;
        emit(record(v4(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, w, h), colour,
            v4(sigma, spread, dx, dy), v4(QuadKind.shadow, radius, 0, reach)));
    }

    /**
    Erases what lies outside the rounded box at (`x`, `y`), `w` × `h` device
    pixels with corners of `radius`, within the box's bounds: its corners'
    outsides become transparent and the pixels the arcs cross keep only the
    part inside (`UVK41`). Pixels outside the bounds are not touched.
    */
    void eraseOutsidePx(int x, int y, int w, int h, float radius)
    {
        if (w <= 0 || h <= 0 || radius <= 0)
            return;
        emit(record(v4(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, w, h), v4(0, 0, 0, 1),
            v4(0), v4(QuadKind.outside, radius, 0, 0)), BoundImages.init, true);
    }

    /// The rectangle's one-pixel border, inside the box, corners drawn once.
    void outlinePx(int x, int y, int w, int h, vec4 colour)
    {
        if (w <= 0 || h <= 0)
            return;
        fillPx(x, y, w, 1, colour);
        if (h > 1)
            fillPx(x, y + h - 1, w, 1, colour);
        if (h > 2 && w > 0)
        {
            fillPx(x, y + 1, 1, h - 2, colour);
            if (w > 1)
                fillPx(x + w - 1, y + 1, 1, h - 2, colour);
        }
    }

    /// Replaces the pixel clip. Coordinates are target pixels, not moved by
    /// a later offset — a pane's scissor stays put while its content shifts.
    void clipPx(int x, int y, int w, int h)
    {
        pixelClip_ = ScissorBox(m_.originX + x, m_.originY + y, w, h);
        hasPixelClip_ = true;
        updateScissor();
    }

    /// ditto
    void unclipPx()
    {
        hasPixelClip_ = false;
        updateScissor();
    }

    /// Moves what follows by `dx` and `dy` device pixels. Nests with
    /// `pushShift`.
    void pushOffsetPx(int dx, int dy)
    {
        shifts_.put(ShiftEntry(dx, dy, true));
        shiftX_ += dx;
        shiftY_ += dy;
    }

    /// ditto — removes the nearest enclosing pixel offset, even under a
    /// cell shift (see `popShift`).
    void popOffsetPx()
    {
        popKind(true);
    }

    /**
    An image quad in device pixels. `slot` is the bound image number;
    `(sx, sy, sw, sh)` is the source rectangle in the image's pixels,
    `imgW` × `imgH` the image's size. `tint.w` is the alpha.
    */
    void imageQuadPx(uint slot, int x, int y, int w, int h,
        int sx, int sy, int sw, int sh, int imgW, int imgH, vec4 tint)
    {
        if (w <= 0 || h <= 0 || imgW <= 0 || imgH <= 0 || slot == 0)
            return;
        const u0 = sx / cast(float) imgW, v0 = sy / cast(float) imgH;
        const u1 = (sx + sw) / cast(float) imgW, v1 = (sy + sh) / cast(float) imgH;
        emit(record(v4(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, w, h),
            tint, v4(0), v4(QuadKind.image, 0, 0, 0), v4(u0, v0, u1, v1)),
            BoundImages(image: slot));
    }

    /**
    An image the source resolves, drawn in device pixels from a source
    sub-rectangle. A handle that is not resident counts the same way
    `image` does and draws nothing.
    */
    void imageSourcePx(ImageHandle handle, int x, int y, int w, int h,
        int sx, int sy, int sw, int sh)
    {
        uint slot;
        Size size;
        if (resolveCounted(handle, slot, size))
            imageQuadPx(slot, x, y, w, h, sx, sy, sw, sh, size.width, size.height, v4(1, 1, 1, 1));
    }

    /**
    The source rectangle (`sx`, `sy`, `sw`, `sh`) of the image `handle`
    drawn into the box at (`x`, `y`), `w` × `h` device pixels, then moved by
    the linear map `linear` — `xx`, `xy`, `yx`, `yy`, so a point `d` from the
    box's centre lands at `(xx·dx + xy·dy, yx·dx + yy·dy)` from it — and
    times `alpha`. `rotationMap(θ)` turns the image θ radians clockwise on
    screen about its centre. Filtered as `image` is, its edges fade over one
    display pixel however the map turns them (`UVK44`). A handle that is not
    resident counts as `imageSourcePx`'s does and draws nothing, and so
    does a map that collapses the box: one whose box, in display pixels,
    covers less than `minMappedArea`. Its samples keep to the source
    rectangle's texels, so a crop shows nothing of its neighbours.
    */
    void imageMappedPx(ImageHandle handle, float x, float y, float w, float h, vec4 linear,
        int sx, int sy, int sw, int sh, float alpha = 1)
    {
        uint slot;
        Size size;
        // Every comparison with NaN is false, so each test is the positive
        // one: a NaN or an infinity fails it and draws nothing.
        static bool finite(float v) => v > -float.infinity && v < float.infinity;
        if (!(w > 0 && h > 0 && alpha > 0 && finite(x) && finite(y) && finite(w) && finite(h)
                && finite(alpha)) || !resolveCounted(handle, slot, size))
            return;
        // Collapsed by what the box covers in display pixels, as the
        // shader decides it, not by the map's determinant: a large box
        // under a small map can be a whole pixel.
        if (mappedBoxCollapses(mappedHalfX(w / 2, linear), mappedHalfY(h / 2, linear)))
            return;
        // A display pixel past each pair of edges, in the box's own units.
        const outsets = mappedOutsets(w / 2, h / 2, linear).array;
        if (!(outsets[0] < float.infinity && outsets[1] < float.infinity))
            return;
        const iw = size.width, ih = size.height;
        emit(record(v4(m_.originX + shiftX_ + x, m_.originY + shiftY_ + y, w, h),
            v4(0.5f / iw, 0.5f / ih, 0, alpha), linear, v4(QuadKind.image, 1, outsets[1], outsets[0]),
            v4(sx / cast(float) iw, sy / cast(float) ih, (sx + sw) / cast(float) iw,
                (sy + sh) / cast(float) ih)),
            BoundImages(image: slot));
    }

    // Resolves `handle`, counting an image that cannot be drawn this frame
    // (`UVK25`): true when it is resident in `slot`.
    private bool resolveCounted(ImageHandle handle, out uint slot, out Size size)
    {
        static if (is(Images == U*, U))
            const outcome = images is null ? ImageOutcome.missing : images.resolve(handle, slot, size);
        else
            const outcome = images.resolve(handle, slot, size);
        if (outcome == ImageOutcome.tooLarge)
            report.count(Degradation.imageTooLarge);
        else if (outcome == ImageOutcome.deferred)
        {
            report.count(Degradation.imageDeferred);
            report.anotherFrame = true;
        }
        return outcome == ImageOutcome.drawn;
    }

    /**
    An effect bracket is recorded (`brackets`), its draws in runs of their
    own, for the canvas to run the effect over, nested ones included
    (`EFX11`); one naming no effect, or nested past `maxEffectDepth`, draws
    its contents unaffected and counts once (`UVK15`).
    */
    void pushEffect(in Rect r, EffectId id)
    {
        const level = effectDepth_++;
        if (level >= maxEffectDepth || !id.valid)
        {
            report.count(Degradation.effect);
            if (level < maxEffectDepth)
                open_[level] = noBracket;
            return;
        }
        // Never past the target: a bracket over a whole window gets exactly
        // the window, the partial cell at its edge included.
        const x0 = clampTo(px(r.x), target_.width), y0 = clampTo(py(r.y), target_.height);
        const x1 = clampTo(px(r.x) + r.width * m_.cellW, target_.width);
        const y1 = clampTo(py(r.y) + r.height * m_.cellH, target_.height);
        open_[level] = cast(uint) brackets_.length;
        brackets_.put(EffectBracket(id, cast(uint) runs_.length, cast(uint) runs_.length,
            ScissorBox(x0, y0, x1 - x0, y1 - y0), Size(r.width, r.height)));
        breakRun_ = true;
    }

    /// ditto
    void popEffect()
    {
        if (effectDepth_ == 0)
            return;
        const level = --effectDepth_;
        if (level >= maxEffectDepth || open_[level] == noBracket)
            return;
        close(open_[level]);
        breakRun_ = true;
    }

    private static int clampTo(int v, int hi) => v < 0 ? 0 : v > hi ? hi : v;

    /// A run's extent in cells, as layout measured it.
    Size measure(scope const(char)[] text) const => Size(cast(int) visibleWidth(text), 1);

    // -------------------------------------------------------------------

    private int px(int cx) const => m_.originX + shiftX_ + cx * m_.cellW;
    private int py(int cy) const => m_.originY + shiftY_ + cy * m_.cellH;

    private Rect pixelsOf(in Rect r) const
        => Rect(px(r.x), py(r.y), r.width * m_.cellW, r.height * m_.cellH);

    private Visual densityScaled(in Visual v) const
    {
        Visual s = v;
        if (m_.density == 1)
            return s;
        s.borderRadius = densityPx(v.borderRadius, m_.density);
        s.shadow.dx = densityPx(v.shadow.dx, m_.density);
        s.shadow.dy = densityPx(v.shadow.dy, m_.density);
        s.shadow.blur = densityPx(v.shadow.blur, m_.density);
        s.drawHeight = densityPx(v.drawHeight, m_.density);
        s.drawWidth = densityPx(v.drawWidth, m_.density);
        s.drawInset = densityPx(v.drawInset, m_.density);
        return s;
    }

    private void updateScissor()
    {
        if (!clips_.length)
        {
            scissor_ = ScissorBox(0, 0, target_.width, target_.height);
            clipped_ = target_.width <= 0 || target_.height <= 0;
        }
        else
            clipped_ = !scissorBoxOfStack(clips_[], m_.originX, m_.originY, m_.cellW, m_.cellH,
                target_.width, target_.height, scissor_);
        if (hasPixelClip_ && !clipped_)
            clipped_ = !intersectScissor(scissor_, pixelClip_);
    }

    private static bool intersectScissor(ref ScissorBox box, in ScissorBox clip)
        @safe pure nothrow @nogc
    {
        const x0 = box.x > clip.x ? box.x : clip.x;
        const y0 = box.y > clip.y ? box.y : clip.y;
        const x1 = box.x + box.w < clip.x + clip.w ? box.x + box.w : clip.x + clip.w;
        const y1 = box.y + box.h < clip.y + clip.h ? box.y + box.h : clip.y + clip.h;
        if (x1 <= x0 || y1 <= y0)
            return false;
        box = ScissorBox(x0, y0, x1 - x0, y1 - y0);
        return true;
    }

    private void solid(in Rect r, vec4 colour)
    {
        if (!r.empty && colour.array[3] > 0)
            emit(record(v4(r.x, r.y, r.width, r.height), colour, v4(0),
                v4(QuadKind.solid, 0, 0, 0)));
    }

    private void rounded(in Rect r, float radius, vec4 fill, vec4 edge, float thickness)
    {
        if (!r.empty)
            emit(record(v4(r.x, r.y, r.width, r.height), fill, edge,
                v4(QuadKind.roundedBox, radius, thickness, thickness + 1)));
    }

    // Every field given: a vector left out of a literal starts as NaN.
    private static Instance record(vec4 box, vec4 fill, vec4 edge, vec4 shape,
        vec4 texRect = v4(0))
    {
        Instance i;
        i.box = box;
        i.fill = fill;
        i.edge = edge;
        i.shape = shape;
        i.texRect = texRect;
        return i;
    }

    // Appends `i`, starting a run where the scissor, the images or the blend
    // change.
    private void emit(in Instance i, BoundImages bound = BoundImages.init, bool erase = false)
    {
        if (clipped_)
            return;
        auto all = runs_[];
        if (!all.length || breakRun_ || all[$ - 1].scissor != scissor_
            || all[$ - 1].images != bound || all[$ - 1].erase != erase)
            runs_.put(DrawRun(cast(uint) instances_.length, 0, scissor_, bound, erase));
        breakRun_ = false;
        instances_.put(i);
        ++runs_[][$ - 1].count;
    }
}

static assert(isCanvas!(Painter!NoImages));

// `UVK1`: every optional method, so the interpreter hands it every operation.
static assert(__traits(hasMember, Painter!NoImages, "textRunIn")
    && __traits(hasMember, Painter!NoImages, "rule")
    && __traits(hasMember, Painter!NoImages, "scrollbar")
    && __traits(hasMember, Painter!NoImages, "image")
    && __traits(hasMember, Painter!NoImages, "pushClip") && __traits(hasMember, Painter!NoImages, "popClip")
    && __traits(hasMember, Painter!NoImages, "pushShift") && __traits(hasMember, Painter!NoImages, "popShift")
    && __traits(hasMember, Painter!NoImages, "pushEffect") && __traits(hasMember, Painter!NoImages, "popEffect"));

/**
The linear map, for `Painter.imageMappedPx`, that turns by `radians`
clockwise on screen (y grows downward): `(cos, −sin, sin, cos)`.
*/
vec4 rotationMap(double radians) @safe pure nothrow @nogc
{
    const c = cast(float) cos(radians), s = cast(float) sin(radians);
    return v4(c, -s, s, c);
}

///
@("ui_vulkan.painter.rotationMap.turnsClockwiseOnScreen")
@safe pure nothrow @nogc
unittest
{
    import std.math : isClose, PI;
    assert(rotationMap(0).array == [1, 0, 0, 1]);
    // A quarter turn takes the right-hand point (1, 0) down to (0, 1).
    const q = rotationMap(PI / 2).array;
    assert(isClose(q[2], 1) && isClose(q[0] + 1, 1, 0, 1e-6));
}

version (unittest)
{
    import sparkles.ui.style : BorderStyle, BoxBorder, Shadow;
    import sparkles.ui.geometry : Insets;

    // An image source of two images: 1 is resident, 2 is too large, 3 is
    // over the budget.
    private struct TwoImages
    {
        ImageOutcome resolve(ImageHandle h, out uint slot, out Size size) const
            @safe pure nothrow @nogc
        {
            if (h.index == 1)
            {
                slot = 7;
                size = Size(40, 20);
                return ImageOutcome.drawn;
            }
            return h.index == 2 ? ImageOutcome.tooLarge
                : h.index == 3 ? ImageOutcome.deferred : ImageOutcome.missing;
        }
    }

    private enum FrameMetrics metrics10x20 = FrameMetrics(cellW: 10, cellH: 20, originX: 5, originY: 3);

    private bool boxIs(in Instance i, int x, int y, int w, int h) @safe pure nothrow @nogc
        => i.box.array == [cast(float) x, y, w, h];
}

@("ui_vulkan.painter.aPlainFillIsOneSolidRecordOverItsPixels")
@safe pure nothrow @nogc
unittest
{
    Painter!NoImages p;
    p.begin(Size(200, 100), metrics10x20);
    p.fillRect(Rect(1, 2, 3, 1), Visual(bg: RgbColor(10, 20, 30), bgAlpha: 128, hasBg: true));
    assert(p.instances.length == 1 && p.runs.length == 1);
    const i = p.instances[0];
    assert(boxIs(i, 15, 43, 30, 20), "cell (1, 2) at origin (5, 3) of 10 × 20 cells");
    assert(i.shape.array[0] == QuadKind.solid);
    assert(i.fill.array == [10 / 255.0f, 20 / 255.0f, 30 / 255.0f, 128 / 255.0f]);
    assert(i.edge.array == [0, 0, 0, 0] && i.texRect.array == [0, 0, 0, 0]);
    assert(p.runs[0].scissor == ScissorBox(0, 0, 200, 100), "no clip: the whole target");

    p.fillRect(Rect(0, 0, 1, 1), Visual.init);
    assert(p.instances.length == 1, "nothing to paint, nothing recorded");
}

@("ui_vulkan.painter.pixelFillsDoNotScaleByCells")
@safe pure nothrow @nogc
unittest
{
    // `UVK35`: a pixel fill is the rectangle given, plus the frame origin
    // and any open pixel offset, not a cell rectangle.
    Painter!NoImages p;
    p.begin(Size(200, 100), metrics10x20);
    const c = rgba(RgbColor(10, 20, 30), 128);
    p.fillPx(4, 6, 3, 2, c);
    assert(p.instances.length == 1);
    assert(boxIs(p.instances[0], 9, 9, 3, 2), "origin (5, 3) plus (4, 6)");
    assert(p.instances[0].fill.array[3] == 128 / 255.0f);

    p.pushOffsetPx(10, 1);
    p.fillPx(0, 0, 1, 1, c);
    assert(boxIs(p.instances[1], 15, 4, 1, 1));
    p.popOffsetPx();

    p.outlinePx(4, 6, 5, 4, c);
    assert(p.instances.length == 6, "four border rects, corners once");

    p.clipPx(2, 2, 8, 6);
    p.fillPx(0, 0, 1, 1, c);
    assert(p.runs[$ - 1].scissor == ScissorBox(7, 5, 8, 6));
    p.unclipPx();
    p.fillPx(0, 0, 1, 1, c);
    assert(p.runs[$ - 1].scissor == ScissorBox(0, 0, 200, 100));

    p.imageQuadPx(3, 1, 2, 4, 5, 2, 1, 2, 2, 8, 4, v4(1, 1, 1, 1));
    const q = p.instances[$ - 1];
    assert(q.shape.array[0] == QuadKind.image);
    assert(q.texRect.array == [2 / 8.0f, 1 / 4.0f, 4 / 8.0f, 3 / 4.0f]);
    assert(p.runs[$ - 1].images.image == 3);
}

@("ui_vulkan.painter.aMappedImageCarriesItsMap")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: one image record, its box where an unmapped one would be,
    // the map in `edge`, flagged in `shape.y`, reaching a display pixel
    // past its edges whichever way the map turns them.
    import std.math : PI, SQRT2;

    Painter!TwoImages p;
    p.begin(Size(400, 300), metrics10x20);
    const turn = rotationMap(PI / 6);
    p.imageMappedPx(ImageHandle(1, 1), 10.5f, 20, 40, 20, turn, 0, 0, 20, 20, 0.5f);
    assert(p.instances.length == 1 && p.runs[0].images.image == 7);
    const i = p.instances[0];
    assert(i.box.array == [15.5f, 23, 40, 20], "origin (5, 3) plus (10.5, 20)");
    assert(i.edge == turn && i.fill.array[3] == 0.5f);
    assert(i.shape.array[0] == QuadKind.image && i.shape.array[1] == 1);
    assert(i.shape.array[3] >= 1 && i.shape.array[3] <= SQRT2 + 1e-5f);
    assert(i.texRect.array == [0, 0, 0.5f, 1], "half of the 40 × 20 image");
    assert(i.fill.array[0 .. 2] == [0.5f / 40, 0.5f / 20], "its half texel, to keep samples in the crop");

    // Twice the size: half a pixel of the box is a display pixel.
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, v4(2, 0, 0, 2), 0, 0, 40, 20);
    assert(p.instances[1].shape.array[3] < 1);

    // Nothing for a collapsing map, an image that is not resident, or no alpha.
    FrameReport before = p.report;
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, v4(1, 1, 1, 1), 0, 0, 40, 20);
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, turn, 0, 0, 40, 20, 0);
    p.imageMappedPx(ImageHandle(3, 1), 0, 0, 4, 4, turn, 0, 0, 40, 20);
    assert(p.instances.length == 2);
    assert(p.report[Degradation.imageDeferred] == before[Degradation.imageDeferred] + 1);
    assert(p.report.anotherFrame);

    // Nor for a place, a size or an alpha that is not a finite number.
    foreach (bad; [float.nan, float.infinity, -float.infinity])
    {
        p.imageMappedPx(ImageHandle(1, 1), bad, 0, 4, 4, turn, 0, 0, 40, 20);
        p.imageMappedPx(ImageHandle(1, 1), 0, bad, 4, 4, turn, 0, 0, 40, 20);
        p.imageMappedPx(ImageHandle(1, 1), 0, 0, bad, 4, turn, 0, 0, 40, 20);
        p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, bad, turn, 0, 0, 40, 20);
        p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, turn, 0, 0, 40, 20, bad);
    }
    assert(p.instances.length == 2, "a record from a non-finite argument");
}

@("ui_vulkan.painter.aMinifyingMapIsNotACollapse")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: whether a map collapses the box is a question of what it
    // covers, not of its map's scale. 1024 × 1024 minified to one display
    // pixel has a determinant of 2⁻²⁰ and is drawn, a display pixel of
    // outset being 1024 of the box's units; a map whose rows are parallel
    // is not, however large.
    Painter!TwoImages p;
    p.begin(Size(400, 300), metrics10x20);
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 1024, 1024, v4(1 / 1024.0f, 0, 0, 1 / 1024.0f), 0, 0, 40, 20);
    assert(p.instances.length == 1, "a minified box is drawn");
    assert(p.instances[0].shape.array[2 .. 4] == [1024.0f, 1024.0f]);
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, v4(1e-4f, 2e-4f, 1e-4f, 2e-4f), 0, 0, 40, 20);
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, v4(1e4f, 2e4f, 1e4f, 2e4f), 0, 0, 40, 20);
    p.imageMappedPx(ImageHandle(1, 1), 0, 0, 4, 4, v4(0, 0, 0, 0), 0, 0, 40, 20);
    assert(p.instances.length == 1, "parallel rows collapse the box at any scale");
}

@("ui_vulkan.painter.aMappedPixelSurvivesPainterAndShader")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: whether a mapped box is drawn, and how much of a pixel it
    // covers, follow from its half-extents in display pixels, so a box
    // mapped onto a whole pixel is that pixel, through the painter's
    // admission and the shader's coverage both, however small its map's
    // determinant: 2²¹ × 2²¹ shrunk 2²¹ times (2⁻⁴²), and 2²⁰ × 1
    // squeezed 2²⁰ times along x alone (2⁻²⁰, one stretch a millionth of
    // the other).
    import sparkles.shaders : v2;
    import sparkles.ui_vulkan.shading : mappedBoxCoverage;

    Painter!TwoImages p;
    p.begin(Size(400, 300), metrics10x20);
    enum float big = 1 << 21, wide = 1 << 20;
    p.imageMappedPx(ImageHandle(1, 1), 60.5f - big / 2, 40.5f - big / 2, big, big,
        v4(1 / big, 0, 0, 1 / big), 0, 0, 40, 20);
    p.imageMappedPx(ImageHandle(1, 1), 60.5f - wide / 2, 40, wide, 1, v4(1 / wide, 0, 0, 1), 0, 0, 40, 20);
    assert(p.instances.length == 2, "neither box is collapsed");
    foreach (k; 0 .. 2)
    {
        const i = p.instances[k];
        const b = i.box.array;
        const centre = v2(b[0] + b[2] / 2, b[1] + b[3] / 2);
        assert(mappedBoxCoverage(centre, i.box, i.edge) == 1, "the pixel, whole");
        foreach (n; [v2(-1, 0), v2(1, 0), v2(0, -1), v2(0, 1)])
            assert(mappedBoxCoverage(v2(centre.array[0] + n.array[0], centre.array[1] + n.array[1]),
                i.box, i.edge) == 0, "its neighbours, empty");
    }
    // The quad reaches a display pixel past each pair of edges, in that
    // pair's own units: 2²⁰ of the wide box's x, 1 of its y.
    const anisotropic = p.instances[1].shape.array;
    assert(anisotropic[3] == wide && anisotropic[2] == 1);
}

@("ui_vulkan.painter.pixelAndCellShiftsDoNotStealEachOther")
@safe pure nothrow @nogc
unittest
{
    // A cell shift and a pixel offset share one stack. A crossed pop
    // takes the nearest entry of its own kind out from under the other:
    // the pixel offset keeps contributing until its own pop.
    Painter!NoImages p;
    p.begin(Size(200, 100), metrics10x20);
    const c = rgba(RgbColor(10, 20, 30), 128);
    p.pushShift(1, 0); // one 10 px cell
    p.pushOffsetPx(3, 0);
    p.popShift(); // crossed: removes the cell shift under the pixel offset
    p.fillPx(0, 0, 1, 1, c);
    assert(boxIs(p.instances[0], 8, 3, 1, 1), "origin 5 + pixel 3 only");
    p.popOffsetPx();
    p.fillPx(0, 0, 1, 1, c);
    assert(p.instances.length == 2);
    assert(boxIs(p.instances[1], 5, 3, 1, 1), "both popped: the origin only");
}

@("ui_vulkan.painter.runsBreakWhereTheImageChangesAndNeverReorder")
@safe pure nothrow @nogc
unittest
{
    // `UVK5`, canvas scenario 6's shape: image A, a fill, image A again. A
    // batcher that grouped by bound image would draw the fill last.
    Painter!TwoImages p;
    p.begin(Size(400, 300), metrics10x20);
    const v = Visual(bg: RgbColor(255, 0, 0), hasBg: true);
    p.image(Rect(0, 0, 4, 1), ImageHandle(1, 1), ImageFit.fill, "a", Visual.init);
    p.fillRect(Rect(1, 0, 4, 1), v);
    p.image(Rect(2, 0, 4, 1), ImageHandle(1, 1), ImageFit.fill, "a", Visual.init);
    assert(p.instances.length == 3 && p.runs.length == 3);
    assert(p.runs[0].images.image == 7 && p.runs[1].images.image == 0 && p.runs[2].images.image == 7);
    assert(p.instances[0].shape.array[0] == QuadKind.image);
    assert(p.instances[1].shape.array[0] == QuadKind.solid);
    assert(p.runs[2].first == 2 && p.runs[2].count == 1);

    // Two fills in a row share a run.
    p.fillRect(Rect(0, 1, 1, 1), v);
    p.fillRect(Rect(1, 1, 1, 1), v);
    assert(p.runs.length == 4 && p.runs[3].count == 2);
}

@("ui_vulkan.painter.clipsNestAndStayWhereTheyWerePushed")
@safe pure nothrow @nogc
unittest
{
    // `UVK13`/`UVK14`: a viewport clip, a half-row shift, a nested clip
    // inside it — the nested one moves with the content, the outer stays.
    Painter!NoImages p;
    p.begin(Size(800, 600), FrameMetrics(cellW: 10, cellH: 20));
    p.pushClip(Rect(0, 1, 30, 4));
    p.pushShift(0, -0.5f);
    p.pushClip(Rect(0, 2, 30, 2));
    p.fillRect(Rect(0, 0, 100, 100), Visual(hasBg: true, bgAlpha: 255));
    assert(p.runs[$ - 1].scissor == ScissorBox(0, 30, 300, 40));
    assert(boxIs(p.instances[$ - 1], 0, -10, 1000, 2000), "the fill moved by the shift");
    p.popClip();
    p.popShift();
    p.fillRect(Rect(0, 0, 1, 1), Visual(hasBg: true, bgAlpha: 255));
    assert(p.runs[$ - 1].scissor == ScissorBox(0, 20, 300, 80));
    assert(boxIs(p.instances[$ - 1], 0, 0, 10, 20));

    // A clip disjoint from its parent leaves nothing to draw.
    p.pushClip(Rect(40, 40, 2, 2));
    const before = p.instances.length;
    p.fillRect(Rect(40, 40, 2, 2), Visual(hasBg: true, bgAlpha: 255));
    assert(p.instances.length == before);
}

@("ui_vulkan.painter.shiftsRoundHalfAwayFromZeroAndAdd")
@safe pure nothrow @nogc
unittest
{
    // `UVK14`, canvas scenario 5: an odd cell width.
    Painter!NoImages p;
    p.begin(Size(100, 100), FrameMetrics(cellW: 9, cellH: 20));
    p.pushShift(0.5f, 0);
    p.pushShift(-0.5f, 0);
    p.pushShift(0.5f, 0);
    p.fillRect(Rect(1, 0, 1, 1), Visual(hasBg: true, bgAlpha: 255));
    assert(boxIs(p.instances[0], 9 + 5, 0, 9, 20), "+5 − 5 + 5");
}

@("ui_vulkan.painter.bordersAreTheSharedGeometrysPixels")
@safe pure nothrow @nogc
unittest
{
    // `UVK10`: the records of a dashed border are `borderRects`' rectangles.
    Painter!NoImages p;
    p.begin(Size(400, 300), metrics10x20);
    const border = BoxBorder(width: Insets.all(1), style: BorderStyle.dashed,
        color: RgbColor(1, 2, 3));
    p.fillRect(Rect(1, 1, 6, 3), Visual(border: border));
    Rect[64] want;
    size_t n;
    borderRects(Rect(15, 23, 60, 60), Insets.all(1), BorderStyle.dashed, 10, 20,
        (Rect r) { want[n++] = r; });
    assert(n > 4 && p.instances.length == n);
    foreach (k, r; want[0 .. n])
        assert(boxIs(p.instances[k], r.x, r.y, r.width, r.height));
}

@("ui_vulkan.painter.roundedBoxesAndShadows")
@safe pure nothrow @nogc
unittest
{
    Painter!NoImages p;
    p.begin(Size(400, 300), FrameMetrics(cellW: 10, cellH: 20, density: 2));
    const v = Visual(bg: RgbColor(9, 9, 9), hasBg: true, borderRadius: 6,
        border: BoxBorder(width: Insets.all(1), style: BorderStyle.solid),
        shadow: Shadow(dy: 2, blur: 3, alpha: 0x40));
    p.fillRect(Rect(1, 1, 6, 3), v);
    assert(p.instances.length == 2, "the shadow, then the box and its ring in one record");
    const shadow = p.instances[0], box = p.instances[1];
    // Density 2: dy 4, blur 6 — three pixels left, six wider, three longer.
    assert(boxIs(shadow, 7, 24, 66, 63) && shadow.shape.array[0] == QuadKind.roundedBox);
    assert(boxIs(box, 10, 20, 60, 60));
    assert(box.shape.array == [QuadKind.roundedBox, 12, 2, 3], "radius 12, a 2 px ring");
}

@("ui_vulkan.painter.aGlyphFrameIsOneRing")
@safe pure nothrow @nogc
unittest
{
    // A box inside a glyph frame with a border draws that frame: one record,
    // its fill and ring at the glyphs' lines, square too; what carries
    // `cellsOnly` — the glyphs, the fills behind them — draws nothing.
    Painter!NoImages p;
    p.begin(Size(400, 300), FrameMetrics(cellW: 10, cellH: 20, density: 2));
    const ring = BoxBorder(width: Insets.all(1), style: BorderStyle.solid);
    p.fillRect(Rect(1, 1, 6, 3), Visual(bg: RgbColor(9, 9, 9), hasBg: true, border: ring,
        insideGlyphFrame: true));
    assert(p.instances.length == 1);
    assert(boxIs(p.instances[0], 15, 30, 50, 40), "inset half a cell to the glyphs' lines");
    assert(p.instances[0].shape.array == [QuadKind.roundedBox, 0, 2, 3], "square, a 2 px ring");

    p.fillRect(Rect(1, 1, 6, 1), Visual(bg: RgbColor(9, 9, 9), hasBg: true, cellsOnly: true));
    p.textRun(Point(1, 1), "╭──╮", Visual(cellsOnly: true));
    p.textRunIn(Rect(1, 1, 4, 1), "╭──╮", Visual(cellsOnly: true));
    p.glyph(Point(1, 1), '│', Visual(cellsOnly: true));
    p.rule(Rect(1, 1, 4, 1), RuleEdge.top, Visual(cellsOnly: true));
    p.line(Point(1, 1), Point(4, 1), Visual(cellsOnly: true), LineStyle.solid);
    assert(p.instances.length == 1 && p.report[Degradation.glyphMiss] == 0,
        "the glyph frame is a cell target's");
}

@("ui_vulkan.painter.textAndEffectsDegradeVisibly")
@safe pure nothrow @nogc
unittest
{
    // `UVK15`–`UVK17`, canvas scenario 14.
    Painter!NoImages p;
    p.begin(Size(400, 300), metrics10x20);
    p.pushEffect(Rect(0, 0, 4, 4), EffectId.init);
    p.fillRect(Rect(0, 0, 2, 2), Visual(hasBg: true, bgAlpha: 255));
    p.popEffect();
    assert(p.instances.length == 1, "the contents, unaffected");
    assert(p.brackets.length == 0, "no effect named: nothing to run");
    p.textRunIn(Rect(0, 0, 4, 1), "Logs", Visual(fontRole: FontRole.ui));
    p.textRunIn(Rect(0, 1, 4, 1), "code", Visual(fontRole: FontRole.code));
    p.glyph(Point(0, 2), 'x', Visual.init);
    assert(p.report[Degradation.effect] == 1);
    assert(p.report[Degradation.missingFace] == 1);
    assert(p.report[Degradation.glyphMiss] == 3);
    assert(p.instances.length == 1 && !p.report.anotherFrame);
}

@("ui_vulkan.painter.imagesPlaceAndDegrade")
@safe pure nothrow @nogc
unittest
{
    Painter!TwoImages p;
    p.begin(Size(400, 300), metrics10x20);

    // `UVK24`: `contain` letterboxes a 40 × 20 image into a 60 × 20 rect.
    p.image(Rect(0, 0, 6, 1), ImageHandle(1, 1), ImageFit.contain, null, Visual(fgAlpha: 128));
    assert(boxIs(p.instances[0], 15, 3, 40, 20));
    assert(p.instances[0].fill.array[3] == 128 / 255.0f);
    assert(p.instances[0].texRect.array == [0, 0, 1, 1]);

    // `cover` is clipped to its rect.
    p.image(Rect(0, 1, 1, 1), ImageHandle(1, 1), ImageFit.cover, null, Visual.init);
    assert(p.runs[$ - 1].scissor == ScissorBox(5, 23, 10, 20));

    // `UVK25`: too large and deferred draw the placeholder and count.
    const n = p.instances.length;
    const bg = Visual(bg: RgbColor(1, 1, 1), hasBg: true);
    p.image(Rect(0, 2, 6, 3), ImageHandle(2, 1), ImageFit.contain, "big", bg);
    p.image(Rect(0, 5, 6, 3), ImageHandle(3, 1), ImageFit.contain, "later", bg);
    assert(p.instances.length == n + 2, "each placeholder's box");
    assert(p.report[Degradation.imageTooLarge] == 1 && p.report[Degradation.imageDeferred] == 1);
    assert(p.report.anotherFrame, "a deferred image asks for the frame that uploads it");
}

version (unittest)
{
    // A glyph source whose every glyph is a 4 × 6 box with bearings (1, 5),
    // on page 2; `x` has no glyph; the face style chosen is recorded.
    private struct FakeGlyphs
    {
        FaceStyle lastStyle;

        ImageOutcome resolve(ImageHandle, out uint, out Size) const @safe pure nothrow @nogc
            => ImageOutcome.missing;

        bool lastEmoji;

        GlyphOutcome resolveGlyph(in GlyphRequest r, out GlyphQuad q) @safe pure nothrow @nogc
        {
            lastStyle = r.style;
            lastEmoji = r.emoji;
            if (r.cp == 'x')
                return GlyphOutcome.noGlyph;
            if (r.cp == ' ')
                return GlyphOutcome.blank;
            q = r.emoji ? GlyphQuad(3, true, v4(0, 0, 0.5f, 0.5f), 16, 16, 0, 14)
                : GlyphQuad(2, false, v4(0, 0, 0.25f, 0.25f), 4, 6, 1, 5);
            return GlyphOutcome.drawn;
        }

        TextMetrics textMetrics() const @safe pure nothrow @nogc
            => TextMetrics(present: true, ascent: 15, underlineY: 17, underlineHeight: 1,
                strikeY: 10);
    }
}

@("ui_vulkan.painter.aRunPlacesEachClusterInItsCells")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.term_style : TextAttr;

    // `UVK19`, `UVK21`: clusters advance by their display width; each glyph's
    // box sits at the pen plus its bearing, up from the cell's baseline.
    Painter!FakeGlyphs p;
    p.begin(Size(200, 100), metrics10x20); // origin (5, 3), 10 × 20 cells
    const v = Visual(fg: RgbColor(255, 255, 255), fgAlpha: 255);
    p.textRun(Point(1, 1), "a一b x", v);
    // 'a' at cell 1, the wide CJK at cells 2–3, 'b' at cell 4, ' ' blank, 'x' none.
    assert(p.instances.length == 3);
    assert(boxIs(p.instances[0], 5 + 10 + 1, 3 + 20 + 15 - 5, 4, 6));
    assert(boxIs(p.instances[1], 5 + 20 + 1, 3 + 20 + 15 - 5, 4, 6));
    assert(boxIs(p.instances[2], 5 + 40 + 1, 3 + 20 + 15 - 5, 4, 6), "the wide one took two cells");
    assert(p.instances[0].shape.array[0] == QuadKind.coverageGlyph);
    assert(p.runs[$ - 1].images.coveragePage == 2);
    assert(p.report[Degradation.noGlyph] == 1, "'x' has no glyph");

    Visual bold = v;
    bold.styleBits = TextAttr.bold.bits;
    bold.underline = UnderlineStyle.single;
    p.textRun(Point(0, 0), "ab", bold);
    assert(p.images.lastStyle == FaceStyle.bold, "the run's attributes pick the face");
    const underline = p.instances[$ - 1];
    assert(boxIs(underline, 5, 3 + 17, 20, 1), "the underline spans the run's cells");
}

@("ui_vulkan.painter.anInterfaceRunSitsInTheMiddleOfItsRows")
@safe pure nothrow @nogc
unittest
{
    // `UVK17`: a run in a rect several rows tall (a touch target's label)
    // draws in the cell font, centred in those rows, as an interface face is.
    Painter!FakeGlyphs p;
    p.begin(Size(200, 100), metrics10x20); // origin (5, 3), 10 × 20 cells
    const v = Visual(fg: RgbColor(255, 255, 255), fgAlpha: 255, fontRole: FontRole.ui);
    p.textRunIn(Rect(1, 0, 4, 1), "a", v);
    assert(boxIs(p.instances[$ - 1], 5 + 10 + 1, 3 + 15 - 5, 4, 6), "one row: as a run");
    p.textRunIn(Rect(1, 1, 4, 3), "a", v);
    assert(boxIs(p.instances[$ - 1], 5 + 10 + 1, 3 + 20 + 20 + 15 - 5, 4, 6),
        "three rows: in the middle one");
    p.textRunIn(Rect(1, 1, 4, 2), "a", v);
    assert(boxIs(p.instances[$ - 1], 5 + 10 + 1, 3 + 20 + 10 + 15 - 5, 4, 6),
        "two rows: half a row down");
    assert(p.report[Degradation.missingFace] == 3);
}

version (unittest)
{
    // `FakeGlyphs` with an interface face at every step: a 14 px box on an
    // 11 px baseline, no bold face, mapping all but `★` and the scalars a
    // shaper hides (`hiddenByShaping`: joiners, bidi controls, …). It shapes
    // a run one glyph per code point, `i` 3 px wide and every other 7 (but
    // for a hidden one, which it draws as nothing, as a shaper does), and
    // shapes nothing in the cell font, which then draws glyph by glyph.
    private struct FakeInterface
    {
        FakeGlyphs base;
        alias base this;
        int lastStep = -2; // the step of the last interface request
        bool lastMeasureOnly;
        ClusterDirection lastDirection;
        size_t calls; // interface requests, and the code points of the first few
        size_t[8] lengths;

        InterfaceStep interfaceStep(int) const @safe pure nothrow @nogc
            => InterfaceStep(true, 14, 11, false);

        bool interfaceMaps(int, bool, dchar cp) const @safe pure nothrow @nogc
            => cp != '★' && !hidden(cp);

        static bool hidden(uint cp) @safe pure nothrow @nogc => hiddenByShaping(cast(dchar) cp);

        GlyphOutcome resolveCluster(in ClusterRequest r, scope GlyphQuad[] quads, out size_t count)
            @safe pure nothrow @nogc
        {
            if (r.first.interfaceStep < 0)
                return GlyphOutcome.noGlyph;
            lastStep = r.first.interfaceStep;
            lastMeasureOnly = r.measureOnly;
            lastDirection = r.direction;
            if (calls < lengths.length)
                lengths[calls] = r.cps.length;
            ++calls;
            // A mark at the run's start gets a dotted circle (7 px): one
            // glyph more than its code points, and past the cap, none.
            const circle = r.cps.length && r.cps[0] == 0x301;
            if (r.cps.length + circle > maxClusterQuads)
                return GlyphOutcome.noGlyph;
            // Each code point its own cluster: spacing after it, which
            // right to left (glyphs in visual order) is before it.
            const rtl = r.direction == ClusterDirection.rtl;
            double pen = circle ? 7 : 0;
            foreach (cp; r.cps)
            {
                if (hidden(cp))
                    continue;
                if (rtl)
                    pen += r.spacing;
                if (!r.measureOnly && cp != ' ')
                {
                    quads[count] = GlyphQuad(2, false, v4(0, 0, 0.25f, 0.25f), 4, 6, 1, 5);
                    quads[count++].dx = cast(int) pen;
                }
                pen += cp == 'i' ? 3 : 7;
                if (!rtl)
                    pen += r.spacing;
            }
            if (r.advance !is null)
                () @trusted { *cast(double*) r.advance = pen; }();
            return GlyphOutcome.drawn;
        }
    }
}

@("ui_vulkan.painter.anInterfaceRunIsPlacedByItsFacesAdvances")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.style : TypeStep;

    // `UVK20`: glyphs at the face's advances, not one per cell, the glyph
    // box centred in the rows (a 14 px box in a 20 px row: 3 px down) and
    // the glyph on the face's baseline.
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20); // origin (5, 3), 10 × 20 cells
    const v = Visual(fg: RgbColor(255, 255, 255), fgAlpha: 255, fontRole: FontRole.ui,
        typeStep: TypeStep.title);
    p.textRunIn(Rect(1, 0, 4, 1), "Wil", v);
    assert(p.instances.length == 3 && p.report[Degradation.missingFace] == 0);
    assert(p.images.lastStep == TypeStep.title && !p.images.lastMeasureOnly);
    const top = 3 + 3 + 11 - 5; // the box's top, its baseline, the glyph's bearing
    assert(boxIs(p.instances[0], 15 + 1, top, 4, 6));
    assert(boxIs(p.instances[1], 15 + 7 + 1, top, 4, 6), "after a 7 px W, not a 10 px cell");
    assert(boxIs(p.instances[2], 15 + 10 + 1, top, 4, 6), "after a 3 px i");
    assert(p.interfaceWidthPx("Wil", TypeStep.title, false) == 17);
    assert(p.images.lastMeasureOnly, "measuring rasterizes nothing");

    // Aligned across its rect as the run asks: 17 px in 40.
    Visual centred = v;
    centred.textAlign = 1;
    p.textRunIn(Rect(1, 1, 4, 1), "Wil", centred);
    assert(boxIs(p.instances[3], 15 + 11 + 1, 20 + top, 4, 6), "centred, on a whole pixel");
    Visual end = v;
    end.textAlign = 2;
    p.textRunIn(Rect(1, 2, 4, 1), "Wil", end);
    assert(boxIs(p.instances[6], 15 + 23 + 1, 40 + top, 4, 6));
}

@("ui_vulkan.painter.anInterfaceRunFallsBackPerCluster")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.term_style : TextAttr;

    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20);
    const v = Visual(fg: RgbColor(255, 255, 255), fgAlpha: 255, fontRole: FontRole.ui);
    // A code point the face lacks draws from the cell font on the run's
    // baseline and takes its cells; the run goes on in the interface face.
    p.textRunIn(Rect(0, 0, 8, 1), "W★W", v);
    assert(p.instances.length == 3);
    const top = 3 + 3 + 11 - 5;
    assert(boxIs(p.instances[0], 5 + 1, top, 4, 6));
    assert(boxIs(p.instances[1], 5 + 7 + 1, top, 4, 6), "the icon, from the cell font");
    assert(boxIs(p.instances[2], 5 + 7 + 10 + 1, top, 4, 6), "after the icon's cell");
    assert(p.interfaceWidthPx("W★W", 0, false) == 24);

    // Bold with no bold face: each glyph twice, a pixel apart.
    Visual bold = v;
    bold.styleBits = TextAttr.bold.bits;
    p.textRunIn(Rect(0, 1, 8, 1), "W", bold);
    assert(p.instances.length == 5);
    assert(p.instances[4].box.array[0] == p.instances[3].box.array[0] + 1);

    // A docs run draws in it too; a value (`uiMono`) stays in the cell font.
    p.textRunIn(Rect(0, 2, 8, 1), "W", Visual(fontRole: FontRole.body));
    assert(p.report[Degradation.missingFace] == 0);
    p.textRunIn(Rect(0, 3, 8, 1), "W", Visual(fontRole: FontRole.uiMono));
    assert(p.report[Degradation.missingFace] == 1);

    // A target narrowed to no `proportionalText`: the cell font, counted.
    p.interfaceFaces = false;
    p.textRunIn(Rect(0, 4, 8, 1), "W", v);
    assert(p.report[Degradation.missingFace] == 2);
    assert(p.interfaceWidthPx("W", 0, false) < 0, "and nothing to measure by");
}

/// A flow run longer than one shaping call is shaped in pieces: cut after
/// its last space that fits, so words shape whole, else at a cluster
/// boundary; its width is the pieces' advances summed.
@("ui_vulkan.painter.aLongFlowRunIsShapedInPieces")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20);
    // Ten words of six `i` and a space: 70 code points, a space at every 7th.
    enum words = "iiiiii iiiiii iiiiii iiiiii iiiiii iiiiii iiiiii iiiiii iiiiii iiiiii ";
    assert(p.flowWidthPx(70, words) == 60 * 3 + 10 * 7);
    assert(p.images.calls == 2 && p.images.lengths[0] == 63 && p.images.lengths[1] == 7,
        "cut after the ninth word's space");
    assert(p.images.lastStep == 70 && p.images.lastMeasureOnly);

    // No space: cut where the call is full.
    p.images.calls = 0;
    enum letters = "iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii";
    static assert(letters.length == 70);
    assert(p.flowWidthPx(70, letters) == 70 * 3);
    assert(p.images.calls == 2 && p.images.lengths[0] == 64 && p.images.lengths[1] == 6);
}

/// A batch whose glyphs overflow one shaping call (a leading mark's dotted
/// circle makes 64 code points 65 glyphs) is shaped again in halves, split
/// between its clusters, rather than dropped.
@("ui_vulkan.painter.aBatchPastTheGlyphCapIsShapedInHalves")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20);
    // U+0301 and 63 `i`: the circle and the mark 7 px each, the letters 3.
    enum text = "\u0301iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii";
    assert(p.flowWidthPx(70, text) == 7 + 7 + 63 * 3);
    assert(p.images.calls == 3 && p.images.lengths[1] == 32 && p.images.lengths[2] == 32,
        "the whole, refused; then each half of its 64 clusters");
    const before = p.report[Degradation.glyphMiss];
    assert(p.flowTextPx(70, text, 0, 0, v4(1, 1, 1, 1)) == 7 + 7 + 63 * 3);
    assert(p.instances.length == 64 && p.report[Degradation.glyphMiss] == before, "every glyph drawn");
}

/// One grapheme cluster takes the whole of a shaping call: a letter and
/// sixteen marks reach the shaper whole. A cluster longer than a call
/// draws its first code point, counted as unshaped.
@("ui_vulkan.painter.aLongClusterIsShapedWhole")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20);
    enum marks16 = "́́́́́́́́́́́́́́́́";
    // `a` and every mark 7 px in the stand-in.
    assert(p.flowWidthPx(70, "a" ~ marks16) == 17 * 7);
    assert(p.images.calls == 1 && p.images.lengths[0] == 17, "every mark shaped");
    assert(p.flowWidthPx(70, "ia" ~ marks16 ~ "i") == 3 + 17 * 7 + 3);
    assert(p.images.calls == 2 && p.images.lengths[1] == 19);

    // Sixty-four marks: past what one call takes.
    enum marks64 = marks16 ~ marks16 ~ marks16 ~ marks16;
    const before = p.report[Degradation.unshapedCluster];
    p.images.calls = 0;
    assert(p.flowTextPx(70, "i" ~ "a" ~ marks64 ~ "i", 0, 0, v4(1, 1, 1, 1)) == 3 + 10 + 3);
    assert(p.report[Degradation.unshapedCluster] == before + 1, "counted");
    assert(p.images.lengths[0] == 1 && p.images.lengths[1] == 1, "its neighbours shaped alone");
    // Right to left the run is measured before it is drawn: counted once.
    const beforeRtl = p.report[Degradation.unshapedCluster];
    assert(p.flowTextPx(70, "i" ~ "a" ~ marks64 ~ "i", 0, 0, v4(1, 1, 1, 1), ClusterDirection.rtl)
        == 3 + 10 + 3);
    assert(p.report[Degradation.unshapedCluster] == beforeRtl + 1, "counted once, right to left");
}

/// A bidi control the flow face lacks (an embedding's LRE and PDF, which
/// UAX #9 removes) shows nothing: it stays in the shaped run, which the
/// shaper draws without it, and takes no cell of the cell font. A joiner
/// reaches the shaper with its neighbours, as before.
@("ui_vulkan.painter.aBidiControlTakesNoCell")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20);
    foreach (text; ["W\u202A\u202CW", "W\u2067\u2069W", "W\u200EW"])
    {
        p.images.calls = 0;
        assert(p.flowWidthPx(70, text) == 14, text);
        assert(p.images.calls == 1, "one run, the controls in it");
    }
    assert(p.images.lengths[0] == 3);
    const before = p.instances.length;
    assert(p.flowTextPx(70, "W\u202A\u202CW", 0, 0, v4(1, 1, 1, 1)) == 14);
    assert(p.instances.length == before + 2, "the two letters' glyphs, nothing else");
    assert(p.report[Degradation.noGlyph] == 0 && p.report[Degradation.glyphMiss] == 0);
    p.images.calls = 0;
    assert(p.flowWidthPx(70, "W\u200DW") == 14 && p.images.calls == 1 && p.images.lengths[0] == 3);
}

/// A word joiner, and every other scalar the shaper hides
/// (`hiddenByShaping`), takes no cell where the flow face lacks it, as text
/// layout, which reads the same policy, measured it: it stays in the shaped
/// run, drawn as nothing.
@("ui_vulkan.painter.aHiddenScalarTakesNoCell")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20);
    foreach (text; ["W\u2060W", "W\uFEFFW", "W\u034FW", "W\u2064W", "W\u00ADW", "W\u200BW"])
    {
        p.images.calls = 0;
        assert(p.flowWidthPx(70, text) == 14, text);
        assert(p.images.calls == 1 && p.images.lengths[0] == 3, "one run, the hidden scalar in it");
        const before = p.instances.length;
        assert(p.flowTextPx(70, text, 0, 0, v4(1, 1, 1, 1)) == 14, text);
        assert(p.instances.length == before + 2, "the two letters' glyphs, nothing else");
    }
    assert(p.report[Degradation.noGlyph] == 0 && p.report[Degradation.glyphMiss] == 0);
}

/// Right to left, a flow run's pieces are laid from its right end, so the
/// run keeps [x, x + advance) in visual order; a cluster the face lacks
/// takes its cell in that order too.
@("ui_vulkan.painter.aRightToLeftFlowRunIsLaidFromItsEnd")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20); // origin (5, 3)
    const top = 3 + 11 - 5;
    // `W` 7 px, the icon a 10 px cell, `W` 7 px: 24 px, the first `W` rightmost.
    assert(p.flowTextPx(70, "W★W", 0, 0, v4(1, 1, 1, 1), ClusterDirection.rtl) == 24);
    assert(p.images.lastDirection == ClusterDirection.rtl);
    assert(p.instances.length == 3);
    assert(boxIs(p.instances[0], 5 + 17 + 1, top, 4, 6), "the first W, at the right end");
    assert(boxIs(p.instances[1], 5 + 7 + 1, top, 4, 6), "the icon's cell, in the middle");
    assert(boxIs(p.instances[2], 5 + 0 + 1, top, 4, 6), "the last W, at x");

    // Left to right, the same run reads from x.
    assert(p.flowTextPx(70, "W★W", 0, 0, v4(1, 1, 1, 1), ClusterDirection.ltr) == 24);
    assert(boxIs(p.instances[3], 5 + 1, top, 4, 6));
    assert(boxIs(p.instances[5], 5 + 17 + 1, top, 4, 6));
    // Hebrew resolves to right to left by itself.
    cast(void) p.flowWidthPx(70, "\u05E9\u05DC");
    assert(p.images.lastDirection == ClusterDirection.rtl);
}

/// Letter spacing follows every grapheme, in the shaped pieces and after a
/// cluster drawn in the cell font alike: the run is its advances plus the
/// spacing per grapheme, measured and drawn the same, either direction.
@("ui_vulkan.painter.aLetterSpacedFlowRunKeepsItsPieces")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeInterface p;
    p.begin(Size(200, 100), metrics10x20); // origin (5, 3)
    const top = 3 + 11 - 5;
    // `W` 7, the icon's 10 px cell, `W` 7, each followed by 2: 30.
    assert(p.flowWidthPx(70, "W★W", ClusterDirection.ltr, 2) == 30);
    assert(p.flowTextPx(70, "W★W", 0, 0, v4(1, 1, 1, 1), ClusterDirection.ltr, 2) == 30);
    assert(p.images.calls == 4, "each W shaped once to measure, once to draw");
    assert(boxIs(p.instances[0], 5 + 0 + 1, top, 4, 6));
    assert(boxIs(p.instances[1], 5 + 9 + 1, top, 4, 6), "the icon after the W and its spacing");
    assert(boxIs(p.instances[2], 5 + 21 + 1, top, 4, 6));
    // Right to left the first W is rightmost, its spacing on its left; the
    // run still fills [x, x + 30), its logical end's spacing at x.
    assert(p.flowTextPx(70, "W★W", 0, 0, v4(1, 1, 1, 1), ClusterDirection.rtl, 2) == 30);
    assert(boxIs(p.instances[3], 5 + 23 + 1, top, 4, 6), "the first W");
    assert(boxIs(p.instances[4], 5 + 11 + 1, top, 4, 6), "the icon");
    assert(boxIs(p.instances[5], 5 + 2 + 1, top, 4, 6), "the last W, the spacing before it");
}

@("ui_vulkan.painter.anEmojiClusterDrawsInColour")
@safe pure nothrow @nogc
unittest
{
    Painter!FakeGlyphs p;
    p.begin(Size(200, 100), metrics10x20);
    const v = Visual(fg: RgbColor(255, 255, 255), fgAlpha: 255);
    p.textRun(Point(0, 0), "\u2764\uFE0F", v); // a heart asked for as an emoji
    assert(p.images.lastEmoji, "VS16 asks for the emoji face");
    assert(p.report[Degradation.unshapedCluster] == 0, "a variation selector needs no shaping");
    assert(p.instances.length == 1 && p.instances[0].shape.array[0] == QuadKind.colourGlyph);
    assert(p.runs[$ - 1].images.colourPage == 3 && p.runs[$ - 1].images.coveragePage == 0);
    p.textRun(Point(0, 0), "\u2764", v);
    assert(!p.images.lastEmoji, "the bare heart is text");
    p.textRun(Point(0, 0), "\U0001F469\u200D\U0001F4BB", v);
    assert(p.images.lastEmoji && p.report[Degradation.unshapedCluster] == 1,
        "a joiner sequence draws its first emoji and counts as unshaped");
}

/// Natural measurement and drawing preserve explicit emoji/text presentation.
@("ui_vulkan.painter.naturalEmojiPresentation")
@safe pure nothrow @nogc unittest
{
    struct Source
    {
        FakeGlyphs base;
        alias base this;
        GlyphOutcome resolveCluster(in ClusterRequest r, scope GlyphQuad[] quads, out size_t count)
            @safe pure nothrow @nogc
        {
            base.lastEmoji = r.first.emoji;
            count = 0;
            // The request borrows the caller's mutable measurement slot.
            if (r.advance !is null)
                () @trusted { *cast(double*) r.advance = 10; }();
            return GlyphOutcome.drawn;
        }
    }
    Painter!Source p;
    p.begin(Size(200, 100), metrics10x20);
    assert(p.naturalTextWidthPx("\u2764\uFE0F") == 10);
    assert(p.images.lastEmoji);
    assert(p.naturalTextPx("\u2764\uFE0E", 0, 0, v4(1, 1, 1, 1)) == 10);
    assert(!p.images.lastEmoji);
}

@("ui_vulkan.painter.textWithoutAGlyphSourceCountsAMiss")
@safe pure nothrow @nogc
unittest
{
    Painter!NoImages p;
    p.begin(Size(200, 100), metrics10x20);
    p.textRun(Point(0, 0), "abc", Visual.init);
    assert(p.instances.length == 0 && p.report[Degradation.glyphMiss] == 1);
}

/// What is under text drawn with `v`: its background, when it paints one.
vec4 backgroundOf(in Visual v) @safe pure nothrow @nogc
    => v.hasBg && v.bgAlpha == 255 ? rgba(v.bg, 255) : v4(0, 0, 0, 0);

@("ui_vulkan.painter.aBracketIsItsOwnRuns")
@safe pure nothrow @nogc
unittest
{
    import sparkles.ui.effect : Builtin;

    // `UVK15`: a bracket's draws are runs of their own, so the canvas can
    // draw them elsewhere; one inside it too, listed after it (`EFX11`).
    Painter!NoImages p;
    p.begin(Size(400, 300), metrics10x20);
    const fill = Visual(hasBg: true, bgAlpha: 255);
    p.fillRect(Rect(0, 0, 2, 2), fill);
    p.pushEffect(Rect(1, 1, 50, 50), Builtin.bloom);
    p.fillRect(Rect(2, 2, 2, 2), fill); // same scissor and images: would have merged
    p.pushEffect(Rect(2, 2, 2, 2), Builtin.dim);
    p.fillRect(Rect(3, 3, 1, 1), fill);
    p.popEffect();
    p.popEffect();
    p.fillRect(Rect(0, 5, 2, 2), fill);
    assert(p.runs.length == 4, "before, the outer's, the inner's, after");
    const b = p.brackets;
    assert(b.length == 2 && b[0].id == Builtin.bloom && b[1].id == Builtin.dim);
    assert(b[0].firstRun == 1 && b[0].endRun == 3 && b[0].endBracket == 2);
    assert(b[1].firstRun == 2 && b[1].endRun == 3 && b[1].endBracket == 2);
    // From the origin (5, 3), clamped to the target: 50 cells reach past
    // its 400 by 300 pixels.
    assert(b[0].rect == ScissorBox(15, 23, 385, 277) && b[0].cells == Size(50, 50));
    assert(p.report[Degradation.effect] == 0, "both recorded");

    // One naming no effect counts; one inside it is still recorded.
    p.begin(Size(400, 300), metrics10x20);
    p.pushEffect(Rect(0, 0, 9, 9), EffectId.init);
    p.pushEffect(Rect(1, 1, 2, 2), Builtin.dim);
    p.fillRect(Rect(1, 1, 1, 1), fill);
    p.popEffect();
    p.popEffect();
    assert(p.brackets.length == 1 && p.brackets[0].id == Builtin.dim);
    assert(p.report[Degradation.effect] == 1);

    // Past `maxEffectDepth`, the deepest ones count and draw unaffected.
    p.begin(Size(400, 300), metrics10x20);
    foreach (_; 0 .. maxEffectDepth + 2)
        p.pushEffect(Rect(0, 0, 4, 4), Builtin.dim);
    foreach (_; 0 .. maxEffectDepth + 2)
        p.popEffect();
    assert(p.brackets.length == maxEffectDepth && p.report[Degradation.effect] == 2);
    assert(p.brackets[0].endBracket == maxEffectDepth);

    // Brackets left open end with the frame.
    p.begin(Size(400, 300), metrics10x20);
    p.pushEffect(Rect(0, 0, 4, 4), Builtin.bloom);
    p.fillRect(Rect(0, 0, 2, 2), fill);
    p.pushEffect(Rect(0, 0, 2, 2), Builtin.dim);
    assert(p.brackets.length == 2 && p.brackets[0].endRun == 1 && p.brackets[0].endBracket == 2);
    assert(p.brackets[1].endBracket == 2);
}
