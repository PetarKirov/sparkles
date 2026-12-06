/**
A single check as a one-node graph (ci task-DAG CIC2): `ci check …` and
`ci fix …` run their body as the one in-process action of a task graph on
the task-DAG executor, so their outcome and exit status follow the
executor's and its plain reporter's rules, as every other command's do.
The body runs on the scheduler's thread: its module state is thread-local,
and nothing else is scheduled while it blocks.
*/
module one_node;

import sparkles.build_primitives.task.model : TaskKind;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;
import sparkles.event_horizon.sched : Sched;

// The scheduler the running one-node body runs on (thread-local, as the
// body is): null outside one.
private Sched* running;

/**
The scheduler of the one-node graph whose body is running on this thread,
or null: what a body needs to run blocking work on a blocking pool without
holding up the scheduler (ci task-DAG M11).
*/
Sched* runningScheduler() @safe nothrow @nogc => running;

import sparkles.build_primitives.task.model : DegradedReason;

// Set by `degradedRun` while a one-node body runs: how it was degraded.
private bool degraded;
private DegradedReason degradedReason;

/**
A body's result when its contract held but optional evidence is missing
(task-DAG TDM11): a success, which a one-node graph ends as
`Degraded(reason)`, so the transcript says so and the command still exits
0. Outside a one-node body it is a plain success.
*/
RunExpected!void degradedRun(DegradedReason reason) @safe nothrow
{
    if (running !is null)
    {
        degraded = true;
        degradedReason = reason;
    }
    return ranOk();
}

/**
Runs `body` as the node `<kind>:<name>` of a one-node graph and returns its
outcome: success when `body` succeeded, else a failure carrying its
message and exit status. A `compact` run, a commit hook's (CIC2, §5.8),
prints the executor's transcript only when it fails: a passing hook says
nothing. `toStderr` sends the transcript to standard error, so standard
output holds only what `body` prints (`ci stats --json`).
*/
RunExpected!void runOneNode(string name, TaskKind kind, RunExpected!void delegate() body, bool compact = false,
    bool toStderr = false)
{
    import std.array : appender;
    import std.stdio : stderr, stdout;

    if (!compact)
    {
        auto writer = (toStderr ? stderr : stdout).lockingTextWriter;
        return runOneNodeInto(name, kind, body, writer);
    }
    auto transcript = appender!string;
    auto result = runOneNodeInto(name, kind, body, transcript);
    (toStderr ? stderr : stdout).write(compactTranscript(transcript[], !result.hasError));
    return result;
}

/// What a compact run prints of its `transcript`: nothing when it
/// `passed`, all of it otherwise.
string compactTranscript(string transcript, bool passed) @safe pure nothrow @nogc
    => passed ? null : transcript;

///
@("one_node.compactTranscript.silentWhenPassing")
@safe pure nothrow @nogc unittest
{
    assert(compactTranscript("check: succeeded\nexit: 0\n", true) is null);
    assert(compactTranscript("check: failed\n", false) == "check: failed\n");
}

/// The most part nodes $(LREF runFileNodes) plans: a bound on the graph's
/// size whatever the selection's, and the same on every host.
enum maxParts = 8;

/**
A graph of parts and a report (ci task-DAG §5.6, M10): `items` split, in
order, into at most $(LREF maxParts) contiguous batches, node
`<kind>:<name>:<n>` per batch, labelled with its first and last items; and
`<kind>:<name>` after them, which, once every part has ended whatever its
outcome but a cancellation, runs `report` when no item failed (a skip is no
failure), and otherwise prints nothing and fails as the first failed item
did, as a single node stopped by that failure would have. A part runs `part(i)` for each of
its items on a worker of a blocking pool, the parts at once: `part` must be
safe to call from several threads for distinct items, and leave what it
would print to `report`, which runs on the scheduler's thread. The
transcript writes only what did not simply succeed (TDO12); its summary
counts the parts and the report.

The result is the first failed item's, in the items' order (an item whose
part never ran fails, named, with exit status 2); else the report's
failure; else, when the run ended otherwise than by success (a
cancellation), a failure saying so with the run's exit status; else the
report's.
*/
RunExpected!void runFileNodes(string name, TaskKind kind, const string[] items,
    RunExpected!void delegate(size_t) part, RunExpected!void delegate() report)
{
    import std.stdio : stdout;

    auto writer = stdout.lockingTextWriter;
    return runFileNodesInto(name, kind, items, part, report, writer);
}

