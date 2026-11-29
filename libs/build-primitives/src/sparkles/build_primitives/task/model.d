/++
The task vocabulary ([SPEC TDM1–TDM14](../../../../../../docs/specs/build-primitives/task-dag/SPEC.md)):
task ids, nodes, edges, resource and file claims, outcomes, and events.

This module is a leaf: beside Phobos and `sparkles:base` it imports only the
action vocabulary ($(MREF sparkles,build_primitives,task,action)) and the
fileset handle a read claim is
([design BGW16](../../../../../../docs/specs/build-primitives/build-graph/fileset-native-workspace.md)).
It knows no command, executor, reporter, Event Horizon, or UI module.

Within a validated graph a task is referred to by its $(LREF TaskIndex) — its
position in presentation order. Outcomes and events carry indices rather than
ids, so they hold no pointers: a `SumType` of pointer-free members stays
`@safe` to assign, and an event can cross a channel without borrowing.
+/
module sparkles.build_primitives.task.model;

import core.time : Duration, MonoTime;
import std.range.primitives : put;
import std.sumtype : match, SumType;

import sparkles.base.expected : Expected, err, ok;
import sparkles.base.text.errors : NoGcHook;

import sparkles.base.text.case_style : CaseStyle;
import sparkles.base.text.wire_names : AnyFormat, WireCase;

public import sparkles.build_primitives.task.action : TaskAction;
public import sparkles.build_primitives.fileset.value : Fileset;

/**
A fallible planning result: `Expected` under `NoGcHook`, so `value` and
`error` stay `pure nothrow` and reading the wrong side asserts.
*/
alias PlanExpected(T, E) = Expected!(T, E, NoGcHook);

/// `ok`/`err` for $(LREF PlanExpected).
PlanExpected!(T, E) planOk(E, T)(T value) => ok!(E, NoGcHook)(value);

/// ditto
PlanExpected!(T, E) planErr(T, E)(E error) => err!(T, NoGcHook)(error);

// ─────────────────────────────────────────────────────────────────────────────
// Identity
// ─────────────────────────────────────────────────────────────────────────────

/**
A task's stable, printable identity: `:`-separated segments derived from
semantic identity — `test:sparkles.base:unittest`,
`docs:verify:README.md:readme_versions`.

It never contains a memory address, random number, temporary path, or
discovery index ([SPEC TDM1]). Ids order by their text.
*/
struct TaskId
{
    private string text_;

    /// The id's text.
    string text() const @safe pure nothrow @nogc => text_;

    /// Whether this is the `.init` (empty) id.
    bool empty() const @safe pure nothrow @nogc => text_.length == 0;

    int opCmp(const TaskId rhs) const @safe pure nothrow @nogc
        => text_ < rhs.text_ ? -1 : text_ > rhs.text_;

    bool opEquals(const TaskId rhs) const @safe pure nothrow @nogc => text_ == rhs.text_;

    size_t toHash() const @safe pure nothrow => hashOf(text_);

    void toString(Writer)(ref Writer w) const => put(w, text_);
}

/// Why a segment list is not a valid $(LREF TaskId).
@WireCase(CaseStyle.kebabCase)
enum TaskIdError
{
    noSegments,   /// no segment at all
    emptySegment, /// a segment is empty
    reservedChar, /// a segment holds `:`, whitespace, or a control character
}

/**
Joins `segments` into a $(LREF TaskId). A segment may hold any character but
`:`, whitespace, and control characters; a package's qualified name is a
segment once passed through $(LREF qualifiedNameSegment).
*/
PlanExpected!(TaskId, TaskIdError) taskId(scope const(char[])[] segments...) @safe pure nothrow
{
    if (segments.length == 0)
        return planErr!TaskId(TaskIdError.noSegments);
    size_t length = segments.length - 1;
    foreach (segment; segments)
    {
        if (segment.length == 0)
            return planErr!TaskId(TaskIdError.emptySegment);
        foreach (c; segment)
            if (c == ':' || c <= ' ' || c == '\x7f')
                return planErr!TaskId(TaskIdError.reservedChar);
        length += segment.length;
    }
    auto text = new char[length];
    size_t at;
    foreach (i, segment; segments)
    {
        if (i)
            text[at++] = ':';
        text[at .. at + segment.length] = segment[];
        at += segment.length;
    }
    return planOk!TaskIdError(TaskId(() @trusted { return cast(string) text; }()));
}

