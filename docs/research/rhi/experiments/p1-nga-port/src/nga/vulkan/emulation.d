/**
P4a: the texture and sampler descriptor heaps emulated with descriptor
indexing, for drivers without `VK_EXT_descriptor_heap` (KosmicKrisp,
MoltenVK). Selected per device by `NGA_HEAP_EMULATION=1`.

One device-wide descriptor set holds every heap. Its layout is the one Slang
gives `DescriptorHandle<T>` under `BindlessDescriptorOptions.None` with
`-bindless-space-index 0` (`shaders/include-di/NoGraphicsAPI/shader.slang`):

| Binding | Descriptors                      | Written by                 |
| ------- | -------------------------------- | -------------------------- |
| 0       | `VK_DESCRIPTOR_TYPE_SAMPLER`     | `writeSamplerDescriptor`   |
| 2       | `VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE` | `writeTextureDescriptor`, sampled |
| 3       | `VK_DESCRIPTOR_TYPE_STORAGE_IMAGE` | `writeTextureDescriptor`, storage |

All three are update-after-bind, partially bound and updatable while pending.
A `TextureDescriptorHeap` is a range of slots in bindings 2 and 3 (the same
indices in both; a slot is live in the binding its last write chose), a
`SamplerDescriptorHeap` a range in binding 0. Selecting a heap pushes its first
slot into the push constants (`EmulatedPushData`); the shader adds it to every
index. The root's address takes the first eight bytes of the same block, so a
draw still pushes exactly one 8-byte value.

What the heap model provides and this one has to rebuild:

$(UL
$(LI $(B Image views.) A heap descriptor is written from a
    `VkImageViewCreateInfo`; here every texture slot owns a `VkImageView`,
    reference-counted so that copied slots share it and the last overwrite
    destroys it.)
$(LI $(B Samplers.) Likewise a `VkSampler` per distinct `SamplerDesc`, cached
    for the device's lifetime (`maxSamplerAllocationCount` bounds the distinct
    descriptions, not the slots).)
$(LI $(B Copies.) Descriptor copies may overlap here as in the heap model,
    which `VkCopyDescriptorSet` forbids within one set, so a copy rewrites the
    destination from the CPU shadow instead.)
$(LI $(B Thread safety.) `vkUpdateDescriptorSets` needs its set externally
    synchronized; with one set for the whole device, every descriptor write
    takes one spin lock, where the heap model's writes to different heaps are
    independent.)
)
*/
module nga.vulkan.emulation;

import core.stdc.stdlib : calloc, free, getenv, malloc, realloc;
import core.stdc.string : memmove;

import sparkles.vulkan.vulkan_c;

import nga.api;
import nga.vulkan.commands : vk;
import nga.vulkan.state;

@system nothrow @nogc:

/// Descriptor-set bindings (Slang's `BindlessDescriptorOptions.None`).
enum uint samplerBinding = 0;
enum uint sampledImageBinding = 2; /// ditto
enum uint storageImageBinding = 3; /// ditto

/// The push-constant block every emulated PSO shares.
struct EmulatedPushData
{
    ulong root; /// `emitRootPointer`'s address, pushed per draw.
    uint textureBase; /// The selected texture heap's first slot.
    uint samplerBase; /// The selected sampler heap's first slot.
}

static assert(EmulatedPushData.sizeof == 16 && EmulatedPushData.textureBase.offsetof == 8
    && EmulatedPushData.samplerBase.offsetof == 12);

enum VkShaderStageFlags pushStages = VK_SHADER_STAGE_VERTEX_BIT | VK_SHADER_STAGE_FRAGMENT_BIT
    | VK_SHADER_STAGE_COMPUTE_BIT;

/// Default global capacities, clamped to the device's update-after-bind
/// limits. `NGA_EMULATED_TEXTURE_SLOTS` / `NGA_EMULATED_SAMPLER_SLOTS` override.
enum uint defaultTextureSlots = 65_536;
enum uint defaultSamplerSlots = 8_192; /// ditto

