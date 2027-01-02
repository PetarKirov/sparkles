/**
Copies, timelines, submissions and loss on each driver
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 2, 8, 10,
12, 14 and 23's F1 and F2).
*/
module sparkles.rhi.vulkan.queue_test;

version (unittest):

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;
import core.time : Duration, hours, hnsecs, MonoTime, msecs, seconds;
import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.observation : LossMark;
import sparkles.rhi.vulkan.fixture_test : Fixture, Gpu, open;
import sparkles.rhi.types : nativeTimeout;
import sparkles.rhi.vulkan.hooks : Act, Event, Gate, MarkReading, TestHooks;
import sparkles.rhi.vulkan.state : st;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi):

/// Marks a device lost, as a native call that reported it would (RHQ9).
void injectLoss(Device* device) => st(device).loss.set();

/// Copies `heap`'s bytes for the CPU, by a barrier of RHS3.
void toHost(CommandBuffer* c)
{
    barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
}

// ---------------------------------------------------------------------------
// On the GPU

/// Bytes go from the CPU through the GPU and back, at byte granularity, with a
/// barrier between two copies and across two submissions (RHM1, RHM2, RHS1,
/// RHS3, RHS5).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.queue.copies." ~ __traits(identifier, gpu))
    @system unittest
    {
        enum size = 1 << 16;
        auto f = open(gpu);
        auto upload = createGpuHeap(f.device, size);
        auto local = createGpuHeap(f.device, size, MemoryType.gpuOnly);
        auto back = createGpuHeap(f.device, size, MemoryType.readback);
        auto timeline = createTimeline(f.device);
        auto pool = createCommandPool(f.device);
        foreach (i, ref b; upload.cpu[0 .. size])
            b = cast(ubyte)(i * 7 + i / 251);
        back.cpu[0 .. size] = 0xee;

        // Odd offsets and lengths: no copy is rounded.
        assert(f.run(pool, TimelinePoint(timeline, 1), (c) {
            copyMemory(c, local.range(3, 1001), upload.range(5, 1001));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
            copyMemory(c, back.range(7, 1001), local.range(3, 1001));
            toHost(c);
        }) == GpuError.none);
        assert(waitTimeline(TimelinePoint(timeline, 1)) == GpuError.none);
        assert(back.cpu[7 .. 1008] == upload.cpu[5 .. 1006] && back.cpu[6] == 0xee && back.cpu[1008] == 0xee);

        // The barrier of a later submission reaches into the earlier one.
        assert(f.run(pool, TimelinePoint(timeline, 2), (c) {
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            copyMemory(c, local.range, upload.range);
        }) == GpuError.none);
        assert(f.run(pool, TimelinePoint(timeline, 7), (c) {
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
            copyMemory(c, back.range, local.range);
            toHost(c);
        }) == GpuError.none);
        assert(waitTimeline(TimelinePoint(timeline, 7), 10.seconds) == GpuError.none);
        assert(back.cpu[0 .. size] == upload.cpu[0 .. size]);
        ulong value;
        assert(queryTimeline(timeline, value) == GpuError.none && value == 7);
        assert(waitTimeline(TimelinePoint(timeline, 8), Duration.zero) == GpuError.timeout);
        assert(waitTimeline(TimelinePoint(timeline, 8), 30.msecs) == GpuError.timeout);

        assert(resetCommandPool(pool) == GpuError.none);
        assert(waitIdle(f.device) == GpuError.none);
        destroyCommandPool(pool);
        destroyTimeline(timeline);
        foreach (heap; [upload, local, back])
            destroyGpuHeap(heap);
    }

