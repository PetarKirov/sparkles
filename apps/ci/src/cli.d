/**
The `ci` command line (`apps/ci` SPEC §1.1): a core-cli command tree that
`runCli` dispatches.

Each command's options are its own fields, so an option means one thing on the
command that owns it, and the combinations the flat flags had to reject cannot
be written. Commands are verbs over subjects (CIC17): every pass/fail check is
a command of `ci check`, every check that rewrites a command of `ci fix`. Every
`run()` returns its outcome as a `RunExpected` (CIC16), which `runCli` turns
into the exit status and the diagnostic.

The commands hold options and dispatch; what they do lives in `app.d` and the
modules it calls.
*/
module cli;

import cache_home : setCacheHome, sparklesCache;
import std.algorithm : canFind;
import std.array : join;
import std.conv : text;

import sparkles.base.logger : LogLevel, trace;

import console : installConsole;
import sparkles.core_cli.args;
import sparkles.wired : CaseStyle, WireCase;

import app : applyLogLevel, logHostResources;
import commands.check : runCheckAdHocSdl, runCheckBlobPathsNodes, runCheckCatalog, runCheckCommitScope, runCheckCredits,
    runCheckDocsSidebar, runCheckGlossary, runCheckOpaqueRecipes, runCheckPinCache, runCheckSpecEvidence,
    runCheckVcsUrlsNodes, runReferenceLinksNodes;
import commands.docs : runAuditFencesNodes;
import commands.examples : runMarkdownExamplesCommand, runStandaloneExamplesCommand;
import commands.files : detectRepoRoot;
import commands.github : runMirrorChecksCommand, runReportLinkRotCommand;
import commands.maintenance : runBuildEachCommitMode, runGcR2Command, runSeedDubCache, runWritePinCosts,
    seedDubHome;
import commands.perf : runPerfAppendCommand, runPerfImportCommand, runPerfImportPrsCommand, runPerfPushCommand,
    runPerfSiteCommand, runRecordTask;
import commands.stats : runCiStatsCommand;
import commands.test_ : runListPlacements, runListSlowTestsMode, runTestCommand;
import one_node : runOneNode;
import sparkles.build_primitives.task.model : TaskKind;
import fence_audit : AuditScope;

// === Shared option groups ===

/// The program's options, accepted before or after any command.
struct GlobalOptions
{
    @(Option(`L|log-level`, description: "Set the log level (trace, info, warning, error). Default: info."))
    LogLevel logLevel = LogLevel.info;

    @(Option(`cache-dir`, placeholder: "DIR", envFallback: "XDG_CACHE_HOME",
        description: "The cache home: ci keeps the build graph's store, the run directories and "
        ~ "the perf history beneath DIR/sparkles, shared by every worktree and every run. "
        ~ "Default: ~/.cache. To run with nothing cached, name an empty directory: "
        ~ "--cache-dir \"$(mktemp -d)\" builds and tests everything from scratch, "
        ~ "and leaves the usual cache as it was."))
    string cacheDir;
}

/// Which files a command reads, besides its tracked defaults.
struct FileSelection
{
    @(Option(`include-files`,
        description: "File paths or git-style globs to include. Pass one or more selectors "
        ~ "immediately after the option. When omitted, the command uses its tracked defaults."))
    string[] include;

    @(Option(`exclude-files`,
        description: "File paths or git-style globs to leave out of the include set (or of the "
        ~ "command's tracked defaults). May be repeated."))
    string[] exclude;
}

/// Re-running a command inside a Linux VM from macOS (CIC3).
struct LinuxHostOptions
{
    @(Option(`host-system`,
        description: "Re-run this command on aarch64-linux or x86_64-linux from macOS, "
        ~ "via Apple container plus the matching packages.<system>.ci store path."))
    string hostSystem;

    @(Option(`host-ci-rev`,
        description: "With --host-system: the git revision to realize the Linux ci from "
        ~ "(default: HEAD, then the merge-base with origin/main, then origin/main)."))
    string hostCiRev;
}

/// Which repository's `refs/perf/data` to read or append to.
struct HistoryOptions
{
    @(Option(`history-remote`,
        description: "The repository whose refs/perf/data to read or append to (default: Sparkles' own)."))
    string historyRemote;
}

/// The GitHub API's credentials and repository.
struct GithubOptions
{
    @(Option(`g|github-token`, description: "GitHub token for API access (Bearer auth). Falls back to $GITHUB_TOKEN."))
    string token;

    @(Option(`r|repo`, description: "Target repository as owner/repo (e.g. PetarKirov/sparkles)."))
    string repo;
}

/// Who signs a commit of `refs/perf/data`.
struct SigningOptions
{
    @(Option(`signing-key`, description: "The SSH key that signs the history's commit."))
    string signingKey;
}

/// A heavy command's memory containment (task-DAG PLAN M7, item 1).
struct ContainmentOptions
{
    @(Option(`memory-max`, placeholder: "LIMIT", envFallback: "SPARKLES_CI_MEMORY_MAX",
        description: "Run in a systemd user scope with this memory limit, so running out of memory "
        ~ "kills only this run's processes: a byte count (K, M, G or T suffix), a percentage of "
        ~ "total memory, or none to run unconfined. Default: 85% of total memory. "
        ~ "Linux under systemd only."))
    string memoryMax;

    @(Option(`no-agents-slice`,
        description: "Make the scope where the user manager puts any, not in sparkles-agents.slice, "
        ~ "the slice every agent's heavy command shares, which a scope goes into whenever it exists. "
        ~ "Also: SPARKLES_CI_NO_AGENTS_SLICE=1."))
    bool noAgentsSlice;
}

/// The program's command line as `ciMain` received it, for the Linux re-exec.
private string[] programArgs;

/// Runs `run` contained by a systemd user scope (`run_scope`), entering one
/// first when it is not in one, and saying where it runs when it cannot. On
/// other systems, and in a dry run, `--memory-max` is only validated.
private RunExpected!void contained(alias run)(in ContainmentOptions containment, bool dryRun = false)
{
    import run_scope : memoryLimits;
    import sparkles.base.hw_caps : hwMemoryBytes;

    // Validated everywhere, so a bad value fails the same on every host.
    const limits = memoryLimits(containment.memoryMax, hwMemoryBytes());
    if (limits.hasError)
        return failRun(limits.error, 2);
    // A dry run runs nothing and writes nothing, cgroupfs included.
    version (linux)
    if (!dryRun)
    {
        import run_scope : adoptScope, enterScope, preferRunForOom;
        import sparkles.base.logger : info;

        import host_run : agentsSliceOf;
        import run_resources : unifiedCgroupOf;
        import std.file : readText;
        import std.process : environment;

        // CIC23: the agents' shared slice, when it exists and is not declined.
        string slice;
        if (!containment.noAgentsSlice && environment.get("SPARKLES_CI_NO_AGENTS_SLICE", "") != "1")
            try
                slice = agentsSliceOf("/sys/fs/cgroup", unifiedCgroupOf(readText("/proc/self/cgroup")));
            catch (Exception)
            {
            }
        bool unresolved;
        if (const why = enterScope(programArgs, limits.value, unresolved, slice))
        {
            // CIC22: no action starts where a late move could leave it outside.
            if (unresolved)
                return failRun("memory: " ~ why ~ "; with --memory-max=none the run is not contained", 2);
            info(i"memory: $(why)");
        }
        else if (const how = adoptScope())
            info(i"memory: $(how)");
        preferRunForOom();
    }
    return run();
}

/**
`run()`, or, when `host` names another system, the same command line re-run
there (CIC3).
*/
private RunExpected!void onHost(alias run)(in LinuxHostOptions host)
{
    import linux_host : alreadyOnHostSystem, linuxHostSystems, runOnLinuxHost;

    if (host.hostCiRev.length && !host.hostSystem.length)
        return failRun("--host-ci-rev needs --host-system");
    if (!host.hostSystem.length)
        return run();
    if (!linuxHostSystems.canFind(host.hostSystem))
        return failRun("--host-system must be " ~ linuxHostSystems.join(" or "));
    if (alreadyOnHostSystem(host.hostSystem))
        return run();
    return runOnLinuxHost(host.hostSystem, programArgs, host.hostCiRev);
}

// === ci ===

@(Command("ci",
    shortDescription: "Repository CI helpers: tests, examples, checks, caches and run history",
))
struct Ci
{
    @(Flatten("Global options")) GlobalOptions global;

    mixin addSubCommand!PipelineCommand;
    mixin addSubCommand!BuildCommand;
    mixin addSubCommand!TestCommand;
    mixin addSubCommand!RunCommand;
    mixin addSubCommand!GraphCommand;
    mixin addSubCommand!PlacementsCommand;
    mixin addSubCommand!ExamplesCommand;
    mixin addSubCommand!CheckCommand;
    mixin addSubCommand!FixCommand;
    mixin addSubCommand!DocsCommand;
    mixin addSubCommand!GithubCommand;
    mixin addSubCommand!StatsCommand;
    mixin addSubCommand!CommitsCommand;
    mixin addSubCommand!CacheCommand;
    mixin addSubCommand!HostCommand;
    mixin addSubCommand!HostRunCommand;
    mixin addSubCommand!SlowTestsCommand;
    mixin addSubCommand!GcReportCommand;
    mixin addSubCommand!PerfCommand;
}

// === ci pipeline ===

@(Command("pipeline",
    shortDescription: "Plan CI's jobs, or run every CI job's work on one machine (pipeline §3, §11)",
))
struct PipelineCommand
{
    @(Command("run", isDefault: true,
        shortDescription: "Every CI job's work, on the build graph's shared store (pipeline §11)",
        description: "Runs the tests (the placement's legs and coverage), the sanitized tests (LDC on "
        ~ "Linux), the extracted modes, the repository's checks and commit scopes as one build graph run, "
        ~ "then the examples, the slow tests and the determinism check, and reports each CI job: ran, or "
        ~ "skipped and why. With --placement, only that placement's mode runs.",
    ))
    struct Run
    {
        @(Option(`placement`, description: "Run only this placement of ci/pipeline.json: its mode, legs and coverage."))
        string placement;

        @(Option(`shard`, description: "With --placement: which of its shards this run is, as K/N."))
        string shard;

        @(Option(`history-tip`, description: "With --shard: the refs/perf/data commit to pack from."))
        string historyTip;

        @(Option(`from`, description: "Only these packages, by name."))
        string[] from;

        @(Option(`F|fail-fast`, description: "Stop at the first failure."))
        bool failFast;

        @(Option(`jobs`, description: "The weighted capacity running tasks may claim at once."))
        string jobs;

        @(Option(`interlaced`, description: "Stream each task's lines as they arrive."))
        bool interlaced;

        @(Option(`determinism-sample`,
            description: "How many compiles, and how many other actions, the determinism check re-executes (default 4)."))
        string determinismSample;

        @(Option(`dry-run`, description: "Print the build graph's plan, its sanitized tests included, and run nothing."))
        bool dryRun;

        @(Option(`nix-builds`, description: "Also build this host system's Nix outputs the caches lack, "
            ~ "as CI's build jobs do (pipeline P16). Off by default: it can take an hour."))
        bool nixBuilds;

        @(Flatten) HistoryOptions history;
        @(Flatten) ContainmentOptions containment;

        RunExpected!void run()
        {
            import pipeline : PipelineRequest, runPipeline;

            if (shard.length && !placement.length)
                return failRun("--shard needs --placement", 2);
            if (dryRun && interlaced)
                return failRun("--dry-run prints a plan, which --interlaced has no lines to stream", 2);
            if (jobs.length && !parseCapacity(jobs))
                return failRun("--jobs takes a positive capacity", 2);
            if (determinismSample.length && !parseCapacity(determinismSample))
                return failRun("--determinism-sample takes a positive count", 2);
            return contained!(() => runPipeline(PipelineRequest(placement: placement, shard: shard,
                historyTip: historyTip, historyRemote: history.historyRemote, from: from, failFast: failFast,
                jobs: jobs.length ? parseCapacity(jobs) : 0, interlaced: interlaced,
                determinismSample: determinismSample.length ? parseCapacity(determinismSample) : 4,
                dryRun: dryRun, nixBuilds: nixBuilds)))(containment, dryRun);
        }
}

    @(Command("plan",
        shortDescription: "The plan of a CI run: its jobs, and every job it leaves out and why (pipeline §3)",
        description: "Evaluates ci/pipeline.json's Nix targets, asks the required caches for each output, packs "
        ~ "the missing ones and the placements' shards into jobs from refs/perf/data, and writes the plan. "
        ~ "--provider github also sets each matrix as an output of the step.",
    ))
    struct Plan
    {
        @(Option(`provider`, description: "github, circleci or local (default: github under GitHub Actions, else local)."))
        string provider;

