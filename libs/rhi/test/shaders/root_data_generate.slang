// P1's: writes roots for `root_data`, and the arguments of its dispatch.
#include "rhi.slang"
#include "roots.slang"

ROOT(RootDataGenerate);

[numthreads(1, 1, 1)]
void computeMain(uint index : SV_DispatchThreadID)
{
    root.destination[index].output = root.output;
    root.destination[index].outputIndex = (root.firstIndex + index) * 64;
    root.destination[index].seed = root.seed + index;
    for (uint i = 0; i < 60; ++i)
        root.destination[index].values[i] = (root.seed + index) * 7 + i;
    if (index == 0)
        for (uint i = 0; i < 3; ++i)
            root.dispatchArguments[i] = 1;
}