/// Command buffers of one submission are one sequence, in the order listed.
@("rhi.vulkan.queue.submit.order")
@system unittest
{
    auto f = open(Gpu.discrete);
    auto heap = createGpuHeap(f.device, 64);
    auto back = createGpuHeap(f.device, 16, MemoryType.readback);
    auto timeline = createTimeline(f.device, 0, 40);
    auto pool = createCommandPool(f.device);
    foreach (i; 0 .. 4)
        heap.cpu[i * 16 .. i * 16 + 16] = cast(ubyte)(i + 1);

    // Recorded last to first, and each writes the same bytes.
    CommandBuffer*[4] buffers;
    foreach_reverse (i; 0 .. 4)
    {
        buffers[i] = beginCommands(pool);
        barrier(buffers[i], Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
        copyMemory(buffers[i], back.range, heap.range(i * 16, 16));
        if (i == 3)
            toHost(buffers[i]);
        assert(endCommands(buffers[i]) == GpuError.none);
    }
    SubmitDesc desc = { commandBuffers: buffers[], completion: TimelinePoint(timeline, 41) };
    assert(submit(f.device, desc) == GpuError.none);
    assert(submit(f.device, desc) == GpuError.invalidArgument, "a buffer is accepted once (RHC1)");
    assert(waitTimeline(desc.completion) == GpuError.none && back.cpu[0 .. 16] == [4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4]);
    destroyCommandPool(pool);
    destroyTimeline(timeline);
    destroyGpuHeap(heap);
    destroyGpuHeap(back);
}

/// Work on two queues meets at an empty submission, and a wait serves every
/// later submission of its queue (RHQ2, RHS5). L3's legal twin: the bytes the
/// first queue wrote are written again on the second, which waits.
@("rhi.vulkan.queue.twoQueues.join")
@system unittest
{
    auto f = open(Gpu.discrete, desc: DeviceDesc(computeQueues: 1));
    enum size = 1 << 20;
    auto source = createGpuHeap(f.device, 2 * size);
    auto shared_ = createGpuHeap(f.device, size, MemoryType.gpuOnly);
    auto back = createGpuHeap(f.device, 2 * size, MemoryType.readback);
    source.cpu[0 .. size] = 0x11;
    source.cpu[size .. 2 * size] = 0x22;
    auto t0 = createTimeline(f.device, 0), t1 = createTimeline(f.device, 1);
    auto p0 = createCommandPool(f.device, CommandPoolDesc(queue: 0, commandBuffers: 200));
    auto p1 = createCommandPool(f.device, CommandPoolDesc(queue: 1, commandBuffers: 200));
    foreach (ulong i; 0 .. 50)
    {
        // Queue 0 writes X and reads it back; queue 1 then writes Y over X.
        assert(f.run(p0, TimelinePoint(t0, 2 * i + 1), (c) {
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            copyMemory(c, shared_.range, source.range(0, size));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
            copyMemory(c, back.range(0, size), shared_.range);
            toHost(c);
        }, 0, i == 0 ? null : [TimelinePoint(t1, 2 * i)]) == GpuError.none);
        if (i % 2)
            assert(waitTimeline(TimelinePoint(t0, 2 * i + 1)) == GpuError.none);
        // An empty submission takes the wait for the one after it.
        SubmitDesc join = { waits: [TimelinePoint(t0, 2 * i + 1)], completion: TimelinePoint(t1, 2 * i + 1) };
        assert(submit(f.device, join, 1) == GpuError.none);
        assert(f.run(p1, TimelinePoint(t1, 2 * i + 2), (c) {
            copyMemory(c, shared_.range, source.range(size, size));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
            copyMemory(c, back.range(size, size), shared_.range);
            toHost(c);
        }, 1) == GpuError.none);
        assert(waitTimeline(TimelinePoint(t1, 2 * i + 2)) == GpuError.none);
        import std.algorithm.searching : all;

        assert(back.cpu[0 .. size].all!(b => b == 0x11) && back.cpu[size .. 2 * size].all!(b => b == 0x22));
    }
    SubmitDesc wrong = { completion: TimelinePoint(t0, 1000) };
    assert(submit(f.device, wrong, 1) == GpuError.invalidArgument, "one queue signals a timeline (RHQ3)");
    assert(submit(f.device, wrong, 2) == GpuError.invalidArgument);
    foreach (pool; [p0, p1])
        destroyCommandPool(pool);
    foreach (t; [t0, t1])
        destroyTimeline(t);
    foreach (heap; [source, shared_, back])
        destroyGpuHeap(heap);
}

// ---------------------------------------------------------------------------
// What every build refuses, and what was reserved

/// Each rule of a submission's points, and a rejection consumes nothing.
@("rhi.vulkan.queue.submit.refusals")
@system unittest
{
    auto f = open(Gpu.lavapipe);
    auto a = createTimeline(f.device, 0, 5), b = createTimeline(f.device);
    assert(createTimeline(f.device, 9) is null && createTimeline(f.device, 0, maxTimelineValue + 1) is null);

    GpuError signal(Timeline* t, ulong value, TimelinePoint[] waits = null)
    {
        SubmitDesc desc = { waits: waits, completion: TimelinePoint(t, value) };
        return submit(f.device, desc);
    }

    assert(signal(null, 1) == GpuError.invalidArgument && f.sink.said("submit: a null handle"));
    assert(submit(f.device, SubmitDesc(completion: TimelinePoint(a, 6)), 3) == GpuError.invalidArgument
        && f.sink.said("submit: no such queue"));
    assert(signal(a, 5) == GpuError.invalidArgument && signal(a, 4) == GpuError.invalidArgument);
    assert(signal(a, maxTimelineValue + 1) == GpuError.invalidArgument);
    assert(signal(a, 9, [TimelinePoint(b, 1)]) == GpuError.invalidArgument, "nothing signals b at 1");
    assert(signal(a, 9, [TimelinePoint(null, 1)]) == GpuError.invalidArgument && f.sink.said("submit: a null handle"));
    assert(signal(a, 6) == GpuError.none, "no value was consumed");
    assert(signal(a, 9, [TimelinePoint(b, 0), TimelinePoint(a, 6)]) == GpuError.none);
    assert(signal(a, 9) == GpuError.invalidArgument);

    auto pool = createCommandPool(f.device);
    auto open_ = beginCommands(pool), ended = beginCommands(pool);
    assert(endCommands(ended) == GpuError.none && endCommands(ended) == GpuError.invalidArgument);
    GpuError run(CommandBuffer*[] buffers)
    {
        SubmitDesc desc = { commandBuffers: buffers, completion: TimelinePoint(a, 10) };
        return submit(f.device, desc);
    }

    assert(run([open_]) == GpuError.invalidArgument && run([ended, ended]) == GpuError.invalidArgument);
    {
        // Another device's buffer and timeline.
        auto g = open(Gpu.lavapipe);
        auto foreign = createCommandPool(g.device);
        auto t = createTimeline(g.device);
        auto theirs = beginCommands(foreign);
        assert(endCommands(theirs) == GpuError.none && run([theirs]) == GpuError.invalidArgument);
        assert(signal(t, 1) == GpuError.invalidArgument && signal(a, 10, [TimelinePoint(t, 0)]) == GpuError.invalidArgument);
        destroyCommandPool(foreign);
        destroyTimeline(t);
    }
    assert(run([ended, null]) == GpuError.invalidArgument && run([ended]) == GpuError.none);
    assert(endCommands(open_) == GpuError.none);
    assert(waitIdle(f.device) == GpuError.none);
    destroyCommandPool(pool);
    destroyTimeline(a);
    destroyTimeline(b);
}

/// The step between pending values is the capability's.
@("rhi.vulkan.queue.submit.maxTimelineStep")
@system unittest
{
    auto f = open(Gpu.lavapipe);
    st(f.device).caps.maxTimelineStep = 100;
    auto t = createTimeline(f.device);
    SubmitDesc desc = { completion: TimelinePoint(t, 101) };
    assert(submit(f.device, desc) == GpuError.invalidArgument && f.sink.said("maxTimelineStep"));
    desc.completion.value = 100;
    assert(submit(f.device, desc) == GpuError.none && waitIdle(f.device) == GpuError.none);
    desc.completion.value = 200;
    assert(submit(f.device, desc) == GpuError.none && waitIdle(f.device) == GpuError.none);
    destroyTimeline(t);
}

/// It counts from a pending wait too, and the bound follows the waits as they
/// complete (RHQ3). The submissions are taken, so none reaches the driver.
@("rhi.vulkan.queue.submit.stepFromPendingWaits")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.captureSubmits = true;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1));
    st(f.device).caps.maxTimelineStep = 100;
    auto t = createTimeline(f.device, 0), x = createTimeline(f.device, 0), u = createTimeline(f.device, 1);
    GpuError go(Timeline* timeline, ulong value, TimelinePoint[] waits = null)
    {
        SubmitDesc desc = { waits: waits, completion: TimelinePoint(timeline, value) };
        return submit(f.device, desc, st(timeline).queue);
    }

    TimelinePoint at(ulong value) => TimelinePoint(t, value);

    assert(go(t, 1) == GpuError.none);
    hooks.reach(t, 1);
    assert(go(x, 1) == GpuError.none);
    // Waits for `t` at 1 until `x` comes, which it does not yet.
    assert(go(u, 1, [at(1), TimelinePoint(x, 1)]) == GpuError.none);
    assert(go(t, 101) == GpuError.none);
    hooks.reach(t, 101);
    assert(go(t, 201) == GpuError.invalidArgument && f.sink.said("past a wait that may still be pending"));
    hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(go(u, 2, [at(101)]) == GpuError.outOfMemory);
    hooks.reach(x, 1);
    hooks.reach(u, 1);
    assert(go(t, 201) == GpuError.none, "all that waited has completed, and a rejected one never did");
    hooks.reach(t, 201);
    // A wait as far behind is refused alike, and leaves nothing pending.
    assert(go(u, 2, [at(1)]) == GpuError.invalidArgument && f.sink.said("behind its timeline"));
    assert(go(t, 240) == GpuError.none);
    hooks.reach(t, 240);

    // A stream in which some wait is always pending is never refused.
    enum step = 25;
    foreach (ulong i; 1 .. 40)
    {
        hooks.submitCount = 0;
        assert(go(u, 1 + i, [at(240 + step * (i - 1))]) == GpuError.none);
        assert(go(t, 240 + step * i) == GpuError.none);
        hooks.reach(t, 240 + step * i);
        hooks.reach(u, i); // one behind
    }
    // What waited is gone with its completion timeline.
    hooks.reach(u, 40);
    destroyTimeline(u);
    assert(go(t, 240 + step * 39 + 100) == GpuError.none);
    hooks.reach(t, 240 + step * 39 + 100);
    assert(waitIdle(f.device) == GpuError.none);
    destroyTimeline(t);
    destroyTimeline(x);
}

/// The step holds between two submissions in progress at once, whichever is
/// announced first, and a refused one leaves no wait behind (RHQ3).
@("rhi.vulkan.queue.submit.stepAgainstAHeldSubmit")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.captureSubmits = true;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1));
    st(f.device).caps.maxTimelineStep = 100;
    auto t = createTimeline(f.device, 0), u = createTimeline(f.device, 1);
    GpuError go(Timeline* timeline, ulong value, TimelinePoint[] waits = null)
    {
        SubmitDesc desc = { waits: waits, completion: TimelinePoint(timeline, value) };
        return submit(f.device, desc, st(timeline).queue);
    }

    /// Holds one submission with everything announced, and makes another.
    void against(GpuError delegate() held, void delegate() other)
    {
        shared GpuError got = GpuError.timeout;
        hooks.arm(Gate.submitReserved);
        auto thread = new Thread({ atomicStore(got, held()); }).start();
        hooks.awaitArrival(Gate.submitReserved);
        other();
        hooks.release(Gate.submitReserved);
        thread.join();
        assert(atomicLoad(got) == GpuError.none);
    }

    assert(go(t, 1) == GpuError.none);
    hooks.reach(t, 1);
    // A signal nobody has accepted yet counts for a wait.
    against(() => go(t, 101), {
        assert(go(u, 1, [TimelinePoint(t, 0)]) == GpuError.invalidArgument && f.sink.said("behind its timeline"));
        assert(go(u, 1, [TimelinePoint(t, 1)]) == GpuError.none);
    });
    hooks.reach(u, 1);
    hooks.reach(t, 101);
    // And a wait nobody has accepted yet for a signal.
    against(() => go(u, 2, [TimelinePoint(t, 101)]), {
        assert(go(t, 202) == GpuError.invalidArgument);
        assert(go(t, 201) == GpuError.none);
        hooks.reach(t, 201);
        assert(go(t, 202) == GpuError.invalidArgument && f.sink.said("past a wait that may still be pending"));
    });
    hooks.reach(u, 2);
    assert(go(t, 301) == GpuError.none);
    // A refusal of two waits leaves neither: nothing is pending for the value.
    hooks.reach(t, 301);
    hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(go(u, 3, [TimelinePoint(t, 250), TimelinePoint(t, 301)]) == GpuError.outOfMemory);
    assert(go(t, 401) == GpuError.none, "a refused submission still holds the step back");
    hooks.reach(t, 401);
    assert(waitIdle(f.device) == GpuError.none);
    destroyTimeline(t);
    destroyTimeline(u);
}

