/**
`Retiring`: deallocation deferred to a point on a monotonic clock.

The GPU reads an extent until the submission that reads it completes, so the
painter cannot free a texture's range, or a descriptor slot, when it drops
it: it frees it $(I at) the timeline value that submission signals.
`deallocate(e, at: point)` queues `e`; it is returned to the parent once
the clock's `completed()` reaches `point` — on `collect()`, which every
allocation runs first when something is due.

The clock is a hook: any type with `ulong completed()` (a timeline
semaphore's counter, a frame counter in a test). `Retiring!(A, void)` has no
clock and defers nothing: it is `A` (the DbI `void` baseline).

Points must not decrease from one deferred `deallocate` to the next (one
timeline per `Retiring`); the queue is then a FIFO.

A parent may refuse a free: `BumpRange` returns only its newest extent. An
entry the parent refuses stays queued, in order, and `collect` passes over
the due entries again while a pass frees something (a LIFO parent takes the
older extent once the newer one is back). What it still refuses is counted
by `refused`, and retried by every later `collect`. No entry is dropped,
including one refused when it is retired at a point already reached.

Collecting `d` due entries costs O(d) parent calls when the parent takes
them in any order (heaps, bitmaps). A refusal costs another pass over what
is left: the worst case, `d` extents of a LIFO parent retired oldest first,
takes `d` passes and O(d^2) calls, and refusals that persist are offered
again by every `collect` (each allocation runs one while they are due).
*/
module range_alloc.retiring;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.mallocator : Mallocator;

import core.memory : GC;
import std.traits : hasIndirections;

import range_alloc.extent;
import range_alloc.forward;
import range_alloc.host;

/// Whether `C` is a clock: `ulong completed()`.
enum bool isClock(C) = __traits(compiles, (ref C c) {
    ulong v = c.completed();
});

