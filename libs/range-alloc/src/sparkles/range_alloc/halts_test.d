/**
What must halt, each in a child process of its own: compositions with two
owners for an extent, a second claim on a parent, a second construction, a
constructor whose host allocator refuses its books, a heap past its limit, and
every call a hook makes back into the allocators that called it (RAL4, RAL10,
RAL15, RAL17, RAL18).

A witness prints `ready` when all that must work has worked, makes the call
that must halt, and prints `survived` if it returns, in the hook too. The
child must end unsuccessfully with the first and without the second.
*/
module sparkles.range_alloc.halts_test;

import core.stdc.stdio : fflush, puts, stdout;

import std.algorithm.iteration : filter;
import std.algorithm.searching : canFind;
import std.array : join;
import std.experimental.allocator.mallocator : Mallocator;
import std.file : thisExePath;
import std.meta : AliasSeq;
import std.process : environment, execute;

import sparkles.range_alloc;
import sparkles.range_alloc.ownership_test : Bits, Plain, PlainPair, Slot, Timed;
import sparkles.range_alloc.retiring_model_test : TestClock;

private enum variable = "SPARKLES_RANGE_ALLOC_WITNESS";

private void say(const(char)* line) @trusted nothrow @nogc
{
    puts(line);
    fflush(stdout);
}

private struct Witness
{
    string name;
    string message; // of the halt, where the build keeps messages
    void function() @system run;
}

