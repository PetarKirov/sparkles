/**
P7: composable sub-allocators for space they may subdivide but never touch —
GPU heaps, texture heaps, descriptor slots — in the shape of
`std.experimental.allocator`, built by Design by Introspection.

$(UL
$(LI The currency and the concept: `range_alloc.extent`.)
$(LI Building blocks: `BumpRange`, `BitmapBlocks`, `OffsetHeap`, `TlsfHeap`.)
$(LI Combinators: `Segregator`, `FallbackAllocator`, `StatsCollector`,
    `AllocatorList`, and the new `Retiring`, `Bound` and `FrameRing`.)
)
*/
module range_alloc;

public import range_alloc.allocator_list;
public import range_alloc.bitmap;
public import range_alloc.bound;
public import range_alloc.bump;
public import range_alloc.combinators;
public import range_alloc.extent;
public import range_alloc.frame_ring;
public import range_alloc.offset_heap;
public import range_alloc.retiring;
public import range_alloc.tlsf_heap;
