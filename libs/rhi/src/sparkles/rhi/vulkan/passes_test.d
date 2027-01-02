/**
Render passes, draws and dispatches: what the driver is given for each
($(LINK2 ../../../../../docs/specs/rhi/commands.md, commands), RHC3 to RHC6).
What they draw is in `scenes_test` and `ported_test`.
*/
module sparkles.rhi.vulkan.passes_test;

version (unittest):

import std.algorithm.iteration : filter, map;
import std.algorithm.searching : any;
import std.algorithm.comparison : equal;
import std.array : array;
import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.record : CommandKind, CommandRecord;
import sparkles.rhi.vulkan.commands : recordsOf;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.hooks : NativeCommand, NativePass, TestHooks;
import sparkles.rhi.vulkan.kit_test : Kit, whole;
import sparkles.rhi.vulkan.pipelines_test : solid;
import sparkles.rhi.vulkan.shaders_test : binary;
import sparkles.rhi.vulkan.state : st;
import sparkles.vulkan.vulkan_c;

private:

enum target = TextureUsage.colorAttachment;

TextureDesc image(uint width, uint height, Format format = Format.rgba8Unorm, TextureUsage usage = target)
    => TextureDesc(extent: Uint32x3(width, height, 1), format: format, usage: usage);

/// Hooks that keep every recorded command and run none.
TestHooks* capturing()
{
    auto hooks = new TestHooks;
    hooks.captureRecording = true;
    hooks.recordAccesses = true;
    hooks.commands.items = new NativeCommand[512];
    hooks.passes.items = new NativePass[64];
    return hooks;
}

/// What the driver was given since, by name; forgets it.
string[] names(TestHooks* hooks)
{
    auto all = hooks.commands.all.map!(c => c.name).array;
    hooks.commands.length = 0;
    return all;
}

/// The state a pass begins with (RHG14).
void checkStart(const(NativeCommand)[] given, uint[4] area, size_t line = __LINE__)
{
    const at = text(line);
    assert(given.map!(c => c.name).equal(["BeginRendering", "SetViewportWithCount", "SetScissorWithCount",
        "SetDepthTestEnable", "SetDepthWriteEnable", "SetDepthCompareOp", "SetStencilTestEnable", "SetStencilOp",
        "SetStencilReference", "SetStencilOp", "SetStencilReference", "SetStencilCompareMask",
        "SetStencilWriteMask", "SetBlendConstants"]), at);
    const float[6] viewport = [area[0], area[1], area[2], area[3], 0, 1];
    assert(given[1].numbers == viewport && given[1].integers[0] == 1, at);
    assert(given[2].integers == [1, area[0], area[1], area[2], area[3]], at);
    foreach (i; [3, 4, 6])
        assert(given[i].integers[0] == VK_FALSE, at);
    assert(given[13].numbers == [0, 0, 0, 0, 0, 0], at);
}

