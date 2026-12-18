/**
`BumpRange`: bump-the-offset allocation over a range of a space — Phobos's
`Region`, without the region.

It keeps five numbers (its base, end and top, and the offset of and top
before its last allocation, to undo it whole) and no host memory at all, so
a `Bound` undoes a failed placement by restoring a copy. Per-frame data (roots,
instance records, staging) takes it: everything is returned at once with
`deallocateAll`, once the GPU is done with the frame (see `FrameRing`).
*/
module range_alloc.bump;

import range_alloc.extent;

/**
Hands out `[base, base + capacity)` front to back. `deallocate` returns only
the last extent (LIFO, as Phobos's `Region`), and `expand` grows only the last.

Returning the extent allocated last restores the top it was allocated
from, its padding included. Returning an older
newest extent moves the top back to that extent's offset only: the range
remembers the top before its last allocation, not before each, so padding
an earlier `alignedAllocate` put in front of that extent stays in use. The
extents before such padding no longer end at the top, and return only with
`deallocateAll`. Frame data, which `FrameRing` empties all at once, never
notices; a `Retiring` over a bump range keeps such an extent queued and
counts it in `refused`.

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
    // The last allocation's offset (`ulong.max`: none to undo) and the top
    // before it, so that returning it restores its padding too.
    private ulong lastAt_ = ulong.max, before_;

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
            if (n == 0)
                return E.init;
            ulong at;
            if (!tryRoundUp(top_, a < minAlign ? minAlign : a, at) || at > end_ || end_ - at < n)
                return E.init;
            before_ = top_;
            lastAt_ = at;
            top_ = occupiedEnd(at + n);
            return E(at, n);
        }

        /// `n` rounded up to the alignment.
        ulong goodAllocSize(ulong n) const
        {
            ulong r;
            return tryRoundUp(n, minAlign, r) ? r : ulong.max; // past the offsets: no request fits
        }

        /**
        Returns `e` if it ends at the top (LIFO, as `Region`), so extents
        return newest first, one by one. The extent allocated last restores
        the top from before its allocation, padding included; an older one
        moves the top back to its own offset, leaving the padding before it
        (above). `false` for any other extent.
        */
        bool deallocate(E e)
        {
            if (!e)
                return true;
            if (!isLast(e))
                return false;
            top_ = e.offset == lastAt_ ? before_ : e.offset;
            lastAt_ = ulong.max;
            return true;
        }

        /// Everything returned.
        bool deallocateAll()
        {
            top_ = base_;
            lastAt_ = ulong.max;
            return true;
        }

        /// Whether `e` lies in the range.
        Ternary owns(E e) const
            => Ternary(e.length && e.offset >= base_ && e.offset <= end_ && e.length <= end_ - e.offset);

        /// Grows the last extent in place.
        bool expand(ref E e, ulong delta)
        {
            if (delta == 0)
                return true;
            if (!e || !isLast(e))
                return false;
            // `isLast`: `e.end <= end_`, so the room left cannot wrap; the
            // sum is only formed once it is known to fit.
            if (delta > end_ - e.end)
                return false;
            top_ = occupiedEnd(e.end + delta);
            e.length += delta;
            return true;
        }

        /// `yes` iff nothing is allocated.
        Ternary empty() const => Ternary(top_ == base_);

        /// The whole range, if nothing is allocated.
        E allocateAll()
        {
            if (top_ != base_ || end_ == base_)
                return E.init;
            before_ = lastAt_ = base_;
            top_ = end_;
            return E(base_, end_ - base_);
        }

        /// Units left at the end.
        ulong available() const => end_ - top_;

        /// The first unit, and the units managed.
        ulong base() const => base_;
        /// ditto
        ulong capacity() const => end_ - base_;
    }

    private bool isLast(E e) const @safe pure nothrow @nogc
        => e.offset >= base_ && e.offset <= top_ && e.length <= top_ - e.offset && occupiedEnd(e.end) == top_;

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
    assert(roots.deallocate(b));  // LIFO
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
    r.deallocateAll();
    assert(r.allocateAll == Extent!Slots(0, 10));
    assert(r.allocate(1).length == 0);
    assert(r.allocate(0).length == 0);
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

@("bump.alignedPaddingPinsEarlierExtents")
@safe pure nothrow @nogc
unittest
{
    // The last allocation returns with its padding: `x` is the newest
    // again, and returns too.
    auto b = BumpRange!()(0, 32);
    const x = b.allocate(1);
    const y = b.alignedAllocate(1, 16);
    assert(y.offset == 16);
    assert(b.deallocate(y) && b.available == 31);
    assert(b.deallocate(x) && b.empty == Ternary.yes);

    // One level only: padding before an extent that is not the last
    // allocation stays in use once that extent returns, and pins the
    // extents before it until `deallocateAll`.
    const p = b.allocate(1);
    const q = b.alignedAllocate(1, 16);  // padding [1, 16)
    const r = b.allocate(1);             // the last allocation
    assert(b.deallocate(r) && b.deallocate(q));
    assert(!b.deallocate(p) && b.available == 16);
    assert(b.deallocateAll() && b.available == 32);
    // With no padding, extents return newest first all the way down.
    const s1 = b.allocate(3), s2 = b.alignedAllocate(5, 1), s3 = b.allocate(7);
    assert(b.deallocate(s3) && b.deallocate(s2) && b.deallocate(s1) && b.empty == Ternary.yes);
}