/// $(LREF runFileNodes), its plain transcript to `writer`.
RunExpected!void runFileNodesInto(W)(string name, TaskKind kind, const string[] items,
    RunExpected!void delegate(size_t) part, RunExpected!void delegate() report, ref W writer)
{
    return runOneNodeInto(name, kind, report, writer, items, part);
}

/// The `[from, to)` item ranges of $(LREF runFileNodes)' parts over `count`
/// items: at most `parts`, contiguous, in order, sizes differing by one at
/// most.
size_t[2][] partRanges(size_t count, size_t parts) @safe pure nothrow
{
    const n = count < parts ? count : parts;
    size_t[2][] ranges;
    size_t from;
    foreach (k; 0 .. n)
    {
        const size = count / n + (k < count % n ? 1 : 0);
        ranges ~= [from, from + size];
        from += size;
    }
    return ranges;
}

///
@("one_node.partRanges.boundedAndContiguous")
@safe pure nothrow unittest
{
    assert(partRanges(0, 8).length == 0);
    assert(partRanges(3, 8) == [[0, 1], [1, 2], [2, 3]]);
    assert(partRanges(10, 4) == [[0, 3], [3, 6], [6, 8], [8, 10]]);
    assert(partRanges(2145, 8).length == 8 && partRanges(2145, 8)[$ - 1][1] == 2145);
}

/**
The result of a $(LREF runFileNodes) run: the first failed item's (a skip
is not a failure); else the report's failure; else, when the run's `exitCode` is not 0, a failure
naming it, so a part that never ran, or a report that never did, is not
taken for a pass; else the report's.
*/
RunExpected!void fileNodesResult(string name, const RunExpected!void[] items, bool reportRan,
    RunExpected!void report, int exitCode)
{
    import std.conv : text;

    import std.algorithm.searching : canFind;

    // A run interrupted (SIGINT, SIGTERM) ends with its own status, though
    // the parts it stopped left their items unrun.
    if ([130, 143].canFind(exitCode))
        return failRun(text(name, ": interrupted"), exitCode);
    foreach (ref r; items)
        if (r.hasError && !r.error.skipped)
            return r;
    if (reportRan && report.hasError && !report.error.skipped)
        return report;
    if (exitCode != 0)
        return failRun(text(name, ": the run ended with exit status ", exitCode, reportRan ? ""
            : ", before its report"), exitCode);
    if (!reportRan)
        return failRun(name ~ ": its report did not run", 2);
    return report;
}

///
@("one_node.fileNodesResult.noFailureIsMasked")
@system unittest
{
    const ok = ranOk();
    // A part that never ran fails the run, naming its item, though every
    // item that ran and the report passed.
    const unrun = failRun("c: b.md did not run", 2);
    const masked = fileNodesResult("c", [ok, unrun], true, ok, 1);
    assert(masked.hasError && masked.error.exitCode == 2 && masked.error.message == "c: b.md did not run",
        masked.error.message);
    // A run that ended otherwise, its items and report passing, fails too.
    assert(fileNodesResult("c", [ok, ok], true, ok, 130).error.exitCode == 130);
    // An interrupt that left an item unrun ends with the interrupt's status.
    assert(fileNodesResult("c", [ok, unrun], false, ok, 143).error.exitCode == 143);
    // The first failed item's result, in the items' order.
    const failed = fileNodesResult("c", [ok, failRun("b", 3), failRun("c", 4)], true, failRun("report"), 1);
    assert(failed.error.message == "b" && failed.error.exitCode == 3);
    // A report that never ran is no pass.
    assert(fileNodesResult("c", [ok], false, ok, 0).hasError);
    assert(!fileNodesResult("c", [ok], true, ok, 0).hasError);
    assert(fileNodesResult("c", [ok], true, failRun("r"), 1).error.message == "r");
}

import sparkles.build_primitives.task.executor : TaskContext;
import sparkles.build_primitives.task.model : TaskOutcome;
import sparkles.event_horizon.blocking_pool : BlockingPool;

/**
What a body run by $(LREF runOffScheduler) returned, or what it threw.
*/
struct OffScheduler
{
    RunExpected!void result; /// the body's, when it returned
    /// What it threw that was no `Exception` (an `Error`): its type, source
    /// position and message; null when it returned or threw an `Exception`.
    string thrown;
    bool cancelled; /// the task was asked to stop before the body started
}

