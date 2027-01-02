/**
Device selection, the capability record and memory on each driver
($(LINK2 ../../../../../docs/specs/rhi/testing.md, testing), oracles 2, 10 and 16).
*/
module sparkles.rhi.vulkan.device_test;

version (unittest):

import std.algorithm.searching : canFind, endsWith;
import std.traits : EnumMembers;

import sparkles.rhi;
import sparkles.rhi.vulkan.fixture_test : create, Fixture, Gpu, open, Sink;
import sparkles.rhi.vulkan.hooks : Bind, BufferCreation, Event, ImageCreation, NativeQueue, TestHooks;
import sparkles.rhi.vulkan.memory : offers;
import sparkles.rhi.vulkan.state : st;
import sparkles.test_runner.skip : skipTest;
import sparkles.vulkan.vulkan_c;

/// The record is filled, and RHG9's table holds on every device.
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.device.caps." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto f = open(gpu, desc: DeviceDesc(generalQueues: 2, computeQueues: 8, copyQueues: 1));
        with (f.caps)
        {
            assert(path == DevicePath.vulkanHeap && name.canFind(cast(string) gpu));
            assert(queues.length >= 1 && queues[0].kind == QueueKind.general);
            foreach (i; 1 .. queues.length)
                assert(queues[i - 1].kind <= queues[i].kind, "general, compute-only, copy-only (RHQ1)");
            if (gpu == Gpu.discrete)
                assert(queues.length >= 2 && queues[1].kind == QueueKind.computeOnly);
            foreach (queue; queues)
                assert(queue.kind == QueueKind.copyOnly || queue.copyGranularity == Uint32x3(1, 1, 1));
            assert(maxLiveHeaps.isNull && descriptorCapacity.isNull, "no limit is reported as none (RHG5, RHM5)");
            assert(rootAlignment >= 16 && textureHeapAlignment != 0 && maxTimelineStep >= int.max);
            assert(maxTexture2D >= 8192 && maxIndexValue >= (1 << 24) - 1);
            assert(atomics32 && readbackCached && largeIndices == shaderInt64);
            assert(!status.lost && !status.drained && !status.quarantined);

            with (FormatUse) with (Format)
            {
                enum all = sampled | filtered | colorTarget | blended | copied | blitted;
                foreach (format; [r8Unorm, rgba8Srgb, bgra8Unorm, bgra8Srgb])
                    assert((formatUses(format) & all) == all);
                foreach (format; [rgba8Unorm, rgba16Float])
                    assert((formatUses(format) & (all | storage)) == (all | storage));
                enum some = sampled | colorTarget | storage | copied | blitted;
                foreach (format; [rgba32Float, r32Uint])
                    assert((formatUses(format) & some) == some);
                assert((formatUses(d16Unorm) & (sampled | depthTarget | copied)) == (sampled | depthTarget | copied));
                assert(!(formatUses(d16Unorm) & blitted));
                enum both = depthTarget | stencilTarget;
                assert((formatUses(d24UnormS8Uint) & both) == both || (formatUses(d32FloatS8Uint) & both) == both);
            }
        }
        assert(deviceGeneration(f.device) != 0);
    }

/// Two devices share no generation (RHQ7).
@("rhi.vulkan.device.generation")
@system unittest
{
    auto a = open(Gpu.lavapipe);
    auto b = open(Gpu.lavapipe);
    assert(deviceGeneration(a.device) != deviceGeneration(b.device));
}

private DeviceInit refuse(Sink* sink, const(string)[] hidden, string adapter = Gpu.lavapipe)
{
    auto hooks = new TestHooks;
    hooks.hidden = hidden;
    DeviceDesc desc = { adapter: adapter, diagnostics: sink.diagnostics };
    return create(desc, hooks);
}

/// Each requirement of RHB1, hidden alone, refuses the device by name (RHG6).
@("rhi.vulkan.device.refusal.namesEachRequirement")
@system unittest
{
    { auto probe = open(Gpu.lavapipe); } // skips where there is no driver
    static immutable names = [
        "VK_EXT_descriptor_heap", "VK_KHR_device_address_commands", "VK_KHR_shader_untyped_pointers",
        "descriptorHeap", "deviceAddressCommands", "shaderUntypedPointers", "bufferDeviceAddress",
        "scalarBlockLayout", "timelineSemaphore", "synchronization2", "dynamicRendering", "maintenance4",
        "maintenance5", "multiDrawIndirect", "drawIndirectFirstInstance", "independentBlend",
        "fragmentStoresAndAtomics", "vertexPipelineStoresAndAtomics", "shaderStorageImageReadWithoutFormat",
        "shaderStorageImageWriteWithoutFormat", "Vulkan 1.4",
    ];
    foreach (name; names)
    {
        auto sink = new Sink;
        const made = refuse(sink, [name]);
        assert(made.device is null && made.error == GpuError.unsupported, name);
        assert(sink.count == 1 && sink.said("the best lacks: " ~ name), sink.last.idup);
        assert(!sink.said(","), "only what is missing is named: " ~ sink.last.idup);
    }
    // Several at once are all named.
    auto sink = new Sink;
    assert(refuse(sink, ["independentBlend", "VK_EXT_descriptor_heap", "coherent memory", "general queue"]).device is null);
    foreach (name; ["independentBlend", "VK_EXT_descriptor_heap", "coherent memory the CPU can write",
            "a queue for graphics and compute"])
        assert(sink.said(name), sink.last.idup);
}

