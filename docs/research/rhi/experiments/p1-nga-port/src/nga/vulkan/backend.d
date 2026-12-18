/**
The Vulkan backend: every P1 function of the public API.

Ported function by function from `src/NoGraphicsAPI.cpp` (`ffd9f2ab`); each
function names the C++ line range it comes from. Differences from the original
are confined to what P1 leaves out — presentation and mesh shading;
`VK_KHR_device_address_commands` is required — and to D spelling. Error
reporting, asserts and the order of Vulkan calls are the original's.

P3 adds the original's `BufferAddressMap` fallback back as a test-only
"validation twin": with `NGA_CLASSIC_COMMANDS=1` in the environment, a device
lowers every address command (index binds, indirect draws and dispatches,
copies) to the classic `VkBuffer` + offset command the original issues when
the extension is missing, so that synchronization validation can see them.
In a `-debug` build the validation messages are also counted
($(LREF validationMessageCount)).

P4a adds a second binding model for drivers without `VK_EXT_descriptor_heap`
(KosmicKrisp, MoltenVK): with `NGA_HEAP_EMULATION=1`, the texture and sampler
heaps are ranges of one descriptor-indexing set, the root pointer is a push
constant, and a missing `VK_KHR_device_address_commands` selects the classic
commands as the original's fallback does ($(MREF nga, vulkan, emulation)).
Such a device runs the shaders of `shaders/build-di.sh`, not the heap SPIR-V.
Without the variable nothing changes.

Everything is `nothrow @nogc @system`: the backend dereferences application
pointers and mapped GPU memory by design.
*/
module nga.vulkan.backend;

import core.stdc.stdio : fputc, fputs, snprintf, stderr;
import core.stdc.stdlib : free, getenv, malloc;
import core.stdc.string : memcpy, memmove, strcmp, strlen, strncmp;

import sparkles.vulkan.vulkan_c;

import nga.api;
import nga.vulkan.commands : loadVulkanLoader, vk;
import nga.vulkan.emulation;
import nga.vulkan.state;

@system nothrow @nogc:

// ---------------------------------------------------------------------------
// Device creation (L1418–L2114)

/// `debug_callback` (L188–L200), compiled only into `-debug` builds as the
/// C++ one is compiled only without `NDEBUG`.
debug private extern (C) VkBool32 debugCallback(VkDebugUtilsMessageSeverityFlagBitsEXT severity,
    VkDebugUtilsMessageTypeFlagsEXT, const(VkDebugUtilsMessengerCallbackDataEXT)* callbackData, void*)
{
    if (severity >= VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT && callbackData && callbackData.pMessage)
    {
        import core.atomic : atomicOp;
        const(char)* id = callbackData.pMessageIdName;
        // P3: count what the layer reports, by kind. Notices about the layer's
        // own settings are not findings.
        if (id && strncmp(id, "SYNC-", 5) == 0)
            atomicOp!"+="(syncMessages, 1);
        else if (!(id && (strncmp(id, "VALIDATION-SETTINGS", 19) == 0
                || strncmp(id, "WARNING-Setting-Limit-Adjusted", 30) == 0)))
            atomicOp!"+="(otherMessages, 1);
        if (validationQuiet) return VK_FALSE;
        if (id)
        {
            fputs("NoGraphicsAPI validation [", stderr);
            fputs(id, stderr);
            fputs("]: ", stderr);
        }
        else
            fputs("NoGraphicsAPI validation: ", stderr);
        fputs(callbackData.pMessage, stderr);
        fputc('\n', stderr);
    }
    return VK_FALSE;
}

private shared ulong syncMessages, otherMessages;
private __gshared bool validationQuiet;

/**
P3: the warnings and errors the validation layer has reported in this
process: `sync` counts synchronization-validation messages (`SYNC-*` ids),
`other` everything else except the layer's notices about its own settings.
Always zero in a non-`-debug` build, which has no debug messenger.
*/
struct ValidationCounts
{
    ulong sync;
    ulong other;
}

/// ditto
ValidationCounts validationMessageCount()
{
    import core.atomic : atomicLoad;
    return ValidationCounts(atomicLoad(syncMessages), atomicLoad(otherMessages));
}

/// P3: count validation messages without printing them (the hazard corpus
/// runs thousands of broken iterations).
void setValidationQuiet(bool quiet) { validationQuiet = quiet; }

/// P3: whether `device` is a validation twin (`NGA_CLASSIC_COMMANDS=1`).
bool usesClassicCommands(const(Device)* device) => st(device).bufferMap !is null;

/// P4a: whether `device` emulates the descriptor heaps (`NGA_HEAP_EMULATION=1`).
bool usesHeapEmulation(const(Device)* device) => st(device).emulation !is null;

/// P4a: the image views and distinct samplers the heap emulation holds.
struct HeapEmulationCounts
{
    ulong imageViews;
    ulong samplers;
    uint textureSlots;
    uint samplerSlots;
}

/// ditto
HeapEmulationCounts heapEmulationCounts(const(Device)* device)
{
    auto e = st(device).emulation;
    return e ? HeapEmulationCounts(e.liveViews, e.samplerCount, e.textureCapacity, e.samplerCapacity)
        : HeapEmulationCounts.init;
}

/// P3: whether `device` enabled `VK_KHR_unified_image_layouts`
/// (`NGA_NO_UNIFIED_IMAGE_LAYOUTS=1` keeps it off).
bool usesUnifiedImageLayouts(const(Device)* device) => st(device).unifiedImageLayouts;

private void makeHeapBindInfo(GpuRange heap, VkDeviceSize reservedAlignment, VkDeviceSize reservedSize,
    ref VkBindHeapInfoEXT output)
{
    const VkDeviceSize reservedOffset = alignUp!VkDeviceSize(heap.size, reservedAlignment);
    output = VkBindHeapInfoEXT.init;
    output.sType = VK_STRUCTURE_TYPE_BIND_HEAP_INFO_EXT;
    output.heapRange.address = cast(VkDeviceAddress) heap.gpu;
    output.heapRange.size = reservedOffset + reservedSize;
    output.reservedRangeOffset = reservedOffset;
    output.reservedRangeSize = reservedSize;
}

private GpuError enumerateDeviceExtensions(VkPhysicalDevice physicalDevice, VkExtensionProperties[] values, ref uint count)
{
    count = cast(uint) values.length;
    const VkResult result = vk.enumerateDeviceExtensionProperties(physicalDevice, null, &count, values.ptr);
    return result == VK_INCOMPLETE ? GpuError.unsupported : errorFromVk(result, "vkEnumerateDeviceExtensionProperties");
}

private GpuError enumerateInstanceExtensions(VkExtensionProperties[] values, ref uint count)
{
    count = cast(uint) values.length;
    const VkResult result = vk.enumerateInstanceExtensionProperties(null, &count, values.ptr);
    return result == VK_INCOMPLETE ? GpuError.unsupported : errorFromVk(result, "vkEnumerateInstanceExtensionProperties");
}

debug private GpuError enumerateInstanceLayers(VkLayerProperties[] values, ref uint count)
{
    count = cast(uint) values.length;
    const VkResult result = vk.enumerateInstanceLayerProperties(&count, values.ptr);
    return result == VK_INCOMPLETE ? GpuError.unsupported : errorFromVk(result, "vkEnumerateInstanceLayerProperties");
}

/// `QueriedFeatures` (L1455–L1482), headless: no swapchain-maintenance link.
private struct QueriedFeatures
{
    nothrow @nogc:
    VkPhysicalDeviceFeatures2 core = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 };
    VkPhysicalDeviceVulkan11Features vulkan11 = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES };
    VkPhysicalDeviceVulkan12Features vulkan12 = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES };
    VkPhysicalDeviceVulkan13Features vulkan13 = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES };
    VkPhysicalDeviceVulkan14Features vulkan14 = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_4_FEATURES };
    VkPhysicalDeviceDescriptorHeapFeaturesEXT descriptorHeap = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_HEAP_FEATURES_EXT };
    VkPhysicalDeviceDeviceAddressCommandsFeaturesKHR addressCommands = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEVICE_ADDRESS_COMMANDS_FEATURES_KHR };
    VkPhysicalDeviceShaderUntypedPointersFeaturesKHR untypedPointers = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_UNTYPED_POINTERS_FEATURES_KHR };
    VkPhysicalDeviceUnifiedImageLayoutsFeaturesKHR unifiedImageLayouts = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_UNIFIED_IMAGE_LAYOUTS_FEATURES_KHR };
    VkPhysicalDeviceMeshShaderFeaturesEXT meshShader = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MESH_SHADER_FEATURES_EXT };

    /// The C++ constructor. A D struct holding pointers into itself must not
    /// be moved after this runs, so callers construct it in place.
    void link(bool includeUnifiedImageLayouts, bool includeAddressCommands)
    {
        link(includeUnifiedImageLayouts, includeAddressCommands, true, true, true);
    }

    /// P4a: chains only the extension structures the device has, since a
    /// driver without `VK_EXT_descriptor_heap` (or mesh shading, or untyped
    /// pointers) does not know their `sType`s.
    void link(bool includeUnifiedImageLayouts, bool includeAddressCommands, bool includeDescriptorHeap,
        bool includeUntypedPointers, bool includeMeshShader)
    {
        void** next = &vulkan14.pNext;
        core.pNext = &vulkan11;
        vulkan11.pNext = &vulkan12;
        vulkan12.pNext = &vulkan13;
        vulkan13.pNext = &vulkan14;
        void append(T)(ref T s)
        {
            *next = &s;
            next = &s.pNext;
        }
        if (includeDescriptorHeap) append(descriptorHeap);
        if (includeAddressCommands) append(addressCommands);
        if (includeUntypedPointers) append(untypedPointers);
        if (includeUnifiedImageLayouts) append(unifiedImageLayouts);
        if (includeMeshShader) append(meshShader);
        *next = null;
    }
}

/// `Candidate` (L1484–L1505).
private struct Candidate
{
    VkPhysicalDevice physicalDevice = null;
    uint[queueTypeCount] queueFamilies;
    uint[queueTypeCount] queueCounts;
    bool[queueTypeCount] timestamps;
    Uint32x3 copyTextureGranularity = Uint32x3(1, 1, 1);
    VkPhysicalDeviceProperties properties;
    VkPhysicalDeviceMemoryProperties memoryProperties;
    bool unifiedImageLayouts;
    bool addressCommands;
    bool imageCubeArray;
    bool textureCompressionBc;
    bool textureCompressionAstc;
    bool textureCompressionEtc2;
    bool storageInputOutput16;
    // P4a: what the heap emulation enables when the device has it.
    bool meshShader;
    bool portabilitySubset;
    bool nonUniformIndexing;
    VkPhysicalDeviceDescriptorHeapPropertiesEXT heapProperties = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_HEAP_PROPERTIES_EXT };
    VkPhysicalDeviceVulkan12Properties vulkan12Properties = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES };
    const(char)*[5] missingExtensions;
    uint missingExtensionCount;
    /// RHG6: every other requirement the candidate fails, by name — a
    /// feature, the API version, a memory type, a queue.
    const(char)*[40] missingFeatures;
    uint missingFeatureCount;

    void missing(const(char)* name) nothrow @nogc
    {
        if (missingFeatureCount < missingFeatures.length)
            missingFeatures[missingFeatureCount++] = name;
    }
}

private __gshared const(char)*[8] hiddenCapabilities;
private __gshared size_t hiddenCapabilityCount;

/**
Debug hook (RHG6): device selection treats each extension or feature named
here (`"VK_EXT_mesh_shader"`, `"samplerAnisotropy"`) as absent, so a test can
make creation fail on a driver that has them. Empty restores the driver's
answers. Process-wide: a test that uses it runs alone.
*/
void hideCapabilities(const(char*)[] names)
{
    assert(names.length <= hiddenCapabilities.length);
    hiddenCapabilities[0 .. names.length] = names[];
    hiddenCapabilityCount = names.length;
}

private bool hidden(const(char)* name)
{
    foreach (h; hiddenCapabilities[0 .. hiddenCapabilityCount])
        if (strcmp(h, name) == 0)
            return true;
    return false;
}

/// A required feature: present when the driver reports it and no test hides it.
private struct Requirement
{
    bool present;
    const(char)* name;
}

/// Records each requirement the candidate fails in `output`; whether any did.
private bool recordMissing(const(Requirement)[] requirements, ref Candidate output)
{
    bool any = false;
    foreach (ref requirement; requirements)
    {
        if (requirement.present && !hidden(requirement.name))
            continue;
        output.missing(requirement.name);
        any = true;
    }
    return any;
}

/**
`append_capability_diagnostic` (L1507–L1518). RHG6: names every missing
extension, and every other missing requirement (features, API version,
memory, queues), which the original folds into one sentence.
*/
private void appendCapabilityDiagnostic(char[] message, const(char)* subject, const(char*)[] missingExtensions,
    const(char*)[] missingFeatures)
{
    void append(const(char)* format, const(char)* text)
    {
        const length = strlen(message.ptr);
        snprintf(message.ptr + length, message.length - length, format, text);
    }
    append("\n%s:", subject);
    if (missingExtensions.length)
    {
        append(" %s", "missing required Vulkan extensions:");
        foreach (extension; missingExtensions)
            append("\n  %s", extension);
    }
    if (missingFeatures.length)
    {
        append(" %s", "missing required capabilities:");
        foreach (feature; missingFeatures)
            append("\n  %s", feature);
    }
    if (!missingExtensions.length && !missingFeatures.length)
        append(" %s", "required Vulkan 1.4, memory, shader, or presentation capabilities are unavailable.");
}

/**
`inspect_candidate` (L1520–L1686), headless. P1 adds one requirement to the
original's list: `VK_KHR_device_address_commands` is mandatory here, because
the `BufferAddressMap` fallback is not ported. It is reported like any other
missing extension.
*/
private GpuError inspectCandidate(VkPhysicalDevice physicalDevice, ref const DeviceDesc desc, ref Candidate output,
    bool emulation = false)
{
    // 512 × 260 bytes on the stack, as in the original.
    VkExtensionProperties[maxDeviceExtensions] extensions = void;
    uint extensionCount = 0;
    const GpuError extensionError = enumerateDeviceExtensions(physicalDevice, extensions[], extensionCount);
    if (extensionError != GpuError.none)
        return extensionError;
    const available = extensions[0 .. extensionCount];
    const bool unifiedImageLayoutsExtension = hasName(available, VK_KHR_UNIFIED_IMAGE_LAYOUTS_EXTENSION_NAME);
    static immutable const(char)*[4] requiredExtensions = [
        VK_EXT_DESCRIPTOR_HEAP_EXTENSION_NAME,
        VK_KHR_SHADER_UNTYPED_POINTERS_EXTENSION_NAME,
        VK_EXT_MESH_SHADER_EXTENSION_NAME,
        VK_KHR_DEVICE_ADDRESS_COMMANDS_EXTENSION_NAME, // P1: required, see above.
    ];
    // P4a: the heap emulation requires none of them; it enables each one the
    // device has (address commands, unified layouts, mesh shading).
    if (!emulation)
        foreach (name; requiredExtensions)
            if (!hasName(available, name) || hidden(name))
                output.missingExtensions[output.missingExtensionCount++] = name;
    if (output.missingExtensionCount) return GpuError.unsupported;
    const bool descriptorHeapExtension = hasName(available, VK_EXT_DESCRIPTOR_HEAP_EXTENSION_NAME);
    const bool untypedPointersExtension = hasName(available, VK_KHR_SHADER_UNTYPED_POINTERS_EXTENSION_NAME);
    const bool meshShaderExtension = hasName(available, VK_EXT_MESH_SHADER_EXTENSION_NAME);

    Candidate result;
    result.physicalDevice = physicalDevice;
    result.portabilitySubset = hasName(available, "VK_KHR_portability_subset");
    result.heapProperties.pNext = &result.vulkan12Properties;
    VkPhysicalDeviceProperties2 properties2 = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
        pNext: descriptorHeapExtension ? cast(void*) &result.heapProperties : cast(void*) &result.vulkan12Properties,
    };
    vk.getPhysicalDeviceProperties2(physicalDevice, &properties2);
    result.properties = properties2.properties;
    result.heapProperties.pNext = null;
    result.vulkan12Properties.pNext = null;
    if (result.properties.apiVersion < vkApiVersion14)
    {
        output.missing("Vulkan 1.4");
        return GpuError.unsupported;
    }

    vk.getPhysicalDeviceMemoryProperties(physicalDevice, &result.memoryProperties);
    bool cpuVisibleMemory = false;
    foreach (uint index; 0 .. result.memoryProperties.memoryTypeCount)
    {
        if (isUsableMemoryType(result.memoryProperties, index) &&
            (result.memoryProperties.memoryTypes[index].propertyFlags & cpuVisibleMemoryProperties) == cpuVisibleMemoryProperties)
        {
            cpuVisibleMemory = true;
            break;
        }
    }
    if (!cpuVisibleMemory)
    {
        output.missing("a CPU-visible, coherent memory type");
        return GpuError.unsupported;
    }

    const bool addressCommandsExtension = hasName(available, VK_KHR_DEVICE_ADDRESS_COMMANDS_EXTENSION_NAME);
    QueriedFeatures features;
    features.link(unifiedImageLayoutsExtension, addressCommandsExtension, descriptorHeapExtension,
        untypedPointersExtension, meshShaderExtension);
    vk.getPhysicalDeviceFeatures2(physicalDevice, &features.core);
    const f = &features.core.features;
    if (emulation)
        return inspectEmulationCandidate(features, result, output, physicalDevice, desc,
            unifiedImageLayoutsExtension, addressCommandsExtension, meshShaderExtension);
    const Requirement[27] requirements = [
        Requirement(f.shaderInt16 == VK_TRUE, "shaderInt16"),
        Requirement(f.samplerAnisotropy == VK_TRUE, "samplerAnisotropy"),
        Requirement(f.depthBiasClamp == VK_TRUE, "depthBiasClamp"),
        Requirement(f.independentBlend == VK_TRUE, "independentBlend"),
        Requirement(f.fragmentStoresAndAtomics == VK_TRUE, "fragmentStoresAndAtomics"),
        Requirement(f.vertexPipelineStoresAndAtomics == VK_TRUE, "vertexPipelineStoresAndAtomics"),
        Requirement(f.shaderStorageImageReadWithoutFormat == VK_TRUE, "shaderStorageImageReadWithoutFormat"),
        Requirement(f.shaderStorageImageWriteWithoutFormat == VK_TRUE, "shaderStorageImageWriteWithoutFormat"),
        Requirement(f.multiDrawIndirect == VK_TRUE, "multiDrawIndirect"),
        Requirement(f.drawIndirectFirstInstance == VK_TRUE, "drawIndirectFirstInstance"),
        Requirement(features.vulkan11.storageBuffer16BitAccess == VK_TRUE, "storageBuffer16BitAccess"),
        Requirement(features.vulkan11.storagePushConstant16 == VK_TRUE, "storagePushConstant16"),
        Requirement(features.vulkan11.shaderDrawParameters == VK_TRUE, "shaderDrawParameters"),
        Requirement(features.vulkan12.shaderFloat16 == VK_TRUE, "shaderFloat16"),
        Requirement(features.vulkan12.scalarBlockLayout == VK_TRUE, "scalarBlockLayout"),
        Requirement(features.vulkan12.bufferDeviceAddress == VK_TRUE, "bufferDeviceAddress"),
        Requirement(features.vulkan12.timelineSemaphore == VK_TRUE, "timelineSemaphore"),
        Requirement(features.vulkan13.synchronization2 == VK_TRUE, "synchronization2"),
        Requirement(features.vulkan13.dynamicRendering == VK_TRUE, "dynamicRendering"),
        Requirement(features.vulkan13.maintenance4 == VK_TRUE, "maintenance4"),
        Requirement(features.vulkan14.maintenance5 == VK_TRUE, "maintenance5"),
        Requirement(features.descriptorHeap.descriptorHeap == VK_TRUE, "descriptorHeap"),
        Requirement(features.untypedPointers.shaderUntypedPointers == VK_TRUE, "shaderUntypedPointers"),
        Requirement(features.meshShader.meshShader == VK_TRUE, "meshShader"),
        Requirement(features.meshShader.taskShader == VK_TRUE, "taskShader"), // enabled with it
        Requirement(f.textureCompressionBC == VK_TRUE || f.textureCompressionASTC_LDR == VK_TRUE,
            "textureCompressionBC or textureCompressionASTC_LDR"),
        // P1: the address-command feature is required as well.
        Requirement(features.addressCommands.deviceAddressCommands == VK_TRUE, "deviceAddressCommands"),
    ];
    if (recordMissing(requirements[], output))
        return GpuError.unsupported;
    result.unifiedImageLayouts = unifiedImageLayoutsExtension && features.unifiedImageLayouts.unifiedImageLayouts == VK_TRUE;
    result.addressCommands = true;
    result.imageCubeArray = f.imageCubeArray == VK_TRUE;
    result.textureCompressionBc = f.textureCompressionBC == VK_TRUE;
    result.textureCompressionAstc = f.textureCompressionASTC_LDR == VK_TRUE;
    result.textureCompressionEtc2 = f.textureCompressionETC2 == VK_TRUE;
    result.storageInputOutput16 = features.vulkan11.storageInputOutput16 == VK_TRUE;
    result.meshShader = true;
    return selectQueues(physicalDevice, desc, features, result, output);
}

