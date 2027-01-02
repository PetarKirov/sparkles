/**
Descriptor heaps: slots the CPU writes at once and shaders index
($(LINK2 ../../../../../docs/specs/rhi/descriptors.md, descriptor heaps), RHD1
to RHD8).

A heap is a mapped buffer of descriptors, followed by the range the driver
reserves for itself, and a copy of the slots in the host's own memory. The
mapped buffer is slow to read, so copies read the host's.

Nothing here is shared between slots, so calls for disjoint slots run at once
without a lock (RHD5).
*/
module sparkles.rhi.vulkan.descriptors;

import core.stdc.string : memcpy, memmove;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.format : Format, getTextureFormatInfo;
import sparkles.rhi.host : make, makeArray, Pinned, unmake, unmakeArray;
import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.commands : keep, named, naming, reserve;
import sparkles.rhi.vulkan.convert : toVk, toVkView, viewable;
import sparkles.rhi.vulkan.memory : allocate, heapUsage, releaseHeap;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.result : resultName;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

/// The largest descriptor of any device (Vulkan's limits table). A descriptor
/// is made in a buffer of this size first, so that a failure leaves its slot.
enum size_t maxDescriptorSize = 256;

/// How many samples an anisotropic sampler takes. A device that has any offers
/// sixteen, which costs more than it shows.
private enum float maxAnisotropy = 4;

/// What a driver asks of its heaps of one kind.
@safe struct HeapShape
{
    ulong stride; /// From one slot to the next.
    ulong slotAlignment; /// Of the reserved range.
    ulong heapAlignment; /// Of the heap's address.
    ulong reserved; /// How many bytes the driver keeps behind the slots.
    ulong maxSize; /// Of the whole, the reserved range included.

@safe pure nothrow @nogc:
    /// Where the reserved range of a heap with `capacity` slots starts.
    ulong reservedOffset(uint capacity) const => alignUp(capacity * stride, slotAlignment);

    /// How many bytes such a heap has.
    ulong size(uint capacity) const => reservedOffset(capacity) + reserved;
}

private ulong alignUp(ulong value, ulong alignment) @safe pure => (value + alignment - 1) / alignment * alignment;

///
@("rhi.vulkan.descriptors.HeapShape")
@safe pure nothrow @nogc unittest
{
    // A slot of 32 bytes, and a reserved range that starts at a multiple of 64.
    const shape = HeapShape(stride: 32, slotAlignment: 64, heapAlignment: 256, reserved: 100, maxSize: 1 << 20);
    assert(shape.reservedOffset(1) == 64 && shape.size(1) == 164);
    assert(shape.reservedOffset(2) == 64 && shape.reservedOffset(3) == 128);
    // No capacity overflows.
    assert(shape.size(uint.max) == alignUp(uint.max * 32UL, 64) + 100);
}

/// Ditto, from the driver's words.
HeapShape shapeOf(ref const VkPhysicalDeviceDescriptorHeapPropertiesEXT p, bool samplers) @safe pure
{
    if (samplers)
        return HeapShape(p.samplerDescriptorSize, p.samplerDescriptorAlignment, p.samplerHeapAlignment,
            p.minSamplerHeapReservedRange, p.maxSamplerHeapSize);
    const alignment = p.imageDescriptorAlignment > p.bufferDescriptorAlignment ? p.imageDescriptorAlignment
        : p.bufferDescriptorAlignment;
    return HeapShape(p.imageDescriptorSize, alignment, p.resourceHeapAlignment, p.minResourceHeapReservedRange,
        p.maxResourceHeapSize);
}

// ---------------------------------------------------------------------------
// Heaps

