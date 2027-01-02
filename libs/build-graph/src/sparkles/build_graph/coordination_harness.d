/**
The interleaving harness for the build graph's coordination core
(`sparkles.build_graph.coordination`): the run's `materialize` and
`runStoreOp`, the code the run uses, driven by event-horizon's
deterministic `TestSched` with a seeded chooser at every point a run's
fibers can interleave, over a scripted world of producers and consumers.
Each case explores many schedules and checks BGS5's and ST36's invariants
after each.

Choice points: every pick of the next ready task. A task offers one at
each store job (queued to the executor task, which runs one job at a time,
and the caller parked until it ends), before and after `make`, inside
`publish` between moving the outputs to staging and linking them, and at
every wait.

Not modelled: the real executor thread, real processes, real file
systems and the ring; the store's own windows stay with the store's fault
tests.
*/
module sparkles.build_graph.coordination_harness;

version (unittest):

// All of it private: a `version (unittest)` block may not change what a
// dependent sees (BGV4).
private:

import std.algorithm.searching : canFind;
import std.conv : text;
import std.random : Xorshift;

import sparkles.build_graph.coordination : KeyState, keyState, Making, materialize, runStoreOp;
import sparkles.event_horizon.capability : SpawnOptions;
import sparkles.event_horizon.cause : FiberContext;
import sparkles.event_horizon.testing : TestSched;
import sparkles.test_runner.attributes : serial;

private __gshared TestSched* sched;

// Lets every other ready task run first if the chooser picks one.
private void point() @trusted
{
    sched.wake(sched.currentContext());
    sched.park();
}

/// A one-shot event on the harness's scheduler (BGS5's `Making.done`).
struct TestEvent
{
    bool isSet;
    FiberContext*[] waiters;

    void wait() @trusted
    {
        while (!isSet)
        {
            waiters ~= sched.currentContext();
            sched.park();
        }
    }

    void set() @trusted
    {
        isSet = true;
        auto w = waiters;
        waiters = null;
        foreach (f; w)
            sched.wake(f);
    }
}

/// What a case scripts.
struct Script
{
    string[][string] producers;   /// task → the producers it reads
    string[] consumers;           /// the tasks that run, each on its own fiber
    bool[string] nondeterministic; /// producers whose bytes differ each time they run
    bool[string] throws;          /// producers whose making throws
    string[string] winner;        /// producer → the digest another process installs first
    bool[string] hits;            /// consumers whose lookup finds a result under their key
    bool[string] mustHit;         /// consumers whose hit must serve in every schedule
}

/// The world a schedule acts on, and what it saw.
struct World
{
    enum State { recorded, made, staging, published }

    Script script;
    State[string] state;
    string[string] digest;          // the run's map: what it says each producer links to (BGK1)
    string[string] held;            // the truth: what the run holds for each producer it made
    string[string] served;          // the digest each producer's record held at the start
    string[string][string] keyedOn; // producer → its record's key inputs: producer → digest
    bool[string] recorded;
    Making!TestEvent[string] making;
    string[] violations;
    size_t made;

    void violation(string what)
    {
        violations ~= what;
    }

    // The digest of the bytes the run holds for `p`: made or published,
    // else as recorded. Kept by the world, never by the code under test.
    string truth(string p) => held.get(p, served[p]);

    // Every producer reachable from `task`.
    void closure(string task, ref bool[string] into)
    {
        foreach (p; script.producers.get(task, null))
            if (p !in into)
            {
                into[p] = true;
                closure(p, into);
            }
    }
}

/// BGS5's I/O over the world.
struct Hooks
{
    alias Recorded = string;
    World* w;

    string[] producersOf(string task) => w.script.producers.get(task, null);

    bool takeRecorded(string producer, out Recorded rec)
    {
        if (!w.recorded.get(producer, false))
            return false;
        w.recorded.remove(producer);
        rec = producer;
        return true;
    }

    bool planned(string producer) => true;

    string make(string producer, const ref Recorded rec, out string digest, out bool cancelled)
    {
        point();
        if (w.script.throws.get(producer, false))
            throw new Exception("making " ~ producer ~ " threw");
        ++w.made;
        digest = w.script.nondeterministic.get(producer, false) ? text("fresh-", producer, "-", w.made)
            : w.served[producer];
        own[producer] = digest;
        w.held[producer] = digest; // its bytes in the run
        w.state[producer] = World.State.made;
        point();
        return null;
    }

    string digestOf(string producer, string fallback) => w.digest.get(producer, fallback);

    void setDigest(string producer, string d)
    {
        w.digest[producer] = d;
    }

