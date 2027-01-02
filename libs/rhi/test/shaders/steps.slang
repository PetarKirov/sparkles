// Steps a pointer to words and one to a struct that holds three floats, by an
// index of 32 bits and, for a device with `largeIndices`, by one of 64.
#include "rhi.slang"
#include "roots.slang"

ROOT(StepsRoot);

[numthreads(1, 1, 1)]
void stepMain()
{
    for (uint i = 0; i < 3; ++i)
        root.output[i] = root.triples[root.index].values[i];
    root.word[0] = root.words[root.index];
}

[numthreads(1, 1, 1)]
void largeMain()
{
    root.word[0] = root.words[uint64_t(root.index)];
}
