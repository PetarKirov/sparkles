// P1's: folds the root's values into one word for each lane.
#include "rhi.slang"
#include "roots.slang"

ROOT(RootData);

[numthreads(64, 1, 1)]
void computeMain(uint lane : SV_DispatchThreadID)
{
    uint result = root.seed + lane;
    [unroll]
    for (uint i = 0; i < 60; ++i)
        result = (result * 33u) ^ root.values[i];
    root.output[root.outputIndex + lane] = result;
}
