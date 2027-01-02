/**
Every combinator over every building block and combinator, two levels deep:
each composition either compiles and keeps the protocol, or is one the library
rejects on purpose, and the rejections are exactly those.

Each that compiles runs a short sequence of allocations, some of whose
placements a `Bound` refuses: the empty extent's `deallocate` succeeds and
changes nothing (RAL2), a request that fails changes no `available` (RAL5),
and every extent handed out returns, newest first where only the newest can.
*/
module sparkles.range_alloc.compose_test;

import std.experimental.allocator.mallocator : Mallocator;
import std.meta : AliasSeq;

import sparkles.range_alloc;
import sparkles.range_alloc.retiring_model_test : TestClock;

/// A space that places most extents and refuses some, and counts releases.
private struct Flaky
{
    uint placed, released;
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => (e.offset / 16) % 5 == 4 ? 0 : ++placed;
    void release(uint h, Extent!Bytes e) @safe pure nothrow @nogc
    {
        ++released;
    }
}

private struct Heaps
{
    bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space) @safe pure nothrow @nogc
    {
        space = OffsetHeap!Bytes(base, 1 << 20, 16, 16);
        return true;
    }
}

private alias Ring = FrameRing!(BumpRange!Bytes, 2, TestClock);
private alias List = AllocatorList!(OffsetHeap!Bytes, Heaps, 4, 1 << 20);
private alias Paged = TlsfHeap!(Bytes, Mallocator, 3, 6);

private alias Inners = AliasSeq!(BumpRange!Bytes, BitmapBlocks!16, OffsetHeap!Bytes, TlsfHeap!Bytes, Paged, Ring,
    List, Segregator!(64, BitmapBlocks!16, OffsetHeap!Bytes), FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes),
    FallbackAllocator!(BitmapBlocks!16, TlsfHeap!Bytes));

private template Stats(X) { alias Stats = StatsCollector!X; }
private template Timed(X) { alias Timed = Retiring!(X, TestClock); }
private template Clockless(X) { alias Clockless = Retiring!(X, void); }
private template Bind(X) { alias Bind = Bound!(X, Flaky); }

private alias Wrappers = AliasSeq!(Stats, Timed, Clockless, Bind);

// The compositions the library refuses, and why.
private template rejected(alias W, X)
{
    static if (__traits(isSame, W, Timed))
        // A queue frees by `deallocate(e)`, in any order, what `isLive` names.
        enum rejected = !(hasPrimitiveIn!(X, "deallocate") && hasPrimitiveIn!(X, "freesInAnyOrder")
            && hasPrimitiveIn!(X, "isLive"));
    else static if (__traits(isSame, W, Stats))
        enum rejected = !isRangeAllocator!X; // a `Bound` hands out `Placed`, not extents
    else static if (__traits(isSame, W, Bind))
        // Nor can a placement be undone without `deallocate`, or a copy.
        enum rejected = !isRangeAllocator!X || !(hasDeallocate!X || __traits(isCopyable, X));
    else
        enum rejected = false;
}

// The configured instance of each building block; wrappers build their parents.
private C made(C)()
{
    static if (is(C == BumpRange!Bytes))
        return C(0, 4096);
    else static if (is(C == BitmapBlocks!16))
        return C(0, 4096);
    else static if (is(C == OffsetHeap!Bytes) || is(C == TlsfHeap!Bytes) || is(C == Paged))
        return C(4096, 4096, 64, 16);
    else static if (is(C == Ring))
    {
        BumpRange!Bytes[2] arenas = [BumpRange!Bytes(0, 4096), BumpRange!Bytes(4096, 4096)];
        auto ring = Ring(arenas, TestClock());
        assert(ring.begin());
        return ring;
    }
    else static if (is(C == List))
        return List(Heaps());
    else static if (is(C == Segregator!(t, S, L), ulong t, S, L))
        return C(made!S, made!L);
    else static if (is(C == FallbackAllocator!(P, F), P, F))
        return C(made!P, made!F);
    else static if (is(C == StatsCollector!P, P))
        return C(made!P);
    else static if (is(C == RetireQueue!(Q, TestClock, Mallocator), Q))
        return C(made!Q, TestClock(1));
    else static if (is(C == Binding!(P, Flaky), P))
        return C(made!P, Flaky());
    else
        static assert(0, C.stringof);
}