/// A device must draw into 8,192 texels a side, which Vulkan does not promise, and
/// one that draws into fewer than its largest image refuses a larger attachment,
/// of which the image's own limits say nothing (RHG9, RHI-D249).
@("rhi.vulkan.device.attachmentLimits")
@system unittest
{
    { auto probe = open(Gpu.lavapipe); } // skips where there is no driver
    static TestHooks* of(uint width, uint height)()
    {
        auto hooks = new TestHooks;
        hooks.adjust = (ref VkPhysicalDeviceProperties properties, ref VkPhysicalDeviceMemoryProperties, ref ulong) {
            properties.limits.maxFramebufferWidth = width;
            properties.limits.maxFramebufferHeight = height;
        };
        return hooks;
    }

    foreach (wide; [false, true])
    {
        auto sink = new Sink;
        DeviceDesc desc = { adapter: Gpu.lavapipe, diagnostics: sink.diagnostics };
        const made = create(desc, wide ? of!(8191, 8192) : of!(8192, 7680));
        assert(made.device is null && made.error == GpuError.unsupported);
        assert(sink.count == 1 && sink.last.endsWith(wide ? "the best lacks: maxFramebufferWidth of 8192"
            : "the best lacks: maxFramebufferHeight of 8192"), sink.last.idup);
    }

    auto f = open(Gpu.lavapipe, of!(8192, 9000));
    assert(f.caps.maxTexture2D > 9000);
    bool has(uint width, uint height, TextureUsage usage, Format format = Format.rgba8Unorm)
        => getTextureSizeAlign(f.device, TextureDesc(extent: Uint32x3(width, height, 1), format: format, usage: usage))
            .size != 0;
    with (TextureUsage)
    {
        assert(has(8192, 1, colorAttachment) && !has(8193, 1, colorAttachment) && has(8193, 9001, sampled));
        assert(has(1, 9000, colorAttachment | sampled) && !has(1, 9001, colorAttachment | sampled));
        assert(!has(8193, 1, depthStencilAttachment, Format.d16Unorm));
    }
}

/// No memory for what an indirect draw over no indices binds: no device, and
/// nothing of it left behind.
@("rhi.vulkan.device.noRoomForNoIndices")
@system unittest
{
    { auto probe = open(Gpu.lavapipe); }
    foreach (call; ["CreateBuffer", "AllocateMemory", "BindBufferMemory"])
    {
        auto hooks = new TestHooks;
        auto sink = new Sink;
        // As often as there are kinds of memory to try.
        hooks.inject(call, VK_ERROR_OUT_OF_DEVICE_MEMORY, 8);
        DeviceDesc desc = { adapter: Gpu.lavapipe, diagnostics: sink.diagnostics, validation: Validation.synchronization };
        const made = create(desc, hooks);
        assert(made.device is null && made.error == GpuError.outOfMemory && sink.count == 1 && sink.said(call), call);
    }
}

/// What no clause relies on may be absent, and is then reported so.
@("rhi.vulkan.device.optional")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.hidden = [
        "VK_KHR_unified_image_layouts", "VK_EXT_mesh_shader", "shaderInt16", "shaderInt64", "samplerAnisotropy",
        "shaderFloat16", "storageBuffer16BitAccess", "shaderDrawParameters", "hostQueryReset", "imageCubeArray",
    ];
    auto f = open(Gpu.lavapipe, hooks);
    with (f.caps)
    {
        assert(!meshShading && !shaderInt16 && !shaderInt64 && !largeIndices && !shaderFloat16);
        assert(!storageBuffer16Bit && !shaderDrawParameters);
        assert(formatUses(Format.rgba8Unorm, TextureType.cubeArray) == FormatUse.none);
    }
}

/// What is enabled is RHB1's list and the capabilities', no more and no less, as
/// the driver was asked for it (RHB1, oracle 30). Each optional one that is
/// hidden is neither enabled nor reported.
@("rhi.vulkan.device.enabledFeatures")
@system unittest
{
    import std.algorithm.sorting : sort;
    import std.conv : to;

    // RHB1 as the specification has it, and the features `deviceAddressCommands`
    // and the heaps need beside none of it.
    static immutable required = [
        "descriptorHeap", "deviceAddressCommands", "shaderUntypedPointers", "bufferDeviceAddress",
        "scalarBlockLayout", "timelineSemaphore", "synchronization2", "dynamicRendering", "maintenance4",
        "maintenance5", "multiDrawIndirect", "drawIndirectFirstInstance", "independentBlend",
        "fragmentStoresAndAtomics", "vertexPipelineStoresAndAtomics", "shaderStorageImageReadWithoutFormat",
        "shaderStorageImageWriteWithoutFormat",
    ];
    static immutable requiredExtensions = [
        "VK_EXT_descriptor_heap", "VK_KHR_device_address_commands", "VK_KHR_shader_untyped_pointers",
    ];

    static struct Optional
    {
        string feature;
        string extension;
        bool function(ref const DeviceCaps) reported;
    }

    static bool format(ref const DeviceCaps caps, Format format) => caps.formatUses(format) != FormatUse.none;
    static immutable Optional[] optional = [
        Optional("unifiedImageLayouts", "VK_KHR_unified_image_layouts", null), // RHB1 uses it unseen
        Optional("meshShader", "VK_EXT_mesh_shader", (ref caps) => caps.meshShading),
        Optional("taskShader", "VK_EXT_mesh_shader", (ref caps) => caps.meshShading),
        Optional("shaderInt16", null, (ref caps) => caps.shaderInt16),
        Optional("shaderInt64", null, (ref caps) => caps.shaderInt64 || caps.largeIndices),
        Optional("shaderFloat16", null, (ref caps) => caps.shaderFloat16),
        Optional("storageBuffer16BitAccess", null, (ref caps) => caps.storageBuffer16Bit),
        Optional("shaderDrawParameters", null, (ref caps) => caps.shaderDrawParameters),
        Optional("samplerAnisotropy", null, (ref caps) => caps.samplerAnisotropy),
        Optional("depthBiasClamp", null, (ref caps) => caps.depthBiasClamp),
        Optional("imageCubeArray", null,
            (ref caps) => caps.formatUses(Format.rgba8Unorm, TextureType.cubeArray) != FormatUse.none),
        Optional("fullDrawIndexUint32", null, (ref caps) => caps.maxIndexValue > (1 << 24) - 1),
        Optional("hostQueryReset", null,
            (ref caps) => caps.queues[0].timestampValidBits != 0 || !caps.timestampPeriodNs.isNull
                || caps.timestampOutsidePass != TimestampPrecision.absent
                || caps.timestampInsidePass != TimestampPrecision.absent),
        // Compressed formats: the table asks the driver, whatever was enabled.
        Optional("textureCompressionBC", null, null),
        Optional("textureCompressionASTC_LDR", null, null),
        Optional("textureCompressionETC2", null, null),
    ];

    foreach (gpu; EnumMembers!Gpu)
    {
        auto hooks = new TestHooks;
        auto f = open(gpu, hooks);
        foreach (name; required)
            assert(hooks.enabledFeatures.canFind(name), name ~ " is not enabled on " ~ gpu);
        foreach (name; requiredExtensions)
            assert(hooks.enabledExtensions.canFind(name), name);
        size_t granted;
        foreach (ref o; optional)
        {
            const on = hooks.enabledFeatures.canFind(o.feature);
            granted += on;
            // Both halves of mesh shading make the one capability.
            if (o.reported !is null && o.extension is null)
                assert(o.reported(f.caps) == on, o.feature);
            // An extension is enabled for its feature, wherever it is offered.
            if (o.extension !is null)
                assert(on == hooks.enabledExtensions.canFind(o.extension), o.feature);
            if (o.feature == "unifiedImageLayouts" && gpu == Gpu.discrete)
                assert(on, "the GPU offers it (RHB1)");
        }
        assert(hooks.enabledFeatures.length == required.length + granted,
            "a feature no clause asks for is enabled: " ~ hooks.enabledFeatures.to!string);
        foreach (name; hooks.enabledExtensions)
            assert(requiredExtensions.canFind(name) || optional.canFind!(o => o.extension == name), name);
    }

    foreach (ref o; optional)
    {
        auto hooks = new TestHooks;
        hooks.hidden = [o.feature];
        auto f = open(Gpu.lavapipe, hooks);
        assert(!hooks.enabledFeatures.canFind(o.feature), o.feature);
        assert(o.reported is null || !o.reported(f.caps), o.feature ~ " is reported without being enabled");
    }
}

