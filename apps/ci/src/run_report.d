/**
What a `ci test` run reports of itself ([ci task-DAG CIC29](../../../docs/specs/ci/task-dag/SPEC.md)):
before it runs, how many actions it planned, by kind; at its end, where its
time went, what it reused and what it ran, what held it back, and what it
did to the disk and the memory.

---
    Planned   20 actions (the plan reused): 14 compile, 2 link, 2 generate, 2 test; …
    Phases    startup 82.1ms · toolchain 152.3ms · plan 188.9ms (reused) · prepare 43.4ms · run 236.1ms · …
    Actions   compile 0 ran, 13 reused, 1 unneeded · link 0 ran, 1 reused, 1 unneeded · …
    Busy      test 144.3ms (144.3ms of work)
    Critical  144.3ms over 1 task: test versions 144.3ms
    Slowest   test versions 144.3ms
    Waited    3.2s of 8.3s: memory 38%
    Disk      /home 468.6GiB → 468.6GiB free (−20.0MiB)
    Memory    scope peak 14.2GiB · tasks charged 10.0GiB at most · budget 10.8GiB
---

$(LREF RunObserver) gathers what the events say (task-DAG TDO11): each
task's ready, start and finish, whether it was reused, and the executor's
admission states (TDO10), from which it times how long the first ready task
waited and why. The driver adds the phases it timed, the disks and the
measured peak. The summary is kept as JSON beside the run's records
($(LREF summaryJson)), for `ci stats` or a CI step to read, and drawn as
status lines ($(LREF writeSummaryLines)).
*/
module run_report;

import core.time : Duration, MonoTime, msecs;

import std.conv : text, to;
import std.sumtype : match;

import sparkles.base.text.writers : writeDuration, writeBytes, writeInteger;
import sparkles.build_primitives.task.graph : TaskGraph;
import sparkles.build_primitives.task.live_view : Transcript;
import sparkles.build_graph.execute : RunStats;
import sparkles.build_primitives.task.model;

/// The kinds of action a summary counts apart.
enum ActionClass : ubyte
{
    compile,  ///
    archive,  ///
    link,     ///
    generate, ///
    test,     ///
    other,    ///
}

/// The kinds' names, as task ids begin with them.
static immutable string[ActionClass.max + 1] classNames = ["compile", "archive", "link", "generate", "test", "other"];

/// The kind of the task `id`, from its first segment.
ActionClass classOf(scope const(char)[] id) @safe pure nothrow @nogc
{
    foreach (i, name; classNames[0 .. $ - 1])
        if (id.length > name.length && id[0 .. name.length] == name && id[name.length] == ':')
            return cast(ActionClass) i;
    return ActionClass.other;
}

///
@("run_report.classOf")
@safe pure nothrow @nogc unittest
{
    assert(classOf("compile:sparkles.base:library:ldc:abc") == ActionClass.compile);
    assert(classOf("test:sparkles.base:test-root:ldc:abc:parallel") == ActionClass.test);
    assert(classOf("compiler") == ActionClass.other);
    assert(classOf("coverage:merge") == ActionClass.other);
}

/**
One kind's actions: how many the run planned, reused and executed (the
driver's counts, `RunStats`, once $(LREF reconcile)d), how many it did not
need (a fallback whose attempt succeeded), how many of those executed failed,
and of those how many were a coverage attempt its plain retry stands for
(`fellBack`, CIC7); how long any of them ran (`busy`, the union of their
intervals) and the time they ran for together (`work`).
*/
struct KindTally
{
    size_t planned;  ///
    size_t reused;   ///
    size_t executed; ///
    size_t unneeded; ///
    size_t failed;   /// of those executed, authoritatively
    size_t fellBack; /// of those executed, provisional failures
    Duration busy;   ///
    Duration work;   ///
    /// The planned actions the run neither ran, reused nor needed (blocked
    /// behind a failure, cancelled, skipped, failed before starting), each
    /// counted once by its identity.
    size_t notRun;
    /// Of those reused, the compiles reused although a module they import
    /// changed, in bodies they never read (build-graph BGK10).
    size_t cutOff;
}

/// A task and how long it took, by the name the status lines give it and
/// by its id, which tells variants of one name apart.
struct TimedTask
{
    string name;   ///
    Duration took; ///
    string id;     ///
}

/// A file system's free space at the start of the run and at its end.
struct DiskChange
{
    string name;        /// a path on it
    ulong size;         ///
    ulong freeBefore;   ///
    ulong freeAfter;    /// when `measuredAfter`
    bool measuredAfter; /// false: it could not be read at the end
}

/**
Where a run's time went, one after another: from the process's start to
planning (`startup`); identifying the toolchain (`toolchain`); planning, or
checking the plan kept for the request (`planning`, `planReused`); lowering
the plan onto the executor's nodes and preparing the run (`preparing`); the
executor's run (`execution`); the store's work after it, its peaks, timings
and eviction (`store`); merging coverage (`coverage`); and the run's records
(`records`). `total` runs from the process's start to the summary; what the
phases leave of it is `other`.
*/
struct Phases
{
    Duration startup;    ///
    Duration toolchain;  ///
    Duration planning;   ///
    bool planReused;     ///
    Duration preparing;  ///
    Duration execution;  ///
    Duration store;      ///
    Duration coverage;   ///
    Duration records;    ///
    Duration total;      ///

    /// What the named phases leave of `total`.
    Duration other() const @safe pure nothrow @nogc
    {
        const named = startup + toolchain + planning + preparing + execution + store + coverage + records;
        return total > named ? total - named : Duration.zero;
    }
}

/// What a run reports at its end; see the module documentation.
struct RunSummary
{
    /// The JSON's format: any change to what it holds moves it.
    enum uint format = 1;

    Phases phases;                           ///
    KindTally[ActionClass.max + 1] kinds;    ///
    /// The longest chain of the graph, each task weighing the time it
    /// executed for (a reused one weighs nothing), and that chain's tasks
    /// that executed, prerequisites first.
    Duration criticalPath;
    const(TimedTask)[] criticalTasks;        /// ditto
    const(TimedTask)[] slowest;              /// the slowest tasks that executed, slowest first
    /// How long the first ready task waited, by why (TDM8): an interval
    /// between two admission states counts for the earlier one's reason.
    Duration[WaitReason.max + 1] waited;
    Duration admitting;                      /// from the first admission state to the run's end
    uint capacity;                           ///
    uint tokensPeak;                         ///
    uint threadBudget;                       ///
    uint threadsPeak;                        ///
    ulong memoryBudget;                      ///
    /// What the budget may grow to, when it follows the memory available
    /// (CIC23); 0 when the executor reports none.
    ulong memoryCap;
    /// The most memory the running tasks were charged at an admission pass
    /// (TDM18: each its prediction, or its sampled peak when larger).
    ulong memoryChargedPeak;
    ulong memoryMeasuredPeak;                /// the run scope's `memory.peak`; 0: not measured
    DiskChange[] disks;                      ///
    int exitCode;                            /// the run's, as its driver ended it

