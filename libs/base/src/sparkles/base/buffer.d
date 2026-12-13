/**
 * A @nogc container with Small Buffer Optimization (SBO).
 *
 * Provides an append-only buffer that stores small amounts of data inline
 * (avoiding heap allocation) and automatically switches to heap storage
 * when capacity is exceeded.
 *
 * Primary use case: appending elements in a temporary scope where GC
 * allocation is not desired.
 */
module sparkles.base.buffer;

import core.internal.lifetime : emplaceInitializer;
import core.internal.traits : hasElaborateMove;
import core.lifetime : move, moveEmplace;
import std.algorithm.comparison : max;
import std.array : overlap;
import std.range.primitives : ElementType, hasLength, hasSlicing, isInputRange;
import std.experimental.allocator : makeArray, expandArray, dispose;
import std.traits : hasElaborateAssign, hasElaborateCopyConstructor,
    hasElaborateDestructor, hasIndirections, isSafe, Parameters, ParameterStorageClass,
    ParameterStorageClassTuple, Unqual;
import std.experimental.allocator.building_blocks.affix_allocator : AffixAllocator;
import std.experimental.allocator.common : platformAlignment;

import sparkles.test_runner.attributes : benchCases, betterC;

version (unittest) import std.range : iota;

/// Whether `elements` aliases `region` — the guard the append paths use before
/// an inline->heap transition can invalidate the source.
///
/// `std.array.overlap` *orders* two pointers, which CTFE rejects outright when
/// they come from unrelated blocks ("the ordering of pointers to unrelated
/// memory blocks is indeterminate"). That would make every compile-time append
/// a compile error, so at CTFE this compares element *identity* instead: a
/// source that aliases a buffer is a slice of that buffer's own storage, hence
/// its first element is one of `region`'s. Runtime keeps `overlap`'s O(1) test.
///
/// Attributes infer: the address-of/identity work is `@safe`, and `overlap`
/// carries its own.
private bool aliasesRegion(T)(in T[] elements, in T[] region)
{
    if (elements.length == 0 || region.length == 0)
        return false;
    if (__ctfe)
    {
        foreach (i; 0 .. region.length)
            if (&region[i] is &elements[0])
                return true;
        return false;
    }
    return elements.overlap(region).length != 0;
}

// Heap blocks carry a `ControlBlock` refcount prefix ahead of the element data.
// These live at module scope (rather than nested in the struct) so that the
// copy-on-write and `unique` instantiations of `Buffer` share one
// allocator type — that is what lets `toShared` transfer a heap block from a
// `unique` buffer to a copy-on-write one without reallocating.
/*
druntime's collector-root entry points, redeclared `pure`.

`core.memory.GC.addRange`/`removeRange` are `nothrow @nogc` but not `pure`, and
`Buffer`'s methods are — a display list built in `pure` code still has to
root its block. This is druntime's own `pureMalloc` device: declare the C symbol
with the attributes the caller needs, because registering a root changes only
whether the collector may reclaim memory, which no pure computation observes.

$(B Declared, not cast.) Casting a function pointer to `pure` and calling it for
its side effect alone is not equivalent: a strongly-pure call returning `void`
has, by definition, no observable effect, and the compiler is free to delete it.
dmd does exactly that — with the cast in place, the roots were never registered
and the tests below collected their payloads out from under the buffer, while
ldc kept the calls and passed. An `extern (C)` declaration is emitted as a call.

`ti` is passed as `null`: the range holds `b.length` elements and a single
element's `TypeInfo` would describe only the first, so conservative scanning of
the whole block is the honest request.
*/
extern (C) private pure nothrow @nogc @system
{
    pragma(mangle, "gc_addRange") void pureGcAddRange(const void* p, size_t sz, const TypeInfo ti);
    pragma(mangle, "gc_removeRange") void pureGcRemoveRange(const void* p);
}

/*
What `malloc` aligns every block to: two words, as C's `max_align_t` asks of
every 64-bit target sparkles builds for. Phobos' `platformAlignment` is less
on Windows, where LDC's `real` is a `double`, though the CRT's `malloc`
aligns x64 blocks to 16 bytes as glibc's does.
*/
private enum uint mallocAlignment = max(platformAlignment, 2 * size_t.sizeof);

/*
The reference count in front of every heap block. `AffixAllocator` aligns the
elements after it to the prefix's size, so a bare `size_t` left each block only
8-byte aligned, and an `align(16)` element (a `float4`) misaligned: code loading
it with an aligned SSE move faulted. Padded to `malloc`'s alignment, the
elements get what `malloc` gives.
*/
private struct ControlBlock { align(mallocAlignment) size_t refCount; }

/*
`Mallocator`, restated over druntime's `pureMalloc` family.

Phobos' own `Mallocator` is shaped exactly like this, and using it directly is
what kept this module out of `-betterC` builds: its `instance`, `allocate`,
`reallocate` and `deallocate` are ordinary (non-template) members, so they are
emitted once into `libphobos2` and a druntime-free link has nothing to resolve
them against. Everything else this module borrows from
`std.experimental.allocator` — `AffixAllocator`, `makeArray`, `expandArray`,
`dispose` — is a template, and templates are instantiated into the caller's
object file, so they link fine. Swapping the one leaf that isn't buys the whole
container a `-betterC` build without changing a line of its allocation,
initialization or destruction semantics.

`core.memory`'s `pureMalloc`/`pureRealloc`/`pureFree` are `extern (C)`
forwarders to libc, present with or without druntime, and already the repo's
sanctioned manual-allocation primitives.
*/
private struct PureMallocator
{
    enum uint alignment = mallocAlignment;

    @trusted @nogc nothrow pure
    void[] allocate(size_t bytes) shared const
    {
        import core.memory : pureMalloc;

        if (!bytes)
            return null;
        auto p = pureMalloc(bytes);
        return p ? p[0 .. bytes] : null;
    }

    @system @nogc nothrow pure
    bool reallocate(ref void[] b, size_t bytes) shared const
    {
        import core.memory : pureFree, pureRealloc;

        if (!bytes)
        {
            pureFree(b.ptr);
            b = null;
            return true;
        }
        auto p = pureRealloc(b.ptr, bytes);
        if (p is null)
            return false;
        b = p[0 .. bytes];
        return true;
    }

    @system @nogc nothrow pure
    bool deallocate(void[] b) shared const
    {
        import core.memory : pureFree;

        pureFree(b.ptr);
        return true;
    }

    static shared PureMallocator instance;
}

private alias BlockAllocator = AffixAllocator!(PureMallocator, ControlBlock);
static assert(BlockAllocator.alignment == mallocAlignment);

/*
Copies `src` onto `dst`, which must be the same length, without druntime.

D's own `dst[] = src[]` lowers to a call to druntime's `_d_array_slice_copy`,
which a `-betterC` link has nothing to resolve — one such copy anywhere in the
buffer costs the whole container its druntime-free build, and it has one on
every copy, growth and storage-transition path. `memmove` comes from libc and
links either way.

`memmove` rather than `memcpy`: every caller here copies between provably
disjoint ranges (the append paths check with `aliasesRegion` first, and the
storage transitions stage through a separate buffer), but the overlapping case
is a silent corruption rather than a loud failure, and the ranges are short
enough that the difference does not show up.

Only plain-old-data takes that path. An element type with a postblit, a copy
constructor or a destructor keeps per-element assignment, so those run exactly
as they did when the compiler emitted the copy.
*/
/*
Moves `src` into `dst`, for storage that hands its elements over: growth,
and a move from another buffer. A type with a move constructor moves
through it (`BUF19`), copyable or not, and each source slot is left
`T.init`. Otherwise a copyable `T` copies, as it always has, and the
source is destroyed by whoever gives it up; a move-only one cannot copy,
so it is relocated bitwise, as a D value may always be, and each source
slot is left `T.init`. Either way what destroys a source slot afterwards
destroys nothing that still lives.
*/
private void relocateElements(T)(scope T[] dst, scope T[] src) @trusted
in (dst.length == src.length, "relocateElements: length mismatch")
{
    static if (__traits(hasMoveConstructor, T))
    {
        foreach (i; 0 .. src.length)
            moveOut(dst[i], src[i]);
    }
    else static if (elementsCopy!T)
        copyElements(dst, src);
    else if (src.length)
    {
        import core.stdc.string : memmove;

        memmove(cast(void*) dst.ptr, cast(const void*) src.ptr, src.length * T.sizeof);
        foreach (ref slot; src)
            emplaceInitializer(slot);
    }
}

/*
Moves `src` into `dst`, which holds no live value. A type with a move
constructor is moved through it (`core.lifetime.moveEmplace` would blit it
and call none), and `src` is left the moved-from value its destructor still
runs on; any other is moved bitwise and `src` left `T.init`.
*/
private void moveConstruct(T)(ref T dst, ref T src) @system
{
    // A static array has no constructor of its own: its elements move.
    static if (__traits(isStaticArray, T) && __traits(hasMoveConstructor, T))
    {
        foreach (i; 0 .. T.length)
            moveConstruct(dst[i], src[i]);
    }
    else static if (__traits(hasMoveConstructor, T))
    {
        emplaceInitializer(dst);
        // The call ends `src`'s lifetime: the move constructor's by-value
        // parameter is `src` itself, destroyed when it returns. What is left
        // is reset, so whatever destroys `src` later destroys `T.init`.
        dst.__ctor(__rvalue(src));
        emplaceInitializer(src);
    }
    else
        moveEmplace(src, dst);
}

/*
Whether a `T` can be copied. A static array copies as its element does:
LDC 1.41 and 1.42 call an array of move-only elements copyable (1.43 does
not), and then fail to compile the copy.
*/
private template elementsCopy(T)
{
    static if (__traits(isStaticArray, T))
        enum bool elementsCopy = elementsCopy!(typeof(T.init[0]));
    else
        enum bool elementsCopy = __traits(isCopyable, T);
}

/*
Whether `T`'s move constructor, and every one a field (or a static array's
element) moves through, is `@safe`. A buffer's `@safe` `put` and growth move
elements through them, so they must be. The fields are checked even when
`T` declares its own: a generated move constructor reports `@safe` even when
a field's is not.
*/
private template moveConstructorIsSafe(T)
{
    static if (__traits(isStaticArray, T))
        enum bool moveConstructorIsSafe = moveConstructorIsSafe!(typeof(T.init[0]));
    else static if (!__traits(hasMoveConstructor, T))
        enum bool moveConstructorIsSafe = true;
    else
        enum bool moveConstructorIsSafe = ()
        {
            bool safe = true, found;
            static foreach (ctor; __traits(getOverloads, T, "__ctor"))
                static if (isMoveConstructorOf!(ctor, T))
                {
                    found = true;
                    safe = safe && isSafe!ctor;
                }
            static foreach (F; typeof(T.tupleof))
                safe = safe && moveConstructorIsSafe!F;
            return found && safe;
        }();
}

// A constructor taking one `T` by value: a move constructor.
private enum bool isMoveConstructorOf(alias ctor, T) = Parameters!ctor.length == 1
    && is(Unqual!(Parameters!ctor[0]) == T)
    && !(ParameterStorageClassTuple!ctor[0] & ParameterStorageClass.ref_);

// `moveConstruct`, and the moved-from source destroyed and left `T.init`:
// storage giving its elements up destroys nothing that still lives.
private void moveOut(T)(ref T dst, ref T src) @system
{
    moveConstruct(dst, src);
    emplaceInitializer(src);
}

private void copyElements(Dst, Src)(scope Dst[] dst, scope Src[] src)
if (is(typeof(dst[0] = src[0])) && Dst.sizeof == Src.sizeof)
in (dst.length == src.length, "copyElements: length mismatch")
{
    // Deduced separately rather than as one `T`: the copy constructor is
    // `inout`, so both sides arrive as `inout(T)[]` and neither matches a
    // `const(T)[]` parameter.
    static if (__traits(isPOD, Dst))
    {
        if (__ctfe)
        {
            foreach (i; 0 .. src.length)
                dst[i] = src[i];
        }
        else if (src.length)
        {
            (() @trusted {
                import core.stdc.string : memmove;

                memmove(cast(void*) dst.ptr, cast(const void*) src.ptr,
                    src.length * Dst.sizeof);
            })();
        }
    }
    else
    {
        foreach (i; 0 .. src.length)
            dst[i] = src[i];
    }
}

// Round a required element count up to the next power of two (saturating: a
// count whose doubling would overflow is left as-is). Shared by every growth
// site so the capacity policy stays in one place.
private size_t roundedCapacity(size_t needed) @safe pure nothrow @nogc
{
    import std.math.algebraic : truncPow2;

    size_t capacity = needed;
    if (capacity > 0)
    {
        const t = truncPow2(capacity);
        if (t != capacity)
        {
            const rounded = t << 1;
            if (rounded != 0)
                capacity = rounded;
        }
    }
    return capacity;
}

/**
What storage a buffer may use, and whether it may be copied.

The bits are capabilities, so the combination $(I is) the policy: `inline` alone
never allocates, `heap` alone carries no inline array, and both together is the
small-buffer optimization. $(LREF Storage.none) is the empty set — the neutral
default for an alias's `extra` parameter — but a buffer with neither storage bit
has nowhere to put anything and fails $(LREF Buffer)'s constraint.
*/
enum Storage : ubyte
{
    none   = 0,      /// the empty set — not a valid policy on its own
    inline = 1 << 0, /// may hold elements in the inline `T[N]`
    heap   = 1 << 1, /// may allocate
    unique = 1 << 2, /// move-only: copying is disabled, so the grow path is refcount-free
}

/**
 * A `@nogc` container whose storage policy is a template parameter.
 *
 * `storage` is a set of $(LREF Storage) capability bits, and the combination is
 * the policy: `inline` alone never allocates, `heap` alone carries no inline
 * array, both together is the small-buffer optimization, and `unique` on top of
 * either disables copying. Prefer the aliases — $(LREF InlineBuffer),
 * $(LREF UniqueBuffer), $(LREF SharedBuffer), $(LREF HeapBuffer) — and spell the
 * bits out only for a combination none of them names.
 *
 * $(B Which one?) $(LREF UniqueBuffer) is the default: a buffer with a single
 * owner should not pay for a reference count. Reach for $(LREF SharedBuffer)
 * when the buffer is genuinely copied — naming it is a claim that something
 * copies it.
 *
 * With `Storage.heap`, elements are stored inline up to `N` elements, then
 * automatically allocated on the heap (via
 * `AffixAllocator!(Mallocator, ControlBlock)`, which keeps the reference count
 * in an allocation prefix; the element capacity is the heap slice length) when
 * capacity is exceeded. Heap blocks are managed with the
 * `std.experimental.allocator` `makeArray`/`expandArray`/`dispose` helpers.
 *
 * Without `Storage.unique` the buffer is copyable. Copying an inline buffer
 * duplicates its elements (independent copies). Copying a heap buffer shares the
 * allocation and bumps a reference count; the shared block is cloned
 * copy-on-write the first time a mutable copy is written. This suits the common
 * pattern of one producer building a buffer mutably, then handing out many
 * `const` reader copies — read via `const` (e.g. through `borrow`) never clones.
 * Mutating accessors on a shared mutable copy clone first, so a mutable
 * slice/reference taken from a shared buffer and held across a later mutation
 * may be invalidated (the usual copy-on-write caveat) — read through `const` to
 * share without that risk.
 *
 * With `Storage.unique`, copy construction and assignment are `@disable`d, so
 * the buffer is a sole owner by construction. Mutation then never reads or bumps
 * a reference count — the append/grow hot path skips the uniqueness check
 * entirely. Hand a finished one to the shareable copy-on-write world with
 * $(LREF Buffer.toShared), which consumes it and returns the corresponding
 * copy-on-write instantiation (heap storage transfers without a reallocation).
 * A unique buffer also holds elements that cannot be copied (`BUF19`), such
 * as other unique buffers: `put` moves them in and growth relocates them.
 *
 * Any policy carrying `Storage.heap` is an output range. `Storage.inline` alone
 * is deliberately not one — `put` promises to accept what it is given, and a
 * buffer that cannot grow cannot promise that — so write into it with
 * $(LREF Buffer.tryWrite), which reports overflow instead.
 *
 * Note: residency is recorded, not inferred from the length, so a buffer holding
 * three elements may be holding them inline or on a block `reserve` sized for it.
 * A buffer moves to the heap when it outgrows `N` or when `reserve` asks for more
 * than `N`, and it stays there across every shrink — `popBack`, `length`,
 * `clear(releaseStorage: false)` — until `clear` or the destructor gives the block
 * back (or `toShared` transfers it). `reserve` once, then reuse.
 *
 * Params:
 *   T = Element type
 *   N = Number of elements stored inline, and `0` exactly when `storage` omits
 *       `Storage.inline`. The default fills the slice-sized union exactly
 *       (`max(1, (T[]).sizeof / T.sizeof)`), so the struct stays three words
 *       (`3 * size_t.sizeof`) regardless of `T` — e.g. 16 for `char`, 4 for
 *       `int`, 2 for `long`.
 *   storage = The $(LREF Storage) capability bits that make up the policy. Must
 *       include at least one of `Storage.inline` / `Storage.heap`: a buffer with
 *       neither has nowhere to put anything.
 */
struct Buffer(T, size_t N = max(size_t(1), (T[]).sizeof / T.sizeof),
    Storage storage = cast(Storage)(Storage.inline | Storage.heap))
