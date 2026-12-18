/**
Port of `tests/shader_abi_test.cpp`: the shared root layout, matrices, GPU
pointers, divergent texture slots and sampler indices 3996..3999, and
cross-heap and overlapping descriptor copies, checked by readback.

`nga.shaderAbi.concurrentDisjointSlots` (not in the original) makes the same
descriptors from four host threads at once, each writing and copying only
its own slots, many times over, and checks them in the same shader.
*/
module tests_shader_abi;

import core.atomic : atomicLoad, atomicStore;
import core.stdc.math : fabsf;
import core.thread : Thread;
import core.stdc.stdlib : free;
import core.stdc.string : memcmp, memcpy;

import tests_common;
import nga;

enum uint shaderAbiThreadCount = 4;
/// Vulkan guarantees 4,000 sampler descriptors plus its reserved heap range.
enum uint samplerCount = 4000;

struct Float3 { float x, y, z; }
struct Float4 { float x, y, z, w; }

/// `ShaderAbiData` (tests/shader_abi_shared.h): C layout, 80 bytes.
struct ShaderAbiData
{
    float scalar;
    Float3 vector;
    Float4 color;
    Float3[3] matrix;
    Float3 transformed;
}

/// `ShaderAbiRoot`: constant-buffer layout with explicit padding, 128 bytes.
struct ShaderAbiRoot
{
    float scalar;
    uint[3] rootAlignmentPadding0;
    Float4 vector;
    Float4 color;
    ShaderAbiData* output;
    uint[2] rootAlignmentPadding1;
    Float4[3] matrix; // float3x4, row-major
    Float4* sampled;
    uint textureBase;
    uint samplerBase;
}

static assert(ShaderAbiData.sizeof == 80 && ShaderAbiRoot.sizeof == 128);
static assert(ShaderAbiRoot.vector.offsetof == 16 && ShaderAbiRoot.color.offsetof == 32);
static assert(ShaderAbiRoot.output.offsetof == 48 && ShaderAbiRoot.matrix.offsetof == 64
    && ShaderAbiRoot.sampled.offsetof == 112);

/// Rounds of write-then-copy each thread runs on its own slots.
enum uint concurrentRounds = 2000;

/**
One thread's descriptors, slot `i` of every heap: the source texture view and
sampler written, then copied into the shader's heaps, `concurrentRounds`
times, so the four threads' writes and copies overlap in time.
*/
private struct SlotWorker
{
    uint i;
    Texture* texture;
    TextureDescriptorHeap* sourceViews, views;
    SamplerDescriptorHeap* sourceSamplers, samplers;

    void run() @system
    {
        foreach (round; 0 .. concurrentRounds)
        {
            writeTextureDescriptor(sourceViews, i, texture, TextureDescriptorType.sampled);
            writeSamplerDescriptor(sourceSamplers, i, SamplerDesc(minFilter: Filter.nearest,
                magFilter: Filter.nearest, addressU: (i & 1) ? AddressMode.repeat : AddressMode.clampToEdge));
            copyTextureDescriptors(sourceViews, i, views, i, 1);
            copySamplerDescriptors(sourceSamplers, i, samplers, samplerCount - shaderAbiThreadCount + i, 1);
        }
    }
}

/// Runs the workers on threads of their own, released together.
private void runWorkers(SlotWorker[] workers) @system
{
    shared bool start;
    // A factory, as in tests_render_continuation: one closure per worker.
    static void delegate() runner(SlotWorker* w, shared(bool)* gate)
    {
        return () {
            while (!atomicLoad(*gate)) Thread.yield();
            w.run();
        };
    }
    Thread[shaderAbiThreadCount] threads;
    foreach (i, ref worker; workers)
        threads[i] = new Thread(runner(&worker, &start), 1024 * 1024).start();
    atomicStore(start, true);
    foreach (thread; threads) thread.join();
}