    /// The tasks planned, reused and executed, every kind together.
    size_t planned() const @safe pure nothrow @nogc => sumOf!"planned";
    /// ditto
    size_t reused() const @safe pure nothrow @nogc => sumOf!"reused";
    /// ditto
    size_t executed() const @safe pure nothrow @nogc => sumOf!"executed";

    private size_t sumOf(string field)() const @safe pure nothrow @nogc
    {
        size_t n;
        foreach (ref k; kinds)
            n += __traits(getMember, k, field);
        return n;
    }
}

/**
Takes each kind's executed and reused counts from the driver's (`RunStats`,
by its kind names), which knows what the events cannot: an action that
failed before its process started executed nothing, and a result its digest
record served (BGS5) may be made later all the same.
*/
void reconcile(ref RunSummary s, const ref RunStats stats) @safe pure nothrow
{
    foreach (ref k; s.kinds)
    {
        k.executed = 0;
        k.reused = 0;
    }
    foreach (kind, n; stats.executed)
        s.kinds[classOfKind(kind)].executed += n;
    foreach (kind, n; stats.reused)
        s.kinds[classOfKind(kind)].reused += n;
    s.kinds[ActionClass.compile].cutOff = stats.cutOff.length;
}

// The class of a `RunStats` kind name (`compile`, …; `action` for others).
private ActionClass classOfKind(scope const(char)[] kind) @safe pure nothrow @nogc
{
    foreach (i, name; classNames[0 .. $ - 1])
        if (kind == name)
            return cast(ActionClass) i;
    return ActionClass.other;
}

/**
Gathers what a $(LREF RunSummary) needs from a run's events (task-DAG
TDO11): a `Transcript` the run's reporter hands every event to first. Its
`finish` keeps what it needs of the graph, which lives only while the run
does, and lets go of it; $(LREF RunObserver.summarize) then makes the summary,
with the driver's `RunStats` when it has them.
*/
final class RunObserver : Transcript
{
    /// The tasks the summary lists the slowest of.
    enum slowestShown = 5;

    ///
    this(const(TaskGraph)* graph, string delegate(TaskIndex) @safe nameOf = null) @safe
    {
        this.graph = graph;
        this.nameOf = nameOf;
        tasks = new Task[graph.nodes.length];
    }

    /// Whether the run's events ended: the run finished (`RunFinished`) and
    /// `finish` ran. Only then does the observer hold the whole run.
    bool complete() const @safe pure nothrow @nogc => done_ && ended;

    override void onEvent(const ref TaskEvent e) @safe
    {
        if (!began)
        {
            began = true;
            firstAt = e.at;
        }
        lastAt = e.at;
        e.payload.match!(
            // TDM7: a task that looks up first runs once it is charged.
            (const TaskStarted s) {
                if (!(*graph)[s.task].resources.lookupFirst)
                    tasks[s.task.value].ran = true;
            },
            (const TaskCharged c) { tasks[c.task.value].ran = true; },
            (const TaskReused r) { tasks[r.task.value].reused = true; },
            (const TaskFresh r) { tasks[r.task.value].reused = true; },
            (const TaskFinished f) {
                auto t = &tasks[f.task.value];
                t.finished = e.at;
                t.elapsed = f.elapsed;
                t.outcome = kindOf(f.outcome);
                t.unneeded = f.outcome.match!((const Blocked b) => b.reason == BlockReason.conditionUnmet,
                    (const _) => false);
                t.done = true;
            },
            (const AdmissionState s) { admitted(s, e.at); },
            (const RunFinished _) { ended = true; },
            (_) {},
        );
    }

    override void finish() @safe
    {
        if (graph is null)
            return;
        // The graph is the run's, gone once it returns.
        scope (exit)
        {
            graph = null;
            nameOf = null;
        }
        if (admissionBegan)
        {
            account(lastAt);
            gathered.admitting = lastAt - admissionFirst;
        }
        order = graph.topologicalOrder.dup;
        foreach (i, ref t; tasks)
        {
            const index = TaskIndex(cast(uint) i);
            const node = &(*graph)[index];
            t.id = node.id.text;
            t.name = nameOf !is null ? nameOf(index) : t.id;
            t.cls = classOf(t.id);
            t.provisional = node.failurePolicy == FailurePolicy.provisional;
            foreach (ref edge; graph.incoming(index))
                t.prerequisites ~= edge.prerequisite.value;
        }
        done_ = true;
    }

    /**
    The run's summary, from its events, and from `stats` when given: then
    the driver's executed and reused counts, the tasks it executed, and its
    own timing of each action (`wallTimes`, `startedAt`), which leaves out
    the lookup and publication the events' times include.
    */
    RunSummary summarize(const(RunStats)* stats = null) @safe
    {
        RunSummary s = gathered;
        bool[string] ranByDriver;
        if (stats !is null)
            foreach (id; stats.executedTasks)
                ranByDriver[id] = true;
        bool executed(ref const Task t) => stats !is null ? (t.id in ranByDriver) !is null : ranByEvents(t);
        Duration took(ref const Task t)
        {
            if (!executed(t))
                return Duration.zero;
            if (stats !is null)
                if (auto w = t.id in stats.wallTimes)
                    return *w;
            // Without the driver's time, the events' only when they show the
            // action ran: a result its digest record served (BGS5) and made
            // later has only its lookup's span here.
            return t.ran && !t.reused ? t.elapsed : Duration.zero;
        }
        MonoTime from(ref const Task t)
        {
            if (stats !is null)
                if (auto b = t.id in stats.startedAt)
                    return *b;
            return t.finished - t.elapsed;
        }

        tally(s, &executed, &took, &from);
        critical(s, &took);
        slowest(s, &executed, &took);
        if (stats !is null)
            reconcile(s, *stats);
        return s;
    }

private:
    struct Task
    {
        MonoTime finished;
        Duration elapsed;
        OutcomeKind outcome;
        bool ran, reused, done, unneeded, provisional;
        ActionClass cls;
        string id, name;
        uint[] prerequisites;
    }

