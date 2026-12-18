#pragma once
#include <NoGraphicsAPIUtility/shader_types.h>

// P2's painter: the canvas's quad record, unchanged (`sparkles.ui_vulkan.
// shading.Instance`, 80 bytes), read through the root pointer at
// SV_VulkanInstanceID: a run is one draw of its records, `firstInstance` its
// first. The root carries what the canvas binds per run as a descriptor set:
// the three textures' heap slots and the samplers'.
struct Instance
{
    float4 box;
    float4 fill;
    float4 edge;
    float4 shape;
    float4 texRect;
};

struct PainterRoot
{
    Instance* instances;
    float2 extent; // the display's size in pixels (CanvasView.extent)
    float srgb;    // 1 on an sRGB target
    float turn;    // quarter turns, 0-3
    uint32 coverageTexture;
    uint32 colourTexture;
    uint32 imageTexture;
    uint32 nearestSampler;
    uint32 linearSampler;
    uint32 padding[5];
};

#if !defined(__SLANG__)
static_assert(sizeof(Instance) == 80);
static_assert(sizeof(PainterRoot) == 64);
#endif
