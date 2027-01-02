/**
What the tests hold, capture and count (RHQ9), and the promises that only show
with it: which lock a native call was made under (RHG3), on which thread a
failure is reported (RHG2), and that recording and submission allocate nothing
(RHG8). L3 as the library recorded it, against the model of
`sparkles.rhi.hazard_test`.
*/
module sparkles.rhi.vulkan.seam_test;

version (unittest):

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;

import sparkles.rhi;
import sparkles.rhi.hazard_test : Command, commandsOf, Job, Model, order, Point, touch;
import sparkles.rhi.vulkan.commands : recordsOf;
import sparkles.rhi.stages : BarrierScope;
import sparkles.rhi.vulkan.convert : accessesOf, stagesOf;
import sparkles.rhi.vulkan.fixture_test : Gpu, open;
import sparkles.rhi.vulkan.flags : VK_ACCESS_2_HOST_READ_BIT, VK_ACCESS_2_TRANSFER_READ_BIT,
    VK_ACCESS_2_TRANSFER_WRITE_BIT, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
    VK_PIPELINE_STAGE_2_HOST_BIT;
import sparkles.rhi.vulkan.hooks : CapturedSubmit, Event, Gate, NativeCommand, NativePoint, semaphoreOf, TestHooks;
import sparkles.rhi.vulkan.queue_test : injectLoss, Work;
import sparkles.rhi.vulkan.state : st;
import sparkles.test_runner.attributes : serial;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

private:

/// What was withheld is seen by no query and satisfies no wait, and is no
/// contradiction.
@("rhi.vulkan.seam.withheldValue")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        assert(copy() == GpuError.none && copy() == GpuError.none);
        hooks.withhold(timeline, 2);
        assert(waitTimeline(at(1), 10.seconds) == GpuError.none);
        ulong value;
        assert(queryTimeline(timeline, value) == GpuError.none && value == 1);
        assert(waitTimeline(at(2), 50.msecs) == GpuError.timeout && !deviceStatus(device).lost);
        hooks.letThrough(timeline);
        assert(waitTimeline(at(2), 10.seconds) == GpuError.none);
        destroyAll();
    }
}

/// A taken submission does everything but the native call: it is checked,
/// counted against the reservation and accepted, and its point is reached when
/// the test says so, while the `submit` is held too.
@("rhi.vulkan.seam.capturedSubmit")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        assert(copy() == GpuError.none && waitIdle(device) == GpuError.none);
        hooks.captureSubmits = true;
        hooks.clearLog();
        assert(copy(1) == GpuError.invalidArgument, "still checked");
        assert(copy(2) == GpuError.none && hooks.submitCount == 1 && hooks.count("QueueSubmit2") == 0);
        const taken = hooks.submits[0];
        assert(taken.queue is st(device).queues[0].handle && taken.bufferCount == 1 && taken.waitCount == 0);
        assert(taken.signals[0 .. taken.signalCount]
            == [NativePoint(semaphoreOf(timeline), 2, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT)]);
        ulong value;
        assert(queryTimeline(timeline, value) == GpuError.none && value == 1);
        assert(waitTimeline(at(2), Duration.zero) == GpuError.timeout);
        hooks.reach(timeline, 2);
        assert(waitTimeline(at(2)) == GpuError.none && waitIdle(device) == GpuError.none);

        hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY);
        assert(copy(3) == GpuError.outOfMemory && hooks.submitCount == 1, "a rejected one is not taken");

        // Reached while the `submit` is held after the call it replaces.
        hooks.arm(Gate.submitReturned);
        shared GpuError got;
        auto submitter = new Thread({ atomicStore(got, copy(3)); }).start();
        hooks.awaitArrival(Gate.submitReturned);
        hooks.reach(timeline, 3);
        assert(waitTimeline(at(3)) == GpuError.none);
        hooks.release(Gate.submitReturned);
        submitter.join();
        assert(atomicLoad(got) == GpuError.none);
        destroyAll();
    }
}

/// Recording, resets and destructions are taken as well; the destructions run
/// with the device's own.
@("rhi.vulkan.seam.capturedRecording")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        hooks.captureRecording = hooks.captureSubmits = hooks.captureDestruction = true;
        assert(copy() == GpuError.none);
        hooks.reach(timeline, 1);
        assert(waitTimeline(at(1)) == GpuError.none && resetCommandPool(pool) == GpuError.none);
        hooks.clearLog();
        destroyAll();
        assert(hooks.count("captured destruction") == 3);
        assert(hooks.count("DestroyBuffer") + hooks.count("DestroyCommandPool") + hooks.count("DestroySemaphore") == 0);
        f.leaves = true;
        destroyDevice(device);
        string[] order;
        foreach (ref event; hooks.log)
            if (event.name.length > 7 && event.name[0 .. 7] == "Destroy" || event.name == "FreeMemory")
                order ~= event.name;
        // The last buffer is the device's own.
        assert(order == ["DestroyBuffer", "FreeMemory", "DestroyCommandPool", "DestroySemaphore", "DestroyBuffer",
            "FreeMemory", "DestroyDevice"]);
    }
}