    const(TaskGraph)* graph;
    string delegate(TaskIndex) @safe nameOf;
    Task[] tasks;
    TaskIndex[] order; // topological, kept past the graph
    RunSummary gathered; // the admission's part
    bool began, admissionBegan, done_, ended;
    MonoTime firstAt, lastAt, admissionFirst, admissionAt;
    WaitReason waiting;

    // Without the driver's word: a task that started, was not reused, and
    // ended having run: succeeded, failed, degraded, or cancelled while it ran.
    static bool ranByEvents(ref const Task t) @safe pure nothrow @nogc
        => t.ran && !t.reused && t.done
        && (t.outcome == OutcomeKind.succeeded || t.outcome == OutcomeKind.failed
            || t.outcome == OutcomeKind.degraded || t.outcome == OutcomeKind.cancelled);

    void admitted(const AdmissionState s, MonoTime at) @safe
    {
        if (!admissionBegan)
        {
            admissionBegan = true;
            admissionFirst = at;
            admissionAt = at;
        }
        account(at);
        waiting = s.ready ? s.headWaits : WaitReason.none;
        gathered.capacity = s.capacity;
        gathered.threadBudget = s.threadBudget;
        gathered.memoryBudget = s.memoryBudget;
        gathered.memoryCap = s.memoryCap;
        if (s.tokensUsed > gathered.tokensPeak)
            gathered.tokensPeak = s.tokensUsed;
        if (s.threadsUsed > gathered.threadsPeak)
            gathered.threadsPeak = s.threadsUsed;
        if (s.memoryUsed > gathered.memoryChargedPeak)
            gathered.memoryChargedPeak = s.memoryUsed;
    }

    // The interval since the last admission state counts for its reason.
    void account(MonoTime at) @safe
    {
        if (at > admissionAt)
            gathered.waited[waiting] += at - admissionAt;
        admissionAt = at;
    }

    void tally(ref RunSummary s, scope bool delegate(ref const Task) @safe executed,
        scope Duration delegate(ref const Task) @safe took, scope MonoTime delegate(ref const Task) @safe from) @safe
    {
        import std.algorithm.sorting : sort;

        static struct Span
        {
            MonoTime from, to;
        }
        Span[][ActionClass.max + 1] spans;
        foreach (ref t; tasks)
        {
            auto k = &s.kinds[t.cls];
            ++k.planned;
            // Each task once, by identity, so the tasks no kind counts are
            // exactly the rest (`notRun`).
            if (executed(t))
            {
                ++k.executed;
                if (t.outcome == OutcomeKind.failed)
                    ++(t.provisional ? k.fellBack : k.failed);
                const d = took(t);
                k.work += d;
                if (d > Duration.zero)
                    spans[t.cls] ~= Span(from(t), from(t) + d);
            }
            else if (t.reused && t.done)
                ++k.reused;
            else if (t.unneeded)
                ++k.unneeded;
            else
                ++k.notRun;
        }
        foreach (c, ref list; spans)
        {
            list.sort!((a, b) => a.from < b.from);
            Duration busy;
            MonoTime start, end;
            bool open;
            foreach (sp; list)
            {
                if (open && sp.from <= end)
                {
                    if (sp.to > end)
                        end = sp.to;
                    continue;
                }
                if (open)
                    busy += end - start;
                start = sp.from;
                end = sp.to;
                open = true;
            }
            if (open)
                busy += end - start;
            s.kinds[c].busy = busy;
        }
    }

    // The longest chain through the graph, each task weighing the time it
    // executed for: what no admission policy could shorten. A reused task
    // weighs nothing, so a warm run's chain is only what it ran.
    void critical(ref RunSummary s, scope Duration delegate(ref const Task) @safe took) @safe
    {
        const n = tasks.length;
        auto finish = new Duration[n];
        auto via = new int[n];
        size_t last;
        bool any;
        foreach (index; order)
        {
            const i = index.value;
            Duration start;
            via[i] = -1;
            foreach (p; tasks[i].prerequisites)
                if (finish[p] > start)
                {
                    start = finish[p];
                    via[i] = cast(int) p;
                }
            finish[i] = start + took(tasks[i]);
            if (!any || finish[i] > finish[last])
            {
                last = i;
                any = true;
            }
        }
        if (!any || finish[last] == Duration.zero)
            return;
        s.criticalPath = finish[last];
        TimedTask[] chain;
        for (int at = cast(int) last; at >= 0; at = via[at])
            if (took(tasks[at]) > Duration.zero)
                chain = TimedTask(tasks[at].name, took(tasks[at]), tasks[at].id) ~ chain;
        s.criticalTasks = chain;
    }

    void slowest(ref RunSummary s, scope bool delegate(ref const Task) @safe executed,
        scope Duration delegate(ref const Task) @safe took) @safe
    {
        import std.algorithm.sorting : sort;

        size_t[] ran;
        Duration[] times;
        times.length = tasks.length;
        foreach (i, ref t; tasks)
            if (executed(t))
            {
                ran ~= i;
                times[i] = took(t);
            }
        ran.sort!((a, b) => times[a] > times[b] || times[a] == times[b] && a < b);
        foreach (i; ran[0 .. ran.length < slowestShown ? ran.length : slowestShown])
            s.slowest ~= TimedTask(tasks[i].name, times[i], tasks[i].id);
    }
}

