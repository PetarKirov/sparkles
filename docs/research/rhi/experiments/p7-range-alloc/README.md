# P7: range allocators for space they never touch

Prototype P7 of the [RHI prototypes](../README.md). The RHI hands the
application three kinds of space that only the GPU reads or writes: GPU heaps
(addresses), texture heaps (offsets for `createTexture`) and descriptor heaps
(slot indices). P2's painter bump-allocated all three and never freed
anything ([P2](../p2-painter/)). P7 builds the sub-allocators for them, in the
shape of `std.experimental.allocator` and by Design by Introspection, and
puts them under P2's painter.

**The question:** can composable allocators in Phobos's shape manage space
they may subdivide but never touch, as fast as the C++ original's allocator,
and do they fix what P2 leaked?

P7 ran in three rounds. The first built the protocol, the building blocks and
the combinators, with `OffsetHeap` as a faithful port of the C++ allocator,
and found it 1.4–2.4 times slower. The second
([Round 2](#round-2-an-allocator-as-fast-as-the-c-one)) measured where the
time went and designed `TlsfHeap`, which matches or beats the C++ allocator
on every trace. A third
([Round 3](#round-3-a-margin-net-of-the-harness)) made the two benchmarks'
replay loops do the same work and widened the margin net of them. A review
of round 3, in five passes and a second reviewer's, found overflow, lifetime and failure-path bugs;
their fixes ([Review fixes](#review-fixes)) cost the hot paths nothing, and
the benchmark now fails on its own when RAL16 does not hold.

## The answer in brief

- **Yes: the protocol carries over with one change of currency.** A range
  allocator hands out an `Extent!Unit` (an offset and a length in a space of
  `Bytes` or `Slots`) instead of `void[]`. An extent holds no pointer, so
  "never touch the managed space", which the allocator guideline's GPU
  showcase can only warn about, is now a property of the types. The
  primitives keep Phobos's names and its rules (capability by presence, no
  primitive that always fails). One primitive is new (`available`), and the
  concept rejects any allocator that defines `reallocate`. The unit is part
  of the extent's type, so a byte extent cannot be returned to a slot
  allocator, and `Segregator!(…, BumpRange!Bytes, BumpRange!Slots)` does not
  compile.
- **The algorithms are `@safe pure nothrow @nogc`, and their books are kept
  out of band.** The building blocks keep their bookkeeping in host memory
  from a Phobos allocator parameter (`Mallocator` by default). So host
  allocators and range allocators compose, and the managed space is never
  read. Only `Bound` and the clocks are impure: they are the layer that
  calls the RHI.
- **`OffsetHeap` is the C++ original's allocator, placement for placement.**
  It is ported step for step from `utility/src/heap_allocator.cpp`. On four
  workloads (2.0 M operations) it puts every one of 1.27 M allocations at the
  same offset as the C++ `RangeAllocator`. It is 1.4–2.4× slower per
  operation (18–33 ns against 10–23 ns), and runs about twice the
  instructions. The client returns an extent, not the C++ token, so freeing
  looks the node up in a hash table; bounds checks and a call into Phobos
  for each `Ternary` do the rest.
- **`TlsfHeap` (rounds 2 and 3) is faster than the C++ allocator, without a
  tag.**
  It keeps the C++ bins, so it places every allocation where the C++
  allocator does, and it fails on the same requests. But only free ranges
  have nodes, and a table with an entry per granule names the free range
  that starts or ends there. A free reads the two neighbouring entries, with
  no hash and no node lookup. Net of each language's own replay loop, which
  round 3 made do the same work, it runs 6.2–10.8 % fewer instructions per
  operation than the C++ allocator on all four traces (100.5–136.4 against
  107.1–152.9) in less time (6.2–18.3 ns against 8.1–19.9 ns); gross, loop
  included, 4.9–9.7 % fewer (107.2–143.1 against 112.7–158.4). Its books
  cost 16 bytes per node of a pool of `maxAllocations + 1` and 4 per
  granule, each count rounded up to a power of two: less than the C++
  allocator's for slots and textures, more for 16-byte granules.

- **`BitmapBlocks` is Phobos's `BitmappedBlock` with the bitmap moved out of
  the space.** On 50 seeded texture workloads it gives the same placements as
  `BitmappedBlock` over `mmap`ped address space. It is faster on every
  trace (round 3's run: 12.0 against 17.0 ns per operation on textures, 8.7
  against 43.7 ns on slots, 447 against 656 ns on fragmented small roots).
- **Retirement at timeline points is a combinator, and it fixes P2.** P2's
  painter takes its textures from a `Retiring` `Bound` over a `TlsfHeap`,
  its descriptor slots from a `Retiring` `BitmapBlocks` and its per-frame
  data from `FrameRing`s of `BumpRange`s, all retiring at its timeline's
  points (round 1 placed the textures with `OffsetHeap`). On lavapipe
  and RADV every frame is the same as before (`paint.sh`'s output is
  byte-identical to P2's). Drawing each
  recording ten more times leaves the texture heap and the slots exactly as
  after the first pass, where P2's bump allocation grew by up to 5 MiB a
  pass and took a fresh slot for every remade texture.
- **The tests are models, not examples.** Seeded random sequences are checked
  after every step against a set of intervals: 200 sequences of 1,500
  operations for each building block, 50–100 for each composition. The
  checks are no overlap, bounds, alignment, exact `owns`, `available`
  accounting, completeness (a failure means that no gap fits, which is what
  proves coalescing), exact `largestFree`, first fit for the bitmap, and
  that `Retiring` frees nothing before its point and everything after. Nine
  deliberately planted bugs were each caught at seed 0, within 1,200 steps.
  All 99 tests pass in 2.5 s.
- **A small package of its own, `sparkles:range-alloc`** (the owner's
  decision, Q2, after round 1 recommended it). The

  algorithms do not belong to the RHI: `libs/vulkan`'s `DeviceMemory` and any
  atlas need them too. They are too specialized for `sparkles:base`
  (Placement, below).

## What was built

| File                                        | Lines | What                                                                                                                                                                                                                                                                                  |
| ------------------------------------------- | ----: | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/range_alloc/extent.d`                  |   721 | `Extent!Unit`, `Bytes`, `Slots`; the concept `isRangeAllocator`; one trait per optional primitive, each checking its exact signature (parameter and result types, `expand`'s extent by `ref`: `hasOwns` demands `Ternary`, not `bool`); checked rounding (`tryRoundUp`, `granulesOf`) |
| `src/range_alloc/host.d`                    |   562 | Typed bookkeeping arrays from a Phobos host allocator, sizes checked for overflow; the one `@trusted` cast; (round 2) `MaskedArray`, an owned array whose hot paths index a borrowed `MaskedView` through a mask instead of a bounds check                                            |
| `src/range_alloc/forward.d`                 |    54 | `ForwardPrimitives`: defines each optional primitive exactly when the parent has it (elastic composition)                                                                                                                                                                             |
| `src/range_alloc/bump.d`                    |   247 | `BumpRange`: Phobos's `Region` with no region; LIFO `deallocate` and `expand`, no host memory at all                                                                                                                                                                                  |
| `src/range_alloc/bitmap.d`                  |   593 | `BitmapBlocks!(blockSize, Unit, Host)`: first fit, out-of-band bitmap and (round 2) a summary of full words, aligned runs, a word-parallel search for runs of up to 64 blocks                                                                                                         |
| `src/range_alloc/offset_heap.d`             |   755 | `OffsetHeap`: the OffsetAllocator / C++ `RangeAllocator`, plus a complete `alignedAllocate` (padding split off as a free node), `expand`, `owns`, `available`, `largestFree`, the offset-to-node table, and (round 2) the tagged currency                                             |
| `src/range_alloc/tlsf_heap.d`               |   980 | Round 2: `TlsfHeap`, the C++ bins with nodes for free ranges only and a boundary table (dense, or paged by `leafBits`) instead of neighbour links and a hash                                                                                                                          |
| `src/range_alloc/combinators.d`             |   370 | `Segregator`, `FallbackAllocator` (requires `owns`, says so), `StatsCollector`                                                                                                                                                                                                        |
| `src/range_alloc/allocator_list.d`          |   529 | `AllocatorList`: spaces made by a stateful factory hook (`create`, optional `destroy`), space _i_ at offsets `[i·stride, (i+1)·stride)`, a cap on live spaces, one empty spare kept                                                                                                   |
| `src/range_alloc/retiring.d`                |   600 | `Retiring!(A, Clock)`: `deallocate(e, at)` deferred until `clock.completed() >= at`; `collect`, which keeps what the parent refuses (`refused`); the `void` clock is the parent                                                                                                       |
| `src/range_alloc/bound.d`                   |   451 | `Bound!(A, Space)`: the impure layer. `Space.place` makes the handle, `requirements` + `place(e, desc)` make described objects, `release` destroys them; the `void` space is the parent                                                                                               |
| `src/range_alloc/frame_ring.d`              |   120 | `FrameRing!(A, frames, Clock)`: per-frame arenas, each emptied once the timeline passes the frame that last filled it                                                                                                                                                                 |
| `src/tests_model.d`                         |   709 | The model-based property tests                                                                                                                                                                                                                                                        |
| `src/tests_matrix.d`, `src/matrix.d`        |   403 | The capability matrix, one optional primitive at a time, two at a time, the minimal parent, composition order                                                                                                                                                                         |
| `src/tests_equivalence.d`                   |   162 | `BitmapBlocks` against Phobos's `BitmappedBlock`; `Retiring` at reached points against its parent; `TlsfHeap` against `OffsetHeap`                                                                                                                                                    |
| `src/tests_compose.d`, `src/tests_safety.d` |   843 | Round 3, fourth review: every combinator over every allocator two deep; lifetime checks from outside the package (`.tupleof`, `space`)                                                                                                                                                |
| `src/bench.d`, `bench_cpp/`                 | 1,118 | Trace generation, characterisation and replay in D; the same replay in C++ against the original's `RangeAllocator`; each measures its own harness; `--verify` checks RAL16                                                                                                            |
| `src/bench_counters.d`                      |   126 | Round 2: instructions, cycles, L1d and LLC misses around a replay, through `perf_event_open`                                                                                                                                                                                          |
| `run.sh`                                    |    43 | Build and run the tests, the matrix, the trace characterisation and the benchmark (pinned)                                                                                                                                                                                            |
| `../p2-painter/src/painter.d`               |  +150 | The integration: `TimelineClock`, `TexturePlacement`, the three allocators, retirement of replaced textures and slots, and `--repeat N`                                                                                                                                               |
| `results/`                                  |       | The benchmark's raw output, the token experiment, and P2's painter and `--repeat` runs on lavapipe                                                                                                                                                                                    |

The library modules are 6,006 lines, about half of them DDoc and unit tests.
Every module has DDoc'd unit tests named `@("…")`. The building blocks' tests
are `@safe pure nothrow @nogc`; the model tests are `@safe` and allocate
their models on the GC heap.

### The protocol

| Primitive                    | Required | Semantics                                                                                                            |
| ---------------------------- | -------- | -------------------------------------------------------------------------------------------------------------------- |
| `alignment`                  | yes      | Every offset is a multiple of it (`ulong`: GPU alignments reach 64 KiB and more)                                     |
| `Extent!U allocate(ulong n)` | yes      | `n` units, or the empty extent; `allocate(0)` is empty                                                               |
| `alignedAllocate(n, a)`      | no       | The offset a multiple of `a`                                                                                         |
| `goodAllocSize(n)`           | no       | The units a request occupies                                                                                         |
| `deallocate(e)`              | no       | Returns `e`; the empty extent is a no-op that succeeds                                                               |
| `deallocateAll()`            | no       | Everything                                                                                                           |
| `owns(e)`                    | no       | `Ternary`: `e` lies in the space this allocator hands out, Phobos's region semantics (the routing question)          |
| `expand(e, delta)`           | no       | In place                                                                                                             |
| `empty()`                    | no       | `Ternary`                                                                                                            |
| `allocateAll()`              | no       | The whole space if nothing is allocated                                                                              |
| `available()`                | no       | **New**: free units, in all free ranges together                                                                     |
| `reallocate`                 | never    | A move is a GPU copy, the caller's. `isRangeAllocator` rejects a type that defines it; no consumer needed `relocate` |

### The hooks

The combinators that touch the outside world take hooks, as DbI §5 asks.
Each hook's absence is a working baseline:

| Shell                     | Hook      | Members                                                                                              | `void` baseline         |
| ------------------------- | --------- | ---------------------------------------------------------------------------------------------------- | ----------------------- |
| `Retiring!(A, Clock)`     | `Clock`   | `ulong completed()`                                                                                  | defers nothing: is `A`  |
| `Bound!(A, Space)`        | `Space`   | `place(e)` or `alias Handle`; optional `requirements(desc)` + `place(e, desc)`, `release(handle, e)` | extents in, extents out |
| `AllocatorList!(A, F, …)` | `Factory` | `bool create(index, base, atLeast, ref A)`; optional `destroy(index, ref A)`                         | —                       |
| `FrameRing!(A, n, Clock)` | `Clock`   | as `Retiring`'s                                                                                      | —                       |

Two DbI rules showed up in the design. First, `Space.release` removes
`Bound.deallocateAll`: without tracking its handles, `Bound` cannot release
them, so it does not define a primitive that would leak them. Second,
`Retiring` is generic over its parent's currency (`CurrencyOf`). That lets it
wrap a `Bound` and retire whole textures (`Placed!(Extent, Texture*)`), not
only extents.

## How to run

From this directory, inside the repository's dev shell:

```bash
./run.sh test        # every test: building blocks, models, matrix, equivalence
./run.sh matrix      # the capability matrix below
./run.sh bench 7     # traces -> C++ RangeAllocator -> every D allocator, medians of 7 (pinned: P7_CPU);
                     # exits 1 when RAL16 fails on a trace (p7-bench --verify)
./run.sh traces      # what each trace asks for
```

P2's check, from `../p2-painter` (built with `-c replay` and `-c painter`, as
its README says):

```bash
./oracle.sh > /dev/null                       # the canvas's references into out/ (lavapipe)
./paint.sh | diff results/painter-lvp.txt -   # the RHI painter: unchanged
VK_DRIVER_FILES=…/lvp_icd.x86_64.json ./build/p2-painter out/terminal.p2l --reference out/terminal --repeat 10
```

`bench_cpp/build.sh` builds the C++ side from `~/code/repos/cpp/NoGraphicsAPI`
at `ffd9f2ab`, compiling only `utility/src/heap_allocator.cpp` with the
original's Release flags plus `-march=native`, as P1's C++ baseline does.
The benchmark reaches `HeapAllocator::RangeAllocator` (private; the
`TextureAllocator`'s engine) with `#define private public`, so that it can
use the traces' granules.

## The capability matrix

From `./run.sh matrix`, asserted by `matrix.buildingBlocksAndCompositions`:

```
primitive       Bump    Bitmap  Offset  Tlsf    Segreg  Fallbk  Stats   List    Retire  Ring    Bound*
alignedAllocate yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes
goodAllocSize   yes     yes     yes     yes     yes     -       yes     -       yes     -       -
deallocate      yes     yes     yes     yes     yes     yes     yes     yes     yes     -       yes
deallocateAll   yes     yes     yes     yes     yes     yes     yes     yes     yes     -       -
owns            yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes
expand          yes     yes     yes     yes     yes     yes     yes     yes     yes     -       -
empty           yes     yes     yes     yes     yes     yes     yes     yes     yes     -       yes
allocateAll     yes     yes     yes     yes     -       -       yes     -       yes     -       -
available       yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes
```

The columns are `BumpRange`, `BitmapBlocks`, `OffsetHeap`, `TlsfHeap`,
`Segregator!(4096, BitmapBlocks, OffsetHeap)`,
`FallbackAllocator!(BumpRange, OffsetHeap)`, `StatsCollector!OffsetHeap`,
`AllocatorList!OffsetHeap`, `Retiring!(BitmapBlocks!(1, Slots), Clock)`,
`FrameRing!(BumpRange, 3, Clock)` and `Bound!(OffsetHeap, TextureSpace)`.
`Bound*` hands out `Placed`, not extents, so its primitives are probed by
name, and its space has `release`, so it has no `deallocateAll`.

Beyond the table, `tests_matrix.d` checks each combinator over an `Only!(p)`
parent, which has the required primitives plus exactly one optional one,
for every `p`. The forwarders (`StatsCollector`, `Retiring!void`,
`Bound!void`) have exactly `p`. `Segregator` has `p` unless it is
`allocateAll`. `FallbackAllocator` and `AllocatorList` have what they route.
`Retiring` with a clock refuses to compile without `deallocate`. Over the
minimal parent, no combinator claims anything it does not define itself.
Pairs that change behaviour, and composition order (`Retiring` outside a
`Segregator` defers both sides, inside it only one), are checked too.

## Property-test coverage

`tests_model.d`. Every step is checked; a failure names its seed and step.

| Test                           | Allocator (space)                                                                | Sequences × steps | Checked beyond the common checks¹                                                          |
| ------------------------------ | -------------------------------------------------------------------------------- | ----------------: | ------------------------------------------------------------------------------------------ |
| `model.bumpRange`              | `BumpRange!(Bytes, 16)` at 4 KiB, 64 KiB                                         |        200 × 1500 | LIFO: the newest returns iff it ends at the top; failure iff no room at the top            |
| `model.bitmapBlocks.slots`     | `BitmapBlocks!(1, Slots)`, 1,000 slots                                           |        200 × 1500 | complete and first fit for `allocate` and aligned runs; `expand` refused only without room |
| `model.bitmapBlocks.heap`      | `BitmapBlocks!4096` at 64 KiB, 300 blocks (a partial last word)                  |        200 × 1500 | the same, alignments up to 1 MiB                                                           |
| `model.offsetHeap.bytes`       | `OffsetHeap` at 1 MiB, 8 MiB, granule 256, 200 allocations at most               |        200 × 1500 | complete for `allocate` and `alignedAllocate`; `largestFree` = the model's largest gap     |
| `model.offsetHeap.unitGranule` | `OffsetHeap!Slots`, 5,000 slots, a pool of 40                                    |        200 × 1500 | the node pool's cap binds and is the only other reason to fail                             |
| `model.tlsfHeap.bytes`         | `TlsfHeap` (dense) at 1 MiB, 8 MiB, granule 256, 200 allocations at most         |        200 × 1500 | as `OffsetHeap`, alignments up to 1 MiB                                                    |
| `model.tlsfHeap.paged`         | `TlsfHeap` paged, leaves of 16 granules, 1,000 granules of 64 B                  |        200 × 1500 | the same, ranges across leaves, leaves made on demand                                      |
| `model.tlsfHeap.unitGranule`   | `TlsfHeap!(Slots, …, 5)`, 5,000 slots, a pool of 40, five sub-bin bits           |        200 × 1500 | the cap binds; the finer classes                                                           |
| `model.segregator`             | `Segregator!(4096, BitmapBlocks!256, OffsetHeap)`                                |         50 × 1500 | the union of two ranges as one space                                                       |
| `model.fallback`               | `FallbackAllocator!(BitmapBlocks!(1, Slots), OffsetHeap!Slots)`                  |         50 × 1500 | `owns` exact over both                                                                     |
| `model.statsCollector`         | `StatsCollector!OffsetHeap`                                                      |         50 × 1500 | `liveUnits` = capacity − `available`                                                       |
| `model.allocatorList`          | `AllocatorList!OffsetHeap`, 4 spaces of 1 MiB, stride 16 MiB                     |        100 × 1500 | no extent straddles a space; ≤ 4 spaces; `available` = live spaces − used                  |
| `model.retiring`               | `Retiring!(OffsetHeap!Slots, Clock)`, points ahead of a randomly advancing clock |        200 × 1500 | nothing handed out before its point; everything back after; `pending`, `available`         |

¹ New extents have the requested length, lie in the space, are aligned (to
`alignment`, and to `a`), and overlap no live extent's occupied units.
`available` is capacity less occupied units, and `empty` is the model's
emptiness. `owns` is exact on random probes inside, before, after and
straddling the end. At the end, everything is freed one by one and
`allocateAll` must return the whole space: that is coalescing.

A model check is only as good as what it catches, so bugs were planted one
at a time: five in round 1, four more in round 2 for its new code. Round 2
planted all nine on the final code. Each was caught at seed 0:

| Planted bug                                                                   | Caught by                                                  |
| ----------------------------------------------------------------------------- | ---------------------------------------------------------- |
| `OffsetHeap.free` does not coalesce with its right neighbour                  | `largestFree` ≠ model, step 2                              |
| `BitmapBlocks.deallocate` clears one block too few                            | not first fit, step 6 (round 1: refused to expand, 47)     |
| `Retiring.collect` frees one point early                                      | reused a unit retired at 4 with the clock at 3, step 23    |
| `OffsetHeap.alignedAllocate` ignores the head padding                         | not aligned as asked, step 1                               |
| `BitmapBlocks`' aligned search drops the phase                                | failed though an aligned gap fits, step 172                |
| `TlsfHeap.release` keeps the left neighbour's old tail entry                  | `deallocate` refused a live extent (debug check), step 130 |
| `TlsfHeap.release`: the right neighbour that takes the range keeps its offset | `largestFree` ≠ model, step 4                              |
| `TlsfHeap`'s complete aligned search needs one granule too many               | failed though an aligned gap fits, step 508                |
| `BitmapBlocks` frees one block and leaves its word full in the summary        | not first fit, step 29                                     |

A tenth bug, `TlsfHeap` leaving a node in its old class when its size
changes, makes a class list cyclic: the test then never ends, and only the
runner's `--test-timeout` stops it. The first-fit check is new in round 2.
Without it, the summary bug was caught only at seed 191, by an aligned
request that failed.

The equivalence tests (DbI §9.2) compare fast paths with fallbacks: the
one-block path against the run search, the word-parallel search for short
runs against the general one (5,000 random steps), `Retiring` at reached
points against its `void` baseline, `BitmapBlocks` against Phobos, and
`TlsfHeap` against `OffsetHeap` (the same placements, `largestFree` and
`available` after every step of 50 sequences, aligned requests included).

## Benchmarks (round 1)

Round 2's measurements ([below](#round-2-an-allocator-as-fast-as-the-c-one))
supersede these, on the same traces. AMD Ryzen 9 7940HX, LDC 1.43.0 (`-O3 -mcpu=native`, assertions live as in
`-b bench-exe`), clang 21.1.8 (`-O3 -DNDEBUG -march=native`), December 14,
2026, load average about 4 on 32 threads. Each figure is the median of
7 runs of a whole trace, in ns per operation (allocations and
frees together), from the `-b bench-exe` build. Fragmentation is computed the same way for every
allocator, from its placements: `1 − largest free gap / free units`, sampled
every 1,000 operations and averaged. The traces are steady-state churns:
allocate while under a target of live units, and free a random live
allocation otherwise.

| Workload (trace)                                                                       | Allocator               | ns/op | Failures | Fragmentation |
| -------------------------------------------------------------------------------------- | ----------------------- | ----: | -------: | ------------: |
| **textures**: 512 MiB heap, 64 KiB granule, 16–2048 px RGBA8, ~70 % live, 200 k ops    | C++ `RangeAllocator`    |  10.3 |        9 |        65.3 % |
|                                                                                        | `OffsetHeap`            |  19.0 |        9 |        65.3 % |
|                                                                                        | `BitmapBlocks!64K`      |  14.6 |       12 |        66.3 % |
|                                                                                        | Phobos `BitmappedBlock` |  19.3 |       12 |        66.3 % |
|                                                                                        | `DeviceMemory`          | 177.0 |       12 |        66.3 % |
| **roots**: 64 MiB heap, 16 B granule, 48–64 B roots and 1–16 KiB arrays, 1 M ops       | C++ `RangeAllocator`    |  11.3 |        0 |         0.9 % |
|                                                                                        | `OffsetHeap`            |  26.8 |        0 |         0.9 % |
|                                                                                        | `BitmapBlocks!16`       | 419.7 |        0 |         1.5 % |
|                                                                                        | Phobos `BitmappedBlock` | 783.8 |        0 |         1.5 % |
| **slots**: 65,536 descriptor slots, one each, ~30,000 live, 1 M ops                    | C++ `RangeAllocator`    |  10.4 |        0 |           0 % |
|                                                                                        | `OffsetHeap`            |  24.6 |        0 |           0 % |
|                                                                                        | `BitmapBlocks!1`        |  46.3 |        0 |           0 % |
|                                                                                        | Phobos `BitmappedBlock` |  41.3 |        0 |           0 % |
| **mixed**: 256 MiB heap, 256 B granule, 256 B–8 MiB log-uniform, ~85 % live, 300 k ops | C++ `RangeAllocator`    |  23.9 |     2058 |        86.3 % |
|                                                                                        | `OffsetHeap`            |  32.5 |     2058 |        86.3 % |
|                                                                                        | `BitmapBlocks!256`      | 320.0 |     1485 |        83.2 % |
|                                                                                        | Phobos `BitmappedBlock` | 598.1 |     1481 |        83.2 % |
|                                                                                        | `DeviceMemory` (64 KiB) | 176.6 |     2179 |        86.5 % |

`OffsetHeap` against C++, placement by placement: 0 of 100,381, 0 of
506,609, 0 of 515,000 and 0 of 150,123 differ. Round 1's token experiment
is `results/bench-token-variant.txt` (a scratch copy of `OffsetHeap` with
a `deallocateToken`); `results/bench-cpp.txt` and `results/bench-d.txt`
now hold round 2's runs.

What the numbers say:

- **`OffsetHeap` places exactly as the C++ allocator does** on all 1.27 M
  allocations. That is the strongest test of the port, and it makes the C++
  allocator a reference oracle.
- **Its cost over C++ is the currency, not the algorithm.** It needs 9–16 ns
  more per operation. A variant that frees by node index (the token the C++
  API returns) runs at 12.7–19.4 ns on the three light workloads and 25.3 ns
  on mixed, against 19–31 ns by extent in the same run. In the quieter of
  two runs it was 2–3 ns from C++. The runs are noisy (load average 4–5).
  The protocol has the client return the extent, so `deallocate` finds the node through an open-addressing table
  (2 × `maxAllocations` entries). With tens of thousands of live allocations
  that table misses the cache. Moving it inside the node pool or shrinking
  it would recover part of this. The rest would take changing the currency,
  for instance an opaque 32-bit `tag` in `Extent` that only the allocator
  that made it reads (Open problems).
- **Bitmaps are for slots and for large blocks.** At 64 KiB blocks
  (textures) `BitmapBlocks` is the fastest D allocator, 15 ns per operation.
  For one-slot descriptors it costs 42–46 ns, against 24 ns for `OffsetHeap`
  at the same placements. For 16-byte roots its run search costs 420 ns.
  The bitmap is the wrong structure there, and Phobos's is worse (530–780 ns).
  `OffsetHeap` handles every one of these workloads in 19–33 ns.
- **Fragmentation is a property of first fit against binning, not of the
  books.** On the `mixed` workload both bitmaps fail about 1,480 requests and
  the TLSF allocators 2,058. At 86 % against 83 % external fragmentation, the
  binned search leaves more small gaps. For descriptor slots and 64 KiB
  texture blocks the choice makes almost no difference.
- **`DeviceMemory`** (`libs/vulkan`), over a fake backend that grants one
  device allocation of the trace's capacity, places like `BitmapBlocks` on
  textures (the same first fit on a 64 KiB grid: the same failures and
  fragmentation) at 12× the cost, 177 ns per operation. Its run search tests
  one bit at a time, and every free walks the pool's chunks comparing
  `VkDeviceMemory` handles. On `mixed` its 64 KiB minimum block costs 121
  more failures than the 256-byte TLSF. Rebuilt from these blocks it would
  inherit the word-parallel search (Placement, below).

## P2 integration

P2's painter (`../p2-painter/src/painter.d`) now takes all three kinds of
space from P7. The integration is 46 lines of glue (a clock, a texture space,
three aliases) and about 60 changed lines in the painter:

```d
alias TextureAllocator = Retiring!(Bound!(TlsfHeap!Bytes, TexturePlacement), TimelineClock); // round 1: OffsetHeap
alias SlotAllocator    = Retiring!(BitmapBlocks!(1, Slots), TimelineClock);
alias FrameBytes       = FrameRing!(BumpRange!Bytes, framesInFlight, TimelineClock);
```

- **Textures.** `TexturePlacement` is a `Bound` space over the painter's
  512 MiB `TextureHeap`. `requirements` is `getTextureSizeAlign`, `place` is
  `createTexture` at the extent's offset, and `release` is `destroyTexture`.
  The heap's granule is the device's `textureHeapAlignment`. When the canvas
  replaces a texture (a new atlas page generation, a replaced image), the old
  one is retired at `timeline.value + 1`, the point of the submission being
  recorded, which might still copy into it. It is destroyed, and its range
  reused, once the timeline passes that point.
- **Descriptor slots** come from a `BitmapBlocks!(1, Slots)` over the 4,096
  slots, slot 0 being the placeholder. A replaced texture's slot retires at
  the same point, so no recorded draw reads a slot that has been rewritten.
- **Per-frame data** (staged texels, quad records, roots) comes from a
  `FrameRing` of two `BumpRange` arenas per `cpuVisible` heap (each heap
  doubled to keep the old size per arena). Each arena ends its frame at the
  frame's timeline point. `begin` waits for that point before emptying the
  arena again. The painter still waits for every frame, so the wait never
  blocks, but the ring is what lets a painter that stops waiting keep two
  frames in flight.
- `TimelineClock.completed()` is `queryTimeline` on Vulkan. On Metal, where
  P1's port has no query, it is the value last waited for.

**Pixels: unchanged.** `paint.sh` on lavapipe (Mesa 26.2.5), after
`oracle.sh` regenerated the references into `out/`, prints output identical
to P2's committed `results/painter-lvp.txt`, byte for byte: every frame of
13 recordings is exact, but for the two known exceptions (text-lab's loupe,
and one pixel off by 1 in the synthetic sRGB frame).
`results/p2-painter-lvp.txt` is the new run.

**Memory: flat.** `p2-painter --repeat 10` draws each whole recording ten
more times, uploads included. After every pass it reads back every frame
and compares it with the first pass's drawing (`same px`). From
`results/p2-repeat-lvp.txt`:

| Recording            | Pass | Textures | Heap in use (MiB) | Slots in use | Pending | Bump would hold (MiB) | Same pixels |
| -------------------- | ---: | -------: | ----------------: | -----------: | ------: | --------------------: | ----------: |
| terminal             |    1 |        3 |              10.0 |            5 |       4 |                  10.0 |     130/130 |
| terminal             |    2 |        3 |              10.0 |            5 |       4 |                  15.0 |     130/130 |
| terminal             |   10 |        3 |              10.0 |            5 |       4 |                  55.0 |     130/130 |
| text-demos-editorial |    1 |        8 |               3.5 |           15 |      14 |                   3.5 |         4/4 |
| text-demos-editorial |   10 |        8 |               3.5 |           15 |      14 |                  19.1 |         4/4 |
| text-demos-richtext  |   10 |        6 |              10.1 |           11 |      10 |                  55.5 |         4/4 |
| gallery-table        |   10 |        2 |               2.0 |            3 |       2 |                  11.0 |         4/4 |

The other nine recordings behave the same. In every recording, the heap in
use and the slots in use are the same after pass 1 and after pass 10, and
every repeated frame is the same as in pass 1. "Bump would hold" is the
total size of the textures made, which is what P2's bump allocator kept: it
grows by 1–5 MiB a pass, and P2 also took a fresh slot for every texture
it remade. At that rate the terminal recording would exhaust the 512 MiB
heap after about 100 repetitions. "Pending" are the
textures and slots retired at the last frame's point. They are collected
by the next allocation, which none of the frames makes once its textures
exist.

## Round 2: an allocator as fast as the C++ one

The owner's answers to round 1 set the target (decisions Q1 and Q2): range
allocators at least as fast as the C++ `RangeAllocator` on every trace,
designed for these workloads rather than copied, and a tag in the extent
only if no tagless design gets there. Round 2 measured first, then chose.

### What the traces ask for

From `./run.sh traces` (`results/traces.txt`). Sizes are in granules, the
allocator's unit of placement:

| Trace    | Granule |  Granules | Sizes p10 / p50 / p90 / max | At most 4 granules | Lifetime p50 (ops) | Peak live | Peak occupancy |
| -------- | ------: | --------: | --------------------------: | -----------------: | -----------------: | --------: | -------------: |
| textures |  64 KiB |     8,192 |             1 / 1 / 8 / 256 |             88.7 % |                836 |       966 |         83.7 % |
| roots    |    16 B | 4,194,304 |           3 / 4 / 4 / 1,024 |             90.0 % |             16,913 |    13,595 |         12.6 % |
| slots    |       1 |    65,536 |               1 / 1 / 1 / 1 |              100 % |             40,093 |    30,006 |         45.8 % |
| mixed    |   256 B | 1,048,576 |   3 / 195 / 12,249 / 32,766 |             13.4 % |                386 |       407 |         93.5 % |

No trace asks for an alignment above the granule; P2's textures do, and the
model tests cover it. Three traces are dominated by requests of one to four
granules. Only `mixed` is tight: up to 93.5 % of its space is live, so it is
the one where placement decides failures.

### Where round 1's time went

The benchmark now reads hardware counters around each replay, in both
languages (`src/bench_counters.d`, `bench_cpp/bench.cpp`). Instructions per
operation do not change with the machine's load, which was 5–17 during the
round; times and cycles do. All runs were pinned to one CPU with `taskset`,
and each results file records the load average.

At the start of round 2, `OffsetHeap` ran 229–295 instructions per
operation against the C++ allocator's 117–163, with the same placements.
The excess had four sources:

- **Bounds checks**, 50–60 instructions per operation: a build without them
  (`-b bench-exe-nobounds`, a diagnostic) ran 179–234. Eleven of them were
  the D replay loop's own; it now indexes unchecked, as the C++ loop does,
  and costs 6.7 instructions to the C++ loop's 12.
- **The offset-to-node hash**: freeing by the C++ token (`OffsetHeap by
tag`) saves 50–52 instructions and 4–9 ns per operation. The hash table
  (8 bytes per entry, two entries per possible allocation) also misses the
  cache: 1.4–1.9 last-level misses per operation on `roots` and `slots`,
  against 0.1–0.7 for C++.
- **`Ternary`**: every `deallocate` asked `owns`, and `Ternary`'s
  constructor is a call into the shared Phobos library, not inlined.
- **Reloads**: a store through a bookkeeping array may alias the
  allocator's own fields, so the compiler reloads each array's pointer and
  length after every store.

`results/perf-record.txt` shows the split by function: the C++ allocator
spends 14–42 % of its cycles in `allocate` and 35–62 % in `free`;
`OffsetHeap` spends 43–66 % in the replay loop, where its `deallocate` and
the hash lookup are inlined.

### The candidates

- **TLSF with boundary tags out of band (chosen).** The extent the client
  returns carries the range's length, so a used range needs no record at
  all. What a free needs is its neighbours: whether the range before it and
  the range after it are free, and which nodes they are. A table with an
  entry per granule answers both in one or two loads, with no tag and no
  hash.
- **Segregated size classes** (a slab or a bitmap run per size, composed
  with a general heap through `Segregator`). For `slots` a bitmap is
  exactly one size class. With the summary level below, `BitmapBlocks`
  runs 87 instructions per slot operation, a quarter fewer than TLSF, but
  takes as long (10.0 against 9.2 ns): its bit scans depend on each other.
  For `roots`, 90 % of requests are 3 or 4 granules, so slabs would turn
  most operations into bit operations. But slabs need pages from a heap
  under them, and this library's `Segregator` routes to two disjoint
  spaces. That would be a new combinator, and TLSF met the target without
  it. Deferred.
- **Buddy allocation** rounds each request up to a power of two. `mixed`
  draws sizes uniformly between powers of two, so its blocks would be 4/3
  of the bytes asked on average: the trace's 218 MiB live would need about
  291 MiB of its 256 MiB heap. It would fail constantly. Rejected.
- **Bin precision.** More sub-bins per power of two (`TlsfHeap!4`, `!5`)
  cost nothing measurable. They fail less on `mixed` (1,919 and 2,028
  against 2,058) but more on `textures` (19 and 11 against 9). The C++
  allocator's three bits also keep the placements identical to it, which
  makes the C++ allocator an oracle. Three bits stay the default.
- **Coalescing**: immediate, as in TLSF. Deferring it would make a free
  cheaper but leave fragmented lists for the allocations to search, on the
  trace that is already the tightest. `Retiring` already defers frees to
  timeline points, and immediate coalescing is what lets the models check
  completeness and `largestFree` exactly.
- **A tag.** `OffsetHeap` now offers the tagged currency as an optional
  pair, `allocate(n, out tag)` and `deallocate(e, tag)`, detected by
  `hasTaggedDeallocate`. It runs 170–236 instructions per operation;
  `TlsfHeap`, without a tag, runs 114–148. No tag is needed.

### The design: `TlsfHeap`

`src/range_alloc/tlsf_heap.d`, the same protocol, primitives and attributes
as `OffsetHeap`:

- **Only free ranges have nodes**, 16 bytes each, in a pool of
  `maxAllocations + 1` (free ranges always coalesce, so there are never
  more of them than live ones plus one). Taking the front of a free range
  moves its node's offset; only an exact fit releases it.
- **The boundary table** holds, for the first and the last granule of every
  free range, its node; every other entry is 0. A free of `[g, g + s)`
  reads entries `g − 1` and `g + s`, merges with what it finds and writes
  the merged range's two ends. The table is dense by default (4 bytes per
  granule). With `leafBits` set, it is paged: leaves made on first use, so
  its memory follows the part of the space in use, at 16–21 instructions
  more per operation.
- **The C++ bins and list order.** A node that heads its class and stays in
  it is not taken off and filed again; that leaves every list as the C++
  allocator's remove-and-insert does. Placements are the C++ allocator's on
  all 1.27 M allocations of the traces, and `OffsetHeap`'s under aligned
  requests too (`equivalence.tlsfHeapPlacesAsOffsetHeap`).
- **Masked indices.** The pool and the table are `MaskedArray`s
  (`host.d`): power-of-two arrays indexed through a mask, so an access
  costs one `and` instead of a bounds check, and an index that a broken
  invariant let out of range still lands in the array. Everything stays
  `@safe`; the mask is the one `@trusted` operation. The hot paths take the
  pool and the table as local copies, which keeps their pointers in
  registers.
- **`alignedAllocate` is complete**, in `OffsetHeap` too: when no range of
  `n + a − granule` exists, every free range of a class that could hold
  `n` is tried for an aligned fit.
- `deallocate` trusts the extent beyond its bounds and granule. A debug
  build also refuses an extent whose ends bound a free range, which is most
  double frees; round 1's `OffsetHeap` refused every double free, from its
  hash.

`BitmapBlocks` gained a summary level (a bit per full word of the bitmap),
so finding a free block skips full words 64 at a time, and one-block fast
paths. On `slots` it went from 646 to 87 instructions per operation.

### Results

`./run.sh bench 7`, December 14, 2026, load average 7.5–8.0, pinned to one
CPU, medians of 7 runs per operation (`results/bench-d.txt`,
`results/bench-cpp.txt`). Each cell is ns, instructions, and failed
allocations where any failed:

| Allocator            | textures          | roots           | slots          | mixed                  |
| -------------------- | ----------------- | --------------- | -------------- | ---------------------- |
| C++ `RangeAllocator` | 10.3, 127.0, 9    | 10.8, 122.5     | 10.1, 117.2    | 23.2, 162.9, 2,058     |
| **`TlsfHeap`**       | **9.7, 122.0, 9** | **10.5, 117.9** | **9.2, 113.7** | **21.8, 148.1, 2,058** |
| `TlsfHeap` paged     | 10.6, 138.5, 9    | 11.4, 134.7     | 14.8, 130.3    | 24.1, 168.5, 2,058     |
| `OffsetHeap`         | 18.1, 237.5, 9    | 25.6, 231.5     | 24.3, 220.5    | 32.5, 287.0, 2,058     |
| `OffsetHeap` by tag  | 14.1, 185.5, 9    | 16.7, 178.6     | 18.1, 170.1    | 28.3, 236.4, 2,058     |
| `BitmapBlocks`       | 13.2, 175.5, 12   | 474.0, 9,783.8  | 10.0, 86.6     | 297.2, 5,093.8, 1,485  |

The C++ figures include its replay loop's 12 instructions; the D figures
include the D loop's 6.7. Without either loop, `TlsfHeap` runs 107–142
instructions per operation and the C++ allocator 105–151.

What the numbers say:

- **The target is met on all four traces**, in time and in instructions,
  with the same failures on `mixed` (2,058) because the placements are the
  same. The time margins (3–9 %) are within what the load moves; the
  instruction margins (3–9 %) are not.
- **The design, not the language, closed the gap.** `TlsfHeap` does less
  work than the C++ allocator: no node for a used range, no node made for a
  split, no relinking of a node that stays in its class. That pays for what
  D adds in a checked build (live assertions, masked indices).
- **The cache is where `TlsfHeap` could lose.** It misses L1d less than the
  C++ allocator on three traces (1.0–2.6 against 1.4–3.4 per operation),
  but more on `mixed` (1.8 against 0.65), and it misses the last level more
  on `roots` (0.29 against 0.16) and `mixed` (0.36 against 0.02): the
  dense table spreads a heap's boundaries over more cache lines than the
  C++ allocator's recently used nodes. Fewer instructions pay for it on
  these traces.
- **The paged table misses the target** by 3–11 % in instructions: its two
  levels cost 16–21 instructions per operation. It is the choice when the
  books' size matters more than speed.
- **Bitmaps stay the tool for descriptor slots.** `BitmapBlocks` runs the
  fewest instructions on `slots` and matches C++'s time. P2 keeps it there.

### Bookkeeping

Host bytes per KiB managed, at the end of a run (per 1,024 slots for
`slots`):

| Allocator            | textures | roots |  slots | mixed | Formula                                                                                      |
| -------------------- | -------: | ----: | -----: | ----: | -------------------------------------------------------------------------------------------- |
| C++ `RangeAllocator` |     0.50 |  64.0 | 65,536 |   4.0 | 32 B × (2 × `maxAllocations` + 1)                                                            |
| `OffsetHeap`         |     0.63 |  80.0 | 81,920 |   5.0 | the C++ nodes and free list, and an 8-byte hash entry pair                                   |
| `TlsfHeap`           |     0.31 | 288.0 | 36,864 |  18.0 | 16 B × 2^⌈log2(`maxAllocations` + 1)⌉ + 4 B × 2^⌈log2(granules)⌉                             |
| `TlsfHeap` paged     |     0.31 |  67.1 | 35,074 |  18.0 | the same pool, a directory of 8 B × 2^⌈log2(⌈granules / 4,096⌉)⌉, and 16 KiB per leaf in use |
| `BitmapBlocks`       |    0.002 |   8.1 |    130 |  0.51 | a bit per block, and a bit per 64                                                            |

`TlsfHeap` needs less than the C++ allocator where the granule is large or
the space is small (textures, slots: 36 bytes per slot against 64), and
more where granules are small: 16 MiB of table for the 64 MiB `roots` heap
of 16-byte granules, 25 % of the space. Paged, the same heap costs 4.3 MiB,
about as much as the C++ allocator's 4 MiB.
Both arrays round up to powers of two
for their masks, which doubles the pool when `maxAllocations` is itself a
power of two (`roots` and `slots`: 65,536).

### P2 on `TlsfHeap`

`painter.d`'s texture allocator is now
`Retiring!(Bound!(TlsfHeap!Bytes, TexturePlacement), TimelineClock)`;
slots stay in `BitmapBlocks`, which runs fewer instructions there. Rebuilt
against the final code, `oracle.sh` and `paint.sh` on lavapipe and RADV
(Mesa 26.2.5) print output byte-identical to P2's committed
`results/painter-lvp.txt` and `results/painter-radv.txt`. `--repeat 10`
(`results/p2-repeat-lvp.txt`, `results/p2-repeat-radv.txt`) shows the same
flat heaps and slots as round 1, every repeated frame the same as in pass 1:
the placements did not change.

### What is left

- **Failing less than TLSF on `mixed`.** First fit fails 1,485 requests
  there against TLSF's 2,058, but `BitmapBlocks` pays 300 ns per operation
  for its run search at 256-byte blocks. A first-fit heap with a fast search
  (a tree of the largest free run per subtree, over the free ranges) could
  have both; it was not built, since the target only asks for no more
  failures than C++.
- **Books for small granules.** A heap of 16-byte granules pays 4 bytes of
  table per granule when dense. Paged it pays the C++ allocator's books but
  misses the speed target. A per-leaf summary, or entries of 16 bits when
  the pool is small, could narrow that.
- **Slabs for roots** (above): faster still for the small-request traces,
  with a combinator that takes pages from its parent.

## Round 3: a margin net of the harness

Round 2's comparison was unfair to C++. Its replay loop cost 12.0
instructions per operation and the D loop 6.7, so net of each loop
`TlsfHeap` only tied the C++ allocator on `textures`, `roots` and `slots`
(115.3 against 115.0, 111.2 against 110.5, 107.0 against 105.1).

### The measure

The C++ loop now does the D loop's work: raw pointers, an indexed store of
each allocation's offset instead of `std::vector::push_back` (which checked
its capacity every time), and a count of failures. Its empty cost fell to
6.1 instructions per operation; the D loop's is 6.6–6.8. Each benchmark
runs its loop over no allocator first, and both print net figures: the
allocator's median time and instructions less its own language's empty
loop's. The gross figures stay beside them.

The handles are not the same, and the net figures cannot make them so. The
C++ loop stores the allocator's 4-byte token (its empty loop stores a
constant 0); the D empty loop stores an 8-byte value that depends on the
request, and the D allocators' loops a 16-byte extent. What an allocator's
loop stores beyond its own empty loop stays in its net figure: for D, a
16-byte extent against the empty loop's 8 bytes, for C++ nothing more. The
difference counts against D.

### The changes

Each candidate was measured on its own; only what won is kept.

| Change                                                                                                | Net instructions per operation, textures / roots / slots / mixed | Kept |
| ----------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------: | ---- |
| Round 2's `TlsfHeap`                                                                                  |                                    115.4 / 111.2 / 106.9 / 141.5 | —    |
| A refiled node whose new size stays within its class's bounds (a table of class floors) skips `binOf` |                                    112.1 / 107.9 / 103.4 / 139.1 | yes  |
| `allocate` and `deallocate` test a zero length and the bounds in one unsigned compare each            |                                    109.2 / 105.0 / 100.4 / 136.5 | yes  |
| A branchless `binOf`                                                                                  |                                    125.3 / 119.8 / 114.4 / 151.3 | no   |

The branchless `binOf` lost because most sizes are below 8 granules, where
the branch is taken and cheap. The size-class slabs deferred in round 2
were not needed for the margin and stay deferred. No change moves a
placement: every trace still places as the C++ allocator does, with the
same failures. A planted bug in the new class-bounds test (`<=` for `<`)
is caught at seed 0 by the debug invariant that a taken range holds the
request.

### Results

`./run.sh bench 7`, December 17, 2026, after every pass of the review fixes
below, load average 0.5–2.5, pinned to one CPU, medians of 7
(`results/bench-d.txt`, `results/bench-cpp.txt`). Net figures first, gross
in brackets:

| Trace    | C++ ns      | `TlsfHeap` ns | C++ instructions | `TlsfHeap` instructions | Fewer instructions, net (gross) | Failures (both) |
| -------- | ----------- | ------------- | ---------------- | ----------------------- | ------------------------------: | --------------: |
| textures | 8.8 (10.0)  | 7.6 (8.9)     | 116.9 (122.5)    | 109.2 (115.8)           |                     6.6 (5.5) % |               9 |
| roots    | 9.0 (10.3)  | 7.8 (9.3)     | 112.5 (118.0)    | 105.0 (111.7)           |                     6.7 (5.3) % |               0 |
| slots    | 8.1 (9.0)   | 6.2 (7.1)     | 107.1 (112.7)    | 100.5 (107.2)           |                     6.2 (4.9) % |               0 |
| mixed    | 19.9 (21.8) | 18.3 (20.1)   | 152.9 (158.4)    | 136.4 (143.1)           |                    10.8 (9.7) % |           2,058 |

Every `TlsfHeap` placement is the C++ allocator's, on all four traces
(1,272,113 allocations), and `p7-bench --verify` reports RAL16 as holding on
each, its full verdict (all four traces, 7 runs in both languages). The
empty loops cost 0.9–1.9 ns in both languages, 5.6–5.7
instructions in C++ and 6.6–6.8 in D. `TlsfHeap paged` runs 132.7–172.3
net instructions, 13–24 % more than C++ (its frees check their leaves, and
every leaf access its leaf, since the review below); `BitmapBlocks` on
`slots` runs 72.7, 32 % fewer, in less time (7.7 against 8.1 ns). (The fourth pass's
`HostArray` books moved `BitmapBlocks`, `OffsetHeap` and the paged heap's
instructions a little; the dense `TlsfHeap` reaches its books through the
same views as before and runs the same instructions.)

The allocators' loops run the same instructions as on December 15 (C++
122.5, 118.0, 112.7 and 158.4 gross; `TlsfHeap` 115.8, 111.7, 107.2 and
143.1), but the C++ empty loop fell from 6.1–6.2 instructions to 5.6–5.7:
the same stores, one register reload fewer, after the edits around it
moved the register allocation. That raises every C++ net figure by 0.5 and
lowers the ratio by about 0.004. With December 15's empty loop the net
ratios are 0.938, 0.938, 0.944 and 0.896, still within 0.95. December 15's
run measured 109.2, 105.0, 100.5 and 136.4 against 116.4, 111.9, 106.5 and
152.3 net (5.6–10.4 % fewer), in 6.4–19.4 against 8.4–22.0 ns.

The books are unchanged from round 2: per KiB managed, 0.31, 288, 36,864
(36 bytes per slot) and 18 bytes for `TlsfHeap`, against the C++
allocator's 0.50, 64, 65,536 and 4. P2's choice did not change, and no
placement moved, so P2's pixel and `--repeat` results of round 2 stand.

### Review fixes

An adversarial review of round 3, in two passes, found bugs on paths the
traces never take. Each fix has a regression test (99 tests, 43 new), and
none costs the hot paths: `TlsfHeap.allocate` and `deallocate` run the same
instructions as before (115.8, 111.7, 107.2 and 143.1 gross on the four
traces, before and after each pass). The first pass:

- **Arithmetic that wrapped.** `BumpRange.expand` added the delta before
  checking it, so a huge delta moved the top back over live extents. The
  ceiling division `(n + granule - 1) / granule` wraps to 0 for `n` near
  `ulong.max`: `BitmapBlocks`, `OffsetHeap` and `TlsfHeap.alignedAllocate`
  then placed a zero-granule extent at a live offset (`TlsfHeap.allocate`
  was safe: its `size - 1` test rejects 0). The aligned searches narrowed the
  padding to the first multiple of the alignment to 32 bits before comparing
  it, so a padding of 2^32 granules became 0 and the base was returned
  misaligned. Each now rounds with `granulesOf` or `tryRoundUp`, compares in
  64 bits, and narrows only what fits; the constructors require the space to
  fit in 64-bit offsets. The hot paths keep their one compare: a wrapped
  sum in `allocate` leaves a size below one granule, which the existing
  `size - 1` test rejects, and in `deallocate` the extent's checked length
  cannot wrap.
- **`MaskedArray`.** It was copyable and exposed its slice, so a copy
  outlived a dispose; `hostMake` multiplied `n * T.sizeof` and
  `hostMakeMasked` doubled its length without overflow checks. It is now an
  owner that cannot be copied, with a bounds-checked `opIndex`; the hot
  paths borrow a `MaskedView` (`return scope`) that indexes through the
  mask. A view of an empty array has a null pointer and a zero mask, so any
  index faults at address 0, which D's `@safe` counts on for every null
  dereference (`T.sizeof` is bounded by the guard page). Sizes that do not
  fit are refused. (The second pass made the view `@system`, below.)
- **`Bound` placed objects for failed requests.** The descriptor path
  evaluated `space.place(e, d)` before testing `e`, so an exhausted parent
  still created a texture at offset 0 and leaked it. It now returns before
  placing; a counting space asserts no placement happens.
- **`Retiring.collect` lost what the parent refused.** Over a `BumpRange`,
  freeing the older of two retired extents fails, and `collect` dropped it
  anyway. Refused entries now stay queued, in order; `collect` passes over
  the due ones again while a pass frees something (a LIFO parent takes the
  older extent once the newer is back), and `refused` counts the rest.
- **`AllocatorList`.** A configuration whose spaces' offsets do not fit in
  64 bits (stride 2^63, three spaces) no longer compiles; the books were made
  both or neither (the list now keeps its spaces inline); a new space for an aligned request is asked for the
  padding from its own base, not `n + a`, so a full-stride request at an
  alignment the base already has fits; and a space that hands out an extent
  past its stride stops the program.
- **Capability traits.** Each now checks the exact signature: argument and
  result types (a `uint` count or a by-value `expand` is not a capability)
  and `ref` for `expand`'s extent.
- **The benchmark gates itself.** `p7-bench --verify`, which
  `./run.sh bench` runs, checks RAL16 per trace and exits 1 when it fails;
  every allocator's placement mismatches are printed, not only zeros; trace
  and offsets files must be whole; and the C++ figures are written at full
  precision instead of one decimal.

The second pass found what the first left open:

- **`Retiring` over `Bound` released a texture twice.** `Bound.deallocate`
  destroyed the object, then asked the parent for the extent; a `BumpRange`
  parent refused the older extent, `Retiring` kept it queued, and the retry
  destroyed the object again. `Bound` now returns the extent first and
  releases only once the parent took it (no allocation runs between the
  two). A retirement refused at a point already reached was handed back as
  `false` and forgotten; it is queued like a refused due entry. `Retiring`'s
  module documents the worst case of retries: `d` extents of a LIFO parent
  retired oldest first take `d` passes, O(d²) parent calls.
- **A `MaskedView` could outlive its array in `@safe` code.** `return scope`
  keeps a view in its owner's scope, not from a `hostDispose` in that scope.
  Borrowing a view is now `@system`; `TlsfHeap` borrows only its own books,
  which live from its constructor to its destructor, through two private
  `@trusted` accessors, into locals of one call.
- **`AllocatorList` trusted the factory's size.** A space larger than its
  stride (stride 16, spaces of 24) let `expand` grow an extent into the next
  space's offsets. A new space must now hold at least the request and at
  most the stride (`atLeast <= available <= stride`), or it is destroyed
  again, and `expand` never passes the stride, whether or not the space
  can say its size.
- **`BumpRange`'s LIFO stopped at aligned padding.** Returning an aligned
  extent moves the top to its offset, so the padding before it stays in use
  and the extents before the padding return only with `deallocateAll`. The
  range keeps no record of padding; the contract (RAL7) now says so, and the
  model checks it: the newest extent returns exactly when its occupied end
  is the top, which only padding can put past it.
- **Exact signatures, by introspection.** The traits accepted
  `allocate(double)` and `expand(ref const Extent, double)`, which the call
  with `ulong`s compiles against. They now inspect each overload's parameter types,
  storage classes and result (`Parameters`, `ParameterStorageClassTuple`,
  `getOverloads`); a member that is only a forwarding template is still
  judged by the call it accepts.
- **The verifier's false passes.** `--verify` without `--replay`, with a
  `--traces` filter that matches nothing or some, or with other than 7 runs
  in either language reported RAL16 as holding. Only all four traces at 7
  runs give the verdict (exit 0); a failure exits 1, a filtered or shorter
  run exits 3 with a verdict of its own. A counter that read 0, a
  non-positive net baseline, or a trace whose header or operation ids do
  not fit the arrays the replays index unchecked, fails or stops the run in
  both languages. The C++ side records its run count.

The third pass found what the second left open:

- **References into a `MaskedArray` outlived it.** The owner's `opIndex`
  returned a `ref`, so `@safe` code could keep `&a[0]` past a
  `hostDispose`; nulling a bare slice in `hostDispose` cannot reach its
  copies either. The owner now reads elements by value and writes them with
  `opIndexAssign`, and disposing or growing a bare slice is `@system`: each
  allocator does it for its own private books in a `@trusted` call. Negative
  compile tests cover both.
- **A heap destroyed under its last object.** `Bound` returns the extent
  before releasing the object, and `AllocatorList.deallocate` could destroy
  the emptied space's heap in that call, before the release. The list now
  only marks the space; its next operation (or `trim`) drops it. A
  regression logs the order over two spaces: the object, then its heap.
- **A failed placement kept the padding.** `Bound` undoes a failed
  placement with `deallocate`, and a `BumpRange` kept the padding of the
  aligned request it undid (31 units free became 16). The range now
  remembers the top before its last allocation, so returning that
  allocation restores it, padding included: a failure acquires nothing.
  Padding before older extents still stays (RAL7, one level).
- **Capability traits.** A template with fixed wrong parameters
  (`allocate(T = void)(double)`) passed as a forwarding template, and
  `@disable`d, `immutable`-receiver and variadic overloads passed as exact.
  Overloads that cannot be called as the primitive are rejected, every
  primitive must also be callable on a mutable receiver with the protocol's
  types, and a template counts only if it refuses a `double` for any
  `ulong` and, for `expand`, an rvalue or `const` extent, as its target
  would.
- **`Retiring!(Bound!(…), void)` had no `deallocate`.** The clockless
  baseline forwarded through `ForwardPrimitives`, which speaks extents. It
  now forwards a non-extent parent's primitives in its own currency; a
  matrix test compares the members of five bindings with and without it.
- **Failed counter reads in a median.** A run whose instruction count could
  not be started, stopped or read counted as zero, and a median of seven
  with three zeros still looked valid. Each run now records whether its
  count was read, in both languages (the C++ results carry the flag), and
  one failed run fails the trace. The readers also refuse an id allocated
  twice, or freed before its allocation or twice, so the allocations fit
  the offsets the replays store unchecked.
- **Completeness with its exceptions.** RAL9 now names the live-allocation
  cap as a failure condition, RAL15 a paged heap's host refusing a leaf;
  each has a test.

The fourth pass found what the third left open, and a self-review of
every composition followed it:

- **`.tupleof` reached the books.** It reads private fields from `@safe`
  code, so a slice copied out of an allocator's books outlived their
  disposal, and `AllocatorList.space` returned a reference into slots its
  destructor frees. Every allocator's books are now a `HostArray` (or a
  `MaskedArray`): a `void*` and a length (or mask) in `@system` fields,
  which `@safe` code can neither read nor write, not even through
  `.tupleof` (the recipe sets `-preview=systemVariables`). Elements are
  read by value and written in place, checked; references and slices are
  `@system`, reached only through each allocator's private `@trusted`
  accessors. A paged heap's leaf table holds `void*`, so no value read
  yields a leaf, and the table itself is a `@system` field. `space` is
  `@system`. A test module outside the package checks the review's two
  sequences, writes through `.tupleof`, and that no allocator's fields,
  nested, hold a slice or a typed pointer.
- **A failed placement lost earlier undo state.** `Bound` undid it with
  `deallocate`, which in a `BumpRange` cleared the record of the previous
  allocation. A parent made of plain values (`BumpRange`, a `FrameRing` over
  a plain clock, either inside `StatsCollector` or a clockless `Retiring`)
  is now copied before each allocation and restored from the copy; any
  other parent must take the extent back, and a refusal halts. A test runs
  the same sequence with and without the failed placement and compares.
- **A parent that cannot undo.** `Bound` accepted a `FrameRing` (no
  `deallocate`) and lost a unit per failed placement; now restored whole.
  A parent that is neither plain values nor has `deallocate` no longer
  compiles under `Bound`.
- **Template primitives.** Probing which calls a template accepts let
  through `ref ulong` requests (whose `ExtentOf` cannot even be formed), a
  `ref` extent and variadic tails. Templates no longer count as primitives
  at all; `Retiring` declares exact non-template forwarders (and a template
  only for `Bound`'s described objects, which is no primitive).
- **A pending drop on the empty extent.** `AllocatorList.deallocate` of the
  empty extent dropped a pending space. The empty extent and a refused free
  now change nothing; the module names the operations that drop: the next
  allocation, successful free of a nonempty extent, `deallocateAll`,
  `trim` and the destructor, never a query or `expand`.
- **Every pair, two deep.** `tests_compose.d` puts each of `StatsCollector`,
  a clocked and a clockless `Retiring` and `Bound` over each of nine
  allocators (the four blocks, a paged heap, `FrameRing`, `AllocatorList`,
  `Segregator`, `FallbackAllocator`), and each of those four over each
  result: every composition compiles, or is one the library refuses on
  purpose (`Retiring` over a parent with no `deallocate`, a combinator over
  a `Bound`). For each that compiles it checks that `ExtentOf` forms, that
  the empty extent's free changes nothing, and that every extent returns,
  newest first. Except over an `AllocatorList`, whose `available` grows as
  it makes spaces on demand, it also checks that failed requests (a huge
  one, and placements the space refuses) change no `available`, and that
  `available` ends as it began.

The fifth pass found two more:

- **A view's fields.** `MaskedView`'s pointer and mask were ordinary
  fields: `@safe` code could default-construct a view, set both through
  `.tupleof` and write past the memory they described. They are `@system`
  now, and the constructor is private and `@system`. `tests_safety.d`
  refuses each field's write and the whole sequence from outside the
  package, and checks by introspection that every type with a `@trusted`
  member either has only `@system` fields (`HostArray`, `MaskedArray`,
  `MaskedView`) or is on an audited list whose comment says why its
  ordinary fields cannot take a `@trusted` access out of bounds (the heaps,
  `Retiring`, `AllocatorList`), and that no other type has one.
- **Capabilities detected by hand.** A clocked `Retiring` looked for its
  parent's `deallocate` and `alignedAllocate` by whether a call compiled,
  and for `deallocateAll` and `empty` by name, so it re-advertised a
  template `deallocate` or a `ref ulong` template `alignedAllocate` the
  traits reject, and called it. Every combinator now detects its parents'
  primitives through the traits only; `hasPrimitiveIn` is the same check in
  a parent's own currency, for a `Bound` parent. A matrix test runs a
  parent whose other primitives are all malformed through every combinator,
  one and two deep, and finds each with exactly the primitives it has over
  the parent without them.

A second reviewer found two more holes, and a pass over every `@trusted`
in the package followed:

- **A paged heap wrote through a null leaf.** A paged heap makes its first
  and last leaves and the ones its boundaries need. `deallocate` of an
  extent in a leaf never made (no extent the heap handed out lies there)
  reached `asLeaf` with a null entry and wrote up to a leaf's size past
  address 0: more than the guard page D's `@safe` counts on, since a leaf
  is 16 KiB at `leafBits` 12 and 64 MiB at 24. A free whose first or last
  granule lies in an unmade leaf is now refused, and `asLeaf` halts on a
  null entry; the other paths only read entries through a null check, or
  make the leaves before they write. The dense heap is untouched.
- **Books returned to the wrong host.** `hostDispose` and `hostGrow` of a
  `HostArray` or `MaskedArray` wrapped the host's `deallocate` in
  `@trusted`, so `@safe` code could `free` GC memory through `Mallocator`;
  they are `@system` now. A stateful host was a public field `@safe` code
  could swap after the books were made from it, and the books themselves
  could be replaced or swapped with another allocator's through
  `.tupleof`. The host and every book are now `@system` fields, reached by
  each allocator's code through private `@trusted` accessors (`books`,
  `bits_`, `nodes_`, …). `tests_safety.d` refuses each sequence, with
  `@system` controls, checks that every book of every audited allocator is
  `@system`, and lists the package's free `@trusted` functions and lambdas
  with what each relies on.
- **Smaller.** `Segregator.expand` added the delta before comparing it with
  the threshold; it subtracts now. A private exact overload counted as a
  primitive beside a public template; only public overloads count. A
  clocked `Retiring` forwarded `allocateAll` and `expand` without
  collecting what was due first; it collects, as `allocate` does.

Its second pass found two more, and the audit was widened to every way
code runs (constructors, copies, assignment, destructors, hooks that throw,
elements with destructors):

- **A constructor called again.** `@safe` code may call `__ctor` on a live
  allocator. Its stateful-host constructor assigned the new host before
  making books, so a host that threw left the old books paired with the
  new host, to be freed through it. Every constructor of an allocator with
  books now halts if it already holds some; a first construction whose host
  throws midway holds only that host's books.
- **Destructors on garbage.** `hostMake` initialized its elements by
  assignment, which runs `opAssign` or the destructor on the host's
  uninitialized bytes: reachable through a `Retiring` of a binding whose
  handle has a destructor. (The third pass replaced this pass's fix:
  such types are refused, below.)
- **Hooks that throw.** A `place` that throws now rolls the parent back,
  as a failed one does; a `Retiring` collection takes each entry out of its
  slot before the parent sees it, so a `release` that throws cannot leave
  the entry queued to be returned again.
- **Hosts.** `hostMake` refuses a host whose declared alignment is below the
  element type's (at compile time) and memory not aligned for it (at run
  time), and documents that a host must hand out memory it keeps no other
  reference to. `hostAdopt` is gone.

