/**
`AllocatorList`: as many spaces as the requests need — a new GPU heap when
the existing ones are full — up to a cap (Metal's 64 live heaps).

Phobos's `AllocatorList` tells its allocators apart by address. Spaces have
no addresses, so this one gives space `i` the offsets
`[i * spaceStride, (i + 1) * spaceStride)`: an extent's space is
`offset / spaceStride`, deallocation routes in constant time without asking
anyone's `owns`, and no extent can straddle two spaces (on Metal a range must
lie in one heap). `Bound`'s space decodes the same division.

The factory is a hook with state (it holds the device):

$(TABLE
$(TR $(TH Member) $(TH Effect))
$(TR $(TD `bool create(uint index, ulong base, ulong atLeast, ref A space)`) $(TD Required. Makes space `index` (its allocator over `[base, base + size)`, `atLeast <= size <= stride`), and whatever backs it (the GPU heap). `false`: no space made. A space whose `space` or `available` breaks those bounds is destroyed again and the request fails.))
$(TR $(TD `void destroy(uint index, ref A space)`) $(TD Called before an emptied space is dropped: frees what backs it. It must not call `space`, which is a parent of the list (RAL18).))
)

A space that empties is dropped while another empty one remains, so one spare
is kept. The drop is deferred: `deallocate` only marks the space. The list's
next `allocate` or `alignedAllocate` (at its start, whether it then succeeds
or not), next successful `deallocate` of a nonempty extent, `deallocateAll`,
`trim` or destructor destroys it; nothing else does. A `Bound` over the list
releases its object after `deallocate` returns, so the object always goes
before the heap that backs it.

$(B Under a retiring allocator.) A retiring allocator sees what exists when it
is built, and a list makes spaces later. So a list's spaces must not reach an
allocator that carries a retirement mark by reference, and under a retiring
allocator with a clock no range allocator at all; either does not compile. The
list carries the mark for its spaces. And the last-use points of a retiring
allocator hold only while a unit names the same bytes: a factory must give a
space it makes again memory of its own, or the same bytes each time for the
same index, which nothing else uses between.

The list holds its spaces inline, one `A` per possible space: no host memory
of its own. Each space's allocator keeps its own books.
*/
module sparkles.range_alloc.allocator_list;

import core.lifetime : move;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.parents;
import sparkles.range_alloc.reach : Sought, reachedByReference;

