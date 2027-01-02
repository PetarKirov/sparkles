/++
The task executor ([SPEC TDM7, TDM15, TDM16, TDE1, TDC1–TDC6, TDD1](../../../../../../docs/specs/build-primitives/task-dag/SPEC.md)):
weighted admission with exclusive keys and file-claim conflicts, freshness,
conditional edge resolution, outcomes, the event stream, structured
fail-fast, external cancellation, and protected cleanup.

The executor knows actions only through an $(I action driver), and events
only through an $(I event sink). It is generic over the Event Horizon fiber
executor `X` and clock `C`, so the same code runs on the live `Sched` inside
a `LoopGroup` and on `TestSched` under a `TestClock`:

$(LIST
    * A driver `D` provides `TaskOutcome run(ref TaskContext!X)`, called on the
        task's own fiber ($(LREF isActionDriver)). It may also provide
        `Freshness freshness(ref TaskContext!X)` ($(LREF hasFreshness)),
        asked first on the same fiber: a task it calls fresh does not run.
    * A sink `S` provides `put(ref X, TaskEvent)` returning an `IoResult`:
        the intra-worker `Channel`, or the cross-worker channel once the
        reporter runs elsewhere ($(LREF isEventSink)). The executor is its only
        producer; it never closes it.
)

Admission ([SPEC TDM8]): ready tasks are considered in admission order
($(LREF admissionOrder)): the longest chain of predicted durations to the
end of the graph first, then presentation order. A task starts when its
exclusive keys are free, no task whose file claims conflict with its own runs
(TDM15), its weight, clamped to the capacity, fits, and so does its memory
(TDM18). A later task that fits starts past one that does not — backfilling —
until `starvationBound` has passed since a later task first started past it.
From then on it is considered first and reserved: only a task predicted to
end before it could start, sharing no key or file with it, starts beside it,
and after twice the bound none does, so a heavy task waits a bounded time,
however many light ones keep arriving. A task that waits only for a key or a
conflict never holds back the rest. A task whose fiber cannot be spawned (the fiber
slab is full) fails at once as `Failed(spawnFailed, ENOBUFS)`.

A task that looks up first (`ResourceClaim.lookupFirst`, TDM7) is admitted
twice. Its lookup starts once its keys and file claims are free, charged no
tokens, threads or memory, with at most `lookupSlots` such tasks between their
start and their charge; when its driver calls `TaskContext.execute`, it waits
for its claim like a ready task, in the same order, with the same backfill and
reservation, and is charged (`TaskCharged`) before its action executes.

Freshness (TDM16): a driver with `freshness` says, before a task runs,
whether a result recorded for the same action and inputs is reused. A fresh
task emits `TaskFresh`, runs nothing and succeeds; a stale one emits
`TaskStale` with the reason, then runs. A task the driver calls fresh is
stale nonetheless when a prerequisite ran in this run (`prerequisiteRan`).

Fail-fast ([SPEC TDC2]): the first authoritative failure — the lowest index
among those that complete in the same turn — emits `CancellationRequested`
once, closes admission, and interrupts every running task except cleanup.
A task decided after admission closed becomes `Blocked` when its block
descends from a failure, otherwise `Cancelled(notAdmitted)`. Cleanup tasks
(`TaskKind.cleanup`) still start once ready and run under `protect`. A
provisional failure never triggers fail-fast.

A task the executor interrupted that then reports `Failed` is recorded as
`Cancelled(interrupted)`: a child killed because the run was cancelled adds
no failure of its own.
+/
module sparkles.build_primitives.task.executor;

import core.lifetime : move;
import core.stdc.errno : ENOBUFS, EPIPE;
import core.time : Duration, MonoTime;
import std.sumtype : match;

import sparkles.event_horizon.cause : FiberContext, Interrupt, InterruptKind, interruptFiber,
    interruptRequested;
import sparkles.event_horizon.channel : Channel;
import sparkles.event_horizon.capability : isFiberExecutor;
import sparkles.event_horizon.scope_ : OnChildFailure, protect, ScopeOptions, withScope;

import sparkles.build_primitives.task.graph;
import sparkles.build_primitives.task.model;

/// Whether `D` can run a task's action on executor `X`.
enum bool isActionDriver(D, X) = __traits(compiles, (ref D d, ref TaskContext!X ctx) {
    TaskOutcome outcome = d.run(ctx);
});

/// Whether `D` says, before a task runs on executor `X`, whether it is fresh
/// (TDM16).
enum bool hasFreshness(D, X) = __traits(compiles, (ref D d, ref TaskContext!X ctx) {
    Freshness f = d.freshness(ctx);
});

/// Whether `S` accepts the executor's events on executor `X`: the shape of
/// `Channel.put` and of the cross-worker channel.
enum bool isEventSink(S, X) = __traits(compiles, (ref S s, ref X x, TaskEvent e) {
    auto r = s.put(x, move(e));
    bool failed = r.hasError;
});

/// What a driver sees of the task it runs.
struct TaskContext(X)
{
    X* exec;                 /// the executor the task's fiber runs on
    TaskIndex task;          ///
    const(TaskNode)* node;   ///

    private void delegate(TaskIndex, OutputStream, scope const(char)[], bool) outputFn;
    private void delegate(TaskIndex, ulong, Duration, ulong) usageFn;
    private void delegate(TaskIndex) reusedFn;
    private void delegate(TaskIndex, scope const(char)[]) noticeFn;
    private bool delegate(TaskIndex) executeFn;

    /**
    TDM7: says the task's action executes now, after a lookup that found no
    stored result, and waits until the executor charges its claim
    (`ResourceClaim.lookupFirst`), in admission order like any node's start
    (TDM8). True once charged, at once for a node that did not look up first
    or is already charged; false when the run was cancelled meanwhile, and
    the task then ends as cancelled without executing.
    */
    bool execute() => executeFn is null || executeFn(task);

    /// Reports one assembled output line (without its terminator); the
    /// executor numbers it and forwards it as a `TaskOutput` event.
    void output(OutputStream stream, scope const(char)[] line, bool unterminated = false)
        => outputFn(task, stream, line, unterminated);

    /**
    This context with every output line also handed to `tap` before it is
    reported: how a driver keeps what an in-process action says. A line
    longer than `lineAtMost` bytes (zero: none is) is its head to both, as
    a process's framer cuts one, ended, and `tap` is told it was `cut`, so
    no line is kept or reported whole past that bound (TDM14; codex review
    33, finding 11; agy review 33, finding 20).
    */
    TaskContext tapped(void delegate(OutputStream, scope const(char)[], bool unterminated, bool cut) tap,
        size_t lineAtMost = 0)
    {
        auto copy = this;
        auto inner = outputFn;
        copy.outputFn = (TaskIndex t, OutputStream stream, scope const(char)[] line, bool unterminated) {
            const cut = lineAtMost && line.length > lineAtMost;
            if (cut)
            {
                line = line[0 .. lineAtMost];
                unterminated = false;
            }
            tap(stream, line, unterminated, cut);
            inner(t, stream, line, unterminated);
        };
        return copy;
    }

    /// Reports a resource-usage sample whose resident set now is its peak.
    void usage(ulong rssBytes, Duration cpu) => usageFn(task, rssBytes, cpu, rssBytes);

    /// Reports a resource-usage sample: the peak resident set `rssBytes`, which
    /// charges the task (TDM18), and the resident set it holds now,
    /// `currentRssBytes`, which the budget credits against the host's free
    /// memory.
    void usage(ulong rssBytes, Duration cpu, ulong currentRssBytes)
        => usageFn(task, rssBytes, cpu, currentRssBytes);

    /// Reports that the task adopts a stored result rather than executing
    /// its action (TDM17); the executor forwards it as a `TaskReused` event.
    void reused() => reusedFn(task);

    /// Reports a line of the driver's own, apart from the action's output,
    /// that every reporter shows whatever the node's output policy (TDM21);
    /// the executor forwards it as a `TaskNotice` event.
    void notice(scope const(char)[] line) => noticeFn(task, line);

    /// Whether the run asked this task to stop: a cancellation checkpoint
    /// for in-process actions.
    bool cancelRequested() => interruptRequested(*exec.currentContext());

    /// TDM20: the memory limit the driver gives this task's processes, zero
    /// for none; an in-process action that starts processes runs them under
    /// it together.
    ulong memoryLimit;
    /// TDM20: what an in-process action reports of the processes it ran:
    /// their peak together, whether `memoryLimit` was set on them, and
    /// whether they were killed at it.
    ulong memoryPeak;
    bool memoryLimitSet;    /// ditto
    bool memoryLimitKilled; /// ditto
    /// What an in-process action reports of the CPU its processes used, user
    /// and system together, which predicts how many tokens its next run
    /// needs (ci CIC11).
    Duration cpuTime;
}

/// The admission gate's answer (TDM19).
struct AdmissionGate
{
    /// What the gate allows.
    enum Kind : ubyte
    {
        open,          /// admit by tokens and memory
        holdBounded,   /// memory pressure: hold while a node runs, for a bound
        holdUnbounded, /// a file system under its reserve: hold while a node runs, else cancel
        cancel,        /// a file system under its floor: cancel the run
    }

    Kind kind; ///
    string message; /// why, for a hold or a cancel
    /// TDM18: what the run may take beyond what its charged nodes hold: the
    /// memory free on the host or in the bounding cgroup, less a reserve.
    /// The effective budget is the smaller of the cap and what they hold
    /// plus this; `ulong.max` bounds nothing.
    ulong headroom = ulong.max;
    /// TDM18: the memory the host and the bounding cgroups actually leave,
    /// read from their charge, before any reserve: with nothing charged, a
    /// node whose claim exceeds it waits, for at most the hold bound.
    /// `ulong.max` bounds nothing.
    ulong available = ulong.max;
    /// TDM10: the weighted capacity the run may hold now, as the host's CPUs
    /// outside the run leave it: below the run's capacity, a node starts only
    /// while the running nodes' weight plus its own fits it, though with
    /// nothing running one still starts. It never raises the capacity, and
    /// nothing running is stopped when it falls. `uint.max` bounds nothing.
    uint tokens = uint.max;
}

/// Executor settings.
struct ExecutorOptions
{
    import core.time : seconds;

    /// Total weighted capacity (`--jobs`); at least 1.
    uint capacity = 1;
    /// Stop admission and cancel on the first authoritative failure.
    bool failFast;
    /// TDM18: what the running nodes' `memoryBytes` may add up to; zero
    /// turns the dimension off.
    ulong memoryBudget;
    /// TDM19: asked once per admission pass while a node is ready; null
    /// admits by tokens and memory alone.
    AdmissionGate delegate() gate;
    /// TDM19: how long a bounded hold keeps a ready node waiting, since it
    /// began or a node last finished, before one more is admitted.
    Duration holdBound = 30.seconds;
    /// TDM8: how long after a later node first started past it a ready node
    /// that does not fit is reserved: considered first, with only nodes
    /// predicted to end before it could start beside it; past twice this,
    /// none.
    Duration starvationBound = 30.seconds;
    /// TDM10: what the running nodes' threads (`ResourceClaim.threads`, else
    /// their weight) may add up to; zero turns the dimension off.
    uint threadBudget;
    /// TDM7: how many tasks that look up first may be between their start
    /// and their charge at once, each holding a fiber; zero is four times
    /// the capacity.
    uint lookupSlots;
}

/// What a run produced.
struct RunResult
{
    /// One terminal outcome per task, by index.
    TaskOutcome[] outcomes;
    /// The primary cause: the triggering failure under fail-fast, else the
    /// lowest-index task whose outcome fails the command. Invalid when none.
    TaskIndex primaryFailure;
    /// Why the run was cancelled, when it was.
    bool cancelled;
    CancelCause cancelCause; /// meaningful when `cancelled`
    /// The admission gate's reason, when it cancelled the run (TDM19).
    string cancelMessage;
    /// `0` success, `1` failure, `130` SIGINT, `143` SIGTERM ([SPEC TDC5]).
    int exitCode;
}

/**
Runs `graph` to completion on `exec` and returns every task's outcome.
Must be called from a fiber of `exec`. Events go to `sink`; the caller closes
it afterwards so the reporter drains and ends.
*/
RunResult runGraph(X, C, D, S)(ref X exec, ref C clock, const ref TaskGraph graph, ref D driver,
    ref S sink, ExecutorOptions options)
if (isFiberExecutor!X && isActionDriver!(D, X) && isEventSink!(S, X))
{
    auto executor = TaskExecutor!(X, C, D, S)(&exec, &clock, &graph, &driver, &sink, options);
    return executor.run();
}

/**
The order in which admission considers ready nodes (TDM8): by the longest
chain of predicted durations from the node to the end of the graph, its own
included, longest first, then by presentation order. The chain follows every
edge but a fallback's (`onFailure`), which a run that goes well never takes;
a node with no `predictedDuration` counts as one second, so a graph without
predictions is ordered by depth.
*/
uint[] admissionOrder(const ref TaskGraph graph) @safe pure nothrow
{
    import std.algorithm.sorting : sort;

    const n = graph.nodes.length;
    auto chain = new ulong[n];
    foreach_reverse (t; graph.topologicalOrder)
    {
        const own = graph[t].resources.predictedDuration;
        const cost = own > Duration.zero ? cast(ulong) own.total!"hnsecs" : 10_000_000;
        ulong longest;
        foreach (e; graph.outgoing(t))
            if (e.condition != EdgeCondition.onFailure && chain[e.dependent.value] > longest)
                longest = chain[e.dependent.value];
        chain[t.value] = cost + longest;
    }
    auto order = new uint[n];
    foreach (i; 0 .. n)
        order[i] = cast(uint) i;
    order.sort!((a, b) => chain[a] > chain[b] || chain[a] == chain[b] && a < b);
    return order;
}

///
@("build_primitives.task.executor.admissionOrder.longestChainFirst")
@safe pure nothrow unittest
{
    import core.time : seconds;
    import sparkles.build_primitives.task.testing : graphOf, tedge, tnode;

    // `a` → `b` is 1 + 1 = 2 s; `c` alone is 5 s; `d` and `e` 1 s each,
    // ties in presentation order; `f`'s fallback edge to `d` does not count.
    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("d"), tnode("e"), tnode("f")];
    nodes[2].resources.predictedDuration = 5.seconds;
    const g = graphOf(nodes, [tedge("a", "b"), tedge("f", "d", EdgeCondition.onFailure)]);
    string[] names;
    foreach (i; admissionOrder(g))
        names ~= g.nodes[i].id.text;
    assert(names == ["c", "a", "b", "d", "e", "f"]);
}

/**
The executor's state for one run: address-pinned, so it can hand its own
methods to task fibers as delegates. $(LREF runGraph) is the usual entry;
hold an instance to call $(LREF cancel) from another fiber (a signal
watcher).
*/
struct TaskExecutor(X, C, D, S)
{
    @disable this();
    @disable this(this);

    /// Prepares a run; nothing starts until $(LREF run).
    this(X* exec, C* clock, const(TaskGraph)* graph, D* driver, S* sink, ExecutorOptions options)
    in (options.capacity > 0, "--jobs must be positive")
    {
        this.exec = exec;
        this.clock = clock;
        this.graph = graph;
        this.driver = driver;
        this.sink = sink;
        this.options = options;
        const n = graph.nodes.length;
        outcomes = new OutcomeSlot[n];
        state = new TaskState[n];
        fibers = new FiberContext*[n];
        interrupted = new bool[n];
        streamSeq = new ulong[2 * n];
        chunkSeq = new ulong[n];
        started = new MonoTime[n];
        conflictHeld = new uint[n];
        ran = new bool[n];
        bypassedSince = new MonoTime[n];
        bypassed = new bool[n];
        memoryHeld = new ulong[n];
        phase = new Phase[n];
        chargedAt = new MonoTime[n];
        rssNow = new ulong[n];
        order = admissionOrder(*graph);
    }

    /**
    Requests external cancellation ([SPEC TDC5]): emits `CancellationRequested`
    with `cause` (unless the run is already cancelling), closes admission,
    and interrupts running tasks. Callable from any fiber of the executor.
    */
    void cancel(CancelCause cause)
    {
        if (cancelling)
            return;
        externalCause = cause;
        externalRequested = true;
        // Wake the scheduler if it is parked; a full channel means it is
        // not, and it checks the flag on its next turn.
        cast(void) completions.tryPut(Completion(TaskIndex.init));
    }

