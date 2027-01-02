/**
The currency and the protocol of range allocators.

A range allocator subdivides a space it can never touch: a GPU heap, a
texture heap, a descriptor heap. It hands out $(LREF Extent)s — an offset and
a length in an abstract space, in a $(I unit) the type names (bytes, slots) —
instead of `void[]`. An `Extent` holds no pointer, so nothing that receives
one can dereference the managed space.

The protocol is `std.experimental.allocator`'s untyped protocol with the
currency changed, and its rules kept: capability by presence, and never a
primitive that always fails. `E` is the allocator's extent type.

$(TABLE
$(TR $(TH Prototype) $(TH Meaning))
$(TR $(TD `ulong alignment`) $(TD Required: every extent's offset is a multiple of it. An `enum`, a field or a property.))
$(TR $(TD `E allocate(ulong n)`) $(TD Required: `n` units, or the empty extent. `allocate(0)` is empty.))
$(TR $(TD `E alignedAllocate(ulong n, ulong a)`) $(TD Like `allocate`, the offset a multiple of `a`, a power of two.))
$(TR $(TD `ulong goodAllocSize(ulong n)`) $(TD The units a request for `n` occupies.))
$(TR $(TD `bool deallocate(E e)`) $(TD Returns `e`. The empty extent: `true`, and nothing changes.))
$(TR $(TD `bool deallocateAll()`) $(TD Returns every extent.))
$(TR $(TD `Ternary owns(E e)`) $(TD Whether `e` lies in the space this allocator hands out, not whether it is live.))
$(TR $(TD `bool expand(ref E e, ulong delta)`) $(TD Grows `e` in place by `delta` units.))
$(TR $(TD `Ternary empty()`) $(TD Whether nothing is allocated.))
$(TR $(TD `E allocateAll()`) $(TD The whole space, if nothing is allocated.))
$(TR $(TD `ulong available()`) $(TD The free units in all free ranges together. Not "the largest request that succeeds".))
$(TR $(TD `E space()`) $(TD The extent of the whole space this allocator hands out within.))
$(TR $(TD `bool isLive(E e)`) $(TD Whether no unit of `e`, as handed out, is free or retired.))
$(TR $(TD `bool freesInAnyOrder()`) $(TD A declaration, always `true`: any live extent can be freed, in any order. An allocator that cannot must not define it.))
$(TR $(TD `ref RetirementMark retirementMark()`) $(TD Who retires into it ($(REF RetirementMark, sparkles,range_alloc,marks)).))
$(TR $(TD `ref BusyMark busyMark()`) $(TD Whether a call runs over it ($(REF BusyMark, sparkles,range_alloc,marks)).))
$(TR $(TD `bool deallocateAllAt(ulong point)`) $(TD A retiring allocator's bulk reset at a point of its timeline.))
$(TR $(TD `ulong lastUsePoint()`) $(TD The point a user on another queue waits for before touching the extent last handed out or grown; 0 for none.))
)

Only a retiring allocator with a clock defines the last two, and no combinator
forwards them.

There is no `reallocate`: moving an extent's contents is a GPU copy, which is
the caller's. $(LREF isRangeAllocator) rejects a type that defines one.

A parent held by reference is a pointer to an allocator (`StatsCollector!(A*)`)
or an allocator class: wherever this package takes an allocator type it takes
either, and asks the traits below of the type pointed to.
*/
module sparkles.range_alloc.extent;

public import std.typecons : Ternary;
public import sparkles.range_alloc.marks : BusyMark, RetirementMark;

/// Units. A range allocator's unit is part of its extents' type, so a byte
/// extent cannot be returned to a slot allocator.
struct Bytes
{
}

/// ditto
struct Slots
{
}

/**
`length` units at `offset` in an abstract space of `Unit`s. The empty extent
(`length == 0`) reports failure, as `null` does in the untyped protocol.
*/
struct Extent(Unit = Bytes)
{
    ulong offset; ///
    ulong length; ///

    /// `false` for the empty extent.
    bool opCast(T : bool)() const @safe pure nothrow @nogc => length != 0;

    /// One past the last unit.
    ulong end() const @safe pure nothrow @nogc => offset + length;

    /// Whether `inner` lies within this extent.
    bool contains(in Extent inner) const @safe pure nothrow @nogc
        => inner.offset >= offset && inner.offset - offset <= length // no sum to wrap
            && inner.length <= length - (inner.offset - offset);

