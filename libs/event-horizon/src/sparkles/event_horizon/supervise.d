/**
Supervised runs (SPEC §13.5–§13.8): `supervise` — spawn, stdin feed,
concurrent line framing of both pipes, bounded raw collection, cumulative
tree samples, timeout / cancellation / residual-tree policy, and one
ownership boundary around teardown.

The control plane, in one sentence: $(B every) worker is a shielded child
of one scope (`Scope.spawnShielded`, SPEC §8.2) that only the supervising
fiber ends; the supervising fiber is the single owner of the tree-state
machine and of every kill; clocks and the sampler never block and never
initiate termination on their own — they publish level-triggered command
bits carrying the epoch they were armed under, and the supervisor
consumes them after every relay message.

$(UL
    $(LI $(B drains) (one per pipe) relay raw completions; a forced EOF
        ends one by an owner interrupt whose read reaches its guaranteed
        terminal completion (§5.2);)
    $(LI the $(B stdin worker) is the sole owner of the stdin descriptor
        while it lives; termination stops it and it closes the fd itself;)
    $(LI the $(B root observer) performs the one non-consuming `WNOWAIT`
        wait, through an explicit lifecycle so no second wait for the same
        child can ever be submitted;)
    $(LI the $(B clock) owns six one-shot, ring-free `Alarm`s — timeout,
        grace, descendant output grace, `wait`'s fallback grace, the
        post-kill drain window, the detach drain window — each armed at
        most once per run;)
    $(LI the $(B sampler) owns all sampling: each sample runs on the shared
        pool's public lane (never on the loop thread), missed instants
        coalesce, and the final sample is a request/ack handshake taken
        $(B before) the reap — the reap deletes `/proc/<pid>`;)
    $(LI under `ResidualPolicy.wait`, an $(B evidence observer) waits,
        bounded, on the run cgroup's `populated` bit.)
)

The tree-state machine (§13.7):

```
live ─(root observed)─┬─ bounded, streams terminal ───────▶ killQueued
    ├─ bounded, streams open ─▶ graceArmed(natural) ─(expiry)─▶ killQueued
    ├─ wait ──▶ waitPopulated ─(populated 0)─▶ waited
    │                         └─(evidence lost)─▶ graceArmed(fallback)
    └─ detach ─▶ detached ─(drain window)─▶ forceEof ─▶ detachedDrained
graceArmed(natural|fallback) + streams terminal ──▶ killQueued   [output grace ends]
requestTermination(any pre-kill state) ───────────▶ graceArmed(requested)
killQueued ─(pgid SIGKILL, then cgroup.kill)──────▶ killSettled | killFailedAwaitRoot
killFailedAwaitRoot ─(natural root observation)───▶ killSettled
killSettled + streams terminal ───────────────────▶ drainDone
resolved: waited | detachedDrained | drainDone
```

The reap predicate is the terminal predicate — streams terminal ∧ root
resolved ∧ tree resolved — so the WNOWAIT-observed zombie pins the process
group for the whole active run and no post-reap group signal is possible
by construction. Protection is a property of that boundary: from the
terminal decision through freeze, the sampler handshake, the reap and the
worker stop, and again for the shared post-join finalization, so an outer
cancellation is delivered only after cleanup and the final event.
*/
module sparkles.event_horizon.supervise;

// POSIX process groups and signals, or Windows Job Objects (SPEC §13.9).
version (Posix) version = EhSupervise;
version (Windows) version = EhSupervise;
version (EhSupervise)  :

import core.lifetime : move;
import core.stdc.errno : EAGAIN, ECANCELED, ECHILD, EINTR, EINVAL, EIO, ENOBUFS,
    EOPNOTSUPP, EPERM, ESRCH;
import core.time : Duration, MonoTime, msecs, seconds;

version (Posix)
    import core.sys.posix.signal : SIGCONT, SIGKILL, SIGTERM;
else
{
    // The three stages `signalGroup` maps to the console break and the job.
    private enum int SIGTERM = 15, SIGKILL = 9, SIGCONT = 18;
}

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.unique : makeUnique;
import sparkles.event_horizon.backend.concept : canSubmitOp;
import sparkles.event_horizon.backend.select : DefaultBackend;
import sparkles.event_horizon.blocking_pool : BlockingPool, sharedBlockingPool;
import sparkles.event_horizon.cause : CancelContext, FiberContext, Interrupt,
    InterruptKind, cancelTree, interruptFiber, interruptRequested;
import sparkles.event_horizon.channel : Channel;
import sparkles.event_horizon.errors : ioError, IoError, IoErrorStage, IoResult, OpKind,
    ioErr, ioOk;
import sparkles.event_horizon.io : read, sleep, write;
import sparkles.event_horizon.sys.descriptor : BorrowedFd;
import sparkles.event_horizon.live : ChildProcess, observeExit, spawnProcess, wait;
version (Windows)
{
    import sparkles.event_horizon.live_windows : detachJob, exitStatusOf, probeExited,
        reapOnLane, sendConsoleBreak;
    import sparkles.event_horizon.op : OpWaitHandle;

    private enum bool canWaitProcesses = canSubmitOp!(DefaultBackend, OpWaitHandle);
}
else
{
    import sparkles.event_horizon.live : waitPidOnLane;
    import sparkles.event_horizon.op : OpWaitid;

    private enum bool canWaitProcesses = canSubmitOp!(DefaultBackend, OpWaitid);
}
import sparkles.event_horizon.proc : ExitStatus, KillOutcome, KillResult,
    LineFramer, MetricQuality, MetricSource, ProcessConfig, ProcessEnd,
    ProcessEvent, ProcessEventKind, ProcessEventSink, ProcessLine,
    ProcessResourceUsage, ProcessStream, ReapOutcome, ResidualPolicy,
    SampleSource, StdioMode, StdioSpec, SupervisedProcessConfig,
    SupervisedProcessResult;
import sparkles.event_horizon.sampling : TreeSampler;
import sparkles.event_horizon.sched : Alarm, Handed, Sched;
import sparkles.event_horizon.scope_ : protect, withScope;

version (linux)
    import sparkles.event_horizon.cgroup : CgroupRun, CgroupTier, EvidenceJob,
        TreeEvidence, cgroupCleanup, cgroupCreate, cgroupKill, evidenceCall,
        memoryLimitKilled, migrateInto;

static if (canWaitProcesses)  :

/**
Runs `argv` under full supervision (SPEC §13.5–§13.8). Guarantees:

$(UL
    $(LI both output streams are piped (stderr via `mergeStdout` when so
        configured) so they can always be drained;)
    $(LI a fresh process group exists regardless of
        `ProcessConfig.newProcessGroup`, and on Linux a run cgroup where the
        host delegates one (§13.7 tiers);)
    $(LI non-null `stdinBytes` upgrades an inherit stdin to a pipe, is fed
        fully, and closed for EOF;)
    $(LI spawn failure creates no child, emits no event, and returns
        `end == spawnFailed` with `spawnError`;)
    $(LI the first timeout/cancel trigger wins the reported `ProcessEnd`;
        TERM (+CONT) goes to the process group, KILL follows one monotonic
        grace; natural exit during grace suppresses the kill;)
    $(LI both pipes reach a terminal state and the child's reap right is
        consumed exactly once — or proven lost — on every path, including
        surrounding-scope cancellation, which is delivered only after
        cleanup and the final published event;)
    $(LI exactly one `exited` event, only after both streams are terminal
        and the reap; no callback runs after `supervise` returns;)
    $(LI the final sample runs before the reap, so a just-exited root stays
        observable; sampling never runs on the loop thread.)
)

Non-zero exit is data (`status`), never an `IoError`. Every callback runs
synchronously on the original supervising fiber.
*/
IoResult!SupervisedProcessResult supervise(ref Sched s,
    scope const(char[])[] argv,
    in SupervisedProcessConfig cfg = SupervisedProcessConfig(),
    scope const(ubyte)[] stdinBytes = null,
    scope ProcessEventSink onEvent = null)
    => superviseImpl(s, argv, cfg, stdinBytes, onEvent, null);

/**
The chunks a supervised child's standard input receives while it runs: a
client that talks to its child (a test runner's commands) puts each chunk as
it decides it, from its event callback with `tryPut` or from another fiber of
the same scheduler with `put`. Closing the feed closes the child's standard
input once the chunks put before are written.
*/
alias StdinFeed = Channel!(immutable(ubyte)[], 16);

/**
`supervise`, with the child's standard input a pipe fed from
`feed` for as long as the run lasts: every chunk taken from it is written in
order, and the pipe is closed when the feed is closed and drained, when a
write fails (the child closed its end), or when the run ends. `feed` must
outlive the call.
*/
IoResult!SupervisedProcessResult superviseFed(ref Sched s,
    scope const(char[])[] argv,
    in SupervisedProcessConfig cfg,
    StdinFeed* feed,
    scope ProcessEventSink onEvent = null)
in (feed !is null, "a fed run takes a feed")
    => superviseImpl(s, argv, cfg, null, onEvent, null, null, 0, null, feed);

// ── vocabulary ──────────────────────────────────────────────────────────────

private enum TreeState : ubyte
{
    live,
    graceArmed,
    waitPopulated,
    waited,
    detached,
    detachedDrained,
    killQueued,
    killSettled,
    killFailedAwaitRoot,
    drainDone,
}

private enum GraceKind : ubyte
{
    none,
    natural,
    fallback,
    requested,
}

private enum ControlState : ubyte
{
    running,
    frozen,
    tearingDownEmergency,
}

private enum RootObserverState : ubyte
{
    notAdmitted,
    initializing,
    inFlight,
    observed,
    laneOwned,
    lost,
    failed,
}

private enum SamplerState : ubyte
{
    notAdmitted,
    initializing,
    skipped,
    running,
    finalRequested,
    acked,
    exited,
}

private enum FinalSampleMode : ubyte
{
    full,
    cgroupOnly,
}

/// The one-shot clocks; each armed at most once per run.
private enum ClockKind : ubyte
{
    timeout,
    grace,
    descendant,
    fallback,
    drain,
    detachDrain,
}

/// The level-triggered command bits (SPEC §13.7 mailbox rule).
private enum Pending : uint
{
    timeoutExpired = 1 << 0,
    graceExpired = 1 << 1,
    descendantExpired = 1 << 2,
    fallbackExpired = 1 << 3,
    drainExpired = 1 << 4,
    detachDrainExpired = 1 << 5,
    sampleReady = 1 << 6,
    samplerAck = 1 << 7,
    samplerExited = 1 << 8,
    evidenceEmpty = 1 << 9,
    evidenceFailed = 1 << 10,
}

private struct ClockSlot
{
    Alarm alarm;
    Duration after;
    /// A drain clock's expiry, fixed when the transition that starts its
    /// window requests it, not when the clock fiber arms it (§13.6).
    MonoTime at;
    uint epoch;
    bool requested;
    bool armed;
    bool fired;
    bool cut; /// a drain clock's expiry took the forced EOF's cutoff
}

private enum RelayKind : ubyte
{
    bytes,
    streamEof,
    readError,
    rootObserved,
    rootLost,
    rootFailed,
    workerDefect,
    wake,
}

/// Worker-to-supervisor messages. Workers never invoke application code.
private struct RelayMessage
{
    RelayKind kind;
    ProcessStream stream;
    SharedBuffer!(ubyte, 512) bytes;
    IoError error;
    ExitStatus status;
    Throwable defect;
    /// A stream's message: its number among the stream's reads, from 1
    /// (`Run.readSeq`).
    ulong seq;
}

package alias RelayTestHook = void delegate(RelayKind kind);
package alias RelayHandledTestHook = void delegate(RelayKind kind,
    bool cgroupOwned, bool migrated, scope const(char)[] cgroupPath);

/// One supervised run's state, mutated by the supervising fiber (and, for
/// the ledger, by the sampler's accepted job). `superviseImpl` owns it on the
/// heap (`Unique`): at some 22 KiB, its relay channel's 32 messages among it,
/// it would take a third of the supervising fiber's 64 KiB stack.
private struct Run
{
    ChildProcess* child;
    Sched* sched;
    BlockingPool* pool;
    version (linux)
    {
        CgroupRun cgroup;
        bool cgroupOwned;   /// the run owns a directory with the kill capability
        bool migrated;      /// the root moved into the run cgroup
        bool memoryLimitKilled; /// §13.7
        bool startedInCgroup;   /// §13.7
    }
    int processGroup;       /// pinned by the WNOWAIT zombie until the reap
    bool collect;
    size_t collectCap;
    bool stdoutTruncated, stderrTruncated;

    ProcessEnd end = ProcessEnd.exited;
    bool endDecided;
    bool termSent;
    bool softSignalUndelivered; /// Windows: no console break could reach the tree
    ReapOutcome reap;
    ExitStatus status;
    ExitStatus observedStatus;

    SharedBuffer!(ubyte, 256) stdout_;
    SharedBuffer!(ubyte, 256) stderr_;

    TreeSampler sampler;
    ProcessResourceUsage lastUsage;
    MonoTime startedAt;

    // control plane
    ControlState control;
    TreeState tree;
    GraceKind grace;
    uint treeEpoch;
    bool stdoutFinished, stderrFinished;
    bool stdoutForced, stderrForced;
    // The forced EOF's cutoff (§13.6; codex review 29, finding 6; codex
    // review 30, finding 7): by stream, the reads its drain worker made
    // and the reads the supervisor has handled; and, once the drain
    // window's expiry took the cutoff (`cutTaken`), the reads made by
    // then (`cutAt`). `forcing`: a forced EOF waits for those reads.
    // `readerHeld`: the worker holds a read the full relay cannot yet
    // take, bytes (`heldBytes`) or the stream's end. `inRead`: the worker
    // waits on a read; `straddled`: that read was outstanding at the
    // cutoff, or completed so near it that it may have been after; `owed`:
    // that read completed before the cutoff, and `cutAt` counts it. The
    // counters never wrap.
    ulong[2] readSeq, handledSeq, cutAt;
    bool[2] forcing, readerHeld, heldBytes, inRead, straddled, owed;
    bool cutTaken;
    bool eofForcedIncomplete;
    RootObserverState observer;
    IoError observerError;
    SamplerState samplerState;
    bool samplerAcked;   /// sticky: the final sample was folded (the state moves on to `exited`)
    FinalSampleMode finalMode;
    uint pending;
    uint[ClockKind.max + 1] pendingEpoch;
    uint evidenceEpoch;
    ClockSlot[ClockKind.max + 1] clocks;
    Alarm sampleAlarm;
    Alarm probeAlarm;
    Alarm laneAlarm;     /// the lane observer worker's backoff
    Alarm evidenceAlarm; /// the evidence worker's refusal backoff
    int testObserverErrno; /// tests: make the root observer fail with this errno…
    bool testObserverArmed; /// …once the first bytes message was handled

    FiberContext* clockCtx, samplerCtx, stdinCtx, stdoutCtx, stderrCtx,
        observerCtx, evidenceCtx, laneObserverCtx;
    bool stopClock, stopSampler, stopStdin, stopEvidence, stopLane, evidenceActive;
    bool laneActive; /// the pre-spawned lane observer was handed the observation

    KillOutcome pgidKill, cgroupKillOutcome;
    bool killExecuted;
    bool terminationDegraded;
    IoError terminationError;
    bool residualDegraded;
    IoError residualError;
    bool eofForced;
    bool cleanupLeaked;

    IoError operationError;
    bool hasOperationError;
    bool cancelledLatched;
    Throwable secondaryDefect;  /// a defect after the first: recorded, never rethrown
    uint secondaryDefectCount;

    Channel!(RelayMessage, 32) relay;
    ProcessEventSink sink;
    Throwable sinkDefect;
    LineFramer stdoutFramer, stderrFramer;
    Duration sampleInterval;
    SharedBuffer!(ubyte, 256) stdinCopy;
    StdinFeed* stdinFeed; // the chunks to write after `stdinCopy`, when fed

    /// A worker's blocking relay publication (never application code).
    bool publish(ref Sched s, RelayMessage msg)
        => !relay.put(s, move(msg)).hasError;

    /// A worker's wake token: best-effort, level-triggered by the bits.
    void wake() @safe nothrow
    {
        RelayMessage token = {kind: RelayKind.wake};
        cast(void) relay.tryPut(move(token));
    }

    /*
    The forced EOF's cutoff, taken at the drain window's expiry by the
    alarm sweep that finds it, before any fiber runs (§13.6; codex review
    30, finding 7; codex review 31, finding 5): the reads each stream's
    worker made by then are the stream's, whenever the supervisor handles
    them, and none after. It is taken once, for both streams at once, so
    neither a callback the supervisor is parked in, nor one a forced
    stream's last fragment calls, nor a worker resumed before the clock
    can move it. A worker the relay holds keeps its read, which is before
    the cutoff; if that read is bytes, the pipe may hold more written
    before it, and the capture is incomplete (a held end of stream leaves
    nothing; agy review 30, finding 4). A worker handed its read's
    completion before a sweep that found the window open made that read
    before the cutoff: it is owed to the stream (`owed`), the last the
    worker makes, so the capture is whole only if it is the stream's end
    (codex review 32, finding 5; agy review 32, finding 3). Every other worker is interrupted, so it reads nothing
    more; bytes that come back from a read it was waiting on, or that was
    handed it since the last sweep, may have been taken before the cutoff
    or after, and its worker says the capture is incomplete (`straddled`).
    */
    void takeCut() @safe nothrow @nogc
    {
        if (cutTaken)
            return;
        cutTaken = true;
        foreach (i; 0 .. 2)
        {
            cutAt[i] = readSeq[i];
            if (i == 0 ? stdoutFinished : stderrFinished)
                continue;
            if (readerHeld[i])
            {
                if (heldBytes[i])
                    eofForcedIncomplete = true;
                continue;
            }
            auto ctx = i == 0 ? stdoutCtx : stderrCtx;
            if (inRead[i] && ctx !is null && sched.handedAt(ctx) == Handed.beforeLastSweep)
            {
                owed[i] = true;
                cutAt[i] = readSeq[i] + 1; // the number its worker gives it
                continue;
            }
            straddled[i] = inRead[i];
            if (ctx !is null)
                interruptFiber(ctx, Interrupt(InterruptKind.cancelled));
        }
    }

    /*
    Requests the one-shot clock `kind`, to expire `after` from now: the
    transition that calls it is when its window starts. A drain window's
    expiry takes the forced EOF's cutoff (`takeCut`), so it is armed on the
    scheduler here, by the transition itself, and every alarm sweep from
    now on finds it open or expired: a sweep run before the clock fiber
    resumes cannot find the window open while it has already expired, and
    so call a read handed since owed (§13.6; codex review 33, finding 7;
    agy review 33, finding 10). The clock fiber arms every other clock, and
    says every expiry as a command. Every drain alarm still listed when the
    run ends is disarmed by `superviseImpl`.
    */
    void requestClock(ClockKind kind, Duration after) @trusted nothrow @nogc
    {
        auto slot = &clocks[kind];
        if (slot.requested)
            return; // one arming site per clock per run
        slot.after = after;
        slot.at = after >= Duration.max / 2 ? MonoTime.max : MonoTime.currTime + after;
        slot.epoch = treeEpoch;
        slot.requested = true;
        if (kind == ClockKind.drain || kind == ClockKind.detachDrain)
        {
            sched.armCallbackAlarm(slot.alarm, slot.at,
                kind == ClockKind.drain ? &drainExpired : &detachDrainExpired, cast(void*) &this);
            slot.armed = true;
        }
        if (clockCtx !is null)
            sched.wake(clockCtx);
    }

    /*
    The forced EOF's cutoff is the drain window's expiry (§13.6), taken by
    the alarm sweep that finds the window expired, in the state that
    forces the EOF, before any fiber runs: a worker handed a read's
    completion with it is ordered against it by the sweeps, not by which
    of it and the clock resumes first (codex review 31, finding 5). The
    clock then says the expiry as it says the others.
    */
    private static void drainExpired(void* p) nothrow @nogc
        => (() @trusted => cast(Run*) p)().cutAtExpiry(ClockKind.drain, TreeState.killSettled);

    /// ditto
    private static void detachDrainExpired(void* p) nothrow @nogc
        => (() @trusted => cast(Run*) p)().cutAtExpiry(ClockKind.detachDrain, TreeState.detached);

    private void cutAtExpiry(ClockKind kind, TreeState forcing) @safe nothrow @nogc
    {
        if (control == ControlState.running && tree == forcing)
        {
            takeCut();
            clocks[kind].cut = true;
        }
        if (clockCtx !is null)
            sched.wake(clockCtx);
    }

    /// A stream's message made after the forced EOF's cutoff (§13.6).
    bool pastCut(const ref RelayMessage msg) const @safe pure nothrow @nogc
        => cutTaken && msg.seq > cutAt[msg.stream == ProcessStream.stdout_ ? 0 : 1];

    // Test seams, set only by unittests but declared in every build: a
    // consumer compiled with `-unittest` must agree with the library on
    // this struct's layout.
    int* signalAttempts;
    RelayTestHook beforeHandle;
    RelayHandledTestHook afterHandle;
    /// The next `testReadErrors` reads of bytes a drain worker makes come
    /// back as `testReadErrno` instead, the bytes they took dropped: a read
    /// that is retried, for a test placing the cutoff against it (§13.6).
    uint testReadErrors;
    int testReadErrno;

    bool streamsTerminal() const @safe pure nothrow @nogc
        => stdoutFinished && stderrFinished;

    /// A failed observer is NOT a resolved root: its observation moves to
    /// the lane (`laneOwned`) and resolves there.
    bool rootResolved() const @safe pure nothrow @nogc
        => observer == RootObserverState.observed
            || observer == RootObserverState.lost;

    bool treeResolved() const @safe pure nothrow @nogc
        => tree == TreeState.waited || tree == TreeState.detachedDrained
            || tree == TreeState.drainDone;

    bool terminal() const @safe pure nothrow @nogc
        => streamsTerminal && rootResolved && treeResolved;

    bool killIssued() const @safe pure nothrow @nogc
        => tree == TreeState.killQueued || tree == TreeState.killSettled
            || tree == TreeState.killFailedAwaitRoot || tree == TreeState.drainDone;
}

// ── pure helpers (unit-tested) ──────────────────────────────────────────────

private void decideEnd(ref Run run, ProcessEnd which) @safe pure nothrow @nogc
{
    if (!run.endDecided)
    {
        run.endDecided = true;
        run.end = which;
    }
}

private bool waitLostReapRight(in IoError error) @safe pure nothrow @nogc
    => error.code == ECHILD;

private bool transientProcessError(in IoError error) @safe pure nothrow @nogc
    => error.code == EINTR || error.code == EAGAIN
        || error.code == ENOBUFS;

private bool retryProcessError(in IoError error, uint attempts) @safe pure nothrow @nogc
    => transientProcessError(error) && attempts < 8;

/// The exactly-once `exited` event needs both streams terminal and the reap
/// right consumed or proven lost — never a zero-initialized status.
private bool canPublishExited(ReapOutcome reap, bool stdoutFinished,
    bool stderrFinished) @safe pure nothrow @nogc
    => reap != ReapOutcome.notApplicable && stdoutFinished && stderrFinished;

/// The public telemetry truth table (SPEC §13.7): pgid failure is
/// degradation in every tier, even when `cgroup.kill` succeeded.
private void combineKill(in KillOutcome pgid, in KillOutcome cgroup,
    bool cgroupOwned, out bool degraded, out IoError error) @safe pure nothrow @nogc
{
    static bool bad(in KillOutcome o) @safe pure nothrow @nogc
        => o.kind == KillResult.failed || o.kind == KillResult.targetAbsent;

    degraded = false;
    if (bad(pgid))
    {
        degraded = true;
        error = ioError(pgid.errnoValue, OpKind.none, IoErrorStage.submit,
            "process-group SIGKILL failed");
        return;
    }
    if (cgroupOwned && bad(cgroup))
    {
        degraded = true;
        error = ioError(cgroup.errnoValue, OpKind.none, IoErrorStage.submit,
            "cgroup.kill failed");
    }
}

