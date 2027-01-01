/// `ci test`, `ci slow-tests list` and `ci placements list`: dub's builds and
/// tests of the sub-packages, their coverage, sanitizer, special-mode and slow
/// variants, and the placement of a run's shard.
module commands.test_;

import cache_home : sparklesCache;
import cli : DryRunMode, Sanitizer, SpecialModes, TestCommand, TestOutput, chooseLegs;
import sparkles.build_primitives.task.live_view : Transcript;
import commands.files : detectRepoRoot;
import commands.maintenance : seedDubHome;
import commands.output :
    RunMonitor, displayTestRunSummary, flushStdout, resultFooterRight, resultVerdict,
    streamResultBox, uiWidth;
import commands.toolchain :
    dubTestCommand, mergeEnv, nominalTestThreads,
    resolvedCompiler, sanitizeAsanOptions, sanitizeChildEnv, sanitizeCompilerFlags, sanitizePlatformSupported,
    testBinaryRan, testBuildType, withLdcDflags, withTestArgs;
import sparkles.build_primitives.task.action : EnvEntry;
import core.time : Duration, MonoTime, msecs;
import coverage : collectCoverage, PackageCoverage;
import dub_deps : declaredSubPackageDirectories, subPackageDirectories;
import perf_record : testTaskId;
import perf_run : RunRecorder;
import run_report : RunObserver;
import placements : parseShard;
import placements_run : chooseShard, loadPlacements, PlacementArgs, placementMatrix;
import slow_tests :
    exactNamesPattern, matrixJson, SlowTestJob, slowTestsInListing, slowTestsInSource;
import sparkles.base.logger : error, info, LogDelta, trace, warning;
import sparkles.base.styled_template : styledText;
import sparkles.base.expected : andThen;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;
import sparkles.core_cli.process_utils :
    ChildStdin, executeMonitoredLines, MonitoredLineRange, MonitoredResult, ResourceUsage;
import sparkles.ui.components.header : drawHeader, HeaderProps, HeaderStyle;
import std.algorithm : any, canFind, filter, map, sort;
import std.array : array, join;
import std.conv : text, to;
import std.file : exists, mkdirRecurse, readText, write;
import std.path : baseName, buildPath;
import std.process : environment, execute;
import std.stdio : stderr, stdout, writeln;
import std.algorithm.searching : startsWith;
import std.array : split;
import std.string : endsWith, replace;
import graph_driver : compilerName, GraphRun;
import watch_mode : runWatchMode, WatchAction;

/// `ci test`: the mode its options select.
RunExpected!void runTestCommand(in TestCommand cmd)
{
    if (cmd.dryRun == DryRunMode.off)
        seedDubHome();
    const where = PlacementArgs(cmd.placement, cmd.shard, cmd.historyTip, cmd.history.historyRemote);
    // `--build-only` builds what the same command without it runs, so the
    // run that follows it executes no build action (`--watch` refuses it).
    if (cmd.slow)
        return runSlowTestsMode(cmd.from, cmd.tests, cmd.failFast, cmd.buildOnly);
    if (cmd.specialModes != SpecialModes.off)
        return runExtractedTestsMode(cmd.failFast, cmd.from, where,
            ExtractedModes(
                betterC: cmd.specialModes != SpecialModes.wasm,
                wasm: cmd.specialModes != SpecialModes.betterc), cmd.buildOnly);
    if (cmd.sanitize == Sanitizer.address)
    {
        // ASan and `-cov` both instrument every function, and the listings
        // would describe an ASan build nobody ships while overwriting the
        // plain run's `build/coverage`.
        if (cmd.coverage)
            info(i"coverage is off under --sanitize (ASan and -cov instrumentation do not mix)");
        // The compiler the graph builds with: `$DC`, LDC by default.
        if (compilerName() != "ldc2")
            return failRun("ci test --sanitize address requires LDC (set DC=ldc2)");
        if (!sanitizePlatformSupported())
            return failRun("ci test --sanitize address is Linux-only: nixpkgs LDC has no ASan runtime on Darwin");
        return runTestsOnGraph(cmd.failFast, false, cmd.from, where, cmd.buildOnly, cmd, sanitize: true);
    }
    if (cmd.watch)
        return runWatchMode(WatchAction.test, cmd.failFast);
    return runTestsOnGraph(cmd.failFast, cmd.coverage, cmd.from, where, cmd.buildOnly, cmd);
}

/**
How a test run collects coverage, or that it does not.

`-cov` is not free — every counted line becomes an atomic increment — so this
is one value the test stream carries rather than a flag it re-interprets.

The listings all land in **one** directory and are merged (`merge:1`), which is
what makes them usable afterwards. A run scoped to a single package also emits
listings for every module it compiled, and those read `0% covered` because that
package's tests never exercised them; merging every package's run into one set
replaces those zeroes with the coverage some other package's tests did provide.
`hue --cov` then has a single directory holding one truthful answer per file.
*/
private struct CoverageRun
{
    bool enabled;
    string dir;       /// merged destination, `build/coverage`
    string dflags;    /// extra `$DFLAGS` for the child, empty when none apply

    /// The runtime arguments — the test binary's, so they belong after `--`.
    string[] runtimeArgs() const @safe pure nothrow
        => enabled ? ["--DRT-covopt=merge:1", "--DRT-covopt=dstpath:" ~ dir] : null;

    /// The environment additions for the child.
    const(string[string]) env() const @safe pure nothrow
        => enabled && dflags.length ? ["DFLAGS": dflags] : null;
}


/**
The sub-package paths a test run covers: those `--from` names, in request
order, or every one in `all` when it names none. Names no sub-package has are
returned in `unknown`.
*/
private string[] narrowSubPackages(in string[] all, in string[] requested, out string[] unknown) @safe pure
{
    import each_commit : selectPackages;

    if (requested.length)
        return selectPackages(requested, all, unknown);
    return all.dup;
}

@("ci.narrowSubPackages.requested")
@safe pure
unittest
{
    const all = ["libs/base", "libs/ui", "apps/hue"];
    string[] unknown;
    assert(narrowSubPackages(all, [], unknown) == all);
    assert(narrowSubPackages(all, ["hue", "base"], unknown) == ["apps/hue", "libs/base"],
        "in request order");
    assert(unknown.length == 0);
    narrowSubPackages(all, ["uii"], unknown);
    assert(unknown == ["uii"], "a typo is reported");
}

/// The options of a test run that change what it runs, as its run record's
/// `invocation.options` holds them (observability OBR7): not `--fail-fast`.
private string[] recordedOptions(in string[] requested, bool coverage, string configuration = null,
    string buildType = null, in string[] runnerArguments = null) @safe pure
{
    string[] options;
    if (requested.length)
        options ~= ["--from"] ~ requested.dup;
    if (coverage)
        options ~= "--coverage";
    // E7: what changes the tests run, so a record says it.
    if (configuration.length)
        options ~= ["-c", configuration];
    if (buildType.length)
        options ~= ["-b", buildType];
    if (runnerArguments.length)
        options ~= ["--"] ~ runnerArguments.dup;
    return options;
}

