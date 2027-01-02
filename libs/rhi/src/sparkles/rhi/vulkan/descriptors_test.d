/**
Descriptor heaps as the host sees them: their shape, what a slot holds after a
write, a copy and a failure
($(LINK2 ../../../../../docs/specs/rhi/descriptors.md, descriptor heaps)).
What shaders read through them is tested with the pipelines.
*/
module sparkles.rhi.vulkan.descriptors_test;

version (unittest):

import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.hooks : NativeCommand, TestHooks;
import sparkles.rhi.vulkan.kit_test : Kit;
import sparkles.rhi.vulkan.state : st;
import sparkles.vulkan.vulkan_c;

private:

/// The bytes of a slot where the GPU reads them.
const(ubyte)[] bytesOf(T)(T* heap, uint slot)
{
    auto h = st(heap);
    return h.mapped[slot * h.stride .. (slot + 1) * h.stride].dup;
}

/// The heaps of a test, which ends with them.
TextureDescriptorHeap* textures(ref Kit k, uint capacity)
{
    auto heap = createTextureDescriptorHeap(k.device, capacity);
    assert(heap !is null, k.f.sink.last.idup);
    k.atEnd({ destroyTextureDescriptorHeap(heap); });
    return heap;
}

/// ditto
SamplerDescriptorHeap* samplers(ref Kit k, uint capacity)
{
    auto heap = createSamplerDescriptorHeap(k.device, capacity);
    assert(heap !is null, k.f.sink.last.idup);
    k.atEnd({ destroySamplerDescriptorHeap(heap); });
    return heap;
}

/// Heaps of every size are bound where the driver wants them: at its alignment,
/// with its reserved range behind the slots and inside the buffer.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.descriptors.heaps." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto hooks = new TestHooks;
        hooks.commands.items = new NativeCommand[64];
        auto k = Kit.make(gpu, hooks);
        auto d = st(k.device);
        foreach (uint capacity; [1, 3, 5, 1000, 4000])
        {
            auto t = k.textures(capacity * 16), s = k.samplers(capacity);
            hooks.commands.length = 0;
            k.run((c) {
                setTextureDescriptorHeap(c, t);
                setSamplerDescriptorHeap(c, s);
            });
            const made = hooks.commands.all;
            assert(made.length == 3 && made[1].kind == NativeCommand.Kind.textureHeap
                && made[2].kind == NativeCommand.Kind.samplerHeap);
            foreach (i, state; [st(t), st(s)])
            {
                const shape = d.descriptorShapes[i], bound = made[1 + i];
                assert(state.capacity == capacity * (i ? 1 : 16) && state.stride == shape.stride);
                assert(bound.heap.address == state.address && bound.heap.address % shape.heapAlignment == 0);
                assert(bound.reserved.address >= state.capacity * state.stride, "the slots are the program's");
                assert(bound.reserved.address % shape.slotAlignment == 0 && bound.reserved.size == shape.reserved);
                assert(bound.reserved.address + bound.reserved.size == bound.heap.size);
            }
        }
    }

