/**
Render passes, the state of one, draws and dispatches
($(LINK2 ../../../../../docs/specs/rhi/commands.md, commands), RHC3 to RHC6;
$(LINK2 ../../../../../docs/specs/rhi/SPEC.md, specification), RHG13 and RHG14).

A draw and a dispatch push the address of their root, whatever it is, so that a
command never reads the root of the one before it (RHP11). One of a count that is
zero in the recording itself is none: it takes no room, leaves no record and
makes no native call (RHG1, RHI-D259).
*/
module sparkles.rhi.vulkan.passes;

import sparkles.rhi.format : Format, getTextureFormatInfo, TextureFormatInfo;
import sparkles.rhi.host : Uses;
import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.commands : admit, keep, naming, namingAll, poison, reserve, takes;
import sparkles.rhi.vulkan.convert : toVk;
import sparkles.rhi.vulkan.pipelines : maxColorTargets;
import sparkles.rhi.vulkan.state;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

package(sparkles.rhi) @system nothrow @nogc:

// ---------------------------------------------------------------------------
// Render passes

/// The views a pass names.
private struct Attachments
{
    const(ColorAttachment)[] colors;
    RenderView* depthStencil;

    void each(scope void delegate(ref Uses) nothrow @nogc visit) @system nothrow @nogc
    {
        foreach (ref color; colors)
            visit(st(cast(RenderView*) color.view).uses);
        if (depthStencil !is null)
            visit(st(depthStencil).uses);
    }

    /// Whether a place that needs a view has none.
    bool lacksOne() const @system nothrow @nogc
    {
        foreach (ref color; colors)
            if (color.view is null)
                return true;
        return false;
    }
}

private VkAttachmentLoadOp toVk(LoadOp load)
{
    final switch (load)
    {
    case LoadOp.load: return VK_ATTACHMENT_LOAD_OP_LOAD;
    case LoadOp.clear: return VK_ATTACHMENT_LOAD_OP_CLEAR;
    case LoadOp.discard: return VK_ATTACHMENT_LOAD_OP_DONT_CARE;
    }
}

private VkAttachmentStoreOp toVk(StoreOp store)
    => store == StoreOp.store ? VK_ATTACHMENT_STORE_OP_STORE : VK_ATTACHMENT_STORE_OP_DONT_CARE;

/// The largest whole number a component of `format` holds, or zero where it
/// holds none.
private uint largestOf(Format format)
{
    with (Format) switch (format)
    {
    case r8Uint, rg8Uint, rgba8Uint, bgra8Uint:
        return ubyte.max;
    case r16Uint, rg16Uint, rgba16Uint:
        return ushort.max;
    case r32Uint, rg32Uint, rgba32Uint:
        return uint.max;
    default:
        return 0;
    }
}

/// The clear value, which a format of integers takes as integers, saturated to
/// its width: Vulkan says nothing of one it cannot hold (RHG12).
private VkClearColorValue clearOf(Format format, ref const float[4] clear)
{
    VkClearColorValue value;
    const largest = largestOf(format);
    if (largest == 0)
        value.float32 = clear;
    else
        foreach (i, c; clear) // NaN and what is below zero give zero
            value.uint32[i] = !(c > 0) ? 0 : c >= largest ? largest : cast(uint) c;
    return value;
}

/// What a pass hands the driver where nothing is cleared, whatever it was given:
/// the segments of one pass may differ in what the contract ignores, and the
/// driver is told the same by each (RHC5).
private immutable VkClearValue unused = { color: { uint32: [0, 0, 0, 0] } };

/// The depth clear value, saturated with its fraction kept, on every format: no
/// format holds another, and a driver may keep it in one of floats (RHG12).
private float depthClearOf(float clear) @safe pure => !(clear > 0) ? 0 : clear >= 1 ? 1 : clear; // NaN gives zero

/// ditto
@("rhi.vulkan.passes.depthClearValues")
@safe pure nothrow @nogc unittest
{
    assert(depthClearOf(0.3f) == 0.3f && depthClearOf(float.min_normal / 2) == float.min_normal / 2);
    assert(depthClearOf(1.5f) == 1 && depthClearOf(float.infinity) == 1 && depthClearOf(float.nan) == 0);
    foreach (below; [-0.25f, -float.infinity, -0.0f])
        assert(1 / depthClearOf(below) == float.infinity, "zero, and not below it");
}