private uint envOr(const(char)* name, uint fallback)
{
    import core.stdc.stdlib : strtoul;
    if (const(char)* value = getenv(name))
    {
        const parsed = strtoul(value, null, 10);
        if (parsed > 0 && parsed <= uint.max) return cast(uint) parsed;
    }
    return fallback;
}

private uint minimum(ulong a, ulong b) => cast(uint)(a < b ? a : b);

/// Creates the global set, its layout and pool, and the shared pipeline
/// layout. `false` (and nothing to destroy) on failure.
bool createHeapEmulation(ref DeviceState device, ref const VkPhysicalDeviceVulkan12Properties properties)
{
    auto e = make(HeapEmulation.init);
    const uint resourceLimit = properties.maxPerStageUpdateAfterBindResources / 2;
    e.textureCapacity = minimum(minimum(envOr("NGA_EMULATED_TEXTURE_SLOTS", defaultTextureSlots),
        minimum(properties.maxPerStageDescriptorUpdateAfterBindSampledImages,
            properties.maxPerStageDescriptorUpdateAfterBindStorageImages)),
        minimum(minimum(properties.maxDescriptorSetUpdateAfterBindSampledImages,
            properties.maxDescriptorSetUpdateAfterBindStorageImages), resourceLimit));
    e.samplerCapacity = minimum(envOr("NGA_EMULATED_SAMPLER_SLOTS", defaultSamplerSlots),
        minimum(properties.maxPerStageDescriptorUpdateAfterBindSamplers,
            properties.maxDescriptorSetUpdateAfterBindSamplers));
    if (e.textureCapacity == 0 || e.samplerCapacity == 0)
    {
        unmake(e);
        return false;
    }
    VkDescriptorSetLayoutBinding[3] bindings;
    enum VkDescriptorBindingFlags bindingFlag = VK_DESCRIPTOR_BINDING_UPDATE_AFTER_BIND_BIT
        | VK_DESCRIPTOR_BINDING_PARTIALLY_BOUND_BIT | VK_DESCRIPTOR_BINDING_UPDATE_UNUSED_WHILE_PENDING_BIT;
    VkDescriptorBindingFlags[3] flags = [bindingFlag, bindingFlag, bindingFlag];
    VkDescriptorSetLayoutBindingFlagsCreateInfo flagsInfo = {
        sType: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO,
        bindingCount: 3,
        pBindingFlags: flags.ptr,
    };
    VkDescriptorSetLayoutCreateInfo layoutInfo = {
        sType: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
        pNext: &flagsInfo,
        flags: VK_DESCRIPTOR_SET_LAYOUT_CREATE_UPDATE_AFTER_BIND_POOL_BIT,
        bindingCount: 3,
        pBindings: bindings.ptr,
    };
    // A layout past `maxPerSetDescriptors` must be one the driver reports as
    // supported (VUID-vkCreateDescriptorSetLayout-support-09582); halve the
    // capacities until it is. MoltenVK reports 1212 and refuses anything
    // larger, though a 139 264-descriptor set works on it;
    // `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1` keeps the full size there.
    const(char)* ignoreSupport = getenv("NGA_EMULATION_IGNORE_LAYOUT_SUPPORT");
    for (;;)
    {
        bindings[0] = VkDescriptorSetLayoutBinding(samplerBinding, VK_DESCRIPTOR_TYPE_SAMPLER,
            e.samplerCapacity, pushStages, null);
        bindings[1] = VkDescriptorSetLayoutBinding(sampledImageBinding, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
            e.textureCapacity, pushStages, null);
        bindings[2] = VkDescriptorSetLayoutBinding(storageImageBinding, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
            e.textureCapacity, pushStages, null);
        VkDescriptorSetLayoutSupport support = { sType: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_SUPPORT };
        vk.getDescriptorSetLayoutSupport(device.device, &layoutInfo, &support);
        if (support.supported || (ignoreSupport && ignoreSupport[0] == '1')) break;
        if (e.textureCapacity <= 64 && e.samplerCapacity <= 64)
        {
            if (errorCallback) errorCallback("Heap emulation: the driver supports no global descriptor set.", false);
            unmake(e);
            return false;
        }
        if (e.textureCapacity > 64) e.textureCapacity /= 2;
        if (e.samplerCapacity > 64) e.samplerCapacity /= 2;
    }
    e.textureSlots.reset(e.textureCapacity);
    e.samplerSlots.reset(e.samplerCapacity);
    bool ok = errorFromVk(vk.createDescriptorSetLayout(device.device, &layoutInfo, null, &e.setLayout),
        "vkCreateDescriptorSetLayout (heap emulation)") == GpuError.none;
    VkPushConstantRange pushRange = { stageFlags: pushStages, offset: 0, size: EmulatedPushData.sizeof };
    if (ok)
    {
        VkPipelineLayoutCreateInfo pipelineLayoutInfo = {
            sType: VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
            setLayoutCount: 1,
            pSetLayouts: &e.setLayout,
            pushConstantRangeCount: 1,
            pPushConstantRanges: &pushRange,
        };
        ok = errorFromVk(vk.createPipelineLayout(device.device, &pipelineLayoutInfo, null, &e.pipelineLayout),
            "vkCreatePipelineLayout (heap emulation)") == GpuError.none;
    }
    if (ok)
    {
        VkDescriptorPoolSize[3] sizes = [
            { type: VK_DESCRIPTOR_TYPE_SAMPLER, descriptorCount: e.samplerCapacity },
            { type: VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, descriptorCount: e.textureCapacity },
            { type: VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, descriptorCount: e.textureCapacity },
        ];
        VkDescriptorPoolCreateInfo poolInfo = {
            sType: VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            flags: VK_DESCRIPTOR_POOL_CREATE_UPDATE_AFTER_BIND_BIT,
            maxSets: 1,
            poolSizeCount: 3,
            pPoolSizes: sizes.ptr,
        };
        ok = errorFromVk(vk.createDescriptorPool(device.device, &poolInfo, null, &e.pool),
            "vkCreateDescriptorPool (heap emulation)") == GpuError.none;
    }
    if (ok)
    {
        VkDescriptorSetAllocateInfo allocateInfo = {
            sType: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            descriptorPool: e.pool,
            descriptorSetCount: 1,
            pSetLayouts: &e.setLayout,
        };
        ok = errorFromVk(vk.allocateDescriptorSets(device.device, &allocateInfo, &e.set),
            "vkAllocateDescriptorSets (heap emulation)") == GpuError.none;
    }
    device.emulation = e;
    if (!ok)
    {
        destroyHeapEmulation(device);
        return false;
    }
    return true;
}