///
@("build_primitives.task.model.taskId.formatting")
@safe pure nothrow
unittest
{
    assert(taskId("test", qualifiedNameSegment("sparkles:base"), "unittest").value.text
        == "test:sparkles.base:unittest");
    assert(taskId("docs", "verify", "README.md", "readme_versions").value.text
        == "docs:verify:README.md:readme_versions");
    assert(taskId("plan").value.text == "plan");

    assert(taskId().error == TaskIdError.noSegments);
    assert(taskId("test", "").error == TaskIdError.emptySegment);
    assert(taskId("test", "sparkles:base").error == TaskIdError.reservedChar);
    assert(taskId("a b").error == TaskIdError.reservedChar);
    assert(taskId("a\tb").error == TaskIdError.reservedChar);

    assert(taskId("a", "b").value < taskId("a", "c").value);
    assert(taskId("a", "b").value == taskId("a", "b").value);
}

/// A qualified package name as one id segment: `sparkles:base` →
/// `sparkles.base`. Package names never contain `.`, so the map is
/// injective.
string qualifiedNameSegment(scope const(char)[] qualifiedName) @safe pure nothrow
{
    auto segment = qualifiedName.dup;
    foreach (ref c; segment)
        if (c == ':')
            c = '.';
    return (() @trusted => cast(string) segment)();
}

/**
A task's position in a validated graph's presentation order. Outcomes and
events refer to tasks by index; the graph maps an index back to its node.
*/
struct TaskIndex
{
    uint value = uint.max; ///

    /// Whether this names a task (the `.init` index names none).
    bool valid() const @safe pure nothrow @nogc => value != uint.max;

    int opCmp(const TaskIndex rhs) const @safe pure nothrow @nogc
        => value < rhs.value ? -1 : value > rhs.value;
}

// ─────────────────────────────────────────────────────────────────────────────
// Nodes
// ─────────────────────────────────────────────────────────────────────────────

/// The class of work a node performs; decides its default claim.
@WireCase(CaseStyle.kebabCase)
enum TaskKind
{
    plan,        /// a planning step: discovery, selection, a marker scan
    scan,        /// a pure scan, parse, or git query
    build,       /// `dub build` of a package
    test,        /// ordinary `dub test` of a package (a coverage attempt too)
    specialTest, /// an extracted `--better-c` or `--wasm` test
    example,     /// one standalone or markdown D example build/run
    classify,    /// a package-result classification
    reduce,      /// a reducer: coverage merge, file verdict, aggregation
    rewrite,     /// a mutating documentation rewrite
    fetch,       /// a network request
    report,      /// a final report or summary
    cleanup,     /// idempotent cleanup under cancellation protection
}

/**
Where a node sits in dry-run output, buffered replay, failure replay, and
summaries ([SPEC TDM2]): command phase, then package/file key, then work-kind
key, then within-owner ordinal, compared in that order.
*/
struct PresentationKey
{
    uint phase;   ///
    string owner; /// the package id or repository-relative file path
    uint work;    ///
    uint ordinal; ///

    int opCmp(const PresentationKey rhs) const @safe pure nothrow @nogc
    {
        if (phase != rhs.phase)
            return phase < rhs.phase ? -1 : 1;
        if (owner != rhs.owner)
            return owner < rhs.owner ? -1 : 1;
        if (work != rhs.work)
            return work < rhs.work ? -1 : 1;
        return ordinal < rhs.ordinal ? -1 : ordinal > rhs.ordinal;
    }
}

