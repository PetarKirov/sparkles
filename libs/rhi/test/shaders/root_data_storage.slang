// `root_data.slang` with its root in the other kind of block that RHP2 takes, a
// read-only storage block.
#include "rhi.slang"
#include "roots.slang"

[[vk::binding(0, 0)]] StructuredBuffer<RootData> roots;

[numthreads(64, 1, 1)]
void computeMain(uint lane : SV_DispatchThreadID)
{
    uint result = roots[0].seed + lane;
    [unroll]
    for (uint i = 0; i < 60; ++i)
        result = (result * 33u) ^ roots[0].values[i];
    roots[0].output[roots[0].outputIndex + lane] = result;
}
