/**
Pipelines, and depth and stencil states
($(LINK2 ../../../../../docs/specs/rhi/pipelines.md, pipelines), RHP1 to RHP7
and RHP11).

A pipeline has no layout. Its shaders reach textures and samplers through the
descriptor heaps, and their root, the block at set 0 and binding 0, is mapped to
the address each draw pushes.
*/
module sparkles.rhi.vulkan.pipelines;

import core.stdc.string : memcpy;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.format : Format, getTextureFormatInfo;
import sparkles.rhi.host : make, makeArray, Pinned, unmake, unmakeArray;
import sparkles.rhi.spirv : boundOf, ExecutionModel, hasWorkgroups, inspect;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.convert : toVk;
import sparkles.rhi.vulkan.flags : VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

/// The most colour targets of a raster PSO and of a render pass.
enum size_t maxColorTargets = 8;

// ---------------------------------------------------------------------------
// Shader stages

/// Where the root comes from, whether the block that reads it is a uniform or a
/// read-only storage block (RHP2).
private VkDescriptorSetAndBindingMappingEXT rootMapping()
{
    auto mapping = vkInfo(VkDescriptorSetAndBindingMappingEXT(bindingCount: 1,
        resourceMask: VK_SPIRV_RESOURCE_TYPE_UNIFORM_BUFFER_BIT_EXT
            | VK_SPIRV_RESOURCE_TYPE_READ_ONLY_STORAGE_BUFFER_BIT_EXT,
        source: VK_DESCRIPTOR_MAPPING_SOURCE_PUSH_ADDRESS_EXT));
    mapping.sourceData.pushAddressOffset = 0;
    return mapping;
}

/// A shader stage in Vulkan's terms. It points into itself, and the code and the
/// name are copies: the program's need no alignment and no terminator.
private struct StageInfo
{
@system nothrow @nogc:
    VkPipelineShaderStageCreateInfo info;
    private VkShaderModuleCreateInfo code;
    private VkShaderDescriptorSetAndBindingMappingInfoEXT mappings;
    private VkDescriptorSetAndBindingMappingEXT root;
    private uint[] words;
    private char[] name;

    @disable this(this);

    ~this()
    {
        unmakeArray(words);
        unmakeArray(name);
    }

    /// Fills it, or reports why `stage` cannot be.
    GpuError fill(ref DeviceState d, string call, string what, ExecutionModel model, VkShaderStageFlagBits bit,
        ref const ShaderStage stage)
    {
        GpuError fail(GpuError error, string why)
        {
            d.diagnostics.report(call, ": the ", what, " shader: ", why, " (", nameOf(error), ")");
            return error;
        }

        if (stage.code.length == 0 || stage.code.length % uint.sizeof != 0)
            return fail(GpuError.invalidArgument, "the binary is no SPIR-V module");
        bool a, b, c;
        words = makeArray!uint(stage.code.length / uint.sizeof, a);
        name = makeArray!char(stage.entryPoint.length + 1, b);
        if (!a || !b)
            return fail(GpuError.outOfMemory, "the host is out of memory");
        memcpy(words.ptr, stage.code.ptr, stage.code.length);
        name[0 .. stage.entryPoint.length] = stage.entryPoint;
        name[stage.entryPoint.length] = 0;
        auto defined = makeArray!ubyte(boundOf(words), c);
        if (!c)
            return fail(GpuError.outOfMemory, "the host is out of memory");
        const entry = inspect(words, stage.entryPoint, model, defined);
        unmakeArray(defined);
        if (entry.error !is null)
            return fail(GpuError.invalidArgument, entry.error);
        if (hasWorkgroups(model))
        {
            const size = entry.workgroupSize;
            if (size.x == 0 || size.y == 0 || size.z == 0)
                return fail(GpuError.invalidArgument, "the binary records no whole workgroup size");
            if (stage.workgroupSize != Uint32x3.init && stage.workgroupSize != size)
                return fail(GpuError.invalidArgument, "the stated workgroup size is not the binary's");
            if (!d.workgroups[model == ExecutionModel.compute ? 0 : model == ExecutionModel.task ? 1 : 2].holds(size))
                return fail(GpuError.unsupported, "its workgroup is larger than the device runs");
        }

        root = rootMapping;
        code = vkInfo(VkShaderModuleCreateInfo(codeSize: stage.code.length, pCode: words.ptr));
        mappings = vkInfo(VkShaderDescriptorSetAndBindingMappingInfoEXT(pNext: &code, mappingCount: 1,
            pMappings: &root));
        info = vkInfo(VkPipelineShaderStageCreateInfo(pNext: &mappings, stage: bit, pName: name.ptr));
        return GpuError.none;
    }
}