Its third pass found that supporting elements with destructors opened two
more holes: a `@system` destructor ran inside the `@trusted` disposal, and
a throwing one destroyed elements twice. Rather than patch each case, the
class is closed:

- **Only plain values.** A book element, a binding's handle (which a
  `Retiring` queues) and a stateful host allocator must be plain values
  (`isPlainValue`): no destructor, postblit, copy constructor or
  assignment operator, so copying, overwriting or freeing one runs no code.
  `HostArray`, `MaskedArray`, `hostMake` and friends, and `Retiring`'s
  queue refuse anything else at compile time; a handle is a value (a
  texture id, a slot, a pointer) and `release` is the explicit hook. P2's
  handle, a `Texture*`, is plain. Disposal frees memory only.
- **No user code inside `@trusted`.** Each `@trusted` site now only reads
  `@system` fields, computes an address or casts bytes; the books go back
  to their host through `disposeBooks`, which calls the host's
  `deallocate` inside `@trusted` only for `Mallocator` and `GCAllocator`
  and otherwise with the host's own attributes (a host whose free is
  `@system` makes the allocator's destructor `@system`). Constructors
  assign the host outside `@trusted`. `AllocatorList` keeps its spaces
  inline, as `Segregator` keeps its parents, so it has no books and no
  `@trusted` code. A queue whose items hold pointers registers its ring
  with the GC, so what a queued handle points to stays alive.
