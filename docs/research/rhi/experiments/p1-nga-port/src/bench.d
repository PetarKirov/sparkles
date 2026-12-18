/**
P1 per-draw CPU benchmark against the D port. `bench_cpp/bench.cpp` is the same
program against the C++ original; keep the two in step.

One render pass into a 1024×1024 rgba8 texture; N small quads, each drawn with
`draw(commands, root, 6)`: six float2 corners vertex-pulled from a GPU heap
through the root pointer, the colour from the root. Every draw has its own
48-byte root, bump-allocated from a `cpuVisible` heap and written by the CPU
while recording. The PSO is bound once. Measured per run: CPU time from
`beginCommands` to `endCommands` (root writes included), CPU time of `submit`,
and GPU time between two timestamps around the render pass.

Build: `dub build -c bench -b bench-exe --compiler=ldc2` (assertions live) or
`-b bench-exe-unchecked` (none, as the C++ Release build). Run from this
package's directory, or pass the shader directory (`shaders/spv`, or
`shaders/metallib` on macOS) as the first argument; a second argument caps N
(validation runs use 1000).
*/
module bench;

import core.stdc.stdio : FILE, fclose, fopen, fprintf, fread, fseek, ftell, printf, rewind, snprintf, stderr, SEEK_END;
import core.stdc.stdlib : exit, free, malloc, qsort;
import core.stdc.string : memcpy;
version (OSX)
{
    // druntime declares no `clock_gettime` for Darwin; libSystem has it (macOS 10.12+).
    // Its CLOCK_MONOTONIC ticks in microseconds, so both benchmarks use
    // CLOCK_UPTIME_RAW (mach_absolute_time, 41.7 ns ticks) on macOS.
    import core.sys.posix.time : timespec;
    private extern (C) int clock_gettime(int clock, timespec* time) nothrow @nogc;
    private enum benchClock = 8; /// `_CLOCK_UPTIME_RAW` in <time.h>
}
else
{
    import core.sys.posix.time : clock_gettime, CLOCK_MONOTONIC, timespec;
    private enum benchClock = CLOCK_MONOTONIC;
}

import nga;

/// C's argv: druntime's `string[] args` slices are not NUL-terminated.
int main()
{
    import core.runtime : Runtime;
    return run(Runtime.cArgs.argc, Runtime.cArgs.argv);
}

nothrow @nogc @system:

/// P4: the backend's shader binaries, from the same Slang sources (`shaders/build.sh`).
version (NgaMetal)
{
    private enum defaultShaderDir = "shaders/metallib";
    private enum shaderExtension = "metallib";
}
else
{
    private enum defaultShaderDir = "shaders/spv";
    private enum shaderExtension = "spv";
}

private enum uint targetSize = 1024;
private enum uint grid = 128; // 128 × 128 cells of 8 × 8 pixels
private enum uint warmupRuns = 3;
private enum uint measuredRuns = 15;
private enum uint maxDraws = 100_000;

struct Float2 { float x = 0, y = 0; }
struct Float4 { float x = 0, y = 0, z = 0, w = 0; }

/// `BenchQuadRoot` (shaders/bench_quad_shared.h).
struct BenchQuadRoot
{
    Float2* vertices;
    Float2 offset;
    Float4 color;
    Float2 scale;
    uint[2] padding;
}

static assert(BenchQuadRoot.sizeof == 48);

/// `BenchInstance` and `BenchInstancedRoot` (shaders/bench_instanced_shared.h).
struct BenchInstance
{
    Float4 color;
    Float2 offset;
    Float2 padding;
}

/// ditto
struct BenchInstancedRoot
{
    Float2* vertices;
    BenchInstance* instances;
    Float2 scale;
    uint[2] padding;
}

static assert(BenchInstance.sizeof == 32);
static assert(BenchInstancedRoot.sizeof == 32);

private ulong nowNs()
{
    timespec ts;
    clock_gettime(benchClock, &ts);
    return ulong(ts.tv_sec) * 1_000_000_000UL + ulong(ts.tv_nsec);
}

private const(ubyte)[] load(const(char)* path)
{
    FILE* file = fopen(path, "rb");
    if (!file) { fprintf(stderr, "cannot open %s\n", path); exit(1); }
    fseek(file, 0, SEEK_END);
    const long size = ftell(file);
    rewind(file);
    auto data = cast(ubyte*) malloc(cast(size_t) size);
    if (fread(data, 1, cast(size_t) size, file) != cast(size_t) size) exit(1);
    fclose(file);
    return data[0 .. cast(size_t) size];
}

