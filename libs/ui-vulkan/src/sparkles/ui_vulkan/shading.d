/**
The canvas's shading, in D, for the host and the device: what one quad
record is, the vertex function that expands it, and the coverage and colour
functions its fragment function composes (`UVX5`).

Each drawing operation becomes one or more $(LREF Instance)s: fixed-size
records the vertex stage reads at instance rate. The vertex function
expands one into a quad of four vertices — its box, grown by the record's
outset — and hands the record on unchanged. The fragment function, which
samples and so lives in the device-only `canvas_fragment.d`, reads the three
bound images at the fragment's texture coordinate and calls $(LREF shade),
which picks by the record's kind:

$(UL
    $(LI `solid`: the colour over the whole quad. Its box is whole pixels,
    so it changes exactly the pixels the box names (`UVK9`, `UVK10`).)
    $(LI `roundedBox`: a box with a corner radius, filled, and a ring of the
    border's thickness outside it, both from a signed distance (`UVK11`).)
    $(LI `arrow`: the popup arrow's triangle, filled, with its two slanted
    edges stroked one pixel wide, pointing the way `shape.y` says.)
    $(LI `coverageGlyph`, `colourGlyph`: a glyph from an atlas page.)
    $(LI `image`: a picture, filtered, times the foreground alpha (`UVK24`);
    with `shape.y` set, its box turned (or otherwise mapped) by the linear
    map in `edge` about its centre, its edges antialiased (`UVK44`).)
    $(LI `shadow`: a box's drop shadow — the box grown by a spread and
    offset, blurred by a Gaussian — drawn only outside the box (`UVK40`).)
    $(LI `outside`: the part of each pixel outside a rounded box, as alpha,
    for erasing what lies beyond a window's rounded corners (`UVK41`).)
)

Everything is premultiplied gamma-space colour (`UVK6`): the result is
composited by fixed-function blending as `src + dst·(1 − α_src)`. On an sRGB
target the straight colour is decoded to linear first (`UVK7`).

Everything here but the entry point's sampling is ordinary D the host calls
too, which is how the coverage functions are tested against a supersampled
oracle without a GPU (`shading_test.d`).
*/
@compute(CompileFor.hostAndDevice) @profiles(vulkan13, vulkan11)
module sparkles.ui_vulkan.shading;

import sparkles.shaders;

@safe pure nothrow @nogc:

/// What a quad record draws, by its `shape.x`.
enum QuadKind : int
{
    solid = 0,         ///
    roundedBox = 1,    ///
    arrow = 2,         ///
    coverageGlyph = 3, ///
    colourGlyph = 4,   ///
    image = 5,         ///
    shadow = 6,        ///
    outside = 7,       ///
}

/// The bindings of descriptor set 0, fixed (`SHR7`) so the host's layout
/// and the fragment function name them from one place.
enum Binding : int
{
    coverage = 1, /// the coverage atlas page
    colour = 2,   /// the colour atlas page
    image = 3,    /// the bound image
    nearest = 4,  /// the nearest-filtering sampler, for atlas pages (`UVK21`)
    linear = 5,   /// the linear-filtering sampler, for images (`UVK24`)
}

/// The push-constant block both stages read.
struct CanvasView
{
    /// The display's size, in pixels: what records are placed in. The
    /// target's, unless it is turned.
    vec2 extent;
    float srgb = 0;   /// 1 on an sRGB target (`UVK7`), else 0
    /// Quarter turns clockwise the presentation engine gives the target on
    /// its way to the display (`UVK39`): a pre-rotated swapchain on a turned
    /// Android panel. 0–3; the records stay in display pixels.
    float turn = 0;
}

/**
Display pixel `p` in a target the presentation engine turns `turn` quarter
turns clockwise onto a display of `display` pixels (`UVK39`).
*/
vec2 displayToTarget(vec2 p, vec2 display, float turn)
{
    if (turn > 2.5f)
        return v2(p.y, display.x - p.x);
    if (turn > 1.5f)
        return v2(display.x - p.x, display.y - p.y);
    if (turn > 0.5f)
        return v2(display.y - p.y, p.x);
    return p;
}

/// ditto, the other way: where target pixel `q` shows on the display.
vec2 targetToDisplay(vec2 q, vec2 display, float turn)
{
    if (turn > 2.5f)
        return v2(display.x - q.y, q.x);
    if (turn > 1.5f)
        return v2(display.x - q.x, display.y - q.y);
    if (turn > 0.5f)
        return v2(q.y, display.y - q.x);
    return q;
}