/// A refused submission waits for nothing: neither its lowest value nor any of
/// the timelines it named stands in the way of a later signal, whatever refused
/// it (RHQ3).
@("rhi.vulkan.queue.submit.refusedWaitsAreGone")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.captureSubmits = true;
    static immutable string[] absent = ["VK_EXT_mesh_shader"]; // so that a mesh draw poisons
    hooks.hidden = absent;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 2, queueReservation: QueueReservation(1, 3)));
    st(f.device).caps.maxTimelineStep = 100;
    auto t = createTimeline(f.device), s = createTimeline(f.device);
    auto u = createTimeline(f.device, 1), v = createTimeline(f.device, 2);
    auto pool = createCommandPool(f.device, CommandPoolDesc(queue: 2, commandBuffers: 1));
    auto poisoned = beginCommands(pool);
    drawMesh(poisoned, 0, Uint32x3(1, 1, 1));
    assert(endCommands(poisoned) == GpuError.unsupported);
    auto overflow = beginCommands(pool);
    GpuError go(Timeline* timeline, ulong value, TimelinePoint[] waits = null, CommandBuffer*[] buffers = null)
    {
        SubmitDesc desc = { commandBuffers: buffers, waits: waits, completion: TimelinePoint(timeline, value) };
        return submit(f.device, desc, st(timeline).queue);
    }

    ulong at = 80, held;
    foreach (timeline; [t, s])
    {
        assert(go(timeline, at) == GpuError.none);
        hooks.reach(timeline, at);
    }
    foreach (reason; 0 .. 5)
    {
        // A wait for the current value is pending, and a lower one refused.
        assert(go(u, ++held, [TimelinePoint(t, at), TimelinePoint(s, at)]) == GpuError.none);
        auto waits = [TimelinePoint(t, at), TimelinePoint(t, at - 80), TimelinePoint(s, at - 80)];
        final switch (reason)
        {
        case 0:
            assert(go(v, 1, waits, [overflow]) == GpuError.outOfMemory);
            break;
        case 1:
            assert(go(v, 1, waits, [poisoned]) == GpuError.unsupported);
            break;
        case 2:
            assert(go(v, 1, waits ~ waits) == GpuError.outOfMemory && f.sink.said("reserveQueue"));
            break;
        case 3:
            hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_DEVICE_MEMORY);
            assert(go(v, 1, waits) == GpuError.outOfMemory);
            break;
        case 4:
            waits ~= TimelinePoint(t, at - 101);
            assert(go(v, 1, waits[1 .. $]) == GpuError.invalidArgument && f.sink.said("behind its timeline"));
        }
        // 25 past the only wait and the counter, and 105 past what was refused.
        foreach (timeline; [t, s])
            assert(go(timeline, at + 25) == GpuError.none, f.sink.last.idup);
        at += 25;
        hooks.reach(t, at);
        hooks.reach(s, at);
        hooks.reach(u, held);
        ulong value;
        assert(queryTimeline(u, value) == GpuError.none && value == held);
        hooks.submitCount = 0;
    }
    assert(waitIdle(f.device) == GpuError.none);
    foreach (timeline; [t, s, u, v])
        destroyTimeline(timeline);
    destroyCommandPool(pool);
}

/// A signal and a wait too far from it, on two queues at once: one is accepted,
/// never both and never neither (RHQ3).
@("rhi.vulkan.queue.submit.oneOfTwoThatConflict")
@system unittest
{
    import core.atomic : pause;

    enum uint rounds = 20_000;
    auto hooks = new TestHooks;
    hooks.captureSubmits = true;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1));
    st(f.device).caps.maxTimelineStep = 100;
    auto t = createTimeline(f.device, 0), u = createTimeline(f.device, 1);
    GpuError go(Timeline* timeline, ulong value, TimelinePoint[] waits = null)
    {
        SubmitDesc desc = { waits: waits, completion: TimelinePoint(timeline, value) };
        return submit(f.device, desc, st(timeline).queue);
    }

    ulong current = 1, waited;
    assert(go(t, current) == GpuError.none);
    hooks.reach(t, current);
    shared uint turn, done;
    shared ulong target;
    shared GpuError got;
    auto signaller = new Thread({
        foreach (uint round; 1 .. rounds + 1)
        {
            while (atomicLoad(turn) != round)
                pause();
            atomicStore(got, go(t, atomicLoad(target)));
            atomicStore(done, round);
        }
    }).start();
    uint both, neither, signals;
    foreach (uint round; 1 .. rounds + 1)
    {
        hooks.submitCount = 0;
        atomicStore(target, current + 100);
        atomicStore(turn, round);
        foreach (_; 0 .. round % 64)
            pause();
        const wait = go(u, waited + 1, [TimelinePoint(t, current - 1)]);
        while (atomicLoad(done) != round)
            pause();
        const signal = atomicLoad(got);
        both += wait == GpuError.none && signal == GpuError.none;
        neither += wait != GpuError.none && signal != GpuError.none;
        signals += signal == GpuError.none;
        if (signal == GpuError.none)
            hooks.reach(t, current += 100);
        if (wait == GpuError.none)
            hooks.reach(u, ++waited);
        ulong value;
        assert(queryTimeline(u, value) == GpuError.none);
    }
    signaller.join();
    assert(both == 0 && neither == 0);
    assert(signals != 0 && waited != 0, "the two never met");
    assert(waitIdle(f.device) == GpuError.none);
    destroyTimeline(u);
    destroyTimeline(t);
}