/**
The sub-packages a test run covers ($(LREF narrowSubPackages)). A name no
sub-package has is an error rather than a smaller run: a typo would otherwise
pass having tested nothing.
*/
private bool requestedSubPackages(string repoRoot, in string[] requested, out string[] chosen)
{
    const all = declaredSubPackageDirectories(repoRoot);
    if (all.length == 0)
    {
        error(i"No sub-packages found in dub.sdl");
        return false;
    }
    string[] unknown;
    chosen = narrowSubPackages(all, requested, unknown);
    if (unknown.length)
    {
        error(i"--from: no sub-package named $(unknown.join(", "))");
        return false;
    }
    return true;
}

/**
`ci test` and `ci test --build-only` on the build graph (ci task-DAG M7b): the
selected packages' test roots planned as actions, compiled and linked
against the shared store, and each test leg run through the runner core
(CIC11). A placement chooses the legs and whether coverage is collected
(OD22); each leg's wall time goes to the run record (OD21), and each
coverage test's listings are merged into `build/coverage`.
*/
private RunExpected!void runTestsOnGraph(bool failFast, bool coverage, in string[] requested,
    in PlacementArgs where, bool buildOnly, in TestCommand cmd = TestCommand.init, bool sanitize = false)
{
    import cli : parseCapacity;
    import sparkles.build_graph.execute : RunReporting;
    import sparkles.ci_provider : CiLog, systemEnvironment;

    import core.time : MonoTime;
    import graph_driver : runGraph, RunOptions;
    import sparkles.build_graph.actions : TestLeg;
    import std.datetime.systime : Clock;
    import std.process : thisProcessID;

    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
        return failRun("Could not detect repository root");
    string[] subPackages;
    // §4: selectors, a change set and the closures through the selection
    // algebra (TDS4–TDS8); plain package names as before.
    if (cmd.since.length || cmd.dependencies || cmd.dependents
        || requested.any!(r => r.canFind('/') || r.canFind(':') || r.canFind('*') || r.canFind('?')))
    {
        const why = focusedPackages(repoRoot, cmd, subPackages);
        if (why.length)
            return failRun(why);
    }
    else if (!requestedSubPackages(repoRoot, requested, subPackages))
        return failRun("could not resolve the requested sub-packages");
    if (where.shard.length && !narrowToShard(repoRoot, requested, where, subPackages))
        return failRun("could not narrow the sub-packages to shard " ~ where.shard);
    // A placement chooses its legs and whether it collects coverage (OD22);
    // `--legs` overrides the legs, and without either `-t N` runs alone.
    bool placementSerial, placementParallel, placementSlow;
    if (where.placement.length && !sanitize)
    {
        auto loaded = loadPlacements(repoRoot);
        const p = loaded.hasError ? null : loaded.value.find(where.placement);
        if (p is null)
            return failRun(text(i"$(loaded.hasError ? loaded.error : "ci/pipeline.json has no placement " ~ where.placement)"));
        placementSerial = p.serialLeg;
        placementParallel = p.parallelLeg;
        placementSlow = p.slow;
        if (coverage && !p.coverage)
            trace(i"$(where.placement) collects no coverage; testing without -cov");
        coverage = coverage && p.coverage;
    }
    bool serialLeg, parallelLeg;
    chooseLegs(cmd.legs, where.placement.length && !sanitize, placementSerial, placementParallel,
        serialLeg, parallelLeg);
    // E7: `-b` names the tests' build type, which no `-cov` attempt pairs with.
    if (coverage && cmd.buildType.length)
    {
        if (!cmd.hosts.length) // a host's build collects none anyway
            info(i"coverage is off under -b $(cmd.buildType)");
        coverage = false;
    }
    // CIC1: the capacity in weighted units: `--jobs`, `$SPARKLES_CI_JOBS`,
    // the host's processors.
    const jobs = cmd.jobs.length ? parseCapacity(cmd.jobs)
        : parseCapacity(environment.get("SPARKLES_CI_JOBS", "")) ? parseCapacity(environment.get("SPARKLES_CI_JOBS", ""))
        : 0; // TDM10: the run sizes itself from the host and follows its CPUs; memory is the budget's (TDM18)
    // A leg claims the processors (CIC11), not what their load leaves: the
    // claim is part of the kept plan (BGP2), and the run passes the leg its
    // claim clamped to the capacity as its `-t` (BGA8).
    const parallelN = nominalTestThreads();
    TestLeg[] legs;
    // Sanitize runs one leg, which keeps the `@slow` tests: the `-t 1` leg
    // contrasts with the stack watermark ASan turns off, and the runner sizes
    // ASan workers at 4 MiB (M8).
    if (sanitize)
        legs = [TestLeg(parallelN, false, "sanitize")];
    else
    {
        if (serialLeg)
            legs ~= TestLeg(1, true, "serial");
        // A placement that runs its packages' `@slow` tests runs them once, in
        // the parallel leg (pipeline P11).
        if (parallelLeg)
            legs ~= TestLeg(parallelN, !placementSlow, "parallel");
    }

    const names = subPackages.map!(p => p.baseName).array;
    const cache = sparklesCache();
    const into = buildPath(cache, "runs", text("ci-test-", Clock.currTime.toUnixTime, "-", thisProcessID));
    trace(i"$(names.length) package(s) to $(buildOnly ? "build" : "test") through the build graph; run directory $(into)");

    // A dry run records nothing either, and nor does `--build-only`, which
    // runs no test to record.
    RunRecorder recorder;
    if (!buildOnly)
        recorder = RunRecorder.open(repoRoot, sanitize ? "test --sanitize address" : "test",
            recordedOptions(requested, coverage, cmd.configuration, cmd.buildType,
                cmd.runnerArguments), where.placement, where.shard);
    // Finished once: before the summary on a run that gets one (CIC29), else
    // on the way out.
    const isDryRun = cmd.dryRun != DryRunMode.off;
    bool recorded;
    void finishRecord()
    {
        if (recorded || isDryRun || buildOnly)
            return;
        recorded = true;
        if (const degradation = recorder.finish())
            warning(i"$(degradation)");
    }
    scope (exit)
        finishRecord();

    auto reporting = RunReporting(interlaced: cmd.interlaced, timings: true, dryRun: isDryRun,
        traceAdmission: cmd.traceAdmission,
        ci: CiLog.detect(&systemEnvironment));
    // CIC29: the run's summary, gathered from its events.
    import sparkles.build_primitives.task.graph : TaskGraph;
    import sparkles.build_primitives.task.model : TaskIndex;
    import task.reporter_status : taskName;

    RunObserver observer;
    if (!isDryRun)
        reporting.observer = (const(TaskGraph)* graph) {
            observer = new RunObserver(graph, (TaskIndex t) @safe => taskName(*graph, t));
            return cast(Transcript) observer;
        };
    // CIC19: status lines through the console, and (TDO8) a live view
    // beneath them on a terminal outside CI; or the plain transcript.
    const statusLines = cmd.output != TestOutput.plain;
    if (statusLines && !isDryRun)
    {
        import console : consoleColour;
        import sparkles.base.term_caps : isTerminal, StdStream, terminalSize;
        import sparkles.build_primitives.task.graph : TaskGraph;
        import sparkles.ci_provider : CiProvider;
        import task.reporter_live : LiveOptions, liveViewWanted, stdoutLiveView;
        import task.reporter_status : StatusOptions, StatusTranscript;

        const ci = reporting.ci;
        const verb = buildOnly ? "Building" : "Testing";
        const colour = consoleColour();
        import core.time : seconds;
        import task.admission_line : HostFree;

        const live = cmd.output != TestOutput.lines && liveViewWanted(cmd.output == TestOutput.live, false,
            isTerminal() && isTerminal(StdStream.stderr), ci.provider != CiProvider.none);
        // CIC28: the admission line, beneath the live view's tally, or now
        // and then as a status line.
        auto free = HostFree(hostFreeReader(cache, into));
        auto status = StatusOptions(verb: verb, packages: names.dup, ci: ci, colour: colour, table: cmd.table,
            width: terminalSize(StdStream.stderr).width, admissionEvery: live ? Duration.zero : 30.seconds,
            hostFree: free);
        reporting.transcript = (const(TaskGraph)* graph) => cast(Transcript) new StatusTranscript(graph, status);
        if (live)
        {
            auto options = LiveOptions(timeline: cmd.timeline);
            options.hostFree = free;
            reporting.live = stdoutLiveView(options);
        }
    }
    // `--host`: each package's default configuration for each host (BGH2),
    // in place of its test root.
    string[][string] hostApplications;
    foreach (host; cmd.hosts)
        hostApplications[host] = names.dup;
    // E7: what follows `--` goes to each selected package's runner.
    string[][string] runnerArguments;
    if (cmd.runnerArguments.length)
        foreach (n; names)
            runnerArguments["sparkles:" ~ n] = cmd.runnerArguments.dup;
    // CIC12 under a dry run, or `--dry-run=explain`: check the store read-only
    // via BGS8's explain, which executes and writes nothing.
    if (isDryRun && (cmd.requireCached.length || cmd.dryRun == DryRunMode.explain))
    {
        import std.algorithm.searching : findSplit, startsWith;
        auto e = runGraph(repoRoot, null, RunOptions(into: into, cache: cache,
            packages: cmd.hosts.length ? null : names.dup, hostApplications: hostApplications, legs: legs,
            coverage: coverage, buildOnly: buildOnly, explain: true, reusePlan: true, jobs: jobs,
            extraFlags: sanitize ? [sanitizeCompilerFlags] : null,
            runtimeEnvironment: sanitize ? [EnvEntry("ASAN_OPTIONS", sanitizeAsanOptions)] : null,
            testConfiguration: cmd.configuration, testBuildType: cmd.buildType));
        if (e.error.length)
            return failRun(e.error);
        if (e.exitCode != 0 && e.stats.explained.length == 0)
            return failRun(text("test: explain failed with exit status ", e.exitCode), e.exitCode);
        if (cmd.requireCached.length)
        {
            bool[string] reusedOk;
            bool[string] seenId;
            size_t failing;
            foreach (line; e.stats.explained)
            {
                const sp = line.findSplit(": ");
                const tid = sp[0];
                const verdict = sp[1].length ? sp[2] : line;
                const kind = tid.split(":")[0];
                seenId[tid] = true;
                const cachedSuccess = (verdict.startsWith("hit") && !verdict.canFind("a failure with status"))
                    || verdict.startsWith("served from its digest record");
                if (cachedSuccess)
                    reusedOk[tid] = true;
                else if (cmd.requireCached.canFind(kind))
                {
                    writeln("would fail (--require-cached ", kind, "): ", line);
                    ++failing;
                }
            }
            const unneeded = unneededUnvisited(e.plan.graph.edges, seenId, reusedOk);
            size_t blockedReq;
            foreach (ref act; e.plan.graph.actions)
            {
                const tid = act.id.text;
                const kind = tid.split(":")[0];
                if (cmd.requireCached.canFind(kind) && tid !in seenId && tid !in unneeded)
                {
                    writeln("blocked (--require-cached ", kind, "): ", tid, " (upstream miss or failure)");
                    ++blockedReq;
                    ++failing;
                }
            }
            writeln(failing, " action(s) would fail under --require-cached ", cmd.requireCached.join(" "),
                blockedReq ? text(" (", blockedReq, " blocked by upstream misses)") : "");
            return ranOk();
        }
        size_t hits, misses;
        bool[string] seenId;
        bool[string] reusedOk;
        foreach (line; e.stats.explained)
        {
            const sp = line.findSplit(": ");
            const tid = sp[0];
            const verdict = sp[1].length ? sp[2] : line;
            seenId[tid] = true;
            const cached = (verdict.startsWith("hit") && !verdict.canFind("a failure with status"))
                || verdict.startsWith("served from its digest record");
            if (cached)
            {
                reusedOk[tid] = true;
                ++hits;
            }
            else
                ++misses;
            writeln(cached ? "  reuse  " : "  run    ", line);
        }
        const unneeded = unneededUnvisited(e.plan.graph.edges, seenId, reusedOk);
        size_t blocked;
        foreach (ref act; e.plan.graph.actions)
        {
            const tid = act.id.text;
            if (tid !in seenId && tid !in unneeded)
                ++blocked;
        }
        const total = e.plan.graph.actions.length;
        if (blocked && unneeded.length)
            writeln(total, " action(s): ", hits, " cached, ", misses, " would run, ",
                blocked, " blocked by upstream misses, ", unneeded.length, " unneeded");
        else if (blocked)
            writeln(total, " action(s): ", hits, " cached, ", misses, " would run, ",
                blocked, " blocked by upstream misses");
        else if (unneeded.length)
            writeln(total, " action(s): ", hits, " cached, ", misses, " would run, ",
                unneeded.length, " unneeded");
        else
            writeln(total, " action(s): ", hits, " cached, ", misses, " would run");
        return ranOk();
    }
    // CIC11: only packages whose parallel leg also runs slow tests need
    // the extra time under coverage.
    string[] slowPackages;
    if (coverage && placementSlow && parallelLeg && names.length)
    {
        auto slow = slowTestSelection(repoRoot, names, null);
        if (slow.hasError)
            return failRun(slow.error.message, slow.error.exitCode);
        slowPackages = slow.value.packages;
    }
    auto g = runGraph(repoRoot, null, RunOptions(into: into, cache: cache, runnerCore: true,
        packages: cmd.hosts.length ? null : names.dup, hostApplications: hostApplications,
        legs: legs, coverage: coverage, buildOnly: buildOnly, failFast: failFast, echo: true, jobs: jobs,
        reporting: reporting, requireCached: cmd.requireCached.dup, announcePlan: statusLines,
        extraFlags: sanitize ? [sanitizeCompilerFlags] : null,
        runtimeEnvironment: sanitize ? [EnvEntry("ASAN_OPTIONS", sanitizeAsanOptions)] : null,
        reusePlan: true, slowPackages: slowPackages,
        testConfiguration: cmd.configuration, testBuildType: cmd.buildType, testArguments: runnerArguments,
        narrowed: runnerArguments.keys));
    // CIC29: what follows the run is its records and its coverage.
    const ran = MonoTime.currTime;
    if (isDryRun)
        return g.error.length ? failRun(g.error) : ranOk();
    if (g.error.length)
        return failRun(g.error);

    // OD21: each leg's wall time, under the record's task id.
    string[] failedPackages;
    foreach (task, wall; g.stats.wallTimes)
    {
        if (!task.startsWith("test:"))
            continue;
        const parts = task.split(":");
        const pkg = parts.length > 1 ? parts[1].replace("sparkles.", "") : task;
        const serial = task.endsWith(":serial");
        const ok = g.stats.succeeded.get(task, false);
        const began = g.stats.startedAt.get(task, MonoTime.init);
        recorder.add(testTaskId(pkg, sanitize ? "sanitize" : "unittest", serial), ok, began, began + wall);
        if (!ok && !failedPackages.canFind(pkg))
            failedPackages ~= pkg;
    }
    const merging = MonoTime.currTime;
    if (coverage && !buildOnly)
        mergeCoverage(repoRoot, g, failedPackages, subPackages);
    g.phases.coverage = MonoTime.currTime - merging;
    // What `ci cache verify --rerun` checks (CIC13).
    {
        import graph_driver : LastRun, recordLastRun;

        recordLastRun(cache, LastRun(names.dup, cmd.hosts.dup, legs, coverage, buildOnly, g.stats.resultKeys.dup,
            sanitize ? [sanitizeCompilerFlags] : null,
            sanitize ? [EnvEntry("ASAN_OPTIONS", sanitizeAsanOptions)] : null,
            cmd.configuration, cmd.buildType));
    }
    // CIC29: where the run's time went, what it reused, what held it back.
    finishRecord();
    reportRun(g, observer, cache, statusLines, ran);
    // The status lines have said what failed.
    if (g.exitCode != 0 && statusLines)
        return failRun("");
    if (g.exitCode != 0)
        return failRun(failedPackages.length ? text(failedPackages.length, " test package(s) failed: ",
            failedPackages.join(", ")) : text("the build graph's run failed (exit ", g.exitCode, ")"));
    return ranOk();
}