/// A heap of `T`, a texture or a sampler descriptor heap.
T* createHeap(T)(Device* device, uint capacity)
{
    enum bool samplers = is(T == SamplerDescriptorHeap);
    enum call = "create" ~ T.stringof;
    const pinned = Pinned.enter();
    auto d = st(device);
    if (isLost!"admission"(*d))
        return lostNull!T(*d, call);
    if (capacity == 0)
        return refused!T(*d, call, GpuError.invalidArgument, "a heap without slots");
    const shape = &d.descriptorShapes[samplers];
    if (shape.size(capacity) > shape.maxSize || shape.size(capacity) + shape.heapAlignment > d.caps.maxHeapSize)
        return refused!T(*d, call, GpuError.outOfMemory, "more slots than the driver allows");
    auto state = make!DescriptorHeapState();
    auto part = make!NativeHeap();
    bool ok;
    ubyte[] shadow = makeArray!ubyte(cast(size_t)(capacity * shape.stride), ok);
    if (part !is null)
        part.part.release = &releaseHeap;
    auto error = GpuError.outOfMemory;
    void* mapped;
    if (!ok || state is null || part is null)
        cast(void) hostFull!T(*d, call);
    else
        // The driver aligns no buffer to a heap's alignment for us.
        error = allocate(*d, *part, shape.size(capacity) + shape.heapAlignment - 1, MemoryType.cpuVisible,
            heapUsage | VK_BUFFER_USAGE_DESCRIPTOR_HEAP_BIT_EXT);
    if (error == GpuError.none)
        error = creationError(*d, native!"MapMemory"(*d, d.handle, part.memory, 0UL, cast(ulong) VK_WHOLE_SIZE, 0u,
            &mapped), "vkMapMemory");
    if (error != GpuError.none)
    {
        if (part !is null)
            discard(*d, &part.part, pinned);
        unmakeArray(shadow);
        unmake(state);
        return null;
    }
    auto addressInfo = vkInfo(VkBufferDeviceAddressInfo(buffer: part.buffer));
    const address = native!"GetBufferDeviceAddress"(*d, d.handle, &addressInfo);
    state.device = d;
    state.native = part;
    state.capacity = capacity;
    state.stride = cast(size_t) shape.stride;
    state.shadow = shadow;
    state.address = alignUp(address, shape.heapAlignment);
    state.mapped = cast(ubyte*) mapped + (state.address - address);
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return cast(T*) state;
}

/// Destroys one that nothing uses.
void destroyHeap(T)(T* heap)
{
    auto state = st(heap);
    if (state is null)
        return;
    const pinned = Pinned.enter();
    state.uses.drain(); // on a lost device a call may be inside (RHQ16)
    releaseNative(*state.device, &state.native.part, pinned);
    unmakeArray(state.shadow);
    unmake(state);
}

/// Whether `count` slots from `slot` lie in `heap`.
private bool holds(ref const DescriptorHeapState heap, uint slot, uint count) pure
    => slot <= heap.capacity && count <= heap.capacity - slot;

/// Copies slots from the host's copy to where the GPU reads them.
private void publish(ref DescriptorHeapState heap, uint slot, uint count)
{
    const at = slot * heap.stride, bytes = count * heap.stride;
    memcpy(heap.mapped + at, heap.shadow.ptr + at, bytes);
}

/// Puts a descriptor that was made whole into its slot.
private void store(ref DescriptorHeapState heap, uint slot, ref const ubyte[maxDescriptorSize] made)
{
    memcpy(heap.shadow.ptr + slot * heap.stride, made.ptr, heap.stride);
    publish(heap, slot, 1);
}

/// The error of a write, which the callback is told.
private GpuError failed(ref DeviceState d, string call, GpuError error, string why)
{
    d.diagnostics.report(call, ": ", why, " (", nameOf(error), ")");
    return error;
}

/// ditto: of a failed native write. Past the driver's limit on views or
/// samplers it is out of memory, and else what RHQ14 maps it to (RHD3).
private GpuError writeError(ref DeviceState d, VkResult result, string operation)
    => result == VK_ERROR_TOO_MANY_OBJECTS ? failed(d, operation, GpuError.outOfMemory, resultName(result))
        : mapFailure(d, result, operation);

// ---------------------------------------------------------------------------
// Writes

/// The aspect a slot reads; zero where the format has no such one.
private VkImageAspectFlags aspectOf(Format format, TextureAspect aspect) @safe pure
{
    const info = getTextureFormatInfo(format);
    final switch (aspect)
    {
    case TextureAspect.automatic:
        return info.depth ? VK_IMAGE_ASPECT_DEPTH_BIT : info.stencil ? VK_IMAGE_ASPECT_STENCIL_BIT
            : VK_IMAGE_ASPECT_COLOR_BIT;
    case TextureAspect.color:
        return info.depth || info.stencil ? 0 : VK_IMAGE_ASPECT_COLOR_BIT;
    case TextureAspect.depth:
        return info.depth ? VK_IMAGE_ASPECT_DEPTH_BIT : 0;
    case TextureAspect.stencil:
        return info.stencil ? VK_IMAGE_ASPECT_STENCIL_BIT : 0;
    }
}

