#!/usr/bin/env dub
/+ dub.sdl:
    name "check_rhi_tsan"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
The ThreadSanitizer half of oracle 12 (`docs/specs/rhi/testing.md`): what
several threads may do at once with one device (RHG3), on Linux with LDC and a
driver of the pinned Mesa.

The library is built with the sanitizer and the test hooks are left out, since
their lock would order what the library does not. Each workload must be silent,
and its twin with a fault reported, or the silence proves nothing. Two faults
are the library's, in a copy of the source; the third is the program's, threads
that write one descriptor slot (RHD3).

    dub run --single --temp-build libs/rhi/tools/check-rhi-tsan.d

It runs on lavapipe; with `discrete`, on a Radeon GPU, whose compute queues let
threads submit at once. Exit status 77 says that there was no driver.
*/
module check_rhi_tsan;

import std.algorithm : canFind, fold, map, max, sort;
import std.array : array, join, replace, split;
import std.file : exists, mkdirRecurse, readText, tempDir, write;
import std.parallelism : TaskPool;
import std.path : buildPath, dirName;
import std.process : environment, execute;
import std.stdio : writefln, writeln;
import std.string : strip;
import std.typecons : tuple;

/// What the workloads share.
enum string header = q{
import core.atomic : atomicFetchAdd, atomicLoad, MemoryOrder;
import core.thread : Thread;
import core.time : seconds;
import sparkles.rhi;

__gshared Device* device;

void check(bool ok, string what)
{
    import core.stdc.stdio : printf;
    import core.stdc.stdlib : _Exit;

    if (!ok)
    {
        printf("wrong: %.*s\n", cast(int) what.length, what.ptr);
        _Exit(3);
    }
}

/// Runs the threads, none of which begins before all have started: the runtime
/// takes a lock when a thread starts and ends, which would order them. The gate
/// orders nothing.
void together(void delegate()[] bodies...)
{
    shared uint started;
    Thread[] threads;
    foreach (body; bodies)
        threads ~= ((void delegate() run) => new Thread({
            atomicFetchAdd!(MemoryOrder.raw)(started, 1);
            while (atomicLoad!(MemoryOrder.raw)(started) != bodies.length)
                Thread.yield();
            run();
        }).start())(body);
    foreach (thread; threads)
        thread.join();
}

void main()
{
    static void say(void*, scope const(char)[] message) nothrow @nogc
    {
        import core.stdc.stdio : printf;

        printf("%.*s\n", cast(int) message.length, message.ptr);
    }

    DeviceDesc desc = { adapter: ADAPTER, computeQueues: 1, diagnostics: Diagnostics(&say) };
    auto made = createDevice(desc);
    if (made.error == GpuError.unsupported)
    {
        import core.stdc.stdlib : _Exit;

        _Exit(77);
    }
    check(made.error == GpuError.none, "no device");
    device = made.device;
    work();
    check(waitIdle(device) == GpuError.none, "the device is not idle");
    destroyDevice(device);
}
};

/// The workloads, by name.
immutable string[string] workloads;

