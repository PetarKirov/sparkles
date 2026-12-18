/**
`AllocatorList`: as many spaces as the requests need — a new GPU heap when
the existing ones are full — up to a cap (Metal's 64 live heaps).

Phobos's `AllocatorList` tells its allocators apart by address. Spaces have
no addresses, so this one gives space `i` the offsets
`[i * spaceStride, (i + 1) * spaceStride)`: an extent's space is
`offset / spaceStride`, deallocation routes in O(1) without asking anyone's
`owns`, and no extent can straddle two spaces (on Metal a range must lie in
one heap). `Bound`'s space decodes the same division.

The factory is a hook with state (it holds the device):

$(TABLE
$(TR $(TH Member) $(TH Effect))
$(TR $(TD `bool create(uint index, ulong base, ulong atLeast, ref A space)`) $(TD Required. Makes space `index` (its allocator over `[base, base + size)`, `atLeast <= size <= stride`), and whatever backs it (the GPU heap). `false`: no space made. When `A` has `available`, a space whose size breaks those bounds is destroyed again and the request fails.))
$(TR $(TD `void destroy(uint index, ref A space)`) $(TD Called before an emptied space is dropped: frees what backs it.))
)

A space that empties is dropped while another empty one remains, as
`sparkles.vulkan.memory` keeps one spare (`VKM7`), when `A` defines `empty`.
The drop is deferred: `deallocate` only marks the space. The list's next
`allocate` or `alignedAllocate` (at its start, whether it then succeeds or
not), next successful `deallocate` of a nonempty extent, `deallocateAll`,
`trim` or destructor destroys it; `deallocate` of the empty extent, a
refused `deallocate`, `expand` and the queries (`owns`, `empty`,
`available`, `alignment`) never do. A `Bound` over the list releases its
object after `deallocate` returns, so the object always goes before the heap
that backs it.

The list holds its spaces inline, one `A` per possible space (as a
`Segregator` holds its parents), and their live flags: no host memory of its
own, so no `@trusted` code. Each space's allocator keeps its own books.
*/
module range_alloc.allocator_list;

import range_alloc.extent;

