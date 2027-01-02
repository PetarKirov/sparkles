/**
`p6`: presentation, device loss and join-on-cancel on P1's RHI.

---
p6 present [--backend auto|wayland|x11] [--frames N] [--format unorm|srgb]
    [--mode fifo|mailbox|immediate] [--resize-every N] [--driver-resize]
    [--zero-at N] [--lose-at N] [--lose-in submit|present] [--pace none|wait] [--acquire-timeout-ms N]
    [--shot FILE.png] [--hold-ms N] [--hold-redraw] [--borrow-frame]
p6 loss                         headless: loss as a value, held releases, rebuild cost
p6 cancel [--trials N] [--ms N] [--out FILE.tsv]
p6 xwd2png IN.xwd OUT.png [W H] Xvfb's -fbdir screen to PNG
p6 compare FRAME.png SCREEN.png find the frame on the screen, compare pixels
---

`present` opens a window through `sparkles:wsi` (Wayland, else X11), draws
P1's instanced quads into the swapchain through `nga.present`, and reads every
frame back from the swapchain image itself to check it.
*/
module app;

import core.stdc.stdlib : getenv;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, nsecs, seconds, usecs;
import std.algorithm : max, min, sort;
import std.conv : to;
import std.file : read, write;
import std.format : format;
import std.math : abs, pow, round;
import std.random : uniform, Random, unpredictableSeed;
import std.stdio : _IONBF, File, stderr, stdout, writefln, writeln;

import sparkles.event_horizon : DefaultLoop, LoopConfig;
import sparkles.image.png : decodePngAlloc, encodePng;
import sparkles.wsi;

import nga;
import nga.present;
import nga.retire;
import sparkles.vulkan.vulkan_c : VK_PRESENT_MODE_FIFO_KHR, VK_PRESENT_MODE_IMMEDIATE_KHR,
    VK_PRESENT_MODE_MAILBOX_KHR;

int main(string[] args)
{
    if (args.length < 2)
    {
        stderr.writeln("usage: p6 present|loss|cancel|xwd2png …");
        return 2;
    }
    setErrorCallback(&printError);
    stdout.setvbuf(0, _IONBF);
    switch (args[1])
    {
        case "present": return runPresent(args[2 .. $]);
        case "loss": return runLoss(args[2 .. $]);
        case "cancel": return runCancel(args[2 .. $]);
        case "xwd2png": return xwdToPng(args[2 .. $]);
        case "compare": return comparePngs(args[2 .. $]);
        default:
            stderr.writeln("unknown command ", args[1]);
            return 2;
    }
}

void printError(const(char)* message, bool fatal) nothrow @nogc
{
    import core.stdc.stdio : fprintf, stderr;
    fprintf(stderr, "nga: %s%s\n", message, fatal ? " (fatal)".ptr : "".ptr);
}

// ---------------------------------------------------------------------------
// The scene: P1's instanced quads, with a ring of per-frame resources.

struct Instance
{
    float[4] color;
    float[2] offset;
    float[2] padding;
}

struct InstancedRoot
{
    const(void)* vertices;
    const(void)* instances;
    float[2] scale;
    uint[2] padding;
}

static assert(Instance.sizeof == 32 && InstancedRoot.sizeof == 32);

enum uint cols = 8, rows = 6, quads = cols * rows, slots = 3;

/// The colour of quad `i` in frame `frame`, linear: steps of 1/255.
float[4] quadColour(uint i, ulong frame)
{
    const uint r = (i * 37 + cast(uint) frame * 5) % 256;
    const uint g = (i * 91) % 256;
    const uint b = (i * 53 + 128) % 256;
    return [r / 255.0f, g / 255.0f, b / 255.0f, 1.0f];
}

/// The clear colour of frame `frame`.
float[4] groundColour(ulong frame) => [0.1f, 0.1f, ((frame * 3) % 256) / 255.0f, 1.0f];

/// Everything an application holds on a device, made again after a loss.
struct Scene
{
    Device* device;
    PSO* pso;
    Format format = Format.undefined;
    GpuHeap vertices;
    GpuHeap[slots] instances, roots, readback;
    CommandPool*[slots] pools;
    TimelinePoint[slots] slotDone;
    bool[slots] slotRead; // the slot's frame was read back
    ulong[slots] slotFrame;
    Uint32x2[slots] slotExtent;
    Format[slots] slotFormat;
    TimelineSemaphore* timeline;
    ulong value;

    void create(Device* d)
    {
        device = d;
        vertices = createGpuHeap(device, 6 * 2 * float.sizeof);
        const float[12] corners = [0, 0, 1, 0, 0, 1, 0, 1, 1, 0, 1, 1];
        (cast(float*) vertices.range.cpu)[0 .. 12] = corners[];
        foreach (s; 0 .. slots)
        {
            instances[s] = createGpuHeap(device, quads * Instance.sizeof);
            roots[s] = createGpuHeap(device, InstancedRoot.sizeof);
            pools[s] = createCommandPool(device);
        }
        timeline = createTimelineSemaphore(device);
        value = 0;
    }

    /// The PSO follows the swapchain's format, known at the first acquire.
    void ensurePso(Format f)
    {
        if (pso && f == format) return;
        if (pso)
        {
            waitIdle(device);
            destroyPso(pso);
        }
        format = f;
        static immutable vertCode = cast(immutable(ubyte)[]) import("bench_instanced.vert.spv");
        static immutable fragCode = cast(immutable(ubyte)[]) import("bench_instanced.frag.spv");
        ColorTargetDesc[1] targets = [ColorTargetDesc(format: f)];
        pso = createGraphicsPso(device, GraphicsPSODesc(vertex: ShaderStage(aligned(vertCode), "vertexMain"),
            fragment: ShaderStage(aligned(fragCode), "fragmentMain"), colorTargets: targets[]));
        assert(pso, "createGraphicsPso");
    }

    /// Makes sure slot `s`'s readback heap holds `w` × `h` pixels.
    void ensureReadback(uint s, uint w, uint h)
    {
        const bytes = ulong(w) * h * 4;
        if (readback[s].range.size >= bytes) return;
        if (readback[s].owner) destroyGpuHeap(readback[s]);
        readback[s] = createGpuHeap(device, bytes, MemoryType.readback);
    }

    void destroy()
    {
        if (!device) return;
        waitIdle(device); // a lost device answers at once
        foreach (s; 0 .. slots)
        {
            destroyCommandPool(pools[s]);
            destroyGpuHeap(instances[s]);
            destroyGpuHeap(roots[s]);
            if (readback[s].owner) destroyGpuHeap(readback[s]);
        }
        destroyGpuHeap(vertices);
        if (pso) destroyPso(pso);
        destroyTimelineSemaphore(timeline);
        this = Scene.init;
    }
}

const(ubyte)[] aligned(const(ubyte)[] code) => cast(const(ubyte)[]) (cast(const(uint)[]) code.dup).dup;