// ---------------------------------------------------------------------------
// PSOs

/// Wraps what `create` made, or null.
private Pso* wrap(ref DeviceState d, string call, string operation, bool compute, bool readsRoot,
    ref const Pinned pinned, scope VkResult delegate(VkPipeline*) nothrow @nogc create)
{
    auto state = make!PsoState();
    auto part = make!NativePso();
    if (state is null || part is null)
    {
        unmake(state);
        unmake(part);
        return hostFull!Pso(d, call);
    }
    part.part.release = &releasePso;
    if (creationError(d, create(&part.pipeline), operation))
    {
        discard(d, &part.part, pinned);
        unmake(state);
        return null;
    }
    state.device = &d;
    state.native = part;
    state.readsRoot = readsRoot;
    state.bindPoint = compute ? VK_PIPELINE_BIND_POINT_COMPUTE : VK_PIPELINE_BIND_POINT_GRAPHICS;
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return cast(Pso*) state;
}

private void releasePso(ref DeviceState d, NativePart* part)
{
    auto pso = cast(NativePso*) part;
    if (pso.pipeline !is null)
        native!"DestroyPipeline"(d, d.handle, pso.pipeline, null);
    unmake(pso);
}

void destroyPso(Pso* pso)
{
    auto state = st(pso);
    if (state is null)
        return;
    const pinned = Pinned.enter();
    state.uses.drain(); // a recording that names it may be inside (RHQ16)
    releaseNative(*state.device, &state.native.part, pinned);
    unmake(state);
}

Pso* createComputePso(Device* device, ref const ComputePsoDesc desc)
{
    enum call = "createComputePso";
    const pinned = Pinned.enter();
    auto d = st(device);
    if (isLost!"admission"(*d))
        return lostNull!Pso(*d, call);
    StageInfo stage;
    if (stage.fill(*d, call, "compute", ExecutionModel.compute, VK_SHADER_STAGE_COMPUTE_BIT, desc.compute))
        return null;
    auto flags = vkInfo(VkPipelineCreateFlags2CreateInfo(flags: VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT));
    auto info = vkInfo(VkComputePipelineCreateInfo(pNext: &flags, stage: stage.info, basePipelineIndex: -1));
    return wrap(*d, call, "vkCreateComputePipelines", true, desc.readsRoot, pinned, (VkPipeline* made)
        => native!"CreateComputePipelines"(*d, d.handle, cast(VkPipelineCache) null, 1u, &info, null, made));
}

private immutable VkDynamicState[11] dynamicStates = [
    VK_DYNAMIC_STATE_VIEWPORT_WITH_COUNT, VK_DYNAMIC_STATE_SCISSOR_WITH_COUNT,
    VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE, VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE, VK_DYNAMIC_STATE_DEPTH_COMPARE_OP,
    VK_DYNAMIC_STATE_STENCIL_TEST_ENABLE, VK_DYNAMIC_STATE_STENCIL_OP, VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK,
    VK_DYNAMIC_STATE_STENCIL_WRITE_MASK, VK_DYNAMIC_STATE_STENCIL_REFERENCE, VK_DYNAMIC_STATE_BLEND_CONSTANTS,
];

