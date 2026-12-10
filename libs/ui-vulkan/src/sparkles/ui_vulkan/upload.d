/**
Image uploads, staged in a frame's buffer space and recorded before the
frame's rendering (`UVK30`).

`stage` copies pixels into the frame slot's buffers and records nothing;
`record`, called first in the frame's command buffer, emits for each staged
copy a barrier into the transfer layout, the buffer-to-image copy, and a
barrier from the transfer write to the fragment shader's read, leaving the
image in the shader-read layout. Copies are recorded in the order they were
staged, so a later update of the same pixels wins.
*/
module sparkles.ui_vulkan.upload;

import sparkles.base.expected : err, ok;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.ui_vulkan.frame_buffers : BufferSlice, FrameBuffers;
import sparkles.ui_vulkan.resources : colourRange;
import sparkles.vulkan;

/// How `Uploads.stage` copies texels into the buffer.
enum Texels : ubyte
{
    asGiven,     /// byte for byte
    premultiply, /// straight RGBA in, premultiplied RGBA out
    /// straight RGBA in, premultiplied RGBA in half floats out (8 bytes a
    /// texel, for `VK_FORMAT_R16G16B16A16_SFLOAT`)
    premultiplyHalf,
}

/// The bytes `texels` writes for a texel of `texelBytes` given.
uint stagedTexelBytes(Texels texels, uint texelBytes) @safe pure nothrow @nogc
    => texels == Texels.premultiplyHalf ? 8 : texelBytes;

/**
Whether any texel of the straight RGBA `rgba` is translucent: neither opaque
nor transparent. Premultiplied in bytes, such a texel loses its colour's
precision, the more the smaller its alpha; opaque and transparent texels
lose none.
*/
bool hasTranslucentTexel(scope const(ubyte)[] rgba) @safe pure nothrow @nogc
in (rgba.length % 4 == 0)
{
    foreach (i; 0 .. rgba.length / 4)
    {
        const a = rgba[i * 4 + 3];
        if (a != 0 && a != 255)
            return true;
    }
    return false;
}

///
@("ui_vulkan.upload.hasTranslucentTexel")
@safe pure nothrow @nogc
unittest
{
    static immutable ubyte[8] binary = [9, 9, 9, 255, 9, 9, 9, 0];
    static immutable ubyte[8] faint = [9, 9, 9, 255, 9, 9, 9, 1];
    assert(!hasTranslucentTexel(binary[]) && hasTranslucentTexel(faint[]));
    assert(!hasTranslucentTexel(null));
}

// The IEEE half float nearest to `f`, a value in [0, 1], ties to even.
private ushort halfOf(float f) @safe pure nothrow @nogc
in (f >= 0 && f <= 1)
{
    import std.math : floor;

    if (f < 0x1p-14f)
    {
        // Subnormal: a multiple of 2^-24, scaled exactly.
        const q = f * 0x1p24f;
        auto n = cast(uint) floor(q);
        const rem = q - n;
        if (rem > 0.5f || (rem == 0.5f && (n & 1)))
            ++n;
        return cast(ushort) n; // 0x400, rounded up, is the least normal
    }
    const bits = () @trusted { return *cast(const(uint)*) &f; }();
    uint exponent = ((bits >> 23) & 0xFF) - 127 + 15;
    uint mantissa = (bits & 0x7F_FFFF) >> 13;
    const rem = bits & 0x1FFF;
    if (rem > 0x1000 || (rem == 0x1000 && (mantissa & 1)))
        ++mantissa;
    if (mantissa == 0x400)
    {
        mantissa = 0;
        ++exponent;
    }
    return cast(ushort) ((exponent << 10) | mantissa);
}