    /// Runs the graph; see $(LREF runGraph).
    RunResult run()
    {
        emit(TaskEventPayload(GraphPlanned(graph.nodes.length, graph.edges.length, options.capacity)));
        free = options.capacity;
        effectiveBudget = options.memoryBudget;
        lastFinish = clock.now();

        auto scoped = withScope!((ref sc) {
            // TDM19: while nodes run, the gate is asked on a timer whether or
            // not one is ready, so a file system filling mid-run cancels it
            // and a hold is reconsidered. One daemon fiber for the whole run,
            // taken before any task's: it never competes for a slot, and the
            // scope reaps it when the run ends.
            if (options.gate !is null)
                cast(void) sc.spawnDaemon(() {
                    while (!runOver && napBeforeAsking())
                        if (!runOver && running > 0)
                            cast(void) completions.tryPut(Completion(TaskIndex.init));
                });
            scope (exit)
                runOver = true;
            for (;;)
            {
                if (externalRequested && !cancelling)
                    requestCancellation(externalCause, TaskIndex.init);
                resolve();
                admit((TaskIndex t) { spawnTask(sc, t); });
                if (running == 0)
                {
                    // Under cancellation `admit` cancels the ready tasks it
                    // turns away, after `resolve` passed their dependents:
                    // decide those before the run ends, pass after pass
                    // until one decides nothing more and starts nothing.
                    size_t before;
                    do
                    {
                        before = progress();
                        resolve();
                        admit((TaskIndex t) { spawnTask(sc, t); });
                    }
                    while (running == 0 && progress() != before);
                    // TDM18: a node waiting for the memory really left, with
                    // nothing running to end, is asked about again after a
                    // nap, the gate's own interval.
                    if (running == 0 && idleHolding && !cancelling && !externalRequested && napBeforeAsking())
                        continue;
                    if (running == 0)
                        break;
                }
                // One completion parks; the rest of this turn's are drained
                // without parking, so simultaneous failures are compared.
                auto first = completions.take(*exec);
                if (first.hasError)
                {
                    // The scheduler fiber itself was interrupted (an outer
                    // shutdown): cancel the run, then keep collecting under
                    // protection so every child is accounted for.
                    protect!(() {
                        if (!cancelling)
                            requestCancellation(CancelCause.terminate, TaskIndex.init);
                        drainProtected((TaskIndex t) { spawnTask(sc, t); });
                    })(*exec);
                    break;
                }
                Completion[] batch = [move(first.value)];
                Completion more;
                while (completions.tryTake(more))
                    batch ~= more;
                finishBatch(batch);
            }
        })(*exec, ScopeOptions(onFailure: OnChildFailure.collect));

        RunResult result;
        result.outcomes = new TaskOutcome[outcomes.length];
        foreach (i, slot; outcomes)
        {
            if (slot.isNull)
            {
                // Name what stalled, and why it could not start.
                import std.conv : text;

                const t = TaskIndex(cast(uint) i);
                string waiting;
                foreach (edge; graph.incoming(t))
                    waiting ~= text(" ", (*graph)[edge.prerequisite].id.text, "=",
                        outcomes[edge.prerequisite.value].isNull ? text(state[edge.prerequisite.value]) : "decided");
                assert(false, text("the run ended with an undecided task: ", (*graph)[t].id.text, " (", state[i],
                    ", weight ", (*graph)[t].resources.jobsWeight, " of capacity ", options.capacity, ", free ", free,
                    "), its prerequisites:", waiting));
            }
            result.outcomes[i] = slot.get;
        }
        result.cancelled = cancelling;
        result.cancelCause = cancelCause;
        result.cancelMessage = gateMessage;
        result.primaryFailure = primaryCause;
        // TDC3: the lowest-index authoritative failure, never a task blocked
        // by one (a dependent can sort before its prerequisite); a block
        // that fails the command stands in only if no failure does.
        foreach (blocks; [false, true])
            foreach (i, ref outcome; result.outcomes)
            {
                if (result.primaryFailure.valid)
                    break;
                if (failsCommand(outcome) && (blocks || kindOf(outcome) == OutcomeKind.failed)
                    && graph.nodes[i].failurePolicy == FailurePolicy.authoritative)
                    result.primaryFailure = TaskIndex(cast(uint) i);
            }
        if (cancelling && cancelCause == CancelCause.interrupt)
            result.exitCode = 130;
        else if (cancelling && cancelCause == CancelCause.terminate)
            result.exitCode = 143;
        else
            result.exitCode = result.primaryFailure.valid || scoped.hasError
                || cancelling && cancelCause == CancelCause.resources ? 1 : 0;
        emit(TaskEventPayload(RunFinished(result.exitCode)));
        return result;
    }

private:
    enum TaskState : ubyte { pending, ready, running, done }
    // TDM7: where a running task that looks up first is between its start
    // and its end. `charged` for every other running task.
    enum Phase : ubyte
    {
        charged,   /// it holds its claim: its action executes
        lookingUp, /// it holds its keys and file claims only
        awaiting,  /// it missed and waits, parked, for its claim
        denied,    /// the run was cancelled while it waited
    }

    static struct Completion
    {
        TaskIndex task; // invalid: a wake-up, not a completion
        TaskOutcome outcome;
    }

    X* exec;
    C* clock;
    const(TaskGraph)* graph;
    D* driver;
    S* sink;
    ExecutorOptions options;

    Channel!(Completion, 64) completions;
    OutcomeSlot[] outcomes;
    TaskState[] state;
    FiberContext*[] fibers;
    bool[] interrupted;
    ulong[] streamSeq; // 2 per task: stdout, stderr
    ulong[] chunkSeq;
    MonoTime[] started;
    bool[string] heldKeys; // membership only; never iterated
    uint[] conflictHeld;   // per task: how many running tasks conflict with it
    bool[] ran;            // per task: its action ran (it was not fresh)
    uint free;
    uint threadsInUse; // TDM10: the running nodes' threads, under a thread budget
    // TDM18: what the running nodes hold of the budget, each the larger of
    // its charge at its start and the largest resident set it reported,
    // clamped to it.
    ulong memoryInUse;
    ulong[] memoryHeld; // per task, while it runs
    Phase[] phase;          // TDM7: per running task
    MonoTime[] chargedAt;   // TDM7: when a running task's claim was charged
    uint lookupsOpen;       // TDM7: the tasks looking up or awaiting their charge
    size_t executing;       // the running tasks that hold their claim
    uint[] order;       // TDM8: the indices in admission order
    MonoTime[] bypassedSince; // TDM8: when a ready task was first passed over
    bool[] bypassed;          // ditto: whether it was
    uint[] passedOver;        // TDM8: this pass's tasks that did not fit
    bool holding;       // TDM19: the gate holds a ready node back
    bool runOver;       // the gate's timer stops
    bool aloneRunning;  // TDM18: a claim above the budget runs, so nothing else starts
    bool idleHolding;     // TDM18: with nothing charged, a node waits, this pass, for the memory really left
    bool idleHeldLastPass; // ditto, the last pass
    MonoTime idleHoldSince; // when it began
    MonoTime holdSince; // when the hold began
    MonoTime lastFinish;
    string gateMessage; // why the gate cancelled the run
    size_t running;
    size_t decided; // the tasks with an outcome
    ulong sequence;
    bool sinkGone;
    // The sink's one producer turn: the holder numbers its event and puts
    // it, parking on backpressure while it holds the turn. The turn is
    // handed over in arrival order — a ticket per delivery, served one at a
    // time — so a producer that delivers again without parking queues
    // behind the ones already waiting, rather than taking the turn back
    // before they run (an `Admission` wakes a waiter without handing it the
    // unit). A task printing a long burst would otherwise hold the
    // scheduler off, and with it every completion, fail-fast and `cancel`.
    ulong nextTicket, servingTicket;
    // The parked holders of tickets `servingTicket + 1 .. nextTicket`, in
    // ticket order.
    FiberContext*[] turnQueue;

    void takeTurn()
    {
        const ticket = nextTicket++;
        if (ticket == servingTicket)
            return;
        turnQueue ~= exec.currentContext();
        // Parked with no cancel hook, so only `passTurn` wakes it.
        while (servingTicket != ticket)
            exec.park();
    }

    void passTurn()
    {
        ++servingTicket;
        if (turnQueue.length == 0)
            return;
        auto next = turnQueue[0];
        turnQueue = turnQueue[1 .. $];
        exec.wake(next);
    }

    bool cancelling;
    CancelCause cancelCause;
    TaskIndex primaryCause;
    bool externalRequested;
    CancelCause externalCause;

    void emit(TaskEventPayload payload, string text = null)
    {
        deliver(() => payload, text);
    }

    // Numbers and delivers one event (TDM12). Producers — the scheduler
    // fiber and every task fiber — take turns: a put parks while the sink is
    // full, and a producer that found room meanwhile would otherwise
    // overtake it with a later number. So the number (and the payload's
    // task-local numbers, from `make`) is drawn only once the turn is held,
    // and delivery order is numbering order.
    //
    // Delivery is not a cancellation checkpoint. The producers are the
    // fibers the run interrupts — a task on fail-fast or `cancel`, the
    // scheduler on an outer shutdown — and the events they still owe
    // (`TaskFinished`, `CancellationRequested`, `RunFinished`) are the ones
    // a reporter needs most. So the turn and the put run under `protect`,
    // and only a closed sink (`EPIPE`) ends delivery: a reporter that stops
    // early closes its source (`consumeEvents`), which wakes a parked put.
    void deliver(scope TaskEventPayload delegate() make, string text)
    {
        if (sinkGone)
            return;
        protect!(() {
            takeTurn();
            scope (exit)
                passTurn();
            if (sinkGone)
                return;
            auto event = TaskEvent(sequence++, clock.now(), make(), text);
            // A closed sink stops receiving; the run itself carries on.
            const put = sink.put(*exec, move(event));
            if (put.hasError && put.error.code == EPIPE)
                sinkGone = true;
        })(*exec);
    }

    // Spawns task `t`'s fiber. A rejected spawn — the executor's fiber slab
    // is full — settles the task at once as a failure to start, through the
    // ordinary completion path, so its weight and keys are released and
    // fail-fast sees it.
    void spawnTask(Sc)(ref Sc sc, TaskIndex t)
    {
        if (!sc.spawn(() { runTask(t); }))
            finishBatch([Completion(t, TaskOutcome(Failed(FailureReason.spawnFailed, ENOBUFS)))]);
    }

    void finish(TaskIndex t, TaskOutcome outcome, Duration elapsed = Duration.zero)
    {
        outcomes[t.value] = outcome;
        state[t.value] = TaskState.done;
        ++decided;
        emit(TaskEventPayload(TaskFinished(t, outcome, elapsed)));
    }

    bool isCleanup(TaskIndex t) const @safe pure nothrow @nogc
        => (*graph)[t].kind == TaskKind.cleanup;

    // Decides every pending task whose prerequisites are terminal, in
    // topological order, so a decision cascades within one pass.
    void resolve()
    {
        foreach (t; graph.topologicalOrder)
        {
            if (state[t.value] != TaskState.pending)
                continue;
            const r = readiness(*graph, t, outcomes);
            final switch (r.kind)
            {
                case ReadinessKind.waiting:
                    break;
                case ReadinessKind.blocked:
                    // Under cancellation a block becomes a cancellation,
                    // except where TDM6 keeps it: a failure's descendant,
                    // or an unneeded fallback (TDC2 item 4).
                    if (cancelling && !r.blocked.fromFailure
                        && r.blocked.reason != BlockReason.conditionUnmet && !isCleanup(t))
                        finish(t, TaskOutcome(Cancelled(CancelReason.notAdmitted)));
                    else
                        finish(t, TaskOutcome(r.blocked));
                    break;
                case ReadinessKind.cancelled:
                    finish(t, r.outcome);
                    break;
                case ReadinessKind.ready:
                    if (cancelling && !isCleanup(t))
                    {
                        finish(t, TaskOutcome(Cancelled(CancelReason.notAdmitted)));
                        break;
                    }
                    state[t.value] = TaskState.ready;
                    emit(TaskEventPayload(TaskReady(t)));
                    break;
            }
        }
    }

    // TDM18: whether `memory` fits beside `inUse`; a budget the running
    // tasks' resident sets overdraw fits nothing, a zero claim included.
    bool memoryFits(ulong memory, ulong inUse) const @safe pure nothrow @nogc
        => !options.memoryBudget || inUse <= effectiveBudget && memory <= effectiveBudget - inUse;

    // A task's predicted duration, a second without a prediction (TDM8).
    static Duration predictedCost(const ref TaskNode node) @safe pure nothrow @nogc
    {
        import core.time : seconds;

        return node.resources.predictedDuration > Duration.zero ? node.resources.predictedDuration : 1.seconds;
    }

    // TDM8: when the reserved task `r` could start, were the running tasks to
    // end as predicted: each at its start plus its prediction, or now if that
    // has passed.
    MonoTime reservedStart(uint r, MonoTime now)
    {
        import std.algorithm.sorting : sort;

        static struct End { MonoTime at; uint task; }
        End[] ends;
        foreach (j, s; state)
            if (s == TaskState.running && phase[j] == Phase.charged)
            {
                const at = chargedAt[j] + predictedCost((*graph)[TaskIndex(cast(uint) j)]);
                ends ~= End(at > now ? at : now, cast(uint) j);
            }
        ends.sort!((a, b) => a.at < b.at);
        const claim = (*graph)[TaskIndex(r)].resources;
        const weight = claim.admittedWeight(options.capacity);
        const memory = memoryOf(claim);
        // A claim above the budget starts only on an idle executor, and
        // nothing starts beside one (TDM18).
        const alone = options.memoryBudget && chargeOf(claim) > options.memoryBudget;
        bool aloneLeft = aloneRunning;
        const threads = options.threadBudget ? claim.admittedThreads(options.threadBudget) : 0;
        ulong tokens = free, inUse = memoryInUse, threadsUsed = threadsInUse;
        foreach (k, e; ends)
        {
            const ended = (*graph)[TaskIndex(e.task)].resources;
            tokens += ended.admittedWeight(options.capacity);
            if (options.threadBudget)
                threadsUsed -= ended.admittedThreads(options.threadBudget);
            inUse -= memoryHeld[e.task] < inUse ? memoryHeld[e.task] : inUse;
            if (options.memoryBudget && chargeOf(ended) > options.memoryBudget)
                aloneLeft = false;
            const idle = k + 1 == ends.length;
            if (idle || !alone && !aloneLeft && weight + tokenCut <= tokens && memoryFits(memory, inUse)
                && (!options.threadBudget || threadsUsed + threads <= options.threadBudget))
                return e.at;
        }
        return now;
    }

    // How far the tasks have progressed, each state counting more than the
    // one before it: an idle pass that changes nothing leaves it as it was.
    size_t progress() const @safe pure nothrow @nogc
    {
        size_t n;
        foreach (s; state)
            n += s;
        return n;
    }

    // TDM18: what a node claims at its start, its conservative charge when
    // that is the larger; a claim above the budget runs alone.
    static ulong chargeOf(const ref ResourceClaim claim) @safe pure nothrow @nogc
        => claim.coldBytes > claim.memoryBytes ? claim.coldBytes : claim.memoryBytes;

    // TDM18: what a claim takes from the memory budget, clamped to it;
    // nothing without a budget.
    ulong memoryOf(const ref ResourceClaim claim) const @safe pure nothrow @nogc
    {
        if (!options.memoryBudget)
            return 0;
        const charge = chargeOf(claim);
        return charge < options.memoryBudget ? charge : options.memoryBudget;
    }

    // TDM19: the wait before the gate is asked again: the clock's, where it
    // sleeps (a test's virtual time), else the scheduler's timer.
    // Whether the nap ended on time, not interrupted.
    bool napBeforeAsking()
    {
        import core.time : msecs;

        // Often enough to keep a short bound, at most four times a second.
        const nap = options.holdBound / 4 < 250.msecs ? options.holdBound / 4 : 250.msecs;
        static if (__traits(compiles, clock.sleep(nap)))
            return !clock.sleep(nap).hasError;
        else
        {
            import sparkles.event_horizon.io : sleep;

            return !sleep(*exec, nap).hasError;
        }
    }

    // TDM19: the gate holds a ready node back.
    void hold()
    {
        if (!holding)
            holdSince = clock.now();
        holding = true;
    }

    // TDM19: the gate cancels the run, saying why.
    void gateCancel(string message)
    {
        if (cancelling)
            return;
        gateMessage = message;
        holding = false;
        requestCancellation(CancelCause.resources, TaskIndex.init);
    }

    AdmissionGate gate;
    bool gateAsked;
    // TDM18: the budget admission fits memory in: the cap
    // (`ExecutorOptions.memoryBudget`), or less while the gate's headroom
    // says the host has less to spare. Lowering it stops admission; it
    // never stops a running node.
    ulong effectiveBudget;
    ulong[] rssNow;  // TDM18: per charged task, the resident set it last reported
    ulong rssInUse;  // their sum

    // TDM19: asks the gate, and follows its headroom (TDM18): the budget is
    // what the charged nodes use now, by the resident sets they last
    // reported, plus the headroom, at most the cap. Their charges beyond
    // what they use are not credited twice: what they have not taken yet is
    // still in the headroom, and admission fits charges in this budget.
    void askGate()
    {
        gate = options.gate();
        gateAsked = true;
        // An open gate ends a hold, whichever pass sees it.
        if (gate.kind == AdmissionGate.Kind.open)
            holding = false;
        if (!options.memoryBudget)
            return;
        const h = gate.headroom;
        const bound = h == ulong.max || h > ulong.max - rssInUse ? ulong.max : rssInUse + h;
        effectiveBudget = bound < options.memoryBudget ? bound : options.memoryBudget;
    }

