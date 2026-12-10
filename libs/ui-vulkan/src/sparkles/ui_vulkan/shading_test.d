/**
The canvas's shading, tested on the host against oracles that share none of
its arithmetic (`testing.md`): coverage integrated at 16×16 samples per
pixel, and the clip-space corners a viewport transform must land on whole
pixels. Host-only: a `@compute` module holds no string literals, and a test
name is one.
*/
module sparkles.ui_vulkan.shading_test;

version (unittest):

import std.math : cos, fabs, sin;

import sparkles.shaders : PushConstants, v2, v4, vec2, vec4;
import sparkles.ui_vulkan.shading;

/// The supersampled oracle's resolution per axis.
private enum samples = 16;

/// The fraction of pixel `(x, y)` inside `inside`, at `samples`² points.
package double exactCoverage(scope bool delegate(double, double) @safe pure nothrow @nogc inside,
    int x, int y) @safe pure nothrow @nogc
{
    int hits;
    foreach (j; 0 .. samples)
        foreach (i; 0 .. samples)
            hits += inside(x + (i + 0.5) / samples, y + (j + 0.5) / samples);
    return cast(double) hits / (samples * samples);
}

/// The alpha `shade` leaves at pixel `(x, y)` for a record of `shape` over
/// `box`, a white fill of `fillAlpha` and a black edge of `edgeAlpha`.
private float shadedAlpha(vec4 box, vec4 shape, int x, int y, float fillAlpha = 1,
    float edgeAlpha = 0) @safe pure nothrow @nogc
    => shade(v2(x + 0.5f, y + 0.5f), box, v4(1, 1, 1, fillAlpha), v4(0, 0, 0, edgeAlpha), shape,
        v4(0), v4(0), v4(0), 0).array[3];

/// The worst and the mean error over the pixels of `[x0, x1) × [y0, y1)`
/// partly covered by the oracle's region.
private struct Errors
{
    double worst = 0, sum = 0;
    int edgePixels;

    double mean() const @safe pure nothrow @nogc => edgePixels ? sum / edgePixels : 0;
}

private Errors compare(scope bool delegate(double, double) @safe pure nothrow @nogc inside,
    scope float delegate(int, int) @safe pure nothrow @nogc rendered,
    int x0, int y0, int x1, int y1) @safe pure nothrow @nogc
{
    Errors e;
    foreach (y; y0 .. y1)
        foreach (x; x0 .. x1)
        {
            const want = exactCoverage(inside, x, y);
            const err = fabs(rendered(x, y) - want);
            if (err > e.worst)
                e.worst = err;
            if (want > 0 && want < 1)
            {
                e.sum += err;
                ++e.edgePixels;
            }
        }
    return e;
}

/// Inside the box `(bx, by, bw, bh)` with corners of radius `r`.
package bool inRoundedBox(double px, double py, double bx, double by, double bw, double bh,
    double r) @safe pure nothrow @nogc
{
    if (px < bx || px > bx + bw || py < by || py > by + bh)
        return false;
    const cx = px < bx + r ? bx + r : px > bx + bw - r ? bx + bw - r : px;
    const cy = py < by + r ? by + r : py > by + bh - r ? by + bh - r : py;
    return (px - cx) ^^ 2 + (py - cy) ^^ 2 <= r * r;
}

@("ui_vulkan.shading.roundedBoxCoverageWithinTolerance")
@safe pure nothrow @nogc
unittest
{
    // `UVK11`: radii 0, 3 and 12 CSS px at densities 1 and 2.75, on boxes of
    // whole and fractional sizes.
    static immutable float[2][3] sizes = [[40, 24], [17, 9.5f], [64, 64]];
    foreach (density; [1.0f, 2.75f])
        foreach (css; [0, 3, 12])
            foreach (size; sizes)
            {
                const r = css * density;
                const box = v4(5, 7, size[0], size[1]);
                const radius = r < size[0] / 2 && r < size[1] / 2 ? r
                    : (size[0] < size[1] ? size[0] : size[1]) / 2;
                const shape = v4(QuadKind.roundedBox, radius, 0, 1);
                const e = compare((px, py) => inRoundedBox(px, py, 5, 7, size[0], size[1], radius),
                    (x, y) => shadedAlpha(box, shape, x, y), 0, 0, 80, 80);
                assert(e.worst <= 16.0 / 255, "worst");
                assert(e.mean <= 2.0 / 255, "mean");
            }
}

@("ui_vulkan.shading.roundedBorderRingWithinTolerance")
@safe pure nothrow @nogc
unittest
{
    // The ring outside a rounded box: between its edge and the edge grown by
    // the border's thickness, radius grown with it, as the reference draws it.
    foreach (t; [1.0f, 2.0f, 2.75f])
        foreach (r; [3.0f, 12.0f])
        {
            const box = v4(10, 10, 40, 30);
            const shape = v4(QuadKind.roundedBox, r, t, t + 1);
            const e = compare((px, py) => inRoundedBox(px, py, 10 - t, 10 - t, 40 + 2 * t,
                    30 + 2 * t, r + t) && !inRoundedBox(px, py, 10, 10, 40, 30, r),
                (x, y) => shadedAlpha(box, shape, x, y, 0, 1), 0, 0, 64, 64);
            assert(e.worst <= 16.0 / 255, "worst");
            assert(e.mean <= 2.0 / 255, "mean");
        }
}