/**
Writes the straight RGBA `src` into `dst` premultiplied in half floats, each
channel `x·a/255²` to the nearest half, `dst` holding 8 bytes a texel (each
half's low byte first). A half keeps 11 significant bits at every
magnitude, so dividing the alpha back out gives the straight colour within
a fraction of a byte, however small the alpha.
*/
void premultiplyRgbaHalf(scope ubyte[] dst, scope const(ubyte)[] src) @safe pure nothrow @nogc
in (src.length % 4 == 0 && dst.length == src.length * 2)
{
    foreach (i; 0 .. src.length / 4)
    {
        const a = src[i * 4 + 3];
        foreach (c; 0 .. 4)
        {
            const x = c == 3 ? 255 : src[i * 4 + c];
            const h = halfOf(cast(float) (double(x) * a / (255.0 * 255.0)));
            dst[i * 8 + c * 2] = cast(ubyte) h;
            dst[i * 8 + c * 2 + 1] = cast(ubyte) (h >> 8);
        }
    }
}

version (unittest)
{
    // The value of the half float `h`.
    private double fromHalf(ushort h) @safe pure nothrow @nogc
    {
        const exponent = (h >> 10) & 0x1F, mantissa = h & 0x3FF;
        return exponent == 0 ? mantissa * 0x1p-24 : (1024 + mantissa) * 2.0 ^^ (exponent - 25);
    }
}

///
@("ui_vulkan.upload.premultiplyRgbaHalf.keepsTheStraightColour")
@safe pure nothrow @nogc
unittest
{
    import std.math : fabs;

    // Exact where a half holds the value: 0 and 1.
    static immutable ubyte[12] src = [255, 0, 255, 255, 90, 90, 90, 0, 0, 0, 0, 0];
    ubyte[24] dst;
    premultiplyRgbaHalf(dst[], src[]);
    static immutable ubyte[8] opaque = [0x00, 0x3C, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x3C];
    assert(dst[0 .. 8] == opaque[], "opaque: 1, 0, 1, 1");
    foreach (b; dst[8 .. 24])
        assert(b == 0, "transparent: nothing");
    // Every channel at every alpha: the alpha divided back out gives the
    // straight channel within a quarter of a byte: two roundings, each
    // within 2^-11 of the value.
    foreach (x; 0 .. 256)
        foreach (a; 1 .. 256)
        {
            ubyte[4] one = [cast(ubyte) x, 0, 0, cast(ubyte) a];
            ubyte[8] out_;
            premultiplyRgbaHalf(out_[], one[]);
            const p = fromHalf(cast(ushort) (out_[0] | out_[1] << 8));
            const alpha = fromHalf(cast(ushort) (out_[6] | out_[7] << 8));
            assert(fabs(alpha - a / 255.0) <= a / 255.0 * 0x1p-11);
            assert(fabs(p / alpha * 255 - x) <= 0.25);
        }
    // To the nearest half, ties to even, across magnitudes.
    assert(halfOf(0) == 0 && halfOf(1) == 0x3C00 && halfOf(0.5f) == 0x3800);
    assert(halfOf(0x1p-24f) == 1 && halfOf(0x1p-25f) == 0 && halfOf(0x1.8p-24f) == 2);
    assert(halfOf(0x1p-14f) == 0x400 && halfOf(1 - 0x1p-12f) == 0x3C00);
    assert(halfOf(1 - 0x1.8p-11f) == 0x3BFE && halfOf(1 - 0x1p-11f) == 0x3BFF);
}

// x·a/255 rounded to the nearest, without a division: (t + (t >> 8)) >> 8
// for t = x·a + 128 is exact over every pair of bytes.
private ubyte timesAlpha(uint x, uint a) @safe pure nothrow @nogc
    => cast(ubyte) ((x * a + 128 + ((x * a + 128) >> 8)) >> 8);

/**
Writes the straight RGBA `src` into `dst` premultiplied: each colour channel
times its alpha, rounded to the nearest byte. An opaque texel is unchanged
and a transparent one becomes zero, so a filter that mixes it with a
neighbour adds nothing of its colour.
*/
void premultiplyRgba(scope ubyte[] dst, scope const(ubyte)[] src) @safe pure nothrow @nogc
in (dst.length == src.length && src.length % 4 == 0)
{
    foreach (i; 0 .. src.length / 4)
    {
        const at = i * 4;
        const a = src[at + 3];
        if (a == 255)
        {
            dst[at .. at + 4] = src[at .. at + 4];
            continue;
        }
        dst[at] = timesAlpha(src[at], a);
        dst[at + 1] = timesAlpha(src[at + 1], a);
        dst[at + 2] = timesAlpha(src[at + 2], a);
        dst[at + 3] = a;
    }
}