if (storage & (Storage.inline | Storage.heap))
{
pure nothrow @nogc
{
    /// May elements live in the inline `T[N]`?
    private enum bool hasInline = (storage & Storage.inline) != 0;
    /// May this buffer allocate?
    private enum bool hasHeap = (storage & Storage.heap) != 0;
    /// Is copying disabled?
    private enum bool unique = (storage & Storage.unique) != 0;

    /**
    Whether a `const` element assigns to a mutable one: false for an element
    with mutable indirections, such as a struct holding a pointer or a handle.
    Such elements are appended only from mutable slices, and only a `unique`
    buffer holds them, since a copy-on-write copy reached through `const` would
    hand out mutable aliases of `const` data.
    */
    private enum bool constCopyable = is(typeof((ref T dst, ref const T src) { dst = src; }));

    /// Can an element be copied at all? A move-only one (`BUF19`) is moved
    /// in by `put` and relocated by growth; only a `unique` buffer holds it.
    private enum bool copyable = elementsCopy!T;

    /// Is an element moved through a move constructor (`this(T)`), when
    /// storage relocates it? Otherwise it moves bitwise.
    private enum bool movesByConstructor = __traits(hasMoveConstructor, T);

    // A struct that only wraps one gets a move constructor the compiler
    // generates `@disable`d: say so here, not deep in a relocation.
    static if (movesByConstructor && !__traits(isStaticArray, T))
        static assert(__traits(compiles, (ref T a) { T b = __rvalue(a); }), T.stringof
            ~ " cannot be moved: its move constructor is disabled (one a field needs is not"
            ~ " generated for it); give it one, `this(" ~ T.stringof ~ ")`");

    static if (movesByConstructor)
        static assert(moveConstructorIsSafe!T, T.stringof
            ~ " moves through a move constructor that is not `@safe`, which the buffer's"
            ~ " `@safe` appends and growth would call");

    // A move-only element moves through its move constructor or bitwise;
    // the legacy blit hook (DIP1014) is not run.
    static if (!copyable)
        static assert(!hasElaborateMove!T, T.stringof
            ~ " fixes itself up in `opPostMove`, a legacy hook: give it a move constructor `this("
            ~ T.stringof ~ ")`");

    static if (!unique)
        static assert(constCopyable, "a copy-on-write buffer needs elements that copy from `const`: "
            ~ T.stringof ~ " has mutable indirections; use a UniqueBuffer");

    // The slice `put` appends from: `const` where an element copies from it.
    static if (constCopyable)
        private alias Elements = const(T)[];
    else
        private alias Elements = T[];

    /**
    How many elements fit without allocating — `N`, named.

    A compile-time constant, unlike $(LREF Buffer.capacity), so it can size a
    static array that has to hold this buffer's contents. That is the one place
    the number would otherwise be repeated as a literal and drift.
    */
    enum size_t inlineCapacity = N;

    static if (hasInline)
        static assert(N > 0, "N must be greater than 0 for a policy with Storage.inline");
    else
        static assert(N == 0,
            "N is the inline capacity; a policy without Storage.inline must pass 0");

    // The copy-on-write instantiation this `unique` buffer promotes to (and,
    // symmetrically, the type `toShared` returns). Same field layout — only the
    // ownership discipline differs — so a heap block moves across for free.
    static if (unique && constCopyable)
        private alias Shared = Buffer!(T, N, cast(Storage)(storage & ~Storage.unique));

    private
    {
        // Length, and — where both residencies exist — where the elements are.
        //
        // The length alone cannot say: a buffer holding three elements may be
        // holding them inline, or on a block `reserve` sized for it before
        // anything was written. So the top bit of the length carries the
        // answer. It is free — the struct stays three words, and a buffer of
        // 2^63 elements is not a thing — and it is what lets `reserve`
        // pre-size a buffer that has not spilled yet (`BUF11`) and `clear`
        // keep the block it already has (`BUF15`). With only one residency the
        // discriminant is a constant or the block pointer, and no bit is spent.
        size_t _lenBits = 0;

        enum bool packsResidency = hasHeap && hasInline;
        static if (packsResidency)
            enum size_t heapFlag = ~(size_t.max >> 1);

        @property size_t _length() const scope @safe pure nothrow @nogc
        {
            static if (packsResidency)
                return _lenBits & ~heapFlag;
            else
                return _lenBits;
        }

        @property void _length(size_t n) scope @safe pure nothrow @nogc
        {
            static if (packsResidency)
            {
                assert(n < heapFlag, "Buffer: length overflows the arena");
                _lenBits = (_lenBits & heapFlag) | n;
            }
            else
                _lenBits = n;
        }

        static if (packsResidency)
            // Say where the elements live. Every caller sits beside a `_block`
            // assignment or a release — residency changes nowhere else.
            void setResidency(bool heap) scope @safe pure nothrow @nogc
            {
                _lenBits = heap ? (_lenBits | heapFlag) : (_lenBits & ~heapFlag);
            }
        else
            void setResidency(bool) scope @safe pure nothrow @nogc {}

        // `_inline` is deliberately NOT `= void`. For a `T` holding references
        // the untouched slots would be garbage pointers, which the conservative
        // scan of a stack- or GC-resident buffer would follow.
        static if (hasHeap)
            union
            {
                // `T[N]` is `T[0]` for a heap-only policy — zero bytes, so the
                // struct still costs one slice — which keeps `_length > N` a
                // correct discriminant and every growth path unchanged.
                T[N] _inline;                     // live iff !onHeap
                T[] _block;                       // capacity slots (ControlBlock prefix precedes them)
            }
        else
            // No union, so a slice of `_inline` is provably a reference to the
            // frame — which is what lets `-dip1000` reject escaping one.
            T[N] _inline;

        alias Allocator = BlockAllocator;

        static if (hasHeap)
            // The shared control block (logically-mutable metadata; valid iff onHeap).
            ref ControlBlock ctrl() const @system
                => Allocator.instance.prefix(cast(ubyte[]) _block);
    }

    @property const
    {
    @safe:
        /// Returns the number of elements in the buffer.
        size_t length() => _length;

        /// Supports `$` operator in slices.
        alias opDollar = length;

        /// Returns true if the buffer contains no elements.
        bool empty() => _length == 0;

        /// Returns true if the buffer is using heap-allocated storage.
        static if (hasHeap && !hasInline)
            // No inline slots to be in, so the block itself is the
            // discriminant. `@trusted` to read the overlapped field: `T[0]`
            // occupies no bytes, so nothing else can be live in it.
            bool onHeap() @trusted => _block !is null;
        else static if (hasHeap)
            bool onHeap() => (_lenBits & heapFlag) != 0;
        else
            bool onHeap() => false;

    @trusted:
        /// Returns the total capacity of the buffer.
        static if (hasHeap)
            size_t capacity() => onHeap ? _block.length : N;
        else
            size_t capacity() => N;   // `N` is the whole of it

        static if (!unique && hasHeap)
            /// Test-facing: shared reference count (0 while inline).
            private size_t refCount() =>
                onHeap ? ctrl().refCount : 0;
    }

    // ─────────────────────────────────────────────────────────────────────────
    // copy / assign / destroy
    // ─────────────────────────────────────────────────────────────────────────

    static if (unique)
    {
        // `unique` buffers are move-only: a sole owner cannot be copied, only
        // moved (or promoted with `toShared`). Disabling the copy constructors
        // and copy-assignment is what makes the append/grow path refcount-free.
        @disable this(ref inout Buffer);
        @disable this(ref const Buffer);
        @disable ref Buffer opAssign(ref const Buffer);

        // An element that moves through its own constructor (`BUF19`) moves
        // through it when the buffer holding it inline moves too. The
        // compiler generates no move constructor for a struct whose fields
        // overlap, as `_inline` and `_block` do, so the buffer declares one.
        static if (movesByConstructor)
            this(return scope Buffer rhs) @trusted
            {
                static if (hasHeap)
                {
                    if (rhs.onHeap)
                    {
                        _lenBits = rhs._lenBits;
                        _block = rhs._block;
                        rhs._block = null;
                        rhs._lenBits = 0;
                        rhs.resetInline();
                        return;
                    }
                }
                _lenBits = rhs._length;
                relocateElements(_inline[0 .. rhs._length], rhs._inline[0 .. rhs._length]);
                rhs._lenBits = 0;
            }
    }
    else
    {
        /**
         * Copy constructor (copy-on-write). An inline buffer copies its elements,
         * yielding an independent buffer. A heap buffer instead shares storage and
         * bumps the reference count; the shared block is cloned only when a mutable
         * copy is first written (see `ensureUniqueStorage`). Reaching a copy through
         * `const` (e.g. via `borrow`) is therefore a zero-clone read-only handle.
         */
        this(ref scope inout Buffer rhs) inout scope @trusted
        {
            // `inout` is assignable only inside an `inout` function, and
            // `copyElements` is not one — so the qualifier is cast off for the
            // copy. Sound here for the same reason the `const` overload below
            // casts: this object is under construction and nothing else can
            // observe its storage yet. The residency travels with the length
            // for the same reason: a shared block is shared, an inline buffer
            // is copied, and the bit says which this is.
            static if (hasHeap)
            {
                if (rhs.onHeap)
                {
                    this._lenBits = rhs._lenBits;
                    this._block = rhs._block;
                    ++this.ctrl().refCount;
                    return;
                }
            }
            this._lenBits = rhs._length;
            copyElements(cast(T[]) this._inline[0 .. rhs._length],
                cast(const(T)[]) rhs._inline[0 .. rhs._length]);
        }

        /// Build a mutable working copy from a `const` (e.g. borrowed) buffer.
        this(ref scope const Buffer rhs) scope @trusted
        {
            static if (hasHeap)
            {
                if (rhs.onHeap)
                {
                    _lenBits = rhs._lenBits;
                    _block = cast(T[]) rhs._block;
                    ++ctrl().refCount;
                    return;
                }
            }
            _lenBits = rhs._length;
            copyElements(_inline[0 .. rhs._length], rhs._inline[0 .. rhs._length]);
        }

        /// Copy assignment: release current storage, then share/copy from `rhs`.
        /// Accepts a `const` (e.g. borrowed) source — a heap source is shared (refcount
        /// bumped), an inline source is copied — mirroring the copy constructors.
        ref Buffer opAssign(ref scope const Buffer rhs) return scope @trusted
        {
            if (&this is &rhs)
                return this;

            static if (hasHeap)
            {
                if (rhs.onHeap)
                    ++rhs.ctrl().refCount; // acquire rhs before releasing self

                dropContents();

                if (rhs.onHeap)
                {
                    _lenBits = rhs._lenBits;
                    _block = cast(T[]) rhs._block;
                    return this;
                }
            }
            _lenBits = rhs._length;
            copyElements(_inline[0 .. rhs._length], rhs._inline[0 .. rhs._length]);
            return this;
        }
    }

    /// Move assignment from an rvalue: release current storage, then steal
    /// `rhs`'s storage (no refcount change — ownership transfers). `rhs` is
    /// neutralized so its destructor frees nothing.
    ref Buffer opAssign(scope Buffer rhs) return scope @trusted
    {
        static if (hasHeap)
        {
            dropContents();
            if (rhs.onHeap)
            {
                _lenBits = rhs._lenBits;
                _block = rhs._block;
                // Both discriminants: a policy with inline storage carries
                // residency in the length word, a heap-only one in the block.
                // Zeroing only the length left the latter's destructor freeing
                // the block this buffer had just taken.
                rhs._block = null;
                rhs._lenBits = 0;
                // Its inline slots are what the block wrote over them: not
                // elements, for its destructor to destroy (`BUF18`).
                rhs.resetInline();
                return this;
            }
        }
        _lenBits = rhs._length;
        relocateElements(_inline[0 .. rhs._length], rhs._inline[0 .. rhs._length]);
        rhs._lenBits = 0;
        return this;
    }

    static if (hasHeap)
        /// Destructor: drop this owner's reference; dispose heap memory at zero.
        // `releaseStorage` directly, not `clear`: for a heap-only policy `clear`
        // deliberately keeps the block, and this is the one place it must go.
        // The inline slots share a union with the block, and the language
        // destroys no union member: a buffer still inline destroys them here.
        ~this() @safe
        {
            static if (hasInline)
                if (!onHeap)
                    return destroyInline();
            releaseStorage(revertToInline: false);
        }

    // ─────────────────────────────────────────────────────────────────────────
    // element access — const path shares; mutable path clones if shared
    //
    // The mutable `opSlice`/`opIndex`/`front`/`back` overloads of a copy-on-write
    // policy clone a shared (heap, refcount > 1) block, so they trigger a
    // copy-on-write clone *even when you only read* the returned reference —
    // overload resolution cannot tell read from write. To share a heap buffer
    // without cloning, read through `const`/`borrow` (which select the const
    // overloads).
    // ─────────────────────────────────────────────────────────────────────────

    // Current element slice; element constness follows `this`. `return scope`: the
    // slice may alias `this` (inline storage), so `this` can't escape and the
    // result's lifetime is bounded by the buffer.
    private inout(T)[] view() inout return scope @trusted
    {
        static if (hasHeap)
            return onHeap ? _block[0 .. _length] : _inline[0 .. _length];
        else
            return _inline[0 .. _length];
    }

    // The element accessors below all return storage that may alias `this` (the
    // inline small-buffer or the shared heap block), so each is `return scope` —
    // the result is lifetime-bounded by the buffer, which lets `-dip1000` prove a
    // container that holds a `Buffer` and exposes `return scope` views over it
    // (e.g. `sparkles.tui.cell.Grid`) doesn't leak the storage. See the
    // `Buffer.unique.returnScopeContainer` regression test.
    @safe
    {
        /// Returns a read-only slice of all elements (shares storage).
        const(T)[] opSlice() const return scope => view();

        /// Returns a mutable slice of all elements (clones if shared).
        // Every mutable accessor funnels through here, so this is the one place
        // a write pays for copy-on-write. A `unique` buffer is its sole owner by
        // construction and an inline-only one owns its slots, so neither does
        // anything; a copy-on-write buffer tests its reference count inline and
        // calls out only to clone (`BUF16`).
        T[] opSlice() return scope
        {
            static if (hasHeap && !unique)
                if (onHeap && (() @trusted => ctrl().refCount)() != 1)
                    unshare();
            return view();
        }

        /// Returns a read-only sub-slice from `start` to `end`.
        const(T)[] opSlice(size_t start, size_t end) const return scope
        in (start <= end, "Invalid slice bounds: start > end")
        in (end <= _length, "Slice end out of bounds")
            => this[][start .. end];

        /// Returns a mutable sub-slice from `start` to `end` (clones if shared).
        T[] opSlice(size_t start, size_t end) return scope
        in (start <= end, "Invalid slice bounds: start > end")
        in (end <= _length, "Slice end out of bounds")
            => this[][start .. end];

        /// Returns a read-only reference to the element at the given index.
        ref const(T) opIndex(size_t index) const return scope
        in (index < _length, "Index out of bounds") => this[][index];

        /// Returns a mutable reference to the element at the given index.
        ref T opIndex(size_t index) return scope
        in (index < _length, "Index out of bounds") => this[][index];

        /// Returns a read-only reference to the first element.
        ref const(T) front() const return scope => this[0];

        /// Returns a mutable reference to the first element.
        ref T front() return scope => this[0];

        /// Returns a read-only reference to the last element.
        ref const(T) back() const return scope => this[$ - 1];

        /// Returns a mutable reference to the last element.
        ref T back() return scope => this[$ - 1];
    }

    // ─────────────────────────────────────────────────────────────────────────
    // mutation
    // ─────────────────────────────────────────────────────────────────────────

    /// Output range interface: appends a single element.
    // A buffer that may not allocate is deliberately NOT an output range:
    // `put` promises to accept what it is given, and a fixed capacity cannot.
    // Write into one with `tryWrite`, which reports overflow instead.
    static if (hasHeap)
    {
        void put(T element) scope @safe
        {
            // A move-only element is moved from this parameter itself,
            // by reference: a copy of it would leave the parameter owning
            // what the buffer took, for its destruction here to free.
            putOne(element);
        }

        /*
        The append proper.

        The parameter above is `in` — and so `scope` under `-preview=in` — only for
        an element type that carries no references. Where `T` does carry them,
        `scope` would be a promise the buffer cannot keep: it stores the element,
        which outlives the call, so a scope reference handed in would be escaping.
        Such a caller must own what it hands over, which is what taking `T` by value
        says.
        */
        /*
        Stores a move-only element into a slot, which holds a live value:
        `T.init`, or one a shrink left there (`BUF13`). That value is
        destroyed and the element moved in, as assignment would, but this
        also stores a `T` with `immutable` fields, which cannot be assigned.
        */
        static if (!copyable)
            private static void moveInto(ref T slot, ref T element) @trusted
            {
                static if (hasElaborateDestructor!T)
                    destroy!false(slot);
                moveConstruct(slot, element);
            }

        private void putOne()(auto ref T element) scope @safe
        {
            // Fast path: an inline buffer is always uniquely owned —
            // copy-on-write applies only to shared heap blocks — so append
            // straight into the inline slots and skip `ensureUniqueStorage`
            // (and its refcount work) entirely. This is the hot path for
            // output-range builders that never spill to the heap. `!onHeap`,
            // not `l < N` alone: a `reserve`d buffer holds few elements on a
            // block, and writing them inline would lose them.
            const l = _length;
            if (!onHeap && l < N)
            {
                static if (copyable)
                    (() @trusted { _inline[l] = element; })();
                else
                    (() @trusted => moveInto(_inline[l], element))();
                _length = l + 1;
                return;
            }
            // The same for a sole owner's block with a free slot: no block
            // to clone and nothing to grow, so nothing else to do. Not for
            // an element whose copies are observable (a postblit, a copy
            // constructor or an `opAssign`): the path below copies it as
            // growth does, and a block with room must store the same value.
            static if (unique && copyable && !hasElaborateCopyConstructor!T && !hasElaborateAssign!T)
            {
                if (onHeap && l < (() @trusted => _block.length)())
                {
                    (() @trusted { _block[l] = element; })();
                    _length = l + 1;
                    return;
                }
            }
            // A copy first: the element may be one of this buffer's own,
            // which growth would move. A move-only one cannot be.
            static if (copyable)
            {
                T tmp = element;
                T[] tail = ensureUniqueStorage(extraLen: 1);
                tail[0] = tmp;
            }
            else
            {
                T[] tail = ensureUniqueStorage(extraLen: 1);
                moveInto(tail[0], element);
            }
            _length = _length + 1;
        }

        // A slice is copied from, so a move-only element has no such `put`.
        static if (copyable)
        /// Output range interface: appends elements from a slice.
        void put(scope Elements elements) scope @trusted
        {
            const n = elements.length;
            if (n == 0)
                return;

            const oldLen = _length;
            const newLen = oldLen + n;

            static if (unique)
            {
                // Sole owner: no refcount to consult and no shared block to clone.
                const hasRoom = onHeap ? newLen <= _block.length : newLen <= N;
                if (hasRoom)
                {
                    // Existing storage already has the slots. Any source that
                    // aliases us lives in `[0 .. oldLen]`, disjoint from the
                    // `[oldLen .. newLen]` destination, so a plain copy is safe.
                    _length = newLen;
                    copyElements(this.view()[oldLen .. newLen], elements[]);
                    return;
                }

                // Growth needed: `ensureUniqueStorage` performs the inline->heap
                // transition or the in-place realloc, preserving `[0 .. oldLen]`. If
                // the source aliases that region it is preserved (and possibly
                // relocated) too, so we recover it from the grown block by its
                // offset rather than reading the now-stale `elements`.
                auto v = this.view();
                const overlaps = elements.aliasesRegion(v);
                const aliasStart = overlaps ? cast(size_t)(elements.ptr - v.ptr) : 0;

                T[] tail = ensureUniqueStorage(extraLen: n);
                copyElements(tail, overlaps ? _block[aliasStart .. aliasStart + n] : elements[]);
                _length = newLen;
                return;
            }
            else
            {
                // If the source aliases inline storage, preserve it before the union is
                // overwritten by the inline->heap transition.
                const overlapsInline = () @trusted {
                    return !onHeap && elements.aliasesRegion(_inline[0 .. oldLen]);
                }();

                // Fast path: the result stays inline (always uniquely owned) and the
                // source doesn't alias our live inline data — one bulk copy, no
                // `ensureUniqueStorage`/refcount work.
                if (!onHeap && newLen <= N && !overlapsInline)
                {
                    copyElements(_inline[oldLen .. newLen], elements[]);
                    _length = newLen;
                    return;
                }

                if (!onHeap && newLen > N && overlapsInline)
                {
                    static if (hasIndirections!T)
                        T[N] tmp;
                    else
                        T[N] tmp = void;
                    copyElements(tmp[0 .. elements.length], elements[]);
                    T[] tail = ensureUniqueStorage(extraLen: elements.length);
                    copyElements(tail, tmp[0 .. elements.length]);
                    _length = newLen;
                    return;
                }

                // If a unique heap block must grow while the source aliases it, keep the
                // old block alive until after the tail copy. `ensureUniqueStorage` then
                // takes the shared-clone path instead of reallocating underneath us.
                T[] retainedBlock;
                if (onHeap && newLen > _block.length
                    && ctrl().refCount == 1
                    && elements.aliasesRegion(cast(const(T)[]) _block))
                {
                    retainedBlock = _block;
                    ++ctrl().refCount;
                }

                T[] tail = ensureUniqueStorage(extraLen: elements.length);
                copyElements(tail, elements[]);
                _length = newLen;

                if (retainedBlock !is null)
                {
                    if (--Allocator.instance.prefix(retainedBlock).refCount == 0)
                    {
                        removeBlockRange(retainedBlock.ptr);
                        dispose(Allocator.instance, retainedBlock);
                    }
                }
            }
        }

        /// Appends a single element using `~=` operator.
        void opOpAssign(string op : "~")(T element) scope @safe
        {
            static if (copyable)
                put(element);
            else
                putOne(element); // by reference, as `put` does
        }

        /// Appends elements from a slice using `~=` operator.
        void opOpAssign(string op : "~")(scope Elements elements) scope @safe
        {
            put(elements);
        }

        /// Output range interface: appends every element of an input range whose
        /// elements are convertible to `T` (a `T[]` uses the bulk slice overload).
        /// Specializes on range capability: a contiguous (sliceable-to-`T[]`) range
        /// becomes one bulk copy, a known-length range pre-sizes to a single
        /// allocation, and any other input range falls back to amortized appends.
        void put(R)(R elements)
        if (isInputRange!R && is(ElementType!R : T) && !is(immutable R == immutable(T)[]))
        {
            static if (hasSlicing!R && is(typeof(elements[]) : const(T)[]))
                put(elements[]);
            else static if (hasLength!R)
            {
                const n = elements.length;
                if (n == 0)
                    return;
                const oldLen = _length;
                const newLen = oldLen + n;

                // `!onHeap`, not `oldLen <= N`: the two agree wherever there is
                // inline storage, but for a heap-only policy the length test
                // reads "empty", which is also what a freshly reserved buffer
                // looks like — and this path allocates a new block without
                // releasing the one already held.
                if (!onHeap && newLen > N)
                {
                    // inline -> heap transition: to prevent range elements that alias
                    // our inline storage from reading corrupted data, we must allocate
                    // the new block, fill it with the inline elements and range elements,
                    // and only then overwrite the union by assigning _block.
                    T[] nb = allocateBlock(roundedCapacity(newLen));
                    size_t i = oldLen;
                    foreach (e; elements)
                        nb[i++] = e;

                    moveInlineTo(nb);
                    setResidency(true);
                    _length = newLen;
                }
                else
                {
                    T[] tail = ensureUniqueStorage(extraLen: n);
                    size_t i;
                    foreach (e; elements)
                        tail[i++] = e;
                    _length = newLen;
                }
            }
            else
                foreach (e; elements)
                    put(e);
        }

        /// Appends every element of an input range using the `~=` operator.
        void opOpAssign(string op : "~", R)(R elements)
        if (isInputRange!R && is(ElementType!R : T) && !is(immutable R == immutable(T)[]))
        {
            put(elements);
        }

        /**
         * Sets the element count. Growing appends `T.init`-filled elements (one
         * storage growth); shrinking drops elements from the back and keeps the
         * storage, whichever it is (`BUF13`) — a buffer that has spilled to the
         * heap stays there until `clear` or the destructor, so a shrink costs
         * neither a copy back into the inline slots nor a free.
         */
        @property void length(size_t newLength) @trusted
        {
            if (newLength == _length)
                return;
            if (newLength > _length)
            {
                T[] tail = ensureUniqueStorage(extraLen: newLength - _length);
                static if (is(typeof(tail[] = T.init)))
                    tail[] = T.init;
                else // an `immutable` field: destroyed and emplaced instead
                    foreach (ref slot; tail)
                    {
                        static if (hasElaborateDestructor!T)
                            destroy!false(slot);
                        emplaceInitializer(slot);
                    }
                _length = newLength;
                return;
            }
            // The block stays: residency is recorded, not inferred, so a
            // shrink no longer has to move elements to keep the length and the
            // storage agreeing.
            _length = newLength;
        }

        /// Removes the last element.
        void popBack() @trusted
        in (_length > 0, "Cannot pop from empty buffer")
        {
            // The block stays, as for the `length` setter above.
            _length = _length - 1;
        }

        /**
         * Removes all elements (`BUF15`).
         *
         * `releaseStorage: true` — the default, and what a buffer whose work is
         * finished wants — also gives the heap block back, reverting an inline
         * policy to its inline slots. Pass `false` to keep the block: a builder
         * reused across iterations then allocates once and refills, which is
         * the whole point of having `reserve`d it.
         *
         * A policy without `Storage.inline` has nothing to revert to, so its
         * block survives either way and only the destructor releases it.
         */
        void clear(bool releaseStorage = true) scope @safe
        {
            static if (hasInline && hasHeap)
                if (releaseStorage)
                {
                    this.releaseStorage();
                    _lenBits = 0;
                    return;
                }
            _length = 0;
        }

    }

    static if (!hasHeap)
    {
        /**
         * Appends whatever `fn` writes, or nothing at all.
         *
         * The transactional counterpart to the free $(LREF tryWrite): the sink
         * writes into the slots $(I past) `length`, and `length` advances only
         * when everything fit. A buffer's value is `[0 .. length]`, so a write
         * that did not fit leaves the buffer exactly as it was. Returns `false`
         * in that case.
         *
         * This is the only way to write into a policy without `Storage.heap`,
         * which has no `put` because it cannot honour one.
         *
         * Two overloads, as for the free function: this one fixes the
         * delegate's attributes so a capturing callback stays `@nogc`; the
         * deduced one below accepts a callback that is not `@safe` and infers
         * its own safety from it. (`pure nothrow @nogc` are the buffer's own
         * attributes, so a callback must still be all three.)
         */
        bool tryWrite(scope void delegate(scope ref BoundedSink!T)
            @safe pure nothrow @nogc fn) @safe
        {
            auto written = _inline[_length .. N].tryWrite(fn);
            if (written is null)
                return false;
            _length = _length + written.length;
            return true;
        }

        /// ditto
        bool tryWrite(Dg)(scope Dg fn)
        if (!is(Dg : void delegate(scope ref BoundedSink!T) @safe pure nothrow @nogc))
        {
            auto written = _inline[_length .. N].tryWrite(fn);
            if (written is null)
                return false;
            _length = _length + written.length;
            return true;
        }

        /**
         * Replaces the value, or keeps the old one.
         *
         * Returns `false` when `source` does not fit, leaving this buffer
         * untouched — the whole-value counterpart to
         * $(LREF Buffer.tryWrite)'s transactional append. A caller that would
         * rather truncate should slice `source` itself; refusing is the
         * default because a fixed buffer usually holds something whose meaning
         * a silent truncation would change (a UTF-8 sequence, a path).
         */
        bool assign(scope const(T)[] source) scope @safe
        {
            if (source.length > N)
                return false;

            copyElements(_inline[0 .. source.length], source);
            _length = source.length;
            return true;
        }

        /**
         * Removes all elements.
         *
         * There is no storage to release — `N` is the whole capacity — so this
         * is the length reset alone. It is what makes a fixed buffer
         * rewritable: `clear` then $(LREF Buffer.tryWrite) builds a new value
         * in pieces, where $(LREF Buffer.assign) takes one already assembled.
         */
        void clear() scope @safe
        {
            _length = 0;
        }
    }

    /**
     * Content equality: the elements, not the storage.
     *
     * Compares `this[]` against `rhs[]`, so a buffer holding its elements
     * inline equals one holding the same elements on the heap, and capacity
     * beyond `length` — which may be uninitialised — never participates.
     */
    bool opEquals(size_t OtherN, Storage OtherStorage)(
        auto ref const Buffer!(T, OtherN, OtherStorage) rhs) const @safe
        => this[] == rhs[];

    /// ditto — for elements that compare to a `bool`: a vector's `==` is a
    /// mask, and a buffer of them is still a buffer.
    static if (is(typeof((const(T)[] a, const(T)[] b) { bool e = a == b; })))
        bool opEquals(scope const(T)[] rhs) const @safe => this[] == rhs;

    /**
     * Ensures the buffer has at least `newCapacity` slots.
     *
     * This is how a buffer is sized before use, for every policy that can
     * reach the heap: a request larger than the inline slots moves the buffer
     * there immediately, however few elements it holds, and the block then
     * persists across `popBack`, a shrinking `length` and
     * `clear(releaseStorage: false)` until the destructor. One `reserve` serves
     * every reuse.
     *
     * Without `Storage.heap` there is nowhere to grow to, and this is a no-op.
     */
    void reserve(size_t newCapacity) @safe
    {
        static if (!hasHeap)
            return; // nowhere to grow to; `N` is the whole capacity
        else
        {
            if (newCapacity <= capacity)
                return; // already large enough — don't clone a shared block needlessly
            // Deliberately reached while still inline: a `HeapBuffer` has no `N`
            // to raise, so this is the only way to size one before use.
            ensureUniqueStorage(minCapacity: newCapacity);
        }
    }

    static if (hasHeap && unique)
    {
        /**
         * Gives back the heap slots past `length`: a buffer done growing then
         * holds exactly what it holds. Growth rounds capacity up to a power of
         * two, so a value kept long after it was built (a prepared paragraph of
         * a long history) can otherwise carry up to half its block unused.
         *
         * The block is reallocated to `length` slots and may move; an empty
         * buffer gives its block back as `clear` does. Inline storage and
         * shared blocks are left alone. Appending afterwards grows as usual.
         */
        void shrinkToFit() scope @safe
        {
            if (!onHeap || capacity == _length)
                return;
            if (_length == 0)
            {
                releaseStorage(); // even a heap-only policy, which `clear` keeps the block of
                static if (hasInline)
                    _lenBits = 0;
                return;
            }
            // The slots past `length` still hold what a shrinking `length`
            // left there, for the block's disposal to destroy; both paths
            // below give them back without it.
            static if (hasElaborateDestructor!T)
                foreach (ref dropped; (() @trusted => _block[_length .. $])())
                    destroy!false(dropped);
            // A move constructor must see the move, as `realloc` would not let it.
            static if (hasIndirections!T || movesByConstructor)
            {
                // `realloc` would move the elements out of the GC root before
                // the new block is one (see `reallocateBlock`), so the new
                // block is allocated and registered first. The kept elements
                // are then MOVED into it bit for bit — not assigned, which
                // would run an `opAssign` or postblit on a value that only
                // changes address — and the old block is freed without the
                // destruction `dispose` would run over the moved-from slots.
                T[] nb = allocateBlock(_length);
                () @trusted {
                    import core.stdc.string : memcpy;

                    static if (movesByConstructor)
                        foreach (i; 0 .. _length)
                            moveOut(nb[i], _block[i]);
                    else
                        memcpy(cast(void*) nb.ptr, cast(const void*) _block.ptr,
                            _length * T.sizeof);
                    removeBlockRange(_block.ptr);
                    Allocator.instance.deallocate(cast(void[]) _block);
                    _block = nb;
                }();
            }
            else
            {
                const ok = () @trusted {
                    void[] raw = _block;
                    if (!Allocator.instance.reallocate(raw, _length * T.sizeof))
                        return false;
                    _block = cast(T[]) raw;
                    return true;
                }();
                if (!ok)
                    assert(false, "Buffer: reallocation failed");
            }
        }
    }

    static if (!unique)
    {
        /**
         * Returns a `const`, storage-sharing handle to this buffer — the
         * producer-builds-then-many-readers handoff. Reading through the result (or
         * its copies) never clones, since nothing can mutate through `const`.
         *
         * Like Rust's `Borrow`, this is the read side of the copy-on-write type — but
         * unlike a Rust borrow it is an $(I owner): it bumps the reference count and
         * keeps the heap block alive independently of the source (closer to
         * `Rc::clone` than a lifetime-bound `&`). `const x = buf;` is equivalent;
         * `borrow` simply names the handoff and works in expression position.
         *
         * See_Also: $(LREF Buffer.toOwned) for the inverse (an independent,
         * uniquely-owned mutable copy).
         */
        const(Buffer) borrow() const @safe => this;

        /**
         * Returns an independent, uniquely-owned mutable copy, eagerly detached from
         * any shared block (Rust's `ToOwned`/`Cow::into_owned`). The result shares
         * with no one — its reference count is 1 — so later mutations never pay a
         * copy-on-write clone, and it is unaffected by writes to the source.
         *
         * Plain copy construction (`auto b = a;`) is the lazy counterpart: it shares
         * a heap block and clones only on the first write. `toOwned` forces that
         * clone up front.
         */
        Buffer toOwned() const @safe
        {
            Buffer copy = this; // shares (heap) or copies (inline)
            static if (hasHeap)
                copy.ensureUniqueStorage(); // force a private block if shared
            return copy;
        }
    }
    else
    {
        // A copy-on-write buffer hands out `const` copies; elements that do not
        // copy from `const` would leak mutable aliases through them.
        static if (constCopyable)
        {
        /**
         * Consumes this `unique` buffer and returns an equivalent copy-on-write
         * `SharedBuffer!(T, N)` that can be shared/borrowed. This is the bridge from
         * the refcount-free build phase to the many-readers handoff: build mutably
         * under `unique` (no per-append uniqueness checks), then `toShared` once and
         * hand out `const` copies.
         *
         * The heap block transfers directly — no reallocation and no element copy —
         * because both instantiations share the same affix layout; an inline buffer
         * copies its (small) inline elements. Afterwards this buffer is left empty
         * (it no longer owns the storage).
         *
         * See_Also: $(LREF Buffer.toOwned) / $(LREF Buffer.borrow) on the
         * returned copy-on-write buffer.
         */
        Shared toShared() @trusted
        {
            Shared result;
            static if (hasHeap)
            {
                if (onHeap)
                {
                    // The residency travels with the length: the two
                    // instantiations differ only in ownership discipline, so
                    // the word means the same thing in both.
                    result._lenBits = _lenBits;
                    result._block = _block; // transfer ownership (refCount already 1)
                    _block = null; // relinquish: our destructor must not free the block
                    _lenBits = 0;
                    resetInline(); // nor destroy what the block wrote over the slots (`BUF18`)
                    return result;
                }
            }
            // Inline elements are copied; there is no block to hand over.
            result._lenBits = _length;
            copyElements(result._inline[0 .. _length], _inline[0 .. _length]);
            _lenBits = 0;
            return result;
        }
        }
    }
} // pure nothrow @nogc

    static if (is(immutable(T) == immutable(char)))
    {
        /**
         * Formats this character buffer for pretty-printing as an escaped,
         * quoted string with optional syntax coloring.
         *
         * Intercepts `prettyPrint` via the `writePretty` DbI presentation protocol.
         */
        void writePretty(Writer, Opts)(ref Writer writer, in Opts opts, ushort depth = 0) const
        {
            import sparkles.base.term_style : Style;
            import sparkles.base.text.writers : writeStyledValue;

            static struct BufferPrettyHook
            {
                enum escapeStrings = true;

                Style styleOf(V)(in V val) const @safe pure nothrow @nogc
                {
                    return Style.cyan;
                }
            }

            static if (__traits(hasMember, Opts, "colored"))
                const bool colored = opts.colored;
            else
                const bool colored = false;

            writeStyledValue(writer, this[], BufferPrettyHook.init, colored);
        }

        /// ditto
        void writePretty(Writer)(ref Writer writer) const
        {
            import sparkles.base.prettyprint : PrettyPrintOptions;

            this.writePretty(writer, PrettyPrintOptions!void.plainText, 0);
        }
    }

pure nothrow @nogc
{
    // ─────────────────────────────────────────────────────────────────────────
    // private helpers
    // ─────────────────────────────────────────────────────────────────────────

    static if (hasHeap)
    {
    /**
    Whether a fresh block must be written before the buffer may use it —
    the predicate $(LREF Buffer.reserve)'s cost turns on, named so it can be
    asserted rather than trusted to a comment.

    Three things make an untouched slot unsafe, and `__traits(isPOD)` is not
    the test for any of them (a `SumType` is POD and fails two):

    $(UL
        $(LI an elaborate ASSIGN — writing a slot for the first time still
            reads what was there, since `opAssign` destroys the old value
            before replacing it. A `SumType` destroys through its tag, and a
            tag read out of recycled bytes names whichever member those bytes
            spell.)
        $(LI an elaborate DESTRUCTOR, which `dispose` runs over the whole
            block. Implied by the assign clause today — D gives a struct with
            a destructor elaborate assignment too — and stated anyway,
            because the two are separate questions.)
        $(LI indirections. The block is registered as a GC root, so an
            untouched slot is a garbage pointer a conservative scan follows.)
    )
    */
    private enum bool blockNeedsInit = hasIndirections!T
        || hasElaborateAssign!T || hasElaborateDestructor!T;

    // Allocate a heap block for `blockCapacity` elements (refCount 1).
    //
    // Capacity beyond `length` is not part of the buffer's value (`BUF9`), so
    // there is nothing to initialise it TO — and initialising it anyway is not
    // free: `makeArray` writes `T.init` over every slot, which turns a
    // `reserve` of 9M cells into a 72 MB memset and 18k first-touch faults
    // before the caller has written a thing. That cost more than the growth
    // path it was meant to replace, because `realloc` on a large block moves
    // pages with `mremap` instead of faulting them in.
    //
    private static T[] allocateBlock(size_t blockCapacity) @trusted
    {
        // `makeArray` checks this product; the raw path below would wrap it
        // and hand back a block smaller than the capacity it records.
        assert(blockCapacity <= size_t.max / T.sizeof, "Buffer: capacity overflow");
        static if (!blockNeedsInit)
        {
            auto raw = Allocator.instance.allocate(blockCapacity * T.sizeof);
            T[] b = cast(T[]) raw;
        }
        else
            T[] b = makeArray!T(Allocator.instance, blockCapacity);
        assert(b !is null, "Buffer: allocation failed");
        Allocator.instance.prefix(b).refCount = 1;
        addBlockRange(b);
        return b;
    }

        // Grow the heap block to `capacity` slots, keeping the GC root in step.
        //
        // `expandArray` falls through to `reallocate` here (the affix allocator over
        // `Mallocator` has no `expand`), so the block may MOVE — and its length
        // changes even when it does not.
        //
        // For a `T` with indirections that is not acceptable: `realloc` moves the
        // elements into memory the collector does not scan and frees the old block
        // before the new one could be registered, and any thread's allocation can
        // turn that window into a collection — the strings a buffer holds vanish
        // under it. So that case allocates (and registers) the new block first,
        // copies, and only then drops the old root and frees the old block. A
        // pointer-free `T` has no root to keep and reallocates in place —
        // unless the block holds no elements, as after `clear(releaseStorage:
        // false)`: `realloc` would copy the whole dead block, so it is
        // replaced instead.
        private void reallocateBlock(size_t capacity) scope @safe
        {
            // `realloc` moves the elements bitwise, which a move
            // constructor must see instead.
            static if (!hasIndirections!T && !movesByConstructor)
                const replace = _length == 0;
            else
                enum replace = true;
            if (replace)
            {
                T[] nb = allocateBlock(capacity);
                () @trusted {
                    relocateElements(nb[0 .. _length], _block[0 .. _length]);
                    removeBlockRange(_block.ptr);
                    dispose(Allocator.instance, _block);
                    _block = nb;
                }();
            }
            else
            {
                const ok = (() @trusted =>
                    Allocator.instance.expandArray(
                        _block, capacity - _block.length
                    )
                )();
                if (!ok)
                    assert(false, "Buffer: reallocation failed");
            }
        }

        /*
        Register a heap block as a GC root, for a `T` that carries references.

        The block comes from `Mallocator`, which the collector does not scan. An
        element holding the $(I only) reference to GC memory would therefore let
        that memory be collected while the buffer still points at it — so without
        this, `SharedBuffer!(T, N)` is simply unsafe for any `T` with indirections,
        which is why `DrawOp` streams have had to use a GC array.

        `GC.addRange`/`removeRange` are `nothrow @nogc` but not `pure`, and this
        struct's methods are. Casting the purity in is sound for the same reason
        druntime does it for `pureMalloc`: registering a root changes only whether
        the collector may reclaim memory, which no pure computation can observe.

        Registration is per $(I block), not per owner: a shared block is registered
        once by whoever allocated it and unregistered once by whoever disposes it,
        so reference counting needs no help here. A block moved between owners
        (`toShared`) keeps its registration, since the address does not change.
        */
        private static void addBlockRange(scope T[] b) @trusted
        {
            static if (hasIndirections!T)
                if (b.length)
                    pureGcAddRange(b.ptr, b.length * T.sizeof, null);
        }

        /// ditto
        private static void removeBlockRange(const(void)* p) @trusted
        {
            static if (hasIndirections!T)
                if (p !is null)
                    pureGcRemoveRange(p);
        }

        static if (!unique)
            // The mutable accessors' slow path: this block is shared, so clone it.
            // Outlined, so the accessors inline to a test of the reference count.
            pragma(inline, false)
            private void unshare() scope @safe
            {
                ensureUniqueStorage();
            }

        // Ensure this buffer has unique mutable storage with room for `extraLen`
        // additional elements (and at least `minCapacity` total slots). `_length`
        // is deliberately unchanged; callers fill the returned tail and then commit.
        // `return`: the returned tail may alias `this` (the inline small-buffer), so
        // the mutable `opSlice`/`opIndex` that call it stay valid on a `scope this`
        // (e.g. a container exposing `return scope` views — see the regression test).
        private T[] ensureUniqueStorage(size_t extraLen = 0, size_t minCapacity = 0) return scope @safe
        {
            const oldLen = _length;
            const newLen = oldLen + extraLen;

            static if (hasInline)
            {
                // `minCapacity` is what `reserve` asks with: a request larger
                // than the inline slots must fall through and allocate even
                // though the elements would still fit inline. That is the whole
                // of `BUF11` for a policy that has both residencies.
                if (!onHeap && newLen <= N && minCapacity <= N)
                    return (() @trusted => _inline[oldLen .. newLen])();
            }
            else
            {
                // `N` is 0, so the test above would swallow every call — and a
                // policy with no inline storage has nothing to fit into. With a
                // block already held, fall through even for a zero-length
                // request: a shared block still has to be cloned (`toOwned`).
                if (newLen == 0 && minCapacity == 0 && !onHeap)
                    return null;
            }

            const needed = max(newLen, minCapacity);

            static if (unique)
            {
                // Sole owner by construction — no reference count to read, never a
                // clone. A block with room is the common case: return its tail
                // before rounding a capacity nothing will allocate.
                if (onHeap && needed <= this.capacity)
                    return (() @trusted => _block[oldLen .. newLen])();
            }

            const capacity = roundedCapacity(needed);

            static if (unique)
            {
                if (!onHeap)
                {
                    // inline -> heap: allocate a fresh block and move the inline
                    // elements into it before the union is repurposed as `_block`.
                    T[] nb = allocateBlock(capacity);
                    moveInlineTo(nb);
                    setResidency(true);
                    return nb[oldLen .. newLen];
                }
                // Already on the heap: grow in place when too small.
                if (needed > this.capacity)
                {
                    reallocateBlock(capacity);
                }
                return (() @trusted => _block[oldLen .. newLen])();
            }
            else
            {
                const rc = this.refCount;
                if (rc == 1)
                {
                    if (needed > this.capacity)
                    {
                        reallocateBlock(capacity);
                    }
                    return (() @trusted => _block[oldLen .. newLen])();
                }

                // Reached both to clone a shared block and to leave the inline
                // slots for the first time (`refCount` reads 0 while inline, so
                // the `rc == 1` fast path above is heap-only by construction).
                T[] newBlock = allocateBlock(max(this.capacity, capacity));
                static if (hasInline)
                    if (!onHeap)
                    {
                        moveInlineTo(newBlock);
                        setResidency(true);
                        return newBlock[oldLen .. newLen];
                    }
                copyElements(newBlock[0 .. oldLen], this.view);
                () @trusted {
                    if (rc > 1) --ctrl().refCount;
                    _block = newBlock;
                }();
                setResidency(true);
                return newBlock[oldLen .. newLen];
            }
        }

        // Drop this owner's heap reference. If refCount hits 0, destroy and free the
        // block. Nulls `_block` so no dangling/aliased pointer survives in the union
        // (callers reset `_length` and/or reassign `_block` afterwards).
        //
        // The block overwrote the inline slots, so a buffer that lives on
        // (`clear`, `shrinkToFit`, an assignment) gets them back as `T.init`
        // objects: the next append assigns over them, and an assignment reads
        // what it replaces. Only the destructor, which never reads them
        // again, passes `revertToInline: false`.
        private void releaseStorage(bool revertToInline = true) @trusted
        {
            if (!onHeap)
                return;
            static if (unique)
            {
                removeBlockRange(_block.ptr); // before the memory goes back
                dispose(Allocator.instance, _block); // sole owner: free outright
            }
            else if (--ctrl().refCount == 0)
            {
                removeBlockRange(_block.ptr);
                dispose(Allocator.instance, _block);
            }
            _block = null;
            setResidency(false);
            if (revertToInline)
                resetInline();
        }

        // Makes the inline slots `T.init` objects again, without reading
        // them: they hold what a block wrote over them, or elements already
        // destroyed or relocated. Whoever leaves the heap without disposing
        // of its own inline elements calls this, so that the inline slots
        // hold live `T`s whenever the buffer is inline (`BUF18`).
        private void resetInline() scope @trusted
        {
            static if (hasInline && blockNeedsInit)
                foreach (ref slot; _inline)
                    emplaceInitializer(slot);
        }

        // Gives up what this buffer holds before it takes another's: the
        // block, or the inline elements, destroyed and reset to `T.init`.
        private void dropContents() scope @trusted
        {
            if (onHeap)
                return releaseStorage();
            static if (hasInline)
            {
                destroyInline();
                resetInline();
            }
        }

        // Every inline slot holds a live `T` while the buffer is inline —
        // `T.init`, an element, or one `popBack` left behind for the next
        // assignment to destroy — and the union hides them from the
        // language's own destruction. These two are the only ways out:
        // the destructor, and the move to the heap. A heap-only policy's
        // `_inline` is `T[0]`, which leaves nothing for either to do.
        private void destroyInline() scope @trusted
        {
            static if (hasElaborateDestructor!T)
                foreach (ref slot; _inline)
                    destroy!false(slot);
        }

        // Inline -> heap: the elements MOVE into `nb` (a bitwise
        // relocation, as a D value may always be moved), so no copy is
        // left behind for nobody to destroy; the slots past them are
        // destroyed. The union is the block's from here on.
        private void moveInlineTo(T[] nb) scope @trusted
        in (nb.length >= _length)
        {
            const n = _length;
            static if (__traits(isPOD, T))
                copyElements(nb[0 .. n], _inline[0 .. n]);
            else
            {
                if (n)
                {
                    import core.stdc.string : memcpy;

                    // A move constructor moves each, before the block
                    // overwrites the slots they came from.
                    static if (__traits(hasMoveConstructor, T))
                        foreach (i; 0 .. n)
                            moveOut(nb[i], _inline[i]);
                    else
                        memcpy(cast(void*) nb.ptr, cast(const void*) _inline.ptr, n * T.sizeof);
                }
                static if (hasElaborateDestructor!T)
                    foreach (ref slot; _inline[n .. N])
                        destroy!false(slot);
            }
            _block = nb;
        }
    }
} // pure nothrow @nogc
}