/// Destroys what $(LREF createHeapEmulation) made and every cached sampler.
void destroyHeapEmulation(ref DeviceState device)
{
    auto e = device.emulation;
    if (!e) return;
    foreach (ref entry; e.samplers[0 .. e.samplerCount])
        vk.destroySampler(device.device, entry.sampler, null);
    free(e.samplers);
    if (e.pool) vk.destroyDescriptorPool(device.device, e.pool, null);
    if (e.pipelineLayout) vk.destroyPipelineLayout(device.device, e.pipelineLayout, null);
    if (e.setLayout) vk.destroyDescriptorSetLayout(device.device, e.setLayout, null);
    e.textureSlots.dispose();
    e.samplerSlots.dispose();
    unmake(e);
    device.emulation = null;
}

private void lock(HeapEmulation* e)
{
    import core.atomic : cas, pause;
    while (!cas(&e.locked, false, true)) pause();
}

private void unlock(HeapEmulation* e)
{
    import core.atomic : atomicStore, MemoryOrder;
    atomicStore!(MemoryOrder.rel)(e.locked, false);
}

// ---------------------------------------------------------------------------
// Heaps

/// `create_texture_descriptor_heap`, emulated: `capacity` slots of the
/// global set's image bindings.
TextureDescriptorHeapState* createEmulatedTextureHeap(DeviceState* device, uint capacity)
{
    auto e = device.emulation;
    uint base;
    lock(e);
    const bool allocated = e.textureSlots.allocate(capacity, base);
    unlock(e);
    if (!allocated)
    {
        reportSlots(device, "texture", capacity, e.textureCapacity);
        return null;
    }
    auto heap = make(TextureDescriptorHeapState(device));
    heap.capacity = capacity;
    heap.base = base;
    heap.views = cast(EmulatedView**) calloc(capacity, (EmulatedView*).sizeof);
    return heap;
}

