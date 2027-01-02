/**
The retire queue on real timelines, on a lost device and under fibers
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracle 14's device
legs and oracle 23's F2).
*/
module sparkles.rhi.vulkan.retire_device_test;

version (unittest):

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, msecs, seconds;
import std.traits : EnumMembers;

import sparkles.base.sync : Mutex;
import sparkles.event_horizon.sched : currentScheduler, Sched;
import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.queue_test : injectLoss, Work;
import sparkles.vulkan.vulkan_c;

private:

/// Starts a scheduler, or skips where the host offers none.
package(sparkles.rhi) void startOrSkip(ref Sched s)
{
    import sparkles.test_runner.skip : skipTest;

    auto made = Sched.create(s);
    if (made.hasError)
        skipTest("needs an event loop, which this host refuses");
}

/// Writes down which releases ran: a letter per completion, its capital per
/// abandonment.
struct Diary
{
    char[16] text;
    size_t length;

    const(char)[] all() const return => text[0 .. length];
}

struct Entry
{
    Diary* diary;
    char letter;

    Release release() return => Release(&complete, &abandon, &this);

    static void complete(void* p) nothrow @nogc => (cast(Entry*) p).write(0);
    static void abandon(void* p) nothrow @nogc => (cast(Entry*) p).write(-32);

    void write(int shift) nothrow @nogc { diary.text[diary.length++] = cast(char)(letter + shift); }
}

/// An empty submission that signals `point`.
GpuError signal(Device* device, TimelinePoint point)
{
    SubmitDesc desc = { completion: point };
    return submit(device, desc);
}

/// Releases on two real timelines run at their points; a collection asks each
/// timeline once, and a join waits.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.retire.device." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto w = Work.make(gpu);
        with (w)
        {
            RetireQueue queue;
            queue.clock.device = device;
            assert(queue.reserve(8));
            auto other = createTimeline(device);
            Diary diary;
            Entry[5] e;
            foreach (i, ref entry; e)
                entry = Entry(&diary, cast(char)('a' + i));
            hooks.withhold(timeline, 2);
            hooks.withhold(other, 1);
            foreach (ulong v; 1 .. 4)
                assert(signal(device, at(v)) == GpuError.none);
            assert(signal(device, TimelinePoint(other, 1)) == GpuError.none);
            queue.retire(at(1), e[0].release);
            queue.retire(TimelinePoint(other, 1), e[1].release);
            queue.retire(at(2), e[2].release);
            queue.retire(at(3), e[3].release, e[4].release);
            assert(waitTimeline(at(1), 10.seconds) == GpuError.none);
            hooks.clearLog();
            assert(queue.collect() == GpuError.none && diary.all == "a");
            assert(hooks.count("GetSemaphoreCounterValue") == 2);
            // A join of a point withheld takes its timeout and runs nothing.
            assert(queue.join(at(2), 30.msecs) == GpuError.timeout && diary.all == "a");
            hooks.letThrough(other);
            assert(queue.join(TimelinePoint(other, 1)) == GpuError.none && diary.all == "ab");
            hooks.letThrough(timeline);
            assert(queue.join(at(3)) == GpuError.none && diary.all == "abcde" && queue.length == 0);
            destroyTimeline(other);
            destroyAll();
        }
    }

