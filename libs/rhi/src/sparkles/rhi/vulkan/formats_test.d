/**
The formats every device has, each used for what it must do, in every pair, and
the conversions into them
($(LINK2 ../../../../../docs/specs/rhi/SPEC.md, specification), RHG9 to RHG12;
$(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracle 32).
*/
module sparkles.rhi.vulkan.formats_test;

version (unittest):

import std.algorithm.comparison : clamp, max, min;
import std.algorithm.searching : canFind;
import std.conv : text;
import std.math : abs, ceil, floor, frexp, isFinite;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.kit_test : Kit, whole;
import sparkles.rhi.vulkan.scenes_test : combined, everything, scenePso, settle;
import sparkles.rhi.vulkan.shaders_test : binary, SceneRoot, SceneVertex;
import sparkles.rhi.vulkan.slots_test : Slots;
import sparkles.rhi.vulkan.shaders_test : SlotUse;

private:

// ---------------------------------------------------------------------------
// The model of a texel

/// A format's channels, as RHG12 sorts them.
enum Class
{
    normalized,
    srgb,
    half,
    packed, /// floats of 11, 11 and 10 bits, without a sign
    single,
    whole,
    depth,
}

struct Shape
{
    Format format;
    Class class_;
    uint channels;
    bool bgra;
}

/// Every colour row of RHG9.
static immutable Shape[] colors = [
    Shape(Format.r8Unorm, Class.normalized, 1), Shape(Format.rgba8Srgb, Class.srgb, 4),
    Shape(Format.bgra8Unorm, Class.normalized, 4, true), Shape(Format.bgra8Srgb, Class.srgb, 4, true),
    Shape(Format.rgba8Unorm, Class.normalized, 4), Shape(Format.rgba16Float, Class.half, 4),
    Shape(Format.rgba32Float, Class.single, 4),
];
enum Shape wholeNumbers = Shape(Format.r32Uint, Class.whole, 1), deep = Shape(Format.d16Unorm, Class.depth, 1);

uint bytesOf(Shape s) => getTextureFormatInfo(s.format).bytesPerBlock;

/// The place of `v` among the values of channel `i`, where neighbours are one
/// apart; a value between two of them has a place between theirs.
double place(Shape s, size_t i, double v)
{
    static double floating(double v, int bias, int bits)
    {
        if (v < 0)
            return -floating(-v, bias, bits);
        const least = 2.0 ^^ (1 - bias);
        if (v < least)
            return v / least * 2.0 ^^ bits;
        int e; // found exactly, and nothing below it is lost
        const m = frexp(v, e);
        return (e - 1 + bias) * 2.0 ^^ bits + (2 * m - 1) * 2.0 ^^ bits;
    }

    final switch (s.class_)
    {
    case Class.srgb:
        if (i < 3)
        {
            const c = clamp(v, 0.0, 1.0);
            return c == 1 ? 255 : 255 * (c <= 0.0031308 ? 12.92 * c : 1.055 * c ^^ (1 / 2.4) - 0.055);
        }
        goto case;
    case Class.normalized: return 255 * clamp(v, 0.0, 1.0);
    case Class.half: return floating(v, 15, 10);
    case Class.packed: return floating(v, 15, i == 2 ? 5 : 6);
    case Class.single: return floating(v, 127, 23);
    case Class.whole: return v;
    case Class.depth: return 65_535 * clamp(v, 0.0, 1.0);
    }
}

/// ditto: of what a texel holds, in the order red, green, blue, alpha
double[4] places(Shape s, const(ubyte)[] texel)
{
    double[4] found = 0;
    foreach (i; 0 .. s.channels)
    {
        const at = s.bgra && i < 3 ? 2 - i : i;
        final switch (s.class_)
        {
        case Class.normalized, Class.srgb: found[i] = texel[at]; break;
        case Class.half:
            const bits = (cast(const(ushort)[]) texel)[at];
            found[i] = bits & 0x8000 ? -double(bits & 0x7fff) : bits;
            break;
        case Class.packed: found[i] = (cast(const(uint)[]) texel)[0] >> 11 * i & (i == 2 ? 1023 : 2047); break;
        case Class.single:
            const bits = (cast(const(uint)[]) texel)[at];
            found[i] = bits & 0x8000_0000 ? -double(bits & 0x7fff_ffff) : bits;
            break;
        case Class.whole: found[i] = (cast(const(uint)[]) texel)[at]; break;
        case Class.depth: found[i] = (cast(const(ushort)[]) texel)[at]; break;
        }
    }
    return found;
}

/// A texel of zeros and ones, which every format holds exactly.
ubyte[] encoded(Shape s, float[4] color)
{
    double[4] at = 0;
    foreach (i; 0 .. s.channels)
        at[i] = place(s, i, color[i]);
    return texelOf(s, at);
}

/// ditto: of the values at these places
ubyte[] texelOf(Shape s, double[4] places)
{
    auto texel = new ubyte[bytesOf(s)];
    foreach (i; 0 .. s.channels)
    {
        const at = s.bgra && i < 3 ? 2 - i : i;
        const code = cast(uint)(places[i] + 0.5);
        final switch (s.class_)
        {
        case Class.normalized, Class.srgb: texel[at] = cast(ubyte) code; break;
        case Class.half, Class.depth: (cast(ushort[]) texel)[at] = cast(ushort) code; break;
        case Class.packed: (cast(uint[]) texel)[0] |= code << 11 * i; break;
        case Class.single, Class.whole: (cast(uint[]) texel)[at] = code; break;
        }
    }
    return texel;
}

/// The same, as a shader reads it: a missing channel is zero, and alpha one.
float[4] filled(Shape s, float[4] color)
{
    foreach (i; s.channels .. 4)
        color[i] = i == 3;
    return color;
}

/// A half's value.
double halfOf(ushort bits)
{
    const e = bits >> 10 & 31, m = bits & 1023;
    const value = e == 0 ? m * 2.0 ^^ -24 : (1 + m / 1024.0) * 2.0 ^^ (e - 15);
    return bits & 0x8000 ? -value : value;
}

/// The value at a place among those of channel `i`: what $(LREF place) inverts.
double valueAt(Shape s, size_t i, double at)
{
    static double floating(double at, int bias, int bits)
    {
        if (at < 0)
            return -floating(-at, bias, bits);
        const e = floor(at / 2.0 ^^ bits);
        return e == 0 ? at * 2.0 ^^ (1 - bias - bits) : (at / 2.0 ^^ bits - e + 1) * 2.0 ^^ (e - bias);
    }

    final switch (s.class_)
    {
    case Class.srgb:
        if (i < 3)
        {
            const c = at / 255;
            return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ^^ 2.4;
        }
        goto case;
    case Class.normalized: return at / 255;
    case Class.half: return floating(at, 15, 10);
    case Class.packed: return floating(at, 15, i == 2 ? 5 : 6);
    case Class.single: return floating(at, 127, 23);
    case Class.whole: return at;
    case Class.depth: return at / 65_535;
    }
}

