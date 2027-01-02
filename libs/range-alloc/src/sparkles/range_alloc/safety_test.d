/**
What `@safe` code can reach of an allocator's bookkeeping (RAL4): nothing.

A walk over the types of every building block and combinator first: whatever
`.tupleof` reaches from `@safe` code is a value it cannot follow into the
books. Then the sequences that must not compile, each beside a control that
does as `@system`, and the rules on what may be an element, a handle or a host.

These hold for an lvalue that is a variable or a parameter. DMD 2.115 and LDC
1.43 miss the check on a `@system` field reached through the `.tupleof` of a
call that returns by `ref` (`id(a).tupleof[1] = 0`): that is the compilers' to
close, no declaration here can.
*/
module sparkles.range_alloc.safety_test;

import std.experimental.allocator.gc_allocator : GCAllocator;
import std.experimental.allocator.mallocator : Mallocator;
import std.meta : AliasSeq;

import sparkles.range_alloc;
import sparkles.range_alloc.host;
import sparkles.range_alloc.point_map : PointMap;
import sparkles.range_alloc.retiring_model_test : TestClock;

private struct HeapFactory
{
    bool create(uint index, ulong base, ulong atLeast, ref TlsfHeap!Bytes space) @safe pure nothrow @nogc
    {
        space = TlsfHeap!Bytes(base, 1 << 20, 16, 16);
        return true;
    }
}

private struct Bare
{
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => 1;
}

private alias PagedHeap = TlsfHeap!(Bytes, Mallocator, 3, 12);
private alias List = AllocatorList!(TlsfHeap!Bytes, HeapFactory);
private alias Queue = Retiring!(BitmapBlocks!(1, Slots), TestClock);

private alias Everything = AliasSeq!(BumpRange!Bytes, BitmapBlocks!256, OffsetHeap!Bytes, TlsfHeap!Bytes, PagedHeap,
    StatsCollector!(OffsetHeap!Bytes), Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes),
    FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes), List, Queue, FrameRing!(BumpRange!Bytes, 3, TestClock),
    Bound!(OffsetHeap!Bytes, Bare));

// Whether field `i` of `T` is `@system`: `@safe` code cannot take its address.
private enum bool isSystemField(T, size_t i) = !__traits(compiles, () @safe {
    T* t;
    auto p = &(*t).tupleof[i];
});

// Whether no field `@safe` code reaches in a `T` by value is a pointer, a
// slice or a class reference to anything.
private template opaque(T)
{
    static if (is(T == U[n], U, size_t n))
        enum opaque = .opaque!U;
    else static if (is(T == struct))
        enum opaque = () {
            bool all = true;
            static foreach (i, F; typeof(T.tupleof))
                all = all && (isSystemField!(T, i) || .opaque!F);
            return all;
        }();
    else
        enum opaque = !is(T == U*, U) && !is(T == U[], U) && !is(T == class);
}

private enum bool isBook(F) = is(F == HostArray!E, E) || is(F == MaskedArray!E, E);

@("safety.tupleofReachesNoBook")
@safe
unittest
{
    static foreach (A; AliasSeq!(Everything, MaskedArray!uint, HostArray!ulong, MaskedView!uint, PointMap,
        RetirementMark))
    {
        static assert(opaque!A, A.stringof);
        static foreach (i, F; typeof(A.tupleof))
            static if (isBook!F)
                static assert(isSystemField!(A, i), A.stringof ~ "." ~ __traits(identifier, A.tupleof[i]));
    }
}

