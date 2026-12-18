/**
Model-based property tests: random operation sequences, each step checked
against a trivial model — the set of live intervals, kept as a sorted array.

After every operation:
$(UL
$(LI a new extent has the length asked for, lies in the space, is aligned
    (to `alignment`, and to `a` for `alignedAllocate`), and its occupied units
    (`goodAllocSize`) overlap no live extent's;)
$(LI a failed request is justified: for the complete allocators
    (`BitmapBlocks`, `OffsetHeap`'s `allocate`, `BumpRange`) no gap of the
    model fits it — so freed ranges did coalesce;)
$(LI `available` is the capacity less the occupied units; `empty` is whether
    the model is empty; `owns` is exactly "lies in the space" for random
    probes inside, outside and straddling the edge;)
$(LI `OffsetHeap.largestFree` is the model's largest gap (exact coalescing);)
$(LI `Retiring` never hands out a unit whose point the clock has not reached,
    and frees every unit whose point it has.)
)

Every sequence is seeded (`splitmix64`), so a failure names a reproducible
seed and step.
*/
module tests_model;

import std.algorithm : max, min, sort;
import std.format : format;

import std.experimental.allocator.mallocator : Mallocator;

import range_alloc;

/// A seeded generator: splitmix64.
struct Rng
{
    ulong state;

    ulong next() @safe pure nothrow @nogc
    {
        ulong z = (state += 0x9E3779B97F4A7C15UL);
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL;
        return z ^ (z >> 31);
    }

    /// Uniform in `[0, n)`.
    ulong below(ulong n) @safe pure nothrow @nogc => n ? next() % n : 0;

    /// `true` with probability `percent` / 100.
    bool chance(uint percent) @safe pure nothrow @nogc => below(100) < percent;
}

/// The model: live extents and the units each occupies.
struct Model
{
    static struct Live
    {
        ulong offset, length, occupied;
    }

    ulong base, capacity;
    Live[] live;

    ulong end() const @safe pure nothrow => base + capacity;

    ulong used() const @safe pure nothrow
    {
        ulong n;
        foreach (ref l; live)
            n += l.occupied;
        return n;
    }

    bool overlapsAny(ulong offset, ulong occupied) const @safe pure nothrow
    {
        foreach (ref l; live)
            if (offset < l.offset + l.occupied && l.offset < offset + occupied)
                return true;
        return false;
    }

    void add(ulong offset, ulong length, ulong occupied) @safe pure nothrow
    {
        live ~= Live(offset, length, occupied);
    }

    void remove(size_t i) @safe pure nothrow
    {
        live[i] = live[$ - 1];
        live = live[0 .. $ - 1];
    }

    /// The free gaps, in order.
    ulong[2][] gaps() const @safe pure nothrow
    {
        auto sorted = live.dup;
        sorted.sort!((a, b) => a.offset < b.offset);
        ulong[2][] g;
        ulong at = base;
        foreach (ref l; sorted)
        {
            if (l.offset > at)
                g ~= [at, l.offset];
            at = max(at, l.offset + l.occupied);
        }
        if (end > at)
            g ~= [at, end];
        return g;
    }

    /// Whether some gap holds `occupied` units at a multiple of `a` (relative to 0).
    bool fits(ulong occupied, ulong a) const @safe pure nothrow
    {
        foreach (g; gaps)
        {
            const start = (g[0] + a - 1) / a * a;
            if (start < g[1] && g[1] - start >= occupied)
                return true;
        }
        return false;
    }

    /// The first offset, a multiple of `a`, where `occupied` units fit (first
    /// fit), or `ulong.max`.
    ulong firstFit(ulong occupied, ulong a) const @safe pure nothrow
    {
        foreach (g; gaps)
        {
            const start = (g[0] + a - 1) / a * a;
            if (start < g[1] && g[1] - start >= occupied)
                return start;
        }
        return ulong.max;
    }

