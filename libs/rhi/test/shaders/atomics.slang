// Every invocation applies every atomic of RHP12 once, and keeps what it got.
#include "rhi.slang"
#include "roots.slang"

ROOT(AtomicsRoot);

[numthreads(64, 1, 1)]
void computeMain(uint id : SV_DispatchThreadID)
{
    uint got[10];
    InterlockedAdd(root.words[0], id + 1, got[0]);
    InterlockedExchange(root.words[1], id + 1, got[1]);
    InterlockedCompareExchange(root.words[2], 0, id + 1, got[2]);
    InterlockedMin(root.words[3], id, got[3]);
    InterlockedMax(root.words[4], id, got[4]);
    InterlockedAnd(root.words[5], ~(1u << (id % 32)), got[5]);
    InterlockedOr(root.words[6], 1u << (id % 32), got[6]);
    InterlockedXor(root.words[7], 1u << (id % 32), got[7]);
    int signedMin, signedMax;
    int* signedWords = (int*) root.words;
    InterlockedMin(signedWords[8], -int(id), signedMin);
    InterlockedMax(signedWords[9], -int(id) - 1, signedMax);
    got[8] = uint(signedMin);
    got[9] = uint(signedMax);
    for (uint i = 0; i < 10; ++i)
        root.previous[i * root.invocations + id] = got[i];
}