/**
Runs `body` on a worker of `pool` while the calling task's fiber is parked,
so the scheduler goes on admitting, spawning and reaping the run's other
tasks meanwhile (ci pipeline, M12): a body run on the scheduler's own
thread holds every other task until it returns
(`one_node.runOffScheduler.theSchedulerRunsOn`). Without a pool, or with
its queue full, the body runs here. What it throws, an `Error` included, is
caught where it runs: an `Exception` is the body's failure, with its
message; anything else, an `Error`, is returned as `thrown`, so the caller
can end its task failed with a notice naming it (task-DAG TDM22). The
body runs on another thread: it must not read this thread's module state.
*/
OffScheduler runOffScheduler(ref TaskContext!Sched ctx, BlockingPool* pool, RunExpected!void delegate() body)
{
    import core.stdc.errno : ECANCELED;
    import std.conv : text;

    static struct Call
    {
        RunExpected!void delegate() body;
        OffScheduler result;
    }
    static void run(void* context) nothrow
    {
        auto c = cast(Call*) context;
        try
            c.result.result = c.body();
        catch (Exception e)
        {
            // A check's failure, as on the scheduler's thread.
            try
                c.result.result = failRun(e.msg);
            catch (Throwable)
                c.result.thrown = "an exception whose message could not be read";
        }
        catch (Throwable e)
        {
            try
                c.result.thrown = text(typeid(e).name, " at ", e.file, ":", e.line, ": ", e.msg);
            catch (Throwable)
                c.result.thrown = "a throwable whose message could not be read";
        }
    }
    auto c = new Call(body, OffScheduler(failRun("the body did not run", 2)));
    if (pool !is null)
    {
        const ran = (() @trusted => pool.run(*ctx.exec, &run, cast(void*) c))();
        if (!ran.hasError)
            return c.result;
        if (ran.error.code == ECANCELED)
        {
            c.result.cancelled = true;
            return c.result;
        }
    }
    // Run here instead, unless the task was asked to stop meanwhile.
    if (ctx.cancelRequested())
    {
        c.result.cancelled = true;
        return c.result;
    }
    run(cast(void*) c);
    return c.result;
}

/**
The outcome a check's node ends with for `r`, the check's result: success,
degraded when `degraded` (TDM11), a skip on a platform that cannot run it,
or a failure with its exit status.
*/
TaskOutcome checkOutcome(const RunExpected!void r, bool degraded = false,
    DegradedReason reason = DegradedReason.init)
{
    import sparkles.build_primitives.task.model : Degraded, Failed, FailureReason, Skipped, SkipReason, Succeeded;

    return !r.hasError ? (degraded ? TaskOutcome(Degraded(reason)) : TaskOutcome(Succeeded()))
        : r.error.skipped ? TaskOutcome(Skipped(SkipReason.platform))
        : TaskOutcome(Failed(FailureReason.exitStatus, r.error.exitCode));
}

/**
The parts and the report of a check over many items (CIC2), apart from the
graph that runs them: $(LREF runFileNodes) runs them as a graph of their
own, and `ci pipeline` as nodes of its one graph (M12). The items split, in
order, into at most $(LREF maxParts) contiguous batches ($(LREF ranges));
$(LREF runPart) runs one batch, keeping each item's result by its index, so
parts run at once on several threads; $(LREF runReport) runs the report,
unless an item failed; and $(LREF result) is the check's.
*/
final class FileCheck
{
    string name;           ///
    TaskKind kind;         ///
    const(string)[] items; ///
    private RunExpected!void delegate(size_t) part;
    private RunExpected!void delegate() report;
    private RunExpected!void[] results; // each item's, by index
    private string[] thrown; // by part: the `Error` an item threw, its type, position and message
    private bool reportRan;
    private RunExpected!void reportResult;

    ///
    this(string name, TaskKind kind, const string[] items, RunExpected!void delegate(size_t) part,
        RunExpected!void delegate() report)
    {
        import std.conv : text;

        this.name = name;
        this.kind = kind;
        this.items = items;
        this.part = part;
        this.report = report;
        results = new RunExpected!void[](items.length);
        thrown = new string[](ranges().length);
        foreach (n, ref r; results)
            r = failRun(text(name, ": ", items[n], " did not run"), 2);
        reportResult = ranOk();
    }

    /// The `[from, to)` item ranges of the parts ($(LREF partRanges)).
    size_t[2][] ranges() const => partRanges(items.length, maxParts);