        @(Option(`output`, description: "Write the plan's JSON to this file."))
        string output;

        @(Option(`github-output`, description: "Append the matrices to this file, the step's $GITHUB_OUTPUT."))
        string githubOutput;

        @(Option(`can-push`, description: "The run holds credentials for the required caches (CIP19)."))
        bool canPush;

        @(Option(`table`, description: "Also write the plan as a table to this file, for a report."))
        string table;

        @(Option(`evaluator`, description: "cli (`nix eval`, the default) or native (`nix-eval --targets`, "
            ~ "sparkles:nix in process)."))
        string evaluator = "cli";

        @(Option(`nix-eval`, description: "The nix-eval program the native evaluator runs (default: nix-eval on PATH)."))
        string nixEval = "nix-eval";

        @(Flatten) HistoryOptions history;

        RunExpected!void run()
        {
            import std.process : environment;
            import pipeline_plan : PlanRequest, runPipelinePlan;

            string p = provider.length ? provider : environment.get("GITHUB_ACTIONS") == "true" ? "github" : "local";
            if (!["github", "circleci", "local"].canFind(p))
                return failRun("--provider takes github, circleci or local", 2);
            import pipeline_plan : Evaluator;

            if (evaluator != "cli" && evaluator != "native")
                return failRun("--evaluator takes cli or native", 2);
            return runPipelinePlan(PlanRequest(provider: p == "local" ? "github" : p, output: output,
                githubOutput: githubOutput, historyRemote: history.historyRemote, canPush: canPush,
                local: p == "local", table: table,
                evaluator: evaluator == "native" ? Evaluator.native : Evaluator.cli, nixEval: nixEval));
        }
    }

    @(Command("utilization",
        shortDescription: "How busy each step of a CI run kept its runner, and the under-used steps (pipeline §7)",
        description: "Joins the sampler files under --samples with the steps of the run's attempt, as the "
        ~ "GitHub API reports them (GITHUB_TOKEN), and reports each step's CPU and memory use and every "
        ~ "under-utilization finding, to the step summary and to --output.",
    ))
    struct Utilization
    {
        @(Option(`samples`, description: "The directory holding the jobs' *.samples files."))
        string samples;

        @(Option(`repo`, description: "owner/repo (default: $GITHUB_REPOSITORY)."))
        string repo;

        @(Option(`run-id`, description: "The workflow run (default: $GITHUB_RUN_ID)."))
        string runId;

        @(Option(`attempt`, description: "The run's attempt (default: $GITHUB_RUN_ATTEMPT, else 1)."))
        string attempt;

        @(Option(`output`, description: "Also write the Markdown report to this file."))
        string output;

        @(Option(`record`, description: "Also write the figures as a run record, for refs/perf/data "
            ~ "(pipeline CIP23)."))
        bool record;

        RunExpected!void run()
        {
            import std.conv : ConvException, to;
            import std.process : environment;
            import utilization : runUtilization;

            const r = repo.length ? repo : environment.get("GITHUB_REPOSITORY", "");
            const id = runId.length ? runId : environment.get("GITHUB_RUN_ID", "");
            const at = attempt.length ? attempt : environment.get("GITHUB_RUN_ATTEMPT", "1");
            if (!samples.length || !r.length || !id.length)
                return failRun("utilization needs --samples, a repository and a run id", 2);
            try
                return runUtilization(samples, r, id.to!long, at.to!long, output, record);
            catch (ConvException)
                return failRun("--run-id and --attempt take numbers", 2);
        }
    }

    @(Command("build",
        shortDescription: "Build a plan's build job: its Nix outputs as a task graph (pipeline P16)",
        description: "Reads build job --job from the plan document --plan, runs `nix build` for each of its "
        ~ "outputs through ci/with-cache.sh, each after the outputs it needs (the plan's `after`), at most "
        ~ "the job's maxParallelBuilds at once, and records each build as nix-build:<item>.",
    ))
    struct Build
    {
        @(Option(`plan`, description: "The plan document `ci pipeline plan --output` wrote."))
        string plan;

        @(Option(`job`, description: "The build job's id, as the plan names it: `x86_64-linux 1`."))
        string job;

        @(Option(`max-jobs`, description: "Each `nix build`'s --max-jobs (default: 1, what the plan's claims count)."))
        string maxJobs = "1";

        RunExpected!void run()
        {
            import pipeline_build : runPipelineBuild;

            if (!plan.length || !job.length)
                return failRun("build needs --plan and --job", 2);
            return runPipelineBuild(plan, job, maxJobs);
        }
    }

    @(Command("compare",
        shortDescription: "Check that outputs are the same bytes on every system, from the cache's NAR hashes (CIP24)",
        description: "Evaluates packages.<system>.<attr> for each attribute and system, reads each output's "
        ~ "narinfo from ci/pipeline.json's first default cache, and fails naming every attribute whose NAR "
        ~ "hash differs between systems or that the cache does not hold.",
    ))
    struct Compare
    {
        @(Option(`attr`, description: "An attribute of packages.<system>; repeat for several."))
        string[] attrs;

        @(Option(`system`, description: "A system to compare; repeat for several."))
        string[] systems;

        RunExpected!void run()
        {
            import pipeline_plan : runPipelineCompare;

            if (attrs.length == 0 || systems.length < 2)
                return failRun("compare needs at least one --attr and two --system", 2);
            return runPipelineCompare(attrs, systems);
        }
    }
}

// === ci test ===

/// `ci test --special-modes`: the test runner's extracted modes.
enum SpecialModes
{
    off,     /// ordinary unittests
    betterc, /// the runner's `--better-c`
    wasm,    /// the runner's `--wasm`
    all,     /// both
}

/// `ci test --legs`: which legs an ordinary test runs (CIC6).
@WireCase(CaseStyle.kebabCase)
enum TestLegs
{
    auto_,    /// the placement's legs; without a placement, `-t N` alone
    parallel, /// `-t N` alone
    serial,   /// `-t 1` alone, each test on its worker's main thread
    both,     /// `-t 1`, then `-t N`
}

/**
Whether a run of ordinary tests runs the `-t 1` leg and the `-t N` one: what
`choice` names, or under `auto` what the placement names (`placement` false:
none was given, and the parallel leg runs alone).
*/
void chooseLegs(TestLegs choice, bool placement, bool placementSerial, bool placementParallel,
    out bool serial, out bool parallel) @safe pure nothrow @nogc
{
    final switch (choice)
    {
    case TestLegs.auto_:
        serial = placement && placementSerial;
        parallel = placement ? placementParallel : true;
        break;
    case TestLegs.parallel:
        parallel = true;
        break;
    case TestLegs.serial:
        serial = true;
        break;
    case TestLegs.both:
        serial = parallel = true;
        break;
    }
}

/// Locally the parallel leg runs alone; a placement keeps its own legs unless
/// `--legs` names others.
@("cli.chooseLegs.placementOrParallel")
@safe pure nothrow @nogc unittest
{
    bool s, p;
    chooseLegs(TestLegs.auto_, false, false, false, s, p);
    assert(!s && p, "no placement: -t N alone");
    chooseLegs(TestLegs.auto_, true, true, true, s, p);
    assert(s && p, "the placement's legs");
    chooseLegs(TestLegs.auto_, true, false, true, s, p);
    assert(!s && p);
    chooseLegs(TestLegs.both, false, false, false, s, p);
    assert(s && p);
    chooseLegs(TestLegs.serial, true, true, true, s, p);
    assert(s && !p, "--legs overrides the placement");
}

public import task.reporter_status : TableStyle;

/// `ci test --output`: how a run on the build graph reports (TDO8).
@WireCase(CaseStyle.kebabCase)
enum TestOutput
{
    auto_, /// status lines, with the live view on a terminal outside CI
    live,  /// status lines and the live view beneath them
    lines, /// status lines alone
    plain, /// the build graph's plain transcript, ordered and deterministic, on stdout
}

/// `ci test --sanitize`.
enum Sanitizer
{
    off,     ///
    address, /// AddressSanitizer (LDC on Linux)
}

/// `ci [build|test|run] --dry-run[=explain]`: plan-only or read-only store explanation.
enum DryRunMode : ubyte
{
    off,     /// execute normally
    plan,    /// plan and print the build graph; run and write nothing
    explain, /// plan and check the store read-only; print hit/miss verdicts and reasons
}

@(Command("test",
    shortDescription: "Build and test the repository's packages",
    description: "Builds each selected package's tests on the build graph, against the shared store, and "
    ~ "runs them (by default every package the root dub.sdl declares), with coverage. One package takes what "
    ~ "dub test takes: ci test :base -c unittest-portable -- -i sync. --special-modes runs the test runner's "
    ~ "extracted modes, --sanitize runs the tests under a sanitizer, and --slow runs the @slow tests; "
    ~ "--build-only builds what any of them would run, and runs nothing. A run says what it planned, "
    ~ "shows what it admits as it runs, and ends with a summary of its phases, what it reused, its "
    ~ "bottlenecks, its disk and its memory, kept as summary.json in its run directory.",
))
struct TestCommand
{
    @(Option(`build-only`, description: "Build the test binaries the same command without it would run "
        ~ "(the coverage variants unless --no-coverage, the sanitized ones under --sanitize), and run none."))
    bool buildOnly;

    @(Option(`host`, placeholder: "CONFIG",
        description: "With --build-only, build each selected package's default configuration for this host "
        ~ "platform instead, named by its nixpkgs config (wasm32-unknown-wasip1, aarch64-unknown-linux-android), "
        ~ "as pkgsCross builds it; the toolchain table ($SPARKLES_TOOLCHAINS) must name the host. Repeat it for "
        ~ "several hosts. -b names the build type (default: debug, as dub build). A host the build platform "
        ~ "cannot execute runs no tests (build-graph BGH8)."))
    string[] hosts;

    @(Option(`special-modes`,
        description: "Run the test runner's extracted modes, for each package that uses the "
        ~ "marker attribute: off (the default), betterc, wasm or all. Fails if a mode's "
        ~ "toolchain is missing."))
    SpecialModes specialModes;

    @(Option(`from`,
        description: "Test only these packages: each a short name, a qualified name, a path, or a "
        ~ "git-style glob over them (default: every one the root dub.sdl declares). With --slow: "
        ~ "the packages whose slow tests to run, by name."))
    string[] from;

    @(Option(`since`,
        description: "Also test the packages a change since REF reaches, judged by the files "
        ~ "their builds claim (default REF: the branch's upstream, else origin/main)."))
    string since;

    @(Option(`dependencies`, description: "Add the dependencies of the selected packages."))
    bool dependencies;

    @(Option(`dependents`, description: "Add the packages that depend on the selected ones."))
    bool dependents;

    @(Option(`coverage`,
        description: "Build each package's tests under -cov, merge the listings into "
        ~ "build/coverage and report covered lines per package, worst first. On by default; "
        ~ "--no-coverage turns it off. Reports only; nothing fails on a low number."))
    bool coverage = true;

    @(Option(`sanitize`,
        description: "Run each package's tests under a sanitizer: off (the default) or address "
        ~ "(LDC on Linux, DC=ldc2). Coverage is off under a sanitizer."))
    Sanitizer sanitize;

    @(Option(`slow`, description: "Run the @slow unittests instead of the ordinary ones, one dub test per package."))
    bool slow;

    @(Option(`tests`, description: "With --slow: the slow tests to run, by name (default: all of them)."))
    string[] tests;

    @(Option(`watch`,
        description: "Wait for a change to the packages' inputs, then test the packages it reaches, again "
        ~ "after each change, until interrupted. Not with --build-only."))
    bool watch;

    @(Option(`placement`,
        description: "The placement of ci/pipeline.json this run belongs to: its legs and "
        ~ "coverage choose what runs, and its run record names it."))
    string placement;

    @(Option(`shard`, description: "With --placement: which of the placement's shards this run is, as K/N."))
    string shard;

    @(Option(`history-tip`,
        description: "With --shard: the refs/perf/data commit to pack from, as the planning job "
        ~ "read it, or `none` when it read none. Default: the newest commit not later than HEAD's committer time."))
    string historyTip;

    @(Option(`F|fail-fast`, description: "Stop at the first failing package."))
    bool failFast;

    @(Option(`jobs`,
        description: "The weighted capacity running tasks may claim at once, not a count of threads "
        ~ "(a test leg claims the CPU it uses, and runs more threads within twice the capacity). "
        ~ "Default: $SPARKLES_CI_JOBS, else the host's processors."))
    string jobs;

    @(Option(`interlaced`,
        description: "Stream each task's lines as they arrive, prefixed with the task, instead of "
        ~ "replaying whole task blocks in order."))
    bool interlaced;

