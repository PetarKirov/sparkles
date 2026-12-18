/// Pixel comparison of two RGBA images, for the reference checks.
module pixels;

import std.algorithm : max;
import std.file : read;
import std.format : format;

import sparkles.image.png : decodePngAlloc;

/// An RGBA image.
struct Rgba
{
    uint width, height;
    const(ubyte)[] pixels;
}

/// The PNG at `path`.
Rgba loadPng(string path)
{
    auto d = decodePngAlloc(cast(const(ubyte)[]) read(path));
    if (d.hasError)
        throw new Exception("cannot decode " ~ path);
    return Rgba(d.value.width, d.value.height, d.value.rgba);
}

/// How two images differ.
struct Diff
{
    bool sameSize;
    size_t pixels, exact;  /// pixels compared, and those equal in every channel
    uint maxDelta;         /// the largest channel difference
    size_t over1, over8;   /// pixels with a channel off by more than 1, more than 8
    uint firstX, firstY;   /// the first differing pixel

    double exactPercent() const => pixels ? 100.0 * exact / pixels : 0;

    string toString() const
        => !sameSize ? "different sizes"
            : format("%.4f%% exact, max Δ %s, %s px Δ>1, %s px Δ>8%s", exactPercent, maxDelta, over1, over8,
                exact == pixels ? "" : format(" (first at %s,%s)", firstX, firstY));
}

/// `a` against `b`, RGB and alpha.
Diff compare(in Rgba a, in Rgba b)
{
    Diff d;
    d.sameSize = a.width == b.width && a.height == b.height;
    if (!d.sameSize)
        return d;
    d.pixels = size_t(a.width) * a.height;
    bool first = true;
    foreach (i; 0 .. d.pixels)
    {
        uint m;
        foreach (c; 0 .. 4)
        {
            const x = a.pixels[i * 4 + c], y = b.pixels[i * 4 + c];
            m = max(m, x > y ? x - y : y - x);
        }
        if (m == 0)
            ++d.exact;
        else if (first)
        {
            first = false;
            d.firstX = cast(uint)(i % a.width);
            d.firstY = cast(uint)(i / a.width);
        }
        if (m > 1) ++d.over1;
        if (m > 8) ++d.over8;
        d.maxDelta = max(d.maxDelta, m);
    }
    return d;
}

/// A difference image: black where equal, the channel delta ×8 elsewhere, opaque.
ubyte[] diffImage(in Rgba a, in Rgba b)
{
    auto o = new ubyte[a.pixels.length];
    foreach (i; 0 .. a.pixels.length / 4)
    {
        foreach (c; 0 .. 3)
        {
            const x = a.pixels[i * 4 + c], y = b.pixels[i * 4 + c];
            const v = (x > y ? x - y : y - x) * 8;
            o[i * 4 + c] = cast(ubyte)(v > 255 ? 255 : v);
        }
        o[i * 4 + 3] = 255;
    }
    return o;
}
