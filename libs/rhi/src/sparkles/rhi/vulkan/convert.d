/**
The API's values in Vulkan's terms.
*/
module sparkles.rhi.vulkan.convert;

import sparkles.rhi.format : Format, formatCount, getTextureFormatInfo;
import sparkles.rhi.stages : Access, BarrierScope, Stage;
import sparkles.rhi.types : AddressMode, BlendFactor, BlendOp, CompareOp, CullMode, Filter, StencilOp, TextureType,
    TextureUsage;
import sparkles.rhi.vulkan.flags : VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT, VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
    VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT, VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
    VK_ACCESS_2_HOST_READ_BIT, VK_ACCESS_2_INDEX_READ_BIT, VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT,
    VK_ACCESS_2_RESOURCE_HEAP_READ_BIT_EXT, VK_ACCESS_2_SAMPLER_HEAP_READ_BIT_EXT,
    VK_ACCESS_2_SHADER_SAMPLED_READ_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT,
    VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT, VK_ACCESS_2_TRANSFER_READ_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
    VK_ACCESS_2_UNIFORM_READ_BIT, VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT,
    VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT, VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT,
    VK_FORMAT_FEATURE_2_STORAGE_IMAGE_BIT, VK_FORMAT_FEATURE_2_STORAGE_READ_WITHOUT_FORMAT_BIT,
    VK_FORMAT_FEATURE_2_STORAGE_WRITE_WITHOUT_FORMAT_BIT, VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT,
    VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT, VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT, VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
    VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT,
    VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT, VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
    VK_PIPELINE_STAGE_2_HOST_BIT, VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT,
    VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT, VK_PIPELINE_STAGE_2_MESH_SHADER_BIT_EXT,
    VK_PIPELINE_STAGE_2_TASK_SHADER_BIT_EXT, VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @safe pure nothrow @nogc:

private immutable VkFormat[formatCount] vkFormats = [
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
];

static foreach (f; 0 .. formatCount)
    static assert(vkFormats[f] != VK_FORMAT_UNDEFINED, "vkFormats misses a Format member");

/// A concrete format.
VkFormat toVk(Format format) => vkFormats[format];

/// The dimensionality of an image of `type`.
VkImageType toVk(TextureType type)
{
    final switch (type)
    {
    case TextureType.oneD:
        return VK_IMAGE_TYPE_1D;
    case TextureType.threeD:
        return VK_IMAGE_TYPE_3D;
    case TextureType.twoD, TextureType.cube, TextureType.twoDArray, TextureType.cubeArray:
        return VK_IMAGE_TYPE_2D;
    }
}

/// The view of all of a texture of `type`.
VkImageViewType toVkView(TextureType type)
{
    final switch (type)
    {
    case TextureType.oneD:
        return VK_IMAGE_VIEW_TYPE_1D;
    case TextureType.twoD:
        return VK_IMAGE_VIEW_TYPE_2D;
    case TextureType.threeD:
        return VK_IMAGE_VIEW_TYPE_3D;
    case TextureType.cube:
        return VK_IMAGE_VIEW_TYPE_CUBE;
    case TextureType.twoDArray:
        return VK_IMAGE_VIEW_TYPE_2D_ARRAY;
    case TextureType.cubeArray:
        return VK_IMAGE_VIEW_TYPE_CUBE_ARRAY;
    }
}

/// How texels are weighed.
VkFilter toVk(Filter filter) => filter == Filter.linear ? VK_FILTER_LINEAR : VK_FILTER_NEAREST;

/// What a sampler reads past a texture's edge.
VkSamplerAddressMode toVk(AddressMode mode)
{
    final switch (mode)
    {
    case AddressMode.repeat:
        return VK_SAMPLER_ADDRESS_MODE_REPEAT;
    case AddressMode.mirroredRepeat:
        return VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT;
    case AddressMode.clampToEdge:
        return VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    }
}