/// Random signals of one timeline and waits for it from two other queues, against
/// the exact rule. Nothing past the step is accepted, no wait is refused that
/// the rule allows, and a signal within the step is refused only past the step
/// from a wait made since the host last saw every waiting submission complete.
@("rhi.vulkan.queue.submit.randomStep")
@system unittest
{
    import std.algorithm.comparison : min;
    import std.algorithm.searching : any, minElement;
    import std.random : Random, uniform;

    enum ulong step = 100;
    enum lines = 4; // two timelines on each of two queues

    static struct Job
    {
        size_t line;
        ulong value;
        ulong lowest; // of its waits
    }

    uint accepted, refused, early, lagged, rejected, remade;
    foreach (seed; 0 .. 12)
    {
        auto random = Random(seed);
        auto hooks = new TestHooks;
        hooks.captureSubmits = true;
        auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 2));
        st(f.device).caps.maxTimelineStep = step;
        auto t = createTimeline(f.device);
        ulong signalled, reached;
        Timeline*[lines] others;
        ulong[lines] last;
        foreach (i, ref other; others)
            other = createTimeline(f.device, cast(uint)(1 + i / 2));
        Job[][2] pending; // in the order of their queue
        ulong since = ulong.max; // the lowest waited for since the host saw all of them complete

        void see()
        {
            foreach (other; others)
            {
                ulong value;
                assert(queryTimeline(other, value) == GpuError.none);
            }
            if (pending[0].length == 0 && pending[1].length == 0)
                since = ulong.max;
        }

        foreach (_; 0 .. 2500)
        {
            hooks.submitCount = 0;
            const line = uniform(size_t(0), lines, random);
            auto queue = &pending[line / 2];
            final switch (uniform(0, 8, random))
            {
            case 0, 1:
                const value = signalled + uniform(1, 120, random);
                bool far = value - reached > step;
                foreach (jobs; pending)
                    far |= jobs.any!(job => value > job.lowest && value - job.lowest > step);
                SubmitDesc desc = { completion: TimelinePoint(t, value) };
                const error = submit(f.device, desc);
                if (error == GpuError.none)
                {
                    assert(!far, "a value past the step was accepted");
                    signalled = value;
                    ++accepted;
                    break;
                }
                assert(error == GpuError.invalidArgument);
                assert(far || (value > since && value - since > step), "a value within the step was refused");
                ++(far ? refused : early);
                break;
            case 2, 3:
                if (queue.length > 5)
                    break;
                auto waits = new TimelinePoint[uniform(1, 4, random)];
                foreach (ref wait; waits)
                    wait = TimelinePoint(t, signalled - min(signalled, uniform(0UL, 130, random)));
                const lowest = waits.minElement!(wait => wait.value).value;
                const lags = signalled - lowest > step;
                const full = !lags && uniform(0, 5, random) == 0;
                if (full)
                    hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY);
                SubmitDesc desc = { waits: waits, completion: TimelinePoint(others[line], last[line] + 1) };
                const error = submit(f.device, desc, cast(uint)(1 + line / 2));
                assert(error == (lags ? GpuError.invalidArgument : full ? GpuError.outOfMemory : GpuError.none));
                lagged += lags;
                rejected += full;
                if (error == GpuError.none)
                {
                    *queue ~= Job(line, ++last[line], lowest);
                    since = min(since, lowest);
                }
                break;
            case 4:
                reached = signalled;
                if (signalled != 0)
                    hooks.reach(t, reached);
                break;
            case 5:
                if (queue.length == 0)
                    break;
                hooks.reach(others[(*queue)[0].line], (*queue)[0].value);
                *queue = (*queue)[1 .. $];
                break;
            case 6:
                see();
                break;
            case 7:
                // A completion timeline goes, and its address may come back.
                if (last[line] == 0 || (*queue).any!(job => job.line == line))
                    break;
                destroyTimeline(others[line]);
                others[line] = createTimeline(f.device, cast(uint)(1 + line / 2));
                last[line] = 0;
                ++remade;
            }
        }
        foreach (jobs; pending)
            foreach (job; jobs)
                hooks.reach(others[job.line], job.value);
        if (signalled != 0)
            hooks.reach(t, signalled);
        assert(waitIdle(f.device) == GpuError.none);
        foreach (other; others)
            destroyTimeline(other);
        destroyTimeline(t);
    }
    // Every kind of answer was given often enough to mean something.
    assert(min(accepted, refused, lagged, rejected, remade) > 100 && early > 0);
}

/// What `beginCommands` gives past the reservation is no recording: it takes
/// every command and every `end` in silence, and a submission of it fails with
/// its value once the arguments are in order (RHC11, RHG1, oracle 29).
@("rhi.vulkan.commands.overflow")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.events = new Event[256];
    static immutable string[] absent = ["VK_EXT_mesh_shader"]; // so that a mesh draw poisons
    hooks.hidden = absent;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1));
    auto g = open(Gpu.lavapipe);
    auto t = createTimeline(f.device), elsewhere = createTimeline(f.device, 1), foreign = createTimeline(g.device);
    auto heap = createGpuHeap(f.device, 64);
    auto pool = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 3, commands: 16));

    void record(CommandBuffer* c)
    {
        copyMemory(c, heap.range(0, 8), heap.range(8, 8));
        copyMemory(c, heap.range(0, 8), heap.range(8, 16)); // unequal
        copyMemory(c, heap.range(0, 0), heap.range(8, 0));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
        dispatch(c, 0, Uint32x3(1, 1, 1));
    }

    auto good = beginCommands(pool), poisoned = beginCommands(pool), open = beginCommands(pool);
    copyMemory(good, heap.range(0, 8), heap.range(8, 8));
    drawMesh(poisoned, 0, Uint32x3(1, 1, 1));
    assert(endCommands(good) == GpuError.none && endCommands(poisoned) == GpuError.unsupported);
    drawMesh(open, 0, Uint32x3(1, 1, 1)); // poisoned, and never ended

    hooks.clearLog();
    auto a = beginCommands(pool), b = beginCommands(pool), c = beginCommands(pool);
    assert(a !is null && b !is null && f.sink.said("reservePool"));
    const reports = f.sink.count;
    record(a);
    assert(endCommands(a) == GpuError.outOfMemory && endCommands(a) == GpuError.outOfMemory);
    record(a);
    assert(endCommands(b) == GpuError.outOfMemory && f.sink.count == reports, "nothing of it is reported");

    GpuError go(CommandBuffer*[] buffers, ulong value = 1, TimelinePoint[] waits = null)
    {
        SubmitDesc desc = { commandBuffers: buffers, waits: waits, completion: TimelinePoint(t, value) };
        return submit(f.device, desc);
    }

    // `c` was not ended, and any of them may be named again.
    foreach (buffers; [[a], [b], [c], [a, b], [a, a], [good, a], [a, good], [a, poisoned]])
        assert(go(buffers) == GpuError.outOfMemory);
    assert(go([poisoned, a]) == GpuError.unsupported && go([good, poisoned, a]) == GpuError.unsupported);

    // A wrong argument comes before either's error, wherever it stands.
    foreach (buffers; [[a], [poisoned], [a, poisoned], [poisoned, a]])
    {
        assert(go(buffers, 0) == GpuError.invalidArgument, "the completion point");
        assert(go(buffers, 1, [TimelinePoint(elsewhere, 7)]) == GpuError.invalidArgument, "a wait nobody signals");
        assert(go(buffers ~ [good, good]) == GpuError.invalidArgument, "named twice");
        assert(go(buffers ~ open) == GpuError.invalidArgument, "not ended, though poisoned");
        SubmitDesc wrongQueue = { commandBuffers: buffers, completion: TimelinePoint(elsewhere, 1) };
        assert(submit(f.device, wrongQueue, 1) == GpuError.invalidArgument, "the queue of its pool");
        SubmitDesc wrongDevice = { commandBuffers: buffers, completion: TimelinePoint(foreign, 1) };
        assert(submit(g.device, wrongDevice) == GpuError.invalidArgument, "the device of its pool");
    }
    assert(hooks.count("QueueSubmit2") == 0);

    // A real buffer's state is looked at before its error.
    foreach (ended; [good, poisoned])
    {
        const before = f.sink.count;
        record(ended);
        assert(f.sink.count == before + 5 && f.sink.said("not recording"));
        assert(endCommands(ended) == GpuError.invalidArgument, "a second end");
    }

    // The point is still free, and room makes the pool's next buffer a real one.
    assert(go([good]) == GpuError.none && waitTimeline(TimelinePoint(t, 1)) == GpuError.none);
    // A wait that lags its timeline is a wrong argument too.
    st(f.device).caps.maxTimelineStep = 100;
    assert(go(null, 101) == GpuError.none && waitIdle(f.device) == GpuError.none);
    SubmitDesc lagging = { commandBuffers: [a], waits: [TimelinePoint(t, 0)], completion: TimelinePoint(t, 102) };
    assert(submit(f.device, lagging) == GpuError.invalidArgument && f.sink.said("behind its timeline"));
    assert(reservePool(pool, 1, 0) == GpuError.none);
    auto next = beginCommands(pool);
    assert(endCommands(next) == GpuError.none && go([next, a], 102) == GpuError.outOfMemory);
    assert(go([next], 102) == GpuError.none && go([next], 103) == GpuError.invalidArgument);
    assert(waitIdle(f.device) == GpuError.none);

    // On a lost device it says what every call says.
    injectLoss(f.device);
    assert(endCommands(a) == GpuError.deviceLost && go([a], 103) == GpuError.deviceLost);
    destroyCommandPool(pool);
    destroyGpuHeap(heap);
    destroyTimeline(t);
    destroyTimeline(elsewhere);
    destroyTimeline(foreign);
    assert(waitIdle(f.device) == GpuError.deviceLost);
}

