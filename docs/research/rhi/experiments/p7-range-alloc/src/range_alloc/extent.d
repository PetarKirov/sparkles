/**
The currency and the protocol of range allocators.

A range allocator subdivides a space it can never touch: a GPU heap, a
texture heap, a descriptor heap. It hands out $(LREF Extent)s — an offset and
a length in an abstract space, in a $(I unit) the type names (bytes, slots) —
instead of `void[]`. An `Extent` holds no pointer, so nothing that receives
one can dereference the managed space: the property the guideline's GPU
showcase can only ask for ("only metadata-level primitives are usable on a
foreign address space") is here a property of the types.

The protocol is `std.experimental.allocator`'s untyped protocol with the
currency changed, and its rules kept: capability by presence, and never a
primitive that always fails.

$(TABLE
$(TR $(TH Primitive) $(TH Required) $(TH Semantics))
$(TR $(TD `alignment`) $(TD yes) $(TD Every extent's offset is a multiple of it (`ulong`, may be an `enum`).))
$(TR $(TD `Extent!U allocate(ulong n)`) $(TD yes) $(TD `n` units, or the empty extent. `allocate(0)` is empty.))
$(TR $(TD `alignedAllocate(n, a)`) $(TD no) $(TD Like `allocate`, the offset a multiple of `a` (a power of two).))
$(TR $(TD `goodAllocSize(n)`) $(TD no) $(TD The units a request for `n` occupies (`>= n`).))
$(TR $(TD `deallocate(e)`) $(TD no) $(TD Returns `e`'s units. The empty extent: `true`, nothing happens.))
$(TR $(TD `deallocateAll()`) $(TD no) $(TD Every extent is returned; `empty` is `yes` after.))
$(TR $(TD `owns(e)`) $(TD no) $(TD `Ternary`: whether `e` lies in the space this allocator hands out (the routing question, as in Phobos's regions), not whether it is live.))
$(TR $(TD `expand(e, delta)`) $(TD no) $(TD Grows `e` in place by `delta` units; `delta == 0` succeeds.))
$(TR $(TD `empty()`) $(TD no) $(TD `Ternary`: `yes` iff nothing is allocated.))
$(TR $(TD `allocateAll()`) $(TD no) $(TD All of the space, if nothing is allocated; else empty.))
$(TR $(TD `available()`) $(TD no) $(TD New: free units. Not "the largest request that succeeds".))
)

There is no `reallocate`: moving an extent's contents is a GPU copy, which is
the caller's. $(LREF isRangeAllocator) rejects a type that defines one.
*/
module range_alloc.extent;

import std.meta : AliasSeq, anySatisfy;
import std.traits : FunctionAttribute, ParameterStorageClass, ParameterStorageClassTuple, Parameters, ReturnType,
    Unqual, Variadic, functionAttributes, hasMember, variadicFunctionStyle;

public import std.typecons : Ternary;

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
        => inner.offset >= offset && inner.end <= end;

    /// Whether the two share a unit.
    bool overlaps(in Extent other) const @safe pure nothrow @nogc
        => length && other.length && offset < other.end && other.offset < end;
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

// ── exact signatures, by introspection ──────────────────────────────────────────
//
// A primitive counts when `A` has a member function of its name with a
// non-template overload whose signature is exactly the protocol's: the
// parameter types (value parameters may be `const`/`in`; none `ref`, `out`
// or `lazy`), `expand`'s extent by mutable `ref`, and the result type, not
// returned by `ref`; not `@disable`d, not variadic, and callable on a mutable
// receiver (not an `immutable` or `shared` method), which an actual call with
// the protocol's argument types confirms. A `double` request, a `uint` count,
// a `ref const` extent or a `bool` `owns` is not the primitive.
//
// Templates never count: their signature exists only once instantiated, and
// no probe of the calls one accepts pins it down (`ref ulong`, a variadic
// tail, a fixed wrong type behind a defaulted parameter all slip past). The
// combinators that forward (`Retiring`) declare exact non-template
// forwarders instead.

// Stands for "any `Extent`" as the expected result of `allocate`.
private struct AnyExtent
{
}

private template isExactFunction(alias f, R, bool firstByRef, Params...)
{
    static if (__traits(isTemplate, f) || !is(typeof(f) == function))
        enum isExactFunction = false;
    else static if (__traits(getVisibility, f) != "public" && __traits(getVisibility, f) != "export")
        enum isExactFunction = false; // a private overload is no capability callers can use
    else static if (__traits(isDisabled, f) || variadicFunctionStyle!f != Variadic.no
        || (functionAttributes!f & (FunctionAttribute.immutable_ | FunctionAttribute.shared_)))
        enum isExactFunction = false;
    else static if (Parameters!f.length != Params.length)
        enum isExactFunction = false;
    else
    {
        static if (is(R == AnyExtent))
            enum bool resultOk = isExtent!(ReturnType!f);
        else
            enum bool resultOk = is(ReturnType!f == R);
        enum isExactFunction = resultOk && !(functionAttributes!f & FunctionAttribute.ref_)
            && parametersExact!(f, firstByRef, Params);
    }
}