    /// Whether the two share a unit.
    bool overlaps(in Extent other) const @safe pure nothrow @nogc
        => length && other.length
            && (offset <= other.offset ? other.offset - offset < length : offset - other.offset < other.length);
}

/// The smallest extent that holds both; the other one when one is empty.
E hull(E)(in E a, in E b)
if (isExtent!E)
{
    if (!a.length || !b.length)
        return a.length ? a : b;
    const from = a.offset < b.offset ? a.offset : b.offset;
    // From `from`, for an end of 2^64 does not fit.
    const x = a.offset - from + a.length, y = b.offset - from + b.length;
    return E(from, x > y ? x : y);
}

///
@("extent.basics")
@safe pure nothrow @nogc
unittest
{
    const e = Extent!Bytes(64, 32);
    assert(e && e.end == 96);
    assert(!Extent!Bytes.init);
    assert(e.contains(Extent!Bytes(64, 1)) && !e.contains(Extent!Bytes(90, 7)));
    assert(e.overlaps(Extent!Bytes(95, 1)) && !e.overlaps(Extent!Bytes(96, 1)));
    assert(hull(e, Extent!Bytes(0, 8)) == Extent!Bytes(0, 96) && hull(e, Extent!Bytes()) == e);
    // Units are part of the type.
    static assert(!is(Extent!Bytes == Extent!Slots));
}

/// Whether `E` is an `Extent` of some unit.
enum bool isExtent(E) = is(E == Extent!U, U);

/// The unit of an `Extent` type.
template UnitOf(E)
if (isExtent!E)
{
    static if (is(E == Extent!U, U))
        alias UnitOf = U;
}

/// The type a parent of type `A` is asked about: what `A` points to when it
/// is a pointer, `A` itself otherwise.
template AllocatorOf(A)
{
    static if (is(A == T*, T))
        alias AllocatorOf = T;
    else
        alias AllocatorOf = A;
}

// ── exact signatures, by introspection ──────────────────────────────────────────
//
// A primitive counts when `A` has a member function of its name with a
// non-template overload whose signature is exactly the protocol's: the
// parameter types (value parameters may be `const`/`in`; none `ref`, `out`
// or `lazy`), `expand`'s extent by mutable `ref`, and the result type, by
// `ref` for the two marks and only for them; not `@disable`d, not variadic,
// and callable on a mutable receiver (not an `immutable` or `shared` method),
// which an actual call with the protocol's argument types confirms. A
// `double` request, a `uint` count, a `ref const` extent or a `bool` `owns`
// is not the primitive.
//
// Templates never count: their signature exists only once instantiated, and
// no probe of the calls one accepts pins it down (`ref ulong`, a variadic
// tail, a fixed wrong type behind a defaulted parameter all slip past). The
// combinators that forward declare exact non-template forwarders instead.

// Stands for "any `Extent`" as the expected result of `allocate`.
private struct AnyExtent
{
}

private template isExactFunction(alias f, R, bool refResult, bool firstByRef, Params...)
{
    // The compiler's own traits, not `std.traits`: these run for every
    // primitive of every allocator type a program composes.
    static if (__traits(isTemplate, f) || !is(typeof(f) Given == function))
        enum isExactFunction = false;
    else static if (Given.length != Params.length || __traits(isDisabled, f)
        || __traits(getFunctionVariadicStyle, f) != "none"
        // A private overload is no capability callers can use.
        || (__traits(getVisibility, f) != "public" && __traits(getVisibility, f) != "export")
        || !attributesFit(refResult, __traits(getFunctionAttributes, f)))
        enum isExactFunction = false;
    else
    {
        static if (!is(typeof(f) Result == return))
            enum bool resultOk = false;
        else static if (is(R == AnyExtent))
            enum bool resultOk = isExtent!Result;
        else
            enum bool resultOk = is(Result == R);
        static if (!resultOk)
            enum isExactFunction = false;
        else static if (Params.length == 0)
            enum isExactFunction = true;
        else static if (Params.length == 1)
            enum isExactFunction = fits!(Given[0], Params[0], firstByRef,
                [__traits(getParameterStorageClasses, f, 0)]);
        else static if (Params.length == 2)
            enum isExactFunction = fits!(Given[0], Params[0], firstByRef,
                [__traits(getParameterStorageClasses, f, 0)])
                && fits!(Given[1], Params[1], false, [__traits(getParameterStorageClasses, f, 1)]);
        else
            static assert(0, "a primitive takes at most two parameters");
    }
}