/// A run's events, from a fake executor, gathered: what ran, what was
/// reused, the chain, the waits.
@("run_report.RunObserver.fromEvents")
@system unittest
{
    import core.time : msecs;
    import sparkles.build_primitives.task.executor : ExecutorOptions;
    import std.array : split;
    import sparkles.build_primitives.task.action : InertAction, TaskAction;
    import sparkles.build_primitives.task.testing : graphOf, runFake, Script;

    static TaskId tid(string id) => taskId(id.split(":")).value;
    static TaskNode node(string id, uint weight = 1)
        => TaskNode(tid(id), TaskKind.build, id, PresentationKey(0, id), ResourceClaim(weight),
            TaskAction(InertAction(id)));
    // `b` after `a`; `c` alone, too heavy to start beside `a`.
    const g = graphOf([node("compile:a:x:ldc:1", 2), node("link:b:x:ldc:1"), node("compile:c:x:ldc:1", 2)],
        [TaskEdge(tid("compile:a:x:ldc:1"), tid("link:b:x:ldc:1"), EdgeCondition.onSuccess,
            EdgeReason.packageDependency)]);
    auto run = runFake(g, ["compile:a:x:ldc:1": Script(20.msecs), "link:b:x:ldc:1": Script(10.msecs),
        "compile:c:x:ldc:1": Script(5.msecs)], ExecutorOptions(capacity: 2));
    auto o = new RunObserver(&g);
    foreach (ref e; run.events)
        o.onEvent(e);
    o.finish();
    const s = o.summarize();
    assert(s.kinds[ActionClass.compile].planned == 2 && s.kinds[ActionClass.compile].executed == 2);
    assert(s.kinds[ActionClass.link].executed == 1 && s.executed == 3 && s.reused == 0);
    assert(s.criticalTasks.length == 2 && s.criticalTasks[0].name == "compile:a:x:ldc:1"
        && s.criticalTasks[1].name == "link:b:x:ldc:1", s.criticalTasks.text);
    assert(s.criticalPath >= 30.msecs, s.criticalPath.text);
    assert(s.slowest[0].name == "compile:a:x:ldc:1");
    assert(s.waited[WaitReason.tokens] > Duration.zero, "c waited for a's tokens");
    assert(s.tokensPeak == 2 && s.capacity == 2);
    assert(s.kinds[ActionClass.compile].busy >= 25.msecs);
}

/// The executor's own admission states carry a budget that follows the
/// host's memory under its cap (TDM18): the summary keeps the cap and its
/// memory line shows it beside the budget.
@("run_report.RunObserver.capFromTheExecutor")
@system unittest
{
    import core.time : msecs;
    import std.algorithm.searching : canFind;
    import sparkles.base.buffer : Buffer;
    import sparkles.build_primitives.task.executor : AdmissionGate, ExecutorOptions;
    import sparkles.build_primitives.task.testing : graphOf, runFake, Script, tnode;

    auto nodes = [tnode("a"), tnode("b")];
    foreach (ref n; nodes)
        n.resources.memoryBytes = 4 << 20;
    const g = graphOf(nodes, null);
    // The host has room for one node only: the budget is 4 MiB, under a cap
    // of 10 MiB.
    AdmissionGate tight()
    {
        AdmissionGate gate;
        gate.headroom = 4 << 20;
        return gate;
    }
    auto run = runFake(g, ["a": Script(5.msecs), "b": Script(5.msecs)],
        ExecutorOptions(capacity: 8, memoryBudget: 10 << 20, gate: &tight, holdBound: 4.msecs));
    auto o = new RunObserver(&g);
    foreach (ref e; run.events)
        o.onEvent(e);
    o.finish();
    const s = o.summarize();
    assert(s.memoryCap == 10 << 20, s.memoryCap.text);
    assert(s.memoryBudget == 4 << 20, s.memoryBudget.text);
    Buffer!(char, 256) b;
    writeMemory(b, s);
    assert(b[] == "scope peak not measured · tasks charged 4.0MiB at most · budget 4.0MiB (cap 10.0MiB)", b[]);
    assert(o.complete);

    // A stream that stops before the run finished is no whole run.
    auto cut = new RunObserver(&g);
    foreach (ref e; run.events[0 .. $ / 2])
        cut.onEvent(e);
    cut.finish();
    assert(!cut.complete, "no summary of a run whose events did not end");
}

// ── JSON ────────────────────────────────────────────────────────────────────

/// `s` as the JSON document a run keeps beside its records (`summary.json`):
/// durations in seconds, sizes in bytes.
string summaryJson(const ref RunSummary s) @safe
{
    import std.json : JSONValue;

    static double secs(Duration d) @safe pure nothrow @nogc => double(d.total!"usecs") / 1e6;
    static JSONValue timed(const TimedTask[] ts) @safe
    {
        JSONValue[] a;
        foreach (t; ts)
            a ~= JSONValue(["name": JSONValue(t.name), "id": JSONValue(t.id), "seconds": JSONValue(secs(t.took))]);
        return JSONValue(a);
    }

    JSONValue j = JSONValue.emptyObject;
    j["format"] = RunSummary.format;
    const p = s.phases;
    j["phases"] = JSONValue(["startup": secs(p.startup), "toolchain": secs(p.toolchain),
        "planning": secs(p.planning), "preparing": secs(p.preparing), "execution": secs(p.execution),
        "store": secs(p.store), "coverage": secs(p.coverage), "records": secs(p.records), "other": secs(p.other),
        "total": secs(p.total)]);
    j["planReused"] = p.planReused;
    j["exitCode"] = s.exitCode;
    JSONValue kinds = JSONValue.emptyObject;
    foreach (c, ref k; s.kinds)
        kinds[classNames[c]] = JSONValue(["planned": JSONValue(k.planned), "reused": JSONValue(k.reused),
            "executed": JSONValue(k.executed), "unneeded": JSONValue(k.unneeded), "notRun": JSONValue(k.notRun),
            "failed": JSONValue(k.failed), "fellBack": JSONValue(k.fellBack), "busy": JSONValue(secs(k.busy)),
            "work": JSONValue(secs(k.work))]);
    j["kinds"] = kinds;
    j["criticalPath"] = JSONValue(["seconds": JSONValue(secs(s.criticalPath)), "tasks": timed(s.criticalTasks)]);
    j["slowest"] = timed(s.slowest);
    JSONValue waits = JSONValue.emptyObject;
    foreach (r; [WaitReason.tokens, WaitReason.threads, WaitReason.memory, WaitReason.alone, WaitReason.key,
            WaitReason.gate])
        waits[waitName(r)] = secs(s.waited[r]);
    j["admission"] = JSONValue(["seconds": JSONValue(secs(s.admitting)), "waited": waits,
        "capacity": JSONValue(s.capacity), "tokensPeak": JSONValue(s.tokensPeak),
        "threadBudget": JSONValue(s.threadBudget), "threadsPeak": JSONValue(s.threadsPeak)]);
    // A peak not measured is null, not zero.
    j["memory"] = JSONValue(["budget": JSONValue(s.memoryBudget), "chargedPeak": JSONValue(s.memoryChargedPeak),
        "measuredPeak": s.memoryMeasuredPeak ? JSONValue(s.memoryMeasuredPeak) : JSONValue(null)]);
    j["memory"]["cap"] = s.memoryCap ? JSONValue(s.memoryCap) : JSONValue(null);
    JSONValue[] disks;
    foreach (d; s.disks)
        disks ~= JSONValue(["name": JSONValue(d.name), "size": JSONValue(d.size),
            "freeBefore": JSONValue(d.freeBefore),
            "freeAfter": d.measuredAfter ? JSONValue(d.freeAfter) : JSONValue(null)]);
    j["disks"] = JSONValue(disks);
    return j.toPrettyString;
}

