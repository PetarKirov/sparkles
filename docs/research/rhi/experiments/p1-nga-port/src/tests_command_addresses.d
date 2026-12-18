/**
Port of `tests/command_addresses_test.cpp`: indexed and indirect draw offsets,
strides and GPU-only arguments through device-address commands, checked by
reading the render target back.
*/
module tests_command_addresses;

import core.stdc.stdlib : free;
import core.stdc.string : memcpy, memset;

import tests_common;
import nga;

private void commandAddressesTest() @system
{
    Device* device = deviceOrSkip(DeviceDesc(timestampQueryCount: 0));
    auto vertex = loadShader(shader!"render_continuation.vert");
    auto fragment = loadShader(shader!"render_continuation.frag");
    ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.rgba8Unorm)];
    PSO* pso = createGraphicsPso(device, GraphicsPSODesc(
        vertex: ShaderStage(vertex, "vertexMain"),
        fragment: ShaderStage(fragment, "fragmentMain"),
        colorTargets: targets[],
    ));
    free(cast(void*) vertex.ptr);
    free(cast(void*) fragment.ptr);
    assert(pso);
    CommandPool* pool = createCommandPool(device);
    assert(pool);
    TimelineSemaphore* timeline = createTimelineSemaphore(device);
    assert(timeline);
    GpuHeap upload = createGpuHeap(device, 512);
    assert(upload.owner);
    GpuHeap arguments = createGpuHeap(device, 512, MemoryType.gpuOnly);
    assert(arguments.owner);
    GpuHeap readback = createGpuHeap(device, 64 + 8 * 8 * 4, MemoryType.readback);
    assert(readback.owner);
    memset(upload.range.cpu, 0, upload.range.size);
    const uint[4] indices = [99, 0, 1, 2];
    memcpy(upload.range.cpu + 32, indices.ptr, indices.sizeof);
    const uint[4] indirect = [3, 1, 0, 0];
    memcpy(upload.range.cpu + 160, indirect.ptr, indirect.sizeof);
    const uint[5] indexed = [3, 1, 1, 0, 0];
    memcpy(upload.range.cpu + 288, indexed.ptr, indexed.sizeof);
    const desc = TextureDesc(extent: Uint32x3(8, 8, 1),
        usage: TextureUsage.colorAttachment | TextureUsage.transferSource);
    TextureHeap heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
    assert(heap.owner);
    CommandBuffer* commands = beginCommands(pool);
    Texture* texture = createTexture(device, desc, heap, 0);
    assert(texture);
    initializeTexture(commands, texture);
    RenderView* view = createRenderView(texture);
    assert(view);
    copyMemory(commands, GpuRange(upload.range.gpu + 32, 288), GpuRange(arguments.range.gpu + 32, 288));
    endCommands(commands);
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, 1)));
    waitTimeline(TimelinePoint(timeline, 1));
    bool valid = true;
    foreach (uint mode; 0 .. 6)
    {
        memset(readback.range.cpu, 0xa5, readback.range.size);
        resetCommandPool(pool);
        commands = beginCommands(pool);
        barrier(commands, Stage.transfer, Access.transferWrite | Access.transferRead,
            Stage.indexInput | Stage.indirect | Stage.colorOutput,
            Access.indexRead | Access.indirectRead | Access.colorWrite);
        ColorAttachment[1] colors = [ColorAttachment(renderView: view, load: LoadOp.clear)];
        beginRenderPass(commands, RenderingDesc(colors: colors[]));
        bindPso(commands, pso);
        auto indexRange = GpuRange(arguments.range.gpu + 32, indices.sizeof);
        final switch (mode)
        {
        case 0: draw(commands, null, 3); break;
        case 1: drawIndexed(commands, null, indexRange, IndexType.uint32, 3, 1, 1); break;
        case 2: drawIndirect(commands, null, GpuRange(arguments.range.gpu + 128, 48), 2, 32); break;
        case 3: drawIndexedIndirect(commands, null, indexRange, IndexType.uint32,
            GpuRange(arguments.range.gpu + 256, 52), 2, 32); break;
        case 4: drawIndirect(commands, null, GpuRange(arguments.range.gpu + 160, indirect.sizeof)); break;
        case 5: drawIndexedIndirect(commands, null, indexRange, IndexType.uint32,
            GpuRange(arguments.range.gpu + 288, indexed.sizeof)); break;
        }
        endRenderPass(commands);
        barrier(commands, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
        copyTextureToMemory(commands, texture, GpuRange(readback.range.gpu + 64, 8 * 8 * 4));
        barrier(commands, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        endCommands(commands);
        submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, mode + 2)));
        waitTimeline(TimelinePoint(timeline, mode + 2));
        foreach (i; 0 .. 64) valid = readback.range.cpu[i] == 0xa5 && valid;
        for (size_t i = 64; i < readback.range.size; i += 4)
            valid = readback.range.cpu[i] == 255 && readback.range.cpu[i + 1] == 0
                && readback.range.cpu[i + 2] == 0 && readback.range.cpu[i + 3] == 255 && valid;
        assert(valid, "Indexed/indirect draw offsets, strides and GPU-only arguments: failed");
    }
    waitIdle(device);
    destroyRenderView(view);
    destroyTexture(texture);
    destroyTextureHeap(heap);
    destroyGpuHeap(readback);
    destroyGpuHeap(arguments);
    destroyGpuHeap(upload);
    destroyCommandPool(pool);
    destroyTimelineSemaphore(timeline);
    destroyPso(pso);
    destroyDevice(device);
}

@("nga.commandAddresses.indexedIndirectOffsetsAndStrides")
@system unittest
{
    onBigStack(() => commandAddressesTest());
}
