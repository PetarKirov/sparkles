/**
Opening and closing a device
($(LINK2 ../../../../../docs/specs/rhi/backends.md, backends), RHB1;
$(LINK2 ../../../../../docs/specs/rhi/SPEC.md, specification), RHG4 to RHG6).

Selection asks every GPU for each thing the contract relies on and writes down
what it lacks, so that a refusal can name all of it. What a device merely may
have is enabled where offered, and reported in the capability record.
*/
module sparkles.rhi.vulkan.device;

import core.stdc.string : strcmp, strlen;

import std.array : staticArray;

import sparkles.base.sync.platform : NativePlatform, Order;

import sparkles.rhi.format : Format, formatCount, getTextureFormatInfo;
import sparkles.rhi.host : make, makeArray, unmake, unmakeArray;
import sparkles.rhi.stages : QueueKind;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.convert : storageFeatures, toVk;
import sparkles.rhi.vulkan.flags : VK_FORMAT_FEATURE_2_BLIT_DST_BIT, VK_FORMAT_FEATURE_2_BLIT_SRC_BIT,
    VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT, VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BLEND_BIT,
    VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT, VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT,
    VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_LINEAR_BIT, VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT,
    VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT;
import sparkles.rhi.vulkan.descriptors : HeapShape, maxDescriptorSize, shapeOf;
import sparkles.rhi.vulkan.loader : GlobalCommands, InstanceCommands;
import sparkles.rhi.vulkan.memory : allocate, heapMemoryTypes, heapUsage, probeTextures, rankMemoryTypes, releaseHeap,
    shapeFlags, supported;
import sparkles.rhi.vulkan.queue : resize, statusOf, waitIdle;
import sparkles.rhi.vulkan.state;
import sparkles.rhi.observation : NativeResult;
import sparkles.vulkan.result : resultName;
import sparkles.vulkan.structure_type : vkInfo;
import sparkles.vulkan.vulkan_c;

version (RhiTestHooks)
    import sparkles.rhi.vulkan.hooks : takeDevice, TestHooks;

package(sparkles.rhi) @system nothrow:

// `VK_API_VERSION_1_4`, which ImportC does not translate.
private enum uint version14 = (1u << 22) | (4u << 12);

// ---------------------------------------------------------------------------
// Requirements

private enum requiredExtensions = [
    "VK_EXT_descriptor_heap", "VK_KHR_device_address_commands", "VK_KHR_shader_untyped_pointers",
];

private enum optionalExtensions = ["VK_KHR_unified_image_layouts", "VK_EXT_mesh_shader"];

/// RHB1's features, as paths into `Features`.
private enum requiredFeatures = [
    "descriptorHeap.descriptorHeap",
    "addressCommands.deviceAddressCommands",
    "untypedPointers.shaderUntypedPointers",
    "vulkan12.bufferDeviceAddress",
    "vulkan12.scalarBlockLayout",
    "vulkan12.timelineSemaphore",
    "vulkan13.synchronization2",
    "vulkan13.dynamicRendering",
    "vulkan13.maintenance4",
    "vulkan14.maintenance5",
    "core.features.multiDrawIndirect",
    "core.features.drawIndirectFirstInstance",
    "core.features.independentBlend",
    "core.features.fragmentStoresAndAtomics",
    "core.features.vertexPipelineStoresAndAtomics",
    "core.features.shaderStorageImageReadWithoutFormat",
    "core.features.shaderStorageImageWriteWithoutFormat",
];

/// What is enabled where offered. No clause relies on one without a query, and
/// what each makes possible is reported by the capability beside it.
private enum optionalFeatures = [
    "core.features.shaderInt16", // `shaderInt16`
    "core.features.shaderInt64", // `shaderInt64`, `largeIndices`
    "core.features.samplerAnisotropy", // `samplerAnisotropy`
    "core.features.depthBiasClamp", // `depthBiasClamp`
    "core.features.imageCubeArray", // the format table's cube arrays
    "core.features.fullDrawIndexUint32", // `maxIndexValue`
    "core.features.textureCompressionBC", // the format table
    "core.features.textureCompressionASTC_LDR", // ditto
    "core.features.textureCompressionETC2", // ditto
    "vulkan11.shaderDrawParameters", // `shaderDrawParameters`
    "vulkan11.storageBuffer16BitAccess", // `storageBuffer16Bit`
    "vulkan12.shaderFloat16", // `shaderFloat16`
    "vulkan12.hostQueryReset", // the timestamps: bits and period
    "unifiedLayouts.unifiedImageLayouts", // none: RHB1 uses it unseen
    "meshShader.meshShader", // `meshShading`
    "meshShader.taskShader", // ditto
];

/// `"core.features.shaderInt16"` to `"shaderInt16"`.
private string lastName(string path) @safe pure
{
    size_t at = path.length;
    while (path[at - 1] != '.')
        --at;
    return path[at .. $];
}

