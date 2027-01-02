/**
The ownership models (the RHI's oracle 28): who may free, retire, reset and
build over what, in compositions whose parents overlap or are shared.

The refusals that halt run in child processes (`halts_test`); those that are
compile errors, refusals that return `false`, and the last-use points that are
none or too old, are here.
*/
module sparkles.range_alloc.ownership_test;

import std.experimental.allocator.mallocator : Mallocator;

import sparkles.range_alloc;
import sparkles.range_alloc.model_test : Model, Rng;
import sparkles.range_alloc.retiring_model_test : TestClock;

package alias Bits = BitmapBlocks!(1, Slots);
package alias Slot = Extent!Slots;
private alias Clock = TestClock*;

/// A bitmap that says nothing of who retires into it.
package struct Unmarked
{
    Bits bits;
    private BusyMark busy;

    enum ulong alignment = 1;
    Slot allocate(ulong n) @safe pure nothrow @nogc => bits.allocate(n);
    bool deallocate(Slot e) @safe pure nothrow @nogc => bits.deallocate(e);
    bool deallocateAll() @safe pure nothrow @nogc => bits.deallocateAll();
    bool isLive(Slot e) @safe pure nothrow @nogc => bits.isLive(e);
    bool freesInAnyOrder() @safe pure nothrow @nogc => true;
    Slot space() @safe pure nothrow @nogc => bits.space;
    ref BusyMark busyMark() return @safe pure nothrow @nogc => busy;
}

/// A combinator of a program's own, over one parent, that defines no mark.
package struct Plain(A)
{
    A parent;

    enum ulong alignment = 1;
    Slot allocate(ulong n) => parent.allocate(n);
    bool deallocate(Slot e) => parent.deallocate(e);
    bool isLive(Slot e) => parent.isLive(e);
    bool freesInAnyOrder() => true;
    Slot space() => parent.space;
    ref BusyMark busyMark() return => busy;
    private BusyMark busy;
}

/// ditto, over two, tried in order.
package struct PlainPair(A, B)
{
    A first;
    B second;

    enum ulong alignment = 1;
    Slot allocate(ulong n)
    {
        if (auto e = first.allocate(n))
            return e;
        return second.allocate(n);
    }
    bool deallocate(Slot e) => first.deallocate(e) || second.deallocate(e);
    bool isLive(Slot e) => first.isLive(e) || second.isLive(e);
    bool freesInAnyOrder() => true;
}

package alias Timed(A, C = Clock) = Retiring!(A, C);

// Whether a retiring allocator over an `A` compiles: its construction, not
// only the type's name.
private enum bool retiresInto(A) = __traits(compiles, (ref A a) {
    import core.lifetime : move;

    auto r = Timed!(A, TestClock)(move(a), TestClock());
});

// ── double frees ────────────────────────────────────────────────────────────

@("ownership.retiredAgainAfterCollection")
@system
unittest
{
    TestClock clock;
    auto bits = Bits(0, 2);
    auto r = Timed!(Bits*)(&bits, &clock);
    const a = r.allocate(1);
    assert(r.deallocate(a, 1));
    clock.value = 1;
    assert(r.collect() == Collected(1, 0));
    // Again, at a point reached and at one that is not: refused, nothing queued.
    assert(!r.deallocate(a, 1) && !r.deallocate(a, 9));
    assert(r.pending == 0 && r.outstanding == 0 && r.nextPoint == 0 && r.dropped == 0);
    // So the slot, handed to another owner, stays that owner's.
    const other = bits.allocate(1);
    assert(other == a);
    clock.value = 9;
    assert(r.collect() == Collected.init && bits.isLive(other) && !bits.allocate(2));
}

@("ownership.freedAgainInsideAMergedRange")
@safe pure nothrow @nogc
unittest
{
    static void check(Heap)()
    {
        auto heap = Heap(0, 64 * 16, 8, 16);
        const a = heap.allocate(160), b = heap.allocate(160), c = heap.allocate(160), d = heap.allocate(160);
        assert(heap.deallocate(a) && heap.deallocate(c) && heap.deallocate(b)); // `b` joins both sides
        const free = heap.available;
        assert(!heap.deallocate(b) && !heap.deallocate(a) && !heap.deallocate(c));
        assert(heap.available == free && heap.isLive(d) && !heap.isLive(b));
        // The merged range is one: it holds a request of all three.
        assert(heap.allocate(480) == Extent!Bytes(0, 480));
    }

    check!(TlsfHeap!Bytes)();
    check!(TlsfHeap!(Bytes, Mallocator, 3, 4))(); // leaves of 16 granules
    check!(OffsetHeap!Bytes)();
}

