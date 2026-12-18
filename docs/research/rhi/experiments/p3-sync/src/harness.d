/**
What every P3 scenario and measurement shares: one device with its queues,
pools and timelines, the shaders, a few buffers carved from one CPU-visible
GPU heap, a texture heap with descriptor slots, and helpers to record, submit
and wait.

All buffers live in CPU-visible memory (`MemoryType.cpuVisible`, and
`MemoryType.readback` for the results), so the checks read them directly
after the iteration's timeline point (and a barrier to `Stage.host`), with no
GPU copy of their own that could hide a race.
*/
module harness;

import core.stdc.stdlib : free, getenv, malloc;
import core.stdc.string : memcpy;
import core.time : MonoTime;

import nga;
import nga.vulkan.state : st;
import tracker : Range, toRange, Tracker;

/// `P3Root` (shaders/p3_shared.h).
struct P3Root
{
    uint* src;
    uint* dst;
    uint count;
    uint seed;
    uint work;
    uint mode;
    uint width;
    uint texture;
    uint pad0;
    uint pad1;
}

static assert(P3Root.sizeof == 48);

/// The value `fillMain` writes in mode 0.
uint fillValue(uint seed, uint i) pure nothrow @nogc @safe => seed * 0x9E3779B1u + i;

/// Sizes of one run: chosen per driver, so lavapipe's CPU rasterizer finishes.
struct Sizes
{
    uint elements = 1 << 20; /// Buffer scenarios: threads, words per buffer.
    uint work = 2000; /// Delay-loop trips before a producer's write.
    uint textureWidth = 2048; /// Square texture scenarios.
    uint fragmentWork = 200; /// Delay-loop trips per fragment.
}

/// One buffer: a slice of the heap, by GPU and CPU address.
struct Buffer
{
    uint* gpu;
    uint* cpu;
    uint words;

    GpuRange range() const @system => GpuRange(cast(void*) gpu, ulong(words) * 4);
    GpuRange range(uint first, uint count) const @system
        => GpuRange(cast(void*)(gpu + first), ulong(count) * 4);
}

/// The texture slots of `Ctx.descriptors`.
enum Slot : uint
{
    target = 0, /// `Ctx.target`, the render/sample/copy texture.
    a = 1, /// `Ctx.texA`, constant colour `colorA`.
    b = 2, /// `Ctx.texB`, constant colour `colorB`.
    reused = 3, /// Rewritten by the descriptor-reuse scenario.
    aliasA = 4,
    aliasB = 5,
}

enum uint colorA = 0xff0000ffu; /// Opaque red, as rgba8 bytes.
enum uint colorB = 0xff00ff00u; /// Opaque green.

struct Ctx
{
    Device* device;
    DeviceCaps caps;
    Sizes sizes;
    bool twin;

    CommandPool* pool; /// General queue 0.
    CommandPool* computePool; /// The first compute-only queue, if any.
    uint computeQueue = uint.max;
    TimelineSemaphore* timeline;
    ulong timelineValue;
    TimelineSemaphore* computeTimeline;
    ulong computeTimelineValue;

    PSO* fill, copy, mark, sample, vertexMark, color;

    GpuHeap heap; /// Every buffer below.
    GpuHeap rootHeap; /// Roots, reset per iteration.
    ulong rootOffset;
    GpuHeap readbackHeap; /// `MemoryType.readback`: `y` and `readback`.
    /// `y` is where every consumer writes and every check reads (through
    /// `fetch`), in the readback heap as an application would place it.
    Buffer x, y, z, args, upload, readback;

    TextureHeap textureHeap;
    Texture* target, texA, texB, aliasA, aliasB, small;
    RenderView* targetView, aliasAView, smallView;
    TextureDescriptorHeap* descriptors;
    uint[] host; /// `fetch`'s destination.

    /// The RHI debug-mode prototype, fed by the wrappers below (`P3_TRACK=0` turns it off).
    Tracker track;
}