- **Throwing hooks.** When a parent's free throws during a collection, the
  queue now closes around the entry it lost, so `pending`, `nextPoint`,
  `empty` and the next `collect` count only real entries.

`tests_safety.d` turns the probes into types that do not compile, keeps a
positive test of pointer handles queued past a GC collection, and lists
every `@trusted` site with why no user code runs in it.

### What is left

- **The dense table for small granules**, 16 MiB of books for the 64 MiB
  `roots` heap. 16-bit entries would halve it only for pools of fewer than
  65,535 free ranges, and `roots` allows 65,536 allocations; the paged table
  costs C++'s memory but not its speed. Not solved.
- **Slabs for the 1–4-granule requests** would widen the margin on `roots`
  and `slots`; with a margin of 6.2–6.7 % already, they were not built.

## A 2D extent (sketch, not built)

Glyph atlases and shadow maps allocate rectangles. The protocol stretches to
2D if the extent stays a number pair and the unit is part of the type:

```d
struct Extent2(Unit) { uint x, y, width, height; }      // texels of one page
struct ShelfPacker(Host = Mallocator)                    // shelves of a fixed set of heights
{
    enum ulong alignment = 1;
    Extent2!Texels allocate(uint w, uint h);             // first shelf that fits, else a new one
    bool deallocate(Extent2!Texels e);                   // frees within a shelf; an empty shelf is merged
    Ternary owns(Extent2!Texels e);
    ulong available();                                   // free texels, not the largest rectangle
}
```

