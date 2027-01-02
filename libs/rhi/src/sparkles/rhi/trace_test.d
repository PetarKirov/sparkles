/**
A trace of oracle 23, or a scenario of the hazard corpus, as data, and what the
contract says of it ($(LINK2 ../../../../docs/specs/rhi/testing.md, testing)).

`sparkles.rhi.vulkan.track_test` writes the steps down while the library records
and submits them. They are judged here by the model of
`sparkles.rhi.hazard_test`, which knows nothing of a backend, and again with
each of their edges removed: an edge nobody misses would be a test that proves
less than it seems to.
*/
module sparkles.rhi.trace_test;

version (unittest):

import std.conv : text;

import sparkles.rhi.hazard_test : Command, Job, Model, order, Point, touch;
import sparkles.rhi.stages : Access, BarrierSide, singleStages, Stage, validAccesses;
import sparkles.rhi.types : GpuRange;

/// Something the program did, in the order it did it.
struct Step
{
    enum Kind : ubyte
    {
        submit, /// `job` was accepted.
        observe, /// The host saw `point` reached.
        hostWrite, /// The host wrote `range`, or gave it to another use.
        hostRead, /// The host read `range`.
    }

    Kind kind; ///
    Job job; ///
    Point point; ///
    GpuRange range; ///
    bool breaksChain; /// Whether its render passes do (RHC5).
}

/// What is wrong with a trace.
struct Findings
{
    size_t hazards; /// Pairs of device accesses nothing orders (RHS1, RHS5).
    size_t hostHazards; /// Host accesses that no observation allows (RHS3, RHS4).
    size_t uninitialized; /// Textures used without being the last initialized there (RHM8, RHM9).
    size_t brokenChains; /// Submissions whose suspended passes do not go on as they must (RHC5).
    size_t barriers; /// Barriers with an access kind that no stage named beside it has (RHS1).

    /// Whether nothing is.
    bool clean() const @safe pure nothrow @nogc => this == Findings.init;
}

/// Judges `steps`, on queues that offer the stages of `offered`, the general
/// one's where it says nothing.
Findings judge(const(Step)[] steps, Stage[uint] offered = null) @safe pure nothrow
{
    Judge judge;
    judge.model.offered = offered;
    foreach (ref step; steps)
        judge.take(step);
    return judge.found;
}

/**
Whether a barrier names, on either side, an access kind that none of the stages
there has. It is judged as it was given: a stage that the queue or the device
lacks counts, which the effective scopes no longer show (RHI-D261).
*/
bool isFaulty(ref const Command barrier) @safe pure nothrow @nogc
{
    static bool odd(Stage stages, Access accesses, BarrierSide side)
    {
        if (stages & Stage.allCommands)
            stages |= singleStages & ~Stage.host;
        return (accesses & ~validAccesses(stages, side)) != 0;
    }

    return odd(barrier.stage, barrier.access, BarrierSide.before)
        || odd(barrier.after, barrier.afterAccess, BarrierSide.after);
}

/// ditto: of a program still going on, a step at a time, each before it is made.
struct Judge
{
    Model model;
    Findings found; /// So far.
    private GpuRange[uint] live; // the textures that were initialized last over their bytes
    private bool[uint] reported;

    void take(ref const Step step) @safe pure nothrow
    {
        final switch (step.kind)
        {
        case Step.Kind.submit:
            // What one that breaks a chain accesses is not known: its error is all
            // that is said of it, and it leaves only its point (RHI-D269).
            found.brokenChains += step.breaksChain;
            foreach (ref command; step.job.commands)
            {
                found.barriers += command.isBarrier && isFaulty(command);
                if (command.texture == 0)
                    continue;
                if (command.initializes)
                {
                    foreach (other; live.keys)
                        if (live[other].address < command.range.address + command.range.size
                            && command.range.address < live[other].address + live[other].size)
                            live.remove(other);
                    live[command.texture] = command.range;
                }
                else if (command.texture !in live && command.texture !in reported && !step.breaksChain)
                {
                    reported[command.texture] = true;
                    ++found.uninitialized;
                }
            }
            found.hazards += model.submit(Job(step.job.queue, step.job.completion, step.job.waits.dup,
                step.breaksChain ? null : step.job.commands.dup));
            break;
        case Step.Kind.observe:
            model.observe(step.point);
            break;
        case Step.Kind.hostWrite:
            found.hostHazards += !model.hostMayWrite(step.range);
            break;
        case Step.Kind.hostRead:
            found.hostHazards += !model.hostMayRead(step.range);
        }
    }
}

