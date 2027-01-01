/++
`ci pipeline build`: a build job's Nix outputs as a task graph (pipeline
P16, CPD20).

The plan packs the outputs a chain joins into one build job and records the
chain as the job's `after` fact. This command reads the job from the plan
document, makes each output a task node that runs `nix build` through
`ci/with-cache.sh` (which pushes what it builds), orders the nodes by those
edges, runs at most `maxParallelBuilds` at once, prints each line of output
under its output's name, and records each build as the task
`nix-build:<item>` on the placement `nix-build-<system>`, whose history the
next plan weighs the outputs by.

Reading the plan is pure and tested here; running the graph is the impure
half at the end.
+/
module pipeline_build;

import std.algorithm.iteration : filter, map, splitter;
import std.array : array, split;
import std.conv : to;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.string : indexOf, strip;

import sparkles.base.expected : Expected, err, ok;
import sparkles.core_cli.args : RunExpected;

/// One output a build job builds.
struct BuildItem
{
    string item; /// The plan's name for it: `desktop/hue`.
    string installable; /// What `nix build` takes: `.#packages.x86_64-linux.hue`.
    string[] after; /// The items of this job it is built after.
    uint memoryGiB; /// What its build claims of the job's memory (CIP29).
}

/// A build job as the plan document names it.
struct BuildJob
{
    string id; ///
    string system; ///
    uint maxParallelBuilds = 1; ///
    uint memoryGiB; /// What its items may claim together; 0: unbounded.
    BuildItem[] items; ///
}

/// `after`'s text, `item=prerequisite,… item=…`, by item.
string[][string] parseAfter(string text) @safe pure
{
    string[][string] after;
    foreach (entry; text.splitter(' '))
    {
        const eq = entry.indexOf('=');
        if (eq <= 0)
            continue;
        after[entry[0 .. eq]] = entry[eq + 1 .. $].split(",");
    }
    return after;
}

///
@("pipelineBuild.parseAfter.entries")
@safe pure
unittest
{
    const after = parseAfter("desktop/ci=desktop/ci-minimal desktop/shell=desktop/ci,desktop/ci-minimal");
    assert(after.length == 2 && after["desktop/ci"] == ["desktop/ci-minimal"]);
    assert(after["desktop/shell"] == ["desktop/ci", "desktop/ci-minimal"]);
    assert(parseAfter("").length == 0);
}

/// The build job `id` of the plan document `planJson`.
Expected!(BuildJob, string) findBuildJob(string planJson, string id) @trusted
{
    JSONValue plan;
    try
        plan = parseJSON(planJson);
    catch (JSONException e)
        return err!BuildJob("the plan is not JSON: " ~ e.msg);
    if ("jobs" !in plan || plan["jobs"].type != JSONType.array)
        return err!BuildJob("the plan has no jobs");
    foreach (job; plan["jobs"].array)
    {
        if (job["group"].str != "build" || job["id"].str != id)
            continue;
        BuildJob found;
        found.id = id;
        found.system = job["system"].str;
        const facts = "facts" in job ? job["facts"] : JSONValue.init;
        string fact(string key) => facts.type == JSONType.object && key in facts ? facts[key].str : "";
        // By length: an absent fact is `""`, which is not null and so is true.
        uint number(string key, uint absent) => fact(key).length ? fact(key).to!uint : absent;
        found.maxParallelBuilds = number("maxParallelBuilds", 1);
        const items = job["items"].array.map!(i => i.str).array;
        const installables = fact("installables").split(" ");
        if (installables.length != items.length)
            return err!BuildJob(format("build job %s names %d items and %d installables", id, items.length,
                installables.length));
        found.memoryGiB = number("memoryGiB", 0);
        const claims = fact("claimsGiB").length ? fact("claimsGiB").split(" ") : null;
        if (claims.length && claims.length != items.length)
            return err!BuildJob(format("build job %s names %d items and %d claims", id, items.length, claims.length));
        const after = parseAfter(fact("after"));
        foreach (k, item; items)
            found.items ~= BuildItem(item, installables[k], after.get(item, null).dup,
                claims.length ? claims[k].to!uint : 0);
        return ok(found);
    }
    return err!BuildJob("the plan has no build job " ~ id);
}