///
// ─────────────────────────────────────────────────────────────────────────────
// Reference-bearing elements
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    // An element type with an indirection — the case the buffer could not hold
    // safely before: the heap block is not GC-scanned, and the inline slots were
    // `void`-initialized.
    private struct Payload
    {
        string text;
        int tag;
    }
}

@("Buffer.indirections.inlineSlotsAreInitialized")
@safe pure nothrow @nogc
unittest
{
    // Untouched inline slots must read as `T.init`, not as whatever the stack
    // held. A garbage `string` here is a pointer the conservative collector
    // would follow.
    Buffer!(Payload, 4) buf;
    buf ~= Payload("one", 1);
    assert(buf.length == 1);
    assert(buf[0] == Payload("one", 1));

    // Growing into a slot that was never written yields an initialized element.
    buf.length = 3;
    assert(buf[1] == Payload.init && buf[2] == Payload.init);
}

@("Buffer.indirections.stillNogc")
@safe pure nothrow @nogc
unittest
{
    // Rooting the block must not cost the buffer its attributes: `GC.addRange`
    // is `nothrow @nogc`, and the purity cast is what keeps this instantiation
    // usable from `pure` code at all.
    Buffer!(Payload, 2) buf;
    foreach (i; 0 .. 16)
        buf ~= Payload("x", i);
    assert(buf.onHeap && buf.length == 16);
    assert(buf[15].tag == 15);
}