private bool parametersExact(alias f, bool firstByRef, Params...)()
{
    alias P = Parameters!f;
    enum stc = ParameterStorageClassTuple!f;
    static foreach (i; 0 .. Params.length)
    {{
        enum bool byRef = (stc[i] & ParameterStorageClass.ref_) != 0;
        enum bool outOrLazy = (stc[i] & (ParameterStorageClass.out_ | ParameterStorageClass.lazy_)) != 0;
        static if (i == 0 && firstByRef)
            enum bool ok = byRef && !outOrLazy && is(P[i] == Params[i]);
        else
            enum bool ok = !byRef && !outOrLazy && is(Unqual!(P[i]) == Params[i]);
        static if (!ok)
            return false;
    }}
    return true;
}

// Whether `A.name` has an overload of exactly `R name(Params)` (above).
private template hasExactOverload(A, string name, R, bool firstByRef, Params...)
{
    private enum bool exact(alias f) = isExactFunction!(f, R, firstByRef, Params);
    static if (__traits(hasMember, A, name))
        enum hasExactOverload = anySatisfy!(exact, __traits(getOverloads, A, name));
    else
        enum hasExactOverload = false;
}

/**
The concept. `A` is a range allocator when it has an `alignment` of type
`ulong`, and `Extent!U allocate(ulong)` exactly (a non-template overload,
above) — and no `reallocate`, which would need to copy what it cannot touch.
Every type it accepts has a usable `ExtentOf` (tested).
*/
enum bool isRangeAllocator(A) = __traits(compiles, (ref A a, ulong n) {
    auto al = a.alignment;
    static assert(is(typeof(al) == ulong));
    auto e = a.allocate(n);
    static assert(isExtent!(typeof(e)));
}) && hasExactOverload!(A, "allocate", AnyExtent, false, ulong) && !hasMember!(A, "reallocate");

/// The extent type of a range allocator (what its `allocate` returns).
template ExtentOf(A)
if (isRangeAllocator!A)
{
    alias ExtentOf = typeof((*cast(A*) null).allocate(ulong(1)));
}

/// The currency of any allocator: what it hands out and takes back. For a
/// range allocator it is `ExtentOf!A`; an allocator that names it (`Bound`:
/// a `Placed`) defines `alias Currency`.
template CurrencyOf(A)
{
    static if (__traits(hasMember, A, "Currency"))
        alias CurrencyOf = A.Currency;
    else
        alias CurrencyOf = typeof((*cast(A*) null).allocate(ulong(1)));
}

// ── capability traits: the exact signature each combinator calls ──────────────
//
// Each trait asks for the exact overload (above), and for the call with the
// protocol's types held in variables (a constant `ulong(1)` would narrow to
// `uint` by value-range propagation) to compile to exactly the protocol's
// result on a mutable receiver.

// The trait for `name`: an exact overload, or a template the call check takes.
private template primitive(A, string name, R, bool firstByRef, Params...)
{
    static if (!isRangeAllocator!A)
        enum primitive = false;
    else
        enum primitive = primitiveIn!(ExtentOf!A, A, name, R, firstByRef, Params);
}

// The same check with `ExtentMarker` standing for the currency `C`.
private template primitiveIn(C, A, string name, R, bool firstByRef, Params...)
{
    static if (is(R == ExtentMarker))
        alias Result = C;
    else
        alias Result = R;
    alias P = ResolveParams!(C, Params);
    enum primitiveIn = callOk!(A, name, Result, P) && hasExactOverload!(A, name, Result, firstByRef, P);
}

// Stands for `ExtentOf!A` in a signature.
private struct ExtentMarker
{
}

private template ResolveParams(C, Params...)
{
    import std.meta : staticMap;

    private template one(T)
    {
        static if (is(T == ExtentMarker))
            alias one = C;
        else
            alias one = T;
    }
    alias ResolveParams = staticMap!(one, Params);
}

// The call on a mutable receiver, with lvalues of the protocol's types,
// compiles to exactly `R`.
private enum bool callOk(A, string name, R, Params...) = __traits(compiles, (ref A a, ref Params args) {
    static assert(is(typeof(__traits(getMember, a, name)(args)) == R));
});

/// `ExtentOf!A alignedAllocate(ulong n, ulong a)`.
enum bool hasAlignedAllocate(A) = primitive!(A, "alignedAllocate", ExtentMarker, false, ulong, ulong);

/// `ulong goodAllocSize(ulong n)`.
enum bool hasGoodAllocSize(A) = primitive!(A, "goodAllocSize", ulong, false, ulong);