    // TDM10: what the gate's tokens take off the capacity now.
    uint tokenCut() const
        => gate.tokens >= options.capacity ? 0 : options.capacity - (gate.tokens ? gate.tokens : 1);

    // Starts ready tasks in admission order (TDM8): by the longest chain
    // to the end of the graph, then presentation order, backfilling past a
    // task that does not fit until it has been passed over for the bound;
    // then the lookups of the tasks that look up first (TDM7).
    void admit(scope void delegate(TaskIndex) spawn)
    {
        gateAsked = false;
        // TDM18: an idle hold lasts while some node waits in it, pass after pass.
        idleHeldLastPass = idleHolding;
        idleHolding = false;
        head = TaskIndex.init;
        headWaits = WaitReason.none;
        startedInPass = 0;
        reservedTask = TaskIndex.init;
        scope (exit)
            reportAdmission();
        admitCharges(spawn);
        admitLookups(spawn);
    }

    // TDM7: whether task `i` waits for its claim: ready and charged at its
    // start, or past its lookup and parked for it.
    bool wantsCharge(uint i) const @safe pure nothrow @nogc
        => state[i] == TaskState.ready ? !(*graph)[TaskIndex(i)].resources.lookupFirst
            : state[i] == TaskState.running && phase[i] == Phase.awaiting;

    // TDM7: starts the lookups of ready tasks that look up first, in
    // admission order, while their keys and file claims are free and a
    // lookup slot is.
    void admitLookups(scope void delegate(TaskIndex) spawn)
    {
        const slots = options.lookupSlots ? options.lookupSlots
            : options.capacity < uint.max / 4 ? 4 * options.capacity : uint.max;
        foreach (i; order)
        {
            const t = TaskIndex(i);
            if (state[i] != TaskState.ready || !(*graph)[t].resources.lookupFirst)
                continue;
            // TDM19: a hold lets a lookup start, a cancel does not, and the
            // gate is asked before the first even with nothing running: a
            // hit writes to the store's file system.
            if (options.gate !is null && !cancelling && !gateAsked)
            {
                askGate();
                if (gate.kind == AdmissionGate.Kind.cancel)
                    gateCancel(gate.message);
            }
            if (cancelling && !isCleanup(t))
            {
                finish(t, TaskOutcome(Cancelled(CancelReason.notAdmitted)));
                continue;
            }
            // TDM8: a lookup never takes a key or a file the reserved task
            // needs, which it would hold until it ends.
            if (lookupsOpen >= slots || keyBusy(t) || reservedTask.valid && contends(i, reservedTask.value))
                continue;
            foreach (key; (*graph)[t].resources.exclusiveKeys)
                heldKeys[key] = true;
            foreach (other; graph.conflicts(t))
                ++conflictHeld[other.value];
            phase[i] = Phase.lookingUp;
            ++lookupsOpen;
            ++startedInPass;
            state[i] = TaskState.running;
            ++running;
            started[i] = clock.now();
            emit(TaskEventPayload(TaskStarted(t)));
            spawn(t);
        }
    }

    // TDM8: charges ready and awaiting tasks in admission order.
    void admitCharges(scope void delegate(TaskIndex) spawn)
    {
        // TDM19: while nodes run the gate is asked each pass, ready node or
        // not (under a memory budget, each pass: its headroom bounds what
        // fits, TDM18),
        // so a file system under its floor cancels a run whose ready
        // nodes all wait on tokens.
        // Once every node is decided nothing is left to admit, and a gate
        // asked then could only turn a finished run into a cancelled one.
        if (options.gate !is null && !cancelling && decided < state.length && (running > 0 || options.memoryBudget))
        {
            askGate();
            if (gate.kind == AdmissionGate.Kind.cancel)
                gateCancel(gate.message);
        }
        // TDM8: the tasks passed over for the bound are considered first, in
        // order. The first of them that does not fit is reserved: until twice
        // the bound, a later task starts only if it is predicted to end
        // before the reserved one could start, as the running tasks are
        // predicted to end; after it, nothing else starts. A gate that
        // cancels the run turns them away like any other, below.
        const now = clock.now();
        bool reserving;
        uint reserved;
        MonoTime shadow;
        // Those past twice the bound first, then the rest.
        foreach (pass; 0 .. 2)
            foreach (i; order)
            {
                const strict = pass == 0;
                if (cancelling || reserving)
                    break;
                if (!wantsCharge(i) || !bypassed[i] || state[i] == TaskState.ready && keyBusy(TaskIndex(i)))
                    continue;
                const aged = now - bypassedSince[i];
                if (strict ? aged < 2 * options.starvationBound : aged < options.starvationBound)
                    continue;
                const step = consider(i, spawn);
                if (step == Step.stop || step == Step.waits && strict)
                {
                    noteHead(i);
                    if (step == Step.waits)
                        reservedTask = TaskIndex(i);
                    return;
                }
                if (step == Step.waits)
                {
                    noteHead(i);
                    reserving = true;
                    reserved = i;
                    reservedTask = TaskIndex(i);
                    shadow = reservedStart(i, now);
                }
            }
        passedOver.length = 0;
        foreach (i; order)
        {
            if (!wantsCharge(i))
                continue;
            // A backfill ends before the reserved task could start, and never
            // takes a key or a file it needs.
            if (reserving && (i == reserved || now + predictedCost((*graph)[TaskIndex(i)]) > shadow || contends(i, reserved)))
                continue; // the reserved task is the head; `reserved` names it
            final switch (consider(i, spawn))
            {
                case Step.started:
                    // TDM8: every task that did not fit was passed over.
                    foreach (p; passedOver)
                        if (!bypassed[p])
                        {
                            bypassed[p] = true;
                            bypassedSince[p] = now;
                        }
                    passedOver.length = 0;
                    break;
                case Step.waits:
                    noteHead(i);
                    passedOver ~= i;
                    break;
                case Step.next:
                    if (state[i] == TaskState.ready)
                        noteHead(i);
                    break;
                case Step.stop:
                    noteHead(i);
                    return;
            }
        }
    }

    // TDM8: the admission trace. What the pass left waiting first, and why.
    TaskIndex head, reservedTask;
    WaitReason headWaits, lastWait;
    uint startedInPass;
    AdmissionState lastReported;
    bool reportedOnce;

    void noteHead(uint i)
    {
        if (!head.valid)
        {
            head = TaskIndex(i);
            headWaits = lastWait;
        }
    }

    // Emits the pass's `AdmissionState` when it differs from the last one.
    void reportAdmission()
    {
        uint ready;
        foreach (j, s; state)
            ready += s == TaskState.ready || phase[j] == Phase.awaiting;
        const s = AdmissionState(ready, cast(uint) executing, startedInPass, options.capacity - free, options.capacity - tokenCut,
            threadsInUse, options.threadBudget, memoryInUse, effectiveBudget, head, headWaits, reservedTask,
            options.memoryBudget);
        // A pass that started nothing reports a change of state only.
        AdmissionState unchanged = s;
        unchanged.started = lastReported.started;
        if (reportedOnce && !startedInPass && unchanged == lastReported)
            return;
        lastReported = s;
        reportedOnce = true;
        emit(TaskEventPayload(s));
    }

    enum Step : ubyte
    {
        started, /// it started
        waits,   /// it does not fit the tokens, the threads or the memory left
        next,    /// it was decided, or waits for a key or a conflict
        stop,    /// the gate stops this pass
    }

    // Whether tasks `a` and `b` share an exclusive key or their file claims
    // conflict (TDM7, TDM15).
    bool contends(uint a, uint b) const
    {
        foreach (other; graph.conflicts(TaskIndex(a)))
            if (other.value == b)
                return true;
        foreach (k; (*graph)[TaskIndex(a)].resources.exclusiveKeys)
            foreach (l; (*graph)[TaskIndex(b)].resources.exclusiveKeys)
                if (k == l)
                    return true;
        return false;
    }

    bool keyBusy(TaskIndex t)
    {
        if (conflictHeld[t.value] > 0)
            return true;
        foreach (key; (*graph)[t].resources.exclusiveKeys)
            if (key in heldKeys)
                return true;
        return false;
    }

    // Admits the ready task `i` if it can start now.
    Step consider(uint i, scope void delegate(TaskIndex) spawn)
    {
        const t = TaskIndex(i);
        // TDM7: a task past its lookup holds its keys and file claims, and
        // its fiber waits; a cancellation denies it rather than deciding it.
        const awaiting = state[i] == TaskState.running;
        // Turns the task away: a ready one is decided, an awaiting one was
        // denied by the cancellation and ends on its own fiber.
        Step turnAway()
        {
            if (!awaiting)
                finish(t, TaskOutcome(Cancelled(CancelReason.notAdmitted)));
            return Step.next;
        }
        if (cancelling && !isCleanup(t))
            return turnAway();
        if (!awaiting && keyBusy(t))
        {
            lastWait = WaitReason.key;
            return Step.next;
        }
        const claim = (*graph)[t].resources;
        const weight = claim.admittedWeight(options.capacity);
        // TDM10: a node's threads may exceed its tokens; the threads of the
        // running nodes stay within the run's thread budget.
        const threads = options.threadBudget ? claim.admittedThreads(options.threadBudget) : 0;
        // TDM18: with nothing executing, the first ready node starts, so a
        // prediction above the budget runs alone and never stalls the run;
        // while it runs, nothing else starts, a zero claim included.
        const memory = memoryOf(claim);
        const alone = options.memoryBudget && chargeOf(claim) > options.memoryBudget;
        // A budget the running nodes' resident sets overdraw fits nothing, a
        // zero claim included.
        // TDM10: the gate's tokens cut the capacity, but never the first node.
        lastWait = weight > free || executing > 0 && weight + tokenCut > free ? WaitReason.tokens
            : executing == 0 ? WaitReason.none
            : alone || aloneRunning ? WaitReason.alone
            : !memoryFits(memory, memoryInUse) ? WaitReason.memory
            : options.threadBudget && (threadsInUse > options.threadBudget || threads > options.threadBudget - threadsInUse)
                ? WaitReason.threads
            : WaitReason.none;
        if (lastWait != WaitReason.none)
            return Step.waits;
        // TDM18: with nothing charged a node is charged whatever its
        // prediction, but not past what the host and the bounding cgroups
        // actually leave, read from their charge (the gate's `available`):
        // the budget's estimates know nothing of what else they hold (the
        // runner itself, another run in a slice they share). It waits for
        // that, for at most the hold bound, so a claim that never fits still
        // runs; meanwhile a smaller one that fits may start.
        if (options.memoryBudget && executing == 0 && options.gate !is null && !cancelling)
        {
            if (!gateAsked)
                askGate();
            if (memory > gate.available)
            {
                const now = clock.now();
                // The hold carries over from the last pass that held.
                if (!idleHolding && !idleHeldLastPass)
                    idleHoldSince = now;
                idleHolding = true;
                if (now - idleHoldSince < options.holdBound)
                {
                    lastWait = WaitReason.memory;
                    return Step.waits;
                }
            }
        }
        lastWait = WaitReason.gate; // until the gate lets it start
        if (options.gate !is null && !cancelling)
        {
            if (!gateAsked)
            {
                askGate();
            }
            final switch (gate.kind)
            {
            case AdmissionGate.Kind.open:
                holding = false;
                break;
            case AdmissionGate.Kind.cancel:
                // The rest of this pass turns every ready node away, as
                // any cancellation does, so their dependents are decided;
                // a cleanup node still runs, protected, as it would under
                // any cancellation.
                gateCancel(gate.message);
                if (!isCleanup(t))
                    return turnAway();
                break;
            case AdmissionGate.Kind.holdUnbounded:
                // A hold waits for an executing node to end; a lookup or a
                // task awaiting its charge ends nothing the gate measures.
                if (executing > 0)
                {
                    hold();
                    return Step.stop;
                }
                gateCancel(gate.message);
                if (!isCleanup(t))
                    return turnAway();
                break;
            case AdmissionGate.Kind.holdBounded:
                if (executing > 0)
                {
                    if (!holding)
                    {
                        hold();
                        return Step.stop;
                    }
                    const since = holdSince > lastFinish ? holdSince : lastFinish;
                    if (clock.now() - since < options.holdBound)
                        return Step.stop;
                    holdSince = clock.now(); // one more, then hold again
                }
                else
                    holdSince = clock.now(), holding = true; // this one, then hold
                break;
            }
        }
        free -= weight;
        threadsInUse += threads;
        ++startedInPass;
        lastWait = WaitReason.none;
        memoryHeld[i] = memory;
        memoryInUse += memory;
        aloneRunning |= alone;
        idleHolding = false;
        ++executing;
        chargedAt[i] = clock.now();
        if (awaiting)
        {
            // TDM7: its fiber, parked in `execute`, resumes charged.
            phase[i] = Phase.charged;
            --lookupsOpen;
            // Woken whatever delivering the event does, exactly once.
            scope (exit)
                exec.wake(fibers[i]);
            emit(TaskEventPayload(TaskCharged(t)));
            return Step.started;
        }
        phase[i] = Phase.charged;
        foreach (key; claim.exclusiveKeys)
            heldKeys[key] = true;
        foreach (other; graph.conflicts(t))
            ++conflictHeld[other.value];
        state[i] = TaskState.running;
        ++running;
        started[i] = clock.now();
        emit(TaskEventPayload(TaskStarted(t)));
        spawn(t);
        return Step.started;
    }

    // TDM7: a task that looked up first says its action executes: it waits,
    // parked, until `consider` charges its claim or a cancellation denies it.
    bool onExecute(TaskIndex t)
    {
        const i = t.value;
        if (phase[i] != Phase.lookingUp)
            return phase[i] == Phase.charged;
        if (cancelling && !isCleanup(t))
        {
            phase[i] = Phase.denied;
            return false;
        }
        phase[i] = Phase.awaiting;
        // Wake the scheduler to consider it; a full channel means it is
        // awake, and it admits again before it parks.
        cast(void) completions.tryPut(Completion(TaskIndex.init));
        exec.park(); // exactly one wake: its charge or its denial
        // Charged, it still executes nothing once the run or its scope was
        // cancelled while the charge was delivered; it ends, and its claim is
        // released as any charged task's is.
        if (!isCleanup(t) && (cancelling || externalRequested || interruptRequested(*exec.currentContext())))
            return false;
        return phase[i] == Phase.charged;
    }

    // The body of a task's fiber.
    void runTask(TaskIndex t)
    {
        fibers[t.value] = exec.currentContext();
        TaskOutcome outcome;
        scope (exit)
        {
            fibers[t.value] = null;
            cast(void) protect!(() => completions.put(*exec, Completion(t, outcome)))(*exec);
        }
        auto ctx = TaskContext!X(exec, t, &(*graph)[t], &onOutput, &onUsage, &onReused, &onNotice,
            &onExecute);
        // TDM22: whatever the driver throws, an `Error` included, ends the
        // task failed: its fiber never ends with another outcome, or none.
        try
        {
            if (isCleanup(t))
                outcome = protect!(() => driveCatching(ctx))(*exec);
            else if (cancelling)
                outcome = TaskOutcome(Cancelled(CancelReason.interrupted));
            else if (isFresh(ctx))
                outcome = TaskOutcome(Succeeded());
            else
            {
                ran[t.value] = true;
                outcome = driveCatching(ctx);
            }
        }
        catch (Throwable error)
            outcome = thrown(t, error);
    }

    // TDM16: asks the driver, when it can say, and reports its answer. A
    // task is fresh only when no prerequisite ran; a driver that throws
    // has no record to offer.
    bool isFresh(ref TaskContext!X ctx)
    {
        static if (hasFreshness!(D, X))
        {
            Freshness f;
            try
                f = driver.freshness(ctx);
            catch (Exception)
                f = Freshness(Freshness.Kind.stale, reason: StaleReason.noRecord);
            if (f.kind == Freshness.Kind.notTracked)
                return false;
            if (f.kind == Freshness.Kind.fresh)
                foreach (e; graph.incoming(ctx.task))
                    if (ran[e.prerequisite.value])
                    {
                        f = Freshness(Freshness.Kind.stale, reason: StaleReason.prerequisiteRan);
                        break;
                    }
            if (f.kind == Freshness.Kind.fresh)
            {
                emit(TaskEventPayload(TaskFresh(ctx.task, f.inputs)));
                return true;
            }
            emit(TaskEventPayload(TaskStale(ctx.task, f.reason)), f.path);
        }
        return false;
    }

    TaskOutcome driveCatching(ref TaskContext!X ctx)
    {
        try
            return driver.run(ctx);
        catch (Throwable error)
            return thrown(ctx.task, error);
    }

    // TDM22: what a driver threw fails its task, and a notice names it.
    TaskOutcome thrown(TaskIndex t, Throwable error)
    {
        import std.conv : text;

        string line;
        try
            line = text(typeid(error).name, "@", error.file, "(", error.line, "): ", error.msg);
        catch (Throwable) // formatting may fail too: out of memory
            line = "the task threw an error";
        try
            onNotice(t, line);
        catch (Throwable)
        {
        }
        return TaskOutcome(Failed(FailureReason.contract));
    }