@("safety.sequencesThatDoNotCompile")
@safe
unittest
{
    // A copied pointer read after its book is disposed.
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        auto copied = a.tupleof[0];
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(Mallocator.instance, 8);
        auto copied = a.tupleof[0];
    }));
    // A length, a mask or a paged heap's leaf the heap would trust.
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        a.tupleof[1] = size_t.max;
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(Mallocator.instance, 8);
        a.tupleof[1] = size_t.max;
    }));
    static assert(!__traits(compiles, () @safe {
        auto heap = PagedHeap(0, 1 << 20, 16);
        static foreach (i, F; typeof(heap.tupleof))
            static if (is(F == MaskedArray!(void*)))
                heap.tupleof[i][0] = null;
    }));
    // A view made, or aimed, by hand.
    static assert(!__traits(compiles, () @safe {
        uint x;
        MaskedView!uint v;
        v.tupleof[0] = &x;
    }));
    static assert(!__traits(compiles, () @safe {
        MaskedView!uint v;
        v.tupleof[1] = 15;
    }));
    // The marks' counts and pointers, which the refusals rest on.
    static assert(!__traits(compiles, (ref RetirementMark mark) @safe { mark.tupleof[1] = 0; }));
    static assert(__traits(compiles, (ref RetirementMark mark) @system { mark.tupleof[1] = 0; }));
    // The parent under a binding or a queue: an extent returned to it directly
    // leaves an object behind, or no point.
    static assert(!__traits(compiles, (ref Queue q) @safe { q.parent.deallocateAll(); }));
    static assert(!__traits(compiles, (ref Bound!(OffsetHeap!Bytes, Bare) b) @safe { b.parent.deallocateAll(); }));

    // The same as `@system`: what refuses them above is `@safe`, not a typo.
    static assert(__traits(compiles, () @system {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        auto copied = a.tupleof[0];
        a.tupleof[1] = size_t.max;
    }));
    static assert(__traits(compiles, () @system {
        auto heap = PagedHeap(0, 1 << 20, 16);
        static foreach (i, F; typeof(heap.tupleof))
            static if (is(F == MaskedArray!(void*)))
                heap.tupleof[i][0] = null;
    }));
    static assert(__traits(compiles, () @system {
        uint x;
        MaskedView!uint v;
        v.tupleof[0] = &x;
        v.tupleof[1] = 15;
    }));
    static assert(__traits(compiles, (ref Queue q) @system { q.parent.deallocateAll(); }));
}

// ── every `@trusted` member rests on `@system` fields ───────────────────────

// Whether `T` has a member function marked `@trusted`. Generated members
// aside: the compiler marks the `opAssign` of a struct with a destructor.
private enum bool hasTrustedMember(T) = () {
    bool found;
    static foreach (name; __traits(allMembers, T))
        static if (!(name.length > 2 && name[0 .. 2] == "__") && name != "opAssign"
            && __traits(compiles, __traits(getOverloads, T, name)))
            static foreach (f; __traits(getOverloads, T, name))
                static if (is(typeof(f) == function))
                    static foreach (attr; __traits(getFunctionAttributes, f))
                        static if (attr == "@trusted")
                            found = true;
    return found;
}();

@("safety.trustedMembersRestOnSystemFields")
@safe
unittest
{
    // The owners trust that storage and length agree, so every field of
    // theirs is `@system`; so is every field of a mark the walk follows.
    static foreach (T; AliasSeq!(HostArray!ulong, MaskedArray!uint, MaskedView!uint, RetirementMark))
    {
        static assert(hasTrustedMember!T, T.stringof);
        static foreach (i; 0 .. T.tupleof.length)
            static assert(isSystemField!(T, i), T.stringof ~ "." ~ __traits(identifier, T.tupleof[i]));
    }
    // These reach their books through `@trusted` accessors that check or mask
    // every index, so the books alone are `@system` (above). A type that joins
    // them must be audited the same way; no other has a `@trusted` member.
    alias Audited = AliasSeq!(BitmapBlocks!256, OffsetHeap!Bytes, TlsfHeap!Bytes, PagedHeap, Queue, PointMap);
    static foreach (T; Audited)
        static assert(hasTrustedMember!T, T.stringof);
    static foreach (T; AliasSeq!(Extent!Bytes, BumpRange!Bytes, StatsCollector!(OffsetHeap!Bytes), List,
        Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes), FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes),
        FrameRing!(BumpRange!Bytes, 3, TestClock), FrameRing!(BitmapBlocks!16*, 3, TestClock),
        Bound!(OffsetHeap!Bytes, Bare), Placed!(Extent!Bytes, uint), Requirements, Stats, BusyMark))
        static assert(!hasTrustedMember!T, T.stringof ~ " has a `@trusted` member: audit what it relies on");
}

// ── books and their host ────────────────────────────────────────────────────

