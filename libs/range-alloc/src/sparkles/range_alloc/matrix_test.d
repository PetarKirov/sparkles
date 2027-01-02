/**
The capability matrix: which optional primitives each building block and
composition has, computed by the same traits every combinator uses. The
package's reference (`docs/libs/range-alloc/reference/api.md`) shows the same
table: change both.

Then each combinator over a parent with $(I one) optional primitive at a
time, and over the minimal parent: a composite must neither claim what its
parts lack nor drop what they have (RAL3).
*/
module sparkles.range_alloc.matrix_test;

import std.array : join;
import std.format : format;
import std.meta : AliasSeq;

import sparkles.range_alloc;
import sparkles.range_alloc.retiring_model_test : TestClock;

private struct HeapFactory
{
    bool create(uint index, ulong base, ulong atLeast, ref TlsfHeap!Bytes space) @safe pure nothrow @nogc
    {
        space = TlsfHeap!Bytes(base, 1 << 20, 16, 16);
        return true;
    }
}

private struct TextureSpace
{
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => 1;
    void release(uint handle, Extent!Bytes e) @safe pure nothrow @nogc
    {
    }
}

private alias Columns = AliasSeq!(
    BumpRange!Bytes,
    BitmapBlocks!256,
    OffsetHeap!Bytes,
    TlsfHeap!Bytes,
    Segregator!(4096, BitmapBlocks!256, TlsfHeap!Bytes),
    FallbackAllocator!(BitmapBlocks!256, TlsfHeap!Bytes),
    FallbackAllocator!(BumpRange!Bytes, TlsfHeap!Bytes),
    StatsCollector!(TlsfHeap!Bytes),
    AllocatorList!(TlsfHeap!Bytes, HeapFactory),
    Retiring!(BitmapBlocks!(1, Slots), TestClock),
    FrameRing!(BumpRange!Bytes, 3, TestClock),
    Bound!(TlsfHeap!Bytes, TextureSpace),
);

private static immutable columnNames = [
    "Bump", "Bitmap", "Offset", "Tlsf", "Segreg", "Fallbk", "FallBmp", "Stats", "List", "Retire", "Ring", "Bound",
];

private static immutable expected = [
    "primitive        Bump    Bitmap  Offset  Tlsf    Segreg  Fallbk  FallBmp Stats   List    Retire  Ring    Bound",
    "alignedAllocate  yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes",
    "goodAllocSize    yes     yes     yes     yes     yes     -       -       yes     yes     yes     yes     yes",
    "deallocate       yes     yes     yes     yes     yes     yes     yes     yes     yes     -       -       yes",
    "deallocateAll    yes     yes     yes     yes     yes     yes     yes     yes     yes     -       -       -",
    "owns             yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes",
    "expand           yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     -",
    "empty            yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes",
    "allocateAll      yes     yes     yes     yes     -       -       -       yes     -       yes     -       yes",
    "available        yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes",
    "space            yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     -",
    "isLive           -       yes     yes     yes     yes     yes     -       yes     yes     yes     -       yes",
    "freesInAnyOrder  -       yes     yes     yes     yes     yes     -       yes     yes     yes     -       yes",
    "retirementMark   -       yes     yes     yes     yes     yes     yes     yes     yes     yes     -       yes",
    "busyMark         yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes     yes",
    "deallocateAllAt  -       -       -       -       -       -       -       -       -       yes     -       -",
    "lastUsePoint     -       -       -       -       -       -       -       -       -       yes     -       -",
];

private string[] capabilityMatrix() @safe pure
{
    string heads = format("%-16s ", "primitive");
    foreach (name; columnNames)
        heads ~= format("%-8s", name);
    string[] rows = [heads];
    static foreach (p; optionalPrimitives)
    {{
        string row = format("%-16s ", p);
        static foreach (A; Columns)
            row ~= hasPrimitiveIn!(A, p) ? "yes     " : "-       ";
        rows ~= row;
    }}
    return rows;
}

@("matrix.buildingBlocksAndCompositions")
@safe
unittest
{
    import std.algorithm : equal, map;
    import std.string : stripRight;

    const got = capabilityMatrix();
    assert(got.map!stripRight.equal(expected), "the capability matrix changed:\n" ~ got.join("\n"));
}