    void onOutput(TaskIndex t, OutputStream stream, scope const(char)[] line, bool unterminated)
    {
        auto seq = &streamSeq[2 * t.value + stream];
        deliver(() => TaskEventPayload(TaskOutput(t, stream, (*seq)++, chunkSeq[t.value]++, unterminated)),
            line.idup);
    }

    void onUsage(TaskIndex t, ulong rss, Duration cpu, ulong current)
    {
        // TDM18: a node holds the larger of its charge at its start and the
        // largest resident set it has reported, clamped to the budget. A
        // conservative charge is never released while the node runs: a
        // compile grows for most of its life, and an early sample says
        // little of its peak. The budget credits what it holds now
        // (`current`), which falls as it frees memory the host's headroom
        // then counts. A sample of no resident set counts for nothing.
        const charged = state[t.value] == TaskState.running && phase[t.value] == Phase.charged;
        const used = rss < options.memoryBudget ? rss : options.memoryBudget;
        if (rss && charged)
        {
            const now = current < used ? current : used;
            rssInUse = rssInUse - rssNow[t.value] + now;
            rssNow[t.value] = now;
        }
        if (charged && used > memoryHeld[t.value])
        {
            memoryInUse += used - memoryHeld[t.value];
            memoryHeld[t.value] = used;
        }
        emit(TaskEventPayload(TaskUsage(t, rss, cpu, current)));
    }

    void onReused(TaskIndex t)
    {
        emit(TaskEventPayload(TaskReused(t)));
    }

    void onNotice(TaskIndex t, scope const(char)[] line)
    {
        emit(TaskEventPayload(TaskNotice(t)), line.idup);
    }

    void finishBatch(Completion[] batch)
    {
        TaskIndex firstFailure;
        foreach (ref c; batch)
        {
            if (!c.task.valid)
                continue; // a cancellation wake-up
            const i = c.task.value;
            auto outcome = c.outcome;
            if (interrupted[i] && kindOf(outcome) == OutcomeKind.failed)
                outcome = TaskOutcome(Cancelled(CancelReason.interrupted));
            // A cancellation nothing asked for — neither the run nor an outer
            // shutdown of the scheduler — has no cause to control the exit
            // status (SPEC §3.4, TDC3), so the command would pass over work that
            // never finished: it is the action's failure.
            else if (kindOf(outcome) == OutcomeKind.cancelled && !interrupted[i] && !cancelling && !externalRequested
                && !interruptRequested(*exec.currentContext()))
                outcome = TaskOutcome(Failed(FailureReason.contract));
            const claim = (*graph)[c.task].resources;
            // A charged task that looked up first is timed from its charge,
            // not its lookup and its wait for the claim.
            const since = phase[i] == Phase.charged && (*graph)[c.task].resources.lookupFirst ? chargedAt[i] : started[i];
            // TDM7: a task that ended in or after its lookup, uncharged,
            // frees its lookup slot; a charged one its claim.
            if (phase[i] != Phase.charged)
                --lookupsOpen;
            else
            {
                free += claim.admittedWeight(options.capacity);
                if (options.threadBudget)
                    threadsInUse -= claim.admittedThreads(options.threadBudget);
                memoryInUse -= memoryHeld[i];
                memoryHeld[i] = 0;
                rssInUse -= rssNow[i];
                rssNow[i] = 0;
                if (options.memoryBudget && chargeOf(claim) > options.memoryBudget)
                    aloneRunning = false;
                --executing;
                lastFinish = clock.now();
            }
            phase[i] = Phase.charged;
            foreach (key; claim.exclusiveKeys)
                heldKeys.remove(key);
            foreach (other; graph.conflicts(c.task))
                --conflictHeld[other.value];
            --running;
            finish(c.task, outcome, clock.now() - since);
            if (kindOf(outcome) == OutcomeKind.failed
                && (*graph)[c.task].failurePolicy == FailurePolicy.authoritative
                && (!firstFailure.valid || c.task < firstFailure))
                firstFailure = c.task;
        }
        // Only fail-fast's trigger is a primary cause by completion; without
        // it, `run` takes the lowest-index failure (TDD1), whatever finished
        // first.
        if (options.failFast && firstFailure.valid && !cancelling)
        {
            primaryCause = firstFailure;
            requestCancellation(CancelCause.failFast, firstFailure);
        }
    }

    void requestCancellation(CancelCause cause, TaskIndex causal)
    {
        cancelling = true;
        cancelCause = cause;
        emit(TaskEventPayload(CancellationRequested(cause, causal)));
        foreach (i, f; fibers)
            if (f !is null && state[i] == TaskState.running && !isCleanup(TaskIndex(cast(uint) i)))
            {
                interrupted[i] = true;
                interruptFiber(f, Interrupt(cause == CancelCause.failFast
                    ? InterruptKind.cancelled : InterruptKind.shutdown));
            }
        // Running tasks that have not reached their fiber yet see
        // `cancelling` when they do, and so does every later decision.
        foreach (i, s; state)
            if (s == TaskState.running && fibers[i] is null)
                interrupted[i] = true;
        // TDM7: a task parked for its charge is denied it, and ends.
        foreach (i, p; phase)
            if (p == Phase.awaiting && !isCleanup(TaskIndex(cast(uint) i)))
            {
                phase[i] = Phase.denied;
                exec.wake(fibers[i]);
            }
    }

    // After the scheduler itself was interrupted: collect every running
    // task's completion and decide the rest, still starting each cleanup
    // node once it is ready (TDC2 item 8) — admission is closed to all other
    // work. Runs under `protect`.
    void drainProtected(scope void delegate(TaskIndex) spawn)
    {
        for (;;)
        {
            resolve();
            admit(spawn);
            if (running == 0)
                break;
            auto c = completions.take(*exec);
            if (c.hasError)
                break;
            finishBatch([move(c.value)]);
        }
        foreach (i, s; state)
            if (s == TaskState.ready || s == TaskState.pending)
                finish(TaskIndex(cast(uint) i), TaskOutcome(Cancelled(CancelReason.notAdmitted)));
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests: a deterministic fake driver under TestSched and TestClock
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    import core.time : msecs, seconds;
    import std.algorithm.iteration : filter, map;
    import std.array : array;

    import sparkles.build_primitives.task.testing;
}

@("build_primitives.task.executor.run.eventsAreSequencedAndMonotonic")
@system
unittest
{
    const g = graphOf([tnode("a"), tnode("b")], [tedge("a", "b")]);
    auto run = runFake(g, ["a": Script(5.msecs, lines: ["one", "two"]), "b": Script(3.msecs)],
        ExecutorOptions(capacity: 2));
    assert(run.result.exitCode == 0);
    foreach (i, e; run.events)
    {
        assert(e.sequence == i, "sequence numbers are dense from 0");
        if (i)
            assert(e.at >= run.events[i - 1].at, "timestamps are monotonic");
    }
    assert(run.events[0].payload.match!((GraphPlanned p) => p.nodes == 2 && p.capacity == 2, _ => false));
    assert(run.events[$ - 1].payload.match!((RunFinished f) => f.exitCode == 0, _ => false));
    const lines = run.events.filter!(e => e.payload.match!((TaskOutput o) => true, _ => false))
        .map!(e => e.text).array;
    assert(lines == ["one", "two"]);
    assert(run.startedAt["b"] - MonoTime.zero == 5.msecs, "b waits for a");
    assert(run.finishedAt["b"] - MonoTime.zero == 8.msecs);
}

@("build_primitives.task.executor.admission.capacityAndPresentationOrder")
@system
unittest
{
    // Inserted out of order; presentation order is by name.
    auto nodes = [tnode("e", 2), tnode("b", 2), tnode("f", 2), tnode("a", 2), tnode("d", 2), tnode("c", 2)];
    const g = graphOf(nodes, null);
    Script[string] scripts;
    foreach (n; nodes)
        scripts[n.id.text] = Script(10.msecs);

    auto wide = runFake(g, scripts, ExecutorOptions(capacity: 4));
    assert(wide.peakWeight == 4, "capacity bounds the running weight");
    assert(wide.startOrder == ["a", "b", "c", "d", "e", "f"]);
    assert(wide.finishedAt["f"] - MonoTime.zero == 30.msecs, "three waves of two");

    auto serial = runFake(g, scripts, ExecutorOptions(capacity: 1));
    assert(serial.peakWeight == 2, "a claim over capacity runs alone, clamped");
    assert(serial.startOrder == ["a", "b", "c", "d", "e", "f"]);
}

/// TDM10: the gate's tokens cut the capacity as the run goes, and restore
/// it: nothing running is stopped, and with nothing running one node starts.
@("build_primitives.task.executor.admission.gateTokensFollowTheHost")
@system
unittest
{
    import sparkles.build_primitives.task.testing : fakeClock;

    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("d")];
    const g = graphOf(nodes, null);
    Script[string] scripts;
    foreach (n; nodes)
        scripts[n.id.text] = Script(20.msecs);

    // Two tokens for the first 10 ms, then the run's whole capacity.
    AdmissionGate rising()
    {
        AdmissionGate gate;
        gate.tokens = fakeClock.now() - MonoTime.zero < 10.msecs ? 2 : 4;
        return gate;
    }
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &rising, holdBound: 8.msecs));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["a"] == MonoTime.zero && run.startedAt["b"] == MonoTime.zero, "two at once");
    const c = run.startedAt["c"] - MonoTime.zero;
    assert(c >= 10.msecs && c < 20.msecs, "the rest start once the host has room, before the first two end");

    // None left (zero counts as one): one node at a time, never none.
    AdmissionGate busy() => AdmissionGate(AdmissionGate.Kind.open, null, ulong.max, ulong.max, 0);
    auto serial = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &busy, holdBound: 8.msecs));
    assert(serial.result.exitCode == 0 && serial.peakWeight == 1);
    assert(serial.finishedAt["d"] - MonoTime.zero == 80.msecs);

    // Tokens above the capacity do not raise it.
    AdmissionGate plenty() => AdmissionGate(AdmissionGate.Kind.open, null, ulong.max, ulong.max, 64);
    assert(runFake(g, scripts, ExecutorOptions(capacity: 2, gate: &plenty)).peakWeight == 2);
}

/// TDM8: a task that does not fit the tokens left holds nothing back: the
/// light tasks after it start beside the running one.
@("build_primitives.task.executor.admission.backfillsPastAWaitingTask")
@system
unittest
{
    // `a` holds half the capacity; `b` needs all of it; `c`, `d` and `e`
    // fit beside `a`, so they start past `b`.
    const g = graphOf([tnode("a", 2), tnode("b", 4), tnode("c"), tnode("d"), tnode("e")], null);
    auto run = runFake(g, ["a": Script(10.msecs), "b": Script(5.msecs), "c": Script(1.msecs),
        "d": Script(1.msecs), "e": Script(1.msecs)], ExecutorOptions(capacity: 4));
    assert(run.startOrder == ["a", "c", "d", "e", "b"]);
    assert(run.startedAt["c"] - MonoTime.zero == 0.msecs && run.startedAt["d"] - MonoTime.zero == 0.msecs);
    assert(run.startedAt["e"] - MonoTime.zero == 1.msecs);
    assert(run.startedAt["b"] - MonoTime.zero == 10.msecs, "it starts once the tokens are free");
}

/// TDM8: backfilling past a task that needs memory the running tasks hold.
@("build_primitives.task.executor.admission.backfillsPastAWaitForMemory")
@system
unittest
{
    auto nodes = [tnode("a"), tnode("b"), tnode("c")];
    nodes[0].resources.memoryBytes = 4;
    nodes[1].resources.memoryBytes = 8;
    nodes[2].resources.memoryBytes = 4;
    const g = graphOf(nodes, null);
    auto run = runFake(g, ["a": Script(10.msecs), "b": Script(5.msecs), "c": Script(10.msecs)],
        ExecutorOptions(capacity: 8, memoryBudget: 10));
    assert(run.startedAt["c"] - MonoTime.zero == 0.msecs, "c fits beside a while b waits");
    assert(run.startedAt["b"] - MonoTime.zero == 10.msecs);
    assert(peakMemory(g, run) <= 10);
}

/// TDM8: ready tasks start by the longest chain of predicted durations to
/// the end of the graph, then in presentation order.
@("build_primitives.task.executor.admission.criticalPathFirst")
@system
unittest
{
    // One token: `b` heads the longest chain, so it starts before `a`, which
    // sorts first; then `c` (two to go) before `a`; then `a` before `d`.
    const g = graphOf([tnode("a"), tnode("b"), tnode("c"), tnode("d")], [tedge("b", "c"), tedge("c", "d")]);
    auto scripts = ["a": Script(1.msecs), "b": Script(1.msecs), "c": Script(1.msecs), "d": Script(1.msecs)];
    assert(runFake(g, scripts, ExecutorOptions(capacity: 1)).startOrder == ["b", "c", "a", "d"]);

    // Predicted durations outweigh the count of nodes: `a`'s 10 s is longer
    // than `b`, `c` and `d` at a second each.
    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("d")];
    nodes[0].resources.predictedDuration = 10.seconds;
    const timed = graphOf(nodes, [tedge("b", "c"), tedge("c", "d")]);
    assert(runFake(timed, scripts, ExecutorOptions(capacity: 1)).startOrder == ["a", "b", "c", "d"]);
}

/// TDM8: a task passed over by later ones is reserved after the starvation
/// bound: nothing predicted to end after it could start starts before it.
@("build_primitives.task.executor.admission.boundedWaitForAHeavyTask")
@system
unittest
{
    // `h` needs all four tokens and heads the longest chain; two chains of
    // light tasks, 10 ms and 7 ms each, keep a token busy at every moment, so
    // without the bound `h` would wait for both to end.
    TaskNode[] nodes = [tnode("s"), tnode("h", 4)];
    nodes[1].resources.predictedDuration = 100.seconds;
    TaskEdge[] edges = [tedge("s", "h")];
    Script[string] scripts = ["s": Script(1.msecs), "h": Script(10.msecs)];
    foreach (chain; ["x", "y"])
        foreach (k; 0 .. 10)
        {
            import std.conv : text;

            const name = text(chain, k);
            nodes ~= tnode(name);
            nodes[$ - 1].resources.predictedDuration = chain == "x" ? 10.msecs : 7.msecs;
            scripts[name] = Script(chain == "x" ? 10.msecs : 7.msecs);
            if (k)
                edges ~= tedge(text(chain, k - 1), name);
        }
    const g = graphOf(nodes, edges);
    auto bounded = runFake(g, scripts, ExecutorOptions(capacity: 4, starvationBound: 25.msecs));
    assert(bounded.result.exitCode == 0);
    // First passed over at 7 ms, when `y1` started; reserved at 35 ms, the
    // first pass after 32 ms; started once `x3` ended at 40 ms.
    assert(bounded.startedAt["h"] - MonoTime.zero == 40.msecs);
    assert(bounded.startedAt["y5"] >= bounded.finishedAt["h"], "nothing started while it waited for its reservation");
    auto unbounded = runFake(g, scripts, ExecutorOptions(capacity: 4, starvationBound: 1.seconds));
    assert(unbounded.startedAt["h"] - MonoTime.zero == 70.msecs, "passed over until nothing runs, when both chains end a task at once");
}

/// TDM8: while a reserved task waits, a task predicted to end before it
/// could start still starts, until twice the bound.
@("build_primitives.task.executor.admission.reservationBackfillsWhatEndsBeforeIt")
@system
unittest
{
    import std.conv : text;

    // Capacity 4: `a` (3 tokens, 20 ms) and `s` start; `h` (4 tokens),
    // ready at 1 ms, is passed over by `b0`. From 7 ms `h` is reserved; it
    // could start when `a` ends at 20 ms, so the 2 ms `b` tasks still start
    // until 10 ms, twice the bound; then nothing does before `h`.
    TaskNode[] nodes = [tnode("a", 3), tnode("h", 4), tnode("s")];
    nodes[0].resources.predictedDuration = 20.msecs;
    nodes[1].resources.predictedDuration = 100.seconds;
    TaskEdge[] edges = [tedge("s", "h")];
    Script[string] scripts = ["a": Script(20.msecs), "h": Script(10.msecs), "s": Script(1.msecs)];
    foreach (k; 0 .. 10)
    {
        nodes ~= tnode(text("b", k));
        nodes[$ - 1].resources.predictedDuration = 2.msecs;
        scripts[text("b", k)] = Script(2.msecs);
        if (k)
            edges ~= tedge(text("b", k - 1), text("b", k));
    }
    const g = graphOf(nodes, edges);
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 4, starvationBound: 5.msecs));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["b3"] - MonoTime.zero == 7.msecs && run.startedAt["b4"] - MonoTime.zero == 9.msecs,
        "reserved, and backfilled with what ends before it could start");
    assert(run.startedAt["h"] - MonoTime.zero == 20.msecs, "started as a ended");
    assert(run.startedAt["b5"] >= run.finishedAt["h"], "past twice the bound, nothing else started");
}