/// The target's size for a display of `display` pixels turned `turn`
/// quarter turns: a quarter or three-quarter turn swaps the sides.
vec2 targetExtent(vec2 display, float turn)
{
    if ((turn > 0.5f && turn < 1.5f) || turn > 2.5f)
        return v2(display.y, display.x);
    return display;
}

/**
One quad record, read at instance rate (`UVX5`). Positions are in target
pixels; colours are straight RGBA in 0–1.
*/
struct Instance
{
    vec4 box;     /// x, y, width, height
    /// the fill: a box's background, a glyph's ink, an image's alpha in `w`;
    /// a mapped image's half texel, across and down, in `x` and `y`
    vec4 fill;
    /// the stroke: a rounded box's border, the arrow's outline; a shadow's
    /// blur (the Gaussian's standard deviation), spread and offset; a mapped
    /// image's linear map, row by row (`xx`, `xy`, `yx`, `yy`)
    vec4 edge;
    /// `x` the `QuadKind`; `y` the corner radius, or for an image 1 when
    /// `edge` maps it; `z` the border's thickness; `w` how far the quad
    /// reaches past `box` on every side. A mapped image's quad reaches `w`
    /// past its left and right edges and `z` past its top and bottom, in
    /// the box's units, before the map
    vec4 shape;
    vec4 texRect; /// the texture coordinates of `box`'s corners: u0, v0, u1, v1
}

/// What the vertex stage hands the fragment stage: the record, and the
/// fragment's texture coordinate.
struct CanvasVaryings
{
    @builtin(Builtin.position) vec4 position; ///
    vec4 vBox;       ///
    vec4 vFill;      ///
    vec4 vEdge;      ///
    vec4 vShape;     ///
    vec2 vTexCoord;  ///
    vec4 vMeta;      /// per-primitive payload for analytic glyph coverage
}

/**
Corner `index` (0–3, a triangle strip) of the quad record's box grown by its
outset, in clip space for a display of `canvasView.extent` pixels, on a
target turned `canvasView.turn` quarter turns from it.
*/
@vertex CanvasVaryings canvasVertex(@builtin(Builtin.vertexIndex) int index,
    @input vec4 quadBox, @input vec4 quadFill, @input vec4 quadEdge, @input vec4 quadShape,
    @input vec4 quadTexRect, PushConstants!CanvasView canvasView)
{
    const cx = cast(float)(index % 2);
    const cy = cast(float)(index / 2);
    const outset = quadShape.w;
    const outsetY = isMappedImage(quadShape) ? quadShape.z : outset;
    const lx = quadBox.x - outset + cx * (quadBox.z + 2.0f * outset);
    const ly = quadBox.y - outsetY + cy * (quadBox.w + 2.0f * outsetY);
    float px = lx;
    float py = ly;
    float tx = cx;
    float ty = cy;
    if (isMappedImage(quadShape))
    {
        // The corner moved by the map about the box's centre; the texture
        // coordinate runs on past the box into the outset, where the
        // fragment's coverage fades the clamped edge texels out. The
        // corner's offset is found from the half-extents and outsets, then
        // mapped, and only then added to the centre: a narrow box far from
        // the origin has corners that round to its centre in float32, and
        // their difference would map to nothing.
        const mx = quadBox.x + quadBox.z * 0.5f;
        const my = quadBox.y + quadBox.w * 0.5f;
        const ox = (2.0f * cx - 1.0f) * (quadBox.z * 0.5f + outset);
        const oy = (2.0f * cy - 1.0f) * (quadBox.w * 0.5f + outsetY);
        px = mx + quadEdge.x * ox + quadEdge.y * oy;
        py = my + quadEdge.z * ox + quadEdge.w * oy;
        // Found in the box's own normalized space, 0 and 1 its edges and
        // the outset past them a fraction of it: no floor on a narrow
        // box's extent moves the coordinate, and nothing of it is lost to
        // the box's position. The painter admits only positive extents.
        tx = cx + (2.0f * cx - 1.0f) * (outset / quadBox.z);
        ty = cy + (2.0f * cy - 1.0f) * (outsetY / quadBox.w);
    }
    const q = displayToTarget(v2(px, py), canvasView.extent, canvasView.turn);
    const target = targetExtent(canvasView.extent, canvasView.turn);
    CanvasVaryings v;
    v.position = v4(q.x / target.x * 2.0f - 1.0f, q.y / target.y * 2.0f - 1.0f, 0.0f, 1.0f);
    v.vBox = quadBox;
    v.vFill = quadFill;
    v.vEdge = quadEdge;
    v.vShape = quadShape;
    v.vMeta = quadTexRect;
    v.vTexCoord = v2(quadTexRect.x + tx * (quadTexRect.z - quadTexRect.x),
        quadTexRect.y + ty * (quadTexRect.w - quadTexRect.y));
    return v;
}

