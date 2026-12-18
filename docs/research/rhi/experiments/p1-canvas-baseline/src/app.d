/**
P1's second baseline: what one quad costs the CPU on today's `sparkles:ui-vulkan`
canvas, in the scenario `../p1-nga-port`'s benchmark draws with the RHI.

One frame is N solid 8×8-pixel quads, each a different colour, tiled over a
1024×1024 `rgba8` target. The canvas batches them into instanced runs, so N
quads are not N draws here: that is the point of comparison, not a flaw in it.
"Record" is the CPU time from `beginFrame` to `endFrame` (the canvas's whole
recording, its instance uploads included); "submit+wait" is ending the command
buffer, submitting it and waiting for its fence. Each N runs two warm-up frames
and then nine measured ones, and the median is reported.

The device is opened without the validation layer, which would dominate the
CPU time; `run.sh` selects the driver.
*/
module app;

import core.time : MonoTime, Duration;
import std.algorithm : sort;
import std.stdio : writefln, stderr;

import sparkles.base.term_color : RgbColor;
import sparkles.ui.image : ImageRegistry;
import sparkles.ui_vulkan.canvas;
import sparkles.ui_vulkan.painter : FrameMetrics, rgba;
import sparkles.ui_vulkan.pipelines : DeviceFacts;
import sparkles.ui_vulkan.resources : GpuImage;
import sparkles.vulkan;
import sparkles.vulkan_wsi;

alias Canvas = VulkanCanvas!DeviceMemoryBackend;

enum uint side = 1024;
enum uint quad = 8;
enum warmUp = 2;
enum measured = 9;

void check(VkResult r, string what)
{
    if (r != VkResult.VK_SUCCESS)
    {
        stderr.writefln("%s failed: %s", what, r);
        assert(0);
    }
}

double medianNs(Duration[] samples)
{
    sort(samples);
    return cast(double) samples[$ / 2].total!"nsecs";
}

void main(string[] args)
{
    VulkanDevice device;
    auto made = VulkanDevice.createHeadless(device, ContextRequest(
        applicationName: "rhi-p1-canvas-baseline", apiVersion: apiVersion13, validation: false));
    if (made.hasError)
    {
        stderr.writefln("no headless Vulkan device: %s", made.error.diagnostic[]);
        return;
    }
    auto dev = &device.device;

    auto memory = DeviceMemory!DeviceMemoryBackend(
        DeviceMemoryBackend(device.instance, device.physicalDevice, *dev));
    auto facts = DeviceFacts.of(device);
    ImageRegistry images;
    Canvas canvas;
    const created = Canvas.create(canvas, *dev, memory, facts, CanvasConfig.init, &images);
    assert(!created.hasError, "the canvas was not created");

    const format = VkFormat.VK_FORMAT_R8G8B8A8_UNORM;
    const extent = VkExtent2D(side, side);
    const usage = VkImageUsageFlagBits.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
        | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    GpuImage target;
    assert(!GpuImage.create(target, *dev, memory, format, extent, usage).hasError);

    VkCommandPool pool;
    auto poolInfo = vkInfo(VkCommandPoolCreateInfo(
        flags: VkCommandPoolCreateFlagBits.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
        queueFamilyIndex: device.queueFamily));
    check(dev.createCommandPool(dev.device, &poolInfo, null, &pool), "vkCreateCommandPool");
    VkCommandBuffer cmd;
    auto allocInfo = vkInfo(VkCommandBufferAllocateInfo(commandPool: pool,
        level: VkCommandBufferLevel.VK_COMMAND_BUFFER_LEVEL_PRIMARY, commandBufferCount: 1));
    check(dev.allocateCommandBuffers(dev.device, &allocInfo, &cmd), "vkAllocateCommandBuffers");
    VkFence fence;
    auto fenceInfo = vkInfo(VkFenceCreateInfo());
    check(dev.createFence(dev.device, &fenceInfo, null, &fence), "vkCreateFence");

    // The same physical device name the RHI bench prints, so result files pair up.
    writefln("device: %s", fromStringz(device.properties.deviceName.ptr));
    writefln("%-8s %14s %12s %16s", "quads", "record ns/q", "record ms", "submit+wait ms");

    const metrics = FrameMetrics(cellW: 1, cellH: 1);
    enum perRow = side / quad;
    uint slot;
    foreach (n; [1_000, 10_000, 100_000])
    {
        Duration[measured] record, finish;
        foreach (i; 0 .. warmUp + measured)
        {
            check(dev.resetCommandBuffer(cmd, 0), "vkResetCommandBuffer");
            auto begin = vkInfo(VkCommandBufferBeginInfo(
                flags: VkCommandBufferUsageFlagBits.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
            check(dev.beginCommandBuffer(cmd, &begin), "vkBeginCommandBuffer");

            const t0 = MonoTime.currTime;
            canvas.beginFrame(CanvasTarget(image: target.handle, view: target.view,
                format: format, extent: extent, usage: usage,
                finalLayout: VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL),
                cmd, slot, metrics, RgbColor(0, 0, 0));
            foreach (q; 0 .. n)
            {
                const cell = q % (perRow * perRow);
                const colour = RgbColor(cast(ubyte) q, cast(ubyte)(q >> 8), cast(ubyte)(q >> 16));
                canvas.fillPx((cell % perRow) * quad, (cell / perRow) * quad, quad, quad,
                    rgba(colour, 255));
            }
            const ended = canvas.endFrame();
            const t1 = MonoTime.currTime;
            assert(!ended.hasError, "endFrame failed");

            check(dev.endCommandBuffer(cmd), "vkEndCommandBuffer");
            auto submit = vkInfo(VkSubmitInfo(commandBufferCount: 1, pCommandBuffers: &cmd));
            check(dev.queueSubmit(device.queue, 1, &submit, fence), "vkQueueSubmit");
            check(dev.waitForFences(dev.device, 1, &fence, VK_TRUE, ulong.max), "vkWaitForFences");
            check(dev.resetFences(dev.device, 1, &fence), "vkResetFences");
            const t2 = MonoTime.currTime;
            slot = (slot + 1) % 2;

            if (i >= warmUp)
            {
                record[i - warmUp] = t1 - t0;
                finish[i - warmUp] = t2 - t1;
            }
        }
        const rec = medianNs(record[]);
        writefln("%-8d %14.1f %12.3f %16.3f", n, rec / n, rec / 1e6, medianNs(finish[]) / 1e6);
    }

    check(dev.deviceWaitIdle(dev.device), "vkDeviceWaitIdle");
    canvas.destroy();
    dev.destroyFence(dev.device, fence, null);
    dev.destroyCommandPool(dev.device, pool, null);
    target.destroy(*dev, memory);
    memory.destroy();
    device.destroy();
}

private const(char)[] fromStringz(const(char)* p)
{
    size_t n;
    while (p[n] != 0)
        ++n;
    return p[0 .. n];
}