/// Why `texture` has no view like `desc`, or null where it has. That its format
/// lacks the use is a matter of the device alone, and has a check of its own.
private string misfit(ref const TextureDesc texture, ref const TextureDescriptorDesc desc)
{
    const sampled = desc.kind == TextureDescriptorKind.sampled;
    if (!(texture.usage & (sampled ? TextureUsage.sampled : TextureUsage.storage)))
        return sampled ? "the texture has no sampled usage" : "the texture has no storage usage";
    if (aspectOf(texture.format, desc.aspect) == 0)
        return "the texture's format has no such aspect";
    if (desc.format != Format.undefined && desc.format != texture.format)
    {
        if (!texture.mutableFormat)
            return "the texture was not made for views of other formats";
        if (!viewable(texture.format, desc.format))
            return "no view has that format";
    }
    // Zero counts take what remains, which is something.
    if (desc.baseMip >= texture.mipLevels || desc.mipCount > texture.mipLevels - desc.baseMip)
        return "no such levels";
    if (!sampled && desc.mipCount > 1)
        return "a storage slot holds one level";
    const slices = texture.type == TextureType.threeD ? 1 : texture.slices;
    if (desc.baseSlice >= slices || desc.sliceCount > slices - desc.baseSlice)
        return "no such slices";
    const count = desc.sliceCount == 0 ? slices - desc.baseSlice : desc.sliceCount;
    switch (texture.type)
    {
    case TextureType.cube, TextureType.cubeArray: // whole cubes of the texture (RHD3)
        return desc.baseSlice % 6 == 0 && count % 6 == 0 ? null : "a cube's view has six slices, from a cube's first";
    default:
        return null;
    }
}

GpuError writeTextureDescriptor(TextureDescriptorHeap* heap, uint slot, Texture* texture,
    ref const TextureDescriptorDesc desc)
{
    enum call = "writeTextureDescriptor";
    if (heap is null || texture is null)
        return GpuError.invalidArgument;
    auto h = st(heap);
    auto t = st(texture);
    auto d = h.device;
    // In the heap and the texture until it returns (RHQ16).
    const inside = enterAll(*d, named(h, t));
    if (inside.lost)
        return GpuError.deviceLost;
    pass!"descriptorWriting"(*d);
    if (!holds(*h, slot, 1))
        return failed(*d, call, GpuError.invalidArgument, "no such slot");
    if (const why = misfit(t.desc, desc))
        return failed(*d, call, GpuError.invalidArgument, why);
    const sampled = desc.kind == TextureDescriptorKind.sampled;
    if (desc.format != Format.undefined && desc.format != t.desc.format
            && !(d.caps.formatUses(desc.format, t.desc.type) & (sampled ? FormatUse.sampled : FormatUse.storage)))
        return failed(*d, call, GpuError.unsupported, "the view's format lacks the use on this device");
    auto usage = vkInfo(VkImageViewUsageCreateInfo(
        usage: sampled ? VK_IMAGE_USAGE_SAMPLED_BIT : VK_IMAGE_USAGE_STORAGE_BIT));
    const levels = !sampled ? 1 : desc.mipCount == 0 ? VK_REMAINING_MIP_LEVELS : desc.mipCount;
    auto view = vkInfo(VkImageViewCreateInfo(pNext: &usage, image: t.native.image, viewType: toVkView(t.desc.type),
        format: toVk(desc.format == Format.undefined ? t.desc.format : desc.format),
        subresourceRange: VkImageSubresourceRange(aspectOf(t.desc.format, desc.aspect), desc.baseMip, levels,
            desc.baseSlice, desc.sliceCount == 0 ? VK_REMAINING_ARRAY_LAYERS : desc.sliceCount)));
    auto image = vkInfo(VkImageDescriptorInfoEXT(pView: &view, layout: VK_IMAGE_LAYOUT_GENERAL));
    auto info = vkInfo(VkResourceDescriptorInfoEXT(
        type: sampled ? VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE : VK_DESCRIPTOR_TYPE_STORAGE_IMAGE));
    info.data.pImage = &image;
    align(16) ubyte[maxDescriptorSize] made;
    auto into = VkHostAddressRangeEXT(made.ptr, h.stride);
    const result = native!"WriteResourceDescriptorsEXT"(*d, d.handle, 1u, &info, &into);
    if (result != VK_SUCCESS)
        return writeError(*d, result, "vkWriteResourceDescriptorsEXT");
    store(*h, slot, made);
    return GpuError.none;
}