/**
The edges of a clean trace that it stays clean without: each barrier, each wait,
each observation and each initialization, left out alone. The initialization's
bytes stay written, so that only its being one is missed.
*/
string[] needless(const(Step)[] steps, Stage[uint] offered = null) @safe pure
{
    string[] found;
    void without(string name, const(Step)[] broken)
    {
        if (judge(broken, offered).clean)
            found ~= name;
    }

    foreach (i, ref step; steps)
    {
        const(Step)[] with_(Step other) => steps[0 .. i] ~ other ~ steps[i + 1 .. $];
        Step copy() => Step(step.kind, Job(step.job.queue, step.job.completion, step.job.waits.dup,
            step.job.commands.dup), step.point, step.range, step.breaksChain);

        if (step.kind == Step.Kind.observe)
            without(text("step ", i, ": observation of ", step.point), steps[0 .. i] ~ steps[i + 1 .. $]);
        foreach (w; 0 .. step.job.waits.length)
        {
            auto other = copy();
            other.job.waits = other.job.waits[0 .. w] ~ other.job.waits[w + 1 .. $];
            without(text("step ", i, ": wait for ", step.job.waits[w]), with_(other));
        }
        foreach (c, ref command; step.job.commands)
            if (command.isBarrier || command.initializes)
            {
                auto other = copy();
                if (command.isBarrier)
                    other.job.commands = other.job.commands[0 .. c] ~ other.job.commands[c + 1 .. $];
                else
                    other.job.commands[c].initializes = false;
                without(text("step ", i, ": command ", c, " ", command), with_(other));
            }
    }
    return found;
}

private:

enum GpuRange X = { address: 4096, size: 256 };

Step submit(uint queue, ulong value, Command[] commands, Point[] waits = null) @safe pure nothrow
    => Step(Step.Kind.submit, Job(queue, Point(queue, value), waits, commands));

Step observe(uint queue, ulong value) @safe pure nothrow => Step(Step.Kind.observe, Job.init, Point(queue, value));

/// The judge finds each kind of fault, and a needless edge.
@("rhi.trace.judge")
@safe pure unittest
{
    auto write = touch(X, Stage.compute, Access.shaderWrite);
    auto toHost = order(Stage.compute, Access.shaderWrite, Stage.host, Access.hostRead);
    const read = Step(Step.Kind.hostRead, Job.init, Point.init, X);
    const(Step)[] steps = [submit(0, 1, [write, toHost]), observe(0, 1), read];
    assert(judge(steps).clean && needless(steps) == null);
    assert(judge(steps[0 .. 1] ~ steps[2 .. $]) == Findings(hostHazards: 1));
    assert(judge([submit(0, 1, [write]), submit(1, 1, [write])]) == Findings(hazards: 1));
    steps ~= submit(0, 2, [order(Stage.compute, Access.shaderWrite, Stage.compute, Access.shaderWrite)]);
    assert(needless(steps).length == 1);
}

/// A kind no stage beside it has is an error, one for the barrier; a stage the
/// queue lacks is none (oracle 23, S1).
@("rhi.trace.judge.barriers")
@safe pure unittest
{
    with (Stage) with (Access)
    {
        static bool faulty(Stage before, Access beforeAccess, Stage after, Access afterAccess)
        {
            const barrier = order(before, beforeAccess, after, afterAccess);
            return isFaulty(barrier);
        }

        assert(faulty(compute, shaderWrite, transfer, shaderRead) && !faulty(compute, shaderWrite, transfer, Access.none));
        assert(!faulty(compute, shaderWrite, fragment, shaderRead) && !faulty(compute, shaderWrite, host, hostRead));
        assert(faulty(compute, shaderWrite, allCommands, hostRead) && !faulty(allCommands, shaderWrite, allCommands,
            shaderRead | transferWrite | colorRead));
        assert(!faulty(compute, shaderWrite, allCommands | host, hostRead));
        // On the other side, among several, and on both at once.
        assert(faulty(transfer, shaderWrite, compute, shaderRead) && faulty(host, hostRead, compute, shaderRead));
        assert(faulty(compute | transfer, shaderWrite | colorWrite, compute, shaderRead));
        assert(!faulty(compute | transfer, shaderWrite | transferWrite, compute, shaderRead));
        assert(judge([submit(0, 1, [order(compute, colorWrite, transfer, shaderRead)])]) == Findings(barriers: 1));
    }
}

/// A texture counts as initialized until another one is over its bytes.
@("rhi.trace.judge.textures")
@safe pure unittest
{
    Command use(uint texture, bool initializes = false)
    {
        auto c = touch(X, Stage.transfer, Access.transferWrite);
        c.texture = texture;
        c.initializes = initializes;
        return c;
    }

    const barrier = order(Stage.transfer, Access.transferWrite, Stage.transfer, Access.transferWrite);
    assert(judge([submit(0, 1, [use(1, true), barrier, use(1)])]).clean);
    assert(judge([submit(0, 1, [use(1), barrier, use(1)])]) == Findings(uninitialized: 1));
    assert(judge([submit(0, 1, [use(1, true), barrier, use(2, true), barrier, use(1)])])
        == Findings(uninitialized: 1));
    assert(judge([submit(0, 1, [use(1, true), use(1)])]) == Findings(hazards: 1));
}
