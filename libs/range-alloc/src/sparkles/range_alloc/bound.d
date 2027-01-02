/**
`Bound`: the impure layer that turns an extent into something a device uses.

Everything below `Bound` computes with numbers. `Bound!(A, Space)` asks `A`
for an extent and asks `Space` to make it concrete: a GPU heap makes an
address and a CPU pointer of it, a texture heap places a texture at its
offset, a descriptor heap names the slot. The algorithms stay ignorant of the
device; the device never sees an allocator.

`Space` is a hook. It needs `place(Extent)` or a `Handle` type (a space that
only makes described objects, such as textures); the rest is optional:

$(TABLE
$(TR $(TH Member) $(TH Effect))
$(TR $(TD `Handle place(Extent e)`) $(TD Defines `allocate(n)`. The handle for `e`; a handle that converts to `false` is a failure, and the parent is left as it was before the request.))
$(TR $(TD `alias Handle`) $(TD The handle type, when there is no `place(Extent)`.))
$(TR $(TD `Requirements requirements(Desc d)`) $(TD Defines `allocate(Desc)`: the size and alignment `d` needs, then `place(e, d)`.))
$(TR $(TD `Handle place(Extent e, Desc d)`) $(TD With `requirements`: makes the object `d` describes at `e`.))
$(TR $(TD `void release(Handle h, Extent e)`) $(TD Destroys the object (the texture) once the parent has taken `e` back, in the same `deallocate`, before anything can allocate `e` again; not at all when the parent refuses `e`. Must be `nothrow`. Its presence removes `deallocateAll`: handles cannot be released without being tracked.))
$(TR $(TD `void abandon(Handle h)`) $(TD Destroys an object's host-side state and releases nothing native: the device is gone. A retiring allocator over the binding then has `abandonAll`. Must be `nothrow`.))
)

No hook may call back into the allocators that called it, queries included
(RAL18): such a call halts.

A handle is a plain value
($(REF isPlainValue, sparkles,range_alloc,host)): a texture id, a slot number,
a pointer. Releasing what it names is the explicit `release` hook, never a
destructor.

`Bound!(A, void)` is `A`: extents in, extents out.
*/
module sparkles.range_alloc.bound;

import core.lifetime : move;

import std.traits : hasIndirections;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.host : isPlainValue;
import sparkles.range_alloc.parents;

/// What a `Space` says an object needs: `size` units at a multiple of `alignment`.
struct Requirements
{
    ulong size;      ///
    ulong alignment; ///
}

/// An extent and what `Space` made of it.
struct Placed(E, Handle)
{
    E extent;      ///
    Handle handle; ///

    /// `false` for a failed allocation.
    bool opCast(T : bool)() const => extent.length != 0;
}

/// `A`'s extents, made concrete by `Space`; `A` itself when `Space` is `void`.
template Bound(A, Space)
if (isRangeAllocator!A)
{
    static if (is(Space == void))
        alias Bound = A;
    else
        alias Bound = Binding!(A, Space);
}

