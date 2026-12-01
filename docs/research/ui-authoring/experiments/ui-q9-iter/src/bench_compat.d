/**
The prototype's benchmarks against the test harness's case structs (the
harness moved from `benchCase(name:, timed:, after:)` closures to case
structs, which may not hold a delegate): the closures ride in a class, which
the case struct holds.
*/
module bench_compat;

import sparkles.test_runner.bench : benchCase, Metric;

private final class Thunk(R)
{
    R delegate() timed;
    void delegate(ref R) after;
    this(R delegate() t, void delegate(ref R) a) { timed = t; after = a; }
}

private static struct Case(R)
{
    Thunk!R t;
    R timed() => t.timed();
    void after(ref R r)
    {
        if (t.after !is null)
            t.after(r);
    }
}

/// The old call shape: `timed` measured, `after` (or none) after each call.
void benchCaseOld(T, A)(string name, string[string] labels, T timed, A after, Metric[] metrics = null)
{
    import std.functional : toDelegate;
    alias R = typeof(timed());
    void delegate(ref R) a = toDelegate(after);
    benchCase(Case!R(new Thunk!R(toDelegate(timed), a)), name: name, labels: labels, metrics: metrics);
}
