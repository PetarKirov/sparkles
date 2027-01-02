/**
The reference canvas: frames of a recording replayed through
`sparkles:ui-vulkan` on a headless device, each read back, and handed over as
the canvas lowered it.
*/
module sparkles.rhi_oracle.canvas;

import std.exception : enforce;

import sparkles.rhi.format : Format;
import sparkles.rhi_oracle.frames;
import sparkles.ui_vulkan.canvas;
import sparkles.ui_vulkan.pipelines : DeviceFacts;
import sparkles.ui_vulkan.recorder;
import sparkles.ui_vulkan.resources : GpuBuffer, GpuImage;
import sparkles.ui_vulkan.text_rendering : Loupe;
import sparkles.ui_vulkan.upload : premultiplyRgba, premultiplyRgbaHalf, Texels;
import sparkles.vulkan;
import sparkles.vulkan_wsi;

/// ditto
final class ReferenceCanvas
{
    private VulkanDevice device;
    private DeviceMemory!DeviceMemoryBackend memory;
    private VulkanCanvas!DeviceMemoryBackend canvas;
    private CanvasReplay replay;
    private Loupe[] loupes; // of each frame
    private Tap tap;
    private VkCommandPool pool;
    private VkCommandBuffer commands;
    private VkFence fence;
    private GpuImage target;
    private GpuBuffer back;
    private VkFormat format;
    private VkExtent2D extent;
    private uint slot;

    /// Over `recording`, unpacked, on the driver the loader finds; null where
    /// there is none.
    static ReferenceCanvas open(const(ubyte)[] recording)
    {
        auto made = new ReferenceCanvas;
        ContextRequest request = { applicationName: "rhi-oracle", apiVersion: apiVersion13 };
        if (VulkanDevice.createHeadless(made.device, request).hasError)
            return null;
        made.start(recording);
        return made;
    }

    /// The GPU's name.
    string deviceName() => device.deviceName;

    private void start(const(ubyte)[] recording)
    {
        auto dev = &device.device;
        memory = typeof(memory)(DeviceMemoryBackend(device.instance, device.physicalDevice, *dev));
        loupes = loupesOf(recording);
        replay = CanvasReplay(recording);
        enforce(!canvas.create(canvas, *dev, memory, DeviceFacts.of(device), replay.config, null).hasError,
            "no reference canvas");
        tap = new Tap;
        canvas.frameTap(tap);
        auto poolInfo = vkInfo(VkCommandPoolCreateInfo(
            flags: VkCommandPoolCreateFlagBits.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            queueFamilyIndex: device.queueFamily));
        check(dev.createCommandPool(dev.device, &poolInfo, null, &pool));
        auto allocation = vkInfo(VkCommandBufferAllocateInfo(commandPool: pool,
            level: VkCommandBufferLevel.VK_COMMAND_BUFFER_LEVEL_PRIMARY, commandBufferCount: 1));
        check(dev.allocateCommandBuffers(dev.device, &allocation, &commands));
        auto fenceInfo = vkInfo(VkFenceCreateInfo());
        check(dev.createFence(dev.device, &fenceInfo, null, &fence));
    }

