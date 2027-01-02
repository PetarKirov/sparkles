/**
`Retiring`: deallocation deferred to a point on a monotonic clock.

The GPU reads an extent until the submission that reads it completes, so its
user cannot free a texture's range, or a descriptor slot, when it drops it: it
retires it $(I at) the timeline value that submission signals.
`deallocate(e, at: point)` queues `e`; it returns to the parent once the
clock's `completed()` reaches `point` — on `collect()`, which every allocation
runs first.

The clock is a hook: any type with `ulong completed()` (a timeline semaphore's
counter, a frame counter in a test). `Retiring!(A, void)` has no clock and
defers nothing: it is `A`.

$(B The queue.) Points must not decrease from one call to the next, so the
queue is a FIFO. A retired extent stays live in the parent, $(I outstanding),
until its collection frees it, and `isLive` here reports it dead. While any is
outstanding no bulk reset succeeds: the allocators below carry marks that
count them ($(REF RetirementMark, sparkles,range_alloc,marks)).

$(B One claim a parent.) Two retiring allocators must not share a parent, for
neither would know what the other has queued. Building one claims every marked
allocator it reaches, and halts when one is claimed already; one that reaches
an allocator by reference that carries no mark does not compile.

$(B The last-use point.) Collection certifies units to the host only: a user on
another queue must still wait, on that queue, for the point the last user
retired them at. `lastUsePoint` tells it, for the extent last handed out or
grown. Zero means that no unit of it was retired here, not that no wait is
needed: a free made directly in the parent leaves no point.

There is no plain `deallocate(e)`, and so no combinator frees through a
retiring allocator: a free with no point could not be deferred. The bulk reset
is `deallocateAllAt(point)`, for the same reason.
*/
module sparkles.range_alloc.retiring;

import core.lifetime : move;
import core.memory : GC;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.mallocator : Mallocator;
import std.meta : AliasSeq;
import std.traits : hasIndirections;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.host;
import sparkles.range_alloc.parents;
import sparkles.range_alloc.point_map : PointMap;
import sparkles.range_alloc.reach : Sought, eachRetirementMark, reachedByReference;

/// Whether `C` is a clock: `ulong completed()`.
enum bool isClock(C) = __traits(compiles, (ref C c) {
    ulong v = c.completed();
});

/// What a `collect` did with the entries that were due.
struct Collected
{
    size_t returned; /// the parent took them back
    size_t dropped;  /// the parent refused them: double frees the retirement could not see
}

/**
Defers `A`'s deallocations to points on `Clock`; `A` itself when `Clock` is
`void`. `A` is a range allocator, or a `Bound` whose currency is a `Placed`.
*/
template Retiring(A, Clock, HostAllocator = Mallocator)
if (isAllocator!A && (is(Clock == void) || isClock!Clock))
{
    static if (is(Clock == void))
        alias Retiring = A;
    else
        alias Retiring = RetireQueue!(A, Clock, HostAllocator);
}

