/**
What a retiring allocator reaches, by value and by reference (RAL10, RAL12).

Two retiring allocators with a clock must not share a parent, and a parent is
shared only through a reference. So every range allocator a retiring allocator
reaches by reference must carry a mark both of them can see, or the retiring
allocator does not compile. The search here follows the members of the types;
$(LREF eachRetirementMark) follows the same members of the values, and claims
what it finds.

The search covers everything a retiring allocator holds: its parent, and its
clock and the spaces and factories below it too, for a hook can hold an
allocator as well as a combinator can. A `void*` or an index hides what it
names, and a host allocator is no range allocator.
*/
module sparkles.range_alloc.reach;

import std.meta : AliasSeq;
import std.traits : BaseClassesTuple, Unqual;

import sparkles.range_alloc.extent;

/// What a search looks for, among the allocators reached by reference.
enum Sought
{
    any,      /// every range allocator
    marked,   /// one that defines `retirementMark`
    unmarked, /// one that does not; and in a list's spaces, any
}

/**
The name of the first range allocator of the sought kind that a `T` held by
value reaches through a pointer, a class reference or a slice, or `null`.

Whether a type was seen before decides only whether its members are searched
again. The reference itself is checked each time, so an unmarked allocator
that is also held by value somewhere is found all the same.
*/
enum string reachedByReference(Sought sought, T) = search!(sought, T, false);

private template search(Sought sought, T, bool byRef, Path...)
{
    static if (is(T == U*, U))
    {
        static if (is(U == function) || is(U == void))
            enum string search = null;
        else
            enum string search = .search!(sought, U, true, Path);
    }
    else static if (is(T == U[], U))
        enum string search = .search!(sought, U, true, Path);
    else static if (is(T == U[n], U, size_t n))
        enum string search = .search!(sought, U, byRef, Path);
    else static if (is(T == V[K], V, K))
        enum string search = first(.search!(sought, V, true, Path), .search!(sought, K, true, Path));
    else static if (is(T == class) || is(T == interface))
        enum string search = searchMembers!(sought, Unqual!T, true, Path);
    else static if (is(T == struct) || is(T == union))
        enum string search = searchMembers!(sought, Unqual!T, byRef, Path);
    else
        enum string search = null;
}

private template searchMembers(Sought sought, T, bool byRef, Path...)
{
    private enum bool allocator = isAllocator!T;
    static if (byRef && allocator && (sought == Sought.any || hasRetirementMark!T == (sought == Sought.marked)))
        enum string searchMembers = T.stringof;
    else
    {
        // What an allocator holds by value is its own, however it was
        // reached; what a plain struct holds is as far as the struct.
        private alias Here = Seen!(T, byRef && !allocator);
        static if (contains!(Here, Path))
            enum string searchMembers = null;
        else
            enum string searchMembers = () {
                string found;
                static foreach (F; MemberTypes!T)
                    found = first(found, .search!(sought, F, byRef && !allocator, Path, Here));
                // A space a list makes later was not there to be claimed.
                static if (sought == Sought.unmarked && __traits(hasMember, T, "RangeAllocSpace"))
                    found = first(found, .search!(Sought.any, T.RangeAllocSpace, false));
                return found;
            }();
    }
}

private struct Seen(T, bool byRef)
{
}

private template contains(T, Path...)
{
    static if (Path.length == 0)
        enum contains = false;
    else
        enum contains = is(T == Path[0]) || contains!(T, Path[1 .. $]);
}

private string first(string a, string b) @safe pure nothrow @nogc => a is null ? b : a;

// The types of every field; of a class, its bases' too. None of an opaque type.
private template MemberTypes(T)
{
    static if (!__traits(compiles, T.tupleof))
        alias MemberTypes = AliasSeq!();
    else static if (is(T == class))
    {
        alias MemberTypes = AliasSeq!(typeof(T.tupleof));
        static foreach (B; BaseClassesTuple!T)
            MemberTypes = AliasSeq!(MemberTypes, typeof(B.tupleof));
    }
    else
        alias MemberTypes = typeof(T.tupleof);
}