private bool attributesFit(bool refResult, const string[] attributes...) @safe pure nothrow @nogc
{
    bool byRef;
    foreach (a; attributes)
    {
        if (a == "immutable" || a == "shared")
            return false;
        byRef = byRef || a == "ref";
    }
    return byRef == refResult;
}

// A `Given` parameter with those storage classes is a `Wanted`.
private enum bool fits(Given, Wanted, bool byRef, string[] storage)
    = (byRef ? is(Given == Wanted) : is(const Given == const Wanted) && !is(Given == shared))
    && storageFits(byRef, storage);

private bool storageFits(bool byRef, const string[] storage) @safe pure nothrow @nogc
{
    bool isRef;
    foreach (c; storage)
    {
        if (c == "out" || c == "lazy")
            return false;
        isRef = isRef || c == "ref";
    }
    return isRef == byRef;
}

// Whether `T.name` has an overload of exactly `R name(Params)` (above).
private template hasExactOverload(T, string name, R, bool refResult, bool firstByRef, Params...)
{
    static if (!is(T == struct) && !is(T == class) && !is(T == interface) && !is(T == union))
        enum hasExactOverload = false;
    else static if (!__traits(hasMember, T, name))
        enum hasExactOverload = false;
    else static if (__traits(getOverloads, T, name).length == 1)
        enum hasExactOverload = isExactFunction!(__traits(getOverloads, T, name)[0], R, refResult, firstByRef,
            Params);
    else
        enum hasExactOverload = () {
            bool any;
            static foreach (f; __traits(getOverloads, T, name))
                any = any || isExactFunction!(f, R, refResult, firstByRef, Params);
            return any;
        }();
}

// The call on a mutable receiver, with lvalues of the protocol's types,
// compiles to exactly `R`: a constant `ulong(1)` would narrow to `uint` by
// value-range propagation. For a `ref` result, to an lvalue of it.
private enum bool callOk(T, string name, R, bool refResult, Params...) = __traits(compiles,
    (ref T a, ref Params args) {
        static assert(is(typeof(__traits(getMember, a, name)(args)) == R));
        static if (refResult)
            (ref R r) {}(__traits(getMember, a, name)(args));
    });

private template has(A, string name, R, bool refResult, bool firstByRef, Params...)
{
    static if (hasExactOverload!(AllocatorOf!A, name, R, refResult, firstByRef, Params))
        enum has = callOk!(AllocatorOf!A, name, R, refResult, Params);
    else
        enum has = false;
}

/**
The concept. `A` is a range allocator when it has an `alignment` of type
`ulong`, and `Extent!U allocate(ulong)` exactly (a non-template overload,
above) — and no `reallocate`, which would need to copy what it cannot touch.
Every type it accepts has a usable `ExtentOf`.
*/
enum bool isRangeAllocator(A) = hasExactOverload!(AllocatorOf!A, "allocate", AnyExtent, false, false, ulong)
    && !__traits(hasMember, AllocatorOf!A, "reallocate")
    && __traits(compiles, (ref AllocatorOf!A a, ulong n) {
        auto al = a.alignment;
        static assert(is(typeof(al) == ulong));
        auto e = a.allocate(n);
        static assert(isExtent!(typeof(e)));
    });

/// The extent type of a range allocator (what its `allocate` returns).
template ExtentOf(A)
if (isRangeAllocator!A)
{
    alias ExtentOf = typeof((*cast(AllocatorOf!A*) null).allocate(ulong(1)));
}

/// The currency of any allocator: what it hands out and takes back. For a
/// range allocator it is `ExtentOf!A`; an allocator that names it (`Bound`:
/// a `Placed`) defines `alias Currency`.
template CurrencyOf(A)
{
    static if (__traits(hasMember, AllocatorOf!A, "Currency"))
        alias CurrencyOf = AllocatorOf!A.Currency;
    else
        alias CurrencyOf = typeof((*cast(AllocatorOf!A*) null).allocate(ulong(1)));
}

