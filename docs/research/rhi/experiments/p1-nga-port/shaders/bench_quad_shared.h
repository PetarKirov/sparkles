#pragma once
#include <NoGraphicsAPIUtility/shader_types.h>

// P1 benchmark root: one per draw, written by the CPU into a cpu_visible heap.
// Constant-buffer layout (16-byte vectors), 48 bytes.
struct BenchQuadRoot
{
    float2* vertices; // six float2 corners in a GPU heap, vertex-pulled
    float2 offset;    // clip-space translation of this quad
    float4 color;
    float2 scale;     // clip-space size of the unit quad
    uint32 padding[2];
};

#if !defined(__SLANG__)
static_assert(sizeof(BenchQuadRoot) == 48);
#endif
