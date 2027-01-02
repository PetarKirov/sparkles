/**
The values of the API: errors, memory, points, descriptions and the capability
record.

Handles are opaque: a backend defines what they point to. A failure is a
$(LREF GpuError), a null handle, an empty aggregate or `false`, and never an
exception (RHG1).
*/
module sparkles.rhi.types;

import core.time : Duration;

import std.typecons : Nullable;

import sparkles.rhi.format : Format, formatCount;
import sparkles.rhi.stages : QueueKind;

// Opaque handles, defined by the backend.
struct Device; /// A GPU opened for this program.
struct Timeline; /// A counter one queue signals, and anyone may wait for.
struct CommandPool; /// The storage of one thread's command buffers for one queue.
struct CommandBuffer; /// A sequence of commands, recorded from a pool.
struct Texture; /// An image placed in a texture heap.
struct RenderView; /// One slice of one mip level, as an attachment.
struct TextureDescriptorHeap; /// Slots that hold texture descriptors.
struct SamplerDescriptorHeap; /// Slots that hold sampler descriptors.
struct Pso; /// A pipeline state object.
struct DepthStencilState; /// Depth and stencil state, made before recording.
struct GpuHeapOwner; /// The allocation behind a $(LREF GpuHeap).
struct TextureHeapOwner; /// The allocation behind a $(LREF TextureHeap).

/// The outcome of an operation that can fail.
enum GpuError : ubyte
{
    none,
    timeout, /// A bounded wait ended before its point was reached.
    unsupported, /// No device, or not this one, can do it.
    invalidArgument, /// The arguments break a rule every build checks.
    outOfMemory, /// Memory, or a reservation the program sized, ran out.
    deviceLost, /// The device is lost. Sticky (RHQ6).
    /// A native call failed for a reason of its own: in `waitIdle` the drain is
    /// not established, and a creation made nothing.
    driverError,
}

/// A pair of 32-bit values, such as a size in texels.
struct Uint32x2
{
    uint x;
    uint y;
}

/// Three 32-bit values, such as an extent in texels.
struct Uint32x3
{
    uint x;
    uint y;
    uint z;
}

// ---------------------------------------------------------------------------
// Memory

/// Where a GPU heap lives and who reads it fast (RHM2).
enum MemoryType : ubyte
{
    cpuVisible, /// The CPU writes, the GPU reads. CPU reads are slow.
    gpuOnly, /// Only the GPU reads and writes it.
    readback, /// The GPU writes, the CPU reads.
}

/// A range of GPU virtual addresses, which must lie in one GPU heap (RHM4).
struct GpuRange
{
    ulong address;
    ulong size;
}

/**
A range of GPU memory the program divides as it likes. Copies name the same
allocation; pass exactly one to `destroyGpuHeap`, once (RHM3).
*/
struct GpuHeap
{
@safe pure nothrow @nogc:
    /// The CPU's pointer to the first byte; null for `MemoryType.gpuOnly`.
    ubyte* cpu;
    /// The GPU address of the first byte, a multiple of `DeviceCaps.rootAlignment`.
    ulong address;
    /// Bytes, as many as were asked for.
    ulong size;
    /// The backend's record of the allocation; null for an empty heap.
    GpuHeapOwner* owner;
    /// Why an empty heap is empty.
    GpuError error;

    /// Whether the heap was made.
    bool opCast(T : bool)() const => owner !is null;

    /// All of it.
    GpuRange range() const => GpuRange(address, size);

    /// The `length` bytes at `offset`, which must lie in the heap.
    GpuRange range(ulong offset, ulong length) const
    in (offset <= size && length <= size - offset, "the range must lie in its heap")
        => GpuRange(address + offset, length);
}

///
@("rhi.types.GpuHeap.range")
@safe pure nothrow @nogc unittest
{
    const heap = GpuHeap(address: 0x1000, size: 64);
    assert(heap.range == GpuRange(0x1000, 64));
    assert(heap.range(16, 48) == GpuRange(0x1010, 48));
    assert(!heap);
}

