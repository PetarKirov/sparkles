/**
The Vulkan entry points the backend calls, generated from name lists.

The C++ backend links `libvulkan` and calls core commands by their exported
names (`vkCmdDraw(…)`): the loader's trampolines, reached through the PLT. Its
extension commands go through `vkGetDeviceProcAddr` into
`Device::fn` (`detail::DeviceFunctions`, `NoGraphicsAPI.cpp` L495–L512).

The port keeps that split exactly. `sparkles:vulkan` compiles `vulkan.h` with
`VK_NO_PROTOTYPES`, so nothing is linked by name; instead $(LREF vk), a
process-wide table, is filled once with `dlsym` from the same `libvulkan.so.1`
— the very trampolines the C++ build's PLT entries resolve to. The extension
commands are a per-device $(LREF DeviceFunctions), loaded as the original
loads them. Each table is a list of names; the fields come from a `mixin`, so
adding a command is adding a string.
*/
module nga.vulkan.commands;

import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_NOW;

import sparkles.vulkan.vulkan_c;

/// `"CmdDraw"` → `"cmdDraw"`.
private string lowerFirst(string s) @safe pure nothrow
    => s.length == 0 ? s : (s[0] >= 'A' && s[0] <= 'Z' ? cast(char)(s[0] + 32) : s[0]) ~ s[1 .. $];

/// Declares `PFN_vkX x;` for each name.
mixin template Commands(string[] names)
{
    static foreach (name; names)
        mixin("PFN_vk" ~ name ~ " " ~ lowerFirst(name) ~ ";");
}

/// Every core command the backend calls: what the C++ backend names directly.
enum string[] loaderCommandNames = [
    // Global and instance level.
    "GetInstanceProcAddr", "EnumerateInstanceVersion", "EnumerateInstanceExtensionProperties",
    "EnumerateInstanceLayerProperties", "CreateInstance", "DestroyInstance",
    "EnumeratePhysicalDevices", "GetPhysicalDeviceProperties", "GetPhysicalDeviceProperties2",
    "GetPhysicalDeviceFeatures2", "GetPhysicalDeviceMemoryProperties",
    "GetPhysicalDeviceQueueFamilyProperties", "GetPhysicalDeviceFormatProperties2",
    "GetPhysicalDeviceImageFormatProperties2", "EnumerateDeviceExtensionProperties",
    "CreateDevice", "GetDeviceProcAddr",
    // Device level.
    "DestroyDevice", "GetDeviceQueue", "DeviceWaitIdle", "QueueSubmit2",
    "CreateBuffer", "DestroyBuffer", "GetBufferMemoryRequirements",
    "GetDeviceBufferMemoryRequirements", "GetDeviceImageMemoryRequirements",
    "AllocateMemory", "FreeMemory", "BindBufferMemory", "BindImageMemory",
    "MapMemory", "UnmapMemory", "GetBufferDeviceAddress",
    "CreateImage", "DestroyImage", "CreateImageView", "DestroyImageView",
    "CreateSemaphore", "DestroySemaphore", "GetSemaphoreCounterValue", "WaitSemaphores",
    "CreateGraphicsPipelines", "CreateComputePipelines", "DestroyPipeline",
    "CreateCommandPool", "DestroyCommandPool", "ResetCommandPool",
    "AllocateCommandBuffers", "FreeCommandBuffers", "BeginCommandBuffer", "EndCommandBuffer",
    "CreateQueryPool", "DestroyQueryPool", "ResetQueryPool", "GetQueryPoolResults",
    // Recording.
    "CmdPipelineBarrier2", "CmdWriteTimestamp2", "CmdBindPipeline",
    "CmdSetViewportWithCount", "CmdSetScissorWithCount", "CmdSetDepthTestEnable",
    "CmdSetDepthWriteEnable", "CmdSetDepthCompareOp", "CmdSetStencilTestEnable",
    "CmdSetStencilOp", "CmdSetStencilCompareMask", "CmdSetStencilWriteMask",
    "CmdSetStencilReference", "CmdBeginRendering", "CmdEndRendering",
    "CmdDraw", "CmdDrawIndexed", "CmdDispatch",
    // The validation twin's classic buffer commands (`NGA_CLASSIC_COMMANDS=1`),
    // what the original's `BufferAddressMap` fallback calls.
    "CmdBindIndexBuffer2", "CmdDrawIndirect", "CmdDrawIndexedIndirect", "CmdDispatchIndirect",
    "CmdCopyBuffer2", "CmdCopyBufferToImage2", "CmdCopyImageToBuffer2",
    // P3's scenarios: split barriers through events.
    "CreateEvent", "DestroyEvent", "CmdSetEvent2", "CmdWaitEvents2", "CmdResetEvent2",
    // P4a's heap emulation: one global descriptor set, a pipeline layout and
    // push constants instead of `VK_EXT_descriptor_heap`.
    "CreateDescriptorSetLayout", "DestroyDescriptorSetLayout", "CreatePipelineLayout",
    "DestroyPipelineLayout", "CreateDescriptorPool", "DestroyDescriptorPool",
    "AllocateDescriptorSets", "UpdateDescriptorSets", "CreateSampler", "DestroySampler",
    "CmdBindDescriptorSets", "CmdPushConstants", "GetDescriptorSetLayoutSupport",
];