/// The feature structures. They point to one another once linked, so a value
/// stays where it was linked.
private struct Features
{
    VkPhysicalDeviceFeatures2 core;
    VkPhysicalDeviceVulkan11Features vulkan11;
    VkPhysicalDeviceVulkan12Features vulkan12;
    VkPhysicalDeviceVulkan13Features vulkan13;
    VkPhysicalDeviceVulkan14Features vulkan14;
    VkPhysicalDeviceDescriptorHeapFeaturesEXT descriptorHeap;
    VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR addressCommands;
    VkPhysicalDeviceShaderUntypedPointersFeaturesKHR untypedPointers;
    VkPhysicalDeviceUnifiedImageLayoutsFeaturesKHR unifiedLayouts;
    VkPhysicalDeviceMeshShaderFeaturesEXT meshShader;

    @disable this(this);

    /// Chains what a device of `apiVersion` with `has` knows.
    void link(uint apiVersion, ref const Extensions has) nothrow @nogc
    {
        static foreach (i; 0 .. typeof(this).tupleof.length)
            this.tupleof[i] = vkInfo!(typeof(this.tupleof[i]))();
        void** end = &core.pNext;
        void add(T)(ref T part, bool known)
        {
            if (!known)
                return;
            *end = &part;
            end = &part.pNext;
        }

        add(vulkan11, apiVersion >= ((1u << 22) | (2u << 12)));
        add(vulkan12, apiVersion >= ((1u << 22) | (2u << 12)));
        add(vulkan13, apiVersion >= ((1u << 22) | (3u << 12)));
        add(vulkan14, apiVersion >= version14);
        add(descriptorHeap, has.VK_EXT_descriptor_heap);
        add(addressCommands, has.VK_KHR_device_address_commands);
        add(untypedPointers, has.VK_KHR_shader_untyped_pointers);
        add(unifiedLayouts, has.VK_KHR_unified_image_layouts);
        add(meshShader, has.VK_EXT_mesh_shader);
    }
}

/// Which extensions of interest a device has.
private struct Extensions
{
    static foreach (name; requiredExtensions ~ optionalExtensions)
        mixin("bool " ~ name ~ ";");
}

/// Which extension brings the feature structure `member`, if one does.
private string extensionOf(string path) @safe pure
{
    import std.algorithm.searching : startsWith;

    return path.startsWith("descriptorHeap.") ? "VK_EXT_descriptor_heap"
        : path.startsWith("addressCommands.") ? "VK_KHR_device_address_commands"
        : path.startsWith("untypedPointers.") ? "VK_KHR_shader_untyped_pointers"
        : path.startsWith("unifiedLayouts.") ? "VK_KHR_unified_image_layouts"
        : path.startsWith("meshShader.") ? "VK_EXT_mesh_shader" : "";
}

/// The queue family of each kind, and how many queues it has; zero for none.
@safe struct FamilyPlan
{
    uint[3] family;
    uint[3] available;
}

/// ditto
FamilyPlan planFamilies(scope const(VkQueueFamilyProperties)[] families) @safe pure @nogc
{
    enum uint both = VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT;
    enum uint copyOnly = VK_QUEUE_TRANSFER_BIT | VK_QUEUE_SPARSE_BINDING_BIT | VK_QUEUE_PROTECTED_BIT;
    FamilyPlan plan;
    foreach (i, ref const family; families)
    {
        const flags = family.queueFlags;
        QueueKind kind;
        if ((flags & both) == both)
            kind = QueueKind.general;
        else if ((flags & both) == VK_QUEUE_COMPUTE_BIT)
            kind = QueueKind.computeOnly;
        // Video and other engines copy too, but are not for copies.
        else if ((flags & VK_QUEUE_TRANSFER_BIT) && !(flags & ~copyOnly))
            kind = QueueKind.copyOnly;
        else
            continue;
        if (plan.available[kind] == 0)
        {
            plan.family[kind] = cast(uint) i;
            plan.available[kind] = family.queueCount;
        }
    }
    return plan;
}

///
@("rhi.vulkan.device.planFamilies")
@safe pure nothrow @nogc unittest
{
    enum uint G = VK_QUEUE_GRAPHICS_BIT, C = VK_QUEUE_COMPUTE_BIT, T = VK_QUEUE_TRANSFER_BIT,
        V = VK_QUEUE_VIDEO_DECODE_BIT_KHR;
    static VkQueueFamilyProperties family(uint flags, uint count)
    {
        VkQueueFamilyProperties p;
        p.queueFlags = flags;
        p.queueCount = count;
        return p;
    }

    const VkQueueFamilyProperties[5] families = [
        family(V | T, 2), family(T, 1), family(C | T, 4), family(G | C | T, 1), family(C, 9),
    ];
    const plan = planFamilies(families[]);
    assert(plan.family == [3, 2, 1] && plan.available == [1, 4, 1]);
    // Graphics alone is no general queue.
    assert(planFamilies([family(G | T, 1)]) == FamilyPlan.init);
}