@("ui_vulkan.shading.aSolidQuadCoversEveryPixelFully")
@safe pure nothrow @nogc
unittest
{
    // `UVK9`: the quad is the box; the shading adds no coverage of its own.
    const box = v4(3, 4, 5, 6);
    foreach (y; 4 .. 10)
        foreach (x; 3 .. 8)
            assert(shadedAlpha(box, v4(QuadKind.solid, 0, 0, 0), x, y, 0.5f) == 0.5f);
}

/// Inside the arrow's triangle: apex at the top's middle, base along the
/// bottom of `(bx, by, bw, bh)`.
package bool inArrow(double px, double py, double bx, double by, double bw, double bh)
    @safe pure nothrow @nogc
{
    if (py > by + bh || py < by)
        return false;
    const half = bw / 2 * (py - by) / bh;
    return fabs(px - (bx + bw / 2)) <= half;
}

@("ui_vulkan.shading.arrowEdgesWithinTolerance")
@safe pure nothrow @nogc
unittest
{
    // `UVK11`'s tolerance on the arrow's edges: the triangle of
    // `arrowTriangle` for cells 16 and 42 px tall.
    foreach (size; [5.0f, 14.0f])
    {
        const box = v4(20.5f, 10, 2 * size, size + 1);
        const shape = v4(QuadKind.arrow, 0, 0, 1);
        const e = compare((px, py) => inArrow(px, py, 20.5, 10, 2 * size, size + 1),
            (x, y) => shadedAlpha(box, shape, x, y), 0, 0, 64, 40);
        assert(e.worst <= 16.0 / 255, "worst");
        assert(e.mean <= 2.0 / 255, "mean");
    }
}

@("ui_vulkan.shading.arrowPointsEachWay")
@safe pure nothrow @nogc
unittest
{
    // `PLC10`: `shape.y` turns the same triangle to each edge. Each direction
    // is the upward one seen through a mirror or a transpose, so it is held
    // to the same tolerance against the same reference.
    enum size = 14.0;
    enum w = 2 * size, h = size + 1;
    const down = v4(20.5f, 10, w, h);
    auto e = compare((px, py) => inArrow(px, 2 * 10 + h - py, 20.5, 10, w, h),
        (x, y) => shadedAlpha(down, v4(QuadKind.arrow, 1, 0, 1), x, y), 0, 0, 64, 40);
    assert(e.worst <= 16.0 / 255 && e.mean <= 2.0 / 255, "down");

    const left = v4(10, 20.5f, h, w);
    e = compare((px, py) => inArrow(20.5 + (py - 20.5), 10 + (px - 10), 20.5, 10, w, h),
        (x, y) => shadedAlpha(left, v4(QuadKind.arrow, 2, 0, 1), x, y), 0, 0, 40, 64);
    assert(e.worst <= 16.0 / 255 && e.mean <= 2.0 / 255, "left");

    const right = v4(10, 20.5f, h, w);
    e = compare((px, py) => inArrow(20.5 + (py - 20.5), 10 + (10 + h - px), 20.5, 10, w, h),
        (x, y) => shadedAlpha(right, v4(QuadKind.arrow, 3, 0, 1), x, y), 0, 0, 40, 64);
    assert(e.worst <= 16.0 / 255 && e.mean <= 2.0 / 255, "right");
}

@("ui_vulkan.shading.premultipliesAndDecodesForSrgb")
@safe pure nothrow @nogc
unittest
{
    // `UVK6`: straight colour in, premultiplied out.
    const p = premultiplied(v4(0.8f, 0.4f, 0.2f, 0.5f), 1, 0);
    assert(p.array == [0.4f, 0.2f, 0.1f, 0.5f]);
    // `UVK7`: on an sRGB target an opaque colour is decoded, so the target's
    // encoding stores the value a `UNORM` target stores.
    const s = premultiplied(v4(0.5f, 1, 0, 1), 1, 1);
    assert(fabs(s.array[0] - 0.21404f) < 1e-4 && s.array[1] == 1 && s.array[2] == 0);
    // A colour glyph arrives premultiplied and keeps its colour.
    const g = shade(v2(0.5f, 0.5f), v4(0, 0, 1, 1), v4(1, 1, 1, 1), v4(0), v4(QuadKind.colourGlyph, 0, 0, 0),
        v4(0), v4(0.25f, 0, 0, 0.5f), v4(0), 0);
    assert(g.array == [0.25f, 0, 0, 0.5f]);
    // An image's texels are premultiplied (`UVK24`), and the foreground
    // alpha scales them.
    const i = shade(v2(0.5f, 0.5f), v4(0, 0, 1, 1), v4(1, 1, 1, 0.5f), v4(0), v4(QuadKind.image, 0, 0, 0),
        v4(0), v4(0), v4(0.5f, 0.25f, 0, 0.5f), 0);
    assert(i.array == [0.25f, 0.125f, 0, 0.25f]);
    // On an sRGB target, straightened to decode: half-alpha white stays white.
    const w = shade(v2(0.5f, 0.5f), v4(0, 0, 1, 1), v4(1, 1, 1, 1), v4(0), v4(QuadKind.image, 0, 0, 0),
        v4(0), v4(0), v4(0.5f, 0.5f, 0.5f, 0.5f), 1);
    assert(w.array == [0.5f, 0.5f, 0.5f, 0.5f]);
}

