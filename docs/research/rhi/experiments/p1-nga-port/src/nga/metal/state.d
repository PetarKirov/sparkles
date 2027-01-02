/**
The Metal backend's object definitions, diagnostics and helpers.

Ported from the first ~510 lines of `src/NoGraphicsAPIMetal.mm` (sebbbi/NoGraphicsAPI
at `ffd9f2ab`) and from `src/BufferAddressMap.hpp`. As in the Vulkan backend,
the public handles of $(MREF nga, api) are opaque; each has a definition here
(`DeviceState` for `Device`, …), and `st` converts between the two.
*/
module nga.metal.state;

version (OSX):

import core.stdc.stdio : fprintf, snprintf, stderr;
import core.stdc.stdlib : abort, calloc, free;

import nga.api;
import nga.metal.bindings;

nothrow @nogc:

// ---------------------------------------------------------------------------
// Allocation: the C++ `new`/`delete` of handle objects, without the GC.

/// `new T{init}`.
T* make(T)(auto ref T init = T.init) @system
{
    auto p = cast(T*) calloc(1, T.sizeof);
    if (p is null)
        abort();
    *p = init;
    return p;
}

/// `new T[count]{}`.
T* makeArray(T)(size_t count) @system
{
    auto p = cast(T*) calloc(count ? count : 1, T.sizeof);
    if (p is null)
        abort();
    return p;
}

/// `delete p` / `delete[] p`.
void unmake(T)(T* p) @system
{
    free(p);
}

// ---------------------------------------------------------------------------
// Diagnostics (L22, L139–L148)

/// `thread_local ErrorCallback error_callback`.
ErrorCallback errorCallback = null;

/// `report_error`: always to stderr, as the original does, and to the callback.
void reportError(const(char)* operation, NSError error) @system
{
    const(char)* reason = error ? error.localizedDescription.UTF8String : "creation failed";
    fprintf(stderr, "NoGraphicsAPI Metal: %s: %s\n", operation, reason);
    if (errorCallback)
    {
        char[1024] message = void;
        snprintf(message.ptr, message.length, "Metal %s: %s", operation, reason);
        errorCallback(message.ptr, false);
    }
}

// ---------------------------------------------------------------------------
// Helpers (L24–L150)

/// `render_stages`: every stage of a render encoder that reads the argument table.
enum ulong renderStages = MTLRenderStageVertex | MTLRenderStageFragment | MTLRenderStageObject | MTLRenderStageMesh;

ulong alignUp(ulong value, ulong alignment) pure @safe => (value + alignment - 1) / alignment * alignment;
bool hasUsage(TextureUsage usage, TextureUsage bit) pure @safe => (usage & bit) != 0;

/**
`barrier_stages`: a `Stage` mask as Metal 4 stages. Preserves Vulkan's
logical execution scopes without joining its alternative graphics/compute
branches; `source` selects the before (producer) or after (consumer) side.
*/
ulong barrierStages(Stage stages, bool source) pure @safe
{
    const ulong mask = stages;
    if (mask & Stage.allCommands) return MTLStageAll;
    enum ulong raster = MTLStageFragment | MTLStageTile;
    enum ulong geometry = MTLStageVertex | MTLStageObject | MTLStageMesh;
    ulong result = 0;
    if (mask & Stage.indirect) result |= geometry | MTLStageDispatch | (source ? 0 : raster);
    if (mask & (Stage.indexInput | Stage.vertex)) result |= MTLStageVertex | (source ? 0 : raster);
    if (mask & Stage.task) result |= MTLStageObject | (source ? 0 : MTLStageMesh | raster);
    if (mask & Stage.mesh) result |= MTLStageMesh | (source ? MTLStageObject : raster);
    if (mask & (Stage.depthStencilTests | Stage.fragment | Stage.colorOutput)) result |= raster | (source ? geometry : 0);
    if (mask & Stage.compute) result |= MTLStageDispatch;
    if (mask & Stage.transfer) result |= MTLStageBlit;
    return result;
}

