/**
The Vulkan backend's objects, its one way to the driver, and the mapping of
native results.

Each object has a host part, which its destruction frees at once, and a
$(LREF NativePart), whose release a lost device defers to its drain (RHQ8).
Everything a release needs is allocated with the object, so that no
destruction can fail.
*/
module sparkles.rhi.vulkan.state;

import sparkles.base.sync.mutex : Mutex;
import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.format : Format;
import sparkles.rhi.host : callBack, countIn, Inside, notInCallback, Pinned, Uses;
import sparkles.rhi.observation : Counter, LossMark, NativeResult;
import sparkles.rhi.record : CommandRecord;
import sparkles.rhi.stages : QueueKind, Stage;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.descriptors : HeapShape;
import sparkles.rhi.vulkan.loader : DeviceCommands, fieldName, InstanceCommands;
import sparkles.rhi.vulkan.waits : PendingWaits;
import sparkles.vulkan.result : resultName;
import sparkles.vulkan.vulkan_c;

version (RhiTestHooks)
{
    import std.traits : Parameters;

    import sparkles.rhi.vulkan.hooks : Act, Bind, brieflySleep, Gate, insideDriver, MarkReading, NativeCommand,
        NativeQueue, TestHooks;
}

package(sparkles.rhi) @system nothrow @nogc:

// ---------------------------------------------------------------------------
// Objects

/// How a lost device's drain stands.
enum Phase : uint
{
    undrained,
    drained,
    quarantined,
}

/// A device.
struct DeviceState
{
    VkInstance instance;
    VkDebugUtilsMessengerEXT messenger;
    PFN_vkDestroyDebugUtilsMessengerEXT destroyMessenger;
    VkPhysicalDevice physical;
    VkDevice handle;
    InstanceCommands instanceCommands;
    DeviceCommands commands;

    Diagnostics diagnostics;
    DeviceCaps caps; /// All but `status`.
    ulong generation;
    VkPhysicalDeviceMemoryProperties memory;
    VkFormatFeatureFlags2[formatCountOf] formatFeatures;
    uint textureMemoryType;
    HeapShape[2] descriptorShapes; /// Of the textures', and of the samplers' heaps.

    uint[3] families; /// The queue families in use, `familyCount` of them.
    uint familyCount; /// ditto
    QueueState[] queues;

    LossMark loss;
    private shared uint phaseWord;
    shared uint alive; /// Objects made and not destroyed.
    shared uint allocations; /// Native memory allocations not yet freed.
    uint maxAllocations; /// How many of them the driver allows.
    Uint32x2 maxAttachment; /// The largest texture a pass may draw into.
    WorkgroupLimits[3] workgroups; /// Of the compute, the task and the mesh stage.

    /// Guards the two lists below, and each timeline's `waits`. Taken by
    /// `registry` alone, which asks for the pin RHG3 wants.
    private Mutex registryLock;
    TimelineState* timelines;
    NativePart* firstDeferred; /// In the order of their destructions.
    NativePart* lastDeferred; /// ditto

    NativeHeap* spare; /// Memory of the device's own, `noIndicesSize` bytes.
    ulong noIndices; /// Its address, bound where a draw has an empty range of indices (RHB3).

    bool recordAccesses; /// Keep `CommandRecord`s.
    version (RhiTestHooks) TestHooks* hooks;

nothrow @nogc:
    /// Where the drain stands.
    Phase phase() => cast(Phase) NativePlatform.load!(Order.seqCst)(phaseWord);

    /// Leaves `undrained` for `next`, once.
    bool leaveUndrained(Phase next)
    {
        uint expected = Phase.undrained;
        return NativePlatform.cas!(Order.seqCst)(phaseWord, expected, cast(uint) next);
    }

    /// How a resource shared by every queue family says so (RHB4).
    VkSharingMode sharing() const
        => familyCount > 1 ? VK_SHARING_MODE_CONCURRENT : VK_SHARING_MODE_EXCLUSIVE;
}

/// How many bytes the device binds in place of an empty range of indices.
enum uint noIndicesSize = 64;