/// What a driver is handed, for each width.
@("rhi.vulkan.passes.clearValues")
@system nothrow @nogc unittest
{
    alias F = Format;
    static immutable F[10] whole = [F.r8Uint, F.rg8Uint, F.rgba8Uint, F.bgra8Uint, F.r16Uint, F.rg16Uint,
        F.rgba16Uint, F.r32Uint, F.rg32Uint, F.rgba32Uint];
    static immutable float[4] given = [70_000, 300, 4.9, -1], far = [float.nan, 1e20, float.infinity, 16_777_215];
    foreach (i, format; whole)
    {
        const largest = i < 4 ? 255 : i < 7 ? 65_535 : uint.max;
        uint held(uint value) => value < largest ? value : largest;
        const a = clearOf(format, given), b = clearOf(format, far);
        const uint[4] wantedA = [held(70_000), held(300), 4, 0], wantedB = [0, largest, largest, held(16_777_215)];
        assert(a.uint32 == wantedA && b.uint32 == wantedB);
    }
    assert(clearOf(Format.rgba16Float, given).float32 == given && clearOf(Format.rgba8Unorm, given).float32 == given);
}

void beginRenderPass(CommandBuffer* commands, ref const RenderPassDesc desc)
{
    enum call = "beginRenderPass";
    auto depthStencil = cast(RenderView*) desc.depthStencil.view;
    if (!takes(*st(commands)))
        return;
    void refuse(string why) => poison(commands, GpuError.invalidArgument, call ~ ": ", why);
    if (st(commands).inPass)
        return refuse("a render pass is open");
    if (desc.colors.length > maxColorTargets)
        return refuse("more than eight colour attachments");
    if (desc.colors.length == 0 && depthStencil is null)
        return refuse("no attachment");
    auto views = Attachments(desc.colors, depthStencil);
    namingAll!call(commands, views, views.lacksOne, (ref BufferState buffer) {
        // Each view has an aspect of its place (RHC3).
        static bool isDepthStencil(const RenderView* view)
        {
            const info = getTextureFormatInfo(st(cast(RenderView*) view).format);
            return info.depth || info.stencil;
        }

        foreach (ref color; desc.colors)
            if (isDepthStencil(color.view))
                return refuse("a colour attachment is a depth or stencil view");
        if (depthStencil !is null && !isDepthStencil(depthStencil))
            return refuse("the depth and stencil attachment has neither");
        foreach (i, ref color; desc.colors)
            foreach (ref other; desc.colors[0 .. i])
                if (st(cast(RenderView*) color.view).part == st(cast(RenderView*) other.view).part)
                    return refuse("two colour attachments are one subresource");
        // The area every attachment has (RHC3).
        auto room = Uint32x2(uint.max, uint.max);
        void within(ref const RenderViewState view)
        {
            room.x = view.extent.x < room.x ? view.extent.x : room.x;
            room.y = view.extent.y < room.y ? view.extent.y : room.y;
        }

        foreach (ref color; desc.colors)
            within(*st(cast(RenderView*) color.view));
        if (depthStencil !is null)
            within(*st(depthStencil));
        const at = desc.offset;
        if (at.x >= room.x || at.y >= room.y)
            return refuse("the render area lies outside an attachment");
        Uint32x2 extent = desc.extent;
        if (extent == Uint32x2.init)
            extent = Uint32x2(room.x - at.x, room.y - at.y);
        if (extent.x == 0 || extent.y == 0 || extent.x > room.x - at.x || extent.y > room.y - at.y)
            return refuse("the render area is empty or lies outside an attachment");
        if (!reserve(buffer))
            return;
        keep(buffer, () {
            CommandRecord record = { kind: CommandKind.beginRenderPass };
            record.pass.colors[0 .. desc.colors.length] = cast(ColorAttachment[]) desc.colors;
            record.pass.colorCount = cast(uint) desc.colors.length;
            record.pass.depthStencil = cast() desc.depthStencil;
            record.pass.offset = at;
            record.pass.extent = extent;
            record.pass.resumes = desc.resumes;
            record.pass.suspends = desc.suspends;
            return record;
        });
        begin(buffer, desc, at, extent);
    });
}