/// Where a blend's component must lie, in the units of $(LREF oneOf).
struct Interval
{
    double low;
    double high;
    double one = 1;
    bool unspecified; /// so that it may lie anywhere

    bool has(double v) const => unspecified || low <= v && v <= high;
}

/// What one is among the values that channel `i` is computed in: an 8-bit code
/// stands for itself, so that the sum, the product and the complement of codes
/// are exact; any other value is itself.
double oneOf(Shape s, size_t i) => s.class_ == Class.normalized || s.class_ == Class.srgb && i == 3 ? 255 : 1;

/// ditto: the value at a place
double standing(Shape s, size_t i, double at) => oneOf(s, i) == 255 ? at : valueAt(s, i, at);

/// The largest value of channel `i` in a float, past which nothing is specified.
double largestOf(Shape s, size_t i)
{
    switch (s.class_)
    {
    case Class.half: return 65_504;
    case Class.packed: return i == 2 ? 64_512 : 65_024;
    case Class.single: return float.max;
    default: return double.infinity;
    }
}

/// The same, each end rounded away to a value of the format unless it is one.
/// Nothing else counts as one: a tolerance would hide a small input.
Interval outwards(Shape s, size_t i, double low, double high)
{
    double end(double v, bool up)
    {
        if (oneOf(s, i) == 255)
            return up ? ceil(v) : floor(v);
        const at = place(s, i, v);
        if (s.class_ != Class.srgb)
            return valueAt(s, i, up ? ceil(at) : floor(at));
        // A product that is a stored value misses it by its last bits at most:
        // `place` and `valueAt` are rounded, and that is no input's size.
        const near = valueAt(s, i, clamp(floor(at + 0.5), 0, 255));
        if (abs(near - v) <= 1e-12 * near)
            return near;
        // The place is a guess; the decoded values themselves decide.
        auto code = clamp(floor(at), 0, 255);
        while (code > 0 && valueAt(s, i, code) > v)
            --code;
        while (code < 255 && valueAt(s, i, code + 1) <= v)
            ++code;
        return valueAt(s, i, code + (up && valueAt(s, i, code) < v));
    }

    return Interval(end(low, false), end(high, true), oneOf(s, i));
}

/// Where the blend of channel `i` of `source` over `destination`, in the units
/// of $(LREF oneOf), must lie: each step computed at the format's precision and
/// rounded to either side (RHG12).
Interval blended(Shape s, BlendComponent b, size_t i, float[4] source, double[4] destination, float[4] constants)
{
    const fixed = s.class_ <= Class.srgb;
    bool unspecified;
    // An alpha that weighs a colour is rounded as the colour, but on sRGB.
    size_t among(size_t channel) => s.class_ == Class.srgb ? channel : i;

    Interval rounded(size_t channel, double low, double high)
    {
        const l = among(channel), one = oneOf(s, l);
        if (fixed)
            low = clamp(low, 0.0, one), high = clamp(high, 0.0, one);
        if (!(low >= -largestOf(s, l) && high <= largestOf(s, l)))
        {
            unspecified = true;
            return Interval(0, 0, one);
        }
        return outwards(s, l, low, high);
    }

    // An input counts only where the blend uses it.
    Interval given(size_t channel, float v)
    {
        unspecified |= !isFinite(v);
        const at = v * oneOf(s, among(channel));
        return rounded(channel, at, at);
    }

    Interval held(size_t channel)
    {
        const one = oneOf(s, among(channel)), v = channel < s.channels ? destination[channel] : one;
        unspecified |= !isFinite(v);
        return Interval(v, v, one);
    }

    Interval less(size_t channel, Interval x) => rounded(channel, x.one - x.high, x.one - x.low);

    const S = given(i, source[i]), D = held(i);
    Interval factor(BlendFactor f)
    {
        with (BlendFactor) final switch (f)
        {
        case zero: return Interval(0, 0);
        case one: return Interval(1, 1);
        case sourceColor: return S;
        case oneMinusSourceColor: return less(i, S);
        case destinationColor: return D;
        case oneMinusDestinationColor: return less(i, D);
        case sourceAlpha: return given(3, source[3]);
        case oneMinusSourceAlpha: return less(3, given(3, source[3]));
        case destinationAlpha: return held(3);
        case oneMinusDestinationAlpha: return less(3, held(3));
        case sourceAlphaSaturate:
            if (i == 3)
                return Interval(1, 1);
            const alpha = given(3, source[3]), rest = less(3, held(3));
            return Interval(min(alpha.low, rest.low), min(alpha.high, rest.high), rest.one);
        case constantColor: return given(i, constants[i]);
        case oneMinusConstantColor: return less(i, given(i, constants[i]));
        case constantAlpha: return given(3, constants[3]);
        case oneMinusConstantAlpha: return less(3, given(3, constants[3]));
        }
    }

    Interval times(Interval x, Interval y)
    {
        const double[4] ends = [x.low * y.low / y.one, x.low * y.high / y.one, x.high * y.low / y.one,
            x.high * y.high / y.one];
        return rounded(i, min(ends[0], ends[1], ends[2], ends[3]), max(ends[0], ends[1], ends[2], ends[3]));
    }

    Interval result;
    if (b.operation == BlendOp.minimum)
        result = Interval(min(S.low, D.low), min(S.high, D.high), S.one);
    else if (b.operation == BlendOp.maximum)
        result = Interval(max(S.low, D.low), max(S.high, D.high), S.one);
    else
    {
        const x = times(S, factor(b.source)), y = times(D, factor(b.destination));
        result = b.operation == BlendOp.add ? rounded(i, x.low + y.low, x.high + y.high)
            : b.operation == BlendOp.subtract ? rounded(i, x.low - y.high, x.high - y.low)
            : rounded(i, y.low - x.high, y.high - x.low);
    }
    if (s.class_ == Class.packed) // which holds nothing below zero
        result = Interval(max(result.low, 0), max(result.high, 0));
    result.unspecified = unspecified;
    return result;
}