/// ditto
struct RetireQueue(A, Clock, HostAllocator = Mallocator)
if (isAllocator!A && isClock!Clock)
{
    alias C = CurrencyOf!A;
    /// What it hands out and takes back: `A`'s.
    alias Currency = C;

    static assert(hasPrimitiveIn!(A, "freesInAnyOrder"), "Retiring: `" ~ A.stringof ~ "` does not declare "
        ~ "`freesInAnyOrder`, and retired extents come due in any order; reuse it whole, through a `FrameRing`");
    static assert(hasPrimitiveIn!(A, "isLive") && hasPrimitiveIn!(A, "deallocate"), "Retiring: `" ~ A.stringof
        ~ "` must define `bool isLive(" ~ C.stringof ~ ")` and `bool deallocate(" ~ C.stringof ~ ")`");
    static assert(isPlainValue!C, "Retiring: `" ~ C.stringof ~ "` must be a plain value (no destructor, "
        ~ "postblit, copy constructor or opAssign): the queue keeps items as bytes in host memory");
    static foreach (Part; AliasSeq!(A, Clock, HostAllocator))
        static assert(reachedByReference!(Sought.unmarked, Part) is null, "Retiring: `" ~ Part.stringof
            ~ "` reaches the range allocator `" ~ reachedByReference!(Sought.unmarked, Part) ~ "` by reference, "
            ~ "where another retiring allocator may reach it too: it must define `ref RetirementMark "
            ~ "retirementMark()` (and a list's spaces must reach none)");

    private static struct Entry
    {
        C item;
        ulong at;
    }

    // The collector does not scan the queue's host memory, so a queue that
    // holds pointers is registered with it: what they point to lives while it
    // is queued.
    private enum bool scanned = hasIndirections!Entry;

    private enum bool sharesParents = reachedByReference!(Sought.marked, A) !is null
        || reachedByReference!(Sought.marked, Clock) !is null
        || reachedByReference!(Sought.marked, HostAllocator) !is null;

    package enum string[] rangeAllocParents = ["parent_"];

    mixin HostField!HostAllocator;
    mixin Combinator;

    private
    {
        A parent_;
        Clock clock_;
        // `@system`, as every book: made from `host`, returned to it;
        // reached through `ring_()`.
        @system HostArray!Entry ring__;
        size_t first_, count_; // the queue, in the ring
        PointMap points_;      // by offset: what is outstanding, and the last points
        size_t outstanding_;   // queued and abandoned
        size_t dropped_;
        ulong known_;      // the last `completed()` seen
        ulong lastPoint_;  // the last point passed
        ulong resetPoint_; // of the last bulk reset: every unit's, unless a later one is mapped
        ulong lastUse_;    // `lastUsePoint`
    }

    @disable this(this);

    /// Retires into `parent`, which no other retiring allocator does, at
    /// points of `clock`'s timeline.
    this(A parent, Clock clock)
    {
        build();
        requireParent(parent);
        parent_ = move(parent);
        clock_ = move(clock);
        claim();
    }

    static if (stateSize!HostAllocator)
        /// ditto, with a host allocator that has state.
        this(HostAllocator host, A parent, Clock clock)
        {
            busy_.check();
            if (built_)
                assert(0, "Retiring: constructed again");
            books = host; // before any book: a plain value, no code runs
            this(move(parent), move(clock));
        }

    ~this()
    {
        // Abandoned extents stay outstanding at the parents: only the claim
        // ends. The collector may have finalized a parent held by reference
        // first: its marks are then left alone.
        static if (sharesParents)
            const marksLive = !GC.inFinalizer;
        else
            enum marksLive = true;
        if (built_ && marksLive)
            step!(RetirementMark.Step.unclaim);
        unscan();
        disposeBooks(books, ring_);
        points_.dispose(books);
    }

    /// The allocator beneath. `@system`: an extent allocated from it directly
    /// has no last-use point, and one freed there leaves none.
    ref A parent() return @system pure nothrow @nogc => parent_;

    /// The clock.
    ref Clock clock() return @safe pure nothrow @nogc => clock_;

    /// The parent's.
    ulong alignment()
    {
        enter(this);
        scope (exit)
            leave(this);
        return down!((ref p) => p.alignment)(parent_);
    }

    static if (hasPrimitiveIn!(A, "allocate"))
        /// Collects what is due, then asks the parent.
        C allocate(ulong n) => collecting!((ref p) => p.allocate(n))(this);

    /// ditto, for a `Bound` parent's described objects.
    auto allocate(Desc)(auto ref Desc d)
    if (!isRangeAllocator!A && !is(Desc : ulong) && __traits(compiles, (ref AllocatorOf!A a) { a.allocate(d); }))
        => collecting!((ref p) => p.allocate(d))(this);

    static if (hasPrimitiveIn!(A, "alignedAllocate"))
        /// ditto
        C alignedAllocate(ulong n, ulong a) => collecting!((ref p) => p.alignedAllocate(n, a))(this);

    static if (hasPrimitiveIn!(A, "allocateAll"))
        /// ditto
        C allocateAll() => collecting!((ref p) => p.allocateAll())(this);

    static if (hasPrimitiveIn!(A, "expand"))
        /// Collects what is due (a neighbour may be among it), then asks the
        /// parent. An extent that is not live, or retired, does not grow.
        bool expand(ref C e, ulong delta)
        {
            enter(this);
            scope (exit)
                leave(this);
            collectDue();
            if (!e)
                return delta == 0;
            if (!liveHere(e) || !down!((ref p) => p.expand(e, delta))(parent_))
                return false;
            noteHandedOut(e);
            return true;
        }

    /**
    Returns `item` to the parent once `completed()` reaches `at`, which is not
    zero and not below any point passed before; at once when it already has.

    `false`, and the queue as it was, when `item` is not live in the parent or
    was retired already, or when the host allocator refuses the queue's
    memory: a live `item` is then still the caller's. Also `false` when the
    point is reached and the parent refuses `item` all the same: that is a
    double free, counted in `dropped`.
    */
    bool deallocate(C item, ulong at)
    in (at != 0, "no submission signals point 0")
    in (at >= lastPoint_, "retirement points must not decrease")
    {
        enter(this);
        scope (exit)
            leave(this);
        if (!item)
            return true;
        if (!liveHere(item))
            return false;
        const reached = at <= known_ || at <= (known_ = clock_.completed());
        if (!points_.reserve(books) || (!reached && count_ == ring_.length && !grow()))
            return false;
        lastPoint_ = at;
        const e = extentOf(item), end = occupiedEnd(e);
        if (!reached)
        {
            ring_[(first_ + count_) % ring_.length] = Entry(item, at);
            ++count_;
            points_.retire(e.offset, end, at);
            ++outstanding_;
            step!(RetirementMark.Step.retire);
            return true;
        }
        // Freed now: its units keep the point for the next user's wait,
        // recorded first, for a parent that takes them and then throws.
        points_.retire(e.offset, end, at, outstanding: false);
        const taken = down!((ref p) => p.deallocate(item))(parent_);
        if (!taken)
            ++dropped_;
        return taken;
    }

    /**
    Returns everything whose point is reached. An entry the parent refuses is
    a double free its retirement could not see: it is counted, and never
    offered again, so it cannot free an extent handed out since. Allocates
    nothing.
    */
    Collected collect()
    {
        enter(this);
        scope (exit)
            leave(this);
        return collectDue();
    }

    /// Entries waiting for their point.
    size_t pending() const @safe pure nothrow @nogc
    {
        busy_.check();
        return count_;
    }

    /// Extents retired and not returned: the pending and the abandoned.
    size_t outstanding() const @safe pure nothrow @nogc
    {
        busy_.check();
        return outstanding_;
    }

    /// Entries the parent refused, ever.
    size_t dropped() const @safe pure nothrow @nogc
    {
        busy_.check();
        return dropped_;
    }

    /// The point the oldest pending entry waits for (0 when none).
    ulong nextPoint() const @safe pure nothrow @nogc
    {
        busy_.check();
        return count_ ? ring_[first_].at : 0;
    }

    /**
    The point a user on another queue waits for before it touches the extent
    that the last successful allocation or `expand` of this allocator handed
    out or grew: at or after the last-use point of each of its units. 0 when
    none was ever retired or reset here.
    */
    ulong lastUsePoint() const @safe pure nothrow @nogc
    {
        busy_.check();
        return lastUse_;
    }

    static if (isRangeAllocator!A || __traits(hasMember, AllocatorOf!A, "abandon"))
        /**
        Drops every pending entry without returning it: its extent stays
        outstanding for good, and no native object is released (the space's
        `abandon` hook destroys a `Bound`'s host-side state). For a device
        that is gone. The number dropped; a second call finds none.
        */
        size_t abandonAll()
        {
            enter(this);
            scope (exit)
                leave(this);
            const n = count_;
            while (count_)
            {
                auto item = pop().item;
                static if (!isRangeAllocator!A)
                    down!((ref p) => p.abandon(item))(parent_);
            }
            return n;
        }

    static if (hasPrimitiveIn!(A, "deallocateAll"))
        /**
        Returns everything at once. `at` is a point every use of the units it
        frees happens before; it becomes their last-use point. Returns what is
        due first; then `false`, and nothing else changed, while an extent is
        outstanding, here or at any allocator below, or `at` is not reached.
        */
        bool deallocateAllAt(ulong at)
        in (at != 0, "no submission signals point 0")
        in (at >= lastPoint_, "retirement points must not decrease")
        {
            enter(this);
            scope (exit)
                leave(this);
            collectDue();
            if (outstanding_ || refusesReset(this) || (at > known_ && at > (known_ = clock_.completed()))
                || !down!((ref p) => p.deallocateAll())(parent_))
                return false;
            points_.clear();
            lastPoint_ = resetPoint_ = at;
            return true;
        }

    /// Whether `item` is live: handed out, and neither returned nor retired.
    bool isLive(C item)
    {
        enter(this);
        scope (exit)
            leave(this);
        return liveHere(item);
    }

    /// As the parent.
    bool freesInAnyOrder() const @safe pure nothrow @nogc
    {
        busy_.check();
        return true;
    }

    static if (hasPrimitiveIn!(A, "goodAllocSize"))
        /// The parent's.
        ulong goodAllocSize(ulong n)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.goodAllocSize(n))(parent_);
        }

    static if (hasPrimitiveIn!(A, "owns"))
        /// The parent's.
        Ternary owns(C item)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.owns(item))(parent_);
        }

    static if (hasPrimitiveIn!(A, "space"))
        /// The parent's.
        C space()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.space())(parent_);
        }

    static if (hasPrimitiveIn!(A, "empty"))
        /// `no` while anything is outstanding.
        Ternary empty()
        {
            enter(this);
            scope (exit)
                leave(this);
            return outstanding_ ? Ternary.no : down!((ref p) => p.empty())(parent_);
        }

    static if (hasPrimitiveIn!(A, "available"))
        /// The parent's free units: an outstanding extent is not free.
        ulong available()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.available())(parent_);
        }

    static if (hasPrimitiveIn!(A, "retirementMark"))
        /// The parent's.
        ref RetirementMark retirementMark() return => allocatorAt(parent_).retirementMark;

