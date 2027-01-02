/**
Random sequences on a retiring allocator, against a model of every unit: who
has it, and the last point it was retired or reset at (RAL10).

After every step:
$(UL
$(LI no unit is handed out before the point it was retired at is reached, and
    every unit whose point is reached can be;)
$(LI `isLive` is false from the retirement on, a second retirement is refused
    and changes nothing, `available` and `empty` count what is outstanding;)
$(LI the point returned with an extent, and with each `expand`, is one of the
    timeline that the clock has reached, at or after the last-use point of each
    of the extent's units, set by a retirement or a bulk reset; none exactly
    when no unit has one;)
$(LI a bulk reset is refused, and changes nothing, while anything is
    outstanding, after `abandonAll` for good, and before its point is
    reached;)
$(LI an abandoned extent never returns.)
)
*/
module sparkles.range_alloc.retiring_model_test;

import std.algorithm : canFind, max;
import std.experimental.allocator.mallocator : Mallocator;
import std.format : format;

import sparkles.range_alloc;
import sparkles.range_alloc.model_test : Model, Rng, sequences, steps;

/// A timeline a test moves by hand.
struct TestClock
{
    ulong value;
    ulong completed() const @safe pure nothrow @nogc => value;
}

// What a run may check of `a`'s parent.
private struct Promise
{
    ulong granule = 1;
    ulong[] granules; // ditto, of each `stride` units in turn
    ulong stride;
    bool availableIsSpace = true; // not a list's, which counts live spaces
}

private void exercise(R)(ref R a, ulong capacity, ulong largest, in Promise p, ulong seed, size_t steps)
{
    alias E = ExtentOf!R;
    static struct Retired
    {
        E e;
        ulong occupied, at;
        bool abandoned;
    }

    auto rng = Rng(seed);
    auto m = Model(0, capacity);
    auto lastUse = new ulong[](cast(size_t) capacity); // by unit; 0: none
    Retired[] retired;
    ulong lastAt = 1;
    bool abandoned;

    // What `n` units at `offset` occupy: the truth, which `a` cannot always say.
    ulong occupiedAt(ulong offset, ulong n)
        => roundUp(n, p.granules.length ? p.granules[cast(size_t)(offset / p.stride)] : p.granule);

    // The units a retirement marks: as far as the allocator can tell.
    ulong markedOf(ulong n)
    {
        static if (hasGoodAllocSize!R)
            return a.goodAllocSize(n);
        else
            return n;
    }

    // What every operation that allocates returns first.
    void collected()
    {
        Retired[] still;
        foreach (ref r; retired)
            if (r.abandoned || r.at > a.clock.value)
                still ~= r;
        retired = still;
    }

    size_t queued()
    {
        size_t n;
        foreach (ref r; retired)
            n += !r.abandoned;
        return n;
    }

    // The point that came with `e`.
    void checkPoint(E e, lazy string where)
    {
        ulong latest;
        foreach (u; lastUse[cast(size_t) e.offset .. cast(size_t)(e.offset + markedOf(e.length))])
            latest = max(latest, u);
        const point = a.lastUsePoint;
        assert((point == 0) == (latest == 0), format("%s: point %s, last use %s", where, point, latest));
        assert(point >= latest, format("%s: point %s before the last use %s", where, point, latest));
        assert(point <= a.clock.value, where ~ ": a point no submission reached");
    }

    void checkNew(E e, ulong n, lazy string where)
    {
        const occupied = occupiedAt(e.offset, n);
        assert(e.length == n && a.isLive(e), where);
        assert(!m.overlapsAny(e.offset, occupied), where ~ ": reused a live unit");
        foreach (ref r; retired)
            assert(!Model.meet(Model.Live(r.e.offset, r.e.length, r.occupied), e.offset, occupied),
                format("%s: reused %s, clock %s", where, r, a.clock.value));
        checkPoint(e, where);
        m.add(e.offset, n, occupied);
    }

    void checkState(lazy string where)
    {
        ulong held;
        foreach (ref r; retired)
        {
            held += r.occupied;
            assert(!a.isLive(r.e), where ~ ": a retired extent reported live");
        }
        assert(a.pending == queued && a.outstanding == retired.length, where ~ ": the queue");
        if (p.availableIsSpace)
            assert(a.available == capacity - m.used - held, where ~ ": available");
        assert((a.empty == Ternary.yes) == (!m.live.length && !retired.length), where ~ ": empty");
    }

    foreach (step; 0 .. steps)
    {
        string where() => format("seed %s step %s", seed, step);
        const r = rng.below(100);
        if (r < 42)
        {
            const n = 1 + rng.below(rng.chance(80) ? 8 : largest);
            const aligned = hasAlignedAllocate!R && rng.chance(20);
            static if (hasAlignedAllocate!R)
                const e = aligned ? a.alignedAllocate(n, 1UL << rng.below(6)) : a.allocate(n);
            else
                const e = a.allocate(n);
            collected();
            if (e)
                checkNew(e, n, where);
            checkState(where);
        }
        else if (r < 75 && m.live.length)
        {
            const i = cast(size_t) rng.below(m.live.length);
            const l = m.live[i];
            const e = E(l.offset, l.length);
            lastAt = max(lastAt, a.clock.value + rng.below(4));
            const marked = markedOf(l.length); // a free may drop a space, and so change it
            assert(a.deallocate(e, lastAt), where);
            m.remove(i);
            lastUse[cast(size_t) l.offset .. cast(size_t)(l.offset + marked)] = lastAt;
            if (lastAt > a.clock.value)
                retired ~= Retired(e, l.occupied, lastAt);
            checkState(where);
            // Again, before any reuse: refused, the queue as it was.
            assert(!a.isLive(e) && !a.deallocate(e, lastAt), where ~ ": retired twice");
            checkState(where);
        }
        else if (r < 82 && m.live.length)
        {
            const i = cast(size_t) rng.below(m.live.length);
            const was = m.live[i];
            auto e = E(was.offset, was.length);
            m.remove(i);
            static if (hasExpand!R)
                if (a.expand(e, 1 + rng.below(2 * largest)))
                {
                    collected();
                    checkNew(e, e.length, where ~ " expand");
                    continue;
                }
            m.live ~= was;
            collected();
        }
        else if (r < 84)
        {
            collected();
            const n = a.collect();
            assert(n.dropped == 0 && a.dropped == 0, where);
            checkState(where);
        }
        else if (r < 86)
        {
            static if (hasDeallocateAllAt!R)
            {
                lastAt = max(lastAt, a.clock.value + rng.below(3));
                const reached = lastAt <= a.clock.value;
                collected();
                const ok = a.deallocateAllAt(lastAt);
                assert(ok == (reached && !retired.length), where ~ ": the bulk reset");
                if (ok)
                {
                    m.live = null;
                    lastUse[] = lastAt;
                }
                checkState(where);
            }
        }
        else if (r < 87 && !abandoned && seed % 4 == 0 && step > steps / 2)
        {
            abandoned = true;
            const n = queued;
            assert(a.abandonAll() == n && a.abandonAll() == 0, where);
            foreach (ref x; retired)
                x.abandoned = true;
            checkState(where);
        }
        else
            a.clock.value += rng.below(3);
    }

    // The clock passes every point: all but the abandoned comes back.
    a.clock.value = ulong.max;
    a.collect();
    collected();
    foreach (ref l; m.live)
        assert(a.deallocate(E(l.offset, l.length), ulong.max));
    m.live = null;
    checkState("at the end");
    static if (hasDeallocateAllAt!R)
        assert(a.deallocateAllAt(ulong.max) == (retired.length == 0));
}

