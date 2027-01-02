/**
What the tests may hold, inject and observe (RHQ9).

Only builds with `version (RhiTestHooks)` compile this. A device opened by
`createDeviceWithHooks` sends each native call through
`sparkles.rhi.vulkan.state.native`, which asks its $(LREF TestHooks) first: to fail the
call, to answer in the driver's place, or to write it down.
*/
module sparkles.rhi.vulkan.hooks;

version (RhiTestHooks):

import core.time : Duration, msecs, MonoTime, seconds;
import std.array : staticArray;

import sparkles.base.sync.address_wait : waitWhile, waitWhileUntil, wakeAll;
import sparkles.base.sync.mutex : Mutex;
import sparkles.base.sync.platform : NativePlatform, Order;
import sparkles.rhi.format : formatCount;
import sparkles.rhi.types : CommandBuffer, DeviceCaps, GpuRange, Timeline;
import sparkles.vulkan.structure_type : structureTypeOf;
import sparkles.vulkan.vulkan_c;

/// Where a test may hold a call of the library.
enum Gate : ubyte
{
    entering, /// Counted into the objects it names; the loss mark is read next.
    submitAdmitted, /// Past the loss check, before anything is reserved.
    submitReserved, /// Everything reserved; the loss is checked once more after this.
    submitEntering, /// Committed to the native call.
    submitReturned, /// The native call has returned; no outcome is published.
    waitReturned, /// A native wait has returned; nothing is concluded from it.
    counterRead, /// A counter was read; nothing is concluded from it.
    textureCreating, /// A texture is about to be made in its heap.
    viewCreating, /// A view is about to be made of its texture.
    descriptorWriting, /// A slot is about to be written or copied.
}

/// The readings of the loss mark a test can act at.
enum MarkReading : ubyte
{
    admission, /// The first thing each call does that may reach the driver.
    beforeNative, /// A submission's second, when everything is reserved.
    afterSlice, /// A wait's, each time a native wait has timed out.
    judging, /// After a counter was read, with the raise of its maximum.
    recording, /// Beginning a buffer, ending it, and each command.
    releasing, /// Whether a destroyed object's native half must wait for the drain.
    idleBegins, /// `waitIdle`'s, before the native wait.
    idleEnds, /// ditto: after it succeeded
    quarantining, /// `quarantineDevice`'s, with the lock over the device's lists held.
    closing, /// `destroyDevice`'s two: whether to wait, and whether to release.
    status, /// What `deviceStatus` and `deviceCaps` report.
}

/// What to do there.
enum Act : ubyte
{
    nothing,
    loss, /// Mark the device lost.
    quarantine, /// Mark it lost and quarantined.
}

/// A native call, a lock or a reading of the loss mark, as it happened.
struct Event
{
    /// The command without `vk`. Else, in the library's own words: `"attempt"`,
    /// `"lock"` and `"unlock"` of a lock, `"list"` for a change of the device's
    /// lists, `"publish"` for an outcome, and `"loss mark"` for a reading after a
    /// slice.
    string name;
    size_t thread; /// Which thread, by the address of a variable of its own.
    /// The object destroyed, submitted to, waited for or locked; the type of an
    /// allocation's memory; what the loss mark read.
    ulong handle;
    ulong size; /// An allocation's.
    ulong nativeTimeout; /// The timeout argument, of a call that has one.
    ulong converted; /// The same before a slice cut it.
    Duration remaining; /// The time it was converted from.
    /// What an attempt at a lock asked for; `MonoTime.max` is no deadline.
    MonoTime deadline = MonoTime.max;
    MonoTime clock; /// The reading it was made from.

    /// Whether it is a call to the driver, whose names have capitals.
    bool isCall() const @safe pure nothrow @nogc => name.length != 0 && name[0] >= 'A' && name[0] <= 'Z';
}

/// A semaphore of a native submission.
struct NativePoint
{
    VkSemaphore semaphore;
    ulong value;
    ulong stages;
}