/// What a stage's workgroup may be at most (RHP4).
struct WorkgroupLimits
{
    Uint32x3 size;
    uint invocations;

    /// Whether one of `size` is no more, none of its sides being zero.
    bool holds(Uint32x3 size) const @safe pure nothrow @nogc
        => size.x <= this.size.x && size.y <= this.size.y && size.z <= this.size.z
            && ulong(size.x) * size.y <= invocations / size.z;
}

/// A lock of the library, held until destroyed.
struct Held
{
@system nothrow @nogc:
    private DeviceState* device;
    private Mutex* mutex;
    private ulong handle;

    @disable this(this);

    ~this()
    {
        if (mutex is null)
            return;
        version (RhiTestHooks)
            if (device.hooks !is null && handle == registryHandle(*device))
                device.hooks.holdsRegistry = false;
        note(*device, "unlock", handle);
        mutex.unlock();
    }
}

/// Takes `mutex`, which the tests know by `handle`. Whoever calls is pinned for
/// its own whole call and shows it: a wait for a lock blocks the thread (RHG3).
private Held hold(ref DeviceState d, ref Mutex mutex, ulong handle, ref const Pinned)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
            d.hooks.noteAttempt(handle);
    mutex.lock();
    note(d, "lock", handle);
    version (RhiTestHooks)
        if (d.hooks !is null && handle == registryHandle(d))
            d.hooks.holdsRegistry = true;
    return Held(&d, &mutex, handle);
}

/// Takes the lock over the device's own lists.
Held registry(ref DeviceState d, ref const Pinned pinned) => hold(d, d.registryLock, registryHandle(d), pinned);

/// What the tests know the registry's lock by.
ulong registryHandle(ref DeviceState d) => cast(ulong) &d;

/// Takes the lock of a queue that several threads use; holds nothing of any other.
Held lockQueue(ref DeviceState d, ref QueueState queue, ref const Pinned pinned)
    => queue.serialized ? hold(d, queue.mutex, cast(ulong) queue.handle, pinned) : Held.init;

/// Writes `name` down among the native calls, for the tests.
void note(ref DeviceState d, string name, ulong handle = 0)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
            d.hooks.note(name, handle);
}

private enum formatCountOf = DeviceCaps.init.formatTable.length;

/// A queue, and what its submissions are written into.
struct QueueState
{
    VkQueue handle;
    QueueKind kind;
    uint family;
    uint index;
    VkCommandBufferSubmitInfo[] buffers;
    VkSemaphoreSubmitInfo[] waits;
    /// Whether several threads submit at once (RHG3); `lockQueue` serializes them.
    bool serialized;
    private Mutex mutex;
}

/// Native objects awaiting release, and how to release them.
struct NativePart
{
    NativePart* next;
    void function(ref DeviceState, NativePart*) nothrow @nogc release;
}

/// A timeline.
struct TimelineState
{
    DeviceState* device;
    NativeTimeline* native;
    uint queue;
    Counter counter;
    shared ulong accepted; /// The greatest value an accepted submission signals.
    /// The same, or what a `submit` in progress is about to signal.
    shared ulong signalling;
    PendingWaits waits; /// Those for this timeline.
    Uses uses;
    TimelineState* previous; /// The device's list.
    TimelineState* next; /// ditto
}

/// ditto
struct NativeTimeline
{
    NativePart part;
    VkSemaphore semaphore;
}

/// A GPU heap.
struct HeapState
{
    DeviceState* device;
    NativeHeap* native;
}

/// ditto
struct NativeHeap
{
    NativePart part;
    VkBuffer buffer;
    VkDeviceMemory memory;
}

/// A texture heap.
struct TextureHeapState
{
    DeviceState* device;
    NativeTextureHeap* native;
    Uses uses;
}

/// ditto
struct NativeTextureHeap
{
    NativePart part;
    VkDeviceMemory memory;
}

/// A texture.
struct TextureState
{
    DeviceState* device;
    NativeTexture* native;
    TextureDesc desc;
    Uses uses;
}