/**
Memory that textures are placed in, which the CPU cannot address (RHM6).
Copies name the same allocation, as with $(LREF GpuHeap).
*/
struct TextureHeap
{
@safe pure nothrow @nogc:
    ulong size;
    TextureHeapOwner* owner;
    GpuError error; /// Why an empty heap is empty.

    bool opCast(T : bool)() const => owner !is null;
}

/// What a texture occupies in a texture heap; zero where it is refused (RHM7).
struct SizeAlign
{
    ulong size;
    ulong alignment;
}

// ---------------------------------------------------------------------------
// Queues and timelines

/// A timeline and a value on it, which the GPU reaches by signalling it.
struct TimelinePoint
{
    Timeline* timeline;
    ulong value;
}

/// The largest value a timeline may be given (RHQ3).
enum ulong maxTimelineValue = (1UL << 63) - 1;

/// One submission (RHQ2).
struct SubmitDesc
{
    /// Run as one sequence, in this order. May be empty.
    CommandBuffer*[] commandBuffers;
    /// Waited for on the GPU before any command, in every stage.
    const(TimelinePoint)[] waits;
    /// Signalled once every command has completed. Required.
    TimelinePoint completion;
}

/// What a queue holds ready for a submission, so that `submit` allocates nothing.
struct QueueReservation
{
    uint commandBuffers = 64;
    uint waits = 64;
}

/// What a command pool reserves (RHC11).
struct CommandPoolDesc
{
    uint queue; /// The flat index of the only queue its buffers go to.
    uint commandBuffers = 16; /// Buffers between two resets.
    uint commands = 65_536; /// Commands between two resets, over all its buffers.
    uint timestamps = 0; /// Timestamp slots of each buffer (RHC8).
}

// ---------------------------------------------------------------------------
// The device

/// The binding model a device uses, which selects its shader binaries (RHP1).
enum DevicePath : ubyte
{
    vulkanHeap,
    vulkanEmulated,
    metal,
}

/**
Diagnostics: called on the thread whose call failed, inside the call. `message`
is valid only until the callback returns. It must not call the library, suspend
its fiber, or wait for another fiber of its thread (RHG2).
*/
alias DiagnosticCallback = void function(void* context, scope const(char)[] message) nothrow @nogc;

/// A callback and the pointer it is given.
struct Diagnostics
{
    DiagnosticCallback callback;
    void* context;
}

/// What the native API's own validation checks.
enum Validation : ubyte
{
    off,
    standard, /// The Khronos layer's default checks.
    synchronization, /// Those, and synchronization validation.
}

/// How to open a device.
struct DeviceDesc
{
    /// Queues of each kind to ask for. A kind the GPU lacks, or has fewer of,
    /// gives fewer: `DeviceCaps.queues` has what was made. Zero general
    /// queues count as one (RHQ1).
    uint generalQueues = 1;
    uint computeQueues = 0; /// ditto
    uint copyQueues = 0; /// ditto
    QueueReservation queueReservation; /// Each queue's, until `reserveQueue`.
    /// Only GPUs whose name contains this are considered. Empty considers all.
    const(char)[] adapter;
    /// Whether windows will be attached. `unsupported` until presenters exist.
    bool presentation;
    Validation validation;
    Diagnostics diagnostics;
}

/// A device, or why there is none.
struct DeviceInit
{
    Device* device;
    GpuError error;
}

/// What a device can do with a format, for one texture type (RHG9).
enum FormatUse : ushort
{
    none = 0,
    sampled = 1 << 0,
    filtered = 1 << 1, /// Sampled with a linear filter.
    colorTarget = 1 << 2,
    blended = 1 << 3,
    storage = 1 << 4, /// Read, or written, in a shader.
    storageReadWrite = 1 << 5, /// Both, on one texture in one command.
    depthTarget = 1 << 6,
    stencilTarget = 1 << 7,
    copied = 1 << 8,
    blitted = 1 << 9,
}