/// A submission the hooks took in the driver's place, as the driver would have
/// been given it.
struct CapturedSubmit
{
    VkQueue queue;
    VkCommandBuffer[8] buffers; /// `bufferCount` of them.
    uint bufferCount; /// ditto
    NativePoint[8] waits; /// `waitCount` of them.
    uint waitCount; /// ditto
    NativePoint[2] signals; /// `signalCount` of them.
    uint signalCount; /// ditto
}

/// A recorded command, as the driver was given it.
struct NativeCommand
{
    enum Kind : ubyte
    {
        begin, /// The recording starts anew.
        barrier,
        copyMemory,
        imageBarrier,
        imageUpload,
        imageReadback,
        textureHeap,
        samplerHeap,
        other, /// Any other command, by its `name` and its plain arguments.
    }

    VkCommandBuffer buffer;
    Kind kind;
    ulong sourceStages, sourceAccesses, destinationStages, destinationAccesses; /// Of a barrier.
    GpuRange source, destination; /// Of a copy.
    uint flags; /// Of the begin, or of the barrier's dependency.
    VkImage image; /// An image command's.
    VkImageLayout oldLayout, newLayout; /// An image barrier's.
    VkImageSubresourceRange range; /// ditto
    VkDeviceMemoryImageCopyKHR region; /// A copy's between memory and an image.
    GpuRange heap; /// The descriptor heap bound.
    GpuRange reserved; /// Its reserved range: the offset and the size.
    string name; /// Without `vkCmd`.
    uint[5] integers; /// The counts, sizes, offsets and enumerations, in their order.
    float[6] numbers = 0; /// The floating-point arguments, in theirs.
    GpuRange memory; /// The memory it reads; the address of a root; the PSO.
    ulong stride; /// Of the records there.
    ulong stage; /// A timestamp's.
}

/// A render pass begun.
struct NativePass
{
    VkRenderingInfo info; /// Its pointers dangle.
    VkRenderingAttachmentInfo[8] colors;
    VkRenderingAttachmentInfo depth, stencil;
}

/// The queue families that share what is made.
struct Families
{
    uint[DeviceCaps.maxQueues] items;
    size_t count; /// How many.

    /// Those.
    inout(uint)[] all() inout return @system nothrow @nogc => items[0 .. count];

    private static Families of(const(uint)* items, uint count) @system nothrow @nogc
    {
        Families kept;
        kept.items[0 .. count] = items[0 .. count];
        kept.count = count;
        return kept;
    }
}

/// An image, as the driver was asked for it.
struct ImageCreation
{
    VkImageCreateInfo info; /// Its pointers are null; what they showed follows.
    Families families;
    VkFormat[formatCount] formats; /// The format list, `listed` of them.
    size_t listed; /// How many formats the list has; zero is no list.
}

/// ditto, of a buffer
struct BufferCreation
{
    VkBufferCreateInfo info; /// ditto
    Families families;
}

/// Memory bound to a buffer or an image.
struct Bind
{
    ulong object;
    VkDeviceMemory memory;
    ulong offset;
}

/// A queue, as the driver was asked for it and gave it.
struct NativeQueue
{
    uint family;
    uint index; /// In its family.
    VkQueue handle;
}

/// Entries in a buffer the test owns; those past its end are dropped.
struct Journal(T)
{
    T[] items; /// Set it to keep any.
    size_t length; /// How many were kept.

    /// Those.
    inout(T)[] all() inout return => items[0 .. length];

    package(sparkles.rhi) void put(T item) @system nothrow @nogc
    {
        import core.atomic : atomicFetchAdd, atomicLoad;

        if (items.length == 0)
            return;
        const at = atomicFetchAdd(*cast(shared size_t*) &length, 1);
        assert(at < items.length, "a journal is too short");
        items[at] = item;
    }
}

