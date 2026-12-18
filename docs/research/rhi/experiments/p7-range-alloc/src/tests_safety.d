/**
Lifetime checks from outside the package, as a client sees it: no `@safe`
code can keep a slice, a pointer or a reference into an allocator's books
past their disposal, by its public API or by `.tupleof` (which reaches
private fields).
*/
module tests_safety;

import std.experimental.allocator.mallocator : Mallocator;
import std.meta : AliasSeq;

import range_alloc;
import range_alloc.host;
import matrix : HeapFactory, StillClock;

// Whether `T`'s fields, through `.tupleof` and every nested struct or
// static array, hold nothing `@safe` code can read memory through: no slice
// and no typed pointer (a `void*` cannot be dereferenced or cast back).
private template fieldsAreOpaque(T)
{
    static if (is(T == void*) || is(T == const(void)*) || is(T == immutable(void)*))
        enum fieldsAreOpaque = true;
    else static if (is(T == E[], E) || is(T == E*, E) || is(T == class) || is(T == interface)
        || is(T == delegate) || is(T == function))
        enum fieldsAreOpaque = false;
    else static if (is(T == E[n], E, size_t n))
        enum fieldsAreOpaque = fieldsAreOpaque!E;
    else static if (is(T == struct) || is(T == union))
    {
        enum fieldsAreOpaque = () {
            bool ok = true;
            static foreach (F; typeof(T.tupleof))
                ok = ok && fieldsAreOpaque!F;
            return ok;
        }();
    }
    else
        enum fieldsAreOpaque = true;
}

@("safety.tupleofYieldsNothingToReadThrough")
@safe
unittest
{
    // Every building block and combinator over them: its books, reached
    // through `.tupleof`, give `@safe` code nothing to dereference.
    static foreach (A; AliasSeq!(
        BumpRange!Bytes, BitmapBlocks!256, OffsetHeap!Bytes, TlsfHeap!Bytes,
        TlsfHeap!(Bytes, Mallocator, 3, 12), StatsCollector!(OffsetHeap!Bytes),
        Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes), FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes),
        AllocatorList!(OffsetHeap!Bytes, HeapFactory), Retiring!(BitmapBlocks!(1, Slots), StillClock),
        Retiring!(OffsetHeap!Bytes, void), FrameRing!(BumpRange!Bytes, 3, StillClock),
        MaskedArray!uint, HostArray!ulong))
        static assert(fieldsAreOpaque!A, A.stringof);
}

