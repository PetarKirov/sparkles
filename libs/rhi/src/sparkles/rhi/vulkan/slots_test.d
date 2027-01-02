/**
What a shader finds in the slots of the descriptor heaps and behind its root
($(LINK2 ../../../../../docs/specs/rhi/descriptors.md, descriptors), RHD2 to
RHD8; $(LINK2 ../../../../../docs/specs/rhi/pipelines.md, pipelines), RHP11 and
RHP12; $(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 29
and 31).
*/
module sparkles.rhi.vulkan.slots_test;

version (unittest):

import std.algorithm.comparison : equal;
import std.algorithm.iteration : filter, fold, map;
import std.algorithm.sorting : sort;
import std.array : array;
import std.conv : text;
import std.math : abs;
import std.range : iota;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.hooks : TestHooks;
import sparkles.rhi.vulkan.kit_test : Kit, whole;
import sparkles.rhi.vulkan.scenes_test : Canvas, combined, everything, scenePso, settle;
import sparkles.rhi.vulkan.shaders_test : AtomicsRoot, binary, SlotsRoot, SlotUse;
import sparkles.vulkan.vulkan_c : VK_ERROR_OUT_OF_HOST_MEMORY;

private:

/// The shader that uses one slot, with a heap of each kind.
package(sparkles.rhi) struct Slots
{
    enum capacity = 8;
    Kit* k;
    TextureDescriptorHeap* textures;
    SamplerDescriptorHeap* samplers;
    Pso* pso;

    static Slots make(ref Kit k)
    {
        Slots s = { k: &k, textures: createTextureDescriptorHeap(k.device, capacity),
            samplers: createSamplerDescriptorHeap(k.device, capacity) };
        assert(s.textures && s.samplers);
        k.atEnd({
            destroyTextureDescriptorHeap(s.textures);
            destroySamplerDescriptorHeap(s.samplers);
        });
        s.pso = k.pso(ComputePsoDesc(ShaderStage(binary!"slots.comp", "computeMain", Uint32x3(1, 1, 1))));
        return s;
    }

    /// Dispatches one use, whose result goes to place `i` of the output.
    void dispatch(CommandBuffer* c, size_t i, SlotUse use, uint slot, float[4] value = 0)
    {
        import sparkles.rhi : dispatch;

        // The root at the least offset there is (RHP11).
        const at = k.f.caps.rootAlignment * (1 + i * 16);
        *cast(SlotsRoot*) &k.upload.cpu[at] = SlotsRoot(GpuPointer!Float4(k.local.address + i * 16), slot, 0, use,
            value: Float4(value));
        dispatch(c, k.upload.address + at, Uint32x3(1, 1, 1));
    }

    /// One use, and what it read.
    float[4] use(SlotUse use, uint slot = 0, float[4] value = 0)
        => several((c) => dispatch(c, 0, use, slot, value), 1)[0];

    /// Several, recorded by `record`.
    float[4][] several(scope void delegate(CommandBuffer*) record, size_t count)
    {
        k.run((c) {
            settle(c);
            setTextureDescriptorHeap(c, textures);
            setSamplerDescriptorHeap(c, samplers);
            bindPso(c, pso);
            record(c);
            settle(c);
            copyMemory(c, k.back.range(0, count * 16), k.local.range(0, count * 16));
            barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
        });
        return (cast(float[4][]) k.back.cpu[0 .. count * 16]).dup;
    }
}

enum TextureUsage both = TextureUsage.sampled | TextureUsage.storage | TextureUsage.transferDestination;
enum storage = TextureDescriptorDesc(TextureDescriptorKind.storage);

/// The colour number `i`, of zeros and ones.
float[4] colorOf(uint i) => [i & 1, i >> 1 & 1, i >> 2 & 1, 1];

/// A texture of one texel, of that colour.
Texture* dot(ref Kit k, uint i, TextureHeap heap, ulong at)
{
    TextureDesc desc = { extent: Uint32x3(1, 1, 1), usage: both };
    auto t = createTexture(k.device, desc, heap, at);
    assert(t !is null);
    const color = colorOf(i);
    ubyte[4] texel;
    foreach (j, ref b; texel)
        b = cast(ubyte)(color[j] * 255);
    k.run((c) {
        settle(c);
        initializeTexture(c, t);
        settle(c);
    });
    k.fill(t, whole(1, 1), texel[]);
    return t;
}