/// A blend's inputs, one row of oracle 32: a colour and its alpha each; the
/// destination in 8-bit codes, or in units of 1/256 for a float.
struct BlendRow
{
    float source;
    float sourceAlpha;
    uint destination;
    uint destinationAlpha;
    float constant;
    float constantAlpha;
}

/// ditto: with which any two factors, and any two operations, differ somewhere
static immutable BlendRow[4] blendRows = [
    BlendRow(0.25, 0.5, 192, 32, 0.875, 0.375), BlendRow(0.875, 0.25, 96, 224, 0.625, 0.125),
    BlendRow(0.5, 0.875, 224, 128, 0.25, 0.75), BlendRow(0.625, 0.125, 160, 192, 0.125, 0.875),
];

/// The place of a destination's number in a row, and the value there.
double placeOf(Shape s, size_t i, uint code) => s.class_ <= Class.srgb ? code : place(s, i, code / 256.0);
/// ditto
double heldBy(Shape s, size_t i, uint code) => standing(s, i, placeOf(s, i, code));

enum red = Shape(Format.r8Srgb, Class.srgb, 1), half = Shape(Format.rgba16Float, Class.half, 4), linear = Shape(Format.rgba8Unorm, Class.normalized, 4),
    srgb = Shape(Format.rgba8Srgb, Class.srgb, 4), packed = Shape(Format.rg11b10Float, Class.packed, 3);

