/**
What every scenario stands on: windows from `sparkles:wsi`, a device from P1, and
a scene whose frames can be checked. The quads and their colours are P6's.
*/
module rig;

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm : sort;
import std.math : abs, round;
import std.stdio : stderr, writefln, writeln;

import sparkles.event_horizon : DefaultLoop, LoopConfig;
import sparkles.wsi;
import sparkles.wsi.platform.appkit : AppKitWsi;

import layer;
import nga;
import nga.metal.bindings;
import nga.metal.state : DeviceState, RenderViewState, st, TextureState;

/// Milliseconds on `CACurrentMediaTime`'s clock, which `presentedTime` shares.
double nowMs() nothrow @nogc => CACurrentMediaTime() * 1000;

/// The failed checks of the run.
int failures;

/// A claim the run tests.
void check(bool ok, string what)
{
    writefln("  %s %s", ok ? "ok  " : "FAIL", what);
    if (!ok) ++failures;
}

/// Median, p95, maximum.
void report(string what, double[] values)
{
    if (!values.length)
    {
        writefln("  %s: none", what);
        return;
    }
    auto v = values.dup;
    v.sort();
    writefln("  %s: n %s, min %.2f, median %.2f, p95 %.2f, max %.2f", what, v.length, v[0], v[$ / 2],
        v[$ * 95 / 100 < $ ? $ * 95 / 100 : $ - 1], v[$ - 1]);
}

/// A window of `sparkles:wsi` and its layer.
struct Window
{
    WindowId id;
    Ref!NSWindow native;
    Ref!CAMetalLayer layer;
    SurfaceMetrics metrics;
    bool occluded;
    bool gone;
}

/// The window system and the windows of a run.
struct Desktop
{
    DefaultLoop loop;
    AppKitWsi wsi;
    Window*[] windows;

    @disable this(this);

    void open()
    {
        assert(!DefaultLoop.create(loop, LoopConfig()).hasError);
        // An accessory: no Dock icon, and the user's application keeps the focus.
        auto opened = AppKitWsi.open(wsi, WsiConfig(activation: ActivationPolicy.accessory));
        assert(!opened.hasError, "AppKitWsi.open");
    }

    Window* window(string title, float width = 320, float height = 200)
    {
        WindowConfig config;
        config.title.assign(title);
        config.logicalSize = LogicalSize(width, height);
        auto created = wsi.createWindow(config);
        assert(!created.hasError, "createWindow");
        auto w = new Window(created.value);
        auto handles = wsi.nativeHandles(w.id);
        assert(!handles.hasError, "nativeHandles");
        handles.value.window.match!((in AppKitWindowHandle h) {
            w.native = Ref!NSWindow(as!NSWindow(cast(void*) h.window));
            w.layer = Ref!CAMetalLayer(as!CAMetalLayer(cast(void*) h.layer));
        }, (_) {});
        assert(w.native.get && w.layer.get);
        windows ~= w;
        pump(20.msecs);
        return w;
    }

    void pump(Duration timeout = Duration.zero)
    {
        loop.runHostedOnce(wsi, timeout);
        wsi.drain((WindowEvent event) {
            foreach (w; windows)
                if (w.id == event.window && !w.gone)
                    event.payload.match!(
                        (in ReadyEvent v) { w.metrics = v.metrics; },
                        (in SurfaceMetricsChangedEvent v) { w.metrics = v.metrics; },
                        (in OccludedEvent v) { w.occluded = v.occluded; },
                        (_) {});
        });
    }

    /// Turns the run loop for `duration`.
    void spin(Duration duration)
    {
        const until = MonoTime.currTime + duration;
        while (MonoTime.currTime < until)
            pump(5.msecs);
    }

    void close(Window* w)
    {
        w.gone = true;
        wsi.destroyWindow(w.id);
    }
}

/// The MTLDevice behind P1's handle.
MTLDevice metalOf(Device* device) => st(device).metal;

/// Queue zero's `MTL4CommandQueue`.
MTL4CommandQueue queueOf(Device* device) => st(device).queues[0].queue;