    @(Option(`trace-admission`, placeholder: "FILE",
        description: "Write each admission decision to FILE, one JSON object a line: the ready "
        ~ "tasks, what the running ones hold of the tokens, threads and memory, the first that "
        ~ "waits and why, and each task's start and finish."))
    string traceAdmission;

    @(Option(`legs`,
        description: "Which legs the ordinary tests run: auto (the default) runs the --placement's "
        ~ "legs, or -t N alone without one; parallel runs -t N alone; serial runs -t 1, each test "
        ~ "on its worker's main thread; both runs -t 1 and then -t N."))
    TestLegs legs;

    @(Option(`output`,
        description: "How the run reports. auto (the default) writes a status line for each "
        ~ "thing worth knowing, and on a terminal outside CI draws the running tasks, the "
        ~ "failures and the slowest tasks beneath them; live always draws them; lines never "
        ~ "does; plain writes the build graph's ordered transcript to stdout instead, the same "
        ~ "bytes for the same outcomes. --log-level trace adds the details: results reused "
        ~ "from the store, why each task ran, the host, the run directory."))
    TestOutput output;

    @(Option(`table`,
        description: "How the status lines' columns are drawn: clean aligns them, boxed frames, "
        ~ "separates and heads them too."))
    TableStyle table;

    @(Option(`timeline`,
        description: "In the live view, show the slowest tasks as a timeline when the terminal "
        ~ "has the room. On by default; --no-timeline turns it off."))
    bool timeline = true;

    @(Option(`require-cached`,
        description: "Fail each build action of these kinds (compile, archive, link, generate) that "
        ~ "would execute instead of reusing a stored result, with why it missed. With --dry-run, "
        ~ "list the actions that would fail."))
    string[] requireCached;

    @(Option(`dry-run`,
        description: "Plan and print the graph without running or writing anything. "
        ~ "Use --dry-run (or --dry-run=plan) for plan-only, or --dry-run=explain to also "
        ~ "check the store read-only and print cache hit/miss reasons."))
    DryRunMode dryRun;

    @(Argument("package", optional: true,
        description: "The package to test, as dub test takes it: :<name>, sparkles:<name> or its directory, "
        ~ "the same as --from <name>. Arguments after -- go to each of its test legs' runner, unchanged "
        ~ "(-i Buffer, -e slow)."))
    string[] operands;

    @(Option(`c|config`, placeholder: "CONFIGURATION",
        description: "The configuration the package's test runner copies, as dub test -c names it "
        ~ "(unittest-portable); one package only. Default: unittest, else the first library one."))
    string configuration;

    @(Option(`b|build`, placeholder: "TYPE",
        description: "The build type of the tests, as dub test -b names it: one the package's recipe declares "
        ~ "or a dub built-in; with --host, the build type of each host's build. Default: unittest (with --host, "
        ~ "debug). Coverage is off under another build type."))
    string buildType;

    @(Option(`compiler`, placeholder: "DC",
        description: "Build with the toolchain table's ldc2 or dmd, as $DC chooses (default: $DC, else ldc2)."))
    string compiler;

    /// The runner arguments after `--` (`dub test :x -- -i name`), filled
    /// by `run` from the command line.
    string[] runnerArguments;

    @(Flatten) HistoryOptions history;
    @(Flatten) LinuxHostOptions host;
    @(Flatten) ContainmentOptions containment;

    RunExpected!void run()
    {
        import commands.package_ : graphCompiler;
        import std.algorithm.searching : startsWith;
        import std.string : indexOfAny;

        // What follows `--` goes to the package's runner; core-cli puts it
        // last among the positionals.
        auto cmd = this;
        cmd.runnerArguments = afterDashes(programArgs);
        const tail = cmd.runnerArguments.length <= operands.length ? cmd.runnerArguments.length : operands.length;
        cmd.operands = operands[0 .. $ - tail].dup;
        if (const why = cmd.conflict())
            return failRun(why);
        if (cmd.operands.length > 1)
            return failRun("ci test takes one package (--from takes several); its runner's arguments follow --", 2);
        // The positional package, as dub test names it, is `--from`'s name.
        if (cmd.operands.length)
        {
            string name;
            if (const why = testedSubPackage(cmd.operands[0], name))
                return failRun("ci test: " ~ why, 2);
            cmd.from = [name];
        }
        if (cmd.runnerArguments.length && (buildOnly || slow || specialModes != SpecialModes.off || watch))
            return failRun("the arguments after -- go to the ordinary tests' runner: not --build-only, --slow, "
                ~ "--special-modes or --watch", 2);
        if (configuration.length && (cmd.from.length != 1 || since.length || dependencies || dependents
                || cmd.from[0].indexOfAny("*?[/") >= 0))
            return failRun("-c names one package's configuration: name the package, without --since, "
                ~ "--dependencies, --dependents or a glob", 2);
        // The leg runs the ordinary tests; a runner option that asks for
        // another mode would be silently ignored (CIC26).
        for (size_t ai = 0; ai < cmd.runnerArguments.length; ++ai)
        {
            const a = cmd.runnerArguments[ai];
            // A filter's value is a pattern, not a mode.
            if (a == "-i" || a == "--include" || a == "-e" || a == "--exclude")
            {
                ++ai;
                continue;
            }
            foreach (mode; ["--bench", "-l", "--list", "--ctfe-trace", "--list-metrics", "--list-datasets", "-h",
                    "--help", "--better-c", "--wasm", "--wasm-bare", "--only-slow", "-t", "--threads"])
                if (a == mode || a.startsWith(mode ~ "="))
                    return failRun("ci test runs the ordinary tests through the runner core, whose legs choose "
                        ~ "their own threads and skip the slow tests: it does not take " ~ mode ~ " (use --legs, "
                        ~ "--slow or --special-modes, or run the test binary itself)", 2);
        }
        if (compiler.length)
        {
            const dc = graphCompiler(compiler);
            if (dc is null)
                return failRun("--compiler " ~ compiler ~ ": the build graph builds with the toolchain table's "
                    ~ "ldc2 or dmd ($SPARKLES_TOOLCHAINS), not another compiler", 2);
            import std.process : environment;

            environment["DC"] = dc;
        }
        return onHost!(() => contained!(() => runTestCommand(cmd))(containment, dryRun != DryRunMode.off))(host);
    }

    /// The combination of options this command cannot run, or `null`.
    string conflict() const @safe pure nothrow @nogc
    {
        if (operands.length && from.length)
            return "name the package once: as the positional package or with --from";
        if ((configuration.length || buildType.length) && (slow || specialModes != SpecialModes.off || watch
            || sanitize != Sanitizer.off || placement.length))
            return "-c and -b choose the ordinary tests' or --build-only's configuration and build type: not "
                ~ "--slow, --special-modes, --watch, --sanitize or --placement";
        if (configuration.length && hosts.length)
            return "--host builds the configuration dub chooses for the host; -b names its build type, -c nothing";
        // `--build-only` combines with each mode: it builds what that mode runs.
        const modes = (specialModes != SpecialModes.off) + slow;
        if (modes > 1)
            return "--special-modes and --slow are mutually exclusive";
        if (hosts.length && !buildOnly)
            return "--host needs --build-only: a host's tests do not run yet (build-graph BGH8)";
        if (hosts.length && (modes || sanitize != Sanitizer.off))
            return "--host builds each package's default configuration, not a mode's test binaries";
        if (hosts.length && watch)
            return "--host builds once, on the graph, not in --watch's rounds";
        // The closures and the change set are judged on the build platform's
        // dependency graph; a host's can differ (its platform conditions).
        if (hosts.length && (since.length || dependencies || dependents))
            return "--host takes packages by --from: --since, --dependencies and --dependents judge the "
                ~ "build platform's graph";
        if (sanitize != Sanitizer.off && modes)
            return "--sanitize runs the ordinary tests, not --special-modes or --slow";
        if (tests.length && !slow)
            return "--tests needs --slow";
        if (watch && (specialModes != SpecialModes.off || slow || sanitize != Sanitizer.off))
            return "--watch runs the ordinary tests";
        // The watch's rounds run dub, whose builds are not the test binaries
        // a `ci test` run builds: `--build-only` there would warm nothing.
        if (watch && buildOnly)
            return "--build-only builds once, on the graph, what `ci test` runs; --watch's rounds run dub "
                ~ "test, so they do not combine";
        if (shard.length && !placement.length)
            return "--shard needs --placement";
        if (placement.length && (buildOnly || slow || watch))
            return "--placement does not combine with --build-only, --slow or --watch";
        if (historyTip.length && !shard.length)
            return "--history-tip needs --shard";
        // §4: focused selection is the graph's, not the slow or special modes'.
        if ((since.length || dependencies || dependents) && (slow || specialModes != SpecialModes.off
            || watch || placement.length))
            return "--since, --dependencies and --dependents select the ordinary or sanitized tests or "
                ~ "--build-only, without a placement";
        // CIC12: only the build graph's cacheable kinds.
        foreach (kind; requireCached)
            if (kind != "compile" && kind != "archive" && kind != "link" && kind != "generate")
                return "--require-cached takes compile, archive, link or generate";
        if (requireCached.length && (slow || specialModes != SpecialModes.off || watch))
            return "--require-cached applies to the build graph's runs: the ordinary or sanitized tests "
                ~ "or --build-only";
        // CIC1: the common execution options.
        if (jobs.length && !parseCapacity(jobs))
            return "--jobs takes a positive capacity";
        const isDry = dryRun != DryRunMode.off;
        if (isDry && interlaced)
            return "--dry-run has no task output to interlace";
        if (isDry && output == TestOutput.live)
            return "--dry-run runs nothing to draw live";
        if (traceAdmission.length && (isDry || slow || specialModes != SpecialModes.off || watch))
            return "--trace-admission traces a run on the build graph: the ordinary or sanitized tests or "
                ~ "--build-only";
        if ((isDry || interlaced || jobs.length) && (slow || specialModes != SpecialModes.off || watch))
            return "--jobs, --interlaced and --dry-run run on the build graph: the ordinary or sanitized "
                ~ "tests or --build-only";
        if (legs != TestLegs.auto_ && (sanitize != Sanitizer.off || slow || specialModes != SpecialModes.off))
            return "--legs chooses the ordinary tests' legs: a sanitized, slow or special-mode run has its own";
        if ((output != TestOutput.auto_ || table != TableStyle.clean) && (slow || specialModes != SpecialModes.off || watch))
            return "--output and --table choose how the build graph reports: the ordinary or sanitized tests or "
                ~ "--build-only";
        return null;
    }
}

/**
A `--jobs` or `$SPARKLES_CI_JOBS` value as a weighted capacity (CIC1): a
positive decimal number, or zero when `text` is not one.
*/
uint parseCapacity(scope const(char)[] text) @safe pure nothrow @nogc
{
    if (!text.length || text.length > 6)
        return 0;
    uint n;
    foreach (c; text)
    {
        if (c < '0' || c > '9')
            return 0;
        n = n * 10 + (c - '0');
    }
    return n;
}

@("cli.parseCapacity")
@safe pure nothrow @nogc
unittest
{
    assert(parseCapacity("4") == 4 && parseCapacity("32") == 32);
    assert(parseCapacity("0") == 0 && parseCapacity("-1") == 0 && parseCapacity("") == 0);
    assert(parseCapacity("2x") == 0);
}

