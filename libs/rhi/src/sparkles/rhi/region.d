/**
What a copy or a blit may pair, and how a region lies in memory, without asking
a device ($(LINK2 ../../../../docs/specs/rhi/SPEC.md, specification), RHG10 and
RHG11; $(LINK2 ../../../../docs/specs/rhi/commands.md, commands), RHC7).

Every build checks these before a command takes any of its pool's space
(RHC11). The backend and the debug mode share them, so that both refuse the same
commands.
*/
module sparkles.rhi.region;

import std.array : staticArray;

import sparkles.rhi.format : Format, getTextureFormatInfo;
import sparkles.rhi.types : Filter, FormatUse, MemoryLayout, TextureDesc, TextureRegion, TextureType, Uint32x3;

@safe pure nothrow @nogc:

/// The extent of a level of a texture, in texels.
Uint32x3 mipExtent(Uint32x3 base, uint level)
{
    static uint side(uint texels, uint level)
    {
        const halved = level < 32 ? texels >> level : 0;
        return halved == 0 ? 1 : halved;
    }

    return Uint32x3(side(base.x, level), side(base.y, level), side(base.z, level));
}

///
@("rhi.region.mipExtent")
@safe pure nothrow @nogc unittest
{
    assert(mipExtent(Uint32x3(13, 4, 1), 0) == Uint32x3(13, 4, 1));
    assert(mipExtent(Uint32x3(13, 4, 1), 3) == Uint32x3(1, 1, 1));
    assert(mipExtent(Uint32x3(64, 16, 8), 2) == Uint32x3(16, 4, 2));
}

/// The array layers of a texture, which a region's slices are. A volume has one,
/// whose depths are chosen in z (RHG10).
private uint slicesOf(ref const TextureDesc desc) => desc.type == TextureType.threeD ? 1 : desc.slices;

/**
Why `region` is none of a texture like `desc`, or null where it is one, on a
queue that copies in units of `granularity` blocks, or whole levels where that is
zero. Its far corner and its last slice are computed in 64 bits: in the 32 of its
fields a region far outside could end inside (RHG1, RHG10).
*/
string regionError(ref const TextureDesc desc, TextureRegion region,
    Uint32x3 granularity = Uint32x3(1, 1, 1))
{
    static bool within(uint offset, uint size, uint end) => ulong(offset) + size <= end;
    // Only what ends at the level's edge may fall short of a whole unit.
    static bool whole(uint offset, uint size, uint end, uint block, uint units)
    {
        const ulong granule = ulong(block) * units;
        return granule == 0 ? offset == 0 && size == end
            : offset % granule == 0 && (size % granule == 0 || ulong(offset) + size == end);
    }

    const extent = mipExtent(desc.extent, region.mipLevel);
    const at = region.offset, size = region.extent;
    if (size.x == 0 || size.y == 0 || size.z == 0 || region.sliceCount == 0)
        return "the region is empty";
    if (region.mipLevel >= desc.mipLevels || !within(region.baseSlice, region.sliceCount, slicesOf(desc)))
        return "the region has a level or a slice that the texture has not";
    if (!within(at.x, size.x, extent.x) || !within(at.y, size.y, extent.y) || !within(at.z, size.z, extent.z))
        return "the region leaves its level";
    const block = getTextureFormatInfo(desc.format).blockExtent;
    if (!whole(at.x, size.x, extent.x, block.x, granularity.x) || !whole(at.y, size.y, extent.y, block.y, granularity.y)
            || !whole(at.z, size.z, extent.z, 1, granularity.z))
        return "the region is no whole number of the blocks that the queue copies";
    return null;
}