/// TDM8, TDM19: a gate that cancels the run when a reserved task is
/// considered turns every ready task away, and their dependents and cleanup
/// are still decided.
@("build_primitives.task.executor.admission.reservedTaskMeetsACancellingGate")
@system
unittest
{
    // Capacity 2: `a` starts, `h` (weight 2) waits, `l` starts past it. At
    // 10 ms nothing runs and `h`, passed over for the bound, is considered
    // first: the gate cancels. `q`, ready since `a` ended, is turned away;
    // `d` behind it is decided and the cleanup `z` runs.
    const g = graphOf([tnode("a"), tnode("d"), tnode("h", 2), tnode("l"), tnode("q"),
        tnode("z", 1, TaskKind.cleanup)],
        [tedge("a", "q"), tedge("q", "d"), tedge("q", "z", EdgeCondition.always)]);
    int asked;
    AdmissionGate cancelsSecond() => ++asked == 1 ? AdmissionGate.init
        : AdmissionGate(AdmissionGate.Kind.cancel, "/tmp: under its floor");
    auto run = runFake(g, ["a": Script(10.msecs), "h": Script(1.msecs), "l": Script(10.msecs),
        "q": Script(1.msecs), "d": Script(1.msecs), "z": Script(1.msecs)],
        ExecutorOptions(capacity: 2, gate: &cancelsSecond, starvationBound: 5.msecs));
    assert(run.result.cancelled && run.result.cancelCause == CancelCause.resources);
    assert(run.startedAt["l"] - MonoTime.zero == 0.msecs, "l started past h");
    assert(run.outcomeOf(g, "h") == "cancelled" && run.outcomeOf(g, "q") == "cancelled");
    assert(run.outcomeOf(g, "d") == "cancelled", "the dependent of a task turned away is decided");
    assert(run.outcomeOf(g, "z") == "succeeded", "the cleanup ran");
}

/// TDM18: a node on a default prediction is charged its conservative charge
/// for as long as it runs, so a burst of them does not start together on the
/// low prediction, and an early sample below it releases nothing.
@("build_primitives.task.executor.admission.coldBurstChargedConservatively")
@system
unittest
{
    import std.conv : text;

    // Ten cold compiles predicted at 1, charged 4, on a budget of 20: five
    // start at once, not ten. Each reports 1 after 5 ms, which releases
    // nothing: the other five start as the first end, at 10 ms.
    TaskNode[] nodes;
    Script[string] scripts;
    foreach (k; 0 .. 10)
    {
        nodes ~= tnode(text("c", k));
        nodes[$ - 1].resources.memoryBytes = 1;
        nodes[$ - 1].resources.coldBytes = 4;
        scripts[text("c", k)] = Script(10.msecs, rss: 1, rssAfter: 5.msecs);
    }
    const g = graphOf(nodes, null);
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 32, memoryBudget: 20));
    assert(run.result.exitCode == 0);
    size_t atOnce, atEnd;
    foreach (k; 0 .. 10)
    {
        atOnce += run.startedAt[text("c", k)] == MonoTime.zero;
        atEnd += run.startedAt[text("c", k)] - MonoTime.zero == 10.msecs;
    }
    assert(atOnce == 5, text(atOnce, " started at once"));
    assert(atEnd == 5, text(atEnd, " started as the first ended"));
    // Without the charge, all ten start on their predictions.
    foreach (ref n; nodes)
        n.resources.coldBytes = 0;
    const loose = graphOf(nodes, null);
    auto burst = runFake(loose, scripts, ExecutorOptions(capacity: 32, memoryBudget: 20));
    size_t all;
    foreach (k; 0 .. 10)
        all += burst.startedAt[text("c", k)] == MonoTime.zero;
    assert(all == 10);
}

/// TDM7: a warm run admits every lookup at once. Nodes that look up first
/// hold none of their claim while they look up, so ten whose claims would
/// run one at a time all look up together, and none is ever charged.
@("build_primitives.task.executor.admission.warmRunAdmitsEveryLookupAtOnce")
@system
unittest
{
    import std.conv : text;

    TaskNode[] nodes;
    Script[string] scripts;
    foreach (k; 0 .. 10)
    {
        nodes ~= tnode(text("c", k), 2);
        nodes[$ - 1].resources.memoryBytes = 8;
        nodes[$ - 1].resources.coldBytes = 10;
        nodes[$ - 1].resources.lookupFirst = true;
        scripts[text("c", k)] = Script(10.msecs, lookup: 1.msecs, hit: true);
    }
    const g = graphOf(nodes, null);
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 2, memoryBudget: 10, lookupSlots: 10));
    assert(run.result.exitCode == 0);
    foreach (k; 0 .. 10)
    {
        assert(run.startedAt[text("c", k)] == MonoTime.zero, text("c", k, " looked up at once"));
        assert(run.finishedAt[text("c", k)] - MonoTime.zero == 1.msecs);
    }
    assert(run.chargedAt.length == 0, "a hit is never charged");
    assert(run.events.countOf!((TaskCharged _) => true) == 0);
    // The same nodes charged at their start run one at a time.
    foreach (ref n; nodes)
        n.resources.lookupFirst = false;
    const charged = graphOf(nodes, null);
    auto serial = runFake(charged, scripts, ExecutorOptions(capacity: 2, memoryBudget: 10));
    assert(serial.finishedAt["c9"] - MonoTime.zero == 100.msecs);
}

/// TDM7, TDM8: a node that misses its lookup waits for its claim in
/// admission order, as a ready node does, and holds it only while it
/// executes; `lookupSlots` bounds the lookups open at once.
@("build_primitives.task.executor.admission.missChargedInAdmissionOrder")
@system
unittest
{
    import std.conv : text;

    // `long` heads the order; `a` and `b` miss, `h` hits. All four look up
    // at once; `long` and `a`'s misses take both tokens in order, `b` waits
    // for `a`, and `h` holds nothing.
    auto nodes = [tnode("a"), tnode("b"), tnode("h"), tnode("long")];
    nodes[3].resources.predictedDuration = 10.seconds;
    foreach (ref n; nodes)
        n.resources.lookupFirst = true;
    const g = graphOf(nodes, null);
    auto scripts = ["a": Script(5.msecs, lookup: 1.msecs), "b": Script(5.msecs, lookup: 1.msecs),
        "h": Script(5.msecs, lookup: 1.msecs, hit: true), "long": Script(20.msecs, lookup: 1.msecs)];
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 2));
    assert(run.result.exitCode == 0);
    foreach (n; ["a", "b", "h", "long"])
        assert(run.startedAt[n] == MonoTime.zero, n);
    assert(run.chargedAt["long"] - MonoTime.zero == 1.msecs);
    assert(run.chargedAt["a"] - MonoTime.zero == 1.msecs);
    assert(run.chargedAt["b"] - MonoTime.zero == 6.msecs, "b is charged as a's claim ends");
    assert("h" !in run.chargedAt);
    assert(run.startOrder == ["long", "a", "b"], "the driver executes in admission order");
    // One lookup slot: each looks up in turn, in admission order.
    auto narrow = runFake(g, scripts, ExecutorOptions(capacity: 2, lookupSlots: 1));
    assert(narrow.startedAt["long"] == MonoTime.zero);
    assert(narrow.startedAt["a"] - MonoTime.zero == 1.msecs, "a looks up once long is charged");
    assert(narrow.result.exitCode == 0);
}

/// TDM7, TDC2: a cancellation denies a node waiting for its charge: it ends
/// cancelled without executing, and the run leaves no fiber behind.
@("build_primitives.task.executor.admission.awaitingChargeIsCancelled")
@system
unittest
{
    // `f` fails at 5 ms under fail-fast while `w`, which missed at 1 ms,
    // waits for the token `f` holds.
    auto nodes = [tnode("f"), tnode("w")];
    nodes[0].resources.predictedDuration = 10.seconds;
    nodes[1].resources.lookupFirst = true;
    const g = graphOf(nodes, null);
    auto run = runFake(g, ["f": Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1))),
        "w": Script(5.msecs, lookup: 1.msecs)], ExecutorOptions(capacity: 1, failFast: true));
    assert(run.result.exitCode == 1);
    assert(run.outcomeOf(g, "w") == "cancelled");
    assert("w" !in run.chargedAt && run.startOrder == ["f"]);
}

/// TDM18: the budget follows the host's memory under its cap. While the
/// gate's headroom is small, nodes wait; once memory frees up, the budget
/// rises at the gate's next sample and they start beside the running one.
@("build_primitives.task.executor.admission.budgetRisesAsMemoryFrees")
@system
unittest
{
    // Four nodes of 4 under a cap of 10. The host has 4 to spare until
    // 10 ms, then plenty.
    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("d")];
    foreach (ref n; nodes)
        n.resources.memoryBytes = 4;
    const g = graphOf(nodes, null);
    Script[string] scripts;
    foreach (n; ["a", "b", "c", "d"])
        scripts[n] = Script(20.msecs);
    AdmissionGate freeing()
    {
        AdmissionGate gate;
        gate.headroom = fakeClock.now() - MonoTime.zero < 10.msecs ? 4 : 100;
        return gate;
    }
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, memoryBudget: 10, gate: &freeing,
        holdBound: 4.msecs));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["a"] == MonoTime.zero);
    const b = run.startedAt["b"] - MonoTime.zero;
    assert(b >= 10.msecs && b < 12.msecs, "b starts at the first sample after memory frees, before a ends");
    assert(run.startedAt["c"] - MonoTime.zero >= 20.msecs, "the cap still bounds: two of 4 fit 10");
    // With no memory freed, b waits for a.
    AdmissionGate tight()
    {
        AdmissionGate gate;
        gate.headroom = 4;
        return gate;
    }
    auto held = runFake(g, scripts, ExecutorOptions(capacity: 8, memoryBudget: 10, gate: &tight,
        holdBound: 4.msecs));
    assert(held.startedAt["b"] - MonoTime.zero == 20.msecs);
    // The trace says both: the effective budget, then the cap.
    bool both;
    foreach (ref e; run.events)
        e.payload.match!((AdmissionState s) { both |= s.memoryBudget == 4 && s.memoryCap == 10; }, (_) {});
    assert(both, "an admission event carries the effective budget beside the cap");
}

/// TDM18: a budget that shrinks below what the running nodes hold stops
/// admission and nothing else: they run to their end, and the next node
/// waits for them.
@("build_primitives.task.executor.admission.shrinkingBudgetRevokesNothing")
@system
unittest
{
    // `a` and `b` hold 4 each and use 3; `c` becomes ready at 6 ms, when
    // `s` ends. Plenty to spare at the start, none from 5 ms: the budget is
    // then what `a` and `b` use, 6, under the 8 they hold.
    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("s")];
    foreach (ref n; nodes[0 .. 3])
        n.resources.memoryBytes = 4;
    const g = graphOf(nodes, [tedge("s", "c")]);
    auto scripts = ["a": Script(20.msecs, rss: 3), "b": Script(20.msecs, rss: 3), "c": Script(5.msecs),
        "s": Script(6.msecs)];
    AdmissionGate shrinking()
    {
        AdmissionGate gate;
        gate.headroom = fakeClock.now() - MonoTime.zero < 5.msecs ? 100 : 0;
        return gate;
    }
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, memoryBudget: 20, gate: &shrinking,
        holdBound: 4.msecs));
    assert(run.result.exitCode == 0);
    assert(run.outcomeOf(g, "a") == "succeeded" && run.outcomeOf(g, "b") == "succeeded", "nothing is stopped");
    assert(run.finishedAt["a"] - MonoTime.zero == 20.msecs && run.finishedAt["b"] - MonoTime.zero == 20.msecs);
    assert(run.startedAt["c"] - MonoTime.zero == 20.msecs, "c waits for them, not for its 6 ms");
    // The budget it waited under: what `a` and `b` hold now, 6, not their 8
    // nor zero.
    bool six;
    foreach (ref e; run.events)
        e.payload.match!((AdmissionState s) { six |= s.memoryBudget == 6 && s.memoryCap == 20; }, (_) {});
    assert(six, "the budget credits the resident sets the nodes hold");
}

/// TDM18: the budget credits what the charged nodes hold now, their current
/// resident sets: a node using its charge leaves room beside it that the
/// headroom alone does not, and memory it frees stops being credited.
@("build_primitives.task.executor.admission.budgetCreditsCurrentResidentSets")
@system
unittest
{
    // `a` holds 2 and uses 2 from 1 ms; `b`, ready at 2 ms, claims 4. The
    // host has 4 to spare: the budget is 2 + 4 = 6, and `b` fits beside `a`.
    auto nodes = [tnode("a"), tnode("b"), tnode("s")];
    nodes[0].resources.memoryBytes = 2;
    nodes[1].resources.memoryBytes = 4;
    const g = graphOf(nodes, [tedge("s", "b")]);
    AdmissionGate four()
    {
        AdmissionGate gate;
        gate.headroom = 4;
        return gate;
    }
    auto run = runFake(g, ["a": Script(10.msecs, rss: 2, rssAfter: 1.msecs), "b": Script(1.msecs),
        "s": Script(2.msecs)], ExecutorOptions(capacity: 8, memoryBudget: 20, gate: &four));
    assert(run.startedAt["b"] - MonoTime.zero == 2.msecs, "credited, b starts beside a");

    // `a` peaks at 6 and frees all but 1 by 3 ms; `b`, ready at 4 ms, claims
    // 4 beside `a`'s charge of 6. Credited its peak the budget would be 12;
    // credited what it holds, 1 + 6 = 7, under the 10 `b` needs.
    nodes[0].resources.memoryBytes = 6;
    const h = graphOf(nodes, [tedge("s", "b")]);
    AdmissionGate six()
    {
        AdmissionGate gate;
        gate.headroom = 6;
        return gate;
    }
    auto freed = runFake(h, ["a": Script(10.msecs, rss: 6, rssAfter: 1.msecs, fallAfter: 3.msecs, fallTo: 1),
        "b": Script(1.msecs), "s": Script(4.msecs)], ExecutorOptions(capacity: 8, memoryBudget: 20, gate: &six));
    assert(freed.startedAt["b"] - MonoTime.zero == 10.msecs, "what a freed is the headroom's, not a's credit");
}

/// TDM19: a bounded hold's bound lifts the hold, not the budget: past it a
/// node starts only if its claim fits what the headroom leaves.
@("build_primitives.task.executor.gate.boundedHoldWithinTheBudget")
@system
unittest
{
    // `a` holds 4 and uses 4 throughout; the gate holds, bounded at 8 ms,
    // with 2 to spare. `b` (2) starts at the bound; `c` (3) waits for `a`.
    auto nodes = [tnode("a"), tnode("b"), tnode("c")];
    nodes[0].resources.memoryBytes = 4;
    nodes[0].resources.predictedDuration = 10.seconds;
    nodes[1].resources.memoryBytes = 2;
    nodes[1].resources.predictedDuration = 5.seconds;
    nodes[2].resources.memoryBytes = 3;
    const g = graphOf(nodes, null);
    AdmissionGate holding()
    {
        AdmissionGate gate = AdmissionGate(AdmissionGate.Kind.holdBounded, "memory pressure 20 %");
        gate.headroom = 2;
        return gate;
    }
    auto run = runFake(g, ["a": Script(40.msecs, rss: 4), "b": Script(1.msecs), "c": Script(1.msecs)],
        ExecutorOptions(capacity: 8, memoryBudget: 20, gate: &holding, holdBound: 8.msecs));
    assert(run.result.exitCode == 0);
    const b = run.startedAt["b"] - MonoTime.zero;
    assert(b >= 8.msecs && b < 11.msecs, "b fits the budget and starts at the bound");
    assert(run.startedAt["c"] - MonoTime.zero >= 40.msecs, "c does not fit, bound or not");
}

/// TDM18: with nothing charged, the first node is charged whatever its
/// prediction, but not past what the bounding cgroups actually leave (the
/// gate's `available`, read from their charge): it waits for that, for at
/// most the hold bound. A run in a 10 GiB scope, `ci` itself holding 3, was
/// killed at the scope's limit when an action predicted at 8 started alone on
/// the budget's estimate (`8.0GiB/3.6GiB cap 8.0GiB · wait: alone`); in a
/// slice other runs share, what they hold counts the same.
@("build_primitives.task.executor.admission.idleStartWaitsForRealMemory")
@system
unittest
{
    // `a` claims 8 under a cap of 10; the cgroups leave 3 until 10 ms, then 20.
    auto nodes = [tnode("a"), tnode("b")];
    nodes[0].resources.memoryBytes = 8;
    nodes[1].resources.memoryBytes = 15; // above the cap: alone, charged the cap
    const g = graphOf(nodes[0 .. 1], null);
    AdmissionGate freeing()
    {
        AdmissionGate gate;
        gate.available = fakeClock.now() - MonoTime.zero < 10.msecs ? 3 : 20;
        return gate;
    }
    auto run = runFake(g, ["a": Script(5.msecs)], ExecutorOptions(capacity: 8, memoryBudget: 10, gate: &freeing,
        holdBound: 40.msecs));
    assert(run.result.exitCode == 0);
    const a = run.startedAt["a"] - MonoTime.zero;
    assert(a >= 10.msecs && a < 12.msecs, "a starts once the cgroups leave room for it, not on its estimate");

    // They never leave enough: it starts at the bound, so the run never
    // stalls; a claim above the cap, alone, waits the same.
    AdmissionGate short_()
    {
        AdmissionGate gate;
        gate.available = 3;
        return gate;
    }
    foreach (node; nodes)
    {
        const one = graphOf([node], null);
        auto bounded = runFake(one, [node.id.text: Script(5.msecs)], ExecutorOptions(capacity: 8, memoryBudget: 10,
            gate: &short_, holdBound: 8.msecs));
        assert(bounded.result.exitCode == 0);
        const at = bounded.startedAt[node.id.text] - MonoTime.zero;
        assert(at >= 8.msecs && at < 11.msecs, "at the bound");
    }

    // A claim that fits what they leave starts at once, and one that does
    // not waits beside it by the budget, as before.
    AdmissionGate roomy()
    {
        AdmissionGate gate;
        gate.available = 9;
        return gate;
    }
    auto fits = runFake(g, ["a": Script(5.msecs)], ExecutorOptions(capacity: 8, memoryBudget: 10, gate: &roomy));
    assert(fits.startedAt["a"] == MonoTime.zero);
}

