/**
`ci pipeline` (ci task-DAG §1.3, M12): the work every CI job does, as one
graph on the build graph's shared store.

$(UL
    $(LI $(B The tests:) every selected package's test legs (the placement's,
        with its coverage), its sanitized test leg (LDC on Linux: each test
        root again with the sanitizer's flags its variants' `profileFlags`,
        keyed apart), and, as clones of its test legs, the extracted modes
        of the packages that use them and the `@slow` tests.)
    $(LI $(B The checks:) each `ci check` a CI job runs, and `ci check
        commit-scope` over the branch's commits: a single check one node, a
        check over many files its parts and its report (CIC2), every body
        and part on a blocking pool's worker, off the scheduler's thread.)
    $(LI $(B The examples:) the standalone ones and the Markdown ones CI
        verifies, each a single-file package of the graph (M9).)
    $(LI $(B The determinism check:) a node after every action it may sample,
        which re-executes its sample in a process of its own (CIC13).)
    $(LI $(B The report:) each job `ci.yml` runs, and what the pipeline did
        for it: ran it, or skipped it, naming why (another host system, the
        Nix backend, a GPU). A job passed only when every test, check and
        example it planned ended passing: a blocked or cancelled one is no
        pass.)
)

With `--placement NAME`, only that placement's mode runs (its tests, its
sanitized tests, or its extracted modes), and every other task is
`Skipped(placement)` in the report.
*/
module pipeline;

import cache_home : sparklesCache;
import core.time : Duration, minutes;

import std.algorithm : all, any, canFind, countUntil, endsWith, filter, map, sort, startsWith;
import std.array : array, join, split;
import std.conv : text;
import std.path : baseName, buildPath;
import std.stdio : writeln;
import std.sumtype : match;

import graph_driver : Planned;
import sparkles.base.logger : info, warning;
import sparkles.build_graph.actions : Action;
import sparkles.build_primitives.task.executor : TaskContext;
import sparkles.build_primitives.task.model : TaskOutcome;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;
import sparkles.event_horizon.sched : Sched;

/// What `ci pipeline` was asked.
struct PipelineRequest
{
    string placement;   /// empty: everything this host runs
    string shard;       /// with `placement`: `K/N`
    string historyTip;  ///
    string historyRemote; ///
    string[] from;      /// package selectors
    bool failFast;      ///
    uint jobs;          /// 0: the host's
    bool interlaced;    ///
    uint determinismSample = 4; ///
    bool dryRun;        /// the build graph's plan, printed; nothing run
    bool nixBuilds;     /// also build this system's missing Nix outputs (P16)
}

/// One job of `ci.yml`, and what the pipeline did for it.
struct JobVerdict
{
    string job;
    string verdict; /// `passed`, `failed`, or `skipped (<why>)`
}

// Whether this run sanitizes its tests: the graph builds with LDC (`$DC`,
// LDC by default), on Linux (M8).
private bool sanitizeHere()
{
    import commands.toolchain : sanitizePlatformSupported;
    import graph_driver : compilerName;

    return compilerName() == "ldc2" && sanitizePlatformSupported();
}