/// `destroy_texture_descriptor_heap`, emulated: releases the slot range and
/// the views only this heap still references.
void destroyEmulatedTextureHeap(TextureDescriptorHeapState* heap)
{
    auto e = heap.state.emulation;
    foreach (view; heap.views[0 .. heap.capacity])
        releaseView(heap.state, view);
    free(heap.views);
    lock(e);
    e.textureSlots.deallocate(heap.base, heap.capacity);
    unlock(e);
    unmake(heap);
}

/// `create_sampler_descriptor_heap`, emulated.
SamplerDescriptorHeapState* createEmulatedSamplerHeap(DeviceState* device, uint capacity)
{
    auto e = device.emulation;
    uint base;
    lock(e);
    const bool allocated = e.samplerSlots.allocate(capacity, base);
    unlock(e);
    if (!allocated)
    {
        reportSlots(device, "sampler", capacity, e.samplerCapacity);
        return null;
    }
    auto heap = make(SamplerDescriptorHeapState(device));
    heap.capacity = capacity;
    heap.base = base;
    heap.samplers = cast(VkSampler*) calloc(capacity, VkSampler.sizeof);
    return heap;
}

/// `destroy_sampler_descriptor_heap`, emulated. Samplers stay cached.
void destroyEmulatedSamplerHeap(SamplerDescriptorHeapState* heap)
{
    auto e = heap.state.emulation;
    free(heap.samplers);
    lock(e);
    e.samplerSlots.deallocate(heap.base, heap.capacity);
    unlock(e);
    unmake(heap);
}

private void reportSlots(DeviceState* device, const(char)* kind, uint requested, uint total)
{
    import core.stdc.stdio : snprintf;
    if (!errorCallback) return;
    char[256] message = void;
    snprintf(message.ptr, message.length,
        "Heap emulation: no free range of %u %s slots in the global descriptor set (%u in all).",
        requested, kind, total);
    errorCallback(message.ptr, false);
}

// ---------------------------------------------------------------------------
// Descriptors

private void releaseView(DeviceState* device, EmulatedView* view)
{
    if (!view) return;
    if (--view.references == 0)
    {
        vk.destroyImageView(device.device, view.view, null);
        unmake(view);
        --device.emulation.liveViews;
    }
}

private VkWriteDescriptorSet imageWrite(HeapEmulation* e, uint slot, ref VkDescriptorImageInfo info, bool storage)
{
    VkWriteDescriptorSet write = {
        sType: VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        dstSet: e.set,
        dstBinding: storage ? storageImageBinding : sampledImageBinding,
        dstArrayElement: slot,
        descriptorCount: 1,
        descriptorType: storage ? VK_DESCRIPTOR_TYPE_STORAGE_IMAGE : VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
        pImageInfo: &info,
    };
    return write;
}

/**
`write_texture_descriptor`, emulated: a `VkImageView` from the very
`VkImageViewCreateInfo` the heap path hands `vkWriteResourceDescriptorsEXT`,
written into the slot's binding.
*/
void writeEmulatedTextureDescriptor(TextureDescriptorHeapState* heap, uint index,
    ref const VkImageViewCreateInfo viewInfo, bool storage)
{
    DeviceState* device = heap.state;
    auto e = device.emulation;
    auto view = make(EmulatedView(null, 1, storage));
    if (errorFromVk(vk.createImageView(device.device, cast(VkImageViewCreateInfo*) &viewInfo, null, &view.view),
            "vkCreateImageView (heap emulation)") != GpuError.none)
    {
        unmake(view);
        return;
    }
    VkDescriptorImageInfo info = { imageView: view.view, imageLayout: VK_IMAGE_LAYOUT_GENERAL };
    auto write = imageWrite(e, heap.base + index, info, storage);
    lock(e);
    ++e.liveViews;
    vk.updateDescriptorSets(device.device, 1, &write, 0, null);
    unlock(e);
    releaseView(device, heap.views[index]);
    heap.views[index] = view;
}