/// Inside the box `box` turned by `radians` clockwise about its centre.
private bool inTurnedBox(double px, double py, vec4 box, double radians) @safe pure nothrow @nogc
{
    import std.math : cos, sin;
    const b = box.array;
    const mx = b[0] + b[2] / 2, my = b[1] + b[3] / 2;
    const dx = px - mx, dy = py - my;
    // Back through the turn.
    const lx = cos(radians) * dx + sin(radians) * dy, ly = -sin(radians) * dx + cos(radians) * dy;
    return lx >= -b[2] / 2 && lx <= b[2] / 2 && ly >= -b[3] / 2 && ly <= b[3] / 2;
}

@("ui_vulkan.shading.mappedBoxCoverage.matchesATurnedBox")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: a turned image's edges, against the supersampled oracle.
    import std.math : PI;
    const box = v4(10.25f, 8.5f, 37, 21);
    foreach (radians; [0.0, PI / 7, PI / 4, 2.0, -PI / 2])
    {
        const m = v4(cast(float) cos(radians), cast(float) -sin(radians), cast(float) sin(radians),
            cast(float) cos(radians));
        const e = compare((px, py) => inTurnedBox(px, py, box, radians),
            (x, y) => mappedBoxCoverage(v2(x + 0.5f, y + 0.5f), box, m), 0, 0, 60, 50);
        assert(e.worst <= 16.0 / 255 && e.mean <= 6.0 / 255, "a turned box's edge pixels");
    }
    // The identity covers whole-pixel boxes exactly, as a solid fill does.
    const whole = v4(3, 4, 10, 6), identity = v4(1, 0, 0, 1);
    foreach (y; 0 .. 14)
        foreach (x; 0 .. 16)
        {
            const want = x >= 3 && x < 13 && y >= 4 && y < 10 ? 1.0f : 0.0f;
            assert(mappedBoxCoverage(v2(x + 0.5f, y + 0.5f), whole, identity) == want);
        }
    // A map that collapses the box covers nothing.
    assert(mappedBoxCoverage(v2(8, 7), whole, v4(1, 1, 1, 1)) == 0);
    // A mirror about the centre covers what the box does: its corners turn
    // the other way, and the area keeps its sign.
    const offGrid = v4(3.3f, 4.6f, 7.2f, 2.1f);
    foreach (y; 3 .. 9)
        foreach (x; 2 .. 12)
        {
            const p = v2(x + 0.5f, y + 0.5f);
            assert(fabs(mappedBoxCoverage(p, offGrid, v4(-1, 0, 0, 1))
                - mappedBoxCoverage(p, offGrid, identity)) < 1e-5);
        }
}

