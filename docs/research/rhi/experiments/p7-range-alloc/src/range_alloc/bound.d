/**
`Bound`: the impure layer that turns an extent into something a device uses.

Everything below `Bound` computes with numbers. `Bound!(A, Space)` asks `A`
for an extent and asks `Space` to make it concrete: a `GpuHeap` makes a GPU
address and a CPU pointer of it, a `TextureHeap` places a texture at its
offset, a descriptor heap names the slot. The algorithms stay ignorant of the
RHI; the RHI never sees an allocator.

`Space` is a hook (DbI guidelines §5). It needs `place(Extent)` or a `Handle`
type (a space that only makes described objects, such as textures); the
rest is optional:

$(TABLE
$(TR $(TH Member) $(TH Effect))
$(TR $(TD `Handle place(Extent e)`) $(TD Defines `allocate(n)`. The handle for `e`; a handle that converts to `false` is a failure, and `e` is returned at once: the parent must undo its last allocation whole (`BumpRange` restores its top, padding included) for the failure to acquire nothing.))
$(TR $(TD `alias Handle`) $(TD The handle type, when there is no `place(Extent)`.))
$(TR $(TD `Requirements requirements(Desc d)`) $(TD Defines `allocate(Desc)`: the size and alignment `d` needs, then `place(e, d)`.))
$(TR $(TD `Handle place(Extent e, Desc d)`) $(TD With `requirements`: makes the object `d` describes at `e`.))
$(TR $(TD `void release(Handle h, Extent e)`) $(TD Destroys the object (the texture) once the parent has taken `e` back, in the same `deallocate`, before anything can allocate `e` again; not at all when the parent refuses `e`. A parent must not destroy the memory behind `e` inside its `deallocate` (`AllocatorList` defers dropping a space to its next operation). Its presence removes `deallocateAll`: handles cannot be released without being tracked.))
)

A handle is a plain value (`isPlainValue`): a texture id, a slot number, a
pointer. It has no destructor, postblit, copy constructor or assignment
operator, because a `Retiring` over a binding queues handles as bytes in
host memory; releasing what a handle names is the explicit `release` hook,
never a destructor. A `Retiring` over a binding whose space makes other
handles does not compile.

`Bound!(A, void)` is `A` (the `void` baseline): extents in, extents out.
*/
module range_alloc.bound;

import std.traits : hasIndirections;

import range_alloc.extent;
import range_alloc.forward;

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

