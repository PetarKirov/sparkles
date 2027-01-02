/**
F1's race, handshake and bound
($(LINK2 ../../../../docs/specs/rhi/testing.md, testing), oracle 23), on
`sparkles.base.sync`'s interleaving model.

The threads run the library's own functions over the model's platform. For the
handshake, all sequentially consistent, the model is exact. For the bound it is
not, since it models no fence: there a run over a logging platform finds which
pairs of operations no fence separates, and the scenario explores those in both
orders.

Each search is exhaustive, at a preemption bound no smaller than the scenario's
steps, and must complete; each mutant must fail at the same bound.
*/
module sparkles.rhi.observation_test;

version (unittest):

import sparkles.base.sync.model : explore, ModelAtomic, ModelOptions, ModelPlatform, ModelReport, Scenario, Strategy;
import sparkles.base.sync.platform : Order;
import sparkles.rhi.fence : WithFence;
import sparkles.rhi.observation;

private:

/// The model has no fence; what one orders is enumerated.
void noFence(Order o)() @safe nothrow @nogc {}

alias M = WithFence!(ModelPlatform, noFence);
alias ModelCounter = CounterT!M;
alias ModelLoss = LossMarkT!M;

/// No scenario here has as many steps that can be preempted: a submission
/// takes at most six, and a query, whose swap may fail once for each other
/// raise, at most seven.
enum uint everyStep = 6 + 2 * 7;

ModelReport search(scope void delegate(ref Scenario) scenario) @system
{
    const options = ModelOptions(preemptionBound: everyStep, maxExecutions: 2_000_000);
    assert(options.strategy == Strategy.exhaustive);
    return explore(options, scenario);
}

void mustHold(string what, scope void delegate(ref Scenario) scenario) @system
{
    const report = search(scenario);
    assert(!report.failed, what ~ ": " ~ report.failure ~ "\n" ~ report.trace);
    assert(report.complete, what ~ ": the search did not finish");
    assert(report.executions > 1, what ~ ": nothing raced");
}

void mustFail(string what, scope void delegate(ref Scenario) scenario) @system
{
    assert(search(scenario).failed, what ~ ": the mutant holds, so the scenario proves nothing");
}

// ---------------------------------------------------------------------------
// The handshake

/// RHQ14's order reversed: compares, then marks.
Outcome comparesFirst(NativeResult result, ulong value, ref ModelCounter counter, ref ModelLoss loss)
{
    const reached = counter.hasReached(value);
    loss.set();
    return reached ? Outcome.accepted : Outcome.uncertain;
}

/// A submission of point 1, whose work runs and whose call fails with
/// `result`, against `queries` queries.
auto race(alias settle_)(NativeResult result, uint queries = 1, bool[bool[2]]* seen = null)
{
    return (ref Scenario s) {
        auto counter = new ModelCounter;
        auto loss = new ModelLoss;
        auto gpu = new ModelAtomic!ulong;
        auto outcome = new Outcome;
        auto reached = new bool[queries];
        s.thread({
            counter.recordHanded(1);
            if (result != NativeResult.notMade)
                M.store!(Order.seqCst)(*gpu, 1UL);
            *outcome = settle_(result, 1, *counter, *loss);
        });
        s.each(queries, (uint i) {
            s.thread({
                const value = M.load!(Order.seqCst)(*gpu);
                reached[i] = counter.judge(value, *loss) == Reading.observed && value >= 1;
            });
        });
        s.finally_({
            import std.algorithm.searching : any;

            if (seen !is null)
                (*seen)[[*outcome == Outcome.accepted, reached.any]] = true;
            // A point once reported is never taken back.
            assert(!reached.any || *outcome == Outcome.accepted, "a reported point has no accepted submission");
            assert(ModelPlatform.peek(loss.word) || result == NativeResult.accepted);
        });
    };
}

/// A query that reports the point and a submission that calls it uncertain
/// never meet, in any order (RHQ14, RHI-D62).
@("rhi.observation.model.handshake")
@system unittest
{
    import std.conv : to;

    static foreach (result; [NativeResult.accepted, NativeResult.lost, NativeResult.notMade])
        mustHold(result.to!string, race!settle(result));
    mustHold("two queries", race!settle(NativeResult.lost, 2));
    mustFail("compares before it marks", race!comparesFirst(NativeResult.lost));
}

/// Each of the three permitted combinations does happen.
@("rhi.observation.model.handshake.outcomes")
@system unittest
{
    bool[bool[2]] seen;
    mustHold("outcomes", race!settle(NativeResult.lost, 1, &seen));
    assert(seen.length == 3 && [true, false] in seen, "the query lost beside an accepted submission");
}

/// A reading above the bound during a submission that fails raises nothing: in
/// no order is the submission accepted (RHI-D85).
@("rhi.observation.model.rejectedReading")
@system unittest
{
    static auto scenario(bool raises, NativeResult result)
    {
        return (ref Scenario s) {
            auto counter = new ModelCounter;
            auto loss = new ModelLoss;
            auto outcome = new Outcome;
            auto reading = new Reading;
            s.thread({
                counter.recordHanded(1);
                *outcome = settle(result, 1, *counter, *loss);
            });
            s.thread({
                if (raises)
                    counter.raise(ulong.max);
                *reading = counter.judge(ulong.max, *loss);
            });
            s.finally_({
                assert(*reading == Reading.lost);
                assert(*outcome == (result == NativeResult.outOfMemory ? Outcome.rejected : Outcome.uncertain),
                    "a value the bound rejects made a submission accepted");
            });
        };
    }

    static foreach (result; [NativeResult.outOfMemory, NativeResult.lost, NativeResult.notMade])
    {
        mustHold("the rule", scenario(false, result));
        mustFail("raises the maximum by a rejected value", scenario(true, result));
    }
}

