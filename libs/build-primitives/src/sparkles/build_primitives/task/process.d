/++
The subprocess action adapter ([SPEC TDM3, TDE1, TDC2](../../../../../../docs/specs/build-primitives/task-dag/SPEC.md)):
runs a $(REF ProcessAction, sparkles,build_primitives,task,action) through Event Horizon's
`supervise` (event-horizon SPEC §13.5) and maps its result to a task outcome.

It reimplements none of supervision: spawn, line framing, timeout, the
process-group TERM→KILL escalation, drain, and reap are `supervise`'s. This
module only translates — argv and environment in, framed lines and samples
out as task events, the end of the run as an outcome — and keeps each task's
output in a bounded $(REF OutputSpool, sparkles,build_primitives,task,output) that spills into the
task's sandbox directory.

Cancellation needs no code here: the executor interrupts the task's fiber,
`supervise` observes the latched interrupt, tears the process tree down, and
returns `ProcessEnd.cancelled`.

Redaction: a redacted environment value is passed to the child but never
leaves `ci` — it is masked as `<redacted>` in every output line the child
prints, before the line reaches an event or the spool. A multiline value (a
PEM key) is printed a line at a time, so each of its lines is masked too.

POSIX only for now: everything below exists where Event Horizon exports
`supervise` (`processActionsAvailable`).
+/
module sparkles.build_primitives.task.process;

/// Whether this host's Event Horizon build provides `supervise`.
enum bool processActionsAvailable = __traits(compiles, {
    import sparkles.event_horizon.supervise : supervise;
});

static if (processActionsAvailable):

import core.stdc.errno : ECANCELED;
import core.time : Duration, MonoTime, msecs, seconds;
import std.sumtype : match;

import sparkles.event_horizon.errors : IoError;
import sparkles.event_horizon.proc : EnvironmentChange, ExitStatus, ProcessEnd, ProcessEvent,
    ProcessEventKind, ProcessResourceUsage, ProcessStream, StdioMode, StdioSpec,
    SupervisedProcessConfig;
import sparkles.event_horizon.cross_channel : CrossChannel;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.supervise : supervise;
import sparkles.test_runner.attributes : serial;

import sparkles.build_primitives.task.action : InProcessAction, InertAction, ProcessAction, StdinPolicy;
import sparkles.build_primitives.task.executor : isEventSink, TaskContext;
import sparkles.build_primitives.task.reporter : isEventSource;
import sparkles.build_primitives.task.model;
import sparkles.build_primitives.task.output : OutputSpool;

/**
The production event channel, executor to reporter: bounded and
cross-worker, so the reporter fiber may run on another worker (or thread)
than the tasks. `TestSched` runs use the intra-worker `Channel` instead,
since `CrossChannel`'s fiber verbs need a fiber parker.
*/
alias EventChannel = CrossChannel!(TaskEvent, 64);

static assert(isEventSink!(EventChannel, Sched));
static assert(isEventSource!(EventChannel, Sched));

/// The monotonic wall clock, as the executor's clock capability: the live
/// counterpart of `TestClock` for timestamps.
struct MonotonicClock
{
    enum string capName = "clock";

    /// Now.
    MonoTime now() const @safe nothrow @nogc => MonoTime.currTime;
}

/// Process driver settings.
struct ProcessDriverOptions
{
    /// A relative `ProcessAction.cwd` is resolved against this; a null
    /// `cwd` runs in it.
    string repoRoot;
    /// Each task's spill file is `<sandboxRoot>/<task path>/output.log`; null
    /// keeps output in memory only, dropping the oldest lines past the budget.
    string sandboxRoot;
    /// The sandbox seam: when set, it names each task's spill file instead
    /// (null keeps that task's output in memory). The driver creates nothing
    /// else under a sandbox; anything more a task writes there is the
    /// planner's, through the action's arguments and environment.
    string delegate(const ref TaskNode node) spillPath;
    /// The directory every spill file lies beneath, trusted as named: the
    /// directories between are made and entered without following a link
    /// (`OutputSpool`). Null: `sandboxRoot` for its spill files, and each
    /// spill file's own directory for those `spillPath` names.
    string spillBase;
    /// `spillBase` as its owner pinned it, held open while the driver runs:
    /// spill files are made beneath that directory, never beneath what
    /// the name holds by then (`OutputSpool`; codex review 30, finding 8).
    /// -1: `spillBase` is opened by its name.
    int spillBaseFd = -1;
    /// Bytes of output a task keeps in memory: each line's text plus one
    /// for its terminator (`OutputSpool`).
    size_t outputMemoryBudget = 1024 * 1024;
    /// SIGTERM-to-SIGKILL grace for a timed-out or cancelled process group.
    Duration terminateGrace = 5.seconds;
    /// Resource-sample interval; zero samples only at the end.
    Duration sampleInterval = 250.msecs;
    /// Linux: each process's `oom_score_adj` (Event Horizon §13.7), so a
    /// shortage kills a task before anything else on the host; `int.min`
    /// leaves the score the processes inherit.
    int oomScoreAdj = int.min;
    /// TDM20, Linux in the `accounted` tier: each process task's memory
    /// limit is its claim's `memoryBytes` times this, and at least
    /// `memoryLimitFloor`; zero sets no limit, and so does a claim of zero.
    uint memoryLimitFactor;
    ulong memoryLimitFloor = 512UL << 20; /// ditto
    /// TDM20: no limit above this, the most the run may use at all; zero
    /// bounds nothing.
    ulong memoryLimitCeiling;
}

/// TDM20: the memory limit of `node`'s processes under `options`: a measured
/// prediction times the factor, saturating, at least the floor and at most
/// the ceiling; an unmeasured one (a kind's default) the ceiling alone, since
/// a guess must not kill an action that would have fit; zero for none.
ulong memoryLimitOf(const ref TaskNode node, const ref ProcessDriverOptions options) @safe pure nothrow @nogc
{
    import core.checkedint : mulu;

    if (!options.memoryLimitFactor || !node.resources.memoryBytes)
        return 0;
    if (!node.resources.memoryMeasured)
        return options.memoryLimitCeiling;
    bool overflow;
    ulong limit = mulu(node.resources.memoryBytes, ulong(options.memoryLimitFactor), overflow);
    if (overflow)
        limit = ulong.max;
    if (limit < options.memoryLimitFloor)
        limit = options.memoryLimitFloor;
    if (options.memoryLimitCeiling && limit > options.memoryLimitCeiling)
        limit = options.memoryLimitCeiling;
    return limit;
}

///
@("build_primitives.task.process.memoryLimitOf")
@safe pure nothrow @nogc unittest
{
    TaskNode n;
    n.resources.memoryBytes = 1UL << 30;
    n.resources.memoryMeasured = true;
    auto o = ProcessDriverOptions(memoryLimitFactor: 2);
    assert(memoryLimitOf(n, o) == 2UL << 30);
    n.resources.memoryBytes = 1UL << 20;
    assert(memoryLimitOf(n, o) == 512UL << 20, "at least the floor");
    n.resources.memoryBytes = 1UL << 63;
    assert(memoryLimitOf(n, o) == ulong.max, "saturating, never wrapping to a small limit");
    o.memoryLimitCeiling = 24UL << 30;
    assert(memoryLimitOf(n, o) == 24UL << 30, "at most the ceiling");
    n.resources.memoryBytes = 0;
    assert(memoryLimitOf(n, o) == 0, "no prediction, no limit");
    n.resources.memoryBytes = 4UL << 30;
    n.resources.memoryMeasured = false;
    assert(memoryLimitOf(n, o) == 24UL << 30, "a default prediction: the ceiling alone");
    o.memoryLimitCeiling = 0;
    assert(memoryLimitOf(n, o) == 0, "a default prediction and no ceiling: no limit");
}