@("ownership.bumpPaddingIsNoExtent")
@safe pure nothrow @nogc
unittest
{
    // A at [0, 1), B at [1, 8), B freed, C aligned to 8, D; then D and C are
    // returned and B is offered again: the top is 8, where B ended.
    static struct Objects
    {
        uint[16] released;
        uint place(Extent!Slots e) @safe pure nothrow @nogc => cast(uint) e.offset + 1;
        void release(uint h, Extent!Slots e) @safe pure nothrow @nogc { ++released[h - 1]; }
    }

    foreach (freed; [true, false])
    {
        auto b = Bound!(BumpRange!Slots, Objects)(BumpRange!Slots(0, 16), Objects());
        const A = b.allocate(1), B = b.allocate(7);
        assert(A.extent == Slot(0, 1) && B.extent == Slot(1, 7));
        if (freed)
            assert(b.deallocate(B) && b.placer.released[1] == 1);
        const C = b.alignedAllocate(1, 8), D = b.allocate(1);
        assert(C.extent.offset == 8 && D.extent.offset == 9);
        assert(b.deallocate(D) && b.placer.released[9] == 1);
        const left = b.available;
        assert(!b.deallocate(C) && !b.deallocate(B) && !b.deallocate(D)); // no longer the last
        assert(b.available == left && b.placer.released[1] == freed && b.placer.released[8] == 0);
        assert(b.placer.released[9] == 1);
    }
}

// ── bulk resets ─────────────────────────────────────────────────────────────

@("ownership.bulkResetWhileOutstanding")
@system
unittest
{
    foreach (abandon; [false, true])
    {
        TestClock clock;
        auto bits = Bits(0, 2);
        auto r = Timed!(Bits*)(&bits, &clock);
        const a = r.allocate(1), b = r.allocate(1);
        assert(a == Slot(0, 1) && b && r.deallocate(a, 7));
        // Refused, on the marked parent and through the queue.
        assert(!bits.deallocateAll() && !r.deallocateAllAt(7));
        assert(bits.isLive(b) && bits.isLive(a) && !r.isLive(a) && r.pending == 1);
        assert(!r.allocate(1));
        if (abandon)
        {
            assert(r.abandonAll() == 1 && r.abandonAll() == 0);
            clock.value = 9;
            assert(r.collect() == Collected.init);
            assert(!bits.deallocateAll() && !r.deallocateAllAt(9));
            assert(!r.allocate(1) && !bits.allocate(1) && r.available == 0);
            continue;
        }
        clock.value = 7;
        assert(r.collect() == Collected(1, 0));
        assert(!r.deallocateAllAt(9) && bits.isLive(b)); // before the clock reaches it
        clock.value = 9;
        assert(r.deallocateAllAt(9));
        assert(r.allocate(1) == Slot(0, 1) && r.lastUsePoint == 9);
        assert(r.allocate(1) == Slot(1, 1) && r.lastUsePoint == 9);
    }
}

@("ownership.outstandingAtEveryParent")
@system
unittest
{
    // A retired extent of one parent holds back the other's reset as well.
    TestClock clock;
    auto x = Bits(0, 2), y = Bits(2, 2);
    alias F = FallbackAllocator!(Bits*, Bits*);
    auto r = Timed!F(F(&x, &y), &clock);
    const e = r.allocate(1);
    assert(x.isLive(e) && r.deallocate(e, 1) && !x.deallocateAll() && !y.deallocateAll());
    clock.value = 1;
    assert(r.collect() == Collected(1, 0) && x.deallocateAll() && y.deallocateAll());
}