    ulong largestGap() const @safe pure nothrow
    {
        ulong best;
        foreach (g; gaps)
            best = max(best, g[1] - g[0]);
        return best;
    }
}

/// How a run treats failures and deallocation.
enum Completeness
{
    complete,        /// fails only when no gap fits (first fit; TLSF's `allocate` and `alignedAllocate`)
    none,            /// composites: a failure is not checked
}

struct Config
{
    ulong[] sizes;          /// request sizes are drawn around these
    ulong[] alignments;     /// for `alignedAllocate`
    Completeness completeness;
    bool lifo;              /// only the last extent can be returned (BumpRange)
    uint maxLive = uint.max;
    /// `owns` is "lies in the space" (not for Segregator, which asks by length)
    bool ownsIsSpace = true;
    /// placement is first fit: every extent at the lowest offset that holds it
    bool firstFit;
}

ulong drawSize(ref Rng rng, in Config c) @safe pure nothrow
{
    const s = c.sizes[rng.below(c.sizes.length)];
    // Around the anchor: from 1 to twice it.
    return 1 + rng.below(2 * s);
}

/**
Runs `steps` random operations on `a` (made fresh by the caller), checking
each against the model. `space` is the range `a` manages.
*/
void exercise(A)(ref A a, ulong base, ulong capacity, in Config c, ulong seed, size_t steps)
{
    auto rng = Rng(seed);
    Model m = Model(base, capacity);
    alias E = ExtentOf!A;
    ulong top = base; // the bump top, for `lifo`
    // RAL7: the last allocation's offset and the top before it; returning
    // that allocation restores that top, padding included (one level).
    ulong lastAt = ulong.max, topBeforeLast;

    ulong topAfter(ulong end) => min(roundUp(end, a.alignment), base + capacity);

    ulong occupiedOf(ulong n)
    {
        static if (hasGoodAllocSize!A)
            return a.goodAllocSize(n);
        else
            return n;
    }

    void checkNew(E e, ulong n, ulong align_, string what, size_t step)
    {
        const where = format("seed %s step %s %s(%s, %s) -> %s", seed, step, what, n, align_, e);
        assert(e.length == n, where ~ ": wrong length");
        assert(e.offset >= base && e.offset + occupiedOf(n) <= base + capacity, where ~ ": outside the space");
        assert(e.offset % a.alignment == 0, where ~ ": not aligned to `alignment`");
        assert(e.offset % align_ == 0, where ~ ": not aligned as asked");
        assert(!m.overlapsAny(e.offset, occupiedOf(n)), where ~ ": overlaps a live extent");
        if (c.firstFit)
            assert(e.offset == m.firstFit(occupiedOf(n), align_ > a.alignment ? align_ : a.alignment),
                where ~ format(": not first fit (%s)", m.firstFit(occupiedOf(n), align_)));
        static if (hasOwns!A)
            assert(a.owns(e) == Ternary.yes, where ~ ": not owned");
        m.add(e.offset, n, occupiedOf(n));
        lastAt = e.offset;
        topBeforeLast = top;
        top = topAfter(e.end);
    }

    void checkFailure(ulong n, ulong align_, bool aligned, string what, size_t step)
    {
        const where = format("seed %s step %s %s(%s, %s) failed", seed, step, what, n, align_);
        if (m.live.length >= c.maxLive || c.completeness == Completeness.none)
            return;
        if (c.lifo)
        {
            // Bump: fails iff the top has no room.
            const at = (top + align_ - 1) / align_ * align_;
            assert(at > base + capacity || base + capacity - at < n, where ~ " with room at the top");
            return;
        }
        const occupied = occupiedOf(n);
        assert(!m.fits(occupied, align_), where ~ " though a gap fits it");
    }

    void checkState(size_t step)
    {
        const where = format("seed %s step %s", seed, step);
        static if (hasAvailable!A)
        {
            if (c.lifo)
            {
                assert(a.available == base + capacity - top, where ~ ": available");
            }
            else
                assert(a.available == capacity - m.used, where ~ format(": available %s, model %s",
                    a.available, capacity - m.used));
        }
        static if (hasEmpty!A)
            assert((a.empty == Ternary.yes) == (m.live.length == 0), where ~ ": empty");
        static if (hasOwns!A)
        if (c.ownsIsSpace)
        {
            // Probes: inside, outside before, outside after, straddling the end.
            const inside = E(base + rng.below(capacity), 1);
            assert(a.owns(inside) == Ternary.yes, where ~ ": owns inside");
            if (base > 0)
                assert(a.owns(E(base - 1, 1)) == Ternary.no, where ~ ": owns before");
            assert(a.owns(E(base + capacity, 1)) == Ternary.no, where ~ ": owns after");
            assert(a.owns(E(base + capacity - 1, 2)) == Ternary.no, where ~ ": owns straddling");
            assert(a.owns(E.init) == Ternary.no, where ~ ": owns the empty extent");
        }
        static if (__traits(hasMember, A, "largestFree"))
            assert(a.largestFree == m.largestGap, where ~ format(": largestFree %s, model %s",
                a.largestFree, m.largestGap));
    }

    foreach (step; 0 .. steps)
    {
        const r = rng.below(100);
        if (r < 45)
        {
            const n = drawSize(rng, c);
            auto e = a.allocate(n);
            if (e)
                checkNew(e, n, 1, "allocate", step);
            else
                checkFailure(n, 1, false, "allocate", step);
        }
        else if (r < 55)
        {
            static if (hasAlignedAllocate!A)
            {
                const n = drawSize(rng, c);
                const al = c.alignments[rng.below(c.alignments.length)];
                auto e = a.alignedAllocate(n, al);
                if (e)
                    checkNew(e, n, al, "alignedAllocate", step);
                else
                    checkFailure(n, al, true, "alignedAllocate", step);
            }
        }
        else if (r < 92)
        {
            static if (hasDeallocate!A)
            {
                if (m.live.length)
                {
                    size_t i;
                    if (c.lifo)
                    {
                        // The contract (RAL7): the newest (the highest offset)
                        // returns iff its occupied end is the top; returning
                        // the last allocation restores the top from before
                        // it, and returning any other sets the top to its
                        // offset, so padding an earlier aligned allocation
                        // left before it stays in use. Any other extent never
                        // returns. The model's `top` follows those rules
                        // alone, not the allocator's state.
                        foreach (j, ref l; m.live)
                            if (l.offset > m.live[i].offset)
                                i = j;
                        if (m.live.length > 1 && rng.chance(20))
                        {
                            const other = (i + 1 + rng.below(m.live.length - 1)) % m.live.length;
                            const o = m.live[other];
                            assert(!a.deallocate(E(o.offset, o.length)), "LIFO: freed a non-last extent");
                        }
                        const l = m.live[i];
                        const expected = topAfter(l.offset + l.length) == top;
                        // A refusal of the newest is only ever padding: the top
                        // lies past its end, never before it.
                        assert(expected || top > topAfter(l.offset + l.length),
                            format("seed %s step %s: the top below the newest extent", seed, step));
                        assert(a.deallocate(E(l.offset, l.length)) == expected,
                            format("seed %s step %s: LIFO deallocate", seed, step));
                        if (expected)
                        {
                            top = l.offset == lastAt ? topBeforeLast : l.offset;
                            lastAt = ulong.max;
                            m.remove(i);
                        }
                    }
                    else
                    {
                        i = cast(size_t) rng.below(m.live.length);
                        const l = m.live[i];
                        assert(a.deallocate(E(l.offset, l.length)), format("seed %s step %s: deallocate", seed, step));
                        m.remove(i);
                    }
                }
            }
        }
        else if (r < 97)
        {
            static if (hasExpand!A)
            {
                if (m.live.length)
                {
                    const i = cast(size_t) rng.below(m.live.length);
                    auto e = E(m.live[i].offset, m.live[i].length);
                    const delta = 1 + rng.below(drawSize(rng, c));
                    const newOccupied = occupiedOf(e.length + delta);
                    const before = m.live[i];
                    m.remove(i);
                    const room = !m.overlapsAny(e.offset, newOccupied) && e.offset + newOccupied <= base + capacity;
                    const ok = a.expand(e, delta);
                    if (ok)
                    {
                        assert(room, format("seed %s step %s: expanded over a live extent", seed, step));
                        assert(e.length == before.length + delta && e.offset == before.offset);
                        m.add(e.offset, e.length, newOccupied);
                        if (c.lifo)
                            top = topAfter(e.end);
                    }
                    else
                    {
                        m.add(before.offset, before.length, before.occupied);
                        // A heap expands only into a free right neighbour; it may refuse
                        // when the room lies in other blocks it does not search.
                        if (c.completeness == Completeness.complete && !c.lifo)
                            static if (!__traits(hasMember, A, "largestFree"))
                                assert(!room, format("seed %s step %s: refused to expand into room", seed, step));
                    }
                }
            }
        }
        else if (r < 99)
        {
            // Occasionally everything goes, and the whole space must come back.
            static if (hasDeallocateAll!A)
            {
                assert(a.deallocateAll());
                m.live = null;
                top = base;
                lastAt = ulong.max;
                static if (hasAllocateAll!A)
                {
                    const all = a.allocateAll();
                    assert(all.offset == base && all.length == capacity,
                        format("seed %s step %s: allocateAll after deallocateAll -> %s", seed, step, all));
                    assert(a.deallocateAll());
                }
            }
        }
        else
        {
            static if (hasAllocateAll!A)
            {
                const all = a.allocateAll();
                assert(m.live.length ? !all : all.length == capacity,
                    format("seed %s step %s: allocateAll -> %s with %s live", seed, step, all, m.live.length));
                if (all)
                {
                    m.add(all.offset, all.length, all.length);
                    lastAt = topBeforeLast = base;
                    top = base + capacity;
                }
            }
        }
        checkState(step);
    }

    // Coalescing: everything freed one by one, the space is whole again.
    static if (hasDeallocate!A)
    {
        if (c.lifo)
        {
            static if (hasDeallocateAll!A)
                a.deallocateAll();
            top = base;
        }
        else
            foreach (ref l; m.live)
                assert(a.deallocate(E(l.offset, l.length)));
        m.live = null;
        checkState(steps);
        static if (hasAllocateAll!A)
        {
            const all = a.allocateAll();
            assert(all.offset == base && all.length == capacity, format("seed %s: not whole after freeing all", seed));
        }
    }
}