/// How many of this thread's native calls are running: what is allocated then
/// is the driver's, or a layer's (RHG8).
package(sparkles.rhi) uint insideDriver;

/// ditto
struct TestHooks
{
@system nothrow @nogc:
    /// What the driver is given to allocate with; null for its own. Set before
    /// the device is made, and for as long as it lives.
    VkAllocationCallbacks* allocator;
    /// Extensions and features device selection treats as absent.
    const(string)[] hidden;
    /// Queues the device lacks, by `QueueKind`, made up after those it has:
    /// for captured submissions alone.
    uint[3] pretendQueues;
    /// Serialize queue zero, as presentation will (RHG3).
    bool serializeQueueZero;
    /// Changes what the driver says of a GPU before selection reads it.
    void function(ref VkPhysicalDeviceProperties, ref VkPhysicalDeviceMemoryProperties, ref ulong maxAllocationSize)
        adjust;
    string[] enabledExtensions; /// What `vkCreateDevice` was asked for.
    string[] enabledFeatures; /// ditto
    uint[2][] enabledQueues; /// ditto: the families, and how many queues of each
    Journal!NativeQueue queues; /// What `vkGetDeviceQueue` was asked and gave.
    Journal!ImageCreation images; /// As the driver was asked for them.
    Journal!BufferCreation buffers; /// ditto
    Journal!ulong semaphores; /// ditto: the initial value of each timeline
    Journal!Bind binds; /// Of buffers and of images.
    Journal!NativeCommand commands; /// ditto, of recorded commands
    Journal!NativePass passes; /// ditto
    /// Keep what each command buffer recorded (`sparkles.rhi.record`).
    bool recordAccesses;
    /// Where events go, oldest first; those past its end are dropped.
    Event[] events;
    private size_t eventCount;
    private Mutex mutex;
    private shared size_t registryHolder; // which thread has the lock over the device's lists

    /// Takes the submissions; no native one is made from then on.
    bool captureSubmits;
    /// Makes no native call to record, to end or to reset.
    bool captureRecording;
    /// Releases no native object before the drain or the device's own
    /// destruction. The host's side is destroyed as ever.
    bool captureDestruction;
    CapturedSubmit[32] submits; /// What was taken, `submitCount` of them.
    uint submitCount; /// ditto

    private static struct Injection
    {
        string call;
        VkResult result;
        ulong counter;
        uint skip;
        uint times;
        bool after;
    }

    private Injection[8] injections;

    private static struct Planned
    {
        MarkReading reading;
        Act act;
        bool before;
        uint skip;
    }

    private Planned planned;

    private static struct Clock
    {
        VkSemaphore semaphore;
        bool modelled; // the driver never signals it
        ulong value; // of a modelled one
        ulong promised; // the greatest a taken submission signals
        ulong ceiling = ulong.max; // the greatest value shown
    }

    private Clock[16] clocks;

    private shared uint[Gate.max + 1] gates;
    private enum : uint { open, armed, arrived }

    // --- What a test sets up -------------------------------------------------

    /// The next `times` calls of `call`, after `skip` more, report `result`.
    /// With `after` the driver is called first, and its result ignored.
    void inject(string call, VkResult result, uint times = 1, uint skip = 0, bool after = false)
        => add(Injection(call, result, 0, skip, times, after));

    /// The next counter read succeeds with `value`.
    void injectCounter(ulong value, uint times = 1, uint skip = 0)
        => add(Injection("GetSemaphoreCounterValue", VK_SUCCESS, value, skip, times, false));

    /// How much later the clock that a wait reads is after each of its native
    /// waits, and by how much in all. Only for waits of one thread.
    Duration waitTakes;
    Duration passed; /// ditto

    /// Whether the driver says of an injected time that it is there.
    bool timeIsThere = true;

    /// The next read of a timestamp gives `result` and `value`.
    void injectTime(VkResult result, ulong value)
        => add(Injection("GetQueryPoolResults", result, value, 0, 1, false));

