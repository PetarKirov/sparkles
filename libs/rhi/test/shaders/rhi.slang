// What a Slang module for descriptor heaps declares (docs/specs/rhi/pipelines.md,
// RHP2): its root, which the library maps to the address a draw or a dispatch
// pushes, and textures and samplers by their slots.
#pragma once

#define ROOT(type) [[vk::binding(0, 0)]] ConstantBuffer<type> root

[ForceInline]
T textureAt<T : IOpaqueDescriptor>(uint slot)
{
    return getDescriptorFromHandle(DescriptorHandle<T>(uint2(slot, 0)));
}

[ForceInline]
SamplerState samplerAt(uint slot)
{
    return getDescriptorFromHandle(DescriptorHandle<SamplerState>(uint2(slot, 0)));
}