/// A stateful host: a separate instance per allocator.
private struct Counted
{
    enum uint alignment = 16;
    size_t made;
    void[] allocate(size_t n) @trusted pure nothrow @nogc
    {
        ++made;
        return Mallocator.instance.allocate(n);
    }
    bool deallocate(void[] b) @trusted pure nothrow @nogc => Mallocator.instance.deallocate(b); // its own blocks only
}

@("safety.booksStayWithTheirHost")
@safe
unittest
{
    alias Blocks = BitmapBlocks!(16, Bytes, Counted);
    alias Heap = TlsfHeap!(Bytes, Counted);

    // Disposed or grown through another allocator.
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(GCAllocator.instance, 4);
        hostDispose(Mallocator.instance, a);
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(GCAllocator.instance, 4);
        hostGrow(Mallocator.instance, a, 8);
    }));
    // The host swapped, or read, after the books were made from it.
    static assert(!__traits(compiles, () @safe {
        auto b = Blocks(Counted(), 0, 1024);
        b.host = Counted();
    }));
    static assert(!__traits(compiles, () @safe {
        auto b = Heap(Counted(), 0, 1024, 8, 16);
        auto copy = b.host;
    }));
    // A book swapped with another allocator's, or replaced.
    static assert(!__traits(compiles, () @safe {
        import std.algorithm.mutation : swap;

        auto x = Heap(Counted(), 0, 1024, 8, 16), y = Heap(Counted(), 0, 1024, 8, 16);
        static foreach (i, F; typeof(x.tupleof))
            static if (isBook!F)
                swap(x.tupleof[i], y.tupleof[i]);
    }));
    static assert(!__traits(compiles, () @safe {
        auto b = Blocks(Counted(), 0, 1024);
        static foreach (i, F; typeof(b.tupleof))
            static if (is(F == HostArray!ulong))
                b.tupleof[i] = hostMakeArray!ulong(GCAllocator.instance, 4);
    }));

    static assert(__traits(compiles, () @system {
        auto b = Blocks(Counted(), 0, 1024);
        b.host = Counted();
        static foreach (i, F; typeof(b.tupleof))
            static if (is(F == HostArray!ulong))
                b.tupleof[i] = hostMakeArray!ulong(GCAllocator.instance, 4);
    }));
    auto b = Blocks(Counted(), 0, 1024);
    assert(b.allocate(16) && b.available == 1008);
}

// Which host made each block, so that a free through another is caught.
private struct Ledger
{
    void*[64] blocks;
    int[64] owners;
    int mismatches, live;

    void note(void* p, int owner)
    {
        foreach (i, ref b; blocks)
            if (b is null)
            {
                b = p;
                owners[i] = owner;
                ++live;
                return;
            }
        assert(0, "Ledger full");
    }

    void check(void* p, int owner)
    {
        foreach (i, ref b; blocks)
            if (b is p)
            {
                mismatches += owners[i] != owner;
                b = null;
                --live;
                return;
            }
        ++mismatches;
    }
}

/// An identified host that can be told to throw.
private struct LedgerHost
{
    enum uint alignment = 16;
    Ledger* ledger;
    int id;
    int throwAfter = int.max; // allocations before it throws

    void[] allocate(size_t n) @trusted
    {
        if (throwAfter-- <= 0)
            throw new Exception("out of memory");
        auto b = Mallocator.instance.allocate(n);
        ledger.note(b.ptr, id);
        return b;
    }

    bool deallocate(void[] b) @system
    {
        ledger.check(b.ptr, id);
        return Mallocator.instance.deallocate(b);
    }
}