/**
Why a copy, or a blit, may not go from region `source` of a texture like `from`
to region `destination` of one like `to`, or null where it may: each is one of
its texture, both textures are volumes or neither, and the regions have as many
slices and, for a copy, one extent. In `oneTexture` a copy's two regions share no
texel and a blit's no subresource, whatever the place of each slice in its run
(RHG10, RHG11, RHI-D262).
*/
string pairError(ref const TextureDesc to, TextureRegion destination, ref const TextureDesc from,
    TextureRegion source, bool oneTexture, bool blit, Uint32x3 granularity = Uint32x3(1, 1, 1))
{
    if (const why = regionError(to, destination, granularity))
        return why;
    if (const why = regionError(from, source, granularity))
        return why;
    if ((to.type == TextureType.threeD) != (from.type == TextureType.threeD))
        return "the regions are of a 3D texture and one that is not";
    if (destination.sliceCount != source.sliceCount)
        return "the regions have not as many slices";
    if (!blit && destination.extent != source.extent)
        return "the regions differ in extent";
    // Both lie in their texture, so no sum wraps.
    static bool meet(uint first, uint count, uint other, uint others)
        => first < other + others && other < first + count;

    const a = &destination, b = &source;
    if (!oneTexture || a.mipLevel != b.mipLevel || !meet(a.baseSlice, a.sliceCount, b.baseSlice, b.sliceCount))
        return null;
    if (blit)
        return "the regions share a slice of one level";
    const overlap = meet(a.offset.x, a.extent.x, b.offset.x, b.extent.x)
        && meet(a.offset.y, a.extent.y, b.offset.y, b.extent.y) && meet(a.offset.z, a.extent.z, b.offset.z, b.extent.z);
    return overlap ? "the regions overlap" : null;
}

///
@("rhi.region.regionError")
@safe pure nothrow @nogc unittest
{
    const TextureDesc array = { type: TextureType.twoDArray, extent: Uint32x3(16, 8, 1), mipLevels: 2, slices: 3 };
    const TextureDesc volume = { type: TextureType.threeD, extent: Uint32x3(16, 8, 4), mipLevels: 2 };
    static bool has(ref const TextureDesc desc, uint level, uint base, uint count, Uint32x3 at, Uint32x3 size)
        => regionError(desc, TextureRegion(level, base, count, at, size)) is null;

    enum zero = Uint32x3(0, 0, 0), one = Uint32x3(1, 1, 1);
    assert(has(array, 0, 0, 3, zero, Uint32x3(16, 8, 1)) && has(array, 1, 2, 1, Uint32x3(7, 3, 0), one));
    assert(has(volume, 0, 0, 1, Uint32x3(0, 0, 3), one) && has(volume, 1, 0, 1, zero, Uint32x3(8, 4, 2)));
    // One past each end.
    assert(!has(array, 2, 0, 1, zero, one) && !has(array, 0, 3, 1, zero, one) && !has(array, 0, 1, 3, zero, one));
    assert(!has(array, 1, 0, 1, Uint32x3(8, 0, 0), one) && !has(array, 1, 0, 1, Uint32x3(0, 4, 0), one));
    assert(!has(array, 0, 0, 1, Uint32x3(0, 0, 1), one) && !has(volume, 1, 0, 1, Uint32x3(0, 0, 1), Uint32x3(1, 1, 2)));
    assert(!has(volume, 0, 1, 1, zero, one));
    // Each sum wraps 32 bits to one that is inside.
    enum far = uint.max;
    assert(!has(array, 0, 0, 1, Uint32x3(far, 0, 0), Uint32x3(2, 1, 1)));
    assert(!has(array, 0, 0, 1, Uint32x3(0, 2, 0), Uint32x3(1, far, 1)));
    assert(!has(volume, 0, 0, 1, Uint32x3(0, 0, far), Uint32x3(1, 1, 3)));
    assert(!has(array, 0, far, 2, zero, one) && !has(array, 0, 1, far, zero, one));
    // None is empty.
    assert(!has(array, 0, 0, 0, zero, one) && !has(array, 0, 0, 1, zero, Uint32x3(1, 0, 1)));
    // A volume's depths are no slices, whatever its description says of those.
    const TextureDesc sliced = { type: TextureType.threeD, extent: Uint32x3(4, 4, 4), slices: 4 };
    assert(has(sliced, 0, 0, 1, zero, one) && !has(sliced, 0, 1, 1, zero, one) && !has(sliced, 0, 0, 2, zero, one));
}

/// Offsets and extents are whole units of a queue's, but at a level's edge.
@("rhi.region.regionError.granule")
@safe pure nothrow @nogc unittest
{
    static bool takes(Format format, uint x, uint width, uint granularity)
    {
        const TextureDesc desc = { extent: Uint32x3(30, 32, 1), format: format };
        const units = Uint32x3(granularity, granularity, granularity);
        return regionError(desc, TextureRegion(0, 0, 1, Uint32x3(x, 0, 0), Uint32x3(width, 32, 1)), units) is null;
    }

    with (Format)
    {
        assert(takes(rgba8Unorm, 3, 5, 1) && takes(bc7Unorm, 4, 8, 1) && takes(bc7Unorm, 28, 2, 1));
        assert(!takes(bc7Unorm, 2, 4, 1) && !takes(bc7Unorm, 4, 6, 1) && !takes(bc7Unorm, 29, 1, 1));
        // In units of two blocks, and whole levels only.
        assert(takes(bc7Unorm, 8, 16, 2) && takes(bc7Unorm, 24, 6, 2) && !takes(bc7Unorm, 4, 8, 2));
        assert(takes(rgba8Unorm, 0, 30, 0) && !takes(rgba8Unorm, 0, 16, 0) && !takes(rgba8Unorm, 1, 29, 0));
    }
}

