/**
How a combinator calls the allocators under it, its $(I parents).

A combinator calls hooks (a space, a factory, a clock), and a hook that calls
back into the composition finds it half changed (RAL18). So every combinator
blocks itself and everything below it for the whole of each of its public
calls, and opens a parent only while it calls down into it itself:
---
E allocate(ulong n)
{
    enter(this);
    scope (exit)
        leave(this);
    return down!((ref p) => p.allocate(n))(parent_);
}
---
A hook that calls anything of the composition then meets a blocked mark, and
halts. A parent held by reference carries its mark with it
($(REF BusyMark, sparkles,range_alloc,marks)), so a call through another
combinator over the same parent halts too.

A combinator names the fields that hold its parents in `rangeAllocParents`. Of
any other allocator, every field that is an allocator counts as a parent.
*/
module sparkles.range_alloc.parents;

import sparkles.range_alloc.extent;
import sparkles.range_alloc.marks : reentered;
import sparkles.range_alloc.reach : eachRetirementMark;

/// Whether an `A` refers to its allocator: a pointer, or a class reference.
enum bool isReference(A) = is(A == T*, T) || is(A == class) || is(A == interface);

/// The allocator a parent's field holds or refers to.
pragma(inline, true)
ref auto allocatorAt(A)(return ref A parent)
{
    static if (is(A == T*, T))
        return *parent;
    else
        return parent;
}

/// Halts, in every build mode, when a parent held by reference is null.
void requireParent(A)(in A parent)
{
    static if (isReference!A)
        if (parent is null)
            assert(0, "range allocator: built over a null parent");
}

/// The busy mark of a combinator, and the halt of a second construction.
package mixin template Combinator()
{
    private BusyMark busy_;
    private bool built_;

    /// Whether a call runs over this allocator.
    ref BusyMark busyMark() return @safe pure nothrow @nogc => busy_;

    // First in each constructor: one called again (`__ctor`) would drop
    // parents that others claim, or the books of this one.
    private void build() @safe pure nothrow @nogc
    {
        busy_.check();
        if (built_)
            assert(0, "range allocator: constructed again");
        built_ = true;
    }
}

/// Marks `self` and everything below it busy, for a public call; halts,
/// with no mark changed, when a call already runs over any of it.
pragma(inline, true)
void enter(Self)(ref Self self)
{
    if (!shiftSelf(self, BusyMark.idle, BusyMark.entering))
    {
        shiftSelf(self, BusyMark.entering, BusyMark.idle);
        reentered();
    }
    shiftSelf(self, BusyMark.entering, BusyMark.blocked);
}

/// Ends the public call `enter` began.
pragma(inline, true)
void leave(Self)(ref Self self)
{
    shiftSelf(self, BusyMark.blocked, BusyMark.idle);
}

/// `call` on the allocator of `parent`, open to it while it runs.
pragma(inline, true)
auto down(alias call, A)(ref A parent)
{
    shift(parent, BusyMark.blocked, BusyMark.idle);
    scope (exit)
        shift(parent, BusyMark.idle, BusyMark.blocked);
    return call(allocatorAt(parent));
}

/// Blocks a parent made during a call (a list's new space).
package void block(A)(ref A parent)
{
    shift(parent, BusyMark.idle, BusyMark.blocked);
}

/// Whether any allocator below `self` must refuse a bulk reset, because a
/// retiring allocator has extents of it outstanding (RAL10).
bool refusesReset(Self)(ref Self self)
{
    bool refuses;
    eachParent!((ref p) {
        eachRetirementMark!((ref mark) { refuses = refuses || mark.refusesReset; })(p);
    })(self);
    return refuses;
}

// ── the walk ─────────────────────────────────────────────────────────────────

// `self`'s own mark and its parents', from `from` to `to`; `false` when one is
// blocked that should be idle. `Self` may still be under semantic analysis, so
// it is not asked whether it is an allocator.
private bool shiftSelf(Self)(ref Self self, uint from, uint to)
{
    if (!step(self.busyMark, from, to))
        return self.busyMark.word_ != BusyMark.blocked;
    bool ok = true;
    eachParent!((ref p) { ok = shift(p, from, to) && ok; })(self);
    return ok;
}

// `parent`'s, as `shiftSelf`. A mark that is not at `from` ends the walk there:
// it was stepped by another way to it (two combinators over one parent, or a
// cycle of references), or a call runs over it.
private bool shift(A)(ref A parent, uint from, uint to)
{
    static if (isReference!A)
    {
        static assert(hasBusyMark!A, "range allocator: `" ~ AllocatorOf!A.stringof ~ "` is held by reference, "
            ~ "so others may call it: it must define `ref BusyMark busyMark()`");
        if (parent is null)
            return true;
    }
    static if (hasBusyMark!A)
        if (!step(allocatorAt(parent).busyMark, from, to))
            return allocatorAt(parent).busyMark.word_ != BusyMark.blocked;
    bool ok = true;
    eachParent!((ref p) { ok = shift(p, from, to) && ok; })(allocatorAt(parent));
    return ok;
}

pragma(inline, true)
private bool step(ref BusyMark mark, uint from, uint to) @safe pure nothrow @nogc
{
    if (mark.word_ != from)
        return false;
    mark.word_ = to;
    return true;
}

/// Calls `f` with each field of `self` that holds a parent.
package void eachParent(alias f, Self)(ref Self self)
{
    static foreach (i; 0 .. Self.tupleof.length)
        static if (isParentField!(Self, i))
        {
            static if (is(typeof(Self.tupleof[i]) == P[n], P, size_t n))
            {
                foreach (k; 0 .. n)
                {
                    static if (__traits(hasMember, Self, "rangeAllocLive"))
                        if (!self.rangeAllocLive(k))
                            continue;
                    f(self.tupleof[i][k]);
                }
            }
            else
                f(self.tupleof[i]);
        }
}

private template isParentField(Self, size_t i)
{
    static if (__traits(hasMember, Self, "rangeAllocParents"))
        enum isParentField = named(Self.rangeAllocParents, __traits(identifier, Self.tupleof[i]));
    else static if (is(typeof(Self.tupleof[i]) == P[n], P, size_t n))
        enum isParentField = isAllocator!P;
    else
        enum isParentField = isAllocator!(typeof(Self.tupleof[i]));
}

private bool named(in string[] names, string name) @safe pure nothrow @nogc
{
    foreach (n; names)
        if (n == name)
            return true;
    return false;
}
