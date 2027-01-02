/**
What recording, submission and retiring allocate, in each domain there is
(RHG8, oracle 29): the library's own host allocator, every `malloc` of the
process, and what the driver asks of the `VkAllocationCallbacks` it was given.

The library must ask for nothing once a pool and a queue are reserved. What a
driver or a layer asks for is outside that promise, and is only counted apart.
*/
module sparkles.rhi.vulkan.allocation_test;

version (unittest):

import core.atomic : atomicLoad, atomicOp;
import core.stdc.stdlib : cFree = free, cMalloc = malloc;
import core.stdc.string : memcpy;
import std.meta : AliasSeq;

import sparkles.rhi;
import sparkles.rhi.host : allocations;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.hooks : Event, insideDriver, TestHooks;
import sparkles.rhi.vulkan.kit_test : anyAccess, Kit, whole;
import sparkles.rhi.vulkan.scenes_test : Canvas, combined, everything, scenePso;
import sparkles.rhi.vulkan.shaders_test : binary, SlotsRoot, SlotUse;
import sparkles.rhi.vulkan.slots_test : Slots;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

private:

// ---------------------------------------------------------------------------
// Counting

// A sanitizer has a `malloc` of its own.
version (LDC_AddressSanitizer)
    enum countsMalloc = false;
else version (LDC_ThreadSanitizer)
    enum countsMalloc = false;
else version (CRuntime_Glibc)
    enum countsMalloc = true;
else
    enum countsMalloc = false;

/// This thread's requests to `malloc` and its kin: outside the driver's calls,
/// and inside them.
uint[2] mallocs;

/// A definition in the executable comes before the C library's, for the driver
/// and the layers too.
static if (countsMalloc)
{
    extern (C) @system nothrow @nogc
    {
        void* __libc_malloc(size_t);
        void* __libc_calloc(size_t, size_t);
        void* __libc_realloc(void*, size_t);
        void* __libc_memalign(size_t, size_t);

        void* malloc(size_t size)
        {
            ++mallocs[insideDriver != 0];
            return __libc_malloc(size);
        }

        void* calloc(size_t count, size_t size)
        {
            ++mallocs[insideDriver != 0];
            return __libc_calloc(count, size);
        }

        void* realloc(void* p, size_t size)
        {
            ++mallocs[insideDriver != 0];
            return __libc_realloc(p, size);
        }

        void* memalign(size_t alignment, size_t size)
        {
            ++mallocs[insideDriver != 0];
            return __libc_memalign(alignment, size);
        }

        void* aligned_alloc(size_t alignment, size_t size) => memalign(alignment, size);

        int posix_memalign(void** p, size_t alignment, size_t size)
        {
            import core.stdc.errno : ENOMEM;

            auto made = memalign(alignment, size);
            if (made is null)
                return ENOMEM;
            *p = made;
            return 0;
        }
    }
}

/// The callbacks a driver allocates with. Any of its threads may call them.
struct DriverHeap
{
@system nothrow @nogc:
    shared uint[VK_SYSTEM_ALLOCATION_SCOPE_INSTANCE + 1] asked; /// By scope.
    shared uint refuse; /// Nonzero: what is asked for is refused.

    /// Before each block: where it begins, and how long it is.
    private struct Head
    {
        void* block;
        size_t size;
    }

    VkAllocationCallbacks callbacks() return
    {
        VkAllocationCallbacks all = { pUserData: &this, pfnAllocation: &allocate, pfnReallocation: &reallocate,
            pfnFree: &release };
        return all;
    }

    uint total()
    {
        uint sum;
        foreach (ref n; asked)
            sum += atomicLoad(n);
        return sum;
    }

extern (C) static private:
    void* allocate(void* self, size_t size, size_t alignment, VkSystemAllocationScope kind)
    {
        auto heap = cast(DriverHeap*) self;
        atomicOp!"+="(heap.asked[kind], 1);
        if (size == 0 || atomicLoad(heap.refuse))
            return null;
        if (alignment < Head.alignof)
            alignment = Head.alignof;
        auto block = cMalloc(size + alignment + Head.sizeof);
        if (block is null)
            return null;
        const at = (cast(size_t) block + Head.sizeof + alignment - 1) & ~(alignment - 1);
        (cast(Head*) at)[-1] = Head(block, size);
        return cast(void*) at;
    }