/// ditto
struct NativeTexture
{
    NativePart part;
    VkImage image;
}

/// A render view.
struct RenderViewState
{
    DeviceState* device;
    NativeView* native;
    Format format; /// Its texture's.
    Uint32x2 extent; /// Its level's.
    Subresource part;
    Uses uses;
}

/**
What a view shows and a synchronized access touches: a level of an array layer,
with every aspect of its format, and every depth of a volume's level (RHI-D253).
*/
@safe struct Subresource
{
    const(TextureState)* texture; /// Only to be compared: a view may outlive it.
    uint mipLevel;
    uint layer; /// Zero for a volume.
}

/// The native half of a view.
struct NativeView
{
    NativePart part;
    VkImageView view;
}

/// A descriptor heap, of textures or of samplers.
struct DescriptorHeapState
{
    DeviceState* device;
    NativeHeap* native;
    uint capacity;
    size_t stride; /// From one slot to the next.
    ubyte[] shadow; /// The slots, in memory that is quick to read.
    ubyte* mapped; /// The slots where the GPU reads them.
    ulong address; /// ditto
    Uses uses;
}

/// A PSO.
struct PsoState
{
    DeviceState* device;
    NativePso* native;
    VkPipelineBindPoint bindPoint;
    bool readsRoot; /// As its description says (RHP11); the debug mode checks roots by it.
    Uses uses;
}

/// ditto
struct NativePso
{
    NativePart part;
    VkPipeline pipeline;
}

/// A depth and stencil state, which has no native half.
struct DepthStencilObject
{
    DeviceState* device;
    DepthStencilDesc desc;
    Uses uses;
}

/// A command pool.
struct PoolState
{
    DeviceState* device;
    NativePool* native;
    uint queue;
    Stage offered; /// The stages its queue offers.
    BufferChunk* firstChunk; /// The buffers, in the order they are handed out.
    BufferChunk* chunk; /// The one in use.
    uint used; /// How many of it are.
    BufferState overflow; /// Handed out past the reservation (RHC11).
    uint commandsLeft;
    uint commandCount; /// What `commandsLeft` is reset to.
    uint timestamps; /// Slots of each buffer.
    CommandRecord[] records;
    uint recordCount;
    Uses uses;
}

/// ditto
struct NativePool
{
    NativePart part;
    VkCommandPool pool;
    QueryChunk* queries; /// What the timestamps are written to.
}

/// The timestamp slots of one chunk of buffers.
struct QueryChunk
{
    QueryChunk* next;
    VkQueryPool pool;
}

/// Those of one buffer.
struct TimestampSlots
{
    VkQueryPool pool; /// Null where there are none.
    uint first;
    bool[] written; /// Each since the recording began.
}

/// Some of a pool's buffers, made together.
struct BufferChunk
{
    BufferChunk* next;
    BufferState[] buffers;
    bool[] written; /// Of all their timestamp slots.
}

/// What may be done with a command buffer.
enum BufferPhase : ubyte
{
    idle,
    recording,
    executable,
    accepted,
}

/// A command buffer.
struct BufferState
{
    PoolState* pool;
    VkCommandBuffer handle;
    TimestampSlots slots;
    BufferPhase phase;
    GpuError poison; /// The first failure (RHC11).
    bool named; /// By the submission being checked.
    bool inPass; /// Between `beginRenderPass` and `endRenderPass`.
    uint firstRecord; /// One more than an index in the pool's records.
    uint lastRecord; /// ditto

    /// Whether it stands for a failed `beginCommands`: no recording, and so
    /// without a phase, only a pool and an error (RHC11).
    bool isOverflow() const return @system nothrow @nogc => &this is &pool.overflow;
}

