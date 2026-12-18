/**
`FrameRing`: per-frame arenas, each reused once the GPU is done with the
frame that last filled it.

Frame data — roots, instance records, staged texels — lives one frame. With
`frames` arenas over disjoint parts of a space, frame `k` fills arena
`k % frames` while the GPU still reads the others. `begin()` moves to the next
arena and empties it with `deallocateAll`, but only once the clock has reached
the point that arena's last frame was retired at (`end(point)`); otherwise it
reports `false` and the caller waits for `waitPoint` and retries.
*/
module range_alloc.frame_ring;

import range_alloc.extent;
import range_alloc.retiring : isClock;

/// `frames` arenas of `A` (one with `deallocateAll`), retired on `Clock`.
struct FrameRing(A, uint frames, Clock)
if (isRangeAllocator!A && frames >= 1 && isClock!Clock)
{
    static assert(hasDeallocateAll!A,
        "FrameRing: `" ~ A.stringof ~ "` must define `bool deallocateAll()`: each frame empties its arena");

    alias E = ExtentOf!A;

    A[frames] arenas; /// Set them up before the first `begin`.
    Clock clock;      ///

    private ulong[frames] retiredAt_;
    private uint current_ = frames - 1;
    private bool open_;

    /**
    Starts a frame in the next arena. `false` when the GPU may still read it:
    wait for `waitPoint` on the clock, then call again.
    */
    bool begin()
    in (!open_, "end the previous frame first")
    {
        const next = (current_ + 1) % frames;
        if (retiredAt_[next] > clock.completed())
            return false;
        arenas[next].deallocateAll();
        current_ = next;
        open_ = true;
        return true;
    }

    /// The point the next `begin` needs.
    ulong waitPoint() const => retiredAt_[(current_ + 1) % frames];

    /// Ends the frame: its arena is reused once the clock reaches `at`.
    void end(ulong at)
    in (open_, "no frame begun")
    {
        retiredAt_[current_] = at;
        open_ = false;
    }

    /// The current frame's arena.
    ref A current() return => arenas[current_];

    ///
    auto alignment() => arenas[current_].alignment;

    /// From the current frame's arena.
    E allocate(ulong n)
    in (open_, "allocate between begin and end")
        => arenas[current_].allocate(n);

    static if (hasAlignedAllocate!A)
        /// ditto
        E alignedAllocate(ulong n, ulong a)
        in (open_, "allocate between begin and end")
            => arenas[current_].alignedAllocate(n, a);

    static if (hasOwns!A)
        /// Whether any arena's range holds `e`.
        Ternary owns(E e)
        {
            foreach (ref a; arenas)
                if (a.owns(e) == Ternary.yes)
                    return Ternary.yes;
            return Ternary.no;
        }

    static if (hasAvailable!A)
        /// What the current arena has left.
        ulong available() => arenas[current_].available;
}

///
@("frameRing.threeFramesInFlight")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static struct Timeline
    {
        ulong value;
        ulong completed() const => value;
    }

    // Three 1 MiB arenas of one 3 MiB CPU-visible heap.
    FrameRing!(BumpRange!(Bytes, 16), 3, Timeline) roots;
    foreach (i, ref a; roots.arenas)
        a = BumpRange!(Bytes, 16)(i << 20, 1 << 20);

    foreach (ulong frame; 1 .. 4) // frames 1..3 submit without waiting
    {
        assert(roots.begin());
        assert(roots.allocate(64).offset == (frame - 1) << 20);
        roots.end(frame);
    }
    assert(!roots.begin() && roots.waitPoint == 1); // frame 1 still runs
    roots.clock.value = 1;
    assert(roots.begin());
    assert(roots.allocate(64).offset == 0); // arena 0, emptied
}
