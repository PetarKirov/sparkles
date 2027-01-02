/**
RAL15's placements and RAL16's bounds, judged from what was measured.

One process measures each trace and boils its replays down to a $(LREF Result),
a line of text to the process that started it. Everything but time is judged
in each: a process that breaks a bound fails the run. Time is judged by the
median over the processes: the replays of one share its physical pages, which
move their time by a tenth, and only another process draws others.
*/
module sparkles.range_alloc_bench.verdict;

import std.algorithm : all, map, sort;
import std.array : array, split;
import std.conv : to;
import std.format : format;
import std.math : isFinite;

import sparkles.range_alloc_bench.meter : Reading;

/// The replays a process takes its medians of, and the processes the time's.
enum size_t fullRuns = 7, fullProcesses = 15;
/// The bounds on `TlsfHeap`'s net figures, as a part of the C++ allocator's.
enum double mostInstructions = 0.95, mostTime = 1.0;

/// The middle of `v`, or the mean of the middle two; NaN of none.
double median(in double[] v) @safe pure nothrow
{
    auto s = v.dup;
    s.sort();
    const n = s.length;
    return n == 0 ? double.nan : n % 2 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2;
}

/// A loop's medians, an operation.
struct Figures
{
    double ns, instructions, cycles, l1dMisses, llcMisses; ///

    /// Of `readings`, each of `ops` operations.
    this(in Reading[] readings, size_t ops) @safe
    {
        static foreach (i, name; __traits(allMembers, Figures)[0 .. 5])
            this.tupleof[i] = readings.map!(r => __traits(getMember, r, name) / ops).array.median;
    }
}

/// What one process measured on one trace.
struct Result
{
    string trace;
    size_t runs;  /// replays of each loop
    bool counted; /// whether every replay's instruction counter was read
    Figures d, dLoop, cpp, cppLoop; ///
    ulong dFailures, cppFailures, placementsThatDiffer; ///
    /// The dense heap's books in bytes, the most RAL15 allows them, and a
    /// paged heap's.
    ulong bookkeeping, bookkeepingBound, pagedBookkeeping;

    /// Net of the loop, as a part of the C++ allocator's.
    double instructionRatio() scope const @safe pure nothrow @nogc
        => (d.instructions - dLoop.instructions) / (cpp.instructions - cppLoop.instructions);
    /// ditto
    double timeRatio() scope const @safe pure nothrow @nogc => (d.ns - dLoop.ns) / (cpp.ns - cppLoop.ns);

    /// A line for `parse`.
    string toLine() const @safe
    {
        string s = trace;
        static foreach (i; 1 .. typeof(this).tupleof.length)
            static if (is(typeof(this.tupleof[i]) == const Figures))
                static foreach (k; 0 .. Figures.tupleof.length)
                    s ~= format(" %.17g", this.tupleof[i].tupleof[k]);
            else
                s ~= " " ~ this.tupleof[i].to!string;
        return s;
    }

    /// ditto; throws when `line` is none.
    static Result parse(string line) @safe
    {
        auto fields = line.split;
        string next()
        {
            if (!fields.length)
                throw new Exception("a result cut short");
            const f = fields[0];
            fields = fields[1 .. $];
            return f;
        }

        Result r;
        static foreach (i; 0 .. typeof(this).tupleof.length)
            static if (is(typeof(r.tupleof[i]) == Figures))
                static foreach (k; 0 .. Figures.tupleof.length)
                    r.tupleof[i].tupleof[k] = next().to!double;
            else
                r.tupleof[i] = next().to!(typeof(r.tupleof[i]));
        if (fields.length)
            throw new Exception("a result with more than its fields");
        return r;
    }
}

/// Why one process's result fails whatever the others say, or `null`.
string failure(in Result r) @safe pure nothrow
{
    if (!r.counted)
        return "an instruction counter was not read in every replay";
    // A ratio over a zero, negative or missing baseline means nothing.
    foreach (x; [r.dLoop.instructions, r.cppLoop.instructions, r.d.instructions - r.dLoop.instructions,
        r.cpp.instructions - r.cppLoop.instructions, r.dLoop.ns, r.cppLoop.ns, r.d.ns - r.dLoop.ns,
        r.cpp.ns - r.cppLoop.ns])
        if (!isFinite(x) || x <= 0)
            return "a figure or a net baseline is not positive";
    if (r.placementsThatDiffer)
        return "placements differ from the C++ allocator's";
    if (r.bookkeeping == 0 || r.bookkeeping > r.bookkeepingBound)
        return "the bookkeeping exceeds RAL15's bound";
    if (r.dFailures > r.cppFailures)
        return "more requests fail than in the C++ allocator";
    if (!(r.instructionRatio <= mostInstructions))
        return "too many instructions";
    return null;
}