DeviceState* st(Device* p) => cast(DeviceState*) p;
TimelineState* st(Timeline* p) => cast(TimelineState*) p;
const(TimelineState)* st(const(Timeline)* p) => cast(const(TimelineState)*) p;
HeapState* st(GpuHeapOwner* p) => cast(HeapState*) p;
TextureHeapState* st(TextureHeapOwner* p) => cast(TextureHeapState*) p;
TextureState* st(Texture* p) => cast(TextureState*) p;
RenderViewState* st(RenderView* p) => cast(RenderViewState*) p;
PsoState* st(Pso* p) => cast(PsoState*) p;
DepthStencilObject* st(DepthStencilState* p) => cast(DepthStencilObject*) p;
DescriptorHeapState* st(TextureDescriptorHeap* p) => cast(DescriptorHeapState*) p;
DescriptorHeapState* st(SamplerDescriptorHeap* p) => cast(DescriptorHeapState*) p;
PoolState* st(CommandPool* p) => cast(PoolState*) p;
BufferState* st(CommandBuffer* p) => cast(BufferState*) p;

// ---------------------------------------------------------------------------
// Destruction

/// Releases the native half of an object that was made.
void releaseNative(ref DeviceState d, NativePart* part, ref const Pinned pinned)
{
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, cast(uint) -1);
    discard(d, part, pinned);
}

/// Releases `part`, which a failed creation may have left half made, at once on
/// a live or a drained device, at the drain on a lost one, and never on a
/// quarantined one (RHQ8, RHQ15).
void discard(ref DeviceState d, NativePart* part, ref const Pinned pinned)
{
    version (RhiTestHooks)
        if (d.hooks !is null && d.hooks.captureDestruction)
        {
            d.hooks.note("captured destruction", cast(ulong) part);
            auto held = registry(d, pinned);
            defer(d, part);
            return;
        }
    if (isLost!"releasing"(d))
    {
        auto held = registry(d, pinned);
        final switch (d.phase)
        {
        case Phase.undrained:
            defer(d, part);
            return;
        case Phase.quarantined:
            dropNative(part);
            return;
        case Phase.drained:
            break;
        }
    }
    part.release(d, part);
}

private void defer(ref DeviceState d, NativePart* part)
{
    note(d, "list", registryHandle(d));
    (d.lastDeferred is null ? d.firstDeferred : d.lastDeferred.next) = part;
    d.lastDeferred = part;
}

/// Frees the host's record of native objects that live on for good.
void dropNative(NativePart* part)
{
    import core.stdc.stdlib : free;

    free(part);
}

/// Runs the deferred releases, in the order of their destructions.
void drainDeferred(ref DeviceState d)
{
    while (d.firstDeferred !is null)
    {
        auto part = d.firstDeferred;
        d.firstDeferred = part.next;
        part.release(d, part);
    }
    d.lastDeferred = null;
}

/// Puts a new timeline into the device's list.
void link(ref DeviceState d, TimelineState* t, ref const Pinned pinned)
{
    auto held = registry(d, pinned);
    note(d, "list", registryHandle(d));
    t.next = d.timelines;
    if (d.timelines !is null)
        d.timelines.previous = t;
    d.timelines = t;
}

/// Takes `t` out of it, and out of every record of who waits for what.
void unlink(ref DeviceState d, TimelineState* t, ref const Pinned pinned)
{
    auto held = registry(d, pinned);
    note(d, "list", registryHandle(d));
    (t.previous is null ? d.timelines : t.previous.next) = t.next;
    if (t.next !is null)
        t.next.previous = t.previous;
    for (auto other = d.timelines; other !is null; other = other.next)
        other.waits.forget(t);
}

// ---------------------------------------------------------------------------
// The driver

/// Visits one object's count; `countIn` says what for.
private struct One
{
    Uses* uses;
    void each(scope void delegate(ref Uses) nothrow @nogc visit) @system nothrow @nogc => visit(*uses);
}

/**
How a call gets into the objects it names that another thread may destroy: it
counts itself into each, and then reads the loss mark (RHQ16). Every call that
reads such an object's host state starts with this, those that record commands
included, and reads nothing of it if the answer is `lost`. The count needs no
lock, so RHG3 lets recording take it.
*/
auto enter(ref DeviceState d, ref Uses uses) => enterAll(d, One(&uses));