/// The second timeline's query fails, then the device is lost: what was found
/// due ran, the rest completes after the drain or is abandoned under quarantine.
@("rhi.vulkan.retire.failedQueryThenLoss")
@system unittest
{
    foreach (quarantined; [false, true])
    {
        auto w = Work.make();
        with (w)
        {
            RetireQueue queue;
            queue.clock.device = device;
            assert(queue.reserve(8));
            auto other = createTimeline(device);
            assert(signal(device, at(1)) == GpuError.none);
            assert(signal(device, TimelinePoint(other, 1)) == GpuError.none && waitIdle(device) == GpuError.none);
            Diary diary;
            auto a = Entry(&diary, 'a'), b = Entry(&diary, 'b'), c = Entry(&diary, 'c');
            queue.retire(at(1), a.release);
            queue.retire(TimelinePoint(other, 1), b.release);
            queue.retire(TimelinePoint(other, 1), c.release);
            hooks.inject("GetSemaphoreCounterValue", VK_ERROR_OUT_OF_HOST_MEMORY, skip: 1);
            assert(queue.collect() == GpuError.outOfMemory && diary.all == "a" && queue.length == 2);
            assert(!deviceStatus(device).lost);

            hooks.inject("GetSemaphoreCounterValue", VK_ERROR_DEVICE_LOST);
            assert(queue.collect() == GpuError.deviceLost && deviceStatus(device).lost);
            hooks.clearLog();
            assert(queue.collect() == GpuError.deviceLost && queue.join(at(1)) == GpuError.deviceLost);
            assert(hooks.firstCall is null && diary.all == "a");
            auto late = Entry(&diary, 'd');
            assert(!queue.retire(at(1), late.release) && queue.length == 2, "the caller keeps it");
            queue.releaseAfterDrain();
            assert(diary.all == "a" && queue.length == 2, "no drain yet");
            if (quarantined)
            {
                hooks.inject("DeviceWaitIdle", VK_ERROR_UNKNOWN);
                assert(waitIdle(device) == GpuError.driverError);
                queue.releaseAfterDrain();
                assert(queue.length == 2, "a failed wait is no drain");
                assert(quarantineDevice(device));
            }
            else
                assert(waitIdle(device) == GpuError.deviceLost);
            queue.releaseAfterDrain();
            assert(diary.all == (quarantined ? "aBC" : "abc") && queue.length == 0);
            queue.releaseAfterDrain();
            assert(diary.length == 3);
            destroyTimeline(other);
            destroyAll();
        }
    }
}

/// Two queues of one lost device each release what they held, natively too.
@("rhi.vulkan.retire.twoQueuesAfterTheDrain")
@system unittest
{
    foreach (quarantined; [false, true])
    {
        auto w = Work.make();
        with (w)
        {
            static void freeTexture(void* p) nothrow @nogc => destroyTexture(cast(Texture*) p);
            static void freeHeap(void* p) nothrow @nogc => destroyTextureHeap(*cast(TextureHeap*) p);

            TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
            auto textures = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
            auto texture = createTexture(device, desc, textures, 0);
            assert(texture !is null);
            RetireQueue first, second;
            foreach (q; [&first, &second])
            {
                q.clock.device = device;
                assert(q.reserve(2));
            }
            Diary diary;
            auto a = Entry(&diary, 'a');
            first.retire(at(1), Release(&freeTexture, &freeTexture, texture), Release(&freeHeap, &freeHeap, &textures));
            second.retire(at(1), a.release);
            injectLoss(device);
            hooks.clearLog();
            if (quarantined)
                assert(quarantineDevice(device));
            else
                assert(waitIdle(device) == GpuError.deviceLost);
            first.releaseAfterDrain();
            second.releaseAfterDrain();
            assert(first.length + second.length == 0 && diary.all == (quarantined ? "A" : "a"));
            assert(hooks.count("DestroyImage") == !quarantined && hooks.count("FreeMemory") == !quarantined);
            destroyAll();
        }
    }
}

