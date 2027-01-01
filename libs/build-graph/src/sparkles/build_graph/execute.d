/**
Local execution of an action graph (build-graph SPEC BGA4–BGA7, BGA10;
PLAN E3): the actions $(REF planActions, sparkles,build_primitives,plan,actions)
lowered, made concrete for one run directory and run on the task-DAG
executor.

$(LREF executionNodes) replaces each action's placeholders: `$ROOT` by the
worktree, `$OUT` by the action's output directory beneath the run
directory (`$OUTREL` by the same directory relative to the run directory,
for an action that runs there), `$MEASURE` by its measurement directory, `$IN(<id>)` by
another action's output directory; and a test's `-t` operand, the argument
`$JOBS`, by the weight the run admits of its claim: the claim clamped to the
run's capacity (BGA8). It gives each action a complete
environment (BGA4): compiles, archives and links run with a fixed
`SOURCE_DATE_EPOCH`, `TERM` and `NO_COLOR` and an empty `PATH`, and inherit
nothing; generators and tests run with the environment the caller declares
for them (BGX1).

$(LREF ActionDriver) creates each action's directories through the VFS
before it runs (BGF1), and runs the test-root generator in process: it
reads each tested source's module name and writes dub's test-root module.
Each action's standard output and error are kept in its directory's
`output.log`, with its exit status in its task record (BGA7).

With a cache directory ($(LREF RunLayout.cache)), the driver uses the store
(§6, $(REF Store, sparkles,build_primitives,plan,store)) beneath it: when the
executor admits an action, its declared key is computed (BGK1), each
`$IN(<id>)` standing for the digest of that producer's outputs, and a
published result is looked up, through a compile's manifests (BGK3). A hit
leaves the action's output directory a link to the result and runs nothing; a
successful miss is published, a compile with the manifest the fork's
dependency output gives (BGK2). Tests are not reused. Without a cache, every run builds what it plans.
*/
module sparkles.build_graph.execute;

import core.time : Duration, MonoTime;

import std.algorithm.iteration : filter, map;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.array : array, join, replace;
import std.conv : text;
import std.sumtype : match;

import sparkles.base.text.writers : formatted, writeBytes;
import sparkles.build_graph.actions : Action, ActionGraph, ActionKind;
import sparkles.build_primitives.task.action : EnvEntry, InProcessAction, InertAction, ProcessAction,
    TaskAction;
import sparkles.build_primitives.task.graph : TaskGraph;
static import std.stdio;
import sparkles.build_primitives.task.model : TaskEdge, TaskId, TaskNode;

/// Where a run puts what its actions make.
struct RunLayout
{
    string root;         /// the worktree, absolute
    string runDirectory; /// absolute: `out/` and `measure/` per action
    /// The cache directory holding the store's `build/` beside `runs/`,
    /// absolute; `runDirectory` must lie beneath it. Empty runs without a
    /// store (§6).
    string cache;
    /// The toolchain identity (§8), which every declared key covers (BGK1).
    string toolchain;
    /// BGS9: the determinism check. Every keyed action runs, lookup
    /// bypassed, publishing nothing; its outputs are compared with the
    /// result its key leads to, and a result that differs is removed.
    bool check;
    /// With `check`, the tasks it checks (CIC13's sample); empty checks every
    /// keyed action, and the rest are looked up as in a run.
    string[] checkTasks;
    /// With `check`, the result key each task must be compared with, by task:
    /// another result, which the lookup may lead to when an input changed, is
    /// neither compared nor removed, nor is any result of a task it does not
    /// name. Empty compares each task with the result its lookup finds.
    string[string] checkKeys;
    /// BGS9: a file of result keys, a line each. A check appends each differing
    /// result that it could not remove, as it finds it; a run, once its leases
    /// ended, removes each result named there. Empty for neither.
    string suspects;
    /// BGS7: the tasks to replace. Each runs with its lookup bypassed, and its
    /// result replaces the published one, which moves to `trash/`.
    string[] replaceTasks;
    /// BGS8's `explain`: every keyed action is looked up as a run would look
    /// it up, and nothing executes or publishes. A hit is adopted, so its
    /// consumers' keys follow; a miss is classified and stops its consumers.
    bool explain;
    /// BGS6: the fraction of hits a lookup rehashes; one rehashes every hit.
    double hashSample = 1.0 / 64;
    /// ci task-DAG CIC12: the kinds (`compile`, `archive`, `link`,
    /// `generate`) whose actions must reuse a stored result. One that would
    /// execute fails before it starts, with its miss's explanation; the
    /// determinism check's own executions are exempt.
    string[] requireCached;
    /// The weight the run admits at once (TDM9): what `$JOBS` clamps a test's
    /// claim to, and so the capacity its nodes must run at. Zero leaves the
    /// claim as it is.
    uint capacity;
    /// Whether a test's `$JOBS` is left for the caller to bind, after it
    /// decides the threads and the claim apart (ci CIC11); `executionNodes`
    /// binds it to the admitted claim otherwise.
    bool callerBindsJobs;
    /// BGS12: what names the run's plan and selection, every action as
    /// planned, for the whole-run record kept under it: the caller's to
    /// derive, so a run with other actions has another. Empty keeps and
    /// reads none.
    string fastPath;
    /// BGP7: the digest of the plan's contents. A record made under another
    /// plan serves only the actions planned as they were; empty compares each.
    string planContents;
    /**
    BGT1: the identity of the in-process generators' code, which an
    in-process action's declared key covers, as a generator tool's identity
    covers a process's. Null takes this process's own binary
    ($(LREF thisBinaryIdentity)), which holds them.
    */
    string handlers;
    /**
    BGT1: the client's in-process handlers it keys: their code is this
    binary's (`handlers`), and the client answers for their key covering
    what they read, as ci's examples do under CIC31. Their actions are keyed
    as a built-in generator's are; every other client handler's action has
    no key.
    */
    string[] keyedHandlers;

    /**
    BGK10: whether a function body parses without a diagnostic. A compile's
    manifest masks the bodies of an imported module that it never read only
    while each parses, and a lookup takes a masked entry only while each
    body found where it lay still does. Null keys every module by its
    bytes: no interface cutoff.
    */
    BodyParses bodyParses;

    /// The output directory of action `id`: its `$OUT`.
    string outOf(TaskId id) const @safe pure nothrow => runDirectory ~ "/out/" ~ idPath(id);

    /// The measurement directory of action `id`: its `$MEASURE`.
    string measureOf(TaskId id) const @safe pure nothrow => runDirectory ~ "/measure/" ~ idPath(id);

    // A task id as a relative path, each segment a component.
    package static string idPath(TaskId id) @safe pure nothrow
    {
        import sparkles.build_primitives.task.process : sandboxPath;

        return sandboxPath(id);
    }
}

/**
BGT1: this process's binary, which runs the in-process generators, as the
identity of their code: its path, size and modification time, and on POSIX
its device, inode and status-change time. A rebuilt binary is another, so a generator whose
code changed runs again; its consumers still hit when it writes the same
bytes, since they key on its outputs' digest. Empty when the binary cannot
be stat'ed, which leaves in-process actions without a declared key.
*/
string thisBinaryIdentity() @safe
{
    import std.file : DirEntry, thisExePath;

    static string known;
    static bool asked;
    if (asked)
        return known;
    asked = true;
    try
    {
        const path = thisExePath;
        // A store path fixes its bytes: a copy or a relink of it is the same code.
        if (path.startsWith("/nix/store/"))
            return known = path;
        auto e = DirEntry(path);
        known = text(path, " ", e.size, " ", e.timeLastModified.stdTime);
        version (Posix)
            known ~= text(" ", e.statBuf.st_dev, " ", e.statBuf.st_ino, " ", e.statBuf.st_ctime);
    }
    catch (Exception)
        known = null;
    return known;
}

// How BGK7's conflict begins, whatever the compiler's status.
private enum unstableInput = "unstable input: ";

/// The fixed `SOURCE_DATE_EPOCH` of every build action (BGA4).
enum sourceDateEpoch = "1";

/**
The environment of a compile, archive or link (BGA4): complete, with the
date fixed for `__DATE__` and `__TIME__`, the diagnostics' terminal fixed,
and an empty `PATH`, so the compiler finds no tool by searching.
*/
EnvEntry[] buildEnvironment() @safe pure nothrow
{
    EnvEntry[] env = [
        EnvEntry("SOURCE_DATE_EPOCH", sourceDateEpoch),
        EnvEntry("TERM", "dumb"),
        EnvEntry("NO_COLOR", "1"),
        EnvEntry("PATH", ""),
        // Temporary files go to the action's own directory: the C driver
        // an LDC link runs writes them, and `/tmp` is no action's (D39).
        EnvEntry("TMPDIR", "$MEASURE"),
    ];
    version (OSX)
        env ~= EnvEntry("MACOSX_DEPLOYMENT_TARGET", "11.0");
    return env;
}

/**
`g`'s actions as task nodes ready to run in `layout`: placeholders replaced,
each process with its complete environment. `declared` is the environment
of generators and tests (BGX1), which this module takes as given.
*/
TaskNode[] executionNodes(ref const ActionGraph g, const RunLayout layout, const EnvEntry[] declared) @safe
{
    import sparkles.build_graph.actions : taskNodes;

    auto nodes = taskNodes(g);
    foreach (k, ref n; nodes)
    {
        // `taskNodes` keeps the actions' order.
        const a = &g.actions[k];
        assert(a.id == n.id);
        const id = n.id;
        // Only a test's `-t` operand is the run's (BGA8): it is the argument
        // `$JOBS` right after a `-t`. Any other argument keeps a `$JOBS` it
        // carries as written, as its key holds it, a test argument `$JOBS` too.
        const admitted = layout.capacity ? n.resources.admittedWeight(layout.capacity) : n.resources.jobsWeight;
        const jobs = a.kind != ActionKind.test || layout.callerBindsJobs ? 0 : admitted ? admitted : 1;
        const build = a.kind == ActionKind.compile || a.kind == ActionKind.archive || a.kind == ActionKind.link;
        auto concrete = a.action.match!(
            (ref const ProcessAction p) {
                ProcessAction q;
                foreach (i, arg; p.argv)
                    q.argv ~= jobs && arg == "$JOBS" && i && p.argv[i - 1] == "-t" ? text(jobs)
                        : expand(arg, layout, id);
                q.cwd = p.cwd.length ? expand(p.cwd, layout, id) : layout.root;
                if (q.cwd.length && !q.cwd.startsWith("/"))
                    q.cwd = layout.root ~ "/" ~ q.cwd;
                // A typed generator states its environment over a build's (§7).
                // A build states its few planned entries (DMD's `$CC`) over
                // the complete environment.
                q.envDelta = build ? plannedEnvironment(p.envDelta, layout, id)
                    : a.kind == ActionKind.generate && p.envDelta.length ? plannedEnvironment(p.envDelta, layout, id)
                    : declaredWith(declared, p.envDelta, layout, id);
                q.completeEnvironment = true;
                q.stdin = p.stdin;
                q.timeout = p.timeout;
                q.sandbox = p.sandbox;
                return TaskAction(q);
            },
            (ref const InProcessAction i) {
                // `generate:file` writes its contents as given: they are keyed
                // as written, placeholders and all (`$ROOT` in a device
                // description), so a result one worktree publishes holds no
                // path of that worktree, and the tool that reads the file
                // resolves them. Only the file's own path is expanded.
                const verbatimFrom = i.handler == "generate:file" ? 1 : size_t.max;
                string[] arguments;
                foreach (n, arg; i.arguments)
                    arguments ~= n >= verbatimFrom ? arg : expand(arg, layout, id);
                return TaskAction(InProcessAction(i.handler, arguments));
            },
            (ref const InertAction x) => TaskAction(InertAction(x.note)));
        // `SumType` assignment is `@system` only for what its members could hold.
        (() @trusted { n.action = concrete; })();
    }
    return nodes;
}

// A build's environment with `planned`'s entries, expanded, in their place.
private EnvEntry[] plannedEnvironment(const EnvEntry[] planned, const RunLayout layout, TaskId self) @safe
{
    EnvEntry[] env;
    foreach (e; buildEnvironment())
        if (!planned.canFind!(p => p.name == e.name))
            env ~= EnvEntry(e.name, expand(e.value, layout, self));
    foreach (e; planned)
        env ~= EnvEntry(e.name, expand(e.value, layout, self));
    return env;
}

// `declared`, a test's environment (BGX1), with the entries its action adds:
// the programs it runs (D61), their placeholders replaced.
private EnvEntry[] declaredWith(const EnvEntry[] declared, const EnvEntry[] added, const RunLayout layout,
    TaskId self) @safe
{
    EnvEntry[] env;
    foreach (e; declared)
        if (!added.canFind!(x => x.name == e.name))
            env ~= e;
    foreach (e; added)
        env ~= EnvEntry(e.name, expand(e.value, layout, self));
    return env;
}

/// `arg` with the run's placeholders replaced, for the action `self`.
string expand(string arg, const RunLayout layout, TaskId self) @safe
{
    import std.array : appender, split;
    import std.string : indexOf;
    import sparkles.build_primitives.task.model : taskId;

    // Most arguments hold no placeholder, and are kept as they are.
    if (arg.indexOf('$') < 0)
        return arg;
    auto result = appender!string;
    size_t i;
    while (i < arg.length)
    {
        if (arg[i] != '$')
        {
            // The text up to the next `$`, whole.
            const next = arg[i .. $].indexOf('$');
            const end = next < 0 ? arg.length : i + next;
            result ~= arg[i .. end];
            i = end;
            continue;
        }
        const rest = arg[i .. $];
        if (rest.startsWith("$IN("))
        {
            size_t close = 4;
            while (close < rest.length && rest[close] != ')')
                ++close;
            const producer = taskId(rest[4 .. close].split(":"));
            assert(producer.hasValue, "a `$IN` names a task id");
            result ~= layout.outOf(producer.value);
            i += close + 1;
        }
        else if (rest.startsWith("$ROOT"))
        {
            result ~= layout.root;
            i += 5;
        }
        else if (rest.startsWith("$RUN"))
        {
            result ~= layout.runDirectory;
            i += 4;
        }
        else if (rest.startsWith("$OUTREL"))
        {
            result ~= "out/" ~ RunLayout.idPath(self);
            i += 7;
        }
        else if (rest.startsWith("$OUT"))
        {
            result ~= layout.outOf(self);
            i += 4;
        }
        else if (rest.startsWith("$MEASURE"))
        {
            result ~= layout.measureOf(self);
            i += 8;
        }
        else
            result ~= arg[i++];
    }
    return result[];
}

/**
The text of dub's test-root module for the modules `modules`: it lists them
in `allModules`, which the test runner reads, and holds dub's `main`.
*/
string testRootModule(scope const(string)[] modules) @safe pure
{
    string imports, list;
    foreach (i, m; modules)
    {
        imports ~= "static import " ~ m ~ ";\n";
        list ~= (i ? ",\n" : "") ~ "    " ~ m;
    }
    return "\ndeprecated // allow silently using deprecated symbols\nmodule dub_test_root;\n\nimport std.typetuple;\n\n"
        ~ imports ~ "\nalias allModules = TypeTuple!(\n" ~ list ~ "\n);\n\n" ~ testRootMain;
}

// dub's `main` for a generated test root, as dub writes it.
private enum testRootMain = "\tversion(D_BetterC) {
\t\textern(C) int main() {
\t\t\tforeach (module_; allModules) {
\t\t\t\tforeach (unitTest; __traits(getUnitTests, module_)) {
\t\t\t\t\tunitTest();
\t\t\t\t}
\t\t\t}
\t\t\timport core.stdc.stdio : puts;
\t\t\tputs(\"All unit tests have been run successfully.\");
\t\t\treturn 0;
\t\t}
\t} else {
\t\tvoid main() {
\t\t\tversion (D_Coverage) {
\t\t\t} else {
\t\t\t\timport std.stdio : writeln;
\t\t\t\twriteln(\"All unit tests have been run successfully.\");
\t\t\t}
\t\t}
\t\tshared static this() {
\t\t\tversion (Have_tested) {
\t\t\t\timport tested;
\t\t\t\timport core.runtime;
\t\t\t\timport std.exception;
\t\t\t\tRuntime.moduleUnitTester = () => true;
\t\t\t\tenforce(runUnitTests!allModules(new ConsoleTestResultWriter), \"Unit tests failed.\");
\t\t\t}
\t\t}
\t}
";

/**
The module a D source declares, or, without a declaration, the name dub
gives it: its path beneath the first of `importRoots` that holds it, with
`/` as `.` and without `.d`.
*/
string moduleNameOf(string relativePath, const(char)[] source, scope const(string)[] importRoots) @safe
{
    import sparkles.d_source.tokens : TokenKind, tokenize;

    const ts = tokenize(source);
    foreach (i, t; ts)
    {
        if (!(t == "module"))
            continue;
        string name;
        foreach (u; ts[i + 1 .. $])
        {
            if (u == ";")
                return name;
            if (u.kind == TokenKind.identifier || u == ".")
                name ~= u.text;
        }
        break;
    }
    string path = relativePath;
    foreach (r; importRoots)
        if (path.startsWith(r ~ "/"))
        {
            path = path[r.length + 1 .. $];
            break;
        }
    if (path.length > 2 && path[$ - 2 .. $] == ".d")
        path = path[0 .. $ - 2];
    return path.replace("/", ".");
}

version (Posix):

import core.thread : Thread;
import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
import sparkles.build_primitives.task.executor : RunResult, TaskContext;
import sparkles.build_primitives.task.live_view : LiveView, Transcript, TranscriptAndView, TranscriptLines, WithLiveView;
import sparkles.build_primitives.task.model : OutcomeKind, TaskEvent, TaskOutcome, kindOf;
import sparkles.build_primitives.task.process : EventChannel, InProcessHandler, ProcessDriver, ProcessDriverOptions;
import sparkles.event_horizon.sched : Sched;
import sparkles.build_graph.probes : eachAbsent, isImmutableRoot, parseProbes, Probes, under, unresolved;
import sparkles.d_source.bodies : BodyKind, BodyParses, BodySpan, MaskedSpan, maskableSpans, maskBodies;
import sparkles.build_graph.listings : DirectoryListings;
import sparkles.build_graph.store : Manifest, ManifestEntry, OutputRecord, ResultRecord, Store, StoreEntry,
    preimageDifferences, differences, spansText,
    cacheDirTag, declaredKeyOf, formatVersion, hexOf, layoutDir, layoutVersion, parseHex, readAll, readBytes,
    identityMask, resultKey, statPath, resolvedPath;
import sparkles.build_graph.fast_path : entriesDigest, Fact, FactKind, FactRoot, FastHit, FastRecord, writable;
import sparkles.store.store : StoreSpan = MaskedSpan;

// The store keeps a manifest's masked spans as its own type, so that it
// depends on no D source tools (BGK10); the two are the same pair of offsets.
private StoreSpan[] toStoreSpans(const(MaskedSpan)[] spans) @safe pure nothrow
{
    auto r = new StoreSpan[spans.length];
    foreach (i, s; spans)
        r[i] = StoreSpan(s.first, s.end);
    return r;
}

/// ditto, back
private MaskedSpan[] fromStoreSpans(const(StoreSpan)[] spans) @safe pure nothrow
{
    auto r = new MaskedSpan[spans.length];
    foreach (i, s; spans)
        r[i] = MaskedSpan(s.first, s.end);
    return r;
}
import sparkles.base.vfs.types : EntryKind, Stat;
import sparkles.test_runner.attributes : serial;

// BGS12: a lookup's question about the run directory, and its answer.
private struct RunProbe
{
    string path;
    bool found;
}

// A producer a digest record served, and what its publication needs (BGS5).
private struct Recorded
{
    string declared;
    string preimage;
}

/**
Oracle 21's revert check: manifests record no absent candidate, so a file
created at one goes unseen. False in every real run.
*/
__gshared bool dropAbsentCandidates;

/// What a run did with each kind of action: reused it from the store, or
/// executed it.
struct RunStats
{
    /// Per action identity ($(LREF memoryIdentity)): the memory its processes
    /// peaked at, their run cgroup's `memory.peak` where they were accounted
    /// and their sampled resident set elsewhere, or the limit they were killed
    /// at (ci task-DAG CIC23, task-DAG TDM20). Only an action that succeeded
    /// or was killed at its own limit says how much it needs; the largest of
    /// the run's is kept. `ci` records none from a test leg its caller
    /// narrowed with runner options (`run_resources.representativeOf`).
    MemoryPeak[string] memoryPeaks;
    size_t[string] reused;   /// by kind
    size_t[string] executed; /// by kind
    size_t[string] misses;   /// by class (BGS8): `declared`, `manifest`, `evicted`

    string[] futureTimes; /// files whose modification time is later than the clock (BGK5)
    /// With `RunLayout.explain`: what each action reached would do, in the
    /// order reached, as `<task>: <what>` (BGS8).
    string[] explained;
    /// Per task: its declared key, when it has one (BGK1).
    string[string] declaredKeys;
    /// Per task: the result key it was served or published under (BGK2).
    string[string] resultKeys;
    /// Per task that missed: its class and explanation, `<class>: <why>`
    /// (BGS8). A cache note, so the transcript shows it only with a
    /// failure's tail (BGA8).
    string[string] missExplained;
    /// The tasks published under a conservative key (BGK6).
    string[] conservativelyKeyed;
    /// BGK10: the compiles a lookup reused although a module they import
    /// changed, in bodies they never read: the interface cutoff.
    string[] cutOff;
    /// The tasks whose replacement (BGS7) waits for a live lease another
    /// process holds: their published result stays.
    string[] replaceWaits;
    /// The tasks whose replacement (BGS7) moved the published result to
    /// `trash/` and published its own in its place.
    string[] replaced;
    /// Of those, the tasks whose replacement moved a published result to
    /// `trash/`: the rest had none before.
    string[] trashed;
    /// The tasks that executed, in the order they finished; every other
    /// keyed task was reused.
    string[] executedTasks;
    /// BGS9: per task a check compared, the key of the published result it
    /// was compared with; a task that merely ran again is not among them.
    string[string] compared;
    /// BGS9: the keys of the results a check found to differ, each removed;
    /// and those it could not remove, a live lease holding them.
    string[] suspects, suspectsKept;
    /// How many results the run published: none leaves the store as eviction
    /// found it, which it need not look at again (BGS5).
    size_t published;
    /// Per executed task: how long its action ran, and whether it succeeded
    /// (the run records of observability OD21 time each test leg).
    Duration[string] wallTimes;
    bool[string] succeeded; /// ditto
    /// Per executed task: the CPU its processes used, user and system
    /// together, from which ci predicts a test leg's tokens (CIC11).
    Duration[string] cpuTimes;
    /// Every task's outcome at the end of the run, by its id.
    OutcomeKind[string] outcomes;
    MonoTime[string] startedAt; /// ditto: when it started
    /// BGS12: what the whole-run record did, `served`, `recorded`, or why
    /// not (`fell back: …`, `not recorded: …`); null without one.
    string fastPath;
    /// BGS12: how the record was checked, when it served: its results, its
    /// facts and the time taken.
    string fastPathDetail;

    void future(string path) @safe pure nothrow
    {
        foreach (p; futureTimes)
            if (p == path)
                return;
        futureTimes ~= path;
    }

    void miss(string class_) @safe pure nothrow
    {
        if (auto n = class_ in misses)
            ++*n;
        else
            misses[class_] = 1;
    }

    void count(string kind, bool hit) @safe pure nothrow
    {
        auto into = hit ? &reused : &executed;
        if (auto n = kind in *into)
            ++*n;
        else
            (*into)[kind] = 1;
    }

    /// `compile 3 executed, 12 reused; link …`, by kind in order.
    string summary() const @safe
    {
        import std.algorithm.sorting : sort;

        bool[string] kinds;
        foreach (k, _; reused)
            kinds[k] = true;
        foreach (k, _; executed)
            kinds[k] = true;
        string s;
        foreach (k; kinds.keys.sort)
            s ~= (s.length ? "; " : "") ~ k ~ " " ~ text(executed.get(k, 0)) ~ " executed, "
                ~ text(reused.get(k, 0)) ~ " reused";
        foreach (c; misses.keys.sort)
            s ~= "; " ~ text(misses[c]) ~ " " ~ c ~ " misses";
        if (conservativelyKeyed.length)
            s ~= "; " ~ text(conservativelyKeyed.length) ~ " conservatively keyed (BGK6)";
        if (cutOff.length)
            s ~= "; " ~ text(cutOff.length) ~ " reused through unread bodies (BGK10)";
        if (futureTimes.length)
            s ~= "; " ~ text(futureTimes.length) ~ " files dated in the future, rehashed: " ~ futureTimes.join(", ");
        return s;
    }
}

// This process's lease name: its id and start time, so a reused id names
// another holder (BGS4).
/// `id` with `suffix` as a last segment; `id` itself when `suffix` is empty.
TaskId withSuffix(TaskId id, string suffix) @safe pure
{
    import std.array : split;
    import sparkles.build_primitives.task.model : taskId;

    if (!suffix.length)
        return id;
    const suffixed = taskId(id.text.split(":") ~ suffix);
    assert(suffixed.hasValue, "a part's suffix is one segment");
    return suffixed.value;
}

/// `id` without its last segment, `suffix`; `TaskId.init` when it has
/// another; `id` itself when `suffix` is empty.
TaskId withoutSuffix(TaskId id, string suffix) @safe pure
{
    import std.array : split;
    import sparkles.build_primitives.task.model : taskId;

    if (!suffix.length)
        return id;
    if (!id.text.endsWith(":" ~ suffix))
        return TaskId.init;
    const own = taskId(id.text[0 .. $ - suffix.length - 1].split(":"));
    return own.hasValue ? own.value : TaskId.init;
}

@("build_graph.execute.withSuffix.roundTrips")
@safe pure unittest
{
    import sparkles.build_primitives.task.model : taskId;

    const compile = taskId("compile", "sparkles.ui", "library", "ldc", "abc").value;
    const inPart = withSuffix(compile, "7bf3f4b");
    assert(inPart.text == "compile:sparkles.ui:library:ldc:abc:7bf3f4b");
    assert(withoutSuffix(inPart, "7bf3f4b") == compile);
    assert(withoutSuffix(inPart, "d0d91e6").empty, "another part's action");
    assert(withSuffix(compile, null) == compile && withoutSuffix(compile, null) == compile);
}

private string leaseHolder() @safe
{
    import core.atomic : atomicOp;
    import core.sys.posix.unistd : getpid;
    import std.datetime.systime : Clock;

    // And this store's number in the process, so no two stores it opens
    // in one clock tick share a journal.
    static shared ulong opened;
    const n = atomicOp!"+="(opened, 1);
    const ns = pidNamespace();
    return text((() @trusted => getpid())(), "-", Clock.currStdTime, "c", n, ns ? text("n", ns) : "");
}

// This process's PID namespace, by the inode of `/proc/self/ns/pid`; 0
// where there is none to read.
private ulong pidNamespace() @trusted nothrow
{
    version (linux)
    {
        import core.sys.posix.sys.stat : stat, stat_t;

        stat_t st;
        return stat("/proc/self/ns/pid", &st) == 0 ? st.st_ino : 0;
    }
    else
        return 0;
}

/**
Whether a lease holder, `<pid>-<start>` or `<pid>-<start>n<namespace>`, still
runs (BGS4). Its pid means a process only in the namespace it names: a
holder in another PID namespace, such as a container sharing the cache,
counts as running, since no signal here can tell.
*/
bool holderRuns(string holder) @trusted nothrow
{
    import core.stdc.errno : EPERM, errno;
    import core.sys.posix.signal : kill;

    int pid;
    size_t i;
    for (; i < holder.length && holder[i] != '-'; ++i)
    {
        const c = holder[i];
        if (c < '0' || c > '9')
            return false;
        pid = pid * 10 + (c - '0');
    }
    foreach (j, c; holder[i .. $])
        if (c == 'n')
        {
            ulong ns;
            foreach (d; holder[i + j + 1 .. $])
            {
                if (d < '0' || d > '9')
                    return true; // a namespace this cannot read: running
                ns = ns * 10 + (d - '0');
            }
            if (ns != pidNamespace())
                return true;
            break;
        }
    // EPERM: it runs, as another user.
    return pid > 0 && (kill(pid, 0) == 0 || errno == EPERM);
}

@("build_graph.execute.holderRuns.namespaces")
@safe unittest
{
    import core.sys.posix.unistd : getpid;

    const me = (() @trusted => getpid())();
    assert(holderRuns(leaseHolder()), "this process runs");
    assert(holderRuns(text(me, "-1")), "a holder named without a namespace is by pid");
    assert(!holderRuns("2147483646-1"), "no such process");
    const ns = pidNamespace();
    if (ns)
    {
        assert(holderRuns(text(me, "-1n", ns)) && !holderRuns(text("2147483646-1n", ns)));
        assert(holderRuns(text("2147483646-1n", ns + 1)), "another namespace's holder runs");
    }
}

// BGK1: an argument whose inputs no key here establishes: a separate
// `-conf` or `--conf` operand, a response file, the linker's state stack,
// and the C preprocessor options `-Xcc=` passes that search or read
// files.
private bool opaqueArgument(string arg) @safe pure nothrow @nogc
{
    static bool starts(string a, string p) => a.length >= p.length && a[0 .. p.length] == p;
    static bool inStore(string p) => starts(p, "/nix/store/") && !hasDotDot(p);

    // LLVM's parser takes `--L…` for `-L…` and `-L=v` for `-Lv`, and an option
    // apart from its value (`-L` `-lfoo`): spellings the scans here do not
    // read.
    if (starts(arg, "--L") || starts(arg, "--Xcc") || starts(arg, "--P-") || starts(arg, "--P="))
        return true;
    if (arg == "-L" || arg == "-Xcc" || arg == "-P")
        return true;
    if (starts(arg, "-L="))
        return true; // a spelling the library search does not read
    if (arg == "-conf" || arg == "--conf" || starts(arg, "@") || starts(arg, "-Xcc=@"))
        return true;
    if (starts(arg, "-L-Wl,"))
        return opaqueWl(arg["-L-Wl,".length .. $]);
    if (starts(arg, "-L"))
        return opaqueLinker(arg[2 .. $]);
    // The C driver's options, allowed by name: a target, machine, code and
    // warning flag, a macro, an optimization or debug level, a language
    // standard, the toolchain's own `-B` and search roots in the store, and
    // linker options (`-Wl,`) each checked as `-L` passes one. Anything else
    // may read or select inputs no key holds.
    if (starts(arg, "-Xcc="))
    {
        const o = arg["-Xcc=".length .. $];
        if (starts(o, "-Wl,"))
            return opaqueWl(o["-Wl,".length .. $]);
        // `-B` names where the driver finds its linker: the planner's, the
        // toolchain's (§8), which its identity covers.
        if (starts(o, "-B"))
            return false;
        foreach (p; ["-I", "-isystem", "-idirafter", "-iquote", "-include", "-imacros", "--sysroot=", "-isysroot",
                "-L"])
            if (starts(o, p))
                return !inStore(o[p.length .. $]);
        // A code flag that names a file or program.
        if (starts(o, "-fuse-ld=") && o.length > 9 && (o[9] == '/' || o[9] == '.'))
            return true;
        foreach (p; ["-fprofile", "-fsanitize-blacklist", "-fsanitize-ignorelist", "-fdebug-prefix-map",
                "-fmacro-prefix-map", "-ffile-prefix-map", "-fplugin", "-fmodule-map-file", "-fmodules",
                "-fcrash-diagnostics", "-fpass-plugin", "-fembed", "-fxray"])
            if (starts(o, p))
                return true;
        foreach (p; ["--target=", "-m", "-f", "-W", "-D", "-U", "-O", "-g", "-std=", "-pipe"])
            if (starts(o, p) && !starts(o, "-Wp,") && !starts(o, "-Wa,"))
                return false;
        return true;
    }
    // Preprocessor search and read options `-P` passes that the C roots do
    // not read (BGK2), unless the store fixes them; and a `-Wp,` the driver
    // forwards whole.
    if (starts(arg, "-P-Wp,") || starts(arg, "-P=-Wp,") || starts(arg, "-P-Xpreprocessor"))
        return true;
    foreach (pp; ["-P-", "-P=-"])
        if (starts(arg, pp))
            foreach (p; ["imacros", "iprefix", "iwithprefix", "F", "iframework", "-include-directory", "-embed-dir",
                    "isysroot", "-sysroot"])
                if (starts(arg[pp.length .. $], p))
                {
                    auto rest = arg[pp.length + p.length .. $];
                    if (rest.length && rest[0] == '=')
                        rest = rest[1 .. $];
                    return !inStore(rest);
                }
    return false;
}

// BGK1: linker options a `-Wl,` passes, comma-separated: opaque when any is
// as `-L` passes one, names a library, a search directory or a script, or
// switches the linking mode the library search follows.
private bool opaqueWl(string parts) @safe pure nothrow @nogc
{
    static bool starts(string a, string p) => a.length >= p.length && a[0 .. p.length] == p;

    size_t start;
    foreach (i; 0 .. parts.length + 1)
        if (i == parts.length || parts[i] == ',')
        {
            const part = parts[start .. i];
            start = i + 1;
            if (opaqueLinker(part) || starts(part, "-l") || starts(part, "-L") || part == "-T" || part == "--script")
                return true;
            foreach (m; ["-Bstatic", "-Bdynamic", "-static", "-dn", "-dy", "-non_shared", "-call_shared"])
                if (part == m)
                    return true;
        }
    return false;
}

// BGK1: a linker argument (what follows `-L`) whose inputs no key here
// establishes: a response file, a script (`-T`, `--script`,
// `--default-script`, `-dT`), the state stack, `-L` or `-l` split from its
// operand, `--library`, a symbol-ordering file, and `-R`/`--just-symbols`.
private bool opaqueLinker(string a) @safe pure nothrow @nogc
{
    static bool starts(string s, string p) => s.length >= p.length && s[0 .. p.length] == p;

    // A Darwin install name (`@rpath/…`) names no input.
    foreach (p; ["@rpath/", "@loader_path/", "@executable_path/"])
        if (starts(a, p))
            return false;
    if (a == "-L" || a == "-l")
        return true;
    // lld finds a version script or dynamic list along `-L` too.
    foreach (p; ["@", "-T", "--script", "--default-script", "-dT", "--push-state", "--pop-state", "--library",
            "--symbol-ordering-file", "-R", "--just-symbols", "--version-script", "--dynamic-list", "-version-script",
            "-dynamic-list", "-search_dylibs_first", "-search_paths_first",
            "--retain-symbols-file", "--remap-inputs", "--call-graph-ordering-file", "-plugin", "--plugin", "--sysroot",
            "-rpath-link", "-filelist", "-exported_symbols_list", "-unexported_symbols_list", "-order_file", "-F",
            "-weak-l", "-needed-l", "-reexport-l", "-lazy-l", "-weak_library", "-reexport_library", "-lazy_library",
            "-upward-l", "-hidden-l"])
        if (starts(a, p))
            return true;
    return false;
}

/// Every form the key audit leaves unkeyed, and the real plans' forms, which
/// stay keyed (testing.md, Oracle 9).
@("build_graph.execute.opaqueArgument")
@safe pure nothrow @nogc unittest
{
    foreach (a; ["@x.rsp", "-L@x.rsp", "-Xcc=@x", "-conf", "--conf", "-L-L", "-L-l", "-L-Tx.ld", "-L--script=x",
            "-L--default-script=x", "-L-dTx", "-L--push-state", "-L--pop-state", "-L--library=foo",
            "-L--symbol-ordering-file=x", "-L-Rx", "-L--just-symbols=x", "-Xcc=-lfoo", "-Xcc=-L/opt/lib",
            "-Xcc=-I/opt/include", "-Xcc=-specs=x", "-Xcc=-static", "-Xcc=-T", "-Xcc=-Wp,-I/x",
            "-Xcc=-Wl,@x.rsp", "-Xcc=-Wl,-lfoo", "-Xcc=-Wl,-L/dir", "-Xcc=-Wl,--library=foo",
            "-Xcc=-Wl,--as-needed,-T,x.ld", "-Xcc=-Wl,-Bstatic", "-L--version-script=x.map", "-L--dynamic-list=x", "-Xcc=-fprofile-use=x", "-P-imacros/x.h",
            "-P=-iprefix/x", "-P-F/fw", "-P--include-directory=/x", "-P--embed-dir=/x", "-L-Wl,-lfoo", "-L-Wl,@x",
            "-L=-lfoo", "-L", "-Xcc", "-P", "--L-lfoo", "--Xcc=-lfoo", "-L-filelist", "-L-rpath-link=/x",
            "-L-needed-lfoo", "-Xcc=-fuse-ld=/opt/mold", "-Xcc=-fplugin=x.so"])
        assert(opaqueArgument(a), a);
    foreach (a; ["-L-L/nix/store/x/lib", "-L-lm", "-L--threads=2", "-L--export-dynamic", "-L--wrap=malloc",
            "-L-framework", "-LCocoa", "-Xcc=-B/nix/store/x/bin", "-Xcc=-B/opt/linker/bin", "-L@rpath/libx.dylib", "-Xcc=--target=aarch64-linux-android30",
            "-Xcc=-Wl,-z,max-page-size=16384", "-Xcc=-I/nix/store/x/include", "-P-I/nix/store/x/include",
            "-P-imacros/nix/store/x.h", "-conf=/nix/store/x.conf", "-d-debug", "-I=libs/base/src", "-Xcc=-fuse-ld=lld",
            "-L-soname", "-L-install_name", "--linker=lld", "--link-defaultlib-shared", "-L-Wl,-z,now"])
        assert(!opaqueArgument(a), a);
}

// The in-process generators this module runs, whose code its binary holds.
private bool builtInHandler(string handler) @safe pure nothrow @nogc
    => handler == "generate:test-root-module" || handler == "generate:file" || handler == "generate:failing-tools";

// Whether `path` has a `..` component.
private bool hasDotDot(string path) @safe pure nothrow @nogc
{
    size_t start;
    foreach (i; 0 .. path.length + 1)
        if (i == path.length || path[i] == '/')
        {
            if (path[start .. i] == "..")
                return true;
            start = i + 1;
        }
    return false;
}

// BGK9: whether the library at `path` holds all it links in: an ELF or
// Mach-O object, an archive with its members inside, or a Darwin text stub.
// A linker script or a thin archive names other files.
private bool selfContainedLibrary(string path, bool elfOnly = false) @safe
{
    import std.file : read;

    const(ubyte)[] head;
    try
        head = (() @trusted => cast(const(ubyte)[]) read(path, 8))();
    catch (Exception)
        return false;
    static bool at(const ubyte[] h, string magic) => h.length >= magic.length && h[0 .. magic.length] == cast(const(ubyte)[]) magic;
    if (elfOnly)
        return at(head, "\x7fELF") || at(head, "!<arch>\n");
    return at(head, "\x7fELF") || at(head, "!<arch>\n") || at(head, "--- !tapi")
        || at(head, "\xcf\xfa\xed\xfe") || at(head, "\xce\xfa\xed\xfe") || at(head, "\xca\xfe\xba\xbe");
}

// Whether a bare argument names a linker input by its suffix (`libfoo.a`).
private bool isLinkerInputName(string a) @safe pure nothrow @nogc
{
    import std.algorithm.searching : canFind;

    foreach (suffix; [".a", ".o", ".so", ".dylib", ".tbd", ".lib", ".obj"])
        if (a.length > suffix.length && a[$ - suffix.length .. $] == suffix)
            return true;
    return a.canFind(".so."); // a versioned shared library

}

// `path` with every link resolved, or null when it does not resolve.
private string realPathOf(string path) @trusted
{
    import core.stdc.stdlib : free;
    import core.sys.posix.stdlib : realpath;
    import std.string : fromStringz, toStringz;

    auto r = realpath(path.toStringz, null);
    if (r is null)
        return null;
    scope (exit)
        free(r);
    return r.fromStringz.idup;
}

private string parentOf(string path) @safe pure nothrow @nogc
{
    size_t slash = path.length;
    while (slash > 0 && path[slash - 1] != '/')
        --slash;
    return slash > 1 ? path[0 .. slash - 1] : "/";
}

private string baseNameOf(string path) @safe pure nothrow @nogc
{
    size_t slash = path.length;
    while (slash > 0 && path[slash - 1] != '/')
        --slash;
    return path[slash .. $];
}

/**
The prerequisites of the make rules in `text`, as `-makedeps` writes them:
after each target's `:`, separated by whitespace and escaped line breaks,
with spaces and `#` escaped by a backslash and `$` doubled.
*/
string[] makeRulePrerequisites(scope const(char)[] text) @safe pure
{
    string[] result;
    string current;
    bool inRule;
    void flush()
    {
        if (current.length)
            result ~= current;
        current = null;
    }
    for (size_t i = 0; i < text.length; ++i)
    {
        const c = text[i];
        const next = i + 1 < text.length ? text[i + 1] : '\0';
        if (!inRule)
        {
            if (c == '\\' && next != '\0')
                ++i;
            else if (c == ':' && (next == ' ' || next == '\n' || next == '\0' || next == '\\'))
                inRule = true;
            continue;
        }
        if (c == '\\' && (next == ' ' || next == '#'))
        {
            current ~= next;
            ++i;
        }
        else if (c == '\\' && (next == '\n' || next == '\r'))
        {
            flush();
            ++i;
        }
        else if (c == '$' && next == '$')
        {
            current ~= '$';
            ++i;
        }
        else if (c == '\n')
        {
            flush();
            inRule = false;
        }
        else if (c == ' ' || c == '\t' || c == '\r')
            flush();
        else
            current ~= c;
    }
    flush();
    return result;
}

/**
The worktree path of a test-root generator's tested `source`, which is
relative to the package directory `dir` (itself relative to the worktree), or
null when it leaves the worktree. A package may test a sibling's file
(`../font/test/…`), and the VFS resolves no `..`, so the path is normalized.
*/
string testedSourcePath(string dir, string source) @safe pure nothrow
{
    import std.path : buildNormalizedPath;

    if (!source.length || source[0] == '/' || (dir.length && dir[0] == '/'))
        return null;
    const joined = dir.length && dir != "." ? dir ~ "/" ~ source : source;
    const path = buildNormalizedPath(joined);
    return path == ".." || path.startsWith("../") ? null : path;
}

///
@("build_graph.execute.testedSourcePath")
@safe pure nothrow unittest
{
    assert(testedSourcePath("libs/font-oracle", "../font/test/fixtures.d") == "libs/font/test/fixtures.d");
    assert(testedSourcePath("libs/a", "src/m.d") == "libs/a/src/m.d");
    assert(testedSourcePath(".", "src/m.d") == "src/m.d");
    assert(testedSourcePath("libs/a", "../../../etc/passwd") is null);
    assert(testedSourcePath("libs/a", "/etc/passwd") is null);
}

/// `-makedeps` rules read back, escapes undone.
@("build_graph.execute.makeRulePrerequisites")
@safe pure unittest
{
    assert(makeRulePrerequisites("x.o: \\\n  a/m.d \\\n  b/with\\ space.d \\\n  c/$$d.d\n")
        == ["a/m.d", "b/with space.d", "c/$d.d"]);
    assert(makeRulePrerequisites("x.o:\n") is null);
}

/**
BGK10: the bodies a compiler's `--makedeps-bodies` lists, by each module's
path as `name` gives it: a `module <path>` line, then a `<first> <last>`
line per body, in ascending order. A module whose list is malformed is
left out, so it stays keyed by its bytes.
*/
BodySpan[][string] parseBodyListing(const(char)[] text, scope string delegate(string) @safe pure name) @safe pure
{
    import std.algorithm.iteration : splitter;
    import std.conv : ConvException, to;
    import std.string : indexOf;

    BodySpan[][string] listed;
    string current;
    BodySpan[] spans;
    bool good;
    void close()
    {
        if (current.length && good && spans.length)
            listed[current] = spans;
        current = null;
        spans = null;
    }
    // LF only: a path may hold a CR.
    foreach (line; text.splitter('\n'))
    {
        if (line.startsWith("module "))
        {
            close();
            current = name(line["module ".length .. $].idup);
            good = true;
            continue;
        }
        if (!line.length || !current.length)
            continue;
        const space = line.indexOf(' ');
        BodySpan span;
        try
        {
            if (space <= 0)
                throw new ConvException("no space");
            span.first = line[0 .. space].to!uint;
            span.last = line[space + 1 .. $].to!uint;
        }
        catch (ConvException)
        {
            good = false;
            continue;
        }
        if (span.last < span.first || spans.length && span.first <= spans[$ - 1].last)
            good = false;
        spans ~= span;
    }
    close();
    return listed;
}

///
@("build_graph.execute.parseBodyListing")
@safe pure unittest
{
    const listed = parseBodyListing("module ./a/m.d\n3 9\n12 40\nmodule b.d\n9 3\nmodule c.d\n", (string p) => p[0 .. 2] == "./" ? p[2 .. $] : p);
    assert(listed.length == 1 && listed["a/m.d"] == [BodySpan(3, 9), BodySpan(12, 40)]);
}

/**
The action driver of a local run: makes each action's output and
measurement directories through the VFS (BGF1), runs the test-root
generator in process, and runs every process through the task DAG's
process driver, keeping its output in `<out>/output.log` (BGA7).
*/
// The one place a lookup picks its store: `explain` reads the read-only
// one, every other run the one it opened writable. Module-level, so the
// lambda passed in keeps only its caller's context.
private auto withStore(alias fn)(ref ActionDriver d) => d.layout.explain ? fn(d.roStore) : fn(d.store);

struct ActionDriver
{
    import sparkles.base.vfs.handles : Dir;
    import sparkles.base.vfs.types : Rights;
    import sparkles.event_horizon.sys : BlockingVfs;

    @disable this();
    @disable this(this);

    private RunLayout layout;
    private ProcessDriver* process;
    private BlockingVfs* vfs;
    private Dir!(BlockingVfs, Rights.all) cacheRoot; // with a store: holds `build/` and the run
    private Dir!(BlockingVfs, Rights.readOnly) roCacheRoot; // `explain`: read-only cache root
    private Dir!(BlockingVfs, Rights.all) run_;
    private Dir!(BlockingVfs, Rights.readOnly) worktree;
    private Dir!(BlockingVfs, Rights.readOnly) system; // absolute paths a manifest names
    private Store!(Dir!(BlockingVfs, Rights.all)) store;
    private Store!(Dir!(BlockingVfs, Rights.readOnly)) roStore;
    private bool stored;
    private const(Action)*[string] planned;
    private TaskId[string] ownId; // in a run across worktrees: each node's id as its part planned it
    private string[string] outputsDigestOf; // by task id: what a consumer's key holds (BGK1)
    private ubyte[32][string] digests;      // file digests read this run, by manifest path
    private Recorded[string] recorded;      // producers only a digest record served (BGS5)
    private ProcessAction[string] concreteProcess; // each process action as it runs
    private bool clocked;      // whether the store's probe read its file system's clock (BGK5)
    private long clockNs;
    private ulong clockDevice;
    private string failure;

    // BGS12: the whole-run record. A run that may keep one gathers the
    // facts its keys and lookups rest on, and the hits it was served; one
    // that a record serves takes each keyed action's result from it.
    private bool recording;
    private string spoiledBy;            // why no record is kept; null while one may be
    private Fact[] facts;
    private size_t[string] factSeen;     // each fact's index in `facts`, by `Fact.key`
    private FastHit[] hits;
    private bool[string] keyedTasks;     // the keyed actions this driver runs, by own id
    private FastHit[string] served;      // by task: the record's hits, once every fact held
    private bool fastBroken;             // a served hit failed to link: the rest look up
    private size_t reachedKeyed;         // the keyed actions this run reached
    private string[] runReads;            // the run directory's paths keys read
    private RunProbe[] runProbes;         // ditto, lookups asked for, and what they found
    private string[] runReadTasks, runProbeTasks; // BGP7: the task whose key or lookup made each
    private string[string] hitKeyOf;      // by a hit's `$RUN/out/<id>/`: its result key
    private bool[string][string] hitOutputs; // by a hit's `$RUN/out/<id>/`: the outputs its record holds
    private string[] fastNotices;        // what the record's check found, for the first task to say
    // BGP7: the record degrades per action. While a task's key is built or
    // its result looked up, `currentTask` names it: each fact noted then is
    // its own, and each path it consults (a file, a tree, a listing, an
    // existence) names the facts a memo answered it from.
    private string currentTask;
    private size_t[][string] factsOfTask;
    private bool[string][string] consultedOf;
    private uint consultQuiet; // inside a tree walk, whose root was consulted
    private FastHit[] carried;           // the record's hits served this run, kept in the next record
    private Fact[] carriedFacts;         // the facts the record held, which `carried` indexes
    private string carriedSource; // the record's text, while the lists of `carried` are not read
    private size_t[][] carriedGroups;    // and its groups
    private size_t[] carriedGlobal;      // and the facts it held for every hit
    private bool[size_t] taskless;       // facts noted outside any task's key or lookup, or shared by tasks

    /// What the run did, by action kind: reused from the store, or executed.
    RunStats stats;

    /**
    A driver for `nodes` in `layout`, which `g` planned. Without a cache the
    run directory and the worktree are the two roots it opens (BGF2): the
    run directory with every right and the worktree read-only. With one, the
    cache directory, which holds the store and the run directory, takes the
    run directory's place, so a publication renames within one root (BGS2),
    and the manifests' absolute paths are read through a read-only root.

    In a run across worktrees ($(LREF runActionsAcross)), `nodes` are the
    whole run's, and the driver runs the ones whose ids end in `idSuffix`,
    the segment that tells its part's actions apart from the others'.
    */
    this(RunLayout layout, const TaskNode[] nodes, const(ActionGraph)* g = null, string idSuffix = null,
        uint memoryLimitFactor = 0, ulong memoryLimitCeiling = 0) @safe
    {
        import core.lifetime : move;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

        this.layout = layout;
        vfs = new BlockingVfs;
        if (g !is null)
            foreach (ref a; g.actions)
                planned[a.id.text] = &a;
        foreach (ref n; nodes)
        {
            const own = withoutSuffix(n.id, idSuffix);
            if (own.empty)
                continue;
            ownId[n.id.text] = own;
            n.action.match!(
                (ref const ProcessAction p) { concreteProcess[own.text] = ProcessAction(p.argv.dup, p.envDelta.dup, p.cwd); },
                (ref const _) {});
        }
        if (layout.explain)
        {
            // BGS8: explain is strictly read-only — create no run directory,
            // write no CACHEDIR.TAG, open no writable lease journal.
            if (layout.cache.length)
            {
                auto top = openRoot!(Rights.readOnly)(vfs, layout.cache, ambientAuthority(),
                    ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
                if (!top.hasError)
                {
                    roCacheRoot = move(top.value);
                    auto build = roCacheRoot.walk("build");
                    stored = !build.hasError && (() @trusted => Store!(Dir!(BlockingVfs, Rights.readOnly)).openReadOnly(
                        build.value, roStore))();
                    if (stored)
                    {
                        roStore.hashSample = 0;
                        roStore.holderAlive = &holderRuns;
                    }
                }
            }
            auto root = openRoot!(Rights.readOnly)(vfs, "/", ambientAuthority(),
                ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject, crossMounts: true));
            if (!root.hasError)
                system = move(root.value);
        }
        else if (layout.cache.length && layout.runDirectory.startsWith(layout.cache ~ "/"))
        {
            // A run reads its producers' outputs through the links into the
            // store that publication leaves, all beneath the cache.
            auto top = openRoot!(Rights.all)(vfs, layout.cache, ambientAuthority(),
                ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
            if (top.hasError)
                failure = "cannot open the cache directory " ~ layout.cache;
            else
            {
                cacheRoot = move(top.value);
                auto made = cacheRoot.walkAll(layout.runDirectory[layout.cache.length + 1 .. $]);
                auto build = cacheRoot.walkAll("build");
                auto runs = cacheRoot.walk("runs");
                if (!runs.hasError)
                    cast(void) runs.value.writeFileAtomic("CACHEDIR.TAG", cacheDirTag);
                if (made.hasError)
                    failure = "cannot open the run directory " ~ layout.runDirectory;
                else
                {
                    run_ = move(made.value);
                    // A store that cannot be opened (`build` a file, or refused) is
                    // no store: the run goes on without one (BGS6).
                    stored = !build.hasError && (() @trusted => Store!(Dir!(BlockingVfs, Rights.all)).open(
                        build.value, leaseHolder(), store))();
                    if (stored)
                    {
                        store.hashSample = layout.hashSample;
                        store.holderAlive = &holderRuns;
                        clocked = store.probeClock(clockNs, clockDevice);
                    }
                }
            }
            auto root = openRoot!(Rights.readOnly)(vfs, "/", ambientAuthority(),
                ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject, crossMounts: true));
            if (!root.hasError)
                system = move(root.value);
        }
        else
        {
            auto made = openRoot!(Rights.all)(vfs, layout.runDirectory, ambientAuthority());
            if (made.hasError)
                failure = "cannot open the run directory " ~ layout.runDirectory;
            else
                run_ = move(made.value);
        }
        auto tree = openRoot!(Rights.readOnly)(vfs, layout.root, ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject, crossMounts: true));
        if (tree.hasError)
            failure = "cannot open the worktree " ~ layout.root;
        else
            worktree = move(tree.value);
        // The record is checked with the lookups' own calls, which are not
        // annotated (the driver's `run` is not).
        if (stored && layout.fastPath.length)
            (() @trusted => beginFastPath())();
        const owned = ownId;
        // An action is the OOM killer's first choice (task-DAG M7 item 2): a
        // compiler that exhausts memory goes before the desktop that ran it.
        process = new ProcessDriver(ProcessDriverOptions(repoRoot: layout.root,
            spillPath: (ref const TaskNode n) => layout.outOf(owned.get(n.id.text, n.id)) ~ "/output.log",
            oomScoreAdj: 1000, memoryLimitFactor: memoryLimitFactor, memoryLimitCeiling: memoryLimitCeiling),
            nodes.length);
    }

    /// Why the driver cannot run anything; null when it can.
    string error() const @safe pure nothrow @nogc => failure;

    /// The process driver, whose records hold each process's end and status.
    ref ProcessDriver processes() return @safe pure nothrow @nogc => *process;

    /// Whether results are looked up and published (§6).
    bool hasStore() const @safe pure nothrow @nogc => stored;

    /**
    Ends the leases the run holds, and its hold on the layout (BGS4,
    BGS10). `clean` says the run ended as it began: every task reached its
    end, none cancelled and none failed; only such a run keeps a whole-run
    record (BGS12).
    */
    void finish(bool clean = false)
    {
        if (finished)
            return;
        finished = true;
        // BGS6: no sampled rehash outlives the run.
        if (sampler !is null)
            sampler.stop();
        // BGS12: a link made early for an action never served goes.
        foreach (task, _; linkedEarly)
            if (task !in servedDone)
                if (auto a = task in planned)
                    cast(void) unlinkEarly((**a).id);
        linkedEarly = null;
        if (stored && !layout.explain)
        {
            if (!clean)
                spoil("the run did not end cleanly");
            keepFastRecord();
            store.close();
        }
        listings.close();
    }

    // BGS12: the record no longer serves this run: `why` names the action it
    // stopped at, and it and every later action are looked up. The record is
    // dropped, so the next run looks up and records anew.
    private void breakFast(string why)
    {
        if (fastBroken)
            return;
        fastBroken = true;
        stats.fastPath = "served, until " ~ why;
        store.dropFastRecord(layout.fastPath);
        // BGP7: what was served carries its facts into the record kept now.
        if (!recording)
            startRecording();
    }

    // Removes the link `linkServed` made for `id`; false when it is there still.
    private bool unlinkEarly(TaskId id)
    {
        import sparkles.base.io.errors : ErrorKind;

        auto parent = run_.walk(relativeToRun(parentOf(layout.outOf(id))));
        if (parent.hasError)
            return false;
        auto gone = parent.value.unlinkAt(baseNameOf(layout.outOf(id)));
        return !gone.hasError || gone.error.kind == ErrorKind.notFound;
    }

    private bool[string] servedDone;     // BGS12: the actions the record served, done
    private bool finished;               // `finish` ran
    private bool[string] librariesNoted; // BGS12: served producers whose library names a lookup took

    // BGS12: no record is kept for this run, for `why`.
    private void spoil(string why) @safe pure nothrow
    {
        if (recording && !spoiledBy.length)
            spoiledBy = why;
    }

    // BGS12: `f` among the facts this run's keys and lookups rest on, once.
    private void fact(Fact f)
    {
        if (!recording || spoiledBy.length)
            return;
        const k = f.key;
        // BGP7: the running task's, but a probe block's, which a memo of the
        // store's shares between tasks: no task's alone, so every task's.
        // An existence and a listing are answered from memos above them
        // (probe blocks, first-present candidates, ancestors' listings): no
        // task's alone either (BGP7).
        if (!currentTask.length || f.root == FactRoot.store && f.path.startsWith("probes/")
            || f.kind == FactKind.present || f.kind == FactKind.dir || f.kind == FactKind.entries)
            taskless[factSeen.get(k, facts.length)] = true;
        else
            factsOfTask[currentTask] ~= factSeen.get(k, facts.length);
        if (auto i = k in factSeen)
        {
            if (f.byContent)
                listReaders[k][currentTask] = true;
            // A path asked twice (one a run does not memoize) and answered
            // otherwise the second time: no one fact says what the run saw.
            // A directory of the same entries is one, whatever its times say.
            const sameEntries = (f.kind == FactKind.dir || f.kind == FactKind.tree) && facts[*i].digest == f.digest;
            // A probe block written again holds the same bytes, as a list this
            // run wrote holds those it wrote (`Fact.byContent`).
            const sameBytes = f.byContent && facts[*i].byContent && facts[*i].digest == f.digest;
            // The list as this run left it, which its action's hit heads; another
            // action's hit rests on the list it read.
            if (f.byContent && f.path.startsWith("manifests/") && (sameBytes || (k in listReaders) && listReaders[k] == [currentTask: true]))
                facts[*i] = f;
            else if (facts[*i] != f && !sameEntries && !sameBytes)
                spoil(f.path ~ " was seen two ways in one run");
            return;
        }
        factSeen[k] = facts.length;
        if (f.byContent)
            listReaders[k][currentTask] = true;
        facts ~= f;
    }

    private bool[string][string] listReaders; // the tasks that noted each store file's bytes, by its fact's key

    // BGP7: the running task's key or lookup consulted `path` (worktree-
    // relative, or absolute); one ending in `/` consulted all beneath it.
    private void consult(string path) @safe pure nothrow
    {
        if (recording && currentTask.length && !consultQuiet)
            consultedOf[currentTask][path] = true;
    }

    /*
    BGS12: the whole-run record for this run's plan and selection. A run
    that may keep one (not a check, an explanation or a replacement, with
    the cache outside the worktree and the store's clock read) checks the
    record kept under `layout.fastPath`: when it serves every keyed action
    this driver runs and every fact in it still holds, each such action is
    served its recorded result. Otherwise the run looks each up as usual,
    gathering the facts for the record it keeps if it reuses them all.
    */
    private void beginFastPath()
    {
        if (failure.length || layout.check || layout.explain || layout.replaceTasks.length || dropAbsentCandidates
            || cacheShared || !clocked)
            return;
        foreach (own; ownId)
            if (auto a = own.text in planned)
                if (reusable(**a))
                    keyedTasks[own.text] = true;
        if (!keyedTasks.length)
            return;
        const began = MonoTime.currTime;
        size_t factsChecked;
        string partly;
        const why = serveFromRecord(factsChecked, partly);
        // BGP7: all it holds served; a reached action it does not hold starts
        // the recording (`run`).
        if (!why.length && !partly.length)
        {
            stats.fastPath = "served";
            stats.fastPathDetail = text(served.length, " results, ", factsChecked, " facts checked in ",
                (MonoTime.currTime - began).total!"usecs" / 1000.0, " ms: ", stats.fastPathDetail);
            return;
        }
        if (why.length)
        {
            stats.fastPath = "fell back: " ~ why;
            served = null;
            carried = null;
            carriedFacts = null;
            carriedGroups = null;
            carriedGlobal = null;
        }
        else
        {
            // BGP7: the rest are looked up, and the record kept again.
            stats.fastPath = text("served ", served.length, " of ", keyedTasks.length, ", the rest looked up: ",
                partly);
            stats.fastPathDetail = text(factsChecked, " facts checked in ",
                (MonoTime.currTime - began).total!"usecs" / 1000.0, " ms: ", stats.fastPathDetail);
        }
        startRecording();
    }

    // BGS12: gathers the facts this run's keys and lookups rest on, for the
    // record it keeps; BGP7: from the first action the record does not
    // serve, the served ones carrying theirs.
    private void startRecording()
    {
        // What was answered before this noted no fact: asked again, it does.
        digests = null;
        treeDigests = null;
        treesIncomplete = null;
        presentNow = null;
        blockHolds = null;
        firstPresent = null;
        stringPresent = null;
        store.forgetProbes();
        recording = true;
        store.evidence = (string path, const(Stat)* st, scope const(ubyte)[] content) {
            import sparkles.base.hash.blake3 : blake3;

            if (st is null)
                return fact(Fact(FactKind.storeGone, FactRoot.store, path));
            // What the lookup parsed is kept by its bytes too: a flipped bit
            // the stat cannot see changes what the full lookup reads.
            auto f = Fact.identified(FactKind.store, FactRoot.store, path, *st);
            if (content !is null)
            {
                f.digest = blake3(content);
                f.exists = true; // the digest is the content's
            }
            fact(f);
        };
    }

    // BGP7: the digest of `a` as planned: what its key rests on besides the
    // facts its record holds, keyed. A hit for an action planned otherwise since
    // (its arguments, environment, outputs or toolchain) serves nothing.
    private string actionDigest(ref const Action a) @safe
    {
        import std.array : appender;
        import sparkles.base.hash.blake3 : blake3Keyed;

        // Keyed by the store's secret (BGS8): an action's variables may be secret.
        auto w = appender!string;
        w.reserve(8192);
        putAction(w, a);
        return hexOf(blake3Keyed(store.secret, w[])[]);
    }

    // The record's secret field: the digest of the store's secret (BGS8),
    // so a record made under another secret, whose redacted values key
    // otherwise, is no record.
    private string secretDigest() @safe
    {
        import sparkles.base.hash.blake3 : blake3;

        return hexOf(blake3(store.secret[])[]);
    }

    // Serves each keyed action the record holds, whose facts hold (BGP7);
    // says why none, or in `partly` why not all.
    private string serveFromRecord(out size_t checked, out string partly)
    {
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;
        import sparkles.build_graph.fast_path : parseFastRecord;
        import sparkles.build_graph.store : layoutDir;

        auto spanServe = PlanSpan("run: record checked");
        auto mark = MonoTime.currTime;
        string spent;
        void lap(string what)
        {
            const now = MonoTime.currTime;
            spent ~= text(spent.length ? ", " : "", what, " ", (now - mark).total!"usecs" / 1000.0, " ms");
            mark = now;
        }
        scope (exit)
            stats.fastPathDetail = spent;
        const source = store.fastRecord(layout.fastPath);
        if (source is null)
            return "no record is kept for this plan";
        lap("read");
        FastRecord r;
        if (!parseFastRecord(source, r, lists: false))
            return "the record does not parse";
        lap("parsed");
        if (r.key != layout.fastPath || r.toolchain != recordedToolchain() || r.root != layout.root
            || r.cache != layout.cache || r.secret != secretDigest())
            return "the record is another run's";
        if (!r.hits.length)
            return "the record serves no action";
        // BGP7: a hit for an action this run does not run, or no longer runs
        // as planned, serves nothing; the rest may.
        FastHit[] candidates;
        foreach (ref h; r.hits)
            if (h.task in keyedTasks)
                if (r.plan.length && r.plan == layout.planContents
                    || h.action.length && h.action == actionDigest(*planned[h.task]))
                    candidates ~= h;
        if (!candidates.length)
            return "the record serves none of this run's actions as planned";
        // BGS4: every result leased, then no other process's mark on it,
        // before any of it is read.
        string[] keys;
        foreach (ref h; candidates)
            keys ~= h.result;
        if (const k = store.holdAll(keys))
            return "result " ~ k ~ " is marked, or cannot be leased";
        lap("leased");
        // The facts, checked on threads of their own; each thread takes a run
        // of facts, which are sorted by directory, so each opens a directory
        // once. BGP7: each that fails is found; one that is every hit's fails all.
        auto failing = new bool[r.facts.length];
        if (const why = checkFacts(r.facts, checked, null, &lap, failing))
            return why;
        // BGP7: a listing that changed is no more than what probe blocks rest
        // on: each hit's is decided again, on the listings of now. A path found
        // or missing, checked itself, still holds.
        bool relisted;
        foreach (i; r.global)
            if (failing[i])
            {
                if (r.facts[i].kind != FactKind.dir && r.facts[i].kind != FactKind.entries)
                    return r.facts[i].path ~ " changed, which every action's result rests on";
                relisted = true;
            }
        bool blockStands(string probes)
        {
            if (!probes.length)
                return true;
            if (probes == "-")
                return false;
            if (auto known = probes in blocksAgain)
                return *known;
            const block = store.probes(probes);
            bool stable;
            // Decided by listings alone, which the next record notes: a path
            // asked for itself (a link on the way) is noted by no one here.
            const asked = presentAsked;
            const stands = block !is null && probesHold(*block, stable) && stable && presentAsked == asked;
            // Nor is it answered from that block's decisions to another's.
            if (presentAsked != asked)
            {
                firstPresent = null;
                stringPresent = null;
            }
            return blocksAgain[probes] = stands;
        }
        if (relisted)
        {
            candidates = candidates.filter!(h => blockStands(h.probes)).array;
            lap("searched again");
        }
        if (!candidates.length)
            return "a listing changed, and no action the record names holds";
        size_t failed;
        foreach (f; failing)
            failed += f;
        // What each hit rests on, once something failed.
        if (failed)
        {
            FastRecord whole;
            if (!parseFastRecord(source, whole))
                return "the record does not parse";
            FastHit[string] byTask;
            foreach (ref h; whole.hits)
                byTask[h.task] = h;
            foreach (ref h; candidates)
                h = byTask[h.task];
            r = whole;
        }
        auto groupFails = new bool[r.groups.length];
        foreach (g, ref members; r.groups)
            foreach (i; members)
                groupFails[g] = groupFails[g] || failing[i];
        // A hit holds while its facts hold and every keyed producer of its
        // action is served too: a producer looked up may change its key.
        FastHit[string] holding;
        foreach (ref h; candidates)
            if (!h.facts.canFind!(i => failing[i]) && !h.groups.canFind!(g => groupFails[g]))
                holding[h.task] = h;
        bool[string] decided;
        bool serves(string task)
        {
            if (auto d = task in decided)
                return *d;
            decided[task] = false; // a cycle serves nothing
            bool ok = (task in holding) !is null;
            if (ok)
                if (auto a = task in planned)
                    foreach (p; producersOf(**a))
                        if (p in keyedTasks && !serves(p))
                        {
                            ok = false;
                            break;
                        }
            return decided[task] = ok;
        }
        FastHit[] serving;
        // Under the plan it was made by, with every fact held, each of its hits
        // holds: a record holds each hit's keyed producers.
        const whole = !failed && r.plan.length && r.plan == layout.planContents && candidates.length == r.hits.length;
        foreach (ref h; candidates)
            if (whole || serves(h.task))
                serving ~= h;
        if (!serving.length)
        {
            string[] some;
            foreach (i, x; failing)
                if (x && some.length < 3)
                    some ~= r.facts[i].path;
            return text(some.join(", "), failed > some.length ? ", …" : "", " changed, and no action the record names holds");
        }
        lap("decided");
        // BGS6: the sample of hits a lookup would rehash, drawn as it draws
        // it, and rehashed beside the run by a few threads; a sampled action
        // waits for its own when it is reached (`awaitSample`).
        {
            auto s = new Sampler(layout.cache ~ "/build/" ~ layoutDir);
            foreach (ref h; serving)
                if (store.sampledHit())
                    s.add(h.task, h.result, h.outputsDigest);
            s.start(4);
            sampler = s;
        }
        foreach (ref h; serving)
        {
            served[h.task] = h;
            // What a consumer's key holds, should one be looked up after all.
            outputsDigestOf[h.task] = h.outputsDigest;
        }
        // BGP7: what the next record keeps of this one.
        carried = serving;
        carriedSource = failed ? null : source;
        carriedFacts = r.facts;
        carriedGroups = r.groups;
        // A listing that changed is noted as it is now, when the record is kept.
        carriedGlobal = r.global.filter!(i => !failing[i]).array;
        linkServed(serving);
        lap("linked");
        if (serving.length < candidates.length || relisted)
        {
            string[] some;
            foreach (i, x; failing)
                if (x && some.length < 3)
                    some ~= r.facts[i].path;
            partly = text(failed ? text(some.join(", "), failed > some.length ? ", …" : "", " changed, ") : "",
                keyedTasks.length - serving.length, " actions not served");
        }
        return null;
    }

    private size_t presentAsked;         // the paths asked for themselves, not read in a listing
    private bool[string] blocksAgain; // BGP7: each probe block decided again this run, by its digest
    private bool[string] linkedEarly; // BGS12: the served actions whose links `linkServed` made

    /*
    BGS12: links each served action's output directory to its recorded
    result now, on threads of their own, so reaching one has nothing left
    to do; a sampled one is linked once its rehash ends (BGS6), and one whose
    link fails here is linked when it is reached, as `adopt` links a hit.
    */
    private void linkServed(const FastHit[] hits)
    {
        import core.thread : Thread;
        import std.algorithm.sorting : sort;
        import std.parallelism : totalCPUs;

        static struct Job
        {
            string task, parent, name, target;
            bool made;
        }
        Job[] jobs;
        foreach (ref h; hits)
        {
            if (sampler !is null && sampler.has(h.task))
                continue;
            auto a = h.task in planned;
            if (a is null)
                continue;
            const name = layout.outOf((**a).id);
            jobs ~= Job(h.task, layout.runDirectory[layout.cache.length + 1 .. $] ~ "/" ~ relativeToRun(parentOf(name)),
                baseNameOf(name), linkTo(name).replace("{}", h.result));
        }
        if (!jobs.length)
            return;
        // By directory, so a thread opens each once.
        jobs.sort!((ref a, ref b) => a.parent < b.parent || a.parent == b.parent && a.name < b.name);
        enum perThread = 64;
        const most = totalCPUs < 8 ? totalCPUs : 8;
        const want = jobs.length / perThread;
        const threads = want < 1 ? 1 : want > most ? most : want;
        static Thread worker(Job[] part, string cache)
        {
            return new Thread({
                import core.lifetime : move;
                import sparkles.base.vfs.handles : ambientAuthority, Dir, openRoot;
                import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
                import sparkles.event_horizon.sys : BlockingVfs;

                auto vfs = new BlockingVfs;
                auto top = openRoot!(Rights.all)(vfs, cache, ambientAuthority(),
                    ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
                if (top.hasError)
                    return;
                Dir!(BlockingVfs, Rights.all) dir;
                string at;
                bool open;
                foreach (ref j; part)
                {
                    if (!open || at != j.parent)
                    {
                        auto made = top.value.walkAll(j.parent);
                        open = !made.hasError;
                        if (!open)
                            continue;
                        dir = move(made.value);
                        at = j.parent;
                    }
                    j.made = !dir.symlinkAt(j.name, j.target).hasError;
                }
            });
        }
        // Every thread started is joined, however this ends; a run of links
        // no thread could take is made as each action is reached.
        Thread[] running;
        scope (exit)
            joinAll(running);
        foreach (t; 0 .. threads)
        {
            try
                running ~= worker(jobs[jobs.length * t / threads .. jobs.length * (t + 1) / threads], layout.cache).start();
            catch (Exception)
                break;
        }
        // The links a thread made before it failed are counted too: they are
        // there, and must go if their actions are not served.
        cast(void) joinAll(running);
        foreach (ref j; jobs)
            if (j.made)
                linkedEarly[j.task] = true;
    }

    private Sampler sampler; // BGS6's sample of the hits a record serves, once it serves

    // Whether the sampled hit `task`, if it is one, matches its record, once
    // its rehash ends; true for a hit not sampled.
    private bool awaitSample(string task) => sampler is null || sampler.matches(task);

    /*
    BGS12: why one of `facts` no longer holds, or why `alongside` (run on
    this thread meanwhile) says no; null when all hold. The facts are split
    into runs, each checked on a thread of its own through roots of its own,
    the first that fails stopping the rest. `checked` counts what was read.
    */
    private string checkFacts(const Fact[] facts, out size_t checked, scope string delegate() alongside,
        scope void delegate(string) lap = null, bool[] failing = null)
    {
        import core.atomic : atomicLoad, atomicStore;
        import core.thread : Thread;
        import std.parallelism : totalCPUs;
        import sparkles.build_graph.store : layoutDir;

        enum perThread = 512;
        const most = totalCPUs < 8 ? totalCPUs : 8;
        const want = facts.length / perThread;
        const threads = want < 1 ? 1 : want > most ? most : want;
        auto why = new string[threads];
        auto counted = new size_t[threads];
        shared bool stop;
        const storeDir = layout.cache ~ "/build/" ~ layoutDir;
        const root = layout.root;
        // A function of its own, so each thread's delegate holds its own run.
        static Thread worker(const Fact[] part, string root, string storeDir, string* why, size_t* counted,
            bool[] failing,
            shared(bool)* stop)
        {
            return new Thread({
                FactChecker c;
                if (const e = c.open(root, storeDir))
                {
                    *why = e;
                    atomicStore(*stop, true);
                    return;
                }
                foreach (k, ref f; part)
                {
                    if (atomicLoad(*stop))
                        return;
                    ++*counted;
                    if (const w = c.fails(f))
                    {
                        // BGP7: each that fails, when the caller asks.
                        if (failing !is null)
                        {
                            failing[k] = true;
                            continue;
                        }
                        *why = w;
                        atomicStore(*stop, true);
                        return;
                    }
                }
            });
        }
        // Every thread started is joined, however this ends: they write to
        // this frame.
        Thread[] running;
        scope (exit)
        {
            atomicStore(stop, true);
            joinAll(running);
        }
        foreach (t; 0 .. threads)
        {
            try
                running ~= worker(facts[facts.length * t / threads .. facts.length * (t + 1) / threads], root,
                    storeDir, &why[t], &counted[t],
                    failing is null ? null : failing[facts.length * t / threads .. facts.length * (t + 1) / threads],
                    &stop).start();
            catch (Exception)
                return "a thread to check the record's facts cannot start";
        }
        string beside = alongside is null ? null : alongside();
        if (lap !is null)
            lap(text("sampled (", threads, " threads)"));
        if (beside.length)
            atomicStore(stop, true);
        if (joinAll(running))
            return "a thread checking the record's facts failed";
        if (lap !is null)
            lap("facts");
        foreach (n; counted)
            checked += n;
        foreach (w; why)
            if (w.length)
                return w;
        return beside;
    }

    // BGS12: keeps the record of a run that reused every keyed action this
    // driver runs, with every fact its keys and lookups rested on; says why
    // not otherwise.
    private void keepFastRecord()
    {
        if (!recording)
            return;
        auto spanKeep = PlanSpan("run: record kept");
        const keepBegan = MonoTime.currTime;
        scope (exit)
            stats.fastPathDetail ~= text("; kept in ", (MonoTime.currTime - keepBegan).total!"usecs" / 1000.0, " ms");
        if (!hits.length && !servedDone.length)
            spoil("no keyed action was reused");
        if (spoiledBy.length)
        {
            stats.fastPath ~= "; not recorded: " ~ spoiledBy;
            return;
        }
        bool[string] unvouched; // the tasks no record serves (`vouchedRead`)
        // The run directory's paths a key read or a lookup asked for: each a
        // reused producer's, a read one an output its record holds; the
        // producer's recorded entry then settles it (its `out/` by identity).
        {
            // BGP7: the action in whose output directory `p` lies.
            string[string] ownerOf;
            foreach (t, a; planned)
                ownerOf["$RUN/out/" ~ RunLayout.idPath((*a).id) ~ "/"] = t;
            string ownerIn(string p)
            {
                foreach (i; "$RUN/out/".length .. p.length)
                    if (p[i] == '/')
                        if (auto o = p[0 .. i + 1] in ownerOf)
                            return *o;
                auto o = (p ~ "/") in ownerOf;
                return o is null ? null : *o;
            }
            // The producers of `task`, theirs, and so on: what serving it
            // requires to be served too.
            bool[string][string] reachOf;
            bool[string] reach(string task)
            {
                if (auto known = task in reachOf)
                    return *known;
                bool[string] all;
                void add(string t)
                {
                    if (auto a = t in planned)
                        foreach (p; producersOf(**a))
                            if (p !in all)
                            {
                                all[p] = true;
                                add(p);
                            }
                }
                add(task);
                return reachOf[task] = all;
            }
            // Whether the producer rule vouches for `task`'s read of `p`: the
            // owner is one of its producers. Otherwise the record would serve
            // it against another's outputs, so it holds no hit for `task`; a
            // read that is no task's spoils it whole.
            bool vouchedRead(string p, string task)
            {
                const owner = ownerIn(p);
                if (!task.length || !owner.length)
                {
                    spoil("a key reads " ~ p ~ ", which no reused result records");
                    return false;
                }
                if (owner in reach(task))
                    return true;
                unvouched[task] = true;
                return false;
            }
            // The reused producer whose directory holds `p`, and the rest.
            bool split(string p, out bool[string]* outputs, out string rest)
            {
                if (p.canFind("/./") || p.canFind("/../") || p.endsWith("/..") || p.endsWith("/."))
                    return false;
                foreach (i; "$RUN/out/".length .. p.length)
                    if (p[i] == '/')
                        if (auto o = p[0 .. i + 1] in hitOutputs)
                        {
                            outputs = o;
                            rest = p[i + 1 .. $];
                            return true;
                        }
                // The directory itself.
                if (auto o = (p ~ "/") in hitOutputs)
                {
                    outputs = o;
                    return true;
                }
                return false;
            }
            // A served producer's outputs, for the reads beneath them.
            foreach (paths; [runReads, runProbes.map!(q => q.path).array])
                foreach (p; paths)
                {
                    const owner = ownerIn(p);
                    if (!owner.length || owner !in servedDone || owner !in served)
                        continue;
                    const dir = "$RUN/out/" ~ RunLayout.idPath((*planned[owner]).id) ~ "/";
                    if (dir in hitOutputs)
                        continue;
                    if (auto r = store.publishedRecord(served[owner].result))
                    {
                        bool[string] names;
                        foreach (ref o; r.outputs)
                            names[o.path] = true;
                        hitOutputs[dir] = names;
                        hitKeyOf[dir] = served[owner].result;
                    }
                }
            bool[string]* outputs;
            string rest;
            foreach (k, p; runReads)
                if (vouchedRead(p, runReadTasks[k]) && split(p, outputs, rest) && rest !in *outputs)
                    spoil("a key reads " ~ p ~ ", which no reused result records");
            foreach (k, ref q; runProbes)
            {
                // As the store's entry for it answers now, which must be as the
                // lookup found it: the result's own path, by identity or absence.
                // One of an action not looked up and reused this run: served
                // from the record, which settles it, or dropped with its readers.
                if (!vouchedRead(q.path, runProbeTasks[k]))
                    continue;
                if (!split(q.path, outputs, rest))
                {
                    // Nothing says what it found: no hit of the record.
                    unvouched[runProbeTasks[k]] = true;
                    continue;
                }
                const prefix = q.path[0 .. $ - rest.length];
                const at = "results/" ~ hitKeyOf[prefix.length && prefix[$ - 1] == '/' ? prefix : prefix ~ "/"] ~ "/out"
                    ~ (rest.length ? "/" ~ rest : "");
                Stat st;
                bool missing;
                if (!store.entryStat(at, st, missing) && !missing)
                    spoil("a lookup asks for " ~ q.path ~ ", which cannot be read");
                else if (missing == q.found)
                    spoil("a lookup found " ~ q.path ~ " otherwise than its result holds it");
                else
                    fact(missing ? Fact(FactKind.storeGone, FactRoot.store, at)
                        : Fact.identified(FactKind.store, FactRoot.store, at, st));
            }
            if (spoiledBy.length)
            {
                stats.fastPath ~= "; not recorded: " ~ spoiledBy;
                return;
            }
        }
        // The listings this run read (BGK2), by identity; one its directory's
        // identity does not vouch for (too recent, or on another file system)
        // by its entries' names and kinds as it was listed, so an entry that
        // became a directory changes it.
        listings.eachCurrent((string rootName, string dir, ulong device, ulong inode, long mtime, long ctime,
            bool vouched, const(EntryKind)[string] kinds) {
            const root = rootName == "/" ? FactRoot.system : FactRoot.worktree;
            const path = root == FactRoot.system ? "/" ~ dir : dir;
            if (vouched && clocked && device == clockDevice)
            {
                Fact f = Fact(FactKind.dir, root, path);
                f.device = device;
                f.inode = inode;
                f.mtime = mtime;
                f.ctime = ctime;
                f.digest = entriesDigest(kinds);
                fact(f);
            }
            else
            {
                Fact f = Fact(FactKind.entries, root, path);
                f.digest = entriesDigest(kinds);
                fact(f);
            }
        });
        if (spoiledBy.length)
        {
            stats.fastPath ~= "; not recorded: " ~ spoiledBy;
            return;
        }
        // BGP7: the record's hits served this run, done, with the facts they
        // rest on (each held this run), beside the hits this run looked up.
        // A hit's facts are its own (noted while its key and lookup ran) and
        // its groups': each group a path its key or lookup consulted, which a
        // memo may have answered, with every fact at or beneath it.
        size_t[][] groups;
        size_t[] global;             // the facts that are every hit's
        size_t[string] groupOf;      // by consulted path
        size_t[size_t] carriedGroupAt; // by a carried group's index in the record
        FastHit[] all;
        if (carriedSource.length)
        {
            // What the served hits rest on, read only now that it is kept again.
            import sparkles.build_graph.fast_path : parseFastRecord;

            FastRecord r;
            if (!parseFastRecord(carriedSource, r))
                return spoil("the record served does not parse");
            FastHit[string] byTask;
            foreach (ref h; r.hits)
                byTask[h.task] = h;
            foreach (ref h; carried)
                h = byTask[h.task];
            carriedGroups = r.groups;
        }
        foreach (ref h; carried)
            if (h.task in servedDone)
            {
                FastHit c = h;
                c.facts = null;
                c.groups = null;
                size_t[] noted(const size_t[] xs)
                {
                    size_t[] out_;
                    foreach (i; xs)
                    {
                        const f = carriedFacts[i];
                        const k = f.key;
                        fact(f);
                        const seen = k in factSeen;
                        if (seen is null)
                            return out_; // spoiled
                        out_ ~= *seen;
                    }
                    return out_;
                }
                // Its hit's, not every hit's, though no task notes it now.
                currentTask = h.task;
                scope (exit)
                    currentTask = null;
                c.facts = noted(h.facts);
                foreach (g; h.groups)
                {
                    if (g !in carriedGroupAt)
                    {
                        carriedGroupAt[g] = groups.length;
                        groups ~= noted(carriedGroups[g]);
                    }
                    c.groups ~= carriedGroupAt[g];
                }
                all ~= c;
            }
        // The facts the record held for every hit, which held: again so.
        if (all.length)
            foreach (i; carriedGlobal)
                fact(carriedFacts[i]);
        if (spoiledBy.length)
        {
            stats.fastPath ~= "; not recorded: " ~ spoiledBy;
            return;
        }
        {
            import std.algorithm.sorting : sort;
            import std.range : assumeSorted;

            static struct ByPath
            {
                string path;
                size_t index;
            }
            ByPath[] byPath;
            foreach (i, ref f; facts)
                if (f.root != FactRoot.store && f.kind != FactKind.present && f.kind != FactKind.dir
                    && f.kind != FactKind.entries)
                    byPath ~= ByPath(f.path, i);
            byPath.sort!((a, b) => a.path < b.path);
            auto sorted = byPath.assumeSorted!((a, b) => a.path < b.path);
            // The group of the consulted path `p`, made once.
            size_t groupFor(string p)
            {
                if (auto g = p in groupOf)
                    return *g;
                size_t[] found;
                foreach (ref e; sorted.equalRange(ByPath(p, 0)))
                    found ~= e.index;
                if (p.length && p[$ - 1] == '/')
                    foreach (ref e; sorted.upperBound(ByPath(p, 0)).release)
                    {
                        if (!e.path.startsWith(p))
                            break;
                        found ~= e.index;
                    }
                groupOf[p] = groups.length;
                groups ~= found;
                return groups.length - 1;
            }
            foreach (task, paths; consultedOf)
                foreach (p, _; paths)
                    cast(void) groupFor(p);
            foreach (ref h; hits)
            {
                FastHit c = h;
                c.facts = factsOfTask.get(h.task, null);
                bool[size_t] mine;
                foreach (p, _; consultedOf.get(h.task, null))
                {
                    const g = groupFor(p);
                    if (g !in mine && groups[g].length)
                    {
                        mine[g] = true;
                        c.groups ~= g;
                    }
                }
                all ~= c;
            }
            // A hit whose producer the record does not hold may be keyed
            // otherwise next time: it goes, and every hit that rests on it.
            bool[string] kept;
            foreach (ref h; all)
                if (h.task !in unvouched)
                    kept[h.task] = true;
            for (bool dropped = true; dropped;)
            {
                dropped = false;
                foreach (ref h; all)
                    if (h.task in kept)
                        if (auto a = h.task in planned)
                            foreach (p; producersOf(**a))
                                if (p in keyedTasks && p !in kept)
                                {
                                    kept.remove(h.task);
                                    dropped = true;
                                    break;
                                }
            }
            if (!kept.length)
            {
                stats.fastPath ~= "; not recorded: no action's result is held";
                return;
            }
            // The facts and groups kept: each a kept hit rests on, and each
            // fact that is every hit's.
            bool[size_t] keep, keepGroup;
            foreach (ref h; all)
                if (h.task in kept)
                {
                    foreach (i; h.facts)
                        keep[i] = true;
                    foreach (g; h.groups)
                        if (g !in keepGroup)
                        {
                            keepGroup[g] = true;
                            foreach (i; groups[g])
                                keep[i] = true;
                        }
                }
            foreach (i, _; taskless)
                keep[i] = true;
            // By root and directory, so a check opens each directory once.
            static string dirOf(ref const Fact f) @safe pure nothrow @nogc
            {
                const p = f.kind == FactKind.file ? f.target : f.path;
                size_t slash = p.length;
                while (slash > 0 && p[slash - 1] != '/')
                    --slash;
                return slash ? p[0 .. slash - 1] : "";
            }
            size_t[] order = keep.keys;
            order.sort!((x, y) {
                const a = &facts[x], b = &facts[y];
                return a.root < b.root || a.root == b.root && (dirOf(*a) < dirOf(*b)
                    || dirOf(*a) == dirOf(*b) && a.path < b.path);
            });
            size_t[size_t] at;
            Fact[] ordered;
            foreach (i; order)
            {
                at[i] = ordered.length;
                ordered ~= facts[i];
            }
            size_t[] remapped(const size_t[] xs)
            {
                bool[size_t] seen;
                size_t[] ys;
                foreach (i; xs)
                    if (i !in seen)
                    {
                        seen[i] = true;
                        ys ~= at[i];
                    }
                ys.sort();
                return ys;
            }
            size_t[size_t] groupAt;
            size_t[][] keptGroups;
            foreach (g; keepGroup.keys.sort.release)
            {
                groupAt[g] = keptGroups.length;
                keptGroups ~= remapped(groups[g]);
            }
            FastHit[] recorded;
            foreach (ref h; all)
                if (h.task in kept)
                {
                    FastHit c = h;
                    c.facts = remapped(h.facts);
                    c.groups = null;
                    foreach (g; h.groups)
                        c.groups ~= groupAt[g];
                    c.groups.sort();
                    recorded ~= c;
                }
            hits = recorded;
            facts = ordered;
            groups = keptGroups;
            foreach (i, _; taskless)
                global ~= at[i];
            global.sort();
        }
        FastRecord r;
        r.key = layout.fastPath;
        r.toolchain = recordedToolchain();
        r.root = layout.root;
        r.cache = layout.cache;
        r.secret = secretDigest();
        r.plan = layout.planContents;
        r.hits = hits;
        r.facts = facts;
        r.groups = groups;
        r.global = global;
        if (!writable(r))
        {
            stats.fastPath ~= "; not recorded: a path holds a tab or a line break";
            return;
        }
        store.keepFastRecord(layout.fastPath, r.text);
        stats.fastPath ~= "; recorded";
    }

    /**
    Runs `ctx`'s action (the executor's entry point). With a store, a
    keyed action is looked up first, when the executor admits it (BGS4): a
    hit links its output directory to the published result and runs
    nothing; a miss runs, and a success is published.
    */
    TaskOutcome run(ref TaskContext!Sched ctx)
    {
        import sparkles.build_primitives.task.model : CancelReason, Cancelled, FailureReason, Failed, OutputStream,
            Succeeded;

        if (failure.length)
            return TaskOutcome(Failed(FailureReason.contract));
        const id = ownId.get(ctx.node.id.text, ctx.node.id);
        auto a = id.text in planned;
        const kind = a !is null ? text((*a).kind) : "action";
        foreach (n; fastNotices)
            ctx.notice(n);
        fastNotices = null;
        // BGS12: a run the whole-run record serves links each keyed action
        // to its recorded result. One whose link fails, and every action
        // after it, is looked up: what was linked rests on facts that held.
        const isKeyed = (id.text in keyedTasks) !is null;
        if (isKeyed)
            ++reachedKeyed;
        // BGP7: a keyed action the record does not serve is looked up; the
        // record serves only actions whose producers it serves too.
        if (isKeyed && served.length && !recording && id.text !in served)
            startRecording();
        bool rehashHit; // BGS6: this lookup rehashes its hit, whatever the sample
        // A sampled hit looked up after the record stopped serving keeps its
        // sample's verdict: one that did not match is rehashed by its lookup.
        if (fastBroken && sampler !is null && sampler.has(id.text) && !sampler.matches(id.text))
            rehashHit = true;
        if (!fastBroken)
            if (auto h = id.text in served)
            {
                stats.declaredKeys[id.text] = h.declared;
                // BGS6: a sampled hit that does not match its record is
                // looked up, and the lookup's rehash moves it to `trash/`.
                if (!awaitSample(id.text))
                {
                    breakFast(id.text ~ ", whose sampled result does not match its record");
                    rehashHit = true;
                }
                else if (id.text in linkedEarly || linkResult(id, h.result))
                {
                    ctx.reused();
                    stats.count(kind, true);
                    stats.resultKeys[id.text] = h.result;
                    servedDone[id.text] = true;
                    return TaskOutcome(Succeeded());
                }
                else
                    breakFast(id.text ~ ", which could not be linked");
            }
        // A link made early for an action now looked up goes first: the lookup
        // decides where its output directory leads.
        if (fastBroken && id.text in linkedEarly)
        {
            // Forgotten only once gone: the run's end tries again.
            if (unlinkEarly(id))
                linkedEarly.remove(id.text);
            else
            {
                ctx.output(OutputStream.stderr, "cannot remove the link made for it early (BGS12)");
                return TaskOutcome(Failed(FailureReason.contract));
            }
        }
        // What an ordinary hit on each served producer would have noted: the
        // library names its record holds (BGK9), for this action's key.
        if ((fastBroken || recording) && a !is null)
            foreach (p; producersOf(**a))
                if (auto h = p in served)
                    if (p in servedDone && p !in librariesNoted)
                    {
                        librariesNoted[p] = true;
                        if (auto pa = p in planned)
                            if (auto r = store.publishedRecord(h.result))
                                noteLibraries((**pa).id, *r);
                    }
        // Directories are opened anew for each action: one replaced meanwhile
        // is seen by the next, as a path looked up whole would be.
        foreach (ref held; heldDirectories)
            held.path = null;
        string declared, preimage;
        if (stored && a !is null && reusable(**a))
        {
            // BGP7: what building the key reads is this task's.
            currentTask = id.text;
            scope (exit)
                currentTask = null;
            auto spanKey = PlanSpan("run: keys");
            if (declaredPreimage(**a, preimage))
                declared = declaredKeyOf(preimage);
        }
        if (declared.length)
            stats.declaredKeys[id.text] = declared;
        else if (isKeyed)
            spoil(id.text ~ " has no declared key");
        if (layout.explain)
            return explainOnly(id, a is null ? null : *a, declared, preimage);
        const(ResultRecord)* checked;
        string missed = declared.length ? null : "it has no declared key";
        // BGS9: checked actions run with their own lookup bypassed.
        const checking = layout.check && (layout.checkTasks.length == 0 || layout.checkTasks.canFind(id.text));
        const replacing = layout.replaceTasks.canFind(id.text);
        // BGS6: a corrupt entry a lookup moved to `trash/` is a notice.
        bool keyedConservatively; // the hit, a failure under its BGK6 key
        bool lookupUnsettled; // the lookup met a corrupt or unreadable entry (not a mark)
        bool lookupCut; // the hit came through unread bodies (BGK10)
        string wantedKey; // with a check: the one result it compares, whatever else matches first
        const(ResultRecord)* lookupReporting()
        {
            const sample = store.hashSample;
            if (rehashHit)
                store.hashSample = 1;
            store.brokenSeen = false;
            // BGP7: what the lookup reads is this task's; it parks no fiber.
            const(ResultRecord)* r;
            {
                currentTask = id.text;
                scope (exit)
                    currentTask = null;
                auto spanLookup = PlanSpan("run: lookups");
                r = lookup(**a, declared, keyedConservatively, lookupCut, wantedKey, checking);
            }
            store.hashSample = sample;
            lookupUnsettled = store.brokenSeen;
            // Taken before any notice: delivering one can park this fiber
            // while another task looks up.
            const discarded = store.discarded;
            store.discarded = null;
            if (store.unsettled)
            {
                spoil("the lookup of " ~ id.text ~ " met a mark, a lease it could not make or a corrupt entry");
                store.unsettled = false;
            }
            foreach (d; discarded)
                ctx.notice(d);
            return r;
        }
        if (declared.length && checking)
        {
            const expected = layout.checkKeys.get(id.text, null);
            wantedKey = expected;
            checked = lookupReporting();
            // A task the checked run has no result of has nothing to compare.
            if (checked !is null && layout.checkKeys.length && checked.resultKey != expected)
                checked = null; // another input's result: not this check's
        }
        else if (declared.length && !replacing)
        {
            if (auto hit = lookupReporting())
                if (adopt(id, *hit))
                {
                    ctx.reused();
                    if (lookupCut)
                        stats.cutOff ~= id.text;
                    stats.count(kind, true);
                    stats.resultKeys[id.text] = hit.resultKey;
                    if (hit.status == 0)
                    {
                        if (recording && !keyedConservatively)
                        {
                            hits ~= FastHit(id.text, declared, hit.resultKey, hit.outputsDigest, actionDigest(**a),
                                probes: lookupProbes);
                            bool[string] outputs;
                            foreach (ref o; hit.outputs)
                                outputs[o.path] = true;
                            hitOutputs["$RUN/out/" ~ RunLayout.idPath(id) ~ "/"] = outputs;
                            hitKeyOf["$RUN/out/" ~ RunLayout.idPath(id) ~ "/"] = hit.resultKey;
                        }
                        else
                            spoil(id.text ~ " was served a failure's key");
                        return TaskOutcome(Succeeded());
                    }
                    spoil(id.text ~ " replays a failure");
                    // BGA9: a deterministic failure is replayed, not recompiled.
                    string log;
                    if (readAll(cacheRoot, inCache(relativeToRun(layout.outOf(id))) ~ "/output.log", log))
                    {
                        import std.string : lineSplitter;

                        foreach (l; log.lineSplitter)
                            ctx.output(OutputStream.stderr, l);
                    }
                    // BGK6: the line that explained it when it ran, which the
                    // driver wrote after the compiler's output was kept.
                    if (keyedConservatively)
                        ctx.output(OutputStream.stderr, conservativeFailure);
                    return TaskOutcome(Failed(FailureReason.exitStatus, hit.status));
                }
            // BGS5: a result only its digest record holds serves its
            // consumers' keys; its bytes are made when one that misses needs
            // them.
            // BGP7: it is no hit of the record's; those that rest on it go too.
            // A sampled result that did not match runs: its digest record
            // would serve no bytes (BGS6, BGS12).
            // Nor does one whose published entry the lookup found corrupt or
            // could not read (BGS6): the action runs and publishes in its place.
            // A digest record serves a success only.
            // BGP7: what this reads is this task's.
            const(ResultRecord)* r;
            {
                currentTask = id.text;
                scope (exit)
                    currentTask = null;
                r = rehashHit || lookupUnsettled ? null : recordedResult(**a, declared);
            }
            if (r !is null && r.status == 0)
            {
                ctx.reused();
                recorded[id.text] = Recorded(declared, preimage);
                outputsDigestOf[id.text] = r.outputsDigest;
                noteLibraries(id, *r);
                stats.count(kind, true);
                stats.miss("record-served");
                ctx.output(OutputStream.stderr, "served from its digest record (BGS5)");
                return TaskOutcome(Succeeded());
            }
            // BGS8: every miss is classified and explained.
            string[2] miss;
            {
                currentTask = id.text; // BGP7: what this reads is this task's
                scope (exit)
                    currentTask = null;
                miss = explainMiss(**a, declared, preimage);
            }
            stats.miss(miss[0]);
            stats.missExplained[id.text] = miss[0] ~ ": " ~ miss[1];
            ctx.output(OutputStream.stderr, "miss (" ~ miss[0] ~ "): " ~ miss[1]);
            missed = miss[0] ~ ": " ~ miss[1];
        }
        else if (replacing)
            missed = "it is being replaced";
        // CIC12: a required hit that would execute fails before it starts.
        if (layout.requireCached.canFind(kind) && !checking)
        {
            ctx.output(OutputStream.stderr, "a stored result is required (--require-cached " ~ kind ~ "), "
                ~ "and it would execute: " ~ missed);
            return TaskOutcome(Failed(FailureReason.contract));
        }
        // TDM7: the action's claim is charged only now, as it executes; its
        // lookup held none of it.
        if (!ctx.execute())
            return TaskOutcome(Cancelled(CancelReason.interrupted));
        bool keyStale;
        if (stored && a !is null)
            if (const why = materializeInputs(**a, (string m) => ctx.notice(m), (string m) => ctx.output(OutputStream.stderr, m),
                    keyStale))
            {
                ctx.output(OutputStream.stderr, why);
                return TaskOutcome(Failed(FailureReason.contract));
            }
        // BGS5: a producer made from its digest record that made other bytes
        // changed this action's inputs after its key was built: it runs, and
        // publishes nothing under that key.
        if (!makeDirectories(id))
            return TaskOutcome(Failed(FailureReason.contract));
        const began = MonoTime.currTime;
        auto outcome = process.run(ctx);
        stats.wallTimes[id.text] = MonoTime.currTime - began;
        {
            // CIC23: what it needed, from an action that ran to its end or to
            // its own limit; one that failed early, timed out or was stopped
            // peaked short of it. One killed by SIGKILL, which no part of a
            // run sends but the kernel's OOM killer at the run's scope, needed
            // at least what it reached: recorded as a kill, so the next run
            // predicts it and limits it at twice that.
            const rec = &process.record(ctx.task);
            {
                import sparkles.build_primitives.task.process : cpuOf;

                stats.cpuTimes[id.text] = cpuOf(rec.usage);
            }
            const ok = outcome.match!((ref Succeeded _) => true, (ref _) => false);
            enum sigkill = 9; // POSIX's number; no other system reports it
            // Only one on a kind's default: a measured prediction already
            // learns from its own limit, and a kill no OOM sent must not
            // raise it for good.
            const sigkilled = !ctx.node.resources.memoryMeasured && outcome.match!(
                (ref Failed f) => f.reason == FailureReason.signal && f.status == sigkill, (ref _) => false);
            const killed = rec.memoryLimitKilled || sigkilled;
            const reached = rec.usage.peakCgroupMemoryBytes > rec.usage.peakRssBytes
                ? rec.usage.peakCgroupMemoryBytes : rec.usage.peakRssBytes;
            // A victim of the scope may have been killed early, beside a
            // larger one: what it reached is a lower bound, and its next
            // prediction is at least twice the one it ran under.
            const doubled = ctx.node.resources.memoryBytes > ulong.max / 2 ? ulong.max
                : 2 * ctx.node.resources.memoryBytes;
            const peak = rec.memoryLimitKilled ? rec.memoryLimit
                : sigkilled && doubled > reached ? doubled : reached;
            if (peak && (ok || killed))
            {
                const key = memoryIdentity(ownId.get(id.text, id).text);
                auto known = key in stats.memoryPeaks;
                // Within a run two actions of one identity are variants (a
                // coverage compile and its plain fallback), not a retry: a
                // kill stands over a success, and of two of a kind the larger
                // (ci CIC23). Across runs a success replaces a kill.
                const mine = MemoryPeak(peak, killed, !rec.memoryLimitKilled && sigkilled);
                stats.memoryPeaks[key] = !known ? mine
                    : killed != known.killed ? (killed ? mine : *known)
                    : peak > known.bytes ? mine : *known;
            }
        }
        stats.startedAt[id.text] = began;
        stats.succeeded[id.text] = outcome.match!((ref Succeeded _) => true, (ref _) => false);
        stats.count(kind, false);
        stats.executedTasks ~= id.text;
        // BGA9: what an ending publishes. A success; a compile, archive or
        // link that exited on its own with any status; never an action ended
        // by a signal, a timeout or a cancellation.
        int status = -1;
        outcome.match!(
            (ref Succeeded _) { status = 0; },
            (ref Failed f) { if (f.reason == FailureReason.exitStatus) status = f.status; },
            (ref _) {});
        if (status == 0 && a !is null)
            // BGA3: exiting zero without a declared output is a failure.
            foreach (ref o; (*a).outputs)
                if (!o.tree && statPath(run_, relativeToRun(layout.outOf(id)) ~ "/" ~ o.path).hasError)
                {
                    ctx.output(OutputStream.stderr, "exited zero without its declared output " ~ o.path);
                    return TaskOutcome(Failed(FailureReason.contract));
                }
        const buildKind = a !is null && ((*a).kind == ActionKind.compile || (*a).kind == ActionKind.archive
            || (*a).kind == ActionKind.link);
        if (!stored || status < 0 || (status > 0 && !buildKind))
            return outcome;
        // The diagnostics a hit replays (BGA7): output the driver kept in
        // memory, unspilled, goes to the result's `output.log`.
        {
            const log = relativeToRun(layout.outOf(id)) ~ "/output.log";
            if (statPath(run_, log).hasError)
            {
                string text_;
                foreach (ref l; process.record(ctx.task).output.tail)
                    text_ ~= l.text ~ (l.unterminated ? "" : "\n");
                auto dir = run_.walk(relativeToRun(layout.outOf(id)));
                if (text_.length && !dir.hasError)
                    cast(void) dir.value.writeFileAtomic("output.log", text_);
            }
        }

        ResultRecord record;
        record.task = id.text;
        record.toolchain = a is null ? layout.toolchain : toolchainOf(**a);
        record.declaredKey = declared;
        record.status = status;
        record.outputs = outputsOf(id);
        outputsDigestOf[id.text] = record.outputsDigest;
        noteLibraries(id, record);
        if (checking)
        {
            // Cold and unshared: compared, never published (BGS9).
            if (checked !is null)
            {
                const differing = differences(*checked, record);
                // Copied: the lookups after it reuse their record.
                const key = checked.resultKey.idup;
                wantedKey = key;
                // An input that changed while the action ran makes it another
                // result's: nothing is compared, and nothing is removed.
                if (differing.length)
                {
                    // What this run read before it is no answer to that.
                    forgetReads();
                    string nowPreimage;
                    declared = declaredPreimage(**a, nowPreimage) ? declaredKeyOf(nowPreimage) : null;
                    const again = declared.length ? lookupReporting() : null;
                    if (again is null || again.resultKey != key)
                    {
                        ctx.notice("not compared: its inputs changed while it ran");
                        return outcome;
                    }
                }
                stats.compared[id.text] = key;
                if (differing.length)
                {
                    stats.miss("nondeterministic");
                    string[] held;
                    const gone = store.remove((ref const ResultRecord r) => r.resultKey == key,
                        (string h) => holderRuns(h), held).canFind(key);
                    (gone ? stats.suspects : stats.suspectsKept) ~= key;
                    // On disk before it is said: a check stopped now has told
                    // its caller what to remove.
                    if (!gone && layout.suspects.length)
                        (() @trusted {
                            import std.file : append;

                            try
                                append(layout.suspects, key ~ "\n");
                            catch (Exception e)
                                ctx.notice("cannot record the differing result: " ~ e.msg);
                        })();
                    ctx.output(OutputStream.stderr, "nondeterministic: result " ~ key ~ " differs in " ~ differing
                        ~ (gone ? "; removed" : held.length ? "; not removed: a live lease holds it"
                            : "; not removed"));
                    // An authoritative failure (ci task-DAG CIC13).
                    return TaskOutcome(Failed(FailureReason.contract));
                }
                else
                    stats.miss("deterministic");
            }
            return outcome;
        }
        if (!declared.length)
            return outcome;
        if (keyStale)
        {
            ctx.notice("not published: an input made from its digest record differs from it (BGS5)");
            return outcome;
        }
        if (!publishRun(id, **a, declared, preimage, record, (string m) => ctx.notice(m),
            (string m) => ctx.output(OutputStream.stderr, m)))
            return TaskOutcome(Failed(FailureReason.contract));
        return outcome;
    }

    /*
    BGS8's `explain` for the action `a` (`task`): what a run would do with
    it, recorded in `stats.explained`, with nothing executed or published. A
    hit is adopted and a digest record serves its consumers, so the keys of
    the actions after them follow; a miss is classified as a run classifies
    it and fails the action, so its consumers are not reached. A test runs on
    every request (BGX2), and so does an action without a key.
    */
    private TaskOutcome explainOnly(TaskId task, const(Action)* a, string declared, string preimage)
    {
        import sparkles.build_primitives.task.model : FailureReason, Failed, Succeeded;

        const id = task.text;
        // One line per action, which `--require-cached` reads as its verdict;
        // a corrupt entry the lookup moved to `trash/` (BGS6) ends it.
        string corrupt;
        void say(string what) { stats.explained ~= id ~ ": " ~ what ~ corrupt; }
        if (a !is null && (*a).kind == ActionKind.test)
        {
            say("runs on every request: a test's result is never reused (BGX2)");
            return TaskOutcome(Succeeded());
        }
        if (a is null || !declared.length)
        {
            say(stored ? "has no key, so it would run" : "would run: the run has no store");
            return TaskOutcome(Failed(FailureReason.contract));
        }
        bool conservative;
        roStore.brokenSeen = false;
        const hit = lookup(*a, declared, conservative);
        const broken = roStore.brokenSeen;
        foreach (d; roStore.discarded)
            corrupt ~= " (" ~ d ~ (roStore.readOnly ? ", would move to trash/)" : ", moved to trash/)");
        roStore.discarded = null;
        if (hit !is null)
        {
            say(text("hit: result ", hit.resultKey, hit.status ? text(", a failure with status ", hit.status,
                conservative ? " keyed conservatively (BGK6)" : "", ", replayed") : ""));
            if (hit.status != 0)
                return TaskOutcome(Failed(FailureReason.exitStatus));
            const outRel = relativeToRun(layout.outOf(task));
            if (outRel.startsWith("out/"))
                explainedResultKey[outRel[4 .. $]] = hit.resultKey;
            outputsDigestOf[id] = hit.outputsDigest;
            noteLibraries(task, *hit);
            return TaskOutcome(Succeeded());
        }
        // As a run would serve it: a success, and not for a broken entry.
        auto r = broken ? null : recordedResult(*a, declared);
        if (r !is null && r.status == 0)
        {
            recorded[id] = Recorded(declared, preimage);
            outputsDigestOf[id] = r.outputsDigest;
            noteLibraries(task, *r);
            say("served from its digest record (BGS5)");
            return TaskOutcome(Succeeded());
        }
        const miss = explainMiss(*a, declared, preimage);
        say("miss (" ~ miss[0] ~ "): " ~ miss[1]);
        return TaskOutcome(Failed(FailureReason.contract));
    }

    /*
    Publishes the outputs `id` just made under its declared key, a compile's
    through its manifest. False only when BGK8 fails the compile.
    */
    private bool publishRun(TaskId id, ref const Action a, string declared, string preimage,
        ref ResultRecord record, scope void delegate(string) tell, scope void delegate(string) explainTo)
    {
        // BGP7: what publishing reads is this task's, which is no hit. Telling
        // may park the fiber while other tasks run, so it is no part of it.
        const outer = currentTask;
        currentTask = id.text;
        scope (exit)
            currentTask = outer;
        void apart(scope void delegate(string) to, string what)
        {
            currentTask = null;
            scope (exit)
                currentTask = id.text;
            to(what);
        }
        void notice(string what) { apart(tell, what); }
        void explain(string what) { apart(explainTo, what); }
        Manifest manifest;
        bool hasManifest = withManifest(a);
        bool conservative = a.kind == ActionKind.compile && !hasManifest;
        string why;
        if (hasManifest && !readManifest(id, manifest, why))
        {
            // BGK7: an input edited while the compiler ran publishes nothing,
            // whatever the compiler's status. BGA9: a failed compile the
            // compiler wrote no dependency output for is keyed
            // conservatively (BGK6), so its failure replays too.
            const conservativeKey = failureKey(a, declared);
            if (record.status == 0 || why.startsWith(unstableInput) || !conservativeKey.length)
            {
                notice("not published: " ~ (conservativeKey.length || record.status == 0 ? why
                    : "a failure whose roots lie outside the worktree and the store has no conservative key (BGK6)"));
                return true;
            }
            hasManifest = false;
            conservative = true;
            record.resultKey = conservativeKey;
            explain(conservativeFailure);
        }
        else if (hasManifest)
        {
            // BGK8: a read outside the declared roots fails the compile.
            if (const outside = outsideRoots(a, manifest))
            {
                explain("read outside its declared roots: " ~ outside);
                return false;
            }
            record.resultKey = resultKey(declared, manifest);
        }
        else if (!record.resultKey.length)
            record.resultKey = declared;
        const name = layout.outOf(id);
        auto parent = run_.walk(relativeToRun(parentOf(name)));
        if (parent.hasError)
        {
            notice("not published: cannot open the directory of " ~ name);
            return true;
        }
        bool alive(string holder) => holderRuns(holder);
        const replacing = layout.replaceTasks.canFind(id.text);
        const published = store.publish(parent.value, baseNameOf(name), record, linkTo(name), replacing, &alive);
        // What the store found, taken before any notice: delivering one can
        // park this fiber while another task publishes.
        const found = store.note;
        const waits = store.replaceWaits;
        const trashed = store.trashedOld;
        const discarded = store.discarded;
        store.discarded = null;
        if (published !is null)
        {
            ++stats.published;
            store.recordPreimage(id.text, preimage);
            stats.resultKeys[id.text] = published.resultKey;
            if (hasManifest)
                store.useManifest(declared, manifest, published.resultKey);
            outputsDigestOf[id.text] = published.outputsDigest;
            // BGK6: a compiler without dependency output keys every compile
            // so; the run's statistics report it, not a notice per compile.
            if (conservative)
                stats.conservativelyKeyed ~= id.text;
            // BGS7: this record, not a concurrent winner's, replaced the old.
            if (replacing && !waits && published is &record)
                stats.replaced ~= id.text;
            if (replacing && trashed && published is &record)
                stats.trashed ~= id.text;
        }
        if (waits)
            stats.replaceWaits ~= id.text;
        foreach (d; discarded)
            notice(d);
        if (found.length)
            notice(found);
        return true;
    }

    // The digest record `a`'s declared key leads to, for a process action
    // whose result was evicted (BGS5).
    private const(ResultRecord)* recordedResult(ref const Action a, string declared)
    {
        const isProcess = a.action.match!((ref const ProcessAction _) => true, (ref const _) => false);
        if (!isProcess)
            return null;
        if (!withManifest(a))
            return withStore!((ref s) => s.record(declared))(this);
        foreach (ref m; withStore!((ref s) => s.manifests(declared))(this))
            if (holds(m))
                if (auto r = withStore!((ref s) => s.record(resultKey(declared, m)))(this))
                    return r;
        return null;
    }

    /*
    BGS5: makes the outputs of each producer `a` consumes that only a digest
    record served, before `a` runs: each runs now, from its concrete command,
    after its own such producers, and is published. A producer whose outputs
    differ from its record is reported nondeterministic. Returns why one
    could not be made, or null.
    */
    private string materializeInputs(ref const Action a, scope void delegate(string) notice,
        scope void delegate(string) explain, ref bool differed)
    {
        import std.process : Config, execute;

        foreach (producer; producersOf(a))
        {
            auto r = producer in recorded;
            if (r is null)
                continue;
            const rec = *r;
            recorded.remove(producer);
            auto pa = producer in planned;
            auto concrete = producer in concreteProcess;
            if (pa is null || concrete is null)
                return "cannot make " ~ producer ~ ": it is not planned";
            if (const why = materializeInputs(**pa, notice, explain, differed))
                return why;
            const id = (**pa).id;
            if (!makeDirectories(id))
                return "cannot make " ~ producer ~ "'s directories";
            string[string] env;
            foreach (e; concrete.envDelta)
                env[e.name] = e.value;
            const ran = (() @trusted => execute(concrete.argv, env, Config.newEnv, size_t.max,
                concrete.cwd))();
            {
                auto dir = run_.walk(relativeToRun(layout.outOf(id)));
                if (!dir.hasError)
                    cast(void) dir.value.writeFileAtomic("output.log", ran.output);
            }
            if (ran.status != 0)
                return "cannot make " ~ producer ~ ": it exited " ~ text(ran.status);
            stats.count(text((**pa).kind), false);
            stats.executedTasks ~= producer;
            ResultRecord record;
            record.task = producer;
            record.toolchain = toolchainOf(**pa);
            record.declaredKey = rec.declared;
            record.outputs = outputsOf(id);
            const digest = record.outputsDigest;
            const differs = digest != outputsDigestOf.get(producer, digest);
            outputsDigestOf[producer] = digest;
            noteLibraries(id, record);
            // The consumer reports for its producer, which it names. A notice
            // waits until the producer is published: delivering one can park
            // this fiber, and another consumer of it may then run.
            void noticeFor(string m) { notice(producer ~ ": " ~ m); }
            void explainFor(string m) { explain(producer ~ ": " ~ m); }
            if (!publishRun(id, **pa, rec.declared, rec.preimage, record, &noticeFor, &explainFor))
                return producer ~ " read outside its declared roots";
            if (differs)
            {
                differed = true;
                notice("nondeterministic: " ~ producer ~ " differs from its digest record (BGS5)");
            }
        }
        return null;
    }

    // The task ids `a`'s arguments name as `$IN(<id>)`.
    private string[] producersOf(ref const Action a) @safe
    {
        // Asked of each action many times over, and argument lists are long.
        if (auto known = a.id.text in producersKnown)
            return *known;
        return producersKnown[a.id.text] = producersIn(a);
    }

    private string[][string] producersKnown;

    private static string[] producersIn(ref const Action a) @safe
    {
        string[] ids;
        void scan(string arg)
        {
            size_t i;
            while (i < arg.length)
            {
                if (arg[i .. $].startsWith("$IN("))
                {
                    size_t close = i + 4;
                    while (close < arg.length && arg[close] != ')')
                        ++close;
                    const id = arg[i + 4 .. close];
                    if (!ids.canFind(id))
                        ids ~= id;
                    i = close + 1;
                }
                else
                    ++i;
            }
        }
        a.action.match!(
            (ref const ProcessAction p) { foreach (x; p.argv) scan(x); foreach (e; p.envDelta) scan(e.value); },
            (ref const InProcessAction i) { foreach (x; i.arguments) scan(x); },
            (ref const _) {});
        return ids;
    }

    // Whether `a`'s result may be reused: a test's never is (BGX2, E3).
    private static bool reusable(ref const Action a) @safe pure nothrow
    {
        if (a.kind == ActionKind.test)
            return false;
        return true;
    }

    // BGK6: the line a failure keyed so says among its own, when it runs
    // and when it is replayed.
    enum conservativeFailure = "a failure keyed conservatively: the compiler wrote no dependency output (BGK6)";

    // Whether `a` is a compile with the fork's dependency output, keyed by
    // its manifest (BGK2, BGK3); any other compile is keyed conservatively
    // (BGK6).
    private static bool withManifest(ref const Action a) @safe pure nothrow
        => (a.kind == ActionKind.compile || a.kind == ActionKind.generate) && a.action.match!(
            (ref const ProcessAction p) => p.argv.canFind!(x => x.startsWith("--makedeps-digests=")),
            (ref const _) => false);

    // Where a path an argument names lies, for its key (BGK1, BGK2, BGK6).
    private enum Place
    {
        worktree,    // named relative to the root, normalized
        store,       // in the Nix store: its bytes are its name's
        placeholder, // the run's (`$OUT`, `$IN(…)`), keyed by normalization
        external,    // anywhere else: outside the worktree and the store
    }

    // `path`'s place, and `named` as a key names it: a worktree path relative
    // to the root (`$ROOT/…` and an absolute path beneath the root
    // included), any other as given. A relative path that climbs, or does not
    // normalize, is external: no walk of the worktree reads it.
    private Place placeOf(string path, out string named) const @safe pure
    {
        import std.path : buildNormalizedPath;

        named = path;
        if (path.startsWith("$ROOT/"))
            path = path["$ROOT/".length .. $];
        else if (path == "$ROOT")
            path = ".";
        else if (path.startsWith("$"))
            return Place.placeholder;
        else if (path.startsWith("/nix/store/") && !hasDotDot(path))
            return Place.store;
        else if (path.startsWith("/"))
        {
            if (path == layout.root)
                path = ".";
            else if (path.startsWith(layout.root ~ "/"))
                path = path[layout.root.length + 1 .. $];
            else
                return Place.external;
        }
        if (!path.length)
            return Place.external;
        // A `..` is resolved after the links before it, as the tool resolves
        // it: only the file system can say where it leads, so the path is
        // external, named absolutely from the root, never collapsed.
        if (hasDotDot(path))
        {
            named = layout.root ~ "/" ~ path;
            return Place.external;
        }
        named = buildNormalizedPath(path);
        return Place.worktree;
    }

    /*
    BGK1: the files argument `arg` names as operands: a plain path (one with a
    `/`, or `$ROOT/…`), a response file (`@file`), the value of `-conf=`, and
    a linker's files through `-L` and `-Xcc=-Wl,…`: a plain operand, a script
    (`-T`, `--script=`), a version script, a dynamic list and a response file.
    Directories and missing paths are filtered by the caller.
    */
    private static string[] fileOperands(string arg) @safe pure
    {
        import std.algorithm.iteration : splitter;

        // A path: one with a `/`, or a bare linker input (`libfoo.a` at the root).
        static bool plain(string a) @safe pure
            => a.length && a[0] != '-' && (a[0] == '/' || a.startsWith("$ROOT/")
                || (a[0] != '$' && (a.canFind('/') || isLinkerInputName(a))));
        // A linker's own argument: a file it reads, or none.
        static string linkerFile(string a) @safe pure
        {
            if (a.startsWith("@"))
                return a[1 .. $];
            if (plain(a))
                return a;
            foreach (opt; ["--script=", "--version-script=", "--dynamic-list=", "-T=", "-T"])
                if (a.startsWith(opt) && a.length > opt.length)
                    return a[opt.length .. $];
            return null;
        }
        if (arg.startsWith("@"))
            return [arg[1 .. $]];
        if (plain(arg))
            return [arg];
        if (arg.startsWith("-conf="))
            return [arg["-conf=".length .. $]];
        if (arg.startsWith("-L") && arg.length > 2)
        {
            const f = linkerFile(arg[2 .. $]);
            return f.length ? [f] : null;
        }
        if (arg.startsWith("-Xcc=-Wl,"))
        {
            string[] files;
            foreach (part; arg["-Xcc=-Wl,".length .. $].splitter(','))
                if (const f = linkerFile(part))
                    files ~= f;
            return files;
        }
        if (arg.startsWith("-Xcc=@"))
            return [arg["-Xcc=@".length .. $]];
        return null;
    }

    // BGK1: `path`'s digest as an `input` line of `s`, when it names a regular
    // file outside the store; `false` (no key) when it names something there
    // that cannot be read or resolved, or reached only through a link out of
    // the worktree. A directory, a special file or nothing at all adds no
    // line: no tool reads it as a file. BGS12: its absence is a fact; a
    // directory or special file, a link or a `..` on the way is none the
    // record can hold, so the run keeps no record.
    private bool inputLine(R)(ref R s, string path, bool dirOk = false)
    {
        import std.file : DirEntry, FileException;
        import sparkles.base.vfs.types : EntryKind;

        string named;
        final switch (placeOf(path, named))
        {
        case Place.store:
        case Place.placeholder:
            return true;
        case Place.worktree:
            // One this run already read as a file, which none of its actions
            // write: what it is was seen then.
            if (!mutable(named) && named in digests)
                break;
            auto st = statPath(worktree, named);
            if (st.hasError)
            {
                import sparkles.base.io.errors : ErrorKind;

                // A name no file system holds (too long) is no path: absent too.
                if (st.error.kind != ErrorKind.notFound && st.error.kind != ErrorKind.notADirectory
                        && st.error.kind != ErrorKind.nameTooLong && st.error.kind != ErrorKind.invalidName)
                    return false; // refused: where it leads is unknown
                found(named, false);
                return true;
            }
            const resolved = st.value.kind == EntryKind.symlink ? resolvedPath(worktree, named) : named;
            if (!resolved.length)
                return false; // a link out of the worktree
            auto target = statPath(worktree, resolved);
            if (target.hasError)
                return false;
            if (target.value.kind != EntryKind.regular)
            {
                // A directory an argument names (an install prefix, `/etc`) is
                // no input read as a file: its existence is the fact kept.
                if (target.value.kind == EntryKind.directory)
                    found(named, true);
                else
                    spoil(named ~ ", an argument, is no regular file");
                return true;
            }
            break;
        case Place.external:
            if (named.length < 2 || named.startsWith("/dev/") || named.startsWith("/proc/"))
                return true;
            if (hasDotDot(named))
                spoil(named ~ " names a `..`");
            try
            {
                auto e = DirEntry(named);
                if (!e.isFile)
                {
                    if (e.isDir && !hasDotDot(named))
                        found(named, true); // a directory: its existence the fact
                    else
                        spoil(named ~ ", an argument, is no regular file");
                    return true;
                }
            }
            catch (FileException e)
            {
                import core.stdc.errno : EINVAL, ENAMETOOLONG, ENOENT, ENOTDIR;

                if (e.errno != ENOENT && e.errno != ENOTDIR && e.errno != ENAMETOOLONG && e.errno != EINVAL)
                    return false; // refused: where it leads is unknown
                if (!hasDotDot(named))
                    found(named, false);
                return true;
            }
            // Read where its links lead, which the key names: no open follows
            // one. BGS12 keeps no fact of a link, so a run that reads through
            // one keeps no whole-run record.
            // Resolved as the tool resolves it, `..` after a link included;
            // normalized only to tell a link from a plain `..`.
            const target = realPathOf(named);
            if (!target.length)
                return false;
            import std.path : buildNormalizedPath;

            if (target != buildNormalizedPath(named))
            {
                spoil(named ~ " is read through a link");
                s ~= "link " ~ named ~ " -> " ~ target ~ "\n";
                if (target.startsWith("/nix/store/"))
                    return true;
            }
            named = target; // no `..` the system root would refuse
            break;
        }
        ubyte[32] d;
        if (!digestOf(named, d))
            return false;
        s ~= "input ";
        s ~= hexOf(d);
        s ~= " ";
        s ~= named;
        s ~= "\n";
        return true;
    }

    /*
    BGK2, BGK6: the roots a compile searches, from its arguments: `d` the D
    import and string-import roots (`-I=`, `-I`, `-J=`, `-J`), `c` the C
    preprocessor's (`-P-I`, `-P=-I` and the `-isystem`, `-idirafter`,
    `-iquote` forms), and the directories of its C sources and forced
    includes (`-P-include`), with `cFiles` the forced includes themselves.
    */
    private static void searchRoots(const string[] argv, out string[] d, out string[] c, out string[] cFiles,
        out bool hasC) @safe pure
    {
        foreach (arg; argv)
        {
            foreach (prefix; ["-I=", "-J="])
                if (arg.startsWith(prefix))
                {
                    d ~= arg[prefix.length .. $];
                    goto next;
                }
            foreach (prefix; ["-I", "-J"])
                if (arg.startsWith(prefix) && arg.length > 2)
                {
                    d ~= arg[prefix.length .. $];
                    goto next;
                }
            foreach (pp; ["-P-", "-P=-"])
                if (arg.startsWith(pp))
                {
                    const rest = arg[pp.length .. $];
                    if (rest.startsWith("include") && rest.length > "include".length)
                    {
                        const f = rest["include".length .. $];
                        cFiles ~= f;
                        c ~= parentOf(f) == "/" && !f.startsWith("/") ? "." : parentOf(f);
                        hasC = true;
                    }
                    else
                        foreach (opt; ["isystem", "idirafter", "iquote", "I"])
                            if (rest.startsWith(opt) && rest.length > opt.length)
                            {
                                c ~= rest[opt.length .. $];
                                break;
                            }
                    goto next;
                }
            if (arg.length > 2 && arg[0] != '-' && (arg.endsWith(".c") || arg.endsWith(".i")))
            {
                hasC = true;
                const p = parentOf(arg);
                c ~= p == "/" && !arg.startsWith("/") ? "." : p;
            }
        next:
        }
    }
    /*
    BGK1: the declared key's preimage, one component per line: the format
    version, the kind, the argument vector with each `$IN(<id>)` naming the
    digest of that producer's outputs, the declared environment, the working
    directory, and the content digests of the worktree files the arguments
    name. False when a producer's outputs are unknown.
    */
    // BGS12: the toolchain a whole-run record names: the run's, and the code of
    // its in-process generators (BGT1), which their keys cover too.
    private string recordedToolchain() const @safe
        => layout.toolchain ~ " handlers " ~ handlerCode();

    // BGT1: the in-process generators' code; empty when it cannot be named.
    private string handlerCode() const @safe
        => layout.handlers.length ? layout.handlers : thisBinaryIdentity();

    // BGH7: the toolchain an action's key and record name: its own, else the run's.
    private string toolchainOf(ref const Action a) const @safe pure nothrow
        => a.toolchain.length ? a.toolchain : layout.toolchain;

    private bool declaredPreimage(ref const Action a, out string preimage)
    {
        import std.array : appender;
        import std.string : indexOf;

        // Built in place: a warm run builds one per action.
        auto s = appender!string;
        s.reserve(4096);
        s ~= "format " ~ formatVersion.text ~ "\nkind " ~ text(a.kind) ~ "\ntoolchain " ~ toolchainOf(a) ~ "\n";
        bool known = true;
        // `arg` with each `$IN(<id>)` naming that producer's outputs digest,
        // the text between kept whole.
        void putNormalized(R)(ref R w, string arg)
        {
            size_t i;
            while (i < arg.length)
            {
                const at = arg[i .. $].indexOf("$IN(");
                if (at < 0)
                {
                    w ~= arg[i .. $];
                    return;
                }
                w ~= arg[i .. i + at];
                i += at;
                size_t close = i + 4;
                while (close < arg.length && arg[close] != ')')
                    ++close;
                if (auto d = arg[i + 4 .. close] in outputsDigestOf)
                {
                    w ~= "$IN(";
                    w ~= *d;
                    w ~= ")";
                }
                else
                    known = false;
                i = close + 1;
            }
        }
        string normalized(string arg)
        {
            if (arg.indexOf("$IN(") < 0)
                return arg;
            auto w = appender!string;
            putNormalized(w, arg);
            return w[];
        }
        void input(string path)
        {
            ubyte[32] d;
            if (digestOf(path, d))
            {
                s ~= "input ";
                s ~= hexOf(d);
                s ~= " ";
                s ~= path;
                s ~= "\n";
            }
        }
        a.action.match!(
            (ref const ProcessAction p) {
                // A relative path is the working directory's: the root's
                // unless the action runs elsewhere (a Darwin link in `$RUN`).
                const atRoot = !p.cwd.length || p.cwd == "$ROOT";
                size_t confs; // `-conf=` arguments: the first is the toolchain's (§8)
                foreach (n, arg; p.argv)
                {
                    s ~= "arg ";
                    putNormalized(s, arg);
                    s ~= "\n";
                    // BGK1: the files it names. The program itself is the
                    // toolchain's (§8), which its identity covers.
                    if (n == 0 && arg.startsWith("/"))
                        continue;
                    // A configuration a recipe adds after the toolchain's, which
                    // LDC takes, outside the store: the import and library
                    // directories it names are no input any key here reads.
                    if ((arg.startsWith("-conf=") || arg.startsWith("--conf=")) && confs++
                            && !arg[arg.indexOf('=') + 1 .. $].startsWith("/nix/store/"))
                        known = false;
                    // Forms whose inputs no key here can establish, so fail closed:
                    // a configuration named in a separate argument, a response
                    // file (which may name more files, libraries and options),
                    // a linker state stack, and a preprocessor option LDC
                    // forwards whole.
                    if (opaqueArgument(arg))
                        known = false;
                    foreach (file; fileOperands(arg))
                        if ((atRoot || file.startsWith("/") || file.startsWith("$ROOT/")) && !inputLine(s, file))
                            known = false;
                    // A generator's own option naming a file (`--template=/x`): its
                    // tool states no inputs, so what it names is keyed as an
                    // operand is; a directory it names adds nothing.
                    if (a.kind == ActionKind.generate && n && arg.length && arg[0] == '-')
                    {
                        import std.string : lastIndexOf;

                        const eq = arg.lastIndexOf('=');
                        const v = eq > 0 ? arg[eq + 1 .. $] : null;
                        if (v.length && v[0] != '$' && (v[0] == '/' || v.canFind('/'))
                                && (atRoot || v[0] == '/') && !inputLine(s, v, dirOk: true))
                            known = false;
                    }
                }
                // BGA5's fallback: a compile that cannot map the root to `.` records
                // it in its outputs, so its absolute path is part of the key.
                if (a.kind == ActionKind.compile && !p.argv.canFind!(x => x.startsWith("--ffile-prefix-map=")
                    || x.startsWith("-ffile-prefix-map=")))
                    s ~= "root " ~ layout.root ~ "\n";
                string[] dRoots, cIncludes, cFiles;
                bool hasC;
                searchRoots(p.argv, dRoots, cIncludes, cFiles, hasC);
                // Each root of `dirs` with its tree's digest, under `label`:
                // false when one lies outside the worktree and the store, or
                // its walk was incomplete.
                bool keyRoots(string label, const string[] dirs)
                {
                    bool keyed = true;
                    string[] seen;
                    foreach (dir; dirs)
                    {
                        string named;
                        final switch (placeOf(dir, named))
                        {
                        case Place.worktree:
                            if (seen.canFind(named))
                                break;
                            seen ~= named;
                            bool complete;
                            s ~= label ~ " " ~ named ~ " " ~ treeDigest(named, complete) ~ "\n";
                            keyed = keyed && complete;
                            break;
                        case Place.external:
                            keyed = false;
                            break;
                        case Place.store:
                        case Place.placeholder:
                            break;
                        }
                    }
                    return keyed;
                }
                // BGK2: the C preprocessor reports no failed lookup, so a compile
                // with ImportC sources keys on every file under its C include
                // roots, its C sources' and forced includes' own directories and
                // its D import roots, which LDC hands the preprocessor too (as
                // BGK6 does). A root outside the worktree and the Nix store, which
                // no walk here digests, leaves it without a key, as BGK6's do.
                // A worktree C root counts without C sources: a D module may import
                // a C one found on its import path.
                bool worktreeC;
                foreach (dir; cIncludes)
                {
                    string named;
                    worktreeC = worktreeC || placeOf(dir, named) == Place.worktree;
                }
                if (a.kind == ActionKind.compile && (hasC || worktreeC))
                {
                    string[] dImports;
                    foreach (arg; p.argv)
                        if (arg.startsWith("-I"))
                            dImports ~= arg[arg.startsWith("-I=") ? 3 : 2 .. $];
                    known = keyRoots("c-root", cIncludes ~ dImports) && known;
                    foreach (f; cFiles)
                        if (!inputLine(s, f))
                            known = false;
                }
                // BGK9: a link keys on where each library it links resolved
                // along its `-L` search order, and on the candidates absent
                // before it, so a library created earlier on the path changes it.
                if (a.kind == ActionKind.link)
                {
                    auto concrete = a.id.text in concreteProcess;
                    bool complete;
                    foreach (line; librarySearch(p.argv, complete, concrete is null ? null : concrete.argv))
                        s ~= line ~ "\n";
                    known = known && complete;
                }
                // BGK9: the `pkg-config` search behind the flags it uses, so a
                // `.pc` file edited, or created earlier on the search path,
                // changes the key. A store path's file never changes.
                foreach (line; a.searchInputs)
                {
                    if (line.startsWith("pc ") && !line[3 .. $].startsWith("/nix/store/"))
                    {
                        ubyte[32] d;
                        s ~= line ~ (digestOf(line[3 .. $], d) ? " " ~ hexOf(d) : " unreadable") ~ "\n";
                    }
                    else if (line.startsWith("pc-absent "))
                        s ~= line ~ (present(line["pc-absent ".length .. $]) ? " present" : " absent") ~ "\n";
                    else
                        s ~= line ~ "\n";
                }
                // BGK6: a compile without dependency output keys on every file
                // beneath every worktree root it searches. A root outside the
                // worktree and the Nix store, whose files no walk here digests,
                // leaves it without a key: it runs each time rather than rest
                // on what it did not read.
                if (a.kind == ActionKind.compile && !withManifest(a))
                    known = keyRoots("root", dRoots) && known;
                // BGG5: a shader compiler that reports no manifest keys on every
                // file beneath its device configuration's import roots (BGK6),
                // and has no key with one outside the worktree and the store.
                if (!withManifest(a))
                {
                    bool outside;
                    const roots = shaderRoots(p.argv, false, &outside);
                    known = !outside && keyRoots("shader-root", roots) && known;
                }
                // BGS8: a redacted value (TDM4) only as a digest keyed with the
                // store's secret, so the preimage shows it changed and keeps it.
                string envLine(string name, string value, bool redacted)
                {
                    import sparkles.base.hash.blake3 : blake3Keyed;

                    return "env " ~ name ~ "=" ~ (redacted
                        ? "redacted:" ~ hexOf(blake3Keyed(
                            withStore!((ref s) => s.secret)(this),
                            cast(const(ubyte)[]) value)) : value) ~ "\n";
                }
                // BGA4: the environment the action runs with, as
                // `executionNodes` gives it, each value naming a producer's
                // outputs by their digest. A generator that states none runs in
                // its caller's declared environment (BGX1), finding its tools on that
                // `PATH`: what it reads is unknown, so it has no key and runs.
                if (a.kind == ActionKind.generate && !p.envDelta.length)
                    known = false;
                else
                    foreach (e; buildEnvironment())
                        if (a.kind != ActionKind.generate || !p.envDelta.canFind!(x => x.name == e.name))
                            s ~= envLine(e.name, e.value, e.redacted);
                // D61: a test names the programs it runs by their outputs
                // digests; a build action keys what it adds to the fixed
                // environment (DMD's `$CC`, a Darwin link's `ZERO_AR_DATE`).
                foreach (e; p.envDelta)
                    s ~= envLine(e.name, normalized(e.value), e.redacted);
                s ~= "cwd " ~ p.cwd ~ "\n";
            },
            (ref const InProcessAction i) {
                // BGT1: the code that runs it, as a process's tool is keyed: a
                // built-in generator's is this binary's. A client's handler
                // has a key only when the client states its cache contract
                // (`RunLayout.keyedHandlers`): no other says what it reads.
                const code = handlerCode();
                if (!code.length || (!builtInHandler(i.handler) && !layout.keyedHandlers.canFind(i.handler)))
                    known = false;
                s ~= "handler " ~ i.handler ~ "\n";
                s ~= "handler-code " ~ code ~ "\n";
                // Results from before its contents were written as given hold
                // the publishing worktree's paths: this line keys them apart.
                if (i.handler == "generate:file")
                    s ~= "contents as-given\n";
                foreach (arg; i.arguments)
                {
                    s ~= "arg ";
                    putNormalized(s, arg);
                    s ~= "\n";
                }
                // The test-root module reads the tested sources it names.
                if (i.handler == "generate:test-root-module" && i.arguments.length > 2)
                {
                    const dir = i.arguments[0];
                    size_t at = 2;
                    while (at < i.arguments.length && i.arguments[at] != "--")
                        ++at;
                    if (at == i.arguments.length)
                        known = false; // no `--`: it fails, and is not keyed
                    foreach (source; at < i.arguments.length ? i.arguments[at + 1 .. $] : null)
                    {
                        const path = testedSourcePath(dir, source);
                        if (path.length)
                            input(path);
                        else
                            known = false; // it fails, and is not keyed
                    }
                }
            },
            (ref const InertAction _) {});
        preimage = s[];
        return known;
    }

    /*
    BGS8: why `a` missed. `declared` when no manifest list exists for its
    declared key (or, for an action without one, no result), naming each
    component that differs from the preimage its task last published;
    `manifest` when a list exists but no manifest matches, naming the most
    recently used one's first file whose digest differs, or its first absent
    candidate that now exists; `evicted` when a manifest matches but its
    result is gone.
    */
    private string[2] explainMiss(ref const Action a, string declared, string preimage)
    {
        string declaredMiss()
        {
            const older = withStore!((ref s) => s.preimage(a.id.text))(this);
            if (older is null)
                return "no preimage is recorded for the task";
            const differing = preimageDifferences(older, preimage);
            return differing.length ? "differs in " ~ differing : "the same preimage, published under another key";
        }
        if (!withManifest(a))
            return ["declared", declaredMiss()];
        const list = withStore!((ref s) => s.manifests(declared))(this);
        if (!list.length)
            return ["declared", declaredMiss()];
        foreach (ref m; list)
            if (holds(m))
                return ["evicted", "a manifest matches, and its result " ~ resultKey(declared, m) ~ " is gone"];
        foreach (ref f; list[0].files)
        {
            if (f.path.startsWith("/nix/store/"))
                continue;
            ubyte[32] d;
            if (!digestOf(f.path, d))
                return ["manifest", f.path ~ " is gone"];
            MaskedSpan[] located;
            if (d != f.digest && !f.isMasked)
                return ["manifest", f.path ~ " changed"];
            // BGK10: outside the bodies the compile never read.
            if (d != f.digest && !masksAlike(f, d, located))
                return ["manifest", f.path ~ " changed outside the bodies its compile never read"];
        }
        foreach (path; list[0].absent)
            if (!path.startsWith("/nix/store/") && present(path))
                return ["manifest", path ~ " appeared"];
        if (list[0].probes.length)
        {
            const block = withStore!((ref s) => s.probes(list[0].probes))(this);
            if (block is null)
                return ["manifest", "its probe block " ~ list[0].probes ~ " is gone"];
            string appeared;
            cast(void) eachAbsent(*block, (string path) {
                if (!present(path))
                    return true;
                appeared = path;
                return false;
            });
            if (appeared.length)
                return ["manifest", appeared ~ " appeared"];
        }
        return ["manifest", "no manifest matches"];
    }

    /*
    BGK9: for each `-L-l<name>` a link passes, and each library its objects
    and archives name through `pragma(lib)` (read from `concrete`, its
    argument vector as it runs, once its inputs exist), the first of
    `lib<name>.so` and `lib<name>.a` along its `-L-L<dir>` directories, in
    order, as `library <name> <path> after <n> absent`, or
    `library <name> unresolved` when none holds it (the toolchain's own
    directories, which its identity covers, then serve it). An object or
    archive whose names cannot be read is `library names unread from <path>`,
    so the key claims nothing of what it would name.
    */
    private string[][string] dependentLibrariesOf; // each object and archive's `pragma(lib)` names, by path

    // The `pragma(lib)` names `r`'s outputs carry, as `id`'s outputs are
    // named in its consumers' arguments: published with the result, so a link
    // above it reads no archive, in this run or a later one, and a result only
    // its digest record holds keys its links rightly before its bytes exist.
    private void noteLibraries(TaskId id, const ref ResultRecord r)
    {
        const at = layout.outOf(id) ~ "/";
        foreach (ref o; r.outputs)
            if (o.librariesKnown)
                dependentLibrariesOf[at ~ o.path] = o.libraries.dup;
    }

    // `complete` is false when a library resolved where its bytes cannot be
    // read, or a search directory climbs out of the worktree, which no key
    // here can describe.
    private string[] librarySearch(const string[] argv, out bool complete, const string[] concrete = null)
    {
        import sparkles.build_graph.deplibs : dependentLibraries;

        complete = true;
        string[] dirs, names, lines, unread;
        // `-Bstatic` up to the next `-Bdynamic`, or `-static` throughout: the
        // linker takes archives alone for the `-l` it applies to.
        bool static_, allStatic;
        bool[string] archiveOnly;
        foreach (arg; argv)
            if (arg.startsWith("-L-L") && arg.length > 4)
            {
                string named;
                if (placeOf(arg[4 .. $], named) == Place.external && !arg[4 .. $].startsWith("/")
                        || hasDotDot(arg[4 .. $]) && !arg[4 .. $].startsWith("/nix/store/"))
                    complete = false;
                dirs ~= arg[4 .. $];
            }
            else if (arg.startsWith("-L-l") && arg.length > 4)
            {
                const name = arg[4 .. $];
                // One library in both modes resolves twice: no one line says so.
                if (names.canFind(name) && ((name in archiveOnly) !is null) != static_)
                    complete = false;
                names ~= name;
                if (static_)
                    archiveOnly[name] = true;
            }
            else if (arg == "-L-Bstatic" || arg == "-L-dn" || arg == "-L-non_shared")
                static_ = true;
            // The C driver's `-static`, wherever it stands (LDC passes `-L`
            // flags to the driver): every library an archive.
            else if (arg == "-static" || arg == "-L-static")
                allStatic = true;
            else if (arg == "-L-Bdynamic" || arg == "-L-dy" || arg == "-L-call_shared")
                static_ = false;
        foreach (arg; concrete)
            if ((arg.endsWith(".o") || arg.endsWith(".a")) && arg.length && arg[0] != '-'
                    && !(layout.cache.length && arg.startsWith(layout.cache ~ "/")))
            {
                // An object or archive the recipe names (`sourceFiles`): its
                // names read from its bytes, which its `input` line keys.
                auto known = arg in dependentLibrariesOf;
                if (known is null)
                {
                    // An object of a format the names are not read from (no ELF
                    // object or archive) says nothing of them.
                    if (!selfContainedLibrary(arg.startsWith("/") ? arg : layout.root ~ "/" ~ arg, elfOnly: true))
                    {
                        complete = false;
                        continue;
                    }
                    import std.file : read;

                    try
                        dependentLibrariesOf[arg] = dependentLibraries(cast(const(ubyte)[]) read(
                            arg.startsWith("/") ? arg : layout.root ~ "/" ~ arg));
                    catch (Exception)
                    {
                        complete = false;
                        continue;
                    }
                    known = arg in dependentLibrariesOf;
                }
                foreach (name; *known)
                    if (!names.canFind(name))
                    {
                        names ~= name;
                        if (static_)
                            archiveOnly[name] = true;
                    }
            }
            else if ((arg.endsWith(".o") || arg.endsWith(".a")) && layout.cache.length
                    && arg.startsWith(layout.cache ~ "/"))
            {
                // Once per input in a run: its path names one result, which no
                // action rewrites, and an archive is read by every link above it.
                // A producer's record names them (`noteLibraries`); any other
                // is read. One that cannot be read is named in the key as
                // unread, and read again by the next link that needs it.
                auto known = arg in dependentLibrariesOf;
                if (known is null)
                {
                    string bytes;
                    if (!readAll(cacheRoot, arg[layout.cache.length + 1 .. $], bytes))
                    {
                        // A key naming what it could not read rests on no fact.
                        spoil("a link's key could not read " ~ arg);
                        unread ~= "library names unread from " ~ (arg.startsWith(layout.runDirectory ~ "/")
                            ? "$RUN" ~ arg[layout.runDirectory.length .. $] : arg);
                        continue;
                    }
                    dependentLibrariesOf[arg] = dependentLibraries(cast(const(ubyte)[]) bytes);
                    known = arg in dependentLibrariesOf;
                }
                // The linker meets them with the objects, in the mode the
                // arguments end in.
                foreach (name; *known)
                    if (!names.canFind(name))
                    {
                        names ~= name;
                        if (static_)
                            archiveOnly[name] = true;
                    }
            }
        foreach (name; names)
        {
            size_t absentBefore;
            string found;
            foreach (dir; dirs)
            {
                // `-l:<file>` names the file itself.
                version (OSX)
                    const suffixes = allStatic || name in archiveOnly ? [".a"] : [".tbd", ".dylib", ".a"];
                else
                    const suffixes = allStatic || name in archiveOnly ? [".a"] : [".so", ".a"];
                string[] files;
                if (name.startsWith(":"))
                    files = [name[1 .. $]];
                else
                    foreach (suffix; suffixes)
                        files ~= "lib" ~ name ~ suffix;
                foreach (file; files)
                {
                    const path = dir ~ "/" ~ file;
                    if (present(path))
                    {
                        found = path;
                        break;
                    }
                    ++absentBefore;
                }
                if (found.length)
                    break;
            }
            // The library's bytes outside the Nix store, whose paths fix
            // theirs: an archive is linked in, and a shared library's
            // symbols decide what the link resolves.
            // An absolute one is read where its links lead (`libfoo.so` is one to
            // `libfoo.so.1`), and named so: retargeting the link changes it.
            string bytes;
            if (found.length && !found.startsWith("/nix/store/"))
            {
                const target = found.startsWith("/") ? realPathOf(found) : found;
                ubyte[32] d;
                // BGS12 keeps no fact of where a link leads: a run resolving a
                // library through one keeps no whole-run record.
                import std.path : buildNormalizedPath;

                if (target != (found.startsWith("/") ? buildNormalizedPath(found) : found))
                    spoil("library " ~ found ~ " resolves through a link");
                if (target.startsWith("/nix/store/"))
                    bytes = " -> " ~ target;
                else if (target.length && digestOf(target, d))
                {
                    bytes = (target == found ? "" : " -> " ~ target) ~ " " ~ hexOf(d);
                    // A library that is a linker script (`INPUT`, `GROUP`) or a
                    // thin archive names more inputs than its bytes.
                    if (!selfContainedLibrary(target.startsWith("/") ? target : layout.root ~ "/" ~ target))
                        complete = false;
                }
                else
                {
                    bytes = " unreadable";
                    complete = false;
                }
            }
            lines ~= found.length ? text("library ", name, " ", found, " after ", absentBefore, " absent", bytes)
                : "library " ~ name ~ " unresolved";
        }
        return lines ~ unread;
    }

    // The worktree import roots of the device configuration a shader
    // compiler's `--described=$IN(<id>)/device.json` names, from the
    // description its producer writes; with `withSources`, its source files
    // too, which BGK8 counts among the roots a manifest may lie in.
    private string[] shaderRoots(const string[] argv, bool withSources = false, bool* outside = null)
    {
        import std.json : JSONException, JSONType, parseJSON;

        string[] dirs;
        foreach (arg; argv)
        {
            enum prefix = "--described=$IN(";
            if (!arg.startsWith(prefix))
                continue;
            size_t close = prefix.length;
            while (close < arg.length && arg[close] != ')')
                ++close;
            auto producer = arg[prefix.length .. close] in planned;
            if (producer is null)
                continue;
            string described;
            (**producer).action.match!(
                (ref const InProcessAction i) { if (i.arguments.length == 2) described = i.arguments[1]; },
                (ref const _) {});
            try
            {
                foreach (t; parseJSON(described)["targets"].array)
                {
                    import std.json : JSONValue;

                    auto bs = t["buildSettings"];
                    JSONValue[] entries;
                    if (auto ip = "importPaths" in bs.objectNoRef)
                        entries ~= ip.array;
                    if (withSources)
                        if (auto sf = "sourceFiles" in bs.objectNoRef)
                            entries ~= sf.array;
                    foreach (p; entries)
                        if (p.type == JSONType.string && outside !is null && !p.str.startsWith("$ROOT/")
                                && !p.str.startsWith("/nix/store/"))
                            *outside = true;
                        else if (p.type == JSONType.string && p.str.startsWith("$ROOT/"))
                        {
                            auto d = p.str["$ROOT/".length .. $];
                            while (d.length && d[$ - 1] == '/')
                                d = d[0 .. $ - 1];
                            if (!dirs.canFind(d))
                                dirs ~= d;
                        }
                }
            }
            catch (JSONException)
                continue;
        }
        return dirs;
    }

    // The digest of every regular file beneath the worktree directory `dir`,
    // by path and content, in path order (BGK6's reading of a root).
    // `complete` says the walk read every entry: one it could not list,
    // stat or read, or a link it could not follow to a file in the worktree,
    // leaves the digest short of what a tool searching the root may read.
    private string treeDigest(string dir, out bool complete)
    {
        // BGP7: the root and all beneath it.
        consult(dir);
        consult(dir ~ "/");
        // Once per run, but a root the run's own actions may write beneath.
        const memo = !mutable(dir) && !holdsCache(dir) && normalized(dir);
        if (memo)
            if (auto known = dir in treeDigests)
            {
                complete = (dir in treesIncomplete) is null;
                return *known;
            }
        // What the walk reads lies beneath `dir`, which names it all.
        ++consultQuiet;
        scope (exit)
            --consultQuiet;
        const digest = walkedTreeDigest(dir, complete);

        if (memo)
        {
            treeDigests[dir] = digest;
            if (!complete)
                treesIncomplete[dir] = true;
        }
        return digest;
    }

    private string[string] treeDigests; // each worktree root's, once per run, as its files' digests are
    private bool[string] treesIncomplete; // the roots among them a walk could not read whole

    private string walkedTreeDigest(string dir, out bool complete)
    {
        complete = true;
        import std.algorithm.sorting : sort;
        import sparkles.base.hash.blake3 : blake3;
        import sparkles.base.vfs.types : EntryKind;

        string[] lines;
        void walk(string path, bool top = false)
        {
            import sparkles.base.io.errors : ErrorKind;

            auto d = worktree.walk(path);
            // A root that is a link is walked where it leads in the worktree
            // (BGF3); one that leads out of it is more than a key describes.
            if (top && d.hasError && d.error.kind == ErrorKind.symlinkRefused)
            {
                const target = resolvedPath(worktree, path);
                if (!target.length || target == path)
                {
                    complete = false;
                    return;
                }
                spoil("root " ~ path ~ " is a link");
                return walk(target);
            }
            if (d.hasError)
            {
                // Gone (or a file where a directory was) is a fact; refused (a
                // link beneath, a permission) is unknown.
                if (d.error.kind != ErrorKind.notFound && d.error.kind != ErrorKind.notADirectory)
                    complete = false;
                if (recording)
                    fact(Fact(FactKind.treeGone, FactRoot.worktree, path));
                return;
            }
            auto listing = d.value.list();
            if (listing.hasError)
            {
                complete = false;
                return spoil("a key's tree walk cannot list " ~ path);
            }
            string[] names;
            while (true)
            {
                auto more = listing.value.next();
                if (more.hasError)
                {
                    complete = false;
                    spoil("a key's tree walk cannot list " ~ path);
                }
                if (more.hasError || !more.value)
                    break;
                names ~= listing.value.front.name.idup;
            }
            // BGS12: the directory, by its identity, when that vouches for
            // its entries; else by their names and kinds as this walk saw them.
            // BGP7: an identity keeps the entries too: a file replaced under
            // its own name moves the directory's times and not what it holds.
            bool noted;
            Fact listed;
            EntryKind[string] kinds;
            if (recording && !spoiledBy.length)
            {
                auto st = d.value.stat(identityMask);
                if (st.hasError)
                    spoil("a key's tree walk cannot stat " ~ path);
                else
                {
                    listed = vouches(st.value) ? Fact.identified(FactKind.tree, FactRoot.worktree, path, st.value)
                        : Fact(FactKind.treeEntries, FactRoot.worktree, path);
                    noted = true;
                }
            }
            scope (exit)
                if (noted)
                {
                    listed.digest = entriesDigest(kinds);
                    fact(listed);
                }
            foreach (n; names)
            {
                const child = path ~ "/" ~ n;
                auto st = d.value.statAt(n);
                if (st.hasError)
                {
                    complete = false;
                    spoil("a key's tree walk cannot stat " ~ child);
                    continue;
                }
                kinds[n] = st.value.kind;
                if (st.value.kind == EntryKind.directory)
                    walk(child);
                else if (st.value.kind == EntryKind.regular || st.value.kind == EntryKind.symlink)
                {
                    // A link is read where it leads in the worktree, as a tool
                    // searching the root reads it; one that leads elsewhere, or
                    // to a directory, is more than this walk can describe.
                    ubyte[32] digest;
                    // A file the run's own actions write is read afresh.
                    // No fact says what it held, so no record rests on it.
                    if (mutable(child))
                        spoil("a key's tree walk reads " ~ child ~ ", which the run writes");
                    if (digestOf(child, digest, fresh: mutable(child)))
                        lines ~= child ~ " " ~ hexOf(digest);
                    else
                        complete = false;
                }
            }
        }
        walk(dir, true);
        return hexOf(blake3(lines.sort.release.join("\n")));
    }

    private string lookupProbes; // BGP7: what of the listings the last lookup rested on (`FastHit.probes`)

    // The result `a`'s declared key leads to, if the store holds one: for a
    // compile, through the most recently used manifest whose files hold the
    // digests it records and whose absent candidates are still absent (BGK3).
    // `conservative` says the hit is a failure under its BGK6 key.
    private const(ResultRecord)* lookup(ref const Action a, string declared, out bool conservative)
    {
        bool cut;
        return lookup(a, declared, conservative, cut);
    }

    // ditto; `cut` says the hit came through unread bodies (BGK10), and
    // `wanted`, when given, is the one result a manifest may lead to. A lookup
    // that only `looks`, a check's, leaves the manifests as they are (BGS9).
    private const(ResultRecord)* lookup(ref const Action a, string declared, out bool conservative, out bool cut,
        string wanted = null, bool looks = false)
    {
        // BGS6: a success must record each file the action declares.
        string[] required;
        foreach (ref o; a.outputs)
            if (!o.tree)
                required ~= o.path;
        lookupProbes = null;
        if (!withManifest(a))
            return withStore!((ref s) => s.find(declared, required))(this);
        lookupProbes = "-";
        const spanList = planSpanBegin("run: manifest lists read");
        auto list = withStore!((ref s) => s.manifests(declared))(this);
        planSpanEnd(spanList);
        // BGK10: a module may have changed in bodies the compile never read.
        // A manifest that names every file as it is wins first: another
        // worktree's, under the same key, is masked only when none does,
        // and the hit's manifest then names the file as it now is.
        foreach (masking; [false, true])
        foreach (ref m; list)
        {
            Manifest now;
            const spanHolds = planSpanBegin("run: manifests checked");
            const held = holds(m, now, masking);
            planSpanEnd(spanHolds);
            if (!held)
                continue;
            const key = resultKey(declared, m);
            if (wanted.length && key != wanted)
                continue;
            if (auto r = withStore!((ref s) => s.find(key, required))(this))
            {
                auto spanUse = PlanSpan("run: manifest use");
                cut = now.files.length > 0;
                if (looks)
                    return r;
                // BGP7: what of the listings it rests on: its block alone, the
                // list starting with it, so no manifest before it is looked at.
                if (withStore!((ref s) => s.useManifest(declared, cut ? now : m, key, list, cut))(this)
                        && !m.absent.canFind!(p => !p.startsWith("/nix/store/")))
                    lookupProbes = m.probes;
                return r;
            }
        }
        // A failure published without a manifest (BGA9), under the
        // conservative key of the roots it searched.
        const conservativeKey = failureKey(a, declared);
        if (auto r = conservativeKey.length
                ? withStore!((ref s) => s.find(conservativeKey))(this) : null)
            if (r.status != 0)
            {
                conservative = true;
                return r;
            }
        return null;
    }

    // The conservative key of a compile's failure (BGA9, BGK6): its declared
    // key and the digest of every file beneath each worktree root it searches,
    // its C roots with C sources; null when a root lies outside the worktree
    // and the store, or a walk was incomplete: such a failure is not kept.
    private string failureKey(ref const Action a, string declared)
    {
        string s = "failure " ~ declared ~ "\n";
        bool keyed = true;
        a.action.match!(
            (ref const ProcessAction p) {
                string[] d, c, cFiles;
                bool hasC;
                searchRoots(p.argv, d, c, cFiles, hasC);
                foreach (dir; hasC ? d ~ c : d)
                {
                    string named;
                    final switch (placeOf(dir, named))
                    {
                    case Place.worktree:
                        bool complete;
                        s ~= "root " ~ named ~ " " ~ treeDigest(named, complete) ~ "\n";
                        keyed = keyed && complete;
                        break;
                    case Place.external:
                        keyed = false;
                        break;
                    case Place.store:
                    case Place.placeholder:
                        break;
                    }
                }
            },
            (ref const _) {});
        return keyed ? declaredKeyOf(s) : null;
    }

    private bool holds(const ref Manifest m)
    {
        Manifest now;
        return holds(m, now, true);
    }

    /*
    Whether `m` holds, its files read once per run. BGK10: a masked entry
    whose file's bytes changed holds while the file masks to the text it
    records; `now` is then `m` with each such entry naming the file's
    current bytes and bodies, and has no files when none changed. Without
    `masking`, every file must hold its recorded bytes.
    */
    private bool holds(const ref Manifest m, out Manifest now, bool masking)
    {
        ManifestEntry[] moved;
        foreach (i, ref f; m.files)
        {
            if (f.path.startsWith("/nix/store/"))
                continue; // a store path's content is its name's
            ubyte[32] d;
            if (!digestOf(f.path, d))
                return false;
            if (d == f.digest)
                continue;
            MaskedSpan[] located;
            if (!masking || !f.isMasked || !masksAlike(f, d, located))
                return false;
            if (!moved.length)
            {
                moved = new ManifestEntry[](m.files.length);
                foreach (j, ref g; m.files)
                    moved[j] = ManifestEntry(g.path, g.digest, g.unread.dup, g.masked);
            }
            moved[i].digest = d;
            moved[i].unread = toStoreSpans(located);
        }
        if (moved.length)
        {
            now = cast(Manifest) m;
            now.files = moved;
        }
        // BGK2: a run validates each directory it lists once, so the
        // listings start their one check with the run.
        foreach (path; m.absent)
            if (!path.startsWith("/nix/store/") && listed(path))
                return false;
        if (!m.probes.length)
            return true;
        // BGK2: a run decides each probe block once, as it hashes each file
        // once: the manifests of a key's variants, and of the compiles that
        // search the same roots, share it.
        if (auto known = m.probes in blockHolds)
            return *known;
        const block = m.block !is null ? m.block
            : withStore!((ref s) => s.probes(m.probes))(this);
        bool stable;
        const held = block !is null && probesHold(*block, stable);
        // A block with a lookup the run's own actions may change is decided
        // each time.
        if (block !is null && stable)
            blockHolds[m.probes] = held;
        return held;
    }

    private bool[string] blockHolds; // each probe block's verdict this run, by its digest

    /*
    Whether every absent candidate `p` stands for is still absent (BGK2), as
    `eachAbsent` with `listed` decides it, a lookup's candidates under a
    root decided once per run: the same module is searched for under the
    same roots by most of a run's compiles. A lookup the run's own actions
    may change (under a root in the run directory or the cache, or one whose
    stem or candidates climb) is decided every time, and `stable` says
    whether every lookup was decided once: only then may the verdict stand
    for the run.
    */
    private bool probesHold(const ref Probes p, out bool stable)
    {
        import std.array : join;
        import sparkles.build_graph.probes : under, unresolved;

        // A decision is kept as the first candidate present, plus one.
        if (p.candidates.length >= ubyte.max)
            return eachAbsent(p, (string path) => !listed(path));
        stable = true;
        enum Root : ubyte { kept, immutable_, changing }
        Root kind(string r) => isImmutableRoot(r) ? Root.immutable_
            : mutable(r) || r.canFind("..") ? Root.changing : Root.kept;
        const candidatesClimb = p.candidates.canFind!(c => c.canFind(".."));
        uint idOf(string r)
        {
            if (auto id = r in rootIds)
                return *id;
            const id = cast(uint) rootIds.length;
            rootIds[r] = id;
            return id;
        }
        // Each lookup's decisions, by root id: zero while undecided.
        static ubyte[]* decisions(ref ubyte[][string] by, string name)
        {
            if (auto d = name in by)
                return d;
            by[name] = null;
            return name in by;
        }
        auto ids = new uint[p.roots.length];
        auto kinds = new Root[p.roots.length];
        foreach (i, r; p.roots)
        {
            ids[i] = idOf(r);
            kinds[i] = kind(r);
        }
        const candidates = p.candidates.join(" ");
        auto byStem = candidates in firstPresent;
        if (byStem is null)
        {
            firstPresent[candidates] = null;
            byStem = candidates in firstPresent;
        }
        foreach (ref m; p.modules)
        {
            const last = m.root == unresolved ? p.roots.length : m.root + 1;
            ubyte[]* decided;
            foreach (i; 0 .. last)
            {
                const below = m.root == unresolved || i < m.root ? p.candidates.length : m.candidate;
                if (!below || kinds[i] == Root.immutable_)
                    continue;
                // Classified by where its candidates lie, not only its root: with the
                // cache inside the worktree, a stem may reach into it.
                if (kinds[i] == Root.changing || candidatesClimb || !normalized(m.stem)
                    || cacheShared && mutable(under(p.roots[i], m.stem)))
                {
                    stable = false;
                    foreach (c; p.candidates[0 .. below])
                        if (listed(under(p.roots[i], m.stem ~ c)))
                            return false;
                    continue;
                }
                if (decided is null)
                    decided = decisions(*byStem, m.stem);
                if ((*decided).length <= ids[i])
                    (*decided).length = rootIds.length;
                if (!(*decided)[ids[i]])
                    (*decided)[ids[i]] = cast(ubyte)(firstCandidate(p.roots[i], m.stem, p.candidates) + 1);
                if ((*decided)[ids[i]] - 1 < below)
                    return false;
            }
        }
        foreach (ref s; p.strings)
        {
            const last = s.root == unresolved ? p.stringRoots.length : s.root;
            ubyte[]* decided;
            foreach (r; p.stringRoots[0 .. last])
            {
                const k = kind(r);
                if (k == Root.immutable_)
                    continue;
                if (k == Root.changing || s.name.canFind("..") || cacheShared && mutable(under(r, s.name)))
                {
                    stable = false;
                    if (listed(under(r, s.name)))
                        return false;
                    continue;
                }
                if (decided is null)
                    decided = decisions(stringPresent, s.name);
                const id = idOf(r);
                if ((*decided).length <= id)
                    (*decided).length = rootIds.length;
                if (!(*decided)[id])
                    (*decided)[id] = listed(under(r, s.name)) ? 1 : 2;
                if ((*decided)[id] == 1)
                    return false;
            }
        }
        return true;
    }

    // The first of `candidates` that `listed` finds for `stem` under `root`,
    // or past the last, read from the listing of the directory they lie in:
    // one listing answers every candidate in it (BGK2).
    private size_t firstCandidate(string root, string stem, const string[] candidates)
    {
        import sparkles.build_graph.listings : ListingClock, Presence;
        import sparkles.build_graph.probes : under;

        size_t oneByOne()
        {
            foreach (k, c; candidates)
                if (listed(under(root, stem ~ c)))
                    return k;
            return candidates.length;
        }
        const path = under(root, stem);
        const absolute = path.startsWith("/");
        const body = absolute ? path[1 .. $] : path;
        if (path.startsWith("$") || !normalized(body) || candidates.canFind!(c => c.canFind("..")))
            return oneByOne();
        size_t slash = body.length;
        while (slash > 0 && body[slash - 1] != '/')
            --slash;
        const dir = slash ? body[0 .. slash - 1] : "";
        const base = body[slash .. $];
        const clock = ListingClock(clocked, clockNs, clockDevice);
        Presence listingOf(string d, out const(bool)[string] names)
            => absolute ? listings.listing(system, d, clock, "/", names)
                : listings.listing(worktree, d, clock, ".", names);
        const(bool)[string] names, inside;
        final switch (listingOf(dir, names))
        {
        case Presence.unknown:
            return oneByOne();
        case Presence.absent:
            return candidates.length; // every candidate lies beneath it
        case Presence.present:
            break;
        }
        bool insideRead;
        Presence insideState;
        foreach (k, c; candidates)
        {
            if (!c.canFind('/'))
            {
                if ((base ~ c) in names)
                    return k;
            }
            else if (c.length > 1 && c[0] == '/' && !c[1 .. $].canFind('/') && c[1 .. $] != ".")
            {
                // A candidate inside the stem's own directory, which is
                // missing unless its parent lists it.
                if (base !in names)
                    continue;
                if (!insideRead)
                {
                    insideState = listingOf(body, inside);
                    insideRead = true;
                }
                if (insideState == Presence.unknown ? listed(under(root, stem ~ c))
                        : insideState == Presence.present && c[1 .. $] in inside)
                    return k;
            }
            else if (listed(under(root, stem ~ c)))
                return k;
        }
        return candidates.length;
    }

    // BGK2's decisions this run, a lookup's under each root (by `rootIds`):
    // a module's by its candidates and stem, the first candidate present plus
    // one (past the last when none is); a string import's by its name, one
    // when present and two when absent. Zero is undecided.
    private uint[string] rootIds;
    private ubyte[][string][string] firstPresent;
    private ubyte[][string] stringPresent;

    /*
    Whether a path exists, by its directory's listing while that listing is
    current (BGK2, `sparkles.build_graph.listings`): a manifest's probes stand
    for tens of thousands of candidates in a few hundred directories, most of
    them missing. A path in the run directory, which the run's own actions
    write, and one no listing can answer for are looked up directly.
    */
    private bool listed(string path)
    {
        import std.algorithm.iteration : filter;
        import std.array : array, join, split;
        import sparkles.build_graph.listings : ListingClock, Presence;

        // What the run's own actions write is looked up every time.
        if (mutable(path))
            return present(path);
        // Normalized, as the listings key directories: no empty or `.`
        // component, and a `..` one is looked up itself. Most candidates are
        // normalized already and are sliced, not copied: a warm run checks
        // millions.
        const body = path.startsWith("/") ? path[1 .. $] : path;
        string dir, name;
        if (normalized(body))
        {
            size_t slash = body.length;
            while (slash > 0 && body[slash - 1] != '/')
                --slash;
            dir = slash ? body[0 .. slash - 1] : "";
            name = body[slash .. $];
        }
        else
        {
            const parts = path.split('/').filter!(c => c.length && c != ".").array;
            if (!parts.length || parts.canFind(".."))
                return present(path);
            dir = parts[0 .. $ - 1].join("/");
            name = parts[$ - 1];
        }
        // Dated by the store's clock probe (BGK5): the file system's, not
        // this process's.
        const clock = ListingClock(clocked, clockNs, clockDevice);
        const answer = path.startsWith("/") ? listings.of(system, dir, name, clock, "/")
            : listings.of(worktree, dir, name, clock, ".");
        return answer == Presence.unknown ? present(path) : answer == Presence.present;
    }

    // Whether `p` is a non-empty relative path with no empty, `.` or `..`
    // component.
    private static bool normalized(string p) @safe pure nothrow @nogc
    {
        if (!p.length)
            return false;
        size_t start;
        foreach (i; 0 .. p.length + 1)
            if (i == p.length || p[i] == '/')
            {
                const c = p[start .. i];
                if (!c.length || c == "." || c == "..")
                    return false;
                start = i + 1;
            }
        return true;
    }

    // BGK2: the directories this run listed, closed by `finish`.
    private DirectoryListings!(Dir!(BlockingVfs, Rights.readOnly)) listings;

    // Links `id`'s output directory to a published result and takes its
    // outputs' digest for the consumers' keys.
    private bool adopt(TaskId id, const ref ResultRecord r)
    {
        auto spanAdopt = PlanSpan("run: adopted");
        if (!linkResult(id, r.resultKey))
            return false;
        outputsDigestOf[id.text] = r.outputsDigest;
        noteLibraries(id, r);
        return true;
    }

    // Links `id`'s output directory to the result published under `key`.
    private bool linkResult(TaskId id, string key)
    {
        const name = layout.outOf(id);
        // A hit measures nothing: it needs no `measure/` directory, and the
        // parents of its link, which other actions share, are made once.
        const parentPath = relativeToRun(parentOf(name));
        // One gone since is made again.
        const made = (parentPath in madeParents) !is null;
        auto parent = made ? run_.walk(parentPath) : run_.walkAll(parentPath);
        if (made && parent.hasError)
            parent = run_.walkAll(parentPath);
        if (parent.hasError)
            return false;
        madeParents[parentPath] = true;
        return !parent.value.symlinkAt(baseNameOf(name), linkTo(name).replace("{}", key)).hasError;
    }

    private string[string] explainedResultKey; // idPath(producer) -> resultKey for read-only explain

    // Maps a `$RUN`-relative path (`out/<idPath>[/<subpath>]`) to the producer's
    // stored result directory beneath `cacheRoot` during read-only `explain`.
    private bool explainStorePath(string runRel, out string storeRel) const @safe pure
    {
        import sparkles.store.store : layoutDir;

        if (!runRel.startsWith("out/"))
            return false;
        const tail = runRel[4 .. $];
        string bestKey;
        string bestResult;
        foreach (k, rk; explainedResultKey)
        {
            if (k.length > bestKey.length && (tail == k || tail.startsWith(k ~ "/")))
            {
                bestKey = k;
                bestResult = rk;
            }
        }
        if (!bestKey.length)
            return false;
        const sub = tail.length > bestKey.length ? tail[bestKey.length .. $] : "";
        storeRel = "build/" ~ layoutDir ~ "/results/" ~ bestResult ~ "/out" ~ sub;
        return true;
    }

    private bool[string] madeParents; // the run directory's link parents made this run

    // The regular files beneath `id`'s output directory, its `output.log`
    // aside, sorted by path.
    private OutputRecord[] outputsOf(TaskId id)
    {
        import std.algorithm.sorting : sort;
        import sparkles.base.hash.blake3 : blake3;
        import sparkles.base.vfs.types : EntryKind;

        OutputRecord[] records;
        void walk(D)(ref D dir, string prefix)
        {
            auto listing = dir.list();
            if (listing.hasError)
                return;
            string[] files, dirs;
            while (true)
            {
                auto more = listing.value.next();
                if (more.hasError || !more.value)
                    break;
                const e = listing.value.front;
                const n = e.name.idup;
                auto st = dir.statAt(n);
                if (st.hasError)
                    continue;
                if (st.value.kind == EntryKind.directory)
                    dirs ~= n;
                else if (st.value.kind == EntryKind.regular)
                {
                    const path = prefix ~ n;
                    if (path == "output.log")
                        continue;
                    ubyte[] bytes;
                    if (readBytes(dir, n, bytes))
                    {
                        auto o = OutputRecord(path, bytes.length, st.value.executable, blake3(bytes));
                        // BGK9: an object's or archive's library names, from the
                        // bytes in hand, for the links above it.
                        if (path.endsWith(".o") || path.endsWith(".a"))
                        {
                            import sparkles.build_graph.deplibs : dependentLibraries;

                            o.libraries = dependentLibraries(bytes);
                            o.librariesKnown = true;
                            foreach (name; o.libraries)
                                if (name.canFind('\t') || name.canFind('\n'))
                                    o.librariesKnown = false; // not kept: read again
                            if (!o.librariesKnown)
                                o.libraries = null;
                        }
                        records ~= o;
                    }
                }
            }
            foreach (d; dirs)
            {
                auto sub = dir.walk(d);
                if (!sub.hasError)
                    walk(sub.value, prefix ~ d ~ "/");
            }
        }
        auto out_ = run_.walk(relativeToRun(layout.outOf(id)));
        if (!out_.hasError)
            walk(out_.value, "");
        return records.sort!((x, y) => x.path < y.path).release;
    }

    /*
    BGK8: the first file a compile's manifest lists that lies outside every
    root it declares, or null: its import, string import and C include
    roots and its sources, as its arguments name them; the outputs of the
    generators it reads (`$RUN/out/`); and the store, which holds the
    toolchain and the registry sources.
    */
    private string outsideRoots(ref const Action a, const ref Manifest m)
    {
        string[] roots;
        a.action.match!(
            (ref const ProcessAction p) {
                // A shader compiler's roots are its device configuration's.
                foreach (dir; shaderRoots(p.argv, withSources: true))
                    roots ~= dir;
                foreach (arg; p.argv)
                {
                    import std.path : buildNormalizedPath;

                    // A recipe's own `dflags "-I…"` states a root as surely
                    // as its `importPaths` (an example's sibling module).
                    foreach (prefix; ["-I=", "-J=", "-P-I", "-I", "-J"])
                        if (arg.startsWith(prefix) && arg.length > prefix.length)
                        {
                            roots ~= named(buildNormalizedPath(arg[prefix.length .. $]));
                            break;
                        }
                    if (arg.length && arg[0] != '-' && arg[0] != '$' && arg.canFind('/'))
                        roots ~= arg;
                }
            },
            (ref const _) {});
        bool inside(string path)
        {
            if (path.startsWith("/nix/store/") || path.startsWith("$RUN/out/"))
                return true;
            foreach (r; roots)
            {
                const root = r.length > 1 && r[$ - 1] == '/' ? r[0 .. $ - 1] : r;
                if (path == root || path.startsWith(root ~ "/"))
                    return true;
            }
            return false;
        }
        foreach (ref f; m.files)
            if (!inside(f.path))
                return f.path;
        return null;
    }

    /*
    BGK2: a compile's manifest from the fork's dependency output, in its
    measurement directory: each file it read with the digest of what it
    read, and each absent candidate. A path in the run directory is named
    from it (`$RUN/…`), so the manifest is the same in every run. BGK7: a
    worktree file whose bytes now differ from what the compiler read
    conflicts, and the result is not published.
    */
    private bool readManifest(TaskId id, out Manifest m, out string why)
    {
        const measure = relativeToRun(layout.measureOf(id));
        string digestsText, absentText, probesText;
        const haveProbes = readAll(run_, measure ~ "/probes", probesText);
        if (!readAll(run_, measure ~ "/digests", digestsText) || !haveProbes && !readAll(run_, measure ~ "/absent", absentText))
        {
            why = "the compiler wrote no dependency digests";
            return false;
        }
        import std.string : lineSplitter;

        foreach (line; digestsText.lineSplitter)
        {
            ManifestEntry e;
            if (line.length < 67 || !parseHex(line[0 .. 64], e.digest))
                continue;
            e.path = named(line[66 .. $].idup);
            if (!e.path.startsWith("/nix/store/"))
            {
                ubyte[32] now;
                if (!digestOf(e.path, now, fresh: true) || now != e.digest)
                {
                    why = unstableInput ~ e.path ~ " changed while the compiler ran";
                    return false;
                }
            }
            m.files ~= e;
        }
        if (dropAbsentCandidates)
            return true;
        // The candidates under a store root are never checked (a store path's
        // contents are its name's), so neither are they kept.
        void absent(string path)
        {
            const n = named(path);
            if (!isImmutableRoot(n))
                m.absent ~= n;
        }
        if (!haveProbes)
        {
            foreach (path; makeRulePrerequisites(absentText))
                absent(path);
            return true;
        }
        Probes reported;
        string[] rest;
        if (!parseProbes(probesText, reported, rest))
        {
            why = "the compiler's search probes are malformed";
            return false;
        }
        foreach (path; rest)
            absent(path);
        auto block = new Probes;
        *block = reported.withoutImmutableRoots((string r) => named(r));
        if (block.modules.length || block.strings.length)
        {
            m.block = block;
            m.probes = block.digest;
        }
        maskUnread(id, m, reported);
        return true;
    }

    /*
    BGK10: masks, in `m`, each module the compile imported that its compiler
    lists with bodies it never read (`--makedeps-bodies`): a file in the
    worktree that no string import read, whose bytes are those the compiler
    read, keyed by its text with each of those bodies masked that can be
    ($(REF maskableSpans, sparkles,d_source,bodies)). Any other entry stays
    keyed by its bytes. Without a parse check, or the compiler's list,
    nothing is masked.
    */
    private void maskUnread(TaskId id, ref Manifest m, const ref Probes reported)
    {
        import sparkles.base.hash.blake3 : blake3, Blake3;
        import sparkles.build_graph.store : parseSpans;

        if (layout.bodyParses is null)
            return;
        string listing;
        if (!readAll(run_, relativeToRun(layout.measureOf(id)) ~ "/bodies", listing))
            return;
        const listed = parseBodyListing(listing, (string p) => named(p));
        if (!listed.length)
            return;
        // A file a string import read is keyed by every byte of it.
        bool[string] stringImported;
        foreach (ref s; reported.strings)
            if (s.root != unresolved)
                stringImported[named(under(reported.stringRoots[s.root], s.name))] = true;
        foreach (ref e; m.files)
        {
            auto spans = e.path in listed;
            if (spans is null || e.path in stringImported || e.path.startsWith("/") || e.path.startsWith("$"))
                continue;
            string key = hexOf(e.digest);
            foreach (span; *spans)
                key ~= text(" ", span.first, "-", span.last);
            auto known = key in maskedAt;
            if (known is null)
            {
                MaskedFile found;
                ubyte[] bytes;
                if (worktreeBytes(e.path, bytes) && blake3(bytes) == e.digest)
                {
                    const source = cast(const(char)[]) bytes;
                    found.unread = maskableSpans(source, *spans, &parsesOnce);
                    Blake3 hasher;
                    if (found.unread.length
                            && maskBodies(source, found.unread, &parsesOnce, (const(char)[] p) { hasher.put(p); }))
                        found.masked = hasher.finish();
                    else
                        found.unread = null;
                }
                maskedAt[key] = found;
                known = key in maskedAt;
            }
            e.unread = toStoreSpans(known.unread);
            e.masked = known.masked;
        }
    }

    // BGK10: a file's masking, by its digest and the bodies listed: the
    // bodies masked, none when none can be, and the masked text's digest.
    private static struct MaskedFile
    {
        MaskedSpan[] unread;
        ubyte[32] masked;
    }
    private MaskedFile[string] maskedAt;

    // BGK10: the parse check, asked once per run for each body's text: the
    // compiles that import a module mostly list the same bodies of it.
    private bool parsesOnce(const(char)[] text_, BodyKind kind) @safe
    {
        const key = (kind == BodyKind.block ? "{" : "=") ~ text_;
        if (auto known = key in bodiesParse)
            return *known;
        const parses = layout.bodyParses(text_, kind);
        bodiesParse[key.idup] = parses;
        return parses;
    }

    private bool[string] bodiesParse;

    /*
    BGK10: whether the file a masked entry names masks, as it now is, to the
    text the entry records: its bodies found where the text before each
    ends, each still a body that parses, and the text outside them the same.
    `now` is the file's digest; `located` the bodies as they now lie. Decided
    once per run for each content and list of bodies.
    */
    private bool masksAlike(const ref ManifestEntry f, const ref ubyte[32] now, out MaskedSpan[] located)
    {
        import sparkles.base.hash.blake3 : blake3, Blake3;

        const key = hexOf(now) ~ " " ~ spansText(f.unread);
        auto known = key in remasked;
        if (known is null)
        {
            Remasked r;
            ubyte[] bytes;
            if (layout.bodyParses !is null && worktreeBytes(f.path, bytes) && blake3(bytes) == now)
            {
                const source = cast(const(char)[]) bytes;
                Blake3 hasher;
                r.masks = maskBodies(source, fromStoreSpans(f.unread), &parsesOnce, (const(char)[] p) { hasher.put(p); },
                    r.located);
                if (r.masks)
                    r.masked = hasher.finish();
            }
            remasked[key] = r;
            known = key in remasked;
        }
        located = known.located.dup;
        return known.masks && known.masked == f.masked;
    }

    private static struct Remasked
    {
        bool masks;
        ubyte[32] masked;
        MaskedSpan[] located;
    }
    private Remasked[string] remasked;

    // A worktree file's bytes, read where its links lead (BGF3).
    private bool worktreeBytes(string path, out ubyte[] bytes)
    {
        string resolved = path;
        if (const r = resolvedPath(worktree, path))
            resolved = r;
        return readBytes(worktree, resolved, bytes);
    }

    // A compiler's path as a manifest names it, normalized (a C file's
    // `#include "../x.h"` reports the path it climbed, which BGK8 must see
    // for where it leads): one in the run directory from `$RUN/`, one in the
    // worktree relative to it (a shader compiler reads its configuration's
    // roots by absolute path), any other as given, so a manifest is the same
    // in every run and every worktree.
    private string named(string reported) const @safe pure
    {
        import std.path : buildNormalizedPath;

        const path = buildNormalizedPath(reported);
        if (path.startsWith(layout.runDirectory ~ "/"))
            return "$RUN/" ~ path[layout.runDirectory.length + 1 .. $];
        if (path.startsWith(layout.root ~ "/"))
            return path[layout.root.length + 1 .. $];
        return path;
    }

    // Forgets what this run read of the worktree and decided from it, so the
    // next key and lookup see it as it now is (BGS9).
    private void forgetReads()
    {
        digests = null;
        treeDigests = null;
        treesIncomplete = null;
        blockHolds = null;
        firstPresent = null;
        stringPresent = null;
        presentNow = null;
        listings.beginCheck();
        store.forgetProbes();
        // A directory replaced under its own name is another one.
        foreach (ref held; heldDirectories)
            held.path = null;
    }

    // The digest of the file a manifest path names, read once per run
    // unless `fresh`.
    private bool digestOf(string path, out ubyte[32] digest, bool fresh = false)
    {
        import sparkles.base.hash.blake3 : blake3;

        consult(path); // BGP7
        if (!fresh)
            if (auto d = path in digests)
            {
                digest = *d;
                if (path.startsWith("$RUN/"))
                    noteRunRead(path);
                return true;
            }
        // BGK5: a worktree file's digest is cached by its identity, on the
        // file system whose clock the store's probe read.
        import sparkles.base.vfs.types : Stat, StatMask;

        // A worktree path is read where its links lead, each resolved from the
        // root, so a link that climbs out of its directory reads (BGF3), and
        // the identity cached is its target's.
        string resolved = path;
        Stat st;
        // A regular file its held directory names: no link to follow.
        const statted = !fresh && heldStat(path, resolved, st);
        if (!statted && !path.startsWith("$RUN/") && !path.startsWith("/"))
            if (const r = resolvedPath(worktree, path))
                resolved = r;
        const cacheable = clocked && !path.startsWith("$RUN/") && !path.startsWith("/");
        bool sameClock;
        if (cacheable)
        {
            if (!statted)
            {
                auto s = statPath(worktree, resolved, identityMask);
                if (!s.hasError)
                    st = s.value;
            }
            sameClock = st.hasIdentity && st.device == clockDevice;
            if (!sameClock)
                st = Stat.init;
            if (sameClock)
            {
                if (st.mtimeNs > clockNs)
                {
                    stats.future(path); // rehashed on every read, and reported
                    spoil(path ~ " is dated in the future");
                }
                else if (!fresh && store.cachedDigest(path, st, digest))
                {
                    digests[path] = digest;
                    noteDigest(path, resolved, true, st, sameClock, digest);
                    return true;
                }
            }
        }
        ubyte[] bytes;
        bool read;
        if (path.startsWith("$RUN/"))
        {
            string storeRel;
            if (layout.explain && explainStorePath(path[5 .. $], storeRel))
                read = readBytes(roCacheRoot, storeRel, bytes);
            else
                // Through the cache's root: a producer's link climbs above the run.
                read = readBytes(cacheRoot, inCache(path[5 .. $]), bytes);
        }
        else if (path.startsWith("/"))
            read = readBytes(system, path[1 .. $], bytes);
        else
        {
            // The bytes as the open file holds them: a file replaced since
            // its stat is cached and recorded by content, not that identity.
            Stat held;
            read = readBytes(worktree, resolved, bytes, held, identityMask);
            if (read && sameClock && (held.device != st.device || held.inode != st.inode || held.size != st.size
                    || held.mtimeNs != st.mtimeNs || held.ctimeNs != st.ctimeNs))
                sameClock = false;
        }
        if (!read)
        {
            if (!fresh)
                noteDigest(path, resolved, false, st, sameClock, digest);
            return false;
        }
        digest = blake3(bytes);
        // A fresh read is no fact, so it answers no later read (BGP7): one that
        // asks again reads, and notes, for itself.
        if (fresh)
            digests.remove(path);
        else
            digests[path] = digest;
        if (sameClock && st.mtimeNs <= clockNs)
            store.cacheDigest(path, st, clockNs, digest);
        if (!fresh)
            noteDigest(path, resolved, true, st, sameClock, digest);
        return true;
    }

    // A directory of the worktree, where its path's links lead, and a handle on it.
    private struct HeldDirectory
    {
        string path;     // as a key or manifest names it
        string resolved; // as `resolvedPath` found it
        Dir!(BlockingVfs, Rights.readOnly) dir;
    }

    private HeldDirectory[8] heldDirectories; // those the last few files were found in
    private size_t heldNext;

    /*
    The worktree file `path` as an entry of its own directory: `resolved`, the
    path `resolvedPath` gives it, and its identity. Files come a directory at
    a time (a tree's walk, a manifest), so the directory is resolved and opened
    once for them. False when the entry is no regular file (a link is followed
    by the caller), when the run's own actions may write it, or when its
    directory cannot be opened. A file so found is one the path named when its
    directory was opened; the fact kept of it is checked by its path.
    */
    private bool heldStat(string path, ref string resolved, out Stat st)
    {
        import core.lifetime : move;
        import sparkles.base.vfs.types : EntryKind;

        if (path.startsWith("/") || mutable(path) || !normalized(path))
            return false;
        size_t slash = path.length;
        while (slash > 0 && path[slash - 1] != '/')
            --slash;
        if (!slash)
            return false;
        const parent = path[0 .. slash - 1], name = path[slash .. $];
        size_t at = heldDirectories.length;
        foreach (i, ref h; heldDirectories)
            if (h.path.length && h.path == parent)
                at = i;
        if (at == heldDirectories.length)
        {
            const r = resolvedPath(worktree, parent);
            // Where a link leads may be the run's own to write.
            if (!r.length || r != parent && mutable(r))
                return false;
            auto d = worktree.walk(r);
            if (d.hasError)
                return false;
            at = heldNext;
            heldNext = (heldNext + 1) % heldDirectories.length;
            heldDirectories[at].path = parent;
            heldDirectories[at].resolved = r;
            heldDirectories[at].dir = move(d.value);
        }
        auto s = heldDirectories[at].dir.statAt(name, identityMask);
        if (s.hasError || s.value.kind != EntryKind.regular)
            return false;
        resolved = heldDirectories[at].resolved ~ "/" ~ name;
        st = s.value;
        return true;
    }

    /*
    Whether `name` is in the directory `dir` of the Nix store (absolute): 1
    there, 0 not, -1 when it cannot be listed through no link. A store path's
    contents never change, so each directory is listed once a run; that the
    store path is there is the fact `present` keeps.
    */
    private int inStoreDirectory(string dir, string name)
    {
        auto known = dir in storeDirectories;
        if (known is null)
        {
            storeDirectories[dir] = StoreDirectory.init;
            known = dir in storeDirectories;
            if (openNoLinks)
            {
                auto d = systemNoLinks.walk(dir[1 .. $]);
                if (!d.hasError)
                {
                    auto listing = d.value.list();
                    known.listed = !listing.hasError;
                    while (known.listed)
                    {
                        auto more = listing.value.next();
                        if (more.hasError)
                            known.listed = false;
                        if (more.hasError || !more.value)
                            break;
                        known.names[listing.value.front.name.idup] = true;
                    }
                }
            }
        }
        if (!known.listed)
            return -1;
        if (name in known.names)
            return 1;
        // A file system that may fold case is asked for a name listed nowhere.
        version (OSX)
            return -1;
        else
            return 0;
    }

    private struct StoreDirectory
    {
        bool listed;
        bool[string] names;
    }

    private StoreDirectory[string] storeDirectories; // the Nix store's, listed this run

    // A key or lookup read `path` in the run directory, for the running task.
    private void noteRunRead(string path)  pure nothrow
    {
        if (!recording)
            return;
        runReads ~= path;
        runReadTasks ~= currentTask; // BGP7
    }

    // BGS12: the fact a file's digest, or its failed read, rests on.
    private void noteDigest(string path, string resolved, bool read, const ref Stat st, bool sameClock,
        const ref ubyte[32] digest)
    {
        if (!recording || spoiledBy.length)
            return;
        if (path.startsWith("$RUN/"))
        {
            // A producer's output, which its recorded result must hold.
            if (!path.startsWith("$RUN/out/"))
                spoil("a key reads " ~ path);
            else
                noteRunRead(path);
            return;
        }
        const root = path.startsWith("/") ? FactRoot.system : FactRoot.worktree;
        if (root == FactRoot.system && within(path, layout.runDirectory))
            return spoil("a key reads " ~ path ~ ", which the run writes");
        Fact f;
        if (!read)
            f = Fact(FactKind.unread, root, path, resolved);
        else if (root == FactRoot.worktree && sameClock && vouches(st))
        {
            f = Fact.identified(FactKind.file, root, path, st);
            f.target = resolved;
        }
        else
        {
            f = Fact(FactKind.hash, root, path, resolved);
            f.digest = digest;
        }
        fact(f);
    }

    // Whether `st`'s identity vouches for what was read under it (BGK5):
    // both its times predate the run's clock by two seconds, which no one
    // can set back.
    private bool vouches(const ref Stat st) const @safe pure nothrow @nogc
    {
        enum racy = 2_000_000_000L;
        return clocked && st.hasIdentity && st.hasMtime && st.hasCtime && !st.ctimeSettable
            && st.device == clockDevice && st.mtimeNs < clockNs - racy && st.ctimeNs < clockNs - racy;
    }

    // Notes that `path` was found there, or missing, by a stat of the
    // caller's own: the fact the record keeps, unless an earlier answer this
    // run kept says otherwise.
    private void found(string path, bool there)
    {
        if (present(path) != there)
            spoil(path ~ " was seen two ways in one run");
    }

    // Whether a manifest path names an entry that exists.
    private bool present(string path)
    {
        ++presentAsked;
        if (path.startsWith("$RUN/"))
        {
            // A producer's output, which its recorded result must hold (BGS12).
            if (!path.startsWith("$RUN/out/"))
                spoil("a lookup asks for " ~ path);
            string storeRel;
            const found = (layout.explain && explainStorePath(path[5 .. $], storeRel))
                ? !statPath(roCacheRoot, storeRel).hasError
                : !statPath(cacheRoot, inCache(path[5 .. $])).hasError;
            if (path.startsWith("$RUN/out/") && recording)
            {
                runProbes ~= RunProbe(path, found);
                runProbeTasks ~= currentTask; // BGP7
            }
            return found;
        }
        // Once per run, as a file is hashed once (BGK5): but a path the run's
        // own actions may write, and one that climbs.
        const memo = !mutable(path) && normalized(path.length && path[0] == '/' ? path[1 .. $] : path);
        if (memo)
            if (auto known = path in presentNow)
                return *known;
        // In the Nix store, a directory's one listing answers for all its names.
        int inStore = -1;
        if (memo && path.startsWith("/nix/store/"))
        {
            size_t slash = path.length;
            while (slash > 0 && path[slash - 1] != '/')
                --slash;
            if (slash > "/nix/store/".length)
                inStore = inStoreDirectory(path[0 .. slash - 1], path[slash .. $]);
        }
        const found = inStore < 0 ? presentAt(path) : inStore == 1;
        if (memo)
            presentNow[path] = found;
        if (recording && !spoiledBy.length)
        {
            if (mutable(path))
                spoil("a lookup asks for " ~ path ~ ", which the run writes");
            else if (path.startsWith("/nix/store/") && (inStore >= 0 || withinStorePath(path, found)))
            {
                // A store path's contents never change: what lies in it, reached
                // through no link, is settled by whether it is there.
                size_t end = "/nix/store/".length;
                while (end < path.length && path[end] != '/')
                    ++end;
                const storePath = path[0 .. end];
                auto f = Fact(FactKind.present, FactRoot.system, storePath);
                if (f.key !in factSeen)
                {
                    f.exists = presentAt(storePath);
                    fact(f);
                }
            }
            else
            {
                // A directory is no file a key reads: which it is, is kept.
                auto f = Fact(FactKind.present, path.startsWith("/") ? FactRoot.system : FactRoot.worktree, path,
                    exists: found);
                if (found)
                {
                    const st = path.startsWith("/") ? statPath(system, path[1 .. $]) : statPath(worktree, path);
                    if (st.hasError)
                        spoil(path ~ " was seen two ways in one run");
                    else
                        f.entry = st.value.kind;
                }
                fact(f);
            }
        }
        return found;
    }

    // Opens `systemNoLinks`, the root that refuses every link, once.
    private bool openNoLinks()
    {
        import core.lifetime : move;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

        if (!systemNoLinksOpen)
        {
            auto r = openRoot!(Rights.readOnly)(vfs, "/", ambientAuthority(),
                ResolvePolicy(SymlinkPolicy.none, DotDotPolicy.reject, crossMounts: true));
            if (r.hasError)
                return false;
            systemNoLinks = move(r.value);
            systemNoLinksOpen = true;
        }
        return true;
    }

    /*
    BGS12: whether `path`, in the Nix store, was answered within its own store
    path: through no link (one may lead to a directory that changes), as
    present, or as absent from a directory that is there. A root that refuses
    every link says so.
    */
    private bool withinStorePath(string path, bool found)
    {
        import sparkles.base.vfs.types : EntryKind;

        if (!openNoLinks)
            return false;
        import sparkles.base.io.errors : ErrorKind;

        const inRoot = path[1 .. $];
        auto exact = statPath(systemNoLinks, inRoot);
        if (found)
            return !exact.hasError;
        // Absent itself, not unreadable, in a directory that is there.
        if (!exact.hasError || exact.error.kind != ErrorKind.notFound)
            return false;
        size_t slash = inRoot.length;
        while (slash > 0 && inRoot[slash - 1] != '/')
            --slash;
        auto parent = statPath(systemNoLinks, inRoot[0 .. slash - 1]);
        return !parent.hasError && parent.value.kind == EntryKind.directory;
    }

    private Dir!(BlockingVfs, Rights.readOnly) systemNoLinks;
    private bool systemNoLinksOpen;

    // Whether the worktree or absolute path `path` names an entry now.
    private bool presentAt(string path)
        => path.startsWith("/") ? !statPath(system, path[1 .. $]).hasError : !statPath(worktree, path).hasError;

    private bool[string] presentNow; // each path's presence this run, by its name

    /*
    Whether the run's own actions may write `path`, as a manifest or a
    key names it: a placeholder's (`$RUN/…`), one beneath the run directory
    or the cache, absolutely or, with the cache inside the worktree,
    relative to it.
    */
    private bool mutable(string path) const @safe pure nothrow
    {
        // `./x` is `x`, as a tree walk from `.` spells it.
        while (path.length > 2 && path[0 .. 2] == "./")
            path = path[2 .. $];
        if (path.length && path[0] == '$')
            return true;
        if (path.length && path[0] == '/')
            return within(path, layout.cache) || within(path, layout.runDirectory);
        // The worktree is the cache: every path in it is the run's to write.
        if (layout.cache.length && layout.cache == layout.root)
            return true;
        return within(path, cacheInTree);
    }

    // Whether the worktree directory `dir` holds the cache beneath it.
    private bool holdsCache(string dir) const @safe pure nothrow
        => cacheShared && (dir == "." || !dir.length || !cacheInTree.length || within(cacheInTree, dir));

    // Whether the cache lies in the worktree, or is it.
    private bool cacheShared() const @safe pure nothrow
        => layout.cache.length && (layout.cache == layout.root || cacheInTree.length);

    // The cache's path in the worktree, when it lies there.
    private string cacheInTree() const @safe pure nothrow
        => within(layout.cache, layout.root) && layout.cache != layout.root ? layout.cache[layout.root.length + 1 .. $]
            : null;

    // Whether `p` is `dir` or lies beneath it, `dir` with or without a
    // trailing slash.
    private static bool within(string p, string dir) @safe pure nothrow @nogc
    {
        while (dir.length > 1 && dir[$ - 1] == '/')
            dir = dir[0 .. $ - 1];
        return dir.length && (p == dir || p.length > dir.length && p[0 .. dir.length] == dir && p[dir.length] == '/');
    }

    // A path relative to the run directory, as the cache's root names it.
    private string inCache(string path) const @safe pure
        => layout.runDirectory[layout.cache.length + 1 .. $] ~ "/" ~ path;

    private string relativeToRun(string path) const @safe pure
        => path.length > layout.runDirectory.length ? path[layout.runDirectory.length + 1 .. $] : "";

    // The relative link from the directory holding `name` to a result's
    // `out/`, `{}` standing for its key.
    private string linkTo(string name) const @safe pure
    {
        string up;
        foreach (c; parentOf(name)[layout.cache.length + 1 .. $])
            if (c == '/')
                up ~= "../";
        return up ~ "../build/v" ~ layoutVersion.text ~ "/results/{}/out";
    }

    // The action's `out` and `measure` directories, beneath the run's root.
    private bool makeDirectories(TaskId id) @safe
    {
        foreach (dir; [layout.outOf(id), layout.measureOf(id)])
            if (run_.walkAll(dir[layout.runDirectory.length + 1 .. $]).hasError)
                return false;
        return true;
    }

    /*
    The test-root generator: its arguments are the package directory
    relative to the worktree, the output path, the import roots relative
    to the package, `--`, then the tested sources relative to the package.
    Reads each source's module name through the worktree's root and writes
    the module into the output directory.
    */
    TaskOutcome generateTestRoot(ref TaskContext!Sched ctx, const ref InProcessAction a) @system
    {
        import sparkles.base.vfs.types : OpenMode;
        import sparkles.build_primitives.task.model : FailureReason, Failed, OutputStream, Succeeded;

        TaskOutcome fail(string why)
        {
            ctx.output(OutputStream.stderr, why);
            return TaskOutcome(Failed(FailureReason.exitStatus, 1));
        }
        if (a.arguments.length < 3)
            return fail("generate:test-root-module: too few arguments");
        const packageDir = a.arguments[0];
        const output = a.arguments[1];
        size_t at = 2;
        string[] roots;
        while (at < a.arguments.length && a.arguments[at] != "--")
            roots ~= a.arguments[at++];
        string[] modules;
        if (at == a.arguments.length)
            return fail("generate:test-root-module: no `--` before the tested sources");
        foreach (source; a.arguments[at + 1 .. $])
        {
            const path = testedSourcePath(packageDir, source);
            string text_;
            if (!path.length || !readWorktree(path, text_))
                return fail("generate:test-root-module: cannot read " ~ path);
            modules ~= moduleNameOf(source, text_, roots);
        }
        const out_ = output[layout.runDirectory.length + 1 .. $];
        size_t slash = out_.length;
        while (slash > 0 && out_[slash - 1] != '/')
            --slash;
        auto dir = run_.walkAll(out_[0 .. slash - 1]);
        if (dir.hasError)
            return fail("generate:test-root-module: cannot open " ~ output);
        if (dir.value.writeFileAtomic(out_[slash .. $], testRootModule(modules)).hasError)
            return fail("generate:test-root-module: cannot write " ~ output);
        return TaskOutcome(Succeeded());
    }

    /*
    The failing tools a single-file generator finds on its `PATH` (§7): its
    arguments are the output directory, the failing program by absolute
    path, then the names, each an executable script whose interpreter line
    names the program, which so runs in its place (a VFS link takes only a
    relative target, VFO3).
    */
    TaskOutcome generateFailingTools(ref TaskContext!Sched ctx, const ref InProcessAction a) @system
    {
        import sparkles.build_primitives.task.model : FailureReason, Failed, OutputStream, Succeeded;
        import sparkles.base.vfs.types : Access, Disposition, OpenMode;

        if (a.arguments.length < 2)
        {
            ctx.output(OutputStream.stderr, "generate:failing-tools: too few arguments");
            return TaskOutcome(Failed(FailureReason.exitStatus, 1));
        }
        auto dir = run_.walkAll(a.arguments[0][layout.runDirectory.length + 1 .. $]);
        if (dir.hasError)
            return TaskOutcome(Failed(FailureReason.exitStatus, 1));
        enum script = OpenMode(Access.write, Disposition.createOrTruncate, executable: true);
        const line = "#!" ~ a.arguments[1] ~ "\n";
        foreach (name; a.arguments[2 .. $])
        {
            auto file = dir.value.openFile!script(name);
            if (file.hasError || file.value.write(cast(const(ubyte)[]) line).hasError)
            {
                ctx.output(OutputStream.stderr, "generate:failing-tools: cannot write " ~ name);
                return TaskOutcome(Failed(FailureReason.exitStatus, 1));
            }
        }
        return TaskOutcome(Succeeded());
    }

    /*
    A file the graph writes for a generator (§7): its arguments are the
    path, beneath the action's output directory, and the contents.
    */
    TaskOutcome generateFile(ref TaskContext!Sched ctx, const ref InProcessAction a) @system
    {
        import sparkles.build_primitives.task.model : FailureReason, Failed, OutputStream, Succeeded;

        TaskOutcome fail(string why)
        {
            ctx.output(OutputStream.stderr, "generate:file: " ~ why);
            return TaskOutcome(Failed(FailureReason.exitStatus, 1));
        }
        if (a.arguments.length != 2 || !a.arguments[0].startsWith(layout.runDirectory ~ "/"))
            return fail("takes a path in the run directory and the contents");
        const path = a.arguments[0][layout.runDirectory.length + 1 .. $];
        size_t slash = path.length;
        while (slash > 0 && path[slash - 1] != '/')
            --slash;
        auto dir = run_.walkAll(path[0 .. slash - 1]);
        if (dir.hasError || dir.value.writeFileAtomic(path[slash .. $], a.arguments[1]).hasError)
            return fail("cannot write " ~ a.arguments[0]);
        return TaskOutcome(Succeeded());
    }

    private bool readWorktree(string path, out string text_) @safe
    {
        import sparkles.base.vfs.types : OpenMode;

        size_t slash = path.length;
        while (slash > 0 && path[slash - 1] != '/')
            --slash;
        bool readFrom(D)(ref D dir, const(char)[] name)
        {
            auto file = dir.openFile!(OpenMode.regularRead)(name);
            if (file.hasError)
                return false;
            ubyte[] buffer = new ubyte[4096];
            size_t n;
            for (;;)
            {
                if (n == buffer.length)
                    buffer.length *= 2;
                auto r = file.value.read(buffer[n .. $]);
                if (r.hasError)
                    return false;
                if (r.value == 0)
                    break;
                n += r.value;
            }
            text_ = (() @trusted => cast(string) buffer[0 .. n])();
            return true;
        }
        if (slash == 0)
            return readFrom(worktree, path);
        auto dir = worktree.walk(path[0 .. slash - 1]);
        return !dir.hasError && readFrom(dir.value, path[slash .. $]);
    }
}

/*
Joins every thread of `threads`, catching what any threw, and forgets them:
whether one ended by throwing. A thread joined before is joined again at no
cost.
*/
package bool joinAll(ref Thread[] threads) nothrow
{
    bool threw;
    foreach (th; threads)
    {
        try
            threw |= th.join(false) !is null;
        catch (Throwable)
            threw = true;
    }
    threads = null;
    return threw;
}

/*
BGS6, BGS12: the sample of a record's hits, rehashed beside the run by a
few threads of their own: each hit's record read, and every output it
records streamed through BLAKE3 and compared with its digest, through a root
of the store's layout that refuses every link. A hit no thread has begun is
rehashed by the one that asks for it.
*/
private final class Sampler
{
    import core.atomic : atomicLoad, atomicStore, cas;
    import core.thread : Thread;

    private static struct Item
    {
        string key;
        string outputsDigest; // what the record says the hit's outputs digest to
        shared int state; // 0 waiting, 1 being rehashed, 2 done
        bool matches;
    }

    private Item[] items;
    private size_t[string] byTask;
    private string storeDir;
    private shared bool stopping;
    private Thread[] threads;

    this(string storeDir) @safe
    {
        this.storeDir = storeDir;
    }

    /// Adds the hit of `task` under `key` to the sample.
    void add(string task, string key, string outputsDigest) @safe
    {
        byTask[task] = items.length;
        items ~= Item(key, outputsDigest);
    }

    /// Whether `task`'s hit is in the sample.
    bool has(string task) const @safe => (task in byTask) !is null;

    /// Starts at most `most` threads; one that cannot start leaves its share
    /// to the others, or to `matches`.
    void start(size_t most)
    {
        const n = items.length < most ? items.length : most;
        foreach (t; 0 .. n)
        {
            try
            {
                auto th = new Thread(&work);
                th.start();
                threads ~= th;
            }
            catch (Exception)
                break;
        }
    }

    /// Whether `task`'s hit matches its record, once rehashed; true for one
    /// not in the sample.
    bool matches(string task)
    {
        auto i = task in byTask;
        if (i is null)
            return true;
        auto it = &items[*i];
        if (cas(&it.state, 0, 1))
            finishItem(*it);
        while (atomicLoad(it.state) != 2)
            Thread.yield();
        return it.matches;
    }

    /// Stops taking hits and waits for every thread.
    void stop()
    {
        atomicStore(stopping, true);
        foreach (th; threads)
        {
            try
                th.join(false);
            catch (Throwable)
            {
            }
        }
        threads = null;
    }

    private void work()
    {
        foreach (ref it; items)
        {
            if (atomicLoad(stopping))
                return;
            if (cas(&it.state, 0, 1))
                finishItem(it);
        }
    }

    private void finishItem(ref Item it)
    {
        bool ok;
        // Whatever ends the rehash ends the item, so no one waits on it.
        try
            ok = rehashes(it.key, it.outputsDigest, storeDir);
        catch (Throwable)
            ok = false;
        it.matches = ok;
        atomicStore(it.state, 2);
    }

    private static bool rehashes(string key, string outputsDigest, string storeDir)
    {
        import sparkles.base.hash.blake3 : Blake3;
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, Access, OpenMode, ResolvePolicy, Rights, SymlinkPolicy;
        import sparkles.build_graph.store : parseRecord;
        import sparkles.event_horizon.sys : BlockingVfs;

        auto vfs = new BlockingVfs;
        auto held = openRoot!(Rights.readOnly)(vfs, storeDir, ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.none, DotDotPolicy.reject));
        string source;
        ResultRecord r;
        // The record as the full lookup reads it, and as the hit took it.
        if (held.hasError || !readAll(held.value, "results/" ~ key ~ "/record", source) || !parseRecord(source, r)
            || r.resultKey != key || r.outputsDigest != outputsDigest)
            return false;
        auto buffer = new ubyte[1 << 20];
        foreach (ref o; r.outputs)
        {
            // Streamed through one buffer: a test binary is tens of megabytes,
            // and a short read is a mismatch, not a fault.
            size_t slash = o.path.length;
            while (slash > 0 && o.path[slash - 1] != '/')
                --slash;
            auto dir = held.value.walk("results/" ~ key ~ "/out" ~ (slash ? "/" ~ o.path[0 .. slash - 1] : ""));
            if (dir.hasError)
                return false;
            // A regular file only: a FIFO in its place would block the read.
            enum regular = OpenMode(Access.read, regularOnly: true);
            auto file = dir.value.openFile!regular(o.path[slash .. $]);
            if (file.hasError)
                return false;
            Blake3 h;
            ulong total;
            for (;;)
            {
                auto n = file.value.read(buffer);
                if (n.hasError)
                    return false;
                if (n.value == 0)
                    break;
                h.put(buffer[0 .. n.value]);
                total += n.value;
                if (total > o.size)
                    return false; // longer than its record: no need to read on
            }
            if (total != o.size || h.finish() != o.digest)
                return false;
        }
        return true;
    }
}

// Writes every field of `v`, in order, each string and array after its
// length, so no two values write the same bytes. A field added to a type is
// written without a change here.
private void putFields(W, T)(ref W w, const ref T v) @safe
{
    import std.conv : to;
    import std.sumtype : isSumType, match;
    import std.traits : isIntegral, isSomeChar, OriginalType;

    static if (is(T == enum))
    {
        const OriginalType!T raw = v;
        putFields(w, raw);
    }
    else static if (is(T == bool))
        w ~= v ? "t;" : "f;";
    else static if (isIntegral!T)
    {
        w ~= v.to!string;
        w ~= ";";
    }
    else static if (is(T : const(char)[]))
    {
        const n = v.length;
        putFields(w, n);
        w ~= v;
    }
    else static if (is(T : const(E)[], E))
    {
        const n = v.length;
        putFields(w, n);
        foreach (ref e; v)
            putFields(w, e);
    }
    else static if (isSumType!T)
    {
        // Which of its types it holds, then that.
        v.match!((ref const x) {
            w ~= typeof(x).stringof;
            w ~= ":";
            putFields(w, x);
        });
    }
    else static if (is(T == Duration))
    {
        const n = v.total!"hnsecs";
        putFields(w, n);
    }
    // A task id, by its one spelling.
    else static if (__traits(hasMember, T, "text"))
    {
        const s = v.text;
        putFields(w, s);
    }
    else static if (is(T == struct))
    {
        foreach (ref f; v.tupleof)
            putFields(w, f);
    }
    else
        static assert(false, "no bytes for " ~ T.stringof);
}

// Writes every field of `a` but its variant's place in the plan, which
// another package moves.
private void putAction(W)(ref W w, const ref Action a) @safe
{
    static foreach (i; 0 .. Action.tupleof.length)
        static if (!__traits(isSame, Action.tupleof[i], Action.variant))
            putFields(w, a.tupleof[i]);
}

/// Every field of an action but its variant is in what is written of it.
@("build_graph.execute.putFields")
@safe unittest
{
    import core.time : seconds;
    import std.array : appender;
    import sparkles.build_graph.actions : DeclaredOutput;
    import sparkles.build_primitives.task.action : TaskAction;
    import sparkles.build_primitives.task.model : taskId;

    static string of(const Action a)
    {
        auto w = appender!string;
        putAction(w, a);
        return w[];
    }
    static Action made(string[] argv = ["cc", "a b"], uint weight = 1)
        => Action(ActionKind.compile, taskId("compile", "a", "library", "ldc", "k").value, 0,
            TaskAction(ProcessAction(argv: argv, timeout: 5.seconds)), [DeclaredOutput("a.o")], weight);
    const base = of(made);
    assert(base == of(made));
    assert(base != of(made(["cc", "a", "b"])), "another split of the same words");
    assert(base != of(made(["cc", "a b"], 2)));
    auto moved = made;
    moved.variant = 7;
    assert(base == of(moved), "its variant's place in the plan");
    auto inert = made;
    (() @trusted { inert.action = TaskAction(InertAction("cc")); })();
    assert(base != of(inert));
    auto out_ = made;
    out_.outputs[0].tree = true;
    assert(base != of(out_));
}


/*
BGS12: checks a record's facts through roots of its own, so a thread can
check its share: one root per tree that refuses every symbolic link, for
identities, and the worktree's and the system's as a run reads them, for
contents and existence. Facts arrive sorted by directory, and the directory
of the last fact is kept open while the next lies in it.
*/
private struct FactChecker
{
    import core.lifetime : move;
    import sparkles.base.vfs.handles : Dir;
    import sparkles.base.vfs.types : EntryKind, Rights;
    import sparkles.event_horizon.sys : BlockingVfs;

    alias RO = Dir!(BlockingVfs, Rights.readOnly);

    private BlockingVfs* vfs;
    private RO tree, top, held; // links refused: the worktree, `/`, the store's layout
    private RO worktree, system; // as the run reads them
    // The directory of the last fact, by root (tree, top, held).
    private string[3] parentPath;
    private RO[3] parent;
    private bool[3] parentOpen;

    @disable this(this);

    /// Opens the roots; why not, or null.
    string open(string root, string storeDir)
    {
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

        vfs = new BlockingVfs;
        enum noLinks = ResolvePolicy(SymlinkPolicy.none, DotDotPolicy.reject, crossMounts: true);
        enum asRead = ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject, crossMounts: true);
        auto t = openRoot!(Rights.readOnly)(vfs, root, ambientAuthority(), noLinks);
        auto p = openRoot!(Rights.readOnly)(vfs, "/", ambientAuthority(), noLinks);
        auto h = openRoot!(Rights.readOnly)(vfs, storeDir, ambientAuthority(), noLinks);
        auto w = openRoot!(Rights.readOnly)(vfs, root, ambientAuthority(), asRead);
        auto s = openRoot!(Rights.readOnly)(vfs, "/", ambientAuthority(), asRead);
        if (t.hasError || p.hasError || h.hasError || w.hasError || s.hasError)
            return "a root cannot be opened";
        tree = move(t.value);
        top = move(p.value);
        held = move(h.value);
        worktree = move(w.value);
        system = move(s.value);
        return null;
    }

    // `path`'s metadata beneath the link-refusing root of `root`, through
    // its directory's kept handle; false when it cannot be read.
    private bool identity(FactRoot root, string path, out Stat st)
    {
        const r = root == FactRoot.system ? 1 : root == FactRoot.store ? 2 : 0;
        ref RO base() return => r == 1 ? top : r == 2 ? held : tree;
        if (r == 1)
            path = path[1 .. $];
        if (!path.length)
        {
            auto s = base.stat(identityMask);
            if (s.hasError)
                return false;
            st = s.value;
            return true;
        }
        size_t slash = path.length;
        while (slash > 0 && path[slash - 1] != '/')
            --slash;
        const dir = slash ? path[0 .. slash - 1] : "";
        const name = path[slash .. $];
        RO* d;
        if (!dir.length)
            d = &base();
        else if (parentOpen[r] && parentPath[r] == dir)
            d = &parent[r];
        else
        {
            parentOpen[r] = false;
            auto opened = base.walk(dir);
            if (opened.hasError)
                return false;
            parent[r] = move(opened.value);
            parentPath[r] = dir;
            parentOpen[r] = true;
            d = &parent[r];
        }
        auto s = d.statAt(name, identityMask);
        if (s.hasError)
            return false;
        st = s.value;
        return true;
    }

    // `d`'s entries, each with the kind its listing gives; false when it
    // cannot be listed.
    private static bool listKinds(D)(ref D d, ref EntryKind[string] kinds)
    {
        auto listing = d.list();
        if (listing.hasError)
            return false;
        while (true)
        {
            auto more = listing.value.next();
            if (more.hasError)
                return false;
            if (!more.value)
                return true;
            const name = listing.value.front.name.idup;
            auto kind = listing.value.front.kind;
            // A listing that cannot tell cheaply: the entry's own stat.
            if (kind == EntryKind.unknown)
            {
                auto st = d.statAt(name);
                if (st.hasError)
                    return false;
                kind = st.value.kind;
            }
            kinds[name] = kind;
        }
    }

    // Whether `path` is a store path itself, and nothing within one.
    private static bool isStorePath(string path) @safe pure
        => path.startsWith("/nix/store/") && !path["/nix/store/".length .. $].canFind('/');

    /// Why `f` no longer holds, or null.
    string fails(ref const Fact f)
    {
        import sparkles.base.hash.blake3 : blake3;

        // The worktree's root, as `.`.
        string changed() => (f.path.length ? f.path : ".") ~ " changed";
        // The worktree path a `file`, `hash` or `unread` fact resolved to.
        bool resolvesAsBefore()
        {
            // A file by identity is statted through links refused; one by
            // content, or unread, is resolved again as the run resolved it.
            if (f.root != FactRoot.worktree || f.kind == FactKind.file && f.target == f.path)
                return true;
            const r = resolvedPath(worktree, f.path);
            return (r.length ? r : f.path) == f.target;
        }
        Stat st;
        final switch (f.kind)
        {
        case FactKind.file:
            if (!resolvesAsBefore())
                return changed();
            return identity(FactRoot.worktree, f.target, st) && st.kind == EntryKind.regular
                && f.sameIdentity(st, true) ? null : changed();
        case FactKind.hash:
        case FactKind.unread:
            if (!resolvesAsBefore())
                return changed();
            ubyte[] bytes;
            const read = f.root == FactRoot.system ? readBytes(system, f.path[1 .. $], bytes)
                : readBytes(worktree, f.target, bytes);
            if (f.kind == FactKind.unread)
                return read ? f.path ~ " can be read" : null;
            return read && blake3(bytes) == f.digest ? null : changed();
        case FactKind.present:
        {
            import sparkles.base.io.errors : ErrorKind;

            auto now = f.path.startsWith("/") ? statPath(system, f.path[1 .. $]) : statPath(worktree, f.path);
            // Absent only as a lookup took absence: refused (a link the root
            // will not follow, a permission) is a change, not absence.
            if (now.hasError && now.error.kind != ErrorKind.notFound && now.error.kind != ErrorKind.notADirectory
                    && now.error.kind != ErrorKind.nameTooLong && now.error.kind != ErrorKind.invalidName)
                return f.path ~ " cannot be resolved";
            if (!now.hasError != f.exists)
                return f.path ~ (f.exists ? " is gone" : " appeared");
            // A store path itself is what its name says.
            return f.exists && !isStorePath(f.path) && now.value.kind != f.entry ? changed() : null;
        }
        case FactKind.dir:
        case FactKind.tree:
            // A tree walk's directory as a listing's: by its entry, links refused.
            if (!identity(f.root, f.path, st))
                return f.path ~ " is gone";
            if (st.kind != EntryKind.directory)
                return changed();
            if (f.sameIdentity(st, false))
                return null;
            goto case FactKind.entries;
        case FactKind.store:
            if (!identity(FactRoot.store, f.path, st))
                return f.path ~ " is gone";
            if (st.kind != f.entry || !f.byContent && !f.sameIdentity(st, true))
                return changed();
            if (!f.exists)
                return null;
            // A file the lookup parsed: its bytes as well.
            ubyte[] bytes;
            return readBytes(held, f.path, bytes) && blake3(bytes) == f.digest ? null : changed();
        case FactKind.storeGone:
            return statPath(held, f.path).hasError ? null : f.path ~ " appeared";
        case FactKind.treeGone:
            // As the walk opened it: through the worktree's own root. Absent as
            // the walk took absence: gone, or a file where it was; a link now
            // there (which the walk follows) or a refusal is a change.
            {
                import sparkles.base.io.errors : ErrorKind;

                auto w = worktree.walk(f.path);
                return w.hasError && (w.error.kind == ErrorKind.notFound || w.error.kind == ErrorKind.notADirectory)
                    ? null : f.path ~ " appeared";
            }
        case FactKind.entries:
            // As a listing gives them, links refused.
            const sys = f.root == FactRoot.system;
            const inRoot = sys ? f.path[1 .. $] : f.path;
            EntryKind[string] kinds;
            bool listed;
            if (!inRoot.length)
                listed = sys ? listKinds(top, kinds) : listKinds(tree, kinds);
            else
            {
                auto d = sys ? top.walk(inRoot) : tree.walk(inRoot);
                listed = !d.hasError && listKinds(d.value, kinds);
            }
            return listed && entriesDigest(kinds) == f.digest ? null : changed();
        case FactKind.treeEntries:
            // As the walk saw them: through the worktree's own root, each
            // entry statted.
            auto d = worktree.walk(f.path);
            if (d.hasError)
                return f.path ~ " is gone";
            EntryKind[string] kinds;
            if (!listKinds(d.value, kinds))
                return changed();
            foreach (name, ref kind; kinds)
            {
                auto s = d.value.statAt(name);
                if (s.hasError)
                    return changed();
                kind = s.value.kind;
            }
            return entriesDigest(kinds) == f.digest ? null : changed();
        }
    }
}

/// How a run reports: the plain reporter's choices, and whether it runs at
/// all. The default is a deterministic transcript without timings.
/**
How a run bounds its memory (ci task-DAG CIC23): the executor's budget and
gate (task-DAG TDM18, TDM19) and each process's limit (TDM20). The nodes'
`memoryBytes` are the caller's predictions. The default bounds nothing.
*/
struct RunResources
{
    import sparkles.build_primitives.task.executor : AdmissionGate;

    ulong memoryBudget;            /// TDM18; zero turns it off
    AdmissionGate delegate() gate; /// TDM19; null admits by tokens and memory
    uint memoryLimitFactor;        /// TDM20: a limit at the prediction times this; zero sets none
    ulong memoryLimitCeiling;      /// TDM20: no limit above this; zero bounds nothing
    /// TDM10: what the running nodes' threads may add up to; zero bounds nothing.
    uint threadBudget;
}

/// An action's recorded memory (CIC23): its peak, and whether that is the
/// limit it was killed at.
struct MemoryPeak
{
    ulong bytes; ///
    bool killed; ///
    /// The kill was not at the action's own limit but the scope's, a
    /// `SIGKILL` (CIC23): `bytes` is a lower bound, which sets no limit.
    bool oom;
}

/// An action's identity across edits: its task id without the key digest,
/// the segment of 12 hexadecimal digits (`compile:sparkles.base:library:ldc`,
/// `test:sparkles.wsi:test-root:dmd:parallel`), under which ci predicts its
/// memory.
string memoryIdentity(string taskId) @safe pure nothrow
{
    static bool digest(scope const(char)[] s) @safe pure nothrow @nogc
    {
        if (s.length != 12)
            return false;
        foreach (c; s)
            if (!(c >= '0' && c <= '9' || c >= 'a' && c <= 'f'))
                return false;
        return true;
    }

    size_t start;
    foreach (i; 0 .. taskId.length + 1)
        if (i == taskId.length || taskId[i] == ':')
        {
            if (start > 0 && digest(taskId[start .. i]))
                return taskId[0 .. start - 1] ~ taskId[i .. $];
            start = i + 1;
        }
    return taskId;
}

///
@("build_graph.execute.memoryIdentity")
@safe pure nothrow unittest
{
    assert(memoryIdentity("compile:sparkles.base:library:ldc:0a7009e2bb3a") == "compile:sparkles.base:library:ldc");
    assert(memoryIdentity("test:sparkles.wsi:test-root:dmd:8ef20d4bcc5f:parallel")
        == "test:sparkles.wsi:test-root:dmd:parallel", "a leg's digest goes, its leg stays");
    assert(memoryIdentity("generate:sparkles.ui:test-root:ldc:8ef20d4bcc5f:2") == "generate:sparkles.ui:test-root:ldc:2");
    assert(memoryIdentity("plain") == "plain");
    assert(memoryIdentity("compile:x:library:ldc") == "compile:x:library:ldc", "no digest, unchanged");
}

struct RunReporting
{
    import sparkles.build_primitives.task.graph : TaskGraph;
    import sparkles.build_primitives.task.live_view : LiveView, Transcript;
    import sparkles.ci_provider : CiLog;

    bool interlaced; /// lines as they arrive, not ordered blocks
    bool timings;    /// elapsed times per task and for the run
    bool dryRun;     /// print the plan; run nothing
    CiLog ci;        /// the CI provider's groups and masks
    /// A view redrawn beneath the transcript (TDO2), made once the graph is
    /// built; the transcript's lines then go to it instead of the writer.
    /// `null` writes the transcript alone.
    LiveView delegate(const(TaskGraph)*) live;
    /// A transcript the consumer draws itself (TDO9), made once the graph is
    /// built, in place of the plain reporter's; `null` keeps the plain one.
    Transcript delegate(const(TaskGraph)*) transcript;
    /// The run's memory bounds (CIC23); the default bounds nothing.
    RunResources resources;
    /// TDM8: a file the admission trace is written to, one JSON object a
    /// line (`TracingReporter`); empty writes none.
    string traceAdmission;
    /// TDO11: a consumer that sees every event before the reporter does, and
    /// ends before it, made once the graph is built: what a run's summary is
    /// gathered from. `null` observes nothing.
    Transcript delegate(const(TaskGraph)*) observer;
    /// Given each part's statistics, by the part's index, before any action
    /// runs: its driver fills them on the scheduler's thread as its actions
    /// end, so a client's in-process action reads there what the run has done
    /// so far (ci CIC13's check reads the result keys of the actions it
    /// waited for). `null` watches nothing.
    void delegate(size_t, const(RunStats)*) watchStats;
}

/**
Runs `nodes` (from $(LREF executionNodes)) with their edges on a scheduler
of their own, reporting each task's lines to `writer` through the plain
reporter, at most `capacity` weight at a time, cancelling the rest at
the first failure with `failFast`. `handlers` runs the client's own
in-process actions beside the generators', each under its name;
`reporting` chooses the transcript's form, or a dry run.
*/
RunResult runActions(W)(TaskNode[] nodes, const ActionGraph g, RunLayout layout, ref W writer,
    uint capacity, RunStats* stats = null, bool failFast = false, InProcessHandler[string] handlers = null,
    RunReporting reporting = RunReporting.init)
{
    RunPart[1] part = [RunPart(nodes, &g, layout)];
    RunStats[1] partStats;
    auto r = runActionsAcross(part[], null, writer, capacity, partStats[], failFast, handlers, reporting);
    if (stats !is null)
        *stats = partStats[0];
    return r;
}

/**
One worktree's share of a run across several ($(LREF runActionsAcross)):
its plan, run in its own worktree and run directory against the shared
store.
*/
struct RunPart
{
    TaskNode[] nodes;          /// from $(LREF executionNodes), in `layout`
    const(ActionGraph)* graph; /// what planned them
    RunLayout layout;          ///
    /// The last segment the run gives each of its ids, unique among the
    /// parts; empty only for a run of one part. The store, the run
    /// directory and the keys know each action by its own id.
    string idSuffix;
}

/**
Runs every part's actions as one graph (ci task-DAG CIC21, `ci commits
build-each`): each part's ids take its `idSuffix` as a last segment, its
edges with them, and `across` joins the parts in those ids. Each action runs
in its own part's worktree and run directory, through a driver of its own
part's, so its key, its result and its paths are those a run of that part
alone would have. Otherwise as $(LREF runActions), with `stats[i]` what part
`i` did.
*/
RunResult runActionsAcross(W)(RunPart[] parts, const TaskEdge[] across, ref W writer, uint capacity,
    RunStats[] stats, bool failFast = false, InProcessHandler[string] handlers = null,
    RunReporting reporting = RunReporting.init)
in (stats.length == parts.length, "one stats slot per part")
{
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.process : MonotonicClock;
    import sparkles.build_primitives.task.reporter_plain : PlainOptions, PlainReporter;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : SchedOptions;

    TaskNode[] nodes;
    foreach (ref part; parts)
        foreach (n; part.nodes)
        {
            n.id = withSuffix(n.id, part.idSuffix);
            nodes ~= n;
        }
    TaskGraphBuilder builder;
    foreach (n; nodes)
        builder.add(n);
    foreach (ref part; parts)
        foreach (e; part.graph.edges)
            builder.add(TaskEdge(withSuffix(e.prerequisite, part.idSuffix), withSuffix(e.dependent, part.idSuffix),
                e.condition, e.reason));
    foreach (e; across)
        builder.add(e);
    auto built = builder.build();
    if (built.hasError)
        return RunResult(exitCode: 2);
    auto graph = built.value;
    // A dry run prints the plan and runs nothing (TDY3, ci task-DAG CIC1).
    if (reporting.dryRun)
    {
        import sparkles.build_primitives.task.graph : writePlan;

        writePlan(writer, graph, capacity);
        return RunResult(exitCode: 0);
    }

    // TDM8: the admission trace's file, opened before any driver takes a
    // lease or a live view the console.
    import std.stdio : File;

    File traceFile;
    if (reporting.traceAdmission.length)
    {
        try
        {
            traceFile = File(reporting.traceAdmission, "w");
            // No action's process inherits it.
            version (Posix)
            {
                import core.sys.posix.fcntl : F_SETFD, FD_CLOEXEC, fcntl;

                cast(void) (() @trusted => fcntl(traceFile.fileno, F_SETFD, FD_CLOEXEC))();
            }
        }
        catch (Exception e)
        {
            import std.stdio : stderr;

            stderr.writeln("cannot write the admission trace: ", e.msg);
            return RunResult(exitCode: 2);
        }
    }
    Sched s;
    // A test leg runs a worker per thread it claims, each supervised by about
    // seven fibers (its drains, stdin, clock, sampler): room for a leg as
    // wide as a large host, beside the tasks' own.
    // Under a thread budget, as many workers as it allows run at once;
    // without one, as many as the capacity. Clamped: a capacity far above
    // the host's needs no slab to match.
    const threads = reporting.resources.threadBudget ? reporting.resources.threadBudget : capacity;
    const budget = threads < 1024 ? threads : 1024;
    // TDM7: an action's lookup runs on its own fiber before its claim is
    // charged, and a miss parks it there until it is; a lookup does not
    // yield but to report, so more open at once than the capacity gains
    // nothing. Their fibers come on top of the execution's.
    const lookupSlots = capacity < 1024 ? capacity : 1024;
    const fibers = (budget * 10 + 256 > 1024 ? budget * 10 + 256 : 1024) + lookupSlots;
    // Room for the widest run, its stacks made as its spawns first need them:
    // a run whose every action reuses its result spawns a few at a time.
    if (Sched.create(s, SchedOptions(stackSize: 256 * 1024, maxFibers: fibers, prefill: 64),
            LoopConfig()).hasError)
        return RunResult(exitCode: 2);
    // A driver per part, each over the whole run's nodes (its process driver
    // keeps a record per task of the run), routed by the part a task is in.
    auto router = new PartRouter;
    router.partOf = new size_t[graph.nodes.length];
    // Every driver made ends, however the run ends: a throw included.
    scope (exit)
        foreach (made; router.drivers)
            made.finish();
    foreach (k, ref part; parts)
    {
        auto driver = partDriver(part, nodes, handlers, reporting.resources.memoryLimitFactor,
            reporting.resources.memoryLimitCeiling);
        if (driver is null)
        {
            // The parts made so far end their leases and their threads.
            foreach (made; router.drivers)
                made.finish();
            return RunResult(exitCode: 2);
        }
        router.drivers ~= driver;
        foreach (n; part.nodes)
            router.partOf[graph.indexOf(withSuffix(n.id, part.idSuffix)).value] = k;
    }
    if (reporting.watchStats !is null)
        foreach (k, driver; router.drivers)
            reporting.watchStats(k, &driver.stats);
    const options = PlainOptions(interlaced: reporting.interlaced, timings: reporting.timings, ci: reporting.ci);
    auto sink = new EventChannel;
    MonotonicClock clock;
    RunResult result;
    void work()
    {
        result = runGraph(s, clock, graph, *router, *sink, ExecutorOptions(capacity: capacity, failFast: failFast,
            memoryBudget: reporting.resources.memoryBudget, gate: reporting.resources.gate,
            threadBudget: reporting.resources.threadBudget, lookupSlots: lookupSlots));
        foreach (driver; router.drivers)
            driver.finish(result.exitCode == 0 && !result.cancelled);
    }
    bool ran;
    // TDO11: the consumer's observer, which sees each event first; one that
    // cannot be made leaves the run unobserved.
    Transcript observer;
    if (reporting.observer !is null)
    {
        try
            observer = reporting.observer(&graph);
        catch (Exception)
            observer = null;
    }
    if (reporting.transcript !is null)
    {
        auto view = reporting.live is null ? null : reporting.live(&graph);
        auto reporter = TranscriptAndView(reporting.transcript(&graph), view);
        ran = runReported(s, reporter, sink, view, &work, &traceFile, &graph, observer);
    }
    else if (reporting.live is null)
    {
        auto reporter = PlainReporter!W(&writer, &graph, options);
        ran = runReported(s, reporter, sink, null, &work, &traceFile, &graph, observer);
    }
    else
    {
        auto view = reporting.live(&graph);
        auto lines = TranscriptLines(view);
        auto transcript = PlainReporter!TranscriptLines(&lines, &graph, options);
        auto reporter = WithLiveView!(typeof(transcript))(&transcript, &lines, view);
        ran = runReported(s, reporter, sink, view, &work, &traceFile, &graph, observer);
    }
    // Every driver ends, whether or not the work ran: its leases, its
    // threads and the links it made early. One the work ended already
    // is left as it is.
    foreach (driver; router.drivers)
        driver.finish();
    foreach (k, driver; router.drivers)
        stats[k] = driver.stats;
    // BGS9: its own leases ended, and before any eviction.
    foreach (k, ref part; parts)
        if (!part.layout.check && part.layout.suspects.length && part.layout.cache.length)
            removeSuspects(part.layout, stats[k]);
    foreach (i, outcome; result.outcomes)
    {
        const k = router.partOf[i];
        stats[k].outcomes[withoutSuffix(graph.nodes[i].id, parts[k].idSuffix).text] = kindOf(outcome);
    }
    if (!ran)
        return RunResult(exitCode: 2);
    return result;
}

// Removes each result `layout.suspects` names, noting in `stats` which are
// gone and which a live lease still keeps.
private void removeSuspects(const ref RunLayout layout, ref RunStats stats) @system
{
    import std.array : appender;
    import std.file : exists, readText;
    import std.string : lineSplitter, strip;

    if (!exists(layout.suspects))
        return;
    foreach (line; readText(layout.suspects).lineSplitter)
    {
        const key = line.strip.idup;
        if (!key.length || stats.suspects.canFind(key) || stats.suspectsKept.canFind(key))
            continue;
        auto said = appender!string;
        const gone = storeOperation(layout.cache, "forget-key=" ~ key, said) == 0;
        (gone ? stats.suspects : stats.suspectsKept) ~= key;
    }
}

// The driver of `part`'s actions among the run's `nodes`, its generators
// and the client's `handlers` registered on it; null when it cannot run.
// A function of its own, so each closure holds its own part's driver.
private ActionDriver* partDriver(ref RunPart part, const TaskNode[] nodes, InProcessHandler[string] handlers,
    uint memoryLimitFactor = 0, ulong memoryLimitCeiling = 0)
{
    auto driver = new ActionDriver(part.layout, nodes, part.graph, part.idSuffix,
        memoryLimitFactor, memoryLimitCeiling); // the generators' handlers hold its address
    if (driver.error.length)
    {
        driver.finish(); // what it opened before it failed
        return null;
    }
    driver.processes.register("generate:test-root-module",
        (ref TaskContext!Sched ctx, const ref InProcessAction a) => driver.generateTestRoot(ctx, a));
    driver.processes.register("generate:file",
        (ref TaskContext!Sched ctx, const ref InProcessAction a) => driver.generateFile(ctx, a));
    driver.processes.register("generate:failing-tools",
        (ref TaskContext!Sched ctx, const ref InProcessAction a) => driver.generateFailingTools(ctx, a));
    // The client's own in-process actions: ci's test actions (CIC11). None
    // replaces a generator: their keys name this binary's code (BGT1).
    foreach (name, handler; handlers)
        if (!builtInHandler(name))
            driver.processes.register(name, handler);
    return driver;
}

// The executor's driver of a run across worktrees: each task to its part's.
private struct PartRouter
{
    ActionDriver*[] drivers;
    size_t[] partOf; // by task index

    TaskOutcome run(ref TaskContext!Sched ctx) => drivers[partOf[ctx.task.value]].run(ctx);
}

/// Runs `work` on `s` beside the fiber that hands the run's events to
/// `reporter`, and, with a live `view`, one that redraws it between events.
/// With an `observer` (TDO11), each event goes to it first, and it ends first.
/// `false` when the scheduler failed.
private bool runReported(R)(ref Sched s, ref R inner, EventChannel* sink, LiveView view,
    scope void delegate() work, std.stdio.File* trace = null, const(TaskGraph)* graph = null,
    Transcript observer = null)
{
    import sparkles.build_primitives.task.admission_trace : TracingReporter;
    import sparkles.build_primitives.task.reporter : consumeEvents;
    import sparkles.event_horizon.scope_ : withScope;

    // TDO11: the observer sees each event first, before the trace too.
    auto reporter = Observed!R(&inner, observer);
    // TDM8: the admission trace, beside the reporter, when asked for; the
    // caller opened it before the run took the console.
    const tracing = trace !is null && trace.isOpen;
    string failure;
    bool ranOk;
    {
        // The writer holds the stream's lock until it is destroyed, at the
        // end of this block, before the stream is closed.
        auto lines = tracing ? trace.lockingTextWriter : typeof(trace.lockingTextWriter()).init;
        auto tracer = TracingReporter!(R, typeof(lines))(&inner, &lines, graph);
        auto traced = Observed!(typeof(tracer))(&tracer, observer);
        bool working = true;
        auto ran = s.run(() {
            cast(void) withScope!((ref sc) {
                sc.spawn(() {
                    if (tracing)
                        consumeEvents(s, *sink, traced);
                    else
                        consumeEvents(s, *sink, reporter);
                });
                if (view !is null)
                    sc.spawn(() { tickLiveView(s, view, &working); });
                work();
                working = false;
                sink.close();
            })(s);
        });
        ranOk = !ran.hasError;
        failure = tracer.failure;
    }
    if (tracing)
    {
        import std.stdio : stderr;

        try
            trace.close();
        catch (Exception e)
            failure = failure.length ? failure : e.msg;
        // Best effort: a diagnostic that cannot be written changes no result.
        if (failure.length)
            try
                stderr.writeln("the admission trace is incomplete: ", failure);
            catch (Exception)
            {
            }
    }
    return ranOk;
}

// A reporter whose events an observer (TDO11), when there is one, sees
// first; the observer ends before the reporter does. An observer that throws
// is let go: the run and its report go on without it, and the reporter ends
// whatever it did.
private struct Observed(R)
{
    R* inner;
    Transcript observer;

    void onEvent(const ref TaskEvent e)
    {
        if (observer !is null)
        {
            try
                observer.onEvent(e);
            catch (Exception)
                observer = null;
        }
        inner.onEvent(e);
    }

    void finish()
    {
        scope (exit)
            inner.finish();
        if (observer !is null)
        {
            try
                observer.finish();
            catch (Exception)
                observer = null;
        }
    }
}

/// Redraws `view` every 100 ms while `*working`, so running times move when
/// no event arrives; a cancellation ends the sleep, and with it the ticking.
private void tickLiveView(ref Sched s, LiveView view, const(bool)* working)
{
    import core.time : msecs;
    import sparkles.event_horizon.io : sleep;

    while (*working)
    {
        if (sleep(s, 100.msecs).hasError)
            return;
        if (*working)
            view.tick();
    }
}

/// TDO11: the observer sees each event before the consumer's transcript and
/// ends before it; one that throws is let go and the transcript still ends.
@("build_graph.execute.runActions.observerFirst")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : defaultWeight;
    import sparkles.build_primitives.task.model : taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("observer-first-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    mkdirRecurse(buildPath(top, "run"));
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, taskId("generate", "r.o", "library", "ldc", "abc").value, 0,
        TaskAction(ProcessAction(argv: [sh, "-c", "true"])), null, defaultWeight(ActionKind.generate));

    static final class Recording : Transcript
    {
        string name;
        string[]* log;
        bool throws;
        this(string name, string[]* log, bool throws = false) { this.name = name; this.log = log; this.throws = throws; }
        override void onEvent(const ref TaskEvent e)
        {
            *log ~= text(name, " ", e.sequence);
            if (throws)
                throw new Exception("planted");
        }
        override void finish() { *log ~= name ~ " finish"; }
    }

    foreach (throws; [false, true])
    {
        string[] log;
        RunReporting reporting;
        reporting.transcript = (const(TaskGraph)*) => cast(Transcript) new Recording("transcript", &log);
        reporting.observer = (const(TaskGraph)*) => cast(Transcript) new Recording("observer", &log, throws);
        auto layout = RunLayout(top, buildPath(top, "run"));
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        auto discard = appender!string;
        const r = runActions(nodes, g, layout, discard, 1, null, false, null, reporting);
        assert(r.exitCode == 0, text(log));
        assert(log[$ - 1] == "transcript finish", text(log));
        if (throws)
        {
            assert(log[0] == "observer 0" && !log[1 .. $].canFind!(l => l.startsWith("observer")), text(log));
            continue;
        }
        assert(log[$ - 2] == "observer finish", text(log));
        // Each event, the observer's line, then the transcript's.
        foreach (i; 0 .. (log.length - 2) / 2)
            assert(log[2 * i].startsWith("observer ") && log[2 * i + 1] == "transcript" ~ log[2 * i]["observer".length .. $],
                text(log));
    }
}

/// Two worktrees' plans run as one: each action runs in its own part's
/// worktree and writes its own part's run directory, under the id its part
/// planned; an edge across the parts orders them.
@("build_graph.execute.runActionsAcross.eachPartInItsOwnWorktree")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import std.string : strip;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("run-across-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const id = taskId("generate", "r.where", "library", "ldc", "abc").value;
    ActionGraph g;
    // It marks its worktree, and logs its start and end beside the worktrees
    // (with only POSIX tools: macOS's `date` has no nanoseconds, and its
    // temporary directory is a symbolic link, so a printed working directory
    // differs from the path the part names).
    g.actions ~= Action(ActionKind.generate, id, 0,
        TaskAction(ProcessAction(argv: [sh, "-c",
            "touch here; echo \"start $(basename \"$(pwd)\")\" >> ../log; sleep 0.2; echo end >> ../log; touch $OUT/done"])),
        [DeclaredOutput("done")], defaultWeight(ActionKind.generate));
    RunPart[] parts;
    foreach (name; ["c1", "c2"])
    {
        const root = buildPath(top, name), run = buildPath(top, "runs", name);
        mkdirRecurse(root);
        mkdirRecurse(run);
        auto layout = RunLayout(root, run);
        parts ~= RunPart(executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]), &g, layout,
            name);
    }
    static struct Discard
    {
        void put(T)(T) {}
    }
    Discard quiet;
    auto stats = new RunStats[2];
    const across = [TaskEdge(withSuffix(id, "c1"), withSuffix(id, "c2"), EdgeCondition.onCompletion,
        EdgeReason.reuse)];
    const r = runActionsAcross(parts, across, quiet, 4, stats);
    assert(r.exitCode == 0, text(r.exitCode));
    foreach (k, ref part; parts)
    {
        assert(exists(buildPath(part.layout.root, "here")), "in its own worktree");
        assert(exists(buildPath(part.layout.outOf(id), "done")), "into its own run directory");
        assert(stats[k].outcomes == [id.text: OutcomeKind.succeeded], text(stats[k].outcomes));
    }
    assert(readText(buildPath(top, "log")).strip == "start c1\nend\nstart c2\nend",
        "the edge across the parts orders them");
}

/// A client's in-process action reads the run's statistics as they stand
/// when it starts (`RunReporting.watchStats`): the result key of a keyed
/// action it waited for is there, before the run ends.
@("build_graph.execute.watchStats.keysBeforeTheEnd")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, OutputPolicy, Succeeded, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("watch-stats-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), run = buildPath(cache, "runs", "a");
    mkdirRecurse(root);
    mkdirRecurse(run);
    const made = taskId("generate", "w.where", "library", "ldc", "abc").value;
    const reader = taskId("test", "w.reader").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, made, 0, TaskAction(ProcessAction(argv: [sh, "-c", "echo x > $OUT/done"],
        envDelta: [EnvEntry("PATH", environment.get("PATH", ""))])), [DeclaredOutput("done")],
        defaultWeight(ActionKind.generate));
    g.actions ~= Action(ActionKind.test, reader, size_t.max, TaskAction(InProcessAction("read-stats", null)), null, 1);
    g.edges ~= TaskEdge(made, reader, EdgeCondition.onCompletion, EdgeReason.reduction);
    const(RunStats)* watched;
    string seen;
    InProcessHandler[string] handlers;
    handlers["read-stats"] = (ref TaskContext!Sched ctx, const ref InProcessAction a) {
        seen = watched.resultKeys.get(made.text, null);
        return TaskOutcome(Succeeded());
    };
    RunReporting reporting;
    reporting.watchStats = (size_t part, const(RunStats)* stats) { watched = stats; };
    auto layout = RunLayout(root, run, cache);
    auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
    RunStats stats;
    auto log = appender!string;
    const r = runActions(nodes, g, layout, log, 1, &stats, false, handlers, reporting);
    assert(r.exitCode == 0, log[]);
    assert(seen.length && seen == stats.resultKeys[made.text], text(seen, " ", stats.resultKeys));
}

/// BGS9: a differing result that a live lease holds is reported as kept, not
/// as removed, and is removed once that lease ends; and the key compared is
/// recorded, so an action that only ran again is told from one compared.
@("build_graph.execute.check.aLeasedSuspectIsReportedKept")
@system unittest
{
    import core.sys.posix.unistd : getppid;
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, readText, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_graph.store : layoutVersion;
    import sparkles.build_primitives.task.model : taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("check-lease-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    mkdirRecurse(root);
    const id = taskId("generate", "r.random", "library", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, id, 0,
        // With the file `gone`, it takes away the result it is compared with as
        // it runs, as an input's change would.
        TaskAction(ProcessAction(argv: [sh, "-c", "[ -e " ~ buildPath(top, "gone") ~ " ] && rm -rf "
            ~ buildPath(cache, "build") ~ "/v*/results/*; head -c 16 /dev/urandom | od -An -tx1 > $OUT/done"],
            envDelta: [EnvEntry("PATH", environment.get("PATH", ""))])),
        [DeclaredOutput("done")], defaultWeight(ActionKind.generate));
    RunStats stats;
    string[string] expected;
    const suspects = buildPath(top, "suspects");
    string runOnce(string name, bool check)
    {
        const run = buildPath(cache, "runs", name);
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        layout.check = check;
        layout.checkKeys = expected.dup;
        layout.suspects = check ? suspects : null;
        auto log = appender!string;
        cast(void) runActions(executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]), g, layout,
            log, 1, &stats);
        return log[];
    }
    cast(void) runOnce("a", false);
    const key = stats.resultKeys[id.text];
    // Another result than the run's is neither compared nor removed.
    expected = [id.text: "another"];
    cast(void) runOnce("other", true);
    assert(!stats.compared.length && !stats.suspects.length && !stats.suspectsKept.length, text(stats.compared));
    // Nor is a result of a task the run's keys do not name.
    expected = ["generate:another": key];
    cast(void) runOnce("unnamed", true);
    assert(!stats.compared.length && !stats.suspects.length && !stats.suspectsKept.length, text(stats.compared));
    expected = [id.text: key];
    // The lease of a process that runs: this one's parent.
    const leases = buildPath(cache, "build", text("v", layoutVersion), "leases", key);
    mkdirRecurse(leases);
    const lease = buildPath(leases, text(getppid, "-1"));
    write(lease, "");
    const log = runOnce("b", true);
    assert(stats.compared.get(id.text, null) == key && stats.suspectsKept == [key] && !stats.suspects.length, log);
    assert(log.canFind("not removed: a live lease holds it"), log);
    assert(readText(suspects) == key ~ "\n", "journaled as it was found");
    remove(lease);
    // Evicted meanwhile, it leaves a digest record, which goes too.
    auto said = appender!string;
    assert(storeOperation(cache, "evict=0", said) == 0, said[]);
    const record = buildPath(cache, "build", text("v", layoutVersion), "records", key);
    assert(exists(record), "eviction kept its digest record");
    assert(storeOperation(cache, "forget-key=" ~ key, said) == 0 && !exists(record), said[]);
    // Nothing is published now, so the action runs again and compares nothing.
    cast(void) runOnce("c", true);
    assert(stats.executedTasks == [id.text] && !stats.compared.length, text(stats.compared));
    // Nor is anything compared when its result is another's once it ran.
    expected = null;
    cast(void) runOnce("d", false);
    write(buildPath(top, "gone"), "");
    const during = runOnce("e", true);
    assert(!stats.compared.length && !stats.suspects.length && !stats.suspectsKept.length
        && during.canFind("not compared: its inputs changed"), during);
    // Nor when one of its inputs is edited while it runs, though the run
    // read that input before: the published result stays.
    remove(buildPath(top, "gone"));
    const input = buildPath(root, "input");
    write(input, "one");
    g.actions[0].action.match!((ref ProcessAction p) {
        p.argv = [sh, "-c", "[ -e " ~ buildPath(top, "edit") ~ " ] && echo two > " ~ input
            ~ "; head -c 16 /dev/urandom | od -An -tx1 > $OUT/done", "./input"];
    }, (ref _) {});
    cast(void) runOnce("f", false);
    const edited = stats.resultKeys[id.text];
    write(buildPath(top, "edit"), "");
    const while_ = runOnce("g", true);
    assert(!stats.compared.length && !stats.suspects.length && while_.canFind("not compared: its inputs changed"), while_);
    said = appender!string;
    cast(void) storeOperation(cache, "list", said);
    assert(said[].canFind(edited), said[]);
}

/// BGS9: a check compares with the result the checked run used, though another
/// manifest of the same inputs comes first, and leaves that order; a probe block
/// that went while it ran leaves nothing to compare; and what a rerun reports
/// reading is no difference.
@("build_graph.execute.check.theRunsOwnResultAlone")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : taskId;

    string onPath(string name)
    {
        foreach (dir; environment.get("PATH", "").splitter(':'))
            if (dir.length && exists(buildPath(dir, name)))
                return buildPath(dir, name);
        return null;
    }
    const sh = onPath("sh"), rm = onPath("rm");
    assert(sh.length && rm.length, "sh and rm are on PATH");
    const top = buildPath(tempDir, text("check-manifest-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), drop = buildPath(top, "drop"),
        silent = buildPath(top, "silent");
    mkdirRecurse(buildPath(root, "lib"));
    const string[string] texts = ["a": "module a;\n", "b": "module b;\n"];
    foreach (n; ["a", "b"])
        write(buildPath(root, "lib", n ~ ".d"), texts[n]);
    // What the compiler reports it read, and where it searched.
    void reports(string[] modules...)
    {
        string s;
        foreach (n; modules)
            s ~= hexOf(blake3(texts[n])[]) ~ "  lib/" ~ n ~ ".d\n";
        write(buildPath(top, "digests"), s);
    }
    write(buildPath(top, "probes"), "format 1\ncandidates .di .d\nroot " ~ root ~ "/lib\nprobe - - none\n");
    const id = taskId("compile", "r.user", "library", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.compile, id, 0, TaskAction(ProcessAction(argv: [sh, "-c",
        "c() { while IFS= read -r l; do printf '%s\\n' \"$l\"; done < \"$1\" > \"$2\"; }; { [ -e " ~ silent ~ " ] || c " ~ top
        ~ "/digests $MEASURE/digests; } && c " ~ top ~ "/probes $MEASURE/probes && if [ -e " ~ drop ~ " ]; then "
        ~ rm ~ " -rf " ~ cache ~ "/build/v*/probes; printf other; else printf o; fi > $OUT/x.o", "sh", "-I=lib",
        "--makedeps-digests=$MEASURE/digests"])), [DeclaredOutput("x.o")], defaultWeight(ActionKind.compile));
    RunStats stats;
    size_t runs;
    string[string] expected;
    string runOnce(bool check)
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        layout.check = check;
        layout.checkKeys = expected.dup;
        auto log = appender!string;
        stats = RunStats.init;
        cast(void) runActions(executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]), g, layout,
            log, 1, &stats);
        return log[];
    }
    reports("a");
    cast(void) runOnce(false);
    const keyA = stats.resultKeys[id.text];
    // The same report, the same bytes.
    const same = runOnce(true);
    assert(stats.compared.get(id.text, null) == keyA && !stats.suspects.length, same);

    // What it reports, or that it reports nothing, flags nothing.
    write(silent, "");
    const unreported = runOnce(true);
    remove(silent);
    assert(stats.compared.get(id.text, null) == keyA && !stats.suspects.length, unreported);
    reports("a", "b");
    const more = runOnce(true);
    reports("a");
    assert(stats.compared.get(id.text, null) == keyA && !stats.suspects.length, more);

    // A block removed while it ran: a lookup now would find nothing.
    write(drop, "");
    const dropped = runOnce(true);
    remove(drop);
    assert(!stats.compared.length && !stats.suspects.length && dropped.canFind("not compared: its inputs changed"),
        dropped);
    cast(void) runOnce(false); // writes the block again

    // Another manifest of the same inputs first: the run's own is checked.
    write(buildPath(root, "lib/a.d"), "module a; // edited\n" ~ texts["a"]);
    reports("b");
    cast(void) runOnce(false);
    const keyB = stats.resultKeys[id.text];
    assert(stats.executedTasks == [id.text] && keyB != keyA, text(stats.executedTasks));
    write(buildPath(root, "lib/a.d"), texts["a"]);
    reports("a");
    expected = [id.text: keyA];
    const wanted = runOnce(true);
    assert(stats.compared.get(id.text, null) == keyA && !stats.suspects.length, wanted);
    // A check only looks: the next run is served as it was before.
    expected = null;
    cast(void) runOnce(false);
    assert(!stats.executedTasks.length && stats.resultKeys[id.text] == keyB, text(stats.resultKeys));
}

/// BGS9, as `ci pipeline` runs it: a check within a run meets that run's own
/// lease on a differing result, which the run removes once it ended.
@("build_graph.execute.check.theRunsOwnLeaseEnds")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, Succeeded, taskId;

    const top = buildPath(tempDir, text("check-own-lease-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), suspects = buildPath(top, "suspects");
    mkdirRecurse(root);
    const path = EnvEntry("PATH", environment.get("PATH", ""));
    const made = taskId("generate", "r.random", "library", "ldc", "abc").value;
    const checker = taskId("test", "r.checker").value;
    ActionGraph inner;
    inner.actions ~= Action(ActionKind.generate, made, 0, TaskAction(ProcessAction(
        argv: ["sh", "-c", "head -c 16 /dev/urandom | od -An -tx1 > $OUT/done"], envDelta: [path])),
        [DeclaredOutput("done")], defaultWeight(ActionKind.generate));
    ActionGraph outer;
    outer.actions = inner.actions.dup;
    outer.actions ~= Action(ActionKind.test, checker, size_t.max, TaskAction(InProcessAction("check", null)), null, 1);
    outer.edges ~= TaskEdge(made, checker, EdgeCondition.onSuccess, EdgeReason.reduction);
    RunLayout layoutOf(string name)
    {
        const run = buildPath(cache, "runs", name);
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        layout.suspects = suspects;
        return layout;
    }
    RunStats within, stats;
    auto log = appender!string;
    InProcessHandler[string] handlers;
    handlers["check"] = (ref TaskContext!Sched ctx, const ref InProcessAction a) {
        // On a thread of its own, as the check is a process of its own.
        auto t = new Thread({
            auto layout = layoutOf("check");
            layout.check = true;
            cast(void) runActions(executionNodes(inner, layout, [path]), inner, layout, log, 1, &within);
        });
        t.start();
        t.join();
        return TaskOutcome(Succeeded());
    };
    auto layout = layoutOf("run");
    auto mine = appender!string;
    const r = runActions(executionNodes(outer, layout, [path]), outer, layout, mine, 1, &stats, false, handlers);
    assert(r.exitCode == 0, mine[]);
    const key = stats.resultKeys[made.text];
    assert(within.suspectsKept == [key], log[]);
    assert(stats.suspects == [key] && !stats.suspectsKept.length, text(stats.suspects, stats.suspectsKept));
    auto said = appender!string;
    cast(void) storeOperation(cache, "list", said);
    assert(!said[].canFind(key), said[]);
}

/// BGS7 and TDM21: a replacement that another live process's lease holds
/// back leaves the published result, says so in the run's statistics, and
/// its notice reaches the transcript although the action succeeds, whose
/// own output the policy keeps quiet (BGA8).
@("build_graph.execute.replace.waitsForALiveLease")
@system unittest
{
    import core.sys.posix.unistd : getppid;
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, readText, remove, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_graph.store : layoutVersion;
    import sparkles.build_primitives.task.model : OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("replace-lease-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    mkdirRecurse(root);
    const id = taskId("generate", "r.where", "library", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, id, 0,
        TaskAction(ProcessAction(argv: [sh, "-c", "echo quiet output; head -c 16 /dev/urandom | od -An -tx1 > $OUT/done"],
            envDelta: [EnvEntry("PATH", environment.get("PATH", ""))])),
        [DeclaredOutput("done")], defaultWeight(ActionKind.generate));
    RunStats stats;
    string runOnce(string name, string[] replacing)
    {
        const run = buildPath(cache, "runs", name);
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        layout.replaceTasks = replacing;
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 1, &stats);
        assert(r.exitCode == 0, log[]);
        return log[];
    }

    cast(void) runOnce("first", null);
    const key = stats.resultKeys.get(id.text, null);
    assert(key.length, "the first run published");
    // A lease another live process holds: this test's parent, by a line in
    // its journal.
    const result = buildPath(cache, "build", text("v", layoutVersion), "results", key);
    const made = readText(buildPath(result, "out", "done"));
    const journal = buildPath(cache, "build", text("v", layoutVersion), "holders", text(getppid(), "-7"));
    write(journal, key ~ "\n");

    const transcript = runOnce("second", [id.text]);
    assert(stats.replaceWaits == [id.text], text(stats.replaceWaits));
    assert(transcript.canFind("notice] replacing " ~ key ~ " waits for a live lease"), transcript);
    assert(!transcript.canFind("quiet output"), transcript);
    assert(!stats.replaced.length, text(stats.replaced));
    assert(readText(buildPath(result, "out", "done")) == made, "the result stays");

    // Once the lease ends, the replacement takes the published result's place.
    remove(journal);
    cast(void) runOnce("third", [id.text]);
    assert(stats.replaced == [id.text] && stats.trashed == [id.text] && !stats.replaceWaits.length,
        text(stats.replaced, stats.trashed, stats.replaceWaits));
    assert(readText(buildPath(result, "out", "done")) != made, "the replacement is published");
}

/// BGK6, BGA9: a failed compile the compiler wrote no dependency output for
/// is published under a conservative key, and a hit on it replays the line
/// that says so with the compiler's own output.
@("build_graph.execute.conservativeFailure.replaysItsExplanation")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : count;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("conservative-failure-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    mkdirRecurse(root);
    const id = taskId("compile", "r.where", "library", "ldc", "abc").value;
    ActionGraph g;
    // A compile that asks for dependency digests, writes none, and fails.
    g.actions ~= Action(ActionKind.compile, id, 0,
        TaskAction(ProcessAction(argv: [sh, "-c", "echo 'where.d(1): Error: no' >&2; exit 1", "sh",
            "--makedeps-digests=$OUT/digests"])),
        [DeclaredOutput("where.o")], defaultWeight(ActionKind.compile));
    RunStats stats;
    string runOnce(string name)
    {
        const run = buildPath(cache, "runs", name);
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 1, &stats);
        assert(r.exitCode != 0, log[]);
        return log[];
    }

    enum explanation = "a failure keyed conservatively: the compiler wrote no dependency output (BGK6)";
    const first = runOnce("first");
    assert(stats.conservativelyKeyed == [id.text], text(stats.conservativelyKeyed, "\n", first));
    assert(first.canFind("Error: no") && first.count(explanation) == 1, first);
    const second = runOnce("second");
    assert(stats.reused.get("compile", 0) == 1 && !stats.executedTasks.length,
        text(stats.reused, stats.executedTasks, "\n", second));
    assert(second.canFind("Error: no"), second);
    assert(second.count(explanation) == 1, second);
}

/// BGK10: a compile keys an imported module by its text with the bodies it
/// never read masked. An edit inside one of them, which moves nothing
/// outside it, reuses the compile's result; any other edit, a body's line
/// count included, runs it again, and so does every edit when no parse check
/// is given, or when a string import also reads the module.
@("build_graph.execute.interfaceCutoff")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import std.string : indexOf;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : taskId;
    import sparkles.d_source.bodies : BodyKind;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("interface-cutoff-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), side = buildPath(top, "side");
    mkdirRecurse(buildPath(root, "lib"));
    mkdirRecurse(side);

    // The module a compile imports, and what its compiler reports of it: the
    // digest of what it read, its search, and the two bodies it never read.
    enum original = "module m;\nint f()\n{\n    return 1;\n}\nint g() => 2;\nenum e = 3;\n";
    void source(string text_, bool stringImported = false)
    {
        write(buildPath(root, "lib/m.d"), text_);
        write(buildPath(side, "digests"), hexOf(blake3(text_)) ~ "  lib/m.d\n");
        const f = text_.indexOf('{'), g = text_.indexOf("=>");
        write(buildPath(side, "bodies"), text("module lib/m.d\n", f, " ", text_.indexOf('}'), "\n", g, " ",
            g + text_[g .. $].indexOf(';'), "\n"));
        write(buildPath(side, "probes"), "format 1\ncandidates .d\nroot lib\nprobe 0 0 m\n"
            ~ (stringImported ? "string-root lib\nstring 0 m.d\n" : ""));
    }
    const id = taskId("compile", "r.user", "library", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.compile, id, 0,
        // A compile runs with an empty `PATH`: the shell's builtins copy.
        TaskAction(ProcessAction(argv: [sh, "-c", "c() { while IFS= read -r l; do printf '%s\\n' \"$l\"; done < \"$1\" > \"$2\"; }; c "
            ~ side ~ "/digests $MEASURE/digests && c " ~ side ~ "/bodies $MEASURE/bodies && c " ~ side
            ~ "/probes $MEASURE/probes && printf o > $OUT/x.o", "sh",
            "-I=lib", "--makedeps-digests=$MEASURE/digests"])),
        [DeclaredOutput("x.o")], defaultWeight(ActionKind.compile));
    RunStats stats;
    size_t runs;
    bool parses(const(char)[] t, BodyKind k) @safe => t.indexOf("syntax error") < 0;
    // Whether the compile ran, rather than being reused.
    bool ran(bool withParser = true)
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache);
        if (withParser)
            layout.bodyParses = &parses;
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        auto log = appender!string;
        stats = RunStats.init;
        const r = runActions(nodes, g, layout, log, 1, &stats);
        assert(r.exitCode == 0, log[]);
        return stats.executedTasks.length == 1;
    }

    source(original);
    assert(ran());
    assert(!ran() && !stats.cutOff.length);
    // An edit between a body's first line and its last, on as many lines.
    source("module m;\nint f()\n{\n    return 1 + 41;\n}\nint g() => 2;\nenum e = 3;\n");
    assert(!ran() && stats.cutOff == [id.text], text(stats.cutOff));
    // The manifest now names the file as it is: no masking to decide.
    assert(!ran() && !stats.cutOff.length);
    source("module m;\nint f()\n{\n    return 1 + 41;\n}\nint g() => 1 + 1;\nenum e = 3;\n");
    // A body on one line: no line between its first and its last to mask.
    assert(ran());
    // A line more, a declaration's change, and a body that no longer parses.
    source("module m;\nint f()\n{\n    return 1;\n\n}\nint g() => 2;\nenum e = 3;\n");
    assert(ran());
    source(original);
    assert(!ran());
    source("module m;\nint f()\n{\n    return 1;\n}\nint g() => 2;\nenum e = 4;\n");
    assert(ran());
    source(original);
    assert(!ran());
    source("module m;\nint f()\n{\n    syntax error\n}\nint g() => 2;\nenum e = 3;\n");
    assert(ran());
    // Without a parse check, nothing is masked: a body edit runs it again.
    source("module m;\nint f()\n{\n    return 5;\n}\nint g() => 2;\nenum e = 3;\n");
    assert(ran(false));
    source("module m;\nint f()\n{\n    return 6;\n}\nint g() => 2;\nenum e = 3;\n");
    assert(ran(false));
    // A module a string import reads too is keyed by its bytes: here, the
    // compile of another declared key, whose compiler reports one, so its
    // first run is a miss whatever it keys; the edit after it is the check.
    g.actions[0].action.match!((ref ProcessAction p) { p.argv ~= "-J=lib"; }, (ref _) {});
    source(original, true);
    assert(ran());
    source("module m;\nint f()\n{\n    return 3;\n}\nint g() => 2;\nenum e = 3;\n", true);
    assert(ran());
}

@("build_graph.execute.expand.outRelative")
@safe unittest
{
    import sparkles.build_primitives.task.model : taskId;

    // `$OUTREL` names the action's `$OUT` from the run directory, the same
    // in every run; `$OUT` names it absolutely.
    const link = taskId("link", "r.t1", "test-root", "ldc", "def").value;
    const layout = RunLayout("/w", "/run");
    assert(expand("-of=$OUTREL/t", layout, link) == "-of=out/link/r.t1/test-root/ldc/def/t");
    assert(expand("-of=$OUT/t", layout, link) == "-of=/run/out/link/r.t1/test-root/ldc/def/t");
}

/// Text between placeholders is kept whole, a `$` no placeholder starts too,
/// and an argument without one is the argument itself.
@("build_graph.execute.expand.spans")
@safe unittest
{
    import sparkles.build_primitives.task.model : taskId;

    const self = taskId("compile", "r.t1", "library", "ldc", "abc").value;
    const layout = RunLayout("/w", "/run");
    const plain = "-I=libs/base/src";
    assert(expand(plain, layout, self) is plain, "no placeholder: no copy");
    assert(expand("a$ROOT/b$RUN/c$x$", layout, self) == "a/w/b/run/c$x$");
    assert(expand("-L$IN(link:r.t1:test-root:ldc:def)/x", layout, self) == "-L/run/out/link/r.t1/test-root/ldc/def/x");
}

/// BGK2: a run decides a set of probes as `eachAbsent` over its listings
/// does, each lookup under a root once: a candidate that appears later in
/// the run is the next run's to see.
@("build_graph.execute.probesOncePerRun")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    const tmpPath = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpPath, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-probes-once-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    // Roots `a` and `b`: `x.y` resolves as `b/x/y.d`, `z` nowhere.
    assert(!top.value.walkAll("w/a/x").hasError);
    assert(!top.value.walkAll("cache/runs").hasError);
    assert(!top.value.walkAll("w/b/x").value.writeFileAtomic("y.d", "module x.y;").hasError);
    Probes p;
    string[] rest;
    assert(parseProbes("format 1\ncandidates .di .d /package.d\nroot a\nroot b\nprobe 1 1 x/y\nprobe - - z\n"
        ~ "string-root a\nstring - n.txt\n", p, rest));
    const base = tmpPath ~ "/" ~ name;
    RunLayout layout(string run) => RunLayout(base ~ "/w", base ~ "/cache/runs/" ~ run, base ~ "/cache", "t");
    // Every lookup here is under a worktree root, so each verdict may stand.
    bool holdsIn(ActionDriver* d)
    {
        bool stable;
        const held = d.probesHold(p, stable);
        assert(stable);
        return held;
    }

    auto first = new ActionDriver(layout("1"), null);
    scope (exit)
        first.finish();
    assert(!first.error.length, first.error);
    assert(eachAbsent(p, (string path) => !first.listed(path)));
    assert(holdsIn(first) && holdsIn(first));
    // A candidate before the resolved one appears: this run's decision stands.
    assert(!top.value.walk("w/a/x").value.writeFileAtomic("y.d", "module x.y;").hasError);
    assert(holdsIn(first), "decided once per run");

    // A lookup under the run directory is decided every time, and so is the
    // set of probes that holds it, through the manifest that names it.
    Probes inRun;
    assert(parseProbes("format 1\ncandidates .d\nroot $RUN/gen\nroot a\nprobe - - q\n", inRun, rest));
    Manifest named;
    named.probes = inRun.digest;
    named.block = &inRun;
    bool stable = true;
    assert(first.probesHold(inRun, stable) && !stable);
    assert(first.holds(named));
    auto gen = top.value.walkAll("cache/runs/1/gen");
    assert(!gen.value.writeFileAtomic("q.d", "module q;").hasError);
    assert(!first.holds(named), "made by the run's own action");
    assert(!gen.value.unlinkAt("q.d").hasError);
    assert(first.holds(named));

    auto second = new ActionDriver(layout("2"), null);
    scope (exit)
        second.finish();
    assert(!eachAbsent(p, (string path) => !second.listed(path)));
    assert(!holdsIn(second), "the next run sees it");

    // A string import that appears, in a third run.
    assert(!top.value.walk("w/a/x").value.unlinkAt("y.d").hasError);
    assert(!top.value.walk("w/a").value.writeFileAtomic("n.txt", "").hasError);
    auto third = new ActionDriver(layout("3"), null);
    scope (exit)
        third.finish();
    assert(!holdsIn(third) && !eachAbsent(p, (string path) => !third.listed(path)));

    // A package module in the stem's own directory, in a fourth.
    assert(!top.value.walk("w/a").value.unlinkAt("n.txt").hasError);
    assert(!top.value.walkAll("w/a/z").value.writeFileAtomic("package.d", "module z;").hasError);
    auto fourth = new ActionDriver(layout("4"), null);
    scope (exit)
        fourth.finish();
    assert(!holdsIn(fourth) && !eachAbsent(p, (string path) => !fourth.listed(path)));
    assert(!top.value.walk("w/a/z").value.unlinkAt("package.d").hasError);
    auto fifth = new ActionDriver(layout("5"), null);
    scope (exit)
        fifth.finish();
    assert(holdsIn(fifth) && eachAbsent(p, (string path) => !fifth.listed(path)),
        "an empty directory holds nothing");
}

/// BGK2: with the cache inside the worktree, a lookup that reaches into it
/// through a worktree root is the run's to change, and decided every time.
@("build_graph.execute.probesWithTheCacheInTheWorktree")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    const tmpPath = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpPath, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-probes-cache-in-tree-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    assert(!top.value.walkAll("w/.cache/runs").hasError);
    const w = tmpPath ~ "/" ~ name ~ "/w";
    auto d = new ActionDriver(RunLayout(w, w ~ "/.cache/runs/1", w ~ "/.cache", "t"), null);
    scope (exit)
        d.finish();
    assert(!d.error.length, d.error);
    assert(d.mutable(".cache/runs/1/gen/q.d") && d.mutable("./.cache/x") && !d.mutable("libs/a.d"));
    assert(d.holdsCache(".") && !d.holdsCache("libs"));

    Probes p;
    string[] rest;
    assert(parseProbes("format 1\ncandidates .d\nroot .\nprobe - - .cache/runs/1/gen/q\n", p, rest));
    Manifest m;
    m.probes = p.digest;
    m.block = &p;
    bool stable = true;
    assert(d.probesHold(p, stable) && !stable, "a lookup into the cache is not kept");
    assert(d.holds(m));
    auto gen = top.value.walkAll("w/.cache/runs/1/gen");
    assert(!gen.value.writeFileAtomic("q.d", "module q;").hasError);
    assert(!d.holds(m), "the run's own output is seen");
}

/// Placeholders become the run's paths; a build action's environment is
/// complete and fixed, a test's is the one declared.
@("build_graph.execute.executionNodes")
@safe unittest
{
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : taskId;

    const compile = taskId("compile", "r.leaf", "library", "ldc", "abc").value;
    const test = taskId("test", "r.t1", "test-root", "ldc", "def").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.compile, compile, 0,
        TaskAction(ProcessAction(argv: ["ldc2", "--ffile-prefix-map=$ROOT=.", "-of=$OUT/leaf.o"])),
        [DeclaredOutput("leaf.o")], defaultWeight(ActionKind.compile));
    g.actions ~= Action(ActionKind.test, test, 1,
        TaskAction(ProcessAction(argv: ["$IN(" ~ compile.text ~ ")/leaf.o", "-t", "$JOBS"], cwd: "t1")),
        null, 8);
    auto layout = RunLayout("/w", "/run");
    const nodes = executionNodes(g, layout, [EnvEntry("PATH", "/bin")]);
    const c = nodes[0].action.match!((ref const ProcessAction p) => p, (_) => ProcessAction.init);
    assert(c.argv == ["ldc2", "--ffile-prefix-map=/w=.", "-of=/run/out/compile/r.leaf/library/ldc/abc/leaf.o"],
        text(c.argv));
    assert(c.completeEnvironment && c.envDelta.canFind(EnvEntry("PATH", ""))
        && c.envDelta.canFind(EnvEntry("SOURCE_DATE_EPOCH", sourceDateEpoch)) && c.cwd == "/w");
    const t = nodes[1].action.match!((ref const ProcessAction p) => p, (_) => ProcessAction.init);
    assert(t.argv[0] == "/run/out/compile/r.leaf/library/ldc/abc/leaf.o" && t.cwd == "/w/t1");
    assert(t.envDelta == [EnvEntry("PATH", "/bin")]);

    // `$JOBS` is the weight the run admits: the claim, clamped to the run's
    // capacity; the plan, and so the key, holds the placeholder.
    assert(t.argv[$ - 2 .. $] == ["-t", "8"], text(t.argv));
    layout.capacity = 3;
    const narrow = executionNodes(g, layout, [EnvEntry("PATH", "/bin")])[1].action.match!(
        (ref const ProcessAction p) => p.argv.dup, (_) => string[].init);
    assert(narrow[$ - 2 .. $] == ["-t", "3"], text(narrow));
    layout.capacity = 32;
    const wide = executionNodes(g, layout, [EnvEntry("PATH", "/bin")])[1].action.match!(
        (ref const ProcessAction p) => p.argv.dup, (_) => string[].init);
    assert(wide[$ - 2 .. $] == ["-t", "8"], text(wide));
    // Only the `-t` operand: a test filter naming `$JOBS`, or one that is
    // `$JOBS`, selects the same tests at every capacity.
    (() @trusted { g.actions[1].action = TaskAction(ProcessAction(argv: ["t", "-i", "case$JOBS", "-i", "$JOBS",
        "-t", "$JOBS"])); })();
    const filtered = executionNodes(g, layout, [EnvEntry("PATH", "/bin")])[1].action.match!(
        (ref const ProcessAction p) => p.argv.dup, (_) => string[].init);
    assert(filtered == ["t", "-i", "case$JOBS", "-i", "$JOBS", "-t", "8"], text(filtered));
    // A caller that binds the threads itself (ci CIC11) gets the placeholder.
    layout.callerBindsJobs = true;
    const deferred = executionNodes(g, layout, [EnvEntry("PATH", "/bin")])[1].action.match!(
        (ref const ProcessAction p) => p.argv.dup, (_) => string[].init);
    assert(deferred[$ - 2 .. $] == ["-t", "$JOBS"], text(deferred));
    layout.callerBindsJobs = false;
    // Another action keeps a `$JOBS` its recipe wrote, as its key does.
    assert(expand("-J=x$JOBS", layout, compile) == "-J=x$JOBS");
    // `SumType` assignment is `@system` only for what its members could hold.
    (() @trusted { g.actions[0].action = TaskAction(ProcessAction(argv: ["ldc2", "-J=x$JOBS"])); })();
    const kept = executionNodes(g, layout, [EnvEntry("PATH", "/bin")])[0].action.match!(
        (ref const ProcessAction p) => p.argv.dup, (_) => string[].init);
    assert(kept == ["ldc2", "-J=x$JOBS"], text(kept));
}

/// The test root lists each module by its declared name, or by its path.
@("build_graph.execute.testRootModule")
@safe unittest
{
    assert(moduleNameOf("source/a/b.d", "/// doc\nmodule a.b ;\n", ["source"]) == "a.b");
    assert(moduleNameOf("source/a/c.d", "void f() {}\n", ["source"]) == "a.c");
    const m = testRootModule(["a.b", "a.c"]);
    assert(m.canFind("static import a.b;\nstatic import a.c;\n"));
    assert(m.canFind("alias allModules = TypeTuple!(\n    a.b,\n    a.c\n);"));
}

/// The store's lifecycle on a real directory (oracle 17's first steps):
/// publication, the least recently used result evicted with its record
/// kept, verification finding a flipped byte, removal by task, and garbage
/// collection emptying `trash/`.
@("build_graph.execute.storeLifecycle")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : Access, Disposition, OpenMode, Rights, ResolvePolicy, SymlinkPolicy,
        DotDotPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    assert(!tmp.hasError);
    const name = text("sparkles-store-lifecycle-", thisProcessID);
    cast(void) tmp.value.removeTree(name);
    auto top = tmp.value.walkAll(name);
    assert(!top.hasError);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    assert(Store!(typeof(build.value)).open(build.value, "1-1", store));

    import sparkles.base.hash.blake3 : blake3;

    // Two results of 100 bytes, published from a run directory beside the store.
    auto out_ = top.value.walkAll("runs/r/out");
    ResultRecord publishOne(string task, char fill)
    {
        auto dir = out_.value.walkAll(task);
        char[100] bytes = fill;
        assert(!dir.value.writeFileAtomic("f", bytes[]).hasError);
        ResultRecord r;
        r.task = task;
        r.resultKey = task ~ "-key";
        r.outputs = [OutputRecord("f", 100, false, blake3(cast(const(ubyte)[]) bytes[]))];
        assert(store.publish(out_.value, task, r, "../../../build/" ~ layoutDir ~ "/results/{}/out") !is null, store.note);
        return r;
    }

    publishOne("a", 'a');
    publishOne("b", 'b');
    store.releaseLeases();
    // `a` is now the more recently used. The kernel stamps an mtime from its
    // coarse clock, one tick of 1–10 ms, so a lease in the tick `b` was
    // published in leaves the two equal: lease again until `a` is later.
    {
        import core.thread : Thread;
        import core.time : msecs;

        long recencyOf(string key)
        {
            foreach (e; store.entries)
                if (e.key == key)
                    return e.recency;
            assert(0, key);
        }
        foreach (attempt; 0 .. 1000)
        {
            store.lease("a-key");
            store.releaseLeases();
            if (recencyOf("a-key") > recencyOf("b-key"))
                break;
            Thread.sleep(1.msecs);
        }
        assert(recencyOf("a-key") > recencyOf("b-key"));
    }
    assert(store.entries.length == 2);

    bool dead(string) => false;
    const report = store.evict(150, 1 << 20, &dead);
    assert(report.evicted == ["b-key"] && report.resultBytes == 100, text(report));
    assert(store.find("b-key") is null && store.find("a-key") !is null);
    store.releaseLeases();
    string record;
    assert(readAll(build.value, layoutDir ~ "/records/b-key", record) && record.canFind("output "));

    // A flipped byte, same size: a lookup that rehashes no hit misses it, and
    // verification sees it (BGS6).
    auto published = build.value.walk(layoutDir ~ "/results/a-key/out");
    char[100] flipped = 'a';
    flipped[50] = 'z';
    assert(!published.value.writeFileAtomic("f", flipped[]).hasError);
    store.hashSample = 0;
    assert(store.find("a-key") !is null);
    store.releaseLeases();
    assert(store.verify() == ["a-key"]);
    assert(store.find("a-key") is null);

    // With the sample at one, the lookup rehashes every hit and finds it.
    publishOne("d", 'd');
    store.releaseLeases();
    auto dOut = build.value.walk(layoutDir ~ "/results/d-key/out");
    flipped[] = 'd';
    flipped[7] = 'x';
    assert(!dOut.value.writeFileAtomic("f", flipped[]).hasError);
    assert(store.find("d-key") !is null);
    store.releaseLeases();
    store.discarded = null;
    store.hashSample = 1;
    assert(store.find("d-key") is null);
    // The lookup that discarded it says why, for the run to report.
    assert(store.discarded == ["corrupt result d-key: output f does not match its digest"], text(store.discarded));
    store.releaseLeases();

    // Removal by task, then garbage collection.
    publishOne("c", 'c');
    store.releaseLeases();
    string[] held;
    assert(store.remove((ref const ResultRecord r) => r.task == "c", &dead, held) == ["c-key"] && !held.length);
    assert(store.collectGarbage(&dead) >= 2);
    assert(store.entries.length == 0);
}

/// BGP7: the record of a run that ran some actions and reused others serves no
/// action past what it rests on: not one whose input only a compiler's report
/// hashed (no fact), nor one that reads another action's output outside its
/// arguments. A run after a miss is served the rest, and a file replaced under
/// its own name, which moves its directory's times, changes only what reads it.
version (Posix)
@("build_graph.execute.fastPath.partialRecords")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.array : appender, split;
    import std.file : exists, mkdirRecurse, readText, rename, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, OutputPolicy, TaskEdge, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").split(":"))
        if (dir.length && exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("fast-partial-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    foreach (d; ["tree/src", "ext"])
        mkdirRecurse(buildPath(top, d));
    // `common.d` lies beneath a root outside the worktree, which no key walks.
    foreach (n; ["tree/src/x.d", "ext/common.d", "tree/src/own.d"])
        write(buildPath(top, n), n);

    // Compiles whose manifests name the files given, hashed as they run.
    string digestLine(string n)
        => hexOf(blake3(readText(buildPath(top, n)))[]) ~ "  " ~ top ~ "/" ~ n;
    const m = taskId("compile", "r.m", "library", "ldc", "abc").value;
    const h = taskId("compile", "r.h", "library", "ldc", "abc").value;
    const o = taskId("compile", "r.o", "library", "ldc", "abc").value;
    const l = taskId("link", "r.l", "test-root", "ldc", "abc").value;
    ActionGraph g;
    // The digests come from a file beside the worktree, rewritten with it.
    // Each reports the same search, so they share one probe block, which
    // every miss writes again.
    void compile(TaskId id, string output)
    {
        g.actions ~= Action(ActionKind.compile, id, g.actions.length, TaskAction(ProcessAction(argv: [sh, "-c",
            "IFS= read -r x < " ~ top ~ (output == "o" ? "/tree/src/own.d" : "/ext/common.d") ~ "; printf %s \"$x\" > $OUT/"
            ~ output ~ ".o; while IFS= read -r d; do printf '%s\\n' \"$d\"; done < " ~ top ~ "/" ~ output
            ~ ".digests > $MEASURE/digests; printf 'format 1\\ncandidates .di .d\\nroot " ~ root ~ "/src\\nprobe - - none\\n' > $MEASURE/probes", "sh", "-I=src", "-I=" ~ top ~ "/ext",
            "--makedeps-digests=$MEASURE/digests"])), [DeclaredOutput(output ~ ".o")],
            defaultWeight(ActionKind.compile));
    }
    compile(m, "m");
    compile(h, "h");
    compile(o, "o");
    // `h` runs after `m`, and takes nothing of it.
    g.edges ~= TaskEdge(m, h, EdgeCondition.onSuccess, EdgeReason.packageDependency);
    g.actions ~= Action(ActionKind.link, l, 3, TaskAction(ProcessAction(argv: [sh, "-c",
        "IFS= read -r x < \"$1\"; printf %s \"$x\" > $OUT/l", "sh", "$IN(" ~ o.text ~ ")/o.o"])),
        [DeclaredOutput("l")], defaultWeight(ActionKind.link));
    g.edges ~= TaskEdge(o, l, EdgeCondition.onSuccess, EdgeReason.packageDependency);

    RunStats stats;
    size_t runs;
    string key = "k1";
    bool alsoCommon; // whether `m`'s compiler reports `common.d`
    void runOnce()
    {
        write(buildPath(top, "m.digests"), digestLine("tree/src/x.d") ~ "\n" ~ (alsoCommon ? digestLine("ext/common.d") ~ "\n" : ""));
        write(buildPath(top, "h.digests"), digestLine("ext/common.d") ~ "\n");
        write(buildPath(top, "o.digests"), digestLine("tree/src/own.d") ~ "\n");
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        // `q` reports `o`'s output in this run's directory.
        write(buildPath(top, "q.digests"), hexOf(blake3(readText(buildPath(root, "src/own.d")))[]) ~ "  " ~ run
            ~ "/out/" ~ RunLayout.idPath(o) ~ "/o.o\n");
        auto layout = RunLayout(root, run, cache, "t1");
        layout.fastPath = key;
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        assert(runActions(nodes, g, layout, log, 2, &stats).exitCode == 0, log[]);
    }
    bool ran(TaskId id) => stats.executedTasks.canFind(id.text);
    string what() => text(stats.fastPath, " ", stats.executedTasks);

    runOnce();
    assert(ran(m) && ran(h) && ran(o), what);
    Thread.sleep(2100.msecs);
    // No record is kept under this name: each is looked up. `m` misses before
    // anything names `common.d`, and its compiler's report alone hashes it.
    key = "k2";
    alsoCommon = true;
    write(buildPath(root, "src/x.d"), "x2");
    runOnce();
    assert(ran(m) && !ran(h) && !ran(o), what);
    assert(stats.fastPath.canFind("; recorded"), what);
    // `h`'s record holds that file too.
    write(buildPath(top, "ext/common.d"), "common2");
    runOnce();
    assert(ran(h), "served a result whose input changed: " ~ what);
    // The run after a miss is served what it did not change, not looked up whole.
    runOnce();
    assert(!stats.fastPath.startsWith("fell back") && !stats.executedTasks.length, what);
    runOnce();
    assert(stats.fastPath == "served", what);
    // Its directory's times vouch for it, and the record holds its identity.
    Thread.sleep(2100.msecs);
    key = "k4";
    runOnce();
    runOnce();
    assert(stats.fastPath == "served", what);
    // A file replaced under its own name: its directory's times move, and
    // what it holds does not.
    write(buildPath(root, "src/own.d.new"), "own2");
    rename(buildPath(root, "src/own.d.new"), buildPath(root, "src/own.d"));
    runOnce();
    assert(ran(o) && ran(l) && !ran(m) && !ran(h), what);
    assert(!stats.fastPath.startsWith("fell back"), what);
    // A fact the record holds for every hit serves none once it changes,
    // though one hit's own facts hold it too.
    Thread.sleep(2100.msecs);
    runOnce();
    runOnce();
    assert(stats.fastPath == "served", what);
    {
        import std.file : dirEntries, SpanMode;
        import sparkles.build_graph.fast_path : parseFastRecord;
        import sparkles.build_graph.store : layoutVersion;

        foreach (e; dirEntries(buildPath(cache, "build", text("v", layoutVersion), "fast"), SpanMode.shallow))
        {
            FastRecord r;
            assert(parseFastRecord(readText(e.name), r));
            foreach (i, ref f; r.facts)
                if (f.path == "src/own.d")
                    r.global ~= i;
            write(e.name, r.text);
        }
    }
    write(buildPath(root, "src/own.d"), "own3");
    runOnce();
    assert(stats.fastPath.startsWith("fell back: ") && stats.fastPath.canFind("every action's"), what);
    // A compile that reports another action's output, which its arguments do
    // not name, is no hit of any record: a change to that action reaches it.
    const q = taskId("compile", "r.q", "library", "ldc", "abc").value;
    compile(q, "q");
    g.edges ~= TaskEdge(o, q, EdgeCondition.onSuccess, EdgeReason.packageDependency);
    key = "k3";
    runOnce();
    assert(ran(q), what);
    runOnce();
    assert(!stats.executedTasks.length && stats.fastPath.canFind("; recorded"), what);
    runOnce();
    assert(!stats.executedTasks.length, what);
    write(buildPath(root, "src/own.d"), "own4");
    runOnce();
    assert(ran(o) && ran(q), "served a result whose input changed: " ~ what);
}

/// BGP7: a file that appears in a searched directory is looked for again by
/// each served compile's own search: one that could not find it is served, and
/// one it would have resolved to runs.
version (Posix)
@("build_graph.execute.fastPath.newFile")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.array : appender, split;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").split(":"))
        if (dir.length && exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("fast-newfile-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    mkdirRecurse(buildPath(root, "src"));
    write(buildPath(root, "src/x.d"), "x");
    const digest = hexOf(blake3("x")[]);

    // Two compiles that read `x.d`: one looked for `b` and found none, the
    // other for `c`.
    ActionGraph g;
    TaskId compile(string n)
    {
        const id = taskId("compile", "r." ~ n, "library", "ldc", "abc").value;
        g.actions ~= Action(ActionKind.compile, id, g.actions.length, TaskAction(ProcessAction(argv: [sh, "-c",
            "printf " ~ n ~ " > $OUT/x.o; printf '%s  %s\\n' " ~ digest ~ " " ~ root ~ "/src/x.d > $MEASURE/digests; "
            ~ "printf 'format 1\\ncandidates .di .d\\nroot " ~ root ~ "/src\\nprobe - - " ~ n ~ "\\n' > $MEASURE/probes",
            "sh", "-I=src", "--makedeps-digests=$MEASURE/digests"])), [DeclaredOutput("x.o")],
            defaultWeight(ActionKind.compile));
        return id;
    }
    const b = compile("b"), c = compile("c");
    RunStats stats;
    size_t runs;
    void runOnce()
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache, "t1");
        layout.fastPath = "k";
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        assert(runActions(nodes, g, layout, log, 2, &stats).exitCode == 0, log[]);
    }
    bool ran(TaskId id) => stats.executedTasks.canFind(id.text);
    string what() => text(stats.fastPath, " ", stats.executedTasks);

    runOnce();
    assert(ran(b) && ran(c), what);
    Thread.sleep(2100.msecs);
    runOnce();
    runOnce();
    assert(stats.fastPath == "served", what);
    // A file no compile looked for.
    write(buildPath(root, "src/z.d"), "z");
    runOnce();
    assert(!stats.executedTasks.length && stats.fastPath.startsWith("served 2 of 2"), what);
    // The record kept holds the listing as it is now.
    assert(stats.fastPath.canFind("; recorded"), what);
    runOnce();
    assert(stats.fastPath == "served", what);
    // One that a compile looked for.
    write(buildPath(root, "src/b.d"), "b");
    runOnce();
    assert(ran(b) && !ran(c), "served a compile that would find another module: " ~ what);
}

/// BGS12: a run that reused every keyed action records what its keys and
/// lookups rested on, and the next run of the same plan is served from the
/// record. Each class of input changed makes the next run look every action
/// up (falling back), and that run, reusing every action again, records anew.
@("build_graph.execute.fastPath.fallsBackOnEachChange")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : dirEntries, exists, mkdirRecurse, read, readText, remove, rename, rmdirRecurse, SpanMode,
        tempDir, write;
    import std.path : baseName, buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_graph.store : layoutVersion;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("fast-path-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    foreach (d; ["src", "inc", "lib", "opt"])
        mkdirRecurse(buildPath(root, d));
    write(buildPath(root, "src/a.d"), "module a;");
    write(buildPath(root, "inc/a.h"), "int a;");
    const aDigest = hexOf(blake3("module a;")[]);

    // A compile with a manifest (it read `src/a.d`; `src/b.d` was absent),
    // a conservative one keyed on its `-I` root's tree and on `src/a.d`,
    // and a link that consumes the first and searches `lib/` for `foo`.
    const c = taskId("compile", "r.c", "library", "ldc", "abc").value;
    const t = taskId("test", "r.t", "test-root", "ldc", "abc").value;
    const k = taskId("compile", "r.k", "library", "ldc", "abc").value;
    const l = taskId("link", "r.l", "test-root", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.compile, c, 0, TaskAction(ProcessAction(argv: [sh, "-c",
        "printf x > $OUT/x.o; printf '%s  %s\\n' " ~ aDigest ~ " " ~ root ~ "/src/a.d > $MEASURE/digests; "
        ~ "printf 'x.o: " ~ root ~ "/src/b.d\\n' > $MEASURE/absent", "sh", "-I=src", "--makedeps-digests=$MEASURE/digests"])),
        [DeclaredOutput("x.o")], defaultWeight(ActionKind.compile));
    g.actions ~= Action(ActionKind.compile, k, 1, TaskAction(ProcessAction(argv: [sh, "-c", "printf k > $OUT/k.o",
        "sh", "-I=inc", "src/a.d"])), [DeclaredOutput("k.o")], defaultWeight(ActionKind.compile));
    g.actions ~= Action(ActionKind.link, l, 2, TaskAction(ProcessAction(argv: [sh, "-c", "IFS= read -r x < \"$1\"; printf %s \"$x\" > $OUT/l", "sh",
        "$IN(" ~ c.text ~ ")/x.o", "-L-Llib", "-L-lfoo", "opt/extra.ld"])), [DeclaredOutput("l")], defaultWeight(ActionKind.link));
    g.edges ~= TaskEdge(c, l, EdgeCondition.onSuccess, EdgeReason.packageDependency);

    RunStats stats;
    size_t runs;
    string toolchain = "t1", key = "plan-1";
    string handlers;
    double sample = 1.0 / 64;
    void runOnce()
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache, toolchain);
        layout.fastPath = key;
        layout.handlers = handlers;
        layout.hashSample = sample;
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 2, &stats);
        assert(r.exitCode == 0, log[]);
        assert(readText(buildPath(run, "out", RunLayout.idPath(l), "l")) == "x", "the link's output is linked");
    }
    bool executed() => stats.executedTasks.length > 0;
    // Runs until a run that reused every action recorded it: a directory
    // changed within two seconds of a run vouches for nothing yet (BGK5).
    void settle()
    {
        foreach (attempt; 0 .. 6)
        {
            runOnce();
            if (stats.fastPath.endsWith("; recorded") || stats.fastPath == "served")
                return;
            if (stats.fastPath.canFind("too recent to vouch for"))
                Thread.sleep(2100.msecs);
        }
        assert(0, stats.fastPath);
    }
    // After a change: the next run falls back, for `why`, at least for the
    // actions it changes (BGP7); once the change is
    // undone or taken in, a run records, and the one after it is served.
    // `whys`: what it may name, one of them (macOS lists no directory, so a
    // path appearing is a path there, not its directory).
    void fallsBack(string[] whys...)
    {
        runOnce();
        // BGP7: or serves the actions the change leaves as they were.
        assert((stats.fastPath.startsWith("fell back: ") || stats.fastPath.startsWith("served ")
            && stats.fastPath.canFind(" of 3, the rest looked up")) && whys.canFind!(w => stats.fastPath.canFind(w)),
            stats.fastPath ~ " | " ~ whys.join(" or "));
    }
    void servedAgain()
    {
        settle();
        runOnce();
        assert(stats.fastPath == "served" && !executed && stats.reused.get("compile", 0) == 2
            && stats.reused.get("link", 0) == 1, text(stats.fastPath, " ", stats.executedTasks));
    }

    runOnce(); // cold: everything runs and publishes
    assert(executed && stats.fastPath.canFind("not recorded"), stats.fastPath);
    // Times two seconds past the store's clock vouch for an identity (BGK5):
    // the first facts are kept by identity, later ones by content.
    Thread.sleep(2100.msecs);
    servedAgain();
    auto keys = stats.resultKeys.dup;

    const v = buildPath(cache, "build", text("v", layoutVersion));
    // A worktree file's content.
    write(buildPath(root, "src/a.d"), "module b;");
    fallsBack("src/a.d changed");
    write(buildPath(root, "src/a.d"), "module a;");
    servedAgain();
    assert(stats.resultKeys == keys, "the full path after a fallback keys as before");
    // An absent candidate appears, then goes.
    write(buildPath(root, "src/b.d"), "");
    fallsBack("src changed", "src/b.d appeared");
    remove(buildPath(root, "src/b.d"));
    servedAgain();
    // A file beneath a conservative compile's root.
    write(buildPath(root, "inc/b.h"), "");
    fallsBack("inc changed");
    remove(buildPath(root, "inc/b.h"));
    servedAgain();
    // A file an argument names, absent, appears (BGK1): a fact of its absence.
    write(buildPath(root, "opt/extra.ld"), "");
    fallsBack("opt/extra.ld appeared", "opt/extra.ld changed");
    remove(buildPath(root, "opt/extra.ld"));
    servedAgain();
    // A library the link searches for appears earlier on its path.
    version (OSX)
        enum shared_ = "lib/libfoo.dylib";
    else
        enum shared_ = "lib/libfoo.so";
    write(buildPath(root, shared_), "");
    fallsBack(shared_ ~ " appeared", shared_ ~ " changed");
    remove(buildPath(root, shared_));
    servedAgain();
    // A result gone from the store, and one whose output changed.
    const cResult = buildPath(v, "results", keys[c.text]);
    rename(cResult, cResult ~ ".away");
    fallsBack("results/" ~ keys[c.text] ~ " is gone", "results/" ~ keys[c.text] ~ ", ");
    rmdirRecurse(cResult);
    rename(cResult ~ ".away", cResult);
    servedAgain();
    write(buildPath(cResult, "out", "x.o"), "x");
    fallsBack("results/" ~ keys[c.text] ~ "/out/x.o");
    servedAgain();
    // BGS6: a sampled result whose bytes no longer match its record, its
    // identity as recorded (bit rot, which no stat sees): its action is looked
    // up, the lookup's rehash moves the result to `trash/`, and it runs again.
    {
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
        import sparkles.build_graph.fast_path : parseFastRecord;
        import sparkles.event_horizon.sys : BlockingVfs;

        write(buildPath(cResult, "out", "x.o"), "y");
        auto vfs = new BlockingVfs;
        auto held = openRoot!(Rights.readOnly)(vfs, v, ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.none, DotDotPolicy.reject));
        const output = "results/" ~ keys[c.text] ~ "/out/x.o";
        auto now = statPath(held.value, output, identityMask);
        assert(!now.hasError);
        foreach (e; dirEntries(buildPath(v, "fast"), SpanMode.shallow))
        {
            FastRecord r;
            assert(parseFastRecord(readText(e.name), r));
            foreach (ref f; r.facts)
                if (f.path == output)
                    f = Fact.identified(FactKind.store, FactRoot.store, output, now.value);
            write(e.name, r.text);
        }
        sample = 1;
        runOnce();
        sample = 1.0 / 64;
        assert(stats.fastPath.startsWith("served, until " ~ c.text ~ ", whose sampled result does not match"),
            stats.fastPath);
        assert(stats.executedTasks == [c.text], text(stats.executedTasks));
        servedAgain();
    }
    // A manifest list whose bytes changed, its identity as recorded (bit
    // rot): the full lookup would parse other manifests, so the record
    // falls back.
    {
        import sparkles.base.vfs.handles : ambientAuthority, openRoot;
        import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
        import sparkles.build_graph.fast_path : parseFastRecord;
        import sparkles.event_horizon.sys : BlockingVfs;

        string list;
        foreach (e; dirEntries(buildPath(v, "manifests"), SpanMode.shallow))
            list = baseName(e.name);
        const listPath = buildPath(v, "manifests", list);
        const original = readText(listPath);
        auto flipped = original.dup;
        flipped[$ - 2] = flipped[$ - 2] == '0' ? '1' : '0';
        write(listPath, flipped);
        auto vfs = new BlockingVfs;
        auto held = openRoot!(Rights.readOnly)(vfs, v, ambientAuthority(),
            ResolvePolicy(SymlinkPolicy.none, DotDotPolicy.reject));
        auto now = statPath(held.value, "manifests/" ~ list, identityMask);
        foreach (e; dirEntries(buildPath(v, "fast"), SpanMode.shallow))
        {
            FastRecord r;
            assert(parseFastRecord(readText(e.name), r));
            foreach (ref f; r.facts)
                if (f.path == "manifests/" ~ list)
                {
                    const digest = f.digest;
                    f = Fact.identified(FactKind.store, FactRoot.store, f.path, now.value);
                    f.digest = digest;
                    f.exists = true;
                }
            write(e.name, r.text);
        }
        fallsBack("manifests/" ~ list ~ " changed");
        write(listPath, original);
        servedAgain();
    }
    // The manifest list a lookup read, replaced as the store writes one, by a
    // new file holding the same bytes: what the lookup read of it is what it
    // holds, so the record serves.
    {
        string[] lists;
        foreach (e; dirEntries(buildPath(v, "manifests"), SpanMode.shallow))
            lists ~= e.name;
        foreach (list; lists)
        {
            write(list ~ ".new", cast(const(ubyte)[]) read(list));
            rename(list ~ ".new", list);
        }
    }
    runOnce();
    assert(stats.fastPath == "served", stats.fastPath);
    // With no record kept or read, the full path keys every action as the
    // record served it.
    {
        auto servedKeys = stats.resultKeys.dup;
        key = null;
        runOnce();
        key = "plan-1";
        assert(stats.fastPath is null && stats.resultKeys == servedKeys, text(stats.resultKeys));
    }
    // A record that does not name a keyed action the run reaches: that action
    // is looked up, and so is every action resting on it (BGP7); the rest
    // are served, and the record is kept again.
    {
        import std.algorithm.iteration : filter;
        import std.array : array;
        import sparkles.build_graph.fast_path : parseFastRecord;

        foreach (e; dirEntries(buildPath(v, "fast"), SpanMode.shallow))
        {
            FastRecord r;
            assert(parseFastRecord(readText(e.name), r));
            r.hits = r.hits.filter!(h => h.task != c.text).array;
            write(e.name, r.text);
        }
        runOnce();
        assert(stats.fastPath.startsWith("served 1 of 3, the rest looked up: 2 actions not served"), stats.fastPath);
        assert(!executed && stats.resultKeys == keys, text(stats.resultKeys));
        runOnce();
        assert(stats.fastPath == "served", stats.fastPath);
        servedAgain();
    }
    // Another toolchain, another plan, another store secret: other records.
    toolchain = "t2";
    fallsBack("another run's");
    toolchain = "t1";
    runOnce();
    assert(stats.fastPath == "served", stats.fastPath);
    // Other in-process generator code (BGT1), which records its own; and back.
    handlers = "other code";
    fallsBack("another run's");
    handlers = null;
    fallsBack("another run's");
    servedAgain();
    key = "plan-2";
    fallsBack("no record is kept");
    key = "plan-1";
    write(buildPath(v, "secret"), hexOf(blake3("another")[]));
    fallsBack("another run's");
}

/// BGS12: a run whose lookups ask for what the run itself writes keeps no
/// record: a result reused today could differ from what the run makes.
@("build_graph.execute.fastPath.noRecordOverTheRunsOwnPaths")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    const top = buildPath(tempDir, text("fast-path-own-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    mkdirRecurse(buildPath(root, "src"));
    write(buildPath(root, "src/a.d"), "module a;");
    const c = taskId("compile", "r.c", "library", "ldc", "abc").value;
    ActionGraph g;
    // Its absent candidate lies in the run directory, outside `out/`.
    g.actions ~= Action(ActionKind.compile, c, 0, TaskAction(ProcessAction(argv: [sh, "-c",
        "printf x > $OUT/x.o; printf '%s  %s\\n' " ~ hexOf(blake3("module a;")[]) ~ " " ~ root
        ~ "/src/a.d > $MEASURE/digests; printf 'x.o: %s/gen/q.d\\n' $RUN > $MEASURE/absent", "sh",
        "-I=src", "--makedeps-digests=$MEASURE/digests"])), [DeclaredOutput("x.o")], defaultWeight(ActionKind.compile));
    RunStats stats;
    foreach (i; 0 .. 3)
    {
        const run = buildPath(cache, "runs", text(i));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache, "t");
        layout.fastPath = "plan";
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        auto log = appender!string;
        assert(runActions(nodes, g, layout, log, 1, &stats).exitCode == 0, log[]);
    }
    assert(stats.reused.get("compile", 0) == 1, text(stats.reused));
    assert(stats.fastPath.canFind("not recorded: a lookup asks for $RUN/gen/q.d"), stats.fastPath);
}

/// BGK5: a cached digest is trusted only for the same identity tuple, and
/// only when the file's times are older than its recording minus two
/// seconds; a racily clean one is rehashed.
@("build_graph.execute.digestCache")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, Stat, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    const name = text("sparkles-digest-cache-", thisProcessID);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    Store!(typeof(top.value)) store;
    assert(Store!(typeof(top.value)).open(top.value, "1-1", store));
    long now;
    ulong device;
    assert(store.probeClock(now, device) && now > 0);

    Stat st;
    st.device = device;
    st.inode = 7;
    st.size = 3;
    st.mtimeNs = 1_000_000_000_000;
    st.ctimeNs = 1_000_000_000_000;
    ubyte[32] digest = 9, got;
    store.cacheDigest("libs/a.d", st, st.mtimeNs + 1_000_000_000, digest); // racy: within two seconds
    assert(!store.cachedDigest("libs/a.d", st, got));
    store.cacheDigest("libs/a.d", st, st.mtimeNs + 3_000_000_000, digest);
    assert(store.cachedDigest("libs/a.d", st, got) && got == digest);
    auto touched = st;
    touched.ctimeNs += 1;
    assert(!store.cachedDigest("libs/a.d", touched, got)); // a hard link or chmod: rehash
    auto replaced = st;
    replaced.inode = 8;
    assert(!store.cachedDigest("libs/a.d", replaced, got));
    assert(!store.cachedDigest("libs/b.d", st, got));
}

/// BGR4 without Nix: a tree's NAR digest is the one `nix-hash` prints, and a
/// locked archive is fetched, checked against its flat SHA-256, unpacked
/// without its top directory and published; a wrong hash publishes nothing.
@("build_graph.execute.fetchLockedSources")
@system unittest
{
    import std.digest.sha : sha256Of;
    import std.zip : ArchiveMember, ZipArchive;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : Access, Disposition, DotDotPolicy, OpenMode, ResolvePolicy, Rights,
        SymlinkPolicy;
    import sparkles.build_graph.fetch : Fetcher, fetchLockedSources, narDigest;
    import sparkles.build_primitives.content_addressing.nix_base32 : parseNix32, toNix32;
    import sparkles.build_primitives.resolve.registry : LockedPackage;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    const tmpPath = environment.get("TMPDIR", "/tmp");
    auto tmp = openRoot!(Rights.all)(vfs, tmpPath, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    const name = text("sparkles-fetch-", thisProcessID);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) tmp.value.removeTree(name);

    // `nix-hash --type sha256 --base32` of this tree.
    auto fixture = top.value.walkAll("nar/sub");
    auto nar = top.value.walk("nar");
    assert(!nar.value.writeFileAtomic("a.txt", "hello\n").hasError);
    assert(!fixture.value.writeFileAtomic("b", "deep").hasError);
    {
        auto run = nar.value.openFile!(OpenMode(Access.write, Disposition.createNew, executable: true))("run.sh");
        assert(!run.value.write(cast(const(ubyte)[]) "#!/bin/sh\n").hasError);
    }
    assert(!nar.value.symlinkAt("link", "a.txt").hasError);
    ubyte[32] digest;
    assert(narDigest(nar.value, digest));
    assert(digest == parseNix32!32("17ykq8r6hx1xwcmvbbvfw2cyqp0ivybay79fdjvha4jwqw9griyi").value,
        toNix32(digest)[]);

    // A registry archive, served by a fetcher that writes it where asked.
    auto zip = new ZipArchive;
    foreach (member; [["pkg-1.0.0/dub.sdl", "name \"pkg\"\n"], ["pkg-1.0.0/source/pkg.d", "module pkg;\n"]])
    {
        auto m = new ArchiveMember;
        m.name = member[0];
        m.expandedData = cast(ubyte[]) member[1].dup;
        zip.addMember(m);
    }
    const archive = cast(ubyte[]) zip.build();
    auto sources = top.value.walkAll("sources");
    const sourcesPath = tmpPath ~ "/" ~ name ~ "/sources";
    auto fetcher = Fetcher(
        (string url, string destination) {
            assert(url == "https://code.dlang.org/packages/pkg/1.0.0.zip", url);
            return !sources.value.walk("staging").value.writeFileAtomic(
                destination[sourcesPath.length + "/staging/".length .. $], archive).hasError;
        },
        (string url, string commit, string destination) => false);
    auto wrong = [LockedPackage("pkg", "1.0.0", null, toNix32(sha256Of("other")).idup, "lock.json")];
    const refused = fetchLockedSources(wrong, sources.value, sourcesPath, fetcher);
    assert(refused.canFind("the lock pins"), refused);
    assert(statPath(sources.value, ".dub/packages/pkg/1.0.0/pkg").hasError);
    auto right = [LockedPackage("pkg", "1.0.0", null, toNix32(sha256Of(archive)).idup, "lock.json")];
    assert(fetchLockedSources(right, sources.value, sourcesPath, fetcher) is null);
    string text_;
    assert(readAll(sources.value, ".dub/packages/pkg/1.0.0/pkg/source/pkg.d", text_) && text_ == "module pkg;\n");
}

/// A link whose target climbs out of its own directory but not out of the
/// root resolves, component by component; one that leaves the root does not.
@("build_graph.execute.resolvedPath")
@system unittest
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.process : environment, thisProcessID;

    auto vfs = new BlockingVfs;
    auto tmp = openRoot!(Rights.all)(vfs, environment.get("TMPDIR", "/tmp"), ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    const name = text("sparkles-resolved-", thisProcessID);
    auto top = tmp.value.walkAll(name);
    scope (exit)
        cast(void) tmp.value.removeTree(name);
    auto a = top.value.walkAll("a");
    auto b = top.value.walkAll("b");
    assert(!a.value.writeFileAtomic("f", "x").hasError);
    assert(!b.value.symlinkAt("l", "../a/f").hasError);
    assert(!b.value.symlinkAt("dir", "../a").hasError);
    assert(!b.value.symlinkAt("out", "../../elsewhere").hasError);
    assert(resolvedPath(top.value, "b/l") == "a/f");
    assert(resolvedPath(top.value, "b/dir/f") == "a/f");
    assert(resolvedPath(top.value, "b/out") is null);
    string text_;
    assert(readAll(top.value, resolvedPath(top.value, "b/l"), text_) && text_ == "x");
}

// A time in ns since the epoch, in UTC to the second.
private string usedAt(long ns) @safe
{
    import std.datetime.systime : SysTime, unixTimeToStdTime;
    import std.datetime.timezone : UTC;

    return SysTime(unixTimeToStdTime(ns / 1_000_000_000), UTC()).toISOExtString;
}

/// The results of the store beneath the cache directory `cache` (BGS7); none
/// when there is no store there.
StoreEntry[] storeEntries(string cache)
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    auto vfs = new BlockingVfs;
    auto top = openRoot!(Rights.all)(vfs, cache, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    if (top.hasError)
        return null;
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    if (build.hasError || !Store!(typeof(build.value)).open(build.value, leaseHolder(), store))
        return null;
    scope (exit)
        store.close();
    return store.entries;
}

/**
BGS7's operations on the store beneath the cache directory `cache`, as
`ci cache` exposes them, reporting to `writer`: `size`, `stats` (`size`
and each layout directory, its bytes and last use), `list`, `gc`, `verify`,
`evict` (to the default bound, or `evict=<bytes>`), `prune-layouts` (the
older layouts idle for BGS10's week, or `prune-layouts=<seconds>`, never
one used within the hour; `prune-layouts-force=<seconds>` drops that hour,
so 0 takes every one no live process holds), and
`remove-key=`, `remove-task=`, `remove-package=` or `remove-toolchain=` a
value. A removal waits for no lease another live process holds; it leaves
that result and names it. Returns the command's exit status: 0, 1 when
verification found a corrupt result or a lease held a removal back, and 2
for an unknown operation or a store that cannot be opened.
*/
int storeOperation(W)(string cache, string op, ref W writer)
{
    import std.conv : to;
    import sparkles.build_graph.store : layouts;
    import std.range.primitives : put;
    import std.string : indexOf;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
    import sparkles.event_horizon.sys : BlockingVfs;

    void line(string s)
    {
        put(writer, s);
        put(writer, "\n");
    }
    auto vfs = new BlockingVfs;
    auto top = openRoot!(Rights.all)(vfs, cache, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    if (top.hasError)
    {
        line("no store at " ~ cache);
        return 2;
    }
    auto build = top.value.walkAll("build");
    Store!(typeof(build.value)) store;
    const self = leaseHolder();
    if (build.hasError || !Store!(typeof(build.value)).open(build.value, self, store))
    {
        line("cannot open the store at " ~ cache);
        return 2;
    }
    store.holderAlive = &holderRuns;
    scope (exit)
        store.close();
    const eq = op.indexOf('=');
    const name = eq >= 0 ? op[0 .. eq] : op;
    const value = eq >= 0 ? op[eq + 1 .. $] : null;
    bool alive(string holder) => holderRuns(holder);
    switch (name)
    {
        case "size", "stats":
            ulong bytes;
            const entries = store.entries;
            foreach (ref e; entries)
                bytes += e.bytes;
            // The exact count first (`resultBytesOf` reads it), then as every
            // size `ci` shows is written.
            const records = store.recordBytes; // a walk: read once
            line(text(entries.length, " results, ", bytes, " bytes (", formatted!writeBytes(bytes), "); records ",
                records, " bytes (", formatted!writeBytes(records), ")"));
            // BGS10: every layout, this one among them; `size` stays cheap.
            // Its own holder file aside: whether another process uses each.
            bool others(string h) => h != self && holderRuns(h);
            if (name == "stats")
                foreach (ref l; layouts(build.value, &others, sizes: true))
                    line(text("layout ", l.name, ": ", formatted!writeBytes(l.bytes), ", last used ",
                        l.lastUsedNs ? usedAt(l.lastUsedNs) : "unknown",
                        l.version_ == layoutVersion ? ", this one's" : "", l.live ? ", in use" : ""));
            return 0;
        case "list":
            foreach (ref e; store.entries)
                line(text(e.key, " ", e.bytes, " ", e.recency, " ", e.task));
            return 0;
        case "gc":
            line(text(store.collectGarbage(&alive), " entries collected"));
            return 0;
        case "prune-layouts", "prune-layouts-force":
        {
            import sparkles.build_graph.store : collectOlderLayouts, defaultLayoutIdleNs;

            long idleNs = defaultLayoutIdleNs;
            if (value.length)
            {
                ulong seconds;
                try
                    seconds = value.to!ulong;
                catch (Exception)
                {
                    line(name ~ " takes an age in seconds: " ~ value);
                    return 2;
                }
                // An age past what a long holds in ns keeps every layout.
                idleNs = seconds > long.max / 1_000_000_000 ? long.max : cast(long) seconds * 1_000_000_000;
            }
            const removed = collectOlderLayouts(build.value, &alive, layoutVersion, idleNs,
                name == "prune-layouts-force");
            foreach (old; removed)
                line("removed the older layout " ~ old);
            line(text(removed.length, " older layouts removed"));
            return 0;
        }
        case "verify":
            const corrupt = store.verify();
            foreach (k; corrupt)
                line("corrupt: " ~ k);
            line(text(corrupt.length, " corrupt"));
            return corrupt.length ? 1 : 0;
        case "evict", "reclaim":
            ulong bound = 20UL << 30;
            try
                if (value.length)
                    bound = value.to!ulong;
            catch (Exception)
            {
                line(name ~ " takes a byte count: " ~ value);
                return 2;
            }
            // `reclaim` frees the evicted results' bytes before it returns.
            const r = store.evict(bound, 1UL << 30, &alive, name == "reclaim");
            line(text(r.evicted.length, " evicted, ", r.leased.length, " held by leases, ", r.recordsDropped,
                " records dropped; ", formatted!writeBytes(r.resultBytes), " of results, ", formatted!writeBytes(r.recordBytes),
                " of records"));
            return 0;
        case "forget-key": // BGS9: the result, and the record eviction leaves of one
        {
            string[] held;
            const removed = store.remove((ref const ResultRecord r) => r.resultKey == value, &alive, held);
            const forgotten = !held.length && store.forgetRecord(value);
            // One that could not be moved is still there to be reused.
            const kept = held.length || store.publishedRecord(value) !is null || store.hasRecord(value);
            line(text(held.length ? "held by a live lease: " : kept ? "could not be removed: "
                : removed.length || forgotten ? "removed " : "not published: ", value));
            return kept ? 1 : 0;
        }
        case "remove-key", "remove-task", "remove-package", "remove-toolchain":
            bool which(ref const ResultRecord r)
            {
                import std.array : split;

                const parts = r.task.split(":");
                return name == "remove-key" ? r.resultKey == value
                    : name == "remove-task" ? r.task == value
                    : name == "remove-package" ? parts.length > 1 && parts[1] == value.replace(":", ".")
                    : r.toolchain == value;
            }
            string[] held;
            const removed = store.remove(&which, &alive, held);
            foreach (k; held)
                line("held by a live lease: " ~ k);
            line(text(removed.length, " removed"));
            return held.length ? 1 : 0;
        default:
            line("unknown cache operation " ~ op);
            return 2;
    }
}

/**
CIC13's sample of a run's cacheable actions for the determinism check
(BGS9): their tasks ordered by the SHA-256 of `commit` followed by each one's
result key (from `resultKeys`, by task), then the first `n` compiles and the
first `n` actions of the other kinds (`archive`, `link`, `generate`)
together, in that order. The order changes with every commit, so successive
runs check different actions, while a rerun of one commit checks the same.
*/
string[] determinismSample(const string[string] resultKeys, string commit, size_t n) @safe
{
    import std.algorithm.sorting : sort;
    import std.digest.sha : sha256Of;

    static immutable cacheable = ["compile:", "archive:", "link:", "generate:"];
    string[2][] ordered;
    foreach (task, key; resultKeys)
        foreach (prefix; cacheable)
            if (task.startsWith(prefix))
                ordered ~= [hexOf(sha256Of(commit ~ key)), task];
    ordered.sort!((a, b) => a[0] < b[0] || (a[0] == b[0] && a[1] < b[1]));
    string[] compiles, others;
    foreach (o; ordered)
        if (o[1].startsWith("compile:"))
        {
            if (compiles.length < n)
                compiles ~= o[1];
        }
        else if (others.length < n)
            others ~= o[1];
    return compiles ~ others;
}

///
@("build_graph.execute.determinismSample")
@safe unittest
{
    import std.algorithm.searching : all;

    string[string] keys;
    foreach (i; 0 .. 10)
        keys[text("compile:c", i)] = text("ck", i);
    foreach (i; 0 .. 3)
        keys[text("link:l", i)] = text("lk", i);
    keys["test:t"] = "tk"; // a test is never sampled
    const a = determinismSample(keys, "aaaa", 4);
    assert(a.length == 7 && a[0 .. 4].all!(t => t.startsWith("compile:")) && a[4 .. $].all!(t => t.startsWith("link:")));
    assert(determinismSample(keys, "aaaa", 4) == a);
    assert(determinismSample(keys, "bbbb", 4) != a);
}

/// TDM20, ci CIC23: an action killed at its own memory limit records that
/// limit as its peak, marked a kill, under its memory identity, which is what
/// the next run predicts it from (`ci`'s `run_resources.predict`), so its
/// next limit is twice it. The limit needs a delegated memory controller, so
/// the test re-runs itself alone in a delegated user scope, and skips without
/// one.
@("build_graph.execute.memoryPeaks.aKillRecordsItsLimit")
@serial
@system unittest
{
    version (linux)
    {
        import std.algorithm.iteration : splitter;
        import std.algorithm.searching : canFind;
        import std.array : appender;
        import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, thisExePath;
        import std.path : buildPath;
        import std.process : environment, execute, thisProcessID;
        import sparkles.base.buffer : SharedBuffer;
        import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
        import sparkles.build_primitives.task.model : OutputPolicy, taskId;
        import sparkles.event_horizon.cgroup : delegateRuns;
        import sparkles.test_runner.skip : skipTest;

        enum name = "build_graph.execute.memoryPeaks.aKillRecordsItsLimit";
        enum marker = "SPARKLES_BUILD_GRAPH_TEST_SCOPED";
        enum ulong mib = 1UL << 20;
        if (environment.get(marker, "") != "1")
        {
            string[] scopeArgs = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "--no-ask-password",
                "-p", "Delegate=yes", "-p", text("MemoryMax=", 1536 * mib), "-p", "MemorySwapMax=0"];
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

        string sh;
        foreach (dir; environment.get("PATH", "").splitter(':'))
            if (exists(buildPath(dir, "sh")))
            {
                sh = buildPath(dir, "sh");
                break;
            }
        assert(sh.length, "sh is on PATH");
        const top = buildPath(tempDir, text("memory-peaks-", thisProcessID));
        scope (exit)
            if (exists(top))
                rmdirRecurse(top);
        const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), run = buildPath(cache, "runs", "one");
        mkdirRecurse(root);
        mkdirRecurse(run);
        // Predicted at 64 MiB, measured: limited at twice that, raised to the
        // driver's floor of 512 MiB; it touches a 768 MiB buffer.
        const id = taskId("generate", "r.big", "library", "ldc", "abc123abc123").value;
        ActionGraph g;
        g.actions ~= Action(ActionKind.generate, id, 0,
            TaskAction(ProcessAction(argv: [sh, "-c", "dd if=/dev/zero of=/dev/null bs=768M count=4 2>/dev/null; "
                ~ ": > $OUT/done"])), [DeclaredOutput("done")], defaultWeight(ActionKind.generate));
        auto layout = RunLayout(root, run, cache);
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
        {
            n.outputPolicy = OutputPolicy.tailOnFailure;
            n.resources.memoryBytes = 64 * mib;
            n.resources.memoryMeasured = true;
        }
        RunReporting reporting;
        reporting.resources.memoryLimitFactor = 2;
        reporting.resources.memoryLimitCeiling = 1024 * mib;
        RunStats stats;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 1, &stats, false, null, reporting);
        assert(r.exitCode != 0, log[]);
        assert(log[].canFind("killed at its memory limit of 512.0MiB"), log[]);
        const peak = memoryIdentity(id.text) in stats.memoryPeaks;
        assert(peak !is null, text(stats.memoryPeaks));
        assert(*peak == MemoryPeak(512 * mib, true, false), text(*peak));
    }
    else
    {
        import sparkles.test_runner.skip : skipTest;

        return skipTest("a memory limit per process is Linux's");
    }
}

/// Task-DAG PLAN M7 item 2: a build action's process runs with
/// `oom_score_adj` 1000, raised by its spawn from a starting score below it
/// (this process lowers its own to 999 first when a test worker's 1000 would
/// pass without the write), so a shortage takes it before `ci`.
@("build_graph.execute.oomScore.anActionRunsAt1000")
@serial
@system unittest
{
    version (linux)
    {
        import core.sys.posix.unistd : getpid;
        import std.algorithm.iteration : splitter;
        import std.array : appender;
        import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir;
        import std.path : buildPath;
        import std.process : environment, thisProcessID;
        import std.string : strip;
        import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
        import sparkles.build_primitives.task.model : taskId;
        import sparkles.event_horizon.cgroup : writeOomScoreAdj;
        import sparkles.test_runner.skip : skipTest;

        const lowered = readText("/proc/self/oom_score_adj").strip == "1000";
        if (lowered && writeOomScoreAdj(getpid(), 999) != 0)
            return skipTest("this process has oom_score_adj 1000, which a child inherits, and cannot lower it");
        scope (exit)
            if (lowered)
                cast(void) writeOomScoreAdj(getpid(), 1000);
        string sh;
        foreach (dir; environment.get("PATH", "").splitter(':'))
            if (exists(buildPath(dir, "sh")))
            {
                sh = buildPath(dir, "sh");
                break;
            }
        assert(sh.length, "sh is on PATH");
        const top = buildPath(tempDir, text("oom-score-", thisProcessID));
        scope (exit)
            if (exists(top))
                rmdirRecurse(top);
        const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), run = buildPath(cache, "runs", "one");
        mkdirRecurse(root);
        mkdirRecurse(run);
        // It reads its own score until the spawn's write lands, boundedly. It
        // states its environment: a generator that states none has no key, so
        // it would publish nothing to read the score from.
        const id = taskId("generate", "r.score", "library", "ldc", "abc123abc123").value;
        ActionGraph g;
        g.actions ~= Action(ActionKind.generate, id, 0, TaskAction(ProcessAction(argv: [sh, "-c",
            `i=0; s=; while [ $i -lt 200000 ]; do read -r s < /proc/self/oom_score_adj; [ "$s" = 1000 ] && break; `
            ~ `i=$((i+1)); done; echo "$s" > $OUT/score`], envDelta: [EnvEntry("PATH", environment.get("PATH", ""))])),
            [DeclaredOutput("score")], defaultWeight(ActionKind.generate));
        auto layout = RunLayout(root, run, cache);
        RunStats stats;
        auto log = appender!string;
        assert(runActions(executionNodes(g, layout, null), g, layout, log, 1, &stats).exitCode == 0, log[]);
        const key = stats.resultKeys.get(id.text, null);
        assert(key.length, "the action published");
        assert(readText(buildPath(cache, "build", text("v", layoutVersion), "results", key, "out", "score")).strip
            == "1000");
    }
    else
    {
        import sparkles.test_runner.skip : skipTest;

        return skipTest("oom_score_adj is Linux's");
    }
}

/// The key audit (testing.md, Oracle 9's "The key audit"): each input that
/// can change an action's output, changed alone, makes the action run again,
/// and an input no walk here can digest leaves the action without a key.
@("build_graph.execute.keys.coverEveryInput")
@system unittest
{
    // The shared library suffix the linker searches for (BGK9).
    version (OSX)
        enum so = ".dylib";
    else
        enum so = ".so";
    import core.sys.posix.unistd : symlink;
    import std.algorithm.iteration : splitter;
    import std.algorithm.sorting : sort;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import std.string : toStringz;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("key-audit-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), ext = buildPath(top, "ext");
    foreach (d; ["lib", "lib2", "lib3", "lib4", "src", "gen", "other", "other2", "inc2", "inc3", "pkg/src"])
        mkdirRecurse(buildPath(root, d));
    mkdirRecurse(buildPath(ext, "inc"));
    // A library the link searches for begins as an archive does: one that
    // is not (a linker script) leaves the link unkeyed.
    void put(string path, string bytes)
    {
        import std.path : baseName;

        const lib = path.endsWith(".a") || baseName(path).startsWith("lib") && path.endsWith(so);
        write(buildPath(root, path), (lib ? "!<arch>\n" : "") ~ bytes);
    }
    put("lib/libfoo.a", "foo 1");
    put("lib/script.ld", "SECTIONS 1");
    put("lib/other.ld", "SECTIONS 1");
    put("lib2/libqux" ~ so, "qux.so 1");
    put("lib2/libqux.a", "qux.a 1");
    put("lib/exports.map", "{ global: *; };");
    put("lib/flags.rsp", "-v");
    put("lib/darwin.a", "darwin 1");
    put("lib2/libbaz" ~ so, "baz.so 1");
    put("lib2/libbaz.a", "baz.a 1");
    put("gen/in.txt", "in 1");
    put("src/a.c", "int a;");
    put("other/target.d", "module target;");
    put("pkg/src/m.d", "module m;");
    put("other2/f.d", "module f;");
    put("afile", "not a directory");
    put("libver.so.1", "ver 1");
    foreach (lib; ["pre", "post"])
        foreach (suffix; [so, ".a"])
            put("lib3/lib" ~ lib ~ suffix, lib ~ suffix ~ " 1");
    write(buildPath(ext, "ldc2.conf"), "default: {};");
    write(buildPath(ext, "libbar.a"), "!<arch>\nbar 1");
    write(buildPath(ext, "libsym.a.1"), "!<arch>\nsym 1");
    write(buildPath(ext, "libsym.a.2"), "!<arch>\nsym 1"); // the same bytes: only the link changes
    assert(symlink("libsym.a.1".toStringz, buildPath(ext, "libsym.a").toStringz) == 0);
    assert(symlink("../other/target.d".toStringz, buildPath(root, "inc3/link.d").toStringz) == 0);
    assert(symlink("other2".toStringz, buildPath(root, "inc4").toStringz) == 0);

    TaskId id(string kind, string name, string role = "library")
        => taskId(kind, name, role, "ldc", "abc").value;
    const l = id("link", "r.l", "test-root"), l2 = id("link", "r.l2", "test-root");
    const p = id("generate", "r.p"), q = id("generate", "r.q"), f = id("generate", "r.f");
    const rt = id("generate", "r.rt", "test-root");
    const k = id("compile", "r.k"), k2 = id("compile", "r.k2"), c = id("compile", "r.c");
    const k3 = id("compile", "r.k3"), k4 = id("compile", "r.k4"), k5 = id("compile", "r.k5");
    const l3 = id("link", "r.l3", "test-root");
    const l4 = id("link", "r.l4", "test-root"), l5 = id("link", "r.l5", "test-root");
    const l6 = id("link", "r.l6", "test-root"), l7 = id("link", "r.l7", "test-root");
    const l8 = id("link", "r.l8", "test-root"), l9 = id("link", "r.l9", "test-root");
    const g2 = id("generate", "r.g2");
    const c2 = id("compile", "r.c2"), c3 = id("compile", "r.c3");
    const t = id("test", "r.t", "test-root");
    ActionGraph g;
    size_t variant;
    void process(ActionKind kind, TaskId task, string script, string[] args, EnvEntry[] env = null)
    {
        g.actions ~= Action(kind, task, variant++, TaskAction(ProcessAction(argv: [sh, "-c", script, "sh"] ~ args,
            envDelta: env)), [DeclaredOutput("o")], defaultWeight(kind));
    }
    // Links: `foo` resolved along `-L-Llib`, a library outside the worktree,
    // linker files named through `-L` (a plain operand, a script, a version
    // script), a response file and a `$ROOT/` operand; and `baz` under
    // `-Bstatic`, where the archive wins over the shared library beside it.
    process(ActionKind.link, l, "printf l > $OUT/o", ["-L-Llib", "-L-lfoo", buildPath(ext, "libbar.a"),
        "-Llib/script.ld",
        "$ROOT/lib/darwin.a", buildPath(ext, "libsym.a")]);
    process(ActionKind.link, l2, "printf l > $OUT/o", ["-L-Llib2", "-L-Bstatic", "-L-lbaz", "-L-Bdynamic", "-L-lqux"]);
    // Forms whose inputs no key establishes: a response file (it may name
    // files and libraries), the linker's state stack, a preprocessor search
    // option LDC forwards whole. Each leaves the link without a key.
    process(ActionKind.link, l4, "printf l > $OUT/o", ["@lib/flags.rsp"]);
    process(ActionKind.link, l5, "printf l > $OUT/o", ["-L--push-state"]);
    process(ActionKind.link, l6, "printf l > $OUT/o", ["-Xcc=-I/opt/x"]);
    // A linker script (it may name inputs), and one library in both modes.
    process(ActionKind.link, l7, "printf l > $OUT/o", ["-L-Tlib/other.ld"]);
    process(ActionKind.link, l8, "printf l > $OUT/o", ["-L-Llib2", "-L-Bstatic", "-L-lbaz", "-L-Bdynamic", "-L-lbaz"]);
    // A library that is a linker script names inputs its bytes do not hold.
    write(buildPath(root, "lib4/libscr" ~ so), "INPUT(other.a)");
    process(ActionKind.link, l9, "printf l > $OUT/o", ["-L-Llib4", "-L-lscr"]);
    // `-static` through `-L` reaches the C driver, for every library; and a bare versioned
    // shared library at the root is an operand.
    process(ActionKind.link, l3, "printf l > $OUT/o", ["-L-Llib3", "-L-lpre", "-L-static", "-L-lpost", "libver.so.1"]);
    // A generator, and one whose environment names its outputs.
    process(ActionKind.generate, p, "IFS= read -r x < \"$1\"; printf %s \"$x\" > $OUT/o", ["gen/in.txt"],
        [EnvEntry("TMPDIR", "$MEASURE")]);
    process(ActionKind.generate, q, "IFS= read -r x < \"$FROM/o\"; printf %s \"$x\" > $OUT/o", null,
        [EnvEntry("FROM", "$IN(" ~ p.text ~ ")")]);
    g.edges ~= TaskEdge(p, q, EdgeCondition.onSuccess, EdgeReason.packageDependency);
    // A generator option naming a file its tool reads.
    write(buildPath(ext, "tmpl.txt"), "template 1");
    process(ActionKind.generate, g2, "printf g > $OUT/o", ["--template=" ~ buildPath(ext, "tmpl.txt")],
        [EnvEntry("TMPDIR", "$MEASURE")]);
    // In-process generators: a file, and a test root reading the tested source.
    g.actions ~= Action(ActionKind.generate, f, variant++, TaskAction(InProcessAction("generate:file", ["$OUT/o", "f"])),
        [DeclaredOutput("o")], defaultWeight(ActionKind.generate));
    g.actions ~= Action(ActionKind.generate, rt, variant++, TaskAction(InProcessAction("generate:test-root-module",
        ["pkg", "$OUT/dub_test_root.d", "src", "--", "src/m.d"])), [DeclaredOutput("dub_test_root.d")],
        defaultWeight(ActionKind.generate));
    // Conservative compiles: one with an import root outside the worktree
    // (unkeyed), one whose root holds a link to a worktree file.
    process(ActionKind.compile, k, "printf k > $OUT/o", ["-I=" ~ buildPath(ext, "inc")]);
    process(ActionKind.compile, k2, "printf k > $OUT/o", ["-I=inc3"]);
    // A root that is a link to a worktree directory, one that is a file (no
    // directory: absent), and a recipe's configuration after the toolchain's
    // (unkeyed).
    process(ActionKind.compile, k3, "printf k > $OUT/o", ["-I=inc4"]);
    process(ActionKind.compile, k4, "printf k > $OUT/o", ["-I=afile/sub"]);
    process(ActionKind.compile, k5, "printf k > $OUT/o", ["-conf=/nix/store/toolchain.conf",
        "-conf=" ~ buildPath(ext, "ldc2.conf")]);
    // ImportC compiles: C include roots outside the worktree in DMD's and the
    // `-isystem` spelling (unkeyed), and one in the worktree named absolutely.
    process(ActionKind.compile, c, "printf c > $OUT/o", ["src/a.c", "-P=-I" ~ buildPath(ext, "inc")]);
    process(ActionKind.compile, c3, "printf c > $OUT/o", ["src/a.c", "-P-isystem" ~ buildPath(ext, "inc")]);
    process(ActionKind.compile, c2, "printf c > $OUT/o", ["src/a.c", "-P-I" ~ buildPath(root, "inc2")]);
    // And a test.
    process(ActionKind.test, t, "printf t > $OUT/o", null);

    RunStats stats;
    size_t runs;
    string handlers = "code 1";
    string[] ran()
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache, "t1");
        layout.handlers = handlers;
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 2, &stats);
        assert(r.exitCode == 0, log[]);
        assert(readText(buildPath(run, "out", RunLayout.idPath(q), "o")) == readText(buildPath(root, "gen/in.txt")),
            "the consumer read its producer's output");
        return stats.executedTasks.dup.sort.release;
    }
    // Unkeyed, `k`, `c` and `c3` run every time, and a test is never reused
    // (BGX3); `changed` are those that run besides.
    void runsAgain(string why, const TaskId[] changed...)
    {
        string[] want;
        foreach (x; changed ~ [k, c, c3, k5, l4, l5, l6, l7, l8, l9, t])
            want ~= x.text;
        const got = ran();
        assert(got == want.sort.release, why ~ ": " ~ text(got));
    }

    cast(void) ran(); // cold
    runsAgain("warm");
    foreach (x; [k, c, c3, k5, l4, l5, l6, l7, l8, l9])
        assert(x.text !in stats.declaredKeys, x.text);
    foreach (x; [k3, k4])
        assert(x.text in stats.declaredKeys, x.text);
    // A library the link resolved, rewritten in place (BGK9).
    put("lib/libfoo.a", "foo 2");
    runsAgain("a resolved library's bytes", l);
    // A library outside the worktree, named as an argument.
    write(buildPath(ext, "libbar.a"), "!<arch>\nbar 2");
    runsAgain("an argument's file outside the worktree", l);
    // Linker files named through `-L`, a response file, a `$ROOT/` operand.
    foreach (file; ["lib/script.ld", "lib/darwin.a"])
    {
        put(file, readText(buildPath(root, file)) ~ " 2");
        runsAgain(file, l);
    }
    // Under `-Bstatic`, the archive; after `-Bdynamic`, the shared library.
    put("lib2/libbaz.a", "baz.a 2");
    runsAgain("the archive -Bstatic resolves", l2);
    put("lib2/libqux.a", "qux.a 2");
    runsAgain("an archive -Bdynamic passes over");
    put("lib2/libqux" ~ so, "qux.so 2");
    runsAgain("the shared library -Bdynamic resolves", l2);
    // An argument's link outside the worktree, retargeted.
    {
        import std.file : remove;

        remove(buildPath(ext, "libsym.a"));
        assert(symlink("libsym.a.2".toStringz, buildPath(ext, "libsym.a").toStringz) == 0);
    }
    runsAgain("a retargeted link", l);
    // The driver's `-static` (LDC passes `-L` flags to it) applies to every
    // library, before it too: the archive alone.
    put("lib3/libpre.a", "pre.a 2");
    runsAgain("the archive -static selects, before it", l3);
    put("lib3/libpre" ~ so, "pre.so 2");
    runsAgain("a shared library -static passes over");
    put("lib3/libpost" ~ so, "post.so 2");
    runsAgain("a shared library passed over after -static");
    put("lib3/libpost.a", "post.a 2");
    runsAgain("the archive after -static", l3);
    put("libver.so.1", "ver 2");
    runsAgain("a bare versioned shared library", l3);
    // A file beneath a root that is a link.
    put("other2/f.d", "module g;");
    runsAgain("a file beneath a linked root", k3);
    // A producer's outputs, named through its consumer's environment.
    put("gen/in.txt", "in 2");
    runsAgain("a producer named in the environment", p, q);
    write(buildPath(ext, "tmpl.txt"), "template 2");
    runsAgain("a file a generator option names", g2);
    // A tested source a test root reads.
    put("pkg/src/m.d", "module n;");
    runsAgain("a tested source", rt);
    // A file a conservative compile's root reaches through a link.
    put("other/target.d", "module target2;");
    runsAgain("a file reached through a link", k2);
    // A header in a C root named by its absolute path in the worktree.
    put("inc2/h.h", "int h;");
    runsAgain("a header in a worktree C root", c2);
    // The in-process generators' code (BGT1).
    handlers = "code 2";
    runsAgain("the in-process generators' code", f, rt);
    runsAgain("settled");
}

/// Odd store states fall back safely: each is a miss or is ignored, never a
/// wrong hit or a failed run, and a corrupt entry is replaced by the next
/// publication (BGS6, BGS10, BGK5).
@("build_graph.execute.storeEdgeCases")
@system unittest
{
    import std.conv : octal;
    import core.sys.posix.sys.stat : mkfifo;
    import core.sys.posix.unistd : geteuid;
    import std.string : indexOf, toStringz;
    import std.algorithm.iteration : splitter;
    import std.array : appender, replace;
    import std.datetime.systime : Clock;
    import std.file : exists, getAttributes, mkdirRecurse, readText, remove, rmdirRecurse, setAttributes, setTimes,
        tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import core.time : hours;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_graph.store : layoutVersion;
    import sparkles.build_primitives.task.model : OutputPolicy, taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("store-edges-", thisProcessID));
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache");
    const v = buildPath(cache, "build", text("v", layoutVersion));
    scope (exit)
        if (exists(top))
        {
            foreach (d; [v, buildPath(v, "holders")])
                if (exists(d))
                    setAttributes(d, octal!755);
            rmdirRecurse(top);
        }
    mkdirRecurse(buildPath(root, "src"));
    write(buildPath(root, "src/in.txt"), "in 1");
    const a = taskId("generate", "r.a", "library", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, a, 0, TaskAction(ProcessAction(argv: [sh, "-c",
        "IFS= read -r x < \"$1\"; printf %s \"$x\" > $OUT/x", "sh", "src/in.txt"], envDelta: [EnvEntry("TMPDIR", "$MEASURE")])),
        [DeclaredOutput("x")],
        defaultWeight(ActionKind.generate));

    RunStats stats;
    size_t runs;
    // Whether the action ran; the run succeeds and its output is the input's
    // either way.
    string lastLog;
    bool ran(string[] replacing = null)
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache, "t1");
        layout.replaceTasks = replacing;
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 1, &stats);
        assert(r.exitCode == 0, log[]);
        assert(readText(buildPath(run, "out", RunLayout.idPath(a), "x")) == readText(buildPath(root, "src/in.txt")),
            "the output is the input's: " ~ log[]);
        lastLog = log[];
        return stats.executedTasks.length > 0;
    }

    assert(ran(), "cold");
    assert(!ran(), "warm");
    const key = stats.resultKeys[a.text];
    const entry = buildPath(v, "results", key);

    // Half-written or corrupt entries: a missing record, a malformed one, one
    // cut short after its key or before its last line, another key's, and a
    // record or an entry of another kind (a directory, a FIFO, which a read
    // would block on, a regular file). Each is a miss, the entry goes, and
    // the run publishes in its place.
    remove(buildPath(entry, "record"));
    assert(ran(), "a missing record");
    assert(!ran(), "published again after a missing record");
    const record = readText(buildPath(entry, "record"));
    const otherKey = (key[0] == '0' ? "1" : "0") ~ key[1 .. $];
    const cut = record[0 .. record.indexOf("\nstatus ") + 1];
    import sparkles.build_graph.store : formatVersion;

    const bare = text("format ", formatVersion, "\nresult ", key, "\nend\n"); // no task, status or outputs
    // A success whose record lists no output, its lines otherwise whole.
    string noOutputs;
    foreach (line; record.splitter('\n'))
        if (line.length && !line.startsWith("output "))
            noOutputs ~= line ~ "\n";
    foreach (bad; ["garbage\n", cut, record[0 .. $ - "end\n".length], bare, noOutputs, record.replace(key, otherKey)])
    {
        write(buildPath(entry, "record"), bad);
        assert(ran(), "a corrupt record: " ~ bad);
        assert(!ran(), "published again after " ~ bad);
    }
    void replaceRecord(scope void delegate(string path) make, string what)
    {
        remove(buildPath(entry, "record"));
        make(buildPath(entry, "record"));
        assert(ran(), what);
        assert(!ran(), "published again after " ~ what);
    }
    // An output that gained an execute bit is not what was published.
    setAttributes(buildPath(entry, "out", "x"), octal!755);
    assert(ran(), "an output whose execute bit changed");
    assert(!ran(), "published again after an execute bit changed");
    replaceRecord((p) => mkdirRecurse(p), "a directory for a record");
    replaceRecord((p) { assert(mkfifo(p.toStringz, octal!644) == 0); }, "a FIFO for a record");
    rmdirRecurse(entry);
    write(entry, "x");
    assert(ran(), "a file for an entry");
    assert(!ran(), "published again after a file for an entry");
    // A record in another format is another build's (BGS10): a miss, left in
    // place.
    const foreign = record.replace("format ", "format 9");
    write(buildPath(entry, "record"), foreign);
    assert(ran() && ran(), "another format");
    assert(readText(buildPath(entry, "record")) == foreign, "another format's record stays");
    write(buildPath(entry, "record"), record);
    assert(!ran(), "this format again");

    // A broken entry beside the digest record eviction leaves (BGS5): the
    // record serves no consumer in its place; the action runs and publishes.
    write(buildPath(v, "records", key), readText(buildPath(entry, "record")));
    remove(buildPath(entry, "out", "x"));
    assert(ran(), "a broken entry with a digest record");
    assert(!lastLog.canFind("served from its digest record"), lastLog);
    assert(!ran(), "published again after a broken entry with a digest record");
    // A replacement meeting a broken entry it did not look up: the lookup in
    // its publication moves it aside, and the replacement takes the key.
    remove(buildPath(entry, "record"));
    assert(ran([a.text]), "a replacement over a broken entry");
    assert(exists(buildPath(entry, "record")), "the replacement was published: " ~ lastLog);
    assert(!ran(), "the replacement serves the next run");

    // What a crashed run leaves: a staging entry, a journal ending in half a
    // line, and the mark of a process that is gone; and a half-written older
    // layout. A lookup takes none of them.
    mkdirRecurse(buildPath(v, "staging", "dead-0", "out"));
    write(buildPath(v, "staging", "dead-0", "record"), "format");
    write(buildPath(v, "holders", "999999999-1"), "# generation\n" ~ key[0 .. 10]);
    mkdirRecurse(buildPath(v, "leases", key));
    write(buildPath(v, "leases", key, ".moving-999999999-1"), "");
    // Half-written older layouts: v3, and v4, which a run of the last build
    // crashed in, its staging entry and journal left behind.
    foreach (old; ["v3", "v4"])
    {
        mkdirRecurse(buildPath(cache, "build", old, "results", key, "out"));
        write(buildPath(cache, "build", old, "results", key, "record"), "format 2\n");
        mkdirRecurse(buildPath(cache, "build", old, "staging", "dead-0"));
        mkdirRecurse(buildPath(cache, "build", old, "holders"));
        write(buildPath(cache, "build", old, "holders", "999999999-1"), "# generation\n");
    }
    assert(!ran(), "a crashed run's leftovers");
    assert(!exists(buildPath(v, "leases", key, ".moving-999999999-1")), "a dead mark is cleaned up");

    // A future modification time: the input is rehashed on every read, so
    // an edit that keeps its size and time is seen.
    const future = Clock.currTime + 1.hours;
    setTimes(buildPath(root, "src/in.txt"), future, future);
    cast(void) ran();
    write(buildPath(root, "src/in.txt"), "in 2");
    setTimes(buildPath(root, "src/in.txt"), future, future);
    assert(ran(), "an edit under a future time");
    assert(stats.futureTimes.length, "the future time is reported");
    write(buildPath(root, "src/in.txt"), "in 1");

    if (geteuid() == 0)
    {
        import sparkles.test_runner.skip : skipTest;

        return skipTest("the permission cases: permissions do not bind root");
    }
    // An unreadable record: a miss each time, never a failure, and the entry
    // stays as it is.
    cast(void) ran();
    setAttributes(buildPath(entry, "record"), octal!0);
    assert(ran() && ran(), "an unreadable record");
    assert((getAttributes(buildPath(entry, "record")) & octal!777) == 0, "the unreadable record stays");
    setAttributes(buildPath(entry, "record"), octal!644);
    assert(!ran(), "readable again");
    // A store this process cannot write: the run goes on without it.
    foreach (d; [buildPath(v, "holders"), v])
        setAttributes(d, octal!555);
    assert(ran(), "a read-only store");
    foreach (d; [v, buildPath(v, "holders")])
        setAttributes(d, octal!755);
    assert(!ran(), "writable again");
}

/// A store on another file system than the worktree: its clock vouches for
/// no worktree file (BGK5), so each is hashed as it is read, a run that
/// changed nothing still reuses everything, and an edit is seen.
@("build_graph.execute.storeOnAnotherFileSystem")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.array : appender;
    import std.file : DirEntry, dirEntries, exists, FileException, mkdirRecurse, readText, rmdirRecurse, SpanMode,
        tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : DeclaredOutput, defaultWeight;
    import sparkles.build_primitives.task.model : OutputPolicy, taskId;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.build_graph.store : layoutVersion;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const name = text("store-elsewhere-", thisProcessID);
    const root = buildPath(tempDir, name), cache = buildPath("/dev/shm", name);
    if (!exists("/dev/shm"))
        return skipTest("no /dev/shm");
    mkdirRecurse(buildPath(root, "src"));
    try
        mkdirRecurse(cache);
    catch (FileException e)
        return skipTest("/dev/shm is not writable: " ~ e.msg);
    scope (exit)
        foreach (d; [root, cache])
            if (exists(d))
                rmdirRecurse(d);
    if (DirEntry(root).statBuf.st_dev == DirEntry(cache).statBuf.st_dev)
        return skipTest("the temporary directory is on /dev/shm's file system");
    write(buildPath(root, "src/in.txt"), "in 1");
    const a = taskId("generate", "r.a", "library", "ldc", "abc").value;
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, a, 0, TaskAction(ProcessAction(argv: [sh, "-c",
        "IFS= read -r x < \"$1\"; printf %s \"$x\" > $OUT/x", "sh", "src/in.txt"], envDelta: [EnvEntry("TMPDIR", "$MEASURE")])),
        [DeclaredOutput("x")],
        defaultWeight(ActionKind.generate));
    RunStats stats;
    size_t runs;
    bool ran()
    {
        const run = buildPath(cache, "runs", text(++runs));
        mkdirRecurse(run);
        auto layout = RunLayout(root, run, cache, "t1");
        auto nodes = executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]);
        foreach (ref n; nodes)
            n.outputPolicy = OutputPolicy.tailOnFailure;
        auto log = appender!string;
        const r = runActions(nodes, g, layout, log, 1, &stats);
        assert(r.exitCode == 0, log[]);
        assert(readText(buildPath(run, "out", RunLayout.idPath(a), "x")) == readText(buildPath(root, "src/in.txt")));
        return stats.executedTasks.length > 0;
    }
    assert(ran());
    assert(!ran(), "nothing changed");
    write(buildPath(root, "src/in.txt"), "in 2");
    assert(ran(), "an edit");
    assert(!ran());
    // No worktree digest was cached by the store's clock.
    const digests = buildPath(cache, "build", text("v", layoutVersion), "digests");
    assert(!exists(digests) || dirEntries(digests, SpanMode.depth).empty, "a digest was cached across file systems");
}