@("ownership.segregatorWhoseRulesDisagree")
@system
unittest
{
    // The size names one parent and the space the other: refused by both, for
    // an extent that is live there.
    auto small = Bits(0, 4), large = Bits(4, 12);
    auto s = Segregator!(2, Bits*, Bits*)(&small, &large);
    const a = small.allocate(3), b = large.allocate(1);
    assert(a && b && !s.deallocate(a) && !s.deallocate(b) && !s.isLive(a) && !s.isLive(b));
    assert(small.isLive(a) && large.isLive(b));
}

@("ownership.refusedResetChangesNothing")
@system
unittest
{
    TestClock clock;
    {
        // A segregator over two marked parents, one with a retired extent.
        auto small = Bits(0, 4), large = Bits(4, 12);
        auto r = Timed!(Bits*)(&large, &clock);
        auto s = Segregator!(2, Bits*, Bits*)(&small, &large);
        auto stats = StatsCollector!(typeof(s)*)(&s);
        const x = stats.allocate(1), y = stats.allocate(5), z = r.allocate(1);
        assert(r.deallocate(z, 1));
        const before = stats.stats;
        assert(!stats.deallocateAll() && !s.deallocateAll() && stats.stats == before);
        assert(small.isLive(x) && large.isLive(y) && large.isLive(z));
        // Nothing outstanding: all of it goes.
        clock.value = 1;
        assert(r.collect() == Collected(1, 0));
        assert(stats.deallocateAll() && stats.stats.liveUnits == 0);
        assert(small.empty == Ternary.yes && large.empty == Ternary.yes);
    }
    {
        // A fallback allocator, a binding and a frame ring ask first too.
        auto a = Bits(0, 4), b = Bits(4, 4);
        auto f = FallbackAllocator!(Bits*, Bits*)(&a, &b);
        static struct Names
        {
            uint place(Slot e) => 1;
        }
        auto bound = Bound!(typeof(f)*, Names)(&f, Names());
        Bits*[2] arenas = [&a, &b];
        auto ring = FrameRing!(Bits*, 2, Clock)(arenas, &clock);
        const x = bound.allocate(1);
        {
            auto r = Timed!(Bits*)(&b, &clock);
            const z = r.allocate(1);
            assert(r.deallocate(z, 5));
            assert(!f.deallocateAll() && !bound.deallocateAll() && bound.isLive(x));
            assert(ring.begin() && !a.isLive(x.extent)); // arena 0 has none outstanding
            ring.end(1);
            assert(!ring.begin() && b.isLive(z));        // arena 1 has
            clock.value = 5;
            r.collect();
        }
        assert(ring.begin() && b.empty == Ternary.yes && bound.deallocateAll());
    }
}

// ── claims ──────────────────────────────────────────────────────────────────

@("ownership.claimsFollowValues")
@system
unittest
{
    TestClock clock;
    {
        // One retiring allocator over a marked collector: claimed once, by
        // the search and by the collector's mark together.
        auto bits = Bits(0, 2);
        {
            auto r = Timed!(StatsCollector!(Bits*))(StatsCollector!(Bits*)(&bits), &clock);
            assert(bits.retirementMark.claims == 1);
            const a = r.allocate(1);
            assert(r.deallocate(a, 1) && bits.retirementMark.outstanding == 1);
            clock.value = 1;
            r.collect();
            assert(bits.retirementMark.outstanding == 0);
        }
        // Gone with its claim: the next may be built.
        assert(bits.retirementMark.claims == 0);
        auto again = Timed!(Bits*)(&bits, &clock);
        assert(bits.retirementMark.claims == 1);
    }
    {
        // A collector with no mark of its own: the search alone finds the bitmap.
        auto bits = Bits(0, 2);
        auto r = Timed!(Plain!(Bits*))(Plain!(Bits*)(&bits), &clock);
        assert(bits.retirementMark.claims == 1);
        const a = r.allocate(1);
        assert(r.deallocate(a, 2) && !bits.deallocateAll());
    }
    {
        // Two parents of one marked type, by pointer; and two collectors of
        // one type by value, each over a parent of its own.
        auto a = Bits(0, 2), b = Bits(2, 2), c = Bits(4, 2), d = Bits(6, 2);
        auto r = Timed!(FallbackAllocator!(Bits*, Bits*))(FallbackAllocator!(Bits*, Bits*)(&a, &b), &clock);
        alias P = Plain!(Bits*);
        auto s = Timed!(PlainPair!(P, P))(PlainPair!(P, P)(P(&c), P(&d)), &clock);
        foreach (bits; [&a, &b, &c, &d])
            assert(bits.retirementMark.claims == 1);
    }
    {
        // A frame ring's mark joins its arenas'.
        auto x = Bits(0, 2), y = Bits(2, 2), z = Bits(4, 2);
        Bits*[3] arenas = [&x, &y, &z];
        auto ring = FrameRing!(Bits*, 3, TestClock)(arenas, TestClock());
        assert(ring.retirementMark.claims == 0);
        auto r = Timed!(Bits*)(&z, &clock);
        assert(ring.retirementMark.claims == 1 && !ring.retirementMark.refusesReset);
        const e = r.allocate(1);
        assert(r.deallocate(e, 100) && ring.retirementMark.outstanding == 1);
    }
    {
        // Both ways to one bitmap: one claim, one count.
        auto bits = Bits(0, 4);
        auto r = Timed!(PlainPair!(Bits*, StatsCollector!(Bits*)))(
            PlainPair!(Bits*, StatsCollector!(Bits*))(&bits, StatsCollector!(Bits*)(&bits)), &clock);
        assert(bits.retirementMark.claims == 1);
        const e = r.allocate(1);
        assert(r.deallocate(e, 100) && bits.retirementMark.outstanding == 1);
    }
}