private IoResult!void validateConfig(in SupervisedProcessConfig cfg)
    @safe pure nothrow @nogc
{
    static bool finiteNonNegative(Duration d) @safe pure nothrow @nogc
        => d >= Duration.zero && d != Duration.max;

    if (cfg.residualPolicy > ResidualPolicy.detach)
        return ioErr!void(EINVAL, OpKind.none, IoErrorStage.setup,
            "residualPolicy is not a declared enumerator");
    if (!finiteNonNegative(cfg.timeout) || !finiteNonNegative(cfg.terminateGrace)
        || !finiteNonNegative(cfg.sampleInterval) || !finiteNonNegative(cfg.outputGrace)
        || !finiteNonNegative(cfg.killDrainWindow))
        return ioErr!void(EINVAL, OpKind.none, IoErrorStage.setup,
            "durations must be finite and non-negative");
    return ioOk();
}

private shared uint runCounter;

// ── signals (bounded syscalls; the supervisor is the only caller) ───────────

version (OSX)
{
    private extern (C) int proc_listpids(uint type, uint typeinfo, void* buffer,
        int bufferSize) nothrow @nogc;
    private extern (C) int proc_pidinfo(int pid, int flavor, ulong arg,
        void* buffer, int bufferSize) nothrow @nogc;

    /// `struct proc_bsdshortinfo` (<sys/proc_info.h>).
    private struct ProcBsdShortInfo
    {
        uint pid, ppid, pgid, status; // `status` is `p_stat`: SZOMB, SRUN, …
        char[16] comm;
        uint flags; // PROC_FLAG_*
        uint uid, gid, ruid, rgid, svuid, svgid;
        uint reserved;
    }

    static assert(ProcBsdShortInfo.sizeof == 64);

    /// What `proc_pidinfo` says of one process.
    private enum Liveness
    {
        live,    /// running (or unreadable: never assumed gone)
        exiting, /// in `exit()` or a zombie: no signal can matter to it
        gone,    /// reaped: no such process
    }

    /// The liveness of `pid` and, when readable, its process group.
    private Liveness liveness(int pid, out uint pgid) @system nothrow @nogc
    {
        import core.stdc.errno : errno;

        enum int PROC_PIDT_SHORTBSDINFO = 13; // <sys/proc_info.h>
        enum uint PROC_FLAG_INEXIT = 4;       // <sys/proc_info.h>: P_LEXIT
        enum uint SZOMB = 5;                  // <sys/proc.h>

        ProcBsdShortInfo info;
        errno = 0;
        // A non-zero `arg` asks XNU to find zombies, and exiting processes
        // already off `proc_find`, as well.
        const got = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 1, &info,
            cast(int) info.sizeof);
        if (got == info.sizeof)
        {
            pgid = info.pgid;
            return info.status == SZOMB || (info.flags & PROC_FLAG_INEXIT) != 0
                ? Liveness.exiting : Liveness.live;
        }
        return got <= 0 && errno == ESRCH ? Liveness.gone : Liveness.live;
    }

    /**
    Whether every member of process group `pgid` has exited or is exiting.

    `proc_listpids(PROC_PGRP_ONLY)` walks `allproc` and `zombproc`, so it
    lists zombies and processes partway through `exit()`. A member reaped
    since the listing, or one that left the group, is no member. The group
    is listed twice and must pass both times, so a member forked into it
    by one that exits between its listing and its read is still seen. A
    listing that fails or may be truncated proves nothing.
    */
    private bool onlyExitedMembers(int pgid) @system nothrow @nogc
    {
        enum uint PROC_PGRP_ONLY = 2; // <sys/proc_info.h>

        foreach (pass; 0 .. 2)
        {
            int[1025] members;
            const bytes = proc_listpids(PROC_PGRP_ONLY, cast(uint) pgid,
                members.ptr, cast(int) members.sizeof);
            if (bytes <= 0 || bytes >= members.sizeof)
                return false;
            foreach (pid; members[0 .. bytes / int.sizeof])
            {
                uint group;
                final switch (liveness(pid, group))
                {
                    case Liveness.gone:
                        continue;
                    case Liveness.exiting:
                        continue;
                    case Liveness.live:
                        if (group != cast(uint) pgid && group != 0)
                            continue; // left the group since the listing
                        return false;
                }
            }
        }
        return true;
    }

    /**
    Whether a group signal XNU refused with `EPERM` had no live target: the
    root has exited or is exiting, and so has every member of `pgid`.

    XNU's `killpg1` skips each `SZOMB` member and each member already off
    `proc_find` — from `proc_prepareexit`, which sets `P_REF_DEAD`, until
    `p_stat` becomes `SZOMB`, the stretch of `exit()` that closes the
    process's descriptors — and answers `EPERM` when it signalled none.
    Linux and FreeBSD count such members as found and deliver. A member
    that closed the run's last pipe and is still finishing `exit()` leaves
    exactly that group behind, so a hard kill the EOF triggers meets it.

    The root, the supervisor's unreaped child (its pid cannot be reused), is
    checked by pid as well: a root that left its group while alive still
    needs the direct signal. A live member re-sends the group signal, at
    most twice; one that still refuses leaves `EPERM` standing.
    */
    private bool noLiveTarget(int pgid, int root, int signal) @system nothrow @nogc
    {
        import core.stdc.errno : errno;
        import core.sys.posix.signal : kill;

        uint rootGroup;
        if (root <= 0 || liveness(root, rootGroup) != Liveness.exiting)
            return false;
        foreach (attempt; 0 .. 3)
        {
            if (attempt > 0)
            {
                if (kill(-pgid, signal) == 0)
                    return true;
                if (errno != EPERM)
                    return false;
            }
            if (onlyExitedMembers(pgid))
                return true;
        }
        return false;
    }

    version (unittest)
    {
        import core.sys.posix.spawn : posix_spawn, posix_spawnattr_destroy,
            posix_spawnattr_init, posix_spawnattr_setflags,
            posix_spawnattr_setpgroup, posix_spawnattr_t, POSIX_SPAWN_SETPGROUP;
        import core.sys.posix.sys.wait : idtype_t, siginfo_t, waitid, WEXITED,
            WNOWAIT;
        import sparkles.event_horizon.live : SigInfo; // druntime's is undersized

        /// Spawns `path` in process group `pgroup` (0: a group of its own),
        /// with no inherited descriptors beyond the standard three.
        private int spawnInGroup(const(char)* path, int pgroup) @system nothrow @nogc
        {
            enum short POSIX_SPAWN_CLOEXEC_DEFAULT = 0x4000; // <spawn.h>, Darwin
            posix_spawnattr_t attr;
            posix_spawnattr_init(&attr);
            scope (exit) posix_spawnattr_destroy(&attr);
            posix_spawnattr_setflags(&attr,
                cast(short)(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT));
            posix_spawnattr_setpgroup(&attr, pgroup);
            int pid;
            char*[3] argv = [cast(char*) path, cast(char*) "30".ptr, null];
            return posix_spawn(&pid, path, null, &attr, argv.ptr, null) == 0 ? pid : -1;
        }

        /// Waits for `pid` to exit and leaves it a zombie.
        private bool pinZombie(int pid) @system nothrow @nogc
        {
            import core.stdc.errno : errno, EINTR;

            SigInfo info;
            int got;
            do
                got = waitid(idtype_t.P_PID, pid, cast(siginfo_t*) &info, WEXITED | WNOWAIT);
            while (got != 0 && errno == EINTR);
            return got == 0;
        }
    }

    version (unittest)
    {
        import sparkles.test_runner.attributes : serial;

        @("supervise.signalGroup.darwinZombieOnlyGroup")
        @serial
        @system
        unittest
        {
            import core.stdc.errno : errno;
            import core.sys.posix.signal : kill;
            import core.sys.posix.sys.wait : waitpid;

            const root = spawnInGroup("/usr/bin/true", 0);
            assert(root > 0);
            scope (exit) cast(void) waitpid(root, null, 0);
            assert(pinZombie(root));

            // The pinned zombie is the group's one member, and XNU refuses the
            // group signal that Linux delivers.
            assert(kill(-root, SIGKILL) != 0 && errno == EPERM);
            assert(noLiveTarget(root, root, SIGKILL));
        }

        @("supervise.signalGroup.darwinGroupOfZombies")
        @serial
        @system
        unittest
        {
            import core.stdc.errno : errno;
            import core.sys.posix.signal : kill;
            import core.sys.posix.sys.wait : waitpid;

            // Besides the root's pinned zombie, the group holds another exited
            // member, as it does while a member finishes `exit()`. XNU refuses
            // the group signal; nothing live is left to kill.
            const root = spawnInGroup("/usr/bin/true", 0);
            assert(root > 0);
            scope (exit) cast(void) waitpid(root, null, 0);
            assert(pinZombie(root));
            const other = spawnInGroup("/usr/bin/true", root);
            assert(other > 0);
            scope (exit) cast(void) waitpid(other, null, 0);
            assert(pinZombie(other));

            enum uint PROC_PGRP_ONLY = 2;
            int[4] members;
            assert(proc_listpids(PROC_PGRP_ONLY, root, members.ptr,
                cast(int) members.sizeof) == 2 * int.sizeof, "two zombies listed");
            assert(kill(-root, SIGKILL) != 0 && errno == EPERM);
            assert(noLiveTarget(root, root, SIGKILL));
        }

        @("supervise.signalGroup.darwinLiveTargetIsNeverProvenGone")
        @serial
        @system
        unittest
        {
            import core.sys.posix.signal : kill;
            import core.sys.posix.sys.wait : waitpid;

            const root = spawnInGroup("/usr/bin/true", 0);
            assert(root > 0);
            scope (exit) cast(void) waitpid(root, null, 0);
            assert(pinZombie(root));
            const live = spawnInGroup("/bin/sleep", root);
            assert(live > 0);
            scope (exit)
            {
                cast(void) kill(live, SIGKILL);
                cast(void) waitpid(live, null, 0);
            }

            // A live member: the group is not all exited, and a live root (here
            // `live`, by pid) is never taken for an exited one.
            assert(!onlyExitedMembers(root));
            assert(!noLiveTarget(root, live, SIGKILL));
            assert(!onlyExitedMembers(root + 1_000_000), "no such group lists nothing");

            assert(kill(live, SIGKILL) == 0 && pinZombie(live));
            assert(onlyExitedMembers(root), "both members are zombies now");
        }
    }
}

version (Windows)
private KillOutcome signalGroup(ref Run run, int signal) @trusted nothrow
{
    // The handle and the job pin identity until the reap: no stale target.
    if (run.processGroup <= 0)
        return KillOutcome(KillResult.notAttempted, 0);
    version (unittest)
        if (run.signalAttempts !is null)
            ++*run.signalAttempts;
    if (signal == SIGCONT)
        return KillOutcome(KillResult.notAttempted, 0); // nothing is stopped
    if (signal == SIGTERM)
    {
        // A console break to the child's group, when it shares a console;
        // otherwise no soft signal is deliverable and the grace still runs.
        if (sendConsoleBreak(*run.child))
            return KillOutcome(KillResult.delivered, 0);
        run.softSignalUndelivered = true;
        return KillOutcome(KillResult.notAttempted, 0);
    }
    // The hard stage: the whole job, descendants and nested jobs included.
    auto killed = run.child.killGroup();
    return killed.hasError ? KillOutcome(KillResult.failed, killed.error.code)
        : KillOutcome(KillResult.delivered, 0);
}

version (Posix)
private KillOutcome signalGroup(ref Run run, int signal) @trusted nothrow
{
    import core.stdc.errno : errno;
    import core.sys.posix.signal : kill_ = kill;

    if (run.processGroup <= 0)
        return KillOutcome(KillResult.notAttempted, 0);
    version (unittest)
        if (run.signalAttempts !is null)
            ++*run.signalAttempts;
    if (kill_(-run.processGroup, signal) == 0)
        return KillOutcome(KillResult.delivered, 0);
    const err = errno;
    version (OSX)
        if (err == EPERM && noLiveTarget(run.processGroup, run.child.pid, signal))
            return KillOutcome(KillResult.delivered, 0);
    // The root-only fallback never proves the tree terminated.
    if (run.child.pid > 0)
        cast(void) kill_(run.child.pid, signal);
    return KillOutcome(err == ESRCH ? KillResult.targetAbsent : KillResult.failed, err);
}

/// The graceful request: TERM, then CONT so a stopped tree can act on it.
private void sendTerm(ref Run run) @trusted nothrow
{
    if (run.termSent)
        return;
    run.termSent = true;
    cast(void) signalGroup(run, SIGTERM);
    cast(void) signalGroup(run, SIGCONT);
}

// ── the run ─────────────────────────────────────────────────────────────────