/// How far a timestamp may be from the work it follows (RHC9).
enum TimestampPrecision : ubyte
{
    absent, /// There are no timestamps.
    stage, /// No earlier than the selected stage.
    boundary, /// A marker in the command buffer, with no stage.
}

/// One queue of the capability record.
struct QueueCaps
{
    QueueKind kind;
    /// The copy granularity in texel blocks; zero copies whole mip levels (RHG10).
    Uint32x3 copyGranularity = Uint32x3(1, 1, 1);
    /// How many bits of a timestamp count; zero where there are none (RHC8).
    uint timestampValidBits;
}

/// Whether a device is lost, and what became of its work (RHQ15).
struct DeviceStatus
{
    bool lost;
    bool drained; /// The driver has reported that it runs no more work.
    bool quarantined; /// The drain was given up; never with `drained`.
}

/**
The capability record (RHG5). A value a backend cannot measure, or a limit it
does not have, is null.
*/
struct DeviceCaps
{
@safe pure nothrow @nogc:
    DevicePath path;
    /// The GPU's name, from the driver; see $(LREF name).
    char[256] nameBuffer = 0;
    /// The queues by flat index: general, then compute-only, then copy-only.
    QueueCaps[maxQueues] queueBuffer;
    uint queueCount; /// ditto

    ulong textureHeapAlignment; /// A multiple of every texture's alignment.
    uint rootAlignment; /// What a root address is a multiple of (RHP11).
    /// How far apart pending values may be (RHQ3). Past half of it a value may be
    /// refused for a wait that has completed, until the host has seen that.
    ulong maxTimelineStep;
    uint maxTexture2D; /// The largest two-dimensional texture's side.
    uint maxIndexValue; /// The largest 32-bit index.
    ulong maxHeapSize; /// The largest GPU heap.
    /// How many GPU heaps may live at once (RHM5). A driver's limit counts
    /// texture and descriptor heaps too, so each one alive leaves room for one fewer.
    Nullable!uint maxLiveHeaps;
    Nullable!uint descriptorCapacity; /// Slots all descriptor heaps share (RHB5).
    Nullable!float timestampPeriodNs; /// Nanoseconds of one timestamp tick.
    TimestampPrecision timestampOutsidePass; /// RHC9's classes.
    TimestampPrecision timestampInsidePass; /// ditto

    /// Whether the CPU caches `MemoryType.readback`. It is what the library
    /// prefers, not a promise for each heap: one made when cached memory is full
    /// may lie in memory the CPU reads slowly (RHM2).
    bool readbackCached;
    bool meshShading; /// Mesh and task stages exist.
    bool atomics32; /// RHP12's atomics.
    bool largeIndices; /// Shaders may step pointers by indices from 2^31 up.
    bool samplerAnisotropy; /// `SamplerDesc.anisotropic` has an effect.
    bool depthBiasClamp; /// `RasterizationState.depthBiasClamp` may be other than zero.
    bool shaderDrawParameters; /// Features no clause relies on, for shaders that use them.
    bool shaderInt16; /// ditto
    bool shaderInt64; /// ditto
    bool shaderFloat16; /// ditto
    bool storageBuffer16Bit; /// ditto

    FormatUse[textureTypeCount][formatCount] formatTable; /// See $(LREF formatUses).
    DeviceStatus status; /// As it was when the record was read.

    /// The most queues a device exposes.
    enum uint maxQueues = 16;

    /// The GPU's name.
    const(char)[] name() const return
    {
        size_t length;
        while (length < nameBuffer.length && nameBuffer[length] != 0)
            ++length;
        return nameBuffer[0 .. length];
    }