/// The extension commands of `detail::DeviceFunctions`, minus the mesh and
/// buffer-command ones P1 leaves out, in two groups: `VK_EXT_descriptor_heap`
/// and `VK_KHR_device_address_commands`. P1 requires both; P4a's heap
/// emulation (`NGA_HEAP_EMULATION=1`) loads each group only when its
/// extension was enabled.
enum string[] heapCommandNames = [
    "WriteSamplerDescriptorsEXT", "WriteResourceDescriptorsEXT",
    "CmdBindSamplerHeapEXT", "CmdBindResourceHeapEXT", "CmdPushDataEXT",
];
/// ditto
enum string[] addressCommandNames = [
    "CmdBindIndexBuffer3KHR", "CmdDrawIndirect2KHR", "CmdDrawIndexedIndirect2KHR",
    "CmdDispatchIndirect2KHR", "CmdCopyMemoryKHR", "CmdCopyMemoryToImageKHR",
    "CmdCopyImageToMemoryKHR",
];
/// ditto
enum string[] deviceCommandNames = heapCommandNames ~ addressCommandNames;

/// The loader's exported entry points.
struct LoaderCommands
{
    mixin Commands!loaderCommandNames;
}

/// `detail::DeviceFunctions`.
struct DeviceFunctions
{
    mixin Commands!deviceCommandNames;

    /// Loads the commands of each enabled group through
    /// `vkGetDeviceProcAddr`; the first missing name, or `null` when all
    /// resolved.
    const(char)* load(VkDevice device, bool heap = true, bool address = true) @system nothrow @nogc
    {
        if (heap)
            if (auto missing = loadGroup!heapCommandNames(device))
                return missing;
        if (address)
            if (auto missing = loadGroup!addressCommandNames(device))
                return missing;
        return null;
    }

    private const(char)* loadGroup(string[] names)(VkDevice device) @system nothrow @nogc
    {
        static foreach (name; names)
        {
            mixin(lowerFirst(name)) = cast(typeof(mixin(lowerFirst(name))))
                vk.getDeviceProcAddr(device, ("vk" ~ name ~ "\0").ptr);
            if (mixin(lowerFirst(name)) is null)
                return ("vk" ~ name ~ "\0").ptr;
        }
        return null;
    }
}

/// The loader table. Read-only after $(LREF loadVulkanLoader) fills it.
__gshared LoaderCommands vk;
private __gshared bool loaded;

/**
Opens `libvulkan.so.1` (the soname `sparkles.vulkan.loader` tries first) and
resolves every name in $(LREF loaderCommandNames). Idempotent. `false` when the
loader or one of its exports is missing — the D equivalent of the C++ binary
failing to link or load.

On macOS (P4a) the binary links the Khronos loader by its absolute store path
(`libs "vulkan"`), so the process image already exports the commands and a
bare `dlopen("libvulkan.1.dylib")` would miss it; the image is searched first,
as `sparkles.vulkan.loader` does.
*/
bool loadVulkanLoader() @system nothrow @nogc
{
    if (loaded)
        return true;
    void* library = null;
    version (OSX)
    {
        library = dlopen(null, RTLD_NOW);
        if (library !is null && dlsym(library, "vkCreateInstance") is null)
            library = null;
        if (library is null)
            library = dlopen("libvulkan.1.dylib", RTLD_NOW);
    }
    else
    {
        library = dlopen("libvulkan.so.1", RTLD_NOW);
        if (library is null)
            library = dlopen("libvulkan.so", RTLD_NOW);
    }
    if (library is null)
        return false;
    static foreach (name; loaderCommandNames)
    {
        mixin("vk." ~ lowerFirst(name)) = cast(typeof(mixin("vk." ~ lowerFirst(name))))
            dlsym(library, ("vk" ~ name ~ "\0").ptr);
        if (mixin("vk." ~ lowerFirst(name)) is null)
            return false;
    }
    loaded = true;
    return true;
}