/// TDC5, TDM19: once every node is decided the gate is not asked, so a
/// file system that fills as the run ends does not cancel a finished run.
@("build_primitives.task.executor.gate.notAskedOnceDecided")
@system
unittest
{
    auto nodes = [tnode("a")];
    nodes[0].resources.memoryBytes = 1;
    const g = graphOf(nodes, null);
    AdmissionGate filling() => fakeClock.now() - MonoTime.zero < 5.msecs ? AdmissionGate.init
        : AdmissionGate(AdmissionGate.Kind.cancel, "/: under its floor");
    auto run = runFake(g, ["a": Script(5.msecs)], ExecutorOptions(capacity: 2, memoryBudget: 10, gate: &filling));
    assert(run.result.exitCode == 0 && !run.result.cancelled, "the run that finished succeeds");
}

/// TDM18: a running task that reports a resident set above its prediction
/// holds that much of the budget.
@("build_primitives.task.executor.admission.reportedMemoryOutgrowsThePrediction")
@system
unittest
{
    // `a` predicts 2 and reports 9 at once; `b`, ready a millisecond later,
    // predicts 2: it fits the prediction, not what `a` uses. `c` runs
    // throughout, so `b` starts by fitting once `a` releases what it held.
    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("s")];
    nodes[0].resources.memoryBytes = 2;
    nodes[1].resources.memoryBytes = 2;
    nodes[2].resources.memoryBytes = 1;
    nodes[2].resources.predictedDuration = 10.seconds; // first in order
    const g = graphOf(nodes, [tedge("s", "b")]);
    auto scripts = ["a": Script(10.msecs, rss: 9), "b": Script(1.msecs), "c": Script(30.msecs),
        "s": Script(1.msecs)];
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, memoryBudget: 10));
    assert(run.startedAt["b"] - MonoTime.zero == 10.msecs, "b waits for what a uses, then fits beside c");

    // A budget the resident sets overdraw fits nothing, a zero claim
    // included, until the overdraft ends.
    auto zero = [tnode("a"), tnode("c"), tnode("s"), tnode("z")];
    zero[0].resources.memoryBytes = 2;
    zero[1].resources.memoryBytes = 1;
    zero[1].resources.predictedDuration = 10.seconds;
    const gz = graphOf(zero, [tedge("s", "z")]);
    auto overdrawn = runFake(gz, ["a": Script(10.msecs, rss: 12), "c": Script(30.msecs), "s": Script(1.msecs),
        "z": Script(1.msecs)], ExecutorOptions(capacity: 8, memoryBudget: 10));
    assert(overdrawn.startedAt["z"] - MonoTime.zero == 10.msecs, "a zero claim waits while the budget is overdrawn");
    scripts["a"] = Script(10.msecs);
    auto predicted = runFake(g, scripts, ExecutorOptions(capacity: 8, memoryBudget: 10));
    assert(predicted.startedAt["b"] - MonoTime.zero == 1.msecs);
}

/// TDM10: a node's threads may exceed its tokens; the running nodes' threads
/// stay within the thread budget, and a trace names what waits, and why.
@("build_primitives.task.executor.admission.threadBudget")
@system
unittest
{
    // Capacity 8, threads 16: three legs of 2 tokens and 6 threads each. Two
    // fit the threads at once; the third waits for one to end, though four
    // tokens are free.
    auto nodes = [tnode("a", 2), tnode("b", 2), tnode("c", 2)];
    foreach (ref n; nodes)
        n.resources.threads = 6;
    const g = graphOf(nodes, null);
    auto scripts = ["a": Script(10.msecs), "b": Script(10.msecs), "c": Script(10.msecs)];
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, threadBudget: 16));
    assert(run.startedAt["b"] - MonoTime.zero == 0.msecs);
    assert(run.startedAt["c"] - MonoTime.zero == 10.msecs, "c waits for the threads");
    bool sawThreads;
    foreach (ref e; run.events)
        e.payload.match!(
            (AdmissionState s) {
                if (s.headWaits == WaitReason.threads && g[s.head].id.text == "c")
                {
                    assert(s.threadsUsed == 12 && s.threadBudget == 16 && s.tokensUsed == 4 && s.capacity == 8);
                    sawThreads = true;
                }
            },
            (_) {});
    assert(sawThreads, "the trace names the thread budget");
    // Without a budget the threads bound nothing: the tokens admit all three.
    auto unbounded = runFake(g, scripts, ExecutorOptions(capacity: 8));
    assert(unbounded.startedAt["c"] - MonoTime.zero == 0.msecs);

    // Threads above the budget are clamped to it: the node runs alone,
    // never deadlocks.
    auto wide = [tnode("w"), tnode("x")];
    wide[0].resources.threads = 40;
    const gw = graphOf(wide, null);
    auto alone = runFake(gw, ["w": Script(10.msecs), "x": Script(1.msecs)], ExecutorOptions(capacity: 8, threadBudget: 16));
    assert(alone.result.exitCode == 0);
    assert(alone.startedAt["x"] >= alone.finishedAt["w"] || alone.startedAt["w"] >= alone.finishedAt["x"]);
}

/// TDM8: a package's test starts the moment its link lands, beside the
/// compiles still ready or running, rather than after the last of them.
@("build_primitives.task.executor.admission.testsOverlapCompiles")
@system
unittest
{
    import std.conv : text;

    // `a`'s chain is the longest; ten more compiles of 20 ms each keep the
    // build going past 60 ms. `test-a` takes two of the six tokens.
    TaskNode[] nodes = [tnode("compile-a", 2), tnode("link-a", 2), tnode("test-a", 2)];
    nodes[0].resources.predictedDuration = 5.msecs;
    nodes[1].resources.predictedDuration = 5.msecs;
    nodes[2].resources.predictedDuration = 30.msecs;
    TaskEdge[] edges = [tedge("compile-a", "link-a"), tedge("link-a", "test-a")];
    Script[string] scripts = ["compile-a": Script(5.msecs), "link-a": Script(5.msecs), "test-a": Script(30.msecs)];
    foreach (k; 0 .. 10)
    {
        nodes ~= tnode(text("compile-", k), 2);
        nodes[$ - 1].resources.predictedDuration = 20.msecs;
        scripts[text("compile-", k)] = Script(20.msecs);
    }
    const g = graphOf(nodes, edges);
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 6));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["test-a"] - MonoTime.zero == 10.msecs, "the test starts as its link ends");
    assert(run.finishedAt["test-a"] < run.startedAt["compile-9"], "and runs beside the compiles");
}

@("build_primitives.task.executor.admission.overCapacityClaimRunsAlone")
@system
unittest
{
    const g = graphOf([tnode("a", 8), tnode("b"), tnode("c")], null);
    auto run = runFake(g, ["a": Script(10.msecs), "b": Script(4.msecs), "c": Script(4.msecs)],
        ExecutorOptions(capacity: 3));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["b"] - MonoTime.zero == 10.msecs, "nothing runs beside a clamped claim");
    assert(run.startedAt["c"] - MonoTime.zero == 10.msecs);
}

@("build_primitives.task.executor.admission.exclusiveKeysSerializeOnlyTheirHolders")
@system
unittest
{
    const g = graphOf([tnode("a", 1, TaskKind.report, ["coverage-publish"]),
        tnode("b", 1, TaskKind.report, ["coverage-publish"]), tnode("c")], null);
    auto run = runFake(g, ["a": Script(10.msecs), "b": Script(10.msecs), "c": Script(1.msecs)],
        ExecutorOptions(capacity: 8));
    assert(run.startedAt["b"] - MonoTime.zero == 10.msecs, "b waits for a's key");
    assert(run.startedAt["c"] - MonoTime.zero == 0.msecs, "a key wait holds back nothing else");
}

/// TDM15: writes that overlap, a tree and a file beneath it, serialize; a
/// write elsewhere, and a read ordered after a write, do not hold anything
/// back.
@("build_primitives.task.executor.admission.overlappingWritesSerialize")
@system
unittest
{
    import sparkles.build_primitives.fileset.pattern : CasePolicy;
    import sparkles.build_primitives.fileset.value : Filesets;

    auto sets = new Filesets(CasePolicy.sensitive);
    const docs = sets.glob("docs/**").value;
    const g = graphWith(sets, [
        claiming(tnode("a", 1, TaskKind.rewrite), Fileset.init, "out/"),
        claiming(tnode("b", 1, TaskKind.rewrite), Fileset.init, "out/b.txt"),
        claiming(tnode("c", 1, TaskKind.rewrite), docs, "docs/c.md"),
        claiming(tnode("d", 1, TaskKind.scan), docs),
        tnode("e"),
    ], [tedge("c", "d")]).value;
    assert(g.conflicts(g.indexOf(tid("a"))).length == 1);
    auto run = runFake(g, ["a": Script(10.msecs), "b": Script(10.msecs), "c": Script(3.msecs),
        "d": Script(1.msecs), "e": Script(1.msecs)], ExecutorOptions(capacity: 8));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["b"] - MonoTime.zero == 10.msecs, "b waits for the tree a writes");
    assert(run.startedAt["c"] - MonoTime.zero == 0.msecs, "a conflict holds back nothing else");
    assert(run.startedAt["d"] - MonoTime.zero == 3.msecs, "the reader follows its edge");
    assert(run.startedAt["e"] - MonoTime.zero == 0.msecs, "a node that states nothing");
}

/// TDM16: a fresh task runs nothing and succeeds; a stale one says why; a
/// task its driver calls fresh runs when a prerequisite ran.
@("build_primitives.task.executor.freshness.freshTasksStartNoProcess")
@system
unittest
{
    import std.conv : text;

    const Digest inputs = 7;
    const g = graphOf([tnode("a"), tnode("b"), tnode("c"), tnode("d"), tnode("e")],
        [tedge("a", "b"), tedge("c", "d")]);
    auto run = runFake(g, [
        "a": Script(5.msecs, freshness: Freshness(Freshness.Kind.fresh, inputs)),
        "b": Script(5.msecs, freshness: Freshness(Freshness.Kind.fresh, inputs)),
        "c": Script(5.msecs, freshness: Freshness(Freshness.Kind.stale,
            reason: StaleReason.inputChanged, path: "libs/base/src/buffer.d")),
        "d": Script(5.msecs, freshness: Freshness(Freshness.Kind.fresh, inputs)),
        "e": Script(5.msecs),
    ], ExecutorOptions(capacity: 8));
    assert(run.result.exitCode == 0);
    assert(run.startOrder == ["c", "e", "d"], "a fresh task's action never runs");
    assert(run.outcomeOf(g, "a") == "succeeded" && run.outcomeOf(g, "b") == "succeeded");
    assert(run.finishedAt["b"] - MonoTime.zero == 0.msecs, "fresh behind fresh");

    string[] fresh;
    string[] stale;
    foreach (e; run.events)
        e.payload.match!(
            (TaskFresh f) { assert(f.inputs == inputs); fresh ~= g[f.task].id.text; },
            (TaskStale s) { stale ~= text(g[s.task].id.text, " ", s.reason, " ", e.text); },
            (_) {});
    assert(fresh == ["a", "b"]);
    assert(stale == ["c inputChanged libs/base/src/buffer.d", "d prerequisiteRan "], text(stale));
    assert(countOf!((TaskFresh f) => g[f.task].id.text == "e")(run.events) == 0,
        "an untracked task says nothing");
}

/// TDM17: a driver that adopts a stored result says so before the outcome,
/// and the outcome is the one it reports.
@("build_primitives.task.executor.reuse.reportedBeforeTheOutcome")
@system
unittest
{
    import std.array : join;

    const g = graphOf([tnode("a"), tnode("b")], null);
    auto run = runFake(g, ["a": Script(2.msecs, reused: true), "b": Script(2.msecs)],
        ExecutorOptions(capacity: 2));
    assert(run.result.exitCode == 0);
    string[] seen;
    foreach (e; run.events)
        e.payload.match!(
            (TaskReused r) { seen ~= "reused " ~ g[r.task].id.text; },
            (TaskFinished f) { seen ~= "finished " ~ g[f.task].id.text; },
            (_) {});
    assert(seen == ["reused a", "finished a", "finished b"], seen.join(", "));
}

/// TDM21: a driver's notice reaches the sink as its own event, with its line,
/// apart from the task's output.
@("build_primitives.task.executor.notice.apartFromTheOutput")
@system
unittest
{
    import std.array : join;
    import std.conv : text;

    const g = graphOf([tnode("a")], null);
    auto run = runFake(g, ["a": Script(2.msecs, lines: ["out"], notices: ["not published: no room"])],
        ExecutorOptions(capacity: 1));
    assert(run.result.exitCode == 0);
    string[] seen;
    foreach (e; run.events)
        e.payload.match!(
            (TaskOutput o) { seen ~= "output " ~ e.text; },
            (TaskNotice n) { seen ~= text("notice ", g[n.task].id.text, " ", e.text); },
            (_) {});
    assert(seen == ["output out", "notice a not published: no room"], seen.join(", "));
}

/// TDM22: a driver that throws an `Error` fails its task, and a notice names
/// the error; the run ends, its dependents blocked and the rest run.
@("build_primitives.task.executor.thrown.anErrorFailsTheTask")
@system
unittest
{
    import std.algorithm.searching : canFind;
    import std.array : join;

    const g = graphOf([tnode("a"), tnode("b"), tnode("c"), tnode("z", 1, TaskKind.cleanup)],
        [tedge("a", "b"), tedge("c", "z", EdgeCondition.always)]);
    auto run = runFake(g, ["a": Script(2.msecs, error: "a broken invariant"),
        "c": Script(3.msecs), "z": Script(1.msecs, error: "a broken cleanup")],
        ExecutorOptions(capacity: 2));
    assert(run.result.exitCode == 1);
    assert(run.outcomeOf(g, "a") == "failed");
    assert(run.result.outcomes[g.indexOf(tid("a")).value].match!(
        (Failed f) => f.reason == FailureReason.contract, (_) => false));
    assert(run.outcomeOf(g, "b") == "blocked");
    assert(run.outcomeOf(g, "c") == "succeeded");
    assert(run.outcomeOf(g, "z") == "failed", "a protected cleanup's error fails it too");
    string[] notices;
    foreach (e; run.events)
        e.payload.match!((TaskNotice n) { notices ~= g[n.task].id.text ~ " " ~ e.text; }, (_) {});
    assert(notices.length == 2, notices.join(", "));
    assert(notices[0].canFind("a core.exception.AssertError@") && notices[0].canFind("): a broken invariant"),
        notices[0]);
    assert(notices[1].canFind("z core.exception.AssertError@") && notices[1].canFind("): a broken cleanup"),
        notices[1]);
}

@("build_primitives.task.executor.failFast.simultaneousFailuresPickTheLowestKey")
@system
unittest
{
    // a, b and c all fail at t=5, and their completions reach the
    // scheduler in one turn as c, a, b; d is still running and e has not
    // started.
    foreach (order; permutations(["a", "b", "c"]))
    {
        TaskNode[] nodes;
        foreach (name; order)
            nodes ~= tnode(name);
        nodes ~= [tnode("d"), tnode("e")];
        const g = graphOf(nodes, [tedge("d", "e")]);
        Script[string] scripts = ["d": Script(20.msecs), "e": Script(1.msecs)];
        foreach (name; order)
            scripts[name] = Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1)),
                yields: name == "c" ? 0 : 1);

        auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, failFast: true));
        assert(run.result.exitCode == 1);
        assert(g[run.result.primaryFailure].id.text == "a");
        assert(countOf!((CancellationRequested c) => c.cause == CancelCause.failFast
            && g[c.causalTask].id.text == "a")(run.events) == 1);
        assert(countOf!((CancellationRequested _) => true)(run.events) == 1, "exactly once");
        assert(run.outcomeOf(g, "d") == "cancelled");
        assert(run.outcomeOf(g, "e") == "cancelled");
        assert("e" !in run.startedAt, "no admission after cancellation");
    }
}

