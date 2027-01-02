/**
The submission half of F1 on a driver
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracle 23; oracle 10's
submission failures; oracle 12's two queues): each native result, crossed with
where a loss is observed and with a cancellation, and the observations that
race a submission.

`sparkles.rhi.observation_test` explores the same rules on a model. Here the
hooks hold a real `submit` at a gate while another thread acts.
*/
module sparkles.rhi.vulkan.outcome_test;

version (unittest):

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;
import core.time : Duration, msecs, seconds;
import std.conv : to;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu, open;
import sparkles.rhi.vulkan.hooks : Event, Gate, TestHooks;
import sparkles.rhi.vulkan.queue_test : injectLoss, Work;
import sparkles.rhi.vulkan.state : st;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

private:

/// Every kind of result `vkQueueSubmit2` can give.
immutable VkResult[] results = [VK_SUCCESS, VK_ERROR_OUT_OF_HOST_MEMORY, VK_ERROR_OUT_OF_DEVICE_MEMORY,
    VK_ERROR_DEVICE_LOST, VK_ERROR_UNKNOWN, VK_ERROR_VALIDATION_FAILED_EXT];

bool isMemory(VkResult r) => r == VK_ERROR_OUT_OF_HOST_MEMORY || r == VK_ERROR_OUT_OF_DEVICE_MEMORY;

/// Where another thread observes the loss.
enum Loss
{
    none,
    beforeNotEntered, /// After the reservations; the native call is not made.
    beforeEntered, /// The same, but the call is already committed to the driver.
    during, /// While the driver has it.
}

/// A job of the program: admission it may close, and a release per accepted
/// submission. The library knows nothing of it.
struct Job
{
    RetireQueue queue;
    bool closed;
    uint ran;

    static void count(void* p) nothrow @nogc { ++*cast(uint*) p; }
}

/// Each native result in each column gives the one outcome RHQ14 and RHQ16
/// name, with and without a cancellation while the call is in progress, and
/// the join after it runs exactly what the outcome owes.
@("rhi.vulkan.outcome.matrix")
@system unittest
{
    foreach (loss; EnumMembers!Loss)
        foreach (result; results)
            foreach (cancelled; [false, true])
            {
                const what = text(loss, " ", cast(int) result, cancelled ? " cancelled" : "");
                auto w = Work.make();
                Job job;
                job.queue.clock.device = w.device;
                assert(job.queue.reserve(4));
                with (w)
                {
                    if (result != VK_SUCCESS)
                        hooks.inject("QueueSubmit2", result);
                    const gate = loss == Loss.beforeNotEntered ? Gate.submitReserved
                        : loss == Loss.beforeEntered ? Gate.submitEntering : Gate.submitReturned;
                    hooks.arm(gate);
                    hooks.clearLog();
                    shared GpuError got;
                    auto submitter = new Thread({ atomicStore(got, copy(1)); }).start();
                    hooks.awaitArrival(gate);
                    if (cancelled)
                        job.closed = true; // no new submission from here on
                    if (loss != Loss.none)
                        injectLoss(device);
                    hooks.release(gate);
                    submitter.join();

                    const outcome = atomicLoad(got);
                    const entered = loss != Loss.beforeNotEntered;
                    assert(hooks.count("QueueSubmit2") == entered, what);
                    const expected = !entered ? GpuError.deviceLost
                        : result == VK_SUCCESS ? GpuError.none
                        : isMemory(result) ? GpuError.outOfMemory : GpuError.deviceLost;
                    assert(outcome == expected, what ~ ": " ~ outcome.to!string);
                    const lost = loss != Loss.none || expected == GpuError.deviceLost;
                    assert(deviceStatus(device).lost == lost, what);

                    // A rejection consumed nothing: its value and buffer serve again.
                    const again = outcome == GpuError.outOfMemory && !lost && !job.closed;
                    assert(!again || copy(1) == GpuError.none, what);
                    const uint owed = again || outcome != GpuError.outOfMemory;
                    const release = Release(&Job.count, null, &job.ran);
                    // After the loss the release stays the program's, until the drain (RHQ10).
                    const kept = owed && lost;
                    if (owed)
                        assert(job.queue.retire(at(1), release) == !lost, what);
                    if (owed)
                        assert(job.queue.join(at(1)) == (lost ? GpuError.deviceLost : GpuError.none), what);
                    assert(job.ran == (lost ? 0 : owed), what);
                    assert(waitIdle(device) == (lost ? GpuError.deviceLost : GpuError.none), what);
                    job.queue.releaseAfterDrain();
                    if (kept)
                        release.complete(cast(void*) release.context);
                    assert(job.ran == owed && job.queue.length == 0, what);
                    destroyAll();
                }
            }
}