///
@("cli.TestCommand.conflict")
@safe pure nothrow
unittest
{
    import std.algorithm.searching : startsWith;

    assert(TestCommand().conflict is null);
    assert(TestCommand(slow: true, specialModes: SpecialModes.all).conflict
        == "--special-modes and --slow are mutually exclusive");
    assert(TestCommand(sanitize: Sanitizer.address, specialModes: SpecialModes.all).conflict
        == "--sanitize runs the ordinary tests, not --special-modes or --slow");
    // `--build-only` builds what each mode would run.
    assert(TestCommand(buildOnly: true, slow: true).conflict is null);
    assert(TestCommand(buildOnly: true, specialModes: SpecialModes.all).conflict is null);
    assert(TestCommand(buildOnly: true, sanitize: Sanitizer.address).conflict is null);
    assert(TestCommand(buildOnly: true, coverage: false).conflict is null);
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true, slow: true).conflict !is null);
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true, sanitize: Sanitizer.address).conflict
        !is null);
    assert(TestCommand(tests: ["x"]).conflict == "--tests needs --slow");
    assert(TestCommand(slow: true, tests: ["x"]).conflict is null);
    assert(TestCommand(shard: "1/2").conflict == "--shard needs --placement");
    assert(TestCommand(placement: "p", shard: "1/2", historyTip: "abc").conflict is null);
    assert(TestCommand(placement: "p", historyTip: "abc").conflict == "--history-tip needs --shard");
    assert(TestCommand(buildOnly: true, watch: true).conflict.startsWith("--build-only builds once"));
    assert(TestCommand(watch: true).conflict is null);
    assert(TestCommand(slow: true, watch: true).conflict == "--watch runs the ordinary tests");
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"]).conflict
        == "--host needs --build-only: a host's tests do not run yet (build-graph BGH8)");
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true, watch: true).conflict
        == "--host builds once, on the graph, not in --watch's rounds");
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true, dependencies: true).conflict !is null);
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true).conflict is null);
    // A host's build type is the caller's (build-graph BGH2), as the Nix
    // packages build theirs (`checked`); its configuration is dub's choice.
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true, buildType: "checked").conflict is null);
    assert(TestCommand(hosts: ["wasm32-unknown-wasip1"], buildOnly: true, configuration: "wasm").conflict
        .startsWith("--host builds the configuration dub chooses"));
    // CIC1: the common execution options.
    assert(TestCommand(jobs: "0").conflict == "--jobs takes a positive capacity");
    assert(TestCommand(jobs: "-2").conflict == "--jobs takes a positive capacity");
    assert(TestCommand(jobs: "4").conflict is null);
    assert(TestCommand(dryRun: DryRunMode.plan, interlaced: true).conflict == "--dry-run has no task output to interlace");
    assert(TestCommand(slow: true, traceAdmission: "t.jsonl").conflict !is null);
    assert(TestCommand(buildOnly: true, traceAdmission: "t.jsonl").conflict is null);
    assert(TestCommand(dryRun: DryRunMode.plan, output: TestOutput.live).conflict !is null);
    assert(TestCommand(slow: true, output: TestOutput.plain).conflict !is null);
    assert(TestCommand(output: TestOutput.live, timeline: false).conflict is null);
    assert(TestCommand(legs: TestLegs.both, sanitize: Sanitizer.address).conflict !is null);
    assert(TestCommand(legs: TestLegs.serial, slow: true).conflict !is null);
    assert(TestCommand(legs: TestLegs.both).conflict is null);
    assert(TestCommand(dryRun: DryRunMode.explain, buildOnly: true).conflict is null);
    assert(TestCommand(slow: true, interlaced: true).conflict !is null);
    // §4: focused selection runs on the graph, without a placement.
    assert(TestCommand(since: "HEAD~1", dependents: true).conflict is null);
    assert(TestCommand(dependencies: true, slow: true).conflict !is null);
    assert(TestCommand(since: "main", placement: "p").conflict !is null);
    // CIC12.
    assert(TestCommand(requireCached: ["compile", "link"]).conflict is null);
    assert(TestCommand(requireCached: ["test"]).conflict == "--require-cached takes compile, archive, link or generate");
}

/**
The arguments after `args`' first `--`, verbatim: a program's (`ci run`) or
a test runner's (`ci test`), as dub passes what follows its `--`. core-cli
puts each of them last among the command's positional arguments.
*/
string[] afterDashes(const string[] args) @safe pure nothrow
{
    foreach (i, a; args)
        if (a == "--")
            return args[i + 1 .. $].dup;
    return null;
}

@("cli.afterDashes")
@safe pure nothrow unittest
{
    assert(afterDashes(["ci", "run", ":hue"]) is null);
    assert(afterDashes(["ci", "run", ":hue", "--", "-x", "--", "y"]) == ["-x", "--", "y"]);
}

/**
The sub-package `operand` names for `ci test` (CIC26), as `dub test` takes
it: `:<name>`, `sparkles:<name>` or the package's directory, relative to the
working directory ($(REF packageRequestOf, commands,package_)). A directory
that is no sub-package of the root recipe, or a single file, is refused: the
graph plans the test roots of the repository's packages. The error, or null.
*/
string testedSubPackage(string operand, out string name)
{
    import commands.files : detectRepoRoot;
    import commands.package_ : packageRequestOf;
    import dub_deps : declaredSubPackageDirectories, repositoryRoot;
    import graph_driver : PackageRequest;
    import std.file : exists, getcwd, isDir, isFile;
    import std.path : buildPath;
    import std.string : indexOfAny;

    const root = detectRepoRoot();
    if (root is null)
        return "Could not detect repository root";
    const named = repositoryRoot(root);
    PackageRequest request;
    bool fileAt(string p) @safe => (() @trusted => exists(p) && isFile(p))();
    bool recipeAt(string p) @safe => (() @trusted => exists(p) && isDir(p)
        && (exists(buildPath(p, "dub.sdl")) || exists(buildPath(p, "dub.json"))))();
    if (const why = packageRequestOf(root, named is null ? "sparkles" : named.name,
            declaredSubPackageDirectories(root), getcwd, operand, request, &fileAt, &recipeAt))
        return why;
    if (!request.subPackage.length || request.subPackage.indexOfAny("*?[") >= 0)
        return "`" ~ operand ~ "` is no sub-package of the root recipe; ci test tests the repository's packages "
            ~ "(--from takes globs)";
    name = request.subPackage;
    return null;
}

// === ci build, ci run ===

/// The options `ci build` and `ci run` share: what `dub build` takes.
struct PackageOptions
{
    @(Option(`c|config`, placeholder: "CONFIGURATION",
        description: "The configuration to build, as dub -c names it. Default: the package's first one "
        ~ "that suits the platform."))
    string configuration;

    @(Option(`b|build`, placeholder: "TYPE",
        description: "The build type, as dub -b names it: one the recipe declares (checked, bench) or a dub "
        ~ "built-in. Default: debug."))
    string buildType;

    @(Option(`compiler`, placeholder: "DC",
        description: "Build with the toolchain table's ldc2 or dmd, as $DC chooses (default: $DC, else ldc2)."))
    string compiler;

    @(Option(`temp-build`,
        description: "As dub --temp-build: leave the artifact in the run directory, not where dub build puts it."))
    bool tempBuild;

    @(Option(`jobs`, description: "The weighted capacity running tasks may claim at once."))
    string jobs;

    @(Option(`output`,
        description: "How the build reports: auto (status lines, and the running tasks on a terminal), "
        ~ "live, lines, or plain (the build graph's ordered transcript: on stdout for ci build, on stderr for "
        ~ "ci run, whose stdout is its program's)."))
    TestOutput output;

    @(Option(`dry-run`,
        description: "Plan and print the build graph without building or writing anything. "
        ~ "Use --dry-run (or --dry-run=plan) for plan-only, or --dry-run=explain to also "
        ~ "check the store read-only and print cache hit/miss reasons."))
    DryRunMode dryRun;
}

@(Command("build",
    shortDescription: "Build a package on the build graph, as dub build does",
    description: "Plans the package, in its configuration and build type, on the build graph and builds it "
    ~ "against the shared store, so an unchanged package costs a plan and its lookups. The artifact lands where "
    ~ "dub puts it: the recipe's targetPath, else the package's directory; a single-file package's only when its "
    ~ "recipe names a targetPath. A configuration or build type the graph cannot model is refused, naming the "
    ~ "directive; nothing falls back to dub.",
))
struct BuildCommand
{
    @(Argument("package", optional: true,
        description: "The package: :<name>, sparkles:<name>, a package directory, or a single-file package "
        ~ "(file.d). Default: the working directory's."))
    string[] operands;

    @(Flatten) PackageOptions options;

    RunExpected!void run() => runPackage(operands, options, false);
}

@(Command("run",
    shortDescription: "Build and run a package or a single-file program on the build graph, as dub run does",
    description: "Builds the package as ci build does, then runs it with the arguments after --, unchanged, in "
    ~ "the recipe's workingDirectory (else this one), and exits with its status. A single-file program "
    ~ "(a file.d with a dub shebang and an inline SDL or JSON recipe) is planned beside the repository "
    ~ "packages it names by path=.",
))
struct RunCommand
{
    @(Argument("package", optional: true,
        description: "The package: :<name>, sparkles:<name>, a package directory, or a single-file program "
        ~ "(file.d). Default: the working directory's. The program's arguments follow --."))
    string[] operands;

    @(Flatten) PackageOptions options;

    RunExpected!void run() => runPackage(operands, options, true);
}

private RunExpected!void runPackage(const string[] operands, const PackageOptions options, bool run)
{
    import commands.package_ : PackageInvocation, runPackageCommand;

    const arguments = afterDashes(programArgs);
    const named = operands[0 .. $ - (arguments.length <= operands.length ? arguments.length : operands.length)];
    if (named.length > 1)
        return failRun(text(run ? "ci run" : "ci build", " takes one package",
            run ? "; the program's arguments follow --" : ""), 2);
    if (!run && arguments.length)
        return failRun("ci build runs nothing: there is no program to take arguments after --", 2);
    if (options.jobs.length && !parseCapacity(options.jobs))
        return failRun("--jobs takes a positive capacity", 2);
    return runPackageCommand(PackageInvocation(operand: named.length ? named[0] : null,
        configuration: options.configuration, buildType: options.buildType, compiler: options.compiler, run: run,
        arguments: arguments.dup, jobs: options.jobs.length ? parseCapacity(options.jobs) : 0, output: options.output,
        tempBuild: options.tempBuild, dryRun: options.dryRun));
}

// === ci graph ===

import commands.graph : GraphQueryOptions, PlanFor, runGraphDepsCommand, runGraphPlanCommand;
import graph_render : GraphFormat;

/// Options shared by `ci graph deps` and `ci graph plan`.
struct GraphSharedOptions
{
    @(Option(`c|config`, placeholder: "CONFIGURATION",
        description: "Configuration to resolve or plan (default: package's default configuration)."))
    string configuration;

    @(Option(`b|build`, placeholder: "TYPE",
        description: "Build type (default: $DFLAGS if set, else debug)."))
    string buildType;

    @(Option(`compiler`, placeholder: "DC",
        description: "Compiler toolchain (ldc2 or dmd; default: $DC, else ldc2)."))
    string compiler;

    @(Option(`why`, placeholder: "PKG",
        description: "Show only paths from the root(s) leading to nodes matching PKG."))
    string why;

    @(Option(`reverse|dependents`,
        description: "Invert edges to show downstream dependents instead of prerequisites."))
    bool reverse;

    @(Option(`duplicates`,
        description: "Show only paths to packages appearing under more than one configuration or variant."))
    bool duplicates;

    @(Option(`depth`, placeholder: "N",
        description: "Maximum tree depth for --format=tree (0 = unlimited)."))
    size_t depth;

    @(Option(`format`,
        description: "Visualization mode: auto (tree for deps/--why, layers for plan), tree, layers, "
        ~ "critical, dot, mermaid, json, or tui."))
    GraphFormat format;
}

@(Command("graph",
    shortDescription: "Inspect package dependency closures and planned build DAGs without building",
    description: "Shows either the resolved dub package dependency graph (ci graph deps) or the "
    ~ "lowered build action DAG with read-only cache verdicts and timings (ci graph plan). "
    ~ "Runs no build actions and writes nothing.",
))
struct GraphCommand
{
    @(Command("deps",
        shortDescription: "Inspect resolved package dependencies and configurations",
    ))
    struct Deps
    {
        @(Argument("target", optional: true,
            description: "Package to inspect (:<name>, sparkles:<name>, path, or file.d). Default: whole workspace."))
        string target;

        @(Flatten) GraphSharedOptions shared_;

        RunExpected!void run() => runGraphDepsCommand(GraphQueryOptions(
            target: target, configuration: shared_.configuration, buildType: shared_.buildType,
            compiler: shared_.compiler, why: shared_.why, reverse: shared_.reverse,
            duplicates: shared_.duplicates, depth: shared_.depth, format: shared_.format));
    }

    @(Command("plan",
        shortDescription: "Inspect the lowered build action DAG, cache verdicts, and critical path",
    ))
    struct Plan
    {
        @(Argument("target", optional: true,
            description: "Package to plan (:<name>, sparkles:<name>, path, or file.d). Default: cwd's package (or workspace for --for=test)."))
        string target;

        @(Option(`for`,
            description: "Lifecycle to plan for: build (default), test, or run."))
        PlanFor for_;

        @(Option(`only-misses`,
            description: "Prune fully-cached subtrees to show only actions that would run and their ancestors."))
        bool onlyMisses;

        @(Flatten) GraphSharedOptions shared_;

        RunExpected!void run() => runGraphPlanCommand(GraphQueryOptions(
            target: target, configuration: shared_.configuration, buildType: shared_.buildType,
            compiler: shared_.compiler, why: shared_.why, reverse: shared_.reverse,
            duplicates: shared_.duplicates, onlyMisses: onlyMisses, depth: shared_.depth,
            format: shared_.format, planFor: for_));
    }
}