/// A slot serves as what it was last written as, in both directions, though the
/// texture it held before is gone; a failed write leaves what was there, and a
/// copy takes the kind along (RHD3, RHD4, RHD8).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.slots.kinds." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto hooks = new TestHooks;
        auto k = Kit.make(gpu, hooks);
        auto slots = Slots.make(k);
        TextureDesc desc = { extent: Uint32x3(1, 1, 1), usage: both };
        const needs = getTextureSizeAlign(k.device, desc);
        const stride = (needs.size + needs.alignment - 1) / needs.alignment * needs.alignment;
        auto heap = createTextureHeap(k.device, 7 * stride);
        Texture*[7] t;
        foreach (uint i, ref each; t)
            each = dot(k, i + 1, heap, i * stride);
        k.atEnd({
            foreach (each; t)
                destroyTexture(each);
            destroyTextureHeap(heap);
        });
        alias write = (slot, i, d) => assert(writeTextureDescriptor(slots.textures, slot, t[i], d) == GpuError.none);
        enum sampled = TextureDescriptorDesc.init;
        void drop(size_t i)
        {
            destroyTexture(t[i]);
            t[i] = null;
        }

        // Sampled, then storage of another texture, then sampled of that.
        write(0, 0, sampled);
        assert(slots.use(SlotUse.load) == colorOf(1));
        write(0, 1, storage);
        drop(0);
        assert(slots.use(SlotUse.loadStorage) == colorOf(2));
        cast(void) slots.use(SlotUse.store, 0, colorOf(5));
        write(0, 1, sampled);
        assert(slots.use(SlotUse.load) == colorOf(5));
        // Storage first, and then sampled of another.
        write(1, 2, storage);
        assert(slots.use(SlotUse.loadStorage, 1) == colorOf(3));
        write(1, 3, sampled);
        drop(2);
        assert(slots.use(SlotUse.load, 1) == colorOf(4));

        // A rewrite that fails leaves the kind and the view.
        write(2, 4, sampled);
        write(3, 5, storage);
        foreach (slot; [2, 3])
        {
            hooks.inject("WriteResourceDescriptorsEXT", VK_ERROR_OUT_OF_HOST_MEMORY);
            assert(writeTextureDescriptor(slots.textures, slot, t[6], slot == 2 ? storage : sampled)
                == GpuError.outOfMemory);
        }
        assert(slots.use(SlotUse.load, 2) == colorOf(5) && slots.use(SlotUse.loadStorage, 3) == colorOf(6));
        write(2, 6, sampled);
        assert(slots.use(SlotUse.load, 2) == colorOf(7), "a rewrite of the same kind");

        // Slots 1, 2 and 3 over 2, 3 and 4, kinds and all.
        assert(copyTextureDescriptors(slots.textures, 2, slots.textures, 1, 3) == GpuError.none);
        const got = slots.several((c) {
            static immutable SlotUse[4] uses = [SlotUse.load, SlotUse.load, SlotUse.load, SlotUse.loadStorage];
            foreach (i, use; uses)
                slots.dispatch(c, i, use, cast(uint) i + 1);
        }, 4);
        assert(got == [colorOf(4), colorOf(4), colorOf(7), colorOf(6)], text(got));
    }

/// Of a texture with depth and stencil a slot reads the aspect it names, and
/// depth where it names none (RHD8).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.slots.aspects." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto slots = Slots.make(k);
        TextureDesc desc = { extent: Uint32x3(4, 4, 1), format: combined(k),
            usage: TextureUsage.sampled | TextureUsage.depthStencilAttachment };
        auto t = k.texture(desc);
        auto view = k.view(t);
        k.run((c) {
            settle(c);
            beginRenderPass(c, RenderPassDesc(depthStencil: DepthStencilAttachment(view, LoadOp.clear, StoreOp.store,
                0.25, LoadOp.clear, StoreOp.store, 77)));
            endRenderPass(c);
        });
        foreach (uint i, aspect; [TextureAspect.automatic, TextureAspect.depth, TextureAspect.stencil])
            assert(writeTextureDescriptor(slots.textures, i, t, TextureDescriptorDesc(aspect: aspect)) == GpuError.none);
        assert(abs(slots.use(SlotUse.load, 0)[0] - 0.25) < 1e-6 && abs(slots.use(SlotUse.load, 1)[0] - 0.25) < 1e-6);
        const stencil = slots.use(SlotUse.loadWhole, 2);
        assert((cast(const(uint)[]) stencil[])[0] == 77);
    }

