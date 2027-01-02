/**
Routing combinators, the same shape as Phobos's: `Segregator` routes by size,
`FallbackAllocator` tries one parent and then the other, `StatsCollector`
counts. They only route: none keeps books of its own about the space, and each
defines a primitive exactly when its parents make it meaningful.

Every live extent has one owner (RAL17). Nothing in an extent says who handed
it out, so the two parents of a router must report their `space`, the two
spaces must not overlap, and a free goes to the parent whose space contains the
extent. A router over overlapping spaces halts as it is built.

A parent is held by value, or by reference (`StatsCollector!(A*)`): then it
must carry a busy mark ($(REF BusyMark, sparkles,range_alloc,marks)).
*/
module sparkles.range_alloc.combinators;

import core.lifetime : move;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.marks : joinMarks;
import sparkles.range_alloc.parents;

// What the two routers share: two parents, `first_` and `second_`, over
// spaces that do not overlap, and every primitive that asks both.
private mixin template TwoParents(First, Second, string name)
{
    static assert(is(ExtentOf!First == ExtentOf!Second),
        name ~ ": both parents must hand out the same extent type (the same unit), not `"
        ~ ExtentOf!First.stringof ~ "` and `" ~ ExtentOf!Second.stringof ~ "`");
    static foreach (A; imported!"std.meta".AliasSeq!(First, Second))
        static assert(hasSpace!A, name ~ ": `" ~ A.stringof ~ "` must define `" ~ ExtentOf!A.stringof
            ~ " space()`: a free goes to the parent whose space contains the extent");

    alias E = ExtentOf!First;

    package enum string[] rangeAllocParents = ["first_", "second_"];
    private First first_;
    private Second second_;
    mixin Combinator;

    /// Over two parents whose spaces do not overlap.
    this(First first, Second second)
    {
        build();
        requireParent(first);
        requireParent(second);
        if (allocatorAt(first).space.overlaps(allocatorAt(second).space))
            assert(0, name ~ ": the parents' spaces overlap, so an extent would have two owners (RAL17)");
        first_ = move(first);
        second_ = move(second);
    }

    /// The smaller of the two.
    ulong alignment()
    {
        enter(this);
        scope (exit)
            leave(this);
        const a = down!((ref p) => p.alignment)(first_), b = down!((ref p) => p.alignment)(second_);
        return a < b ? a : b;
    }

    /// The smallest extent that holds both spaces; what lies between them is
    /// neither's.
    E space()
    {
        enter(this);
        scope (exit)
            leave(this);
        return hull(spaceOf(first_), spaceOf(second_));
    }

    static if (hasOwns!First && hasOwns!Second)
        /// Whether either does.
        Ternary owns(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.owns(e))(first_) | down!((ref p) => p.owns(e))(second_);
        }

    static if (hasDeallocateAll!First && hasDeallocateAll!Second)
        /// Both; `false`, and nothing changed in either, while a retiring
        /// allocator has extents outstanding below.
        bool deallocateAll()
        {
            enter(this);
            scope (exit)
                leave(this);
            if (refusesReset(this))
                return false;
            const a = down!((ref p) => p.deallocateAll())(first_);
            return down!((ref p) => p.deallocateAll())(second_) && a;
        }

    static if (hasEmpty!First && hasEmpty!Second)
        /// Whether both are.
        Ternary empty()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.empty())(first_) & down!((ref p) => p.empty())(second_);
        }

    static if (hasAvailable!First && hasAvailable!Second)
        /// The sum.
        ulong available()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.available())(first_) + down!((ref p) => p.available())(second_);
        }

    static if (hasFreesInAnyOrder!First && hasFreesInAnyOrder!Second && hasDeallocate!First && hasDeallocate!Second)
        /// As both parents.
        bool freesInAnyOrder() const @safe pure nothrow @nogc
        {
            busy_.check();
            return true;
        }

    static if (hasRetirementMark!First && hasRetirementMark!Second)
    {
        private RetirementMark joint_;

        /// Claims at both parents, and counts what is outstanding at each.
        ref RetirementMark retirementMark() return
        {
            auto a = &allocatorAt(first_).retirementMark(), b = &allocatorAt(second_).retirementMark();
            // `@trusted`: joined again at each call, so the marks are where
            // the parents are now; the joint ignores them once it has moved.
            return (() @trusted => &joinMarks(joint_, *a, *b))().target;
        }
    }
    else static if (hasRetirementMark!First)
        /// The marked parent's.
        ref RetirementMark retirementMark() return => allocatorAt(first_).retirementMark;
    else static if (hasRetirementMark!Second)
        /// ditto
        ref RetirementMark retirementMark() return => allocatorAt(second_).retirementMark;

    private E spaceOf(A)(ref A parent) => down!((ref p) => p.space())(parent);
}