/// The model is RHG12's: an interval that any order of rounding stays in, and
/// that no other factor or operation shares on all four rows.
@("rhi.vulkan.profile.blendInterval")
@system unittest
{
    import std.random : Mt19937, uniform, uniform01;

    alias F = BlendFactor;
    alias Op = BlendOp;
    enum over = BlendComponent(F.sourceAlpha, F.oneMinusSourceAlpha), stored = BlendComponent(F.one, F.zero),
        added = BlendComponent(F.one, F.one);
    static immutable float[4] none = 0;

    // A sum just below a power of two, which rounding to nearest at every step
    // carries past it.
    const tight = blended(half, BlendComponent(F.one, F.oneMinusSourceAlpha), 0,
        [1025 * 2.0f ^^ -22, 0, 0, 2021 / 4096f], [2020 / 2048.0, 0, 0, 0], none);
    assert(tight.has(0.50048828125) && tight.high < 0.502, text(tight));
    // What RADV makes of these is 5.10e-4.
    assert(blended(half, over, 0, [2.2e-5f, 0, 0, 0.999997f], [1, 0, 0, 0], none).has(5.10e-4));
    foreach (s; [half, linear, srgb, packed])
    {
        const one = oneOf(s, 0);
        const float largest = s.class_ == Class.half ? 65_504 : s.class_ == Class.packed ? 65_024 : 1;
        assert(blended(s, stored, 0, [largest, 0, 0, 1], [0, 0, 0, 0], none) == Interval(largest * one, largest * one, one));
        // Straight and premultiplied, over black; a product forgotten, or one made twice.
        const straight = blended(s, over, 0, [0.5, 0, 0, 0.5], [0, 0, 0, 0], none);
        const ready = blended(s, BlendComponent(F.one, F.oneMinusSourceAlpha), 0, [0.25, 0, 0, 0.5], [0, 0, 0, 0], none);
        foreach (at; [straight, ready])
            assert(at.has(0.25 * one) && !at.has(0.5 * one) && !at.has(0.125 * one), text(at));

        // A small input is not taken for none.
        const least = blended(s, stored, 0, [1e-30f, 0, 0, 1], [0, 0, 0, 0], none);
        assert(least.low == 0 && least.high == standing(s, 0, 1), text(s.format, least));

        // What a blend uses must be finite, by zero too; what it does not use need not be.
        static immutable float[4] bad = [float.nan, 0, 0, float.nan];
        foreach (f; [F.constantAlpha, F.oneMinusConstantAlpha, F.constantColor, F.oneMinusConstantColor])
            foreach (c; [BlendComponent(f, F.zero), BlendComponent(F.zero, f)])
                assert(blended(s, c, 0, [1, 1, 1, 1], [0, 0, 0, one], bad).unspecified);
        foreach (c; [stored, BlendComponent(F.one, F.one, Op.maximum), BlendComponent(F.constantAlpha, F.constantColor, Op.maximum)])
            assert(blended(s, c, 0, [1, 1, 1, 1], [0, 0, 0, one], bad) == Interval(one, one, one));
        foreach (not; [float.nan, float.infinity, -float.infinity])
            foreach (c; [BlendComponent(F.zero, F.one), stored, BlendComponent(F.one, F.one, Op.minimum)])
                assert(blended(s, c, 0, [not, 0, 0, 1], [0, 0, 0, one], none).unspecified);
        assert(blended(s, BlendComponent(F.sourceAlphaSaturate, F.zero), 0, [1, 0, 0, float.nan], [0, 0, 0, one], none)
            .unspecified);
        assert(!blended(s, stored, 0, [1, 0, 0, float.nan], [0, 0, 0, one], none).unspecified);
    }
    const white = blended(srgb, over, 0, [1, 1, 1, 0.5], [0, 0, 0, 0], none);
    assert(white.has(valueAt(srgb, 0, 187)) && white.has(valueAt(srgb, 0, 188)) && !white.has(valueAt(srgb, 0, 128)));
    // One minus a code is a code: in floats it is a little less than this one.
    foreach (s; [linear, srgb])
        foreach (uint code; 0 .. 256)
            assert(blended(s, BlendComponent(F.oneMinusDestinationAlpha, F.zero), 3, [0, 0, 0, 1], [0, 0, 0, code], none)
                == Interval(255 - code, 255 - code, 255));
    // An alpha is rounded to 256 values also where the format keeps none.
    foreach (b; [BlendComponent(F.sourceAlpha, F.zero), BlendComponent(F.constantAlpha, F.zero)])
        assert(blended(red, b, 0, [1, 0, 0, 0x1p-10], [0, 0, 0, 0], [0, 0, 0, 0x1p-10])
            == Interval(0, valueAt(red, 0, 13)));
    // A decoded one times one is itself, whichever way the product is made.
    foreach (s; [srgb, red])
        foreach (uint code; 0 .. 256)
            foreach (factor; [F.sourceAlpha, F.sourceColor, F.one])
            {
                const v = valueAt(s, 0, code);
                assert(blended(s, BlendComponent(F.zero, factor), 0, [1, 1, 1, 1], [v, 0, 0, 0], none) == Interval(v, v, 1),
                    text(s.format, code));
            }
    // And a decoded one is itself, as what the destination keeps.
    foreach (uint code; 0 .. 256)
        assert(blended(srgb, BlendComponent(F.zero, F.one), 0, none, [valueAt(srgb, 0, code), 0, 0, 0], none)
            == Interval(valueAt(srgb, 0, code), valueAt(srgb, 0, code)));

    // Past the largest on the way, the whole is unspecified, whatever is left.
    assert(blended(half, BlendComponent(F.sourceAlpha, F.sourceAlpha, Op.subtract), 0, [40_000, 0, 0, 2], [40_000, 0, 0, 0],
        none).unspecified);
    assert(blended(half, stored, 0, [65_505, 0, 0, 0], [0, 0, 0, 0], none).unspecified);
    assert(blended(packed, stored, 2, [0, 0, 64_513, 0], [0, 0, 0, 0], none).unspecified);
    // A format of unsigned floats keeps the sign until it stores the result.
    foreach (i; 0 .. 3)
    {
        static immutable double[4] below = [0.75, 0.75, 0.75, 0];
        static immutable float[4] negative = [-0.5, -0.5, -0.5, 1], second = [0.5, 0.5, 0.5, 2];
        assert(blended(packed, added, i, negative, below, none) == Interval(0.25, 0.25));
        assert(blended(packed, BlendComponent(F.oneMinusSourceAlpha, F.one), i, second, below, none) == Interval(0.25, 0.25));
        assert(blended(packed, BlendComponent(F.one, F.one, Op.minimum), i, negative, below, none) == Interval(0, 0));
        assert(blended(packed, BlendComponent(F.one, F.one, Op.maximum), i, negative, below, none) == Interval(0.75, 0.75));
        assert(blended(packed, BlendComponent(F.one, F.one, Op.subtract), i, second, below, none) == Interval(0, 0));
        // An alpha it lacks is one.
        assert(blended(packed, BlendComponent(F.destinationAlpha, F.zero), i, second, below, none) == Interval(0.5, 0.5));
    }

    // On the four rows, in some one of them each pair lies apart.
    foreach (s; [half, linear, srgb])
        foreach (i; [0, 3])
        {
            bool apart(BlendComponent a, BlendComponent b)
            {
                foreach (row; blendRows)
                {
                    const float[4] source = [row.source, 0, 0, row.sourceAlpha],
                        constants = [row.constant, 0, 0, row.constantAlpha];
                    const double[4] below = [heldBy(s, 0, row.destination), 0, 0, heldBy(s, 3, row.destinationAlpha)];
                    const x = blended(s, a, i, source, below, constants), y = blended(s, b, i, source, below, constants);
                    if (x.high < y.low || y.high < x.low)
                        return true;
                }
                return false;
            }

            uint pairs;
            foreach (a; EnumMembers!F)
                foreach (b; EnumMembers!F)
                    if (i == 0 ? a != b : alphaOf(a) != alphaOf(b))
                    {
                        assert(apart(BlendComponent(a, F.zero), BlendComponent(b, F.zero)), text(s, i, a, b));
                        assert(apart(BlendComponent(F.zero, a), BlendComponent(F.zero, b)), text(s, i, a, b));
                        pairs += 2;
                    }
            assert(i == 3 || pairs == 420);
            foreach (a; EnumMembers!BlendOp)
                foreach (b; EnumMembers!BlendOp)
                    assert(a == b || apart(BlendComponent(F.one, F.one, a), BlendComponent(F.one, F.one, b)));
        }

    // Devices: each step to either neighbour or to the nearest, or nothing
    // rounded before the conversion. Their floats are not exact, so what is a
    // hair from a value of the format is that one.
    enum Way { either, nearest, last }
    auto rng = Mt19937(239);
    foreach (s; [half, linear, srgb, packed, red])
        foreach (round; 0 .. 9_000)
        {
            const way = cast(Way)(round % 3);
            const floats = s.class_ == Class.half || s.class_ == Class.packed;
            const i = s.class_ == Class.packed ? round % 2 * 2 : 0; // whose blue has a bit less
            const last = s.class_ == Class.packed ? i : 3;
            double to(size_t i, double v, bool end = false)
            {
                v = floats ? v : clamp(v, 0.0, 1.0);
                if (way == Way.last && !end)
                    return v;
                const at = place(s, i, v), near = floor(at + 0.5);
                if (abs(at - near) < 1e-9 || way == Way.nearest)
                    return valueAt(s, i, near);
                return valueAt(s, i, floor(at) + uniform(0, 2, rng));
            }

            float pick() => [uniform01!float(rng), 1 - uniform01!float(rng) ^^ 6, uniform01!float(rng) ^^ 6]
                [round / 3 % 3];
            float signed() => floats ? pick * uniform(-2, 3, rng) : pick;
            float[4] source = 0, constants = 0;
            source[i] = signed, source[3] = signed, constants[i] = signed, constants[3] = signed;
            const atD = floor(place(s, i, pick)), atDA = s.channels < 4 ? 0 : floor(place(s, 3, pick));
            double[4] below = 0;
            below[i] = standing(s, i, atD);
            below[3] = standing(s, 3, atDA);
            const b = BlendComponent(cast(F) uniform!"[]"(0, F.max, rng), cast(F) uniform!"[]"(0, F.max, rng),
                cast(BlendOp) uniform!"[]"(0, BlendOp.max, rng));
            const S = to(i, source[i]), A = to(last, source[3]), C = to(i, constants[i]), CA = to(last, constants[3]);
            const D = valueAt(s, i, atD), DA = s.channels < 4 ? 1 : valueAt(s, 3, atDA);
            double factor(F f)
            {
                with (F) final switch (f)
                {
                case zero: return 0;
                case one: return 1;
                case sourceColor: return S;
                case oneMinusSourceColor: return to(i, 1 - S);
                case destinationColor: return D;
                case oneMinusDestinationColor: return to(i, 1 - D);
                case sourceAlpha: return A;
                case oneMinusSourceAlpha: return to(last, 1 - A);
                case destinationAlpha: return DA;
                case oneMinusDestinationAlpha: return to(last, 1 - DA);
                case sourceAlphaSaturate: return min(A, to(last, 1 - DA));
                case constantColor: return C;
                case oneMinusConstantColor: return to(i, 1 - C);
                case constantAlpha: return CA;
                case oneMinusConstantAlpha: return to(last, 1 - CA);
                }
            }

            const x = to(i, S * factor(b.source)), y = to(i, D * factor(b.destination));
            double made()
            {
                final switch (b.operation)
                {
                case BlendOp.add: return x + y;
                case BlendOp.subtract: return x - y;
                case BlendOp.reverseSubtract: return y - x;
                case BlendOp.minimum: return min(S, D);
                case BlendOp.maximum: return max(S, D);
                }
            }

            const raised = s.class_ == Class.packed ? max(made, 0) : made;
            const end = place(s, i, to(i, raised, true));
            const got = standing(s, i, floor(end + 0.5)), want = blended(s, b, i, source, below, constants);
            assert(!want.unspecified && want.has(got),
                text(s.format, " ", way, " ", b, source, below, constants, want, " ", got));
        }
}

