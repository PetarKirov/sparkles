/**
The Dynamic Layout page's two emblems, drawn in RGBA on the CPU: a rounded
eight-point star and a twelve-petal flower with a ring cut out of its
heart. Both are polar curves `r(θ)` whose extremes fall on the axes, so a
shape's opaque bounds are its raster's square: the wrap hull, normalized to
those bounds, lands on the drawn shape.

A turn is drawn by turning the sample point, so a spinning emblem is drawn
again each frame; its drop shadow, as CSS's `filter: drop-shadow` under a
`transform`, turns with it.
*/
module emblems;

import std.math : abs, pow, sqrt;

@safe:

/// Which emblem.
enum Emblem : ubyte { star, flower }

/// A drop shadow under an emblem, in the emblem's own (unturned) frame.
struct DropShadow
{
    /// Downward offset and blur, in raster pixels.
    double dy = 0, blur = 0;
    /// `0xRRGGBB` and opacity.
    uint colour;
    double alpha = 0;
}

// Chebyshev T_n(c) = cos(n·θ) for c = cos θ, without a trigonometric call.
private double chebyshev(int n, double c) pure nothrow @nogc
{
    double a = 1, b = c;
    if (n == 0)
        return 1;
    foreach (_; 1 .. n)
    {
        const next = 2 * c * b - a;
        a = b;
        b = next;
    }
    return b;
}

/**
The emblem's radius, as a fraction of its outer radius, toward the unit
direction (`ux`, `uy`).
*/
double emblemRadius(Emblem e, double ux, double uy) pure nothrow @nogc
{
    final switch (e)
    {
    case Emblem.star:
        // Eight points on the axes and diagonals; broad valleys, rounded tips.
        const c8 = chebyshev(8, ux);
        return 0.6 + 0.4 * pow((1 + c8) / 2, 1.3);
    case Emblem.flower:
        // Twelve petals: |cos 6θ| peaks every 30°, with cusps between.
        const c6 = abs(chebyshev(6, ux));
        return 0.74 + 0.26 * sqrt(c6);
    }
}

///
@("emblems.emblemRadius.extremesOnTheAxes")
@safe pure nothrow @nogc
unittest
{
    import std.math : isClose, SQRT1_2;
    foreach (e; [Emblem.star, Emblem.flower])
    {
        assert(isClose(emblemRadius(e, 1, 0), 1));
        assert(isClose(emblemRadius(e, 0, 1), 1));
        assert(isClose(emblemRadius(e, -1, 0), 1));
    }
    assert(isClose(emblemRadius(Emblem.star, SQRT1_2, SQRT1_2), 1)); // a diagonal point
    assert(emblemRadius(Emblem.star, cos22_5, sin22_5) < 0.61); // a valley
}

version (unittest)
{
    import std.math : cos, PI, sin;
    private enum cos22_5 = cos(PI / 8), sin22_5 = sin(PI / 8);
}

// Coverage of the shape at (`x`, `y`) from its centre, `radius` px out, edges `soft` px wide.
private double coverage(Emblem e, double x, double y, double radius, double soft) pure nothrow @nogc
{
    const d = sqrt(x * x + y * y);
    if (d > radius + soft)
        return 0;
    double r = radius;
    if (d > 1e-9)
        r = radius * emblemRadius(e, x / d, y / d);
    double a = (r - d) / soft + 0.5;
    a = a < 0 ? 0 : a > 1 ? 1 : a;
    if (e == Emblem.flower)
    {
        // A ring cut from the heart.
        const ring = 0.5 - (abs(d - radius * 0.2) - radius * 0.045) / soft;
        a *= 1 - (ring < 0 ? 0 : ring > 1 ? 1 : ring);
    }
    return a;
}

