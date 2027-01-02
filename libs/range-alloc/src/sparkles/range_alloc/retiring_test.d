/**
`Retiring`'s own behaviour, case by case: what collects first, a queue that
cannot grow, a parent that refuses or throws, and over a binding.
*/
module sparkles.range_alloc.retiring_test;

import sparkles.range_alloc;
import sparkles.range_alloc.retiring_model_test : TestClock;

private alias Bits = BitmapBlocks!(1, Slots);

@("retiring.failedRequestStillCollects")
@safe pure nothrow @nogc
unittest
{
    // The request fails, yet what was due went back first (RAL5).
    auto r = Retiring!(Bits, TestClock)(Bits(0, 4), TestClock());
    const a = r.allocate(2);
    assert(r.deallocate(a, 1) && r.available == 2);
    r.clock.value = 1;
    assert(!r.allocate(8));
    assert(r.pending == 0 && r.available == 4);
}

@("retiring.everyAllocationCollectsFirst")
@safe pure nothrow @nogc
unittest
{
    alias Heap = TlsfHeap!Slots;
    auto r = Retiring!(Heap, TestClock)(Heap(0, 64, 8), TestClock());
    // `allocateAll` needs the whole space back.
    auto all = r.allocateAll();
    assert(all.length == 64 && r.deallocate(all, 1));
    assert(!r.allocateAll());
    r.clock.value = 1;
    assert(r.allocateAll() == all && r.lastUsePoint == 1);
    assert(r.deallocate(all, 2));
    r.clock.value = 2;
    // `expand`, over a neighbour that is due; its point comes with it.
    auto a = r.allocate(8);
    const b = r.allocate(8);
    assert(r.lastUsePoint == 2 && r.deallocate(b, 5));
    assert(!r.expand(a, 4) && a.length == 8);
    r.clock.value = 5;
    assert(r.expand(a, 4) && a.length == 12 && r.lastUsePoint == 5);
    // At or after each unit's last use: 2, or the 5 of what it once joined.
    assert(r.alignedAllocate(16, 16).offset == 16 && r.lastUsePoint >= 2 && r.lastUsePoint <= 5);
    // A retired extent does not grow, nor the empty one by anything.
    auto gone = a;
    assert(r.deallocate(a, 9) && !r.expand(gone, 1));
    Extent!Slots none;
    assert(r.expand(none, 0) && !r.expand(none, 1) && r.deallocate(none, 9));
}

@("retiring.pointsOfTheLastSuccessOnly")
@safe pure nothrow @nogc
unittest
{
    auto r = Retiring!(Bits, TestClock)(Bits(0, 2), TestClock(3));
    const a = r.allocate(1), b = r.allocate(1);
    assert(r.lastUsePoint == 0);
    assert(r.deallocate(a, 3)); // reached: freed at once, its point kept
    assert(r.pending == 0 && r.lastUsePoint == 0);
    assert(r.allocate(1) == a && r.lastUsePoint == 3);
    assert(!r.allocate(1) && r.lastUsePoint == 3); // a failure changes nothing
    assert(r.deallocate(b, 3) && r.lastUsePoint == 3);
}

/// A host allocator that gives out `left` blocks and no more.
private struct Rationed
{
    import std.experimental.allocator.mallocator : Mallocator;

    enum uint alignment = 16;
    int* left;
    void[] allocate(size_t n) @trusted
        => (*left)-- > 0 ? Mallocator.instance.allocate(n) : null;
    bool deallocate(void[] b) @system => Mallocator.instance.deallocate(b);
}

@("retiring.queueOutOfMemory")
@system
unittest
{
    // Each way the host can refuse: the extent stays live and the caller's.
    foreach (blocks; 0 .. 2)
    {
        int left = blocks;
        auto bits = Bits(0, 2);
        {
            auto r = Retiring!(Bits*, TestClock, Rationed)(Rationed(&left), &bits, TestClock());
            const a = r.allocate(1);
            assert(!r.deallocate(a, 1));
            assert(r.isLive(a) && bits.isLive(a) && r.pending == 0 && r.outstanding == 0);
            left = 2;
            assert(r.deallocate(a, 1) && r.pending == 1); // later, it can
            r.clock.value = 1;
            assert(r.collect() == Collected(1, 0));
        }
        assert(bits.empty == Ternary.yes);
    }
}