private ref T target(T)(return T* p) => *p;

/**
Requests of at most `threshold` units go to `Small`, larger ones to `Large`; an
extent goes back by the same rule, and only to a parent whose space contains it.
*/
struct Segregator(ulong threshold, Small, Large)
if (isRangeAllocator!Small && isRangeAllocator!Large)
{
    mixin TwoParents!(Small, Large, "Segregator");

    /// From the parent the size routes to.
    E allocate(ulong n)
    {
        enter(this);
        scope (exit)
            leave(this);
        return n <= threshold ? down!((ref p) => p.allocate(n))(first_) : down!((ref p) => p.allocate(n))(second_);
    }

    static if (hasAlignedAllocate!Small && hasAlignedAllocate!Large)
        /// ditto
        E alignedAllocate(ulong n, ulong a)
        {
            enter(this);
            scope (exit)
                leave(this);
            return n <= threshold ? down!((ref p) => p.alignedAllocate(n, a))(first_)
                : down!((ref p) => p.alignedAllocate(n, a))(second_);
        }

    static if (hasGoodAllocSize!Small && hasGoodAllocSize!Large)
        /// ditto
        ulong goodAllocSize(ulong n)
        {
            enter(this);
            scope (exit)
                leave(this);
            return n <= threshold ? down!((ref p) => p.goodAllocSize(n))(first_)
                : down!((ref p) => p.goodAllocSize(n))(second_);
        }

    static if (hasDeallocate!Small && hasDeallocate!Large)
        /// To the parent its length routes to, when that one's space contains
        /// it; `false`, and nothing changed, otherwise.
        bool deallocate(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return true;
            if (e.length <= threshold)
                return spaceOf(first_).contains(e) && down!((ref p) => p.deallocate(e))(first_);
            return spaceOf(second_).contains(e) && down!((ref p) => p.deallocate(e))(second_);
        }

    static if (hasIsLive!Small && hasIsLive!Large)
        /// Whether the parent it would return to has it live.
        bool isLive(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (e.length <= threshold)
                return spaceOf(first_).contains(e) && down!((ref p) => p.isLive(e))(first_);
            return spaceOf(second_).contains(e) && down!((ref p) => p.isLive(e))(second_);
        }

    static if (hasExpand!Small && hasExpand!Large)
        /// In place, and only while the new length routes to the same parent.
        bool expand(ref E e, ulong delta)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return delta == 0;
            if (e.length <= threshold)
                return delta <= threshold - e.length // no sum to wrap
                    && spaceOf(first_).contains(e) && down!((ref p) => p.expand(e, delta))(first_);
            return spaceOf(second_).contains(e) && down!((ref p) => p.expand(e, delta))(second_);
        }
}

///
@("combinators.segregator.rootsAndTextures")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bitmap : BitmapBlocks;
    import sparkles.range_alloc.tlsf_heap : TlsfHeap;

    // Small requests in 256-byte blocks of the first MiB, the rest in a heap
    // over the next 63 MiB of the same space.
    auto a = Segregator!(4096, BitmapBlocks!256, TlsfHeap!Bytes)(BitmapBlocks!256(0, 1 << 20),
        TlsfHeap!Bytes(1 << 20, 63 << 20, 1024, 256));
    const s = a.allocate(100), l = a.allocate(100_000);
    assert(s.offset < 1 << 20 && l.offset >= 1 << 20);
    assert(a.owns(s) == Ternary.yes && a.owns(l) == Ternary.yes);
    assert(a.space == Extent!Bytes(0, 64 << 20));
    assert(a.deallocate(s) && a.deallocate(l) && a.empty == Ternary.yes);
    static assert(!hasAllocateAll!(typeof(a)));
}

@("combinators.segregator.unitMismatchRejected")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    static assert(!__traits(compiles, Segregator!(8, BumpRange!Bytes, BumpRange!Slots)));
    static assert(__traits(compiles, Segregator!(8, BumpRange!Slots, BumpRange!Slots)));
}

