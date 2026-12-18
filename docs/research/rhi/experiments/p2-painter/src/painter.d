/**
`p2-painter`: the frames `p2-replay` lowered (`lowered.d`) drawn on P1's RHI
(the D port of NoGraphicsAPI, `../p1-nga-port`), each compared pixel by pixel
with the canvas's own drawing of it.

---
p2-painter FRAMES.p2l --reference DIR [--out DIR] [--time N] [--name NAME] [--repeat N]
    [--lose-at N | --lose-after N] [--fail-drains N]
---

How a frame is drawn, and what that asks of the RHI:

$(UL
$(LI Every texture the canvas reads — atlas pages, images, the glyph-geometry
    sheet — is an RHI `Texture` placed in one `TextureHeap` with a slot in the
    texture descriptor heap; slot 0 is a transparent texel, as the canvas's
    placeholder. P7: both come from P7's range allocators
    (`../p7-range-alloc`), and a texture the canvas replaces, with its slot,
    is retired at the timeline point of the submission that replaced it —
    destroyed and reused once the GPU has passed it. Two samplers, nearest and linear, clamp to edge, in the
    sampler heap. The texels the canvas uploaded (its frame tap) are copied
    into a `cpuVisible` staging heap and from there to the texture
    (`copyMemoryToTexture`), images premultiplied as the canvas's
    `Uploads.stage` does, by the same functions.)
$(LI The frame's quad records, unchanged, are copied into a `cpuVisible`
    heap; each draw run is one instanced draw of its records
    (`firstInstance` = the run's first), its root — bump-allocated in another
    `cpuVisible` heap — naming the records, the view and the run's three
    texture slots. A run's scissor is `setScissor`; erasing runs bind a second
    PSO whose source factor is zero (the RHI has no blend constants).)
)

`--time N` draws each frame N more times and reports medians: the CPU time
from the first record write to `endCommands` (staging and uploads included,
as the canvas's `beginFrame`…`endFrame` includes its own), and the GPU time
between timestamps around the pass.

`--repeat N` draws the whole recording N more times, uploads included, and
reports what the texture heap and the descriptor heap hold after each pass
(P7: memory must not grow).

P7: the per-frame data (staged texels, quad records, roots) lives in
`FrameRing`s of `BumpRange`s, `framesInFlight` arenas per heap, each reused
once the timeline passes the frame that last filled it.

A failed submit, wait or timeline query throws, naming the call and its
`GpuError`, after abandoning the frame (`Painter.abandon`). Two injections
(Vulkan) show it: `--lose-at N` loses the N-th frame's submission;
`--lose-after N` lets it reach the GPU and loses the device while it runs,
so its wait fails with the texture and slot it replaced queued at a point
no query will see. Either way the painter drains the device, returns every
retired item without asking the timeline, releases everything and exits 1.
`--fail-drains N` makes the next N drains' waits fail (as if out of host
memory): an unconfirmed drain, after which nothing GPU-visible is freed.
*/
module painter;

import core.stdc.string : memcpy;
import core.time : MonoTime;
import std.algorithm : max, min, sort;
import std.file : exists, mkdirRecurse, read, write;
import std.format : format;
import std.path : baseName, buildPath, stripExtension;
import std.stdio : stderr, writefln, writeln;

import nga;
import sparkles.image.png : encodePng;
import sparkles.ui_vulkan.painter : DrawRun;
import sparkles.ui_vulkan.recorder : TapTexture;
import sparkles.ui_vulkan.shading : Instance;
import sparkles.ui_vulkan.upload : premultiplyRgba, premultiplyRgbaHalf, Texels;
import sparkles.vulkan : VkFormat;

import lowered;
import pixels;
import range_alloc;

/// `PainterRoot` (shaders/painter_shared.h).
struct PainterRoot
{
    const(void)* instances;
    float[2] extent;
    float srgb;
    float turn;
    uint coverageTexture;
    uint colourTexture;
    uint imageTexture;
    uint nearestSampler;
    uint linearSampler;
    uint[5] padding;
}

static assert(PainterRoot.sizeof == 64 && PainterRoot.coverageTexture.offsetof == 24);
static assert(Instance.sizeof == 80);

enum uint nearestSampler = 0, linearSampler = 1;
enum uint placeholderSlot = 0;
enum ulong textureHeapBytes = 512UL << 20;
enum ulong stagingBytes = 128UL << 20;
enum ulong instanceBytes = 32UL << 20;
enum uint maxRuns = 1 << 16;
enum uint textureSlots = 4096;
enum uint maxTextures = 4096;
enum uint framesInFlight = 2;