    /// Part `k`'s label: its item, or its first and last.
    string partLabel(size_t k) const
    {
        import std.conv : text;

        const range = ranges()[k];
        return range[1] - range[0] == 1 ? items[range[0]] : text(items[range[0]], " … ", items[range[1] - 1]);
    }

    /**
    Runs part `k`'s items, on whatever thread calls it: each item's result,
    or a failure naming what it threw, by its index. An `Error` also stops
    the part, which ends as task-DAG TDM22 has it ($(LREF partOutcome)).
    */
    void runPart(size_t k) nothrow
    {
        import std.conv : text;

        size_t[2] range;
        try
            range = ranges()[k];
        catch (Throwable)
            return; // its items' "did not run" results stand
        foreach (i; range[0] .. range[1])
        {
            try
                results[i] = part(i);
            catch (Exception e)
            {
                try
                    results[i] = failRun(e.msg);
                catch (Throwable)
                {
                    // Its "did not run" result stands.
                }
            }
            catch (Throwable e)
            {
                try
                {
                    thrown[k] = text(typeid(e).name, " at ", e.file, ":", e.line, ": ", e.msg);
                    results[i] = failRun(thrown[k]);
                }
                catch (Throwable)
                {
                    thrown[k] = "an Error whose message could not be read";
                }
                return; // the rest of its items did not run
            }
        }
    }

    /// What an item of part `k` threw that was no `Exception`, an `Error`
    /// (its type, source position and message); null when none did.
    string thrownIn(size_t k) const => thrown[k];

    /// How part `k` ended, once $(LREF runPart) ran it: failed as its first
    /// failed item, skipped when every item was, else succeeded. A part an
    /// `Error` stopped fails its contract (task-DAG TDM22): its task writes
    /// $(LREF thrownIn) as a notice.
    TaskOutcome partOutcome(size_t k) const
    {
        import sparkles.build_primitives.task.model : Failed, FailureReason, Skipped, SkipReason, Succeeded;

        if (thrown[k].length)
            return TaskOutcome(Failed(FailureReason.contract));
        const range = ranges()[k];
        bool failed, allSkipped = true;
        int status = 1;
        foreach (ref r; results[range[0] .. range[1]])
        {
            allSkipped &= r.hasError && r.error.skipped;
            if (r.hasError && !r.error.skipped && !failed)
            {
                failed = true;
                status = r.error.exitCode;
            }
        }
        return failed ? TaskOutcome(Failed(FailureReason.exitStatus, status))
            : allSkipped ? TaskOutcome(Skipped(SkipReason.platform)) : TaskOutcome(Succeeded());
    }

    /**
    The report, once every part ended: the first failed item's result,
    printing nothing over the items that passed, as the single node, stopped
    by the failure, printed nothing; else the report's. Run, whatever it
    throws: an `Error` leaves its result failed (TDM22).
    */
    RunExpected!void runReport()
    {
        reportRan = true;
        reportResult = failRun(name ~ ": its report threw", 1);
        RunExpected!void result;
        foreach (ref r; results)
            if (r.hasError && !r.error.skipped && !result.hasError)
                result = r;
        if (!result.hasError)
        {
            try
                result = report();
            catch (Exception e)
                result = failRun(e.msg);
        }
        reportResult = result;
        return result;
    }

    /// Whether the report ran.
    bool reported() const => reportRan;

    /// The check's result, `exitCode` being its run's ($(LREF fileNodesResult)).
    RunExpected!void result(int exitCode)
        => fileNodesResult(name, results, reportRan, reportResult, exitCode);
}

/**
How the node of `check`'s part `k` ends once it ran, or, `cancelled`, was
stopped before it started: cancelled, or as $(LREF FileCheck.partOutcome)
has it, writing what stopped it as a notice (task-DAG TDM22).
*/
TaskOutcome partNodeOutcome(ref TaskContext!Sched ctx, FileCheck check, size_t k, bool cancelled)
{
    import sparkles.build_primitives.task.model : CancelReason, Cancelled;

    if (cancelled)
        return TaskOutcome(Cancelled(CancelReason.interrupted));
    if (check.thrownIn(k).length)
        ctx.notice(check.thrownIn(k));
    return check.partOutcome(k);
}

/// A one-node run whose plain transcript goes to `writer`; with `items`,
/// part nodes before it ($(LREF runFileNodes)).
private RunExpected!void runOneNodeInto(W)(string name, TaskKind kind, RunExpected!void delegate() body,
    ref W writer, const string[] items = null, RunExpected!void delegate(size_t) part = null)
{
    return runFileCheckInto(new FileCheck(name, kind, items, part, body), writer);
}