/// Whether `A` can be a parent at all: a range allocator, or one that names
/// another currency (a `Bound`).
template isAllocator(A)
{
    static if (isRangeAllocator!A)
        enum isAllocator = true;
    else static if (is(AllocatorOf!A == struct) || is(AllocatorOf!A == class) || is(AllocatorOf!A == interface))
        enum isAllocator = __traits(hasMember, AllocatorOf!A, "Currency")
            && __traits(hasMember, AllocatorOf!A, "allocate");
    else
        enum isAllocator = false;
}

/// The optional primitives, by name, in the order of the table above.
static immutable string[] optionalPrimitives = [
    "alignedAllocate", "goodAllocSize", "deallocate", "deallocateAll", "owns", "expand", "empty", "allocateAll",
    "available", "space", "isLive", "freesInAnyOrder", "retirementMark", "busyMark", "deallocateAllAt",
    "lastUsePoint",
];

/**
Whether `A` has the primitive `name`, in its own currency: for a range
allocator that is its extent, for a `Bound` a `Placed`. Every combinator
detects its parents' primitives with this, never by whether a call compiles
or a member of the name exists.
*/
template hasPrimitiveIn(A, string name)
{
    // The signatures that name no currency first: they can be asked of any type.
    static if (name == "goodAllocSize")
        enum hasPrimitiveIn = has!(A, name, ulong, false, false, ulong);
    else static if (name == "deallocateAll" || name == "freesInAnyOrder")
        enum hasPrimitiveIn = has!(A, name, bool, false, false);
    else static if (name == "empty")
        enum hasPrimitiveIn = has!(A, name, Ternary, false, false);
    else static if (name == "available" || name == "lastUsePoint")
        enum hasPrimitiveIn = has!(A, name, ulong, false, false);
    else static if (name == "deallocateAllAt")
        enum hasPrimitiveIn = has!(A, name, bool, false, false, ulong);
    else static if (name == "retirementMark")
        enum hasPrimitiveIn = has!(A, name, RetirementMark, true, false);
    else static if (name == "busyMark")
        enum hasPrimitiveIn = has!(A, name, BusyMark, true, false);
    else static if (!__traits(compiles, CurrencyOf!A))
        enum hasPrimitiveIn = false;
    else
    {
        alias C = CurrencyOf!A;
        static if (name == "allocate")
            enum hasPrimitiveIn = has!(A, name, C, false, false, ulong);
        else static if (name == "alignedAllocate")
            enum hasPrimitiveIn = has!(A, name, C, false, false, ulong, ulong);
        else static if (name == "deallocate" || name == "isLive")
            enum hasPrimitiveIn = has!(A, name, bool, false, false, C);
        else static if (name == "owns")
            enum hasPrimitiveIn = has!(A, name, Ternary, false, false, C);
        else static if (name == "expand")
            enum hasPrimitiveIn = has!(A, name, bool, false, true, C, ulong);
        else static if (name == "allocateAll" || name == "space")
            enum hasPrimitiveIn = has!(A, name, C, false, false);
        else
            static assert(0, "no primitive `" ~ name ~ "`");
    }
}

/// Whether the range allocator `A` has the optional primitive `name`.
enum bool hasPrimitive(A, string name) = isRangeAllocator!A && hasPrimitiveIn!(A, name);

/// Each optional primitive's own trait.
enum bool hasAlignedAllocate(A) = hasPrimitive!(A, "alignedAllocate");
/// ditto
enum bool hasGoodAllocSize(A) = hasPrimitive!(A, "goodAllocSize");
/// ditto
enum bool hasDeallocate(A) = hasPrimitive!(A, "deallocate");
/// ditto
enum bool hasDeallocateAll(A) = hasPrimitive!(A, "deallocateAll");
/// ditto
enum bool hasOwns(A) = hasPrimitive!(A, "owns");
/// ditto
enum bool hasExpand(A) = hasPrimitive!(A, "expand");
/// ditto
enum bool hasEmpty(A) = hasPrimitive!(A, "empty");
/// ditto
enum bool hasAllocateAll(A) = hasPrimitive!(A, "allocateAll");
/// ditto
enum bool hasAvailable(A) = hasPrimitive!(A, "available");
/// ditto
enum bool hasSpace(A) = hasPrimitive!(A, "space");
/// ditto
enum bool hasIsLive(A) = hasPrimitive!(A, "isLive");
/// ditto
enum bool hasFreesInAnyOrder(A) = hasPrimitive!(A, "freesInAnyOrder");
/// ditto; of a `Bound` too, whose currency is no extent
enum bool hasRetirementMark(A) = hasPrimitiveIn!(A, "retirementMark");
/// ditto
enum bool hasBusyMark(A) = hasPrimitiveIn!(A, "busyMark");
/// ditto
enum bool hasDeallocateAllAt(A) = hasPrimitive!(A, "deallocateAllAt");
/// ditto
enum bool hasLastUsePoint(A) = hasPrimitive!(A, "lastUsePoint");