package IoResult!SupervisedProcessResult superviseImpl(ref Sched s,
    scope const(char[])[] argv,
    in SupervisedProcessConfig cfg,
    scope const(ubyte)[] stdinBytes,
    scope ProcessEventSink onEvent,
    scope RelayTestHook beforeHandle,
    int* signalAttempts = null,
    int testObserverErrno = 0,
    scope RelayHandledTestHook afterHandle = null,
    StdinFeed* stdinFeed = null) @trusted
{
    import core.atomic : atomicOp;

    SupervisedProcessResult result;

    // ① pure validation, before any resource exists.
    auto valid = validateConfig(cfg);
    if (valid.hasError)
        return ioErr!SupervisedProcessResult(valid.error);

    // ② the reap must never depend on a resource acquired after the child
    // exists: the shared pool and this scheduler's inbox waker come first.
    auto poolGot = sharedBlockingPool();
    if (poolGot.hasError)
        return ioErr!SupervisedProcessResult(poolGot.error);
    auto pool = poolGot.value;
    auto prepared = pool.prepare(s);
    if (prepared.hasError)
        return ioErr!SupervisedProcessResult(prepared.error);

    // On the heap, not in this frame (see `Run`), and destroyed as the frame
    // would have destroyed it: once, when this function returns, after every
    // scope guard below has run and every worker holding it has ended.
    auto runOwner = makeUnique!Run();
    auto run = runOwner.ptr;
    run.sched = &s;
    // A drain window's alarm, armed by its transition whether or not the
    // clock fiber lives (`Run.requestClock`), leaves the scheduler's list
    // before the run it names is destroyed.
    scope (exit)
        foreach (ref slot; run.clocks)
            s.disarmAlarm(slot.alarm);
    run.pool = pool;
    run.collect = cfg.collectOutput;
    run.collectCap = cfg.maxCapturedBytes;
    run.sink = onEvent;
    run.stdoutFramer.maxLineBytes = cfg.maxLineBytes;
    run.stderrFramer.maxLineBytes = cfg.maxLineBytes;
    version (unittest)
    {
        run.signalAttempts = signalAttempts;
        run.testObserverErrno = testObserverErrno;
        run.beforeHandle = beforeHandle;
        run.afterHandle = afterHandle;
    }

    // ③ the run cgroup (Linux): created before the child, degraded — never
    // failed — when the host refuses; a partial creation still owns cleanup.
    version (linux)
    {
        const runId = atomicOp!"+="(runCounter, 1);
        auto created = cgroupCreate(s, pool, run.cgroup, runId, false, cfg.memoryMax, cfg.runGroup);
        if (created.hasError)
            return ioErr!SupervisedProcessResult(created.error);
        run.cgroupOwned = run.cgroup.canKill;
        // Capability negotiation, after the probe and before the child.
        if (cfg.residualPolicy == ResidualPolicy.wait && !run.cgroupOwned)
        {
            if (run.cgroup.dirCreated)
                cast(void) cgroupCleanup(s, pool, run.cgroup, 10.msecs);
            return ioErr!SupervisedProcessResult(EOPNOTSUPP, OpKind.none,
                IoErrorStage.setup, "ResidualPolicy.wait needs an owned cgroup");
        }
    }
    else
    {
        if (cfg.residualPolicy == ResidualPolicy.wait)
            return ioErr!SupervisedProcessResult(EOPNOTSUPP, OpKind.none,
                IoErrorStage.setup, "ResidualPolicy.wait needs an owned cgroup");
    }

    // ④ spawn: supervise owns the group (§13.7) and pipes both streams
    // (§13.5) so they can always be drained.
    ProcessConfig spawnCfg = cfg.process;
    spawnCfg.newProcessGroup = true;
    spawnCfg.stdoutSpec = StdioSpec(StdioMode.pipe);
    spawnCfg.stderrSpec = cfg.process.stderrSpec.mode == StdioMode.mergeStdout
        ? cfg.process.stderrSpec : StdioSpec(StdioMode.pipe);
    if (stdinBytes !is null && spawnCfg.stdinSpec.mode == StdioMode.inherit)
        spawnCfg.stdinSpec = StdioSpec(StdioMode.pipe);
    if (stdinFeed !is null)
        spawnCfg.stdinSpec = StdioSpec(StdioMode.pipe);
    // §13.7: the child starts in its run cgroup, so nothing it forks runs
    // outside it, even before the supervisor is scheduled again.
    version (linux)
        if (run.cgroupOwned)
            spawnCfg.cgroupFd = run.cgroup.dirFd;

    auto spawned = spawnProcess(argv, spawnCfg);
    if (spawned.hasError)
    {
        version (linux)
            if (run.cgroup.dirCreated)
                cast(void) cgroupCleanup(s, pool, run.cgroup, 10.msecs);
        result.end = ProcessEnd.spawnFailed;
        result.spawnError = spawned.error;
        return ioOk(move(result));
    }
    auto child = move(spawned.value);
    version (unittest)
        testLastSupervisedPid = child.pid;
    run.child = &child;
    run.processGroup = child.pid;
    run.startedAt = MonoTime.currTime;
    scope (exit)
    {
        child.stdinW.close();
        child.stdoutR.close();
        child.stderrR.close();
        child.ptyMaster.close();
    }

    // ⑤ post-spawn migration, inline: a `cgroup.procs` write is a bounded
    // in-memory kernfs operation, and its latency is what closes the race
    // against a child that forks at once — a pool round trip would lose
    // it. Failure degrades sampling (and `wait`) only; the pgid is armed.
    version (linux)
    {
        // Before the migration: the score is what an OOM kill reads, and a
        // failure to set it changes nothing else about the run.
        if (cfg.oomScoreAdj != int.min)
        {
            import sparkles.event_horizon.cgroup : writeOomScoreAdj;

            cast(void) writeOomScoreAdj(child.pid, cfg.oomScoreAdj);
        }
        if (run.cgroupOwned && child.inCgroup)
            run.migrated = run.startedInCgroup = true;
        else if (run.cgroupOwned)
        {
            // Where libc or the kernel cannot start a child in its cgroup, a
            // migration as soon as it is spawned: a child it forked first
            // stays where it began (§13.7).
            const err = migrateInto(run.cgroup, child.pid);
            run.migrated = err == 0;
            if (err != 0 && cfg.residualPolicy == ResidualPolicy.wait)
            {
                run.residualDegraded = true;
                run.residualError = ioError(err, OpKind.none, IoErrorStage.submit,
                    "cgroup: migration into the run cgroup failed");
            }
        }
        run.sampler.anchor(child.pid, run.migrated ? &run.cgroup : null);
    }
    else
        run.sampler.anchor(child.pid, rootJobOf(child)); // the job on Windows
    version (Windows)
        run.sampler.anchorRoot(cast(void*) child.process.borrowFd.fd);
    scope (exit) run.sampler.finish();

    if (stdinBytes !is null)
        run.stdinCopy ~= stdinBytes;
    run.stdinFeed = stdinFeed;
    run.sampleInterval = cfg.sampleInterval;

    // The shield: an isProtected node on THIS frame; workers spawn beneath
    // it and only this fiber ends them. The unlink hook's context is this
    // frame too, which outlives the scope's join.
    CancelContext shield;
    shield.isProtected = true;
    auto unlinkShield = delegate() nothrow @nogc {
        if (shield.parent !is null)
            shield.parent.removeChild(&shield);
    };

    auto rp = run;
    auto childP = &child;
    auto schedP = &s;
    const policy = cfg.residualPolicy;
    const config = cfg;

    Throwable primaryDefect;
    IoError admissionError;
    bool admissionFailed;

    auto outcome = withScope!((ref sc) {
        sc.node.addChild(&shield);
        sc.onExit(unlinkShield);

        // ── workers: heap objects, never frame captures ──────────────────
        // A fiber body that captured a nested function's parameters would
        // read a dead frame once that function returned (dip1000 infers the
        // delegate parameter `scope` and allocates no closure); bound
        // methods of heap objects carry their state explicitly.
        void spawnWorker(FiberContext** slot, void delegate() body)
        {
            auto shell = new WorkerShell(rp, schedP, slot, body);
            if (!sc.spawnShielded(&shell.run, &shield))
                admissionFailed = true;
        }

        // The root observer: exactly one WNOWAIT wait, ever.
        rp.observer = RootObserverState.initializing;
        spawnWorker(&rp.observerCtx, &(new ObserverWorker(rp, schedP, childP)).run);
        if (admissionFailed)
            rp.observer = RootObserverState.notAdmitted;

        if (!admissionFailed)
        {
            if (childP.stdoutR.valid)
                spawnWorker(&rp.stdoutCtx,
                    &(new DrainWorker(rp, schedP, childP.stdoutR.borrowFd(), ProcessStream.stdout_)).run);
            else
                rp.stdoutFinished = true;
        }
        if (!admissionFailed)
        {
            if (childP.stderrR.valid)
                spawnWorker(&rp.stderrCtx,
                    &(new DrainWorker(rp, schedP, childP.stderrR.borrowFd(), ProcessStream.stderr_)).run);
            else
                rp.stderrFinished = true;
        }

        // The stdin worker: sole owner of the descriptor while it lives.
        if (childP.stdinW.valid && !admissionFailed)
            spawnWorker(&rp.stdinCtx, &(new StdinWorker(rp, schedP, childP)).run);

        // The clock: six one-shot alarms, armed on request, ring-free.
        if (!admissionFailed)
            spawnWorker(&rp.clockCtx, &(new ClockWorker(rp, schedP)).run);

        // The sampler: every sample on the public lane; final sample by
        // request/ack, before the reap.
        if (!admissionFailed)
        {
            rp.samplerState = SamplerState.initializing;
            spawnWorker(&rp.samplerCtx, &(new SamplerWorker(rp, schedP)).run);
            if (admissionFailed)
                rp.samplerState = SamplerState.notAdmitted;
        }

        // The evidence observer (`wait` only): bounded event-fd waits on the
        // public lane, reported with the epoch they were issued under.
        version (linux)
            if (policy == ResidualPolicy.wait && !admissionFailed)
                spawnWorker(&rp.evidenceCtx, &(new EvidenceWorker(rp, schedP)).run);

        // The replacement observer is admitted now, while admission failure
        // still has the ordinary emergency answer (kill before observing);
        // a failed observer later merely activates it.
        if (!admissionFailed)
            spawnWorker(&rp.laneObserverCtx, &(new LaneObserverWorker(rp, schedP, childP)).run);

        // ── the supervisor: a nested struct so its methods may call each
        // other in any order (nested functions cannot be forward-referenced)
        struct Ctl
        {
            // A drain window starts at its transition, and its expiry is
            // armed there: a clock fiber resumed late behind ready work
            // neither moves it later (codex review 32, finding 5) nor lets
            // a sweep miss it (codex review 33, finding 7).
            void armClock(ClockKind kind, Duration after)
                => rp.requestClock(kind, after);

            /// Stops the evidence worker wherever it parks: its parks are all
            /// manual (the initial wait, the pool wait, the alarm backoff),
            /// so a wake is always safe and always sufficient.
            void stopEvidenceWorker()
            {
                rp.stopEvidence = true;
                if (rp.evidenceCtx !is null)
                    schedP.wake(rp.evidenceCtx);
            }

            void stopStdinWorker()
            {
                rp.stopStdin = true;
                if (rp.stdinCtx !is null)
                    interruptFiber(rp.stdinCtx, Interrupt(InterruptKind.cancelled));
                else
                    childP.stdinW.close();
            }

            void invoke(ProcessEvent ev)
            {
                if (rp.sink is null || rp.sinkDefect !is null)
                    return;
                try
                    rp.sink(ev);
                catch (Throwable defect)
                {
                    rp.sinkDefect = defect;
                    rp.sink = null;
                    requestTermination(ProcessEnd.cancelled);
                }
                // A callback may cancel the enclosing scope synchronously:
                // that is the first trigger from this instant, and every
                // later step of this handler runs with it latched.
                if (!rp.cancelledLatched && interruptRequested(*schedP.currentContext()))
                {
                    rp.cancelledLatched = true;
                    requestTermination(ProcessEnd.cancelled);
                }
            }

            void rememberError(IoError error)
            {
                if (!rp.hasOperationError)
                {
                    rp.hasOperationError = true;
                    rp.operationError = error;
                }
            }

            /// The hard kill: pgid SIGKILL, then `cgroup.kill` on the lane;
            /// recorded outcomes; the settle or the live-root block.
            void executeHardKill()
            {
                rp.tree = TreeState.killQueued;
                ++rp.treeEpoch;
                rp.killExecuted = true;
                rp.pgidKill = signalGroup(*rp, SIGKILL);
                version (linux)
                {
                    if (rp.cgroupOwned)
                    {
                        // Termination-critical admission is cancellation-safe
                        // on its own: a cancellation that arrived inside the
                        // current handler (a callback cancelling the scope)
                        // has not latched the loop's protection yet.
                        auto killed = protect!(() => cgroupKill(*schedP, rp.pool, rp.cgroup))(*schedP);
                        rp.cgroupKillOutcome = killed.hasError
                            ? KillOutcome(KillResult.failed, killed.error.code)
                            : KillOutcome(KillResult.delivered, 0);
                    }
                    combineKill(rp.pgidKill, rp.cgroupKillOutcome, rp.cgroupOwned,
                        rp.terminationDegraded, rp.terminationError);
                    const cgroupWorked = rp.cgroupOwned
                        && rp.cgroupKillOutcome.kind == KillResult.delivered;
                }
                else
                {
                    combineKill(rp.pgidKill, rp.cgroupKillOutcome, false,
                        rp.terminationDegraded, rp.terminationError);
                    enum cgroupWorked = false;
                }
                const pgidWorked = rp.pgidKill.kind == KillResult.delivered;
                if (!pgidWorked && !cgroupWorked && !rp.rootResolved)
                {
                    // No ownership boundary permits returning with a live root
                    // we could not kill: blocked pending its natural exit.
                    rp.tree = TreeState.killFailedAwaitRoot;
                    return;
                }
                settleKill();
            }

            void settleKill()
            {
                rp.tree = TreeState.killSettled;
                if (rp.streamsTerminal)
                    rp.tree = TreeState.drainDone;
                else
                    armClock(ClockKind.drain, config.killDrainWindow);
            }

            void fallbackEdge(IoError why)
            {
                if (!rp.residualDegraded)
                {
                    rp.residualDegraded = true;
                    rp.residualError = why;
                }
                stopEvidenceWorker();
                rp.tree = TreeState.graceArmed;
                rp.grace = GraceKind.fallback;
                ++rp.treeEpoch;
                if (rp.streamsTerminal)
                    executeHardKill();
                else
                    armClock(ClockKind.fallback, config.outputGrace);
            }

            // Ends `stream` at a forced EOF, an EOF to the framer (§13.6):
            // the fragment the stream delivered before it is emitted, never
            // discarded (codex review 28, finding 6).
            void forceStream(ProcessStream stream)
            {
                const isOut = stream == ProcessStream.stdout_;
                rp.eofForced = true;
                rp.forcing[isOut ? 0 : 1] = false;
                (isOut ? rp.stdoutFramer : rp.stderrFramer).flushEof(stream,
                    (ProcessStream s, const(ubyte)[] bytes, bool terminated, bool truncated) {
                        ProcessEvent ev;
                        ev.kind = ProcessEventKind.line;
                        ev.line = ProcessLine(s, bytes, terminated, truncated);
                        invoke(ev);
                    });
                if (isOut)
                {
                    rp.stdoutFinished = rp.stdoutForced = true;
                    if (rp.stdoutCtx !is null)
                        interruptFiber(rp.stdoutCtx, Interrupt(InterruptKind.cancelled));
                }
                else
                {
                    rp.stderrFinished = rp.stderrForced = true;
                    if (rp.stderrCtx !is null)
                        interruptFiber(rp.stderrCtx, Interrupt(InterruptKind.cancelled));
                }
            }

            /*
            A forced EOF ends each stream still open at the cutoff the
            drain window's expiry took (`Run.takeCut`), but only once the
            reads its worker made before it are handled (codex review 29,
            finding 6; agy review 29, finding 9): a read the relay holds,
            or the worker holds while the relay is full, is output from
            before the forced EOF, and a read made after it is ignored.
            */
            void forceEof()
            {
                foreach (stream; [ProcessStream.stdout_, ProcessStream.stderr_])
                {
                    const isOut = stream == ProcessStream.stdout_;
                    const i = isOut ? 0 : 1;
                    if ((isOut ? rp.stdoutFinished : rp.stderrFinished) || rp.forcing[i])
                        continue;
                    if (rp.handledSeq[i] < rp.cutAt[i])
                    {
                        rp.forcing[i] = true;
                        continue;
                    }
                    forceStream(stream);
                }
                onStreamsTerminal();
            }

            // A forced EOF that waited ends each stream once the reads made
            // before it are handled.
            void completeForcing()
            {
                bool forced;
                foreach (stream; [ProcessStream.stdout_, ProcessStream.stderr_])
                {
                    const isOut = stream == ProcessStream.stdout_;
                    const i = isOut ? 0 : 1;
                    if (!rp.forcing[i])
                        continue;
                    if (isOut ? rp.stdoutFinished : rp.stderrFinished)
                        rp.forcing[i] = false;
                    else if (rp.handledSeq[i] >= rp.cutAt[i])
                    {
                        forceStream(stream);
                        forced = true;
                    }
                }
                if (forced)
                    onStreamsTerminal();
            }

            // A stream's read handled, for the forced EOF's cutoff.
            void handled(const ref RelayMessage msg)
            {
                const i = msg.stream == ProcessStream.stdout_ ? 0 : 1;
                if (msg.seq > rp.handledSeq[i])
                    rp.handledSeq[i] = msg.seq;
            }

            void onStreamsTerminal()
            {
                if (!rp.streamsTerminal)
                    return;
                final switch (rp.tree)
                {
                case TreeState.graceArmed:
                    // The output grace ends with the output; a requested grace
                    // has nothing left to wait for once the root is resolved too.
                    if (rp.grace != GraceKind.requested || rp.rootResolved)
                        executeHardKill();
                    break;
                case TreeState.detached:
                    rp.tree = TreeState.detachedDrained;
                    ++rp.treeEpoch;
                    break;
                case TreeState.killSettled:
                    rp.tree = TreeState.drainDone;
                    break;
                case TreeState.live:
                case TreeState.waitPopulated:
                case TreeState.waited:
                case TreeState.detachedDrained:
                case TreeState.killQueued:
                case TreeState.killFailedAwaitRoot:
                case TreeState.drainDone:
                    break;
                }
            }

            void onRootObserved()
            {
                final switch (rp.tree)
                {
                case TreeState.live:
                    final switch (policy)
                    {
                    case ResidualPolicy.bounded:
                        if (rp.streamsTerminal)
                            executeHardKill();
                        else
                        {
                            rp.tree = TreeState.graceArmed;
                            rp.grace = GraceKind.natural;
                            ++rp.treeEpoch;
                            armClock(ClockKind.descendant, config.outputGrace);
                        }
                        break;
                    case ResidualPolicy.wait:
                        version (linux)
                        {
                            if (rp.residualDegraded || !rp.migrated)
                            {
                                fallbackEdge(rp.residualDegraded ? rp.residualError
                                    : ioError(EOPNOTSUPP, OpKind.none, IoErrorStage.setup,
                                        "the root never entered the run cgroup"));
                                break;
                            }
                            rp.tree = TreeState.waitPopulated;
                            ++rp.treeEpoch;
                            rp.evidenceEpoch = rp.treeEpoch;
                            rp.evidenceActive = true;
                            if (rp.evidenceCtx !is null)
                                schedP.wake(rp.evidenceCtx);
                        }
                        else
                            assert(0, "wait was refused at negotiation");
                        break;
                    case ResidualPolicy.detach:
                        rp.tree = TreeState.detached;
                        ++rp.treeEpoch;
                        if (rp.streamsTerminal)
                            rp.tree = TreeState.detachedDrained;
                        else
                            armClock(ClockKind.detachDrain, config.killDrainWindow);
                        break;
                    }
                    break;
                case TreeState.killFailedAwaitRoot:
                    settleKill();
                    break;
                case TreeState.graceArmed:
                    if (rp.grace == GraceKind.requested && rp.streamsTerminal)
                        executeHardKill(); // TERM delivered, output over, root gone
                    break;
                case TreeState.waitPopulated:
                case TreeState.waited:
                case TreeState.detached:
                case TreeState.detachedDrained:
                case TreeState.killQueued:
                case TreeState.killSettled:
                case TreeState.drainDone:
                    break;
                }
            }

            /// The one transition owner for every termination trigger.
            void requestTermination(ProcessEnd cause)
            {
                decideEnd(*rp, cause);
                stopStdinWorker();
                final switch (rp.tree)
                {
                case TreeState.live:
                case TreeState.waitPopulated:
                case TreeState.waited:
                case TreeState.detached:
                    break; // signal below
                case TreeState.graceArmed:
                    if (rp.grace == GraceKind.requested)
                        return; // first trigger wins: no re-arm, no duplicate TERM
                    break;
                case TreeState.detachedDrained:
                case TreeState.killQueued:
                case TreeState.killSettled:
                case TreeState.killFailedAwaitRoot:
                case TreeState.drainDone:
                    return; // the kill is scheduled or done: no signalling
                }
                if (rp.tree == TreeState.waitPopulated)
                    stopEvidenceWorker();
                sendTerm(*rp);
                rp.tree = TreeState.graceArmed;
                rp.grace = GraceKind.requested;
                ++rp.treeEpoch;
                // Nothing observable remains once the root is resolved and
                // the output is over: the requested grace would only idle.
                if (rp.rootResolved && rp.streamsTerminal)
                    executeHardKill();
                else
                    armClock(ClockKind.grace, config.terminateGrace);
            }

            void processPending()
            {
                while (rp.pending != 0)
                {
                    const bits = rp.pending;
                    rp.pending = 0; // clear before processing: a re-set survives
                    if (bits & Pending.timeoutExpired)
                        requestTermination(ProcessEnd.timedOut);
                    if ((bits & Pending.graceExpired) && rp.tree == TreeState.graceArmed
                        && rp.pendingEpoch[ClockKind.grace] == rp.treeEpoch)
                        executeHardKill();
                    if ((bits & Pending.descendantExpired) && rp.tree == TreeState.graceArmed
                        && rp.grace == GraceKind.natural
                        && rp.pendingEpoch[ClockKind.descendant] == rp.treeEpoch)
                        executeHardKill();
                    if ((bits & Pending.fallbackExpired) && rp.tree == TreeState.graceArmed
                        && rp.grace == GraceKind.fallback
                        && rp.pendingEpoch[ClockKind.fallback] == rp.treeEpoch)
                        executeHardKill();
                    // The clock took the cutoff at expiry, in the state that
                    // forces the EOF: the forced EOF follows it.
                    if (bits & (Pending.drainExpired | Pending.detachDrainExpired))
                        forceEof();
                    if ((bits & Pending.evidenceEmpty) && rp.tree == TreeState.waitPopulated
                        && rp.evidenceEpoch == rp.treeEpoch)
                    {
                        rp.tree = TreeState.waited;
                        ++rp.treeEpoch;
                        stopEvidenceWorker();
                    }
                    if ((bits & Pending.evidenceFailed) && rp.tree == TreeState.waitPopulated)
                        fallbackEdge(ioError(5 /* EIO */, OpKind.none, IoErrorStage.completion,
                            "cgroup populated evidence unavailable"));
                    if (bits & Pending.sampleReady)
                    {
                        ProcessEvent ev;
                        ev.kind = ProcessEventKind.sample;
                        ev.usage = rp.lastUsage;
                        invoke(ev);
                    }
                }
                completeForcing();
            }

            void recordSecondary(Throwable defect)
            {
                if (rp.secondaryDefect is null)
                    rp.secondaryDefect = defect;
                ++rp.secondaryDefectCount;
            }

            void handle(RelayMessage msg)
            {
                version (unittest)
                    if (rp.beforeHandle !is null && rp.control == ControlState.running)
                        rp.beforeHandle(msg.kind);
                final switch (msg.kind)
                {
                case RelayKind.bytes:
                    rp.testObserverArmed = true;
                    const isOut = msg.stream == ProcessStream.stdout_;
                    if ((isOut ? rp.stdoutForced : rp.stderrForced) || rp.pastCut(msg))
                        break; // late bytes of a forced stream are ignored
                    handled(msg);
                    const view = msg.bytes[];
                    if (rp.collect)
                    {
                        auto buf = isOut ? &rp.stdout_ : &rp.stderr_;
                        auto cut = isOut ? &rp.stdoutTruncated : &rp.stderrTruncated;
                        const cap = rp.collectCap;
                        if (cap == 0 || buf.length + view.length <= cap)
                            *buf ~= view;
                        else
                        {
                            if (buf.length < cap)
                                *buf ~= view[0 .. cap - buf.length];
                            *cut = true;
                        }
                    }
                    (isOut ? rp.stdoutFramer : rp.stderrFramer).push(view, msg.stream,
                        (ProcessStream stream, const(ubyte)[] bytes, bool terminated,
                            bool truncated) {
                            ProcessEvent ev;
                            ev.kind = ProcessEventKind.line;
                            ev.line = ProcessLine(stream, bytes, terminated, truncated);
                            invoke(ev);
                        });
                    break;
                case RelayKind.streamEof:
                    if ((msg.stream == ProcessStream.stdout_ ? rp.stdoutForced : rp.stderrForced)
                        || rp.pastCut(msg))
                        break;
                    handled(msg);
                    (msg.stream == ProcessStream.stdout_ ? rp.stdoutFramer : rp.stderrFramer)
                        .flushEof(msg.stream, (ProcessStream stream, const(ubyte)[] bytes,
                            bool terminated, bool truncated) {
                            ProcessEvent ev;
                            ev.kind = ProcessEventKind.line;
                            ev.line = ProcessLine(stream, bytes, terminated, truncated);
                            invoke(ev);
                        });
                    if (msg.stream == ProcessStream.stdout_)
                        rp.stdoutFinished = true;
                    else
                        rp.stderrFinished = true;
                    onStreamsTerminal();
                    break;
                case RelayKind.readError:
                    if (rp.pastCut(msg))
                        break; // the forced EOF ends the stream
                    handled(msg);
                    rememberError(msg.error);
                    if (msg.stream == ProcessStream.stdout_)
                        rp.stdoutFinished = true;
                    else
                        rp.stderrFinished = true;
                    requestTermination(ProcessEnd.cancelled);
                    onStreamsTerminal();
                    break;
                case RelayKind.rootObserved:
                    onRootObserved();
                    break;
                case RelayKind.rootLost:
                    // The reap right is gone and numeric identity is not pinned:
                    // clear it now; the terminal sequence skips the reap.
                    rememberError(msg.error);
                    rp.reap = ReapOutcome.lostToExternalReaper;
                    childP.pid = -1;
                    rp.processGroup = -1;
                    requestTermination(ProcessEnd.cancelled);
                    onRootObserved();
                    break;
                case RelayKind.rootFailed:
                    // Not an observation: the root's exit is still unknown.
                    // Termination is requested, and the observation moves to
                    // finite lane probes so sampling and the reap wait for it.
                    rememberError(msg.error);
                    requestTermination(ProcessEnd.cancelled);
                    startLaneObserver();
                    break;
                case RelayKind.workerDefect:
                    // The first primary defect wins; one arriving during the
                    // terminal or emergency phase is recorded, never rethrown
                    // — a throw there would skip the worker stop and hang
                    // the join.
                    if (rp.control != ControlState.running)
                    {
                        recordSecondary(msg.defect);
                        break;
                    }
                    throw msg.defect;
                case RelayKind.wake:
                    break;
                }
                processPending();
                version (unittest)
                    version (linux)
                        if (rp.afterHandle !is null && rp.control == ControlState.running)
                            rp.afterHandle(msg.kind, rp.cgroupOwned, rp.migrated,
                                rp.cgroup.path[]);
            }

            /// Hands a failed observer's observation to the pre-admitted lane
            /// worker (an activation wake, never an admission). Should that
            /// worker already have ended, the fallback kills first and then
            /// probes inline under protect, so the observation can never
            /// wait on an exit only the kill can cause.
            void startLaneObserver()
            {
                if (rp.observer != RootObserverState.failed)
                    return;
                rp.observer = RootObserverState.laneOwned;
                rp.laneActive = true;
                if (rp.laneObserverCtx !is null)
                {
                    schedP.wake(rp.laneObserverCtx);
                    return;
                }
                // No worker (it already ended): kill first, so the inline
                // observation cannot wait on an exit only the kill can cause.
                if (!rp.killIssued)
                    executeHardKill();
                cast(void) protect!(() { observeRootOnLane(); return 0; })(*schedP);
            }

            /// One main-loop iteration: a relay take and its handling.
            /// Cancellation makes the whole iteration protected — the kill's
            /// lane admission and every transition run inside it.
            void iterate()
            {
                auto next = rp.relay.take(*schedP);
                if (next.hasError)
                {
                    if (rp.cancelledLatched)
                        return; // only a closed relay could reach here
                    rp.cancelledLatched = true;
                    requestTermination(ProcessEnd.cancelled);
                    processPending();
                    return;
                }
                handle(move(next.value));
            }

            /// The sampler-finalization barrier (§13.8): before the reap.
            void finalizeSampler(FinalSampleMode mode)
            {
                final switch (rp.samplerState)
                {
                case SamplerState.notAdmitted:
                case SamplerState.skipped:
                case SamplerState.exited:
                case SamplerState.acked:
                    rp.sampler.usage.samplingDegraded |= !rp.samplerAcked;
                    return;
                case SamplerState.initializing:
                    rp.samplerState = SamplerState.skipped;
                    rp.sampler.usage.samplingDegraded = true;
                    return;
                case SamplerState.finalRequested:
                    break;
                case SamplerState.running:
                    rp.samplerState = SamplerState.finalRequested;
                    rp.finalMode = mode;
                    if (rp.samplerCtx !is null)
                        schedP.wake(rp.samplerCtx);
                    break;
                }
                // Level-triggered: the ack bit is published before its wake
                // token, so a check-then-park cannot lose an early ack.
                while (rp.samplerState == SamplerState.finalRequested)
                {
                    auto next = protect!(() => rp.relay.take(*schedP))(*schedP);
                    if (next.hasError)
                        break;
                    handle(move(next.value));
                }
                // The sampler's exit follows its ack at once; the ack is
                // the sticky bit, the state is the lifecycle.
                if (!rp.samplerAcked)
                    rp.sampler.usage.samplingDegraded = true;
            }

            /// Consumes or diagnoses the reap right (the §13.7 result table).
            void reapRoot()
            {
                if (rp.reap != ReapOutcome.notApplicable)
                    return; // consumed or proven lost already
                if (rp.observer == RootObserverState.lost)
                    return; // recorded once, at observation time
                // The reap closes the job, whose kill-on-close would end a
                // residual that `detach` promised to leave alone.
                version (Windows)
                    if (policy == ResidualPolicy.detach)
                        detachJob(*childP);
                uint retries;
                for (;;)
                {
                    auto waited = .wait(*schedP, *childP);
                    if (waited.hasValue)
                    {
                        rp.status = waited.value;
                        rp.reap = ReapOutcome.reaped;
                        rp.processGroup = -1;
                        return;
                    }
                    if (waitLostReapRight(waited.error))
                    {
                        rememberError(waited.error);
                        rp.reap = ReapOutcome.lostToExternalReaper;
                        childP.pid = -1;
                        rp.processGroup = -1;
                        return;
                    }
                    if (retryProcessError(waited.error, retries++))
                    {
                        cast(void) sleep(*schedP, 1.msecs);
                        continue;
                    }
                    // Any other in-ring error: the identity is still pinned, so
                    // the termination-critical lane consumes it.
                    auto fallback = laneReap(*schedP, *childP);
                    if (fallback.hasValue)
                    {
                        rp.status = fallback.value;
                        rp.reap = ReapOutcome.reaped;
                        childP.pid = -1;
                        rp.processGroup = -1;
                        return;
                    }
                    if (waitLostReapRight(fallback.error))
                    {
                        rememberError(fallback.error);
                        rp.reap = ReapOutcome.lostToExternalReaper;
                        childP.pid = -1;
                        rp.processGroup = -1;
                        return;
                    }
                    // A reap that can neither succeed nor prove loss has no
                    // ownership boundary: no ordinary return exists.
                    schedP.fatal(fallback.error);
                }
            }

            void stopWorkers()
            {
                rp.stopClock = true;
                if (rp.clockCtx !is null)
                    schedP.wake(rp.clockCtx);
                rp.stopSampler = true;
                if (rp.samplerCtx !is null)
                    schedP.wake(rp.samplerCtx);
                stopEvidenceWorker();
                rp.stopLane = true;
                if (rp.laneObserverCtx !is null)
                    schedP.wake(rp.laneObserverCtx);
                stopStdinWorker();
                cancelTree(&shield, Interrupt(InterruptKind.cancelled));
            }

            /// The one authoritative terminal sequence (§13.7), under protect.
            void terminalSequence()
            {
                rp.control = ControlState.frozen;
                ++rp.treeEpoch;
                finalizeSampler(rp.observer == RootObserverState.lost
                    ? FinalSampleMode.cgroupOnly : FinalSampleMode.full);
                reapRoot();
                stopWorkers();
            }

            /// Lane-owned root observation for the emergency path when no
            /// observer is in flight: finite WNOHANG probes with alarm backoff.
            void observeRootOnLane()
            {
                rp.observer = RootObserverState.laneOwned;
                Duration backoff = 10.msecs;
                for (;;)
                {
                    ProbeJob job = {pid: childP.pid, child: childP};
                    auto ran = rp.pool.runMandatory(*schedP, &probeCall, &job);
                    if (ran.hasError)
                        schedP.fatal(ran.error);
                    final switch (job.kind)
                    {
                    case ProbeKind.observed:
                        rp.observedStatus = job.status;
                        rp.observer = RootObserverState.observed;
                        return;
                    case ProbeKind.lost:
                        rp.observer = RootObserverState.lost;
                        rp.reap = ReapOutcome.lostToExternalReaper;
                        childP.pid = -1;
                        rp.processGroup = -1;
                        return;
                    case ProbeKind.fatal:
                        schedP.fatal(ioError(job.errnoValue, OpKind.waitid,
                            IoErrorStage.completion, "root probe failed"));
                    case ProbeKind.pending:
                    case ProbeKind.retry:
                        break;
                    }
                    schedP.armAlarm(rp.probeAlarm, backoff);
                    while (!rp.probeAlarm.fired)
                        schedP.park();
                    schedP.disarmAlarm(rp.probeAlarm);
                    rp.probeAlarm.reset();
                    backoff = backoff * 2 > 1.seconds ? 1.seconds : backoff * 2;
                }
            }

            /// The pre-join emergency phase: a defect or a post-spawn admission
            /// failure. Protected as its first statement.
            void emergencyTeardown()
            {
                cast(void) protect!(() {
                    try
                        emergencyPhase();
                    catch (Throwable secondary)
                        recordSecondary(secondary);
                    // Unconditional: the join can only end once the owner
                    // has ended its shielded workers.
                    stopWorkers();
                    return 0;
                })(*schedP);
            }

            void emergencyPhase()
            {
                {
                    rp.control = ControlState.tearingDownEmergency;
                    ++rp.treeEpoch;
                    stopStdinWorker();
                    if (!rp.killIssued)
                        executeHardKill();
                    // Root observation before the sample: a delivered signal is
                    // not an observed exit.
                    while (!rp.rootResolved)
                    {
                        // No worker owns the observation: probe inline.
                        if (rp.observer == RootObserverState.notAdmitted
                            || rp.observer == RootObserverState.initializing
                            || rp.observer == RootObserverState.failed
                            || (rp.observer == RootObserverState.laneOwned
                                && rp.laneObserverCtx is null))
                        {
                            observeRootOnLane();
                            break;
                        }
                        // The in-flight WNOWAIT op or the lane worker owns it:
                        // rendezvous with its message.
                        auto next = rp.relay.take(*schedP);
                        if (next.hasError)
                            break;
                        final switch (next.value.kind)
                        {
                        case RelayKind.rootObserved:
                            break;
                        case RelayKind.rootLost:
                            rp.reap = ReapOutcome.lostToExternalReaper;
                            childP.pid = -1;
                            rp.processGroup = -1;
                            break;
                        case RelayKind.rootFailed:
                            observeRootOnLane();
                            break;
                        case RelayKind.workerDefect:
                            recordSecondary(next.value.defect);
                            break;
                        case RelayKind.bytes:
                            rp.testObserverArmed = true;
                            break;
                        case RelayKind.streamEof:
                        case RelayKind.readError:
                        case RelayKind.wake:
                            break;
                        }
                    }
                    finalizeSampler(rp.observer == RootObserverState.lost
                        ? FinalSampleMode.cgroupOnly : FinalSampleMode.full);
                    reapRoot();
                }
            }


        }

        Ctl ctl;
        if (admissionFailed)
        {
            // A post-spawn admission failure: the scope's sweep has latched
            // on this fiber; the emergency phase is protected and owns the
            // child until its reap right is consumed or proven lost.
            ctl.emergencyTeardown();
            return;
        }
        if (config.timeout > Duration.zero)
            ctl.armClock(ClockKind.timeout, config.timeout);

        try
        {
            while (!rp.terminal)
            {
                // An outer cancellation latches once; from then on every
                // iteration — take, transitions, the hard kill's lane
                // admission — runs under protect, so the latch can never
                // refuse the mandatory `cgroup.kill`.
                if (rp.cancelledLatched)
                    cast(void) protect!(() { ctl.iterate(); return 0; })(*schedP);
                else
                {
                    auto next = rp.relay.take(*schedP);
                    if (next.hasError)
                    {
                        rp.cancelledLatched = true;
                        cast(void) protect!(() {
                            ctl.requestTermination(ProcessEnd.cancelled);
                            ctl.processPending();
                            return 0;
                        })(*schedP);
                    }
                    else
                        ctl.handle(move(next.value));
                }
            }
            cast(void) protect!(() { ctl.terminalSequence(); return 0; })(*schedP);
        }
        catch (Throwable defect)
        {
            primaryDefect = defect;
            ctl.emergencyTeardown();
        }
    })(s);

    // ── the shared post-join finalization, under protect ──────────────────
    if (admissionFailed)
        admissionError = ioError(ENOBUFS, OpKind.none, IoErrorStage.submit,
            "supervision worker unavailable");

    auto ctx = s.currentContext();
    auto sP = &s;
    auto rp3 = run;
    cast(void) protect!(() {
        version (linux)
        {
            // §13.7: read before cleanup closes it.
            rp3.memoryLimitKilled = memoryLimitKilled(rp3.cgroup);
            if (rp3.cgroup.dirCreated)
            {
                // Under `detach` the residual may legitimately outlive the
                // run: no populated wait, a truthful leak report instead.
                const populatedWait = cfg.residualPolicy == ResidualPolicy.detach
                    ? Duration.zero : 2.seconds;
                auto cleaned = cgroupCleanup(*sP, rp3.pool, rp3.cgroup, populatedWait);
                rp3.cleanupLeaked = cleaned.hasError || cleaned.value;
            }
        }
        rp3.lastUsage = rp3.sampler.usage;
        rp3.lastUsage.wallTime = MonoTime.currTime - rp3.startedAt;
        if (canPublishExited(rp3.reap, rp3.stdoutFinished, rp3.stderrFinished)
            && rp3.sink !is null && rp3.sinkDefect is null)
        {
            ProcessEvent exited;
            exited.kind = ProcessEventKind.exited;
            exited.status = rp3.status;
            exited.end = rp3.end;
            exited.reap = rp3.reap;
            try
                rp3.sink(exited);
            catch (Throwable defect)
                rp3.sinkDefect = defect;
        }
        return 0;
    })(s);

    if (primaryDefect !is null)
    {
        if (run.sinkDefect !is null && run.sinkDefect !is primaryDefect)
        {
            // The first primary wins; the sink's is recorded, not rethrown.
        }
        throw primaryDefect;
    }
    if (run.sinkDefect !is null)
        throw run.sinkDefect;
    if (admissionFailed)
        return ioErr!SupervisedProcessResult(admissionError);
    if (run.hasOperationError)
        return ioErr!SupervisedProcessResult(run.operationError);
    if (outcome.hasError)
        return ioErr!SupervisedProcessResult(ECANCELED, OpKind.none,
            IoErrorStage.completion, "supervision worker failed");

    result.end = run.end;
    result.status = run.status;
    result.reap = run.reap;
    result.usage = run.lastUsage;
    version (linux)
    {
        result.memoryLimitSet = run.cgroup.memoryLimitSet;
        result.startedInCgroup = run.startedInCgroup;
        result.memoryLimitKilled = run.memoryLimitKilled;
    }
    result.stdout_ = move(run.stdout_);
    result.stderr_ = move(run.stderr_);
    result.truncatedLines = run.stdoutFramer.truncatedLines
        + run.stderrFramer.truncatedLines;
    result.stdoutTruncated = run.stdoutTruncated;
    result.stderrTruncated = run.stderrTruncated;
    result.eofForced = run.eofForced;
    result.eofForcedIncomplete = run.eofForcedIncomplete;
    result.terminationDegraded = run.terminationDegraded;
    result.terminationError = run.terminationError;
    result.residualPolicyDegraded = run.residualDegraded;
    result.residualPolicyError = run.residualError;
    result.cgroupCleanupLeaked = run.cleanupLeaked;
    result.softSignalUndelivered = run.softSignalUndelivered;
    return ioOk(move(result));
}