/// A volume is copied in granules of depth too, its last one shorter (RHG10).
@("rhi.region.regionError.granuleOfDepth")
@safe pure nothrow @nogc unittest
{
    const TextureDesc desc = { type: TextureType.threeD, extent: Uint32x3(8, 8, 6) };
    bool takes(uint z, uint depth)
        => regionError(desc, TextureRegion(0, 0, 1, Uint32x3(0, 0, z), Uint32x3(8, 8, depth)), Uint32x3(1, 1, 4)) is null;
    assert(takes(0, 4) && takes(4, 2) && takes(0, 6));
    assert(!takes(1, 4) && !takes(0, 3));
}

/// What two regions may be to each other: each fault, and its twin.
@("rhi.region.pairError")
@safe pure nothrow @nogc unittest
{
    const TextureDesc array = { type: TextureType.twoDArray, extent: Uint32x3(16, 16, 1), mipLevels: 2, slices: 4 };
    const TextureDesc volume = { type: TextureType.threeD, extent: Uint32x3(16, 16, 4) };
    static TextureRegion of(uint level, uint slice, uint slices, uint x, uint width, uint z = 0, uint depth = 1)
        => TextureRegion(level, slice, slices, Uint32x3(x, 0, z), Uint32x3(width, 8, depth));

    bool takes(bool blit, TextureRegion to, TextureRegion from, bool oneTexture = false)
        => pairError(array, to, array, from, oneTexture, blit) is null;
    bool deep(bool blit, TextureRegion to, TextureRegion from, bool oneTexture = false)
        => pairError(volume, to, volume, from, oneTexture, blit) is null;

    foreach (blit; [false, true].staticArray)
    {
        const one = of(0, 0, 1, 0, 8), two = of(0, 0, 2, 0, 8);
        assert(takes(blit, two, two) && takes(blit, one, of(1, 3, 1, 0, 8)));
        assert(!takes(blit, one, two) && !takes(blit, two, one));
        assert(!takes(blit, one, of(0, 4, 1, 0, 8)) && !takes(blit, of(0, 3, 2, 0, 8), two));
        // A volume only with a volume, though it has one slice as the other has.
        assert(pairError(volume, one, array, one, false, blit) !is null);
        assert(pairError(array, one, volume, one, false, blit) !is null);
        assert(deep(blit, of(0, 0, 1, 0, 8, 0, 2), of(0, 0, 1, 0, 8, 2, 2)));
        assert(takes(blit, one, of(0, 0, 1, 0, 4)) == blit, "only a blit scales");
        // In one texture: runs that share slice 1, in different places of each.
        assert(!takes(blit, of(0, 1, 2, 0, 8), two, true) && takes(blit, of(0, 2, 2, 0, 8), two, true));
        assert(takes(blit, of(1, 0, 1, 0, 8), one, true), "two levels");
        // Side by side a copy may, and a blit may not.
        assert(takes(blit, of(0, 1, 2, 8, 8), two, true) == !blit && !takes(blit, of(0, 1, 2, 7, 8), two, true));
        const below = TextureRegion(0, 0, 1, Uint32x3(0, 8, 0), Uint32x3(8, 8, 1));
        assert(takes(blit, below, one, true) == !blit, "one below the other");
        assert(deep(blit, of(0, 0, 1, 0, 8, 1), of(0, 0, 1, 0, 8), true) == !blit);
        assert(!deep(blit, of(0, 0, 1, 0, 8, 1, 2), of(0, 0, 1, 0, 8, 0, 2), true));
    }
}

/// How a blit reads and writes the texels of a format.
enum TexelClass : ubyte
{
    real_, /// Normalized, sRGB and float colour.
    unsignedInteger,
    depthStencil,
}

