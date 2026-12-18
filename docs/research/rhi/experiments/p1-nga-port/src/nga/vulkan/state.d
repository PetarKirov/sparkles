/**
The Vulkan backend's object definitions, diagnostics and enum conversions.

Ported from the first ~1400 lines of `src/NoGraphicsAPI.cpp` (anonymous
namespace and `struct Device`). The public handles of $(MREF nga, api) are
opaque; each has a backend definition here (`DeviceState` for `Device`, …),
and `st` converts between the two — the C++ backend gets that for free because
its definition and the header's forward declaration are the same type.
*/
module nga.vulkan.state;

import core.stdc.stdio : snprintf;
import core.stdc.stdlib : abort, calloc, free;

import sparkles.vulkan.vulkan_c;

import nga.api;
import nga.vulkan.commands : DeviceFunctions, vk;

nothrow @nogc:

// ---------------------------------------------------------------------------
// Constants (L37–L48)

enum uint maxDeviceExtensions = 512;
enum uint maxInstanceExtensions = 256;
enum uint maxInstanceLayers = 64;
enum uint maxPhysicalDevices = 32;
enum uint maxQueueFamilies = 64;
enum uint queueTypeCount = 3; /// General, compute-only, copy-only.
enum uint maxColorAttachments = 8;
enum uint maxSwapchainImages = 8;
enum uint gpuAllocationAlignment = 16;
enum uint formatCount = Format.undefined;

enum DescriptorHeapType : ubyte
{
    texture,
    sampler,
}

/// `VK_API_VERSION_1_*`: object-like macros ImportC does not translate
/// (`sparkles.vulkan.api` explains why).
enum uint vkApiVersion10 = 1u << 22;
enum uint vkApiVersion14 = (1u << 22) | (4u << 12); /// ditto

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

/// `delete p`.
void unmake(T)(T* p) @system
{
    free(p);
}

// ---------------------------------------------------------------------------
// Diagnostics (L35, L56–L137)

/// `thread_local ErrorCallback error_callback`: D module variables are
/// thread-local by default.
ErrorCallback errorCallback = null;

void reportVkFailure(VkResult result, const(char)* operation, bool fatal, ulong byteCount = 0) @system
{
    if (!errorCallback)
        return;
    const(char)* reason = "graphics driver error";
    switch (result)
    {
    case VK_ERROR_INITIALIZATION_FAILED: reason = "VK_ERROR_INITIALIZATION_FAILED (graphics initialization failed)"; break;
    case VK_ERROR_OUT_OF_HOST_MEMORY: reason = "VK_ERROR_OUT_OF_HOST_MEMORY (not enough system memory)"; break;
    case VK_ERROR_OUT_OF_DEVICE_MEMORY: reason = "VK_ERROR_OUT_OF_DEVICE_MEMORY (not enough GPU memory or CPU-visible GPU memory)"; break;
    case VK_ERROR_TOO_MANY_OBJECTS: reason = "VK_ERROR_TOO_MANY_OBJECTS (graphics resource limit reached)"; break;
    case VK_ERROR_DEVICE_LOST: reason = "VK_ERROR_DEVICE_LOST (graphics device lost)"; break;
    case VK_ERROR_MEMORY_MAP_FAILED: reason = "VK_ERROR_MEMORY_MAP_FAILED (GPU memory could not be mapped for CPU access)"; break;
    case VK_ERROR_LAYER_NOT_PRESENT: reason = "VK_ERROR_LAYER_NOT_PRESENT (required Vulkan layer unavailable)"; break;
    case VK_ERROR_EXTENSION_NOT_PRESENT: reason = "VK_ERROR_EXTENSION_NOT_PRESENT (required Vulkan extension unavailable)"; break;
    case VK_ERROR_FEATURE_NOT_PRESENT: reason = "VK_ERROR_FEATURE_NOT_PRESENT (required graphics feature unavailable)"; break;
    case VK_ERROR_INCOMPATIBLE_DRIVER: reason = "VK_ERROR_INCOMPATIBLE_DRIVER (incompatible graphics driver)"; break;
    case VK_ERROR_FORMAT_NOT_SUPPORTED: reason = "VK_ERROR_FORMAT_NOT_SUPPORTED (required texture or display format unsupported)"; break;
    case VK_ERROR_INVALID_SHADER_NV: reason = "VK_ERROR_INVALID_SHADER_NV (the graphics driver rejected the shader)"; break;
    case VK_ERROR_UNKNOWN: reason = "VK_ERROR_UNKNOWN (unspecified graphics driver error)"; break;
    default: break;
    }
    char[512] message = void;
    if (byteCount)
        snprintf(message.ptr, message.length, "%s failed: %s (Vulkan result %d, %.2f MiB requested).",
            operation, reason, cast(int) result, cast(double) byteCount / (1024.0 * 1024.0));
    else
        snprintf(message.ptr, message.length, "%s failed: %s (Vulkan result %d).",
            operation, reason, cast(int) result);
    errorCallback(message.ptr, fatal);
}

noreturn abortVkFailure(VkResult result, const(char)* operation, ulong byteCount = 0) @system
{
    reportVkFailure(result, operation, true, byteCount);
    assert(result == VK_SUCCESS, "unexpected Vulkan failure");
    abort();
}

GpuError errorFromVk(VkResult result, const(char)* operation, ulong byteCount = 0) @system
{
    if (result != VK_SUCCESS)
        reportVkFailure(result, operation, false, byteCount);
    switch (result)
    {
    case VK_SUCCESS: return GpuError.none;
    case VK_ERROR_OUT_OF_HOST_MEMORY:
    case VK_ERROR_OUT_OF_DEVICE_MEMORY:
    case VK_ERROR_TOO_MANY_OBJECTS: return GpuError.outOfMemory;
    case VK_ERROR_DEVICE_LOST: return GpuError.deviceLost;
    case VK_ERROR_LAYER_NOT_PRESENT:
    case VK_ERROR_EXTENSION_NOT_PRESENT:
    case VK_ERROR_FEATURE_NOT_PRESENT:
    case VK_ERROR_INCOMPATIBLE_DRIVER:
    case VK_ERROR_FORMAT_NOT_SUPPORTED: return GpuError.unsupported;
    default: return GpuError.driverError;
    }
}