// The bytes free to this user on the file system holding `path`, or on its
// deepest existing ancestor's; `AdmissionView.unknown` when none can be read.
private ulong freeBytes(string path) @safe
{
    import task.admission_line : AdmissionView;

    version (Posix)
    {
        import core.sys.posix.sys.statvfs : statvfs, statvfs_t;
        import std.path : dirName;
        import std.string : toStringz;

        for (string at = path; at.length; at = at.dirName)
        {
            statvfs_t vs;
            const z = at.toStringz;
            if ((() @trusted => statvfs(z, &vs))() == 0)
            {
                import core.checkedint : mulu;

                bool over;
                const free = mulu(cast(ulong) vs.f_bavail, cast(ulong) (vs.f_frsize ? vs.f_frsize : vs.f_bsize), over);
                return over ? ulong.max - 1 : free;
            }
            if (at == at.dirName)
                break;
        }
    }
    return AdmissionView.unknown;
}

// CIC28: what the admission line reads of the host: the memory available to
// the run (its bounding cgroup's, CIC23) and the free space of the store's
// file system. Null where neither can be read.
private void delegate(out ulong memory, out ulong disk) @safe hostFreeReader(string cache, string into)
{
    version (linux)
    {
        import run_resources : RunWatch;
        import run_scope : limitingCgroup;

        // Made at the first read: a run without a line to show reads nothing.
        RunWatch watch;
        return (out ulong memory, out ulong disk) @safe {
            if (watch is null)
                watch = new RunWatch(cache, cache, into, (() @trusted => limitingCgroup())());
            memory = watch.available();
            disk = freeBytes(cache);
        };
    }
    else
        return null;
}