// ── workers ─────────────────────────────────────────────────────────────────
// Each worker is a heap object; its `run` method is the fiber body. Bodies
// relay raw completions and publish command bits — never application code.

/// Records the worker's context in its registry slot for its lifetime and
/// turns an escaping defect into a relay message.
private final class WorkerShell
{
    Run* rp;
    Sched* s;
    FiberContext** slot;
    void delegate() body;

    this(Run* rp, Sched* s, FiberContext** slot, void delegate() body)
    {
        this.rp = rp;
        this.s = s;
        this.slot = slot;
        this.body = body;
    }

    void run()
    {
        *slot = s.currentContext();
        scope (exit) *slot = null;
        try
            body();
        catch (Throwable defect)
        {
            RelayMessage msg;
            msg.kind = RelayKind.workerDefect;
            msg.defect = defect;
            cast(void) rp.relay.tryPut(move(msg));
        }
    }
}

private final class ObserverWorker
{
    Run* rp;
    Sched* s;
    ChildProcess* child;

    this(Run* rp, Sched* s, ChildProcess* child)
    {
        this.rp = rp;
        this.s = s;
        this.child = child;
    }

    void run()
    {
        if (rp.observer != RootObserverState.initializing)
            return; // the emergency owner took the observation over
        rp.observer = RootObserverState.inFlight;
        uint retries;
        for (;;)
        {
            if (rp.testObserverErrno != 0)
                // After the root's first line — unless the run is already
                // tearing down, when no line may ever come.
                while (!rp.testObserverArmed && !rp.stopLane
                    && rp.control == ControlState.running)
                    cast(void) sleep(*s, 10.msecs);
            auto observed = rp.testObserverErrno != 0
                ? ioErr!ExitStatus(rp.testObserverErrno, OpKind.waitid,
                    IoErrorStage.submit, "injected observer failure")
                : observeRoot(*s, *child);
            RelayMessage msg;
            if (observed.hasValue)
            {
                rp.observedStatus = observed.value;
                rp.observer = RootObserverState.observed;
                msg.kind = RelayKind.rootObserved;
                msg.status = observed.value;
                cast(void) rp.publish(*s, move(msg));
                return;
            }
            if (retryProcessError(observed.error, retries++))
            {
                cast(void) sleep(*s, 1.msecs);
                continue;
            }
            if (waitLostReapRight(observed.error))
            {
                rp.observer = RootObserverState.lost;
                msg.kind = RelayKind.rootLost;
            }
            else
            {
                rp.observer = RootObserverState.failed;
                msg.kind = RelayKind.rootFailed;
            }
            rp.observerError = observed.error;
            msg.error = observed.error;
            cast(void) rp.publish(*s, move(msg));
            return;
        }
    }
}

/// The lane-owned root observation after the observer failed: finite
/// `WNOHANG` probe jobs on the termination-critical lane, an alarm-parked
/// backoff between them (10 ms → 1 s), and the same messages the observer
/// would have published. Only `observed` resolves the root.
private final class LaneObserverWorker
{
    Run* rp;
    Sched* s;
    ChildProcess* child;

    this(Run* rp, Sched* s, ChildProcess* child)
    {
        this.rp = rp;
        this.s = s;
        this.child = child;
    }

    void run()
    {
        while (!rp.laneActive && !rp.stopLane)
            s.park(); // pre-spawned: parked until a failed observer hands over
        Duration backoff = 10.msecs;
        while (!rp.stopLane && child.pid > 0)
        {
            ProbeJob job = {pid: child.pid, child: child};
            auto ran = rp.pool.runMandatory(*s, &probeCall, &job);
            if (ran.hasError)
            {
                if (ran.error.code == ECANCELED)
                    return; // the owner ended the run
                s.fatal(ran.error);
            }
            RelayMessage msg;
            final switch (job.kind)
            {
            case ProbeKind.observed:
                rp.observedStatus = job.status;
                rp.observer = RootObserverState.observed;
                msg.kind = RelayKind.rootObserved;
                msg.status = job.status;
                cast(void) rp.publish(*s, move(msg));
                return;
            case ProbeKind.lost:
                rp.observer = RootObserverState.lost;
                msg.kind = RelayKind.rootLost;
                msg.error = ioError(ECHILD, OpKind.waitid, IoErrorStage.completion,
                    "root reaped elsewhere");
                cast(void) rp.publish(*s, move(msg));
                return;
            case ProbeKind.fatal:
                s.fatal(ioError(job.errnoValue, OpKind.waitid,
                    IoErrorStage.completion, "root probe failed"));
            case ProbeKind.pending:
            case ProbeKind.retry:
                break;
            }
            s.armAlarm(rp.laneAlarm, backoff);
            while (!rp.laneAlarm.fired && !rp.stopLane)
                s.park();
            s.disarmAlarm(rp.laneAlarm);
            rp.laneAlarm.reset();
            backoff = backoff * 2 > 1.seconds ? 1.seconds : backoff * 2;
        }
    }
}

private final class DrainWorker
{
    Run* rp;
    Sched* s;
    BorrowedFd f;
    ProcessStream stream;

    this(Run* rp, Sched* s, BorrowedFd f, ProcessStream stream)
    {
        this.rp = rp;
        this.s = s;
        this.f = f;
        this.stream = stream;
    }

    void run()
    {
        uint retries;
        const i = stream == ProcessStream.stdout_ ? 0 : 1;
        // Each read is numbered when it is made, before it is queued, so a
        // forced EOF knows the reads made before it (codex review 29,
        // finding 6). One the relay never takes is no read: a forced EOF
        // waiting for it ends without it, incomplete if it held bytes.
        bool relay(ref RelayMessage msg)
        {
            const seq = msg.seq = ++rp.readSeq[i];
            const bytes = msg.kind == RelayKind.bytes;
            rp.readerHeld[i] = true;
            rp.heldBytes[i] = bytes;
            const ok = rp.publish(*s, move(msg));
            rp.readerHeld[i] = rp.heldBytes[i] = false;
            if (!ok && rp.readSeq[i] == seq)
            {
                rp.readSeq[i] = seq - 1;
                if (rp.cutTaken && rp.cutAt[i] >= seq)
                {
                    rp.cutAt[i] = seq - 1;
                    if (bytes)
                        rp.eofForcedIncomplete = true;
                    rp.wake();
                }
            }
            return ok;
        }
        // A read owed to the stream at the cutoff that ends without a
        // message is none: the forced EOF waits for no such read.
        void owedNone(bool owed)
        {
            if (owed && rp.cutAt[i] > rp.readSeq[i])
            {
                rp.cutAt[i] = rp.readSeq[i];
                rp.wake();
            }
        }
        // Nothing is read after the forced EOF's cutoff: a worker the relay
        // held, or that was owed its read, stops once that read is
        // published, and one interrupted while it waited to retry stops
        // there (agy review 31, finding 7).
        while (!rp.cutTaken)
        {
            SharedBuffer!(ubyte, 512) chunk;
            chunk.length = 512;
            rp.inRead[i] = true;
            auto got = read(f, move(chunk));
            if (rp.testReadErrors && !got.res.hasError && got.res.value > 0)
            {
                --rp.testReadErrors;
                got.res = ioErr!uint(rp.testReadErrno, OpKind.read);
            }
            rp.inRead[i] = false;
            const straddled = rp.straddled[i];
            rp.straddled[i] = false;
            const owed = rp.owed[i];
            rp.owed[i] = false;
            chunk = move(got.buf);
            RelayMessage msg;
            msg.stream = stream;
            if (got.res.hasError)
            {
                if (got.res.error.code == ECANCELED)
                    return owedNone(owed); // an owner interrupt: forced EOF or teardown
                if (retryProcessError(got.res.error, retries++))
                {
                    owedNone(owed);
                    if (rp.cutTaken)
                        break; // no wait to retry a read the cutoff forbids
                    cast(void) sleep(*s, 1.msecs);
                    continue;
                }
                msg.kind = RelayKind.readError;
                msg.error = got.res.error;
                cast(void) relay(msg);
                return;
            }
            retries = 0;
            if (got.res.value == 0)
            {
                msg.kind = RelayKind.streamEof;
                cast(void) relay(msg);
                return;
            }
            // Bytes a read outstanding at the forced EOF's cutoff took,
            // before it or after: the capture is not known whole (§13.6).
            if (straddled)
            {
                rp.eofForcedIncomplete = true;
                return;
            }
            msg.kind = RelayKind.bytes;
            msg.bytes ~= chunk[][0 .. got.res.value];
            if (!relay(msg))
                return;
        }
        // Stopped at the cutoff short of the stream's end: whatever the pipe
        // took after this worker's last read, before the cutoff, is unread,
        // so the capture is not known whole. That is so after a held or owed
        // read of bytes, after an owed read that is to be retried, and after
        // a wait to retry that the cutoff interrupted (codex review 32,
        // finding 5; agy review 32, findings 3 and 13).
        rp.eofForcedIncomplete = true;
    }
}

private final class StdinWorker
{
    Run* rp;
    Sched* s;
    ChildProcess* child;

    this(Run* rp, Sched* s, ChildProcess* child)
    {
        this.rp = rp;
        this.s = s;
        this.child = child;
    }

    void run()
    {
        scope (exit)
            child.stdinW.close(); // exactly-once invalidation of the view
        if (!writeAll(rp.stdinCopy[]) || rp.stdinFeed is null)
            return;
        // A fed run: each chunk as the client puts it, until the feed is
        // closed and drained, or the stop's interrupt cancels the take.
        while (!rp.stopStdin)
        {
            auto chunk = rp.stdinFeed.take(*s);
            if (chunk.hasError || !writeAll(chunk.value))
                return;
        }
    }

    // Writes `bytes` whole; false when the stop came first or a write failed.
    private bool writeAll(scope const(ubyte)[] bytes)
    {
        size_t offset;
        while (offset < bytes.length && !rp.stopStdin)
        {
            SharedBuffer!(ubyte, 512) piece;
            const n = (bytes.length - offset) < 512 ? bytes.length - offset : 512;
            piece ~= bytes[offset .. offset + n];
            auto sent = write(child.stdinW, move(piece));
            if (sent.res.hasError || sent.res.value == 0)
                return false;
            offset += sent.res.value;
        }
        return offset == bytes.length;
    }
}

private final class ClockWorker
{
    Run* rp;
    Sched* s;

    this(Run* rp, Sched* s)
    {
        this.rp = rp;
        this.s = s;
    }

    void run()
    {
        scope (exit)
            foreach (ref slot; rp.clocks)
                if (slot.armed)
                    s.disarmAlarm(slot.alarm);
        while (!rp.stopClock)
        {
            foreach (kind, ref slot; rp.clocks)
            {
                // Armed once: a clock that fired is done. A drain window's
                // was armed by its transition (`Run.requestClock`).
                if (slot.requested && !slot.armed && !slot.fired)
                {
                    s.armAlarm(slot.alarm, slot.after);
                    slot.armed = true;
                }
                if (slot.armed && !slot.fired && slot.alarm.fired)
                {
                    slot.fired = true;
                    slot.armed = false;
                    if (rp.control != ControlState.running)
                        continue; // terminal awareness: no late commands
                    final switch (cast(ClockKind) kind)
                    {
                    case ClockKind.timeout:
                        // The end decision is taken AT expiry, before any
                        // later trigger can be observed first.
                        decideEnd(*rp, ProcessEnd.timedOut);
                        rp.pending |= Pending.timeoutExpired;
                        break;
                    case ClockKind.grace:
                        rp.pending |= Pending.graceExpired;
                        break;
                    case ClockKind.descendant:
                        rp.pending |= Pending.descendantExpired;
                        break;
                    case ClockKind.fallback:
                        rp.pending |= Pending.fallbackExpired;
                        break;
                    // The forced EOF follows the cutoff its expiry took
                    // (`cutAtExpiry`), and only that.
                    case ClockKind.drain:
                        if (!slot.cut)
                            continue;
                        rp.pending |= Pending.drainExpired;
                        break;
                    case ClockKind.detachDrain:
                        if (!slot.cut)
                            continue;
                        rp.pending |= Pending.detachDrainExpired;
                        break;
                    }
                    rp.pendingEpoch[kind] = slot.epoch;
                    rp.wake();
                }
            }
            if (rp.stopClock)
                break;
            s.park();
        }
    }
}

private final class SamplerWorker
{
    Run* rp;
    Sched* s;

    this(Run* rp, Sched* s)
    {
        this.rp = rp;
        this.s = s;
    }

    bool takeOne(bool final_)
    {
        SampleJob job = {sampler: &rp.sampler,
            cgroupOnly: final_ && rp.finalMode == FinalSampleMode.cgroupOnly};
        auto ran = rp.pool.run(*s, &sampleCall, &job);
        if (ran.hasError)
        {
            rp.sampler.usage.samplingDegraded = true;
            return false;
        }
        rp.lastUsage = rp.sampler.usage;
        rp.lastUsage.wallTime = MonoTime.currTime - rp.startedAt;
        return job.merged;
    }

    void run()
    {
        scope (exit)
        {
            rp.samplerState = SamplerState.exited;
            rp.pending |= Pending.samplerExited;
            rp.wake();
        }
        if (rp.samplerState != SamplerState.initializing)
            return; // the owner decided `skipped` before we ran
        rp.samplerState = SamplerState.running;

        cast(void) takeOne(false); // the initial fold: no event, as before
        while (!rp.stopSampler && rp.samplerState == SamplerState.running)
        {
            if (rp.sampleInterval > Duration.zero)
            {
                s.armAlarm(rp.sampleAlarm, rp.sampleInterval);
                while (!rp.sampleAlarm.fired && !rp.stopSampler
                    && rp.samplerState == SamplerState.running)
                    s.park();
                s.disarmAlarm(rp.sampleAlarm);
                rp.sampleAlarm.reset();
            }
            else
                while (!rp.stopSampler && rp.samplerState == SamplerState.running)
                    s.park();
            if (rp.stopSampler || rp.samplerState != SamplerState.running)
                break;
            if (takeOne(false))
            {
                rp.pending |= Pending.sampleReady;
                rp.wake();
            }
        }
        if (rp.samplerState == SamplerState.finalRequested)
        {
            // Exactly one final sample, then the ack — the bit before the
            // wake token, so a check-then-park cannot lose it.
            cast(void) protect!(() { cast(void) takeOne(true); return 0; })(*s);
            rp.samplerAcked = true;
            rp.samplerState = SamplerState.acked;
            rp.pending |= Pending.samplerAck;
            rp.wake();
        }
    }
}

version (linux)
private final class EvidenceWorker
{
    Run* rp;
    Sched* s;

    this(Run* rp, Sched* s)
    {
        this.rp = rp;
        this.s = s;
    }

    void run()
    {
        while (!rp.stopEvidence && !rp.evidenceActive)
            s.park();
        if (rp.stopEvidence)
            return;
        const epoch = rp.evidenceEpoch;
        uint unknowns, refusals;
        Duration backoff = 5.msecs;
        while (!rp.stopEvidence)
        {
            EvidenceJob job = {run: &rp.cgroup, slice: 500.msecs};
            auto ran = rp.pool.run(*s, &evidenceCall, &job);
            if (ran.hasError)
            {
                if (ran.error.code != EAGAIN || ++refusals > 8)
                    break; // finite budget → the fallback edge
                // An alarm-parked backoff: the owner's stop is a plain wake,
                // which an in-ring sleep could not take.
                s.armAlarm(rp.evidenceAlarm, backoff);
                while (!rp.evidenceAlarm.fired && !rp.stopEvidence)
                    s.park();
                s.disarmAlarm(rp.evidenceAlarm);
                rp.evidenceAlarm.reset();
                backoff = backoff * 2 > 500.msecs ? 500.msecs : backoff * 2;
                continue;
            }
            if (job.evidence == TreeEvidence.empty)
            {
                rp.pending |= Pending.evidenceEmpty;
                rp.evidenceEpoch = epoch;
                rp.wake();
                return;
            }
            if (job.evidence == TreeEvidence.unknown && ++unknowns >= 3)
                break;
        }
        if (rp.stopEvidence)
            return;
        rp.pending |= Pending.evidenceFailed;
        rp.wake();
    }
}