/// What a process task left behind, for diagnostics and summaries.
struct ProcessRecord
{
    @disable this(this);

    bool ran;                     /// the action was a process that was attempted
    ProcessEnd end;               ///
    ExitStatus status;            /// valid once a child existed and was reaped
    ProcessResourceUsage usage;   ///
    /// RSS/CPU sampling was unavailable: `Degraded(usageUnavailable)`
    /// metadata, never an outcome change ([SPEC TDM11]).
    bool usageUnavailable;
    IoError spawnError;           /// valid for `ProcessEnd.spawnFailed`
    /// TDM20: the memory limit the task ran under, and whether it was killed
    /// at it; zero when none was set.
    ulong memoryLimit;
    bool memoryLimitKilled; /// ditto
    OutputSpool output;           /// the task's lines, bounded
}

/**
The CPU a process tree used, user and system together: the larger of what
`/proc` accumulated and what its run cgroup charged, both lower bounds
(Event Horizon §13.8).
*/
Duration cpuOf(const ref ProcessResourceUsage u) @safe pure nothrow @nogc
{
    const tree = u.userTime + u.systemTime;
    const charged = u.cgroupUserTime + u.cgroupSystemTime;
    return charged > tree ? charged : tree;
}

///
@("build_primitives.task.process.cpuOf")
@safe pure nothrow @nogc unittest
{
    ProcessResourceUsage u;
    u.userTime = 3.seconds;
    u.systemTime = 1.seconds;
    assert(cpuOf(u) == 4.seconds);
    u.cgroupUserTime = 5.seconds;
    assert(cpuOf(u) == 5.seconds, "the cgroup saw more");
}

/// An in-process handler: what an `InProcessAction` names.
alias InProcessHandler = TaskOutcome delegate(ref TaskContext!Sched ctx, const ref InProcessAction action);

/**
The action driver for the live `Sched`: process actions run under
`supervise`; in-process actions dispatch to a registered handler (an unknown
handler fails the task); inert actions succeed.
*/
struct ProcessDriver
{
    @disable this();
    @disable this(this);

    /// A driver for a graph of `taskCount` tasks.
    this(ProcessDriverOptions options, size_t taskCount) @safe
    {
        this.options = options;
        records = new ProcessRecord[taskCount];
    }

    /// Registers the handler for `InProcessAction`s naming `name`.
    void register(string name, InProcessHandler handler) @safe pure nothrow
    {
        handlers[name] = handler;
    }

    /// The record of task `t`.
    ref ProcessRecord record(TaskIndex t) return @safe pure nothrow @nogc => records[t.value];

    // Whether `t` has a record: a graph with more tasks than the driver was
    // made for indexed past them, a range error inside the task's fiber that
    // ended it without an outcome and left the run waiting. The records stay
    // where they are (a running task keeps a pointer to its own), so such a
    // task fails, saying why.
    private bool recorded(ref TaskContext!Sched ctx)
    {
        import std.conv : text;

        if (ctx.task.value < records.length)
            return true;
        ctx.output(OutputStream.stderr, text("the process driver was made for ", records.length,
            " tasks; this is task ", ctx.task.value + 1), false);
        return false;
    }

    /// Runs `ctx`'s action (the `isActionDriver` entry point).
    TaskOutcome run(ref TaskContext!Sched ctx)
    {
        return ctx.node.action.match!(
            (const ref ProcessAction p) => runProcess(ctx, p),
            (const ref InProcessAction c) {
                if (auto handler = c.handler in handlers)
                {
                    // TDM20: an action that starts processes runs them under
                    // the limit a process task would get, and reports their
                    // peak and a kill at it.
                    import std.path : buildPath;

                    if (!recorded(ctx))
                        return TaskOutcome(Failed(FailureReason.contract));
                    auto rec = &records[ctx.task.value];
                    // What it says is kept as a process's lines are, so its
                    // diagnostics are whole too (build-graph BGA7; agy
                    // review 27, finding 9).
                    rec.output = OutputSpool(options.outputMemoryBudget,
                        options.spillPath !is null ? options.spillPath(*ctx.node)
                        : options.sandboxRoot.length
                            ? options.sandboxRoot.buildPath(sandboxPath(ctx.node.id), "output.log")
                        : null, spillBase, spillBaseFd);
                    // A line is kept and reported to the cap a process's
                    // framer cuts its lines at, its head, and the spool
                    // says it was cut: no line it is handed is copied whole
                    // past that bound, to the spool or to an event (TDM14;
                    // codex review 32, finding 12; codex review 33, finding
                    // 11).
                    enum lineAtMost = SupervisedProcessConfig.init.maxLineBytes;
                    auto kept = ctx.tapped((OutputStream stream, scope const(char)[] line, bool unterminated, bool cut) {
                        rec.output.append(stream, line, unterminated);
                        if (cut)
                            rec.output.noteCut();
                    }, lineAtMost);
                    kept.memoryLimit = memoryLimitOf(*ctx.node, options);
                    // Closed however the handler ends, a throw included, so
                    // its spill file holds no descriptor (agy review 28,
                    // finding 7).
                    scope (exit)
                        rec.output.close();
                    auto outcome = (*handler)(kept, c);
                    rec.usage.peakCgroupMemoryBytes = kept.memoryPeak;
                    rec.usage.userTime = kept.cpuTime;
                    rec.memoryLimit = kept.memoryLimitSet ? kept.memoryLimit : 0;
                    rec.memoryLimitKilled = kept.memoryLimitKilled;
                    if (kept.memoryLimitKilled)
                    {
                        kept.output(OutputStream.stderr, killedLine(kept.memoryLimit, kept.memoryPeak), false);
                        return TaskOutcome(Failed(FailureReason.memoryLimit));
                    }
                    return outcome;
                }
                return TaskOutcome(Failed(FailureReason.contract));
            },
            (const ref InertAction _) => TaskOutcome(Succeeded()),
        );
    }

private:
    ProcessDriverOptions options;
    ProcessRecord[] records;
    InProcessHandler[string] handlers; // looked up, never iterated

    // The directory the spill files lie beneath, which the spool trusts
    // as named (`ProcessDriverOptions.spillBase`).
    string spillBase() const @safe pure nothrow @nogc
        => options.spillBase.length ? options.spillBase : options.spillPath is null && options.sandboxRoot.length
            ? options.sandboxRoot : null;

    // The pinned directory of `spillBase`, when it is the one named.
    int spillBaseFd() const @safe pure nothrow @nogc
        => options.spillBase.length ? options.spillBaseFd : -1;

    TaskOutcome runProcess(ref TaskContext!Sched ctx, const ref ProcessAction action)
    {
        import std.path : buildPath;

        if (!recorded(ctx))
            return TaskOutcome(Failed(FailureReason.contract));
        auto rec = &records[ctx.task.value];
        return supervised(ctx, action, *rec, options.spillPath !is null ? options.spillPath(*ctx.node)
            : options.sandboxRoot.length ? options.sandboxRoot.buildPath(sandboxPath(ctx.node.id), "output.log")
            : null, memoryLimitOf(*ctx.node, options), true);
    }

public:
    /**
    Runs `action` as a process task's action runs, apart from `ctx`'s own
    task: under `supervise`, its redacted environment values masked in every
    line before it is kept, each line framed and kept in `rec.output`
    (spilling into `spillPath`), its end in `rec`. Nothing is said as
    `ctx`'s output or charged as its usage: what it ran is `rec`'s. A
    driver that remakes a producer for a consumer (build-graph BGS5) runs it
    so, as the producer's own run would have (codex review 27, finding 5).
    */
    TaskOutcome runApart(ref TaskContext!Sched ctx, const ref ProcessAction action, ref ProcessRecord rec,
        string spillPath, ulong memoryMax = 0)
        => supervised(ctx, action, rec, spillPath, memoryMax, false);