    /**
    Draws the next frame of the recording; false at its end. `pixels` are the
    drawn corner's texels as the target holds them, until the next frame.
    */
    bool next(out Frame frame, out const(ubyte)[] pixels)
    {
        FrameRecord record;
        if (!replay.nextFrame(canvas, record))
            return false;
        auto dev = &device.device;
        // The loupe needs transfers both ways, where the application had them.
        const usage = record.usage | VkImageUsageFlagBits.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
            | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        if (target.handle is null || record.format != format || record.extent != extent)
        {
            dropTarget();
            format = record.format;
            extent = record.extent;
            with (VkMemoryPropertyFlagBits)
                enforce(!GpuImage.create(target, *dev, memory, format, extent, usage).hasError
                    && !GpuBuffer.create(back, *dev, memory, extent.width * extent.height * 4,
                        VkBufferUsageFlagBits.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT).hasError,
                    "no reference target");
        }
        check(dev.resetCommandBuffer(commands, 0));
        auto begin = vkInfo(VkCommandBufferBeginInfo(
            flags: VkCommandBufferUsageFlagBits.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
        check(dev.beginCommandBuffer(commands, &begin));
        CanvasTarget onto = { image: target.handle, view: target.view, format: format, extent: extent, usage: usage,
            turn: record.turn, transparent: record.transparent, drawn: record.drawn,
            finalLayout: VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL };
        canvas.beginFrame(onto, commands, slot, record.metrics, record.ground);
        replay.frameCalls(canvas);
        enforce(!canvas.endFrame().hasError, "the reference canvas did not end its frame");
        slot = (slot + 1) % replay.config.frameSlots;

        const width = record.drawn.width ? record.drawn.width : extent.width;
        const height = record.drawn.height ? record.drawn.height : extent.height;
        VkBufferImageCopy corner = { imageExtent: VkExtent3D(width, height, 1) };
        corner.imageSubresource.aspectMask = VkImageAspectFlagBits.VK_IMAGE_ASPECT_COLOR_BIT;
        corner.imageSubresource.layerCount = 1;
        dev.cmdCopyImageToBuffer(commands, target.handle, VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
            back.handle, 1, &corner);
        check(dev.endCommandBuffer(commands));
        auto submission = vkInfo(VkSubmitInfo(commandBufferCount: 1, pCommandBuffers: &commands));
        check(dev.queueSubmit(device.queue, 1, &submission, fence));
        check(dev.waitForFences(dev.device, 1, &fence, VK_TRUE, ulong.max));
        check(dev.resetFences(dev.device, 1, &fence));

        frame = tap.take();
        frame.loupe = loupes[record.frame];
        if (!(record.usage & VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_DST_BIT))
            frame.loupe.shown = false; // as the canvas decides
        // From the target's origin, not the frame's.
        frame.loupe.sourceX += record.metrics.originX;
        frame.loupe.sourceY += record.metrics.originY;
        frame.loupe.x += record.metrics.originX;
        frame.loupe.y += record.metrics.originY;
        pixels = back.region.host[0 .. size_t(width) * height * 4];
        return true;
    }

    /// Destroys all it made.
    void destroy()
    {
        auto dev = &device.device;
        dropTarget();
        canvas.destroy();
        dev.destroyFence(dev.device, fence, null);
        dev.destroyCommandPool(dev.device, pool, null);
        memory.destroy();
        device.destroy();
    }

    private void dropTarget()
    {
        if (target.handle is null)
            return;
        canvas.releaseTargets();
        target.destroy(device.device, memory);
        back.destroy(device.device, memory);
    }
}

/// The loupe each frame of `recording` ends with: the last one set, which the
/// frame tap does not tell.
private Loupe[] loupesOf(const(ubyte)[] recording)
{
    import std.bitmanip : littleEndianToNative;

    // Record by record (`sparkles.ui_vulkan.recorder`'s format): a reader would
    // read the fonts once more.
    const RecordingReader none;
    Loupe[] all;
    Loupe now;
    for (auto rest = recording[16 .. $]; rest.length != 0;)
    {
        const kind = cast(RecordKind) rest[0];
        const length = littleEndianToNative!uint(rest[1 .. 5][0 .. 4]);
        auto payload = rest[5 .. 5 + length];
        rest = rest[5 + length .. $];
        if (kind == RecordKind.endFrame)
            all ~= now;
        else if (kind == RecordKind.call && callName(decodeValue!ushort(payload, none)) == "loupe")
            now = decodeValue!Loupe(payload, none);
    }
    return all;
}

/// Keeps what the canvas lowers a frame to.
private final class Tap : FrameTap
{
    Frame frame_;

    Frame take()
    {
        auto taken = frame_;
        frame_ = Frame.init;
        return taken;
    }

    override void upload(TapTexture which, uint index, uint textureWidth, uint textureHeight, uint x, uint y,
        uint width, uint height, uint, Texels texels, scope const(ubyte)[] data) @system
    {
        Upload u = { which: which, index: index, textureWidth: textureWidth, textureHeight: textureHeight, x: x,
            y: y, width: width, height: height };
        ubyte[] bytes;
        final switch (texels) // as the canvas stages them
        {
        case Texels.asGiven:
            bytes = data.dup;
            break;
        case Texels.premultiply:
            bytes = new ubyte[data.length];
            premultiplyRgba(bytes, data);
            break;
        case Texels.premultiplyHalf:
            bytes = new ubyte[data.length * 2];
            premultiplyRgbaHalf(bytes, data);
            break;
        }
        u.bytes = bytes;
        final switch (which)
        {
        case TapTexture.coveragePage:
            u.format = Format.r8Unorm;
            break;
        case TapTexture.colourPage:
            u.format = Format.rgba8Unorm;
            break;
        case TapTexture.image:
            u.format = texels == Texels.premultiplyHalf ? Format.rgba16Float : Format.rgba8Unorm;
            break;
        case TapTexture.geometry:
            enforce(false, "no recorded frame draws glyphs from their geometry");
        }
        frame_.uploads ~= u;
    }

    override void frame(in LoweredFrame f) @system
    {
        frame_.format = formatOf(f.format);
        frame_.width = f.extent.width;
        frame_.height = f.extent.height;
        frame_.drawnWidth = f.drawn.width ? f.drawn.width : f.extent.width;
        frame_.drawnHeight = f.drawn.height ? f.drawn.height : f.extent.height;
        if (f.transparent)
            frame_.clear = 0;
        else
            frame_.clear = [f.ground.r / 255.0f, f.ground.g / 255.0f, f.ground.b / 255.0f, 1];
        frame_.view = f.view;
        frame_.records = f.instances.dup;
        frame_.runs = f.runs.dup;
        foreach (ref run; f.runs)
            enforce(!(run.images.coveragePage & f.directCoverageFlag),
                "no recorded frame draws glyphs from their geometry");
    }
}

private Format formatOf(VkFormat format)
{
    with (VkFormat) switch (format)
    {
    case VK_FORMAT_B8G8R8A8_UNORM:
        return Format.bgra8Unorm;
    case VK_FORMAT_B8G8R8A8_SRGB:
        return Format.bgra8Srgb;
    case VK_FORMAT_R8G8B8A8_UNORM:
        return Format.rgba8Unorm;
    case VK_FORMAT_R8G8B8A8_SRGB:
        return Format.rgba8Srgb;
    default:
        throw new Exception("no recorded target has this format");
    }
}

private void check(VkResult result)
{
    import std.conv : text;

    enforce(result == VkResult.VK_SUCCESS, text("the reference canvas's device: ", result));
}