    /// The queues.
    const(QueueCaps)[] queues() const return => queueBuffer[0 .. queueCount];

    /// What a texture of `type` and `format` may be used for.
    FormatUse formatUses(Format format, TextureType type = TextureType.twoD) const
        => format < formatCount ? formatTable[format][type] : FormatUse.none;
}

// ---------------------------------------------------------------------------
// Textures and descriptors

/// The shape of a texture.
enum TextureType : ubyte
{
    oneD,
    twoD,
    threeD,
    cube,
    twoDArray,
    cubeArray,
}

/// How many texture types there are.
enum uint textureTypeCount = TextureType.max + 1;

/// What a texture will be used for.
enum TextureUsage : uint
{
    none = 0,
    sampled = 1 << 0,
    storage = 1 << 1,
    colorAttachment = 1 << 2,
    depthStencilAttachment = 1 << 3,
    transferSource = 1 << 4,
    transferDestination = 1 << 5,
}

/// A texture. It has one sample.
struct TextureDesc
{
    TextureType type = TextureType.twoD;
    Uint32x3 extent = Uint32x3(1, 1, 1);
    uint mipLevels = 1;
    uint slices = 1; /// Array slices; a cube's faces are six of them.
    Format format = Format.rgba8Unorm;
    bool mutableFormat; /// Allow views of compatible formats, perhaps at a cost.
    TextureUsage usage = TextureUsage.sampled;
}

/// Which slice of which level a view attaches.
struct RenderViewDesc
{
    uint mipLevel;
    uint slice;
}

/// How a slot's texture is read (RHD8).
enum TextureDescriptorKind : ubyte
{
    sampled,
    storage,
}

/// The aspect of a depth-stencil texture a descriptor reads.
enum TextureAspect : ubyte
{
    automatic, /// Colour, or depth before stencil.
    color,
    depth,
    stencil,
}

/// The part of a texture a slot names. Zero counts take what remains.
struct TextureDescriptorDesc
{
    TextureDescriptorKind kind;
    Format format = Format.undefined; /// Undefined takes the texture's.
    TextureAspect aspect;
    uint baseMip;
    uint mipCount; /// A storage slot holds one level.
    uint baseSlice;
    uint sliceCount;
}

/// How texels are weighed.
enum Filter : ubyte
{
    nearest,
    linear,
}

/// What a coordinate past the edge reads.
enum AddressMode : ubyte
{
    repeat,
    mirroredRepeat,
    clampToEdge,
}

/// A comparison of a new value with a stored one.
enum CompareOp : ubyte
{
    never,
    less,
    equal,
    lessEqual,
    greater,
    notEqual,
    greaterEqual,
    always,
}

/// A sampler.
struct SamplerDesc
{
    Filter minFilter = Filter.linear;
    Filter magFilter = Filter.linear;
    Filter mipFilter = Filter.linear;
    AddressMode addressU;
    AddressMode addressV;
    AddressMode addressW;
    bool anisotropic;
    bool compareEnabled;
    CompareOp compare = CompareOp.lessEqual;
}

/// A region of a texture: a level, a run of slices, an offset and a non-zero
/// extent in texels (RHG10).
struct TextureRegion
{
    uint mipLevel;
    uint baseSlice;
    uint sliceCount = 1;
    Uint32x3 offset;
    Uint32x3 extent;
}

/// How a region's rows of blocks lie in memory (RHC7). Zero packs tightly.
struct MemoryLayout
{
    ulong rowPitch; /// Bytes from one row of blocks to the next.
    ulong slicePitch; /// Bytes from one slice to the next.
}

// ---------------------------------------------------------------------------
// Pipelines