/// Past a reservation the value is `outOfMemory`, and reserving mends it; the
/// poisoned buffer itself is only discarded (RHG8, RHC11).
@("rhi.vulkan.queue.reservations")
@system unittest
{
    auto f = open(Gpu.lavapipe, desc: DeviceDesc(queueReservation: QueueReservation(1, 1)));
    auto t = createTimeline(f.device);
    auto heap = createGpuHeap(f.device, 64);
    auto pool = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 2, commands: 3));
    auto a = beginCommands(pool), b = beginCommands(pool), c = beginCommands(pool);
    foreach (_; 0 .. 3)
        copyMemory(a, heap.range(0, 8), heap.range(8, 8));
    copyMemory(b, heap.range(0, 8), heap.range(8, 8));
    assert(endCommands(a) == GpuError.none);
    assert(endCommands(b) == GpuError.outOfMemory && f.sink.said("reservePool"));
    auto again = beginCommands(pool);
    const reports = f.sink.count;
    copyMemory(again, heap.range(0, 8), heap.range(8, 8));
    assert(f.sink.count == reports, "what a poisoned buffer drops is not reported");
    assert(endCommands(c) == GpuError.outOfMemory && c !is null && endCommands(again) == GpuError.outOfMemory);

    GpuError run(CommandBuffer*[] buffers, TimelinePoint[] waits = null)
    {
        SubmitDesc desc = { commandBuffers: buffers, waits: waits, completion: TimelinePoint(t, 1) };
        return submit(f.device, desc);
    }

    assert(run([b]) == GpuError.outOfMemory && run([c]) == GpuError.outOfMemory && run([again]) == GpuError.outOfMemory);
    assert(reservePool(pool, 1, 1) == GpuError.none);
    auto d = beginCommands(pool);
    barrier(d, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
    assert(endCommands(d) == GpuError.none);
    assert(run([d, a]) == GpuError.outOfMemory && f.sink.said("reserveQueue"));
    assert(run([a], [TimelinePoint(t, 0), TimelinePoint(t, 0)]) == GpuError.outOfMemory);
    assert(reserveQueue(f.device, 0, QueueReservation(2, 2)) == GpuError.none);
    assert(reserveQueue(f.device, 5, QueueReservation(2, 2)) == GpuError.invalidArgument
        && f.sink.said("reserveQueue: no such queue"));
    SubmitDesc desc = { commandBuffers: [d], completion: TimelinePoint(t, 1) };
    assert(submit(f.device, desc) == GpuError.none && waitTimeline(desc.completion) == GpuError.none);

    // A reset gives everything back.
    assert(resetCommandPool(pool) == GpuError.none);
    foreach (_; 0 .. 3)
        assert(endCommands(beginCommands(pool)) == GpuError.none);
    assert(endCommands(beginCommands(pool)) == GpuError.outOfMemory);
    destroyCommandPool(pool);
    destroyGpuHeap(heap);
    destroyTimeline(t);
}

/// A bad copy, a failed native call and a command the device lacks each poison
/// with their own value, and later commands are dropped.
@("rhi.vulkan.commands.poison")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.events = new Event[256];
    static immutable string[] absent = ["VK_EXT_mesh_shader"];
    hooks.hidden = absent;
    auto f = open(Gpu.lavapipe, hooks);
    auto pool = createCommandPool(f.device);
    auto heap = createGpuHeap(f.device, 64);

    auto a = beginCommands(pool);
    copyMemory(a, heap.range(0, 8), heap.range(8, 16));
    copyMemory(a, heap.range(0, 8), heap.range(8, 8));
    bindPso(a, null);
    assert(hooks.count("CmdCopyMemoryKHR") == 0);
    assert(endCommands(a) == GpuError.invalidArgument, "the first failure's value");
    assert(hooks.count("EndCommandBuffer") == 0, "a poisoned recording is not ended natively");

    auto b = beginCommands(pool);
    drawMesh(b, 0, Uint32x3(1, 1, 1)); // on a device without
    assert(endCommands(b) == GpuError.unsupported && f.sink.said("drawMesh"));
    // ditto where the pool has no room left: a mistake comes first (RHC11)
    auto full = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 1, commands: 0));
    auto last = beginCommands(full);
    drawMesh(last, 0, Uint32x3(1, 1, 1));
    assert(endCommands(last) == GpuError.unsupported);
    destroyCommandPool(full);
    // After its `end` every command is dropped and reported, poisoned or not.
    auto ended = beginCommands(pool);
    assert(endCommands(ended) == GpuError.none);
    hooks.clearLog();
    foreach (buffer; [b, ended])
    {
        auto before = f.sink.count;
        copyMemory(buffer, heap.range(0, 8), heap.range(8, 8));
        copyMemory(buffer, heap.range(0, 8), heap.range(8, 16));
        copyMemory(buffer, heap.range(0, 0), heap.range(8, 0));
        barrier(buffer, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
        dispatch(buffer, 0, Uint32x3(1, 1, 1));
        assert(f.sink.count == before + 5 && f.sink.said("not recording") && hooks.firstCall is null);
        assert(endCommands(buffer) == GpuError.invalidArgument, "a second end");
    }

    hooks.inject("BeginCommandBuffer", VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(endCommands(beginCommands(pool)) == GpuError.outOfMemory);
    hooks.inject("EndCommandBuffer", VK_ERROR_OUT_OF_DEVICE_MEMORY);
    assert(endCommands(beginCommands(pool)) == GpuError.outOfMemory);
    hooks.inject("ResetCommandPool", VK_ERROR_OUT_OF_DEVICE_MEMORY);
    assert(resetCommandPool(pool) == GpuError.outOfMemory && resetCommandPool(pool) == GpuError.none);
    assert(!deviceStatus(f.device).lost);
    hooks.inject("EndCommandBuffer", VK_ERROR_UNKNOWN);
    assert(endCommands(beginCommands(pool)) == GpuError.deviceLost && deviceStatus(f.device).lost);
    destroyGpuHeap(heap);
    destroyCommandPool(pool);
    assert(waitIdle(f.device) == GpuError.deviceLost);
}

// ---------------------------------------------------------------------------
// Loss

/// Everything a test on a lost device needs.
struct Work
{
    Fixture f;
    TestHooks* hooks;
    Timeline* timeline;
    CommandPool* pool;
    GpuHeap heap;
    ulong last;

    static Work make(Gpu gpu = Gpu.lavapipe, void delegate(TestHooks*) setUp = null, string file = __FILE__,
        size_t line = __LINE__)
    {
        auto hooks = new TestHooks;
        hooks.events = new Event[4096];
        if (setUp !is null)
            setUp(hooks);
        auto work = Work(open(gpu, hooks, DeviceDesc.init, file, line), hooks);
        work.timeline = createTimeline(work.f.device);
        work.pool = createCommandPool(work.f.device, CommandPoolDesc(commandBuffers: 64));
        work.heap = createGpuHeap(work.f.device, 256);
        return work;
    }

    Device* device() => f.device;

    TimelinePoint at(ulong value) => TimelinePoint(timeline, value);

    /// Submits a copy that signals the next value.
    GpuError copy() => copy(last + 1);

    GpuError copy(ulong value)
    {
        const error = f.run(pool, at(value), (c) {
            barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
            copyMemory(c, heap.range(0, 64), heap.range(64, 64));
        });
        if (error == GpuError.none)
            last = value;
        return error;
    }

    /// Destroys the objects, in order.
    void destroyAll()
    {
        destroyGpuHeap(heap);
        destroyCommandPool(pool);
        destroyTimeline(timeline);
    }
}

/// After a loss every call says so and none reaches the driver, until
/// `waitIdle` has drained it; then the destroys of before the drain run, in
/// their order (RHQ5 to RHQ8).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.queue.loss." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto w = Work.make(gpu);
        with (w)
        {
            assert(copy() == GpuError.none && waitTimeline(at(1)) == GpuError.none && copy() == GpuError.none);
            auto second = createTimeline(device);
            auto recording = beginCommands(pool), ended = beginCommands(pool);
            assert(endCommands(ended) == GpuError.none);
            injectLoss(device);
            hooks.clearLog();

            ulong value;
            assert(waitTimeline(at(1)) == GpuError.deviceLost, "a point reached before, too");
            assert(queryTimeline(timeline, value) == GpuError.deviceLost);
            SubmitDesc desc = { commandBuffers: [ended], completion: at(3) };
            assert(submit(device, desc) == GpuError.deviceLost);
            barrier(recording, Stage.transfer, Access.none, Stage.transfer, Access.none);
            assert(endCommands(recording) == GpuError.deviceLost);
            assert(endCommands(beginCommands(pool)) == GpuError.deviceLost);
            assert(resetCommandPool(pool) == GpuError.deviceLost);
            assert(reservePool(pool, 1, 1) == GpuError.deviceLost);
            assert(createGpuHeap(device, 64).error == GpuError.deviceLost);
            assert(createTextureHeap(device, 64).error == GpuError.deviceLost);
            assert(createTimeline(device) is null && createCommandPool(device) is null);
            assert(getTextureSizeAlign(device, TextureDesc.init).size == 0);
            assert(deviceGeneration(device) != 0);
            assert(deviceCaps(device).status == DeviceStatus(lost: true));
            destroyGpuHeap(heap);
            destroyTimeline(second);
            assert(reserveQueue(device, 0, QueueReservation(1, 1)) == GpuError.deviceLost);
            assert(hooks.firstCall is null, "a call reached the driver: " ~ hooks.firstCall);

            assert(waitIdle(device) == GpuError.deviceLost);
            assert(deviceStatus(device) == DeviceStatus(lost: true, drained: true));
            string[] names;
            foreach (ref event; hooks.log)
                if (event.isCall)
                    names ~= event.name;
            assert(names == ["DeviceWaitIdle", "DestroyBuffer", "FreeMemory", "DestroySemaphore"]);
            assert(waitIdle(device) == GpuError.deviceLost && !quarantineDevice(device));
            // After the drain a destroy is done at once.
            hooks.clearLog();
            destroyCommandPool(pool);
            destroyTimeline(timeline);
            assert(hooks.count("DestroyCommandPool") == 1 && hooks.count("DestroySemaphore") == 1);
        }
    }