/// `check` as a graph of its own, its parts and its report, its plain
/// transcript to `writer` ($(LREF runFileNodes)); its result.
RunExpected!void runFileCheckInto(W)(FileCheck check, ref W writer)
{
    import std.conv : text;
    import sparkles.build_primitives.task.action : InProcessAction, TaskAction;
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, FailurePolicy, OutputPolicy,
        PresentationKey, ResourceClaim, TaskEdge, TaskNode, taskId;
    import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
        ProcessDriverOptions;
    import sparkles.build_primitives.task.reporter : consumeEvents;
    import sparkles.build_primitives.task.reporter_plain : PlainOptions, PlainReporter;
    import sparkles.ci_provider : CiLog, systemEnvironment;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;

    const name = check.name, kind = check.kind;
    const id = taskId(text(kind), name).value;
    TaskGraphBuilder builder;
    builder.add(TaskNode(id: id, kind: kind, label: name, order: PresentationKey(0, name, 0, 0),
        resources: ResourceClaim(jobsWeight: 1), action: TaskAction(InProcessAction("one-node", [name])),
        failurePolicy: FailurePolicy.authoritative, outputPolicy: OutputPolicy.replay));
    const ranges = check.ranges();
    foreach (k, range; ranges)
    {
        const partId = taskId(text(kind), name, text(k + 1)).value;
        // A part is told its batch by its own action (`one-node-part`), never
        // by its text: no item or name can be taken for another's.
        builder.add(TaskNode(id: partId, kind: kind, label: check.partLabel(k),
            order: PresentationKey(0, name, 0, cast(uint) (k + 1)), resources: ResourceClaim(jobsWeight: 1),
            action: TaskAction(InProcessAction("one-node-part", [text(k)])),
            failurePolicy: FailurePolicy.authoritative, outputPolicy: OutputPolicy.replay));
        builder.add(TaskEdge(partId, id, EdgeCondition.onCompletion, EdgeReason.reduction));
    }
    auto built = builder.build();
    if (built.hasError)
        return failRun("cannot plan " ~ name, 2);
    auto graph = built.value;

    Sched s;
    if (Sched.create(s, SchedOptions(), LoopConfig()).hasError)
        return failRun("cannot start the executor", 2);
    // The parts' workers: one per part, at most the host's processors.
    BlockingPool pool;
    bool pooled;
    if (ranges.length)
    {
        import sparkles.base.hw_caps : hwParallelism;

        const cpus = hwParallelism();
        pooled = !BlockingPool.create(pool, cast(uint) (ranges.length < cpus ? ranges.length : cpus ? cpus : 1))
            .hasError;
    }
    scope (exit)
        if (pooled)
            cast(void) pool.shutdown();
    auto driver = ProcessDriver(ProcessDriverOptions.init, 1 + ranges.length);
    // The report runs on this thread, the scheduler's: its module state is
    // thread-local (`running`, `degraded`), and a pool's worker would see it
    // empty. A one-node graph has nothing else to schedule while it blocks.
    driver.register("one-node", (ref TaskContext!Sched ctx, const ref InProcessAction a) {
        running = ctx.exec;
        scope (exit)
            running = null;
        degraded = false;
        const result = check.runReport();
        // A skip is a degraded environment, which this host cannot run.
        return checkOutcome(result, degraded, degradedReason);
    });
    driver.register("one-node-part", (ref TaskContext!Sched ctx, const ref InProcessAction a) {
        import std.conv : to;

        const k = a.arguments[0].to!size_t;
        const ran = runOffScheduler(ctx, pooled ? &pool : null, () { check.runPart(k); return ranOk(); });
        return partNodeOutcome(ctx, check, k, ran.cancelled);
    });
    auto reporter = PlainReporter!(W)(&writer, &graph,
        PlainOptions(timings: true, ci: CiLog.detect(&systemEnvironment), quietSuccess: check.items.length > 0));
    auto sink = new EventChannel;
    MonotonicClock clock;
    int exitCode;
    auto ran = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() { consumeEvents(s, *sink, reporter); });
            exitCode = runGraph(s, clock, graph, driver, *sink,
                ExecutorOptions(capacity: cast(uint) (ranges.length ? ranges.length : 1))).exitCode;
            sink.close();
        })(s);
    });
    if (ran.hasError)
        return failRun("the executor failed: " ~ text(ran.error), 2);
    return check.result(exitCode);
}


