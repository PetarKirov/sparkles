/**
Routing combinators, the same shape as Phobos's: `Segregator` routes by size,
`FallbackAllocator` by `owns`, `StatsCollector` counts. They only route: none
keeps books of its own about the space, and each defines a primitive exactly
when its parents make it meaningful.

Both parents of a router must hand out the same extent type (the same unit):
a byte extent never reaches a slot allocator.
*/
module range_alloc.combinators;

import range_alloc.extent;
import range_alloc.forward;

/**
Requests of at most `threshold` units go to `Small`, larger ones to `Large`;
an extent goes back by its length, so it returns to the parent that made it.
*/
struct Segregator(ulong threshold, Small, Large)
if (isRangeAllocator!Small && isRangeAllocator!Large)
{
    static assert(is(ExtentOf!Small == ExtentOf!Large),
        "Segregator: both parents must hand out the same extent type (the same unit), not `"
        ~ ExtentOf!Small.stringof ~ "` and `" ~ ExtentOf!Large.stringof ~ "`");

    alias E = ExtentOf!Small;

    Small small; ///
    Large large; ///

    /// The smaller of the two.
    ulong alignment() => small.alignment < large.alignment ? small.alignment : large.alignment;

    ///
    E allocate(ulong n) => n <= threshold ? small.allocate(n) : large.allocate(n);

    static if (hasAlignedAllocate!Small && hasAlignedAllocate!Large)
        /// Both parents align.
        E alignedAllocate(ulong n, ulong a)
            => n <= threshold ? small.alignedAllocate(n, a) : large.alignedAllocate(n, a);

    static if (hasGoodAllocSize!Small && hasGoodAllocSize!Large)
        /// ditto
        ulong goodAllocSize(ulong n) => n <= threshold ? small.goodAllocSize(n) : large.goodAllocSize(n);

    static if (hasDeallocate!Small && hasDeallocate!Large)
        /// Back by length.
        bool deallocate(E e) => e.length <= threshold ? small.deallocate(e) : large.deallocate(e);

    static if (hasOwns!Small && hasOwns!Large)
        /// By length, as Phobos's: the parent the length routes to is asked.
        Ternary owns(E e) => e.length <= threshold ? small.owns(e) : large.owns(e);

    static if (hasExpand!Small && hasExpand!Large)
        /// In place, and only while the new length routes to the same parent.
        bool expand(ref E e, ulong delta)
        {
            if (e.length <= threshold)
                return delta <= threshold - e.length && small.expand(e, delta); // no sum to wrap
            return large.expand(e, delta);
        }

    static if (hasDeallocateAll!Small && hasDeallocateAll!Large)
        /// ditto
        bool deallocateAll()
        {
            const a = small.deallocateAll();
            return large.deallocateAll() && a;
        }

    static if (hasEmpty!Small && hasEmpty!Large)
        /// ditto
        Ternary empty() => small.empty & large.empty;

    static if (hasAvailable!Small && hasAvailable!Large)
        /// The sum.
        ulong available() => small.available + large.available;
}

///
@("combinators.segregator.rootsAndTextures")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bitmap : BitmapBlocks;
    import range_alloc.offset_heap : OffsetHeap;

    // Small requests in 256-byte blocks of the first MiB, the rest in a
    // TLSF heap over the next 63 MiB of the same space.
    Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes) a;
    a.small = BitmapBlocks!256(0, 1 << 20);
    a.large = OffsetHeap!Bytes(1 << 20, 63 << 20, 1024, 256);
    const s = a.allocate(100), l = a.allocate(100_000);
    assert(s.offset < 1 << 20 && l.offset >= 1 << 20);
    assert(a.owns(s) == Ternary.yes && a.owns(l) == Ternary.yes);
    assert(a.deallocate(s) && a.deallocate(l) && a.empty == Ternary.yes);
    static assert(!hasAllocateAll!(typeof(a)));
}