// === ci placements ===

@(Command("placements", shortDescription: "The placements of ci/pipeline.json (CIC14)"))
struct PlacementsCommand
{
    @(Command("list",
        shortDescription: "Print the placements' shards as a CI provider's matrix",
        description: "Prints ci/pipeline.json's shards as a CI provider's matrix, with the "
        ~ "refs/perf/data commit every shard reads. With --github-output, also sets them as the "
        ~ "step's outputs.",
    ))
    struct List
    {
        @(Option(`provider`, description: "The CI provider whose runners to list: github or circleci (default: github)."))
        string provider = "github";

        @(Option(`github-output`, description: "Append the matrix to this file, the step's $GITHUB_OUTPUT."))
        string githubOutput;

        @(Flatten) HistoryOptions history;

        RunExpected!void run() => runListPlacements(provider, githubOutput, history.historyRemote);
    }
}

// === ci examples ===

/// `ci examples run|verify|update`: what to do with a markdown example's output.
enum ExampleAction
{
    run,    /// run the examples
    verify, /// compare their output with the output blocks
    update, /// rewrite the output blocks
}

/// The options of the example commands.
struct ExampleOptions
{
    @(Option(`F|fail-fast`, description: "Stop on the first failing example and replay its output at the end."))
    bool failFast;

    @(Flatten) FileSelection files;
    @(Flatten) LinuxHostOptions host;
    @(Flatten) ContainmentOptions containment;
}

/// A markdown example command over `options`.
private RunExpected!void markdownExamples(ExampleAction action, in ExampleOptions options) =>
    onHost!(() => contained!(() => runMarkdownExamplesCommand(action, options.files, options.failFast))(
        options.containment))(options.host);

@(Command("examples", shortDescription: "Runnable examples in markdown and in example programs"))
struct ExamplesCommand
{
    @(Command("run", shortDescription: "Run the markdown files' examples"))
    struct Run
    {
        @(Flatten) ExampleOptions options;

        RunExpected!void run() => markdownExamples(ExampleAction.run, options);
    }

    @(Command("verify", shortDescription: "Compare the markdown examples' output with their output blocks"))
    struct Verify
    {
        @(Flatten) ExampleOptions options;

        RunExpected!void run() => markdownExamples(ExampleAction.verify, options);
    }

    @(Command("update", shortDescription: "Rewrite the markdown examples' output blocks with their actual output"))
    struct Update
    {
        @(Flatten) ExampleOptions options;

        RunExpected!void run() => markdownExamples(ExampleAction.update, options);
    }

    @(Command("standalone",
        shortDescription: "Run the standalone example programs",
        description: "Runs the .d example programs; with no files, the tracked example directories "
        ~ "(libs/*/examples and the research catalogs' examples).",
    ))
    struct Standalone
    {
        @(Flatten) ExampleOptions options;

        RunExpected!void run() =>
            onHost!(() => contained!(() => runStandaloneExamplesCommand(options.files, options.failFast))(
                options.containment))(options.host);
    }
}

// === ci check, ci fix ===

@(Command("check", shortDescription: "Pass/fail checks of the repository"))
struct CheckCommand
{
    @(Command("commit-scope",
        shortDescription: "Check a commit message for a detailed scope",
        description: "The pre-commit commit-msg hook. Reads the message from the file, or from "
        ~ "standard input when it is - or absent.",
    ))
    struct CommitScope
    {
        @(Argument("message-file", optional: true, description: "The commit message file, or - for standard input."))
        string messageFile = "-";

        RunExpected!void run() => runOneNode("check-commit-scope", TaskKind.scan, () => runCheckCommitScope(messageFile),
            compact: true);
    }

    @(Command("reference-links",
        shortDescription: "Report duplicate markdown reference definitions that point to the same URL",
    ))
    struct ReferenceLinks
    {
        @(Flatten) FileSelection files;

        RunExpected!void run() => runReferenceLinksNodes(files, fix: false);
    }

    @(Command("vcs-urls",
        shortDescription: "Check that github.com and raw.githubusercontent.com URLs pin a commit",
    ))
    struct VcsUrls
    {
        @(Flatten) FileSelection files;

        RunExpected!void run() => runCheckVcsUrlsNodes(files);
    }

    @(Command("blob-paths",
        shortDescription: "Check that each SHA-pinned blob citation names a path that exists at that commit",
        description: "Reads the upstream clones under --clone-root. Complements `ci check "
        ~ "vcs-urls`, which only checks the ref. Local only: a citation whose repository is not "
        ~ "cloned is reported as unchecked, never as a failure.",
    ))
    struct BlobPaths
    {
        @(Option(`clone-root`, description: "Root directory holding the upstream clones. Defaults to $REPOS."))
        string cloneRoot;

        @(Flatten) FileSelection files;

        RunExpected!void run() => runCheckBlobPathsNodes(files, cloneRoot);
    }

    @(Command("sidebar",
        shortDescription: "Check the docs sidebar against the published pages",
        description: "Every published docs/**/*.md page is linked, and every sidebar link "
        ~ "resolves to a page. Respects srcExclude; the home page is always linked.",
    ))
    struct Sidebar
    {
        RunExpected!void run() => runOneNode("check-sidebar", TaskKind.scan, () => runCheckDocsSidebar());
    }

    @(Command("glossary",
        shortDescription: "Check docs/.vitepress/glossary.json and the links into it",
        description: "Unique slug ids, known owners, plain-text summaries, portable links, "
        ~ "cross-references, and that every docs link into the glossary names an existing "
        ~ "entry. Unused entries are reported, not failed.",
    ))
    struct Glossary
    {
        RunExpected!void run() => runOneNode("check-glossary", TaskKind.scan, () => runCheckGlossary());
    }

    @(Command("catalog",
        shortDescription: "Check docs/.vitepress/catalog.json completeness and relationships",
        description: "Every dub.sdl subPackage, docs/specs/* suite, and docs/research/* catalog "
        ~ "has a catalog entry, forward relationship edges resolve, accepted specs have "
        ~ "existing owners, and spec front matter matches.",
    ))
    struct Catalog
    {
        RunExpected!void run() => runCheckCatalog();
    }

    @(Command("credits",
        shortDescription: "Check docs/credits/ against the build inputs",
        description: "Every component an application links or ships has a part, every part "
        ~ "names something shipped, and each application page includes exactly its parts.",
    ))
    struct Credits
    {
        RunExpected!void run() => runOneNode("check-credits", TaskKind.scan, () => runCheckCredits());
    }

    @(Command("spec-evidence",
        shortDescription: "Check that every symbol a spec's evidence column cites resolves",
        description: "A citation that resolves nowhere fails, and so do a line in "
        ~ "docs/specs/evidence-backlog.txt, which may only shrink and is empty, and a tracked file "
        ~ "that cannot be read.",
    ))
    struct SpecEvidence
    {
        RunExpected!void run() => runOneNode("check-spec-evidence", TaskKind.scan, () => runCheckSpecEvidence(updateBacklog: false));
    }

    @(Command("adhoc-sdl",
        shortDescription: "Check that no D source matches SDL text by hand (SDE9)",
        description: "A canFind/indexOf/regex/… call whose arguments hold an SDL marker fails "
        ~ "unless apps/ci/sdl-audit-allowlist.txt lists it with a reason; so does a stale entry.",
    ))
    struct AdhocSdl
    {
        RunExpected!void run() => runOneNode("check-adhoc-sdl", TaskKind.scan, () => runCheckAdHocSdl());
    }

    @(Command("workflow-matrices",
        shortDescription: "Check that the workflows' job matrices are ci/pipeline.json's",
        description: "GitHub's platform matrix and each CircleCI job's parallelism are written from "
        ~ "ci/pipeline.json by `ci fix workflow-matrices`; this fails naming a workflow that says otherwise.",
    ))
    struct WorkflowMatrices
    {
        RunExpected!void run() => runOneNode("check-workflow-matrices", TaskKind.scan,
            () { import workflow_matrices : runCheckWorkflowMatrices; return runCheckWorkflowMatrices(); });
    }

    @(Command("opaque-recipes",
        shortDescription: "Report every recipe entry no input set can hold",
        description: "Commands, flags carrying paths, and paths through variables or outside the "
        ~ "repository, with what to write instead. An entry apps/ci/opaque-recipe-allowlist.txt "
        ~ "does not list with a reason fails, and so does a stale one.",
    ))
    struct OpaqueRecipes
    {
        RunExpected!void run() => runOneNode("check-opaque-recipes", TaskKind.scan, () => runCheckOpaqueRecipes());
    }

    @(Command("pin-cache",
        shortDescription: "Check that the Cachix cache serves every pinned toolchain output (TC23)",
        description: "Evaluates the flake and builds nothing; needs no token. The cache is "
        ~ "$CACHIX_CACHE, or sparkles.",
    ))
    struct PinCache
    {
        RunExpected!void run() => runOneNode("check-pin-cache", TaskKind.scan, () => runCheckPinCache());
    }

    @(Command("wasm-modules",
        shortDescription: "Check the docs site's WebAssembly modules against the same D functions run natively",
        description: "Runs a fixed corpus through the modules under node and through the same D "
        ~ "functions natively, and fails on any difference (TCM9).",
    ))
    struct WasmModules
    {
        @(Option(`text-module`, description: "The text module (spk-text.wasm)."))
        string textModule;

        @(Option(`table-module`, description: "The table module (spk-table.wasm)."))
        string tableModule;

        @(Option(`wired-module`, description: "The wired module (spk-wired.wasm)."))
        string wiredModule;

        @(Option(`wasi-loader`, description: "The site's loader (docs/.vitepress/theme/wasi.ts)."))
        string wasiLoader;

        @(Option(`wasi-shim`, description: "The @bjorn3/browser_wasi_shim package directory."))
        string wasiShim;

        RunExpected!void run()
        {
            import wasm_modules_check : runCheckWasmModules;

            return runOneNode("check-wasm-modules", TaskKind.scan,
                () => runCheckWasmModules(textModule, tableModule, wiredModule, wasiLoader, wasiShim));
        }
    }

    @(Command("nix-wasm",
        shortDescription: "Check the dub recipe module for builtins.wasm against the native oracle (WW10)",
        description: "On an evaluator with builtins.wasm, checks the module against the native "
        ~ "oracle's answers and the regular-expression reader.",
    ))
    struct NixWasm
    {
        @(Option(`module`, description: "The module (spk-dub-manifest.wasm)."))
        string module_;

        @(Option(`answers`, description: "The oracle's answers (the dub-manifest-nix-answers package)."))
        string answers;

        @(Option(`evaluator`, description: "The evaluator to run (default: nix)."))
        string evaluator = "nix";

        RunExpected!void run()
        {
            import nix_wasm_check : runCheckNixWasm;

            return runOneNode("check-nix-wasm", TaskKind.scan,
                () => runCheckNixWasm(detectRepoRoot(), evaluator, module_, answers));
        }
    }
}

@(Command("fix", shortDescription: "Rewrite what a check reports"))
struct FixCommand
{
    @(Command("workflow-matrices",
        shortDescription: "Write the workflows' job matrices from ci/pipeline.json",
    ))
    struct WorkflowMatrices
    {
        @(Option(`dry-run`, description: "Report what would change; write nothing."))
        bool dryRun;

        RunExpected!void run() => runOneNode("fix-workflow-matrices", TaskKind.rewrite,
            () { import workflow_matrices : runFixWorkflowMatrices; return runFixWorkflowMatrices(dryRun); });
    }

    @(Command("reference-links",
        shortDescription: "Rewrite duplicate markdown references to one canonical label per URL",
    ))
    struct ReferenceLinks
    {
        @(Flatten) FileSelection files;

        @(Option(`dry-run`, description: "Report what would change; write nothing."))
        bool dryRun;

        RunExpected!void run() => runReferenceLinksNodes(files, fix: true, dryRun: dryRun);
    }

    @(Command("spec-evidence-backlog",
        shortDescription: "Empty docs/specs/evidence-backlog.txt, which may only shrink",
    ))
    struct SpecEvidenceBacklog
    {
        @(Option(`dry-run`, description: "Report how many lines would go; write nothing."))
        bool dryRun;

        RunExpected!void run() => runOneNode("fix-spec-evidence-backlog", TaskKind.rewrite,
            () => runCheckSpecEvidence(updateBacklog: true, dryRun: dryRun));
    }
}

// === ci docs ===

@(Command("docs", shortDescription: "The documentation site's reports and assets"))
struct DocsCommand
{
    @(Command("fences-audit",
        shortDescription: "Classify every fenced code block against the tree-sitter grammar bundle",
        description: "Classifies the fences of docs/ and README.md, and inventories the VitePress "
        ~ "code-block features a highlighter swap must preserve.",
    ))
    struct FencesAudit
    {
        @(Option(`json`, description: "Write the machine-readable report to this file."))
        string json;