@("retiring.queueGrowsInOrder")
@system
unittest
{
    auto bits = Bits(0, 200);
    auto r = Retiring!(Bits*, TestClock)(&bits, TestClock());
    Extent!Slots[200] e;
    foreach (i, ref x; e)
        x = r.allocate(1);
    // The queue wraps around its ring, then grows.
    foreach (i; 0 .. 10)
        assert(r.deallocate(e[i], 1 + i));
    r.clock.value = 8;
    assert(r.collect() == Collected(8, 0) && r.nextPoint == 9);
    foreach (i; 10 .. 200)
        assert(r.deallocate(e[i], 1 + i));
    assert(r.pending == 192 && r.outstanding == 192);
    foreach (i; 8 .. 200)
    {
        assert(r.nextPoint == 1 + i && !bits.isLive(Extent!Slots(0, 1)));
        r.clock.value = 1 + i;
        assert(r.collect() == Collected(1, 0));
        assert(!bits.isLive(e[i]) && (i == 199 || bits.isLive(e[i + 1])));
    }
}

@("retiring.aParentThatRefuses")
@system
unittest
{
    // A direct free in the parent is a programmer error the retirement cannot
    // see: its entry is counted and dropped, never offered again.
    auto bits = Bits(0, 2);
    auto r = Retiring!(Bits*, TestClock)(&bits, TestClock());
    const a = r.allocate(1), b = r.allocate(1);
    assert(r.deallocate(a, 1) && r.deallocate(b, 1) && bits.deallocate(a));
    r.clock.value = 1;
    assert(r.collect() == Collected(1, 1) && r.dropped == 1 && r.pending == 0 && r.outstanding == 0);
    assert(bits.allocate(1) == a && r.collect() == Collected.init && bits.isLive(a));
}

@("retiring.aParentThatRefusesAtOnce")
@safe pure nothrow @nogc
unittest
{
    // The point is reached and the parent refuses what it called live: the
    // free returns `false`, counts as dropped, and is not offered again.
    static struct Refusing
    {
        enum ulong alignment = 1;
        int asked;
        Extent!Slots allocate(ulong n) => Extent!Slots(0, n);
        bool isLive(Extent!Slots e) => true;
        bool freesInAnyOrder() => true;
        bool deallocate(Extent!Slots e)
        {
            ++asked;
            return false;
        }
    }

    auto r = Retiring!(Refusing, TestClock)(Refusing(), TestClock(5));
    const e = r.allocate(1);
    assert(!r.deallocate(e, 3) && r.dropped == 1 && r.pending == 0 && r.outstanding == 0);
    assert(r.collect() == Collected.init && (() @trusted => r.parent.asked)() == 1);
}

@("retiring.aParentThatThrows")
@system
unittest
{
    // A parent whose free throws, before or after it took the extent.
    static struct Throwing
    {
        Bits bits;
        bool before, after;
        int calls;
        enum ulong alignment = 1;
        Extent!Slots allocate(ulong n) => bits.allocate(n);
        bool isLive(Extent!Slots e) => bits.isLive(e);
        bool freesInAnyOrder() => true;
        bool deallocate(Extent!Slots e)
        {
            ++calls;
            if (before)
                throw new Exception("before");
            const ok = bits.deallocate(e);
            if (after)
                throw new Exception("after");
            return ok;
        }
    }

    foreach (before; [true, false])
    {
        import core.lifetime : move;

        Throwing t;
        t.bits = Bits(0, 2);
        t.before = before;
        t.after = !before;
        auto r = Retiring!(Throwing, TestClock)(move(t), TestClock());
        const a = r.allocate(1), b = r.allocate(1);
        assert(r.deallocate(a, 1) && r.deallocate(b, 1));
        r.clock.value = 1;
        bool thrown;
        try
            r.collect();
        catch (Exception)
            thrown = true;
        assert(thrown && r.pending == 1 && r.parent.calls == 1);
        // `a` has left the queue: it is never offered again.
        r.parent.before = r.parent.after = false;
        assert(r.collect() == Collected(1, 0) && r.parent.calls == 2);
        // Where the parent kept it, it is out of reach, and outstanding.
        assert(r.outstanding == before && !r.isLive(a));
        assert(r.allocate(2).length == (before ? 0 : 2));
    }
}