    void* reallocate(void* self, void* old, size_t size, size_t alignment, VkSystemAllocationScope kind)
    {
        auto made = size == 0 ? null : allocate(self, size, alignment, kind);
        if (old !is null && made !is null)
        {
            const before = (cast(Head*) old)[-1].size;
            memcpy(made, old, before < size ? before : size);
        }
        if (made !is null || size == 0)
            release(self, old);
        return made;
    }

    void release(void*, void* p)
    {
        if (p !is null)
            cFree((cast(Head*) p)[-1].block);
    }
}

/// What was asked for, so far or between two readings.
struct Counts
{
    uint host; /// The library's own allocator.
    uint outside; /// `malloc`, outside the driver's calls.
    uint inside; /// ditto: inside them
    uint driver; /// The driver's, through the callbacks; of any thread.

    static Counts now(ref DriverHeap heap) nothrow @nogc
        => Counts(allocations, mallocs[0], mallocs[1], heap.total);

    Counts opBinary(string op : "-")(in Counts b) const nothrow @nogc
        => Counts(host - b.host, outside - b.outside, inside - b.inside, driver - b.driver);

    /// The library itself asked for nothing.
    bool quiet() const nothrow @nogc => host == 0 && outside == 0;
}

// ---------------------------------------------------------------------------
// What is counted

/// Everything a program records, over objects made before.
struct Program
{
    Device* device;
    CommandPool* pool;
    Timeline* timeline;
    TextureDescriptorHeap* textures;
    SamplerDescriptorHeap* samplers;
    Pso* compute, raster;
    Pso* mesh; /// Where the device has mesh shading.
    DepthStencilState* state;
    Texture* a, b;
    TextureRegion region; /// All of either.
    RenderPassDesc pass;
    GpuHeap upload, local, back;
    ulong root, computeRoot;
    RetireQueue* retired;

    /// Records one of each.
    void record(CommandBuffer* c) nothrow @nogc
    {
        void settle()
        {
            barrier(c, Stage.allCommands, anyAccess, Stage.allCommands, anyAccess);
        }

        const indices = upload.range(1 << 16, 12), zeros = upload.range(1 << 17, 64);
        settle();
        initializeTexture(c, b);
        settle();
        copyMemory(c, local.range(0, 64), upload.range(0, 64));
        copyMemoryToTexture(c, a, region, upload.range(0, 64));
        settle();
        copyTexture(c, b, region, a, region);
        settle();
        blitTexture(c, a, region, b, region);
        settle();
        copyTextureToMemory(c, back.range(0, 64), a, region);
        setTextureDescriptorHeap(c, textures);
        setSamplerDescriptorHeap(c, samplers);
        bindPso(c, compute);
        dispatch(c, computeRoot, Uint32x3(1, 1, 1));
        dispatchIndirect(c, computeRoot, zeros);
        settle();
        writeTimestamp(c, 0, Stage.compute);
        beginRenderPass(c, pass);
        bindPso(c, raster);
        setViewport(c, Viewport(0, 0, 8, 8));
        setScissor(c, Scissor(0, 0, 8, 8));
        setDepthStencil(c, state);
        setBlendConstants(c, [0, 0, 0, 0]);
        draw(c, root, DrawDesc(3));
        drawIndexed(c, root, indices, IndexType.uint32, DrawIndexedDesc(3));
        drawIndirect(c, root, IndirectRange(zeros, 2));
        drawIndexedIndirect(c, root, indices, IndexType.uint16, IndirectRange(zeros, 2));
        if (mesh !is null)
        {
            bindPso(c, mesh);
            drawMesh(c, 0, Uint32x3(1, 1, 1));
        }
        endRenderPass(c);
    }

