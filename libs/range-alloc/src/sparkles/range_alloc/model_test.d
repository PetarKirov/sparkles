/**
Model-based property tests: random operation sequences, each step checked
against a trivial model, the set of live intervals.

After every operation:
$(UL
$(LI a new extent has the length asked for, lies in `space`, is aligned (to
    `alignment`, and to `a` for `alignedAllocate`), is live, and its occupied
    units (`goodAllocSize`) overlap no live extent's;)
$(LI a failed request is justified: for the complete allocators no gap of the
    model fits it, so freed ranges did coalesce;)
$(LI `available` is the capacity less the occupied units; `empty` is whether
    the model is empty; `owns` is exactly "lies in the space" for random
    probes inside, outside and straddling the edge;)
$(LI an extent freed twice, at once or any time before a unit of it is handed
    out again, is refused and changes nothing;)
$(LI `largestFree`, where there is one, is the model's largest gap (exact
    coalescing).)
)

Every sequence is seeded (`splitmix64`), so a failure names a reproducible
seed and step.
*/
module sparkles.range_alloc.model_test;

import std.algorithm : filter, max, min, sort;
import std.array : array;
import std.experimental.allocator.mallocator : Mallocator;
import std.format : format;

import sparkles.range_alloc;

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
    Live[] freed; /// freed, and no unit of them handed out since (the latest few)

    ulong end() const @safe pure nothrow => base + capacity;

    ulong used() const @safe pure nothrow
    {
        ulong n;
        foreach (ref l; live)
            n += l.occupied;
        return n;
    }

    /// The units of the live extents themselves.
    ulong requested() const @safe pure nothrow
    {
        ulong n;
        foreach (ref l; live)
            n += l.length;
        return n;
    }

    bool overlapsAny(ulong offset, ulong occupied) const @safe pure nothrow
    {
        foreach (ref l; live)
            if (meet(l, offset, occupied))
                return true;
        return false;
    }

    static bool meet(in Live l, ulong offset, ulong occupied) @safe pure nothrow
        => offset < l.offset + l.occupied && l.offset < offset + occupied;

    void add(ulong offset, ulong length, ulong occupied) @safe pure nothrow
    {
        live ~= Live(offset, length, occupied);
        freed = freed.filter!(f => !meet(f, offset, occupied)).array;
    }

    void remove(size_t i) @safe pure nothrow
    {
        live[i] = live[$ - 1];
        live = live[0 .. $ - 1];
    }

    /// Removes `i`, which was freed.
    void free(size_t i) @safe pure nothrow
    {
        if (freed.length >= 16)
            freed = freed[1 .. $];
        freed ~= live[i];
        remove(i);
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

    /// Whether some gap holds `occupied` units at a multiple of `a`.
    bool fits(ulong occupied, ulong a) const @safe pure nothrow => firstFit(occupied, a) != ulong.max;

    ulong largestGap() const @safe pure nothrow
    {
        ulong best;
        foreach (g; gaps)
            best = max(best, g[1] - g[0]);
        return best;
    }
}

/// What the allocator under test promises beyond the protocol.
struct Config
{
    ulong[] sizes;          /// request sizes are drawn around these
    ulong[] alignments;     /// for `alignedAllocate`
    bool complete;          /// fails only when no gap fits
    bool bump;              /// RAL7: frees and grows the last allocation only
    uint maxLive = uint.max;
    /// `owns` is "lies in the space" (not for the routers, over two spaces)
    bool ownsIsSpace = true;
    /// placement is first fit: every extent at the lowest offset that holds it
    bool firstFit;
}

private ulong drawSize(ref Rng rng, in Config c) @safe pure nothrow
{
    const s = c.sizes[rng.below(c.sizes.length)];
    return 1 + rng.below(2 * s); // around the anchor: from 1 to twice it
}