/// A GPU, and what it lacks.
private struct Candidate
{
    VkPhysicalDevice physical;
    VkPhysicalDeviceProperties properties;
    VkPhysicalDeviceMemoryProperties memory;
    Extensions extensions;
    FamilyPlan plan;
    VkQueueFamilyProperties[32] families;
    bool[optionalFeatures.length] offered;
    ulong maxTimelineStep;
    ulong maxBufferSize;
    ulong maxAllocationSize;
    HeapShape[2] descriptorShapes;
    WorkgroupLimits[3] workgroups;
    string[32] missing;
    uint missingCount;

    void miss(string name) nothrow @nogc
    {
        missing[missingCount++] = name;
    }

    /// Fewer is better among the unfit, and a faster kind among the fit.
    bool betterThan(ref const Candidate other) const nothrow @nogc
    {
        static int rank(VkPhysicalDeviceType type) nothrow @nogc
        {
            switch (type)
            {
            case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: return 4;
            case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: return 3;
            case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: return 2;
            case VK_PHYSICAL_DEVICE_TYPE_CPU: return 0;
            default: return 1;
            }
        }

        return missingCount != other.missingCount ? missingCount < other.missingCount
            : rank(properties.deviceType) > rank(other.properties.deviceType);
    }
}

// ---------------------------------------------------------------------------
// Opening

/// What opening a device is given besides its description.
private struct Extra
{
    version (RhiTestHooks) TestHooks* hooks;

    bool hides(scope const(char)[] name) const nothrow @nogc
    {
        version (RhiTestHooks)
            return hooks !is null && hooks.hides(name);
        else
            return false;
    }

    /// How many queues of a kind are made up.
    uint pretends(size_t kind) const nothrow @nogc
    {
        version (RhiTestHooks)
            return hooks is null ? 0 : hooks.pretendQueues[kind];
        else
            return 0;
    }
}

DeviceInit createDevice(ref const DeviceDesc desc) => open(desc, Extra.init);

version (RhiTestHooks)
    /// A device whose driver `hooks` stands before. They outlive it.
    DeviceInit createDeviceWithHooks(in DeviceDesc desc, TestHooks* hooks) => open(desc, Extra(hooks));

private DeviceInit open(ref const DeviceDesc desc, Extra extra)
{
    if (desc.presentation)
    {
        desc.diagnostics.report("createDevice: presentation is not supported yet");
        return DeviceInit(null, GpuError.unsupported);
    }
    auto d = make!DeviceState();
    if (d is null)
        return DeviceInit(null, GpuError.outOfMemory);
    d.diagnostics = cast() desc.diagnostics;
    version (RhiTestHooks)
    {
        d.hooks = extra.hooks;
        d.recordAccesses = extra.hooks !is null && extra.hooks.recordAccesses;
    }
    auto error = openInstance(*d, desc.validation);
    // A candidate is a few kilobytes, past what a fiber's stack should hold.
    auto best = make!Candidate();
    if (error == GpuError.none)
        error = best is null ? GpuError.outOfMemory : choose(*d, desc.adapter, extra, *best);
    if (error == GpuError.none)
        error = openDevice(*d, desc, extra, *best);
    unmake(best);
    if (error != GpuError.none)
    {
        close(*d);
        unmake(d);
        return DeviceInit(null, error);
    }
    static shared ulong generations;
    d.generation = NativePlatform.fetchAdd!(Order.relaxed)(generations, 1UL) + 1;
    return DeviceInit(cast(Device*) d, GpuError.none);
}

