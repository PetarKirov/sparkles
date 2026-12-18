/**
Every combinator over every building block and combinator, two levels deep:
each composition either compiles and keeps the protocol, or is one the
library rejects on purpose, and the rejections are exactly those.

For each composition that compiles: a range allocator's `ExtentOf` can be
formed; and over a short run of allocations, some of whose placements a
`Bound` refuses, the empty extent's `deallocate` succeeds and changes
nothing (RAL2), a request that fails changes no `available` (RAL5), and
every extent handed out returns, newest first, leaving `available` as it
began.
*/
module tests_compose;

import std.meta : AliasSeq;

import range_alloc;
import matrix : HeapFactory, StillClock;

/// A space that places most extents and refuses some, and counts releases.
struct Flaky
{
    uint placed, released;
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => (e.offset / 16) % 5 == 4 ? 0 : ++placed;
    void release(uint h, Extent!Bytes e) @safe pure nothrow @nogc
    {
        ++released;
    }
}

alias Ring = FrameRing!(BumpRange!Bytes, 2, StillClock);
alias List = AllocatorList!(OffsetHeap!Bytes, HeapFactory, 4, 1 << 20);

alias Inners = AliasSeq!(
    BumpRange!Bytes, BitmapBlocks!16, OffsetHeap!Bytes, TlsfHeap!Bytes, TlsfHeap!(Bytes, Mallocator, 3, 6),
    Ring, List, Segregator!(64, BitmapBlocks!16, OffsetHeap!Bytes),
    FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes));

import std.experimental.allocator.mallocator : Mallocator;

template Stats(X) { alias Stats = StatsCollector!X; }
template Timed(X) { alias Timed = Retiring!(X, StillClock); }
template Clockless(X) { alias Clockless = Retiring!(X, void); }
template Bind(X) { alias Bind = Bound!(X, Flaky); }

alias Wrappers = AliasSeq!(Stats, Timed, Clockless, Bind);

// The compositions the library refuses, and why.
template rejected(alias W, X)
{
    static if (__traits(isSame, W, Timed))
        enum rejected = !__traits(compiles, (ref X x) { bool ok = x.deallocate(CurrencyOf!X.init); });
    else static if (__traits(isSame, W, Stats) || __traits(isSame, W, Bind))
        enum rejected = !isRangeAllocator!X; // a `Bound` hands out `Placed`, not extents
    else
        enum rejected = false;
}

// The configured instance of each building block; wrappers set up their parents.
void setUp(C)(ref C c)
{
    static if (is(C == BumpRange!Bytes))
        c = BumpRange!Bytes(0, 4096);
    else static if (is(C == BitmapBlocks!16))
        c = BitmapBlocks!16(0, 4096);
    else static if (is(C == OffsetHeap!Bytes))
        c = OffsetHeap!Bytes(4096, 4096, 64, 16);
    else static if (is(C == TlsfHeap!(Bytes, H, b, l), H, uint b, uint l))
        c = C(8192, 4096, 64, 16);
    else static if (is(C == Ring))
    {
        c.arenas[0] = BumpRange!Bytes(0, 4096);
        c.arenas[1] = BumpRange!Bytes(4096, 4096);
        assert(c.begin());
    }
    else static if (is(C == List))
    {
    }
    else static if (is(C == Segregator!(t, S, L), ulong t, S, L))
    {
        setUp(c.small);
        c.large = OffsetHeap!Bytes(4096, 4096, 64, 16);
    }
    else static if (is(C == FallbackAllocator!(P, F), P, F))
    {
        c.primary = BumpRange!Bytes(0, 1024);
        c.fallback = OffsetHeap!Bytes(4096, 4096, 64, 16);
    }
    else
        setUp(c.parent); // StatsCollector, Retiring, Bound
}

// Whether `C` sits on an `AllocatorList`, whose `available` grows with spaces.
template overList(C)
{
    static if (is(C == List))
        enum overList = true;
    else static if (__traits(hasMember, C, "parent"))
        enum overList = overList!(typeof(C.parent));
    else
        enum overList = false;
}

void exercise(C)()
{
    C c;
    setUp(c);
    alias Cur = CurrencyOf!C;
    static if (isRangeAllocator!C)
        static assert(isExtent!(ExtentOf!C) && is(typeof(c.allocate(ulong(1))) == ExtentOf!C), C.stringof);
    enum avail = __traits(compiles, (ref C x) { ulong n = x.available(); });
    ulong availableNow() { static if (avail) return c.available(); else return 0; }

    Cur[16] got;
    size_t count;
    const start = availableNow();
    foreach (k; 0 .. 12)
    {
        const before = availableNow();
        auto p = c.allocate(16 + 16 * (k % 3));
        if (!p)
        {
            static if (!overList!C)
                assert(availableNow() == before, C.stringof ~ ": a failed request changed `available`");
            continue;
        }
        got[count++] = p;
    }
    static if (__traits(compiles, (ref C x) { bool ok = x.deallocate(Cur.init); }))
    {
        const before = availableNow();
        assert(c.deallocate(Cur.init), C.stringof ~ ": the empty extent");
        assert(availableNow() == before, C.stringof ~ ": the empty extent changed `available`");
        const huge = availableNow();
        assert(!c.allocate(ulong.max));
        static if (!overList!C)
            assert(availableNow() == huge, C.stringof ~ ": a failed huge request changed `available`");
        foreach_reverse (k; 0 .. count)
            assert(c.deallocate(got[k]), C.stringof ~ ": newest first, every extent returns");
        static if (!overList!C)
            assert(availableNow() == start, C.stringof ~ ": `available` after every extent returned");
    }
}

@("compose.everyPairTwoDeep")
@safe
unittest
{
    size_t built, refused;
    static foreach (X; Inners)
    {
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
        exercise!X();
    }
    assert(built > 100 && refused > 10);
}
