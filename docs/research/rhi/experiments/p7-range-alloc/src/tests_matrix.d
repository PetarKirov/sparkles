/**
The capability matrix (DbI guidelines §9.1): which optional primitives each
building block and composition has, computed by the same traits every
combinator uses, printed by `p7-bench --matrix` and asserted here against the
table in the README.

Then each combinator over a parent with $(I one) optional primitive at a
time, and over the minimal parent: a composite must neither claim what its
parts lack nor drop what they have (§4.4).
*/
module tests_matrix;

import std.meta : AliasSeq;

import range_alloc;
import range_alloc.forward : ForwardPrimitives;

import matrix;

@("matrix.buildingBlocksAndCompositions")
@safe
unittest
{
    static foreach (A; Columns)
        static assert(isRangeAllocator!A || is(A == Bound!(B, S), B, S), A.stringof);
    const got = capabilityMatrix();
    assert(got == expectedMatrix, "the capability matrix changed:\n" ~ got);
}

// ── one optional primitive at a time ────────────────────────────────────────

/// Every primitive, over a `BitmapBlocks` (it has them all).
alias Full = BitmapBlocks!(1, Slots);

/// `Full` reduced to the required primitives plus `names`.
struct Only(names...)
{
    Full full;

    ulong alignment() => full.alignment;
    Extent!Slots allocate(ulong n) => full.allocate(n);

    private static string[] skipped()
    {
        string[] s;
        foreach (p; optionalPrimitives)
        {
            bool keep;
            foreach (n; names)
                keep |= n == p;
            if (!keep)
                s ~= p;
        }
        return s;
    }

    mixin ForwardPrimitives!("full", skipped());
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
    }
}

@("matrix.combinators.minimalParent")
@safe
unittest
{
    // The `void`/minimal baseline: over a parent with nothing optional, each
    // combinator adds only what it defines itself.
    alias M = Only!();
    static foreach (p; optionalPrimitives)
    {
        static assert(!hasPrimitive!(StatsCollector!M, p), p);
        static assert(!hasPrimitive!(Segregator!(8, M, M), p), p);
        static assert(!hasPrimitive!(Retiring!(M, void), p), p);
        static assert(!hasPrimitive!(Bound!(M, void), p), p);
    }
    // AllocatorList can always drop its spaces.
    static assert(hasPrimitive!(AllocatorList!(M, NoFactory!M), "deallocateAll"));
}

struct NoFactory(A)
{
    bool create(uint, ulong, ulong, ref A) => false;
}

@("matrix.combinators.onePrimitiveAtATime")
@safe
unittest
{
    static foreach (p; optionalPrimitives)
    {{
        alias P = Only!p;
        // Forwarders: exactly the parent's.
        static foreach (q; optionalPrimitives)
        {
            static assert(hasPrimitive!(StatsCollector!P, q) == (p == q), "Stats " ~ p ~ "/" ~ q);
            static assert(hasPrimitive!(Retiring!(P, void), q) == (p == q), "Retiring!void " ~ p ~ "/" ~ q);
            static assert(hasPrimitive!(Bound!(P, void), q) == (p == q), "Bound!void " ~ p ~ "/" ~ q);
            // Segregator: what both parents have, but never `allocateAll`.
            static assert(hasPrimitive!(Segregator!(8, P, P), q) == (p == q && q != "allocateAll"),
                "Segregator " ~ p ~ "/" ~ q);
        }
        // FallbackAllocator needs `owns` of its primary.
        alias F = FallbackAllocator!(Only!("owns", p), P);
        static assert(hasPrimitive!(F, "alignedAllocate") == (p == "alignedAllocate"), "Fallback " ~ p);
        static assert(hasPrimitive!(F, "deallocate") == (p == "deallocate"), "Fallback " ~ p);
        static assert(hasPrimitive!(F, "owns") == (p == "owns"), "Fallback " ~ p);
        static assert(hasPrimitive!(F, "expand") == (p == "expand"), "Fallback " ~ p);
        static assert(!hasPrimitive!(F, "allocateAll") && !hasPrimitive!(F, "goodAllocSize"));
        // AllocatorList: routes what each space has.
        alias L = AllocatorList!(P, NoFactory!P);
        static foreach (q; ["alignedAllocate", "deallocate", "owns", "expand", "empty", "available"])
            static assert(hasPrimitive!(L, q) == (p == q), "List " ~ p ~ "/" ~ q);
        // Retiring with a clock: `deallocate` needs the parent's.
        static if (p == "deallocate")
            static assert(hasPrimitive!(Retiring!(P, StillClock), "deallocate"));
        else
            static assert(!__traits(compiles, { Retiring!(P, StillClock) r; }));
    }}
}