/// A rejected submission's very buffer is submitted again, and its commands
/// then run once.
@("rhi.vulkan.outcome.rejectedServesAgain")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        heap.cpu[0 .. 64] = 0;
        heap.cpu[64 .. 128] = 7;
        auto c = beginCommands(pool);
        copyMemory(c, heap.range(0, 64), heap.range(64, 64));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        assert(endCommands(c) == GpuError.none);
        SubmitDesc desc = { commandBuffers: [c], completion: at(5) };
        foreach (result; [VK_ERROR_OUT_OF_HOST_MEMORY, VK_ERROR_OUT_OF_DEVICE_MEMORY])
        {
            hooks.inject("QueueSubmit2", result);
            assert(submit(device, desc) == GpuError.outOfMemory);
            assert(f.sink.said("out of memory"));
            ulong value;
            assert(queryTimeline(timeline, value) == GpuError.none && value == 0 && heap.cpu[0] == 0);
        }
        desc.completion.value = 3; // a smaller value serves too
        assert(submit(device, desc) == GpuError.none && waitTimeline(at(3)) == GpuError.none);
        assert(heap.cpu[0] == 7);
        destroyAll();
    }
}

/// A loss before the reservations: one that then fails is a rejection, and one
/// that succeeds leaves the submission uncertain, without the native call.
@("rhi.vulkan.outcome.lossBeforeReservation")
@system unittest
{
    foreach (fits; [false, true])
    {
        auto w = Work.make();
        with (w)
        {
            assert(reserveQueue(device, 0, QueueReservation(fits ? 1 : 0, 0)) == GpuError.none);
            hooks.arm(Gate.submitAdmitted);
            shared GpuError got;
            auto submitter = new Thread({ atomicStore(got, copy(1)); }).start();
            hooks.awaitArrival(Gate.submitAdmitted);
            injectLoss(device);
            hooks.release(Gate.submitAdmitted);
            submitter.join();
            assert(atomicLoad(got) == (fits ? GpuError.deviceLost : GpuError.outOfMemory));
            assert(hooks.count("QueueSubmit2") == 0);
            destroyAll();
            cast(void) waitIdle(device);
        }
    }
}

/// A point another thread found reached while the `submit` is still in the
/// driver makes it accepted, whatever the driver then returns (RHI-D62).
@("rhi.vulkan.outcome.observedInProgress")
@system unittest
{
    enum After { success, memory, unmapped, lost, lossAfterReturn }

    foreach (after; EnumMembers!After)
    {
        auto w = Work.make();
        with (w)
        {
            // The work runs; only the call's result is replaced.
            if (after == After.memory)
                hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_DEVICE_MEMORY, after: true);
            else if (after == After.unmapped)
                hooks.inject("QueueSubmit2", VK_ERROR_UNKNOWN, after: true);
            else if (after == After.lost)
                hooks.inject("QueueSubmit2", VK_ERROR_DEVICE_LOST, after: true);
            hooks.arm(Gate.submitReturned);
            shared GpuError got;
            auto submitter = new Thread({ atomicStore(got, copy(1)); }).start();
            hooks.awaitArrival(Gate.submitReturned);
            assert(waitTimeline(at(1), 10.seconds) == GpuError.none);
            ulong value;
            assert(queryTimeline(timeline, value) == GpuError.none && value == 1);
            if (after == After.lossAfterReturn)
                injectLoss(device);
            const calls = hooks.count("GetSemaphoreCounterValue");
            hooks.release(Gate.submitReturned);
            submitter.join();
            assert(atomicLoad(got) == GpuError.none, after.to!string);
            assert(deviceStatus(device).lost == (after != After.success), after.to!string);
            // The comparison asked the host's maximum and not the driver.
            assert(hooks.count("GetSemaphoreCounterValue") == calls);
            destroyAll();
            cast(void) waitIdle(device);
        }
    }
}