@("retiring.overABinding")
@system
unittest
{
    // Objects are released when the collection frees their extents, each
    // once, and abandoned ones lose their host-side state alone.
    static struct Textures
    {
        int live, native;
        uint place(Extent!Slots e) @safe pure nothrow @nogc
        {
            ++live;
            ++native;
            return cast(uint) e.offset + 1;
        }
        void release(uint h, Extent!Slots e) @safe pure nothrow @nogc
        {
            --live;
            --native;
        }
        void abandon(uint h) @safe pure nothrow @nogc { --live; }
    }

    static struct Silent
    {
        uint place(Extent!Slots e) @safe pure nothrow @nogc => 1;
        void release(uint h, Extent!Slots e) @safe pure nothrow @nogc
        {
        }
    }

    alias Heap = Bound!(Bits, Textures);
    auto r = Retiring!(Heap, TestClock)(Heap(Bits(0, 4), Textures()), TestClock());
    auto a = r.allocate(1), b = r.allocate(1), c = r.allocate(1);
    ref Textures space() => r.parent.placer;
    assert(r.deallocate(a, 1) && !r.deallocate(a, 1) && space.live == 3);
    assert(r.deallocate(b, 2) && !r.isLive(b) && r.isLive(c));
    r.clock.value = 1;
    assert(r.collect() == Collected(1, 0) && space.native == 2);
    assert(r.abandonAll() == 1 && space.live == 1 && space.native == 2);
    r.clock.value = 9;
    assert(r.collect() == Collected.init && r.available == 2 && !r.deallocate(b, 9));
    assert(space.native == 2);
    static assert(!__traits(hasMember, Retiring!(Bound!(Bits, Silent), TestClock), "abandonAll"));
}

@("retiring.handlesKeepTheirTargetsAlive")
@system
unittest
{
    // A queued handle that points into the GC heap keeps it alive, though the
    // queue lies in host memory the collector does not scan.
    static struct Boxes
    {
        int whole;
        int* place(Extent!Slots e) @safe => new int(7);
        void release(int* h, Extent!Slots e) @safe nothrow { whole += *h == 7; }
    }

    import core.memory : GC;

    alias B = Bound!(Bits, Boxes);
    auto r = Retiring!(B, TestClock)(B(Bits(0, 64), Boxes()), TestClock());
    foreach (k; 0 .. 40) // past the queue's first 16 slots: it grows
    {
        auto p = r.allocate(1);
        assert(p && *p.handle == 7 && r.deallocate(p, 1 + k));
    }
    GC.collect();
    foreach (k; 0 .. 200)
        cast(void) new int(9); // over what was freed, if anything was
    r.clock.value = 40;
    assert(r.collect() == Collected(40, 0) && r.parent.placer.whole == 40);
}

@("retiring.noClockIsTheParent")
@safe pure nothrow @nogc
unittest
{
    static struct Space
    {
        uint place(Extent!Slots e) => 1;
    }

    static assert(is(Retiring!(Bits, void) == Bits));
    static assert(is(Retiring!(Bound!(Bits, Space), void) == Bound!(Bits, Space)));
    static assert(is(Retiring!(BumpRange!Slots, void) == BumpRange!Slots));
}

@("retiring.aListOfUnequalGranules")
@safe pure nothrow @nogc
unittest
{
    // Space 0 rounds to 64 units, space 1 to one: what an extent of space 1
    // occupies is not what space 0 says.
    static struct Spaces
    {
        bool create(uint index, ulong base, ulong atLeast, ref TlsfHeap!Bytes space) @safe pure nothrow @nogc
        {
            space = TlsfHeap!Bytes(base, 64, 8, index ? 1 : 64);
            return true;
        }
    }

    alias List = AllocatorList!(TlsfHeap!Bytes, Spaces, 2, 64);
    auto r = Retiring!(List, TestClock)(List(Spaces()), TestClock());
    const whole = r.allocate(64), a = r.allocate(16), b = r.allocate(16);
    assert(whole.offset == 0 && a.offset == 64 && b.offset == 80);
    assert(r.deallocate(a, 1));
    assert(r.isLive(b) && !r.isLive(a));
    assert(r.deallocate(b, 2));
    // And in space 0, whose granule holds an extent alone.
    assert(r.deallocate(whole, 3) && r.outstanding == 3);
    r.clock.value = 3;
    assert(r.collect() == Collected(3, 0) && r.empty == Ternary.yes);
    const again = r.allocate(40); // space 0 emptied last, and is dropped first
    assert(again.offset == 64 && r.lastUsePoint >= 2);
}