@("ui_vulkan.shading.mappedBoxCoverage.minifiedBoxesCoverTheirArea")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: a box narrower than a pixel, whose opposite edges both cross
    // it, covers no more of it than the box's own area, against the
    // supersampled oracle (at 64² samples, as a tenth of a pixel is finer
    // than the 16² grid resolves).
    import std.math : PI;

    const identity = v4(1, 0, 0, 1);
    // A 0.1 × 0.1 box centred on a pixel covers a hundredth of it.
    assert(fabs(mappedBoxCoverage(v2(4.5f, 4.5f), v4(4.45f, 4.45f, 0.1f, 0.1f), identity) - 0.01f) < 1e-5);
    // A 1 × 1 box drawn a tenth of its size, anywhere within the pixel.
    const tenth = v4(0.1f, 0, 0, 0.1f);
    foreach (at; [v2(4.5f, 4.5f), v2(4.2f, 4.7f), v2(4.94f, 4.06f)])
    {
        const box = v4(at.array[0] - 0.5f, at.array[1] - 0.5f, 1, 1);
        assert(fabs(mappedBoxCoverage(v2(4.5f, 4.5f), box, tenth) - 0.01f) < 1e-5);
    }
    // A 0.7 × 0.7 square turned 45° on a pixel's centre lies inside that
    // pixel (its half-diagonal is 0.495): it covers 0.49 of it and none of
    // its neighbours, though their squares reach within a pixel of it.
    {
        const r = PI / 4;
        const m = v4(cast(float) cos(r), cast(float) -sin(r), cast(float) sin(r), cast(float) cos(r));
        const box = v4(10.5f - 0.35f, 8.5f - 0.35f, 0.7f, 0.7f);
        assert(fabs(mappedBoxCoverage(v2(10.5f, 8.5f), box, m) - 0.49f) < 1e-5);
        foreach (n; [v2(9.5f, 8.5f), v2(11.5f, 8.5f), v2(10.5f, 7.5f), v2(10.5f, 9.5f), v2(11.5f, 9.5f)])
            assert(mappedBoxCoverage(n, box, m) == 0, "a neighbour of the turned square");
    }
    // Thin and small boxes, turned and not, each pixel within 0.03 of the
    // oracle; summed over the pixels they touch, they cover their area to
    // float precision: each pixel an edge crosses is the area of its square
    // inside the box, not a fade across a span of its own.
    foreach (radians; [0.0, PI / 7, PI / 4, 2.0])
        foreach (size; [v2(0.1f, 0.1f), v2(0.3f, 0.6f), v2(4, 0.25f), v2(0.5f, 3), v2(0.7f, 0.7f)])
        foreach (centre; [v2(10.3f, 8.6f), v2(10.5f, 8.5f)])
        {
            const w = size.array[0], h = size.array[1];
            const box = v4(centre.array[0] - w / 2, centre.array[1] - h / 2, w, h);
            const m = v4(cast(float) cos(radians), cast(float) -sin(radians), cast(float) sin(radians),
                cast(float) cos(radians));
            double sum = 0;
            foreach (y; 4 .. 14)
                foreach (x; 6 .. 16)
                {
                    const got = mappedBoxCoverage(v2(x + 0.5f, y + 0.5f), box, m);
                    enum fine = 64;
                    int hits;
                    foreach (j; 0 .. fine)
                        foreach (i; 0 .. fine)
                            hits += inTurnedBox(x + (i + 0.5) / fine, y + (j + 0.5) / fine, box, radians);
                    const want = cast(double) hits / (fine * fine);
                    assert(fabs(got - want) <= 0.03, "a sub-pixel box's pixel");
                    sum += got;
                }
            assert(fabs(sum - w * h) <= 1e-3 * w * h, "a sub-pixel box's area");
        }
}

@("ui_vulkan.shading.aMappedImagesCornersTurnAboutItsCentre")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: a quarter turn of a 40 × 20 box about its centre (50, 30),
    // grown by a one-pixel outset; the texture coordinate runs past the
    // source rectangle by the outset.
    const view = PushConstants!CanvasView(CanvasView(extent: v2(800, 600)));
    const box = v4(30, 20, 40, 20);
    const quarter = v4(0, -1, 1, 0);
    const shape = v4(QuadKind.image, 1, 1, 1);
    const tex = v4(0, 0, 1, 1);
    // Corner 0 is (29, 19) before the turn: (-21, -11) from the centre,
    // turned to (11, -21), so (61, 9).
    const v = canvasVertex(0, box, v4(1), quarter, shape, tex, view);
    const x = (v.position.array[0] + 1) / 2 * 800, y = (v.position.array[1] + 1) / 2 * 600;
    assert(fabs(x - 61) < 1e-3 && fabs(y - 9) < 1e-3);
    assert(fabs(v.vTexCoord.array[0] + 1 / 40.0f) < 1e-6 && fabs(v.vTexCoord.array[1] + 1 / 20.0f) < 1e-6);
    // An unmapped image's corners stay put.
    const plain = canvasVertex(3, box, v4(1), v4(0), v4(QuadKind.image, 0, 0, 0), tex, view);
    assert(fabs((plain.position.array[0] + 1) / 2 * 800 - 70) < 1e-3);
}

@("ui_vulkan.shading.aMappedImagesOutsetsFollowEachPair")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: a box 2²⁰ wide and 1 tall, squeezed 2²⁰ times along x into
    // one display pixel, reaches a display pixel past each pair of edges:
    // 2²⁰ of its units across, 1 down, not 2²⁰ both ways.
    const view = PushConstants!CanvasView(CanvasView(extent: v2(800, 600)));
    enum float wide = 1 << 20;
    const m = v4(1 / wide, 0, 0, 1);
    const o = mappedOutsets(wide / 2, 0.5f, m);
    assert(o.array == [wide, 1.0f]);
    const box = v4(100.5f - wide / 2, 40, wide, 1);
    const shape = v4(QuadKind.image, 1, o.array[1], o.array[0]);
    const v = canvasVertex(3, box, v4(1), m, shape, v4(0, 0, 1, 1), view);
    const x = (v.position.array[0] + 1) / 2 * 800, y = (v.position.array[1] + 1) / 2 * 600;
    assert(fabs(x - 102) < 1e-3 && fabs(y - 42) < 1e-3, "the corner a pixel past the mapped box");
}

