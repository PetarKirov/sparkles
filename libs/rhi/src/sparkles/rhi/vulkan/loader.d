/**
The Vulkan commands the backend calls, as tables of function pointers.

Nothing links a `vk*` symbol (`sparkles.vulkan.vulkan_c`). Each device owns its
instance's and its own commands, so no two devices share a table. A table is a
list of names: a command is added by adding a string.
*/
module sparkles.rhi.vulkan.loader;

import sparkles.vulkan.vulkan_c;

/// `"CmdDraw"` to `"cmdDraw"`.
package(sparkles.rhi) string fieldName(string s) @safe pure nothrow
    => cast(char)(s[0] + 32) ~ s[1 .. $];

package(sparkles.rhi) @system nothrow @nogc:

/// A table with a field for each of `names`, and for each of `optional`, which
/// is null where the driver has none.
struct Commands(string[] names, string[] optional = null)
{
    static foreach (name; names ~ optional)
        mixin("PFN_vk" ~ name ~ " " ~ fieldName(name) ~ ";");

    /// Fills the table from `resolve`; the first name it lacks, or null.
    string load(scope void* delegate(const(char)* name) nothrow @nogc resolve)
    {
        static foreach (i, name; names ~ optional)
        {{
            alias field = __traits(getMember, this, fieldName(name));
            field = cast(typeof(field)) resolve("vk" ~ name);
            if (field is null && i < names.length)
                return "vk" ~ name;
        }}
        return null;
    }
}

/// Commands called before there is an instance.
alias GlobalCommands = Commands!([
    "EnumerateInstanceVersion", "EnumerateInstanceExtensionProperties",
    "EnumerateInstanceLayerProperties", "CreateInstance",
]);

/// Commands of an instance.
alias InstanceCommands = Commands!([
    "DestroyInstance", "EnumeratePhysicalDevices", "GetPhysicalDeviceProperties2",
    "GetPhysicalDeviceFeatures2", "GetPhysicalDeviceMemoryProperties",
    "GetPhysicalDeviceQueueFamilyProperties", "GetPhysicalDeviceFormatProperties2",
    "GetPhysicalDeviceImageFormatProperties2", "EnumerateDeviceExtensionProperties",
    "CreateDevice", "GetDeviceProcAddr",
]);

/// Commands of a device: the core's, and those of `VK_EXT_descriptor_heap` and
/// `VK_KHR_device_address_commands`.
enum string[] deviceCommandNames = [
    "DestroyDevice", "GetDeviceQueue", "DeviceWaitIdle", "QueueSubmit2",
    "CreateBuffer", "DestroyBuffer", "GetBufferMemoryRequirements",
    "GetDeviceBufferMemoryRequirements", "GetDeviceImageMemoryRequirements",
    "AllocateMemory", "FreeMemory", "BindBufferMemory", "BindImageMemory",
    "MapMemory", "GetBufferDeviceAddress", "CreateImage", "DestroyImage",
    "CreateSemaphore", "DestroySemaphore", "GetSemaphoreCounterValue", "WaitSemaphores",
    "CreateCommandPool", "DestroyCommandPool", "ResetCommandPool",
    "AllocateCommandBuffers", "BeginCommandBuffer", "EndCommandBuffer",
    "CmdPipelineBarrier2", "CmdCopyMemoryKHR",
    "WriteResourceDescriptorsEXT", "WriteSamplerDescriptorsEXT", "CmdBindResourceHeapEXT", "CmdBindSamplerHeapEXT",
    "CreateImageView", "DestroyImageView",
    "CreateComputePipelines", "CreateGraphicsPipelines", "DestroyPipeline",
    "CmdCopyMemoryToImageKHR", "CmdCopyImageToMemoryKHR", "CmdCopyImage2", "CmdBlitImage2",
    "CmdBeginRendering", "CmdEndRendering", "CmdBindPipeline", "CmdPushDataEXT",
    "CmdSetViewportWithCount", "CmdSetScissorWithCount", "CmdSetBlendConstants",
    "CmdSetDepthTestEnable", "CmdSetDepthWriteEnable", "CmdSetDepthCompareOp", "CmdSetStencilTestEnable",
    "CmdSetStencilOp", "CmdSetStencilCompareMask", "CmdSetStencilWriteMask", "CmdSetStencilReference",
    "CmdDraw", "CmdDrawIndexed", "CmdBindIndexBuffer3KHR", "CmdDrawIndirect2KHR", "CmdDrawIndexedIndirect2KHR",
    "CmdDispatch", "CmdDispatchIndirect2KHR",
    "CreateQueryPool", "DestroyQueryPool", "ResetQueryPool", "GetQueryPoolResults", "CmdWriteTimestamp2",
];

/// ditto
alias DeviceCommands = Commands!(deviceCommandNames, ["CmdDrawMeshTasksEXT"]);