/// ditto: into all that `names.each` visits.
auto enterAll(Names)(ref DeviceState d, Names names)
{
    return countIn(names, () {
        pass!"entering"(d);
        return isLost!"admission"(d);
    });
}

/// Reads the loss mark, at a place the tests can name: they may mark the loss,
/// or a quarantine, just before or just after it (RHQ9). The library reads it
/// nowhere else, but for `judge`, which has its own place.
bool isLost(string reading)(ref DeviceState d)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
        {
            act!reading(d, before: true);
            const lost = d.loss.isSet;
            static if (reading == "afterSlice")
                note(d, "loss mark", lost);
            act!reading(d, before: false);
            return lost;
        }
    return d.loss.isSet;
}

/// Does what a test asked for around a reading of the loss mark.
void act(string reading)(ref DeviceState d, bool before)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
            final switch (d.hooks.takeAct(__traits(getMember, MarkReading, reading), before))
            {
            case Act.nothing:
                break;
            case Act.loss:
                d.loss.set();
                break;
            case Act.quarantine:
                import sparkles.rhi.vulkan.queue : quarantine, quarantineDevice;

                d.loss.set();
                // The thread that reads the mark may hold the lock already.
                if (d.hooks.holdsRegistry)
                    cast(void) quarantine(d);
                else
                    cast(void) quarantineDevice(cast(Device*) &d);
            }
}

/// What a test makes of the instance or global command `name`, if anything.
bool injected(string name)(ref DeviceState d, out VkResult result)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
        {
            ulong counter;
            bool after;
            return d.hooks.takeInjection(name, result, counter, after);
        }
    return false;
}

/// The allocator every object is made and destroyed with: null, but for a test
/// that counts what the driver asks for (RHG8).
VkAllocationCallbacks* allocatorOf(ref DeviceState d)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
            return d.hooks.allocator;
    return null;
}

/// Calls the device command `name`.
auto native(string name, Args...)(ref DeviceState d, Args args)
{
    notInCallback;
    version (RhiTestHooks)
        if (d.hooks !is null)
        {
            ++insideDriver;
            scope (exit)
                --insideDriver;
            return hooked!name(d, args);
        }
    return __traits(getMember, d.commands, fieldName(name))(args);
}

/// Calls the driver, with the test's allocator where the command takes one.
version (RhiTestHooks) private auto driver(string name, Args...)(ref DeviceState d, Args args)
{
    enum field = fieldName(name);
    Parameters!(typeof(*__traits(getMember, d.commands, field))) given;
    static foreach (i; 0 .. Args.length)
        static if (is(typeof(given[i]) == VkAllocationCallbacks*))
            given[i] = allocatorOf(d);
        else
            given[i] = args[i];
    return __traits(getMember, d.commands, field)(given);
}

