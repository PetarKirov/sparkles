/**
The public API of NoGraphicsAPI, transliterated to D.

A faithful port of `include/NoGraphicsAPI/NoGraphicsAPI.hpp` (sebbbi/NoGraphicsAPI
at `ffd9f2ab`) for P1's subset: the same types, defaults, enum values and
contracts, with D spellings (`create_device` → `createDevice`,
`Format::rgba8_unorm` → `Format.rgba8Unorm`). `Span<T>` becomes a D slice and
`ByteSpan` a `const(ubyte)[]`: both are a pointer and a length, as the C++
types are. Nothing else is "improved": roots stay `const void*`, failures are
a `GpuError`, `null` or an empty aggregate, and details go to the error callback.

Left out (see the README): swapchains, acquire and presentation; mesh PSOs and
`draw_meshlets*`. The port requires `VK_KHR_device_address_commands`; the
original's `BufferAddressMap` fallback exists only as P3's test-only
validation twin (`NGA_CLASSIC_COMMANDS=1`, see the backend).

The functions are implemented in $(MREF nga, vulkan, backend); this module
holds the types and the contracts the header states once for all of them:

$(UL
$(LI Rendering and raster PSOs accept at most eight color attachments. A
    render pass needs at least one attachment to infer its area.)
$(LI All resource destruction is immediate. Destroy resources only when no
    recorded or executing GPU frame uses them. Wait for all submitted frames to
    drain before destroying the device.)
$(LI Distinct resource creation/destruction, immutable queries, and timeline
    waits may run concurrently on one device. Resource lifetime changes must be
    synchronized with every CPU/GPU use of that resource.)
$(LI Concurrent descriptor updates require disjoint destinations, and copy
    source slots must not be modified by another update.)
$(LI Each (device, queue index) and command pool (including recording its
    buffers) is externally synchronized; different queues/pools may run
    concurrently. Device idle/destruction requires exclusive access. Destroy
    command pools before their device. There are no internal queue or pool
    locks.)
$(LI Initialization and resource creation failures return a `GpuError`, `null`,
    or an empty aggregate; details go to the optional error callback.))
*/
module nga.api;

/**
Synchronous diagnostics on the calling thread; `message` is valid only during
the callback. Do not call graphics APIs recursively.
*/
alias ErrorCallback = void function(const(char)* message, bool fatal) nothrow @nogc;

@safe pure nothrow @nogc:

/// `uint32x2`.
struct Uint32x2
{
    uint x = 0;
    uint y = 0;
}

/// `uint32x3`.
struct Uint32x3
{
    uint x = 0;
    uint y = 0;
    uint z = 0;
}

// Opaque handles: declared here, defined by the backend (the C++ header
// forward-declares the same eleven structs).
struct Device;
struct CommandPool; /// ditto
struct Texture; /// ditto
struct RenderView; /// ditto
struct PSO; /// ditto
struct CommandBuffer; /// ditto
struct TimelineSemaphore; /// ditto
struct GpuHeapOwner; /// ditto
struct TextureHeapOwner; /// ditto
struct TextureDescriptorHeap; /// ditto
struct SamplerDescriptorHeap; /// ditto

/// `Error`, renamed: a module-level `Error` collides with druntime's
/// `object.Error`, which every D module imports implicitly.
enum GpuError : ubyte
{
    none,
    unsupported,
    deviceLost,
    driverError,
    outOfMemory,
    /// P6: a bounded wait ended before its point was reached
    /// (`waitTimeline` with a timeout). Not in the original.
    timeout,
}

/// `MemoryType`.
enum MemoryType : ubyte
{
    cpuVisible,
    gpuOnly,
    readback,
}

/// `SizeAlign`.
struct SizeAlign
{
    ulong size = 0;
    ulong align_ = 0;
}

/// `GpuRange`.
struct GpuRange
{
    void* gpu = null;
    ulong size = 0;
}

/// `GpuCpuRange<T>`.
struct GpuCpuRange(T)
{
    T* cpu = null;
    T* gpu = null;
    ulong size = 0; /// Bytes, independent of T.
}

