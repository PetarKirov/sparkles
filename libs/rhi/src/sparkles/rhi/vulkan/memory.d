/**
GPU heaps, texture heaps and the textures placed in them
($(LINK2 ../../../../../docs/specs/rhi/memory.md, memory), RHM1 to RHM7).

A GPU heap is one `VkBuffer` with a device address over one dedicated
`VkDeviceMemory`. A texture heap is one allocation of the single memory type
chosen for textures when the device is opened.
*/
module sparkles.rhi.vulkan.memory;

import core.bitop : bsr;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.format : Format, formatCount, getTextureFormatInfo;
import sparkles.rhi.host : make, Pinned, unmake;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.convert : neededFeatures, storageFeatures, toVk, viewable;
import sparkles.rhi.vulkan.flags : VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @safe nothrow @nogc:

// ---------------------------------------------------------------------------
// Memory types

private enum uint coherent = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

/// Kinds of memory no heap is made of: what it means to read them, or that
/// every access bypasses the GPU's caches, is not what a program asked for.
private enum uint forbidden = VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT | VK_MEMORY_PROPERTY_PROTECTED_BIT
    | VK_MEMORY_PROPERTY_DEVICE_COHERENT_BIT_AMD | VK_MEMORY_PROPERTY_DEVICE_UNCACHED_BIT_AMD;