/// The queue-family half of `inspect_candidate` (L1636–L1684), shared with
/// the heap emulation's inspection.
private GpuError selectQueues(VkPhysicalDevice physicalDevice, ref const DeviceDesc desc,
    ref const QueriedFeatures features, ref Candidate result, ref Candidate output)
{
    uint availableQueueCount = 0;
    vk.getPhysicalDeviceQueueFamilyProperties(physicalDevice, &availableQueueCount, null);
    if (availableQueueCount > maxQueueFamilies)
    {
        output.missing("at most 64 queue families");
        return GpuError.unsupported;
    }
    VkQueueFamilyProperties[maxQueueFamilies] queues;
    uint queueCount = availableQueueCount;
    vk.getPhysicalDeviceQueueFamilyProperties(physicalDevice, &queueCount, queues.ptr);
    foreach (uint index; 0 .. queueCount)
    {
        if (queues[index].queueCount == 0)
            continue;
        const VkQueueFlags flags = queues[index].queueFlags;
        uint type = 0;
        if (flags & VK_QUEUE_GRAPHICS_BIT)
        {
            if (!(flags & VK_QUEUE_COMPUTE_BIT)) continue;
        }
        else if (flags & VK_QUEUE_COMPUTE_BIT)
            type = 1;
        else if ((flags & VK_QUEUE_TRANSFER_BIT) &&
            !(flags & ~(VK_QUEUE_TRANSFER_BIT | VK_QUEUE_SPARSE_BINDING_BIT | VK_QUEUE_PROTECTED_BIT)))
            type = 2;
        else
            continue;
        if (result.queueCounts[type] != 0) continue;
        // Headless: presentation support is vacuously true (L1657–L1665).
        result.queueFamilies[type] = index;
        result.queueCounts[type] = queues[index].queueCount;
        result.timestamps[type] = desc.timestampQueryCount != 0 && queues[index].timestampValidBits == 64
            && features.vulkan12.hostQueryReset;
        if (type == 2)
        {
            result.copyTextureGranularity = Uint32x3(
                queues[index].minImageTransferGranularity.width,
                queues[index].minImageTransferGranularity.height,
                queues[index].minImageTransferGranularity.depth);
        }
    }
    if (result.queueCounts[0] == 0)
        output.missing("a graphics and compute queue");
    if (desc.desiredComputeQueueCount && result.queueCounts[1] == 0)
        output.missing("a compute-only queue (desiredComputeQueueCount)");
    if (desc.desiredCopyQueueCount && result.queueCounts[2] == 0)
        output.missing("a copy-only queue (desiredCopyQueueCount)");
    if (result.queueCounts[0] == 0 || (desc.desiredComputeQueueCount && result.queueCounts[1] == 0) ||
        (desc.desiredCopyQueueCount && result.queueCounts[2] == 0))
        return GpuError.unsupported;

    output = result;
    return GpuError.none;
}

/**
P4a: `inspect_candidate`'s feature check for the heap emulation. The heap,
untyped-pointer and mesh features are not needed; descriptor indexing with
update-after-bind and 64-bit integers (the root pointer is a `uint64_t` push
constant) are. Each missing feature is named in the device-selection
diagnostic (RHG6).
*/
private GpuError inspectEmulationCandidate(ref const QueriedFeatures features, ref Candidate result,
    ref Candidate output, VkPhysicalDevice physicalDevice, ref const DeviceDesc desc,
    bool unifiedImageLayoutsExtension, bool addressCommandsExtension, bool meshShaderExtension)
{
    const f = &features.core.features;
    const v11 = &features.vulkan11;
    const v12 = &features.vulkan12;
    const v13 = &features.vulkan13;
    const Requirement[30] requirements = [
        Requirement(f.shaderInt16 == VK_TRUE, "shaderInt16"),
        Requirement(f.shaderInt64 == VK_TRUE, "shaderInt64"),
        Requirement(f.samplerAnisotropy == VK_TRUE, "samplerAnisotropy"),
        Requirement(f.depthBiasClamp == VK_TRUE, "depthBiasClamp"),
        Requirement(f.independentBlend == VK_TRUE, "independentBlend"),
        Requirement(f.fragmentStoresAndAtomics == VK_TRUE, "fragmentStoresAndAtomics"),
        Requirement(f.vertexPipelineStoresAndAtomics == VK_TRUE, "vertexPipelineStoresAndAtomics"),
        Requirement(f.shaderStorageImageReadWithoutFormat == VK_TRUE, "shaderStorageImageReadWithoutFormat"),
        Requirement(f.shaderStorageImageWriteWithoutFormat == VK_TRUE, "shaderStorageImageWriteWithoutFormat"),
        Requirement(f.multiDrawIndirect == VK_TRUE, "multiDrawIndirect"),
        Requirement(f.drawIndirectFirstInstance == VK_TRUE, "drawIndirectFirstInstance"),
        Requirement(f.textureCompressionBC == VK_TRUE || f.textureCompressionASTC_LDR == VK_TRUE,
            "textureCompressionBC or textureCompressionASTC_LDR"),
        Requirement(v11.storageBuffer16BitAccess == VK_TRUE, "storageBuffer16BitAccess"),
        Requirement(v11.storagePushConstant16 == VK_TRUE, "storagePushConstant16"),
        Requirement(v11.shaderDrawParameters == VK_TRUE, "shaderDrawParameters"),
        Requirement(v12.shaderFloat16 == VK_TRUE, "shaderFloat16"),
        Requirement(v12.scalarBlockLayout == VK_TRUE, "scalarBlockLayout"),
        Requirement(v12.bufferDeviceAddress == VK_TRUE, "bufferDeviceAddress"),
        Requirement(v12.timelineSemaphore == VK_TRUE, "timelineSemaphore"),
        Requirement(v12.runtimeDescriptorArray == VK_TRUE, "runtimeDescriptorArray"),
        Requirement(v12.descriptorBindingPartiallyBound == VK_TRUE, "descriptorBindingPartiallyBound"),
        Requirement(v12.descriptorBindingSampledImageUpdateAfterBind == VK_TRUE,
            "descriptorBindingSampledImageUpdateAfterBind"),
        Requirement(v12.descriptorBindingStorageImageUpdateAfterBind == VK_TRUE,
            "descriptorBindingStorageImageUpdateAfterBind"),
        Requirement(v12.descriptorBindingUpdateUnusedWhilePending == VK_TRUE,
            "descriptorBindingUpdateUnusedWhilePending"),
        // The emulation's shader header marks every index NonUniform (lanes
        // may index different slots, as on the heap path).
        Requirement(v12.shaderSampledImageArrayNonUniformIndexing == VK_TRUE,
            "shaderSampledImageArrayNonUniformIndexing"),
        Requirement(v12.shaderStorageImageArrayNonUniformIndexing == VK_TRUE,
            "shaderStorageImageArrayNonUniformIndexing"),
        Requirement(v13.synchronization2 == VK_TRUE, "synchronization2"),
        Requirement(v13.dynamicRendering == VK_TRUE, "dynamicRendering"),
        Requirement(v13.maintenance4 == VK_TRUE, "maintenance4"),
        Requirement(features.vulkan14.maintenance5 == VK_TRUE, "maintenance5"),
    ];
    if (recordMissing(requirements[], output))
        return GpuError.unsupported;
    result.unifiedImageLayouts = unifiedImageLayoutsExtension && features.unifiedImageLayouts.unifiedImageLayouts == VK_TRUE;
    result.addressCommands = addressCommandsExtension && features.addressCommands.deviceAddressCommands == VK_TRUE;
    result.meshShader = meshShaderExtension && features.meshShader.meshShader == VK_TRUE
        && features.meshShader.taskShader == VK_TRUE;
    result.nonUniformIndexing = v12.shaderSampledImageArrayNonUniformIndexing == VK_TRUE
        && v12.shaderStorageImageArrayNonUniformIndexing == VK_TRUE;
    result.imageCubeArray = f.imageCubeArray == VK_TRUE;
    result.textureCompressionBc = f.textureCompressionBC == VK_TRUE;
    result.textureCompressionAstc = f.textureCompressionASTC_LDR == VK_TRUE;
    result.textureCompressionEtc2 = f.textureCompressionETC2 == VK_TRUE;
    result.storageInputOutput16 = v11.storageInputOutput16 == VK_TRUE;
    return selectQueues(physicalDevice, desc, features, result, output);
}

private GpuError enumeratePhysicalDevices(VkInstance instance, VkPhysicalDevice[] values, ref uint count)
{
    count = cast(uint) values.length;
    const VkResult result = vk.enumeratePhysicalDevices(instance, &count, values.ptr);
    return result == VK_INCOMPLETE ? GpuError.unsupported : errorFromVk(result, "vkEnumeratePhysicalDevices");
}

private DeviceInit failDeviceCreation(DeviceState* device, GpuError error, const(char)* message = null)
{
    if (errorCallback && (message || error == GpuError.unsupported))
        errorCallback(message ? message : "Required Vulkan device, memory, or display capabilities are unavailable.", false);
    destroyDeviceState(device);
    return DeviceInit(null, error);
}

/// `Device::~Device` (L1059–L1086), headless.
private void destroyDeviceState(DeviceState* state)
{
    if (state is null) return;
    // P6: a lost device may still run work (an injected loss always does),
    // and memory the work reads must not be freed under it: drain first.
    // On a real loss this returns `VK_ERROR_DEVICE_LOST` at once.
    if (state.device) vk.deviceWaitIdle(state.device);
    foreach (index; 0 .. state.queueCount)
    {
        free(state.queues[index].commandSubmitInfos);
        free(state.queues[index].waitSubmitInfos);
    }
    free(state.queues);
    if (state.emulation) destroyHeapEmulation(*state);
    if (state.device) vk.destroyDevice(state.device, null);
    if (state.instance && state.debugMessenger && state.destroyDebugMessenger)
        state.destroyDebugMessenger(state.instance, state.debugMessenger, null);
    if (state.instance) vk.destroyInstance(state.instance, null);
    if (state.bufferMap) unmake(state.bufferMap);
    unmake(state);
}

private VkMemoryRequirements bufferMemoryRequirements(ref DeviceState device, VkBufferUsageFlags usage)
{
    VkBufferCreateInfo bufferInfo = {
        sType: VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        size: 1,
        usage: usage,
        sharingMode: device.sharingMode(),
        queueFamilyIndexCount: device.queueFamilyCount,
        pQueueFamilyIndices: device.queueFamilies.ptr,
    };
    VkDeviceBufferMemoryRequirements requirementsInfo = {
        sType: VK_STRUCTURE_TYPE_DEVICE_BUFFER_MEMORY_REQUIREMENTS,
        pCreateInfo: &bufferInfo,
    };
    VkMemoryRequirements2 requirements = { sType: VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2 };
    vk.getDeviceBufferMemoryRequirements(device.device, &requirementsInfo, &requirements);
    return requirements.memoryRequirements;
}

/// `supports_gpu_heap_memory` (L880–L892).
private bool supportsGpuHeapMemory(ref DeviceState device)
{
    const ordinary = bufferMemoryRequirements(device, universalBufferUsage);
    uint memoryType = 0;
    if (!device.findMemoryType(ordinary.memoryTypeBits, cpuVisibleMemoryProperties, 0, ordinary.size, memoryType) ||
        !device.findMemoryType(ordinary.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0, ordinary.size, memoryType,
            VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT))
        return false;
    if (device.emulation || !device.descriptorHeap)
        return true; // P4a: no descriptor heap buffers.
    const descriptor = bufferMemoryRequirements(device, universalBufferUsage | VK_BUFFER_USAGE_DESCRIPTOR_HEAP_BIT_EXT);
    return device.findMemoryType(descriptor.memoryTypeBits, cpuVisibleMemoryProperties, 0, descriptor.size, memoryType);
}

private bool fitsImageFormatProperties(ref const VkImageCreateInfo imageInfo, ref const VkImageFormatProperties properties)
    @safe pure
{
    return imageInfo.extent.width <= properties.maxExtent.width &&
        imageInfo.extent.height <= properties.maxExtent.height &&
        imageInfo.extent.depth <= properties.maxExtent.depth &&
        imageInfo.mipLevels <= properties.maxMipLevels &&
        imageInfo.arrayLayers <= properties.maxArrayLayers;
}

/// `supports_image_create_info` (L903–L923).
private bool supportsImageCreateInfo(ref DeviceState device, ref const VkImageCreateInfo imageInfo,
    VkImageFormatProperties* output = null)
{
    VkPhysicalDeviceImageFormatInfo2 formatInfo = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
        format: imageInfo.format,
        type: imageInfo.imageType,
        tiling: imageInfo.tiling,
        usage: imageInfo.usage,
        flags: imageInfo.flags,
    };
    VkImageFormatProperties2 properties = { sType: VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2 };
    const VkResult result = vk.getPhysicalDeviceImageFormatProperties2(device.physicalDevice, &formatInfo, &properties);
    if (result == VK_ERROR_FORMAT_NOT_SUPPORTED)
        return false;
    if (errorFromVk(result, "vkGetPhysicalDeviceImageFormatProperties2") != GpuError.none) return false;
    if (output)
        *output = properties.imageFormatProperties;
    return fitsImageFormatProperties(imageInfo, properties.imageFormatProperties);
}

private VkMemoryRequirements imageMemoryRequirements(ref DeviceState device, ref const VkImageCreateInfo imageInfo)
{
    VkDeviceImageMemoryRequirements requirementsInfo = {
        sType: VK_STRUCTURE_TYPE_DEVICE_IMAGE_MEMORY_REQUIREMENTS,
        pCreateInfo: cast(VkImageCreateInfo*) &imageInfo,
    };
    VkMemoryRequirements2 requirements = { sType: VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2 };
    vk.getDeviceImageMemoryRequirements(device.device, &requirementsInfo, &requirements);
    return requirements.memoryRequirements;
}

