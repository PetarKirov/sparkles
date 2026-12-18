/**
A reproducer, not a test: it records a hazard on purpose and passes either way.

A render pass writes the target, then a copy reads it with NO barrier. Mode 0
reads with `vkCmdCopyImageToMemoryKHR` (`copyTextureToMemory`, the
device-address command); mode 1 with the classic `vkCmdCopyImageToBuffer2` on
the readback heap's `VkBuffer`. Under the Khronos layer with
`VK_KHRONOS_VALIDATION_VALIDATE_SYNC=true` (1.4.363), only mode 1 reports
SYNC-HAZARD-READ-AFTER-WRITE (`results/syncval-probe.txt`): synchronization
validation does not see the address commands of `VK_KHR_device_address_commands`.

    ./run.sh radv test --validate   # or, for just these two:
    VK_INSTANCE_LAYERS=VK_LAYER_KHRONOS_validation VK_KHRONOS_VALIDATION_VALIDATE_SYNC=true \
        ./build/p1-nga-port-test-unittest -t 1 -i probe
*/
module tests_syncval_probe;
import core.stdc.stdlib : free;
import core.stdc.stdio : printf;
import sparkles.vulkan.vulkan_c;
import tests_common;
import nga;
import nga.vulkan.state;
import nga.vulkan.commands : vk;

void probe(uint mode) @system
{
    Device* device = deviceOrSkip(DeviceDesc(timestampQueryCount: 0));
    auto vertex = loadShader(import("render_continuation.vert.spv"));
    auto fragment = loadShader(import("render_continuation.frag.spv"));
    ColorTargetDesc[1] targets = [ColorTargetDesc(format: Format.rgba8Unorm)];
    PSO* pso = createGraphicsPso(device, GraphicsPSODesc(vertex: ShaderStage(vertex, "vertexMain"),
        fragment: ShaderStage(fragment, "fragmentMain"), colorTargets: targets[]));
    TimelineSemaphore* timeline = createTimelineSemaphore(device);
    CommandPool* pool = createCommandPool(device);
    GpuHeap readback = createGpuHeap(device, 8 * 8 * 4, MemoryType.readback);
    const desc = TextureDesc(extent: Uint32x3(8, 8, 1), usage: TextureUsage.colorAttachment | TextureUsage.transferSource);
    TextureHeap heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
    Texture* texture = createTexture(device, desc, heap, 0);
    RenderView* view = createRenderView(texture);
    CommandBuffer* commands = beginCommands(pool);
    initializeTexture(commands, texture);
    ColorAttachment[1] colors = [ColorAttachment(renderView: view, load: LoadOp.clear)];
    beginRenderPass(commands, RenderingDesc(colors: colors[]));
    bindPso(commands, pso);
    draw(commands, null, 3);
    endRenderPass(commands);
    printf("PROBE mode %u: copy without barrier\n", mode);
    if (mode == 0)
        copyTextureToMemory(commands, texture, gpuRange(readback));
    else
    {
        auto owner = cast(GpuHeapOwnerState*) readback.owner;
        VkBufferImageCopy2 region = { sType: VK_STRUCTURE_TYPE_BUFFER_IMAGE_COPY_2,
            imageSubresource: VkImageSubresourceLayers(VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1), imageExtent: VkExtent3D(8, 8, 1) };
        VkCopyImageToBufferInfo2 info = { sType: VK_STRUCTURE_TYPE_COPY_IMAGE_TO_BUFFER_INFO_2,
            srcImage: st(texture).image, srcImageLayout: VK_IMAGE_LAYOUT_GENERAL, dstBuffer: owner.backing.buffer,
            regionCount: 1, pRegions: &region };
        auto fn = cast(PFN_vkCmdCopyImageToBuffer2) vk.getDeviceProcAddr(st(device).device, "vkCmdCopyImageToBuffer2");
        fn(st(commands).commandBuffer, &info);
    }
    endCommands(commands);
    submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: TimelinePoint(timeline, 1)));
    waitTimeline(TimelinePoint(timeline, 1));
    waitIdle(device);
    printf("PROBE mode %u: done\n", mode);
    destroyRenderView(view); destroyTexture(texture); destroyTextureHeap(heap); destroyGpuHeap(readback);
    destroyCommandPool(pool); destroyTimelineSemaphore(timeline); destroyPso(pso); destroyDevice(device);
}

@("probe.syncval.addressCopy") @system unittest { onBigStack(() => probe(0)); }
@("probe.syncval.classicCopy") @system unittest { onBigStack(() => probe(1)); }
