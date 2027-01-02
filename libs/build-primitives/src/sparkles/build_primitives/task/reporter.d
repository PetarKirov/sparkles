/++
What every reporter shares ([SPEC TDO1–TDO4](../../../../../../docs/specs/build-primitives/task-dag/SPEC.md)):
the reporter and event-source concepts, the consumer loop, the ordered block
buffer, outcome wording, and the run summary.

A reporter is the single writer of the command's UI streams. It consumes the
executor's events and never influences scheduling. Its deterministic parts —
blocks replayed in presentation order, terminal lines, the summary — depend
only on the events' content, never on their arrival order.

Reporters know events and the graph, not commands. No concrete reporter is
imported here.
+/
module sparkles.build_primitives.task.reporter;

import core.time : Duration, MonoTime;
import std.range.primitives : put;
import std.sumtype : match;

import sparkles.base.text.wire_names : AnyFormat;
import sparkles.base.text.writers : writeDuration, writeEnumMemberName, writeValue;
import sparkles.event_horizon.capability : isFiberExecutor;
import sparkles.event_horizon.scope_ : protect;

import sparkles.build_primitives.task.graph : TaskGraph;
import sparkles.build_primitives.task.model;
import sparkles.build_primitives.task.output : OutputSpool, SpooledLine;

/// Whether `R` consumes task events: `onEvent(const ref TaskEvent)` per
/// event, then `finish()` once.
enum bool isReporter(R) = __traits(compiles, (ref R r, const ref TaskEvent e) {
    r.onEvent(e);
    r.finish();
});

/// Whether `Src` yields events on executor `X`: the shape of `Channel.take`
/// and of the cross-worker channel.
enum bool isEventSource(Src, X) = __traits(compiles, (ref Src s, ref X x) {
    auto r = s.take(x);
    bool ended = r.hasError;
    TaskEvent e = r.value;
});