@("Buffer.indirections.heapElementsSurviveCollection")
@system
unittest
{
    import core.memory : GC;
    import std.conv : text;

    enum count = 64;

    Buffer!(Payload, 2) buf;
    foreach (i; 0 .. count)
        buf ~= Payload(text("payload-", i), i); // freshly GC-allocated each time
    assert(buf.onHeap, "the test is about the heap block, not the inline slots");

    // The buffer now holds the only references to those strings. Without the
    // block registered as a root the collector cannot see them, and the memory
    // is free to be handed out again.
    GC.collect();

    // Churn the heap so anything actually reclaimed is overwritten rather than
    // merely dangling — a dangling pointer to intact memory would still compare
    // equal and let the bug pass unnoticed.
    string[] churn;
    foreach (i; 0 .. 4096)
        churn ~= text("churn-", i);
    assert(churn.length == 4096);

    foreach (i; 0 .. count)
    {
        assert(buf[i].tag == i);
        assert(buf[i].text == text("payload-", i),
            "element text was collected or overwritten");
    }
}

@("Buffer.indirections.survivesCopyOnWriteAndTransfer")
@system
unittest
{
    import core.memory : GC;
    import std.conv : text;

    Buffer!(Payload, 2) a;
    foreach (i; 0 .. 32)
        a ~= Payload(text("a-", i), i);

    // A copy shares the block; writing through it clones, and the clone is a
    // separate allocation that needs its own root.
    auto b = a;
    b ~= Payload(text("b-", 0), 99);
    assert(a.length == 32 && b.length == 33);

    // A `unique` buffer's block transfers to the shared world without
    // reallocating, so its registration must travel with it — registered once
    // by the allocation, dropped once by whoever disposes it.
    UniqueBuffer!(Payload, 2) u;
    foreach (i; 0 .. 32)
        u ~= Payload(text("u-", i), i);
    auto shared_ = u.toShared();

    GC.collect();

    foreach (i; 0 .. 32)
    {
        assert(a[i].text == text("a-", i));
        assert(b[i].text == text("a-", i));
        assert(shared_[i].text == text("u-", i));
    }
    assert(b[32].text == "b-0");
}

@("Buffer.indirections.pointerFreeLayoutUnchanged")
@safe pure nothrow @nogc
unittest
{
    // The cost is paid only where it buys something: an element type without
    // indirections keeps the `void`-initialized inline storage and the
    // three-word layout the default `N` is chosen for.
    static assert(!hasIndirections!char && !hasIndirections!int);
    static assert(Buffer!char.sizeof == 3 * size_t.sizeof);
    static assert(Buffer!int.sizeof == 3 * size_t.sizeof);
    static assert(Buffer!long.sizeof == 3 * size_t.sizeof);

    Buffer!(char, 16) buf;
    buf ~= "unchanged";
    assert(buf[] == "unchanged");
}

@("Buffer.heap.keepsTheElementsAlignment")
@safe pure nothrow @nogc
unittest
{
    // An `align(16)` element (a `float4`) sat 8 bytes past a 16-byte boundary
    // while the reference count in front of the heap block was a bare
    // `size_t`; an aligned SSE load of it faulted.
    static struct Wide { align(16) float[4] v; }
    UniqueBuffer!Wide buf;
    buf.reserve(100);
    foreach (i; 0 .. 3)
        buf ~= Wide.init;
    assert(buf.onHeap);
    assert(cast(size_t) &buf[0] % Wide.alignof == 0);
}

@("Buffer.tour")
@safe pure nothrow @nogc
unittest
{
    // A `Buffer` starts empty and inline — no heap allocation yet.
    Buffer!(int, 4) buf;
    assert(buf.empty && !buf.onHeap && buf.capacity == 4);

    // Append single elements or slices; it is also an output range (`put`).
    buf ~= 1;
    buf ~= [2, 3];
    buf.put(4);
    assert(buf[] == [1, 2, 3, 4] && !buf.onHeap);

    // Overflowing the inline capacity transparently moves to the heap.
    buf ~= 5;
    assert(buf.onHeap && buf.capacity >= 5);

    // Index, sub-slice, front/back, and `$`.
    assert(buf[0] == 1 && buf[$ - 1] == 5);
    assert(buf[1 .. 3] == [2, 3]);
    assert(buf.front == 1 && buf.back == 5);

    // popBack/clear shrink it. The block stays through a shrink; `clear` gives
    // it back, unless asked to keep it for the next fill.
    buf.popBack();
    assert(buf[] == [1, 2, 3, 4] && buf.onHeap);
    buf.clear(releaseStorage: false);
    assert(buf.empty && buf.onHeap && buf.capacity >= 5);
    buf.clear();
    assert(buf.empty && !buf.onHeap);

    // ── Copy-on-write ────────────────────────────────────────────────────────
    Buffer!(int, 2) a;
    a ~= iota(5);            // [0, 1, 2, 3, 4], now on the heap
    assert(a.refCount == 1);         // sole owner

    // `borrow()` hands out a const, storage-sharing reader: no element copy,
    // just a bumped reference count. Reading through `const` never clones.
    const reader = a.borrow;
    assert(a.refCount == 2);         // `a` and `reader` share one block
    assert(reader[] == [0, 1, 2, 3, 4] && a.refCount == 2);

    // A *mutable* copy shares too — the clone is deferred to the first write.
    auto b = a;
    assert(a.refCount == 3);         // a, reader, b
    b ~= 5;                          // copy-on-write: b detaches here
    assert(b[] == [0, 1, 2, 3, 4, 5]);          // b is independent
    assert(reader[] == [0, 1, 2, 3, 4]);        // original intact (const read)
    assert(a.refCount == 2);         // a and reader still share it

    // Nuance: the *mutable* accessors clone even when you only read — overload
    // resolution cannot tell a read from a write. A mutable read of the shared
    // `a` detaches it from `reader`; reach through `const`/`borrow` to avoid it.
    auto s = a[];                    // mutable opSlice → clones, just from a read
    assert(s == [0, 1, 2, 3, 4] && a.refCount == 1);   // `a` now owns its block

    // `toOwned()` eagerly detaches: an independent, uniquely-owned copy sharing
    // with nobody, so its later writes never pay a copy-on-write clone.
    auto owned = reader.toOwned();
    assert(owned.refCount == 1);     // detached up front
    owned ~= 9;                      // already unique → no clone
    assert(owned[] == [0, 1, 2, 3, 4, 9]);
    assert(reader[] == [0, 1, 2, 3, 4]);        // reader untouched
}

/**
Checks an output-range `toString` implementation against expected text.

This helper is intended for unit tests of types that expose
`void toString(Writer)(ref Writer w)`. It renders into a $(LREF Buffer)
so passing tests can run without GC allocation.

Params:
    value    = Value whose `toString` overload is tested.
    expected = Expected rendered text.
    file     = Source file for assertion reporting.
    line     = Source line for assertion reporting.

Throws: `AssertError` if the rendered text does not match `expected`.
*/
void checkToString(T, size_t outputBufferSize = 1024, size_t errorBufferSize = 1024)(
    auto ref T value,
    const(char)[] expected,
    string file = __FILE__,
    size_t line = __LINE__,
)
{
    Buffer!(char, outputBufferSize) buf;
    value.toString(buf);
    assertRendered!errorBufferSize("toString mismatch", buf[], expected, file, line);
}

/// Like $(LREF checkToString), but for a free writer expression rather than
/// a `toString` method. `render` is a callable taking
/// `ref Buffer!(char, outputBufferSize)`; its output is compared to
/// `expected` with the same recycled-`AssertError` diff on mismatch (so the
/// caller stays `@safe pure nothrow @nogc`):
/// ---
/// checkWriter!((ref b) => writeIntegerPadded(b, 7, 3))("007");
/// ---
void checkWriter(alias render, size_t outputBufferSize = 1024,
    size_t errorBufferSize = 1024)(
    const(char)[] expected,
    string file = __FILE__,
    size_t line = __LINE__,
)
{
    Buffer!(char, outputBufferSize) buf;
    render(buf);
    assertRendered!errorBufferSize("rendered output mismatch", buf[], expected, file, line);
}

/**
Compares rendered bytes against expected text and fails with a readable diff.

The comparison helper behind $(LREF checkToString) and $(LREF checkWriter), and
usable directly whenever a test already has the rendered bytes in hand — a
grid painted into a cell buffer, a frame captured from a recording backend —
and only wants the diff-on-mismatch reporting:
---
assertRendered("frame mismatch", frame.text, expectedFrame);
---
Rendering into a $(LREF Buffer) is what keeps a passing test
`@safe pure nothrow @nogc`; the failure path allocates nothing either, so the
attribute set survives into the assertion.

$(B Failure mode follows the build.) With exceptions available this throws a
recycled `AssertError` carrying the diff, attributed to `file`/`line`. Under
`-betterC` (`version (D_Exceptions)` is off) `throw` is illegal, so the same
message goes through `assert(false, …)` — which the test runner compiles with
`-checkaction=C`, so it reaches C's `assert` and aborts. C's `assert` prints
its own call site rather than `file`/`line`, so those are folded into the
message text instead.

Params:
    errorBufferSize = Inline capacity, in `char`s, of the diff buffer. A
        message longer than this spills to the heap rather than truncating.
    header   = Short label for what mismatched, e.g. `"toString mismatch"`.
    actual   = The rendered bytes.
    expected = The bytes `actual` should equal.
    file     = Source file for assertion reporting.
    line     = Source line for assertion reporting.

Throws: `AssertError` if `actual` differs from `expected`. Under `-betterC`,
        aborts through C's `assert` instead.

See_Also: $(LREF checkToString), $(LREF checkWriter)
*/
void assertRendered(size_t errorBufferSize = 1024)(
    const(char)[] header,
    const(char)[] actual,
    const(char)[] expected,
    string file = __FILE__,
    size_t line = __LINE__,
)
{
    if (actual == expected)
        return;

    Buffer!(char, errorBufferSize) errBuf;

    version (D_Exceptions) {}
    else
    {
        // C's `assert` reports the `assert(false, …)` site — this module —
        // rather than the caller, so carry the caller's location in the text.
        import sparkles.base.text.writers : writeInteger;

        errBuf.put(file);
        errBuf.put(':');
        writeInteger(errBuf, line);
        errBuf.put(": ");
    }

    errBuf.put(header);
    errBuf.put(":\nExpected:\n");
    errBuf.put(expected);
    errBuf.put("\nActual:\n");
    errBuf.put(actual);

    version (D_Exceptions)
    {
        import core.exception : AssertError;
        import sparkles.base.lifetime : recycledErrorInstance;

        // @trusted only here: recycledErrorInstance is @system (it parks the
        // Error object in a static buffer).
        () @trusted {
            throw recycledErrorInstance!AssertError(errBuf[], file, line);
        }();
    }
    else
    {
        // C's `assert` takes a `const char*`, so the message must carry its own
        // terminator — a bare slice leaves the C library reading whatever
        // follows the buffer into its diagnostic.
        errBuf.put('\0');
        assert(false, errBuf[]);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Unit Tests
// ─────────────────────────────────────────────────────────────────────────────

@("Buffer.basic.creation")
@safe pure nothrow @nogc
unittest
{
    // By default, N fills the slice-sized union exactly, so the struct stays
    // three words wide for any T (16 chars / 4 ints / 2 longs inline).
    {
        static assert(Buffer!char.sizeof == 3 * size_t.sizeof);
        static assert(Buffer!int.sizeof == 3 * size_t.sizeof);
        static assert(Buffer!long.sizeof == 3 * size_t.sizeof);
        Buffer!int buf;
        assert(buf.length == 0);
        assert(buf.empty);
        assert(buf.capacity == (ubyte[]).sizeof / int.sizeof); // 4 on x86_64
        assert(!buf.onHeap);
    }

    {
        Buffer!(int, 4) buf;
        assert(buf.length == 0);
        assert(buf.empty);
        assert(buf.capacity == 4);
        assert(!buf.onHeap);
    }
}

@("checkToString.outputRangeToString")
@safe pure nothrow @nogc
unittest
{
    struct Example
    {
        int value;

        void toString(Writer)(ref Writer w) const
        {
            w.put("Example(");
            if (value == 42)
                w.put("42");
            else
                w.put("?");
            w.put(")");
        }
    }

    checkToString(Example(42), "Example(42)");
}

@("checkToString.mismatchMessage")
@system
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown, collectException;

    struct Example
    {
        void toString(Writer)(ref Writer w) const
        {
            w.put("actual");
        }
    }

    assertThrown!AssertError(checkToString(Example(), "expected"));

    auto error = collectException!AssertError(
        checkToString(Example(), "expected")
    );
    assert(error !is null);
    assert(error.msg == "toString mismatch:\nExpected:\nexpected\nActual:\nactual");
}

@("checkWriter.rendersLambda")
@safe pure nothrow @nogc
unittest
{
    checkWriter!((ref b) => b.put("hi"))("hi");
}

@("assertRendered.matchingBytesPass")
@safe pure nothrow @nogc
unittest
{
    // The direct entry point, for a test that already holds rendered bytes.
    assertRendered("frame mismatch", "abc", "abc");
}

@("assertRendered.mismatchMessage")
@system
unittest
{
    import core.exception : AssertError;
    import std.exception : collectException;

    auto error = collectException!AssertError(
        assertRendered("frame mismatch", "actual", "expected")
    );
    assert(error !is null);
    assert(error.msg == "frame mismatch:\nExpected:\nexpected\nActual:\nactual");
}

@("buffer.helpers.betterC")
@betterC
@safe pure nothrow @nogc
unittest
{
    // The helpers must survive a druntime-free build: `assertRendered`'s
    // failure path is a `throw` where exceptions exist and a C `assert`
    // where they don't, and this test is what keeps the second arm compiling.
    struct Example
    {
        void toString(Writer)(ref Writer w) const
        {
            w.put("Example(ok)");
        }
    }

    checkToString(Example(), "Example(ok)");
    checkWriter!((ref b) => b.put("hi"))("hi");
    assertRendered("frame mismatch", "abc", "abc");
}

@("Buffer.betterC")
@betterC
@safe pure nothrow @nogc
unittest
{
    // The container itself, across the inline -> heap transition, without
    // druntime: the heap block comes from `Mallocator`, not the GC.
    Buffer!(char, 8) buf;
    buf ~= "hello";
    buf ~= ' ';
    buf ~= "world";
    assert(buf.onHeap && buf[] == "hello world");

    buf.clear();
    assert(buf.empty && !buf.onHeap);
}

@("Buffer.put.append")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;

    // Single element put
    buf.put(42);
    assert(buf.length == 1);
    assert(buf[0] == 42);
    assert(!buf.onHeap);

    // Multiple element put
    buf.put([1, 2]);
    assert(buf.length == 3);
    assert(buf[] == [42, 1, 2]);
    assert(!buf.onHeap);

    // Append operator
    buf ~= 100;
    assert(buf.length == 4);
    assert(buf.capacity == 4);
    assert(buf[] == [42, 1, 2, 100]);
    assert(!buf.onHeap);

    // This will trigger heap allocation
    buf ~= 200;
    assert(buf.length == 5);
    assert(buf[] == [42, 1, 2, 100, 200]);
    assert(buf.onHeap);

    buf ~= [300, 400];
    assert(buf.length == 7);
    assert(buf[] == [42, 1, 2, 100, 200, 300, 400]);
    assert(buf.onHeap);
}

@("Buffer.indexingAndSlicing")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;

    // Empty slicing
    assert(buf[].length == 0);
    assert(buf[0 .. 0].length == 0);

    buf ~= [1, 2, 3, 4];

    // Full & partial slices
    assert(buf[] == [1, 2, 3, 4]);
    assert(buf[1 .. 3] == [2, 3]);
    assert(buf[0 .. $] == [1, 2, 3, 4]);
    assert(buf[$ - 2 .. $] == [3, 4]);

    // Index access & Dollar
    assert(buf[0] == 1);
    assert(buf[1] == 2);
    assert(buf[2] == 3);
    assert(buf[$ - 1] == 4);
    assert(buf.opDollar() == 4);

    // Modify through index
    buf[1] = 20;
    assert(buf[1] == 20);

    // Modify through slice
    buf[][2] = 30;
    assert(buf[2] == 30);
    assert(buf[] == [1, 20, 30, 4]);

    // Const access
    void checkConst(ref const Buffer!(int, 4) cbuf)
    {
        assert(cbuf[0] == 1);
        assert(cbuf.length == 4);
        assert(cbuf[] == [1, 20, 30, 4]);
    }
    checkConst(buf);
}

@("Buffer.clear")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;

    // Clear inline
    buf ~= [1, 2];
    assert(buf.length == 2);
    buf.clear();
    assert(buf.length == 0);
    assert(buf.empty);
    assert(!buf.onHeap);
    assert(buf.capacity == 4);

    // Reuse after clear inline
    buf ~= [10, 20];
    assert(buf.length == 2);
    assert(buf[] == [10, 20]);

    // Transition to heap
    buf ~= [30, 40, 50];
    assert(buf.onHeap);

    // Clear reverts to inline (invariant check)
    buf.clear();
    assert(buf.length == 0);
    assert(buf.empty);
    assert(!buf.onHeap);

    // Reuse after clear heap
    buf ~= 7;
    assert(buf[] == [7]);
    assert(!buf.onHeap);
}

@("Buffer.clear.noDanglingReuse")
@safe pure nothrow @nogc
unittest
{
    // After clearing a heap buffer, `_block` must not survive as a dangling
    // pointer: re-growing back onto the heap must allocate cleanly.
    Buffer!(int, 2) buf;
    buf ~= iota(6);          // heap
    assert(buf.onHeap);

    buf.clear();
    assert(buf.length == 0 && !buf.onHeap);

    buf ~= iota(10, 16);             // re-grow onto a fresh heap block
    assert(buf.onHeap);
    assert(buf[] == [10, 11, 12, 13, 14, 15]);
}

@("Buffer.length.setter")
@safe pure nothrow @nogc
unittest
{
    // Grow-with-default, inline and across the inline -> heap boundary.
    Buffer!(int, 4) buf;
    buf ~= 7;
    buf.length = 3;
    assert(buf.length == 3);
    assert(!buf.onHeap);
    assert(buf[0] == 7 && buf[1] == 0 && buf[2] == 0);

    buf.length = 6; // crosses onto the heap
    assert(buf.length == 6);
    assert(buf.onHeap);
    assert(buf[0] == 7 && buf[5] == 0);

    // Shrink on the heap, and down past `N` — the block stays either way,
    // content preserved.
    buf[1] = 42;
    buf.length = 5;
    assert(buf.onHeap && buf.length == 5);
    buf.length = 2;
    assert(buf.onHeap, "a shrink keeps the storage it has (`BUF13`)");
    assert(buf.length == 2);
    assert(buf[0] == 7 && buf[1] == 42);

    // No-op and shrink-to-empty.
    buf.length = 2;
    assert(buf.length == 2);
    buf.length = 0;
    assert(buf.empty);
}

///
@("Buffer.shrinkToFit")
@safe pure nothrow @nogc
unittest
{
    HeapBuffer!(int, Storage.unique) buf;
    foreach (i; 0 .. 100)
        buf ~= i;
    assert(buf.capacity == 128);
    buf.shrinkToFit();
    assert(buf.capacity == 100 && buf.length == 100 && buf[0] == 0 && buf[99] == 99);
    buf ~= 100; // grows again as usual
    assert(buf.length == 101 && buf[100] == 100);
    buf.clear(releaseStorage: false);
    buf.shrinkToFit();
    assert(buf.length == 0 && !buf.onHeap); // an empty buffer holds no block
    buf ~= 7;
    assert(buf.length == 1 && buf[0] == 7);

    // Inline storage is left alone.
    UniqueBuffer!(int, 8) small;
    small ~= 1;
    small.shrinkToFit();
    assert(small.capacity == 8 && small[0] == 1);
}

// The slots `shrinkToFit` gives back still hold the values a shrinking
// `length` left there, which the block's disposal would have destroyed: a
// pointer-free element with a destructor is destroyed, not dropped.
@("Buffer.shrinkToFit.destroysDropped")
@safe nothrow @nogc
unittest
{
    // The buffer is `pure`, so the count is kept in `debug` statements (test
    // builds are debug builds), which purity does not see.
    static int live;
    static struct Tracked
    {
        int x;
        this(int x) @safe nothrow @nogc { this.x = x; debug ++live; }
        this(this) @safe nothrow @nogc { debug if (x) ++live; }
        ~this() @safe nothrow @nogc { debug if (x) --live; }
    }
    static assert(!hasIndirections!Tracked && hasElaborateDestructor!Tracked);

    static void check(B)()
    {
        {
            B b;
            b.reserve(4);
            b ~= Tracked(1);
            b ~= Tracked(2);
            b.length = 1; // keeps slot 1's value for the block to destroy
            b.shrinkToFit();
            assert(b.length == 1 && b[0].x == 1);
        }
        assert(live == 0, "a dropped slot was never destroyed");
    }

    check!(HeapBuffer!(Tracked, Storage.unique))();
    check!(UniqueBuffer!(Tracked, 2))();
}

// Giving back slots moves the elements kept, it does not copy them: an element
// with indirections, whose block is a GC root, keeps its value bit for bit —
// no assignment hook runs on it — stays reachable across the move, and only
// the dropped slots are destroyed.
@("Buffer.shrinkToFit.relocatesRetained")
@system nothrow
unittest
{
    import core.memory : GC;

    static int destroyed;
    static struct Hooked
    {
        string name;
        int generation;
        int id;
        ref Hooked opAssign(ref Hooked rhs) return @safe pure nothrow @nogc
        {
            name = rhs.name;
            generation = rhs.generation + 1;
            id = rhs.id;
            return this;
        }
        ~this() @safe pure nothrow @nogc { debug if (id) ++destroyed; }
    }
    static assert(hasIndirections!Hooked && hasElaborateAssign!Hooked);

    static void check(B)()
    {
        destroyed = 0;
        {
            B b;
            b.reserve(4);
            b ~= Hooked("alpha".idup, 0, 1);
            b ~= Hooked("beta".idup, 0, 2);
            b ~= Hooked("gamma".idup, 0, 3);
            b.length = 2; // keeps slot 2's value for the block to destroy
            const generation = b[0].generation;
            const destroyedBefore = destroyed;
            b.shrinkToFit();
            GC.collect();
            assert(b.length == 2 && b.capacity == 2);
            assert(b[0].generation == generation, "the retained element was assigned");
            assert(b[0].name == "alpha" && b[1].name == "beta");
            debug assert(destroyed - destroyedBefore == 1,
                "only the dropped slot is destroyed");
        }
    }

    check!(HeapBuffer!(Hooked, Storage.unique))();
    check!(UniqueBuffer!(Hooked, 2))();
}