/// A counter above all that was handed over, read while the submission fails
/// for memory, makes nothing accepted (RHI-D85).
@("rhi.vulkan.outcome.rejectedReading")
@system unittest
{
    static foreach (gate; [Gate.submitReserved, Gate.submitEntering, Gate.submitReturned])
    {{
        auto w = Work.make();
        with (w)
        {
            hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY);
            hooks.arm(gate);
            shared GpuError got;
            auto submitter = new Thread({ atomicStore(got, copy(1)); }).start();
            hooks.awaitArrival(gate);
            hooks.injectCounter(ulong.max);
            ulong value;
            assert(queryTimeline(timeline, value) == GpuError.deviceLost);
            hooks.release(gate);
            submitter.join();
            assert(atomicLoad(got) == (gate == Gate.submitReserved ? GpuError.deviceLost : GpuError.outOfMemory));
            destroyAll();
            cast(void) waitIdle(device);
        }
    }}
}

/// A native wait that succeeds below its point is no observation: wherever it
/// falls in a racing `submit`, it loses the device, runs no release and makes
/// no submission accepted (RHB18, RHI-D81).
@("rhi.vulkan.outcome.contradictedWait")
@system unittest
{
    static foreach (gate; [Gate.submitReserved, Gate.submitEntering, Gate.submitReturned])
        foreach (fails; [false, true])
        {
            auto w = Work.make();
            RetireQueue queue;
            uint ran;
            with (w)
            {
                queue.clock.device = device;
                assert(queue.reserve(1));
                if (fails)
                    hooks.inject("QueueSubmit2", VK_ERROR_UNKNOWN);
                hooks.arm(gate);
                shared GpuError got;
                auto submitter = new Thread({ atomicStore(got, copy(1)); }).start();
                hooks.awaitArrival(gate);
                hooks.inject("WaitSemaphores", VK_SUCCESS);
                hooks.injectCounter(0);
                assert(queue.retire(at(1), Release(&Job.count, null, &ran)));
                assert(queue.join(at(1)) == GpuError.deviceLost && ran == 0);
                hooks.release(gate);
                submitter.join();
                const accepted = gate != Gate.submitReserved && !fails;
                assert(atomicLoad(got) == (accepted ? GpuError.none : GpuError.deviceLost));
                assert(waitIdle(device) == GpuError.deviceLost);
                queue.releaseAfterDrain();
                assert(ran == 1);
                destroyAll();
            }
        }
}

/// An uncertain submission's point counts as committed: a submission admitted
/// before the loss may wait for it, and may not signal it again (RHQ14).
@("rhi.vulkan.outcome.uncertainIsCommitted")
@system unittest
{
    foreach (waits; [false, true])
    {
        auto w = Work.make(Gpu.lavapipe, (TestHooks* hooks) { hooks.serializeQueueZero = true; });
        with (w)
        {
            auto other = createTimeline(device);
            hooks.arm(Gate.submitAdmitted);
            shared GpuError got;
            auto submitter = new Thread({
                auto point = [at(1)];
                SubmitDesc desc = { waits: waits ? point : null, completion: waits ? TimelinePoint(other, 1) : at(1) };
                atomicStore(got, submit(device, desc));
            }).start();
            hooks.awaitArrival(Gate.submitAdmitted);
            hooks.inject("QueueSubmit2", VK_ERROR_UNKNOWN);
            assert(copy(1) == GpuError.deviceLost);
            hooks.release(Gate.submitAdmitted);
            submitter.join();
            assert(atomicLoad(got) == (waits ? GpuError.deviceLost : GpuError.invalidArgument));
            assert(hooks.count("QueueSubmit2") == 1);
            destroyTimeline(other);
            destroyAll();
            cast(void) waitIdle(device);
        }
    }
}