    /// TDM20: the memory limit `node`'s processes run under here, zero for
    /// none ($(LREF memoryLimitOf) under this driver's options).
    ulong memoryLimitFor(const ref TaskNode node) const @safe pure nothrow @nogc
        => memoryLimitOf(node, options);

private:
    // A process action's run under `supervise` into `rec`; `forward` says
    // its lines and samples as `ctx`'s.
    TaskOutcome supervised(ref TaskContext!Sched ctx, const ref ProcessAction action, ref ProcessRecord recRef,
        string spillPath, ulong memoryMax, bool forward)
    {
        import std.path : buildPath, isAbsolute;

        auto rec = &recRef;
        rec.ran = true;
        rec.output = OutputSpool(options.outputMemoryBudget, spillPath, spillBase, spillBaseFd);
        // Closed however the run ends, a defect out of `supervise` included,
        // so its spill file holds no descriptor (agy review 30, finding 8).
        scope (exit)
            rec.output.close();

        SupervisedProcessConfig cfg;
        cfg.timeout = action.timeout;
        cfg.terminateGrace = options.terminateGrace;
        cfg.sampleInterval = options.sampleInterval;
        cfg.oomScoreAdj = options.oomScoreAdj;
        cfg.collectOutput = false; // lines arrive as events; the spool keeps them
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        final switch (action.stdin)
        {
            case StdinPolicy.empty:
                break;
        }
        const cwd = action.cwd.length == 0 ? options.repoRoot
            : action.cwd.isAbsolute || options.repoRoot.length == 0 ? action.cwd
            : options.repoRoot.buildPath(action.cwd);
        if (cwd.length)
            cfg.process.cwd = cwd;
        EnvironmentChange[] overlay;
        string[] secrets;
        foreach (entry; action.envDelta)
        {
            overlay ~= EnvironmentChange(entry.name, entry.value);
            if (entry.redacted)
                secrets ~= redactionNeedles(entry.value);
        }
        secrets = longestFirst(secrets);
        if (action.completeEnvironment)
        {
            // The whole environment (build-graph BGA4): a non-null base, so
            // nothing is inherited, with the entries over it.
            static immutable const(char)[][1] none = [""];
            cfg.process.env = none[0 .. 0];
        }
        cfg.process.envOverlay = overlay;
        cfg.memoryMax = memoryMax;

        void onEvent(in ProcessEvent ev)
        {
            final switch (ev.kind)
            {
                case ProcessEventKind.line:
                    const stream = ev.line.stream == ProcessStream.stderr_ ? OutputStream.stderr
                        : OutputStream.stdout;
                    auto text = redact(cast(const(char)[]) ev.line.bytes, secrets);
                    bool cut = ev.line.truncated;
                    // A line its redaction lengthened past the framer's cap
                    // (a short value written many times) is cut at the cap
                    // too, after it is redacted, so none is kept or
                    // reported longer (TDM14; codex review 33, finding 11).
                    if (cfg.maxLineBytes && text.length > cfg.maxLineBytes)
                    {
                        text = text[0 .. cfg.maxLineBytes];
                        cut = true;
                    }
                    const unterminated = !ev.line.terminated && !cut;
                    rec.output.append(stream, text, unterminated);
                    // A line cut at the cap leaves the spool partial, said
                    // (build-graph BGA7; codex review 27, finding 3).
                    if (cut)
                        rec.output.noteCut();
                    if (forward)
                        ctx.output(stream, text, unterminated);
                    break;
                case ProcessEventKind.sample:
                    if (forward && ev.usage.sampled)
                        ctx.usage(ev.usage.peakRssBytes, ev.usage.userTime + ev.usage.systemTime,
                            ev.usage.currentRssBytes);
                    break;
                case ProcessEventKind.exited:
                    break;
            }
        }

        auto got = supervise(*ctx.exec, action.argv, cfg, null, &onEvent);
        // TDM20: a kill at the task's own limit says so among its lines.
        if (!got.hasError && got.value.memoryLimitKilled)
        {
            const line = killedLine(cfg.memoryMax, got.value.usage.peakCgroupMemoryBytes);
            rec.output.append(OutputStream.stderr, line);
            if (forward)
                ctx.output(OutputStream.stderr, line, false);
        }
        // A forced end of file that may have left bytes unread leaves the
        // spool partial, said (build-graph BGA7; codex review 29, finding 6).
        if (!got.hasError && got.value.eofForcedIncomplete)
            rec.output.noteUnread();
        rec.output.close(); // the output is complete; `replay` reads it back
        if (got.hasError)
        {
            // Cancelled before any process existed: a blocking call refused
            // at its entry checkpoint (the run cgroup's, on Linux) refuses
            // with `ECANCELED`. A cancellation, as one that came after the
            // spawn is, never a spawn that failed: no failure of the task's,
            // nor of a consumer it was remade for (build-graph BGS5; agy
            // review 33, finding 11).
            if (got.error.code == ECANCELED)
            {
                rec.ran = false;
                rec.end = ProcessEnd.cancelled;
                return TaskOutcome(Cancelled(CancelReason.interrupted));
            }
            rec.spawnError = got.error;
            rec.end = ProcessEnd.spawnFailed;
            return TaskOutcome(Failed(FailureReason.spawnFailed, got.error.code));
        }
        auto result = got.value;
        rec.end = result.end;
        rec.status = result.status;
        rec.usage = result.usage;
        rec.usageUnavailable = !result.usage.sampled;
        rec.memoryLimit = result.memoryLimitSet ? cfg.memoryMax : 0;
        rec.memoryLimitKilled = result.memoryLimitKilled;
        // A kill at its own limit fails the task even when the leader exited
        // zero: `memory.oom.group` killed the rest of its tree, whose output
        // and work are incomplete.
        if (result.memoryLimitKilled)
            return TaskOutcome(Failed(FailureReason.memoryLimit, result.status.code));
        final switch (result.end)
        {
            case ProcessEnd.exited:
                if (result.status.ok)
                    return TaskOutcome(Succeeded());
                return TaskOutcome(result.status.signaled
                    ? Failed(FailureReason.signal, result.status.code)
                    : Failed(FailureReason.exitStatus, result.status.code));
            case ProcessEnd.timedOut:
                return TaskOutcome(Failed(FailureReason.timeout));
            case ProcessEnd.cancelled:
                return TaskOutcome(Cancelled(CancelReason.interrupted));
            case ProcessEnd.spawnFailed:
                rec.spawnError = result.spawnError;
                return TaskOutcome(Failed(FailureReason.spawnFailed, result.spawnError.code));
        }
    }
}

// TDM20: the line a task killed at its own limit adds to its output.
private string killedLine(ulong limit, ulong peak) @safe pure nothrow
{
    import std.array : appender;
    import sparkles.base.text.writers : writeBytes;

    auto w = appender!string;
    w.put("killed at its memory limit of ");
    writeBytes(w, limit);
    w.put(" (peak ");
    writeBytes(w, peak);
    w.put(")");
    return w[];
}

/// TDM20: why the run `rec` records was killed at its own memory limit,
/// as its output says it: the limit and its peak. Meaningful when
/// `rec.memoryLimitKilled`.
string memoryLimitReason(const ref ProcessRecord rec) @safe pure nothrow
    => killedLine(rec.memoryLimit, rec.usage.peakCgroupMemoryBytes);

///
@("build_primitives.task.process.memoryLimitReason")
@safe unittest
{
    ProcessRecord rec;
    rec.memoryLimit = 512UL << 20;
    rec.memoryLimitKilled = true;
    rec.usage.peakCgroupMemoryBytes = 512UL << 20;
    assert(memoryLimitReason(rec) == "killed at its memory limit of 512.0MiB (peak 512.0MiB)");
}