/**
The reporter fiber's body: hands every event from `source` to `reporter`
until the source is closed and drained (or the fiber is cancelled), then
calls `reporter.finish()` under `protect`, so terminal restoration runs on
success, failure, and cancellation alike.

A source with `close` is closed when the loop ends, so a reporter that was
cancelled early turns the executor's next event into `EPIPE` rather than
leaving it parked on a full channel — the executor may be draining under
`protect`, where nothing else would wake it.
*/
void consumeEvents(X, Src, R)(ref X exec, ref Src source, ref R reporter)
if (isFiberExecutor!X && isEventSource!(Src, X) && isReporter!R)
{
    static if (__traits(compiles, source.close()))
        scope (exit)
            source.close();
    scope (exit)
        protect!(() { reporter.finish(); })(exec);
    for (;;)
    {
        auto e = source.take(exec);
        if (e.hasError)
            break;
        reporter.onEvent(e.value);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Ordered blocks
// ─────────────────────────────────────────────────────────────────────────────

/**
Buffers each task's output and releases complete blocks in presentation
order: task `i`'s block is released once it and every task before it are
terminal ([SPEC TDO3]). Output beyond the memory budget spills under
`spillRoot`, as the process adapter's does.
*/
struct OrderedBlocks
{
    @disable this();
    @disable this(this);

    /// Blocks for `taskCount` tasks.
    this(size_t taskCount, size_t memoryBudget, string spillRoot) @safe
    {
        import std.conv : text;
        import std.path : buildPath;

        spools = new OutputSpool[taskCount];
        foreach (i, ref s; spools)
            s = OutputSpool(memoryBudget, spillRoot.length ? spillRoot.buildPath(text(i) ~ ".log") : null, spillRoot);
        outcomes = new TaskOutcome[taskCount];
        elapsed = new Duration[taskCount];
        done = new bool[taskCount];
        notes = new FreshnessNote[taskCount];
        notices = new string[][taskCount];
    }

    /// Records an output line.
    void output(TaskIndex t, OutputStream stream, scope const(char)[] text, bool unterminated) @safe
        => spools[t.value].append(stream, text, unterminated);

    /// Records that a task was fresh, or why it ran (TDM16).
    void freshness(TaskIndex t, FreshnessNote note) @safe pure nothrow @nogc { notes[t.value] = note; }

    /// Records a line the task's driver reported of its own (TDM21).
    void notice(TaskIndex t, string text) @safe pure nothrow { notices[t.value] ~= text; }

    /// The lines `t`'s driver reported of its own, in order.
    const(string)[] noticesOf(TaskIndex t) const @safe pure nothrow @nogc => notices[t.value];

    /// What the run said of `t`'s freshness.
    FreshnessNote freshness(TaskIndex t) const @safe pure nothrow @nogc => notes[t.value];

    /// Records a terminal outcome. The task's output is complete, so its
    /// spill file is closed (replay reopens it).
    void finished(TaskIndex t, TaskOutcome outcome, Duration took) @safe
    {
        spools[t.value].close();
        outcomes[t.value] = outcome;
        elapsed[t.value] = took;
        done[t.value] = true;
    }

    /// Calls `emit` for every block now releasable, in order.
    void release(Emit)(scope Emit emit)
    {
        while (next < done.length && done[next])
            emit(TaskIndex(cast(uint) next++));
    }

    /// Releases everything left, terminal or not (the run ended early).
    void releaseAll(Emit)(scope Emit emit)
    {
        while (next < done.length)
            emit(TaskIndex(cast(uint) next++));
    }

    /// Task `t`'s spool.
    ref OutputSpool spool(TaskIndex t) return @safe pure nothrow @nogc => spools[t.value];

    /// Task `t`'s outcome, once terminal.
    TaskOutcome outcome(TaskIndex t) const @safe pure nothrow @nogc => outcomes[t.value];

    /// Whether `t` is terminal.
    bool isDone(TaskIndex t) const @safe pure nothrow @nogc => done[t.value];

    /// Task `t`'s elapsed time.
    Duration took(TaskIndex t) const @safe pure nothrow @nogc => elapsed[t.value];

private:
    OutputSpool[] spools;
    TaskOutcome[] outcomes;
    Duration[] elapsed;
    bool[] done;
    FreshnessNote[] notes;
    string[][] notices;
    size_t next;
}

/// What a run said of a task's freshness (TDM16): nothing, `TaskFresh`, or
/// `TaskStale` with its reason and path.
struct FreshnessNote
{
    /// The three cases.
    enum Kind : ubyte
    {
        none,  ///
        fresh, ///
        stale, ///
    }

    Kind kind;          ///
    StaleReason reason; ///
    string path;        ///

    /// The note a freshness event makes, or `none` for any other event.
    static FreshnessNote of(const ref TaskEvent e) @safe pure nothrow @nogc
        => e.payload.match!(
            (const TaskFresh _) => FreshnessNote(Kind.fresh),
            (const TaskStale s) => FreshnessNote(Kind.stale, s.reason, e.text),
            _ => FreshnessNote.init,
        );
}

/**
Writes, after a task's outcome, why it ran or that it did not:
`, fresh`, `, ran: libs/base/src/buffer.d changed`, `, ran: a prerequisite
ran`. Writes nothing for a task whose freshness is not tracked.
*/
void writeFreshness(Writer)(ref Writer w, const FreshnessNote note)
{
    final switch (note.kind)
    {
        case FreshnessNote.Kind.none:
            return;
        case FreshnessNote.Kind.fresh:
            put(w, ", fresh");
            return;
        case FreshnessNote.Kind.stale:
            put(w, ", ran: ");
            break;
    }
    switch (note.reason)
    {
        case StaleReason.inputChanged:
            put(w, note.path.length ? note.path : "an input");
            put(w, " changed");
            break;
        case StaleReason.absentAppeared:
            put(w, note.path.length ? note.path : "a probed path");
            put(w, " appeared");
            break;
        case StaleReason.noRecord:
            put(w, "no recorded result");
            break;
        case StaleReason.prerequisiteRan:
            put(w, "a prerequisite ran");
            break;
        default:
            writeEnumMemberName!AnyFormat(w, note.reason);
            if (note.path.length)
            {
                put(w, ' ');
                put(w, note.path);
            }
    }
}

@("build_primitives.task.reporter.writeFreshness.wording")
@safe pure nothrow
unittest
{
    import sparkles.base.buffer : checkWriter;

    alias K = FreshnessNote.Kind;
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote.init))("");
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote(K.fresh)))(", fresh");
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote(K.stale, StaleReason.inputChanged,
        "libs/base/src/buffer.d")))(", ran: libs/base/src/buffer.d changed");
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote(K.stale, StaleReason.absentAppeared,
        "sparkles/base.d")))(", ran: sparkles/base.d appeared");
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote(K.stale, StaleReason.prerequisiteRan)))(
        ", ran: a prerequisite ran");
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote(K.stale, StaleReason.noRecord)))(
        ", ran: no recorded result");
    checkWriter!((ref b) => writeFreshness(b, FreshnessNote(K.stale, StaleReason.evicted)))(
        ", ran: evicted");
}

