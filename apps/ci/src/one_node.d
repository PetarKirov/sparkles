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

/**
A graph of a node per item and a report after them all (ci task-DAG §5.6,
M10): node `<kind>:<name>:<n>`, labelled with its item, runs `part(n)`, and
`<kind>:<name>` runs `report` once every part has ended, whatever their
outcomes. Its transcript writes only what did not simply succeed (TDO12).
The outcome is the first failed part's, else the report's.
*/
RunExpected!void runFileNodes(string name, TaskKind kind, const string[] items,
    RunExpected!void delegate(size_t) part, RunExpected!void delegate() report)
{
    import std.stdio : stdout;

    auto writer = stdout.lockingTextWriter;
    return runOneNodeInto(name, kind, report, writer, items, part);
}

/// A one-node run whose plain transcript goes to `writer`; with `items`, a
/// node per item before it ($(LREF runFileNodes)).
private RunExpected!void runOneNodeInto(W)(string name, TaskKind kind, RunExpected!void delegate() body,
    ref W writer, const string[] items = null, RunExpected!void delegate(size_t) part = null)
{
    import std.conv : text;
    import sparkles.build_primitives.task.action : InProcessAction, TaskAction;
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph, TaskContext;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.model : Failed, FailurePolicy, FailureReason, OutputPolicy,
        PresentationKey, ResourceClaim, Skipped, SkipReason, Succeeded, TaskNode, TaskOutcome, taskId;
    import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
        ProcessDriverOptions;
    import sparkles.build_primitives.task.reporter : consumeEvents;
    import sparkles.build_primitives.task.reporter_plain : PlainOptions, PlainReporter;
    import sparkles.ci_provider : CiLog, systemEnvironment;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : Sched, SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;

    const id = taskId(text(kind), name).value;
    TaskGraphBuilder builder;
    builder.add(TaskNode(id: id, kind: kind, label: name, order: PresentationKey(0, name, 0, 0),
        resources: ResourceClaim(jobsWeight: 1), action: TaskAction(InProcessAction("one-node", [name])),
        failurePolicy: FailurePolicy.authoritative, outputPolicy: OutputPolicy.replay));
    foreach (n, item; items)
    {
        import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, TaskEdge;

        const partId = taskId(text(kind), name, text(n + 1)).value;
        builder.add(TaskNode(id: partId, kind: kind, label: item, order: PresentationKey(0, name, 0, cast(uint) (n + 1)),
            resources: ResourceClaim(jobsWeight: 1), action: TaskAction(InProcessAction("one-node", [text(n)])),
            failurePolicy: FailurePolicy.authoritative, outputPolicy: OutputPolicy.replay));
        builder.add(TaskEdge(partId, id, EdgeCondition.onCompletion, EdgeReason.reduction));
    }
    auto built = builder.build();
    if (built.hasError)
        return failRun("cannot plan " ~ name, 2);
    auto graph = built.value;

    static struct Job
    {
        RunExpected!void delegate() body;
        RunExpected!void result;
        RunExpected!void delegate(size_t) part;
        RunExpected!void failedPart; // the first part that failed
        bool anyFailed;
    }
    auto job = new Job(body, ranOk(), part, ranOk());

    Sched s;
    if (Sched.create(s, SchedOptions(), LoopConfig()).hasError)
        return failRun("cannot start the executor", 2);
    auto driver = ProcessDriver(ProcessDriverOptions.init, 1 + items.length);
    // The body runs on this thread, the scheduler's: its module state is
    // thread-local, and a pool's worker would see it empty. A one-node graph
    // has nothing else to schedule while it blocks.
    driver.register("one-node", (ref TaskContext!Sched ctx, const ref InProcessAction a) {
        running = ctx.exec;
        scope (exit)
            running = null;
        import std.conv : to;

        const isPart = job.part !is null && a.arguments.length && a.arguments[0] != name;
        RunExpected!void result;
        try
            result = isPart ? job.part(a.arguments[0].to!size_t) : job.body();
        catch (Exception e)
            result = failRun(e.msg);
        if (isPart && result.hasError && !result.error.skipped && !job.anyFailed)
        {
            job.anyFailed = true;
            job.failedPart = result;
        }
        if (!isPart)
            job.result = result;
        // A skip is a degraded environment, which this host cannot run.
        return !result.hasError ? TaskOutcome(Succeeded())
            : result.error.skipped ? TaskOutcome(Skipped(SkipReason.platform))
            : TaskOutcome(Failed(FailureReason.exitStatus, result.error.exitCode));
    });
    auto reporter = PlainReporter!(W)(&writer, &graph,
        PlainOptions(timings: true, ci: CiLog.detect(&systemEnvironment), quietSuccess: items.length > 0));
    auto sink = new EventChannel;
    MonotonicClock clock;
    auto ran = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() { consumeEvents(s, *sink, reporter); });
            cast(void) runGraph(s, clock, graph, driver, *sink, ExecutorOptions(capacity: 1));
            sink.close();
        })(s);
    });
    if (ran.hasError)
        return failRun("the executor failed: " ~ text(ran.error), 2);
    return job.anyFailed ? job.failedPart : job.result;
}

/// A node per item, then the report: each part runs once, the report
/// after them all, and a failed part's outcome is the run's.
@("one_node.runFileNodes.partsThenReport")
@system unittest
{
    import std.array : appender;
    import std.algorithm.searching : canFind;
    import std.conv : text;

    string[] ran;
    auto transcript = appender!string;
    const ok = runOneNodeInto("parts", TaskKind.scan, () { ran ~= "report"; return ranOk(); }, transcript,
        ["a.md", "b.md"], (size_t n) { ran ~= ["a", "b"][n]; return ranOk(); });
    assert(!ok.hasError && ran.length == 3 && ran[$ - 1] == "report", text(ran));
    assert(!transcript[].canFind("a.md: succeeded"), "a passing part writes nothing (TDO12)");
    ran = null;
    auto again = appender!string;
    const failed = runOneNodeInto("parts", TaskKind.scan, () { ran ~= "report"; return ranOk(); }, again,
        ["a.md", "b.md"], (size_t n) => n == 1 ? failRun("b failed") : ranOk());
    assert(failed.hasError && failed.error.message == "b failed" && ran == ["report"], text(ran));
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