/// The alpha's own factor that `f` is where the alpha is blended.
BlendFactor alphaOf(BlendFactor f)
{
    with (BlendFactor) switch (f)
    {
    case sourceColor: return sourceAlpha;
    case oneMinusSourceColor: return oneMinusSourceAlpha;
    case destinationColor: return destinationAlpha;
    case oneMinusDestinationColor: return oneMinusDestinationAlpha;
    case constantColor: return constantAlpha;
    case oneMinusConstantColor: return oneMinusConstantAlpha;
    case sourceAlphaSaturate: return one;
    default: return f;
    }
}

/// Checks what a blend left in each channel (RHG12).
void checkBlend(Shape s, BlendState b, const(ubyte)[] texel, float[4] source, double[4] destination,
    float[4] constants, lazy string at)
{
    foreach (i, code; places(s, texel)[0 .. s.channels])
    {
        const component = i == 3 ? b.alpha : b.color;
        const want = blended(s, component, i, source, destination, constants);
        // The ends come of the same function, so an equal code is an equal value.
        const got = standing(s, i, code);
        assert(want.has(got), text(at, ": channel ", i, " of ", s.format, " holds ", got, " for ",
            want, ", by ", component, " of ", source, " over ", destination));
    }
}

/// Checks a texel against the value it was converted from: one of the two
/// nearest (RHG12).
void checkTexel(Shape s, const(ubyte)[] texel, float[4] value, lazy string at)
{
    const got = places(s, texel);
    foreach (i; 0 .. s.channels)
    {
        const ideal = place(s, i, value[i]);
        // A value the format holds is that one and no other.
        const exact = s.class_ == Class.single || ideal == floor(ideal)
            && (s.class_ == Class.half || ideal == 0 || ideal == 255);
        assert(exact ? got[i] == floor(ideal + 0.5) : abs(got[i] - ideal) < 1.001,
            text(at, ": channel ", i, " of ", s.format, " holds ", got[i], " for ", value[i], ", at ", ideal));
    }
}

// ---------------------------------------------------------------------------
// The uses

enum moved = TextureUsage.transferSource | TextureUsage.transferDestination;

/// Every cell that RHG9 marks is reported, and does what it says: sampled,
/// filtered, drawn to, blended, stored to and read back.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.formats." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto slots = Slots.make(k);
        const caps = k.f.caps;
        enum color = FormatUse.sampled | FormatUse.colorTarget | FormatUse.copied | FormatUse.blitted;
        enum smooth = color | FormatUse.filtered | FormatUse.blended;
        static immutable float[4] one = [1, 0, 1, 1], zero = [0, 0, 0, 0];
        assert(writeSampler(slots.samplers, 0) == GpuError.none);

        void has(Format format, int uses)
        {
            assert((caps.formatUses(format) & uses) == uses, text(format));
        }

        has(Format.r32Uint, color | FormatUse.storage);
        has(Format.rgba32Float, color | FormatUse.storage);
        has(Format.rgba16Float, smooth | FormatUse.storage);
        has(Format.rgba8Unorm, smooth | FormatUse.storage);
        foreach (format; [Format.r8Unorm, Format.rgba8Srgb, Format.bgra8Unorm, Format.bgra8Srgb])
            has(format, smooth);
        has(Format.d16Unorm, FormatUse.sampled | FormatUse.depthTarget | FormatUse.copied);
        has(combined(k), FormatUse.depthTarget | FormatUse.stencilTarget);

        foreach (s; colors)
        {
            const uses = caps.formatUses(s.format);
            const stores = (uses & FormatUse.storage) != 0;
            TextureDesc desc = { extent: Uint32x3(2, 1, 1), format: s.format, usage: moved | TextureUsage.sampled };
            if (stores)
                desc.usage |= TextureUsage.storage;
            auto t = k.texture(desc);
            k.fill(t, whole(2, 1), encoded(s, one) ~ encoded(s, zero));
            assert(writeTextureDescriptor(slots.textures, 0, t) == GpuError.none);
            assert(slots.use(SlotUse.load) == filled(s, one), text(s.format));
            if (uses & FormatUse.filtered)
                foreach (i, value; slots.use(SlotUse.sample))
                    assert(abs(value - (filled(s, one)[i] + filled(s, zero)[i]) / 2) < 1.0 / 250, text(s.format, value));
            if (stores)
            {
                TextureDescriptorDesc storage = { kind: TextureDescriptorKind.storage };
                assert(writeTextureDescriptor(slots.textures, 1, t, storage) == GpuError.none);
                assert(slots.use(SlotUse.loadStorage, 1) == filled(s, one), text(s.format));
                static immutable float[4] other = [0, 1, 1, 0];
                cast(void) slots.use(SlotUse.store, 1, other);
                assert(k.read!ubyte(t, whole(1, 1), bytesOf(s)) == encoded(s, other), text(s.format));
            }
        }

        // Unsigned integers, with no colour between.
        TextureDesc desc = { extent: Uint32x3(1, 1, 1), format: Format.r32Uint,
            usage: moved | TextureUsage.sampled | TextureUsage.storage };
        auto t = k.texture(desc);
        k.fill(t, whole(1, 1), [0xfedc_ba98u]);
        TextureDescriptorDesc storage = { kind: TextureDescriptorKind.storage };
        bool ok = writeTextureDescriptor(slots.textures, 2, t) == GpuError.none
            && writeTextureDescriptor(slots.textures, 3, t, storage) == GpuError.none;
        assert(ok);
        const loaded = slots.use(SlotUse.loadWhole, 2);
        assert((cast(const(uint)[]) loaded[])[0] == 0xfedc_ba98);
        const uint[4] bits = [0x89ab_cdef, 0, 0, 0];
        cast(void) slots.use(SlotUse.storeWhole, 3, *cast(const(float[4])*) &bits);
        assert(k.read!uint(t, whole(1, 1), 1)[0] == 0x89ab_cdef);

        // Depth, as a shader sees it.
        desc.format = Format.d16Unorm;
        desc.usage = moved | TextureUsage.sampled | TextureUsage.depthStencilAttachment;
        auto depth = k.texture(desc);
        k.fill(depth, whole(1, 1), [ushort(0x4000)]);
        assert(writeTextureDescriptor(slots.textures, 4, depth) == GpuError.none);
        assert(abs(slots.use(SlotUse.load, 4)[0] - 0x4000 / 65_535.0) < 1e-6);
    }