/// `pixel_format`: a table indexed by `Format`, checked complete at compile time.
immutable MTLPixelFormat[Format.max + 1] pixelFormats = [
    Format.r8Srgb: MTLPixelFormat.r8UnormSrgb,
    Format.rg8Srgb: MTLPixelFormat.rg8UnormSrgb,
    Format.rgba8Srgb: MTLPixelFormat.rgba8UnormSrgb,
    Format.bgra8Srgb: MTLPixelFormat.bgra8UnormSrgb,
    Format.rgba4Unorm: MTLPixelFormat.abgr4Unorm,
    Format.r5g5b5a1Unorm: MTLPixelFormat.a1bgr5Unorm,
    Format.r5g6b5Unorm: MTLPixelFormat.b5g6r5Unorm,
    Format.r8Unorm: MTLPixelFormat.r8Unorm,
    Format.rg8Unorm: MTLPixelFormat.rg8Unorm,
    Format.rgba8Unorm: MTLPixelFormat.rgba8Unorm,
    Format.bgra8Unorm: MTLPixelFormat.bgra8Unorm,
    Format.r16Unorm: MTLPixelFormat.r16Unorm,
    Format.rg16Unorm: MTLPixelFormat.rg16Unorm,
    Format.rgba16Unorm: MTLPixelFormat.rgba16Unorm,
    Format.r8Uint: MTLPixelFormat.r8Uint,
    Format.rg8Uint: MTLPixelFormat.rg8Uint,
    Format.rgba8Uint: MTLPixelFormat.rgba8Uint,
    Format.bgra8Uint: MTLPixelFormat.invalid,
    Format.r16Uint: MTLPixelFormat.r16Uint,
    Format.rg16Uint: MTLPixelFormat.rg16Uint,
    Format.rgba16Uint: MTLPixelFormat.rgba16Uint,
    Format.r32Uint: MTLPixelFormat.r32Uint,
    Format.rg32Uint: MTLPixelFormat.rg32Uint,
    Format.rgba32Uint: MTLPixelFormat.rgba32Uint,
    Format.r16Float: MTLPixelFormat.r16Float,
    Format.rg16Float: MTLPixelFormat.rg16Float,
    Format.rgba16Float: MTLPixelFormat.rgba16Float,
    Format.r32Float: MTLPixelFormat.r32Float,
    Format.rg32Float: MTLPixelFormat.rg32Float,
    Format.rgba32Float: MTLPixelFormat.rgba32Float,
    Format.rgb10a2Unorm: MTLPixelFormat.rgb10a2Unorm,
    Format.rg11b10Float: MTLPixelFormat.rg11b10Float,
    Format.d16Unorm: MTLPixelFormat.depth16Unorm,
    Format.d24UnormS8Uint: MTLPixelFormat.invalid,
    Format.d32Float: MTLPixelFormat.depth32Float,
    Format.s8Uint: MTLPixelFormat.stencil8,
    Format.d32FloatS8Uint: MTLPixelFormat.depth32FloatStencil8,
    Format.eacRg: MTLPixelFormat.eacRg11Unorm,
    Format.astc4x4Srgb: MTLPixelFormat.astc4x4Srgb,
    Format.astc4x4Unorm: MTLPixelFormat.astc4x4Ldr,
    Format.bc3Srgb: MTLPixelFormat.bc3RgbaSrgb,
    Format.bc3Unorm: MTLPixelFormat.bc3Rgba,
    Format.bc5Rg: MTLPixelFormat.bc5RgUnorm,
    Format.bc6hUfloat: MTLPixelFormat.bc6hRgbUfloat,
    Format.bc6hSfloat: MTLPixelFormat.bc6hRgbFloat,
    Format.bc7Srgb: MTLPixelFormat.bc7RgbaUnormSrgb,
    Format.bc7Unorm: MTLPixelFormat.bc7RgbaUnorm,
    Format.undefined: MTLPixelFormat.invalid,
];

// Every concrete format but the two Metal lacks has a Metal format.
static foreach (f; __traits(allMembers, Format))
    static assert(pixelFormats[__traits(getMember, Format, f)] != MTLPixelFormat.invalid
        || __traits(getMember, Format, f) == Format.bgra8Uint
        || __traits(getMember, Format, f) == Format.d24UnormS8Uint
        || __traits(getMember, Format, f) == Format.undefined, "no Metal format for Format." ~ f);