/// ditto
TexelClass texelClass(Format format)
{
    const info = getTextureFormatInfo(format);
    if (info.depth || info.stencil)
        return TexelClass.depthStencil;
    with (Format) switch (format)
    {
    case r8Uint, rg8Uint, rgba8Uint, bgra8Uint, r16Uint, rg16Uint, rgba16Uint, r32Uint, rg32Uint, rgba32Uint:
        return TexelClass.unsignedInteger;
    default:
        return TexelClass.real_;
    }
}

/// Whether a copy between memory and a texture of `uses` is one the contract has.
bool copiesWithMemory(FormatUse uses) => (uses & FormatUse.copied) != 0;

/// Whether a copy pairs two textures' formats (RHG10).
bool copyPairs(Format source, FormatUse sourceUses, Format destination, FormatUse destinationUses)
    => source == destination && (sourceUses & destinationUses & FormatUse.copied);

/// Whether a blit pairs them, and may use `filter` (RHG11).
bool blitPairs(Format source, FormatUse sourceUses, Format destination, FormatUse destinationUses, Filter filter)
{
    const from = texelClass(source);
    return (sourceUses & destinationUses & FormatUse.blitted) != 0 && from != TexelClass.depthStencil
        && from == texelClass(destination)
        && (filter == Filter.nearest || (from == TexelClass.real_ && (sourceUses & FormatUse.filtered)));
}

///
@("rhi.region.pairs")
@safe pure nothrow @nogc unittest
{
    enum all = cast(FormatUse)(FormatUse.copied | FormatUse.blitted | FormatUse.filtered);
    enum unfiltered = cast(FormatUse)(FormatUse.copied | FormatUse.blitted);
    with (Format)
    {
        assert(copyPairs(d16Unorm, all, d16Unorm, all) && !copyPairs(rgba8Unorm, all, rgba8Srgb, all));
        assert(!copyPairs(d24UnormS8Uint, FormatUse.none, d24UnormS8Uint, FormatUse.none));
        assert(blitPairs(rgba8Unorm, all, rgba32Float, unfiltered, Filter.linear));
        assert(!blitPairs(rgba32Float, unfiltered, rgba8Unorm, all, Filter.linear));
        assert(blitPairs(rgba32Float, unfiltered, rgba8Unorm, all, Filter.nearest));
        assert(blitPairs(r32Uint, unfiltered, rgba8Uint, unfiltered, Filter.nearest));
        // An integer has no filter, whatever a driver says of its format.
        assert(!blitPairs(r32Uint, all, r32Uint, all, Filter.linear));
        assert(!blitPairs(r32Uint, all, rgba8Unorm, all, Filter.nearest), "two classes");
        assert(!blitPairs(d16Unorm, all, d16Unorm, all, Filter.nearest), "no depth is blitted");
        assert(!blitPairs(rgba8Unorm, all, bc7Unorm, FormatUse.copied, Filter.nearest));
    }
}

/// A region's rows and slices, in the texels a native copy counts.
struct TexelLayout
{
    uint rowLength; /// Texels from one row of blocks to the next.
    uint imageHeight; /// Rows of texels from one slice to the next.
    ulong bytes; /// From the first byte of the region to past its last.
    string error; /// Which rule it breaks; null for none.
}

/**
How `slices` slices of `extent` texels lie in `size` bytes by `layout`. Each
pitch is checked in 64 bits, and none is repacked (RHC7).
*/
TexelLayout texelLayout(Format format, Uint32x3 extent, uint slices, MemoryLayout layout, ulong size)
{
    static TexelLayout wrong(string why) => TexelLayout(error: why);

    const info = getTextureFormatInfo(format);
    const ulong columns = (ulong(extent.x) + info.blockExtent.x - 1) / info.blockExtent.x;
    const ulong rows = (ulong(extent.y) + info.blockExtent.y - 1) / info.blockExtent.y;
    const ulong count = ulong(extent.z) * slices; // of a volume's slices, or an array's
    if (columns == 0 || rows == 0 || count == 0)
        return wrong("the region is empty");
    const ulong rowBytes = columns * info.bytesPerBlock; // below 2^36
    const rowPitch = layout.rowPitch == 0 ? rowBytes : layout.rowPitch;
    if (rowPitch % info.bytesPerBlock != 0)
        return wrong("the row pitch is not a whole number of texel blocks");
    if (rowPitch < rowBytes)
        return wrong("the row pitch does not hold a row of the region");
    if (rowPitch > int.max)
        return wrong("the row pitch exceeds 2^31 - 1 bytes");
    const ulong slicePitch = layout.slicePitch == 0 ? rowPitch * rows : layout.slicePitch;
    if (slicePitch % rowPitch != 0)
        return wrong("the slice pitch is not a multiple of the row pitch");
    if (slicePitch / rowPitch < rows)
        return wrong("the slice pitch does not hold a slice of the region");
    const ulong rowLength = rowPitch / info.bytesPerBlock * info.blockExtent.x;
    const ulong imageRows = slicePitch / rowPitch;
    if (rowLength > uint.max || imageRows > uint.max / info.blockExtent.y)
        return wrong("a pitch exceeds 32 bits of texels");
    // The last slice ends after its last row, not after its pitch.
    const ulong lastSlice = (rows - 1) * rowPitch + rowBytes;
    if (count > 1 && slicePitch > (ulong.max - lastSlice) / (count - 1))
        return wrong("the copy ends past its memory range");
    const ulong bytes = (count - 1) * slicePitch + lastSlice;
    if (bytes > size)
        return wrong("the copy ends past its memory range");
    return TexelLayout(cast(uint) rowLength, cast(uint)(imageRows * info.blockExtent.y), bytes);
}

