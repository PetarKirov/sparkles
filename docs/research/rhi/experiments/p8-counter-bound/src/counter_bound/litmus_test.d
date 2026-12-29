/**
The counter bound's litmus test, in the shape of `base.sync`'s (its oracle 9,
`libs/base/src/sparkles/base/sync/litmus_test.d`).

A writer stands for a submit followed by the GPU's signal: it records the
bound, then signals the counter. A reader stands for a confirmation: it reads
the counter, then checks it against the bound. A false loss is a counter
above the bound the reader then loads: a healthy device marked lost.

Each round streams through `instances` independent timelines, one signal
apiece, with the reader running ahead of the writer. The reader polls its
current timeline and checks every read, with no branch between the counter's
read and the bound's load: a branch would hold the bound's load back until
the read resolved, and hide the reordering under test. It moves on once the
signal arrives.

The test runs over five policies (`counter_bound.platform`):

$(TABLE
$(TR $(TH Policy) $(TH Orderings) $(TH Requirement))
$(TR $(TD `NativeFenced`) $(TD RHB18 with RHI-D87's fences) $(TD no false loss, anywhere))
$(TR $(TD `WeakFenced`) $(TD every ordering relaxed, no fence) $(TD a false loss within the budget on arm64, or the test proves nothing; none required on x86-64, the control))
$(TR $(TD `NoReaderFence`) $(TD the writer's fence only) $(TD measured, nothing asserted))
$(TR $(TD `NoWriterFence`) $(TD the reader's fence only) $(TD measured, nothing asserted))
$(TR $(TD `NoFences`) $(TD RHB18 before RHI-D87) $(TD measured, nothing asserted))
)

The requirements hold for the optimized build
(`tools/check-counter-bound.d`, `CounterBoundLitmus`); a plain `-unittest`
build runs a few rounds of each and asserts only the native policy.
*/
module counter_bound.litmus_test;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, MonoTime, seconds;

import counter_bound.bound : Counter, CounterBound;
import counter_bound.platform : NativeFenced, NoFences, NoReaderFence, NoWriterFence, WeakFenced;

private enum size_t instances = 20_000;

/// The budgets. The native policy and the ablations run rounds for a fixed
/// time, so their counts compare as rates; the weakened one runs until its
/// first false loss, within a time budget on arm64 and a round budget on
/// x86-64, where it is the control and is expected to pass.
version (CounterBoundLitmus)
{
    private enum Duration nativeTime = 20.seconds;
    private enum Duration ablationTime = 15.seconds;
    version (AArch64)
    {
        private enum uint weakBudget = uint.max;
        private enum Duration weakTime = 90.seconds;
    }
    else
    {
        private enum uint weakBudget = 1000;
        private enum Duration weakTime = Duration.max;
    }
    private enum uint minRounds = 1;
}
else
{
    private enum Duration nativeTime = Duration.zero;
    private enum Duration ablationTime = Duration.zero;
    private enum uint weakBudget = 10;
    private enum Duration weakTime = Duration.max;
    private enum uint minRounds = 10;
}

/// What a run saw.
private struct Tally
{
    ulong losses, reads;
    uint rounds;

    void opOpAssign(string op : "+")(Tally t)
    {
        losses += t.losses;
        reads += t.reads;
        rounds += t.rounds;
    }
}

/// One round over policy `P`: `instances` timelines, one signal apiece.
private Tally round(P)() @system
{
    auto bounds = new CounterBound!P[instances];
    auto counters = new Counter!P[instances];
    shared bool go;
    Tally t = { rounds: 1 };
    auto reader = new Thread({
        atomicStore(go, true);
        size_t k;
        ulong losses, reads;
        while (k < instances)
        {
            const c = counters[k].read();
            losses += bounds[k].exceeded(c);
            ++reads;
            k += c != 0;
        }
        t.losses = losses;
        t.reads = reads;
    }).start();
    while (!atomicLoad(go)) {}
    foreach (k; 0 .. instances)
    {
        bounds[k].record(1); // the submit hands value 1 to the driver
        counters[k].signal(1); // and the GPU signals it
    }
    reader.join();
    return t;
}

/// Rounds over `P` until `time` has passed and at least `minRounds` ran, or,
/// with `untilLoss`, until the first false loss or the budget.
private Tally run(P)(Duration time, uint budget = uint.max, bool untilLoss = false) @system
{
    Tally total;
    const start = MonoTime.currTime;
    do
        total += round!P();
    while (total.rounds < budget && (total.rounds < minRounds || MonoTime.currTime - start < time)
        && !(untilLoss && total.losses > 0));
    return total;
}

private void report(string variant, Tally t) @system
{
    import std.stdio : stdout, writefln;

    writefln("litmus counter bound, %s: %d false losses in %d reads, %d rounds",
        variant, t.losses, t.reads, t.rounds);
    stdout.flush();
}

@("counterBound.litmus.RHB18.native")
@system unittest
{
    const t = run!NativeFenced(nativeTime);
    report("native (both fences)", t);
    assert(t.losses == 0, "a false loss with both fences: the bound's ordering is wrong (RHB18)");
}

@("counterBound.litmus.RHB18.weakened")
@system unittest
{
    const t = run!WeakFenced(weakTime, weakBudget, untilLoss: true);
    report("weakened (relaxed, no fences)", t);
    version (CounterBoundLitmus) version (AArch64)
        assert(t.losses > 0, "the weakened bound showed no false loss on arm64: "
            ~ "the litmus test proves nothing");
}

@("counterBound.litmus.RHB18.ablations")
@system unittest
{
    report("native, no reader fence", run!NoReaderFence(ablationTime));
    report("native, no writer fence", run!NoWriterFence(ablationTime));
    report("native, no fences", run!NoFences(ablationTime));
}
