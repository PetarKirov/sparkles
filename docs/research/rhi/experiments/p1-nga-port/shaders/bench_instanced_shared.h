#pragma once
#include <NoGraphicsAPIUtility/shader_types.h>

// P1 instanced benchmark: one draw for all N quads, as the ui-vulkan canvas
// batches them. The CPU writes one 32-byte Instance per quad straight into a
// cpu_visible heap; the root points at that array. Constant-buffer layout.
struct BenchInstance
{
    float4 color;
    float2 offset; // clip-space translation of this quad
    float2 padding;
};

struct BenchInstancedRoot
{
    float2* vertices;         // six float2 corners in a GPU heap, vertex-pulled
    BenchInstance* instances; // one per quad, indexed by SV_InstanceID
    float2 scale;             // clip-space size of the unit quad
    uint32 padding[2];
};

#if !defined(__SLANG__)
static_assert(sizeof(BenchInstance) == 32);
static_assert(sizeof(BenchInstancedRoot) == 32);
#endif