/// One trace over all processes: why it fails, or `null`.
string failure(in Result[] processes) @safe pure nothrow
{
    foreach (ref r; processes)
        if (const why = failure(r))
            return why;
    return processes.timeMedian <= mostTime ? null : "too slow";
}

/// The time the bound is for: the median over the processes.
double timeMedian(in Result[] processes) @safe pure nothrow
{
    double[] ratios;
    foreach (ref r; processes)
        ratios ~= r.timeRatio;
    return ratios.median;
}

/// How a run ends, and its exit status.
enum Verdict
{
    holds = 0,
    fails = 1,
    /// What was measured passes, but not all four traces were, or not seven
    /// times each, or in fewer than fifteen processes.
    diagnostic = 3,
}

/// The whole run's: `traces` holds the results of each, a process's each, and
/// `wanted` is how many traces there are to measure.
Verdict verdict(in Result[][] traces, size_t wanted) @safe
{
    if (!traces.length)
        return Verdict.fails;
    foreach (t; traces)
        if (failure(t) !is null)
            return Verdict.fails;
    const full = traces.length == wanted
        && traces.all!(t => t.length >= fullProcesses && t.all!(r => r.runs == fullRuns));
    return full ? Verdict.holds : Verdict.diagnostic;
}

version (unittest)
{
    private Figures figures(double ns, double instructions) @safe
    {
        // An outlier is no median.
        auto readings = new Reading[](fullRuns);
        foreach (i, ref r; readings)
            r = Reading(10 * (ns + (i == 0 ? 1000 : 0)), 10 * instructions, 1, 1, 1, true);
        return Figures(readings, 10);
    }

    // 0.95 and 1.0 exactly.
    private Result good() @safe
        => Result("t", fullRuns, true, figures(11, 100), figures(1, 5), figures(11, 105), figures(1, 5),
            9, 9, 0, 64, 64, 32);

    private Result[] processes(Result r, size_t n = fullProcesses) @safe
    {
        auto all = new Result[](n);
        all[] = r;
        return all;
    }
}

@("range_alloc_bench.verdict")
@safe
unittest
{
    assert(median([3, 1, 2]) == 2 && median([4, 1, 2, 3]) == 2.5);
    const t = processes(good);
    assert(failure(t) is null && verdict([t, t], 2) == Verdict.holds);

    // One process that breaks a bound fails the run, whatever the others say.
    void fails(scope void delegate(ref Result) @safe change)
    {
        auto bad = processes(good);
        change(bad[3]);
        assert(failure(bad) !is null);
        assert(verdict([t, bad], 2) == Verdict.fails);
    }

    fails((ref r) { r.d = figures(11, 101); });
    fails((ref r) { r.dFailures = 10; });
    fails((ref r) { r.placementsThatDiffer = 1; });
    fails((ref r) { r.bookkeeping = 65; });
    fails((ref r) { r.counted = false; });
    fails((ref r) { r.cpp = figures(1, 105); });   // no net time
    fails((ref r) { r.cppLoop = figures(1, 0); }); // a loop of no instructions
    fails((ref r) { r.cppLoop = Figures(null, 10); });

    // Time is the median's: seven slow processes of fifteen pass, eight do not.
    auto some = processes(good);
    foreach (ref r; some[0 .. 7])
        r.d = figures(14, 100);
    assert(failure(some) is null);
    some[7].d = figures(14, 100);
    assert(failure(some) == "too slow" && verdict([t, some], 2) == Verdict.fails);

    // Filtered or shortened: a verdict of its own; nothing measured is a failure.
    assert(verdict([t], 2) == Verdict.diagnostic);
    assert(verdict([t, processes(good, 14)], 2) == Verdict.diagnostic);
    auto shorter = processes(good);
    shorter[5].runs = 5;
    assert(verdict([t, shorter], 2) == Verdict.diagnostic);
    assert(verdict([], 2) == Verdict.fails && failure(processes(good, 0)) !is null);
}

@("range_alloc_bench.resultLine")
@safe
unittest
{
    import std.exception : assertThrown;

    const line = good.toLine;
    assert(Result.parse(line) == good);
    assertThrown(Result.parse(line ~ " 1"));
    assertThrown(Result.parse(line[0 .. $ - 3]));
}