/// Whether a record is an image its `edge` maps about its box's centre
/// (`UVK44`).
bool isMappedImage(vec4 shape) => shape.x > 4.5f && shape.x < 5.5f && shape.y > 0.5f;

/**
The least area, in display pixels, of a mapped box that is drawn: below it
the box could change no pixel by a quarter of an 8-bit step, and its edges
are too close to parallel to cross reliably. Decided from the box's
half-extents in display pixels, so a box is collapsed by what it covers,
not by how small its map's determinant is (`UVK44`).
*/
enum float minMappedArea = 1.0f / 1024.0f;

/// The display-pixel half-extents of the box of half-extents `hw`, `hh`
/// under the map `m`: its centre to the middles of its right and bottom edges.
vec2 mappedHalfX(float hw, vec4 m) => v2(m.x * hw, m.z * hw);
/// ditto
vec2 mappedHalfY(float hh, vec4 m) => v2(m.y * hh, m.w * hh);

/// Whether the mapped box with display-pixel half-extents `a`, `b` covers
/// less than `minMappedArea`, and draws nothing.
bool mappedBoxCollapses(vec2 a, vec2 b) => !(abs(a.x * b.y - a.y * b.x) * 4.0f >= minMappedArea);

/**
How far a mapped box's quad reaches past it, in the box's own units, so
that it takes in every pixel the mapped box touches: a display pixel past
the left and right edges (`x`) and past the top and bottom (`y`), each
measured across that pair of edges.
*/
vec2 mappedOutsets(float hw, float hh, vec4 m)
{
    const a = mappedHalfX(hw, m);
    const b = mappedHalfY(hh, m);
    const area = abs(a.x * b.y - a.y * b.x);
    return v2(hw * length(b) / area, hh * length(a) / area);
}

/**
The texture coordinate a mapped image samples at `tex`: kept to the centres
of the source rectangle's outer texels (`rect`, as u0, v0, u1, v1, with
`half` the half texel across and down), so a fragment past the rectangle,
where the quad runs on into the outset, or inside its edge texels, filters
nothing from outside it. Any other record's is `tex`.
*/
vec2 imageSampleCoord(vec2 tex, vec4 rect, vec4 fill, vec4 shape)
{
    if (!isMappedImage(shape))
        return tex;
    return v2(clamp(tex.x, rect.x + fill.x, max(rect.x + fill.x, rect.z - fill.x)),
        clamp(tex.y, rect.y + fill.y, max(rect.y + fill.y, rect.w - fill.y)));
}