/// Several threads submit to a serialized queue zero: every native submission
/// is made between its own thread's taking and release of the lock (RHG3).
@("rhi.vulkan.seam.queueZerosLock")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.serializeQueueZero = true;
    hooks.events = new Event[65_536];
    auto f = open(Gpu.lavapipe, hooks);
    enum uint count = 4, each = 25;
    shared uint wrong;
    Thread[count] threads;
    void start(size_t i)
    {
        threads[i] = new Thread({
            auto timeline = createTimeline(f.device);
            foreach (ulong v; 1 .. each + 1)
            {
                SubmitDesc desc = { completion: TimelinePoint(timeline, v) };
                atomicOp!"+="(wrong, submit(f.device, desc) != GpuError.none);
            }
            atomicOp!"+="(wrong, waitTimeline(TimelinePoint(timeline, each), 10.seconds) != GpuError.none);
            destroyTimeline(timeline);
        }).start();
    }

    foreach (i; 0 .. count)
        start(i);
    foreach (t; threads)
        t.join();
    assert(atomicLoad(wrong) == 0);
    const queue = cast(ulong) st(f.device).queues[0].handle;
    size_t holder, locks, submissions, published;
    foreach (ref event; hooks.log)
        switch (event.name)
        {
        case "attempt":
            assert(event.deadline == MonoTime.max && event.clock != MonoTime.zero, "it waits without a limit");
            break;
        case "lock":
            if (event.handle != queue)
                break;
            assert(holder == 0);
            holder = event.thread;
            ++locks;
            break;
        case "unlock":
            if (event.handle != queue)
                break;
            assert(holder == event.thread);
            holder = 0;
            break;
        case "QueueSubmit2":
            assert(holder == event.thread, "a submission outside the lock");
            ++submissions;
            break;
        case "publish":
            assert(holder == event.thread, "an outcome published outside the lock");
            ++published;
            break;
        default:
        }
    // Once each: the lock is not let go between the call and its outcome.
    assert(submissions == count * each && locks == submissions && published == submissions && holder == 0);

    // Queues that one thread uses take no lock.
    auto plain = Work.make();
    plain.hooks.clearLog();
    assert(plain.copy() == GpuError.none && waitIdle(plain.device) == GpuError.none && plain.hooks.count("lock") == 0);
    plain.destroyAll();
}

/// The queue's lock is held until the outcome is published: a second thread's
/// attempt is still one when the native call has returned (RHG3).
@("rhi.vulkan.seam.lockedToThePublication")
@system unittest
{
    auto w = Work.make(Gpu.lavapipe, (TestHooks* hooks) { hooks.serializeQueueZero = true; });
    with (w)
    {
        auto other = createTimeline(device);
        hooks.clearLog();
        hooks.arm(Gate.submitReturned);
        auto first = new Thread({ assert(copy(1) == GpuError.none); }).start();
        hooks.awaitArrival(Gate.submitReturned);
        auto second = new Thread({
            SubmitDesc desc = { completion: TimelinePoint(other, 1) };
            assert(submit(device, desc) == GpuError.none);
        }).start();
        while (hooks.count("attempt") < 2)
            Thread.yield();
        Thread.sleep(10.msecs);
        const locks = hooks.count("lock"), unlocks = hooks.count("unlock");
        hooks.release(Gate.submitReturned);
        first.join();
        second.join();
        assert(locks == 1 && unlocks == 0);
        string[] order;
        foreach (ref event; hooks.log)
            if (event.name == "publish" || event.name == "lock" || event.name == "unlock" || event.name == "QueueSubmit2")
                order ~= event.name;
        const one = ["lock", "QueueSubmit2", "publish", "unlock"];
        assert(order == one ~ one);
        assert(waitIdle(device) == GpuError.none);
        destroyTimeline(other);
        destroyAll();
    }
}