/**
Defers `A`'s deallocations to points on `Clock`. `A` is any allocator with
`deallocate` — a range allocator, or a `Bound` whose currency is a `Placed`.
*/
struct Retiring(A, Clock, HostAllocator = Mallocator)
if (is(Clock == void) || isClock!Clock)
{
    alias C = CurrencyOf!A;
    /// What it hands out and takes back: `A`'s.
    alias Currency = C;

    A parent; ///

    static if (is(Clock == void))
    {
        /// The baseline: everything is `A`'s.
        auto alignment() => parent.alignment;
        static if (hasPrimitiveIn!(A, "allocate"))
            /// ditto (a non-template forwarder: capability traits read its signature)
            C allocate(ulong n) => parent.allocate(n);
        /// ditto, for a `Bound` parent's described objects
        auto allocate(Desc)(auto ref Desc d)
        if (!isRangeAllocator!A && !is(Desc : ulong) && __traits(compiles, (ref A a) { a.allocate(d); }))
            => parent.allocate(d);
        static if (isRangeAllocator!A)
            mixin ForwardPrimitives!"parent";
        else
        {
            // A parent whose currency is not an extent (`Bound`'s `Placed`):
            // `ForwardPrimitives` speaks extents, so each primitive the
            // parent has is forwarded here in its own currency.
            static if (hasPrimitiveIn!(A, "alignedAllocate"))
                /// ditto
                C alignedAllocate(ulong n, ulong a) => parent.alignedAllocate(n, a);
            static if (hasPrimitiveIn!(A, "deallocate"))
                /// ditto
                bool deallocate(C item) => parent.deallocate(item);
            static if (hasPrimitiveIn!(A, "deallocateAll"))
                /// ditto
                bool deallocateAll() => parent.deallocateAll();
            static if (hasPrimitiveIn!(A, "owns"))
                /// ditto
                Ternary owns(C item) => parent.owns(item);
            static if (hasPrimitiveIn!(A, "empty"))
                /// ditto
                Ternary empty() => parent.empty();
            static if (hasPrimitiveIn!(A, "available"))
                /// ditto
                ulong available() => parent.available();
        }
    }
    else
    {
        static assert(hasPrimitiveIn!(A, "deallocate"),
            "Retiring: `" ~ A.stringof ~ "` must define `bool deallocate(" ~ C.stringof ~ ")`");

        Clock clock; ///

        mixin HostField!HostAllocator;

        private
        {
            static struct Entry
            {
                C item;
                ulong at;
            }

            static assert(isPlainValue!C,
                "Retiring: `" ~ C.stringof ~ "` must be a plain value (no destructor, postblit, copy "
                ~ "constructor or opAssign): the queue keeps items as bytes in host memory. A handle "
                ~ "is a value, like a texture id or a pointer; `release` is the explicit hook");

            // A queue that holds pointers keeps them in host memory the GC
            // does not scan: registered with it, so what they point to lives
            // while it is queued.
            enum bool scanned = hasIndirections!Entry;

            // `@system`: see `HostArray`'s and the heaps' books: made from
            // `host`, returned to it; reached through `ring_()`.
            @system HostArray!Entry ring__;
            size_t first_, count_;
            size_t refused_;   // due entries the parent refused at the last `collect`
            ulong known_;      // the last `completed()` seen
            ulong lastPoint_;  // the last point queued
        }

        @disable this(this);

        ~this()
        {
            unscan();
            disposeBooks(books, ring_);
        }

        ///
        auto alignment() => parent.alignment;

        static if (hasPrimitiveIn!(A, "allocate"))
            /// Collects what is due, then asks the parent.
            C allocate(ulong n)
            {
                collectDue();
                return parent.allocate(n);
            }

        /// ditto, for a `Bound` parent's described objects
        auto allocate(Desc)(auto ref Desc d)
        if (!isRangeAllocator!A && !is(Desc : ulong) && __traits(compiles, (ref A a) { a.allocate(d); }))
        {
            collectDue();
            return parent.allocate(d);
        }

        static if (hasPrimitiveIn!(A, "alignedAllocate"))
            /// ditto
            C alignedAllocate(ulong n, ulong a)
            {
                collectDue();
                return parent.alignedAllocate(n, a);
            }

        /**
        Returns `item` to the parent once `completed()` reaches `at`; at once
        when it already has. `true` when the parent took it or it is queued:
        a point not yet reached, or a parent that refused it now (it is then
        offered again by every `collect`, as a refused due entry is). `false`
        only when the queue cannot grow (out of host memory): `item` is then
        still the caller's.
        */
        bool deallocate(C item, ulong at)
        in (at >= lastPoint_, "retirement points must not decrease")
        {
            if (!item)
                return true;
            // `at >= lastPoint_`: queued at the back, the queue stays ordered.
            if ((at <= known_ || at <= (known_ = clock.completed())) && parent.deallocate(item))
                return true;
            if (count_ == ring_.length && !grow())
                return false;
            ring_[(first_ + count_) % ring_.length] = Entry(item, at);
            ++count_;
            lastPoint_ = at;
            return true;
        }

        /// Returns `item` now: the caller vouches nothing reads it.
        bool deallocate(C item) => parent.deallocate(item);

        /**
        Returns everything whose point is reached; the number the parent took.
        An entry the parent refuses stays at the front of the queue, in order
        (`refused` counts them), and is offered again by the next `collect`.
        */
        size_t collect()
        {
            if (count_ == 0)
                return 0;
            known_ = clock.completed();
            size_t due;
            while (due < count_ && slot(due).at <= known_)
                ++due;
            // Passes over the due entries, oldest first, while one frees
            // something: what the parent refuses is compacted to the front.
            // Each entry leaves its slot before the parent sees it, so a parent
            // that throws (a binding's `release`, say) cannot have it returned
            // twice; the queue is then compacted around the gap (below).
            size_t released, kept = due, refused, k;
            scope (failure)
                closeGapAfterThrow(refused, k, kept, due);
            while (kept)
            {
                refused = 0;
                for (k = 0; k < kept; ++k)
                {
                    auto entry = slot(k);
                    slot(k) = Entry.init;
                    if (parent.deallocate(entry.item))
                        ++released;
                    else
                        slot(refused++) = entry;
                }
                if (refused == kept)
                    break; // no progress: the parent refuses every one left
                kept = refused;
            }
            // `[0, kept)` refused, `[kept, due)` returned: move the refused
            // ones up against the entries not yet due, and drop the rest.
            foreach_reverse (i; 0 .. kept)
                slot(due - kept + i) = slot(i);
            foreach (i; 0 .. due - kept)
                slot(i) = Entry.init;
            first_ = (first_ + due - kept) % ring_.length;
            count_ -= due - kept;
            refused_ = kept;
            return released;
        }

        /// Items waiting for their point, or refused by the parent at it.
        size_t pending() const => count_;

        /// Items whose point was reached but whose return the parent refused
        /// at the last `collect`; still queued.
        size_t refused() const => refused_;

        /// The point the oldest pending item waits for (`0` when none).
        ulong nextPoint() const => count_ ? ring_[first_].at : 0;

        static if (hasPrimitiveIn!(A, "deallocateAll"))
            /**
            Drops the queue and returns everything: the caller vouches the
            clock has passed every point (the device is idle).
            */
            bool deallocateAll()
            {
                foreach (i; 0 .. count_)
                    slot(i) = Entry.init;
                first_ = count_ = refused_ = 0;
                return parent.deallocateAll();
            }

        static if (hasPrimitiveIn!(A, "empty"))
            /// `no` while anything is pending.
            Ternary empty() => count_ ? Ternary.no : parent.empty;

        static if (isRangeAllocator!A)
        {
            mixin ForwardPrimitives!("parent", ["alignedAllocate", "deallocate", "deallocateAll", "empty",
                "allocateAll", "expand"]);

            static if (hasAllocateAll!A)
                /// Collects what is due, then asks the parent (as `allocate`).
                C allocateAll()
                {
                    collectDue();
                    return parent.allocateAll();
                }

            static if (hasExpand!A)
                /// Collects what is due (a neighbour may be among it), then asks the parent.
                bool expand(ref C e, ulong delta)
                {
                    collectDue();
                    return parent.expand(e, delta);
                }
        }
        else
        {
            static if (hasPrimitiveIn!(A, "owns"))
                /// ditto
                Ternary owns(C item) => parent.owns(item);
            static if (hasPrimitiveIn!(A, "available"))
                /// The parent's free units: pending ones are not free yet.
            ulong available() => parent.available();
        }

    private:
        pragma(inline, true)
        ref inout(HostArray!Entry) ring_() inout return @trusted => ring__;

        // Entry `i` of the queue, by reference, for `collect`. `@trusted`:
        // the ring is replaced only by `grow` and freed only by the
        // destructor, never while a slot is held; private, so no reference
        // reaches a caller.
        ref Entry slot(size_t i) return @trusted => ring_.at((first_ + i) % ring_.length);

        // After the parent threw at entry `k` of a pass over `[0, kept)` of
        // `due` due entries: `[0, refused)` hold refused entries, `[refused,
        // k]` are cleared (returned, or the one it threw on), `(k, kept)` not
        // yet offered, `[kept, due)` cleared by an earlier pass, and `[due,
        // count_)` not due. The live ones move together at the front, so
        // that `pending`, `nextPoint`, `empty` and the next `collect` count
        // only real entries. (Plain values: the moves run no code.)
        void closeGapAfterThrow(size_t refused, size_t k, size_t kept, size_t due)
        {
            size_t w = refused;
            foreach (i; k + 1 .. kept)
                slot(w++) = slot(i);
            foreach (i; due .. count_)
                slot(w++) = slot(i);
            foreach (i; w .. count_)
                slot(i) = Entry.init;
            refused_ = refused + (kept > k + 1 ? kept - k - 1 : 0);
            count_ = w;
        }

        // The ring's GC range, removed before the ring goes.
        void unscan()
        {
            static if (scanned)
                if (!ring_.empty)
                    (() @trusted => GC.removeRange(ring_.slice.ptr))();
        }

        void collectDue()
        {
            if (count_ && (ring_[first_].at <= known_ || ring_[first_].at <= (known_ = clock.completed())))
                collect();
        }

        bool grow()
        {
            const n = ring_.length ? ring_.length * 2 : 16;
            import core.lifetime : move;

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
}

///
@("retiring.descriptorSlotsAtTimelinePoints")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bitmap : BitmapBlocks;

    static struct Timeline
    {
        ulong value; // what the GPU has completed
        ulong completed() const => value;
    }

    Retiring!(BitmapBlocks!(1, Slots), Timeline) slots;
    slots.parent = BitmapBlocks!(1, Slots)(0, 2);
    const a = slots.allocate(1), b = slots.allocate(1);
    assert(slots.deallocate(a, 5)); // frame 5 still reads it
    assert(!slots.allocate(1));     // not free before 5
    slots.clock.value = 4;
    assert(!slots.allocate(1));
    slots.clock.value = 5;
    assert(slots.allocate(1) == a); // collected on allocation
    assert(slots.pending == 0);
    slots.clock.value = 9;
    assert(slots.deallocate(b, 7)); // already reached: freed at once
    assert(slots.available == 1);
}

@("retiring.voidClockIsTheParent")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.offset_heap : OffsetHeap;

    // DbI §9.4: with no clock, Retiring defers nothing and has exactly the
    // parent's primitives.
    alias Plain = OffsetHeap!Bytes;
    alias Baseline = Retiring!(Plain, void);
    static foreach (name; optionalPrimitives)
        static assert(hasPrimitive!(Baseline, name) == hasPrimitive!(Plain, name), name);

    Baseline a;
    a.parent = Plain(0, 4096, 8, 16);
    Plain b = Plain(0, 4096, 8, 16);
    foreach (n; [100UL, 7, 1000, 16])
        assert(a.allocate(n) == b.allocate(n));
    assert(a.available == b.available);
}

