/**
What another thread or another fiber may meet inside a call
($(LINK2 ../../../../../docs/specs/rhi/submission.md, submission), RHQ16;
$(LINK2 ../../../../../docs/specs/rhi/SPEC.md, specification), RHG3): each object
against each call that reads its host state, and each path to a lock of the
library against a second fiber of its thread.
*/
module sparkles.rhi.vulkan.in_use_test;

version (unittest):

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.thread : Thread;
import core.time : Duration, msecs, seconds;
import std.traits : EnumMembers;

import sparkles.event_horizon.sched : Sched;
import sparkles.rhi;
import sparkles.rhi.host : Pinned;
import sparkles.rhi.vulkan.fixture_test : Gpu, open;
import sparkles.rhi.vulkan.hooks : Event, Gate, TestHooks;
import sparkles.rhi.vulkan.queue_test : injectLoss, Work;
import sparkles.rhi.vulkan.retire_device_test : startOrSkip;
import sparkles.rhi.vulkan.state : lockQueue, registry, st;
import sparkles.vulkan.vulkan_c;

private:

/// Holds `call` at `gate`, loses the device and destroys what the call names:
/// the destruction comes back only once the call has left. Under
/// AddressSanitizer a destruction that does not wait is a use after free.
void outlives(ref Work w, Gate gate, void delegate() call, void delegate() destroy)
{
    w.hooks.arm(gate);
    auto caller = new Thread(call).start();
    w.hooks.awaitArrival(gate);
    injectLoss(w.device);
    shared bool destroyed;
    auto destroyer = new Thread({
        destroy();
        atomicStore(destroyed, true);
    }).start();
    Thread.sleep(20.msecs);
    const early = atomicLoad(destroyed);
    w.hooks.release(gate);
    caller.join();
    destroyer.join();
    assert(!early, "the destruction did not wait for the call");
}

/// Each call counts itself into what it names before it asks for the loss. Held
/// between the two, it finds the loss, and the destruction waits for it: read
/// the other way around, the mark would let it go on with freed memory (RHQ16).
@("rhi.vulkan.inUse.countedBeforeTheMark")
@system unittest
{
    enum Named { completion, waited, pool, waitedFor, queried, heap, texture }

    static foreach (named; EnumMembers!Named)
    {{
        auto w = Work.make();
        with (w)
        {
            TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
            auto textures = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
            auto texture = createTexture(device, desc, textures, 0);
            auto other = createTimeline(device);
            SubmitDesc first = { completion: TimelinePoint(other, 1) };
            assert(submit(device, first) == GpuError.none && waitIdle(device) == GpuError.none);
            auto c = beginCommands(pool);
            assert(endCommands(c) == GpuError.none);
            hooks.clearLog();
            outlives(w, Gate.entering, {
                static if (named <= Named.pool)
                {
                    SubmitDesc work = { commandBuffers: [c], waits: [TimelinePoint(other, 1)], completion: at(1) };
                    assert(submit(device, work) == GpuError.deviceLost);
                }
                else static if (named == Named.waitedFor)
                    assert(waitTimeline(at(1)) == GpuError.deviceLost);
                else static if (named == Named.queried)
                {
                    ulong value;
                    assert(queryTimeline(timeline, value) == GpuError.deviceLost);
                }
                else static if (named == Named.heap)
                    assert(createTexture(device, desc, textures, 0) is null);
                else
                    assert(createRenderView(texture) is null);
            }, {
                static if (named == Named.waited)
                    destroyTimeline(other);
                else static if (named == Named.pool)
                    destroyCommandPool(pool);
                else static if (named == Named.heap)
                    destroyTextureHeap(textures);
                else static if (named == Named.texture)
                    destroyTexture(texture);
                else
                    destroyTimeline(timeline);
            });
            assert(hooks.firstCall is null, "a call that finds the loss reaches no driver");
            if (named != Named.texture)
                destroyTexture(texture);
            if (named != Named.heap)
                destroyTextureHeap(textures);
            if (named != Named.waited)
                destroyTimeline(other);
            if (named != Named.pool)
                destroyCommandPool(pool);
            if (named == Named.waited || named == Named.pool || named == Named.heap || named == Named.texture)
                destroyTimeline(timeline);
            destroyGpuHeap(heap);
            cast(void) waitIdle(device);
        }
    }}
}