/// `GpuHeap`.
struct GpuHeap
{
    /// Copies alias the same allocation. Pass one unchanged copy to
    /// `destroyGpuHeap` exactly once.
    GpuCpuRange!ubyte range;
    const(GpuHeapOwner)* owner = null;
}

/// `TextureHeap`.
struct TextureHeap
{
    /// Copies alias the same allocation. Pass one unchanged copy to
    /// `destroyTextureHeap` exactly once.
    ulong size = 0;
    const(TextureHeapOwner)* owner = null;
}

/// `TimelinePoint`.
struct TimelinePoint
{
    TimelineSemaphore* semaphore = null;
    ulong value = 0;
}

/// `SubmitDesc`.
struct SubmitDesc
{
    /// `Span<CommandBuffer* const>`: D's `const` is transitive and would make
    /// the buffers themselves const, so the slice is plain.
    CommandBuffer*[] commands;
    const(TimelinePoint)[] waits; /// GPU waits cover all command stages.
    TimelinePoint completion; /// Required for every submission.
}

/// `Format`.
enum Format : ubyte
{
    r8Srgb,
    rg8Srgb,
    rgba8Srgb,
    bgra8Srgb,

    rgba4Unorm,
    r5g5b5a1Unorm,
    r5g6b5Unorm,

    r8Unorm,
    rg8Unorm,
    rgba8Unorm,
    bgra8Unorm,
    r16Unorm,
    rg16Unorm,
    rgba16Unorm,

    r8Uint,
    rg8Uint,
    rgba8Uint,
    bgra8Uint,
    r16Uint,
    rg16Uint,
    rgba16Uint,
    r32Uint,
    rg32Uint,
    rgba32Uint,

    r16Float,
    rg16Float,
    rgba16Float,
    r32Float,
    rg32Float,
    rgba32Float,

    rgb10a2Unorm,
    rg11b10Float,

    d16Unorm,
    d24UnormS8Uint,
    d32Float,
    s8Uint,
    d32FloatS8Uint,

    eacRg,
    astc4x4Srgb,
    astc4x4Unorm,
    bc3Srgb,
    bc3Unorm,
    bc5Rg,
    bc6hUfloat,
    bc6hSfloat,
    bc7Srgb,
    bc7Unorm,

    undefined, /// Must remain last; preceding values are concrete texture formats.
}

/// `TextureFormatInfo`.
struct TextureFormatInfo
{
    Uint32x2 blockExtent;
    uint bytesPerBlock = 0;
    bool depth = false;
    bool stencil = false;
}

/// `get_texture_format_info`; usable in CTFE, as the C++ one is `constexpr`.
TextureFormatInfo getTextureFormatInfo(Format format)
{
    with (Format) final switch (format)
    {
    case r8Srgb, r8Unorm, r8Uint, s8Uint:
        return TextureFormatInfo(Uint32x2(1, 1), 1, false, format == s8Uint);
    case rg8Srgb, rgba4Unorm, r5g5b5a1Unorm, r5g6b5Unorm, rg8Unorm, r16Unorm,
            rg8Uint, r16Uint, r16Float, d16Unorm:
        return TextureFormatInfo(Uint32x2(1, 1), 2, format == d16Unorm, false);
    case rgba8Srgb, bgra8Srgb, rgba8Unorm, bgra8Unorm, rg16Unorm, rgba8Uint,
            bgra8Uint, rg16Uint, r32Uint, rg16Float, r32Float, rgb10a2Unorm,
            rg11b10Float, d24UnormS8Uint, d32Float:
        return TextureFormatInfo(Uint32x2(1, 1), 4,
            format == d24UnormS8Uint || format == d32Float, format == d24UnormS8Uint);
    case rgba16Unorm, rgba16Uint, rg32Uint, rgba16Float, rg32Float, d32FloatS8Uint:
        return TextureFormatInfo(Uint32x2(1, 1), 8,
            format == d32FloatS8Uint, format == d32FloatS8Uint);
    case rgba32Uint, rgba32Float:
        return TextureFormatInfo(Uint32x2(1, 1), 16);
    case eacRg, astc4x4Srgb, astc4x4Unorm, bc3Srgb, bc3Unorm, bc5Rg, bc6hUfloat,
            bc6hSfloat, bc7Srgb, bc7Unorm:
        return TextureFormatInfo(Uint32x2(4, 4), 16);
    case undefined:
        return TextureFormatInfo.init;
    }
}