// Whether `C` sits on an `AllocatorList`, whose `available` grows with spaces.
private enum bool overList(C) = () {
    static if (is(C == List))
        return true;
    else static if (is(C == StatsCollector!P, P) || is(C == RetireQueue!(P, TestClock, Mallocator), P)
        || is(C == Binding!(P, Flaky), P))
        return overList!P;
    else
        return false;
}();

private bool free(C, P)(ref C c, P p)
{
    static if (is(C == RetireQueue!(Q, TestClock, Mallocator), Q))
        return c.deallocate(p, 1); // reached: returned at once
    else
        return c.deallocate(p);
}

private void exercise(C)()
{
    auto c = made!C;
    alias Cur = CurrencyOf!C;
    enum avail = hasPrimitiveIn!(C, "available");
    enum frees = is(C == RetireQueue!(P, TestClock, Mallocator), P) || hasPrimitiveIn!(C, "deallocate");
    ulong availableNow()
    {
        static if (avail)
            return c.available();
        else
            return 0;
    }

    Cur[16] got;
    size_t count;
    const start = availableNow();
    foreach (k; 0 .. 12)
    {
        const before = availableNow();
        auto p = c.allocate(16 + 16 * (k % 3));
        static if (!overList!C)
            if (!p)
                assert(availableNow() == before, C.stringof ~ ": a failed request changed `available`");
        if (p)
            got[count++] = p;
    }
    assert(count > 1);
    static if (frees)
    {
        const before = availableNow();
        assert(free(c, Cur.init), C.stringof ~ ": the empty extent");
        assert(availableNow() == before, C.stringof ~ ": the empty extent changed `available`");
        assert(!c.allocate(ulong.max));
        static if (!overList!C)
            assert(availableNow() == before, C.stringof ~ ": a failed huge request changed `available`");
        // A bump range takes back its last allocation alone, and a refused
        // placement undone by `deallocate`, not from a copy, was the last one.
        enum inAnyOrder = hasPrimitiveIn!(C, "freesInAnyOrder");
        enum lastReturns = inAnyOrder || !is(C == Binding!(Q, Flaky), Q) || __traits(isCopyable, Q);
        foreach_reverse (k; 0 .. count)
            assert(free(c, got[k]) || (!inAnyOrder && (k != count - 1 || !lastReturns)),
                C.stringof ~ ": an extent does not return");
        static if (inAnyOrder)
        {
            static if (!overList!C)
                assert(availableNow() == start, C.stringof ~ ": `available` after every extent returned");
            static if (hasPrimitiveIn!(C, "empty"))
                assert(c.empty == Ternary.yes);
            foreach (k; 0 .. count)
                assert(!free(c, got[k]), C.stringof ~ ": an extent returned twice");
        }
    }
}

@("compose.everyPairTwoDeep")
@safe
unittest
{
    size_t built, refused;
    static foreach (X; Inners)
    {
        exercise!X();
        static foreach (W1; Wrappers)
        {{
            static if (rejected!(W1, X))
            {
                static assert(!__traits(compiles, W1!X.init), W1.stringof ~ "!" ~ X.stringof ~ " should be refused");
                ++refused;
            }
            else
            {
                exercise!(W1!X)();
                ++built;
                static foreach (W2; Wrappers)
                {{
                    static if (rejected!(W2, W1!X))
                    {
                        static assert(!__traits(compiles, W2!(W1!X).init),
                            W2.stringof ~ "!(" ~ W1.stringof ~ "!" ~ X.stringof ~ ") should be refused");
                        ++refused;
                    }
                    else
                    {
                        exercise!(W2!(W1!X))();
                        ++built;
                    }
                }}
            }
        }}
    }
    assert(built > 80 && refused > 30);
}