/// Parts, then the report: each item runs exactly once, on a worker, the
/// report after them all on the scheduler's thread, and a failed item's
/// result is the run's.
@("one_node.runFileNodes.partsThenReport")
@system unittest
{
    import core.atomic : atomicLoad, atomicOp, atomicStore;
    import core.thread : Thread;
    import std.array : appender;
    import std.algorithm.searching : all, canFind;
    import std.conv : text;

    const items = ["a.md", "b.md", "c.md", "d.md", "e.md", "f.md", "g.md", "h.md", "i.md", "j.md"];
    auto calls = new shared(int)[](items.length);
    auto main = Thread.getThis();
    bool reportAfterAll, reportOnMain;
    auto transcript = appender!string;
    shared bool offMain;
    const ok = runFileNodesInto("parts", TaskKind.scan, items, (size_t n) {
        calls[n].atomicOp!"+="(1);
        if (Thread.getThis() !is main)
            atomicStore(offMain, true);
        return ranOk();
    }, () {
        reportAfterAll = calls[].all!(c => c == 1);
        reportOnMain = Thread.getThis() is main;
        return ranOk();
    }, transcript);
    assert(!ok.hasError, ok.error.message);
    assert(calls[].all!(c => c == 1), text(calls));
    assert(reportAfterAll && reportOnMain);
    assert(atomicLoad(offMain), "the parts run on the pool's workers");
    assert(!transcript[].canFind(": succeeded"), "a passing part writes nothing (TDO12)");
    assert(transcript[].canFind("summary: 9 tasks: 9 succeeded"), transcript[]);

    // The first failed item in the items' order, whichever part ends first.
    auto again = appender!string;
    const failed = runFileNodesInto("parts", TaskKind.scan, items,
        (size_t n) => n == 9 ? failRun("j failed", 4) : n == 3 ? failRun("d failed", 3) : ranOk(),
        () => ranOk(), again);
    assert(failed.hasError && failed.error.message == "d failed" && failed.error.exitCode == 3, failed.error.message);
    assert(again[].canFind("c.md … d.md: failed"), again[]);
}

/// A part is dispatched by its action, never by its text: a name that is
/// also a part's index, and items that look like indices, each run once.
@("one_node.runFileNodes.dispatchByAction")
@system unittest
{
    import core.atomic : atomicOp;
    import std.array : appender;
    import std.algorithm.searching : all;
    import std.conv : text;

    auto calls = new shared(int)[](2);
    int reports;
    auto transcript = appender!string;
    const ok = runFileNodesInto("0", TaskKind.scan, ["0", "1"], (size_t n) {
        calls[n].atomicOp!"+="(1);
        return ranOk();
    }, () { ++reports; return ranOk(); }, transcript);
    assert(!ok.hasError && reports == 1 && calls[].all!(c => c == 1), text(reports, " ", calls));
}