/**
What a node holds while it runs ([SPEC TDM7]). The executor admits a node only
when every exclusive key is free, no node whose file claims conflict with its
own is running (TDM15), and `jobsWeight` tokens are available.
*/
struct ResourceClaim
{
    uint jobsWeight = 1;    /// >= 1 for runnable work
    /// The predicted peak, in bytes: admission's second dimension when the
    /// run has a memory budget (TDM18), and the base of a process's memory
    /// limit (TDM20). Zero predicts nothing.
    ulong memoryBytes;
    /// Resources that are not files: `coverage-publish`, a publication slot.
    /// A file is claimed by $(LREF FileClaims).
    string[] exclusiveKeys;
    /// Whether `memoryBytes` is a recorded peak rather than a kind's
    /// default: only a measured prediction sets a limit below the run's
    /// ceiling (TDM20).
    bool memoryMeasured;
    /// How long the node is predicted to run: what its chain to the end of
    /// the graph is measured in when admission orders the ready nodes
    /// (TDM8). Zero predicts nothing, and the node counts as one second.
    Duration predictedDuration;
    /// The threads the node runs, which may exceed the tokens it claims: a
    /// test leg's workers use their threads in bursts (TDM10). Zero runs as
    /// many as its weight. What a run's thread budget bounds.
    uint threads;
    /// What the node is charged of the memory budget while it runs, when it
    /// is more than `memoryBytes` (TDM18): a conservative charge for a node
    /// on a kind's default, so a burst of them does not start together on a
    /// low prediction, nor refill the budget as their first samples arrive.
    /// Zero charges `memoryBytes`.
    ulong coldBytes;
    /// The node first looks up a stored result, holding its keys and file
    /// claims but none of its tokens, threads or memory (TDM7): its claim is
    /// charged only when its driver says it executes
    /// (`TaskContext.execute`), so a run whose lookups hit charges nothing.
    bool lookupFirst;

    /// The weight actually taken from `capacity` tokens: a claim larger than
    /// the capacity is clamped, so it runs alone rather than deadlocking.
    uint admittedWeight(uint capacity) const @safe pure nothrow @nogc
        => jobsWeight < capacity ? jobsWeight : capacity;

    /// The threads taken from a thread `budget`: `threads`, else the weight,
    /// clamped to the budget so a claim above it runs alone.
    uint admittedThreads(uint budget) const @safe pure nothrow @nogc
    {
        const t = threads ? threads : jobsWeight;
        return t < budget ? t : budget;
    }
}

/**
The default claim for a `kind` of work ([SPEC TDM9]'s weight table). A
compiler-bearing node weighs 2; everything else 1. A mutating rewrite also
states the file it writes, in $(LREF FileClaims). Package overrides (a
DMD-frontend-heavy package weighs 4) are the planner's.
*/
ResourceClaim defaultClaim(TaskKind kind) @safe pure nothrow @nogc
{
    final switch (kind)
    {
        case TaskKind.build:
        case TaskKind.test:
        case TaskKind.specialTest:
        case TaskKind.example:
            return ResourceClaim(jobsWeight: 2);
        case TaskKind.plan:
        case TaskKind.scan:
        case TaskKind.classify:
        case TaskKind.reduce:
        case TaskKind.rewrite:
        case TaskKind.fetch:
        case TaskKind.report:
        case TaskKind.cleanup:
            return ResourceClaim(jobsWeight: 1);
    }
}

@("build_primitives.task.model.ResourceClaim.defaultsAndClamp")
@safe pure nothrow
unittest
{
    assert(defaultClaim(TaskKind.test).jobsWeight == 2);
    assert(defaultClaim(TaskKind.scan).jobsWeight == 1);

    const heavy = ResourceClaim(jobsWeight: 4);
    assert(heavy.admittedWeight(8) == 4);
    assert(heavy.admittedWeight(3) == 3, "a claim over capacity runs alone");
}

/// Whether a node's failure is authoritative.
@WireCase(CaseStyle.kebabCase)
enum FailurePolicy
{
    /// A failure is the package's or file's result and may trigger fail-fast.
    authoritative,
    /// A failure is classified by a later node (a coverage attempt whose
    /// plain retry decides): it never triggers fail-fast ([SPEC TDC4]).
    provisional,
}

/// What the reporter keeps of a node's output.
@WireCase(CaseStyle.kebabCase)
enum OutputPolicy
{
    /// Buffer the output and replay it as the node's block.
    replay,
    /// Keep a bounded tail, shown only if the node does not succeed.
    tailOnFailure,
    /// As `tailOnFailure`, but a success shows its last line: the summary a
    /// test run ends with.
    lastLineOnSuccess,
    /// The node writes nothing worth showing (a pure reducer).
    none,
}

