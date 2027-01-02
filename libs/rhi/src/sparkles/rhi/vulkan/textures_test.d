/**
Textures on each driver: their first use, their views, copies and blits
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 1, 4 and
30).
*/
module sparkles.rhi.vulkan.textures_test;

version (unittest):

import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.flags : VK_ACCESS_2_TRANSFER_WRITE_BIT, VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT;
import sparkles.rhi.vulkan.hooks : Event, ImageCreation, NativeCommand, TestHooks;
import sparkles.rhi.vulkan.kit_test : anyAccess, Kit, ready, whole;
import sparkles.rhi.vulkan.state : st;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

private:

enum TextureUsage moved = TextureUsage.transferSource | TextureUsage.transferDestination;

/// A first use is a transfer write of every subresource and aspect, and names
/// nothing outside the transfer stage: whoever comes later needs a barrier (RHM8).
@("rhi.vulkan.textures.initialize.native")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.commands.items = new NativeCommand[64];
    auto k = Kit.make(Gpu.lavapipe, hooks);
    TextureDesc color = { type: TextureType.twoDArray, extent: Uint32x3(16, 16, 1), mipLevels: 3, slices: 5 };
    TextureDesc deep = { extent: Uint32x3(16, 16, 1), format: Format.d32FloatS8Uint,
        usage: TextureUsage.depthStencilAttachment };
    auto a = k.raw(color), b = k.raw(deep);
    hooks.commands.length = 0;
    k.run((c) {
        initializeTexture(c, a);
        initializeTexture(c, b);
    });
    const made = hooks.commands.all;
    assert(made.length == 3 && made[0].kind == NativeCommand.Kind.begin);
    enum ulong transfer = VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT, write = VK_ACCESS_2_TRANSFER_WRITE_BIT;
    foreach (i, ref m; made[1 .. 3])
    {
        assert(m.kind == NativeCommand.Kind.imageBarrier && m.image is st(i ? b : a).native.image);
        assert(m.oldLayout == VK_IMAGE_LAYOUT_UNDEFINED && m.newLayout == VK_IMAGE_LAYOUT_GENERAL);
        assert(m.sourceStages == transfer && m.sourceAccesses == 0);
        assert(m.destinationStages == transfer && m.destinationAccesses == write, "it publishes nothing");
        const r = m.range;
        assert(r.baseMipLevel == 0 && r.levelCount == VK_REMAINING_MIP_LEVELS);
        assert(r.baseArrayLayer == 0 && r.layerCount == VK_REMAINING_ARRAY_LAYERS);
        assert(r.aspectMask == (i ? VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT : VK_IMAGE_ASPECT_COLOR_BIT));
    }
}

/// P1's `texture_copy_test`: volumes, arrays, cubes and compressed blocks go up
/// and come back with the same pitches, byte for byte, and no byte between rows
/// or slices is touched. Migrated: the first copy is ordered after the
/// initialization (RHM8), which P1's left out.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.pitchRoundTrips." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        static struct Case
        {
            TextureType type;
            Format format;
        }

        foreach (at; [Case(TextureType.threeD, Format.r8Unorm), Case(TextureType.twoDArray, Format.r8Unorm),
                Case(TextureType.cube, Format.r8Unorm), Case(TextureType.twoDArray, Format.bc7Unorm)])
        {
            if (!(k.f.caps.formatUses(at.format, at.type) & FormatUse.copied))
                continue;
            const compressed = at.format == Format.bc7Unorm, volume = at.type == TextureType.threeD;
            TextureDesc desc = { type: at.type, extent: Uint32x3(8, 8, volume ? 4 : 1),
                slices: volume ? 1 : at.type == TextureType.cube ? 6 : 3, format: at.format, usage: moved };
            auto texture = k.texture(desc);
            enum size = 4096;
            foreach (i, ref b; k.upload.cpu[0 .. size])
                b = cast(ubyte)(i * 17 + i / 16);
            k.back.cpu[0 .. size] = 0xa5;
            const layout = compressed ? MemoryLayout(48, 144) : MemoryLayout(16, 64);
            const rowBytes = compressed ? 32 : 3;
            const region = TextureRegion(0, volume ? 0 : 1, volume ? 1 : 2,
                compressed ? Uint32x3(0, 0, 0) : Uint32x3(1, 1, volume ? 1 : 0),
                compressed ? Uint32x3(8, 8, 1) : Uint32x3(3, 2, volume ? 2 : 1));
            k.run((c) => copyMemoryToTexture(c, texture, region, k.upload.range(0, size), layout));
            k.run((c) {
                // Across submissions of one queue a barrier orders (RHS5).
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
                copyTextureToMemory(c, k.back.range(0, size), texture, region, layout);
                barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
            });
            foreach (i, b; k.back.cpu[0 .. size])
            {
                const slice = i / layout.slicePitch, inSlice = i % layout.slicePitch;
                const copied = slice < 2 && inSlice / layout.rowPitch < 2 && inSlice % layout.rowPitch < rowBytes;
                assert(b == (copied ? cast(ubyte)(i * 17 + i / 16) : 0xa5), text(at, " byte ", i));
            }
        }
    }

/// Texels by position, all different.
uint[] numbered(size_t count, uint seed)
{
    auto texels = new uint[count];
    foreach (i, ref t; texels)
        t = cast(uint)(seed + i * 0x01030507);
    return texels;
}

