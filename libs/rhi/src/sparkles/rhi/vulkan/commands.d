/**
Command pools, what every command goes through, and the commands that name only
addresses: barriers and copies between GPU heaps
($(LINK2 ../../../../../docs/specs/rhi/commands.md, commands and
synchronization)).

No recording call takes a lock or allocates (RHG3, RHG8). Each one passes
`admit`, or `naming` where it names an object: a command is dropped once the
buffer is poisoned or the device lost, and is counted against the pool's
reservation.
*/
module sparkles.rhi.vulkan.commands;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.host : make, makeArray, Pinned, unmake, unmakeArray, Uses;
import sparkles.rhi.record : CommandKind, CommandRecord, CommandRecords;
import sparkles.rhi.stages : Access, BarrierSide, effectiveScope, offeredStages, Stage;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.convert : accessesOf, stagesOf;
import sparkles.rhi.vulkan.state;
import sparkles.rhi.vulkan.timestamps : dropSlots, makeSlots, releaseSlots, resetSlots;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

CommandPool* createCommandPool(Device* device, ref const CommandPoolDesc desc)
{
    const pinned = Pinned.enter();
    auto d = st(device);
    enum call = "createCommandPool";
    if (isLost!"admission"(*d))
        return lostNull!CommandPool(*d, call);
    if (desc.queue >= d.queues.length)
        return refused!CommandPool(*d, call, GpuError.invalidArgument, "no such queue");
    auto state = make!PoolState();
    auto part = make!NativePool();
    const room = state !is null && part !is null;
    auto error = room ? GpuError.none : GpuError.outOfMemory;
    if (!room)
        cast(void) hostFull!CommandPool(*d, call);
    else
    {
        auto info = vkInfo(VkCommandPoolCreateInfo(queueFamilyIndex: d.queues[desc.queue].family));
        error = creationError(*d, native!"CreateCommandPool"(*d, d.handle, &info, null, &part.pool),
            "vkCreateCommandPool");
    }
    if (part !is null)
        part.part.release = &releasePool;
    if (error == GpuError.none)
    {
        state.device = d;
        state.native = part;
        state.queue = desc.queue;
        state.offered = offeredStages(d.queues[desc.queue].kind, d.caps.meshShading);
        state.timestamps = desc.timestamps;
        error = grow(*state, desc.commandBuffers, desc.commands);
    }
    if (error != GpuError.none)
    {
        if (part !is null)
            discard(*d, &part.part, pinned);
        unmake(state);
        return null;
    }
    state.chunk = state.firstChunk;
    state.commandsLeft = state.commandCount;
    state.overflow = BufferState(pool: state, poison: GpuError.outOfMemory);
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return cast(CommandPool*) state;
}

/// Adds room, all of it or none.
private GpuError grow(ref PoolState pool, uint buffers, uint commands)
{
    auto d = pool.device;
    static GpuError full(ref DeviceState d)
    {
        cast(void) hostFull!CommandPool(d, "a command pool's reservation");
        return GpuError.outOfMemory;
    }

    if (commands > uint.max - pool.commandCount)
        return full(*d);
    CommandRecord[] records;
    bool ok = true;
    if (d.recordAccesses)
        records = makeArray!CommandRecord(cast(size_t) pool.commandCount + commands, ok);
    if (!ok)
        return full(*d);
    if (buffers != 0)
    {
        auto chunk = make!BufferChunk();
        bool a, b;
        if (chunk !is null)
            chunk.buffers = makeArray!BufferState(buffers, a);
        auto handles = makeArray!VkCommandBuffer(buffers, b);
        GpuError error;
        if (chunk is null || !a || !b)
            error = full(*d);
        else if ((error = makeSlots(pool, *chunk)) == GpuError.none)
        {
            auto info = vkInfo(VkCommandBufferAllocateInfo(commandPool: pool.native.pool,
                level: VK_COMMAND_BUFFER_LEVEL_PRIMARY, commandBufferCount: buffers));
            error = creationError(*d, native!"AllocateCommandBuffers"(*d, d.handle, &info, handles.ptr),
                "vkAllocateCommandBuffers");
        }
        if (error != GpuError.none)
        {
            if (chunk !is null)
                dropSlots(pool, *chunk);
            unmakeArray(handles);
            unmakeArray(records);
            if (chunk !is null)
            {
                unmakeArray(chunk.buffers);
                unmakeArray(chunk.written);
            }
            unmake(chunk);
            return error;
        }
        foreach (i, ref buffer; chunk.buffers)
            buffer = BufferState(pool: &pool, handle: handles[i], slots: buffer.slots);
        unmakeArray(handles);
        auto end = &pool.firstChunk;
        while (*end !is null)
            end = &(*end).next;
        *end = chunk;
    }
    if (d.recordAccesses)
    {
        records[0 .. pool.recordCount] = pool.records[0 .. pool.recordCount];
        unmakeArray(pool.records);
        pool.records = records;
    }
    pool.commandCount += commands;
    pool.commandsLeft += commands;
    return GpuError.none;
}