private immutable witnesses = [
    // Two owners of one extent.
    Witness("segregator.overlap", "overlap", {
        say("ready");
        auto s = Segregator!(1, Bits, Bits)(Bits(0, 8), Bits(7, 8));
    }),
    Witness("segregator.overlapBelowACombinator", "overlap", {
        alias S = StatsCollector!Bits;
        say("ready");
        auto s = Segregator!(1, S, Bits)(S(Bits(4, 1)), Bits(0, 8));
    }),
    Witness("fallback.overlap", "overlap", {
        say("ready");
        auto f = FallbackAllocator!(BumpRange!Slots, BumpRange!Slots)(BumpRange!Slots(0, 8), BumpRange!Slots(0, 8));
    }),
    Witness("fallback.sameParentTwice", "overlap", {
        auto bits = Bits(0, 8);
        say("ready");
        auto f = FallbackAllocator!(Bits*, Bits*)(&bits, &bits);
    }),
    Witness("frameRing.overlap", "overlap", {
        BumpRange!Slots[2] arenas = [BumpRange!Slots(0, 8), BumpRange!Slots(7, 8)];
        say("ready");
        auto r = FrameRing!(BumpRange!Slots, 2, TestClock)(arenas, TestClock());
    }),
    Witness("list.aSpaceThatLies", "stride", {
        // A space that cannot say its size hands out units past its stride.
        static struct Wide
        {
            enum ulong alignment = 1;
            Slot allocate(ulong n) => Slot(0, n + 16);
        }
        static struct Wides
        {
            bool create(uint, ulong, ulong, ref Wide) => true;
        }
        AllocatorList!(Wide, Wides, 2, 16) list;
        say("ready");
        list.allocate(1);
    }),

    // Two queues over one parent.
    Witness("claim.second", "claims", {
        auto bits = Bits(0, 2);
        TestClock clock;
        auto a = Timed!(Bits*)(&bits, &clock);
        say("ready");
        auto b = Timed!(Bits*)(&bits, &clock);
    }),
    Witness("claim.throughMarkedCollectors", "claims", {
        auto bits = Bits(0, 2);
        TestClock clock;
        alias S = StatsCollector!(Bits*);
        auto a = Timed!S(S(&bits), &clock);
        say("ready");
        auto b = Timed!S(S(&bits), &clock);
    }),
    Witness("claim.throughAnUnmarkedCollector", "claims", {
        auto bits = Bits(0, 2);
        TestClock clock;
        alias P = Plain!(Bits*);
        auto a = Timed!P(P(&bits), &clock);
        say("ready");
        auto b = Timed!P(P(&bits), &clock);
    }),
    Witness("claim.firstOfTwoParents", "claims", {
        auto x = Bits(0, 2), y = Bits(2, 2);
        TestClock clock;
        alias F = FallbackAllocator!(Bits*, Bits*);
        auto a = Timed!F(F(&x, &y), &clock);
        say("ready");
        auto b = Timed!(Bits*)(&x, &clock);
    }),
    Witness("claim.secondOfTwoParents", "claims", {
        auto x = Bits(0, 2), y = Bits(2, 2);
        TestClock clock;
        alias F = FallbackAllocator!(Bits*, Bits*);
        auto a = Timed!F(F(&x, &y), &clock);
        say("ready");
        auto b = Timed!(Bits*)(&y, &clock);
    }),
    Witness("claim.secondOfTwoCollectorsByValue", "claims", {
        auto x = Bits(0, 2), y = Bits(2, 2);
        TestClock clock;
        alias P = Plain!(Bits*);
        alias Pair = PlainPair!(P, P);
        auto a = Timed!Pair(Pair(P(&x), P(&y)), &clock);
        say("ready");
        auto b = Timed!(Bits*)(&y, &clock);
    }),
    Witness("claim.throughTheClock", "claims", {
        // An allocator the clock refers to is reached as the parent is.
        static struct Owning
        {
            Bits* bits;
            ulong completed() => 0;
        }
        auto bits = Bits(0, 2), other = Bits(2, 2);
        TestClock clock;
        auto a = Timed!(Bits*)(&bits, &clock);
        say("ready");
        auto b = Retiring!(Bits*, Owning)(&other, Owning(&bits));
    }),

    // Constructed again.
    Witness("constructed.bitmap", "", {
        auto b = Bits(0, 8);
        say("ready");
        b.__ctor(0, 16);
    }),
    Witness("constructed.offsetHeap", "", {
        auto o = OffsetHeap!Slots(0, 8, 4);
        say("ready");
        o.__ctor(0, 16, 4);
    }),
    Witness("constructed.tlsfHeap", "", {
        auto t = TlsfHeap!Slots(0, 8, 4);
        say("ready");
        t.__ctor(0, 16, 4);
    }),
    Witness("constructed.pagedHeap", "", {
        auto t = TlsfHeap!(Slots, Mallocator, 3, 4)(0, 8, 4);
        say("ready");
        t.__ctor(0, 16, 4);
    }),
    Witness("constructed.collector", "constructed again", {
        auto s = StatsCollector!Bits(Bits(0, 8));
        say("ready");
        s.__ctor(Bits(0, 16));
    }),
    Witness("constructed.router", "constructed again", {
        auto f = FallbackAllocator!(Bits, Bits)(Bits(0, 8), Bits(8, 8));
        say("ready");
        f.__ctor(Bits(0, 16), Bits(16, 8));
    }),
    Witness("constructed.queue", "constructed again", {
        auto r = Timed!(Bits, TestClock)(Bits(0, 8), TestClock());
        say("ready");
        r.__ctor(Bits(0, 16), TestClock());
    }),
    Witness("constructed.binding", "constructed again", {
        auto b = Bound!(Bits, Hook!true)(Bits(0, 8), Hook!true());
        say("ready");
        b.__ctor(Bits(0, 16), Hook!true());
    }),
    Witness("constructed.overNull", "null parent", {
        say("ready");
        auto s = StatsCollector!(Bits*)(null);
    }),

    // Hooks that call back, a parent of two slots below.
    Witness("hook.placeAllocatesThenFails", "RAL18", { place(throws: false); }),
    Witness("hook.placeAllocatesThenThrows", "RAL18", { place(throws: true); }),
    Witness("hook.placeQueries", "RAL18", {
        auto bits = Bits(0, 2);
        alias B = Bound!(Bits*, Hook!true);
        auto b = B(&bits, Hook!true());
        B* self = &b;
        b.placer.onPlace = () {
            bits.available;
            say("survived");
            return true;
        };
        say("ready");
        b.allocate(1);
    }),
    Witness("hook.releaseThroughItsOwnBinding", "RAL18", { release!"itself"; }),
    Witness("hook.releaseThroughASibling", "RAL18", { release!"sibling"; }),
    Witness("hook.releaseThroughTheParent", "RAL18", { release!"parent"; }),
    Witness("hook.releaseUnderAQueue", "RAL18", {
        TestClock clock;
        auto bits = Bits(0, 2);
        alias B = Bound!(Bits*, Hook!true);
        auto b = B(&bits, Hook!true());
        auto r = Timed!(B*)(&b, &clock);
        b.placer.onRelease = () nothrow {
            try
                r.pending;
            catch (Exception)
            {
            }
            say("survived");
        };
        auto p = r.allocate(1);
        assert(r.deallocate(p, 1));
        clock.value = 1;
        say("ready");
        r.collect();
    }),
    Witness("hook.abandonUnderAQueue", "RAL18", {
        TestClock clock;
        auto bits = Bits(0, 2);
        alias B = Bound!(Bits*, Hook!true);
        auto r = Timed!B(B(&bits, Hook!true()), &clock);
        r.parent.placer.onAbandon = () nothrow {
            bits.allocate(1);
            say("survived");
        };
        auto p = r.allocate(1);
        assert(r.deallocate(p, 1));
        say("ready");
        r.abandonAll();
    }),
    Witness("hook.clockCallsTheQueue", "RAL18", {
        static struct Calling
        {
            Bits* bits;
            bool armed;
            ulong completed()
            {
                if (armed)
                {
                    bits.allocate(1);
                    say("survived");
                }
                return 0;
            }
        }
        auto bits = Bits(0, 2);
        auto r = Retiring!(Bits*, Calling)(&bits, Calling(&bits));
        auto e = r.allocate(1);
        assert(r.deallocate(e, 1));
        r.clock.armed = true;
        say("ready");
        r.collect();
    }),
    Witness("hook.releaseAsAListsSpaceEmpties", "RAL18", {
        alias List = AllocatorList!(Bits, Spaces, 4, 2);
        alias B = Bound!(List*, Hook!true);
        auto list = List(Spaces());
        auto b = B(&list, Hook!true());
        b.placer.onRelease = () nothrow {
            try
                list.allocate(1);
            catch (Exception)
            {
            }
            say("survived");
        };
        auto p = b.allocate(1);
        say("ready");
        b.deallocate(p);
    }),
    Witness("hook.factoryCallsItsList", "RAL18", {
        alias List = AllocatorList!(Bits, Spaces, 4, 2);
        auto list = List(Spaces());
        list.factory.onDestroy = () {
            list.allocate(1);
            say("survived");
        };
        list.allocate(1);
        say("ready");
        list.deallocateAll();
    }),
    Witness("hook.factoryAsksTheSpaceItDestroys", "RAL18", {
        static struct Asking
        {
            bool create(uint, ulong base, ulong, ref Bits space)
            {
                space = Bits(base, 2);
                return true;
            }
            void destroy(uint, ref Bits space)
            {
                space.empty;
                say("survived");
            }
        }
        alias List = AllocatorList!(Bits, Asking, 4, 2);
        auto list = List(Asking());
        list.allocate(1);
        say("ready");
        list.deallocateAll();
    }),

    // Past the limit on granules and extents, over a host that hands out
    // nothing: no build makes so large a heap.
    Witness("limit.tlsfHeap", "2^31 - 1", {
        say("ready");
        auto t = TlsfHeap!(Slots, Scarce)(Scarce(0), 0, (1UL << 31) - 2, 1);
    }),
] ~ refusals ~ directCalls;