// ── pool jobs ───────────────────────────────────────────────────────────────

private struct SampleJob
{
    TreeSampler* sampler;
    bool cgroupOnly;
    bool merged;
}

private void sampleCall(void* p) nothrow
{
    auto job = cast(SampleJob*) p;
    if (job.cgroupOnly)
    {
        // Pid identity is gone: the run cgroup's own counters, and no proc
        // path at all; without a cgroup this is the degraded skip.
        job.merged = job.sampler.sampleCgroupOnly();
        if (!job.merged)
            job.sampler.usage.samplingDegraded = true;
        return;
    }
    job.merged = job.sampler.sample();
}

/// One non-consuming `WNOHANG` probe (a finite lane job); the tagged result
/// keeps "still running" apart from an observation.
private enum ProbeKind : ubyte
{
    pending,
    observed,
    lost,
    retry,
    fatal,
}

private struct ProbeJob
{
    int pid;
    ChildProcess* child; /// Windows: the handle the probe asks
    ProbeKind kind;
    ExitStatus status;
    int errnoValue;
}

// ── platform seams: observation, the lane reap, the sampler anchor ──────────

/// The root observer's one non-consuming wait.
private IoResult!ExitStatus observeRoot(ref Sched s, ref ChildProcess child) @trusted
{
    version (Windows)
        return observeExit(s, child);
    else
        return observeExit(s, child.pid);
}

/// The termination-critical lane reap (§13.8 fallback).
private IoResult!ExitStatus laneReap(ref Sched s, ref ChildProcess child) @trusted
{
    version (Windows)
        return reapOnLane(s, child);
    else
        return waitPidOnLane(s, child.pid);
}

/// What the sampler anchors besides the root pid: the run's Job Object on
/// Windows, nothing elsewhere (Linux passes its cgroup itself).
private void* rootJobOf(ref ChildProcess child) @trusted nothrow @nogc
{
    version (Windows)
        return cast(void*) child.job.borrowFd.fd;
    else
        return null;
}

version (Windows)
private void probeCall(void* p) nothrow
{
    auto job = cast(ProbeJob*) p;
    if (!probeExited(*job.child))
    {
        job.kind = job.child.process.valid ? ProbeKind.pending : ProbeKind.fatal;
        job.errnoValue = EINVAL;
        return;
    }
    auto status = exitStatusOf(*job.child);
    if (status.hasError)
    {
        job.kind = ProbeKind.fatal;
        job.errnoValue = status.error.code;
        return;
    }
    job.child.exited = true;
    job.kind = ProbeKind.observed;
    job.status = status.value;
}

version (Posix)
private void probeCall(void* p) nothrow
{
    import core.stdc.errno : errno;
    import core.sys.posix.signal : siginfo_t;
    import core.sys.posix.sys.wait : WEXITED, WNOHANG, WNOWAIT, idtype_t, waitid;

    version (OSX)
        import sparkles.event_horizon.live : SigInfo;
    else
        alias SigInfo = siginfo_t;

    auto job = cast(ProbeJob*) p;
    SigInfo info;
    const rc = waitid(idtype_t.P_PID, job.pid, cast(siginfo_t*) &info,
        WEXITED | WNOWAIT | WNOHANG);
    if (rc != 0)
    {
        job.errnoValue = errno;
        job.kind = errno == ECHILD ? ProbeKind.lost
            : (errno == EINTR ? ProbeKind.retry : ProbeKind.fatal);
        return;
    }
    version (linux)
    {
        const pid = info._sifields._kill.si_pid;
        const code = info.si_code;
        const status = info._sifields._sigchld.si_status;
    }
    else
    {
        const pid = info.si_pid;
        const code = info.si_code;
        const status = info.si_status;
    }
    if (pid == 0)
    {
        job.kind = ProbeKind.pending;
        return;
    }
    enum CLD_EXITED = 1, CLD_KILLED = 2, CLD_DUMPED = 3;
    if (pid != job.pid || (code != CLD_EXITED && code != CLD_KILLED && code != CLD_DUMPED))
    {
        job.kind = ProbeKind.fatal;
        job.errnoValue = EINVAL;
        return;
    }
    job.kind = ProbeKind.observed;
    job.status = code == CLD_EXITED ? ExitStatus(false, status) : ExitStatus(true, status);
}

// Declared in every build, so the library and a consumer's `-unittest`
// compile agree on it (build-graph BGV4); only tests use it.
/// The pid of the last supervised root — for no-zombie postconditions.
package int testLastSupervisedPid;
// ── supervised runs (SPEC §13.5–§13.8) ──────────────────────────────────────

version (unittest):
version (Posix):

import core.thread : Thread;

import sparkles.event_horizon.sched : SchedOptions, schedOrSkip;

// A test that bounds a run's wall-clock time is `@serial`: every supervised run
// in the process shares one blocking pool of at most four workers (cgroup
// create, kill and cleanup, probes, 500 ms evidence slices), so beside the
// other parallel tests the bound measured their queue, not the supervisor.
import sparkles.test_runner.attributes : serial;

/// Event collector bound as a `ProcessEventSink`.
///
/// `events` records every event, `sample`s included; `lines` the line events
/// alone, in order. A recorded line owns a copy of its bytes (the callback's
/// slice is borrowed and gone once it returns), and `lineBytes[n]` is
/// `lines[n].bytes`. Index `lineBytes` by line ordinal, never by a position
/// in `events`: a host with a tree sampler (macOS, a cgroup v2 run)
/// interleaves `sample` events between the lines.
private struct EventLog
{
    ProcessEvent[] events;

    private void put(in ProcessEvent ev)
    {
        events ~= ev;
        if (ev.kind == ProcessEventKind.line)
        {
            const owned = ev.line.bytes.dup; // the spec-mandated copy
            events[$ - 1].line.bytes = owned;
            lines ~= events[$ - 1].line;
            lineBytes ~= owned;
        }
    }

    ProcessLine[] lines;
    const(ubyte)[][] lineBytes;

    /// `@trusted`: the collector provably outlives every supervised run
    /// that borrows its method (the test frame parks on `s.run`).
    ProcessEventSink sink() @trusted pure nothrow @nogc
        => &put;
}

/// Skips unless this is the only test thread: the shared pool's daemon
/// workers are not test threads and do not count.
private void requireSingleThreadedProcess() @system
{
    import sparkles.test_runner.skip : skipTest;
    foreach (t; Thread.getAll())
        if (t !is Thread.getThis() && !t.isDaemon)
            skipTest("mutates process-global descriptors/signals; run with -t 1");
}

/// The no-zombie postcondition: the reap right for `pid` is gone.
private bool reapRightConsumed(int pid) @trusted
{
    import core.stdc.errno : errno;
    import core.sys.posix.sys.wait : WNOHANG, waitpid;

    int raw;
    return waitpid(pid, &raw, WNOHANG) < 0 && errno == ECHILD;
}

/// A fed run: the child's standard input takes each chunk as the client puts
/// it, here in answer to the child's own output, and ends when the feed closes.
@("supervise.stdinFeed.conversation")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        StdinFeed feed;
        string[] seen;
        assert(feed.tryPut(cast(immutable(ubyte)[]) "first\n"));
        void onEvent(in ProcessEvent ev)
        {
            if (ev.kind != ProcessEventKind.line)
                return;
            seen ~= (cast(const(char)[]) ev.line.bytes).idup;
            // The answer to the child's first line, then the end of input.
            if (seen.length == 1)
            {
                assert(feed.tryPut(cast(immutable(ubyte)[]) "second\n"));
                feed.close();
            }
        }
        auto got = (() @trusted => superviseFed(s,
            ["sh", "-c", `while read -r l; do echo "got $l"; done; echo eof`],
            SupervisedProcessConfig(), &feed, &onEvent))();
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(seen == ["got first", "got second", "eof"]);
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
    });
    assert(!r.hasError);
}

/// A fed run whose child never reads still ends: the stop closes its input.
@("supervise.stdinFeed.childExitsFirst")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        StdinFeed feed;
        auto got = (() @trusted => superviseFed(s, ["true"], SupervisedProcessConfig(), &feed))();
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
    });
    assert(!r.hasError);
}

/// Linux, §13.7: a run past its `memoryMax` is killed whole and alone, and its
/// own `memory.events` says so; one within it is not. It needs the memory
/// controller for its runs, which a cgroup shared with other processes cannot
/// give, so it re-runs itself alone in a delegated user scope
/// (`systemd-run --user --scope -p Delegate=yes`), and skips without one.
@("supervise.memoryLimitKillsTheRunAlone")
@system
unittest
{
    version (linux)
    {
        import std.algorithm.searching : canFind;
        import std.file : readText, thisExePath;
        import std.process : environment, execute;
        import sparkles.base.buffer : SharedBuffer;
        import sparkles.event_horizon.cgroup : delegateRuns;
        import sparkles.test_runner.skip : skipTest;

        enum marker = "SPARKLES_EH_TEST_SCOPED";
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
                "supervise.memoryLimitKillsTheRunAlone"], [marker: "1"]);
            assert(child.status == 0, child.output);
            if (child.output.canFind("⊘ supervise.memoryLimitKillsTheRunAlone"))
                return skipTest("no delegated memory controller here (run it under a contained ci test)");
            assert(child.output.canFind("✓ supervise.memoryLimitKillsTheRunAlone"), child.output);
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
            return skipTest("no delegated memory controller here (run it under a contained ci test)");
        Sched s;
        schedOrSkip(s);
        auto r = s.run(() {
            SupervisedProcessConfig cfg;
            cfg.memoryMax = 64UL << 20;
            // The shell holds 256 MB in a variable: past the limit.
            auto big = supervise(s, ["sh", "-c", "x=$(head -c 268435456 /dev/zero | tr '\\0' a); echo ${#x}"], cfg);
            assert(big.hasValue && big.value.memoryLimitSet, "the limit is set in the accounted tier");
            assert(big.value.memoryLimitKilled && !big.value.status.ok, "killed at its own limit");
            cfg.memoryMax = 1UL << 30;
            auto small = supervise(s, ["sh", "-c", "echo fits"], cfg);
            assert(small.hasValue && small.value.status.ok && !small.value.memoryLimitKilled);
            // Started in its run cgroup: what it reads first is already it.
            cfg.collectOutput = true;
            auto placed = supervise(s, ["cat", "/proc/self/cgroup"], cfg);
            assert(placed.hasValue && placed.value.startedInCgroup, "started in it, with glibc 2.39 and Linux 5.7");
            assert((cast(const(char)[]) placed.value.stdout_[]).canFind("/eh-run-"),
                cast(const(char)[]) placed.value.stdout_[]);
            // A run group: two runs under one limit, killed together at it.
            import sparkles.event_horizon.cgroup : RunGroup, createRunGroup, removeRunGroup;

            RunGroup group;
            assert(createRunGroup(group, 96UL << 20) == 0 && group.memoryLimitSet);
            SupervisedProcessConfig member;
            member.runGroup = group.name[];
            auto fits = supervise(s, ["sh", "-c", "x=$(head -c 33554432 /dev/zero | tr '\\0' a); echo ${#x}"], member);
            assert(fits.hasValue && fits.value.status.ok && !group.limitKilled);
            assert(group.peakBytes >= 32UL << 20, "the group's peak counts its members");
            auto over = supervise(s, ["sh", "-c", "x=$(head -c 268435456 /dev/zero | tr '\\0' a); echo ${#x}"], member);
            assert(over.hasValue && !over.value.status.ok && group.limitKilled, "killed at the group's limit");
            assert(removeRunGroup(group) == 0);
        });
        assert(!r.hasError);
    }
}

/// Linux, §13.7: a run killed by a limit above its own, its scope's, is not
/// killed at its own: the kill stays a signal. Re-runs itself in a delegated
/// user scope of 160 MiB, and skips without one.
@("supervise.anAncestorLimitStaysASignal")
@system
unittest
{
    version (linux)
    {
        import std.algorithm.searching : canFind;
        import std.file : readText, thisExePath;
        import std.process : environment, execute;
        import sparkles.base.buffer : SharedBuffer;
        import sparkles.event_horizon.cgroup : delegateRuns;
        import sparkles.test_runner.skip : skipTest;

        enum marker = "SPARKLES_EH_TEST_SCOPED_SMALL";
        if (environment.get(marker, "") != "1")
        {
            string[] scopeArgs = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "--no-ask-password",
                "-p", "Delegate=yes", "-p", "MemoryMax=160M", "-p", "MemorySwapMax=0"];
            typeof(execute(scopeArgs)) probe;
            try
                probe = execute(scopeArgs ~ ["--", "true"]);
            catch (Exception)
                return skipTest("no systemd-run here");
            if (probe.status != 0)
                return skipTest("systemd-run --user cannot make a delegated scope here");
            auto child = execute(scopeArgs ~ ["--", thisExePath, "--no-runner", "-i",
                "supervise.anAncestorLimitStaysASignal"], [marker: "1"]);
            assert(child.status == 0, child.output);
            if (child.output.canFind("⊘ supervise.anAncestorLimitStaysASignal"))
                return skipTest("no delegated memory controller here");
            assert(child.output.canFind("✓ supervise.anAncestorLimitStaysASignal"), child.output);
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
        Sched s;
        schedOrSkip(s);
        auto r = s.run(() {
            SupervisedProcessConfig cfg;
            cfg.memoryMax = 1UL << 30; // far above the scope's 160 MiB
            cfg.oomScoreAdj = 1000;    // the scope's OOM kill picks it
            auto big = supervise(s, ["sh", "-c", "x=$(head -c 268435456 /dev/zero | tr '\\0' a); echo ${#x}"], cfg);
            assert(big.hasValue && big.value.memoryLimitSet);
            assert(big.value.status.signaled, "killed by the scope's limit");
            assert(!big.value.memoryLimitKilled, "not at its own limit");
        });
        assert(!r.hasError);
    }
}

/// Linux: `oomScoreAdj` reaches the child before it would read its score; the
/// child sleeps so the write, made as soon as it is spawned, has landed. A
/// test process already at 1000 (a test worker under `ci`) would pass without
/// the write, so it first lowers its own score to 999, as it may without
/// privilege above its minimum, and skips only when it cannot.
@("supervise.oomScoreAdjReachesTheChild")
@serial
@safe
unittest
{
    version (linux)
    {
        import core.sys.posix.unistd : getpid;
        import std.file : readText;
        import std.string : strip;
        import sparkles.event_horizon.cgroup : writeOomScoreAdj;
        import sparkles.test_runner.skip : skipTest;

        const lowered = (() @trusted => readText("/proc/self/oom_score_adj").strip)() == "1000";
        if (lowered && writeOomScoreAdj((() @trusted => getpid())(), 999) != 0)
            return skipTest("this process has oom_score_adj 1000, which a child inherits, and cannot lower it");
        scope (exit)
            if (lowered)
                cast(void) writeOomScoreAdj((() @trusted => getpid())(), 1000);
        Sched s;
        schedOrSkip(s);

        auto r = s.run(() {
            EventLog log;
            SupervisedProcessConfig cfg;
            cfg.oomScoreAdj = 1000;
            auto got = supervise(s, ["sh", "-c", "sleep 0.2; cat /proc/self/oom_score_adj"], cfg, null,
                log.sink());
            assert(got.hasValue, got.hasError ? got.error.context : "");
            assert(got.value.stdout_[] == cast(const(ubyte)[]) "1000\n", cast(string) got.value.stdout_[].idup);
        });
        assert(!r.hasError);
    }
}

@("supervise.naturalExitLinesCollectAndUsage")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        auto got = supervise(s,
            ["sh", "-c", `printf 'a\nb\n'`],
            SupervisedProcessConfig(), null, log.sink());
        assert(got.hasValue, got.hasError ? got.error.context : "");

        // Exactly one exited event, after the two framed lines.
        assert(log.events.length == 3);
        assert(log.events[0].kind == ProcessEventKind.line
            && log.lineBytes[0] == cast(const(ubyte)[]) "a"
            && log.events[0].line.terminated);
        assert(log.lineBytes[1] == cast(const(ubyte)[]) "b");
        assert(log.events[2].kind == ProcessEventKind.exited);
        assert(log.events[2].end == ProcessEnd.exited);
        assert(log.events[2].status.ok);

        // Raw collection keeps exact bytes including terminators.
        assert(got.value.stdout_[] == cast(const(ubyte)[]) "a\nb\n");
        assert(got.value.stderr_.length == 0);
        assert(got.value.end == ProcessEnd.exited);
        assert(got.value.status.ok);

        // Final accounting is always present; supported hosts read real
        // process counters before consuming the root's exit status.
        assert(got.value.usage.wallTime > Duration.zero);
        assert(got.value.usage.sampleCount >= 1);
        assert(got.value.usage.sampled);
    });
    assert(!r.hasError);
}

@("supervise.finalSampleOccursBeforeReap")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.sampleInterval = Duration.zero;
        auto got = supervise(s, ["true"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.usage.sampleCount >= 2,
            "initial and final pre-reap samples both see the root");
    });
    assert(!r.hasError);
}

@("supervise.internalDefectRunsTheEmergencyPhaseAndReaps")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);
    const before = MonoTime.currTime;
    auto r = s.run(() {
        // A defect in the supervisor's own handling (injected before the
        // first bytes message) enters the pre-join emergency phase: kill,
        // root observation, final sample, reap — then the rethrow.
        bool threw;
        SupervisedProcessConfig cfg;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        try
            cast(void) superviseImpl(s, ["sh", "-c",
                "echo out; echo err >&2; sleep 30"], cfg, null, null,
                (RelayKind kind) {
                    if (kind == RelayKind.bytes)
                        throw new Exception("injected supervisor defect");
                });
        catch (Exception e)
            threw = e.msg == "injected supervisor defect";
        assert(threw, "the defect is rethrown after cleanup");
        assert(reapRightConsumed(testLastSupervisedPid), "no zombie");
    });
    assert(!r.hasError);
    assert(MonoTime.currTime - before < 2.seconds,
        "the emergency phase does not strand workers or the child");
}

@("supervise.nullSinkNaturalExitIsPrompt")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.terminateGrace = 5.seconds;
        const before = MonoTime.currTime;
        auto got = supervise(s, ["true"], cfg, null, null);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(MonoTime.currTime - before < 1.seconds,
            "natural exit never waits out terminateGrace");
    });
    assert(!r.hasError);
}

@("supervise.callbacksStayOnSupervisorAndDefectsStillCleanUp")
@serial
@system
unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto supervisor = s.currentContext();
        size_t exitedCount;
        auto normal = supervise(s, ["sh", "-c", "printf 'line\\n'"],
            SupervisedProcessConfig(), null, (in ProcessEvent ev) {
                assert(s.currentContext() is supervisor,
                    "every callback runs on the original supervising fiber");
                if (ev.kind == ProcessEventKind.exited)
                    ++exitedCount;
            });
        assert(normal.hasValue && exitedCount == 1);

        foreach (throwOn; [ProcessEventKind.line, ProcessEventKind.exited])
        {
            size_t callsAfterDefect;
            bool threw;
            const script = throwOn == ProcessEventKind.line
                ? "echo started; sleep 30" : "true";
            const before = MonoTime.currTime;
            try
                cast(void) supervise(s,
                    ["sh", "-c", script],
                    SupervisedProcessConfig(), null, (in ProcessEvent ev) {
                        assert(s.currentContext() is supervisor);
                        if (callsAfterDefect != 0)
                            assert(0, "a known-failing sink was invoked again");
                        if (ev.kind == throwOn)
                        {
                            ++callsAfterDefect;
                            throw new Exception("sink defect");
                        }
                    });
            catch (Exception e)
            {
                threw = e.msg == "sink defect";
            }
            assert(threw, "the callback defect is rethrown after cleanup");
            assert(MonoTime.currTime - before < 2.seconds,
                "callback failure did not strand termination or reap");
        }

        auto after = supervise(s, ["true"]);
        assert(after.hasValue && after.value.status.ok,
            "the scheduler remains usable after callback defects");
    });
    assert(!r.hasError);
}

@("supervise.finalCallbackCannotRetriggerTermination")
@safe
unittest
{
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // No timeout: no producer trigger exists, so a yielding final
        // callback must observe — and keep — the natural outcome, with zero
        // signal attempts (no retermination path may fire from the sink).
        int signalAttempts;
        int attemptsAtPublish = -1;
        ProcessEnd yieldedEnd;
        auto yielded = superviseImpl(s, ["true"], SupervisedProcessConfig(),
            null, (in ProcessEvent ev) {
                if (ev.kind == ProcessEventKind.exited)
                {
                    assert(!sleep(s, 150.msecs).hasError);
                    yieldedEnd = ev.end;
                    attemptsAtPublish = signalAttempts;
                }
            }, null, &signalAttempts);
        assert(yielded.hasValue);
        assert(yielded.value.end == ProcessEnd.exited
            && yieldedEnd == ProcessEnd.exited,
            "a yielding final callback cannot mutate a terminal run");
        assert(attemptsAtPublish >= 0 && signalAttempts == attemptsAtPublish,
            "no signal is sent after the final event was published");

        // With a deadline that may legitimately expire while the run is
        // still observing under parallel load, whichever trigger won before
        // the publish stays frozen: publish-time and return-time ends agree.
        signalAttempts = 0;
        ProcessEnd racedEnd;
        SupervisedProcessConfig raced;
        raced.timeout = 100.msecs;
        auto racedResult = superviseImpl(s, ["true"], raced, null,
            (in ProcessEvent ev) {
                if (ev.kind == ProcessEventKind.exited)
                {
                    assert(!sleep(s, 150.msecs).hasError);
                    racedEnd = ev.end;
                }
            }, null, &signalAttempts);
        assert(racedResult.hasValue);
        assert(racedResult.value.end == racedEnd,
            "joined producers cannot mutate the outcome after publish");

        signalAttempts = 0;
        attemptsAtPublish = -1;
        ProcessEnd thrownEnd;
        bool threw;
        try
            cast(void) superviseImpl(s, ["true"], SupervisedProcessConfig(), null,
                (in ProcessEvent ev) {
                    if (ev.kind == ProcessEventKind.exited)
                    {
                        thrownEnd = ev.end;
                        attemptsAtPublish = signalAttempts;
                        throw new Exception("final sink defect");
                    }
                }, null, &signalAttempts);
        catch (Exception e)
            threw = e.msg == "final sink defect";
        assert(threw && thrownEnd == ProcessEnd.exited);
        assert(signalAttempts == attemptsAtPublish,
            "throwing final callback only rethrows after terminal cleanup");
    });
    assert(!r.hasError);
}

@("supervise.framingMatrix")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // One read burst carrying: plain LF, CRLF, an empty line, and a
        // binary tail with an embedded NUL and NO terminator.
        enum src = `printf 'one\ntwo\r\n\nx\0y'`;
        EventLog log;
        auto got = supervise(s, ["sh", "-c", src], SupervisedProcessConfig(),
            null, log.sink());
        assert(got.hasValue, got.error.context);

        const(ubyte)[][] lines;
        bool[] terminatedFlags;
        foreach (line; log.lines)
            if (line.stream == ProcessStream.stdout_)
            {
                lines ~= line.bytes; // the log's retained copy, per spec
                terminatedFlags ~= line.terminated;
            }
        assert(lines.length == 4, "LF/CRLF/empty/final-partial");
        assert(lines[0] == cast(const(ubyte)[]) "one" && terminatedFlags[0]);
        assert(lines[1] == cast(const(ubyte)[]) "two" && terminatedFlags[1],
            "CR stripped");
        assert(lines[2].length == 0 && terminatedFlags[2], "empty line");
        assert(lines[3] == cast(const(ubyte)[]) "x\0y" && !terminatedFlags[3],
            "embedded NUL preserved; EOF fragment unterminated");
        assert(got.value.stdout_[] == cast(const(ubyte)[]) "one\ntwo\r\n\nx\0y",
            "raw bytes keep original terminators");

        // A line split across kernel reads is invisible as chunking.
        EventLog splitLog;
        auto split = supervise(s,
            ["sh", "-c", `printf hel; sleep 0.15; printf 'lo world\n'`],
            SupervisedProcessConfig(), null, splitLog.sink());
        assert(split.hasValue);
        size_t helloLines;
        foreach (line; splitLog.lines)
            if (line.bytes == cast(const(ubyte)[]) "hello world")
                ++helloLines;
        assert(helloLines == 1, "split writes frame as ONE line");
    });
    assert(!r.hasError);
}