private const(ubyte)[] spirv(string bytes) @system
{
    auto data = cast(ubyte*) malloc(bytes.length);
    memcpy(data, bytes.ptr, bytes.length);
    return data[0 .. bytes.length];
}

private PSO* compute(Device* device, string bytes, const(char)* entry) @system
{
    auto code = spirv(bytes);
    scope (exit) free(cast(void*) code.ptr);
    auto pso = createComputePso(device, ShaderStage(code, entry, Uint32x3(64, 1, 1)));
    assert(pso, "compute PSO");
    return pso;
}

private PSO* graphics(Device* device, string vertex, const(char)* vertexEntry) @system
{
    auto vs = spirv(vertex);
    auto fs = spirv(import("color.frag.spv"));
    scope (exit) { free(cast(void*) vs.ptr); free(cast(void*) fs.ptr); }
    ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.rgba8Unorm)];
    auto pso = createGraphicsPso(device, GraphicsPSODesc(vertex: ShaderStage(vs, vertexEntry),
        fragment: ShaderStage(fs, "colorMain"), colorTargets: targets[]));
    assert(pso, "graphics PSO");
    return pso;
}

private void recordError(const(char)* message, bool fatal) nothrow @nogc
{
    import core.stdc.stdio : fprintf, stderr;
    fprintf(stderr, "nga: %s\n", message);
}

/// lavapipe rasterizes and runs compute on the CPU: smaller, so a run ends.
enum Sizes smallSizes = Sizes(elements: 1 << 14, work: 200, textureWidth: 256, fragmentWork: 20);