private void includeTextureHeapAlignment(ref DeviceState device, ref const VkMemoryRequirements requirements)
{
    if (requirements.alignment > device.textureHeapAlignment)
        device.textureHeapAlignment = requirements.alignment;
}

/// `select_texture_memory_type` (L944–L1053).
private bool selectTextureMemoryType(ref DeviceState device)
{
    import core.bitop : bsr;

    const VkFormatFeatureFlags2 colorFeatures = device.formatFeatures[Format.rgba8Unorm];
    if ((colorFeatures & VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT) == 0)
        return false;
    // Probes cover DCC-capable color, broad 3D, and sampled depth layouts.
    const uint probe2dSize = device.physicalProperties.limits.maxImageDimension2D < 2048
        ? device.physicalProperties.limits.maxImageDimension2D : 2048;
    VkImageUsageFlags colorUsage = VK_IMAGE_USAGE_SAMPLED_BIT;
    if ((colorFeatures & VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT) != 0)
        colorUsage |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    VkImageCreateInfo imageInfo = {
        sType: VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        imageType: VK_IMAGE_TYPE_2D,
        format: VK_FORMAT_R8G8B8A8_UNORM,
        extent: VkExtent3D(probe2dSize, probe2dSize, 1),
        mipLevels: 1,
        arrayLayers: 1,
        samples: VK_SAMPLE_COUNT_1_BIT,
        tiling: VK_IMAGE_TILING_OPTIMAL,
        usage: colorUsage,
        sharingMode: device.sharingMode(),
        queueFamilyIndexCount: device.queueFamilyCount,
        pQueueFamilyIndices: device.queueFamilies.ptr,
        initialLayout: VK_IMAGE_LAYOUT_UNDEFINED,
    };
    if (!supportsImageCreateInfo(device, imageInfo))
    {
        imageInfo.usage = VK_IMAGE_USAGE_SAMPLED_BIT;
        if (!supportsImageCreateInfo(device, imageInfo))
            return false;
    }
    const colorRequirements = imageMemoryRequirements(device, imageInfo);
    uint memoryTypeBits = colorRequirements.memoryTypeBits;
    includeTextureHeapAlignment(device, colorRequirements);

    enum broadTextureUsage = TextureUsage.sampled | TextureUsage.storage | TextureUsage.transferDestination;
    const VkFormatFeatureFlags2 broadFeatures = device.formatFeatures[Format.rgba32Float];
    const VkFormatFeatureFlags2 broadRequiredFeatures = requiredFormatFeatures(broadTextureUsage);
    if ((broadFeatures & broadRequiredFeatures) == broadRequiredFeatures)
    {
        const uint probe3dSize = device.physicalProperties.limits.maxImageDimension3D < 2048
            ? device.physicalProperties.limits.maxImageDimension3D : 2048;
        imageInfo.imageType = VK_IMAGE_TYPE_3D;
        imageInfo.format = VK_FORMAT_R32G32B32A32_SFLOAT;
        imageInfo.extent = VkExtent3D(probe3dSize, probe3dSize, probe3dSize < 4 ? probe3dSize : 4);
        imageInfo.mipLevels = bsr(probe3dSize) + 1; // 32 - count_leading_zeros
        imageInfo.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        if (supportsImageCreateInfo(device, imageInfo))
        {
            const requirements = imageMemoryRequirements(device, imageInfo);
            includeTextureHeapAlignment(device, requirements);
        }
    }

    static immutable Format[5] depthStencilFormats = [
        Format.d16Unorm, Format.d24UnormS8Uint, Format.d32Float, Format.s8Uint, Format.d32FloatS8Uint,
    ];
    const VkFormatFeatureFlags2 storageFeatures = requiredFormatFeatures(TextureUsage.storage);
    foreach (format; depthStencilFormats)
    {
        const VkFormatFeatureFlags2 features = device.formatFeatures[format];
        const bool combined = hasDepthAspect(format) && hasStencilAspect(format);
        VkImageUsageFlags compatibilityUsage = 0;
        if ((features & VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT) != 0) compatibilityUsage = VK_IMAGE_USAGE_SAMPLED_BIT;
        else if ((features & VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT) != 0) compatibilityUsage = VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
        else if ((features & storageFeatures) == storageFeatures) compatibilityUsage = VK_IMAGE_USAGE_STORAGE_BIT;
        else if (!combined && (features & VK_FORMAT_FEATURE_2_TRANSFER_SRC_BIT) != 0) compatibilityUsage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        else if (!combined && (features & VK_FORMAT_FEATURE_2_TRANSFER_DST_BIT) != 0) compatibilityUsage = VK_IMAGE_USAGE_TRANSFER_DST_BIT;
        if (compatibilityUsage != 0)
        {
            imageInfo.imageType = VK_IMAGE_TYPE_2D;
            imageInfo.format = toVk(format);
            imageInfo.extent = VkExtent3D(1, 1, 1);
            imageInfo.mipLevels = 1;
            imageInfo.usage = compatibilityUsage;
            VkImageFormatProperties compatibilityProperties;
            if (supportsImageCreateInfo(device, imageInfo, &compatibilityProperties))
            {
                imageInfo.extent = VkExtent3D(512, 512, 1);
                if ((features & VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT) != 0
                    && (features & VK_FORMAT_FEATURE_2_DEPTH_STENCIL_ATTACHMENT_BIT) != 0)
                    imageInfo.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;

                bool supported = imageInfo.usage == compatibilityUsage
                    ? fitsImageFormatProperties(imageInfo, compatibilityProperties)
                    : supportsImageCreateInfo(device, imageInfo);
                if (!supported && imageInfo.usage != compatibilityUsage)
                {
                    imageInfo.usage = compatibilityUsage;
                    supported = fitsImageFormatProperties(imageInfo, compatibilityProperties);
                }
                if (!supported)
                {
                    imageInfo.extent = VkExtent3D(1, 1, 1);
                    imageInfo.usage = compatibilityUsage;
                }
                const requirements = imageMemoryRequirements(device, imageInfo);
                memoryTypeBits &= requirements.memoryTypeBits;
                includeTextureHeapAlignment(device, requirements);
            }
        }
    }
    return device.findMemoryType(memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0, 1, device.textureMemoryType,
        VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
}

/// `set_error_callback`.
void setErrorCallback(ErrorCallback callback)
{
    errorCallback = callback;
}

/**
`create_device` (L1714–L2114), headless. Returns `GpuError.unsupported` for a
non-null window, as the original does on every non-Windows platform.
*/
DeviceInit createDevice(in DeviceDesc desc = DeviceDesc.init)
{
    assert(desc.desiredQueueCount != 0, "create_device requires at least one queue");
    const bool presentation = desc.window !is null;
    assert(desc.desiredSwapchainImageCount != 0 && desc.desiredSwapchainImageCount <= maxSwapchainImages,
        "swapchain image count must fit the wrapper's presentation context array");
    // P6: a window is still refused; `desc.presentation` asks for a device
    // that can present to windows attached later.
    if (presentation)
        return DeviceInit(null, GpuError.unsupported);
    // The C++ binary links the loader; a D one opens it here. A missing
    // loader is the same "no Vulkan" outcome as a missing driver.
    if (!loadVulkanLoader())
    {
        if (errorCallback) errorCallback("The Vulkan loader (libvulkan.so.1) could not be loaded.", false);
        return DeviceInit(null, GpuError.unsupported);
    }

    uint loaderVersion = vkApiVersion10;
    GpuError error = errorFromVk(vk.enumerateInstanceVersion(&loaderVersion), "vkEnumerateInstanceVersion");
    if (error != GpuError.none)
        return DeviceInit(null, error);
    if (loaderVersion < vkApiVersion14)
    {
        if (errorCallback) errorCallback("Vulkan 1.4 or newer is required. Update the graphics driver.", false);
        return DeviceInit(null, GpuError.unsupported);
    }

    DeviceState* state = make(DeviceState.init);
    state.timestampQueryCount = desc.timestampQueryCount;
    // P4a: emulate the descriptor heaps with descriptor indexing.
    bool emulation = false;
    if (const(char)* emulate = getenv("NGA_HEAP_EMULATION"))
        emulation = emulate[0] == '1';
    VkExtensionProperties[maxInstanceExtensions] instanceExtensions = void;
    uint instanceExtensionCount = 0;
    error = enumerateInstanceExtensions(instanceExtensions[], instanceExtensionCount);
    if (error != GpuError.none)
        return failDeviceCreation(state, error);
    debug
    {
        VkLayerProperties[maxInstanceLayers] layers = void;
        uint layerCount = 0;
        error = enumerateInstanceLayers(layers[], layerCount);
        if (error != GpuError.none)
            return failDeviceCreation(state, error);
        const bool debugUtilsAvailable = hasName(instanceExtensions[0 .. instanceExtensionCount], VK_EXT_DEBUG_UTILS_EXTENSION_NAME);
        const bool validationAvailable = hasName(layers[0 .. layerCount], "VK_LAYER_KHRONOS_validation");
    }

    const(char)*[16] enabledInstanceExtensions;
    uint enabledInstanceExtensionCount = 0;
    if (desc.presentation)
    {
        // P6: the surface extensions of every window system the loader has
        // (a window chooses later), and the two that let a surface be asked
        // per present mode (`sparkles:vulkan-wsi` uses both where present).
        const available = instanceExtensions[0 .. instanceExtensionCount];
        if (!hasName(available, "VK_KHR_surface"))
        {
            if (errorCallback) errorCallback("Presentation needs VK_KHR_surface.", false);
            return failDeviceCreation(state, GpuError.unsupported);
        }
        static immutable const(char)*[5] surfaceExtensions = [
            "VK_KHR_surface", "VK_KHR_wayland_surface", "VK_KHR_xcb_surface", "VK_KHR_xlib_surface",
            "VK_KHR_get_surface_capabilities2",
        ];
        foreach (name; surfaceExtensions)
            if (hasName(available, name))
                enabledInstanceExtensions[enabledInstanceExtensionCount++] = name;
        state.surfaceCapabilities2 = hasName(available, "VK_KHR_get_surface_capabilities2");
        if (hasName(available, "VK_KHR_surface_maintenance1"))
            enabledInstanceExtensions[enabledInstanceExtensionCount++] = "VK_KHR_surface_maintenance1";
        else if (hasName(available, "VK_EXT_surface_maintenance1"))
            enabledInstanceExtensions[enabledInstanceExtensionCount++] = "VK_EXT_surface_maintenance1";
        state.surfaceMaintenance1 = state.surfaceCapabilities2 && (hasName(available, "VK_KHR_surface_maintenance1")
            || hasName(available, "VK_EXT_surface_maintenance1"));
    }
    const(char)*[1] enabledLayers;
    uint enabledLayerCount = 0;
    debug
    {
        if (debugUtilsAvailable) enabledInstanceExtensions[enabledInstanceExtensionCount++] = VK_EXT_DEBUG_UTILS_EXTENSION_NAME;
        if (validationAvailable) enabledLayers[enabledLayerCount++] = "VK_LAYER_KHRONOS_validation";
    }

    VkApplicationInfo appInfo = {
        sType: VK_STRUCTURE_TYPE_APPLICATION_INFO,
        pApplicationName: "NoGraphicsAPI application",
        applicationVersion: (0u << 22) | (1u << 12), // VK_MAKE_API_VERSION(0, 0, 1, 0)
        pEngineName: "NoGraphicsAPI",
        engineVersion: (0u << 22) | (1u << 12),
        apiVersion: vkApiVersion14,
    };
    // P4a: MoltenVK is a portability driver, which the loader enumerates only
    // when asked to.
    VkInstanceCreateFlags instanceFlags = 0;
    if (emulation && hasName(instanceExtensions[0 .. instanceExtensionCount], "VK_KHR_portability_enumeration"))
    {
        enabledInstanceExtensions[enabledInstanceExtensionCount++] = "VK_KHR_portability_enumeration";
        instanceFlags |= 0x00000001; // VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR
    }
    VkInstanceCreateInfo instanceInfo = {
        sType: VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        flags: instanceFlags,
        pApplicationInfo: &appInfo,
        enabledLayerCount: enabledLayerCount,
        ppEnabledLayerNames: enabledLayerCount ? enabledLayers.ptr : null,
        enabledExtensionCount: enabledInstanceExtensionCount,
        ppEnabledExtensionNames: enabledInstanceExtensionCount ? enabledInstanceExtensions.ptr : null,
    };
    error = errorFromVk(vk.createInstance(&instanceInfo, null, &state.instance), "vkCreateInstance");
    if (error != GpuError.none)
        return failDeviceCreation(state, error);

    debug if (debugUtilsAvailable)
    {
        const createDebug = cast(PFN_vkCreateDebugUtilsMessengerEXT)
            vk.getInstanceProcAddr(state.instance, "vkCreateDebugUtilsMessengerEXT");
        state.destroyDebugMessenger = cast(PFN_vkDestroyDebugUtilsMessengerEXT)
            vk.getInstanceProcAddr(state.instance, "vkDestroyDebugUtilsMessengerEXT");
        if (!createDebug || !state.destroyDebugMessenger)
            return failDeviceCreation(state, GpuError.driverError);
        VkDebugUtilsMessengerCreateInfoEXT debugInfo = {
            sType: VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
            messageSeverity: VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
            messageType: VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT | VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT
                | VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT,
            pfnUserCallback: &debugCallback,
        };
        error = errorFromVk(createDebug(state.instance, &debugInfo, null, &state.debugMessenger), "vkCreateDebugUtilsMessengerEXT");
        if (error != GpuError.none)
            return failDeviceCreation(state, error);
    }

    VkPhysicalDevice[maxPhysicalDevices] physicalDevices;
    uint physicalDeviceCount = 0;
    error = enumeratePhysicalDevices(state.instance, physicalDevices[], physicalDeviceCount);
    if (error != GpuError.none)
        return failDeviceCreation(state, error);

    Candidate selected;
    bool hasSelected = false;
    char[2048] candidateDiagnostics = 0;
    candidateDiagnostics[0 .. 24] = "No compatible GPU found.";
    foreach (physicalDevice; physicalDevices[0 .. physicalDeviceCount])
    {
        Candidate candidate;
        error = inspectCandidate(physicalDevice, desc, candidate, emulation);
        if (error == GpuError.unsupported)
        {
            if (errorCallback)
            {
                VkPhysicalDeviceProperties properties;
                vk.getPhysicalDeviceProperties(physicalDevice, &properties);
                appendCapabilityDiagnostic(candidateDiagnostics[], properties.deviceName.ptr,
                    candidate.missingExtensions[0 .. candidate.missingExtensionCount],
                    candidate.missingFeatures[0 .. candidate.missingFeatureCount]);
            }
            continue;
        }
        if (error != GpuError.none)
            return failDeviceCreation(state, error);
        if (!hasSelected || candidate.properties.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU)
        {
            selected = candidate;
            hasSelected = true;
        }
        if (candidate.properties.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU)
            break;
    }
    if (!hasSelected)
        return failDeviceCreation(state, GpuError.unsupported, candidateDiagnostics.ptr);

    state.physicalDevice = selected.physicalDevice;
    state.physicalProperties = selected.properties;
    state.heapProperties = selected.heapProperties;
    state.maxTimelineValueDifference = selected.vulkan12Properties.maxTimelineSemaphoreValueDifference;
    state.heapProperties.pNext = null;
    state.memoryProperties = selected.memoryProperties;
    foreach (uint value; 0 .. formatCount)
        state.formatFeatures[value] = optimalFormatFeatures(state.physicalDevice, cast(Format) value);

    // P3: measure what `VK_KHR_unified_image_layouts` buys by not enabling it.
    if (const(char)* noUnified = getenv("NGA_NO_UNIFIED_IMAGE_LAYOUTS"))
        if (noUnified[0] == '1')
            selected.unifiedImageLayouts = false;
    QueriedFeatures enabledFeatures;
    enabledFeatures.link(selected.unifiedImageLayouts, selected.addressCommands, !emulation, !emulation,
        selected.meshShader);
    state.textureCompressionEtc2 = selected.textureCompressionEtc2;
    with (enabledFeatures.core.features)
    {
        imageCubeArray = selected.imageCubeArray;
        samplerAnisotropy = VK_TRUE;
        shaderInt16 = VK_TRUE;
        depthBiasClamp = VK_TRUE;
        independentBlend = VK_TRUE;
        textureCompressionBC = selected.textureCompressionBc;
        textureCompressionASTC_LDR = selected.textureCompressionAstc;
        textureCompressionETC2 = selected.textureCompressionEtc2;
        fragmentStoresAndAtomics = VK_TRUE;
        vertexPipelineStoresAndAtomics = VK_TRUE;
        shaderStorageImageReadWithoutFormat = VK_TRUE;
        shaderStorageImageWriteWithoutFormat = VK_TRUE;
        multiDrawIndirect = VK_TRUE;
        drawIndirectFirstInstance = VK_TRUE;
    }
    enabledFeatures.vulkan11.storageBuffer16BitAccess = VK_TRUE;
    enabledFeatures.vulkan11.storagePushConstant16 = VK_TRUE;
    enabledFeatures.vulkan11.storageInputOutput16 = selected.storageInputOutput16;
    enabledFeatures.vulkan11.shaderDrawParameters = VK_TRUE;
    enabledFeatures.vulkan12.shaderFloat16 = VK_TRUE;
    enabledFeatures.vulkan12.scalarBlockLayout = VK_TRUE;
    enabledFeatures.vulkan12.timelineSemaphore = VK_TRUE;
    enabledFeatures.vulkan12.hostQueryReset = selected.timestamps[0] || selected.timestamps[1] || selected.timestamps[2];
    enabledFeatures.vulkan12.bufferDeviceAddress = VK_TRUE;
    enabledFeatures.vulkan13.synchronization2 = VK_TRUE;
    enabledFeatures.vulkan13.dynamicRendering = VK_TRUE;
    enabledFeatures.vulkan13.maintenance4 = VK_TRUE;
    enabledFeatures.vulkan14.maintenance5 = VK_TRUE;
    enabledFeatures.descriptorHeap.descriptorHeap = VK_TRUE;
    enabledFeatures.addressCommands.deviceAddressCommands = selected.addressCommands;
    enabledFeatures.untypedPointers.shaderUntypedPointers = VK_TRUE;
    enabledFeatures.unifiedImageLayouts.unifiedImageLayouts = selected.unifiedImageLayouts ? VK_TRUE : VK_FALSE;
    enabledFeatures.meshShader.taskShader = VK_TRUE;
    enabledFeatures.meshShader.meshShader = VK_TRUE;
    if (emulation)
    {
        // P4a: the global descriptor set and the 64-bit root push constant.
        enabledFeatures.core.features.shaderInt64 = VK_TRUE;
        enabledFeatures.vulkan12.runtimeDescriptorArray = VK_TRUE;
        enabledFeatures.vulkan12.descriptorIndexing = VK_TRUE;
        enabledFeatures.vulkan12.descriptorBindingPartiallyBound = VK_TRUE;
        enabledFeatures.vulkan12.descriptorBindingSampledImageUpdateAfterBind = VK_TRUE;
        enabledFeatures.vulkan12.descriptorBindingStorageImageUpdateAfterBind = VK_TRUE;
        enabledFeatures.vulkan12.descriptorBindingUpdateUnusedWhilePending = VK_TRUE;
        enabledFeatures.vulkan12.shaderSampledImageArrayNonUniformIndexing = selected.nonUniformIndexing;
        enabledFeatures.vulkan12.shaderStorageImageArrayNonUniformIndexing = selected.nonUniformIndexing;
    }

    const uint[queueTypeCount] requestedCounts = [desc.desiredQueueCount, desc.desiredComputeQueueCount, desc.desiredCopyQueueCount];
    uint[queueTypeCount] queueCounts;
    foreach (type; 0 .. queueTypeCount)
    {
        queueCounts[type] = requestedCounts[type] < selected.queueCounts[type] ? requestedCounts[type] : selected.queueCounts[type];
        state.queueCount += queueCounts[type];
    }
    state.queues = cast(QueueState*) malloc(QueueState.sizeof * state.queueCount);
    foreach (index; 0 .. state.queueCount)
        state.queues[index] = QueueState.init;
    float* queuePriorities = cast(float*) malloc(float.sizeof * state.queueCount);
    foreach (index; 0 .. state.queueCount)
        queuePriorities[index] = 1.0f;
    VkDeviceQueueCreateInfo[queueTypeCount] queueInfos;
    uint firstQueue = 0;
    foreach (type; 0 .. queueTypeCount)
    {
        if (queueCounts[type] == 0) continue;
        state.queueFamilies[state.queueFamilyCount] = selected.queueFamilies[type];
        VkDeviceQueueCreateInfo info = {
            sType: VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            queueFamilyIndex: selected.queueFamilies[type],
            queueCount: queueCounts[type],
            pQueuePriorities: queuePriorities + firstQueue,
        };
        queueInfos[state.queueFamilyCount++] = info;
        firstQueue += queueCounts[type];
    }
    const(char)*[16] enabledDeviceExtensions;
    uint enabledDeviceExtensionCount = 0;
    // P6: the presentation extensions and their features, chained after the
    // original's feature structs.
    VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR swapchainMaintenance1 = {
        sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR };
    VkPhysicalDevicePresentIdFeaturesKHR presentIdFeatures = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_ID_FEATURES_KHR };
    VkPhysicalDevicePresentWaitFeaturesKHR presentWaitFeatures = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_WAIT_FEATURES_KHR };
    VkPhysicalDevicePresentId2FeaturesKHR presentId2Features = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_ID_2_FEATURES_KHR };
    VkPhysicalDevicePresentWait2FeaturesKHR presentWait2Features = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_WAIT_2_FEATURES_KHR };
    if (desc.presentation)
    {
        VkExtensionProperties[maxDeviceExtensions] deviceExtensions = void;
        uint deviceExtensionCount = 0;
        error = enumerateDeviceExtensions(state.physicalDevice, deviceExtensions[], deviceExtensionCount);
        if (error != GpuError.none)
            return failDeviceCreation(state, error);
        const available = deviceExtensions[0 .. deviceExtensionCount];
        if (!hasName(available, "VK_KHR_swapchain"))
            return failDeviceCreation(state, GpuError.unsupported, "Presentation needs VK_KHR_swapchain.");
        enabledDeviceExtensions[enabledDeviceExtensionCount++] = "VK_KHR_swapchain";
        state.presentation = true;
        const(char)* maintenance = hasName(available, "VK_KHR_swapchain_maintenance1") ? "VK_KHR_swapchain_maintenance1".ptr
            : hasName(available, "VK_EXT_swapchain_maintenance1") ? "VK_EXT_swapchain_maintenance1".ptr : null;
        // Ask the features of what is offered, then enable what is supported.
        void* chain = null;
        void link(T)(ref T s) { s.pNext = chain; chain = &s; }
        const bool hasId = hasName(available, "VK_KHR_present_id");
        const bool hasWait = hasName(available, "VK_KHR_present_wait");
        const bool hasId2 = hasName(available, "VK_KHR_present_id2");
        const bool hasWait2 = hasName(available, "VK_KHR_present_wait2");
        if (maintenance) link(swapchainMaintenance1);
        if (hasId) link(presentIdFeatures);
        if (hasWait) link(presentWaitFeatures);
        if (hasId2) link(presentId2Features);
        if (hasWait2) link(presentWait2Features);
        VkPhysicalDeviceFeatures2 query = { sType: VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, pNext: chain };
        vk.getPhysicalDeviceFeatures2(state.physicalDevice, &query);
        chain = null;
        state.swapchainMaintenance1 = maintenance && swapchainMaintenance1.swapchainMaintenance1 == VK_TRUE;
        state.presentId = hasId && presentIdFeatures.presentId == VK_TRUE;
        state.presentWait = state.presentId && hasWait && presentWaitFeatures.presentWait == VK_TRUE;
        state.presentId2 = hasId2 && presentId2Features.presentId2 == VK_TRUE;
        state.presentWait2 = state.presentId2 && hasWait2 && presentWait2Features.presentWait2 == VK_TRUE;
        if (state.swapchainMaintenance1)
        {
            enabledDeviceExtensions[enabledDeviceExtensionCount++] = maintenance;
            link(swapchainMaintenance1);
        }
        if (state.presentId)
        {
            enabledDeviceExtensions[enabledDeviceExtensionCount++] = "VK_KHR_present_id";
            link(presentIdFeatures);
        }
        if (state.presentWait)
        {
            enabledDeviceExtensions[enabledDeviceExtensionCount++] = "VK_KHR_present_wait";
            link(presentWaitFeatures);
        }
        if (state.presentId2)
        {
            enabledDeviceExtensions[enabledDeviceExtensionCount++] = "VK_KHR_present_id2";
            link(presentId2Features);
        }
        if (state.presentWait2)
        {
            enabledDeviceExtensions[enabledDeviceExtensionCount++] = "VK_KHR_present_wait2";
            link(presentWait2Features);
        }
        // Appended to the chain's real tail: since P4a, mesh shading (and the
        // heap structures) are linked only where the device has them.
        auto tail = cast(VkBaseOutStructure*) &enabledFeatures.core;
        while (tail.pNext !is null)
            tail = tail.pNext;
        tail.pNext = cast(VkBaseOutStructure*) chain;
    }
    if (!emulation) enabledDeviceExtensions[enabledDeviceExtensionCount++] = VK_EXT_DESCRIPTOR_HEAP_EXTENSION_NAME;
    if (selected.addressCommands) enabledDeviceExtensions[enabledDeviceExtensionCount++] = VK_KHR_DEVICE_ADDRESS_COMMANDS_EXTENSION_NAME;
    if (!emulation) enabledDeviceExtensions[enabledDeviceExtensionCount++] = VK_KHR_SHADER_UNTYPED_POINTERS_EXTENSION_NAME;
    if (selected.unifiedImageLayouts)
        enabledDeviceExtensions[enabledDeviceExtensionCount++] = VK_KHR_UNIFIED_IMAGE_LAYOUTS_EXTENSION_NAME;
    if (selected.meshShader) enabledDeviceExtensions[enabledDeviceExtensionCount++] = VK_EXT_MESH_SHADER_EXTENSION_NAME;
    if (selected.portabilitySubset) enabledDeviceExtensions[enabledDeviceExtensionCount++] = "VK_KHR_portability_subset";
    VkDeviceCreateInfo deviceInfo = {
        sType: VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        pNext: &enabledFeatures.core,
        queueCreateInfoCount: state.queueFamilyCount,
        pQueueCreateInfos: queueInfos.ptr,
        enabledExtensionCount: enabledDeviceExtensionCount,
        ppEnabledExtensionNames: enabledDeviceExtensions.ptr,
    };
    error = errorFromVk(vk.createDevice(state.physicalDevice, &deviceInfo, null, &state.device), "vkCreateDevice");
    free(queuePriorities);
    if (error != GpuError.none)
        return failDeviceCreation(state, error);
    firstQueue = 0;
    foreach (type; 0 .. queueTypeCount)
    {
        foreach (index; 0 .. queueCounts[type])
        {
            QueueState* queue = &state.queues[firstQueue++];
            queue.familyIndex = selected.queueFamilies[type];
            queue.timestamps = selected.timestamps[type];
            vk.getDeviceQueue(state.device, queue.familyIndex, index, &queue.queue);
        }
    }
    state.descriptorHeap = !emulation;
    state.meshShader = selected.meshShader;
    if (!supportsGpuHeapMemory(*state) || !selectTextureMemoryType(*state))
        return failDeviceCreation(state, GpuError.unsupported);

    // L2026–L2054: the original loads these in two groups (address commands
    // only when present); P1 requires them all. P4a's heap emulation loads
    // neither the heap group nor, without the extension, the address group.
    if (state.fn.load(state.device, !emulation, selected.addressCommands) !is null)
        return failDeviceCreation(state, GpuError.driverError,
            "The graphics driver did not provide the required Vulkan command entry points.");
    // P3's validation twin: the original creates its map only when the
    // address commands are missing; here the environment asks for it.
    if (const(char)* twin = getenv("NGA_CLASSIC_COMMANDS"))
        if (twin[0] == '1')
            state.bufferMap = make(BufferAddressMap.init);
    // P4a: without the extension the classic commands are the only path,
    // which is what the original's `BufferAddressMap` fallback is for.
    if (!selected.addressCommands && !state.bufferMap)
        state.bufferMap = make(BufferAddressMap.init);
    if (emulation && !createHeapEmulation(*state, selected.vulkan12Properties))
        return failDeviceCreation(state, GpuError.unsupported,
            "Heap emulation: the global descriptor set could not be created.");

    state.unifiedImageLayouts = selected.unifiedImageLayouts;
    {
        import core.atomic : atomicOp;
        state.generation = atomicOp!"+="(deviceGenerations, 1);
    }
    state.caps = DeviceCaps(
        deviceName: state.physicalProperties.deviceName.ptr,
        queueCount: state.queueCount,
        generalQueueCount: queueCounts[0],
        computeQueueCount: queueCounts[1],
        copyQueueCount: queueCounts[2],
        copyTextureGranularity: selected.copyTextureGranularity,
        maxPushDataSize: emulation ? selected.properties.limits.maxPushConstantsSize : state.heapProperties.maxPushDataSize,
        textureHeapAlignment: state.textureHeapAlignment,
        timestampPeriodNs: selected.properties.limits.timestampPeriod,
        subTexelPrecisionBits: selected.properties.limits.subTexelPrecisionBits,
        textureCompressionBc: selected.textureCompressionBc,
        textureCompressionAstc: selected.textureCompressionAstc,
        storageInputOutput16: selected.storageInputOutput16,
        indirectMeshDraw: selected.meshShader,
    );
    return DeviceInit(cast(Device*) state, GpuError.none);
}

