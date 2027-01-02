// Follows a pointer to its own struct, twice, to the value behind it.
#include "rhi.slang"
#include "roots.slang"

ROOT(ChainRoot);

[numthreads(1, 1, 1)]
void chainMain()
{
    root.output[0] = root.first.value;
    root.output[1] = root.first.next.value;
    root.output[2] = root.first.next.next.value;
}