version (RhiTestHooks) private auto hooked(string name, Args...)(ref DeviceState d, Args args)
{
    alias R = typeof(driver!name(d, args));
    enum bool records = name == "BeginCommandBuffer" || name == "EndCommandBuffer"
        || name == "ResetCommandPool" || name[0 .. 3] == "Cmd";

    // What a test sees is read from what the driver is given, here and nowhere
    // earlier: a fault in between would not show otherwise (RHQ9).
    static if (name == "QueueSubmit2")
        if (d.hooks.captureSubmits)
        {
            VkResult failure;
            ulong ignored;
            bool taken;
            const failed = d.hooks.takeInjection(name, failure, ignored, taken);
            if (!failed || taken)
                foreach (ref info; args[2][0 .. args[1]])
                    d.hooks.take(args[0], info, (VkSemaphore s) {
                        ulong current;
                        d.commands.getSemaphoreCounterValue(d.handle, s, &current);
                        return current;
                    });
            d.hooks.note("captured submission", cast(ulong) args[0]);
            return failed ? failure : cast(VkResult) VK_SUCCESS;
        }
    static if (name == "CreateBuffer" || name == "CreateImage" || name == "CreateSemaphore")
        d.hooks.takeCreation(*args[1]);
    static if (name == "BindBufferMemory" || name == "BindImageMemory")
        d.hooks.binds.put(Bind(cast(ulong) args[1], args[2], args[3]));
    static if (name == "BeginCommandBuffer" || name == "CmdPipelineBarrier2" || name == "CmdCopyMemoryKHR")
        d.hooks.takeCommand(args);
    else static if (name == "CmdCopyMemoryToImageKHR")
        d.hooks.takeCommand!(NativeCommand.Kind.imageUpload)(args);
    else static if (name == "CmdCopyImageToMemoryKHR")
        d.hooks.takeCommand!(NativeCommand.Kind.imageReadback)(args);
    else static if (name == "CmdBindResourceHeapEXT")
        d.hooks.takeCommand!(NativeCommand.Kind.textureHeap)(args);
    else static if (name == "CmdBindSamplerHeapEXT")
        d.hooks.takeCommand!(NativeCommand.Kind.samplerHeap)(args);
    else static if (name[0 .. 3] == "Cmd")
        d.hooks.takeOther(name[3 .. $], args);

    // A wait writes itself down with its timeouts (`waitTimeline`).
    static if (name == "AllocateMemory")
        d.hooks.noteAllocation(args[1].memoryTypeIndex, args[1].allocationSize);
    else static if (name != "WaitSemaphores")
    {
        static if (args.length > 1 && is(typeof(cast(ulong) args[1])))
            d.hooks.note(name, cast(ulong) args[1]);
        else
            d.hooks.note(name);
    }

    static if (is(R == VkResult))
    {
        VkResult result;
        ulong counter;
        bool after;
        if (d.hooks.takeInjection(name, result, counter, after))
        {
            if (after)
                cast(void) driver!name(d, args);
            static if (name == "GetSemaphoreCounterValue")
                *args[2] = counter;
            else static if (name == "GetQueryPoolResults")
            {
                auto got = cast(ulong*) args[5];
                got[0] = counter;
                got[1] = d.hooks.timeIsThere;
            }
            return result;
        }
    }

    static if (records)
        if (d.hooks.captureRecording)
        {
            static if (is(R == void))
                return;
            else
                return cast(VkResult) VK_SUCCESS;
        }

    static if (name == "GetSemaphoreCounterValue")
    {
        const read = driver!name(d, args);
        if (read == VK_SUCCESS)
            *args[2] = d.hooks.shown(args[1], *args[2]);
        return read;
    }
    else static if (name == "WaitSemaphores")
    {
        import core.time : MonoTime, nsecs;
        import sparkles.rhi.host : nanosecondsSince;

        auto semaphore = cast(VkSemaphore) args[1].pSemaphores[0];
        if (!d.hooks.watches(semaphore))
            return driver!name(d, args);
        // What is withheld or modelled is withheld from a wait too, which then
        // takes its whole timeout.
        const start = MonoTime.currTime;
        for (;;)
        {
            ulong value;
            const read = d.commands.getSemaphoreCounterValue(d.handle, semaphore, &value);
            if (read != VK_SUCCESS)
                return read;
            if (d.hooks.shown(semaphore, value) >= args[1].pValues[0])
                return cast(VkResult) VK_SUCCESS;
            if (nanosecondsSince(start) >= args[2])
                return cast(VkResult) VK_TIMEOUT;
            brieflySleep();
        }
    }
    else static if (name == "DeviceWaitIdle")
    {
        import core.time : MonoTime, seconds;

        const result2 = driver!name(d, args);
        // A taken submission the test never lets through ends the wait with a
        // failure, so that the test fails instead of hanging.
        const limit = MonoTime.currTime + 5.seconds;
        while (result2 == VK_SUCCESS && !d.hooks.idle && !d.loss.isSet)
        {
            if (MonoTime.currTime > limit)
                return VK_ERROR_UNKNOWN;
            brieflySleep();
        }
        return result2;
    }
    else static if (name == "GetDeviceQueue")
    {
        driver!name(d, args);
        d.hooks.queues.put(NativeQueue(args[1], args[2], *args[3]));
    }
    else
    {
        static if (name == "DestroySemaphore")
            d.hooks.forget(args[1]);
        return driver!name(d, args);
    }
}