// ---------------------------------------------------------------------------
// The bound

/// What a function did, in order, on `LogPlatform`.
enum Did : ubyte
{
    load,
    store,
    acquireFence,
    fullFence,
    driver, /// The native call, which contains no barrier.
}

Did[] did;

void logFence(Order o)() @safe nothrow
{
    did ~= o == Order.seqCst ? Did.fullFence : Did.acquireFence;
}

/// A platform that runs on one thread and writes down what it is asked.
struct LogPlatform
{
    static struct Atomic(T) { T value; }

static:
    auto load(Order o, A)(ref A a)
    {
        did ~= Did.load;
        return a.value;
    }

    void store(Order o, A, V)(ref A a, V v)
    {
        did ~= Did.store;
        a.value = v;
    }

    bool cas(Order s, Order f, A, T)(ref A a, ref T, T desired)
    {
        did ~= Did.load;
        did ~= Did.store;
        a.value = desired;
        return true;
    }
}

/// Whether the writer's fence separates the bound's store from the native call
/// that follows it, over a fence of `fence`.
bool writerSeparated(alias fence)()
{
    alias P = WithFence!(LogPlatform, fence);
    CounterT!P counter;
    did = null;
    counter.recordHanded(1);
    did ~= Did.driver;
    import std.algorithm.searching : countUntil;

    const stored = did.countUntil(Did.store), fenced = did.countUntil(Did.fullFence);
    assert(stored >= 0 && did[$ - 1] == Did.driver);
    return fenced > stored;
}

/// Whether the reader's fence separates the counter's read from the bound's load.
bool readerSeparated(alias fence)()
{
    alias P = WithFence!(LogPlatform, fence);
    CounterT!P counter;
    LossMarkT!P loss;
    did = [Did.driver];
    counter.judge(0, loss);
    import std.algorithm.searching : countUntil;

    const loaded = did.countUntil(Did.load);
    const fenced = did.countUntil!(d => d == Did.acquireFence || d == Did.fullFence);
    return fenced >= 0 && fenced < loaded;
}

template logFenceExcept(Order dropped)
{
    void logFenceExcept(Order o)() @safe nothrow
    {
        static if (o != dropped)
            logFence!o();
    }
}

/// A healthy device: a submission's record and call against a query's read and
/// load, each pair in the order given. The driver's own accesses are relaxed.
void healthy(ref Scenario s, bool callFirst, bool boundFirst)
{
    auto counter = new ModelCounter;
    auto loss = new ModelLoss;
    auto gpu = new ModelAtomic!ulong;
    s.thread({
        foreach (ulong value; 1 .. 3)
        {
            if (!callFirst)
                counter.recordHanded(value);
            M.store!(Order.relaxed)(*gpu, value);
            if (callFirst)
                counter.recordHanded(value);
        }
    });
    s.thread({
        if (boundFirst)
        {
            // `judge`, with its first load moved before the driver's read.
            const bound = counter.greatestHanded;
            if (M.load!(Order.relaxed)(*gpu) > bound)
                loss.set();
        }
        else
            cast(void) counter.judge(M.load!(Order.relaxed)(*gpu), *loss);
    });
    s.finally_({ assert(!ModelPlatform.peek(loss.word), "a healthy device was marked lost"); });
}

/// With both fences no order marks a healthy device lost. Without either one,
/// or with the bound loaded first, some order does (RHB18, RHI-D85, RHI-D87).
@("rhi.observation.model.bound")
@system unittest
{
    void each(bool writer, bool reader, scope void delegate(bool callFirst, bool boundFirst) act)
    {
        foreach (callFirst; 0 .. writer ? 1 : 2)
            foreach (boundFirst; 0 .. reader ? 1 : 2)
                act(callFirst != 0, boundFirst != 0);
    }

    // The library's functions, with its fences.
    assert(writerSeparated!logFence && readerSeparated!logFence);
    each(writerSeparated!logFence, readerSeparated!logFence, (callFirst, boundFirst) {
        mustHold("both fences", (ref Scenario s) => healthy(s, callFirst, boundFirst));
    });

    alias noReader = logFenceExcept!(Order.acquire);
    alias noWriter = logFenceExcept!(Order.seqCst);
    assert(!readerSeparated!noReader && writerSeparated!noReader);
    assert(readerSeparated!noWriter && !writerSeparated!noWriter);
    uint refused(bool writer, bool reader)
    {
        uint failures;
        each(writer, reader, (callFirst, boundFirst) {
            failures += search((ref Scenario s) => healthy(s, callFirst, boundFirst)).failed;
        });
        return failures;
    }

    assert(refused(true, readerSeparated!noReader) != 0, "no reader's fence, and no order failed");
    assert(refused(writerSeparated!noWriter, true) != 0, "no writer's fence, and no order failed");
    mustFail("loads the bound first", (ref Scenario s) => healthy(s, false, true));
}