///
@("run_report.summaryJson")
@safe unittest
{
    import core.time : seconds;
    import std.json : parseJSON;
    import std.math : isClose;

    RunSummary s;
    s.phases = Phases(startup: 50.msecs, planning: 2.seconds, planReused: true, total: 3.seconds);
    s.kinds[ActionClass.compile] = KindTally(planned: 3, reused: 2, executed: 1, busy: 1.seconds);
    s.waited[WaitReason.memory] = 500.msecs;
    s.disks = [DiskChange("/home", 100, 60, 50, true), DiskChange("/tmp", 10, 5)];
    const j = parseJSON(summaryJson(s));
    assert(j["format"].integer == RunSummary.format);
    assert(isClose(j["phases"]["other"].floating, 0.95) && j["planReused"].boolean);
    assert(j["kinds"]["compile"]["reused"].integer == 2 && isClose(j["kinds"]["compile"]["busy"].floating, 1.0));
    assert(isClose(j["admission"]["waited"]["memory"].floating, 0.5));
    assert(j["disks"][0]["freeAfter"].integer == 50 && j["disks"][1]["freeAfter"].isNull);
    assert(j["memory"]["measuredPeak"].isNull, "a peak not measured is null");
}

/// Why a task waited, as the JSON and the lines name it.
string waitName(WaitReason r) @safe pure nothrow @nogc
{
    final switch (r)
    {
        case WaitReason.none: return "none";
        case WaitReason.tokens: return "tokens";
        case WaitReason.threads: return "threads";
        case WaitReason.memory: return "memory";
        case WaitReason.alone: return "alone";
        case WaitReason.key: return "key";
        case WaitReason.gate: return "gate";
    }
}

// ── Lines ───────────────────────────────────────────────────────────────────

/// A run's time as the status lines write theirs: one decimal, in ms below a
/// second, then s, m, h (`423.0ms`, `8.9s`, `2.6m`).
void writeTime(W)(ref W w, Duration d)
{
    import core.time : minutes, seconds, usecs;

    if (d < 999_950.usecs)
        writeDuration!"msecs"(w, d, 1);
    else if (d < 59_950.msecs)
        writeDuration!"seconds"(w, d, 1);
    else if (d < 59.minutes + 57.seconds)
        writeDuration!"minutes"(w, d, 1);
    else
        writeDuration!"hours"(w, d, 1);
}

/**
The upfront line's details (CIC29): the actions planned, every kind
together and by kind, and whether the plan was the one kept for the
request.
*/
void writePlanned(W)(ref W w, const size_t[ActionClass.max + 1] planned, bool reused)
{
    import std.range.primitives : put;

    size_t all;
    foreach (n; planned)
        all += n;
    if (!all)
    {
        put(w, "no actions");
        return;
    }
    writeInteger(w, all);
    put(w, all == 1 ? " action" : " actions");
    put(w, reused ? " (the plan reused): " : " (planned afresh): ");
    bool first = true;
    foreach (c, n; planned)
    {
        if (!n)
            continue;
        if (!first)
            put(w, ", ");
        first = false;
        writeInteger(w, n);
        put(w, ' ');
        put(w, classNames[c]);
    }
    put(w, "; the store decides what is reused as each runs");
}

///
@("run_report.writePlanned")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    const size_t[ActionClass.max + 1] n = [188, 103, 85, 30, 85, 0];
    checkWriter!((ref b) => writePlanned(b, n, true))(
        "491 actions (the plan reused): 188 compile, 103 archive, 85 link, 30 generate, 85 test; "
        ~ "the store decides what is reused as each runs");
    const size_t[ActionClass.max + 1] none;
    checkWriter!((ref b) => writePlanned(b, none, false))("no actions");
}

/// The end-of-run lines, each a verb and its details: `put(verb, text)` is
/// called once a line, in order.
void writeSummaryLines(const ref RunSummary s, scope void delegate(string verb, scope const(char)[] text) @safe put)
    @safe
{
    import sparkles.base.buffer : Buffer;

    alias B = Buffer!(char, 1024);
    {
        B b;
        writePhases(b, s.phases);
        put("Phases", b[]);
    }
    {
        B b;
        writeActions(b, s);
        put("Actions", b[]);
    }
    {
        B b;
        writeBusy(b, s);
        put("Busy", b[]);
    }
    if (s.criticalPath > Duration.zero)
    {
        B b;
        writeCritical(b, s);
        put("Critical", b[]);
    }
    if (s.slowest.length)
    {
        B b;
        writeSlowest(b, s);
        put("Slowest", b[]);
    }
    if (s.admitting > Duration.zero)
    {
        B b;
        writeWaits(b, s);
        put("Waited", b[]);
    }
    foreach (ref d; s.disks)
    {
        B b;
        writeDisk(b, d);
        put("Disk", b[]);
    }
    if (s.memoryBudget || s.memoryCap || s.memoryMeasuredPeak || s.memoryChargedPeak)
    {
        B b;
        writeMemory(b, s);
        put("Memory", b[]);
    }
}

/// The phases, one after another, and what they leave of the total.
void writePhases(W)(ref W w, const ref Phases p)
{
    import std.range.primitives : put;

    void phase(string name, Duration d)
    {
        put(w, name);
        put(w, ' ');
        writeTime(w, d);
        put(w, " · ");
    }
    phase("startup", p.startup);
    phase("toolchain", p.toolchain);
    put(w, "plan ");
    writeTime(w, p.planning);
    put(w, p.planReused ? " (reused) · " : " (fresh) · ");
    phase("prepare", p.preparing);
    phase("run", p.execution);
    phase("store", p.store);
    phase("coverage", p.coverage);
    phase("records", p.records);
    phase("other", p.other);
    put(w, "total ");
    writeTime(w, p.total);
}