/**
Runs `steps` random operations on `a` (made fresh by the caller, over `base`
and `capacity`), checking each against the model.
*/
void exercise(A)(ref A a, ulong base, ulong capacity, in Config c, ulong seed, size_t steps)
{
    auto rng = Rng(seed);
    Model m = Model(base, capacity);
    alias E = ExtentOf!A;

    // The bump rule, by itself: the top, and the one extent that returns with
    // the top from before its allocation.
    ulong top = base, before = base;
    E last;

    ulong topAfter(ulong end) => min(roundUp(end, a.alignment), base + capacity);

    ulong occupiedOf(ulong n)
    {
        static if (hasGoodAllocSize!A)
            return a.goodAllocSize(n);
        else
            return n;
    }

    // ditto, at `offset`: a bump range may end within its last extent's unit.
    ulong occupiedAt(ulong offset, ulong n)
        => c.bump ? min(occupiedOf(n), base + capacity - offset) : occupiedOf(n);

    void note(E e, ulong n)
    {
        m.add(e.offset, n, occupiedAt(e.offset, n));
        last = e;
        before = top;
        top = topAfter(e.end);
    }

    void checkNew(E e, ulong n, ulong align_, string what, size_t step)
    {
        string where() => format("seed %s step %s %s(%s, %s) -> %s", seed, step, what, n, align_, e);
        assert(e.length == n, where ~ ": wrong length");
        assert(e.offset >= base && e.end <= base + capacity
            && e.offset + occupiedAt(e.offset, n) <= base + capacity, where ~ ": outside the space");
        assert(e.offset % a.alignment == 0, where ~ ": not aligned to `alignment`");
        assert(e.offset % align_ == 0, where ~ ": not aligned as asked");
        assert(!m.overlapsAny(e.offset, occupiedAt(e.offset, n)), where ~ ": overlaps a live extent");
        if (c.firstFit)
            assert(e.offset == m.firstFit(occupiedOf(n), max(align_, a.alignment)), where ~ ": not first fit");
        static if (hasOwns!A)
            assert(a.owns(e) == Ternary.yes, where ~ ": not owned");
        static if (hasIsLive!A)
            assert(a.isLive(e), where ~ ": not live");
        note(e, n);
    }

    void checkFailure(ulong n, ulong align_, string what, size_t step)
    {
        string where() => format("seed %s step %s %s(%s, %s) failed", seed, step, what, n, align_);
        if (m.live.length >= c.maxLive || !c.complete)
            return;
        if (c.bump)
        {
            const at = (top + max(align_, a.alignment) - 1) / max(align_, a.alignment) * max(align_, a.alignment);
            assert(at > base + capacity || base + capacity - at < n, where ~ " with room at the top");
            return;
        }
        assert(!m.fits(occupiedOf(n), max(align_, a.alignment)), where ~ " though a gap fits it");
    }

    void checkState(size_t step)
    {
        string where() => format("seed %s step %s", seed, step);
        static if (is(A == StatsCollector!Counted, Counted))
            assert(a.stats.liveUnits == m.requested, where ~ ": the units counted");
        static if (hasAvailable!A)
            assert(a.available == (c.bump ? base + capacity - top : capacity - m.used), where
                ~ format(": available %s", a.available));
        static if (hasEmpty!A)
            assert((a.empty == Ternary.yes) == (c.bump ? top == base : m.live.length == 0), where ~ ": empty");
        static if (hasSpace!A)
            assert(a.space == E(base, capacity), where ~ ": space");
        static if (hasOwns!A)
            if (c.ownsIsSpace)
            {
                assert(a.owns(E(base + rng.below(capacity), 1)) == Ternary.yes, where ~ ": owns inside");
                if (base > 0)
                    assert(a.owns(E(base - 1, 1)) == Ternary.no, where ~ ": owns before");
                assert(a.owns(E(base + capacity, 1)) == Ternary.no, where ~ ": owns after");
                assert(a.owns(E(base + capacity - 1, 2)) == Ternary.no, where ~ ": owns straddling");
                assert(a.owns(E.init) == Ternary.no, where ~ ": owns the empty extent");
            }
        static if (__traits(hasMember, A, "largestFree"))
            assert(a.largestFree == m.largestGap, where ~ format(": largestFree %s, model %s",
                a.largestFree, m.largestGap));
        static if (hasIsLive!A)
        {
            if (m.live.length)
            {
                const l = m.live[cast(size_t) rng.below(m.live.length)];
                assert(a.isLive(E(l.offset, l.length)), where ~ ": a live extent reported dead");
            }
            if (m.freed.length)
            {
                const l = m.freed[cast(size_t) rng.below(m.freed.length)];
                assert(!a.isLive(E(l.offset, l.length)), where ~ ": a freed extent reported live");
            }
        }
    }

    // An extent freed before, no unit of it handed out since: refused.
    void freeAgain(size_t step)
    {
        static if (hasDeallocate!A)
            if (m.freed.length)
            {
                const l = m.freed[cast(size_t) rng.below(m.freed.length)];
                assert(!a.deallocate(E(l.offset, l.length)),
                    format("seed %s step %s: %s freed twice", seed, step, l));
                checkState(step);
            }
    }

    void freeOne(size_t step)
    {
        static if (hasDeallocate!A)
        {
            if (!m.live.length)
                return;
            auto i = cast(size_t) rng.below(m.live.length);
            if (c.bump && rng.chance(70)) // the last allocation, most of the time
                foreach (j, ref l; m.live)
                    if (l.offset == last.offset)
                        i = j;
            const e = E(m.live[i].offset, m.live[i].length);
            const expected = !c.bump || e == last;
            assert(a.deallocate(e) == expected, format("seed %s step %s: deallocate(%s)", seed, step, e));
            if (!expected)
                return;
            m.free(i);
            if (c.bump)
                top = before;
            last = E.init;
        }
    }

    void expandOne(size_t step)
    {
        static if (hasExpand!A)
        {
            if (!m.live.length)
                return;
            const i = cast(size_t) rng.below(m.live.length);
            auto e = E(m.live[i].offset, m.live[i].length);
            const delta = rng.below(drawSize(rng, c) + 1);
            const grown = occupiedOf(e.length + delta);
            const was = m.live[i];
            m.remove(i);
            const room = e.offset + grown <= base + capacity && !m.overlapsAny(e.offset, grown);
            const roomOfUnits = e.end + delta <= base + capacity;
            const ok = a.expand(e, delta);
            if (c.bump)
                assert(ok == (E(was.offset, was.length) == last && roomOfUnits),
                    format("seed %s step %s: expand(%s, %s) -> %s", seed, step, was, delta, ok));
            else if (ok)
                assert(room, format("seed %s step %s: expanded over a live extent", seed, step));
            else if (c.complete)
                assert(!room, format("seed %s step %s: refused to expand into room", seed, step));
            if (!ok)
            {
                assert(e == E(was.offset, was.length), "a refused `expand` changed the extent");
                m.live ~= was;
                return;
            }
            assert(e.length == was.length + delta && e.offset == was.offset);
            m.add(e.offset, e.length, occupiedAt(e.offset, e.length));
            if (c.bump)
            {
                last = e;
                top = topAfter(e.end);
            }
        }
    }

    void freeAll(size_t step)
    {
        static if (hasDeallocateAll!A)
        {
            assert(a.deallocateAll());
            m.live = m.freed = null;
            top = base;
            last = E.init;
        }
    }

    void takeAll(size_t step)
    {
        static if (hasAllocateAll!A)
        {
            const all = a.allocateAll();
            assert(all == (m.live.length || (c.bump && top != base) ? E.init : E(base, capacity)),
                format("seed %s step %s: allocateAll -> %s with %s live", seed, step, all, m.live.length));
            if (all)
                note(all, all.length);
        }
    }

    foreach (step; 0 .. steps)
    {
        const r = rng.below(100);
        if (r < 45)
        {
            const n = drawSize(rng, c);
            if (auto e = a.allocate(n))
                checkNew(e, n, 1, "allocate", step);
            else
                checkFailure(n, 1, "allocate", step);
        }
        else if (r < 55)
        {
            static if (hasAlignedAllocate!A)
            {
                const n = drawSize(rng, c), al = c.alignments[rng.below(c.alignments.length)];
                if (auto e = a.alignedAllocate(n, al))
                    checkNew(e, n, al, "alignedAllocate", step);
                else
                    checkFailure(n, al, "alignedAllocate", step);
            }
        }
        else if (r < 90)
            freeOne(step);
        else if (r < 93)
            freeAgain(step);
        else if (r < 97)
            expandOne(step);
        else if (r < 98)
        {
            freeAll(step);
            checkState(step);
            takeAll(step);
        }
        else if (r < 99)
            takeAll(step);
        else
        {
            // The empty extent, and sizes near 2^64: nothing changes.
            static if (hasDeallocate!A)
                assert(a.deallocate(E.init));
            assert(!a.allocate(0) && !a.allocate(ulong.max - rng.below(64)));
            static if (hasAlignedAllocate!A)
                assert(!a.alignedAllocate(0, 1) && !a.alignedAllocate(ulong.max, 1UL << 63));
        }
        checkState(step);
    }

    // Everything freed one by one, the space is whole again.
    static if (hasDeallocate!A)
    {
        if (c.bump)
            freeAll(steps);
        else
            while (m.live.length)
                freeOne(steps);
        checkState(steps);
        takeAll(steps);
    }
}