@("safety.reviewSequencesDoNotCompile")
@safe
unittest
{
    // Round 4's two sequences, as `@safe` client code: both are rejected.
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        auto copied = a.tupleof[0];
        hostDispose(Mallocator.instance, a);
        uint stale = copied[0]; // a `void*`: no element to read
        return stale;
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        auto copied = a.tupleof[0];
        hostDispose(Mallocator.instance, a);
        return *cast(uint*) copied; // nor a cast back
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(Mallocator.instance, 8);
        auto copied = a.tupleof[0];
        hostDispose(Mallocator.instance, a);
        return *cast(uint*) copied;
    }));
    static assert(!__traits(compiles, () @safe {
        AllocatorList!(OffsetHeap!Bytes, HeapFactory) list;
        list.allocate(1);
        scope p = &list.space(0);
        destroy(list);
        return p.available;
    }));
    static assert(!__traits(compiles, () @safe {
        AllocatorList!(OffsetHeap!Bytes, HeapFactory) list;
        list.allocate(1);
        return list.space(0).available;
    }));
    // `.tupleof` cannot break an invariant `@trusted` code relies on: the
    // owners' storage and length (or mask), and a paged heap's leaf table,
    // are `@system` fields, which `@safe` code can neither read nor write
    // (`-preview=systemVariables`, set in this package's recipe).
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        a.tupleof[1] = size_t.max; // a mask past the storage
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(Mallocator.instance, 8);
        a.tupleof[1] = size_t.max; // a length past the storage
    }));
    static assert(!__traits(compiles, () @safe {
        auto heap = TlsfHeap!(Bytes, Mallocator, 3, 12)(0, 1 << 20, 16);
        static foreach (i, F; typeof(heap.tupleof))
            static if (is(F == MaskedArray!(void*)))
                heap.tupleof[i][0] = null; // a leaf entry the heap would trust
    }));

    // Round 5: a default-initialized `MaskedView`, its fields set through
    // `.tupleof`, wrote past a single `uint`. Both fields are `@system`, and
    // the constructor is private and `@system`.
    static assert(!__traits(compiles, () @safe {
        uint x;
        MaskedView!uint v;
        v.tupleof[0] = &x;
    }));
    static assert(!__traits(compiles, () @safe {
        MaskedView!uint v;
        v.tupleof[1] = 15;
    }));
    static assert(!__traits(compiles, () @safe {
        uint x;
        MaskedView!uint v;
        v.tupleof[0] = &x;
        v.tupleof[1] = 15;
        v[12] = 1;
    }));
    static assert(!__traits(compiles, () @safe { uint x; auto v = MaskedView!uint(&x, 15); }));
    static assert(__traits(compiles, () @system {
        uint x;
        MaskedView!uint v;
        v.tupleof[0] = &x;
        v.tupleof[1] = 15;
    }));

    // The same writes compile as `@system`: what refuses them above is
    // `@safe`, not a typo.
    static assert(__traits(compiles, () @system {
        auto a = hostMakeMasked!uint(Mallocator.instance, 8);
        a.tupleof[1] = size_t.max;
    }));
    static assert(__traits(compiles, () @system {
        auto heap = TlsfHeap!(Bytes, Mallocator, 3, 12)(0, 1 << 20, 16);
        static foreach (i, F; typeof(heap.tupleof))
            static if (is(F == MaskedArray!(void*)))
                heap.tupleof[i][0] = null;
    }));
    static assert(__traits(compiles, () @system {
        AllocatorList!(OffsetHeap!Bytes, HeapFactory) list;
        list.allocate(1);
        return list.space(0).available;
    }));

    // The same list's public `@safe` API still works.
    AllocatorList!(OffsetHeap!Bytes, HeapFactory) list;
    assert(list.allocate(1) && list.available > 0);
}

// ── every `@trusted` member's field invariants ────────────────────────────────

// Whether `T` has a member function marked `@trusted` (private ones
// included; nested types, templates and the compiler's generated members
// aside: `__xdtor` and the like, and `opAssign`, which the compiler makes
// `@trusted` for a struct with a destructor; the package declares no
// `opAssign` of its own).
private template hasTrustedMember(T)
{
    enum hasTrustedMember = () {
        bool found;
        static foreach (name; __traits(allMembers, T))
            static if (!(name.length > 2 && name[0 .. 2] == "__") && name != "opAssign"
                && is(typeof(__traits(getMember, T, name)) == function)
                && __traits(compiles, __traits(getOverloads, T, name)))
                static foreach (f; __traits(getOverloads, T, name))
                    static foreach (attr; __traits(getFunctionAttributes, f))
                        static if (attr == "@trusted")
                            found = true;
        return found;
    }();
}

// Whether field `i` of `T` is `@system`: `@safe` code cannot take its address.
private enum bool isSystemField(T, size_t i) = !__traits(compiles, () @safe {
    T* t;
    auto p = &(*t).tupleof[i];
});

private enum bool allFieldsSystem(T) = () {
    bool all = true;
    static foreach (i; 0 .. T.tupleof.length)
        all = all && isSystemField!(T, i);
    return all;
}();

private bool isSystemFieldNamed(T)(string name)
{
    static foreach (i; 0 .. T.tupleof.length)
        if (__traits(identifier, T.tupleof[i]) == name)
            return isSystemField!(T, i);
    assert(0, "no field " ~ name);
}