enum sequences = 200;
enum steps = 1500;

@("model.bumpRange")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        auto a = BumpRange!(Bytes, 16)(4096, 1 << 16);
        exercise(a, 4096, 1 << 16, Config([16, 256, 2048], [16, 64, 256, 4096], Completeness.complete, lifo: true),
            seed, steps);
    }
}

@("model.bitmapBlocks.slots")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        auto a = BitmapBlocks!(1, Slots)(0, 1000);
        exercise(a, 0, 1000, Config([1, 1, 1, 8], [1, 4, 64], Completeness.complete, firstFit: true), seed, steps);
    }
}

@("model.bitmapBlocks.heap")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        // 300 blocks: a partial last word. Based at 64 KiB.
        auto a = BitmapBlocks!4096(64 << 10, 300 * 4096);
        exercise(a, 64 << 10, 300 * 4096, Config([4096, 20_000, 200_000], [4096, 16 << 10, 64 << 10, 1 << 20],
            Completeness.complete, firstFit: true), seed, steps);
    }
}

@("model.offsetHeap.bytes")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        auto a = OffsetHeap!Bytes(1 << 20, 8 << 20, 200, 256);
        exercise(a, 1 << 20, 8 << 20, Config([256, 4096, 65_536, 1 << 20], [256, 4096, 64 << 10],
            Completeness.complete, maxLive: 200), seed, steps);
    }
}