@("build_primitives.task.executor.failFast.blockedCancelledAndCleanup")
@system
unittest
{
    // a fails -> b, c blocked (from failure); d running -> interrupted; e
    // waits on d -> not admitted; cleanup runs always, protected.
    const g = graphOf([tnode("a"), tnode("b"), tnode("c"), tnode("d"), tnode("e"),
        tnode("z", 1, TaskKind.cleanup)], [tedge("a", "b"), tedge("b", "c"), tedge("d", "e"),
        tedge("c", "z", EdgeCondition.always), tedge("e", "z", EdgeCondition.always)]);
    Script[string] scripts = ["a": Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 2))),
        "d": Script(20.msecs), "z": Script(3.msecs)];

    // Completion orders scrambled through the durations.
    foreach (dDuration; [2.msecs, 20.msecs])
    {
        scripts["d"] = Script(dDuration);
        auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, failFast: true));
        assert(run.result.exitCode == 1);
        assert(run.outcomeOf(g, "b") == "blocked");
        assert(failsCommand(run.result.outcomes[g.indexOf(tid("c")).value]), "blocked from failure");
        assert(run.outcomeOf(g, "z") == "succeeded", "cleanup still runs");
        if (dDuration == 20.msecs)
        {
            assert(run.outcomeOf(g, "d") == "cancelled");
            assert(run.outcomeOf(g, "e") == "cancelled");
            assert("e" !in run.startedAt);
        }
        else
            assert(run.outcomeOf(g, "e") == "succeeded", "work finished before the failure stands");
    }

    // Without fail-fast, independent work runs on.
    auto patient = runFake(g, scripts, ExecutorOptions(capacity: 8));
    assert(patient.outcomeOf(g, "e") == "succeeded");
    assert(patient.outcomeOf(g, "b") == "blocked");
    assert(countOf!((CancellationRequested _) => true)(patient.events) == 0);
}

@("build_primitives.task.executor.failFast.readyButUnadmittedDecidesItsDependents")
@system
unittest
{
    // Capacity 1: `a` runs, `l` is ready and waits for room. `a` fails, the
    // run cancels `l` unadmitted with nothing left running, and `t`, which
    // waits on `l`, is decided too, not left undecided.
    // `a` is predicted to head the longest chain, so it starts first.
    auto nodes = [tnode("a"), tnode("l"), tnode("t")];
    nodes[0].resources.predictedDuration = 10.seconds;
    const g = graphOf(nodes, [tedge("l", "t")]);
    auto run = runFake(g, ["a": Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 2))),
        "l": Script(5.msecs), "t": Script(5.msecs)], ExecutorOptions(capacity: 1, failFast: true));
    assert(run.result.exitCode == 1);
    assert(run.outcomeOf(g, "l") == "cancelled");
    assert(run.outcomeOf(g, "t") == "cancelled");
}

@("build_primitives.task.executor.failFast.provisionalFailureFallsBackWithoutCancelling")
@system
unittest
{
    // coverage (provisional) fails -> plain retry runs -> classify.
    const g = graphOf([tnode("cov", 2, TaskKind.test, null, FailurePolicy.provisional),
        tnode("plain", 2), tnode("classify", 1, TaskKind.classify), tnode("other")],
        [tedge("cov", "plain", EdgeCondition.onFailure),
        tedge("cov", "classify", EdgeCondition.onCompletion),
        tedge("plain", "classify", EdgeCondition.onCompletion)]);
    auto run = runFake(g, ["cov": Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1))),
        "plain": Script(5.msecs), "other": Script(30.msecs)], ExecutorOptions(capacity: 8, failFast: true));
    assert(countOf!((CancellationRequested _) => true)(run.events) == 0, "a provisional failure is no trigger");
    assert(run.outcomeOf(g, "plain") == "succeeded");
    assert(run.outcomeOf(g, "classify") == "succeeded");
    assert(run.outcomeOf(g, "other") == "succeeded");
    assert(run.result.exitCode == 0);

    // A coverage success makes the fallback's condition impossible: blocked,
    // and no failure.
    auto clean = runFake(g, ["cov": Script(5.msecs)], ExecutorOptions(capacity: 8, failFast: true));
    assert(clean.outcomeOf(g, "plain") == "blocked");
    assert(clean.result.exitCode == 0);
}

@("build_primitives.task.executor.cancel.externalInterrupt")
@system
unittest
{
    const g = graphOf([tnode("a"), tnode("b"), tnode("c", 1, TaskKind.cleanup)],
        [tedge("a", "b"), tedge("b", "c", EdgeCondition.always)]);
    auto run = runFake(g, ["a": Script(10.msecs), "c": Script(1.msecs)], ExecutorOptions(capacity: 4),
        5.msecs, CancelCause.interrupt);
    assert(run.result.cancelled && run.result.cancelCause == CancelCause.interrupt);
    assert(run.result.exitCode == 130);
    assert(run.outcomeOf(g, "a") == "cancelled");
    assert(run.outcomeOf(g, "b") == "cancelled", "not admitted, and no failure");
    assert(run.outcomeOf(g, "c") == "succeeded");
    assert(countOf!((CancellationRequested c) => c.cause == CancelCause.interrupt
        && !c.causalTask.valid)(run.events) == 1);

    auto terminated = runFake(g, ["a": Script(10.msecs)], ExecutorOptions(capacity: 4),
        5.msecs, CancelCause.terminate);
    assert(terminated.result.exitCode == 143);
}

@("build_primitives.task.executor.cancel.scopeShutdownStillRunsCleanup")
@system
unittest
{
    import sparkles.event_horizon.cause : Interrupt, InterruptKind;
    import sparkles.event_horizon.channel : Channel;
    import sparkles.event_horizon.clock : TestClock;
    import sparkles.event_horizon.scope_ : withScope;
    import sparkles.event_horizon.testing : advanceAndSettle, TestSched;

    // The scope around the executor is shut down while `a` runs: `b` never
    // starts, but the cleanup `z` (always after `a`) must still run.
    const g = graphOf([tnode("a"), tnode("b"), tnode("z", 1, TaskKind.cleanup)],
        [tedge("a", "b"), tedge("a", "z", EdgeCondition.always)]);
    TestSched sched;
    auto clock = TestClock!(TestSched.Waker)(sched.waker());
    auto driver = FakeDriver(&clock, ["a": Script(20.msecs), "z": Script(1.msecs)]);
    Channel!(TaskEvent, 4) sink;
    RunResult result;
    sched.run(() {
        cast(void) withScope!((ref outer) {
            outer.spawn(() {
                for (auto e = sink.take(sched); !e.hasError; e = sink.take(sched)) {}
            });
            cast(void) withScope!((ref inner) {
                inner.spawn(() {
                    cast(void) clock.sleep(5.msecs);
                    inner.cancel(Interrupt(InterruptKind.shutdown));
                });
                result = runGraph(sched, clock, g, driver, sink, ExecutorOptions(capacity: 4));
            })(sched);
            sink.close();
        })(sched);
    });
    advanceAndSettle(sched, clock);
    assert(sched.liveFibers == 0);

    assert(result.cancelled && result.exitCode == 143);
    assert(kindOf(result.outcomes[g.indexOf(tid("a")).value]) == OutcomeKind.cancelled);
    assert(kindOf(result.outcomes[g.indexOf(tid("b")).value]) == OutcomeKind.cancelled);
    assert(kindOf(result.outcomes[g.indexOf(tid("z")).value]) == OutcomeKind.succeeded,
        "a ready cleanup node runs after the scheduler is interrupted");
    assert(driver.startOrder == ["a", "z"]);
}

@("build_primitives.task.executor.cancel.interruptedProducersStillDeliver")
@system
unittest
{
    import sparkles.event_horizon.cause : Interrupt, InterruptKind;
    import sparkles.event_horizon.channel : Channel;
    import sparkles.event_horizon.scope_ : withScope;
    import sparkles.event_horizon.testing : advanceAndSettle, TestSched;

    // Talkers print a line a millisecond into a reporter that takes an event
    // a millisecond, so they are parked delivering when fail-fast (`afail`
    // at 5 ms) or an outer shutdown (at 5 ms) interrupts them. Their puts,
    // and the scheduler's, must still land: every task's `TaskFinished`, the
    // one `CancellationRequested`, and `RunFinished`.
    static struct Talkers
    {
        Clock* clock;
        Script[string] scripts;

        TaskOutcome run(X)(ref TaskContext!X ctx)
        {
            const id = ctx.node.id.text;
            if (id[0] != 't')
            {
                const script = scripts.get(id, Script.init);
                cast(void) clock.sleep(script.duration);
                return script.outcome;
            }
            foreach (_; 0 .. 100)
            {
                if (clock.sleep(1.msecs).hasError || ctx.cancelRequested)
                    return TaskOutcome(Cancelled(CancelReason.interrupted));
                ctx.output(OutputStream.stdout, "line");
            }
            return TaskOutcome(Succeeded());
        }
    }

    foreach (shutdown; [false, true])
    {
        const g = graphOf([tnode("afail"), tnode("t1"), tnode("t2")], null);
        TestSched sched;
        auto clock = Clock(sched.waker());
        auto driver = Talkers(&clock, ["afail": shutdown ? Script(50.msecs)
            : Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1)))]);
        Channel!(TaskEvent, 4) sink;
        TaskEvent[] events;
        RunResult result;
        sched.run(() {
            cast(void) withScope!((ref outer) {
                outer.spawn(() {
                    for (auto e = sink.take(sched); !e.hasError; e = sink.take(sched))
                    {
                        events ~= e.value;
                        cast(void) clock.sleep(1.msecs);
                    }
                });
                cast(void) withScope!((ref inner) {
                    if (shutdown)
                        inner.spawn(() {
                            cast(void) clock.sleep(5.msecs);
                            inner.cancel(Interrupt(InterruptKind.shutdown));
                        });
                    result = runGraph(sched, clock, g, driver, sink, ExecutorOptions(capacity: 3, failFast: true));
                })(sched);
                sink.close();
            })(sched);
        });
        advanceAndSettle(sched, clock);
        assert(sched.liveFibers == 0);
        assert(result.exitCode == (shutdown ? 143 : 1));
        assert(countOf!((TaskFinished _) => true)(events) == 3, "a task's end was dropped");
        assert(countOf!((CancellationRequested _) => true)(events) == 1);
        assert(countOf!((RunFinished f) => f.exitCode == result.exitCode)(events) == 1);
        foreach (i, e; events)
            assert(e.sequence == i, "events arrive in sequence order");
    }
}

@("build_primitives.task.executor.failFast.aChattyTaskDoesNotStarveTheScheduler")
@system
unittest
{
    import sparkles.event_horizon.channel : Channel;
    import sparkles.event_horizon.scope_ : withScope;
    import sparkles.event_horizon.testing : advanceAndSettle, TestSched;

    // `chatty` prints 200 lines and parks only on the sink's backpressure;
    // the reporter takes an event a millisecond. `afail` fails at 5 ms. The
    // scheduler must get the emit turn between chatty's lines, record the
    // failure and interrupt chatty, rather than wait out its 200 lines.
    static struct Chatty
    {
        Clock* clock;

        TaskOutcome run(X)(ref TaskContext!X ctx)
        {
            if (ctx.node.id.text != "chatty")
            {
                cast(void) clock.sleep(5.msecs);
                return TaskOutcome(Failed(FailureReason.exitStatus, 1));
            }
            foreach (_; 0 .. 200)
            {
                if (ctx.cancelRequested)
                    return TaskOutcome(Cancelled(CancelReason.interrupted));
                ctx.output(OutputStream.stdout, "line");
            }
            return TaskOutcome(Succeeded());
        }
    }

    const g = graphOf([tnode("afail"), tnode("chatty")], null);
    TestSched sched;
    auto clock = Clock(sched.waker());
    auto driver = Chatty(&clock);
    Channel!(TaskEvent, 4) sink;
    TaskEvent[] events;
    RunResult result;
    sched.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                for (auto e = sink.take(sched); !e.hasError; e = sink.take(sched))
                {
                    events ~= e.value;
                    cast(void) clock.sleep(1.msecs);
                }
            });
            result = runGraph(sched, clock, g, driver, sink, ExecutorOptions(capacity: 2, failFast: true));
            sink.close();
        })(sched);
    });
    advanceAndSettle(sched, clock);
    assert(sched.liveFibers == 0);
    assert(result.exitCode == 1);
    assert(result.outcomes[g.indexOf(tid("chatty")).value] == TaskOutcome(Cancelled(CancelReason.interrupted)),
        "chatty ran to the end: the scheduler never got the turn");
    assert(countOf!((TaskOutput _) => true)(events) < 20);
    foreach (i, e; events)
        assert(e.sequence == i, "events arrive in sequence order");
}

@("build_primitives.task.executor.failFast.unneededFallbackStaysUnneeded")
@system
unittest
{
    // `plain` falls back on `cov`'s failure; `cov` succeeds. `a` fails and
    // triggers fail-fast. Whether `cov` finishes before or after the
    // cancellation, `plain` is the same unneeded fallback (TDM6, TDC2 item 4).
    const g = graphOf([tnode("a"), tnode("cov", 1, TaskKind.test, null, FailurePolicy.provisional),
        tnode("plain")], [tedge("cov", "plain", EdgeCondition.onFailure)]);
    foreach (covTakes; [1.msecs, 10.msecs])
    {
        auto run = runFake(g, ["a": Script(5.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1))),
            "cov": Script(covTakes, ignoresCancel: true)], ExecutorOptions(capacity: 4, failFast: true));
        assert(run.result.outcomes[g.indexOf(tid("plain")).value]
            == TaskOutcome(Blocked(BlockReason.conditionUnmet, g.indexOf(tid("cov")), g.indexOf(tid("cov")), false)),
            "an unneeded fallback is not a cancellation");
        assert(run.result.exitCode == 1);
    }
}

@("build_primitives.task.executor.failFast.interruptedFailureIsACancellation")
@system
unittest
{
    // `b` is interrupted by `a`'s failure but reports `Failed` anyway, as a
    // child killed by the teardown does: it is recorded as interrupted, and
    // `a` alone is the cause (TDC3).
    const g = graphOf([tnode("a"), tnode("b")], null);
    auto run = runFake(g, ["a": Script(1.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1))),
        "b": Script(10.msecs, TaskOutcome(Failed(FailureReason.signal, 15)), ignoresCancel: true)],
        ExecutorOptions(capacity: 2, failFast: true));
    assert(run.result.outcomes[g.indexOf(tid("b")).value] == TaskOutcome(Cancelled(CancelReason.interrupted)));
    assert(g[run.result.primaryFailure].id.text == "a");
}

@("build_primitives.task.executor.run.anUnaskedCancellationIsAFailure")
@system
unittest
{
    // `a` reports `Cancelled` though nothing cancelled the run (a driver
    // that lost its child, say): no cause stands behind it, so it is a
    // failure, its dependent is blocked by it, and the command fails.
    const g = graphOf([tnode("a"), tnode("b")], [tedge("a", "b")]);
    auto run = runFake(g, ["a": Script(1.msecs, TaskOutcome(Cancelled(CancelReason.interrupted)),
        ignoresCancel: true)], ExecutorOptions(capacity: 2));
    assert(!run.result.cancelled);
    assert(run.result.outcomes[g.indexOf(tid("a")).value] == TaskOutcome(Failed(FailureReason.contract)));
    assert(run.outcomeOf(g, "b") == "blocked");
    assert(run.result.exitCode == 1);
    assert(g[run.result.primaryFailure].id.text == "a");

    // A run that was cancelled keeps its tasks' cancellations.
    auto cancelled = runFake(g, ["a": Script(10.msecs)], ExecutorOptions(capacity: 2), 5.msecs,
        CancelCause.interrupt);
    assert(cancelled.outcomeOf(g, "a") == "cancelled" && cancelled.result.exitCode == 130);
}

@("build_primitives.task.executor.run.outputSequenceNumbersAreMonotonic")
@system
unittest
{
    // TDM12: per task, `streamSeq` counts each stream from 0 and `chunkSeq`
    // counts both streams together from 0, whatever interleaves between.
    const g = graphOf([tnode("a"), tnode("b")], null);
    auto run = runFake(g, ["a": Script(1.msecs, lines: ["a0", "a1", "a2"]),
        "b": Script(1.msecs, lines: ["b0", "!b1", "b2", "!b3"])], ExecutorOptions(capacity: 2));
    ulong[2] nextChunk;
    ulong[2][2] nextStream;
    size_t seen;
    foreach (ref e; run.events)
        e.payload.match!(
            (TaskOutput o) {
                assert(o.chunkSeq == nextChunk[o.task.value]++);
                assert(o.streamSeq == nextStream[o.task.value][o.stream]++);
                ++seen;
            },
            (_) {});
    assert(seen == 7);
    assert(nextChunk == [3, 4]);
    assert(nextStream[1] == [2, 2], "b's two streams count separately");
}