    string publish(string producer, const ref Recorded rec, out string linked)
    {
        // BGS5: a publication names its record's key, which must still name
        // the bytes its inputs hold (codex review 23, blocker 1).
        // Against the world's truth, not the run's map (agy review 26).
        foreach (p, d; w.keyedOn.get(producer, null))
            if (w.truth(p) != d)
                w.violation(text("stale key: ", producer, " published though ", p, " is now ", w.truth(p)));
        w.state[producer] = World.State.staging; // its outputs moved out of the run
        point();
        // What the run links to once installed or adopted: another process's
        // generation, or its own. The world's truth only: the run's map is
        // the code under test's to set (agy review 25).
        if (auto win = producer in w.script.winner)
            w.held[producer] = *win;
        else
            w.held[producer] = own[producer];
        linked = w.held[producer];
        point();
        w.state[producer] = World.State.published;
        return null;
    }

    void notice(string message)
    {
    }

    void beforeMaterializing(string task)
    {
        point();
    }

    string[string] own; // each producer's own bytes' digest, from its making
}

// ST36's gate over a fake store whose results are per thread: here, per
// task that runs a job (the executor task), as a real store keeps them.
struct FakeResults
{
    string note;
}

struct Gate
{
    alias Slot = FakeResults;
    Executor* e;

    Slot* slotOf() @trusted
    {
        const key = cast(size_t) sched.currentContext();
        if (auto p = key in e.slots)
            return *p;
        return e.slots[key] = new Slot;
    }

    void install(ref Slot slot) @trusted
    {
        e.perThread[cast(size_t) sched.currentContext()] = slot;
    }

    void uninstall(ref Slot slot) @trusted
    {
        const here = cast(size_t) sched.currentContext();
        slot = e.perThread[here];
        e.perThread[here] = FakeResults.init;
    }

    bool mustSubmit() => true;

    void submitWhole(void delegate() job) @trusted
    {
        auto me = sched.currentContext();
        bool done;
        e.queue ~= Executor.Job(job, me, &done);
        if (e.idle !is null)
        {
            auto worker = e.idle;
            e.idle = null;
            sched.wake(worker);
        }
        while (!done)
            sched.park();
    }

    void assertIdle()
    {
    }
}

// The run's serial executor: one task running one job at a time.
struct Executor
{
    static struct Job
    {
        void delegate() run;
        FiberContext* caller;
        bool* done;
    }

    Job[] queue;
    FiberContext* idle;
    bool stopping;
    FakeResults*[size_t] slots;
    FakeResults[size_t] perThread;
    int inside;
    string[] violations;

    void loop() @trusted
    {
        while (true)
        {
            if (queue.length == 0)
            {
                if (stopping)
                    return;
                idle = sched.currentContext();
                sched.park();
                continue;
            }
            auto job = queue[0];
            queue = queue[1 .. $];
            if (++inside != 1)
                violations ~= "two store operations at once";
            job.run();
            --inside;
            *job.done = true;
            sched.wake(job.caller);
            point();
        }
    }
}

/// What a schedule ended in.
struct Outcome
{
    string[] violations;
    uint[] picked;
}

