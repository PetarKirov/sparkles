/**
Every allocator on every recorded trace, as `@benchCases`: one call is one
whole replay, its construction included, its rate in operations.
*/
module sparkles.range_alloc_bench.matrix;

import sparkles.range_alloc;
import sparkles.range_alloc.traces_test : Digest, Trace, recorded, traceNames;
import sparkles.range_alloc_bench.meter : Meter;
import sparkles.range_alloc_bench.replay;
import sparkles.test_runner.attributes : benchCases;
import sparkles.test_runner.bench : benchCase, Metric, Unit;

private:

/// One replay through a fresh `A`.
struct Replay(A)
{
    Trace trace;
    Scratch* scratch;
    Meter* meter; // never opened: the runner measures

    ulong timed()
    {
        auto a = over!A(trace);
        return replay(a, trace, *scratch, *meter).failures;
    }
}

version (RangeAllocBenchCpp)
    /// ditto, through the C++ allocator.
    struct ReplayCpp
    {
        Trace trace;
        ulong[] offsets;
        Meter* meter;

        ulong timed() => replayCpp(trace, offsets, *meter).failures;
    }

void register(C)(C bench, string allocator, in Trace t)
{
    benchCase(bench, name: t.name ~ "/" ~ allocator, labels: ["trace": t.name, "allocator": allocator],
        metrics: [Metric(Unit("op"), t.ops.length, Metric.Mode.rate)]);
}

@("range_alloc_bench.traces")
@benchCases @system
unittest
{
    static foreach (name; traceNames)
    {{
        const t = recorded(name);
        auto trace = Trace(t.name, t.what, t.capacity, t.granule, t.maxAllocations, t.recordedOps,
            t.recordedPlacements, t.recordedFailures, t.ops.dup, t.ids);
        auto scratch = new Scratch(trace);
        auto meter = new Meter;
        version (RangeAllocBenchCpp)
            register(ReplayCpp(trace, new ulong[](trace.ids), meter), "C++ RangeAllocator", trace);
        register(Replay!Dense(trace, scratch, meter), "TlsfHeap", trace);
        register(Replay!Paged(trace, scratch, meter), "TlsfHeap, paged", trace);
        register(Replay!(OffsetHeap!Bytes)(trace, scratch, meter), "OffsetHeap", trace);
        static foreach (blockSize; [1UL, 16, 256, 64 << 10])
            if (trace.granule == blockSize)
                register(Replay!(BitmapBlocks!blockSize)(trace, scratch, meter), "BitmapBlocks", trace);
        register(Replay!NoAllocator(trace, scratch, meter), "(the loop alone)", trace);
    }}
}

version (RangeAllocBenchCpp)
@("range_alloc_bench.cppPlacementsAreTheRecorded")
@system
unittest
{
    // What the package's own tests hold the heaps to is what the C++ does.
    Meter meter;
    static foreach (name; traceNames)
    {{
        const t = recorded(name);
        const got = replayCpp(t, new ulong[](t.ids), meter);
        assert(Digest.of(got.offsets) == t.recordedPlacements && got.failures == t.recordedFailures, name);
    }}
}
