/**
`p2-synthetic`: the canvas features no recorded application reaches —
erasing outside a rounded window, an image turned by a linear map, arrows,
bordered and translucent rounded boxes, shadows, text and an emoji on an
sRGB target and on a transparent one — drawn on a headless canvas with the
recorder on (`SPARKLES_UI_VULKAN_RECORD`), so they are recorded, replayed
and painted like the applications' frames.

---
SPARKLES_UI_VULKAN_RECORD=DIR p2-synthetic
---
*/
module synthetic;

import std.file : read;
import std.math : PI;
import std.path : buildPath;
import std.process : environment;
import std.stdio : stderr, writeln;

import sparkles.base.term_color : RgbColor;
import sparkles.shaders : v4;
import sparkles.ui.geometry : Point, Rect, Size;
import sparkles.ui.image : ImageRegistry;
import sparkles.ui.style : BorderStyle, Visual;
import sparkles.ui_vulkan.canvas;
import sparkles.ui_vulkan.painter : FaceStyle, FrameMetrics, rgba, rotationMap, TextMetrics;
import sparkles.ui_vulkan.pipelines : DeviceFacts;
import sparkles.ui_vulkan.resources : GpuImage;
import sparkles.vulkan;
import sparkles.vulkan_wsi;

alias Canvas = VulkanCanvas!DeviceMemoryBackend;

void check(VkResult r, string what)
{
    if (r != VkResult.VK_SUCCESS)
        throw new Exception(what);
}