/// Runs the pipeline `r` asks for; fails when any job it ran failed.
RunExpected!void runPipeline(in PipelineRequest r)
{
    import cli : ExampleAction, FileSelection, Sanitizer, SpecialModes, TestCommand;
    import commands.check : referenceLinksCheck, runCheckAdHocSdl, runCheckCommitScope, runCheckCredits,
        runCheckDocsSidebar, runCheckGlossary, runCheckOpaqueRecipes, runCheckPinCache, runCheckSpecEvidence,
        vcsUrlsCheck;
    import commands.examples : exampleTimeout, markdownExamples, MarkdownExamples, standaloneExamples,
        StandaloneExamples;
    import commands.files : detectRepoRoot;
    import commands.test_ : runTestCommand, SlowSelection, slowTestSelection, specialModeArguments;
    import dub_deps : subPackageDirectories;
    import commands.toolchain : sanitizeAsanOptions, sanitizeCompilerFlags;
    import example_graph : addExamples, ExampleOutcome, ExamplePlan, machineFacts;
    import graph_driver : copyProfiles, LastRun, Planned, recordLastRun, runGraph, writeRunRecord, RunOptions, TestProfile;
    import one_node : checkOutcome, FileCheck, runOffScheduler;
    import sparkles.build_graph.variants : RequestProfile;
    import placements_run : loadPlacements;
    import sparkles.build_graph.actions : Action, ActionKind, TestLeg;
    import sparkles.build_graph.execute : RunReporting, RunStats;
    import sparkles.build_primitives.task.action : EnvEntry, InProcessAction, TaskAction;
    import sparkles.build_primitives.task.executor : TaskContext;
    import sparkles.build_primitives.task.model : CancelReason, Cancelled, EdgeCondition, EdgeReason, Failed,
        FailureReason, OutputStream, TaskEdge, TaskOutcome, taskId;
    import sparkles.ci_provider : CiLog, systemEnvironment;
    import sparkles.event_horizon.blocking_pool : BlockingPool;
    import sparkles.event_horizon.sched : Sched;
    import std.datetime.systime : Clock;
    import std.process : environment, thisProcessID;

    const root = detectRepoRoot();
    if (root is null)
        return failRun("ci pipeline: not inside the repository");
    const cache = sparklesCache();
    JobVerdict[] verdicts;
    bool anyFailed;
    void record(string job, RunExpected!void outcome)
    {
        const v = !outcome.hasError ? "passed" : outcome.error.skipped ? "skipped (" ~ outcome.error.message ~ ")"
            : "failed";
        anyFailed |= v == "failed";
        verdicts ~= JobVerdict(job, v);
    }
    void skip(string job, string why) { verdicts ~= JobVerdict(job, "skipped (" ~ why ~ ")"); }

    // The placement, if any, and the mode it runs.
    string mode = "all";
    bool serialLeg = true, parallelLeg = true, coverage = true;
    if (r.placement.length)
    {
        auto loaded = loadPlacements(root);
        const p = loaded.hasError ? null : loaded.value.find(r.placement);
        if (p is null)
            return failRun(loaded.hasError ? loaded.error : "ci/pipeline.json has no placement " ~ r.placement);
        mode = text(p.mode);
        serialLeg = p.serialLeg;
        parallelLeg = p.parallelLeg;
        coverage = p.coverage;
    }

    if (r.dryRun && mode != "all" && mode != "test")
        return failRun("ci pipeline --dry-run plans the build graph's run, which a " ~ mode ~ " placement has not", 2);

    string[] subPackages = subPackageDirectories(root).dup;
    if (r.from.length)
        subPackages = subPackages.filter!(d => r.from.canFind(d.baseName)).array;
    const names = subPackages.map!(d => d.baseName).array;
    import graph_driver : defaultCapacity;

    const capacity = r.jobs ? r.jobs : defaultCapacity(true); // TDM10: the graph runs budgeted

    // The build graph's run: tests, extracted-mode and slow legs, checks,
    // commit scope, examples and the determinism check, as one graph.
    if (mode == "all" || mode == "test")
    {
        import commands.toolchain : nominalTestThreads;

        // The leg claims the processors; the run clamps it to its capacity (BGA8).
        const parallelN = nominalTestThreads();
        TestLeg[] legs;
        if (serialLeg)
            legs ~= TestLeg(1, true, "serial");
        if (parallelLeg)
            legs ~= TestLeg(parallelN, true, "parallel");
        const special = mode == "all" ? specialModeArguments(root, subPackages) : null;

        RunOptions o;
        o.into = buildPath(cache, "runs", text("ci-pipeline-", Clock.currTime.toUnixTime, "-", thisProcessID));
        o.cache = cache;
        o.runnerCore = true;
        o.packages = names.dup;
        o.legs = legs;
        o.coverage = coverage;
        o.failFast = r.failFast;
        o.echo = true;
        o.jobs = r.jobs; // TDM10: zero sizes the run from the host and follows its CPUs
        o.reporting = RunReporting(interlaced: r.interlaced, timings: true, dryRun: r.dryRun,
            ci: CiLog.detect(&systemEnvironment));

        // Every check a CI job runs, each a node of the graph: a single
        // check one node, a check over many files its parts and its report
        // (CIC2). Their bodies and parts run on a blocking pool's workers,
        // off the scheduler's thread (CIC32).
        auto checks = new PipelineChecks;
        if (mode == "all")
        {
            checks.add("check-sidebar", () => runCheckDocsSidebar());
            checks.add("check-glossary", () => runCheckGlossary());
            checks.add("check-credits", () => runCheckCredits());
            checks.add("check-spec-evidence", () => runCheckSpecEvidence(false));
            checks.add("check-adhoc-sdl", () => runCheckAdHocSdl());
            checks.add("check-opaque-recipes", () => runCheckOpaqueRecipes());
            checks.add("check-pin-cache", () => runCheckPinCache());
            // A check whose files cannot even be listed is failed, never run.
            auto vcs = vcsUrlsCheck(FileSelection.init);
            if (vcs.hasError)
                checks.add("check-vcs-urls", () => failRun(vcs.error.message, vcs.error.exitCode));
            else
                checks.add(vcs.value);
            auto links = referenceLinksCheck(FileSelection.init);
            if (links.hasError)
                checks.add("check-reference-links", () => failRun(links.error.message, links.error.exitCode));
            else
                checks.add(links.value.check);
            // `ci check commit-scope` over the branch's commits.
            foreach (sha, message; branchMessages(root))
            {
                const file = buildPath(cache, "runs", text("commit-", sha, ".msg"));
                checks.add("commit-scope-" ~ sha, () {
                    import std.file : mkdirRecurse, rename, write;
                    import std.process : thisProcessID;

                    mkdirRecurse(buildPath(cache, "runs"));
                    // Renamed into place: another pipeline checking this
                    // commit reads the whole message.
                    write(text(file, ".", thisProcessID), message);
                    rename(text(file, ".", thisProcessID), file);
                    return runCheckCommitScope(file);
                });
            }
        }
        BlockingPool pool;
        bool pooled;
        if (checks.length && !r.dryRun)
        {
            import sparkles.base.hw_caps : hwParallelism;

            const cpus = hwParallelism();
            pooled = !BlockingPool.create(pool, cpus < 16 ? (cpus ? cpus : 1) : 16, 256).hasError;
        }
        scope (exit)
            if (pooled)
                cast(void) pool.shutdown();
        checks.pool = pooled ? &pool : null;
        checks.register(o.handlers);

        // The examples (M9): the standalone ones and the Markdown ones CI
        // verifies, each a single-file package of this graph, their runs
        // and reports its nodes.
        StandaloneExamples standalone;
        MarkdownExamples markdown;
        RunExpected!void standaloneUnplanned = ranOk(), markdownUnplanned = ranOk();
        ExamplePlan examples;
        if (mode == "all")
        {
            auto s = standaloneExamples(FileSelection.init, r.failFast);
            if (s.hasError)
                standaloneUnplanned = failRun(s.error.message, s.error.exitCode);
            else
                standalone = s.value;
            auto m = markdownExamples(ExampleAction.verify, FileSelection(["**.md"],
                ["libs/syntax/test/data/**", "libs/source-view/test/data/**"]), r.failFast, r.dryRun);
            if (m.hasError)
                markdownUnplanned = failRun(m.error.message, m.error.exitCode);
            else
                markdown = m.value;
            // A dry run plans the inline examples without writing them (CIC1).
            if (markdown)
                o.unwritten = markdown.unwritten;
            auto jobs = (standalone ? standalone.jobs : null) ~ (markdown ? markdown.jobs : null);
            if (jobs.length)
            {
                examples = new ExamplePlan(jobs, exampleTimeout(), root, environment.toAA, machineFacts());
                addExamples(o, examples);
            }
        }

        // The `@slow` tests (M8): a leg of each package's plain test binary,
        // selecting exactly them.
        SlowSelection slow;
        RunExpected!void slowUnplanned = ranOk();
        if (mode == "all")
        {
            auto s = slowTestSelection(root, r.from, null);
            if (s.hasError)
                slowUnplanned = failRun(s.error.message, s.error.exitCode);
            else
                slow = s.value;
        }

        // M12: the sanitized tests, LDC on Linux, in this graph: each test
        // root again with the sanitizer's flags its variants' `profileFlags`,
        // so every compile and link is keyed apart from the plain one's.
        const sanitized = mode == "all" && sanitizeHere();
        if (sanitized)
            o.profiles = [TestProfile(names.dup, RequestProfile([sanitizeCompilerFlags],
                [EnvEntry("ASAN_OPTIONS", sanitizeAsanOptions)], [TestLeg(parallelN, false, "sanitize")]))];

        // The tests planned, by job and by leg (`legGroup`): a job passes
        // when every one of its legs passed (`legsPassed`).
        string[][string][string] planned;
        // The actions the determinism check waits for and samples from (CIC13).
        bool[string] sampled;
        string[] slowUnfound; // packages with slow tests but no plain test to run them from
        string[] specialUnfound; // packages with extracted modes but no test to run them from
        o.adjustPlan = (ref Planned p) {
            // Each extracted-mode package's leg (§5.3), and each slow-test
            // package's (M8): clones of its test actions.
            specialUnfound = specialLegs(p, special, o.into, root, r.dryRun);
            slowUnfound = slowLegs(p, slow.packages, slow.arguments, parallelN);
            foreach (ref a; p.graph.actions)
                if (a.kind == ActionKind.test && a.id.text.startsWith("test:"))
                {
                    const job = jobOfTest(a.id.text);
                    planned[job][legGroup(a.id.text)] ~= a.id.text;
                }
            foreach (ref n; checks.nodes)
                p.graph.actions ~= Action(ActionKind.test, n.id, size_t.max, n.action, null, 1);
            p.graph.edges ~= checks.edges;
            if (examples !is null)
                examples.contribute(p);
            // CIC13: the determinism check, after every action it may sample.
            sampled = determinismCandidates(p);
            const determinism = taskId("check", "determinism").value;
            p.graph.actions ~= Action(ActionKind.test, determinism, size_t.max,
                TaskAction(InProcessAction("pipeline:determinism", null)), null,
                capacity < determinismJobs ? capacity : determinismJobs);
            foreach (ref a; p.graph.actions)
                if (a.id.text in sampled)
                    p.graph.edges ~= TaskEdge(a.id, determinism, EdgeCondition.onCompletion, EdgeReason.reduction);
        };

        // What the run did so far, which the determinism check reads.
        const(RunStats)* live;
        o.reporting.watchStats = (size_t part, const(RunStats)* stats) { live = stats; };
        LastRun lastRunOf(const string[string] keys)
        {
            string[string] kept;
            foreach (task, key; keys)
                if (task in sampled)
                    kept[task] = key;
            auto last = LastRun(names.dup, null, legs, coverage, false, kept);
            // The sanitized test roots, so the determinism check and `ci cache
            // explain` re-plan the actions this run ran (M12).
            last.profiles = copyProfiles(o.profiles);
            return last;
        }
        // CIC13: the record of this run's actions so far, which `ci cache
        // verify --rerun` re-plans, re-executing the sample drawn from them
        // by `HEAD` in a process of its own, with weight to match the node's.
        const head = (() {
            import sparkles.build_primitives.git_env : runGitStdout;
            import std.string : strip;

            const got = runGitStdout(["rev-parse", "HEAD"], root);
            return got.status == 0 ? got.output.strip.idup : null;
        })();
        o.handlers["pipeline:determinism"] = (ref TaskContext!Sched ctx, const ref InProcessAction a) {
            import sparkles.build_graph.execute : determinismSample;

            const last = lastRunOf(live is null ? null : live.resultKeys);
            // A record of this run's own: another run may replace the cache's
            // last one before the check reads it.
            writeRunRecord(buildPath(o.into, "determinism.json"), last);
            const sample = determinismSample(last.resultKeys, head, r.determinismSample);
            // Nothing checked is no pass: a run whose builds published no key.
            if (!sample.length)
            {
                ctx.output(OutputStream.stderr, "the run has no action the determinism check may sample");
                return TaskOutcome(Failed(FailureReason.contract));
            }
            return runDeterminismCheck(ctx, root, sample, capacity < determinismJobs ? capacity : determinismJobs,
                buildPath(o.into, "determinism.json"), buildPath(o.into, "determinism.suspects"));
        };

        o.suspects = buildPath(o.into, "determinism.suspects");
        auto g = runGraph(root, null, o);
        // An example the graph refuses fails the plan of all of them (CIC27):
        // the rest runs again without them, and the examples fail saying why.
        string examplesRefused;
        if (g.error.length && examples !is null && !r.dryRun)
        {
            warning(i"ci pipeline: the plan with the examples failed; planning again without them: $(g.error)");
            examplesRefused = g.error;
            examples = null;
            o.singleFiles = null;
            o.keyedHandlers = o.keyedHandlers.filter!(h => h != "example:run").array;
            planned = null;
            o.into ~= "-without-examples";
            o.suspects = buildPath(o.into, "determinism.suspects");
            g = runGraph(root, null, o);
        }
        if (g.error.length)
            return failRun("ci pipeline: " ~ g.error);
        // A dry run prints the plan and runs nothing more (CIC1); a plan
        // that fails fails it.
        // What could not even be gathered to plan fails it too.
        if (r.dryRun)
            foreach (unplanned; [standaloneUnplanned, markdownUnplanned, slowUnplanned])
                if (unplanned.hasError)
                    return failRun("ci pipeline --dry-run: " ~ unplanned.error.message, 1);
        if (r.dryRun)
            return g.exitCode ? failRun("ci pipeline --dry-run: the plan failed", g.exitCode) : ranOk();
        anyFailed |= g.exitCode != 0;
        // BGS9: the differing results this run's own leases kept from the check.
        foreach (key; g.stats.suspects)
            warning(i"ci pipeline: the differing result $(key) is removed");
        foreach (key; g.stats.suspectsKept)
            warning(i"ci pipeline: the differing result $(key) is NOT removed: a live lease holds it");
        bool passed(string job) => legsPassed(planned.get(job, null), g.stats.outcomes);
        verdicts ~= JobVerdict("test", passed("test") ? "passed" : "failed");
        if (sanitized)
            verdicts ~= JobVerdict("sanitize", passed("sanitize") ? "passed" : "failed");
        if (mode == "all")
        {
            verdicts ~= JobVerdict("extracted-tests", !special.length ? "skipped (no package uses @betterC or @wasm)"
                : passed("extracted-tests") && !specialUnfound.length ? "passed" : "failed");
            // A slow-test package with no plain test to run its leg from
            // did not run them, which is no pass.
            foreach (pkg; slowUnfound)
                warning(i"ci pipeline: $(pkg) has @slow tests, but no test of its own to run them from");
            if (slowUnplanned.hasError)
                record("slow-tests", slowUnplanned);
            else
                verdicts ~= JobVerdict("slow-tests", !slow.any ? "skipped (no @slow test in the selected packages)"
                    : passed("slow-tests") && !slowUnfound.length ? "passed" : "failed");
            foreach (name; checks.verdicts.keys.sort)
                verdicts ~= JobVerdict(name, checks.verdicts[name]);
            // Each example's outcome, presented as its command presents it.
            const outcomes = examples !is null ? examples.outcomes(g) : null;
            const n = standalone ? standalone.jobs.length : 0;
            record("examples standalone", standaloneUnplanned.hasError ? standaloneUnplanned
                : standalone.finish(outcomes.length ? outcomes[0 .. n] : null, examplesRefused));
            record("examples verify", markdownUnplanned.hasError ? markdownUnplanned
                : markdown.finish(outcomes.length ? outcomes[n .. $] : null, examplesRefused));
        }
        // The run's record, so `ci cache explain` and `ci cache verify
        // --rerun` re-plan what it ran.
        recordLastRun(cache, lastRunOf(g.stats.resultKeys));
        verdicts ~= JobVerdict("determinism-check", g.stats.outcomes.get("check:determinism", OutcomeKind.failed)
            == OutcomeKind.succeeded ? "passed" : "failed");
    }
    else
        skip("test", "placement " ~ r.placement);

    // The sanitized tests ran in the graph above with everything else; a
    // sanitize placement runs them alone, as `ci test --sanitize` does.
    if (mode == "sanitize" && sanitizeHere())
        record("sanitize", runTestCommand(TestCommand(sanitize: Sanitizer.address, failFast: r.failFast,
            from: r.from.dup, placement: r.placement, shard: r.shard, historyTip: r.historyTip,
            interlaced: r.interlaced)));
    else if (mode == "sanitize")
        // The placement asked for them: no run of them is no pass.
        record("sanitize", failRun("AddressSanitizer runs with LDC on Linux"));
    else if (mode == "all" && !sanitizeHere())
        skip("sanitize", "AddressSanitizer runs with LDC on Linux");
    if (mode == "extracted")
        record("extracted-tests", runTestCommand(TestCommand(specialModes: SpecialModes.all,
            failFast: r.failFast, placement: r.placement)));

    if (mode == "all" && r.nixBuilds && !r.dryRun)
    {
        import pipeline_build : runLocalNixBuilds;

        record("nix-build", runLocalNixBuilds(root, r.historyRemote));
    }
    else if (mode == "all")
        skip("nix-build", "this system's Nix outputs the caches lack: pass --nix-builds (P16)");

    // What the pipeline does not run here, and why.
    foreach (job, why; [
        "platform": "other host systems: macOS, Windows and aarch64 run their placements there",
        "nix-build-android": "Android's Nix builds: the Nix backend",
        "static-apps": "static application builds: the Nix backend",
        "shader-reproducibility": "shader builds on two systems: the Nix backend",
        "wasm-reproducibility": "the WebAssembly modules built on three hosts: the Nix backend",
        "docs": "the documentation site's build: Node and VitePress",
        "cloud-env": "a cloud environment's preparation",
        "text-conformance": "the WebAssembly text conformance: the Nix backend",
        "nix-wasm": "the Nix evaluator's WebAssembly modules: the Nix backend",
        "freebsd": "FreeBSD: another host system",
        "sync": "base.sync's model checks: their own job",
        "rhi": "sparkles:rhi under ThreadSanitizer and optimized: its own job",
        "pin-plan": "the binary cache's pin set: CI's planning job",
        "pin-build": "the binary cache's pin builds: the Nix backend",
        "pin-cache": "pushing the pin set: CI's credentials",
        "lint": "pre-commit hooks: `prek run --all-files`",
    ])
        skip(job, why);

    // Every job `ci.yml` runs is named (M12's gate): the checks under their
    // jobs' names, and what this run left out for its placement.
    foreach (ref v; verdicts)
        if (v.job == "check-spec-evidence")
            verdicts ~= JobVerdict("spec-evidence", v.verdict);
    static immutable ciJobs = ["placements", "test", "platform", "slow-tests-list", "slow-tests",
        "extracted-tests", "sanitize", "nix-build", "shader-reproducibility", "wasm-reproducibility",
        "nix-build-android", "static-apps",
        "lint", "docs", "cloud-env", "text-conformance", "nix-wasm", "sync", "rhi", "freebsd",
        "spec-evidence", "pin-plan", "pin-build", "pin-cache", "ci"];
    foreach (job; ciJobs)
        if (!verdicts.any!(v => v.job == job))
            skip(job, job == "placements" ? "CI's planning job: the pipeline reads ci/pipeline.json itself"
                : job == "ci" ? "the jobs' aggregate: this report"
                : job == "slow-tests-list" ? "the slow tests' matrix: slow-tests runs them"
                : "placement " ~ r.placement);

    // CIC33: a job the report says failed fails the pipeline, whatever its
    // graph's exit status.
    anyFailed |= verdicts.any!(v => v.verdict == "failed");
    writeln();
    verdicts.sort!((a, b) => a.job < b.job);
    foreach (v; verdicts)
        writeln(v.job, ": ", v.verdict);
    return anyFailed ? failRun("ci pipeline: a job failed") : ranOk();
}