/// Spaces of `A` made by `Factory`, at most `maxSpaces` live.
struct AllocatorList(A, Factory, uint maxSpaces = 64, ulong spaceStride = 1UL << 40)
if (isRangeAllocator!A && maxSpaces >= 1 && maxSpaces <= 256 && isPow2(spaceStride))
{
    // Every space's offsets must be representable: `maxSpaces * stride <=
    // 2^64`, so no base wraps to another space's (stride 2^63 and three
    // spaces would put space 2 at 0, on top of space 0).
    static assert(maxSpaces - 1 <= ulong.max / spaceStride,
        "AllocatorList: " ~ maxSpaces.stringof ~ " spaces of stride " ~ spaceStride.stringof
        ~ " do not fit in 64-bit offsets");

    static assert(__traits(compiles, (ref Factory f, ref A a) { bool ok = f.create(0u, 0UL, 1UL, a); }),
        "AllocatorList: `" ~ Factory.stringof
        ~ "` must define `bool create(uint index, ulong base, ulong atLeast, ref " ~ A.stringof ~ ")`");

    alias E = ExtentOf!A;
    /// The offsets of space `i` start at `i * stride`.
    enum ulong stride = spaceStride;

    Factory factory; ///

    private
    {
        A[maxSpaces] spaces_; // inline: the language makes and destroys them
        bool[maxSpaces] live_;
        uint liveCount_;
        uint created_; // spaces ever made, for the tests and the README
        uint pendingDrop_ = uint.max; // an emptied space, dropped at the next operation
    }

    @disable this(this);

    ~this()
    {
        foreach (i; 0 .. spaces_.length)
            if (live_[i])
                drop(cast(uint) i);
        // Every slot is `A.init` now; the language destroys them.
    }

    /// The space of an extent.
    static uint spaceOf(E e) => cast(uint)(e.offset / spaceStride);

    /// The smallest alignment of the live spaces (`ulong.max` before the first).
    ulong alignment()
    {
        ulong a = ulong.max;
        foreach (i; 0 .. spaces_.length)
            if (live_[i] && spaces_[i].alignment < a)
                a = spaces_[i].alignment;
        return a;
    }

    /// From the first live space that has room, else from a new space.
    E allocate(ulong n)
    {
        trim();
        if (n == 0)
            return E.init;
        foreach (i; 0 .. maxSpaces)
            if (live_[i])
                if (auto e = spaces_[i].allocate(n))
                    return inStride(i, e);
        const i = grow(n, 1);
        return i == uint.max ? E.init : inStride(i, spaces_[i].allocate(n));
    }

    static if (hasAlignedAllocate!A)
        /// ditto, at a multiple of `a`; a new space is asked for `n` units
        /// past the first multiple of `a` in it.
        E alignedAllocate(ulong n, ulong a)
        {
            trim();
            if (n == 0)
                return E.init;
            foreach (i; 0 .. maxSpaces)
                if (live_[i])
                    if (auto e = spaces_[i].alignedAllocate(n, a))
                        return inStride(i, e);
            const i = grow(n, a);
            return i == uint.max ? E.init : inStride(i, spaces_[i].alignedAllocate(n, a));
        }

    static if (hasDeallocate!A)
        /**
        To the space `e` lies in. A space it empties while another is empty
        is marked, and dropped (its backing destroyed through the factory) at
        the list's next operation, never inside this call: whoever placed an
        object in it (a `Bound`) releases it first.
        */
        bool deallocate(E e)
        {
            if (!e)
                return true; // the empty extent changes nothing (RAL2), a pending drop included
            const i = spaceOf(e);
            if (i >= maxSpaces || !live_[i])
                return false;
            if (!spaces_[i].deallocate(e))
                return false; // refused: nothing changes
            // The space an earlier `deallocate` emptied: whoever placed
            // objects in it released them when that call returned.
            trim();
            static if (hasEmpty!A)
                if (spaces_[i].empty == Ternary.yes && emptySpaces() >= 2)
                    pendingDrop_ = i;
            return true;
        }

    /// Drops the space the last `deallocate` emptied, if it and another are
    /// still empty: what the next operation would do, now.
    void trim()
    {
        const i = pendingDrop_;
        if (i == uint.max)
            return;
        pendingDrop_ = uint.max;
        static if (hasEmpty!A)
            if (live_[i] && spaces_[i].empty == Ternary.yes && emptySpaces() >= 2)
                drop(i);
    }

    /// Whether `e` lies in a live space that owns it.
    static if (hasOwns!A)
        Ternary owns(E e)
        {
            const i = spaceOf(e);
            if (!e || i >= maxSpaces || !live_[i])
                return Ternary.no;
            return spaces_[i].owns(e);
        }

    static if (hasExpand!A)
        /// In place, in `e`'s space.
        bool expand(ref E e, ulong delta)
        {
            if (delta == 0)
                return true;
            const i = spaceOf(e);
            if (!e || i >= maxSpaces || !live_[i])
                return false;
            // Never past the space's stride, whatever the space would allow:
            // the units after it are the next space's offsets.
            const last = (ulong(i) + 1) * spaceStride - 1;
            if (e.length - 1 > last - e.offset || delta > last - (e.offset + e.length - 1))
                return false;
            return spaces_[i].expand(e, delta);
        }

    /// Drops every space (the factory destroys what backs each).
    bool deallocateAll()
    {
        pendingDrop_ = uint.max;
        foreach (i; 0 .. spaces_.length)
            if (live_[i])
                drop(cast(uint) i);
        return true;
    }

    static if (hasEmpty!A)
        /// `yes` iff every live space is empty.
        Ternary empty()
        {
            foreach (i; 0 .. spaces_.length)
                if (live_[i] && spaces_[i].empty != Ternary.yes)
                    return Ternary.no;
            return Ternary.yes;
        }

    static if (hasAvailable!A)
        /// Free units in the live spaces (not counting spaces not yet made).
        ulong available()
        {
            ulong n;
            foreach (i; 0 .. spaces_.length)
                if (live_[i])
                    n += spaces_[i].available;
            return n;
        }

    /// Live spaces, and spaces ever made.
    uint liveSpaces() const => liveCount_;
    /// ditto
    uint createdSpaces() const => created_;

    /**
    Space `i`'s allocator (live or not), by reference. `@system`: the
    caller's reference outlives the list's own uses of the slot (a drop or
    the destructor resets it, and its books go back to its host, while the
    caller may still be inside one of its calls); for tests and diagnostics.
    */
    ref A space(uint i) return @system => spaces_[i];

private:
    // `e` from space `i`, which must lie in `i`'s offsets: a factory that
    // made a space larger than the stride would hand out extents that
    // `spaceOf` routes to another space.
    E inStride(uint i, E e)
    {
        const end = (ulong(i) + 1) * spaceStride - 1; // the space's last offset
        if (e && (spaceOf(e) != i || e.length - 1 > end - e.offset))
            assert(0, "AllocatorList: a space handed out an extent past its stride (the factory made it too large)");
        return e;
    }

    uint emptySpaces()
    {
        uint n;
        foreach (i; 0 .. spaces_.length)
            static if (hasEmpty!A)
                n += live_[i] && spaces_[i].empty == Ternary.yes;
        return n;
    }

    // A new space for `n` units at a multiple of `a`: the first free index
    // whose base leaves room for them within the stride, the padding to the
    // first multiple of `a` computed from that base, with no sum to wrap.
    uint grow(ulong n, ulong a)
    {
        if (liveCount_ == maxSpaces)
            return uint.max;
        foreach (uint i; 0 .. maxSpaces)
            if (!live_[i])
            {
                const base = i * spaceStride;
                ulong aligned;
                if (!tryRoundUp(base, a, aligned) || aligned - base >= spaceStride
                    || n > spaceStride - (aligned - base))
                    continue; // no aligned fit in this space's offsets
                const atLeast = aligned - base + n;
                if (!factory.create(i, base, atLeast, spaces_[i]))
                    return uint.max;
                static if (hasAvailable!A)
                    if (spaces_[i].available < atLeast || spaces_[i].available > spaceStride)
                    {
                        // Smaller than asked, or larger than its offsets:
                        // not a space this list can use.
                        static if (__traits(compiles, factory.destroy(i, spaces_[i])))
                            factory.destroy(i, spaces_[i]);
                        spaces_[i] = A.init;
                        return uint.max;
                    }
                live_[i] = true;
                ++liveCount_;
                ++created_;
                return i;
            }
        return uint.max;
    }

    void drop(uint i)
    {
        static if (__traits(compiles, factory.destroy(i, spaces_[i])))
            factory.destroy(i, spaces_[i]);
        spaces_[i] = A.init; // destroys the allocator's books
        live_[i] = false;
        --liveCount_;
    }
}