int main()
{
    VulkanDevice device;
    if (VulkanDevice.createHeadless(device, ContextRequest(applicationName: "p2-synthetic",
            apiVersion: apiVersion13)).hasError)
    {
        stderr.writeln("no headless Vulkan device");
        return 1;
    }
    auto dev = &device.device;
    auto memory = DeviceMemory!DeviceMemoryBackend(
        DeviceMemoryBackend(device.instance, device.physicalDevice, *dev));
    ImageRegistry images;
    Canvas canvas;
    if (Canvas.create(canvas, *dev, memory, DeviceFacts.of(device), CanvasConfig.init, &images).hasError)
        throw new Exception("no canvas");

    const fonts = environment["SPARKLES_FONTS_PATH"];
    auto mono = cast(const(ubyte)[]) read(buildPath(fonts, "DejaVuSansMono.ttf"));
    auto emoji = cast(const(ubyte)[]) read(buildPath(fonts, "NotoColorEmoji.ttf"));
    const(ubyte)[][FaceStyle.max + 1] faces;
    faces[FaceStyle.regular] = mono;
    import sparkles.font : Ppem;
    FallbackFace[1] fallbacks = [FallbackFace(emoji, Ppem.fromInteger(18).value)];
    if (!canvas.cellFont(faces, Ppem.fromInteger(18).value, TextMetrics(present: true, ascent: 15,
            underlineY: 17, underlineHeight: 1, strikeY: 9), fallbacks[]))
        throw new Exception("no cell font");

    // A 24 × 24 picture: a gradient with a translucent band, for filtering.
    auto pixels = new ubyte[24 * 24 * 4];
    foreach (y; 0 .. 24)
        foreach (x; 0 .. 24)
        {
            const i = (y * 24 + x) * 4;
            pixels[i] = cast(ubyte)(x * 10);
            pixels[i + 1] = cast(ubyte)(y * 10);
            pixels[i + 2] = cast(ubyte)(255 - x * 5);
            pixels[i + 3] = y > 8 && y < 14 ? 128 : 255;
        }
    const picture = images.register(pixels, Size(24, 24));

    VkCommandPool pool;
    auto poolInfo = vkInfo(VkCommandPoolCreateInfo(
        flags: VkCommandPoolCreateFlagBits.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
        queueFamilyIndex: device.queueFamily));
    check(dev.createCommandPool(dev.device, &poolInfo, null, &pool), "pool");
    VkCommandBuffer cmd;
    auto allocInfo = vkInfo(VkCommandBufferAllocateInfo(commandPool: pool,
        level: VkCommandBufferLevel.VK_COMMAND_BUFFER_LEVEL_PRIMARY, commandBufferCount: 1));
    check(dev.allocateCommandBuffers(dev.device, &allocInfo, &cmd), "buffer");
    VkFence fence;
    auto fenceInfo = vkInfo(VkFenceCreateInfo());
    check(dev.createFence(dev.device, &fenceInfo, null, &fence), "fence");

    const usage = VkImageUsageFlagBits.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
        | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    // Frames 0–1 on a transparent B8G8R8A8_UNORM target, 2–3 on an sRGB one.
    foreach (frame; 0 .. 4)
    {
        const srgb = frame >= 2;
        const format = srgb ? VkFormat.VK_FORMAT_R8G8B8A8_SRGB : VkFormat.VK_FORMAT_B8G8R8A8_UNORM;
        GpuImage target;
        check(GpuImage.create(target, *dev, memory, format, VkExtent2D(320, 200), usage).hasError
            ? VkResult.VK_ERROR_UNKNOWN : VkResult.VK_SUCCESS, "target");
        check(dev.resetCommandBuffer(cmd, 0), "reset");
        auto begin = vkInfo(VkCommandBufferBeginInfo(
            flags: VkCommandBufferUsageFlagBits.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
        check(dev.beginCommandBuffer(cmd, &begin), "begin");
        canvas.beginFrame(CanvasTarget(image: target.handle, view: target.view, format: format,
            extent: VkExtent2D(320, 200), usage: usage, transparent: !srgb,
            finalLayout: VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL),
            cmd, frame % 2, FrameMetrics(cellW: 11, cellH: 22), RgbColor(30, 34, 48));
        canvas.fillPx(0, 0, 320, 200, v4(0.12f, 0.13f, 0.19f, 1));
        canvas.shadowPx(20, 20, 120, 70, 10, 14, 2, v4(0, 0, 0, 0.6f), 3, 5);
        canvas.roundedPx(20, 20, 120, 70, 10, v4(0.25f, 0.45f, 0.85f, 0.9f));
        Visual chrome;
        chrome.hasBg = true;
        chrome.bg = RgbColor(200, 120, 40);
        chrome.borderRadius = 8;
        chrome.border.style = BorderStyle.solid;
        chrome.border.width.top = chrome.border.width.right = 2;
        chrome.border.width.bottom = chrome.border.width.left = 2;
        chrome.border.color = RgbColor(250, 240, 220);
        chrome.arrow = true;
        canvas.fillRect(Rect(17, 1, 9, 2), chrome);
        canvas.imageMappedPx(picture, 160, 110, 48, 48, rotationMap(PI / 7 + frame * 0.2), 0, 0, 24, 24, 0.9f);
        canvas.imageSourcePx(picture, 240, 110, 64, 64, 4, 4, 16, 16);
        canvas.outlinePx(230, 100, 84, 84, v4(1, 1, 1, 0.5f));
        canvas.textRun(Point(1, 5), "glyphs on sRGB ✨ \U0001F680", Visual(fg: RgbColor(240, 240, 240)));
        canvas.textRun(Point(1, 6), "translucent", Visual(fg: RgbColor(255, 200, 0), fgAlpha: 140));
        canvas.eraseOutsidePx(4, 4, 312, 192, 18 + frame);
        check(canvas.endFrame().hasError ? VkResult.VK_ERROR_UNKNOWN : VkResult.VK_SUCCESS, "endFrame");
        check(dev.endCommandBuffer(cmd), "end");
        auto submit = vkInfo(VkSubmitInfo(commandBufferCount: 1, pCommandBuffers: &cmd));
        check(dev.queueSubmit(device.queue, 1, &submit, fence), "submit");
        check(dev.waitForFences(dev.device, 1, &fence, VK_TRUE, ulong.max), "wait");
        check(dev.resetFences(dev.device, 1, &fence), "resetFences");
        canvas.releaseTargets();
        target.destroy(*dev, memory);
    }
    check(dev.deviceWaitIdle(dev.device), "idle");
    canvas.destroy();
    dev.destroyFence(dev.device, fence, null);
    dev.destroyCommandPool(dev.device, pool, null);
    memory.destroy();
    device.destroy();
    writeln("4 frames drawn");
    return 0;
}
