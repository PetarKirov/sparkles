/**
`FrameRing`: per-frame arenas, each reused once the GPU is done with the
frame that last filled it.

Frame data — roots, instance records, staged texels — lives one frame. With
`frames` arenas over disjoint parts of a space, frame `k` fills arena
`k % frames` while the GPU still reads the others. `begin()` moves to the next
arena and empties it with `deallocateAll`, but only once the clock has reached
the point that arena's last frame was retired at (`end(point)`); otherwise it
reports `false` and the caller waits for `waitPoint` and retries.

A ring serves one queue: a barrier against the old frame's accesses is all the
arena's next user needs there. A user on another queue waits for the old
frame's point.
*/
module sparkles.range_alloc.frame_ring;

import core.lifetime : move;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.marks : joinMarks;
import sparkles.range_alloc.parents;
import sparkles.range_alloc.retiring : isClock;

/// `frames` arenas of `A` (one with `deallocateAll`), retired on `Clock`.
struct FrameRing(A, uint frames, Clock)
if (isRangeAllocator!A && frames >= 1 && isClock!Clock)
{
    static assert(hasDeallocateAll!A,
        "FrameRing: `" ~ A.stringof ~ "` must define `bool deallocateAll()`: each frame empties its arena");

    alias E = ExtentOf!A;

    package enum string[] rangeAllocParents = ["arenas_"];
    private
    {
        A[frames] arenas_;
        Clock clock_;
        ulong[frames] retiredAt_;
        uint current_ = frames - 1;
        bool open_;
    }
    mixin Combinator;

    /// Over `arenas`, which must not overlap, and the timeline its frames end on.
    this(A[frames] arenas, Clock clock)
    {
        build();
        foreach (i; 0 .. frames)
        {
            requireParent(arenas[i]);
            static if (hasSpace!A)
                foreach (k; 0 .. i)
                    if (allocatorAt(arenas[k]).space.overlaps(allocatorAt(arenas[i]).space))
                        assert(0, "FrameRing: the arenas overlap, so an extent would have two owners (RAL17)");
        }
        foreach (i; 0 .. frames)
            arenas_[i] = move(arenas[i]);
        clock_ = move(clock);
    }

    /// The clock.
    ref Clock clock() return @safe pure nothrow @nogc => clock_;

    /**
    Starts a frame in the next arena. `false`, and nothing changed, when the
    GPU may still read it: wait for `waitPoint` on the clock, then call again.
    Also `false` while the arena refuses its reset (a retiring allocator has
    extents of it outstanding).
    */
    bool begin()
    in (!open_, "end the previous frame first")
    {
        enter(this);
        scope (exit)
            leave(this);
        const next = (current_ + 1) % frames;
        if (retiredAt_[next] > clock_.completed() || !down!((ref a) => a.deallocateAll())(arenas_[next]))
            return false;
        current_ = next;
        open_ = true;
        return true;
    }

    /// The point the next `begin` needs.
    ulong waitPoint() const @safe pure nothrow @nogc
    {
        busy_.check();
        return retiredAt_[(current_ + 1) % frames];
    }

    /// Ends the frame: its arena is reused once the clock reaches `at`.
    void end(ulong at) @safe pure nothrow @nogc
    in (open_, "no frame begun")
    {
        busy_.check();
        retiredAt_[current_] = at;
        open_ = false;
    }

    /// The smallest of the arenas'.
    ulong alignment()
    {
        enter(this);
        scope (exit)
            leave(this);
        ulong least = ulong.max;
        foreach (ref arena; arenas_)
        {
            const a = down!((ref p) => p.alignment)(arena);
            least = a < least ? a : least;
        }
        return least;
    }

    /// From the current frame's arena.
    E allocate(ulong n)
    in (open_, "allocate between begin and end")
    {
        enter(this);
        scope (exit)
            leave(this);
        return down!((ref a) => a.allocate(n))(arenas_[current_]);
    }

    static if (hasAlignedAllocate!A)
        /// ditto
        E alignedAllocate(ulong n, ulong a)
        in (open_, "allocate between begin and end")
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.alignedAllocate(n, a))(arenas_[current_]);
        }

    static if (hasGoodAllocSize!A)
        /// As the current arena rounds.
        ulong goodAllocSize(ulong n)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref a) => a.goodAllocSize(n))(arenas_[current_]);
        }

    static if (hasExpand!A && hasSpace!A)
        /// In place, for an extent of the current frame.
        bool expand(ref E e, ulong delta)
        in (open_, "expand between begin and end")
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return delta == 0;
            return down!((ref a) => a.space())(arenas_[current_]).contains(e)
                && down!((ref a) => a.expand(e, delta))(arenas_[current_]);
        }

    static if (hasOwns!A)
        /// Whether any arena's range holds `e`.
        Ternary owns(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            auto any = Ternary.no;
            foreach (ref arena; arenas_)
                any = any | down!((ref a) => a.owns(e))(arena);
            return any;
        }

    static if (hasIsLive!A)
        /// Whether it is live in any arena.
        bool isLive(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            foreach (ref arena; arenas_)
                if (down!((ref a) => a.isLive(e))(arena))
                    return true;
            return false;
        }

    static if (hasEmpty!A)
        /// Whether every arena is.
        Ternary empty()
        {
            enter(this);
            scope (exit)
                leave(this);
            auto all = Ternary.yes;
            foreach (ref arena; arenas_)
                all = all & down!((ref a) => a.empty())(arena);
            return all;
        }

    static if (hasAvailable!A)
        /// The free units of every arena; a frame can use its own arena's.
        ulong available()
        {
            enter(this);
            scope (exit)
                leave(this);
            ulong n;
            foreach (ref arena; arenas_)
                n += down!((ref a) => a.available())(arena);
            return n;
        }

    static if (hasSpace!A)
        /// The smallest extent that holds every arena's.
        E space()
        {
            enter(this);
            scope (exit)
                leave(this);
            E whole;
            foreach (ref arena; arenas_)
                whole = hull(whole, down!((ref a) => a.space())(arena));
            return whole;
        }

    static if (hasRetirementMark!A)
    {
        static if (frames > 1)
            private RetirementMark[frames - 1] joints_;

        /// Claims at every arena, and counts what is outstanding at each.
        ref RetirementMark retirementMark() return
        {
            // `@trusted`: joined again at each call, so the marks are where
            // the arenas are now; a joint ignores them once it has moved.
            RetirementMark* joined = (() @trusted => &allocatorAt(arenas_[0]).retirementMark())();
            static if (frames > 1)
                foreach (i, ref joint; joints_)
                    joined = (() @trusted
                        => &joinMarks(joint, *joined, allocatorAt(arenas_[i + 1]).retirementMark()))();
            return *joined;
        }
    }
}

///
@("frameRing.reusedAtTheirPoints")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // Two frames in flight, a 1 KiB arena each.
    BumpRange!Bytes[2] arenas = [BumpRange!Bytes(0, 1024), BumpRange!Bytes(1024, 1024)];
    auto ring = FrameRing!(BumpRange!Bytes, 2, Timeline)(arenas, Timeline());
    assert(ring.begin() && ring.allocate(100).offset == 0);
    ring.end(1);
    assert(ring.begin() && ring.allocate(100).offset == 1024);
    ring.end(2);
    assert(!ring.begin() && ring.waitPoint == 1); // frame 1 is still read
    ring.clock.value = 1;
    assert(ring.begin() && ring.allocate(100).offset == 0);
    assert(ring.available == 2048 - 200 && ring.space == Extent!Bytes(0, 2048));
}