/// `copy_texture_descriptors`, emulated: the views move in the shadow (and
/// gain references), then the destination slots are rewritten from it.
void copyEmulatedTextureDescriptors(const(TextureDescriptorHeapState)* sourceConst, uint sourceIndex,
    TextureDescriptorHeapState* destination, uint destinationIndex, uint count)
{
    auto source = cast(TextureDescriptorHeapState*) sourceConst;
    assert(source && destination && source.state == destination.state);
    assert(sourceIndex <= source.capacity && count <= source.capacity - sourceIndex);
    assert(destinationIndex <= destination.capacity && count <= destination.capacity - destinationIndex);
    if (!count || (source == destination && sourceIndex == destinationIndex)) return;
    DeviceState* device = destination.state;
    auto e = device.emulation;
    auto moved = cast(EmulatedView**) malloc(count * (EmulatedView*).sizeof);
    moved[0 .. count] = source.views[sourceIndex .. sourceIndex + count];
    foreach (view; moved[0 .. count])
        if (view) ++view.references;
    auto writes = cast(VkWriteDescriptorSet*) malloc(count * VkWriteDescriptorSet.sizeof);
    auto infos = cast(VkDescriptorImageInfo*) malloc(count * VkDescriptorImageInfo.sizeof);
    uint writeCount = 0;
    foreach (i, view; moved[0 .. count])
    {
        if (!view) continue;
        infos[writeCount] = VkDescriptorImageInfo(null, view.view, VK_IMAGE_LAYOUT_GENERAL);
        writes[writeCount] = imageWrite(e, destination.base + destinationIndex + cast(uint) i, infos[writeCount], view.storage);
        ++writeCount;
    }
    if (writeCount)
    {
        lock(e);
        vk.updateDescriptorSets(device.device, writeCount, writes, 0, null);
        unlock(e);
    }
    foreach (i; 0 .. count)
    {
        releaseView(device, destination.views[destinationIndex + i]);
        destination.views[destinationIndex + i] = moved[i];
    }
    free(infos);
    free(writes);
    free(moved);
}

/// The device's `VkSampler` for `info`, created on first use.
private VkSampler cachedSampler(DeviceState* device, in SamplerDesc desc, ref const VkSamplerCreateInfo info)
{
    auto e = device.emulation;
    foreach (ref entry; e.samplers[0 .. e.samplerCount])
        if (entry.desc == desc)
            return entry.sampler;
    VkSampler sampler;
    if (errorFromVk(vk.createSampler(device.device, cast(VkSamplerCreateInfo*) &info, null, &sampler), "vkCreateSampler (heap emulation)")
            != GpuError.none)
        return null;
    if (e.samplerCount == e.samplerCacheCapacity)
    {
        e.samplerCacheCapacity = e.samplerCacheCapacity ? e.samplerCacheCapacity * 2 : 16;
        e.samplers = cast(SamplerCacheEntry*) realloc(e.samplers, e.samplerCacheCapacity * SamplerCacheEntry.sizeof);
    }
    e.samplers[e.samplerCount++] = SamplerCacheEntry(desc, sampler);
    return sampler;
}

private VkWriteDescriptorSet samplerWrite(HeapEmulation* e, uint slot, ref VkDescriptorImageInfo info)
{
    VkWriteDescriptorSet write = {
        sType: VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
        dstSet: e.set,
        dstBinding: samplerBinding,
        dstArrayElement: slot,
        descriptorCount: 1,
        descriptorType: VK_DESCRIPTOR_TYPE_SAMPLER,
        pImageInfo: &info,
    };
    return write;
}