/// What the driver says of its limits is reported, and no more than that
/// (RHG5, RHM2, RHM5).
@("rhi.vulkan.device.adjustedLimits")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.adjust = (ref VkPhysicalDeviceProperties properties, ref VkPhysicalDeviceMemoryProperties memory,
        ref ulong maxAllocationSize) {
        maxAllocationSize = 1 << 20;
        properties.limits.maxMemoryAllocationCount = 4; // the device keeps one
        properties.limits.maxDrawIndexedIndexValue = (1 << 24) + 5;
        foreach (ref type; memory.memoryTypes[0 .. memory.memoryTypeCount])
            type.propertyFlags &= ~VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    };
    auto f = open(Gpu.lavapipe, hooks);
    assert(f.caps.maxHeapSize == 1 << 20, "no allocation past what the driver allows (RHM5)");
    assert(createGpuHeap(f.device, (1 << 20) + 1).error == GpuError.outOfMemory);
    assert(createTextureHeap(f.device, (1 << 20) + 1).error == GpuError.outOfMemory);
    assert(f.caps.maxLiveHeaps.get == 3 && f.caps.maxIndexValue == (1 << 24) + 5 && !f.caps.readbackCached);

    // A texture heap is an allocation like another.
    const a = createGpuHeap(f.device, 64), b = createTextureHeap(f.device, 64), c = createGpuHeap(f.device, 64);
    assert(a && b && c);
    hooks.events = new Event[64];
    foreach (_; 0 .. 2)
    {
        assert(createGpuHeap(f.device, 64).error == GpuError.outOfMemory);
        assert(createTextureHeap(f.device, 64).error == GpuError.outOfMemory);
    }
    assert(hooks.count("AllocateMemory") == 0, "the driver is not asked for more than it allows");
    destroyTextureHeap(b);
    const d = createGpuHeap(f.device, 64);
    assert(d && !createGpuHeap(f.device, 64));
    // A failed allocation gives its place back.
    destroyGpuHeap(d);
    hooks.inject("AllocateMemory", VK_ERROR_OUT_OF_HOST_MEMORY);
    assert(!createGpuHeap(f.device, 64));
    const e = createGpuHeap(f.device, 64);
    assert(e);
    foreach (ref heap; [a, c, e])
        destroyGpuHeap(heap);
}

/// No driver at all is `unsupported`, as no fitting GPU is (RHG6).
@("rhi.vulkan.device.refusal.noDriver")
@system unittest
{
    import std.file : thisExePath;
    import std.process : environment, execute;

    enum marker = "SPARKLES_RHI_NO_DRIVER_CHILD";
    if (marker in environment)
    {
        auto sink = new Sink;
        DeviceDesc desc = { diagnostics: sink.diagnostics };
        const made = create(desc);
        assert(made.device is null && made.error == GpuError.unsupported && sink.count != 0);
        return;
    }
    { auto probe = open(Gpu.lavapipe); }
    foreach (call, result; ["CreateInstance": VK_ERROR_INCOMPATIBLE_DRIVER,
            "EnumeratePhysicalDevices": VK_ERROR_INITIALIZATION_FAILED])
    {
        auto sink = new Sink;
        auto hooks = new TestHooks;
        hooks.inject(call, result);
        DeviceDesc desc = { diagnostics: sink.diagnostics };
        assert(create(desc, hooks).error == GpuError.unsupported && sink.count == 1 && hooks.spent);
    }
    const child = execute([thisExePath, "--no-runner", "-i", "refusal.noDriver"],
        ["VK_DRIVER_FILES": "/nonexistent.json", marker: "1"]);
    assert(child.status == 0, child.output);
}

/// A GPU that cannot be inspected is passed over by name and another chosen; a
/// list that grows between two calls is read again (RHG6).
@("rhi.vulkan.device.selection.passesOver")
@system unittest
{
    foreach (call; ["EnumeratePhysicalDevices", "EnumerateDeviceExtensionProperties"])
    {
        auto hooks = new TestHooks;
        hooks.inject(call, VK_INCOMPLETE, skip: 1); // the call that fills the list
        hooks.inject(call, VK_INCOMPLETE, skip: 1); // and that call once more
        auto f = open(Gpu.lavapipe, hooks);
        assert(hooks.spent);
    }
    foreach (result; [VK_ERROR_UNKNOWN, VK_ERROR_DEVICE_LOST, VK_ERROR_OUT_OF_HOST_MEMORY])
    {
        // The first GPU listed fails; the host has several.
        auto sink = new Sink;
        auto hooks = new TestHooks;
        hooks.inject("EnumerateDeviceExtensionProperties", cast(VkResult) result);
        DeviceDesc desc = { diagnostics: sink.diagnostics };
        const made = create(desc, hooks);
        assert(hooks.spent);
        if (sink.said("no GPU could be inspected"))
            skipTest("needs two GPUs or drivers");
        assert(sink.said(" could not be inspected and is passed over"), sink.last.idup);
        assert(made.error == GpuError.none && !deviceStatus(cast(Device*) made.device).lost);
        const name = deviceCaps(cast(Device*) made.device).name.idup;
        assert(!sink.said(name), "the one passed over was chosen");
        destroyDevice(cast(Device*) made.device);

        // All of them fail.
        hooks.inject("EnumerateDeviceExtensionProperties", cast(VkResult) result, times: 99);
        const none = create(desc, hooks).error;
        assert(none == (result == VK_ERROR_OUT_OF_HOST_MEMORY ? GpuError.outOfMemory : GpuError.unsupported));
        assert(sink.said("no GPU could be inspected"));
        // One lacks memory and the others fail otherwise.
        hooks = new TestHooks;
        hooks.inject("EnumerateDeviceExtensionProperties", VK_ERROR_OUT_OF_HOST_MEMORY);
        hooks.inject("EnumerateDeviceExtensionProperties", VK_ERROR_UNKNOWN, times: 99);
        assert(create(desc, hooks).error == GpuError.unsupported);
    }
}