/// A shader's binary for the device's path, and its entry point.
struct ShaderStage
{
    const(ubyte)[] code; /// Empty leaves an optional stage out.
    const(char)[] entryPoint = "main";
    /// What a compute, a task or a mesh shader was compiled with (RHP4). Three zeros
    /// leave it unstated, and the binary's is taken, which every Vulkan path reads
    /// and Metal cannot: a program for both states it. One that is not the binary's
    /// is refused, one with a zero among others too, and so is a binary whose size
    /// is a specialization constant, stated or not. A vertex or fragment stage has
    /// none, and it is ignored there.
    Uint32x3 workgroupSize;
}

/// Which primitives a draw's vertices make (RHP5).
enum Topology : ubyte
{
    triangleList,
    triangleStrip,
}

/// The winding culling removes. The front is always counter-clockwise (RHG13).
enum CullMode : ubyte
{
    none,
    clockwise,
    counterClockwise,
}

/// What a blend multiplies by.
enum BlendFactor : ubyte
{
    zero,
    one,
    sourceColor,
    oneMinusSourceColor,
    destinationColor,
    oneMinusDestinationColor,
    sourceAlpha,
    oneMinusSourceAlpha,
    destinationAlpha,
    oneMinusDestinationAlpha,
    sourceAlphaSaturate,
    constantColor, /// Set by `setBlendConstants` (RHP6).
    oneMinusConstantColor, /// ditto
    constantAlpha, /// ditto
    oneMinusConstantAlpha, /// ditto
}

/// How a blend joins its two products.
enum BlendOp : ubyte
{
    add,
    subtract,
    reverseSubtract,
    minimum,
    maximum,
}

/// Blending of the colour or of the alpha.
struct BlendComponent
{
    BlendFactor source = BlendFactor.one;
    BlendFactor destination = BlendFactor.zero;
    BlendOp operation;
}

/// Blending of one target.
struct BlendState
{
    bool enabled;
    BlendComponent color;
    BlendComponent alpha;
}

/// One colour target of a raster PSO.
struct ColorTargetDesc
{
    Format format = Format.undefined;
    BlendState blend;
    ubyte writeMask = 0xf;
}

/// Culling and depth bias.
struct RasterizationState
{
    CullMode cull;
    float depthBiasConstant = 0;
    float depthBiasClamp = 0;
    float depthBiasSlope = 0;
}

/// A raster PSO: a vertex stage, or a mesh stage with an optional task stage.
struct RasterPsoDesc
{
    ShaderStage vertex;
    ShaderStage task;
    ShaderStage mesh;
    ShaderStage fragment;
    Topology topology;
    const(ColorTargetDesc)[] colorTargets; /// At most eight.
    Format depthStencilFormat = Format.undefined;
    RasterizationState rasterization;
    bool readsRoot = true; /// Whether its shaders read a root (RHP11).
}

/// A compute PSO.
struct ComputePsoDesc
{
    ShaderStage compute;
    bool readsRoot = true; /// ditto
}

/// What a stencil test does to the stored value.
enum StencilOp : ubyte
{
    keep,
    zero,
    replace,
    incrementClamp,
    decrementClamp,
    invert,
    incrementWrap,
    decrementWrap,
}

/// The stencil test of one side.
struct StencilFace
{
    CompareOp compare = CompareOp.always;
    StencilOp fail;
    StencilOp pass;
    StencilOp depthFail;
    ubyte reference;
}

/// Depth and stencil state (RHP7).
struct DepthStencilDesc
{
    bool depthTest;
    bool depthWrite;
    CompareOp depthCompare = CompareOp.lessEqual;
    bool stencilTest;
    ubyte stencilReadMask = 0xff;
    ubyte stencilWriteMask = 0xff;
    StencilFace front;
    StencilFace back;
}

// ---------------------------------------------------------------------------
// Render passes and draws

/// What an attachment holds when its pass begins.
enum LoadOp : ubyte
{
    load,
    clear,
    discard,
}

/// What becomes of an attachment when its pass ends.
enum StoreOp : ubyte
{
    store,
    discard,
}