MTLPixelFormat pixelFormat(Format format) pure @safe => pixelFormats[format];

/// `texture_type`.
ulong textureType(TextureType type) pure @safe
{
    final switch (type)
    {
    case TextureType.oneD: return MTLTextureType1D;
    case TextureType.twoD: return MTLTextureType2D;
    case TextureType.threeD: return MTLTextureType3D;
    case TextureType.cube: return MTLTextureTypeCube;
    case TextureType.twoDArray: return MTLTextureType2DArray;
    case TextureType.cubeArray: return MTLTextureTypeCubeArray;
    }
}

/// `texture_descriptor`: a +1 descriptor; release it.
MTLTextureDescriptor textureDescriptor(ref const TextureDesc desc) @system
{
    MTLTextureDescriptor result = create!MTLTextureDescriptor();
    result.setTextureType(textureType(desc.type));
    result.setPixelFormat(pixelFormat(desc.format));
    result.setWidth(desc.extent.x);
    result.setHeight(desc.extent.y);
    result.setDepth(desc.extent.z);
    result.setMipmapLevelCount(desc.mipLevels);
    result.setArrayLength(desc.type == TextureType.cubeArray ? desc.layerCount / 6
        : desc.type == TextureType.twoDArray ? desc.layerCount : 1);
    result.setStorageMode(MTLStorageModePrivate);
    result.setHazardTrackingMode(MTLHazardTrackingModeUntracked);
    ulong usage = MTLTextureUsageUnknown;
    if (hasUsage(desc.usage, TextureUsage.sampled)) usage |= MTLTextureUsageShaderRead;
    if (hasUsage(desc.usage, TextureUsage.storage)) usage |= MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    if (hasUsage(desc.usage, TextureUsage.colorAttachment) || hasUsage(desc.usage, TextureUsage.depthStencilAttachment))
        usage |= MTLTextureUsageRenderTarget;
    if (desc.mutableFormat || getTextureFormatInfo(desc.format).stencil) usage |= MTLTextureUsagePixelFormatView;
    result.setUsage(usage);
    return result;
}

MTLSize metalSize(Uint32x3 size) pure @safe => MTLSize(size.x, size.y, size.z);

// ---------------------------------------------------------------------------
// The GPU-address → MTLBuffer map (src/BufferAddressMap.hpp)

/// `detail::BufferRecord`.
struct BufferRecord
{
    ulong base;
    ulong size;
    ulong buffer; /// The `id<MTLBuffer>`.
}

/**
`detail::BufferAddressMap`: a sorted table of up to 64 GPU heaps under a
sequence lock. Updates are serialized; lookups (copy recording on any thread)
retry while a writer is active. Copies need it because Metal 4's copy
commands still take an `MTLBuffer` and an offset, not an address.
*/
struct BufferAddressMap
{
    nothrow @nogc:
    BufferRecord[64] records;
    ulong[64] indices;
    shared ulong sequence;
    ulong count;
    ulong occupied;

    private ulong beginUpdate() @system
    {
        import core.atomic : atomicFence, atomicLoad, cas, MemoryOrder;
        ulong previous = atomicLoad!(MemoryOrder.raw)(sequence);
        for (;;)
        {
            if (!(previous & 1) && cas(&sequence, previous, previous + 1))
            {
                // Readers observing changed metadata must also observe this writer's odd sequence.
                atomicFence!(MemoryOrder.rel)();
                return previous;
            }
            previous = atomicLoad!(MemoryOrder.raw)(sequence);
        }
    }

    BufferRecord* insert(ulong base, ulong size, ulong buffer) @system
    {
        import core.atomic : atomicStore, MemoryOrder;
        import core.bitop : bsf;
        const previous = beginUpdate();
        assert(occupied != ~0UL, "at most 64 live GPU heaps per device");
        const uint slot = bsf(~occupied);
        occupied |= 1UL << slot;
        records[slot] = BufferRecord(base, size, buffer);
        ulong index = count;
        count = index + 1;
        while (index && records[indices[index - 1]].base > base)
        {
            indices[index] = indices[index - 1];
            --index;
        }
        indices[index] = slot;
        atomicStore!(MemoryOrder.rel)(sequence, previous + 2);
        return &records[slot];
    }