/**
A task's sandbox directory relative to the run's root: each of its id's
segments as one directory (`test:sparkles.base:unittest` →
`test/sparkles.base/unittest`).

Within a segment, the characters that would change the path's shape are
percent-escaped: a separator (`/` → `%2F`, `\` → `%5C`), the escape itself
(`%` → `%25`), and a segment's final `.` (`%2E`), which Windows strips and
which would otherwise let `.` or `..` climb. So no component is empty, `.`
or `..`, none holds a separator on any platform, and a sandbox never leaves
its root. The map is injective — distinct ids never share a sandbox, and so
never truncate each other's spill file — and an ordinary id reads as itself.
(A case-insensitive file system still folds ids that differ only in case.)
*/
string sandboxPath(const TaskId id) @safe pure nothrow
{
    static immutable hexDigits = "0123456789ABCDEF";
    const text = id.text;
    auto path = new char[](0);
    path.reserve(text.length);
    foreach (i, c; text)
    {
        if (c == ':')
        {
            path ~= '/';
            continue;
        }
        const endsSegment = i + 1 == text.length || text[i + 1] == ':';
        if (c == '/' || c == '\\' || c == '%' || (c == '.' && endsSegment))
            path ~= ['%', hexDigits[c >> 4], hexDigits[c & 0xF]];
        else
            path ~= c;
    }
    return (() @trusted => cast(string) path)();
}

///
@("build_primitives.task.process.sandboxPath.staysUnderTheRoot")
@safe pure nothrow
unittest
{
    assert(sandboxPath(taskId("test", "sparkles.base", "unittest").value) == "test/sparkles.base/unittest");
    assert(sandboxPath(taskId("docs", "verify", "README.md", "readme_versions").value)
        == "docs/verify/README.md/readme_versions");
    assert(sandboxPath(taskId("docs", "verify", "docs/../x.md").value) == "docs/verify/docs%2F..%2Fx.md");
    assert(sandboxPath(taskId("a", "/abs").value) == "a/%2Fabs");
}