/// A call comes to where a test may hold it.
void pass(string gate)(ref DeviceState d)
{
    version (RhiTestHooks)
        if (d.hooks !is null)
            d.hooks.pass(__traits(getMember, Gate, gate));
}

// ---------------------------------------------------------------------------
// Diagnostics and results

/// Hands the callback `parts`, joined (RHG2).
void report(ref const Diagnostics to, scope const(char)[][] parts...)
{
    if (to.callback is null)
        return;
    char[2048] text = void;
    size_t length;
    foreach (part; parts)
    {
        const n = part.length < text.length - length ? part.length : text.length - length;
        text[length .. length + n] = part[0 .. n];
        length += n;
    }
    callBack({ to.callback(cast(void*) to.context, text[0 .. length]); });
}

/// What a native failure of a submission, a wait, a counter read or a
/// recording amounts to (RHQ14).
NativeResult submissionResult(VkResult result) @safe pure
{
    switch (result)
    {
    case VK_SUCCESS:
        return NativeResult.accepted;
    case VK_ERROR_OUT_OF_HOST_MEMORY, VK_ERROR_OUT_OF_DEVICE_MEMORY:
        return NativeResult.outOfMemory;
    default:
        return NativeResult.lost;
    }
}

/// The error of a failed native call that RHQ14's mapping covers: memory, or
/// the device's loss, which this marks.
GpuError mapFailure(ref DeviceState d, VkResult result, string operation)
{
    final switch (submissionResult(result))
    {
    case NativeResult.accepted:
        return GpuError.none;
    case NativeResult.outOfMemory:
        d.diagnostics.report(operation, ": ", resultName(result));
        return GpuError.outOfMemory;
    case NativeResult.lost, NativeResult.notMade:
        lose(d, operation, result);
        return GpuError.deviceLost;
    }
}

/// Marks `d` lost for a native result.
void lose(ref DeviceState d, string operation, VkResult result)
{
    d.loss.set();
    d.diagnostics.report(operation, ": ", resultName(result), "; the device is lost");
}

/// The error of a native call that makes an object: only loss marks the device.
/// The report names it, since a null handle cannot (RHG1).
GpuError creationError(ref DeviceState d, VkResult result, string operation)
{
    GpuError error;
    switch (result)
    {
    case VK_SUCCESS:
        return GpuError.none;
    case VK_ERROR_OUT_OF_HOST_MEMORY, VK_ERROR_OUT_OF_DEVICE_MEMORY, VK_ERROR_TOO_MANY_OBJECTS,
        VK_ERROR_MEMORY_MAP_FAILED:
        error = GpuError.outOfMemory;
        break;
    case VK_ERROR_DEVICE_LOST:
        d.loss.set();
        error = GpuError.deviceLost;
        break;
    default:
        error = GpuError.driverError;
    }
    d.diagnostics.report(operation, ": ", resultName(result), " (", nameOf(error), ")");
    return error;
}

/// The null of a call that returns a handle and fails with `error`, which the
/// callback is told (RHG1).
T* refused(T)(ref DeviceState d, string call, GpuError error, string why)
{
    d.diagnostics.report(call, ": ", why, " (", nameOf(error), ")");
    return null;
}

/// ditto: for the device's loss, and for the host's memory
T* lostNull(T)(ref DeviceState d, string call) => refused!T(d, call, GpuError.deviceLost, "the device is lost");
T* hostFull(T)(ref DeviceState d, string call) /// ditto
    => refused!T(d, call, GpuError.outOfMemory, "the host is out of memory");

/// A value's name in the API.
string nameOf(GpuError error) @safe pure
{
    final switch (error)
    {
        static foreach (name; __traits(allMembers, GpuError))
    case __traits(getMember, GpuError, name):
            return name;
    }
}