///
@("nga.api.getTextureFormatInfo.blocks")
@safe pure nothrow @nogc unittest
{
    static assert(getTextureFormatInfo(Format.rgba8Unorm).bytesPerBlock == 4);
    static assert(getTextureFormatInfo(Format.astc4x4Unorm).blockExtent.x == 4);
    static assert(getTextureFormatInfo(Format.d24UnormS8Uint).depth
        && getTextureFormatInfo(Format.d24UnormS8Uint).stencil);
    static assert(getTextureFormatInfo(Format.undefined).bytesPerBlock == 0);
}

/// `TextureType`.
enum TextureType : ubyte
{
    oneD,
    twoD,
    threeD,
    cube,
    twoDArray,
    cubeArray,
}

/// `TextureUsage`. D's `|` on two members of a flag enum keeps the enum type,
/// which is what the C++ header's `operator|` overload adds.
enum TextureUsage : uint
{
    none = 0,
    sampled = 1u << 0,
    storage = 1u << 1,
    colorAttachment = 1u << 2,
    depthStencilAttachment = 1u << 3,
    transferSource = 1u << 4,
    transferDestination = 1u << 5,
}

/// `TextureDescriptorType`.
enum TextureDescriptorType : ubyte
{
    sampled,
    storage,
}

/// `TextureAspect`.
enum TextureAspect : ubyte
{
    automatic,
    color,
    depth,
    stencil,
}

/// `Filter`.
enum Filter : ubyte
{
    nearest,
    linear,
}

/// `AddressMode`.
enum AddressMode : ubyte
{
    repeat,
    mirroredRepeat,
    clampToEdge,
}

/// `CompareOp`.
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

/// `CullMode`.
enum CullMode : ubyte
{
    none,
    clockwise,
    counterClockwise,
}

/// `BlendFactor`.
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
}

/// `BlendOp`.
enum BlendOp : ubyte
{
    add,
    subtract,
    reverseSubtract,
    minimum,
    maximum,
}

/// `IndexType`.
enum IndexType : ubyte
{
    uint16,
    uint32,
}

/// `LoadOp`.
enum LoadOp : ubyte
{
    load,
    clear,
    discard,
}

/// `StoreOp`.
enum StoreOp : ubyte
{
    store,
    discard,
}

/// `StencilOp`.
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

/**
`Stage`. Ordered by Vulkan's logical execution order where stages are
comparable. A barrier's before execution scope includes the selected and
logically earlier stages; its after execution scope includes the selected and
logically later stages. Vertex and task/mesh are alternative graphics branches,
`depthStencilTests` spans early and late tests around fragment, compute and
transfer are separate pipelines, host is a pseudo-stage, and
`none`/`allCommands` are special masks.
*/
enum Stage : ulong
{
    none = 0,
    indirect = 1UL << 0,
    indexInput = 1UL << 1,
    vertex = 1UL << 2,
    task = 1UL << 3,
    mesh = 1UL << 4,
    depthStencilTests = 1UL << 5,
    fragment = 1UL << 6,
    colorOutput = 1UL << 7,
    compute = 1UL << 8,
    transfer = 1UL << 9,
    host = 1UL << 10, /// Barrier destination only, paired with `hostRead`.
    allCommands = 1UL << 11, /// All GPU command stages; excludes host.
}

/// `Access`.
enum Access : ulong
{
    none = 0,
    transferRead = 1UL << 0,
    transferWrite = 1UL << 1,
    shaderRead = 1UL << 2,
    shaderWrite = 1UL << 3,
    colorRead = 1UL << 4,
    colorWrite = 1UL << 5,
    depthStencilRead = 1UL << 6,
    depthStencilWrite = 1UL << 7,
    indirectRead = 1UL << 8,
    indexRead = 1UL << 9,
    hostRead = 1UL << 10,
    descriptorRead = 1UL << 11,
}