///
@("allocatorList.heapsOnDemand")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.offset_heap : OffsetHeap;

    // Each new space is a 64 MiB GPU heap (or one as large as the request).
    static struct NewHeap
    {
        uint made, destroyed;

        bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space)
        {
            const size = atLeast > (64 << 20) ? roundUp(atLeast, 1 << 20) : 64 << 20;
            space = OffsetHeap!Bytes(base, size, 4096, 256); // createGpuHeap(device, size) here
            ++made;
            return true;
        }

        void destroy(uint index, ref OffsetHeap!Bytes space)
        {
            ++destroyed; // destroyGpuHeap here
        }
    }

    AllocatorList!(OffsetHeap!Bytes, NewHeap, 4) heaps;
    const a = heaps.allocate(40 << 20);
    const b = heaps.allocate(40 << 20); // does not fit the first heap
    assert(heaps.spaceOf(a) == 0 && heaps.spaceOf(b) == 1);
    assert(b.offset == 1UL << 40);      // space 1's offsets
    assert(heaps.liveSpaces == 2);
    const c = heaps.allocate(100 << 20); // a heap of its own size
    assert(heaps.spaceOf(c) == 2 && heaps.factory.made == 3);
    assert(heaps.deallocate(a) && heaps.deallocate(b)); // two empty: one is marked
    assert(heaps.factory.destroyed == 0);               // and dropped at the next operation
    heaps.trim();
    assert(heaps.liveSpaces == 2 && heaps.factory.destroyed == 1);
    // `owns` is "lies in a live space": the spare (space 0) still holds `a`.
    assert(heaps.owns(c) == Ternary.yes && heaps.owns(a) == Ternary.yes && heaps.owns(b) == Ternary.no);
}