/// A marked allocator that refers to its own type.
private struct Chained
{
    Bits bits;
    Chained* next;

    enum ulong alignment = 1;
    Slot allocate(ulong n) @safe pure nothrow @nogc => bits.allocate(n);
    bool deallocate(Slot e) @safe pure nothrow @nogc => bits.deallocate(e);
    bool isLive(Slot e) @safe pure nothrow @nogc => bits.isLive(e);
    bool freesInAnyOrder() @safe pure nothrow @nogc => true;
    ref RetirementMark retirementMark() return @safe pure nothrow @nogc => bits.retirementMark;
    ref BusyMark busyMark() return @safe pure nothrow @nogc => bits.busyMark;
}

@("ownership.cyclesEnd")
@system
unittest
{
    TestClock clock;
    auto a = Chained(Bits(0, 2)), b = Chained(Bits(2, 2));
    a.next = &b;
    b.next = &a;
    auto r = Timed!(Chained*)(&a, &clock);
    assert(a.retirementMark.claims == 1 && b.retirementMark.claims == 1);
    const e = r.allocate(1);
    assert(r.deallocate(e, 1) && a.retirementMark.outstanding == 1);
    clock.value = 1;
    assert(r.collect() == Collected(1, 0) && a.retirementMark.outstanding == 0);
}

// ── sharing that does not compile ───────────────────────────────────────────

private struct Makes(A)
{
    Bits* shared_;
    bool create(uint index, ulong base, ulong atLeast, ref A space) => false;
}

private alias Listed(A) = AllocatorList!(A, Makes!A, 4, 64);

/// A host allocator held by handle: many allocators draw their books from it.
private struct Pool
{
    static struct State
    {
        size_t blocks;
    }

    State* state;
    enum uint alignment = 16;
    void[] allocate(size_t n) @trusted
    {
        ++state.blocks;
        return Mallocator.instance.allocate(n);
    }
    bool deallocate(void[] b) @system
    {
        --state.blocks;
        return Mallocator.instance.deallocate(b);
    }
}