// Whether a `T` leads to a retirement mark at all, by value or by reference:
// the walk below follows no other pointer.
private template leadsToMark(T, Path...)
{
    static if (is(T == U*, U))
    {
        static if (is(U == function) || is(U == void))
            enum leadsToMark = false;
        else
            enum leadsToMark = .leadsToMark!(U, Path);
    }
    else static if (is(T == U[], U) || is(T == U[n], U, size_t n))
        enum leadsToMark = .leadsToMark!(U, Path);
    else static if (is(T == struct) || is(T == union) || is(T == class) || is(T == interface))
    {
        static if (isAllocator!T && hasRetirementMark!T)
            enum leadsToMark = true;
        else static if (contains!(T, Path))
            enum leadsToMark = false;
        else
            enum leadsToMark = () {
                bool found;
                static foreach (F; MemberTypes!T)
                    found |= .leadsToMark!(F, Path, T);
                return found;
            }();
    }
    else
        enum leadsToMark = false;
}

/**
Calls `f` with the retirement mark of every marked allocator `v` holds or
reaches, possibly more than once (`RetirementMark.take` counts each once).

It passes through every value, one of a type seen before included, so two
members of one type over two parents are two marks. A cycle runs only through
references, and ends where it meets an object the walk is already inside.
*/
void eachRetirementMark(alias f, T)(ref T v)
{
    walk!f(v, null);
}

private struct Inside
{
    const(void)* object;
    string type;
    const(Inside)* outer;
}

private void walk(alias f, T)(ref T v, const(Inside)* outer)
{
    static if (!leadsToMark!T)
    {
    }
    else static if (is(T == U*, U))
    {
        if (v !is null)
            walk!f(*v, outer);
    }
    else static if (is(T == U[], U) || is(T == U[n], U, size_t n))
    {
        foreach (ref u; v)
            walk!f(u, outer);
    }
    else static if (is(T == union))
        static assert(0, "Retiring: cannot tell which member of `" ~ T.stringof ~ "` holds a range allocator");
    else
    {
        static if (is(T == class) || is(T == interface))
        {
            if (v is null)
                return;
            const(void)* at = (() @trusted => cast(const(void)*) v)();
        }
        else
            const(void)* at = (() @trusted => cast(const(void)*) &v)();
        for (const(Inside)* i = outer; i !is null; i = i.outer)
            if (i.object is at && i.type == T.mangleof)
                return;
        const here = Inside(at, T.mangleof, outer);
        // `@trusted`: `here` outlives the calls it is passed to, which keep
        // no copy of its address.
        const(Inside)* inside = (() @trusted => &here)();
        static if (isAllocator!T && hasRetirementMark!T)
            f(v.retirementMark);
        alias Bases = MembersOf!T;
        static foreach (B; Bases)
            static foreach (i; 0 .. B.tupleof.length)
                // A list's spaces come and go: its own mark stands for them.
                static if (leadsToMark!(typeof(B.tupleof[i])) && !(__traits(hasMember, T, "RangeAllocSpace")
                    && __traits(identifier, B.tupleof[i]) == "spaces_"))
                    walk!f(field!(B, i)(v), inside);
    }
}

private template MembersOf(T)
{
    static if (is(T == class))
        alias MembersOf = AliasSeq!(T, BaseClassesTuple!T);
    else static if (__traits(compiles, T.tupleof))
        alias MembersOf = AliasSeq!T;
    else
        alias MembersOf = AliasSeq!();
}

private ref auto field(B, size_t i, T)(return ref T v)
{
    static if (is(B == T))
        return v.tupleof[i];
    else
        return (() @trusted => &(cast(B) v).tupleof[i])().ptrTarget;
}

private ref T ptrTarget(T)(return T* p) => *p;
