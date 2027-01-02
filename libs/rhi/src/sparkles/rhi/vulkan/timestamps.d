/**
Timestamps ($(LINK2 ../../../../../docs/specs/rhi/commands.md, commands), RHC8
and RHC9).

Each command buffer has the slots its pool was made for, in a query pool made
with it. The host resets them when a recording begins, on every kind of queue, so
a slot that the recording does not write reads as absent and never as the time of
an earlier use.
*/
module sparkles.rhi.vulkan.timestamps;

import core.bitop : popcnt;

import std.typecons : Nullable;

import sparkles.rhi.host : make, makeArray, Pinned, unmake;
import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.stages : BarrierScope, Stage;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.commands : keep, poison, reserve, takes;
import sparkles.rhi.vulkan.convert : stagesOf;
import sparkles.rhi.vulkan.flags : VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

/// Whether `pool` has slots, and its queue writes times.
private bool measures(ref const PoolState pool)
    => pool.timestamps != 0 && pool.device.caps.queues[pool.queue].timestampValidBits != 0;

/// Makes the slots of a new chunk, all or none.
GpuError makeSlots(ref PoolState pool, ref BufferChunk chunk)
{
    if (!measures(pool))
        return GpuError.none;
    auto d = pool.device;
    const total = chunk.buffers.length * pool.timestamps;
    if (total > uint.max)
    {
        cast(void) refused!CommandPool(*d, "a command pool's timestamps", GpuError.outOfMemory,
            "a query pool holds at most 2^32 - 1 slots");
        return GpuError.outOfMemory;
    }
    bool ok;
    auto queries = make!QueryChunk();
    if (queries !is null)
        chunk.written = makeArray!bool(total, ok);
    if (!ok)
    {
        unmake(queries);
        cast(void) hostFull!CommandPool(*d, "a command pool's timestamps");
        return GpuError.outOfMemory;
    }
    auto info = vkInfo(VkQueryPoolCreateInfo(queryType: VK_QUERY_TYPE_TIMESTAMP, queryCount: cast(uint) total));
    if (const error = creationError(*d, native!"CreateQueryPool"(*d, d.handle, &info, null, &queries.pool),
        "vkCreateQueryPool"))
    {
        unmake(queries);
        return error;
    }
    queries.next = pool.native.queries;
    pool.native.queries = queries;
    foreach (i, ref buffer; chunk.buffers)
        buffer.slots = TimestampSlots(queries.pool, cast(uint)(i * pool.timestamps),
            chunk.written[i * pool.timestamps .. (i + 1) * pool.timestamps]);
    return GpuError.none;
}

/// Destroys the slots that `makeSlots` made for `chunk` just now, if it did. On a
/// lost device they stay with the pool, which the drain releases (RHQ8).
void dropSlots(ref PoolState pool, ref const BufferChunk chunk)
{
    auto queries = pool.native.queries;
    if (queries is null || chunk.buffers.length == 0 || chunk.buffers[0].slots.pool !is queries.pool)
        return;
    auto d = pool.device;
    if (isLost!"releasing"(*d))
        return;
    pool.native.queries = queries.next;
    native!"DestroyQueryPool"(*d, d.handle, queries.pool, null);
    unmake(queries);
}

/// Destroys the slots of a pool.
void releaseSlots(ref DeviceState d, ref NativePool pool)
{
    while (pool.queries !is null)
    {
        auto queries = pool.queries;
        pool.queries = queries.next;
        native!"DestroyQueryPool"(d, d.handle, queries.pool, null);
        unmake(queries);
    }
}

/// Empties the slots of a recording that begins; its marks are cleared already.
void resetSlots(ref BufferState buffer)
{
    if (buffer.slots.pool is null)
        return;
    auto d = buffer.pool.device;
    native!"ResetQueryPool"(*d, d.handle, buffer.slots.pool, buffer.slots.first, cast(uint) buffer.slots.written.length);
}

/// The last native stage of a group: a time no earlier than it is no earlier
/// than the others.
private VkPipelineStageFlags2 lastOf(Stage stage)
    => stage == Stage.depthStencilTests ? VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT
        : stagesOf(BarrierScope(stage, namesAll: stage == Stage.allCommands));

void writeTimestamp(CommandBuffer* commands, uint slot, Stage stage)
{
    enum call = "writeTimestamp: ";
    auto buffer = st(commands);
    if (!takes(*buffer))
        return;
    auto pool = buffer.pool;
    if (pool.device.caps.queues[pool.queue].timestampValidBits == 0)
        return poison(commands, GpuError.unsupported, call, "the queue has no timestamps");
    if (slot >= buffer.slots.written.length)
        return poison(commands, GpuError.invalidArgument, call, "the pool has no such slot");
    const single = popcnt(ulong(stage)) == 1 && (stage & pool.offered & ~Stage.host);
    if (!single && stage != Stage.allCommands)
        return poison(commands, GpuError.invalidArgument, call, "not one stage of the buffer's queue");
    if (buffer.slots.written[slot])
        return poison(commands, GpuError.invalidArgument, call, "the slot was written before");
    if (!reserve(*buffer))
        return;
    buffer.slots.written[slot] = true;
    keep(*buffer, () => CommandRecord(kind: CommandKind.writeTimestamp, before: stage, slot: slot));
    native!"CmdWriteTimestamp2"(*pool.device, buffer.handle, lastOf(stage), buffer.slots.pool, buffer.slots.first + slot);
}

/// Zero is what a driver that wrote nothing leaves, and no time.
Nullable!ulong readTimestamp(CommandBuffer* commands, uint slot)
{
    const pinned = Pinned.enter();
    Nullable!ulong none;
    auto buffer = st(commands);
    auto d = buffer.pool.device;
    const inside = enter(*d, buffer.pool.uses); // until the call returns (RHQ16)
    if (inside.lost || slot >= buffer.slots.written.length || !buffer.slots.written[slot])
        return none;
    ulong[2] got; // the time, and whether it is there
    const result = native!"GetQueryPoolResults"(*d, d.handle, buffer.slots.pool, buffer.slots.first + slot, 1u,
        got.sizeof, cast(void*) got.ptr, VkDeviceSize(got.sizeof),
        VkQueryResultFlags(VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT));
    if (result != VK_SUCCESS && result != VK_NOT_READY)
        cast(void) mapFailure(*d, result, "vkGetQueryPoolResults");
    return result != VK_SUCCESS || got[0] == 0 || got[1] == 0 ? none : Nullable!ulong(got[0]);
}