private GpuError openInstance(ref DeviceState d, Validation validation)
{
    import sparkles.vulkan.loader : loadGetInstanceProcAddr;

    auto loaded = loadGetInstanceProcAddr();
    if (loaded.hasError)
    {
        d.diagnostics.report("createDevice: ", loaded.error);
        return GpuError.unsupported;
    }
    const resolve = loaded.value;
    GlobalCommands global;
    if (const name = global.load((name) => cast(void*) resolve(null, name)))
    {
        d.diagnostics.report("createDevice: the Vulkan loader lacks ", name);
        return GpuError.unsupported;
    }
    uint loaderVersion;
    if (global.enumerateInstanceVersion(&loaderVersion) != VK_SUCCESS || loaderVersion < version14)
    {
        d.diagnostics.report("createDevice: the Vulkan loader is older than Vulkan 1.4");
        return GpuError.unsupported;
    }

    const(char)* layer = "VK_LAYER_KHRONOS_validation";
    const(char)*[2] extensions = ["VK_EXT_debug_utils", "VK_EXT_layer_settings"];
    const on = cast(VkBool32) VK_TRUE;
    VkLayerSettingEXT setting = {
        pLayerName: layer, pSettingName: "validate_sync", type: VK_LAYER_SETTING_TYPE_BOOL32_EXT,
        valueCount: 1, pValues: &on,
    };
    auto settings = vkInfo(VkLayerSettingsCreateInfoEXT(settingCount: 1, pSettings: &setting));
    auto messages = vkInfo(VkDebugUtilsMessengerCreateInfoEXT(
        messageSeverity: VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT
            | VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
        messageType: VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT,
        pfnUserCallback: &onValidationMessage, pUserData: &d.diagnostics));
    auto application = vkInfo(VkApplicationInfo(pEngineName: "sparkles:rhi", apiVersion: version14));
    auto info = vkInfo(VkInstanceCreateInfo(pApplicationInfo: &application));
    if (validation != Validation.off)
    {
        info.enabledLayerCount = 1;
        info.ppEnabledLayerNames = &layer;
        info.enabledExtensionCount = validation == Validation.synchronization ? 2 : 1;
        info.ppEnabledExtensionNames = extensions.ptr;
        if (validation == Validation.synchronization)
            info.pNext = &settings;
    }
    VkResult result;
    if (!injected!"CreateInstance"(d, result))
        result = global.createInstance(&info, allocatorOf(d), &d.instance);
    if (result == VK_ERROR_INCOMPATIBLE_DRIVER)
    {
        d.diagnostics.report("createDevice: no Vulkan driver is installed");
        return GpuError.unsupported;
    }
    if (result == VK_ERROR_LAYER_NOT_PRESENT || result == VK_ERROR_EXTENSION_NOT_PRESENT)
    {
        // Never run unchecked where checks were asked for.
        d.diagnostics.report("createDevice: the validation layer is missing, or too old");
        return GpuError.unsupported;
    }
    if (const error = creationError(d, result, "vkCreateInstance"))
        return error;
    if (const name = d.instanceCommands.load((name) => cast(void*) resolve(d.instance, name)))
    {
        d.diagnostics.report("createDevice: the Vulkan instance lacks ", name);
        return GpuError.unsupported;
    }
    if (validation != Validation.off)
    {
        const create = cast(PFN_vkCreateDebugUtilsMessengerEXT) resolve(d.instance, "vkCreateDebugUtilsMessengerEXT");
        d.destroyMessenger = cast(PFN_vkDestroyDebugUtilsMessengerEXT)
            resolve(d.instance, "vkDestroyDebugUtilsMessengerEXT");
        if (create is null || d.destroyMessenger is null)
            return GpuError.unsupported;
        if (const error = creationError(d, create(d.instance, &messages, allocatorOf(d), &d.messenger),
                "vkCreateDebugUtilsMessengerEXT"))
            return error;
    }
    return GpuError.none;
}

/// Hands a validation message to the device's callback. The layer calls it on
/// the thread whose call it is about.
private extern (C) uint onValidationMessage(VkDebugUtilsMessageSeverityFlagBitsEXT, uint,
    const(VkDebugUtilsMessengerCallbackDataEXT)* data, void* user) @nogc
{
    if (data is null || data.pMessage is null)
        return VK_FALSE;
    const id = data.pMessageIdName is null ? null : data.pMessageIdName[0 .. strlen(data.pMessageIdName)];
    report(*cast(const(Diagnostics)*) user, "validation: ", id, ": ", data.pMessage[0 .. strlen(data.pMessage)]);
    return VK_FALSE;
}

/// Whether `part` occurs in `text`.
private bool contains(scope const(char)[] text, scope const(char)[] part) @safe pure @nogc
{
    foreach (at; 0 .. text.length < part.length ? 0 : text.length - part.length + 1)
        if (text[at .. at + part.length] == part)
            return true;
    return false;
}

/// Fills `list` by the native enumeration `name`, which `call` makes, and starts
/// again when more came between its two calls.
private GpuError enumerate(string name, T)(ref DeviceState d, ref T[] list,
    scope VkResult delegate(uint* count, T* items) nothrow @nogc call) @nogc
{
    for (;;)
    {
        uint count;
        VkResult result;
        if (!injected!name(d, result))
            result = call(&count, null);
        bool ok = true;
        if (result == VK_SUCCESS && count != 0)
        {
            list = makeArray!T(count, ok);
            if (ok && !injected!name(d, result))
                result = call(&count, list.ptr);
        }
        if (ok && result == VK_SUCCESS)
        {
            list = list[0 .. count];
            return GpuError.none;
        }
        unmakeArray(list);
        if (ok && result == VK_INCOMPLETE)
            continue;
        d.diagnostics.report("vk" ~ name, ": ", ok ? resultName(result) : "out of memory");
        // Older loaders say so of a host without a driver.
        static if (name == "EnumeratePhysicalDevices")
            if (ok && result == VK_ERROR_INITIALIZATION_FAILED)
                return GpuError.unsupported;
        return !ok || submissionResult(result) == NativeResult.outOfMemory ? GpuError.outOfMemory : GpuError.driverError;
    }
}