// Giving the block back reverts the buffer to its inline slots, which the
// block had overwritten: those slots must hold real `T` objects again before
// the next append assigns over them. An element whose `T.init` is not zero
// (`tag = 1`) checks it in its own destructor (`BUF18`).
@("Buffer.releaseStorage.inlineSlotsReinitialized")
@safe pure nothrow @nogc
unittest
{
    static struct Guarded
    {
        int tag = 1;
        ~this() @safe pure nothrow @nogc
        {
            assert(tag == 1 || tag == 2, "destroyed a slot the block overwrote");
        }
    }

    static void check(B)()
    {
        {
            B b;
            b.reserve(4);
            static if (__traits(hasMember, B, "shrinkToFit"))
                b.shrinkToFit(); // empty: gives the block back
            else
                b.clear();
            assert(!b.onHeap);
            b ~= Guarded(2);
            b ~= Guarded(2);
            assert(b.length == 2 && b[0].tag == 2 && b[1].tag == 2);
        }
        {
            B b;
            b.reserve(4);
            b.clear(); // the same release, through `clear`
            b ~= Guarded(2);
            assert(b[0].tag == 2);
        }
    }

    check!(UniqueBuffer!(Guarded, 2))();
    check!(SharedBuffer!(Guarded, 2))();
}

// Every element is destroyed exactly once, across the inline -> heap move
// and back: the move hands the inline elements to the block (it does not
// leave copies behind), the block's release leaves nothing in the inline
// slots to destroy twice, and a buffer still inline destroys what it holds
// (`BUF18`).
// An element with a copy constructor (not a postblit) inside another struct:
// a reference count, as `Text` in an `Edit` keeps one (`BUF18`).
@("Buffer.inline.copyConstructedLifetime")
@safe nothrow @nogc
unittest
{
    static int live;
    static struct Counted
    {
        int id;
        this(int id) @safe nothrow @nogc { this.id = id; debug ++live; }
        this(ref scope const Counted other) @safe nothrow @nogc { id = other.id; debug if (id) ++live; }
        ~this() @safe nothrow @nogc { debug if (id) --live; }
    }
    static struct Wrapped
    {
        size_t from, to;
        Counted counted;
        this(size_t from, size_t to, Counted counted) @safe nothrow @nogc
        {
            this.from = from;
            this.to = to;
            this.counted = counted;
        }
    }

    static void check(B)()
    {
        live = 0;
        foreach (n; 1 .. 7)
        {
            {
                B b;
                foreach (i; 0 .. n)
                    b.put(Wrapped(i, i, Counted(cast(int) i + 1)));
                debug assert(live == n, "an element was copied or destroyed in passing");
            }
            debug assert(live == 0, "an element was destroyed twice or never");
        }
    }

    check!(UniqueBuffer!(Wrapped, 4))();
    check!(SharedBuffer!(Wrapped, 4))();
}

@("Buffer.inline.elementLifetime")
@safe nothrow @nogc
unittest
{
    import core.lifetime : move;

    static int live;
    static struct Tracked
    {
        size_t a, b; // past the slice the block writes over the union
        int id;
        this(int id) @safe nothrow @nogc { this.id = id; debug ++live; }
        this(this) @safe nothrow @nogc { debug if (id) ++live; }
        ~this() @safe nothrow @nogc { debug if (id) --live; }
    }
    static assert(Tracked.sizeof * 2 > (Tracked[]).sizeof);

    static void check(B)()
    {
        live = 0;
        {
            B b;
            b ~= Tracked(1);
        }
        debug assert(live == 0, "an inline element was never destroyed");
        {
            B b;
            b ~= Tracked(1);
            b ~= Tracked(2);
            b ~= Tracked(3); // inline -> heap
            debug assert(live == 3, "the move left copies behind");
            b.length = 0;
            static if (__traits(hasMember, B, "shrinkToFit"))
                b.shrinkToFit(); // destroys 1, 2, 3 with the block
            else
                b.clear(); // the same, through `clear`
            debug assert(live == 0);
            b ~= Tracked(4);
            b ~= Tracked(5);
            debug assert(live == 2, "a released element was destroyed again");
        }
        debug assert(live == 0, "an element was destroyed twice or never");
        {
            B b;
            b ~= Tracked(1);
            b ~= Tracked(2);
            b.popBack();
            b ~= Tracked(3);
            b ~= Tracked(4); // inline -> heap, with a popped slot behind it
            debug assert(live == 3);
        }
        debug assert(live == 0);
        // A heap buffer handing its block on is left inline, and what the
        // block wrote over the inline slots is not elements to destroy: the
        // slots past the block's slice still hold the bits of the elements
        // the move to the heap relocated.
        {
            B a;
            a ~= Tracked(1);
            a ~= Tracked(2);
            a ~= Tracked(3); // inline -> heap
            {
                B b;
                b ~= Tracked(4); // inline: replaced, so destroyed, by the block
                b = move(a);
                debug assert(live == 3, "the replaced inline element survived");
            }
            debug assert(live == 0, "the moved-from buffer destroyed relocated bits");
        }
        static if (__traits(hasMember, B, "toShared"))
        {
            {
                B a;
                a ~= Tracked(1);
                a ~= Tracked(2);
                a ~= Tracked(3);
                auto s = a.toShared();
                debug assert(live == 3);
            }
            debug assert(live == 0, "the buffer that gave its block away destroyed relocated bits");
        }
        else
        {
            {
                B a;
                a ~= Tracked(1);
                a ~= Tracked(2);
                a ~= Tracked(3);
                B b;
                b ~= Tracked(4);
                b = a; // shares the block, replacing the inline element
                debug assert(live == 3, "the replaced inline element survived");
            }
            debug assert(live == 0);
        }
    }

    check!(UniqueBuffer!(Tracked, 2))();
    check!(SharedBuffer!(Tracked, 2))();
}

@("Buffer.reserve")
@safe pure nothrow @nogc
unittest
{
    // `BUF11`: a request past the inline slots moves an EMPTY buffer to the
    // heap, which is the only way to size one before use.
    {
        Buffer!(int, 4) buf;
        buf.reserve(100);
        assert(buf.capacity >= 100);
        assert(buf.onHeap);
        assert(buf.length == 0);

        // And nothing else grows: the whole point is one allocation.
        buf ~= 0;
        const p = &buf[0];
        foreach (i; 1 .. 100)
            buf ~= cast(int) i;
        assert(&buf[0] is p, "a reserved buffer must not reallocate");
        assert(buf.length == 100 && buf[99] == 99);
    }
    // A request the inline slots already satisfy stays inline: `N` is capacity
    // that costs nothing, and spending an allocation to match it is backwards.
    {
        Buffer!(int, 8) buf;
        buf.reserve(4); // Less than N
        assert(buf.capacity == 8);
        assert(!buf.onHeap);
    }
    {
        Buffer!(int, 4) buf;
        buf ~= [1, 2];
        buf.reserve(8);
        assert(buf.onHeap, "the elements come along");
        assert(buf.capacity >= 8);
        assert(buf[] == [1, 2]);
    }

    // Reserve grows when already on heap
    {
        Buffer!(int, 4) buf;
        buf ~= iota(5);          // heap
        assert(buf.onHeap);
        buf.reserve(100);
        assert(buf.capacity >= 100);
        assert(buf.length == 5);
        assert(buf[] == [0, 1, 2, 3, 4]);
    }
}

/// `BUF15`: a builder reused across iterations allocates once. `clear` gives
/// the block back by default — a finished buffer should not sit on memory —
/// but a caller that is about to refill says so and keeps it.
@("Buffer.clear.keepsTheStorageWhenAsked")
@system pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;
    buf.reserve(64);
    buf ~= 0;
    const p = &buf[0];
    assert(buf.onHeap);

    foreach (round; 0 .. 8)
    {
        buf.clear(releaseStorage: false);
        assert(buf.empty, "cleared either way");
        assert(buf.onHeap && buf.capacity >= 64, "but still holding the block");
        foreach (i; 0 .. 64)
            buf ~= cast(int) i;
        assert(&buf[0] is p, "and never reallocating");
    }

    // The default hands it back, inline slots and all.
    buf.clear();
    assert(buf.empty && !buf.onHeap && buf.capacity == 4);

    // A unique buffer behaves the same — the flag is about residency, not
    // ownership.
    UniqueBuffer!(int, 2) u;
    u.reserve(32);
    u ~= [1, 2, 3];
    u.clear(releaseStorage: false);
    assert(u.onHeap && u.capacity >= 32 && u.empty);
    u.clear();
    assert(!u.onHeap && u.empty);
}

/// Growing a kept block that holds nothing — a scratch arena's
/// clear-then-resize — replaces it rather than copying its dead contents,
/// and the new length reads as `T.init`, as a fresh array would.
@("Buffer.clear.growingAnEmptyKeptBlockStartsFresh")
@safe pure nothrow @nogc
unittest
{
    HeapBuffer!(int, Storage.unique) arena;
    arena.length = 16;
    arena[][] = 7;
    arena.clear();
    assert(arena.empty && arena.onHeap, "a heap-only policy keeps its block");
    arena.length = 4096;
    assert(arena.capacity >= 4096 && arena.length == 4096);
    foreach (x; arena[])
        assert(x == 0, "no stale record survives the growth");
}

/// A buffer that `reserve` moved to the heap while it still holds few enough
/// elements to fit inline is the state the old length-derived discriminant
/// could not express. Every path that used to read residency off the length
/// has to agree with the recorded answer instead.
@("Buffer.reserve.shortOnTheHeap")
@safe pure nothrow @nogc
unittest
{
    // `putOne` (the append fast path) must not write into the inline slots.
    {
        Buffer!(int, 8) buf;
        buf.reserve(64);
        buf ~= 1;
        buf ~= 2;
        assert(buf.onHeap && buf[] == [1, 2]);
    }
    // `put(slice)` (the bulk fast path), same question.
    {
        Buffer!(int, 8) buf;
        buf.reserve(64);
        buf.put([1, 2, 3]);
        buf.put([4, 5]);
        assert(buf.onHeap && buf[] == [1, 2, 3, 4, 5]);
    }
    // A self-append, where the source aliases the block rather than the slots.
    {
        Buffer!(int, 8) buf;
        buf.reserve(64);
        buf ~= [1, 2, 3];
        buf.put(buf[]);
        assert(buf[] == [1, 2, 3, 1, 2, 3]);
    }
    // Copy-on-write still sees a heap source: the copy shares, and writing
    // through it clones rather than corrupting the original.
    {
        Buffer!(int, 8) a;
        a.reserve(64);
        a ~= [1, 2];
        auto b = a;
        assert(b.onHeap && b[] == [1, 2]);
        b ~= 3;
        assert(a[] == [1, 2] && b[] == [1, 2, 3]);
    }
    // And a move takes the block with the residency, leaving nothing behind.
    {
        import core.lifetime : move;

        UniqueBuffer!(int, 4) a;
        a.reserve(64);
        a ~= [1, 2];
        UniqueBuffer!(int, 4) b;
        b = move(a);
        assert(b.onHeap && b[] == [1, 2]);
        assert(a.empty && !a.onHeap);
    }
    // `toShared` hands the short-on-the-heap state across intact.
    {
        UniqueBuffer!(int, 8) u;
        u.reserve(64);
        u ~= [1, 2];
        auto sh = u.toShared();
        assert(sh.onHeap && sh.capacity >= 64 && sh[] == [1, 2]);
        assert(u.empty && !u.onHeap);
    }
}

/// What `reserve` buys, now that it works from the inline slots: filling a
/// buffer of known size either grows it a step at a time — every step a
/// realloc that may move and copy everything written so far — or does not.
@("Buffer.bench.reserveVsGrow")
@benchCases @system
unittest
{
    import sparkles.test_runner.bench : BenchTiming, benchCase, blackBox;

    enum n = 1 << 16;

    static struct Grown
    {
        enum timing = BenchTiming.batched;

        void timed()
        {
            Buffer!(int, 16) buf;
            foreach (i; 0 .. n)
                buf ~= cast(int) i;
            blackBox(buf.length);
        }
    }

    benchCase(Grown(), labels: ["fill": "grown", "elements": "65536"]);

    static struct Reserved
    {
        enum timing = BenchTiming.batched;

        void timed()
        {
            Buffer!(int, 16) buf;
            buf.reserve(n);
            foreach (i; 0 .. n)
                buf ~= cast(int) i;
            blackBox(buf.length);
        }
    }

    benchCase(Reserved(), labels: ["fill": "reserved", "elements": "65536"]);

    // The reuse the reservation is really for: one allocation, many fills.
    static struct Reused
    {
        enum timing = BenchTiming.batched;
        Buffer!(int, 16) reused;

        void setup() { reused.reserve(n); }

        void timed()
        {
            reused.clear(releaseStorage: false);
            foreach (i; 0 .. n)
                reused ~= cast(int) i;
            blackBox(reused.length);
        }
    }

    benchCase(Reused(), labels: ["fill": "reserved+reused", "elements": "65536"]);

    // The reservation on its own, at a size where what it does to the pages
    // matters: 8M ints is 32 MB of address space, and writing `T.init` over
    // all of it before the caller has stored anything is both a memset and
    // 8k first-touch faults for capacity that is not part of the value.
    static struct ReserveOnly
    {
        enum timing = BenchTiming.batched;

        void timed()
        {
            Buffer!(int, 16) buf;
            buf.reserve(8_000_000);
            blackBox(buf.capacity);
        }
    }

    benchCase(ReserveOnly(), labels: ["fill": "reserve-only", "elements": "8M-reserved-untouched"]);

    static struct ReserveOnlyReferences
    {
        enum timing = BenchTiming.batched;

        void timed()
        {
            Buffer!(string, 4) buf;
            buf.reserve(8_000_000);
            blackBox(buf.capacity);
        }
    }

    benchCase(ReserveOnlyReferences(), labels: ["fill": "reserve-only", "elements": "8M-reserved-untouched-with-references"]);

    // An element type carrying a reference cannot grow in place: the block is
    // not GC-scanned, so `realloc` would move the elements into memory the
    // collector does not look at and free the old root before the new one is
    // registered. Every growth step allocates, copies, re-roots and frees, and
    // that is where not growing pays.
    static immutable string[4] words = ["alpha", "beta", "gamma", "delta"];

    static struct GrownReferences
    {
        enum timing = BenchTiming.batched;

        void timed()
        {
            Buffer!(string, 4) buf;
            foreach (i; 0 .. n)
                buf ~= words[i & 3];
            blackBox(buf.length);
        }
    }

    benchCase(GrownReferences(), labels: ["fill": "grown", "elements": "65536-with-references"]);

    static struct ReservedReferences
    {
        enum timing = BenchTiming.batched;

        void timed()
        {
            Buffer!(string, 4) buf;
            buf.reserve(n);
            foreach (i; 0 .. n)
                buf ~= words[i & 3];
            blackBox(buf.length);
        }
    }

    benchCase(ReservedReferences(), labels: ["fill": "reserved", "elements": "65536-with-references"]);
}

/// Mutable element access in a hot loop: what a write through `buf[i]` costs
/// each policy. A `unique` buffer is its sole owner by construction, so the
/// access is a bounds check and a load — the bare slice is the floor it must
/// meet. A copy-on-write buffer additionally tests its reference count, inline,
/// and calls out only to clone a shared block.
@("Buffer.bench.mutableIndex")
@benchCases @system
unittest
{
    import sparkles.test_runner.bench : BenchTiming, benchCase, blackBox;

    enum n = 4096;

    // A prefix sum: two mutable `opIndex` calls per element, a dependent
    // chain the optimizer cannot vectorize away.
    static struct PrefixSum(B)
    {
        enum timing = BenchTiming.batched;
        B buf;

        void setup()
        {
            static if (is(B : int[]))
                buf = new int[n];
            else
                foreach (i; 0 .. n)
                    buf ~= 1;
        }

        void timed()
        {
            foreach (i; 1 .. blackBox(n))
                buf[i] += buf[i - 1];
            blackBox(buf[n - 1]);
        }
    }

    static void measure(B)(string policy)
    {
        benchCase(PrefixSum!B(), labels: ["policy": policy, "elements": "4096"]);
    }

    measure!(int[])("int[] (floor)");
    measure!(HeapBuffer!(int, Storage.unique))("HeapBuffer!(int, Storage.unique)");
    measure!(UniqueBuffer!(int, 4))("UniqueBuffer!(int, 4)");
    measure!(HeapBuffer!int)("HeapBuffer!int (copy-on-write)");
    measure!(SharedBuffer!(int, 4))("SharedBuffer!(int, 4)");
}

/// Appending into a block that already has room, as a builder reused across
/// iterations does: what one `~=` costs each policy once nothing grows. A
/// `unique` buffer is the sole owner of its block, so the append is a
/// capacity test, a store and a length update (`BUF17`).
@("Buffer.bench.appendWithinCapacity")
@benchCases @system
unittest
{
    import sparkles.test_runner.bench : BenchTiming, benchCase, blackBox;

    enum n = 4096;

    static struct Refill(B)
    {
        enum timing = BenchTiming.batched;
        B buf;

        void setup() { buf.reserve(n); }

        void timed()
        {
            buf.clear(releaseStorage: false);
            foreach (i; 0 .. blackBox(n))
                buf ~= cast(int) i;
            blackBox(buf.length);
        }
    }

    static void measure(B)(string policy)
    {
        benchCase(Refill!B(), labels: ["policy": policy, "elements": "4096"]);
    }

    measure!(HeapBuffer!(int, Storage.unique))("HeapBuffer!(int, Storage.unique)");
    measure!(UniqueBuffer!(int, 4))("UniqueBuffer!(int, 4)");
    measure!(HeapBuffer!int)("HeapBuffer!int (copy-on-write)");
    measure!(SharedBuffer!(int, 4))("SharedBuffer!(int, 4)");
}

/// A reservation must not write to what it reserved. Capacity beyond `length`
/// is not part of the value (`BUF9`), so there is nothing to initialise it to,
/// and initialising it anyway turns `reserve` from an `mmap` into an `mmap`
/// plus a memset of the whole request.
///
/// The two element kinds that still need the write are guarded, and both are
/// checked here, because getting either wrong is a memory-safety bug rather
/// than a slow test.
@("Buffer.reserve.doesNotInitialiseWhatItReserved")
@system
unittest
{
    // Fresh `mmap` memory is zero, and zero is a benign bit pattern for
    // almost everything — a valid `SumType` tag, a null pointer, a plausible
    // `int`. So an uninitialised block only misbehaves once the allocator
    // starts handing back memory something else has used, which is why the
    // hole this guards found the parallel test sweep and not this file.
    // Dirty a block of the same size first and let it go, so the reservation
    // below is handed something that is not zero.
    static void poison(size_t bytes)
    {
        Buffer!(ubyte, 1) dirt;
        dirt.reserve(bytes);
        foreach (_; 0 .. bytes)
            dirt ~= 0xAB;
        dirt.clear(); // releases the block; the next request should reuse it
    }

    // An elaborate destructor runs over the whole block on dispose, so its
    // slots must hold real objects, not whatever the allocator handed back.
    // The destructor is its own oracle: it asserts it is looking at a value
    // the program produced, which an uninitialised slot is not.
    static struct Tracked
    {
        int x = 7;
        ~this() @safe pure nothrow @nogc
        {
            assert(x == 7 || x == 1, "destroyed an uninitialised slot");
        }
    }
    static assert(!hasIndirections!Tracked && hasElaborateDestructor!Tracked);

    {
        poison(64 * Tracked.sizeof);
        Buffer!(Tracked, 2) buf;
        buf.reserve(64);
        assert(buf.onHeap && buf.capacity >= 64);
        buf ~= Tracked(1);
        assert(buf[0].x == 1);
    }

    // An elaborate `opAssign` is the subtler case, and the one a
    // destructor-only guard lets through: writing a slot for the first time
    // still reads what was there. A `SumType` destroys through its tag, so a
    // tag out of fresh malloc'd bytes names whichever member they spell.
    {
        import std.sumtype : SumType, match;

        alias Val = SumType!(int, double, bool, typeof(null));
        // POD, and with no destructor — the two things a narrower guard
        // would have checked. What makes it unsafe is the assignment.
        static assert(__traits(isPOD, Val) && !hasElaborateDestructor!Val);
        static assert(!hasIndirections!Val && hasElaborateAssign!Val);
        static assert(Buffer!(Val, 2).blockNeedsInit, "elaborate assign");

        poison(512 * Val.sizeof);
        Buffer!(Val, 2) buf;
        buf.reserve(512);
        assert(buf.onHeap);
        foreach (i; 0 .. 512)
            buf ~= i % 2 ? Val(i) : Val(null);
        size_t nulls;
        foreach (ref v; buf[])
            nulls += v.match!((in typeof(null)) => 1, _ => 0);
        assert(nulls == 256);
    }

    // A `T` the collector chases through: the block is a GC root, so an
    // uninitialised slot is a garbage pointer a conservative scan would
    // follow. Reserve, collect, and read back through the survivors.
    {
        import core.memory : GC;

        poison(4096 * string.sizeof);
        Buffer!(string, 2) buf;
        buf.reserve(4096);
        buf ~= "alpha";
        buf ~= "beta";
        GC.collect();
        assert(buf[] == ["alpha", "beta"]);
    }

    // Each clause of the predicate, stated directly. Two of them cannot be
    // caught by running code: a garbage pointer in an unused slot is only
    // followed by a conservative scan if it happens to look like a heap
    // address, and the destructor clause is implied by the assign one today.
    // So they are asserted where the decision is made.
    static assert(Buffer!(string, 2).blockNeedsInit, "indirections");
    static assert(Buffer!(Tracked, 2).blockNeedsInit, "elaborate destructor");
    static assert(!Buffer!(int, 4).blockNeedsInit, "plain data needs nothing");
    static assert(!Buffer!(double, 4).blockNeedsInit);

    // And the case the guard exists to let through: a plain element type is
    // reserved without being written to, and behaves exactly as before.
    {
        poison(1024 * int.sizeof);
        Buffer!(int, 4) buf;
        buf.reserve(1024);
        assert(buf.onHeap && buf.empty && buf.capacity >= 1024);
        foreach (i; 0 .. 1024)
            buf ~= cast(int) i;
        assert(buf[0] == 0 && buf[1023] == 1023);
    }
}

@("Buffer.frontBack")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;
    buf ~= 1;
    buf ~= 2;
    buf ~= 3;
    assert(buf.front == 1);
    assert(buf.back == 3);
}