/// ditto
struct Binding(A, Space)
if (isRangeAllocator!A)
{
    alias E = ExtentOf!A;

    private enum placesExtents = __traits(compiles, (ref Space s) { auto h = s.place(E.init); });
    static assert(placesExtents || __traits(hasMember, Space, "Handle"),
        "Bound: `" ~ Space.stringof ~ "` must define `place(" ~ E.stringof ~ ")` or `alias Handle`");

    /// What `place` returns.
    static if (__traits(hasMember, Space, "Handle"))
        alias Handle = Space.Handle;
    else static if (placesExtents)
        alias Handle = typeof((*cast(Space*) null).place(E.init));
    else
        alias Handle = int; // refused above, and only there

    static assert(isPlainValue!Handle, "Bound: the handle `" ~ Handle.stringof ~ "` must be a plain value "
        ~ "(no destructor, postblit, copy constructor or opAssign); `release` is the explicit hook");

    /// The currency.
    alias P = Placed!(E, Handle);
    /// ditto
    alias Currency = P;

    package enum bool releases = __traits(hasMember, Space, "release");
    package enum bool abandons = __traits(hasMember, Space, "abandon");
    static if (releases)
        static assert(__traits(compiles, (ref Space s, Handle h, E e) nothrow { s.release(h, e); }),
            "Bound: `" ~ Space.stringof ~ "` must define `void release(" ~ Handle.stringof ~ ", " ~ E.stringof
            ~ ") nothrow`: the parent has taken the extent back, so its object's release cannot fail");
    static if (abandons)
        static assert(__traits(compiles, (ref Space s, Handle h) nothrow { s.abandon(h); }),
            "Bound: `" ~ Space.stringof ~ "` must define `void abandon(" ~ Handle.stringof ~ ") nothrow`: "
            ~ "the queue has dropped the object, so its abandonment cannot fail");

    /*
    How a failed placement is undone (RAL5, RAL11). A parent that holds no
    indirection (`BumpRange`, a `StatsCollector` of one) is copied before the
    allocation and restored from the copy, which leaves it exactly as it was.
    Any other parent takes the extent back through `deallocate`, which must
    succeed: its free units and live extents are restored, not necessarily the
    order of its free lists. A parent that can do neither cannot be bound.
    */
    private enum bool restoresWhole = __traits(isCopyable, A) && !hasIndirections!A;
    static assert(restoresWhole || hasDeallocate!A,
        "Bound: `" ~ A.stringof ~ "` cannot undo a failed placement: it holds an indirection, or cannot be "
        ~ "copied, so no copy restores it, and it has no `deallocate`");

    package enum string[] rangeAllocParents = ["parent_"];
    private A parent_;
    private Space space_;
    mixin Combinator;

    @disable this(this);

    /// `space`'s objects at `parent`'s extents.
    this(A parent, Space space)
    {
        build();
        requireParent(parent);
        parent_ = move(parent);
        space_ = move(space);
    }

    /// The allocator beneath. `@system`: an extent returned to it directly
    /// leaves its object unreleased.
    ref A parent() return @system pure nothrow @nogc => parent_;

    /// The space, for its own state (its counters, its device).
    ref Space placer() return @safe pure nothrow @nogc => space_;

    /// The parent's.
    ulong alignment()
    {
        enter(this);
        scope (exit)
            leave(this);
        return down!((ref p) => p.alignment)(parent_);
    }

    static if (placesExtents)
    {
        /// `n` units, placed; `P.init` on failure, the parent as before.
        P allocate(ulong n) => placing!((ref p) => p.allocate(n))(this);

        static if (hasAlignedAllocate!A)
            /// ditto, at a multiple of `a`.
            P alignedAllocate(ulong n, ulong a) => placing!((ref p) => p.alignedAllocate(n, a))(this);

        static if (hasAllocateAll!A)
            /// The whole space, placed.
            P allocateAll() => placing!((ref p) => p.allocateAll())(this);
    }

    /// The object `d` describes, at an extent that meets its requirements.
    P allocate(Desc)(auto ref Desc d)
    if (!is(Desc : ulong) && __traits(compiles, (ref Space s) {
        Requirements r = s.requirements(d);
        auto h = s.place(E.init, d);
    }))
    {
        enter(this);
        scope (exit)
            leave(this);
        const r = space_.requirements(d);
        if (r.size == 0)
            return P.init;
        auto before = checkpoint();
        static if (hasAlignedAllocate!A)
            auto e = down!((ref p) => p.alignedAllocate(r.size, r.alignment))(parent_);
        else
        {
            auto e = down!((ref p) => p.alignment % r.alignment == 0 ? p.allocate(r.size) : E.init)(parent_);
            // The parent spoke before it allocated: a list may have made a
            // space of a smaller alignment since.
            if (e.offset % r.alignment)
            {
                rollback(e, before);
                return P.init;
            }
        }
        return make!((ref s) => s.place(e, d))(this, e, before);
    }

    static if (hasGoodAllocSize!A)
        /// The parent's.
        ulong goodAllocSize(ulong n)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.goodAllocSize(n))(parent_);
        }

    static if (hasDeallocate!A)
        /**
        Returns the extent, then releases the object (when `Space` releases),
        in one call: no allocation runs between the two, so the extent is
        handed out again only after the object is gone. When the parent
        refuses the extent, nothing is released and `p` is still the
        caller's, whole: a retry releases it once.
        */
        bool deallocate(P p)
        {
            enter(this);
            scope (exit)
                leave(this);
            if (!down!((ref a) => a.deallocate(p.extent))(parent_))
                return false;
            static if (releases)
                if (p)
                    space_.release(p.handle, p.extent);
            return true;
        }

    static if (hasDeallocateAll!A && !releases)
        /// Everything returned; `false`, and nothing changed, while a
        /// retiring allocator has extents outstanding below.
        bool deallocateAll()
        {
            enter(this);
            scope (exit)
                leave(this);
            return !refusesReset(this) && down!((ref p) => p.deallocateAll())(parent_);
        }

    static if (hasOwns!A)
        /// Whether the parent owns the extent.
        Ternary owns(P p)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref a) => a.owns(p.extent))(parent_);
        }

    static if (hasIsLive!A)
        /// Whether the extent is live in the parent.
        bool isLive(P p)
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref a) => a.isLive(p.extent))(parent_);
        }

    static if (hasFreesInAnyOrder!A)
        /// As the parent.
        bool freesInAnyOrder()
        {
            enter(this);
            scope (exit)
                leave(this);
            return true;
        }

    static if (hasEmpty!A)
        /// Whether nothing is allocated.
        Ternary empty()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.empty())(parent_);
        }

    static if (hasAvailable!A)
        /// The parent's free units.
        ulong available()
        {
            enter(this);
            scope (exit)
                leave(this);
            return down!((ref p) => p.available())(parent_);
        }

    static if (hasRetirementMark!A)
        /// The parent's: who retires into it.
        ref RetirementMark retirementMark() return => allocatorAt(parent_).retirementMark;

    static if (abandons)
        // `abandonAll`'s, for an entry its queue has dropped: `p`'s extent
        // stays allocated, and its object loses its host-side state.
        package void abandon(P p)
        {
            enter(this);
            scope (exit)
                leave(this);
            space_.abandon(p.handle);
        }