/// A missing GPU and an unsupported request say so.
@("rhi.vulkan.device.refusal.reasons")
@system unittest
{
    { auto probe = open(Gpu.lavapipe); }
    auto sink = new Sink;
    assert(refuse(sink, null, "no such GPU").error == GpuError.unsupported && sink.said("no such GPU"));
    DeviceDesc windows = { presentation: true, diagnostics: sink.diagnostics };
    assert(create(windows).error == GpuError.unsupported && sink.said("presentation"));
}

/// The host's own older Mesa lacks the extensions, and each is named. The
/// loader reads its drivers from the environment, so a child process asks.
@("rhi.vulkan.device.refusal.systemMesa")
@system unittest
{
    import std.file : exists, thisExePath;
    import std.process : environment, execute;

    enum icd = "/run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json";
    enum marker = "SPARKLES_RHI_REFUSAL_CHILD";
    if (marker in environment)
    {
        auto sink = new Sink;
        DeviceDesc desc = { diagnostics: sink.diagnostics };
        const made = create(desc);
        if (made.device !is null)
        {
            destroyDevice(cast(Device*) made.device);
            skipTest("the host's Mesa meets the requirements");
        }
        assert(made.error == GpuError.unsupported, sink.last.idup);
        if (sink.said("no Vulkan GPU") || sink.said("vkEnumeratePhysicalDevices"))
            skipTest("the host's Mesa finds no GPU");
        foreach (name; ["VK_EXT_descriptor_heap", "VK_KHR_device_address_commands"])
            assert(sink.said(name), sink.last.idup);
        return;
    }
    if (!icd.exists)
        skipTest("needs the host's own Mesa");
    const child = execute([thisExePath, "--no-runner", "-i", "refusal.systemMesa"],
        ["VK_DRIVER_FILES": icd, marker: "1"]);
    assert(child.status == 0, child.output);
    if (child.output.canFind("the host's Mesa "))
        skipTest("the host's Mesa finds no GPU, or meets the requirements");
}

// ---------------------------------------------------------------------------
// Memory

/// Each memory type's pointer, address and size (RHM1, RHM2).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.memory.heaps." ~ __traits(identifier, gpu))
    @system unittest
    {
        auto f = open(gpu);
        foreach (type; EnumMembers!MemoryType)
            foreach (size; [1UL, 4096, (1 << 20) + 3])
            {
                const heap = createGpuHeap(f.device, size, type);
                assert(heap && heap.size == size && heap.error == GpuError.none);
                assert(heap.address != 0 && heap.address % f.caps.rootAlignment == 0);
                assert((heap.cpu is null) == (type == MemoryType.gpuOnly));
                if (heap.cpu !is null)
                {
                    auto bytes = (cast(ubyte*) heap.cpu)[0 .. heap.size];
                    bytes[0] = 7;
                    bytes[$ - 1] = 9;
                    assert(bytes[$ - 1] == 9);
                }
                const copy = heap; // any one copy is destroyed (RHM3)
                destroyGpuHeap(copy);
            }
        destroyGpuHeap(GpuHeap.init);
    }

/// A heap that cannot be made is empty and says why, and the rest are intact.
@("rhi.vulkan.memory.failures")
@system unittest
{
    auto hooks = new TestHooks;
    auto f = open(Gpu.lavapipe, hooks);
    auto kept = createGpuHeap(f.device, 64);
    kept.cpu[0 .. 64] = 3;
    assert(createGpuHeap(f.device, 0).error == GpuError.invalidArgument && f.sink.said("no bytes"));
    f.sink.forget();
    assert(createTextureHeap(f.device, 0).error == GpuError.invalidArgument && f.sink.said("no bytes"));
    assert(createGpuHeap(f.device, ulong.max).error == GpuError.outOfMemory);
    assert(createTextureHeap(f.device, ulong.max).error == GpuError.outOfMemory);
    foreach (call; ["CreateBuffer", "AllocateMemory", "BindBufferMemory", "MapMemory"])
    {
        // Every memory type is tried before an allocation fails.
        hooks.inject(call, VK_ERROR_OUT_OF_HOST_MEMORY);
        const heap = createGpuHeap(f.device, 64);
        assert(!heap && heap.error == GpuError.outOfMemory && heap.cpu is null && heap.address == 0, call);
        assert(hooks.spent);
    }
    hooks.inject("AllocateMemory", VK_ERROR_TOO_MANY_OBJECTS);
    assert(createTextureHeap(f.device, 64).error == GpuError.outOfMemory);
    foreach (call; ["CreateSemaphore", "CreateCommandPool", "AllocateCommandBuffers"])
    {
        hooks.inject(call, VK_ERROR_OUT_OF_DEVICE_MEMORY);
        if (call == "CreateSemaphore")
            assert(createTimeline(f.device) is null);
        else
            assert(createCommandPool(f.device) is null);
        assert(hooks.spent && f.sink.said("OUT_OF_DEVICE_MEMORY"));
    }
    assert(kept.cpu[63] == 3 && !deviceStatus(f.device).lost);
    destroyGpuHeap(kept);
}