/// A comparison.
VkCompareOp toVk(CompareOp op)
{
    final switch (op)
    {
    case CompareOp.never:
        return VK_COMPARE_OP_NEVER;
    case CompareOp.less:
        return VK_COMPARE_OP_LESS;
    case CompareOp.equal:
        return VK_COMPARE_OP_EQUAL;
    case CompareOp.lessEqual:
        return VK_COMPARE_OP_LESS_OR_EQUAL;
    case CompareOp.greater:
        return VK_COMPARE_OP_GREATER;
    case CompareOp.notEqual:
        return VK_COMPARE_OP_NOT_EQUAL;
    case CompareOp.greaterEqual:
        return VK_COMPARE_OP_GREATER_OR_EQUAL;
    case CompareOp.always:
        return VK_COMPARE_OP_ALWAYS;
    }
}

/// The side that culling a winding removes, where the front is
/// counter-clockwise.
VkCullModeFlags toVk(CullMode cull)
{
    final switch (cull)
    {
    case CullMode.none:
        return VK_CULL_MODE_NONE;
    case CullMode.clockwise:
        return VK_CULL_MODE_BACK_BIT;
    case CullMode.counterClockwise:
        return VK_CULL_MODE_FRONT_BIT;
    }
}

/// What a blend multiplies by.
VkBlendFactor toVk(BlendFactor factor)
{
    final switch (factor)
    {
    case BlendFactor.zero:
        return VK_BLEND_FACTOR_ZERO;
    case BlendFactor.one:
        return VK_BLEND_FACTOR_ONE;
    case BlendFactor.sourceColor:
        return VK_BLEND_FACTOR_SRC_COLOR;
    case BlendFactor.oneMinusSourceColor:
        return VK_BLEND_FACTOR_ONE_MINUS_SRC_COLOR;
    case BlendFactor.destinationColor:
        return VK_BLEND_FACTOR_DST_COLOR;
    case BlendFactor.oneMinusDestinationColor:
        return VK_BLEND_FACTOR_ONE_MINUS_DST_COLOR;
    case BlendFactor.sourceAlpha:
        return VK_BLEND_FACTOR_SRC_ALPHA;
    case BlendFactor.oneMinusSourceAlpha:
        return VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    case BlendFactor.destinationAlpha:
        return VK_BLEND_FACTOR_DST_ALPHA;
    case BlendFactor.oneMinusDestinationAlpha:
        return VK_BLEND_FACTOR_ONE_MINUS_DST_ALPHA;
    case BlendFactor.sourceAlphaSaturate:
        return VK_BLEND_FACTOR_SRC_ALPHA_SATURATE;
    case BlendFactor.constantColor:
        return VK_BLEND_FACTOR_CONSTANT_COLOR;
    case BlendFactor.oneMinusConstantColor:
        return VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR;
    case BlendFactor.constantAlpha:
        return VK_BLEND_FACTOR_CONSTANT_ALPHA;
    case BlendFactor.oneMinusConstantAlpha:
        return VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA;
    }
}

/// How a blend joins its products.
VkBlendOp toVk(BlendOp op)
{
    final switch (op)
    {
    case BlendOp.add:
        return VK_BLEND_OP_ADD;
    case BlendOp.subtract:
        return VK_BLEND_OP_SUBTRACT;
    case BlendOp.reverseSubtract:
        return VK_BLEND_OP_REVERSE_SUBTRACT;
    case BlendOp.minimum:
        return VK_BLEND_OP_MIN;
    case BlendOp.maximum:
        return VK_BLEND_OP_MAX;
    }
}