///
@("ui_vulkan.upload.premultiplyRgba.roundsEachChannel")
@safe pure nothrow @nogc
unittest
{
    const ubyte[12] src = [200, 100, 50, 255, 255, 128, 0, 128, 90, 90, 90, 0];
    ubyte[12] dst;
    premultiplyRgba(dst[], src[]);
    assert(dst[0 .. 4] == [200, 100, 50, 255], "opaque: unchanged");
    assert(dst[4 .. 8] == [128, 64, 0, 128], "half: halved, rounded");
    assert(dst[8 .. 12] == [0, 0, 0, 0], "transparent: nothing");
    foreach (x; 0 .. 256)
        foreach (a; 0 .. 256)
        {
            ubyte[4] one = [cast(ubyte) x, 0, 0, cast(ubyte) a], out_;
            premultiplyRgba(out_[], one[]);
            const want = cast(int) (x * a / 255.0 + 0.5);
            assert(out_[0] == want);
        }
}

/// Staged image copies, recorded together.
struct Uploads(B)
{
    private static struct Copy
    {
        VkImage image;
        VkImageLayout from;
        VkBuffer buffer;
        ulong offset;
        VkOffset2D at;
        VkExtent2D extent;
    }

    private FrameBuffers!B* buffers_;
    private DeviceMemory!B* memory_;
    private UniqueBuffer!Copy copies_;

    @disable this(this);

    /// Stages into `buffers`' space, flushing through `memory`; both must
    /// outlive this and not move.
    this(ref FrameBuffers!B buffers, ref DeviceMemory!B memory) @system
    {
        buffers_ = &buffers;
        memory_ = &memory;
    }

    /**
    Stages `pixels`, rows of `extent.width` texels of `texelBytes` each, for
    the region of `image` at `at`, which is in layout `from` when the copy is
    recorded. With `texels` `Texels.premultiply`, straight RGBA (`texelBytes`
    4) is premultiplied on its way into the buffer; with
    `Texels.premultiplyHalf`, premultiplied into half floats, for an image
    of four half-float channels.
    */
    VkExpected!() stage(uint slot, VkImage image, VkImageLayout from,
        scope const(ubyte)[] pixels, uint texelBytes, VkOffset2D at, VkExtent2D extent,
        Texels texels = Texels.asGiven) @system
    in (pixels.length == ulong(extent.width) * extent.height * texelBytes,
        "the pixels must fill the extent exactly")
    in (texels == Texels.asGiven || texelBytes == 4, "only RGBA is premultiplied")
    {
        // A copy's buffer offset must be a multiple of the texel size and of 4.
        const staged = stagedTexelBytes(texels, texelBytes);
        const alignment = staged % 4 == 0 ? staged : staged * 4;
        auto slice = buffers_.allocate(slot, pixels.length / texelBytes * staged, alignment);
        if (slice.hasError)
            return err!void(slice.error);
        final switch (texels)
        {
        case Texels.asGiven:
            slice.value.host[] = pixels[];
            break;
        case Texels.premultiply:
            premultiplyRgba(slice.value.host, pixels);
            break;
        case Texels.premultiplyHalf:
            premultiplyRgbaHalf(slice.value.host, pixels);
            break;
        }
        auto flushed = memory_.flush(slice.value.region);
        if (flushed.hasError)
            return flushed;
        copies_.put(Copy(image, from, slice.value.buffer, slice.value.offset, at, extent));
        return ok!VkResult();
    }

    /// The copies staged and not yet recorded.
    size_t pending() const => copies_.length;

    /// Forgets every staged copy unrecorded: the frame it was staged for
    /// was abandoned.
    void discard()
    {
        copies_.clear();
    }