///
@("nga.api.flags.orKeepsEnumType")
@safe pure nothrow @nogc unittest
{
    // The values api_test.cpp asserts for the C++ operator| overloads.
    static assert(is(typeof(Stage.vertex | Stage.fragment) == Stage));
    static assert((Stage.vertex | Stage.fragment) == 68);
    static assert((TextureUsage.sampled | TextureUsage.storage) == 3);
    static assert((Access.shaderRead | Access.shaderWrite) == 12);
    static assert((Stage.allCommands | Stage.host) == ((1UL << 11) | (1UL << 10)));
}

/// `DeviceCaps`.
struct DeviceCaps
{
    const(char)* deviceName = null;
    /// Flat queue indices: general first, then compute-only, then copy-only.
    /// Queue zero supports presentation.
    uint queueCount = 0;
    uint generalQueueCount = 0; /// ditto
    uint computeQueueCount = 0; /// ditto
    uint copyQueueCount = 0; /// ditto
    /// Copy-only texture offsets/extents align to these texel-block counts,
    /// except at mip edges. Zero means whole mip levels only.
    Uint32x3 copyTextureGranularity = Uint32x3(1, 1, 1);
    ulong maxPushDataSize = 0;
    /// Common element size for suballocating `TextureHeap` storage; every
    /// `SizeAlign.align_` divides this value.
    ulong textureHeapAlignment = 0;
    /// Nanoseconds per timestamp tick; zero when profiling is unavailable.
    float timestampPeriodNs = 0.0f;
    /// Fractional filtering precision, for conservative sampled-field bounds.
    uint subTexelPrecisionBits = 0;
    bool textureCompressionBc = false;
    bool textureCompressionAstc = false;
    bool storageInputOutput16 = false;
    bool indirectMeshDraw = false;
}

/// `ColorSpace` (kept for `DeviceDesc`'s layout; presentation is out of P1).
enum ColorSpace : uint
{
    srgb,
    extendedSrgbLinear,
}

/**
`DeviceDesc`. P1 is headless only: `window` must be null, as on every
non-Windows Vulkan platform in the original, which returns
`GpuError.unsupported` otherwise.
*/
struct DeviceDesc
{
    void* window = null; /// HWND / CAMetalLayer* in the original. Null creates a headless device.
    Format swapchainFormat = Format.undefined;
    ColorSpace swapchainColorSpace = ColorSpace.srgb;
    uint desiredSwapchainImageCount = 2; /// Vulkan: 1..8 presentation contexts.
    bool steamOverlayCompatibility = false; /// macOS only.
    /// Counts are capped to each family's capacity. A nonzero request requires
    /// that kind of queue to be available.
    uint desiredQueueCount = 1; /// General graphics + compute queues; must be nonzero.
    uint desiredComputeQueueCount = 0;
    uint desiredCopyQueueCount = 0;
    uint timestampQueryCount = 256; /// Per command buffer; zero disables timestamps.
    /**
    P6: make a device that can present, without naming a window. The instance
    enables `VK_KHR_surface` and every window-system surface extension the
    loader offers, and the device `VK_KHR_swapchain` (required), swapchain
    maintenance1 and present id/wait (where offered). Windows are attached
    later, one presenter each (`p6-present`), so a window outlives a lost
    device and one device presents to several windows. `window` stays null.
    */
    bool presentation = false;
}

/// `DeviceInit`.
struct DeviceInit
{
    Device* device = null;
    GpuError error = GpuError.none;
}

/// `TextureDesc`.
struct TextureDesc
{
    TextureType type = TextureType.twoD;
    Uint32x3 extent = Uint32x3(1, 1, 1);
    uint mipLevels = 1;
    uint layerCount = 1; /// Vulkan array layers; cube faces are individual layers.
    Format format = Format.rgba8Unorm;
    bool mutableFormat = false; /// Allow format-compatible descriptor views, but could lose DCC.
    TextureUsage usage = TextureUsage.sampled;
}

/// `RenderViewDesc`.
struct RenderViewDesc
{
    uint mipLevel = 0;
    uint slice = 0; /// Physical array slice; cube faces are individual slices.
}