/**
Draws emblem `e` into `rgba`, a `side` × `side` straight-alpha image: centred,
`radius` pixels to its tips, in `colour`, turned by `angle` radians
(clockwise on screen), over `shadow`. Every pixel is written.
*/
void paintEmblem(Emblem e, ubyte[] rgba, int side, double radius, double angle, uint colour,
    in DropShadow shadow = DropShadow.init) pure nothrow @nogc
{
    import std.math : cos, sin;
    assert(rgba.length >= cast(size_t) side * side * 4);
    const c = cos(angle), s = sin(angle), mid = side / 2.0;
    const cr = (colour >> 16) & 0xFF, cg = (colour >> 8) & 0xFF, cb = colour & 0xFF;
    const sr = (shadow.colour >> 16) & 0xFF, sg = (shadow.colour >> 8) & 0xFF, sb = shadow.colour & 0xFF;
    const reach = radius + shadow.dy + shadow.blur + 1;
    foreach (py; 0 .. side)
    {
        const wy = py + 0.5 - mid;
        foreach (px; 0 .. side)
        {
            const wx = px + 0.5 - mid;
            const at = (cast(size_t) py * side + px) * 4;
            auto o = rgba[at .. at + 4];
            if (wx * wx + wy * wy > reach * reach)
            {
                o[] = 0;
                continue;
            }
            // Into the emblem's frame: turn back by `angle`.
            const lx = wx * c + wy * s, ly = -wx * s + wy * c;
            const fg = coverage(e, lx, ly, radius, 1.0);
            const bg = shadow.alpha > 0 ? shadow.alpha * coverage(e, lx, ly - shadow.dy, radius, shadow.blur) : 0;
            const a = fg + bg * (1 - fg);
            if (a <= 0)
            {
                o[] = 0;
                continue;
            }
            o[0] = cast(ubyte) ((cr * fg + sr * bg * (1 - fg)) / a + 0.5);
            o[1] = cast(ubyte) ((cg * fg + sg * bg * (1 - fg)) / a + 0.5);
            o[2] = cast(ubyte) ((cb * fg + sb * bg * (1 - fg)) / a + 0.5);
            o[3] = cast(ubyte) (a * 255 + 0.5);
        }
    }
}

///
@("emblems.paintEmblem.fillsItsSquare")
@safe pure nothrow
unittest
{
    import wrap_geometry : isPointInPolygon, makeWrapHull, WrapHullMode;
    enum side = 160;
    auto px = new ubyte[side * side * 4];
    foreach (e; [Emblem.star, Emblem.flower])
    {
        paintEmblem(e, px, side, side / 2.0, 0, 0xd97757);
        assert(px[((side / 2) * side + side / 2 - 1) * 4 + 3] == 255);
        assert(px[3] == 0); // a corner is clear
        const hull = makeWrapHull(px, side, side, 6, WrapHullMode.mean);
        assert(hull.length > 0);
        assert(isPointInPolygon(hull, 0.5, 0.5));
        assert(!isPointInPolygon(hull, 0.02, 0.02));
    }
}

/**
An emblem's coverage at angle 0, sampled once: the shape and its blurred,
offset drop shadow, each in the emblem's own frame, `side` × `side` with
the emblem centred. Turning the emblem then turns the sample point into
these masks (`paintTurned`), with no shape evaluated per pixel.
*/
struct EmblemMasks
{
    int side;
    float[] shape, shadow;

    /// Samples `e` at `radius` px, with `shadow`'s offset and blur.
    static EmblemMasks of(Emblem e, int side, double radius, in DropShadow shadow) @trusted
    {
        import std.parallelism : parallel;
        import std.range : iota;
        EmblemMasks m;
        m.side = side;
        m.shape = new float[cast(size_t) side * side];
        m.shadow = new float[cast(size_t) side * side];
        const mid = side / 2.0;
        foreach (py; parallel(iota(side)))
            foreach (px; 0 .. side)
            {
                const x = px + 0.5 - mid, y = py + 0.5 - mid;
                const at = cast(size_t) py * side + px;
                m.shape[at] = cast(float) coverage(e, x, y, radius, 1.0);
                m.shadow[at] = shadow.alpha > 0 ? cast(float) coverage(e, x, y - shadow.dy, radius, shadow.blur) : 0;
            }
        return m;
    }
}

