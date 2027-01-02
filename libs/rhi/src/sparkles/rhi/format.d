/**
Texture formats and what the contract says of each without asking a device.

What a device can do with a format is in its capability record
(`sparkles.rhi.types.DeviceCaps.formatUses`).
*/
module sparkles.rhi.format;

import sparkles.rhi.types : Uint32x2;

@safe pure nothrow @nogc:

/// A texture format. Multi-byte components are little-endian.
enum Format : ubyte
{
    r8Srgb,
    rg8Srgb,
    rgba8Srgb,
    bgra8Srgb,

    rgba4Unorm,
    r5g5b5a1Unorm,
    r5g6b5Unorm,

    r8Unorm,
    rg8Unorm,
    rgba8Unorm,
    bgra8Unorm,
    r16Unorm,
    rg16Unorm,
    rgba16Unorm,

    r8Uint,
    rg8Uint,
    rgba8Uint,
    bgra8Uint,
    r16Uint,
    rg16Uint,
    rgba16Uint,
    r32Uint,
    rg32Uint,
    rgba32Uint,

    r16Float,
    rg16Float,
    rgba16Float,
    r32Float,
    rg32Float,
    rgba32Float,

    rgb10a2Unorm,
    rg11b10Float,

    d16Unorm,
    d24UnormS8Uint,
    d32Float,
    s8Uint,
    d32FloatS8Uint,

    eacRg,
    astc4x4Srgb,
    astc4x4Unorm,
    bc3Srgb,
    bc3Unorm,
    bc5Rg,
    bc6hUfloat,
    bc6hSfloat,
    bc7Srgb,
    bc7Unorm,

    undefined, /// No format; the last member.
}

/// How many concrete formats there are.
enum uint formatCount = Format.undefined;

/// A format's texel block, and whether it holds depth or stencil.
struct TextureFormatInfo
{
    Uint32x2 blockExtent;
    uint bytesPerBlock;
    bool depth;
    bool stencil;
}

/// The block, size and aspects of `format`; all zero for `undefined`.
TextureFormatInfo getTextureFormatInfo(Format format)
{
    with (Format) final switch (format)
    {
    case r8Srgb, r8Unorm, r8Uint, s8Uint:
        return TextureFormatInfo(Uint32x2(1, 1), 1, false, format == s8Uint);
    case rg8Srgb, rgba4Unorm, r5g5b5a1Unorm, r5g6b5Unorm, rg8Unorm, r16Unorm,
            rg8Uint, r16Uint, r16Float, d16Unorm:
        return TextureFormatInfo(Uint32x2(1, 1), 2, format == d16Unorm, false);
    case rgba8Srgb, bgra8Srgb, rgba8Unorm, bgra8Unorm, rg16Unorm, rgba8Uint,
            bgra8Uint, rg16Uint, r32Uint, rg16Float, r32Float, rgb10a2Unorm,
            rg11b10Float, d24UnormS8Uint, d32Float:
        return TextureFormatInfo(Uint32x2(1, 1), 4,
            format == d24UnormS8Uint || format == d32Float, format == d24UnormS8Uint);
    case rgba16Unorm, rgba16Uint, rg32Uint, rgba16Float, rg32Float, d32FloatS8Uint:
        return TextureFormatInfo(Uint32x2(1, 1), 8,
            format == d32FloatS8Uint, format == d32FloatS8Uint);
    case rgba32Uint, rgba32Float:
        return TextureFormatInfo(Uint32x2(1, 1), 16);
    case eacRg, astc4x4Srgb, astc4x4Unorm, bc3Srgb, bc3Unorm, bc5Rg, bc6hUfloat,
            bc6hSfloat, bc7Srgb, bc7Unorm:
        return TextureFormatInfo(Uint32x2(4, 4), 16);
    case undefined:
        return TextureFormatInfo.init;
    }
}

///
@("rhi.format.getTextureFormatInfo.blocks")
@safe pure nothrow @nogc unittest
{
    assert(getTextureFormatInfo(Format.rgba8Unorm).bytesPerBlock == 4);
    assert(getTextureFormatInfo(Format.astc4x4Unorm).blockExtent == Uint32x2(4, 4));
    const depthStencil = getTextureFormatInfo(Format.d24UnormS8Uint);
    assert(depthStencil.depth && depthStencil.stencil);
    assert(getTextureFormatInfo(Format.undefined).bytesPerBlock == 0);
}