shared static this()
{
    workloads = [
        // A thread for each queue submits from a pool of its own, waiting for the
        // other's points, while others ask and wait for the same timelines, and
        // make and destroy timelines and heaps.
        "submission": q{
void work()
{
    enum ulong rounds = 150;
    const queues = cast(uint) deviceCaps(device).queues.length;
    auto timelines = new Timeline*[queues];
    foreach (uint q, ref t; timelines)
        t = createTimeline(device, q);

    void delegate() submitter(uint q) => {
        auto pool = createCommandPool(device, CommandPoolDesc(queue: q, commandBuffers: cast(uint) rounds));
        auto heap = createGpuHeap(device, 128);
        foreach (ulong v; 1 .. rounds + 1)
        {
            auto c = beginCommands(pool);
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            copyMemory(c, heap.range(0, 64), heap.range(64, 64));
            check(endCommands(c) == GpuError.none, "a recording");
            SubmitDesc desc = { commandBuffers: [c], completion: TimelinePoint(timelines[q], v) };
            ulong reached;
            check(queryTimeline(timelines[$ - 1 - q], reached) == GpuError.none, "a query");
            if (q == 1 && reached != 0)
                desc.waits = [TimelinePoint(timelines[0], reached)];
            check(submit(device, desc, q) == GpuError.none, "a submission");
        }
        check(waitTimeline(TimelinePoint(timelines[q], rounds), 30.seconds) == GpuError.none, "the last point");
        destroyGpuHeap(heap);
        destroyCommandPool(pool);
    };
    void watch()
    {
        foreach (timeline; timelines)
            check(waitTimeline(TimelinePoint(timeline, rounds), 30.seconds) == GpuError.none, "a wait");
    }
    void churn()
    {
        foreach (_; 0 .. rounds)
        {
            auto t = createTimeline(device);
            auto heap = createGpuHeap(device, 4096);
            check(t !is null && heap.size == 4096, "an object");
            destroyTimeline(t);
            destroyGpuHeap(heap);
        }
    }
    void delegate()[] bodies = [&watch, &churn, &churn];
    foreach (uint q; 0 .. queues)
        bodies ~= submitter(q);
    together(bodies);
    foreach (t; timelines)
        destroyTimeline(t);
}
},
        // Ranges of a live heap resolved while others make and destroy heaps.
        "heaps": q{
void work()
{
    auto live = createGpuHeap(device, 4096);
    void resolve()
    {
        foreach (i; 0 .. 2000)
            check(live.range(i % 512 * 8, 8).address == live.address + i % 512 * 8, "a range");
    }
    void churn()
    {
        foreach (_; 0 .. 200)
        {
            auto heap = createGpuHeap(device, 4096);
            heap.cpu[0 .. 64] = 1;
            destroyGpuHeap(heap);
        }
    }
    together(&resolve, &churn, &churn, &churn);
    destroyGpuHeap(live);
}
},
        // Slots of one descriptor heap, and of one sampler heap, written and copied
        // by threads that share none but for the source of some copies, with
        // textures made and destroyed beside them.
        "descriptors": q{
void work()
{
    enum each = 8;
    TextureDesc image = { extent: Uint32x3(4, 4, 1), usage: TextureUsage.sampled | TextureUsage.storage };
    const needs = getTextureSizeAlign(device, image);
    auto textures = createTextureDescriptorHeap(device, each * 4);
    auto samplers = createSamplerDescriptorHeap(device, each * 4);
    auto common = createTextureDescriptorHeap(device, 1);
    auto kept = createTextureHeap(device, needs.size);
    auto one = createTexture(device, image, kept, 0);
    check(one !is null && writeTextureDescriptor(common, 0, one) == GpuError.none, "the common source");
    void delegate() writer(uint id) => {
        // The fault: every thread writes the first one's slots.
        const first = (FAULT ? 0 : id) * each;
        foreach (round; 0 .. 40)
        {
            auto heap = createTextureHeap(device, needs.size);
            auto texture = createTexture(device, image, heap, 0);
            check(texture !is null, "a texture");
            bool ok = true;
            foreach (i; 0 .. each / 2)
            {
                ok &= writeTextureDescriptor(textures, first + i, texture) == GpuError.none;
                ok &= writeSampler(samplers, first + i) == GpuError.none;
            }
            ok &= copyTextureDescriptors(textures, first + each / 2, textures, first, each / 2) == GpuError.none;
            ok &= copyTextureDescriptors(textures, first + each - 1, common, 0, 1) == GpuError.none;
            ok &= copySamplers(samplers, first + each / 2, samplers, first, each / 2) == GpuError.none;
            check(ok, "a descriptor");
            destroyTexture(texture);
            destroyTextureHeap(heap);
        }
    };
    together(writer(0), writer(1), writer(2), writer(3));
    destroyTextureDescriptorHeap(common);
    destroyTexture(one);
    destroyTextureHeap(kept);
    destroyTextureDescriptorHeap(textures);
    destroySamplerDescriptorHeap(samplers);
}
},
    ];
}

/// What is wrong in a workload's twin: the library's `file`, with each of
/// `lines` as `instead`. Without a file it is the program, whose `FAULT` is true.
struct Fault
{
    string name;
    string file;
    string[] lines;
    string instead;

    /// Writes the changed file where the compiler finds it first.
    void plant(string dir) const
    {
        string source = readText(buildPath("libs/rhi/src", file));
        foreach (line; lines)
        {
            assert(source.canFind(line), file ~ " no longer reads as this check expects");
            source = source.replace(line, instead);
        }
        mkdirRecurse(buildPath(dir, file).dirName);
        write(buildPath(dir, file), source);
    }
}

/// ditto: by workload
immutable Fault[string] faults;