/// The host's memory runs out at each request of each creation in turn: every
/// one gives `outOfMemory`, in its value or by name in its report, leaves
/// nothing behind, and the next succeeds (RHG1).
@("rhi.vulkan.memory.hostFull")
@system unittest
{
    import std.conv : text;
    import sparkles.rhi.host : failsAt;

    auto f = open(Gpu.lavapipe);
    TextureDesc image = { extent: Uint32x3(16, 16, 1) };
    auto textures = createTextureHeap(f.device, 1 << 20);

    /// `make` says whether it made its object, which it destroys.
    void each(string call, uint requests, bool delegate(out GpuError) make)
    {
        uint failed;
        foreach (uint at; 1 .. 100)
        {
            const before = f.sink.count;
            failsAt = at;
            GpuError error;
            const made = make(error);
            if (failsAt != 0)
            {
                failsAt = 0;
                assert(made, call);
                break;
            }
            ++failed;
            assert(!made, call);
            if (error == GpuError.none)
                assert(f.sink.count == before + 1 && f.sink.said("(outOfMemory)"), call);
            else
                assert(error == GpuError.outOfMemory, call);
        }
        assert(failed == requests, text(call, " makes ", failed, " requests"));
    }

    each("createGpuHeap", 2, (out e) {
        const made = createGpuHeap(f.device, 64);
        e = made.error;
        destroyGpuHeap(made);
        return !!made;
    });
    each("createTextureHeap", 2, (out e) {
        const made = createTextureHeap(f.device, 64);
        e = made.error;
        destroyTextureHeap(made);
        return made.error == GpuError.none;
    });
    each("createTexture", 2, (out e) {
        auto made = createTexture(f.device, image, textures, 0);
        destroyTexture(made);
        return made !is null;
    });
    each("createTimeline", 2, (out e) {
        auto made = createTimeline(f.device);
        destroyTimeline(made);
        return made !is null;
    });
    each("createCommandPool", 5, (out e) {
        auto made = createCommandPool(f.device, CommandPoolDesc(commandBuffers: 2));
        destroyCommandPool(made);
        return made !is null;
    });
    destroyTextureHeap(textures);
}

/// A creation the driver fails for a reason nobody mapped gives `driverError` or
/// null, one report and a live device, whose next creation succeeds; memory
/// gives `outOfMemory` (RHG1, RHI-D189).
@("rhi.vulkan.memory.unmappedFailures")
@system unittest
{
    { auto probe = open(Gpu.lavapipe); }
    auto closed = new TestHooks;
    auto said = new Sink;
    closed.inject("CreateDevice", VK_ERROR_UNKNOWN);
    DeviceDesc desc = { adapter: Gpu.lavapipe, diagnostics: said.diagnostics };
    assert(create(desc, closed).error == GpuError.driverError && said.count == 1);

    auto hooks = new TestHooks;
    auto f = open(Gpu.lavapipe, hooks);
    TextureDesc image = { extent: Uint32x3(16, 16, 1) };
    auto textures = createTextureHeap(f.device, 1 << 20);
    foreach (unmapped; [true, false])
        static foreach (call; ["CreateBuffer", "AllocateMemory", "BindBufferMemory", "MapMemory", "AllocateMemory heap",
                "CreateSemaphore", "CreateCommandPool", "AllocateCommandBuffers", "CreateImage", "BindImageMemory"])
        {{
            const expected = unmapped ? GpuError.driverError : GpuError.outOfMemory;
            bool make(out GpuError error)
            {
                static if (call == "AllocateMemory heap")
                {
                    const made = createTextureHeap(f.device, 64);
                    error = made.error;
                    destroyTextureHeap(made);
                }
                else static if (call == "CreateSemaphore")
                {
                    auto made = createTimeline(f.device);
                    destroyTimeline(made);
                }
                else static if (call == "CreateCommandPool" || call == "AllocateCommandBuffers")
                {
                    auto made = createCommandPool(f.device);
                    destroyCommandPool(made);
                }
                else static if (call == "CreateImage" || call == "BindImageMemory")
                {
                    auto made = createTexture(f.device, image, textures, 0);
                    destroyTexture(made);
                }
                else
                {
                    const made = createGpuHeap(f.device, 64);
                    error = made.error;
                    destroyGpuHeap(made);
                }
                static if (is(typeof(made) : const(void)*))
                    return made !is null;
                else
                    return cast(bool) made;
            }

            enum native = call == "AllocateMemory heap" ? "AllocateMemory" : call;
            hooks.inject(native, unmapped ? VK_ERROR_UNKNOWN : VK_ERROR_OUT_OF_HOST_MEMORY);
            const before = f.sink.count;
            GpuError error;
            assert(!make(error) && hooks.spent, call);
            static if (call == "CreateBuffer" || call == "AllocateMemory" || call == "BindBufferMemory"
                || call == "MapMemory" || call == "AllocateMemory heap")
                assert(error == expected, call);
            assert(f.sink.count == before + 1 && !deviceStatus(f.device).lost, call);
            assert(make(error) && error == GpuError.none, call);
        }}
    destroyTextureHeap(textures);
}

/// A full memory heap sends what the CPU writes to the next type that serves.
@("rhi.vulkan.memory.fallsBack")
@system unittest
{
    auto hooks = new TestHooks;
    auto f = open(Gpu.discrete, hooks);
    hooks.inject("AllocateMemory", VK_ERROR_OUT_OF_DEVICE_MEMORY);
    const heap = createGpuHeap(f.device, 64);
    assert(heap && heap.cpu !is null && hooks.spent);
    destroyGpuHeap(heap);
}

/// A memory heap smaller than what is asked is not tried: the driver need not
/// refuse it (RHM1, RHM6). The layout is that of a discrete GPU whose
/// CPU-visible video memory is a small window, which none here has.
@("rhi.vulkan.memory.smallMemoryHeap")
@system unittest
{
    enum ulong window = 1 << 20;
    auto hooks = new TestHooks;
    hooks.events = new Event[1024];
    hooks.adjust = (ref VkPhysicalDeviceProperties, ref VkPhysicalDeviceMemoryProperties memory, ref ulong) {
        foreach (ref heap; memory.memoryHeaps[0 .. memory.memoryHeapCount])
            if (heap.flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT)
                heap.size = window;
    };
    auto f = open(Gpu.discrete, hooks);
    const memory = &st(f.device).memory;
    bool isLocal(ref const Event e)
        => (memory.memoryHeaps[memory.memoryTypes[e.handle].heapIndex].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) != 0;

    foreach (type; EnumMembers!MemoryType)
        foreach (size; [window / 2, 2 * window])
        {
            hooks.clearLog();
            const heap = createGpuHeap(f.device, size, type);
            assert(heap && heap.size == size);
            size_t tries;
            foreach (ref event; hooks.log)
                if (event.name == "AllocateMemory")
                {
                    ++tries;
                    assert(event.size <= memory.memoryHeaps[memory.memoryTypes[event.handle].heapIndex].size,
                        "an allocation larger than its memory heap");
                    assert(isLocal(event) == (size < window && type != MemoryType.readback));
                }
            assert(tries == 1);
            destroyGpuHeap(heap);
        }
    hooks.clearLog();
    const textures = createTextureHeap(f.device, window);
    assert(textures && createTextureHeap(f.device, 2 * window).error == GpuError.outOfMemory);
    assert(hooks.count("AllocateMemory") == 1);
    destroyTextureHeap(textures);

    // Nowhere to put it.
    foreach (ref heap; st(f.device).memory.memoryHeaps[])
        heap.size = window;
    hooks.clearLog();
    assert(createGpuHeap(f.device, 2 * window).error == GpuError.outOfMemory && hooks.count("AllocateMemory") == 0);
}