    private void add(Injection injection)
    {
        auto held = mutex.guard();
        foreach (ref slot; injections)
            if (slot.times == 0)
            {
                slot = injection;
                return;
            }
        assert(0, "too many injections");
    }

    /// Does `act` at the reading of the loss mark that comes after `skip` more
    /// of its kind: just before it, or just after.
    void actAt(MarkReading reading, Act act, bool before, uint skip = 0)
    {
        auto held = mutex.guard();
        planned = Planned(reading, act, before, skip);
    }

    /// Whether every injection was used up.
    bool spent()
    {
        auto held = mutex.guard();
        if (planned.act != Act.nothing)
            return false;
        foreach (ref slot; injections)
            if (slot.times != 0)
                return false;
        return true;
    }

    /// Withholds from the library every value of `timeline` from `from` up.
    void withhold(Timeline* timeline, ulong from)
    {
        auto held = mutex.guard();
        clockOf(semaphoreOf(timeline)).ceiling = from - 1;
    }

    /// Lets them through.
    void letThrough(Timeline* timeline)
    {
        auto held = mutex.guard();
        clockOf(semaphoreOf(timeline)).ceiling = ulong.max;
    }

    /// The GPU of a taken submission reaches `value`.
    void reach(Timeline* timeline, ulong value)
    {
        auto held = mutex.guard();
        auto clock = clockOf(semaphoreOf(timeline));
        assert(clock.modelled, "only a taken submission's timeline is moved by hand");
        clock.value = value;
    }

    /// The next call to come to `gate` stops there.
    void arm(Gate gate) => NativePlatform.store!(Order.seqCst)(gates[gate], armed);

    /// Waits until a call has stopped at `gate`; one that never comes fails the test.
    void awaitArrival(Gate gate)
    {
        const limit = MonoTime.currTime + 20.seconds;
        for (uint seen; (seen = NativePlatform.load!(Order.seqCst)(gates[gate])) != arrived;)
        {
            assert(MonoTime.currTime < limit, "no call came to the gate");
            cast(void) waitWhileUntil(gates[gate], seen, limit);
        }
    }

    /// Lets the call stopped at `gate`, or the next, go on.
    void release(Gate gate)
    {
        NativePlatform.store!(Order.seqCst)(gates[gate], open);
        wakeAll(gates[gate]);
    }

    /// Opens every gate for good; returns whether a call was stopped at one.
    bool releaseAll()
    {
        bool stopped;
        foreach (ref gate; gates)
        {
            stopped |= NativePlatform.exchange!(Order.seqCst)(gate, open) == arrived;
            wakeAll(gate);
        }
        return stopped;
    }

    /// The events so far.
    Event[] log() return
    {
        auto held = mutex.guard();
        return events[0 .. eventCount];
    }

    /// Forgets them.
    void clearLog()
    {
        auto held = mutex.guard();
        eventCount = 0;
    }

    /// How often `name` happened.
    size_t count(string name)
    {
        size_t n;
        foreach (ref event; log)
            n += event.name == name;
        return n;
    }

    /// The first call to the driver, or null for none.
    string firstCall()
    {
        foreach (ref event; log)
            if (event.isCall)
                return event.name;
        return null;
    }

    // --- What the backend calls ----------------------------------------------

package(sparkles.rhi):

    /// Whether selection treats `name` as absent.
    bool hides(const(char)[] name) const
    {
        foreach (h; hidden)
            if (h == name)
                return true;
        return false;
    }

    /// A call came to `gate`.
    void pass(Gate gate)
    {
        uint expected = armed;
        if (!NativePlatform.cas!(Order.seqCst)(gates[gate], expected, arrived))
            return;
        wakeAll(gates[gate]);
        while (NativePlatform.load!(Order.seqCst)(gates[gate]) == arrived)
            waitWhile(gates[gate], cast(uint) arrived);
    }