shared static this()
{
    faults = [
        "submission": Fault("no lock over the lists", "sparkles/rhi/vulkan/state.d",
            ["    mutex.lock();\n", "        mutex.unlock();\n"]),
        "heaps": Fault("a plain count of objects", "sparkles/rhi/vulkan/memory.d",
            ["    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);\n"], "    ++*cast(uint*) &d.alive;\n"),
        "descriptors": Fault("four threads, one slot"),
    ];
}

int main(string[] args)
{
    const discrete = args.length > 1 && args[1] == "discrete";
    const mesa = environment.get("SPARKLES_RHI_MESA");
    version (X86_64)
        enum arch = "x86_64";
    else
        enum arch = "aarch64";
    const driver = buildPath(mesa, "share/vulkan/icd.d", (discrete ? "radeon" : "lvp") ~ "_icd." ~ arch ~ ".json");
    if (mesa.length == 0 || !driver.exists)
    {
        writeln("skipped: needs the pinned Mesa, $SPARKLES_RHI_MESA");
        return 77;
    }
    const dir = buildPath(tempDir, "sparkles-rhi-tsan");
    mkdirRecurse(dir);
    // Mesa is not instrumented: what its own threads do, ordered by locks the
    // sanitizer cannot see, is no finding.
    const quiet = buildPath(dir, "suppressions.txt");
    write(quiet, ["called_from_lib:libvulkan_lvp.so", "called_from_lib:libvulkan_radeon.so", "race:libvulkan_",
        "race:libLLVM", ""].join("\n"));
    string[] headers;
    foreach (flag; execute(["pkg-config", "--cflags", "vulkan", "wayland-client", "xcb"]).output.strip.split)
        headers ~= "-P=" ~ flag;
    // The loader, which the library opens by name.
    headers ~= "-L=-rpath=" ~ execute(["pkg-config", "--variable=libdir", "vulkan"]).output.strip;

    /// Builds and runs one program: 0 where it does as it should.
    int judge(string name, bool fault)
    {
        const planted = faults[name];
        const bin = buildPath(dir, name ~ (fault ? "_fault" : ""));
        string[] first;
        if (fault && planted.file.length != 0)
        {
            planted.plant(bin ~ ".src");
            first = ["-I" ~ bin ~ ".src"];
        }
        write(bin ~ ".d", header.replace("ADAPTER", discrete ? `"RX 9070"` : `"llvmpipe"`)
            ~ workloads[name].replace("FAULT", fault ? "true" : "false"));
        const built = execute(["ldc2", "-g", "-O1", "-fsanitize=thread", "-preview=in", "-preview=dip1000",
            "-i=sparkles", "-od=" ~ bin ~ ".obj"] ~ headers ~ first
            ~ ["rhi", "vulkan", "base", "test-attributes", "reflection"].map!(lib => "-Ilibs/" ~ lib ~ "/src").array
            ~ ["-L-ldl", "-of=" ~ bin, bin ~ ".d"]);
        if (built.status != 0)
        {
            writeln(built.output);
            return 1;
        }
        // Without ASLR, as in `check-sync-tsan.d`. The library's own locks are not
        // the C library's, so the sanitizer's search for deadlocks sees only the driver's.
        const run = execute(["setarch", "-R", bin], ["VK_DRIVER_FILES": driver,
            "TSAN_OPTIONS": "halt_on_error=1 exitcode=66 detect_deadlocks=0 suppressions=" ~ quiet]);
        const reported = run.output.canFind("ThreadSanitizer: data race");
        const skipped = run.status == 77;
        const pass = reported == fault && (fault || run.status == 0);
        writefln("%-12s %-24s %s%s", name, fault ? planted.name : "as it is",
            skipped ? "skipped: " : reported ? "data race reported: " : "no report: ",
            skipped ? "no such GPU" : pass ? "ok" : "FAIL");
        if (!pass)
            writeln(run.output, "exit status ", run.status);
        return skipped ? 77 : pass ? 0 : 1;
    }

    // Each compiles the library anew; a few at once, for the memory they take.
    auto pool = new TaskPool(3);
    scope (exit)
        pool.finish();
    auto runs = workloads.keys.sort.map!(name => [tuple(name, false), tuple(name, true)]).join;
    auto results = new int[runs.length];
    foreach (i, ref run; pool.parallel(runs, 1))
        results[i] = judge(run.expand);
    return results.fold!max;
}