// Every block of books each constructor asks its host for, refused in turn.
private enum Witness[] refusals = () {
    Witness[] all;
    static foreach (A; AliasSeq!(BitmapBlocks!(1, Slots, Scarce), OffsetHeap!(Slots, Scarce),
        TlsfHeap!(Slots, Scarce), TlsfHeap!(Slots, Scarce, 3, 4)))
        static foreach (k; 0 .. books!A)
            all ~= Witness("refused." ~ A.stringof ~ "." ~ cast(char)('0' + k), "out of host memory", &refused!(A, k));
    return all;
}();

// The blocks the constructor below takes: a paged heap's two first leaves too.
private template books(A)
{
    static if (is(A == BitmapBlocks!(1, Slots, Scarce)) || is(A == TlsfHeap!(Slots, Scarce)))
        enum books = 2;
    else
        enum books = 4;
}

// A host allocator that hands out `left` blocks and refuses the next.
private struct Scarce
{
    int left;

    void[] allocate(size_t n) @trusted => left-- > 0 ? Mallocator.instance.allocate(n) : null;
    bool deallocate(void[] b) @system => Mallocator.instance.deallocate(b);
}

private void refused(A, int k)()
{
    void construct(int blocks)
    {
        static if (is(A == BitmapBlocks!(1, Slots, Scarce)))
            auto a = A(Scarce(blocks), 0, 64);
        else
            auto a = A(Scarce(blocks), 0, 64, 4);
        assert(a.allocate(1));
    }

    construct(books!A);
    say("ready");
    construct(k);
}

// Every public call of each marked building block, made directly while its
// mark says that a call over it runs.
private enum Witness[] directCalls = () {
    Witness[] all;
    static foreach (A; AliasSeq!(BumpRange!Slots, Bits, OffsetHeap!Slots, TlsfHeap!Slots))
        static foreach (call; ["alignment", "allocate(1)", "alignedAllocate(1, 2)", "goodAllocSize(1)",
            "deallocate(e)", "deallocateAll", "owns(e)", "expand(e, 1)", "empty", "allocateAll", "available",
            "space", "isLive(e)", "freesInAnyOrder", "blocks", "allocations", "maxAllocations", "largestFree",
            "bookkeepingBytes"])
            static if (!isConstant!(A, call) && __traits(compiles, (ref A a, ref Slot e) { mixin("a." ~ call ~ ";"); }))
                all ~= Witness("direct." ~ A.stringof ~ "." ~ call, "RAL18", &direct!(A, call));
    return all;
}();