@("allocatorList.capOnSpaces")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static struct Fixed
    {
        bool create(uint index, ulong base, ulong atLeast, ref BumpRange!Bytes space)
        {
            if (atLeast > 1000)
                return false;
            space = BumpRange!Bytes(base, 1000);
            return true;
        }
    }

    AllocatorList!(BumpRange!Bytes, Fixed, 2) list;
    assert(list.allocate(600) && list.allocate(600));
    assert(!list.allocate(600));  // the cap: two spaces
    assert(!list.allocate(2000)); // the factory refuses
    assert(list.liveSpaces == 2);
}

@("allocatorList.strideAndAlignment")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    static struct Exact
    {
        bool create(uint index, ulong base, ulong atLeast, ref BumpRange!Bytes space)
        {
            space = BumpRange!Bytes(base, atLeast);
            return true;
        }
    }

    // Unrepresentable configurations do not compile: space 2 would wrap to 0.
    static assert(!__traits(compiles, AllocatorList!(BumpRange!Bytes, Exact, 3, 1UL << 63).init));
    static assert(__traits(compiles, AllocatorList!(BumpRange!Bytes, Exact, 2, 1UL << 63).init));

    // An alignment the space's base already has needs no padding: a request
    // of the whole stride fits a new space (it asked for `n + a` before).
    AllocatorList!(BumpRange!Bytes, Exact, 4, 1 << 20) list;
    const a = list.alignedAllocate(1 << 20, 1 << 16);
    assert(a == Extent!Bytes(0, 1 << 20));
    // Wider than the stride: only space 0's base is a multiple of it, and
    // space 0 is full; the padding from any other base exceeds the stride.
    assert(!list.alignedAllocate(16, 1 << 22));
    assert(!list.alignedAllocate(1, 1UL << 63));
    // A request past the stride: refused, no space made.
    assert(!list.alignedAllocate((1 << 20) + 1, 1));
    assert(list.liveSpaces == 1);
    assert(list.deallocate(a));
    assert(list.alignedAllocate(16, 1 << 22) == Extent!Bytes(0, 16));
}

@("allocatorList.spacesStayInTheirStride")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    // A factory that makes every space 24 units for a stride of 16.
    static struct Oversized
    {
        uint destroyed;
        bool create(uint index, ulong base, ulong atLeast, ref BumpRange!Bytes space)
        {
            space = BumpRange!Bytes(base, 24);
            return true;
        }
        void destroy(uint index, ref BumpRange!Bytes space) { ++destroyed; }
    }

    AllocatorList!(BumpRange!Bytes, Oversized, 2, 16) list;
    assert(!list.allocate(16));                 // refused, not used past its stride
    assert(list.liveSpaces == 0 && list.factory.destroyed == 1);

    // A space that cannot say its size (no `available`): `expand` is still
    // bounded by the stride, before the space is asked.
    static struct Sizeless
    {
        BumpRange!Bytes r;
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => r.allocate(n);
        bool deallocate(Extent!Bytes e) => r.deallocate(e);
        bool expand(ref Extent!Bytes e, ulong delta) => r.expand(e, delta);
    }

    static struct SizelessFactory
    {
        bool create(uint index, ulong base, ulong atLeast, ref Sizeless space)
        {
            space = Sizeless(BumpRange!Bytes(base, 24)); // too large, unseen
            return true;
        }
    }

    AllocatorList!(Sizeless, SizelessFactory, 2, 16) blind;
    auto a = blind.allocate(16);
    assert(a == Extent!Bytes(0, 16));
    assert(!blind.expand(a, 1));                // into space 1's offsets: refused
    assert(a.length == 16);
    const b = blind.allocate(9);                // the review's sequence: space 1
    assert(b.offset == 16 && !a.overlaps(b));
}