/// The render area, which every attachment holds, and how many attachments a
/// pass has (RHC3). The default area ends at the smallest one's edge.
@("rhi.vulkan.passes.bounds")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto wide = k.view(k.raw(image(32, 8)));
    auto tall = k.view(k.raw(image(16, 64)));
    auto deep = k.view(k.raw(image(24, 24, Format.d16Unorm, TextureUsage.depthStencilAttachment)));
    auto stencil = k.view(k.raw(image(12, 20, Format.s8Uint, TextureUsage.depthStencilAttachment)));
    const both = [ColorAttachment(wide), ColorAttachment(tall)];

    void refuses(RenderPassDesc desc, size_t line = __LINE__)
    {
        assert(k.refused((c) => beginRenderPass(c, desc)) == GpuError.invalidArgument, text(line));
        assert(hooks.passes.length == 0, text(line));
    }

    refuses(RenderPassDesc());
    refuses(RenderPassDesc(colors: [ColorAttachment()]));
    refuses(RenderPassDesc(colors: both ~ ColorAttachment(), depthStencil: DepthStencilAttachment(deep)));
    TextureDesc layers = image(32, 8);
    layers.type = TextureType.twoDArray;
    layers.slices = 9;
    auto layered = k.raw(layers);
    auto nine = new ColorAttachment[9];
    foreach (i, ref color; nine)
        color.view = k.view(layered, RenderViewDesc(slice: cast(uint) i));
    refuses(RenderPassDesc(colors: nine));
    // A colour view has neither depth nor stencil to attach.
    refuses(RenderPassDesc(depthStencil: DepthStencilAttachment(wide)));
    refuses(RenderPassDesc(colors: both, depthStencil: DepthStencilAttachment(tall)));
    // Nor has a view of depth or of stencil a colour, wherever it stands.
    foreach (wrong; [deep, stencil])
    {
        refuses(RenderPassDesc(colors: [ColorAttachment(wrong)]));
        refuses(RenderPassDesc(colors: both ~ ColorAttachment(wrong), depthStencil: DepthStencilAttachment(deep)));
    }
    assert(k.f.sink.said("a colour attachment is a depth or stencil view"));
    auto full = createCommandPool(k.device, CommandPoolDesc(commandBuffers: 1, commands: 0));
    auto last = beginCommands(full);
    beginRenderPass(last, RenderPassDesc(colors: [ColorAttachment(deep)]));
    assert(endCommands(last) == GpuError.invalidArgument);
    destroyCommandPool(full);
    refuses(RenderPassDesc(colors: both, offset: Uint32x2(16, 0)));
    refuses(RenderPassDesc(colors: both, offset: Uint32x2(0, 8)));
    // So far past that the room left would wrap.
    refuses(RenderPassDesc(colors: both, offset: Uint32x2(uint.max, 0)));
    refuses(RenderPassDesc(colors: both, offset: Uint32x2(0, uint.max)));
    refuses(RenderPassDesc(colors: both, extent: Uint32x2(17, 8)));
    refuses(RenderPassDesc(colors: both, extent: Uint32x2(16, 9)));
    refuses(RenderPassDesc(colors: both, extent: Uint32x2(16, 0)));
    refuses(RenderPassDesc(colors: both, extent: Uint32x2(0, 8)));
    refuses(RenderPassDesc(colors: both, offset: Uint32x2(4, 0), extent: Uint32x2(13, 1)));
    refuses(RenderPassDesc(colors: both, offset: Uint32x2(4, 0), extent: Uint32x2(uint.max, 1)));
    refuses(RenderPassDesc(colors: [ColorAttachment(wide)], depthStencil: DepthStencilAttachment(deep),
        extent: Uint32x2(25, 8)));

    void takes(RenderPassDesc desc, uint[4] area, size_t line = __LINE__)
    {
        cast(void) names(hooks);
        hooks.passes.length = 0;
        auto c = beginCommands(k.pool);
        beginRenderPass(c, desc);
        endRenderPass(c);
        assert(endCommands(c) == GpuError.none, text(line));
        const given = hooks.commands.all[1 .. $]; // after the begin
        checkStart(given[0 .. $ - 1], area, line);
        assert(given[$ - 1].name == "EndRendering");
        const info = hooks.passes.all[0].info;
        assert(info.renderArea == VkRect2D(VkOffset2D(area[0], area[1]), VkExtent2D(area[2], area[3])));
        assert(info.layerCount == 1 && info.viewMask == 0 && info.colorAttachmentCount == desc.colors.length);
        hooks.passes.length = 0;
    }

    takes(RenderPassDesc(colors: both), [0, 0, 16, 8]);
    takes(RenderPassDesc(colors: both, offset: Uint32x2(5, 3)), [5, 3, 11, 5]);
    takes(RenderPassDesc(colors: both, offset: Uint32x2(5, 3), extent: Uint32x2(11, 5)), [5, 3, 11, 5]);
    takes(RenderPassDesc(colors: nine[0 .. 8]), [0, 0, 32, 8]);
    takes(RenderPassDesc(depthStencil: DepthStencilAttachment(deep)), [0, 0, 24, 24]);
    takes(RenderPassDesc(depthStencil: DepthStencilAttachment(stencil)), [0, 0, 12, 20]);
}

/// No two colour attachments are one subresource, by one view or by two; every
/// depth of a volume's level is one (RHC3, RHI-D253).
@("rhi.vulkan.passes.subresources")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    GpuError of(RenderView*[] views...)
        => k.refused((c) {
            beginRenderPass(c, RenderPassDesc(colors: views.map!(v => ColorAttachment(v)).array));
            endRenderPass(c);
        });

    TextureDesc desc = image(16, 16);
    desc.type = TextureType.twoDArray;
    desc.slices = 2;
    desc.mipLevels = 2;
    auto array = k.raw(desc), other = k.raw(desc);
    auto base = k.view(array), again = k.view(array), layer = k.view(array, RenderViewDesc(slice: 1)),
        level = k.view(array, RenderViewDesc(mipLevel: 1)), elsewhere = k.view(other);
    assert(of(base, layer, level, elsewhere) == GpuError.none);
    foreach (same; [[base, base], [base, again], [layer, base, level, again]])
        assert(of(same) == GpuError.invalidArgument);
    assert(k.f.sink.said("two colour attachments are one subresource"));

    desc = image(8, 8);
    desc.type = TextureType.threeD;
    desc.extent.z = 4;
    desc.mipLevels = 2;
    assert(k.f.caps.formatUses(desc.format, desc.type) & FormatUse.colorTarget);
    auto volume = k.raw(desc);
    auto depth(uint mipLevel, uint slice) => k.view(volume, RenderViewDesc(mipLevel, slice));
    assert(of(depth(0, 0), depth(1, 0)) == GpuError.none);
    assert(of(depth(1, 0), depth(1, 1)) == GpuError.invalidArgument);
    assert(of(depth(0, 3), depth(0, 2)) == GpuError.invalidArgument);
}