enum sequences = 200;
enum steps = 1500;

// `sequences / share` seeded runs, each on a fresh `make()`.
private void runs(alias make)(ulong base, ulong capacity, in Config c, uint share = 1)
{
    foreach (seed; 0 .. sequences / share)
    {
        auto a = make();
        exercise(a, base, capacity, c, seed, steps);
    }
}

@("model.bumpRange")
@safe
unittest
{
    runs!(() => BumpRange!(Bytes, 16)(4096, 1 << 16))(4096, 1 << 16,
        Config([16, 256, 2048], [16, 64, 256, 4096], complete: true, bump: true));
    // A range that ends within an aligned unit.
    runs!(() => BumpRange!(Slots, 4)(8, 1001))(8, 1001,
        Config([1, 3, 20], [1, 8, 32], complete: true, bump: true));
}

@("model.bitmapBlocks.slots")
@safe
unittest
{
    runs!(() => BitmapBlocks!(1, Slots)(0, 1000))(0, 1000,
        Config([1, 1, 1, 8], [1, 4, 64], complete: true, firstFit: true));
}

@("model.bitmapBlocks.heap")
@safe
unittest
{
    // 300 blocks: a partial last word. Based at 64 KiB.
    runs!(() => BitmapBlocks!4096(64 << 10, 300 * 4096))(64 << 10, 300 * 4096,
        Config([4096, 20_000, 200_000], [4096, 16 << 10, 64 << 10, 1 << 20], complete: true, firstFit: true));
}