/**
The fraction of the pixel centred at `p` that the box `box` covers once the
linear map `m` (`xx`, `xy`, `yx`, `yy`) has moved it about its centre: the
area of the pixel's square inside the mapped box, a parallelogram. A pixel
whose square lies wholly inside both pairs of the box's edges is covered,
and one wholly beyond either pair is not, each found from the square's
extent across the pair in display pixels; only a pixel an edge crosses pays
for the area, integrated over the parallelogram's edges
($(LREF mappedBoxCrossing)). So the coverage is
exact at any turn and scale: a box narrower than a pixel, whose two edges
cross the same pixel, covers its area and no more. Everything is measured
from the box's half-extents in display pixels, so a large box under a small
map is as exact as the pixel-sized box it maps to; a box that collapses
($(LREF mappedBoxCollapses)) covers nothing.
*/
float mappedBoxCoverage(vec2 p, vec4 box, vec4 m)
{
    const hw = box.z * 0.5f;
    const hh = box.w * 0.5f;
    const a = mappedHalfX(hw, m);
    const b = mappedHalfY(hh, m);
    if (mappedBoxCollapses(a, b))
        return 0.0f;
    const cross = a.x * b.y - a.y * b.x;
    const dx = p.x - (box.x + hw);
    const dy = p.y - (box.y + hh);
    // How the box's own x and y, -1 to 1 across it, change per display
    // pixel. Divided by their lengths, a box coordinate is a distance in
    // display pixels from the box's centre line, across that pair of edges.
    const ix = v2(b.y / cross, -b.x / cross);
    const iy = v2(-a.y / cross, a.x / cross);
    const nx = length(ix);
    const ny = length(iy);
    const tx = abs(ix.x * dx + ix.y * dy) / nx;
    const ty = abs(iy.x * dx + iy.y * dy) / ny;
    const ex = 1.0f / nx;
    const ey = 1.0f / ny;
    // Half the pixel square's extent across each pair.
    const rx = (abs(ix.x) + abs(ix.y)) / nx * 0.5f;
    const ry = (abs(iy.x) + abs(iy.y)) / ny * 0.5f;
    if (tx - rx >= ex || ty - ry >= ey)
        return 0.0f;
    if (tx + rx <= ex && ty + ry <= ey)
        return 1.0f;
    return mappedBoxCrossing(v2(-dx, -dy), a, b);
}

/**
The area of the unit pixel square centred at the origin inside the
parallelogram about `centre` (relative to the pixel's centre) with
display-pixel half-extents `a`, `b`. Each column of the square holds the
parallelogram between the edges that cross it, so the area is the sum, over
the parallelogram's four edges, of each edge's part across the square's
columns times its height above the square's bottom, clamped to the square
($(LREF clampedColumnArea)), signed by the direction the edge runs; the
corners' turning sense says which sign is inside.

The square's own edges take no part, so there is nothing for two boundaries
to share: an edge that runs along the square's (a whole-pixel box under the
identity) lands within a rounding of it and adds that rounding, not a
fraction of the pixel.
*/
float mappedBoxCrossing(vec2 centre, vec2 a, vec2 b)
{
    const ax = a.x;
    const ay = a.y;
    const bx = b.x;
    const by = b.y;
    const c0 = v2(centre.x - ax - bx, centre.y - ay - by);
    const c1 = v2(centre.x + ax - bx, centre.y + ay - by);
    const c2 = v2(centre.x + ax + bx, centre.y + ay + by);
    const c3 = v2(centre.x - ax + bx, centre.y - ay + by);
    const sum = edgeUnderPixel(c0, c1) + edgeUnderPixel(c1, c2) + edgeUnderPixel(c2, c3)
        + edgeUnderPixel(c3, c0);
    // Corners turning with x into y bound their inside from below, so the
    // edges running backwards (the inside's top) carry the area.
    const area = ax * by - ay * bx > 0.0f ? -sum : sum;
    return clamp(area, 0.0f, 1.0f);
}

/// The segment `p`→`q`'s part across the unit pixel square's columns, x
/// clipped to it, times its height above the square's bottom clamped to
/// the square: an integral of x, signed as the segment runs.
float edgeUnderPixel(vec2 p, vec2 q)
{
    const dx = q.x - p.x;
    if (dx == 0.0f)
        return 0.0f;
    const x0 = clamp(p.x, -0.5f, 0.5f);
    const x1 = clamp(q.x, -0.5f, 0.5f);
    if (x0 == x1)
        return 0.0f;
    const slope = (q.y - p.y) / dx;
    return clampedColumnArea(x1 - x0, p.y + (x0 - p.x) * slope, p.y + (x1 - p.x) * slope);
}

/**
The integral, across a run `width` wide, of a height that goes linearly from
`y0` to `y1`, taken above the pixel square's bottom (-0.5) and clamped to
the square, 0 to 1. The run splits where the height leaves the square; on
each part the clamped height is linear, so its value at the part's middle
is its mean.
*/
float clampedColumnArea(float width, float y0, float y1)
{
    const dy = y1 - y0;
    if (dy == 0.0f)
        return width * heightInPixel(y0);
    const ta = clamp((-0.5f - y0) / dy, 0.0f, 1.0f);
    const tb = clamp((0.5f - y0) / dy, 0.0f, 1.0f);
    const t1 = min(ta, tb);
    const t2 = max(ta, tb);
    return width * (t1 * heightInPixel(y0 + dy * (t1 * 0.5f))
        + (t2 - t1) * heightInPixel(y0 + dy * ((t1 + t2) * 0.5f))
        + (1.0f - t2) * heightInPixel(y0 + dy * ((t2 + 1.0f) * 0.5f)));
}