/// Every format of the table with every other, as a copy and as a blit under
/// each filter: what RHG10 and RHG11 pair gives the CPU's texels, and the rest
/// poisons the buffer and rejects its submission (RHC11).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.pairs." ~ __traits(identifier, gpu))
    @system unittest
    {
        import std.random : Mt19937, uniform;

        auto k = Kit.make(gpu);
        auto rng = Mt19937(32);
        const both = Shape(combined(k), Class.depth, 1);
        const shapes = colors ~ wholeNumbers ~ deep ~ both;
        Texture*[] sources, targets;
        ubyte[][] bits, values;
        float[4][16] pattern;
        foreach (ref color; pattern)
            foreach (ref c; color)
                c = uniform(0, 2, rng);
        foreach (s; shapes)
        {
            const attached = s.format == both.format;
            TextureDesc desc = { extent: Uint32x3(4, 4, 1), format: s.format,
                usage: attached ? TextureUsage.depthStencilAttachment : moved };
            sources ~= k.texture(desc);
            desc.extent = Uint32x3(8, 8, 1);
            targets ~= k.texture(desc);
            auto any = new ubyte[16 * bytesOf(s)];
            foreach (ref b; any)
                b = uniform!ubyte(rng);
            bits ~= any;
            ubyte[] exact;
            if (s.class_ == Class.whole)
                exact = any;
            else if (s.class_ != Class.depth)
                foreach (color; pattern)
                    exact ~= encoded(s, color);
            values ~= exact;
        }

        const small = whole(4, 4), large = whole(8, 8);
        void ordered(CommandBuffer* c, scope void delegate() command)
        {
            settle(c);
            command();
            settle(c);
        }

        size_t allowed;
        foreach (i, from; shapes)
        {
            // Copies keep whatever bits there are.
            if (from.format != both.format)
                k.fill(sources[i], small, bits[i]);
            foreach (j, to; shapes)
            {
                const at = text(from.format, " to ", to.format);
                if (i == j && from.format != both.format)
                {
                    k.run((c) => ordered(c, () => copyTexture(c, targets[j], small, sources[i], small)));
                    assert(k.read!ubyte(targets[j], small, bits[i].length) == bits[i], at);
                    ++allowed;
                }
                else
                    assert(k.refused((c) => copyTexture(c, targets[j], small, sources[i], small))
                        == GpuError.invalidArgument, at);
            }
            if (values[i].length)
                k.fill(sources[i], small, values[i]);
            foreach (j, to; shapes)
                foreach (filter; [Filter.nearest, Filter.linear])
                {
                    const at = text(from.format, " to ", to.format, " ", filter);
                    const color = from.class_ < Class.whole && to.class_ < Class.whole;
                    const pairs = color && (filter == Filter.nearest
                        || (k.f.caps.formatUses(from.format) & FormatUse.filtered))
                        || from.class_ == Class.whole && to.class_ == Class.whole && filter == Filter.nearest;
                    // Nearest doubles, a quarter of a texel from any boundary;
                    // linear reads each texel's centre.
                    const size = filter == Filter.nearest ? 8 : 4;
                    const region = filter == Filter.nearest ? large : small;
                    if (!pairs)
                    {
                        assert(k.refused((c) => blitTexture(c, targets[j], region, sources[i], small, filter))
                            == GpuError.invalidArgument, at);
                        continue;
                    }
                    ++allowed;
                    k.run((c) => ordered(c, () => blitTexture(c, targets[j], region, sources[i], small, filter)));
                    const bytes = bytesOf(to);
                    const got = k.read!ubyte(targets[j], region, size * size * bytes);
                    foreach (n; 0 .. size * size)
                    {
                        const source = n / size * 4 / size * 4 + n % size * 4 / size;
                        const expected = to.class_ == Class.whole ? values[i][source * bytes .. (source + 1) * bytes]
                            : encoded(to, filled(from, pattern[source]));
                        assert(got[n * bytes .. (n + 1) * bytes] == expected, text(at, " texel ", n));
                    }
                }
        }
        assert(allowed >= 9 + 7 * 7 + 1 + 6 * 7, "as many as the tables say at least");
    }

// ---------------------------------------------------------------------------
// Blending