GpuError reservePool(CommandPool* commandPool, uint buffers, uint commands)
{
    auto pool = st(commandPool);
    if (isLost!"admission"(*pool.device))
        return GpuError.deviceLost;
    const error = grow(*pool, buffers, commands);
    if (pool.chunk is null)
        pool.chunk = pool.firstChunk;
    return error;
}

private void releasePool(ref DeviceState d, NativePart* part)
{
    auto pool = cast(NativePool*) part;
    releaseSlots(d, *pool);
    if (pool.pool !is null)
        native!"DestroyCommandPool"(d, d.handle, pool.pool, null);
    unmake(pool);
}

void destroyCommandPool(CommandPool* commandPool)
{
    auto pool = st(commandPool);
    if (pool is null)
        return;
    const pinned = Pinned.enter();
    pool.uses.drain();
    releaseNative(*pool.device, &pool.native.part, pinned);
    while (pool.firstChunk !is null)
    {
        auto chunk = pool.firstChunk;
        pool.firstChunk = chunk.next;
        unmakeArray(chunk.buffers);
        unmakeArray(chunk.written);
        unmake(chunk);
    }
    unmakeArray(pool.records);
    unmake(pool);
}

GpuError resetCommandPool(CommandPool* commandPool)
{
    auto pool = st(commandPool);
    auto d = pool.device;
    if (isLost!"admission"(*d))
        return GpuError.deviceLost;
    const result = native!"ResetCommandPool"(*d, d.handle, pool.native.pool, 0u);
    if (result != VK_SUCCESS)
        return mapFailure(*d, result, "vkResetCommandPool");
    for (auto chunk = pool.firstChunk; chunk !is null; chunk = chunk.next)
        foreach (ref buffer; chunk.buffers)
            buffer = BufferState(pool: pool, handle: buffer.handle, slots: buffer.slots);
    pool.chunk = pool.firstChunk;
    pool.used = 0;
    pool.commandsLeft = pool.commandCount;
    pool.recordCount = 0;
    return GpuError.none;
}