/**
Creates the device (with a compute queue when the driver has one) and
everything the scenarios share. `sizeChoice`: 0 large, 1 small, -1 small on
llvmpipe only. `false`: no suitable driver.
*/
bool setUp(ref Ctx c, int sizeChoice = -1, uint timestampQueries = 256) @system
{
    import core.stdc.string : strstr;
    setErrorCallback(&recordError);
    // A nonzero compute-queue request requires such a queue (lavapipe has
    // none), so ask again without it.
    auto init = createDevice(DeviceDesc(desiredComputeQueueCount: 1, timestampQueryCount: timestampQueries));
    if (init.error == GpuError.unsupported)
        init = createDevice(DeviceDesc(timestampQueryCount: timestampQueries));
    if (init.error != GpuError.none)
        return false;
    c.device = init.device;
    c.caps = getDeviceCaps(c.device);
    const bool small = sizeChoice == 1 || (sizeChoice < 0 && strstr(c.caps.deviceName, "llvmpipe") !is null);
    c.sizes = small ? smallSizes : Sizes.init;
    const sizes = c.sizes;
    c.twin = usesClassicCommands(c.device);
    const trackEnv = getenv("P3_TRACK");
    c.track.enabled = !(trackEnv && trackEnv[0] == '0');
    const verboseEnv = getenv("P3_TRACK_VERBOSE");
    c.track.verbose = verboseEnv && verboseEnv[0] == '1';
    c.pool = createCommandPool(c.device, 0);
    c.timeline = createTimelineSemaphore(c.device);
    c.computeTimeline = createTimelineSemaphore(c.device);
    if (c.caps.computeQueueCount)
    {
        c.computeQueue = c.caps.generalQueueCount;
        c.computePool = createCommandPool(c.device, c.computeQueue);
    }

    c.fill = compute(c.device, import("fill.comp.spv"), "fillMain");
    c.copy = compute(c.device, import("copy.comp.spv"), "copyMain");
    c.mark = compute(c.device, import("mark.comp.spv"), "markMain");
    c.sample = compute(c.device, import("sample.comp.spv"), "sampleMain");
    c.vertexMark = graphics(c.device, import("mark.vert.spv"), "vertexMain");
    c.color = graphics(c.device, import("fullscreen.vert.spv"), "fullscreenMain");

    const uint n = sizes.elements;
    const uint texels = sizes.textureWidth * sizes.textureWidth;
    const uint big = n > texels ? n : texels;
    c.heap = createGpuHeap(c.device, ulong(big) * 4 * 4 + 4096);
    assert(c.heap.owner);
    ulong offset = 0;
    Buffer carve(uint words)
    {
        auto b = Buffer(cast(uint*)(c.heap.range.gpu + offset), cast(uint*)(c.heap.range.cpu + offset), words);
        offset += (ulong(words) * 4 + 255) / 256 * 256;
        return b;
    }
    c.x = carve(big);
    c.z = carve(n);
    c.args = carve(64);
    c.upload = carve(big);
    c.heap.range.cpu[0 .. c.heap.range.size] = 0;
    c.rootHeap = createGpuHeap(c.device, 64 * 1024);
    c.readbackHeap = createGpuHeap(c.device, ulong(big) * 4 + ulong(n) * 4 + 256, MemoryType.readback);
    c.readbackHeap.range.cpu[0 .. c.readbackHeap.range.size] = 0;
    c.y = Buffer(cast(uint*) c.readbackHeap.range.gpu, cast(uint*) c.readbackHeap.range.cpu, big);
    const yBytes = (ulong(big) * 4 + 255) / 256 * 256;
    c.readback = Buffer(cast(uint*)(c.readbackHeap.range.gpu + yBytes), cast(uint*)(c.readbackHeap.range.cpu + yBytes), n);

    // Textures: one heap; `target` and `small` render targets, the two
    // constant-colour textures, and two textures placed at the same offset.
    const w = sizes.textureWidth;
    const targetDesc = TextureDesc(extent: Uint32x3(w, w, 1), usage: TextureUsage.colorAttachment
        | TextureUsage.sampled | TextureUsage.transferSource | TextureUsage.transferDestination);
    const smallDesc = TextureDesc(extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment);
    const sa = getTextureSizeAlign(c.device, targetDesc);
    const smallSa = getTextureSizeAlign(c.device, smallDesc);
    ulong alignUp(ulong v, ulong a) => (v + a - 1) / a * a;
    const slot = alignUp(sa.size, sa.align_);
    c.textureHeap = createTextureHeap(c.device, slot * 4 + alignUp(smallSa.size, sa.align_));
    assert(c.textureHeap.owner);
    c.target = createTexture(c.device, targetDesc, c.textureHeap, 0);
    c.texA = createTexture(c.device, targetDesc, c.textureHeap, slot);
    c.texB = createTexture(c.device, targetDesc, c.textureHeap, slot * 2);
    c.aliasA = createTexture(c.device, targetDesc, c.textureHeap, slot * 3);
    c.aliasB = createTexture(c.device, targetDesc, c.textureHeap, slot * 3); // the same memory
    c.small = createTexture(c.device, smallDesc, c.textureHeap, slot * 4);
    c.track.texture(c.target, 0, sa.size);
    c.track.texture(c.texA, slot, sa.size);
    c.track.texture(c.texB, slot * 2, sa.size);
    c.track.texture(c.aliasA, slot * 3, sa.size);
    c.track.texture(c.aliasB, slot * 3, sa.size);
    c.track.texture(c.small, slot * 4, smallSa.size);
    c.targetView = createRenderView(c.target);
    c.aliasAView = createRenderView(c.aliasA);
    c.smallView = createRenderView(c.small);
    c.descriptors = createTextureDescriptorHeap(c.device, 8);
    writeTextureDescriptor(c, Slot.target, c.target);
    writeTextureDescriptor(c, Slot.a, c.texA);
    writeTextureDescriptor(c, Slot.b, c.texB);
    writeTextureDescriptor(c, Slot.reused, c.texA);
    writeTextureDescriptor(c, Slot.aliasA, c.aliasA);
    writeTextureDescriptor(c, Slot.aliasB, c.aliasB);

    // Initialize every texture and give texA/texB their colours, correctly.
    auto cb = begin(c);
    foreach (t; [c.target, c.texA, c.texB, c.aliasA, c.small])
        initializeTexture(c, cb, t);
    c.upload.cpu[0 .. texels] = colorA;
    copyMemoryToTexture(c, cb, c.upload.range(0, texels), c.texA);
    barrier(c, cb, Stage.transfer, Access.transferWrite, Stage.allCommands, Access.shaderRead | Access.transferRead);
    submitWait(c, cb);
    cb = begin(c);
    c.upload.cpu[0 .. texels] = colorB;
    copyMemoryToTexture(c, cb, c.upload.range(0, texels), c.texB);
    barrier(c, cb, Stage.transfer, Access.transferWrite, Stage.allCommands, Access.shaderRead | Access.transferRead);
    submitWait(c, cb);
    c.track.reset();
    return true;
}