/// Copies between textures keep every bit: into another slice, between levels of
/// different sizes, and between two levels of one texture (RHG10).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.copies." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        TextureDesc desc = { type: TextureType.twoDArray, extent: Uint32x3(16, 8, 1), mipLevels: 2, slices: 3,
            usage: moved };
        auto a = k.texture(desc), b = k.texture(desc);
        const texels = numbered(16 * 8, 7), other = numbered(8 * 4, 0x80000000);
        foreach (slice; 0 .. 3)
            k.fill(b, whole(8, 4, 1, slice), other);
        k.fill(a, whole(16, 8, 0, 2), texels);
        k.run((c) {
            // From a level of 16 by 8 into one of 8 by 4, and then within `b`.
            copyTexture(c, b, TextureRegion(1, 1, 1, Uint32x3(2, 1, 0), Uint32x3(5, 3, 1)),
                a, TextureRegion(0, 2, 1, Uint32x3(9, 4, 0), Uint32x3(5, 3, 1)));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
            copyTexture(c, b, TextureRegion(0, 0, 1, Uint32x3(8, 4, 0), Uint32x3(8, 4, 1)), b, whole(8, 4, 1, 1));
        });
        uint expected(size_t x, size_t y)
            => x >= 2 && x < 7 && y >= 1 ? texels[(y + 3) * 16 + x + 7] : other[y * 8 + x];
        const level = k.read!uint(b, whole(8, 4, 1, 1), 32);
        const moved2 = k.read!uint(b, TextureRegion(0, 0, 1, Uint32x3(8, 4, 0), Uint32x3(8, 4, 1)), 32);
        foreach (i; 0 .. 32)
        {
            assert(level[i] == expected(i % 8, i / 8), text("texel ", i));
            assert(moved2[i] == level[i], text("texel ", i, " within one texture"));
        }
        assert(k.read!uint(b, whole(8, 4, 1, 0), 32) == other && k.read!uint(b, whole(8, 4, 1, 2), 32) == other,
            "its neighbours");
    }

/// A nearest blit doubles texels, and a linear one halves them, in an offset
/// region and into another format (RHG11).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.blits." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        TextureDesc desc = { extent: Uint32x3(8, 8, 1), format: Format.r8Unorm, usage: moved };
        auto source = k.texture(desc), target = k.texture(desc);
        desc.format = Format.rgba16Float;
        auto wide = k.texture(desc);
        ubyte[64] texels;
        foreach (i, ref t; texels)
            t = cast(ubyte)(i * 4);
        k.fill(source, whole(8, 8), texels[]);
        k.fill(target, whole(8, 8), new ubyte[64]);
        k.run((c) {
            blitTexture(c, target, TextureRegion(extent: Uint32x3(8, 8, 1)),
                source, TextureRegion(offset: Uint32x3(3, 2, 0), extent: Uint32x3(4, 4, 1)), Filter.nearest);
            blitTexture(c, wide, TextureRegion(offset: Uint32x3(1, 1, 0), extent: Uint32x3(2, 2, 1)),
                source, TextureRegion(offset: Uint32x3(4, 4, 0), extent: Uint32x3(4, 4, 1)), Filter.linear);
        });
        foreach (i, t; k.read!ubyte(target, whole(8, 8), 64))
            assert(t == texels[(i / 16 + 2) * 8 + i % 8 / 2 + 3], text("texel ", i));
        const halved = k.read!(ushort[4])(wide, TextureRegion(offset: Uint32x3(1, 1, 0), extent: Uint32x3(2, 2, 1)), 4);
        foreach (i, t; halved)
        {
            import std.math : abs;

            const x = 4 + i % 2 * 2, y = 4 + i / 2 * 2;
            const mean = (texels[y * 8 + x] + texels[y * 8 + x + 1] + texels[y * 8 + x + 8] + texels[y * 8 + x + 9]) / 4.0;
            // A half in [0.5, 1) has ten bits after its first.
            const value = (1 + (t[0] & 0x3ff) / 1024.0) * 2.0 ^^ ((t[0] >> 10) - 15);
            assert(abs(value - mean / 255) <= 1.0 / 512, text(value, " for ", mean / 255));
            assert(t[1] == 0 && t[3] == 0x3c00, "a missing channel reads zero, and alpha one");
        }
    }

/// A texture over the bytes of another is initialized after the last use of the
/// old one, which is destroyed and never used again (RHM9).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.alias." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        TextureDesc first = { extent: Uint32x3(64, 64, 1), usage: moved | TextureUsage.colorAttachment };
        TextureDesc second = { extent: Uint32x3(32, 32, 1), format: Format.rgba16Float, usage: moved };
        const a = getTextureSizeAlign(k.device, first), b = getTextureSizeAlign(k.device, second);
        auto heap = createTextureHeap(k.device, a.size > b.size ? a.size : b.size);
        k.atEnd({ destroyTextureHeap(heap); });
        const texels = numbered(64 * 64, 3);
        auto later = new ulong[32 * 32];
        foreach (i, ref t; later)
            t = i * 0x0001_0203_0405_0607;
        foreach (round; 0 .. 3)
        {
            auto old = createTexture(k.device, first, heap, 0);
            auto next = createTexture(k.device, second, heap, 0);
            k.upload.cpu[0 .. 64 * 64 * 4] = cast(const(ubyte)[]) texels;
            k.upload.cpu[1 << 16 .. (1 << 16) + 32 * 32 * 8] = cast(const(ubyte)[]) later;
            k.run((c) {
                barrier(c, Stage.allCommands, anyAccess, Stage.transfer, Access.transferWrite);
                ready(c, old);
                copyMemoryToTexture(c, old, whole(64, 64), k.upload.range(0, 64 * 64 * 4));
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
                copyTextureToMemory(c, k.back.range(0, 64 * 64 * 4), old, whole(64, 64));
                // The read, and the write before it, come before the new texture.
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
                ready(c, next);
                copyMemoryToTexture(c, next, whole(32, 32), k.upload.range(1 << 16, 32 * 32 * 8));
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
                copyTextureToMemory(c, k.back.range(1 << 16, 32 * 32 * 8), next, whole(32, 32));
                barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
            });
            assert(k.back.cpu[0 .. 64 * 64 * 4] == cast(const(ubyte)[]) texels);
            assert(k.back.cpu[1 << 16 .. (1 << 16) + 32 * 32 * 8] == cast(const(ubyte)[]) later);
            destroyTexture(next);
            destroyTexture(old);
        }
    }