// Bilinear sample of a mask at (x, y) pixel-centre coordinates; 0 outside.
private float sample(scope const(float)[] mask, int side, double x, double y) pure nothrow @nogc
{
    x -= 0.5;
    y -= 0.5;
    if (x <= -1 || y <= -1 || x >= side || y >= side)
        return 0;
    const ix = cast(int) (x + 1) - 1, iy = cast(int) (y + 1) - 1; // floor
    const fx = cast(float) (x - ix), fy = cast(float) (y - iy);
    float at(int u, int v) => u < 0 || v < 0 || u >= side || v >= side ? 0 : mask[cast(size_t) v * side + u];
    const top = at(ix, iy) * (1 - fx) + at(ix + 1, iy) * fx;
    const bottom = at(ix, iy + 1) * (1 - fx) + at(ix + 1, iy + 1) * fx;
    return top * (1 - fy) + bottom * fy;
}

/**
`paintEmblem` from masks: the emblem turned by `angle`, its shadow with it,
into `rgba` (`m.side` square), rows split across the task pool. What a
spinning emblem costs a frame: two bilinear samples a pixel.
*/
void paintTurned(in EmblemMasks m, ubyte[] rgba, double angle, uint colour, in DropShadow shadow) @trusted
{
    import std.math : cos, sin;
    import std.parallelism : parallel;
    import std.range : iota;
    const side = m.side;
    assert(rgba.length >= cast(size_t) side * side * 4);
    const c = cos(angle), s = sin(angle), mid = side / 2.0;
    const cr = (colour >> 16) & 0xFF, cg = (colour >> 8) & 0xFF, cb = colour & 0xFF;
    const sr = (shadow.colour >> 16) & 0xFF, sg = (shadow.colour >> 8) & 0xFF, sb = shadow.colour & 0xFF;
    const shadowAlpha = cast(float) shadow.alpha;
    foreach (py; parallel(iota(side), 16))
    {
        const wy = py + 0.5 - mid;
        foreach (px; 0 .. side)
        {
            const wx = px + 0.5 - mid;
            const at = (cast(size_t) py * side + px) * 4;
            // Into the emblem's frame: turn back by `angle`.
            const lx = wx * c + wy * s + mid, ly = -wx * s + wy * c + mid;
            const fg = sample(m.shape, side, lx, ly);
            const bg = shadowAlpha > 0 ? shadowAlpha * sample(m.shadow, side, lx, ly) : 0f;
            const a = fg + bg * (1 - fg);
            if (a <= 0)
            {
                rgba[at .. at + 4] = 0;
                continue;
            }
            rgba[at] = cast(ubyte) ((cr * fg + sr * bg * (1 - fg)) / a + 0.5f);
            rgba[at + 1] = cast(ubyte) ((cg * fg + sg * bg * (1 - fg)) / a + 0.5f);
            rgba[at + 2] = cast(ubyte) ((cb * fg + sb * bg * (1 - fg)) / a + 0.5f);
            rgba[at + 3] = cast(ubyte) (a * 255 + 0.5f);
        }
    }
}

@("emblems.paintTurned.matchesPaintEmblem")
@system unittest
{
    import std.math : PI;
    enum side = 96;
    const sh = DropShadow(3, 6, 0x222222, 0.3);
    auto m = EmblemMasks.of(Emblem.star, side, 36, sh);
    auto direct = new ubyte[side * side * 4], turned = new ubyte[side * side * 4];
    foreach (angle; [0.0, PI / 7, PI / 2, 2.0])
    {
        paintEmblem(Emblem.star, direct, side, 36, angle, 0xd97757, sh);
        paintTurned(m, turned, angle, 0xd97757, sh);
        // Bilinear resampling blurs edges by under a pixel: alpha agrees closely.
        size_t worst;
        long total;
        foreach (i; 0 .. side * side)
        {
            const d = abs(cast(int) direct[i * 4 + 3] - turned[i * 4 + 3]);
            worst = d > worst ? d : worst;
            total += d;
        }
        assert(total / (side * side) < 3, "mean alpha error");
        assert(worst < 140, "an edge pixel at most half off");
    }
}