    /// Records every staged copy into `commands`, then forgets them.
    void record(ref DeviceCommands device, VkCommandBuffer commands) @system
    {
        foreach (ref c; copies_[])
        {
            transition(device, commands, c.image, c.from,
                VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                c.from == VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED
                    ? VkPipelineStageFlagBits.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT
                    : VkPipelineStageFlagBits.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                0,
                VkPipelineStageFlagBits.VK_PIPELINE_STAGE_TRANSFER_BIT,
                VkAccessFlagBits.VK_ACCESS_TRANSFER_WRITE_BIT);
            VkBufferImageCopy region;
            region.bufferOffset = c.offset;
            region.imageSubresource = VkImageSubresourceLayers(
                aspectMask: VkImageAspectFlagBits.VK_IMAGE_ASPECT_COLOR_BIT,
                mipLevel: 0, baseArrayLayer: 0, layerCount: 1);
            region.imageOffset = VkOffset3D(c.at.x, c.at.y, 0);
            region.imageExtent = VkExtent3D(c.extent.width, c.extent.height, 1);
            device.cmdCopyBufferToImage(commands, c.buffer, c.image,
                VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
            transition(device, commands, c.image,
                VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                VkImageLayout.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                VkPipelineStageFlagBits.VK_PIPELINE_STAGE_TRANSFER_BIT,
                VkAccessFlagBits.VK_ACCESS_TRANSFER_WRITE_BIT,
                VkPipelineStageFlagBits.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                VkAccessFlagBits.VK_ACCESS_SHADER_READ_BIT);
        }
        copies_.clear();
    }
}

/// One image layout transition with its stages and accesses.
void transition(ref DeviceCommands device, VkCommandBuffer commands, VkImage image,
    VkImageLayout from, VkImageLayout to, VkPipelineStageFlags srcStage,
    VkAccessFlags srcAccess, VkPipelineStageFlags dstStage, VkAccessFlags dstAccess)
    @system nothrow @nogc
{
    auto barrier = vkInfo(VkImageMemoryBarrier(
        srcAccessMask: srcAccess,
        dstAccessMask: dstAccess,
        oldLayout: from,
        newLayout: to,
        srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
        dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
        image: image,
        subresourceRange: colourRange,
    ));
    device.cmdPipelineBarrier(commands, srcStage, dstStage, 0, 0, null, 0, null, 1, &barrier);
}

// ── the readback: an upload through the staging path, on a real driver ───────

version (unittest)
{
    import sparkles.ui_vulkan.resources : GpuBuffer, GpuImage;
    import sparkles.vulkan_wsi.testing : HeadlessSession, readbackEnabled,
        readbackSkipReason, succeeded;
}

@("ui_vulkan.upload.anImageReadsBackAsUploaded")
@system unittest
{
    // Here, not at module scope: the library does not depend on the runner
    // (build-graph BGV4).
    import sparkles.test_runner.skip : skipTest;

    // V1's gate: an image uploaded through the staging path, a patch staged
    // over it in the same frame, and the image read back byte for byte, with
    // the validation layer listening.
    if (!readbackEnabled)
        return skipTest(readbackSkipReason);

    enum uint width = 64, height = 48, patchW = 16, patchH = 8;
    enum VkOffset2D patchAt = VkOffset2D(5, 7);

    HeadlessSession session;
    session.open("ui-vulkan-upload");
    scope (success)
        session.close();
    auto device = &session.device;
    auto dev = &device.device;

    auto memory = DeviceMemory!DeviceMemoryBackend(
        DeviceMemoryBackend(device.instance, device.physicalDevice, *dev));
    FrameArena!DeviceMemoryBackend arena;
    succeeded(FrameArena!DeviceMemoryBackend.create(arena, memory, 2, 64 * 1024)
        .hasError ? VkResult.VK_ERROR_UNKNOWN : VkResult.VK_SUCCESS);
    FrameBuffers!DeviceMemoryBackend buffers;
    assert(!FrameBuffers!DeviceMemoryBackend.create(buffers, *dev, arena, 2,
        VkBufferUsageFlagBits.VK_BUFFER_USAGE_TRANSFER_SRC_BIT).hasError);
    auto uploads = Uploads!DeviceMemoryBackend(buffers, memory);

    GpuImage image;
    assert(!GpuImage.create(image, *dev, memory, VkFormat.VK_FORMAT_R8G8B8A8_UNORM,
        VkExtent2D(width, height),
        VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_DST_BIT
            | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_SRC_BIT
            | VkImageUsageFlagBits.VK_IMAGE_USAGE_SAMPLED_BIT).hasError);
    GpuBuffer readback;
    assert(!GpuBuffer.create(readback, *dev, memory, width * height * 4,
        VkBufferUsageFlagBits.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
        VkMemoryPropertyFlagBits.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT
            | VkMemoryPropertyFlagBits.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT).hasError);

    auto whole = new ubyte[width * height * 4];
    foreach (i, ref b; whole)
        b = cast(ubyte)(i * 7 + i / 251);
    auto patch = new ubyte[patchW * patchH * 4];
    foreach (i, ref b; patch)
        b = cast(ubyte)(255 - i);
    assert(!uploads.stage(0, image.handle, VkImageLayout.VK_IMAGE_LAYOUT_UNDEFINED, whole, 4,
        VkOffset2D(0, 0), VkExtent2D(width, height)).hasError);
    assert(!uploads.stage(0, image.handle, VkImageLayout.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        patch, 4, patchAt, VkExtent2D(patchW, patchH)).hasError);
    assert(uploads.pending == 2);

    // Record: the uploads, then a copy of the image into the readback buffer.
    auto poolInfo = vkInfo(VkCommandPoolCreateInfo(queueFamilyIndex: device.queueFamily));
    VkCommandPool pool;
    succeeded(dev.createCommandPool(dev.device, &poolInfo, null, &pool));
    auto allocInfo = vkInfo(VkCommandBufferAllocateInfo(commandPool: pool,
        level: VkCommandBufferLevel.VK_COMMAND_BUFFER_LEVEL_PRIMARY, commandBufferCount: 1));
    VkCommandBuffer commands;
    succeeded(dev.allocateCommandBuffers(dev.device, &allocInfo, &commands));
    auto begin = vkInfo(VkCommandBufferBeginInfo(
        flags: VkCommandBufferUsageFlagBits.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
    succeeded(dev.beginCommandBuffer(commands, &begin));
    uploads.record(*dev, commands);
    assert(uploads.pending == 0);
    transition(*dev, commands, image.handle,
        VkImageLayout.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
        VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
        VkPipelineStageFlagBits.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0,
        VkPipelineStageFlagBits.VK_PIPELINE_STAGE_TRANSFER_BIT,
        VkAccessFlagBits.VK_ACCESS_TRANSFER_READ_BIT);
    VkBufferImageCopy out_;
    out_.imageSubresource = VkImageSubresourceLayers(
        aspectMask: VkImageAspectFlagBits.VK_IMAGE_ASPECT_COLOR_BIT,
        mipLevel: 0, baseArrayLayer: 0, layerCount: 1);
    out_.imageExtent = VkExtent3D(width, height, 1);
    dev.cmdCopyImageToBuffer(commands, image.handle,
        VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, readback.handle, 1, &out_);
    succeeded(dev.endCommandBuffer(commands));

    auto fenceInfo = vkInfo(VkFenceCreateInfo());
    VkFence fence;
    succeeded(dev.createFence(dev.device, &fenceInfo, null, &fence));
    auto submit = vkInfo(VkSubmitInfo(commandBufferCount: 1, pCommandBuffers: &commands));
    succeeded(dev.queueSubmit(device.queue, 1, &submit, fence));
    succeeded(dev.waitForFences(dev.device, 1, &fence, VK_TRUE, ulong.max));

    // The patch over the whole, byte for byte.
    auto expected = whole.dup;
    foreach (y; 0 .. patchH)
        foreach (x; 0 .. patchW)
        {
            const dst = ((patchAt.y + y) * width + patchAt.x + x) * 4;
            const src = (y * patchW + x) * 4;
            expected[dst .. dst + 4] = patch[src .. src + 4];
        }
    assert(readback.region.host == expected, "the image did not read back as uploaded");

    dev.destroyFence(dev.device, fence, null);
    dev.destroyCommandPool(dev.device, pool, null);
    readback.destroy(*dev, memory);
    image.destroy(*dev, memory);
    buffers.destroy();
    arena.destroy();
    memory.destroy();
}