/// The weighted units the determinism check's node claims, and the run it
/// starts admits at once (CIC13): it re-executes its sample beside the
/// tests, within the pipeline's capacity.
enum uint determinismJobs = 4;

/**
The checks of `ci pipeline`'s graph (CIC2, CIC32): each single check one
node (`pipeline:check`), each check over many files its parts
(`pipeline:part`) and its report (`pipeline:report`) after them. The bodies
and the parts run on `pool`'s workers, off the scheduler's thread; a report
runs on it, once its parts ended. A check's verdict is `failed` until its
node ends otherwise: a check fail-fast cancels, or one that throws, is no
pass (CIC33).
*/
final class PipelineChecks
{
    import one_node : FileCheck;
    import sparkles.build_primitives.task.action : InProcessAction, TaskAction;
    import sparkles.build_primitives.task.model : TaskEdge, TaskId;
    import sparkles.build_primitives.task.process : InProcessHandler;
    import sparkles.event_horizon.blocking_pool : BlockingPool;

    private RunExpected!void delegate()[string] bodies;
    private FileCheck[string] fileChecks;
    string[string] verdicts;  /// by check: `passed`, `failed` or `skipped`
    BlockingPool* pool;       /// the bodies' and parts' workers; null runs them on the scheduler's thread

    /// Adds the single check `name`, which `body` runs.
    void add(string name, RunExpected!void delegate() body)
    {
        bodies[name] = body;
        verdicts[name] = "failed";
    }