@("safety.trustedMembersRestOnSystemFields")
@safe
unittest
{
    // The owners: their `@trusted` members trust that the storage and its
    // length or mask agree, so every field is `@system`.
    static foreach (T; AliasSeq!(HostArray!ulong, MaskedArray!uint, MaskedView!uint))
    {
        static assert(hasTrustedMember!T, T.stringof);
        static assert(allFieldsSystem!T, T.stringof ~ ": a field `@trusted` code relies on is not `@system`");
    }

    // The allocators with `@trusted` members. Their books (and a stateful
    // host) are `@system` fields: the destructor returns the books to the
    // host they came from, so neither may be replaced, nor swapped with
    // another allocator's, through `.tupleof`. Their other fields may stay
    // ordinary: each `@trusted` member only borrows from a book (whose own
    // fields are `@system`) and indexes it checked or masked, so no value
    // `.tupleof` could write to them takes an access outside the storage.
    //   BitmapBlocks: `bits_`, `full_` (accessors of the `@system` books).
    //   TlsfHeap: `nodesView`, `leavesView` (masked views: any index, node
    //     or count stays inside the arrays); `nodes_`, `leaves`; `asLeaf`
    //     trusts the leaf entries (the table is `@system`) and halts on null.
    //   OffsetHeap: `nodeAt` (checked against the pool's length), and the
    //     books' accessors.
    //   Retiring: `slot` (checked against the ring's length), `ring_`.
    alias Audited = AliasSeq!(BitmapBlocks!256, TlsfHeap!Bytes, TlsfHeap!(Bytes, Mallocator, 3, 12),
        OffsetHeap!Bytes, Retiring!(BitmapBlocks!(1, Slots), StillClock));
    static foreach (T; Audited)
    {
        static assert(hasTrustedMember!T, T.stringof);
        // Every book a `HostArray` or `MaskedArray`: `@system`.
        static foreach (i, F; typeof(T.tupleof))
            static if (isBook!F)
                static assert(isSystemField!(T, i), T.stringof ~ "." ~ __traits(identifier, T.tupleof[i])
                    ~ ": a book that is not `@system`");
    }

    // Every `@trusted` site of the package (`grep -n @trusted
    // src/range_alloc/*.d`), what it relies on, and why no user-supplied
    // code (an element, handle, host, space, clock or factory hook) runs
    // inside it. Book elements, a binding's handles and a stateful host are
    // plain values (`isPlainValue`, enforced at compile time): copying,
    // assigning or discarding one runs no code at all.
    //   hostMake: the cast of the host's `void[]` to `T[]` (the length is the
    //     bytes the host handed out; a remainder fails the cast; memory not
    //     aligned for `T` is refused and leaked, never handed back inside
    //     `@trusted`) and the address check. The host's `allocate` runs
    //     outside, with its own attributes; `T.init` is assigned outside.
    //   hostMakeArray, hostMakeMasked: set the `@system` fields from that
    //     slice (`hostMakeMasked` refuses a short one).
    //   HostArray's `length`, `opDollar`, `empty`, `checked`, `element` and
    //     MaskedArray's `length`, `empty`, `nonEmpty`, `element`, MaskedView's
    //     `opIndex`: read the `@system` fields or compute an address. Element
    //     copies run outside, in inferred code (and are plain anyway).
    //   disposeBooks, freeRaw (package): take the storage out of a book and
    //     null it; the host's `deallocate` runs inside `@trusted` only for
    //     `Mallocator` and `GCAllocator` (`isPhobosHost`), Phobos's own code,
    //     and otherwise outside, so a stateful host whose free is `@system`
    //     makes the allocator's destructor `@system`.
    //   HostField's `books`: returns the allocator's own `@system` host, by
    //     reference; private to the mixing module. Constructors assign the
    //     host through it outside `@trusted` (a plain value: no `opAssign`),
    //     after halting if books already exist (`__ctor` called again).
    //   The allocators' book accessors (`bits_`, `full_`, `nodes_`,
    //     `freeNodes_`, `keys_`, `values_`, `ring_`, `nodesView`,
    //     `leavesView`, `leaves`) and `nodeAt`, `slot`: return a `@system`
    //     field or a checked or masked element, by reference; private.
    //   TlsfHeap's `asLeaf` (halts on null) and its destructor's view of a
    //     leaf as bytes: entries are only leaves `makeLeaf` made.
    //   Retiring's `GC.addRange` and `GC.removeRange` of its ring (when its
    //     items hold pointers, which then live while queued): druntime's code.
    // Beyond `@trusted`:
    //   Copies: every allocator with books disables its postblit; a binding
    //     or a clockless `Retiring` copies only plain values.
    //   Assignment: assigning an allocator destroys the old one (its books
    //     to its own host) and takes the new one's books with their host.
    //   Hooks that throw: a failed or throwing `place` rolls the parent back
    //     (`scope (failure)`); a `release` or parent free that throws in
    //     `Retiring.collect` finds its entry already out of the queue, and
    //     the queue closes around the gap; a throwing clock or host leaves
    //     state as before, or leaks books whole; a throwing factory leaves
    //     its slot not live.
    //   Element types with destructors, postblits or assignment operators,
    //     and handles or hosts with them, do not compile
    //     (`safety.onlyPlainValues`).
    // Extents the allocator never handed out (foreign, out of range,
    // misaligned, in a paged heap's unmade leaf) reach only checked or masked
    // indexing, or are refused (`tlsfHeap.paged.foreignExtentInAnUnmadeLeaf`).

    // Every other type of the package has no `@trusted` member: a new one
    // must join one of the two lists above, with its reasons.
    static foreach (T; AliasSeq!(
        Extent!Bytes, BumpRange!Bytes, StatsCollector!(OffsetHeap!Bytes), AllocatorList!(OffsetHeap!Bytes, HeapFactory),
        Segregator!(4096, BitmapBlocks!256, OffsetHeap!Bytes), FallbackAllocator!(BumpRange!Bytes, OffsetHeap!Bytes),
        FrameRing!(BumpRange!Bytes, 3, StillClock), Retiring!(OffsetHeap!Bytes, void), Bound!(OffsetHeap!Bytes, Bare),
        Placed!(Extent!Bytes, uint), Requirements, Stats))
        static assert(!hasTrustedMember!T, T.stringof ~ " has a `@trusted` member: audit its fields");
}

