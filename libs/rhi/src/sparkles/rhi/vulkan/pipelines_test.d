/**
What the library makes PSOs of, and what it refuses
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 11 and
30).
*/
module sparkles.rhi.vulkan.pipelines_test;

version (unittest):

import std.conv : text;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.spirv : ExecutionModel;
import sparkles.rhi.vulkan.fixture_test : Gpu;
import sparkles.rhi.vulkan.hooks : Event, TestHooks;
import sparkles.rhi.vulkan.kit_test : Kit;
import sparkles.rhi.vulkan.shaders_test : binaries, binary, modules;
import sparkles.rhi.vulkan.state : st, WorkgroupLimits;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

private:

/// A compute stage of `name`.
ShaderStage compute(string name)() => ShaderStage(binary!name, "computeMain");

/// The simplest raster PSO: no root, one target.
package(sparkles.rhi) RasterPsoDesc solid(Format format = Format.rgba8Unorm, BlendState blend = BlendState.init)
    => RasterPsoDesc(vertex: ShaderStage(binary!"solid.vert", "vertexMain"),
        fragment: ShaderStage(binary!"solid.frag", "fragmentMain"),
        colorTargets: [ColorTargetDesc(format, blend)], readsRoot: false);

/// Every module makes a PSO on every device that has its stages.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.pipelines.modules." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto k = Kit.make(gpu);
        foreach (i, ref m; modules)
            if (m.stage == "compute")
                k.pso(ComputePsoDesc(ShaderStage(binaries[i], m.entry, m.workgroupSize)));
        k.pso(ComputePsoDesc(compute!"root_data_d.comp"));
        k.pso(solid);
        if (k.f.caps.meshShading)
        {
            RasterPsoDesc mesh = { mesh: ShaderStage(binary!"mesh.mesh", "meshMain", Uint32x3(1, 1, 1)),
                task: ShaderStage(binary!"mesh.task", "taskMain", Uint32x3(1, 1, 1)),
                fragment: ShaderStage(binary!"mesh.frag", "fragmentMain"),
                colorTargets: [ColorTargetDesc(Format.rgba8Unorm)] };
            k.pso(mesh);
        }
    }

/// A binary of another container, for another path or cut short anywhere gives
/// null, and reaches no driver (RHP1); so does a stated workgroup size that is
/// not the binary's (RHP4).
@("rhi.vulkan.pipelines.binaryMismatch")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.events = new Event[64];
    auto k = Kit.make(Gpu.lavapipe, hooks);
    hooks.clearLog();
    const whole = binary!"root_data.comp";

    void refuses(const(ubyte)[] code, Uint32x3 size = Uint32x3.init, string entry = "computeMain")
    {
        k.f.sink.forget();
        assert(createComputePso(k.device, ComputePsoDesc(ShaderStage(code, entry, size))) is null);
        assert(k.f.sink.said("compute shader") && k.f.sink.said("(invalidArgument)"), k.f.sink.last.idup);
    }

    foreach (length; 0 .. whole.length)
        refuses(whole[0 .. length]);
    refuses(cast(const(ubyte)[]) "MTLB and more of a metallib, of a length that words have");
    refuses(whole ~ cast(ubyte[]) [0u]);
    refuses(whole[1 .. $] ~ whole[0 .. 1]);
    refuses(whole, Uint32x3.init, "computeMai");
    refuses(whole, Uint32x3.init, "computeMain\0");
    refuses(whole, Uint32x3.init, "");
    refuses(binary!"solid.vert", Uint32x3.init, "vertexMain"); // another stage's
    // For the emulated path, by the capabilities only it declares.
    foreach (uint capability; [5302, 5307, 5309])
    {
        auto words = cast(uint[]) whole.dup;
        refuses(cast(ubyte[])(words[0 .. 5] ~ [(2 << 16) | 17, capability] ~ words[5 .. $]));
    }
    foreach (size; [Uint32x3(64, 1, 2), Uint32x3(64, 2, 1), Uint32x3(63, 1, 1), Uint32x3(1, 1, 64), Uint32x3(0, 1, 1)])
        refuses(whole, size);
    assert(hooks.firstCall is null, "a refused binary reaches no driver");

    // Stated rightly or not at all, and at any address.
    k.pso(ComputePsoDesc(ShaderStage(whole, "computeMain", Uint32x3(64, 1, 1))));
    auto shifted = new ubyte[whole.length + 1];
    shifted[1 .. $] = whole;
    auto desc = ComputePsoDesc(ShaderStage(shifted[1 .. $], "computeMainly"[0 .. 11]));
    k.pso(desc);
}