@("ownership.refusedByTheCompiler")
@system
unittest
{
    // A parent shared by reference carries a mark, however it is reached.
    static assert(retiresInto!Unmarked && !retiresInto!(Unmarked*));
    static assert(retiresInto!(StatsCollector!Unmarked) && !retiresInto!(StatsCollector!(Unmarked*)));
    static assert(!retiresInto!(Plain!(Unmarked*)) && retiresInto!(Plain!(Bits*)));
    // Nor is an unmarked one below a marked one missed.
    static assert(!retiresInto!(StatsCollector!(Unmarked*)*));
    static assert(retiresInto!(StatsCollector!(Bits*)*));

    // A type seen by value is still found by reference, in either order.
    static assert(!retiresInto!(PlainPair!(Unmarked, Unmarked*)));
    static assert(!retiresInto!(PlainPair!(Unmarked*, Unmarked)));
    static assert(retiresInto!(PlainPair!(Unmarked, Unmarked)));

    // A list's spaces reach no marked allocator by reference, and under a
    // retiring allocator none at all: not when the list is held by pointer,
    // nor when it carries a mark of its own.
    static assert(!__traits(compiles, Listed!(StatsCollector!(Bits*)).init));
    static assert(retiresInto!(StatsCollector!(Bits*))); // without the list
    static assert(__traits(compiles, Listed!(StatsCollector!(Unmarked*)).init));
    static assert(!retiresInto!(Listed!(StatsCollector!(Unmarked*))));
    static assert(!retiresInto!(Listed!(StatsCollector!(Unmarked*))*));
    static assert(!retiresInto!(StatsCollector!(Listed!(StatsCollector!(Unmarked*)))));
    static assert(retiresInto!(Listed!Bits) && retiresInto!(Listed!Bits*));

    // A host allocator is no range allocator: a handle to a pool is no parent.
    alias Pooled = BitmapBlocks!(1, Slots, Pool);
    static assert(retiresInto!Pooled && retiresInto!(Listed!Pooled));

    // A retiring allocator defers: over a parent that frees only its last
    // allocation, or cannot say what is live, it has no meaning.
    static assert(!retiresInto!(BumpRange!Slots));
    static struct Blind
    {
        enum ulong alignment = 1;
        Slot allocate(ulong n) => Slot.init;
        bool deallocate(Slot e) => true;
        bool freesInAnyOrder() => true;
    }
    static assert(!retiresInto!Blind);
}

@("ownership.pooledListUnderRetirement")
@system
unittest
{
    alias Pooled = BitmapBlocks!(1, Slots, Pool);
    static struct PooledSpaces
    {
        Pool pool;
        bool create(uint index, ulong base, ulong atLeast, ref Pooled space)
        {
            space = Pooled(pool, base, 64);
            return true;
        }
    }

    Pool.State state;
    {
        alias List = AllocatorList!(Pooled, PooledSpaces, 4, 64);
        auto r = Timed!(List, TestClock)(List(PooledSpaces(Pool(&state))), TestClock());
        const a = r.allocate(64), b = r.allocate(64);
        assert(a.offset == 0 && b.offset == 64 && state.blocks > 0);
        assert(r.deallocate(a, 1) && r.deallocate(b, 2));
        r.clock.value = 2;
        assert(r.collect() == Collected(2, 0) && r.empty == Ternary.yes);
    }
    assert(state.blocks == 0); // every book went back to the pool
}

// ── last-use points that are none, or too old ───────────────────────────────
//
// A model of the device: the point each native byte was last used at. A user
// on another queue that waits for `point` before it touches `bytes` is clean
// when no use there is later.

private struct Device
{
    ulong[256] usedAt;

    void use(Slot bytes, ulong point) @safe pure nothrow @nogc
    {
        foreach (ref u; usedAt[cast(size_t) bytes.offset .. cast(size_t) bytes.end])
            u = point;
    }

    bool clean(Slot bytes, ulong waited) const @safe pure nothrow @nogc
    {
        foreach (u; usedAt[cast(size_t) bytes.offset .. cast(size_t) bytes.end])
            if (u > waited)
                return false;
        return true;
    }
}

@("ownership.lastUse.freedWithoutARetirement")
@system
unittest
{
    TestClock clock;
    Device device;
    {
        // A bulk reset through the queue returns its point.
        auto bits = Bits(0, 2);
        auto r = Timed!(Bits*)(&bits, &clock);
        device.use(r.allocate(1), 3);
        clock.value = 3;
        assert(r.deallocateAllAt(3));
        const e = r.allocate(1);
        assert(r.lastUsePoint == 3 && device.clean(e, 3));
    }
    {
        // Another user of the parent frees there directly: no point here.
        auto bits = Bits(0, 2);
        auto r = Timed!(Bits*)(&bits, &clock);
        const other = bits.allocate(1);
        device.use(other, 5);
        clock.value = 5;
        assert(bits.deallocate(other));
        const e = r.allocate(1);
        assert(e == other && r.lastUsePoint == 0);
        assert(!device.clean(e, r.lastUsePoint) && device.clean(e, 5)); // the program's wait
    }
    {
        // Retired by an earlier allocator over the parent, since destroyed.
        auto bits = Bits(0, 2);
        {
            auto earlier = Timed!(Bits*)(&bits, &clock);
            const e = earlier.allocate(1);
            device.use(e, 6);
            assert(earlier.deallocate(e, 6));
            clock.value = 6;
            assert(earlier.collect() == Collected(1, 0));
        }
        auto r = Timed!(Bits*)(&bits, &clock);
        const e = r.allocate(1);
        assert(r.lastUsePoint == 0 && !device.clean(e, 0) && device.clean(e, 6));
    }
}