        @(Option(`root`, description: "Audit this worktree instead of the current one."))
        string root;

        @(Option(`audit-scope`,
            description: "Which side of the config's srcExclude split to census: site (the default), all or excluded."))
        AuditScope auditScope;

        @(Flatten) FileSelection files;

        RunExpected!void run() => runAuditFencesNodes(files, json, root, auditScope);
    }

    @(Command("stage-wasm",
        shortDescription: "Build the site's WebAssembly modules (nix build .#docs-wasm) and copy them into docs/public/",
    ))
    struct StageWasm
    {
        RunExpected!void run()
        {
            import docs_wasm : stageDocsWasm;

            return runOneNode("docs-stage-wasm", TaskKind.rewrite, () => stageDocsWasm(detectRepoRoot()));
        }
    }
}

// === ci github, ci stats ===

@(Command("github", shortDescription: "Actions on GitHub: checks and issues"))
struct GithubCommand
{
    @(Command("mirror-checks",
        shortDescription: "Give a default-branch commit the checks its pull request earned",
        description: "When the landed tree is byte-identical to the tree the pull request built, "
        ~ "copies its checks onto the commit. Reports mirrored=false when the trees differ, so "
        ~ "the caller can run the real build instead.",
    ))
    struct MirrorChecks
    {
        @(Option(`sha`, description: "The commit to attach the mirrored checks to."))
        string sha;

        @(Option(`skip-check`,
            description: "A check-run name never to mirror, repeatable: for checks whose own "
            ~ "workflow also runs on this push, which would otherwise land twice."))
        string[] skipCheck;

        @(Option(`no-write`, description: "Report what would be mirrored without creating anything."))
        bool noWrite;

        @(Flatten) GithubOptions github;

        RunExpected!void run()
        {
            if (!sha.length)
                return failRun("ci github mirror-checks needs --sha");
            if (!github.repo.length)
                return failRun("ci github mirror-checks needs --repo owner/repo");
            return runOneNode("github-mirror-checks", TaskKind.fetch,
                () => runMirrorChecksCommand(github, sha, skipCheck, dryRun: noWrite));
        }
    }

    @(Command("link-rot-issue",
        shortDescription: "Keep one standing issue in step with the link sweep",
        description: "A failing sweep opens or rewrites the issue, a passing one closes it.",
    ))
    struct LinkRotIssue
    {
        @(Option(`report`, description: "The sweep log to quote in the issue."))
        string report;

        @(Option(`rotten`,
            description: "The sweep found dead links. Without it the sweep is treated as clean "
            ~ "and the standing issue is closed."))
        bool rotten;

        @(Option(`run-url`, description: "URL of the run to link from the issue body."))
        string runUrl;

        @(Flatten) GithubOptions github;

        RunExpected!void run()
        {
            if (!github.repo.length)
                return failRun("ci github link-rot-issue needs --repo owner/repo");
            return runOneNode("github-link-rot-issue", TaskKind.fetch,
                () => runReportLinkRotCommand(github, report, rotten, runUrl));
        }
    }
}

@(Command("stats",
    shortDescription: "GitHub Actions job timing statistics and runner-type aggregates",
    description: "See docs/specs/ci/stats/ for the full specification. With --merges, audits what "
    ~ "merged pull requests landed on the default branch instead.",
))
struct StatsCommand
{
    @(Flatten) GithubOptions github;

    @(Option(`l|limit`, description: "Maximum number of recent workflow runs to analyze (default 100)."))
    int limit = 100;

    @(Option(`S|since`, description: "Only include runs created on/after this date (YYYY-MM-DD or ISO)."))
    string since;

    @(Option(`w|workflow`, description: "Filter to runs/jobs matching this workflow name or path substring."))
    string workflow;

    @(Option(`c|conclusion`, description: "Only jobs with this conclusion (e.g. success, failure)."))
    string conclusion;

    @(Option(`b|branch`, description: "Only runs on this branch (head_branch, exact match)."))
    string branch;

    @(Option(`B|baseline`,
        description: "Compare --branch against this branch per job name, showing the median delta. "
        ~ "Each ref is fetched with its own --limit of runs."))
    string baseline;

    @(Option(`s|split`,
        description: "Split the fetched jobs at this instant (YYYY-MM-DD or ISO-8601) and compare "
        ~ "the halves per job name: the axis for a workflow that only triggers on pull_request."))
    string split;

    @(Option(`steps`,
        description: "Break the slowest job names down by step, so a regression is attributed to "
        ~ "the step that owns it rather than to the job total."))
    bool steps;

    @(Option(`step-jobs`, description: "How many job names --steps expands (default 3)."))
    int stepJobs = 3;

    @(Option(`json`,
        description: "Print the report as one JSON object, its `degradations` naming what a partial "
        ~ "report is missing, instead of the tables; no progress is drawn."))
    bool json;

    @(Option(`merges`,
        description: "Audit what merged pull requests landed on the default branch: the commits "
        ~ "carried, whether the landed tree is the tree CI built, and the share green at the head."))
    bool merges;

    @(Option(`badge-dir`,
        description: "With --merges: also write the shields.io endpoint documents the README "
        ~ "badges read (merged-prs.json, merged-green.json) into this directory."))
    string badgeDir;

    RunExpected!void run()
    {
        import ci_stats : parseSplitInstant;

        if (limit <= 0)
            return failRun("--limit must be a positive integer");
        if (stepJobs <= 0)
            return failRun("--step-jobs must be a positive integer");
        // A baseline is one side of a two-population comparison.
        if (baseline.length && !branch.length)
            return failRun("--baseline requires --branch (the candidate side of the comparison)");
        if (badgeDir.length && !merges)
            return failRun("--badge-dir needs --merges");
        if (baseline.length && split.length)
            return failRun("--baseline and --split are two axes of one comparison; give one");
        if (json && merges)
            return failRun("--json reports job timings; --merges prints its audit as tables");
        // Reject a malformed pivot here rather than after a few hundred API calls.
        if (split.length)
            try
                cast(void) parseSplitInstant(split);
            catch (Exception e)
                return failRun("--split: " ~ e.msg);
        auto self = this;
        // With --json, standard output holds the JSON alone: the transcript
        // goes to standard error, and only when the command fails.
        return runOneNode("stats", TaskKind.fetch, () => runCiStatsCommand(self), compact: json, toStderr: json);
    }
}

// === ci commits, ci cache, ci host, ci slow-tests, ci gc-report ===

@(Command("commits", shortDescription: "A range of commits"))
struct CommitsCommand
{
    @(Command("build-each",
        shortDescription: "Build sub-packages at every commit from --base to HEAD",
        description: "Builds every commit of the range as one run of the build graph, a scratch "
        ~ "worktree per commit, so each commit of "
        ~ "a stack is known to build: CI builds only a pull request's tip. Defaults to the apps "
        ~ "whose default configuration dub test never compiles (hue, ui-gallery, diagram).",
    ))
    struct BuildEach
    {
        @(Option(`base`,
            description: "The commit the range starts after. Default: the merge-base of HEAD and origin/main."))
        string base;

        @(Option(`packages`, description: "The sub-packages to build, by name."))
        string[] packages;

        @(Option(`F|fail-fast`, description: "Stop at the first commit that fails to build."))
        bool failFast;

        @(Flatten) ContainmentOptions containment;

        RunExpected!void run()
        {
            return contained!(() { seedDubHome(); return runBuildEachCommitMode(base, packages, failFast); })(
                containment);
        }
    }
}

/// The directory holding the build graph's store: `<cache home>/sparkles` (see `cache_home`).
string storeDirectory() @safe
{
    import std.path : buildPath;
    import std.process : environment;

    return sparklesCache();
}

/// Standard output as a writer of the store's lines.
auto stdoutWriter() @trusted
{
    import std.stdio : stdout;

    return stdout.lockingTextWriter;
}

/// One of `storeOperation`'s operations on the store, as a command's outcome.
RunExpected!void storeCommand(string operation)
{
    import sparkles.build_graph.execute : storeOperation;

    auto writer = stdoutWriter();
    const status = storeOperation(storeDirectory(), operation, writer);
    return status == 0 ? ranOk() : failRun("ci cache: " ~ operation ~ " failed", status);
}

/// Reports a bundle's export or import. What was refused costs a rebuild, never a failure.
private RunExpected!void bundleOutcome(R)(string verb, in R report)
{
    import sparkles.base.logger : info, warning;
    import sparkles.base.text.writers : formatted, writeBytes;

    const size = formatted!writeBytes(report.bytes);
    info(i"$(verb) $(report.taken) result(s), $(size); $(report.present) already there, $(report.refused) refused");
    foreach (note; report.notes)
        warning(i"$(note)");
    return ranOk();
}

@(Command("cache", shortDescription: "Dependency, toolchain and binary caches"))
struct CacheCommand
{
    @(Command("seed-dub",
        shortDescription: "Copy the Nix-vendored dependency sources into DUB_HOME",
        description: "Copies the sources into DUB_HOME (default ~/.dub), preserving the versions already there.",
    ))
    struct SeedDub
    {
        RunExpected!void run() => runOneNode("cache-seed-dub", TaskKind.rewrite, () => runSeedDubCache());
    }

    // The build graph's store (build graph §6) beneath <cache home>/sparkles.

    @(Command("stats",
        shortDescription: "The build graph's store: its results and their bytes, and each layout's size and last use"))
    struct Stats
    {
        RunExpected!void run() => storeCommand("stats");
    }

    @(Command("list", shortDescription: "Each stored result: key, bytes, recency and task"))
    struct List
    {
        RunExpected!void run() => storeCommand("list");
    }

    @(Command("export",
        shortDescription: "Write a run's compiles as a bundle another machine can import (BGS14)",
        description: "Copies the results of the compiles, archives and generators used since --since, the "
        ~ "manifest lists that lead to them and the probe blocks those name, to the directory --out. A "
        ~ "compile whose sources changed since it read them is left out. ci/action-store.sh carries the "
        ~ "bundle between CI jobs.",
    ))
    struct Export
    {
        @(Option(`since`, description: "Only results used since this time, in seconds since the epoch (default 0)."))
        long since;

        @(Option(`out`, description: "The directory to write."))
        string out_;

        @(Option(`base`, description: "A bundle imported beside this one: what it holds is left out. Repeatable."))
        string[] base;

        RunExpected!void run()
        {
            import std.file : dirEntries, exists, getcwd, isDir, SpanMode;
            import std.path : buildPath;

            import sparkles.build_graph.execute : storeEntries;
            import store_bundle : exportBundle, layoutDirectory;

            if (!out_.length)
                return failRun("ci cache export needs --out DIR", 2);
            // What an earlier export left there would pass for this one's.
            if (out_.exists && (!out_.isDir || !dirEntries(out_, SpanMode.shallow).empty))
                return failRun(out_ ~ " is not an empty directory", 2);
            const store = layoutDirectory(buildPath(storeDirectory(), "build"));
            return bundleOutcome("exported",
                exportBundle(store, storeEntries(storeDirectory()), since * 1_000_000_000, getcwd, out_, base));
        }
    }

    @(Command("import",
        shortDescription: "Add a bundle's results to the store (BGS14)",
        description: "Adds each result of the bundle the store lacks, once its outputs hash to its record.",
    ))
    struct Import
    {
        @(Argument("bundle", description: "The bundle's directory."))
        string bundle;

        RunExpected!void run()
        {
            import std.path : buildPath;

            import store_bundle : importBundle, layoutDirectory;

            return bundleOutcome("imported",
                importBundle(bundle, layoutDirectory(buildPath(storeDirectory(), "build"))));
        }
    }

    @(Command("gc",
        shortDescription: "Collect the store's abandoned staging, leases and older layouts, then evict",
        description: "Collects what crashed builders left (staging entries, dead leases) and the "
        ~ "directories of older store layouts unused for a week, then evicts the least recently used "
        ~ "results down to --bound bytes (default 20 GiB), freeing their bytes (BGS5, BGS10).",
    ))
    struct Gc
    {
        @(Option(`bound`, description: "Evict down to this many result bytes (default 20 GiB)."))
        string bound;

        RunExpected!void run()
        {
            import graph_driver : layoutIdle, pruneLayoutsOp;

            auto collected = storeCommand("gc");
            if (collected.hasError)
                return collected;
            // BGS10: the older layouts idle a week, or SPARKLES_STORE_LAYOUT_IDLE.
            auto pruned = storeCommand(pruneLayoutsOp(layoutIdle()));
            if (pruned.hasError)
                return pruned;
            // `reclaim`: the results it evicts leave `trash/` too, so one gc
            // frees their bytes.
            return storeCommand(bound.length ? "reclaim=" ~ bound : "reclaim");
        }
    }

