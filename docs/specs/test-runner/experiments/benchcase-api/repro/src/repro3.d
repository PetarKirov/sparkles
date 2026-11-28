module repro3;

import core.memory : GC;
import sparkles.test_runner.attributes : benchmark;
import sparkles.test_runner.bench : benchCase, blackBox;

// The only references to `sentinel` are the case's closures. If the runner hid
// them from the collector, the cells would be freed and reused by `churn`.
private void register(int k)
{
    auto sentinel = new long[](8);
    sentinel[] = 1000 + k;
    benchCase(
        name: "sentinel",
        labels: ["k": k == 0 ? "0" : k == 1 ? "1" : "2"],
        timed: () => blackBox(sentinel[0]),
        after: (ref long v) {
            foreach (s; sentinel)
                if (s != 1000 + k)
                    throw new Exception("sentinel freed and reused");
        });
}

private void churn()
{
    foreach (_; 0 .. 4)
    {
        GC.collect();
        foreach (__; 0 .. 200_000)
        {
            auto g = new long[](8);
            g[] = -1;
        }
    }
}

@("repro3.registersSentinels") @benchmark @system
unittest
{
    foreach (k; 0 .. 3)
        register(k);
}

// Runs after the first test registered: churns the heap in between.
@("repro3.churnsBetween") @benchmark @system
unittest
{
    churn();
    benchCase(name: "noop", timed: () => 0, after: (ref int _) {});
}
