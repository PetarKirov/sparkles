/**
What a timeline's counter proves, and when a device counts as lost
($(LINK2 ../../../../docs/specs/rhi/submission.md, submission), RHQ4 and RHQ14;
$(LINK2 ../../../../docs/specs/rhi/backends.md, backends), RHB18).

Two threads meet here with the driver between them. One submits: it hands a
value to the driver, the call fails, and it must say whether the work may have
run. The other reads the counter, perhaps finds that value reached, and frees
what the work used. They must not disagree, and a loss that one of them sees
must stop the other. Three words settle it:

$(UL
$(LI the $(I bound), the greatest value ever handed to the driver. A counter
    above it is a lost device's;)
$(LI the $(I maximum), the greatest counter any observation has read and the
    bound has passed;)
$(LI the device's $(I loss mark).)
)

An observation raises the maximum and then reads the mark. A failed submission
sets the mark and then reads the maximum. All four are sequentially consistent,
so at least one of the two sees the other.

The types are written over a platform policy, and the tests explore these very
functions on the interleaving model.
*/
module sparkles.rhi.observation;

import sparkles.base.sync.platform : Order;

import sparkles.rhi.fence : FencedPlatform;

/// A device's loss mark over the platform `P`. It is set once and stays set (RHQ6).
struct LossMarkT(P)
{
    package(sparkles.rhi) P.Atomic!uint word;

    /// Marks the device lost.
    void set()() => P.store!(Order.seqCst)(word, 1u);

    /// Whether any call has observed the loss.
    bool isSet()() => P.load!(Order.seqCst)(word) != 0;
}

/// What a counter's value, just read from the driver, amounts to.
enum Reading : ubyte
{
    observed, /// It may be reported.
    lost, /// The device is lost: nothing may be reported.
}

/// The host's side of one timeline's counter, over the platform `P`.
struct CounterT(P)
{
    private P.Atomic!ulong handed;
    private P.Atomic!ulong attempted;

    /// Sets both words to the timeline's initial value, before any use.
    void start()(ulong initial)
    {
        P.store!(Order.relaxed)(handed, initial);
        P.store!(Order.relaxed)(attempted, initial);
    }

    /**
    Records that `value` is about to be handed to the driver. Call it before the
    native submission. Submissions that signal one timeline are made one at a
    time (RHQ3), so the bound has one writer; it keeps the greatest value, since
    a rejected value may be followed by a smaller one.
    */
    void recordHanded()(ulong value)
    {
        if (value > P.load!(Order.relaxed)(handed))
            P.store!(Order.seqCst)(handed, value);
        // The driver's call need contain no barrier: without this fence the
        // work could signal before the bound is visible.
        P.fence!(Order.seqCst)();
    }

    /**
    Judges `counter`, which the driver has just returned. A value above the
    bound marks the device lost and raises nothing (RHI-D85); any other raises
    the maximum, and is then reported only if the device is not marked lost.

    The fence orders the driver's read before the bound's load, and before
    whatever memory the caller reads on the strength of the observation.
    */
    Reading judge()(ulong counter, ref LossMarkT!P loss)
    {
        P.fence!(Order.acquire)();
        if (counter > P.load!(Order.seqCst)(handed))
        {
            loss.set();
            return Reading.lost;
        }
        raise(counter);
        return loss.isSet() ? Reading.lost : Reading.observed;
    }

    /// Whether an observation has found `value` reached. A submission whose
    /// call failed asks this after setting the mark, never before (RHQ14).
    bool hasReached()(ulong value) => P.load!(Order.seqCst)(attempted) >= value;

    /// The greatest value an observation has found.
    ulong greatestObserved()() => P.load!(Order.seqCst)(attempted);

    /// The greatest value ever handed to the driver.
    ulong greatestHanded()() => P.load!(Order.seqCst)(handed);

    /// An atomic maximum.
    package(sparkles.rhi) void raise()(ulong value)
    {
        ulong current = P.load!(Order.seqCst)(attempted);
        // A word already at or above the value needs no write: the thread that
        // wrote it did so before this load, in the one sequential order.
        while (current < value && !P.cas!(Order.seqCst)(attempted, current, value))
        {
        }
    }
}

/// How a native submission ended.
enum NativeResult : ubyte
{
    accepted,
    outOfMemory, /// The driver left everything it was given unaffected.
    lost, /// Loss, or any result the backend does not know.
    notMade, /// The call was not entered, because the device was lost.
}

/// What a submission tells its caller (RHQ14).
enum Outcome : ubyte
{
    accepted,
    rejected,
    uncertain,
}

/**
The outcome of a submission of `value` whose native call ended in `result`.

A failure that loses the device sets the mark first and only then asks whether
an observation already reported the point, and an observation that did decides
it: the work was accepted, and the failure is a loss after acceptance.
*/
Outcome settle(P)(NativeResult result, ulong value, ref CounterT!P counter, ref LossMarkT!P loss)
{
    if (result == NativeResult.accepted)
        return Outcome.accepted;
    if (result != NativeResult.outOfMemory)
        loss.set();
    if (counter.hasReached(value))
    {
        loss.set();
        return Outcome.accepted;
    }
    return result == NativeResult.outOfMemory ? Outcome.rejected : Outcome.uncertain;
}

alias LossMark = LossMarkT!FencedPlatform; /// The library's own.
alias Counter = CounterT!FencedPlatform; /// ditto

/// A counter within the bound is an observation; one above it is a loss.
@("rhi.observation.judge.bound")
@safe nothrow @nogc unittest
{
    LossMark loss;
    Counter counter;
    counter.start(5);
    assert(counter.judge(5, loss) == Reading.observed);
    counter.recordHanded(7);
    assert(counter.judge(6, loss) == Reading.observed && counter.hasReached(6) && !counter.hasReached(7));
    assert(counter.judge(8, loss) == Reading.lost && loss.isSet);
    assert(!counter.hasReached(7), "a rejected reading raises nothing (RHI-D85)");
    // The mark is sticky, yet a good reading still raises the maximum.
    assert(counter.judge(7, loss) == Reading.lost && counter.hasReached(7));
}

/// Each result's outcome, with and without an observation of the point.
@("rhi.observation.settle.outcomes")
@safe nothrow @nogc unittest
{
    static Outcome run(NativeResult result, bool observed, out bool lost)
    {
        LossMark loss;
        Counter counter;
        counter.start(0);
        counter.recordHanded(1);
        if (observed)
            assert(counter.judge(1, loss) == Reading.observed);
        const outcome = settle(result, 1, counter, loss);
        lost = loss.isSet;
        return outcome;
    }

    bool lost;
    assert(run(NativeResult.accepted, false, lost) == Outcome.accepted && !lost);
    assert(run(NativeResult.outOfMemory, false, lost) == Outcome.rejected && !lost);
    assert(run(NativeResult.lost, false, lost) == Outcome.uncertain && lost);
    assert(run(NativeResult.notMade, false, lost) == Outcome.uncertain && lost);
    static foreach (result; [NativeResult.outOfMemory, NativeResult.lost, NativeResult.notMade])
        assert(run(result, true, lost) == Outcome.accepted && lost, "a loss after acceptance");
}

/// A value handed over stays handed over, whatever is submitted after it.
@("rhi.observation.recordHanded.keepsTheGreatest")
@safe nothrow @nogc unittest
{
    Counter counter;
    counter.start(0);
    counter.recordHanded(9);
    counter.recordHanded(4);
    assert(counter.greatestHanded == 9);
}
