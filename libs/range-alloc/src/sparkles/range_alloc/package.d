/**
Range allocators: composable allocators for space the CPU never touches.

A GPU heap, a texture heap, a descriptor heap: something must decide where
each allocation goes, and free it once the GPU is done. These allocators keep
`std.experimental.allocator`'s protocol and change its currency: they hand out
$(REF Extent, sparkles,range_alloc,extent)s, an offset and a length, and keep
their books in host memory.

$(UL
$(LI The protocol and its checks: $(MREF sparkles,range_alloc,extent).)
$(LI Building blocks: $(REF BumpRange, sparkles,range_alloc,bump),
    $(REF BitmapBlocks, sparkles,range_alloc,bitmap),
    $(REF OffsetHeap, sparkles,range_alloc,offset_heap),
    $(REF TlsfHeap, sparkles,range_alloc,tlsf_heap).)
$(LI Combinators: $(REF Segregator, sparkles,range_alloc,combinators),
    $(REF FallbackAllocator, sparkles,range_alloc,combinators),
    $(REF StatsCollector, sparkles,range_alloc,combinators),
    $(REF AllocatorList, sparkles,range_alloc,allocator_list),
    $(REF FrameRing, sparkles,range_alloc,frame_ring).)
$(LI The two that meet a device: $(REF Bound, sparkles,range_alloc,bound) turns
    extents into objects, $(REF Retiring, sparkles,range_alloc,retiring) defers
    frees to timeline points.)
)
*/
module sparkles.range_alloc;

public import sparkles.range_alloc.allocator_list;
public import sparkles.range_alloc.bitmap;
public import sparkles.range_alloc.bound;
public import sparkles.range_alloc.bump;
public import sparkles.range_alloc.combinators;
public import sparkles.range_alloc.extent;
public import sparkles.range_alloc.frame_ring;
public import sparkles.range_alloc.host;
public import sparkles.range_alloc.marks;
public import sparkles.range_alloc.offset_heap;
public import sparkles.range_alloc.parents;
public import sparkles.range_alloc.retiring;
public import sparkles.range_alloc.tlsf_heap;