    /// Writes descriptors, records, submits, waits, retires and collects, reads
    /// the time and resets.
    bool run(ulong value) nothrow @nogc
    {
        static void nothing(void*) nothrow @nogc {}

        bool ok = writeTextureDescriptor(textures, 0, a) == GpuError.none
            && copyTextureDescriptors(textures, 1, textures, 0, 1) == GpuError.none
            && writeSampler(samplers, 0) == GpuError.none
            && copySamplers(samplers, 1, samplers, 0, 1) == GpuError.none;
        auto c = beginCommands(pool);
        record(c);
        ok &= endCommands(c) == GpuError.none;
        CommandBuffer*[1] buffers = [c];
        TimelinePoint[1] waits = [TimelinePoint(timeline, value - 1)];
        SubmitDesc desc = { commandBuffers: buffers[], waits: waits[], completion: TimelinePoint(timeline, value) };
        ok &= submit(device, desc) == GpuError.none && retired.retire(desc.completion, Release(&nothing));
        ulong seen;
        ok &= waitTimeline(desc.completion) == GpuError.none && queryTimeline(timeline, seen) == GpuError.none;
        ok &= retired.collect() == GpuError.none && !readTimestamp(c, 0).isNull;
        return ok && resetCommandPool(pool) == GpuError.none;
    }
}

Program programOf(ref Kit k)
{
    auto slots = Slots.make(k);
    auto canvas = Canvas.make(k, deep: true);
    auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm));
    desc.depthStencilFormat = combined(k);
    TextureDesc image = { extent: Uint32x3(4, 4, 1), usage: TextureUsage.sampled | TextureUsage.storage
        | TextureUsage.transferDestination | TextureUsage.transferSource };
    k.upload.cpu[0 .. 1 << 20] = 0;
    Program p = { device: k.device, pool: k.pool, timeline: createTimeline(k.device), textures: slots.textures,
        samplers: slots.samplers, compute: slots.pso, raster: k.pso(desc),
        state: createDepthStencilState(k.device, DepthStencilDesc.init), a: k.texture(image), b: k.texture(image),
        region: whole(4, 4), pass: canvas.pass, upload: k.upload, local: k.local, back: k.back,
        root: canvas.root([everything], [[1, 1, 1, 1]], [0.5]), computeRoot: k.upload.address + (1 << 18),
        retired: new RetireQueue };
    p.retired.clock.device = k.device;
    assert(p.timeline && p.state && p.retired.reserve(1));
    if (k.f.caps.meshShading)
        p.mesh = k.pso(RasterPsoDesc(task: ShaderStage(binary!"mesh.task", "taskMain"),
            mesh: ShaderStage(binary!"mesh.mesh", "meshMain"), fragment: ShaderStage(binary!"mesh.frag", "fragmentMain"),
            colorTargets: desc.colorTargets, depthStencilFormat: desc.depthStencilFormat));
    k.atEnd({
        destroyTimeline(p.timeline);
        destroyDepthStencilState(p.state);
        destroy(*p.retired);
    });
    *cast(SlotsRoot*) &k.upload.cpu[1 << 18] = SlotsRoot(GpuPointer!Float4(k.local.address + 4096), 1, 0, SlotUse.load);
    return p;
}

