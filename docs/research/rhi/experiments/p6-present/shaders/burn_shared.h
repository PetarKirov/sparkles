#pragma once
#include <NoGraphicsAPIUtility/shader_types.h>

// P6 join-on-cancel: a compute job of a chosen length. Each thread runs
// `iterations` rounds of an LCG; with `check_every` nonzero it reads the
// cancel word (host-written, coherent memory) every `check_every` rounds
// and stops when it is nonzero: a cooperative cancel point.
struct BurnRoot
{
    uint32* output;      // one word per thread
    uint32* cancel;      // the cancel word, written by the host
    uint32 iterations;
    uint32 check_every;  // 0: never look
    uint32 padding[2];
};

#if !defined(__SLANG__)
static_assert(sizeof(BurnRoot) == 32);
#endif
