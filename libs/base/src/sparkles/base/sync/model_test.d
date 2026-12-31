/**
Tests of the explorer itself (oracle 1 of
$(LINK2 ../../../../docs/specs/base/sync/testing.md, testing.md)): that its
partial-order reduction under a preemption bound still reaches every outcome
plain enumeration of the schedules within that bound reaches.

The programs are sequentially consistent loads and stores, so every outcome
is a function of the schedule alone, and the reference is a brute-force walk
over every interleaving with at most `bound` preemptions. A preemption is a
switch away from a thread that still has steps, as the explorer counts it.
*/
module sparkles.base.sync.model_test;

// The model platform's fibers do not exist on WebAssembly.
version (WebAssembly) {} else:

import sparkles.base.sync.model;

private alias M = ModelPlatform;

/// One step of a program: a store of `value`, or a load into slot `value`.
private struct Step
{
    bool store;
    ubyte loc;
    ubyte value;
}

/// Locations, threads and steps a program may have.
private enum uint locations = 2, threadLimit = 3, slots = 16;

/**
An outcome: what each load read (by slot) and the final value of each
location, each as `'a' + value`; an unused slot is `'0'`.
*/
private alias Outcome = char[slots + locations];

/// Every outcome of `program` over the schedules with at most `bound` preemptions.
private bool[Outcome] enumerate(const Step[][] program, uint bound) @safe pure
{
    bool[Outcome] outcomes;
    void walk(uint[threadLimit] pc, int last, uint preemptions, Outcome state)
    {
        bool any;
        foreach (t; 0 .. program.length)
        {
            if (pc[t] >= program[t].length)
                continue;
            any = true;
            const lastLive = last >= 0 && last != t && pc[last] < program[last].length;
            if (preemptions + lastLive > bound)
                continue;
            auto next = state;
            const s = program[t][pc[t]];
            if (s.store)
                next[slots + s.loc] = cast(char)('a' + s.value);
            else
                next[s.value] = next[slots + s.loc];
            auto npc = pc;
            ++npc[t];
            walk(npc, cast(int) t, preemptions + lastLive, next);
        }
        if (!any)
            outcomes[state] = true;
    }

    Outcome start = '0';
    start[slots .. $] = 'a';
    uint[threadLimit] pc;
    walk(pc, -1, 0, start);
    return outcomes;
}

/// Every outcome the explorer reaches for `program` at `bound`.
private bool[Outcome] explored(const Step[][] program, uint bound, out ModelReport report) @system
{
    bool[Outcome] outcomes;
    report = explore(ModelOptions(preemptionBound: bound), (ref Scenario s) {
        auto at = new ModelAtomic!uint[locations];
        auto read = new char[](slots);
        read[] = '0';
        s.each(cast(uint) program.length, (uint t) {
            s.thread({
                foreach (step; program[t])
                    if (step.store)
                        M.store(at[step.loc], cast(uint) step.value);
                    else
                        read[step.value] = cast(char)('a' + M.load(at[step.loc]));
            });
        });
        s.finally_({
            Outcome o;
            o[0 .. slots] = read[];
            foreach (l; 0 .. locations)
                o[slots + l] = cast(char)('a' + M.peek(at[l]));
            outcomes[o] = true;
        });
    });
    assert(!report.failed, report.failure);
    assert(report.complete, "the exploration did not finish");
    return outcomes;
}

/// How many outcomes of `program` plain enumeration reaches at `bound` and the explorer misses.
private size_t misses(const Step[][] program, uint bound, out ModelReport report) @system
{
    const reached = explored(program, bound, report);
    size_t n;
    foreach (o; enumerate(program, bound).byKey)
        if (o !in reached)
            ++n;
    const any = enumerate(program, uint.max);
    foreach (o; reached.byKey)
        assert(o in any, "the explorer reached an outcome no schedule has");
    return n;
}

@("sync.model.DPOR.aRaceOverTheBoundBacktracksEarlier")
@system unittest
{
    // T0 stores 1 then 2; T1 loads twice. Reading 0 then 1 needs T1 first,
    // then T0's first store, then T1's second load: two preemptions. The
    // explorer starts with T0, so the order is reachable within the bound
    // only through a backtrack point before T0 starts.
    const Step[][] program = [
        [Step(true, 0, 1), Step(true, 0, 2)],
        [Step(false, 0, 3), Step(false, 0, 4)],
    ];
    ModelReport report;
    assert(misses(program, 2, report) == 0, "the explorer missed an order within the bound");

    // One thread's load between another's two steps: one preemption.
    const Step[][] single = [
        [Step(true, 1, 1)],
        [Step(false, 1, 2), Step(true, 1, 3)],
    ];
    assert(misses(single, 1, report) == 0, "the explorer missed an order within the bound");
}

@("sync.model.DPOR.matchesBoundedEnumeration")
@system unittest
{
    import std.random : Mt19937, uniform;

    // Random programs of three threads with six or seven steps, as the
    // review that found the unsound reduction measured them.
    auto rng = Mt19937(17);
    foreach (_; 0 .. 400)
    {
        Step[][] program = new Step[][threadLimit];
        ubyte value;
        foreach (t; 0 .. threadLimit)
            foreach (k; 0 .. 2 + (t == 0 && uniform(0, 2, rng)))
                program[t] ~= Step(uniform(0, 2, rng) == 0, cast(ubyte) uniform(0, locations, rng), ++value);
        foreach (bound; 0 .. 4)
        {
            ModelReport report;
            assert(misses(program, bound, report) == 0,
                "the explorer missed an outcome plain enumeration reaches within the bound");
        }
    }
}