    /// Adds the check over many files `check`, under its name.
    void add(FileCheck check)
    {
        fileChecks[check.name] = check;
        verdicts[check.name] = "failed";
    }

    /// How many checks it holds.
    size_t length() const => bodies.length + fileChecks.length;

    /// A node of the checks: its id and its action.
    static struct Node
    {
        TaskId id;         ///
        TaskAction action; ///
    }

    /// Every check's nodes, by name: `check:<name>`, and a check over many
    /// files' parts, `check:<name>:<n>`, before it.
    Node[] nodes() const
    {
        import std.algorithm.sorting : sort;
        import sparkles.build_primitives.task.model : taskId;

        Node[] all;
        foreach (name; bodies.keys.sort)
            all ~= Node(taskId("check", name).value, TaskAction(InProcessAction("pipeline:check", [name])));
        foreach (name; fileChecks.keys.sort)
        {
            all ~= Node(taskId("check", name).value, TaskAction(InProcessAction("pipeline:report", [name])));
            foreach (k, _; fileChecks[name].ranges())
                all ~= Node(taskId("check", name, text(k + 1)).value,
                    TaskAction(InProcessAction("pipeline:part", [name, text(k)])));
        }
        return all;
    }

    /// Each part's edge to its report, which runs once every part ended.
    TaskEdge[] edges() const
    {
        import std.algorithm.sorting : sort;
        import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, taskId;

        TaskEdge[] all;
        foreach (name; fileChecks.keys.sort)
            foreach (k, _; fileChecks[name].ranges())
                all ~= TaskEdge(taskId("check", name, text(k + 1)).value, taskId("check", name).value,
                    EdgeCondition.onCompletion, EdgeReason.reduction);
        return all;
    }

    /// Registers the nodes' handlers in `handlers`.
    void register(ref InProcessHandler[string] handlers)
    {
        handlers["pipeline:check"] = &check;
        handlers["pipeline:part"] = &part;
        handlers["pipeline:report"] = &report;
    }

    // A failure's message, which a standalone check prints as its error,
    // as its task's output.
    private static void sayFailure(ref TaskContext!Sched ctx, const RunExpected!void r)
    {
        import sparkles.build_primitives.task.model : OutputStream;

        if (r.hasError && !r.error.skipped && r.error.message.length)
            ctx.output(OutputStream.stderr, r.error.message);
    }

    private static string verdictOf(const RunExpected!void r)
        => !r.hasError ? "passed" : r.error.skipped ? "skipped" : "failed";

    // `pipeline:check`: the body, off the scheduler's thread.
    private TaskOutcome check(ref TaskContext!Sched ctx, const ref InProcessAction a)
    {
        import one_node : checkOutcome, runOffScheduler;
        import sparkles.build_primitives.task.model : CancelReason, Cancelled, Failed, FailureReason;

        const name = a.arguments[0];
        const ran = runOffScheduler(ctx, pool, bodies[name]);
        if (ran.cancelled)
            return TaskOutcome(Cancelled(CancelReason.interrupted));
        // What a body throws, an `Error` included, fails its task (TDM22).
        if (ran.thrown.length)
        {
            ctx.notice(ran.thrown);
            return TaskOutcome(Failed(FailureReason.contract));
        }
        verdicts[name] = verdictOf(ran.result);
        sayFailure(ctx, ran.result);
        return checkOutcome(ran.result);
    }