/**
What the painter's clocks share: the first query that failed, and a ceiling
on what they report.
*/
struct ClockState
{
    /// The first failed `queryTimeline`. The clocks then report the last value
    /// they read, never more, and the painter throws at its next check.
    GpuError failure;
    /// While a submission's retirements are queued: the point before it. A
    /// texture retired at that submission's point is then queued, as it was
    /// when it was retired during recording, even if the GPU has already
    /// passed the point — so what the allocators hold does not depend on
    /// timing.
    ulong ceiling = ulong.max;
    /// The device has been drained (`Painter.drain`): nothing reads anything,
    /// so every point is as good as reached, and the clocks say so without
    /// asking a timeline that may be lost.
    bool drained;
}

/// What `Painter.drain`'s `waitIdle` established.
enum Drain
{
    idle,        /// `none`: the device ran everything it was given
    lost,        /// `deviceLost`: the device is lost and runs nothing more (RHQ6)
    unconfirmed, /// another error: nothing is known to have stopped
}

/**
P7: the painter's timeline as a clock for the range allocators: the value the
GPU has completed. (On Metal, which has no query in P1's port, the value last
waited for: the painter waits for every frame.)
*/
struct TimelineClock
{
    TimelinePoint* point;
    ClockState* state;
    ulong last; /// the last value read

    ulong completed()
    {
        if (state.drained)
            return state.ceiling;
        ulong value;
        version (NgaMetal)
            value = point.value;
        else
        {
            const error = queryTimeline(point.semaphore, value);
            if (error != GpuError.none)
            {
                if (state.failure == GpuError.none)
                    state.failure = error;
                return min(last, state.ceiling);
            }
        }
        last = value;
        return min(value, state.ceiling);
    }
}

/// The outcome of a call that returns `GpuError` on Vulkan and nothing on
/// Metal (P4's backend asserts instead).
GpuError outcome(alias call, Args...)(auto ref Args args)
{
    static if (is(typeof(call(args)) == void))
    {
        call(args);
        return GpuError.none;
    }
    else
        return call(args);
}

/// Throws unless `error` is `none`.
void expect(GpuError error, string what)
{
    if (error != GpuError.none)
        throw new Exception(format("%s failed (%s)", what, error));
}

/**
P7: the texture heap as a `Bound` space. A texture's extent is what
`getTextureSizeAlign` asks for, it is created at the extent's offset, and
destroyed when the extent is returned.
*/
struct TexturePlacement
{
    Device* device;
    TextureHeap heap;

    alias Handle = Texture*;

    Requirements requirements(in TextureDesc d)
    {
        const sa = getTextureSizeAlign(device, d);
        return Requirements(sa.size, sa.align_);
    }

    Texture* place(Extent!Bytes e, in TextureDesc d) => createTexture(device, d, heap, e.offset);

    void release(Texture* t, Extent!Bytes) => destroyTexture(t);
}

/// P7: textures in a `TlsfHeap`, retired at timeline points.
alias TextureAllocator = Retiring!(Bound!(TlsfHeap!Bytes, TexturePlacement), TimelineClock);
/// P7: descriptor slots, retired at timeline points.
alias SlotAllocator = Retiring!(BitmapBlocks!(1, Slots), TimelineClock);
/// P7: per-frame bytes of a `cpuVisible` heap.
alias FrameBytes = FrameRing!(BumpRange!Bytes, framesInFlight, TimelineClock);

/// One of the canvas's textures, as the painter holds it.
struct Held
{
    TextureAllocator.C placed; /// P7: the texture and its extent
    uint slot;
    uint width, height;
    Format format;
}

final class Painter
{
    Device* device;
    TextureHeap textureHeap;
    TextureAllocator textures; // P7
    TextureDescriptorHeap* textureSlots_;
    SamplerDescriptorHeap* samplers;
    SlotAllocator slots; // P7
    Held[ulong] held; // by (which << 32 | index)
    ulong texturesMade, textureBytesMade; // P7: what a bump allocator would hold
    FrameBytes stagingFrames, instanceFrames, rootFrames; // P7
    PSO*[2][Format] psos; // [paint, erase] per target format
    GpuHeap staging, instances, roots, readback;
    Texture* target;
    RenderView* targetView;
    TextureHeap targetHeap;
    uint targetWidth, targetHeight;
    Format targetFormat = Format.undefined;
    CommandPool* pool;
    TimelinePoint timeline;
    const(ubyte)[] vertexCode, fragmentCode;
    Texture*[] fresh; // made this frame: initialized before use
    ClockState clockState; // P7: shared by every allocator's clock
    size_t returnedAfterDrain; // P7: queued retirements returned by `releaseRetired`
    uint failDrains; // `--fail-drains N`: the waits of the next N drains fail (Vulkan)
    Held[] replaced; // P7: replaced this frame, retired once it is submitted
    TextureAllocator.C[] overdueTextures; // P7: not queued (no host memory): returned once reached
    uint[] overdueSlots; // ditto