/// A height `y` taken above the pixel square's bottom, clamped to the square.
float heightInPixel(float y) => clamp(y, -0.5f, 0.5f) + 0.5f;

/**
The push-constant block of an effect pass's vertex stage (`UVK15`).

The generated passes were written against OpenGL's images, whose first row
is the bottom one: a pass reads its sources at `fragTexCoord` with y up. Every
image an effect chain makes on Vulkan is kept in that orientation — the first
row of memory is `fragTexCoord.y = 0` — so an intermediate pass writes its
top row (framebuffer y = 0) at y = 0. The pass that composites onto the
canvas's target writes the picture upright instead: its top row is
`fragTexCoord.y = 1`.
*/
struct EffectView
{
    /// 1 for the pass that composites onto the target, else 0.
    float upright = 0;
}

/// What an effect pass's vertex stage hands the generated fragment stage:
/// the varyings raylib's default vertex shader emits, at the locations the
/// generated passes read them from (`fragTexCoord` 0, `fragColor` 1).
struct EffectVaryings
{
    @builtin(Builtin.position) vec4 position; ///
    vec2 fragTexCoord; ///
    vec4 fragColor;    /// the vertex colour: white, as raylib draws a texture
}

/**
Corner `index` (0–3, a triangle strip) of the quad covering the viewport, for
an effect pass: `fragTexCoord` spans 0–1 across it, y up on the upright pass
($(LREF EffectView)).
*/
@vertex EffectVaryings effectVertex(@builtin(Builtin.vertexIndex) int index,
    PushConstants!EffectView effectView)
{
    const cx = cast(float)(index % 2);
    const cy = cast(float)(index / 2);
    EffectVaryings v;
    v.position = v4(cx * 2.0f - 1.0f, cy * 2.0f - 1.0f, 0.0f, 1.0f);
    v.fragTexCoord = v2(cx, effectView.upright > 0.5f ? 1.0f - cy : cy);
    v.fragColor = v4(1.0f, 1.0f, 1.0f, 1.0f);
    return v;
}

/**
The fraction of the pixel centred at a point that a region covers, from the
point's signed distance `d` to the region's edge in pixels, negative inside:
exact for an edge along either axis, which is every edge of a box.
*/
float coverageOf(float d) => clamp(0.5f - d, 0.0f, 1.0f);

/// The signed distance from `p` to the box `box` (x, y, width, height) with
/// corners of radius `r`: negative inside.
float roundedBoxDistance(vec2 p, vec4 box, float r)
{
    const hw = box.z * 0.5f;
    const hh = box.w * 0.5f;
    const qx = abs(p.x - (box.x + hw)) - hw + r;
    const qy = abs(p.y - (box.y + hh)) - hh + r;
    const outside = length(v2(max(qx, 0.0f), max(qy, 0.0f)));
    return outside + min(max(qx, qy), 0.0f) - r;
}

/// How many sub-pixels per axis a pixel within a pixel of a curved or slanted
/// edge is split into.
enum int subSamples = 4;

/**
The fraction of the pixel centred at `p` inside the box `box` with corners of
radius `r`. A pixel a pixel or more from the edge is wholly in or out; one
nearer is split into `subSamples`² sub-pixels, each covered as $(LREF
coverageOf) covers a pixel at its own scale, which is exact along the box's
straight edges and within the canvas's tolerance on its corners (`UVK11`).
*/
float roundedBoxCoverage(vec2 p, vec4 box, float r)
{
    const d = roundedBoxDistance(p, box, r);
    if (abs(d) >= 1.0f)
        return coverageOf(d);
    const pitch = 1.0f / subSamples;
    float sum = 0.0f;
    foreach (j; 0 .. subSamples)
        foreach (i; 0 .. subSamples)
        {
            const s = v2(p.x - 0.5f + (i + 0.5f) * pitch, p.y - 0.5f + (j + 0.5f) * pitch);
            sum += coverageOf(roundedBoxDistance(s, box, r) * subSamples);
        }
    return sum / (subSamples * subSamples);
}