/**
The run's summary (CIC29): the phases `g` timed and the startup and total
around them, what `observer` gathered of the run's events, its disks and its
peak memory. Kept as `summary.json` in the run directory and as the cache's
last summary (`runs/last-summary-<format>.json`), and with `lines` written as
status lines beneath the run's own.
*/
private void reportRun(ref GraphRun g, RunObserver observer, string cache, bool lines, MonoTime ran)
{
    import run_report : RunSummary, summaryJson, writeSummaryLines;
    import sparkles.base.logger : status;
    import sparkles.base.status_line : plain, StatusSpan, Tone;
    import std.file : remove, rename;
    import std.process : thisProcessID;

    // A run whose events did not end, or whose observer was let go, has no
    // whole summary to give.
    if (observer is null || !observer.complete)
        return;
    const now = MonoTime.currTime;
    // The driver's counts and times (CIC29): it knows what the events cannot.
    RunSummary s = observer.summarize(&g.stats);
    s.exitCode = g.exitCode;
    s.phases = g.phases;
    // The records: each leg's, the last run's; the coverage merge between.
    const after = now - ran;
    s.phases.records = after > g.phases.coverage ? after - g.phases.coverage : Duration.zero;
    // Startup was read as planning began; the rest is this process's clock.
    s.phases.total = g.phases.startup + (now - g.began);
    s.disks = g.disks.dup;
    // Read last, so the merge and the records are under it too.
    {
        import graph_driver : runMemoryPeak;

        s.memoryMeasuredPeak = runMemoryPeak();
    }
    const json = summaryJson(s);
    // Best effort: a summary that cannot be kept changes no result.
    try
    {
        if (exists(g.into))
            write(buildPath(g.into, "summary.json"), json);
        const runs = buildPath(cache, "runs");
        mkdirRecurse(runs);
        const last = buildPath(runs, text("last-summary-", RunSummary.format, ".json"));
        const staging = text(last, ".", thisProcessID);
        scope (failure)
            if (exists(staging))
                remove(staging);
        write(staging, json);
        rename(staging, last);
    }
    catch (Exception e)
        warning(i"the run's summary was not kept: $(e.msg)");
    if (lines)
        writeSummaryLines(s, (string verb, scope const(char)[] text) @safe {
            const StatusSpan[1] spans = [plain(text.idup)];
            status(verb, Tone.info, spans[]);
        });
}

