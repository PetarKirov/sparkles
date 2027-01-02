/**
Timestamps: which stage the driver is given, and when a slot holds no time
($(LINK2 ../../../../../docs/specs/rhi/commands.md, commands), RHC8 and RHC9).
*/
module sparkles.rhi.vulkan.timestamps_test;

version (unittest):

import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.record : CommandKind;
import sparkles.rhi.vulkan.commands : recordsOf;
import sparkles.rhi.vulkan.fixture_test : Gpu, open;
import sparkles.rhi.vulkan.flags;
import sparkles.rhi.vulkan.hooks : Event, NativeCommand, TestHooks;
import sparkles.rhi.vulkan.kit_test : anyAccess, Kit;
import sparkles.vulkan.vulkan_c : VK_ERROR_DEVICE_LOST, VK_ERROR_OUT_OF_DEVICE_MEMORY, VK_ERROR_OUT_OF_HOST_MEMORY,
    VK_NOT_READY, VK_SUCCESS, VkResult;

private:

enum two = CommandPoolDesc(commandBuffers: 2, timestamps: 2);

/// A time written once an earlier submission was seen complete is no earlier
/// than that one's, modulo the valid bits; each slot and each buffer has its own.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.timestamps.order." ~ __traits(identifier, gpu))
    @system unittest
    {
        const queues = gpu == Gpu.discrete ? 2 : 1;
        foreach (queue; 0 .. queues)
        {
            auto k = Kit.make(gpu, null, DeviceDesc(computeQueues: queues - 1), queue, two);
            const caps = k.f.caps;
            const bits = caps.queues[queue].timestampValidBits;
            assert(bits != 0 && caps.timestampPeriodNs.get > 0);
            assert(caps.timestampOutsidePass == TimestampPrecision.stage
                && caps.timestampInsidePass == TimestampPrecision.stage);
            const mask = bits == 64 ? ulong.max : (1UL << bits) - 1;
            auto a = beginCommands(k.pool), b = beginCommands(k.pool);
            foreach (i, c; [a, b])
            {
                writeTimestamp(c, 1, Stage.allCommands);
                copyMemory(c, k.local.range(0, 1 << 16), k.upload.range(0, 1 << 16));
                barrier(c, Stage.transfer, Access.transferWrite, Stage.allCommands, anyAccess);
                writeTimestamp(c, 0, Stage.transfer);
                assert(endCommands(c) == GpuError.none);
                assert(readTimestamp(c, 0).isNull, "not submitted");
                k.go(c);
            }
            foreach (x; 0 .. 2)
                foreach (y; 0 .. 2)
                {
                    const early = readTimestamp(a, x).get, late = readTimestamp(b, y).get;
                    assert((early & ~mask) == 0 && (late & ~mask) == 0);
                    assert(((late - early) & mask) <= mask / 2, text(early, " ", late));
                }
            assert(readTimestamp(a, 2).isNull, "no such slot");

            // The slots again: one written, one left alone.
            assert(resetCommandPool(k.pool) == GpuError.none);
            auto c = beginCommands(k.pool);
            writeTimestamp(c, 1, Stage.transfer);
            assert(endCommands(c) == GpuError.none);
            k.go(c);
            assert(readTimestamp(c, 0).isNull && !readTimestamp(c, 1).isNull, "the time of an earlier use");
        }
    }