// Parents held by reference work as those held by value.
@("compose.parentsByReference")
@system
unittest
{
    auto small = BitmapBlocks!16(0, 4096);
    auto large = TlsfHeap!Bytes(4096, 4096, 64, 16);
    alias Split = Segregator!(64, BitmapBlocks!16*, TlsfHeap!Bytes*);
    auto split = Split(&small, &large);
    auto stats = StatsCollector!(Split*)(&split);
    auto textures = Bound!(StatsCollector!(Split*)*, Flaky)(&stats, Flaky());
    auto retiring = Retiring!(typeof(textures)*, TestClock)(&textures, TestClock());

    auto a = retiring.allocate(16), b = retiring.allocate(100);
    assert(a.extent.offset == 0 && b.extent.offset == 4096);
    assert(small.isLive(a.extent) && large.isLive(b.extent) && stats.stats.allocations == 2);
    assert(retiring.deallocate(a, 1) && small.isLive(a.extent) && !retiring.isLive(a));
    // The queue counts its extents at every parent it claims: both refuse.
    assert(!small.deallocateAll() && !large.deallocateAll() && !split.deallocateAll());
    retiring.clock.value = 1;
    assert(retiring.collect() == Collected(1, 0) && small.empty == Ternary.yes);
    assert(textures.placer.released == 1);
    assert(!hasPrimitiveIn!(typeof(textures), "deallocateAll"));
    assert(split.deallocateAll() && large.empty == Ternary.yes); // nothing outstanding
}

@("compose.statsOverAListOfUnequalGranules")
@system pure nothrow @nogc
unittest
{
    // `c` is counted while space 0, which rounds to 64 units, is live, and
    // returned once it is gone.
    static struct Spaces
    {
        bool create(uint index, ulong base, ulong atLeast, ref TlsfHeap!Bytes space) @safe pure nothrow @nogc
        {
            space = TlsfHeap!Bytes(base, 64, 8, index ? 1 : 64);
            return true;
        }
    }

    alias Uneven = AllocatorList!(TlsfHeap!Bytes, Spaces, 3, 64);
    auto list = Uneven(Spaces());
    auto stats = StatsCollector!(Uneven*)(&list);
    const a = stats.allocate(64), b = stats.allocate(64);
    auto c = stats.allocate(16);
    assert(stats.deallocate(b) && stats.deallocate(a));
    list.trim();
    assert(list.liveSpaces == 2 && !stats.isLive(a));
    assert(stats.expand(c, 8) && stats.deallocate(c));
    assert(stats.stats.liveUnits == 0 && stats.stats.peakUnits == 144);
}

@("compose.boundOverAListOfUnequalAlignments")
@system pure nothrow @nogc
unittest
{
    // A parent without `alignedAllocate` says its alignment before it makes
    // the space the extent comes from.
    static struct One // a space of one extent
    {
        alias E = Extent!Bytes;
        ulong alignment = 1, at, size;
        bool used;
        BusyMark busy;

    @safe pure nothrow @nogc:
        E allocate(ulong n)
        {
            if (used || n == 0 || n > size)
                return E.init;
            used = true;
            return E(at, n);
        }

        bool deallocate(E e)
        {
            if (e && (!used || e.offset != at))
                return false;
            used = used && !e;
            return true;
        }

        E space() const => E(at, size);
        ref BusyMark busyMark() return => busy;
    }

    static struct Ones
    {
        bool create(uint index, ulong base, ulong atLeast, ref One space) @safe pure nothrow @nogc
        {
            space.alignment = index ? 1 : 64;
            space.at = base + index;
            space.size = 64;
            return true;
        }
    }

    static struct Desc
    {
    }

    static struct Textures
    {
        alias Handle = uint;
        uint placed;
        Requirements requirements(Desc) @safe pure nothrow @nogc => Requirements(64, 64);
        uint place(Extent!Bytes e, Desc) @safe pure nothrow @nogc
        {
            assert(e.offset % 64 == 0, "an object placed off its alignment");
            return ++placed;
        }
    }

    alias Uneven = AllocatorList!(One, Ones, 2, 1024);
    auto list = Uneven(Ones());
    assert(list.allocate(64).offset == 0 && list.alignment == 64);
    auto bound = Bound!(Uneven*, Textures)(&list, Textures());
    assert(!bound.allocate(Desc()) && bound.placer.placed == 0);
    assert(list.allocate(64).offset == 1025); // given back
}
