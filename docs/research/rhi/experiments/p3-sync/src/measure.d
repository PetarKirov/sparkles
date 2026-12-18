/**
What the model loses, measured on the GPU with timestamps.

$(UL
$(LI `placement`: a long pass B that is independent of a short producer A
    and its consumer C. With one global barrier the consumer waits for B as
    well; a split barrier (`VkEvent`, what the blog's `gpuSignalAfter` /
    `gpuWaitBefore` would map to) or a second queue lets C overlap B.)
$(LI `overhead`: the cost of one synchronization point between tiny dispatches:
    a global barrier, an event pair, a submission boundary.)
$(LI `layouts`: render then sample with every image in `GENERAL` (the API)
    against `COLOR_ATTACHMENT_OPTIMAL` → `SHADER_READ_ONLY_OPTIMAL` (raw
    Vulkan on the same image), with constant and noisy content. Run it again
    with `NGA_NO_UNIFIED_IMAGE_LAYOUTS=1` to see the driver without
    `VK_KHR_unified_image_layouts`.))

Every number is the median over `rounds`, after one warm-up round.
*/
module measure;

import core.stdc.string : memcpy;
import std.algorithm : sort;
import std.stdio : stdout, writefln, writeln;

import sparkles.vulkan.vulkan_c;

import nga;
import nga.vulkan.commands : vk;
import nga.vulkan.state : st, TextureDescriptorHeapState, TextureState;
import harness;

int runMeasure(ref Ctx c, string what, uint rounds)
{
    c.track.enabled = false; // the measurements are not checked, only timed
    if (c.caps.timestampPeriodNs == 0)
    {
        writeln("SKIP: no timestamps on this queue");
        return 0;
    }
    switch (what)
    {
    case "placement": placement(c, rounds); return 0;
    case "overhead": overhead(c, rounds); return 0;
    case "layouts": layouts(c, rounds); return 0;
    default:
        writeln("measure what? placement | overhead | layouts");
        return 2;
    }
}

private double median(double[] values)
{
    sort(values);
    return values.length % 2 ? values[$ / 2] : (values[$ / 2 - 1] + values[$ / 2]) / 2;
}

private double toMs(ref Ctx c, ulong ticks) => ticks * c.caps.timestampPeriodNs / 1e6;

// ---------------------------------------------------------------------------
// Barrier placement

private VkEvent createEvent(ref Ctx c)
{
    VkEventCreateInfo info = {
        sType: VK_STRUCTURE_TYPE_EVENT_CREATE_INFO,
        flags: VK_EVENT_CREATE_DEVICE_ONLY_BIT,
    };
    VkEvent event;
    const result = vk.createEvent(st(c.device).device, &info, null, &event);
    assert(result == VK_SUCCESS);
    return event;
}

private VkMemoryBarrier2 computeToCompute()
{
    VkMemoryBarrier2 b = {
        sType: VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
        srcStageMask: VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        srcAccessMask: VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
        dstStageMask: VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        dstAccessMask: VK_ACCESS_2_SHADER_STORAGE_READ_BIT,
    };
    return b;
}

/// The signal half of a split barrier: `vkCmdSetEvent2` after the producer.
void signalAfter(CommandBuffer* cb, VkEvent event)
{
    auto b = computeToCompute();
    VkDependencyInfo dependency = { sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO, memoryBarrierCount: 1, pMemoryBarriers: &b };
    vk.cmdSetEvent2(st(cb).commandBuffer, event, &dependency);
}

/// The wait half: `vkCmdWaitEvents2` before the consumer.
void waitBefore(CommandBuffer* cb, VkEvent event)
{
    auto b = computeToCompute();
    VkDependencyInfo dependency = { sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO, memoryBarrierCount: 1, pMemoryBarriers: &b };
    vk.cmdWaitEvents2(st(cb).commandBuffer, 1, &event, &dependency);
}