/// Spaces of `A` made by `Factory`, at most `maxSpaces` live.
struct AllocatorList(A, Factory, uint maxSpaces = 64, ulong spaceStride = 1UL << 40)
if (isRangeAllocator!A && !isReference!A && maxSpaces >= 1 && maxSpaces <= 256 && isPow2(spaceStride))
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

    static assert(reachedByReference!(Sought.marked, A) is null, "AllocatorList: a space of `" ~ A.stringof
        ~ "` reaches `" ~ reachedByReference!(Sought.marked, A) ~ "` by reference: a retiring allocator built "
        ~ "before the space exists could not claim it");

    alias E = ExtentOf!A;
    /// The offsets of space `i` start at `i * stride`.
    enum ulong stride = spaceStride;

    // What a retiring allocator above looks into: see `reach`.
    package alias RangeAllocSpace = A;

    package enum string[] rangeAllocParents = ["spaces_"];
    package bool rangeAllocLive(size_t i) const @safe pure nothrow @nogc => live_[i];

    private
    {
        A[maxSpaces] spaces_; // inline: the language makes and destroys them
        bool[maxSpaces] live_;
        uint liveCount_;
        uint created_;              // spaces ever made
        uint pendingDrop_ = noSpace; // an emptied space, dropped at the next operation
        Factory factory_;
        RetirementMark mark_;
        enum uint noSpace = uint.max;
    }
    mixin Combinator;

    @disable this(this);

    /// No space yet; `factory` makes them.
    this(Factory factory)
    {
        build();
        factory_ = move(factory);
    }

    ~this()
    {
        foreach (uint i; 0 .. maxSpaces)
            if (live_[i])
                drop(i);
        // Every slot is `A.init` now; the language destroys them.
    }

    /// The factory, for its own state (its counters, its device).
    ref Factory factory() return @safe pure nothrow @nogc => factory_;

    /// The space of an extent.
    static uint spaceOf(E e) @safe pure nothrow @nogc
    {
        const i = e.offset / spaceStride;
        return i < maxSpaces ? cast(uint) i : noSpace;
    }

    /// The smallest alignment of the live spaces; 1 before the first.
    ulong alignment()
    {
        enter(this);
        scope (exit)
            leave(this);
        ulong a;
        foreach (i; 0 .. maxSpaces)
            if (live_[i])
            {
                const b = down!((ref s) => s.alignment)(spaces_[i]);
                if (a == 0 || b < a)
                    a = b;
            }
        return a ? a : 1;
    }

    /// From the first live space that has room, else from a new space.
    E allocate(ulong n) => place!((ref s) => s.allocate(n))(this, n, 1);

    static if (hasAlignedAllocate!A)
        /// ditto, at a multiple of `a`; a new space is asked for `n` units
        /// past the first multiple of `a` in it.
        E alignedAllocate(ulong n, ulong a)
        in (isPow2(a), "the alignment must be a power of two")
            => place!((ref s) => s.alignedAllocate(n, a))(this, n, a);

    static if (hasGoodAllocSize!A)
        /// The least of what the live spaces round to; `n` itself before the
        /// first. The list cannot know which space `n` units are of, and this
        /// answer never covers a unit past what an extent of any live space
        /// occupies.
        ulong goodAllocSize(ulong n)
        {
            enter(this);
            scope (exit)
                leave(this);
            auto least = ulong.max;
            foreach (i; 0 .. maxSpaces)
                if (live_[i])
                {
                    const size = down!((ref s) => s.goodAllocSize(n))(spaces_[i]);
                    least = size < least ? size : least;
                }
            return liveCount_ ? least : n;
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
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return true; // the empty extent changes nothing, a pending drop included
            const i = spaceOf(e);
            if (i == noSpace || !live_[i] || !down!((ref s) => s.deallocate(e))(spaces_[i]))
                return false; // refused: nothing changes
            // The space an earlier `deallocate` emptied: whoever placed
            // objects in it released them when that call returned.
            dropPending();
            noteEmpty(i);
            return true;
        }

    /// Drops the space the last `deallocate` emptied, if it and another are
    /// still empty: what the next operation would do, now.
    void trim()
    {
        enter(this);
        scope (exit)
            leave(this);
        dropPending();
    }

    static if (hasOwns!A)
        /// Whether `e` lies in a live space that owns it.
        Ternary owns(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            const i = spaceOf(e);
            if (!e || i == noSpace || !live_[i])
                return Ternary.no;
            return down!((ref s) => s.owns(e))(spaces_[i]);
        }

    static if (hasIsLive!A)
        /// Whether it is live in its space.
        bool isLive(E e)
        {
            enter(this);
            scope (exit)
                leave(this);
            const i = spaceOf(e);
            return i != noSpace && live_[i] && down!((ref s) => s.isLive(e))(spaces_[i]);
        }

    static if (hasFreesInAnyOrder!A)
        /// As the spaces.
        bool freesInAnyOrder() const @safe pure nothrow @nogc
        {
            busy_.check();
            return true;
        }

    static if (hasExpand!A)
        /// In place, in `e`'s space.
        bool expand(ref E e, ulong delta)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!e)
                return delta == 0;
            const i = spaceOf(e);
            if (i == noSpace || !live_[i])
                return false;
            // Never past the space's stride, whatever the space would allow:
            // the units after it are the next space's offsets.
            const last = (ulong(i) + 1) * spaceStride - 1;
            if (e.length - 1 > last - e.offset || delta > last - (e.offset + e.length - 1))
                return false;
            return down!((ref s) => s.expand(e, delta))(spaces_[i]);
        }

    /// Drops every space (the factory destroys what backs each); `false`, and
    /// nothing changed, while a retiring allocator has extents outstanding.
    bool deallocateAll()
    {
        enter(this);
        scope (exit)
            leave(this);
        if (mark_.refusesReset || refusesReset(this))
            return false;
        pendingDrop_ = noSpace;
        foreach (uint i; 0 .. maxSpaces)
            if (live_[i])
                drop(i);
        return true;
    }

    static if (hasEmpty!A)
        /// `yes` iff every live space is empty.
        Ternary empty()
        {
            enter(this);
            scope (exit)
                leave(this);
            foreach (i; 0 .. maxSpaces)
                if (live_[i] && !isEmpty(i))
                    return Ternary.no;
            return Ternary.yes;
        }

    static if (hasAvailable!A)
        /// Free units in the live spaces: a space not made yet has none.
        ulong available()
        {
            enter(this);
            scope (exit)
                leave(this);
            ulong n;
            foreach (i; 0 .. maxSpaces)
                if (live_[i])
                    n += down!((ref s) => s.available())(spaces_[i]);
            return n;
        }

    /// The offsets of every space there can be (one unit fewer when that is
    /// all 2^64).
    E space() const @safe pure nothrow @nogc
    {
        busy_.check();
        return E(0, maxSpaces > ulong.max / spaceStride ? ulong.max : maxSpaces * spaceStride);
    }

    /// Who retires into the list, its later spaces included.
    ref RetirementMark retirementMark() return @safe pure nothrow @nogc => mark_;

    /// Live spaces, and spaces ever made.
    uint liveSpaces() const @safe pure nothrow @nogc
    {
        busy_.check();
        return liveCount_;
    }
    /// ditto
    uint createdSpaces() const @safe pure nothrow @nogc
    {
        busy_.check();
        return created_;
    }