    void remove(BufferRecord* record) @system
    {
        import core.atomic : atomicStore, MemoryOrder;
        const previous = beginUpdate();
        const size = count;
        ulong index = 0;
        while (index < size && &records[indices[index]] != record) ++index;
        assert(index < size);
        for (; index + 1 < size; ++index) indices[index] = indices[index + 1];
        count = size - 1;
        occupied &= ~(1UL << (record - records.ptr));
        atomicStore!(MemoryOrder.rel)(sequence, previous + 2);
    }

    /// The buffer holding `range`, and the offset of `range.gpu` in it.
    ulong resolve(GpuRange range, out ulong offset) const @system
    {
        import core.atomic : atomicFence, atomicLoad, MemoryOrder;
        const ulong address = cast(ulong) range.gpu;
        for (;;)
        {
            const previous = atomicLoad!(MemoryOrder.acq)(sequence);
            if (previous & 1) continue;
            uint first = 0;
            uint last = cast(uint) count;
            while (first < last)
            {
                const middle = first + (last - first) / 2;
                if (records[indices[middle]].base <= address) first = middle + 1;
                else last = middle;
            }
            ulong base, size, buffer;
            if (first)
            {
                const record = &records[indices[first - 1]];
                base = record.base;
                size = record.size;
                buffer = record.buffer;
            }
            atomicFence!(MemoryOrder.acq)();
            if (atomicLoad!(MemoryOrder.raw)(sequence) != previous) continue;
            assert(first && address >= base && address - base <= size && range.size <= size - (address - base),
                "a command range must lie in one live GPU heap");
            offset = address - base;
            return buffer;
        }
    }
}

// ---------------------------------------------------------------------------
// Object definitions (L158–L320)

struct GpuHeapOwnerState
{
    DeviceState* device;
    MTLHeap heap;
    MTLBuffer buffer;
    BufferRecord* record;
}

struct TextureHeapOwnerState
{
    DeviceState* device;
    MTLHeap heap;
}

struct TextureState
{
    DeviceState* device;
    MTLTexture texture;
    TextureDesc desc;
}

struct RenderViewState
{
    MTLTexture texture;
    uint mip;
    uint slice;
}

struct TextureDescriptorHeapState
{
    DeviceState* device;
    MTLTextureViewPool pool;
    MTLBuffer base;
    uint capacity;
}

struct SamplerDescriptorHeapState
{
    DeviceState* device;
    MTLBuffer buffer;
    MTLSamplerState* samplers;
    uint capacity;
}

struct TimelineSemaphoreState
{
    DeviceState* device;
    MTLSharedEvent event;
}

struct PSOState
{
    DeviceState* device;
    MTLRenderPipelineState render;
    MTLComputePipelineState compute;
    RasterizationState rasterization;
    MTLSize threads = MTLSize(1, 1, 1);
}

struct CounterPage
{
    MTL4CounterHeap heap;
    CounterPage* next;
    ulong[64] occupied; /// Accessed atomically.
}

struct TimestampSlot
{
    MTL4CounterHeap heap;
    CounterPage* page;
    ulong* destination;
    uint index;
}

struct NativeCommandBuffer
{
    MTL4CommandBuffer buffer;
    MTL4CommandAllocator allocator;
    NativeCommandBuffer* next;
}

struct CommandBufferState
{
    DeviceState* device;
    CommandPoolState* pool;
    CommandBufferState* next;
    MTL4CommandBuffer commands;
    NativeCommandBuffer* nativeBuffers;
    NativeCommandBuffer* native;
    uint nativeCount;
    MTL4ArgumentTable arguments;
    MTL4ComputeCommandEncoder compute;
    MTL4RenderCommandEncoder render;
    MTL4RenderPassDescriptor pass;
    TimestampSlot* timestamps;
    uint timestampCount;
    MTLSharedEvent retirement;
    ulong retirementValue;
    bool recording;
    bool ended;
    bool renderContinuation;
    const(PSOState)* pso;
}

struct DepthStateEntry
{
    DepthStencilState desc;
    MTLDepthStencilState state;
}