/// What a stencil test does to the stored value.
VkStencilOp toVk(StencilOp op)
{
    final switch (op)
    {
    case StencilOp.keep:
        return VK_STENCIL_OP_KEEP;
    case StencilOp.zero:
        return VK_STENCIL_OP_ZERO;
    case StencilOp.replace:
        return VK_STENCIL_OP_REPLACE;
    case StencilOp.incrementClamp:
        return VK_STENCIL_OP_INCREMENT_AND_CLAMP;
    case StencilOp.decrementClamp:
        return VK_STENCIL_OP_DECREMENT_AND_CLAMP;
    case StencilOp.invert:
        return VK_STENCIL_OP_INVERT;
    case StencilOp.incrementWrap:
        return VK_STENCIL_OP_INCREMENT_AND_WRAP;
    case StencilOp.decrementWrap:
        return VK_STENCIL_OP_DECREMENT_AND_WRAP;
    }
}

/// An image's usage.
VkImageUsageFlags toVk(TextureUsage usage)
{
    VkImageUsageFlags flags;
    if (usage & TextureUsage.sampled)
        flags |= VK_IMAGE_USAGE_SAMPLED_BIT;
    if (usage & TextureUsage.storage)
        flags |= VK_IMAGE_USAGE_STORAGE_BIT;
    if (usage & TextureUsage.colorAttachment)
        flags |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    if (usage & TextureUsage.depthStencilAttachment)
        flags |= VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
    if (usage & TextureUsage.transferSource)
        flags |= VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    if (usage & TextureUsage.transferDestination)
        flags |= VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    return flags;
}

/// The aspects of a format.
VkImageAspectFlags aspectsOf(Format format)
{
    const info = getTextureFormatInfo(format);
    if (!info.depth && !info.stencil)
        return VK_IMAGE_ASPECT_COLOR_BIT;
    return (info.depth ? VK_IMAGE_ASPECT_DEPTH_BIT : 0) | (info.stencil ? VK_IMAGE_ASPECT_STENCIL_BIT : 0);
}

/// The format features a storage use needs: a slot, not the shader, gives the
/// format (RHB1).
enum ulong storageFeatures = VK_FORMAT_FEATURE_2_STORAGE_IMAGE_BIT
    | VK_FORMAT_FEATURE_2_STORAGE_READ_WITHOUT_FORMAT_BIT
    | VK_FORMAT_FEATURE_2_STORAGE_WRITE_WITHOUT_FORMAT_BIT;

/// The format features `usage` needs.
ulong neededFeatures(TextureUsage usage)
{
    ulong features;
    if (usage & TextureUsage.sampled)
        features |= VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT;
    if (usage & TextureUsage.storage)
        features |= storageFeatures;
    if (usage & TextureUsage.colorAttachment)
        features |= VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT;
    if (usage & TextureUsage.depthStencilAttachment)
        features |= VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT;
    if (usage & TextureUsage.transferSource)
        features |= VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT;
    if (usage & TextureUsage.transferDestination)
        features |= VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT;
    return features;
}

/// Whether a texture of `image`'s format may have views of `view`'s.
bool viewable(Format image, Format view)
{
    if (image == view)
        return true;
    const a = getTextureFormatInfo(image), b = getTextureFormatInfo(view);
    if (a.depth || a.stencil || b.depth || b.stencil)
        return false;
    if (a.blockExtent.x == 1 && b.blockExtent.x == 1)
        return a.bytesPerBlock == b.bytesPerBlock;
    // Compressed formats go by family: each member names its partner.
    static Format partner(Format f)
    {
        switch (f) with (Format)
        {
        case astc4x4Unorm: return astc4x4Srgb;
        case astc4x4Srgb: return astc4x4Unorm;
        case bc3Unorm: return bc3Srgb;
        case bc3Srgb: return bc3Unorm;
        case bc6hUfloat: return bc6hSfloat;
        case bc6hSfloat: return bc6hUfloat;
        case bc7Unorm: return bc7Srgb;
        case bc7Srgb: return bc7Unorm;
        default: return undefined;
        }
    }

    return partner(image) == view;
}

