# Choose and combine allocators

## Choose a building block

| The space holds                                         | Use                        |
| ------------------------------------------------------- | -------------------------- |
| One frame's or one pass's data, dropped together        | `BumpRange`                |
| Descriptor slots, or blocks of one size                 | `BitmapBlocks!(blockSize)` |
| Anything else: textures, buffers, mixed sizes           | `TlsfHeap`                 |
| A huge space of which a small part is in use            | `TlsfHeap` with `leafBits` |
| Anything else, where the books must not grow with space | `OffsetHeap`               |

`TlsfHeap` is the default. Its boundary table costs 4 bytes a granule, so give
it the coarsest granule the resources accept. With `leafBits: 12`
(`TlsfHeap!(Bytes, Mallocator, 3, 12)`) the table is made 4096 granules at a
time, as the space is used. `OffsetHeap` keeps a node for each extent, and
finds an extent's node
by its offset, in a hash table.

## Keep small requests apart

```d
alias Uploads = Segregator!(4096, BitmapBlocks!256, TlsfHeap!Bytes);
auto uploads = Uploads(
    BitmapBlocks!256(base: 0, capacity: 16 << 20),          // up to 4096 bytes
    TlsfHeap!Bytes(16 << 20, 240 << 20, 4096, 64 << 10));   // larger
```

The two parents must cover disjoint spaces. The same holds for
`FallbackAllocator(primary, fallback)`, which asks the second when the first
fails. Building one over overlapping spaces halts.

## Grow by whole GPU heaps

`AllocatorList` makes another space when those it has are full. A factory
makes what backs each one:

```d
struct HeapFactory
{
    Device* device;

    bool create(uint index, ulong base, ulong atLeast, ref TlsfHeap!Bytes space)
    {
        const size = atLeast > 64 << 20 ? roundUp(atLeast, 64 << 10) : 64 << 20;
        if (!device.createHeap(index, size))
            return false;
        space = TlsfHeap!Bytes(base, size, 4096, 64 << 10);
        return true;
    }

    void destroy(uint index, ref TlsfHeap!Bytes space) nothrow => device.destroyHeap(index);
}

auto heaps = AllocatorList!(TlsfHeap!Bytes, HeapFactory)(HeapFactory(&device));
```

Space `i` owns the offsets from `i * spaceStride` (2^40 by default), so a
`Bound`'s space finds the heap of an extent with a division. One empty heap is
kept as a spare. Call `trim()` after a loading screen to give back the others.

## Reuse frame data

```d
auto ring = FrameRing!(BumpRange!Bytes, 3, Timeline)(arenas, timeline);
while (!ring.begin())
    waitFor(ring.waitPoint);
auto roots = ring.allocate(4096); // no free: the arena is reset whole
// … submit …
ring.end(at: submission.point);
```

## Share one allocator between combinators

A combinator takes its parents by value. To share one, give it by pointer. The
parent must carry a busy mark, which every building block here does. Two
retiring allocators cannot share a parent: make one and share that instead.

Order the layers as `Retiring!(Bound!(…), Clock)`, so that an object is
destroyed when its extent returns, not when the program drops it. Put a
`StatsCollector` under `Bound` or `Retiring` to count the units that objects and
retired extents still hold (their lengths, without what a granule adds).

## Write a combinator or a building block

Give it exactly the signatures of [the protocol](../reference/api.md#the-protocol).
A member with any other signature, a template included, does not count as
having the capability. Leave out what it cannot do; do not define a primitive
that always fails. Then check it:

```d
static assert(isRangeAllocator!Mine && hasDeallocate!Mine && !hasExpand!Mine);
```