/**
The packages `cmd`'s selectors choose (ci task-DAG §4): `--from` selectors and
globs, `--since`'s change set judged by the packages' claims (CIC5), and the
dependency and dependent closures, as the directories the root recipe names.
A package outside this host's platforms is left out. The error, or null.
*/
private string focusedPackages(string repoRoot, in TestCommand cmd, out string[] directories)
{
    import repository_inputs : repositoryFocus;
    import sparkles.build_primitives.dub_manifest : hostPlatformTokens;
    import sparkles.build_primitives.resolve.configure : processEnvironment;
    import sparkles.build_primitives.workspace.package_graph : RecipeRole;
    import sparkles.build_primitives.workspace.select : planPackages;
    import watch_mode : hostBuildPlatform, registrySources;

    auto options = repositoryFocus(hostBuildPlatform(), registrySources(repoRoot), processEnvironment());
    options.from = cmd.from;
    options.since = cmd.since.length > 0;
    options.sinceRef = cmd.since;
    options.dependencies = cmd.dependencies;
    options.dependents = cmd.dependents;
    // A test run's selection, `--build-only`'s too: it builds what that run
    // tests. Only `--host` builds default configurations.
    auto planned = planPackages(repoRoot, cmd.hosts.length ? RecipeRole.build : RecipeRole.test, options,
        hostPlatformTokens());
    if (planned.hasError)
        return text("selection: ", planned.error.detail);
    // With `--host`, a package this host cannot run (`platforms "wasi"`) is
    // still selected: planning resolves it for each requested host (BGH2).
    foreach (ref p; planned.value.selection.packages)
        if (!p.platformSkipped || cmd.hosts.length)
            directories ~= planned.value.graph.packages[p.graphIndex].path;
    if (!directories.length)
        return "the selection holds no package that runs on this host";
    trace(i"selected $(directories.length) package(s): $(directories.map!(d => d.baseName).join(", "))");
    return null;
}

/**
Merges each coverage test's listings beneath the run's `out` into
`build/coverage`, published whole (CIC7): merged into a sibling directory,
which then replaces the old one by rename. Each test wrote its own
directory, so no two share a destination, and summing is commutative, so
the merge is deterministic. A package whose coverage build failed but
whose plain fallback passed is `Degraded(noCoverage)`: reported as
uncovered, not failed.
*/
private void mergeCoverage(string repoRoot, ref const GraphRun g, in string[] failedPackages,
    in string[] subPackages)
{
    import coverage : mergeListings;
    import std.file : dirEntries, rename, rmdirRecurse, SpanMode;
    import std.process : thisProcessID;
    import std.sumtype : match;
    import sparkles.build_graph.actions : ActionKind;
    import sparkles.build_primitives.task.action : ProcessAction;

    // CIC7's classification, from what each package's tests did.
    bool[string] covered, plainPassed;
    foreach (ref a; g.plan.graph.actions)
    {
        if (a.kind != ActionKind.test || !g.stats.succeeded.get(a.id.text, false))
            continue;
        const parts = a.id.text.split(":");
        const pkg = parts.length > 1 ? parts[1].replace("sparkles.", "") : a.id.text;
        const withCoverage = a.action.match!((ref const ProcessAction p) => p.argv.any!(x => x.startsWith("--DRT-covopt=")),
            (ref const _) => false);
        (withCoverage ? covered : plainPassed)[pkg] = true;
    }
    string[] uncovered;
    foreach (pkg, _; plainPassed)
        if (pkg !in covered)
            uncovered ~= pkg;
    uncovered.sort();

    CoverageRun cov = {enabled: true, dir: buildPath(repoRoot, "build", "coverage")};
    const staging = text(cov.dir, ".", thisProcessID);
    if (staging.exists)
        staging.rmdirRecurse;
    staging.mkdirRecurse;
    const outs = buildPath(g.into, "out");
    size_t apart;
    if (outs.exists)
        foreach (e; dirEntries(outs, "*.lst", SpanMode.depth))
        {
            // The generated test root is each package's own module.
            if (e.name.baseName.startsWith("generated-"))
                continue;
            const dest = buildPath(staging, e.name.baseName);
            const listing = readText(e.name);
            if (!dest.exists)
                write(dest, listing);
            else if (const merged = mergeListings(readText(dest), listing))
                write(dest, merged);
            else
            {
                // A listing of another build of the same source: one line
                // says how many, trace names them (CIC19).
                ++apart;
                trace(i"$(e.name): its source differs from $(dest)'s, kept apart");
            }
        }
    if (apart)
        warning(i"$(apart) coverage listing(s) differ from the merged source of the same name and were kept apart; --log-level trace names them");
    if (cov.dir.exists)
        cov.dir.rmdirRecurse;
    rename(staging, cov.dir);
    reportCoverage(subPackages, cov, failedPackages, uncovered);
}

/**
Reports line coverage from the listings a `ci test` run merged into `cov.dir`.

Reports only. There is no threshold and nothing fails on a low number: D's
`-cov` counts template instantiations per instantiation and emits listings for
imported modules too, so the figure is a trend indicator rather than a contract.
Gating on it would buy noise.

A package's row counts only the files it owns, beneath its own directory and no
nested package's
($(REF reportedUnder, coverage)), because the merged set describes the whole
repository — every module any package compiled. What merging changes is the
*number*: a file now carries the coverage every package's tests gave it, not
just its own package's, which is both the more useful figure and the one a
viewer shows.

Params:
    subPackages = repository-relative sub-package directories
    cov = the run that produced the listings
    failedPackages = packages whose tests did not pass, whose rows cannot be read
        as coverage
*/
private void reportCoverage(in string[] subPackages, in CoverageRun cov,
    in string[] failedPackages, in string[] uncovered)
{
    import std.algorithm : sort;
    import std.format : format;
    import sparkles.base.logger : status;
    import sparkles.base.status_line : detail, plain, subject, Tone;

    if (!cov.enabled || !cov.dir.exists)
        return;

    PackageCoverage[] results;
    foreach (pkg; subPackages)
        results ~= collectCoverage(cov.dir, pkg.baseName, pkg, subPackages);
    results.sort!((a, b) => a.percent < b.percent);
    size_t totalCovered, totalCoverable;
    foreach (r; results)
    {
        totalCovered += r.covered;
        totalCoverable += r.coverable;
    }

    // CIC19: a line a package, or past a handful the total and the lowest.
    static string percent(size_t covered, size_t coverable)
        => coverable == 0 ? "—" : format("%.1f%%", (100.0 * covered) / coverable);
    static string lines(size_t covered, size_t coverable) => format("%s of %s lines", covered, coverable);
    enum perPackage = 6;
    if (results.length <= perPackage)
        foreach (r; results)
            status("Coverage", Tone.info, subject(r.name), plain(percent(r.covered, r.coverable)),
                detail(lines(r.covered, r.coverable)));
    if (results.length > 1)
    {
        string lowest;
        if (results.length > perPackage)
            foreach (i, r; results[0 .. 3])
                lowest ~= (i ? ", " : "lowest: ") ~ r.name ~ " " ~ percent(r.covered, r.coverable);
        status("Coverage", Tone.info, subject("all"), plain(percent(totalCovered, totalCoverable)),
            detail(lines(totalCovered, totalCoverable)), detail(lowest));
    }
    import std.path : relativePath;

    status("", Tone.plain, detail("listings in " ~ relativePath(cov.dir) ~ "; open one with hue --cov"));
    if (uncovered.length)
        trace(i"no coverage for $(uncovered.length) package(s): $(uncovered.join(", ")) — they do not link under -cov, and were tested without it");
}

/**
The runner flags of the extracted modes each of `subPackages` (repository-
relative directories) uses, by package name, each with `--require-toolchain`:
`ci pipeline`'s special-mode legs.
*/
string[][string] specialModeArguments(string repoRoot, in string[] subPackages)
{
    string[][string] flags;
    foreach (pkg; subPackages)
    {
        const modes = extractedModesOf(repoRoot, pkg);
        string[] mine;
        if (modes.betterC)
            mine ~= "--better-c";
        if (modes.wasm)
            mine ~= "--wasm";
        if (mine.length)
            flags[pkg.baseName] = mine ~ "--require-toolchain";
    }
    return flags;
}