/// The heap set last is the one a dispatch indexes, and it stays set over a
/// render pass (RHD6, RHC10).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.slots.switchedHeap." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto slots = Slots.make(k);
        auto canvas = Canvas.make(k);
        auto other = createTextureDescriptorHeap(k.device, 1);
        auto otherSamplers = createSamplerDescriptorHeap(k.device, 1);
        TextureDesc desc = { extent: Uint32x3(2, 1, 1), usage: both };
        auto a = k.texture(desc), b = k.texture(desc);
        k.fill(a, whole(2, 1), [0xff00_0000u, 0xffff_ffffu]);
        k.fill(b, whole(2, 1), [0xff00_00ffu, 0xff00_ff00u]);
        SamplerDesc nearest = { minFilter: Filter.nearest, magFilter: Filter.nearest, mipFilter: Filter.nearest };
        bool ok = other && otherSamplers && writeTextureDescriptor(slots.textures, 0, a) == GpuError.none
            && writeTextureDescriptor(other, 0, b) == GpuError.none
            && writeSampler(slots.samplers, 0) == GpuError.none
            && writeSampler(otherSamplers, 0, nearest) == GpuError.none;
        assert(ok);
        const got = slots.several((c) {
            slots.dispatch(c, 0, SlotUse.load, 0);
            setTextureDescriptorHeap(c, other);
            slots.dispatch(c, 1, SlotUse.load, 0);
            beginRenderPass(c, canvas.pass);
            endRenderPass(c);
            bindPso(c, slots.pso);
            slots.dispatch(c, 2, SlotUse.load, 0);
            setTextureDescriptorHeap(c, slots.textures);
            slots.dispatch(c, 3, SlotUse.sample, 0); // half-way, by weight
            setSamplerDescriptorHeap(c, otherSamplers);
            slots.dispatch(c, 4, SlotUse.sample, 0); // one or the other
        }, 5);
        destroyTextureDescriptorHeap(other);
        destroySamplerDescriptorHeap(otherSamplers);
        assert(got[0] == [0f, 0, 0, 1] && got[1] == [1f, 0, 0, 1] && got[2] == got[1]);
        assert(got[3][0] > 0.4 && got[3][0] < 0.6 && (got[4][0] == 0 || got[4][0] == 1), text(got));
    }

/// A texture is magnified at its first level and minified past it, each by the
/// filter the sampler names, and every level is within a sampler's reach.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.slots.filters." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        auto slots = Slots.make(k);
        TextureDesc desc = { extent: Uint32x3(4, 1, 1), mipLevels: 2, usage: both };
        auto t = k.texture(desc);
        k.fill(t, whole(4, 1), [0xff00_0000u, 0xff00_0000u, 0xffff_ffffu, 0xffff_ffffu]);
        k.fill(t, whole(2, 1, 1), [0xff00_00ffu, 0xff00_ff00u]); // red and green
        assert(writeTextureDescriptor(slots.textures, 0, t) == GpuError.none);
        foreach (linear; [false, true])
        {
            SamplerDesc sampler = { magFilter: linear ? Filter.linear : Filter.nearest,
                minFilter: linear ? Filter.nearest : Filter.linear, mipFilter: Filter.nearest };
            assert(writeSampler(slots.samplers, 0, sampler) == GpuError.none);
            static bool half(float value) => value > 0.45 && value < 0.55;
            static bool sharp(float value) => value == 0 || value == 1;
            const first = slots.use(SlotUse.sample), second = slots.use(SlotUse.sample, 0, [1, 0, 0, 0]);
            assert(linear ? half(first[2]) : sharp(first[2]), text(linear, first));
            assert(second[2] == 0 && (linear ? sharp(second[0]) : half(second[0])) && second[0] + second[1] > 0.99,
                text(linear, second));
        }
        // Between two levels, by weight or the nearer one.
        foreach (blended; [false, true])
        {
            SamplerDesc sampler = { magFilter: Filter.nearest, minFilter: Filter.linear,
                mipFilter: blended ? Filter.linear : Filter.nearest };
            assert(writeSampler(slots.samplers, 0, sampler) == GpuError.none);
            const blue = slots.use(SlotUse.sample, 0, [0.75, 0, 0, 0])[2];
            assert(blended ? blue > 0.1 && blue < 0.15 : blue == 0, text(blended, blue));
        }
    }