/// Runs `script` once under the schedule `seed` chooses.
Outcome runOnce(const ref Script script, ulong seed) @system
{
    TestSched s;
    sched = &s;
    auto rng = Xorshift(cast(uint) seed + 1);
    s.choose = (uint ready) @trusted nothrow {
        const pick = cast(uint) (rng.front % ready);
        rng.popFront();
        return pick;
    };

    World w;
    w.script = cast(Script) script;
    // Every producer served by its digest record, its record keyed on its
    // own producers' digests at the start.
    bool[string] all;
    foreach (c; script.consumers)
        w.closure(c, all);
    foreach (p, _; all)
    {
        w.recorded[p] = true;
        w.state[p] = World.State.recorded;
        w.served[p] = "recorded-" ~ p;
        w.digest[p] = w.served[p];
    }
    foreach (p, _; all)
        foreach (q; script.producers.get(p, null))
            w.keyedOn[p][q] = w.served[q];

    Executor e;
    auto gate = Gate(&e);
    string[string] why;
    bool[string] differed, hit;
    string[string][string] keyed; // consumer → producer → the digest its key used
    int finished;
    s.run(() @trusted {
        cast(void) s.spawnFiber(null, SpawnOptions.init, () { e.loop(); });
        foreach (c; script.consumers)
        {
            const consumer = c;
            cast(void) s.spawnFiber(null, SpawnOptions.init, (string me) {
                return () @trusted {
                    // A lookup first: a store job, its results the caller's.
                    runStoreOp!void(gate, () {
                        e.perThread[cast(size_t) sched.currentContext()].note ~= me; // appended: left-over results show
                        point();
                    });
                    if (gate.slotOf().note != me)
                        w.violation(text("results crossed fibers: ", me, " read ", gate.slotOf().note));
                    auto h = Hooks(&w);
                    // Its key, from its producers' digests as the run's map
                    // holds them now (BGK1), and a point before it is used.
                    string[string] k;
                    // A park between producers: another fiber may install a
                    // digest while the key is half built (agy review 25).
                    foreach (p; script.producers.get(me, null))
                    {
                        k[p] = w.digest.get(p, null);
                        point();
                    }
                    keyed[me] = k;
                    point();
                    // A hit serves only while its key still names its
                    // producers' bytes (codex review 24, blocker 1).
                    KeyState ks;
                    string keyWhy;
                    if (script.hits.get(me, false))
                        ks = keyState(h, w.making, me, k, keyWhy);
                    if (script.hits.get(me, false) && ks == KeyState.holds)
                    {
                        // Served: its key names the bytes the run holds as it
                        // is served, every producer settled and none failed.
                        // A producer made later with other bytes is reported
                        // nondeterministic, as BGS5 says.
                        foreach (p, d; k)
                            if (w.truth(p) != d || p in w.making && !w.making[p].done.isSet)
                                w.violation(text(me, " was served a hit keyed on ", p, " as ", d,
                                    " while the run holds ", w.truth(p),
                                    p in w.making && !w.making[p].done.isSet ? ", being made" : ""));
                        foreach (p, _; k)
                            if (p in w.making && w.making[p].verdict.why !is null)
                                w.violation(text(me, " was served a hit though making ", p, " failed"));
                        hit[me] = true;
                        why[me] = null;
                    }
                    else if (ks == KeyState.failed)
                        why[me] = keyWhy; // a producer's making failed: so does it
                    else
                    {
                        bool d, c;
                        string reason;
                        try
                            reason = materialize(h, w.making, me, d, c);
                        catch (Exception x)
                            reason = x.msg;
                        why[me] = reason;
                        differed[me] = d;
                    }
                    const reason = why[me];
                    // BGS5: a consumer that goes on reads every producer's
                    // bytes in the run: made, or published, never in
                    // staging or only recorded (codex review 22, blocker 2).
                    if (reason is null && me !in hit)
                        foreach (p; script.producers.get(me, null))
                        {
                            const st = w.state[p];
                            if (st == World.State.staging || st == World.State.recorded)
                                w.violation(text(me, " read ", p, " while it was ", st));
                        }
                    if (++finished == script.consumers.length)
                    {
                        e.stopping = true;
                        if (e.idle !is null)
                            sched.wake(e.idle);
                    }
                };
            }(consumer));
        }
    });

    // Every consumer ended, and with its producers' verdict.
    foreach (c; script.consumers)
    {
        if (c !in why)
        {
            w.violation(c ~ " never ended");
            continue;
        }
        // A hit whose key holds in every schedule serves: a key check that
        // refuses every hit is no pass (codex review 25).
        if (script.mustHit.get(c, false) && c !in hit)
            w.violation(text(c, " was refused a hit its key holds: ", why[c]));
        if (c in hit)
            continue; // checked as it was served; it read none of its producers' bytes
        // BGS5: one that goes on with its key, as its producers' verdict
        // allows, keyed on the bytes the run holds (codex review 24, blocker 1).
        if (why[c] is null && !differed.get(c, false))
            foreach (p, d; keyed.get(c, null))
                if (w.truth(p) != d)
                    w.violation(text(c, " goes on keyed on ", p, " as ", d, " but the run holds ", w.truth(p)));
        bool[string] reach;
        w.closure(c, reach);
        bool failed, changed;
        foreach (p, _; reach)
        {
            failed |= script.throws.get(p, false);
            changed |= w.truth(p) != w.served[p];
        }
        if (failed != (why[c] !is null))
            w.violation(text(c, ": a producer ", failed ? "failed" : "was made", " but it got ", why[c]));
        else if (failed)
        {
            // Its reason names a producer that failed below it (codex review
            // 25): any reason is no pass.
            bool named;
            foreach (p, _; reach)
                named |= script.throws.get(p, false)
                    && (why[c].canFind("making " ~ p ~ " threw") || why[c].canFind("making " ~ p ~ " failed"));
            if (!named)
                w.violation(text(c, " failed for a reason naming no failed producer: ", why[c]));
        }
        else if (differed[c] != changed)
            w.violation(text(c, ": its producers ", changed ? "changed" : "held", " but its verdict said ",
                differed[c] ? "differed" : "same"));
    }
    // The run's map names what the run holds for every producer it made:
    // the code under test installs it, the world only knows it (agy review
    // 25).
    // A producer whose making failed settles nothing: its consumers fail.
    foreach (p, d; w.held)
        if (!(p in w.making && w.making[p].verdict.why !is null) && w.digest.get(p, null) != d)
            w.violation(text("the run's map says ", p, " is ", w.digest.get(p, null), " but the run holds ", d));
    return Outcome(w.violations ~ e.violations, s.picked);
}