@("Buffer.popBack")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;
    buf ~= [1, 2, 3];

    // Single popBack
    buf.popBack();
    assert(buf.length == 2);
    assert(buf.back == 2);

    // Multiple popBack
    buf.popBack();
    assert(buf.length == 1);
    assert(buf[0] == 1);

    // Popping back past `N` keeps the block (`BUF13`): a shrink is not a
    // reason to copy elements back into the inline slots and free.
    buf.clear();
    buf ~= iota(5); // length 5 > 4 -> heap
    assert(buf.onHeap);

    buf.popBack(); // 5 -> 4
    assert(buf.onHeap);
    assert(buf.length == 4);
    assert(buf[] == [0, 1, 2, 3]);
}

@("Buffer.withStructType")
@safe pure nothrow @nogc
unittest
{
    struct Point { int x, y; }
    Buffer!(Point, 2) buf;
    buf ~= Point(1, 2);
    buf ~= Point(3, 4);
    assert(buf[0].x == 1);
    assert(buf[1].y == 4);
}

@("Buffer.exactCapacityBoundary")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;
    // Fill exactly to capacity
    buf ~= 1;
    buf ~= 2;
    buf ~= 3;
    buf ~= 4;
    assert(buf.length == 4);
    assert(!buf.onHeap);

    // One more triggers growth
    buf ~= 5;
    assert(buf.length == 5);
    assert(buf.onHeap);
    assert(buf.capacity >= 8); // Doubled
}



@("Buffer.outputRangeCompatibility")
unittest
{
    import std.range : isOutputRange;
    static assert(isOutputRange!(Buffer!(int, 4), int));
    static assert(isOutputRange!(Buffer!(char, 16), char));
}



@("Buffer.largeGrowth")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) buf;
    // Add many elements to trigger multiple reallocations
    buf ~= iota(100);

    assert(buf.length == 100);
    foreach (i; 0 .. 100)
        assert(buf[i] == i);
}

@("Buffer.putSlice")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 8) buf;
    int[4] arr = [1, 2, 3, 4];
    buf.put(arr[]);
    assert(buf.length == 4);
    assert(buf[] == arr[]);
}

@("Buffer.appendSlice")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 8) buf;
    buf ~= 0;
    int[3] arr = [1, 2, 3];
    buf ~= arr[];
    assert(buf.length == 4);
    assert(buf[] == [0, 1, 2, 3]);
}

@("Buffer.appendInputRange")
@safe pure nothrow @nogc
unittest
{
    import std.algorithm.iteration : filter, map;

    // Any input range of convertible elements appends, via `put` or `~=`.
    Buffer!(int, 2) buf;
    buf.put(iota(3));                 // [0, 1, 2], spills to heap
    buf ~= iota(3, 6);               // [0, 1, 2, 3, 4, 5]
    assert(buf[] == [0, 1, 2, 3, 4, 5]);

    // Lazy pipelines work too — no intermediate allocation.
    Buffer!(int, 8) evens;
    evens ~= iota(10).filter!(x => x % 2 == 0);
    assert(evens[] == [0, 2, 4, 6, 8]);

    // Element type need only be convertible to T.
    Buffer!(long, 2) longs;
    longs ~= iota(4).map!(x => cast(long) x);
    assert(longs[] == [0L, 1, 2, 3]);
}

@("Buffer.appendInputRange.specialization")
@safe pure nothrow @nogc
unittest
{
    // hasLength path: a large known-length range goes inline -> heap in a single
    // fill (no per-element reallocation).
    Buffer!(int, 4) big;
    big ~= iota(50);
    assert(big.length == 50);
    foreach (i; 0 .. 50)
        assert(big[i] == i);

    // Contiguous path: a range that is hasSlicing and slices to a T[] is bulk
    // copied through the slice put overload rather than appended element by element.
    static struct Contig
    {
        int[] d;
        @property bool empty() const => d.length == 0;
        @property int front() const => d[0];
        void popFront() { d = d[1 .. $]; }
        Contig save() => Contig(d);          // forward range (hasSlicing needs this)
        @property size_t length() const => d.length;
        alias opDollar = length;
        const(int)[] opSlice() const => d;                  // r[] → bulk-copy slice
        Contig opSlice(size_t a, size_t b) => Contig(d[a .. b]); // r[a..b] → subrange
    }
    static assert(hasSlicing!Contig && is(typeof(Contig.init[]) : const(int)[]));

    Buffer!(int, 2) c;
    int[4] backing = [7, 8, 9, 10];
    c ~= Contig(backing[]);
    assert(c[] == [7, 8, 9, 10]);
}



@("Buffer.charBuffer")
@safe pure nothrow @nogc
unittest
{
    Buffer!(char, 8) buf;
    buf ~= 'H';
    buf ~= 'i';
    assert(buf[] == "Hi");

    buf.put("!!");
    assert(buf[] == "Hi!!");
}

@("Buffer.emptyPutSlice")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;
    buf ~= 1;
    int[] empty;
    buf.put(empty);
    assert(buf.length == 1);
    assert(buf[0] == 1);
}

/// Appending is usable at compile time: the alias guard the append paths run
/// before an inline->heap transition must not reach for `std.array.overlap`,
/// whose pointer *ordering* CTFE rejects outright (see `aliasesRegion`). This
/// pins the inline case — a CTFE `enum` forces evaluation through the
/// interpreter, so a regression is a compile error, not a failed assert.
@("Buffer.ctfeAppend")
@safe pure nothrow @nogc
unittest
{
    static char[8] render()
    {
        char[8] out_ = 0;
        Buffer!(char, 16) buf;
        buf ~= "ab";
        buf.put("cd");
        out_[0 .. buf.length] = buf[];
        return out_;
    }

    enum ctfe = render();          // evaluated by the CTFE interpreter
    assert(ctfe[0 .. 4] == "abcd");
    assert(ctfe == render());      // and the runtime path agrees
}

@("Buffer.capacity.powerOfTwoGrowth")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) buf;
    buf ~= [0, 1];
    assert(buf.capacity == 2);

    buf ~= 2;
    assert(buf.onHeap && buf.capacity == 4);

    buf ~= 3;
    assert(buf.capacity == 4);

    buf ~= 4;
    assert(buf.capacity == 8);

    Buffer!(int, 2) bulk;
    bulk ~= iota(9);
    assert(bulk.capacity == 16);
}

@("Buffer.selfAppend.inlineToHeap")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) buf;
    buf ~= [0, 1, 2];

    buf ~= buf[];
    assert(buf.onHeap);
    assert(buf[] == [0, 1, 2, 0, 1, 2]);
}

@("Buffer.selfAppend.heapGrow")
@safe pure nothrow @nogc
unittest
{
    // Appending a buffer's own slice to itself must survive the reallocation
    // that the append triggers (the source aliases the block being grown).
    Buffer!(int, 2) buf;
    buf ~= iota(5);          // heap: [0, 1, 2, 3, 4]
    assert(buf.onHeap);

    buf ~= buf[];                    // self-append across a realloc-grow
    assert(buf.length == 10);
    assert(buf[] == [0, 1, 2, 3, 4, 0, 1, 2, 3, 4]);
}









// ─────────────────────────────────────────────────────────────────────────────
// Copy-on-write
// ─────────────────────────────────────────────────────────────────────────────

@("Buffer.cow.inlineCopyIndependent")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 4) a;
    a ~= 1;
    a ~= 2;
    auto b = a;                  // inline copy: independent
    assert(b[] == [1, 2]);
    a[0] = 99;                   // mutate original
    assert(b[0] == 1);           // copy unchanged
    assert(!a.onHeap && !b.onHeap);
}

@("Buffer.cow.heapShareThenClone")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= iota(5);        // heap: [0, 1, 2, 3, 4]
    assert(a.onHeap);

    auto b = a;                  // share the heap block
    assert(a.refCount == 2 && b.refCount == 2);

    b ~= 5;                      // mutate b -> copy-on-write clone
    assert(a.refCount == 1 && b.refCount == 1);
    assert(a[] == [0, 1, 2, 3, 4]);          // original intact
    assert(b[] == [0, 1, 2, 3, 4, 5]);
}

@("Buffer.cow.constReadersShare")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= iota(5);        // heap
    const ro = a.borrow();       // const read-only handle, shares storage
    const r2 = ro;               // another reader, shares too
    assert(a.refCount == 3);
    assert(ro[] == [0, 1, 2, 3, 4]);
    assert(r2[] == [0, 1, 2, 3, 4]);

    a ~= 99;                     // producer mutates -> CoW
    assert(ro[] == [0, 1, 2, 3, 4]);         // borrowed readers keep old value
    assert(a[] == [0, 1, 2, 3, 4, 99]);
    assert(ro.refCount == 2);
}

@("Buffer.cow.copyAssignment")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a, b;
    a ~= iota(5);        // heap
    b ~= 100;                    // b inline

    b = a;                       // copy-assign: b releases its own, shares a's
    assert(a.refCount == 2);
    assert((cast(const) b)[] == [0, 1, 2, 3, 4]);   // const read: no clone

    b ~= 5;                      // CoW
    assert(a.refCount == 1);
    assert(a[] == [0, 1, 2, 3, 4]);
    assert(b[] == [0, 1, 2, 3, 4, 5]);
}

@("Buffer.cow.constOpAssign")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= iota(5);        // heap

    // Assigning a const/borrowed source must compile and share storage.
    const borrowed = a.borrow();
    Buffer!(int, 2) work;
    work ~= 100;                 // work inline, owns nothing on the heap
    work = borrowed;               // const copy-assign: shares a's block
    assert(a.refCount == 3);     // a, borrowed, work all share
    assert((cast(const) work)[] == [0, 1, 2, 3, 4]);   // const read: no clone

    work ~= 5;                   // CoW: clone away from the shared block
    assert(a.refCount == 2);     // a, borrowed still share
    assert(a[] == [0, 1, 2, 3, 4]);
    assert(work[] == [0, 1, 2, 3, 4, 5]);

    // Rvalue/move assignment must also compile.
    Buffer!(int, 2) mv;
    mv = makeHeapBuffer();
    assert(mv[] == [0, 1, 2, 3, 4]);
}

// Helper: returns a heap Buffer by value (rvalue source for opAssign).
version (unittest)
private Buffer!(int, 2) makeHeapBuffer() @safe pure nothrow @nogc
{
    Buffer!(int, 2) r;
    r ~= iota(5);
    return r;
}

/// Every mutable accessor clones a shared block before handing out a
/// reference, and leaves an unshared one where it is (`BUF8`, `BUF16`).
@("Buffer.cow.mutableAccessorsCloneOnlyWhenShared")
@safe pure nothrow @nogc
unittest
{
    static void writeThrough(string how)(ref Buffer!(int, 2) b)
    {
        static if (how == "index")
            b[1] = 10;
        else static if (how == "indexOp")
            b[1] += 10;
        else static if (how == "slice")
            b[][1] = 10;
        else static if (how == "subSlice")
            b[1 .. 2][0] = 10;
        else static if (how == "front")
            b.front = 10;
        else
            b.back = 10;
    }

    static foreach (how; ["index", "indexOp", "slice", "subSlice", "front", "back"])
    {{
        Buffer!(int, 2) a;
        a ~= iota(5); // heap: [0, 1, 2, 3, 4]

        // Unshared: the write lands in place.
        const block = (() @trusted => (cast(const) a)[].ptr)();
        writeThrough!how(a);
        assert((() @trusted => (cast(const) a)[].ptr)() is block);
        assert(a.refCount == 1);

        // Shared: the writer clones, the other copy keeps the old values.
        const before = (cast(const) a)[1];
        auto b = a;
        assert(a.refCount == 2);
        writeThrough!how(b);
        assert(a.refCount == 1 && b.refCount == 1);
        assert((cast(const) a)[1] == before);
        assert((() @trusted => (cast(const) a)[].ptr)() is block);
        assert((() @trusted => (cast(const) b)[].ptr)() !is block);
    }}
}

/// A `unique` buffer's mutable accessors touch nothing but the element: no
/// reallocation, no residency change, whichever residency it is in (`BUF16`).
@("Buffer.unique.mutableAccessorsLeaveStorageAlone")
@safe pure nothrow @nogc
unittest
{
    static void check(B)()
    {
        B b;
        b ~= iota(5);
        const block = (() @trusted => (cast(const) b)[].ptr)();
        const onHeap = b.onHeap;
        b[0] = 7;
        b[1] += 1;
        b.front += 1;
        b.back = 9;
        b[][2] = 3;
        b[3 .. 4][0] = 4;
        assert((cast(const) b)[] == [8, 2, 3, 4, 9]);
        assert((() @trusted => (cast(const) b)[].ptr)() is block);
        assert(b.onHeap == onHeap);
    }

    check!(UniqueBuffer!(int, 8))();             // inline
    check!(UniqueBuffer!(int, 2))();             // spilled to the heap
    check!(HeapBuffer!(int, Storage.unique))();
}

/// An append that fits a `unique` buffer's block writes the element and the
/// length: the block stays where it is, its capacity as it was, and only an
/// append past it grows the block, to the next power of two (`BUF17`).
@("Buffer.unique.appendWithinCapacity")
@safe pure nothrow @nogc
unittest
{
    static void check(B)()
    {
        B b;
        b.reserve(8);
        const block = (() @trusted => (cast(const) b)[].ptr)();
        foreach (i; 0 .. 8)
            b ~= i;
        b.length = 6;
        b ~= 6;
        int[1] seven = [7];
        b ~= seven[];
        assert((cast(const) b)[] == [0, 1, 2, 3, 4, 5, 6, 7]);
        assert(b.capacity == 8 && (() @trusted => (cast(const) b)[].ptr)() is block);
        b ~= 8;
        assert(b.capacity == 16 && b.length == 9 && (cast(const) b)[][$ - 1] == 8);
    }

    check!(UniqueBuffer!(int, 2))();
    check!(HeapBuffer!(int, Storage.unique))();
}

// The within-capacity append stores what the growing append stores: an
// element type whose copies are observable (a postblit or a copy
// constructor) sees the same copies whether its block had room or grew.
@("Buffer.unique.appendWithinCapacityCopiesAsGrowth")
@safe pure nothrow @nogc
unittest
{
    static struct Counted
    {
        int copies;
        this(this) @safe pure nothrow @nogc { ++copies; }
    }

    static void check(B)()
    {
        Counted c;
        B roomy, grown;
        roomy.reserve(4);
        roomy ~= c; // fits the reserved block
        grown ~= c; // allocates the block
        assert(roomy[0].copies == grown[0].copies);
    }

    check!(HeapBuffer!(Counted, Storage.unique))();
}

@("Buffer.cow.refCountLifetime")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= iota(5);
    assert(a.refCount == 1);
    {
        auto b = a;
        assert(a.refCount == 2);
        {
            auto c = a;
            assert(a.refCount == 3);
        }                        // c released
        assert(a.refCount == 2);
    }                            // b released
    assert(a.refCount == 1);
    assert(a[] == [0, 1, 2, 3, 4]);          // survivor intact
}

@("Buffer.cow.constToMutableWorkingCopy")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= iota(5);
    const borrowed = a.borrow();
    Buffer!(int, 2) work = borrowed;      // const -> mutable copy ctor
    assert((cast(const) work)[] == [0, 1, 2, 3, 4]);

    work ~= 7;                   // CoW; borrowed untouched
    assert(borrowed[] == [0, 1, 2, 3, 4]);
    assert(work[] == [0, 1, 2, 3, 4, 7]);
}

@("Buffer.cow.toOwned")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= iota(5);            // heap
    const reader = a.borrow();       // a + reader share, refCount 2

    // toOwned detaches an independent copy without disturbing the source.
    auto owned = a.toOwned();
    assert(owned.refCount == 1);     // uniquely owns its block
    assert(a.refCount == 2);         // a and reader still share, untouched
    assert(owned[] == [0, 1, 2, 3, 4]);

    owned ~= 9;                      // already unique → no CoW clone
    assert(owned[] == [0, 1, 2, 3, 4, 9]);
    assert(reader[] == [0, 1, 2, 3, 4]);   // source unaffected

    // An inline buffer is already independent; toOwned just copies it.
    Buffer!(int, 4) sm;
    sm ~= [1, 2];
    auto c = sm.toOwned();
    assert(!c.onHeap && c[] == [1, 2]);
}

@("Buffer.cow.sharedGrowAppend")
@safe pure nothrow @nogc
unittest
{
    // Growing a *shared* buffer folds the CoW clone and the grow into one
    // allocation; the shared original must stay intact and detach cleanly.

    // Single-element put on a shared, full heap buffer.
    Buffer!(int, 2) a;
    a ~= [0, 1, 2, 3];               // heap, capacity 4 (full)
    const reader = a.borrow;         // share, refCount 2
    assert(a.refCount == 2 && a.capacity == 4);

    a ~= 4;                          // shared + full → clone straight into grown block
    assert(reader[] == [0, 1, 2, 3]);            // original block intact
    assert(a[] == [0, 1, 2, 3, 4]);
    assert(a.refCount == 1 && reader.refCount == 1);
    assert(a.capacity >= 5);

    // Slice put on a shared, growing heap buffer.
    Buffer!(int, 2) b;
    b ~= [0, 1, 2, 3];               // heap
    const rb = b.borrow;
    assert(b.refCount == 2);
    b ~= [10, 11, 12];               // shared + grow
    assert(rb[] == [0, 1, 2, 3]);                // original intact
    assert(b[] == [0, 1, 2, 3, 10, 11, 12]);
    assert(b.refCount == 1);
}

@("Buffer.selfAppend.sharedAlias")
@safe pure nothrow @nogc
unittest
{
    // Self-append through a const (shared) slice: the source aliases the old
    // block, which the clone keeps alive (via the borrow) while copying.
    Buffer!(int, 2) a;
    a ~= [0, 1, 2, 3];               // heap
    const reader = a.borrow;         // share, refCount 2
    a ~= a.borrow[];                 // xs aliases the shared block
    assert(reader[] == [0, 1, 2, 3]);            // original intact
    assert(a[] == [0, 1, 2, 3, 0, 1, 2, 3]);
}

@("Buffer.reserve.sharedGrowsOnce")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= [0, 1, 2, 3, 4];            // heap
    const reader = a.borrow;         // share
    assert(a.refCount == 2);

    a.reserve(100);                  // shared + grow → one allocation
    assert(a.refCount == 1 && reader.refCount == 1);
    assert(a.capacity >= 100);
    assert(a[] == [0, 1, 2, 3, 4]);
    assert(reader[] == [0, 1, 2, 3, 4]);         // sharer keeps the old block
}

@("Buffer.reserve.sharedDetachPreservesCapacity")
@safe pure nothrow @nogc
unittest
{
    Buffer!(int, 2) a;
    a ~= [0, 1, 2, 3, 4];
    a.reserve(100);
    const reservedCapacity = a.capacity;

    auto b = a;
    b[0] = 99;                         // detach without growing

    assert(a.capacity == reservedCapacity);
    assert(b.capacity == reservedCapacity);
    assert(a[0] == 0);
    assert(b[0] == 99);
}

@("Buffer.cow.attributesPreserved")
@safe pure nothrow @nogc
unittest
{
    // The whole copy/borrow/clone cycle must hold @safe pure nothrow @nogc.
    Buffer!(char, 4) a;
    a ~= "hello world";          // heap
    auto b = a;                  // share
    const ro = a.borrow();       // borrow
    b ~= '!';                    // CoW clone
    assert((cast(const) a)[] == "hello world");
    assert(ro[] == "hello world");
    assert(b[] == "hello world!");
}

@("Buffer.selfAppend.singleAliasTransition")
@safe pure nothrow @nogc
unittest
{
    struct LargePoint { long x, y, z, w; }
    Buffer!(LargePoint, 2) buf;
    buf ~= LargePoint(1, 2, 3, 4);
    buf ~= LargePoint(5, 6, 7, 8);

    // This should append buf[0] to buf, triggering inline->heap transition
    // while checking that the element passed by ref is not corrupted.
    buf ~= buf[0];
    assert(buf.onHeap);
    assert(buf.length == 3);
    assert(buf[0] == LargePoint(1, 2, 3, 4));
    assert(buf[1] == LargePoint(5, 6, 7, 8));
    assert(buf[2] == LargePoint(1, 2, 3, 4));
}

@("Buffer.selfAppend.rangeAliasTransition")
@safe pure nothrow @nogc
unittest
{
    import std.algorithm : map;
    Buffer!(int, 4) buf;
    buf ~= [1, 2, 3];

    // Trigger inline->heap transition with map range aliasing buf
    buf ~= buf[].map!(x => x * 2);
    assert(buf.onHeap);
    assert(buf.length == 6);
    assert(buf[] == [1, 2, 3, 2, 4, 6]);
}

// ─────────────────────────────────────────────────────────────────────────────
// Unique (copy-on-write opted out)
// ─────────────────────────────────────────────────────────────────────────────

///
@("Buffer.unique.tour")
@safe pure nothrow @nogc
unittest
{
    // A `unique` buffer behaves like the default one for building — append
    // inline, spill to the heap, index/slice — but carries no copy-on-write
    // machinery, so appends never consult a reference count.
    UniqueBuffer!(int, 4) buf;
    buf ~= [1, 2, 3];
    buf.put(4);
    assert(buf[] == [1, 2, 3, 4] && !buf.onHeap);

    buf ~= 5;                            // spill to the heap
    assert(buf.onHeap && buf[] == [1, 2, 3, 4, 5]);
    assert(buf[0] == 1 && buf[$ - 1] == 5 && buf[1 .. 3] == [2, 3]);

    // It is move-only: there is no sharing, so it cannot be copied — only moved
    // or promoted. `toShared` consumes it and hands back an ordinary
    // copy-on-write `Buffer!(int, 4)` that borrows/shares as usual.
    auto sh = buf.toShared();
    assert(buf.length == 0);             // consumed
    assert(sh[] == [1, 2, 3, 4, 5] && sh.refCount == 1);

    const reader = sh.borrow;            // now shareable
    assert(sh.refCount == 2 && reader[] == [1, 2, 3, 4, 5]);
}

@("Buffer.unique.moveOnly")
@safe pure nothrow @nogc
unittest
{
    // Copy construction and copy-assignment are disabled; the type is move-only.
    static assert(!__traits(isCopyable, UniqueBuffer!(int, 4)));
    static assert( __traits(isCopyable, Buffer!(int, 4)));       // default: copyable

    static assert(!__traits(compiles, (UniqueBuffer!(int, 4) a) { auto b = a; }));
    static assert(!__traits(compiles, (UniqueBuffer!(int, 4) a,
        UniqueBuffer!(int, 4) b) { b = a; }));

    // Still an output range, and moving works.
    import std.range : isOutputRange;
    static assert(isOutputRange!(UniqueBuffer!(int, 4), int));

    import std.algorithm.mutation : move;
    UniqueBuffer!(int, 2) a;
    a ~= iota(5);                        // heap
    UniqueBuffer!(int, 2) b;
    b = move(a);                         // move-assignment steals the block
    assert(b[] == [0, 1, 2, 3, 4] && a.length == 0);
}