/**
P6: `errorFromVk` for a call that can report device loss: a
`VK_ERROR_DEVICE_LOST` marks `device` lost for good, so every later call that
can report loss reports it without asking the driver.
*/
GpuError lossAware(ref DeviceState device, VkResult result, const(char)* operation) @system
{
    import core.atomic : atomicStore;
    if (result == VK_ERROR_DEVICE_LOST)
        atomicStore(device.lost, true);
    return errorFromVk(result, operation);
}

/// P6: whether `device` has been lost (or a loss was injected).
bool isLost(ref const DeviceState device) @system
{
    import core.atomic : atomicLoad;
    return atomicLoad(device.lost);
}

/// P6: marks `device` lost (the injection hook, and the presenter's view of
/// a lost acquire or present).
void markLost(ref DeviceState device) @system
{
    import core.atomic : atomicStore;
    atomicStore(device.lost, true);
}

/**
Grows the `malloc`ed `array` to hold at least `needed` elements, doubling
`capacity` (4 at first). The byte count is checked, and the pointer and the
capacity change together, only once `realloc` succeeds. `false` when the
count cannot be represented or the host is out of memory: `array` and
`capacity` are then as they were.
*/
bool growArray(T)(ref T* array, ref size_t capacity, size_t needed) @system nothrow @nogc
{
    import core.stdc.stdlib : realloc;
    if (needed <= capacity)
        return true;
    size_t next = capacity == 0 ? 4 : capacity > size_t.max / 2 ? needed : capacity * 2;
    if (next < needed)
        next = needed;
    if (next > size_t.max / T.sizeof)
        return false;
    auto grown = cast(T*) realloc(array, next * T.sizeof);
    if (grown is null)
        return false;
    array = grown;
    capacity = next;
    return true;
}

@("nga.vulkan.growArray")
@system nothrow @nogc
unittest
{
    import core.stdc.stdlib : free;
    ulong* a;
    size_t capacity;
    assert(growArray(a, capacity, 3) && a !is null && capacity == 4);
    a[3] = 7;
    assert(growArray(a, capacity, 5) && capacity == 8 && a[3] == 7);
    assert(growArray(a, capacity, 8) && capacity == 8);
    // A byte count past size_t: refused, nothing changed.
    auto before = a;
    assert(!growArray(a, capacity, size_t.max / 4) && a is before && capacity == 8);
    free(a);
}

void requireVk(VkResult result, const(char)* operation, ulong byteCount = 0) @system
{
    if (result != VK_SUCCESS)
        abortVkFailure(result, operation, byteCount);
}

/// `assert_vk`: checked only while assertions are compiled in, as the C++
/// one is checked only without `NDEBUG`.
void assertVk(VkResult result) @safe pure
{
    assert(result == VK_SUCCESS, "unexpected Vulkan failure");
}

// ---------------------------------------------------------------------------
// Small helpers (L153–L175, L259–L300)

T alignUp(T)(T value, T alignment)
{
    assert(alignment != 0);
    return ((value + alignment - 1) / alignment) * alignment;
}

bool hasFlag(T)(T value, T flag) => (value & flag) != 0;

bool hasName(const(VkExtensionProperties)[] values, const(char)* name) @system
{
    import core.stdc.string : strcmp;
    foreach (ref value; values)
        if (strcmp(value.extensionName.ptr, name) == 0)
            return true;
    return false;
}

bool hasName(const(VkLayerProperties)[] values, const(char)* name) @system
{
    import core.stdc.string : strcmp;
    foreach (ref value; values)
        if (strcmp(value.layerName.ptr, name) == 0)
            return true;
    return false;
}

ulong divideUp(ulong value, ulong divisor) @safe pure
{
    assert(divisor != 0);
    return value / divisor + (value % divisor != 0 ? 1u : 0u);
}

bool compatibleViewFormats(Format imageFormat, Format viewFormat) @safe pure
{
    if (imageFormat == viewFormat) return true;
    const image = getTextureFormatInfo(imageFormat);
    const view = getTextureFormatInfo(viewFormat);
    if (image.depth || image.stencil || view.depth || view.stencil) return false;
    if (image.blockExtent.x == 1 && view.blockExtent.x == 1)
        return image.bytesPerBlock != 0 && image.bytesPerBlock == view.bytesPerBlock;
    with (Format)
        return (imageFormat == astc4x4Unorm && viewFormat == astc4x4Srgb) ||
            (imageFormat == astc4x4Srgb && viewFormat == astc4x4Unorm) ||
            (imageFormat == bc3Unorm && viewFormat == bc3Srgb) ||
            (imageFormat == bc3Srgb && viewFormat == bc3Unorm) ||
            (imageFormat == bc6hUfloat && viewFormat == bc6hSfloat) ||
            (imageFormat == bc6hSfloat && viewFormat == bc6hUfloat) ||
            (imageFormat == bc7Unorm && viewFormat == bc7Srgb) ||
            (imageFormat == bc7Srgb && viewFormat == bc7Unorm);
}

bool hasDepthAspect(Format format) @safe pure => getTextureFormatInfo(format).depth;
bool hasStencilAspect(Format format) @safe pure => getTextureFormatInfo(format).stencil;

VkImageAspectFlags imageAspects(Format format) @safe pure
{
    VkImageAspectFlags result = 0;
    if (hasDepthAspect(format)) result |= VK_IMAGE_ASPECT_DEPTH_BIT;
    if (hasStencilAspect(format)) result |= VK_IMAGE_ASPECT_STENCIL_BIT;
    if (result == 0) result = VK_IMAGE_ASPECT_COLOR_BIT;
    return result;
}