private shared ulong deviceGenerations; // P6: devices made in this process

/// `destroy_device`.
void destroyDevice(Device* device)
{
    destroyDeviceState(st(device));
}

// ---------------------------------------------------------------------------
// Timelines (L2121–L2184)

/// `create_timeline_semaphore`.
TimelineSemaphore* createTimelineSemaphore(Device* device, ulong initialValue = 0)
{
    assert(device, "create_timeline_semaphore called with a null device");
    VkSemaphoreTypeCreateInfo timelineInfo = {
        sType: VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
        semaphoreType: VK_SEMAPHORE_TYPE_TIMELINE,
        initialValue: initialValue,
    };
    VkSemaphoreCreateInfo createInfo = { sType: VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, pNext: &timelineInfo };
    auto result = make(TimelineSemaphoreState(st(device)));
    if (errorFromVk(vk.createSemaphore(st(device).device, &createInfo, null, &result.semaphore),
            "vkCreateSemaphore (timeline)") != GpuError.none)
    {
        unmake(result);
        return null;
    }
    return cast(TimelineSemaphore*) result;
}

/// `destroy_timeline_semaphore`.
void destroyTimelineSemaphore(TimelineSemaphore* semaphore)
{
    if (!semaphore) return;
    vk.destroySemaphore(st(semaphore).state.device, st(semaphore).semaphore, null);
    unmake(st(semaphore));
}

/// `timeline_completed_value`.
ulong timelineCompletedValue(const(TimelineSemaphore)* semaphore)
{
    auto s = cast(TimelineSemaphoreState*) st(semaphore);
    assert(s && s.state && s.semaphore, "timeline_completed_value received an invalid semaphore");
    ulong value = 0;
    assertVk(vk.getSemaphoreCounterValue(s.state.device, s.semaphore, &value));
    return value;
}

/**
`wait_timeline`, which returns nothing in the original. P6: the wait's
outcome — `none`, `deviceLost` (at once on a device already lost) or
`timeout` — and a bound, `timeoutNs`, which the original's infinite wait
lacks. `nothrow @nogc`, so a caller on such a path gets loss as a value.
*/
GpuError waitTimeline(TimelinePoint point, ulong timeoutNs = ulong.max)
{
    auto semaphore = st(point.semaphore);
    assert(semaphore && semaphore.state && semaphore.semaphore, "wait_timeline requires a live timeline semaphore");
    if (isLost(*semaphore.state))
        return GpuError.deviceLost;
    VkSemaphore handle = semaphore.semaphore;
    VkSemaphoreWaitInfo waitInfo = {
        sType: VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
        semaphoreCount: 1,
        pSemaphores: &handle,
        pValues: &point.value,
    };
    const VkResult result = vk.waitSemaphores(semaphore.state.device, &waitInfo, timeoutNs);
    if (result == VK_TIMEOUT)
        return GpuError.timeout;
    return lossAware(*semaphore.state, result, "vkWaitSemaphores");
}

/**
P6: `timeline_completed_value` with loss as a value: the completed value in
`value`, or `deviceLost` (leaving `value` at what was last known, never more).
*/
GpuError queryTimeline(const(TimelineSemaphore)* semaphore, out ulong value)
{
    auto s = cast(TimelineSemaphoreState*) st(semaphore);
    assert(s && s.state && s.semaphore);
    if (isLost(*s.state))
        return GpuError.deviceLost;
    return lossAware(*s.state, vk.getSemaphoreCounterValue(s.state.device, s.semaphore, &value),
        "vkGetSemaphoreCounterValue");
}

/// P6: whether `device` is lost: sticky once any call saw `VK_ERROR_DEVICE_LOST`.
bool deviceLost(const(Device)* device) => isLost(*st(device));

/**
P6: this device's number among every device `createDevice` has made in the
process, from 1. Every handle a device made dies with it; a cache keyed by
handles keeps the generation it was filled for and is stale, in O(1), when
that differs from the live device's (sparkles' `Canvas.generation()`).
*/
ulong deviceGeneration(const(Device)* device) => st(device).generation;

/**
P6, debug hook: the `submitNumber`-th submission from now (1 = the next one)
is reported `deviceLost` instead of reaching the driver, and the device is
lost from then on. No software driver loses a device on demand; this makes
every loss path reachable on lavapipe and, without hanging it, on a real GPU.
Work already submitted still runs on the real device, so `destroyDevice`
drains it before freeing anything.

With `afterSubmit`, that submission reaches the driver and succeeds, and the
device is lost after it: the loss of a device while the submission's work
runs, which a wait or query then reports.
*/
void injectDeviceLoss(Device* device, ulong submitNumber = 1, bool afterSubmit = false)
{
    auto d = st(device);
    d.injectLossAtSubmit = submitNumber == 0 ? 0 : d.submits + submitNumber;
    d.injectLossAfterSubmit = afterSubmit;
}

/// P6, debug hook: `device` is lost from now on, with no call reporting it
/// yet (a loss between two calls, such as an acquire and its present).
void injectDeviceLossNow(Device* device)
{
    markLost(*st(device));
}

/// P6, debug hook: the next `count` calls of `waitIdle` fail as if the
/// driver's wait had run out of host memory, without waiting.
void injectWaitIdleFailures(Device* device, uint count = 1)
{
    st(device).injectWaitIdleFailures = count;
}