@("ui_vulkan.shading.aMappedImagesTexCoordIsInBoxSpace")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: a box 2⁻²⁴ wide at x = 0, stretched 2²⁵ times along x,
    // covers two display pixels, −1 to 1 about its centre. The pixel centred
    // at x = 0.5 is three quarters across it, so it samples at u = 0.75
    // however narrow the box is: no floor on its width moves the coordinate.
    const view = PushConstants!CanvasView(CanvasView(extent: v2(800, 600)));
    enum float narrow = 1.0f / (1 << 24);
    const m = v4(2.0f * (1 << 24), 0, 0, 1);
    const o = mappedOutsets(narrow / 2, 0.5f, m);
    const box = v4(0, 0, narrow, 1);
    const shape = v4(QuadKind.image, 1, o.array[1], o.array[0]);
    const left = canvasVertex(0, box, v4(1), m, shape, v4(0, 0, 1, 1), view);
    const right = canvasVertex(1, box, v4(1), m, shape, v4(0, 0, 1, 1), view);
    const lx = (left.position.array[0] + 1) / 2 * 800, rx = (right.position.array[0] + 1) / 2 * 800;
    const t = (0.5f - lx) / (rx - lx);
    const u = left.vTexCoord.array[0] + t * (right.vTexCoord.array[0] - left.vTexCoord.array[0]);
    assert(fabs(u - 0.75f) < 1e-3);
}

@("ui_vulkan.shading.aTranslatedNarrowMappedImageKeepsItsCorners")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: the box 2⁻²⁴ wide stretched 2²⁵ times, moved to (100, 40).
    // Its corners and its centre all round to x = 100 in float32, so the
    // corners are found from the half-extents and outsets, then added to
    // the centre: the quad reaches from 98 to 102 (the box from 99 to 101,
    // a display pixel past each edge), 39 to 42 down, and the pixel
    // centred at x = 100.5 still samples at u = 0.75.
    const view = PushConstants!CanvasView(CanvasView(extent: v2(800, 600)));
    enum float narrow = 1.0f / (1 << 24);
    const m = v4(2.0f * (1 << 24), 0, 0, 1);
    const o = mappedOutsets(narrow / 2, 0.5f, m);
    const box = v4(100, 40, narrow, 1);
    const shape = v4(QuadKind.image, 1, o.array[1], o.array[0]);
    float[2][4] corners;
    float[4] us;
    foreach (i; 0 .. 4)
    {
        const v = canvasVertex(i, box, v4(1), m, shape, v4(0, 0, 1, 1), view);
        corners[i] = [(v.position.array[0] + 1) / 2 * 800, (v.position.array[1] + 1) / 2 * 600];
        us[i] = v.vTexCoord.array[0];
    }
    const float[2][4] want = [[98, 39], [102, 39], [98, 42], [102, 42]];
    foreach (i; 0 .. 4)
        assert(fabs(corners[i][0] - want[i][0]) < 1e-3 && fabs(corners[i][1] - want[i][1]) < 1e-3,
            "a translated mapped corner");
    const t = (100.5f - corners[0][0]) / (corners[1][0] - corners[0][0]);
    assert(fabs(us[0] + t * (us[1] - us[0]) - 0.75f) < 1e-3);
}

@("ui_vulkan.shading.imageSampleCoord.keepsToTheCrop")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: the first texel of a two-texel image, mapped: a coordinate
    // past it, where the quad runs on into the outset or across the box's
    // edge, is held at the texel's centre, so the next texel is never
    // filtered in; an unmapped image samples where it is.
    const rect = v4(0, 0, 0.5f, 1);
    const fill = v4(0.25f, 0.5f, 0, 1);
    const mapped = v4(QuadKind.image, 1, 1, 1);
    assert(imageSampleCoord(v2(0.625f, 0.5f), rect, fill, mapped).array == [0.25f, 0.5f]);
    assert(imageSampleCoord(v2(-0.1f, 1.2f), rect, fill, mapped).array == [0.25f, 0.5f]);
    // Inside a wider crop, between texel centres, untouched.
    const wide = v4(0, 0, 1, 1), quarter = v4(0.125f, 0.5f, 0, 1);
    assert(imageSampleCoord(v2(0.4f, 0.5f), wide, quarter, mapped).array == [0.4f, 0.5f]);
    assert(imageSampleCoord(v2(0.625f, 0.5f), rect, fill, v4(QuadKind.image, 0, 0, 0)).array == [0.625f, 0.5f]);
}

