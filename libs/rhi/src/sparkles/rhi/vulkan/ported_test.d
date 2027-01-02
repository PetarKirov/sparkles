/**
P1's functional tests, on every device
($(LINK2 ../../../../../docs/research/rhi/experiments/p1-nga-port/README.md, P1);
$(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 1, 2 and
26). Each checks what a shader wrote, read back. Validation and synchronization
validation are on and silent, which P1's were not under: a texture is initialized
once and ordered before its first use (RHM8).
*/
module sparkles.rhi.vulkan.ported_test;

version (unittest):

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import std.algorithm.comparison : equal;
import std.conv : text;
import std.range : iota;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.kit_test : anyAccess, Kit, ready, whole;
import sparkles.rhi.vulkan.pipelines_test : solid;
import sparkles.rhi.vulkan.shaders_test : binary, RootData, RootDataGenerate, ShaderAbiData, ShaderAbiRoot;

private:

/// Runs `jobs` on a thread each, released together.
package(sparkles.rhi) void together(void delegate()[] jobs...) @system
{
    shared bool start;
    static Thread runner(void delegate() job, shared(bool)* gate)
        => new Thread({
            while (!atomicLoad(*gate))
                Thread.yield();
            job();
        }, 1 << 20).start();
    Thread[] threads;
    foreach (job; jobs)
        threads ~= runner(job, &start);
    atomicStore(start, true);
    foreach (thread; threads)
        thread.join();
}

// ---------------------------------------------------------------------------
// Root data

/// What lane `lane` of a dispatch whose values start at `seed` folds.
uint folded(uint seed, uint lane)
{
    uint result = seed + lane;
    foreach (uint j; 0 .. 60)
        result = (result * 33u) ^ (seed * 7 + j);
    return result;
}