private enum bool isBook(F) = is(F == HostArray!E, E) || is(F == MaskedArray!E, E);

private struct Bare
{
    uint place(Extent!Bytes e) @safe pure nothrow @nogc => 1;
}

/// A stateful host: a separate instance per allocator.
private struct Counted
{
    import std.experimental.allocator.mallocator : Mallocator;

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
    import std.experimental.allocator.gc_allocator : GCAllocator;

    // Gemini's first sequence: memory from one allocator disposed through
    // another (`free` on GC memory). Disposing and growing are `@system`.
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(GCAllocator.instance, 4);
        hostDispose(Mallocator.instance, a);
    }));
    static assert(!__traits(compiles, () @safe {
        auto m = hostMakeMasked!uint(GCAllocator.instance, 4);
        hostDispose(Mallocator.instance, m);
    }));
    static assert(!__traits(compiles, () @safe {
        auto a = hostMakeArray!uint(GCAllocator.instance, 4);
        hostGrow(Mallocator.instance, a, 8);
    }));

    // Its second: a stateful host swapped, read or written after the books
    // were made from it. The host is a `@system` field.
    static assert(!__traits(compiles, () @safe {
        auto b = BitmapBlocks!(16, Bytes, Counted)(Counted(), 0, 1024);
        b.host = Counted();
    }));
    static assert(!__traits(compiles, () @safe {
        auto b = OffsetHeap!(Bytes, Counted)(Counted(), 0, 1024, 8, 16);
        auto copy = b.host;
    }));

    // A book replaced or swapped through `.tupleof`, with storage from
    // another host or another allocator's: the books are `@system`.
    static assert(!__traits(compiles, () @safe {
        auto b = BitmapBlocks!(16, Bytes, Counted)(Counted(), 0, 1024);
        static foreach (i, F; typeof(b.tupleof))
            static if (is(F == HostArray!ulong))
                b.tupleof[i] = hostMakeArray!ulong(GCAllocator.instance, 4);
    }));
    static assert(!__traits(compiles, () @safe {
        import std.algorithm.mutation : swap;

        auto x = TlsfHeap!(Bytes, Counted)(Counted(), 0, 1024, 8, 16);
        auto y = TlsfHeap!(Bytes, Counted)(Counted(), 0, 1024, 8, 16);
        static foreach (i, F; typeof(x.tupleof))
            static if (isBook!F)
                swap(x.tupleof[i], y.tupleof[i]);
    }));

    // Controls: the same code compiles as `@system`, and the allocators
    // work over a stateful host from `@safe` code.
    static assert(__traits(compiles, () @system {
        auto b = BitmapBlocks!(16, Bytes, Counted)(Counted(), 0, 1024);
        b.host = Counted();
    }));
    static assert(__traits(compiles, () @system {
        import std.algorithm.mutation : swap;

        auto x = TlsfHeap!(Bytes, Counted)(Counted(), 0, 1024, 8, 16);
        auto y = TlsfHeap!(Bytes, Counted)(Counted(), 0, 1024, 8, 16);
        static foreach (i, F; typeof(x.tupleof))
            static if (isBook!F)
                swap(x.tupleof[i], y.tupleof[i]);
    }));
    static assert(__traits(compiles, () @system {
        auto b = BitmapBlocks!(16, Bytes, Counted)(Counted(), 0, 1024);
        static foreach (i, F; typeof(b.tupleof))
            static if (is(F == HostArray!ulong))
                b.tupleof[i] = hostMakeArray!ulong(GCAllocator.instance, 4);
    }));
    auto b = BitmapBlocks!(16, Bytes, Counted)(Counted(), 0, 1024);
    assert(b.allocate(16) && b.available == 1008);
}