/// A texture heap against `createTexture`, which reads the heap's memory after
/// its first native call (RHQ16).
@("rhi.vulkan.inUse.textureHeap.createTexture")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
        const heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        Texture* made;
        outlives(w, Gate.textureCreating, { made = createTexture(device, desc, heap, 0); },
            { destroyTextureHeap(heap); });
        destroyTexture(made);
        destroyAll();
        cast(void) waitIdle(device);
    }
}

/// A texture against `createRenderView`, which reports from inside.
@("rhi.vulkan.inUse.texture.createRenderView")
@system unittest
{
    static struct Holder
    {
        TestHooks* hooks;

        static void hear(void* context, scope const(char)[] message) nothrow @nogc
            => (cast(Holder*) context).hooks.pass(Gate.textureCreating);
    }

    auto w = Work.make();
    with (w)
    {
        TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
        auto heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        auto texture = createTexture(device, desc, heap, 0);
        auto holder = new Holder(hooks);
        auto old = f.sink.diagnostics;
        setDiagnostics(device, Diagnostics(&Holder.hear, holder));
        outlives(w, Gate.textureCreating, { assert(createRenderView(texture) is null); }, { destroyTexture(texture); });
        setDiagnostics(device, old);
        destroyTextureHeap(heap);
        destroyAll();
        cast(void) waitIdle(device);
    }
}

/// A timeline against a query (RHQ16); `loss.endsAWait` has the wait.
@("rhi.vulkan.inUse.timeline.queryTimeline")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        outlives(w, Gate.counterRead, {
            ulong value;
            assert(queryTimeline(timeline, value) == GpuError.deviceLost);
        }, { destroyTimeline(timeline); });
        destroyCommandPool(pool);
        destroyGpuHeap(heap);
        cast(void) waitIdle(device);
    }
}

/// Everything a `submit` names, the timelines it only waits for included.
@("rhi.vulkan.inUse.submit")
@system unittest
{
    enum Named { completion, waited, secondWaited, pool, secondPool }

    foreach (named; [EnumMembers!Named])
        foreach (gate; [Gate.submitAdmitted, Gate.submitReturned])
        {
            auto w = Work.make();
            with (w)
            {
                Timeline*[2] waited;
                foreach (ref t; waited)
                {
                    t = createTimeline(device);
                    SubmitDesc first = { completion: TimelinePoint(t, 1) };
                    assert(submit(device, first) == GpuError.none);
                }
                assert(waitIdle(device) == GpuError.none);
                CommandPool*[2] pools = [pool, createCommandPool(device)];
                CommandBuffer*[2] buffers;
                foreach (i, ref c; buffers)
                {
                    c = beginCommands(pools[i]);
                    assert(endCommands(c) == GpuError.none);
                }
                outlives(w, gate, {
                    SubmitDesc desc = { commandBuffers: buffers[], completion: at(1),
                        waits: [TimelinePoint(waited[0], 1), TimelinePoint(waited[1], 1)] };
                    assert(submit(device, desc) == (gate == Gate.submitReturned ? GpuError.none : GpuError.deviceLost));
                }, {
                    final switch (named)
                    {
                    case Named.completion:
                        destroyTimeline(timeline);
                        break;
                    case Named.waited, Named.secondWaited:
                        destroyTimeline(waited[named == Named.secondWaited]);
                        break;
                    case Named.pool, Named.secondPool:
                        destroyCommandPool(pools[named == Named.secondPool]);
                    }
                });
                if (named != Named.completion)
                    destroyTimeline(timeline);
                foreach (i; 0 .. 2)
                {
                    if (named != (i ? Named.secondWaited : Named.waited))
                        destroyTimeline(waited[i]);
                    if (named != (i ? Named.secondPool : Named.pool))
                        destroyCommandPool(pools[i]);
                }
                destroyGpuHeap(heap);
                cast(void) waitIdle(device);
            }
        }
}