/// `Primary` first, `Fallback` when it fails; an extent goes back to the one
/// whose space contains it.
struct FallbackAllocator(Primary, Fallback)
if (isRangeAllocator!Primary && isRangeAllocator!Fallback)
{
    mixin TwoParents!(Primary, Fallback, "FallbackAllocator");

    /// From the primary, or from the fallback.
    E allocate(ulong n)
    {
        enter(this);
        scope (exit)
            leave(this);
        if (auto e = down!((ref p) => p.allocate(n))(first_))
            return e;
        return down!((ref p) => p.allocate(n))(second_);
    }

    static if (hasAlignedAllocate!Primary || hasAlignedAllocate!Fallback)
        /// Each parent that aligns is tried, the primary first.
        E alignedAllocate(ulong n, ulong a)
        {
            enter(this);
            scope (exit)
                leave(this);
            static if (hasAlignedAllocate!Primary)
                if (auto e = down!((ref p) => p.alignedAllocate(n, a))(first_))
                    return e;
            static if (hasAlignedAllocate!Fallback)
                return down!((ref p) => p.alignedAllocate(n, a))(second_);
            else
                return E.init;
        }

    static if (hasDeallocate!Primary && hasDeallocate!Fallback)
        /// To the parent whose space contains it; `false`, and nothing
        /// changed, when neither's does.
        bool deallocate(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return true;
            if (spaceOf(first_).contains(e))
                return down!((ref p) => p.deallocate(e))(first_);
            return spaceOf(second_).contains(e) && down!((ref p) => p.deallocate(e))(second_);
        }

    static if (hasIsLive!Primary && hasIsLive!Fallback)
        /// Whether the parent whose space contains it has it live.
        bool isLive(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (spaceOf(first_).contains(e))
                return down!((ref p) => p.isLive(e))(first_);
            return spaceOf(second_).contains(e) && down!((ref p) => p.isLive(e))(second_);
        }

    static if (hasExpand!Primary || hasExpand!Fallback)
        /// In place, in the parent whose space contains it.
        bool expand(ref E e, ulong delta)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return delta == 0;
            if (spaceOf(first_).contains(e))
            {
                static if (hasExpand!Primary)
                    return down!((ref p) => p.expand(e, delta))(first_);
                else
                    return false;
            }
            static if (hasExpand!Fallback)
                return spaceOf(second_).contains(e) && down!((ref p) => p.expand(e, delta))(second_);
            else
                return false;
        }
}

///
@("combinators.fallback.bumpThenHeap")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;
    import sparkles.range_alloc.tlsf_heap : TlsfHeap;

    auto a = FallbackAllocator!(BumpRange!Bytes, TlsfHeap!Bytes)(BumpRange!Bytes(0, 1024),
        TlsfHeap!Bytes(1024, 1 << 20, 256));
    const x = a.allocate(1000), y = a.allocate(1000);
    assert(x.offset == 0 && y.offset == 1024); // the bump range is full
    assert(a.deallocate(y) && a.deallocate(x));
    assert(!a.deallocate(Extent!Bytes(1 << 30, 8))); // in neither space
    assert(a.empty == Ternary.yes);
}

@("combinators.routers.needSpace")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    static struct NoSpace
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes.init;
        Ternary owns(Extent!Bytes e) => Ternary.no;
    }

    static assert(!__traits(compiles, FallbackAllocator!(BumpRange!Bytes, NoSpace)));
    static assert(!__traits(compiles, Segregator!(8, NoSpace, BumpRange!Bytes)));
}

/// What a `StatsCollector` counts.
struct Stats
{
    ulong allocations;    /// requests (`allocate`, `alignedAllocate`, `allocateAll`)
    ulong failures;       /// requests answered with the empty extent
    ulong deallocations;  /// extents returned
    ulong expansions;     /// successful `expand`s
    ulong liveUnits;      /// units in live extents, as requested: their lengths, without what rounding adds
    ulong peakUnits;      /// the most `liveUnits` has been
}

