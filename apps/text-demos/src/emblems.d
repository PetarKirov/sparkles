/**
The Dynamic Layout page's two emblems, drawn in RGBA on the CPU: a rounded
eight-point star and a twelve-petal flower with a ring cut out of its
heart. Both are polar curves `r(θ)` whose extremes fall on the axes, so a
shape's opaque bounds are its raster's square: the wrap hull, normalized to
those bounds, lands on the drawn shape.

An emblem is painted once per size, unturned, over its drop shadow; the
page turns that raster on the GPU as it draws it. The shadow turns with the
shape, as CSS applies an element's `filter: drop-shadow` in the element's
own frame, before its `transform`.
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
`radius` pixels to its tips, in `colour`, unturned, over `shadow`. Every
pixel is written.
*/
void paintEmblem(Emblem e, ubyte[] rgba, int side, double radius, uint colour,
    in DropShadow shadow = DropShadow.init) pure nothrow @nogc
{
    assert(rgba.length >= cast(size_t) side * side * 4);
    foreach (py; 0 .. side)
        paintRow(e, rgba, side, py, radius, colour, shadow);
}

/// `paintEmblem`, its rows split across the task pool: an emblem the size
/// of a window, painted when its size changes.
void paintEmblemParallel(Emblem e, ubyte[] rgba, int side, double radius, uint colour,
    in DropShadow shadow = DropShadow.init) @safe
{
    import std.parallelism : parallel;
    import std.range : iota;
    assert(rgba.length >= cast(size_t) side * side * 4);
    // Each row is compiler-checked; only handing the rows to the task pool,
    // whose `opApply` is `@system`, is trusted.
    scope void delegate(int) @safe pure nothrow @nogc row = (int py) {
        paintRow(e, rgba, side, py, radius, colour, shadow);
    };
    () @trusted {
        foreach (py; parallel(iota(side), 16))
            row(py);
    }();
}

// Row `py` of `paintEmblem`.
private void paintRow(Emblem e, ubyte[] rgba, int side, int py, double radius, uint colour,
    in DropShadow shadow) pure nothrow @nogc
{
    const mid = side / 2.0;
    const cr = (colour >> 16) & 0xFF, cg = (colour >> 8) & 0xFF, cb = colour & 0xFF;
    const sr = (shadow.colour >> 16) & 0xFF, sg = (shadow.colour >> 8) & 0xFF, sb = shadow.colour & 0xFF;
    const reach = radius + shadow.dy + shadow.blur + 1;
    const y = py + 0.5 - mid;
    foreach (px; 0 .. side)
    {
        const x = px + 0.5 - mid;
        const at = (cast(size_t) py * side + px) * 4;
        auto o = rgba[at .. at + 4];
        if (x * x + y * y > reach * reach)
        {
            o[] = 0;
            continue;
        }
        const fg = coverage(e, x, y, radius, 1.0);
        const bg = shadow.alpha > 0 ? shadow.alpha * coverage(e, x, y - shadow.dy, radius, shadow.blur) : 0;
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
        paintEmblem(e, px, side, side / 2.0, 0xd97757);
        assert(px[((side / 2) * side + side / 2 - 1) * 4 + 3] == 255);
        assert(px[3] == 0); // a corner is clear
        const hull = makeWrapHull(px, side, side, 6, WrapHullMode.mean);
        assert(hull.length > 0);
        assert(isPointInPolygon(hull, 0.5, 0.5));
        assert(!isPointInPolygon(hull, 0.02, 0.02));
    }
}

@("emblems.paintEmblemParallel.matchesPaintEmblem")
@safe unittest
{
    enum side = 96;
    const shadow = DropShadow(3, 6, 0x222222, 0.3);
    auto serial = new ubyte[side * side * 4], parallel = new ubyte[side * side * 4];
    paintEmblem(Emblem.flower, serial, side, 36, 0xd97757, shadow);
    paintEmblemParallel(Emblem.flower, parallel, side, 36, 0xd97757, shadow);
    assert(serial == parallel);
}

@("emblems.paintEmblemParallel.trustsOnlyTheHandoff")
@safe pure nothrow @nogc unittest
{
    import std.traits : FunctionAttribute, functionAttributes;
    // The painter is checked as `@safe`; trust covers only the task pool.
    enum attrs = functionAttributes!paintEmblemParallel;
    static assert(attrs & FunctionAttribute.safe);
    static assert(!(attrs & FunctionAttribute.trusted));
}