/// Textures go before their heap, on whichever side of the drain each falls.
@("rhi.vulkan.queue.loss.destroyOrder")
@system unittest
{
    foreach (drainAfter; 0 .. 5) // not at all, the last time
    {
        auto w = Work.make();
        with (w)
        {
            TextureDesc desc = { extent: Uint32x3(16, 16, 1), usage: TextureUsage.colorAttachment };
            const needs = getTextureSizeAlign(device, desc);
            auto textures = createTextureHeap(device, needs.size);
            auto texture = createTexture(device, desc, textures, 0);
            auto view = createRenderView(texture);
            assert(texture !is null && view !is null);
            injectLoss(device);
            hooks.clearLog();
            void step(uint n)
            {
                if (n == drainAfter)
                    assert(waitIdle(device) == GpuError.deviceLost);
            }

            step(0);
            destroyRenderView(view);
            step(1);
            destroyTexture(texture);
            step(2);
            destroyTextureHeap(textures);
            if (drainAfter < 3)
                assert(hooks.count("FreeMemory") == 1, "at once after the drain");
            else
                assert(hooks.count("DestroyImageView") + hooks.count("DestroyImage") + hooks.count("FreeMemory") == 0);
            step(3);
            string[] names;
            foreach (ref event; hooks.log)
                if (event.isCall && event.name != "DeviceWaitIdle")
                    names ~= event.name;
            static immutable string[3] order = ["DestroyImageView", "DestroyImage", "FreeMemory"];
            assert(names == order[0 .. drainAfter < 4 ? 3 : 0], text(names));
            destroyAll();
        }
    }
}

/// A native wait that fails establishes nothing and may be tried again; one
/// that never succeeds leads to quarantine, which releases nothing native
/// (RHQ6, RHQ15).
@("rhi.vulkan.queue.waitIdle.fails")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        assert(copy() == GpuError.none);
        hooks.inject("DeviceWaitIdle", VK_ERROR_OUT_OF_HOST_MEMORY, times: 2);
        assert(waitIdle(device) == GpuError.outOfMemory && waitIdle(device) == GpuError.outOfMemory);
        hooks.inject("DeviceWaitIdle", VK_ERROR_UNKNOWN);
        assert(waitIdle(device) == GpuError.driverError && waitIdle(device) == GpuError.none);
        assert(!quarantineDevice(device), "a live device is not quarantined");

        injectLoss(device);
        destroyGpuHeap(heap);
        hooks.clearLog();
        foreach (result; [VK_ERROR_UNKNOWN, VK_ERROR_OUT_OF_DEVICE_MEMORY, VK_ERROR_VALIDATION_FAILED_EXT])
        {
            hooks.inject("DeviceWaitIdle", cast(VkResult) result);
            const expected = result == VK_ERROR_OUT_OF_DEVICE_MEMORY ? GpuError.outOfMemory : GpuError.driverError;
            assert(waitIdle(device) == expected && !deviceStatus(device).drained);
        }
        assert(hooks.count("DestroyBuffer") == 0);
        assert(waitIdle(device) == GpuError.deviceLost && hooks.count("DestroyBuffer") == 1);
        destroyCommandPool(pool);
        destroyTimeline(timeline);
    }
}

/// ditto
@("rhi.vulkan.queue.quarantine")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        assert(copy() == GpuError.none && waitIdle(device) == GpuError.none);
        injectLoss(device);
        destroyGpuHeap(heap);
        hooks.clearLog();
        assert(quarantineDevice(device) && quarantineDevice(device));
        assert(deviceStatus(device) == DeviceStatus(lost: true, quarantined: true));
        assert(waitIdle(device) == GpuError.deviceLost && !deviceStatus(device).drained);
        destroyCommandPool(pool);
        destroyTimeline(timeline);
        f.leaves = true;
        destroyDevice(device);
        assert(hooks.firstCall is null, "nothing native was released or asked");
    }
}

/// A lost device destroyed before its drain is quarantined (RHQ8).
@("rhi.vulkan.queue.loss.destroyUndrained")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        injectLoss(device);
        destroyAll();
        hooks.clearLog();
        f.leaves = true;
        destroyDevice(device);
        assert(hooks.firstCall is null);
    }
}

/// `VK_ERROR_DEVICE_LOST` from any call is a loss, drained by a wait that
/// reports it.
@("rhi.vulkan.queue.loss.native")
@system unittest
{
    static foreach (call; ["GetSemaphoreCounterValue", "WaitSemaphores", "QueueSubmit2", "AllocateMemory",
            "DeviceWaitIdle"])
    {{
        auto w = Work.make();
        with (w)
        {
            assert(copy() == GpuError.none);
            // The wait's own loss proves the drain, so the driver must have drained.
            hooks.inject(call, VK_ERROR_DEVICE_LOST, after: call == "DeviceWaitIdle");
            ulong value;
            static if (call == "GetSemaphoreCounterValue")
                const error = queryTimeline(timeline, value);
            else static if (call == "WaitSemaphores")
                const error = waitTimeline(at(1));
            else static if (call == "QueueSubmit2")
                const error = copy();
            else static if (call == "AllocateMemory")
                const error = createGpuHeap(device, 64).error;
            else
                const error = waitIdle(device);
            assert(error == GpuError.deviceLost && deviceStatus(device).lost, call);
            assert(deviceStatus(device).drained == (call == "DeviceWaitIdle"));
            destroyAll();
            assert(waitIdle(device) == GpuError.deviceLost);
        }
    }}
}