/**
The error function, to within 5·10⁻⁴ (Abramowitz and Stegun, 7.1.27): what a
Gaussian blur of an edge leaves across it.
*/
float erf(float x)
{
    const s = x < 0.0f ? -1.0f : 1.0f;
    const a = abs(x);
    float t = 1.0f + (0.278393f + (0.230389f + 0.078108f * (a * a)) * a) * a;
    t = t * t;
    return s - s / (t * t);
}

/// How many rows across ±3σ $(LREF blurredBoxCoverage) integrates over.
enum int shadowRows = 6;

/**
The rounded box `box` with corners of radius `r`, blurred by a Gaussian of
standard deviation `sigma`, at the point `p`: the box's coverage convolved
with the Gaussian. Exact across the box's straight edges in `x` (an `erf`
of each row's span), and integrated over `shadowRows` rows in `y` (Evan
Wallace's method), which is within the canvas's tolerance of the true
convolution (`UVK40`). Below a quarter pixel of blur, the box's own
coverage.
*/
float blurredBoxCoverage(vec2 p, vec4 box, float r, float sigma)
{
    if (sigma < 0.25f)
        return roundedBoxCoverage(p, box, r);
    const hw = box.z * 0.5f;
    const hh = box.w * 0.5f;
    const cx = p.x - (box.x + hw);
    const cy = p.y - (box.y + hh);
    const corner = min(r, min(hw, hh));
    const reach = 3.0f * sigma;
    const start = clamp(-reach, cy - hh, cy + hh);
    const end = clamp(reach, cy - hh, cy + hh);
    const pitch = (end - start) / shadowRows;
    const k = 0.70710678f / sigma;
    float sum = 0.0f;
    foreach (i; 0 .. shadowRows)
    {
        // A row `y` from the point, at the row's height in the box: its
        // span, narrowed at the corners, blurred across in `x`.
        const y = start + (i + 0.5f) * pitch;
        const inset = min(hh - corner - abs(cy - y), 0.0f);
        const half = hw - corner + sqrt(max(0.0f, corner * corner - inset * inset));
        const across = 0.5f * (erf((cx + half) * k) - erf((cx - half) * k));
        sum += across * exp(-(y * y) / (2.0f * sigma * sigma)) * pitch;
    }
    return sum / (2.5066283f * sigma);
}

/// The apex of the arrow's triangle bounded by `box`, pointing `dir` (the
/// record's `shape.y`: 0 up, 1 down, 2 left, 3 right — `PLC10`): the middle of
/// that side of the box.
vec2 arrowApex(vec4 box, float dir)
{
    if (dir > 2.5f)
        return v2(box.x + box.z, box.y + box.w * 0.5f);
    if (dir > 1.5f)
        return v2(box.x, box.y + box.w * 0.5f);
    if (dir > 0.5f)
        return v2(box.x + box.z * 0.5f, box.y + box.w);
    return v2(box.x + box.z * 0.5f, box.y);
}

/// The two ends of the arrow's base: the corners of the side opposite the
/// apex — left then right for an arrow pointing up or down, top then bottom
/// for one pointing sideways.
vec2 arrowBaseA(vec4 box, float dir)
{
    if (dir > 2.5f)
        return v2(box.x, box.y);
    if (dir > 1.5f)
        return v2(box.x + box.z, box.y);
    if (dir > 0.5f)
        return v2(box.x, box.y);
    return v2(box.x, box.y + box.w);
}

/// ditto
vec2 arrowBaseB(vec4 box, float dir)
{
    if (dir > 2.5f)
        return v2(box.x, box.y + box.w);
    if (dir > 1.5f)
        return v2(box.x + box.z, box.y + box.w);
    if (dir > 0.5f)
        return v2(box.x + box.z, box.y);
    return v2(box.x + box.z, box.y + box.w);
}

/// The signed distance from `p` to the arrow's triangle bounded by `box`,
/// pointing `dir`: apex at the middle of that side, base along the opposite
/// one. Exact inside; an underestimate outside, near a corner.
float arrowDistance(vec2 p, vec4 box, float dir)
{
    const apex = arrowApex(box, dir);
    const a = arrowBaseA(box, dir);
    const b = arrowBaseB(box, dir);
    const centre = v2(apex.x + ((a.x + b.x) * 0.5f - apex.x) * 0.6f,
        apex.y + ((a.y + b.y) * 0.5f - apex.y) * 0.6f);
    return max(max(edgeDistance(p, a, b, centre), edgeDistance(p, a, apex, centre)),
        edgeDistance(p, apex, b, centre));
}