private:
    // `e` from space `i`, which must lie in `i`'s offsets: a factory that
    // made a space larger than the stride would hand out extents that
    // `spaceOf` routes to another space.
    static E inStride(uint i, E e) @safe pure nothrow @nogc
    {
        const end = (ulong(i) + 1) * spaceStride - 1; // the space's last offset
        if (e && (spaceOf(e) != i || e.length - 1 > end - e.offset))
            assert(0, "AllocatorList: a space handed out an extent past its stride (the factory made it too large)");
        return e;
    }

    static if (hasEmpty!A)
        bool isEmpty(size_t i) => down!((ref s) => s.empty())(spaces_[i]) == Ternary.yes;

    // Marks space `i` for a drop, when it is empty and not the only one.
    void noteEmpty(uint i)
    {
        static if (hasEmpty!A)
            if (isEmpty(i) && emptySpaces() >= 2)
                pendingDrop_ = i;
    }

    void dropPending()
    {
        const i = pendingDrop_;
        if (i == noSpace)
            return;
        pendingDrop_ = noSpace;
        static if (hasEmpty!A)
            if (live_[i] && isEmpty(i) && emptySpaces() >= 2)
                drop(i);
    }

    static if (hasEmpty!A)
        uint emptySpaces()
        {
            uint n;
            foreach (i; 0 .. maxSpaces)
                n += live_[i] && isEmpty(i);
            return n;
        }

    // A new space for `n` units at a multiple of `a`: the first free index
    // whose base leaves room for them within the stride, the padding to the
    // first multiple of `a` computed from that base, with no sum to wrap.
    uint grow(ulong n, ulong a)
    {
        foreach (uint i; 0 .. maxSpaces)
            if (!live_[i])
            {
                const base = i * spaceStride;
                ulong aligned;
                if (!tryRoundUp(base, a, aligned) || aligned - base >= spaceStride
                    || n > spaceStride - (aligned - base))
                    continue; // no aligned fit in this space's offsets
                const atLeast = aligned - base + n;
                // A factory that fails, or throws, leaves no space behind.
                scope (failure)
                    spaces_[i] = A.init;
                if (!factory_.create(i, base, atLeast, spaces_[i]))
                {
                    spaces_[i] = A.init;
                    return noSpace;
                }
                live_[i] = true;
                ++liveCount_;
                const fits = fitsStride(spaces_[i], base, atLeast);
                block(spaces_[i]);
                if (!fits)
                {
                    // Smaller than asked, or outside its offsets: not a space
                    // this list can use.
                    drop(i);
                    return noSpace;
                }
                ++created_;
                return i;
            }
        return noSpace;
    }

    static bool fitsStride(ref A made, ulong base, ulong atLeast)
    {
        static if (hasSpace!A)
        {
            const s = made.space();
            return s.length >= atLeast && E(base, spaceStride).contains(s);
        }
        else static if (hasAvailable!A)
        {
            const n = made.available();
            return n >= atLeast && n <= spaceStride;
        }
        else
            return true; // it cannot say; `inStride` halts on what it hands out
    }

    void drop(uint i)
    {
        live_[i] = false;
        --liveCount_;
        scope (exit)
            spaces_[i] = A.init; // destroys the allocator's books
        static if (__traits(hasMember, Factory, "destroy"))
            factory_.destroy(i, spaces_[i]);
    }
}

// What `allocate` gets of `list`'s first space that has it, or of a new one.
private auto place(alias allocate, L)(ref L list, ulong n, ulong a)
{
    enter(list);
    scope (exit)
        leave(list);
    list.dropPending();
    if (n == 0)
        return L.E.init;
    foreach (uint i; 0 .. list.spaces_.length)
        if (list.live_[i])
            if (auto e = down!allocate(list.spaces_[i]))
                return list.inStride(i, e);
    const i = list.grow(n, a);
    if (i == list.noSpace)
        return L.E.init;
    auto e = down!allocate(list.spaces_[i]);
    if (!e)
        list.noteEmpty(i); // made for nothing: dropped next, if it is not the spare
    return list.inStride(i, e);
}

///
@("allocatorList.heapsOnDemand")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.offset_heap : OffsetHeap;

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
    import sparkles.range_alloc.bump : BumpRange;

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
    import sparkles.range_alloc.bump : BumpRange;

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
    import sparkles.range_alloc.bump : BumpRange;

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
    const b = blind.allocate(9);                // past it: space 1
    assert(b.offset == 16 && !a.overlaps(b));
}

@("allocatorList.objectsGoBeforeTheirHeap")
@system pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bound : Bound;
    import sparkles.range_alloc.offset_heap : OffsetHeap;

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
    alias List = AllocatorList!(OffsetHeap!Bytes, Heaps, 4, 64);
    auto b = Bound!(List, Textures)(List(Heaps(&log)), Textures(&log));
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
    import sparkles.range_alloc.offset_heap : OffsetHeap;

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