// ---------------------------------------------------------------------------
// Enum conversions (L203–L462)

/**
`to_vk(Format)` as a CTFE-built table rather than a 48-case `switch`: the
`Format` and `VkFormat` columns are written once, side by side, and
`static assert` checks the table covers every format in declaration order.
*/
private immutable VkFormat[formatCount + 1] vkFormats = [
    Format.r8Srgb: VK_FORMAT_R8_SRGB,
    Format.rg8Srgb: VK_FORMAT_R8G8_SRGB,
    Format.rgba8Srgb: VK_FORMAT_R8G8B8A8_SRGB,
    Format.bgra8Srgb: VK_FORMAT_B8G8R8A8_SRGB,
    Format.rgba4Unorm: VK_FORMAT_R4G4B4A4_UNORM_PACK16,
    Format.r5g5b5a1Unorm: VK_FORMAT_R5G5B5A1_UNORM_PACK16,
    Format.r5g6b5Unorm: VK_FORMAT_R5G6B5_UNORM_PACK16,
    Format.r8Unorm: VK_FORMAT_R8_UNORM,
    Format.rg8Unorm: VK_FORMAT_R8G8_UNORM,
    Format.rgba8Unorm: VK_FORMAT_R8G8B8A8_UNORM,
    Format.bgra8Unorm: VK_FORMAT_B8G8R8A8_UNORM,
    Format.r16Unorm: VK_FORMAT_R16_UNORM,
    Format.rg16Unorm: VK_FORMAT_R16G16_UNORM,
    Format.rgba16Unorm: VK_FORMAT_R16G16B16A16_UNORM,
    Format.r8Uint: VK_FORMAT_R8_UINT,
    Format.rg8Uint: VK_FORMAT_R8G8_UINT,
    Format.rgba8Uint: VK_FORMAT_R8G8B8A8_UINT,
    Format.bgra8Uint: VK_FORMAT_B8G8R8A8_UINT,
    Format.r16Uint: VK_FORMAT_R16_UINT,
    Format.rg16Uint: VK_FORMAT_R16G16_UINT,
    Format.rgba16Uint: VK_FORMAT_R16G16B16A16_UINT,
    Format.r32Uint: VK_FORMAT_R32_UINT,
    Format.rg32Uint: VK_FORMAT_R32G32_UINT,
    Format.rgba32Uint: VK_FORMAT_R32G32B32A32_UINT,
    Format.r16Float: VK_FORMAT_R16_SFLOAT,
    Format.rg16Float: VK_FORMAT_R16G16_SFLOAT,
    Format.rgba16Float: VK_FORMAT_R16G16B16A16_SFLOAT,
    Format.r32Float: VK_FORMAT_R32_SFLOAT,
    Format.rg32Float: VK_FORMAT_R32G32_SFLOAT,
    Format.rgba32Float: VK_FORMAT_R32G32B32A32_SFLOAT,
    Format.rgb10a2Unorm: VK_FORMAT_A2B10G10R10_UNORM_PACK32,
    Format.rg11b10Float: VK_FORMAT_B10G11R11_UFLOAT_PACK32,
    Format.d16Unorm: VK_FORMAT_D16_UNORM,
    Format.d24UnormS8Uint: VK_FORMAT_D24_UNORM_S8_UINT,
    Format.d32Float: VK_FORMAT_D32_SFLOAT,
    Format.s8Uint: VK_FORMAT_S8_UINT,
    Format.d32FloatS8Uint: VK_FORMAT_D32_SFLOAT_S8_UINT,
    Format.eacRg: VK_FORMAT_EAC_R11G11_UNORM_BLOCK,
    Format.astc4x4Srgb: VK_FORMAT_ASTC_4x4_SRGB_BLOCK,
    Format.astc4x4Unorm: VK_FORMAT_ASTC_4x4_UNORM_BLOCK,
    Format.bc3Srgb: VK_FORMAT_BC3_SRGB_BLOCK,
    Format.bc3Unorm: VK_FORMAT_BC3_UNORM_BLOCK,
    Format.bc5Rg: VK_FORMAT_BC5_UNORM_BLOCK,
    Format.bc6hUfloat: VK_FORMAT_BC6H_UFLOAT_BLOCK,
    Format.bc6hSfloat: VK_FORMAT_BC6H_SFLOAT_BLOCK,
    Format.bc7Srgb: VK_FORMAT_BC7_SRGB_BLOCK,
    Format.bc7Unorm: VK_FORMAT_BC7_UNORM_BLOCK,
    Format.undefined: VK_FORMAT_UNDEFINED,
];

static foreach (f; 0 .. formatCount)
    static assert(vkFormats[f] != VK_FORMAT_UNDEFINED, "vkFormats misses a Format member");

VkFormat toVk(Format format) @safe pure => vkFormats[format];

VkImageType toVk(TextureType type) @safe pure
{
    final switch (type)
    {
    case TextureType.oneD: return VK_IMAGE_TYPE_1D;
    case TextureType.threeD: return VK_IMAGE_TYPE_3D;
    case TextureType.twoD, TextureType.cube, TextureType.twoDArray, TextureType.cubeArray:
        return VK_IMAGE_TYPE_2D;
    }
}

VkImageViewType toVkView(TextureType type) @safe pure
{
    final switch (type)
    {
    case TextureType.oneD: return VK_IMAGE_VIEW_TYPE_1D;
    case TextureType.twoD: return VK_IMAGE_VIEW_TYPE_2D;
    case TextureType.threeD: return VK_IMAGE_VIEW_TYPE_3D;
    case TextureType.cube: return VK_IMAGE_VIEW_TYPE_CUBE;
    case TextureType.twoDArray: return VK_IMAGE_VIEW_TYPE_2D_ARRAY;
    case TextureType.cubeArray: return VK_IMAGE_VIEW_TYPE_CUBE_ARRAY;
    }
}