/// A texture is accepted only for what the record says its format does (RHG9),
/// and only where the heaps' memory and alignment hold it (RHM7).
@("rhi.vulkan.memory.refusedByTheRecord")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.hidden = ["imageCubeArray"];
    auto f = open(Gpu.lavapipe, hooks);
    const heap = createTextureHeap(f.device, 1 << 20);
    void check(TextureDesc desc, bool taken)
    {
        assert((getTextureSizeAlign(f.device, desc).size != 0) == taken);
        auto texture = createTexture(f.device, desc, heap, 0);
        assert((texture !is null) == taken);
        destroyTexture(texture);
    }

    with (TextureUsage)
    {
        TextureDesc deep = { extent: Uint32x3(16, 16, 1), format: Format.d32FloatS8Uint,
            usage: depthStencilAttachment };
        check(deep, true);
        deep.usage |= transferSource | transferDestination;
        check(deep, false); // the API copies no combined format
        TextureDesc cubes = { type: TextureType.cubeArray, extent: Uint32x3(16, 16, 1), slices: 12 };
        assert(f.caps.formatUses(cubes.format, TextureType.cubeArray) == FormatUse.none);
        check(cubes, false);
    }

    // Neither happens on a driver here, so the device is told otherwise.
    TextureDesc plain = { extent: Uint32x3(16, 16, 1) };
    check(plain, true);
    auto d = st(f.device);
    const type = d.textureMemoryType;
    const alignment = d.caps.textureHeapAlignment;
    d.textureMemoryType = 31;
    check(plain, false);
    d.textureMemoryType = type;
    d.caps.textureHeapAlignment = 1;
    check(plain, false);
    d.caps.textureHeapAlignment = alignment;
    check(plain, true);
    destroyTextureHeap(heap);
}

/// Buffers and images say which queue families share them: all in use where
/// there are several, and none where there is one (RHB4).
@("rhi.vulkan.memory.sharing")
@system unittest
{
    foreach (computeQueues; [0, 1])
    {
        auto hooks = new TestHooks;
        hooks.images.items = new ImageCreation[2];
        hooks.buffers.items = new BufferCreation[2];
        auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: computeQueues));
        hooks.buffers.length = 0; // the device's own
        // The families the device was made with, by what the driver was given.
        uint[] families;
        foreach (queues; hooks.enabledQueues)
            families ~= queues[0];
        assert(families.length == 1 + computeQueues);
        auto heap = createGpuHeap(f.device, 64);
        TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
        auto textures = createTextureHeap(f.device, getTextureSizeAlign(f.device, desc).size);
        auto texture = createTexture(f.device, desc, textures, 0);
        const mode = computeQueues ? VK_SHARING_MODE_CONCURRENT : VK_SHARING_MODE_EXCLUSIVE;
        assert(hooks.images.all.length == 1 && hooks.buffers.all.length == 1);
        assert(hooks.images.all[0].info.sharingMode == mode && hooks.images.all[0].families.all == families);
        assert(hooks.buffers.all[0].info.sharingMode == mode && hooks.buffers.all[0].families.all == families);
        destroyTexture(texture);
        destroyTextureHeap(textures);
        destroyGpuHeap(heap);
    }
}