Every combinator that routes by size (`Segregator` by area or height) or by
`owns` (`FallbackAllocator`) works as it is, generic over the extent type.
`AllocatorList` makes a new atlas page per space, with the page index in the
high bits of `x`. `Retiring` and `Bound` need nothing new: a glyph page's
rectangle retires at the frame that last sampled it, and `Bound`'s space
turns it into UV coordinates. Only `isRangeAllocator` would widen, to
`allocate(Size)`. The capability traits are already written over the
currency (`ExtentOf!A`).

## Placement

**A new small package, `sparkles:range-alloc`**, depending on Phobos alone:
round 1 recommended it, and the owner decided it (Q2). Until the library
slice (R1), the code stays here.

- **Not `sparkles:base`.** Base holds what most packages need (`Buffer`,
  text, `Expected`). Range allocators serve three consumers at most: the
  RHI, `libs/vulkan` and atlases. Base is also where `@nogc` host memory
  lives. These allocators sit on top of it (a `Mallocator`-shaped host
  parameter), not beside it.
- **Not inside the RHI.** The algorithms are RHI-agnostic by construction.
  Only `Bound`'s spaces and the clocks name RHI types, and those few lines
  (`TexturePlacement`, `TimelineClock`: 50 lines in P2) belong in the RHI,
  which would depend on the package. `libs/vulkan` needs the same algorithms
  today and must not depend on the RHI.