/// The pitches oracle 30 names: each refused, or its legal twin taken.
@("rhi.region.texelLayout")
@safe pure nothrow @nogc unittest
{
    static TexelLayout of(Format format, Uint32x3 extent, uint slices, ulong rowPitch, ulong slicePitch, ulong size)
        => texelLayout(format, extent, slices, MemoryLayout(rowPitch, slicePitch), size);

    enum rgba = Format.rgba8Unorm;
    enum two = Uint32x3(1, 2, 1);
    // Tight, and with room between the rows and the slices.
    assert(of(rgba, Uint32x3(5, 3, 1), 2, 0, 0, 120) == TexelLayout(5, 3, 120));
    assert(of(rgba, Uint32x3(5, 3, 1), 2, 32, 128, 212) == TexelLayout(8, 4, 128 + 64 + 20));
    assert(of(Format.bc7Unorm, Uint32x3(5, 8, 1), 1, 48, 144, 80) == TexelLayout(12, 12, 48 + 32));
    // A level's edge may end inside a block, which is copied whole.
    assert(of(Format.bc7Unorm, Uint32x3(5, 1, 1), 1, 0, 0, 32) == TexelLayout(8, 4, 32));
    assert(of(Format.bc7Unorm, Uint32x3(1, 5, 1), 1, 0, 0, 32) == TexelLayout(4, 8, 32));
    // A volume's slices count as an array's do.
    assert(of(Format.r8Unorm, Uint32x3(4, 4, 3), 1, 0, 0, 48) == of(Format.r8Unorm, Uint32x3(4, 4, 1), 3, 0, 0, 48));

    assert(of(rgba, two, 1, 5, 0, 64).error !is null, "P1 turned a pitch of 5 into 4");
    assert(of(rgba, Uint32x3(2, 2, 1), 1, 4, 0, 64).error !is null, "shorter than a row");
    assert(of(rgba, two, 2, 8, 20, 64).error !is null, "not a multiple of the row pitch");
    assert(of(rgba, two, 2, 8, 8, 64).error !is null, "shorter than a slice");
    // 2^29 texels fit both native counts, and the row's bytes do not.
    assert(of(rgba, two, 1, 1UL << 31, 0, ulong.max).error !is null);
    assert(of(rgba, two, 1, (1UL << 31) - 4, 0, 1UL << 31) == TexelLayout((1u << 29) - 1, 2, 1UL << 31));
    assert(of(rgba, two, 1, (1UL << 31) - 4, 0, (1UL << 31) - 1).error !is null, "its last byte");
    // Rows that fit 32 bits as blocks and not as texels.
    assert(of(Format.bc7Unorm, Uint32x3(4, 4, 1), 1, 16, 16UL << 30, 16).error !is null);
    assert(of(Format.r8Unorm, Uint32x3(1, 1, 1), 1, 1, 1UL << 32, 1).error !is null);
    // The end wraps 64 bits.
    assert(of(rgba, two, uint.max, int.max / 4 * 4UL, (int.max / 4 * 4UL) * uint.max, ulong.max).error !is null);
    assert(of(rgba, Uint32x3(5, 3, 1), 2, 0, 0, 119).error !is null);
    assert(of(rgba, Uint32x3(0, 3, 1), 1, 0, 0, 119).error !is null && of(rgba, two, 0, 0, 0, 64).error !is null);
}