/**
How well memory with `flags` serves `type`: zero not at all, and otherwise more
is better. Readback prefers cached memory of the host's to everything else, a
device's own write-combined memory last (RHM2).
*/
uint memoryScore(MemoryType type, uint flags) @safe pure
{
    if (flags & forbidden)
        return 0;
    const local = (flags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) != 0;
    const cached = (flags & VK_MEMORY_PROPERTY_HOST_CACHED_BIT) != 0;
    const mapped = (flags & coherent) == coherent;
    final switch (type)
    {
    case MemoryType.cpuVisible:
        return mapped ? 1 + 2 * local + !cached : 0;
    case MemoryType.gpuOnly:
        return 1 + 2 * local + !(flags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    case MemoryType.readback:
        return mapped ? 1 + 2 * cached + !local : 0;
    }
}

/// The memory types among `bits` that serve `type`, best first.
struct RankedTypes
{
    uint[VK_MAX_MEMORY_TYPES] indices;
    uint count;
}

/// ditto
RankedTypes rankMemoryTypes(ref const VkPhysicalDeviceMemoryProperties memory, MemoryType type, uint bits) @safe pure
{
    RankedTypes ranked;
    uint[VK_MAX_MEMORY_TYPES] scores;
    foreach (uint i; 0 .. memory.memoryTypeCount)
    {
        const score = bits & (1u << i) ? memoryScore(type, memory.memoryTypes[i].propertyFlags) : 0;
        if (score == 0)
            continue;
        // Insertion keeps the driver's order among equals, which is its preference.
        uint at = ranked.count++;
        for (; at > 0 && scores[at - 1] < score; --at)
        {
            scores[at] = scores[at - 1];
            ranked.indices[at] = ranked.indices[at - 1];
        }
        scores[at] = score;
        ranked.indices[at] = i;
    }
    return ranked;
}

@("rhi.vulkan.memory.memoryScore")
@safe pure nothrow @nogc unittest
{
    enum uint local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, cached = VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    with (MemoryType)
    {
        // RADV's four kinds, in the order each use wants them.
        assert(memoryScore(readback, coherent | cached) > memoryScore(readback, coherent));
        assert(memoryScore(readback, coherent) > memoryScore(readback, coherent | local));
        assert(memoryScore(readback, coherent | cached | local) > memoryScore(readback, coherent));
        assert(memoryScore(cpuVisible, coherent | local) > memoryScore(cpuVisible, coherent));
        assert(memoryScore(cpuVisible, coherent) > memoryScore(cpuVisible, coherent | cached));
        assert(memoryScore(gpuOnly, local) > memoryScore(gpuOnly, coherent | local));
        assert(memoryScore(readback, local) == 0 && memoryScore(cpuVisible, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) == 0);
        assert(memoryScore(gpuOnly, local | VK_MEMORY_PROPERTY_PROTECTED_BIT) == 0);
    }
}

@system:

/// Everything a GPU heap's bytes may be used for. Shaders reach them by address,
/// which is no storage-buffer use, and a copy would have to declare one.
enum uint heapUsage = VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
    | VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT
    | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;

private VkBufferCreateInfo heapInfo(ref DeviceState d, ulong size, uint usage)
    => vkInfo(VkBufferCreateInfo(size: size, usage: usage, sharingMode: d.sharing,
        queueFamilyIndexCount: d.familyCount, pQueueFamilyIndices: d.families.ptr));

/// The memory types a GPU heap can be bound to.
uint heapMemoryTypes(ref DeviceState d)
{
    auto info = heapInfo(d, 1, heapUsage);
    auto query = vkInfo(VkDeviceBufferMemoryRequirements(pCreateInfo: &info));
    auto needs = vkInfo!VkMemoryRequirements2();
    native!"GetDeviceBufferMemoryRequirements"(d, d.handle, &query, &needs);
    return needs.memoryRequirements.memoryTypeBits;
}

/// How large the heap behind a memory type is. No allocation may exceed it.
private ulong heapSizeOf(ref const DeviceState d, uint type)
    => d.memory.memoryHeaps[d.memory.memoryTypes[type].heapIndex].size;

/// `vkAllocateMemory`, unless as many allocations live as the driver allows
/// (RHM5).
private VkResult allocateMemory(ref DeviceState d, ref VkMemoryAllocateInfo info, VkDeviceMemory* memory)
{
    uint live = NativePlatform.load!(Order.relaxed)(d.allocations);
    do
        if (live >= d.maxAllocations)
            return VK_ERROR_TOO_MANY_OBJECTS;
    while (!NativePlatform.cas!(Order.acqRel)(d.allocations, live, live + 1));
    const result = native!"AllocateMemory"(d, d.handle, &info, null, memory);
    if (result != VK_SUCCESS)
        NativePlatform.fetchAdd!(Order.acqRel)(d.allocations, cast(uint) -1);
    return result;
}

/// ditto
private void freeMemory(ref DeviceState d, VkDeviceMemory memory)
{
    native!"FreeMemory"(d, d.handle, memory, null); // unmaps it
    NativePlatform.fetchAdd!(Order.acqRel)(d.allocations, cast(uint) -1);
}

// ---------------------------------------------------------------------------
// GPU heaps

GpuHeap createGpuHeap(Device* device, ulong size, MemoryType type)
{
    const pinned = Pinned.enter();
    auto d = st(device);
    if (isLost!"admission"(*d))
        return GpuHeap(error: GpuError.deviceLost);
    if (size == 0)
    {
        d.diagnostics.report("createGpuHeap: a heap of no bytes");
        return GpuHeap(error: GpuError.invalidArgument);
    }
    // Past these the driver need not fail cleanly.
    if (size > d.caps.maxHeapSize)
    {
        d.diagnostics.report("createGpuHeap: the size exceeds maxHeapSize");
        return GpuHeap(error: GpuError.outOfMemory);
    }
    auto state = make!HeapState();
    auto part = make!NativeHeap();
    if (part !is null)
        part.part.release = &releaseHeap;
    auto error = state is null || part is null ? GpuError.outOfMemory : allocate(*d, *part, size, type, heapUsage);
    GpuHeap heap = { size: size };
    if (error == GpuError.none && type != MemoryType.gpuOnly)
        error = creationError(*d, native!"MapMemory"(*d, d.handle, part.memory, 0UL, cast(ulong) VK_WHOLE_SIZE, 0u,
            cast(void**) &heap.cpu), "vkMapMemory");
    if (error != GpuError.none)
    {
        if (part !is null)
            discard(*d, &part.part, pinned);
        unmake(state);
        return GpuHeap(error: error);
    }
    auto addressInfo = vkInfo(VkBufferDeviceAddressInfo(buffer: part.buffer));
    heap.address = native!"GetBufferDeviceAddress"(*d, d.handle, &addressInfo);
    state.device = d;
    state.native = part;
    heap.owner = cast(GpuHeapOwner*) state;
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return heap;
}

/// Gives `part` a buffer of `size` bytes for `usage`, and memory of its own.
GpuError allocate(ref DeviceState d, ref NativeHeap part, ulong size, MemoryType type, uint usage)
{
    auto info = heapInfo(d, size, usage);
    if (const error = creationError(d, native!"CreateBuffer"(d, d.handle, &info, null, &part.buffer), "vkCreateBuffer"))
        return error;
    VkMemoryRequirements needs;
    native!"GetBufferMemoryRequirements"(d, d.handle, part.buffer, &needs);
    const ranked = rankMemoryTypes(d.memory, type, needs.memoryTypeBits);
    auto flags = vkInfo(VkMemoryAllocateFlagsInfo(flags: VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT));
    VkResult result = VK_ERROR_OUT_OF_DEVICE_MEMORY;
    // A video-memory heap that is full, or smaller than what is asked, leaves
    // the host's for what the CPU writes.
    foreach (index; ranked.indices[0 .. ranked.count])
    {
        if (heapSizeOf(d, index) < needs.size)
            continue;
        auto allocation = vkInfo(VkMemoryAllocateInfo(pNext: &flags, allocationSize: needs.size,
            memoryTypeIndex: index));
        result = allocateMemory(d, allocation, &part.memory);
        if (result != VK_ERROR_OUT_OF_DEVICE_MEMORY)
            break;
    }
    if (const error = creationError(d, result, "vkAllocateMemory"))
        return error;
    return creationError(d, native!"BindBufferMemory"(d, d.handle, part.buffer, part.memory, 0UL), "vkBindBufferMemory");
}

/// Releases those.
void releaseHeap(ref DeviceState d, NativePart* part)
{
    auto heap = cast(NativeHeap*) part;
    if (heap.buffer !is null)
        native!"DestroyBuffer"(d, d.handle, heap.buffer, null);
    if (heap.memory !is null)
        freeMemory(d, heap.memory);
    unmake(heap);
}

/// No other call reads a heap's host state: `range` is arithmetic on the value
/// the program holds, and commands take addresses. So nothing waits here.
void destroyGpuHeap(ref const GpuHeap heap)
{
    const pinned = Pinned.enter();
    auto state = st(cast(GpuHeapOwner*) heap.owner);
    if (state is null)
        return;
    releaseNative(*state.device, &state.native.part, pinned);
    unmake(state);
}

// ---------------------------------------------------------------------------
// Texture heaps

TextureHeap createTextureHeap(Device* device, ulong size)
{
    auto d = st(device);
    if (isLost!"admission"(*d))
        return TextureHeap(error: GpuError.deviceLost);
    if (size == 0)
    {
        d.diagnostics.report("createTextureHeap: a heap of no bytes");
        return TextureHeap(error: GpuError.invalidArgument);
    }
    if (size > d.caps.maxHeapSize || size > heapSizeOf(*d, d.textureMemoryType))
    {
        d.diagnostics.report("createTextureHeap: the size exceeds maxHeapSize or the GPU's memory for textures");
        return TextureHeap(error: GpuError.outOfMemory);
    }
    auto state = make!TextureHeapState();
    auto part = make!NativeTextureHeap();
    auto error = GpuError.outOfMemory;
    if (state !is null && part !is null)
    {
        auto allocation = vkInfo(VkMemoryAllocateInfo(allocationSize: size, memoryTypeIndex: d.textureMemoryType));
        error = creationError(*d, allocateMemory(*d, allocation, &part.memory), "vkAllocateMemory");
    }
    if (error != GpuError.none)
    {
        unmake(part);
        unmake(state);
        return TextureHeap(error: error);
    }
    part.part.release = &releaseTextureHeap;
    state.device = d;
    state.native = part;
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return TextureHeap(size, cast(TextureHeapOwner*) state);
}

private void releaseTextureHeap(ref DeviceState d, NativePart* part)
{
    auto heap = cast(NativeTextureHeap*) part;
    freeMemory(d, heap.memory);
    unmake(heap);
}

void destroyTextureHeap(ref const TextureHeap heap)
{
    auto state = st(cast(TextureHeapOwner*) heap.owner);
    if (state is null)
        return;
    const pinned = Pinned.enter();
    state.uses.drain(); // on a lost device a `createTexture` may be inside (RHQ16)
    releaseNative(*state.device, &state.native.part, pinned);
    unmake(state);
}

// ---------------------------------------------------------------------------
// Textures

/// A description in Vulkan's terms. It points into itself.
private struct ImageInfo
{
    VkImageCreateInfo image;
    VkImageFormatListCreateInfo list;
    VkFormat[formatCount] viewFormats;

    @disable this(this);
}

/// Whether a format's `uses`, as the capability record has them, cover `usage`
/// (RHG9). A transfer is a copy or a blit.
bool offers(FormatUse uses, TextureUsage usage) @safe pure
{
    static immutable TextureUsage[6] asked = [
        TextureUsage.sampled, TextureUsage.storage, TextureUsage.colorAttachment, TextureUsage.depthStencilAttachment,
        TextureUsage.transferSource, TextureUsage.transferDestination,
    ];
    enum deep = cast(FormatUse)(FormatUse.depthTarget | FormatUse.stencilTarget);
    enum moved = cast(FormatUse)(FormatUse.copied | FormatUse.blitted);
    static immutable FormatUse[6] needed = [
        FormatUse.sampled, FormatUse.storage, FormatUse.colorTarget, deep, moved, moved,
    ];
    foreach (i, use; asked)
        if ((usage & use) && !(uses & needed[i]))
            return false;
    return true;
}

///
@("rhi.vulkan.memory.offers")
@safe pure nothrow @nogc unittest
{
    enum depth = cast(FormatUse)(FormatUse.sampled | FormatUse.depthTarget);
    assert(offers(depth, TextureUsage.sampled | TextureUsage.depthStencilAttachment));
    assert(!offers(depth, TextureUsage.depthStencilAttachment | TextureUsage.transferSource));
    assert(!offers(FormatUse.none, TextureUsage.sampled) && offers(FormatUse.blitted, TextureUsage.transferSource));
}

/// Translates `desc`; `false` for one no device takes.
private bool prepare(ref DeviceState d, ref const TextureDesc desc, ref ImageInfo info)
{
    enum uint known = (TextureUsage.max << 1) - 1;
    const cube = desc.type == TextureType.cube || desc.type == TextureType.cubeArray;
    const array = desc.type == TextureType.twoDArray || desc.type == TextureType.cubeArray;
    if (desc.format >= formatCount || desc.usage == 0 || (desc.usage & ~known) || desc.type > TextureType.max
        || desc.extent.x == 0 || desc.extent.y == 0 || desc.extent.z == 0 || desc.mipLevels == 0 || desc.slices == 0
        || (desc.type == TextureType.oneD && desc.extent.y != 1)
        || (desc.type != TextureType.threeD && desc.extent.z != 1)
        || (cube && (desc.extent.x != desc.extent.y || desc.slices % 6 != 0))
        || (!array && desc.slices != (cube ? 6 : 1)))
        return false;
    // Each level halves the largest side, and the last is one texel.
    uint side = desc.extent.x > desc.extent.y ? desc.extent.x : desc.extent.y;
    if (desc.extent.z > side)
        side = desc.extent.z;
    if (desc.mipLevels > bsr(side) + 1)
        return false;
    // The driver's answer for the image does not count this limit in.
    enum attached = TextureUsage.colorAttachment | TextureUsage.depthStencilAttachment;
    if ((desc.usage & attached) && (desc.extent.x > d.maxAttachment.x || desc.extent.y > d.maxAttachment.y))
        return false;
    const features = neededFeatures(desc.usage);
    if ((d.formatFeatures[desc.format] & features) != features || !offers(d.caps.formatTable[desc.format][desc.type],
            desc.usage))
        return false;

    info.image = vkInfo(VkImageCreateInfo(imageType: toVk(desc.type), format: toVk(desc.format),
        extent: VkExtent3D(desc.extent.x, desc.extent.y, desc.extent.z), mipLevels: desc.mipLevels,
        arrayLayers: desc.slices, samples: VK_SAMPLE_COUNT_1_BIT, tiling: VK_IMAGE_TILING_OPTIMAL,
        usage: toVk(desc.usage), sharingMode: d.sharing, queueFamilyIndexCount: d.familyCount,
        pQueueFamilyIndices: d.families.ptr, initialLayout: VK_IMAGE_LAYOUT_UNDEFINED));
    info.image.flags = shapeFlags(desc.type, info.image.usage);
    if (desc.mutableFormat)
    {
        uint count;
        foreach (i; 0 .. formatCount)
        {
            const view = cast(Format) i;
            const usable = view == desc.format || (viewable(desc.format, view) &&
                ((d.formatFeatures[i] & VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT)
                    || (d.formatFeatures[i] & storageFeatures) == storageFeatures));
            if (usable)
                info.viewFormats[count++] = toVk(view);
        }
        if (count > 1)
        {
            info.list = vkInfo(VkImageFormatListCreateInfo(viewFormatCount: count, pViewFormats: info.viewFormats.ptr));
            info.image.pNext = &info.list;
            info.image.flags |= VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT;
        }
    }
    return supported(d, info.image);
}

/// What an image of `type` must allow its views to be: a cube's faces, and a
/// volume's slices where a pass may draw into them.
VkImageCreateFlags shapeFlags(TextureType type, VkImageUsageFlags usage) @safe pure
{
    if (type == TextureType.cube || type == TextureType.cubeArray)
        return VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT;
    enum uint attached = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
    return type == TextureType.threeD && (usage & attached) ? VK_IMAGE_CREATE_2D_ARRAY_COMPATIBLE_BIT : 0;
}

/// Whether the device makes such an image, by its own limits for it.
bool supported(ref DeviceState d, ref const VkImageCreateInfo image)
{
    auto query = vkInfo(VkPhysicalDeviceImageFormatInfo2(pNext: cast(void*) image.pNext, format: image.format,
        type: image.imageType, tiling: image.tiling, usage: image.usage, flags: image.flags));
    auto answer = vkInfo!VkImageFormatProperties2();
    if (d.instanceCommands.getPhysicalDeviceImageFormatProperties2(d.physical, &query, &answer) != VK_SUCCESS)
        return false;
    const p = &answer.imageFormatProperties;
    return image.extent.width <= p.maxExtent.width && image.extent.height <= p.maxExtent.height
        && image.extent.depth <= p.maxExtent.depth && image.mipLevels <= p.maxMipLevels
        && image.arrayLayers <= p.maxArrayLayers;
}

private VkMemoryRequirements requirementsOf(ref DeviceState d, ref const VkImageCreateInfo image)
{
    auto query = vkInfo(VkDeviceImageMemoryRequirements(pCreateInfo: cast(VkImageCreateInfo*) &image));
    auto needs = vkInfo!VkMemoryRequirements2();
    native!"GetDeviceImageMemoryRequirements"(d, d.handle, &query, &needs);
    return needs.memoryRequirements;
}

/// The bytes and alignment of `desc`, or zero where it is refused (RHM7).
private SizeAlign placement(ref DeviceState d, ref const TextureDesc desc, ref ImageInfo info)
{
    if (!prepare(d, desc, info))
        return SizeAlign.init;
    const needs = requirementsOf(d, info.image);
    // What the heaps' memory type or their alignment does not cover is refused
    // rather than placed wrongly.
    if (!(needs.memoryTypeBits & (1u << d.textureMemoryType)) || d.caps.textureHeapAlignment % needs.alignment != 0)
        return SizeAlign.init;
    return SizeAlign(needs.size, needs.alignment);
}

SizeAlign getTextureSizeAlign(Device* device, ref const TextureDesc desc)
{
    auto d = st(device);
    if (isLost!"admission"(*d))
        return SizeAlign.init;
    ImageInfo info;
    return placement(*d, desc, info);
}

Texture* createTexture(Device* device, ref const TextureDesc desc, ref const TextureHeap heap, ulong offset)
{
    const pinned = Pinned.enter();
    auto d = st(device);
    auto owner = st(cast(TextureHeapOwner*) heap.owner);
    enum call = "createTexture";
    if (owner is null)
        return refused!Texture(*d, call, GpuError.invalidArgument, "an empty heap");
    // The heap is in use until the call returns (RHQ16).
    const inside = enter(*d, owner.uses);
    if (inside.lost)
        return lostNull!Texture(*d, call);
    if (owner.device !is d)
        return refused!Texture(*d, call, GpuError.invalidArgument, "a heap of another device");
    pass!"textureCreating"(*d);
    ImageInfo info;
    const needs = placement(*d, desc, info);
    if (needs.size == 0)
        return refused!Texture(*d, call, GpuError.unsupported,
            "the device has no such texture, or its heaps cannot hold it");
    if (offset % needs.alignment != 0 || offset > heap.size || needs.size > heap.size - offset)
        return refused!Texture(*d, call, GpuError.invalidArgument,
            "the offset is not aligned for the texture, or the heap ends before it does");
    auto state = make!TextureState();
    auto part = make!NativeTexture();
    if (part !is null)
        part.part.release = &releaseTexture;
    auto error = GpuError.outOfMemory;
    if (state is null || part is null)
        cast(void) hostFull!Texture(*d, call);
    else
        error = creationError(*d, native!"CreateImage"(*d, d.handle, &info.image, null, &part.image), "vkCreateImage");
    if (error == GpuError.none)
        error = creationError(*d, native!"BindImageMemory"(*d, d.handle, part.image, owner.native.memory, offset),
            "vkBindImageMemory");
    if (error != GpuError.none)
    {
        if (part !is null)
            discard(*d, &part.part, pinned);
        unmake(state);
        return null;
    }
    state.device = d;
    state.native = part;
    state.desc = desc;
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return cast(Texture*) state;
}

private void releaseTexture(ref DeviceState d, NativePart* part)
{
    auto texture = cast(NativeTexture*) part;
    if (texture.image !is null)
        native!"DestroyImage"(d, d.handle, texture.image, null);
    unmake(texture);
}

void destroyTexture(Texture* texture)
{
    auto state = st(texture);
    if (state is null)
        return;
    const pinned = Pinned.enter();
    state.uses.drain(); // a call that makes a view of it may be inside (RHQ16)
    releaseNative(*state.device, &state.native.part, pinned);
    unmake(state);
}

/**
Chooses the memory type of texture heaps and their alignment, by asking what
images of every format, type, size and use the device makes would need. `false`
when no type holds even one of them.
*/
bool probeTextures(ref DeviceState d)
{
    static immutable TextureUsage[5] usages = [
        TextureUsage.sampled | TextureUsage.transferDestination,
        TextureUsage.sampled | TextureUsage.storage | TextureUsage.transferSource | TextureUsage.transferDestination,
        TextureUsage.sampled | TextureUsage.colorAttachment | TextureUsage.transferSource
            | TextureUsage.transferDestination,
        TextureUsage.colorAttachment | TextureUsage.storage,
        TextureUsage.sampled | TextureUsage.depthStencilAttachment,
    ];
    static immutable TextureType[4] types
        = [TextureType.oneD, TextureType.twoD, TextureType.threeD, TextureType.cube];
    static immutable uint[4] sides = [1, 64, 1024, 8192];

    uint common = uint.max;
    ulong alignment = 1;
    bool any;
    foreach (i; 0 .. formatCount)
        foreach (usage; usages)
            foreach (type; types)
                foreach (side; sides)
                {
                    // A large volume says nothing a flat one does not, and may
                    // exceed what the driver can lay out.
                    const Uint32x3 extent = {
                        x: type == TextureType.threeD && side > 1024 ? 1024 : side,
                        y: type == TextureType.oneD ? 1 : type == TextureType.threeD && side > 1024 ? 1024 : side,
                        z: type == TextureType.threeD ? (side < 32 ? side : 32) : 1,
                    };
                    const TextureDesc desc = {
                        type: type, extent: extent, slices: type == TextureType.cube ? 6 : 1,
                        format: cast(Format) i, usage: usage,
                    };
                    ImageInfo info;
                    if (!prepare(d, desc, info))
                        continue;
                    const needs = requirementsOf(d, info.image);
                    any = true;
                    if (needs.alignment > alignment)
                        alignment = needs.alignment;
                    // An image that shares no type with the others is refused.
                    if (common & needs.memoryTypeBits)
                        common &= needs.memoryTypeBits;
                }
    if (!any)
        return false;
    const ranked = rankMemoryTypes(d.memory, MemoryType.gpuOnly, common);
    if (ranked.count == 0)
        return false;
    d.textureMemoryType = ranked.indices[0];
    d.caps.textureHeapAlignment = alignment;
    return true;
}

/// Memory types are ranked by score, then in the driver's order.
@("rhi.vulkan.memory.rankMemoryTypes")
@safe pure nothrow @nogc unittest
{
    VkPhysicalDeviceMemoryProperties memory;
    enum uint local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, cached = VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    static immutable uint[5] flags = [local, coherent, coherent | local, coherent | cached, coherent];
    memory.memoryTypeCount = flags.length;
    foreach (i, f; flags)
        memory.memoryTypes[i].propertyFlags = f;
    const readback = rankMemoryTypes(memory, MemoryType.readback, uint.max);
    assert(readback.indices[0 .. readback.count] == [3, 1, 4, 2]);
    const upload = rankMemoryTypes(memory, MemoryType.cpuVisible, 0b11010);
    assert(upload.indices[0 .. upload.count] == [1, 4, 3], "only the types the bits allow");
}