/// Records frame `frame` into `commands`, onto `view` (`extent`), from slot `s`.
void recordFrame(ref Scene scene, CommandBuffer* commands, RenderView* view, uint s, ulong frame)
{
    auto inst = cast(Instance*) scene.instances[s].range.cpu;
    const sx = 1.6f / cols, sy = 1.6f / rows;
    foreach (uint i; 0 .. quads)
    {
        const cx = i % cols, cy = i / cols;
        inst[i] = Instance(quadColour(i, frame), [-0.9f + cx * (1.8f / cols), -0.9f + cy * (1.8f / rows)]);
    }
    *cast(InstancedRoot*) scene.roots[s].range.cpu = InstancedRoot(scene.vertices.range.gpu,
        scene.instances[s].range.gpu, [sx, sy]);
    const g = groundColour(frame);
    const color = ColorAttachment(renderView: view, load: LoadOp.clear, clear: ClearColor(g[0], g[1], g[2], g[3]));
    beginRenderPass(commands, RenderingDesc(colors: (&color)[0 .. 1]));
    bindPso(commands, scene.pso);
    draw(commands, scene.roots[s].range.gpu, 6, quads);
    endRenderPass(commands);
}

/// The byte a pixel of `format` stores for linear channel value `c`.
ubyte stored(float c, Format format)
{
    const srgb = format == Format.bgra8Srgb || format == Format.rgba8Srgb;
    const e = srgb ? (c <= 0.0031308f ? 12.92f * c : 1.055f * pow(c, 1 / 2.4f) - 0.055f) : c;
    return cast(ubyte) round(e * 255);
}

/// Checks a frame read back from the swapchain: every quad's centre and a
/// ground pixel. Returns the count of wrong pixels.
uint checkFrame(const(ubyte)[] px, uint w, uint h, Format format, ulong frame)
{
    const bgra = format == Format.bgra8Unorm || format == Format.bgra8Srgb;
    uint wrong;
    bool near(size_t at, float[4] want)
    {
        foreach (c; 0 .. 3)
        {
            const got = px[at + (bgra ? 2 - c : c)];
            if (abs(int(got) - int(stored(want[c], format))) > 1)
                return false;
        }
        return true;
    }
    foreach (uint i; 0 .. quads)
    {
        const cx = i % cols, cy = i / cols;
        // Clip space to pixels (y down in Vulkan).
        const fx = (-0.9f + cx * (1.8f / cols) + 0.8f / cols + 1) / 2 * w;
        const fy = (-0.9f + cy * (1.8f / rows) + 0.8f / rows + 1) / 2 * h;
        const at = (cast(size_t) fy * w + cast(size_t) fx) * 4;
        if (!near(at, quadColour(i, frame))) ++wrong;
    }
    if (!near((size_t(h / 100) * w + w / 100) * 4, groundColour(frame))) ++wrong;
    return wrong;
}

/// RGBA bytes of a BGRA or RGBA frame, for a PNG.
ubyte[] toRgba(const(ubyte)[] px, Format format)
{
    auto o = px.dup;
    if (format == Format.bgra8Unorm || format == Format.bgra8Srgb)
        for (size_t i = 0; i < o.length; i += 4)
        {
            const b = o[i];
            o[i] = o[i + 2];
            o[i + 2] = b;
        }
    return o;
}

// ---------------------------------------------------------------------------
// present

struct PresentOptions
{
    uint frames = 240;
    string format = "unorm";
    uint resizeEvery = 0;
    uint zeroAt = 0;
    uint loseAt = 0;
    /// `submit`: frame `loseAt`'s submission is lost. `present`: the device
    /// is lost between that frame's acquire and its present, and the
    /// presenter's calls are checked.
    string loseIn = "submit";
    string pace = "none";
    string shot;
    uint holdMs = 0;
    string backend = "auto";
    string mode = "fifo";
    bool followWindow = true;
    uint acquireTimeoutMs = 0;
    bool borrowFrame; /// hold the Wayland borrow from acquire to present (an experiment)
    bool holdRedraw;  /// present the last frame again while holding
}

int runPresent(string[] args)
{
    PresentOptions o;
    for (size_t i = 0; i < args.length; ++i)
    {
        string next() => args[++i];
        switch (args[i])
        {
            case "--frames": o.frames = next.to!uint; break;
            case "--format": o.format = next; break;
            case "--resize-every": o.resizeEvery = next.to!uint; break;
            case "--zero-at": o.zeroAt = next.to!uint; break;
            case "--lose-at": o.loseAt = next.to!uint; break;
            case "--lose-in": o.loseIn = next; break;
            case "--pace": o.pace = next; break;
            case "--shot": o.shot = next; break;
            case "--hold-ms": o.holdMs = next.to!uint; break;
            case "--backend": o.backend = next; break;
            case "--mode": o.mode = next; break;
            case "--acquire-timeout-ms": o.acquireTimeoutMs = next.to!uint; break;
            case "--borrow-frame": o.borrowFrame = true; break;
            case "--hold-redraw": o.holdRedraw = true; break;
            case "--driver-resize": o.followWindow = false; break;
            default: stderr.writeln("unknown option ", args[i]); return 2;
        }
    }
    DefaultLoop loop;
    if (DefaultLoop.create(loop, LoopConfig()).hasError)
        return fail("Event Horizon");
    const preference = o.backend == "wayland" ? BackendPreference.wayland
        : o.backend == "x11" ? BackendPreference.x11 : BackendPreference.automatic;
    int status = 1;
    auto opened = openNative!((ref wsi) { status = presentOn(wsi, loop, o); })(loop, preference);
    if (opened.hasError)
    {
        writeln("SKIP: no window system: ", opened.error.diagnostic[]);
        return 0;
    }
    return status;
}

int fail(string what)
{
    stderr.writeln("FAIL: ", what);
    return 1;
}