// ── constructors called again, throwing hosts, elements with destructors ──────

// Which host made each block, so that a free through another is caught.
private struct Ledger
{
    static void*[64] blocks;
    static int[64] owners;
    static int mismatches;

    static void note(void* p, int owner) @trusted
    {
        foreach (i, ref b; blocks)
            if (b is null)
            {
                b = p;
                owners[i] = owner;
                return;
            }
        assert(0, "Ledger full");
    }

    static void check(void* p, int owner) @trusted
    {
        foreach (i, ref b; blocks)
            if (b is p)
            {
                if (owners[i] != owner)
                    ++mismatches;
                b = null;
                return;
            }
    }
}

/// Gemini's host: identified, and it can be told to throw.
private struct SwitchHost
{
    import std.experimental.allocator.mallocator : Mallocator;

    enum uint alignment = 16;
    int id;
    int throwAfter = int.max; // allocations before it throws

    void[] allocate(size_t n) @trusted
    {
        if (throwAfter-- <= 0)
            throw new Exception("out of memory");
        auto b = Mallocator.instance.allocate(n);
        Ledger.note(b.ptr, id);
        return b;
    }

    bool deallocate(void[] b) @system
    {
        Ledger.check(b.ptr, id);
        return Mallocator.instance.deallocate(b);
    }
}

@("safety.constructorCalledAgain")
@system
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    // Gemini's sequence: the constructor called again on a live allocator,
    // with a host that throws before any new book exists. It halts before
    // touching the host, so the old books stay with their own.
    Ledger.mismatches = 0;
    {
        auto b = BitmapBlocks!(16, Bytes, SwitchHost)(SwitchHost(1), 0, 1024);
        assertThrown!AssertError({ b.__ctor(SwitchHost(2, 0), 0, 1024); }());
        auto o = OffsetHeap!(Bytes, SwitchHost)(SwitchHost(3), 0, 1024, 8, 16);
        assertThrown!AssertError({ o.__ctor(SwitchHost(4, 0), 0, 1024, 8, 16); }());
        auto t = TlsfHeap!(Bytes, SwitchHost)(SwitchHost(5), 0, 1024, 8, 16);
        assertThrown!AssertError({ t.__ctor(SwitchHost(6, 0), 0, 1024, 8, 16); }());
    }
    assert(Ledger.mismatches == 0); // every book went back to its own host

    // A first construction whose host throws midway: what was made is the
    // same host's, and goes back to it.
    {
        BitmapBlocks!(16, Bytes, SwitchHost) b;
        try
            b.__ctor(SwitchHost(7, 1), 0, 1 << 20); // the bitmap, then a throw
        catch (Exception)
        {
        }
    }
    assert(Ledger.mismatches == 0);
}

/// A handle with a destructor: no longer a book element or a handle.
private struct Destructed
{
    int* p;
    bool opCast(T : bool)() const @safe => p !is null;
    ~this() @safe
    {
    }
}