void tearDown(ref Ctx c) @system
{
    waitIdle(c.device);
    destroyTextureDescriptorHeap(c.descriptors);
    foreach (v; [c.targetView, c.aliasAView, c.smallView]) destroyRenderView(v);
    foreach (t; [c.target, c.texA, c.texB, c.aliasA, c.aliasB, c.small]) destroyTexture(t);
    destroyTextureHeap(c.textureHeap);
    destroyGpuHeap(c.readbackHeap);
    destroyGpuHeap(c.rootHeap);
    destroyGpuHeap(c.heap);
    foreach (p; [c.fill, c.copy, c.mark, c.sample, c.vertexMark, c.color]) destroyPso(p);
    if (c.computePool) destroyCommandPool(c.computePool);
    destroyCommandPool(c.pool);
    destroyTimelineSemaphore(c.computeTimeline);
    destroyTimelineSemaphore(c.timeline);
    destroyDevice(c.device);
}

/// A root in CPU-visible memory; valid until `reset`.
const(void)* root(ref Ctx c, P3Root value) @system
{
    assert(c.rootOffset + P3Root.sizeof <= c.rootHeap.range.size);
    auto cpu = cast(P3Root*)(c.rootHeap.range.cpu + c.rootOffset);
    *cpu = value;
    auto gpu = cast(const(void)*)(c.rootHeap.range.gpu + c.rootOffset);
    c.rootOffset += 64;
    return gpu;
}

/// Begin a command buffer on the general (or the compute) queue's pool.
CommandBuffer* begin(ref Ctx c, bool onCompute = false) @system
{
    auto cb = beginCommands(onCompute ? c.computePool : c.pool);
    setTextureDescriptorHeap(cb, c.descriptors);
    return cb;
}

/// Submit on the general queue; returns the timeline point it signals.
TimelinePoint submitOnly(ref Ctx c, CommandBuffer* cb, const(TimelinePoint)[] waits = null) @system
{
    endCommands(cb);
    auto point = TimelinePoint(c.timeline, ++c.timelineValue);
    c.track.submit(cb, 0, waits, point);
    submit(c.device, SubmitDesc(commands: (&cb)[0 .. 1], waits: waits, completion: point), 0);
    return point;
}

/// Submit on the compute queue.
TimelinePoint submitCompute(ref Ctx c, CommandBuffer* cb, const(TimelinePoint)[] waits = null) @system
{
    endCommands(cb);
    auto point = TimelinePoint(c.computeTimeline, ++c.computeTimelineValue);
    c.track.submit(cb, c.computeQueue, waits, point);
    submit(c.device, SubmitDesc(commands: (&cb)[0 .. 1], waits: waits, completion: point), c.computeQueue);
    return point;
}

/// Wait for everything submitted, then recycle the pools and the roots.
void finish(ref Ctx c) @system
{
    waitTimeline(c, TimelinePoint(c.timeline, c.timelineValue));
    if (c.computeTimelineValue)
        waitTimeline(c, TimelinePoint(c.computeTimeline, c.computeTimelineValue));
    // Timestamps live in the command buffers until a pool reset: read first.
    readTimestamps(c.pool);
    if (c.computePool) readTimestamps(c.computePool);
    resetCommandPool(c.pool);
    if (c.computePool) resetCommandPool(c.computePool);
    c.rootOffset = 0;
}

void submitWait(ref Ctx c, CommandBuffer* cb) @system
{
    submitOnly(c, cb);
    finish(c);
}