@("retiring.parentRefusesOutOfOrderFree")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // A LIFO parent refuses `a` while `b`, newer, is live: `a` must stay
    // queued, not be reported returned and lost.
    Retiring!(BumpRange!Bytes, Timeline) r;
    r.parent = BumpRange!Bytes(0, 64);
    const a = r.allocate(8), b = r.allocate(8);
    assert(r.deallocate(a, 1) && r.deallocate(b, 2));
    r.clock.value = 1;
    assert(r.collect() == 0 && r.refused == 1 && r.pending == 2); // `a` refused, kept
    r.clock.value = 2;
    assert(r.collect() == 2 && r.refused == 0 && r.pending == 0); // `b`, then `a`
    assert(r.parent.empty == Ternary.yes && r.available == 64);

    // Refused for good (a newer extent the caller still holds): kept, retried.
    const c = r.allocate(8), d = r.allocate(8);
    assert(r.deallocate(c, 3));
    r.clock.value = 3;
    assert(r.collect() == 0 && r.refused == 1 && r.pending == 1);
    assert(r.deallocate(d));                                      // now `c` is the newest
    assert(r.collect() == 1 && r.pending == 0 && r.parent.empty == Ternary.yes);
}

@("retiring.failedRequestStillCollects")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bitmap : BitmapBlocks;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // RAL5 as refined: a request that fails acquires nothing and leaves the
    // live extents as they were; collecting what was already due may happen.
    Retiring!(BitmapBlocks!(1, Slots), Timeline) slots;
    slots.parent = BitmapBlocks!(1, Slots)(0, 4);
    const a = slots.allocate(1), b = slots.allocate(1);
    assert(slots.deallocate(a, 5));
    slots.clock.value = 5;
    assert(!slots.allocate(5));                       // too large: fails
    assert(slots.pending == 0 && slots.available == 3); // `a` collected anyway
    assert(slots.parent.owns(b) == Ternary.yes);
    assert(slots.allocate(1) == a && slots.allocate(1).offset == 2); // `b` untouched
}