@("ui_vulkan.shading.cornersLandOnWholePixels")
@safe pure nothrow @nogc
unittest
{
    // The viewport transform of each corner's clip position must give back
    // the box's integer corners, or a plain fill would miss its last pixel
    // row (`UVK9`).
    const view = PushConstants!CanvasView(CanvasView(extent: v2(800, 600)));
    const box = v4(13, 7, 120, 31);
    const float[2][4] want = [[13, 7], [133, 7], [13, 38], [133, 38]];
    foreach (i; 0 .. 4)
    {
        const v = canvasVertex(i, box, v4(0), v4(0), v4(0), v4(0, 0, 1, 1), view);
        const x = (v.position.array[0] + 1) / 2 * 800;
        const y = (v.position.array[1] + 1) / 2 * 600;
        assert(fabs(x - want[i][0]) < 1e-3 && fabs(y - want[i][1]) < 1e-3);
    }
    const t = canvasVertex(3, box, v4(0), v4(0), v4(0), v4(0.25f, 0.5f, 0.75f, 1), view);
    assert(t.vTexCoord.array == [0.75f, 1]);
}

@("ui_vulkan.shading.aTurnedTargetKeepsTheDisplaysLayout")
@safe pure nothrow @nogc
unittest
{
    // `UVK39`: on a target the presentation engine turns, each corner lands
    // where the turn brings it back to its display pixel, and a fragment's
    // display pixel is found again from its target pixel.
    import sparkles.ui_vulkan.shading : displayToTarget, targetExtent, targetToDisplay;

    const display = v2(800, 600);
    const box = v4(13, 7, 120, 31);
    // The box's top-left corner on the target, for each turn: a quarter turn
    // clockwise brings target (600 - 7, 13) to display (13, 7).
    const float[2][4] topLeft = [[13, 7], [593, 13], [787, 593], [7, 787]];
    foreach (turn; 0 .. 4)
    {
        const view = PushConstants!CanvasView(CanvasView(extent: display, turn: turn));
        const target = targetExtent(display, turn);
        assert(target.x == (turn % 2 ? 600 : 800) && target.y == (turn % 2 ? 800 : 600));
        const v = canvasVertex(0, box, v4(0), v4(0), v4(0), v4(0, 0, 1, 1), view);
        const x = (v.position.array[0] + 1) / 2 * target.array[0];
        const y = (v.position.array[1] + 1) / 2 * target.array[1];
        assert(fabs(x - topLeft[turn][0]) < 1e-3 && fabs(y - topLeft[turn][1]) < 1e-3);
        static immutable float[2][3] points = [[0.5f, 0.5f], [13.5f, 200.5f], [799.5f, 599.5f]];
        foreach (pt; points)
        {
            const p = v2(pt[0], pt[1]);
            const back = targetToDisplay(displayToTarget(p, display, turn), display, turn);
            assert(fabs(back.x - p.x) < 1e-4 && fabs(back.y - p.y) < 1e-4);
        }
    }
}

@("ui_vulkan.shading.anInstanceIsFiveVectors")
@safe pure nothrow @nogc
unittest
{
    // The vertex input attributes are declared from these offsets.
    static assert(Instance.sizeof == 80);
    static assert(Instance.box.offsetof == 0 && Instance.texRect.offsetof == 64);
}

// What blending a premultiplied `src` over the straight background `bg`
// leaves: the canvas's fixed-function `src + dst·(1 − α)`.
private float[3] over(vec4 src, vec4 bg) @safe pure nothrow @nogc
    => [src.x + bg.x * (1 - src.w), src.y + bg.y * (1 - src.w), src.z + bg.z * (1 - src.w)];

@("ui_vulkan.shading.glyphColour.gammaIsCoverageAsAlpha")
@safe pure nothrow @nogc unittest
{
    // Without a known background every mode is the encoded blend it always was.
    const white = v4(1, 1, 1, 1), black = v4(0, 0, 0, 0);
    foreach (mode; [0.0f, 1.0f, 2.0f])
        assert(glyphColour(white, black, 0.5f, mode, 0, 0) == premultiplied(white, 0.5f, 0));
    assert(glyphColour(white, v4(0, 0, 0, 1), 0.5f, 0, 0, 0) == premultiplied(white, 0.5f, 0));
}

@("ui_vulkan.shading.glyphColour.linearBlendsInLinearLight")
@safe pure nothrow @nogc unittest
{
    // Half coverage of white on black is half the light: 0.5 linear, 0.735
    // encoded — not the 0.5 encoded gamma blending leaves.
    const bg = v4(0, 0, 0, 1);
    auto r = over(glyphColour(v4(1, 1, 1, 1), bg, 0.5f, 1, 0, 0), bg);
    assert(fabs(r[0] - linearToSrgb(0.5f)) < 1e-4f && fabs(r[0] - 0.7354f) < 1e-3f);
    // And black on white is half the light the other way: 0.735 again.
    const paper = v4(1, 1, 1, 1);
    r = over(glyphColour(v4(0, 0, 0, 1), paper, 0.5f, 1, 0, 0), paper);
    assert(fabs(r[0] - 0.7354f) < 1e-3f, "dark text loses weight in linear light");
    // Full and no coverage leave the text's and the background's own colour.
    const red = v4(0.8f, 0.1f, 0.2f, 1), blue = v4(0.1f, 0.2f, 0.9f, 1);
    r = over(glyphColour(red, blue, 1, 1, 0, 0), blue);
    assert(fabs(r[0] - 0.8f) < 1e-4f && fabs(r[2] - 0.2f) < 1e-4f);
    r = over(glyphColour(red, blue, 0, 1, 0, 0), blue);
    assert(fabs(r[0] - 0.1f) < 1e-4f && fabs(r[2] - 0.9f) < 1e-4f);
}

