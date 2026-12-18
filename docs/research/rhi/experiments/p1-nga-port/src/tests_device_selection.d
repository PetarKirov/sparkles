/**
RHG6, RHM1 and RHM7, not in the original: device selection that fails names
what the candidate lacks, a GPU heap has a CPU pointer exactly when its memory
type gives one, and `createTexture` refuses an offset it cannot honour.

Vulkan only: `hideCapabilities` is the Vulkan backend's test hook, and the
Metal backend does not check placements (see the evidence ledger).
*/
module tests_device_selection;

version (NgaMetal) {}
else:

import std.algorithm.searching : canFind;

import sparkles.test_runner.attributes : serial;

import tests_common;
import nga;

private bool fails(const(char*)[] hide)
{
    hideCapabilities(hide);
    scope (exit) hideCapabilities(null);
    clearLastErrorMessage();
    auto init = createDevice();
    if (init.error == GpuError.none)
        destroyDevice(init.device);
    return init.error == GpuError.unsupported;
}

@("nga.deviceSelection.namesWhatIsMissing")
@serial @system unittest
{
    onBigStack(() {
        // A driver that meets the requirements, or nothing to hide them from.
        destroyDevice(deviceOrSkip());
        version (NgaHeapEmulation) {}
        else
        {
            // The heap path requires the mesh-shader extension; the emulation does not.
            assert(fails(["VK_EXT_mesh_shader"]), "a hidden required extension: not unsupported");
            assert(lastErrorMessage.canFind("missing required Vulkan extensions:")
                && lastErrorMessage.canFind("VK_EXT_mesh_shader"), lastErrorMessage);
        }
        assert(fails(["samplerAnisotropy", "maintenance5"]), "hidden required features: not unsupported");
        assert(lastErrorMessage.canFind("missing required capabilities:")
            && lastErrorMessage.canFind("samplerAnisotropy") && lastErrorMessage.canFind("maintenance5"),
            lastErrorMessage);
        // A feature that is not required changes nothing.
        assert(!fails(["textureCompressionETC2"]), "a hidden optional feature failed creation");
    });
}

@("nga.textureHeap.placementOffsetsChecked")
@system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip();
        scope (exit) destroyDevice(device);
        const desc = TextureDesc(extent: Uint32x3(64, 64, 1),
            usage: TextureUsage.sampled | TextureUsage.transferDestination);
        const sa = getTextureSizeAlign(device, desc);
        assert(sa.size && sa.align_);
        assert(getDeviceCaps(device).textureHeapAlignment % sa.align_ == 0,
            "textureHeapAlignment is not a multiple of a texture's alignment");
        const stride = (sa.size + sa.align_ - 1) / sa.align_ * sa.align_;
        // Room for one texture at 0 and one at `stride`, but for its last byte.
        TextureHeap heap = createTextureHeap(device, stride + sa.size - 1);
        assert(heap.owner);
        scope (exit) destroyTextureHeap(heap);
        Texture* first = createTexture(device, desc, heap, 0);
        assert(first !is null, "an aligned offset inside the heap was refused");
        destroyTexture(first);
        assert(createTexture(device, desc, heap, stride) is null, "a texture past the heap's end was placed");
        assert(createTexture(device, desc, heap, heap.size) is null, "an offset at the heap's end was accepted");
        if (sa.align_ > 1)
            assert(createTexture(device, desc, heap, sa.align_ / 2) is null, "a misaligned offset was accepted");
        assert(createTexture(device, desc, heap, ulong.max / sa.align_ * sa.align_) is null,
            "an offset whose end wraps was accepted");
        assert(lastErrorMessage.canFind("create_texture"), lastErrorMessage);
        waitIdle(device);
    });
}

@("nga.gpuHeap.cpuPointerByType")
@system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip();
        scope (exit) destroyDevice(device);
        foreach (type; [MemoryType.cpuVisible, MemoryType.gpuOnly, MemoryType.readback])
        {
            GpuHeap heap = createGpuHeap(device, 4096, type);
            assert(heap.range.gpu !is null && heap.range.size == 4096, "no GPU range");
            assert((heap.range.cpu is null) == (type == MemoryType.gpuOnly), "a CPU pointer for the wrong type");
            destroyGpuHeap(heap);
        }
    });
}