@("model.offsetHeap.unitGranule")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        // Granule 1 and a tiny node pool: the cap on allocations binds.
        auto a = OffsetHeap!Slots(0, 5000, 40);
        exercise(a, 0, 5000, Config([1, 3, 50, 700], [1, 2, 8, 128], Completeness.complete, maxLive: 40),
            seed, steps);
    }
}

@("model.tlsfHeap.bytes")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        // The default: a dense boundary table, the C++ bins.
        auto a = TlsfHeap!Bytes(1 << 20, 8 << 20, 200, 256);
        exercise(a, 1 << 20, 8 << 20, Config([256, 4096, 65_536, 1 << 20], [256, 4096, 64 << 10, 1 << 20],
            Completeness.complete, maxLive: 200), seed, steps);
    }
}

@("model.tlsfHeap.paged")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        // Leaves of 16 granules, so ranges cross leaves and leaves are made
        // on demand; an odd capacity leaves the last leaf partly outside.
        auto a = TlsfHeap!(Bytes, Mallocator, 3, 4)(0, 1000 * 64, 150, 64);
        exercise(a, 0, 1000 * 64, Config([64, 640, 6400], [64, 256, 4096], Completeness.complete, maxLive: 150),
            seed, steps);
    }
}

@("model.tlsfHeap.unitGranule")
@safe
unittest
{
    foreach (seed; 0 .. sequences)
    {
        // Granule 1, a tiny pool, five sub-bin bits: the cap binds, and the
        // finer classes are searched as the C++ ones are.
        auto a = TlsfHeap!(Slots, Mallocator, 5)(0, 5000, 40);
        exercise(a, 0, 5000, Config([1, 3, 50, 700], [1, 2, 8, 128], Completeness.complete, maxLive: 40),
            seed, steps);
    }
}