private void begin(ref BufferState buffer, ref const RenderPassDesc desc, Uint32x2 at, Uint32x2 extent)
{
    auto d = buffer.pool.device;
    VkRenderingAttachmentInfo[maxColorTargets] colors;
    foreach (i, ref color; desc.colors)
    {
        const view = st(cast(RenderView*) color.view);
        colors[i] = vkInfo(VkRenderingAttachmentInfo(imageView: cast(VkImageView) view.native.view,
            imageLayout: VK_IMAGE_LAYOUT_GENERAL, loadOp: toVk(color.load), storeOp: toVk(color.store)));
        colors[i].clearValue = unused;
        if (color.load == LoadOp.clear)
            colors[i].clearValue.color = clearOf(view.format, color.clear);
    }
    auto depth = vkInfo!VkRenderingAttachmentInfo(), stencil = vkInfo!VkRenderingAttachmentInfo();
    TextureFormatInfo aspects;
    if (desc.depthStencil.view !is null)
    {
        const view = st(cast(RenderView*) desc.depthStencil.view);
        aspects = getTextureFormatInfo(view.format);
        depth = vkInfo(VkRenderingAttachmentInfo(imageView: cast(VkImageView) view.native.view,
            imageLayout: VK_IMAGE_LAYOUT_GENERAL, loadOp: toVk(desc.depthStencil.depthLoad),
            storeOp: toVk(desc.depthStencil.depthStore)));
        depth.clearValue = unused;
        if (desc.depthStencil.depthLoad == LoadOp.clear)
            depth.clearValue.depthStencil.depth = depthClearOf(desc.depthStencil.depthClear);
        stencil = vkInfo(VkRenderingAttachmentInfo(imageView: cast(VkImageView) view.native.view,
            imageLayout: VK_IMAGE_LAYOUT_GENERAL, loadOp: toVk(desc.depthStencil.stencilLoad),
            storeOp: toVk(desc.depthStencil.stencilStore)));
        stencil.clearValue = unused;
        if (desc.depthStencil.stencilLoad == LoadOp.clear)
            stencil.clearValue.depthStencil.stencil = desc.depthStencil.stencilClear;
    }
    auto area = VkRect2D(VkOffset2D(cast(int) at.x, cast(int) at.y), VkExtent2D(extent.x, extent.y));
    auto info = vkInfo(VkRenderingInfo(renderArea: area, layerCount: 1,
        colorAttachmentCount: cast(uint) desc.colors.length, pColorAttachments: colors.ptr,
        pDepthAttachment: aspects.depth ? &depth : null, pStencilAttachment: aspects.stencil ? &stencil : null));
    info.flags = (desc.resumes ? VK_RENDERING_RESUMING_BIT : 0) | (desc.suspends ? VK_RENDERING_SUSPENDING_BIT : 0);
    native!"CmdBeginRendering"(*d, buffer.handle, &info);
    buffer.inPass = true;

    // What a pass begins with, in every segment (RHG14). Vulkan would keep the
    // buffer's.
    auto viewport = VkViewport(at.x, at.y, extent.x, extent.y, 0, 1);
    native!"CmdSetViewportWithCount"(*d, buffer.handle, 1u, &viewport);
    native!"CmdSetScissorWithCount"(*d, buffer.handle, 1u, &area);
    const DepthStencilDesc off;
    setDepthStencil(buffer, off);
    float[4] zero = 0;
    native!"CmdSetBlendConstants"(*d, buffer.handle, zero.ptr);
}

void endRenderPass(CommandBuffer* commands)
{
    auto buffer = st(commands);
    if (!takes(*buffer))
        return;
    if (!buffer.inPass)
        return poison(commands, GpuError.invalidArgument, "endRenderPass: no render pass is open");
    if (!reserve(*buffer))
        return;
    keep(*buffer, () => CommandRecord(kind: CommandKind.endRenderPass));
    native!"CmdEndRendering"(*buffer.pool.device, buffer.handle);
    buffer.inPass = false;
}

// ---------------------------------------------------------------------------
// State

void bindPso(CommandBuffer* commands, Pso* pso)
{
    auto p = st(pso);
    naming!"bindPso"(commands, (ref BufferState buffer) {
        if (!reserve(buffer))
            return;
        keep(buffer, () => CommandRecord(kind: CommandKind.bindPso, pso: pso));
        native!"CmdBindPipeline"(*buffer.pool.device, buffer.handle, p.bindPoint, p.native.pipeline);
    }, p);
}

/// Whether a command that sets a pass's state is recorded: none outside one has
/// an effect (RHC3).
private bool admitInPass(ref BufferState buffer) => takes(buffer) && buffer.inPass && reserve(buffer);

void setViewport(CommandBuffer* commands, Viewport viewport)
{
    auto buffer = st(commands);
    if (!admitInPass(*buffer))
        return;
    keep(*buffer, () => CommandRecord(kind: CommandKind.setViewport, viewport: viewport));
    auto area = VkViewport(viewport.x, viewport.y, viewport.width, viewport.height, viewport.minDepth,
        viewport.maxDepth);
    native!"CmdSetViewportWithCount"(*buffer.pool.device, buffer.handle, 1u, &area);
}