/// Past the reservation, the pool's overflow buffer, which stands for the
/// failure and records nothing (RHC11).
CommandBuffer* beginCommands(CommandPool* commandPool)
{
    auto pool = st(commandPool);
    auto d = pool.device;
    while (pool.chunk !is null && pool.used == pool.chunk.buffers.length && pool.chunk.next !is null)
    {
        pool.chunk = pool.chunk.next;
        pool.used = 0;
    }
    if (pool.chunk is null || pool.used == pool.chunk.buffers.length)
    {
        d.diagnostics.report("beginCommands: more command buffers than the pool reserved; see reservePool");
        return cast(CommandBuffer*) &pool.overflow;
    }
    auto buffer = &pool.chunk.buffers[pool.used++];
    buffer.phase = BufferPhase.recording;
    // Before anything can fail: no slot has a time of an earlier use (RHC8).
    buffer.slots.written[] = false;
    if (isLost!"recording"(*d))
        buffer.poison = GpuError.deviceLost;
    else
    {
        auto info = vkInfo(VkCommandBufferBeginInfo(flags: VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT));
        const result = native!"BeginCommandBuffer"(*d, buffer.handle, &info);
        if (result != VK_SUCCESS)
            buffer.poison = mapFailure(*d, result, "vkBeginCommandBuffer");
        else
            resetSlots(*buffer);
    }
    return cast(CommandBuffer*) buffer;
}

GpuError endCommands(CommandBuffer* commands)
{
    auto buffer = st(commands);
    auto d = buffer.pool.device;
    if (!buffer.isOverflow)
    {
        if (buffer.phase != BufferPhase.recording)
            return GpuError.invalidArgument;
        buffer.phase = BufferPhase.executable;
    }
    if (isLost!"recording"(*d))
        return GpuError.deviceLost;
    if (buffer.poison == GpuError.none && buffer.inPass)
    {
        buffer.poison = GpuError.invalidArgument;
        d.diagnostics.report("endCommands: a render pass is open");
    }
    if (buffer.poison == GpuError.none)
    {
        const result = native!"EndCommandBuffer"(*d, buffer.handle);
        if (result != VK_SUCCESS)
            buffer.poison = mapFailure(*d, result, "vkEndCommandBuffer");
    }
    return buffer.poison;
}

/// Poisons a recording with what its next command failed of, unless it already
/// is (RHC11).
void poison(CommandBuffer* commands, GpuError error, string message, string detail = null)
{
    auto buffer = st(commands);
    if (!takes(*buffer))
        return;
    buffer.poison = error;
    buffer.pool.device.diagnostics.report(message, detail);
}

/// Whether `buffer` takes commands. One after its `end` is dropped and reported
/// in every build, a poisoned buffer's too, so the phase comes first (RHG1).
/// What a poisoned or an overflow buffer or a lost device drops is no error.
bool takes(ref BufferState buffer)
{
    if (buffer.isOverflow || isLost!"recording"(*buffer.pool.device))
        return false;
    if (buffer.phase != BufferPhase.recording)
    {
        // An ended buffer may be in flight: leave it as it is.
        buffer.pool.device.diagnostics.report("a command was recorded into a buffer that is not recording");
        return false;
    }
    return buffer.poison == GpuError.none;
}

/// Whether the next command may be recorded; counts it if so.
bool admit(ref BufferState buffer) => takes(buffer) && reserve(buffer);

/// Counts a command that a buffer takes against its pool's reservation.
bool reserve(ref BufferState buffer)
{
    if (buffer.pool.commandsLeft == 0)
    {
        poison(cast(CommandBuffer*) &buffer, GpuError.outOfMemory,
            "a command past the pool's reservation; see reservePool");
        return false;
    }
    --buffer.pool.commandsLeft;
    return true;
}

/// The objects a command names.
struct Named(Objects...)
{
    private Objects objects;

    void each(scope void delegate(ref Uses) nothrow @nogc visit) @system nothrow @nogc
    {
        foreach (object; objects)
            visit(object.uses);
    }
}

/// ditto
Named!Objects named(Objects...)(Objects objects) => Named!Objects(objects);

/**
Records the command `call`, which names `objects`. Every command that names one
starts here: it counts itself into each, and only then reads the loss mark, so
that a destruction on a lost device waits for it (RHQ16). A buffer that takes no
commands drops it before any object is read, since a program that failed earlier
may hand over what its creation gave, null. `record` runs inside them all.
*/
void naming(string call, Objects...)(CommandBuffer* commands,
    scope void delegate(ref BufferState) nothrow @nogc record, Objects objects)
{
    bool lacksOne;
    foreach (object; objects)
        lacksOne |= object is null;
    namingAll!call(commands, named(objects), lacksOne, record);
}