@("ownership.lastUse.olderThanTheUse")
@system
unittest
{
    static enum Route
    {
        control, otherUser, directFree, ownersReset,
    }

    static foreach (route; [Route.control, Route.otherUser, Route.directFree, Route.ownersReset])
    {{
        TestClock clock;
        Device device;
        auto bits = Bits(0, 2);
        auto r = Timed!(Bits*)(&bits, &clock);
        const first = r.allocate(1);
        device.use(first, 3);
        assert(r.deallocate(first, 3));
        clock.value = 3;
        assert(r.collect() == Collected(1, 0));

        const again = route == Route.otherUser ? bits.allocate(1) : r.allocate(1);
        assert(again == first);
        device.use(again, 8);
        clock.value = 8;
        final switch (route)
        {
        case Route.control:
            assert(r.deallocateAllAt(8));
            break;
        case Route.otherUser, Route.directFree:
            assert(bits.deallocate(again));
            break;
        case Route.ownersReset:
            assert(bits.deallocateAll()); // nothing is outstanding
            break;
        }

        const e = r.allocate(1);
        assert(e == first);
        enum covered = route == Route.control;
        assert(r.lastUsePoint == (covered ? 8 : 3));
        assert(device.clean(e, r.lastUsePoint) == covered && device.clean(e, 8));
    }}
}

// A factory whose spaces stand on regions of one GPU heap: space `i`'s units
// are the native bytes of the region it was given.
private struct Regions
{
    enum Gives
    {
        anyFree,  // the first free region of a shared set (RHI-D86)
        byIndex,  // region `i` for space `i`, of a set of its own
        newHeap,  // memory never used before
    }

    Gives gives;
    size_t[4]* taken;  // by region: 1 while a space stands on it
    size_t[4] region;  // by space
    size_t first;      // the set's first region
    size_t fresh = 8;  // the next new heap

    enum ulong stride = 4;

    bool create(uint index, ulong base, ulong atLeast, ref Bits space)
    {
        size_t at;
        final switch (gives)
        {
        case Gives.anyFree:
            while ((*taken)[at])
                ++at;
            (*taken)[at] = 1;
            break;
        case Gives.byIndex:
            at = first + index;
            if ((*taken)[at])
                return false; // never lent to two at once
            (*taken)[at] = 1;
            break;
        case Gives.newHeap:
            at = fresh++;
            break;
        }
        region[index] = at;
        space = Bits(base, stride);
        return true;
    }

    void destroy(uint index, ref Bits space)
    {
        if (gives != Gives.newHeap)
            (*taken)[region[index]] = 0;
    }

    Slot native(Slot e) const @safe pure nothrow @nogc
        => Slot(region[cast(size_t)(e.offset / stride)] * stride + e.offset % stride, e.length);
}

private alias RegionList = AllocatorList!(Bits, Regions, 4, Regions.stride);