@("build_primitives.task.reporter.OrderedBlocks.releasesInPresentationOrder")
@safe
unittest
{
    auto blocks = OrderedBlocks(3, 1024, null);
    uint[] released;
    void emit(TaskIndex t) { released ~= t.value; }

    blocks.finished(TaskIndex(2), TaskOutcome(Succeeded()), Duration.zero);
    blocks.release(&emit);
    assert(released.length == 0, "task 2 waits for 0 and 1");
    blocks.finished(TaskIndex(0), TaskOutcome(Succeeded()), Duration.zero);
    blocks.release(&emit);
    assert(released == [0]);
    blocks.finished(TaskIndex(1), TaskOutcome(Succeeded()), Duration.zero);
    blocks.release(&emit);
    assert(released == [0, 1, 2]);
}

version (Posix) // Windows keeps no spill file (TDM14)
@("build_primitives.task.reporter.OrderedBlocks.aFinishedTaskClosesItsSpill")
@system
unittest
{
    import sparkles.test_utils.tmpfs : TmpFS;

    // Each spilling task's file is closed once the task is terminal, not
    // held open for the rest of the run.
    auto tmp = TmpFS.create();
    auto blocks = OrderedBlocks(2, 4, tmp.dir);
    foreach (i; 0 .. 2)
        blocks.output(TaskIndex(i), OutputStream.stdout, "spilled", false);
    assert(blocks.spool(TaskIndex(0)).spillOpen && blocks.spool(TaskIndex(1)).spillOpen);
    blocks.finished(TaskIndex(0), TaskOutcome(Succeeded()), Duration.zero);
    assert(!blocks.spool(TaskIndex(0)).spillOpen && blocks.spool(TaskIndex(1)).spillOpen);
    string[] back;
    blocks.spool(TaskIndex(0)).replay((const ref SpooledLine l) { back ~= l.text; });
    assert(back == ["spilled"]);
}

// ─────────────────────────────────────────────────────────────────────────────
// Wording
// ─────────────────────────────────────────────────────────────────────────────

/**
Writes `outcome` as its kind and reason: `succeeded`, `failed: exit-status 3`,
`failed: signal 9`, `skipped: platform`, `cancelled: not-admitted`,
`blocked: prerequisite-failed test:a`, `degraded: no-coverage`.
*/
void writeOutcome(Writer)(ref Writer w, const ref TaskGraph graph, const TaskOutcome outcome)
{
    writeEnumMemberName!AnyFormat(w, kindOf(outcome));
    outcome.match!(
        (const Succeeded _) {},
        (const Failed f) {
            put(w, ": ");
            writeEnumMemberName!AnyFormat(w, f.reason);
            if (f.reason == FailureReason.exitStatus || f.reason == FailureReason.signal
                || (f.reason == FailureReason.spawnFailed && f.status))
            {
                put(w, ' ');
                writeValue(w, f.status);
            }
        },
        (const Skipped s) { put(w, ": "); writeEnumMemberName!AnyFormat(w, s.reason); },
        (const Cancelled c) { put(w, ": "); writeEnumMemberName!AnyFormat(w, c.reason); },
        (const Blocked b) {
            put(w, ": ");
            writeEnumMemberName!AnyFormat(w, b.reason);
            if (b.cause.valid)
            {
                put(w, ' ');
                put(w, graph[b.cause].id.text);
            }
        },
        (const Degraded d) { put(w, ": "); writeEnumMemberName!AnyFormat(w, d.reason); },
    );
}

/// Outcome counts for the summary.
struct RunTally
{
    size_t[OutcomeKind.max + 1] counts; /// by kind; `blocked` excludes `unneeded`
    /// Fallbacks that were not needed, `Blocked(conditionUnmet)`: counted
    /// apart from the other blocks (TDM6).
    size_t unneeded;

    /// Counts `outcome`.
    void add(const TaskOutcome outcome) @safe pure nothrow @nogc
    {
        import std.sumtype : match;

        const isUnneeded = outcome.match!((const Blocked b) => b.reason == BlockReason.conditionUnmet, _ => false);
        if (isUnneeded)
            ++unneeded;
        else
            counts[kindOf(outcome)]++;
    }

    /// Tasks counted.
    size_t total() const @safe pure nothrow @nogc
    {
        size_t n = unneeded;
        foreach (c; counts)
            n += c;
        return n;
    }
}