/// A compute-only queue initializes and copies, and a wait, without a barrier,
/// hands the texture to the general queue (RHC10, RHS5).
@("rhi.vulkan.textures.computeQueue")
@system unittest
{
    auto k = Kit.make(Gpu.discrete, null, DeviceDesc(computeQueues: 1));
    if (k.f.caps.queues.length < 2)
        skipTest("needs a compute-only queue");
    TextureDesc desc = { extent: Uint32x3(16, 16, 1), usage: moved };
    auto t = k.raw(desc), copy = k.raw(desc);
    auto timeline = createTimeline(k.device, 1);
    auto pool = createCommandPool(k.device, CommandPoolDesc(queue: 1));
    k.atEnd({
        destroyCommandPool(pool);
        destroyTimeline(timeline);
    });
    const texels = numbered(256, 5);
    k.upload.cpu[0 .. 1024] = cast(const(ubyte)[]) texels;
    assert(k.f.run(pool, TimelinePoint(timeline, 1), (c) {
        ready(c, t, copy);
        copyMemoryToTexture(c, t, whole(16, 16), k.upload.range(0, 1024));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
        copyTexture(c, copy, whole(16, 16), t, whole(16, 16));
    }, 1) == GpuError.none);
    assert(k.f.run(k.pool, k.at(++k.last), (c) {
        copyTextureToMemory(c, k.back.range(0, 1024), copy, whole(16, 16));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
    }, 0, [TimelinePoint(timeline, 1)]) == GpuError.none);
    assert(waitTimeline(k.at(k.last)) == GpuError.none && k.back.cpu[0 .. 1024] == cast(const(ubyte)[]) texels);
}

/// The queue a pool is for decides in what granules its buffers copy (RHG10).
@("rhi.vulkan.textures.granularityOfTheQueue")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    auto t = k.texture(TextureDesc(extent: Uint32x3(8, 8, 1), usage: TextureUsage.transferDestination));
    // A second queue is made up; nothing of this is submitted.
    st(k.device).caps.queueBuffer[1].copyGranularity = Uint32x3(4, 4, 1);
    auto c = beginCommands(k.pool);
    st(k.pool).queue = 1;
    copyMemoryToTexture(c, t, whole(3, 4), k.upload.range(0, 256));
    st(k.pool).queue = 0;
    assert(endCommands(c) == GpuError.invalidArgument && k.f.sink.said("copyMemoryToTexture"));
    assert(resetCommandPool(k.pool) == GpuError.none);
}