int presentOn(Backend)(ref Backend wsi, ref DefaultLoop loop, in PresentOptions o)
{
    enum wayland = is(typeof(wsi.beginNativeIo()));
    // `--borrow-frame`: hold the borrow for the whole loop, lending the
    // display back only to pump it; the presenter then borrows nothing.
    static if (wayland)
        auto io = o.borrowFrame ? null : &wsi;
    else
        auto io = null;
    bool held;
    NativeConnection borrow; // while `held`
    writefln("backend: %s", Backend.stringof);

    WindowConfig config;
    config.title.assign("p6 present");
    config.logicalSize = LogicalSize(640, 400);
    auto created = wsi.createWindow(config);
    if (created.hasError) return fail("createWindow");
    const window = created.value;

    SurfaceMetrics metrics;
    bool ready, closed;
    uint frameEvents; // the compositor's frame callbacks (Wayland)
    void pump(Duration timeout)
    {
        static if (wayland)
            if (held) wsi.endNativeIo(borrow);
        tickNative(wsi, loop, timeout);
        static if (wayland)
            if (held) borrow = wsi.beginNativeIo().value;
        wsi.drain((WindowEvent event) {
            if (event.window != window) return;
            event.payload.match!(
                (in ReadyEvent v) { metrics = v.metrics; ready = true; },
                (in SurfaceMetricsChangedEvent v) { metrics = v.metrics; },
                (in CloseRequestedEvent _) { closed = true; },
                (in FrameReadyEvent _) { ++frameEvents; },
                (_) {});
        });
    }
    const deadline = MonoTime.currTime + 5.seconds;
    while (!ready && MonoTime.currTime < deadline)
        pump(100.msecs);
    if (!ready) return fail("no ReadyEvent");
    auto handles = wsi.nativeHandles(window);
    if (handles.hasError) return fail("nativeHandles");

    const wantFormat = o.format == "srgb" ? Format.bgra8Srgb : Format.undefined;
    Device* device;
    Presenter presenter;
    Scene scene;
    double createMs;

    // Device, presenter and scene: the whole application state on a device.
    bool bringUp()
    {
        const t0 = MonoTime.currTime;
        static if (wayland) auto lent = wsi.beginNativeIo().value;
        const init = createDevice(DeviceDesc(presentation: true));
        static if (wayland) wsi.endNativeIo(lent);
        if (init.error != GpuError.none) return false;
        device = cast(Device*) init.device;
        if (Presenter.create(presenter, device, handles.value, PresenterDesc(format: wantFormat,
            presentMode: o.mode == "mailbox" ? VK_PRESENT_MODE_MAILBOX_KHR
                : o.mode == "immediate" ? VK_PRESENT_MODE_IMMEDIATE_KHR : VK_PRESENT_MODE_FIFO_KHR,
            followWindowSize: o.followWindow), io) != GpuError.none)
            return false;
        scene.create(device);
        createMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
        return true;
    }
    if (!bringUp()) return fail("device or presenter");
    writefln("device: %s (generation %s), present wait: %s", fromStringz(getDeviceCaps(device).deviceName),
        deviceGeneration(device), presenter.canWaitPresented);

    uint verified, mismatched, losses, paused, recovered, acquireTimeouts;
    bool stalled;
    double[] intervals, latencies, recoveryMs;
    MonoTime lastPresent;
    ulong lastId;
    ubyte[] lastPixels;
    uint lastW, lastH;
    Format lastFormat;
    bool maximized;
    ulong frame;
    MonoTime lostAt;
    bool recovering;

    // Reads slot `s`'s frame back once its point is reached, and checks it.
    void settle(uint s)
    {
        if (!scene.slotDone[s].semaphore) return;
        const e = waitTimeline(scene.slotDone[s]);
        scene.slotDone[s] = TimelinePoint.init;
        if (e != GpuError.none || !scene.slotRead[s]) return;
        const w = scene.slotExtent[s].x, h = scene.slotExtent[s].y;
        auto px = (cast(const(ubyte)*) scene.readback[s].range.cpu)[0 .. size_t(w) * h * 4];
        const wrong = checkFrame(px, w, h, scene.slotFormat[s], scene.slotFrame[s]);
        ++verified;
        if (wrong)
        {
            ++mismatched;
            stderr.writefln("frame %s: %s wrong pixels", scene.slotFrame[s], wrong);
        }
        lastPixels = px.dup;
        lastW = w;
        lastH = h;
        lastFormat = scene.slotFormat[s];
    }

    void recover()
    {
        ++losses;
        const t0 = MonoTime.currTime;
        presenter.destroy(io);
        scene.destroy();
        const oldGeneration = deviceGeneration(device);
        destroyDevice(device);
        device = null;
        if (!bringUp())
        {
            stderr.writeln("FAIL: no device after the loss");
            return;
        }
        assert(deviceGeneration(device) == oldGeneration + 1);
        lostAt = t0;
        recovering = true;
        writefln("device lost at frame %s: rebuilt device, presenter and scene in %.1f ms (generation %s)",
            frame, (MonoTime.currTime - t0).total!"usecs" / 1000.0, deviceGeneration(device));
    }

    static if (wayland)
        if (o.borrowFrame)
        {
            borrow = wsi.beginNativeIo().value;
            held = true;
        }
    PhysicalSize[2] sizes = [PhysicalSize(640, 400), PhysicalSize(800, 520)];
    // `--hold-ms`: after the run, the last frame is drawn and presented again
    // every 16 ms, so whatever the compositor shows for a screenshot is it.
    MonoTime holdUntil;
    for (frame = 0; !closed; ++frame)
    {
        const holding = frame >= o.frames;
        if (holding && (!o.holdMs || stalled))
            break;
        const ulong content = holding ? o.frames - 1 : frame;
        if (frame == o.frames && holdUntil == MonoTime.init)
        {
            writeln("HOLDING");
            stdout.flush();
            holdUntil = MonoTime.currTime + o.holdMs.msecs;
        }
        if (holding)
        {
            if (MonoTime.currTime >= holdUntil)
                break;
            Thread.sleep(16.msecs);
            lastPresent = MonoTime.init;
            if (!o.holdRedraw)
            {
                // Lavapipe's X11 path writes each present into the X
                // framebuffer; a screenshot copied meanwhile tears. Hold
                // still there; on Weston, mailbox needs the redraws.
                pump(Duration.zero);
                --frame;
                continue;
            }
        }
        pump(Duration.zero);
        if (!holding && o.resizeEvery && frame && frame % o.resizeEvery == 0)
        {
            static if (is(typeof(wsi.setLogicalSize(window, LogicalSize.init))))
            {
                const sz = sizes[(frame / o.resizeEvery) % 2];
                wsi.setLogicalSize(window, LogicalSize(sz.width, sz.height));
            }
            else static if (is(typeof(wsi.setMaximized(window, true))))
            {
                maximized = !maximized;
                wsi.setMaximized(window, maximized);
            }
            pump(20.msecs);
        }
        PhysicalSize size = metrics.physicalSize;
        if (!holding && o.zeroAt && frame >= o.zeroAt && frame < o.zeroAt + 5)
            size = PhysicalSize(0, 0); // as a minimised window reports itself
        if (!holding && o.loseAt && frame == o.loseAt && o.loseIn == "submit")
            injectDeviceLoss(device); // the next submission

        const uint s = cast(uint)(frame % slots);
        settle(s);
        resetCommandPool(scene.pools[s]);
        auto commands = beginCommands(scene.pools[s]);
        // A bounded acquire: on Wayland the display must keep being read
        // while it waits (`--acquire-timeout-ms 0` blocks instead).
        auto acquired = presenter.acquire(commands, size, io,
            o.acquireTimeoutMs ? o.acquireTimeoutMs * 1_000_000UL : ulong.max);
        const stallAt = MonoTime.currTime + 2.seconds;
        while (acquired.status == PresentStatus.timeout && MonoTime.currTime < stallAt)
        {
            ++acquireTimeouts;
            pump(1.msecs);
            acquired = presenter.acquire(commands, size, io, o.acquireTimeoutMs * 1_000_000UL);
        }
        if (acquired.status == PresentStatus.timeout)
        {
            writefln("STALLED: no image for 2 s after %s presents", presenter.stats.presented);
            endCommands(commands);
            stalled = true;
            break;
        }
        if (acquired.status == PresentStatus.paused)
        {
            endCommands(commands); // never submitted; the pool is reset next time
            ++paused;
            lastPresent = MonoTime.init; // a pause is not a frame interval
            Thread.sleep(16.msecs);
            continue;
        }
        if (acquired.status == PresentStatus.deviceLost)
        {
            endCommands(commands);
            recover();
            continue;
        }
        if (acquired.status != PresentStatus.ok)
        {
            stderr.writefln("acquire: %s", acquired.status);
            return 1;
        }
        auto f = cast(PresentFrame) acquired.frame;
        scene.ensurePso(f.format);
        recordFrame(scene, commands, f.view, s, content);
        scene.ensureReadback(s, f.extent.x, f.extent.y);
        barrier(commands, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
        copyTextureToMemory(commands, f.texture, gpuRange(scene.readback[s]));
        barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        endCommands(commands);
        ++scene.value;
        auto done = TimelinePoint(scene.timeline, scene.value);
        ulong id;
        if (!holding && o.loseAt && frame == o.loseAt && o.loseIn == "present")
        {
            // Lost after the acquire: every presenter call reports it.
            injectDeviceLossNow(device);
            check(presenter.present(SubmitDesc(commands: (&commands)[0 .. 1], completion: done), io, id)
                == GpuError.deviceLost, "present on a device lost after its acquire reports deviceLost");
            check(presenter.acquire(commands, size, io).status == PresentStatus.deviceLost,
                "the next acquire reports deviceLost");
            if (presenter.canWaitPresented)
                check(presenter.waitPresented(lastId, 0, io) == GpuError.deviceLost, "waitPresented reports deviceLost");
            recover();
            continue;
        }
        const e = presenter.present(SubmitDesc(commands: (&commands)[0 .. 1], completion: done), io, id);
        if (e == GpuError.deviceLost)
        {
            recover();
            continue;
        }
        if (e != GpuError.none)
        {
            stderr.writefln("present: %s", e);
            return 1;
        }
        scene.slotDone[s] = done;
        scene.slotRead[s] = true;
        scene.slotFrame[s] = content;
        scene.slotExtent[s] = f.extent;
        scene.slotFormat[s] = f.format;
        const now = MonoTime.currTime;
        if (recovering)
        {
            recoveryMs ~= (now - lostAt).total!"usecs" / 1000.0;
            recovering = false;
            ++recovered;
        }
        else if (lastPresent != MonoTime.init)
            intervals ~= (now - lastPresent).total!"usecs" / 1000.0;
        lastPresent = now;
        // Pacing by present wait: at most one frame queued behind the shown one.
        if (o.pace == "wait" && id > 1 && !holding)
        {
            const before = MonoTime.currTime;
            if (presenter.waitPresented(id - 1, 100_000_000, io) == GpuError.none)
                latencies ~= (MonoTime.currTime - before).total!"usecs" / 1000.0;
        }
        lastId = id;
    }
    foreach (uint s; 0 .. slots)
        settle(s);

    static if (wayland)
        if (held)
        {
            wsi.endNativeIo(borrow);
            held = false;
        }
    if (o.shot.length && lastPixels.length)
        write(o.shot, encodePng(toRgba(lastPixels, lastFormat), lastW, lastH));

    const st = presenter.stats;
    writefln("frames %s (+%s held): presented %s, verified %s, mismatched %s, paused %s, losses %s, recovered %s",
        min(frame, o.frames), frame > o.frames ? frame - o.frames : 0, st.presented, verified, mismatched, paused, losses, recovered);
    writefln("swapchains: built %s, destroyed %s; acquire out-of-date %s, suboptimal %s; present out-of-date %s, suboptimal %s; context waits %s",
        st.rebuilds, st.swapchainsDestroyed, st.acquireOutOfDate, st.acquireSuboptimal, st.presentOutOfDate,
        st.presentSuboptimal, st.contextWaits);
    writefln("format %s, last extent %sx%s, device create %.1f ms, acquire timeouts %s", lastFormat, lastW, lastH,
        createMs, acquireTimeouts);
    writefln("frame callbacks from the compositor: %s", frameEvents);
    writefln("surface currentExtent at the last rebuild: %s", st.surfaceWidth == uint.max
        ? "0xFFFFFFFF (no size of its own: the window decides)" : format("%sx%s", st.surfaceWidth, st.surfaceHeight));
    report("frame interval ms", intervals);
    if (latencies.length) report("waitPresented(id-1) ms", latencies);
    if (recoveryMs.length) report("loss to next presented frame ms", recoveryMs);

    presenter.destroy(io);
    scene.destroy();
    destroyDevice(device);
    return mismatched == 0 && verified > 0 && !stalled ? 0 : 1;
}

void report(string what, double[] values)
{
    if (!values.length) return;
    auto v = values.dup;
    v.sort();
    writefln("%s: n %s, median %.3f, p5 %.3f, p95 %.3f, max %.3f", what, v.length, v[$ / 2],
        v[min($ - 1, $ * 5 / 100)], v[min($ - 1, $ * 95 / 100)], v[$ - 1]);
}

string fromStringz(const(char)* p)
{
    size_t n;
    while (p[n]) ++n;
    return p[0 .. n].idup;
}

// ---------------------------------------------------------------------------
// loss: headless

int runLoss(string[] args)
{
    // 0. The retire queue on its own, with timelines that fail on demand,
    //    and the presenter's room for retired swapchain images.
    retireQueueChecks();
    retiredImagesChecks();

    // 1. Loss as a value: inject, then every call that can report it does,
    //    without the driver, and the device stays lost.
    auto t0 = MonoTime.currTime;
    auto init = createDevice();
    if (init.error != GpuError.none) { writeln("SKIP: no device"); return 0; }
    const createMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    Device* device = cast(Device*) init.device;
    const g1 = deviceGeneration(device);
    auto timeline = createTimelineSemaphore(device);
    auto pool = createCommandPool(device);
    GpuHeap memory = createGpuHeap(device, 1 << 20);

    // A first submission that works, and a release retired behind it.
    RetireQueue!() retire;
    static int freed;
    static void release(void* p) nothrow @nogc { ++freed; }
    auto c1 = beginCommands(pool);
    endCommands(c1);
    check(submit(device, SubmitDesc(commands: (&c1)[0 .. 1], completion: TimelinePoint(timeline, 1))) == GpuError.none,
        "the first submit works");
    retire.retire(TimelinePoint(timeline, 1), &release, null);
    check(retire.join(TimelinePoint(timeline, 1)) == GpuError.none && freed == 1, "join runs the release");
    ulong reached;
    check(queryTimeline(timeline, reached) == GpuError.none && reached == 1, "a query returns the value reached");
    check(waitTimeline(TimelinePoint(timeline, 2), 1_000_000) == GpuError.timeout,
        "a bounded wait for a point nothing will signal returns timeout");

    // The next submission is lost.
    injectDeviceLoss(device);
    auto c2 = beginCommands(pool);
    endCommands(c2);
    retire.retire(TimelinePoint(timeline, 2), &release, null);
    check(submit(device, SubmitDesc(commands: (&c2)[0 .. 1], completion: TimelinePoint(timeline, 2))) == GpuError.deviceLost,
        "the injected submit reports deviceLost");
    check(deviceLost(device), "the device stays lost");
    check(waitTimeline(TimelinePoint(timeline, 2)) == GpuError.deviceLost, "a wait reports it, at once");
    ulong v;
    check(queryTimeline(timeline, v) == GpuError.deviceLost, "a query reports it");
    check(waitIdle(device) == GpuError.deviceLost, "waitIdle reports it");
    auto c3 = beginCommands(pool);
    endCommands(c3);
    check(submit(device, SubmitDesc(commands: (&c3)[0 .. 1], completion: TimelinePoint(timeline, 3))) == GpuError.deviceLost,
        "a later submit reports it without the driver");
    check(retire.join(TimelinePoint(timeline, 2)) == GpuError.deviceLost && freed == 1,
        "join on a lost device holds the release");
    check(retire.collect() == GpuError.deviceLost && retire.pending == 1, "collect holds it too");

    // A failed physical wait is not a drain, even on a lost device: it is
    // reported as itself, and the held release stays held.
    injectWaitIdleFailures(device);
    check(waitIdle(device) == GpuError.outOfMemory && retire.pending == 1,
        "a waitIdle whose wait fails on the lost device reports outOfMemory, not deviceLost");

    // 2. The join of last resort: waitIdle drains the lost device, then the
    //    held releases run. Rebuild: destroy everything, then make it again.
    check(waitIdle(device) == GpuError.deviceLost, "the next waitIdle drains it and reports deviceLost");
    retire.releaseAfterDrain();
    check(freed == 2, "the held release runs once the lost device is drained");
    t0 = MonoTime.currTime;
    destroyGpuHeap(memory);
    destroyCommandPool(pool);
    destroyTimelineSemaphore(timeline);
    destroyDevice(device);
    const destroyMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;

    t0 = MonoTime.currTime;
    init = createDevice();
    check(init.error == GpuError.none, "a new device");
    device = cast(Device*) init.device;
    const recreateMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    check(deviceGeneration(device) == g1 + 1, "the generation moves on");
    check(!deviceLost(device), "the new device is not lost");

    // What an application rebuilds: P2's painter state, timed piece by piece.
    t0 = MonoTime.currTime;
    auto textureHeap = createTextureHeap(device, 512UL << 20);
    auto textureSlots = createTextureDescriptorHeap(device, 4096);
    auto samplers = createSamplerDescriptorHeap(device, 2);
    GpuHeap[4] heaps = [createGpuHeap(device, 128UL << 20), createGpuHeap(device, 32UL << 20),
        createGpuHeap(device, 4UL << 20), createGpuHeap(device, 1UL << 20, MemoryType.readback)];
    const heapsMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    t0 = MonoTime.currTime;
    static immutable vertCode = cast(immutable(ubyte)[]) import("bench_instanced.vert.spv");
    static immutable fragCode = cast(immutable(ubyte)[]) import("bench_instanced.frag.spv");
    PSO*[4] psos;
    foreach (i, f; [Format.rgba8Unorm, Format.bgra8Unorm, Format.rgba8Srgb, Format.bgra8Srgb])
    {
        ColorTargetDesc[1] targets = [ColorTargetDesc(format: f)];
        psos[i] = createGraphicsPso(device, GraphicsPSODesc(vertex: ShaderStage(aligned(vertCode), "vertexMain"),
            fragment: ShaderStage(aligned(fragCode), "fragmentMain"), colorTargets: targets[]));
    }
    const psoMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    foreach (p; psos) destroyPso(p);
    foreach (h; heaps) destroyGpuHeap(h);
    destroySamplerDescriptorHeap(samplers);
    destroyTextureDescriptorHeap(textureSlots);
    destroyTextureHeap(textureHeap);

    // 3. A real device is also drained by destroyDevice: an injected loss
    //    with work still running (a long dispatch) frees nothing under it.
    auto burned = burnUnderLoss(device);
    destroyDevice(device);

    writefln("device: first create %.1f ms; destroy (lost) %.1f ms; create again %.1f ms", createMs, destroyMs, recreateMs);
    writefln("rebuild P2's painter state: heaps and descriptor heaps %.2f ms, 4 PSOs %.2f ms", heapsMs, psoMs);
    writefln("injected loss with a %.1f ms job still running: waitIdle waited %.1f ms for it", burned[0], burned[1]);
    writefln("loss: %s checks passed", checks);
    return 0;
}

// Stand-in timelines for `retireQueueChecks`: only their addresses are used.
__gshared ubyte[3] fakeTimelines;
TimelineSemaphore* fake(size_t i) => cast(TimelineSemaphore*) &fakeTimelines[i];
__gshared ulong[3] fakeValues;    // what each reports as completed
__gshared GpuError[3] fakeErrors; // what each query returns
__gshared int[8] ran;             // the payloads of the releases run, in order
__gshared size_t runCount;

__gshared ulong[][3] fakeScripts; // when set, the answers of the next queries, in turn

GpuError fakeQuery(const(TimelineSemaphore)* s, out ulong value) nothrow @nogc
{
    const i = cast(const(ubyte)*) s - &fakeTimelines[0];
    if (fakeScripts[i].length)
    {
        fakeValues[i] = fakeScripts[i][0];
        fakeScripts[i] = fakeScripts[i][1 .. $];
    }
    value = fakeValues[i];
    return fakeErrors[i];
}

GpuError fakeWait(TimelinePoint, ulong) nothrow @nogc => GpuError.none;

void record(void* payload) nothrow @nogc
{
    ran[runCount++] = cast(int) cast(size_t) payload;
}

/**
`RetireQueue` with fake timelines: a failed query on one timeline must not
let a release already run on another run again, and the order releases run
in is the one `RetireQueue` documents (per timeline, the order of points;
across timelines, the order retired).
*/
void retireQueueChecks()
{
    RetireQueue!(8, fakeQuery, fakeWait) q;
    void* tag(int n) => cast(void*) cast(size_t) n;

    // Two timelines: the first is past its point, querying the second fails.
    fakeValues = [5, 0, 0];
    fakeErrors = [GpuError.none, GpuError.driverError, GpuError.none];
    runCount = 0;
    q.retire(TimelinePoint(fake(0), 1), &record, tag(1));
    q.retire(TimelinePoint(fake(1), 1), &record, tag(2));
    check(q.collect() == GpuError.driverError && runCount == 1 && ran[0] == 1 && q.pending == 1,
        "retire queue: a driverError on the second timeline returns after running the first's release, which leaves the queue");
    check(q.collect() == GpuError.driverError && runCount == 1 && q.pending == 1,
        "retire queue: collecting again does not run that release twice");
    fakeErrors[1] = GpuError.none;
    fakeValues[1] = 1;
    check(q.collect() == GpuError.none && runCount == 2 && ran[1] == 2 && q.pending == 0,
        "retire queue: once the query works, the second release runs, once");

    // The same with deviceLost: the rest is held, and the drain runs only it.
    fakeValues = [5, 0, 0];
    fakeErrors = [GpuError.none, GpuError.deviceLost, GpuError.none];
    runCount = 0;
    q.retire(TimelinePoint(fake(0), 2), &record, tag(1));
    q.retire(TimelinePoint(fake(1), 2), &record, tag(2));
    check(q.collect() == GpuError.deviceLost && runCount == 1 && q.pending == 1,
        "retire queue: deviceLost on the second timeline keeps only its release");
    q.releaseAfterDrain();
    check(runCount == 2 && ran[1] == 2 && q.pending == 0, "retire queue: the drain runs the held release, once");

    // Order: one timeline runs in the order of its points; two timelines
    // that both passed their points run in the order retired.
    fakeValues = [0, 0, 0];
    fakeErrors = [GpuError.none, GpuError.none, GpuError.none];
    runCount = 0;
    q.retire(TimelinePoint(fake(2), 1), &record, tag(1));
    q.retire(TimelinePoint(fake(0), 7), &record, tag(2));
    q.retire(TimelinePoint(fake(2), 2), &record, tag(3));
    q.retire(TimelinePoint(fake(2), 3), &record, tag(4));
    fakeValues[2] = 2;
    check(q.collect() == GpuError.none && runCount == 2 && ran[0] == 1 && ran[1] == 3 && q.pending == 2,
        "retire queue: one timeline's releases run in the order of their points, up to the one reached");
    fakeValues = [7, 0, 3];
    check(q.collect() == GpuError.none && runCount == 4 && ran[2] == 2 && ran[3] == 4 && q.pending == 0,
        "retire queue: releases of two timelines due in one collection run in the order retired");

    // Interleaved: A (X, 1), B (Y, 1), C (X, 2), with X passing 2 between
    // two of its queries. X is asked once per collection, so C cannot run
    // while A, on the same timeline at a lower point, stays.
    fakeValues = [0, 1, 0];
    fakeScripts[0] = [0, 2];
    runCount = 0;
    q.retire(TimelinePoint(fake(0), 1), &record, tag(1));
    q.retire(TimelinePoint(fake(1), 1), &record, tag(2));
    q.retire(TimelinePoint(fake(0), 2), &record, tag(3));
    check(q.collect() == GpuError.none && runCount == 1 && ran[0] == 2 && q.pending == 2,
        "retire queue: interleaved timelines, X asked once while it moves: only B runs");
    check(q.collect() == GpuError.none && runCount == 3 && ran[1] == 1 && ran[2] == 3 && q.pending == 0,
        "retire queue: interleaved timelines: then A before C, in the order of X's points");
    fakeScripts[0] = null;
}

/**
`makeRoom`, the presenter's guard before a rebuild retires the current
swapchain images into a full array: every failure is returned, and the array
is never appended to without room.
*/
void retiredImagesChecks()
{
    uint count = 8;
    bool collected;
    PresentStatus waitOk() nothrow => PresentStatus.ok;
    check(makeRoom(&waitOk, () nothrow { collected = true; return GpuError.driverError; }, count, 8)
        == PresentStatus.failed && collected && count == 8,
        "retired images: a full array whose collection fails reports failed, still full");
    collected = false;
    check(makeRoom(() nothrow => PresentStatus.deviceLost, () nothrow { collected = true; return GpuError.none; },
        count, 8) == PresentStatus.deviceLost && !collected,
        "retired images: a lost device while waiting for the presents reports deviceLost, without collecting");
    check(makeRoom(&waitOk, () nothrow => GpuError.deviceLost, count, 8) == PresentStatus.deviceLost,
        "retired images: a collection that finds the device lost reports deviceLost");
    check(makeRoom(&waitOk, () nothrow => GpuError.none, count, 8) == PresentStatus.failed && count == 8,
        "retired images: a clean collection that frees nothing reports failed");
    check(makeRoom(&waitOk, () nothrow { count = 3; return GpuError.none; }, count, 8) == PresentStatus.ok
        && count == 3, "retired images: a collection that frees room reports ok");
}

// RHQ5's attribute half, checked at compile time: present is `nothrow @nogc`;
// acquire is `nothrow` but not `@nogc`, because a rebuild makes the swapchain
// through `sparkles:vulkan-wsi`, which allocates on the GC.
static assert(__traits(compiles, (ref Presenter p, ref SubmitDesc desc) nothrow @nogc {
    ulong id;
    p.present(desc, null, id);
}), "Presenter.present must be nothrow @nogc");
static assert(__traits(compiles, (ref Presenter p, CommandBuffer* c) nothrow {
    p.acquire(c, PhysicalSize(1, 1));
}), "Presenter.acquire must be nothrow");
static assert(!__traits(compiles, (ref Presenter p, CommandBuffer* c) @nogc {
    p.acquire(c, PhysicalSize(1, 1));
}), "Presenter.acquire is @nogc now: mark RHQ5 verified in docs/specs/rhi/testing.md");

uint checks;
void check(bool ok, string what)
{
    if (!ok)
    {
        stderr.writeln("FAIL: ", what);
        import core.stdc.stdlib : exit;
        exit(1);
    }
    ++checks;
    writeln("ok: ", what);
}

// ---------------------------------------------------------------------------
// The burn job, for join-on-cancel.

struct BurnRoot
{
    const(void)* output;
    const(void)* cancel;
    uint iterations;
    uint checkEvery;
    uint[2] padding;
}

static assert(BurnRoot.sizeof == 32);

enum uint burnGroups = 256; // 16 384 threads

struct Burn
{
    Device* device;
    PSO* pso;
    GpuHeap output, flag, roots;
    TimelineSemaphore* timeline;
    ulong value;
    CommandPool*[8] pools;
    uint nextPool;
    TimelinePoint[8] poolDone;
    float timestampPeriodNs;
    GpuError lastError;

    void create(Device* d)
    {
        device = d;
        static immutable code = cast(immutable(ubyte)[]) import("burn.comp.spv");
        pso = createComputePso(device, ShaderStage(aligned(code), "computeMain"));
        assert(pso, "createComputePso");
        output = createGpuHeap(device, burnGroups * 64 * 4);
        flag = createGpuHeap(device, 256);
        roots = createGpuHeap(device, 256 * BurnRoot.sizeof);
        timeline = createTimelineSemaphore(device);
        foreach (ref p; pools) p = createCommandPool(device);
        timestampPeriodNs = getDeviceCaps(device).timestampPeriodNs;
    }

    void destroy()
    {
        waitIdle(device);
        foreach (p; pools) destroyCommandPool(p);
        destroyTimelineSemaphore(timeline);
        destroyGpuHeap(output);
        destroyGpuHeap(flag);
        destroyGpuHeap(roots);
        destroyPso(pso);
    }

    void setCancel(uint v)
    {
        import core.atomic : atomicFence, atomicStore;
        // A full fence also drains write-combining buffers (a BAR mapping).
        atomicStore(*cast(shared uint*) flag.range.cpu, v);
        atomicFence();
    }

    /// Submits one dispatch of `iterations` rounds; returns its point.
    TimelinePoint submitJob(uint iterations, uint checkEvery, ulong* stamps = null)
    {
        const p = nextPool;
        nextPool = (nextPool + 1) % pools.length;
        if (poolDone[p].semaphore) waitTimeline(poolDone[p]);
        resetCommandPool(pools[p]);
        auto rootCpu = cast(BurnRoot*) roots.range.cpu + p;
        *rootCpu = BurnRoot(output.range.gpu, flag.range.gpu, iterations, checkEvery);
        auto commands = beginCommands(pools[p]);
        if (stamps) writeTimestamp(commands, &stamps[0]);
        bindPso(commands, pso);
        dispatch(commands, roots.range.gpu + p * BurnRoot.sizeof, Uint32x3(burnGroups, 1, 1));
        if (stamps) writeTimestamp(commands, &stamps[1]);
        endCommands(commands);
        ++value;
        auto done = TimelinePoint(timeline, value);
        const e = submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: done));
        assert(e == GpuError.none || deviceLost(device));
        if (e == GpuError.none) poolDone[p] = done;
        lastError = e;
        return done;
    }

    /// GPU time of one job, ms.
    double timeJob(uint iterations, uint checkEvery = 0)
    {
        ulong[2] stamps;
        auto done = submitJob(iterations, checkEvery, stamps.ptr);
        waitTimeline(done);
        readTimestamps(pools[(nextPool + pools.length - 1) % pools.length]);
        return (stamps[1] - stamps[0]) * timestampPeriodNs / 1e6;
    }

    /// Wall time of one job, submit to wait, ms: the median of `runs`.
    double wallJob(uint iterations, uint checkEvery = 0, uint runs = 5)
    {
        double[] t;
        foreach (r; 0 .. runs)
        {
            const t0 = MonoTime.currTime;
            waitTimeline(submitJob(iterations, checkEvery));
            t ~= (MonoTime.currTime - t0).total!"usecs" / 1000.0;
        }
        t.sort();
        return t[$ / 2];
    }

    /// Iterations for a job of about `ms` of wall time, on a warm GPU (a
    /// cold one runs at a fraction of its clock: 50 ms became 23 ms warm).
    uint calibrate(double ms)
    {
        const warm = MonoTime.currTime + 1.seconds;
        while (MonoTime.currTime < warm)
            waitTimeline(submitJob(1 << 16, 0));
        uint it = 1 << 12;
        foreach (round; 0 .. 8)
        {
            const t = wallJob(it);
            const next = cast(uint) min(double(uint.max / 2), it * ms / max(t, 0.01));
            if (abs(t - ms) < ms * 0.03) break;
            it = max(next, 64);
        }
        return it;
    }
}

