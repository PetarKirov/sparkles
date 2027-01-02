/**
The two marks a range allocator carries for the allocators above it.

$(LREF RetirementMark) counts the retiring allocators that claim an allocator
and the extents they have retired and not yet returned. An allocator with one
refuses its own `deallocateAll` while any is outstanding, and no second
retiring allocator can be built over it (RAL10).

$(LREF BusyMark) says that a call is running over an allocator, so that a hook
that calls back into it is caught (RAL18). Both travel by `ref`: a parent
shared through a pointer has one of each, whoever holds it.
*/
module sparkles.range_alloc.marks;

/**
Who retires into an allocator, and how much. An allocator that may be retired
into while others can reach it defines
---
ref RetirementMark retirementMark() return => mark_;
---
and returns `false` from `deallocateAll`, changing nothing, while
`mark_.refusesReset`. A combinator over one marked parent returns that parent's
mark; a combinator over several returns a mark of its own, joined to theirs
with $(LREF joinMarks).
*/
struct RetirementMark
{
    // `@system`: `below_` is dereferenced by `@trusted` code, and the counts
    // are what the refusals rest on.
    private
    {
        @system void*[2] below_; // the marks this one is joined to, or null
        @system ulong outstanding_;
        @system uint claims_;
        @system bool seen_; // by the walk in progress
        // Where `below_` was set. A mark moved elsewhere holds pointers that
        // may outlive what they point to: they count only where they were set.
        @system const(void)* joinedAt_;
    }

    @disable this(this);

@trusted pure nothrow @nogc:

    /// The retiring allocators with a clock that claim this allocator; of a
    /// joint mark, the most that claim an allocator below.
    uint claims() const
    {
        uint n = claims_;
        if (joined)
            foreach (p; below_)
            {
                const below = (cast(const(RetirementMark)*) p).claims;
                n = below > n ? below : n;
            }
        return n;
    }

    private bool joined() const => joinedAt_ is &this;

    /// The extents retired here, or in an allocator below, and not returned.
    ulong outstanding() const
    {
        if (!joined)
            return outstanding_;
        // A joint mark is stepped with the two below it, so they alone count.
        ulong n;
        foreach (p; below_)
            n += (cast(const(RetirementMark)*) p).outstanding;
        return n;
    }

    /// Whether a bulk reset must be refused.
    bool refusesReset() const => outstanding != 0;

package:
    /// The steps of a walk over the marks below a retiring allocator.
    enum Step
    {
        check,    /// is any claimed? (`true` when one is)
        claim,    /// one claim more
        unclaim,  /// one claim less
        retire,   /// one extent more outstanding
        settle,   /// one extent less outstanding
        forget,   /// ends the walk: every mark may be seen again
    }

    /// Takes `step` here and at every mark below, once in a walk.
    bool take(Step step)
    {
        // A mark is stepped once a walk, by whatever ways it is reached; the
        // `forget` walk, over the same marks, readies them for the next.
        if (seen_ == (step != Step.forget))
            return false;
        seen_ = step != Step.forget;
        bool found;
        final switch (step)
        {
        case Step.check:
            found = claims_ != 0;
            break;
        case Step.claim:
            ++claims_;
            break;
        case Step.unclaim:
            --claims_;
            break;
        case Step.retire:
            ++outstanding_;
            break;
        case Step.settle:
            --outstanding_;
            break;
        case Step.forget:
            break;
        }
        if (joined)
            foreach (p; below_)
                found |= (cast(RetirementMark*) p).take(step);
        return found;
    }
}

/**
Makes `joint` the mark of a combinator over two marked parents: it claims both
of theirs and counts the extents outstanding at each.

`@system`: `joint` points at `a` and `b` until it is joined again. A combinator
joins in its `retirementMark`, each time it is asked, so that the pointers are
right after it has moved; it keeps `joint` in a field of its own.
*/
ref RetirementMark joinMarks(return ref RetirementMark joint, ref RetirementMark a, ref RetirementMark b)
    @system pure nothrow @nogc
{
    joint.below_[0] = cast(void*) &a;
    joint.below_[1] = cast(void*) &b;
    joint.joinedAt_ = &joint;
    return joint;
}

/**
Whether a call is running over an allocator. An allocator that combinators may
share defines
---
ref BusyMark busyMark() return => busy_;
---
Every combinator over it blocks the mark for the whole of each of its own
calls, and opens it only while it calls down itself. The allocator checks it at
the start of every public member: a call that arrives while it is blocked comes
from a hook, and halts before anything changes.
*/
struct BusyMark
{
    package enum uint idle = 0, entering = 0x4000_0000, blocked = 0x8000_0000;

    package uint word_;

@safe pure nothrow @nogc:

    /// Whether a call is running over the allocator.
    bool busy() const => word_ != idle;

    /// Halts, in every build mode, when one is.
    pragma(inline, true)
    void check() const
    {
        if (word_ != idle)
            reentered();
    }
}

/// The halt of a hook that called back into a range allocator (RAL18).
pragma(inline, false)
package noreturn reentered() @safe pure nothrow @nogc
{
    assert(0, "range allocator: called again, by a hook, while a call over it runs (RAL18)");
}

@("marks.joinedMarksCountBoth")
@system pure nothrow @nogc
unittest
{
    RetirementMark a, b, joint;
    alias Step = RetirementMark.Step;
    joinMarks(joint, a, b);
    assert(!joint.take(Step.check));
    joint.take(Step.forget);
    joint.take(Step.claim);
    joint.take(Step.forget);
    assert(a.claims == 1 && b.claims == 1 && joint.claims == 1);
    a.take(Step.retire); // through `a` alone
    a.take(Step.forget);
    assert(joint.refusesReset && a.refusesReset && !b.refusesReset);
    assert(joint.take(Step.check));
    joint.take(Step.forget);
}