@("supervise.lineCapTruncatesOnceAndReports")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        SupervisedProcessConfig cfg;
        cfg.maxLineBytes = 8;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = supervise(s, ["sh", "-c",
            `printf 'short\nthisisaverylongline\nend\n'`], cfg, null, log.sink());
        assert(got.hasValue, got.hasError ? got.error.context : "");

        size_t lines;
        foreach (i, ev; log.events)
            if (ev.kind == ProcessEventKind.line)
            {
                final switch (lines++)
                {
                    case 0:
                        assert(log.lineBytes[0] == cast(const(ubyte)[]) "short"
                            && ev.line.terminated && !ev.line.truncated);
                        break;
                    case 1:
                        // The head goes out once: `terminated` is false (no
                        // terminator was seen) and `truncated` tells it apart
                        // from an EOF fragment.
                        assert(log.lineBytes[1] == cast(const(ubyte)[]) "thisisav"
                            && !ev.line.terminated && ev.line.truncated);
                        break;
                    case 2:
                        assert(log.lineBytes[2] == cast(const(ubyte)[]) "end"
                            && ev.line.terminated && !ev.line.truncated);
                        break;
                }
            }
        assert(lines == 3, "the rest of the over-cap line is discarded");
        assert(got.value.truncatedLines == 1);
        // Raw collection is independent of framing: exact bytes, no cut.
        assert(got.value.stdout_[]
            == cast(const(ubyte)[]) "short\nthisisaverylongline\nend\n");
        assert(!got.value.stdoutTruncated);
    });
    assert(!r.hasError);
}

@("supervise.captureCapStopsAccumulationAndReports")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        SupervisedProcessConfig cfg;
        cfg.maxCapturedBytes = 4;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = supervise(s, ["sh", "-c", `printf 'abcdef\n'; printf err >&2`],
            cfg, null, log.sink());
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.stdout_[] == cast(const(ubyte)[]) "abcd",
            "collection stops exactly at the cap");
        assert(got.value.stdoutTruncated);
        assert(got.value.stderr_[] == cast(const(ubyte)[]) "err"
            && !got.value.stderrTruncated, "the cap is per stream");
        // Events are unaffected by the collection cap.
        assert(log.lineBytes[0] == cast(const(ubyte)[]) "abcdef");
        assert(got.value.truncatedLines == 0);
    });
    assert(!r.hasError);
}

@("supervise.longLineIsLinear")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // 512 KiB of one line, no terminator: the quadratic rescan this
        // framer replaced took 5.6 s here; linear is tens of milliseconds.
        // The bound is generous so parallel test load cannot fail it.
        SupervisedProcessConfig cfg;
        cfg.sampleInterval = Duration.zero;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        size_t fragments, fragmentBytes;
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c",
            "head -c 524288 /dev/zero | tr '\\0' 'a'"], cfg, null,
            (in ProcessEvent ev) {
                if (ev.kind == ProcessEventKind.line)
                {
                    ++fragments;
                    fragmentBytes = ev.line.bytes.length;
                    assert(!ev.line.terminated && !ev.line.truncated);
                }
            });
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(fragments == 1 && fragmentBytes == 524_288);
        assert(got.value.stdout_.length == 524_288);
        assert(MonoTime.currTime - before < 3.seconds, "framing must be O(n)");
    });
    assert(!r.hasError);
}

@("supervise.streamsAreIndependentMergeIsTotalOrder")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // Separate pipes: per-stream ORDER holds; no cross-stream claim.
        EventLog log;
        auto separate = supervise(s,
            ["sh", "-c",
            `for i in 1 2 3; do echo "o$i"; sleep 0.02; echo "e$i" 1>&2; sleep 0.02; done`],
            SupervisedProcessConfig(), null, log.sink());
        assert(separate.hasValue);
        assert(separate.value.stderr_.length > 0);
        const(char)[][] outLines;
        foreach (line; log.lines)
        {
            if (line.stream == ProcessStream.stdout_)
                outLines ~= cast(const(char)[]) line.bytes;
            else
                assert((cast(const(char)[]) line.bytes)[0] == 'e');
        }
        assert(outLines == ["o1", "o2", "o3"], "per-stream order");

        // mergeStdout: one pipe, one total order, all reported as stdout_.
        ProcessConfig merged;
        merged.stderrSpec = StdioSpec(StdioMode.mergeStdout);
        EventLog mergedLog;
        auto together = supervise(s,
            ["sh", "-c", "echo o1; echo e1 1>&2; echo o2"],
            SupervisedProcessConfig(merged), null, mergedLog.sink());
        assert(together.hasValue);
        assert(together.value.stderr_.length == 0);
        assert(together.value.stdout_[]
            == cast(const(ubyte)[]) "o1\ne1\no2\n", "output order kept");
        const(char)[][] mergedOrder;
        foreach (line; mergedLog.lines)
        {
            mergedOrder ~= cast(const(char)[]) line.bytes;
            assert(line.stream == ProcessStream.stdout_,
                "merged lines report as stdout_");
        }
        assert(mergedOrder == ["o1", "e1", "o2"]);
    });
    assert(!r.hasError);
}

@("supervise.collectOutputControlsAccumulationOnly")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        SupervisedProcessConfig cfg;
        cfg.collectOutput = false;
        auto got = supervise(s, ["sh", "-c", "echo streamed"], cfg, null,
            log.sink());
        assert(got.hasValue);
        assert(got.value.stdout_.length == 0, "no accumulation requested");
        assert(got.value.stderr_.length == 0);

        size_t lineEvents;
        foreach (ev; log.events)
            if (ev.kind == ProcessEventKind.line)
                ++lineEvents;
        assert(lineEvents == 1, "events still flow");
    });
    assert(!r.hasError);
}

@("supervise.stdinFeedRoundTrip")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        auto got = supervise(s, ["cat"], SupervisedProcessConfig(),
            cast(const(ubyte)[]) "fed through supervision");
        assert(got.hasValue, got.error.context);
        assert(got.value.status.ok);
        assert(got.value.stdout_[] == cast(const(ubyte)[]) "fed through supervision",
            "stdin fed fully, then EOF so cat could exit");
    });
    assert(!r.hasError);
}

@("supervise.spawnFailureEmitsNothing")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        auto got = supervise(s, ["/definitely-not-a-binary-eh"],
            SupervisedProcessConfig(), null, log.sink());
        assert(got.hasValue);
        assert(got.value.end == ProcessEnd.spawnFailed);
        assert(got.value.spawnError.code == 2 /* ENOENT */);
        assert(log.events.length == 0, "no child, no exited event");
    });
    assert(!r.hasError);
}

@("supervise.timeoutTermExitsTheChild")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        SupervisedProcessConfig cfg;
        cfg.timeout = 80.msecs;
        cfg.terminateGrace = 500.msecs; // TERM wins well before any KILL
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sleep", "30"], cfg, null, log.sink());
        assert(got.hasValue, got.error.context);
        const elapsed = MonoTime.currTime - before;

        assert(got.value.end == ProcessEnd.timedOut);
        assert(got.value.status.signaled && got.value.status.code == 15,
            "SIGTERM death decoded as data");
        assert(elapsed < 2.seconds, "the deadline ended the run promptly");

        bool sawExited;
        foreach (ev; log.events)
            if (ev.kind == ProcessEventKind.exited)
            {
                sawExited = true;
                assert(ev.end == ProcessEnd.timedOut);
            }
        assert(sawExited);
    });
    assert(!r.hasError);
}

@("supervise.graceExpiryEscalatesToKill")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // Ignores TERM entirely, so the grace must expire into SIGKILL.
        EventLog log;
        SupervisedProcessConfig cfg;
        cfg.timeout = 60.msecs;
        cfg.terminateGrace = 120.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s,
            ["sh", "-c", `trap '' TERM; sleep 30`], cfg, null, log.sink());
        assert(got.hasValue, got.error.context);
        const elapsed = MonoTime.currTime - before;

        assert(got.value.end == ProcessEnd.timedOut);
        assert(got.value.status.signaled && got.value.status.code == 9,
            "grace expiry escalated to SIGKILL");
        assert(elapsed >= 180.msecs, "the grace actually ran");
        assert(elapsed < 5.seconds, "and did not linger");
    });
    assert(!r.hasError);
}

@("supervise.exitedRootStillTerminatesGroupHoldingPipe")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        // Long enough for the shell to have exited, on a busy machine too.
        cfg.timeout = 500.msecs;
        cfg.terminateGrace = 2.seconds;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s,
            ["sh", "-c", `{ sleep 30; } & exit 0`], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.timedOut);
        assert(got.value.status.ok,
            "the exited root keeps its real successful status");
        assert(MonoTime.currTime - before < 2.seconds,
            "TERM targets the private group while root remains waitable");
    });
    assert(!r.hasError);
}

@("supervise.exitedRootDescendantIgnoringTermGetsKilledAfterGrace")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.timeout = 50.msecs;
        cfg.terminateGrace = 100.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c",
            `{ trap '' TERM; while :; do sleep 30; done; } & exit 0`], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        const elapsed = MonoTime.currTime - before;
        assert(got.value.end == ProcessEnd.timedOut);
        assert(got.value.status.ok, "root status is not descendant status");
        assert(elapsed >= 140.msecs, "SIGTERM-ignoring descendant reached grace");
        assert(elapsed < 2.seconds,
            "SIGKILL still targets the private group after root exit");
    });
    assert(!r.hasError);
}

@("supervise.autoReapedRootStillCleansItsProcessGroup")
@system
unittest
{
    import core.sys.posix.signal : SIGCHLD, SIGKILL, SIG_IGN, kill, sigaction,
        sigaction_t, sigemptyset;
    import core.time : MonoTime, msecs, seconds;
    import std.conv : to;

    requireSingleThreadedProcess();
    sigaction_t ignored, previous;
    ignored.sa_handler = SIG_IGN;
    sigemptyset(&ignored.sa_mask);
    assert(sigaction(SIGCHLD, &ignored, &previous) == 0);

    Sched s;
    try
        schedOrSkip(s);
    catch (Throwable defect)
    {
        cast(void) sigaction(SIGCHLD, &previous, null);
        throw defect;
    }

    bool bounded, preservedEchild;
    EventLog log;
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.timeout = 50.msecs;
        cfg.terminateGrace = 100.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c", "sleep 30 & echo $!; exit 0"], cfg,
            null, log.sink());
        bounded = MonoTime.currTime - before < 2.seconds;
        preservedEchild = got.hasError && got.error.code == ECHILD;
    });
    const restored = sigaction(SIGCHLD, &previous, null);
    // The lost root unpinned its group, so a run without a cgroup may not
    // signal it again (§13.7): the orphaned `sleep` is the test's to end.
    if (log.lineBytes.length != 0)
        cast(void) kill((cast(const(char)[]) log.lineBytes[0]).to!int, SIGKILL);

    assert(restored == 0);
    assert(!r.hasError);
    assert(bounded && preservedEchild,
        "ECHILD still forces the drains and returns within the bound");
}

@("supervise.scopeCancellationLatchesThenConverges")
@safe
unittest
{
    import core.time : seconds;
    import sparkles.event_horizon.scope_ : JoinHandle, checkCancellation,
        withScope;

    Sched s;
    schedOrSkip(s);

    SupervisedProcessResult got;
    bool sawLine, returnedCleanly, latchAfterReturn;

    auto r = s.run(() {
        auto outcome = withScope!((ref outer) {
            JoinHandle!(void) h;
            outer.fork(h, () {
                EventLog log;
                SupervisedProcessConfig cfg;
                cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
                auto supervised = supervise(s,
                    ["sh", "-c", `echo started; sleep 30`], cfg, null,
                    (in ProcessEvent ev) {
                        if (ev.kind == ProcessEventKind.line)
                        {
                            sawLine = true;
                            outer.cancel(); // the trigger under test
                        }
                    });
                assert(supervised.hasValue, supervised.error.context);
                got = supervised.value;
                returnedCleanly = true;
                latchAfterReturn = checkCancellation(s).hasError;
                return ioOk();
            });
            // The fork's join collects the latched interrupt; nothing here
            // fails the outer scope.
            auto joined = h.join(s);
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);

    assert(sawLine && returnedCleanly, "supervise ran to its own conclusion");
    assert(got.end == ProcessEnd.cancelled);
    assert(got.usage.wallTime > Duration.zero);
    assert(latchAfterReturn,
        "the caller's cancellation was delivered only AFTER cleanup "
        ~ "and the final event (SPEC §13.5)");
}

@("supervise.cancellationDrainsAndFramesFinalFragment")
@safe
unittest
{
    import sparkles.event_horizon.scope_ : JoinHandle, withScope;

    Sched s;
    schedOrSkip(s);

    foreach (collect; [true, false])
    {
        SupervisedProcessResult got;
        bool sawFinal;
        auto r = s.run(() {
            auto outcome = withScope!((ref outer) {
                JoinHandle!void h;
                outer.fork(h, () {
                    SupervisedProcessConfig cfg;
                    cfg.collectOutput = collect;
                    cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
                    auto run = supervise(s, ["sh", "-c",
                        `trap 'printf final; exit 0' TERM; echo ready; while :; do sleep 1; done`],
                        cfg, null, (in ProcessEvent ev) {
                            if (ev.kind != ProcessEventKind.line)
                                return;
                            if (ev.line.bytes == cast(const(ubyte)[]) "ready")
                                outer.cancel();
                            if (ev.line.bytes == cast(const(ubyte)[]) "final")
                            {
                                sawFinal = true;
                                assert(!ev.line.terminated,
                                    "TERM output keeps EOF-fragment framing");
                            }
                        });
                    assert(run.hasValue, run.hasError ? run.error.context : "");
                    got = move(run.value);
                    return ioOk();
                });
                cast(void) h.join(s);
            })(s);
            assert(!outcome.hasError);
        });
        assert(!r.hasError);
        assert(got.end == ProcessEnd.cancelled && sawFinal);
        if (collect)
            assert(got.stdout_[] == cast(const(ubyte)[]) "ready\nfinal");
        else
            assert(got.stdout_.length == 0 && got.stderr_.length == 0,
                "collectOutput=false never accumulates cleanup bytes");
    }
}

@("supervise.externalCancellationStillEscalatesPastTerm")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;
    import sparkles.event_horizon.scope_ : JoinHandle, withScope;

    Sched s;
    schedOrSkip(s);
    SupervisedProcessResult got;
    const before = MonoTime.currTime;
    auto r = s.run(() {
        auto outcome = withScope!((ref outer) {
            JoinHandle!void h;
            outer.fork(h, () {
                SupervisedProcessConfig cfg;
                cfg.terminateGrace = 100.msecs;
                cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
                auto run = supervise(s, ["sh", "-c",
                    `trap '' TERM; echo ready; while :; do sleep 30; done`],
                    cfg, null, (in ProcessEvent ev) {
                        if (ev.kind == ProcessEventKind.line)
                            outer.cancel();
                    });
                assert(run.hasValue, run.hasError ? run.error.context : "");
                got = move(run.value);
                return ioOk();
            });
            cast(void) h.join(s);
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(got.end == ProcessEnd.cancelled);
    assert(MonoTime.currTime - before >= 90.msecs);
    assert(MonoTime.currTime - before < 2.seconds,
        "reserved grace escalation survives the cancelling outer scope");
}

@("supervise.fiberExhaustionKillsDrainsAndReaps")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;
    import sparkles.event_horizon.sched : SchedOptions;

    Sched s;
    SchedOptions opts;
    opts.maxFibers = 2; // root + first worker; later admissions must fail
    schedOrSkip(s, opts);
    const before = MonoTime.currTime;
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = supervise(s,
            ["sh", "-c", "echo out; echo err >&2; sleep 30"], cfg);
        assert(got.hasError && got.error.code == ENOBUFS);
    });
    assert(!r.hasError);
    assert(MonoTime.currTime - before < 2.seconds,
        "admission failure converges instead of parking forever");
}

@("supervise.waitFailureTransitionIsBounded")
@safe pure nothrow @nogc
unittest
{
    const transient = ioError(EIO, OpKind.waitid, IoErrorStage.completion);
    const interrupted = ioError(EINTR, OpKind.waitid, IoErrorStage.completion);
    const noChild = ioError(ECHILD, OpKind.waitid, IoErrorStage.completion);
    assert(!waitLostReapRight(transient),
        "transient errors retain the reap right and must retry");
    assert(waitLostReapRight(noChild), "ECHILD is terminal but not success");
    assert(retryProcessError(interrupted, 0));
    assert(retryProcessError(interrupted, 7));
    assert(!retryProcessError(interrupted, 8),
        "wait/read retries are bounded before terminal fallback");
}

@("supervise.exitedRequiresRealEofAndStatus")
@system
unittest
{
    assert(!canPublishExited(ReapOutcome.notApplicable, true, true),
        "zero-initialized status is not a reap result");
    assert(!canPublishExited(ReapOutcome.reaped, false, true),
        "both drains must reach a terminal state before publication");
    assert(canPublishExited(ReapOutcome.reaped, true, true));
    assert(canPublishExited(ReapOutcome.lostToExternalReaper, true, true),
        "a lost reap right still publishes the terminal-child event");

    const interrupted = ioError(EINTR, OpKind.read, IoErrorStage.completion);
    const again = ioError(EAGAIN, OpKind.read, IoErrorStage.submit);
    const badFd = ioError(9, OpKind.read, IoErrorStage.completion);
    assert(transientProcessError(interrupted));
    assert(transientProcessError(again));
    assert(!transientProcessError(badFd),
        "permanent read errors hard-close instead of retrying forever");

    LineFramer framer;
    bool emitted;
    framer.push(cast(const(ubyte)[]) "unterminated", ProcessStream.stdout_,
        delegate(ProcessStream stream, const(ubyte)[] bytes, bool terminated,
            bool truncated) {
            emitted = true;
        });
    assert(!emitted,
        "pending bytes are emitted only by real EOF, never read error");
}

@("supervise.callbackDefectWithSaturatedOutputStillCleansUp")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);
    const before = MonoTime.currTime;
    auto r = s.run(() {
        bool threw;
        try
            cast(void) superviseImpl(s, ["sh", "-c",
                `awk 'BEGIN{for(i=0;i<10000;i++)printf "chunk-%05d\n",i}'; sleep 30`],
                SupervisedProcessConfig(), null, null,
                (RelayKind kind) {
                    if (kind == RelayKind.bytes)
                        throw new Exception("injected relay handler defect");
                });
        catch (Exception e)
            threw = e.msg == "injected relay handler defect";
        assert(threw);
    });
    assert(!r.hasError);
    assert(MonoTime.currTime - before < 2.seconds,
        "more than a relay's capacity cannot strand protected publishers");
}

@("supervise.cancelAfterBothEofStillTerminatesRoot")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.scope_ : JoinHandle, withScope;

    Sched s;
    schedOrSkip(s);
    SupervisedProcessResult got;
    const before = MonoTime.currTime;
    bool ready;
    auto r = s.run(() {
        auto outcome = withScope!((ref outer) {
            JoinHandle!void h;
            outer.fork(h, () {
                SupervisedProcessConfig cfg;
                cfg.terminateGrace = 100.msecs;
                cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
                // The trap is installed BEFORE the streams close, and the
                // cancel comes after "ready": TERM is certainly ignored.
                auto run = supervise(s, ["sh", "-c",
                    `trap '' TERM; echo ready; exec 1>&- 2>&-; sleep 30`], cfg,
                    null, (in ProcessEvent ev) {
                        if (ev.kind == ProcessEventKind.line)
                            ready = true;
                    });
                assert(run.hasValue, run.hasError ? run.error.context : "");
                got = move(run.value);
                return ioOk();
            });
            while (!ready)
                assert(!sleep(s, 5.msecs).hasError);
            assert(!sleep(s, 40.msecs).hasError,
                "allow both child streams to reach EOF first");
            outer.cancel();
            cast(void) h.join(s);
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(got.end == ProcessEnd.cancelled);
    assert(got.status.signaled && got.status.code == 9,
        "cancellation remains observable while only root exit is pending");
    assert(MonoTime.currTime - before < 2.seconds);
}

@("supervise.timeoutWinsBeforeRelayPublication")
@system
unittest
{
    Run run;
    decideEnd(run, ProcessEnd.timedOut); // decided AT expiry, before publication
    decideEnd(run, ProcessEnd.cancelled); // a later trigger only records itself
    assert(run.end == ProcessEnd.timedOut,
        "the earlier buffered timeout remains the first trigger");
}

@("supervise.cooperativeTermSuppressesKillAndGraceDelay")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.timeout = 60.msecs;
        cfg.terminateGrace = 3.seconds;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c",
            `trap 'printf cooperative; exit 0' TERM; while :; do sleep 1; done`],
            cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.timedOut);
        assert(got.value.status.ok,
            "the TERM handler exited normally before hard kill");
        assert(got.value.stdout_[] == cast(const(ubyte)[]) "cooperative");
        assert(MonoTime.currTime - before < 1.seconds,
            "natural exit during grace suppresses KILL and the full wait");
    });
    assert(!r.hasError);
}

@("supervise.repeatedRunsDoNotLeakDescriptors")
@system
unittest
{
    requireSingleThreadedProcess();
    import core.sys.posix.dirent : closedir, opendir, readdir;

    static size_t fdCount()
    {
        // Darwin has no procfs; its fdesc mount lists the same table.
        version (linux)
            auto dir = opendir("/proc/self/fd");
        else
            auto dir = opendir("/dev/fd");
        assert(dir !is null);
        scope (exit) closedir(dir);
        size_t count;
        while (readdir(dir) !is null)
            ++count;
        return count;
    }

    Sched s;
    schedOrSkip(s);
    size_t before, after;
    auto r = s.run(() {
        auto warm = supervise(s, ["true"]);
        assert(warm.hasValue && warm.value.status.ok);
        before = fdCount();
        foreach (_; 0 .. 64)
        {
            auto got = supervise(s, ["sh", "-c", "printf x; printf y >&2"]);
            assert(got.hasValue && got.value.status.ok);
        }
        after = fdCount();
    });
    assert(!r.hasError);
    // Other parallel unittests share this process and may transiently own a
    // handful of descriptors. A supervision leak grows by two per run here,
    // so this tight noise allowance still catches the adversarial shape.
    assert(after <= before + 4,
        "the run loop must not retain one or more stdio fds per child");
}