/// A pass begins outside any, and ends in the recording that began it. Each
/// breach is found before space is asked for, and no driver hears of it (RHC10,
/// RHI-D251).
@("rhi.vulkan.passes.nesting")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto view = k.view(k.raw(image(16, 8)));
    const RenderPassDesc desc = { colors: [ColorAttachment(view)] };
    RenderPassDesc suspended = { colors: [ColorAttachment(view)], suspends: true };

    /// `record` is refused for `why`, also where its first `room` commands fill the pool.
    void refuses(scope void delegate(CommandBuffer*) record, uint room, string why, const(string)[] given,
        size_t line = __LINE__)
    {
        foreach (commands; [room, 8])
        {
            auto pool = createCommandPool(k.device, CommandPoolDesc(commandBuffers: 1, commands: commands));
            auto c = beginCommands(pool);
            cast(void) names(hooks);
            k.f.sink.forget();
            record(c);
            assert(endCommands(c) == GpuError.invalidArgument && k.f.sink.said(why), text(line));
            SubmitDesc work = { commandBuffers: [c], completion: k.at(1) };
            assert(submit(k.device, work) == GpuError.invalidArgument, text(line));
            assert(names(hooks).filter!(n => n == "BeginRendering" || n == "EndRendering"
                || n == "EndCommandBuffer").equal(given), text(line));
            destroyCommandPool(pool);
        }
    }

    refuses((c) { beginRenderPass(c, desc); beginRenderPass(c, desc); endRenderPass(c); }, 1,
        "beginRenderPass: a render pass is open", ["BeginRendering"]);
    refuses((c) { endRenderPass(c); }, 0, "endRenderPass: no render pass is open", []);
    refuses((c) { beginRenderPass(c, desc); endRenderPass(c); endRenderPass(c); }, 2,
        "endRenderPass: no render pass is open", ["BeginRendering", "EndRendering"]);
    foreach (open; [desc, suspended])
        refuses((c) { beginRenderPass(c, open); }, 1, "endCommands: a render pass is open", ["BeginRendering"]);

    // The one of an older failure keeps its value.
    auto c = beginCommands(k.pool);
    beginRenderPass(c, desc);
    k.f.sink.forget();
    copyMemory(c, GpuRange(4096, 4), GpuRange(8192, 8));
    beginRenderPass(c, desc);
    assert(k.f.sink.said("copyMemory"));
    assert(endCommands(c) == GpuError.invalidArgument && k.f.sink.said("copyMemory"));
    // A pass that was refused opens none: its end is dropped, unreported.
    c = beginCommands(k.pool);
    beginRenderPass(c, RenderPassDesc.init);
    const said = k.f.sink.count;
    endRenderPass(c);
    assert(endCommands(c) == GpuError.invalidArgument && k.f.sink.count == said);
}

/// The attachments as the driver is given them, and the clear values by the
/// class of the format (RHG12).
@("rhi.vulkan.passes.attachments")
@system unittest
{
    import std.math : isNaN;

    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    enum usage = TextureUsage.depthStencilAttachment;

    auto color = k.view(k.raw(image(8, 8))), last = k.view(k.raw(image(8, 8)));
    auto whole = k.view(k.raw(image(8, 8, Format.r32Uint)));
    auto deep = k.view(k.raw(image(8, 8, Format.d16Unorm, usage)));
    auto both = k.view(k.raw(image(8, 8, combined(k), usage)));

    NativePass pass(RenderPassDesc desc)
    {
        hooks.passes.length = 0;
        auto c = beginCommands(k.pool);
        beginRenderPass(c, desc);
        endRenderPass(c);
        assert(endCommands(c) == GpuError.none);
        return hooks.passes.all[0];
    }

    auto p = pass(RenderPassDesc(colors: [ColorAttachment(color, LoadOp.clear, StoreOp.store, [0.5, 2, -1, 0.25]),
        ColorAttachment(whole, LoadOp.clear, StoreOp.discard, [3, -2, float.nan, 1e30]),
        ColorAttachment(last)]));
    assert(p.info.pDepthAttachment is null && p.info.pStencilAttachment is null && p.info.flags == 0);
    foreach (i, view; [color, whole, last])
    {
        assert(p.colors[i].imageView == st(view).native.view);
        assert(p.colors[i].imageLayout == VK_IMAGE_LAYOUT_GENERAL && p.colors[i].resolveMode == 0);
    }
    assert(p.colors[0].loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR && p.colors[0].storeOp == VK_ATTACHMENT_STORE_OP_STORE);
    assert(p.colors[1].loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR
        && p.colors[1].storeOp == VK_ATTACHMENT_STORE_OP_DONT_CARE);
    assert(p.colors[2].loadOp == VK_ATTACHMENT_LOAD_OP_LOAD);
    assert(p.colors[0].clearValue.color.float32 == [0.5f, 2, -1, 0.25f]);
    assert(p.colors[1].clearValue.color.uint32 == [3, 0, 0, uint.max]);
    p = pass(RenderPassDesc(colors: [ColorAttachment(color, LoadOp.discard)]));
    assert(p.colors[0].loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE);

    p = pass(RenderPassDesc(depthStencil: DepthStencilAttachment(deep, LoadOp.clear, StoreOp.discard, 0.25,
        LoadOp.clear, StoreOp.store, 7)));
    assert(p.info.pDepthAttachment !is null && p.info.pStencilAttachment is null);
    assert(p.depth.imageView == st(deep).native.view && p.depth.loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR
        && p.depth.storeOp == VK_ATTACHMENT_STORE_OP_DONT_CARE && p.depth.clearValue.depthStencil.depth == 0.25);
    foreach (wild; [[1.5f, 1f], [-1f, 0f], [float.nan, 0f]])
        assert(pass(RenderPassDesc(depthStencil: DepthStencilAttachment(deep, LoadOp.clear, StoreOp.store, wild[0])))
            .depth.clearValue.depthStencil.depth == wild[1]);

    p = pass(RenderPassDesc(depthStencil: DepthStencilAttachment(both, LoadOp.load, StoreOp.store, 1,
        LoadOp.clear, StoreOp.discard, 7)));
    assert(p.info.pDepthAttachment !is null && p.info.pStencilAttachment !is null);
    assert(p.depth.loadOp == VK_ATTACHMENT_LOAD_OP_LOAD && p.depth.storeOp == VK_ATTACHMENT_STORE_OP_STORE);
    assert(p.stencil.imageView == st(both).native.view && p.stencil.loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR
        && p.stencil.storeOp == VK_ATTACHMENT_STORE_OP_DONT_CARE && p.stencil.clearValue.depthStencil.stencil == 7);
}