/**
`n` rounded up to a multiple of `a`, a power of two. The caller keeps the
result representable (`n <= ulong.max - (a - 1)`); where it may not, use
$(LREF tryRoundUp).
*/
ulong roundUp(ulong n, ulong a) @safe pure nothrow @nogc
in (a && !(a & (a - 1)), "a power of two")
    => (n + a - 1) & ~(a - 1);

/// `n` rounded up to a multiple of `a` (a power of two) in `r`; `false`, and
/// `r` untouched, when the result does not fit in a `ulong`.
bool tryRoundUp(ulong n, ulong a, out ulong r) @safe pure nothrow @nogc
in (a && !(a & (a - 1)), "a power of two")
{
    if (n > ulong.max - (a - 1))
        return false;
    r = (n + a - 1) & ~(a - 1);
    return true;
}

/**
The number of `2^shift`-unit granules `n` units occupy: `ceil(n / 2^shift)`,
for any `n`, with no intermediate overflow (`(n + g - 1) >> shift` wraps to 0
for `n` near `ulong.max`).
*/
pragma(inline, true)
ulong granulesOf(ulong n, uint shift) @safe pure nothrow @nogc
    => n == 0 ? 0 : ((n - 1) >> shift) + 1;

/// Whether `a` is a nonzero power of two.
bool isPow2(ulong a) @safe pure nothrow @nogc => a && !(a & (a - 1));

///
@("extent.concept")
@safe pure nothrow @nogc
unittest
{
    static struct Minimal
    {
        enum ulong alignment = 1;
        Extent!Slots allocate(ulong n) => Extent!Slots(0, n);
    }

    static struct HandsOutMemory // the untyped protocol's currency: rejected
    {
        enum uint alignment = 16;
        void[] allocate(size_t n) => null;
    }

    static struct Moves // a `reallocate` would copy the space: rejected
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        bool reallocate(ref Extent!Bytes e, ulong n) => false;
    }

    static struct NoAlignment
    {
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
    }

    static assert(isRangeAllocator!Minimal);
    static assert(is(ExtentOf!Minimal == Extent!Slots));
    static assert(!isRangeAllocator!HandsOutMemory);
    static assert(!isRangeAllocator!Moves);
    static assert(!isRangeAllocator!NoAlignment);
    static assert(!hasDeallocate!Minimal && !hasOwns!Minimal);
}

@("extent.capabilityTraits.signatureMismatch")
@safe pure nothrow @nogc
unittest
{
    // A member of the right name and the wrong signature is not a capability.
    static struct Wrong
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        void deallocate(Extent!Bytes) {}               // must return bool
        bool owns(Extent!Bytes) => true;                // must return Ternary
        Extent!Slots allocateAll() => Extent!Slots.init; // wrong unit
        bool deallocateAll(int) => true;                // takes nothing
    }

    static assert(isRangeAllocator!Wrong);
    static assert(!hasDeallocate!Wrong);
    static assert(!hasOwns!Wrong);
    static assert(!hasAllocateAll!Wrong);
    static assert(!hasDeallocateAll!Wrong);
}