@("supervise.exitBeforeEofWaitsForGrandchildren")
@safe
unittest
{
    import core.time : MonoTime, msecs;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // The root exits at once; its backgrounded subshell keeps the stdout
        // pipe open and writes 250ms later. Exited may be knowable early,
        // but the run ends only after BOTH EOFs AND the reap (§13.7).
        EventLog log;
        const before = MonoTime.currTime;
        auto got = supervise(s,
            ["sh", "-c", `{ sleep 0.25; echo late; } & exec true`],
            SupervisedProcessConfig(), null, log.sink());
        assert(got.hasValue, got.error.context);
        const elapsed = MonoTime.currTime - before;

        assert(got.value.status.ok);
        assert(got.value.end == ProcessEnd.exited);
        assert(elapsed >= 200.msecs,
            "EOF waits out the grandchild holding the pipe");

        size_t lateAt = size_t.max, exitedAt = size_t.max;
        foreach (i, ev; log.events)
        {
            if (ev.kind == ProcessEventKind.line
                && ev.line.bytes == cast(const(ubyte)[]) "late")
                lateAt = i;
            if (ev.kind == ProcessEventKind.exited)
                exitedAt = i;
        }
        assert(exitedAt != size_t.max && lateAt != size_t.max
            && lateAt < exitedAt,
            "the grandchild line precedes the single exited event");
        assert(got.value.stdout_[] == cast(const(ubyte)[]) "late\n");
    });
    assert(!r.hasError);
}

@("supervise.eofBeforeExitStillReaps")
@safe
unittest
{
    import core.time : MonoTime, msecs;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // Both pipes close immediately; the process itself lingers 250ms.
        EventLog log;
        const before = MonoTime.currTime;
        auto got = supervise(s,
            ["sh", "-c", `echo done; exec 1>&- 2>&-; sleep 0.25`],
            SupervisedProcessConfig(), null, log.sink());
        assert(got.hasValue, got.error.context);
        const elapsed = MonoTime.currTime - before;

        assert(got.value.status.ok);
        assert(got.value.end == ProcessEnd.exited);
        assert(elapsed >= 200.msecs, "the reap waited out the living child");

        size_t doneAt = size_t.max, exitedAt;
        foreach (i, ev; log.events)
            if (ev.kind == ProcessEventKind.exited)
                exitedAt = i;
            else if (ev.kind == ProcessEventKind.line
                && ev.line.bytes == cast(const(ubyte)[]) "done")
                doneAt = i;
        assert(doneAt != size_t.max && exitedAt > doneAt,
            "exited still comes last, after EOF and reap");
    });
    assert(!r.hasError);
}

@("supervise.chattyDualStreamsCannotDeadlock")
@serial
@system unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        // 200 KiB on EACH stream — far past any pipe buffer — while the
        // framing machinery does its work: parked concurrent drains make
        // the blocking-write deadlock impossible (SPEC §13.2/§13.7).
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c",
            `awk 'BEGIN{for(i=0;i<20000;i++){printf "out-%05d\n", i; printf "err-%05d\n", i > "/dev/stderr"}}'`],
            SupervisedProcessConfig(), null, null);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(MonoTime.currTime - before < 30.seconds);

        assert(got.value.status.ok);
        assert(got.value.stdout_.length == 10 * 20_000,
            "every stdout byte collected");
        assert(got.value.stderr_.length == 10 * 20_000,
            "every stderr byte collected — no deadlock against undrained pipes");
    });
    assert(!r.hasError);
}

@("supervise.samplesCumulativeAndCoalesced")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs;

    Sched s;
    schedOrSkip(s);

    auto r = s.run(() {
        EventLog log;
        SupervisedProcessConfig cfg;
        // Nominal cadence is 40 ticks over the one-second run; requiring
        // three survives a stall of the shared pool's public lane without
        // weakening the repeated-sampling property (missed instants coalesce
        // by design, SPEC §13.8 — they do not queue). `@serial`: beside the
        // parallel suite the stall outlasted the whole run.
        cfg.sampleInterval = 25.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = supervise(s, ["sleep", "1"], cfg, null, log.sink());
        assert(got.hasValue, got.error.context);

        size_t samples;
        size_t lastCount;
        foreach (ev; log.events)
            if (ev.kind == ProcessEventKind.sample)
            {
                ++samples;
                assert(ev.usage.sampleCount > lastCount,
                    "sample counters are cumulative");
                lastCount = ev.usage.sampleCount;
                assert(ev.usage.wallTime > Duration.zero);
                // What the tree holds now never exceeds what it held most.
                assert(ev.usage.currentRssBytes <= ev.usage.peakRssBytes);
            }
        // procfs on Linux, libproc on Darwin: both sample for real.
        assert(samples >= 3, "interval sampling fired repeatedly");
        assert(lastCount >= samples);
        assert(got.value.usage.sampled);
        assert(got.value.usage.peakProcesses >= 1,
            "the tree sampler saw at least the root");
        assert(got.value.usage.wallTime >= 300.msecs);
    });
    assert(!r.hasError);
}

@("supervise.samplesCpuMonotonicAndTracksExitedRootsGroup")
@safe
unittest
{
    import core.time : msecs;
    import std.conv : text;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        EventLog log;
        SupervisedProcessConfig cfg;
        cfg.sampleInterval = 20.msecs;
        auto got = supervise(s, ["sh", "-c",
            `{ i=0; while [ $i -lt 150000 ]; do i=$((i+1)); done; sleep 0.2; } & exit 0`],
            cfg, null, log.sink());
        assert(got.hasValue, got.hasError ? text(got.error.code, " ", got.error.context) : "");

        Duration lastUser, lastSystem;
        foreach (ev; log.events)
            if (ev.kind == ProcessEventKind.sample)
            {
                assert(ev.usage.userTime >= lastUser);
                assert(ev.usage.systemTime >= lastSystem);
                lastUser = ev.usage.userTime;
                lastSystem = ev.usage.systemTime;
            }
        version (Posix)
            assert(got.value.usage.peakProcesses >= 2,
                "same-group descendant remains visible after root exit");
    });
    assert(!r.hasError);
}

@("supervise.samplesAccumulateSequentialDescendantCpu")
@safe
unittest
{
    import core.time : Duration, msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.sampleInterval = 5.msecs;
        // Compare equal CPU budgets, not equal iteration counts: separate
        // fixed-work runs can consume different CPU time on a shared runner.
        // Keep the worker alive briefly after burning its budget so the tree
        // sampler can observe its final counters before the shell reaps it.
        version (linux)
            const worker = `awk 'BEGIN{do {for(i=0;i<10000;i++) x+=i; if ((getline stat < "/proc/self/stat") <= 0) exit 1; close("/proc/self/stat"); split(stat,f," "); ticks=f[14]+f[15]} while(ticks<25); system("sleep 0.1")}'`;
        else
            const worker = `awk 'BEGIN{for(i=0;i<30000000;i++) x+=i}'`;

        // The first fork waits for the cgroup migration (SPEC §13.7), so in
        // the cgroup tiers `cpu.stat` covers both workers whatever the
        // sampler's latency under load.
        auto one = supervise(s, ["sh", "-c", "sleep 0.05; " ~ worker], cfg);
        assert(one.hasValue, one.hasError ? one.error.context : "");
        assert(one.value.status.ok, "single CPU worker completed its budget");
        auto two = supervise(s, ["sh", "-c", "sleep 0.05; " ~ worker ~ " && sleep 0.05 && " ~ worker], cfg);
        assert(two.hasValue, two.hasError ? two.error.context : "");
        assert(two.value.status.ok, "both CPU workers completed their budgets");

        version (Posix)
        {
            const oneCpu = one.value.usage.userTime
                + one.value.usage.systemTime;
            const twoCpu = two.value.usage.userTime
                + two.value.usage.systemTime;
            assert(oneCpu > Duration.zero);
            assert(twoCpu > oneCpu + oneCpu / 4,
                "two sequential workers retain roughly their summed CPU");
        }
    });
    assert(!r.hasError);
}

// ── the control plane (SPEC §13.7): residual policy, telemetry, validation ──

@("supervise.config.rejectsNonFiniteOrNegativeDurations")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig negative;
        negative.outputGrace = -1.msecs;
        auto a = supervise(s, ["true"], negative);
        assert(a.hasError && a.error.code == EINVAL);
        SupervisedProcessConfig infinite;
        infinite.killDrainWindow = Duration.max;
        auto b = supervise(s, ["true"], infinite);
        assert(b.hasError && b.error.code == EINVAL);
        SupervisedProcessConfig bad;
        bad.residualPolicy = cast(ResidualPolicy) 7;
        auto c = supervise(s, ["true"], bad);
        assert(c.hasError && c.error.code == EINVAL);
    });
    assert(!r.hasError);
}

@("supervise.result.reapOutcomeOnResultAndEvent")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        EventLog log;
        auto got = supervise(s, ["sh", "-c", "exit 3"], SupervisedProcessConfig(),
            null, log.sink());
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.reap == ReapOutcome.reaped && got.value.status.code == 3);
        assert(!got.value.terminationDegraded && !got.value.eofForced);
        assert(!got.value.residualPolicyDegraded && !got.value.cgroupCleanupLeaked);
        bool sawExited;
        foreach (ev; log.events)
            if (ev.kind == ProcessEventKind.exited)
            {
                sawExited = true;
                assert(ev.reap == ReapOutcome.reaped && ev.status.code == 3);
            }
        assert(sawExited);
        assert(reapRightConsumed(testLastSupervisedPid));
    });
    assert(!r.hasError);
}

@("supervise.residual.boundedKillsAPipeClosingDaemonAtRootExit")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // The daemon closed its pipes: root exit + EOF hold at once, and
        // the tree is killed now — no idle wait for the output grace.
        SupervisedProcessConfig cfg;
        cfg.outputGrace = 5.seconds;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s,
            ["sh", "-c", "sleep 30 >/dev/null 2>&1 & exit 0"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(MonoTime.currTime - before < 1.seconds,
            "a pipe-closing daemon gets no lifetime grace");
        assert(!got.value.terminationDegraded);
    });
    assert(!r.hasError);
}

@("supervise.residual.boundedGivesAPipeHoldingDaemonTheOutputGrace")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.outputGrace = 150.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c", "sleep 30 & exit 0"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        const elapsed = MonoTime.currTime - before;
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(elapsed >= 140.msecs, "the output grace ran");
        assert(elapsed < 2.seconds, "then the hard kill closed the pipe");
        assert(!got.value.eofForced, "the kill produced a natural EOF");
    });
    assert(!r.hasError);
}

@("supervise.residual.detachForcesEofAtTheDrainWindow")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // Detach gives up termination ownership, not promptness: the
        // residual keeps stdout open past the window and is left alive.
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 100.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c", "sleep 1 & exit 0"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        const elapsed = MonoTime.currTime - before;
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(got.value.eofForced, "the pipe was forced closed");
        assert(elapsed >= 90.msecs && elapsed < 900.msecs,
            "returned at the drain window, before the residual exited");
        assert(reapRightConsumed(testLastSupervisedPid));
    });
    assert(!r.hasError);
}

/// §13.6 (codex review 28, finding 6): a forced EOF is an EOF to the
/// framer: the unterminated fragment the stream delivered before it is
/// emitted as its final line, as a natural EOF emits it, never discarded.
@("supervise.residual.forcedEofKeepsTheFragmentAlreadyRead")
@serial
@safe
unittest
{
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 300.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        EventLog log;
        // A whole line and an unterminated warning, then a residual that
        // keeps both pipes open past the window.
        auto got = supervise(s, ["sh", "-c", "echo first >&2; printf warning >&2; sleep 1 & exit 0"], cfg,
            null, log.sink());
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(got.value.eofForced, "the pipe was forced closed");
        assert(log.lines.length == 2, "the fragment read before the forced EOF was discarded");
        assert(log.lineBytes[0] == cast(const(ubyte)[]) "first" && log.lines[0].terminated);
        assert(log.lineBytes[1] == cast(const(ubyte)[]) "warning" && !log.lines[1].terminated
            && !log.lines[1].truncated);
        assert(log.lines[1].stream == ProcessStream.stderr_);
    });
    assert(!r.hasError);
}

/// §13.6 (codex review 29, finding 6; agy review 29, finding 9): a forced
/// EOF keeps what its stream's reader read before it, a read still queued
/// behind the message being handled included. A descendant says `first`
/// and then `warning` before the drain window ends, while the supervisor
/// is parked in its callback for `first`: the window's expiry comes behind
/// `warning`, which is still the stream's, and the capture is whole.
@("supervise.residual.forcedEofKeepsTheBytesQueuedBeforeIt")
@serial
@safe
unittest
{
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 1000.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const(ubyte)[][] lines;
        bool[] terminated;
        auto got = supervise(s, ["sh", "-c",
            "(sleep 0.05; echo first >&2; sleep 0.05; printf warning >&2; sleep 3) & exit 0"], cfg, null,
            (in ProcessEvent ev) {
                if (ev.kind != ProcessEventKind.line)
                    return;
                lines ~= ev.line.bytes.dup;
                terminated ~= ev.line.terminated;
                // Parked past the window, `warning` read and queued meanwhile.
                if (lines.length == 1)
                    assert(!sleep(s, 1500.msecs).hasError);
            });
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.eofForced, "the pipe was forced closed");
        assert(lines.length == 2, "a read queued before the forced EOF was discarded");
        assert(lines[0] == cast(const(ubyte)[]) "first" && terminated[0]);
        assert(lines[1] == cast(const(ubyte)[]) "warning" && !terminated[1]);
        assert(!got.value.eofForcedIncomplete, "every read before the forced EOF was handled");
    });
    assert(!r.hasError);
}

/// §13.6 (codex review 29, finding 6): a forced EOF that finds a stream's
/// reader held by a full relay cannot know the bytes left in the pipe were
/// said after it, so it says the capture is incomplete.
@("supervise.residual.aForcedEofBehindAFullRelayIsIncomplete")
@serial
@safe
unittest
{
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 1000.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        size_t lines;
        // Some 40 KiB of lines after `first`: more than the relay's 32
        // reads of 512 bytes take, so its reader waits, holding a read,
        // while the pipe holds the rest.
        auto got = supervise(s, ["sh", "-c", "(sleep 0.05; echo first >&2; sleep 0.05; "
            ~ "i=0; while [ $i -lt 400 ]; do echo 0123456789012345678901234567890123456789012345678901234567890123456789"
            ~ "012345678901234567890123456789 >&2; i=$((i+1)); done; sleep 3) & exit 0"], cfg, null,
            (in ProcessEvent ev) {
                if (ev.kind != ProcessEventKind.line)
                    return;
                if (++lines == 1)
                    assert(!sleep(s, 1500.msecs).hasError);
            });
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.eofForced, "the pipe was forced closed");
        assert(got.value.eofForcedIncomplete, "a full relay's held reader left the capture whole");
        assert(lines > 1 && lines < 401, "every line was read, or none after the first");
    });
    assert(!r.hasError);
}

/// §13.6 (codex review 30, finding 7): the forced EOF's cutoff is the
/// drain window's expiry, not the moment the supervisor gets to it. The
/// supervisor is parked in its callback for `first` past the window, and
/// a descendant says `late` after the window but before the callback
/// returns: `late` is not the stream's, and the capture is whole.
@("supervise.residual.aForcedEofsCutoffIsTheWindowsExpiry")
@serial
@safe
unittest
{
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 500.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const(ubyte)[][] lines;
        auto got = supervise(s, ["sh", "-c",
            "(sleep 0.05; echo first >&2; sleep 0.9; echo late >&2; sleep 3) & exit 0"], cfg, null,
            (in ProcessEvent ev) {
                if (ev.kind != ProcessEventKind.line)
                    return;
                lines ~= ev.line.bytes.dup;
                // Parked past the window and past `late`.
                if (lines.length == 1)
                    assert(!sleep(s, 1500.msecs).hasError);
            });
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.eofForced, "the pipe was forced closed");
        assert(lines.length == 1, "a line said after the drain window's expiry was the stream's");
        assert(lines[0] == cast(const(ubyte)[]) "first");
        assert(!got.value.eofForcedIncomplete, "no read was outstanding past the cutoff");
    });
    assert(!r.hasError);
}

/// §13.6 (codex review 32, finding 5): the drain window starts at the
/// transition that requests it, not when the clock fiber gets to arm it.
/// The supervisor stays busy past the window right after the root's exit
/// detaches the tree, ahead of the clock; a descendant says `late` after
/// the window but before the clock runs: `late` is not the stream's.
version (linux)
@("supervise.residual.aDrainWindowStartsAtItsTransition")
@serial
@system
unittest
{
    import core.thread : Thread;
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 300.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const(ubyte)[][] lines;
        bool busy;
        auto got = superviseImpl(s, ["sh", "-c", "(sleep 0.6; echo late >&2; sleep 3) & exit 0"], cfg, null,
            (in ProcessEvent ev) {
                if (ev.kind == ProcessEventKind.line)
                    lines ~= ev.line.bytes.dup;
            }, null, null, 0,
            (RelayKind kind, bool owned, bool migrated, scope const(char)[] path) {
                // Past the window and past `late`, the clock queued behind.
                if (kind == RelayKind.rootObserved && !busy)
                {
                    busy = true;
                    Thread.sleep(1000.msecs);
                }
            });
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(busy, "the root's exit was not handled");
        assert(got.value.eofForced, "the pipe was forced closed");
        assert(lines.length == 0, "a line said after the drain window was the stream's");
    });
    assert(!r.hasError);
}

version (Posix)
{
    /*
    A stream's drain worker alone, on a pipe the test writes, driven tick by
    tick from outside the scheduler so a test can place the forced EOF's
    cutoff against the worker's read (§13.6): `handOnly` ticks until the
    worker's read completion is handed it, without running it; `cutAtNext`
    takes the cutoff in the next tick's first alarm sweep, before any fiber
    runs, as the drain window's expiry takes it.
    */
    private struct DrainProbe
    {
        import core.sys.posix.unistd : close, pipe, write_ = write;
        import sparkles.event_horizon.loop : RunStatus;

        Sched* s;
        Run* rp;
        int[2] fds = [-1, -1];
        Alarm cut;
        Handed handedAtCut;

        void start(Sched* s) @system
        {
            this.s = s;
            assert(pipe(fds) == 0);
            rp = new Run;
            rp.sched = s;
            rp.stderrFinished = true;
            auto worker = new DrainWorker(rp, s, BorrowedFd(fds[0]), ProcessStream.stdout_);
            auto shell = new WorkerShell(rp, s, &rp.stdoutCtx, &worker.run);
            assert(!s.spawn(&shell.run).hasError);
        }

        void put(size_t n) @system
        {
            auto bytes = new ubyte[n];
            assert(write_(fds[1], bytes.ptr, n) == n);
        }

        /// Ends the stream.
        void hangUp() @system
        {
            close(fds[1]);
            fds[1] = -1;
        }

        /// Ticks until the worker waits on its read of the empty pipe.
        void parkOnRead() @system
        {
            foreach (_; 0 .. 100)
            {
                if (rp.inRead[0])
                    break;
                assert(s.tick(Duration.zero).hasValue);
            }
            assert(rp.inRead[0] && !handed, "the worker is not waiting on its read");
        }

        bool handed() @system => rp.stdoutCtx !is null && s.handedAt(rp.stdoutCtx) != Handed.notHanded;

        void handOnly() @system
        {
            foreach (_; 0 .. 1000)
            {
                if (handed)
                    return;
                assert(s.tick(10.msecs).hasValue);
            }
            assert(0, "the worker's read completion was never handed it");
        }

        void cutAtNext() @system
        {
            s.armCallbackAlarm(cut, MonoTime.currTime, (void* p) nothrow @nogc {
                auto probe = cast(DrainProbe*) p;
                probe.handedAtCut = probe.s.handedAt(probe.rp.stdoutCtx);
                probe.rp.takeCut();
            }, &this);
        }

        /// Ticks until the worker has ended.
        void finish() @system
        {
            foreach (_; 0 .. 1000)
            {
                auto r = s.tick(10.msecs);
                assert(r.hasValue);
                if (r.value == RunStatus.drained)
                    break;
            }
            assert(rp.stdoutCtx is null, "the worker never ended");
            close(fds[0]);
            if (fds[1] >= 0)
                close(fds[1]);
        }
    }
}

/// §13.6 (agy review 30, finding 4): a reader the full relay holds with its
/// stream's end at the forced EOF leaves nothing unread, so the capture is
/// whole; one it holds with bytes may leave more in the pipe, so it is not.
/// The relay is filled here: how a system splits a pipe's bytes into reads is
/// its own affair, so no child can be made to fill it exactly.
version (Posix)
@("supervise.drain.aHeldEndOfStreamLeavesTheCaptureWhole")
@serial
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    foreach (bytes; [false, true])
    {
        DrainProbe probe;
        probe.start(&s);
        while (probe.rp.relay.tryPut(RelayMessage(RelayKind.bytes, ProcessStream.stderr_)))
        {
        }
        if (bytes)
            probe.put(1);
        else
            probe.hangUp();
        foreach (_; 0 .. 1000)
        {
            if (probe.rp.readerHeld[0])
                break;
            assert(s.tick(10.msecs).hasValue);
        }
        assert(probe.rp.readerHeld[0] && probe.rp.heldBytes[0] == bytes, "the relay does not hold the read");
        probe.rp.takeCut();
        // What the relay held goes through after the cutoff, and ends the worker.
        RelayMessage msg;
        bool ended;
        foreach (_; 0 .. 1000)
        {
            while (probe.rp.relay.tryTake(msg))
                ended |= msg.stream == ProcessStream.stdout_
                    && msg.kind == (bytes ? RelayKind.bytes : RelayKind.streamEof);
            if (ended)
                break;
            assert(s.tick(10.msecs).hasValue);
        }
        probe.finish();
        assert(ended, "the held read was lost");
        assert(probe.rp.eofForcedIncomplete == bytes,
            bytes ? "a held read of bytes left the capture whole" : "a held end of stream made the capture incomplete");
    }
}

/// §13.6 (codex review 32, finding 5; agy review 32, finding 3): a read
/// of bytes owed to the stream at the cutoff is its worker's last, and the
/// pipe may hold more written before the cutoff: the capture is not known
/// whole, though the owed bytes are the stream's.
version (linux)
@("supervise.drain.anOwedReadOfBytesLeavesTheCaptureIncomplete")
@serial
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    DrainProbe probe;
    probe.start(&s);
    probe.parkOnRead();
    probe.put(1024); // two reads' worth, before the cutoff
    probe.handOnly();
    probe.cutAtNext();
    probe.finish();
    assert(probe.handedAtCut == Handed.beforeLastSweep, "the read was not owed at the cutoff");
    assert(probe.rp.readSeq[0] == 1 && probe.rp.cutAt[0] == 1, "the owed read was not the stream's last");
    assert(probe.rp.eofForcedIncomplete, "bytes left in the pipe before the cutoff left the capture whole");
}

/// §13.6 (agy review 32, finding 13): an owed read that is to be retried
/// took nothing, and the pipe may have taken bytes before the cutoff since:
/// the worker stops at once, and the capture is not known whole.
version (linux)
@("supervise.drain.anOwedRetryLeavesTheCaptureIncomplete")
@serial
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    DrainProbe probe;
    probe.start(&s);
    probe.rp.testReadErrors = 1;
    probe.rp.testReadErrno = EINTR;
    probe.parkOnRead();
    probe.put(1024); // the first read's taken, and fails; the rest waits
    probe.handOnly();
    probe.cutAtNext();
    probe.finish();
    assert(probe.handedAtCut == Handed.beforeLastSweep, "the read was not owed at the cutoff");
    assert(probe.rp.testReadErrors == 0 && probe.rp.readSeq[0] == 0, "a read after the cutoff");
    assert(probe.rp.eofForcedIncomplete, "bytes left in the pipe before the cutoff left the capture whole");
}

