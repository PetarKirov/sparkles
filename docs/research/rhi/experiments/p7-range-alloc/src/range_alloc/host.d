/**
Bookkeeping memory: typed arrays from a host allocator.

Every range allocator keeps its books out of band, in host memory drawn from a
`std.experimental.allocator` allocator it takes as a parameter (`Mallocator`
by default). That is where the two kinds of allocator compose: a range
allocator over a GPU heap is a client of a host allocator, never of the space
it manages.
*/
module range_alloc.host;

import std.experimental.allocator.common : stateSize;
import std.experimental.allocator.gc_allocator : GCAllocator;
import std.experimental.allocator.mallocator : Mallocator;
import std.traits : Unqual, hasElaborateAssign, hasElaborateCopyConstructor, hasElaborateDestructor;

/**
Whether `T` is a plain value: no destructor, no postblit or copy
constructor, no assignment operator, so that copying, assigning or
discarding one runs no code. Book elements, a binding's handles and a
stateful host allocator must be plain values: `@trusted` code copies,
overwrites and frees them as bytes, and no user code may run inside it.
*/
enum bool isPlainValue(T) = !hasElaborateDestructor!T && !hasElaborateCopyConstructor!T
    && !hasElaborateAssign!T;

/**
Whether `H` is one of Phobos's allocators (`Mallocator`, `GCAllocator`)
whose `deallocate` frees exactly what its `allocate` handed out and runs no
user code. It is `@system` only because a caller could keep a copy of the
memory, which an allocator's `@system` books rule out; so an allocator
returns its books to such a host in `@trusted` code, and to any other host
with that host's own attributes.
*/
package enum bool isPhobosHost(H) = is(Unqual!H == Mallocator) || is(Unqual!H == GCAllocator);

/**
Declares `host`, the bookkeeping allocator: a field when `H` has state, its
`instance` otherwise (the Phobos idiom, `common.d`'s `stateSize`), and
`books`, through which the allocator's own code reaches it.

A stateful `host` is a `@system` field (`-preview=systemVariables`): the
books were allocated from it and are returned to it, so `@safe` code must
not swap it, read a copy of it to dispose books through, or write it.
`books` is private to the module that mixes `HostField` in: it hands the
allocator its own host, which its code uses to make and return its books.
*/
mixin template HostField(H)
{
    static if (stateSize!H)
    {
        import range_alloc.host : isPlainValue;

        static assert(isPlainValue!H, "a stateful host allocator `" ~ H.stringof
            ~ "` must be a plain value (no destructor, postblit, copy constructor or opAssign)");

        @system H host;

        private ref H books() return @trusted => host;
    }
    else
    {
        alias host = H.instance;

        private alias books = H.instance;
    }
}

/**
`n` default-initialized `T`s from `h`, or `null` when it is out of memory,
`n * T.sizeof` does not fit in a `size_t`, or `h` handed out memory not
aligned for `T`.

The elements are initialized by copying `T.init`'s bytes over the host's
uninitialized memory, never by assignment: assigning would first destroy
(or `opAssign` into) the garbage there. A host allocator must hand out
memory it keeps no other reference to: books are trusted to be the
allocator's alone (a host that also exposed the bytes, as a `ubyte[]` say,
would let `@safe` code rewrite a paged heap's leaf pointers).
*/
T[] hostMake(T, H)(ref H h, size_t n)
if (isPlainValue!T)
{
    static if (__traits(compiles, { enum a = H.alignment; }))
        static assert(H.alignment >= T.alignof,
            "hostMake: `" ~ H.stringof ~ "` aligns to less than `" ~ T.stringof ~ "` needs");
    if (n == 0 || n > size_t.max / T.sizeof)
        return null;
    void[] raw = h.allocate(n * T.sizeof);
    if (raw is null)
        return null;
    // The one cast: `h` handed out `raw.length` bytes (`n * T.sizeof` asked,
    // the product checked above); a remainder fails the cast, and memory
    // not aligned for `T` is handed back and refused.
    if ((() @trusted => cast(size_t) raw.ptr)() % T.alignof != 0)
        return null; // refused, and leaked: handing it back would need the host's `@system` free
    T[] typed = (() @trusted => cast(T[]) raw)();
    typed[] = T.init; // a plain value: assigning runs no code, over garbage or not
    return typed;
}