/// `write_sampler_descriptor`, emulated.
void writeEmulatedSamplerDescriptor(SamplerDescriptorHeapState* heap, uint index, in SamplerDesc desc,
    ref const VkSamplerCreateInfo info)
{
    DeviceState* device = heap.state;
    auto e = device.emulation;
    lock(e);
    VkSampler sampler = cachedSampler(device, desc, info);
    if (sampler)
    {
        VkDescriptorImageInfo imageInfo = { sampler: sampler };
        auto write = samplerWrite(e, heap.base + index, imageInfo);
        vk.updateDescriptorSets(device.device, 1, &write, 0, null);
        heap.samplers[index] = sampler;
    }
    unlock(e);
}

/// `copy_sampler_descriptors`, emulated.
void copyEmulatedSamplerDescriptors(const(SamplerDescriptorHeapState)* sourceConst, uint sourceIndex,
    SamplerDescriptorHeapState* destination, uint destinationIndex, uint count)
{
    auto source = cast(SamplerDescriptorHeapState*) sourceConst;
    assert(source && destination && source.state == destination.state);
    assert(sourceIndex <= source.capacity && count <= source.capacity - sourceIndex);
    assert(destinationIndex <= destination.capacity && count <= destination.capacity - destinationIndex);
    if (!count || (source == destination && sourceIndex == destinationIndex)) return;
    DeviceState* device = destination.state;
    auto e = device.emulation;
    memmove(destination.samplers + destinationIndex, source.samplers + sourceIndex, count * VkSampler.sizeof);
    auto writes = cast(VkWriteDescriptorSet*) malloc(count * VkWriteDescriptorSet.sizeof);
    auto infos = cast(VkDescriptorImageInfo*) malloc(count * VkDescriptorImageInfo.sizeof);
    uint writeCount = 0;
    foreach (i; 0 .. count)
    {
        VkSampler sampler = destination.samplers[destinationIndex + i];
        if (!sampler) continue;
        infos[writeCount] = VkDescriptorImageInfo(sampler, null, VK_IMAGE_LAYOUT_UNDEFINED);
        writes[writeCount] = samplerWrite(e, destination.base + destinationIndex + i, infos[writeCount]);
        ++writeCount;
    }
    if (writeCount)
    {
        lock(e);
        vk.updateDescriptorSets(device.device, writeCount, writes, 0, null);
        unlock(e);
    }
    free(infos);
    free(writes);
}

// ---------------------------------------------------------------------------
// Recording

/// Binds the global set at both bind points a command buffer can use.
void bindEmulatedHeaps(DeviceState* device, VkCommandBuffer commandBuffer, bool graphics)
{
    auto e = device.emulation;
    vk.cmdBindDescriptorSets(commandBuffer, VK_PIPELINE_BIND_POINT_COMPUTE, e.pipelineLayout, 0, 1, &e.set, 0, null);
    if (graphics)
        vk.cmdBindDescriptorSets(commandBuffer, VK_PIPELINE_BIND_POINT_GRAPHICS, e.pipelineLayout, 0, 1, &e.set, 0, null);
}

/// The root pointer: the first eight bytes of the push-constant block.
pragma(inline, true)
void pushEmulatedRoot(DeviceState* device, VkCommandBuffer commandBuffer, const(void)* root)
{
    vk.cmdPushConstants(commandBuffer, device.emulation.pipelineLayout, pushStages, 0, root.sizeof, cast(void*) &root);
}

/// Selects a heap: its first slot into the block's texture or sampler base.
void pushEmulatedHeapBase(DeviceState* device, VkCommandBuffer commandBuffer, bool sampler, uint base)
{
    vk.cmdPushConstants(commandBuffer, device.emulation.pipelineLayout, pushStages,
        sampler ? EmulatedPushData.samplerBase.offsetof : EmulatedPushData.textureBase.offsetof, uint.sizeof, cast(void*) &base);
}