/// Finds the best GPU whose name contains `adapter`.
private GpuError choose(ref DeviceState d, scope const(char)[] adapter, Extra extra, ref Candidate best)
{
    VkPhysicalDevice[] devices;
    if (const error = enumerate!"EnumeratePhysicalDevices"(d, devices, (uint* count, VkPhysicalDevice* items)
            => d.instanceCommands.enumeratePhysicalDevices(d.instance, count, items)))
        return error;
    scope (exit)
        unmakeArray(devices);
    auto candidate = make!Candidate();
    scope (exit)
        unmake(candidate);
    if (candidate is null)
        return GpuError.outOfMemory;
    bool any;
    uint skipped, skippedForMemory;
    foreach (physical; devices)
    {
        *candidate = Candidate.init;
        identify(d, physical, extra, *candidate);
        const name = candidate.properties.deviceName[0 .. strlen(candidate.properties.deviceName.ptr)];
        if (!contains(name, adapter))
            continue;
        // One GPU that cannot be asked does not stand in another's way.
        if (const error = inspect(d, extra, *candidate))
        {
            d.diagnostics.report("createDevice: ", name, " could not be inspected and is passed over");
            ++skipped;
            skippedForMemory += error == GpuError.outOfMemory;
            continue;
        }
        if (!any || candidate.betterThan(best))
            best = *candidate;
        any = true;
    }
    if (!any && skipped)
    {
        d.diagnostics.report("createDevice: no GPU could be inspected");
        return skippedForMemory == skipped ? GpuError.outOfMemory : GpuError.unsupported;
    }
    if (!any)
    {
        d.diagnostics.report("createDevice: no Vulkan GPU", adapter.length ? " whose name contains " : "", adapter);
        return GpuError.unsupported;
    }
    if (best.missingCount == 0)
        return GpuError.none;
    const(char)[][2 * best.missing.length + 2] parts;
    parts[0] = "createDevice: no GPU meets the requirements; the best lacks: ";
    size_t n = 1;
    foreach (i, name; best.missing[0 .. best.missingCount])
    {
        if (i != 0)
            parts[n++] = ", ";
        parts[n++] = name;
    }
    d.diagnostics.report(parts[0 .. n]);
    return GpuError.unsupported;
}

/// Writes down what `physical` is.
private void identify(ref DeviceState d, VkPhysicalDevice physical, Extra extra, ref Candidate c)
{
    c.physical = physical;
    auto vulkan12 = vkInfo!VkPhysicalDeviceVulkan12Properties();
    auto vulkan13 = vkInfo!VkPhysicalDeviceVulkan13Properties();
    auto vulkan11 = vkInfo!VkPhysicalDeviceVulkan11Properties();
    auto heaps = vkInfo!VkPhysicalDeviceDescriptorHeapPropertiesEXT();
    auto mesh = vkInfo!VkPhysicalDeviceMeshShaderPropertiesEXT();
    auto properties = vkInfo!VkPhysicalDeviceProperties2();
    d.instanceCommands.getPhysicalDeviceProperties2(physical, &properties);
    c.properties = properties.properties;
    if (c.properties.apiVersion >= version14)
    {
        vulkan12.pNext = &vulkan13;
        vulkan11.pNext = &vulkan12;
        vulkan13.pNext = &heaps; // zeros where the extension is absent
        heaps.pNext = &mesh; // ditto
        properties.pNext = &vulkan11;
        d.instanceCommands.getPhysicalDeviceProperties2(physical, &properties);
        c.maxTimelineStep = vulkan12.maxTimelineSemaphoreValueDifference;
        c.maxBufferSize = vulkan13.maxBufferSize;
        c.maxAllocationSize = vulkan11.maxMemoryAllocationSize;
        c.descriptorShapes = [shapeOf(heaps, samplers: false), shapeOf(heaps, samplers: true)];
    }
    static WorkgroupLimits limits(ref const uint[3] size, uint invocations)
        => WorkgroupLimits(Uint32x3(size[0], size[1], size[2]), invocations);
    c.workgroups = [limits(c.properties.limits.maxComputeWorkGroupSize,
        c.properties.limits.maxComputeWorkGroupInvocations),
        limits(mesh.maxTaskWorkGroupSize, mesh.maxTaskWorkGroupInvocations),
        limits(mesh.maxMeshWorkGroupSize, mesh.maxMeshWorkGroupInvocations)];
    d.instanceCommands.getPhysicalDeviceMemoryProperties(physical, &c.memory);
    version (RhiTestHooks)
        if (extra.hooks !is null && extra.hooks.adjust !is null)
            extra.hooks.adjust(c.properties, c.memory, c.maxAllocationSize);
}

/// How large an attachment the profile promises on a side. Vulkan does for an
/// image, and for what a pass draws into only 7,680 (RHG9, RHI-D249).
private enum uint leastAttachment = 8192;

