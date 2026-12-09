/**
CSS gradients on the CPU, for what the canvas's quads cannot draw: a small
premultiplied-RGBA raster that radial and linear gradients composite into
(source-over, stops interpolated premultiplied, as CSS does), read out as
straight RGBA for an image the canvas stretches with linear filtering.
*/
module raster;

import std.math : abs, cos, PI, sin, sqrt;

@safe:

/// A colour stop: straight RGBA (0..1) at `at` along the gradient (0..1).
struct Stop
{
    double at = 0;
    double r = 0, g = 0, b = 0, a = 0;

    /// A stop of `0xRRGGBB` at opacity `alpha`.
    static Stop of(double at, uint hex, double alpha) pure nothrow @nogc
        => Stop(at, ((hex >> 16) & 0xFF) / 255.0, ((hex >> 8) & 0xFF) / 255.0, (hex & 0xFF) / 255.0, alpha);
}

/// A premultiplied RGBA raster, `width` × `height`.
struct Raster
{
    int width, height;
    double[] px;

    /// A clear raster.
    this(int width, int height) pure nothrow
    {
        this.width = width;
        this.height = height;
        px = new double[width * height * 4];
        px[] = 0;
    }

    /// Fills with an opaque or translucent colour (replacing).
    void fill(uint hex, double alpha = 1) pure nothrow @nogc
    {
        const s = Stop.of(0, hex, alpha);
        const double[4] c = [s.r * s.a, s.g * s.a, s.b * s.a, s.a];
        foreach (i; 0 .. width * height)
            px[i * 4 .. i * 4 + 4] = c[];
    }

    /**
    Composites an elliptical radial gradient centred at (`cx`, `cy`) with
    radii `rx`, `ry` (raster pixels): the stops run from the centre (0) to
    the ellipse (1), the last stop's colour beyond.
    */
    void radial(double cx, double cy, double rx, double ry, scope const(Stop)[] stops) pure nothrow @nogc
    {
        foreach (y; 0 .. height)
            foreach (x; 0 .. width)
            {
                const dx = (x + 0.5 - cx) / rx, dy = (y + 0.5 - cy) / ry;
                over(x, y, sample(stops, sqrt(dx * dx + dy * dy)));
            }
    }

    /**
    Composites CSS `linear-gradient(<angle>deg, …)` over the whole raster:
    `degrees` clockwise from "to top", the gradient line through the
    centre and long enough for the corners to reach 0 and 1.
    */
    void linear(double degrees, scope const(Stop)[] stops) pure nothrow @nogc
    {
        const a = degrees * PI / 180, dx = sin(a), dy = -cos(a);
        const len = abs(width * dx) + abs(height * dy);
        foreach (y; 0 .. height)
            foreach (x; 0 .. width)
            {
                const t = ((x + 0.5 - width / 2.0) * dx + (y + 0.5 - height / 2.0) * dy) / len + 0.5;
                over(x, y, sample(stops, t));
            }
    }

    /// Keeps only the disc at (`cx`, `cy`) of radius `r`, its edge antialiased.
    void clipCircle(double cx, double cy, double r) pure nothrow @nogc
    {
        foreach (y; 0 .. height)
            foreach (x; 0 .. width)
            {
                const d = sqrt((x + 0.5 - cx) ^^ 2 + (y + 0.5 - cy) ^^ 2);
                double k = r - d + 0.5;
                k = k < 0 ? 0 : k > 1 ? 1 : k;
                px[(y * width + x) * 4 .. (y * width + x) * 4 + 4] *= k;
            }
    }

    /// The raster as straight 8-bit RGBA, into `dst` (resized).
    ubyte[] toRgba(ref ubyte[] dst) const pure nothrow
    {
        dst.length = width * height * 4;
        foreach (i; 0 .. width * height)
        {
            const a = px[i * 4 + 3];
            foreach (c; 0 .. 3)
                dst[i * 4 + c] = a > 0 ? to8(px[i * 4 + c] / a) : 0;
            dst[i * 4 + 3] = to8(a);
        }
        return dst;
    }

    private void over(int x, int y, in double[4] s) pure nothrow @nogc
    {
        const at = (y * width + x) * 4;
        const k = 1 - s[3];
        foreach (c; 0 .. 4)
            px[at + c] = s[c] + px[at + c] * k;
    }
}

private ubyte to8(double v) pure nothrow @nogc => cast(ubyte) ((v < 0 ? 0 : v > 1 ? 1 : v) * 255 + 0.5);

// The premultiplied colour of `stops` at `t`.
private double[4] sample(scope const(Stop)[] stops, double t) pure nothrow @nogc
{
    static double[4] pm(in Stop s) => [s.r * s.a, s.g * s.a, s.b * s.a, s.a];
    if (stops.length == 0)
        return [0, 0, 0, 0];
    if (t <= stops[0].at)
        return pm(stops[0]);
    foreach (i; 1 .. stops.length)
        if (t <= stops[i].at)
        {
            const a = pm(stops[i - 1]), b = pm(stops[i]);
            const span = stops[i].at - stops[i - 1].at;
            const u = span > 0 ? (t - stops[i - 1].at) / span : 1;
            return [a[0] + (b[0] - a[0]) * u, a[1] + (b[1] - a[1]) * u, a[2] + (b[2] - a[2]) * u,
                a[3] + (b[3] - a[3]) * u];
        }
    return pm(stops[$ - 1]);
}

///
@("raster.radial.fadesToTransparent")
@safe pure nothrow
unittest
{
    auto r = Raster(21, 21);
    foreach (v; r.px)
        assert(v == 0); // a new raster is clear
    const Stop[2] stops = [Stop.of(0, 0xff0000, 0.5), Stop.of(1, 0x000000, 0)];
    r.radial(10.5, 10.5, 10, 10, stops[]);
    ubyte[] rgba;
    r.toRgba(rgba);
    const centre = (10 * 21 + 10) * 4;
    assert(rgba[centre] == 255 && rgba[centre + 3] == 128); // straight red at half opacity
    assert(rgba[3] == 0); // a corner is past the ellipse
    // Halfway out: a quarter opacity, still red (premultiplied interpolation).
    const half = (10 * 21 + 15) * 4;
    assert(rgba[half] == 255 && rgba[half + 3] == 64);
}

@("raster.linear.135deg")
@safe pure nothrow
unittest
{
    auto r = Raster(10, 10);
    const Stop[2] stops = [Stop.of(0, 0xffffff, 0), Stop.of(1, 0xffffff, 1)];
    r.linear(135, stops[]);
    ubyte[] rgba;
    r.toRgba(rgba);
    // Toward the bottom right: the top-left corner nearly clear, the bottom right nearly opaque.
    assert(rgba[3] < 20 && rgba[(99) * 4 + 3] > 235);
    // Along the other diagonal it is half way.
    assert(abs(rgba[(9 * 10) * 4 + 3] - 128) <= 2);
}

@("raster.clipCircle.and.fill")
@safe pure nothrow
unittest
{
    auto r = Raster(10, 10);
    r.fill(0x00ff00);
    r.clipCircle(5, 5, 5);
    ubyte[] rgba;
    r.toRgba(rgba);
    assert(rgba[3] == 0 && rgba[(5 * 10 + 5) * 4 + 3] == 255 && rgba[(5 * 10 + 5) * 4 + 1] == 255);
}