/// A module that repeats what it may say once costs no more for it: the work
/// grows with the module's length, not with its square.
@("rhi.spirv.inspect.linear")
@safe unittest
{
    import core.time : MonoTime, seconds;
    import sparkles.rhi.spirv : boundOf, inspect;

    // A function, its entry point "main", a constant of 16, and then 800 KB of
    // what names the workgroup size. A scan for each would take minutes.
    uint[] words = [0x0723_0203, 0x0001_0500, 0, 40, 0, 2 << 16 | 17, 1, 5 << 16 | 15, 5, 4, 0x6e69_616d, 0,
        4 << 16 | 71, 30, 11, 25, 4 << 16 | 43, 1, 20, 16];
    foreach (_; 0 .. 33_000)
        words ~= [6 << 16 | 44, 2, 30, 20, 20, 20];
    words ~= [5 << 16 | 54, 2, 4, 0, 3, 1 << 16 | 56];
    const start = MonoTime.currTime;
    const entry = inspect(words, "main", ExecutionModel.compute, new ubyte[boundOf(words)]);
    assert(entry.error is null && entry.workgroupSize == Uint32x3(16, 16, 16), entry.error);
    assert(MonoTime.currTime - start < 5.seconds);
}

/// What a device lacks and what no PSO is are told apart (RHP5, RHG9, RHB1).
@("rhi.vulkan.pipelines.refusals")
@system unittest
{
    static immutable string[] absent = ["VK_EXT_mesh_shader", "depthBiasClamp"];
    auto hooks = new TestHooks;
    hooks.hidden = absent;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    assert(!k.f.caps.meshShading && !k.f.caps.depthBiasClamp);

    void refuses(RasterPsoDesc desc, string value, string why, size_t line = __LINE__)
    {
        k.f.sink.forget();
        assert(createRasterPso(k.device, desc) is null, text(line));
        assert(k.f.sink.said("(" ~ value ~ ")") && k.f.sink.said(why), text(line, ": ", k.f.sink.last));
    }

    auto desc = solid;
    desc.rasterization.depthBiasClamp = 1;
    refuses(desc, "unsupported", "clamp");
    desc = solid;
    desc.vertex = ShaderStage.init;
    desc.mesh = ShaderStage(binary!"mesh.mesh", "meshMain");
    refuses(desc, "unsupported", "mesh shading");
    desc = solid;
    desc.vertex = ShaderStage.init;
    refuses(desc, "invalidArgument", "vertex");
    desc = solid;
    desc.fragment = ShaderStage.init;
    refuses(desc, "invalidArgument", "fragment");
    desc = solid;
    desc.fragment.entryPoint = "vertexMain";
    refuses(desc, "invalidArgument", "the fragment shader");
    desc = solid;
    desc.colorTargets = new ColorTargetDesc[9];
    refuses(desc, "invalidArgument", "eight");
    refuses(solid(Format.undefined), "invalidArgument", "without a format");
    refuses(solid(Format.d16Unorm), "unsupported", "colour target's format");
    refuses(solid(Format.r32Uint, BlendState(enabled: true)), "unsupported", "blended");
    // Each target is looked at, not the first alone.
    desc = solid;
    const good = desc.colorTargets[0];
    desc.colorTargets = [good, ColorTargetDesc(Format.undefined)];
    refuses(desc, "invalidArgument", "without a format");
    desc.colorTargets = [good, good, ColorTargetDesc(Format.d16Unorm)];
    refuses(desc, "unsupported", "colour target's format");
    desc.colorTargets = [good, ColorTargetDesc(Format.r32Uint, BlendState(enabled: true))];
    refuses(desc, "unsupported", "blended");
    desc = solid;
    desc.depthStencilFormat = Format.rgba8Unorm;
    refuses(desc, "unsupported", "depth and stencil");
    destroyPso(null);
    destroyDepthStencilState(null);
}