private:
    ref inout(HostArray!Entry) ring_() inout return @trusted pure nothrow @nogc => ring__;

    static auto extentOf(C item)
    {
        static if (isExtent!C)
            return item;
        else
            return item.extent;
    }

    // The end of the units `e` occupies, or an earlier one that the parent
    // knows to be safe: an allocation within its last granule cannot happen,
    // but a later extent may cover the rest of it. Never a later one: that
    // would mark units of a live neighbour.
    ulong occupiedEnd(E)(E e)
    {
        static if (hasPrimitiveIn!(A, "goodAllocSize"))
        {
            const size = down!((ref p) => p.goodAllocSize(e.length))(parent_);
            return size < e.length || size > ulong.max - e.offset ? e.end : e.offset + size;
        }
        else
            return e.end;
    }

    bool liveHere(C item)
    {
        const e = extentOf(item);
        return e && !points_.anyOutstanding(e.offset, e.end)
            && down!((ref p) => p.isLive(item))(parent_);
    }

    void noteHandedOut(C item)
    {
        const e = extentOf(item);
        const last = points_.lastPoint(e.offset, occupiedEnd(e));
        lastUse_ = last > resetPoint_ ? last : resetPoint_;
    }

    // The front entry, out of the queue before its parent or its hook sees
    // it: one that throws cannot have it returned twice.
    Entry pop()
    {
        auto entry = ring_[first_];
        ring_[first_] = Entry.init;
        first_ = (first_ + 1) % ring_.length;
        --count_;
        return entry;
    }

    Collected collectDue()
    {
        Collected done;
        // `known_` may be old: the clock is asked again before the first entry
        // past it stays.
        while (count_ && (ring_[first_].at <= known_ || ring_[first_].at <= (known_ = clock_.completed())))
        {
            auto item = pop().item;
            bool taken;
            {
                // A parent that throws may or may not have taken it: an
                // extent still live there is out of reach, and outstanding.
                scope (failure)
                    if (!down!((ref p) => p.isLive(item))(parent_))
                        settle(item);
                taken = down!((ref p) => p.deallocate(item))(parent_);
            }
            settle(item);
            if (taken)
                ++done.returned;
            else
            {
                ++done.dropped;
                ++dropped_;
            }
        }
        return done;
    }

    void settle(C item)
    {
        points_.settle(extentOf(item).offset);
        --outstanding_;
        step!(RetirementMark.Step.settle);
    }

    // ── the marks of the allocators below ──────────────────────────────────

    // Every mark takes the step once, by whatever ways it is reached;
    // whether any had been claimed, for `check`.
    bool step(RetirementMark.Step s)()
    {
        bool found;
        static foreach (t; [s, RetirementMark.Step.forget])
        {
            eachRetirementMark!((ref mark) { found |= mark.take(t); })(parent_);
            eachRetirementMark!((ref mark) { found |= mark.take(t); })(clock_);
            static if (stateSize!HostAllocator)
                eachRetirementMark!((ref mark) { found |= mark.take(t); })(books);
        }
        return found;
    }

    void claim()
    {
        if (step!(RetirementMark.Step.check))
        {
            built_ = false; // nothing to unclaim, should this halt unwind
            assert(0, "Retiring: another retiring allocator with a clock claims an allocator below");
        }
        step!(RetirementMark.Step.claim);
    }

    // ── the queue's memory ─────────────────────────────────────────────────

    void unscan()
    {
        static if (scanned)
            if (!ring_.empty)
                (() @trusted => GC.removeRange(ring_.slice.ptr))();
    }

    bool grow()
    {
        const n = ring_.length ? ring_.length * 2 : 16;
        auto bigger = hostMakeArray!Entry(books, n);
        if (bigger.length != n)
            return false; // out of memory, or a short host (that block leaked)
        static if (scanned)
            (() @trusted => GC.addRange(bigger.slice.ptr, n * Entry.sizeof))();
        foreach (i; 0 .. count_)
            bigger[i] = ring_[(first_ + i) % ring_.length];
        unscan();
        disposeBooks(books, ring_);
        ring_ = move(bigger);
        first_ = 0;
        return true;
    }
}

// Collects what is due in `r`, then takes what `allocate` gets of its parent.
private auto collecting(alias allocate, R)(ref R r)
{
    enter(r);
    scope (exit)
        leave(r);
    r.collectDue();
    auto item = down!allocate(r.parent_);
    if (item)
        r.noteHandedOut(item);
    return item;
}