/// Memory failures of a wait and a query are values, and lose nothing.
@("rhi.vulkan.queue.observe.memoryFailure")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        assert(copy() == GpuError.none);
        ulong value;
        hooks.inject("GetSemaphoreCounterValue", VK_ERROR_OUT_OF_HOST_MEMORY);
        assert(queryTimeline(timeline, value) == GpuError.outOfMemory);
        hooks.inject("WaitSemaphores", VK_ERROR_OUT_OF_DEVICE_MEMORY);
        assert(waitTimeline(at(1)) == GpuError.outOfMemory);
        hooks.inject("GetSemaphoreCounterValue", VK_ERROR_OUT_OF_HOST_MEMORY);
        assert(waitTimeline(at(1)) == GpuError.outOfMemory, "the confirmation's own failure");
        hooks.inject("GetSemaphoreCounterValue", VK_ERROR_OUT_OF_HOST_MEMORY);
        assert(waitIdle(device) == GpuError.outOfMemory && !deviceStatus(device).lost);
        assert(waitTimeline(at(1)) == GpuError.none);
        destroyAll();
    }
}

/// A native success that the counter contradicts is a loss, and a counter above
/// all that was handed over is too; the controls are observations (RHB18).
@("rhi.vulkan.queue.observe.contradictions")
@system unittest
{
    enum Call { query, wait, idle }

    foreach (call; EnumMembers!Call)
        foreach (above; [false, true])
            foreach (control; [false, true])
            {
                if (call == Call.query && !above)
                    continue; // a query below is just a value
                auto w = Work.make();
                with (w)
                {
                    assert(copy() == GpuError.none && copy() == GpuError.none);
                    assert(waitIdle(device) == GpuError.none);
                    if (!control)
                    {
                        if (call == Call.wait)
                            hooks.inject("WaitSemaphores", VK_SUCCESS);
                        hooks.injectCounter(above ? 3 : 1);
                    }
                    ulong value;
                    GpuError error;
                    final switch (call)
                    {
                    case Call.query:
                        error = queryTimeline(timeline, value);
                        break;
                    case Call.wait:
                        error = waitTimeline(at(2));
                        break;
                    case Call.idle:
                        error = waitIdle(device);
                    }
                    assert(error == (control ? GpuError.none : GpuError.deviceLost));
                    assert(deviceStatus(device).lost != control);
                    // The wait that found it returned, so the drain is proven.
                    assert(deviceStatus(device).drained == (!control && call == Call.idle));
                    destroyAll();
                    assert(waitIdle(device) == (control ? GpuError.none : GpuError.deviceLost));
                }
            }
}

/// `waitIdle` asks every timeline, whichever contradicts it (RHB18).
@("rhi.vulkan.queue.observe.idleAsksEveryTimeline")
@system unittest
{
    foreach (uint bad; 0 .. 3)
        foreach (above; [false, true])
        {
            auto w = Work.make();
            with (w)
            {
                Timeline*[2] others = [createTimeline(device), createTimeline(device)];
                foreach (t; others)
                {
                    SubmitDesc desc = { completion: TimelinePoint(t, 1) };
                    assert(submit(device, desc) == GpuError.none);
                }
                assert(copy() == GpuError.none && waitIdle(device) == GpuError.none);
                hooks.injectCounter(above ? 2 : 0, skip: bad);
                assert(waitIdle(device) == GpuError.deviceLost && hooks.spent);
                assert(deviceStatus(device) == DeviceStatus(lost: true, drained: true));
                foreach (t; others)
                    destroyTimeline(t);
                destroyAll();
            }
        }
}

/// A live device is destroyed only after the driver says it is idle (RHG4).
@("rhi.vulkan.device.destroyWaits")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        assert(copy() == GpuError.none && waitTimeline(at(1)) == GpuError.none);
        destroyAll();
        hooks.clearLog();
        f.leaves = true;
        destroyDevice(device);
        string[] names;
        foreach (ref event; hooks.log)
            names ~= event.name;
        assert(names == ["DeviceWaitIdle", "DestroyBuffer", "FreeMemory", "DestroyDevice"]);
    }
}

/// A counter of `ulong.max`, as another API's removed device reads, is a loss.
@("rhi.vulkan.queue.observe.allOnes")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        hooks.injectCounter(ulong.max);
        ulong value;
        assert(queryTimeline(timeline, value) == GpuError.deviceLost && value == 0);
        destroyAll();
        cast(void) waitIdle(device);
    }
}

/// A loss ends a wait without limit on another thread, and a destroy waits for
/// that call and not for the GPU (RHQ5, RHQ16).
@("rhi.vulkan.queue.loss.endsAWait")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        shared GpuError result = GpuError.none;
        shared bool returned;
        hooks.arm(Gate.waitReturned);
        auto waiter = new Thread({
            atomicStore(result, waitTimeline(at(9)));
            atomicStore(returned, true);
        }).start();
        hooks.awaitArrival(Gate.waitReturned); // after the driver has returned
        injectLoss(device);
        auto opener = new Thread({
            Thread.sleep(20.msecs);
            assert(!atomicLoad(returned));
            hooks.release(Gate.waitReturned);
        }).start();
        destroyTimeline(timeline);
        // `destroyTimeline` came back, so the waiter has left the timeline.
        waiter.join();
        opener.join();
        assert(atomicLoad(result) == GpuError.deviceLost);
        destroyGpuHeap(heap);
        destroyCommandPool(pool);
        cast(void) waitIdle(device);
    }
}

/// A waiter paused after the driver has returned outlives a failed drain and
/// quarantine, and returns once (RHQ16).
@("rhi.vulkan.queue.loss.pausedWaiter")
@system unittest
{
    foreach (quarantined; [false, true])
    {
        auto w = Work.make();
        with (w)
        {
            shared uint returns;
            shared GpuError result;
            hooks.arm(Gate.waitReturned);
            auto waiter = new Thread({
                atomicStore(result, waitTimeline(at(9)));
                atomicOp!"+="(returns, 1);
            }).start();
            hooks.awaitArrival(Gate.waitReturned);
            injectLoss(device);
            hooks.inject("DeviceWaitIdle", VK_ERROR_UNKNOWN);
            assert(waitIdle(device) == GpuError.driverError && !deviceStatus(device).drained);
            if (quarantined)
                assert(quarantineDevice(device));
            assert(atomicLoad(returns) == 0);
            auto opener = new Thread({
                Thread.sleep(10.msecs);
                hooks.release(Gate.waitReturned);
            }).start();
            destroyAll(); // waits for the waiter to leave its timeline
            waiter.join();
            opener.join();
            assert(atomicLoad(returns) == 1 && atomicLoad(result) == GpuError.deviceLost);
            assert(waitIdle(device) == GpuError.deviceLost);
            assert(deviceStatus(device).drained != quarantined);
        }
    }
}