@("Buffer.unique.heapGrowth")
@safe pure nothrow @nogc
unittest
{
    UniqueBuffer!(int, 2) buf;
    buf ~= iota(100);                    // many reallocations, all in place
    assert(buf.length == 100);
    foreach (i; 0 .. 100)
        assert(buf[i] == i);

    // popBack past `N` and clear both work; the block outlives the shrink.
    buf.clear();
    assert(buf.empty && !buf.onHeap);
    buf ~= iota(3);                      // heap: [0, 1, 2]
    buf.popBack();                       // 3 -> 2
    assert(buf.onHeap && buf[] == [0, 1]);
}

@("Buffer.unique.selfAppend.inlineToHeap")
@safe pure nothrow @nogc
unittest
{
    // Self-append that crosses inline->heap: the source aliases inline storage,
    // which must be read into the new block before the union is overwritten.
    UniqueBuffer!(int, 4) buf;
    buf ~= [0, 1, 2];
    buf ~= buf[];
    assert(buf.onHeap && buf[] == [0, 1, 2, 0, 1, 2]);
}

@("Buffer.unique.selfAppend.heapGrow")
@safe pure nothrow @nogc
unittest
{
    // Self-append that forces a heap grow: the source aliases the block being
    // grown, so the unique path allocate-copy-frees rather than reallocating
    // underneath the source.
    UniqueBuffer!(int, 2) buf;
    buf ~= iota(5);                      // heap: [0, 1, 2, 3, 4], capacity 8
    buf ~= buf[];                        // 5 + 5 = 10 > capacity → grow
    assert(buf.length == 10);
    assert(buf[] == [0, 1, 2, 3, 4, 0, 1, 2, 3, 4]);
}

@("Buffer.unique.toShared.inline")
@safe pure nothrow @nogc
unittest
{
    UniqueBuffer!(int, 4) u;
    u ~= [1, 2];
    auto sh = u.toShared();
    assert(u.length == 0 && !u.onHeap); // consumed, left empty
    assert(!sh.onHeap && sh[] == [1, 2]);

    // The result is a fully-featured copy-on-write buffer.
    auto copy = sh;                      // inline copy: independent
    copy[0] = 99;
    assert(sh[0] == 1 && copy[0] == 99);
}

@("Buffer.unique.toShared.heapTransfersBlock")
@safe pure nothrow @nogc
unittest
{
    UniqueBuffer!(int, 2) u;
    u ~= iota(5);                        // heap
    const cap = u.capacity;

    auto sh = u.toShared();              // block transfers, no realloc
    assert(u.length == 0);
    assert(sh.onHeap && sh[] == [0, 1, 2, 3, 4]);
    assert(sh.capacity == cap);          // same block
    assert(sh.refCount == 1);            // sole owner

    // Copy-on-write is live on the promoted buffer.
    const reader = sh.borrow;
    assert(sh.refCount == 2);
    auto w = sh;                         // share
    w ~= 5;                              // CoW clone
    assert(reader[] == [0, 1, 2, 3, 4]); // original intact
    assert(w[] == [0, 1, 2, 3, 4, 5]);
}

@("Buffer.unique.returnScopeContainer")
@safe pure nothrow @nogc
unittest
{
    // A container that owns a `unique` Buffer and exposes `return scope` views
    // into it — the `sparkles.tui.cell.Grid` pattern. Under `-dip1000` the accessor
    // body indexes/slices a `scope this._buf`, which only type-checks because the
    // buffer's element accessors are `return`-qualified. Dropping that `return`
    // regresses right here:
    // "scope variable `this._buf` calling non-scope member function ...".
    static struct Holder
    {
        private UniqueBuffer!(int, 2) _buf;
        void push(int v) @safe => _buf.put(v);
        ref int opIndex(size_t i) return scope @safe => _buf[i];
        ref const(int) opIndex(size_t i) const return scope @safe => _buf[i];
        int[] all() return scope @safe => _buf[];
        const(int)[] all() const return scope @safe => _buf[];
        static int firstOf(ref const Holder h) @safe => h[0]; // exercises the const path
    }

    Holder h;
    h.push(10);
    h.push(20);
    h.push(30); // N == 2 → now on the heap
    assert(h[0] == 10 && h[2] == 30);
    h[1] = 99; // mutable ref write through the `return scope` accessor
    assert(h[1] == 99 && Holder.firstOf(h) == 10);

    int sum;
    foreach (v; h.all) // mutable `return scope` slice
        sum += v;
    assert(sum == 10 + 99 + 30);
}

@("Buffer.noIndirections.putAndAppendByValue")
@safe pure nothrow @nogc
unittest
{
    // Struct with no indirections (POD / value payload)
    static struct Point
    {
        int x;
        int y;
        long tag;
    }
    static assert(!hasIndirections!Point);

    // Test unique buffer (unique = true)
    {
        UniqueBuffer!(Point, 2) buf;
        buf.put(Point(1, 2, 100));
        buf ~= Point(3, 4, 200);
        // Inline capacity reached (N == 2)
        assert(!buf.onHeap && buf.length == 2);
        assert(buf[0] == Point(1, 2, 100));
        assert(buf[1] == Point(3, 4, 200));

        // Spill to heap
        buf ~= Point(5, 6, 300);
        buf.put(Point(7, 8, 400));
        assert(buf.onHeap && buf.length == 4);
        assert(buf[2] == Point(5, 6, 300));
        assert(buf[3] == Point(7, 8, 400));

        // Slice append
        const Point[2] more = [Point(9, 10, 500), Point(11, 12, 600)];
        buf ~= more[];
        assert(buf.length == 6);
        assert(buf[4] == Point(9, 10, 500));
        assert(buf[5] == Point(11, 12, 600));
    }

    // Test shared buffer (unique = false, CoW)
    {
        SharedBuffer!(Point, 2) buf;
        buf.put(Point(10, 20, 1000));
        buf ~= Point(30, 40, 2000);
        buf ~= Point(50, 60, 3000); // heap spill
        assert(buf.onHeap && buf.length == 3);

        auto copy = buf;
        assert(buf.refCount == 2);
        copy ~= Point(70, 80, 4000); // CoW clone
        assert(buf.length == 3);
        assert(copy.length == 4);
        assert(copy[3] == Point(70, 80, 4000));
    }
}

@("Buffer.sumTypePayload.putAndAppend")
@safe pure nothrow @nogc
unittest
{
    import std.sumtype : SumType, match;

    alias Val = SumType!(int, double, bool, typeof(null));
    static struct PayloadA { int x; Val val; }
    static struct PayloadB { long id; }
    alias NodePayload = SumType!(PayloadA, PayloadB);

    static struct ComplexNode
    {
        int kind;
        NodePayload payload;
        long span;

        this(P)(int k, P p, long s) @trusted pure nothrow @nogc
        {
            kind = k;
            span = s;
            payload = p;
        }
    }
    static assert(!hasIndirections!ComplexNode);

    // Test unique buffer with complex nested SumType
    UniqueBuffer!(ComplexNode, 2) buf;
    buf.put(ComplexNode(1, PayloadA(10, Val(null)), 100));
    buf ~= ComplexNode(2, PayloadB(200), 300);
    assert(!buf.onHeap && buf.length == 2);

    // Spill to heap
    buf ~= ComplexNode(3, PayloadA(30, Val(3.14)), 400);
    assert(buf.onHeap && buf.length == 3);

    const isNullVal = buf[0].payload.match!(
        (in PayloadA a) => a.val.match!(
            (in typeof(null)) => true,
            _ => false
        ),
        (in PayloadB) => false
    );
    assert(isNullVal);
}


// ─────────────────────────────────────────────────────────────────────────────
// The four named policies.
// ─────────────────────────────────────────────────────────────────────────────

/**
A buffer that never allocates: the elements live in the inline `T[N]` and
nowhere else.

The policy with a guarantee no other has. Because there is no union, a slice of
the storage is provably a reference to the enclosing frame, so `-dip1000`
rejects returning one from a `@safe` function — the property `CString` is built
on. It also has no destructor, so it is plain data: copyable, comparable, and
usable as a field in an aggregate that must stay POD.

It is deliberately $(B not) an output range: `put` promises to accept what it is
given, and this cannot. Write into it with $(LREF tryWrite).

Pass `Storage.unique` as `extra` for the move-only form, which is what prevents
an accidental copy of a large one.
*/
template InlineBuffer(T, size_t N, Storage extra = Storage.none)
if (!(extra & ~Storage.unique)) // `extra` is the ownership axis only
{
    alias InlineBuffer = Buffer!(T, N, cast(Storage)(Storage.inline | extra));
}

/**
A buffer with no inline array: the elements always live on the heap.

For a sequence whose typical size makes an inline array dead weight — the struct
costs one slice regardless of how much it holds. Size it up front with `reserve`;
there is no `N` to raise.
*/
template HeapBuffer(T, Storage extra = Storage.none)
if (!(extra & ~Storage.unique)) // `extra` is the ownership axis only
{
    alias HeapBuffer = Buffer!(T, 0, cast(Storage)(Storage.heap | extra));
}

/**
Small-buffer optimization with shared heap storage: inline while the elements
fit, heap when they do not, and a copy is a second handle on the same block.

$(B The storage is shared; the value is not.) A write through one copy clones
the block first, so it is invisible to the others — copies behave as independent
values. This is unlike `shared_ptr`, where a mutation propagates to every holder.
*/
alias SharedBuffer(T, size_t N = max(size_t(1), (T[]).sizeof / T.sizeof)) =
    Buffer!(T, N, cast(Storage)(Storage.inline | Storage.heap));

/**
Small-buffer optimization with a sole owner: inline while the elements fit, heap
when they do not, and copying is disabled.

Disabling copies is what removes the reference count from the grow path — there
is no second owner to consult. Hand a finished one to the shared world with
`toShared`, which consumes it and transfers any heap block without reallocating.
*/
alias UniqueBuffer(T, size_t N = max(size_t(1), (T[]).sizeof / T.sizeof)) =
    Buffer!(T, N, cast(Storage)(Storage.inline | Storage.heap | Storage.unique));

// ─────────────────────────────────────────────────────────────────────────────
// Bounded writing.
// ─────────────────────────────────────────────────────────────────────────────

/**
A bounded output range over storage someone else owns.

Handed out by $(LREF tryWrite) and valid only inside it, so a partially written
destination is never observable: either the whole write fits, or nothing is
kept. Overflow is recorded rather than thrown, which is what lets the entire
`sparkles.base.text.writers` family compose inside one attempt.
*/
struct BoundedSink(T)
{
    private T[] _dest;
    private size_t _length;
    private bool _overflowed;

    /// Appends one element, or records overflow if there is no room.
    void put(T element) @safe pure nothrow @nogc
    {
        if (_length >= _dest.length)
        {
            _overflowed = true;
            return;
        }
        _dest[_length++] = element;
    }

    /// ditto
    void put(scope const(T)[] elements) @safe pure nothrow @nogc
    {
        // One bounds check and one bulk copy; nothing is written unless the
        // whole slice fits, so overflow never leaves a partial tail behind.
        const end = _length + elements.length;
        if (end > _dest.length)
        {
            _overflowed = true;
            return;
        }
        copyElements(_dest[_length .. end], elements);
        _length = end;
    }
}

/**
Runs `fn` against a bounded output range over `dest`, returning what it wrote.

---
if (auto path = scratch[].tryWrite((scope ref BoundedSink!char w) {
        w.put("/proc/"); w.writeValue(pid); w.put("/status");
    }))
    return openAt(path.ptr);
return err(ENAMETOOLONG);
---

$(B On overflow the result is `null`) and the bytes in `dest` are unspecified:
the sink writes straight into it, so a partial write is visible there. `dest` is
scratch, and `null` is the only signal to read. `Buffer.tryWrite` is the
transactional form — it restores `length`, and a buffer's value is
`[0 .. length]`, so a failed write leaves the buffer's value untouched.

$(B `null` is not the empty slice.) A successful write of nothing returns
`dest[0 .. 0]`, whose pointer is `dest.ptr`; only overflow returns `null`. Test
with `is null`, never with `.length == 0`.

$(B Lifetime.) `dest` is `return`, so the result is tied to the destination and
`-dip1000` rejects returning it from a function whose buffer is a local.

Works on anything that yields a slice — a static array, an $(LREF InlineBuffer),
a region of a larger buffer — because `dest` is that slice.
*/
T[] tryWrite(T)(return T[] dest,
    scope void delegate(scope ref BoundedSink!T) @safe pure nothrow @nogc fn)
    @safe pure nothrow @nogc
{
    scope sink = BoundedSink!T(dest);
    fn(sink);
    return sink._overflowed ? null : dest[0 .. sink._length];
}

/**
As above, for a callback that is not `@safe pure nothrow @nogc`.

The stricter overload exists because fixing the delegate's attributes is what
keeps a $(I capturing) callback `@nogc`; deducing the type instead accepts any
callback but allocates a closure. Having both means neither property is lost.
*/
T[] tryWrite(T, Dg)(return T[] dest, scope Dg fn)
if (!is(Dg : void delegate(scope ref BoundedSink!T) @safe pure nothrow @nogc))
{
    scope sink = BoundedSink!T(dest);
    fn(sink);
    return sink._overflowed ? null : dest[0 .. sink._length];
}

///
@("buffer.tryWrite.writesOrReportsWithoutTrace")
@safe pure nothrow @nogc
unittest
{
    char[16] room;
    auto got = room[].tryWrite((scope ref BoundedSink!char w) => w.put("/proc/1"));
    assert(got == "/proc/1");

    // Overflow reports `null`. The raw form writes straight into `dest`, so
    // what is left there is unspecified — `null` is the only signal.
    char[4] tight;
    auto over = tight[].tryWrite((scope ref BoundedSink!char w) => w.put("/proc/1"));
    assert(over is null);
}

@("buffer.tryWrite.emptyWriteIsNotOverflow")
@safe pure nothrow @nogc
unittest
{
    // The distinction every caller has to get right: `null` means it did not
    // fit; a zero-length slice means there was nothing to write.
    char[4] dest;
    auto none = dest[].tryWrite((scope ref BoundedSink!char w) {});
    assert(none !is null);
    assert(none.length == 0);
}

@("buffer.tryWrite.keepsNogcThroughACapturingCallback")
@safe pure nothrow @nogc
unittest
{
    // The reason the strict overload fixes the delegate's attributes rather
    // than deducing them.
    const pid = 7;
    char[8] dest;
    auto got = dest[].tryWrite((scope ref BoundedSink!char w) {
        w.put("cpu");
        w.put(cast(char)('0' + pid));
    });
    assert(got == "cpu7");
}

@("buffer.tryWrite.resultCannotOutliveTheDestination")
unittest
{
    // `return` on `dest` is what makes this checkable.
    static assert(!__traits(compiles, {
        char[] leak() @safe pure nothrow @nogc
        {
            char[8] local;
            return local[].tryWrite((scope ref BoundedSink!char w) => w.put("x"));
        }
    }), "dip1000 should reject escaping the written slice");
}

@("buffer.Storage.inlineOnlyIsNotAnOutputRange")
unittest
{
    import std.range.primitives : isOutputRange;

    // WRT1: a buffer that may not allocate cannot honour `put`'s contract.
    static assert(!isOutputRange!(InlineBuffer!(char, 8), char));
    static assert(!__traits(compiles, { InlineBuffer!(char, 8) b; b ~= 'x'; }));

    // Every policy that may grow keeps both.
    static assert(isOutputRange!(SharedBuffer!(char, 8), char));
    static assert(isOutputRange!(UniqueBuffer!(char, 8), char));
    static assert(isOutputRange!(HeapBuffer!char, char));
}

@("buffer.Storage.inlineOnlyRejectsEscapes")
unittest
{
    // BUF6: no union, so the elements are provably a reference to the frame.
    static assert(!__traits(compiles, {
        const(char)[] leak() @safe { InlineBuffer!(char, 8) b; return b[]; }
    }), "dip1000 should reject escaping an inline buffer's elements");

    // The forms that may allocate reach their bytes through a pointer and
    // cannot offer this.
    static assert(__traits(compiles, {
        const(char)[] fine() @safe { SharedBuffer!(char, 8) b; return b[]; }
    }));
}

@("buffer.Storage.rejectsPoliciesWithNowhereToPut")
unittest
{
    // BUF2/BUF3: no storage bit, and a non-zero `N` without inline storage.
    static assert(!__traits(compiles, Buffer!(char, 8, Storage.unique)));
    static assert(!__traits(compiles, Buffer!(char, 8, Storage.heap)));
    static assert(__traits(compiles, Buffer!(char, 0, Storage.heap)));
}

@("buffer.inlineCapacity.isAvailableAtCompileTime")
@safe pure nothrow @nogc
unittest
{
    // The point of the constant: sizing something else from it. `capacity()` is
    // a runtime accessor and cannot appear here.
    InlineBuffer!(char, 96) label;
    char[typeof(label).inlineCapacity + 1] terminated;
    assert(terminated.length == 97);

    static assert(HeapBuffer!int.inlineCapacity == 0);
    static assert(UniqueBuffer!(int, 4).inlineCapacity == 4);
}

@("buffer.inline.assignReplacesWholeValue")
@safe pure nothrow @nogc
unittest
{
    InlineBuffer!(char, 8) b;
    assert(b.assign("wayland"));
    assert(b[] == "wayland");

    // Refused, and the old value survives — which is exactly what separates
    // `assign` from `clear` followed by a write.
    assert(!b.assign("too-long!"));
    assert(b[] == "wayland");

    assert(b.assign(""));
    assert(b.length == 0);
}

@("buffer.inline.clearResetsLength")
@safe pure nothrow @nogc
unittest
{
    // An inline-only buffer has no storage to release, so `clear` is the
    // length reset alone — and `clear` + `tryWrite` is how a fixed buffer
    // replaces its value.
    InlineBuffer!(char, 8) b;
    assert(b.tryWrite((scope ref BoundedSink!char w) { w.put("first"); }));
    b.clear();
    assert(b.length == 0);
    assert(b[] == "");
    assert(b.tryWrite((scope ref BoundedSink!char w) { w.put("second"); }));
    assert(b[] == "second");

    // The replacement is transactional: one that cannot fit leaves the buffer
    // empty rather than half-written.
    b.clear();
    assert(!b.tryWrite((scope ref BoundedSink!char w) { w.put("far too long"); }));
    assert(b[] == "");
}

@("buffer.opEquals.comparesContentsNotStorage")
@safe pure nothrow @nogc
unittest
{
    // BUF10: capacity beyond `length` never participates, so policies with
    // different residency compare equal when they hold the same elements.
    SharedBuffer!(char, 4) small;
    small ~= "abcdefgh";        // grown to the heap
    assert(small.onHeap);

    SharedBuffer!(char, 64) big;
    big ~= "abcdefgh";          // still inline
    assert(!big.onHeap);

    assert(small == big);
    assert(small == "abcdefgh");
}

@("buffer.opEquals.absentForElementsWithoutBooleanEquality")
@safe pure nothrow @nogc
unittest
{
    // A SIMD vector's `==` is a mask, so a struct holding one has no `bool`
    // equality: the buffer still holds it, it just cannot be compared.
    import core.simd : float4;

    static struct Quad
    {
        float4 corner;
    }

    UniqueBuffer!Quad b;
    b ~= Quad(float4(1));
    assert(b.length == 1 && b[][0].corner.array == [1, 1, 1, 1]);
    static assert(!__traits(compiles, b == b[]));
}

@("buffer.HeapBuffer.reserveSizesItBeforeUse")
@safe pure nothrow @nogc
unittest
{
    // BUF11: a heap-only buffer has no `N` to raise, so `reserve` is the only
    // way to size it up front.
    HeapBuffer!int b;
    b.reserve(64);
    assert(b.capacity >= 64);
    assert(b.length == 0);

    foreach (i; 0 .. 64)
        b ~= i;
    assert(b.length == 64);
    assert(b[][63] == 63);
}

// ─────────────────────────────────────────────────────────────────────────────
// Heap-only and inline-unique: the two policies with no small-buffer union.
// ─────────────────────────────────────────────────────────────────────────────

@("buffer.HeapBuffer.moveAssignTransfersBlock")
@safe pure nothrow @nogc
unittest
{
    // `onHeap` is the block for a heap-only policy, so the moved-from rvalue
    // must be stripped of it — zeroing its length alone left its destructor
    // freeing the block the assignee had just taken.
    static HeapBuffer!int make() @safe pure nothrow @nogc
    {
        HeapBuffer!int r;
        r ~= [1, 2, 3];
        return r;
    }

    HeapBuffer!int a;
    a = make();
    assert(a.onHeap && a.refCount == 1);

    // A fresh same-sized allocation must not land on `a`'s block.
    HeapBuffer!int other;
    other ~= [7, 7, 7];
    assert(a[] == [1, 2, 3]);
    assert((() @trusted => a._block.ptr !is other._block.ptr)());

    import std.algorithm.mutation : move;
    HeapBuffer!(int, Storage.unique) u;
    u ~= iota(5);
    HeapBuffer!(int, Storage.unique) v;
    v = move(u);
    assert(u.length == 0 && !u.onHeap);
    HeapBuffer!(int, Storage.unique) w;
    w ~= iota(5);
    assert(v[] == [0, 1, 2, 3, 4]);
    assert((() @trusted => v._block.ptr !is w._block.ptr)());
}

@("buffer.HeapBuffer.copyOnWrite")
@safe pure nothrow @nogc
unittest
{
    HeapBuffer!int a;
    a ~= [1, 2, 3];
    auto b = a;                          // shares the block
    assert(a.refCount == 2 && b.refCount == 2);

    b ~= 4;                              // clones
    assert(a.refCount == 1 && b.refCount == 1);
    assert(a[] == [1, 2, 3] && b[] == [1, 2, 3, 4]);

    const reader = a.borrow;
    assert(a.refCount == 2 && reader[] == [1, 2, 3]);
}

@("buffer.HeapBuffer.putRangeReusesReservedBlock")
@safe pure nothrow @nogc
unittest
{
    // The known-length range path used to take the inline->heap transition on
    // "empty", allocating a second block over the reserved one.
    HeapBuffer!int b;
    b.reserve(64);
    const p = (() @trusted => b._block.ptr)();
    b ~= iota(5);
    assert(b.capacity >= 64);
    assert((() @trusted => b._block.ptr is p)());
    assert(b[] == [0, 1, 2, 3, 4]);
}

