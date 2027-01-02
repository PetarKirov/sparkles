/**
What the tests that draw and copy share: a device with a pool, a timeline and
memory of each kind, and everything they make, destroyed with the test.
*/
module sparkles.rhi.vulkan.kit_test;

version (unittest):

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Fixture, Gpu, open;
import sparkles.rhi.vulkan.hooks : TestHooks;

/// Every access a command may make, for a barrier before whatever comes.
enum Access anyAccess = Access.transferRead | Access.transferWrite | Access.shaderRead | Access.shaderWrite
    | Access.colorRead | Access.colorWrite | Access.depthStencilRead | Access.depthStencilWrite
    | Access.indirectRead | Access.indexRead | Access.descriptorRead;

/// ditto
struct Kit
{
    Fixture f;
    uint queue;
    Timeline* timeline;
    CommandPool* pool;
    ulong last; /// The last value submitted.
    GpuHeap upload; /// The CPU writes it.
    GpuHeap local; /// Only the GPU uses it.
    GpuHeap back; /// The CPU reads it.
    private void delegate()[] undo;

    @disable this(this);

    static Kit make(Gpu gpu, TestHooks* hooks = null, DeviceDesc desc = DeviceDesc.init, uint queue = 0,
        CommandPoolDesc pool = CommandPoolDesc.init, string file = __FILE__, size_t line = __LINE__)
    {
        enum bytes = 1 << 20;
        auto kit = Kit(open(gpu, hooks, desc, file, line), queue);
        kit.timeline = createTimeline(kit.device, queue);
        pool.queue = queue;
        kit.pool = createCommandPool(kit.device, pool);
        kit.upload = createGpuHeap(kit.device, bytes);
        kit.local = createGpuHeap(kit.device, bytes, MemoryType.gpuOnly);
        kit.back = createGpuHeap(kit.device, bytes, MemoryType.readback);
        assert(kit.timeline && kit.pool && kit.upload && kit.local && kit.back);
        return kit;
    }

    ~this()
    {
        if (f.device is null)
            return;
        cast(void) waitIdle(device);
        foreach_reverse (destroy; undo)
            destroy();
        destroyCommandPool(pool);
        destroyTimeline(timeline);
        foreach (heap; [upload, local, back])
            destroyGpuHeap(heap);
    }

    Device* device() => f.device;

    TimelinePoint at(ulong value) => TimelinePoint(timeline, value);

    /// `destroy` runs when the test ends, before what was given earlier.
    void atEnd(void delegate() destroy)
    {
        undo ~= destroy;
    }

    /// Records, submits and waits; then the pool starts anew.
    void run(scope void delegate(CommandBuffer*) record)
    {
        const error = f.run(pool, at(last + 1), record, queue);
        assert(error == GpuError.none, f.sink.last.idup);
        ++last;
        assert(waitTimeline(at(last)) == GpuError.none);
        assert(resetCommandPool(pool) == GpuError.none);
    }

    /// Submits what was recorded, and waits.
    void go(CommandBuffer*[] buffers...)
    {
        SubmitDesc desc = { commandBuffers: buffers, completion: at(++last) };
        assert(submit(device, desc, queue) == GpuError.none, f.sink.last.idup);
        assert(waitTimeline(at(last)) == GpuError.none);
    }

    /// Records what the library refuses: `endCommands` says why.
    GpuError refused(scope void delegate(CommandBuffer*) record)
    {
        auto c = beginCommands(pool);
        record(c);
        const error = endCommands(c);
        SubmitDesc desc = { commandBuffers: [c], completion: at(last + 1) };
        if (error != GpuError.none)
            assert(submit(device, desc, queue) == error, "a poisoned buffer is rejected with its error (RHC11)");
        assert(resetCommandPool(pool) == GpuError.none);
        return error;
    }

    /// A texture in a heap of its own, not yet initialized.
    Texture* raw(TextureDesc desc)
    {
        const needs = getTextureSizeAlign(device, desc);
        assert(needs.size != 0, "the device has no such texture");
        auto heap = createTextureHeap(device, needs.size);
        auto texture = createTexture(device, desc, heap, 0);
        assert(texture !is null, f.sink.last.idup);
        atEnd({
            destroyTexture(texture);
            destroyTextureHeap(heap);
        });
        return texture;
    }

    /// ditto: initialized, and ready for any access
    Texture* texture(TextureDesc desc)
    {
        auto t = raw(desc);
        run((c) => ready(c, t));
        return t;
    }

    /// A view that ends with the test.
    RenderView* view(Texture* texture, RenderViewDesc desc = RenderViewDesc.init)
    {
        auto v = createRenderView(texture, desc);
        assert(v !is null, f.sink.last.idup);
        atEnd({ destroyRenderView(v); });
        return v;
    }

    /// A PSO that ends with the test.
    Pso* pso(ComputePsoDesc desc) => keep(createComputePso(device, desc));

    /// ditto
    Pso* pso(RasterPsoDesc desc) => keep(createRasterPso(device, desc));

    private Pso* keep(Pso* made)
    {
        assert(made !is null, f.sink.last.idup);
        atEnd({ destroyPso(made); });
        return made;
    }

    /// Uploads `bytes` to the whole of a level's slice.
    void fill(Texture* texture, TextureRegion region, const(void)[] bytes, MemoryLayout layout = MemoryLayout.init)
    {
        upload.cpu[0 .. bytes.length] = cast(const(ubyte)[]) bytes;
        run((c) {
            barrier(c, Stage.allCommands, anyAccess, Stage.transfer, Access.transferWrite);
            copyMemoryToTexture(c, texture, region, upload.range(0, bytes.length), layout);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.allCommands, anyAccess);
        });
    }

    /// Reads a region back, packed tightly.
    const(T)[] read(T)(Texture* texture, TextureRegion region, size_t count)
    {
        run((c) {
            // The last read wrote the same bytes.
            barrier(c, Stage.allCommands, anyAccess, Stage.transfer, Access.transferRead | Access.transferWrite);
            copyTextureToMemory(c, back.range(0, count * T.sizeof), texture, region);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        });
        return (cast(const(T)[]) back.cpu[0 .. count * T.sizeof]).dup;
    }
}

/// Initializes, and orders whatever comes after it (RHM8).
void ready(CommandBuffer* c, Texture*[] textures...)
{
    foreach (t; textures)
        initializeTexture(c, t);
    barrier(c, Stage.transfer, Access.transferWrite, Stage.allCommands, anyAccess);
}

/// All of one level of one slice, or of `slices` of them.
TextureRegion whole(uint width, uint height, uint level = 0, uint slice = 0, uint slices = 1, uint depth = 1)
    => TextureRegion(level, slice, slices, Uint32x3(0, 0, 0), Uint32x3(width, height, depth));