version (unittest)
{
    import sparkles.build_primitives.task.model : TaskOutcome;
    import sparkles.build_primitives.task.process : InProcessHandler;

    /**
    Runs the in-process action `handler` with `arguments` as the one node of a
    graph on the task-DAG executor, by `run`, as a run's driver would: its
    outcome.
    */
    TaskOutcome runOneAction(string handler, string[] arguments, InProcessHandler run) @system
    {
        import sparkles.build_primitives.task.action : InProcessAction, TaskAction;
        import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
        import sparkles.build_primitives.task.graph : TaskGraphBuilder;
        import sparkles.build_primitives.task.model : PresentationKey, ResourceClaim, TaskNode, taskId;
        import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
            ProcessDriverOptions;
        import sparkles.event_horizon.loop : LoopConfig;
        import sparkles.event_horizon.sched : Sched, SchedOptions;
        import sparkles.event_horizon.scope_ : withScope;

        TaskGraphBuilder builder;
        builder.add(TaskNode(id: taskId("test", "one-action").value, kind: TaskKind.test, label: handler,
            order: PresentationKey(0, handler, 0, 0), resources: ResourceClaim(jobsWeight: 1),
            action: TaskAction(InProcessAction(handler, arguments))));
        auto graph = builder.build().value;
        // The stack a run's fibers get (`runActions`): a test leg needs it.
        Sched s;
        if (Sched.create(s, SchedOptions(stackSize: 256 * 1024), LoopConfig()).hasError)
        {
            import sparkles.test_runner.skip : skipTest;

            skipTest("no Event Horizon backend here");
        }
        auto driver = ProcessDriver(ProcessDriverOptions.init, 1);
        driver.register(handler, run);
        auto sink = new EventChannel;
        MonotonicClock clock;
        TaskOutcome outcome;
        auto ran = s.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawn(() {
                    while (!sink.take(s).hasError)
                    {
                    }
                });
                outcome = runGraph(s, clock, graph, driver, *sink, ExecutorOptions(capacity: 1)).outcomes[0];
                sink.close();
            })(s);
        });
        assert(!ran.hasError);
        return outcome;
    }

    version (linux)
    {
        /**
        Lowers this process's `oom_score_adj` below 1000, so a child reads 1000
        only when its spawn raised it (ci CIC22): a test worker runs at 1000
        itself, and may lower its score to any value above its minimum, which
        no privilege set at 1000. The previous score, for the caller to
        restore, or `int.min` when it cannot be lowered (the test then skips).
        */
        int lowerOomScoreForTest() @system
        {
            import core.sys.posix.unistd : getpid;
            import std.conv : to;
            import std.file : readText;
            import std.string : strip;
            import sparkles.event_horizon.cgroup : writeOomScoreAdj;

            int previous;
            try
                previous = readText("/proc/self/oom_score_adj").strip.to!int;
            catch (Exception)
                return int.min;
            if (previous < 1000)
                return previous;
            return writeOomScoreAdj(getpid(), 999) == 0 ? previous : int.min;
        }

        /// A shell command printing its own `oom_score_adj` once it reads
        /// 1000, or what it last read after a bounded wait: the score is
        /// written just after the spawn, possibly after the shell starts.
        /// Builtins only, so it runs with an empty `PATH`.
        enum printOwnOomScore = `i=0; s=; while [ $i -lt 200000 ]; do read -r s < /proc/self/oom_score_adj; `
            ~ `[ "$s" = 1000 ] && break; i=$((i+1)); done; echo "$s"`;
    }
}

/// A body that returns `degradedRun` ends its node degraded: the transcript
/// says so, and the run is still a success, exiting 0.
@("one_node.degradedRun.aDegradedNode")
@system unittest
{
    import std.array : appender;
    import std.algorithm.searching : canFind;

    auto transcript = appender!string;
    const result = runOneNodeInto("stats", TaskKind.scan, () => degradedRun(DegradedReason.partialPopulation),
        transcript);
    assert(!result.hasError, result.error.message);
    assert(transcript[].canFind("stats: degraded") && transcript[].canFind("1 degraded")
        && transcript[].canFind("exit: 0"), transcript[]);
    // The mark is the body's own: the next run succeeds plainly.
    auto again = appender!string;
    assert(!runOneNodeInto("stats", TaskKind.scan, () => ranOk(), again).hasError);
    assert(again[].canFind("stats: succeeded"), again[]);
    assert(!degradedRun(DegradedReason.partialPopulation).hasError, "outside a body, a plain success");
}

/// An `Error` a part throws fails its part's contract with a notice naming
/// it, its type, source position and message (task-DAG TDM22), and the
/// run with it; the report, which would print over the parts that passed,
/// does not run.
@("one_node.runFileNodes.anErrorFailsItsPartsContract")
@system unittest
{
    import std.array : appender;
    import std.algorithm.searching : canFind;

    bool reported;
    auto transcript = appender!string;
    const failed = runFileNodesInto("parts", TaskKind.scan, ["a.md", "b.md"], (size_t n) {
        assert(n != 1, "b.md broke an invariant");
        return ranOk();
    }, () { reported = true; return ranOk(); }, transcript);
    assert(failed.hasError && failed.error.message.canFind("core.exception.AssertError at apps/ci/src/one_node.d:")
        && failed.error.message.canFind(": b.md broke an invariant"), failed.error.message);
    assert(!reported);
    assert(transcript[].canFind("[b.md notice] core.exception.AssertError at ")
        && transcript[].canFind("b.md: failed: contract"), transcript[]);
}