@("build_primitives.task.executor.run.outcomesIndependentOfCompletionOrder")
@system
unittest
{
    // A diamond with a failing branch: every assignment of durations gives
    // the same outcomes and the same primary cause.
    const g = graphOf([tnode("a"), tnode("b"), tnode("c"), tnode("d"), tnode("s", 1, TaskKind.report)],
        [tedge("a", "b"), tedge("a", "c"), tedge("b", "d"), tedge("c", "d"),
        tedge("d", "s", EdgeCondition.onCompletion), tedge("b", "s", EdgeCondition.onCompletion)]);
    string[] reference;
    foreach (durations; permutations([1, 2, 3]))
    {
        auto run = runFake(g, ["a": Script(durations[0].msecs),
            "b": Script(durations[1].msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1))),
            "c": Script(durations[2].msecs)], ExecutorOptions(capacity: 4));
        string[] outcomes;
        foreach (name; ["a", "b", "c", "d", "s"])
            outcomes ~= run.outcomeOf(g, name);
        if (reference is null)
            reference = outcomes;
        assert(outcomes == reference);
        assert(g[run.result.primaryFailure].id.text == "b");
    }
    assert(reference == ["succeeded", "failed", "succeeded", "blocked", "succeeded"]);
}

@("build_primitives.task.executor.run.primaryFailureIsTheLowestIndexWithoutFailFast")
@system
unittest
{
    // TDD1: without fail-fast, the primary cause is the lowest-index
    // failure, whichever of two independent failures completes first.
    const g = graphOf([tnode("a"), tnode("b")], null);
    foreach (aFirst; [true, false])
    {
        auto run = runFake(g, ["a": Script((aFirst ? 1 : 5).msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1))),
            "b": Script((aFirst ? 5 : 1).msecs, TaskOutcome(Failed(FailureReason.exitStatus, 2)))],
            ExecutorOptions(capacity: 2));
        assert(run.result.exitCode == 1);
        assert(g[run.result.primaryFailure].id.text == "a", "completion order chose the primary cause");
    }

    // A dependent that sorts before its failed prerequisite is blocked, and
    // fails the command, but the failure is the primary cause (TDC3).
    const blocked = graphOf([tnode("a"), tnode("z")], [tedge("z", "a")]);
    auto run = runFake(blocked, ["z": Script(1.msecs, TaskOutcome(Failed(FailureReason.exitStatus, 1)))],
        ExecutorOptions(capacity: 2));
    assert(run.outcomeOf(blocked, "a") == "blocked");
    assert(run.result.exitCode == 1);
    assert(blocked[run.result.primaryFailure].id.text == "z", "a blocked task became the primary cause");
}

@("build_primitives.task.executor.run.sequenceNumbersFollowDeliveryOrder")
@system
unittest
{
    // TDM12: twenty tasks emit output at once through the four-slot sink,
    // so producers park on backpressure; a producer that resumes must not
    // be overtaken by one numbered after it.
    TaskNode[] nodes;
    Script[string] scripts;
    foreach (i; 0 .. 20)
    {
        import std.conv : text;

        const name = text("t", i < 10 ? "0" : "", i);
        nodes ~= tnode(name);
        scripts[name] = Script(1.msecs, lines: ["l0", "l1", "l2", "l3", "l4", "l5"]);
    }
    const g = graphOf(nodes, null);
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 20));
    assert(run.result.exitCode == 0);
    assert(run.events.length - countOf!((AdmissionState _) => true)(run.events) == 1 + 20 * (1 + 1 + 6 + 1) + 1);
    foreach (i, e; run.events)
    {
        assert(e.sequence == i, "events arrive in sequence order");
        if (i)
            assert(e.at >= run.events[i - 1].at, "timestamps are monotonic");
    }
}

@("build_primitives.task.executor.admission.aRejectedSpawnFailsTheTask")
@system
unittest
{
    import core.stdc.errno : ENOBUFS;

    import sparkles.event_horizon.capability : SpawnOptions;
    import sparkles.event_horizon.cause : CancelContext;
    import sparkles.event_horizon.channel : Channel;
    import sparkles.event_horizon.testing : advanceAndSettle, TestSched;

    // An executor whose fiber slab holds `budget` more fibers: spawning a
    // task past it fails, as `Sched.spawn` does when its slab is exhausted.
    static struct SlabLimited
    {
        TestSched* inner;
        uint budget;

        FiberContext* currentContext() @safe nothrow @nogc => inner.currentContext();
        void park() @safe nothrow => inner.park();
        void wake(FiberContext* f) @safe nothrow @nogc => inner.wake(f);
        FiberContext* spawnFiber(scope CancelContext* node, in SpawnOptions opts, void delegate() body_) @safe nothrow
        {
            if (budget == 0)
                return null;
            --budget;
            return inner.spawnFiber(node, opts, body_);
        }
    }

    // `a` is predicted to head the longest chain, so it takes the one fiber.
    auto nodes = [tnode("a"), tnode("b"), tnode("c")];
    nodes[0].resources.predictedDuration = 10.seconds;
    const g = graphOf(nodes, [tedge("b", "c")]);
    foreach (failFast; [false, true])
    {
        TestSched sched;
        auto clock = Clock(sched.waker());
        auto driver = FakeDriver(&clock, ["a": Script(5.msecs)]);
        Channel!(TaskEvent, 4) sink;
        TaskEvent[] events;
        RunResult result;
        bool returned;
        sched.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawn(() {
                    for (auto e = sink.take(sched); !e.hasError; e = sink.take(sched))
                        events ~= e.value;
                });
                auto limited = SlabLimited(&sched, 1); // room for `a` only
                result = runGraph(limited, clock, g, driver, sink, ExecutorOptions(capacity: 4, failFast: failFast));
                returned = true;
                sink.close();
            })(sched);
        });
        advanceAndSettle(sched, clock);
        assert(returned, "the run hung on a task that never started");
        assert(sched.liveFibers == 0);
        assert(result.outcomes[g.indexOf(tid("b")).value] == TaskOutcome(Failed(FailureReason.spawnFailed, ENOBUFS)));
        assert(kindOf(result.outcomes[g.indexOf(tid("c")).value]) == OutcomeKind.blocked);
        assert(g[result.primaryFailure].id.text == "b");
        assert(result.exitCode == 1);
        assert(countOf!((TaskFinished f) => g[f.task].id.text == "b")(events) == 1);
        if (failFast)
        {
            assert(kindOf(result.outcomes[g.indexOf(tid("a")).value]) == OutcomeKind.cancelled);
            assert(countOf!((CancellationRequested c) => g[c.causalTask].id.text == "b")(events) == 1);
        }
        else
            assert(kindOf(result.outcomes[g.indexOf(tid("a")).value]) == OutcomeKind.succeeded);
    }
}

// The memory in use at its peak: the running nodes' `memoryBytes` summed over
// every instant one starts.
version (unittest) private ulong peakMemory(const ref TaskGraph g, const ref Run run) @safe
{
    ulong peak;
    foreach (ref n; g.nodes)
    {
        const at = run.startedAt[n.id.text];
        ulong sum;
        foreach (ref m; g.nodes)
            if (run.startedAt[m.id.text] <= at && run.finishedAt[m.id.text] > at)
                sum += m.resources.memoryBytes;
        if (sum > peak)
            peak = sum;
    }
    return peak;
}

/// TDM18: the running nodes' predicted memory never exceeds the budget, a
/// claim above it runs alone, and order holds across both dimensions.
@("build_primitives.task.executor.admission.memoryBudget")
@system
unittest
{
    auto nodes = [tnode("a"), tnode("b"), tnode("c"), tnode("d"), tnode("e")];
    foreach (ref n; nodes[0 .. 4])
        n.resources.memoryBytes = 4;
    nodes[4].resources.memoryBytes = 15;
    const g = graphOf(nodes, null);
    Script[string] scripts;
    foreach (name; ["a", "b", "c", "d", "e"])
        scripts[name] = Script(10.msecs);
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 8, memoryBudget: 10));
    assert(run.result.exitCode == 0);
    assert(peakMemory(g, run) <= 15, "only the oversized claim exceeds the budget, and alone");
    foreach (name; ["a", "b", "c", "d"])
        assert(run.startedAt["e"] >= run.finishedAt[name] || run.startedAt[name] >= run.finishedAt["e"],
            "the oversized claim runs alone");
    assert(run.startedAt["c"] >= run.finishedAt["a"], "two of 4 fit 10; the third waits");
    auto unbounded = runFake(g, scripts, ExecutorOptions(capacity: 8));
    assert(unbounded.startedAt["e"] == MonoTime.zero, "without a budget the dimension is off");
}

/// TDM19: a bounded hold keeps nodes waiting while one runs, admits one with
/// none running, admits one more after the bound, and every node completes.
@("build_primitives.task.executor.gate.boundedHold")
@system
unittest
{
    const g = graphOf([tnode("a"), tnode("b"), tnode("c")], null);
    auto scripts = ["a": Script(200.msecs), "b": Script(10.msecs), "c": Script(10.msecs)];
    AdmissionGate held() => AdmissionGate(AdmissionGate.Kind.holdBounded, "pressure");
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &held, holdBound: 50.msecs));
    assert(run.result.exitCode == 0, "nothing is stopped and every node completes");
    assert(run.startedAt["a"] == MonoTime.zero, "with none running, one is admitted");
    const b = run.startedAt["b"] - MonoTime.zero;
    assert(b >= 50.msecs && b < 200.msecs, "after the bound, one more");
    // Below the threshold again, admission resumes at once.
    int asked;
    AdmissionGate falls() => ++asked <= 2 ? AdmissionGate(AdmissionGate.Kind.holdBounded) : AdmissionGate.init;
    auto resumed = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &falls, holdBound: 10.seconds));
    assert(resumed.result.exitCode == 0);
    assert(resumed.startedAt["c"] - MonoTime.zero < 1.seconds, "resumed once the pressure fell, long before the bound");
}

/// TDM19: an unbounded hold cancels when nothing runs, and a cancel fails the
/// run with the gate's message.
@("build_primitives.task.executor.gate.diskCancels")
@system
unittest
{
    import std.algorithm.searching : canFind;

    // `b` and `c` become ready when `a` ends, while `d` still runs: held; once
    // `d` ends with nothing running, the run is cancelled.
    const g = graphOf([tnode("a"), tnode("b"), tnode("c"), tnode("d")], [tedge("a", "b"), tedge("a", "c")]);
    auto scripts = ["a": Script(20.msecs), "b": Script(10.msecs), "c": Script(10.msecs), "d": Script(80.msecs)];
    int asked;
    AdmissionGate filling() => ++asked == 1 ? AdmissionGate.init
        : AdmissionGate(AdmissionGate.Kind.holdUnbounded, "/tmp: 1 GiB free, under its 2 GiB reserve");
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &filling));
    assert(run.outcomeOf(g, "a") == "succeeded" && run.outcomeOf(g, "d") == "succeeded",
        "a running node is not stopped");
    assert(run.outcomeOf(g, "b") == "cancelled" && run.outcomeOf(g, "c") == "cancelled", "held, then not admitted");
    assert(run.result.cancelled && run.result.cancelCause == CancelCause.resources);
    assert(run.result.exitCode == 1 && run.result.cancelMessage.canFind("/tmp"));

    AdmissionGate full() => AdmissionGate(AdmissionGate.Kind.cancel, "/: 100 MiB free, under its floor");
    auto cancelled = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &full));
    assert(cancelled.result.exitCode == 1 && cancelled.result.cancelMessage.canFind("floor"));
    assert(cancelled.outcomeOf(g, "a") == "cancelled");
}

/// TDM7, TDM19: lookups start under a hold but not under a cancel, which the
/// gate is asked for before the first lookup even with nothing running; a
/// lookup takes no key the reserved task needs.
@("build_primitives.task.executor.gate.lookupsUnderTheGate")
@system
unittest
{
    import std.algorithm.searching : canFind;

    auto nodes = [tnode("a"), tnode("b")];
    foreach (ref n; nodes)
        n.resources.lookupFirst = true;
    const g = graphOf(nodes, null);
    auto scripts = ["a": Script(10.msecs, lookup: 1.msecs, hit: true), "b": Script(10.msecs, lookup: 1.msecs, hit: true)];
    AdmissionGate full() => AdmissionGate(AdmissionGate.Kind.cancel, "/: 100 MiB free, under its floor");
    auto cancelled = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &full));
    assert(cancelled.result.exitCode == 1 && cancelled.result.cancelMessage.canFind("floor"));
    assert(cancelled.outcomeOf(g, "a") == "cancelled" && cancelled.startOrder.length == 0);
    AdmissionGate held() => AdmissionGate(AdmissionGate.Kind.holdUnbounded, "/tmp: under its reserve");
    auto hits = runFake(g, scripts, ExecutorOptions(capacity: 4, gate: &held));
    assert(hits.result.exitCode == 0, "hits under a hold charge nothing and finish");
    assert(hits.startedAt["a"] == MonoTime.zero && hits.startedAt["b"] == MonoTime.zero);

    // `r` waits for the token `t` holds while `s` starts past it, and is
    // reserved once `s` ends, past the bound; `k`,
    // which looks up first and shares `r`'s key, does not start its lookup
    // until `r` has started.
    auto keyed = [tnode("t"), tnode("r", 2, TaskKind.test, ["k"]), tnode("k", 1, TaskKind.test, ["k"]),
        tnode("s")];
    keyed[0].resources.predictedDuration = 10.seconds;
    keyed[1].resources.predictedDuration = 5.seconds;
    keyed[2].resources.lookupFirst = true;
    const kg = graphOf(keyed, [tedge("s", "k")]);
    auto ks = ["t": Script(50.msecs), "r": Script(5.msecs), "k": Script(1.msecs, lookup: 1.msecs, hit: true),
        "s": Script(1.msecs)];
    auto run = runFake(kg, ks, ExecutorOptions(capacity: 2, starvationBound: 1.msecs));
    assert(run.result.exitCode == 0);
    assert(run.startedAt["k"] >= run.startedAt["r"], "the lookup waits for the reserved task");
}

/// TDM18: a claim above the budget runs alone, whatever the others claim: a
/// zero claim neither starts beside it nor lets it start beside itself.
@("build_primitives.task.executor.admission.aloneBesideZeroClaims")
@system
unittest
{
    foreach (first; [true, false])
    {
        auto big = tnode("big");
        big.resources.memoryBytes = 15;
        auto zero = tnode("zero"); // claims nothing
        const g = graphOf(first ? [big, zero] : [zero, big], null);
        auto run = runFake(g, ["big": Script(10.msecs), "zero": Script(10.msecs)],
            ExecutorOptions(capacity: 8, memoryBudget: 10));
        assert(run.result.exitCode == 0);
        assert(run.startedAt["zero"] >= run.finishedAt["big"] || run.startedAt["big"] >= run.finishedAt["zero"],
            first ? "nothing starts beside the oversized claim" : "the oversized claim waits for an idle executor");
    }
}

/// TDM19: the gate is asked while nodes run even when no ready node fits its
/// tokens, so a file system falling under its floor mid-node cancels the run
/// and the waiting node never starts.
@("build_primitives.task.executor.gate.floorWhileFull")
@system
unittest
{
    const g = graphOf([tnode("a-writer"), tnode("b-next")], null);
    auto scripts = ["a-writer": Script(5.seconds), "b-next": Script(10.msecs)];
    int asked;
    AdmissionGate filling() => ++asked == 1 ? AdmissionGate.init
        : AdmissionGate(AdmissionGate.Kind.cancel, "/tmp: under its floor");
    auto run = runFake(g, scripts, ExecutorOptions(capacity: 1, gate: &filling));
    assert(run.result.cancelled && run.result.cancelCause == CancelCause.resources);
    assert(run.outcomeOf(g, "a-writer") == "cancelled", "the run is cancelled while the writer runs");
    assert(run.outcomeOf(g, "b-next") == "cancelled");
    foreach (ref e; run.events)
        if (e.payload.match!((CancellationRequested _) => true, _ => false))
            assert(e.at - MonoTime.zero < 1.seconds, "asked to stop long before the writer would end");
}

/// TDM19: a cleanup node that becomes ready while the gate cancels the run
/// still runs, as it does under any cancellation.
@("build_primitives.task.executor.gate.cancelStillRunsCleanup")
@system
unittest
{
    const g = graphOf([tnode("a"), tnode("z", 1, TaskKind.cleanup)], [tedge("a", "z", EdgeCondition.always)]);
    int asked;
    AdmissionGate filling() => ++asked == 1 ? AdmissionGate.init
        : AdmissionGate(AdmissionGate.Kind.holdUnbounded, "/tmp: under its reserve");
    auto run = runFake(g, ["a": Script(10.msecs), "z": Script(1.msecs)], ExecutorOptions(capacity: 2, gate: &filling));
    assert(run.result.cancelled && run.result.cancelCause == CancelCause.resources);
    assert(run.outcomeOf(g, "a") == "succeeded");
    assert(run.outcomeOf(g, "z") == "succeeded", "the cleanup ran");
}