/// Segments that differ in what the contract ignores tell the driver the same but
/// for their flags: a clear value where nothing is cleared, all of an aspect the
/// format lacks, and how the area is given (RHC3, RHC5).
@("rhi.vulkan.passes.ignoredFields")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    enum usage = TextureUsage.depthStencilAttachment;
    auto color = k.view(k.raw(image(8, 8))), whole = k.view(k.raw(image(8, 8, Format.r32Uint)));

    void same(RenderPassDesc first, RenderPassDesc second, size_t line = __LINE__)
    {
        hooks.passes.length = 0;
        first.suspends = second.resumes = true;
        auto c = beginCommands(k.pool);
        foreach (desc; [first, second])
        {
            beginRenderPass(c, desc);
            endRenderPass(c);
        }
        assert(endCommands(c) == GpuError.none);
        const a = hooks.passes.all[0], b = hooks.passes.all[1];
        static bool equal(const VkRenderingAttachmentInfo x, const VkRenderingAttachmentInfo y)
            => x.imageView == y.imageView && x.loadOp == y.loadOp && x.storeOp == y.storeOp
                && x.clearValue.color.uint32 == y.clearValue.color.uint32;

        assert(a.info.renderArea == b.info.renderArea && a.info.flags != b.info.flags, text(line));
        foreach (i; 0 .. first.colors.length)
            assert(equal(a.colors[i], b.colors[i]), text(line));
        assert((a.info.pDepthAttachment is null) == (b.info.pDepthAttachment is null), text(line));
        assert((a.info.pStencilAttachment is null) == (b.info.pStencilAttachment is null), text(line));
        assert(a.info.pDepthAttachment is null || equal(a.depth, b.depth), text(line));
        assert(a.info.pStencilAttachment is null || equal(a.stencil, b.stencil), text(line));
    }

    foreach (load; [LoadOp.load, LoadOp.discard])
        same(RenderPassDesc(colors: [ColorAttachment(color, load, StoreOp.store, [1, 2, 3, 4]),
            ColorAttachment(whole, load, StoreOp.store, [1, 2, 3, 4])], extent: Uint32x2(8, 8)),
            RenderPassDesc(colors: [ColorAttachment(color, load, StoreOp.store, [float.nan, 0, 0, 0]),
            ColorAttachment(whole, load, StoreOp.store, [5, 6, 7, 8])]));
    DepthStencilAttachment of(RenderView* view, float depth, ubyte stencil, LoadOp load, LoadOp other, StoreOp store)
        => DepthStencilAttachment(view, load, StoreOp.store, depth, other, store, stencil);

    with (LoadOp)
    {
        // Both clear values where neither is used.
        auto both = k.view(k.raw(image(8, 8, combined(k), usage)));
        same(RenderPassDesc(depthStencil: of(both, 0.25, 1, load, discard, StoreOp.store)),
            RenderPassDesc(depthStencil: of(both, float.nan, 2, load, discard, StoreOp.store)));
        // All of the aspect that is not there.
        auto deep = k.view(k.raw(image(8, 8, Format.d16Unorm, usage)));
        same(RenderPassDesc(depthStencil: of(deep, float.nan, 1, clear, clear, StoreOp.store)),
            RenderPassDesc(depthStencil: of(deep, float.nan, 2, clear, load, StoreOp.discard)));
    }
}

/// A format of the device with depth and stencil.
Format combined(ref Kit k)
    => k.f.caps.formatUses(Format.d32FloatS8Uint) & FormatUse.stencilTarget ? Format.d32FloatS8Uint
        : Format.d24UnormS8Uint;