private void runs(alias make)(ulong capacity, ulong largest, in Promise p = Promise.init, uint share = 1)
{
    foreach (seed; 0 .. sequences / share)
    {
        auto a = make();
        exercise(a, capacity, largest, p, seed, steps);
    }
}

private alias Timed(A) = Retiring!(A, TestClock);

@("retiringModel.offsetHeap")
@safe
unittest
{
    runs!(() => Timed!(OffsetHeap!Slots)(OffsetHeap!Slots(0, 2000, 100), TestClock()))(2000, 200);
}

@("retiringModel.tlsfHeap.granules")
@safe
unittest
{
    // Extents that end within a granule; a paged table.
    alias Heap = TlsfHeap!(Bytes, Mallocator, 3, 4);
    runs!(() => Timed!Heap(Heap(0, 2048, 100, 8), TestClock()))(2048, 200, Promise(granule: 8));
}

@("retiringModel.bitmapBlocks")
@safe
unittest
{
    runs!(() => Timed!(BitmapBlocks!(1, Slots))(BitmapBlocks!(1, Slots)(0, 500), TestClock()))(500, 40);
}

@("retiringModel.combinators")
@safe
unittest
{
    alias Heap = TlsfHeap!Bytes;
    alias Split = Segregator!(8, BitmapBlocks!(4, Bytes), Heap);
    runs!(() => Timed!(StatsCollector!Split)(StatsCollector!Split(Split(BitmapBlocks!(4, Bytes)(0, 400),
        Heap(400, 1600, 100, 4))), TestClock()))(2000, 200, Promise(granule: 4), 4);
    alias Two = FallbackAllocator!(BitmapBlocks!(4, Bytes), Heap);
    runs!(() => Timed!Two(Two(BitmapBlocks!(4, Bytes)(0, 400), Heap(400, 1600, 100, 4)),
        TestClock()))(2000, 200, Promise(granule: 4), 4);
}

@("retiringModel.allocatorList")
@safe
unittest
{
    // A factory that gives an index the same units each time, and each index
    // a granule of its own.
    static immutable ulong[4] granules = [64, 1, 16, 2];
    static struct Spaces
    {
        bool create(uint index, ulong base, ulong atLeast, ref TlsfHeap!Slots space)
        {
            space = TlsfHeap!Slots(base, 512, 50, granules[index]);
            return true;
        }
    }

    alias List = AllocatorList!(TlsfHeap!Slots, Spaces, 4, 512);
    runs!(() => Timed!List(List(Spaces()), TestClock()))(2048, 200,
        Promise(granules: granules.dup, stride: 512, availableIsSpace: false), 2);
}

// A queue allocated, filled and drained many times over: the map of points
// stays as small as what is outstanding (RAL10 keeps no history).
@("retiringModel.pointsMerge")
@safe
unittest
{
    auto a = Timed!(OffsetHeap!Slots)(OffsetHeap!Slots(0, 4096, 1000), TestClock());
    auto rng = Rng(1);
    foreach (round; 1 .. 200)
    {
        Extent!Slots[] live;
        foreach (k; 0 .. 100)
            if (auto e = a.allocate(1 + rng.below(40)))
            {
                live ~= e;
                assert(a.lastUsePoint < round);
            }
        foreach (e; live)
            assert(a.deallocate(e, round));
        a.clock.value = round;
        assert(a.collect() == Collected(live.length, 0));
    }
    assert(a.empty == Ternary.yes && a.allocate(1) && a.lastUsePoint == 199);
}
