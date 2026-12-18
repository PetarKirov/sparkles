/**
`p2-replay`: a canvas recording (`SPARKLES_UI_VULKAN_RECORD`) drawn again
through today's `VulkanCanvas` on a headless device — the reference each
RHI-painter frame is compared with.

---
p2-replay REC.spkrec[.gz] --out DIR [--lowered FILE.p2l] [--stats]
p2-replay REC.spkrec --time N           # CPU and GPU time per frame, N runs each
p2-replay REC.spkrec --externalize OUT  # OUT: REC with its font blobs named, not held
---

`--externalize` replaces every blob that is byte for byte a file in
`$SPARKLES_FONTS_PATH` (the pinned fonts a `--font-dir` run reads) with a
reference to that file by name, which `RecordingReader` resolves.

Writes `DIR/fNNN.png` for every frame (RGBA, as the application's
`--debug shot` writes it), and with `--lowered` the frames as the canvas
lowered them (`lowered.d`). `--time` replays each frame N more times after
drawing it once (no PNGs, no lowering): the median CPU time of the canvas's
recording from `beginFrame` to `endFrame` (the calls decoded beforehand),
of `endFrame` alone, and the GPU time between two timestamps around it.
The device is opened without the validation layer unless
`P2_VALIDATE=1`.
*/
module replay;

import core.time : Duration, MonoTime;
import std.algorithm : sort;
import std.conv : to;
import std.file : mkdirRecurse, read, write;
import std.format : format;
import std.path : buildPath;
import std.stdio : stderr, writefln, writeln;

import sparkles.base.term_color : RgbColor;
import sparkles.image.png : encodePng;
import sparkles.ui_vulkan.canvas;
import sparkles.ui_vulkan.painter : FrameMetrics;
import sparkles.ui_vulkan.pipelines : DeviceFacts;
import sparkles.ui_vulkan.recorder;
import sparkles.ui_vulkan.resources : GpuBuffer, GpuImage;
import sparkles.ui_vulkan.upload : Texels;
import sparkles.vulkan;
import sparkles.vulkan_wsi;

import lowered;

alias Canvas = VulkanCanvas!DeviceMemoryBackend;

void check(VkResult r, string what)
{
    if (r != VkResult.VK_SUCCESS)
        throw new Exception(format("%s failed: %s", what, r));
}

final class Tap : FrameTap
{
    LoweredWriter writer;
    this(string path) { writer = LoweredWriter(path); }

    override void upload(TapTexture which, uint index, uint tw, uint th, uint x, uint y, uint w,
        uint h, uint texelBytes, Texels texels, scope const(ubyte)[] data) @system
    {
        writer.upload(which, index, tw, th, x, y, w, h, texelBytes, texels, data);
    }

    override void frame(in LoweredFrame f) @system
    {
        writer.frame(f);
        instances = f.instances.length;
        runs = f.runs.length;
    }

    size_t instances, runs;
}