/// Every segment begins with the same state, whatever was set before, and only
/// the flags tell the segments apart (RHG14, RHC5).
@("rhi.vulkan.passes.start")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto view = k.view(k.raw(image(16, 8)));
    DepthStencilDesc on = { depthTest: true, depthWrite: true, stencilTest: true };
    auto state = createDepthStencilState(k.device, on);
    k.atEnd({ destroyDepthStencilState(state); });
    auto c = beginCommands(k.pool);
    cast(void) names(hooks);
    static immutable uint[3] flags = [VK_RENDERING_SUSPENDING_BIT,
        VK_RENDERING_RESUMING_BIT | VK_RENDERING_SUSPENDING_BIT, VK_RENDERING_RESUMING_BIT];
    foreach (i; 0 .. 3)
    {
        RenderPassDesc desc = { colors: [ColorAttachment(view)], offset: Uint32x2(2, 1), resumes: i != 0,
            suspends: i != 2 };
        beginRenderPass(c, desc);
        checkStart(hooks.commands.all, [2, 1, 14, 7]);
        assert(hooks.passes.all[i].info.flags == flags[i]);
        setViewport(c, Viewport(3, 2, 4, 5, 0.25, 0.5));
        setScissor(c, Scissor(3, 2, 0, 5));
        setDepthStencil(c, state);
        setBlendConstants(c, [1, 2, 3, 4]);
        endRenderPass(c);
        const given = hooks.commands.all[14 .. $];
        assert(given[0].numbers == [3, 2, 4, 5, 0.25f, 0.5f] && given[1].integers == [1, 3, 2, 0, 5]);
        assert(given[2].name == "SetDepthTestEnable" && given[2].integers[0] && given[3].integers[0]
            && given[5].integers[0]);
        assert(given[$ - 2].numbers[0 .. 4] == [1, 2, 3, 4]);
        cast(void) names(hooks);
    }
    assert(endCommands(c) == GpuError.none);
}

/// Outside a pass the setters have no effect, and no cost: a null state among
/// them (RHC3).
@("rhi.vulkan.passes.settersOutside")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks, DeviceDesc.init, 0, CommandPoolDesc(commandBuffers: 4, commands: 4));
    auto view = k.view(k.raw(image(16, 8)));

    void setAll(CommandBuffer* c)
    {
        setViewport(c, Viewport.init);
        setScissor(c, Scissor.init);
        setBlendConstants(c, [1, 2, 3, 4]);
    }

    auto c = beginCommands(k.pool);
    const RenderPassDesc desc = { colors: [ColorAttachment(view)] };
    cast(void) names(hooks);
    setAll(c);
    setDepthStencil(c, null);
    assert(names(hooks) is null);
    beginRenderPass(c, desc);
    endRenderPass(c);
    cast(void) names(hooks);
    setAll(c);
    assert(names(hooks) is null);
    beginRenderPass(c, desc);
    endRenderPass(c);
    assert(endCommands(c) == GpuError.none, "four commands in a pool of four");
    // A buffer a reset gave back is in no pass.
    assert(resetCommandPool(k.pool) == GpuError.none);
    c = beginCommands(k.pool);
    beginRenderPass(c, desc);
    assert(resetCommandPool(k.pool) == GpuError.none);
    c = beginCommands(k.pool);
    cast(void) names(hooks);
    setAll(c);
    assert(names(hooks) is null);
    beginRenderPass(c, desc);
    setDepthStencil(c, null);
    assert(endCommands(c) == GpuError.invalidArgument);
}

/// Each draw and dispatch pushes its own root, a null one too, and gives the
/// driver its arguments (RHC6, RHP11); none is left to the one before.
@("rhi.vulkan.passes.arguments")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto c = beginCommands(k.pool);
    enum indices = GpuRange(1 << 20, 64), arguments = GpuRange(2 << 20, 256);

    /// What the driver gets for one command: its root, perhaps its indices, itself.
    void gives(void delegate() record, string name, uint[5] integers, ulong root, GpuRange memory = GpuRange.init,
        ulong stride = 0, int indexType = -1, size_t line = __LINE__)
    {
        const at = text(line);
        hooks.commands.length = 0;
        record();
        const given = hooks.commands.all;
        assert(given.length == (indexType < 0 ? 2 : 3), at);
        assert(given[0].name == "PushDataEXT" && given[0].memory.address == root, at);
        if (indexType >= 0)
            assert(given[1].name == "BindIndexBuffer3KHR" && given[1].memory == indices
                && given[1].integers[0] == indexType, at);
        const last = given[$ - 1];
        assert(last.name == name && last.integers == integers && last.memory == memory && last.stride == stride, at);
    }

    gives(() => draw(c, 4096, DrawDesc(3, 2, 5, 7)), "Draw", [3, 2, 5, 7, 0], 4096);
    gives(() => draw(c, 0, DrawDesc(3)), "Draw", [3, 1, 0, 0, 0], 0);
    gives(() => drawIndexed(c, 16, indices, IndexType.uint16, DrawIndexedDesc(6, 2, 1, -4, 9)), "DrawIndexed",
        [6, 2, 1, cast(uint) -4, 9], 16, GpuRange.init, 0, VK_INDEX_TYPE_UINT16);
    gives(() => drawIndirect(c, 32, IndirectRange(arguments, 3)), "DrawIndirect2KHR", [3, 0, 0, 0, 0], 32,
        arguments, 16);
    gives(() => drawIndirect(c, 32, IndirectRange(arguments, 3, 64)), "DrawIndirect2KHR", [3, 0, 0, 0, 0], 32,
        arguments, 64);
    gives(() => drawIndexedIndirect(c, 48, indices, IndexType.uint32, IndirectRange(arguments, 2)),
        "DrawIndexedIndirect2KHR", [2, 0, 0, 0, 0], 48, arguments, 20, VK_INDEX_TYPE_UINT32);
    gives(() => dispatch(c, 64, Uint32x3(4, 5, 6)), "Dispatch", [4, 5, 6, 0, 0], 64);
    gives(() => dispatchIndirect(c, 0, arguments), "DispatchIndirect2KHR", [0, 0, 0, 0, 0], 0, arguments);
    if (k.f.caps.meshShading)
        gives(() => drawMesh(c, 80, Uint32x3(4, 5, 6)), "DrawMeshTasksEXT", [4, 5, 6, 0, 0], 80);

    // Of one record the driver is told its width, whatever the stride (RHC6).
    gives(() => drawIndirect(c, 32, IndirectRange(arguments, 1, 4)), "DrawIndirect2KHR", [1, 0, 0, 0, 0], 32,
        arguments, 16);
    gives(() => drawIndexedIndirect(c, 48, indices, IndexType.uint32, IndirectRange(arguments, 1, 64)),
        "DrawIndexedIndirect2KHR", [1, 0, 0, 0, 0], 48, arguments, 20, VK_INDEX_TYPE_UINT32);
    // And over no indices it is bound the device's own, which Vulkan takes (RHB2).
    enum none = GpuRange(1 << 20, 0);
    hooks.commands.length = 0;
    drawIndexedIndirect(c, 48, none, IndexType.uint16, IndirectRange(arguments, 2));
    const given = hooks.commands.all;
    assert(given.length == 3 && given[1].name == "BindIndexBuffer3KHR" && given[2].memory == arguments);
    assert(given[1].memory == GpuRange(st(k.device).noIndices, 64) && given[1].memory.address % 4 == 0);
    assert(given[1].memory.address != 0);
    assert(endCommands(c) == GpuError.none);
}

