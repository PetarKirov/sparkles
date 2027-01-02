/**
Equivalence tests: two ways to the same answer.

$(UL
$(LI `BitmapBlocks` against Phobos's `BitmappedBlock` over never-touched
    `mmap`ped address space: the same requests, the same placements.)
$(LI `Retiring` whose clock has passed every point against its parent:
    deferring to a reached point is freeing now.)
$(LI `TlsfHeap` against `OffsetHeap`: the same bins and list order, kept by a
    boundary table instead of a neighbour list and a hash, so the same
    placements, dense and paged, aligned requests included.)
)

`traces_test` compares both heaps with the C++ allocator.
*/
module sparkles.range_alloc.equivalence_test;

import std.experimental.allocator.building_blocks.bitmapped_block : BitmappedBlock;
import std.experimental.allocator.mallocator : Mallocator;
import std.experimental.allocator.mmap_allocator : MmapAllocator;
import std.format : format;

import sparkles.range_alloc;
import sparkles.range_alloc.model_test : Rng, sequences, steps;

@("equivalence.bitmapBlocksVsPhobosBitmappedBlock")
@system
unittest
{
    enum blockSize = 4096;
    foreach (seed; 0 .. 50)
    {
        auto phobos = BitmappedBlock!(blockSize, 8, MmapAllocator)(64 << 20);
        // Phobos puts its bitmap in front of the payload; the payload's first
        // block is the offset origin, and its block count our capacity.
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
                assert(cast(ulong)(p.ptr - origin) == e.offset, format("seed %s step %s: n %s at %s, Phobos %s",
                    seed, step, n, e.offset, p.ptr - origin));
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
    }
}

// The same random requests and frees to `a` and `b`, which must answer alike.
private void sameAnswers(alias freeA, A, B)(ref A a, ref B b, ulong largest, ulong seed, size_t steps)
{
    auto rng = Rng(seed);
    ExtentOf!A[] live;
    foreach (step; 0 .. steps)
    {
        string where() => format("seed %s step %s", seed, step);
        if (rng.chance(55) || live.length == 0)
        {
            const n = 1 + rng.below(rng.chance(20) ? largest : largest / 128);
            const aligned = rng.chance(20);
            const al = 256UL << rng.below(6);
            const x = aligned ? a.alignedAllocate(n, al) : a.allocate(n);
            const y = aligned ? b.alignedAllocate(n, al) : b.allocate(n);
            assert(x == y, where ~ format(": %s and %s", x, y));
            if (x)
                live ~= x;
        }
        else
        {
            const i = cast(size_t) rng.below(live.length);
            assert(freeA(a, live[i]) && b.deallocate(live[i]), where);
            live[i] = live[$ - 1];
            live = live[0 .. $ - 1];
        }
        assert(a.available == b.available, where ~ ": available");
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
        auto deferred = Retiring!(TlsfHeap!Bytes, Ahead)(TlsfHeap!Bytes(0, 1 << 20, 100, 16), Ahead());
        auto plain = TlsfHeap!Bytes(0, 1 << 20, 100, 16);
        sameAnswers!((ref a, e) => a.deallocate(e, 1) && a.pending == 0)(deferred, plain, 100_000, seed, 2000);
    }
}

@("equivalence.tlsfHeapPlacesAsOffsetHeap")
@safe
unittest
{
    foreach (seed; 0 .. sequences / 4)
    {
        auto dense = TlsfHeap!Bytes(0, 4 << 20, 300, 256);
        auto offset = OffsetHeap!Bytes(0, 4 << 20, 300, 256);
        sameAnswers!((ref a, e) => a.deallocate(e))(dense, offset, 1 << 20, seed, steps);
        assert(dense.largestFree == offset.largestFree);

        alias Paged = TlsfHeap!(Bytes, Mallocator, 3, 6);
        auto paged = Paged(0, 4 << 20, 300, 256);
        auto again = OffsetHeap!Bytes(0, 4 << 20, 300, 256);
        sameAnswers!((ref a, e) => a.deallocate(e))(paged, again, 1 << 20, seed, steps);
    }
}