private:
    static if (restoresWhole)
        A checkpoint() => parent_;
    else
    {
        static struct NoCheckpoint
        {
        }

        NoCheckpoint checkpoint() => NoCheckpoint.init;
    }

    void rollback(Before)(E e, ref Before before)
    {
        static if (restoresWhole)
            parent_ = before;
        else if (!down!((ref p) => p.deallocate(e))(parent_))
            assert(0, "Bound: the parent refused to take back the extent it just handed out");
    }
}

// What `allocate` takes from `b`'s parent, placed.
private auto placing(alias allocate, B)(ref B b)
{
    enter(b);
    scope (exit)
        leave(b);
    auto before = b.checkpoint();
    auto e = down!allocate(b.parent_);
    return make!((ref s) => s.place(e))(b, e, before);
}

// `place`'s object at `e`, or `e` back where it came from.
private auto make(alias place, B, E, Before)(ref B b, E e, ref Before before)
{
    // No extent, no object: `place` must not run (a texture created at
    // offset 0, over memory that may be in use, then leaked).
    if (!e)
        return B.P.init;
    // A `place` that throws is a failed placement too (RAL5).
    scope (failure)
        b.rollback(e, before);
    auto h = place(b.space_);
    if (!h)
    {
        b.rollback(e, before);
        return B.P.init;
    }
    return B.P(e, h);
}

///
@("bound.gpuHeapPointers")
@system pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.offset_heap : OffsetHeap;

    // A stand-in for a CPU-visible GPU heap: a GPU address and a mapping.
    static struct GpuHeapSpace
    {
        ulong gpuBase;
        ubyte* cpuBase;

        static struct Range
        {
            ulong gpu;
            ubyte* cpu;
            bool opCast(T : bool)() const => gpu != 0;
        }

        Range place(Extent!Bytes e) pure nothrow @nogc => Range(gpuBase + e.offset, cpuBase + e.offset);
    }

    ubyte[4096] mapping;
    auto heap = Bound!(OffsetHeap!Bytes, GpuHeapSpace)(OffsetHeap!Bytes(0, mapping.length, 16, 16),
        GpuHeapSpace(0x1_0000_0000, mapping.ptr));
    auto a = heap.allocate(64), b = heap.allocate(64);
    assert(b.handle.gpu == 0x1_0000_0000 + 64 && b.handle.cpu == mapping.ptr + 64);
    assert(heap.deallocate(a) && !heap.deallocate(a) && heap.deallocate(b));
    static assert(hasPrimitiveIn!(typeof(heap), "deallocateAll")); // no `release`: safe to drop all
}

