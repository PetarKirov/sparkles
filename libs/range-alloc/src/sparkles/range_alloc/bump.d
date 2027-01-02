/**
`BumpRange`: bump-the-offset allocation over a range of a space — Phobos's
`Region`, without the region.

It keeps a few numbers and no host memory at all, so a `Bound` undoes a failed
placement by restoring a copy. Per-frame data (roots, instance records,
staging) takes it: everything is returned at once with `deallocateAll`, once
the GPU is done with the frame (see
$(REF FrameRing, sparkles,range_alloc,frame_ring)).
*/
module sparkles.range_alloc.bump;

import sparkles.range_alloc.extent;

/**
Hands out `[base, base + capacity)` front to back.

`deallocate` takes back one extent only: the one its last allocation handed
out, once, and before any other allocation. Its return restores the top from
before the allocation, the alignment padding included, so an allocation undone
at once leaves the range as it was. `expand` grows that extent only. Every
other extent returns with `deallocateAll`.

Remembering the last allocation alone keeps the refusal exact: a range that
freed any newest extent could not tell a live extent from the padding in front
of it. An allocator that must free in any order is a heap
($(REF TlsfHeap, sparkles,range_alloc,tlsf_heap)), which is also why a range
does not define `isLive` or `freesInAnyOrder`.

`minAlign` is `alignment`: every offset is a multiple of it, relative to 0,
not to `base` (`base` must be a multiple of it).
*/
struct BumpRange(Unit = Bytes, ulong minAlign = 1)
if (isPow2(minAlign))
{
    alias E = Extent!Unit;

    /// Every offset is a multiple of it.
    enum ulong alignment = minAlign;

    private ulong base_, end_, top_;
    private E last_;       // the last allocation's extent; empty: none to return
    private ulong before_; // the top before it
    private BusyMark busy_;

    /// The range `[base, base + capacity)`.
    this(ulong base, ulong capacity) @safe pure nothrow @nogc
    in (base % minAlign == 0, "the base must be aligned")
    in (capacity <= ulong.max - base, "the range must fit in 64-bit offsets")
    {
        base_ = top_ = base;
        end_ = base + capacity;
    }

    @safe pure nothrow @nogc
    {
        /// `n` units, or the empty extent.
        E allocate(ulong n) => alignedAllocate(n, minAlign);

        /// `n` units at a multiple of `a` (a power of two).
        E alignedAllocate(ulong n, ulong a)
        in (isPow2(a), "the alignment must be a power of two")
        {
            busy_.check();
            ulong at;
            if (n == 0 || !tryRoundUp(top_, a < minAlign ? minAlign : a, at) || at > end_ || end_ - at < n)
                return E.init;
            before_ = top_;
            top_ = occupiedEnd(at + n);
            return last_ = E(at, n);
        }

        /// `n` rounded up to the alignment.
        ulong goodAllocSize(ulong n) const
        {
            busy_.check();
            ulong r;
            return tryRoundUp(n, minAlign, r) ? r : ulong.max; // past the offsets: no request fits
        }

        /// Returns the extent allocated last, and the padding before it;
        /// `false`, and nothing changed, for any other.
        bool deallocate(E e)
        {
            busy_.check();
            if (!e)
                return true;
            if (e != last_)
                return false;
            top_ = before_;
            last_ = E.init;
            return true;
        }

        /// Everything returned.
        bool deallocateAll()
        {
            busy_.check();
            top_ = base_;
            last_ = E.init;
            return true;
        }

        /// Whether `e` lies in the range.
        Ternary owns(E e) const
        {
            busy_.check();
            return Ternary(e.length && e.offset >= base_ && e.offset <= end_ && e.length <= end_ - e.offset);
        }

        /// Grows the extent allocated last, in place; it stays the last one.
        bool expand(ref E e, ulong delta)
        {
            busy_.check();
            if (!e)
                return delta == 0;
            // The last extent ends within the range, so the room left cannot
            // wrap; the sum is only formed once it is known to fit.
            if (e != last_ || delta > end_ - e.end)
                return false;
            e.length += delta;
            last_ = e;
            top_ = occupiedEnd(e.end);
            return true;
        }

        /// `yes` iff nothing is allocated.
        Ternary empty() const
        {
            busy_.check();
            return Ternary(top_ == base_);
        }

        /// The whole range, if nothing is allocated.
        E allocateAll()
        {
            busy_.check();
            return top_ == base_ ? alignedAllocate(end_ - base_, minAlign) : E.init;
        }

        /// Units left at the end.
        ulong available() const
        {
            busy_.check();
            return end_ - top_;
        }

        /// The range itself.
        E space() const
        {
            busy_.check();
            return E(base_, end_ - base_);
        }

        /// Whether a call runs over the range.
        ref BusyMark busyMark() return => busy_;
    }

    // The top after an extent ending at `end`: rounded to the alignment,
    // clamped to the range (its last extent may end unaligned).
    private ulong occupiedEnd(ulong end) const @safe pure nothrow @nogc
    {
        ulong r;
        return !tryRoundUp(end, minAlign, r) || r > end_ ? end_ : r;
    }
}