/// What a copy or a blit cannot pair, or a pitch breaks, poisons the buffer with
/// `invalidArgument` before the command takes any space, and nothing reaches the
/// driver (RHC7, RHC11, RHG11).
@("rhi.vulkan.textures.refusals")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.events = new Event[1024];
    auto k = Kit.make(Gpu.lavapipe, hooks);
    Texture* make(Format format) => k.texture(TextureDesc(extent: Uint32x3(8, 8, 1), format: format, usage: moved));
    auto color = make(Format.rgba8Unorm), srgb = make(Format.rgba8Srgb), whole32 = make(Format.r32Uint);
    auto depth = make(Format.d16Unorm);
    auto both = k.texture(TextureDesc(extent: Uint32x3(8, 8, 1), format: Format.d32FloatS8Uint,
        usage: TextureUsage.depthStencilAttachment));
    auto deep = k.texture(TextureDesc(type: TextureType.threeD, extent: Uint32x3(8, 8, 4), usage: moved));
    auto array = k.texture(TextureDesc(type: TextureType.twoDArray, extent: Uint32x3(8, 8, 1), slices: 4,
        usage: moved));
    const region = whole(8, 8);
    auto pool = createCommandPool(k.device, CommandPoolDesc(commandBuffers: 1, commands: 1));
    k.atEnd({ destroyCommandPool(pool); });
    void refuses(string what, scope void delegate(CommandBuffer*) record, string why)
    {
        assert(resetCommandPool(pool) == GpuError.none);
        auto c = beginCommands(pool);
        // The last room is taken: had the check come second, this would be `outOfMemory`.
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
        hooks.clearLog();
        const before = k.f.sink.count;
        record(c);
        assert(k.f.sink.count == before + 1 && k.f.sink.said(why), what ~ ": " ~ k.f.sink.last.idup);
        record(c); // a poisoned buffer drops it without a word
        initializeTexture(c, null); // ditto: and looks at no handle
        assert(k.f.sink.count == before + 1);
        assert(hooks.firstCall is null && endCommands(c) == GpuError.invalidArgument, what);
        assert(hooks.firstCall is null, "ending a poisoned recording makes no native call");
    }

    refuses("two formats", (c) => copyTexture(c, srgb, region, color, region), "no copy pairs");
    refuses("depth and stencil", (c) => copyTexture(c, both, region, both, region), "no copy pairs");
    refuses("integers into colour", (c) => blitTexture(c, color, region, whole32, region, Filter.nearest), "no blit");
    refuses("filtered integers", (c) => blitTexture(c, whole32, region, whole32, region, Filter.linear), "no blit");
    refuses("a depth blit", (c) => blitTexture(c, depth, region, depth, region, Filter.nearest), "no blit");
    refuses("depth-stencil to memory", (c) => copyTextureToMemory(c, k.back.range(0, 1024), both, region), "not copied");
    // Each kind of pitch, up and down (RHC7).
    static struct Pitch
    {
        MemoryLayout layout;
        string why;
    }

    foreach (p; [Pitch(MemoryLayout(5), "texel blocks"), Pitch(MemoryLayout(16), "does not hold a row"),
            Pitch(MemoryLayout(1UL << 31), "2^31 - 1"), Pitch(MemoryLayout((1UL << 32) + 32), "2^31 - 1"),
            Pitch(MemoryLayout(32, 260), "not a multiple"), Pitch(MemoryLayout(32, 224), "does not hold a slice"),
            Pitch(MemoryLayout(32, 32UL << 32), "32 bits of texels"), Pitch(MemoryLayout(0x7fff_fffc), "past its memory")])
    {
        refuses(text("up ", p), (c) => copyMemoryToTexture(c, color, region, k.upload.range, p.layout), p.why);
        refuses(text("down ", p), (c) => copyTextureToMemory(c, k.back.range, color, region, p.layout), p.why);
    }
    // Shorter than what it is the pitch of, and a whole number of texels all the same.
    refuses("a row of one texel for two", (c) => copyMemoryToTexture(c, color, whole(2, 2), k.upload.range,
        MemoryLayout(4)), "does not hold a row");
    refuses("a slice of one row for two", (c) => copyMemoryToTexture(c, color, whole(2, 2), k.upload.range,
        MemoryLayout(8, 8)), "does not hold a slice");
    refuses("a pitch of 2^31 of two texels", (c) => copyMemoryToTexture(c, color, whole(1, 2), GpuRange(k.upload.address,
        ulong.max / 2), MemoryLayout(1UL << 31)), "2^31 - 1");
    refuses("one byte short", (c) => copyMemoryToTexture(c, color, region, k.upload.range(0, 255)), "past its memory");
    refuses("two sizes", (c) => copyMemory(c, k.back.range(0, 64), k.upload.range(0, 60)), "differ in size");
    // Each format of integers is one, whatever its width and its channels.
    with (Format) foreach (format; [r8Uint, rg8Uint, rgba8Uint, bgra8Uint, r16Uint, rg16Uint, rgba16Uint, r32Uint,
            rg32Uint, rgba32Uint])
    {
        if (!(k.f.caps.formatUses(format) & FormatUse.blitted))
            continue;
        auto t = make(format);
        refuses(text(format), (c) => blitTexture(c, t, region, t, region, Filter.linear), "no blit");
        refuses(text(format), (c) => blitTexture(c, color, region, t, region, Filter.nearest), "no blit");
        refuses(text(format), (c) => blitTexture(c, t, region, color, region, Filter.nearest), "no blit");
    }
    // A region that leaves its texture, and one whose far corner would end inside
    // it in 32 bits: it is added up in 64 (RHG1).
    foreach (wild; [whole(2, 2, 1), whole(2, 2, 0, 1), TextureRegion(0, 0, 1, Uint32x3(uint.max, 0, 0), Uint32x3(3, 1, 1)),
            TextureRegion(0, uint.max, 2, Uint32x3.init, Uint32x3(1, 1, 1))])
    {
        const inside = TextureRegion(0, 0, wild.sliceCount, Uint32x3.init, wild.extent);
        refuses("up", (c) => copyMemoryToTexture(c, color, wild, k.upload.range), "the region ");
        refuses("down", (c) => copyTextureToMemory(c, k.back.range, color, wild), "the region ");
        refuses("the copy's source", (c) => copyTexture(c, color, inside, color, wild), "the region ");
        refuses("its destination", (c) => copyTexture(c, color, wild, color, inside), "the region ");
        refuses("the blit's source", (c) => blitTexture(c, color, inside, color, wild), "the region ");
        refuses("its destination", (c) => blitTexture(c, color, wild, color, inside), "the region ");
    }
    // What two regions may not be to each other, each one error (RHG10, RHG11, RHI-D262).
    static TextureRegion run(uint first, uint count, uint x = 0, uint width = 4)
        => TextureRegion(0, first, count, Uint32x3(x, 0, 0), Uint32x3(width, 8, 1));
    const planes = TextureRegion(0, 0, 1, Uint32x3.init, Uint32x3(4, 8, 4)), wide = run(0, 1, 0, 8);
    refuses("two extents", (c) => copyTexture(c, array, run(0, 1), color, wide), "differ in extent");
    refuses("boxes that overlap in slice 1", (c) => copyTexture(c, array, run(1, 2, 3), array, run(0, 2)), "overlap");
    refuses("a blit's shared slice", (c) => blitTexture(c, array, run(1, 2, 4), array, run(0, 2), Filter.nearest),
        "share a slice");
    refuses("a plane onto another", (c) => blitTexture(c, deep,
        TextureRegion(0, 0, 1, Uint32x3(0, 0, 1), Uint32x3(4, 8, 1)), deep, run(0, 1), Filter.nearest), "share a slice");
    static struct Pairing
    {
        string what;
        Texture* to;
        TextureRegion toRegion;
        Texture* from;
        TextureRegion fromRegion;
        string why;
    }

    foreach (p; [
        Pairing("two slices into one", array, run(2, 1), array, run(0, 2), "as many slices"),
        Pairing("a slice past the end", array, run(3, 2), array, run(0, 2), "a slice that"),
        Pairing("slice 1 of a volume", deep, run(1, 1), deep, run(0, 1), "a slice that"),
        Pairing("z of 1 of a 2D texture", color,
            TextureRegion(0, 0, 1, Uint32x3(0, 0, 1), Uint32x3(4, 8, 1)), array, run(0, 1), "leaves its level"),
        Pairing("planes into layers", array, run(0, 4), deep, planes, "3D texture"),
        Pairing("layers into planes", deep, planes, array, run(0, 4), "3D texture"),
        // Two rules broken at once, the slices' count among them.
        Pairing("two faults", color, run(0, 1), array, run(3, 2), "a slice that")])
    {
        refuses(p.what, (c) => copyTexture(c, p.to, p.toRegion, p.from, p.fromRegion), p.why);
        refuses(p.what, (c) => blitTexture(c, p.to, p.toRegion, p.from, p.fromRegion, Filter.nearest), p.why);
    }
    // The units that this queue copies in count for each copy, and no blit.
    {
        auto units = &st(k.device).caps.queueBuffer[0].copyGranularity;
        const own = *units;
        scope (exit)
            *units = own;
        *units = Uint32x3(4, 4, 1);
        const off = run(0, 1, 2);
        refuses("up", (c) => copyMemoryToTexture(c, color, off, k.upload.range), "whole number of the blocks");
        refuses("down", (c) => copyTextureToMemory(c, k.back.range, color, off), "whole number of the blocks");
        refuses("to", (c) => copyTexture(c, color, off, array, run(0, 1)), "whole number of the blocks");
        refuses("from", (c) => copyTexture(c, color, run(0, 1), array, off), "whole number of the blocks");
        assert(k.refused((c) => blitTexture(c, color, off, array, off, Filter.nearest)) == GpuError.none);
    }
    refuses("a null handle", (c) => copyTexture(c, null, region, color, region), "a null handle");
    // The last of several is named too.
    refuses("a null source", (c) => blitTexture(c, color, region, null, region), "a null handle");
    // A legal one past the room the pool has fails for that, and reaches no driver.
    foreach (record; [
        (CommandBuffer* c) => copyTexture(c, color, region, array, region),
        (CommandBuffer* c) => blitTexture(c, srgb, region, color, region),
        (CommandBuffer* c) => initializeTexture(c, color),
        (CommandBuffer* c) => copyMemoryToTexture(c, color, region, k.upload.range(0, 256)),
        (CommandBuffer* c) => copyTextureToMemory(c, k.back.range(0, 256), color, region)])
    {
        assert(resetCommandPool(pool) == GpuError.none);
        auto c = beginCommands(pool);
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead); // the last room
        hooks.clearLog();
        const before = k.f.sink.count;
        record(c);
        assert(k.f.sink.count == before + 1, "the command itself is what fails");
        assert(hooks.firstCall is null && endCommands(c) == GpuError.outOfMemory);
    }
}