/// `TextureDescriptorDesc`.
struct TextureDescriptorDesc
{
    Format format = Format.undefined; /// Undefined inherits the texture format.
    TextureAspect aspect = TextureAspect.automatic; /// Automatic selects color, or depth before stencil.
    uint baseMip = 0;
    uint mipCount = 0; /// Zero selects every remaining mip level.
    uint baseLayer = 0; /// Vulkan array layer; cube faces are individual layers.
    uint layerCount = 0; /// Vulkan array layers; zero selects every remaining layer.
}

/// `TextureCopyDesc`.
struct TextureCopyDesc
{
    uint mipLevel = 0;
    uint baseSlice = 0; /// Physical array slice; cube faces are individual slices.
    uint sliceCount = 0; /// Zero selects every remaining physical slice.
    Uint32x3 offset;
    Uint32x3 extent; /// Zero components select the remaining mip extent.
    ulong rowPitchBytes = 0; /// Zero is tightly packed.
    ulong slicePitchBytes = 0; /// Zero is tightly packed.
}

/// `SamplerDesc`.
struct SamplerDesc
{
    Filter minFilter = Filter.linear;
    Filter magFilter = Filter.linear;
    Filter mipFilter = Filter.linear;
    AddressMode addressU = AddressMode.repeat;
    AddressMode addressV = AddressMode.repeat;
    AddressMode addressW = AddressMode.repeat;
    bool anisotropic = false; /// Uses the API's fixed 4x profile.
    bool compareEnabled = false;
    CompareOp compare = CompareOp.lessEqual;
}

/// `BlendComponentState`.
struct BlendComponentState
{
    BlendFactor source = BlendFactor.one;
    BlendFactor destination = BlendFactor.zero;
    BlendOp operation = BlendOp.add;
}

/// `BlendState`.
struct BlendState
{
    bool enabled = false;
    BlendComponentState color;
    BlendComponentState alpha;
}

/// `ColorTargetDesc`.
struct ColorTargetDesc
{
    Format format = Format.undefined;
    BlendState blend;
    ubyte writeMask = 0xf;
}

/// `RasterizationState`.
struct RasterizationState
{
    CullMode cull = CullMode.none;
    float depthBiasConstant = 0.0f;
    float depthBiasClamp = 0.0f;
    float depthBiasSlope = 0.0f;
}

/// `Viewport`.
struct Viewport
{
    float x = 0.0f;
    float y = 0.0f;
    float width = 1.0f;
    float height = 1.0f;
    float minDepth = 0.0f;
    float maxDepth = 1.0f;
}

/// `Scissor`.
struct Scissor
{
    int x = 0;
    int y = 0;
    uint width = 1;
    uint height = 1;
}

/// `StencilFaceState`.
struct StencilFaceState
{
    CompareOp compare = CompareOp.always;
    StencilOp fail = StencilOp.keep;
    StencilOp pass = StencilOp.keep;
    StencilOp depthFail = StencilOp.keep;
    ubyte reference = 0;
}

/// `DepthStencilState`.
struct DepthStencilState
{
    bool depthTest = false;
    bool depthWrite = false;
    CompareOp depthCompare = CompareOp.lessEqual;
    bool stencilTest = false;
    ubyte stencilReadMask = 0xff;
    ubyte stencilWriteMask = 0xff;
    StencilFaceState front;
    StencilFaceState back;
}

/// `ShaderStage`.
struct ShaderStage
{
    /// Precompiled SPIR-V on Vulkan (4-byte-aligned words). Empty omits an
    /// optional stage.
    const(ubyte)[] code;
    const(char)* entryPoint = "main";
    /// Metal compute/task/mesh dimensions must match the compiled numthreads.
    /// Vulkan uses the SPIR-V metadata.
    Uint32x3 threadgroupSize = Uint32x3(1, 1, 1);
}

/// `GraphicsPSODesc`.
struct GraphicsPSODesc
{
    ShaderStage vertex;
    ShaderStage fragment; /// Empty omits the fragment stage, for depth-only rasterization.
    const(ColorTargetDesc)[] colorTargets;
    Format depthFormat = Format.undefined;
    Format stencilFormat = Format.undefined;
    RasterizationState rasterization;
}