// An injected loss behind a long job: the job still runs on the real device,
// and `waitIdle` — the join on a lost device — waits for it.
double[2] burnUnderLoss(Device* device)
{
    Burn b;
    b.create(device);
    const it = b.calibrate(200);
    const jobMs = b.timeJob(it);
    b.submitJob(it, 0);
    injectDeviceLoss(device);
    b.submitJob(1, 0);
    check(b.lastError == GpuError.deviceLost, "a submission behind a running job is lost");
    const t0 = MonoTime.currTime;
    check(waitIdle(device) == GpuError.deviceLost, "waitIdle on the lost device reports the loss");
    const waited = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    check(waited > jobMs * 0.5, "... after draining the job still running");
    b.destroy();
    return [jobMs, waited];
}

// ---------------------------------------------------------------------------
// cancel: join latency

int runCancel(string[] args)
{
    uint trials = 30;
    double ms = 50;
    string out_;
    for (size_t i = 0; i < args.length; ++i)
    {
        switch (args[i])
        {
            case "--trials": trials = args[++i].to!uint; break;
            case "--ms": ms = args[++i].to!double; break;
            case "--out": out_ = args[++i]; break;
            default: stderr.writeln("unknown option ", args[i]); return 2;
        }
    }
    const init = createDevice();
    if (init.error != GpuError.none) { writeln("SKIP: no device"); return 0; }
    Device* device = cast(Device*) init.device;
    writefln("device: %s", fromStringz(getDeviceCaps(device).deviceName));
    Burn b;
    b.create(device);
    auto rng = Random(12345);
    File tsv;
    if (out_.length)
    {
        tsv = File(out_, "w");
        tsv.writeln("strategy\ttrial\tcancel_at_ms\tjoin_ms");
    }

    const full = b.calibrate(ms);
    const fullMs = b.wallJob(full, 0, 9);
    // The same work in 1 ms chunks: as many chunks as the job has ms.
    const chunks = cast(uint) round(fullMs);
    const chunk = full / chunks;
    const chunkReal = b.wallJob(chunk, 0, 9);
    const checkEvery = 1024;
    const checkedMs = b.wallJob(full, checkEvery, 9);
    writefln("job: %s iterations, %.2f ms (wall, median of 9); with a cancel check every %s rounds %.2f ms (%+.1f %%)",
        full, fullMs, checkEvery, checkedMs, (checkedMs / fullMs - 1) * 100);
    writefln("chunk: %s iterations, %.3f ms; %s chunks", chunk, chunkReal, chunks);

    // A join on a point already reached: one counter query.
    {
        auto done = b.submitJob(64, 0);
        waitTimeline(done);
        RetireQueue!() q;
        double[] joins;
        foreach (i; 0 .. 2000)
        {
            q.retire(done, (void* p) nothrow @nogc {}, null);
            const t0 = MonoTime.currTime;
            q.join(done);
            joins ~= (MonoTime.currTime - t0).total!"nsecs" / 1e6;
        }
        report("join, point already reached (ms)", joins);
    }

    // Each strategy: cancel at a uniform time within the job; join; time it.
    double[] mono, chunked, coop, monoWhole, chunkedWhole;
    foreach (t; 0 .. trials)
    {
        // Whole-job wall time, uncancelled, for the overhead of chunking.
        {
            auto t0 = MonoTime.currTime;
            waitTimeline(b.submitJob(full, 0));
            monoWhole ~= (MonoTime.currTime - t0).total!"usecs" / 1000.0;
            t0 = MonoTime.currTime;
            TimelinePoint last;
            foreach (c; 0 .. chunks)
                last = b.submitJob(chunk, 0);
            waitTimeline(last);
            chunkedWhole ~= (MonoTime.currTime - t0).total!"usecs" / 1000.0;
        }
        const at = uniform(fullMs * 0.05, fullMs * 0.9, rng);
        // (a) One submission: the join waits out the rest of it.
        {
            auto done = b.submitJob(full, 0);
            const start = MonoTime.currTime;
            sleepUntil(start + nsecsOf(at));
            const t0 = MonoTime.currTime;
            waitTimeline(done);
            const j = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
            mono ~= j;
            if (out_.length) tsv.writefln("monolithic\t%s\t%.3f\t%.3f", t, at, j);
        }
        // (b) Chunks, two in flight: cancelling stops submitting, and the
        //     join waits for at most what is queued.
        {
            const start = MonoTime.currTime;
            const cancelAt = start + nsecsOf(at);
            TimelinePoint[2] inflight;
            uint submitted;
            while (submitted < chunks && MonoTime.currTime < cancelAt)
            {
                auto oldest = inflight[submitted % 2];
                if (oldest.semaphore)
                {
                    // Wait for the oldest, but not past the cancel.
                    const left = cancelAt - MonoTime.currTime;
                    if (left <= Duration.zero) break;
                    if (waitTimeline(oldest, left.total!"nsecs") == GpuError.timeout) continue;
                }
                inflight[submitted % 2] = b.submitJob(chunk, 0);
                ++submitted;
            }
            sleepUntil(cancelAt);
            const t0 = MonoTime.currTime;
            foreach (p; inflight)
                if (p.semaphore) waitTimeline(p);
            const j = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
            chunked ~= j;
            if (out_.length) tsv.writefln("chunked\t%s\t%.3f\t%.3f", t, at, j);
        }
        // (c) One submission that reads a cancel word the host writes.
        {
            b.setCancel(0);
            auto done = b.submitJob(full, checkEvery);
            const start = MonoTime.currTime;
            sleepUntil(start + nsecsOf(at));
            const t0 = MonoTime.currTime;
            b.setCancel(1);
            waitTimeline(done);
            const j = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
            coop ~= j;
            b.setCancel(0);
            if (out_.length) tsv.writefln("cooperative\t%s\t%.3f\t%.3f", t, at, j);
        }
    }
    report("uncancelled job wall ms, one submission", monoWhole);
    report(format("uncancelled job wall ms, %s chunks", chunks), chunkedWhole);
    report("join after cancel ms, one submission", mono);
    report("join after cancel ms, 1 ms chunks, 2 in flight", chunked);
    report(format("join after cancel ms, cancel word read every %s rounds", checkEvery), coop);
    b.destroy();
    destroyDevice(device);
    return 0;
}