@("combinators.segregator.unitMismatchRejected")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static assert(!__traits(compiles, Segregator!(8, BumpRange!Bytes, BumpRange!Slots).init));
    static assert(__traits(compiles, Segregator!(8, BumpRange!Slots, BumpRange!Slots).init));
}

/**
`Primary` first, `Fallback` when it fails; an extent goes back to `Primary` if
it owns it, else to `Fallback`. `Primary` must define `owns`.
*/
struct FallbackAllocator(Primary, Fallback)
if (isRangeAllocator!Primary && isRangeAllocator!Fallback)
{
    static assert(hasOwns!Primary,
        "FallbackAllocator: `" ~ Primary.stringof ~ "` must define `Ternary owns(Extent)`: "
        ~ "deallocation routes by it");
    static assert(is(ExtentOf!Primary == ExtentOf!Fallback),
        "FallbackAllocator: both parents must hand out the same extent type (the same unit)");

    alias E = ExtentOf!Primary;

    Primary primary; ///
    Fallback fallback; ///

    /// The smaller of the two.
    ulong alignment()
        => primary.alignment < fallback.alignment ? primary.alignment : fallback.alignment;

    ///
    E allocate(ulong n)
    {
        auto e = primary.allocate(n);
        return e ? e : fallback.allocate(n);
    }

    static if (hasAlignedAllocate!Primary || hasAlignedAllocate!Fallback)
        /// Each parent that aligns is tried, primary first.
        E alignedAllocate(ulong n, ulong a)
        {
            static if (hasAlignedAllocate!Primary)
                if (auto e = primary.alignedAllocate(n, a))
                    return e;
            static if (hasAlignedAllocate!Fallback)
                return fallback.alignedAllocate(n, a);
            else
                return E.init;
        }

    static if (hasDeallocate!Primary && hasDeallocate!Fallback)
        /// By `primary.owns`.
        bool deallocate(E e)
            => primary.owns(e) == Ternary.yes ? primary.deallocate(e) : fallback.deallocate(e);

    static if (hasOwns!Fallback)
        /// Either.
        Ternary owns(E e) => primary.owns(e) | fallback.owns(e);

    static if (hasExpand!Primary || hasExpand!Fallback)
        /// In place, in the parent that owns `e`.
        bool expand(ref E e, ulong delta)
        {
            if (primary.owns(e) == Ternary.yes)
            {
                static if (hasExpand!Primary)
                    return primary.expand(e, delta);
                else
                    return delta == 0;
            }
            static if (hasExpand!Fallback)
                return fallback.expand(e, delta);
            else
                return delta == 0;
        }

    static if (hasDeallocateAll!Primary && hasDeallocateAll!Fallback)
        /// ditto
        bool deallocateAll()
        {
            const a = primary.deallocateAll();
            return fallback.deallocateAll() && a;
        }

    static if (hasEmpty!Primary && hasEmpty!Fallback)
        /// ditto
        Ternary empty() => primary.empty & fallback.empty;

    static if (hasAvailable!Primary && hasAvailable!Fallback)
        /// The sum.
        ulong available() => primary.available + fallback.available;
}

///
@("combinators.fallback.bumpThenHeap")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;
    import range_alloc.offset_heap : OffsetHeap;

    FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes) a;
    a.primary = BumpRange!Bytes(0, 1024);
    a.fallback = OffsetHeap!Bytes(1024, 1 << 20, 256);
    const x = a.allocate(1000), y = a.allocate(1000);
    assert(x.offset == 0 && y.offset == 1024); // the bump range is full
    assert(a.deallocate(y) && a.deallocate(x));
    assert(a.empty == Ternary.yes);
}

@("combinators.fallback.needsOwns")
@safe pure nothrow @nogc
unittest
{
    static struct NoOwns
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes.init;
    }

    static assert(!__traits(compiles, FallbackAllocator!(NoOwns, NoOwns).init));
}