/// The first round a device runs and the later ones ask for nothing, in any
/// domain that is the library's.
static foreach (gpu; AliasSeq!(Gpu.discrete, Gpu.lavapipe))
    @("rhi.vulkan.allocation.recording." ~ __traits(identifier, gpu))
    @system unittest
    {
        DriverHeap heap;
        auto callbacks = heap.callbacks;
        auto hooks = new TestHooks;
        hooks.allocator = &callbacks;
        const atStart = Counts.now(heap);
        auto k = Kit.make(gpu, hooks, DeviceDesc.init, 0, CommandPoolDesc(commandBuffers: 1, timestamps: 1));
        auto p = programOf(k);
        const made = Counts.now(heap) - atStart;
        assert(made.host != 0 && made.driver != 0, "what makes the objects is counted");
        static if (countsMalloc)
            assert(made.outside != 0 && made.inside != 0, "`malloc` is counted");

        Counts[4] rounds;
        bool ok = true;
        foreach (i, ref round; rounds)
        {
            const before = Counts.now(heap);
            ok &= p.run(i + 1);
            round = Counts.now(heap) - before;
        }
        assert(ok, k.f.sink.last.idup);
        foreach (ref round; rounds)
            assert(round.quiet);
    }

/// One past each reservation: `outOfMemory`, no native call, and still nothing
/// asked for, in any domain.
@("rhi.vulkan.allocation.onePast")
@system unittest
{
    DriverHeap heap;
    auto callbacks = heap.callbacks;
    auto hooks = new TestHooks;
    hooks.allocator = &callbacks;
    hooks.events = new Event[4096];
    auto k = Kit.make(Gpu.lavapipe, hooks, DeviceDesc(queueReservation: QueueReservation(1, 1)), 0,
        CommandPoolDesc(commandBuffers: 2, commands: 3));
    auto later = createTimeline(k.device);
    k.atEnd({ destroyTimeline(later); });
    RetireQueue queue;
    queue.clock.device = k.device;
    assert(queue.reserve(1));
    auto first = beginCommands(k.pool), second = beginCommands(k.pool);
    auto device = k.device;
    auto timeline = k.timeline;
    void copy(CommandBuffer* c) nothrow @nogc => copyMemory(c, k.local.range(0, 8), k.upload.range(0, 8));
    foreach (_; 0 .. 3)
        copy(first);
    assert(endCommands(first) == GpuError.none);

    GpuError go(scope CommandBuffer*[] buffers, scope TimelinePoint[] waits = null) nothrow @nogc
    {
        SubmitDesc desc = { commandBuffers: buffers, waits: waits, completion: TimelinePoint(later, 1) };
        return submit(device, desc);
    }

    /// What `call` gives, having asked for nothing and called nothing native.
    void refused(scope GpuError delegate() nothrow @nogc call, size_t line = __LINE__)
    {
        import std.conv : text;

        const before = Counts.now(heap);
        hooks.clearLog();
        const error = call();
        const asked = Counts.now(heap) - before;
        const at = text(line, ": ", error, ", ", asked);
        assert(error == GpuError.outOfMemory && asked == Counts.init && hooks.count("QueueSubmit2") == 0, at);
    }

    refused({
        copy(second); // a command
        return endCommands(second);
    });
    refused(() => endCommands(beginCommands(k.pool))); // a command buffer
    CommandBuffer*[1] one = [first], poisoned = [second];
    refused(() => go(poisoned[]));
    assert(reservePool(k.pool, 1, 0) == GpuError.none);
    auto third = beginCommands(k.pool);
    assert(endCommands(third) == GpuError.none);
    CommandBuffer*[2] two = [first, third];
    refused(() => go(two[])); // the queue's, of buffers
    TimelinePoint[2] waits = [TimelinePoint(later, 0), TimelinePoint(timeline, 0)];
    refused(() => go(one[], waits[])); // and of waits

    static void nothing(void*) nothrow @nogc {}
    const before = Counts.now(heap);
    bool held = queue.retire(TimelinePoint(later, 1), Release(&nothing));
    held &= !queue.retire(TimelinePoint(later, 1), Release(&nothing));
    assert((Counts.now(heap) - before) == Counts.init && held, "a retire queue takes what it reserved");

    // None of it was committed: the same buffer and point are good.
    assert(go(one[], waits[0 .. 1]) == GpuError.none && waitTimeline(TimelinePoint(later, 1)) == GpuError.none);
    assert(queue.collect() == GpuError.none);
}