// ---------------------------------------------------------------------------
// The scene

struct Instance
{
    float[4] color;
    float[2] offset;
    float[2] padding;
}

struct InstancedRoot
{
    const(void)* vertices, instances;
    float[2] scale;
    uint[2] padding;
}

struct BurnRoot
{
    void* output, cancel;
    uint iterations, checkEvery;
    uint[2] padding;
}

enum uint cols = 8, rows = 6, quads = cols * rows, slots = 4;
enum uint burnGroups = 256;

float[4] quadColour(uint i, ulong frame) => [((i * 37 + cast(uint) frame * 5) % 256) / 255.0f,
    ((i * 91) % 256) / 255.0f, ((i * 53 + 128) % 256) / 255.0f, 1.0f];

float[4] groundColour(ulong frame) => [0.1f, 0.1f, ((frame * 3) % 256) / 255.0f, 1.0f];

/// What a program keeps on a device: made again after a loss.
struct Scene
{
    Device* device;
    PSO* pso, burn;
    GpuHeap vertices, burnOutput;
    GpuHeap[slots] instances, roots, burnRoots, readback;
    CommandPool*[slots] pools;
    TimelineSemaphore* timeline;
    ulong value; /// the last value submitted

    void create(Device* d)
    {
        device = d;
        vertices = createGpuHeap(device, 6 * 2 * float.sizeof);
        const float[12] corners = [0, 0, 1, 0, 0, 1, 0, 1, 1, 0, 1, 1];
        (cast(float*) vertices.range.cpu)[0 .. 12] = corners[];
        burnOutput = createGpuHeap(device, burnGroups * 64 * uint.sizeof, MemoryType.gpuOnly);
        foreach (s; 0 .. slots)
        {
            instances[s] = createGpuHeap(device, quads * Instance.sizeof);
            roots[s] = createGpuHeap(device, InstancedRoot.sizeof);
            burnRoots[s] = createGpuHeap(device, BurnRoot.sizeof);
            pools[s] = createCommandPool(device);
        }
        timeline = createTimelineSemaphore(device);
        static immutable vertexCode = cast(immutable(ubyte)[]) import("bench_instanced.vert.metallib");
        static immutable fragmentCode = cast(immutable(ubyte)[]) import("bench_instanced.frag.metallib");
        static immutable burnCode = cast(immutable(ubyte)[]) import("burn.comp.metallib");
        ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.bgra8Unorm)];
        pso = createGraphicsPso(device, GraphicsPSODesc(vertex: ShaderStage(vertexCode, "vertexMain"),
            fragment: ShaderStage(fragmentCode, "fragmentMain"), colorTargets: targets[]));
        burn = createComputePso(device, ShaderStage(burnCode, "computeMain", Uint32x3(64, 1, 1)));
        assert(pso && burn);
    }

    /// Destroys everything. The device must be drained.
    void destroy()
    {
        if (!device) return;
        foreach (s; 0 .. slots)
        {
            destroyCommandPool(pools[s]);
            destroyGpuHeap(instances[s]);
            destroyGpuHeap(roots[s]);
            destroyGpuHeap(burnRoots[s]);
            if (readback[s].owner) destroyGpuHeap(readback[s]);
        }
        destroyGpuHeap(vertices);
        destroyGpuHeap(burnOutput);
        destroyPso(pso);
        destroyPso(burn);
        destroyTimelineSemaphore(timeline);
        this = Scene.init;
    }

    /// The next completion point of the program's timeline.
    TimelinePoint next() => TimelinePoint(timeline, ++value);

    /**
    Records frame `frame` onto `view` from slot `s`, which must be idle: an
    optional compute job first (`burnRounds`), the quads, and a copy of the
    whole drawable into the slot's readback heap.
    */
    CommandBuffer* record(uint s, RenderView* view, Texture* texture, Uint32x2 extent, ulong frame,
        uint burnRounds = 0, bool readBack = true)
    {
        auto instance = cast(Instance*) instances[s].range.cpu;
        foreach (uint i; 0 .. quads)
            instance[i] = Instance(quadColour(i, frame),
                [-0.9f + i % cols * (1.8f / cols), -0.9f + i / cols * (1.8f / rows)]);
        *cast(InstancedRoot*) roots[s].range.cpu = InstancedRoot(vertices.range.gpu, instances[s].range.gpu,
            [1.6f / cols, 1.6f / rows]);
        *cast(BurnRoot*) burnRoots[s].range.cpu = BurnRoot(burnOutput.range.gpu, null, burnRounds);
        const bytes = ulong(extent.x) * extent.y * 4;
        if (readBack && readback[s].range.size < bytes)
        {
            if (readback[s].owner) destroyGpuHeap(readback[s]);
            readback[s] = createGpuHeap(device, bytes, MemoryType.readback);
        }
        resetCommandPool(pools[s]);
        auto commands = beginCommands(pools[s]);
        if (burnRounds)
        {
            bindPso(commands, burn);
            dispatch(commands, burnRoots[s].range.gpu, Uint32x3(burnGroups, 1, 1));
            barrier(commands, Stage.compute, Access.shaderWrite, Stage.allCommands, Access.shaderRead);
        }
        if (view)
        {
            const g = groundColour(frame);
            const color = ColorAttachment(renderView: view, load: LoadOp.clear, clear: ClearColor(g[0], g[1], g[2], g[3]));
            beginRenderPass(commands, RenderingDesc(colors: (&color)[0 .. 1]));
            bindPso(commands, pso);
            draw(commands, roots[s].range.gpu, 6, quads);
            endRenderPass(commands);
            if (readBack)
            {
                barrier(commands, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
                copyTextureToMemory(commands, texture, GpuRange(readback[s].range.gpu, bytes));
                barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
            }
        }
        endCommands(commands);
        return commands;
    }

    /// Wrong pixels among slot `s`'s quad centres and a ground pixel.
    uint wrongPixels(uint s, Uint32x2 extent, ulong frame)
    {
        const px = cast(const(ubyte)*) readback[s].range.cpu;
        uint wrong;
        void expect(uint x, uint y, float[4] want)
        {
            foreach (c; 0 .. 3)
                if (abs(int(px[(size_t(y) * extent.x + x) * 4 + 2 - c]) - cast(int) round(want[c] * 255)) > 1)
                {
                    ++wrong;
                    return;
                }
        }
        foreach (uint i; 0 .. quads)
            expect(cast(uint)((-0.9f + i % cols * (1.8f / cols) + 0.8f / cols + 1) / 2 * extent.x),
                cast(uint)((-0.9f + i / cols * (1.8f / rows) + 0.8f / rows + 1) / 2 * extent.y), quadColour(i, frame));
        expect(extent.x / 100, extent.y / 100, groundColour(frame));
        return wrong;
    }

    /// The rounds that keep the GPU busy for about `ms`.
    uint calibrate(double ms)
    {
        double time(uint rounds)
        {
            auto commands = record(0, null, null, Uint32x2(0, 0), 0, rounds);
            const t0 = nowMs();
            auto point = next();
            submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: point));
            waitTimeline(point);
            return nowMs() - t0;
        }
        time(200_000); // warms the clocks
        uint rounds = 200_000;
        foreach (_; 0 .. 3)
            rounds = cast(uint)(rounds * ms / time(rounds));
        return rounds;
    }
}

/// A drawable as P1's handles, with the storage they point to.
struct Target
{
    RenderViewState view;
    TextureState texture;
    Uint32x2 extent;

    this(Device* device, MTLTexture native)
    {
        extent = Uint32x2(cast(uint) native.width, cast(uint) native.height);
        view = RenderViewState(native, 0, 0);
        texture = TextureState(st(device), native, TextureDesc(extent: Uint32x3(extent.x, extent.y, 1),
            format: Format.bgra8Unorm, usage: TextureUsage.colorAttachment | TextureUsage.transferSource));
    }

    RenderView* renderView() return => cast(RenderView*) &view;
    Texture* handle() return => cast(Texture*) &texture;
}
