#!/usr/bin/env dub
/+ dub.sdl:
    name "rhi_draw_bench"
    dependency "sparkles:rhi" path="../../.."
    dependency "sparkles:rhi-oracle" path="../../.."
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
    buildType "bench" {
        buildOptions "optimize" "inline"
        dflags "-O3" "-mcpu=native" platform="ldc"
    }
    buildType "bench-unchecked" {
        buildOptions "releaseMode" "optimize" "inline"
        dflags "-O3" "-mcpu=native" platform="ldc"
    }
+/
/**
What a draw costs the CPU: the benchmark of the prototype P1
(`docs/research/rhi/experiments/p1-nga-port/src/bench.d`) on `sparkles:rhi`, whose
numbers it prints in the same columns. Keep the two in step.

One render pass into a 1024×1024 texture; N quads, each a draw of six
corners pulled through a root of its own, which the CPU writes as it records. Then the
same quads as one draw of N instances. Measured: recording from `beginCommands`
to `endCommands`, `submit`, and the GPU's time over the pass. Each of 15 runs
counts, after 3 that do not, and the last frame's texels are checked.

    ci run libs/rhi-oracle/tools/draw-bench.d -b bench -- "RX 9070"

The argument is a part of the GPU's name, and a second argument caps N.
*/
module rhi_draw_bench;

import core.time : MonoTime;
import std.algorithm : sort;
import std.conv : to;
import std.stdio : writefln;

import sparkles.rhi;
import sparkles.rhi.oracle_roots_test : BenchInstance, BenchInstancedRoot, BenchQuadRoot;
import sparkles.rhi_oracle.bench_shaders : benchFragment, benchVertex;

enum uint targetSize = 1024;
enum uint grid = 128; // cells of 8 × 8 pixels
enum uint warmUps = 3;
enum uint runs = 15;
enum uint mostQuads = 100_000;
static immutable uint[3] counts = [1000, 10_000, mostQuads];

/// The median, and the least, of what 15 runs took, in nanoseconds.
struct Times
{
    ulong[runs] of;

    ulong median() => sorted[runs / 2];
    ulong least() => sorted[0];

    private ulong[] sorted()
    {
        of[].sort();
        return of[];
    }
}

void say(void*, scope const(char)[] message) nothrow @nogc
{
    import core.stdc.stdio : fprintf, stderr;

    fprintf(stderr, "%.*s\n", cast(int) message.length, message.ptr);
}

void need(GpuError error, string what)
{
    if (error != GpuError.none)
        throw new Exception(what ~ ": " ~ error.to!string);
}

T* need(T)(T* made, string what)
{
    if (made is null)
        throw new Exception("no " ~ what);
    return made;
}

Float2 offsetOf(uint i) nothrow @nogc
{
    const cell = i % (grid * grid);
    return Float2([cell % grid * (2.0f / grid) - 1, cell / grid * (2.0f / grid) - 1]);
}

Float4 colorOf(uint i) nothrow @nogc => Float4([(i & 255) / 255.0f, (i >> 8 & 255) / 255.0f, 0.5f, 1]);