@("ui_vulkan.shading.glyphColour.correctedKeepsTheEncodedWeight")
@safe pure nothrow @nogc unittest
{
    // Linear-corrected blends in linear light but at the coverage that gives
    // the luminance encoded blending gives: grey text keeps its weight.
    const fg = v4(1, 1, 1, 1), bg = v4(0, 0, 0, 1);
    foreach (c; [0.1f, 0.25f, 0.5f, 0.75f, 0.9f])
    {
        const r = over(glyphColour(fg, bg, c, 2, 0, 0), bg);
        assert(fabs(r[0] - c) < 1e-3f, "white on black at the encoded weight");
    }
    // Contrast pushes coverage from mid-grey: up above it, down below.
    const hi = over(glyphColour(fg, bg, 0.75f, 2, 1, 0), bg)[0];
    const lo = over(glyphColour(fg, bg, 0.25f, 2, 1, 0), bg)[0];
    assert(hi > 0.75f + 0.05f && lo < 0.25f - 0.05f);
    // A colour on a colour of equal luminance is plain linear blending.
    const a = over(glyphColour(v4(0.5f, 0.5f, 0.5f, 1), v4(0.5f, 0.5f, 0.5f, 1), 0.3f, 2, 0, 0),
        v4(0.5f, 0.5f, 0.5f, 1));
    assert(fabs(a[0] - 0.5f) < 1e-4f);
}

// The box's coverage convolved with a Gaussian of `sigma` at the pixel
// centred at (px, py): a direct sum over a quarter-pixel grid to ±4σ, its
// points between the box's whole-pixel edges, never on them.
private double convolved(double px, double py, double x0, double y0, double w, double h,
    double r, double sigma) @safe pure nothrow @nogc
{
    import std.math : exp, PI, sqrt;

    enum pitch = 0.25;
    const reach = 4 * sigma;
    double sum = 0, weights = 0;
    for (double dy = -reach + pitch / 2; dy <= reach; dy += pitch)
        for (double dx = -reach + pitch / 2; dx <= reach; dx += pitch)
        {
            const g = exp(-(dx * dx + dy * dy) / (2 * sigma * sigma));
            weights += g;
            if (inRoundedBox(px + dx, py + dy, x0, y0, w, h, r))
                sum += g;
        }
    return sum / weights;
}

@("ui_vulkan.shading.blurredBoxCoverage.matchesAConvolution")
@safe pure nothrow @nogc unittest
{
    // A window-like box, blurred as Adwaita's two shadows blur: 14 and 5 CSS
    // pixels of blur radius, σ 7 and 2.5; and a box smaller than its blur.
    static immutable float[4][3] cases = [[20, 24, 90, 60], [20, 24, 90, 60], [40, 40, 12, 8]];
    static immutable float[3] radii = [15, 15, 4];
    static immutable float[3] sigmas = [7, 2.5f, 6];
    foreach (c; 0 .. 3)
    {
        const b = cases[c];
        double worst = 0;
        for (int y = 0; y < 110; y += 3)
            for (int x = 0; x < 130; x += 3)
            {
                const want = convolved(x + 0.5, y + 0.5, b[0], b[1], b[2], b[3], radii[c], sigmas[c]);
                const got = blurredBoxCoverage(v2(x + 0.5f, y + 0.5f), v4(b[0], b[1], b[2], b[3]),
                    radii[c], sigmas[c]);
                const err = fabs(got - want);
                if (err > worst)
                    worst = err;
            }
        assert(worst <= 4.0 / 255, "within 4/255 of the convolution (`UVK40`)");
    }
    // No blur is the box itself.
    assert(blurredBoxCoverage(v2(30.5f, 30.5f), v4(20, 24, 90, 60), 15, 0) == 1);
    assert(blurredBoxCoverage(v2(10.5f, 10.5f), v4(20, 24, 90, 60), 15, 0) == 0);
}