@("allocatorList.objectsGoBeforeTheirHeap")
@system pure nothrow @nogc
unittest
{
    import range_alloc.bound : Bound;
    import range_alloc.offset_heap : OffsetHeap;

    // One log for the factory (heaps destroyed) and the binding (objects
    // released): every object in a heap must be released before the heap.
    static struct Log
    {
        uint[8] events; // 100 + i: heap i destroyed; offset / 64: object released
        uint count;
        void note(uint v) pure nothrow @nogc { events[count++] = v; }
    }

    static struct Heaps
    {
        Log* log;
        bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space) pure nothrow @nogc
        {
            space = OffsetHeap!Bytes(base, 64, 4, 16);
            return true;
        }
        void destroy(uint index, ref OffsetHeap!Bytes space) pure nothrow @nogc { log.note(100 + index); }
    }

    static struct Textures
    {
        Log* log;
        uint place(Extent!Bytes e) pure nothrow @nogc => 1;
        void release(uint h, Extent!Bytes e) pure nothrow @nogc { log.note(cast(uint)(e.offset / 64)); }
    }

    Log log;
    Bound!(AllocatorList!(OffsetHeap!Bytes, Heaps, 4, 64), Textures) b;
    b.parent.factory.log = &log;
    b.space.log = &log;
    const x = b.allocate(64), y = b.allocate(64); // spaces 0 and 1, full
    assert(x.extent.offset == 0 && y.extent.offset == 64);
    assert(b.deallocate(x));                      // space 0: the spare
    assert(b.deallocate(y));                      // space 1 empties: marked
    b.parent.trim();
    assert(log.count == 3);
    assert(log.events[0] == 0 && log.events[1] == 1 && log.events[2] == 101); // y's object, then its heap
}

@("allocatorList.whatDropsAPendingSpace")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.offset_heap : OffsetHeap;

    static struct Heaps
    {
        uint destroyed;
        bool create(uint index, ulong base, ulong atLeast, ref OffsetHeap!Bytes space)
        {
            space = OffsetHeap!Bytes(base, 64, 4, 16);
            return true;
        }
        void destroy(uint index, ref OffsetHeap!Bytes space) { ++destroyed; }
    }

    // Two spaces emptied: the second is pending. Only the operations the
    // module names drop it.
    AllocatorList!(OffsetHeap!Bytes, Heaps, 4, 64) list;
    auto a = list.allocate(64), b = list.allocate(64), c = list.allocate(16);
    assert(list.deallocate(a) && list.deallocate(b));
    const before = list.available;
    assert(list.deallocate(Extent!Bytes.init));           // RAL2: changes nothing
    assert(!list.deallocate(Extent!Bytes(200, 16)));      // refused: nothing
    assert(list.owns(c) == Ternary.yes && list.empty == Ternary.no);
    assert(list.expand(c, 16));                           // not a drop either
    assert(list.factory.destroyed == 0 && list.liveSpaces == 3 && list.available == before - 16);
    assert(list.deallocate(c));                           // a successful free: drops the pending one
    assert(list.factory.destroyed == 1 && list.liveSpaces == 2);
    assert(list.allocate(1));                             // and so does an allocation
    assert(list.factory.destroyed == 2 && list.liveSpaces == 1);
}