/// A slot holds what its last write named, whatever it held: the texture, its
/// part, and the kind (RHD2, RHD8).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.descriptors.writes." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        enum both = TextureUsage.sampled | TextureUsage.storage;
        auto array = k.texture(TextureDesc(type: TextureType.twoDArray, extent: Uint32x3(16, 16, 1), mipLevels: 3,
            slices: 4, mutableFormat: true, usage: both));
        auto other = k.texture(TextureDesc(extent: Uint32x3(16, 16, 1), usage: both));
        auto cube = k.texture(TextureDesc(type: TextureType.cube, extent: Uint32x3(16, 16, 1), slices: 6));
        auto deep = k.texture(TextureDesc(type: TextureType.threeD, extent: Uint32x3(16, 16, 4), usage: both));
        auto depth = k.texture(TextureDesc(extent: Uint32x3(16, 16, 1), format: Format.d16Unorm,
            usage: TextureUsage.sampled | TextureUsage.depthStencilAttachment));
        auto slots = k.textures(3), fresh = k.textures(1);

        static struct Write
        {
            Texture* texture;
            TextureDescriptorDesc desc;
        }

        enum storage = TextureDescriptorKind.storage;
        const writes = [
            Write(array), Write(array, TextureDescriptorDesc(baseMip: 1)),
            Write(array, TextureDescriptorDesc(mipCount: 2)), Write(array, TextureDescriptorDesc(baseSlice: 1)),
            Write(array, TextureDescriptorDesc(sliceCount: 2)), Write(array, TextureDescriptorDesc(storage)),
            Write(array, TextureDescriptorDesc(storage, baseMip: 2)),
            Write(array, TextureDescriptorDesc(format: Format.rgba8Srgb)),
            Write(other), Write(other, TextureDescriptorDesc(storage)), Write(cube), Write(deep), Write(depth),
            Write(depth, TextureDescriptorDesc(aspect: TextureAspect.depth)),
        ];
        const(ubyte)[][] seen;
        foreach (i, write; writes)
        {
            auto texture = cast(Texture*) write.texture;
            const left = slots.bytesOf(0), right = slots.bytesOf(2);
            assert(writeTextureDescriptor(slots, 1, texture, write.desc) == GpuError.none, text(i));
            assert(slots.bytesOf(0) == left && slots.bytesOf(2) == right, "a write leaves the neighbours");
            // The same as in a heap that held nothing.
            assert(writeTextureDescriptor(fresh, 0, texture, write.desc) == GpuError.none);
            assert(slots.bytesOf(1) == fresh.bytesOf(0));
            seen ~= slots.bytesOf(1);
        }
        foreach (i, a; seen[0 .. $ - 2])
            foreach (j, b; seen[0 .. i])
                // A driver may make one of a sampled and a storage view.
                assert(a != b || writes[i].desc.kind != writes[j].desc.kind,
                    text("writes ", i, " and ", j, " made one descriptor"));
        assert(seen[$ - 1] == seen[$ - 2], "a depth texture's slot reads the depth");

        auto s = k.samplers(3);
        const(ubyte)[][] samplersSeen;
        foreach (desc; [SamplerDesc.init, SamplerDesc(minFilter: Filter.nearest), SamplerDesc(magFilter: Filter.nearest),
                SamplerDesc(mipFilter: Filter.nearest), SamplerDesc(addressU: AddressMode.clampToEdge),
                SamplerDesc(addressV: AddressMode.clampToEdge), SamplerDesc(addressW: AddressMode.mirroredRepeat),
                SamplerDesc(compareEnabled: true), SamplerDesc(compareEnabled: true, compare: CompareOp.greater)])
        {
            assert(writeSampler(s, 1, desc) == GpuError.none);
            foreach (earlier; samplersSeen)
                assert(s.bytesOf(1) != earlier, text(desc));
            samplersSeen ~= s.bytesOf(1);
        }
        const before = s.bytesOf(1);
        const error = writeSampler(s, 1, SamplerDesc(anisotropic: true));
        assert(error == (k.f.caps.samplerAnisotropy ? GpuError.none : GpuError.unsupported));
        assert((s.bytesOf(1) == before) == (error != GpuError.none));
    }