/**
A file or a directory tree a node writes ([TDM15]; design BGW16): the two
forms an action's declared outputs take. `path` is relative to the worktree
root: no leading or trailing `/`, no empty, `.` or `..` segment.
*/
struct WriteClaim
{
    string path; ///
    bool tree;   /// the directory `path` and everything beneath it
}

/**
The files a node reads and writes ([TDM15]; design BGW16). `reads` is a
fileset of the graph's arena ($(REF TaskGraphBuilder.files,
sparkles,build_primitives,task,graph)); `Fileset.init` states nothing. A
node that states nothing at all is treated as before file claims: it
conflicts with nothing and is never fresh.
*/
struct FileClaims
{
    Fileset reads;       ///
    WriteClaim[] writes; ///

    /// Whether the node states any file.
    bool any() const @safe pure nothrow @nogc => reads.valid || writes.length > 0;
}

/// A unit of work in a task graph ([SPEC TDM1–TDM3]).
struct TaskNode
{
    TaskId id;                   ///
    TaskKind kind;               ///
    string label;                /// a short human label
    PresentationKey order;       ///
    ResourceClaim resources;     ///
    TaskAction action;           ///
    FailurePolicy failurePolicy; ///
    OutputPolicy outputPolicy;   ///
    FileClaims files;            /// what the node reads and writes (TDM15)
}

// ─────────────────────────────────────────────────────────────────────────────
// Edges
// ─────────────────────────────────────────────────────────────────────────────

/// When an edge lets its dependent start ([SPEC TDM5]).
@WireCase(CaseStyle.kebabCase)
enum EdgeCondition
{
    /// The prerequisite succeeded, was degraded, or was skipped.
    onSuccess,
    /// The prerequisite failed: a fallback.
    onFailure,
    /// The prerequisite reached any outcome but cancellation: a reducer.
    onCompletion,
    /// The prerequisite reached any outcome at all: cleanup.
    always,
}

/// Why an edge exists; shown by a dry run.
@WireCase(CaseStyle.kebabCase)
enum EdgeReason
{
    packageDependency, /// the dependent package depends on the prerequisite
    planning,          /// a planning step feeds the work it planned
    coverageFallback,  /// a plain retry of a failed coverage attempt
    classification,    /// an attempt feeds its package's classification
    reduction,         /// a result feeds a reducer
    publication,       /// a reducer feeds its atomic write
    summary,           /// a result feeds the run summary
    reuse,             /// the dependent's result is expected to be the prerequisite's, from the store
    cleanup,           /// work feeds its cleanup
}

/// A directed edge: `dependent` waits on `prerequisite` under `condition`.
struct TaskEdge
{
    TaskId prerequisite;     ///
    TaskId dependent;        ///
    EdgeCondition condition; ///
    EdgeReason reason;       ///
}

// ─────────────────────────────────────────────────────────────────────────────
// Outcomes
// ─────────────────────────────────────────────────────────────────────────────

/// Authoritative work completed and its contract holds.
struct Succeeded
{
}

/// Why a task failed.
@WireCase(CaseStyle.kebabCase)
enum FailureReason
{
    exitStatus,  /// the process exited nonzero
    signal,      /// the process was killed by a signal
    timeout,     /// the action exceeded its timeout
    spawnFailed, /// the process, or the task's fiber (`ENOBUFS`), could not start
    planning,    /// a planning node found an error (a missing selected file)
    contract,    /// an in-process action's contract does not hold
    memoryLimit, /// the process was killed at its own memory limit (TDM20)
}

/// Work ran, or could not start, and its authoritative contract does not hold.
struct Failed
{
    FailureReason reason; ///
    /// The exit status or signal number, when `reason` has one.
    int status;
}

/// Why work was excluded.
@WireCase(CaseStyle.kebabCase)
enum SkipReason
{
    platform,  /// the host does not satisfy the package's or file's platforms
    directive, /// a source directive excluded it
}