/**
Returns `a` to `h` and nulls it. `@system`: nulling `a` cannot invalidate a
copy of the slice, which would then read freed memory. A caller vouches
that no copy exists: each allocator disposes only its own private books,
from its destructor or as it replaces them, in a `@trusted` call that says so.
*/
void hostDispose(T, H)(ref H h, ref T[] a) @system
{
    if (a is null)
        return;
    h.deallocate(cast(void[]) a);
    a = null;
}

/// `a` grown to `n` elements (`n >= a.length`), the old ones moved; `false`
/// when out of memory, `a` unchanged. `@system`, as `hostDispose`: copies of
/// the old `a` dangle.
bool hostGrow(T, H)(ref H h, ref T[] a, size_t n) @system
{
    if (n <= a.length)
        return true;
    auto b = hostMake!T(h, n);
    if (b is null)
        return false;
    b[0 .. a.length] = a[];
    hostDispose(h, a);
    a = b;
    return true;
}

///
@("host.makeGrowDispose")
@system pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    auto words = hostMake!ulong(Mallocator.instance, 4);
    assert(words.length == 4 && words[3] == 0);
    words[3] = 7;
    assert(hostGrow(Mallocator.instance, words, 9));
    assert(words.length == 9 && words[3] == 7);
    hostDispose(Mallocator.instance, words);
    assert(words is null);
}

/**
An array of `T`s in host memory, owned: it cannot be copied, and no slice,
pointer or reference to its storage comes out of it in `@safe` code.

The storage is held as a `void*` and a length, not a `T[]`: `.tupleof`
reaches private fields from `@safe` code, and a slice or a `T*` taken that
way could be read after `hostDispose` frees the storage; a `void*` can be
neither dereferenced nor cast back there. Elements are read by value and
written in place (`a[i]`, `a[i] = v`, `a[i] |= v`, bounds-checked, an
out-of-range index halting); a reference (`at`) or a slice (`slice`) is
`@system`, for the owner's own private accessors.

An element that is itself a pointer into memory the owner frees would leak
the same way through a value read: such books store `void*` (`TlsfHeap`'s
leaves).
*/
struct HostArray(T)
if (isPlainValue!T)
{
    // `@system` fields (`-preview=systemVariables`): `@safe` code cannot
    // read or write them, not even through `.tupleof`, so the invariant the
    // `@trusted` members rely on (`length_` elements at `ptr_`) holds.
    private @system void* ptr_;
    private @system size_t length_;

    @disable this(this);

    ///
    size_t length() const @trusted pure nothrow @nogc => length_;
    /// ditto
    size_t opDollar() const @trusted pure nothrow @nogc => length_;

    /// Whether it holds nothing.
    bool empty() const @trusted pure nothrow @nogc => ptr_ is null;

    static if (__traits(isCopyable, T))
    {
        // The element accessors' attributes are inferred, and only the
        // address computation is `@trusted` (`element`): copying, assigning
        // or destroying a `T` runs `T`'s own code, whose safety is `T`'s.

        /// The element at `i`, by value.
        inout(T) opIndex(size_t i) inout => *element(i);

        /// Sets the element at `i`.
        void opIndexAssign(T value, size_t i)
        {
            *element(i) = value;
        }

        /// `a[i] op= value`.
        void opIndexOpAssign(string op)(T value, size_t i)
        {
            mixin("*element(i) " ~ op ~ "= value;");
        }

        /// Sets every element to `value`.
        void fill(T value)
        {
            foreach (k; 0 .. length)
                *element(k) = value;
        }
    }

    // Element `i`'s address, checked. Private: no pointer leaves the module.
    private inout(T)* element(size_t i) inout return @trusted pure nothrow @nogc
        => &(cast(inout(T)*) ptr_)[checked(i)];

    /// The element at `i`, by reference: valid until the array is disposed,
    /// which `@safe` code could do first.
    ref inout(T) at(size_t i) inout return @system pure nothrow @nogc => (cast(inout(T)*) ptr_)[checked(i)];

    /// Every element, borrowed: as `at`.
    inout(T)[] slice() inout return @system pure nothrow @nogc => (cast(inout(T)*) ptr_)[0 .. length_];

    private size_t checked(size_t i) const @trusted pure nothrow @nogc
    {
        if (i >= length_)
            assert(0, "HostArray: index out of range");
        return i;
    }
}