/// `ClearColor`.
struct ClearColor
{
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    float w = 1.0f;
}

/// `ColorAttachment`.
struct ColorAttachment
{
    RenderView* renderView = null;
    LoadOp load = LoadOp.load;
    StoreOp store = StoreOp.store;
    ClearColor clear;
}

/// `DepthAttachment`.
struct DepthAttachment
{
    RenderView* renderView = null;
    LoadOp load = LoadOp.load;
    StoreOp store = StoreOp.store;
    float clear = 1.0f;
}

/// `StencilAttachment`.
struct StencilAttachment
{
    RenderView* renderView = null;
    LoadOp load = LoadOp.load;
    StoreOp store = StoreOp.store;
    ubyte clear = 0;
}

/// `RenderingDesc`.
struct RenderingDesc
{
    const(ColorAttachment)[] colors;
    DepthAttachment depth;
    StencilAttachment stencil;
}

/// `RenderingFlags`.
enum RenderingFlags : uint
{
    none = 0,
    suspending = 2,
    resuming = 4,
}

/// `gpu_range(GpuCpuRange<T>)`.
GpuRange gpuRange(T)(const GpuCpuRange!T range) @system => GpuRange(cast(void*) range.gpu, range.size);

/// `gpu_range(const GpuHeap&)`.
/// D has no head-const: a `const GpuHeap` makes the memory it points at
/// const too, where C++'s `const GpuHeap&` keeps `byte*` members writable
/// through. The cast restores the C++ meaning.
GpuRange gpuRange(const GpuHeap heap) @system => GpuRange(cast(void*) heap.range.gpu, heap.range.size);

///
@("nga.api.gpuRange.fromHeap")
@system pure nothrow @nogc unittest
{
    const heap = GpuHeap(GpuCpuRange!ubyte(null, cast(ubyte*) 0x1000, 64));
    const range = gpuRange(heap);
    assert(range.gpu == cast(void*) 0x1000 && range.size == 64);
}

// The layouts api_test.cpp pins with static_assert (x86-64), checked against
// the D declarations. D's `.offsetof` and `.sizeof` are the C++ offsetof/sizeof.
static assert(Uint32x2.sizeof == 8 && Uint32x2.alignof == 4 && Uint32x2.y.offsetof == 4);
static assert(Uint32x3.sizeof == 12 && Uint32x3.alignof == 4 && Uint32x3.z.offsetof == 8);
static assert(TextureFormatInfo.sizeof == 16 && TextureFormatInfo.bytesPerBlock.offsetof == 8
    && TextureFormatInfo.stencil.offsetof == 13);
static assert(TextureDesc.sizeof == 32 && TextureDesc.extent.offsetof == 4 && TextureDesc.usage.offsetof == 28);
static assert(TextureCopyDesc.sizeof == 56 && TextureCopyDesc.offset.offsetof == 12
    && TextureCopyDesc.extent.offsetof == 24);
static assert(Viewport.sizeof == 24 && Viewport.alignof == 4 && Viewport.minDepth.offsetof == 16);
static assert(Scissor.sizeof == 16 && Scissor.alignof == 4 && Scissor.width.offsetof == 8);
static assert(GpuRange.sizeof == 16 && GpuRange.size.offsetof == 8);
static assert(GpuCpuRange!ubyte.sizeof == 24 && GpuCpuRange!ubyte.gpu.offsetof == 8
    && GpuCpuRange!ubyte.size.offsetof == 16);
static assert(GpuCpuRange!uint.sizeof == GpuCpuRange!ubyte.sizeof);
static assert(SizeAlign.sizeof == 16 && SizeAlign.align_.offsetof == 8);
static assert(ClearColor.sizeof == 16 && ClearColor.w.offsetof == 12);
static assert(GpuHeap.sizeof == 32 && GpuHeap.owner.offsetof == 24);
static assert(TextureHeap.sizeof == 16 && TextureHeap.owner.offsetof == 8);
static assert(TimelinePoint.sizeof == 16 && TimelinePoint.value.offsetof == 8);