GpuError writeSampler(SamplerDescriptorHeap* heap, uint slot, ref const SamplerDesc desc)
{
    enum call = "writeSampler";
    if (heap is null)
        return GpuError.invalidArgument;
    auto h = st(heap);
    auto d = h.device;
    const inside = enter(*d, h.uses);
    if (inside.lost)
        return GpuError.deviceLost;
    pass!"descriptorWriting"(*d);
    if (!holds(*h, slot, 1))
        return failed(*d, call, GpuError.invalidArgument, "no such slot");
    if (desc.anisotropic && !d.caps.samplerAnisotropy)
        return failed(*d, call, GpuError.unsupported, "the device has no anisotropic filtering");
    auto info = vkInfo(VkSamplerCreateInfo(magFilter: toVk(desc.magFilter), minFilter: toVk(desc.minFilter),
        mipmapMode: desc.mipFilter == Filter.linear ? VK_SAMPLER_MIPMAP_MODE_LINEAR : VK_SAMPLER_MIPMAP_MODE_NEAREST,
        addressModeU: toVk(desc.addressU), addressModeV: toVk(desc.addressV), addressModeW: toVk(desc.addressW),
        anisotropyEnable: desc.anisotropic, maxAnisotropy: desc.anisotropic ? maxAnisotropy : 1,
        compareEnable: desc.compareEnabled, compareOp: toVk(desc.compare), maxLod: VK_LOD_CLAMP_NONE));
    align(16) ubyte[maxDescriptorSize] made;
    auto into = VkHostAddressRangeEXT(made.ptr, h.stride);
    const result = native!"WriteSamplerDescriptorsEXT"(*d, d.handle, 1u, &info, &into);
    if (result != VK_SUCCESS)
        return writeError(*d, result, "vkWriteSamplerDescriptorsEXT");
    store(*h, slot, made);
    return GpuError.none;
}

// ---------------------------------------------------------------------------
// Copies

/// Copies slots between two heaps of one kind, or within one, as if all were
/// read before any is written (RHD2).
GpuError copySlots(string call, T)(T* destination, uint destinationSlot, T* source, uint sourceSlot, uint count)
{
    if (destination is null || source is null)
        return GpuError.invalidArgument;
    auto to = st(destination), from = st(source);
    auto d = to.device;
    const inside = enterAll(*d, named(to, from));
    if (inside.lost)
        return GpuError.deviceLost;
    pass!"descriptorWriting"(*d);
    if (!holds(*to, destinationSlot, count) || !holds(*from, sourceSlot, count))
        return failed(*d, call, GpuError.invalidArgument, "no such slots");
    if (count == 0)
        return GpuError.none;
    memmove(to.shadow.ptr + destinationSlot * to.stride, from.shadow.ptr + sourceSlot * from.stride, count * to.stride);
    publish(*to, destinationSlot, count);
    return GpuError.none;
}

// ---------------------------------------------------------------------------
// Binding

/// Makes `heap` the one whose slots later commands index (RHD6).
void setHeap(T)(CommandBuffer* commands, T* heap)
{
    enum bool samplers = is(T == SamplerDescriptorHeap);
    auto h = st(heap);
    naming!("set" ~ T.stringof)(commands, (ref BufferState buffer) {
        if (!reserve(buffer))
            return;
        static if (samplers)
            keep(buffer, () => CommandRecord(kind: CommandKind.setSamplerDescriptorHeap, samplers: heap));
        else
            keep(buffer, () => CommandRecord(kind: CommandKind.setTextureDescriptorHeap, textures: heap));
        auto d = buffer.pool.device;
        const shape = &d.descriptorShapes[samplers];
        auto info = vkInfo(VkBindHeapInfoEXT(reservedRangeOffset: shape.reservedOffset(h.capacity),
            reservedRangeSize: shape.reserved));
        info.heapRange.address = h.address;
        info.heapRange.size = shape.size(h.capacity);
        native!(samplers ? "CmdBindSamplerHeapEXT" : "CmdBindResourceHeapEXT")(*d, buffer.handle, &info);
    }, h);
}