/// A `HostArray` of `n` default-initialized `T`s from `h`; empty when out of
/// memory or when `n * T.sizeof` does not fit.
HostArray!T hostMakeArray(T, H)(ref H h, size_t n)
if (isPlainValue!T)
{
    HostArray!T a;
    auto items = hostMake!T(h, n);
    (() @trusted {
        a.ptr_ = cast(void*) items.ptr;
        a.length_ = items.length;
    })();
    return a;
}

/**
Returns `a`'s storage to `h`. `@system`: `h` must be the allocator `a` came
from (returning memory to another allocator, `free` on GC memory say, is
undefined), which nothing here can check. Each allocator disposes its own
books through its own `@system` host, in a `@trusted` call that says so.
*/
void hostDispose(T, H)(ref H h, ref HostArray!T a) @system
{
    auto items = a.slice;
    hostDispose(h, items);
    a.ptr_ = null;
    a.length_ = 0;
}

/// `a` grown to `n` elements (`n >= a.length`), the old ones moved; `false`
/// when out of memory, `a` unchanged. `@system`, as `hostDispose`: `h` must
/// be `a`'s allocator.
bool hostGrow(T, H)(ref H h, ref HostArray!T a, size_t n) @system
{
    import core.lifetime : move;

    if (n <= a.length)
        return true;
    auto b = hostMakeArray!T(h, n);
    if (b.empty)
        return false;
    b.slice[0 .. a.length] = a.slice[];
    hostDispose(h, a);
    a = move(b);
    return true;
}

@("host.hostArray")
@safe pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    auto a = hostMakeArray!ulong(Mallocator.instance, 4);
    assert(a.length == 4 && a[3] == 0);
    a[3] = 7;
    a[3] |= 8;
    assert(a[$ - 1] == 15);
    // Growing and disposing are `@system`: the caller vouches that the
    // allocator is the array's own.
    assert((() @trusted => hostGrow(Mallocator.instance, a, 9))());
    assert(a.length == 9 && a[3] == 15);
    a.fill(1);
    assert(a[8] == 1);
    (() @trusted => hostDispose(Mallocator.instance, a))();
    assert(a.empty && a.length == 0);
    static assert(!__traits(compiles, () @safe { hostDispose(Mallocator.instance, a); }));
    static assert(!__traits(compiles, () @safe { hostGrow(Mallocator.instance, a, 16); }));
    static assert(!__traits(compiles, { auto b = a; }));
    static assert(!__traits(compiles, () @safe { scope p = &a[0]; }));
    static assert(!__traits(compiles, () @safe { auto r = &a.at(0); }));
    static assert(!__traits(compiles, () @safe { auto s = a.slice; }));
    // `.tupleof` reaches `@system` fields: `@safe` code can neither read
    // nor write them (`-preview=systemVariables`).
    static assert(!__traits(compiles, () @safe { auto p = a.tupleof[0]; }));
    static assert(!__traits(compiles, () @safe { a.tupleof[1] = 1000; }));
}