/// A declared eligibility rule excluded the work.
struct Skipped
{
    SkipReason reason; ///
}

/// Why work was cancelled.
@WireCase(CaseStyle.kebabCase)
enum CancelReason
{
    notAdmitted, /// pending when admission closed
    interrupted, /// running when its scope was cancelled
}

/// Work was admitted or pending but interrupted by fail-fast, signal, or
/// shutdown. Adds no failure of its own.
struct Cancelled
{
    CancelReason reason; ///
}

/// Why a task was blocked.
@WireCase(CaseStyle.kebabCase)
enum BlockReason
{
    /// A required prerequisite failed.
    prerequisiteFailed,
    /// A required prerequisite was itself blocked.
    prerequisiteBlocked,
    /// The prerequisite's outcome made the edge's condition impossible
    /// without being a failure (an `onFailure` edge from a success).
    conditionUnmet,
}

/**
A required prerequisite did not succeed or its edge condition became
impossible. `cause` is the immediate prerequisite; `root` is the task whose
outcome started the chain. `fromFailure` says whether that root failed;
`provisional`, whether it failed under a provisional policy. A block from an
authoritative failure fails the command; a $(I provisional block) does not,
and satisfies an `onFailure` edge like a failure ([SPEC TDM5, TDM6, TDC4]).

A prerequisite that was cancelled leaves its dependents
`Cancelled(notAdmitted)`, not blocked.
*/
struct Blocked
{
    BlockReason reason; ///
    TaskIndex cause;    ///
    TaskIndex root;     ///
    bool fromFailure;   ///
    bool provisional;   ///
}

/// Why a result is degraded.
@WireCase(CaseStyle.kebabCase)
enum DegradedReason
{
    noCoverage,        /// tests passed only without coverage
    partialPopulation, /// some statistics pages are missing
    usageUnavailable,  /// process RSS/CPU sampling is unavailable
    evidenceMissing,   /// optional evidence (a clone, a revision) is unavailable
}

/// The authoritative contract passed, but optional evidence or measurement
/// is unavailable.
struct Degraded
{
    DegradedReason reason; ///
}

/// A task's terminal outcome ([SPEC TDM11]). Every member is pointer-free.
alias TaskOutcome = SumType!(Succeeded, Failed, Skipped, Cancelled, Blocked, Degraded);

/// The member a $(LREF TaskOutcome) holds, as a plain enum: what edge
/// resolution and counting switch over.
@WireCase(CaseStyle.kebabCase)
enum OutcomeKind
{
    succeeded, ///
    failed,    ///
    skipped,   ///
    cancelled, ///
    blocked,   ///
    degraded,  ///
}

/// The kind of `outcome`.
OutcomeKind kindOf(const TaskOutcome outcome) @safe pure nothrow @nogc
    => outcome.match!(
        (const Succeeded _) => OutcomeKind.succeeded,
        (const Failed _) => OutcomeKind.failed,
        (const Skipped _) => OutcomeKind.skipped,
        (const Cancelled _) => OutcomeKind.cancelled,
        (const Blocked _) => OutcomeKind.blocked,
        (const Degraded _) => OutcomeKind.degraded,
    );

/// Whether `outcome` fails the command on its own ([SPEC TDM6]): a failure,
/// or a block that descends from an authoritative one. (A failure under a
/// provisional policy is the node's policy to excuse, not the outcome's.)
bool failsCommand(const TaskOutcome outcome) @safe pure nothrow @nogc
    => outcome.match!(
        (const Failed _) => true,
        (const Blocked b) => b.fromFailure && !b.provisional,
        _ => false,
    );

/// Whether `outcome` is a provisional block ([SPEC TDM5]).
bool isProvisionalBlock(const TaskOutcome outcome) @safe pure nothrow @nogc
    => outcome.match!((const Blocked b) => b.provisional, _ => false);