/// Why no PSO is like `desc`, and with which error; null where one may be.
private string misfit(ref const DeviceState d, ref const RasterPsoDesc desc, out GpuError error) pure
{
    const mesh = desc.mesh.code.length != 0;
    error = GpuError.unsupported;
    if ((mesh || desc.task.code.length != 0) && !d.caps.meshShading)
        return "the device has no mesh shading";
    if (desc.rasterization.depthBiasClamp != 0 && !d.caps.depthBiasClamp)
        return "the device has no depth-bias clamp";
    error = GpuError.invalidArgument;
    if (mesh == (desc.vertex.code.length != 0))
        return "a raster PSO has one vertex or one mesh shader";
    if (desc.task.code.length != 0 && !mesh)
        return "a task shader needs a mesh shader";
    if (desc.fragment.code.length == 0)
        return "a raster PSO has a fragment shader";
    if (desc.colorTargets.length > maxColorTargets)
        return "more than eight colour targets";
    foreach (ref target; desc.colorTargets)
        if (target.format == Format.undefined)
            return "a colour target without a format";
    error = GpuError.unsupported;
    foreach (ref target; desc.colorTargets)
    {
        const uses = d.caps.formatUses(target.format);
        if (!(uses & FormatUse.colorTarget))
            return "a colour target's format is none of the device's";
        if (target.blend.enabled && !(uses & FormatUse.blended))
            return "a blended target's format cannot be blended";
    }
    enum deep = FormatUse.depthTarget | FormatUse.stencilTarget;
    if (desc.depthStencilFormat != Format.undefined && !(d.caps.formatUses(desc.depthStencilFormat) & deep))
        return "the depth and stencil format is none of the device's";
    error = GpuError.none;
    return null;
}

private VkPipelineColorBlendAttachmentState toVk(ref const ColorTargetDesc target)
{
    const color = &target.blend.color, alpha = &target.blend.alpha;
    return VkPipelineColorBlendAttachmentState(blendEnable: target.blend.enabled,
        srcColorBlendFactor: toVk(color.source), dstColorBlendFactor: toVk(color.destination),
        colorBlendOp: toVk(color.operation), srcAlphaBlendFactor: toVk(alpha.source),
        dstAlphaBlendFactor: toVk(alpha.destination), alphaBlendOp: toVk(alpha.operation),
        colorWriteMask: target.writeMask & 0xf);
}