@("model.segregator")
@safe
unittest
{
    foreach (seed; 0 .. sequences / 4)
    {
        // Two disjoint ranges of one space; the union is checked as one.
        Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes) a;
        a.small = BitmapBlocks!256(0, 1 << 20);
        a.large = OffsetHeap!Bytes(1 << 20, 7 << 20, 300, 256);
        exercise(a, 0, 8 << 20, Config([256, 2048, 100_000], [256, 4096], Completeness.none,
            ownsIsSpace: false), seed, steps);
    }
}

@("model.fallback")
@safe
unittest
{
    foreach (seed; 0 .. sequences / 4)
    {
        FallbackAllocator!(BitmapBlocks!(1, Slots), OffsetHeap!Slots) a;
        a.primary = BitmapBlocks!(1, Slots)(0, 256);
        a.fallback = OffsetHeap!Slots(256, 4096, 300);
        exercise(a, 0, 256 + 4096, Config([1, 4, 60], [1, 16], Completeness.none), seed, steps);
    }
}

@("model.statsCollector")
@safe
unittest
{
    foreach (seed; 0 .. sequences / 4)
    {
        StatsCollector!(OffsetHeap!Bytes) a;
        a.parent = OffsetHeap!Bytes(0, 4 << 20, 300, 64);
        exercise(a, 0, 4 << 20, Config([64, 4096, 100_000], [64, 1024], Completeness.complete, maxLive: 300),
            seed, steps);
        // The counters agree with what the allocator says.
        assert(a.stats.liveUnits == (4 << 20) - a.available);
        assert(a.stats.allocations >= a.stats.deallocations);
    }
}

// ── AllocatorList: no straddling, the cap, O(1) routing ─────────────────────────