// ── one optional primitive at a time ────────────────────────────────────────

private bool among(string name, const string[] names...) @safe pure nothrow @nogc
{
    foreach (n; names)
        if (n == name)
            return true;
    return false;
}

/// The two required primitives, and `names`. Nothing it returns matters.
struct Only(names...)
{
    private RetirementMark mark;
    private BusyMark busy;

    alias E = Extent!Slots;
    enum ulong alignment = 1;
    E allocate(ulong n) @safe pure nothrow @nogc => E.init;
    static if (among("alignedAllocate", names))
        E alignedAllocate(ulong n, ulong a) @safe pure nothrow @nogc => E.init;
    static if (among("goodAllocSize", names))
        ulong goodAllocSize(ulong n) @safe pure nothrow @nogc => n;
    static if (among("deallocate", names))
        bool deallocate(E e) @safe pure nothrow @nogc => !e;
    static if (among("deallocateAll", names))
        bool deallocateAll() @safe pure nothrow @nogc => true;
    static if (among("owns", names))
        Ternary owns(E e) @safe pure nothrow @nogc => Ternary.no;
    static if (among("expand", names))
        bool expand(ref E e, ulong delta) @safe pure nothrow @nogc => false;
    static if (among("empty", names))
        Ternary empty() @safe pure nothrow @nogc => Ternary.yes;
    static if (among("allocateAll", names))
        E allocateAll() @safe pure nothrow @nogc => E.init;
    static if (among("available", names))
        ulong available() @safe pure nothrow @nogc => 0;
    static if (among("space", names))
        E space() @safe pure nothrow @nogc => E.init;
    static if (among("isLive", names))
        bool isLive(E e) @safe pure nothrow @nogc => false;
    static if (among("freesInAnyOrder", names))
        bool freesInAnyOrder() @safe pure nothrow @nogc => true;
    static if (among("retirementMark", names))
        ref RetirementMark retirementMark() return @safe pure nothrow @nogc => mark;
    static if (among("busyMark", names))
        ref BusyMark busyMark() return @safe pure nothrow @nogc => busy;
    static if (among("deallocateAllAt", names))
        bool deallocateAllAt(ulong at) @safe pure nothrow @nogc => false;
    static if (among("lastUsePoint", names))
        ulong lastUsePoint() @safe pure nothrow @nogc => 0;
}

private struct NoFactory(A)
{
    bool create(uint, ulong, ulong, ref A) @safe pure nothrow @nogc => false;
}

private struct SlotSpace
{
    uint place(Extent!Slots e) @safe pure nothrow @nogc => cast(uint) e.offset + 1;
}

private struct ReleasingSlotSpace
{
    uint place(Extent!Slots e) @safe pure nothrow @nogc => 1;
    void release(uint, Extent!Slots) @safe pure nothrow @nogc
    {
    }
}

@("matrix.only.exposesExactlyItsNames")
@safe
unittest
{
    static assert(isRangeAllocator!(Only!()));
    static foreach (p; optionalPrimitives)
    {
        static assert(!hasPrimitive!(Only!(), p), p);
        static foreach (q; optionalPrimitives)
            static assert(hasPrimitive!(Only!p, q) == (p == q), p ~ "/" ~ q);
        static assert(hasPrimitive!(Only!p*, p), p); // through a pointer too
    }
}

// A set of primitives: bit `i` for `optionalPrimitives[i]`. Whole sets are
// compared, one a type, for a check a name and a type costs the compiler a
// gigabyte.
private uint set(const string[] names...) @safe pure nothrow @nogc
{
    uint bits;
    foreach (i, p; optionalPrimitives)
        foreach (n; names)
            bits |= uint(n == p) << i;
    return bits;
}

private template setOf(A)
{
    enum uint setOf = () {
        uint bits;
        static foreach (i, p; optionalPrimitives)
            bits |= uint(hasPrimitiveIn!(A, p)) << i;
        return bits;
    }();
}

// What a combinator always has, and what only a queue has.
private enum uint busy = set("busyMark"), queueOnly = set("deallocateAllAt", "lastUsePoint");

// The primitives `A` has are `kept` of `p`, and `own`.
private enum bool hasOnly(A, string p, uint kept, uint own) = setOf!A == (set(p) & kept | own);