@("matrix.combinators.twoPrimitives")
@safe
unittest
{
    // Combinations that change behaviour: `deallocate` + `empty` lets
    // AllocatorList drop emptied spaces; `deallocate` + `deallocateAll` gives
    // Retiring a `deallocateAll` that also drops its queue.
    alias DE = Only!("deallocate", "empty");
    static assert(hasPrimitive!(AllocatorList!(DE, NoFactory!DE), "empty"));
    alias DA = Only!("deallocate", "deallocateAll");
    static assert(hasPrimitive!(Retiring!(DA, StillClock), "deallocateAll"));
    static assert(!hasPrimitive!(Retiring!(Only!"deallocate", StillClock), "deallocateAll"));
    // A `Space` with `release` takes `deallocateAll` away from `Bound`.
    static assert(!__traits(hasMember, Bound!(Only!("deallocate", "deallocateAll"), TextureSpaceSlots),
        "deallocateAll"));
    static assert(__traits(hasMember, Bound!(Only!("deallocate", "deallocateAll"), SlotSpace), "deallocateAll"));
}

struct SlotSpace
{
    uint place(Extent!Slots e) @safe pure nothrow @nogc => cast(uint) e.offset + 1;
}

struct TextureSpaceSlots
{
    uint place(Extent!Slots e) @safe pure nothrow @nogc => 1;
    void release(uint, Extent!Slots) @safe pure nothrow @nogc
    {
    }
}

@("matrix.compositionOrder")
@safe
unittest
{
    // Order matters and is visible in the types: Retiring outside a
    // Segregator defers both sides; inside, only the side it wraps.
    alias Small = BitmapBlocks!(1, Slots);
    alias Large = OffsetHeap!Slots;
    alias Outer = Retiring!(Segregator!(4, Small, Large), StillClock);
    alias Inner = Segregator!(4, Retiring!(Small, StillClock), Large);
    static assert(__traits(compiles, (ref Outer o) => o.deallocate(Extent!Slots(0, 1), 5UL)));
    static assert(!__traits(compiles, (ref Inner i) => i.deallocate(Extent!Slots(0, 1), 5UL)));
    // Retiring under Segregator still forwards an immediate `deallocate`.
    static assert(hasDeallocate!Inner);
}

@("matrix.retiring.voidClockOverBindings")
@safe
unittest
{
    // `Retiring!(A, void)` is `A` for every parent, a binding whose currency
    // is a `Placed` included: the same members, by name, one primitive set
    // of the parent at a time, with and without `release`.
    enum string[] members = ["alignedAllocate", "deallocate", "deallocateAll", "owns", "empty", "available",
        "allocate"];
    static foreach (B; AliasSeq!(
        Bound!(Only!"deallocate", SlotSpace),
        Bound!(Only!"deallocate", TextureSpaceSlots),
        Bound!(Only!("deallocate", "deallocateAll", "owns", "empty", "available"), SlotSpace),
        Bound!(Only!("alignedAllocate", "deallocate"), TextureSpaceSlots),
        Bound!(Full, TextureSpaceSlots)))
    {{
        alias R = Retiring!(B, void);
        static assert(is(CurrencyOf!R == CurrencyOf!B), B.stringof);
        static foreach (name; members)
            static assert(__traits(hasMember, R, name) == __traits(hasMember, B, name), B.stringof ~ " " ~ name);
        static assert(__traits(compiles, (ref R r) { auto p = r.allocate(1UL); bool ok = r.deallocate(p); }),
            B.stringof);
    }}
}

// ── malformed primitives, through every combinator ──────────────────────────

/// Four exact primitives (what `FallbackAllocator`, `FrameRing` and a
/// clocked `Retiring` need), and every other one malformed: a template, a
/// `ref` or `double` request, a by-value extent, a variadic tail.
struct Malformed
{
    enum ulong alignment = 16;
    Extent!Bytes allocate(ulong n) @safe pure nothrow @nogc => Extent!Bytes(0, n);
    bool deallocate(Extent!Bytes e) @safe pure nothrow @nogc => true;
    bool deallocateAll() @safe pure nothrow @nogc => true;
    Ternary owns(Extent!Bytes e) @safe pure nothrow @nogc => Ternary.no;

