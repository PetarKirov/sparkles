// P3's hazard-corpus shaders. Each one optionally delays before its memory
// access (`root.work`), and every value it stores depends on `root.seed`, so a
// consumer that reads before the producer's write lands sees the previous
// iteration's value.
#include <NoGraphicsAPI/shader.slang>
#include "p3_shared.h"

GPU_ROOT(P3Root, root);

// A delay loop whose result is always zero (work < 2^31) but opaque to the
// compiler, so the access that consumes it cannot be hoisted above the loop.
uint delay(uint i)
{
    uint h = i ^ root.seed;
    for (uint k = 0; k < root.work; ++k) h = h * 1664525u + 1013904223u;
    return h & (root.work >> 31);
}

uint fillValue(uint i)
{
    switch (root.mode)
    {
    case 0: return root.seed * 0x9E3779B1u + i;                 // data
    case 1: return i == 0 ? root.seed : 1u;                     // dispatch arguments {x, 1, 1}
    case 2: return i == 0 ? root.seed : (i == 1 ? 1u : 0u);     // draw / indexed-draw arguments
    default: return (i * 7u + root.seed) % root.width;          // indices into a vertex pool
    }
}

[numthreads(64, 1, 1)]
void fillMain(uint i : SV_DispatchThreadID)
{
    if (i >= root.count) return;
    const uint z = delay(i);
    root.dst[i] = fillValue(i) ^ z;
}

// Mode 1 walks the elements backwards, so that the first workgroups to run
// read what the producer's last workgroups write: with GPUs dispatching
// workgroups in order, a forward walk mostly reads elements whose producer
// finished long ago and hides the race.
[numthreads(64, 1, 1)]
void copyMain(uint i : SV_DispatchThreadID)
{
    if (i >= root.count) return;
    const uint z = delay(i);
    const uint j = root.mode == 1 ? root.count - 1 - i : i;
    root.dst[j] = root.src[j ^ z];
}

[numthreads(64, 1, 1)]
void markMain(uint i : SV_DispatchThreadID)
{
    if (i >= root.count) return;
    root.dst[i] = root.seed;
}

uint packColor(float4 c)
{
    const uint4 b = uint4(round(saturate(c) * 255.0f));
    return b.x | (b.y << 8) | (b.z << 16) | (b.w << 24);
}

// One thread per texel of a `width`-square texture (width a multiple of 64),
// dispatched as (width / 64, width, 1) groups.
[numthreads(64, 1, 1)]
void sampleMain(uint3 id : SV_DispatchThreadID)
{
    const uint i = id.y * root.width + id.x;
    const uint z = delay(i);
    Texture2D<float4> texture = gpu_texture<Texture2D<float4>>(root.texture + z);
    root.dst[i] = packColor(texture.Load(int3(int(id.x), int(id.y), 0)));
}

// Vertex-stage consumer: marks which vertices were fetched (mode 0, for index
// and draw-argument hazards) or copies vertex-pulled data (mode 1). Every
// position is outside the clip volume, so nothing is rasterized.
[shader("vertex")]
float4 vertexMain(uint vertex_index : SV_VertexID) : SV_Position
{
    if (root.mode == 0) root.dst[vertex_index] = root.seed;
    else root.dst[vertex_index] = root.src[vertex_index];
    return float4(4.0f, 4.0f, 0.5f, 1.0f);
}

// A full-screen triangle whose fragments delay, then write the seed's four
// bytes as the colour (exact in rgba8_unorm): one colour for the whole target,
// the best case for colour compression.
[shader("vertex")]
float4 fullscreenMain(uint vertex_index : SV_VertexID) : SV_Position
{
    return float4(float2((vertex_index << 1) & 2, vertex_index & 2) * 2.0f - 1.0f, 0.0f, 1.0f);
}

[shader("fragment")]
float4 colorMain(float4 position : SV_Position) : SV_Target0
{
    const uint x = uint(position.x), y = uint(position.y);
    uint s = root.seed ^ delay(x + y * 16384u);
    // Mode 1: per-pixel noise, which defeats colour compression.
    if (root.mode == 1) s ^= (x * 0x9E3779B1u) ^ (y * 0x85EBCA77u);
    return float4(float(s & 255u), float((s >> 8) & 255u), float((s >> 16) & 255u), float(s >> 24)) / 255.0f;
}