/// The callback runs on the thread whose call failed, before the call returns
/// (RHG2).
@("rhi.vulkan.seam.diagnosticThread")
@system unittest
{
    static struct Heard
    {
        shared uint count;
        size_t thread;
        size_t length;

        static size_t self() nothrow @nogc
        {
            static ubyte here;
            return cast(size_t) &here;
        }

        static void hear(void* context, scope const(char)[] message) nothrow @nogc
        {
            auto heard = cast(Heard*) context;
            heard.thread = self;
            heard.length = message.length;
            atomicOp!"+="(heard.count, 1);
        }
    }

    auto w = Work.make();
    with (w)
    {
        auto old = f.sink;
        Heard heard;
        setDiagnostics(device, Diagnostics(&Heard.hear, &heard));
        size_t failing;
        uint before, after;
        auto thread = new Thread({
            failing = Heard.self;
            before = atomicLoad(heard.count);
            SubmitDesc desc = { completion: TimelinePoint(timeline, 0) };
            assert(submit(device, desc) == GpuError.invalidArgument);
            after = atomicLoad(heard.count);
        }).start();
        thread.join();
        assert(before == 0 && after == 1 && heard.thread == failing && heard.length != 0);
        assert(failing != Heard.self);
        setDiagnostics(device, old.diagnostics);
        destroyAll();
    }
}

/// A callback that calls the library is caught before the call does anything
/// (RHG2): what takes a lock or counts itself in, a command, and a refusal
/// that would call it again.
@("rhi.vulkan.seam.reentry")
@system unittest
{
    import core.exception : AssertError;

    static struct Back
    {
        Device* device;
        Timeline* timeline;
        CommandBuffer* open;
        void function(ref Back) nothrow @nogc call;
        uint heard, caught;

        static void hear(void* context, scope const(char)[]) nothrow @nogc
        {
            auto back = cast(Back*) context;
            ++back.heard;
            try
                back.call(*back);
            catch (AssertError)
                ++back.caught;
        }
    }

    debug {}
    else
        skipTest("the check is a debug one");
    auto w = Work.make();
    with (w)
    {
        auto old = f.sink;
        auto open = beginCommands(pool);
        static immutable void function(ref Back) nothrow @nogc[5] calls = [
            (ref b) { ulong v; cast(void) queryTimeline(b.timeline, v); },
            (ref b) { SubmitDesc desc; cast(void) submit(b.device, desc); },
            (ref b) { cast(void) createTimeline(b.device); },
            (ref b) { barrier(b.open, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead); },
            (ref b) { cast(void) createGpuHeap(b.device, 64); },
        ];
        hooks.clearLog();
        foreach (i, call; calls)
        {
            Back back = { device, timeline, open, call };
            setDiagnostics(device, Diagnostics(&Back.hear, &back));
            SubmitDesc wrong = { completion: TimelinePoint(timeline, 0) };
            assert(submit(device, wrong) == GpuError.invalidArgument);
            setDiagnostics(device, old.diagnostics);
            import std.conv : text;
            assert(back.heard == 1 && back.caught == 1, text(i, ": ", back.heard, " ", back.caught));
        }
        assert(hooks.count("CreateSemaphore") == 0 && hooks.count("CmdPipelineBarrier2") == 0
            && hooks.count("CreateBuffer") == 0);
        // The device works on, and a callback that keeps to itself is heard.
        assert(endCommands(open) == GpuError.none && copy == GpuError.none && waitIdle(device) == GpuError.none);
        destroyAll();
    }
}

/// Threads record and submit from pools of their own while others make,
/// resolve and destroy objects; the layers' thread checks stay silent (RHG3).
@("rhi.vulkan.seam.concurrentUse")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.serializeQueueZero = true;
    auto f = open(Gpu.lavapipe, hooks);
    auto live = createGpuHeap(f.device, 4096);
    shared uint wrong;
    Thread[] threads;
    foreach (_; 0 .. 3)
        threads ~= new Thread({
            auto pool = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 40));
            auto timeline = createTimeline(f.device);
            auto heap = createGpuHeap(f.device, 128);
            foreach (ulong v; 1 .. 40)
            {
                auto c = beginCommands(pool);
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
                copyMemory(c, heap.range(0, 64), heap.range(64, 64));
                atomicOp!"+="(wrong, endCommands(c) != GpuError.none);
                SubmitDesc desc = { commandBuffers: [c], completion: TimelinePoint(timeline, v) };
                atomicOp!"+="(wrong, submit(f.device, desc) != GpuError.none);
            }
            atomicOp!"+="(wrong, waitTimeline(TimelinePoint(timeline, 39), 20.seconds) != GpuError.none);
            destroyTimeline(timeline);
            destroyCommandPool(pool);
            destroyGpuHeap(heap);
        }).start();
    foreach (_; 0 .. 2)
        threads ~= new Thread({
            foreach (i; 0 .. 60)
            {
                auto heap = createGpuHeap(f.device, 4096);
                auto timeline = createTimeline(f.device);
                ulong value;
                atomicOp!"+="(wrong, queryTimeline(timeline, value) != GpuError.none);
                atomicOp!"+="(wrong, live.range(i * 8, 8).address != live.address + i * 8);
                destroyTimeline(timeline);
                destroyGpuHeap(heap);
            }
        }).start();
    foreach (t; threads)
        t.join();
    assert(atomicLoad(wrong) == 0);
    destroyGpuHeap(live);
}