/// Each stage is lowered to the last one it stands for, of those the queue
/// offers; any other selection is refused.
@("rhi.vulkan.timestamps.stages")
@system unittest
{
    static immutable ulong[Stage] general = [
        Stage.indirect: VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT,
        Stage.indexInput: VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT,
        Stage.vertex: VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT,
        Stage.task: VK_PIPELINE_STAGE_2_TASK_SHADER_BIT_EXT,
        Stage.mesh: VK_PIPELINE_STAGE_2_MESH_SHADER_BIT_EXT,
        Stage.depthStencilTests: VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT,
        Stage.fragment: VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
        Stage.colorOutput: VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
        Stage.compute: VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT,
        Stage.transfer: VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT,
        Stage.allCommands: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    ];
    foreach (queue; 0 .. 2)
    {
        auto hooks = new TestHooks;
        hooks.captureRecording = true;
        hooks.recordAccesses = true;
        hooks.commands.items = new NativeCommand[64];
        auto k = Kit.make(Gpu.discrete, hooks, DeviceDesc(computeQueues: 1), queue,
            CommandPoolDesc(commandBuffers: 2, timestamps: 3));
        cast(void) beginCommands(k.pool); // so that the next one's slots start past zero
        foreach (stage; [EnumMembers!Stage] ~ [Stage.vertex | Stage.fragment, Stage.allCommands | Stage.host,
                cast(Stage)(1UL << 12)])
        {
            auto c = beginCommands(k.pool);
            hooks.commands.length = 0;
            writeTimestamp(c, 2, stage);
            const expected = queue == 0 || stage == Stage.indirect || stage == Stage.compute || stage == Stage.transfer
                || stage == Stage.allCommands ? stage in general : null;
            if (expected is null)
            {
                assert(hooks.commands.length == 0 && endCommands(c) == GpuError.invalidArgument, text(stage));
                assert(k.f.sink.said("one stage"));
            }
            else
            {
                const given = hooks.commands.all[0];
                assert(given.name == "WriteTimestamp2" && given.stage == *expected, text(stage));
                assert(given.integers[0] % 3 == 2);
                const record = recordsOf(c).front;
                assert(record.kind == CommandKind.writeTimestamp && record.before == stage && record.slot == 2);
                assert(endCommands(c) == GpuError.none);
            }
            assert(resetCommandPool(k.pool) == GpuError.none);
            cast(void) beginCommands(k.pool);
        }
    }
}

/// A slot past the pool's, one written twice and a device without timestamps
/// each poison the buffer.
@("rhi.vulkan.timestamps.refusals")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe, null, DeviceDesc.init, 0, two);
    assert(k.refused((c) => writeTimestamp(c, 2, Stage.compute)) == GpuError.invalidArgument);
    assert(k.refused((c) {
        writeTimestamp(c, 0, Stage.compute);
        writeTimestamp(c, 0, Stage.compute);
    }) == GpuError.invalidArgument);
    auto without = createCommandPool(k.device);
    auto c = beginCommands(without);
    assert(readTimestamp(c, 0).isNull);
    writeTimestamp(c, 0, Stage.compute);
    assert(endCommands(c) == GpuError.invalidArgument && readTimestamp(c, 0).isNull);
    destroyCommandPool(without);

    static immutable string[] absent = ["hostQueryReset"];
    auto hooks = new TestHooks;
    hooks.hidden = absent;
    hooks.events = new Event[256];
    auto other = Kit.make(Gpu.lavapipe, hooks, DeviceDesc.init, 0, two);
    assert(other.f.caps.timestampPeriodNs.isNull && hooks.count("CreateQueryPool") == 0);
    // Whatever the slot and the stage.
    foreach (slot; 0 .. 4)
        foreach (stage; [Stage.compute, Stage.allCommands, Stage.host])
            assert(other.refused((c) => writeTimestamp(c, slot, stage)) == GpuError.unsupported);
    foreach (slot; [0, 2])
        assert(k.refused((c) => writeTimestamp(c, slot, Stage.host)) == GpuError.invalidArgument);
    auto full = createCommandPool(other.device, CommandPoolDesc(commands: 1, timestamps: 2));
    auto last = beginCommands(full);
    barrier(last, Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferRead);
    writeTimestamp(last, 0, Stage.compute);
    assert(endCommands(last) == GpuError.unsupported, "before the room is looked at");
    destroyCommandPool(full);
}

/// A device without mesh shading has no mesh or task stage to mark, on a queue
/// that offers every other (RHC8, RHI-D247).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.timestamps.noMesh." ~ __traits(identifier, gpu))
    @system unittest
    {
        static immutable string[] absent = ["meshShader"];
        auto k = Kit.make(gpu, null, DeviceDesc.init, 0, two);
        auto hooks = new TestHooks;
        hooks.hidden = absent;
        auto without = Kit.make(gpu, hooks, DeviceDesc.init, 0, two);
        assert(!without.f.caps.meshShading);
        static immutable Stage[2] stages = [Stage.mesh, Stage.task];
        foreach (stage; stages)
            assert(without.refused((c) => writeTimestamp(c, 0, stage)) == GpuError.invalidArgument);
        foreach (uint slot, stage; stages)
            if (k.f.caps.meshShading)
                k.run((c) => writeTimestamp(c, slot, stage));
    }