/// Every factor on either side and every operation, over oracle 32's four rows
/// and its single cases, and each factor with another, blended into a
/// normalized, an sRGB and a 16-bit float target, and into one of unsigned
/// floats and one of sRGB without an alpha where the device can (RHG12).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.blendFactors." ~ __traits(identifier, gpu))
    @system unittest
    {
        alias F = BlendFactor;
        static struct Texel
        {
            BlendState blend;
            float[4] source;
            uint[4] below; // in codes, or in units of 1/256
            float[4] constants;
        }

        auto k = Kit.make(gpu);
        BlendState[] blends;
        foreach (f; EnumMembers!F)
            foreach (b; [BlendComponent(f, F.zero), BlendComponent(F.zero, f)])
                blends ~= BlendState(true, b, b);
        foreach (operation; EnumMembers!BlendOp)
        {
            const b = BlendComponent(F.one, F.one, operation);
            blends ~= BlendState(true, b, b);
            foreach (i; 0 .. operation <= BlendOp.reverseSubtract ? F.max + 1 : 0)
            {
                const other = cast(F)((i * 7 + operation * 5 + 2) % (F.max + 1));
                blends ~= BlendState(true, BlendComponent(cast(F) i, other, operation),
                    BlendComponent(other, cast(F) i, operation));
            }
        }

        enum vertices = 512, columns = 64;
        foreach (s; [linear, srgb, half, packed, red])
        {
            if (!(k.f.caps.formatUses(s.format) & FormatUse.blended))
            {
                assert(s == packed || s == red, "the profile has the others");
                continue;
            }
            Texel[] texels;
            foreach (blend; blends)
                foreach (x; 0 .. blendRows.length)
                {
                    // Red is the row's own; green and blue are others', under its alpha.
                    Texel t = { blend: blend };
                    foreach (j; 0 .. 3)
                    {
                        const row = blendRows[(x + j) % $];
                        t.source[j] = row.source;
                        t.below[j] = row.destination;
                        t.constants[j] = row.constant;
                    }
                    t.source[3] = blendRows[x].sourceAlpha;
                    t.below[3] = blendRows[x].destinationAlpha;
                    t.constants[3] = blendRows[x].constantAlpha;
                    texels ~= t;
                }
            BlendState by(F source, F destination)
                => BlendState(true, BlendComponent(source, destination), BlendComponent(source, destination));
            const whole1 = s.class_ <= Class.srgb ? 255 : 256;
            const white = texels.length;
            texels ~= Texel(by(F.sourceAlpha, F.oneMinusSourceAlpha), [1, 1, 1, 0.5]);
            texels ~= Texel(by(F.sourceAlpha, F.oneMinusSourceAlpha), [0.5, 0.5, 0.5, 0.5]);
            texels ~= Texel(by(F.one, F.oneMinusSourceAlpha), [0.25, 0.25, 0.25, 0.5]);
            texels ~= Texel(by(F.sourceAlpha, F.oneMinusSourceAlpha), [2.2e-5, 0.003, 0.4987, 0.999997],
                [whole1, whole1, whole1, whole1]);
            const float largest = s.class_ == Class.half ? 65_504 : s.class_ == Class.packed ? 64_512 : 1;
            texels ~= Texel(by(F.one, F.zero), [largest, largest, largest, largest]);
            // White by one minus the alpha below, which is one code away.
            if (s.class_ <= Class.srgb)
            {
                texels ~= Texel(by(F.sourceAlpha, F.zero), [1, 1, 1, 0x1p-10]);
                texels ~= Texel(by(F.constantAlpha, F.zero), [1, 1, 1, 1], [0, 0, 0, 0], [0, 0, 0, 0x1p-10]);
            }
            if (s.class_ <= Class.srgb && s.channels == 4)
                texels ~= Texel(by(F.oneMinusDestinationAlpha, F.zero), [1, 1, 1, 1], [0, 0, 0, 254]);
            // A constant that nothing uses.
            static immutable float[4] bad = float.nan;
            const greatest = BlendComponent(F.one, F.zero, BlendOp.maximum);
            texels ~= Texel(by(F.one, F.zero), [1, 1, 1, 1], [0, 0, 0, whole1], bad);
            texels ~= Texel(BlendState(true, greatest, greatest), [1, 1, 1, 1], [0, 0, 0, whole1], bad);
            if (s.class_ >= Class.half)
            {
                // Below zero on the way, and at the end.
                static immutable uint[4] below = [192, 192, 192, 256];
                const least = BlendComponent(F.one, F.zero, BlendOp.minimum);
                texels ~= Texel(by(F.one, F.one), [-0.5, -0.5, -0.5, 1], below);
                texels ~= Texel(by(F.oneMinusSourceAlpha, F.one), [0.5, 0.5, 0.5, 2], below);
                texels ~= Texel(BlendState(true, least, least), [-0.5, -0.5, -0.5, 1], below);
            }

            const rows = cast(uint)((texels.length + columns - 1) / columns);
            auto t = k.texture(TextureDesc(extent: Uint32x3(columns, rows, 1), format: s.format,
                usage: moved | TextureUsage.colorAttachment));
            auto view = k.view(t);
            const bytes = bytesOf(s);
            auto all = new ubyte[columns * rows * bytes];
            auto below = new double[4][texels.length];
            foreach (n, ref texel; texels)
            {
                double[4] at = 0;
                foreach (j; 0 .. s.channels)
                {
                    at[j] = placeOf(s, j, texel.below[j]);
                    below[n][j] = heldBy(s, j, texel.below[j]);
                }
                all[n * bytes .. (n + 1) * bytes] = texelOf(s, at);
            }
            k.fill(t, whole(columns, rows), all); // through the same heap as what follows
            foreach (i, corner; everything)
                *cast(SceneVertex*) &k.upload.cpu[vertices + i * SceneVertex.sizeof]
                    = SceneVertex(Float4([corner[0], corner[1], 0.5, 1]), Float4([1, 1, 1, 1]));
            foreach (n, ref texel; texels)
                *cast(SceneRoot*) &k.upload.cpu[1024 + n * 256]
                    = SceneRoot(GpuPointer!SceneVertex(k.upload.address + vertices), [0, 0], Float4(texel.source));
            Pso*[BlendState] psos;
            foreach (ref texel; texels)
                if (texel.blend !in psos)
                    psos[texel.blend] = k.pso(scenePso(ColorTargetDesc(s.format, texel.blend)));
            k.run((c) {
                settle(c);
                RenderPassDesc pass = { colors: [ColorAttachment(view)] };
                beginRenderPass(c, pass);
                foreach (n, ref texel; texels)
                {
                    bindPso(c, psos[texel.blend]);
                    setBlendConstants(c, texel.constants);
                    setScissor(c, Scissor(cast(uint)(n % columns), cast(uint)(n / columns), 1, 1));
                    draw(c, k.upload.address + 1024 + n * 256, DrawDesc(3));
                }
                endRenderPass(c);
            });
            const got = k.read!ubyte(t, whole(columns, rows), all.length);
            foreach (n, ref texel; texels)
                checkBlend(s, texel.blend, got[n * bytes .. (n + 1) * bytes], texel.source, below[n], texel.constants,
                    text(n));
            // In linear values, not in codes, where it would be 128.
            if (s.class_ == Class.srgb)
                assert(got[white * bytes] == 187 || got[white * bytes] == 188, text(got[white * bytes]));
        }
    }

// ---------------------------------------------------------------------------
// Conversion

