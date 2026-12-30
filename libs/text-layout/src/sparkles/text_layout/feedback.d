/**
Lines and the room for them, settled in a bounded number of rounds.

Where the room depends on the lines (a figure pushed down by the paragraph
it interrupts), composing and placing take turns. $(LREF settle) composes,
shows the host the result, and composes again when the host answers with
other room, up to a limit. A host that never agrees with itself gets the last
composition and `roundLimit`, not an endless loop.
*/
module sparkles.text_layout.feedback;

import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.fragments : Composition;
import sparkles.text_layout.justify : JustifyOptions, OptimalBreaker;
import sparkles.text_layout.prepare : Prepared;
import sparkles.text_layout.run_cache : Vec;

/// Room for one line, in the host's coordinates: its left edge, its top,
/// and how wide it is, in pixels.
struct LineSlot
{
    float x = 0, y = 0, width = 0;
}

/// Room for a paragraph: a slot per line, under the host's own name for it.
struct GeometryRequest
{
    /// The `Composition.identity` this answers; 0 for the first request.
    ulong previous;
    /// Names the slots. A request that changes them changes it.
    ulong revision;
    /// The slots. A line past the last goes below it, as wide.
    const(LineSlot)[] slots;
}

/// How settling ended.
enum FeedbackStatus : ubyte
{
    converged,  /// the host accepted the last composition
    roundLimit, /// it asked for another round than it was allowed
}

/// ditto
struct FeedbackOutcome
{
    FeedbackStatus status;
    /// Compositions made.
    uint rounds;
    /// The revision of the geometry the last one was made in.
    ulong revision;
}

/// The slot of line `line`.
LineSlot slotOf(scope const(LineSlot)[] slots, size_t line, float lineHeight) @safe pure nothrow @nogc
in (slots.length)
{
    if (line < slots.length)
        return slots[line];
    LineSlot last = slots[$ - 1];
    last.y += (line - slots.length + 1) * lineHeight;
    return last;
}

/**
Composes `p` into `result` in the slots of `first`, then as `host` asks:
`bool host(ref const Composition made, ref GeometryRequest next)` accepts
what was made by returning `false`, or fills `next` in and returns `true`.
At most `maximumRounds` compositions are made.

With a `breaker` the lines are optimal, at `cost`; without, filled one at a
time. `next.previous` must be `made.identity` (`staleToken` otherwise) and
`next.revision` must differ from the geometry `made` was set in
(`invalidArgument`): the same room again is agreement, not a request.
*/
LayoutResult!FeedbackOutcome settle(Host)(ref const Prepared p, ref Composition result, GeometryRequest first,
    float lineHeight, uint maximumRounds, scope Host host, OptimalBreaker* breaker = null,
    in JustifyOptions cost = JustifyOptions.init)
{
    if (!maximumRounds || first.previous != 0)
        return layoutErr!FeedbackOutcome(LayoutErrorKind.invalidArgument);
    Vec!float widths;
    FeedbackOutcome outcome;
    auto request = first;
    while (true)
    {
        widths.clear(releaseStorage: false);
        foreach (ref const s; request.slots)
            widths ~= s.width;
        if (breaker is null)
        {
            const filled = result.fill(p, widths[], lineHeight, request.revision);
            if (filled.hasError)
                return layoutErr!FeedbackOutcome(filled.error.kind, filled.error.at);
        }
        else
        {
            const lines = breaker.breakLines(p, widths[], cost);
            if (lines.hasError)
                return layoutErr!FeedbackOutcome(lines.error.kind, lines.error.at);
            const taken = result.take(p, lines.value, lineHeight, request.revision, cost);
            if (taken.hasError)
                return layoutErr!FeedbackOutcome(taken.error.kind, taken.error.at);
        }
        ++outcome.rounds;
        outcome.revision = request.revision;
        GeometryRequest next;
        if (!host(result, next))
        {
            outcome.status = FeedbackStatus.converged;
            return layoutOk(outcome);
        }
        if (next.previous != result.identity)
            return layoutErr!FeedbackOutcome(LayoutErrorKind.staleToken, outcome.rounds);
        if (next.revision == request.revision)
            return layoutErr!FeedbackOutcome(LayoutErrorKind.invalidArgument, outcome.rounds);
        if (outcome.rounds == maximumRounds)
        {
            outcome.status = FeedbackStatus.roundLimit;
            return layoutOk(outcome);
        }
        request = next;
    }
}

@("text_layout.feedback.slotOf")
@safe pure nothrow @nogc unittest
{
    const LineSlot[2] slots = [LineSlot(0, 0, 50), LineSlot(4, 10, 46)];
    assert(slotOf(slots[], 1, 10) == slots[1]);
    assert(slotOf(slots[], 3, 10) == LineSlot(4, 30, 46));
}
