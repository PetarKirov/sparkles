/**
P1's `bench_instanced.slang` in D: one draw of N instances. The root points
at the six corners and at an array of `BenchInstance` records the CPU writes
straight into GPU-visible memory, one per quad, indexed by the instance.
*/
@compute(CompileFor.deviceOnly) module bench_instanced;

import ldc.dcompute;

alias float2 = __vector(float[2]);
alias float4 = __vector(float[4]);

/// One quad (32 bytes).
struct BenchInstance
{
    float4 color;
    float2 offset; /// clip-space translation of this quad
    float2 padding;
}

/// The root of the one draw (32 bytes).
struct BenchInstancedRoot
{
    GlobalPointer!float2 vertices;         /// six float2 corners in a GPU heap
    GlobalPointer!BenchInstance instances; /// one per quad
    float2 scale;                          /// clip-space size of the unit quad
    uint[2] padding;
}

static assert(BenchInstance.sizeof == 32 && BenchInstancedRoot.sizeof == 32);

struct VertexOutput
{
    @builtin(Builtin.position) float4 position;
    float4 color;
}

@_profiles("vulkan1.4") @vertex
VertexOutput vertexMain(@builtin(Builtin.vertexIndex) int vertexIndex,
    @builtin(Builtin.instanceIndex) int instanceIndex, RootBlock!BenchInstancedRoot root)
{
    const instance = root.instances[instanceIndex];
    const corner = root.vertices[vertexIndex];
    const xy = corner * root.scale + instance.offset;
    VertexOutput o;
    o.position = float4(1.0f);
    o.position[0] = xy[0];
    o.position[1] = xy[1];
    o.position[2] = 0.0f;
    o.color = instance.color;
    return o;
}

@_profiles("vulkan1.4") @fragment
float4 fragmentMain(@input float4 color)
{
    return color;
}