/// Every command that a count of zero leaves with nothing to do, each zero in turn.
private enum void delegate(CommandBuffer*)[] emptyDraws = [
    (c) => draw(c, 16, DrawDesc(0, 1)),
    (c) => draw(c, 16, DrawDesc(3, 0)),
    (c) => drawIndexed(c, 16, GpuRange(1 << 20, 0), IndexType.uint16, DrawIndexedDesc(0, 1, 7)),
    (c) => drawIndexed(c, 16, GpuRange(1 << 20, 0), IndexType.uint16, DrawIndexedDesc(3, 0)),
    (c) => drawIndirect(c, 16, IndirectRange(GpuRange.init, 0)),
    (c) => drawIndexedIndirect(c, 16, GpuRange(1 << 20, 0), IndexType.uint32, IndirectRange(GpuRange.init, 0)),
];

/// ditto
private enum void delegate(CommandBuffer*)[] emptyMeshes = [
    (c) => drawMesh(c, 16, Uint32x3(0, 1, 1)),
    (c) => drawMesh(c, 16, Uint32x3(1, 0, 1)),
    (c) => drawMesh(c, 16, Uint32x3(1, 1, 0)),
];

/// ditto: of those that belong outside a pass
private enum void delegate(CommandBuffer*)[] emptyOthers = [
    (c) => dispatch(c, 16, Uint32x3(0, 1, 1)),
    (c) => dispatch(c, 16, Uint32x3(1, 0, 1)),
    (c) => dispatch(c, 16, Uint32x3(1, 1, 0)),
    (c) => copyMemory(c, GpuRange(1 << 20, 0), GpuRange(2 << 20, 0)),
];

/// With a direct count of zero a command takes no room, which a full pool shows,
/// leaves no record and reaches no driver (RHG1, RHC8, RHI-D259).
@("rhi.vulkan.passes.empty")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto view = k.view(k.raw(image(16, 8)));
    auto compute = k.pso(ComputePsoDesc(ShaderStage(binary!"root_data.comp", "computeMain")));
    auto raster = k.pso(solid);
    const meshes = k.f.caps.meshShading ? emptyMeshes : [];

    void holds(size_t room, void delegate(CommandBuffer*) before, void delegate(CommandBuffer*) command,
        void delegate(CommandBuffer*) after, GpuError expected, size_t line = __LINE__)
    {
        const at = text(line);
        auto pool = createCommandPool(k.device, CommandPoolDesc(commandBuffers: 1, commands: cast(uint) room));
        scope (exit)
            destroyCommandPool(pool);
        auto c = beginCommands(pool);
        before(c);
        hooks.commands.length = 0;
        const left = st(pool).commandsLeft;
        size_t written;
        foreach (ref r; recordsOf(c))
            ++written;
        command(c);
        if (expected == GpuError.none)
        {
            assert(hooks.commands.length == 0 && st(pool).commandsLeft == left, at);
            foreach (ref r; recordsOf(c))
                --written;
            assert(written == 0, at);
        }
        after(c);
        assert(endCommands(c) == expected, at);
    }

    void outside(CommandBuffer* c) => bindPso(c, compute);
    void inside(CommandBuffer* c)
    {
        beginRenderPass(c, RenderPassDesc([ColorAttachment(view)]));
        bindPso(c, raster);
    }

    void nothing(CommandBuffer* c) {}
    void ends(CommandBuffer* c) => endRenderPass(c);
    foreach (command; emptyOthers)
        holds(1, &outside, command, &nothing, GpuError.none);
    holds(1, &outside, (c) => dispatch(c, 16, Uint32x3(1, 1, 1)), &nothing, GpuError.outOfMemory);
    foreach (command; emptyDraws ~ meshes)
        holds(3, &inside, command, &ends, GpuError.none);
    holds(3, &inside, (c) => draw(c, 16, DrawDesc(1)), &ends, GpuError.outOfMemory);

    // After the end each is the mistake that any command is (RHG1).
    auto c = beginCommands(k.pool);
    assert(endCommands(c) == GpuError.none);
    hooks.commands.length = 0;
    foreach (i, command; emptyDraws ~ meshes ~ emptyOthers)
    {
        const before = k.f.sink.count;
        command(c);
        assert(k.f.sink.count == before + 1, text(i));
    }
    assert(hooks.commands.length == 0);
}