- **What moves:** `range_alloc/*` as it is, with the model tests as its test
  suite and the trace benchmark as a `@benchCases` matrix. The C++ oracle
  stays a research artifact.

### `DeviceMemory` rebuilt from these blocks (sketch)

`libs/vulkan`'s `DeviceMemory` (`VKM1`–`VKM13`) is a hand-rolled
composition. Pools per memory type and tiling become an array of
`AllocatorList`s, chunks become spaces, and the bitmap becomes
`BitmapBlocks`:

```d
struct ChunkFactory { DeviceMemoryBackend* backend; uint type; /* create: vkAllocateMemory + map; destroy: free */ }
alias Pool   = AllocatorList!(BitmapBlocks!(64 << 10), ChunkFactory, 4096 /* maxMemoryAllocationCount */);
alias Pooled = StatsCollector!Pool;                                     // VKM12's TypeStats
alias Memory = Segregator!(dedicatedThreshold, Pooled, DedicatedList);  // VKM8: large or dedicated
// DeviceRegion = Bound!(Memory, ChunkSpace): the extent's space index -> VkDeviceMemory,
//                its offset -> the mapped bytes (VKM3's host slice).
// FrameArena   = FrameRing!(BumpRange!Bytes, frames, FenceClock)       // VKM10
```