/// A loss, or a quarantine, on either side of a chosen reading of the mark: a
/// wait ends at the first reading after it, and that reading is on record
/// (RHQ5, RHQ9).
@("rhi.vulkan.queue.loss.atAReading")
@system unittest
{
    foreach (act; [Act.loss, Act.quarantine])
        foreach (before; [false, true])
        {
            auto w = Work.make();
            with (w)
            {
                hooks.actAt(MarkReading.afterSlice, act, before, skip: 1);
                hooks.clearLog();
                assert(waitTimeline(at(1)) == GpuError.deviceLost && hooks.spent);
                // The second slice's reading has it, or the third's.
                const slices = before ? 2 : 3;
                assert(hooks.count("WaitSemaphores") == slices && hooks.count("loss mark") == slices);
                ulong[] read;
                foreach (ref event; hooks.log)
                    if (event.name == "loss mark")
                        read ~= event.handle;
                assert(read == (before ? [0UL, 1] : [0UL, 0, 1]));
                assert(deviceStatus(device) == DeviceStatus(lost: true, quarantined: act == Act.quarantine));
                destroyAll();
                cast(void) waitIdle(device);
            }

            // The mark is read while the lock over the device's lists is held:
            // a counter asked about a pending wait, and a quarantine's own.
            foreach (own; act == Act.loss ? [false, true] : [false])
            {
                auto v = Work.make();
                with (v)
                {
                    st(device).caps.maxTimelineStep = 100;
                    assert(copy(1) == GpuError.none);
                    auto other = createTimeline(device);
                    SubmitDesc waiting = { waits: [at(1)], completion: TimelinePoint(other, 1) };
                    assert(submit(device, waiting) == GpuError.none && waitIdle(device) == GpuError.none);
                    hooks.withhold(other, 1);
                    if (own)
                    {
                        injectLoss(device);
                        hooks.actAt(MarkReading.quarantining, act, before);
                        assert(quarantineDevice(device));
                    }
                    else
                    {
                        // As though the host had not seen it complete: the
                        // record of the waits then asks for its counter.
                        st(other).counter = typeof(st(other).counter).init;
                        st(other).counter.recordHanded(1);
                        hooks.actAt(MarkReading.judging, act, before);
                        assert(copy(61) == GpuError.deviceLost);
                    }
                    assert(hooks.spent);
                    const status = deviceStatus(device);
                    assert(status.lost && status.quarantined == (own || act == Act.quarantine));
                    destroyTimeline(other);
                    destroyAll();
                    cast(void) waitIdle(device);
                }
            }

            // Each other call, by its first reading of the mark or its last.
            void reads(MarkReading reading, scope void delegate(ref Work) call)
            {
                // A quarantined device keeps its native objects for good, some
                // tens of megabytes, so it is asked for once for a reading:
                // admission's is below.
                if (act == Act.quarantine && (!before || reading == MarkReading.admission))
                    return;
                auto v = Work.make();
                assert(v.copy() == GpuError.none && waitIdle(v.device) == GpuError.none);
                v.hooks.clearLog();
                v.hooks.actAt(reading, act, before);
                call(v);
                assert(v.hooks.spent);
                const status = deviceStatus(v.device);
                assert(status.lost && status.quarantined == (act == Act.quarantine));
                v.destroyAll();
                cast(void) waitIdle(v.device);
            }

            // Found before, the loss is what the call reports and the driver is
            // not called; found after, the call goes on as it was admitted.
            with (MarkReading)
            {
                reads(admission, (ref w) {
                    auto made = createTimeline(w.device);
                    assert((made is null) == before && (w.hooks.firstCall is null) == before);
                    destroyTimeline(made);
                });
                reads(admission, (ref w) {
                    auto made = createCommandPool(w.device);
                    assert((made is null) == before && (w.hooks.firstCall is null) == before);
                    destroyCommandPool(made);
                });
                reads(admission, (ref w) {
                    const made = createGpuHeap(w.device, 64);
                    assert(made.error == (before ? GpuError.deviceLost : GpuError.none));
                    destroyGpuHeap(made);
                });
                reads(admission, (ref w) {
                    const made = createTextureHeap(w.device, 64);
                    assert(made.error == (before ? GpuError.deviceLost : GpuError.none));
                    destroyTextureHeap(made);
                });
                reads(admission, (ref w) {
                    const error = reserveQueue(w.device, 0, QueueReservation(4, 4));
                    assert(error == (before ? GpuError.deviceLost : GpuError.none));
                });
                reads(admission, (ref w) {
                    assert(reservePool(w.pool, 1, 1) == (before ? GpuError.deviceLost : GpuError.none));
                });
                reads(admission, (ref w) {
                    assert(resetCommandPool(w.pool) == (before ? GpuError.deviceLost : GpuError.none));
                });
                reads(recording, (ref w) {
                    auto c = beginCommands(w.pool);
                    assert((w.hooks.count("BeginCommandBuffer") == 0) == before);
                    copyMemory(c, w.heap.range(0, 8), w.heap.range(8, 8));
                    assert(w.hooks.count("CmdCopyMemoryKHR") == 0 && endCommands(c) == GpuError.deviceLost);
                });
                reads(releasing, (ref w) {
                    destroyGpuHeap(w.heap);
                    w.heap = GpuHeap.init;
                    assert((w.hooks.count("DestroyBuffer") == 0) == before, "a lost device defers it (RHQ8)");
                });
                reads(idleBegins, (ref w) { assert(waitIdle(w.device) == GpuError.deviceLost); });
                reads(idleEnds, (ref w) {
                    assert(waitIdle(w.device) == GpuError.deviceLost);
                });
                reads(status, (ref w) {
                    assert(deviceStatus(w.device).lost == before);
                });
            }

            // Admission, a submission's second reading, and a counter's judgement.
            static foreach (reading; [MarkReading.admission, MarkReading.beforeNative, MarkReading.judging])
            {{
                auto v = Work.make();
                with (v)
                {
                    assert(copy() == GpuError.none && waitIdle(device) == GpuError.none);
                    hooks.actAt(reading, act, before);
                    hooks.clearLog();
                    ulong value;
                    static if (reading == MarkReading.judging)
                        assert(queryTimeline(timeline, value) == (before ? GpuError.deviceLost : GpuError.none));
                    else
                    {
                        const error = copy();
                        // After the last reading the native call is made.
                        const entered = reading == MarkReading.beforeNative && !before;
                        assert(error == (entered ? GpuError.none : GpuError.deviceLost));
                        assert(hooks.count("QueueSubmit2") == entered);
                    }
                    assert(hooks.spent && deviceStatus(device).lost);
                    destroyAll();
                    cast(void) waitIdle(device);
                }
            }}
        }
}

/// The native timeout is the remaining one, in slices, and never wraps.
@("rhi.vulkan.queue.wait.timeouts")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        Event[] timed(Duration timeout)
        {
            hooks.clearLog();
            assert(waitTimeline(at(1), timeout) == GpuError.timeout);
            Event[] waits;
            foreach (ref event; hooks.log)
                if (event.name == "WaitSemaphores")
                    waits ~= event;
            return waits;
        }

        foreach (timeout; [Duration.zero, -1.seconds, Duration.min])
        {
            const waits = timed(timeout);
            assert(waits.length == 1 && waits[0].nativeTimeout == 0, "a poll");
        }
        const start = MonoTime.currTime;
        const waits = timed(50.msecs);
        assert(MonoTime.currTime - start >= 50.msecs);
        assert(waits.length >= 3);
        foreach (ref const wait; waits)
        {
            assert(wait.nativeTimeout <= 20_000_000 && wait.converted == nativeTimeout(wait.remaining));
            assert(wait.nativeTimeout == (wait.remaining < 20.msecs ? wait.remaining : 20.msecs).total!"nsecs"
                || wait.remaining < Duration.zero);
        }

        assert(waits[0].converted > 20_000_000, "what the slice cut is on record too (RHQ9)");

        // The longest timeout, and one a tick shorter, wait for the point.
        foreach (timeout; [Duration.max, Duration.max - 1.hnsecs, 1.hours])
        {
            assert(copy() == GpuError.none);
            hooks.clearLog();
            assert(waitTimeline(at(last), timeout) == GpuError.none);
            foreach (ref event; hooks.log)
                if (event.name == "WaitSemaphores")
                    assert(event.nativeTimeout == 20_000_000 && event.converted
                        == (timeout == 1.hours ? nativeTimeout(event.remaining) : ulong.max));
        }
        destroyAll();
    }
}