@("safety.aHostThatThrowsMidway")
@system
unittest
{
    // What was made before the throw is the same host's, and goes back to it;
    // so do the books of an allocator another is assigned over.
    static foreach (A; AliasSeq!(BitmapBlocks!(16, Bytes, LedgerHost), OffsetHeap!(Bytes, LedgerHost),
        TlsfHeap!(Bytes, LedgerHost), TlsfHeap!(Bytes, LedgerHost, 3, 4)))
    {{
        enum heap = !is(A == BitmapBlocks!(16, Bytes, LedgerHost));
        Ledger ledger;
        A make(int id, int throwAfter)
        {
            static if (heap)
                return A(LedgerHost(&ledger, id, throwAfter), 0, 1 << 16, 8, 16);
            else
                return A(LedgerHost(&ledger, id, throwAfter), 0, 1 << 16);
        }

        foreach (after; 0 .. 6)
        {
            try
            {
                auto a = make(1, after);
                a.allocate(64);
                a.allocate(40_000); // a paged table makes leaves
            }
            catch (Exception)
            {
            }
            assert(ledger.mismatches == 0 && ledger.live == 0, A.stringof);
        }
        {
            auto a = make(2, int.max);
            assert(a.allocate(64));
            a = make(3, int.max);
            assert(a.allocate(64).offset == 0);
        }
        assert(ledger.mismatches == 0 && ledger.live == 0, A.stringof);
    }}
}

@("safety.noHostMemoryIsAFailure")
@system
unittest
{
    // A paged heap's host refuses a leaf: the request fails and changes
    // nothing (RAL5, RAL15).
    static struct Limited
    {
        enum uint alignment = 16;
        int left;
        void[] allocate(size_t n) => left-- > 0 ? Mallocator.instance.allocate(n) : null;
        bool deallocate(void[] b) => Mallocator.instance.deallocate(b);
    }

    alias Heap = TlsfHeap!(Slots, Limited, 3, 4);
    bool refused;
    foreach (blocks; 4 .. 10) // the pool, the table, and the first and last leaf
    {
        auto heap = Heap(Limited(blocks), 0, 1024, 16);
        foreach (k; 0 .. 12)
        {
            const before = heap.available;
            if (const e = heap.allocate(60))
                assert(heap.isLive(e) && heap.available == before - 60);
            else
            {
                refused = true;
                assert(heap.available == before);
            }
        }
    }
    assert(refused);
}

// ── plain values ────────────────────────────────────────────────────────────

private struct Destructed
{
    int* p;
    bool opCast(T : bool)() const @safe => p !is null;
    ~this() @safe
    {
    }
}

private struct Copied
{
    int x;
    this(this) @safe
    {
    }
}

private struct Assigned
{
    int x;
    void opAssign(Assigned other) @safe
    {
    }
}

private struct DestructedSpace
{
    Destructed place(Extent!Bytes e) @safe => Destructed(null);
}

private struct DestructedHost
{
    enum uint alignment = 16;
    int* state;
    void[] allocate(size_t n) @safe => null;
    bool deallocate(void[] b) @safe => true;
    ~this() @safe
    {
    }
}

private struct FailingRelease
{
    uint place(Extent!Bytes e) @safe => 1;
    void release(uint h, Extent!Bytes e) @safe
    {
        throw new Exception("release failed");
    }
}

private struct FailingAbandon
{
    uint place(Extent!Bytes e) @safe => 1;
    void abandon(uint h) @safe
    {
        throw new Exception("abandon failed");
    }
}

@("safety.onlyPlainValues")
@safe
unittest
{
    static foreach (T; AliasSeq!(Destructed, Copied, Assigned))
    {
        static assert(!isPlainValue!T, T.stringof);
        static assert(!__traits(compiles, HostArray!T.init), T.stringof);
        static assert(!__traits(compiles, MaskedArray!T.init), T.stringof);
        static assert(!__traits(compiles, hostMake!T(Mallocator.instance, 4)), T.stringof);
    }
    static assert(!__traits(compiles, Bound!(OffsetHeap!Bytes, DestructedSpace).init));
    static assert(!__traits(compiles, BitmapBlocks!(16, Bytes, DestructedHost).init));
    // Nor a hook that runs once its extent is gone, and can fail (RAL18).
    static assert(!__traits(compiles, Bound!(OffsetHeap!Bytes, FailingRelease).init));
    static assert(!__traits(compiles, Bound!(OffsetHeap!Bytes, FailingAbandon).init));
    static assert(__traits(compiles, Bound!(OffsetHeap!Bytes, Bare).init));
}