@("matrix.combinators.onePrimitiveAtATime")
@safe
unittest
{
    enum uint all = ~0u, passed = all & ~queueOnly;
    static foreach (p; "" ~ optionalPrimitives)
    {{
        alias P = Only!p;
        // Forwarded: exactly the parent's.
        static assert(hasOnly!(StatsCollector!P, p, passed, busy), "StatsCollector, " ~ p);
        static assert(hasOnly!(Retiring!(P, void), p, all, 0), "Retiring without a clock, " ~ p);
        static assert(hasOnly!(Bound!(P, void), p, all, 0), "Bound without a space, " ~ p);

        // Routers, which need `space`: what both parents have, but never
        // `allocateAll`; `freesInAnyOrder` needs the free it speaks of.
        alias S = Only!("space", p);
        enum uint routed = passed & ~set("allocateAll", "freesInAnyOrder"), spaced = busy | set("space");
        static assert(hasOnly!(Segregator!(8, S, S), p, routed, spaced), "Segregator, " ~ p);
        static assert(hasOnly!(FallbackAllocator!(S, S), p, routed & ~set("goodAllocSize"), spaced),
            "FallbackAllocator, " ~ p);
        // One parent's is enough where the other can only fail, or has
        // nothing to mark.
        enum uint either = set("alignedAllocate", "expand", "retirementMark");
        static assert(hasOnly!(FallbackAllocator!(S, Only!"space"), p, either, spaced), "the primary's, " ~ p);
        static assert(hasOnly!(FallbackAllocator!(Only!"space", S), p, either, spaced), "the fallback's, " ~ p);

        // A list can always drop its spaces, and spans them; the mark is its own.
        static assert(hasOnly!(AllocatorList!(P, NoFactory!P, 2), p, passed & ~set("allocateAll"),
            spaced | set("deallocateAll", "retirementMark")), "AllocatorList, " ~ p);

        // A frame ring needs arenas it can empty; frees are a frame's.
        static assert(hasOnly!(FrameRing!(Only!("deallocateAll", "space", p), 2, TestClock), p,
            routed & ~set("deallocate", "deallocateAll"), spaced), "FrameRing, " ~ p);
        static assert(__traits(compiles, FrameRing!(P, 2, TestClock)) == (p == "deallocateAll"));

        // A queue, over what it needs and one more; over less it does not compile.
        enum uint replaced = set("deallocate", "deallocateAll", "deallocateAllAt");
        static assert(hasOnly!(Retiring!(Only!("deallocate", "isLive", "freesInAnyOrder", p), TestClock), p,
            all & ~replaced, busy | set("isLive", "freesInAnyOrder", "lastUsePoint")
            | (p == "deallocateAll" ? set("deallocateAllAt") : 0)), "Retiring, " ~ p);
        static assert(!__traits(compiles, Retiring!(P, TestClock)));

        // `Bound`, in its own currency; no `deallocateAll` past a `release`.
        alias D = Only!("deallocate", p);
        enum uint placed = passed & ~set("expand", "space");
        static assert(hasOnly!(Bound!(D, SlotSpace), p, placed, busy | set("deallocate")), "Bound, " ~ p);
        static assert(hasOnly!(Bound!(D, ReleasingSlotSpace), p, placed & ~set("deallocateAll"),
            busy | set("deallocate")), "Bound that releases, " ~ p);
    }}
}

@("matrix.compositionOrder")
@safe
unittest
{
    // Order matters and is visible in the types: `Retiring` outside a
    // `Segregator` defers both sides; inside, its side has no plain free, so
    // the whole has none.
    alias Small = BitmapBlocks!(1, Slots);
    alias Large = TlsfHeap!Slots;
    alias Outer = Retiring!(Segregator!(4, Small, Large), TestClock);
    alias Inner = Segregator!(4, Retiring!(Small, TestClock), Large);
    static assert(__traits(compiles, (ref Outer o) => o.deallocate(Extent!Slots(0, 1), 5UL)));
    static assert(!hasDeallocate!Inner && !__traits(hasMember, Inner, "deallocate"));
}

// ── malformed primitives, through every combinator ──────────────────────────