/// The fraction of the pixel centred at `p` inside the arrow's triangle, as
/// $(LREF roundedBoxCoverage) finds it for a box.
float arrowCoverage(vec2 p, vec4 box, float dir)
{
    const d = arrowDistance(p, box, dir);
    if (abs(d) >= 1.0f)
        return coverageOf(d);
    const pitch = 1.0f / subSamples;
    float sum = 0.0f;
    foreach (j; 0 .. subSamples)
        foreach (i; 0 .. subSamples)
        {
            const s = v2(p.x - 0.5f + (i + 0.5f) * pitch, p.y - 0.5f + (j + 0.5f) * pitch);
            sum += coverageOf(arrowDistance(s, box, dir) * subSamples);
        }
    return sum / (subSamples * subSamples);
}

/// The signed distance from `p` to the line through `a` and `b`, positive on
/// the side away from `inside`.
float edgeDistance(vec2 p, vec2 a, vec2 b, vec2 inside)
{
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = sqrt(dx * dx + dy * dy);
    const nx = -dy / len;
    const ny = dx / len;
    const s = (inside.x - a.x) * nx + (inside.y - a.y) * ny > 0.0f ? -1.0f : 1.0f;
    return s * ((p.x - a.x) * nx + (p.y - a.y) * ny);
}

/// How much of the pixel at `p` a one-pixel stroke centred on the segment
/// from `a` to `b` covers, its ends cut square.
float strokeCoverage(vec2 p, vec2 a, vec2 b)
{
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = sqrt(dx * dx + dy * dy);
    const along = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len;
    const across = abs(((p.x - a.x) * -dy + (p.y - a.y) * dx) / len);
    const band = coverageOf(across - 0.5f);
    return band * coverageOf(-along) * coverageOf(along - len);
}

/// `c` composited over `under`, both premultiplied.
vec4 over(vec4 c, vec4 under) => c + under * (1.0f - c.w);

/// A channel in the sRGB encoding, decoded to linear light.
float srgbToLinear(float c)
    => c <= 0.04045f ? c / 12.92f : pow((c + 0.055f) / 1.055f, 2.4f);

/// A channel in linear light, encoded to sRGB.
float linearToSrgb(float c)
    => c <= 0.0031308f ? c * 12.92f : 1.055f * pow(c, 1.0f / 2.4f) - 0.055f;

/// The relative luminance (Rec. 709) of a linear-light colour.
float luminance(float r, float g, float b) => 0.2126f * r + 0.7152f * g + 0.0722f * b;

/**
A coverage glyph of straight colour `fill` covering `coverage` of a pixel
whose background is the straight colour `background` (`background.w` 1 when
the painter knows it, else 0), as premultiplied colour for the canvas's
gamma-space blending, by `mode` — a `Compositing`:

$(UL
    $(LI `gamma` (0): coverage as alpha, blended as encoded.)
    $(LI `linear` (1): the blend in linear light, re-encoded. The colour
    returned leaves exactly that over the background: it is the linear
    result less what blending keeps of the background.)
    $(LI `linearCorrected` (2): linear, with the coverage pushed towards an
    S-curve by `contrast` (0–1), which sharpens stems, then chosen to give
    the luminance gamma blending would — the weight the face looks designed
    at, whichever way round the colours are.)
)

Without a known background, or on an sRGB target (which blends in linear
light itself), it is `gamma`'s.
*/
vec4 glyphColour(vec4 fill, vec4 background, float coverage, float mode, float contrast, float srgb)
{
    if (mode < 0.5f || background.w < 0.5f || srgb > 0.5f)
        return premultiplied(fill, coverage, srgb);
    const fr = srgbToLinear(fill.x), fg = srgbToLinear(fill.y), fb = srgbToLinear(fill.z);
    const br = srgbToLinear(background.x), bg = srgbToLinear(background.y), bb = srgbToLinear(background.z);
    float a = coverage * fill.w;
    if (mode > 1.5f)
    {
        a = a + (a * a * (3.0f - 2.0f * a) - a) * contrast;
        const fy = luminance(fr, fg, fb), by = luminance(br, bg, bb);
        if (abs(fy - by) > 0.0001f)
        {
            const want = srgbToLinear(linearToSrgb(by) + (linearToSrgb(fy) - linearToSrgb(by)) * a);
            a = clamp((want - by) / (fy - by), 0.0f, 1.0f);
        }
    }
    const keep = 1.0f - a;
    return v4(linearToSrgb(br + (fr - br) * a) - background.x * keep,
        linearToSrgb(bg + (fg - bg) * a) - background.y * keep,
        linearToSrgb(bb + (fb - bb) * a) - background.z * keep, a);
}