/// Roots the CPU wrote, recorded in turn into two buffers of one pool, and roots
/// and arguments the GPU wrote, in an arena that starts anew each round
/// (RHP2, RHP3, RHP11, RHC2).
void rootData(Gpu gpu, immutable(ubyte)[] consumer)
{
    auto k = Kit.make(gpu);
    auto consume = k.pso(ComputePsoDesc(ShaderStage(consumer, "computeMain", Uint32x3(64, 1, 1))));
    auto generate = k.pso(ComputePsoDesc(ShaderStage(binary!"root_data_generate.comp", "computeMain",
        Uint32x3(1, 1, 1))));
    auto other = createCommandPool(k.device);
    k.atEnd({ destroyCommandPool(other); });
    enum bytes = 6 * 64 * uint.sizeof, made = 2 * RootData.sizeof;
    auto roots = k.local.range(0, made + 16), output = k.local.range(1024, bytes);

    foreach (uint round; 0 .. 4)
    {
        size_t used;
        ulong place(Root)(Root root)
        {
            *cast(Root*) &k.upload.cpu[used] = root;
            const at = k.upload.address + used;
            used += Root.sizeof;
            return at;
        }

        auto first = beginCommands(k.pool), second = beginCommands(k.pool);
        // Everything here is written anew each round.
        barrier(first, Stage.allCommands, anyAccess, Stage.allCommands, anyAccess);
        bindPso(first, consume);
        bindPso(second, consume);
        foreach (uint i; 0 .. 3)
        {
            auto root = RootData(GpuPointer!uint(output.address), i * 64, round * 100 + i);
            foreach (uint j; 0 .. 60)
                root.values[j] = root.seed * 7 + j;
            dispatch(i == 1 ? second : first, place(root), Uint32x3(1, 1, 1));
        }
        bindPso(second, generate);
        auto generated = RootDataGenerate(GpuPointer!RootData(roots.address), GpuPointer!uint(output.address),
            GpuPointer!uint(roots.address + made), 3, round * 100 + 3);
        dispatch(second, place(generated), Uint32x3(2, 1, 1));
        assert(endCommands(first) == GpuError.none && endCommands(second) == GpuError.none);

        auto third = beginCommands(other);
        barrier(third, Stage.compute, Access.shaderWrite, Stage.compute | Stage.indirect,
            Access.shaderRead | Access.indirectRead);
        bindPso(third, consume);
        dispatch(third, roots.address, Uint32x3(1, 1, 1));
        dispatchIndirect(third, roots.address + RootData.sizeof, k.local.range(made, 12));
        // The roots just read are written anew.
        barrier(third, Stage.compute | Stage.indirect, Access.shaderRead | Access.indirectRead,
            Stage.compute, Access.shaderWrite);
        generated.firstIndex = 5;
        generated.seed = round * 100 + 5;
        bindPso(third, generate);
        dispatch(third, place(generated), Uint32x3(1, 1, 1));
        barrier(third, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
        bindPso(third, consume);
        dispatch(third, roots.address, Uint32x3(1, 1, 1));
        barrier(third, Stage.compute, Access.shaderWrite, Stage.transfer, Access.transferRead);
        copyMemory(third, k.back.range(0, bytes), output);
        barrier(third, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        assert(endCommands(third) == GpuError.none);
        k.go(first, second, third);

        const actual = cast(const(uint)[]) k.back.cpu[0 .. bytes];
        foreach (uint i; 0 .. 6)
            foreach (uint lane; 0 .. 64)
                assert(actual[i * 64 + lane] == folded(round * 100 + i, lane), text(round, " ", i, " ", lane));
        // What the GPU packed is what the CPU packs (oracle 26).
        k.run((c) {
            barrier(c, Stage.compute | Stage.transfer, Access.shaderWrite | Access.transferWrite, Stage.transfer,
                Access.transferRead | Access.transferWrite);
            copyMemory(c, k.back.range(0, roots.size), roots);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        });
        const packed = cast(const(RootData)[]) k.back.cpu[0 .. made];
        foreach (uint i; 0 .. 2)
        {
            const uint seed = round * 100 + (i ? 4 : 5);
            auto expected = RootData(GpuPointer!uint(output.address), (i ? 4 : 5) * 64, seed);
            foreach (uint j; 0 .. 60)
                expected.values[j] = seed * 7 + j;
            assert((cast(const(ubyte)*) &packed[i])[0 .. RootData.sizeof]
                == (cast(ubyte*) &expected)[0 .. RootData.sizeof]);
        }
        assert(resetCommandPool(k.pool) == GpuError.none && resetCommandPool(other) == GpuError.none);
    }
}

static foreach (gpu; EnumMembers!Gpu)
{
    @("rhi.vulkan.ported.rootData." ~ __traits(identifier, gpu))
    @system unittest
    {
        rootData(gpu, binary!"root_data.comp");
    }

    /// The same consumer, written in D (RHP8).
    @("rhi.vulkan.ported.rootData.dShader." ~ __traits(identifier, gpu))
    @system unittest
    {
        rootData(gpu, binary!"root_data_d.comp");
    }

    // The same with the root a read-only storage block (RHP2).
    @("rhi.vulkan.ported.rootDataStorage." ~ __traits(identifier, gpu))
    @system unittest
    {
        rootData(gpu, binary!"root_data_storage.comp");
    }
}

// ---------------------------------------------------------------------------
// The shader's view of memory and of the descriptor heaps

/// The slots at the far end of the largest sampler heap Vulkan promises.
enum uint lanes = 4, samplerSlots = 4000, lastSamplers = samplerSlots - lanes;

/// The source texture and sampler of lane `i`: a red and a green texel that say
/// which, and an address mode that says which of the two is read beyond the edge.
SamplerDesc samplerOf(uint i, bool wrong = false)
    => SamplerDesc(minFilter: Filter.nearest, magFilter: Filter.nearest,
        addressU: ((i & 1) != 0) != wrong ? AddressMode.repeat : AddressMode.clampToEdge);

/// ditto: its byte `component`
ubyte texel(uint i, uint component) => cast(ubyte)(17 * i + component + 1);

/**
Every kind of field of a root and behind a pointer, and textures and samplers
indexed apart in each lane (RHP3, RHD1, RHD2). Their descriptors come from copies
across heaps and over themselves, or, `concurrent`, from a thread for each slot
(RHD5).
*/
void shaderAbi(Gpu gpu, bool concurrent)
{
    auto k = Kit.make(gpu);
    auto pso = k.pso(ComputePsoDesc(ShaderStage(binary!"shader_abi.comp", "computeMain", Uint32x3(lanes, 1, 1))));
    auto views = createTextureDescriptorHeap(k.device, lanes + 1);
    auto sourceViews = createTextureDescriptorHeap(k.device, lanes);
    auto samplers = createSamplerDescriptorHeap(k.device, samplerSlots);
    auto sourceSamplers = createSamplerDescriptorHeap(k.device, lanes);
    assert(views && sourceViews && samplers && sourceSamplers, k.f.sink.last);
    k.atEnd({
        destroyTextureDescriptorHeap(views);
        destroyTextureDescriptorHeap(sourceViews);
        destroySamplerDescriptorHeap(samplers);
        destroySamplerDescriptorHeap(sourceSamplers);
    });
    Texture*[lanes] textures;
    foreach (uint i; 0 .. lanes)
    {
        TextureDesc desc = { extent: Uint32x3(2, 1, 1), usage: TextureUsage.sampled | TextureUsage.transferDestination };
        textures[i] = k.texture(desc);
        ubyte[8] texels;
        foreach (uint j, ref t; texels)
            t = texel(i, j);
        k.fill(textures[i], whole(2, 1), texels);
    }

    void write(uint slot, Texture* texture, SamplerDesc sampler)
    {
        assert(writeTextureDescriptor(sourceViews, slot, texture) == GpuError.none);
        assert(writeSampler(sourceSamplers, slot, sampler) == GpuError.none);
    }

    if (concurrent)
    {
        // The source slots hold the wrong descriptors at first, so that a write
        // that did nothing would be seen.
        foreach (uint i; 0 .. lanes)
            write(i, textures[(i + 1) % lanes], samplerOf(i, wrong: true));
        void delegate() worker(uint i)
            => {
                foreach (_; 0 .. 2000)
                {
                    write(i, textures[i], samplerOf(i));
                    assert(copyTextureDescriptors(views, i, sourceViews, i, 1) == GpuError.none);
                    assert(copySamplers(samplers, lastSamplers + i, sourceSamplers, i, 1) == GpuError.none);
                }
            };
        together(worker(0), worker(1), worker(2), worker(3));
    }
    else
    {
        foreach (uint i; 0 .. lanes)
            write(i, textures[i], samplerOf(i));
        // Across heaps, and over themselves in both directions.
        bool ok = copyTextureDescriptors(views, 0, sourceViews, 0, lanes) == GpuError.none
            && copyTextureDescriptors(views, 1, views, 0, lanes) == GpuError.none
            && copyTextureDescriptors(views, 0, views, 1, lanes) == GpuError.none
            && copySamplers(samplers, lastSamplers, sourceSamplers, 0, lanes) == GpuError.none
            && copySamplers(samplers, lastSamplers - 1, samplers, lastSamplers, lanes) == GpuError.none
            && copySamplers(samplers, lastSamplers, samplers, lastSamplers - 1, lanes) == GpuError.none;
        assert(ok);
    }
    // A copied slot keeps what it got (RHD2).
    foreach (uint i; 0 .. lanes)
        write(i, textures[0], SamplerDesc.init);

    auto output = k.local.range(0, lanes * ShaderAbiData.sizeof), sampled = k.local.range(512, lanes * 16);
    ShaderAbiRoot root = { scalar: 3, vector: [5, 6, 7], color: Float4([8, 9, 10, 11]),
        output: GpuPointer!ShaderAbiData(output.address), sampled: GpuPointer!Float4(sampled.address),
        columns: [Float4([12, 13, 14, 1]), Float4([15, 16, 17, 2]), Float4([18, 19, 20, 3])],
        samplerBase: lastSamplers };
    *cast(ShaderAbiRoot*) &k.upload.cpu[0] = root;
    k.run((c) {
        setTextureDescriptorHeap(c, views);
        setSamplerDescriptorHeap(c, samplers);
        bindPso(c, pso);
        dispatch(c, k.upload.address, Uint32x3(1, 1, 1));
        barrier(c, Stage.compute, Access.shaderWrite, Stage.transfer, Access.transferRead);
        copyMemory(c, k.back.range(0, 1024), k.local.range(0, 1024));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
    });
    const values = cast(const(ShaderAbiData)[]) k.back.cpu[0 .. output.size];
    const colors = cast(const(float[4])[]) k.back.cpu[512 .. 512 + sampled.size];
    foreach (uint i; 0 .. lanes)
    {
        const v = values[i];
        assert(v.scalar == root.scalar && v.vector == root.vector && v.color == root.color);
        assert(v.columns == root.columns);
        foreach (j, column; root.columns)
            assert(v.transformed[j] == column[0] * 2 + column[1] * 3 + column[2] * 5);
        foreach (uint j; 0 .. 4) // unorm to float is exact to a rounding
            assert(-0.00001f < colors[i][j] - texel(i, (i & 1 ? 0 : 4) + j) / 255.0f
                && colors[i][j] - texel(i, (i & 1 ? 0 : 4) + j) / 255.0f < 0.00001f, text(i, " ", colors[i]));
    }
}

static foreach (gpu; EnumMembers!Gpu)
{
    @("rhi.vulkan.ported.shaderAbi." ~ __traits(identifier, gpu))
    @system unittest
    {
        shaderAbi(gpu, false);
    }

    @("rhi.vulkan.ported.shaderAbi.concurrentDisjointSlots." ~ __traits(identifier, gpu))
    @system unittest
    {
        shaderAbi(gpu, true);
    }
}

// ---------------------------------------------------------------------------
// Pointers

/// A pointer to a struct that wraps a triple steps by its 12 bytes (RHP3,
/// RHI-D238), and one to words by 4.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.ported.steps." ~ __traits(identifier, gpu))
    @system unittest
    {
        import sparkles.rhi.vulkan.shaders_test : StepsRoot, Triple;

        auto k = Kit.make(gpu);
        auto pso = k.pso(ComputePsoDesc(ShaderStage(binary!"steps.comp", "stepMain", Uint32x3(1, 1, 1))));
        enum from = 1024, count = 8;
        foreach (i, ref v; cast(float[]) k.upload.cpu[from .. from + count * Triple.sizeof])
            v = i;
        foreach (uint index; 0 .. count)
        {
            StepsRoot root = { index: index };
            root.words.address = root.triples.address = k.upload.address + from;
            root.output.address = k.back.address;
            root.word.address = k.back.address + 12;
            *cast(StepsRoot*) k.upload.cpu = root;
            k.run((c) {
                bindPso(c, pso);
                dispatch(c, k.upload.address, Uint32x3(1, 1, 1));
                barrier(c, Stage.compute, Access.shaderWrite, Stage.host, Access.hostRead);
            });
            const got = cast(const(float)[]) k.back.cpu[0 .. 16];
            assert(got == [index * 3, index * 3 + 1, index * 3 + 2, index], text(index, ": ", got));
        }
    }

/// A struct may point to one like itself, and a shader reads what is behind:
/// here the other of two that point to each other (RHP3, RHI-D246).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.ported.chain." ~ __traits(identifier, gpu))
    @system unittest
    {
        import sparkles.rhi.vulkan.shaders_test : ChainLink, ChainRoot;

        auto k = Kit.make(gpu);
        auto pso = k.pso(ComputePsoDesc(ShaderStage(binary!"chain.comp", "chainMain", Uint32x3(1, 1, 1))));
        enum from = 1024;
        const ulong[2] at = [k.upload.address + from, k.upload.address + from + 256];
        *cast(ChainLink*) &k.upload.cpu[from] = ChainLink(GpuPointer!ChainLink(at[1]), 0x1234_5678);
        *cast(ChainLink*) &k.upload.cpu[from + 256] = ChainLink(GpuPointer!ChainLink(at[0]), 0x9abc_def0);
        *cast(ChainRoot*) k.upload.cpu = ChainRoot(GpuPointer!ChainLink(at[0]), GpuPointer!uint(k.back.address));
        k.run((c) {
            bindPso(c, pso);
            dispatch(c, k.upload.address, Uint32x3(1, 1, 1));
            barrier(c, Stage.compute, Access.shaderWrite, Stage.host, Access.hostRead);
        });
        assert(cast(const(uint)[]) k.back.cpu[0 .. 12] == [0x1234_5678, 0x9abc_def0, 0x1234_5678]);
    }

/// Words at indices from 2^31 up, by the module compiled for them, where a heap
/// holds so many: 8 GiB (RHP11). `rhi.shaders.indices` checks the arithmetic of
/// both modules everywhere.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.ported.largeIndices." ~ __traits(identifier, gpu))
    @system unittest
    {
        import sparkles.rhi.vulkan.shaders_test : StepsRoot;
        import sparkles.test_runner.skip : skipTest;

        auto k = Kit.make(gpu);
        enum uint first = 0x8000_0000;
        enum ulong bytes = (ulong(first) + 2) * 4;
        if (!k.f.caps.largeIndices || k.f.caps.maxHeapSize < bytes)
            skipTest(text("needs a heap of ", bytes, " bytes, and the largest is ", k.f.caps.maxHeapSize));
        auto heap = createGpuHeap(k.device, bytes, MemoryType.gpuOnly);
        if (!heap)
            skipTest("no room for 8 GiB now");
        k.atEnd({ destroyGpuHeap(heap); });
        auto pso = k.pso(ComputePsoDesc(ShaderStage(binary!"steps_large.comp", "largeMain", Uint32x3(1, 1, 1))));
        foreach (uint index; [0, 1, 0x7fff_ffff, first, first + 1])
        {
            StepsRoot root = { index: index };
            root.words.address = heap.address;
            root.word.address = k.back.address;
            *cast(StepsRoot*) k.upload.cpu = root;
            *cast(uint*) &k.upload.cpu[256] = ~index;
            k.run((c) {
                copyMemory(c, heap.range(index * 4UL, 4), k.upload.range(256, 4));
                barrier(c, Stage.transfer, Access.transferWrite, Stage.compute, Access.shaderRead);
                bindPso(c, pso);
                dispatch(c, k.upload.address, Uint32x3(1, 1, 1));
                barrier(c, Stage.compute, Access.shaderWrite, Stage.host, Access.hostRead);
            });
            assert((cast(const(uint)[]) k.back.cpu[0 .. 4])[0] == ~index, text(index));
        }
    }

// ---------------------------------------------------------------------------
// Render passes

enum segments = 3, width = segments * 8, height = 8;

/// One pass in three segments, each recorded by a thread of its own into a pool
/// of its own, or all into one buffer, over pools used again (RHC1, RHC5).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.ported.renderContinuation." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto pso = k.pso(solid);
        TextureDesc desc = { extent: Uint32x3(width, height, 1),
            usage: TextureUsage.colorAttachment | TextureUsage.transferSource };
        auto target = k.texture(desc);
        auto view = k.view(target);
        CommandPool*[segments] pools;
        foreach (ref pool; pools)
            pool = createCommandPool(k.device, CommandPoolDesc(timestamps: 2 * segments));
        k.atEnd({
            foreach (pool; pools)
                destroyCommandPool(pool);
        });
        foreach (uint iteration; 0 .. 6)
        {
            const odd = iteration & 1;
            CommandBuffer*[segments] buffers;
            void start(CommandBuffer* c)
                => barrier(c, Stage.transfer, Access.none, Stage.colorOutput, Access.colorWrite);
            void segment(CommandBuffer* c, uint i)
            {
                RenderPassDesc pass = { colors: [ColorAttachment(view, LoadOp.clear)], resumes: i != 0,
                    suspends: i != segments - 1 };
                beginRenderPass(c, pass);
                if (!odd)
                    writeTimestamp(c, 2 * i, Stage.vertex);
                bindPso(c, pso);
                setScissor(c, Scissor(i * 8 + odd * 4, 0, 4, height));
                draw(c, 0, DrawDesc(3));
                if (!odd)
                    writeTimestamp(c, 2 * i + 1, Stage.fragment);
                endRenderPass(c);
            }

            // Inside the pass too, and only where this use wrote it (RHC8).
            void times(CommandBuffer* delegate(uint) of)
            {
                foreach (uint slot; 0 .. 2 * segments)
                    assert(readTimestamp(of(slot / 2), slot).isNull == odd, text(iteration, " ", slot));
            }

            if (iteration < 4)
            {
                void delegate() worker(uint i)
                    => {
                        auto c = buffers[i] = beginCommands(pools[i]);
                        if (i == 0)
                            start(c);
                        segment(c, i);
                        assert(endCommands(c) == GpuError.none);
                    };
                together(worker(0), worker(1), worker(2));
                k.go(buffers[]);
                times((i) => buffers[i]);
            }
            else
            {
                auto c = beginCommands(pools[0]);
                start(c);
                foreach (i; 0 .. segments)
                    segment(c, i);
                assert(endCommands(c) == GpuError.none);
                k.go(c);
                times((_) => c);
            }
            foreach (pool; pools)
                assert(resetCommandPool(pool) == GpuError.none);
            const pixels = k.read!uint(target, whole(width, height), width * height);
            foreach (i, pixel; pixels)
                assert(pixel == (i % 8 / 4 == odd ? 0xff00_00ff : 0xff00_0000), text(iteration, " ", i));
        }
    }

/// Indexed and indirect draws from memory only the GPU reads, with offsets and
/// strides, cover the whole target each; one of count zero covers none (RHC6).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.ported.commandAddresses." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto pso = k.pso(solid);
        TextureDesc desc = { extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment | TextureUsage.transferSource };
        auto target = k.texture(desc);
        auto view = k.view(target);
        k.upload.cpu[0 .. 512] = 0;
        // A first index past a wrong one, and a second record that draws after
        // one that draws nothing.
        *cast(uint[4]*) &k.upload.cpu[32] = [99, 0, 1, 2];
        *cast(ushort[4]*) &k.upload.cpu[64] = [99, 0, 1, 2];
        *cast(DrawIndirectArguments*) &k.upload.cpu[160] = DrawIndirectArguments(3, 1);
        *cast(DrawIndexedIndirectArguments*) &k.upload.cpu[288] = DrawIndexedIndirectArguments(3, 1, 1);
        k.run((c) => copyMemory(c, k.local.range(0, 512), k.upload.range(0, 512)));
        const wide = k.local.range(32, 16), narrow = k.local.range(64, 8);
        void delegate(CommandBuffer*)[] draws = [
            (c) => draw(c, 0, DrawDesc(3)),
            (c) => drawIndexed(c, 0, wide, IndexType.uint32, DrawIndexedDesc(3, 1, 1)),
            (c) => drawIndexed(c, 0, narrow, IndexType.uint16, DrawIndexedDesc(3, 1, 1)),
            (c) => drawIndexed(c, 0, narrow, IndexType.uint16, DrawIndexedDesc(3, 1, 1, 0, 5)),
            (c) => drawIndirect(c, 0, IndirectRange(k.local.range(128, 48), 2, 32)),
            (c) => drawIndexedIndirect(c, 0, wide, IndexType.uint32, IndirectRange(k.local.range(256, 52), 2, 32)),
            (c) => drawIndexedIndirect(c, 0, narrow, IndexType.uint16, IndirectRange(k.local.range(288, 20))),
            (c) => drawIndirect(c, 0, IndirectRange(k.local.range(160, 16))),
            (c) => drawIndirect(c, 0, IndirectRange(k.local.range(160, 16), 0)),
        ];
        foreach (i, one; draws)
        {
            k.run((c) {
                barrier(c, Stage.transfer, Access.transferWrite, Stage.indexInput | Stage.indirect | Stage.colorOutput,
                    Access.indexRead | Access.indirectRead | Access.colorWrite);
                RenderPassDesc pass = { colors: [ColorAttachment(view, LoadOp.clear)] };
                beginRenderPass(c, pass);
                bindPso(c, pso);
                one(c);
                endRenderPass(c);
            });
            const expected = i == draws.length - 1 ? 0xff00_0000 : 0xff00_00ff;
            foreach (pixel; k.read!uint(target, whole(8, 8), 64))
                assert(pixel == expected, text(i));
        }
    }