/// Copies between heaps and within one act as if the source were read first, in
/// either direction: the slots follow a model of them (RHD2).
@("rhi.vulkan.descriptors.copies")
@system unittest
{
    import std.random : Random, uniform;

    auto k = Kit.make(Gpu.lavapipe);
    enum uint capacity = 24;
    auto texture = k.texture(TextureDesc(type: TextureType.twoDArray, extent: Uint32x3(4, 4, 1), slices: capacity));
    TextureDescriptorHeap*[2] t = [k.textures(capacity), k.textures(capacity)];
    SamplerDescriptorHeap*[2] s = [k.samplers(capacity), k.samplers(capacity)];
    const(ubyte)[][capacity][2][2] model; // [samplers or textures][heap][slot]
    foreach (i; 0 .. 2)
        foreach (uint slot; 0 .. capacity)
        {
            assert(writeTextureDescriptor(t[i], slot, texture, TextureDescriptorDesc(baseSlice: slot,
                sliceCount: i ? 1 : 0)) == GpuError.none);
            assert(writeSampler(s[i], slot, SamplerDesc(compare: cast(CompareOp)(slot % 8), compareEnabled: true,
                addressU: cast(AddressMode)(slot / 8), addressV: cast(AddressMode) i)) == GpuError.none);
            model[0][i][slot] = t[i].bytesOf(slot);
            model[1][i][slot] = s[i].bytesOf(slot);
        }
    auto random = Random(7);
    foreach (_; 0 .. 400)
    {
        const to = uniform(0, 2, random), from = uniform(0, 2, random), kind = uniform(0, 2, random);
        const count = uniform(0, capacity + 1, random);
        const a = uniform(0, capacity - count + 1, random), b = uniform(0, capacity - count + 1, random);
        assert((kind ? copySamplers(s[to], a, s[from], b, count) : copyTextureDescriptors(t[to], a, t[from], b, count))
            == GpuError.none);
        const source = model[kind][from][b .. b + count].dup;
        foreach (i, bytes; source)
            model[kind][to][a + i] = bytes;
        foreach (i; 0 .. 2)
            foreach (uint slot; 0 .. capacity)
                assert(model[0][i][slot] == t[i].bytesOf(slot) && model[1][i][slot] == s[i].bytesOf(slot));
    }
}

/// A native write that fails is reported and leaves the slot as it was, whatever
/// the driver had written by then (RHD3).
@("rhi.vulkan.descriptors.failedWrite")
@system unittest
{
    static struct Case
    {
        VkResult result;
        GpuError error;
    }

    foreach (at; [Case(VK_ERROR_OUT_OF_HOST_MEMORY, GpuError.outOfMemory),
            Case(VK_ERROR_OUT_OF_DEVICE_MEMORY, GpuError.outOfMemory),
            Case(VK_ERROR_TOO_MANY_OBJECTS, GpuError.outOfMemory), Case(VK_ERROR_UNKNOWN, GpuError.deviceLost),
            Case(VK_ERROR_DEVICE_LOST, GpuError.deviceLost)])
        foreach (sampler; [false, true])
            foreach (written; [false, true])
            {
                auto hooks = new TestHooks;
                auto k = Kit.make(Gpu.lavapipe, hooks);
                auto a = k.texture(TextureDesc.init), b = k.texture(TextureDesc(extent: Uint32x3(2, 2, 1)));
                auto t = k.textures(2);
                auto s = k.samplers(2);
                assert(writeTextureDescriptor(t, 1, a) == GpuError.none);
                assert(writeSampler(s, 1, SamplerDesc.init) == GpuError.none);
                const before = sampler ? s.bytesOf(1) : t.bytesOf(1);
                const call = sampler ? "WriteSamplerDescriptorsEXT" : "WriteResourceDescriptorsEXT";
                GpuError write() => sampler ? writeSampler(s, 1, SamplerDesc(minFilter: Filter.nearest))
                    : writeTextureDescriptor(t, 1, b);
                hooks.inject(call, at.result, after: written);
                assert(write() == at.error && k.f.sink.said("vk" ~ call));
                assert(deviceStatus(k.device).lost == (at.error == GpuError.deviceLost));
                assert((sampler ? s.bytesOf(1) : t.bytesOf(1)) == before);
                // A copy takes what the slot holds, not what the write left behind.
                const copied = sampler ? copySamplers(s, 0, s, 1) : copyTextureDescriptors(t, 0, t, 1);
                if (at.error == GpuError.deviceLost)
                {
                    assert(copied == GpuError.deviceLost && write() == GpuError.deviceLost);
                    continue;
                }
                assert(copied == GpuError.none && (sampler ? s.bytesOf(0) : t.bytesOf(0)) == before);
                assert(write() == GpuError.none && (sampler ? s.bytesOf(1) : t.bytesOf(1)) != before);
            }
}