// An `enum ulong alignment` is no call.
private enum bool isConstant(A, string call) = call == "alignment" && __traits(compiles, { enum n = A.alignment; });

private void direct(A, string call)()
{
    static if (is(A == BumpRange!Slots) || is(A == Bits))
        auto a = A(0, 8);
    else
        auto a = A(0, 8, 4);
    auto e = a.allocate(1);
    mixin("a." ~ call ~ ";"); // returns while nothing runs
    a.busyMark.word_ = BusyMark.blocked;
    say("ready");
    mixin("a." ~ call ~ ";");
}

// A space whose hooks do what a witness says.
private struct Hook(bool releasing)
{
    bool delegate() onPlace;
    void delegate() nothrow onRelease, onAbandon;

    uint place(Slot e) => onPlace is null || onPlace() ? cast(uint) e.offset + 1 : 0;
    static if (releasing)
        void release(uint h, Slot e) nothrow
        {
            if (onRelease !is null)
                onRelease();
        }
    void abandon(uint h) nothrow
    {
        if (onAbandon !is null)
            onAbandon();
    }
}

private struct Spaces
{
    void delegate() onDestroy;
    bool create(uint index, ulong base, ulong atLeast, ref Bits space)
    {
        space = Bits(base, 2);
        return true;
    }
    void destroy(uint index, ref Bits space)
    {
        if (onDestroy !is null)
            onDestroy();
    }
}

private void place(bool throws)
{
    alias B = Bound!(Bits, Hook!true);
    auto b = B(Bits(0, 2), Hook!true());
    b.placer.onPlace = () {
        b.placer.onPlace = null;
        b.allocate(1);
        say("survived");
        if (throws)
            throw new Exception("no placement");
        return false;
    };
    say("ready");
    b.allocate(1);
}

private void release(string through)()
{
    auto bits = Bits(0, 2);
    alias B = Bound!(Bits*, Hook!true);
    auto b = B(&bits, Hook!true()), sibling = B(&bits, Hook!true());
    auto p = b.allocate(1);
    b.placer.onRelease = () nothrow {
        try
        {
            static if (through == "itself")
                b.allocate(1);
            else static if (through == "sibling")
                sibling.allocate(1);
            else
                bits.allocate(1);
        }
        catch (Exception)
        {
        }
        say("survived");
    };
    say("ready");
    b.deallocate(p);
}

@("halts.childBody")
@system
unittest
{
    const name = environment.get(variable);
    foreach (ref w; witnesses)
        if (w.name == name)
            w.run();
}

@("halts.everyWitness")
@system
unittest
{
    import std.parallelism : parallel;

    string[] failed = new string[](witnesses.length);
    foreach (i, ref w; parallel(witnesses[], 1))
    {
        // `--no-runner`: the child runs its test in its own process, whose
        // end is the observation.
        const child = execute([thisExePath, "--no-runner", "-i", `halts\.childBody`, "-t", "1"],
            [variable: w.name]);
        bool ok = child.status != 0 && child.output.canFind("ready") && !child.output.canFind("survived");
        version (assert)
            ok = ok && child.output.canFind(w.message); // `-release` halts without one
        if (!ok)
            failed[i] = w.name ~ ": status " ~ cast(char)('0' + (child.status & 7)) ~ "\n" ~ child.output;
    }
    const all = failed.filter!(f => f.length).join("\n");
    if (all.length)
        throw new Exception(all);
}

// The same hooks may call an allocator that is no part of the composition.
@("halts.notOnUnrelatedAllocators")
@system
unittest
{
    auto other = Bits(0, 64);
    auto bits = Bits(0, 2);
    alias B = Bound!(Bits*, Hook!true);
    auto b = B(&bits, Hook!true());
    bool fail;
    b.placer.onPlace = () {
        other.allocate(1);
        return !fail;
    };
    b.placer.onRelease = () nothrow { other.allocate(1); };
    auto p = b.allocate(1);
    assert(p && b.deallocate(p) && other.available == 62);
    fail = true;
    assert(!b.allocate(1) && bits.available == 2 && other.available == 61);

    // And an ordinary call to a shared parent, between two others, is no hook.
    fail = false;
    auto sibling = B(&bits, Hook!true());
    auto x = b.allocate(1), y = sibling.allocate(1);
    assert(x && y && bits.empty == Ternary.no && b.deallocate(x) && sibling.deallocate(y));
    assert(!bits.busyMark.busy);
}