    @(Command("prune-layouts",
        shortDescription: "Remove the store's older layouts unused for a while (BGS10)",
        description: "Removes the directories of older store layouts, which other revisions of ci use, "
        ~ "once unused for --older-than (default 7d; 0 for any), never one used within the last hour "
        ~ "unless --force. One a live process holds stays. Runs do this on their own for layouts "
        ~ "idle a week (SPARKLES_STORE_LAYOUT_IDLE overrides it).",
    ))
    struct PruneLayouts
    {
        @(Option(`older-than`, description: "Idle at least this long: <n>d, <n>h, <n>m, <n>s or 0 (default 7d)."))
        string olderThan;

        @(Option(`force`, description: "Remove a layout used within the last hour too (still not a held one)."))
        bool force;

        RunExpected!void run()
        {
            import std.array : replace;
            import graph_driver : parseAge, pruneLayoutsOp;

            if (olderThan.length && parseAge(olderThan).isNull)
                return failRun("--older-than takes <n>d, <n>h, <n>m, <n>s or 0: " ~ olderThan, 2);
            const op = pruneLayoutsOp(olderThan);
            return storeCommand(force ? op.replace("prune-layouts", "prune-layouts-force") : op);
        }
    }

    @(Command("verify",
        shortDescription: "Check stored results, or re-execute a sample of a run's (CIC13)",
        description: "Rehashes every stored result's outputs against its record, removing a corrupt "
        ~ "one (BGS6). With --rerun, re-executes a sample of the last `ci test` run's cacheable "
        ~ "actions with their lookups bypassed, into a private store, and fails naming each whose "
        ~ "outputs differ from its stored result, which it removes (BGS9, CIC13).",
    ))
    struct Verify
    {
        @(Option(`rerun`, description: "Re-execute a sample of the last run's actions and compare (BGS9)."))
        bool rerun;

        @(Option(`determinism-sample`,
            description: "With --rerun: how many compiles, and how many other actions, to check (default 4)."))
        string determinismSample;

        @(Option(`task`, description: "With --rerun: check these tasks instead of the sample."))
        string[] tasks;

        @(Option(`jobs`, description: "With --rerun: the weighted units its actions run in at once (default: one per processor)."))
        string jobs;

        @(Option(`record`, description: "With --rerun: the run to re-plan, a record of its own in place of the cache's last one."))
        string record;

        @(Option(`suspects`, description: "With --rerun: a file for the keys of differing results that a live lease kept."))
        string suspects;

        RunExpected!void run()
        {
            import graph_driver : rerunCheck;

            if (!rerun)
                return determinismSample.length || tasks.length || jobs.length || record.length || suspects.length
                    ? failRun("--determinism-sample, --task, --jobs, --record and --suspects need --rerun", 2) : storeCommand("verify");
            const n = determinismSample.length ? parseCapacity(determinismSample) : 4;
            if (!n)
                return failRun("--determinism-sample takes a positive count", 2);
            auto writer = stdoutWriter();
            const capacity = jobs.length ? parseCapacity(jobs) : 0;
            if (jobs.length && !capacity)
                return failRun("--jobs takes a positive count", 2);
            const status = rerunCheck(detectRepoRoot(), storeDirectory(), n, tasks, writer, capacity, record,
                suspects);
            return status == 0 ? ranOk() : failRun("ci cache verify --rerun found a difference", status);
        }
    }

    @(Command("remove",
        shortDescription: "Remove stored results by key, task, package or toolchain (BGS7)",
    ))
    struct Remove
    {
        @(Option(`key`, description: "Results with these result keys."))
        string[] keys;
        @(Option(`task`, description: "The results of these tasks."))
        string[] tasks;
        @(Option(`package`, description: "The results of these packages' actions."))
        string[] packages;
        @(Option(`toolchain`, description: "The results built by this toolchain identity."))
        string toolchain;

        RunExpected!void run()
        {
            string[] ops;
            foreach (k; keys)
                ops ~= "remove-key=" ~ k;
            foreach (t; tasks)
                ops ~= "remove-task=" ~ t;
            foreach (p; packages)
                ops ~= "remove-package=" ~ p;
            if (toolchain.length)
                ops ~= "remove-toolchain=" ~ toolchain;
            if (!ops.length)
                return failRun("ci cache remove needs --key, --task, --package or --toolchain", 2);
            foreach (op; ops)
            {
                auto removed = storeCommand(op);
                if (removed.hasError)
                    return removed;
            }
            return ranOk();
        }
    }

    @(Command("replace",
        shortDescription: "Execute tasks with their lookups bypassed, replacing their results (BGS7)",
    ))
    struct Replace
    {
        @(Argument("tasks", description: "Each task by id, or by a prefix only one id has."))
        string[] tasks;

        RunExpected!void run()
        {
            import graph_driver : replaceTask;

            if (!tasks.length)
                return failRun("ci cache replace needs a task", 2);
            auto writer = stdoutWriter();
            foreach (task; tasks)
            {
                const status = replaceTask(detectRepoRoot(), storeDirectory(), task, writer);
                if (status != 0)
                    return failRun("ci cache replace " ~ task ~ " failed", status);
            }
            return ranOk();
        }
    }

    @(Command("explain",
        shortDescription: "Whether a task and each action it needs would hit the store, and why not (BGS8)",
    ))
    struct Explain
    {
        @(Argument("task", description: "The task: its id, a prefix of one, or its handle, a key prefix with the kind and leg "
            ~ "(compile:b70e70, as `ci test` shows it). The last `ci test`'s selection is planned, else every package."))
        string task;

        RunExpected!void run()
        {
            import graph_driver : explainTask;

            auto writer = stdoutWriter();
            const status = explainTask(detectRepoRoot(), storeDirectory(), task, writer);
            return status == 0 ? ranOk() : failRun("ci cache explain " ~ task ~ " failed", status);
        }
    }

    @(Command("pin-costs",
        shortDescription: "Write the toolchain build plan's cost file (TC23)",
        description: "Each pin's median recorded build time on refs/perf/data, and "
        ~ "ci/pipeline.json's budget.",
    ))
    struct PinCosts
    {
        @(Argument("file", description: "Where to write the cost file."))
        string file;

        @(Flatten) HistoryOptions history;

        RunExpected!void run() => runOneNode("cache-pin-costs", TaskKind.rewrite,
            () => runWritePinCosts(file, history.historyRemote));
    }

    @(Command("gc-r2",
        shortDescription: "Garbage-collect the R2 binary cache",
        description: "Keeps the gc-roots of the trees of HEAD's last --keep-commits first-parent "
        ~ "commits, everything younger than --grace-days, and their closures; deletes the rest. "
        ~ "Reads R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, R2_ACCOUNT_ID and R2_BUCKET.",
    ))
    struct GcR2
    {
        @(Option(`keep-commits`, description: "How many of HEAD's first-parent commits keep their roots (default 30)."))
        int keepCommits = 30;

        @(Option(`grace-days`, description: "Objects younger than this many days are kept, with their closures (default 14)."))
        int graceDays = 14;

        @(Option(`no-delete`, description: "Report what would be deleted without deleting it."))
        bool noDelete;

        RunExpected!void run()
        {
            if (keepCommits <= 0 || graceDays < 0)
                return failRun("--keep-commits must be positive and --grace-days not negative");
            return runOneNode("cache-gc-r2", TaskKind.fetch,
                () => runGcR2Command(keepCommits, graceDays, dryRun: noDelete));
        }
    }
}

@(Command("host", shortDescription: "The Linux-on-macOS hosts --host-system uses"))
struct HostCommand
{
    @(Command("probe", shortDescription: "Report which Linux-on-macOS backends are available"))
    struct Probe
    {
        RunExpected!void run()
        {
            import linux_host : runLinuxHostProbe;

            return runOneNode("host-probe", TaskKind.scan, () => runLinuxHostProbe());
        }
    }
}

@(Command("host-run",
    shortDescription: "Run a heavy command in the agents' shared memory slice, once it has room",
    description: "Waits, first come first served with every other host-run, until "
    ~ "sparkles-agents.slice has --mem free beyond what the commands started just before it asked "
    ~ "for, saying why every 30 seconds, then runs the command after -- in a scope of the slice "
    ~ "with --mem as its MemoryMax and no swap. Exits with the command's status. Set the slice "
    ~ "up once with: systemctl --user set-property sparkles-agents.slice MemoryMax=18G "
    ~ "MemoryHigh=17G MemorySwapMax=0. Linux under systemd only.",
))
struct HostRunCommand
{
    @(Option(`mem`, placeholder: "SIZE",
        description: "The memory the command needs and is limited to: a byte count (K, M, G or T suffix) "
        ~ "or a percentage of total memory."))
    string mem;

    @(Option(`name`, description: "What the status lines and the scope's unit call the command "
        ~ "(default: the program's name)."))
    string name;

    @(Option(`grace`, placeholder: "SECONDS",
        description: "How long, at most, a started command's request stays reserved while its "
        ~ "scope's charge has not reached it (default 30)."))
    string grace;

    @(Argument("command", optional: true, rest: true, description: "The command to run, after --."))
    string[] command;

    RunExpected!void run()
    {
        import std.array : replace;
        import run_scope : memoryLimits;
        import sparkles.base.hw_caps : hwMemoryBytes;

        if (!command.length)
            return failRun("ci host-run needs a command after --", 2);
        if (!mem.length || mem == "none")
            return failRun("ci host-run needs --mem SIZE: the memory the command may use", 2);
        const limits = memoryLimits(mem, hwMemoryBytes());
        if (limits.hasError)
            return failRun(limits.error.replace("--memory-max", "--mem"), 2);
        version (linux)
        {
            import core.time : seconds;
            import std.conv : to;
            import host_run : HostRunOptions, hostRun;

            auto o = HostRunOptions(limits.value.max, name);
            if (grace.length)
            {
                try
                    o.grace = grace.to!uint.seconds;
                catch (Exception)
                    return failRun("--grace takes a number of seconds: " ~ grace, 2);
            }
            const status = hostRun(command, o);
            return status == 0 ? ranOk() : failRun(text("ci host-run: ", command[0], " exited with status ", status),
                status);
        }
        else
            return failRun("ci host-run runs on Linux under systemd only", 2);
    }
}

@(Command("slow-tests", shortDescription: "The @slow unittests"))
struct SlowTestsCommand
{
    @(Command("list",
        shortDescription: "Print the @slow unittests as the slow-tests job's JSON matrix",
        description: "Also appended to $GITHUB_OUTPUT as `matrix`.",
    ))
    struct List
    {
        RunExpected!void run() => runOneNode("slow-tests-list", TaskKind.scan, () => runListSlowTestsMode());
    }
}

@(Command("gc-report",
    shortDescription: "Summarize a GC recording",
    description: "Summarizes a recording of sparkles.profiling.gc_sampler (a run with "
    ~ "SPARKLES_GC_SAMPLES=FILE and --DRT-gcopt=gc:sampler): the bytes allocated by site and "
    ~ "inclusively by function, the pauses, and what stayed live, scanned or not.",
))
struct GcReportCommand
{
    @(Argument("recording", description: "The recording to summarize."))
    string recording;

    @(Option(`baseline`,
        description: "A shorter recording of the same scenario to subtract, leaving the steady "
        ~ "cost (a 1200-frame drag minus a 200-frame one)."))
    string baseline;

    @(Option(`top`, description: "The rows each table shows (default 25)."))
    size_t top = 25;

    RunExpected!void run()
    {
        import gc_report : runGcReport;

        return runGcReport(recording, baseline, top);
    }
}

// === ci perf ===

@(Command("perf", shortDescription: "Run records and the refs/perf/data history"))
struct PerfCommand
{
    @(Command("record",
        shortDescription: "Run a command and record it as a task of a run record",
        description: "Runs the command after -- and records it as the task, with its wall time "
        ~ "and outcome (OD21): a step ci does not run itself, such as a toolchain pin build. "
        ~ "Exits with the command's status.",
    ))
    struct Record
    {
        @(Argument("task", description: "The task's id, such as pin-build:<pin>."))
        string task;

        @(Argument("command", optional: true, rest: true, description: "The command to run, after --."))
        string[] command;

        @(Option(`placement`, description: "The placement this run belongs to."))
        string placement;

        @(Option(`shard`, description: "With --placement: the shard, as K/N."))
        string shard;

        RunExpected!void run()
        {
            if (!command.length)
                return failRun("ci perf record needs a command after --", 2);
            return runRecordTask(task, command, placement, shard);
        }
    }