@("retiring.overBoundReleasesOnce")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bound : Bound;
    import range_alloc.bump : BumpRange;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // A space that counts its objects: each made once, released once.
    static struct Space
    {
        uint placed, released;
        uint place(Extent!Bytes e) { return ++placed; }
        void release(uint h, Extent!Bytes e) { ++released; }
    }

    // The parent refuses the older extent while the newer is live: the
    // binding must not release before it knows the extent is taken, or the
    // retry releases it a second time.
    Retiring!(Bound!(BumpRange!Bytes, Space), Timeline) r;
    r.parent.parent = BumpRange!Bytes(0, 64);
    const a = r.allocate(8), b = r.allocate(8);
    assert(a && b && r.parent.space.placed == 2);
    assert(r.deallocate(a, 1) && r.deallocate(b, 2));
    r.clock.value = 1;
    assert(r.collect() == 0 && r.refused == 1);
    assert(r.parent.space.released == 0);           // refused: `a`'s object lives
    r.clock.value = 2;
    assert(r.collect() == 2 && r.pending == 0);
    assert(r.parent.space.released == 2);           // once each
    assert(r.parent.parent.empty == Ternary.yes);
}

@("retiring.refusedWhenAlreadyDue")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // The point is already reached and the parent refuses: the item is
    // queued like a refused due entry, not handed back and forgotten.
    Retiring!(BumpRange!Bytes, Timeline) r;
    r.parent = BumpRange!Bytes(0, 64);
    const a = r.allocate(8), b = r.allocate(8);
    r.clock.value = 2;
    assert(r.deallocate(a, 1));                 // refused now: queued
    assert(r.pending == 1);
    assert(r.deallocate(b, 2));                 // taken at once
    assert(r.collect() == 1 && r.pending == 0); // `a` now
    assert(r.parent.empty == Ternary.yes);

    // And a point reached later: refused at collection, taken after.
    const c = r.allocate(8), d = r.allocate(8);
    assert(r.deallocate(c, 3));
    r.clock.value = 3;
    assert(r.collect() == 0 && r.refused == 1);
    assert(r.deallocate(d, 3) && r.collect() == 1 && r.parent.empty == Ternary.yes);
}