void setScissor(CommandBuffer* commands, Scissor scissor)
{
    auto buffer = st(commands);
    if (!admitInPass(*buffer))
        return;
    keep(*buffer, () => CommandRecord(kind: CommandKind.setScissor, scissor: scissor));
    auto area = VkRect2D(VkOffset2D(cast(int) scissor.x, cast(int) scissor.y),
        VkExtent2D(scissor.width, scissor.height));
    native!"CmdSetScissorWithCount"(*buffer.pool.device, buffer.handle, 1u, &area);
}

void setDepthStencil(CommandBuffer* commands, DepthStencilState* state)
{
    auto s = st(state);
    if (!takes(*st(commands)) || !st(commands).inPass)
        return;
    naming!"setDepthStencil"(commands, (ref BufferState buffer) {
        if (!reserve(buffer))
            return;
        keep(buffer, () => CommandRecord(kind: CommandKind.setDepthStencil, depthStencil: state));
        setDepthStencil(buffer, s.desc);
    }, s);
}

/// What `desc` switches off needs no more: every state it reads is set again
/// where it is switched on.
private void setDepthStencil(ref BufferState buffer, ref const DepthStencilDesc desc)
{
    auto d = buffer.pool.device;
    auto cb = buffer.handle;
    native!"CmdSetDepthTestEnable"(*d, cb, VkBool32(desc.depthTest));
    native!"CmdSetDepthWriteEnable"(*d, cb, VkBool32(desc.depthTest && desc.depthWrite));
    native!"CmdSetDepthCompareOp"(*d, cb, toVk(desc.depthCompare));
    native!"CmdSetStencilTestEnable"(*d, cb, VkBool32(desc.stencilTest));
    void face(VkStencilFaceFlagBits bit, ref const StencilFace f)
    {
        native!"CmdSetStencilOp"(*d, cb, bit, toVk(f.fail), toVk(f.pass), toVk(f.depthFail), toVk(f.compare));
        native!"CmdSetStencilReference"(*d, cb, bit, uint(f.reference));
    }

    face(VK_STENCIL_FACE_FRONT_BIT, desc.front);
    face(VK_STENCIL_FACE_BACK_BIT, desc.back);
    native!"CmdSetStencilCompareMask"(*d, cb, VK_STENCIL_FACE_FRONT_AND_BACK, uint(desc.stencilReadMask));
    native!"CmdSetStencilWriteMask"(*d, cb, VK_STENCIL_FACE_FRONT_AND_BACK, uint(desc.stencilWriteMask));
}

void setBlendConstants(CommandBuffer* commands, ref const float[4] constants)
{
    auto buffer = st(commands);
    if (!admitInPass(*buffer))
        return;
    keep(*buffer, () => CommandRecord(kind: CommandKind.setBlendConstants, blendConstants: constants));
    native!"CmdSetBlendConstants"(*buffer.pool.device, buffer.handle, constants.ptr);
}

// ---------------------------------------------------------------------------
// Draws and dispatches

/// Whether some dimension of a dispatch is zero.
private bool isEmpty(Uint32x3 groups) => groups.x == 0 || groups.y == 0 || groups.z == 0;

/// What is left of a command that does nothing.
private void nothing(ref BufferState buffer) => cast(void) takes(buffer);

/// Admits a command that reads `root`, writes it down and pushes the root.
pragma(inline, true)
private bool starts(ref BufferState buffer, ulong root, scope CommandRecord delegate() nothrow @nogc record)
{
    if (!admit(buffer))
        return false;
    keep(buffer, record);
    auto info = vkInfo!VkPushDataInfoEXT();
    info.data.address = &root;
    info.data.size = root.sizeof;
    native!"CmdPushDataEXT"(*buffer.pool.device, buffer.handle, &info);
    return true;
}

private enum uint bound = VK_ADDRESS_COMMAND_FULLY_BOUND_BIT_KHR;

private void bindIndices(ref BufferState buffer, GpuRange indices, IndexType type)
{
    auto info = vkInfo(VkBindIndexBuffer3InfoKHR(addressFlags: bound,
        indexType: type == IndexType.uint16 ? VK_INDEX_TYPE_UINT16 : VK_INDEX_TYPE_UINT32));
    // Vulkan binds no empty range, and an indirect draw over one has to run
    // (RHB3): it is handed the device's own.
    info.addressRange.address = indices.size == 0 ? buffer.pool.device.noIndices : indices.address;
    info.addressRange.size = indices.size == 0 ? noIndicesSize : indices.size;
    native!"CmdBindIndexBuffer3KHR"(*buffer.pool.device, buffer.handle, &info);
}