What `DeviceMemory` does by hand, the blocks already have: one spare empty
chunk (`AllocatorList` keeps one, as `VKM7` does), O(1) routing of a free to
its chunk (the space stride, where `DeviceMemory` walks every chunk of the
pool comparing `VkDeviceMemory` handles), and live-region accounting. It
would gain `Retiring` at fence points for free, and `OffsetHeap` as a drop-in
for pools whose sizes vary widely. The block size, the separate pools per
tiling and the dedicated path stay as they are. The routing by memory type
(`chooseType`) stays outside, in front of the array.

## Surprises

- **The equivalence to the C++ allocator was exact the first time.** Porting
  "step for step" was enough. The interesting failures were in the tests:
  an extent that `owns` routes by length in `Segregator` (as in Phobos), not
  by space.
- **`Ternary t = a.owns(e)` accepts a `bool owns`.** `Ternary` has a
  constructor from `bool`, so the obvious detection trait over-accepts. The
  traits check `is(typeof(a.owns(e)) == Ternary)` instead, and a
  signature-mismatch test pins it (DbI §9.3).
- **Phobos's `Region`-style LIFO is a moving target.** After the newest
  extent is freed, the next newest is freeable only if no alignment padding
  separates it from the top. The model has to track the top, not "the last
  extent".