///
@("run_report.writePhases")
@safe pure nothrow @nogc unittest
{
    import core.time : seconds;
    import sparkles.base.buffer : checkWriter;

    const p = Phases(startup: 45.msecs, toolchain: 150.msecs, planning: 160.msecs, planReused: true,
        preparing: 20.msecs, execution: 1200.msecs, store: 50.msecs, records: 10.msecs, total: 1700.msecs);
    checkWriter!((ref b) => writePhases(b, p))("startup 45.0ms · toolchain 150.0ms · plan 160.0ms (reused) · "
        ~ "prepare 20.0ms · run 1.2s · store 50.0ms · coverage 0.0ms · records 10.0ms · other 65.0ms · total 1.7s");
}

/// Each kind that planned anything: how many ran (and failed, or fell back
/// to their plain retry), how many were reused, how many were not needed (a
/// fallback whose attempt succeeded), and how many did none of these.
void writeActions(W)(ref W w, const ref RunSummary s)
{
    import std.range.primitives : put;

    void count(size_t n, string what)
    {
        put(w, ", ");
        writeInteger(w, n);
        put(w, what);
    }
    bool first = true;
    foreach (c, ref k; s.kinds)
    {
        if (!k.planned)
            continue;
        if (!first)
            put(w, " · ");
        first = false;
        put(w, classNames[c]);
        put(w, ' ');
        writeInteger(w, k.executed);
        put(w, " ran");
        if (k.failed || k.fellBack)
        {
            put(w, " (");
            if (k.failed)
            {
                writeInteger(w, k.failed);
                put(w, " failed");
            }
            if (k.failed && k.fellBack)
                put(w, ", ");
            if (k.fellBack)
            {
                writeInteger(w, k.fellBack);
                put(w, " fell back");
            }
            put(w, ')');
        }
        count(k.reused, " reused");
        if (k.cutOff)
        {
            put(w, " (");
            writeInteger(w, k.cutOff);
            put(w, " through unread bodies)");
        }
        if (k.unneeded)
            count(k.unneeded, " unneeded");
        if (k.notRun)
            count(k.notRun, " not run");
    }
    if (first)
        put(w, "none planned");
}

///
@("run_report.writeActions")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    RunSummary s;
    checkWriter!((ref b) => writeActions(b, s))("none planned");
    s.kinds[ActionClass.compile] = KindTally(planned: 290, reused: 100, executed: 188, unneeded: 1, failed: 1,
        fellBack: 2, notRun: 1);
    s.kinds[ActionClass.test] = KindTally(planned: 170, executed: 85, unneeded: 85);
    s.kinds[ActionClass.link] = KindTally(planned: 1, reused: 1, executed: 1);
    checkWriter!((ref b) => writeActions(b, s))("compile 188 ran (1 failed, 2 fell back), 100 reused, 1 unneeded, "
        ~ "1 not run · link 1 ran, 1 reused · test 85 ran, 0 reused, 85 unneeded");
    s.kinds[ActionClass.compile] = KindTally(planned: 3, reused: 2, executed: 1, cutOff: 2);
    s.kinds[ActionClass.test] = KindTally.init;
    s.kinds[ActionClass.link] = KindTally.init;
    checkWriter!((ref b) => writeActions(b, s))("compile 1 ran, 2 reused (2 through unread bodies)");
}

/// How long any task of each kind ran, and the time they ran for together.
void writeBusy(W)(ref W w, const ref RunSummary s)
{
    import std.range.primitives : put;

    bool first = true;
    foreach (c, ref k; s.kinds)
    {
        if (!k.executed)
            continue;
        if (!first)
            put(w, " · ");
        first = false;
        put(w, classNames[c]);
        put(w, ' ');
        writeTime(w, k.busy);
        put(w, " (");
        writeTime(w, k.work);
        put(w, " of work)");
    }
    if (first)
        put(w, "nothing ran");
}

///
@("run_report.writeBusy")
@safe pure nothrow @nogc unittest
{
    import core.time : seconds;
    import sparkles.base.buffer : checkWriter;

    RunSummary s;
    checkWriter!((ref b) => writeBusy(b, s))("nothing ran");
    s.kinds[ActionClass.compile] = KindTally(planned: 2, executed: 2, busy: 61.seconds, work: 1076.seconds);
    s.kinds[ActionClass.link] = KindTally(planned: 1, executed: 1, busy: 3.seconds, work: 3.seconds);
    checkWriter!((ref b) => writeBusy(b, s))("compile 1.0m (17.9m of work) · link 3.0s (3.0s of work)");
}

/// The critical path: its length, its tasks, and past five, the longest
/// four (ties to the earlier) in the chain's order, the rest counted.
void writeCritical(W)(ref W w, const ref RunSummary s)
{
    import std.range.primitives : put;

    enum shown = 4;
    const tasks = s.criticalTasks;
    writeTime(w, s.criticalPath);
    put(w, " over ");
    writeInteger(w, tasks.length);
    put(w, tasks.length == 1 ? " task: " : " tasks: ");
    // Whether task `i` is among the `shown` longest: fewer than `shown`
    // others are longer, or as long and earlier.
    bool kept(size_t i)
    {
        if (tasks.length <= shown + 1)
            return true;
        size_t ahead;
        foreach (j, ref t; tasks)
            if (t.took > tasks[i].took || t.took == tasks[i].took && j < i)
                ++ahead;
        return ahead < shown;
    }
    size_t written, skipped;
    void separate()
    {
        if (written++)
            put(w, " → ");
    }
    void flush()
    {
        if (!skipped)
            return;
        separate();
        put(w, "(");
        writeInteger(w, skipped);
        put(w, " more)");
        skipped = 0;
    }
    foreach (i, ref t; tasks)
    {
        if (!kept(i))
        {
            ++skipped;
            continue;
        }
        flush();
        separate();
        put(w, t.name);
        put(w, ' ');
        writeTime(w, t.took);
    }
    flush();
}