    // `pipeline:part`: a part's items, off the scheduler's thread.
    private TaskOutcome part(ref TaskContext!Sched ctx, const ref InProcessAction a)
    {
        import one_node : partNodeOutcome, runOffScheduler;
        import std.conv : to;

        auto c = fileChecks[a.arguments[0]];
        const k = a.arguments[1].to!size_t;
        const ran = runOffScheduler(ctx, pool, () { c.runPart(k); return ranOk(); });
        return partNodeOutcome(ctx, c, k, ran.cancelled);
    }

    // `pipeline:report`: on the scheduler's thread, once every part ended;
    // it prints what the parts found, in the items' order.
    private TaskOutcome report(ref TaskContext!Sched ctx, const ref InProcessAction a)
    {
        import one_node : checkOutcome;

        const name = a.arguments[0];
        auto c = fileChecks[name];
        cast(void) c.runReport();
        const result = c.result(0);
        sayFailure(ctx, result);
        verdicts[name] = verdictOf(result);
        return checkOutcome(result);
    }
}

/**
The checks' nodes in a graph beside a process, on the task-DAG executor:
a body that blocks runs while the process ends (CIC32); a failed check, one
that throws an `Error` and a part's `Error` fail their verdicts, the
`Error`s with a notice (TDM22); and a check over many files passes once
its report has run.
*/
@("pipeline.PipelineChecks.offTheSchedulerWithExactVerdicts")
@system unittest
{
    import core.thread : Thread;
    import core.atomic : atomicLoad, atomicStore;
    import core.time : MonoTime, msecs, seconds;
    import one_node : FileCheck;
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.model : kindOf, PresentationKey, ResourceClaim, TaskFinished, TaskKind,
        TaskNode, TaskNotice, taskId;
    import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
        ProcessDriverOptions;
    import sparkles.event_horizon.blocking_pool : BlockingPool;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;

    auto checks = new PipelineChecks;
    shared bool processEnded;
    checks.add("blocking", () {
        // Passes only when the process beside it ends while it still blocks.
        const until = MonoTime.currTime + 60.seconds;
        while (!atomicLoad(processEnded) && MonoTime.currTime < until)
            Thread.sleep(5.msecs);
        return atomicLoad(processEnded) ? ranOk() : failRun("the process was held up");
    });
    checks.add("failing", () => failRun("a finding"));
    checks.add("throwing", () {
        throw new Exception("a finding, thrown");
        return ranOk();
    });
    bool broken = true;
    checks.add("broken", () {
        assert(!broken, "an invariant");
        return ranOk();
    });
    checks.add(new FileCheck("files", TaskKind.scan, ["a.md", "b.md", "c.md"], (size_t n) => ranOk(),
        () => ranOk()));
    checks.add(new FileCheck("broken-files", TaskKind.scan, ["a.md", "b.md"], (size_t n) {
        if (n == 1)
            throw new Error("b.md broke");
        return ranOk();
    }, () => ranOk()));
    BlockingPool pool;
    assert(!BlockingPool.create(pool, 4).hasError);
    scope (exit)
        cast(void) pool.shutdown();
    checks.pool = &pool;

    TaskGraphBuilder builder;
    foreach (ref n; checks.nodes)
        builder.add(TaskNode(id: n.id, kind: TaskKind.test, label: n.id.text,
            order: PresentationKey(0, n.id.text, 0, 0),
            resources: ResourceClaim(jobsWeight: 1), action: n.action));
    foreach (e; checks.edges)
        builder.add(e);
    const process = taskId("test", "process").value;
    builder.add(TaskNode(id: process, kind: TaskKind.test, label: "process", order: PresentationKey(0, "process", 0, 0),
        resources: ResourceClaim(jobsWeight: 1), action: TaskAction(ProcessAction(argv: ["sh", "-c", "sleep 0.1"]))));
    auto graph = builder.build().value;
    Sched s;
    if (Sched.create(s, SchedOptions(stackSize: 256 * 1024), LoopConfig()).hasError)
    {
        import sparkles.test_runner.skip : skipTest;

        skipTest("no Event Horizon backend here");
    }
    auto driver = ProcessDriver(ProcessDriverOptions.init, graph.nodes.length);
    import sparkles.build_primitives.task.process : InProcessHandler;

    InProcessHandler[string] handlers;
    checks.register(handlers);
    foreach (name, h; handlers)
        driver.register(name, h);
    auto sink = new EventChannel;
    MonotonicClock clock;
    string[] notices;
    auto ran = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                for (auto e = sink.take(s); !e.hasError; e = sink.take(s))
                    e.value.payload.match!((ref const TaskFinished f) {
                        if (graph[f.task].id == process && kindOf(f.outcome) == OutcomeKind.succeeded)
                            atomicStore(processEnded, true);
                    }, (ref const TaskNotice _) { notices ~= e.value.text; }, (ref const _) {});
            });
            cast(void) runGraph(s, clock, graph, driver, *sink, ExecutorOptions(capacity: 16));
            sink.close();
        })(s);
    });
    assert(!ran.hasError);
    assert(checks.verdicts == ["blocking": "passed", "failing": "failed", "throwing": "failed", "broken": "failed",
        "files": "passed", "broken-files": "failed"], text(checks.verdicts));
    assert(notices.length == 2 && notices.any!(n => n.canFind("an invariant"))
        && notices.any!(n => n.canFind("b.md broke")), text(notices));
}


/// Each commit of the branch since its merge-base with `origin/main`, by
/// short id: its message.
string[string] branchMessages(string root)
{
    import sparkles.build_primitives.git_env : runGitStdout;
    import std.string : strip;

    string[string] messages;
    const base = runGitStdout(["merge-base", "HEAD", "origin/main"], root);
    if (base.status != 0)
        return messages;
    const shas = runGitStdout(["rev-list", "--abbrev-commit", base.output.strip ~ "..HEAD"], root);
    if (shas.status != 0)
        return messages;
    foreach (sha; shas.output.split("\n"))
        if (sha.strip.length)
        {
            const message = runGitStdout(["log", "-1", "--format=%B", sha.strip], root);
            if (message.status == 0)
                messages[sha.strip.idup] = message.output.idup;
        }
    return messages;
}

// ── The pipeline's graph: its cloned legs, its verdicts, its determinism check ──

import sparkles.build_primitives.task.model : OutcomeKind;

/// The `ci.yml` job a test action of the pipeline's graph belongs to, by its
/// id's last segment: its leg.
string jobOfTest(string id) @safe pure nothrow
    => id.endsWith(":sanitize") ? "sanitize" : id.endsWith(":special") ? "extracted-tests"
        : id.endsWith(":slow") ? "slow-tests" : "test";

/**
A test action's leg: its id without its variant
(`test:<package>:<target>:<compiler>:<leg>`), so a coverage attempt and its
plain fallback (CIC7) are one leg.
*/
string legGroup(string id) @safe pure
{
    const parts = id.split(":");
    return parts.length < 6 ? id : (parts[0 .. 4] ~ parts[5 .. $]).join(":");
}

///
@("pipeline.legGroup.attemptAndFallback")
@safe pure unittest
{
    assert(legGroup("test:sparkles.base:test-root:ldc:2c18e92e9329:parallel")
        == legGroup("test:sparkles.base:test-root:ldc:5e790905a8d5:parallel"));
    assert(legGroup("test:sparkles.base:test-root:ldc:2c18e92e9329:parallel")
        != legGroup("test:sparkles.base:test-root:ldc:2c18e92e9329:serial"));
    assert(jobOfTest("test:sparkles.base:test-root:ldc:2c18e92e9329:special") == "extracted-tests");
    assert(jobOfTest("test:sparkles.base:test-root:ldc:2c18e92e9329:serial") == "test");
}

