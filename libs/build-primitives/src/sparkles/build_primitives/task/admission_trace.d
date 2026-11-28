/++
The admission trace ([SPEC TDM8, TDO10](../../../../../../docs/specs/build-primitives/task-dag/SPEC.md)):
a reporter that writes, beside another reporter's work, one JSON object per
line for each admission decision the executor reports (`AdmissionState`)
and each task becoming ready, starting and finishing. With the claims of
the tasks it starts, the trace says at every moment what the running tasks
hold of the tokens, the threads and the memory, and what waits first, and
why; an `admission` line's `memory` is what the charged tasks hold and the
effective budget, and its `cap` the cap that budget follows the host under
(TDM18).

Each line carries `t`, seconds since the run's first event, and `ev`, one
of `admission`, `ready`, `lookup` (a task that looks up first starts its
lookup, uncharged, TDM7), `start` (a task is charged its claim) and `finish`:

---
{"t":0.012,"ev":"start","task":"a","weight":2,"threads":2,"memory":4,"cold":0,"predicted":1.5}
{"t":0.012,"ev":"admission","ready":3,"running":2,"started":2,"tokens":[3,4],"threads":[3,8],"memory":[4,10],"cap":10,"head":"b","waits":"tokens","reserved":null}
{"t":0.020,"ev":"finish","task":"a","outcome":"succeeded","elapsed":0.008}
---
+/
module sparkles.build_primitives.task.admission_trace;

import core.time : Duration, MonoTime;
import std.format : formattedWrite;
import std.sumtype : match;

import sparkles.build_primitives.task.graph : TaskGraph;
import sparkles.build_primitives.task.model;
import sparkles.build_primitives.task.reporter : isReporter;

/**
Writes the trace line of `e` to `w`, if `e` is one the trace records,
naming tasks by their ids in `g`; `t0` is the run's first event's time.
*/
void writeTraceLine(W)(ref W w, const ref TaskGraph g, const ref TaskEvent e, MonoTime t0)
{
    import std.conv : text;

    const t = double((e.at - t0).total!"usecs") / 1e6;
    string idOf(TaskIndex i)
    {
        if (!i.valid)
            return "null";
        string s = `"`;
        foreach (c; g[i].id.text)
            s ~= c == '"' || c == '\\' ? ['\\', c] : [c];
        return s ~ `"`;
    }
    void writeStart(const ResourceClaim c, TaskIndex task)
    {
        w.formattedWrite!(`{"t":%.3f,"ev":"start","task":%s,"weight":%s,"threads":%s,"memory":%s,"cold":%s,"predicted":%.3f}`
            ~ "\n")(t, idOf(task), c.jobsWeight, c.threads ? c.threads : c.jobsWeight, c.memoryBytes, c.coldBytes,
            double(c.predictedDuration.total!"msecs") / 1e3);
    }
    e.payload.match!(
        (const AdmissionState s) {
            w.formattedWrite!(`{"t":%.3f,"ev":"admission","ready":%s,"running":%s,"started":%s,"tokens":[%s,%s],`
                ~ `"threads":[%s,%s],"memory":[%s,%s],"cap":%s,"head":%s,"waits":"%s","reserved":%s}` ~ "\n")(t, s.ready,
                s.running, s.started, s.tokensUsed, s.capacity, s.threadsUsed, s.threadBudget, s.memoryUsed,
                s.memoryBudget, s.memoryCap, idOf(s.head), text(s.headWaits), idOf(s.reserved));
        },
        (const TaskReady r) {
            w.formattedWrite!(`{"t":%.3f,"ev":"ready","task":%s}` ~ "\n")(t, idOf(r.task));
        },
        (const TaskStarted s) {
            const c = g[s.task].resources;
            // TDM7: a task that looks up first starts its lookup, uncharged;
            // its claim is traced when it is charged.
            if (c.lookupFirst)
                w.formattedWrite!(`{"t":%.3f,"ev":"lookup","task":%s}` ~ "\n")(t, idOf(s.task));
            else
                writeStart(c, s.task);
        },
        (const TaskCharged s) {
            writeStart(g[s.task].resources, s.task);
        },
        (const TaskFinished f) {
            w.formattedWrite!(`{"t":%.3f,"ev":"finish","task":%s,"outcome":"%s","elapsed":%.3f}` ~ "\n")(t,
                idOf(f.task), text(kindOf(f.outcome)), double(f.elapsed.total!"msecs") / 1e3);
        },
        (const _) {});
}

/**
A reporter that writes the admission trace to `writer` and hands every
event on to `inner` (`isReporter`).
*/
struct TracingReporter(R, W)
if (isReporter!R)
{
    R* inner;                 ///
    W* writer;                ///
    const(TaskGraph)* graph;  ///
    private MonoTime t0;
    private bool began;
    /// Why the trace stopped short: a write failed; empty when it did not.
    string failure;

    ///
    void onEvent(const ref TaskEvent e)
    {
        if (!began)
        {
            t0 = e.at;
            began = true;
        }
        // A trace that cannot be written stops; the run and its report go on.
        if (!failure.length)
        {
            try
                writeTraceLine(*writer, *graph, e, t0);
            catch (Exception x)
                failure = x.msg.length ? x.msg : "a write failed";
        }
        inner.onEvent(e);
    }

    ///
    void finish() => inner.finish();
}

///
@("build_primitives.task.admission_trace.writeTraceLine")
@system unittest
{
    import core.time : msecs;
    import std.algorithm.searching : canFind;
    import std.array : appender;
    import sparkles.build_primitives.task.executor : ExecutorOptions;
    import sparkles.build_primitives.task.testing : graphOf, runFake, Script, tnode;

    // Capacity 2: `a` (2 tokens) runs, `b` waits for tokens, then runs.
    const g = graphOf([tnode("a", 2), tnode("b")], null);
    auto run = runFake(g, ["a": Script(10.msecs), "b": Script(5.msecs)], ExecutorOptions(capacity: 2));
    auto w = appender!string;
    foreach (ref e; run.events)
        writeTraceLine(w, g, e, run.events[0].at);
    const lines = w[];
    assert(lines.canFind(`"ev":"start","task":"a","weight":2,"threads":2`), lines);
    assert(lines.canFind(`"tokens":[2,2]`) && lines.canFind(`"head":"b","waits":"tokens"`), lines);
    assert(lines.canFind(`{"t":0.010,"ev":"start","task":"b"`), lines);
    assert(lines.canFind(`"ev":"finish","task":"b","outcome":"succeeded","elapsed":0.005}`), lines);
}