/// A part that throws fails the run with its message, and the report, which
/// would print over the parts that passed, does not run; nor does a report
/// whose `Error` fails its node read as one that never ran.
@("one_node.runFileNodes.aThrowingPartStopsTheReport")
@system unittest
{
    import std.array : appender;

    bool reported;
    auto transcript = appender!string;
    const failed = runFileNodesInto("parts", TaskKind.scan, ["a.md", "b.md"], (size_t n) {
        if (n == 1)
            throw new Exception("b.md: unreadable");
        return ranOk();
    }, () { reported = true; return ranOk(); }, transcript);
    assert(failed.hasError && failed.error.message == "b.md: unreadable", failed.error.message);
    assert(!reported, "the report prints nothing after a failed part");

    auto again = appender!string;
    bool broken = true;
    const threw = runFileNodesInto("parts", TaskKind.scan, ["a.md"], (size_t n) => ranOk(),
        () { assert(!broken, "a broken report"); return ranOk(); }, again);
    assert(threw.hasError && threw.error.message == "parts: its report threw", threw.error.message);
}

/**
A body that blocks holds up every other task of its run while it runs on the
scheduler's thread: a process started beside it ends, as the run sees it,
only once the body has returned, though the process itself exited long
before. Run off the scheduler ($(LREF runOffScheduler)), the process ends
while the body still runs. So `ci pipeline`'s checks run off it.
*/
@("one_node.runOffScheduler.theSchedulerRunsOn")
@system unittest
{
    import core.thread : Thread;
    import core.atomic : atomicLoad, atomicStore;
    import core.time : MonoTime, msecs, seconds;
    import std.conv : text;
    import std.sumtype : match;
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.model : kindOf, OutcomeKind, PresentationKey, ResourceClaim, Succeeded,
        TaskFinished, TaskNode, taskId;
    import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
        ProcessDriverOptions;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;

    foreach (pooled; [false, true])
    {
        TaskGraphBuilder builder;
        builder.add(TaskNode(id: taskId("test", "body").value, kind: TaskKind.test, label: "body",
            order: PresentationKey(0, "body", 0, 0), resources: ResourceClaim(jobsWeight: 1),
            action: TaskAction(InProcessAction("body", null))));
        const process = taskId("test", "process").value;
        builder.add(TaskNode(id: process, kind: TaskKind.test, label: "process",
            order: PresentationKey(0, "process", 0, 0), resources: ResourceClaim(jobsWeight: 1),
            action: TaskAction(ProcessAction(argv: ["sh", "-c", "sleep 0.1"]))));
        auto graph = builder.build().value;
        Sched s;
        if (Sched.create(s, SchedOptions(stackSize: 256 * 1024), LoopConfig()).hasError)
        {
            import sparkles.test_runner.skip : skipTest;

            skipTest("no Event Horizon backend here");
        }
        BlockingPool pool;
        assert(!BlockingPool.create(pool, 1).hasError);
        scope (exit)
            cast(void) pool.shutdown();
        auto driver = ProcessDriver(ProcessDriverOptions.init, 2);
        // Whether the process ended, as the run saw it, with success.
        shared bool processEnded, seenByBody;
        driver.register("body", (ref TaskContext!Sched ctx, const ref InProcessAction a) {
            auto blocking = () {
                // Blocks until the process ended: for a second where it cannot
                // be seen to, and as long as a loaded host needs where it can.
                const until = MonoTime.currTime + (pooled ? 60.seconds : 1.seconds);
                while (!atomicLoad(processEnded) && MonoTime.currTime < until)
                    Thread.sleep(5.msecs);
                atomicStore(seenByBody, atomicLoad(processEnded));
                return ranOk();
            };
            return checkOutcome(pooled ? runOffScheduler(ctx, &pool, blocking).result : blocking());
        });
        auto sink = new EventChannel;
        MonotonicClock clock;
        TaskOutcome[] outcomes;
        auto ran = s.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawn(() {
                    for (auto e = sink.take(s); !e.hasError; e = sink.take(s))
                        e.value.payload.match!((ref const TaskFinished f) {
                            if (graph[f.task].id == process && kindOf(f.outcome) == OutcomeKind.succeeded)
                                atomicStore(processEnded, true);
                        }, (ref const _) {});
                });
                outcomes = runGraph(s, clock, graph, driver, *sink, ExecutorOptions(capacity: 2)).outcomes;
                sink.close();
            })(s);
        });
        assert(!ran.hasError);
        foreach (ref o; outcomes)
            assert(o.match!((ref const Succeeded _) => true, (ref const _) => false), text(o));
        assert(atomicLoad(processEnded), "the process ran and succeeded");
        assert(atomicLoad(seenByBody) == pooled, pooled ? "off the scheduler, the process ends while the body runs"
            : "on the scheduler's thread, the body holds the process's end");
    }
}
