# `sparkles:range-alloc` reference

`import sparkles.range_alloc;` brings everything below. The requirements are
in [the specification](../../../specs/rhi/range-alloc.md).

## `Extent!Unit`

Module `sparkles.range_alloc.extent`. An `offset` and a `length`, both
`ulong`, in the unit `Bytes` or `Slots`. An extent of one unit does not convert
to the other.

| Member                                          | Result                                               |
| ----------------------------------------------- | ---------------------------------------------------- |
| `cast(bool)`                                    | `false` for the empty extent: length zero            |
| `end`                                           | `offset + length`                                    |
| `contains(inner)`, `overlaps(other)`            | How two extents lie                                  |
| `isPow2`, `roundUp`, `tryRoundUp`, `granulesOf` | Free functions; `tryRoundUp` reports 64-bit overflow |

## The protocol

`E` is the allocator's extent type. The first two are required, and a type that
defines `reallocate` is no range allocator.

| Prototype                             | Meaning                                                                          |
| ------------------------------------- | -------------------------------------------------------------------------------- |
| `ulong alignment`                     | every offset is a multiple of it                                                 |
| `E allocate(ulong n)`                 | `n` units, or the empty extent                                                   |
| `E alignedAllocate(ulong n, ulong a)` | an offset that is a multiple of `a`, a power of two                              |
| `ulong goodAllocSize(ulong n)`        | the units a request for `n` occupies; of an `AllocatorList`, a lower bound       |
| `bool deallocate(E e)`                | returns `e`; `false`, and nothing changed, when `e` is not live                  |
| `bool deallocateAll()`                | returns everything; `false` while a retired extent is outstanding                |
| `Ternary owns(E e)`                   | whether `e` lies in this allocator's space                                       |
| `bool expand(ref E e, ulong delta)`   | grows `e` in place                                                               |
| `Ternary empty()`                     | whether nothing is allocated                                                     |
| `E allocateAll()`                     | the whole space, when nothing is allocated                                       |
| `ulong available()`                   | the free units, in all free ranges together                                      |
| `E space()`                           | the whole space                                                                  |
| `bool isLive(E e)`                    | whether `e` is live, as handed out                                               |
| `bool freesInAnyOrder()`              | a declaration, always `true`                                                     |
| `ref RetirementMark retirementMark()` | the count of extents retired into it                                             |
| `ref BusyMark busyMark()`             | whether a call is running over it                                                |
| `bool deallocateAllAt(ulong point)`   | a retiring allocator's bulk reset                                                |
| `ulong lastUsePoint()`                | the point that another queue waits for before it uses the extent last handed out |

`isRangeAllocator!A` and one trait for each optional primitive
(`hasDeallocate!A`, `hasExpand!A`, …) test for these exact signatures.
`hasPrimitive!(A, "name")` takes the name as a string. `ExtentOf!A` is the
extent type.

## Capabilities

A combinator has a primitive when its parents give it what the primitive
needs. The package's tests compute this table with the traits above.

|                   | Bump | Bitmap | Offset | Tlsf | Segreg | Fallbk | FallBmp | Stats | List | Retire | Ring | Bound |
| ----------------- | ---- | ------ | ------ | ---- | ------ | ------ | ------- | ----- | ---- | ------ | ---- | ----- |
| `alignedAllocate` | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | yes   |
| `goodAllocSize`   | yes  | yes    | yes    | yes  | yes    | -      | -       | yes   | yes  | yes    | yes  | yes   |
| `deallocate`      | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | -      | -    | yes   |
| `deallocateAll`   | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | -      | -    | -     |
| `owns`            | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | yes   |
| `expand`          | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | -     |
| `empty`           | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | yes   |
| `allocateAll`     | yes  | yes    | yes    | yes  | -      | -      | -       | yes   | -    | yes    | -    | yes   |
| `available`       | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | yes   |
| `space`           | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | -     |
| `isLive`          | -    | yes    | yes    | yes  | yes    | yes    | -       | yes   | yes  | yes    | -    | yes   |
| `freesInAnyOrder` | -    | yes    | yes    | yes  | yes    | yes    | -       | yes   | yes  | yes    | -    | yes   |
| `retirementMark`  | -    | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | -    | yes   |
| `busyMark`        | yes  | yes    | yes    | yes  | yes    | yes    | yes     | yes   | yes  | yes    | yes  | yes   |
| `deallocateAllAt` | -    | -      | -      | -    | -      | -      | -       | -     | -    | yes    | -    | -     |
| `lastUsePoint`    | -    | -      | -      | -    | -      | -      | -       | -     | -    | yes    | -    | -     |

Columns: `BumpRange`; `BitmapBlocks`; `OffsetHeap`; `TlsfHeap`; `Segregator` of
a bitmap and a heap; `FallbackAllocator` of a bitmap and a heap; the same of a
bump range and a heap; `StatsCollector` of a heap; `AllocatorList` of heaps;
`Retiring` over a bitmap; `FrameRing` of bump ranges; `Bound` over a heap, whose
space has a `release`.