    /// Writes an event down.
    void note(string name, ulong handle = 0) => keep(Event(name: name, handle: handle));

    /// ditto
    void noteAllocation(uint type, ulong size) => keep(Event(name: "AllocateMemory", handle: type, size: size));

    /// ditto
    void noteAttempt(ulong handle, MonoTime deadline = MonoTime.max)
        => keep(Event(name: "attempt", handle: handle, deadline: deadline, clock: MonoTime.currTime));

    /// ditto
    void noteWait(ulong handle, ulong nativeTimeout, ulong converted, Duration remaining)
    {
        keep(Event(name: "WaitSemaphores", handle: handle, nativeTimeout: nativeTimeout, converted: converted,
            remaining: remaining));
        passed = laterBy(waitTakes);
    }

    /// A duration on the clock that a wait reads, with what its native waits are
    /// said to have taken.
    Duration laterBy(Duration took) const => passed > Duration.max - took ? Duration.max : passed + took;

    /// This thread, by the address of a variable of its own.
    private static size_t thisThread()
    {
        static ubyte here;
        return cast(size_t) &here;
    }

    /// Whether this thread holds the lock over the device's lists.
    bool holdsRegistry() => NativePlatform.load!(Order.acquire)(registryHolder) == thisThread;

    /// ditto: it does now, or no longer
    void holdsRegistry(bool does) => NativePlatform.store!(Order.release)(registryHolder, does ? thisThread : 0);

    private void keep(Event event)
    {
        event.thread = thisThread;
        auto held = mutex.guard();
        if (eventCount < events.length)
            events[eventCount++] = event;
    }

    /// What the test wants done before, or after, this `reading`.
    Act takeAct(MarkReading reading, bool before)
    {
        auto held = mutex.guard();
        if (planned.act == Act.nothing || planned.reading != reading || planned.before != before)
            return Act.nothing;
        if (planned.skip != 0)
        {
            --planned.skip;
            return Act.nothing;
        }
        const act = planned.act;
        planned = Planned.init;
        return act;
    }

    /// Keeps what an image, a buffer or a timeline is made with.
    void takeCreation(ref const VkImageCreateInfo info)
    {
        if (images.items.length == 0)
            return;
        ImageCreation made = { info: info, families: Families.of(info.pQueueFamilyIndices, info.queueFamilyIndexCount) };
        if (info.pNext !is null)
        {
            auto list = cast(const(VkImageFormatListCreateInfo)*) info.pNext;
            assert(list.sType == structureTypeOf!VkImageFormatListCreateInfo && list.pNext is null,
                "a structure the hooks do not know");
            made.listed = list.viewFormatCount;
            made.formats[0 .. made.listed] = list.pViewFormats[0 .. made.listed];
        }
        made.info.pNext = null;
        made.info.pQueueFamilyIndices = null;
        images.put(made);
    }

    /// ditto
    void takeCreation(ref const VkBufferCreateInfo info)
    {
        if (buffers.items.length == 0)
            return;
        assert(info.pNext is null, "a structure the hooks do not know");
        BufferCreation made = { info: info, families: Families.of(info.pQueueFamilyIndices, info.queueFamilyIndexCount) };
        made.info.pQueueFamilyIndices = null;
        buffers.put(made);
    }

    /// ditto
    void takeCreation(ref const VkSemaphoreCreateInfo info)
    {
        auto type = cast(const(VkSemaphoreTypeCreateInfo)*) info.pNext;
        assert(type !is null && type.sType == structureTypeOf!VkSemaphoreTypeCreateInfo && type.pNext is null
            && type.semaphoreType == VK_SEMAPHORE_TYPE_TIMELINE, "a semaphore the hooks do not know");
        semaphores.put(type.initialValue);
    }

    /// Keeps a recorded command.
    void takeCommand(VkCommandBuffer buffer, const(VkCommandBufferBeginInfo)* info)
    {
        NativeCommand command = { buffer: buffer, flags: info.flags };
        commands.put(command);
    }

