module repro2;

import core.memory : GC;
import std.format : format;
import sparkles.test_runner.attributes : benchmark;
import sparkles.test_runner.bench : benchCase, blackBox, Metric, Unit;

// The ui-api-demo-lazy bench's shape, minus its `keepAlive`.
struct Case
{
    size_t delegate() timed;
    size_t delegate() check;
    void delegate() reset;
}

struct Built { size_t count; }

Case makeTimed(int size)
{
    auto data = new size_t[](size);
    size_t root;
    return Case(
        timed: () { foreach (i, ref d; data) d = i; root = data.length; return blackBox(root); },
        check: () => root,
        reset: () { root = 0; });
}

private void register(int size, Built expected)
{
    auto t = makeTimed(size);
    auto after = (ref size_t _) {
        const got = t.check();
        if (got != expected.count)
            throw new Exception(format("mismatch: %s, expected %s", got, expected.count));
        t.reset();
    };
    benchCase(
        name: "case",
        labels: ["size": format("%s", size)],
        timed: t.timed,
        after: after,
        metrics: [Metric(Unit("node"), expected.count, Metric.Mode.rate)],
    );
}

@("repro2.prototypeShape") @benchmark @system
unittest
{
    foreach (n; [10, 1000, 100_000])
        register(n, Built(n));
    // Allocation between registration and measurement, as the bench had.
    foreach (_; 0 .. 4)
    {
        auto g = new ubyte[](64 << 20);
        blackBox(g.ptr);
        GC.collect();
    }
}