private struct DestructedSpace
{
    int* target;
    Destructed place(Extent!Bytes e) @safe => Destructed(target);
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

/// A handle that points into the GC heap: plain, but the GC must see it.
private struct PointerSpace
{
    int alive;
    int* place(Extent!Bytes e) @safe => new int(7);
    void release(int* h, Extent!Bytes e) @safe
    {
        alive += *h == 7; // still the value it was made with
    }
}

@("safety.onlyPlainValues")
@safe
unittest
{
    // Gemini's probes ran a book element's or a handle's destructor inside
    // `@trusted` (a `@system` one laundered, a throwing one destroying
    // twice). Such types are no longer accepted: elements, handles and
    // stateful hosts must be plain values.
    static assert(!__traits(compiles, Retiring!(Bound!(OffsetHeap!Bytes, DestructedSpace), StillClock).init));
    static foreach (T; AliasSeq!(Destructed, Copied, Assigned))
    {
        static assert(!isPlainValue!T, T.stringof);
        static assert(!__traits(compiles, HostArray!T.init), T.stringof);
        static assert(!__traits(compiles, MaskedArray!T.init), T.stringof);
        static assert(!__traits(compiles, hostMakeArray!T(Mallocator.instance, 4)), T.stringof);
        static assert(!__traits(compiles, hostMake!T(Mallocator.instance, 4)), T.stringof);
    }
    static assert(!__traits(compiles, BitmapBlocks!(16, Bytes, DestructedHost).init));

    // Plain handles work, a pointer included: the queue is registered with
    // the GC, so what a queued handle points to stays alive.
    Retiring!(Bound!(OffsetHeap!Bytes, PointerSpace), Timeline2) r;
    r.parent.parent = OffsetHeap!Bytes(0, 4096, 64, 16);
    foreach (k; 0 .. 40) // past the queue's first 16 slots: it grows
    {
        auto p = r.allocate(16);
        assert(p && *p.handle == 7);
        assert(r.deallocate(p, 1 + k)); // the clock stays at 0: all queued
    }
    (() @trusted { import core.memory : GC; GC.collect(); })();
    r.clock.value = 40;
    assert(r.collect() == 40 && r.pending == 0 && r.parent.space.alive == 40);
}

/// A stateful host with a destructor: refused.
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

/// A space whose hooks throw on demand, and that counts what it releases.
private struct ThrowingSpace
{
    int throwPlaceAt = -1, throwReleaseAt = -1;
    int placed, released;

    uint place(Extent!Bytes e) @safe
    {
        if (placed++ == throwPlaceAt)
            throw new Exception("place failed");
        return 1;
    }

    void release(uint h, Extent!Bytes e) @safe
    {
        if (released++ == throwReleaseAt)
            throw new Exception("release failed");
    }
}

private struct Timeline2
{
    ulong value;
    ulong completed() const @safe => value;
}

@("safety.hooksThatThrow")
@safe
unittest
{
    // A `place` that throws is a failed placement: the parent is as before
    // (RAL5), whether restored from a copy or given the extent back.
    {
        Bound!(BumpRange!Bytes, ThrowingSpace) b;
        b.parent = BumpRange!Bytes(0, 64);
        b.space.throwPlaceAt = 1;
        assert(b.allocate(8));
        try
            b.allocate(8);
        catch (Exception)
        {
        }
        assert(b.available == 56);
    }
    {
        Bound!(OffsetHeap!Bytes, ThrowingSpace) b;
        b.parent = OffsetHeap!Bytes(0, 4096, 16, 16);
        b.space.throwPlaceAt = 0;
        try
            b.allocate(64);
        catch (Exception)
        {
        }
        assert(b.available == 4096 && b.empty == Ternary.yes);
    }

    // A `release` that throws during a collection: the entry it was
    // releasing has left the queue, so no later collection returns its
    // extent (or releases its object) a second time.
    Retiring!(Bound!(OffsetHeap!Bytes, ThrowingSpace), Timeline2) r;
    r.parent.parent = OffsetHeap!Bytes(0, 4096, 16, 16);
    r.parent.space.throwReleaseAt = 0;
    auto x = r.allocate(64), y = r.allocate(64);
    assert(r.deallocate(x, 1) && r.deallocate(y, 1));
    r.clock.value = 1;
    try
        r.collect();
    catch (Exception)
    {
    }
    // The queue closed around the gap: only `y` is pending, due, and the
    // next collection counts it alone.
    assert(r.pending == 1 && r.refused == 1 && r.nextPoint == 1);
    assert(r.collect() == 1);
    assert(r.pending == 0 && r.parent.space.released == 2);
    assert(r.parent.parent.empty == Ternary.yes);
}