/// What is written down of a command is what it was given: which texture, and
/// which region of each.
@("rhi.vulkan.textures.records")
@system unittest
{
    import sparkles.rhi.record : CommandKind, CommandRecord;
    import sparkles.rhi.vulkan.commands : recordsOf;

    auto hooks = new TestHooks;
    hooks.commands.items = new NativeCommand[16];
    hooks.captureRecording = true;
    hooks.recordAccesses = true;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    TextureDesc desc = { extent: Uint32x3(8, 8, 1), mipLevels: 2, usage: moved };
    auto a = k.raw(desc), b = k.raw(desc);
    const from = TextureRegion(1, 0, 1, Uint32x3(1, 2, 0), Uint32x3(2, 1, 1));
    const to = TextureRegion(0, 0, 1, Uint32x3(3, 4, 0), Uint32x3(5, 4, 1));
    const same = TextureRegion(0, 0, 1, Uint32x3(5, 6, 0), Uint32x3(2, 1, 1));
    const up = k.upload.range(64, 1024), down = k.back.range(32, 1024);
    const layout = MemoryLayout(64, 512);
    auto c = beginCommands(k.pool);
    initializeTexture(c, a);
    copyMemoryToTexture(c, a, from, up, layout);
    copyTextureToMemory(c, down, a, from, layout);
    copyTexture(c, b, same, a, from);
    blitTexture(c, b, to, a, from, Filter.linear);
    assert(endCommands(c) == GpuError.none);

    const(CommandRecord)[] all;
    foreach (ref r; recordsOf(c))
        all ~= r;
    assert(all.length == 5);
    with (CommandKind)
        foreach (i, kind; [initializeTexture, copyMemoryToTexture, copyTextureToMemory, copyTexture, blitTexture])
            assert(all[i].kind == kind);
    assert(all[0].destinationTexture is a && all[0].sourceTexture is null);
    assert(all[1].destinationTexture is a && all[1].sourceTexture is null && all[1].destinationRegion == from);
    assert(all[1].source == up && all[1].layout == layout && all[1].sourceRegion == TextureRegion.init);
    assert(all[2].sourceTexture is a && all[2].destinationTexture is null && all[2].sourceRegion == from);
    assert(all[2].destination == down && all[2].layout == layout && all[2].destinationRegion == TextureRegion.init);
    foreach (i, target; [3: same, 4: to])
    {
        assert(all[i].sourceTexture is a && all[i].destinationTexture is b);
        assert(all[i].sourceRegion == from && all[i].destinationRegion == target);
    }
    assert(all[4].filter == Filter.linear && all[3].filter == Filter.init);
}