/// `write_timestamp`: up to `DeviceDesc.timestampQueryCount` markers per
/// command buffer. Ignored, leaving the destination unchanged, when
/// timestamps are disabled or the queue lacks profiling support. Destinations
/// are ordinary CPU memory and must remain valid and distinct until
/// `readTimestamps` retrieves the results.
void writeTimestamp(CommandBuffer* commands, ulong* cpuDestination, Stage stage = Stage.allCommands)
{
    auto c = st(commands);
    assert(c && c.state);
    if (!c.timestampPool) return;
    assert(c.timestampCount < c.state.timestampQueryCount);
    assert(cpuDestination);
    c.timestampDestinations[c.timestampCount] = cpuDestination;
    vk.cmdWriteTimestamp2(c.commandBuffer, toVk(stage), c.timestampPool, c.timestampCount++);
}

// ---------------------------------------------------------------------------
// GPU heaps (L2186–L2203)

/**
`create_gpu_heap`. Every non-null returned pointer is 16-byte aligned. GPU
heaps are raw blocks for application-side suballocation.
*/
GpuHeap createGpuHeap(Device* device, ulong byteCount, MemoryType memory = MemoryType.cpuVisible)
{
    assert(device);
    return st(device).allocateGpuHeap(byteCount, memory);
}

/// `destroy_gpu_heap`.
void destroyGpuHeap(in GpuHeap heap)
{
    if (!heap.owner) return;
    auto owner = cast(GpuHeapOwnerState*) heap.owner;
    assert(owner.state);
    VkDevice device = owner.state.device;
    if (owner.record) owner.state.bufferMap.remove(owner.record);
    if (owner.backing.mapped) vk.unmapMemory(device, owner.backing.memory);
    vk.destroyBuffer(device, owner.backing.buffer, null);
    vk.freeMemory(device, owner.backing.memory, null);
    unmake(owner);
}

// ---------------------------------------------------------------------------
// Textures (L2624–L2846)

private struct PreparedTexture
{
    VkFormat[formatCount] viewFormats;
    VkImageFormatListCreateInfo formatList = { sType: VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO };
    VkImageCreateInfo imageInfo = { sType: VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO };
}

/// `prepare_texture` (L2638–L2699). `output` must not move afterwards.
private void prepareTexture(ref DeviceState device, ref const TextureDesc desc, ref PreparedTexture output)
{
    output = PreparedTexture.init;
    VkImageUsageFlags usage = 0;
    if (hasFlag(desc.usage, TextureUsage.sampled)) usage |= VK_IMAGE_USAGE_SAMPLED_BIT;
    if (hasFlag(desc.usage, TextureUsage.storage)) usage |= VK_IMAGE_USAGE_STORAGE_BIT;
    if (hasFlag(desc.usage, TextureUsage.colorAttachment)) usage |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    if (hasFlag(desc.usage, TextureUsage.depthStencilAttachment)) usage |= VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
    if (hasFlag(desc.usage, TextureUsage.transferSource)) usage |= VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    if (hasFlag(desc.usage, TextureUsage.transferDestination)) usage |= VK_IMAGE_USAGE_TRANSFER_DST_BIT;

    const VkImageType imageType = toVk(desc.type);
    const VkFormat format = toVk(desc.format);
    const VkFormatFeatureFlags2 sampledFeatures = requiredFormatFeatures(TextureUsage.sampled);
    const VkFormatFeatureFlags2 storageFeatures = requiredFormatFeatures(TextureUsage.storage);
    uint viewFormatCount = 1;
    output.viewFormats[0] = format;
    for (uint value = 0; desc.mutableFormat && value < formatCount; ++value)
    {
        const viewFormat = cast(Format) value;
        if (viewFormat == desc.format || !compatibleViewFormats(desc.format, viewFormat))
            continue;
        const VkFormatFeatureFlags2 viewFeatures = device.formatFeatures[value];
        const bool sampled = hasFlag(desc.usage, TextureUsage.sampled) && (viewFeatures & sampledFeatures) == sampledFeatures;
        const bool storage = hasFlag(desc.usage, TextureUsage.storage) && (viewFeatures & storageFeatures) == storageFeatures;
        if (!sampled && !storage)
            continue;
        assert(viewFormatCount < formatCount);
        output.viewFormats[viewFormatCount++] = toVk(viewFormat);
    }

    VkImageCreateFlags imageFlags = 0;
    if (desc.type == TextureType.cube || desc.type == TextureType.cubeArray) imageFlags |= VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT;
    if (viewFormatCount > 1) imageFlags |= VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT;

    output.formatList.viewFormatCount = viewFormatCount;
    output.formatList.pViewFormats = output.viewFormats.ptr;
    VkImageCreateInfo info = {
        sType: VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        pNext: viewFormatCount > 1 ? &output.formatList : null,
        flags: imageFlags,
        imageType: imageType,
        format: format,
        extent: VkExtent3D(desc.extent.x, desc.extent.y, desc.extent.z),
        mipLevels: desc.mipLevels,
        arrayLayers: desc.layerCount,
        samples: VK_SAMPLE_COUNT_1_BIT,
        tiling: VK_IMAGE_TILING_OPTIMAL,
        usage: usage,
        sharingMode: device.sharingMode(),
        queueFamilyIndexCount: device.queueFamilyCount,
        pQueueFamilyIndices: device.queueFamilies.ptr,
        initialLayout: VK_IMAGE_LAYOUT_UNDEFINED,
    };
    output.imageInfo = info;
}

/**
`create_texture_heap`. Texture heaps use one device-selected GPU-only memory
type and must outlive every placed texture. Placements must satisfy
`getTextureSizeAlign`. Overlapping textures require disjoint periods of GPU
use and reinitialization after aliased writes.
*/
TextureHeap createTextureHeap(Device* device, ulong byteCount)
{
    assert(device, "create_texture_heap called with a null device");
    auto owner = make(TextureHeapOwnerState(st(device)));
    VkMemoryAllocateInfo allocateInfo = {
        sType: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        allocationSize: byteCount,
        memoryTypeIndex: st(device).textureMemoryType,
    };
    if (errorFromVk(vk.allocateMemory(st(device).device, &allocateInfo, null, &owner.memory),
            "vkAllocateMemory (texture heap)", byteCount) != GpuError.none)
    {
        unmake(owner);
        return TextureHeap.init;
    }
    return TextureHeap(byteCount, cast(const(TextureHeapOwner)*) owner);
}

/// `destroy_texture_heap`.
void destroyTextureHeap(in TextureHeap heap)
{
    if (!heap.owner) return;
    auto owner = cast(TextureHeapOwnerState*) heap.owner;
    vk.freeMemory(owner.state.device, owner.memory, null);
    unmake(owner);
}

/// `get_texture_size_align`.
SizeAlign getTextureSizeAlign(Device* device, in TextureDesc desc)
{
    assert(device, "get_texture_size_align called with a null device");
    PreparedTexture texture;
    prepareTexture(*st(device), desc, texture);
    if (!supportsImageCreateInfo(*st(device), texture.imageInfo))
    {
        if (errorCallback) errorCallback("The GPU cannot create the requested texture format, usage, or extent.", false);
        return SizeAlign.init;
    }
    const requirements = imageMemoryRequirements(*st(device), texture.imageInfo);
    return SizeAlign(requirements.size, requirements.alignment);
}

/// `create_texture`: creates an uninitialized texture without recording GPU
/// commands. Views and descriptors can be created before `initializeTexture`.
Texture* createTexture(Device* device, in TextureDesc desc, in TextureHeap heap, ulong offset)
{
    auto owner = cast(TextureHeapOwnerState*) heap.owner;
    assert(device && owner && owner.state == st(device));
    PreparedTexture texture;
    prepareTexture(*st(device), desc, texture);

    auto result = make(TextureState(st(device), null, desc.extent.x, desc.extent.y, desc.extent.z,
        desc.layerCount, desc.type, desc.format));
    if (errorFromVk(vk.createImage(st(device).device, &texture.imageInfo, null, &result.image), "vkCreateImage") != GpuError.none)
    {
        unmake(result);
        return null;
    }
    // RHM7: an offset off the texture's alignment, or a texture past the
    // heap's end, is refused here rather than handed to the driver.
    const requirements = imageMemoryRequirements(*st(device), texture.imageInfo);
    if (requirements.alignment == 0 || offset % requirements.alignment != 0
        || offset > heap.size || requirements.size > heap.size - offset)
    {
        if (errorCallback)
            errorCallback("create_texture: the offset is not aligned for the texture, or the texture "
                ~ "does not fit in the heap there.", false);
        vk.destroyImage(st(device).device, result.image, null);
        unmake(result);
        return null;
    }
    if (errorFromVk(vk.bindImageMemory(st(device).device, result.image, owner.memory, offset), "vkBindImageMemory") != GpuError.none)
    {
        vk.destroyImage(st(device).device, result.image, null);
        unmake(result);
        return null;
    }
    return cast(Texture*) result;
}

/// `destroy_texture`.
void destroyTexture(Texture* texture)
{
    if (!texture) return; // C++ `delete nullptr` is a no-op
    vk.destroyImage(st(texture).state.device, st(texture).image, null);
    unmake(st(texture));
}

private void recordImageBarriers(VkCommandBuffer commandBuffer, const(VkImageMemoryBarrier2)[] barriers)
{
    assert(commandBuffer && barriers.length != 0);
    VkDependencyInfo dependency = {
        sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
        imageMemoryBarrierCount: cast(uint) barriers.length,
        pImageMemoryBarriers: cast(VkImageMemoryBarrier2*) barriers.ptr,
    };
    vk.cmdPipelineBarrier2(commandBuffer, &dependency);
}

/**
`initialize_texture`: initialize whole-texture metadata outside a render pass
before first GPU use and before reuse after writes through an alias.
Synchronize prior storage accesses first; these do not initialize metadata.
Discards contents. Orders initialization before subsequent texture accesses on
this queue.
*/
void initializeTexture(CommandBuffer* commands, Texture* texture)
{
    auto c = st(commands), t = st(texture);
    assert(c && t && c.state == t.state);
    VkImageMemoryBarrier2 imageBarrier = {
        sType: VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
        // Join the caller's dependency without making unrelated image writes available again.
        srcStageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        dstStageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        dstAccessMask: VK_ACCESS_2_MEMORY_READ_BIT | VK_ACCESS_2_MEMORY_WRITE_BIT,
        oldLayout: VK_IMAGE_LAYOUT_UNDEFINED,
        newLayout: VK_IMAGE_LAYOUT_GENERAL,
        srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
        dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
        image: t.image,
        subresourceRange: VkImageSubresourceRange(imageAspects(t.format), 0, VK_REMAINING_MIP_LEVELS,
            0, VK_REMAINING_ARRAY_LAYERS),
    };
    recordImageBarriers(c.commandBuffer, (&imageBarrier)[0 .. 1]);
}

/// `create_render_view`.
RenderView* createRenderView(Texture* texture, in RenderViewDesc desc = RenderViewDesc.init)
{
    auto t = st(texture);
    assert(t && t.state);
    uint width = t.width >> desc.mipLevel;
    uint height = t.height >> desc.mipLevel;
    if (width == 0) width = 1;
    if (height == 0) height = 1;
    auto result = make(RenderViewState(t.state, null, width, height));
    VkImageViewCreateInfo viewInfo = {
        sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        image: t.image,
        viewType: VK_IMAGE_VIEW_TYPE_2D,
        format: toVk(t.format),
        subresourceRange: VkImageSubresourceRange(imageAspects(t.format), desc.mipLevel, 1, desc.slice, 1),
    };
    if (errorFromVk(vk.createImageView(t.state.device, &viewInfo, null, &result.view), "vkCreateImageView") != GpuError.none)
    {
        unmake(result);
        return null;
    }
    return cast(RenderView*) result;
}

/// `destroy_render_view`.
void destroyRenderView(RenderView* renderView)
{
    if (!renderView) return;
    vk.destroyImageView(st(renderView).state.device, st(renderView).view, null);
    unmake(st(renderView));
}

// ---------------------------------------------------------------------------
// Descriptor heaps (L2848–L3008)

/**
`create_texture_descriptor_heap`. Descriptor slots form application-owned
namespaces. Writes and copies require indices within capacity; do not modify
slots until all commands using their previous contents have completed. Copies
may overlap.
*/
TextureDescriptorHeap* createTextureDescriptorHeap(Device* device, uint capacity)
{
    assert(device && capacity);
    auto d = st(device);
    if (d.emulation) return cast(TextureDescriptorHeap*) createEmulatedTextureHeap(d, capacity);
    auto heap = make(TextureDescriptorHeapState(d,
        d.allocateDescriptorHeap(ulong(capacity) * d.heapProperties.imageDescriptorSize, DescriptorHeapType.texture),
        null, capacity));
    if (!heap.storage.owner)
    {
        unmake(heap);
        return null;
    }
    heap.descriptors = cast(ubyte*) malloc(ulong(capacity) * d.heapProperties.imageDescriptorSize);
    return cast(TextureDescriptorHeap*) heap;
}

/// `destroy_texture_descriptor_heap`.
void destroyTextureDescriptorHeap(TextureDescriptorHeap* heap)
{
    if (!heap) return;
    if (st(heap).state.emulation) return destroyEmulatedTextureHeap(st(heap));
    destroyGpuHeap(st(heap).storage);
    free(st(heap).descriptors);
    unmake(st(heap));
}

/// `create_sampler_descriptor_heap`.
SamplerDescriptorHeap* createSamplerDescriptorHeap(Device* device, uint capacity)
{
    assert(device && capacity);
    auto d = st(device);
    if (d.emulation) return cast(SamplerDescriptorHeap*) createEmulatedSamplerHeap(d, capacity);
    auto heap = make(SamplerDescriptorHeapState(d,
        d.allocateDescriptorHeap(ulong(capacity) * d.heapProperties.samplerDescriptorSize, DescriptorHeapType.sampler),
        null, capacity));
    if (!heap.storage.owner)
    {
        unmake(heap);
        return null;
    }
    heap.descriptors = cast(ubyte*) malloc(ulong(capacity) * d.heapProperties.samplerDescriptorSize);
    return cast(SamplerDescriptorHeap*) heap;
}

/// `destroy_sampler_descriptor_heap`.
void destroySamplerDescriptorHeap(SamplerDescriptorHeap* heap)
{
    if (!heap) return;
    if (st(heap).state.emulation) return destroyEmulatedSamplerHeap(st(heap));
    destroyGpuHeap(st(heap).storage);
    free(st(heap).descriptors);
    unmake(st(heap));
}

/// The body both `copy_*_descriptors` share (L2898–L2924): move in the CPU
/// shadow, then publish the destination range to the mapped heap.
private void copyDescriptors(H)(const(H)* source, uint sourceIndex, H* destination, uint destinationIndex,
    uint count, ulong stride)
{
    assert(source && destination && source.state == destination.state);
    assert(sourceIndex <= source.capacity && count <= source.capacity - sourceIndex);
    assert(destinationIndex <= destination.capacity && count <= destination.capacity - destinationIndex);
    if (!count || (source == destination && sourceIndex == destinationIndex)) return;
    memmove(destination.descriptors + ulong(destinationIndex) * stride,
        source.descriptors + ulong(sourceIndex) * stride, cast(size_t)(count * stride));
    memcpy(destination.storage.range.cpu + ulong(destinationIndex) * stride,
        destination.descriptors + ulong(destinationIndex) * stride, cast(size_t)(count * stride));
}

/// `copy_texture_descriptors`.
void copyTextureDescriptors(const(TextureDescriptorHeap)* source, uint sourceIndex,
    TextureDescriptorHeap* destination, uint destinationIndex, uint count)
{
    if (st(source).state.emulation)
        return copyEmulatedTextureDescriptors(st(source), sourceIndex, st(destination), destinationIndex, count);
    copyDescriptors(st(source), sourceIndex, st(destination), destinationIndex, count,
        st(source).state.heapProperties.imageDescriptorSize);
}

/// `copy_sampler_descriptors`.
void copySamplerDescriptors(const(SamplerDescriptorHeap)* source, uint sourceIndex,
    SamplerDescriptorHeap* destination, uint destinationIndex, uint count)
{
    if (st(source).state.emulation)
        return copyEmulatedSamplerDescriptors(st(source), sourceIndex, st(destination), destinationIndex, count);
    copyDescriptors(st(source), sourceIndex, st(destination), destinationIndex, count,
        st(source).state.heapProperties.samplerDescriptorSize);
}