/// Exact primitives (what the combinators need of a parent), and every other
/// one malformed: a template, a `ref` or `double` request, a by-value extent,
/// a variadic tail, a mark by value.
private struct Malformed
{
    enum ulong alignment = 16;
    Extent!Bytes allocate(ulong n) @safe pure nothrow @nogc => Extent!Bytes(0, n);
    bool deallocate(Extent!Bytes e) @safe pure nothrow @nogc => true;
    bool deallocateAll() @safe pure nothrow @nogc => true;
    Ternary owns(Extent!Bytes e) @safe pure nothrow @nogc => Ternary.no;
    Extent!Bytes space() @safe pure nothrow @nogc => Extent!Bytes.init;
    bool isLive(Extent!Bytes e) @safe pure nothrow @nogc => false;
    bool freesInAnyOrder() @safe pure nothrow @nogc => true;

    Extent!Bytes alignedAllocate(T = void)(ref ulong n, ulong a) => Extent!Bytes(0, n);
    ulong goodAllocSize(double n) @safe pure nothrow @nogc => 1;
    bool expand(Extent!Bytes e, ulong d) @safe pure nothrow @nogc => true;
    Ternary empty(T = void)() => Ternary.yes;
    Extent!Bytes allocateAll(T = void)() => Extent!Bytes.init;
    ulong available(...) @safe pure nothrow @nogc => 0;
    RetirementMark* retirementMark() @safe pure nothrow @nogc => null;
    bool busyMark() @safe pure nothrow @nogc => false;
    bool deallocateAllAt(uint point) @safe pure nothrow @nogc => false;
    uint lastUsePoint() @safe pure nothrow @nogc => 0;
}

/// `Malformed` with only its exact primitives.
private struct Proper
{
    enum ulong alignment = 16;
    Extent!Bytes allocate(ulong n) @safe pure nothrow @nogc => Extent!Bytes(0, n);
    bool deallocate(Extent!Bytes e) @safe pure nothrow @nogc => true;
    bool deallocateAll() @safe pure nothrow @nogc => true;
    Ternary owns(Extent!Bytes e) @safe pure nothrow @nogc => Ternary.no;
    Extent!Bytes space() @safe pure nothrow @nogc => Extent!Bytes.init;
    bool isLive(Extent!Bytes e) @safe pure nothrow @nogc => false;
    bool freesInAnyOrder() @safe pure nothrow @nogc => true;
}

private struct BytesSpace
{
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => 1;
}

private template WStats(X) { alias WStats = StatsCollector!X; }
private template WTimed(X) { alias WTimed = Retiring!(X, TestClock); }
private template WSmallSide(X) { alias WSmallSide = Segregator!(64, X, Proper); }
private template WLargeSide(X) { alias WLargeSide = Segregator!(64, Proper, X); }
private template WPrimary(X) { alias WPrimary = FallbackAllocator!(X, Proper); }
private template WFallback(X) { alias WFallback = FallbackAllocator!(Proper, X); }
private template WList(X) { alias WList = AllocatorList!(X, NoFactory!X); }
private template WRing(X) { alias WRing = FrameRing!(X, 2, TestClock); }
private template WBound(X) { alias WBound = Bound!(X, BytesSpace); }

@("matrix.malformedPrimitivesThroughEveryCombinator")
@safe
unittest
{
    // The traits reject `Malformed`'s other members, so no combinator may
    // advertise them: each has over `Malformed` exactly the primitives it has
    // over `Proper`, one wrapper deep and two.
    static foreach (name; optionalPrimitives)
        static assert(hasPrimitive!(Malformed, name) == hasPrimitive!(Proper, name), name);
    alias Ws = AliasSeq!(WStats, WTimed, WSmallSide, WLargeSide, WPrimary, WFallback, WList, WRing, WBound);
    static foreach (W; Ws)
    {
        static assert(setOf!(W!Malformed) == setOf!(W!Proper), W.stringof);
        static foreach (V; AliasSeq!(WStats, WTimed, WBound))
            static if (__traits(compiles, V!(W!Proper).init))
                static assert(setOf!(V!(W!Malformed)) == setOf!(V!(W!Proper)), V.stringof ~ "!" ~ W.stringof);
    }
    // A parent held by reference needs a true busy mark, not `Malformed`'s.
    static assert(!__traits(compiles, { Malformed m; auto s = StatsCollector!(Malformed*)(&m); s.allocate(1); }));
}