/// Without mesh shading a `drawMesh` of nothing is refused all the same (RHC6).
@("rhi.vulkan.passes.emptyMeshUnsupported")
@system unittest
{
    auto hooks = capturing;
    hooks.hidden = ["meshShader"];
    auto k = Kit.make(Gpu.lavapipe, hooks);
    assert(k.refused((c) => drawMesh(c, 0, Uint32x3.init)) == GpuError.unsupported);
}

/// An indirect draw over no indices runs, its records naming none: what is bound
/// for it is the driver's to take (RHC6, RHB2).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.passes.noIndices." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto image = k.texture(image(4, 4, Format.rgba8Unorm, target | TextureUsage.transferSource));
        auto view = k.view(image);
        auto pso = k.pso(solid);
        auto arguments = cast(DrawIndexedIndirectArguments*) k.upload.cpu;
        arguments[0] = DrawIndexedIndirectArguments(0, 1, 7);
        arguments[1] = DrawIndexedIndirectArguments(3, 0);
        k.run((c) {
            beginRenderPass(c, RenderPassDesc([ColorAttachment(view, LoadOp.clear, StoreOp.store, [0, 1, 0, 1])]));
            bindPso(c, pso);
            drawIndexedIndirect(c, 0, k.local.range(0, 0), IndexType.uint16, IndirectRange(k.upload.range(0, 40), 2));
            drawIndexedIndirect(c, 0, k.local.range(0, 0), IndexType.uint32, IndirectRange(k.upload.range(0, 20), 1, 4));
            endRenderPass(c);
            barrier(c, Stage.colorOutput, Access.colorWrite, Stage.transfer, Access.transferRead);
        });
        foreach (texel; k.read!uint(image, whole(4, 4), 16))
            assert(texel == 0xff00ff00, "nothing is drawn");
    }

/// A PSO is bound where its stages belong.
@("rhi.vulkan.passes.bindPso")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto compute = k.pso(ComputePsoDesc(ShaderStage(binary!"root_data.comp", "computeMain")));
    auto raster = k.pso(solid);
    auto c = beginCommands(k.pool);
    hooks.commands.length = 0;
    bindPso(c, compute);
    bindPso(c, raster);
    foreach (i, pso; [compute, raster])
    {
        const given = hooks.commands.all[i];
        assert(given.name == "BindPipeline" && given.memory.address == cast(ulong) st(pso).native.pipeline);
        assert(given.integers[0] == (i ? VK_PIPELINE_BIND_POINT_GRAPHICS : VK_PIPELINE_BIND_POINT_COMPUTE));
    }
}

/// Each command is written down with what it was given, once, in order, for the
/// debug mode's replay; what has no effect is not.
@("rhi.vulkan.passes.records")
@system unittest
{
    auto hooks = capturing;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto view = k.view(k.raw(image(16, 8)));
    auto deep = k.view(k.raw(image(16, 8, Format.d16Unorm, TextureUsage.depthStencilAttachment)));
    auto pso = k.pso(solid);
    auto state = createDepthStencilState(k.device, DepthStencilDesc.init);
    k.atEnd({ destroyDepthStencilState(state); });
    enum indices = GpuRange(1 << 20, 64), arguments = GpuRange(2 << 20, 256);

    auto c = beginCommands(k.pool);
    setViewport(c, Viewport.init); // no effect
    beginRenderPass(c, RenderPassDesc([ColorAttachment(view, LoadOp.clear)], DepthStencilAttachment(deep),
        Uint32x2(2, 1), Uint32x2.init, false, true));
    bindPso(c, pso);
    setViewport(c, Viewport(1, 2, 3, 4));
    setScissor(c, Scissor(1, 2, 3, 4));
    setDepthStencil(c, state);
    setBlendConstants(c, [1, 2, 3, 4]);
    draw(c, 16, DrawDesc(3));
    drawIndexed(c, 32, indices, IndexType.uint32, DrawIndexedDesc(3));
    drawIndirect(c, 48, IndirectRange(arguments, 2));
    draw(c, 48, DrawDesc(3, 0)); // nothing
    drawIndexedIndirect(c, 64, indices, IndexType.uint32, IndirectRange(arguments, 1));
    drawMesh(c, 80, Uint32x3(1, 2, 3));
    endRenderPass(c);
    dispatch(c, 96, Uint32x3(4, 5, 6));
    dispatchIndirect(c, 112, arguments);
    assert(endCommands(c) == GpuError.none);

    const(CommandRecord)[] all;
    foreach (ref r; recordsOf(c))
        all ~= r;
    with (CommandKind)
        assert(all.map!(r => r.kind).equal([beginRenderPass, bindPso, setViewport, setScissor, setDepthStencil,
            setBlendConstants, draw, drawIndexed, drawIndirect, drawIndexedIndirect, drawMesh, endRenderPass, dispatch,
            dispatchIndirect]));
    const pass = all[0].pass;
    assert(pass.colorCount == 1 && pass.colors[0].view is view && pass.colors[0].load == LoadOp.clear);
    assert(pass.depthStencil.view is deep && pass.offset == Uint32x2(2, 1) && pass.extent == Uint32x2(14, 7));
    assert(pass.suspends && !pass.resumes);
    auto second = beginCommands(k.pool);
    beginRenderPass(second, RenderPassDesc(colors: [ColorAttachment(view)], resumes: true));
    endRenderPass(second);
    assert(endCommands(second) == GpuError.none);
    assert(recordsOf(second).front.pass.resumes && !recordsOf(second).front.pass.suspends);
    assert(all[1].pso is pso && all[2].viewport == Viewport(1, 2, 3, 4) && all[3].scissor == Scissor(1, 2, 3, 4));
    assert(all[4].depthStencil is state && all[5].blendConstants == [1f, 2, 3, 4]);
    foreach (i, root; [6: 16, 7: 32, 8: 48, 9: 64, 10: 80, 12: 96, 13: 112])
        assert(all[i].root == root);
    assert(all[6].draw == DrawDesc(3) && all[7].drawIndexed == DrawIndexedDesc(3));
    assert(all[7].indices == indices && all[9].indices == indices && all[7].indexType == IndexType.uint32);
    assert(all[8].arguments == IndirectRange(arguments, 2) && all[9].arguments.count == 1);
    assert(all[10].groups == Uint32x3(1, 2, 3) && all[12].groups == Uint32x3(4, 5, 6));
    assert(all[13].arguments.arguments == arguments);
}