int main(string[] args)
{
    const most = args.length > 2 ? args[2].to!uint : mostQuads;
    DeviceDesc desc = { adapter: args.length > 1 ? args[1] : "", diagnostics: Diagnostics(&say) };
    auto made = createDevice(desc);
    if (made.error == GpuError.unsupported)
        return 77;
    need(made.error, "createDevice");
    auto device = made.device;
    const caps = deviceCaps(device);

    Pso* pso(bool instanced)
    {
        static immutable targets = [ColorTargetDesc(Format.rgba8Unorm)];
        RasterPsoDesc d = { vertex: benchVertex(instanced), fragment: benchFragment(instanced), colorTargets: targets };
        return need(createRasterPso(device, d), "PSO");
    }

    auto quad = pso(false), instanced = pso(true);
    const image = TextureDesc(extent: Uint32x3(targetSize, targetSize, 1), format: Format.rgba8Unorm,
        usage: TextureUsage.colorAttachment | TextureUsage.transferSource);
    auto textureHeap = createTextureHeap(device, getTextureSizeAlign(device, image).size);
    auto target = need(createTexture(device, image, textureHeap, 0), "target");
    auto view = need(createRenderView(target), "view");
    auto vertices = createGpuHeap(device, 6 * Float2.sizeof);
    static immutable float[2][6] corners = [[0, 0], [1, 0], [0, 1], [0, 1], [1, 0], [1, 1]];
    (cast(float[2]*) vertices.cpu)[0 .. corners.length] = corners[];
    auto roots = createGpuHeap(device, ulong(mostQuads) * BenchQuadRoot.sizeof);
    auto instances = createGpuHeap(device, ulong(mostQuads) * BenchInstance.sizeof);
    auto back = createGpuHeap(device, targetSize * targetSize * 4, MemoryType.readback);
    auto pool = need(createCommandPool(device, CommandPoolDesc(commands: mostQuads + 16, timestamps: 2)), "pool");
    auto timeline = need(createTimeline(device), "timeline");
    ulong last;

    void go(CommandBuffer* c)
    {
        CommandBuffer*[1] buffers = [c];
        SubmitDesc work = { commandBuffers: buffers[], completion: TimelinePoint(timeline, ++last) };
        need(submit(device, work), "submit");
    }

    void finish() => need(waitTimeline(TimelinePoint(timeline, last)), "waitTimeline");

    auto first = beginCommands(pool);
    initializeTexture(first, target);
    barrier(first, Stage.transfer, Access.transferWrite, Stage.colorOutput, Access.colorWrite);
    need(endCommands(first), "the initialization");
    go(first);
    finish();

    /// The centre texel of each of the last grid's worth of quads.
    void check(uint quads, string what)
    {
        need(resetCommandPool(pool), "resetCommandPool");
        auto c = beginCommands(pool);
        // The last check wrote the same bytes.
        barrier(c, Stage.colorOutput | Stage.transfer, Access.colorWrite | Access.transferWrite, Stage.transfer,
            Access.transferRead | Access.transferWrite);
        copyTextureToMemory(c, back.range, target,
            TextureRegion(0, 0, 1, Uint32x3(0, 0, 0), Uint32x3(targetSize, targetSize, 1)));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        need(endCommands(c), "the readback");
        go(c);
        finish();
        uint wrong;
        foreach (i; quads > grid * grid ? quads - grid * grid : 0 .. quads)
        {
            const cell = i % (grid * grid);
            const at = (size_t(cell / grid * 8 + 3) * targetSize + cell % grid * 8 + 3) * 4;
            const texel = back.cpu[at .. at + 4];
            wrong += texel[0] != (i & 255) || texel[1] != (i >> 8 & 255) || texel[2] < 127 || texel[2] > 128
                || texel[3] != 255;
        }
        if (wrong != 0)
            throw new Exception(wrong.to!string ~ " wrong quads, " ~ what);
    }

    /// Runs one variant for each N, whose roots and draws `write` makes.
    void measure(string what, Pso* pso, scope void delegate(CommandBuffer*, uint) nothrow @nogc write)
    {
        foreach (quads; counts)
        {
            if (quads > most)
                break;
            Times record, handing, gpu;
            foreach (run; 0 .. warmUps + runs)
            {
                need(resetCommandPool(pool), "resetCommandPool");
                const t0 = MonoTime.currTime;

                auto c = beginCommands(pool);
                // After the last run's pass, and the check's copy from the target.
                barrier(c, Stage.colorOutput | Stage.transfer, Access.colorWrite, Stage.colorOutput,
                    Access.colorWrite);
                writeTimestamp(c, 0, Stage.allCommands);
                ColorAttachment[1] colors = [ColorAttachment(view, LoadOp.clear, StoreOp.store, [0, 0, 0, 1])];
                beginRenderPass(c, RenderPassDesc(colors[]));
                bindPso(c, pso);
                write(c, quads);
                endRenderPass(c);
                writeTimestamp(c, 1, Stage.allCommands);
                const error = endCommands(c);
                const t1 = MonoTime.currTime;
                need(error, what);
                go(c);
                const t2 = MonoTime.currTime;
                finish();
                if (run < warmUps)
                    continue;
                record.of[run - warmUps] = (t1 - t0).total!"nsecs";
                handing.of[run - warmUps] = (t2 - t1).total!"nsecs";
                const from = readTimestamp(c, 0), to_ = readTimestamp(c, 1);
                if (!from.isNull && !to_.isNull)
                    gpu.of[run - warmUps] = cast(ulong)((to_.get - from.get) * caps.timestampPeriodNs.get);
            }
            check(quads, what);
            writefln("%-6d  %10.1f  %10.1f %10.1f  %8.1f  %10.1f  %d", quads, double(record.median) / quads,
                record.median / 1e3, record.least / 1e3, handing.median / 1e3, gpu.median / 1e3, runs);
        }
    }

    const scale = Float2([1.5f / grid, 1.5f / grid]);
    writefln("# sparkles:rhi, device: %s", caps.name);
    writefln("# draws  record_ns_per_draw(median)  record_us(median,min)  submit_us(median)  gpu_us(median)  runs");
    measure("a draw each", quad, (c, quads) {
        auto cpu = cast(BenchQuadRoot*) roots.cpu;
        foreach (i; 0 .. quads)
        {
            cpu[i] = BenchQuadRoot(GpuPointer!Float2(vertices.address), offsetOf(i), colorOf(i), scale);
            draw(c, roots.address + ulong(i) * BenchQuadRoot.sizeof, DrawDesc(6));
        }
    });
    writefln("# quads, one draw of N instances");
    measure("one draw", instanced, (c, quads) {
        auto cpu = cast(BenchInstance*) instances.cpu;
        foreach (i; 0 .. quads)
            cpu[i] = BenchInstance(colorOf(i), offsetOf(i));
        *cast(BenchInstancedRoot*) roots.cpu = BenchInstancedRoot(GpuPointer!Float2(vertices.address),
            GpuPointer!BenchInstance(instances.address), scale);
        draw(c, roots.address, DrawDesc(6, quads));
    });

    need(waitIdle(device), "waitIdle");
    destroyCommandPool(pool);
    destroyTimeline(timeline);
    destroyRenderView(view);
    destroyTexture(target);
    destroyTextureHeap(textureHeap);
    foreach (heap; [vertices, roots, instances, back])
        destroyGpuHeap(heap);
    destroyPso(quad);
    destroyPso(instanced);
    destroyDevice(device);
    return 0;
}