/// With mesh shading, a PSO has one kind of first stage.
@("rhi.vulkan.pipelines.meshStages")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    assert(k.f.caps.meshShading);
    auto desc = solid;
    desc.mesh = ShaderStage(binary!"mesh.mesh", "meshMain");
    assert(createRasterPso(k.device, desc) is null && k.f.sink.said("one vertex or one mesh"));
    desc = solid;
    desc.task = ShaderStage(binary!"mesh.task", "taskMain");
    assert(createRasterPso(k.device, desc) is null && k.f.sink.said("needs a mesh shader"));

    // With two faults, either is named (RHG1).
    static immutable string[] absent = ["VK_EXT_mesh_shader"];
    auto hooks = new TestHooks;
    hooks.hidden = absent;
    auto without = Kit.make(Gpu.lavapipe, hooks);
    desc = solid;
    desc.vertex = desc.fragment = ShaderStage.init;
    desc.mesh = ShaderStage(binary!"mesh.mesh", "meshMain");
    assert(createRasterPso(without.device, desc) is null);
    assert(without.f.sink.said("(unsupported)") || without.f.sink.said("(invalidArgument)"));
}

/// A workgroup size that is not the binary's is refused of a task and of a mesh
/// shader too (RHP4).
@("rhi.vulkan.pipelines.meshWorkgroups")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    foreach (wrong; [Uint32x3(2, 1, 1), Uint32x3(1, 1, 2)])
        foreach (task; [false, true])
        {
            auto desc = solid;
            desc.vertex = ShaderStage.init;
            desc.task = ShaderStage(binary!"mesh.task", "taskMain", task ? wrong : Uint32x3(1, 1, 1));
            desc.mesh = ShaderStage(binary!"mesh.mesh", "meshMain", task ? Uint32x3(1, 1, 1) : wrong);
            desc.fragment = ShaderStage(binary!"mesh.frag", "fragmentMain");
            k.f.sink.forget();
            assert(createRasterPso(k.device, desc) is null && k.f.sink.said("(invalidArgument)"));
            assert(k.f.sink.said(task ? "the task shader: the stated workgroup size"
                : "the mesh shader: the stated workgroup size"), k.f.sink.last.idup);
        }
}

/// `code` with another workgroup size, or with that as specialization constants.
immutable(ubyte)[] resized(immutable(ubyte)[] code, Uint32x3 size, bool specialized = false)
{
    auto words = (cast(immutable(uint)[]) code).dup;
    enum uint mode = 6 << 16 | 16, modeId = 6 << 16 | 331, specConstant = 4 << 16 | 50, function_ = 5 << 16 | 54;
    const uint[3] sides = [size.x, size.y, size.z];
    for (size_t at = 5; at < words.length; at += words[at] >> 16)
    {
        if (words[at] == mode && words[at + 2] == 17) // LocalSize
        {
            words[at + 3 .. at + 6] = sides;
            if (specialized)
            {
                words[at] = modeId;
                words[at + 2] = 38; // LocalSizeId
                foreach (uint i; 0 .. 3)
                    words[at + 3 + i] = words[3] + i;
            }
        }
        if (words[at] == function_ && specialized)
        {
            uint[] constants;
            foreach (uint i, side; sides)
                constants ~= [specConstant, 1, words[3] + i, side];
            words[3] += 3;
            return cast(immutable(ubyte)[])(words[0 .. at] ~ constants ~ words[at .. $]).idup;
        }
    }
    return cast(immutable(ubyte)[]) words.idup;
}