Duration nsecsOf(double ms) => (cast(long)(ms * 1e6)).nsecs;

void sleepUntil(MonoTime when)
{
    const left = when - MonoTime.currTime;
    if (left > 2.msecs) Thread.sleep(left - 1.msecs);
    while (MonoTime.currTime < when) {}
}

// ---------------------------------------------------------------------------
// xwd2png: Xvfb's `-fbdir` screen file (XWD, 32 bits per pixel) to PNG.

int xwdToPng(string[] args)
{
    auto data = cast(ubyte[]) read(args[0]);
    uint be(size_t at) => (uint(data[at]) << 24) | (uint(data[at + 1]) << 16) | (uint(data[at + 2]) << 8) | data[at + 3];
    const headerSize = be(0), width = be(16), height = be(20), byteOrder = be(28), bpp = be(44),
        bytesPerLine = be(48), colours = be(76);
    if (bpp != 32) return fail("xwd: not 32 bits per pixel");
    const offset = headerSize + colours * 12;
    const w = args.length > 2 ? args[2].to!uint : width;
    const h = args.length > 3 ? args[3].to!uint : height;
    auto rgba = new ubyte[size_t(w) * h * 4];
    foreach (y; 0 .. h)
        foreach (x; 0 .. w)
        {
            const at = offset + y * bytesPerLine + x * 4;
            const px = byteOrder == 0 // LSBFirst: B G R X
                ? (uint(data[at]) | (uint(data[at + 1]) << 8) | (uint(data[at + 2]) << 16))
                : be(at) & 0xffffff;
            const o = (y * w + x) * 4;
            rgba[o] = (px >> 16) & 255;
            rgba[o + 1] = (px >> 8) & 255;
            rgba[o + 2] = px & 255;
            rgba[o + 3] = 255;
        }
    write(args[1], encodePng(rgba, w, h));
    writefln("%s: %sx%s of %sx%s", args[1], w, h, width, height);
    return 0;
}