private bool testShaderAbi(Device* device, bool concurrent = false) @system
{
    auto code = loadShader(shader!"shader_abi.comp");
    PSO* pso = createComputePso(device, ShaderStage(code, "computeMain", Uint32x3(shaderAbiThreadCount, 1, 1)));
    free(cast(void*) code.ptr);
    if (!pso) return false;
    const desc = TextureDesc(extent: Uint32x3(2, 1, 1), usage: TextureUsage.sampled | TextureUsage.transferDestination);
    const SizeAlign placement = getTextureSizeAlign(device, desc);
    const ulong stride = (placement.size + placement.align_ - 1) / placement.align_ * placement.align_;
    TextureHeap textureHeap = createTextureHeap(device, stride * shaderAbiThreadCount);
    Texture*[shaderAbiThreadCount] textures;
    TextureDescriptorHeap* views = createTextureDescriptorHeap(device, shaderAbiThreadCount + 1);
    TextureDescriptorHeap* sourceViews = createTextureDescriptorHeap(device, shaderAbiThreadCount);
    SamplerDescriptorHeap* sourceSamplers = createSamplerDescriptorHeap(device, shaderAbiThreadCount);
    SamplerDescriptorHeap* samplers = createSamplerDescriptorHeap(device, samplerCount);
    GpuHeap upload = createGpuHeap(device, 256);
    GpuHeap output = createGpuHeap(device, 1024, MemoryType.gpuOnly);
    GpuHeap readback = createGpuHeap(device, 1024, MemoryType.readback);
    CommandPool* pool = createCommandPool(device);
    CommandBuffer* commands = beginCommands(pool);
    foreach (uint i; 0 .. shaderAbiThreadCount)
    {
        textures[i] = createTexture(device, desc, textureHeap, stride * i);
        if (!textures[i]) return false;
        initializeTexture(commands, textures[i]);
        writeTextureDescriptor(sourceViews, i, textures[i], TextureDescriptorType.sampled);
        writeSamplerDescriptor(sourceSamplers, i, SamplerDesc(minFilter: Filter.nearest, magFilter: Filter.nearest,
            addressU: (i & 1) ? AddressMode.repeat : AddressMode.clampToEdge));
        foreach (uint component; 0 .. 8) upload.range.cpu[i * 8 + component] = cast(ubyte)(17 * i + component + 1);
    }
    if (concurrent)
    {
        // Each thread owns slot i of every heap: disjoint writes and copies
        // at once. The source slots first hold the wrong descriptors — the
        // next texture, the other address mode — so a write that did
        // nothing copies those and fails the check.
        foreach (uint i; 0 .. shaderAbiThreadCount)
        {
            writeTextureDescriptor(sourceViews, i, textures[(i + 1) % shaderAbiThreadCount],
                TextureDescriptorType.sampled);
            writeSamplerDescriptor(sourceSamplers, i, SamplerDesc(minFilter: Filter.nearest,
                magFilter: Filter.nearest, addressU: (i & 1) ? AddressMode.clampToEdge : AddressMode.repeat));
        }
        SlotWorker[shaderAbiThreadCount] workers;
        foreach (uint i; 0 .. shaderAbiThreadCount)
            workers[i] = SlotWorker(i, textures[i], sourceViews, views, sourceSamplers, samplers);
        runWorkers(workers[]);
    }
    else
    {
        // GPU sampling checks cross-heap copies, overlapping moves in both
        // directions and overwrites of copied source slots.
        copyTextureDescriptors(sourceViews, 0, views, 0, shaderAbiThreadCount);
        copySamplerDescriptors(sourceSamplers, 0, samplers, samplerCount - shaderAbiThreadCount, shaderAbiThreadCount);
        copyTextureDescriptors(views, 0, views, 1, shaderAbiThreadCount);
        copyTextureDescriptors(views, 1, views, 0, shaderAbiThreadCount);
        copySamplerDescriptors(samplers, samplerCount - shaderAbiThreadCount,
            samplers, samplerCount - shaderAbiThreadCount - 1, shaderAbiThreadCount);
        copySamplerDescriptors(samplers, samplerCount - shaderAbiThreadCount - 1,
            samplers, samplerCount - shaderAbiThreadCount, shaderAbiThreadCount);
    }
    foreach (uint i; 0 .. shaderAbiThreadCount)
    {
        writeTextureDescriptor(sourceViews, i, textures[0], TextureDescriptorType.sampled);
        writeSamplerDescriptor(sourceSamplers, i);
    }
    TimelineSemaphore* timeline = createTimelineSemaphore(device);
    if (!timeline) return false;
    ShaderAbiRoot root = {
        scalar: 3.0f,
        vector: Float4(5.0f, 6.0f, 7.0f, 0.0f),
        color: Float4(8.0f, 9.0f, 10.0f, 11.0f),
        output: cast(ShaderAbiData*) output.range.gpu,
        matrix: [Float4(12, 13, 14, 0), Float4(15, 16, 17, 0), Float4(18, 19, 20, 0)],
        sampled: cast(Float4*)(output.range.gpu + 512),
        samplerBase: samplerCount - shaderAbiThreadCount,
    };
    foreach (uint i; 0 .. shaderAbiThreadCount)
        copyMemoryToTexture(commands, GpuRange(upload.range.gpu + i * 8, 8), textures[i]);
    barrier(commands, Stage.transfer, Access.transferWrite, Stage.compute, Access.shaderRead);
    setTextureDescriptorHeap(commands, views);
    setSamplerDescriptorHeap(commands, samplers);
    bindPso(commands, pso);
    memcpy(upload.range.cpu + 32, &root, root.sizeof);
    dispatch(commands, upload.range.gpu + 32, Uint32x3(1, 1, 1));
    barrier(commands, Stage.compute, Access.shaderWrite, Stage.transfer, Access.transferRead);
    copyMemory(commands, gpuRange(output), gpuRange(readback));
    endCommands(commands);
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, 1)));
    waitTimeline(TimelinePoint(timeline, 1));
    bool valid = true;
    const values = cast(const(ShaderAbiData)*) readback.range.cpu;
    const sampled = cast(const(float)*)(readback.range.cpu + 512);
    foreach (uint i; 0 .. shaderAbiThreadCount)
    {
        valid &= values[i].scalar == root.scalar && memcmp(&values[i].vector, &root.vector, Float3.sizeof) == 0;
        valid &= memcmp(&values[i].color, &root.color, root.color.sizeof) == 0;
        foreach (uint row; 0 .. 3)
        {
            valid &= memcmp(&values[i].matrix[row], &root.matrix[row], Float3.sizeof) == 0;
            const m = root.matrix[row];
            const t = (&values[i].transformed.x)[row];
            valid &= t == m.x * 2 + m.y * 3 + m.z * 5;
        }
        foreach (uint component; 0 .. 4)
            valid &= fabsf(sampled[i * 4 + component]
                - cast(float) cast(ubyte)(17 * i + ((i & 1) ? 0 : 4) + component + 1) / 255.0f) < 0.00001f;
    }
    destroyCommandPool(pool);
    destroyTimelineSemaphore(timeline);
    destroyGpuHeap(readback);
    destroyGpuHeap(output);
    destroyGpuHeap(upload);
    destroySamplerDescriptorHeap(sourceSamplers);
    destroyTextureDescriptorHeap(sourceViews);
    destroySamplerDescriptorHeap(samplers);
    destroyTextureDescriptorHeap(views);
    foreach (texture; textures) destroyTexture(texture);
    destroyTextureHeap(textureHeap);
    destroyPso(pso);
    return valid;
}

@("nga.shaderAbi.rootLayoutPointersDescriptorSlots")
@system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip();
        const valid = testShaderAbi(device);
        waitIdle(device);
        destroyDevice(device);
        assert(valid, "shared shader root layout, matrices, GPU pointers, divergent texture slots "
            ~ "and sampler indices 3996..3999: FAIL");
    });
}

@("nga.shaderAbi.concurrentDisjointSlots")
@system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip();
        const valid = testShaderAbi(device, concurrent: true);
        waitIdle(device);
        destroyDevice(device);
        assert(valid, "descriptors written and copied by four threads, each on its own slots: FAIL");
    });
}
