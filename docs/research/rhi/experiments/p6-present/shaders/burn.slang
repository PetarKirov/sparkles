#include <NoGraphicsAPI/shader.slang>
#include "burn_shared.h"

GPU_ROOT(BurnRoot, root);

[numthreads(64, 1, 1)]
void computeMain(uint lane : SV_DispatchThreadID)
{
    uint x = lane * 2654435761u + 1u;
    for (uint i = 0; i < root.iterations; ++i)
    {
        if (root.check_every != 0 && i % root.check_every == 0)
        {
            uint seen;
            InterlockedOr(*root.cancel, 0u, seen);
            if (seen != 0)
                break;
        }
        x = x * 1664525u + 1013904223u;
        x ^= x >> 13;
    }
    root.output[lane] = x;
}