/// `A`'s extents, made concrete by `Space`.
struct Bound(A, Space)
if (isRangeAllocator!A)
{
    alias E = ExtentOf!A;

    A parent; ///

    static if (is(Space == void))
    {
        /// The baseline: everything is `A`'s.
        auto alignment() => parent.alignment;
        /// ditto
        E allocate(ulong n) => parent.allocate(n);
        mixin ForwardPrimitives!"parent";
    }
    else
    {
        private enum placesExtents = __traits(compiles, (ref Space s) { auto h = s.place(E.init); });
        static assert(placesExtents || __traits(hasMember, Space, "Handle"),
            "Bound: `" ~ Space.stringof ~ "` must define `place(" ~ E.stringof ~ ")` or `alias Handle`");

        Space space; ///

        /// What `place` returns.
        static if (__traits(hasMember, Space, "Handle"))
            alias Handle = Space.Handle;
        else
            alias Handle = typeof((*cast(Space*) null).place(E.init));
        /// The currency.
        alias P = Placed!(E, Handle);
        /// ditto
        alias Currency = P;

        /*
        How a failed placement is undone (RAL5, RAL11). A parent made of plain
        values (`BumpRange`, a `FrameRing` over a plain clock, a
        `StatsCollector` of either) is copied before the allocation and
        restored from the copy, which leaves it exactly as it was, the undo
        state of its earlier allocations included. Any other parent takes the
        extent back through `deallocate`, which must succeed: its free units
        and live extents are restored, not necessarily the order of its free
        lists. A parent that can do neither cannot be bound.
        */
        private enum bool restoresWhole = __traits(isCopyable, A) && !hasIndirections!A;
        static assert(restoresWhole || hasDeallocate!A,
            "Bound: `" ~ A.stringof ~ "` cannot undo a failed placement: it is neither plain values "
            ~ "(restored from a copy) nor has `deallocate`");

        ///
        auto alignment() => parent.alignment;

        static if (placesExtents)
        {
            /// `n` units, placed; `P.init` on failure, the parent as before.
            P allocate(ulong n)
            {
                auto before = checkpoint();
                return make(parent.allocate(n), before);
            }

            static if (hasAlignedAllocate!A)
                /// ditto, at a multiple of `a`.
                P alignedAllocate(ulong n, ulong a)
                {
                    auto before = checkpoint();
                    return make(parent.alignedAllocate(n, a), before);
                }
        }

        /// The object `d` describes, at an extent that meets its requirements.
        P allocate(Desc)(auto ref Desc d)
        if (!is(Desc : ulong) && __traits(compiles, (ref Space s) {
            Requirements r = s.requirements(d);
            auto h = s.place(E.init, d);
        }))
        {
            const r = space.requirements(d);
            if (r.size == 0)
                return P.init;
            auto before = checkpoint();
            static if (hasAlignedAllocate!A)
                auto e = parent.alignedAllocate(r.size, r.alignment);
            else
                auto e = r.alignment <= parent.alignment ? parent.allocate(r.size) : E.init;
            // No extent, no object: `place` must not run (a texture created
            // at offset 0, over memory that may be in use, then leaked).
            if (!e)
                return P.init;
            // A `place` that throws is a failed placement too (RAL5).
            scope (failure)
                rollback(e, before);
            auto h = space.place(e, d);
            if (!h)
            {
                rollback(e, before);
                return P.init;
            }
            return P(e, h);
        }

        static if (hasDeallocate!A)
            /**
            Returns the extent, then releases the handle (when `Space`
            releases), in one call: no allocation runs between the two, so
            the extent is handed out again only after the object is gone.
            When the parent refuses the extent (`BumpRange` takes only its
            newest), nothing is released and `p` is still the caller's, whole:
            a retry releases it once.
            */
            bool deallocate(P p)
            {
                if (!p)
                    return true;
                if (!parent.deallocate(p.extent))
                    return false;
                static if (__traits(hasMember, Space, "release"))
                    space.release(p.handle, p.extent);
                return true;
            }

        static if (hasOwns!A)
            ///
            Ternary owns(P p) => parent.owns(p.extent);

        static if (hasDeallocateAll!A && !__traits(hasMember, Space, "release"))
            ///
            bool deallocateAll() => parent.deallocateAll();

        static if (hasEmpty!A)
            ///
            Ternary empty() => parent.empty();

        static if (hasAvailable!A)
            ///
            ulong available() => parent.available();

    private:
        static if (restoresWhole)
        {
            A checkpoint() => parent;

            void rollback(E e, ref A before)
            {
                parent = before;
            }
        }
        else
        {
            static struct NoCheckpoint
            {
            }

            NoCheckpoint checkpoint() => NoCheckpoint.init;

            void rollback(E e, NoCheckpoint)
            {
                if (!parent.deallocate(e))
                    assert(0, "Bound: the parent refused to take back the extent it just handed out");
            }
        }

        static if (placesExtents)
            P make(Before)(E e, ref Before before)
            {
                if (!e)
                    return P.init;
                // A `place` that throws is a failed placement too (RAL5).
                scope (failure)
                    rollback(e, before);
                auto h = space.place(e);
                if (!h)
                {
                    rollback(e, before);
                    return P.init;
                }
                return P(e, h);
            }
    }
}

///
@("bound.gpuHeapPointers")
@system pure nothrow @nogc
unittest
{
    import range_alloc.offset_heap : OffsetHeap;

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
    Bound!(OffsetHeap!Bytes, GpuHeapSpace) heap;
    heap.parent = OffsetHeap!Bytes(0, mapping.length, 16, 16);
    heap.space = GpuHeapSpace(0x1_0000_0000, mapping.ptr);
    auto a = heap.allocate(64), b = heap.allocate(64);
    assert(b.handle.gpu == 0x1_0000_0000 + 64 && b.handle.cpu == mapping.ptr + 64);
    assert(heap.deallocate(a) && heap.deallocate(b));
    static assert(__traits(hasMember, typeof(heap), "deallocateAll")); // no `release`: safe to drop all
}