///
@("bound.texturesByRequirements")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bitmap : BitmapBlocks;

    // A stand-in for a texture heap: `requirements` asks the device what a
    // texture needs, `place` creates it, `release` destroys it.
    static struct TextureSpace
    {
        static struct Desc
        {
            uint width, height;
        }

        alias Handle = uint;
        uint created, destroyed;

        Requirements requirements(Desc d) => Requirements(ulong(d.width) * d.height * 4, 64 << 10);
        uint place(Extent!Bytes e, Desc d)
        {
            ++created;
            return cast(uint)(e.offset >> 16) + 1;
        }
        void release(uint texture, Extent!Bytes e)
        {
            ++destroyed;
        }
    }

    auto textures = Bound!(BitmapBlocks!(4 << 10), TextureSpace)(BitmapBlocks!(4 << 10)(0, 16 << 20),
        TextureSpace());
    const a = textures.allocate(TextureSpace.Desc(16, 16)); // 1 KiB, 64 KiB aligned
    const b = textures.allocate(TextureSpace.Desc(16, 16));
    assert(a.extent.offset == 0 && b.extent.offset == 64 << 10);
    assert(textures.deallocate(a) && textures.placer.destroyed == 1);
    assert(!textures.deallocate(a) && textures.placer.destroyed == 1); // refused: released once
    // `release` exists, so there is no `deallocateAll` to leak handles with.
    static assert(!__traits(hasMember, typeof(textures), "deallocateAll"));
    // No `place(Extent)`: textures come only from descriptions.
    static assert(!__traits(compiles, textures.allocate(ulong(64))));
}

@("bound.voidSpaceIsTheParent")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    static assert(is(Bound!(BumpRange!Bytes, void) == BumpRange!Bytes));
}

@("bound.exhaustedParentPlacesNothing")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    // A space that counts its placements: none may happen without an extent.
    static struct CountingSpace
    {
        static struct Desc
        {
            ulong bytes;
        }

        alias Handle = uint;
        uint placed, released;

        Requirements requirements(Desc d) => Requirements(d.bytes, 16);
        uint place(Extent!Bytes e) { ++placed; return 1; }
        uint place(Extent!Bytes e, Desc d) { ++placed; return 1; }
        void release(uint h, Extent!Bytes e) { ++released; }
    }

    auto b = Bound!(BumpRange!(Bytes, 16), CountingSpace)(BumpRange!(Bytes, 16)(0, 64), CountingSpace());
    assert(b.allocate(CountingSpace.Desc(64)));
    assert(b.placer.placed == 1);
    // The parent is exhausted: each path fails before `place`.
    assert(!b.allocate(CountingSpace.Desc(16)));
    assert(!b.allocate(ulong(16)));
    assert(!b.alignedAllocate(16, 64));
    assert(!b.allocate(CountingSpace.Desc(1UL << 40)));
    assert(b.placer.placed == 1 && b.placer.released == 0);
}

@("bound.failedPlacementAcquiresNothing")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    // The placement of an aligned request fails, and the rollback returns its
    // padding too: 31 units are free, as before the request.
    static struct Space
    {
        uint place(Extent!Bytes e) => e.offset == 0 ? 1 : 0;
    }

    auto b = Bound!(BumpRange!Bytes, Space)(BumpRange!Bytes(0, 32), Space());
    auto x = b.allocate(1);
    auto y = b.alignedAllocate(1, 16);
    assert(x && !y);
    assert(b.available == 31);
    assert(b.deallocate(x) && b.available == 32);
}

@("bound.failedPlacementKeepsEarlierUndo")
@safe pure nothrow @nogc
unittest
{
    import sparkles.range_alloc.bump : BumpRange;

    // A failed placement must not cost `y`'s undo state: the same sequence
    // with and without it ends the same.
    static struct Space
    {
        uint place(Extent!Bytes e) => e.offset < 17 ? 1 : 0;
    }

    foreach (withFailure; [false, true])
    {
        auto b = Bound!(BumpRange!Bytes, Space)(BumpRange!Bytes(0, 32), Space());
        auto x = b.allocate(1);
        auto y = b.alignedAllocate(1, 16);
        assert(x && y);
        if (withFailure)
            assert(!b.allocate(1));
        assert(b.deallocate(y) && b.available == 31);
    }
}

@("bound.onlyAParentWithoutIndirectionsIsCopied")
@safe pure nothrow @nogc
unittest
{
    static struct Space
    {
        uint place(Extent!Bytes e) => 0;
    }

    // State behind an indirection, which a copy would not restore: as a
    // pointer, an array, and at a depth.
    static struct Behind(T)
    {
        enum ulong alignment = 1;
        T books;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
    }

    static struct Deep
    {
        int[2][1] plain;
        ulong[][2] slices;
    }

    static assert(!__traits(compiles, Bound!(Behind!(int*), Space)));
    static assert(!__traits(compiles, Bound!(Behind!Deep, Space)));
    static assert(!__traits(compiles, Bound!(Behind!(int delegate()), Space)));
    static assert(__traits(compiles, Bound!(Behind!(int[2]), Space)));
}