void draw(CommandBuffer* commands, ulong root, ref const DrawDesc desc)
{
    auto buffer = st(commands);
    if (desc.vertexCount == 0 || desc.instanceCount == 0)
        return nothing(*buffer);
    if (starts(*buffer, root, () => CommandRecord(kind: CommandKind.draw, draw: desc, root: root)))
        native!"CmdDraw"(*buffer.pool.device, buffer.handle, desc.vertexCount, desc.instanceCount,
            desc.firstVertex, desc.firstInstance);
}

void drawIndexed(CommandBuffer* commands, ulong root, GpuRange indices, IndexType type, ref const DrawIndexedDesc desc)
{
    auto buffer = st(commands);
    if (desc.indexCount == 0 || desc.instanceCount == 0)
        return nothing(*buffer);
    if (!starts(*buffer, root, () => CommandRecord(kind: CommandKind.drawIndexed, indices: indices,
        indexType: type, drawIndexed: desc, root: root)))
        return;
    bindIndices(*buffer, indices, type);
    native!"CmdDrawIndexed"(*buffer.pool.device, buffer.handle, desc.indexCount, desc.instanceCount,
        desc.firstIndex, desc.vertexOffset, desc.firstInstance);
}

/// The stride of one record is never used, and any multiple of four is right
/// (RHC6): Vulkan is told the record's width.
private VkDrawIndirect2InfoKHR indirect(ref const IndirectRange arguments, size_t recordSize)
{
    auto info = vkInfo(VkDrawIndirect2InfoKHR(addressFlags: bound, drawCount: arguments.count));
    info.addressRange.address = arguments.arguments.address;
    info.addressRange.size = arguments.arguments.size;
    info.addressRange.stride = arguments.stride == 0 || arguments.count == 1 ? recordSize : arguments.stride;
    return info;
}

void drawIndirect(CommandBuffer* commands, ulong root, ref const IndirectRange arguments)
{
    auto buffer = st(commands);
    if (arguments.count == 0)
        return nothing(*buffer);
    if (!starts(*buffer, root, () => CommandRecord(kind: CommandKind.drawIndirect, arguments: arguments, root: root)))
        return;
    auto info = indirect(arguments, DrawIndirectArguments.sizeof);
    native!"CmdDrawIndirect2KHR"(*buffer.pool.device, buffer.handle, &info);
}

void drawIndexedIndirect(CommandBuffer* commands, ulong root, GpuRange indices, IndexType type,
    ref const IndirectRange arguments)
{
    auto buffer = st(commands);
    if (arguments.count == 0)
        return nothing(*buffer);
    if (!starts(*buffer, root, () => CommandRecord(kind: CommandKind.drawIndexedIndirect, indices: indices,
        indexType: type, arguments: arguments, root: root)))
        return;
    bindIndices(*buffer, indices, type);
    auto info = indirect(arguments, DrawIndexedIndirectArguments.sizeof);
    native!"CmdDrawIndexedIndirect2KHR"(*buffer.pool.device, buffer.handle, &info);
}

void drawMesh(CommandBuffer* commands, ulong root, Uint32x3 groups)
{
    auto buffer = st(commands);
    if (!buffer.pool.device.caps.meshShading)
        return poison(commands, GpuError.unsupported, "drawMesh: the device has no mesh shading");
    if (isEmpty(groups))
        return nothing(*buffer);
    if (starts(*buffer, root, () => CommandRecord(kind: CommandKind.drawMesh, groups: groups, root: root)))
        native!"CmdDrawMeshTasksEXT"(*buffer.pool.device, buffer.handle, groups.x, groups.y, groups.z);
}

void dispatch(CommandBuffer* commands, ulong root, Uint32x3 groups)
{
    auto buffer = st(commands);
    if (isEmpty(groups))
        return nothing(*buffer);
    if (starts(*buffer, root, () => CommandRecord(kind: CommandKind.dispatch, groups: groups, root: root)))
        native!"CmdDispatch"(*buffer.pool.device, buffer.handle, groups.x, groups.y, groups.z);
}

void dispatchIndirect(CommandBuffer* commands, ulong root, GpuRange arguments)
{
    auto buffer = st(commands);
    if (!starts(*buffer, root, () => CommandRecord(kind: CommandKind.dispatchIndirect,
        arguments: IndirectRange(arguments), root: root)))
        return;
    auto info = vkInfo(VkDispatchIndirect2InfoKHR(addressFlags: bound));
    info.addressRange.address = arguments.address;
    info.addressRange.size = arguments.size;
    native!"CmdDispatchIndirect2KHR"(*buffer.pool.device, buffer.handle, &info);
}