/// A blit reads and writes every slice of a volume that its regions name.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.volumeBlits." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        TextureDesc desc = { type: TextureType.threeD, extent: Uint32x3(4, 4, 4), format: Format.r8Unorm, usage: moved };
        auto a = k.texture(desc), b = k.texture(desc);
        ubyte[64] texels;
        foreach (i, ref t; texels)
            t = cast(ubyte)(i * 3 + 1);
        const all = whole(4, 4, 0, 0, 1, 4);
        k.fill(a, all, texels[]);
        k.fill(b, all, new ubyte[64]);
        k.run((c) => blitTexture(c, b, all, a, all, Filter.nearest));
        assert(k.read!ubyte(b, all, 64) == texels[]);
        // Two slices, out of the middle into the end.
        k.run((c) {
            barrier(c, Stage.allCommands, anyAccess, Stage.transfer, Access.transferWrite);
            blitTexture(c, b, TextureRegion(0, 0, 1, Uint32x3(0, 0, 2), Uint32x3(4, 4, 2)),
                a, TextureRegion(0, 0, 1, Uint32x3(0, 0, 1), Uint32x3(4, 4, 2)), Filter.nearest);
        });
        assert(k.read!ubyte(b, all, 64) == texels[0 .. 32] ~ texels[16 .. 48]);
    }

/// A format with stencil alone is initialized, filled and read by that aspect.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.stencilAlone." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto hooks = new TestHooks;
        hooks.commands.items = new NativeCommand[16];
        auto k = Kit.make(gpu, hooks);
        if (!(k.f.caps.formatUses(Format.s8Uint) & FormatUse.copied))
            skipTest("the device copies no s8Uint");
        TextureDesc desc = { extent: Uint32x3(4, 4, 1), format: Format.s8Uint, usage: moved };
        hooks.commands.length = 0;
        auto a = k.texture(desc), b = k.texture(desc);
        size_t seen;
        foreach (ref m; hooks.commands.all)
            if (m.kind == NativeCommand.Kind.imageBarrier)
            {
                assert(m.range.aspectMask == VK_IMAGE_ASPECT_STENCIL_BIT);
                ++seen;
            }
        assert(seen == 2);
        ubyte[16] texels;
        foreach (i, ref t; texels)
            t = cast(ubyte)(200 + i);
        k.fill(a, whole(4, 4), texels[]);
        k.run((c) {
            copyTexture(c, b, whole(4, 4), a, whole(4, 4));
        });
        assert(k.read!ubyte(b, whole(4, 4), 16) == texels[]);
    }

/// The upload's pitches reach the driver in texels (RHC7).
@("rhi.vulkan.textures.copies.native")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.commands.items = new NativeCommand[16];
    hooks.captureRecording = true;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto t = k.raw(TextureDesc(extent: Uint32x3(64, 64, 1), mipLevels: 2, usage: moved));
    auto c = beginCommands(k.pool);
    hooks.commands.length = 0;
    const region = TextureRegion(1, 0, 1, Uint32x3(3, 5, 0), Uint32x3(7, 9, 1));
    copyMemoryToTexture(c, t, region, k.upload.range(64, 4096), MemoryLayout(40, 400));
    copyTextureToMemory(c, k.back.range(0, 252), t, region);
    assert(endCommands(c) == GpuError.none);
    const made = hooks.commands.all;
    assert(made.length == 2 && made[0].kind == NativeCommand.Kind.imageUpload
        && made[1].kind == NativeCommand.Kind.imageReadback);
    foreach (ref m; made)
    {
        assert(m.image is st(t).native.image && m.region.imageLayout == VK_IMAGE_LAYOUT_GENERAL);
        assert(m.region.imageSubresource.mipLevel == 1 && m.region.imageSubresource.layerCount == 1);
        assert(m.region.imageOffset == VkOffset3D(3, 5, 0) && m.region.imageExtent == VkExtent3D(7, 9, 1));
    }
    assert(made[0].region.addressRange.address == k.upload.address + 64 && made[0].region.addressRange.size == 4096);
    assert(made[0].region.addressRowLength == 10 && made[0].region.addressImageHeight == 10);
    assert(made[1].region.addressRowLength == 7 && made[1].region.addressImageHeight == 9);
}

/// A view names one slice of one level that its texture has, to attach.
@("rhi.vulkan.textures.views")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.images.items = new ImageCreation[16];
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto plain = k.texture(TextureDesc(extent: Uint32x3(8, 8, 1)));
    auto array = k.texture(TextureDesc(type: TextureType.twoDArray, extent: Uint32x3(16, 4, 1), mipLevels: 2,
        slices: 3, usage: TextureUsage.colorAttachment));
    hooks.images.length = 0;
    auto volume = k.texture(TextureDesc(type: TextureType.threeD, extent: Uint32x3(8, 8, 8), mipLevels: 2,
        usage: TextureUsage.colorAttachment));
    assert(hooks.images.all[0].info.flags & VK_IMAGE_CREATE_2D_ARRAY_COMPATIBLE_BIT, "its slices are attached");
    assert(k.view(array, RenderViewDesc(1, 2)) && k.view(volume, RenderViewDesc(0, 7)) && k.view(volume, RenderViewDesc(1, 3)));
    assert(st(k.view(array, RenderViewDesc(1, 0))).extent == Uint32x2(8, 2));

    // A line is viewed as one, and the slices of a volume of depth as planes;
    // validation is silent.
    TextureDesc line = { type: TextureType.oneD, extent: Uint32x3(8, 1, 1), usage: TextureUsage.colorAttachment };
    assert(st(k.view(k.texture(line))).extent == Uint32x2(8, 1));
    TextureDesc deep = { type: TextureType.threeD, extent: Uint32x3(8, 8, 4), format: Format.d16Unorm,
        usage: TextureUsage.depthStencilAttachment };
    hooks.images.length = 0;
    assert(k.view(k.texture(deep), RenderViewDesc(0, 3)));
    assert(hooks.images.all[0].info.flags & VK_IMAGE_CREATE_2D_ARRAY_COMPATIBLE_BIT, "its slices are attached");

    void refuses(Texture* texture, RenderViewDesc desc, string why)
    {
        assert(createRenderView(texture, desc) is null && k.f.sink.said(why), k.f.sink.last.idup);
        assert(k.f.sink.said("(invalidArgument)"), "a null handle's value is named (RHG1)");
    }

    refuses(plain, RenderViewDesc.init, "no attachment usage");
    refuses(array, RenderViewDesc(2, 0), "no such level or slice");
    refuses(array, RenderViewDesc(0, 3), "no such level or slice");
    refuses(volume, RenderViewDesc(1, 4), "no such level or slice"); // four slices deep there
    assert(createRenderView(null) is null);
    destroyRenderView(null);
}