/// Make every write of the command buffer visible to the CPU checks.
void hostBarrier(ref Ctx c, CommandBuffer* cb) @system
{
    barrier(c, cb, Stage.allCommands, Access.shaderWrite | Access.transferWrite | Access.colorWrite,
        Stage.host, Access.hostRead);
}

// ---------------------------------------------------------------------------
// The API's commands, forwarded and told to the tracker. What a command
// touches is known to the backend; what a shader touches is declared here,
// from the root, as typed roots would let an RHI derive it.

void barrier(ref Ctx c, CommandBuffer* cb, Stage before, Access beforeAccess, Stage after, Access afterAccess) @system
{
    nga.barrier(cb, before, beforeAccess, after, afterAccess);
    c.track.barrier(cb, before, beforeAccess, after, afterAccess);
}

void copyMemory(ref Ctx c, CommandBuffer* cb, GpuRange source, GpuRange destination) @system
{
    nga.copyMemory(cb, source, destination);
    c.track.read(cb, source, Stage.transfer, Access.transferRead, "copyMemory (source)");
    c.track.write(cb, destination, Stage.transfer, Access.transferWrite, "copyMemory (destination)");
}

void copyMemoryToTexture(ref Ctx c, CommandBuffer* cb, GpuRange source, Texture* texture) @system
{
    nga.copyMemoryToTexture(cb, source, texture);
    c.track.read(cb, source, Stage.transfer, Access.transferRead, "copyMemoryToTexture (source)");
    c.track.textureAccess(cb, texture, Stage.transfer, Access.transferWrite, true, "copyMemoryToTexture");
}

void copyTextureToMemory(ref Ctx c, CommandBuffer* cb, Texture* texture, GpuRange destination) @system
{
    nga.copyTextureToMemory(cb, texture, destination);
    c.track.textureAccess(cb, texture, Stage.transfer, Access.transferRead, false, "copyTextureToMemory");
    c.track.write(cb, destination, Stage.transfer, Access.transferWrite, "copyTextureToMemory (destination)");
}

void initializeTexture(ref Ctx c, CommandBuffer* cb, Texture* texture) @system
{
    nga.initializeTexture(cb, texture);
    c.track.initialize(cb, texture);
}

void writeTextureDescriptor(ref Ctx c, uint slot, Texture* texture) @system
{
    c.track.slot(slot, texture);
    nga.writeTextureDescriptor(c.descriptors, slot, texture, TextureDescriptorType.sampled);
}

void waitTimeline(ref Ctx c, TimelinePoint point) @system
{
    nga.waitTimeline(point);
    c.track.waited(point);
}

/// The CPU is about to write `count` words of `b`.
void hostWrite(ref Ctx c, Buffer b, size_t count, string what = "CPU write") @system
{
    c.track.hostWrite(toRange(b.range(0, cast(uint) count)), what);
}

uint groups(uint threads) pure nothrow @nogc @safe => (threads + 63) / 64;

/// `fillMain`: `dst[i] = value(mode, seed, i)` after `work` delay trips.
void fillCmd(ref Ctx c, CommandBuffer* cb, Buffer dst, uint count, uint seed, uint work, uint mode = 0,
    uint width = 0) @system
{
    bindPso(cb, c.fill);
    dispatch(cb, root(c, P3Root(dst: dst.gpu, count: count, seed: seed, work: work, mode: mode, width: width)),
        Uint32x3(groups(count), 1, 1));
    c.track.write(cb, dst.range(0, count), Stage.compute, Access.shaderWrite, "fillMain (dst)");
}

/// `copyMain`: `dst[i] = src[i]`, reading after `work` delay trips; `backwards`
/// walks from the last element.
void copyCmd(ref Ctx c, CommandBuffer* cb, Buffer src, Buffer dst, uint count, uint work = 0, bool backwards = false) @system
{
    bindPso(cb, c.copy);
    dispatch(cb, root(c, P3Root(src: src.gpu, dst: dst.gpu, count: count, work: work, mode: backwards)),
        Uint32x3(groups(count), 1, 1));
    c.track.read(cb, src.range(0, count), Stage.compute, Access.shaderRead, "copyMain (src)");
    c.track.write(cb, dst.range(0, count), Stage.compute, Access.shaderWrite, "copyMain (dst)");
}