/// Every atomic of RHP12, by invocations of several workgroups on one word: the
/// final value is what any order gives, and each got what some order gives it. On
/// a compute-only queue too, where there is one (RHC10).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.slots.atomics." ~ __traits(identifier, gpu))
    @system unittest
    {
        foreach (queue; 0 .. gpu == Gpu.discrete ? 2 : 1)
            atomics(gpu, queue);
    }

void atomics(Gpu gpu, uint queue)
{
    auto k = Kit.make(gpu, null, DeviceDesc(computeQueues: queue), queue);
    assert(k.f.caps.atomics32);
    auto pso = k.pso(ComputePsoDesc(ShaderStage(binary!"atomics.comp", "computeMain", Uint32x3(64, 1, 1))));
    enum uint n = 256, ops = 10;
    static immutable uint[ops] initial = [5, 1000, 0, uint.max, 0, uint.max, 0, 0, 7, cast(uint) -1000];
    enum rootAt = 256, previousAt = 256;
    k.upload.cpu[0 .. ops * 4] = cast(const(ubyte)[]) initial[];
    *cast(AtomicsRoot*) &k.upload.cpu[rootAt] = AtomicsRoot(GpuPointer!uint(k.local.address),
        GpuPointer!uint(k.local.address + previousAt), n);
    enum bytes = previousAt + ops * n * 4;
    k.run((c) {
        copyMemory(c, k.local.range(0, ops * 4), k.upload.range(0, ops * 4));
        settle(c);
        bindPso(c, pso);
        dispatch(c, k.upload.address + rootAt, Uint32x3(n / 64, 1, 1));
        settle(c);
        copyMemory(c, k.back.range(0, bytes), k.local.range(0, bytes));
        barrier(c, Stage.transfer, Access.transferWrite, Stage.host, Access.hostRead);
    });
    const last = cast(const(uint)[]) k.back.cpu[0 .. ops * 4];
    const(uint)[] got(size_t op) => (cast(const(uint)[]) k.back.cpu[previousAt .. bytes])[op * n .. (op + 1) * n];

    // Add: what each got, and what it left, are the sums of one order.
    const sums = got(0).dup.sort.array;
    uint at = initial[0];
    bool[n + 1] seen;
    foreach (i, sum; sums)
    {
        assert(sum == at);
        const next = i + 1 < n ? sums[i + 1] : last[0];
        assert(next > at && next - at <= n && !seen[next - at]);
        seen[next - at] = true;
        at = next;
    }
    // Exchange: one chain through every value.
    assert((got(1) ~ last[1]).dup.sort.equal((iota(1u, n + 1).array ~ initial[1]).sort));
    // Compare-exchange: one of them found the zero.
    assert(got(2).filter!(v => v == 0).array.length == 1 && last[2] >= 1 && last[2] <= n);
    foreach (i, v; got(2))
        assert(v == 0 ? last[2] == i + 1 : v == last[2]);
    // Minimum and maximum, unsigned and signed.
    assert(last[3] == 0 && last[4] == n - 1);
    assert(cast(int) last[8] == -int(n - 1) && cast(int) last[9] == -1);
    foreach (i; 0 .. n)
    {
        assert(got(3)[i] == uint.max || got(3)[i] < n);
        assert(got(4)[i] < n);
        assert(cast(int) got(8)[i] == 7 || cast(int) got(8)[i] <= 0 && cast(int) got(8)[i] > -int(n));
        assert(cast(int) got(9)[i] == -1000 || cast(int) got(9)[i] < 0 && cast(int) got(9)[i] >= -int(n));
    }
    // Each bit cleared, set, and flipped n / 32 times: an even number.
    assert(last[5] == 0 && last[6] == uint.max && last[7] == 0);
    foreach (bit; 0 .. 32)
    {
        // Of those that touch a bit, one finds it as it was.
        auto mine = iota(0, n).filter!(i => i % 32 == bit);
        assert(mine.filter!(i => got(5)[i] >> bit & 1).array.length == 1);
        assert(mine.filter!(i => !(got(6)[i] >> bit & 1)).array.length == 1);
        assert(mine.filter!(i => got(7)[i] >> bit & 1).array.length == n / 64);
    }
}