/// A colour attachment.
struct ColorAttachment
{
    RenderView* view;
    LoadOp load;
    StoreOp store;
    float[4] clear = [0, 0, 0, 1];
}

/// The depth and stencil attachment, one view for both.
struct DepthStencilAttachment
{
    RenderView* view;
    LoadOp depthLoad;
    StoreOp depthStore;
    float depthClear = 1; /// Saturated to between 0 and 1; NaN gives 0 (RHG12).
    LoadOp stencilLoad;
    StoreOp stencilStore;
    ubyte stencilClear;
}

/// A render pass, or one segment of a suspended one (RHC5).
struct RenderPassDesc
{
    /// At most eight, no two of one subresource, which every depth of a volume's
    /// level is; at least one attachment in all.
    const(ColorAttachment)[] colors;
    DepthStencilAttachment depthStencil;
    Uint32x2 offset; /// The render area.
    Uint32x2 extent; /// ditto; zero takes the rest, up to the smallest attachment's end.
    bool resumes; /// Continues the pass the previous segment suspended.
    bool suspends; /// Leaves the pass to the next segment.
}

/// Where clip space lands, in texels, y down.
struct Viewport
{
    float x = 0;
    float y = 0;
    float width = 1;
    float height = 1;
    float minDepth = 0;
    float maxDepth = 1;
}

/// The texels a draw may cover.
struct Scissor
{
    uint x;
    uint y;
    uint width;
    uint height;
}

/// The width of an index.
enum IndexType : ubyte
{
    uint16,
    uint32,
}

/// One direct draw.
struct DrawDesc
{
    uint vertexCount;
    uint instanceCount = 1;
    uint firstVertex;
    uint firstInstance;
}

/// One direct indexed draw.
struct DrawIndexedDesc
{
    uint indexCount;
    uint instanceCount = 1;
    uint firstIndex;
    int vertexOffset;
    uint firstInstance;
}

/// An indirect draw's arguments, in Vulkan's layout on every path (RHC6).
struct DrawIndirectArguments
{
    uint vertexCount;
    uint instanceCount;
    uint firstVertex;
    uint firstInstance;
}

/// ditto
struct DrawIndexedIndirectArguments
{
    uint indexCount;
    uint instanceCount;
    uint firstIndex;
    int vertexOffset;
    uint firstInstance;
}

/// ditto
struct DispatchIndirectArguments
{
    uint x;
    uint y;
    uint z;
}

static assert(DrawIndirectArguments.sizeof == 16 && DrawIndexedIndirectArguments.sizeof == 20
    && DispatchIndirectArguments.sizeof == 12);

/// The records of an indirect draw: `count` of them, `stride` bytes apart.
struct IndirectRange
{
    GpuRange arguments;
    uint count = 1;
    uint stride; /// Zero is the record's size.
}

package(sparkles.rhi)
{
    /**
    The unsigned nanoseconds a native wait takes for what is left of a timeout:
    zero polls, and `Duration.max` is the native "without limit".
    */
    ulong nativeTimeout(Duration left) @safe pure nothrow @nogc
    {
        if (left <= Duration.zero)
            return 0;
        // A `Duration` counts hectonanoseconds in 63 bits; past a 100th of
        // `ulong.max` the product would wrap.
        const ulong hnsecs = left.total!"hnsecs";
        return hnsecs >= ulong.max / 100 ? ulong.max : hnsecs * 100;
    }
}

///
@("rhi.types.nativeTimeout")
@safe pure nothrow @nogc unittest
{
    import core.time : hnsecs, msecs;

    assert(nativeTimeout(Duration.min) == 0 && nativeTimeout(Duration.zero) == 0);
    assert(nativeTimeout(1.hnsecs) == 100 && nativeTimeout(1.msecs) == 1_000_000);
    assert(nativeTimeout(Duration.max) == ulong.max);
    assert(nativeTimeout(Duration.max - 1.hnsecs) == ulong.max);
}