@("ownership.lastUse.aSpaceMadeAgainOnOtherBytes")
@system
unittest
{
    // Spaces 1 and 2 on regions R1 and R2, emptied by collection and
    // destroyed, R2 the sooner; the next space 1 is made on R2.
    foreach (gives; [Regions.Gives.anyFree, Regions.Gives.byIndex, Regions.Gives.newHeap])
    {
        TestClock clock;
        Device device;
        size_t[4] taken;
        auto r = Timed!(RegionList)(RegionList(Regions(gives, &taken)), &clock);
        ref RegionList list() => r.parent;

        Slot[3] e;
        foreach (i, ref x; e)
        {
            // One a space; the unit left over keeps the spaces' points apart,
            // which the queue may otherwise join at the later one.
            x = r.allocate(3);
            assert(x.offset == i * 4);
        }
        device.use(list.factory.native(e[1]), 5);
        device.use(list.factory.native(e[2]), 9);
        assert(r.deallocate(e[1], 5) && r.deallocate(e[2], 9));
        clock.value = 9;
        assert(r.collect() == Collected(2, 0));
        list.trim();
        assert(list.liveSpaces == 2); // 0, and one empty to spare
        device.use(list.factory.native(e[0]), 9);
        assert(r.deallocate(e[0], 9) && r.collect() == Collected.init);
        assert(list.deallocateAll()); // nothing outstanding: the spare goes too

        // Region 1 is lent to someone else of the same set, so space 1 is
        // made again on what is free.
        if (gives == Regions.Gives.anyFree)
            taken[1] = 1;
        const zero = r.allocate(3), one = r.allocate(3);
        assert(zero && one && one.offset == 4);
        const bytes = list.factory.native(one);
        const point = r.lastUsePoint;
        if (gives == Regions.Gives.anyFree)
        {
            assert(bytes.offset == 8); // R2's, last used at 9
            assert(point == 5 && !device.clean(bytes, point) && device.clean(bytes, 9));
        }
        else
            assert(device.clean(bytes, point));
    }
}

@("ownership.lastUse.bytesAnotherListUsedBetween")
@system
unittest
{
    // Lists A and B draw index `i` from region `i`, never lent to both at once.
    foreach (shared_; [true, false])
    {
        TestClock clock;
        Device device;
        size_t[4] taken;
        auto a = Timed!(RegionList)(RegionList(Regions(Regions.Gives.byIndex, &taken)), &clock);
        auto b = Timed!(RegionList)(RegionList(Regions(Regions.Gives.byIndex, &taken, first: shared_ ? 0 : 2)),
            &clock);
        ulong now;

        // `q`'s space 0 is filled, used and dropped.
        void turn(ref Timed!RegionList q)
        {
            const e = q.allocate(4);
            assert(e.offset == 0);
            device.use(q.parent.factory.native(e), ++now);
            assert(q.deallocate(e, now));
            clock.value = now;
            assert(q.collect() == Collected(1, 0));
            assert(q.parent.deallocateAll()); // nothing outstanding: the region goes back
        }

        turn(a);
        turn(b);
        const e = a.allocate(4);
        const bytes = a.parent.factory.native(e);
        assert(a.lastUsePoint == 1);
        assert(device.clean(bytes, 1) == !shared_ && device.clean(bytes, now));
    }
}

// ── undoing a placement ─────────────────────────────────────────────────────

@("ownership.rollback.aTopBehindAPointer")
@system
unittest
{
    // A one-unit parent, its top a field or behind a pointer.
    static struct One(bool indirect, bool frees)
    {
        enum ulong alignment = 1;
        static if (indirect)
            ulong* top_;
        else
            ulong top_;
        ref ulong top() return
        {
            static if (indirect)
                return *top_;
            else
                return top_;
        }
        Slot allocate(ulong n) => n == 1 && !top ? Slot(top++, 1) : Slot.init;
        static if (frees)
            bool deallocate(Slot e)
            {
                if (e != Slot(0, 1) || !top)
                    return false;
                top = 0;
                return true;
            }
        ulong available() => 1 - top;
    }

    static struct Space
    {
        int failures;
        bool throws;
        uint place(Slot e)
        {
            if (failures-- > 0)
            {
                if (throws)
                    throw new Exception("no placement");
                return 0;
            }
            return 1;
        }
    }

    static assert(!__traits(compiles, Bound!(One!(true, false), Space)));

    void check(P)(P parent, bool throws)
    {
        auto b = Bound!(P, Space)(parent, Space(1, throws));
        bool thrown;
        try
            assert(!b.allocate(1));
        catch (Exception)
            thrown = true;
        assert(thrown == throws && b.available == 1);
        assert(b.allocate(1).extent == Slot(0, 1) && b.available == 0);
    }

    foreach (throws; [false, true])
    {
        ulong top;
        check(One!(true, true)(&top), throws);
        check(One!(false, false)(), throws);
        check(One!(false, true)(), throws);
    }
}