/// Which of the test runner's extracted-test modes a sub-package opts into.
struct ExtractedModes
{
    bool betterC; /// has at least one `@betterC` test
    bool wasm;    /// has at least one `@wasm` test

    bool any() const @safe pure nothrow @nogc => betterC || wasm;
}

/// The extracted-test modes a D source file opts into.
///
/// A deliberately shallow text scan, not a parse: the marker attributes are
/// written literally at their use sites, so this has no false negatives —
/// which is the direction that matters, since a missed module means a mode
/// silently goes unexercised. False positives (the attribute named in a doc
/// comment, as the runner's own modules do) merely run a mode that then
/// reports "no tests found" and exits 0, so they cost a little time and
/// nothing else.
ExtractedModes extractedModesInSource(scope const(char)[] source) @safe pure nothrow
{
    import std.algorithm.searching : canFind;

    return ExtractedModes(
        betterC: source.canFind("@betterC"),
        wasm: source.canFind("@wasm"),
    );
}

@("ci.extractedModesInSource")
@safe pure nothrow
unittest
{
    assert(extractedModesInSource("@betterC @safe unittest {}") == ExtractedModes(betterC: true));
    assert(extractedModesInSource("@wasm @safe unittest {}") == ExtractedModes(wasm: true));
    // The value form of the attribute is found the same way.
    assert(extractedModesInSource("@betterC(selfContained: true)")
        == ExtractedModes(betterC: true));
    assert(extractedModesInSource("@wasm(selfContained: true) @betterC")
        == ExtractedModes(betterC: true, wasm: true));

    auto none = extractedModesInSource("@safe @nogc unittest {}");
    assert(!none.any);
    assert(!extractedModesInSource("").any);
}

/// Whether a sub-package's `dub.sdl` wires in `sparkles:test-runner`, by
/// either recipe: a `dependency "sparkles:test-runner"` (the common path) or
/// the cycle-safe `sourcePaths "../test-runner/src" …` source-include used by
/// `base`, `core-cli`, and `test-utils`.
///
/// This gate is what keeps `ci test --special-modes all` honest. Without the runner,
/// `dub test :pkg -- --better-c` reaches druntime's default tester, which
/// ignores the flag, runs the ordinary unittests and exits 0 — a green that
/// means nothing. Better to leave such a package out than to report success
/// for a mode that never ran.
///
/// The recipe is read through the `dub.sdl` schema, in every scope that can
/// declare either: the top level, each configuration and each build type. A
/// comment that mentions the runner does not count.
bool integratesTestRunner(scope const(char)[] dubConfig) @safe pure
{
    import std.algorithm.searching : any, canFind, endsWith;
    import sparkles.build_primitives.dub_manifest : DubBuildSettings, parseDubManifest,
        valuesOf;

    static bool wires(scope const DubBuildSettings settings)
        => settings.dependencies.any!(d => d.name == "sparkles:test-runner")
            || settings.sourcePaths.valuesOf.any!(p => p.endsWith("test-runner/src"));

    const parsed = parseDubManifest(dubConfig);
    if (parsed.hasError)
        return false;
    const manifest = parsed.value;
    return wires(manifest.buildSettings)
        || manifest.configurations.any!(c => wires(c.buildSettings))
        || manifest.buildTypes.any!(b => wires(b.buildSettings));
}

@("ci.integratesTestRunner")
@safe pure
unittest
{
    assert(integratesTestRunner(`    dependency "sparkles:test-runner" path="../.."`));
    assert(integratesTestRunner(`configuration "unittest" {
    sourcePaths "../test-runner/src" "../test-runner-impl/src"
}`));
    assert(!integratesTestRunner(`dependency "sparkles:base" path="../.."`));
    assert(!integratesTestRunner(""));
    // A comment, or a package merely named like it, is not the runner.
    assert(!integratesTestRunner("// test-runner comes later\nname \"x\"\n"));
    assert(!integratesTestRunner(`dependency "test-runner-extras" version="*"`));
}

/// The modes any `.d` file under `packagePath` opts into — empty for a
/// package that does not integrate the runner (see $(LREF integratesTestRunner)).
private ExtractedModes extractedModesOf(string repoRoot, string packagePath)
{
    import std.file : dirEntries, readText, SpanMode;
    import std.path : buildPath, extension;

    const root = buildPath(repoRoot, packagePath);
    ExtractedModes modes;
    if (!root.exists)
        return modes;

    const dubConfig = buildPath(root, "dub.sdl");
    if (!dubConfig.exists || !integratesTestRunner(dubConfig.readText))
        return modes;
    foreach (entry; dirEntries(root, SpanMode.depth))
    {
        if (!entry.isFile || entry.name.extension != ".d")
            continue;
        const found = extractedModesInSource(entry.name.readText);
        modes.betterC |= found.betterC;
        modes.wasm |= found.wasm;
        if (modes.betterC && modes.wasm)
            break; // nothing left to learn
    }
    return modes;
}