/// Each image is asked for as its description says, and bound where the program
/// placed it (RHM6, RHM7, RHB5).
@("rhi.vulkan.memory.images")
@system unittest
{
    auto hooks = new TestHooks;
    hooks.images.items = new ImageCreation[8];
    hooks.binds.items = new Bind[8];
    auto f = open(Gpu.discrete, hooks);
    hooks.binds.length = 0; // of the device's own

    static struct Case
    {
        TextureDesc desc;
        VkImageType type;
        VkFormat format;
        uint usage;
        uint flags;
        VkFormat[] some; /// Formats the list must hold; none is no list.
    }

    enum uint sampled = VK_IMAGE_USAGE_SAMPLED_BIT;
    enum uint moved = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    enum TextureUsage copied = TextureUsage.sampled | TextureUsage.transferSource | TextureUsage.transferDestination;
    enum uint views = VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT, cube = VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT;
    Case[] cases = [
        Case(TextureDesc(extent: Uint32x3(64, 32, 1), mipLevels: 7, usage: copied), VK_IMAGE_TYPE_2D,
            VK_FORMAT_R8G8B8A8_UNORM, sampled | moved, 0),
        Case(TextureDesc(type: TextureType.twoDArray, extent: Uint32x3(16, 16, 1), slices: 5,
            usage: TextureUsage.sampled | TextureUsage.colorAttachment), VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
            sampled | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, 0),
        Case(TextureDesc(type: TextureType.threeD, extent: Uint32x3(16, 8, 4), format: Format.r32Float,
            usage: TextureUsage.sampled | TextureUsage.storage), VK_IMAGE_TYPE_3D, VK_FORMAT_R32_SFLOAT,
            sampled | VK_IMAGE_USAGE_STORAGE_BIT, 0),
        Case(TextureDesc(type: TextureType.oneD, extent: Uint32x3(16, 1, 1)), VK_IMAGE_TYPE_1D,
            VK_FORMAT_R8G8B8A8_UNORM, sampled, 0),
        Case(TextureDesc(type: TextureType.cube, extent: Uint32x3(16, 16, 1), slices: 6), VK_IMAGE_TYPE_2D,
            VK_FORMAT_R8G8B8A8_UNORM, sampled, cube),
        Case(TextureDesc(type: TextureType.cubeArray, extent: Uint32x3(16, 16, 1), slices: 12, mutableFormat: true),
            VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM, sampled, cube | views,
            [VK_FORMAT_R8G8B8A8_UNORM, VK_FORMAT_R8G8B8A8_SRGB, VK_FORMAT_R32_UINT]),
        Case(TextureDesc(extent: Uint32x3(16, 16, 1), format: Format.bc7Srgb, mutableFormat: true), VK_IMAGE_TYPE_2D,
            VK_FORMAT_BC7_SRGB_BLOCK, sampled, views, [VK_FORMAT_BC7_SRGB_BLOCK, VK_FORMAT_BC7_UNORM_BLOCK]),
        Case(TextureDesc(extent: Uint32x3(16, 16, 1), format: Format.d32Float, mutableFormat: true,
            usage: TextureUsage.depthStencilAttachment), VK_IMAGE_TYPE_2D, VK_FORMAT_D32_SFLOAT,
            VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, 0),
    ];

    // All in one heap, each after the last.
    ulong[] offsets;
    ulong end;
    foreach (ref c; cases)
    {
        const needs = getTextureSizeAlign(f.device, c.desc);
        assert(needs.size != 0);
        end = (end + needs.alignment - 1) / needs.alignment * needs.alignment;
        offsets ~= end;
        end += needs.size;
    }
    auto heap = createTextureHeap(f.device, end);
    Texture*[] made;
    foreach (i, ref c; cases)
    {
        made ~= createTexture(f.device, c.desc, heap, offsets[i]);
        assert(made[i] !is null);
    }
    assert(hooks.images.all.length == cases.length && hooks.binds.all.length == cases.length);
    foreach (i, ref c; cases)
    {
        const image = &hooks.images.all[i];
        const extent = VkExtent3D(c.desc.extent.x, c.desc.extent.y, c.desc.extent.z);
        assert(image.info.imageType == c.type && image.info.format == c.format && image.info.extent == extent);
        assert(image.info.mipLevels == c.desc.mipLevels && image.info.arrayLayers == c.desc.slices);
        assert(image.info.samples == VK_SAMPLE_COUNT_1_BIT && image.info.tiling == VK_IMAGE_TILING_OPTIMAL);
        assert(image.info.usage == c.usage && image.info.flags == c.flags);
        assert(image.info.initialLayout == VK_IMAGE_LAYOUT_UNDEFINED);
        const list = image.formats[0 .. image.listed];
        assert((list.length == 0) == (c.some.length == 0));
        foreach (format; c.some)
            assert(list.canFind(format));
        // None that is no view of it: another size, or a block for a texel.
        assert(!list.canFind(VK_FORMAT_R8_UNORM) && !list.canFind(VK_FORMAT_BC3_UNORM_BLOCK));
        assert(hooks.binds.all[i] == Bind(cast(ulong) st(made[i]).native.image, st(heap.owner).native.memory,
            offsets[i]));
    }
    foreach (texture; made)
        destroyTexture(texture);
    destroyTextureHeap(heap);
}

/// A device's queues are as many native ones, and a submission goes to the one
/// it names (RHQ1, RHG3); a timeline starts where it was asked to (RHQ3).
@("rhi.vulkan.device.queuesAndTimelines")
@system unittest
{
    import std.algorithm.iteration : uniq;
    import std.algorithm.sorting : sort;
    import std.array : array;

    auto hooks = new TestHooks;
    hooks.queues.items = new NativeQueue[8];
    hooks.semaphores.items = new ulong[8];
    hooks.captureSubmits = true;
    auto f = open(Gpu.discrete, hooks, DeviceDesc(computeQueues: 3));
    assert(f.caps.queues.length == 4);
    const asked = hooks.queues.all;
    assert(asked.length == 4 && hooks.enabledQueues.length == 2 && hooks.enabledQueues[1][1] == 3);
    size_t at;
    foreach (queues; hooks.enabledQueues)
        foreach (index; 0 .. queues[1])
        {
            assert(asked[at].family == queues[0] && asked[at].index == index);
            ++at;
        }
    auto handles = new size_t[4];
    foreach (i, ref queue; asked)
        handles[i] = cast(size_t) queue.handle;
    assert(handles.dup.sort.uniq.array.length == 4);

    foreach (uint i; 0 .. 4)
    {
        const initial = 40 + i;
        auto t = createTimeline(f.device, i, initial);
        ulong value;
        assert(queryTimeline(t, value) == GpuError.none && value == initial);
        assert(hooks.semaphores.all[i] == initial);
        SubmitDesc desc = { completion: TimelinePoint(t, initial) };
        assert(submit(f.device, desc, i) == GpuError.invalidArgument, "not past the initial value");
        desc.completion.value = initial + 1;
        assert(submit(f.device, desc, i) == GpuError.none);
        assert(hooks.submitCount == i + 1 && cast(size_t) hooks.submits[i].queue == handles[i]);
        hooks.reach(t, initial + 1);
        destroyTimeline(t);
    }
}