///
@("pipelineBuild.findBuildJob.itemsAndEdges")
@safe
unittest
{
    const plan = `{"jobs":[
        {"group":"test","id":"x 1","system":"x","items":["base"],"facts":{}},
        {"group":"build","id":"x 1","system":"x86_64-linux","items":["desktop/ci","desktop/ci-minimal"],
            "facts":{"installables":".#x.ci .#x.min","maxParallelBuilds":"2",
            "memoryGiB":"14","claimsGiB":"4 11","after":"desktop/ci=desktop/ci-minimal"}}]}`;
    const job = findBuildJob(plan, "x 1");
    assert(job.hasValue, job.error);
    assert(job.value.system == "x86_64-linux" && job.value.maxParallelBuilds == 2);
    assert(job.value.items.length == 2);
    assert(job.value.items[0] == BuildItem("desktop/ci", ".#x.ci", ["desktop/ci-minimal"], 4));
    assert(job.value.items[1] == BuildItem("desktop/ci-minimal", ".#x.min", null, 11));
    assert(job.value.memoryGiB == 14);
    assert(findBuildJob(plan, "x 2").hasError);
    assert(findBuildJob("{", "x 1").hasError);
}

///
@("pipelineBuild.findBuildJob.factsLeftOut")
@safe
unittest
{
    // A system whose plan states no memory, as macOS's does.
    const job = findBuildJob(`{"jobs":[{"group":"build","id":"d 1","system":"aarch64-darwin",
        "items":["desktop/ci"],"facts":{"installables":".#d.ci"}}]}`, "d 1");
    assert(job.hasValue, job.error);
    assert(job.value.maxParallelBuilds == 1 && job.value.memoryGiB == 0);
    assert(job.value.items == [BuildItem("desktop/ci", ".#d.ci")]);
}

/// The task id of the build of `item`, as the records and the plan's costs name it.
string buildTaskId(string item) @safe pure nothrow => "nix-build:" ~ item;

// ── the impure half ───────────────────────────────────────────────────────