/// `ci test --special-modes all`: run the test runner's `--better-c` and `--wasm` modes
/// for every sub-package whose sources use the matching marker attribute.
///
/// These modes are not covered by `ci test`: a `@betterC` test runs as an
/// ordinary unittest there, and only `--better-c` additionally extracts it,
/// compiles it without druntime, and runs the result — so a break in the
/// extraction, the `-betterC` codegen, or the wasm cross-compile is invisible
/// to `dub test`.
///
/// `--require-toolchain` is what makes this job meaningful: both modes
/// normally $(I skip) when their toolchain is missing (no D compiler, no
/// wasm-ld, no wasm runtime), which is right for a contributor's machine and
/// exactly wrong here — without it a missing linker would leave this reporting
/// success having run nothing.
private RunExpected!void runExtractedTestsMode(bool failFast, in string[] requested,
    in PlacementArgs where, ExtractedModes wanted, bool buildOnly = false)
{
    info(i"resolving repository root");
    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
    return failRun("Could not detect repository root");
    info(i"repository root: $(repoRoot)");

    info(i"scanning sub-packages for @betterC / @wasm");
    string[] subPackages;
    if (!requestedSubPackages(repoRoot, requested, subPackages))
        return failRun("could not resolve the requested sub-packages");
    if (where.shard.length && !narrowToShard(repoRoot, requested, where, subPackages))
        return failRun("could not narrow the sub-packages to shard " ~ where.shard);

    struct Job
    {
        string packagePath; /// repo-relative, e.g. `libs/base`
        string packageName;
        string flag; /// `--better-c` or `--wasm`
    }

    Job[] jobs;
    string[] narrowed; // CIC23: a package with both modes, run in one
    foreach (pkg; subPackages)
    {
        const modes = extractedModesOf(repoRoot, pkg);
        if (modes.betterC && modes.wasm && !(wanted.betterC && wanted.wasm))
            narrowed ~= "sparkles:" ~ pkg.baseName;
        if (modes.betterC && wanted.betterC)
            jobs ~= Job(pkg, pkg.baseName, "--better-c");
        if (modes.wasm && wanted.wasm)
            jobs ~= Job(pkg, pkg.baseName, "--wasm");
    }

    if (jobs.length == 0)
    {
        // Not a pass: the repo is supposed to have such tests, so an empty
        // sweep means the scan (or the attributes) regressed.
        return failRun("No sub-package uses @betterC or @wasm — nothing to run");
    }

    // M8: each package's modes are one leg of its test binary on the build
    // graph, run by the runner core's driver.
    import core.time : MonoTime;
    import graph_driver : runGraph, RunOptions;
    import sparkles.build_graph.actions : TestLeg;
    import std.datetime.systime : Clock;
    import std.process : thisProcessID;

    string[] packages;
    string[][string] arguments;
    foreach (job; jobs)
    {
        if (!packages.canFind(job.packageName))
            packages ~= job.packageName;
        arguments["sparkles:" ~ job.packageName] ~= job.flag;
    }
    foreach (pkg, ref args; arguments)
        args ~= "--require-toolchain";
    info(i"$(jobs.length) extracted-test mode(s) in $(packages.length) package(s)");
    // `--build-only` runs no test to record.
    RunRecorder recorder;
    if (!buildOnly)
        recorder = RunRecorder.open(repoRoot, "test --special-modes",
            recordedOptions(requested, false), where.placement, where.shard);
    scope (exit)
        if (!buildOnly)
            if (const degradation = recorder.finish())
                warning(i"$(degradation)");
    const cache = sparklesCache();
    auto g = runGraph(repoRoot, null, RunOptions(into: buildPath(cache, "runs",
        text("ci-test-special-", Clock.currTime.toUnixTime, "-", thisProcessID)), cache: cache, runnerCore: true,
        packages: packages, legs: [TestLeg(1, false, "special")], testArguments: arguments, narrowed: narrowed,
        failFast: failFast, echo: true, buildOnly: buildOnly));
    if (g.error.length)
        return failRun(g.error);
    foreach (task, wall; g.stats.wallTimes)
        if (task.startsWith("test:"))
        {
            const parts = task.split(":");
            const pkg = parts.length > 1 ? parts[1].replace("sparkles.", "") : task;
            const began = g.stats.startedAt.get(task, MonoTime.init);
            recorder.add(testTaskId(pkg, "special", true), g.stats.succeeded.get(task, false), began, began + wall);
        }
    if (g.exitCode != 0)
        return failRun(buildOnly ? "the extracted-test modes' builds failed" : "the extracted-test modes failed");
    return ranOk();
}

/// The `@slow` tests that the sources of each sub-package integrating the
/// runner mark (all of them, or those of `packageNames`), in package and then
/// file order. A slow test without a name, or two with one name in a package,
/// is a `problem`: its CI job could not select it.
private SlowTestJob[] collectSlowTests(string repoRoot, in string[] packageNames,
    ref string[] problems)
{
    import std.file : dirEntries, SpanMode;
    import std.path : extension, relativePath;

    SlowTestJob[] jobs;
    foreach (pkg; subPackageDirectories(repoRoot))
    {
        const name = pkg.baseName;
        if (packageNames.length && !packageNames.canFind(name))
            continue;
        const root = buildPath(repoRoot, pkg);
        const dubConfig = buildPath(root, "dub.sdl");
        if (!dubConfig.exists || !integratesTestRunner(dubConfig.readText))
            continue;

        string[] files;
        foreach (entry; dirEntries(root, SpanMode.depth))
            if (entry.isFile && entry.name.extension == ".d")
                files ~= entry.name;
        files.sort();
        foreach (file; files)
            foreach (test; slowTestsInSource(file.readText))
            {
                const where = i"$(file.relativePath(repoRoot)):$(test.line)".text;
                if (!test.name.length)
                    problems ~= where ~ ": a @slow test needs a @(\"name\") for its CI job to select it";
                else if (jobs.canFind(SlowTestJob(name, test.name)))
                    problems ~= where ~ ": a second @slow test named " ~ test.name ~ " in :" ~ name;
                else
                    jobs ~= SlowTestJob(name, test.name);
            }
    }
    return jobs;
}

/// `ci slow-tests list`: the `slow-tests` CI job's matrix, on stdout and in
/// `$GITHUB_OUTPUT`.
RunExpected!void runListSlowTestsMode()
{
    import std.stdio : File;

    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
    return failRun("Could not detect repository root");

    string[] problems;
    const jobs = collectSlowTests(repoRoot, null, problems);
    foreach (problem; problems)
        error(i"$(problem)");
    if (problems.length)
        return failRun(text(problems.length, " problem(s) collecting the slow tests"));
    if (jobs.length == 0)
    {
        // As for `ci test --special-modes all`: the job exists for these tests, so an
        // empty list means the scan (or the attribute) regressed.
        return failRun("No @slow test found — the slow-tests matrix would be empty");
    }

    const json = matrixJson(jobs);
    info(i"$(jobs.length) slow test(s)");
    stdout.writeln(json);
    const output = environment.get("GITHUB_OUTPUT", "");
    if (output.length)
        File(output, "a").write("matrix=" ~ json ~ "\n");
    return ranOk();
}

/// `ci test --slow`: run the `@slow` tests of each selected package, after
/// checking that its test binary agrees with the source scan about which
/// tests those are.
private RunExpected!void runSlowTestsMode(in string[] packageNames, in string[] testNames, bool failFast,
    bool buildOnly = false)
{
    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
        return failRun("Could not detect repository root");
    return slowTestSelection(repoRoot, packageNames, testNames).andThen!((SlowSelection s) {
        if (!s.any)
            return failRun("No @slow test found in the selected packages");
        // M8: each package's slow tests are one leg of its test binary on the
        // build graph, selecting exactly the chosen names.
        import graph_driver : runGraph, RunOptions;
        import sparkles.build_graph.actions : TestLeg;
        import std.datetime.systime : Clock;
        import std.process : thisProcessID;

        info(i"the slow tests of $(s.packages.length) package(s): $(s.packages.join(", "))");
        const cache = sparklesCache();
        const threads = nominalTestThreads();
        auto g = runGraph(repoRoot, null, RunOptions(into: buildPath(cache, "runs",
            text("ci-test-slow-", Clock.currTime.toUnixTime, "-", thisProcessID)), cache: cache, runnerCore: true,
            packages: s.packages, legs: [TestLeg(threads, false, "slow")], testArguments: s.arguments,
            narrowed: s.narrowed, failFast: failFast, echo: true, buildOnly: buildOnly));
        if (g.error.length)
            return failRun(g.error);
        return g.exitCode != 0 ? failRun(buildOnly ? "the slow tests' builds failed" : "the slow tests failed")
            : ranOk();
    });
}

/// The `@slow` tests of some packages, chosen to run (M8, M12).
struct SlowSelection
{
    bool any;          /// whether the packages scanned have a `@slow` test at all
    string[] packages; /// the packages with a chosen one, by short name
    /// The runner options of each such package's leg, by its name
    /// (`sparkles:<name>`): `--only-slow` and exactly the chosen names.
    string[][string] arguments;
    string[] narrowed; /// the packages whose chosen tests are some of their slow ones (CIC23)
}