@("extent.capabilityTraits.exactTypes")
@safe pure nothrow @nogc
unittest
{
    // Close but not exact: each is rejected, by the trait every combinator uses.
    static struct Near
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        bool expand(Extent!Bytes e, ulong delta) => true;   // by value: the caller's extent never grows
        uint goodAllocSize(ulong n) => cast(uint) n;        // a narrower count
        uint available() => 0;                              // a narrower count
        Extent!Bytes alignedAllocate(ulong n, uint a) => Extent!Bytes.init; // the alignment narrowed
        bool deallocate(Extent!Slots e) => true;            // another unit
        int deallocateAll() => 1;                           // not `bool`
        bool empty() => true;                               // not `Ternary`
    }

    static assert(isRangeAllocator!Near);
    static assert(!hasExpand!Near);
    static assert(!hasGoodAllocSize!Near);
    static assert(!hasAvailable!Near);
    static assert(!hasAlignedAllocate!Near);
    static assert(!hasDeallocate!Near);
    static assert(!hasDeallocateAll!Near);
    static assert(!hasEmpty!Near);

    static struct NarrowAlignment // `alignment` must be a `ulong`
    {
        enum uint alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
    }

    static struct NarrowRequest // `allocate` must take a `ulong`
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(uint n) => Extent!Bytes(0, n);
    }

    static assert(!isRangeAllocator!NarrowAlignment);
    static assert(!isRangeAllocator!NarrowRequest);

    // The exact signatures pass.
    static struct Exact
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        bool expand(ref Extent!Bytes e, ulong delta) => false;
        ulong goodAllocSize(ulong n) => n;
        ulong available() => 0;
        Extent!Bytes alignedAllocate(ulong n, ulong a) => Extent!Bytes.init;
        bool deallocate(Extent!Bytes e) => true;
        bool deallocateAll() => true;
        Ternary empty() => Ternary.yes;
    }

    static assert(hasExpand!Exact && hasGoodAllocSize!Exact && hasAvailable!Exact);
    static assert(hasAlignedAllocate!Exact && hasDeallocate!Exact && hasDeallocateAll!Exact);
    static assert(hasEmpty!Exact);
}

@("extent.capabilityTraits.introspected")
@safe pure nothrow @nogc
unittest
{
    // Callable with the protocol's arguments,
    // yet a `double` loses 64-bit requests and a `ref const` extent cannot
    // grow. Introspection rejects all three.
    static struct Bad
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(double n) => Extent!Bytes.init;
        ulong goodAllocSize(double n) => 1;
        bool expand(ref const Extent!Bytes e, double d) => true;
    }

    static assert(!isRangeAllocator!Bad);

    static struct BadMembers // a good `allocate`, the rest near misses
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        ulong goodAllocSize(double n) => 1;
        bool expand(ref const Extent!Bytes e, ulong d) => true;
        bool deallocate(ref Extent!Bytes e) => true;        // by `ref`: not the protocol's
        ref ulong available() return => dummy;              // returned by `ref`
        Ternary owns(out Extent!Bytes e) => Ternary.no;     // `out`
        ulong dummy;
    }

    static assert(isRangeAllocator!BadMembers);
    static assert(!hasGoodAllocSize!BadMembers);
    static assert(!hasExpand!BadMembers);
    static assert(!hasDeallocate!BadMembers);
    static assert(!hasAvailable!BadMembers);
    static assert(!hasOwns!BadMembers);

    // Overloads: one exact overload is the primitive, beside any others.
    static struct Overloaded
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        Extent!Bytes allocate(ulong n, out uint tag) => Extent!Bytes(0, n);
        bool deallocate(Extent!Bytes e) => true;
        bool deallocate(Extent!Bytes e, uint tag) => true;
        ulong goodAllocSize(double n) => 1;
        ulong goodAllocSize(in ulong n) => n;               // `in`/`const` value: exact
    }

    static assert(isRangeAllocator!Overloaded);
    static assert(hasDeallocate!Overloaded && hasGoodAllocSize!Overloaded);

    // Templates never count, forwarding or not: a template's signature is
    // known only per instantiation.
    static struct Exactly
    {
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        ulong goodAllocSize(ulong n) => n;
    }

    static struct Forwards
    {
        Exactly inner;
        enum ulong alignment = 1;
        auto allocate(Args...)(auto ref Args args) => inner.allocate(args);
        auto goodAllocSize(Args...)(auto ref Args args) => inner.goodAllocSize(args);
        bool expand(Args...)(auto ref Args args) => true; // takes an rvalue extent
    }

    static assert(!isRangeAllocator!Forwards);
}

