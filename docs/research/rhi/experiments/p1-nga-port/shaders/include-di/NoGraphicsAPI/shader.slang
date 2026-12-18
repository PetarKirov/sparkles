#pragma once

// P4a: NoGraphicsAPI's shader header for the descriptor-indexing binding model
// (the backend's heap emulation, `NGA_HEAP_EMULATION=1`), for drivers without
// VK_EXT_descriptor_heap such as KosmicKrisp and MoltenVK. `build-di.sh` puts
// this directory ahead of `include/`, so every shader compiles unchanged.
//
// The ABI, against `include/NoGraphicsAPI/shader.slang`'s Vulkan branch:
//
// - The root is not a uniform buffer mapped to a pushed address
//   (VK_DESCRIPTOR_MAPPING_SOURCE_PUSH_ADDRESS_EXT) but a physical-storage-
//   buffer pointer in the first eight bytes of a push-constant block. Slang
//   loads each field where it is used, as it reads the uniform buffer.
// - Bytes 8–15 of the same block hold the first slot of the selected texture
//   and sampler heaps in the global descriptor set; every index adds it.
// - Textures and samplers are Slang's bindless arrays in set 0
//   (`-bindless-space-index 0`) under BindlessDescriptorOptions.None:
//   samplers at binding 0, sampled images at binding 2, storage images at
//   binding 3. The heap SPIR-V's descriptor-heap instructions (and with them
//   SPV_KHR_untyped_pointers) are gone.

#define GPU_ROOT_SELECT(_1, _2, _3, macro, ...) macro
#define GPU_ROOT(...) GPU_ROOT_SELECT(__VA_ARGS__, GPU_ROOT_IMPL, GPU_ROOT_DEFAULT)(__VA_ARGS__)

struct GpuPushData
{
    uint64_t root;
    uint texture_base;
    uint sampler_base;
};

[[vk::push_constant]] ConstantBuffer<GpuPushData> gpu_push;

// The alignment argument only informs the Metal branch; a physical-storage-
// buffer load carries its own (scalar) alignment.
#define GPU_ROOT_DEFAULT(type, name) GPU_ROOT_IMPL(type, name, 16)
#define GPU_ROOT_IMPL(type, name, alignment) static Ptr<type> name = (type*)gpu_push.root
#define GPU_ADDRESS(value) (&(value))

// Separate bindings per descriptor kind, so the set needs no
// VK_EXT_mutable_descriptor_type (MoltenVK lacks it).
export T getDescriptorFromHandle<T : IOpaqueDescriptor>(DescriptorHandle<T> handle)
{
    return defaultGetDescriptorFromHandle(handle, BindlessDescriptorOptions.None);
}

// Every index is marked non-uniform. The heap path lets lanes of one
// invocation group index different slots; a descriptor array does not unless
// the index carries NonUniform (SPV_EXT_descriptor_indexing), and RADV and
// lavapipe then sample one lane's slot for all of them. Indices that are in
// fact uniform cost nothing extra on the tested drivers.
[ForceInline]
T gpu_texture<T : IOpaqueDescriptor>(uint index)
{
    return getDescriptorFromHandle(DescriptorHandle<T>(uint2(NonUniformResourceIndex(gpu_push.texture_base + index), 0)));
}

[ForceInline]
T gpu_sampler<T : IOpaqueDescriptor = SamplerState>(uint index)
{
    return getDescriptorFromHandle(DescriptorHandle<T>(uint2(NonUniformResourceIndex(gpu_push.sampler_base + index), 0)));
}

[ForceInline]
uint gpu_nonuniform_index(uint index)
{
    return NonUniformResourceIndex(index);
}

[ForceInline]
uint gpu_wave_prefix_count_bits(bool value)
{
    return WavePrefixCountBits(value);
}