/**
`write_texture_descriptor` (L2926–L2982): `vkWriteResourceDescriptorsEXT`
straight from a `VkImageViewCreateInfo` — no `VkImageView` object — into the
CPU shadow, then copied into the mapped heap.
*/
void writeTextureDescriptor(TextureDescriptorHeap* heap, uint index, const(Texture)* texture,
    TextureDescriptorType type, in TextureDescriptorDesc desc = TextureDescriptorDesc.init)
{
    auto h = st(heap);
    auto t = cast(TextureState*) st(texture);
    assert(h && t && index < h.capacity && h.state == t.state);
    DeviceState* device = h.state;

    const VkImageUsageFlags descriptorUsage = type == TextureDescriptorType.sampled
        ? VK_IMAGE_USAGE_SAMPLED_BIT : VK_IMAGE_USAGE_STORAGE_BIT;
    VkImageAspectFlags descriptorAspect = 0;
    final switch (desc.aspect)
    {
    case TextureAspect.automatic:
        descriptorAspect = hasDepthAspect(t.format) ? VK_IMAGE_ASPECT_DEPTH_BIT
            : hasStencilAspect(t.format) ? VK_IMAGE_ASPECT_STENCIL_BIT : VK_IMAGE_ASPECT_COLOR_BIT;
        break;
    case TextureAspect.color: descriptorAspect = VK_IMAGE_ASPECT_COLOR_BIT; break;
    case TextureAspect.depth: descriptorAspect = VK_IMAGE_ASPECT_DEPTH_BIT; break;
    case TextureAspect.stencil: descriptorAspect = VK_IMAGE_ASPECT_STENCIL_BIT; break;
    }
    VkImageViewUsageCreateInfo viewUsage = {
        sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_USAGE_CREATE_INFO,
        usage: descriptorUsage,
    };
    VkImageViewCreateInfo viewInfo = {
        sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        pNext: &viewUsage,
        image: t.image,
        viewType: toVkView(t.type),
        format: toVk(desc.format == Format.undefined ? t.format : desc.format),
        subresourceRange: VkImageSubresourceRange(descriptorAspect, desc.baseMip,
            desc.mipCount == 0 ? VK_REMAINING_MIP_LEVELS : desc.mipCount,
            desc.baseLayer, desc.layerCount == 0 ? VK_REMAINING_ARRAY_LAYERS : desc.layerCount),
    };
    if (device.emulation)
        return writeEmulatedTextureDescriptor(h, index, viewInfo, type != TextureDescriptorType.sampled);
    VkImageDescriptorInfoEXT imageDescriptor = {
        sType: VK_STRUCTURE_TYPE_IMAGE_DESCRIPTOR_INFO_EXT,
        pView: &viewInfo,
        layout: VK_IMAGE_LAYOUT_GENERAL,
    };
    VkResourceDescriptorInfoEXT descriptorInfo = {
        sType: VK_STRUCTURE_TYPE_RESOURCE_DESCRIPTOR_INFO_EXT,
        type: type == TextureDescriptorType.sampled ? VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE : VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,
    };
    descriptorInfo.data.pImage = &imageDescriptor;
    VkHostAddressRangeEXT destination = {
        address: h.descriptors + ulong(index) * device.heapProperties.imageDescriptorSize,
        size: cast(size_t) device.heapProperties.imageDescriptorSize,
    };
    assertVk(device.fn.writeResourceDescriptorsEXT(device.device, 1, &descriptorInfo, &destination));
    memcpy(h.storage.range.cpu + ulong(index) * device.heapProperties.imageDescriptorSize, destination.address, destination.size);
}

/// `write_sampler_descriptor` (L2984–L3008).
void writeSamplerDescriptor(SamplerDescriptorHeap* heap, uint index, in SamplerDesc desc = SamplerDesc.init)
{
    auto h = st(heap);
    assert(h && index < h.capacity);
    DeviceState* device = h.state;
    VkSamplerCreateInfo samplerInfo = {
        sType: VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
        magFilter: cast(VkFilter) desc.magFilter,
        minFilter: cast(VkFilter) desc.minFilter,
        mipmapMode: cast(VkSamplerMipmapMode) desc.mipFilter,
        addressModeU: cast(VkSamplerAddressMode) desc.addressU,
        addressModeV: cast(VkSamplerAddressMode) desc.addressV,
        addressModeW: cast(VkSamplerAddressMode) desc.addressW,
        anisotropyEnable: desc.anisotropic ? VK_TRUE : VK_FALSE,
        maxAnisotropy: desc.anisotropic ? 4.0f : 1.0f,
        compareEnable: desc.compareEnabled ? VK_TRUE : VK_FALSE,
        compareOp: cast(VkCompareOp) desc.compare,
        maxLod: VK_LOD_CLAMP_NONE,
    };
    if (device.emulation)
        return writeEmulatedSamplerDescriptor(h, index, desc, samplerInfo);
    VkHostAddressRangeEXT destination = {
        address: h.descriptors + ulong(index) * device.heapProperties.samplerDescriptorSize,
        size: cast(size_t) device.heapProperties.samplerDescriptorSize,
    };
    assertVk(device.fn.writeSamplerDescriptorsEXT(device.device, 1, &samplerInfo, &destination));
    memcpy(h.storage.range.cpu + ulong(index) * device.heapProperties.samplerDescriptorSize, destination.address, destination.size);
}

// ---------------------------------------------------------------------------
// Pipelines (L3010–L3254)

private void assertSpirv(const(ubyte)[] code) @safe pure
{
    assert(code.ptr && code.length >= 5 * uint.sizeof && code.length % uint.sizeof == 0
        && (cast(size_t) code.ptr) % uint.alignof == 0, "PSO stages require aligned SPIR-V binaries");
    assert((() @trusted => *cast(const(uint)*) code.ptr)() == 0x07230203u, "PSO stage does not contain SPIR-V");
}

/**
`root_mapping` (L3020–L3026): every stage maps the root's binding 0 to the
pushed address, so the root reaches the shader as a uniform buffer backed by
the 8 bytes `emitRootPointer` pushes.
*/
private immutable VkDescriptorSetAndBindingMappingEXT rootMapping = () {
    VkDescriptorSetAndBindingMappingEXT m;
    m.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_AND_BINDING_MAPPING_EXT;
    m.bindingCount = 1;
    m.resourceMask = VK_SPIRV_RESOURCE_TYPE_UNIFORM_BUFFER_BIT_EXT | VK_SPIRV_RESOURCE_TYPE_READ_ONLY_STORAGE_BUFFER_BIT_EXT;
    m.source = VK_DESCRIPTOR_MAPPING_SOURCE_PUSH_ADDRESS_EXT;
    m.sourceData.pushAddressOffset = 0;
    return m;
}();

private immutable VkDynamicState[10] dynamicStates = [
    VK_DYNAMIC_STATE_VIEWPORT_WITH_COUNT,
    VK_DYNAMIC_STATE_SCISSOR_WITH_COUNT,
    VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE,
    VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE,
    VK_DYNAMIC_STATE_DEPTH_COMPARE_OP,
    VK_DYNAMIC_STATE_STENCIL_TEST_ENABLE,
    VK_DYNAMIC_STATE_STENCIL_OP,
    VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK,
    VK_DYNAMIC_STATE_STENCIL_WRITE_MASK,
    VK_DYNAMIC_STATE_STENCIL_REFERENCE,
];

/// `create_raster_pso` (L3028–L3191) for the vertex path (P1 has no mesh PSOs).
private PSO* createRasterPso(Device* device, ref const ShaderStage firstStage, ref const ShaderStage fragment,
    const(ColorTargetDesc)[] colorTargets, Format depthFormat, Format stencilFormat,
    ref const RasterizationState rasterizationState)
{
    assert(device, "PSO creation called with a null device");
    assertSpirv(firstStage.code);
    if (fragment.code.length) assertSpirv(fragment.code);
    assert(colorTargets.length <= maxColorAttachments, "color targets must fit the wrapper's attachment array");

    VkShaderModuleCreateInfo firstStageModuleInfo = {
        sType: VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        codeSize: firstStage.code.length,
        pCode: cast(const(uint)*) firstStage.code.ptr,
    };
    VkShaderModuleCreateInfo fragmentModuleInfo = {
        sType: VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        codeSize: fragment.code.length,
        pCode: cast(const(uint)*) fragment.code.ptr,
    };
    VkShaderDescriptorSetAndBindingMappingInfoEXT[2] mappings = [
        { sType: VK_STRUCTURE_TYPE_SHADER_DESCRIPTOR_SET_AND_BINDING_MAPPING_INFO_EXT, pNext: &firstStageModuleInfo,
            mappingCount: 1, pMappings: cast(VkDescriptorSetAndBindingMappingEXT*) &rootMapping },
        { sType: VK_STRUCTURE_TYPE_SHADER_DESCRIPTOR_SET_AND_BINDING_MAPPING_INFO_EXT, pNext: &fragmentModuleInfo,
            mappingCount: 1, pMappings: cast(VkDescriptorSetAndBindingMappingEXT*) &rootMapping },
    ];
    // P4a: an emulated device has no root mapping; the shared pipeline
    // layout carries the push constants and the global set instead.
    const emulation = st(device).emulation;
    VkPipelineShaderStageCreateInfo[2] stages = [
        { sType: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            pNext: emulation ? cast(void*) &firstStageModuleInfo : cast(void*) &mappings[0],
            stage: VK_SHADER_STAGE_VERTEX_BIT, pName: firstStage.entryPoint },
        { sType: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
            pNext: emulation ? cast(void*) &fragmentModuleInfo : cast(void*) &mappings[1],
            stage: VK_SHADER_STAGE_FRAGMENT_BIT, pName: fragment.entryPoint },
    ];
    VkPipelineVertexInputStateCreateInfo vertexInput = { sType: VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    VkPipelineInputAssemblyStateCreateInfo inputAssembly = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        topology: VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    };
    VkPipelineViewportStateCreateInfo viewportState = { sType: VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO };
    VkPipelineRasterizationStateCreateInfo rasterization = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        polygonMode: VK_POLYGON_MODE_FILL,
        cullMode: rasterizationState.cull == CullMode.none ? VK_CULL_MODE_NONE : VK_CULL_MODE_BACK_BIT,
        frontFace: rasterizationState.cull == CullMode.counterClockwise ? VK_FRONT_FACE_CLOCKWISE : VK_FRONT_FACE_COUNTER_CLOCKWISE,
        depthBiasEnable: rasterizationState.depthBiasConstant != 0.0f || rasterizationState.depthBiasClamp != 0.0f
            || rasterizationState.depthBiasSlope != 0.0f,
        depthBiasConstantFactor: rasterizationState.depthBiasConstant,
        depthBiasClamp: rasterizationState.depthBiasClamp,
        depthBiasSlopeFactor: rasterizationState.depthBiasSlope,
        lineWidth: 1.0f,
    };
    VkPipelineMultisampleStateCreateInfo multisample = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        rasterizationSamples: VK_SAMPLE_COUNT_1_BIT,
    };
    VkPipelineDepthStencilStateCreateInfo depthStencil = { sType: VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO };
    VkPipelineColorBlendAttachmentState[maxColorAttachments] colorAttachments;
    foreach (index, ref target; colorTargets)
    {
        VkPipelineColorBlendAttachmentState a = {
            blendEnable: target.blend.enabled,
            srcColorBlendFactor: toVk(target.blend.color.source),
            dstColorBlendFactor: toVk(target.blend.color.destination),
            colorBlendOp: cast(VkBlendOp) target.blend.color.operation,
            srcAlphaBlendFactor: toVk(target.blend.alpha.source),
            dstAlphaBlendFactor: toVk(target.blend.alpha.destination),
            alphaBlendOp: cast(VkBlendOp) target.blend.alpha.operation,
            colorWriteMask: target.writeMask,
        };
        colorAttachments[index] = a;
    }
    VkPipelineColorBlendStateCreateInfo colorBlend = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        attachmentCount: cast(uint) colorTargets.length,
        pAttachments: colorTargets.length ? colorAttachments.ptr : null,
    };
    VkPipelineDynamicStateCreateInfo dynamicState = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        dynamicStateCount: cast(uint) dynamicStates.length,
        pDynamicStates: cast(VkDynamicState*) dynamicStates.ptr,
    };
    VkFormat[maxColorAttachments] colorFormats;
    foreach (index, ref target; colorTargets)
        colorFormats[index] = toVk(target.format);
    VkPipelineRenderingCreateInfo renderingInfo = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
        colorAttachmentCount: cast(uint) colorTargets.length,
        pColorAttachmentFormats: colorTargets.length ? colorFormats.ptr : null,
        depthAttachmentFormat: toVk(depthFormat),
        stencilAttachmentFormat: toVk(stencilFormat),
    };
    VkPipelineCreateFlags2CreateInfo flagsInfo = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_CREATE_FLAGS_2_CREATE_INFO,
        pNext: &renderingInfo,
        flags: emulation ? 0 : VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT,
    };
    VkGraphicsPipelineCreateInfo psoInfo = {
        sType: VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        pNext: &flagsInfo,
        stageCount: 1u + (fragment.code.length ? 1u : 0u),
        pStages: stages.ptr,
        pVertexInputState: &vertexInput,
        pInputAssemblyState: &inputAssembly,
        pViewportState: &viewportState,
        pRasterizationState: &rasterization,
        pMultisampleState: &multisample,
        pDepthStencilState: &depthStencil,
        pColorBlendState: &colorBlend,
        pDynamicState: &dynamicState,
        layout: emulation ? cast(VkPipelineLayout) emulation.pipelineLayout : null,
        basePipelineIndex: -1,
    };
    auto result = make(PSOState(st(device), null, VK_PIPELINE_BIND_POINT_GRAPHICS));
    if (errorFromVk(vk.createGraphicsPipelines(st(device).device, null, 1, &psoInfo, null, &result.pso),
            "vkCreateGraphicsPipelines") != GpuError.none)
    {
        unmake(result);
        return null;
    }
    return cast(PSO*) result;
}

/// `create_graphics_pso`.
PSO* createGraphicsPso(Device* device, in GraphicsPSODesc desc)
{
    return createRasterPso(device, desc.vertex, desc.fragment, desc.colorTargets, desc.depthFormat,
        desc.stencilFormat, desc.rasterization);
}

/// `create_compute_pso` (L3207–L3249).
PSO* createComputePso(Device* device, in ShaderStage compute)
{
    assert(device, "create_compute_pso called with a null device");
    assertSpirv(compute.code);
    VkShaderModuleCreateInfo moduleInfo = {
        sType: VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        codeSize: compute.code.length,
        pCode: cast(const(uint)*) compute.code.ptr,
    };
    VkShaderDescriptorSetAndBindingMappingInfoEXT mapping = {
        sType: VK_STRUCTURE_TYPE_SHADER_DESCRIPTOR_SET_AND_BINDING_MAPPING_INFO_EXT,
        pNext: &moduleInfo,
        mappingCount: 1,
        pMappings: cast(VkDescriptorSetAndBindingMappingEXT*) &rootMapping,
    };
    const emulation = st(device).emulation;
    VkPipelineShaderStageCreateInfo stage = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        pNext: emulation ? cast(void*) &moduleInfo : cast(void*) &mapping,
        stage: VK_SHADER_STAGE_COMPUTE_BIT,
        pName: compute.entryPoint,
    };
    VkPipelineCreateFlags2CreateInfo flagsInfo = {
        sType: VK_STRUCTURE_TYPE_PIPELINE_CREATE_FLAGS_2_CREATE_INFO,
        flags: emulation ? 0 : VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT,
    };
    VkComputePipelineCreateInfo psoInfo = {
        sType: VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
        pNext: &flagsInfo,
        stage: stage,
        layout: emulation ? cast(VkPipelineLayout) emulation.pipelineLayout : null,
        basePipelineIndex: -1,
    };
    auto result = make(PSOState(st(device), null, VK_PIPELINE_BIND_POINT_COMPUTE));
    if (errorFromVk(vk.createComputePipelines(st(device).device, null, 1, &psoInfo, null, &result.pso),
            "vkCreateComputePipelines") != GpuError.none)
    {
        unmake(result);
        return null;
    }
    return cast(PSO*) result;
}

/// `destroy_pso`.
void destroyPso(PSO* pso)
{
    if (!pso) return;
    if (st(pso).state && st(pso).pso) vk.destroyPipeline(st(pso).state.device, st(pso).pso, null);
    unmake(st(pso));
}

// ---------------------------------------------------------------------------
// Command pools and submission (L3256–L3542, L3596–L3648)

/**
`create_command_pool`. Pools retain command storage until destruction. Reset
only after every submitted buffer from this pool completes; unsubmitted
buffers are discarded. Reset invalidates all previously returned
`CommandBuffer` handles. Use one pool per worker and in-flight frame.
*/
CommandPool* createCommandPool(Device* device, uint queueIndex = 0)
{
    auto d = st(device);
    assert(d && queueIndex < d.queueCount, "create_command_pool requires an available queue index");
    auto pool = make(CommandPoolState(d));
    pool.timestamps = d.queues[queueIndex].timestamps;
    pool.graphics = queueIndex < d.caps.generalQueueCount;
    VkCommandPoolCreateInfo poolInfo = {
        sType: VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        flags: VK_COMMAND_POOL_CREATE_TRANSIENT_BIT,
        queueFamilyIndex: d.queues[queueIndex].familyIndex,
    };
    if (errorFromVk(vk.createCommandPool(d.device, &poolInfo, null, &pool.commandPool), "vkCreateCommandPool") != GpuError.none)
    {
        unmake(pool);
        return null;
    }
    return cast(CommandPool*) pool;
}

/// `destroy_command_pool`.
void destroyCommandPool(CommandPool* pool)
{
    auto p = st(pool);
    if (!p) return;
    while (p.first)
    {
        CommandBufferState* commands = p.first;
        p.first = commands.next;
        if (commands.timestampPool) vk.destroyQueryPool(p.state.device, commands.timestampPool, null);
        free(commands.timestampDestinations);
        free(commands.timestampResults);
        unmake(commands);
    }
    vk.destroyCommandPool(p.state.device, p.commandPool, null);
    unmake(p);
}

/// `reset_command_pool`.
void resetCommandPool(CommandPool* pool)
{
    auto p = st(pool);
    assert(p && p.state && p.commandPool);
    for (CommandBufferState* commands = p.first; commands; commands = commands.next)
    {
        commands.submitted = false;
        commands.timestampCount = 0;
    }
    assertVk(vk.resetCommandPool(p.state.device, p.commandPool, 0));
    p.nextBuffer = p.first;
}