@("extent.capabilityTraits.templatesAndReceivers")
@safe pure nothrow @nogc
unittest
{
    // Fixed wrong parameters behind a template
    // parameter that only defeats introspection. Not forwarding: rejected.
    static struct FixedTemplates
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(T = void)(double n) => Extent!Bytes.init;
        ulong goodAllocSize(T = void)(double n) => 1;
        bool expand(T = void)(ref const Extent!Bytes e, double d) => true;
    }

    static assert(!isRangeAllocator!FixedTemplates);

    static struct GoodAllocateFixedRest
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        ulong goodAllocSize(T = void)(double n) => 1;
        bool expand(T = void)(ref const Extent!Bytes e, double d) => true;
        bool expand2(T = void)(ref Extent!Bytes e, ulong d) => true;
    }

    static assert(isRangeAllocator!GoodAllocateFixedRest);
    static assert(!hasGoodAllocSize!GoodAllocateFixedRest);
    static assert(!hasExpand!GoodAllocateFixedRest);

    // Exact-looking but not callable as the primitive: disabled, on an
    // `immutable` receiver, or variadic.
    static struct Uncallable
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        @disable bool deallocate(Extent!Bytes e);
        bool expand(ref Extent!Bytes e, ulong d) immutable => true;
        ulong goodAllocSize(ulong n, ...) => 1;
        ulong available() shared => 0;
    }

    static assert(isRangeAllocator!Uncallable);
    static assert(!hasDeallocate!Uncallable);
    static assert(!hasExpand!Uncallable);
    static assert(!hasGoodAllocSize!Uncallable);
    static assert(!hasAvailable!Uncallable);

    // Not even a faithful forwarder: a combinator declares exact
    // non-template forwarders instead (`Retiring`).
    import std.functional : forward;

    static struct Target
    {
        ulong goodAllocSize(ulong n) => n;
        bool expand(ref Extent!Bytes e, ulong d) => true;
    }

    static struct Forwarder
    {
        Target t;
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
        auto goodAllocSize(Args...)(auto ref Args args) => t.goodAllocSize(args);
        bool expand(Args...)(auto ref Args args) => t.expand(forward!args);
    }

    static assert(!hasGoodAllocSize!Forwarder && !hasExpand!Forwarder);

    // A `ref ulong` request, a `ref` extent, a
    // variadic tail. None counts; the first is no range allocator, whose
    // `ExtentOf` could not be formed (it passes an rvalue).
    static struct RefRequest
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(T = void)(ref ulong n) => Extent!Bytes.init;
    }

    static struct Bad2
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ulong n) => Extent!Bytes.init;
        bool deallocate(T = void)(ref Extent!Bytes e) => true;
        ulong goodAllocSize(T = void)(ulong n, ...) => 1;
    }

    static assert(!isRangeAllocator!RefRequest);
    static assert(isRangeAllocator!Bad2 && !hasDeallocate!Bad2 && !hasGoodAllocSize!Bad2);

    // Non-template near misses of the same kinds.
    static struct Bad3
    {
        enum ulong alignment = 1;
        Extent!Bytes allocate(ref ulong n) => Extent!Bytes.init;
    }

    static assert(!isRangeAllocator!Bad3);
}

@("extent.checkedArithmetic")
@safe pure nothrow @nogc
unittest
{
    assert(granulesOf(0, 4) == 0);
    assert(granulesOf(1, 4) == 1 && granulesOf(16, 4) == 1 && granulesOf(17, 4) == 2);
    // `(n + 15) >> 4` wraps to 0 here; the checked form does not.
    assert(granulesOf(ulong.max, 4) == 1UL << 60);
    assert(granulesOf(ulong.max, 0) == ulong.max);

    ulong r;
    assert(tryRoundUp(17, 16, r) && r == 32);
    assert(tryRoundUp(ulong.max - 15, 16, r) && r == ulong.max - 15);
    assert(!tryRoundUp(ulong.max - 14, 16, r));
    assert(tryRoundUp(1, 1UL << 63, r) && r == 1UL << 63);
    assert(!tryRoundUp((1UL << 63) + 1, 1UL << 63, r));
}

@("extent.capabilityTraits.privateOverloadsDoNotCount")
@safe pure nothrow @nogc
unittest
{
    // An exact `deallocate` that is private, beside a
    // public template a caller would reach instead. The private one is no
    // capability (the trait sees only public overloads).
    static assert(!hasDeallocate!PrivateExact);
    static assert(isRangeAllocator!PrivateExact);
}

// At module scope: `private` is visibility from other modules' view, which
// the trait takes.
private struct PrivateExact
{
    enum ulong alignment = 1;
    Extent!Bytes allocate(ulong n) => Extent!Bytes(0, n);
    bool deallocate(T = void)(ref Extent!Bytes e) => true;
    private bool deallocate(Extent!Bytes e) => true;
}