struct DepthStateChunk
{
    DepthStateEntry[64] entries;
    uint count;
    DepthStateChunk* next;
}

enum QueueKind : ubyte { general, compute, copy }

struct Queue
{
    MTL4CommandQueue queue;
    dispatch_queue_t feedback;
    MTLSharedEvent completion;
    ulong submittedValue;
    void** submission; /// `id<MTL4CommandBuffer>*`, grown with realloc.
    size_t submissionCapacity;
    QueueKind kind;
    // P9: loss as a value, and the drain's proof. Every commit registers the
    // queue's one feedback handler; a commit has ended once its feedback ran.
    MTL4CommitOptions options;
    FeedbackBlock feedbackBlock;
    DeviceState* device;
    shared ulong commits; /// commits handed to the queue
    shared ulong feedbacks; /// commits whose feedback ran
}

struct CommandPoolState
{
    DeviceState* device;
    QueueKind kind;
    CommandBufferState* first;
    CommandBufferState* last;
    CommandBufferState* nextBuffer;
    DepthStateChunk* depthStates;
}

struct DeviceState
{
    MTLDevice metal;
    Queue* queues;
    MTL4Compiler compiler;
    MTLResidencySet residency;
    DeviceCaps caps;
    char[256] name;
    os_unfair_lock residencyLock;
    BufferAddressMap bufferMap;
    CounterPage* counterPages; /// Accessed atomically.
    uint counterPageCount; /// ditto
    uint timestampQueryCount;
    bool shaderValidation;
    // P9: device loss, as P6 added it to the Vulkan backend.
    shared bool lost; /// Sticky.
    shared bool drained; /// `waitIdle` proved a lost device idle (RHB17).
    ulong generation;
    ulong submits;
    ulong injectLossAtSubmit;
    bool injectLossAfterSubmit;
}

/**
P9: an Objective-C block that calls `invoke(&block, feedback)` and captures one
pointer, laid out by hand as the block ABI gives it. `BLOCK_IS_GLOBAL`, so that
copying and releasing it are no-ops: its storage is the `Queue`'s, which
outlives the queue's last feedback (`waitIdle` waits for it).
*/
extern (C) struct FeedbackBlock
{
    void* isa;
    int flags;
    int reserved;
    extern (C) void function(FeedbackBlock*, MTL4CommitFeedback) nothrow @nogc invoke;
    const(BlockDescriptor)* descriptor;
    Queue* queue;
}

/// ditto
extern (C) struct BlockDescriptor
{
    ulong reserved;
    ulong size;
}

// ---------------------------------------------------------------------------
// Handle ↔ state. One cast per handle type; the C++ types are the same struct.

pragma(inline, true)
{
    inout(DeviceState)* st(inout(Device)* h) @system pure => cast(inout(DeviceState)*) h;
    inout(CommandPoolState)* st(inout(CommandPool)* h) @system pure => cast(inout(CommandPoolState)*) h;
    inout(CommandBufferState)* st(inout(CommandBuffer)* h) @system pure => cast(inout(CommandBufferState)*) h;
    inout(TextureState)* st(inout(Texture)* h) @system pure => cast(inout(TextureState)*) h;
    inout(RenderViewState)* st(inout(RenderView)* h) @system pure => cast(inout(RenderViewState)*) h;
    inout(PSOState)* st(inout(PSO)* h) @system pure => cast(inout(PSOState)*) h;
    inout(TimelineSemaphoreState)* st(inout(TimelineSemaphore)* h) @system pure => cast(inout(TimelineSemaphoreState)*) h;
    inout(GpuHeapOwnerState)* st(inout(GpuHeapOwner)* h) @system pure => cast(inout(GpuHeapOwnerState)*) h;
    inout(TextureHeapOwnerState)* st(inout(TextureHeapOwner)* h) @system pure => cast(inout(TextureHeapOwnerState)*) h;
    inout(TextureDescriptorHeapState)* st(inout(TextureDescriptorHeap)* h) @system pure => cast(inout(TextureDescriptorHeapState)*) h;
    inout(SamplerDescriptorHeapState)* st(inout(SamplerDescriptorHeap)* h) @system pure => cast(inout(SamplerDescriptorHeapState)*) h;
}