/// Counts what passes through to `A`, which it forwards untouched.
struct StatsCollector(A)
if (isRangeAllocator!A)
{
    alias E = ExtentOf!A;

    package enum string[] rangeAllocParents = ["parent_"];
    private A parent_;
    private Stats stats_;
    mixin Combinator;

    /// Counts what passes through to `parent`.
    this(A parent)
    {
        build();
        requireParent(parent);
        parent_ = move(parent);
    }

    /// The counts so far.
    Stats stats() const @safe pure nothrow @nogc
    {
        busy_.check();
        return stats_;
    }

    /// The parent's.
    ulong alignment()
    {
        enter(this);
        scope (exit)
            leave(this);
        return down!((ref p) => p.alignment)(parent_);
    }

    /// The parent's answer.
    E allocate(ulong n)
    {
        enter(this);
        scope (exit)
            leave(this);
        return count(down!((ref p) => p.allocate(n))(parent_));
    }

    static if (hasAlignedAllocate!A)
        /// ditto
        E alignedAllocate(ulong n, ulong a)
        {
            enter(this);
            scope (exit)
                leave(this);
            return count(down!((ref p) => p.alignedAllocate(n, a))(parent_));
        }

    static if (hasAllocateAll!A)
        /// ditto
        E allocateAll()
        {
            enter(this);
            scope (exit)
                leave(this);
            return count(down!((ref p) => p.allocateAll())(parent_));
        }

    static if (hasGoodAllocSize!A)
        /// ditto
        ulong goodAllocSize(ulong n)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.goodAllocSize(n))(parent_);
        }

    static if (hasDeallocate!A)
        /// ditto
        bool deallocate(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!down!((ref p) => p.deallocate(e))(parent_))
                return false;
            if (e)
            {
                ++stats_.deallocations;
                // An extent of a shared parent may have been counted elsewhere.
                stats_.liveUnits -= e.length < stats_.liveUnits ? e.length : stats_.liveUnits;
            }
            return true;
        }

    static if (hasDeallocateAll!A)
        /// ditto; `false`, and no count changed, while a retiring allocator
        /// has extents outstanding below.
        bool deallocateAll()
        {
            enter(this);
            scope (exit)
                leave(this);
            if (refusesReset(this) || !down!((ref p) => p.deallocateAll())(parent_))
                return false;
            stats_.liveUnits = 0;
            return true;
        }

    static if (hasOwns!A)
        /// ditto
        Ternary owns(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.owns(e))(parent_);
        }

    static if (hasIsLive!A)
        /// ditto
        bool isLive(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.isLive(e))(parent_);
        }

    static if (hasExpand!A)
        /// ditto
        bool expand(ref E e, ulong delta)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!down!((ref p) => p.expand(e, delta))(parent_))
                return false;
            ++stats_.expansions;
            grew(delta);
            return true;
        }

    static if (hasEmpty!A)
        /// ditto
        Ternary empty()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.empty())(parent_);
        }

    static if (hasAvailable!A)
        /// ditto
        ulong available()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.available())(parent_);
        }

    static if (hasSpace!A)
        /// ditto
        E space()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.space())(parent_);
        }

    static if (hasFreesInAnyOrder!A)
        /// ditto
        bool freesInAnyOrder() const @safe pure nothrow @nogc
        {
            busy_.check();
            return true;
        }

    static if (hasRetirementMark!A)
        /// ditto
        ref RetirementMark retirementMark() return => allocatorAt(parent_).retirementMark;

private:
    E count(E e)
    {
        ++stats_.allocations;
        if (e)
            // The length, which the extent brings back whoever is asked: what
            // it occupies a parent of several spaces cannot say.
            grew(e.length);
        else
            ++stats_.failures;
        return e;
    }

    void grew(ulong n) @safe pure nothrow @nogc
    {
        stats_.liveUnits += n;
        if (stats_.liveUnits > stats_.peakUnits)
            stats_.peakUnits = stats_.liveUnits;
    }
}

///
@("combinators.statsCollector.counts")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bitmap : BitmapBlocks;

    auto slots = StatsCollector!(BitmapBlocks!(1, Slots))(BitmapBlocks!(1, Slots)(0, 2));
    const a = slots.allocate(1), b = slots.allocate(1), c = slots.allocate(1);
    assert(b && !c && slots.stats.failures == 1 && slots.stats.peakUnits == 2);
    slots.deallocate(a);
    assert(slots.stats.liveUnits == 1 && slots.available == 1);
    static assert(hasOwns!(typeof(slots)) && hasAvailable!(typeof(slots)));
}

@("combinators.segregator.expandNearUlongMax")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.offset_heap : OffsetHeap;

    // A huge delta must not wrap `e.length + delta` past the threshold test
    // and reach the small parent.
    static struct Recorder
    {
        enum ulong alignment = 1;
        ulong asked;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        Extent!Bytes space() const => Extent!Bytes(0, 64);
        bool expand(ref Extent!Bytes e, ulong delta)
        {
            asked = delta;
            return false;
        }
    }

    auto s = Segregator!(64, Recorder, OffsetHeap!Bytes)(Recorder(), OffsetHeap!Bytes(4096, 4096, 16));
    auto e = Extent!Bytes(0, 16);
    assert(!s.expand(e, ulong.max - 15));
    assert(!s.expand(e, 49) && s.first_.asked == 0); // past the threshold: never forwarded
    assert(!s.expand(e, 48) && s.first_.asked == 48); // up to it: the small parent decides
}