/// §13.6 (agy review 32, finding 13): a cutoff that interrupts a worker
/// waiting to retry its read leaves unread what the pipe took meanwhile:
/// the capture is not known whole.
version (linux)
@("supervise.drain.aCutDuringARetryWaitLeavesTheCaptureIncomplete")
@serial
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    DrainProbe probe;
    probe.start(&s);
    probe.rp.testReadErrors = 1;
    probe.rp.testReadErrno = EINTR;
    probe.parkOnRead();
    probe.put(1); // taken by a read that fails: the worker waits to retry
    bool waiting;
    foreach (_; 0 .. 100)
    {
        assert(s.tick(10.msecs).hasValue);
        if (probe.rp.testReadErrors == 0 && probe.rp.stdoutCtx !is null && !probe.rp.inRead[0])
        {
            waiting = true;
            break;
        }
    }
    assert(waiting, "the worker never waited to retry its read");
    probe.put(100);
    probe.rp.takeCut();
    probe.finish();
    assert(probe.rp.readSeq[0] == 0, "a read after the cutoff");
    assert(probe.rp.eofForcedIncomplete, "bytes left in the pipe before the cutoff left the capture whole");
}

/// §13.6 (codex review 33, finding 7; agy review 33, finding 10): a drain
/// window is in every alarm sweep from the transition that opens it. Its
/// window has expired when a descendant writes; the worker's read is
/// handed its completion and a sweep runs before the clock fiber resumes.
/// Had only the clock armed the expiry, that sweep would not have seen
/// the window, and the late read would be owed to the stream.
version (linux)
@("supervise.drain.aDrainWindowIsSweptFromItsTransition")
@serial
@system
unittest
{
    Sched s;
    schedOrSkip(s);
    DrainProbe probe;
    probe.start(&s);
    probe.parkOnRead();
    auto rp = probe.rp;
    rp.tree = TreeState.detached;
    rp.requestClock(ClockKind.detachDrain, Duration.zero); // expired at once
    probe.put(100); // after the window
    foreach (_; 0 .. 1000)
    {
        if (probe.handed || rp.cutTaken)
            break;
        assert(s.tick(10.msecs).hasValue);
    }
    // The clock fiber, queued behind ready work, resumes only now, and
    // arms what is not yet armed.
    auto slot = &rp.clocks[ClockKind.detachDrain];
    if (!slot.armed && !slot.fired)
    {
        s.armCallbackAlarm(slot.alarm, slot.at, &Run.detachDrainExpired, cast(void*) rp);
        slot.armed = true;
    }
    probe.finish();
    s.disarmAlarm(slot.alarm);
    assert(rp.cutTaken, "the window's expiry took no cutoff");
    assert(!rp.owed[0] && rp.cutAt[0] == 0, "a read made after the drain window's expiry was the stream's");
}

/// §13.6 (codex review 30, finding 7): the cutoff is taken for both
/// streams at once. The forced EOF ends stdout first, emitting its last
/// fragment, and the callback for it parks; stderr's `late`, said
/// meanwhile, is after the cutoff and not the stream's.
@("supervise.residual.aForcedEofsCutoffDoesNotWaitForTheOtherStream")
@serial
@safe
unittest
{
    import core.time : msecs;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 300.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const(ubyte)[][] lines;
        auto got = supervise(s, ["sh", "-c",
            "(printf frag; sleep 0.6; echo late >&2; sleep 3) & exit 0"], cfg, null,
            (in ProcessEvent ev) {
                if (ev.kind != ProcessEventKind.line)
                    return;
                lines ~= ev.line.bytes.dup;
                // stdout's fragment, emitted by the forced EOF: parked
                // past `late`.
                if (lines.length == 1)
                    assert(!sleep(s, 800.msecs).hasError);
            });
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.eofForced, "the pipes were forced closed");
        assert(lines.length == 1, "stderr's cutoff moved while stdout's fragment was emitted");
        assert(lines[0] == cast(const(ubyte)[]) "frag");
        assert(!got.value.eofForcedIncomplete, "no read was outstanding past the cutoff");
    });
    assert(!r.hasError);
}

@("supervise.residual.waitStaysUntilTheCgroupEmptiesOrIsRefused")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.wait;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        // The daemon forks after the post-spawn migration has landed: a
        // fork that races the migration is outside the cgroup by contract
        // (§13.7), and `wait` is cgroup-scoped by definition.
        auto got = supervise(s,
            ["sh", "-c", "sleep 0.05; sleep 0.3 >/dev/null 2>&1 & exit 0"], cfg);
        if (got.hasError)
        {
            assert(got.error.code == EOPNOTSUPP,
                "without an owned cgroup, wait is refused at negotiation");
            return;
        }
        const elapsed = MonoTime.currTime - before;
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(elapsed >= 250.msecs, "the run waited for the daemon to exit");
        assert(elapsed < 3.seconds);
        assert(!got.value.terminationDegraded && !got.value.residualPolicyDegraded);
    });
    assert(!r.hasError);
}

// ── control-plane tests (plan commit 12): clocks, sampler, telemetry ────────

@("supervise.telemetry.killOutcomeTruthTable")
@safe pure nothrow @nogc
unittest
{
    bool degraded;
    IoError error;
    const ok = KillOutcome(KillResult.delivered, 0);
    const failed = KillOutcome(KillResult.failed, 1 /* EPERM */);
    const absent = KillOutcome(KillResult.targetAbsent, ESRCH);
    const none = KillOutcome(KillResult.notAttempted, 0);

    combineKill(ok, ok, true, degraded, error);
    assert(!degraded, "both delivered");
    combineKill(ok, none, false, degraded, error);
    assert(!degraded, "cgroup not owned is not a failure");
    combineKill(ok, failed, true, degraded, error);
    assert(degraded && error.code == 1, "cgroup failure is degradation");
    combineKill(failed, ok, true, degraded, error);
    assert(degraded && error.code == 1, "pgid failure degrades even when cgroup.kill worked");
    combineKill(absent, none, false, degraded, error);
    assert(degraded && error.code == ESRCH, "ESRCH under a pinned zombie is a failure");
}

@("supervise.sampling.finalSampleBeforeReapSeesTheRootAndItsTier")
@safe
unittest
{
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // Final accounting only: the initial fold plus the pre-reap final
        // sample, taken while the zombie still pins /proc/<pid>.
        SupervisedProcessConfig cfg;
        cfg.sampleInterval = Duration.zero;
        auto got = supervise(s, ["sh", "-c",
            "i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.usage.sampled && got.value.usage.sampleCount >= 2);
        assert(got.value.usage.peakProcesses >= 1, "the final sample saw the root");
        assert(!got.value.usage.samplingDegraded, "no sample was skipped or aborted");
        assert(got.value.usage.memoryQuality == MetricQuality.lowerBound);
        assert(got.value.usage.cpuQuality == MetricQuality.lowerBound,
            "tree CPU is a lower bound under unenforced containment");
        final switch (got.value.usage.source)
        {
        case SampleSource.cgroupFull:
        case SampleSource.cgroupMembers:
            assert(got.value.usage.cgroupCpuSource == MetricSource.cgroup
                && got.value.usage.cgroupCpuQuality == MetricQuality.exact,
                "the run cgroup's own counter is exact");
            break;
        case SampleSource.procScan:
        case SampleSource.darwinTree:
            assert(got.value.usage.cgroupCpuSource == MetricSource.none);
            break;
        case SampleSource.none:
        case SampleSource.jobObject:
            assert(0, "every supported host has a source");
        }
        version (OSX)
            assert(got.value.usage.source == SampleSource.darwinTree);
    });
    assert(!r.hasError);
}

@("supervise.forceEof.isANoopOnceBothStreamsFinished")
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // Streams close at once; the root lingers. Under detach the drain
        // window arms at root exit, but both streams are already terminal:
        // nothing is forced, and the run resolves straight away.
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.detach;
        cfg.killDrainWindow = 50.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = supervise(s, ["sh", "-c", "exec 1>&- 2>&-; sleep 0.2"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.exited && got.value.status.ok);
        assert(!got.value.eofForced, "no stream was still open to force");
    });
    assert(!r.hasError);
}

@("supervise.residual.requestedTerminationReplacesTheNaturalGrace")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // Root exits at once; a pipe-holding daemon would get five seconds
        // of output grace — but the timeout's requested termination
        // replaces that grace, TERM ends the daemon, and the run returns.
        SupervisedProcessConfig cfg;
        cfg.outputGrace = 5.seconds;
        cfg.timeout = 60.msecs;
        cfg.terminateGrace = 2.seconds;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sh", "-c", "sleep 30 & exit 0"], cfg);
        assert(got.hasValue, got.hasError ? got.error.context : "");
        assert(got.value.end == ProcessEnd.timedOut);
        assert(got.value.status.ok, "the root's own status is kept");
        assert(MonoTime.currTime - before < 1.seconds,
            "neither the output grace nor terminateGrace was waited out");
    });
    assert(!r.hasError);
}

@("supervise.clock.timeoutAndCancelRaceKeepOneFrozenEnd")
@safe
unittest
{
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.scope_ : JoinHandle, withScope;

    Sched s;
    schedOrSkip(s);
    // The two triggers land within the same instant; whichever wins is
    // the run's end at publication AND at return.
    foreach (_; 0 .. 3)
    {
        ProcessEnd published = ProcessEnd.exited;
        SupervisedProcessResult got;
        auto r = s.run(() {
            auto outcome = withScope!((ref outer) {
                JoinHandle!void h;
                outer.fork(h, () {
                    SupervisedProcessConfig cfg;
                    cfg.timeout = 30.msecs;
                    cfg.terminateGrace = 200.msecs;
                    cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
                    auto run = supervise(s, ["sleep", "30"], cfg, null,
                        (in ProcessEvent ev) {
                            if (ev.kind == ProcessEventKind.exited)
                                published = ev.end;
                        });
                    assert(run.hasValue, run.hasError ? run.error.context : "");
                    got = move(run.value);
                    return ioOk();
                });
                cast(void) sleep(s, 30.msecs);
                outer.cancel();
                cast(void) h.join(s);
            })(s);
            assert(!outcome.hasError);
        });
        assert(!r.hasError);
        assert(got.end == ProcessEnd.timedOut || got.end == ProcessEnd.cancelled);
        assert(published == got.end, "the published end is the returned end");
        assert(got.reap == ReapOutcome.reaped && got.status.signaled);
    }
}

@("supervise.residual.timeoutOverridesWait")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.wait;
        cfg.timeout = 100.msecs;
        cfg.terminateGrace = 2.seconds;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s,
            ["sh", "-c", "sleep 0.05; sleep 5 >/dev/null 2>&1 & exit 0"], cfg);
        if (got.hasError)
        {
            assert(got.error.code == EOPNOTSUPP);
            return;
        }
        assert(got.value.end == ProcessEnd.timedOut, "the timeout overrode the wait");
        assert(got.value.status.ok);
        assert(MonoTime.currTime - before < 1.seconds,
            "TERM ended the daemon; nothing waited for its five seconds");
        assert(!got.value.residualPolicyDegraded, "an override is not a degradation");
    });
    assert(!r.hasError);
}

@("supervise.emergency.admissionFailureLeavesNoZombie")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;
    import sparkles.event_horizon.sched : SchedOptions;

    Sched s;
    SchedOptions opts;
    opts.maxFibers = 3; // root + observer + one drain: the second drain fails
    schedOrSkip(s, opts);
    const before = MonoTime.currTime;
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = supervise(s, ["sh", "-c", "echo out; echo err >&2; sleep 30"], cfg);
        assert(got.hasError && got.error.code == ENOBUFS);
        assert(reapRightConsumed(testLastSupervisedPid), "the emergency phase reaped");
        // The scope's own admission sweep was consumed: the caller's next
        // cancellable operation is not poisoned.
        import sparkles.event_horizon.scope_ : checkCancellation;
        assert(!checkCancellation(s).hasError, "no leaked internal cancel");
    });
    assert(!r.hasError);
    assert(MonoTime.currTime - before < 2.seconds);
}

// ── implementation-review regressions ───────────────────────────────────────

@("supervise.cancel.cgroupKillReachesASetsidDescendant")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;
    import sparkles.event_horizon.scope_ : JoinHandle, withScope;

    Sched s;
    schedOrSkip(s);
    SupervisedProcessResult got;
    const before = MonoTime.currTime;
    auto r = s.run(() {
        auto outcome = withScope!((ref outer) {
            JoinHandle!void h;
            outer.fork(h, () {
                // A TERM-ignoring descendant in its own session, forked after
                // the migration landed: outside the pgid, inside the cgroup.
                // Only `cgroup.kill` can end it, and the outer cancellation
                // that requested the kill must not refuse its lane admission.
                SupervisedProcessConfig cfg;
                cfg.terminateGrace = 100.msecs;
                cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
                auto run = supervise(s, ["sh", "-c",
                    `sleep 0.05; setsid sh -c 'trap "" TERM; sleep 30' & echo ready; sleep 30`],
                    cfg, null, (in ProcessEvent ev) {
                        if (ev.kind == ProcessEventKind.line)
                            outer.cancel();
                    });
                assert(run.hasValue, run.hasError ? run.error.context : "");
                got = move(run.value);
                return ioOk();
            });
            cast(void) h.join(s);
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(got.end == ProcessEnd.cancelled);
    assert(!got.terminationDegraded, got.terminationError.context);
    assert(MonoTime.currTime - before < 3.seconds);
    if (got.usage.source == SampleSource.cgroupMembers
        || got.usage.source == SampleSource.cgroupFull)
    {
        assert(!got.eofForced, "cgroup.kill ended the pipe-holding descendant: a natural EOF");
        assert(!got.cgroupCleanupLeaked, "nothing survived in the run cgroup");
    }
}

@("supervise.wait.teardownBeforeEvidenceActivationJoins")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // The root outlives the timeout: termination is requested while the
        // tree is still `live`, so the evidence worker is never activated
        // and the teardown must wake it out of its initial park.
        SupervisedProcessConfig cfg;
        cfg.residualPolicy = ResidualPolicy.wait;
        cfg.timeout = 100.msecs;
        cfg.terminateGrace = 200.msecs;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        auto got = supervise(s, ["sleep", "30"], cfg);
        if (got.hasError)
        {
            assert(got.error.code == EOPNOTSUPP);
            return;
        }
        assert(got.value.end == ProcessEnd.timedOut);
        assert(MonoTime.currTime - before < 2.seconds, "the join did not hang on the evidence worker");
    });
    assert(!r.hasError);
}

@("supervise.observer.failureIsProbedOnTheLaneBeforeSamplingAndReap")
@serial
@safe
unittest
{
    import core.time : MonoTime, msecs, seconds;

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        // The observer fails at once; the root ignores TERM and exits on its
        // own later. The lane probes must establish the exit before the
        // final sample and the consuming reap — never a kill syscall.
        SupervisedProcessConfig cfg;
        cfg.terminateGrace = 5.seconds;
        cfg.sampleInterval = Duration.zero;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        const before = MonoTime.currTime;
        // The trap precedes "ready", and the injected failure waits for it.
        auto got = superviseImpl(s, ["sh", "-c", "trap '' TERM; echo ready; sleep 0.4"], cfg,
            null, null, null, null, EINVAL);
        assert(got.hasError && got.error.code == EINVAL,
            "the observer's failure is the reported operation error");
        assert(reapRightConsumed(testLastSupervisedPid), "the root was reaped exactly once");
        const elapsed = MonoTime.currTime - before;
        assert(elapsed >= 350.msecs, "the reap waited for the root's own exit");
        assert(elapsed < 3.seconds, "…and the requested grace was not idled out");
    });
    assert(!r.hasError);
}

version (linux)
@("supervise.cancel.fromTheFinalFragmentCallbackStillKillsTheCgroup")
@serial
@system
unittest
{
    import sparkles.test_runner.skip : skipTest;
    import core.stdc.errno : ENOENT;
    import core.sys.posix.fcntl : O_CLOEXEC, O_NONBLOCK, O_RDWR, open;
    import core.sys.posix.signal : kill_ = kill;
    import core.sys.posix.stdlib : mkdtemp;
    import core.sys.posix.sys.stat : mkfifo;
    import core.sys.posix.unistd : close, getsid, write_ = write;
    import std.conv : text, to;
    import std.algorithm.searching : canFind;
    import std.file : FileException, exists, readText, remove, rmdir, tempDir;
    import std.path : buildPath;
    import std.process : escapeShellFileName;
    import std.string : indexOf, splitLines, toStringz;
    import sparkles.event_horizon.sampling : ProcStat, parseProcStat;
    import sparkles.event_horizon.scope_ : JoinHandle, withScope;

    Sched s;
    schedOrSkip(s);
    auto template_ = (buildPath(tempDir(), "eh-fragment-XXXXXX") ~ '\0').dup;
    assert(mkdtemp(template_.ptr) !is null);
    const dir = template_[0 .. $ - 1].idup;
    scope (exit) rmdir(dir);
    const gate = buildPath(dir, "fragment");
    const identityFile = buildPath(dir, "identity");
    const pendingIdentity = buildPath(dir, "identity-pending");
    scope (exit) if (exists(identityFile)) remove(identityFile);
    scope (exit) if (exists(pendingIdentity)) remove(pendingIdentity);
    assert(mkfifo(gate.toStringz, 0x180 /* 0600 */) == 0);
    scope (exit) remove(gate);
    const gateFd = open(gate.toStringz, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    assert(gateFd >= 0);
    scope (exit) close(gateFd);

    int descendant;
    ulong startTime;
    bool identityKnown;
    void loadIdentity()
    {
        const saved = readText(identityFile);
        ProcStat st;
        assert(parseProcStat(saved, st));
        descendant = saved[0 .. saved.indexOf(' ')].to!int;
        startTime = st.startTime;
        identityKnown = true;
    }
    bool stillLive()
    {
        try
        {
            ProcStat current;
            assert(parseProcStat(readText(text("/proc/", descendant, "/stat")), current));
            return current.startTime == startTime && !current.zombie;
        }
        catch (FileException e)
        {
            if (e.errno == ENOENT || e.errno == ESRCH)
                return false;
            throw e; // unreadability is not proof of termination
        }
    }
    // Even a failing assertion must release the helper and clean up the
    // separate session. Its saved start time guards against PID reuse.
    scope (exit)
    {
        cast(void) write_(gateFd, "go\n".ptr, 3);
        if (!identityKnown && exists(identityFile))
            loadIdentity();
        if (identityKnown && stillLive())
            cast(void) kill_(descendant, SIGKILL);
    }

    SupervisedProcessResult got;
    bool rootHandled, stderrHandled, ready, released, cancelled, supported;
    const before = MonoTime.currTime;
    auto r = s.run(() {
        auto outcome = withScope!((ref outer) {
            JoinHandle!void h;
            outer.fork(h, () {
                SupervisedProcessConfig cfg;
                cfg.timeout = 5.seconds; // failure bound, never an ordering device
                cfg.outputGrace = 5.seconds;
                cfg.terminateGrace = 100.msecs;
                // stdin is written by a worker admitted AFTER migration.
                // No descendant can fork until the root receives that token.
                const daemon = `trap "" TERM; cat /proc/$$/stat > `
                    ~ escapeShellFileName(pendingIdentity) ~ ` && mv `
                    ~ escapeShellFileName(pendingIdentity) ~ ` ` ~ escapeShellFileName(identityFile)
                    ~ ` && echo ready; exec >/dev/null 2>&1; exec sleep 30`;
                const command = `read start || exit 1; setsid sh -c ` ~ escapeShellFileName(daemon)
                    ~ ` & (read release < ` ~ escapeShellFileName(gate)
                    ~ `; printf partial) 2>/dev/null & exit 0`;
                auto run = superviseImpl(s, ["sh", "-c", command], cfg,
                    cast(const(ubyte)[]) "go\n", (in ProcessEvent ev) {
                        if (ev.kind != ProcessEventKind.line)
                            return;
                        if (ev.line.terminated)
                        {
                            assert(ev.line.bytes == cast(const(ubyte)[]) "ready");
                            loadIdentity();
                            ready = true;
                            return;
                        }
                        assert(rootHandled && stderrHandled && ready && released,
                            "root observation and readiness precede final-fragment cancellation");
                        assert(ev.line.bytes == cast(const(ubyte)[]) "partial");
                        cancelled = true;
                        outer.cancel();
                    }, null, null, 0,
                    (RelayKind kind, bool owned, bool migrated, scope const(char)[] path) {
                        if (kind == RelayKind.rootObserved)
                            rootHandled = true;
                        // stdout is held by the helper until release, so an
                        // earlier EOF can only be stderr. Make stdout the
                        // LAST terminal stream: its callback must issue the
                        // kill in this handler, not a later protected loop.
                        if (kind == RelayKind.streamEof && !released)
                            stderrHandled = true;
                        if (!rootHandled || !stderrHandled || !ready || released)
                            return;
                        supported = owned;
                        if (supported)
                        {
                            assert(migrated, "a supported run must migrate before releasing stdin");
                            assert(readText(text("/proc/", descendant, "/cgroup")).splitLines
                                .canFind("0::" ~ path), "descendant belongs to this exact run");
                            ProcStat st;
                            assert(parseProcStat(readText(text("/proc/", descendant, "/stat")), st));
                            assert(st.startTime == startTime && !st.zombie);
                            assert(st.pgrp == descendant && getsid(descendant) == descendant,
                                "ready was sent after setsid, outside the root's group");
                        }
                        released = true;
                        assert(write_(gateFd, "go\n".ptr, 3) == 3);
                    });
                assert(run.hasValue, run.hasError ? run.error.context : "");
                got = move(run.value);
                return ioOk();
            });
            cast(void) h.join(s);
        })(s);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);
    assert(rootHandled && ready && released && cancelled);
    if (!supported)
        skipTest("requires an owned cgroup with kill capability; proc-only run cleaned up");
    assert(got.end == ProcessEnd.cancelled);
    assert(got.status.ok && got.reap == ReapOutcome.reaped);
    assert(!got.terminationDegraded, got.terminationError.context);
    assert(MonoTime.currTime - before < 5.seconds);
    // The adopter owns the orphan's reap: a zombie is dead, not a survivor.
    const deadline = MonoTime.currTime + 1.seconds;
    while (stillLive() && MonoTime.currTime < deadline)
        Thread.sleep(1.msecs);
    assert(!stillLive(), "the captured descendant identity is no longer live");
    assert(!got.cgroupCleanupLeaked, "no survivor in the run cgroup");
}
else
@("supervise.cancel.fromTheFinalFragmentCallbackStillKillsTheCgroup")
@system
unittest
{
    import sparkles.test_runner.skip : skipTest;
    skipTest("needs a cgroup v2 run cgroup and procfs process identities");
}

@("supervise.observer.failureWithNoReplacementFiberStillKillsAndReaps")
@serial
@safe
unittest
{
    import core.time : MonoTime, seconds;
    import sparkles.event_horizon.sched : SchedOptions;

    // Root + observer + two drains + clock + sampler fit; the pre-spawned
    // lane observer does not. Its admission failure is the ordinary
    // emergency answer: the hard kill precedes any observation, so an
    // observer failure against an indefinitely TERM-ignoring root is
    // still bounded — nothing waits on an exit only the kill can cause.
    Sched s;
    SchedOptions opts;
    opts.maxFibers = 6;
    schedOrSkip(s, opts);
    const before = MonoTime.currTime;
    auto r = s.run(() {
        SupervisedProcessConfig cfg;
        cfg.terminateGrace = 5.seconds;
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        auto got = superviseImpl(s, ["sh", "-c", "trap '' TERM; echo ready; sleep 30"], cfg,
            null, null, null, null, EINVAL);
        assert(got.hasError && got.error.code == ENOBUFS);
        assert(reapRightConsumed(testLastSupervisedPid), "the root was killed and reaped");
    });
    assert(!r.hasError);
    assert(MonoTime.currTime - before < 3.seconds, "hard kill and reap completed promptly");
}