///
@("run_report.writeCritical")
@safe pure nothrow @nogc unittest
{
    import core.time : seconds;
    import sparkles.base.buffer : checkWriter;

    static immutable TimedTask[3] short_ = [TimedTask("compile a", 14.seconds), TimedTask("link b", 600.msecs),
        TimedTask("test b", 40.seconds)];
    RunSummary s;
    s.criticalPath = 54_600.msecs;
    s.criticalTasks = short_[];
    checkWriter!((ref b) => writeCritical(b, s))("54.6s over 3 tasks: compile a 14.0s → link b 600.0ms → test b 40.0s");

    static immutable TimedTask[7] long_ = [TimedTask("a", 10.seconds), TimedTask("b", 1.seconds),
        TimedTask("c", 9.seconds), TimedTask("d", 1.seconds), TimedTask("e", 1.seconds), TimedTask("f", 8.seconds),
        TimedTask("g", 7.seconds)];
    s.criticalPath = 37.seconds;
    s.criticalTasks = long_[];
    checkWriter!((ref b) => writeCritical(b, s))(
        "37.0s over 7 tasks: a 10.0s → (1 more) → c 9.0s → (2 more) → f 8.0s → g 7.0s");

    // Ties at the threshold never crowd out a longer task later in the chain.
    static immutable TimedTask[6] ties = [TimedTask("a", 3.seconds), TimedTask("b", 3.seconds),
        TimedTask("c", 3.seconds), TimedTask("d", 3.seconds), TimedTask("e", 40.seconds), TimedTask("f", 20.seconds)];
    s.criticalPath = 72.seconds;
    s.criticalTasks = ties[];
    checkWriter!((ref b) => writeCritical(b, s))("1.2m over 6 tasks: a 3.0s → b 3.0s → (2 more) → e 40.0s → f 20.0s");
}

/// The slowest tasks that ran, slowest first.
void writeSlowest(W)(ref W w, const ref RunSummary s)
{
    import std.range.primitives : put;

    foreach (i, ref t; s.slowest)
    {
        if (i)
            put(w, " · ");
        put(w, t.name);
        put(w, ' ');
        writeTime(w, t.took);
    }
}

///
@("run_report.writeSlowest")
@safe pure nothrow @nogc unittest
{
    import core.time : seconds;
    import sparkles.base.buffer : checkWriter;

    static immutable TimedTask[2] ts = [TimedTask("test wired [parallel]", 59_300.msecs),
        TimedTask("test font [parallel]", 44_500.msecs)];
    RunSummary s;
    s.slowest = ts[];
    checkWriter!((ref b) => writeSlowest(b, s))("test wired [parallel] 59.3s · test font [parallel] 44.5s");
}

/// How long the first ready task waited, of the run's admission, and the
/// share each reason took, largest first; reasons under 1 % left out.
void writeWaits(W)(ref W w, const ref RunSummary s)
{
    import std.range.primitives : put;

    Duration all;
    foreach (r, d; s.waited)
        if (r != WaitReason.none)
            all += d;
    writeTime(w, all);
    put(w, " of ");
    writeTime(w, s.admitting);
    const of = s.admitting.total!"hnsecs";
    if (all == Duration.zero || of <= 0)
    {
        put(w, ": nothing waited");
        return;
    }
    bool[WaitReason.max + 1] done;
    done[WaitReason.none] = true;
    bool first = true;
    foreach (_; 0 .. WaitReason.max)
    {
        size_t best;
        bool found;
        foreach (r, d; s.waited)
            if (!done[r] && (!found || d > s.waited[best]))
            {
                best = r;
                found = true;
            }
        if (!found)
            break;
        done[best] = true;
        const share = s.waited[best].total!"hnsecs" * 100 / of;
        if (share < 1)
            continue;
        put(w, first ? ": " : " · ");
        first = false;
        put(w, waitName(cast(WaitReason) best));
        put(w, ' ');
        writeInteger(w, share);
        put(w, '%');
    }
    if (first)
        put(w, ": under 1% each");
}

///
@("run_report.writeWaits")
@safe pure nothrow @nogc unittest
{
    import core.time : seconds;
    import sparkles.base.buffer : checkWriter;

    RunSummary s;
    s.admitting = 100.seconds;
    checkWriter!((ref b) => writeWaits(b, s))("0.0ms of 1.7m: nothing waited");
    s.waited[WaitReason.memory] = 45.seconds;
    s.waited[WaitReason.tokens] = 30.seconds;
    s.waited[WaitReason.gate] = 100.msecs;
    s.waited[WaitReason.none] = 20.seconds;
    checkWriter!((ref b) => writeWaits(b, s))("1.3m of 1.7m: memory 45% · tokens 30%");
    RunSummary brief;
    brief.admitting = 100.seconds;
    brief.waited[WaitReason.key] = 200.msecs;
    checkWriter!((ref b) => writeWaits(b, brief))("200.0ms of 1.7m: under 1% each");
}

/// A file system's free space before and after, and the change.
void writeDisk(W)(ref W w, const ref DiskChange d)
{
    import std.range.primitives : put;

    put(w, d.name);
    put(w, ' ');
    writeBytes(w, d.freeBefore);
    if (!d.measuredAfter)
    {
        put(w, " free at the start; unknown at the end");
        return;
    }
    put(w, " → ");
    writeBytes(w, d.freeAfter);
    put(w, " free (");
    if (d.freeAfter < d.freeBefore)
    {
        put(w, "−");
        writeBytes(w, d.freeBefore - d.freeAfter);
    }
    else
    {
        put(w, "+");
        writeBytes(w, d.freeAfter - d.freeBefore);
    }
    put(w, ')');
}

///
@("run_report.writeDisk")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    enum ulong gib = 1UL << 30;
    const d = DiskChange("/home", 1000 * gib, 210 * gib, 205 * gib, true);
    checkWriter!((ref b) => writeDisk(b, d))("/home 210.0GiB → 205.0GiB free (−5.0GiB)");
    const grew = DiskChange("/tmp", 10 * gib, 1 * gib, 2 * gib, true);
    checkWriter!((ref b) => writeDisk(b, grew))("/tmp 1.0GiB → 2.0GiB free (+1.0GiB)");
    const unread = DiskChange("/run", 10 * gib, 1 * gib);
    checkWriter!((ref b) => writeDisk(b, unread))("/run 1.0GiB free at the start; unknown at the end");
}

/// The run scope's measured peak (`ci` and every process it ran), the most
/// the running tasks were charged at once (TDM18), and the budget they were
/// admitted against.
void writeMemory(W)(ref W w, const ref RunSummary s)
{
    import std.range.primitives : put;

    put(w, "scope peak ");
    if (s.memoryMeasuredPeak)
        writeBytes(w, s.memoryMeasuredPeak);
    else
        put(w, "not measured");
    put(w, " · tasks charged ");
    writeBytes(w, s.memoryChargedPeak);
    put(w, " at most · budget ");
    if (s.memoryBudget || s.memoryCap)
        writeBytes(w, s.memoryBudget);
    else
        put(w, "none");
    if (s.memoryCap && s.memoryCap != s.memoryBudget)
    {
        put(w, " (cap ");
        writeBytes(w, s.memoryCap);
        put(w, ')');
    }
}