@("build_primitives.task.model.TaskOutcome.kindAndFailure")
@safe pure nothrow @nogc
unittest
{
    assert(kindOf(TaskOutcome(Degraded(DegradedReason.noCoverage))) == OutcomeKind.degraded);
    assert(failsCommand(TaskOutcome(Failed(FailureReason.exitStatus, 1))));
    assert(failsCommand(TaskOutcome(Blocked(BlockReason.prerequisiteFailed,
        TaskIndex(0), TaskIndex(0), fromFailure: true))));
    assert(!failsCommand(TaskOutcome(Blocked(BlockReason.prerequisiteBlocked,
        TaskIndex(0), TaskIndex(0), fromFailure: false))));
    assert(!failsCommand(TaskOutcome(Blocked(BlockReason.prerequisiteFailed,
        TaskIndex(0), TaskIndex(0), fromFailure: true, provisional: true))), "a provisional block");
    assert(!failsCommand(TaskOutcome(Cancelled(CancelReason.notAdmitted))));
    assert(!failsCommand(TaskOutcome(Skipped(SkipReason.platform))));

    // Pointer-free members keep reassignment `@safe`.
    auto outcome = TaskOutcome(Succeeded());
    outcome = TaskOutcome(Failed(FailureReason.timeout));
    assert(kindOf(outcome) == OutcomeKind.failed);
}

// ─────────────────────────────────────────────────────────────────────────────
// Events
// ─────────────────────────────────────────────────────────────────────────────

/// The validated graph is about to run.
struct GraphPlanned
{
    size_t nodes;   ///
    size_t edges;   ///
    uint capacity;  /// total weighted capacity
}

/// Every edge condition of a task is satisfied.
struct TaskReady
{
    TaskIndex task; ///
}

/// A task was admitted and its action began.
struct TaskStarted
{
    TaskIndex task; ///
}

/// A node that looked up first (`ResourceClaim.lookupFirst`) missed, and its
/// claim was charged: its action executes now (TDM7).
struct TaskCharged
{
    TaskIndex task; ///
}

/// A task's output stream.
@WireCase(CaseStyle.kebabCase)
enum OutputStream
{
    stdout, ///
    stderr, ///
}

/**
One assembled output line of a task; its text is `TaskEvent.text`,
without the terminator. `unterminated` marks the final fragment of a stream
that did not end in a newline, emitted exactly once ([SPEC TDM14]).
*/
struct TaskOutput
{
    TaskIndex task;      ///
    OutputStream stream; ///
    ulong streamSeq;     /// this stream's line number, from 0
    ulong chunkSeq;      /// the task's line number across both streams, from 0
    bool unterminated;   ///
}

/// A content id: BLAKE3 (D48).
alias Digest = ubyte[32];

/**
Why a task whose freshness is tracked runs (TDM16): the first of
[OBA8](../../../../../../docs/specs/build-primitives/observability/SPEC.md#_4-action-metrics)'s
miss reasons that applies, or one of the two that tasks outside the build
graph add.
*/
@WireCase(CaseStyle.kebabCase)
enum StaleReason
{
    corrupt,         /// a matching result failed its digest check
    evicted,         /// a matching result is missing
    inputChanged,    /// a file read last time changed; the event names it
    absentAppeared,  /// a path probed and missing last time exists; the event names it
    conservative,    /// the action is keyed by whole roots
    noEntry,         /// any other miss of the store
    noRecord,        /// no result is recorded for this task
    prerequisiteRan, /// a prerequisite ran in this run
}

/**
What a driver says of a task before it runs (TDM16): `notTracked` when the
command does not track the node's freshness, else whether a recorded result
of the same action and inputs is reused.
*/
struct Freshness
{
    /// The three answers.
    enum Kind : ubyte
    {
        notTracked, ///
        fresh,      ///
        stale,      ///
    }

    Kind kind;          ///
    Digest inputs;      /// the input identity, when fresh
    StaleReason reason; /// when stale
    string path;        /// when stale, the path the reason names, if any
}

/// The task did not run: a result recorded for the same action and inputs is
/// reused (TDM16). Its outcome follows.
struct TaskFresh
{
    TaskIndex task; ///
    Digest inputs;  ///
}

/// The task runs because of `reason`; `TaskEvent.text` holds the path the
/// reason names, when there is one (TDM16).
struct TaskStale
{
    TaskIndex task;     ///
    StaleReason reason; ///
}

