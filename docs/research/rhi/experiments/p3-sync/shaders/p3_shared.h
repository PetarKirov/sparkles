#pragma once
#include <NoGraphicsAPIUtility/shader_types.h>

// One root for every P3 shader. `work` is a delay loop run before the
// shader's memory access, so that a producer writes late (or a reader reads
// late) and a missing barrier has a window to show.
struct P3Root
{
    uint32* src;
    uint32* dst;
    uint32 count;   // elements (threads that store)
    uint32 seed;    // the iteration's stamp
    uint32 work;    // delay-loop trip count, < 2^31
    uint32 mode;    // fillMain: what to write; vertexMain: mark or pull
    uint32 width;   // texture width, or the vertex pool for generated indices
    uint32 texture; // texture descriptor slot
    uint32 pad0;
    uint32 pad1;
};

#if !defined(__SLANG__)
static_assert(sizeof(P3Root) == 48);
#endif