/// The value is on record before the driver has it: a counter that shows it
/// while the call is being entered is within the bound (RHB18).
@("rhi.vulkan.outcome.handedBeforeTheCall")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        hooks.captureSubmits = true;
        hooks.arm(Gate.submitEntering);
        auto submitter = new Thread({ assert(copy(1) == GpuError.none); }).start();
        hooks.awaitArrival(Gate.submitEntering);
        const handed = st(timeline).counter.greatestHanded;
        hooks.injectCounter(1);
        ulong value;
        const error = queryTimeline(timeline, value);
        hooks.release(Gate.submitEntering);
        submitter.join();
        assert(handed == 1 && error == GpuError.none && value == 1 && !deviceStatus(device).lost);
        hooks.reach(timeline, 1);
        destroyAll();
    }
}

/// A `submit` in progress when the loss is observed publishes its outcome
/// before the destruction of its timeline or its pool goes on (RHQ16).
@("rhi.vulkan.outcome.destroyWaitsForTheSubmit")
@system unittest
{
    foreach (destroysPool; [false, true])
    {
        auto w = Work.make();
        with (w)
        {
            hooks.arm(Gate.submitReturned);
            shared GpuError got;
            shared bool published, early;
            auto submitter = new Thread({
                atomicStore(got, copy(1));
                atomicStore(published, true);
            }).start();
            hooks.awaitArrival(Gate.submitReturned);
            injectLoss(device);
            shared bool destroyed;
            auto destroyer = new Thread({
                if (destroysPool)
                    destroyCommandPool(pool);
                else
                    destroyTimeline(timeline);
                atomicStore(destroyed, true);
            }).start();
            Thread.sleep(20.msecs);
            atomicStore(early, atomicLoad(destroyed));
            hooks.release(Gate.submitReturned);
            submitter.join();
            destroyer.join();
            assert(!atomicLoad(early), "the destruction did not wait for the call");
            assert(atomicLoad(published) && atomicLoad(got) == GpuError.none);
            if (destroysPool)
                destroyTimeline(timeline);
            else
                destroyCommandPool(pool);
            destroyGpuHeap(heap);
            cast(void) waitIdle(device);
        }
    }
}

/// Two queues submit at once, and one native memory failure rejects exactly one
/// submission (oracle 12).
@("rhi.vulkan.outcome.twoQueues.oneRejected")
@system unittest
{
    auto hooks = new TestHooks;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1));
    enum uint each = 60;
    hooks.inject("QueueSubmit2", VK_ERROR_OUT_OF_HOST_MEMORY, skip: 71);
    shared uint rejected, wrong;
    Timeline*[2] timelines = [createTimeline(f.device, 0), createTimeline(f.device, 1)];
    Thread[2] threads;
    void start(uint q)
    {
        threads[q] = new Thread({
            auto pool = createCommandPool(f.device, CommandPoolDesc(queue: q, commandBuffers: each + 1));
            auto heap = createGpuHeap(f.device, 128, MemoryType.gpuOnly);
            foreach (ulong i; 1 .. each + 1)
            {
                auto c = beginCommands(pool);
                barrier(c, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
                copyMemory(c, heap.range(0, 64), heap.range(64, 64));
                cast(void) endCommands(c);
                SubmitDesc desc = { commandBuffers: [c], completion: TimelinePoint(timelines[q], i) };
                auto error = submit(f.device, desc, q);
                if (error == GpuError.outOfMemory)
                {
                    atomicOp!"+="(rejected, 1);
                    error = submit(f.device, desc, q);
                }
                if (error != GpuError.none)
                    atomicOp!"+="(wrong, 1);
            }
            if (waitTimeline(TimelinePoint(timelines[q], each), 10.seconds) != GpuError.none)
                atomicOp!"+="(wrong, 1);
            destroyGpuHeap(heap);
            destroyCommandPool(pool);
        }).start();
    }

    start(0);
    start(1);
    foreach (t; threads)
        t.join();
    assert(atomicLoad(rejected) == 1 && atomicLoad(wrong) == 0 && hooks.spent);
    foreach (t; timelines)
        destroyTimeline(t);
}

string text(Args...)(Args args)
{
    import std.conv : text_ = text;

    return text_(args);
}