    /// ditto
    void takeCommand(VkCommandBuffer buffer, const(VkDependencyInfo)* info)
    {
        assert(info.bufferMemoryBarrierCount == 0);
        foreach (ref b; info.pImageMemoryBarriers[0 .. info.imageMemoryBarrierCount])
        {
            assert(b.srcQueueFamilyIndex == VK_QUEUE_FAMILY_IGNORED && b.dstQueueFamilyIndex == VK_QUEUE_FAMILY_IGNORED);
            NativeCommand command = { buffer: buffer, kind: NativeCommand.Kind.imageBarrier,
                sourceStages: b.srcStageMask, sourceAccesses: b.srcAccessMask, destinationStages: b.dstStageMask,
                destinationAccesses: b.dstAccessMask, flags: info.dependencyFlags, image: cast(VkImage) b.image,
                oldLayout: b.oldLayout, newLayout: b.newLayout, range: b.subresourceRange };
            commands.put(command);
        }
        foreach (ref b; info.pMemoryBarriers[0 .. info.memoryBarrierCount])
            commands.put(NativeCommand(buffer, NativeCommand.Kind.barrier, b.srcStageMask, b.srcAccessMask,
                b.dstStageMask, b.dstAccessMask, flags: info.dependencyFlags));
    }

    /// ditto
    void takeCommand(VkCommandBuffer buffer, const(VkCopyDeviceMemoryInfoKHR)* info)
    {
        foreach (ref region; info.pRegions[0 .. info.regionCount])
        {
            NativeCommand command = { buffer: buffer, kind: NativeCommand.Kind.copyMemory,
                source: GpuRange(region.srcRange.address, region.srcRange.size),
                destination: GpuRange(region.dstRange.address, region.dstRange.size) };
            commands.put(command);
        }
    }

    /// ditto: a copy from memory to an image, or to memory from one. Which one the
    /// driver's command says, not its arguments, so the kind is the caller's.
    void takeCommand(NativeCommand.Kind kind)(VkCommandBuffer buffer, const(VkCopyDeviceMemoryImageInfoKHR)* info)
    {
        foreach (ref region; info.pRegions[0 .. info.regionCount])
        {
            NativeCommand command = { buffer: buffer, kind: kind, image: cast(VkImage) info.image, region: region };
            command.region.pNext = null;
            commands.put(command);
        }
    }

    /// ditto: a descriptor heap bound
    void takeCommand(NativeCommand.Kind kind)(VkCommandBuffer buffer, const(VkBindHeapInfoEXT)* info)
    {
        NativeCommand command = { buffer: buffer, kind: kind,
            heap: GpuRange(info.heapRange.address, info.heapRange.size),
            reserved: GpuRange(info.reservedRangeOffset, info.reservedRangeSize) };
        commands.put(command);
    }

