// What the hazard corpus and the traces dispatch and draw
// (docs/specs/rhi/testing.md, oracles 4 and 23). Each may lose time before its
// access, and every value depends on the seed: a consumer that runs too early
// finds an earlier iteration's.
#include "rhi.slang"
#include "roots.slang"

ROOT(CorpusRoot);

// Always zero, since `work` is below 2^31, which the compiler cannot know: what
// uses it comes after the loop.
uint delay(uint i)
{
    uint h = i ^ root.seed;
    for (uint k = 0; k < root.work; ++k)
        h = h * 1664525u + 1013904223u;
    return h & (root.work >> 31);
}

uint valueOf(uint i)
{
    switch (root.mode)
    {
    case 0: return root.seed * 0x9E3779B1u + i;             // data
    case 1: return i == 0 ? root.seed : 1;                  // a dispatch's arguments
    case 2: return i == 0 ? root.seed : i == 1 ? 1 : 0;     // a draw's
    default: return (i * 7 + root.seed) % root.width;       // indices below `width`
    }
}

[numthreads(64, 1, 1)]
void fillMain(uint i : SV_DispatchThreadID)
{
    if (i < root.count)
        root.destination[i] = valueOf(i) ^ delay(i);
}

// In mode 1 from the last element down, so that the first workgroups read what
// the last ones of the producer write.
[numthreads(64, 1, 1)]
void copyMain(uint i : SV_DispatchThreadID)
{
    if (i >= root.count)
        return;
    const uint j = root.mode == 1 ? root.count - 1 - i : i;
    root.destination[j] = root.source[j ^ delay(i)];
}

[numthreads(64, 1, 1)]
void markMain(uint i : SV_DispatchThreadID)
{
    if (i < root.count)
        root.destination[i] = root.seed;
}

// Each invocation takes a place by an atomic addition, and writes itself there.
[numthreads(64, 1, 1)]
void takeMain(uint i : SV_DispatchThreadID)
{
    uint place;
    InterlockedAdd(root.source[0], 1, place);
    root.destination[place] = i;
}

uint packed(float4 color)
{
    const uint4 b = uint4(round(saturate(color) * 255.0));
    return b.x | b.y << 8 | b.z << 16 | b.w << 24;
}

// One invocation for each texel of a texture `width` texels wide.
[numthreads(64, 1, 1)]
void sampleMain(uint3 id : SV_DispatchThreadID)
{
    const uint i = id.y * root.width + id.x;
    const uint slot = root.slot + delay(i);
    root.destination[i] = packed(textureAt<Texture2D<float4>>(slot).Load(int3(int2(id.xy), 0)));
}

// Marks the vertices it was run for, or copies data; nothing is rasterized.
[shader("vertex")]
float4 markVertex(uint i : SV_VertexID) : SV_Position
{
    root.destination[i] = root.mode == 0 ? root.seed : root.source[i];
    return float4(4, 4, 0.5, 1);
}

// A triangle over everything.
[shader("vertex")]
float4 fullVertex(uint i : SV_VertexID) : SV_Position
{
    return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1);
}

// The bytes of the seed as a colour, or in mode 1 those of the word of `source`
// that belongs to the pixel.
[shader("fragment")]
float4 colorFragment(float4 position : SV_Position) : SV_Target0
{
    const uint i = uint(position.y) * root.width + uint(position.x);
    const uint z = delay(i);
    const uint s = (root.mode == 1 ? root.source[i ^ z] : root.seed) ^ z;
    return float4(s & 255, s >> 8 & 255, s >> 16 & 255, s >> 24) / 255.0;
}