/// `read_timestamps`: retrieve unread timestamps from submitted buffers after
/// every submission from this pool completes. Does not wait. Call before
/// resetting the pool.
void readTimestamps(CommandPool* pool)
{
    auto p = st(pool);
    assert(p && p.state);
    for (CommandBufferState* commands = p.first; commands; commands = commands.next)
    {
        if (!commands.submitted || commands.timestampCount == 0) continue;
        VkResult result = vk.getQueryPoolResults(p.state.device, commands.timestampPool, 0, commands.timestampCount,
            ulong.sizeof * commands.timestampCount, commands.timestampResults, ulong.sizeof, VK_QUERY_RESULT_64_BIT);
        // P4a: MoltenVK 1.4.2 can answer VK_NOT_READY after the submission's
        // timeline signal has been observed (it resolves Metal's counter
        // samples in a completion handler that may run later); the queries
        // have executed, so wait for the results it still owes.
        if (result == VK_NOT_READY)
            result = vk.getQueryPoolResults(p.state.device, commands.timestampPool, 0, commands.timestampCount,
                ulong.sizeof * commands.timestampCount, commands.timestampResults, ulong.sizeof,
                VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT);
        assertVk(result);
        foreach (index; 0 .. commands.timestampCount)
            *commands.timestampDestinations[index] = commands.timestampResults[index];
        commands.timestampCount = 0;
    }
}

