/**
A trace replayed through an allocator, in D and in C++.

The two loops do the same work an operation: the same trace, an indexed store
of the handle, of whether there is one, and of the offset, all unchecked, and a
failure count. Each language's loop over no allocator measures what of a replay
is the loop, and a net figure leaves it out. What stays in it is the handle: a
4-byte token in C++, the 16-byte extent here.
*/
module sparkles.range_alloc_bench.replay;

import std.experimental.allocator.mallocator : Mallocator;

import sparkles.range_alloc;
import sparkles.range_alloc.traces_test : Op, Trace, unfit;
import sparkles.range_alloc_bench.meter;

/// Every allocation's offset, `ulong.max` where it failed; and how many did.
struct Placements
{
    ulong[] offsets;
    ulong failures;
}

/// The heap RAL16 is about, and the others beside it.
alias Dense = TlsfHeap!Bytes;
/// ditto
alias Paged = TlsfHeap!(Bytes, Mallocator, 3, 12);

/// A fresh `A` over `t`'s space.
A over(A)(in Trace t)
{
    static if (is(A == BitmapBlocks!(blockSize, Bytes), ulong blockSize))
        return A(0, t.capacity / blockSize * blockSize);
    else static if (is(A == NoAllocator))
        return A();
    else
        return A(0, t.capacity, t.maxAllocations, t.granule);
}

/// Hands out the request itself: what the loop alone costs.
struct NoAllocator
{
    pragma(inline, true)
    Extent!Bytes allocate(ulong n) @safe pure nothrow @nogc => Extent!Bytes(0, n);
    pragma(inline, true)
    bool deallocate(Extent!Bytes e) @safe pure nothrow @nogc => true;
}

/// The arrays a replay indexes unchecked, for a trace that is fit to.
struct Scratch
{
    private Extent!Bytes[] handles;
    private bool[] ok;
    private ulong[] offsets;

    /// For `t`; throws when its ids would index past them.
    this(in Trace t)
    {
        if (const why = unfit(t))
            throw new Exception(t.name ~ ": " ~ why);
        handles = new Extent!Bytes[t.ids];
        ok = new bool[t.ids];
        offsets = new ulong[t.ids];
        // Zeroed blocks may come from the system untouched: the first loop over
        // them must not pay for their pages.
        handles[] = Extent!Bytes(1, 1);
        offsets[] = ulong.max;
    }
}

/// One replay of `t` through `a`, in `meter`.
Placements replay(A)(ref A a, in Trace t, ref Scratch s, ref Meter meter)
{
    s.ok[] = false;
    auto ops = t.ops.ptr;
    auto handles = s.handles.ptr;
    auto ok = s.ok.ptr;
    auto offsets = s.offsets.ptr;
    size_t allocations;
    ulong failures;
    meter.start();
    foreach (k; 0 .. t.ops.length)
    {
        const op = ops[k];
        const id = op.id;
        if (op.isFree)
        {
            if (ok[id])
                a.deallocate(handles[id]);
        }
        else
        {
            const e = a.allocate(op.size);
            const got = e.length != 0;
            handles[id] = e;
            ok[id] = got;
            offsets[allocations++] = got ? e.offset : ulong.max;
            failures += !got;
        }
    }
    meter.stop();
    return Placements(s.offsets[0 .. allocations], failures);
}

version (RangeAllocBenchCpp)
{
    private extern (C) ulong range_alloc_cpp_replay(const(Op)* ops, ulong count, uint ids, ulong capacity,
        ulong granule, uint maxAllocations, bool empty, ulong* offsets, void function(void*) nothrow @nogc start,
        void function(void*) nothrow @nogc stop, void* context) nothrow @nogc;

    private extern (C) void startMeter(void* m) nothrow @nogc => (cast(Meter*) m).start();
    private extern (C) void stopMeter(void* m) nothrow @nogc => (cast(Meter*) m).stop();

    /// One replay of `t` through the C++ original's `RangeAllocator`, or
    /// through none, in `meter`.
    Placements replayCpp(in Trace t, ulong[] offsets, ref Meter meter, bool empty = false)
    in (offsets.length >= t.ids)
    {
        const failures = range_alloc_cpp_replay(t.ops.ptr, t.ops.length, t.ids, t.capacity, t.granule,
            t.maxAllocations, empty, offsets.ptr, &startMeter, &stopMeter, &meter);
        if (failures == ulong.max)
            throw new Exception(t.name ~ ": the C++ side refuses the trace");
        return Placements(offsets[0 .. t.ids], failures);
    }
}