@("build_primitives.task.reporter.writeSummary.countsUnneededFallbacksApart")
@safe
unittest
{
    import std.array : appender;
    import sparkles.build_primitives.task.testing : graphOf, tnode;

    // TDM6: an unneeded fallback is not one of the blocks.
    const g = graphOf([tnode("a"), tnode("b"), tnode("c")], null);
    const outcomes = [TaskOutcome(Succeeded()),
        TaskOutcome(Blocked(BlockReason.conditionUnmet, TaskIndex(0), TaskIndex(0), false)),
        TaskOutcome(Blocked(BlockReason.prerequisiteBlocked, TaskIndex(1), TaskIndex(0), false))];
    RunTally tally;
    foreach (o; outcomes)
        tally.add(o);
    assert(tally.counts[OutcomeKind.blocked] == 1 && tally.unneeded == 1 && tally.total == 3);

    auto w = appender!string;
    writeSummary(w, g, tally, outcomes, SummaryFacts());
    assert(w[] == "summary: 3 tasks: 1 succeeded, 0 failed, 0 degraded, 0 skipped, 1 blocked,"
        ~ " 1 unneeded, 0 cancelled\nexit: 0\n", w[]);
}

/// What the summary reports besides the counts.
struct SummaryFacts
{
    bool cancelled;          ///
    CancelCause cancelCause; ///
    TaskIndex causalTask;    /// the fail-fast trigger, when valid
    int exitCode;            ///
    bool timings;            /// write the wall time
    Duration wall;           ///
}

/**
Writes the final summary ([SPEC TDO2]): every outcome count — succeeded,
failed, degraded, skipped, blocked, unneeded (fallbacks that were not needed,
apart from the other blocks), cancelled — then the cancellation, the failed
and blocked-by-failure tasks in presentation order, the wall time when wanted,
and the exit status.

---
summary: 4 tasks: 2 succeeded, 1 failed, 0 degraded, 0 skipped, 1 blocked, 0 unneeded, 0 cancelled
cancelled: fail-fast after test:a
failed: test:a, test:b
exit: 1
---
*/
void writeSummary(Writer)(ref Writer w, const ref TaskGraph graph, const ref RunTally tally,
    scope const(TaskOutcome)[] outcomes, const SummaryFacts facts)
{
    put(w, "summary: ");
    writeValue(w, tally.total);
    put(w, " tasks: ");
    static immutable OutcomeKind[6] order = [OutcomeKind.succeeded, OutcomeKind.failed,
        OutcomeKind.degraded, OutcomeKind.skipped, OutcomeKind.blocked, OutcomeKind.cancelled];
    foreach (i, kind; order)
    {
        if (i)
            put(w, ", ");
        writeValue(w, tally.counts[kind]);
        put(w, ' ');
        writeEnumMemberName!AnyFormat(w, kind);
        if (kind == OutcomeKind.blocked)
        {
            put(w, ", ");
            writeValue(w, tally.unneeded);
            put(w, " unneeded");
        }
    }
    put(w, '\n');
    if (facts.cancelled)
    {
        put(w, "cancelled: ");
        writeEnumMemberName!AnyFormat(w, facts.cancelCause);
        if (facts.causalTask.valid)
        {
            put(w, " after ");
            put(w, graph[facts.causalTask].id.text);
        }
        put(w, '\n');
    }
    bool any;
    foreach (i, ref outcome; outcomes)
        if (failsCommand(outcome) && graph.nodes[i].failurePolicy == FailurePolicy.authoritative)
        {
            put(w, any ? ", " : "failed: ");
            put(w, graph.nodes[i].id.text);
            any = true;
        }
    if (any)
        put(w, '\n');
    if (facts.timings)
    {
        put(w, "time: ");
        writeDuration(w, facts.wall);
        put(w, '\n');
    }
    put(w, "exit: ");
    writeValue(w, facts.exitCode);
    put(w, '\n');
}

/// What a transcript calls task `t`: its label, or its id when it has none
/// (TDO3). Ids stay in the summary, which names tasks to act on.
string displayName(const ref TaskGraph graph, TaskIndex t) @safe pure nothrow
    => graph[t].label.length ? graph[t].label : graph[t].id.text;

/// Writes a line's prefix: `[<label> stdout] `.
void writeLinePrefix(Writer)(ref Writer w, const ref TaskGraph graph, TaskIndex t, OutputStream stream)
{
    put(w, '[');
    put(w, displayName(graph, t));
    put(w, ' ');
    writeEnumMemberName!AnyFormat(w, stream);
    put(w, "] ");
}

/// Writes a notice's prefix (TDM21): `[<label> notice] `.
void writeNoticePrefix(Writer)(ref Writer w, const ref TaskGraph graph, TaskIndex t)
{
    put(w, '[');
    put(w, displayName(graph, t));
    put(w, " notice] ");
}