/// Writes down what the GPU has and lacks.
private GpuError inspect(ref DeviceState d, Extra extra, ref Candidate c)
{
    auto physical = c.physical;
    if (c.properties.apiVersion < version14 || extra.hides("Vulkan 1.4"))
        c.miss("Vulkan 1.4");

    VkExtensionProperties[] extensions;
    if (const error = enumerate!"EnumerateDeviceExtensionProperties"(d, extensions, (uint* count,
            VkExtensionProperties* items)
            => d.instanceCommands.enumerateDeviceExtensionProperties(physical, null, count, items)))
        return error;
    scope (exit)
        unmakeArray(extensions);
    static foreach (name; requiredExtensions ~ optionalExtensions)
        foreach (ref extension; extensions)
            if (!extra.hides(name) && strcmp(extension.extensionName.ptr, name) == 0)
                __traits(getMember, c.extensions, name) = true;
    static foreach (name; requiredExtensions)
        if (!__traits(getMember, c.extensions, name))
            c.miss(name);

    Features features;
    features.link(c.properties.apiVersion, c.extensions);
    d.instanceCommands.getPhysicalDeviceFeatures2(physical, &features.core);
    static foreach (path; requiredFeatures)
    {{
        // A feature goes unnamed where its extension already is.
        enum extension = extensionOf(path);
        static if (extension.length)
            const present = __traits(getMember, c.extensions, extension);
        else
            enum present = true;
        if (present && (mixin("features." ~ path) != VK_TRUE || extra.hides(lastName(path))))
            c.miss(lastName(path));
    }}
    static foreach (i, path; optionalFeatures)
        c.offered[i] = mixin("features." ~ path) == VK_TRUE && !extra.hides(lastName(path));

    foreach (ref shape; c.descriptorShapes)
        if (c.extensions.VK_EXT_descriptor_heap && (shape.stride == 0 || shape.stride > maxDescriptorSize))
        {
            c.miss("descriptors of a size Vulkan allows");
            break;
        }
    if (c.properties.limits.maxFramebufferWidth < leastAttachment)
        c.miss("maxFramebufferWidth of 8192");
    if (c.properties.limits.maxFramebufferHeight < leastAttachment)
        c.miss("maxFramebufferHeight of 8192");
    if (rankMemoryTypes(c.memory, MemoryType.cpuVisible, uint.max).count == 0 || extra.hides("coherent memory"))
        c.miss("coherent memory the CPU can write");
    uint families = c.families.length;
    d.instanceCommands.getPhysicalDeviceQueueFamilyProperties(physical, &families, c.families.ptr);
    c.plan = planFamilies(c.families[0 .. families]);
    if (c.plan.available[QueueKind.general] == 0 || extra.hides("general queue"))
        c.miss("a queue for graphics and compute");
    return GpuError.none;
}

/// Whether the optional feature `name` is offered.
private bool offers(string name)(ref const Candidate c) @nogc
{
    static foreach (i, path; optionalFeatures)
        static if (lastName(path) == name)
            return c.offered[i];
}

private GpuError openDevice(ref DeviceState d, ref const DeviceDesc desc, Extra extra, ref Candidate c)
{
    d.physical = c.physical;
    d.memory = c.memory;
    d.maxAllocations = c.properties.limits.maxMemoryAllocationCount;
    d.maxAttachment = Uint32x2(c.properties.limits.maxFramebufferWidth, c.properties.limits.maxFramebufferHeight);
    d.descriptorShapes = c.descriptorShapes;
    d.workgroups = c.workgroups;

    // The flat index runs over the kinds in their order (RHQ1).
    const uint[3] wanted = [desc.generalQueues == 0 ? 1 : desc.generalQueues, desc.computeQueues, desc.copyQueues];
    uint[3] made;
    uint total;
    VkDeviceQueueCreateInfo[3] queueInfos;
    float[DeviceCaps.maxQueues] priorities = 1;
    foreach (kind; 0 .. 3)
    {
        const offered = c.plan.available[kind], room = DeviceCaps.maxQueues - total;
        made[kind] = wanted[kind] < offered ? wanted[kind] : offered;
        if (made[kind] > room)
            made[kind] = room;
        total += extra.pretends(kind);
        if (made[kind] == 0)
            continue;
        total += made[kind];
        queueInfos[d.familyCount] = vkInfo(VkDeviceQueueCreateInfo(queueFamilyIndex: c.plan.family[kind],
            queueCount: made[kind], pQueuePriorities: priorities.ptr));
        d.families[d.familyCount++] = c.plan.family[kind];
    }

    Features features;
    features.link(version14, c.extensions);
    static foreach (path; requiredFeatures)
        mixin("features." ~ path) = VK_TRUE;
    static foreach (i, path; optionalFeatures)
        mixin("features." ~ path) = c.offered[i];
    const(char)*[requiredExtensions.length + optionalExtensions.length] names;
    uint nameCount;
    static foreach (name; requiredExtensions ~ optionalExtensions)
        if (__traits(getMember, c.extensions, name))
            names[nameCount++] = name;
    auto info = vkInfo(VkDeviceCreateInfo(pNext: &features.core, queueCreateInfoCount: d.familyCount,
        pQueueCreateInfos: queueInfos.ptr, enabledExtensionCount: nameCount, ppEnabledExtensionNames: names.ptr));
    version (RhiTestHooks)
        if (extra.hooks !is null)
            takeDevice(*extra.hooks, info);
    VkResult created;
    if (!injected!"CreateDevice"(d, created))
        created = d.instanceCommands.createDevice(d.physical, &info, allocatorOf(d), &d.handle);
    if (const error = creationError(d, created, "vkCreateDevice"))
        return error;
    if (const name = d.commands.load((name) => cast(void*) d.instanceCommands.getDeviceProcAddr(d.handle, name)))
    {
        d.diagnostics.report("createDevice: the driver lacks ", name);
        return GpuError.unsupported;
    }
    if (d.caps.meshShading && d.commands.cmdDrawMeshTasksEXT is null)
    {
        d.diagnostics.report("createDevice: the driver lacks ", "vkCmdDrawMeshTasksEXT");
        return GpuError.unsupported;
    }

    bool ok;
    d.queues = makeArray!QueueState(total, ok);
    if (!ok)
        return GpuError.outOfMemory;
    uint index;
    foreach (kind; 0 .. 3)
        foreach (i; 0 .. made[kind] + extra.pretends(kind))
        {
            auto queue = &d.queues[index];
            const exists = i < made[kind]; // a made-up one stands on the first general one
            queue.kind = cast(QueueKind) kind;
            queue.family = c.plan.family[exists ? kind : QueueKind.general];
            queue.index = index++;
            native!"GetDeviceQueue"(d, d.handle, queue.family, exists ? cast(uint) i : 0, &queue.handle);
            if (!resize(*queue, desc.queueReservation))
                return GpuError.outOfMemory;
        }
    version (RhiTestHooks)
        if (extra.hooks !is null)
            d.queues[0].serialized = extra.hooks.serializeQueueZero;

    fillCaps(d, c);
    if (!probeTextures(d))
    {
        d.diagnostics.report("createDevice: no memory type holds the device's textures");
        return GpuError.unsupported;
    }
    return openSpare(d);
}