    /// ditto: any other
    void takeOther(Args...)(string name, VkCommandBuffer buffer, Args args)
    {
        NativeCommand command = { buffer: buffer, kind: NativeCommand.Kind.other, name: name };
        size_t integers, numbers;
        void integer(uint value) { command.integers[integers++] = value; }
        void number(float value) { command.numbers[numbers++] = value; }
        foreach (arg; args)
        {
            alias A = typeof(arg);
            static if (is(A : const(VkViewport)*))
                foreach (value; [arg.x, arg.y, arg.width, arg.height, arg.minDepth, arg.maxDepth].staticArray)
                    number(value);
            else static if (is(A : const(VkRect2D)*))
                foreach (value; [arg.offset.x, arg.offset.y, arg.extent.width, arg.extent.height].staticArray)
                    integer(value);
            else static if (is(A : const(float)*))
                foreach (value; arg[0 .. 4])
                    number(value);
            else static if (is(A : const(VkPushDataInfoEXT)*))
            {
                assert(arg.offset == 0 && arg.data.size == ulong.sizeof);
                command.memory.address = *cast(const(ulong)*) arg.data.address;
            }
            else static if (is(A : const(VkRenderingInfo)*))
            {
                NativePass pass = { info: *arg };
                assert(arg.colorAttachmentCount <= pass.colors.length);
                pass.colors[0 .. arg.colorAttachmentCount] = arg.pColorAttachments[0 .. arg.colorAttachmentCount];
                if (arg.pDepthAttachment !is null)
                    pass.depth = *arg.pDepthAttachment;
                if (arg.pStencilAttachment !is null)
                    pass.stencil = *arg.pStencilAttachment;
                passes.put(pass);
            }
            else static if (is(typeof(arg.addressRange)))
            {
                command.memory = GpuRange(arg.addressRange.address, arg.addressRange.size);
                static if (is(typeof(arg.addressRange.stride)))
                    command.stride = arg.addressRange.stride;
                static if (is(typeof(arg.drawCount)))
                    integer(arg.drawCount);
                static if (is(typeof(arg.indexType)))
                    integer(arg.indexType);
            }
            else static if (is(A : ulong) && A.sizeof == ulong.sizeof)
                command.stage = arg;
            else static if (is(A : ulong))
                integer(cast(uint) arg);
            else static if (is(A == VkPipeline) || is(A == VkQueryPool))
                command.memory.address = cast(ulong) arg;
            else static if (!is(A : const(VkCopyImageInfo2)*) && !is(A : const(VkBlitImageInfo2)*))
                static assert(false, name.stringof ~ " " ~ A.stringof);
        }
        commands.put(command);
    }

    /// The injection due for `call`, if there is one.
    bool takeInjection(string call, out VkResult result, out ulong counter, out bool after)
    {
        auto held = mutex.guard();
        foreach (ref slot; injections)
            if (slot.times != 0 && slot.call == call)
            {
                if (slot.skip != 0)
                {
                    --slot.skip;
                    return false;
                }
                --slot.times;
                result = slot.result;
                counter = slot.counter;
                after = slot.after;
                return true;
            }
        return false;
    }

    /// Takes a native submission. `counterOf` says where a semaphore stands.
    void take(VkQueue queue, ref const VkSubmitInfo2 info, scope ulong delegate(VkSemaphore) nothrow @nogc counterOf)
    {
        static NativePoint point(ref const VkSemaphoreSubmitInfo s)
            => NativePoint(cast(VkSemaphore) s.semaphore, s.value, s.stageMask);

        auto held = mutex.guard();
        assert(submitCount < submits.length, "too many taken submissions");
        auto taken = &submits[submitCount++];
        *taken = CapturedSubmit(queue);
        foreach (ref buffer; info.pCommandBufferInfos[0 .. info.commandBufferInfoCount])
            taken.buffers[taken.bufferCount++] = cast(VkCommandBuffer) buffer.commandBuffer;
        foreach (ref wait; info.pWaitSemaphoreInfos[0 .. info.waitSemaphoreInfoCount])
            taken.waits[taken.waitCount++] = point(wait);
        foreach (ref signal; info.pSignalSemaphoreInfos[0 .. info.signalSemaphoreInfoCount])
        {
            taken.signals[taken.signalCount++] = point(signal);
            auto clock = clockOf(cast(VkSemaphore) signal.semaphore);
            if (!clock.modelled)
            {
                clock.modelled = true;
                clock.value = counterOf(clock.semaphore);
            }
            clock.promised = signal.value;
        }
    }

    /// Whether the driver's answers about `semaphore` are replaced or filtered.
    bool watches(VkSemaphore semaphore)
    {
        auto held = mutex.guard();
        foreach (ref clock; clocks)
            if (clock.semaphore is semaphore)
                return clock.modelled || clock.ceiling != ulong.max;
        return false;
    }