- **`owns` cannot mean "is live" cheaply.** A bitmap cannot tell one
  allocation from two adjacent ones, so `owns` keeps Phobos's region meaning
  ("lies in my space"), which is also the only question the routers ask.
  `OffsetHeap.deallocate` does know liveness (its table) and returns `false`
  for a double free.
- **Phobos's `BitmappedBlock` sorts its bits the other way** (MSB first) and
  keeps its bitmap in front of the payload. It still places exactly as
  first fit does, so the comparison measures from its first block.

## Open problems

- **The currency's cost** (round 1) is solved without a tag: `TlsfHeap`
  frees from the extent alone at or under the C++ allocator's cost (Round
  2).
- **`alignedAllocate` was incomplete by `a − granule` units** in round 1.
  Both heaps now fall back to every free range that could hold `n` when the
  quick search fails, and the models check completeness.

- **One clock per `Retiring`.** Points must not decrease, which is one
  timeline. A second queue (a copy queue's timeline) needs a second
  `Retiring`, or a queue keyed by clock as P6's `RetireQueue` does.
- **Device loss.** `Retiring` waits for points a lost device never reaches.
  P6's answer (hold everything until the device is drained, then release) is
  `deallocateAll` after `waitIdle`. It is not yet wired as a hook.
- **Thread safety.** None of these is shared; the RHI's command recording is
  multi-threaded. Per-thread `FrameRing`s cover roots and instances.
  Textures and slots would need a lock (`sparkles.base.sync`) or a
  `SharedRangeAllocator` shell.