/// Sets aside what an indirect draw over no indices binds, since recording
/// allocates nothing.
private GpuError openSpare(ref DeviceState d) @nogc
{
    d.spare = make!NativeHeap();
    if (d.spare is null)
        return GpuError.outOfMemory;
    if (const error = allocate(d, *d.spare, noIndicesSize, MemoryType.gpuOnly, heapUsage))
        return error;
    auto info = vkInfo(VkBufferDeviceAddressInfo(buffer: d.spare.buffer));
    d.noIndices = native!"GetBufferDeviceAddress"(d, d.handle, &info);
    return GpuError.none;
}

// ---------------------------------------------------------------------------
// The capability record

private void fillCaps(ref DeviceState d, ref const Candidate c) @nogc
{
    auto caps = &d.caps;
    const limits = &c.properties.limits;
    caps.path = DevicePath.vulkanHeap;
    const length = strlen(c.properties.deviceName.ptr);
    caps.nameBuffer[0 .. length] = c.properties.deviceName[0 .. length];
    caps.queueCount = cast(uint) d.queues.length;
    foreach (i, ref queue; d.queues)
    {
        const family = &c.families[queue.family];
        // The host resets the query slots timestamps are written to.
        QueueCaps q = { kind: queue.kind,
            timestampValidBits: offers!"hostQueryReset"(c) ? family.timestampValidBits : 0 };
        // Vulkan requires a granularity of one of the other two (RHG10).
        if (queue.kind == QueueKind.copyOnly)
            q.copyGranularity = Uint32x3(family.minImageTransferGranularity.width,
                family.minImageTransferGranularity.height, family.minImageTransferGranularity.depth);
        caps.queueBuffer[i] = q;
        if (q.timestampValidBits != 0 && limits.timestampPeriod != 0)
            caps.timestampPeriodNs = limits.timestampPeriod;
    }
    // A root is read as a uniform or a storage block (RHP11).
    caps.rootAlignment = 16;
    foreach (least; [limits.minUniformBufferOffsetAlignment, limits.minStorageBufferOffsetAlignment].staticArray)
        if (least > caps.rootAlignment)
            caps.rootAlignment = cast(uint) least;
    caps.maxTimelineStep = c.maxTimelineStep;
    caps.maxTexture2D = limits.maxImageDimension2D;
    enum uint always = (1 << 24) - 1; // what every device draws
    caps.maxIndexValue = offers!"fullDrawIndexUint32"(c) || limits.maxDrawIndexedIndexValue < always
        ? limits.maxDrawIndexedIndexValue : always;
    if (d.maxAllocations != uint.max)
        caps.maxLiveHeaps = d.maxAllocations - 1; // one is the device's own
    caps.samplerAnisotropy = offers!"samplerAnisotropy"(c);
    caps.depthBiasClamp = offers!"depthBiasClamp"(c);
    caps.maxHeapSize = c.maxBufferSize < c.maxAllocationSize ? c.maxBufferSize : c.maxAllocationSize;
    if (!caps.timestampPeriodNs.isNull)
        caps.timestampOutsidePass = caps.timestampInsidePass = TimestampPrecision.stage;
    const readback = rankMemoryTypes(d.memory, MemoryType.readback, heapMemoryTypes(d));
    caps.readbackCached = readback.count != 0
        && (d.memory.memoryTypes[readback.indices[0]].propertyFlags & VK_MEMORY_PROPERTY_HOST_CACHED_BIT) != 0;
    caps.meshShading = offers!"meshShader"(c) && offers!"taskShader"(c);
    caps.atomics32 = true; // every Vulkan device has them
    caps.shaderInt16 = offers!"shaderInt16"(c);
    caps.shaderInt64 = offers!"shaderInt64"(c);
    caps.largeIndices = caps.shaderInt64;
    caps.shaderFloat16 = offers!"shaderFloat16"(c);
    caps.storageBuffer16Bit = offers!"storageBuffer16BitAccess"(c);
    caps.shaderDrawParameters = offers!"shaderDrawParameters"(c);

    foreach (i; 0 .. formatCount)
    {
        auto more = vkInfo!VkFormatProperties3();
        auto properties = vkInfo(VkFormatProperties2(pNext: &more));
        d.instanceCommands.getPhysicalDeviceFormatProperties2(d.physical, toVk(cast(Format) i), &properties);
        d.formatFeatures[i] = more.optimalTilingFeatures;
        foreach (type; 0 .. textureTypeCount)
            if (type != TextureType.cubeArray || offers!"imageCubeArray"(c))
                caps.formatTable[i][type] = usesOf(d, cast(Format) i, cast(TextureType) type);
    }
}