    /// What the library sees of a counter the driver gives as `native`.
    ulong shown(VkSemaphore semaphore, ulong native)
    {
        auto held = mutex.guard();
        foreach (ref clock; clocks)
            if (clock.semaphore is semaphore)
            {
                const value = clock.modelled ? clock.value : native;
                return value < clock.ceiling ? value : clock.ceiling;
            }
        return native;
    }

    /// Whether every taken submission has been reached.
    bool idle()
    {
        auto held = mutex.guard();
        foreach (ref clock; clocks)
            if (clock.modelled && clock.value < clock.promised)
                return false;
        return true;
    }

    /// Forgets a semaphore that is destroyed.
    void forget(VkSemaphore semaphore)
    {
        auto held = mutex.guard();
        foreach (ref clock; clocks)
            if (clock.semaphore is semaphore)
                clock = Clock.init;
    }

    private Clock* clockOf(VkSemaphore semaphore) return
    {
        foreach (ref clock; clocks)
            if (clock.semaphore is semaphore)
                return &clock;
        foreach (ref clock; clocks)
            if (clock.semaphore is null)
            {
                clock.semaphore = semaphore;
                return &clock;
            }
        assert(0, "too many watched timelines");
    }

}

/// A timeline's semaphore.
VkSemaphore semaphoreOf(const(Timeline)* timeline) @system nothrow @nogc
{
    import sparkles.rhi.vulkan.state : st;

    return cast(VkSemaphore) st(timeline).native.semaphore;
}

/// Sleeps briefly, between two looks at a modelled clock.
package(sparkles.rhi) void brieflySleep() @system nothrow @nogc
{
    static shared uint never;
    cast(void) waitWhileUntil(never, 0u, MonoTime.currTime + 1.msecs);
}

/// Writes down what a device is opened with, from what the driver is given.
package(sparkles.rhi) void takeDevice(ref TestHooks hooks, ref const VkDeviceCreateInfo info) @system nothrow
{
    import std.meta : AliasSeq;
    import std.string : fromStringz;

    void collect(T)(ref const T part)
    {
        static foreach (name; __traits(allMembers, T))
            static if (name != "sType" && name != "pNext")
                if (__traits(getMember, part, name) != VK_FALSE)
                    hooks.enabledFeatures ~= name;
    }

    hooks.enabledExtensions = hooks.enabledFeatures = null;
    hooks.enabledQueues = null;
    foreach (ref queues; info.pQueueCreateInfos[0 .. info.queueCreateInfoCount])
        hooks.enabledQueues ~= [queues.queueFamilyIndex, queues.queueCount];
    foreach (name; info.ppEnabledExtensionNames[0 .. info.enabledExtensionCount])
        hooks.enabledExtensions ~= name.fromStringz.idup;
    if (info.pEnabledFeatures !is null)
        collect(*info.pEnabledFeatures);
    for (auto at = cast(const(VkBaseInStructure)*) info.pNext; at !is null; at = at.pNext)
    {
        bool known = at.sType == structureTypeOf!VkPhysicalDeviceFeatures2;
        if (known)
            collect((cast(const(VkPhysicalDeviceFeatures2)*) at).features);
        static foreach (T; AliasSeq!(VkPhysicalDeviceVulkan11Features, VkPhysicalDeviceVulkan12Features,
                VkPhysicalDeviceVulkan13Features, VkPhysicalDeviceVulkan14Features,
                VkPhysicalDeviceDescriptorHeapFeaturesEXT, VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR,
                VkPhysicalDeviceShaderUntypedPointersFeaturesKHR, VkPhysicalDeviceUnifiedImageLayoutsFeaturesKHR,
                VkPhysicalDeviceMeshShaderFeaturesEXT))
            if (at.sType == structureTypeOf!T)
            {
                known = true;
                collect(*cast(const(T)*) at);
            }
        if (!known)
            hooks.enabledFeatures ~= "a structure the hooks do not know";
    }
}