/**
An array of a power-of-two length whose index is masked into range, owned
as a `HostArray` is (a `void*`, no slice, no reference in `@safe` code).

The owner's own `opIndex` is checked (an empty array halts). The hot paths
index through a $(LREF MaskedView) instead, borrowed with `view`: an index
past the end reads or writes the wrong element, never memory outside the
array. The books of an allocator index it with values their invariants keep
in range; the mask makes that memory-safe without a bounds check per access
(one `and` instead of a compare, a branch and a reload of the length).
*/
struct MaskedArray(T)
if (isPlainValue!T)
{
    // Either `ptr_ is null` and `mask_ == 0`, or `mask_ + 1` elements, a
    // power of two, lie at `ptr_`: kept by `hostMakeMasked` and
    // `hostDispose` alone. `@system` fields and a `void*`, as `HostArray`'s.
    private @system void* ptr_;
    private @system size_t mask_;

    @disable this(this);

    /**
    The element at `i & (length - 1)`, by value; an empty array halts. No
    reference to an element leaves the owner (`&a[i]` does not compile), so
    none can outlive a `hostDispose`.
    */
    inout(T) opIndex(size_t i) inout => *element(i);

    /// Sets the element at `i & (length - 1)`.
    void opIndexAssign(T value, size_t i)
    {
        *element(i) = value;
    }

    // Element `i & mask`'s address (as `HostArray`'s, only it `@trusted`).
    private inout(T)* element(size_t i) inout return @trusted pure nothrow @nogc
        => &(cast(inout(T)*) nonEmpty)[i & mask_];

    ///
    size_t length() const @trusted pure nothrow @nogc => ptr_ is null ? 0 : mask_ + 1;

    /// Whether it holds nothing.
    bool empty() const @trusted pure nothrow @nogc => ptr_ is null;

    /// Sets every element to `value`.
    void fill(T value)
    {
        foreach (k; 0 .. length)
            *element(k) = value;
    }

    /**
    A view for the hot paths, valid while this array is neither disposed nor
    moved. `@system`: `return scope` keeps the view in the owner's scope, but
    not from outliving a `hostDispose` in that scope, which `@safe` code
    could otherwise call and then read freed memory through the view. Its
    user vouches for the lifetime: `TlsfHeap` borrows views only of its own
    books, which live from its constructor to its destructor, and only into
    locals of one call.
    */
    MaskedView!T view() return scope @system pure nothrow @nogc
        => MaskedView!T(cast(T*) ptr_, mask_);

    private inout(void)* nonEmpty() inout @trusted pure nothrow @nogc
    {
        if (ptr_ is null)
            assert(0, "MaskedArray: empty");
        return ptr_;
    }
}

/**
A borrowed view of a `MaskedArray`: a pointer and the mask, indexed with no
bounds check. Made only by `MaskedArray.view`, so `mask_ + 1` elements lie at
`ptr_`; a view of an empty array has a null `ptr_` and a zero mask, so any
index reads at most `T.sizeof` bytes past address 0: the guaranteed fault
that D's `@safe` counts on for every null dereference (hence the bound on
`T.sizeof`, the size of the smallest guard page). Views live only in locals
of `TlsfHeap`'s methods, never in a field `.tupleof` could reach.
*/
struct MaskedView(T)
if (T.sizeof <= 4096)
{
    // `@system` fields, as the owner's: `opIndex` trusts that `mask_ + 1`
    // elements lie at `ptr_`, so `@safe` code must not set them, not even
    // on a default-initialized view through `.tupleof`. A default view has a
    // null `ptr_` and a zero mask: indexing it faults at address 0.
    private @system T* ptr_;
    private @system size_t mask_;

    // Only `MaskedArray.view`, itself `@system`, makes a view with a pointer.
    private this(T* ptr, size_t mask) @system pure nothrow @nogc
    {
        ptr_ = ptr;
        mask_ = mask;
    }

    /// The element at `i & mask`.
    pragma(inline, true)
    ref T opIndex(size_t i) return @trusted pure nothrow @nogc
        => ptr_[i & mask_]; // in the array, or a guaranteed fault (above)
}

/// A `MaskedArray` of at least `n` default-initialized `T`s (the next power
/// of two) from `h`; empty when out of memory, or when that power of two or
/// its size in bytes does not fit in a `size_t`.
MaskedArray!T hostMakeMasked(T, H)(ref H h, size_t n)
if (isPlainValue!T)
{
    MaskedArray!T a;
    if (n > (size_t.max >> 1) + 1)
        return a; // no power of two `>= n` fits: doubling would wrap to 0
    size_t length = 1;
    while (length < n)
        length *= 2;
    auto items = hostMake!T(h, length); // `null` when the bytes do not fit
    if (items.length != length)
        return a; // fewer bytes than asked: the mask would reach past them (refused, and leaked)
    (() @trusted {
        a.ptr_ = cast(void*) items.ptr;
        a.mask_ = length - 1;
    })();
    return a;
}

/// Returns `a`'s elements to `h`. `@system`, as the `HostArray` overload:
/// `h` must be the allocator `a` came from.
void hostDispose(T, H)(ref H h, ref MaskedArray!T a) @system
{
    auto items = (cast(T*) a.ptr_)[0 .. a.length];
    hostDispose(h, items);
    a.ptr_ = null;
    a.mask_ = 0;
}

