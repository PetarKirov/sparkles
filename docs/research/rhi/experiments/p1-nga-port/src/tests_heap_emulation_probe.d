/**
P4a: a reproducer, not a test (it passes either way). Does GPU-assisted
validation see a bad descriptor index under the heap emulation? The shader
ABI kernel samples four texture slots from `root.textureBase`:

$(UL
$(LI mode 0, the control: four written slots;)
$(LI mode 1: four slots of the heap that were never written (the global set
    is partially bound, so this is legal to record and undefined to run);)
$(LI mode 2: an index past the global set's texture capacity.)
)

Each mode prints the validation messages the debug messenger counted.

    VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation VK_KHRONOS_VALIDATION_GPUAV_ENABLE=1 \
        ./build/p1-nga-port-test-unittest-di -t 1 -i probe.gpuav
*/
module tests_heap_emulation_probe;

version (NgaHeapEmulation):

import core.stdc.stdio : printf;
import core.stdc.stdlib : free;
import core.stdc.string : memcpy;

import tests_common;
import tests_shader_abi : Float4, ShaderAbiData, ShaderAbiRoot, shaderAbiThreadCount;
import nga;

private void probe(uint mode) @system
{
    Device* device = deviceOrSkip(DeviceDesc(timestampQueryCount: 0));
    auto code = loadShader(import("shader_abi.comp.spv"));
    PSO* pso = createComputePso(device, ShaderStage(code, "computeMain", Uint32x3(shaderAbiThreadCount, 1, 1)));
    free(cast(void*) code.ptr);
    const desc = TextureDesc(extent: Uint32x3(2, 1, 1), usage: TextureUsage.sampled | TextureUsage.transferDestination);
    TextureHeap textureHeap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
    Texture* texture = createTexture(device, desc, textureHeap, 0);
    TextureDescriptorHeap* views = createTextureDescriptorHeap(device, 2 * shaderAbiThreadCount);
    SamplerDescriptorHeap* samplers = createSamplerDescriptorHeap(device, shaderAbiThreadCount);
    foreach (uint i; 0 .. shaderAbiThreadCount)
    {
        writeTextureDescriptor(views, i, texture, TextureDescriptorType.sampled);
        writeSamplerDescriptor(samplers, i);
    }
    GpuHeap upload = createGpuHeap(device, 256);
    GpuHeap output = createGpuHeap(device, 1024, MemoryType.gpuOnly);
    TimelineSemaphore* timeline = createTimelineSemaphore(device);
    CommandPool* pool = createCommandPool(device);
    CommandBuffer* commands = beginCommands(pool);
    initializeTexture(commands, texture);
    const uint base = mode == 0 ? 0 : mode == 1 ? shaderAbiThreadCount : heapEmulationCounts(device).textureSlots + 16;
    ShaderAbiRoot root = {
        output: cast(ShaderAbiData*) output.range.gpu,
        sampled: cast(Float4*)(output.range.gpu + 512),
        textureBase: base,
    };
    memcpy(upload.range.cpu, &root, root.sizeof);
    setTextureDescriptorHeap(commands, views);
    setSamplerDescriptorHeap(commands, samplers);
    bindPso(commands, pso);
    const before = validationMessageCount();
    printf("PROBE gpuav mode %u: texture slots %u..%u\n", mode, base, base + shaderAbiThreadCount - 1);
    dispatch(commands, upload.range.gpu, Uint32x3(1, 1, 1));
    endCommands(commands);
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, 1)));
    waitTimeline(TimelinePoint(timeline, 1));
    waitIdle(device);
    const after = validationMessageCount();
    printf("PROBE gpuav mode %u: %llu validation messages\n", mode, after.other - before.other);
    destroyCommandPool(pool);
    destroyTimelineSemaphore(timeline);
    destroyGpuHeap(output);
    destroyGpuHeap(upload);
    destroySamplerDescriptorHeap(samplers);
    destroyTextureDescriptorHeap(views);
    destroyTexture(texture);
    destroyTextureHeap(textureHeap);
    destroyPso(pso);
    destroyDevice(device);
}

@("probe.gpuav.writtenSlots") @system unittest { onBigStack(() => probe(0)); }
@("probe.gpuav.unwrittenSlots") @system unittest { onBigStack(() => probe(1)); }
@("probe.gpuav.pastTheSet") @system unittest { onBigStack(() => probe(2)); }

/**
KosmicKrisp's timestamps inside a render pass: `nga.renderContinuation`
fails about one run in four there, on timestamps that read back as zero. This
reduces it to one buffer: a render pass with a timestamp before and after
one draw and a third after the pass, 200 times. It prints how many of each
read zero, or out of order.

    ./build/p1-nga-port-test-unittest-di -t 1 -i probe.timestamps
*/
@("probe.timestamps.insideRenderPass") @system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip(DeviceDesc(timestampQueryCount: 4));
        auto vertex = loadShader(import("render_continuation.vert.spv"));
        auto fragment = loadShader(import("render_continuation.frag.spv"));
        ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.rgba8Unorm)];
        PSO* pso = createGraphicsPso(device, GraphicsPSODesc(vertex: ShaderStage(vertex, "vertexMain"),
            fragment: ShaderStage(fragment, "fragmentMain"), colorTargets: targets[]));
        free(cast(void*) vertex.ptr);
        free(cast(void*) fragment.ptr);
        TimelineSemaphore* timeline = createTimelineSemaphore(device);
        CommandPool* pool = createCommandPool(device);
        const desc = TextureDesc(extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment);
        TextureHeap heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        Texture* texture = createTexture(device, desc, heap, 0);
        RenderView* view = createRenderView(texture);
        enum uint runs = 200;
        uint[3] zero;
        uint unordered;
        foreach (uint run; 0 .. runs)
        {
            resetCommandPool(pool);
            ulong[3] stamps = ulong.max;
            CommandBuffer* commands = beginCommands(pool);
            if (run == 0) initializeTexture(commands, texture);
            ColorAttachment[1] colors = [ColorAttachment(renderView: view, load: LoadOp.clear)];
            beginRenderPass(commands, RenderingDesc(colors: colors[]));
            bindPso(commands, pso);
            writeTimestamp(commands, &stamps[0]);
            draw(commands, null, 3);
            writeTimestamp(commands, &stamps[1]);
            endRenderPass(commands);
            writeTimestamp(commands, &stamps[2]);
            endCommands(commands);
            submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, run + 1)));
            waitTimeline(TimelinePoint(timeline, run + 1));
            readTimestamps(pool);
            foreach (i; 0 .. 3) zero[i] += stamps[i] == 0;
            unordered += (stamps[0] && stamps[1] && stamps[1] < stamps[0]) || (stamps[1] && stamps[2] && stamps[2] < stamps[1]);
        }
        printf("PROBE timestamps: %u runs; zero: %u before the draw, %u after it (both inside the pass), %u after the pass; %u unordered\n",
            runs, zero[0], zero[1], zero[2], unordered);
        waitIdle(device);
        destroyRenderView(view); destroyTexture(texture); destroyTextureHeap(heap);
        destroyCommandPool(pool); destroyTimelineSemaphore(timeline); destroyPso(pso); destroyDevice(device);
    });
}