/// An effective scope's stages. A barrier that named `allCommands` keeps
/// Vulkan's own stage for it, which the queue narrows by itself.
VkPipelineStageFlags2 stagesOf(in BarrierScope s)
{
    VkPipelineStageFlags2 flags;
    if (s.namesAll)
        flags |= VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT;
    else
    {
        if (s.stages & Stage.indirect)
            flags |= VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT;
        if (s.stages & Stage.indexInput)
            flags |= VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT;
        if (s.stages & Stage.vertex)
            flags |= VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT;
        if (s.stages & Stage.task)
            flags |= VK_PIPELINE_STAGE_2_TASK_SHADER_BIT_EXT;
        if (s.stages & Stage.mesh)
            flags |= VK_PIPELINE_STAGE_2_MESH_SHADER_BIT_EXT;
        if (s.stages & Stage.depthStencilTests)
            flags |= VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
        if (s.stages & Stage.fragment)
            flags |= VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT;
        if (s.stages & Stage.colorOutput)
            flags |= VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT;
        if (s.stages & Stage.compute)
            flags |= VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
        // Blits and clears too, not copies alone (RHB2).
        if (s.stages & Stage.transfer)
            flags |= VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT;
    }
    if (s.stages & Stage.host)
        flags |= VK_PIPELINE_STAGE_2_HOST_BIT;
    return flags;
}

/// An effective scope's access kinds.
VkAccessFlags2 accessesOf(in BarrierScope s)
{
    VkAccessFlags2 flags;
    if (s.accesses & Access.transferRead)
        flags |= VK_ACCESS_2_TRANSFER_READ_BIT;
    if (s.accesses & Access.transferWrite)
        flags |= VK_ACCESS_2_TRANSFER_WRITE_BIT;
    if (s.accesses & Access.shaderRead)
        flags |= VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_SAMPLED_READ_BIT
            | VK_ACCESS_2_UNIFORM_READ_BIT;
    if (s.accesses & Access.shaderWrite)
        flags |= VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
    if (s.accesses & Access.colorRead)
        flags |= VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT;
    if (s.accesses & Access.colorWrite)
        flags |= VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT;
    if (s.accesses & Access.depthStencilRead)
        flags |= VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT;
    if (s.accesses & Access.depthStencilWrite)
        flags |= VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT;
    if (s.accesses & Access.indirectRead)
        flags |= VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT;
    if (s.accesses & Access.indexRead)
        flags |= VK_ACCESS_2_INDEX_READ_BIT;
    if (s.accesses & Access.hostRead)
        flags |= VK_ACCESS_2_HOST_READ_BIT;
    if (s.accesses & Access.descriptorRead)
        flags |= VK_ACCESS_2_SAMPLER_HEAP_READ_BIT_EXT | VK_ACCESS_2_RESOURCE_HEAP_READ_BIT_EXT;
    return flags;
}

/// The lowering keeps what a queue offers and nothing else (RHB2, section 3).
@("rhi.vulkan.convert.stagesOf")
@safe pure nothrow @nogc unittest
{
    import sparkles.rhi.stages : BarrierSide, effectiveScope, offeredStages, QueueKind;

    const compute = offeredStages(QueueKind.computeOnly, meshShading: true);
    const s = effectiveScope(Stage.transfer | Stage.fragment,
        Access.transferWrite | Access.shaderRead, compute, BarrierSide.before);
    // `enum`: the header's constants are variables to an assert's message.
    enum ulong transfer = VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT, write = VK_ACCESS_2_TRANSFER_WRITE_BIT,
        everything = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT | VK_PIPELINE_STAGE_2_HOST_BIT, hostRead = VK_ACCESS_2_HOST_READ_BIT;
    assert(stagesOf(s) == transfer);
    assert(accessesOf(s) == write);
    const all = effectiveScope(Stage.allCommands | Stage.host, Access.hostRead, compute, BarrierSide.after);
    assert(stagesOf(all) == everything);
    assert(accessesOf(all) == hostRead);
}