    this()
    {
        // P4a: `painter-di` imports the descriptor-indexing SPIR-V
        // (`shaders/build-di.sh`), which needs the backend's heap emulation.
        version (NgaHeapEmulation)
        {
            import core.sys.posix.stdlib : setenv;
            setenv("NGA_HEAP_EMULATION", "1", 1);
        }
        const init = createDevice();
        if (init.error != GpuError.none)
            throw new Exception(format("createDevice failed (%s)", init.error));
        device = cast(Device*) init.device;
        textureHeap = createTextureHeap(device, textureHeapBytes);
        textureSlots_ = createTextureDescriptorHeap(device, textureSlots);
        pool = createCommandPool(device);
        timeline = TimelinePoint(createTimelineSemaphore(device));
        // P7: the allocators, each retiring on the timeline.
        auto clock = TimelineClock(&timeline, &clockState);
        const granule = getDeviceCaps(device).textureHeapAlignment;
        textures.parent.parent = TlsfHeap!Bytes(0, textureHeapBytes, maxTextures, granule ? granule : 1);
        textures.parent.space = TexturePlacement(device, textureHeap);
        textures.clock = clock;
        slots.parent = BitmapBlocks!(1, Slots)(0, textureSlots);
        slots.clock = clock;
        const placeholder = slots.allocate(1);
        assert(placeholder.offset == placeholderSlot);
        samplers = createSamplerDescriptorHeap(device, 2);
        writeSamplerDescriptor(samplers, nearestSampler, SamplerDesc(minFilter: Filter.nearest,
            magFilter: Filter.nearest, mipFilter: Filter.nearest, addressU: AddressMode.clampToEdge,
            addressV: AddressMode.clampToEdge, addressW: AddressMode.clampToEdge));
        writeSamplerDescriptor(samplers, linearSampler, SamplerDesc(minFilter: Filter.linear,
            magFilter: Filter.linear, mipFilter: Filter.nearest, addressU: AddressMode.clampToEdge,
            addressV: AddressMode.clampToEdge, addressW: AddressMode.clampToEdge));
        // P7: `framesInFlight` arenas of the old size per heap.
        staging = createGpuHeap(device, framesInFlight * stagingBytes);
        instances = createGpuHeap(device, framesInFlight * instanceBytes);
        roots = createGpuHeap(device, framesInFlight * ulong(maxRuns) * PainterRoot.sizeof);
        void ring(ref FrameBytes f, ulong bytes)
        {
            f.clock = clock;
            foreach (i, ref a; f.arenas)
                a = BumpRange!Bytes(i * bytes, bytes);
        }
        ring(stagingFrames, stagingBytes);
        ring(instanceFrames, instanceBytes);
        ring(rootFrames, ulong(maxRuns) * PainterRoot.sizeof);
        // P4: metallibs on macOS (the Metal backend), from the same Slang source.
        version (NgaMetal)
        {
            vertexCode = aligned(import("painter.vert.metallib"));
            fragmentCode = aligned(import("painter.frag.metallib"));
        }
        else
        {
            vertexCode = aligned(import("painter.vert.spv"));
            fragmentCode = aligned(import("painter.frag.spv"));
        }
    }

    /// P4a: everything destroyed, the device last. On macOS the Khronos
    /// layer aborts a process that leaves its device to exit (its static
    /// state is gone before the driver's own teardown runs).
    void release()
    {
        // Nothing GPU-visible may be freed unless the drain is confirmed: an
        // unconfirmed one leaves everything to the process's exit.
        const drained = drain();
        if (drained == Drain.unconfirmed)
        {
            stderr.writeln("release: waitIdle failed without draining the device; nothing is destroyed");
            return;
        }
        // P7: every retired texture and slot goes back, by a clock that no
        // longer asks the (possibly lost) timeline; then the live ones, which
        // the texture space destroys.
        releaseRetired();
        if (drained == Drain.lost)
            stderr.writefln("release: the device was lost; after the drain, %s retired textures and slots "
                ~ "still queued went back", returnedAfterDrain);
        foreach (ref h; held)
            textures.deallocate(h.placed);
        if (target !is null)
        {
            destroyRenderView(targetView);
            destroyTexture(target);
            destroyTextureHeap(targetHeap);
            destroyGpuHeap(readback);
        }
        foreach (pair; psos)
            foreach (pso; pair)
                destroyPso(pso);
        destroyCommandPool(pool);
        destroyTimelineSemaphore(timeline.semaphore);
        destroyGpuHeap(roots);
        destroyGpuHeap(instances);
        destroyGpuHeap(staging);
        destroySamplerDescriptorHeap(samplers);
        destroyTextureDescriptorHeap(textureSlots_);
        destroyTextureHeap(textureHeap);
        destroyDevice(device);
    }