/// Each stage that has workgroups, apart from the others: a size stated in part, a
/// specialized one, one with a side of zero and one past what the device runs are
/// refused before the driver is asked, and unstated it is the binary's (RHP4,
/// RHI-D263).
@("rhi.vulkan.pipelines.workgroups")
@system unittest
{
    auto hooks = new TestHooks;
    auto k = Kit.make(Gpu.lavapipe, hooks);
    assert(k.f.caps.meshShading);
    static immutable immutable(ubyte)[][3] own = [binary!"root_data.comp", binary!"mesh.task", binary!"mesh.mesh"];
    static immutable string[3] names = ["compute", "task", "mesh"];

    Pso* make(size_t which, immutable(ubyte)[] code, Uint32x3 stated)
    {
        if (which == 0)
            return createComputePso(k.device, ComputePsoDesc(ShaderStage(code, "computeMain", stated)));
        auto desc = solid;
        desc.vertex = ShaderStage.init;
        desc.task = ShaderStage(which == 1 ? code : own[1], "taskMain", which == 1 ? stated : Uint32x3.init);
        desc.mesh = ShaderStage(which == 2 ? code : own[2], "meshMain", which == 2 ? stated : Uint32x3.init);
        desc.fragment = ShaderStage(binary!"mesh.frag", "fragmentMain");
        return createRasterPso(k.device, desc);
    }

    hooks.events = new Event[1024];
    foreach (which; 0 .. 3)
    {
        void refuses(immutable(ubyte)[] code, Uint32x3 stated, string value, string why, size_t line = __LINE__)
        {
            k.f.sink.forget();
            hooks.clearLog();
            assert(make(which, code, stated) is null, text(names[which], " ", line));
            assert(hooks.firstCall is null, text(line));
            assert(k.f.sink.said("the " ~ names[which] ~ " shader: ") && k.f.sink.said("(" ~ value ~ ")")
                && k.f.sink.said(why), text(names[which], " ", line, ": ", k.f.sink.last));
        }

        const size = Uint32x3(4, 2, 1), width = Uint32x3(4, 0, 0);
        const good = resized(own[which], size);
        refuses(good, width, "invalidArgument", "stated workgroup size");
        refuses(good, Uint32x3(4, 2, 0), "invalidArgument", "stated workgroup size");
        refuses(good, Uint32x3(2, 4, 1), "invalidArgument", "stated workgroup size");
        const special = resized(own[which], size, specialized: true);
        foreach (stated; [Uint32x3.init, size])
            refuses(special, stated, "invalidArgument", "specialization constant");
        refuses(resized(own[which], width), Uint32x3.init, "invalidArgument", "no whole workgroup size");

        // Past each side's limit, and past what all of them make.
        const limits = st(k.device).workgroups[which];
        const most = limits.size;
        foreach (large; [Uint32x3(most.x + 1, 1, 1), Uint32x3(1, most.y + 1, 1), Uint32x3(1, 1, most.z + 1),
                Uint32x3(uint.max, uint.max, uint.max)])
            foreach (stated; [Uint32x3.init, large])
                refuses(resized(own[which], large), stated, "unsupported", "larger than the device runs");
        if (ulong(most.x) * most.y > limits.invocations)
            refuses(resized(own[which], Uint32x3(most.x, most.y, 1)), Uint32x3.init, "unsupported", "larger than");

        foreach (stated; [Uint32x3.init, size])
        {
            auto pso = make(which, good, stated);
            assert(pso !is null, k.f.sink.last.idup);
            destroyPso(pso);
        }
    }
}

/// What a workgroup may be, by its sides and by what they make, in 64 bits.
@("rhi.vulkan.pipelines.workgroupLimits")
@safe pure nothrow @nogc unittest
{
    const limits = WorkgroupLimits(Uint32x3(128, 128, 64), 256);
    assert(limits.holds(Uint32x3(128, 2, 1)) && limits.holds(Uint32x3(4, 1, 64)) && limits.holds(Uint32x3(5, 5, 10)));
    assert(!limits.holds(Uint32x3(128, 3, 1)) && !limits.holds(Uint32x3(5, 1, 64)) && !limits.holds(Uint32x3(129, 1, 1)));
    const any = WorkgroupLimits(Uint32x3(uint.max, uint.max, uint.max), uint.max);
    assert(any.holds(Uint32x3(uint.max, 1, 1)) && !any.holds(Uint32x3(1 << 16, 1 << 16, 1)));
}