VkFormatFeatureFlags2 requiredFormatFeatures(TextureUsage usage) @safe pure
{
    VkFormatFeatureFlags2 result = 0;
    if (hasFlag(usage, TextureUsage.sampled))
        result |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT;
    if (hasFlag(usage, TextureUsage.storage))
        result |= VK_FORMAT_FEATURE_2_STORAGE_IMAGE_BIT
            | VK_FORMAT_FEATURE_2_STORAGE_READ_WITHOUT_FORMAT_BIT
            | VK_FORMAT_FEATURE_2_STORAGE_WRITE_WITHOUT_FORMAT_BIT;
    if (hasFlag(usage, TextureUsage.colorAttachment))
        result |= VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT;
    if (hasFlag(usage, TextureUsage.depthStencilAttachment))
        result |= VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT;
    if (hasFlag(usage, TextureUsage.transferSource))
        result |= VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT;
    if (hasFlag(usage, TextureUsage.transferDestination))
        result |= VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT;
    return result;
}

enum uint knownTextureUsageBits = TextureUsage.sampled | TextureUsage.storage
    | TextureUsage.colorAttachment | TextureUsage.depthStencilAttachment
    | TextureUsage.transferSource | TextureUsage.transferDestination;

bool hasValidTextureUsageBits(TextureUsage usage) @safe pure
{
    const uint bits = usage;
    return bits != 0 && (bits & ~knownTextureUsageBits) == 0;
}

enum TextureCompression : ubyte
{
    none,
    etc2,
    astc,
    bc,
}

TextureCompression textureCompression(Format format) @safe pure
{
    switch (format) with (Format)
    {
    case bc3Srgb, bc3Unorm, bc5Rg, bc6hUfloat, bc6hSfloat, bc7Srgb, bc7Unorm:
        return TextureCompression.bc;
    case astc4x4Srgb, astc4x4Unorm:
        return TextureCompression.astc;
    case eacRg:
        return TextureCompression.etc2;
    default:
        return TextureCompression.none;
    }
}

VkFormatFeatureFlags2 optimalFormatFeatures(VkPhysicalDevice physicalDevice, Format format) @system
{
    VkFormatProperties3 properties3 = { sType: VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3 };
    VkFormatProperties2 properties2 = { sType: VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, pNext: &properties3 };
    vk.getPhysicalDeviceFormatProperties2(physicalDevice, toVk(format), &properties2);
    return properties3.optimalTilingFeatures;
}

VkBlendFactor toVk(BlendFactor factor) @safe pure
{
    final switch (factor)
    {
    case BlendFactor.zero: return VK_BLEND_FACTOR_ZERO;
    case BlendFactor.one: return VK_BLEND_FACTOR_ONE;
    case BlendFactor.sourceColor: return VK_BLEND_FACTOR_SRC_COLOR;
    case BlendFactor.oneMinusSourceColor: return VK_BLEND_FACTOR_ONE_MINUS_SRC_COLOR;
    case BlendFactor.destinationColor: return VK_BLEND_FACTOR_DST_COLOR;
    case BlendFactor.oneMinusDestinationColor: return VK_BLEND_FACTOR_ONE_MINUS_DST_COLOR;
    case BlendFactor.sourceAlpha: return VK_BLEND_FACTOR_SRC_ALPHA;
    case BlendFactor.oneMinusSourceAlpha: return VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    case BlendFactor.destinationAlpha: return VK_BLEND_FACTOR_DST_ALPHA;
    case BlendFactor.oneMinusDestinationAlpha: return VK_BLEND_FACTOR_ONE_MINUS_DST_ALPHA;
    case BlendFactor.sourceAlphaSaturate: return VK_BLEND_FACTOR_SRC_ALPHA_SATURATE;
    }
}

VkPipelineStageFlags2 toVk(Stage stages) @safe pure
{
    VkPipelineStageFlags2 result = 0;
    if (hasFlag(stages, Stage.indirect)) result |= VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT;
    if (hasFlag(stages, Stage.indexInput)) result |= VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT;
    if (hasFlag(stages, Stage.vertex)) result |= VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT;
    if (hasFlag(stages, Stage.task)) result |= VK_PIPELINE_STAGE_2_TASK_SHADER_BIT_EXT;
    if (hasFlag(stages, Stage.mesh)) result |= VK_PIPELINE_STAGE_2_MESH_SHADER_BIT_EXT;
    if (hasFlag(stages, Stage.depthStencilTests))
        result |= VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
    if (hasFlag(stages, Stage.fragment)) result |= VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT;
    if (hasFlag(stages, Stage.colorOutput)) result |= VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT;
    if (hasFlag(stages, Stage.compute)) result |= VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
    if (hasFlag(stages, Stage.transfer)) result |= VK_PIPELINE_STAGE_2_COPY_BIT;
    if (hasFlag(stages, Stage.host)) result |= VK_PIPELINE_STAGE_2_HOST_BIT;
    if (hasFlag(stages, Stage.allCommands)) result |= VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT;
    return result;
}

VkAccessFlags2 toVk(Access accesses) @safe pure
{
    VkAccessFlags2 result = 0;
    if (hasFlag(accesses, Access.transferRead)) result |= VK_ACCESS_2_TRANSFER_READ_BIT;
    if (hasFlag(accesses, Access.transferWrite)) result |= VK_ACCESS_2_TRANSFER_WRITE_BIT;
    if (hasFlag(accesses, Access.shaderRead))
        result |= VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_SAMPLED_READ_BIT | VK_ACCESS_2_UNIFORM_READ_BIT;
    if (hasFlag(accesses, Access.shaderWrite)) result |= VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
    if (hasFlag(accesses, Access.colorRead)) result |= VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT;
    if (hasFlag(accesses, Access.colorWrite)) result |= VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT;
    if (hasFlag(accesses, Access.depthStencilRead)) result |= VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT;
    if (hasFlag(accesses, Access.depthStencilWrite)) result |= VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;
    if (hasFlag(accesses, Access.indirectRead)) result |= VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT;
    if (hasFlag(accesses, Access.indexRead)) result |= VK_ACCESS_2_INDEX_READ_BIT;
    if (hasFlag(accesses, Access.hostRead)) result |= VK_ACCESS_2_HOST_READ_BIT;
    if (hasFlag(accesses, Access.descriptorRead))
        result |= VK_ACCESS_2_SAMPLER_HEAP_READ_BIT_EXT | VK_ACCESS_2_RESOURCE_HEAP_READ_BIT_EXT;
    return result;
}