## Building blocks

| Type                                                  | Constructor                                 | Notes                                                                                             |
| ----------------------------------------------------- | ------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| `BumpRange!(Unit, minAlign)`                          | `(base, capacity)`                          | No host memory. Frees and expands only the last allocation, by no units included.                 |
| `BitmapBlocks!(blockSize, Unit, Host)`                | `(base, capacity)`                          | Whole blocks; an extent may span several. First fit, in books of bits.                            |
| `OffsetHeap!(Unit, Host)`                             | `(base, capacity, maxAllocations, granule)` | The C++ `RangeAllocator`'s algorithm, freeing by extent.                                          |
| `TlsfHeap!(Unit, Host, subBinBits = 3, leafBits = 0)` | `(base, capacity, maxAllocations, granule)` | The same placements with boundary tags in a table. `leafBits` from 4 to 24 makes the table paged. |

`Host` is the Phobos allocator the books come from, `Mallocator` by default. A
host with state is the constructor's first argument. A constructor halts when
the host is out of memory, in every build mode. `OffsetHeap`, `TlsfHeap` and
`BitmapBlocks` also report `bookkeepingBytes`; the heaps report `allocations`
and `largestFree`.

A heap's table has 32-bit entries, which limits what its constructor takes:

| Heap         | Granules (`capacity / granule`) and `maxAllocations`                                                                           |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------ |
| `TlsfHeap`   | at least one of each, and their sum below 2^31 − 1; `TlsfHeap!(…).fits(granules, maxAllocations)` says so without building one |
| `OffsetHeap` | 1 to 2^32 − 2 granules, and 1 to 2^30 − 1 allocations                                                                          |

Asking for more is an error of the program. A larger space needs a coarser
granule.

## Combinators

| Type                                                 | Constructor           | Notes                                                                                                            |
| ---------------------------------------------------- | --------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `Segregator!(threshold, Small, Large)`               | `(small, large)`      | Requests of at most `threshold` units go to `small`.                                                             |
| `FallbackAllocator!(Primary, Fallback)`              | `(primary, fallback)` | Asks `fallback` when `primary` fails.                                                                            |
| `StatsCollector!A`                                   | `(parent)`            | `stats`: requests, failures, frees, expansions, live and peak units, as requested.                               |
| `AllocatorList!(A, Factory, maxSpaces, spaceStride)` | `(factory)`           | Makes spaces as needed. `goodAllocSize` is the least of the live spaces'. `trim`, `liveSpaces`, `createdSpaces`. |
| `FrameRing!(A, frames, Clock)`                       | `(arenas, clock)`     | `begin`, `end(at)`, `waitPoint`. One queue.                                                                      |
| `Bound!(A, Space)`                                   | `(parent, space)`     | Hands out `Placed(extent, handle)`. `placer` is the space.                                                       |
| `Retiring!(A, Clock, Host)`                          | `(parent, clock)`     | See below. `Retiring!(A, void)` is `A`.                                                                          |

`parent`, where a combinator has it, is `@system`: a call made through it
bypasses what the combinator knows.

### `Retiring`

| Member                   | Result                                                                                                                                                        |
| ------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `allocate` and its kin   | The parent's, after collecting what is due.                                                                                                                   |
| `deallocate(item, at)`   | Retires `item` until the clock reaches `at`. Points must not decrease. `false`: not live, no memory, or refused by the parent at once (counted in `dropped`). |
| `collect()`              | `Collected(returned, dropped)`. `dropped` counts frees the parent refused; they are not offered again.                                                        |
| `deallocateAllAt(at)`    | Empties the parent. `false` while anything is outstanding or the clock has not reached `at`.                                                                  |
| `lastUsePoint()`         | For the extent last handed out or grown. 0: no unit of it was retired here.                                                                                   |
| `pending`, `outstanding` | Entries that wait for their point; extents retired and not returned.                                                                                          |
| `nextPoint`              | The point of the oldest entry, or 0.                                                                                                                          |
| `abandonAll()`           | For a lost device: drops the queue and releases nothing. Over a `Bound`, needs its space's `abandon`.                                                         |

### Hooks

| Hook    | Members                                                                                                                                                         |
| ------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Clock   | `ulong completed()`                                                                                                                                             |
| Factory | `bool create(uint index, ulong base, ulong atLeast, ref A space)`, optional `void destroy(uint index, ref A space)`                                             |
| Space   | `Handle place(E)`, or `alias Handle`, `Requirements requirements(Desc)` and `Handle place(E, Desc)`; optional `void release(Handle, E)`, `void abandon(Handle)` |

A hook must not call an allocator of the composition that called it, queries
included. Such a call halts, in every build mode. `release` and `abandon` must
be `nothrow`.

## Safety

The books are `@system` fields and every public operation is `@safe`, except
`parent`. Operations are `pure nothrow @nogc` when the host allocator's and the
hooks' are. An allocator that holds books, or stands over one that does, cannot be copied. None locks: a caller that shares one
between threads guards it.