/// No command and no descriptor write asks the host for memory (RHG8, RHC11,
/// oracle 29).
@("rhi.vulkan.slots.noAllocation")
@system unittest
{
    import sparkles.rhi.host : allocations;

    auto k = Kit.make(Gpu.lavapipe, null, DeviceDesc.init, 0, CommandPoolDesc(timestamps: 4));
    auto slots = Slots.make(k);
    auto canvas = Canvas.make(k, deep: true);
    auto desc = scenePso(ColorTargetDesc(Format.rgba8Unorm));
    desc.depthStencilFormat = combined(k);
    auto pso = k.pso(desc);
    auto state = createDepthStencilState(k.device, DepthStencilDesc.init);
    k.atEnd({ destroyDepthStencilState(state); });
    TextureDesc image = { extent: Uint32x3(4, 4, 1), usage: both | TextureUsage.transferSource };
    auto a = k.texture(image), b = k.texture(image), fresh = k.raw(image);
    k.upload.cpu[0 .. 1 << 20] = 0;
    const root = canvas.root([everything], [[1, 1, 1, 1]], [0.5]);
    const indices = k.upload.range(1 << 16, 12), zeros = k.upload.range(1 << 17, 64);
    auto pass = canvas.pass;
    const region = whole(4, 4);
    const before = allocations;
    bool ok = writeTextureDescriptor(slots.textures, 0, a) == GpuError.none
        && copyTextureDescriptors(slots.textures, 1, slots.textures, 0, 1) == GpuError.none
        && writeSampler(slots.samplers, 0) == GpuError.none
        && copySamplers(slots.samplers, 1, slots.samplers, 0, 1) == GpuError.none;
    foreach (round; 0 .. 3)
    {
        auto c = beginCommands(k.pool);
        settle(c);
        if (round == 0)
            initializeTexture(c, fresh);
        settle(c);
        copyMemory(c, k.local.range(0, 64), k.upload.range(0, 64));
        copyMemoryToTexture(c, a, region, k.upload.range(0, 64));
        settle(c);
        copyTexture(c, b, region, a, region);
        settle(c);
        blitTexture(c, fresh, region, b, region);
        settle(c);
        copyTextureToMemory(c, k.back.range(0, 64), fresh, region);
        setTextureDescriptorHeap(c, slots.textures);
        setSamplerDescriptorHeap(c, slots.samplers);
        bindPso(c, slots.pso);
        slots.dispatch(c, 4000, SlotUse.sample, 1);
        dispatchIndirect(c, k.upload.address, zeros);
        settle(c);
        writeTimestamp(c, 0, Stage.compute);
        beginRenderPass(c, pass);
        bindPso(c, pso);
        setViewport(c, Viewport(0, 0, 8, 8));
        setScissor(c, Scissor(0, 0, 8, 8));
        setDepthStencil(c, state);
        setBlendConstants(c, [0, 0, 0, 0]);
        draw(c, root, DrawDesc(3));
        drawIndexed(c, root, indices, IndexType.uint32, DrawIndexedDesc(3));
        drawIndirect(c, root, IndirectRange(zeros, 2));
        drawIndexedIndirect(c, root, indices, IndexType.uint16, IndirectRange(zeros, 2));
        endRenderPass(c);
        ok &= endCommands(c) == GpuError.none;
        k.go(c);
        ok &= !readTimestamp(c, 0).isNull && resetCommandPool(k.pool) == GpuError.none;
    }
    assert(ok && allocations == before);
}