@("retiring.voidClockOverBound")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bound : Bound;
    import range_alloc.bump : BumpRange;

    static struct Space
    {
        uint released;
        uint place(Extent!Bytes e) => 1;
        void release(uint h, Extent!Bytes e) { ++released; }
    }

    // With no clock, `Retiring` over a releasing binding is the binding:
    // the same members, in its currency (`Placed`), and `deallocate`
    // releases through it.
    alias B = Bound!(BumpRange!Bytes, Space);
    alias R = Retiring!(B, void);
    static assert(is(CurrencyOf!R == CurrencyOf!B));
    static foreach (name; ["alignedAllocate", "deallocate", "deallocateAll", "owns", "empty", "available"])
        static assert(__traits(hasMember, R, name) == __traits(hasMember, B, name), name);
    R r;
    r.parent.parent = BumpRange!Bytes(0, 64);
    auto p = r.allocate(8);
    assert(p && r.available == 56);
    assert(r.deallocate(p) && r.parent.space.released == 1 && r.empty == Ternary.yes);
}

@("retiring.allocateAllAndExpandCollectFirst")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // Everything queued and already due: `allocateAll` (and `expand`)
    // collect first, as `allocate` does, instead of failing on a parent
    // that is only waiting for a collection.
    Retiring!(BumpRange!Bytes, Timeline) r;
    r.parent = BumpRange!Bytes(0, 64);
    auto a = r.allocate(8);
    auto b = r.allocate(8);
    assert(r.deallocate(b, 1));
    r.clock.value = 1;
    assert(r.expand(a, 8) && a.length == 16); // `b` collected first: room behind `a`
    assert(r.deallocate(a, 2));
    r.clock.value = 2;
    assert(r.allocateAll() == Extent!Bytes(0, 64) && r.pending == 0);
}