/**
The `@slow` tests of `packageNames` (every package's when empty) to run:
all of them, or, with `testNames`, those named. Fails, saying each problem,
when a slow test lacks a name or shares one, or when a name in `testNames`
is no slow test's.
*/
RunExpected!SlowSelection slowTestSelection(string repoRoot, in string[] packageNames, in string[] testNames)
{
    import sparkles.base.expected : ok;
    import sparkles.core_cli.args : RunError;

    string[] problems;
    auto all = collectSlowTests(repoRoot, packageNames, problems);
    foreach (problem; problems)
        error(i"$(problem)");
    if (problems.length)
        return failRun!SlowSelection(text(problems.length, " problem(s) collecting the slow tests"));
    foreach (name; testNames)
        if (!all.canFind!(job => job.test == name))
            return failRun!SlowSelection(text(i"--tests: no @slow test is named $(name)"));
    SlowSelection s;
    s.any = all.length > 0;
    foreach (job; all)
    {
        if (s.packages.canFind(job.packageName))
            continue;
        auto marked = all.filter!(j => j.packageName == job.packageName).map!(j => j.test).array;
        const selected = testNames.length ? marked.filter!(name => testNames.canFind(name)).array : marked;
        if (!selected.length)
            continue;
        s.packages ~= job.packageName;
        s.arguments["sparkles:" ~ job.packageName] = ["--only-slow", "-i", exactNamesPattern(selected)];
        if (selected.length < marked.length)
            s.narrowed ~= "sparkles:" ~ job.packageName; // CIC23: `--tests` chose some
    }
    return ok!RunError(s);
}

/**
`--shard K/N`: replace `subPackages` by the packages shard `K` of
`where.placement` runs, packed from the history (CIC14). The shard owns its
selection, so `--from` is refused beside it.
*/
private bool narrowToShard(string repoRoot, in string[] requested,
    in PlacementArgs where, ref string[] subPackages)
{
    if (where.placement.length == 0)
    {
        error(i"--shard needs --placement");
        return false;
    }
    if (requested.length)
    {
        error(i"--shard chooses the packages itself; drop --from");
        return false;
    }
    const kn = parseShard(where.shard);
    if (kn.hasError)
    {
        error(i"$(kn.error)");
        return false;
    }
    const chosen = chooseShard(repoRoot, subPackages, where.placement, kn.value[0], kn.value[1],
        where.historyTip, where.historyRemote);
    if (chosen.hasError)
    {
        error(i"$(chosen.error)");
        return false;
    }
    foreach (d; chosen.value.degradations)
        warning(i"$(d)");
    const tip = chosen.value.historyTip;
    const at = tip.length ? "refs/perf/data " ~ tip[0 .. 12] : "no history";
    info(i"shard $(where.shard) of $(where.placement): $(chosen.value.packages.length) of $(subPackages.length) package(s), packed from $(chosen.value.records) record(s) at $(at)");
    subPackages = chosen.value.packages.dup;
    return true;
}

/// `ci placements list`: the placements' shards as a CI matrix, with the tip
/// of `refs/perf/data` every shard reads.
RunExpected!void runListPlacements(string provider, string githubOutput, string historyRemote)
{
    import std.file : append;
    import std.path : buildPath;
    import std.stdio : stdout;
    import perf_history : canonicalRemote, historyCacheDir, historyTip, openHistory;

    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
    return failRun("Could not detect repository root");
    auto loaded = loadPlacements(repoRoot);
    if (loaded.hasError)
    return failRun(loaded.error);
    string tip;
    auto history = openHistory(historyCacheDir(historyRemote.length ? historyRemote : canonicalRemote),
        historyRemote.length ? historyRemote : canonicalRemote,
        buildPath(repoRoot, "nix", "perf-data-signers"));
    if (history.hasError)
        warning(i"$(history.error)");
    else
    {
        foreach (d; history.value.degradations)
            warning(i"$(d)");
        tip = historyTip(history.value, null, long.max);
    }
    const matrix = placementMatrix(loaded.value, provider, tip);
    stdout.writeln(matrix);
    if (githubOutput.length)
    {
        // One matrix per mode as well: a job cannot filter a matrix it is given.
        string lines = "matrix=" ~ matrix ~ "\ntip=" ~ tip ~ "\n";
        foreach (m; ["test", "sanitize", "extracted"])
            lines ~= "matrix-" ~ m ~ "=" ~ placementMatrix(loaded.value, provider, null, m) ~ "\n";
        append(githubOutput, lines);
    }
    return ranOk();
}

/**
Classifies unvisited actions in a `--dry-run=explain` / `--require-cached` walk:
an action that was not visited only because its `on-failure` trigger succeeded
from the cache (or because it depends via `on-success` on such a skipped
fallback) is unneeded rather than blocked by an upstream miss.
*/
package bool[string] unneededUnvisited(Edge)(
    const Edge[] edges,
    const bool[string] seenId,
    const bool[string] reusedOk,
) @safe pure
{
    import std.conv : text;
    import sparkles.build_primitives.task.model : EdgeCondition;

    bool[string] unneeded;
    bool changed = true;
    while (changed)
    {
        changed = false;
        foreach (ref edge; edges)
        {
            const toId = edge.dependent.text;
            if (toId in seenId || toId in unneeded)
                continue;
            const fromId = edge.prerequisite.text;
            if (edge.condition == EdgeCondition.onFailure && (fromId in reusedOk))
            {
                unneeded[toId] = true;
                changed = true;
            }
            else if (edge.condition == EdgeCondition.onSuccess && (fromId in unneeded))
            {
                unneeded[toId] = true;
                changed = true;
            }
        }
    }
    return unneeded;
}

@("commands.test_.unneededUnvisited.fallbackVsBlocked")
@safe pure unittest
{
    import sparkles.build_primitives.task.model : EdgeCondition, EdgeReason, TaskEdge, taskId;

    const primLink = taskId("link", "math", "primary").value;
    const fbCompile = taskId("compile", "math", "fallback").value;
    const fbLink = taskId("link", "math", "fallback").value;
    const missedCompile = taskId("compile", "other", "a").value;
    const blockedLink = taskId("link", "other", "a").value;

    const edges = [
        TaskEdge(primLink, fbCompile, EdgeCondition.onFailure, EdgeReason.coverageFallback),
        TaskEdge(fbCompile, fbLink, EdgeCondition.onSuccess, EdgeReason.packageDependency),
        TaskEdge(missedCompile, blockedLink, EdgeCondition.onSuccess, EdgeReason.packageDependency),
    ];

    bool[string] seenId = [primLink.text: true, missedCompile.text: true];
    bool[string] reusedOk = [primLink.text: true];

    const unneeded = unneededUnvisited(edges, seenId, reusedOk);
    assert(fbCompile.text in unneeded);
    assert(fbLink.text in unneeded);
    assert(blockedLink.text !in unneeded);
}