/// A stage is held to its own limits, which are alike on lavapipe (RHP4).
@("rhi.vulkan.pipelines.limitsOfEachStage")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    enum one = Uint32x3(1, 1, 1);
    RasterPsoDesc mesh = { mesh: ShaderStage(binary!"mesh.mesh", "meshMain", one),
        task: ShaderStage(binary!"mesh.task", "taskMain", one),
        fragment: ShaderStage(binary!"mesh.frag", "fragmentMain"), colorTargets: [ColorTargetDesc(Format.rgba8Unorm)] };
    static immutable string[3] names = ["compute", "task", "mesh"];
    foreach (i, name; names)
    {
        auto limits = &st(k.device).workgroups[i];
        const size = limits.size;
        limits.size = Uint32x3.init;
        scope (exit)
            limits.size = size;
        k.f.sink.forget();
        auto c = createComputePso(k.device, ComputePsoDesc(compute!"root_data.comp"));
        auto m = createRasterPso(k.device, mesh);
        assert((c is null) == (i == 0) && (m is null) == (i != 0), name);
        assert(k.f.sink.said("the " ~ name ~ " shader: "), name);
        destroyPso(c);
        destroyPso(m);
    }
}

/// Whether its shaders read a root stays with the PSO (RHP11).
@("rhi.vulkan.pipelines.readsRoot")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    auto desc = solid;
    assert(!st(k.pso(desc)).readsRoot);
    desc.readsRoot = true;
    assert(st(k.pso(desc)).readsRoot);
    assert(st(k.pso(ComputePsoDesc(compute!"root_data.comp"))).readsRoot);
    assert(!st(k.pso(ComputePsoDesc(compute!"root_data.comp", readsRoot: false))).readsRoot);
}

/// Every cell of the format table that says colour target, blended or depth or
/// stencil target makes a PSO, and every other is refused (RHG9).
@("rhi.vulkan.pipelines.formats")
@system unittest
{
    auto k = Kit.make(Gpu.lavapipe);
    foreach (format; EnumMembers!Format)
    {
        if (format == Format.undefined)
            continue;
        const uses = k.f.caps.formatUses(format);
        void check(RasterPsoDesc desc, bool offered)
        {
            auto pso = createRasterPso(k.device, desc);
            assert((pso !is null) == offered, text(format));
            destroyPso(pso);
        }

        // An integer target takes an integer shader, which these tests have not.
        if (!(uses & FormatUse.colorTarget) || (uses & FormatUse.blended))
        {
            check(solid(format), (uses & FormatUse.colorTarget) != 0);
            check(solid(format, BlendState(enabled: true)), (uses & FormatUse.blended) != 0);
        }
        auto deep = solid;
        deep.depthStencilFormat = format;
        check(deep, (uses & (FormatUse.depthTarget | FormatUse.stencilTarget)) != 0);
    }
}

/// A creation the driver or the host fails leaves nothing behind (RHG1).
@("rhi.vulkan.pipelines.failures")
@system unittest
{
    import sparkles.rhi.host : failsAt;

    static struct Case
    {
        VkResult result;
        string named;
    }

    foreach (at; [Case(VK_ERROR_OUT_OF_DEVICE_MEMORY, "(outOfMemory)"), Case(VK_ERROR_UNKNOWN, "(driverError)"),
            Case(VK_ERROR_DEVICE_LOST, "(deviceLost)")])
        foreach (raster; [false, true])
        {
            auto hooks = new TestHooks;
            auto k = Kit.make(Gpu.lavapipe, hooks);
            Pso* make() => raster ? createRasterPso(k.device, solid)
                : createComputePso(k.device, ComputePsoDesc(compute!"root_data.comp"));
            const lost = at.result == VK_ERROR_DEVICE_LOST;
            if (!lost)
                foreach (n; 1 .. raster ? 9 : 6) // each of its allocations in turn
                {
                    k.f.sink.forget();
                    failsAt = n;
                    assert(make() is null && failsAt == 0 && k.f.sink.said("(outOfMemory)"));
                }
            hooks.inject(raster ? "CreateGraphicsPipelines" : "CreateComputePipelines", at.result);
            assert(make() is null && k.f.sink.said(at.named));
            assert(deviceStatus(k.device).lost == lost);
            if (lost)
            {
                assert(createDepthStencilState(k.device, DepthStencilDesc.init) is null && k.f.sink.said("(deviceLost)"));
                continue;
            }
            failsAt = 1;
            assert(createDepthStencilState(k.device, DepthStencilDesc.init) is null && k.f.sink.said("(outOfMemory)"));
            destroyPso(make());
            destroyDepthStencilState(createDepthStencilState(k.device, DepthStencilDesc.init));
        }
}