/// What the driver does with a texture of `format` and `type` (RHG9).
private FormatUse usesOf(ref DeviceState d, Format format, TextureType type) @nogc
{
    const info = getTextureFormatInfo(format);
    const features = d.formatFeatures[format];
    const deep = info.depth || info.stencil;
    FormatUse uses;

    void offer(FormatUse use, ulong needed, VkImageUsageFlags usage)
    {
        if ((features & needed) != needed)
            return;
        const cube = type == TextureType.cube || type == TextureType.cubeArray;
        const info = vkInfo(VkImageCreateInfo(flags: shapeFlags(type, usage),
            imageType: toVk(type), format: toVk(format), extent: VkExtent3D(4, type == TextureType.oneD ? 1 : 4, 1),
            mipLevels: 1, arrayLayers: cube ? 6 : 1, samples: VK_SAMPLE_COUNT_1_BIT, usage: usage));
        if (supported(d, info))
            uses |= use;
    }

    with (FormatUse)
    {
        offer(sampled, VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT, VK_IMAGE_USAGE_SAMPLED_BIT);
        offer(filtered, VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_LINEAR_BIT, VK_IMAGE_USAGE_SAMPLED_BIT);
        offer(colorTarget, VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT);
        offer(blended, VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BLEND_BIT, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT);
        offer(storage, storageFeatures, VK_IMAGE_USAGE_STORAGE_BIT);
        // The general layout lets one command read and write a storage image.
        offer(storageReadWrite, storageFeatures, VK_IMAGE_USAGE_STORAGE_BIT);
        if (info.depth)
            offer(depthTarget, VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT,
                VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT);
        if (info.stencil)
            offer(stencilTarget, VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT,
                VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT);
        enum uint both = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        // The API copies no combined format and blits no depth.
        if (!(info.depth && info.stencil))
            offer(copied, VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT | VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT, both);
        if (!deep)
            offer(blitted, VK_FORMAT_FEATURE_2_BLIT_SRC_BIT | VK_FORMAT_FEATURE_2_BLIT_DST_BIT, both);
    }
    return uses;
}

DeviceCaps deviceCaps(Device* device) @nogc
{
    auto d = st(device);
    auto caps = d.caps;
    caps.status = statusOf(*d);
    return caps;
}

// ---------------------------------------------------------------------------
// Closing

void destroyDevice(Device* device) @nogc
{
    auto d = st(device);
    if (d is null)
        return;
    if (NativePlatform.load!(Order.acquire)(d.alive) != 0)
        d.diagnostics.report("destroyDevice: objects made from the device are still alive");
    // A live device is destroyed idle; one whose wait fails or finds the loss
    // is judged by what its drain became.
    if (!isLost!"closing"(*d) && waitIdle(device) != GpuError.none)
        d.loss.set();
    // A device lost and undrained is quarantined: its native objects stay for
    // the rest of the process (RHQ8, RHQ15).
    if (!isLost!"closing"(*d) || d.phase == Phase.drained)
    {
        drainDeferred(*d); // what the tests captured
        close(*d);
    }
    else
    {
        while (d.firstDeferred !is null)
        {
            auto part = d.firstDeferred;
            d.firstDeferred = part.next;
            dropNative(part);
        }
        dropNative(&d.spare.part);
        // A messenger that outlives the device must not reach it.
        if (d.messenger !is null)
            d.destroyMessenger(d.instance, d.messenger, allocatorOf(*d));
        closeQueues(*d);
    }
    unmake(d);
}

private void closeQueues(ref DeviceState d) @nogc
{
    foreach (ref queue; d.queues)
    {
        unmakeArray(queue.buffers);
        unmakeArray(queue.waits);
    }
    unmakeArray(d.queues);
}

private void close(ref DeviceState d) @nogc
{
    closeQueues(d);
    if (d.spare !is null)
        releaseHeap(d, &d.spare.part);
    if (d.handle !is null && d.commands.destroyDevice !is null)
        native!"DestroyDevice"(d, d.handle, null);
    if (d.messenger !is null)
        d.destroyMessenger(d.instance, d.messenger, allocatorOf(d));
    if (d.instance !is null && d.instanceCommands.destroyInstance !is null)
        d.instanceCommands.destroyInstance(d.instance, allocatorOf(d));
}