@("safety.aPlacementThatThrows")
@safe
unittest
{
    // A `place` that throws is a failed request (RAL5): the parent is as it
    // was, restored from a copy or given the extent back.
    static struct Throwing
    {
        int at;
        uint place(Extent!Bytes e) @safe
        {
            if (at-- == 0)
                throw new Exception("place failed");
            return 1;
        }
    }

    static void check(P)(P parent)
    {
        import core.lifetime : move;

        auto b = Bound!(P, Throwing)(move(parent), Throwing(1));
        auto a = b.allocate(64);
        const left = b.available;
        bool thrown;
        try
            b.allocate(64);
        catch (Exception)
            thrown = true;
        assert(thrown && b.available == left);
        // And the binding still works: no call is thought to be running.
        assert(b.allocate(64).extent == Extent!Bytes(64, 64));
    }

    check(BumpRange!Bytes(0, 4096));
    check(OffsetHeap!Bytes(0, 4096, 16, 16));
    check(TlsfHeap!Bytes(0, 4096, 16, 16));
}

// ── RAL4's attributes ───────────────────────────────────────────────────────

@("safety.buildingBlocksAndCombinatorsArePure")
@safe pure nothrow @nogc
unittest
{
    // Every primitive of each, called from here.
    static void use(A)(ref A a) @safe pure nothrow @nogc
    {
        alias E = ExtentOf!A;
        auto e = a.allocate(16);
        static if (hasAlignedAllocate!A)
            auto f = a.alignedAllocate(16, 32);
        static if (hasExpand!A)
            a.expand(e, 16);
        static if (hasOwns!A)
            assert(a.owns(e) == Ternary.yes);
        static if (hasIsLive!A)
            assert(a.isLive(e));
        static if (hasGoodAllocSize!A)
            assert(a.goodAllocSize(16) >= 16);
        static if (hasEmpty!A)
            assert(a.empty == Ternary.no);
        static if (hasAvailable!A)
            assert(a.available > 0);
        static if (hasSpace!A)
            assert(a.space.contains(e));
        static if (hasDeallocate!A)
            a.deallocate(e);
        static if (hasDeallocateAll!A)
            assert(a.deallocateAll());
        static if (hasAllocateAll!A)
            assert(a.allocateAll());
        assert(a.alignment >= 1);
        static if (hasBusyMark!A)
            assert(!a.busyMark.busy);
        static if (hasRetirementMark!A)
            assert(!a.retirementMark.refusesReset);
    }

    auto bump = BumpRange!Bytes(0, 4096);
    use(bump);
    auto bitmap = BitmapBlocks!16(0, 4096);
    use(bitmap);
    auto offset = OffsetHeap!Bytes(0, 4096, 16, 16);
    use(offset);
    auto dense = TlsfHeap!Bytes(0, 4096, 16, 16);
    use(dense);
    auto paged = TlsfHeap!(Bytes, Mallocator, 3, 4)(0, 4096, 16, 16);
    use(paged);
    auto s = Segregator!(64, BitmapBlocks!16, TlsfHeap!Bytes)(BitmapBlocks!16(0, 4096),
        TlsfHeap!Bytes(4096, 4096, 16, 16));
    use(s);
    auto f = FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes)(BumpRange!Bytes(0, 4096),
        OffsetHeap!Bytes(4096, 4096, 16, 16));
    use(f);
    auto c = StatsCollector!(TlsfHeap!Bytes)(TlsfHeap!Bytes(0, 4096, 16, 16));
    use(c);
    auto list = List(HeapFactory());
    use(list);
    // With a pure clock and a pure space, these infer the same.
    BumpRange!Bytes[2] arenas = [BumpRange!Bytes(0, 4096), BumpRange!Bytes(4096, 4096)];
    auto ring = FrameRing!(BumpRange!Bytes, 2, TestClock)(arenas, TestClock());
    assert(ring.begin());
    use(ring);
    auto queue = Retiring!(TlsfHeap!Bytes, TestClock)(TlsfHeap!Bytes(0, 4096, 16, 16), TestClock());
    const e = queue.allocate(16);
    assert(queue.deallocate(e, 1) && queue.collect() == Collected.init && queue.abandonAll() == 1);
    auto bound = Bound!(TlsfHeap!Bytes, Bare)(TlsfHeap!Bytes(0, 4096, 16, 16), Bare());
    assert(bound.deallocate(bound.allocate(16)));
}