private extern (C) int compare(scope const void* a, scope const void* b)
{
    const x = *cast(const(ulong)*) a, y = *cast(const(ulong)*) b;
    return x < y ? -1 : x > y;
}

private ulong median(ulong* values, uint count)
{
    qsort(values, count, ulong.sizeof, &compare);
    return values[count / 2];
}

int run(int argc, const(char*)* argv)
{
    const(char)* shaderDir = argc > 1 ? argv[1] : defaultShaderDir;
    const DeviceInit init = createDevice();
    if (init.error != GpuError.none) { fprintf(stderr, "createDevice failed (%u)\n", cast(uint) init.error); return 77; }
    Device* device = cast(Device*) init.device;
    const caps = &getDeviceCaps(device);

    char[512] path;
    snprintf(path.ptr, path.length, "%s/bench_quad.vert.%s", shaderDir, shaderExtension.ptr);
    auto vertex = load(path.ptr);
    snprintf(path.ptr, path.length, "%s/bench_quad.frag.%s", shaderDir, shaderExtension.ptr);
    auto fragment = load(path.ptr);
    ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.rgba8Unorm)];
    PSO* pso = createGraphicsPso(device, GraphicsPSODesc(
        vertex: ShaderStage(vertex, "vertexMain"),
        fragment: ShaderStage(fragment, "fragmentMain"),
        colorTargets: targets[],
    ));
    free(cast(void*) vertex.ptr);
    free(cast(void*) fragment.ptr);
    if (!pso) return 1;

    const targetDesc = TextureDesc(extent: Uint32x3(targetSize, targetSize, 1), format: Format.rgba8Unorm,
        usage: TextureUsage.colorAttachment | TextureUsage.transferSource);
    TextureHeap textureHeap = createTextureHeap(device, getTextureSizeAlign(device, targetDesc).size);
    Texture* target = createTexture(device, targetDesc, textureHeap, 0);
    RenderView* view = createRenderView(target);

    GpuHeap vertices = createGpuHeap(device, 6 * Float2.sizeof);
    const Float2[6] corners = [Float2(0, 0), Float2(1, 0), Float2(0, 1), Float2(0, 1), Float2(1, 0), Float2(1, 1)];
    memcpy(vertices.range.cpu, corners.ptr, corners.sizeof);
    GpuHeap roots = createGpuHeap(device, ulong(maxDraws) * BenchQuadRoot.sizeof);

    CommandPool* pool = createCommandPool(device);
    auto timeline = TimelinePoint(createTimelineSemaphore(device));
    CommandBuffer* commands = beginCommands(pool);
    initializeTexture(commands, target);
    endCommands(commands);
    ++timeline.value;
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: timeline));
    waitTimeline(timeline);

    printf("# NoGraphicsAPI D port, device: %s\n", caps.deviceName);
    printf("# draws  record_ns_per_draw(median)  record_us(median,min)  submit_us(median)  gpu_us(median)  runs\n");
    static immutable uint[3] drawCounts = [1000, 10_000, 100_000];
    // Optional second argument: the largest N to run (validation runs use 1000).
    import core.stdc.stdlib : atoi;
    const uint maxN = argc > 2 ? cast(uint) atoi(argv[2]) : maxDraws;
    import core.stdc.stdlib : getenv;
    const(char)* sameRootValue = getenv("P4A_BENCH_SAME_ROOT");
    const bool sameRoot = sameRootValue && sameRootValue[0] == '1';
    if (sameRoot) printf("# P4A_BENCH_SAME_ROOT=1: one root push per frame, no readback check\n");
    // Reads the last frame back and checks the centre texel of each of the
    // last `quads` quads (the last grid's worth): both paths draw quad i in
    // cell i mod grid², coloured (i & 255, i >> 8 & 255, 0.5, 1).
    bool frameIsRight(uint quads, const(char)* what)
    {
        GpuHeap readback = createGpuHeap(device, ulong(targetSize) * targetSize * 4, MemoryType.readback);
        resetCommandPool(pool);
        commands = beginCommands(pool);
        barrier(commands, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
        copyTextureToMemory(commands, target, gpuRange(readback));
        barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        endCommands(commands);
        ++timeline.value;
        submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: timeline));
        waitTimeline(timeline);
        const texels = cast(const(ubyte)*) readback.range.cpu;
        uint wrong;
        foreach (uint i; quads > grid * grid ? quads - grid * grid : 0 .. quads)
        {
            const uint cell = i % (grid * grid);
            const size_t at = (size_t((cell / grid) * 8 + 3) * targetSize + (cell % grid) * 8 + 3) * 4;
            const ubyte b = texels[at + 2];
            if (texels[at] != (i & 255) || texels[at + 1] != ((i >> 8) & 255) || b < 127 || b > 128 || texels[at + 3] != 255)
                ++wrong;
        }
        destroyGpuHeap(readback);
        if (wrong) fprintf(stderr, "%s N=%u: %u quads drew the wrong colour\n", what, quads, wrong);
        return wrong == 0;
    }

    foreach (draws; drawCounts)
    {
        if (draws > maxN) break;
        ulong[measuredRuns] record, submitTime, gpu;
        foreach (run; 0 .. warmupRuns + measuredRuns)
        {
            resetCommandPool(pool);
            ulong[2] stamps;
            ulong offset = 0; // bump allocator over the root heap, 16-byte aligned
            const t0 = nowNs();
            commands = beginCommands(pool);
            writeTimestamp(commands, &stamps[0]);
            const color = ColorAttachment(renderView: view, load: LoadOp.clear, clear: ClearColor(0, 0, 0, 1));
            beginRenderPass(commands, RenderingDesc(colors: (&color)[0 .. 1]));
            bindPso(commands, pso);
            foreach (uint i; 0 .. draws)
            {
                auto cpu = cast(BenchQuadRoot*)(roots.range.cpu + offset);
                auto gpuRoot = cast(const(BenchQuadRoot)*)(roots.range.gpu + offset);
                offset += (BenchQuadRoot.sizeof + 15) & ~ulong(15);
                const uint cell = i % (grid * grid);
                *cpu = BenchQuadRoot(
                    vertices: cast(Float2*) vertices.range.gpu,
                    offset: Float2(cast(float)(cell % grid) * (2.0f / grid) - 1.0f, cast(float)(cell / grid) * (2.0f / grid) - 1.0f),
                    color: Float4(cast(float)(i & 255) / 255.0f, cast(float)((i >> 8) & 255) / 255.0f, 0.5f, 1.0f),
                    scale: Float2(1.5f / grid, 1.5f / grid),
                );
                // P4a: `P4A_BENCH_SAME_ROOT=1` pushes the root only before the
                // first draw (a null root pushes nothing), to measure what a
                // per-draw root change costs a driver; every quad then lands
                // in cell 0, so the readback check is skipped.
                draw(commands, sameRoot && i ? null : gpuRoot, 6);
            }
            endRenderPass(commands);
            writeTimestamp(commands, &stamps[1]);
            endCommands(commands);
            const t1 = nowNs();
            ++timeline.value;
            submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: timeline));
            const t2 = nowNs();
            waitTimeline(timeline);
            readTimestamps(pool);
            if (run >= warmupRuns)
            {
                record[run - warmupRuns] = t1 - t0;
                submitTime[run - warmupRuns] = t2 - t1;
                gpu[run - warmupRuns] = cast(ulong)(cast(double)(stamps[1] - stamps[0]) * caps.timestampPeriodNs);
            }
        }
        if (!sameRoot && !frameIsRight(draws, "per-draw")) return 1;
        ulong[measuredRuns] recordSorted = record;
        const recordMedian = median(recordSorted.ptr, measuredRuns);
        printf("%-6u  %10.1f  %10.1f %10.1f  %8.1f  %10.1f  %u\n", draws, cast(double) recordMedian / draws,
            cast(double) recordMedian / 1000.0, cast(double) recordSorted[0] / 1000.0,
            cast(double) median(submitTime.ptr, measuredRuns) / 1000.0,
            cast(double) median(gpu.ptr, measuredRuns) / 1000.0, measuredRuns);
        printf("# raw record_ns:");
        foreach (value; record) printf(" %llu", value);
        printf("\n");
    }

    // The instanced variant: the same N quads as ONE draw, the way the
    // ui-vulkan canvas batches them. The CPU writes one 32-byte instance per
    // quad straight into a cpu_visible heap and one root that points at them;
    // nothing is uploaded or copied. Comparable with ../p1-canvas-baseline.
    {
        snprintf(path.ptr, path.length, "%s/bench_instanced.vert.%s", shaderDir, shaderExtension.ptr);
        auto ivertex = load(path.ptr);
        snprintf(path.ptr, path.length, "%s/bench_instanced.frag.%s", shaderDir, shaderExtension.ptr);
        auto ifragment = load(path.ptr);
        PSO* ipso = createGraphicsPso(device, GraphicsPSODesc(
            vertex: ShaderStage(ivertex, "vertexMain"),
            fragment: ShaderStage(ifragment, "fragmentMain"),
            colorTargets: targets[],
        ));
        free(cast(void*) ivertex.ptr);
        free(cast(void*) ifragment.ptr);
        if (!ipso) return 1;
        GpuHeap instances = createGpuHeap(device, ulong(maxDraws) * BenchInstance.sizeof);
        GpuHeap iroot = createGpuHeap(device, BenchInstancedRoot.sizeof);

        printf("# instanced: one draw of N instances\n");
        printf("# quads  record_ns_per_quad(median)  record_us(median,min)  submit_us(median)  gpu_us(median)  runs\n");
        foreach (quads; drawCounts)
        {
            if (quads > maxN) break;
            ulong[measuredRuns] record, submitTime, gpu;
            foreach (run; 0 .. warmupRuns + measuredRuns)
            {
                resetCommandPool(pool);
                ulong[2] stamps;
                const t0 = nowNs();
                auto cpuInstances = cast(BenchInstance*) instances.range.cpu;
                foreach (uint i; 0 .. quads)
                {
                    const uint cell = i % (grid * grid);
                    cpuInstances[i] = BenchInstance(
                        color: Float4(cast(float)(i & 255) / 255.0f, cast(float)((i >> 8) & 255) / 255.0f, 0.5f, 1.0f),
                        offset: Float2(cast(float)(cell % grid) * (2.0f / grid) - 1.0f, cast(float)(cell / grid) * (2.0f / grid) - 1.0f),
                    );
                }
                *cast(BenchInstancedRoot*) iroot.range.cpu = BenchInstancedRoot(
                    vertices: cast(Float2*) vertices.range.gpu,
                    instances: cast(BenchInstance*) instances.range.gpu,
                    scale: Float2(1.5f / grid, 1.5f / grid),
                );
                commands = beginCommands(pool);
                writeTimestamp(commands, &stamps[0]);
                const color = ColorAttachment(renderView: view, load: LoadOp.clear, clear: ClearColor(0, 0, 0, 1));
                beginRenderPass(commands, RenderingDesc(colors: (&color)[0 .. 1]));
                bindPso(commands, ipso);
                draw(commands, iroot.range.gpu, 6, quads);
                endRenderPass(commands);
                writeTimestamp(commands, &stamps[1]);
                endCommands(commands);
                const t1 = nowNs();
                ++timeline.value;
                submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: timeline));
                const t2 = nowNs();
                waitTimeline(timeline);
                readTimestamps(pool);
                if (run >= warmupRuns)
                {
                    record[run - warmupRuns] = t1 - t0;
                    submitTime[run - warmupRuns] = t2 - t1;
                    gpu[run - warmupRuns] = cast(ulong)(cast(double)(stamps[1] - stamps[0]) * caps.timestampPeriodNs);
                }
            }
            // The instanced path must draw what the per-draw path draws:
            // read the last frame back and check every quad's centre texel.
            if (!frameIsRight(quads, "instanced")) return 1;
            ulong[measuredRuns] recordSorted = record;
            const recordMedian = median(recordSorted.ptr, measuredRuns);
            printf("%-6u  %10.1f  %10.1f %10.1f  %8.1f  %10.1f  %u\n", quads, cast(double) recordMedian / quads,
                cast(double) recordMedian / 1000.0, cast(double) recordSorted[0] / 1000.0,
                cast(double) median(submitTime.ptr, measuredRuns) / 1000.0,
                cast(double) median(gpu.ptr, measuredRuns) / 1000.0, measuredRuns);
        }
        waitIdle(device);
        destroyGpuHeap(iroot);
        destroyGpuHeap(instances);
        destroyPso(ipso);
    }

    waitIdle(device);
    destroyCommandPool(pool);
    destroyTimelineSemaphore(timeline.semaphore);
    destroyGpuHeap(roots);
    destroyGpuHeap(vertices);
    destroyRenderView(view);
    destroyTexture(target);
    destroyTextureHeap(textureHeap);
    destroyPso(pso);
    destroyDevice(device);
    return 0;
}