@("build_primitives.task.process.sandboxPath.noComponentClimbsUnderEitherSeparator")
@safe pure nothrow
unittest
{
    // A backslash is a separator on Windows, and a trailing dot vanishes
    // there: neither may produce a `.`/`..` component or an absolute path.
    foreach (segment; [`..\..\x`, `..`, `.`, `...`, `a\..`, `\\server\share`, `..\`])
    {
        const path = sandboxPath(taskId("docs", "verify", segment).value);
        size_t start;
        foreach (i; 0 .. path.length + 1)
        {
            if (i < path.length && path[i] != '/')
            {
                assert(path[i] != '\\', path);
                continue;
            }
            const component = path[start .. i];
            assert(component.length && component != "." && component != "..", path);
            start = i + 1;
        }
    }
    assert(sandboxPath(taskId("a", `..\..\x`).value) == "a/..%5C..%5Cx");
    assert(sandboxPath(taskId("a", "..").value) == "a/.%2E");
}

@("build_primitives.task.process.sandboxPath.distinctIdsGetDistinctDirectories")
@safe pure nothrow
unittest
{
    // A segment boundary and an in-segment separator must not meet in one
    // directory, or two tasks' spill files truncate each other.
    const string[][] ids = [["docs", "verify", "a/b"], ["docs", "verify", "a", "b"],
        ["docs", "verify", `a\b`], ["docs", "verify", "a%2Fb"], ["docs", "verify", "a%252Fb"],
        ["a", ".."], ["a", "."], ["a", "_"], ["a", "%2E"], ["a", "x."], ["a", "x"]];
    foreach (i, x; ids)
        foreach (y; ids[i + 1 .. $])
            assert(sandboxPath(taskId(x).value) != sandboxPath(taskId(y).value), sandboxPath(taskId(x).value));
}

/// `line` with every non-empty `secrets` value replaced by `<redacted>`.
string redact(scope const(char)[] line, scope const(string)[] secrets) @safe pure nothrow
{
    import std.array : replace;

    auto result = line.idup;
    foreach (secret; secrets)
        if (secret.length)
            result = result.replace(secret, "<redacted>");
    return result;
}

/**
What a redacted `value` is searched for in the child's output: the value,
and — since the child's output is framed into lines, so a multiline value
(a PEM key) never appears whole in one — each of its lines, a trailing `\r`
stripped, of at least `minLineNeedle` bytes. A shorter line (`}`, `{`, the
last few characters of a base64 body) holds too little of the secret to
hide, and as a needle it would mask that text in all of the child's output
(T14).
*/
private string[] redactionNeedles(string value) @safe pure nothrow
{
    enum minLineNeedle = 8;
    if (value.length == 0)
        return null;
    auto needles = [value];
    size_t start;
    bool multiline;
    foreach (i; 0 .. value.length + 1)
    {
        if (i < value.length && value[i] != '\n')
            continue;
        multiline |= i < value.length;
        auto line = value[start .. i];
        if (line.length && line[$ - 1] == '\r')
            line = line[0 .. $ - 1];
        if (multiline && line.length >= minLineNeedle)
            needles ~= line;
        start = i + 1;
    }
    return needles;
}

/// `secrets` ordered longest first, so `redact` replaces a whole value
/// before the lines it contains.
private string[] longestFirst(string[] secrets) @safe pure nothrow
{
    import std.algorithm.sorting : sort;

    secrets.sort!((a, b) => a.length > b.length);
    return secrets;
}

@("build_primitives.task.process.redactionNeedles.everyLineOfAMultilineValue")
@safe pure nothrow
unittest
{
    assert(redactionNeedles("hunter2") == ["hunter2"]);
    assert(redactionNeedles("") is null);
    const pem = "-----BEGIN-----\r\nc2VjcmV0Ym9keQ\r\n\r\n-----END-----\n";
    assert(redactionNeedles(pem) == [pem, "-----BEGIN-----", "c2VjcmV0Ym9keQ", "-----END-----"]);
    auto secrets = longestFirst(redactionNeedles(pem));
    assert(redact("x " ~ pem ~ " y", secrets) == "x <redacted> y", "the whole value before its lines");
    assert(redact("c2VjcmV0Ym9keQ", secrets) == "<redacted>");

    // A JSON key: its short lines are no needles, or every `}` the child
    // printed would be masked.
    const json = "{\n  \"private_key\": \"c2VjcmV0\"\n}\n";
    assert(redactionNeedles(json) == [json, `  "private_key": "c2VjcmV0"`]);
    const jsonSecrets = longestFirst(redactionNeedles(json));
    assert(redact("}", jsonSecrets) == "}");
    assert(redact(`  "private_key": "c2VjcmV0"`, jsonSecrets) == "<redacted>");
}

///
@("build_primitives.task.process.redact.masksEveryOccurrence")
@safe pure nothrow
unittest
{
    assert(redact("token=hunter2 again hunter2", ["hunter2"]) == "token=<redacted> again <redacted>");
    assert(redact("plain", ["", "x"]) == "plain");
}

// ─────────────────────────────────────────────────────────────────────────────
// Integration: real short-lived children under the executor
// ─────────────────────────────────────────────────────────────────────────────

// The children are `sh` scripts, the liveness probe is `kill(pid, 0)`, and
// the cross-worker test needs `LoopGroup`: POSIX only, to the end of the module.
version (Posix):

version (unittest)
{
    import std.algorithm.searching : canFind;

    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;

    import sparkles.build_primitives.task.action : EnvEntry;
    import sparkles.build_primitives.task.executor : ExecutorOptions, RunResult, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraph, TaskGraphBuilder;
    import sparkles.build_primitives.task.output : SpooledLine;

    private struct LiveRun
    {
        RunResult result;
        TaskEvent[] events;
        string[][] linesOf; // by task index
        bool[] unterminatedLast;
        ProcessEnd[] ends;
        bool[] spilled;
        size_t[] spooledLines;
        string[][] spooledText; // by task index, replayed from the spool
        ulong[] peaks;       // by task index: its run cgroup's `memory.peak` where it was accounted
        bool[] limitKilled;  // by task index: killed at its own memory limit (TDM20)
        ulong[] limits;      // by task index: the memory limit it ran under, zero for none
        bool[] whole;        // by task index: its spool holds every line, each whole (build-graph BGA7)
        bool[] spillOpen;    // by task index: its spill file still open once the run ended
    }

    private TaskNode processNode(string name, string[] argv, Duration timeout = Duration.zero,
        EnvEntry[] env = null) @safe pure nothrow
        => TaskNode(taskId(name).value, TaskKind.test, name, PresentationKey(0, name),
            ResourceClaim(1), TaskAction(ProcessAction(argv, env, null, StdinPolicy.empty, timeout)));

    private LiveRun runLive(TaskNode[] nodes, TaskEdge[] edges, ExecutorOptions options,
        string sandboxRoot = null, size_t budget = 1024 * 1024, uint memoryLimitFactor = 0,
        ulong memoryLimitFloor = 512UL << 20, InProcessHandler[string] handlers = null) @system
    {
        import sparkles.test_runner.skip : skipTest;
        TaskGraphBuilder b;
        foreach (n; nodes)
            b.add(n);
        foreach (e; edges)
            b.add(e);
        auto graph = b.build().value;

        Sched s;
        auto created = Sched.create(s, SchedOptions(), LoopConfig());
        if (created.hasError)
            skipTest("no Event Horizon backend: " ~ created.error.context);

        auto driver = ProcessDriver(ProcessDriverOptions(sandboxRoot: sandboxRoot,
            outputMemoryBudget: budget, terminateGrace: 200.msecs, sampleInterval: Duration.zero,
            memoryLimitFactor: memoryLimitFactor, memoryLimitFloor: memoryLimitFloor),
            graph.nodes.length);
        foreach (name, h; handlers)
            driver.register(name, h);
        MonotonicClock clock;
        EventChannel sink;
        LiveRun run;
        auto r = s.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawn(() {
                    for (;;)
                    {
                        auto e = sink.take(s);
                        if (e.hasError)
                            break;
                        run.events ~= e.value;
                    }
                });
                run.result = runGraph(s, clock, graph, driver, sink, options);
                sink.close();
            })(s);
        });
        assert(!r.hasError);
        run.linesOf = new string[][graph.nodes.length];
        run.unterminatedLast = new bool[graph.nodes.length];
        foreach (ref e; run.events)
            e.payload.match!(
                (TaskOutput o) {
                    run.linesOf[o.task.value] ~= e.text;
                    run.unterminatedLast[o.task.value] = o.unterminated;
                },
                (_) {});
        foreach (i; 0 .. graph.nodes.length)
        {
            const t = TaskIndex(cast(uint) i);
            run.ends ~= driver.record(t).end;
            run.spilled ~= driver.record(t).output.spilled;
            run.spooledLines ~= driver.record(t).output.lines;
            string[] spooled;
            driver.record(t).output.replay((const ref SpooledLine l) { spooled ~= l.text; });
            run.spooledText ~= spooled;
            run.peaks ~= driver.record(t).usage.peakCgroupMemoryBytes;
            run.limitKilled ~= driver.record(t).memoryLimitKilled;
            run.limits ~= driver.record(t).memoryLimit;
            run.whole ~= driver.record(t).output.whole;
            run.spillOpen ~= driver.record(t).output.spillOpen;
        }
        return run;
    }

    // Whether `pid` no longer exists (allowing a reparented zombie a moment
    // to be reaped by init).
    private bool processGone(int pid) @system
    {
        import core.stdc.errno : errno, ESRCH;
        import core.sys.posix.signal : kill;
        import core.thread : Thread;

        foreach (_; 0 .. 100)
        {
            if (kill(pid, 0) != 0 && errno == ESRCH)
                return true;
            Thread.sleep(20.msecs);
        }
        return false;
    }
}

/// TDM20: a task past its memory limit, twice its prediction, fails as a
/// memory-limit failure naming the limit, and one within it succeeds. The
/// limit needs a delegated memory controller, so the test re-runs itself
/// alone in a delegated user scope, and skips without one.
@("build_primitives.task.process.run.memoryLimitFailure")
@serial
@system
unittest
{
    version (linux)
    {
        import std.array : join;
        import std.algorithm.searching : canFind;
        import std.file : readText, thisExePath;
        import std.process : environment, execute;
        import sparkles.base.buffer : SharedBuffer;
        import sparkles.event_horizon.cgroup : delegateRuns;
        import sparkles.test_runner.skip : skipTest;

        enum marker = "SPARKLES_TASK_TEST_SCOPED";
        if (environment.get(marker, "") != "1")
        {
            string[] scopeArgs = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "--no-ask-password",
                "-p", "Delegate=yes"];
            typeof(execute(scopeArgs)) probe;
            try
                probe = execute(scopeArgs ~ ["--", "true"]);
            catch (Exception)
                return skipTest("no systemd-run here");
            if (probe.status != 0)
                return skipTest("systemd-run --user cannot make a delegated scope here");
            auto child = execute(scopeArgs ~ ["--", thisExePath, "--no-runner", "-i",
                "build_primitives.task.process.run.memoryLimitFailure"], [marker: "1"]);
            assert(child.status == 0, child.output);
            if (child.output.canFind("⊘ build_primitives.task.process.run.memoryLimitFailure"))
                return skipTest("no delegated memory controller here");
            assert(child.output.canFind("✓ build_primitives.task.process.run.memoryLimitFailure"), child.output);
            return;
        }
        SharedBuffer!(char, 256) parent;
        cast(void) delegateRuns(parent);
        string controllers;
        try
            controllers = parent.length ? readText("/sys/fs/cgroup" ~ parent[].idup ~ "/cgroup.subtree_control") : null;
        catch (Exception)
        {
        }
        if (!controllers.canFind("memory") || !controllers.canFind("pids"))
            return skipTest("no delegated memory controller here");
        auto big = processNode("big", ["sh", "-c", "x=$(head -c 268435456 /dev/zero | tr '\\0' a); echo ${#x}"]);
        big.resources.memoryBytes = 32UL << 20;
        big.resources.memoryMeasured = true;
        auto small = processNode("small", ["sh", "-c", "echo fits"]);
        small.resources.memoryBytes = 32UL << 20;
        small.resources.memoryMeasured = true;
        auto run = runLive([big, small], null, ExecutorOptions(capacity: 2), null, 1024 * 1024, 2, 0);
        assert(kindOf(run.result.outcomes[0]) == OutcomeKind.failed);
        assert(run.result.outcomes[0].match!((Failed f) => f.reason == FailureReason.memoryLimit, _ => false));
        assert(run.spooledText[0].canFind!(l => l.canFind("killed at its memory limit of 64.0MiB")), run.spooledText[0].join("|"));
        assert(kindOf(run.result.outcomes[1]) == OutcomeKind.succeeded);
    }
    else
    {
        import sparkles.test_runner.skip : skipTest;

        return skipTest("a memory limit per process is Linux's");
    }
}

/// TDM18, TDM20, the task-DAG PLAN's M7 gate: a fixture graph of processes
/// that each allocate and touch a known amount, run twice in a scope of known
/// size (1 GiB). The first run measures each one's peak in its run cgroup;
/// the second predicts it from that peak, as `ci` does (CIC23), under a
/// budget below the scope with limits at twice each prediction: the running
/// nodes' predictions never exceed the budget, the one larger than the budget
/// runs alone, and none is killed. The test re-runs itself alone in a
/// delegated user scope, and skips without one.
@("build_primitives.task.process.run.memoryAdmissionAcrossRuns")
@serial
@system
unittest
{
    version (linux)
    {
        import std.algorithm.iteration : splitter;
        import std.algorithm.searching : canFind, startsWith;
        import std.conv : text, to;
        import std.file : readText, thisExePath;
        import std.process : environment, execute;
        import std.string : strip;
        import sparkles.base.buffer : SharedBuffer;
        import sparkles.event_horizon.cgroup : delegateRuns;
        import sparkles.test_runner.skip : skipTest;

        enum name = "build_primitives.task.process.run.memoryAdmissionAcrossRuns";
        enum marker = "SPARKLES_TASK_TEST_SCOPED";
        enum ulong mib = 1UL << 20, scopeSize = 1024 * mib, budget = 256 * mib;
        if (environment.get(marker, "") != "1")
        {
            string[] scopeArgs = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "--no-ask-password",
                "-p", "Delegate=yes", "-p", text("MemoryMax=", scopeSize), "-p", "MemorySwapMax=0"];
            typeof(execute(scopeArgs)) probe;
            try
                probe = execute(scopeArgs ~ ["--", "true"]);
            catch (Exception)
                return skipTest("no systemd-run here");
            if (probe.status != 0)
                return skipTest("systemd-run --user cannot make a delegated scope here");
            auto child = execute(scopeArgs ~ ["--", thisExePath, "--no-runner", "-i", name], [marker: "1"]);
            assert(child.status == 0, child.output);
            if (child.output.canFind("⊘ " ~ name))
                return skipTest("no delegated memory controller here");
            assert(child.output.canFind("✓ " ~ name), child.output);
            return;
        }
        // The scope this process runs in, and its size, read before
        // `delegateRuns` moves this process to a leaf of its own.
        string own, scopeMax;
        try
        {
            foreach (line; readText("/proc/self/cgroup").strip.splitter('\n'))
                if (line.startsWith("0::"))
                    own = line["0::".length .. $];
            scopeMax = readText("/sys/fs/cgroup" ~ own ~ "/memory.max").strip;
        }
        catch (Exception)
            return skipTest("the scope's memory.max cannot be read here");
        SharedBuffer!(char, 256) parent;
        cast(void) delegateRuns(parent);
        string controllers;
        try
            controllers = parent.length ? readText("/sys/fs/cgroup" ~ parent[].idup ~ "/cgroup.subtree_control") : null;
        catch (Exception)
        {
        }
        if (!controllers.canFind("memory") || !controllers.canFind("pids"))
            return skipTest("no delegated memory controller here");
        assert(scopeMax == text(scopeSize), text(own, ": memory.max ", scopeMax));

        // Four that each touch a 64 MiB buffer, two or three of which fit the
        // budget together, and one of 320 MiB, larger than the budget. `dd`
        // reads /dev/zero into its whole buffer, over and over.
        TaskNode dd(string id, ulong size, uint count) => processNode(id,
            ["sh", "-c", text("dd if=/dev/zero of=/dev/null bs=", size / mib, "M count=", count, " 2>/dev/null")]);
        TaskNode[] fixture() => [dd("a", 64 * mib, 40), dd("b", 64 * mib, 40), dd("c", 64 * mib, 40),
            dd("d", 64 * mib, 40), dd("e", 320 * mib, 8)]; // in id order, as the graph holds them

        // The first run: nothing predicted, nothing limited; each peak measured.
        auto first = runLive(fixture, null, ExecutorOptions(capacity: 8));
        foreach (i, o; first.result.outcomes)
            assert(kindOf(o) == OutcomeKind.succeeded, text(i, ": ", o));
        if (first.peaks[0] == 0)
            return skipTest("no run cgroup's memory.peak here");
        foreach (i, size; [64, 64, 64, 64, 320])
            assert(first.peaks[i] >= size * mib && first.peaks[i] < (size + 64) * mib,
                text(i, ": a peak of ", first.peaks[i], " for ", size, " MiB touched"));

        // The second run predicts each from its peak, under the budget.
        auto nodes = fixture;
        foreach (i, ref n; nodes)
        {
            n.resources.memoryBytes = first.peaks[i];
            n.resources.memoryMeasured = true;
        }
        assert(nodes[4].resources.memoryBytes > budget && 2 * nodes[0].resources.memoryBytes <= budget);
        auto second = runLive(nodes, null, ExecutorOptions(capacity: 8, memoryBudget: budget), null, 1024 * 1024,
            2, 64 * mib);
        foreach (i, o; second.result.outcomes)
            assert(kindOf(o) == OutcomeKind.succeeded && !second.limitKilled[i], text(i, ": ", o));
        // Each ran under a limit of twice its prediction (TDM20).
        foreach (i, limit; second.limits)
            assert(limit == 2 * nodes[i].resources.memoryBytes, text(i, ": a limit of ", limit));
        // The running nodes' predictions, at every start: within the budget,
        // but for the large one, which starts and runs with nothing beside it.
        ulong running;
        size_t runningCount, most;
        bool bigRunning;
        foreach (ref e; second.events)
            e.payload.match!(
                (TaskStarted s) {
                    const i = s.task.value;
                    assert(!bigRunning, "nothing starts beside the node larger than the budget");
                    if (i == 4)
                    {
                        assert(runningCount == 0, "the node larger than the budget starts alone");
                        bigRunning = true;
                    }
                    running += nodes[i].resources.memoryBytes;
                    ++runningCount;
                    most = runningCount > most ? runningCount : most;
                    assert(i == 4 || running <= budget, text("predicted ", running, " running, over ", budget));
                },
                (TaskFinished f) {
                    running -= nodes[f.task.value].resources.memoryBytes;
                    --runningCount;
                    if (f.task.value == 4)
                        bigRunning = false;
                },
                (_) {});
        assert(most >= 2, "the budget admits several of the small ones at once");
    }
    else
    {
        import sparkles.test_runner.skip : skipTest;

        return skipTest("a memory limit per process is Linux's");
    }
}

@("build_primitives.task.process.run.exitStatusesArgvAndFraming")
@serial
@system
unittest
{
    auto run = runLive([
        processNode("a-ok", ["sh", "-c", `printf '%s|' "$@"; printf '\n'; printf 'last'`, "sh", "a b", "", `c"d`]),
        processNode("b-exit", ["sh", "-c", "echo out; echo err >&2; exit 3"]),
        processNode("c-signal", ["sh", "-c", "kill -9 $$"]),
        processNode("d-spawn", ["/nonexistent/sparkles-ci-no-such-program"]),
    ], null, ExecutorOptions(capacity: 4));

    // Argument boundaries survive: an embedded space, an empty argument, a quote.
    assert(run.linesOf[0] == [`a b||c"d|`, "last"]);
    assert(run.unterminatedLast[0], "a final fragment without a newline is marked once");
    assert(kindOf(run.result.outcomes[0]) == OutcomeKind.succeeded);

    assert(run.result.outcomes[1] == TaskOutcome(Failed(FailureReason.exitStatus, 3)));
    assert(run.linesOf[1].length == 2);
    assert(run.result.outcomes[2] == TaskOutcome(Failed(FailureReason.signal, 9)));
    assert(kindOf(run.result.outcomes[3]) == OutcomeKind.failed);
    run.result.outcomes[3].match!((Failed f) { assert(f.reason == FailureReason.spawnFailed); }, (_) {});
    assert(run.ends[3] == ProcessEnd.spawnFailed);
    assert(run.result.exitCode == 1);
}