/**
Whether every one of a job's `legs` passed, each leg holding its planned
tests (a coverage attempt and its plain fallback, CIC7): one of them
succeeded, or ended degraded, by `outcomes`. A leg none of whose tests
passed did not, though none failed: blocked by its build, cancelled, or
skipped. A job with no leg planned did not pass.
*/
bool legsPassed(const string[][string] legs, const OutcomeKind[string] outcomes) @safe pure
{
    import std.algorithm.searching : all;

    bool passed(string id)
    {
        const o = id in outcomes;
        return o !is null && (*o == OutcomeKind.succeeded || *o == OutcomeKind.degraded);
    }
    return legs.length && legs.byValue.all!(tests => tests.any!passed);
}

///
@("pipeline.legsPassed.blockedIsNoPass")
@safe pure unittest
{
    enum cov = "test:sparkles.base:test-root:ldc:c0:parallel", plain = "test:sparkles.base:test-root:ldc:p0:parallel";
    const legs = [legGroup(cov): [cov, plain]];
    // The coverage attempt passed; its fallback was not needed.
    assert(legsPassed(legs, [cov: OutcomeKind.succeeded, plain: OutcomeKind.blocked]));
    // The coverage build failed; the fallback passed (CIC7).
    assert(legsPassed(legs, [cov: OutcomeKind.blocked, plain: OutcomeKind.succeeded]));
    // A failed build blocked both: no test failed, and none passed.
    assert(!legsPassed(legs, [cov: OutcomeKind.blocked, plain: OutcomeKind.blocked]));
    assert(!legsPassed(legs, [cov: OutcomeKind.cancelled]));
    assert(!legsPassed(legs, null), "a test that never ended is no pass");
    assert(!legsPassed(null, null), "no leg planned is no pass");
    // Every leg, not some: one passed, one blocked.
    enum serial = "test:sparkles.base:test-root:ldc:c0:serial";
    assert(!legsPassed([legGroup(cov): [cov], legGroup(serial): [serial]],
        [cov: OutcomeKind.succeeded, serial: OutcomeKind.blocked]));
    assert(legsPassed(legs, [cov: OutcomeKind.degraded]));
}

// The argument list `argv` of a test leg, less what a clone of it replaces:
// `--skip-slow`, its `-t N`, and its coverage options.
private string[] cloneArguments(const string[] argv) @safe pure
{
    string[] kept;
    foreach (i, x; argv)
        if (x != "--skip-slow" && x != "-t" && (i == 0 || argv[i - 1] != "-t") && !x.startsWith("--DRT-covopt="))
            kept ~= x;
    return kept;
}

// Whether the test action `a` runs a coverage build's binary (CIC7).
private bool runsCoverage(ref const Action a)
{
    import sparkles.build_primitives.task.action : ProcessAction;

    return a.action.match!((ref const ProcessAction pa) => pa.argv.any!(x => x.startsWith("--DRT-covopt=")),
        (ref const _) => false);
}

// The test actions of package `pkg` in `p`, the plain legs the placement
// runs (no sanitized one, no clone), by index.
private size_t[] plainLegsOf(ref const Planned p, string pkg)
{
    import sparkles.build_graph.actions : ActionKind;

    size_t[] found;
    foreach (i, ref a; p.graph.actions)
        if (a.kind == ActionKind.test && a.id.text.startsWith("test:sparkles." ~ pkg ~ ":")
            && jobOfTest(a.id.text) == "test")
            found ~= i;
    return found;
}

// A clone of the test action `a` of `p` as the leg `leg`, with `arguments`
// in place of what `cloneArguments` drops, and `a`'s incoming edges but its
// fallback's (`onFailure`).
private void addClone(ref Planned p, size_t at, string leg, const string[] arguments,
    uint weight)
{
    import sparkles.build_primitives.task.action : ProcessAction, TaskAction;
    import sparkles.build_primitives.task.model : EdgeCondition, TaskEdge, taskId;

    auto a = p.graph.actions[at];
    const id = taskId(a.id.text.split(":")[0 .. 5] ~ leg).value;
    auto clone = a;
    clone.id = id;
    clone.weight = weight;
    clone.outputs = null;
    clone.action = a.action.match!(
        // Everything but its arguments is the leg's: its time limit, too.
        (ref const ProcessAction pa) => TaskAction(ProcessAction(argv: cloneArguments(pa.argv) ~ arguments,
            envDelta: pa.envDelta.dup, cwd: pa.cwd, stdin: pa.stdin, timeout: pa.timeout, sandbox: pa.sandbox,
            completeEnvironment: pa.completeEnvironment)),
        (ref const _) => clone.action);
    TaskEdge[] edges;
    foreach (ref e; p.graph.edges)
        if (e.dependent == a.id && e.condition != EdgeCondition.onFailure)
            edges ~= TaskEdge(e.prerequisite, id, e.condition, e.reason);
    p.graph.actions ~= clone;
    p.graph.edges ~= edges;
}

/**
Each extracted-mode package's leg (§5.3) in `p`: for each variant of the
package's tests, a clone of one of them given the modes' `flags` and one
thread, so the plain variant's runs when the coverage attempt's build
fails, as its tests do (CIC7). A coverage binary's listings go to a
directory of the clone's own beneath `into`, made unless `dryRun`, never
the worktree it runs in. Returns the packages with no test to clone.
*/
string[] specialLegs(ref Planned p, const string[][string] special, string into, string root,
    bool dryRun)
{
    import std.file : mkdirRecurse;

    string[] unfound;
    foreach (pkg; special.keys.sort)
    {
        const flags = special[pkg];
        if (!plainLegsOf(p, pkg).length)
            unfound ~= pkg;
        bool[string] variants;
        foreach (i; plainLegsOf(p, pkg))
        {
            const parts = p.graph.actions[i].id.text.split(":");
            if (parts[4] in variants)
                continue;
            variants[parts[4]] = true;
            string[] coverage;
            if (runsCoverage(p.graph.actions[i]))
            {
                const listings = buildPath(into, "coverage", (parts[1 .. 5] ~ "special").join("-"));
                if (!dryRun)
                    mkdirRecurse(listings);
                coverage = ["--DRT-covopt=dstpath:" ~ listings ~ " srcpath:" ~ root];
            }
            addClone(p, i, "special", coverage ~ flags ~ ["-t", "1"], 1);
        }
    }
    return unfound;
}

