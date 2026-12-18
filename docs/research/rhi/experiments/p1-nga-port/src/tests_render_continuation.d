/**
Port of `tests/render_continuation_test.cpp`: one render pass split into
three suspending/resuming segments recorded in parallel on three threads (one
pool each), then in one buffer; timestamps written and read back inside each
segment; pool reuse over six iterations. Checked by pixel readback and
timestamp order.
*/
module tests_render_continuation;

import core.atomic : atomicLoad, atomicStore;
import core.stdc.stdio : fprintf, stderr;
import core.stdc.stdlib : free;
import core.stdc.string : memset;
import core.thread : Thread;

import tests_common;
import nga;

private enum uint segmentCount = 3;
private enum uint width = segmentCount * 8;
private enum uint height = 8;
private enum ulong pixelBytes = width * height * 4;
private enum ulong timestampBytes = segmentCount * 2 * ulong.sizeof;

private struct Worker
{
    CommandPool* pool;
    CommandBuffer* commands;
    PSO* pso;
    const(RenderingDesc)* rendering;
    ulong* timestamps;
    uint index;
    uint iteration;
}

private struct Fixture
{
    Device* device;
    CommandPool* readbackPool;
    PSO* pso;
    TextureHeap textureHeap;
    Texture* target;
    RenderView* view;
    GpuHeap readback;
    TimelinePoint completion;
    ulong previousTimestamp = ulong.max;
    Worker[segmentCount] workers;
}

private void drawSegment(CommandBuffer* commands, ref const Worker worker) @system nothrow @nogc
{
    RenderingFlags flags = RenderingFlags.none;
    if (worker.index != 0) flags = flags | RenderingFlags.resuming;
    if (worker.index != segmentCount - 1) flags = flags | RenderingFlags.suspending;
    beginRenderPass(commands, *worker.rendering, flags);
    if ((worker.iteration & 1u) == 0) writeTimestamp(commands, cast(ulong*) worker.timestamps);
    bindPso(commands, worker.pso);
    setScissor(commands, Scissor(x: cast(int)(worker.index * 8 + (worker.iteration & 1u) * 4), width: 4, height: height));
    draw(commands, null, 3);
    if ((worker.iteration & 1u) == 0) writeTimestamp(commands, cast(ulong*) worker.timestamps + 1);
    endRenderPass(commands);
}

private void recordSegment(Worker* worker) @system nothrow @nogc
{
    resetCommandPool(worker.pool);
    worker.commands = beginCommands(worker.pool);
    if (worker.index == 0)
        barrier(worker.commands, Stage.transfer, Access.transferRead, Stage.colorOutput, Access.colorWrite);
    drawSegment(worker.commands, *worker);
    endCommands(worker.commands);
}

/// `record_workers`: start every thread, then open the gate at once.
private void recordWorkers(Worker[] workers) @system
{
    shared bool start;
    // A factory, not a lambda in the loop: D closures share one frame per
    // function, so a `w` declared in the loop body would be the last worker
    // for every thread (the validation layer's THREADING ERRORs caught it).
    static void delegate() runner(Worker* w, shared(bool)* gate)
    {
        return () {
            while (!atomicLoad(*gate)) Thread.yield();
            recordSegment(w);
        };
    }
    Thread[segmentCount] threads;
    foreach (i, ref worker; workers)
        threads[i] = new Thread(runner(&worker, &start), 1024 * 1024).start();
    atomicStore(start, true);
    foreach (thread; threads) thread.join();
}

private void initialize(ref Fixture fixture) @system
{
    auto vertex = loadShader(shader!"render_continuation.vert");
    auto fragment = loadShader(shader!"render_continuation.frag");
    ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.rgba8Unorm)];
    fixture.pso = createGraphicsPso(fixture.device, GraphicsPSODesc(
        vertex: ShaderStage(vertex, "vertexMain"),
        fragment: ShaderStage(fragment, "fragmentMain"),
        colorTargets: targets[],
    ));
    free(cast(void*) vertex.ptr);
    free(cast(void*) fragment.ptr);
    assert(fixture.pso);
    fixture.readbackPool = createCommandPool(fixture.device);
    assert(fixture.readbackPool);
    foreach (ref worker; fixture.workers)
    {
        worker.pool = createCommandPool(fixture.device);
        assert(worker.pool);
    }
    fixture.completion.semaphore = createTimelineSemaphore(fixture.device);
    assert(fixture.completion.semaphore);
    fixture.readback = createGpuHeap(fixture.device, pixelBytes + timestampBytes, MemoryType.readback);
    const targetDesc = TextureDesc(extent: Uint32x3(width, height, 1),
        usage: TextureUsage.colorAttachment | TextureUsage.transferSource);
    fixture.textureHeap = createTextureHeap(fixture.device, getTextureSizeAlign(fixture.device, targetDesc).size);
    CommandBuffer* commands = beginCommands(fixture.readbackPool);
    fixture.target = createTexture(fixture.device, targetDesc, fixture.textureHeap, 0);
    assert(fixture.target);
    initializeTexture(commands, fixture.target);
    fixture.view = createRenderView(fixture.target);
    assert(fixture.view);
    endCommands(commands);
    ++fixture.completion.value;
    submit(fixture.device, SubmitDesc(commands: (&commands)[0 .. 1], completion: fixture.completion));
    waitTimeline(fixture.completion);
}