    /**
    Drains the device with `waitIdle`. `none` and `deviceLost` (which on a lost
    device returns only once nothing runs) confirm that nothing reads
    anything any more: the clocks then report every point reached. Any other
    error confirms nothing. After a drain the painter is only released.
    */
    Drain drain()
    {
        version (NgaMetal) {}
        else if (failDrains)
        {
            // `--fail-drains N`: the next N drains' waits fail.
            injectWaitIdleFailures(device, failDrains);
            failDrains = 0;
        }
        const error = outcome!waitIdle(device);
        if (error != GpuError.none && error != GpuError.deviceLost)
            return Drain.unconfirmed;
        clockState.drained = true;
        return error == GpuError.none ? Drain.idle : Drain.lost;
    }

    /**
    After a confirmed drain: returns everything retired — what the frame
    being abandoned replaced, what could not be queued, and every queued
    texture and slot — without consulting a timeline. The number of queued
    items that were still pending.
    */
    size_t releaseRetired()
    in (clockState.drained, "release retired items only after a confirmed drain")
    {
        foreach (ref h; replaced)
        {
            const ok = textures.deallocate(h.placed) && slots.deallocate(Extent!Slots(h.slot, 1));
            assert(ok, "a space refused what it gave");
        }
        replaced.length = 0;
        returnOverdue();
        const pending = textures.pending + slots.pending;
        textures.collect();
        slots.collect();
        assert(textures.pending == 0 && slots.pending == 0, "a drained clock leaves nothing pending");
        returnedAfterDrain += pending;
        return pending;
    }

    string deviceName() => fromStringz(getDeviceCaps(device).deviceName).idup;
    float timestampPeriodNs() => getDeviceCaps(device).timestampPeriodNs;

    // SPIR-V imported as a string is not 4-byte aligned (P1's porting notes).
    // A metallib's length need not be a multiple of 4, so copy into words
    // and keep the byte length.
    static const(ubyte)[] aligned(string code)
    {
        auto words = new uint[(code.length + 3) / 4];
        (cast(ubyte[]) words)[0 .. code.length] = cast(const(ubyte)[]) code;
        return (cast(const(ubyte)[]) words)[0 .. code.length];
    }

    PSO*[2] psoFor(Format f)
    {
        if (auto p = f in psos)
            return *p;
        PSO*[2] made;
        foreach (erase; 0 .. 2)
        {
            const component = BlendComponentState(source: erase ? BlendFactor.zero : BlendFactor.one,
                destination: BlendFactor.oneMinusSourceAlpha, operation: BlendOp.add);
            ColorTargetDesc[1] targets = [ColorTargetDesc(format: f,
                blend: BlendState(enabled: true, color: component, alpha: component))];
            made[erase] = createGraphicsPso(device, GraphicsPSODesc(
                vertex: ShaderStage(vertexCode, "vertexMain"),
                fragment: ShaderStage(fragmentCode, "fragmentMain"),
                colorTargets: targets[]));
            if (made[erase] is null)
                throw new Exception("createGraphicsPso failed");
        }
        psos[f] = made;
        return made;
    }

    /// P7: a slot texture, from the texture allocator.
    TextureAllocator.C makeSlotTexture(uint w, uint h, Format f)
    {
        const desc = TextureDesc(extent: Uint32x3(w, h, 1), format: f,
            usage: TextureUsage.sampled | TextureUsage.transferDestination);
        auto placed = textures.allocate(desc);
        if (!placed)
            throw new Exception("the texture heap is full");
        ++texturesMade;
        textureBytesMade += placed.extent.length;
        return placed;
    }

    /// P7: a slot, from the slot allocator.
    uint makeSlot()
    {
        const s = slots.allocate(1);
        if (!s)
            throw new Exception("out of texture descriptor slots");
        return cast(uint) s.offset;
    }

    /**
    P7: retires what this frame replaced at `at`, the point of its submission,
    once that submission has been made. The texture and its slot are queued
    separately; one that cannot be queued (`Retiring` out of host memory)
    stays the painter's, and is returned when the frame's wait reaches `at`,
    so neither is lost when only the other was queued.
    */
    void retireReplaced(ulong at)
    {
        clockState.ceiling = at - 1;
        scope (exit)
            clockState.ceiling = ulong.max;
        foreach (ref h; replaced)
        {
            if (!textures.deallocate(h.placed, at))
                overdueTextures ~= h.placed;
            if (!slots.deallocate(Extent!Slots(h.slot, 1), at))
                overdueSlots ~= h.slot;
        }
        replaced.length = 0;
    }

    /// P7: what could not be queued, returned now: the caller has waited for
    /// its point, or drained the device.
    void returnOverdue()
    {
        foreach (p; overdueTextures)
        {
            const ok = textures.deallocate(p);
            assert(ok, "the texture space refused a texture it placed");
        }
        foreach (s; overdueSlots)
        {
            const ok = slots.deallocate(Extent!Slots(s, 1));
            assert(ok, "the slot space refused a slot it gave");
        }
        overdueTextures.length = 0;
        overdueSlots.length = 0;
    }