@("model.offsetHeap.bytes")
@safe
unittest
{
    runs!(() => OffsetHeap!Bytes(1 << 20, 8 << 20, 200, 256))(1 << 20, 8 << 20,
        Config([256, 4096, 65_536, 1 << 20], [256, 4096, 64 << 10], complete: true, maxLive: 200));
}

@("model.offsetHeap.unitGranule")
@safe
unittest
{
    // Granule 1 and a tiny node pool: the cap on allocations binds.
    runs!(() => OffsetHeap!Slots(0, 5000, 40))(0, 5000,
        Config([1, 3, 50, 700], [1, 2, 8, 128], complete: true, maxLive: 40));
}

@("model.tlsfHeap.bytes")
@safe
unittest
{
    // The default: a dense boundary table, the C++ bins.
    runs!(() => TlsfHeap!Bytes(1 << 20, 8 << 20, 200, 256))(1 << 20, 8 << 20,
        Config([256, 4096, 65_536, 1 << 20], [256, 4096, 64 << 10, 1 << 20], complete: true, maxLive: 200));
}

@("model.tlsfHeap.paged")
@safe
unittest
{
    // Leaves of 16 granules, so ranges cross leaves and leaves are made on
    // demand; the capacity leaves the last leaf partly outside.
    runs!(() => TlsfHeap!(Bytes, Mallocator, 3, 4)(0, 1000 * 64, 150, 64))(0, 1000 * 64,
        Config([64, 640, 6400], [64, 256, 4096], complete: true, maxLive: 150));
}

@("model.tlsfHeap.unitGranule")
@safe
unittest
{
    // Granule 1, a tiny pool, five sub-bin bits: the cap binds, and the finer
    // classes are searched as the C++ ones are.
    runs!(() => TlsfHeap!(Slots, Mallocator, 5)(0, 5000, 40))(0, 5000,
        Config([1, 3, 50, 700], [1, 2, 8, 128], complete: true, maxLive: 40));
}