/// F2 on fibers. A texture's view, the texture and its heap are retired at 1, 2
/// and 3. The first fiber's collection reaches the view's release, which waits
/// for a mutex another thread holds. The pin blocks the thread meanwhile, so the
/// second fiber of the thread joins 3 only once the collection has left, and the
/// heap goes after its texture (RHQ10, RHI-D97).
@("rhi.vulkan.retire.fibers.oneCallAtATime")
@system unittest
{
    static struct Shared
    {
        Mutex mutex;
        shared bool waiting;
        Diary diary;
        Texture* texture;
        TextureHeap heap;

        void write(char c) nothrow @nogc { diary.text[diary.length++] = c; }

        // Stands in for the view, which stage B brings.
        static void freeView(void* p) nothrow @nogc
        {
            with (cast(Shared*) p)
            {
                atomicStore(waiting, true);
                mutex.lock();
                mutex.unlock();
                write('v');
            }
        }

        static void freeTexture(void* p) nothrow @nogc
        {
            with (cast(Shared*) p)
            {
                destroyTexture(texture);
                write('t');
            }
        }

        static void freeHeap(void* p) nothrow @nogc
        {
            with (cast(Shared*) p)
            {
                destroyTextureHeap(heap);
                write('h');
            }
        }
    }

    auto w = Work.make();
    Sched s;
    startOrSkip(s);
    scope (success)
        s.destroy();
    with (w)
    {
        auto shared_ = new Shared;
        TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
        shared_.heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        shared_.texture = createTexture(device, desc, shared_.heap, 0);
        RetireQueue queue;
        queue.clock.device = device;
        assert(queue.reserve(4));
        hooks.withhold(timeline, 3);
        foreach (ulong v; 1 .. 4)
            assert(signal(device, at(v)) == GpuError.none);
        queue.retire(at(1), Release(&Shared.freeView, null, shared_));
        queue.retire(at(2), Release(&Shared.freeTexture, null, shared_));
        queue.retire(at(3), Release(&Shared.freeHeap, null, shared_));
        assert(waitTimeline(at(2), 10.seconds) == GpuError.none);

        shared bool held;
        auto holder = new Thread({
            shared_.mutex.lock();
            atomicStore(held, true);
            while (!atomicLoad(shared_.waiting))
                Thread.yield();
            Thread.sleep(20.msecs); // the other fiber would enter by now
            hooks.letThrough(timeline);
            shared_.mutex.unlock();
        }).start();
        while (!atomicLoad(held))
            Thread.yield();

        GpuError collected, joined;
        auto r = s.run(() {
            assert(!s.spawn(() {
                collected = queue.collect();
                shared_.write('1');
            }).hasError);
            assert(!s.spawn(() {
                shared_.write('2');
                joined = queue.join(at(3));
                shared_.write('3');
            }).hasError);
        });
        holder.join();
        assert(!r.hasError && collected == GpuError.none && joined == GpuError.none);
        assert(shared_.diary.all == "vt12h3", shared_.diary.all.idup);
        assert(hooks.count("DestroyImage") == 1 && queue.length == 0);
        destroyAll();
    }
}

/// A completion that suspends its fiber fails an assertion of the pin.
@("rhi.vulkan.retire.fibers.suspendingCompletionAsserts")
@system unittest
{
    import core.exception : AssertError;

    static void suspends(void* p) nothrow @nogc
    {
        static void parkOrCatch(bool* asserted) @system
        {
            try
                currentScheduler.park();
            catch (AssertError)
                *asserted = true;
        }

        (cast(void function(bool*) nothrow @nogc) &parkOrCatch)(cast(bool*) p);
    }

    auto w = Work.make();
    Sched s;
    startOrSkip(s);
    scope (success)
        s.destroy();
    with (w)
    {
        RetireQueue queue;
        queue.clock.device = device;
        assert(queue.reserve(1));
        assert(signal(device, at(1)) == GpuError.none);
        bool asserted;
        queue.retire(at(1), Release(&suspends, null, &asserted));
        auto r = s.run(() {
            auto self = s.currentContext();
            // Should the check be missing, the test fails instead of hanging.
            assert(!s.spawn(() {
                if (!asserted)
                    s.wake(self);
            }).hasError);
            assert(queue.join(at(1)) == GpuError.none);
        });
        assert(!r.hasError && asserted, "a suspension inside a collection was not detected");
        destroyAll();
    }
}