@("model.allocatorList")
@safe
unittest
{
    static struct Heaps
    {
        bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space)
        {
            if (atLeast > (1 << 20))
                return false;
            space = OffsetHeap!Bytes(base, 1 << 20, 64, 256);
            return true;
        }
    }

    enum ulong stride = 1UL << 24;
    foreach (seed; 0 .. sequences / 2)
    {
        auto rng = Rng(seed);
        AllocatorList!(OffsetHeap!Bytes, Heaps, 4, stride) a;
        Model.Live[] live;
        foreach (step; 0 .. steps)
        {
            if (rng.chance(55))
            {
                const n = 1 + rng.below(rng.chance(10) ? 1 << 20 : 64 << 10);
                const e = a.allocate(n);
                if (!e)
                    continue;
                const where = format("seed %s step %s: %s", seed, step, e);
                assert(e.length == n, where);
                const space = e.offset / stride;
                assert(space < 4 && (e.offset + roundUp(n, 256) - 1) / stride == space, where ~ ": straddles");
                foreach (ref l; live)
                    assert(e.offset + roundUp(n, 256) <= l.offset || l.offset + l.occupied <= e.offset,
                        where ~ ": overlaps");
                live ~= Model.Live(e.offset, n, roundUp(n, 256));
            }
            else if (live.length)
            {
                const i = cast(size_t) rng.below(live.length);
                assert(a.deallocate(Extent!Bytes(live[i].offset, live[i].length)));
                live[i] = live[$ - 1];
                live = live[0 .. $ - 1];
            }
            assert(a.liveSpaces <= 4);
            ulong used;
            foreach (ref l; live)
                used += l.occupied;
            assert(a.available == ulong(a.liveSpaces) * (1 << 20) - used);
        }
    }
}

// ── Retiring: nothing reused before its point, everything after ─────────────────

@("model.retiring")
@safe
unittest
{
    static struct Clock
    {
        ulong value;
        ulong completed() const @safe pure nothrow @nogc => value;
    }

    foreach (seed; 0 .. sequences)
    {
        auto rng = Rng(seed);
        Retiring!(OffsetHeap!Slots, Clock) a;
        a.parent = OffsetHeap!Slots(0, 2000, 100);
        static struct Pending
        {
            ulong offset, length, at;
        }

        Model m = Model(0, 2000);
        Pending[] pending;
        ulong lastAt;
        foreach (step; 0 .. steps)
        {
            const where = format("seed %s step %s", seed, step);
            const r = rng.below(100);
            if (r < 45)
            {
                const n = 1 + rng.below(rng.chance(80) ? 4 : 200);
                const e = a.allocate(n);
                // `allocate` collected everything due.
                Pending[] still;
                foreach (p; pending)
                    if (p.at > a.clock.value)
                        still ~= p;
                pending = still;
                if (e)
                {
                    assert(!m.overlapsAny(e.offset, n), where ~ ": reused a live unit");
                    foreach (p; pending)
                        assert(e.offset + n <= p.offset || p.offset + p.length <= e.offset,
                            where ~ format(": reused a unit retired at %s, clock %s", p.at, a.clock.value));
                    m.add(e.offset, n, n);
                }
                ulong held;
                foreach (p; pending)
                    held += p.length;
                assert(a.available == 2000 - m.used - held, where ~ ": available");
                assert(a.pending == pending.length, where ~ ": pending");
            }
            else if (r < 85 && m.live.length)
            {
                const i = cast(size_t) rng.below(m.live.length);
                const l = m.live[i];
                m.remove(i);
                lastAt = max(lastAt, a.clock.value + rng.below(4));
                assert(a.deallocate(Extent!Slots(l.offset, l.length), lastAt));
                if (lastAt > a.clock.value)
                    pending ~= Pending(l.offset, l.length, lastAt);
            }
            else
                a.clock.value += rng.below(3);
        }
        // The clock passes every point: everything comes back.
        a.clock.value = ulong.max;
        a.collect();
        foreach (ref l; m.live)
            assert(a.deallocate(Extent!Slots(l.offset, l.length)));
        assert(a.empty == Ternary.yes && a.available == 2000 && a.pending == 0);
    }
}