/// What a `StatsCollector` counts.
struct Stats
{
    ulong allocations;    /// requests (`allocate`, `alignedAllocate`, `allocateAll`)
    ulong failures;       /// requests answered with the empty extent
    ulong deallocations;  /// extents returned
    ulong expansions;     /// successful `expand`s
    ulong liveUnits;      /// units in live extents (by `goodAllocSize` when defined)
    ulong peakUnits;      /// the most `liveUnits` has been
}

/// Counts what passes through to `A`, which it forwards untouched.
struct StatsCollector(A)
if (isRangeAllocator!A)
{
    alias E = ExtentOf!A;

    A parent; ///
    Stats stats; ///

    ///
    auto alignment() => parent.alignment;

    ///
    E allocate(ulong n) => count(parent.allocate(n));

    static if (hasAlignedAllocate!A)
        ///
        E alignedAllocate(ulong n, ulong a) => count(parent.alignedAllocate(n, a));

    static if (hasAllocateAll!A)
        ///
        E allocateAll() => count(parent.allocateAll());

    static if (hasDeallocate!A)
        ///
        bool deallocate(E e)
        {
            const ok = parent.deallocate(e);
            if (ok && e)
            {
                ++stats.deallocations;
                stats.liveUnits -= occupied(e.length);
            }
            return ok;
        }

    static if (hasDeallocateAll!A)
        ///
        bool deallocateAll()
        {
            stats.liveUnits = 0;
            return parent.deallocateAll();
        }

    static if (hasExpand!A)
        ///
        bool expand(ref E e, ulong delta)
        {
            const before = occupied(e.length);
            const ok = parent.expand(e, delta);
            if (ok && delta)
            {
                ++stats.expansions;
                stats.liveUnits += occupied(e.length) - before;
                peak();
            }
            return ok;
        }

    mixin ForwardPrimitives!("parent", ["alignedAllocate", "allocateAll", "deallocate",
        "deallocateAll", "expand"]);

private:
    ulong occupied(ulong n)
    {
        static if (hasGoodAllocSize!A)
            return n ? parent.goodAllocSize(n) : 0;
        else
            return n;
    }

    E count(E e)
    {
        ++stats.allocations;
        if (!e)
            ++stats.failures;
        else
        {
            stats.liveUnits += occupied(e.length);
            peak();
        }
        return e;
    }

    void peak()
    {
        if (stats.liveUnits > stats.peakUnits)
            stats.peakUnits = stats.liveUnits;
    }
}

///
@("combinators.statsCollector.counts")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bitmap : BitmapBlocks;

    StatsCollector!(BitmapBlocks!(1, Slots)) slots;
    slots.parent = BitmapBlocks!(1, Slots)(0, 2);
    const a = slots.allocate(1), b = slots.allocate(1), c = slots.allocate(1);
    assert(!c && slots.stats.failures == 1 && slots.stats.peakUnits == 2);
    slots.deallocate(a);
    assert(slots.stats.liveUnits == 1 && slots.available == 1);
    static assert(hasOwns!(typeof(slots)) && hasAvailable!(typeof(slots)));
}

@("combinators.segregator.expandNearUlongMax")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bitmap : BitmapBlocks;
    import range_alloc.offset_heap : OffsetHeap;

    // `e.length + delta` wrapped past zero for a huge delta and passed the
    // threshold test, reaching the small parent with it.
    static struct Recorder
    {
        enum ulong alignment = 1;
        ulong asked;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        bool expand(ref Extent!Bytes e, ulong delta)
        {
            asked = delta;
            return false;
        }
    }

    Segregator!(64, Recorder, OffsetHeap!Bytes) s;
    s.large = OffsetHeap!Bytes(4096, 4096, 16);
    auto e = Extent!Bytes(0, 16);
    assert(!s.expand(e, ulong.max - 15));
    assert(!s.expand(e, 49) && s.small.asked == 0); // past the threshold: never forwarded
    assert(!s.expand(e, 48) && s.small.asked == 48); // up to it: the small parent decides
}