/// `sampleMain`: `dst[i] = texel(i)` of the texture in `slot`, after `work` trips.
void sampleCmd(ref Ctx c, CommandBuffer* cb, uint slot, Buffer dst, uint work = 0) @system
{
    const w = c.sizes.textureWidth;
    bindPso(cb, c.sample);
    assert(w % 64 == 0);
    dispatch(cb, root(c, P3Root(dst: dst.gpu, count: w * w, work: work, width: w, texture: slot)),
        Uint32x3(w / 64, w, 1));
    c.track.sampled(cb, slot, Stage.compute, "sampleMain (texture)");
    c.track.write(cb, dst.range(0, w * w), Stage.compute, Access.shaderWrite, "sampleMain (dst)");
}

/// A full-screen pass on `view` (of `texture`) writing `seed` as the colour.
void renderCmd(ref Ctx c, CommandBuffer* cb, Texture* texture, RenderView* view, uint seed, uint work,
    LoadOp load = LoadOp.clear, uint mode = 0) @system
{
    ColorAttachment[1] colors = [ColorAttachment(renderView: view, load: load)];
    beginRenderPass(cb, RenderingDesc(colors: colors[]));
    bindPso(cb, c.color);
    draw(cb, root(c, P3Root(seed: seed, work: work, mode: mode)), 3);
    endRenderPass(cb);
    if (load == LoadOp.load)
    {
        c.track.textureAccess(cb, texture, Stage.colorOutput, Access.colorRead, false, "render pass (load)");
        // A pass's load operation happens before its own colour writes.
        c.track.barrier(cb, Stage.colorOutput, Access.colorRead, Stage.colorOutput, Access.colorWrite);
    }
    c.track.textureAccess(cb, texture, Stage.colorOutput, Access.colorWrite, true, "render pass (color)");
}

/**
Copies `count` words of a CPU-visible buffer into host memory with streaming
loads, and returns them. Every `MemoryType` of the API is device-local on a
discrete GPU, `readback` included (the original requires
`DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT` and only prefers
`HOST_CACHED`), so on RADV the CPU reads write-combined VRAM over PCIe:
about a microsecond per plain 4-byte load, 64 bytes per `movntdqa` burst.
*/
const(uint)[] fetch(ref Ctx c, Buffer b, size_t count) @system
{
    c.track.hostRead(toRange(b.range(0, cast(uint) count)), "CPU read");
    const words = (count + 15) / 16 * 16;
    assert(words <= b.words + 15);
    if (c.host.length < words)
        c.host = new uint[words];
    auto s = cast(const(ubyte)*) b.cpu;
    auto d = cast(ubyte*) c.host.ptr;
    for (size_t i = 0; i < words * 4; i += 64)
    {
        asm nothrow @nogc
        {
            "movntdqa (%0), %%xmm0; movntdqa 16(%0), %%xmm1; movntdqa 32(%0), %%xmm2; movntdqa 48(%0), %%xmm3;
                movdqu %%xmm0, (%1); movdqu %%xmm1, 16(%1); movdqu %%xmm2, 32(%1); movdqu %%xmm3, 48(%1)"
            : : "r" (s + i), "r" (d + i) : "xmm0", "xmm1", "xmm2", "xmm3", "memory";
        }
    }
    return c.host[0 .. count];
}

/// The first index where `words[i] != expected(i)`, or -1.
long firstMismatch(const(uint)[] words, scope uint delegate(size_t) expected) @system
{
    foreach (i, w; words)
        if (w != expected(i))
            return cast(long) i;
    return -1;
}

double msSince(MonoTime start) @safe => (MonoTime.currTime - start).total!"usecs" / 1000.0;