/// A shader's output, a clear value and a blended result, in linear and sRGB
/// targets (RHG12).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.profile.conversion." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        static immutable float[4][16] values = [
            [0, 1, 0, 1], [1, 0, 1, 0], [0.5f / 255, 1.5f / 255, 127.5f / 255, 200.5f / 255],
            [253.5f / 255, 254.5f / 255, 0.5f / 255, 254.5f / 255], [-0.5, 1.5, -1, 2], [1.5, -0.5, 2, -1],
            [0.1, 0.2, 0.3, 0.4], [0.9, 0.8, 0.7, 0.6], [0.25, 0.5, 0.75, 0.25], [0.001, 0.002, 0.003, 0.004],
            [0.0031308, 0.0031, 0.0032, 0.5], [0.73, 0.21, 0.07, 0.99], [1, 1, 1, 1], [0, 0, 0, 0],
            [0.999, 0.998, 0.001, 0.9999], [1.0f / 3, 2.0f / 3, 1.0f / 7, 1.0f / 9],
        ];
        enum n = cast(uint) values.length;
        enum vertices = 512;
        foreach (i, corner; everything)
            *cast(SceneVertex*) &k.upload.cpu[vertices + i * SceneVertex.sizeof]
                = SceneVertex(Float4([corner[0], corner[1], 0.5, 1]), Float4([1, 1, 1, 1]));

        ulong root(size_t i, float[4] tint)
        {
            const at = 1024 + i * 256;
            *cast(SceneRoot*) &k.upload.cpu[at] = SceneRoot(GpuPointer!SceneVertex(k.upload.address + vertices),
                [0, 0], Float4(tint));
            return k.upload.address + at;
        }

        size_t cleared;
        enum Way { drawn, cleared, blended }
        foreach (s; colors)
            foreach (way; EnumMembers!Way)
            {
                if (way == Way.blended && !(k.f.caps.formatUses(s.format) & FormatUse.blended))
                    continue; // in 32 bits, which not each device has
                TextureDesc desc = { extent: Uint32x3(n, 1, 1), format: s.format,
                    usage: moved | TextureUsage.colorAttachment };
                auto t = k.texture(desc);
                auto view = k.view(t);
                alias F = BlendFactor;
                const over = BlendState(way == Way.blended, BlendComponent(F.sourceAlpha, F.oneMinusSourceAlpha),
                    BlendComponent(F.one, F.zero));
                auto pso = k.pso(scenePso(ColorTargetDesc(s.format, over)));
                static immutable float[4] below = [1, 0, 1, 1], none = 0;
                double[4] held;
                foreach (i, v; below)
                    held[i] = v * oneOf(s, i); // as a code, where codes are blended
                k.run((c) {
                    settle(c);
                    if (way == Way.cleared)
                    {
                        foreach (uint i, ref value; values)
                        {
                            // One texel's area each, all of them of one subresource.
                            RenderPassDesc pass = { colors: [ColorAttachment(view, LoadOp.clear, StoreOp.store, value)],
                                offset: Uint32x2(i, 0), extent: Uint32x2(1, 1) };
                            beginRenderPass(c, pass);
                            endRenderPass(c);
                            settle(c);
                        }
                        return;
                    }
                    RenderPassDesc pass = { colors: [ColorAttachment(view, LoadOp.clear, StoreOp.store, below)] };
                    beginRenderPass(c, pass);
                    bindPso(c, pso);
                    foreach (uint i, ref value; values)
                    {
                        setScissor(c, Scissor(i, 0, 1, 1));
                        draw(c, root(i, value), DrawDesc(3));
                    }
                    endRenderPass(c);
                });
                const bytes = bytesOf(s);
                const got = k.read!ubyte(t, whole(n, 1), n * bytes);
                foreach (i, value; values)
                {
                    const texel = got[i * bytes .. (i + 1) * bytes];
                    if (way == Way.blended)
                        checkBlend(s, over, texel, value, held, none, text(i));
                    else
                        checkTexel(s, texel, value, text(way, " ", i));
                }
            }

        // Every format of integers is cleared to whole numbers, and to the
        // largest it holds where the value is past that.
        with (Format) foreach (format; [r8Uint, rg8Uint, rgba8Uint, bgra8Uint, r16Uint, rg16Uint, rgba16Uint, r32Uint,
                rg32Uint, rgba32Uint])
        {
            if (!(k.f.caps.formatUses(format) & FormatUse.colorTarget))
                continue;
            ++cleared;
            const bytes = getTextureFormatInfo(format).bytesPerBlock;
            const channels = format == r8Uint || format == r16Uint || format == r32Uint ? 1
                : format == rg8Uint || format == rg16Uint || format == rg32Uint ? 2 : 4;
            const width = bytes / channels;
            static immutable float[4][7] given = [[70_000, 300, 5, 1], [0x1p32, 0x1p32, 65_536, 256], [200, 16_777_215, -3, 1e20],
                [2.75, 0.5, 254.9, 7], [float.nan, 2.75, float.nan, -0.5], [-1, float.nan, 1, 0],
                [1 << 24, 1 << 24, float.infinity, -float.infinity]];
            enum texels = cast(uint) given.length;
            auto t = k.texture(TextureDesc(extent: Uint32x3(texels, 1, 1), format: format,
                usage: moved | TextureUsage.colorAttachment));
            auto view = k.view(t);
            k.run((c) {
                settle(c);
                foreach (uint i, ref value; given)
                {
                    beginRenderPass(c, RenderPassDesc(colors: [ColorAttachment(view, LoadOp.clear, StoreOp.store, value)],
                        offset: Uint32x2(i, 0), extent: Uint32x2(1, 1)));
                    endRenderPass(c);
                    settle(c);
                }
            });
            const got = k.read!ubyte(t, whole(texels, 1), texels * bytes);
            const largest = width == 4 ? uint.max : (1u << 8 * width) - 1;
            foreach (i, ref value; given)
                foreach (j; 0 .. channels)
                {
                    const at = i * bytes + (format == bgra8Uint && j < 3 ? 2 - j : j) * width;
                    uint held;
                    foreach_reverse (b; got[at .. at + width])
                        held = held << 8 | b;
                    const wanted = !(value[j] > 0) ? 0 : value[j] >= largest ? largest : cast(uint) value[j];
                    assert(held == wanted, text(format, " ", i, " ", j, ": ", held, " for ", value[j]));
                }
        }
        assert(cleared >= 3, "one of each width at least");

        // Integers, drawn and cleared, exactly.
        TextureDesc desc = { extent: Uint32x3(2, 1, 1), format: Format.r32Uint,
            usage: moved | TextureUsage.colorAttachment };
        auto t = k.texture(desc);
        auto view = k.view(t);
        auto shader = scenePso(ColorTargetDesc(Format.r32Uint));
        shader.fragment = ShaderStage(binary!"scene_whole.frag", "wholeNumbers");
        auto pso = k.pso(shader);
        k.run((c) {
            settle(c);
            RenderPassDesc pass = { colors: [ColorAttachment(view, LoadOp.clear, StoreOp.store, [16_777_215, 0, 0, 0])] };
            beginRenderPass(c, pass);
            bindPso(c, pso);
            setScissor(c, Scissor(1, 0, 1, 1));
            draw(c, root(0, [0.1, 0, 0, 0]), DrawDesc(3));
            endRenderPass(c);
        });
        const float tenth = 0.1;
        assert(k.read!uint(t, whole(2, 1), 2) == [16_777_215, *cast(const(uint)*) &tenth]);
    }