/**
Returns an allocator's own books to its own host: what each allocator's
destructor (and `Retiring`'s `grow`) calls, and only those, for books and a
host that are its `@system` fields. The `@trusted` part only takes the
storage out of the book (and nulls it); the host's `deallocate` runs in
`@trusted` code only for a Phobos host (`isPhobosHost`), and otherwise with
that host's own attributes, so no user code runs inside `@trusted`.
*/
package void disposeBooks(T, H)(ref H h, ref HostArray!T a)
{
    void[] raw = (() @trusted {
        auto r = cast(void[]) a.slice;
        a.ptr_ = null;
        a.length_ = 0;
        return r;
    })();
    freeRaw(h, raw);
}

/// ditto
package void disposeBooks(T, H)(ref H h, ref MaskedArray!T a)
{
    void[] raw = (() @trusted {
        auto r = cast(void[]) (cast(T*) a.ptr_)[0 .. a.length];
        a.ptr_ = null;
        a.mask_ = 0;
        return r;
    })();
    freeRaw(h, raw);
}

/// ditto, for a block the allocator holds outside a book (a paged heap's
/// leaf): the caller vouches that `raw` came from `h` and has no copy.
package void freeRaw(H)(ref H h, void[] raw)
{
    if (raw is null)
        return;
    static if (isPhobosHost!H)
        (() @trusted => cast(void) h.deallocate(raw))(); // Phobos's own code, above
    else
        cast(void) h.deallocate(raw); // the host's own attributes
}

///
@("host.maskedArray")
@safe pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    auto a = hostMakeMasked!uint(Mallocator.instance, 5);
    assert(a.length == 8);
    a[3] = 7;
    const viaView = (() @trusted { auto v = a.view; return v[3] == 7 && v[11] == 7; })();
    assert(viaView);                 // past the end: masked, never outside
    assert(a[11] == 7);              // the owner masks too
    (() @trusted => hostDispose(Mallocator.instance, a))(); // `a` came from `Mallocator`
    assert(a.empty);
    static assert(!__traits(compiles, () @safe { hostDispose(Mallocator.instance, a); }));
    // Owned: a copy would dangle once the original is disposed.
    static assert(!__traits(compiles, { auto b = a; }));
    // A view is `@system` to borrow: `@safe` code could dispose the owner
    // and read through the view afterwards.
    static assert(!__traits(compiles, () @safe { auto v = a.view; }));
}

@("host.noReferenceOutlivesDispose")
@safe pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    // The review's sequence: a pointer to an element, the owner disposed,
    // the pointer read. The owner returns elements by value, so there is no
    // pointer to take.
    auto a = hostMakeMasked!uint(Mallocator.instance, 8);
    static assert(!__traits(compiles, () @safe { scope p = &a[0]; }));
    a[2] = 5;
    assert(a[2] == 5);
    (() @trusted => hostDispose(Mallocator.instance, a))(); // `a` came from `Mallocator`

    // A bare slice from `hostMake` can be copied, so disposing it is
    // `@system`: nulling one slice leaves its copies dangling.
    auto words = hostMake!ulong(Mallocator.instance, 4);
    auto alias_ = words;
    static assert(!__traits(compiles, () @safe { hostDispose(Mallocator.instance, words); }));
    static assert(!__traits(compiles, () @safe { hostGrow(Mallocator.instance, words, 9); }));
    (() @trusted => hostDispose(Mallocator.instance, words))();
    assert(words is null && alias_ !is null); // the copy survives: why it is `@system`
}

@("host.sizesThatDoNotFit")
@safe pure nothrow @nogc
unittest
{
    import std.experimental.allocator.mallocator : Mallocator;

    // `n * T.sizeof` would wrap: refused, not a short allocation.
    assert(hostMake!ulong(Mallocator.instance, size_t.max / 4) is null);
    assert(hostMake!ulong(Mallocator.instance, size_t.max / 8 + 1) is null);
    // No power of two `>= n` fits: refused, not a loop that never ends.
    assert(hostMakeMasked!ubyte(Mallocator.instance, size_t.max).empty);
    assert(hostMakeMasked!ubyte(Mallocator.instance, (size_t.max >> 1) + 2).empty);
    // The power of two fits, its bytes do not.
    assert(hostMakeMasked!ulong(Mallocator.instance, (size_t.max >> 1) + 1).empty);
}

@("host.maskedArray.emptyIsChecked")
@system
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    MaskedArray!uint empty;
    assertThrown!AssertError(empty[0]); // the owner's index is checked
    HostArray!uint none;
    assertThrown!AssertError(none[0]);
}