/// What no slot can hold is refused, and changes nothing (RHD1, RHD8).
@("rhi.vulkan.descriptors.refusals")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    auto sampled = k.texture(TextureDesc(type: TextureType.twoDArray, mipLevels: 2, slices: 3,
        extent: Uint32x3(4, 4, 1)));
    auto storage = k.texture(TextureDesc(usage: TextureUsage.storage, extent: Uint32x3(4, 4, 1), mipLevels: 2));
    auto cubes = k.texture(TextureDesc(type: TextureType.cubeArray, slices: 12, extent: Uint32x3(4, 4, 1)));
    auto volume = k.texture(TextureDesc(type: TextureType.threeD, extent: Uint32x3(4, 4, 4), mutableFormat: true));
    auto t = k.textures(2);
    auto s = k.samplers(2);
    assert(writeTextureDescriptor(t, 1, sampled) == GpuError.none);
    const before = t.bytesOf(1);

    void refuses(Texture* texture, TextureDescriptorDesc desc, string why, size_t line = __LINE__)
    {
        assert(writeTextureDescriptor(t, 1, texture, desc) == GpuError.invalidArgument, text(line));
        assert(k.f.sink.said(why) && t.bytesOf(1) == before, text(line, ": ", k.f.sink.last));
    }

    refuses(sampled, TextureDescriptorDesc(TextureDescriptorKind.storage), "no storage usage");
    refuses(storage, TextureDescriptorDesc(TextureDescriptorKind.sampled), "no sampled usage");
    refuses(storage, TextureDescriptorDesc(TextureDescriptorKind.storage, mipCount: 2), "one level");
    refuses(sampled, TextureDescriptorDesc(aspect: TextureAspect.depth), "aspect");
    refuses(sampled, TextureDescriptorDesc(aspect: TextureAspect.stencil), "aspect");
    refuses(sampled, TextureDescriptorDesc(baseMip: 2), "levels");
    refuses(sampled, TextureDescriptorDesc(baseMip: 1, mipCount: 2), "levels");
    refuses(sampled, TextureDescriptorDesc(baseMip: 1, mipCount: uint.max), "levels");
    refuses(sampled, TextureDescriptorDesc(baseSlice: 3), "slices");
    refuses(sampled, TextureDescriptorDesc(baseSlice: 2, sliceCount: 2), "slices");
    refuses(volume, TextureDescriptorDesc(baseSlice: 1), "slices");
    refuses(cubes, TextureDescriptorDesc(sliceCount: 7), "six slices");
    refuses(cubes, TextureDescriptorDesc(baseSlice: 7), "six slices");
    auto cube = k.texture(TextureDesc(type: TextureType.cube, slices: 6, extent: Uint32x3(4, 4, 1)));
    refuses(cube, TextureDescriptorDesc(sliceCount: 5), "six slices");
    refuses(sampled, TextureDescriptorDesc(format: Format.rgba8Srgb), "not made for views");
    refuses(volume, TextureDescriptorDesc(format: Format.r16Float), "no view has that format");
    refuses(cubes, TextureDescriptorDesc(baseSlice: 1, sliceCount: 6), "a cube's first");
    refuses(cubes, TextureDescriptorDesc(baseSlice: 3, sliceCount: 6), "a cube's first");
    // Of whole cubes each run is taken, a count of zero being what remains.
    foreach (uint[2] run; [[0, 6], [0, 12], [0, 0], [6, 6], [6, 0]])
        assert(writeTextureDescriptor(t, 0, cubes, TextureDescriptorDesc(baseSlice: run[0], sliceCount: run[1]))
            == GpuError.none);
    // The same of storage views (RHI-D265).
    if (k.f.caps.formatUses(Format.rgba8Unorm, TextureType.cubeArray) & FormatUse.storage)
    {
        enum storing = TextureDescriptorKind.storage;
        auto stored = k.texture(TextureDesc(type: TextureType.cubeArray, slices: 12, extent: Uint32x3(4, 4, 1),
            usage: TextureUsage.storage));
        foreach (uint[2] run; [[1, 6], [7, 0], [0, 7], [0, 1]])
            refuses(stored, TextureDescriptorDesc(storing, baseSlice: run[0], sliceCount: run[1]), "a cube's first");
        foreach (uint[2] run; [[0, 6], [6, 0], [0, 12]])
            assert(writeTextureDescriptor(t, 0, stored, TextureDescriptorDesc(storing, baseSlice: run[0],
                sliceCount: run[1])) == GpuError.none);
    }

    assert(writeTextureDescriptor(t, 2, sampled) == GpuError.invalidArgument && k.f.sink.said("no such slot"));
    assert(writeSampler(s, 2) == GpuError.invalidArgument && k.f.sink.said("no such slot"));
    static immutable uint[3][] ranges = [[0, 1, 2], [1, 0, 2], [3, 0, 0], [0, 3, 0], [0, 1, uint.max], [1, 0, uint.max]];
    foreach (ref range; ranges)
    {
        assert(copyTextureDescriptors(t, range[0], t, range[1], range[2]) == GpuError.invalidArgument);
        assert(copySamplers(s, range[0], s, range[1], range[2]) == GpuError.invalidArgument);
    }
    assert(copyTextureDescriptors(t, 2, t, 2, 0) == GpuError.none && t.bytesOf(1) == before);
    assert(writeTextureDescriptor(null, 0, sampled) == GpuError.invalidArgument);
    assert(writeTextureDescriptor(t, 0, null) == GpuError.invalidArgument);
    assert(writeSampler(null, 0) == GpuError.invalidArgument);
    assert(copySamplers(s, 0, null, 0) == GpuError.invalidArgument);
    destroyTextureDescriptorHeap(null);
    destroySamplerDescriptorHeap(null);
    assert(k.refused((c) => setTextureDescriptorHeap(c, null)) == GpuError.invalidArgument);
    assert(k.refused((c) => setSamplerDescriptorHeap(c, null)) == GpuError.invalidArgument);
}