/// Runs `call` on one fiber while another thread holds the registry's lock, or
/// queue zero's: no second fiber of the thread runs before it returns (RHG3).
void keepsItsThread(ref Work w, string what, bool queues, void delegate() call)
{
    Sched s;
    startOrSkip(s);
    scope (success)
        s.destroy();
    auto d = st(w.device);
    shared bool held;
    w.hooks.clearLog();
    auto holder = new Thread({
        const pinned = Pinned.enter();
        auto lock = queues ? lockQueue(*d, d.queues[0], pinned) : registry(*d, pinned);
        atomicStore(held, true);
        // The holder's own attempt, and then the fiber's.
        foreach (_; 0 .. 2000)
        {
            if (w.hooks.count("attempt") >= 2)
                break;
            Thread.sleep(1.msecs);
        }
        Thread.sleep(5.msecs); // the other fiber would run by now
    }).start();
    while (!atomicLoad(held))
        Thread.yield();
    bool inside, interleaved;
    auto r = s.run(() {
        assert(!s.spawn(() {
            inside = true;
            call();
            inside = false;
        }).hasError);
        assert(!s.spawn(() { interleaved = inside; }).hasError);
    });
    holder.join();
    assert(!r.hasError);
    assert(w.hooks.count("attempt") >= 2, what ~ " took no lock");
    assert(!interleaved, "a second fiber ran inside " ~ what);
}

/// Every path to the device's registry, and both to a queue's lock.
@("rhi.vulkan.pinned.everyLockingCall")
@system unittest
{
    Work make()
    {
        auto w = Work.make(Gpu.lavapipe, (TestHooks* hooks) { hooks.serializeQueueZero = true; });
        return w;
    }

    // On a live device.
    {
        auto w = make();
        with (w)
        {
            Timeline* t;
            keepsItsThread(w, "createTimeline", false, { t = createTimeline(device); });
            assert(t !is null);
            assert(copy() == GpuError.none);
            keepsItsThread(w, "submit with a wait", false, {
                SubmitDesc desc = { waits: [at(1)], completion: TimelinePoint(t, 1) };
                assert(submit(device, desc) == GpuError.none);
            });
            keepsItsThread(w, "submit to a shared queue", true, { assert(copy() == GpuError.none); });
            keepsItsThread(w, "reserveQueue", true, {
                assert(reserveQueue(device, 0, QueueReservation(4, 4)) == GpuError.none);
            });
            assert(waitIdle(device) == GpuError.none);
            keepsItsThread(w, "destroyTimeline", false, { destroyTimeline(t); });
            destroyAll();
        }
    }
    // Creations that fail for a loss defer what they had made.
    static foreach (call; ["AllocateMemory", "BindImageMemory", "AllocateCommandBuffers"])
    {{
        auto w = make();
        with (w)
        {
            TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
            auto textures = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
            hooks.inject(call, VK_ERROR_DEVICE_LOST);
            keepsItsThread(w, "a creation that fails at " ~ call, false, {
                static if (call == "AllocateMemory")
                    assert(createGpuHeap(device, 64).error == GpuError.deviceLost);
                else static if (call == "BindImageMemory")
                    assert(createTexture(device, desc, textures, 0) is null);
                else
                    assert(createCommandPool(device) is null);
            });
            enum undo = call == "AllocateMemory" ? "DestroyBuffer" : call == "BindImageMemory" ? "DestroyImage"
                : "DestroyCommandPool";
            assert(hooks.count(undo) == 0, "released before the drain (RHQ8)");
            assert(waitIdle(device) == GpuError.deviceLost && hooks.count(undo) == 1);
            destroyTextureHeap(textures);
            destroyAll();
        }
    }}
    // Destructions on a lost device.
    {
        auto w = make();
        with (w)
        {
            TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
            auto textures = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
            auto texture = createTexture(device, desc, textures, 0);
            injectLoss(device);
            keepsItsThread(w, "destroyTexture", false, { destroyTexture(texture); });
            keepsItsThread(w, "destroyTextureHeap", false, { destroyTextureHeap(textures); });
            keepsItsThread(w, "destroyGpuHeap", false, { destroyGpuHeap(heap); });
            keepsItsThread(w, "destroyCommandPool", false, { destroyCommandPool(pool); });
            keepsItsThread(w, "quarantineDevice", false, { assert(quarantineDevice(device)); });
            destroyTimeline(timeline);
        }
    }
}

