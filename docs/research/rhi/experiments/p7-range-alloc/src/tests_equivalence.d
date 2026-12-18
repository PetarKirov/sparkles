/**
Equivalence tests (DbI guidelines §9.2): two ways to the same answer.

$(UL
$(LI `BitmapBlocks` against Phobos's `BitmappedBlock` over never-touched
    `mmap`ped address space, as the allocator guideline's GPU showcase sets
    it up: the same requests, the same placements.)
$(LI `Retiring` whose clock has passed every point against its parent
    (and its `void` baseline): deferring to a reached point is freeing now.)
$(LI `TlsfHeap` against `OffsetHeap`: the same bins and list order, kept by
    a boundary table instead of a neighbour list and a hash, so the same
    placements.)
)

The C++ `HeapAllocator` against `OffsetHeap` is in the benchmark
(`p7-bench --equivalence`), which replays the same traces in both languages.
*/
module tests_equivalence;

import std.experimental.allocator.building_blocks.bitmapped_block : BitmappedBlock;
import std.experimental.allocator.mmap_allocator : MmapAllocator;
import std.format : format;

import range_alloc;
import tests_model : Rng, sequences, steps;

@("equivalence.bitmapBlocksVsPhobosBitmappedBlock")
@system
unittest
{
    enum blockSize = 4096;
    foreach (seed; 0 .. 50)
    {
        auto phobos = BitmappedBlock!(blockSize, 8, MmapAllocator)(64 << 20);
        // Phobos puts its bitmap in front of the payload; the payload's
        // first block is the offset origin, and its block count our capacity.
        const first = phobos.allocate(1);
        const origin = first.ptr;
        phobos.deallocate(cast(void[]) first);
        size_t blocks;
        while (phobos.allocate(blockSize) !is null)
            ++blocks;
        phobos.deallocateAll();

        auto ours = BitmapBlocks!blockSize(0, blocks * blockSize);
        auto rng = Rng(seed);
        static struct Live
        {
            void[] p;
            Extent!Bytes e;
        }

        Live[] live;
        size_t differing, steps;
        foreach (step; 0 .. 3000)
        {
            if (rng.chance(55) || live.length == 0)
            {
                // Texture-like sizes: 4 KiB .. 2 MiB, mostly small.
                const n = 1 + rng.below(rng.chance(80) ? 64 << 10 : 2 << 20);
                auto p = phobos.allocate(n);
                const e = ours.allocate(n);
                assert((p is null) == !e, format("seed %s step %s: one failed, one did not (n %s)", seed, step, n));
                if (p is null)
                    continue;
                ++steps;
                if (cast(ulong)(p.ptr - origin) != e.offset)
                    ++differing;
                live ~= Live(p, e);
            }
            else
            {
                const i = cast(size_t) rng.below(live.length);
                assert(phobos.deallocate(live[i].p));
                assert(ours.deallocate(live[i].e));
                live[i] = live[$ - 1];
                live = live[0 .. $ - 1];
            }
        }
        assert(differing == 0, format("seed %s: %s of %s placements differ", seed, differing, steps));
    }
}

@("equivalence.retiringAtReachedPointsIsTheParent")
@safe
unittest
{
    static struct Ahead
    {
        ulong completed() const @safe pure nothrow @nogc => ulong.max;
    }

    foreach (seed; 0 .. 50)
    {
        auto rng = Rng(seed);
        Retiring!(OffsetHeap!Bytes, Ahead) deferred;
        deferred.parent = OffsetHeap!Bytes(0, 1 << 20, 100, 16);
        Retiring!(OffsetHeap!Bytes, void) baseline;
        baseline.parent = OffsetHeap!Bytes(0, 1 << 20, 100, 16);
        Extent!Bytes[] live;
        ulong point;
        foreach (step; 0 .. 2000)
        {
            if (rng.chance(55) || live.length == 0)
            {
                const n = 1 + rng.below(20_000);
                const a = deferred.allocate(n), b = baseline.allocate(n);
                assert(a == b, format("seed %s step %s", seed, step));
                if (a)
                    live ~= a;
            }
            else
            {
                const i = cast(size_t) rng.below(live.length);
                assert(deferred.deallocate(live[i], ++point));
                assert(baseline.deallocate(live[i]));
                assert(deferred.pending == 0);
                live[i] = live[$ - 1];
                live = live[0 .. $ - 1];
            }
            assert(deferred.available == baseline.available);
        }
    }
}

@("equivalence.tlsfHeapPlacesAsOffsetHeap")
@safe
unittest
{
    // With the C++ bins, TlsfHeap and OffsetHeap (the C++ port) place every
    // range at the same offset, `allocate` and `alignedAllocate` alike.
    foreach (seed; 0 .. sequences / 4)
    {
        auto rng = Rng(seed);
        auto t = TlsfHeap!Bytes(0, 4 << 20, 300, 256);
        auto o = OffsetHeap!Bytes(0, 4 << 20, 300, 256);
        Extent!Bytes[] live;
        foreach (step; 0 .. steps)
        {
            const where = format("seed %s step %s", seed, step);
            if (rng.chance(55) || live.length == 0)
            {
                const n = 1 + rng.below(rng.chance(20) ? 1 << 20 : 8192);
                const aligned = rng.chance(20);
                const al = 256UL << rng.below(6);
                const a = aligned ? t.alignedAllocate(n, al) : t.allocate(n);
                const b = aligned ? o.alignedAllocate(n, al) : o.allocate(n);
                assert(a == b, where ~ format(": TlsfHeap %s, OffsetHeap %s", a, b));
                if (a)
                    live ~= a;
            }
            else
            {
                const i = cast(size_t) rng.below(live.length);
                assert(t.deallocate(live[i]) && o.deallocate(live[i]), where);
                live[i] = live[$ - 1];
                live = live[0 .. $ - 1];
            }
            assert(t.largestFree == o.largestFree && t.available == o.available, where);
        }
    }
}