@("build_primitives.task.process.run.timeoutAndRedaction")
@serial
@system
unittest
{
    auto run = runLive([
        processNode("a-slow", ["sleep", "30"], 100.msecs),
        processNode("b-secret", ["sh", "-c", `echo "token=$GH_TOKEN"`], Duration.zero,
            [EnvEntry("GH_TOKEN", "hunter2", redacted: true), EnvEntry("PLAIN", "visible")]),
    ], null, ExecutorOptions(capacity: 2));
    assert(run.result.outcomes[0] == TaskOutcome(Failed(FailureReason.timeout)));
    assert(run.ends[0] == ProcessEnd.timedOut);
    assert(run.linesOf[1] == ["token=<redacted>"], "the child got the value; ci never shows it");
    foreach (ref e; run.events)
        assert(!e.text.canFind("hunter2"));
}

@("build_primitives.task.process.run.multilineRedactedValueNeverAppears")
@serial
@system
unittest
{
    import std.conv : text;

    // A PEM-like value printed line by line: no single line holds the whole
    // value, so each of its lines must be masked on its own (TDM4).
    const key = "-----BEGIN TEST KEY-----\nc2VjcmV0LWJvZHktbGluZQ\r\n-----END TEST KEY-----";
    auto run = runLive([
        processNode("pem", ["sh", "-c", `printf '%s\n' "$KEY"; echo done`], Duration.zero,
            [EnvEntry("KEY", key, redacted: true)]),
    ], null, ExecutorOptions(capacity: 1));
    assert(kindOf(run.result.outcomes[0]) == OutcomeKind.succeeded);
    // The framing drops the CR of a CRLF line; the needle dropped it too.
    assert(run.linesOf[0] == ["<redacted>", "<redacted>", "<redacted>", "done"], text(run.linesOf[0]));
    assert(run.spooledText[0] == run.linesOf[0]);
    foreach (piece; ["-----BEGIN TEST KEY-----", "c2VjcmV0LWJvZHktbGluZQ", "-----END TEST KEY-----"])
        foreach (ref e; run.events)
            assert(!e.text.canFind(piece), e.text);
}