private bool renderIteration(ref Fixture fixture, uint iteration) @system
{
    memset(fixture.readback.range.cpu, 0xff, pixelBytes + timestampBytes);
    const color = ColorAttachment(renderView: fixture.view, load: LoadOp.clear);
    const rendering = RenderingDesc(colors: (&color)[0 .. 1]);
    foreach (uint index, ref worker; fixture.workers)
    {
        worker.pso = fixture.pso;
        worker.rendering = &rendering;
        worker.timestamps = cast(ulong*)(fixture.readback.range.cpu + pixelBytes) + index * 2;
        worker.index = index;
        worker.iteration = iteration;
    }
    if (iteration < 4)
        recordWorkers(fixture.workers[]);
    else
    {
        resetCommandPool(fixture.workers[0].pool);
        fixture.workers[0].commands = beginCommands(fixture.workers[0].pool);
        barrier(fixture.workers[0].commands, Stage.transfer, Access.transferRead, Stage.colorOutput, Access.colorWrite);
        foreach (ref worker; fixture.workers)
            drawSegment(fixture.workers[0].commands, worker);
        endCommands(fixture.workers[0].commands);
    }
    resetCommandPool(fixture.readbackPool);
    CommandBuffer* readback = beginCommands(fixture.readbackPool);
    barrier(readback, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
    copyTextureToMemory(readback, fixture.target, GpuRange(fixture.readback.range.gpu, pixelBytes));
    barrier(readback, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
    endCommands(readback);
    ++fixture.completion.value;
    CommandBuffer*[segmentCount + 1] commands = [fixture.workers[0].commands, fixture.workers[1].commands,
        fixture.workers[2].commands, readback];
    if (iteration >= 4) commands[1] = readback;
    submit(fixture.device, SubmitDesc(commands: commands[0 .. iteration < 4 ? segmentCount + 1 : 2],
        completion: fixture.completion));
    waitTimeline(fixture.completion);
    foreach (index; 0 .. (iteration < 4 ? segmentCount : 1)) readTimestamps(fixture.workers[index].pool);
    uint pixelErrors = 0;
    foreach (uint y; 0 .. height)
        foreach (uint x; 0 .. width)
        {
            const pixel = fixture.readback.range.cpu + (y * width + x) * 4;
            const bool covered = x % 8 / 4 == (iteration & 1u);
            pixelErrors += !(pixel[0] == (covered ? 255 : 0) && pixel[1] == 0 && pixel[2] == 0 && pixel[3] == 255);
        }
    bool valid = pixelErrors == 0;
    uint timestampErrors = 0;
    uint zeroTimestamps = 0;
    const timestamps = cast(const(ulong)*)(fixture.readback.range.cpu + pixelBytes);
    const bool timestampsEnabled = getDeviceCaps(fixture.device).timestampPeriodNs != 0;
    foreach (index; 0 .. segmentCount * 2)
    {
        if (!timestampsEnabled || (iteration & 1u)) timestampErrors += timestamps[index] != ulong.max;
        else
        {
            zeroTimestamps += timestamps[index] == 0;
            timestampErrors += timestamps[index] == ulong.max || (index && timestamps[index] < timestamps[index - 1]);
        }
    }
    valid &= timestampErrors == 0;
    if (timestampsEnabled && (iteration & 1u) == 0)
    {
        valid &= timestamps[0] != fixture.previousTimestamp;
        fixture.previousTimestamp = timestamps[0];
    }
    if (!valid)
        fprintf(stderr, "Render continuation iteration %u: %u pixel errors, %u unwritten or unordered timestamps (%u zero values).\n",
            iteration, pixelErrors, timestampErrors, zeroTimestamps);
    return valid;
}

@("nga.renderContinuation.parallelSegmentsTimestampsPoolReuse")
@system unittest
{
    onBigStack(() {
        Fixture fixture;
        fixture.device = deviceOrSkip(DeviceDesc(timestampQueryCount: segmentCount * 2));
        initialize(fixture);
        bool valid = true;
        foreach (uint iteration; 0 .. 6)
            valid = renderIteration(fixture, iteration) && valid;
        waitIdle(fixture.device);
        foreach (ref worker; fixture.workers)
            destroyCommandPool(worker.pool);
        destroyCommandPool(fixture.readbackPool);
        destroyRenderView(fixture.view);
        destroyTexture(fixture.target);
        destroyTextureHeap(fixture.textureHeap);
        destroyGpuHeap(fixture.readback);
        destroyTimelineSemaphore(fixture.completion.semaphore);
        destroyPso(fixture.pso);
        destroyDevice(fixture.device);
        assert(valid, "Parallel render continuation, timestamp readback and pool reuse: failed");
    });
}