/// A task and a mesh shader draw, where the device has them.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.passes.mesh." ~ __traits(identifier, gpu))
    @system unittest
    {
        import sparkles.test_runner.skip : skipTest;

        auto k = Kit.make(gpu);
        if (!k.f.caps.meshShading)
            skipTest("the device has no mesh shading");
        RasterPsoDesc desc = { mesh: ShaderStage(binary!"mesh.mesh", "meshMain"),
            task: ShaderStage(binary!"mesh.task", "taskMain"), fragment: ShaderStage(binary!"mesh.frag", "fragmentMain"),
            colorTargets: [ColorTargetDesc(Format.rgba8Unorm)] };
        auto pso = k.pso(desc);
        TextureDesc image = { extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment | TextureUsage.transferSource };
        auto target = k.texture(image);
        auto view = k.view(target);
        k.run((c) {
            RenderPassDesc pass = { colors: [ColorAttachment(view, LoadOp.clear)] };
            beginRenderPass(c, pass);
            bindPso(c, pso);
            drawMesh(c, 0, Uint32x3(1, 1, 1));
            endRenderPass(c);
        });
        foreach (i, pixel; k.read!uint(target, whole(8, 8), 64))
            assert(pixel == (i < 32 ? 0xff00_0000 : 0xff00_ff00), text(i));
    }