///
@("run_report.writeMemory")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    enum ulong gib = 1UL << 30;
    RunSummary s;
    s.memoryMeasuredPeak = 14 * gib;
    s.memoryChargedPeak = 30 * gib;
    s.memoryBudget = 49 * gib;
    checkWriter!((ref b) => writeMemory(b, s))("scope peak 14.0GiB · tasks charged 30.0GiB at most · budget 49.0GiB");
    s.memoryMeasuredPeak = 0;
    s.memoryBudget = 0;
    checkWriter!((ref b) => writeMemory(b, s))("scope peak not measured · tasks charged 30.0GiB at most · budget none");
    s.memoryBudget = 9 * gib;
    s.memoryCap = 23 * gib;
    checkWriter!((ref b) => writeMemory(b, s))(
        "scope peak not measured · tasks charged 30.0GiB at most · budget 9.0GiB (cap 23.0GiB)");
}

/**
How long ago this process started: its start in `/proc/self/stat`, which an
`exec` keeps, so a `ci` re-executed in its scope (CIC22) counts from the
first. Read once, as planning begins, so a later suspend of the host (which
its boot-time clock counts) is not charged to it. Zero where it cannot be
read.
*/
Duration processAge() @trusted
{
    version (linux)
    {
        import core.sys.linux.time : CLOCK_BOOTTIME;
        import core.sys.posix.time : clock_gettime, timespec;
        import core.sys.posix.unistd : sysconf, _SC_CLK_TCK;
        import core.time : nsecs;
        import std.array : split;
        import std.file : readText;
        import std.string : lastIndexOf;

        try
        {
            const stat = readText("/proc/self/stat");
            // The fields after the command's name, which may hold spaces:
            // `starttime` is the 22nd field, the 20th after it.
            const at = stat.lastIndexOf(')');
            if (at < 0 || at + 2 > stat.length)
                return Duration.zero;
            const fields = stat[at + 2 .. $].split(' ');
            if (fields.length < 20)
                return Duration.zero;
            const ticks = fields[19].to!ulong;
            const hz = sysconf(_SC_CLK_TCK);
            timespec now;
            if (hz <= 0 || clock_gettime(CLOCK_BOOTTIME, &now) != 0)
                return Duration.zero;
            const nowNs = cast(long) now.tv_sec * 1_000_000_000 + now.tv_nsec;
            // By quotient and remainder: `ticks * 1e9` overflows on a long uptime.
            const startNs = cast(long) ((ticks / hz) * 1_000_000_000 + (ticks % hz) * 1_000_000_000 / hz);
            return nowNs > startNs ? (nowNs - startNs).nsecs : Duration.zero;
        }
        catch (Exception)
            return Duration.zero;
    }
    else
        return Duration.zero;
}

///
@("run_report.processAge")
@safe unittest
{
    import core.time : hours;

    const age = processAge();
    version (linux)
        assert(age > Duration.zero && age < 24.hours, age.text);
}

/// A run's summary agrees with what its driver counted (`RunStats`): the
/// actions each kind executed, then, on a second run against the same store,
/// reused; the chain follows the graph's edge.
@("run_report.RunObserver.agreesWithRunStats")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, tempDir;
    import sparkles.store.seal : removeStoreTree;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : Action, ActionGraph, ActionKind, DeclaredOutput, defaultWeight;
    import sparkles.build_graph.execute : executionNodes, RunLayout, RunReporting, RunStats, runActions;
    import sparkles.build_primitives.task.action : EnvEntry, ProcessAction, TaskAction;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("run-report-", thisProcessID));
    scope (exit)
        if (exists(top))
            removeStoreTree(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    mkdirRecurse(root);
    // Two compiles, the second after the first, and a generator beside them.
    const a = taskId("compile", "r.a", "library", "ldc", "aaa").value;
    const b = taskId("compile", "r.b", "library", "ldc", "bbb").value;
    ActionGraph g;
    foreach (id; [a, b])
        g.actions ~= Action(ActionKind.compile, id, 0,
            TaskAction(ProcessAction(argv: [sh, "-c", "echo made > \"$1\"", "sh", "$OUT/" ~ id.text[8 .. 11] ~ ".o"])),
            [DeclaredOutput(id.text[8 .. 11] ~ ".o")], defaultWeight(ActionKind.compile));
    g.edges ~= TaskEdge(a, b, EdgeCondition.onSuccess, EdgeReason.packageDependency);
    RunObserver runOnce(string name, out RunStats stats)
    {
        const run = buildPath(cache, "runs", name);
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        RunObserver observer;
        RunReporting reporting;
        reporting.observer = (const(TaskGraph)* graph) {
            observer = new RunObserver(graph);
            return cast(Transcript) observer;
        };
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 2, &stats, false, null, reporting);
        assert(r.exitCode == 0, log[]);
        assert(observer !is null && observer.complete, "the run made its observer and ended it");
        return observer;
    }

    RunStats first, second;
    auto coldRun = runOnce("first", first);
    const cold = coldRun.summarize(&first);
    assert(cold.kinds[ActionClass.compile].executed == first.executed.get("compile", 0), first.summary);
    assert(cold.kinds[ActionClass.compile].executed == 2 && cold.reused == 0, first.summary);
    assert(cold.criticalTasks.length == 2 && cold.criticalTasks[0].name == a.text, cold.criticalTasks.text);
    auto warmRun = runOnce("second", second);
    const warm = warmRun.summarize(&second);
    assert(warm.kinds[ActionClass.compile].reused == second.reused.get("compile", 0), second.summary);
    assert(warm.reused == 2 && warm.executed == 0 && !warm.slowest.length, second.summary);
    assert(warm.planned == 2 && warm.kinds[ActionClass.compile].busy == Duration.zero);
    assert(warm.criticalPath == Duration.zero && !warm.criticalTasks.length, "a reused task weighs nothing");
    // The events alone count as the driver does here.
    foreach (pair; [0, 1])
    {
        const byEvents = (pair ? warmRun : coldRun).summarize();
        const byDriver = pair ? warm : cold;
        foreach (c; 0 .. ActionClass.max + 1)
            assert(byEvents.kinds[c].executed == byDriver.kinds[c].executed
                && byEvents.kinds[c].reused == byDriver.kinds[c].reused, text(byEvents.kinds, " ", byDriver.kinds));
    }
}