@("ui_vulkan.shading.shadow.isOnlyOutsideTheBox")
@safe pure nothrow @nogc unittest
{
    // Adwaita's window shadow: 14px of blur spread 5, black at 15 %.
    const box = v4(40, 40, 120, 80);
    const shape = v4(QuadKind.shadow, 15, 0, 40);
    const edge = v4(7, 5, 0, 0);
    float alpha(int x, int y)
        => shade(v2(x + 0.5f, y + 0.5f), box, v4(0, 0, 0, 0.15f), edge, shape, v4(0), v4(0),
            v4(0), 0).array[3];
    // Under the box: nothing, so the window is not darkened.
    assert(alpha(100, 80) == 0 && alpha(41, 60) == 0);
    // Just outside an edge: most of the 15 %, fading with distance.
    const near = alpha(100, 37), mid = alpha(100, 30), far = alpha(100, 10);
    assert(near > 0.08f && near <= 0.15f && mid < near && far < mid && far < 0.01f);
    // Beyond a rounded corner, inside the box's square: shadow, not window.
    assert(alpha(41, 41) > 0.05f);
    // An offset moves it: more below than above.
    const dropped = v4(7, 5, 0, 6);
    float alphaDropped(int x, int y)
        => shade(v2(x + 0.5f, y + 0.5f), box, v4(0, 0, 0, 0.15f), dropped, shape, v4(0), v4(0),
            v4(0), 0).array[3];
    assert(alphaDropped(100, 124) > alphaDropped(100, 35));
}

@("ui_vulkan.shading.outside.coversWhatTheRoundedBoxDoesNot")
@safe pure nothrow @nogc unittest
{
    const box = v4(10, 10, 60, 40);
    const shape = v4(QuadKind.outside, 15, 0, 0);
    // Exact against the oracle at every pixel of a corner: the box's
    // coverage's complement.
    foreach (y; 10 .. 26)
        foreach (x; 10 .. 26)
        {
            const want = 1 - exactCoverage((double px, double py)
                => inRoundedBox(px, py, 10, 10, 60, 40, 15), x, y);
            const got = shade(v2(x + 0.5f, y + 0.5f), box, v4(0, 0, 0, 1), v4(0), shape, v4(0),
                v4(0), v4(0), 0).array[3];
            assert(fabs(got - want) <= 16.0 / 255, "within `UVK11`'s tolerance");
        }
    // Inside, nothing to erase; in the corner's tip, all of it.
    assert(shade(v2(40.5f, 30.5f), box, v4(0, 0, 0, 1), v4(0), shape, v4(0), v4(0), v4(0), 0)
        .array[3] == 0);
    assert(shade(v2(10.5f, 10.5f), box, v4(0, 0, 0, 1), v4(0), shape, v4(0), v4(0), v4(0), 0)
        .array[3] == 1);
}

@("ui_vulkan.shading.mappedBoxCoverage.wholePixelEdgesAreExact")
@safe pure nothrow @nogc
unittest
{
    // `UVK44`: an edge along a pixel's own edge is where a float rounding
    // lands it a hair to either side. Whichever side, the pixel takes that
    // hair of coverage, not a fraction of itself: no fringe beside a
    // whole-pixel box, no edge counted twice inside a fractional one.
    import std.math : PI;

    const identity = v4(1, 0, 0, 1);
    // A 20 × 29 box: the row above it is outside, wholly.
    assert(mappedBoxCoverage(v2(15.5f, 9.5f), v4(10, 10, 20, 29), identity) == 0);
    // Edges that meet a pixel's edge from inside, each pixel covered by
    // what the box holds of it.
    assert(fabs(mappedBoxCoverage(v2(10.5f, 0.5f), v4(0, 0, 10.5f, 82), identity) - 0.5f) < 1e-5);
    assert(fabs(mappedBoxCoverage(v2(0.5f, 0.5f), v4(0, 0, 7, 0.3f), identity) - 0.3f) < 1e-5);
    assert(fabs(mappedBoxCoverage(v2(10.5f, 30.5f), v4(10, 10, 30, 20.3f), identity) - 0.3f) < 1e-5);

    // Every whole-pixel size to 200, square and 20 tall, at its border
    // pixels: exact under the identity and a half turn (which maps the box
    // onto itself), and within the turn's own area under a tilt of a
    // millionth of a radian.
    static vec4 turn(double radians) => v4(cast(float) cos(radians), cast(float) -sin(radians),
        cast(float) sin(radians), cast(float) cos(radians));
    foreach (radians; [0.0, PI, 1e-6, -1e-6])
    {
        const m = turn(radians), tolerance = radians == 0 || radians == PI ? 0 : 1e-3;
        foreach (w; 1 .. 201)
            foreach (h; [w, 20])
            {
                const box = v4(10, 10, w, h);
                foreach (y; 7 .. 14 + h)
                    foreach (x; 7 .. 14 + w)
                    {
                        if (y > 13 && y < h + 6 && x > 13 && x < w + 6)
                            continue; // deep inside: not a border pixel
                        const want = x >= 10 && x < 10 + w && y >= 10 && y < 10 + h ? 1.0f : 0.0f;
                        const got = mappedBoxCoverage(v2(x + 0.5f, y + 0.5f), box, m);
                        assert(fabs(got - want) <= tolerance, "a whole-pixel box's border pixel");
                    }
            }
    }
}