version (unittest)
{
    import std.traits : EnumMembers;

    /// What each stage lowers to, in `vulkan.h`'s numbers, written from RHB2 and
    /// section 3 of the commands' page, and not from `stagesOf`.
    private ulong nativeStage(Stage stage)
    {
        final switch (stage)
        {
        case Stage.none:
            return 0;
        case Stage.indirect:
            return 0x2; // DRAW_INDIRECT, which a dispatch's arguments are read in too
        case Stage.indexInput:
            return 0x10_0000_0000; // INDEX_INPUT
        case Stage.vertex:
            return 0x8; // VERTEX_SHADER
        case Stage.task:
            return 0x8_0000; // TASK_SHADER_EXT
        case Stage.mesh:
            return 0x10_0000; // MESH_SHADER_EXT
        case Stage.depthStencilTests:
            return 0x100 | 0x200; // EARLY_ and LATE_FRAGMENT_TESTS: it is both
        case Stage.fragment:
            return 0x80; // FRAGMENT_SHADER
        case Stage.colorOutput:
            return 0x400; // COLOR_ATTACHMENT_OUTPUT
        case Stage.compute:
            return 0x800; // COMPUTE_SHADER
        case Stage.transfer:
            return 0x1000; // ALL_TRANSFER: copies, blits and clears
        case Stage.host:
            return 0x4000; // HOST
        case Stage.allCommands:
            return 0x1_0000; // ALL_COMMANDS
        }
    }

    /// ditto: each access kind
    private ulong nativeAccess(Access access)
    {
        final switch (access)
        {
        case Access.none:
            return 0;
        case Access.transferRead:
            return 0x800; // TRANSFER_READ
        case Access.transferWrite:
            return 0x1000; // TRANSFER_WRITE
        case Access.shaderRead:
            return 0x2_0000_0000 | 0x1_0000_0000 | 0x8; // SHADER_STORAGE_, SHADER_SAMPLED_ and UNIFORM_READ
        case Access.shaderWrite:
            return 0x4_0000_0000; // SHADER_STORAGE_WRITE
        case Access.colorRead:
            return 0x80; // COLOR_ATTACHMENT_READ
        case Access.colorWrite:
            return 0x100; // COLOR_ATTACHMENT_WRITE
        case Access.depthStencilRead:
            return 0x200; // DEPTH_STENCIL_ATTACHMENT_READ
        case Access.depthStencilWrite:
            return 0x400; // DEPTH_STENCIL_ATTACHMENT_WRITE
        case Access.indirectRead:
            return 0x1; // INDIRECT_COMMAND_READ
        case Access.indexRead:
            return 0x2; // INDEX_READ
        case Access.hostRead:
            return 0x2000; // HOST_READ
        case Access.descriptorRead:
            return 1UL << 57 | 1UL << 58; // SAMPLER_HEAP_READ_EXT and RESOURCE_HEAP_READ_EXT
        }
    }
}

/// Each stage and each access kind lowers to its own bits and to no other, alone
/// and beside every other one. Neither the layers nor the hazard model can say so:
/// the one sees a legal barrier, and the other what the API was given.
@("rhi.vulkan.convert.everyStageAndAccess")
@safe pure nothrow @nogc unittest
{
    static BarrierScope named(Stage stages)
        => BarrierScope(stages & ~Stage.allCommands, Access.none, (stages & Stage.allCommands) != 0);

    static immutable Stage[] stages = [EnumMembers!Stage];
    static immutable Access[] accesses = [EnumMembers!Access];
    foreach (a; stages)
        foreach (b; stages)
        {
            // Vulkan's own stage for all of them stands for each, but the host.
            const all = ((a | b) & Stage.allCommands) != 0;
            const bits = all ? nativeStage(Stage.allCommands) | nativeStage((a | b) & Stage.host)
                : nativeStage(a) | nativeStage(b);
            assert(stagesOf(named(a | b)) == bits);
        }
    foreach (a; accesses)
        foreach (b; accesses)
            assert(accessesOf(BarrierScope(Stage.none, a | b)) == (nativeAccess(a) | nativeAccess(b)));
}