private void resetEvent(CommandBuffer* cb, VkEvent event)
{
    vk.cmdResetEvent2(st(cb).commandBuffer, event, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
}

/// A pass of `groupCount` workgroups of 64 threads, each looping `work` times.
private void pass(ref Ctx c, CommandBuffer* cb, Buffer dst, uint groupCount, uint work, uint seed)
{
    fillCmd(c, cb, dst, groupCount * 64, seed, work);
}

private void placement(ref Ctx c, uint rounds)
{
    // A few workgroups each, so that passes can share the GPU; B is four
    // times as long as A and C. Calibrated once for A ≈ 1 ms.
    const uint g = 16;
    uint work = calibrate(c, g, 1.0);
    writefln("## placement: %s workgroups per pass; A and C %s trips, B %s trips", g, work, work * 4);
    auto a = c.x, b = c.z, cOut = c.y;
    VkEvent event = createEvent(c);
    scope (exit) vk.destroyEvent(st(c.device).device, event, null);

    static immutable string[] variants = ["serial", "afterBoth", "splitEvent", "computeQueue", "noBarrier"];
    writefln("%-14s %10s %10s", "variant", "GPU ms", "vs serial");
    double serialMs = 0;
    foreach (variant; variants)
    {
        if (variant == "computeQueue" && !c.computePool)
        {
            writefln("%-14s %10s", variant, "n/a");
            continue;
        }
        double[] samples;
        foreach (round; 0 .. rounds + 1)
        {
            ulong t0, t1, q0, q1;
            auto cb = begin(c);
            resetEvent(cb, event);
            barrier(cb, Stage.allCommands, Access.shaderWrite, Stage.allCommands, Access.shaderWrite);
            writeTimestamp(cb, &t0, Stage.none);
            // A: the producer. Bump the seed per round so nothing is cached.
            pass(c, cb, a, g, work, round);
            final switch (variant)
            {
            case "serial":
                barrier(cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
                pass(c, cb, b, g, work * 4, round);
                barrier(cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
                break;
            case "afterBoth":
                pass(c, cb, b, g, work * 4, round);
                barrier(cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
                break;
            case "splitEvent":
                signalAfter(cb, event);
                pass(c, cb, b, g, work * 4, round);
                waitBefore(cb, event);
                break;
            case "computeQueue":
                barrier(cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
                break;
            case "noBarrier":
                pass(c, cb, b, g, work * 4, round);
                break;
            }
            // C: reads A's output (as long as A).
            copyCmd(c, cb, a, cOut, g * 64, work);
            writeTimestamp(cb, &t1, Stage.allCommands);
            if (variant == "computeQueue")
            {
                auto qb = begin(c, true);
                writeTimestamp(qb, &q0, Stage.none);
                pass(c, qb, b, g, work * 4, round);
                writeTimestamp(qb, &q1, Stage.allCommands);
                submitCompute(c, qb);
            }
            submitOnly(c, cb);
            finish(c);
            ulong start = t0, end = t1; // `finish` read the timestamps
            if (variant == "computeQueue")
            {
                if (q0 < start) start = q0;
                if (q1 > end) end = q1;
            }
            if (round)
                samples ~= toMs(c, end - start);
        }
        const ms = median(samples);
        if (variant == "serial") serialMs = ms;
        writefln("%-14s %10.3f %9.0f%%", variant, ms, 100 * ms / serialMs);
        stdout.flush();
    }
}

/// The delay-loop trip count for which one `groups`-workgroup pass takes
/// about `targetMs` of GPU time.
private uint calibrate(ref Ctx c, uint groupCount, double targetMs)
{
    uint work = 1000;
    foreach (step; 0 .. 8)
    {
        ulong t0, t1;
        auto cb = begin(c);
        writeTimestamp(cb, &t0, Stage.none);
        pass(c, cb, c.x, groupCount, work, step);
        writeTimestamp(cb, &t1, Stage.allCommands);
        submitWait(c, cb);
        const ms = toMs(c, t1 - t0);
        if (ms > 0.8 * targetMs && ms < 1.25 * targetMs)
            break;
        work = cast(uint)(work * targetMs / (ms > 1e-3 ? ms : 1e-3));
        if (work > (1u << 30)) work = 1u << 30;
        if (work < 16) work = 16;
    }
    return work;
}

// ---------------------------------------------------------------------------
// The cost of one synchronization point

private void overhead(ref Ctx c, uint rounds)
{
    enum uint k = 200; // dispatches per command buffer
    VkEvent[k] events;
    foreach (ref e; events) e = createEvent(c);
    scope (exit) foreach (e; events) vk.destroyEvent(st(c.device).device, e, null);
    writefln("## overhead: %s one-workgroup dispatches, a dependency between each pair", k);
    writefln("%-12s %10s %14s", "variant", "GPU ms", "µs per sync");
    double noneMs = 0;
    static immutable string[] variants = ["none", "barrier", "event", "submission"];
    foreach (variant; variants)
    {
        double[] samples;
        foreach (round; 0 .. rounds + 1)
        {
            ulong t0, t1;
            ulong[k] s0, s1;
            if (variant == "submission")
            {
                // One command buffer per dispatch, each waiting on the previous
                // submission's timeline point; GPU time from first to last.
                TimelinePoint previous;
                foreach (i; 0 .. k)
                {
                    auto cb = begin(c);
                    writeTimestamp(cb, &s0[i], Stage.none);
                    pass(c, cb, Buffer(c.z.gpu + i * 64, c.z.cpu + i * 64, 64), 1, 0, round);
                    writeTimestamp(cb, &s1[i], Stage.allCommands);
                    previous = submitOnly(c, cb, i ? (&previous)[0 .. 1] : null);
                }
                finish(c);
                t0 = s0[0];
                t1 = s1[k - 1];
            }
            else
            {
                auto cb = begin(c);
                if (variant == "event")
                    foreach (e; events) resetEvent(cb, e);
                barrier(cb, Stage.allCommands, Access.shaderWrite, Stage.allCommands, Access.shaderWrite);
                writeTimestamp(cb, &t0, Stage.none);
                foreach (i; 0 .. k)
                {
                    if (i && variant == "barrier")
                        barrier(cb, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
                    if (i && variant == "event")
                        waitBefore(cb, events[i - 1]);
                    pass(c, cb, Buffer(c.z.gpu + i * 64, c.z.cpu + i * 64, 64), 1, 0, round);
                    if (variant == "event")
                        signalAfter(cb, events[i]);
                }
                writeTimestamp(cb, &t1, Stage.allCommands);
                submitWait(c, cb);
            }
            if (round)
                samples ~= toMs(c, t1 - t0);
        }
        const ms = median(samples);
        if (variant == "none") noneMs = ms;
        writefln("%-12s %10.3f %14.2f", variant, ms, (ms - noneMs) * 1000 / (k - 1));
        stdout.flush();
    }
}

// ---------------------------------------------------------------------------
// Image layouts

/// `writeTextureDescriptor` with a chosen layout (the API always writes `GENERAL`).
private void writeSampledDescriptor(ref Ctx c, uint index, Texture* texture, VkImageLayout layout)
{
    auto h = cast(TextureDescriptorHeapState*) st(c.descriptors);
    auto t = cast(TextureState*) st(texture);
    auto device = h.state;
    VkImageViewUsageCreateInfo viewUsage = { sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_USAGE_CREATE_INFO,
        usage: VK_IMAGE_USAGE_SAMPLED_BIT };
    VkImageViewCreateInfo viewInfo = {
        sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        pNext: &viewUsage,
        image: t.image,
        viewType: VK_IMAGE_VIEW_TYPE_2D,
        format: VK_FORMAT_R8G8B8A8_UNORM,
        subresourceRange: VkImageSubresourceRange(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1),
    };
    VkImageDescriptorInfoEXT imageDescriptor = { sType: VK_STRUCTURE_TYPE_IMAGE_DESCRIPTOR_INFO_EXT,
        pView: &viewInfo, layout: layout };
    VkResourceDescriptorInfoEXT info = { sType: VK_STRUCTURE_TYPE_RESOURCE_DESCRIPTOR_INFO_EXT,
        type: VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE };
    info.data.pImage = &imageDescriptor;
    const size = device.heapProperties.imageDescriptorSize;
    VkHostAddressRangeEXT destination = { address: h.descriptors + index * size, size: cast(size_t) size };
    assert(device.fn.writeResourceDescriptorsEXT(device.device, 1, &info, &destination) == VK_SUCCESS);
    memcpy(h.storage.range.cpu + index * size, destination.address, destination.size);
}

private void imageBarrier(CommandBuffer* cb, Texture* texture, VkImageLayout from, VkImageLayout to,
    VkPipelineStageFlags2 srcStage, VkAccessFlags2 srcAccess, VkPipelineStageFlags2 dstStage, VkAccessFlags2 dstAccess)
{
    VkImageMemoryBarrier2 b = {
        sType: VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
        srcStageMask: srcStage, srcAccessMask: srcAccess,
        dstStageMask: dstStage, dstAccessMask: dstAccess,
        oldLayout: from, newLayout: to,
        srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED, dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
        image: st(texture).image,
        subresourceRange: VkImageSubresourceRange(VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1),
    };
    VkDependencyInfo dependency = { sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO, imageMemoryBarrierCount: 1,
        pImageMemoryBarriers: &b };
    vk.cmdPipelineBarrier2(st(cb).commandBuffer, &dependency);
}

/// A full-screen pass with the attachment in `layout` (raw `vkCmdBeginRendering`).
private void renderInLayout(ref Ctx c, CommandBuffer* cb, RenderView* view, uint width, VkImageLayout layout,
    uint seed, uint mode)
{
    VkRenderingAttachmentInfo color = {
        sType: VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
        imageView: cast(VkImageView) st(view).view,
        imageLayout: layout,
        loadOp: VK_ATTACHMENT_LOAD_OP_CLEAR,
        storeOp: VK_ATTACHMENT_STORE_OP_STORE,
    };
    VkRenderingInfo info = {
        sType: VK_STRUCTURE_TYPE_RENDERING_INFO,
        renderArea: VkRect2D(VkOffset2D(0, 0), VkExtent2D(width, width)),
        layerCount: 1,
        colorAttachmentCount: 1,
        pColorAttachments: &color,
    };
    vk.cmdBeginRendering(st(cb).commandBuffer, &info);
    setViewport(cb, Viewport(width: width, height: width));
    setScissor(cb, Scissor(width: width, height: width));
    setDepthStencil(cb, DepthStencilState.init);
    bindPso(cb, c.color);
    draw(cb, root(c, P3Root(seed: seed, mode: mode)), 3);
    vk.cmdEndRendering(st(cb).commandBuffer);
}

private void layouts(ref Ctx c, uint rounds)
{
    const uint w = c.sizes.textureWidth * 2; // 4096² on RADV
    const desc = TextureDesc(extent: Uint32x3(w, w, 1), usage: TextureUsage.colorAttachment | TextureUsage.sampled);
    const sa = getTextureSizeAlign(c.device, desc);
    TextureHeap heap = createTextureHeap(c.device, sa.size);
    Texture* texture = createTexture(c.device, desc, heap, 0);
    RenderView* view = createRenderView(texture);
    GpuHeap output = createGpuHeap(c.device, ulong(w) * w * 4, MemoryType.gpuOnly);
    scope (exit)
    {
        waitIdle(c.device);
        destroyGpuHeap(output);
        destroyRenderView(view);
        destroyTexture(texture);
        destroyTextureHeap(heap);
    }
    enum uint slot = 7;
    writefln("## layouts: %s² rgba8, render (clear + full-screen triangle) then sample every texel; unified layouts %s",
        w, usesUnifiedImageLayouts(c.device) ? "enabled" : "NOT enabled");
    writefln("%-10s %-9s %12s %12s", "layouts", "content", "render ms", "sample ms");
    foreach (optimal; [false, true])
        foreach (mode; [0u, 1u])
        {
            writeSampledDescriptor(c, slot, texture,
                optimal ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_GENERAL);
            double[] render, sample;
            foreach (round; 0 .. rounds + 1)
            {
                ulong t0, t1, t2;
                auto cb = begin(c);
                if (optimal)
                    imageBarrier(cb, texture, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                        VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, 0, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                        VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT);
                else
                    initializeTexture(cb, texture); // UNDEFINED → GENERAL, as the API's reuse rule asks
                writeTimestamp(cb, &t0, Stage.none);
                renderInLayout(c, cb, view, w, optimal ? VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL : VK_IMAGE_LAYOUT_GENERAL,
                    0xff000000u | round, mode);
                writeTimestamp(cb, &t1, Stage.colorOutput);
                if (optimal)
                    imageBarrier(cb, texture, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                        VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                        VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT, VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
                        VK_ACCESS_2_SHADER_SAMPLED_READ_BIT);
                else
                    barrier(cb, Stage.colorOutput, Access.colorWrite, Stage.compute, Access.shaderRead);
                bindPso(cb, c.sample);
                dispatch(cb, root(c, P3Root(dst: cast(uint*) output.range.gpu, count: w * w, width: w, texture: slot)),
                    Uint32x3(w / 64, w, 1));
                writeTimestamp(cb, &t2, Stage.allCommands);
                submitWait(c, cb);
                if (round)
                {
                    render ~= toMs(c, t1 - t0);
                    sample ~= toMs(c, t2 - t1);
                }
            }
            writefln("%-10s %-9s %12.3f %12.3f", optimal ? "optimal" : "GENERAL", mode ? "noise" : "constant",
                median(render), median(sample));
            stdout.flush();
        }
    writeSampledDescriptor(c, slot, c.target, VK_IMAGE_LAYOUT_GENERAL);
}