@("buffer.HeapBuffer.shrinkKeepsBlock")
@safe pure nothrow @nogc
unittest
{
    // A heap-only policy has nothing to revert to, so every shrink keeps the
    // block: one `reserve` serves a buffer that is drained and refilled.
    HeapBuffer!int b;
    b.reserve(64);
    const cap = b.capacity;
    const p = (() @trusted => b._block.ptr)();

    b ~= 1;
    b.popBack();
    assert(b.empty && b.onHeap && b.capacity == cap);

    b ~= [1, 2, 3];
    b.length = 0;
    assert(b.empty && b.onHeap && b.capacity == cap);

    b ~= [1, 2, 3];
    b.clear();
    assert(b.empty && b.onHeap && b.capacity == cap);

    foreach (i; 0 .. 64)
        b ~= i;
    assert(b.capacity == cap);
    assert((() @trusted => b._block.ptr is p)());
}

@("buffer.HeapBuffer.toOwnedDetachesWhenEmpty")
@safe pure nothrow @nogc
unittest
{
    HeapBuffer!int a;
    a.reserve(8);
    auto b = a;
    assert(a.refCount == 2);

    auto owned = b.toOwned();
    assert(owned.refCount == 1);
    assert(a.refCount == 2);
    assert(owned.capacity == a.capacity);
}

@("buffer.HeapBuffer.uniqueToShared")
@safe pure nothrow @nogc
unittest
{
    HeapBuffer!(int, Storage.unique) u;
    u ~= iota(5);
    const cap = u.capacity;

    auto sh = u.toShared();
    static assert(is(typeof(sh) == HeapBuffer!int));
    assert(u.length == 0 && !u.onHeap);
    assert(sh.onHeap && sh.capacity == cap && sh.refCount == 1);
    assert(sh[] == [0, 1, 2, 3, 4]);
}

@("buffer.inline.uniqueIsMoveOnlyAndPromotes")
@safe pure nothrow @nogc
unittest
{
    // BUF7 for `inline | unique`: the policy instantiates, cannot be copied,
    // and promotes to the copyable inline policy by copying its elements.
    alias U = InlineBuffer!(char, 8, Storage.unique);
    static assert(!__traits(isCopyable, U));
    static assert(__traits(isCopyable, InlineBuffer!(char, 8)));

    U u;
    assert(u.tryWrite((scope ref BoundedSink!char w) { w.put("abc"); }));
    assert(u[] == "abc");

    auto sh = u.toShared();
    static assert(is(typeof(sh) == InlineBuffer!(char, 8)));
    assert(u.length == 0);
    assert(sh[] == "abc");
    auto copy = sh;
    assert(copy[] == "abc");
}

@("buffer.inline.tryWriteAcceptsSystemCallback")
@system pure nothrow @nogc
unittest
{
    // WRT6 on the member: a callback that is not `@safe` takes the deduced
    // overload. (`pure nothrow @nogc` are the buffer's own attributes and
    // still apply — the struct is declared under them.)
    int seen;
    InlineBuffer!(char, 8) b;
    assert(b.tryWrite((scope ref BoundedSink!char w) @system {
        seen = 1;
        w.put("sys");
    }));
    assert(b[] == "sys" && seen == 1);
}

@("buffer.inline.tryWriteOverflowKeepsExistingValue")
@safe pure nothrow @nogc
unittest
{
    InlineBuffer!(char, 8) b;
    assert(b.tryWrite((scope ref BoundedSink!char w) { w.put("abc"); }));

    // Six more do not fit after three; the value must be exactly what it was.
    assert(!b.tryWrite((scope ref BoundedSink!char w) { w.put("defghi"); }));
    assert(b[] == "abc");

    // Five do.
    assert(b.tryWrite((scope ref BoundedSink!char w) { w.put("defgh"); }));
    assert(b[] == "abcdefgh");

    // Full: an empty write still succeeds, one element does not.
    assert(b.tryWrite((scope ref BoundedSink!char w) {}));
    assert(!b.tryWrite((scope ref BoundedSink!char w) { w.put('x'); }));
    assert(b[] == "abcdefgh");
}

@("buffer.aliases.rejectStorageBitsInExtra")
unittest
{
    // `extra` is the ownership axis; a residency bit there would silently
    // turn one alias into another policy.
    static assert(!__traits(compiles, InlineBuffer!(char, 8, Storage.heap)));
    static assert(!__traits(compiles, HeapBuffer!(char, Storage.inline)));
    static assert(__traits(compiles, InlineBuffer!(char, 8, Storage.unique)));
    static assert(__traits(compiles, HeapBuffer!(char, Storage.unique)));
}

// A buffer held by a struct whose methods take `this` as `scope` — a lexer
// storing its error, say — must be writable there: every mutator declares
// `this` as `scope`, so the enclosing method's `@safe` inference does not
// hinge on the order in which the compiler analyzed the buffer's members.
@("Buffer.scope.writableThroughScopeThis")
@safe pure nothrow @nogc
unittest
{
    static struct Holder
    {
        SharedBuffer!(char, 8) note;
        UniqueBuffer!(int, 4) ints;
        InlineBuffer!(char, 8) fixed;

        void fill() scope @safe
        {
            note ~= "abc";
            note ~= 'd';
            note.clear();
            note ~= "xy";
            SharedBuffer!(char, 8) other;
            other ~= "z";
            note = other;
            ints.put(1);
            ints ~= 2;
            fixed.assign("ok");
            fixed.clear();
        }

        // A copy taken from a `scope` buffer: the copy constructors declare
        // their source `scope`, since a shared block is refcounted rather
        // than borrowed, so the copy is not tied to the source's lifetime.
        SharedBuffer!(char, 8) copyOfNote() scope @safe => note;
        SharedBuffer!(char, 8) assignedNote() scope @safe
        {
            SharedBuffer!(char, 8) copy;
            copy = note;
            return copy;
        }
    }

    Holder h;
    h.fill();
    assert(h.note[] == "z");
    assert(h.copyOfNote()[] == "z");
    assert(h.assignedNote()[] == "z");
    static immutable int[2] want = [1, 2];
    assert(h.ints[] == want[]);
    assert(h.fixed.length == 0);
}

@("Buffer.writePretty.escapesStrings")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.prettyprint : PrettyPrintOptions;

    SharedBuffer!(char, 16) buf;
    buf ~= "hello\nworld";

    SharedBuffer!(char, 32) outBuf;
    buf.writePretty(outBuf, PrettyPrintOptions!void.plainText, 0);
    assert(outBuf[] == `"hello\nworld"`);

    outBuf.clear();
    buf.writePretty(outBuf);
    assert(outBuf[] == `"hello\nworld"`);
}

@("Buffer.writePretty.colored")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.prettyprint : PrettyPrintOptions;

    SharedBuffer!(char, 16) buf;
    buf ~= "hi";

    SharedBuffer!(char, 32) outBuf;
    buf.writePretty(outBuf, PrettyPrintOptions!void(colored: true), 0);
    assert(outBuf[] == "\x1b[36m\"hi\"\x1b[39m");
}

@("Buffer.writePretty.onlyCharBuffers")
unittest
{
    static assert(__traits(hasMember, Buffer!(char, 16), "writePretty"));
    static assert(__traits(hasMember, SharedBuffer!(char, 16), "writePretty"));
    static assert(__traits(hasMember, InlineBuffer!(char, 16), "writePretty"));
    static assert(!__traits(hasMember, Buffer!(int, 4), "writePretty"));
}

@("buffer.unique.holdsElementsWithMutableIndirections")
@system pure nothrow @nogc
unittest
{
    // An element holding a mutable pointer, such as a native handle, does not
    // copy from `const`: a unique buffer holds it, appending from mutable
    // slices; a copy-on-write buffer, whose `const` copies would hand out
    // mutable aliases, is refused.
    static struct Handle
    {
        int* target;
        size_t tag;
    }

    int[3] targets;
    UniqueBuffer!(Handle, 2) handles;
    foreach (i; 0 .. 3)
        handles.put(Handle(&targets[i], i));
    Handle[2] more = [Handle(&targets[0], 3), Handle(&targets[1], 4)];
    handles.put(more[]);
    assert(handles.length == 5 && handles[4].tag == 4);
    *handles[2].target = 7;
    assert(targets[2] == 7);
    handles.popBack();
    assert(handles.length == 4);

    static assert(!__traits(compiles, SharedBuffer!Handle.init));
    static assert(!__traits(compiles, handles.toShared()));
}

// Every growable storage policy against a plain array, over random (seeded)
// sequences of appends (an element, a slice, a slice of the buffer itself,
// an input range), `reserve`, a growing or shrinking `length`, `popBack`,
// both `clear`s, `shrinkToFit`, and, for a copy-on-write buffer, copies
// written through on either side: each append's fast path (free inline or
// unique heap slots, the inline bulk copy) against the growth path, with
// elements plain, holding indirections, and with a postblit.
@("Buffer.appendModel.everyPolicy")
@system unittest
{
    import std.algorithm.iteration : map;
    import std.meta : AliasSeq;
    import std.range : iota;
    import std.traits : hasMember;

    static struct Counted
    {
        int value;
        this(this) @safe pure nothrow @nogc {} // an elaborate copy: unique appends take the copying path
    }
    static T make(T)(int v)
    {
        static if (is(T == int))
            return v;
        else static if (is(T == string))
        {
            static immutable string[5] texts = ["", "a", "bc", "def", "ghij"];
            return texts[v % 5];
        }
        else
            return T(v);
    }
    static void check(B, T)(ref B b, const(T)[] model, size_t step)
    {
        assert(b.length == model.length, "length");
        foreach (i, ref e; model)
            assert(b[i] == e, "element");
    }

    ulong state = 0x6A09_E667_F3BC_C908;
    ulong next()
    {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        return state;
    }
    void exercise(B, T)()
    {
        enum copyable = __traits(isCopyable, B);
        exerciseRounds!(B, T, copyable)();
    }
    void exerciseRounds(B, T, bool copyable)()
    {
        foreach (round; 0 .. 60)
        {
            B b;
            T[] model;
            static if (copyable)
            {
                B copy;
                T[] copyModel;
            }
            foreach (step; 0 .. 60)
            {
                const v = cast(int) (next() % 1000);
                final switch (next() % 11)
                {
                case 0:
                    b.put(make!T(v));
                    model ~= make!T(v);
                    break;
                case 1:
                    b ~= make!T(v);
                    model ~= make!T(v);
                    break;
                case 2:
                    auto fresh = new T[](next() % 9);
                    foreach (i, ref e; fresh)
                        e = make!T(v + cast(int) i);
                    b.put(fresh);
                    model ~= fresh;
                    break;
                case 3:
                    // A slice of the buffer itself, which growth may move.
                    if (!model.length)
                        break;
                    const from = next() % model.length, to = from + next() % (model.length - from + 1);
                    b.put(b[from .. to]);
                    model ~= model[from .. to];
                    break;
                case 4:
                    const n = cast(int) (next() % 7);
                    b.put(iota(n).map!(i => make!T(v + i)));
                    foreach (i; 0 .. n)
                        model ~= make!T(v + i);
                    break;
                case 5:
                    b.reserve(next() % 40);
                    break;
                case 6:
                    const n = next() % (model.length + 5);
                    b.length = n;
                    if (n <= model.length)
                        model = model[0 .. n];
                    else
                        foreach (_; model.length .. n)
                            model ~= T.init;
                    break;
                case 7:
                    if (model.length)
                    {
                        b.popBack();
                        model = model[0 .. $ - 1];
                    }
                    break;
                case 8:
                    b.clear(next() % 2 == 0);
                    model = null;
                    break;
                case 9:
                    static if (hasMember!(B, "shrinkToFit"))
                        b.shrinkToFit();
                    break;
                case 10:
                    // A copy, kept while the original changes (and changed while kept).
                    static if (copyable)
                    {
                        if (next() % 2)
                        {
                            copy = b;
                            copyModel = model.dup;
                        }
                        else
                        {
                            copy.put(make!T(v));
                            copyModel ~= make!T(v);
                        }
                    }
                    break;
                }
                check!(B, T)(b, model, step);
                static if (copyable)
                    check!(B, T)(copy, copyModel, step);
            }
        }
    }
    static foreach (T; AliasSeq!(int, string, Counted))
    {
        exercise!(UniqueBuffer!(T, 1), T)();
        exercise!(UniqueBuffer!(T, 4), T)();
        exercise!(SharedBuffer!(T, 1), T)();
        exercise!(SharedBuffer!(T, 4), T)();
        exercise!(HeapBuffer!T, T)();
        exercise!(HeapBuffer!(T, Storage.unique), T)();
    }
}

// A move-only element (`BUF19`): a unique buffer moves it in, relocates it
// when it grows, and destroys it exactly once — so a buffer of buffers owns
// its children. Copying such a buffer does not compile.
@("Buffer.moveOnlyElements")
@safe nothrow @nogc
unittest
{
    import core.lifetime : move;

    static int live;
    static struct Owned
    {
        int x;
        this(int x) @safe nothrow @nogc { this.x = x; debug ++live; }
        @disable this(this);
        ~this() @safe nothrow @nogc { debug if (x) --live; }
    }
    static assert(!__traits(isCopyable, Owned));

    static void check(B)()
    {
        {
            B b;
            foreach (i; 1 .. 40) // past the inline slots and through growth
                b.put(Owned(i));
            assert(b.length == 39 && b[0].x == 1 && b[38].x == 39);
            debug assert(live == 39);
            b.popBack(); // the slot keeps it until reused or freed (`BUF13`)
            b.put(Owned(39)); // which destroys it
            debug assert(live == 39, "a reused slot destroys what it held");
            b.popBack();
            B c = move(b);
            assert(c.length == 38 && c[37].x == 38);
            B d;
            d = move(c);
            assert(d.length == 38);
            d.clear();
            // A heap-only `clear` keeps its block (`BUF15`), elements and all,
            // for the slots' next use or the destructor to destroy.
            static if (B.inlineCapacity > 0)
                debug assert(live == 0, "clear destroys each once");
            d.put(Owned(7));
            static assert(!__traits(compiles, { B e = d; }));
            static assert(!__traits(compiles, { Owned o; d.put(o); }));
        }
        debug assert(live == 0, "the destructor destroys each once");
    }
    check!(UniqueBuffer!(Owned, 1))();
    check!(UniqueBuffer!(Owned, 4))();
    check!(HeapBuffer!(Owned, Storage.unique))();

    // The case that asked for it: a buffer of buffers.
    UniqueBuffer!(UniqueBuffer!int) outer;
    foreach (i; 0 .. 5)
    {
        outer.put(UniqueBuffer!int.init);
        foreach (j; 0 .. 20)
            outer[i].put(j * i);
    }
    assert(outer.length == 5 && outer[4].length == 20 && outer[4][19] == 76);
    outer[2].clear();
    assert(outer[2].empty && outer[3][1] == 3);

    // An `immutable` field cannot be assigned, so the element is emplaced.
    static struct Fixed
    {
        immutable int id;
        @disable this(this);
    }
    UniqueBuffer!(Fixed, 2) fixed;
    foreach (i; 0 .. 9)
        fixed.put(Fixed(i));
    assert(fixed.length == 9 && fixed[8].id == 8);

    // An element that keeps its own address is moved through its move
    // constructor: to the heap, and through growth.
    static struct Anchored
    {
        int x;
        Anchored* self;
        this(int x) @safe pure nothrow @nogc { this.x = x; }
        @disable this(ref Anchored);
        this(Anchored rhs) @trusted pure nothrow @nogc
        {
            x = rhs.x;
            self = &this;
            rhs.x = -1; // moved from
        }
    }
    static assert(__traits(hasMoveConstructor, Anchored));
    UniqueBuffer!(Anchored, 2) anchored;
    foreach (i; 0 .. 40)
    {
        anchored.put(Anchored(i));
        () @trusted { anchored[i].self = &anchored[i]; }();
    }
    foreach (i; 0 .. 40)
        assert((() @trusted => anchored[i].self is &anchored[i])() && anchored[i].x == i);

    // Every relocation moves through it: growth by `reserve`, and
    // `shrinkToFit` onto a smaller block.
    bool anchoredHome(size_t n) @trusted
    {
        foreach (i; 0 .. n)
            if (anchored[i].self !is &anchored[i] || anchored[i].x != i)
                return false;
        return true;
    }
    anchored.reserve(500);
    assert(anchoredHome(40), "reserve moves through the move constructor");
    anchored.length = 10;
    anchored.shrinkToFit();
    assert(anchoredHome(10), "shrinkToFit moves through the move constructor");

    // Pointer-free, the same: `realloc` would move it without asking.
    static struct At
    {
        int x;
        size_t at;
        this(int x) @safe pure nothrow @nogc { this.x = x; }
        @disable this(ref At);
        this(At rhs) @trusted pure nothrow @nogc { x = rhs.x; at = cast(size_t) &this; }
    }
    HeapBuffer!(At, Storage.unique) ats;
    foreach (i; 0 .. 20)
    {
        ats.put(At(i));
        () @trusted { ats[i].at = cast(size_t) &ats[i]; }();
    }
    ats.reserve(5000);
    foreach (i; 0 .. 20)
        assert((() @trusted => ats[i].at == cast(size_t) &ats[i])(), "realloc skipped the move");
    ats.length = 5;
    ats.shrinkToFit();
    foreach (i; 0 .. 5)
        assert((() @trusted => ats[i].at == cast(size_t) &ats[i])(), "shrinkToFit skipped the move");

    // A static array of them has no constructor, but its elements move.
    UniqueBuffer!(Anchored[1], 2) arrays;
    foreach (i; 0 .. 6)
    {
        arrays.put([Anchored(i)]);
        () @trusted { arrays[i][0].self = &arrays[i][0]; }();
    }
    foreach (i; 0 .. 6)
        assert((() @trusted => arrays[i][0].self is &arrays[i][0])());

    // A buffer holding them inline moves them through it when it moves, and
    // so does a buffer of such buffers as it grows.
    static assert(__traits(hasMoveConstructor, UniqueBuffer!(Anchored, 4)));
    UniqueBuffer!(Anchored, 4) held;
    held.put(Anchored(7));
    () @trusted { held[0].self = &held[0]; }();
    UniqueBuffer!(UniqueBuffer!(Anchored, 4), 1) nest;
    () @trusted
    {
        auto movedHeld = __rvalue(held);
        assert(movedHeld[0].self is &movedHeld[0] && movedHeld[0].x == 7,
            "an inline buffer's move skipped the element's");
        assert(held.length == 0);
        nest.put(__rvalue(movedHeld));
    }();
    foreach (i; 0 .. 20)
        nest.put(UniqueBuffer!(Anchored, 4).init);
    assert((() @trusted => nest[0][0].self is &nest[0][0])() && nest[0][0].x == 7,
        "growing a buffer of buffers skipped the element's move");

    // Copyable too, it still moves through it when storage relocates it.
    static struct Both
    {
        int x;
        size_t at;
        this(int x) @safe pure nothrow @nogc { this.x = x; }
        this(ref return scope const Both rhs) @safe pure nothrow @nogc { x = rhs.x; }
        this(Both rhs) @trusted pure nothrow @nogc { x = rhs.x; at = cast(size_t) &this; }
    }
    UniqueBuffer!(Both, 2) boths;
    foreach (i; 0 .. 20)
    {
        boths.put(Both(i));
        () @trusted { boths[i].at = cast(size_t) &boths[i]; }();
    }
    boths.reserve(500);
    foreach (i; 0 .. 20)
        assert((() @trusted => boths[i].at == cast(size_t) &boths[i])() && boths[i].x == i,
            "a copyable element was copied, not moved");

    // With a destructor too: every append and relocation leaves exactly one
    // owner, and each moved-from value is destroyed exactly once.
    static int owners, moves, movedFromDestroyed;
    static struct Res
    {
        int id;
        bool movedFrom;
        this(int id) @safe pure nothrow @nogc { this.id = id; debug ++owners; }
        @disable this(ref Res);
        this(Res rhs) @safe pure nothrow @nogc
        {
            id = rhs.id;
            rhs.id = 0;
            rhs.movedFrom = true;
            debug ++moves;
        }
        ~this() @safe pure nothrow @nogc
        {
            debug
            {
                if (id)
                    --owners;
                if (movedFrom)
                    ++movedFromDestroyed;
            }
        }
    }
    {
        UniqueBuffer!(Res, 2) res;
        foreach (i; 1 .. 21)
            res.put(Res(i));
        res ~= Res(21);
        debug assert(owners == 21, "an append left a second owner, or none");
        res.reserve(300);
        res.length = 5;
        res.shrinkToFit();
        foreach (i; 0 .. 5)
            assert(res[i].id == i + 1);
        debug assert(owners == 5);
        debug assert(moves > 0 && movedFromDestroyed == moves,
            "a moved-from value was destroyed more or less than once");
    }
    debug assert(owners == 0);

    // A move constructor that is not `@safe` would be called from `@safe`
    // appends, so the buffer refuses it; so for one a field moves through.
    static struct Unchecked
    {
        int x;
        @disable this(ref Unchecked);
        this(Unchecked rhs) @system pure nothrow @nogc { x = rhs.x; }
    }
    static struct HoldsUnchecked { Unchecked u; }
    // A wrapper moves through the move constructor the compiler generates
    // for it; where it generates one `@disable`d, the buffer refuses the
    // type up front.
    static struct Wraps
    {
        Res r;
    }
    static assert(__traits(compiles, UniqueBuffer!(Wraps, 2)));
    static struct Bare
    {
        int id;
        @disable this(ref Bare);
        this(Bare rhs) @safe { id = rhs.id; }
        ~this() @safe {}
    }
    static struct WrapsBare
    {
        Bare b;
    }
    static assert(!__traits(compiles, (ref WrapsBare a) { WrapsBare c = __rvalue(a); }));
    static assert(!__traits(compiles, UniqueBuffer!(WrapsBare, 2)));
    static assert(!__traits(compiles, UniqueBuffer!(Unchecked, 2)));
    static assert(!__traits(compiles, UniqueBuffer!(HoldsUnchecked, 2)));

    // The legacy blit hook is refused, with what to write instead.
    static struct Legacy
    {
        int x;
        @disable this(this);
        void opPostMove(const ref Legacy) @safe pure nothrow @nogc {}
    }
    static assert(!__traits(compiles, UniqueBuffer!(Legacy, 2)));

    // Copy-on-write cannot hold what it cannot copy.
    static assert(!__traits(compiles, SharedBuffer!(Owned, 4)));
}