/// Each change of the device's lists is made under the registry's lock, by the
/// thread that took it (RHG3).
@("rhi.vulkan.pinned.listsAreLocked")
@system unittest
{
    auto w = Work.make();
    with (w)
    {
        hooks.clearLog();
        auto t = createTimeline(device);
        destroyTimeline(t);
        injectLoss(device);
        destroyAll();
        size_t holder, changes, locks;
        foreach (ref event; hooks.log)
            switch (event.name)
            {
            case "lock":
                assert(holder == 0);
                holder = event.thread;
                ++locks;
                break;
            case "unlock":
                assert(holder == event.thread);
                holder = 0;
                break;
            case "list":
                assert(holder == event.thread, "a list was changed outside its lock");
                ++changes;
                break;
            default:
            }
        // A timeline made and destroyed; a heap, a pool and a timeline deferred,
        // the last one also taken from the list.
        assert(changes == 6 && locks == 6);
        cast(void) waitIdle(device);
    }
}

/// `quarantineDevice` while other threads create, query and wait: every call
/// returns, and nothing is released natively after the mark (RHG3, RHQ15).
@("rhi.vulkan.inUse.quarantineConcurrently")
@system unittest
{
    foreach (_; 0 .. 2) // each leaves a device behind for good
    {
        auto hooks = new TestHooks;
        auto f = open(Gpu.lavapipe, hooks);
        auto timeline = createTimeline(f.device);
        shared bool stop;
        shared uint wrong, busy;
        Thread[] threads;
        void start(void delegate() work)
        {
            threads ~= new Thread({
                atomicOp!"+="(busy, 1);
                while (!atomicLoad(stop))
                    work();
                work(); // once more, on the quarantined device
            }).start();
        }

        start({
            auto t = createTimeline(f.device);
            auto heap = createGpuHeap(f.device, 256);
            auto pool = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 1));
            destroyCommandPool(pool);
            destroyGpuHeap(heap);
            destroyTimeline(t);
        });
        start({
            ulong value;
            const error = queryTimeline(timeline, value);
            atomicOp!"+="(wrong, error != GpuError.none && error != GpuError.deviceLost);
        });
        start({
            const error = waitTimeline(TimelinePoint(timeline, 1), 2.msecs);
            atomicOp!"+="(wrong, error != GpuError.timeout && error != GpuError.deviceLost);
        });
        while (atomicLoad(busy) != 3)
            Thread.yield();
        Thread.sleep(2.msecs);
        injectLoss(f.device);
        assert(quarantineDevice(f.device));
        Thread.sleep(1.msecs);
        atomicStore(stop, true);
        foreach (t; threads)
            t.join();
        assert(atomicLoad(wrong) == 0);
        assert(deviceStatus(f.device) == DeviceStatus(lost: true, quarantined: true));
        destroyTimeline(timeline);
        hooks.events = new Event[16];
        f.leaves = true;
        destroyDevice(f.device);
        assert(hooks.firstCall is null);
    }
}