int main(string[] args)
{
    import std.getopt : getopt;

    string outDir, loweredPath, externalized, reference;
    uint timeRuns;
    bool stats;
    getopt(args, "out", &outDir, "lowered", &loweredPath, "time", &timeRuns, "stats", &stats,
        "externalize", &externalized, "reference", &reference);
    if (args.length != 2)
    {
        stderr.writeln("usage: p2-replay REC.spkrec [--out DIR] [--lowered FILE.p2l] [--time N] [--stats]");
        return 2;
    }
    auto data = loadRecording(args[1]);
    if (stats)
        return printStats(data);
    if (externalized.length)
        return externalize(data, externalized);

    import std.process : environment;
    VulkanDevice device;
    auto made = VulkanDevice.createHeadless(device, ContextRequest(applicationName: "p2-replay",
        apiVersion: apiVersion13, validation: environment.get("P2_VALIDATE") == "1"));
    if (made.hasError)
    {
        stderr.writefln("no headless Vulkan device: %s", made.error.diagnostic[]);
        return 1;
    }
    auto dev = &device.device;
    auto memory = DeviceMemory!DeviceMemoryBackend(
        DeviceMemoryBackend(device.instance, device.physicalDevice, *dev));
    auto facts = DeviceFacts.of(device);
    // Created as the recorded canvas was (its upload budget decides what a
    // frame defers).
    auto replay = CanvasReplay(data);
    Canvas canvas;
    if (Canvas.create(canvas, *dev, memory, facts, replay.config, null).hasError)
        throw new Exception("the canvas was not created");
    Tap tap;
    if (loweredPath.length && !timeRuns)
    {
        tap = new Tap(loweredPath);
        canvas.frameTap(tap);
    }
    if (outDir.length)
        mkdirRecurse(outDir);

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
    VkQueryPool queries;
    auto queryInfo = vkInfo(VkQueryPoolCreateInfo(queryType: VkQueryType.VK_QUERY_TYPE_TIMESTAMP,
        queryCount: 2));
    check(dev.createQueryPool(dev.device, &queryInfo, null, &queries), "vkCreateQueryPool");
    const tsPeriod = device.properties.limits.timestampPeriod;

    GpuImage target;
    GpuBuffer readback;
    VkFormat format_;
    VkExtent2D extent;
    // The recorded target's usage (the loupe needs transfers both ways),
    // and what the readback needs.
    VkImageUsageFlags usage;

    writefln("device: %s", fromStringz(device.properties.deviceName.ptr));
    if (timeRuns)
        writefln("%-6s %8s %12s %12s %12s", "frame", "calls", "record µs", "endFrame µs", "GPU µs");

    string[] written;
    FrameRecord frame;
    uint slot;
    while (replay.nextFrame(canvas, frame))
    {
        if (frame.format != format_ || frame.extent != extent || target.handle is null)
        {
            check(dev.deviceWaitIdle(dev.device), "vkDeviceWaitIdle");
            if (target.handle !is null)
            {
                canvas.releaseTargets();
                target.destroy(*dev, memory);
                readback.destroy(*dev, memory);
            }
            format_ = frame.format;
            extent = frame.extent;
            usage = frame.usage | VkImageUsageFlagBits.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT
                | VkImageUsageFlagBits.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
            if (GpuImage.create(target, *dev, memory, format_, extent, usage).hasError
                || GpuBuffer.create(readback, *dev, memory, extent.width * extent.height * 4,
                    VkBufferUsageFlagBits.VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                    VkMemoryPropertyFlagBits.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT
                    | VkMemoryPropertyFlagBits.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT).hasError)
                throw new Exception("no target");
        }
        const calls0 = replay.calls;
        auto calls = replay.prepareFrame(&canvas);

        Duration[] record, ending;
        double[] gpu;
        foreach (run; 0 .. 1 + timeRuns)
        {
            check(dev.resetCommandBuffer(cmd, 0), "vkResetCommandBuffer");
            auto begin = vkInfo(VkCommandBufferBeginInfo(
                flags: VkCommandBufferUsageFlagBits.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
            check(dev.beginCommandBuffer(cmd, &begin), "vkBeginCommandBuffer");
            dev.cmdResetQueryPool(cmd, queries, 0, 2);
            dev.cmdWriteTimestamp(cmd, VkPipelineStageFlagBits.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, queries, 0);

            const t0 = MonoTime.currTime;
            canvas.beginFrame(CanvasTarget(image: target.handle, view: target.view, format: format_,
                extent: extent, usage: usage, turn: frame.turn, transparent: frame.transparent,
                drawn: frame.drawn, finalLayout: VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL),
                cmd, slot, frame.metrics, frame.ground);
            foreach (call; calls)
                call();
            const t1 = MonoTime.currTime;
            auto ended = canvas.endFrame();
            const t2 = MonoTime.currTime;
            if (ended.hasError)
                throw new Exception(format("frame %s: endFrame failed: %s", frame.frame, ended.error));
            dev.cmdWriteTimestamp(cmd, VkPipelineStageFlagBits.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, queries, 1);
            if (run == 0 && outDir.length)
            {
                VkBufferImageCopy copy;
                copy.imageSubresource = VkImageSubresourceLayers(
                    aspectMask: VkImageAspectFlagBits.VK_IMAGE_ASPECT_COLOR_BIT, layerCount: 1);
                copy.imageExtent = VkExtent3D(extent.width, extent.height, 1);
                dev.cmdCopyImageToBuffer(cmd, target.handle,
                    VkImageLayout.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, readback.handle, 1, &copy);
            }
            check(dev.endCommandBuffer(cmd), "vkEndCommandBuffer");
            auto submit = vkInfo(VkSubmitInfo(commandBufferCount: 1, pCommandBuffers: &cmd));
            check(dev.queueSubmit(device.queue, 1, &submit, fence), "vkQueueSubmit");
            check(dev.waitForFences(dev.device, 1, &fence, VK_TRUE, ulong.max), "vkWaitForFences");
            check(dev.resetFences(dev.device, 1, &fence), "vkResetFences");
            ulong[2] ts;
            check(dev.getQueryPoolResults(dev.device, queries, 0, 2, ts.sizeof, ts.ptr, 8,
                VkQueryResultFlagBits.VK_QUERY_RESULT_64_BIT | VkQueryResultFlagBits.VK_QUERY_RESULT_WAIT_BIT),
                "vkGetQueryPoolResults");
            // The recorded canvas's slots, as the replay's was created with.
            slot = (slot + 1) % replay.config.frameSlots;
            if (run > 0 || !timeRuns)
            {
                record ~= t2 - t0;
                ending ~= t2 - t1;
                gpu ~= (ts[1] - ts[0]) * tsPeriod / 1000.0;
            }
            if (run == 0 && outDir.length)
            {
                auto pixels = readback.region.host[0 .. size_t(extent.width) * extent.height * 4].dup;
                with (VkFormat) if (format_ == VK_FORMAT_B8G8R8A8_UNORM || format_ == VK_FORMAT_B8G8R8A8_SRGB)
                    for (size_t i = 0; i < pixels.length; i += 4)
                    {
                        const b = pixels[i];
                        pixels[i] = pixels[i + 2];
                        pixels[i + 2] = b;
                    }
                // The application's shot is the drawn corner only.
                const dw = frame.drawn.width ? frame.drawn.width : extent.width;
                const dh = frame.drawn.height ? frame.drawn.height : extent.height;
                auto corner = new ubyte[dw * dh * 4];
                foreach (y; 0 .. dh)
                    corner[y * dw * 4 .. (y + 1) * dw * 4] = pixels[y * extent.width * 4 .. (y * extent.width + dw) * 4];
                const path = buildPath(outDir, format("f%03d.png", frame.frame));
                write(path, encodePng(corner, dw, dh));
                written ~= path;
            }
        }
        if (timeRuns)
            writefln("%-6s %8s %12.1f %12.1f %12.1f", frame.frame, replay.calls - calls0,
                medianUs(record), medianUs(ending), median(gpu));
        else
            writefln("frame %s: %s calls, %sx%s %s%s", frame.frame, replay.calls - calls0, extent.width,
                extent.height, format_, tap is null ? "" : format(", %s instances in %s runs",
                    tap.instances, tap.runs));
    }

    if (reference.length)
    {
        import pixels : compare, loadPng;
        const want = loadPng(reference);
        // The shot is the run's last frame.
        if (written.length)
            writefln("%s vs %s: %s", written[$ - 1], reference, compare(loadPng(written[$ - 1]), want));
    }

    check(dev.deviceWaitIdle(dev.device), "vkDeviceWaitIdle");
    if (tap !is null)
        tap.writer.close();
    canvas.destroy();
    if (target.handle !is null)
    {
        target.destroy(*dev, memory);
        readback.destroy(*dev, memory);
    }
    dev.destroyQueryPool(dev.device, queries, null);
    dev.destroyFence(dev.device, fence, null);
    dev.destroyCommandPool(dev.device, pool, null);
    memory.destroy();
    device.destroy();
    return 0;
}

/// A recording's bytes, gunzipped when its name ends in `.gz`.
const(ubyte)[] loadRecording(string path)
{
    import std.algorithm : endsWith;
    import std.zlib : HeaderFormat, UnCompress;

    auto bytes = cast(const(ubyte)[]) read(path);
    if (!path.endsWith(".gz"))
        return bytes;
    auto z = new UnCompress(HeaderFormat.gzip);
    auto out_ = cast(const(ubyte)[]) z.uncompress(bytes);
    return out_ ~ cast(const(ubyte)[]) z.flush();
}

double medianUs(Duration[] d)
{
    sort(d);
    return d[$ / 2].total!"nsecs" / 1000.0;
}

double median(double[] d)
{
    sort(d);
    return d[$ / 2];
}

// What a recording holds: records by kind and calls by name.
int printStats(const(ubyte)[] data)
{
    auto reader = RecordingReader(data);
    size_t[RecordKind.max + 1] kinds, kindBytes;
    size_t[string] calls;
    size_t frames;
    while (!reader.empty)
    {
        const(ubyte)[] payload;
        const kind = reader.next(payload);
        ++kinds[kind];
        kindBytes[kind] += payload.length;
        if (kind == RecordKind.call)
            ++calls[callName(*cast(const(ushort)*) payload.ptr)];
        if (kind == RecordKind.beginFrame)
            ++frames;
    }
    writefln("%s bytes, %s frames, blob bytes %s", data.length, frames, reader.blobBytes);
    foreach (k; 0 .. kinds.length)
        if (kinds[k])
            writefln("  %-12s %8s records %12s bytes", cast(RecordKind) k, kinds[k], kindBytes[k]);
    foreach (name, n; calls)
        writefln("  %-24s %8s", name, n);
    return 0;
}

// `data` with the blobs that are files of the pinned fonts named instead.
int externalize(const(ubyte)[] data, string outPath)
{
    import std.array : appender;
    import std.file : dirEntries, getSize, SpanMode;
    import std.path : baseName;
    import std.process : environment;

    string[][ulong] bySize;
    foreach (e; dirEntries(environment["SPARKLES_FONTS_PATH"], SpanMode.shallow))
        bySize[e.size] ~= e.name;
    ulong[string] hashes;
    auto output = appender!(ubyte[]);
    output ~= data[0 .. 16];
    size_t at = 16, kept, named;
    while (at < data.length)
    {
        const kind = cast(RecordKind) data[at];
        const len = *cast(const(uint)*) &data[at + 1];
        const record = data[at .. at + 5 + len];
        at += 5 + len;
        if (kind == RecordKind.blob)
        {
            const id = *cast(const(uint)*) &record[5];
            const n = *cast(const(ulong)*) &record[9];
            const bytes = record[17 .. 17 + n];
            string match;
            ulong hash;
            if (auto candidates = n in bySize)
            {
                hash = fnv1a(bytes);
                foreach (path; *candidates)
                {
                    if (path !in hashes)
                        hashes[path] = fnv1a(cast(const(ubyte)[]) read(path));
                    if (hashes[path] == hash)
                        match = baseName(path);
                }
            }
            if (match.length)
            {
                ubyte[] p;
                p ~= (cast(const(ubyte)*) &id)[0 .. 4];
                p ~= (cast(const(ubyte)*) &n)[0 .. 8];
                p ~= (cast(const(ubyte)*) &hash)[0 .. 8];
                p ~= cast(const(ubyte)[]) match;
                const plen = cast(uint) p.length;
                output ~= cast(ubyte) RecordKind.externalBlob;
                output ~= (cast(const(ubyte)*) &plen)[0 .. 4];
                output ~= p;
                ++named;
                writefln("blob %s: %s bytes, %s", id, n, match);
                continue;
            }
            ++kept;
            writefln("blob %s: %s bytes, kept", id, n);
        }
        output ~= record;
    }
    write(outPath, output[]);
    writefln("%s: %s bytes (%s blobs named, %s kept)", outPath, output[].length, named, kept);
    return 0;
}

private const(char)[] fromStringz(const(char)* p)
{
    size_t n;
    while (p[n] != 0)
        ++n;
    return p[0 .. n];
}