///
@("bump.frameData")
@safe pure nothrow @nogc
unittest
{
    // A frame's roots in a 64 KiB slice of a GPU heap, at offset 1 MiB.
    auto roots = BumpRange!(Bytes, 16)(1 << 20, 64 << 10);
    const a = roots.allocate(48);
    const b = roots.alignedAllocate(80, 256);
    assert(a == Extent!Bytes(1 << 20, 48));
    assert(b.offset == (1 << 20) + 256 && b.length == 80);
    assert(roots.owns(a) == Ternary.yes);
    assert(roots.owns(Extent!Bytes(0, 16)) == Ternary.no);

    assert(!roots.deallocate(a)); // not the last
    assert(roots.deallocate(b));  // the last, undone whole
    assert(roots.available == (64 << 10) - 48);
    assert(!roots.deallocate(a)); // the newest now, but not the last allocation
    assert(roots.deallocateAll());
    assert(roots.empty == Ternary.yes && roots.available == 64 << 10);
}

@("bump.expandAndAllocateAll")
@safe pure nothrow @nogc
unittest
{
    auto r = BumpRange!(Slots, 1)(0, 10);
    auto e = r.allocate(4);
    assert(r.expand(e, 3) && e.length == 7 && r.available == 3);
    assert(!r.expand(e, 4));
    assert(r.allocateAll.length == 0); // not empty
    assert(r.deallocate(e));           // grown, and still the last
    assert(r.allocateAll == Extent!Slots(0, 10));
    assert(r.allocate(1).length == 0);
    assert(r.allocate(0).length == 0);
}

@("bump.onlyTheLastExtentGrows")
@safe pure nothrow @nogc
unittest
{
    auto r = BumpRange!(Slots, 1)(0, 10);
    auto a = r.allocate(2);
    auto b = r.allocate(2);
    assert(!r.expand(a, 1) && !r.expand(a, 0));
    // A failed request changes nothing: `b` is still the last.
    assert(!r.allocate(0) && !r.allocate(100));
    assert(r.expand(b, 1) && r.deallocate(b));
    assert(!r.expand(b, 1)); // returned
    Extent!Slots none;
    assert(r.expand(none, 0) && !r.expand(none, 1));
}

@("bump.expandNearUlongMax")
@safe pure nothrow @nogc
unittest
{
    // A delta that would wrap `e.end + delta` past zero, and so move the top
    // back into live extents: refused, and nothing changes.
    auto b = BumpRange!()(0, 32);
    const x = b.allocate(8);
    auto y = b.allocate(8);
    assert(!b.expand(y, ulong.max - 11));
    assert(!b.expand(y, ulong.max));
    assert(y == Extent!Bytes(8, 8) && b.available == 16);
    auto z = b.allocate(8);
    assert(z.offset == 16 && !z.overlaps(x) && !z.overlaps(y));
    assert(b.expand(z, 8) && b.available == 0); // the room left, exactly

    // A range ending at the top of the offsets: alignment cannot wrap either.
    auto top = BumpRange!(Bytes, 16)(ulong.max - 47, 40);
    assert(top.allocate(1).offset == ulong.max - 47);
    assert(top.alignedAllocate(1, 1UL << 63).length == 0);
    assert(top.allocate(16).offset == ulong.max - 31);
    assert(top.allocate(1).offset == ulong.max - 15); // its end rounds past 2^64: clamped
    assert(top.available == 0 && top.allocate(1).length == 0);
    assert(top.owns(Extent!Bytes(ulong.max - 47, ulong.max)) == Ternary.no);
}

@("bump.paddingReturnsWithTheLastAllocation")
@safe pure nothrow @nogc
unittest
{
    auto b = BumpRange!()(0, 32);
    const x = b.allocate(1);
    const y = b.alignedAllocate(1, 16);
    assert(y.offset == 16);
    assert(b.deallocate(y) && b.available == 31); // the padding [1, 16) too
    assert(!b.deallocate(y) && !b.deallocate(x));
    assert(b.available == 31);
}

@("bump.aReturnedExtentIsNeverTheLastAgain")
@safe pure nothrow @nogc
unittest
{
    // `b` is returned; `c`'s padding then covers its units, and returning
    // `c` and `d` brings the top back to `b`'s end. A range that took any
    // newest extent would take `b` a second time.
    auto r = BumpRange!()(0, 32);
    r.allocate(1);
    const b = r.allocate(7);
    assert(r.deallocate(b));
    const c = r.alignedAllocate(1, 8);
    const d = r.allocate(1);
    assert(c.offset == 8 && d.offset == 9);
    assert(r.deallocate(d) && !r.deallocate(c));
    assert(!r.deallocate(b) && r.available == 23);
}