    Extent!Bytes alignedAllocate(T = void)(ref ulong n, ulong a) => Extent!Bytes(0, n);
    ulong goodAllocSize(double n) @safe pure nothrow @nogc => 1;
    bool expand(Extent!Bytes e, ulong d) @safe pure nothrow @nogc => true;
    Ternary empty(T = void)() => Ternary.yes;
    Extent!Bytes allocateAll(T = void)() => Extent!Bytes.init;
    ulong available(...) @safe pure nothrow @nogc => 0;
}

/// `Malformed` with only its exact primitives.
struct Proper
{
    enum ulong alignment = 16;
    Extent!Bytes allocate(ulong n) @safe pure nothrow @nogc => Extent!Bytes(0, n);
    bool deallocate(Extent!Bytes e) @safe pure nothrow @nogc => true;
    bool deallocateAll() @safe pure nothrow @nogc => true;
    Ternary owns(Extent!Bytes e) @safe pure nothrow @nogc => Ternary.no;
}

struct MakeIt(X)
{
    bool create(uint index, ulong base, ulong atLeast, ref X space) @safe pure nothrow @nogc
    {
        space = X.init;
        return true;
    }
}

struct BytesSpace
{
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => 1;
    void release(uint, Extent!Bytes) @safe pure nothrow @nogc
    {
    }
}

private template present(A, string prim)
{
    static if (isRangeAllocator!A)
        enum present = hasPrimitive!(A, prim);
    else
        enum present = __traits(hasMember, A, prim);
}

template WStats(X) { alias WStats = StatsCollector!X; }
template WTimed(X) { alias WTimed = Retiring!(X, StillClock); }
template WClockless(X) { alias WClockless = Retiring!(X, void); }
template WSmallSide(X) { alias WSmallSide = Segregator!(64, X, Proper); }
template WLargeSide(X) { alias WLargeSide = Segregator!(64, Proper, X); }
template WPrimary(X) { alias WPrimary = FallbackAllocator!(X, Proper); }
template WFallback(X) { alias WFallback = FallbackAllocator!(Proper, X); }
template WList(X) { alias WList = AllocatorList!(X, MakeIt!X); }
template WRing(X) { alias WRing = FrameRing!(X, 2, StillClock); }
template WBound(X) { alias WBound = Bound!(X, BytesSpace); }

@("matrix.malformedPrimitivesThroughEveryCombinator")
@safe
unittest
{
    // The traits reject `Malformed`'s other members, so no combinator may
    // advertise them: each has over `Malformed` exactly the primitives it
    // has over `Proper`, one wrapper deep and two.
    static foreach (name; optionalPrimitives)
        static assert(hasPrimitive!(Malformed, name) == hasPrimitive!(Proper, name), name);
    alias Ws = AliasSeq!(WStats, WTimed, WClockless, WSmallSide, WLargeSide, WPrimary, WFallback, WList, WRing,
        WBound);
    static foreach (W; Ws)
    {
        static foreach (name; optionalPrimitives)
            static assert(present!(W!Malformed, name) == present!(W!Proper, name), W.stringof ~ " " ~ name);
        static foreach (V; AliasSeq!(WStats, WTimed, WClockless, WBound))
            static if (__traits(compiles, V!(W!Proper).init))
                static foreach (name; optionalPrimitives)
                    static assert(present!(V!(W!Malformed), name) == present!(V!(W!Proper), name),
                        V.stringof ~ "!" ~ W.stringof ~ " " ~ name);
    }

    // Round 5's parent: a template `deallocate` and a `ref ulong` template
    // `alignedAllocate`. A clocked `Retiring` needs `deallocate`, so it is
    // refused; the clockless one and `StatsCollector` have neither.
    static struct Bad
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes.init;
        bool deallocate(T = void)(Extent!Bytes e) => true;
        Extent!Bytes alignedAllocate(T = void)(ref ulong n, ulong a) => Extent!Bytes(0, n);
    }

    static assert(isRangeAllocator!Bad && !hasDeallocate!Bad && !hasAlignedAllocate!Bad);
    static assert(!__traits(compiles, Retiring!(Bad, StillClock).init));
    static foreach (R; AliasSeq!(Retiring!(Bad, void), StatsCollector!Bad))
        static assert(!hasDeallocate!R && !hasAlignedAllocate!R, R.stringof);
}