///
@("bound.texturesByRequirements")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bitmap : BitmapBlocks;

    // A stand-in for a texture heap: `requirements` is
    // `getTextureSizeAlign`, `place` is `createTexture`, `release` is
    // `destroyTexture`.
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

    Bound!(BitmapBlocks!(4 << 10), TextureSpace) textures;
    textures.parent = BitmapBlocks!(4 << 10)(0, 16 << 20);
    const a = textures.allocate(TextureSpace.Desc(16, 16)); // 1 KiB, 64 KiB aligned
    const b = textures.allocate(TextureSpace.Desc(16, 16));
    assert(a.extent.offset == 0 && b.extent.offset == 64 << 10);
    assert(textures.deallocate(a) && textures.space.destroyed == 1);
    // `release` exists, so there is no `deallocateAll` to leak handles with.
    static assert(hasDeallocateAll!(typeof(textures.parent)));
    static assert(!__traits(hasMember, typeof(textures), "deallocateAll"));
    // No `place(Extent)`: textures come only from descriptions.
    static assert(!__traits(compiles, textures.allocate(ulong(64))));
}

@("bound.voidSpaceIsTheParent")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    alias Baseline = Bound!(BumpRange!Bytes, void);
    static assert(isRangeAllocator!Baseline);
    static foreach (name; optionalPrimitives)
        static assert(hasPrimitive!(Baseline, name) == hasPrimitive!(BumpRange!Bytes, name), name);
    Baseline a;
    a.parent = BumpRange!Bytes(0, 100);
    assert(a.allocate(10) == Extent!Bytes(0, 10));
}

@("bound.exhaustedParentPlacesNothing")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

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

    Bound!(BumpRange!(Bytes, 16), CountingSpace) b;
    b.parent = BumpRange!(Bytes, 16)(0, 64);
    assert(b.allocate(CountingSpace.Desc(64)));
    assert(b.space.placed == 1);
    // The parent is exhausted: each path fails before `place`.
    assert(!b.allocate(CountingSpace.Desc(16)));
    assert(!b.allocate(ulong(16)));
    assert(!b.alignedAllocate(16, 64));
    assert(!b.allocate(CountingSpace.Desc(1UL << 40)));
    assert(b.space.placed == 1 && b.space.released == 0);
}

@("bound.failedPlacementAcquiresNothing")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;

    // The review's sequence: the placement of an aligned request fails, and
    // the rollback must return its padding too (RAL5), so that `x` is still
    // the newest extent and 31 units are free, as before the request.
    static struct Space
    {
        uint place(Extent!Bytes e) => e.offset == 0 ? 1 : 0;
    }

    Bound!(BumpRange!Bytes, Space) b;
    b.parent = BumpRange!Bytes(0, 32);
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
    import range_alloc.bump : BumpRange;

    // Round 4's sequence: a failed `z` must not cost `y`'s undo state. The
    // same sequence with and without the failed placement ends the same.
    static struct Space
    {
        uint place(Extent!Bytes e) => e.offset < 17 ? 1 : 0;
    }

    foreach (withFailure; [false, true])
    {
        Bound!(BumpRange!Bytes, Space) b;
        b.parent = BumpRange!Bytes(0, 32);
        auto x = b.allocate(1);
        auto y = b.alignedAllocate(1, 16);
        assert(x && y);
        if (withFailure)
            assert(!b.allocate(1));
        assert(b.deallocate(y) && b.available == 31);
        assert(b.deallocate(x) && b.available == 32);
    }
}

@("bound.failedPlacementOverFrameRing")
@safe pure nothrow @nogc
unittest
{
    import range_alloc.bump : BumpRange;
    import range_alloc.frame_ring : FrameRing;

    // A `FrameRing` has no `deallocate`: its arenas are plain values, so a
    // failed placement is undone by restoring the ring whole.
    static struct Clock
    {
        ulong completed() const => 0;
    }

    static struct Space
    {
        uint place(Extent!Bytes e) => e.offset < 17 ? 1 : 0;
    }

    Bound!(FrameRing!(BumpRange!Bytes, 1, Clock), Space) f;
    f.parent.arenas[0] = BumpRange!Bytes(0, 32);
    assert(f.parent.begin());
    assert(f.allocate(17));
    assert(!f.allocate(1));
    assert(f.available == 15);

    // A parent that can neither be copied whole nor take an extent back
    // cannot be bound.
    static struct OneWay
    {
        enum ulong alignment = 1;
        int* books; // an indirection: no whole copy
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
    }

    static assert(!__traits(compiles, Bound!(OneWay, Space).init));
}