/// A pass reaches the slice of the level its view names and no other, of an
/// array and of a volume: each is cleared to a value of its own.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.views.select." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        foreach (volume; [false, true])
        {
            TextureDesc desc = { type: volume ? TextureType.threeD : TextureType.twoDArray,
                extent: Uint32x3(8, 8, volume ? 4 : 1), mipLevels: 2, slices: volume ? 1 : 4, format: Format.r8Unorm,
                usage: moved | TextureUsage.colorAttachment };
            auto t = k.texture(desc);
            static uint valueOf(uint level, uint slice) => 20 + level * 100 + slice * 10;
            uint slicesAt(uint level) => volume ? 4 >> level : 4;
            k.run((c) {
                foreach (level; 0 .. 2)
                    foreach (slice; 0 .. slicesAt(level))
                    {
                        const ColorAttachment[1] colors = [{ view: k.view(t, RenderViewDesc(level, slice)),
                            load: LoadOp.clear, clear: valueOf(level, slice) / 255.0f }];
                        beginRenderPass(c, RenderPassDesc(colors: colors[]));
                        endRenderPass(c);
                        if (volume) // whose level is one subresource (RHI-D253)
                            barrier(c, Stage.colorOutput, Access.colorWrite, Stage.colorOutput, Access.colorWrite);
                    }
            });
            foreach (level; 0 .. 2)
                foreach (slice; 0 .. slicesAt(level))
                {
                    auto region = whole(8 >> level, 8 >> level, level, volume ? 0 : slice);
                    region.offset.z = volume ? slice : 0;
                    foreach (texel; k.read!ubyte(t, region, 64 >> 2 * level))
                        assert(texel == valueOf(level, slice), text(volume ? "volume" : "array", " level ", level,
                            " slice ", slice, ": ", texel));
                }
        }
    }

/// A view that the driver cannot make leaves nothing behind, and only a loss
/// marks the device (RHG1).
@("rhi.vulkan.textures.views.failures")
@system unittest
{
    static struct Case
    {
        VkResult result;
        string named;
        bool lost;
    }

    foreach (at; [Case(VK_ERROR_OUT_OF_DEVICE_MEMORY, "(outOfMemory)"), Case(VK_ERROR_UNKNOWN, "(driverError)"),
            Case(VK_ERROR_DEVICE_LOST, "(deviceLost)", true)])
    {
        import sparkles.rhi.host : failsAt;

        auto hooks = new TestHooks;
        auto k = Kit.make(Gpu.lavapipe, hooks);
        auto t = k.texture(TextureDesc(extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment));
        if (!at.lost)
            foreach (n; 1 .. 3) // either of its two parts
            {
                failsAt = n;
                assert(createRenderView(t) is null && failsAt == 0 && k.f.sink.said("(outOfMemory)"));
            }
        hooks.inject("CreateImageView", at.result);
        assert(createRenderView(t) is null && k.f.sink.said(at.named));
        assert(deviceStatus(k.device).lost == at.lost);
        if (!at.lost)
            k.view(t);
    }
}

/// A pass clears depth to a value between 0 and 1, whatever it is given, and keeps
/// its fraction: of floats, which would hold the value itself, too (RHG12).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.depthClears." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        enum float[2][6] cases = [[0.3, 0.3], [1, 1], [1.5, 1], [float.infinity, 1], [-0.5, 0], [float.nan, 0]];
        TextureDesc desc = { extent: Uint32x3(4, 4, 1), format: Format.d32Float,
            usage: TextureUsage.depthStencilAttachment | TextureUsage.transferSource };
        auto t = k.texture(desc);
        auto view = k.view(t);
        foreach (at; cases)
        {
            k.run((c) {
                barrier(c, Stage.allCommands, anyAccess, Stage.depthStencilTests, Access.depthStencilWrite);
                beginRenderPass(c, RenderPassDesc(
                    depthStencil: DepthStencilAttachment(view, LoadOp.clear, StoreOp.store, at[0])));
                endRenderPass(c);
                barrier(c, Stage.depthStencilTests, Access.depthStencilWrite, Stage.transfer, Access.transferRead);
            });
            foreach (texel; k.read!float(t, whole(4, 4), 16))
                assert(texel == at[1], text(at, " gives ", texel));
        }
    }