// The C++ static_asserts on to_vk(Stage) (L440–L443), evaluated by CTFE.
static assert(toVk(Stage.allCommands) == VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
static assert(toVk(Stage.task) == VK_PIPELINE_STAGE_2_TASK_SHADER_BIT_EXT);
static assert(toVk(Stage.allCommands | Stage.host)
    == (VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT | VK_PIPELINE_STAGE_2_HOST_BIT));

enum VkBufferUsageFlags universalBufferUsage = VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT
    | VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT
    | VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;

enum VkMemoryPropertyFlags cpuVisibleMemoryProperties = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT
    | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;

enum VkMemoryPropertyFlags forbiddenMemoryProperties = VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT
    | VK_MEMORY_PROPERTY_PROTECTED_BIT | VK_MEMORY_PROPERTY_DEVICE_COHERENT_BIT_AMD
    | VK_MEMORY_PROPERTY_DEVICE_UNCACHED_BIT_AMD;

bool isUsableMemoryType(ref const VkPhysicalDeviceMemoryProperties properties, uint index) @safe pure
{
    const type = properties.memoryTypes[index];
    if ((type.propertyFlags & forbiddenMemoryProperties) != 0)
        return false;
    return (properties.memoryHeaps[type.heapIndex].flags & VK_MEMORY_HEAP_TILE_MEMORY_BIT_QCOM) == 0;
}

enum VkAddressCommandFlagsKHR addressFlags = VK_ADDRESS_COMMAND_FULLY_BOUND_BIT_KHR;

// ---------------------------------------------------------------------------
// Objects (L514–L1385), without the swapchain and BufferAddressMap members.

struct BackingBuffer
{
    VkBuffer buffer = null;
    VkDeviceMemory memory = null;
    void* mapped = null;
    VkDeviceAddress address = 0;
}

struct GpuHeapOwnerState
{
    DeviceState* state;
    BackingBuffer backing;
    BufferRecord* record; /// The heap's entry in the validation twin's address map, if any.
}

/**
The validation twin (P3): the original's `BufferAddressMap` fallback
(`src/BufferAddressMap.hpp`), which lowers address commands to classic
`VkBuffer` + offset commands. The original uses it when a driver lacks
`VK_KHR_device_address_commands`; P3 uses it on a driver that has the
extension, so that synchronization validation, which tracks `VkBuffer`
ranges but not device addresses, can see the copies, index binds and
indirect arguments. Selected per device by `NGA_CLASSIC_COMMANDS=1`.

A sorted table of up to 64 GPU heaps, guarded by a sequence lock as in the
original: inserts and removals are serialized, lookups during recording on
any thread retry while a writer is active.
*/
struct BufferRecord
{
    ulong base;
    ulong size;
    VkBuffer buffer;
}

/// ditto
struct BufferAddressMap
{
    nothrow @nogc:
    BufferRecord[64] records;
    uint[64] indices; /// Slots, sorted by base address.
    shared ulong sequence;
    uint count;
    ulong occupied;

    private ulong beginUpdate() @system
    {
        import core.atomic : atomicFence, atomicLoad, cas, MemoryOrder;
        for (;;)
        {
            ulong previous = atomicLoad!(MemoryOrder.raw)(sequence);
            if (!(previous & 1) && cas(&sequence, previous, previous + 1))
            {
                atomicFence();
                return previous;
            }
        }
    }

    private void endUpdate(ulong previous) @system
    {
        import core.atomic : atomicStore, MemoryOrder;
        atomicStore!(MemoryOrder.rel)(sequence, previous + 2);
    }

    BufferRecord* insert(ulong base, ulong size, VkBuffer buffer) @system
    {
        import core.bitop : bsf;
        const previous = beginUpdate();
        assert(occupied != ~0UL, "the validation twin's address map holds at most 64 GPU heaps");
        const uint slot = bsf(~occupied);
        occupied |= 1UL << slot;
        records[slot] = BufferRecord(base, size, buffer);
        uint index = count++;
        while (index && records[indices[index - 1]].base > base)
        {
            indices[index] = indices[index - 1];
            --index;
        }
        indices[index] = slot;
        endUpdate(previous);
        return &records[slot];
    }

    void remove(BufferRecord* record) @system
    {
        const previous = beginUpdate();
        uint index = 0;
        while (index < count && &records[indices[index]] != record) ++index;
        assert(index < count);
        for (; index + 1 < count; ++index) indices[index] = indices[index + 1];
        --count;
        occupied &= ~(1UL << (record - records.ptr));
        endUpdate(previous);
    }

    /// The `VkBuffer` holding `range` and the offset of `range.gpu` in it.
    /// The whole range must lie in one heap, as the API requires of every
    /// command range.
    VkBuffer resolve(GpuRange range, out ulong offset) const @system
    {
        import core.atomic : atomicFence, atomicLoad, MemoryOrder;
        const ulong address = cast(ulong) range.gpu;
        for (;;)
        {
            const previous = atomicLoad!(MemoryOrder.acq)(sequence);
            if (previous & 1) continue;
            uint first = 0, last = count;
            while (first < last)
            {
                const middle = first + (last - first) / 2;
                if (records[indices[middle]].base <= address) first = middle + 1;
                else last = middle;
            }
            ulong base, size;
            VkBuffer buffer = null;
            if (first)
            {
                const record = &records[indices[first - 1]];
                base = record.base;
                size = record.size;
                buffer = cast(VkBuffer) record.buffer;
            }
            atomicFence();
            if (atomicLoad!(MemoryOrder.raw)(sequence) != previous) continue;
            assert(buffer && address - base + range.size <= size,
                "an address-command range must lie inside one GPU heap");
            offset = address - base;
            return buffer;
        }
    }
}

struct TextureDescriptorHeapState
{
    DeviceState* state;
    GpuHeap storage;
    ubyte* descriptors;
    uint capacity;
    // P4a's heap emulation (`nga.vulkan.emulation`): the first slot of this
    // heap's range in the global set, and the view each slot holds.
    uint base;
    EmulatedView** views;
}

struct SamplerDescriptorHeapState
{
    DeviceState* state;
    GpuHeap storage;
    ubyte* descriptors;
    uint capacity;
    // P4a's heap emulation: the first slot and each slot's cached sampler.
    uint base;
    VkSampler* samplers;
}

/// P4a: a `VkImageView` shared by the texture-heap slots copies duplicated.
struct EmulatedView
{
    VkImageView view;
    uint references;
    bool storage; /// Which binding the slots holding it live in.
}

/// P4a: one cached `VkSampler` per distinct `SamplerDesc`.
struct SamplerCacheEntry
{
    SamplerDesc desc;
    VkSampler sampler;
}

/// P4a: first-fit ranges of a descriptor binding's slots.
struct SlotAllocator
{
    nothrow @nogc:
    static struct Range { uint first; uint count; }
    Range* ranges; /// Free ranges, sorted by `first`, never adjacent.
    uint count;
    uint capacity;

    void reset(uint total) @system
    {
        dispose();
        capacity = 8;
        ranges = cast(Range*) calloc(capacity, Range.sizeof);
        ranges[0] = Range(0, total);
        count = 1;
    }

    void dispose() @system
    {
        free(ranges);
        ranges = null;
        count = capacity = 0;
    }

    bool allocate(uint size, out uint first) @system
    {
        import core.stdc.string : memmove;
        foreach (i; 0 .. count)
        {
            if (ranges[i].count < size) continue;
            first = ranges[i].first;
            ranges[i].first += size;
            ranges[i].count -= size;
            if (ranges[i].count == 0)
            {
                memmove(ranges + i, ranges + i + 1, (count - i - 1) * Range.sizeof);
                --count;
            }
            return true;
        }
        return false;
    }

    void deallocate(uint first, uint size) @system
    {
        import core.stdc.string : memmove;
        import core.stdc.stdlib : realloc;
        uint i = 0;
        while (i < count && ranges[i].first < first) ++i;
        const bool joinsPrevious = i > 0 && ranges[i - 1].first + ranges[i - 1].count == first;
        const bool joinsNext = i < count && first + size == ranges[i].first;
        if (joinsPrevious && joinsNext)
        {
            ranges[i - 1].count += size + ranges[i].count;
            memmove(ranges + i, ranges + i + 1, (count - i - 1) * Range.sizeof);
            --count;
        }
        else if (joinsPrevious)
            ranges[i - 1].count += size;
        else if (joinsNext)
        {
            ranges[i].first = first;
            ranges[i].count += size;
        }
        else
        {
            if (count == capacity)
            {
                capacity *= 2;
                ranges = cast(Range*) realloc(ranges, capacity * Range.sizeof);
            }
            memmove(ranges + i + 1, ranges + i, (count - i) * Range.sizeof);
            ranges[i] = Range(first, size);
            ++count;
        }
    }
}

/**
P4a: the descriptor-indexing state of a device whose heaps are emulated
(`nga.vulkan.emulation`): one global set, the pipeline layout every PSO
shares, the slot ranges handed out to heaps and the sampler cache.
*/
struct HeapEmulation
{
    VkDescriptorSetLayout setLayout;
    VkPipelineLayout pipelineLayout;
    VkDescriptorPool pool;
    VkDescriptorSet set;
    uint textureCapacity;
    uint samplerCapacity;
    SlotAllocator textureSlots;
    SlotAllocator samplerSlots;
    SamplerCacheEntry* samplers;
    uint samplerCount;
    uint samplerCacheCapacity;
    ulong liveViews;
    shared bool locked;
}

struct TextureHeapOwnerState
{
    DeviceState* state;
    VkDeviceMemory memory = null;
}

struct TimelineSemaphoreState
{
    DeviceState* state;
    VkSemaphore semaphore = null;
}

struct CommandBufferState
{
    DeviceState* state;
    CommandBufferState* next;
    VkCommandPool commandPool = null;
    VkCommandBuffer commandBuffer = null;
    VkQueryPool timestampPool = null;
    ulong** timestampDestinations;
    ulong* timestampResults;
    uint timestampCount;
    bool submitted;
}

struct CommandPoolState
{
    DeviceState* state;
    VkCommandPool commandPool = null;
    bool graphics; /// P4a: whether its queue binds the emulated heaps for graphics too.
    CommandBufferState* first;
    CommandBufferState* last;
    CommandBufferState* nextBuffer;
    bool timestamps;
}

struct QueueState
{
    VkQueue queue = null;
    uint familyIndex;
    bool timestamps;
    VkCommandBufferSubmitInfo* commandSubmitInfos;
    size_t commandSubmitCapacity;
    VkSemaphoreSubmitInfo* waitSubmitInfos;
    size_t waitSubmitCapacity;
}

struct TextureState
{
    DeviceState* state;
    VkImage image = null;
    uint width;
    uint height;
    uint depth;
    uint layerCount;
    TextureType type = TextureType.twoD;
    Format format = Format.rgba8Unorm;
}

struct RenderViewState
{
    DeviceState* state;
    VkImageView view = null;
    uint width;
    uint height;
}

struct PSOState
{
    DeviceState* state;
    VkPipeline pso = null;
    VkPipelineBindPoint bindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
}

/// `struct Device` (L680–L854), headless.
struct DeviceState
{
    nothrow @nogc:
    VkInstance instance = null;
    VkDebugUtilsMessengerEXT debugMessenger = null;
    PFN_vkDestroyDebugUtilsMessengerEXT destroyDebugMessenger;
    VkPhysicalDevice physicalDevice = null;
    VkDevice device = null;
    QueueState* queues;
    uint queueCount;
    uint[queueTypeCount] queueFamilies;
    uint queueFamilyCount;
    uint timestampQueryCount;
    VkPhysicalDeviceMemoryProperties memoryProperties;
    VkPhysicalDeviceProperties physicalProperties;
    VkPhysicalDeviceDescriptorHeapPropertiesEXT heapProperties = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_HEAP_PROPERTIES_EXT };
    ulong maxTimelineValueDifference;
    ulong textureHeapAlignment = 16;
    uint textureMemoryType = VK_MAX_MEMORY_TYPES;
    DeviceFunctions fn;
    DeviceCaps caps;
    VkFormatFeatureFlags2[formatCount] formatFeatures;
    bool textureCompressionEtc2;
    /// The validation twin: non-null when `NGA_CLASSIC_COMMANDS=1` lowers
    /// address commands to classic buffer commands.
    BufferAddressMap* bufferMap;
    bool unifiedImageLayouts; /// P3: whether the feature was enabled.
    /// P4a: non-null when `NGA_HEAP_EMULATION=1` emulates the descriptor
    /// heaps with one descriptor-indexing set (`nga.vulkan.emulation`).
    HeapEmulation* emulation;
    bool meshShader; /// P4a: whether `VK_EXT_mesh_shader` was enabled.
    bool descriptorHeap; /// P4a: whether `VK_EXT_descriptor_heap` was enabled.

    // P6: presentation, as `DeviceDesc.presentation` enabled it.
    bool presentation;            /// `VK_KHR_swapchain` is enabled
    bool surfaceCapabilities2;    /// `VK_KHR_get_surface_capabilities2` (instance)
    bool surfaceMaintenance1;     /// `VK_KHR_surface_maintenance1` or the EXT (instance)
    bool swapchainMaintenance1;   /// `VK_KHR_swapchain_maintenance1` or the EXT, and its feature
    bool presentId;               /// `VK_KHR_present_id` and its feature
    bool presentWait;             /// `VK_KHR_present_wait` and its feature
    bool presentId2;              /// `VK_KHR_present_id2` and its feature
    bool presentWait2;            /// `VK_KHR_present_wait2` and its feature

    // P6: device loss. `lost` is sticky: once any call has seen
    // `VK_ERROR_DEVICE_LOST` (or an injected loss), every call that can report
    // loss reports it, without asking the driver.
    shared bool lost;
    ulong generation; /// this device's number among every device made in the process, from 1
    /// P6, debug hook: the submit (counted from 1) that is reported lost
    /// instead of reaching the driver; 0 for none.
    ulong injectLossAtSubmit;
    /// P6, debug hook: that submit reaches the driver, succeeds, and the
    /// device is lost after it (a loss while its work runs).
    bool injectLossAfterSubmit;
    /// P6, debug hook: how many of the next `waitIdle` calls fail.
    uint injectWaitIdleFailures;
    ulong submits; /// submissions so far, for the hook

    VkSharingMode sharingMode() const @safe pure
        => queueFamilyCount > 1 ? VK_SHARING_MODE_CONCURRENT : VK_SHARING_MODE_EXCLUSIVE;

    /// `Device::find_memory_type` (L722–L761).
    bool findMemoryType(uint bits, VkMemoryPropertyFlags required, VkMemoryPropertyFlags preferred,
        VkDeviceSize minimumHeapSize, ref uint output, VkMemoryPropertyFlags avoided = 0) const @safe pure
    {
        import core.bitop : popcnt;

        bool hasBest = false;
        bool bestIsAvoided = false;
        uint best = 0;
        uint bestScore = 0;
        VkDeviceSize bestHeapSize = 0;
        foreach (uint i; 0 .. memoryProperties.memoryTypeCount)
        {
            if ((bits & (1u << i)) == 0)
                continue;
            const VkMemoryPropertyFlags flags = memoryProperties.memoryTypes[i].propertyFlags;
            if ((flags & required) != required)
                continue;
            if (!isUsableMemoryType(memoryProperties, i))
                continue;
            const heap = memoryProperties.memoryHeaps[memoryProperties.memoryTypes[i].heapIndex];
            if (heap.size < minimumHeapSize)
                continue;
            const bool isAvoided = (flags & avoided) != 0;
            const uint score = popcnt(flags & preferred);
            if (!hasBest || (bestIsAvoided && !isAvoided) ||
                (bestIsAvoided == isAvoided &&
                    (score > bestScore || (score == bestScore && heap.size > bestHeapSize))))
            {
                best = i;
                hasBest = true;
                bestIsAvoided = isAvoided;
                bestScore = score;
                bestHeapSize = heap.size;
            }
        }
        if (!hasBest)
            return false;
        output = best;
        return true;
    }

    /// `Device::create_backing_buffer` (L763–L839).
    bool createBackingBuffer(ref BackingBuffer output, VkDeviceSize size, VkBufferUsageFlags usage,
        VkMemoryPropertyFlags required, VkMemoryPropertyFlags preferred,
        VkMemoryPropertyFlags avoided = 0) @system
    {
        output = BackingBuffer.init;
        BackingBuffer result;
        VkBufferCreateInfo bufferInfo = {
            sType: VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
            size: size,
            usage: usage,
            sharingMode: sharingMode(),
            queueFamilyIndexCount: queueFamilyCount,
            pQueueFamilyIndices: queueFamilies.ptr,
        };
        if (errorFromVk(vk.createBuffer(device, &bufferInfo, null, &result.buffer), "vkCreateBuffer", size) != GpuError.none)
            return false;

        VkMemoryRequirements requirements;
        vk.getBufferMemoryRequirements(device, result.buffer, &requirements);
        uint memoryType = 0;
        const bool hasMemoryType = findMemoryType(requirements.memoryTypeBits, required, preferred,
            requirements.size, memoryType, avoided);
        if (!hasMemoryType)
        {
            if (errorCallback)
            {
                char[256] message = void;
                snprintf(message.ptr, message.length, "No compatible %s GPU memory heap can hold %.2f MiB.",
                    (required & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) ? "CPU-visible".ptr : "device-local".ptr,
                    cast(double) requirements.size / (1024.0 * 1024.0));
                errorCallback(message.ptr, false);
            }
            vk.destroyBuffer(device, result.buffer, null);
            return false;
        }

        VkMemoryAllocateFlagsInfo flagsInfo = {
            sType: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO,
            flags: VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT,
        };
        VkMemoryAllocateInfo allocateInfo = {
            sType: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            pNext: &flagsInfo,
            allocationSize: requirements.size,
            memoryTypeIndex: memoryType,
        };
        const(char)* operation = (required & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)
            ? "vkAllocateMemory (CPU-visible GPU heap)" : "vkAllocateMemory (GPU-only heap)";
        if (errorFromVk(vk.allocateMemory(device, &allocateInfo, null, &result.memory), operation, requirements.size) != GpuError.none)
        {
            vk.destroyBuffer(device, result.buffer, null);
            return false;
        }
        if (errorFromVk(vk.bindBufferMemory(device, result.buffer, result.memory, 0), "vkBindBufferMemory", requirements.size) != GpuError.none)
        {
            vk.destroyBuffer(device, result.buffer, null);
            vk.freeMemory(device, result.memory, null);
            return false;
        }
        if ((required & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) != 0)
        {
            if (errorFromVk(vk.mapMemory(device, result.memory, 0, VK_WHOLE_SIZE, 0, &result.mapped), "vkMapMemory", requirements.size) != GpuError.none)
            {
                vk.destroyBuffer(device, result.buffer, null);
                vk.freeMemory(device, result.memory, null);
                return false;
            }
        }
        VkBufferDeviceAddressInfo addressInfo = {
            sType: VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO,
            buffer: result.buffer,
        };
        result.address = vk.getBufferDeviceAddress(device, &addressInfo);
        output = result;
        return true;
    }

    /// `Device::allocate_gpu_heap` (L1249–L1287).
    GpuHeap allocateGpuHeap(VkDeviceSize size, MemoryType memory) @system
    {
        VkMemoryPropertyFlags required = 0;
        VkMemoryPropertyFlags preferred = 0;
        VkMemoryPropertyFlags avoided = 0;
        switch (memory)
        {
        case MemoryType.cpuVisible:
            required = cpuVisibleMemoryProperties;
            break;
        case MemoryType.gpuOnly:
            required = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
            avoided = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
            break;
        case MemoryType.readback:
            required = cpuVisibleMemoryProperties;
            preferred = VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
            break;
        default:
            assert(false, "create_gpu_heap received an invalid memory type");
        }

        auto heap = make(GpuHeapOwnerState(&this));
        if (!createBackingBuffer(heap.backing, size, universalBufferUsage, required, preferred, avoided))
        {
            unmake(heap);
            return GpuHeap.init;
        }
        if (bufferMap) heap.record = bufferMap.insert(heap.backing.address, size, heap.backing.buffer);
        return GpuHeap(
            GpuCpuRange!ubyte(cast(ubyte*) heap.backing.mapped, cast(ubyte*) heap.backing.address, size),
            cast(const(GpuHeapOwner)*) heap);
    }

    /// `Device::allocate_descriptor_heap` (L1289–L1322).
    GpuHeap allocateDescriptorHeap(VkDeviceSize size, DescriptorHeapType type) @system
    {
        const VkDeviceSize resourceAlignment = heapProperties.imageDescriptorAlignment > heapProperties.bufferDescriptorAlignment
            ? heapProperties.imageDescriptorAlignment : heapProperties.bufferDescriptorAlignment;
        const VkDeviceSize reservedAlignment = type == DescriptorHeapType.texture
            ? resourceAlignment : heapProperties.samplerDescriptorAlignment;
        const VkDeviceSize heapAlignment = type == DescriptorHeapType.texture
            ? heapProperties.resourceHeapAlignment : heapProperties.samplerHeapAlignment;
        const VkDeviceSize reservedSize = type == DescriptorHeapType.texture
            ? heapProperties.minResourceHeapReservedRange : heapProperties.minSamplerHeapReservedRange;

        const VkDeviceSize reservedOffset = alignUp(size, reservedAlignment);
        const VkDeviceSize bindSize = reservedOffset + reservedSize;
        const VkDeviceSize allocationAlignment = heapAlignment > gpuAllocationAlignment ? heapAlignment : gpuAllocationAlignment;
        const VkDeviceSize alignmentPadding = allocationAlignment - 1;
        const VkDeviceSize backingSize = bindSize + alignmentPadding;

        auto heap = make(GpuHeapOwnerState(&this));
        if (!createBackingBuffer(heap.backing, backingSize, universalBufferUsage | VK_BUFFER_USAGE_DESCRIPTOR_HEAP_BIT_EXT,
                cpuVisibleMemoryProperties, 0))
        {
            unmake(heap);
            return GpuHeap.init;
        }
        const VkDeviceAddress gpuAddress = alignUp(heap.backing.address, allocationAlignment);
        const VkDeviceSize allocationOffset = gpuAddress - heap.backing.address;
        return GpuHeap(
            GpuCpuRange!ubyte(cast(ubyte*) heap.backing.mapped + allocationOffset, cast(ubyte*) gpuAddress, size),
            cast(const(GpuHeapOwner)*) heap);
    }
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