/// The running task's driver adopted a stored result instead of executing
/// its action (TDM17). Its outcome follows; a reporter counts it apart from
/// executed work.
struct TaskReused
{
    TaskIndex task; ///
}

/**
A line the running task's driver reports of its own, apart from the
action's output: a result that could not be published, a nondeterministic
rebuild, an input edited while the action ran (TDM21). Its text is
`TaskEvent.text`. A reporter shows it whatever the node's output policy.
*/
struct TaskNotice
{
    TaskIndex task; ///
}

/// Why a ready task did not start in an admission pass (TDM8).
@WireCase(CaseStyle.kebabCase)
enum WaitReason : ubyte
{
    none,        /// it started, or no task waits
    tokens,      /// its weight does not fit the tokens left
    threads,     /// its threads do not fit the thread budget left
    memory,      /// its memory does not fit the budget left (TDM18)
    alone,       /// a claim above the memory budget runs, or it is one
    key,         /// an exclusive key it needs is held, or a writer conflicts
    gate,        /// the admission gate holds (TDM19)
}

/**
What an admission pass saw (TDM8): the ready tasks, what the running ones
hold of each dimension, and the first ready task in admission order that did
not start, with why. The executor emits one after every pass that starts a
task, and after any other pass whose state differs from the last; with
`TaskStarted` and `TaskFinished` it traces every decision.
*/
struct AdmissionState
{
    uint ready;          /// ready tasks, and those awaiting their charge (TDM7), after the pass
    uint running;        /// the running tasks that hold their claim
    uint started;        /// tasks the pass started
    uint tokensUsed;     ///
    uint capacity;       ///
    uint threadsUsed;    ///
    uint threadBudget;   /// zero: no thread budget
    ulong memoryUsed;    ///
    ulong memoryBudget;  /// the effective budget (TDM18); zero: no memory budget
    TaskIndex head;      /// the first ready task that did not start; invalid: none
    WaitReason headWaits; ///
    TaskIndex reserved;  /// the reserved task (TDM8); invalid: none
    /// TDM18: the cap the budget follows the host's memory under;
    /// `memoryBudget` is the effective budget, at most this.
    ulong memoryCap;
}

/// A resource-usage observation of a running task.
struct TaskUsage
{
    TaskIndex task;      ///
    ulong rssBytes;      ///
    Duration cpu;        ///
    /// The resident set the task holds now; `rssBytes` is its peak so far.
    ulong currentRssBytes;
}

/// A task reached its terminal outcome.
struct TaskFinished
{
    TaskIndex task;      ///
    TaskOutcome outcome; ///
    Duration elapsed;    ///
}

/// Why the run's scope was cancelled.
@WireCase(CaseStyle.kebabCase)
enum CancelCause
{
    failFast,  /// an authoritative failure under `--fail-fast`
    interrupt, /// SIGINT
    terminate, /// SIGTERM
    resources, /// the admission gate: a file system under its floor (TDM19)
}

/// The run's scope was cancelled; emitted exactly once.
struct CancellationRequested
{
    CancelCause cause; ///
    /// The failure that triggered fail-fast; invalid for a signal.
    TaskIndex causalTask;
}

/// Every task is terminal.
struct RunFinished
{
    int exitCode; ///
}

/// What happened ([SPEC TDM12, TDM13]).
alias TaskEventPayload = SumType!(GraphPlanned, TaskReady, TaskStarted, TaskOutput,
    TaskUsage, TaskFinished, CancellationRequested, RunFinished, TaskFresh, TaskStale, TaskReused, TaskNotice,
    AdmissionState, TaskCharged);

/**
An event: a run-local sequence number and monotonic timestamp around its
payload. The executor is the sole producer.

The variable-length data, a `TaskOutput` or `TaskNotice` line and a
`TaskStale` path, travel in `text` beside the payload rather than in it: a
`SumType` with an indirection is `@system` to assign, and keeping the
payload pointer-free keeps every event `@safe` to move through a channel.
`text` is empty for every other payload.
*/
struct TaskEvent
{
    ulong sequence;           ///
    MonoTime at;              ///
    TaskEventPayload payload; ///
    string text;              /// a `TaskOutput` or `TaskNotice` line, a `TaskStale` path
}