    /**
    A frame that failed before its submission was made, or whose wait
    failed. Its arenas begun end at the last point submitted (bookkeeping
    only: the painter is released next). When the drain is confirmed, what
    the frame replaced and everything retired go back at once; when it is
    not, they stay, and `release` frees nothing.
    */
    void abandon(FrameBytes*[] begun)
    {
        foreach (ring; begun)
            ring.end(timeline.value);
        if (drain() != Drain.unconfirmed)
            releaseRetired();
    }

    /// Throws if a clock's query has failed.
    void expectClock()
    {
        expect(clockState.failure, "queryTimeline");
    }

    /// The render target, bump-placed in a heap of its own.
    Texture* makeTexture(uint w, uint h, Format f, TextureUsage usage, ref TextureHeap heap, ref ulong top)
    {
        const desc = TextureDesc(extent: Uint32x3(w, h, 1), format: f, usage: usage);
        const sa = getTextureSizeAlign(device, desc);
        top = (top + sa.align_ - 1) / sa.align_ * sa.align_;
        if (top + sa.size > heap.size)
            throw new Exception("the texture heap is full");
        auto t = createTexture(device, desc, heap, top);
        if (t is null)
            throw new Exception("createTexture failed");
        top += sa.size;
        fresh ~= t;
        return t;
    }

    void ensureTarget(uint w, uint h, Format f)
    {
        if (target !is null && w == targetWidth && h == targetHeight && f == targetFormat)
            return;
        expect(outcome!waitIdle(device), "waitIdle");
        if (target !is null)
        {
            destroyRenderView(targetView);
            destroyTexture(target);
            destroyTextureHeap(targetHeap);
            destroyGpuHeap(readback);
        }
        const desc = TextureDesc(extent: Uint32x3(w, h, 1), format: f,
            usage: TextureUsage.colorAttachment | TextureUsage.transferSource);
        targetHeap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        ulong top;
        target = makeTexture(w, h, f, desc.usage, targetHeap, top);
        targetView = createRenderView(target);
        readback = createGpuHeap(device, ulong(w) * h * 4, MemoryType.readback);
        targetWidth = w;
        targetHeight = h;
        targetFormat = f;
    }

    /// The placeholder, slot 0: one transparent texel.
    void ensurePlaceholder(CommandBuffer* commands)
    {
        if (0 in held)
            return;
        auto placed = makeSlotTexture(1, 1, Format.rgba8Unorm);
        auto t = placed.handle;
        writeTextureDescriptor(textureSlots_, placeholderSlot, t, TextureDescriptorType.sampled);
        held[0] = Held(placed, placeholderSlot, 1, 1, Format.rgba8Unorm);
        initializeTexture(commands, t);
        const e = stagingFrames.alignedAllocate(4, 256);
        (cast(uint*)(staging.range.cpu + e.offset))[0] = 0;
        copyMemoryToTexture(commands, GpuRange(staging.range.gpu + e.offset, 4), t);
    }

    static ulong key(TapTexture which, uint index) => (ulong(which) + 1) << 32 | index;

    /// Stages `u` and records its copy; makes (or remakes) the texture it lands in.
    void upload(CommandBuffer* commands, in Upload u)
    {
        const h = u.header;
        Format f;
        const(ubyte)[] bytes = u.data;
        ubyte[] converted;
        final switch (h.which)
        {
            case TapTexture.coveragePage: f = Format.r8Unorm; break;
            case TapTexture.colourPage: f = Format.rgba8Unorm; break;
            case TapTexture.geometry: f = Format.rgba32Float; break;
            case TapTexture.image:
                // As `Uploads.stage` converts it, by the same functions.
                if (h.texels == Texels.premultiplyHalf)
                {
                    f = Format.rgba16Float;
                    converted = new ubyte[bytes.length * 2];
                    premultiplyRgbaHalf(converted, bytes);
                }
                else
                {
                    f = Format.rgba8Unorm;
                    converted = new ubyte[bytes.length];
                    if (h.texels == Texels.premultiply)
                        premultiplyRgba(converted, bytes);
                    else
                        converted[] = bytes[];
                }
                bytes = converted;
                break;
        }
        // The geometry sheet is made 512 × 256 and filled from its top.
        const tw = h.which == TapTexture.geometry ? 512 : h.textureWidth;
        const th = h.which == TapTexture.geometry ? 256 : h.textureHeight;
        const k = key(h.which, h.index);
        auto existing = k in held;
        const whole = h.x == 0 && h.y == 0 && h.width == tw && h.height == th;
        if (existing is null || existing.width != tw || existing.height != th || existing.format != f
            || (whole && h.which != TapTexture.geometry))
        {
            // A new texture (a new atlas page generation, a replaced image):
            // a fresh slot, so no draw recorded earlier reads a remade one.
            // P7: the one it replaces, and its slot, retire at this
            // submission once it is made (`retireReplaced`). The new one is
            // made first, so a failure leaves the old one held.
            auto placed = makeSlotTexture(tw, th, f);
            uint slot;
            {
                scope (failure)
                    textures.deallocate(placed);
                slot = makeSlot();
            }
            if (existing !is null)
                replaced ~= *existing;
            auto t = placed.handle;
            writeTextureDescriptor(textureSlots_, slot, t, TextureDescriptorType.sampled);
            held[k] = Held(placed, slot, tw, th, f);
            initializeTexture(commands, t);
        }
        auto t = held[k].placed.handle;
        const e = stagingFrames.alignedAllocate(bytes.length, 256);
        if (!e)
            throw new Exception("the staging heap is full");
        memcpy(staging.range.cpu + e.offset, bytes.ptr, bytes.length);
        copyMemoryToTexture(commands, GpuRange(staging.range.gpu + e.offset, bytes.length), t,
            TextureCopyDesc(offset: Uint32x3(h.x, h.y, 0), extent: Uint32x3(h.width, h.height, 1)));
    }

