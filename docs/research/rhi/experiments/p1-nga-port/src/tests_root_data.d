/**
Port of `tests/root_data_test.cpp` (`test_root_data`, `test_root_data_aligned`):
application root allocation, interleaved recording in two pools, arena reset,
GPU-written roots and indirect arguments, checked by readback.
*/
module tests_root_data;

import core.stdc.stdlib : free;
import core.stdc.string : memset;

import tests_common;
import nga;
import sparkles.test_runner.skip : skipTest;

/// `RootData` (tests/root_data_shared.h).
struct RootData
{
    uint* output;
    uint outputIndex;
    uint seed;
    uint[60] values;
}

/// `RootDataGenerate` (tests/root_data_generate_shared.h).
struct RootDataGenerate
{
    RootData* destination;
    uint* output;
    uint* dispatchArguments;
    uint firstIndex;
    uint seed;
}

static assert(RootData.sizeof == 256 && RootData.values.offsetof == 16);
static assert(RootDataGenerate.sizeof == 32);

private PSO* loadCompute(Device* device, string spirv, uint threads) @system
{
    auto code = loadShader(spirv);
    PSO* pso = createComputePso(device, ShaderStage(code, "computeMain", Uint32x3(threads, 1, 1)));
    free(cast(void*) code.ptr);
    return pso;
}

private void rootDataTest(string consumeSpirv) @system
{
    Device* device = deviceOrSkip();
    PSO* consume = loadCompute(device, consumeSpirv, 64);
    PSO* generate = loadCompute(device, shader!"root_data_generate.comp", 1);
    assert(consume && generate);
    CommandPool* pool = createCommandPool(device);
    CommandPool* externalPool = createCommandPool(device);
    TimelineSemaphore* timeline = createTimelineSemaphore(device);
    GpuHeap cpuRoots = createGpuHeap(device, 3 * RootData.sizeof + 2 * RootDataGenerate.sizeof);
    auto arena = BumpAllocator(cpuRoots.range);
    GpuHeap roots = createGpuHeap(device, 2 * RootData.sizeof + 16, MemoryType.gpuOnly);
    GpuHeap output = createGpuHeap(device, 6 * 64 * uint.sizeof, MemoryType.gpuOnly);
    GpuHeap readback = createGpuHeap(device, output.range.size, MemoryType.readback);
    bool valid = true;
    foreach (uint round; 0 .. 4)
    {
        CommandBuffer* first = beginCommands(pool);
        CommandBuffer* second = beginCommands(pool);
        bindPso(first, consume);
        bindPso(second, consume);
        RootData root;
        root.output = cast(uint*) output.range.gpu;
        foreach (uint i; 0 .. 3)
        {
            root.outputIndex = i * 64;
            root.seed = round * 100 + i;
            foreach (uint j; 0 .. 60) root.values[j] = root.seed * 7 + j;
            auto copied = arena.allocate!RootData();
            *copied.cpu = root;
            dispatch(i == 1 ? second : first, copied.gpu, Uint32x3(1, 1, 1));
        }
        memset(&root, 0, root.sizeof);
        bindPso(second, generate);
        auto generated = arena.allocate!RootDataGenerate();
        RootDataGenerate generatedValue = {
            destination: cast(RootData*) roots.range.gpu,
            output: cast(uint*) output.range.gpu,
            dispatchArguments: cast(uint*)(roots.range.gpu + 2 * RootData.sizeof),
            firstIndex: 3,
            seed: round * 100 + 3,
        };
        *generated.cpu = generatedValue;
        dispatch(second, generated.gpu, Uint32x3(2, 1, 1));
        endCommands(first);
        endCommands(second);
        CommandBuffer* third = beginCommands(externalPool);
        barrier(third, Stage.compute, Access.shaderWrite,
            Stage.compute | Stage.indirect, Access.shaderRead | Access.indirectRead);
        bindPso(third, consume);
        dispatch(third, roots.range.gpu, Uint32x3(1, 1, 1));
        dispatchIndirect(third, roots.range.gpu + RootData.sizeof, GpuRange(roots.range.gpu + 2 * RootData.sizeof, 12));
        barrier(third, Stage.compute | Stage.indirect, Access.shaderRead | Access.indirectRead,
            Stage.compute, Access.shaderWrite);
        auto rewritten = arena.allocate!RootDataGenerate();
        generatedValue.firstIndex = 5;
        generatedValue.seed = round * 100 + 5;
        *rewritten.cpu = generatedValue;
        bindPso(third, generate);
        dispatch(third, rewritten.gpu, Uint32x3(1, 1, 1));
        barrier(third, Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderRead);
        bindPso(third, consume);
        dispatch(third, roots.range.gpu, Uint32x3(1, 1, 1));
        barrier(third, Stage.compute, Access.shaderWrite, Stage.transfer, Access.transferRead);
        copyMemory(third, gpuRange(output), gpuRange(readback));
        barrier(third, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        endCommands(third);
        CommandBuffer*[3] all = [first, second, third];
        submit(device, SubmitDesc(commands: all[], completion: TimelinePoint(timeline, round + 1)));
        waitTimeline(TimelinePoint(timeline, round + 1));
        const actual = cast(const(uint)*) readback.range.cpu;
        foreach (uint i; 0 .. 6)
            foreach (uint lane; 0 .. 64)
            {
                const uint seed = round * 100 + i;
                uint expected = seed + lane;
                foreach (uint j; 0 .. 60) expected = (expected * 33u) ^ (seed * 7 + j);
                if (actual[i * 64 + lane] != expected) valid = false;
            }
        resetCommandPool(pool);
        resetCommandPool(externalPool);
        arena.reset();
    }
    waitIdle(device);
    destroyCommandPool(externalPool);
    destroyCommandPool(pool);
    destroyGpuHeap(readback);
    destroyGpuHeap(output);
    destroyGpuHeap(roots);
    destroyGpuHeap(cpuRoots);
    destroyTimelineSemaphore(timeline);
    destroyPso(generate);
    destroyPso(consume);
    destroyDevice(device);
    assert(valid, "Application root allocation, interleaved recording, arena reset, "
        ~ "GPU-written roots and indirect arguments: FAIL");
}

@("nga.rootData.gpuWrittenRootsAndIndirectArguments")
@system unittest
{
    onBigStack(() => rootDataTest(shader!"root_data.comp"));
}

@("nga.rootData.aligned")
@system unittest
{
    onBigStack(() => rootDataTest(shader!"root_data_aligned.comp"));
}

/// P5: the consuming kernel compiled from D (`p5-d-shaders/shaders/root_data.d`)
/// instead of Slang, against the same Slang-compiled generator. SPIR-V only:
/// P5 has no Metal target.
version (NgaMetal) {} else
@("nga.rootData.dShader")
@system unittest
{
    // P4a: P5's SPIR-V binds its root through the descriptor heap's push
    // address; the heap emulation has no D-shader variant.
    version (NgaHeapEmulation)
        skipTest("P5's D shaders target the descriptor heap; no emulation variant");
    else
        onBigStack(() => rootDataTest(import("spv/root_data.comp.spv")));
}