@("model.segregator")
@safe
unittest
{
    // Two disjoint ranges of one space; the union is checked as one.
    runs!(() => Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes)(BitmapBlocks!256(0, 1 << 20),
        OffsetHeap!Bytes(1 << 20, 7 << 20, 300, 256)))(0, 8 << 20,
        Config([256, 2048, 100_000], [256, 4096], ownsIsSpace: false), 4);
}

@("model.fallback")
@safe
unittest
{
    runs!(() => FallbackAllocator!(BitmapBlocks!(1, Slots), TlsfHeap!Slots)(BitmapBlocks!(1, Slots)(0, 256),
        TlsfHeap!Slots(256, 4096, 300)))(0, 256 + 4096,
        Config([1, 4, 60], [1, 16], ownsIsSpace: false), 4);
}

@("model.statsCollector")
@safe
unittest
{
    foreach (seed; 0 .. sequences / 4)
    {
        auto a = StatsCollector!(OffsetHeap!Bytes)(OffsetHeap!Bytes(0, 4 << 20, 300, 64));
        exercise(a, 0, 4 << 20, Config([64, 4096, 100_000], [64, 1024], complete: true, maxLive: 300), seed, steps);
        // `exercise` has compared the units counted after every step.
        assert(a.stats.peakUnits >= a.stats.liveUnits && a.stats.allocations >= a.stats.deallocations);
    }
}

// ── AllocatorList: no straddling, the cap, O(1) routing, spaces of unequal granules ─────

@("model.allocatorList")
@safe
unittest
{
    static struct Heaps
    {
        static immutable ulong[4] granules = [4096, 64, 1024, 1];
        int backed; // spaces made and not destroyed
        bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space)
        {
            if (atLeast > (1 << 20))
                return false;
            space = OffsetHeap!Bytes(base, 1 << 20, 64, granules[index]);
            ++backed;
            return true;
        }
        void destroy(uint index, ref OffsetHeap!Bytes space) { --backed; }
    }

    enum ulong stride = 1UL << 24;
    foreach (seed; 0 .. sequences / 2)
    {
        auto rng = Rng(seed);
        alias List = AllocatorList!(OffsetHeap!Bytes, Heaps, 4, stride);
        auto list = new List;
        auto a = StatsCollector!(List*)(list); // counts through spaces that come and go
        auto m = Model(0, 4 * stride);
        foreach (step; 0 .. steps)
        {
            string where() => format("seed %s step %s", seed, step);
            if (rng.chance(55))
            {
                const n = 1 + rng.below(rng.chance(10) ? 1 << 20 : 64 << 10);
                const e = a.allocate(n);
                if (!e)
                    continue;
                assert(e.length == n && a.isLive(e), where);
                const space = e.offset / stride, occupied = roundUp(n, Heaps.granules[cast(size_t) space]);
                assert(space < 4 && (e.offset + occupied - 1) / stride == space, where ~ ": straddles");
                assert(!m.overlapsAny(e.offset, occupied), where ~ ": overlaps");
                m.add(e.offset, n, occupied);
            }
            else if (rng.chance(5) && m.freed.length)
            {
                const l = m.freed[cast(size_t) rng.below(m.freed.length)];
                assert(!a.isLive(Extent!Bytes(l.offset, l.length)), where);
                assert(!a.deallocate(Extent!Bytes(l.offset, l.length)), where ~ ": freed twice");
            }
            else if (rng.chance(1))
            {
                assert(a.deallocateAll() && list.liveSpaces == 0);
                m.live = m.freed = null;
            }
            else if (m.live.length)
            {
                const i = cast(size_t) rng.below(m.live.length);
                assert(a.deallocate(Extent!Bytes(m.live[i].offset, m.live[i].length)), where);
                m.free(i);
            }
            assert(list.liveSpaces <= 4 && list.factory.backed == list.liveSpaces, where);
            assert(a.available == ulong(list.liveSpaces) * (1 << 20) - m.used, where ~ ": available");
            assert((a.empty == Ternary.yes) == (m.live.length == 0), where ~ ": empty");
            assert(a.stats.liveUnits == m.requested, where ~ ": the units counted");
            // Whatever extent is meant, no unit past its own granule.
            foreach (ref l; m.live)
            {
                const n = a.goodAllocSize(l.length);
                assert(n >= l.length && n <= l.occupied, format("%s: %s occupies %s", where, l, n));
            }
        }
    }
}