    uint slotOf(TapTexture which, uint number)
    {
        // Draw runs number atlas pages from 1 and images from 1; 0 is none.
        if (number == 0)
            return placeholderSlot;
        const index = which == TapTexture.image ? number : number - 1;
        auto h = key(which, index) in held;
        return h is null ? placeholderSlot : h.slot;
    }

    struct Timing
    {
        ulong recordNs;
        double gpuUs;
        ulong copyNs; /// of it, copying the records into the instance heap
    }

    /// Draws `f`, its uploads first when `uploads`; reads it back when `back`.
    Timing draw(in Frame f, bool uploads, bool back)
    {
        const h = f.header;
        if (h.turn % 4 != 0)
            throw new Exception("turned targets are not implemented");
        const dw = h.drawn.width ? h.drawn.width : h.extent.width;
        const dh = h.drawn.height ? h.drawn.height : h.extent.height;
        const tf = formatOf(h.format);
        ensureTarget(h.extent.width, h.extent.height, tf);
        auto pso = psoFor(tf);
        assert(!clockState.drained, "the painter was drained after a failure: release it");
        resetCommandPool(pool);
        ulong[2] stamps;

        // P7: each per-frame heap's next arena, once the GPU is done with it.
        // Until the submission is made, a failure abandons the frame; after,
        // its arenas and retirements belong to the submission's point.
        auto rings = [&stagingFrames, &instanceFrames, &rootFrames];
        size_t begun;
        bool submitted;
        scope (failure)
            abandon(submitted ? null : rings[0 .. begun]);
        foreach (ring; rings)
        {
            while (!ring.begin())
            {
                expect(outcome!waitTimeline(TimelinePoint(timeline.semaphore, ring.waitPoint)), "waitTimeline");
                expectClock();
            }
            ++begun;
        }
        expectClock();
        const t0 = MonoTime.currTime;
        // The uploads first: they make the textures the runs name.
        auto commands = beginCommands(pool);
        // From the command buffer's start, as `p2-replay` times the canvas's.
        writeTimestamp(commands, &stamps[0]);
        ensurePlaceholder(commands);
        if (uploads)
            foreach (ref u; f.uploads)
                upload(commands, u);
        // The records, as the canvas's batcher left them, into GPU-visible memory.
        const bytes = f.instances.length * Instance.sizeof;
        const records = instanceFrames.alignedAllocate(bytes ? bytes : 1, 256);
        if (!records)
            throw new Exception("the instance heap is full");
        const tc = MonoTime.currTime;
        memcpy(instances.range.cpu + records.offset, f.instances.ptr, bytes);
        const copyNs = (MonoTime.currTime - tc).total!"nsecs";
        // One root per run.
        const rootExtent = rootFrames.alignedAllocate(max(f.runs.length, 1) * PainterRoot.sizeof, 256);
        if (!rootExtent)
            throw new Exception("too many runs");
        auto rootCpu = cast(PainterRoot*)(roots.range.cpu + rootExtent.offset);
        foreach (i, ref run; f.runs)
        {
            const direct = (run.images.coveragePage & h.directCoverageFlag) != 0;
            if (direct)
                throw new Exception("geometry-coverage glyph runs are not implemented");
            rootCpu[i] = PainterRoot(instances.range.gpu + records.offset, [h.view.extent.x, h.view.extent.y], h.view.srgb,
                h.view.turn, slotOf(TapTexture.coveragePage, run.images.coveragePage),
                slotOf(TapTexture.colourPage, run.images.colourPage),
                slotOf(TapTexture.image, run.images.image), nearestSampler, linearSampler);
        }

        foreach (t; fresh)
            initializeTexture(commands, t);
        fresh = null;
        barrier(commands, Stage.transfer | Stage.allCommands, Access.transferWrite,
            Stage.fragment | Stage.colorOutput, Access.shaderRead | Access.colorWrite);
        const g = h.ground;
        const clear = h.transparent ? ClearColor(0, 0, 0, 0)
            : ClearColor(g.r / 255.0f, g.g / 255.0f, g.b / 255.0f, 1);
        const color = ColorAttachment(renderView: targetView, load: LoadOp.clear, clear: clear);
        beginRenderPass(commands, RenderingDesc(colors: (&color)[0 .. 1]));
        setViewport(commands, Viewport(width: dw, height: dh));
        setTextureDescriptorHeap(commands, textureSlots_);
        setSamplerDescriptorHeap(commands, samplers);
        int bound = -1;
        foreach (i, ref run; f.runs)
        {
            if (run.count == 0)
                continue;
            if (bound != run.erase)
            {
                bindPso(commands, pso[run.erase]);
                bound = run.erase;
            }
            const s = run.scissor;
            setScissor(commands, Scissor(max(s.x, 0), max(s.y, 0), max(s.w, 0), max(s.h, 0)));
            nga.draw(commands, roots.range.gpu + rootExtent.offset + i * PainterRoot.sizeof, 6, run.count, 0,
                run.first);
        }
        endRenderPass(commands);
        writeTimestamp(commands, &stamps[1]);
        if (back)
        {
            barrier(commands, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
            copyTextureToMemory(commands, target, gpuRange(readback));
            barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        }
        endCommands(commands);
        const t1 = MonoTime.currTime;
        // The completion point is committed — the arenas end at it, what the
        // frame replaced retires at it, the timeline moves to it — only once
        // the submission that signals it has been made.
        const at = timeline.value + 1;
        expect(outcome!submit(device, SubmitDesc(commands: (&commands)[0 .. 1],
            completion: TimelinePoint(timeline.semaphore, at))), "submit");
        foreach (ring; rings)
            ring.end(at);
        retireReplaced(at);
        timeline.value = at;
        submitted = true;
        expect(outcome!waitTimeline(timeline), "waitTimeline");
        returnOverdue();
        expectClock();
        readTimestamps(pool);
        return Timing((t1 - t0).total!"nsecs", (stamps[1] - stamps[0]) * timestampPeriodNs / 1000.0, copyNs);
    }

    /// The drawn corner of the target, as RGBA.
    ubyte[] pixels(in Frame f)
    {
        const h = f.header;
        const dw = h.drawn.width ? h.drawn.width : h.extent.width;
        const dh = h.drawn.height ? h.drawn.height : h.extent.height;
        const all = (cast(const(ubyte)*) readback.range.cpu)[0 .. size_t(targetWidth) * targetHeight * 4];
        auto o = new ubyte[size_t(dw) * dh * 4];
        foreach (y; 0 .. dh)
            o[y * dw * 4 .. (y + 1) * dw * 4] = all[y * targetWidth * 4 .. (y * targetWidth + dw) * 4];
        if (targetFormat == Format.bgra8Unorm || targetFormat == Format.bgra8Srgb)
            for (size_t i = 0; i < o.length; i += 4)
            {
                const b = o[i];
                o[i] = o[i + 2];
                o[i + 2] = b;
            }
        return o;
    }
}

Format formatOf(VkFormat f)
{
    with (VkFormat) switch (f)
    {
        case VK_FORMAT_B8G8R8A8_UNORM: return Format.bgra8Unorm;
        case VK_FORMAT_B8G8R8A8_SRGB: return Format.bgra8Srgb;
        case VK_FORMAT_R8G8B8A8_UNORM: return Format.rgba8Unorm;
        case VK_FORMAT_R8G8B8A8_SRGB: return Format.rgba8Srgb;
        default: throw new Exception(format("target format %s is not implemented", f));
    }
}

const(char)[] fromStringz(const(char)* p)
{
    size_t n;
    while (p[n] != 0)
        ++n;
    return p[0 .. n];
}

// The frame's records by kind (`QuadKind`), as "kind:count".
string kinds(in Frame f)
{
    static immutable names = ["solid", "rounded", "arrow", "glyph", "colourGlyph", "image", "shadow", "outside"];
    size_t[8] n;
    size_t mapped;
    foreach (ref q; f.instances)
    {
        const k = cast(int) q.shape.x;
        if (k >= 0 && k < 8)
            ++n[k];
        if (k == 5 && q.shape.y > 0.5f)
            ++mapped;
    }
    string s;
    foreach (i, c; n)
        if (c)
            s ~= format("%s%s:%s", s.length ? " " : "", names[i], c);
    return mapped ? s ~ format(" (mapped images:%s)", mapped) : s;
}

size_t erases(in Frame f)
{
    size_t n;
    foreach (ref r; f.runs)
        n += r.erase;
    return n;
}

int main(string[] args)
{
    import std.getopt : getopt;

    string reference, outDir, name;
    uint timeRuns, repeat, loseAt, loseAfter, failDrains;
    getopt(args, "reference", &reference, "out", &outDir, "time", &timeRuns, "name", &name, "repeat", &repeat,
        "lose-at", &loseAt, "lose-after", &loseAfter, "fail-drains", &failDrains);
    if (args.length != 2)
    {
        stderr.writeln("usage: p2-painter FRAMES.p2l [--reference DIR] [--out DIR] [--time N] [--name NAME] [--repeat N] [--lose-at N | --lose-after N] [--fail-drains N]");
        return 2;
    }
    if (!name.length)
        name = baseName(args[1]).stripExtension;
    const frames = readLowered(cast(const(ubyte)[]) read(args[1]));
    auto painter = new Painter;
    if (loseAt || loseAfter)
    {
        version (NgaMetal)
            throw new Exception("--lose-at, --lose-after: the Metal backend cannot inject a loss");
        else if (loseAt)
            injectDeviceLoss(painter.device, loseAt);
        else
            injectDeviceLoss(painter.device, loseAfter, afterSubmit: true);
    }
    painter.failDrains = failDrains;
    // A failed GPU call ends the run: reported, everything released.
    scope (failure)
        painter.release();
    if (outDir.length)
        mkdirRecurse(outDir);
    writefln("# %s on %s, %s frames", name, painter.deviceName, frames.length);
    if (timeRuns)
        writefln("%-24s %5s %6s %8s %12s %10s %10s", "frame", "runs", "quads", "uploads", "record µs", "GPU µs",
            "copy µs");
    ubyte[][] firstPass; // P7: each frame as the first pass drew it
    foreach (ref f; frames)
    {
        const first = painter.draw(f, true, true);
        auto got = painter.pixels(f);
        if (repeat)
            firstPass ~= got;
        const label = format("%s/f%03d", name, f.header.frame);
        if (outDir.length)
            write(buildPath(outDir, format("f%03d.png", f.header.frame)),
                encodePng(got, f.header.drawn.width ? f.header.drawn.width : f.header.extent.width,
                    f.header.drawn.height ? f.header.drawn.height : f.header.extent.height));
        string verdict;
        if (reference.length)
        {
            const refPath = buildPath(reference, format("f%03d.png", f.header.frame));
            const want = loadPng(refPath);
            const mine = Rgba(want.width, want.height, got);
            const d = compare(mine, want);
            verdict = d.toString;
            if (outDir.length && d.exact != d.pixels)
                write(buildPath(outDir, format("f%03d-diff.png", f.header.frame)),
                    encodePng(diffImage(mine, want), want.width, want.height));
        }
        if (timeRuns)
        {
            ulong[] record, copy;
            double[] gpu;
            foreach (_; 0 .. timeRuns)
            {
                const t = painter.draw(f, false, false);
                record ~= t.recordNs;
                gpu ~= t.gpuUs;
                copy ~= t.copyNs;
            }
            sort(record);
            sort(gpu);
            sort(copy);
            size_t ups;
            foreach (ref u; f.uploads)
                ups += u.data.length;
            writefln("%-24s %5s %6s %8s %12.1f %10.1f %10.1f", label, f.runs.length, f.instances.length, ups,
                record[$ / 2] / 1000.0, gpu[$ / 2], copy[$ / 2] / 1000.0);
        }
        else
            writefln("%s: %s runs (%s erase), %s quads [%s], %s uploads: %s", label, f.runs.length,
                erases(f), f.instances.length, kinds(f), f.uploads.length, verdict);
    }
    // P7: the whole recording again, uploads included; what the heaps hold.
    if (repeat)
        writefln("%-24s %9s %14s %16s %7s %8s %12s %10s", "pass", "textures", "live MiB", "heap free MiB", "slots",
            "pending", "made MiB", "same px");
    foreach (pass; 0 .. repeat)
    {
        // Every frame read back and compared with the first pass's drawing of
        // it: recycled textures and slots must draw the same pixels.
        size_t same;
        foreach (i, ref f; frames)
        {
            painter.draw(f, true, true);
            same += painter.pixels(f) == firstPass[i];
        }
        writefln("%-24s %9s %14.1f %16.1f %7s %8s %12.1f %10s", format("%s/pass%s", name, pass + 1),
            painter.held.length, (textureHeapBytes - painter.textures.available) / 1048576.0,
            painter.textures.available / 1048576.0, textureSlots - painter.slots.available,
            painter.textures.pending + painter.slots.pending, painter.textureBytesMade / 1048576.0,
            format("%s/%s", same, frames.length));
    }
    painter.release();
    return 0;
}