/// What no owned driver lacks is refused all the same where the record says that
/// the device lacks it: a view format's use, anisotropy, and heaps past the
/// driver's limit (RHG5, RHG9, RHD1).
@("rhi.vulkan.descriptors.capabilities")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    auto d = st(k.device);
    auto t = k.textures(1);
    auto s = k.samplers(1);
    auto texture = k.texture(TextureDesc(extent: Uint32x3(4, 4, 1), mutableFormat: true));
    const view = TextureDescriptorDesc(format: Format.rgba8Srgb);
    assert(writeTextureDescriptor(t, 0, texture, view) == GpuError.none);
    d.caps.formatTable[Format.rgba8Srgb][TextureType.twoD] &= ~FormatUse.sampled;
    assert(writeTextureDescriptor(t, 0, texture, view) == GpuError.unsupported && k.f.sink.said("lacks the use"));
    // What the texture rules out on any device comes first.
    assert(writeTextureDescriptor(t, 0, texture, TextureDescriptorDesc(format: Format.rgba8Srgb, baseMip: 1))
        == GpuError.invalidArgument);

    // A view's format lacks storage, though it can be sampled.
    auto written = k.texture(TextureDesc(extent: Uint32x3(4, 4, 1), usage: TextureUsage.storage, mutableFormat: true));
    const stored = TextureDescriptorDesc(TextureDescriptorKind.storage, Format.rgba8Unorm);
    d.caps.formatTable[Format.rgba8Srgb][TextureType.twoD] |= FormatUse.sampled;
    d.caps.formatTable[Format.rgba8Srgb][TextureType.twoD] &= ~FormatUse.storage;
    assert(writeTextureDescriptor(t, 0, written, stored) == GpuError.none);
    assert(writeTextureDescriptor(t, 0, written, TextureDescriptorDesc(TextureDescriptorKind.storage, Format.rgba8Srgb))
        == GpuError.unsupported && k.f.sink.said("lacks the use"));

    d.caps.samplerAnisotropy = false;
    assert(writeSampler(s, 0, SamplerDesc(anisotropic: true)) == GpuError.unsupported && k.f.sink.said("anisotropic"));
    assert(writeSampler(s, 0, SamplerDesc.init) == GpuError.none);

    foreach (i; 0 .. 2)
        d.descriptorShapes[i].maxSize = d.descriptorShapes[i].size(8);
    k.textures(8);
    k.samplers(8);
    const past = 8 + 1 + cast(uint)(d.descriptorShapes[0].slotAlignment + d.descriptorShapes[1].slotAlignment);
    assert(createTextureDescriptorHeap(k.device, past) is null && k.f.sink.said("(outOfMemory)"));
    assert(createSamplerDescriptorHeap(k.device, past) is null && k.f.sink.said("(outOfMemory)"));
    assert(createTextureDescriptorHeap(k.device, 0) is null && k.f.sink.said("(invalidArgument)"));

    // The driver may allow more slots than its largest buffer has room for.
    foreach (i; 0 .. 2)
    {
        d.descriptorShapes[i].maxSize = ulong.max;
        d.caps.maxHeapSize = d.descriptorShapes[i].size(8) + d.descriptorShapes[i].heapAlignment;
        const made = i ? cast(void*) k.samplers(8) : cast(void*) k.textures(8);
        k.f.sink.forget();
        const refused = i ? cast(void*) createSamplerDescriptorHeap(k.device, past)
            : cast(void*) createTextureDescriptorHeap(k.device, past);
        assert(made && refused is null && k.f.sink.said("more slots than the driver allows"));
    }
}