/// Recording, submitting, observing, retiring and collecting ask the C heap for
/// nothing; the attributes forbid the collector (RHG8).
@("rhi.vulkan.seam.noAllocation")
@system unittest
{
    import sparkles.rhi.host : allocations;

    auto w = Work.make();
    with (w)
    {
        RetireQueue queue;
        queue.clock.device = device;
        assert(queue.reserve(4));
        static void nothing(void*) nothrow @nogc {}
        const before = allocations;
        foreach (ulong v; 1 .. 20)
        {
            assert(copy(v) == GpuError.none && queue.retire(at(v), Release(&nothing)));
            assert(queue.join(at(v)) == GpuError.none);
        }
        assert(resetCommandPool(pool) == GpuError.none && copy(20) == GpuError.none);
        assert(waitIdle(device) == GpuError.none && allocations == before);
        assert(reservePool(pool, 1, 1) == GpuError.none && allocations > before, "the count counts");
        destroyAll();
    }
}

// ---------------------------------------------------------------------------
// L3 as recorded

/// The contract's stages and kinds a native barrier's side covers, which the
/// forward tables give one at a time.
package(sparkles.rhi) Command contractOf(ref const NativeCommand native)
{
    static Stage stages(ulong mask)
    {
        Stage found;
        foreach (i; 0 .. 11)
        {
            const stage = cast(Stage)(1 << i);
            const bits = stagesOf(BarrierScope(stage, Access.none));
            if (bits != 0 && (mask & bits) == bits)
                found |= stage;
        }
        return found;
    }

    static Access accesses(ulong mask)
    {
        Access found;
        foreach (i; 0 .. 12)
        {
            const access = cast(Access)(1 << i);
            const bits = accessesOf(BarrierScope(Stage.none, access));
            if (bits != 0 && (mask & bits) == bits)
                found |= access;
        }
        return found;
    }

    return order(stages(native.sourceStages), accesses(native.sourceAccesses), stages(native.destinationStages),
        accesses(native.destinationAccesses));
}

/// A taken submission as the model takes it, made of what the driver would have
/// been given and of nothing the program said. A wait or a signal whose stage
/// mask leaves a stage out orders less than the contract's (RHB1), and fails.
Job jobOf(Device* device, ref const CapturedSubmit taken, Timeline*[] timelines)
{
    Point pointOf(ref const NativePoint point)
    {
        assert(point.stages == VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT, "a semaphore's scope is not every command (RHB1)");
        foreach (i, timeline; timelines)
            if (semaphoreOf(timeline) is point.semaphore)
                return Point(cast(uint) i, point.value);
        assert(0);
    }

    Job job;
    while (st(device).queues[job.queue].handle !is taken.queue)
        ++job.queue;
    assert(taken.signalCount == 1);
    job.completion = pointOf(taken.signals[0]);
    foreach (ref wait; taken.waits[0 .. taken.waitCount])
        job.waits ~= pointOf(wait);
    foreach (buffer; taken.buffers[0 .. taken.bufferCount])
    {
        Command[] commands;
        foreach (ref command; st(device).hooks.commands.all)
            if (command.buffer is buffer)
                switch (command.kind)
                {
                default:
                    assert(0, "the traces of oracle 23 use memory alone");
                case NativeCommand.Kind.begin:
                    commands = null;
                    break;
                case NativeCommand.Kind.barrier:
                    commands ~= contractOf(command);
                    break;
                case NativeCommand.Kind.copyMemory:
                    commands ~= touch(command.source, Stage.transfer, Access.transferRead);
                    commands ~= touch(command.destination, Stage.transfer, Access.transferWrite);
                }
        job.commands ~= commands;
    }
    return job;
}