/// The straight colour `c` covering `coverage` of a pixel, premultiplied,
/// decoded to linear first on an sRGB target.
vec4 premultiplied(vec4 c, float coverage, float srgb)
{
    const a = c.w * coverage;
    if (srgb > 0.5f)
        return v4(srgbToLinear(c.x) * a, srgbToLinear(c.y) * a, srgbToLinear(c.z) * a, a);
    return v4(c.x * a, c.y * a, c.z * a, a);
}

/// The premultiplied texel `c` covering `coverage` of a pixel; on an sRGB
/// target straightened to decode, then premultiplied again.
vec4 fromPremultiplied(vec4 c, float coverage, float srgb)
{
    if (srgb < 0.5f)
        return c * coverage;
    const a = c.w;
    const straight = a > 0.0f ? v4(c.x / a, c.y / a, c.z / a, a) : v4(0.0f);
    return premultiplied(straight, coverage, srgb);
}

/**
The premultiplied colour a quad record leaves at the pixel centred at `p`,
given the texels its texture coordinate reads from the coverage page, the
colour page and the image. `srgb` is the view's flag.
*/
vec4 shade(vec2 p, vec4 box, vec4 fill, vec4 edge, vec4 shape, vec4 coverageTexel,
    vec4 colourTexel, vec4 imageTexel, float srgb)
{
    const kind = shape.x;
    if (kind < 0.5f)
        return premultiplied(fill, 1.0f, srgb);
    if (kind < 1.5f)
    {
        // The border is a ring outside the box, its outer edge the box grown
        // by the thickness with the radius grown by it too.
        const t = shape.z;
        const inner = roundedBoxCoverage(p, box, shape.y);
        const outer = t > 0.0f
            ? roundedBoxCoverage(p, v4(box.x - t, box.y - t, box.z + 2.0f * t, box.w + 2.0f * t),
                shape.y + t)
            : inner;
        return over(premultiplied(edge, outer - inner, srgb), premultiplied(fill, inner, srgb));
    }
    if (kind < 2.5f)
    {
        const apex = arrowApex(box, shape.y);
        const a = arrowBaseA(box, shape.y);
        const b = arrowBaseB(box, shape.y);
        const stroke = max(strokeCoverage(p, a, apex), strokeCoverage(p, apex, b));
        return over(premultiplied(edge, stroke, srgb),
            premultiplied(fill, arrowCoverage(p, box, shape.y), srgb));
    }
    if (kind < 3.5f)
        return glyphColour(fill, edge, coverageTexel.x, shape.y, shape.z, srgb);
    if (kind < 4.5f)
        return fromPremultiplied(colourTexel, fill.w, srgb);
    if (kind < 5.5f)
    {
        // Uploaded premultiplied, so filtering never pulls in the colour of
        // a transparent neighbour (`UVK24`).
        const cover = shape.y > 0.5f ? mappedBoxCoverage(p, box, edge) : 1.0f;
        return fromPremultiplied(imageTexel, fill.w * cover, srgb);
    }
    if (kind < 6.5f)
    {
        // Under the box, nothing: a window's shadow does not darken it.
        const hole = roundedBoxCoverage(p, box, shape.y);
        if (hole >= 1.0f)
            return v4(0.0f);
        const spread = edge.y;
        const thrown = v4(box.x - spread + edge.z, box.y - spread + edge.w,
            box.z + 2.0f * spread, box.w + 2.0f * spread);
        const r = shape.y > 0.0f ? max(shape.y + spread, 0.0f) : 0.0f;
        return premultiplied(fill, blurredBoxCoverage(p, thrown, r, edge.x) * (1.0f - hole), srgb);
    }
    return premultiplied(fill, 1.0f - roundedBoxCoverage(p, box, shape.y), srgb);
}