// ---------------------------------------------------------------------------
// compare: a frame read back from the swapchain against a compositor's
// screenshot, wherever the window landed on the screen.

int comparePngs(string[] args)
{
    auto a = decodePngAlloc(cast(ubyte[]) read(args[0]));
    auto b = decodePngAlloc(cast(ubyte[]) read(args[1]));
    if (a.hasError || b.hasError) return fail("compare: cannot decode");
    const fw = a.value.width, fh = a.value.height, sw = b.value.width, sh = b.value.height;
    const(ubyte)[] f = a.value.rgba, sc = b.value.rgba;
    bool same(size_t fi, size_t si) => abs(int(f[fi]) - sc[si]) <= 1 && abs(int(f[fi + 1]) - sc[si + 1]) <= 1
        && abs(int(f[fi + 2]) - sc[si + 2]) <= 1;
    // Where the frame is: of the offsets at which 64 sample pixels all
    // match (a uniform ground matches one pixel off too), the best one.
    ulong best = ulong.max;
    uint bx, by;
    foreach (oy; 0 .. sh >= fh ? sh - fh + 1 : 0)
        foreach (ox; 0 .. sw >= fw ? sw - fw + 1 : 0)
        {
            bool hit = true;
            foreach (k; 0 .. 64)
            {
                const x = (k * 97 + 13) % fw, y = (k * 61 + 7) % fh;
                if (!same((y * fw + x) * 4, ((oy + y) * sw + ox + x) * 4)) { hit = false; break; }
            }
            if (!hit) continue;
            ulong wrong;
            foreach (y; 0 .. fh)
                foreach (x; 0 .. fw)
                    if (!same((y * fw + x) * 4, ((oy + y) * sw + ox + x) * 4)) ++wrong;
            if (wrong < best)
            {
                best = wrong;
                bx = ox;
                by = oy;
            }
        }
    if (best != ulong.max)
    {
        writefln("compare: the %sx%s frame is on the %sx%s screen at (%s, %s); %s of %s pixels differ by more than 1",
            fw, fh, sw, sh, bx, by, best, ulong(fw) * fh);
        return best == 0 ? 0 : 1;
    }
    writefln("compare: the %sx%s frame is not on the %sx%s screen", fw, fh, sw, sh);
    return 1;
}