/// Explores `seeds` schedules of `script`: the first that breaks an
/// invariant, or none, and how many distinct schedules ran.
struct Exploration
{
    ulong failingSeed = ulong.max;
    string[] violations;
    size_t distinct;
}

/// ditto
Exploration explore(const Script script, ulong seeds) @system
{
    Exploration x;
    bool[string] seen;
    foreach (seed; 0 .. seeds)
    {
        auto o = runOnce(script, seed);
        seen[text(o.picked)] = true;
        if (o.violations.length && x.failingSeed == ulong.max)
        {
            x.failingSeed = seed;
            x.violations = o.violations;
        }
    }
    x.distinct = seen.length;
    return x;
}

// The cases.

Script chain() // P → Q → A, P nondeterministic
{
    Script s;
    s.producers = ["A": ["Q"], "Q": ["P"]];
    s.consumers = ["A"];
    s.nondeterministic = ["P": true];
    return s;
}

Script twoConsumers() // two consumers of one producer
{
    Script s;
    s.producers = ["A": ["P"], "B": ["P"]];
    s.consumers = ["A", "B"];
    return s;
}

Script chainTwoConsumers() // P → Q, read by A and B, P nondeterministic
{
    Script s;
    s.producers = ["A": ["Q"], "B": ["Q"], "Q": ["P"]];
    s.consumers = ["A", "B"];
    s.nondeterministic = ["P": true];
    return s;
}

Script throwingMaker()
{
    Script s;
    s.producers = ["A": ["P"], "B": ["P"]];
    s.consumers = ["A", "B"];
    s.throws = ["P": true];
    return s;
}

Script adoptedWinner()
{
    Script s;
    s.producers = ["A": ["P"], "B": ["P"]];
    s.consumers = ["A", "B"];
    s.winner = ["P": "winner-P"];
    return s;
}

// P makes other bytes than its record's, and another process's generation,
// the recorded one, wins its publication: a consumer keying meanwhile must
// not see the bytes no one will link to (codex review 24, blocker 1).
Script privateDigestAdopted()
{
    Script s;
    s.producers = ["A": ["P"], "B": ["P"]];
    s.consumers = ["A", "B"];
    s.nondeterministic = ["P": true];
    s.winner = ["P": "recorded-P"];
    return s;
}

// B's lookup finds a result under its key while A makes P anew, and P's
// bytes differ: the hit serves only if its key still names them.
Script hitWhileMade()
{
    Script s;
    s.producers = ["A": ["P"], "B": ["P"]];
    s.consumers = ["A", "B"];
    s.nondeterministic = ["P": true];
    s.hits = ["B": true];
    return s;
}

// Review 25: B keys on two producers both made anew; its hit serves only if
// neither changed, checked once both are settled, not one after the other.
Script twoProducersHit()
{
    Script s;
    s.producers = ["A": ["Q", "P"], "B": ["P", "Q"]]; // A makes Q first: B checks P before it is made
    s.consumers = ["A", "B"];
    s.nondeterministic = ["P": true]; // Q holds: only P, checked before it is made, can move
    s.hits = ["B": true];
    return s;
}

// Review 25: B's hit while A makes P, whose making throws: B fails too.
Script hitWhileMakeFails()
{
    Script s;
    s.producers = ["A": ["P"], "B": ["P"]];
    s.consumers = ["A", "B"];
    s.throws = ["P": true];
    s.hits = ["B": true];
    return s;
}

// Review 25: B's hit while A makes P again with the same bytes: its key holds
// in every schedule, so it serves, whatever order the fibers run in.
Script hitHolds()
{
    Script s;
    s.producers = ["A": ["Q", "P"], "B": ["P", "Q"]];
    s.consumers = ["A", "B"];
    s.hits = ["B": true];
    s.mustHit = ["B": true];
    return s;
}

enum harnessSeeds = 2000;

/// The harness over every case: no schedule breaks an invariant.
@("build_graph.coordination.harness.everyCaseHolds")
@serial @system unittest
{
    import std.stdio : writefln;

    foreach (name, script; ["chain": chain(), "twoConsumers": twoConsumers(),
            "chainTwoConsumers": chainTwoConsumers(), "throwingMaker": throwingMaker(),
            "adoptedWinner": adoptedWinner(), "privateDigestAdopted": privateDigestAdopted(),
            "hitWhileMade": hitWhileMade(), "twoProducersHit": twoProducersHit(),
            "hitWhileMakeFails": hitWhileMakeFails(), "hitHolds": hitHolds()])
    {
        const x = explore(script, harnessSeeds);
        debug writefln("harness %s: %s distinct schedules of %s seeds", name, x.distinct, harnessSeeds);
        assert(x.failingSeed == ulong.max, text(name, ": seed ", x.failingSeed, " breaks ", x.violations));
        assert(x.distinct > 1, name ~ ": the chooser explored one schedule");
    }
}