/// A mark takes its room in the pool like every command (RHC11), and one that
/// has none writes nothing.
@("rhi.vulkan.timestamps.noRoom")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.commands.items = new NativeCommand[8];
    auto k = Kit.make(Gpu.lavapipe, hooks, DeviceDesc.init, 0, CommandPoolDesc(commands: 1, timestamps: 2));
    auto c = beginCommands(k.pool);
    hooks.commands.length = 0;
    writeTimestamp(c, 0, Stage.compute);
    writeTimestamp(c, 1, Stage.compute);
    assert(endCommands(c) == GpuError.outOfMemory && hooks.commands.length == 1);

    // What is wrong in any pool is so in a full one (RHC11).
    assert(resetCommandPool(k.pool) == GpuError.none);
    c = beginCommands(k.pool);
    hooks.commands.length = 0;
    writeTimestamp(c, 0, Stage.compute);
    writeTimestamp(c, 0, Stage.compute);
    assert(endCommands(c) == GpuError.invalidArgument && hooks.commands.length == 1);
    assert(resetCommandPool(k.pool) == GpuError.none);
    c = beginCommands(k.pool);
    writeTimestamp(c, 0, Stage.compute); // the reset emptied it
    assert(endCommands(c) == GpuError.none);
}

/// A recording that did not begin has no time of an earlier one (RHC8).
@("rhi.vulkan.timestamps.failedBegin")
@system unittest
{
    foreach (result; [VK_ERROR_OUT_OF_DEVICE_MEMORY, VK_ERROR_OUT_OF_HOST_MEMORY])
    {
        auto hooks = new TestHooks;
        auto k = Kit.make(Gpu.lavapipe, hooks, DeviceDesc.init, 0, CommandPoolDesc(timestamps: 1));
        auto c = beginCommands(k.pool);
        writeTimestamp(c, 0, Stage.allCommands);
        assert(endCommands(c) == GpuError.none);
        k.go(c);
        assert(!readTimestamp(c, 0).isNull && resetCommandPool(k.pool) == GpuError.none);
        hooks.inject("BeginCommandBuffer", cast(VkResult) result);
        assert(beginCommands(k.pool) is c && readTimestamp(c, 0).isNull);
        assert(endCommands(c) == GpuError.outOfMemory && readTimestamp(c, 0).isNull);
    }
}

/// What the driver says it has not written, writes as zero or fails to read is
/// absent, and only the loss of the device marks it (RHC8).
@("rhi.vulkan.timestamps.absent")
@system unittest
{
    auto hooks = new TestHooks;
    auto k = Kit.make(Gpu.lavapipe, hooks, DeviceDesc.init, 0, two);
    auto c = beginCommands(k.pool);
    writeTimestamp(c, 0, Stage.allCommands);
    assert(endCommands(c) == GpuError.none);
    k.go(c);
    assert(!readTimestamp(c, 0).isNull && readTimestamp(c, 1).isNull);
    hooks.injectTime(VK_SUCCESS, 77);
    assert(readTimestamp(c, 0).get == 77);
    foreach (result; [VK_SUCCESS, VK_NOT_READY, VK_ERROR_OUT_OF_HOST_MEMORY])
    {
        hooks.injectTime(cast(VkResult) result, 0); // and zero
        assert(readTimestamp(c, 0).isNull && !deviceStatus(k.device).lost);
    }
    hooks.timeIsThere = false;
    hooks.injectTime(VK_SUCCESS, 77);
    assert(readTimestamp(c, 0).isNull, "a value the driver says is not there");
    hooks.timeIsThere = true;
    hooks.injectTime(VK_ERROR_DEVICE_LOST, 77);
    assert(readTimestamp(c, 0).isNull && deviceStatus(k.device).lost);
    assert(readTimestamp(c, 0).isNull, "nothing is read of a lost device");
}