/**
Each slow-test package's leg (M8) in `p`: a clone of its plain test binary's
parallel leg, given its slow tests' runner `arguments` and `threads`
threads. The plain build is the fallback of a coverage attempt (CIC7),
built only when the attempt's fails; so for such a package its plain tests
become the fallback instead, behind the attempt's link, and its plain build
runs whatever the attempt does. Returns the packages with no plain test to
clone.
*/
string[] slowLegs(ref Planned p, const string[] packages,
    const string[][string] arguments, uint threads)
{
    import sparkles.build_primitives.task.model : EdgeCondition, TaskEdge;

    string[] unfound;
    foreach (pkg; packages)
    {
        size_t source = size_t.max;
        size_t[] plain;
        foreach (i; plainLegsOf(p, pkg))
            if (!runsCoverage(p.graph.actions[i]))
            {
                plain ~= i;
                if (source == size_t.max || p.graph.actions[i].id.text.endsWith(":parallel"))
                    source = i;
            }
        if (source == size_t.max)
        {
            unfound ~= pkg;
            continue;
        }
        // The plain variant's extracted-mode clone, too: every test of it.
        const parts = p.graph.actions[source].id.text.split(":");
        const prefix = (parts[0 .. 5]).join(":") ~ ":";
        foreach (i, ref a; p.graph.actions)
            if (a.id.text.startsWith(prefix) && jobOfTest(a.id.text) == "extracted-tests")
                plain ~= i;
        const compile = "compile:" ~ parts[1 .. 5].join(":");
        TaskEdge[] edges;
        foreach (ref e; p.graph.edges)
        {
            if (e.dependent.text != compile || e.condition != EdgeCondition.onFailure)
            {
                edges ~= e;
                continue;
            }
            foreach (i; plain)
                edges ~= TaskEdge(e.prerequisite, p.graph.actions[i].id, e.condition, e.reason);
        }
        p.graph.edges = edges;
        addClone(p, source, "slow", arguments.get("sparkles:" ~ pkg, null) ~ ["-t", text(threads)],
            p.graph.actions[source].weight);
    }
    return unfound;
}

/**
The actions CIC13's determinism check waits for and samples from: the
cacheable ones (compiles, archives, links, generators) the plain and
sanitized tests need whatever a coverage attempt does, which a re-plan of
the run's record (`ci cache verify --rerun`) needs too. A coverage
fallback's chain, the actions only a clone of a test leg needs (the
extracted modes, the slow tests) and the examples' are not among them: the
re-plan would leave them unneeded, or hold none.
*/
bool[string] determinismCandidates(ref const Planned p)
{
    import sparkles.build_graph.actions : ActionKind;
    import sparkles.build_primitives.task.model : EdgeCondition;

    // What a fallback edge gates, and everything after it.
    bool[string] gated;
    string[][string] after, before;
    foreach (ref e; p.graph.edges)
    {
        after[e.prerequisite.text] ~= e.dependent.text;
        before[e.dependent.text] ~= e.prerequisite.text;
        if (e.condition == EdgeCondition.onFailure)
            gated[e.dependent.text] = true;
    }
    string[] stack = gated.keys;
    while (stack.length)
    {
        const id = stack[$ - 1];
        stack = stack[0 .. $ - 1];
        foreach (next; after.get(id, null))
            if (next !in gated)
            {
                gated[next] = true;
                stack ~= next;
            }
    }
    // Backward from the tests no fallback gates.
    bool[string] needed;
    foreach (ref a; p.graph.actions)
        if (a.kind == ActionKind.test && a.id.text.startsWith("test:") && a.id.text !in gated
            && ["test", "sanitize"].canFind(jobOfTest(a.id.text)))
        {
            needed[a.id.text] = true;
            stack ~= a.id.text;
        }
    while (stack.length)
    {
        const id = stack[$ - 1];
        stack = stack[0 .. $ - 1];
        foreach (prior; before.get(id, null))
            if (prior !in gated && prior !in needed)
            {
                needed[prior] = true;
                stack ~= prior;
            }
    }
    bool[string] candidates;
    foreach (id, _; needed)
        if (["compile:", "archive:", "link:", "generate:"].any!(k => id.startsWith(k)))
            candidates[id] = true;
    return candidates;
}

version (unittest)
{
    // A plan of one package `pkg`'s coverage attempt and its plain fallback,
    // each a generator, a compile, a link and two test legs, over a library
    // of its own per variant; the fallback behind the attempt's link.
    private Planned attemptAndFallback(string pkg)
    {
        import graph_driver : Planned;
        import sparkles.build_graph.actions : Action, ActionKind;
        import sparkles.build_primitives.task.action : ProcessAction, TaskAction;
        import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, TaskEdge, taskId;

        Planned p;
        auto id(string kind, string target, string variant, string leg = null)
            => taskId([kind, "sparkles." ~ pkg, target, "ldc", variant] ~ (leg.length ? [leg] : null)).value;
        foreach (variant; ["c0", "p0"])
        {
            const cov = variant == "c0";
            foreach (kind; ["generate", "compile", "link"])
                p.graph.actions ~= Action(kind == "generate" ? ActionKind.generate : kind == "compile"
                    ? ActionKind.compile : ActionKind.link, id(kind, "test-root", variant), 0,
                    TaskAction(ProcessAction(argv: [kind])), null, 1);
            p.graph.actions ~= Action(ActionKind.compile, id("compile", "library", variant ~ "l"), 0,
                TaskAction(ProcessAction(argv: ["compile"])), null, 1);
            foreach (leg; ["serial", "parallel"])
            {
                p.graph.actions ~= Action(ActionKind.test, id("test", "test-root", variant, leg), 0,
                    TaskAction(ProcessAction(argv: ["bin"] ~ (cov ? ["--DRT-covopt=dstpath:x srcpath:y"] : null)
                    ~ ["--skip-slow", "-t", leg == "serial" ? "1" : "8"], cwd: "/w", timeout: 20.minutes,
                    completeEnvironment: true)), null, leg == "serial" ? 1 : 8);
                p.graph.edges ~= TaskEdge(id("link", "test-root", variant), id("test", "test-root", variant, leg),
                    EdgeCondition.onSuccess, EdgeReason.packageDependency);
            }
            p.graph.edges ~= TaskEdge(id("generate", "test-root", variant), id("compile", "test-root", variant),
                EdgeCondition.onSuccess, EdgeReason.packageDependency);
            p.graph.edges ~= TaskEdge(id("compile", "test-root", variant), id("link", "test-root", variant),
                EdgeCondition.onSuccess, EdgeReason.packageDependency);
            p.graph.edges ~= TaskEdge(id("compile", "library", variant ~ "l"), id("link", "test-root", variant),
                EdgeCondition.onSuccess, EdgeReason.packageDependency);
        }
        p.graph.edges ~= TaskEdge(id("link", "test-root", "c0"), id("compile", "test-root", "p0"),
            EdgeCondition.onFailure, EdgeReason.coverageFallback);
        return p;
    }
}

/// The determinism check samples what the tests need whatever a coverage
/// attempt does: the attempt's chain, never its fallback's.
@("pipeline.determinismCandidates.notTheFallback")
@system unittest
{
    auto p = attemptAndFallback("base");
    const c = determinismCandidates(p);
    assert(c.length == 4 && "compile:sparkles.base:test-root:ldc:c0" in c && "link:sparkles.base:test-root:ldc:c0" in c
        && "generate:sparkles.base:test-root:ldc:c0" in c && "compile:sparkles.base:library:ldc:c0l" in c,
        text(c.keys));
}