/// A heap that cannot be mapped is none, and only a loss marks the device
/// (RHG1).
@("rhi.vulkan.descriptors.mapping")
@system unittest
{
    static struct Case
    {
        VkResult result;
        string named;
        bool lost;
    }

    foreach (at; [Case(VK_ERROR_MEMORY_MAP_FAILED, "(outOfMemory)"), Case(VK_ERROR_OUT_OF_DEVICE_MEMORY, "(outOfMemory)"),
            Case(VK_ERROR_DEVICE_LOST, "(deviceLost)", true)])
        foreach (sampler; [false, true])
        {
            auto hooks = new TestHooks;
            auto k = Kit.make(Gpu.lavapipe, hooks);
            void* make() => sampler ? cast(void*) createSamplerDescriptorHeap(k.device, 2)
                : cast(void*) createTextureDescriptorHeap(k.device, 2);
            hooks.inject("MapMemory", at.result);
            assert(make() is null && k.f.sink.said("vkMapMemory") && k.f.sink.said(at.named), k.f.sink.last.idup);
            assert(deviceStatus(k.device).lost == at.lost);
            if (!at.lost)
                cast(void)(sampler ? cast(void*) k.samplers(2) : cast(void*) k.textures(2));
        }
}

/// The record of a switch names its heap, and no other.
@("rhi.vulkan.descriptors.records")
@system unittest
{
    import sparkles.rhi.record : CommandKind, CommandRecord;
    import sparkles.rhi.vulkan.commands : recordsOf;

    auto hooks = new TestHooks;
    hooks.recordAccesses = true;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    auto t = [k.textures(1), k.textures(1)];
    auto s = k.samplers(1);
    auto c = beginCommands(k.pool);
    setTextureDescriptorHeap(c, t[0]);
    setSamplerDescriptorHeap(c, s);
    setTextureDescriptorHeap(c, t[1]);
    assert(endCommands(c) == GpuError.none);
    const(CommandRecord)[] all;
    foreach (ref r; recordsOf(c))
        all ~= r;
    assert(all.length == 3 && all[0].kind == CommandKind.setTextureDescriptorHeap);
    assert(all[1].kind == CommandKind.setSamplerDescriptorHeap);
    assert(all[0].textures is t[0] && all[0].samplers is null);
    assert(all[1].samplers is s && all[1].textures is null);
    assert(all[2].textures is t[1]);
}

/// A heap the host has no memory for leaves nothing behind.
@("rhi.vulkan.descriptors.hostFull")
@system unittest
{
    import sparkles.rhi.host : failsAt;

    auto k = Kit.make(Gpu.lavapipe);
    foreach (n; 1 .. 4)
    {
        failsAt = n;
        assert(createTextureDescriptorHeap(k.device, 8) is null && failsAt == 0 && k.f.sink.said("(outOfMemory)"));
    }
    k.textures(8);
}
