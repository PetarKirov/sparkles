/**
The commands and objects of the later stages of slice R2, declared with their
whole shape and no body: a creation returns null, a write or a read says
`unsupported`, and a command poisons its buffer with `unsupported`, so a program
that reaches one learns it at `endCommands`.
*/
module sparkles.rhi.vulkan.later;

import std.typecons : Nullable;

import sparkles.rhi.stages : Stage;
import sparkles.rhi.types;
import sparkles.rhi.vulkan.commands : poison;
import sparkles.rhi.vulkan.state : enter, lostNull, refused, st;

package(sparkles.rhi) @system nothrow @nogc:

private enum string why = " is not implemented yet";

/// Creations: null, with a diagnostic. A view's texture is in use meanwhile
/// (RHQ16), which the body to come needs too.
RenderView* createRenderView(Texture* texture, ref const RenderViewDesc)
{
    if (texture is null)
        return null;
    auto state = st(texture);
    auto d = state.device;
    const inside = enter(*d, state.uses);
    if (inside.lost)
        return lostNull!RenderView(*d, "createRenderView");
    return refuse!RenderView(cast(Device*) d, "createRenderView");
}

/// ditto
TextureDescriptorHeap* createTextureDescriptorHeap(Device* d, uint) => refuse!TextureDescriptorHeap(d, "createTextureDescriptorHeap");

/// ditto
SamplerDescriptorHeap* createSamplerDescriptorHeap(Device* d, uint) => refuse!SamplerDescriptorHeap(d, "createSamplerDescriptorHeap");

/// ditto
Pso* createRasterPso(Device* d, ref const RasterPsoDesc) => refuse!Pso(d, "createRasterPso");

/// ditto
Pso* createComputePso(Device* d, ref const ComputePsoDesc) => refuse!Pso(d, "createComputePso");

/// ditto
DepthStencilState* createDepthStencilState(Device* d, ref const DepthStencilDesc)
    => refuse!DepthStencilState(d, "createDepthStencilState");

private T* refuse(T)(Device* device, string name)
{
    if (device is null)
        return null;
    return refused!T(*st(device), name, GpuError.unsupported, "not implemented yet");
}

/// Destructions of what was never made.
void destroyNothing(T)(T* object)
in (object is null, "no such object can have been made")
{
}

/// Operations on slots and timestamps.
GpuError unsupported() => GpuError.unsupported;

/// ditto
Nullable!ulong noTimestamp() => Nullable!ulong.init;

/// A command.
void command(string name)(CommandBuffer* commands) => poison(commands, GpuError.unsupported, name ~ why);