/// What is wrong with the root of a command: RHP11's rules, computed from the
/// records and a list of what is live, apart from any driver.
enum RootFault : ubyte
{
    none,
    missing, /// Null, under a PSO that reads one.
    misaligned,
    outside, /// In no live heap.
}

/// The fault of each draw's and dispatch's root, in order.
private RootFault[] rootFaults(CommandBuffer* c, uint alignment, scope const GpuRange[] live) @system
{
    const(Pso)*[2] bound; // by bind point
    RootFault[] faults;
    foreach (ref r; recordsOf(c))
        with (CommandKind) switch (r.kind)
        {
            case bindPso:
                bound[st(cast(Pso*) r.pso).bindPoint == VK_PIPELINE_BIND_POINT_COMPUTE] = r.pso;
                break;
            case draw: case drawIndexed: case drawIndirect: case drawIndexedIndirect: case drawMesh:
            case dispatch: case dispatchIndirect:
                const pso = bound[r.kind == dispatch || r.kind == dispatchIndirect];
                const reads = st(cast(Pso*) pso).readsRoot;
                faults ~= r.root == 0 ? (reads ? RootFault.missing : RootFault.none)
                    : r.root % alignment ? RootFault.misaligned
                    : live.any!(h => r.root - h.address < h.size) ? RootFault.none : RootFault.outside;
                break;
            default:
        }
    return faults;
}

/// Roots at a heap's base plus 4, and null after a valid one, are found in the
/// records and never reach a driver; the null root a PSO may have is pushed as
/// null, not left to the draw before (RHP11, oracle 26).
@("rhi.vulkan.passes.roots")
@system unittest
{
    static foreach (gpu; [Gpu.discrete, Gpu.lavapipe])
    {{
        auto hooks = capturing;
        auto k = Kit.make(gpu, hooks);
        const live = [k.local.range(0, 4096)];
        const base = live[0].address, alignment = k.f.caps.rootAlignment;
        assert(alignment >= 16 && base % alignment == 0);
        auto reads = k.pso(ComputePsoDesc(ShaderStage(binary!"root_data.comp", "computeMain")));
        auto rooted = solid;
        rooted.readsRoot = true;
        auto reads2 = k.pso(rooted);
        auto none = k.pso(solid);
        auto view = k.view(k.raw(image(16, 8)));
        auto c = beginCommands(k.pool);
        enum one = Uint32x3(1, 1, 1);

        bindPso(c, reads);
        dispatch(c, base, one);
        dispatch(c, base + 4, one);
        dispatch(c, 0, one);
        dispatch(c, base + alignment, one);
        dispatch(c, base + live[0].size, one);
        beginRenderPass(c, RenderPassDesc([ColorAttachment(view)]));
        bindPso(c, reads2);
        draw(c, base, DrawDesc(3));
        draw(c, 0, DrawDesc(3));
        draw(c, base + 4, DrawDesc(3));
        bindPso(c, none);
        hooks.commands.length = 0;
        draw(c, base, DrawDesc(3));
        draw(c, 0, DrawDesc(3));
        ulong[] pushed;
        foreach (ref n; hooks.commands.all)
            if (n.name == "PushDataEXT")
                pushed ~= n.memory.address;
        assert(pushed == [base, 0], "the null root is pushed, and not the draw's before");
        endRenderPass(c);
        dispatch(c, 0, one); // the compute PSO still reads one
        assert(endCommands(c) == GpuError.none, "an error of the program's, which the debug mode reports");
        with (RootFault)
            assert(rootFaults(c, alignment, live) == [none, misaligned, missing, none, outside,
                none, missing, misaligned, none, none, missing]);
    }}
}
