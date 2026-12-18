/**
P1's `bench_quad.slang` in D: one quad per draw, its six corners
vertex-pulled through the root's buffer device address, its colour read
from the root. The root is `BenchQuadRoot` of `bench_quad_shared.h`, the
struct the benchmark writes, byte for byte.
*/
@compute(CompileFor.deviceOnly) module bench_quad;

import ldc.dcompute;

alias float2 = __vector(float[2]);
alias float4 = __vector(float[4]);

/// The per-draw root (48 bytes), in the host's own layout.
struct BenchQuadRoot
{
    GlobalPointer!float2 vertices; /// six float2 corners in a GPU heap
    float2 offset;                 /// clip-space translation of this quad
    float4 color;
    float2 scale;                  /// clip-space size of the unit quad
    uint[2] padding;
}

static assert(BenchQuadRoot.sizeof == 48 && BenchQuadRoot.color.offsetof == 16);

struct Position
{
    @builtin(Builtin.position) float4 position;
}

@_profiles("vulkan1.4") @vertex
Position vertexMain(@builtin(Builtin.vertexIndex) int vertexIndex, RootBlock!BenchQuadRoot root)
{
    const corner = root.vertices[vertexIndex];
    const xy = corner * root.scale + root.offset;
    Position p;
    p.position = float4(1.0f);
    p.position[0] = xy[0];
    p.position[1] = xy[1];
    p.position[2] = 0.0f;
    return p;
}

@_profiles("vulkan1.4") @fragment
float4 fragmentMain(RootBlock!BenchQuadRoot root)
{
    return root.color;
}