/// `bool deallocate(ExtentOf!A e)`.
enum bool hasDeallocate(A) = primitive!(A, "deallocate", bool, false, ExtentMarker);

/// `bool deallocateAll()`.
enum bool hasDeallocateAll(A) = primitive!(A, "deallocateAll", bool, false);

/// `Ternary owns(ExtentOf!A e)`.
enum bool hasOwns(A) = primitive!(A, "owns", Ternary, false, ExtentMarker);

/// `bool expand(ref ExtentOf!A e, ulong delta)`: the extent by mutable
/// `ref`, so that the caller's extent grows.
enum bool hasExpand(A) = primitive!(A, "expand", bool, true, ExtentMarker, ulong);

/// `Ternary empty()`.
enum bool hasEmpty(A) = primitive!(A, "empty", Ternary, false);

/// `ExtentOf!A allocateAll()`.
enum bool hasAllocateAll(A) = primitive!(A, "allocateAll", ExtentMarker, false);

/// `ulong available()`.
enum bool hasAvailable(A) = primitive!(A, "available", ulong, false);

/**
The traits in an allocator's own currency, `CurrencyOf!A`: for a range
allocator they are the traits above; for an allocator whose currency is not
an extent (`Bound`'s `Placed`), the same exact-signature check with that
currency for the extent. A combinator generic over its parent's currency
(`Retiring`) detects the parent's primitives with these, never by
callability or by a member's name.
*/
template hasPrimitiveIn(A, string name)
{
    static if (!__traits(compiles, CurrencyOf!A))
        enum hasPrimitiveIn = false;
    else
    {
        alias C = CurrencyOf!A;
        static if (name == "allocate")
            enum hasPrimitiveIn = primitiveIn!(C, A, "allocate", ExtentMarker, false, ulong);
        else static if (name == "alignedAllocate")
            enum hasPrimitiveIn = primitiveIn!(C, A, name, ExtentMarker, false, ulong, ulong);
        else static if (name == "deallocate")
            enum hasPrimitiveIn = primitiveIn!(C, A, name, bool, false, ExtentMarker);
        else static if (name == "owns")
            enum hasPrimitiveIn = primitiveIn!(C, A, name, Ternary, false, ExtentMarker);
        else static if (name == "deallocateAll")
            enum hasPrimitiveIn = primitiveIn!(C, A, name, bool, false);
        else static if (name == "empty")
            enum hasPrimitiveIn = primitiveIn!(C, A, name, Ternary, false);
        else static if (name == "available")
            enum hasPrimitiveIn = primitiveIn!(C, A, name, ulong, false);
        else
            static assert(0, "hasPrimitiveIn: `" ~ name ~ "` is not forwarded in a currency");
    }
}

/**
The tagged currency, an optional pair outside the matrix: `allocate(n, tag)`
hands out a small opaque `tag` with the extent, and `deallocate(e, tag)`
takes it back, for an allocator whose free would otherwise have to look the
extent up. No combinator forwards it: a client that keeps tags talks to the
block itself.
*/
enum bool hasTaggedDeallocate(A) = __traits(compiles, (ref A a) {
    uint tag;
    ExtentOf!A e = a.allocate(ulong(1), tag);
    bool ok = a.deallocate(e, tag);
});

/// The optional primitives, by name, for the capability matrix.
static immutable string[] optionalPrimitives = [
    "alignedAllocate", "goodAllocSize", "deallocate", "deallocateAll", "owns",
    "expand", "empty", "allocateAll", "available",
];

/// Whether `A` has the optional primitive `name`, by the trait of that name.
template hasPrimitive(A, string name)
{
    static if (name == "alignedAllocate")
        enum hasPrimitive = hasAlignedAllocate!A;
    else static if (name == "goodAllocSize")
        enum hasPrimitive = hasGoodAllocSize!A;
    else static if (name == "deallocate")
        enum hasPrimitive = hasDeallocate!A;
    else static if (name == "deallocateAll")
        enum hasPrimitive = hasDeallocateAll!A;
    else static if (name == "owns")
        enum hasPrimitive = hasOwns!A;
    else static if (name == "expand")
        enum hasPrimitive = hasExpand!A;
    else static if (name == "empty")
        enum hasPrimitive = hasEmpty!A;
    else static if (name == "allocateAll")
        enum hasPrimitive = hasAllocateAll!A;
    else static if (name == "available")
        enum hasPrimitive = hasAvailable!A;
    else
        static assert(0, "no optional primitive `" ~ name ~ "`");
}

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
    // The review's counterexample: callable with the protocol's arguments,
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
    // The review's templates: fixed wrong parameters behind a template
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

    // Round 4's templates: a `ref ulong` request, a `ref` extent, a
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
    // Gemini's sequence: an exact `deallocate` that is private, beside a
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