/// A barrier and a copy reach the driver as the contract's tables say, and agree
/// with the record the debug mode will read (RHB2, RHV3).
@("rhi.vulkan.trace.recording")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.captureRecording = hooks.recordAccesses = true;
    hooks.commands.items = new NativeCommand[16];
    auto w = Work(open(Gpu.lavapipe, hooks), hooks);
    w.pool = createCommandPool(w.device);
    w.heap = createGpuHeap(w.device, 256);
    auto c = beginCommands(w.pool);
    barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead | Access.transferWrite);
    copyMemory(c, w.heap.range(0, 64), w.heap.range(64, 64));
    barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
    barrier(c, Stage.compute, Access.shaderWrite, Stage.indirect, Access.indirectRead);
    assert(endCommands(c) == GpuError.none);

    const native = hooks.commands.all;
    alias Kind = NativeCommand.Kind;
    auto handle = st(c).handle;
    enum ulong write = VK_ACCESS_2_TRANSFER_WRITE_BIT, all = VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT;
    assert(native.length == 5 && native[0] == NativeCommand(handle,
        flags: VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
    assert(native[1] == NativeCommand(handle, Kind.barrier, all, write, all, VK_ACCESS_2_TRANSFER_READ_BIT | write));
    assert(native[2].kind == Kind.copyMemory && native[2].source == w.heap.range(64, 64)
        && native[2].destination == w.heap.range(0, 64));
    assert(native[3] == NativeCommand(handle, Kind.barrier, all, write, VK_PIPELINE_STAGE_2_HOST_BIT,
        VK_ACCESS_2_HOST_READ_BIT));

    Command[] recorded, given;
    foreach (ref record; recordsOf(c))
        recorded ~= commandsOf(record);
    foreach (ref command; native[1 .. $])
        given ~= command.kind == Kind.barrier ? [contractOf(command)]
            : [touch(command.source, Stage.transfer, Access.transferRead),
                touch(command.destination, Stage.transfer, Access.transferWrite)];
    assert(recorded == given);
    destroyGpuHeap(w.heap);
    destroyCommandPool(w.pool);
}

/// L3's variants through the library, taken before the native call, so no
/// broken one reaches a driver: the model finds a race in exactly those without
/// the wait, a retry after a rejection and a W2 made while W1's `submit` is held
/// included.
@("rhi.vulkan.trace.L3")
@system unittest
{
    enum Variant { plain, rejectedOnce, whileHeld }

    foreach (variant; [Variant.plain, Variant.rejectedOnce, Variant.whileHeld])
        foreach (waits; [false, true])
        {
            auto hooks = new TestHooks;
            hooks.captureSubmits = hooks.captureRecording = true;
            hooks.commands.items = new NativeCommand[32];
            auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1));
            Timeline*[2] t = [createTimeline(f.device, 0), createTimeline(f.device, 1)];
            CommandPool*[2] pools = [createCommandPool(f.device), createCommandPool(f.device, CommandPoolDesc(queue: 1))];
            auto source = createGpuHeap(f.device, 256);
            auto x = createGpuHeap(f.device, 256, MemoryType.gpuOnly);

            GpuError write(uint q, scope const(TimelinePoint)[] points = null)
                => f.run(pools[q], TimelinePoint(t[q], 1), (c) => copyMemory(c, x.range, source.range), q, points);

            auto first = [TimelinePoint(t[0], 1)];
            GpuError second() => write(1, waits ? first : null);

            if (variant == Variant.whileHeld)
            {
                // Another thread sees W1's point and submits W2 before W1's
                // call has returned.
                hooks.arm(Gate.submitReturned);
                shared GpuError got;
                auto submitter = new Thread({ atomicStore(got, write(0)); }).start();
                hooks.awaitArrival(Gate.submitReturned);
                hooks.reach(t[0], 1);
                assert(waitTimeline(first[0]) == GpuError.none);
                assert(second() == GpuError.none);
                hooks.release(Gate.submitReturned);
                submitter.join();
                assert(atomicLoad(got) == GpuError.none);
            }
            else
            {
                assert(write(0) == GpuError.none);
                hooks.reach(t[0], 1);
                assert(waitTimeline(first[0]) == GpuError.none, "the CPU has seen W1");
                if (variant == Variant.rejectedOnce)
                {
                    hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY);
                    assert(second() == GpuError.outOfMemory);
                }
                assert(second() == GpuError.none);
            }

            assert(hooks.submitCount == 2 && hooks.count("QueueSubmit2") == 0);
            Model model;
            assert(model.submit(jobOf(f.device, hooks.submits[0], t[])) == 0);
            assert(model.submit(jobOf(f.device, hooks.submits[1], t[])) == (waits ? 0 : 1));

            hooks.reach(t[1], 1);
            assert(waitIdle(f.device) == GpuError.none);
            foreach (q; 0 .. 2)
            {
                destroyCommandPool(pools[q]);
                destroyTimeline(t[q]);
            }
            destroyGpuHeap(source);
            destroyGpuHeap(x);
        }
}