/// Slots come with the buffers, those of a later reservation too, all of it or
/// none (RHC11, RHG1).
@("rhi.vulkan.timestamps.reserve")
@system unittest
{
    import host = sparkles.rhi.host;
    import sparkles.rhi.host : failsAt;
    import sparkles.rhi.vulkan.state : st;

    auto hooks = new TestHooks;
    hooks.events = new Event[1024];
    auto k = Kit.make(Gpu.lavapipe, hooks, DeviceDesc.init, 0, CommandPoolDesc(commandBuffers: 1, timestamps: 1));
    hooks.inject("CreateQueryPool", VK_ERROR_OUT_OF_DEVICE_MEMORY);
    assert(reservePool(k.pool, 2, 1) == GpuError.outOfMemory);
    // What was made for the buffers goes when there are none (RHG1), the host's
    // records too, and nothing is added to the pool.
    hooks.clearLog();
    const held = host.held, left = st(k.pool).commandsLeft;
    foreach (n; 1 .. 4)
    {
        hooks.inject("AllocateCommandBuffers", VK_ERROR_OUT_OF_DEVICE_MEMORY);
        assert(reservePool(k.pool, 2, 1) == GpuError.outOfMemory);
        assert(hooks.count("CreateQueryPool") == n && hooks.count("DestroyQueryPool") == n);
        assert(host.held == held && st(k.pool).commandsLeft == left);
    }
    // More slots than a query pool counts are refused before memory is taken for
    // their marks, which would be 32 GiB of it.
    assert(createCommandPool(k.device, CommandPoolDesc(commandBuffers: 8, timestamps: uint.max)) is null);
    assert(k.f.sink.said("at most 2^32 - 1 slots (outOfMemory)") && hooks.count("CreateQueryPool") == 3);
    auto many = createCommandPool(k.device, CommandPoolDesc(commandBuffers: 2, timestamps: 40_000));
    assert(many !is null);
    destroyCommandPool(many);
    hooks.clearLog();
    size_t failures;
    for (int n = 1;; ++n)
    {
        failsAt = n;
        const error = reservePool(k.pool, 1, 1);
        if (failsAt != 0)
        {
            failsAt = 0;
            assert(error == GpuError.none);
            break;
        }
        assert(error == GpuError.outOfMemory);
        ++failures;
    }
    assert(failures >= 5, "the chunk, its buffers, their handles, the marks and the queries");
    auto a = beginCommands(k.pool), b = beginCommands(k.pool);
    foreach (c; [a, b])
    {
        writeTimestamp(c, 0, Stage.allCommands);
        assert(endCommands(c) == GpuError.none);
    }
    k.go(b);
    assert(readTimestamp(a, 0).isNull && !readTimestamp(b, 0).isNull);
    k.go(a);
    assert(!readTimestamp(a, 0).isNull);
}

/// When the reservation itself loses the device, the query pool it made waits for
/// the drain with the rest, and goes for good on a quarantined device (RHQ8,
/// RHQ15).
@("rhi.vulkan.timestamps.lostReservation")
@system unittest
{
    foreach (quarantined; [false, true])
    {
        auto hooks = new TestHooks;
        hooks.events = new Event[1024];
        auto f = open(Gpu.lavapipe, hooks);
        auto pool = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 1, timestamps: 1));
        hooks.clearLog();
        hooks.inject("AllocateCommandBuffers", VK_ERROR_DEVICE_LOST);
        assert(reservePool(pool, 2, 1) == GpuError.deviceLost && deviceStatus(f.device).lost);
        destroyCommandPool(pool);
        assert(hooks.count("CreateQueryPool") == 1 && hooks.count("DestroyQueryPool") == 0);
        if (quarantined)
            quarantineDevice(f.device);
        else
            assert(waitIdle(f.device) == GpuError.deviceLost && deviceStatus(f.device).drained);
        assert(hooks.count("DestroyQueryPool") == (quarantined ? 0 : 2), "the first buffer's and the lost ones'");
    }
}