/// A slow-test package's leg runs its plain binary, which a coverage
/// attempt's success no longer leaves unbuilt: its plain tests become the
/// fallback in its place, and the slow leg, needing neither, waits for the
/// plain link alone. The determinism check still samples neither the plain
/// chain nor the slow leg's.
@("pipeline.slowLegs.thePlainBinaryAlways")
@system unittest
{
    import sparkles.build_primitives.task.action : ProcessAction;
    import sparkles.build_primitives.task.model : EdgeCondition;

    auto p = attemptAndFallback("font-oracle");
    const unfound = slowLegs(p, ["font-oracle", "absent"], ["sparkles:font-oracle": ["--only-slow", "-i", "x"]], 4);
    assert(unfound == ["absent"], text(unfound));
    enum slow = "test:sparkles.font-oracle:test-root:ldc:p0:slow";
    const at = p.graph.actions.countUntil!(a => a.id.text == slow);
    assert(at >= 0);
    assert(p.graph.actions[at].action.match!((ref const ProcessAction pa) => pa.argv,
        (ref const _) => null) == ["bin", "--only-slow", "-i", "x", "-t", "4"]);
    assert(p.graph.actions[at].weight == 8, "the parallel leg's weight");
    assert(p.graph.actions[at].action.match!(
        (ref const ProcessAction pa) => pa.timeout == 20.minutes && pa.cwd == "/w" && pa.completeEnvironment,
        (ref const _) => false), "everything but the arguments is the leg's, its time limit too");
    string[] into(string id) => p.graph.edges.filter!(e => e.dependent.text == id)
        .map!(e => text(e.prerequisite.text, " ", e.condition)).array.sort.release;
    assert(into(slow) == ["link:sparkles.font-oracle:test-root:ldc:p0 onSuccess"], text(into(slow)));
    assert(into("compile:sparkles.font-oracle:test-root:ldc:p0") == [
        "generate:sparkles.font-oracle:test-root:ldc:p0 onSuccess"], "no longer a fallback");
    assert(into("test:sparkles.font-oracle:test-root:ldc:p0:parallel") == [
        "link:sparkles.font-oracle:test-root:ldc:c0 onFailure",
        "link:sparkles.font-oracle:test-root:ldc:p0 onSuccess"]);
    const c = determinismCandidates(p);
    assert(c.length == 4 && c.keys.all!(id => id.canFind(":c0")), text(c.keys));
}

/// An extracted-mode leg per variant: the plain one the fallback's, and the
/// coverage one's listings kept out of the worktree.
@("pipeline.specialLegs.perVariant")
@system unittest
{
    import sparkles.build_primitives.task.action : ProcessAction;

    auto p = attemptAndFallback("base");
    const unfound = specialLegs(p, ["base": ["--better-c", "--require-toolchain"], "absent": ["--wasm"]], "/run", "/w",
        true);
    assert(unfound == ["absent"], text(unfound));
    string[] argvOf(string id)
    {
        foreach (ref a; p.graph.actions)
            if (a.id.text == id)
                return a.action.match!((ref const ProcessAction pa) => pa.argv.dup, (ref const _) => null);
        assert(0, id);
    }
    assert(argvOf("test:sparkles.base:test-root:ldc:c0:special") == ["bin",
        "--DRT-covopt=dstpath:/run/coverage/sparkles.base-test-root-ldc-c0-special srcpath:/w", "--better-c",
        "--require-toolchain", "-t", "1"]);
    assert(argvOf("test:sparkles.base:test-root:ldc:p0:special") == ["bin", "--better-c", "--require-toolchain",
        "-t", "1"]);
}

// The determinism check's command line: the run's own cache home, which
// `--cache-dir` may have named, and its own record.
private string[] determinismArguments(string ci, string cacheHome, const string[] tasks, uint jobs, string record,
    string suspects) @safe pure
{
    string[] argv = [ci, "--cache-dir", cacheHome, "cache", "verify", "--rerun", "--jobs", text(jobs), "--record",
        record, "--suspects", suspects];
    foreach (t; tasks)
        argv ~= ["--task", t];
    return argv;
}

@("pipeline.determinismArguments.itsOwnRecord")
@safe pure unittest
{
    assert(determinismArguments("ci", "/c", ["compile:a"], 4, "/r/d.json", "/r/s") == ["ci", "--cache-dir", "/c",
        "cache", "verify", "--rerun", "--jobs", "4", "--record", "/r/d.json", "--suspects", "/r/s", "--task",
        "compile:a"]);
}

/**
CIC13: `ci cache verify --rerun --jobs <jobs> --task <task>...` over `tasks`,
the sample, as a process of its own: it re-plans the run's own `record`,
which the caller wrote, leaves in `suspects` the keys of the differing
results it could not remove, and re-executes the sample into a private store, `jobs`
weighted units at once. No memory limit is set on it: what it needs
follows the sample, which changes with every commit. Its lines are the
task's output; it succeeds when the process exits zero.
*/
private TaskOutcome runDeterminismCheck(ref TaskContext!Sched ctx, string root, const string[] tasks, uint jobs,
    string record, string suspects)
{
    import sparkles.build_primitives.task.model : CancelReason, Cancelled, Failed, FailureReason, OutputStream,
        Succeeded;
    import std.file : thisExePath;

    version (Posix)
    {
        import sparkles.event_horizon.proc : ProcessEnd, ProcessEvent, ProcessEventKind, StdioMode, StdioSpec,
            SupervisedProcessConfig;
        import sparkles.event_horizon.supervise : supervise;

        import cache_home : cacheHome;

        const argv = determinismArguments(thisExePath, cacheHome(), tasks, jobs, record, suspects);
        SupervisedProcessConfig cfg;
        cfg.process.stderrSpec = StdioSpec(StdioMode.mergeStdout);
        cfg.process.stdinSpec = StdioSpec(StdioMode.nullDev);
        cfg.process.cwd = root;
        cfg.sampleInterval = Duration.zero;
        void onEvent(in ProcessEvent ev)
        {
            if (ev.kind == ProcessEventKind.line)
                (() @trusted => ctx.output(OutputStream.stdout, cast(const(char)[]) ev.line.bytes))();
        }
        auto got = (() @trusted => supervise(*ctx.exec, argv, cfg, null, &onEvent))();
        if (got.hasError || got.value.spawnError.code != 0)
        {
            ctx.notice("cannot start " ~ argv[0]);
            return TaskOutcome(Failed(FailureReason.spawnFailed, got.hasError ? 0 : got.value.spawnError.code));
        }
        ctx.memoryPeak = got.value.usage.peakCgroupMemoryBytes;
        ctx.memoryLimitSet = got.value.memoryLimitSet;
        ctx.memoryLimitKilled = got.value.memoryLimitKilled;
        if (got.value.memoryLimitKilled)
            return TaskOutcome(Failed(FailureReason.memoryLimit, got.value.status.code));
        final switch (got.value.end)
        {
            case ProcessEnd.exited:
                return got.value.status.ok ? TaskOutcome(Succeeded())
                    : TaskOutcome(got.value.status.signaled ? Failed(FailureReason.signal, got.value.status.code)
                        : Failed(FailureReason.exitStatus, got.value.status.code));
            case ProcessEnd.timedOut:
                return TaskOutcome(Failed(FailureReason.timeout));
            case ProcessEnd.cancelled:
                return TaskOutcome(Cancelled(CancelReason.interrupted));
            case ProcessEnd.spawnFailed:
                return TaskOutcome(Failed(FailureReason.spawnFailed, got.value.spawnError.code));
        }
    }
    else
        return TaskOutcome(Failed(FailureReason.spawnFailed));
}