/**
`ci pipeline build --plan FILE --job ID`: build the job's outputs as a task
graph (P16). `maxJobs` is each `nix build`'s `--max-jobs`. Fails when any
output failed to build, or was not built because an output it needs failed.
*/
auto runPipelineBuild(string planPath, string jobId, string maxJobs)
{
    import core.time : MonoTime;
    import std.file : readText;
    import std.stdio : stdout, writeln;
    import std.sumtype : match;
    import sparkles.build_primitives.task.action : ProcessAction, TaskAction;
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, kindOf, OutcomeKind,
        PresentationKey, ResourceClaim, TaskEdge, TaskFinished, TaskKind, TaskNode, TaskOutcome, TaskOutput,
        TaskStarted, taskId;
    import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
        ProcessDriverOptions;
    import sparkles.core_cli.args : failRun, ranOk;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : Sched, SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;
    import commands.files : detectRepoRoot;
    import perf_run : RunRecorder;

    const root = detectRepoRoot();
    if (root is null)
        return failRun("ci pipeline build: not inside the repository");
    string text;
    try
        text = readText(planPath);
    catch (Exception e)
        return failRun("reading the plan: " ~ e.msg);
    auto found = findBuildJob(text, jobId);
    if (found.hasError)
        return failRun(found.error);
    const job = found.value;
    if (!job.items.length)
        return ranOk();

    TaskGraphBuilder builder;
    foreach (k, item; job.items)
        builder.add(TaskNode(id: taskId("build", item.item).value, kind: TaskKind.build, label: item.item,
            order: PresentationKey(0, item.item, 0, cast(uint) k),
            resources: ResourceClaim(jobsWeight: 1, memoryBytes: ulong(item.memoryGiB) << 30),
            action: TaskAction(ProcessAction(argv: ["ci/with-cache.sh", "nix", "build", "--no-link",
                "--print-build-logs", "--max-jobs", maxJobs, item.installable], cwd: root))));
    foreach (item; job.items)
        foreach (need; item.after)
            builder.add(TaskEdge(taskId("build", need).value, taskId("build", item.item).value,
                EdgeCondition.onSuccess, EdgeReason.packageDependency));
    auto built = builder.build();
    if (built.hasError)
        return failRun(format("the build job's graph: %s", built.error));
    auto graph = built.value;

    Sched s;
    if (Sched.create(s, SchedOptions(stackSize: 256 * 1024), LoopConfig()).hasError)
        return failRun("no Event Horizon backend on this host");
    auto driver = ProcessDriver(ProcessDriverOptions(repoRoot: root), job.items.length);
    auto sink = new EventChannel;
    MonotonicClock clock;
    auto recorder = RunRecorder.open(root, "pipeline build", [jobId], "nix-build-" ~ job.system, "");
    MonoTime[string] began;
    TaskOutcome[] outcomes;
    const ran = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                for (auto e = sink.take(s); !e.hasError; e = sink.take(s))
                {
                    const at = e.value.at;
                    const line = e.value.text;
                    e.value.payload.match!(
                        (ref const TaskStarted t) { began[graph[t.task].label] = at; },
                        (ref const TaskOutput o) {
                            writeln("[", graph[o.task].label, "] ", line);
                            stdout.flush();
                        },
                        (ref const TaskFinished f) {
                            const item = graph[f.task].label;
                            const ok = kindOf(f.outcome) == OutcomeKind.succeeded;
                            writeln(ok ? "built " : kindOf(f.outcome) == OutcomeKind.failed ? "failed "
                                : "not built, an output it needs was not: ", item);
                            if (auto start = item in began)
                                recorder.add(buildTaskId(item), ok, *start, at);
                        },
                        (ref const _) {});
                }
            });
            outcomes = runGraph(s, clock, graph, driver, *sink,
                ExecutorOptions(capacity: job.maxParallelBuilds,
                    memoryBudget: ulong(job.memoryGiB) << 30)).outcomes;
            sink.close();
        })(s);
    });
    if (ran.hasError)
        return failRun("running the build job's graph failed");
    if (const why = recorder.finish())
        writeln("warning: ", why);
    string[] unbuilt;
    foreach (k, ref o; outcomes)
        if (kindOf(o) != OutcomeKind.succeeded)
            unbuilt ~= graph.nodes[k].label;
    if (unbuilt.length)
        return failRun(format("%d of %d output(s) not built: %-(%s, %)", unbuilt.length, job.items.length,
            unbuilt));
    return ranOk();
}

/**
`ci pipeline --nix-builds`: plan as CI does (provider `local`), then build
each of this host system's build jobs as `ci pipeline build` builds it in CI.
*/
RunExpected!void runLocalNixBuilds(string repoRoot, string historyRemote)
{
    import std.file : tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.build_primitives.task.partition : toJson;
    import sparkles.core_cli.args : failRun, ranOk;
    import sparkles.core_cli.process_utils : runCaptured;
    import pipeline_plan : buildGroup, makePlan, PlanRequest;

    const host = runCaptured(["nix", "eval", "--impure", "--raw", "--expr", "builtins.currentSystem"]);
    if (!host.succeeded)
        return failRun("nix-build: asking Nix for this host's system failed");
    const system = host.stdout.strip;
    string placementLines;
    auto made = makePlan(repoRoot, PlanRequest(provider: "local", historyRemote: historyRemote), placementLines);
    if (made.hasError)
        return failRun("nix-build: planning failed: " ~ made.error);
    const path = buildPath(tempDir, format("ci-pipeline-plan-%d.json", thisProcessID));
    write(path, toJson(made.value));
    string[] failed;
    foreach (ref job; made.value.jobs)
        if (job.group == buildGroup && job.system == system)
        {
            const built = runPipelineBuild(path, job.id, job.facts.get("maxParallelBuilds", "1"));
            if (built.hasError)
                failed ~= job.id;
        }
    return failed.length ? failRun(format("nix-build: build job(s) %-(%s, %) failed", failed)) : ranOk();
}