    @(Command("push",
        shortDescription: "Append this machine's run records to refs/perf/data (OBH6)",
        description: "Signed with --signing-key or git's user.signingkey. A record of a dirty "
        ~ "tree needs --allow-dirty.",
    ))
    struct Push
    {
        @(Option(`allow-dirty`, description: "Push records of a dirty tree too."))
        bool allowDirty;

        @(Flatten) SigningOptions signing;
        @(Flatten) HistoryOptions history;

        RunExpected!void run() => runPerfPushCommand(allowDirty, signing.signingKey, history.historyRemote);
    }

    @(Command("import",
        shortDescription: "Build run records from a GitHub Actions run's test job logs",
        description: "With gh, as origin `imported`, for `ci perf push` to publish: seeds the history.",
    ))
    struct Import
    {
        @(Argument("run", description: "The GitHub Actions run id."))
        string runId;

        @(Option(`r|repo`, description: "The repository as owner/repo."))
        string repo;

        RunExpected!void run()
        {
            if (!repo.length)
                return failRun("ci perf import needs --repo owner/repo", 2);
            return runPerfImportCommand(runId, repo);
        }
    }

    @(Command("append",
        shortDescription: "Append a CI run's downloaded records to refs/perf/data (OBH4)",
        description: "The identity and --run-date come from the provider's API, never from the records.",
    ))
    struct Append
    {
        @(Option(`records`, description: "The directory the records were downloaded to."))
        string records;

        @(Option(`run-id`, description: "The run whose records these are."))
        string runId;

        @(Option(`run-attempt`, description: "That run's latest attempt."))
        string runAttempt = "1";

        @(Option(`run-date`, description: "The run's start date, YYYY-MM-DD, in UTC."))
        string runDate;

        @(Option(`landed-commit`, description: "The commit of main the records describe."))
        string landedCommit;

        @(Flatten) SigningOptions signing;
        @(Flatten) HistoryOptions history;
        /// With `--repo`, the landing's pull request record is appended too (OBJ4).
        @(Flatten) GithubOptions github;

        RunExpected!void run()
        {
            if (!records.length || !runId.length || runDate.length != 10 || landedCommit.length < 12)
                return failRun("ci perf append needs --records, --run-id, --run-date YYYY-MM-DD "
                    ~ "and --landed-commit", 2);
            return runPerfAppendCommand(this);
        }
    }

    @(Command("import-prs",
        shortDescription: "Build the pull request records of merged pull requests (OBQ9)",
        description: "Writes them locally, for `ci perf push` to publish: seeds the history.",
    ))
    struct ImportPrs
    {
        @(Option(`since`, description: "The first merge date, YYYY-MM-DD, in UTC."))
        string since;

        @(Flatten) GithubOptions github;

        RunExpected!void run()
        {
            if (!github.repo.length || since.length != 10)
                return failRun("ci perf import-prs needs --repo owner/repo and --since YYYY-MM-DD", 2);
            return runPerfImportPrsCommand(github, since);
        }
    }

    @(Command("site",
        shortDescription: "Build the dashboard from refs/perf/data (§17)",
        description: "Static pages, built from the verified history only; two builds from one tip are "
        ~ "byte-identical.",
    ))
    struct Site
    {
        @(Option(`o|out`, description: "The directory to write the site to."))
        string out_;

        @(Option(`history-tip`, description: "The history commit to build from (default: the ref's tip)."))
        string historyTip;

        @(Option(`rates`, description: "The runner rates file (default: ci/runner-rates.json)."))
        string rates;

        @(Flatten) HistoryOptions history;

        RunExpected!void run()
        {
            if (!out_.length)
                return failRun("ci perf site needs --out DIR", 2);
            return runPerfSiteCommand(this);
        }
    }
}

// === Entry ===

/// Rewrites bare `--dry-run` (before `--`) on `build`/`test`/`run` subcommands
/// into `--dry-run=plan` so both `--dry-run` and `--dry-run=explain` parse cleanly.
string[] normalizeDryRunArgs(const string[] args) @safe pure nothrow
{
    import std.algorithm.searching : startsWith;

    // Global options that take a separate value argument.
    static bool isGlobalValueOpt(string a) @safe pure nothrow @nogc
        => a == "--cache-dir" || a == "--log-level" || a == "-L" || a == "--root";

    // Subcommand options on build/test/run that take a separate value argument.
    static bool isSubcmdValueOpt(string a) @safe pure nothrow @nogc
        => a == "-c" || a == "--config" || a == "-b" || a == "--build"
        || a == "--compiler" || a == "-j" || a == "--jobs"
        || a == "--output" || a == "--into" || a == "--from"
        || a == "--host" || a == "--sanitize" || a == "--require-cached"
        || a == "--cache-dir" || a == "--log-level" || a == "-L" || a == "--root";

    // Find the first non-option subcommand token (skipping global flags and their values).
    string subcmd;
    size_t subcmdIdx = size_t.max;
    for (size_t i = 1; i < args.length; ++i)
    {
        const a = args[i];
        if (a == "--")
            break;
        if (isGlobalValueOpt(a))
        {
            ++i; // skip separate option value
            continue;
        }
        if (!a.startsWith("-"))
        {
            subcmd = a;
            subcmdIdx = i;
            break;
        }
    }
    if (subcmd != "build" && subcmd != "test" && subcmd != "run")
        return args.dup;

    string[] outArgs;
    outArgs.reserve(args.length);
    bool pastDashes;
    bool skipNextValue;
    foreach (i, a; args)
    {
        if (i == 0 || i <= subcmdIdx || pastDashes)
        {
            outArgs ~= a;
            continue;
        }
        if (skipNextValue)
        {
            skipNextValue = false;
            outArgs ~= a;
            continue;
        }
        if (a == "--")
        {
            pastDashes = true;
            outArgs ~= a;
            continue;
        }
        if (isSubcmdValueOpt(a))
            skipNextValue = true;
        outArgs ~= (a == "--dry-run") ? "--dry-run=plan" : a;
    }
    return outArgs;
}

/// `ci`'s `main`: parse the command line and run the command it names.
int ciMain(string[] args)
{
    // Installed before parsing, so a slow parse still has a timestamped
    // breadcrumb; `--log-level` applies once the options are in.
    installConsole(LogLevel.info);
    programArgs = args;
    auto normalized = normalizeDryRunArgs(args);
    return runCli!Ci(normalized, (ref parsed) {
        setCacheHome(parsed.value.global.cacheDir);
        if (parsed.value.global.logLevel != LogLevel.info)
            applyLogLevel(parsed.value.global.logLevel);
        const shown = redactedArguments(args.length > 1 ? args[1 .. $] : null).join(" ");
        trace(i"ci $(shown)");
        logHostResources();
        return 0;
    });
}

/// Every flag SPEC §2 removed is an unknown option (CIC4).
@("cli.removedFlags.unknown")
@system unittest
{
    static immutable removed = [
        "--test", "-t", "--build", "--test-extracted", "--test-sanitize", "--test-slow",
        "--packages", "--files", "--list-slow-tests", "--coverage", "--example-files", "-x",
        "--verify", "--update", "-u", "--dedup-reference-links", "-d", "--fix-reference-links",
        "-f", "--check-vcs-urls", "--check-docs-sidebar", "--check-glossary", "--check-credits",
        "--check-spec-evidence", "--update-spec-evidence-backlog", "--check-blob-paths",
        "--audit-fences", "--check-wasm-modules", "--stage-docs-wasm", "--build-each-commit",
        "--check-commit-scope", "--seed-dub-cache", "--check-pin-cache", "--linux-host-probe",
        "--mirror-checks", "--ci-stats", "-C", "--report-link-rot", "--watch",
        "--list-placements", "--check-adhoc-sdl", "--check-opaque-recipes", "--check-nix-wasm",
        "--gc-report", "--write-pin-costs", "--gc-r2", "--record-task", "--perf-push",
        "--perf-import-github-run", "--perf-append", "--perf-records", "--perf-run-id",
        "--skip-packages", "--dry-run",
    ];
    foreach (flag; removed)
    {
        const parsed = parseCli!Ci(["ci", flag]);
        assert(!parsed && parsed.error.message == "Unknown option " ~ flag, flag);
    }
    // `-V` was `--verify`; it is core-cli's `--version` now.
    assert(!parseCli!Ci(["ci", "-V"]) && parseCli!Ci(["ci", "-V"]).error.isVersion);
    // A command's own options keep their spelling.
    assert(parseCli!Ci(["ci", "test", "--no-coverage", "--from", "base"]));
    assert(parseCli!Ci(["ci", "commits", "build-each", "--packages", "hue"]));
    assert(parseCli!Ci(["ci", "perf", "record", "t", "--", "sh", "-c", "exit 0"]));
    assert(parseCli!Ci(["ci", "host-run", "--mem", "6G", "--name", "w", "--", "dub", "test", ":wired", "--", "-i", "x"]));
    // `--dry-run` normalization for build/test/run and `ci graph` subcommands.
    assert(normalizeDryRunArgs(["ci", "build", ":base", "--dry-run"])
        == ["ci", "build", ":base", "--dry-run=plan"]);
    assert(normalizeDryRunArgs(["ci", "build", ":base", "--dry-run=explain"])
        == ["ci", "build", ":base", "--dry-run=explain"]);
    assert(normalizeDryRunArgs(["ci", "run", ":hue", "--dry-run", "--", "--dry-run"])
        == ["ci", "run", ":hue", "--dry-run=plan", "--", "--dry-run"]);
    assert(normalizeDryRunArgs(["ci", "--dry-run"]) == ["ci", "--dry-run"]);
    assert(parseCli!Ci(normalizeDryRunArgs(["ci", "build", ":base", "--dry-run"])));
    assert(parseCli!Ci(["ci", "build", ":base", "--dry-run=explain"]));
    assert(parseCli!Ci(["ci", "graph", "deps", ":base", "--why", "reflection", "--format=tree"]));
    assert(parseCli!Ci(["ci", "graph", "plan", ":base", "--for=test", "--only-misses", "--format=critical"]));
}

/// `args` as a trace may show them: the value of every credential option
/// (`--github-token`, `-g`), spaced or joined, replaced by `<token>`.
string[] redactedArguments(const string[] args) @safe pure nothrow
{
    import std.algorithm.searching : startsWith;

    // Every spelling the parser takes: the long name, its `--g` alias, `-g`.
    static immutable credentials = ["--github-token", "--g", "-g"];
    string[] shown;
    bool next;
    foreach (i, a; args)
    {
        // After `--`, the arguments are another program's.
        if (a == "--" && !next)
            return shown ~ args[i .. $].dup;
        if (next)
        {
            shown ~= "<token>";
            next = false;
            continue;
        }
        string joined;
        foreach (c; credentials)
            if (a == c)
                next = true;
            else if (a.startsWith(c ~ "="))
                joined = c ~ "=<token>";
            else if (c == "-g" && a.startsWith("-g") && a.length > 2 && !a.startsWith("--"))
                joined = "-g<token>";
        shown ~= joined.length ? joined : a;
    }
    return shown;
}

@("cli.redactedArguments.credentials")
@safe pure nothrow unittest
{
    assert(redactedArguments(["stats", "--github-token", "ghp_x", "--repo", "o/r"])
        == ["stats", "--github-token", "<token>", "--repo", "o/r"]);
    assert(redactedArguments(["stats", "--github-token=ghp_x"]) == ["stats", "--github-token=<token>"]);
    assert(redactedArguments(["stats", "-g", "ghp_x"]) == ["stats", "-g", "<token>"]);
    assert(redactedArguments(["stats", "-gghp_x"]) == ["stats", "-g<token>"]);
    assert(redactedArguments(["stats", "--g", "ghp_x"]) == ["stats", "--g", "<token>"]);
    assert(redactedArguments(["stats", "--g=ghp_x"]) == ["stats", "--g=<token>"]);
    assert(redactedArguments(["test", "--from", "base"]) == ["test", "--from", "base"]);
    assert(redactedArguments(["perf", "record", "t", "--", "cc", "-g", "x.c"]) == ["perf", "record", "t", "--", "cc", "-g", "x.c"]);
}

@("cli.normalizeDryRunArgs.shortLOption")
@safe unittest
{
    // `-L <level>` takes a value argument and must not be mistaken for a bare flag.
    assert(normalizeDryRunArgs(["ci", "-L", "debug", "build", "--dry-run", ":math"])
        == ["ci", "-L", "debug", "build", "--dry-run=plan", ":math"]);
    assert(normalizeDryRunArgs(["ci", "build", "-L", "debug", "--dry-run", ":math"])
        == ["ci", "build", "-L", "debug", "--dry-run=plan", ":math"]);
}