@("build_primitives.task.process.run.failFastTearsDownTheTree")
@serial
@system
unittest
{
    // b's shell prints its background grandchild's pid, then waits on it;
    // a's failure cancels b, whose whole process group must go.
    auto run = runLive([
        processNode("a-fail", ["sh", "-c", "sleep 0.3; exit 1"]),
        processNode("b-tree", ["sh", "-c", "sleep 30 & echo $!; wait"]),
        processNode("c-later", ["true"]),
    ], [TaskEdge(taskId("b-tree").value, taskId("c-later").value, EdgeCondition.onSuccess,
        EdgeReason.packageDependency)], ExecutorOptions(capacity: 4, failFast: true));

    import std.conv : to;

    assert(run.result.outcomes[0] == TaskOutcome(Failed(FailureReason.exitStatus, 1)));
    assert(run.result.outcomes[1] == TaskOutcome(Cancelled(CancelReason.interrupted)));
    assert(run.ends[1] == ProcessEnd.cancelled);
    assert(kindOf(run.result.outcomes[2]) == OutcomeKind.cancelled);
    assert(run.linesOf[1].length == 1);
    assert(processGone(run.linesOf[1][0].to!int), "the cancelled task's grandchild survived");
}

@("build_primitives.task.process.run.largeOutputSpillsToTheSandbox")
@serial
@system
unittest
{
    import std.file : exists;
    import std.path : buildPath;
    import sparkles.test_utils.tmpfs : TmpFS;

    auto tmp = TmpFS.create();
    auto run = runLive([processNode("big", ["sh", "-c", "i=0; while [ $i -lt 5000 ]; do echo line$i; i=$((i+1)); done"])],
        null, ExecutorOptions(capacity: 1), tmp.dir, 4096);
    assert(kindOf(run.result.outcomes[0]) == OutcomeKind.succeeded);
    assert(run.linesOf[0].length == 5000);
    assert(run.spilled[0] && run.spooledLines[0] == 5000);
    assert(tmp.dir.buildPath("big", "output.log").exists);
}

/// The production shape across workers: process tasks run on worker 0, the
/// plain reporter consumes their events on worker 1 through `EventChannel`.
@("build_primitives.task.process.run.reporterOnAnotherWorker")
@serial
@system
unittest
{
    import sparkles.test_runner.skip : skipTest;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import std.array : appender;
    import std.typecons : No;

    import sparkles.event_horizon.group : LoopGroup, LoopGroupConfig, RootScope, Topology;
    import sparkles.event_horizon.sched : currentScheduler;
    import sparkles.build_primitives.task.reporter : consumeEvents;
    import sparkles.build_primitives.task.reporter_plain : PlainOptions, PlainReporter;

    LoopGroupConfig cfg;
    cfg.topology = Topology.threadPerCore;
    cfg.workers = 2;
    cfg.pinToCpu = No.pinToCpu;
    LoopGroup group;
    auto started = LoopGroup.start(group, cfg);
    if (started.hasError)
        return skipTest("no two-worker loop group: " ~ started.error.context);
    scope (exit)
        cast(void) group.shutdown();

    TaskGraphBuilder b;
    b.add(processNode("a", ["sh", "-c", "echo a1; echo a2"]));
    b.add(processNode("b", ["sh", "-c", "echo b1 >&2; exit 4"]));
    b.add(processNode("c", ["true"]));
    b.add(TaskEdge(taskId("a").value, taskId("c").value, EdgeCondition.onSuccess,
        EdgeReason.packageDependency));
    const graph = b.build().value;

    auto channel = new EventChannel;
    auto driver = ProcessDriver(ProcessDriverOptions(sampleInterval: Duration.zero), graph.nodes.length);
    auto w = appender!string;
    auto reporter = PlainReporter!(typeof(w))(&w, &graph, PlainOptions(timings: false));
    RunResult result;
    shared Thread executorThread, reporterThread;

    group.runEach((uint id, ref RootScope root, ref env) {
        ref Sched s = currentScheduler();
        if (id == 0)
        {
            atomicStore(executorThread, cast(shared) Thread.getThis());
            MonotonicClock clock;
            result = runGraph(s, clock, graph, driver, *channel, ExecutorOptions(capacity: 2));
            channel.close();
        }
        else
        {
            atomicStore(reporterThread, cast(shared) Thread.getThis());
            consumeEvents(s, *channel, reporter);
        }
    });

    assert(atomicLoad(executorThread) !is atomicLoad(reporterThread), "two workers, two threads");
    assert(result.exitCode == 1);
    assert(w[] ==
        "[a stdout] a1\n"
        ~ "[a stdout] a2\n"
        ~ "a: succeeded\n"
        ~ "[b stderr] b1\n"
        ~ "b: failed: exit-status 4\n"
        ~ "c: succeeded\n"
        ~ "summary: 3 tasks: 2 succeeded, 1 failed, 0 degraded, 0 skipped, 0 blocked, 0 unneeded, 0 cancelled\n"
        ~ "failed: b\n"
        ~ "exit: 1\n", w[]);
}