/// ditto: all that `names.each` visits, unless one of them is null
void namingAll(string call, Names)(CommandBuffer* commands, Names names, bool lacksOne,
    scope void delegate(ref BufferState) nothrow @nogc record)
{
    auto buffer = st(commands);
    if (!takes(*buffer))
        return;
    if (lacksOne)
        return poison(commands, GpuError.invalidArgument, call ~ ": a null handle");
    const inside = enterAll(*buffer.pool.device, names);
    if (!inside.lost)
        record(*buffer);
}

/// Writes a command down for the tests and the debug mode, where they want it.
/// Elsewhere the record is not even made: it is several times what a draw hands the
/// driver.
pragma(inline, true)
void keep(ref BufferState buffer, scope CommandRecord delegate() nothrow @nogc record)
{
    if (buffer.pool.device.recordAccesses)
        append(buffer, record);
}

pragma(inline, false)
private void append(ref BufferState buffer, scope CommandRecord delegate() nothrow @nogc record)
{
    auto pool = buffer.pool;
    const index = pool.recordCount++;
    pool.records[index] = record();
    (buffer.lastRecord == 0 ? buffer.firstRecord : pool.records[buffer.lastRecord - 1].next) = index + 1;
    buffer.lastRecord = index + 1;
}

/// What `commands` recorded, on a device that keeps it.
CommandRecords recordsOf(CommandBuffer* commands)
{
    auto buffer = st(commands);
    return CommandRecords(buffer.pool.records, buffer.firstRecord);
}

void barrier(CommandBuffer* commands, Stage before, Access beforeAccess, Stage after, Access afterAccess)
{
    auto buffer = st(commands);
    if (!admit(*buffer))
        return;
    keep(*buffer, () => CommandRecord(kind: CommandKind.barrier, before: before, beforeAccess: beforeAccess,
        after: after, afterAccess: afterAccess));
    const offered = buffer.pool.offered;
    const first = effectiveScope(before, beforeAccess, offered, BarrierSide.before);
    const second = effectiveScope(after, afterAccess, offered, BarrierSide.after);
    // A side that names nothing orders and chains with nothing.
    if (first.empty || second.empty)
        return;
    auto memory = vkInfo(VkMemoryBarrier2(srcStageMask: stagesOf(first), srcAccessMask: accessesOf(first),
        dstStageMask: stagesOf(second), dstAccessMask: accessesOf(second)));
    auto dependency = vkInfo(VkDependencyInfo(memoryBarrierCount: 1, pMemoryBarriers: &memory));
    native!"CmdPipelineBarrier2"(*buffer.pool.device, buffer.handle, &dependency);
}

void copyMemory(CommandBuffer* commands, GpuRange destination, GpuRange source)
{
    auto buffer = st(commands);
    if (destination.size != source.size)
        return poison(commands, GpuError.invalidArgument, "copyMemory: the ranges differ in size");
    if (source.size == 0)
        return cast(void) takes(*buffer);
    if (!admit(*buffer))
        return;
    keep(*buffer, () => CommandRecord(kind: CommandKind.copyMemory, source: source, destination: destination));
    enum uint bound = VK_ADDRESS_COMMAND_FULLY_BOUND_BIT_KHR;
    auto region = vkInfo(VkDeviceMemoryCopyKHR(srcFlags: bound, dstFlags: bound));
    region.srcRange.address = source.address;
    region.srcRange.size = source.size;
    region.dstRange.address = destination.address;
    region.dstRange.size = destination.size;
    auto info = vkInfo(VkCopyDeviceMemoryInfoKHR(regionCount: 1, pRegions: &region));
    native!"CmdCopyMemoryKHR"(*buffer.pool.device, buffer.handle, &info);
}