/// Within one texture, a copy may name a slice twice where its boxes are
/// disjoint, and a blit may go to other slices of a level (RHG10, RHG11).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.withinOne." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto t = k.texture(TextureDesc(type: TextureType.twoDArray, extent: Uint32x3(4, 2, 1), slices: 4, usage: moved));
        const texels = numbered(4 * 2 * 4, 5);
        k.fill(t, whole(4, 2, 0, 0, 4), texels);
        k.run((c) {
            // The left half of slices 0 and 1 onto the right half of 1 and 2.
            copyTexture(c, t, TextureRegion(0, 1, 2, Uint32x3(2, 0, 0), Uint32x3(2, 2, 1)),
                t, TextureRegion(0, 0, 2, Uint32x3(0, 0, 0), Uint32x3(2, 2, 1)));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
            blitTexture(c, t, whole(4, 2, 0, 2, 2), t, whole(4, 2, 0, 0, 2), Filter.nearest);
        });
        const all = k.read!uint(t, whole(4, 2, 0, 0, 4), texels.length);
        foreach (i, texel; all)
        {
            // Slice 2 is slice 0 then, and 3 is 1.
            const slice = i / 8 % 2, x = i % 4, y = i % 8 / 4;
            const wanted = slice == 1 && x >= 2 ? texels[y * 4 + x - 2] : texels[slice * 8 + y * 4 + x];
            assert(texel == wanted, text("texel ", i));
        }
    }

/// The depths of a volume: a blit weighs and scales them, and a copy takes
/// planes to other planes (RHG11, RHB19).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.depths." ~ __traits(identifier, gpu))
    @system unittest
    {
        enum uint red = 0xff0000ff, green = 0xff00ff00, blue = 0xffff0000;
        auto k = Kit.make(gpu);
        const uses = k.f.caps.formatUses(Format.rgba8Unorm, TextureType.threeD);
        if (!(uses & FormatUse.blitted))
            skipTest("the device blits no 3D texture");
        const filtered = (uses & FormatUse.filtered) != 0;
        Texture* volume(Uint32x3 extent, uint levels = 1)
            => k.texture(TextureDesc(type: TextureType.threeD, extent: extent, mipLevels: levels, usage: moved));
        static TextureRegion planes(uint z, uint depth, uint level = 0)
            => TextureRegion(level, 0, 1, Uint32x3(0, 0, z), Uint32x3(1, 1, depth));
        // How much of `value` is red, where the rest is blue, and nothing else.
        void mixed(uint value, double wanted, string what)
        {
            const r = value & 255, g = value >> 8 & 255, b = value >> 16 & 255;
            static bool near(uint code, double exact) => code >= exact * 255 - 1.5 && code <= exact * 255 + 1.5;
            assert(near(r, wanted) && g == 0 && near(b, 1 - wanted) && value >> 24 == 255, text(what, ": ", value));
        }

        auto two = volume(Uint32x3(1, 1, 2)), one = volume(Uint32x3(1, 1, 1)), four = volume(Uint32x3(1, 1, 4));
        k.fill(two, planes(0, 2), [red, blue]);
        foreach (filter; [Filter.nearest, Filter.linear])
        {
            if (filter == Filter.linear && !filtered)
                continue;
            k.run((c) {
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
                blitTexture(c, one, planes(0, 1), two, planes(0, 2), filter);
                blitTexture(c, four, planes(0, 4), two, planes(0, 2), filter);
            });
            const single = k.read!uint(one, planes(0, 1), 1)[0], all = k.read!uint(four, planes(0, 4), 4);
            if (filter == Filter.linear)
            {
                mixed(single, 0.5, "half of each");
                foreach (i, part; [1, 0.75, 0.25, 0])
                    mixed(all[i], part, text("plane ", i));
            }
            else
            {
                assert(single == red || single == blue, "the boundary is either's");
                assert(all == [red, red, blue, blue]);
            }
        }

        // The same of planes among others, in a level that is the first and in one that is not.
        static immutable uint[8] among = [green, red, blue, green, green, green, green, green];
        foreach (level; 0 .. 2)
        {
            auto source = volume(Uint32x3(1, 1, 8 << level), level + 1);
            k.fill(source, planes(0, 8, level), among[]);
            auto moved2 = volume(Uint32x3(1, 1, 2));
            k.run((c) {
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
                copyTexture(c, moved2, planes(0, 2), source, planes(1, 2, level));
                if (filtered)
                    blitTexture(c, one, planes(0, 1), source, planes(1, 2, level), Filter.linear);
            });
            assert(k.read!uint(moved2, planes(0, 2), 2) == [red, blue]);
            if (filtered)
                mixed(k.read!uint(one, planes(0, 1), 1)[0], 0.5, text("of level ", level));
        }
    }

/// A texture of one dimension is copied to a row of one of two, and back (RHG10).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.textures.rows." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        if (!(k.f.caps.formatUses(Format.rgba8Unorm, TextureType.oneD) & FormatUse.copied))
            skipTest("the device copies no 1D texture");
        auto line = k.texture(TextureDesc(type: TextureType.oneD, extent: Uint32x3(4, 1, 1), usage: moved));
        auto plane = k.texture(TextureDesc(extent: Uint32x3(4, 4, 1), usage: moved));
        const row = TextureRegion(0, 0, 1, Uint32x3(0, 2, 0), Uint32x3(4, 1, 1));
        const texels = numbered(16, 3), others = numbered(4, 0x90000000);
        k.fill(plane, whole(4, 4), texels);
        k.run((c) => copyTexture(c, line, whole(4, 1), plane, row));
        assert(k.read!uint(line, whole(4, 1), 4) == texels[8 .. 12]);
        k.fill(line, whole(4, 1), others);
        k.run((c) => copyTexture(c, plane, row, line, whole(4, 1)));
        assert(k.read!uint(plane, whole(4, 4), 16) == texels[0 .. 8] ~ others ~ texels[12 .. 16]);
    }