/// TDM20: an in-process action is told its processes' limit, and one that
/// reports them killed at it fails as a memory-limit failure naming it, its
/// peak recorded, whatever outcome it returned.
@("build_primitives.task.process.run.inProcessMemoryLimit")
@system
unittest
{
    import std.algorithm.searching : canFind;

    auto node(string name) => TaskNode(taskId(name).value, TaskKind.test, name, PresentationKey(0, name),
        ResourceClaim(1), TaskAction(InProcessAction("leg", [name])));
    auto killed = node("a-killed");
    killed.resources.memoryBytes = 1UL << 30;
    killed.resources.memoryMeasured = true;
    auto fits = node("b-fits");
    fits.resources.memoryBytes = 1UL << 30;
    fits.resources.memoryMeasured = true;
    ulong[string] told;
    TaskOutcome leg(ref TaskContext!Sched ctx, const ref InProcessAction a)
    {
        told[a.arguments[0]] = ctx.memoryLimit;
        ctx.memoryPeak = 3UL << 30;
        ctx.memoryLimitSet = true;
        ctx.memoryLimitKilled = a.arguments[0] == "a-killed";
        return TaskOutcome(Succeeded());
    }
    auto run = runLive([killed, fits], null, ExecutorOptions(capacity: 2), null, 1024 * 1024, 2, 512UL << 20,
        ["leg": &leg]);
    assert(told["a-killed"] == 2UL << 30 && told["b-fits"] == 2UL << 30, "twice the prediction");
    assert(run.result.outcomes[0].match!((Failed f) => f.reason == FailureReason.memoryLimit, _ => false));
    assert(run.linesOf[0].canFind!(l => l.canFind("killed at its memory limit of 2.0GiB (peak 3.0GiB)")));
    // What an in-process action says is kept as a process's lines are
    // (build-graph BGA7; agy review 27, finding 9).
    assert(run.spooledText[0].canFind!(l => l.canFind("killed at its memory limit")));
    assert(kindOf(run.result.outcomes[1]) == OutcomeKind.succeeded);
}

/// build-graph BGA7 (codex review 27, finding 3): a line the framer cuts at
/// its cap leaves the task's spool partial, said, so no build publishes it
/// as the task's whole output; a task whose lines all arrived is whole.
@("build_primitives.task.process.run.aCutLineLeavesTheSpoolPartial")
@serial
@system
unittest
{
    auto run = runLive([
        processNode("a-long", ["sh", "-c", `head -c 1100000 /dev/zero | tr '\0' a; echo; echo after`]),
        processNode("b-short", ["sh", "-c", "echo fine"]),
    ], null, ExecutorOptions(capacity: 2), null, 4 * 1024 * 1024); // room for the cut line
    assert(kindOf(run.result.outcomes[0]) == OutcomeKind.succeeded);
    assert(run.spooledText[0].length == 2 && run.spooledText[0][1] == "after");
    assert(!run.whole[0], "a line cut at the framer's cap was kept as whole");
    assert(run.whole[1]);
}

/// TDM14 (codex review 32, finding 12): an in-process action's line past a
/// process framer's cap is kept as its head, and the spool says it was cut,
/// so no line is held whole past that bound, spill file or none.
@("build_primitives.task.process.run.aHandlersLongLineIsCut")
@system
unittest
{
    enum cap = SupervisedProcessConfig.init.maxLineBytes;
    auto n = TaskNode(taskId("a-long").value, TaskKind.test, "a-long", PresentationKey(0, "a-long"),
        ResourceClaim(1), TaskAction(InProcessAction("long", ["a-long"])));
    TaskOutcome long_(ref TaskContext!Sched ctx, const ref InProcessAction)
    {
        auto line = new char[](cap + 10);
        line[] = 'a';
        ctx.output(OutputStream.stderr, line, false);
        ctx.output(OutputStream.stderr, "short", false);
        return TaskOutcome(Succeeded());
    }
    auto run = runLive([n], null, ExecutorOptions(capacity: 1), null, 4 * cap, 0, 512UL << 20,
        ["long": &long_]);
    assert(kindOf(run.result.outcomes[0]) == OutcomeKind.succeeded);
    assert(run.spooledText[0].length == 2 && run.spooledText[0][1] == "short");
    assert(run.spooledText[0][0].length == cap, "a handler's line was kept past the cap");
    assert(!run.whole[0], "a line cut at the cap was kept as whole");
    // Reported as it is kept: its event holds the head, never the whole
    // line (codex review 33, finding 11; agy review 33, finding 20).
    assert(run.linesOf[0].length == 2 && run.linesOf[0][1] == "short");
    assert(run.linesOf[0][0].length == cap, "a handler's line was reported past the cap");
}

/// TDM14 (codex review 33, finding 11): a process's line its redaction
/// lengthens past the framer's cap, a short value written many times, is
/// kept and reported as its head, and the spool says it was cut.
@("build_primitives.task.process.run.aLineRedactionLengthensIsCut")
@serial
@system
unittest
{
    import std.conv : text;

    enum cap = SupervisedProcessConfig.init.maxLineBytes;
    // 200 KiB of `s`, each `<redacted>` once redacted: 2 MiB.
    auto run = runLive([
        processNode("a-secret", ["sh", "-c", `head -c 204800 /dev/zero | tr '\0' s; echo; echo after`],
            Duration.zero, [EnvEntry("ONE", "s", redacted: true)]),
    ], null, ExecutorOptions(capacity: 1), null, 8 * cap);
    assert(kindOf(run.result.outcomes[0]) == OutcomeKind.succeeded);
    assert(run.spooledText[0].length == 2 && run.spooledText[0][1] == "after", text(run.spooledText[0].length));
    assert(run.spooledText[0][0].length == cap, text("a redacted line was kept past the cap: ",
        run.spooledText[0][0].length));
    assert(run.linesOf[0].length == 2 && run.linesOf[0][0].length == cap, "a redacted line was reported past the cap");
    assert(!run.whole[0], "a line cut at the cap was kept as whole");
}

/// build-graph BGS5 (agy review 33, finding 11): a process action
/// cancelled before its process exists, refused at the run cgroup's
/// blocking call, is cancelled: never a spawn that failed.
version (linux)
@("build_primitives.task.process.runApart.cancelledBeforeTheSpawnIsCancelled")
@system
unittest
{
    import std.conv : text;
    import sparkles.event_horizon.cause : Interrupt, InterruptKind, interruptFiber;
    import sparkles.test_runner.skip : skipTest;

    Sched s;
    auto created = Sched.create(s, SchedOptions(), LoopConfig());
    if (created.hasError)
        skipTest("no Event Horizon backend: " ~ created.error.context);
    auto node = processNode("a-never", ["true"]);
    auto action = ProcessAction(["true"], null, null, StdinPolicy.empty, Duration.zero);
    auto driver = ProcessDriver(ProcessDriverOptions(sampleInterval: Duration.zero), 1);
    TaskOutcome outcome;
    ProcessRecord rec;
    auto r = s.run(() {
        interruptFiber(s.currentContext(), Interrupt(InterruptKind.cancelled));
        TaskContext!Sched ctx;
        ctx.exec = &s;
        ctx.node = &node;
        outcome = driver.runApart(ctx, action, rec, null);
    });
    assert(!r.hasError);
    assert(outcome == TaskOutcome(Cancelled(CancelReason.interrupted)), text(outcome));
    assert(rec.end == ProcessEnd.cancelled && !rec.ran, text(rec.end));
}

/// build-graph BGA7 (agy review 28, finding 7): an in-process action that
/// spills and then throws leaves no spill file open: its spool is closed
/// however its handler ends.
@("build_primitives.task.process.run.aThrowingHandlerClosesItsSpill")
@system
unittest
{
    import sparkles.test_utils.tmpfs : TmpFS;

    auto tmp = TmpFS.create();
    auto n = TaskNode(taskId("a-throws").value, TaskKind.test, "a-throws", PresentationKey(0, "a-throws"),
        ResourceClaim(1), TaskAction(InProcessAction("throws", ["a-throws"])));
    TaskOutcome throws(ref TaskContext!Sched ctx, const ref InProcessAction)
    {
        foreach (_; 0 .. 8)
            ctx.output(OutputStream.stderr, "a line past the budget", false);
        throw new Exception("the handler failed");
    }
    auto run = runLive([n], null, ExecutorOptions(capacity: 1), tmp.dir, 16, 0, 512UL << 20,
        ["throws": &throws]);
    assert(kindOf(run.result.outcomes[0]) != OutcomeKind.succeeded);
    assert(run.spilled[0], "the lines did not spill");
    assert(!run.spillOpen[0], "a throwing handler left its spill file open");
}