/// `begin_commands` (L3317–L3373).
CommandBuffer* beginCommands(CommandPool* pool)
{
    auto p = st(pool);
    assert(p && p.state && p.commandPool);
    CommandBufferState* commands = p.nextBuffer;
    if (commands)
        p.nextBuffer = commands.next;
    else
    {
        commands = make(CommandBufferState(p.state, null, p.commandPool));
        VkCommandBufferAllocateInfo allocateInfo = {
            sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            commandPool: p.commandPool,
            level: VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            commandBufferCount: 1,
        };
        if (errorFromVk(vk.allocateCommandBuffers(p.state.device, &allocateInfo, &commands.commandBuffer),
                "vkAllocateCommandBuffers") != GpuError.none)
        {
            unmake(commands);
            return null;
        }
        if (p.timestamps)
        {
            VkQueryPoolCreateInfo queryInfo = {
                sType: VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                queryType: VK_QUERY_TYPE_TIMESTAMP,
                queryCount: p.state.timestampQueryCount,
            };
            if (errorFromVk(vk.createQueryPool(p.state.device, &queryInfo, null, &commands.timestampPool),
                    "vkCreateQueryPool") != GpuError.none)
            {
                vk.freeCommandBuffers(p.state.device, p.commandPool, 1, &commands.commandBuffer);
                unmake(commands);
                return null;
            }
            commands.timestampDestinations = cast(ulong**) malloc((ulong*).sizeof * p.state.timestampQueryCount);
            commands.timestampResults = cast(ulong*) malloc(ulong.sizeof * p.state.timestampQueryCount);
        }
        if (p.last)
            p.last.next = commands;
        else
            p.first = commands;
        p.last = commands;
    }
    VkCommandBufferBeginInfo beginInfo = {
        sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        flags: VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    assertVk(vk.beginCommandBuffer(commands.commandBuffer, &beginInfo));
    commands.timestampCount = 0;
    commands.submitted = false;
    if (commands.timestampPool)
        vk.resetQueryPool(p.state.device, commands.timestampPool, 0, p.state.timestampQueryCount);
    // P4a: the global set stays bound for the whole buffer; selecting a
    // heap only pushes its base.
    if (p.state.emulation)
        bindEmulatedHeaps(p.state, commands.commandBuffer, p.graphics);
    return cast(CommandBuffer*) commands;
}

/// `end_commands` (L3375–L3420), without the swapchain epilogue.
void endCommands(CommandBuffer* commands)
{
    assert(commands);
    assertVk(vk.endCommandBuffer(st(commands).commandBuffer));
}

/**
`submit` / `submit_commands` (L3425–L3542), without the presentation waits
and signals. Submit any ended subset exactly once before pool reset. Order
completion semaphore signal values across queues. `queueIndex` must be less
than `DeviceCaps.queueCount`.

P6: returns the outcome, where the original asserts success: `deviceLost`
(also at once on a device already lost, without reaching the driver), or
`outOfMemory`. A submission that failed did not happen: its completion point
is never signalled, and its buffers are not submitted.
*/
GpuError submit(Device* device, in SubmitDesc desc, uint queueIndex = 0)
    => submitExtended(device, desc, queueIndex);

/**
P6: `submit` with what a presentation layer adds and the public API never
shows: binary semaphores to wait on (an acquired image) and to signal (a
rendered image), and command buffers to run after the application's (the
transition to `PRESENT_SRC`). `submit_commands` takes the same two
semaphores; here they are lists.
*/
GpuError submitExtended(Device* device, in SubmitDesc desc, uint queueIndex = 0,
    const(VkSemaphoreSubmitInfo)[] extraWaits = null, const(VkSemaphoreSubmitInfo)[] extraSignals = null,
    const(VkCommandBuffer)[] epilogue = null)
{
    auto d = st(device);
    assert(d && queueIndex < d.queueCount, "submit requires an available queue index");
    if (isLost(*d))
        return GpuError.deviceLost;
    QueueState* queue = &d.queues[queueIndex];
    // `in` makes the slices transitively const; the buffers are not (`Span<CommandBuffer* const>`).
    auto submitted = cast(CommandBuffer*[]) desc.commands;
    auto waits = cast(TimelinePoint[]) desc.waits;
    auto completion = cast(TimelineSemaphoreState*) st(desc.completion.semaphore);
    assert(completion);
    const size_t commandCount = desc.commands.length + epilogue.length;
    const size_t waitCount = desc.waits.length + extraWaits.length;
    // Vulkan counts in 32 bits: a total past that is refused before anything grows.
    if (commandCount > uint.max || waitCount > uint.max)
        return GpuError.unsupported;
    // P6: growth that fails is a value, the arrays left as they were.
    if (!growArray(queue.commandSubmitInfos, queue.commandSubmitCapacity, commandCount))
        return GpuError.outOfMemory;
    foreach (index, commands; submitted)
    {
        assert(commands);
        VkCommandBufferSubmitInfo info = {
            sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
            commandBuffer: st(commands).commandBuffer,
            deviceMask: 1,
        };
        queue.commandSubmitInfos[index] = info;
    }
    foreach (index, buffer; epilogue)
    {
        VkCommandBufferSubmitInfo info = {
            sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
            commandBuffer: cast(VkCommandBuffer) buffer,
            deviceMask: 1,
        };
        queue.commandSubmitInfos[submitted.length + index] = info;
    }
    if (!growArray(queue.waitSubmitInfos, queue.waitSubmitCapacity, waitCount))
        return GpuError.outOfMemory;
    foreach (index, point; waits)
    {
        assert(point.semaphore);
        VkSemaphoreSubmitInfo info = {
            sType: VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
            semaphore: st(point.semaphore).semaphore,
            value: point.value,
            stageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
        };
        queue.waitSubmitInfos[index] = info;
    }
    foreach (index, ref info; extraWaits)
        queue.waitSubmitInfos[waits.length + index] = cast(VkSemaphoreSubmitInfo) info;
    VkSemaphoreSubmitInfo[4] signalInfos;
    if (extraSignals.length >= signalInfos.length)
        return GpuError.unsupported; // the completion point and at most three more
    VkSemaphoreSubmitInfo signalInfo = {
        sType: VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
        semaphore: completion.semaphore,
        value: desc.completion.value,
        stageMask: VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    };
    signalInfos[0] = signalInfo;
    foreach (index, ref info; extraSignals)
        signalInfos[1 + index] = cast(VkSemaphoreSubmitInfo) info;
    VkSubmitInfo2 submitInfo = {
        sType: VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
        waitSemaphoreInfoCount: cast(uint) waitCount,
        pWaitSemaphoreInfos: queue.waitSubmitInfos,
        commandBufferInfoCount: cast(uint) commandCount,
        pCommandBufferInfos: queue.commandSubmitInfos,
        signalSemaphoreInfoCount: cast(uint) (1 + extraSignals.length),
        pSignalSemaphoreInfos: signalInfos.ptr,
    };
    // P6: the injection hook stands in for the driver's answer.
    ++d.submits;
    const injected = d.injectLossAtSubmit && d.submits >= d.injectLossAtSubmit;
    if (injected && !d.injectLossAfterSubmit)
    {
        markLost(*d);
        return GpuError.deviceLost;
    }
    const GpuError error = lossAware(*d, vk.queueSubmit2(queue.queue, 1, &submitInfo, null), "vkQueueSubmit2");
    if (error != GpuError.none)
        return error;
    foreach (commands; submitted)
        st(commands).submitted = true;
    if (injected)
        markLost(*d); // P6: lost while the submission's work runs
    return GpuError.none;
}

/**
`wait_idle`. P6: returns `deviceLost` where the original asserts — and on a
lost device it still drains: it returns only once the device no longer runs
anything, so memory its work read may be freed after it. That makes it the
join of last resort. A real loss answers at once (the kernel has stopped the
context); an injected one waits for the work the real device still runs.

Only the driver's own answer establishes the drain: success, or
`VK_ERROR_DEVICE_LOST`. Any other failure of the wait (out of memory, say)
is returned as that error even on a device already lost, so a caller never
takes a failed wait for a drained device.
*/
GpuError waitIdle(Device* device)
{
    assert(device, "wait_idle called with a null device");
    auto d = st(device);
    VkResult result;
    if (d.injectWaitIdleFailures)
    {
        --d.injectWaitIdleFailures; // P6: the hook stands in for the driver's answer
        result = VK_ERROR_OUT_OF_HOST_MEMORY;
    }
    else
        result = vk.deviceWaitIdle(d.device);
    if (result != VK_SUCCESS && result != VK_ERROR_DEVICE_LOST)
        return errorFromVk(result, "vkDeviceWaitIdle");
    if (isLost(*d))
        return GpuError.deviceLost;
    return lossAware(*d, result, "vkDeviceWaitIdle");
}

/// `get_device_caps`.
ref const(DeviceCaps) getDeviceCaps(const(Device)* device)
{
    assert(device, "get_device_caps called with a null device");
    return st(device).caps;
}

/// `supports_texture_format` (L3611–L3648).
bool supportsTextureFormat(const(Device)* device, Format format, TextureUsage usage)
{
    auto d = st(device);
    assert(d && format < formatCount && hasValidTextureUsageBits(usage));
    const info = getTextureFormatInfo(format);
    if ((info.depth || info.stencil) && hasFlag(usage, TextureUsage.colorAttachment))
        return false;
    if (!info.depth && !info.stencil && hasFlag(usage, TextureUsage.depthStencilAttachment))
        return false;
    if (info.depth && info.stencil && (hasFlag(usage, TextureUsage.transferSource) || hasFlag(usage, TextureUsage.transferDestination)))
        return false;
    final switch (textureCompression(format))
    {
    case TextureCompression.none: break;
    case TextureCompression.etc2: if (!d.textureCompressionEtc2) return false; break;
    case TextureCompression.astc: if (!d.caps.textureCompressionAstc) return false; break;
    case TextureCompression.bc: if (!d.caps.textureCompressionBc) return false; break;
    }
    const VkFormatFeatureFlags2 available = d.formatFeatures[format];
    const VkFormatFeatureFlags2 required = requiredFormatFeatures(usage);
    return (available & required) == required;
}

// ---------------------------------------------------------------------------
// Recording (L3650–L4133)

/// `bind_pso`: bind graphics PSOs inside an active render pass; bind compute
/// PSOs outside render passes.
void bindPso(CommandBuffer* commands, const(PSO)* pso)
{
    assert(commands && pso);
    vk.cmdBindPipeline(st(commands).commandBuffer, st(pso).bindPoint, cast(VkPipeline) st(pso).pso);
}

/// `make_texture_copy_region` (L3656–L3698).
private VkDeviceMemoryImageCopyKHR makeTextureCopyRegion(ref const TextureState texture, ref const TextureCopyDesc copy,
    GpuRange memory)
{
    uint mipWidth = texture.width >> copy.mipLevel;
    uint mipHeight = texture.height >> copy.mipLevel;
    uint mipDepth = texture.depth >> copy.mipLevel;
    if (mipWidth == 0) mipWidth = 1;
    if (mipHeight == 0) mipHeight = 1;
    if (mipDepth == 0) mipDepth = 1;

    const uint width = copy.extent.x == 0 ? mipWidth - copy.offset.x : copy.extent.x;
    const formatInfo = getTextureFormatInfo(texture.format);
    const ulong rowPitch = copy.rowPitchBytes == 0
        ? divideUp(width, formatInfo.blockExtent.x) * formatInfo.bytesPerBlock : copy.rowPitchBytes;
    assert(copy.slicePitchBytes == 0 || rowPitch != 0, "slice pitch conversion requires a non-zero row pitch");
    VkDeviceMemoryImageCopyKHR region = {
        sType: VK_STRUCTURE_TYPE_DEVICE_MEMORY_IMAGE_COPY_KHR,
        addressFlags: addressFlags,
        addressRowLength: cast(uint)(copy.rowPitchBytes / formatInfo.bytesPerBlock * formatInfo.blockExtent.x),
        addressImageHeight: copy.slicePitchBytes == 0 ? 0u : cast(uint)(copy.slicePitchBytes / rowPitch * formatInfo.blockExtent.y),
        imageSubresource: VkImageSubresourceLayers(imageAspects(texture.format), copy.mipLevel, copy.baseSlice,
            copy.sliceCount == 0 ? texture.layerCount - copy.baseSlice : copy.sliceCount),
        imageLayout: VK_IMAGE_LAYOUT_GENERAL,
        imageOffset: VkOffset3D(cast(int) copy.offset.x, cast(int) copy.offset.y, cast(int) copy.offset.z),
        imageExtent: VkExtent3D(width,
            copy.extent.y == 0 ? mipHeight - copy.offset.y : copy.extent.y,
            copy.extent.z == 0 ? mipDepth - copy.offset.z : copy.extent.z),
    };
    region.addressRange.address = cast(VkDeviceAddress) memory.gpu;
    region.addressRange.size = memory.size;
    return region;
}

/// `buffer_texture_copy_region` (L3702–L3713): the classic-command form of a
/// texture copy region, for the validation twin.
private VkBufferImageCopy2 bufferTextureCopyRegion(ref const VkDeviceMemoryImageCopyKHR region, ulong offset)
{
    VkBufferImageCopy2 result = {
        sType: VK_STRUCTURE_TYPE_BUFFER_IMAGE_COPY_2,
        bufferOffset: offset,
        bufferRowLength: region.addressRowLength,
        bufferImageHeight: region.addressImageHeight,
        imageSubresource: region.imageSubresource,
        imageOffset: region.imageOffset,
        imageExtent: region.imageExtent,
    };
    return result;
}

/// `bind_indices` (L3715–L3734).
private void bindIndices(CommandBufferState* commands, GpuRange indices, IndexType type)
{
    if (commands.state.bufferMap)
    {
        ulong offset;
        const VkBuffer buffer = commands.state.bufferMap.resolve(indices, offset);
        vk.cmdBindIndexBuffer2(commands.commandBuffer, cast(VkBuffer) buffer, offset, indices.size, cast(VkIndexType) type);
        return;
    }
    VkBindIndexBuffer3InfoKHR info = {
        sType: VK_STRUCTURE_TYPE_BIND_INDEX_BUFFER_3_INFO_KHR,
        addressFlags: addressFlags,
        indexType: cast(VkIndexType) type,
    };
    info.addressRange.address = cast(VkDeviceAddress) indices.gpu;
    info.addressRange.size = indices.size;
    commands.state.fn.cmdBindIndexBuffer3KHR(commands.commandBuffer, &info);
}

/// `emit_root_pointer` (L3736–L3745): one `vkCmdPushDataEXT` of the eight
/// address bytes.
private void emitRootPointer(CommandBufferState* commands, const(void)* root)
{
    if (!root) return;
    assert((cast(size_t) root & 15u) == 0);
    if (commands.state.emulation)
        return pushEmulatedRoot(commands.state, commands.commandBuffer, root);
    VkPushDataInfoEXT info = { sType: VK_STRUCTURE_TYPE_PUSH_DATA_INFO_EXT };
    info.data.address = &root;
    info.data.size = root.sizeof;
    commands.state.fn.cmdPushDataEXT(commands.commandBuffer, &info);
}

/// `set_texture_descriptor_heap`.
void setTextureDescriptorHeap(CommandBuffer* commands, TextureDescriptorHeap* heap)
{
    auto c = st(commands);
    assert(c && heap && c.state == st(heap).state);
    if (c.state.emulation)
        return pushEmulatedHeapBase(c.state, c.commandBuffer, false, st(heap).base);
    const properties = &c.state.heapProperties;
    VkBindHeapInfoEXT bindInfo;
    makeHeapBindInfo(gpuRange(st(heap).storage),
        properties.imageDescriptorAlignment > properties.bufferDescriptorAlignment
            ? properties.imageDescriptorAlignment : properties.bufferDescriptorAlignment,
        properties.minResourceHeapReservedRange, bindInfo);
    c.state.fn.cmdBindResourceHeapEXT(c.commandBuffer, &bindInfo);
}

/// `set_sampler_descriptor_heap`.
void setSamplerDescriptorHeap(CommandBuffer* commands, SamplerDescriptorHeap* heap)
{
    auto c = st(commands);
    assert(c && heap && c.state == st(heap).state);
    if (c.state.emulation)
        return pushEmulatedHeapBase(c.state, c.commandBuffer, true, st(heap).base);
    const properties = &c.state.heapProperties;
    VkBindHeapInfoEXT bindInfo;
    makeHeapBindInfo(gpuRange(st(heap).storage), properties.samplerDescriptorAlignment,
        properties.minSamplerHeapReservedRange, bindInfo);
    c.state.fn.cmdBindSamplerHeapEXT(c.commandBuffer, &bindInfo);
}

/// `set_viewport`: `beginRenderPass` resets a full render-area viewport and
/// scissor and disables depth/stencil; these commands override those defaults
/// until the next pass.
void setViewport(CommandBuffer* commands, in Viewport viewport)
{
    assert(commands);
    VkViewport vkViewport = VkViewport(viewport.x, viewport.y, viewport.width, viewport.height,
        viewport.minDepth, viewport.maxDepth);
    vk.cmdSetViewportWithCount(st(commands).commandBuffer, 1, &vkViewport);
}

/// `set_scissor`.
void setScissor(CommandBuffer* commands, in Scissor scissor)
{
    assert(commands);
    VkRect2D vkScissor = VkRect2D(VkOffset2D(scissor.x, scissor.y), VkExtent2D(scissor.width, scissor.height));
    vk.cmdSetScissorWithCount(st(commands).commandBuffer, 1, &vkScissor);
}

/// `set_depth_stencil` (L3796–L3820).
void setDepthStencil(CommandBuffer* commands, in DepthStencilState state)
{
    assert(commands);
    auto cb = st(commands).commandBuffer;
    vk.cmdSetDepthTestEnable(cb, state.depthTest);
    if (state.depthTest)
    {
        vk.cmdSetDepthWriteEnable(cb, state.depthWrite);
        vk.cmdSetDepthCompareOp(cb, cast(VkCompareOp) state.depthCompare);
    }
    vk.cmdSetStencilTestEnable(cb, state.stencilTest);
    if (!state.stencilTest)
        return;
    vk.cmdSetStencilOp(cb, VK_STENCIL_FACE_FRONT_BIT, cast(VkStencilOp) state.front.fail,
        cast(VkStencilOp) state.front.pass, cast(VkStencilOp) state.front.depthFail, cast(VkCompareOp) state.front.compare);
    vk.cmdSetStencilOp(cb, VK_STENCIL_FACE_BACK_BIT, cast(VkStencilOp) state.back.fail,
        cast(VkStencilOp) state.back.pass, cast(VkStencilOp) state.back.depthFail, cast(VkCompareOp) state.back.compare);
    vk.cmdSetStencilCompareMask(cb, VK_STENCIL_FACE_FRONT_AND_BACK, state.stencilReadMask);
    vk.cmdSetStencilWriteMask(cb, VK_STENCIL_FACE_FRONT_AND_BACK, state.stencilWriteMask);
    vk.cmdSetStencilReference(cb, VK_STENCIL_FACE_FRONT_BIT, state.front.reference);
    vk.cmdSetStencilReference(cb, VK_STENCIL_FACE_BACK_BIT, state.back.reference);
}

/**
`begin_render_pass` (L3822–L3889). Every render pass starts with no graphics
PSO; bind one inside the pass before drawing, including every resumed
segment. Each segment needs matching attachments, load/store operations and
clear values. Submit the complete suspend/resume chain in order in one batch;
no action or synchronization commands may occur between segments.
*/
void beginRenderPass(CommandBuffer* commands, in RenderingDesc desc, RenderingFlags flags = RenderingFlags.none)
{
    auto c = st(commands);
    assert(c && desc.colors.length <= maxColorAttachments);
    const(RenderViewState)* areaView = desc.colors.length ? st(desc.colors[0].renderView)
        : (desc.depth.renderView ? st(desc.depth.renderView) : st(desc.stencil.renderView));
    assert(areaView, "begin_render_pass requires an attachment to determine the render area");

    VkRenderingAttachmentInfo[maxColorAttachments] colorAttachments;
    foreach (index, ref attachment; desc.colors)
    {
        assert(attachment.renderView);
        VkRenderingAttachmentInfo info = {
            sType: VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            imageView: cast(VkImageView) st(attachment.renderView).view,
            imageLayout: VK_IMAGE_LAYOUT_GENERAL,
            loadOp: cast(VkAttachmentLoadOp) attachment.load,
            storeOp: cast(VkAttachmentStoreOp) attachment.store,
        };
        info.clearValue.color.float32 = [attachment.clear.x, attachment.clear.y, attachment.clear.z, attachment.clear.w];
        colorAttachments[index] = info;
    }
    VkRenderingAttachmentInfo depthAttachment = {
        sType: VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
        imageView: desc.depth.renderView ? cast(VkImageView) st(desc.depth.renderView).view : null,
        imageLayout: VK_IMAGE_LAYOUT_GENERAL,
        loadOp: cast(VkAttachmentLoadOp) desc.depth.load,
        storeOp: cast(VkAttachmentStoreOp) desc.depth.store,
    };
    depthAttachment.clearValue.depthStencil.depth = desc.depth.clear;
    VkRenderingAttachmentInfo stencilAttachment = {
        sType: VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
        imageView: desc.stencil.renderView ? cast(VkImageView) st(desc.stencil.renderView).view : null,
        imageLayout: VK_IMAGE_LAYOUT_GENERAL,
        loadOp: cast(VkAttachmentLoadOp) desc.stencil.load,
        storeOp: cast(VkAttachmentStoreOp) desc.stencil.store,
    };
    stencilAttachment.clearValue.depthStencil.stencil = desc.stencil.clear;
    VkRenderingInfo renderingInfo = {
        sType: VK_STRUCTURE_TYPE_RENDERING_INFO,
        flags: cast(VkRenderingFlags) flags,
        renderArea: VkRect2D(VkOffset2D(0, 0), VkExtent2D(areaView.width, areaView.height)),
        layerCount: 1,
        colorAttachmentCount: cast(uint) desc.colors.length,
        pColorAttachments: colorAttachments.ptr,
        pDepthAttachment: desc.depth.renderView ? &depthAttachment : null,
        pStencilAttachment: desc.stencil.renderView ? &stencilAttachment : null,
    };
    vk.cmdBeginRendering(c.commandBuffer, &renderingInfo);

    setViewport(commands, Viewport(width: cast(float) areaView.width, height: cast(float) areaView.height));
    setScissor(commands, Scissor(width: areaView.width, height: areaView.height));
    setDepthStencil(commands, DepthStencilState.init);
}

/// `end_render_pass`.
void endRenderPass(CommandBuffer* commands)
{
    assert(commands);
    vk.cmdEndRendering(st(commands).commandBuffer);
}

/**
`draw`. `root` uses the shared constant-buffer layout and a 16-byte-aligned
GPU address, or `null` for rootless shaders. Retain its storage through GPU
completion. Finish CPU writes before submission; wait for prior GPU users
before overwriting. Storage is application-owned; these commands do not copy
root bytes or allocate memory.
*/
void draw(CommandBuffer* commands, const(void)* root, uint vertexCount, uint instanceCount = 1,
    uint firstVertex = 0, uint firstInstance = 0)
{
    assert(commands);
    emitRootPointer(st(commands), root);
    vk.cmdDraw(st(commands).commandBuffer, vertexCount, instanceCount, firstVertex, firstInstance);
}

/// `draw_indexed`.
void drawIndexed(CommandBuffer* commands, const(void)* root, GpuRange indices, IndexType type, uint indexCount,
    uint instanceCount = 1, uint firstIndex = 0, int vertexOffset = 0, uint firstInstance = 0)
{
    auto c = st(commands);
    assert(c && c.state);
    emitRootPointer(c, root);
    bindIndices(c, indices, type);
    vk.cmdDrawIndexed(c.commandBuffer, indexCount, instanceCount, firstIndex, vertexOffset, firstInstance);
}

/// `draw_indirect`.
void drawIndirect(CommandBuffer* commands, const(void)* root, GpuRange arguments, uint drawCount = 1, uint stride = 0)
{
    auto c = st(commands);
    assert(c && c.state);
    emitRootPointer(c, root);
    if (c.state.bufferMap)
    {
        ulong offset;
        const VkBuffer buffer = c.state.bufferMap.resolve(arguments, offset);
        vk.cmdDrawIndirect(c.commandBuffer, cast(VkBuffer) buffer, offset, drawCount,
            stride == 0 ? VkDrawIndirectCommand.sizeof : stride);
        return;
    }
    VkDrawIndirect2InfoKHR info = {
        sType: VK_STRUCTURE_TYPE_DRAW_INDIRECT_2_INFO_KHR,
        addressFlags: addressFlags,
        drawCount: drawCount,
    };
    info.addressRange.address = cast(VkDeviceAddress) arguments.gpu;
    info.addressRange.size = arguments.size;
    info.addressRange.stride = stride == 0 ? VkDrawIndirectCommand.sizeof : stride;
    c.state.fn.cmdDrawIndirect2KHR(c.commandBuffer, &info);
}

/// `draw_indexed_indirect`.
void drawIndexedIndirect(CommandBuffer* commands, const(void)* root, GpuRange indices, IndexType type,
    GpuRange arguments, uint drawCount = 1, uint stride = 0)
{
    auto c = st(commands);
    assert(c && c.state);
    emitRootPointer(c, root);
    bindIndices(c, indices, type);
    if (c.state.bufferMap)
    {
        ulong offset;
        const VkBuffer buffer = c.state.bufferMap.resolve(arguments, offset);
        vk.cmdDrawIndexedIndirect(c.commandBuffer, cast(VkBuffer) buffer, offset, drawCount,
            stride == 0 ? VkDrawIndexedIndirectCommand.sizeof : stride);
        return;
    }
    VkDrawIndirect2InfoKHR info = {
        sType: VK_STRUCTURE_TYPE_DRAW_INDIRECT_2_INFO_KHR,
        addressFlags: addressFlags,
        drawCount: drawCount,
    };
    info.addressRange.address = cast(VkDeviceAddress) arguments.gpu;
    info.addressRange.size = arguments.size;
    info.addressRange.stride = stride == 0 ? VkDrawIndexedIndirectCommand.sizeof : stride;
    c.state.fn.cmdDrawIndexedIndirect2KHR(c.commandBuffer, &info);
}

/// `dispatch`.
void dispatch(CommandBuffer* commands, const(void)* root, Uint32x3 groupCount)
{
    assert(commands);
    emitRootPointer(st(commands), root);
    vk.cmdDispatch(st(commands).commandBuffer, groupCount.x, groupCount.y, groupCount.z);
}

/// `dispatch_indirect`.
void dispatchIndirect(CommandBuffer* commands, const(void)* root, GpuRange arguments)
{
    auto c = st(commands);
    assert(c && c.state);
    emitRootPointer(c, root);
    if (c.state.bufferMap)
    {
        ulong offset;
        const VkBuffer buffer = c.state.bufferMap.resolve(arguments, offset);
        vk.cmdDispatchIndirect(c.commandBuffer, cast(VkBuffer) buffer, offset);
        return;
    }
    VkDispatchIndirect2InfoKHR info = {
        sType: VK_STRUCTURE_TYPE_DISPATCH_INDIRECT_2_INFO_KHR,
        addressFlags: addressFlags,
    };
    info.addressRange.address = cast(VkDeviceAddress) arguments.gpu;
    info.addressRange.size = arguments.size;
    c.state.fn.cmdDispatchIndirect2KHR(c.commandBuffer, &info);
}

/// `copy_memory` (L4025–L4069). Command GPU ranges must
/// lie within one GPU heap.
void copyMemory(CommandBuffer* commands, GpuRange source, GpuRange destination)
{
    auto c = st(commands);
    assert(c && c.state);
    if (c.state.bufferMap)
    {
        ulong sourceOffset, destinationOffset;
        const VkBuffer sourceBuffer = c.state.bufferMap.resolve(source, sourceOffset);
        const VkBuffer destinationBuffer = c.state.bufferMap.resolve(destination, destinationOffset);
        VkBufferCopy2 bufferRegion = {
            sType: VK_STRUCTURE_TYPE_BUFFER_COPY_2,
            srcOffset: sourceOffset,
            dstOffset: destinationOffset,
            size: source.size,
        };
        VkCopyBufferInfo2 bufferInfo = {
            sType: VK_STRUCTURE_TYPE_COPY_BUFFER_INFO_2,
            srcBuffer: cast(VkBuffer) sourceBuffer,
            dstBuffer: cast(VkBuffer) destinationBuffer,
            regionCount: 1,
            pRegions: &bufferRegion,
        };
        vk.cmdCopyBuffer2(c.commandBuffer, &bufferInfo);
        return;
    }
    VkDeviceMemoryCopyKHR region = {
        sType: VK_STRUCTURE_TYPE_DEVICE_MEMORY_COPY_KHR,
        srcFlags: addressFlags,
        dstFlags: addressFlags,
    };
    region.srcRange.address = cast(VkDeviceAddress) source.gpu;
    region.srcRange.size = source.size;
    region.dstRange.address = cast(VkDeviceAddress) destination.gpu;
    region.dstRange.size = destination.size;
    VkCopyDeviceMemoryInfoKHR info = {
        sType: VK_STRUCTURE_TYPE_COPY_DEVICE_MEMORY_INFO_KHR,
        regionCount: 1,
        pRegions: &region,
    };
    c.state.fn.cmdCopyMemoryKHR(c.commandBuffer, &info);
}

/// `copy_memory_to_texture`. Depth/stencil copies require a general queue.
void copyMemoryToTexture(CommandBuffer* commands, GpuRange source, Texture* destination,
    in TextureCopyDesc copy = TextureCopyDesc.init)
{
    auto c = st(commands);
    assert(c && c.state && destination);
    auto region = makeTextureCopyRegion(*st(destination), copy, source);
    if (c.state.bufferMap)
    {
        ulong offset;
        const VkBuffer buffer = c.state.bufferMap.resolve(source, offset);
        auto bufferRegion = bufferTextureCopyRegion(region, offset);
        VkCopyBufferToImageInfo2 bufferInfo = {
            sType: VK_STRUCTURE_TYPE_COPY_BUFFER_TO_IMAGE_INFO_2,
            srcBuffer: cast(VkBuffer) buffer,
            dstImage: st(destination).image,
            dstImageLayout: VK_IMAGE_LAYOUT_GENERAL,
            regionCount: 1,
            pRegions: &bufferRegion,
        };
        vk.cmdCopyBufferToImage2(c.commandBuffer, &bufferInfo);
        return;
    }
    VkCopyDeviceMemoryImageInfoKHR info = {
        sType: VK_STRUCTURE_TYPE_COPY_DEVICE_MEMORY_IMAGE_INFO_KHR,
        image: st(destination).image,
        regionCount: 1,
        pRegions: &region,
    };
    c.state.fn.cmdCopyMemoryToImageKHR(c.commandBuffer, &info);
}

/// `copy_texture_to_memory`.
void copyTextureToMemory(CommandBuffer* commands, Texture* source, GpuRange destination,
    in TextureCopyDesc copy = TextureCopyDesc.init)
{
    auto c = st(commands);
    assert(c && c.state && source);
    auto region = makeTextureCopyRegion(*st(source), copy, destination);
    if (c.state.bufferMap)
    {
        ulong offset;
        const VkBuffer buffer = c.state.bufferMap.resolve(destination, offset);
        auto bufferRegion = bufferTextureCopyRegion(region, offset);
        VkCopyImageToBufferInfo2 bufferInfo = {
            sType: VK_STRUCTURE_TYPE_COPY_IMAGE_TO_BUFFER_INFO_2,
            srcImage: st(source).image,
            srcImageLayout: VK_IMAGE_LAYOUT_GENERAL,
            dstBuffer: cast(VkBuffer) buffer,
            regionCount: 1,
            pRegions: &bufferRegion,
        };
        vk.cmdCopyImageToBuffer2(c.commandBuffer, &bufferInfo);
        return;
    }
    VkCopyDeviceMemoryImageInfoKHR info = {
        sType: VK_STRUCTURE_TYPE_COPY_DEVICE_MEMORY_IMAGE_INFO_KHR,
        image: st(source).image,
        regionCount: 1,
        pRegions: &region,
    };
    c.state.fn.cmdCopyImageToMemoryKHR(c.commandBuffer, &info);
}

/// `barrier` / `record_barrier` (L1401–L1416, L4129–L4133): exactly one
/// `VkMemoryBarrier2`.
void barrier(CommandBuffer* commands, Stage before, Access beforeAccess, Stage after, Access afterAccess)
{
    assert(commands);
    VkMemoryBarrier2 memoryBarrier = {
        sType: VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
        srcStageMask: toVk(before),
        srcAccessMask: toVk(beforeAccess),
        dstStageMask: toVk(after),
        dstAccessMask: toVk(afterAccess),
    };
    const state = st(commands).state;
    if (!state.descriptorHeap)
    {
        // P4a: heap reads have no access bit without the extension; host
        // descriptor writes need no GPU-side dependency.
        enum VkAccessFlags2 heapReads = VK_ACCESS_2_SAMPLER_HEAP_READ_BIT_EXT | VK_ACCESS_2_RESOURCE_HEAP_READ_BIT_EXT;
        memoryBarrier.srcAccessMask &= ~heapReads;
        memoryBarrier.dstAccessMask &= ~heapReads;
    }
    if (!state.meshShader)
    {
        enum VkPipelineStageFlags2 meshStages = VK_PIPELINE_STAGE_2_TASK_SHADER_BIT_EXT | VK_PIPELINE_STAGE_2_MESH_SHADER_BIT_EXT;
        memoryBarrier.srcStageMask &= ~meshStages;
        memoryBarrier.dstStageMask &= ~meshStages;
    }
    VkDependencyInfo dependency = {
        sType: VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
        memoryBarrierCount: 1,
        pMemoryBarriers: &memoryBarrier,
    };
    vk.cmdPipelineBarrier2(st(commands).commandBuffer, &dependency);
}