/// A null handle cannot say why, so the callback names the value (RHG1).
@("rhi.vulkan.device.nullsAreNamed")
@system unittest
{
    auto hooks = new TestHooks;
    auto f = open(Gpu.lavapipe, hooks);
    TextureDesc desc = { extent: Uint32x3(16, 16, 1) };
    const room = getTextureSizeAlign(f.device, desc);
    auto heap = createTextureHeap(f.device, room.size);
    auto texture = createTexture(f.device, desc, heap, 0);

    void expect(const void* made, string call, string value, size_t line = __LINE__)
    {
        import std.conv : to;

        assert(made is null && f.sink.said(call) && f.sink.said("(" ~ value ~ ")"),
            line.to!string ~ ": " ~ f.sink.last.idup);
    }

    expect(createTimeline(f.device, 9), "createTimeline", "invalidArgument");
    expect(createTimeline(f.device, 0, ulong.max), "createTimeline", "invalidArgument");
    expect(createCommandPool(f.device, CommandPoolDesc(queue: 9)), "createCommandPool", "invalidArgument");
    expect(createTexture(f.device, desc, TextureHeap.init, 0), "createTexture", "invalidArgument");
    expect(createTexture(f.device, desc, heap, 1), "createTexture", "invalidArgument");
    expect(createTexture(f.device, TextureDesc(extent: Uint32x3(0, 1, 1)), heap, 0), "createTexture", "unsupported");
    expect(createRenderView(texture), "createRenderView", "invalidArgument");
    expect(createTextureDescriptorHeap(f.device, 0), "createTextureDescriptorHeap", "invalidArgument");
    expect(createSamplerDescriptorHeap(f.device, 0), "createSamplerDescriptorHeap", "invalidArgument");
    expect(createSamplerDescriptorHeap(f.device, uint.max), "createSamplerDescriptorHeap", "outOfMemory");
    expect(createComputePso(f.device, ComputePsoDesc.init), "createComputePso", "invalidArgument");
    expect(createRasterPso(f.device, RasterPsoDesc.init), "createRasterPso", "invalidArgument");
    foreach (failure; [VK_ERROR_OUT_OF_HOST_MEMORY, VK_ERROR_UNKNOWN])
    {
        const value = failure == VK_ERROR_UNKNOWN ? "driverError" : "outOfMemory";
        hooks.inject("CreateSemaphore", failure);
        expect(createTimeline(f.device), "vkCreateSemaphore", value);
        hooks.inject("CreateCommandPool", failure);
        expect(createCommandPool(f.device), "vkCreateCommandPool", value);
        hooks.inject("CreateImage", failure);
        expect(createTexture(f.device, desc, heap, 0), "vkCreateImage", value);
        hooks.inject("CreateBuffer", failure);
        expect(createTextureDescriptorHeap(f.device, 1), "vkCreateBuffer", value);
        hooks.inject("MapMemory", failure);
        expect(createSamplerDescriptorHeap(f.device, 1), "vkMapMemory", value);
    }
    hooks.inject("CreateSemaphore", VK_ERROR_DEVICE_LOST);
    expect(createTimeline(f.device), "vkCreateSemaphore", "deviceLost");
    expect(createTimeline(f.device), "createTimeline", "deviceLost");
    expect(createCommandPool(f.device), "createCommandPool", "deviceLost");
    expect(createTexture(f.device, desc, heap, 0), "createTexture", "deviceLost");
    expect(createRenderView(texture), "createRenderView", "deviceLost");
    expect(createComputePso(f.device, ComputePsoDesc.init), "createComputePso", "deviceLost");
    expect(createRasterPso(f.device, RasterPsoDesc.init), "createRasterPso", "deviceLost");
    expect(createTextureDescriptorHeap(f.device, 1), "createTextureDescriptorHeap", "deviceLost");
    expect(createSamplerDescriptorHeap(f.device, 1), "createSamplerDescriptorHeap", "deviceLost");
    destroyTexture(texture);
    destroyTextureHeap(heap);
    assert(waitIdle(f.device) == GpuError.deviceLost);
}

/// Placement: the reported alignment, every aligned offset that fits, and no
/// other (RHM6, RHM7).
static foreach (gpu; EnumMembers!Gpu)
    @("rhi.vulkan.memory.placement." ~ __traits(identifier, gpu))
    @system unittest
    {
        import std.random : Mt19937, uniform;

        auto f = open(gpu);
        auto rng = Mt19937(7);
        const heap = createTextureHeap(f.device, 64 << 20);
        assert(heap && heap.size == 64 << 20);
        uint placed;
        foreach (_; 0 .. 400)
        {
            const type = cast(TextureType) uniform(0, textureTypeCount, rng);
            const cube = type == TextureType.cube || type == TextureType.cubeArray;
            const x = uniform(1, 300, rng);
            TextureDesc desc = {
                type: type,
                extent: Uint32x3(x, type == TextureType.oneD ? 1 : cube ? x : uniform(1, 300, rng),
                    type == TextureType.threeD ? uniform(1, 20, rng) : 1),
                slices: cube ? (type == TextureType.cube ? 6 : 12) : type == TextureType.twoDArray ? 3 : 1,
                format: cast(Format) uniform(0, formatCount, rng),
                mutableFormat: uniform(0, 4, rng) == 0,
                usage: cast(TextureUsage) uniform(1, 64, rng),
            };
            const needs = getTextureSizeAlign(f.device, desc);
            if (needs.size == 0)
            {
                assert(needs.alignment == 0 && createTexture(f.device, desc, heap, 0) is null, "refused alike");
                continue;
            }
            assert(offers(f.caps.formatUses(desc.format, desc.type), desc.usage), "more than the record offers");
            assert(f.caps.textureHeapAlignment % needs.alignment == 0);
            const last = (heap.size - needs.size) / needs.alignment;
            foreach (offset; [0, last * needs.alignment, uniform(0, last + 1, rng) * needs.alignment])
            {
                auto texture = createTexture(f.device, desc, heap, offset);
                assert(texture !is null, f.sink.last.idup);
                destroyTexture(texture);
                ++placed;
            }
            if (needs.alignment > 1)
                assert(createTexture(f.device, desc, heap, needs.alignment / 2) is null);
            assert(createTexture(f.device, desc, heap, (last + 1) * needs.alignment) is null);
            assert(createTexture(f.device, desc, heap, ulong.max / needs.alignment * needs.alignment) is null);
        }
        assert(placed > 100, "the random descriptions are mostly refused");
        destroyTextureHeap(heap);
    }

/// Descriptions no device takes are refused, not handed to the driver.
@("rhi.vulkan.memory.badDescriptions")
@system unittest
{
    auto f = open(Gpu.lavapipe);
    const heap = createTextureHeap(f.device, 1 << 20);
    TextureDesc good = { extent: Uint32x3(16, 16, 1) };
    assert(getTextureSizeAlign(f.device, good).size != 0);

    void refused(void delegate(ref TextureDesc) change)
    {
        auto desc = good;
        change(desc);
        assert(getTextureSizeAlign(f.device, desc) == SizeAlign.init);
        assert(createTexture(f.device, desc, heap, 0) is null);
    }

    refused((ref d) { d.extent.x = 0; });
    refused((ref d) { d.extent.z = 2; });
    refused((ref d) { d.usage = TextureUsage.none; });
    refused((ref d) { d.format = Format.undefined; });
    refused((ref d) { d.slices = 2; });
    refused((ref d) { d.mipLevels = 6; });
    refused((ref d) { d.type = TextureType.cube; });
    refused((ref d) { d.extent.x = f.caps.maxTexture2D + 1; });
    refused((ref d) { d.format = Format.r32Uint; d.usage = TextureUsage.depthStencilAttachment; });
    assert(createTexture(f.device, good, TextureHeap.init, 0) is null);
    auto other = open(Gpu.lavapipe);
    const foreign = createTextureHeap(other.device, 1 << 20);
    assert(createTexture(f.device, good, foreign, 0) is null && f.sink.said("a heap of another device"));
    destroyTextureHeap(foreign);
    destroyTextureHeap(heap);
}