Pso* createRasterPso(Device* device, ref const RasterPsoDesc desc)
{
    enum call = "createRasterPso";
    const pinned = Pinned.enter();
    auto d = st(device);
    if (isLost!"admission"(*d))
        return lostNull!Pso(*d, call);
    GpuError error;
    if (const why = misfit(*d, desc, error))
        return refused!Pso(*d, call, error, why);
    const mesh = desc.mesh.code.length != 0;

    StageInfo[3] filled;
    uint count;
    bool add(string what, ExecutionModel model, VkShaderStageFlagBits bit, ref const ShaderStage stage)
        => stage.code.length == 0 || filled[count++].fill(*d, call, what, model, bit, stage) == GpuError.none;
    if (!add("vertex", ExecutionModel.vertex, VK_SHADER_STAGE_VERTEX_BIT, desc.vertex)
            || !add("task", ExecutionModel.task, VK_SHADER_STAGE_TASK_BIT_EXT, desc.task)
            || !add("mesh", ExecutionModel.mesh, VK_SHADER_STAGE_MESH_BIT_EXT, desc.mesh)
            || !add("fragment", ExecutionModel.fragment, VK_SHADER_STAGE_FRAGMENT_BIT, desc.fragment))
        return null;
    VkPipelineShaderStageCreateInfo[3] stages;
    foreach (i; 0 .. count)
        stages[i] = filled[i].info;

    auto vertexInput = vkInfo!VkPipelineVertexInputStateCreateInfo();
    auto assembly = vkInfo(VkPipelineInputAssemblyStateCreateInfo(topology: desc.topology == Topology.triangleStrip
        ? VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST));
    auto viewport = vkInfo!VkPipelineViewportStateCreateInfo();
    const r = &desc.rasterization;
    auto raster = vkInfo(VkPipelineRasterizationStateCreateInfo(polygonMode: VK_POLYGON_MODE_FILL,
        cullMode: toVk(r.cull),
        // Culling never changes which side is the front (RHG13).
        frontFace: VK_FRONT_FACE_COUNTER_CLOCKWISE,
        depthBiasEnable: r.depthBiasConstant != 0 || r.depthBiasSlope != 0,
        depthBiasConstantFactor: r.depthBiasConstant, depthBiasClamp: r.depthBiasClamp,
        depthBiasSlopeFactor: r.depthBiasSlope, lineWidth: 1));
    auto samples = vkInfo(VkPipelineMultisampleStateCreateInfo(rasterizationSamples: VK_SAMPLE_COUNT_1_BIT));
    auto depthStencil = vkInfo!VkPipelineDepthStencilStateCreateInfo();
    VkPipelineColorBlendAttachmentState[maxColorTargets] blends;
    VkFormat[maxColorTargets] formats;
    foreach (i, ref target; desc.colorTargets)
    {
        blends[i] = toVk(target);
        formats[i] = toVk(target.format);
    }
    auto blend = vkInfo(VkPipelineColorBlendStateCreateInfo(attachmentCount: cast(uint) desc.colorTargets.length,
        pAttachments: blends.ptr));
    auto dynamic = vkInfo(VkPipelineDynamicStateCreateInfo(dynamicStateCount: cast(uint) dynamicStates.length,
        pDynamicStates: cast(VkDynamicState*) dynamicStates.ptr));
    const depthInfo = getTextureFormatInfo(desc.depthStencilFormat);
    auto rendering = vkInfo(VkPipelineRenderingCreateInfo(colorAttachmentCount: cast(uint) desc.colorTargets.length,
        pColorAttachmentFormats: formats.ptr,
        depthAttachmentFormat: depthInfo.depth ? toVk(desc.depthStencilFormat) : VK_FORMAT_UNDEFINED,
        stencilAttachmentFormat: depthInfo.stencil ? toVk(desc.depthStencilFormat) : VK_FORMAT_UNDEFINED));
    auto flags = vkInfo(VkPipelineCreateFlags2CreateInfo(pNext: &rendering,
        flags: VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT));
    auto info = vkInfo(VkGraphicsPipelineCreateInfo(pNext: &flags, stageCount: count, pStages: stages.ptr,
        pVertexInputState: mesh ? null : &vertexInput, pInputAssemblyState: mesh ? null : &assembly,
        pViewportState: &viewport, pRasterizationState: &raster, pMultisampleState: &samples,
        pDepthStencilState: &depthStencil, pColorBlendState: &blend, pDynamicState: &dynamic, basePipelineIndex: -1));
    return wrap(*d, call, "vkCreateGraphicsPipelines", false, desc.readsRoot, pinned, (VkPipeline* made)
        => native!"CreateGraphicsPipelines"(*d, d.handle, cast(VkPipelineCache) null, 1u, &info, null, made));
}

// ---------------------------------------------------------------------------
// Depth and stencil states

/// Vulkan's is dynamic, so the object holds the description alone.
DepthStencilState* createDepthStencilState(Device* device, ref const DepthStencilDesc desc)
{
    enum call = "createDepthStencilState";
    auto d = st(device);
    if (isLost!"admission"(*d))
        return lostNull!DepthStencilState(*d, call);
    auto state = make!DepthStencilObject();
    if (state is null)
        return hostFull!DepthStencilState(*d, call);
    state.device = d;
    state.desc = desc;
    NativePlatform.fetchAdd!(Order.acqRel)(d.alive, 1u);
    return cast(DepthStencilState*) state;
}

void destroyDepthStencilState(DepthStencilState* object)
{
    auto state = st(object);
    if (state is null)
        return;
    const pinned = Pinned.enter();
    state.uses.drain();
    NativePlatform.fetchAdd!(Order.acqRel)(state.device.alive, cast(uint) -1);
    unmake(state);
}
