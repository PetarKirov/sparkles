/**
The build graph's driver for this repository (build-graph PLAN, E3): plans
the test selection, or one package's test root, and runs it on the
task-DAG executor against the shared store, with the toolchain from `PATH`
named by absolute path (§8).

`ci` drives it (`ci cache explain`, `ci commits build-each`), and so
does the test-only planner, `apps/ci/tools/plan-graph.d`, whose `--check`
and `--run=` verify E2's and E3's gates through it.

Needs the dev shell's `SPARKLES_DUB_SOURCES` for the registry packages, or
the sources `--fetch-sources` fetched (BGR4).
*/
module graph_driver;


import core.time : Duration, MonoTime, days, hours, minutes, seconds;
import std.algorithm : any, canFind, endsWith, filter, map, sort, startsWith, uniq;
import std.array : array, join, replace, split;
import std.conv : octal, text, to;
import std.file : dirEntries, readText, SpanMode;
import sparkles.base.hw_caps : explainResourceCaps, hwAvailableMemoryBytes, hwLoadAverageCenti, hwParallelism,
    hwSwapUsedBytes, hwWorkerBudget;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName;
import std.process : environment;
import std.string : indexOf;
import std.stdio : stderr, writeln;
import std.sumtype : match;
import std.typecons : Nullable;

import sparkles.build_graph.actions : ActionGraph, ActionKind, CoverageAttempt, TestLeg, TestProgram, Tools,
    planActions, taskNodes;
import sparkles.build_graph.execute : RunLayout, RunReporting, RunStats;
import sparkles.build_graph.platforms : HostToolchain, ToolchainTable;
import sparkles.base.expected : Expected;
import sparkles.build_graph.summaries : PlanMemo;
import sparkles.build_graph.cutoff : PlanParts;
import sparkles.build_graph.variants : holdsSummary = summaryHolds, summaryLeavesPlan;
import sparkles.build_graph.variants : HeldScans, LayoutCheck, PlanError, PlanOptions, RequestProfile, Role, ToolchainIdentity,
    VariantPlan, planVariants;
import sparkles.build_primitives.task.model : OutputPolicy, PlanExpected, TaskNode, planErr, planOk;
import core.thread : Thread;
import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
import sparkles.build_primitives.resolve.configure : processEnvironment, requestKey, Resolution, ResolveError,
    ResolveRequest, resolve;
import sparkles.build_primitives.resolve.libraries : PkgConfigDriver, RecordingPkgConfig, SystemPkgConfig;
import sparkles.build_primitives.resolve.platform : BuildPlatform;
import sparkles.build_primitives.resolve.registry : nixRegistrySources, readDubLocks;
import sparkles.build_primitives.resolve.tree : ResolveTree, memoryTree, rootedTree, systemTree, withFiles;
import sparkles.build_primitives.task.action : EnvEntry, InProcessAction, InertAction, ProcessAction, TaskAction;
import sparkles.build_primitives.task.executor : TaskContext;
import sparkles.build_primitives.task.process : InProcessHandler;
import sparkles.base.vfs.handles : Dir;
import sparkles.base.vfs.types : Rights;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.sys : BlockingVfs;
import plan_reuse : KeptRequest, PartialPlan, PlanClock, RequestArtifact, resolutionBlob;
import run_report : DiskChange, Phases;
import sparkles.build_primitives.workspace.discovery : EnvironmentSource, ReadEntry, ReadKind, ReadSet, readWorkspaceAt;
import sparkles.build_primitives.workspace.package_graph : RecipeRole, buildPackageGraph;
import sparkles.unittest_layout.lint : checkLayout;
import sparkles.unittest_layout.body_parse : bodyParses;
import sparkles.d_source.bodies : BodyKind;

/// The dub platform tokens of the host this driver runs on: a recipe's
/// `platform="linux-ldc"` settings must not reach a macOS build.
string[] host() @safe pure nothrow
{
    import sparkles.build_primitives.dub_manifest : hostPlatformTokens;

    return hostPlatformTokens();
}

/// The host's architecture, as dub names it.
string[] hostArchitecture() @safe pure nothrow
{
    version (X86_64)
        return ["x86_64"];
    else version (AArch64)
        return ["aarch64"];
    else version (X86)
        return ["x86"];
    else
        return null;
}

/**
The platform `compiler` builds for: LDC's or DMD's (build-graph D19), with
the frontend and compiler versions its `--version` reports. Memoized per
compiler.
*/
BuildPlatform platformOf(string compiler) @safe
{
    import std.path : baseName;
    import std.process : execute;
    import std.regex : matchFirst, regex;

    static BuildPlatform[string] memo;
    if (auto known = compiler in memo)
        return *known;
    const dmd = compiler.baseName.startsWith("dmd");
    // BGP3: a store compiler's answer is its path's, and is kept.
    const kept = () @trusted {
        const led = inNixStore(compiler) ? realPathOf(compiler) : null;
        return led.length && inNixStore(led) && planMemo !is null ? "compiler version " ~ compiler ~ "\0" ~ led : null;
    }();
    auto output = kept.length ? (() @trusted => planMemo.get(kept))() : null;
    if (!output.length)
    {
        const asked = execute([compiler, "--version"]);
        output = asked.output;
        if (kept.length && asked.status == 0 && output.length)
            (() @trusted { planMemo.put(kept, output); })();
    }
    // `DMD64 D Compiler v2.112.1`; LDC: `(1.43.0)` and `based on DMD v2.113.0`.
    const frontend = output.matchFirst(regex(`v2\.(\d+)`));
    const own = dmd ? output.matchFirst(regex(`v(\d+\.\d+\.\d+)`)) : output.matchFirst(regex(`\((\d+\.\d+\.\d+)`));
    auto p = BuildPlatform(host(), hostArchitecture(), dmd ? "dmd" : "ldc", dmd ? "dmd" : "ldc2",
        frontend ? 2000 + frontend[1].to!int : 2113, own ? own[1].idup : (dmd ? "2.112.1" : "1.43.0"));
    memo[compiler] = p;
    return p;
}


/++
The toolchain table (build-graph SPEC BGH4): `$SPARKLES_TOOLCHAINS`, which the
dev shells and `ci`'s wrapper set (nix/packages/toolchains.nix). Read once.
+/
Expected!(ToolchainTable, string) toolchainTable() @safe
{
    import std.file : exists, readText;
    import sparkles.base.expected : err, ok;
    import sparkles.build_graph.platforms : parseToolchainTable;

    // Per thread: each thread that plans reads it once.
    static ToolchainTable table;
    static string why;
    static bool read;
    if (!read)
    {
        const path = environment.get("SPARKLES_TOOLCHAINS", "");
        if (!path.length || !path.exists)
            why = "SPARKLES_TOOLCHAINS names no toolchain table; run in the dev shell, or through `nix run .#ci`";
        else
        {
            import sparkles.base.hash.blake3 : blake3;
            import sparkles.build_graph.store : hexOf;

            const source = readText(path);
            tableDigest = hexOf(blake3(cast(const(ubyte)[]) source));
            auto parsed = parseToolchainTable(source);
            if (parsed.hasError)
                why = text("SPARKLES_TOOLCHAINS (", path, "): ", parsed.error);
            else
                table = parsed.value;
        }
        read = true;
    }
    return why.length ? err!ToolchainTable(why) : ok(table);
}

private string tableDigest; // per thread, beside the table it was read with

/// The digest of the toolchain table's text as $(LREF toolchainTable) read
/// it: a plan request holds it (BGP2). Empty when there is none.
string toolchainTableDigest() @safe
{
    cast(void) toolchainTable();
    return tableDigest;
}

/++
The platform a build for host `config` resolves against (BGH1): the frontend
and compiler versions of the host's compiler, and dub's platform and
architecture identifiers derived from the host, as dub derives them, by
compiling a probe of `version` conditions for the host's triple. The build
platform's are this driver's own. Memoized; the error names what failed.
+/
string hostPlatform(string config, out BuildPlatform platform, string compiler = compilerName) @safe
{
    import std.file : remove, tempDir, write;
    import std.process : execute, thisProcessID;

    static BuildPlatform[string] memo; // per thread
    const key = config ~ " " ~ compiler;
    if (auto known = key in memo)
    {
        platform = known.dup;
        return null;
    }
    const table = toolchainTable();
    if (table.hasError)
        return table.error.idup;
    const entry = table.value.host(config);
    if (entry is null)
        return text("the toolchain table has no host ", config, "; it has ",
            table.value.names.join(", "));
    const isBuild = config == table.value.build;
    const binary = isBuild && compiler == "dmd" ? entry.dmd : entry.ldc;
    if (!binary.length)
        return text(config, ": the toolchain table names no ", compiler);
    auto p = platformOf(binary).dup;
    p.config = config;
    if (!isBuild)
    {
        const probe = buildPath(tempDir, text("sparkles-platform-probe-", thisProcessID, ".d"));
        write(probe, platformProbe);
        scope (exit)
            remove(probe);
        const ran = execute([binary, "-mtriple=" ~ (entry.platform.triple.length ? entry.platform.triple : config),
            "-o-", probe]);
        if (ran.status != 0)
            return text(config, ": its compiler could not probe the platform: ", ran.output);
        if (!parsePlatformProbe(ran.output, p.platform, p.architecture))
            return text(config, ": the platform probe printed no identifiers: ", ran.output);
    }
    memo[key] = p;
    platform = p;
    return null;
}

/// The probe $(LREF hostPlatform) compiles: dub's own `version` lists
/// (`dub.platform`), and `wasi`, which the repository's recipes match.
enum platformProbe = q{
module probe;
enum string[] platforms = () {
    string[] r;
    version (Windows) r ~= "windows";
    version (linux) r ~= "linux";
    version (Posix) r ~= "posix";
    version (OSX) r ~= ["osx", "darwin"];
    version (iOS) r ~= ["ios", "darwin"];
    version (FreeBSD) r ~= "freebsd";
    version (Android) r ~= "android";
    version (WebAssembly) r ~= "wasm";
    version (WASI) r ~= "wasi";
    version (Emscripten) r ~= "emscripten";
    return r;
}();
enum string[] architectures = () {
    string[] r;
    version (X86) r ~= "x86";
    version (X86_64) r ~= "x86_64";
    version (ARM) r ~= "arm";
    version (AArch64) r ~= "aarch64";
    version (WebAssembly) { version (D_LP64) r ~= "wasm64"; else r ~= "wasm32"; }
    return r;
}();
pragma(msg, "platform ", platforms);
pragma(msg, "architecture ", architectures);
};

/// The identifiers the probe printed, `platform ["wasm", "wasi"]` and
/// `architecture ["wasm32"]`; false when either line is missing.
bool parsePlatformProbe(string output, out string[] platform, out string[] architecture) @safe
{
    import std.json : JSONType, parseJSON;
    import std.string : lineSplitter, strip;

    bool sawPlatform, sawArchitecture;
    foreach (line; output.lineSplitter)
        foreach (kind; ["platform ", "architecture "])
            if (line.startsWith(kind))
            {
                string[] ids;
                try
                    foreach (v; (() @trusted => parseJSON(line[kind.length .. $].strip).array.dup)())
                        if (v.type == JSONType.string)
                            ids ~= v.str;
                catch (Exception)
                    return false;
                if (kind == "platform ")
                {
                    platform = ids;
                    sawPlatform = true;
                }
                else
                {
                    architecture = ids;
                    sawArchitecture = true;
                }
            }
    return sawPlatform && sawArchitecture;
}

@("graph_driver.parsePlatformProbe")
@safe unittest
{
    string[] platform, architecture;
    assert(parsePlatformProbe("platform [\"wasm\", \"wasi\"]\narchitecture [\"wasm32\"]\n", platform, architecture));
    assert(platform == ["wasm", "wasi"] && architecture == ["wasm32"]);
    assert(parsePlatformProbe("platform [\"linux\", \"posix\", \"android\"]\narchitecture [\"aarch64\"]",
        platform, architecture));
    assert(platform == ["linux", "posix", "android"] && architecture == ["aarch64"]);
    assert(!parsePlatformProbe("platform []\n", platform, architecture), "both lines are needed");
}

/// The processors online, as `std.parallelism.totalCPUs` counts them.
uint logicalProcessors() @trusted nothrow @nogc
{
    version (Posix)
    {
        import core.sys.posix.unistd : _SC_NPROCESSORS_ONLN, sysconf;

        const n = sysconf(_SC_NPROCESSORS_ONLN);
        return n > 0 ? cast(uint) n : 1;
    }
    else
    {
        import core.sys.windows.winbase : GetSystemInfo, SYSTEM_INFO;

        SYSTEM_INFO info;
        GetSystemInfo(&info);
        return info.dwNumberOfProcessors ? info.dwNumberOfProcessors : 1;
    }
}

/// The platform of the compiler `$DC` names, LDC's by default.
BuildPlatform platform() @safe => platformOf(compilerName);

/// The compiler a run builds with: `$DC` (`ldc2` or `dmd`), LDC by default.
string compilerName() @safe
{
    import std.path : baseName;

    const dc = environment.get("DC", "ldc2");
    return dc.baseName.startsWith("dmd") ? "dmd" : "ldc2";
}

struct Planned
{
    string error;
    VariantPlan plan;
    ActionGraph graph;
    ReadSet reads;
    string text;
    size_t requests, targets;
    string[] packageDirectories;
    string[] roots;
    /// D62: per package, the tools its tests declare they run (only `dub`).
    string[][string] testTools;
    /// Each planned single-file package's link task, by its file (CIC8).
    string[string] singleFileLinks;
    /// Why each single-file package that could not be resolved was left out:
    /// its own failure, not the run's (§5.5).
    string[string] singleFileErrors;
    /// What each of the run's package requests makes (E7), in their order.
    RequestArtifact[] artifacts;
    /// A kept plan's contents digest (`ReusablePlan.contents`); empty for a fresh plan.
    string contents;
    /// BGP6: what each request resolved to, for the plan's parts, and the
    /// kept plan some of it was taken from, or null.
    KeptRequest[] resolved;
    PartialPlan takenFrom;
    size_t requestsTaken; /// how many of them it took from that plan
}

LayoutCheck layoutLint() @safe
{
    return (string path, const(char)[] source, scope bool delegate(const(char)[]) @safe dependedOn,
        scope bool delegate(const(char)[]) @safe versionSet, scope void delegate(uint, string) @safe finding) @safe {
        const r = checkLayout(path, source, dependedOn, versionSet);
        foreach (v; r.violations)
            finding(v.line, v.what);
        return r.parsed;
    };
}

// What the driver takes from the environment, read before planning starts,
// so the trace sees no lookup of `PATH`'s directories inside it.
struct DriverEnvironment
{
    string sources;    // SPARKLES_DUB_SOURCES
    string pkgConfig;  // the `pkg-config` executable, by absolute path
    string[string] pkgConfigVariables;
}

DriverEnvironment driverEnvironment()
{
    import std.file : exists, isFile;

    DriverEnvironment d;
    d.sources = fetchedSources.length ? fetchedSources : environment.get("SPARKLES_DUB_SOURCES");
    foreach (v; RecordingPkgConfig.variables)
        if (auto value = environment.get(v))
            d.pkgConfigVariables[v] = value;
    const named = environment.get("PKG_CONFIG", "pkg-config");
    d.pkgConfig = named;
    if (!named.canFind('/'))
        foreach (dir; environment.get("PATH", "").split(':'))
            if (dir.length && exists(buildPath(dir, named)) && isFile(buildPath(dir, named)))
            {
                d.pkgConfig = buildPath(dir, named);
                break;
            }
    return d;
}

// A failing lookup the trace shows, marking where planning starts and ends.
void marker(string name) @trusted
{
    import core.sys.posix.unistd : F_OK, access;
    import std.string : toStringz;

    cast(void) access(("/.plan-graph-" ~ name).toStringz, F_OK);
}


/**
CIC7: a coverage build instruments the repository's own packages only. A
target whose directory lies outside `root`, a registry package's, is built
without `-cov` (and LDC's atomic counters): its coverage is not reported,
and instrumenting it costs its compile, as the `dmd` frontend's does. Its
variant is then the plain test's, keyed by its settings (BGV1) as any
variant is, and both requests share its actions. Literal `-cov` flags go
too. With `plain`, the plain test's resolution, a target whose settings
without coverage are not the plain test's (a recipe's own `unittest-cov`
build type that differs from `unittest` in more than coverage) keeps its
coverage: it shares nothing, so it gains nothing by losing it.
*/
void instrumentOnlyUnder(ref Resolution r, string root, scope const(Resolution)* plain = null,
    scope const string[] registry = null) @safe pure
{
    import std.algorithm.iteration : filter;
    import std.array : array;
    import sparkles.build_primitives.resolve.settings : BuildOption;

    enum uint instrumented = BuildOption.coverage | BuildOption.coverageCTFE;
    while (root.length > 1 && root[$ - 1] == '/')
        root = root[0 .. $ - 1];
    const under = root == "/" ? root : root ~ "/";
    foreach (ref t; r.targets)
    {
        auto dir = t.directory;
        while (dir.length > 1 && dir[$ - 1] == '/')
            dir = dir[0 .. $ - 1];
        // A registry package by name, wherever its sources lie (a bundle inside
        // the checkout too); any other by its directory.
        const base = t.package_.indexOf(':') < 0 ? t.package_ : t.package_[0 .. t.package_.indexOf(':')];
        if ((dir == root || dir.startsWith(under)) && !registry.canFind(base))
            continue;
        auto s = t.settings;
        s.options &= ~instrumented;
        s.dflags = s.dflags.filter!(f => f != "-cov" && !f.startsWith("-cov=")).array;
        if (plain !is null)
        {
            bool same = true;
            foreach (ref p; plain.targets)
                if (p.package_ == t.package_)
                    // Compared, never written: the const is the AAs' alone.
                    same = (() @trusted => cast() p.settings == s)();
            if (!same)
                continue;
        }
        t.settings = s;
    }
}

///
@("graph_driver.instrumentOnlyUnder")
@safe pure unittest
{
    import sparkles.build_primitives.resolve.configure : ResolvedTarget;
    import sparkles.build_primitives.resolve.settings : BuildOption;

    enum uint cov = BuildOption.coverage | BuildOption.debugMode;
    Resolution r;
    foreach (dir; ["/repo/libs/base", "/repo", "/nix/store/x-dmd", "/repo-other/lib", "/repo/libs/b/"])
    {
        ResolvedTarget t;
        t.directory = dir;
        t.settings.options = cov | BuildOption.coverageCTFE;
        r.targets ~= t;
    }
    instrumentOnlyUnder(r, "/repo/");
    assert(r.targets[0].settings.options == (cov | BuildOption.coverageCTFE));
    assert(r.targets[1].settings.options == (cov | BuildOption.coverageCTFE), "the root package itself");
    assert(r.targets[2].settings.options == BuildOption.debugMode, "a registry package, uninstrumented");
    assert(r.targets[3].settings.options == BuildOption.debugMode, "a sibling directory sharing a prefix");
    assert(r.targets[4].settings.options == (cov | BuildOption.coverageCTFE));

    // A literal `-cov` flag goes with the option; and against the plain
    // test's resolution, a registry target whose settings would still differ
    // from the plain one's (a custom build type) keeps its coverage.
    Resolution c, p;
    foreach (pkg; ["a", "b"])
    {
        ResolvedTarget t;
        t.package_ = pkg;
        t.directory = "/nix/store/x-" ~ pkg;
        t.settings.options = BuildOption.debugMode;
        p.targets ~= t;
        t.settings.options |= BuildOption.coverage;
        t.settings.dflags = ["-cov=75", "-w"];
        if (pkg == "b")
            t.settings.dflags ~= "-O";
        c.targets ~= t;
    }
    p.targets[0].settings.dflags = ["-w"];
    p.targets[1].settings.dflags = ["-w"];
    instrumentOnlyUnder(c, "/repo", &p);
    assert(c.targets[0].settings == p.targets[0].settings, "the plain variant, -cov=75 gone");
    assert(c.targets[1].settings.options & BuildOption.coverage, "a target unlike the plain one keeps coverage");
    assert(c.targets[1].settings.dflags == ["-cov=75", "-w", "-O"]);

    // A registry package whose sources lie inside the checkout, by its name.
    Resolution inside;
    ResolvedTarget bundled;
    bundled.package_ = "dmd:frontend";
    bundled.directory = "/repo/.cache/dub/dmd";
    bundled.settings.options = BuildOption.coverage;
    inside.targets ~= bundled;
    instrumentOnlyUnder(inside, "/repo", null, ["dmd"]);
    assert(!(inside.targets[0].settings.options & BuildOption.coverage));
}

/**
A set of test roots planned again with a profile of their own (ci task-DAG
M12): the packages it applies to, of those chosen (empty: every one), each
planned as its plain test root with the profile's flags, variables and legs.
The sanitized tests and the plain ones so share one graph, every variant
keyed apart.
*/
struct TestProfile
{
    string[] packages;      ///
    RequestProfile profile; ///
}

/// A deep copy of `profiles`.
TestProfile[] copyProfiles(const TestProfile[] profiles) @safe pure nothrow
{
    TestProfile[] copy;
    foreach (ref tp; profiles)
        copy ~= TestProfile(tp.packages.dup, RequestProfile(tp.profile.dflags.dup,
            tp.profile.runtimeEnvironment.dup, tp.profile.testLegs.dup));
    return copy;
}

// A plan request's line for a test request profile: what planning reads of it.
private string profileText(const ref RequestProfile p) @safe
    => text(p.dflags, " ", p.runtimeEnvironment, " ", p.testLegs);

Planned planRepository(string root, bool markers = false, string only = null, Tools tools = Tools.init,
    string toolchain = "dev-shell", bool lint = true, const string[] packages = null, bool coverage = false,
    const string[] singleFiles = null, const string[] applications = null,
    const string[][string] hostApplications = null, const PackageRequest[] requests = null,
    string testConfiguration = null, string testBuildType = null, const RequestProfile base = RequestProfile.init,
    const TestProfile[] profiles = null, const string[string] unwritten = null)
{
    // The platform the tools' compiler builds for (D19).
    auto platform = platformOf(tools.compiler).dup;
    const table = toolchainTable();
    if (table.hasValue)
        platform.config = table.value.build;
    // The packages planned: `only`, else `packages`, else every one, unless
    // only single-file packages or other requests are asked for.
    bool chosen(string name) => only.length ? name == only : packages.length ? packages.canFind(name)
        : !singleFiles.length && !applications.length && !hostApplications.length && !requests.length;

    const d = driverEnvironment();
    if (d.sources is null)
        return Planned("SPARKLES_DUB_SOURCES is not set; run in the dev shell");
    if (markers)
        marker("begin");
    scope (exit)
        if (markers)
            marker("end");

    Planned p;
    p.roots = [root, d.sources];
    auto tree = rootedTree(p.roots);
    if (unwritten.length)
        tree = tree.withFiles(unwritten);
    tree.noteEnvironment("SPARKLES_DUB_SOURCES", d.sources, true);
    // BGP6: what of a kept plan still holds, taken once by the plan it is for.
    auto partial = planPartial;
    planPartial = null;
    p.takenFrom = partial;
    size_t requestsTaken;
    // Each request resolved, and kept with the plan as it was resolved; one a
    // kept plan resolved, every read of which holds, is as it was.
    auto resolveOnce(ref ResolveRequest request) @safe
    {
        KeptRequest kept;
        ReadEntry[] first;
        request.withoutHiddenEdges = true;
        const spanName = planSpanBegin("requests named");
        // By its digest: a package command's holds this process's variables.
        import sparkles.base.hash.blake3 : blake3;
        import sparkles.build_graph.store : hexOf;

        const key = hexOf(blake3(cast(const(ubyte)[]) requestKey(request))[]);
        planSpanEnd(spanName);
        const spanTake = planSpanBegin("requests taken");
        const took = partial !is null && partial.take(key, kept, first);
        planSpanEnd(spanTake);
        if (took)
        {
            tree.replay(first);
            ++requestsTaken;
            p.resolved ~= KeptRequest(key, Resolution.init, kept.blob, null, kept.taken);
            return planOk!ResolveError(kept.resolution);
        }
        auto r = timedResolve(request, tree);
        if (r.hasValue)
        {
            // Stored now when what follows changes it.
            if (coverage || request.singleFile.length)
                p.resolved ~= KeptRequest(key, Resolution.init, resolutionBlob(r.value), r.value.reads.entries);
            else
                p.resolved ~= KeptRequest(key, r.value, null, r.value.reads.entries);
        }
        return r;
    }
    string fault()
    {
        const fs = tree.faults;
        return fs.length ? text(fs[0].reason, ": ", fs[0].path, fs[0].target.length ? " -> " ~ fs[0].target : "") : null;
    }

    import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
    const spanW = planSpanBegin("workspace");
    const read = tree.workspace(root);
    planSpanEnd(spanW);
    if (read.hasError)
        return Planned(text(read.error));
    const locked = readDubLocks([root.buildPath("nix", "dub-lock.json"), root.buildPath("nix", "ci-dub-lock.json")], tree);
    if (locked.hasError)
        return Planned(locked.error);
    const registry = nixRegistrySources(locked.value, d.sources, tree);
    if (registry.hasError)
        return Planned(registry.error);
    const graph = buildPackageGraph(read.value.rootName, read.value.recipes, RecipeRole.test, host);
    if (graph.hasError)
        return Planned(text(graph.error));

    Resolution[] rs;
    size_t[][] testRequests; // per chosen package, its test requests' indices
    RequestProfile[size_t] profileAt; // a test request's profile, by its index
    CoverageAttempt[] attempts;
    foreach (ref pkg; graph.value.packages)
    {
        if (!chosen(pkg.shortName))
            continue;
        // CIC7: with coverage, a `-cov` test whose plain one is its fallback.
        size_t[] mine;
        // `-b` names the plain test's build type (E7); the caller turns
        // coverage off with it.
        const plain = testBuildType.length ? testBuildType : "unittest";
        foreach (buildType; coverage ? ["unittest-cov", plain] : [plain])
        {
            auto request = ResolveRequest(directory: root, subPackage: pkg.shortName,
                configuration: testConfiguration, buildType: buildType, platform: platform, testRoot: true);
            foreach (n, s; registry.value)
                request.registry[n] = s;
            auto r = resolveOnce(request);
            if (r.hasError)
                return Planned(fault() ? fault() : text(pkg.shortName, ": ", r.error.message));
            mine ~= rs.length;
            profileAt[rs.length] = RequestProfile(base.dflags.dup, base.runtimeEnvironment.dup, base.testLegs.dup);
            rs ~= r.value;
        }
        // The registry's packages without coverage, where that makes them the
        // plain test's (CIC7).
        if (coverage)
            instrumentOnlyUnder(rs[mine[0]], root, &rs[mine[1]], registry.value.keys);
        if (coverage)
            attempts ~= CoverageAttempt(mine[0], mine[1]);
        // M12: the test root again under each profile that names it, its
        // plain build type, without coverage.
        foreach (ref tp; profiles)
        {
            if (tp.packages.length && !tp.packages.canFind(pkg.shortName))
                continue;
            auto request = ResolveRequest(directory: root, subPackage: pkg.shortName,
                configuration: testConfiguration, buildType: plain, platform: platform, testRoot: true);
            foreach (n, s; registry.value)
                request.registry[n] = s;
            auto r = resolveOnce(request);
            if (r.hasError)
                return Planned(fault() ? fault() : text(pkg.shortName, ": ", r.error.message));
            mine ~= rs.length;
            profileAt[rs.length] = RequestProfile(tp.profile.dflags.dup, tp.profile.runtimeEnvironment.dup,
                tp.profile.testLegs.dup);
            rs ~= r.value;
        }
        testRequests ~= mine;
    }
    // `ci commits build-each` (M11): packages' default configurations as
    // applications, built with dub's `debug` build type, as `dub build` does.
    foreach (name; applications)
    {
        auto request = ResolveRequest(directory: root, subPackage: name, buildType: "debug", platform: platform);
        foreach (n, s; registry.value)
            request.registry[n] = s;
        auto r = resolveOnce(request);
        if (r.hasError)
            return Planned(fault() ? fault() : text(name, ": ", r.error.message));
        rs ~= r.value;
    }
    // BGH2: the same, for another host, against the platform its toolchain's
    // compiler derives (BGH1). The hosts in order, so the plan is the same in
    // every run; and over an array, not the AA itself: a `return` of
    // `Planned` from an AA `foreach` body (a delegate) reached the caller
    // corrupted.
    foreach (config; hostApplications.keys.sort.release)
    {
        BuildPlatform hp;
        if (const why = hostPlatform(config, hp))
            return Planned(why);
        foreach (name; hostApplications[config])
        {
            // `debug`, as `dub build` builds, unless the caller names one
            // (`ci test --build-only --host … -b checked`, as Nix builds them).
            auto request = ResolveRequest(directory: root, subPackage: name,
                buildType: testBuildType.length ? testBuildType : "debug", platform: hp.dup);
            // The variables its recipes read for this host (`SPARKLES_ANDROID_MIN_SDK`).
            if (table.hasValue)
                if (const entry = table.value.host(config))
                    foreach (variable, value; entry.environment)
                        request.environment[variable] = value;
            foreach (n, s; registry.value)
                request.registry[n] = s;
            auto r = resolveOnce(request);
            if (r.hasError)
                return Planned(fault() ? fault() : text(name, " for ", config, ": ", r.error.message));
            rs ~= r.value;
        }
    }
    // CIC8: single-file packages (examples), as applications built with
    // dub's `debug` build type, their in-tree dependencies the worktree's.
    // The planner knows a package by its name, and two Markdown examples may
    // both be `readme_demo`: each single file is planned under its name and
    // its directory's digest, relative to the worktree
    // (`readme_demo~1a2b3c4d`), whatever else the run plans, so its name and
    // keys hold across runs and worktrees; its binary keeps its name.
    string[string] singleFileOf;
    foreach (file; singleFiles)
    {
        auto request = ResolveRequest(singleFile: file, buildType: "debug", platform: platform,
            inTree: [read.value.rootName: root]);
        foreach (n, s; registry.value)
            request.registry[n] = s;
        auto r = resolveOnce(request);
        if (r.hasError)
        {
            p.singleFileErrors[file] = fault() ? fault() : r.error.message;
            continue;
        }
        const apart = keptApart(r.value.rootPackage, file, root);
        if (auto other = apart in singleFileOf)
        {
            p.singleFileErrors[file] = text("its package name, ", r.value.rootPackage, ", is ", *other,
                "'s too, in the same directory");
            continue;
        }
        renameRoot(r.value, apart);
        singleFileOf[apart] = file;
        rs ~= r.value;
    }
    // E7: a package command's requests, each as `dub build` resolves it: a
    // sub-package, a package directory or a single-file package, in its
    // configuration and build type. A single file's in-tree dependencies by
    // version are the worktree's, as an example's are.
    size_t[] requestIndex;
    foreach (ref pr; requests)
    {
        auto request = pr.singleFile.length
            ? ResolveRequest(singleFile: pr.singleFile, configuration: pr.configuration, buildType: pr.buildType,
                platform: platform, inTree: [read.value.rootName: root])
            : ResolveRequest(directory: pr.subPackage.length ? root : pr.directory, subPackage: pr.subPackage,
                configuration: pr.configuration, buildType: pr.buildType, platform: platform);
        request.environment = processEnvironment();
        foreach (n, s; registry.value)
            request.registry[n] = s;
        auto r = resolveOnce(request);
        const name = pr.subPackage.length ? ":" ~ pr.subPackage : pr.singleFile.length ? pr.singleFile : pr.directory;
        if (r.hasError)
            return Planned(fault() ? fault() : text(name, ": ", r.error.message));
        requestIndex ~= rs.length;
        rs ~= r.value;
    }
    // D61: the programs each test runs, declared beside its package's recipe,
    // planned as requests of their own whose tests do not run.
    TestProgram[] programs;
    string[][string] testTools;
    {
        import std.json : JSONException, JSONType, parseJSON;

        string[] testDirectories, testPackages;
        foreach (ref pkg; graph.value.packages)
            if (chosen(pkg.shortName))
            {
                testDirectories ~= pkg.path.length ? root ~ "/" ~ pkg.path : root;
                testPackages ~= pkg.shortName;
            }
        foreach (ti, dir; testDirectories)
        {
            const file = dir ~ "/test-programs.json";
            string json;
            if (!tree.readText(file, json))
                continue;
            try
            {
                // D62: a test whose subject is dub declares it, with its reason.
                if (auto declaredTools = "tools" in parseJSON(json))
                    foreach (entry; declaredTools.array)
                    {
                        if (entry["name"].str != "dub" || !("reason" in entry) || !entry["reason"].str.length)
                            return Planned(text(file, ": a test may declare only `dub`, with a reason (D62)"));
                        testTools[testPackages[ti]] ~= "dub";
                    }
                const parsed = parseJSON(json);
                foreach (entry; "programs" in parsed ? parsed["programs"].array : null)
                {
                    const at = buildNormalizedPath(dir, entry["directory"].str);
                    string sub;
                    foreach (ref pkg; graph.value.packages)
                        if ((pkg.path.length ? root ~ "/" ~ pkg.path : root) == at)
                            sub = pkg.shortName;
                    auto request = ResolveRequest(directory: sub.length ? root : at, subPackage: sub,
                        configuration: entry["configuration"].str, buildType: entry["buildType"].str,
                        platform: platform,
                        testRoot: "testRoot" in entry && entry["testRoot"].type == JSONType.true_);
                    foreach (n, s; registry.value)
                        request.registry[n] = s;
                    auto r = resolveOnce(request);
                    if (r.hasError)
                        return Planned(fault() ? fault() : text(file, ": ", r.error.message));
                    // A program is built as each test that runs it is (M12): once
                    // per distinct profile flags among them, a sanitized test
                    // running a sanitized program.
                    size_t[string] programOf;
                    foreach (test; testRequests[ti])
                    {
                        const flags = test in profileAt ? profileAt[test].dflags.dup : null;
                        const flagsKey = flags.join("\x1f");
                        if (flagsKey !in programOf)
                        {
                            programOf[flagsKey] = rs.length;
                            if (flags.length)
                                profileAt[rs.length] = RequestProfile(flags.dup);
                            rs ~= r.value;
                        }
                        programs ~= TestProgram(test: test, program: programOf[flagsKey],
                            variable: entry["variable"].str);
                    }
                }
            }
            catch (JSONException e)
                return Planned(text(file, ": ", e.msg));
        }
    }
    // The variables the resolved values refer to: the build platform's
    // requests pass none, a host's its entry's (BGH4). Each is recorded under
    // its platform (`recipe:<config>:NAME`): the table supplies it, not this
    // process's environment, and the plan request holds the table (BGP2).
    // A package command's requests (E7) read this process's, as dub does:
    // each such variable is recorded by its name, which a kept plan reads
    // again. What each read came from is recorded, not told from its name.
    foreach (ri, ref r; rs)
        foreach (name; r.environmentInputs)
        {
            if (requestIndex.canFind(ri))
            {
                const value = environment.get(name);
                tree.noteEnvironment(name, value, value !is null);
                continue;
            }
            const entry = table.hasValue && r.platform.config != table.value.build
                ? table.value.host(r.platform.config) : null;
            const value = entry is null ? null : name in entry.environment;
            tree.noteEnvironment("recipe:" ~ r.platform.config ~ ":" ~ name, value is null ? null : *value,
                value !is null, EnvironmentSource.table);
        }

    auto pkgConfig = new RecordingPkgConfig(answers(d.pkgConfig), tree, d.pkgConfigVariables.dup);
    // A generator's requests (§7): the shader compiler's application and a
    // package's device configuration, by the package's directory.
    PlanExpected!(Resolution, PlanError) resolveTool(string directory, string configuration) @safe
    {
        foreach (ref pkg; graph.value.packages)
            if (root ~ "/" ~ pkg.path == directory)
            {
                auto request = ResolveRequest(directory: root, subPackage: pkg.shortName,
                    configuration: configuration, platform: platform);
                foreach (n, s; registry.value)
                    request.registry[n] = s;
                auto r = resolveOnce(request);
                if (r.hasError)
                    return planErr!Resolution(PlanError(text(pkg.shortName, ": ", r.error.message)));
                return planOk!PlanError(r.value);
            }
        return planErr!Resolution(PlanError("a generator names a directory that holds no package", directory));
    }
    // `lint` false only for oracle 8's revert check: without it a test can
    // misread a dependency's aggregate.
    // BGV5: the findings in a package that is not the repository's, the
    // registry's or a clone outside the tree or in a `.deps` directory (the
    // comparison snippets'), are reported without failing the plan.
    string[] thirdParty = registry.value.keys;
    foreach (ref r; rs)
        foreach (ref t; r.targets)
        {
            const name = t.package_.split(":")[0];
            const clone = !t.directory.startsWith(root ~ "/") || t.directory.canFind("/.deps/");
            if (name != read.value.rootName && clone && !thirdParty.canFind(name))
                thirdParty ~= name;
        }
    auto options = PlanOptions(ToolchainIdentity(platform.compiler, toolchain), lint ? layoutLint() : null, thirdParty,
        pkgConfig);
    options.build = platform;
    // BGH6, BGH7: each other host's toolchain, and its libraries through its
    // own `pkg-config` directory alone.
    foreach (config, ref h; tools.hosts)
    {
        options.hostToolchains[config] = ToolchainIdentity("ldc", h.identity);
        const entry = table.hasValue ? table.value.host(config) : null;
        if (entry !is null && entry.pkgConfigLibdir.length)
        {
            string[string] vars = ["PKG_CONFIG_LIBDIR": entry.pkgConfigLibdir, "PKG_CONFIG_PATH": ""];
            options.hostPkgConfigs[config] = new RecordingPkgConfig(
                new MemoPkgConfig(new SystemPkgConfig(d.pkgConfig, vars.dup)), tree, vars, config);
        }
    }
    options.resolveTool = &resolveTool;
    options.memo = planMemo;
    // BGP6: the scans that hold.
    HeldScans held;
    if (partial !is null)
    {
        auto spanHeld = PlanSpan("held scans");
        held = HeldScans(partial.parts, partial.held, partial.links);
        options.held = &held;
    }
    options.root = root;
    auto profileOf = new RequestProfile[](rs.length);
    foreach (ri, profile; profileAt)
        profileOf[ri] = profile;
    options.profiles = profileOf;
    const spanV = planSpanBegin("planVariants");
    auto planned = planVariants(rs, options, tree);
    planSpanEnd(spanV);
    if (planned.hasError)
        return Planned(text(planned.error));
    p.plan = planned.value;
    p.reads = tree.reads;
    p.requests = rs.length;
    foreach (ref r; rs)
        p.targets += r.targets.length;
    foreach (ref r; rs)
        foreach (ref t; r.targets)
            if (!p.packageDirectories.canFind(t.directory))
                p.packageDirectories ~= t.directory;

    const spanA = planSpanBegin("planActions");
    auto g = planActions(p.plan, rs, root, tools, attempts, programs);
    planSpanEnd(spanA);
    if (g.hasError)
        return Planned(text(g.error));
    p.graph = g.value;
    foreach (ref a; p.graph.actions)
        if (a.kind == ActionKind.link && a.variant < p.plan.variants.length)
            foreach (file; singleFiles)
                if (p.plan.variants[a.variant].settings.sourceFiles.canFind(file))
                    p.singleFileLinks[file] = a.id.text;
    foreach (ri; requestIndex)
        p.artifacts ~= artifactOf(p, ri, rs[ri]);
    {
        auto spanR = PlanSpan("render");
    p.text = render(p.graph, root);
    }
    p.testTools = testTools;
    p.requestsTaken = requestsTaken;
    if (partial !is null)
    {
        import sparkles.base.logger : trace;

        trace(i"plan: $(partial.failed) of its reads changed ($(partial.why)): $(requestsTaken) of $(p.resolved.length) requests as kept, $(held.closureOf.length) of $(held.parts.closures.length) closures hold, $(held.listingOf.length) of $(held.parts.listings.length) listings");
    }
    return p;
}

/**
What request `ri` of `p`'s plan makes (E7), as dub names and places it: the
link of its root variant, or for a library its archive, and the root's
target and working directories.
*/
private RequestArtifact artifactOf(const ref Planned p, size_t ri, const ref Resolution r)
{
    import sparkles.build_graph.actions : artifactName;
    import sparkles.build_primitives.resolve.settings : TargetType;

    RequestArtifact artifact;
    if (ri >= p.plan.requests.length || !p.plan.requests[ri].length)
        return artifact;
    const vi = p.plan.requests[ri][0];
    const v = &p.plan.variants[vi];
    const t = &r.targets[0];
    artifact.targetPath = t.settings.targetPath.length ? t.settings.targetPath : t.directory;
    artifact.workingDirectory = t.settings.workingDirectory;
    artifact.executable = v.settings.targetType == TargetType.executable;
    // A link's binary, or a library's archive: a compile's output under
    // LDC, an archive action's under DMD.
    const name = artifactName(*v);
    int best = -1;
    foreach (ref a; p.graph.actions)
    {
        if (a.variant != vi)
            continue;
        const rank = a.kind == ActionKind.link ? 2 : a.kind == ActionKind.archive ? 1
            : a.kind == ActionKind.compile ? 0 : -1;
        if (rank <= best)
            continue;
        foreach (ref o; a.outputs)
            if (o.path == name)
            {
                artifact.task = a.id.text;
                artifact.file = o.path;
                best = rank;
            }
    }
    return artifact;
}

// One process's `pkg-config` answers, which no worktree file decides: the
// gate plans many times, and each plan still records every query it makes.
__gshared PkgConfigDriver pkgConfigMemo;

PkgConfigDriver answers(string executable)
{
    if (pkgConfigMemo is null)
        pkgConfigMemo = new MemoPkgConfig(new StoredPkgConfig(new SystemPkgConfig(executable), executable,
            pkgConfigAnswerDir, pkgConfigAnswersWritable));
    return pkgConfigMemo;
}

/// Forgets the answers: the next plan asks `pkg-config` again (an oracle that
/// changes its search path between plans).
void forgetPkgConfigAnswers() { pkgConfigMemo = null; }

final class MemoPkgConfig : PkgConfigDriver
{
    private PkgConfigDriver inner;
    private bool[string] exists_;
    private string[string] libs_, cflags_, pc_;
    private bool[string] libsOk, cflagsOk;
    private string[] path_;
    private bool searched;
    private string[][string] requires_;

    this(PkgConfigDriver inner) @safe { this.inner = inner; }

    bool exists(string name) @safe
    {
        if (auto e = name in exists_)
            return *e;
        return exists_[name] = inner.exists(name);
    }

    bool libs(const string[] names, out string output) @safe
    {
        const key = names.join(" ");
        if (key !in libsOk)
        {
            string o;
            libsOk[key] = inner.libs(names, o);
            libs_[key] = o;
        }
        output = libs_[key];
        return libsOk[key];
    }

    bool cflags(const string[] names, out string output) @safe
    {
        const key = names.join(" ");
        if (key !in cflagsOk)
        {
            string o;
            cflagsOk[key] = inner.cflags(names, o);
            cflags_[key] = o;
        }
        output = cflags_[key];
        return cflagsOk[key];
    }

    string pcFile(string name) @safe
    {
        if (auto p = name in pc_)
            return *p;
        return pc_[name] = inner.pcFile(name);
    }

    string[] searchPath() @safe
    {
        if (!searched)
        {
            path_ = inner.searchPath();
            searched = true;
        }
        return path_.dup;
    }

    string[] requires(string name) @safe
    {
        if (auto r = name in requires_)
            return (*r).dup;
        return (requires_[name] = inner.requires(name)).dup;
    }
}

// The graph as text: actions sorted by id, then edges.
string render(ref const ActionGraph g, string root) @safe
{
    string[] blocks;
    foreach (ref a; g.actions)
    {
        string b = text(a.id.text, "  weight=", a.weight, a.provisional ? "  provisional" : "", "\n");
        b ~= a.action.match!(
            (ref const ProcessAction p) => text("  run ", p.argv.join(" "), p.cwd.length ? "  (in " ~ p.cwd ~ ")" : "", "\n"),
            (ref const InProcessAction i) => text("  in-process ", i.handler, " ", i.arguments.length, " arguments\n"),
            (ref const InertAction x) => text("  inert ", x.note, "\n"));
        foreach (o; a.outputs)
            b ~= text("  out $OUT/", o.path, o.tree ? "/**" : "", "\n");
        blocks ~= b;
    }
    blocks.sort;
    string[] edges = g.edges.map!(e => text(e.prerequisite.text, " -", e.condition, "-> ", e.dependent.text)).array;
    edges.sort;
    return blocks.join("") ~ "edges\n" ~ edges.map!(e => "  " ~ e ~ "\n").join("");
}

// Oracle 14, invariant 7, on a package of the repository: its coverage
// attempt and plain fallback, and its plain test alone. The plain compile
// behind the `onFailure` edge must be the plain test's: one id, one argument

// One file operation of a system-call trace.
struct TraceEvent
{
    int pid;
    string call;
    string path;    // absolute; empty for an operation on a held descriptor itself
    bool fromRoot;  // named from the process's root or current directory
    bool ok;
    string args;    // the call's arguments, as strace prints them
    string ret;     // its result: `3`, `-1 ENOENT (No such file or directory)`
}

// Parses `strace -f -y -e trace=%file` output, joining resumed calls.
TraceEvent[] parseTrace(string trace, string cwd)
{
    import std.string : indexOf, lastIndexOf, strip;

    TraceEvent[] events;
    string[int] unfinished;
    foreach (raw; trace.split('\n'))
    {
        string line = raw.strip;
        if (line.length == 0)
            continue;
        const space = line.indexOf(' ');
        if (space < 0)
            continue;
        int pid;
        try
            pid = line[0 .. space].to!int;
        catch (Exception)
            continue;
        string body_ = line[space + 1 .. $].strip;
        if (body_.endsWith("<unfinished ...>"))
        {
            unfinished[pid] = body_[0 .. $ - "<unfinished ...>".length];
            continue;
        }
        if (body_.startsWith("<..."))
        {
            const resumed = body_.indexOf("resumed>");
            if (resumed < 0 || pid !in unfinished)
                continue;
            body_ = unfinished[pid] ~ body_[resumed + "resumed>".length .. $];
            unfinished.remove(pid);
        }
        if (body_.startsWith("+++") || body_.startsWith("---"))
            continue;
        const open = body_.indexOf('(');
        const eq = body_.lastIndexOf(") = ");
        if (open < 0 || eq < 0)
            continue;
        TraceEvent e;
        e.pid = pid;
        e.call = body_[0 .. open];
        const args = body_[open + 1 .. eq];
        const ret = body_[eq + 4 .. $];
        e.ok = !ret.startsWith("-1");
        e.args = args.idup;
        e.ret = ret.idup;
        string base, name;
        size_t i;
        if (args.startsWith("AT_FDCWD"))
        {
            e.fromRoot = true;
            base = cwd;
            i = "AT_FDCWD".length;
            while (i < args.length && args[i] != '"')
                ++i;
            name = quoted(args, i);
        }
        else if (args.startsWith("\""))
        {
            e.fromRoot = true;
            base = cwd;
            name = quoted(args, i);
        }
        else
        {
            const lt = args.indexOf('<');
            const gt = args.indexOf(">,");
            if (lt < 0 || gt < 0)
                continue; // a descriptor without a path: not a lookup
            base = args[lt + 1 .. gt];
            i = gt;
            while (i < args.length && args[i] != '"')
                ++i;
            name = i < args.length ? quoted(args, i) : null;
        }
        if (name.length == 0)
            e.path = null; // the descriptor itself (AT_EMPTY_PATH)
        else
            e.path = name.startsWith("/") ? buildNormalizedPath(name) : buildNormalizedPath(base, name);
        events ~= e;
    }
    return events;
}

// The C string literal at `args[i]`, which is `"`; advances past it.
string quoted(string args, ref size_t i)
{
    string s;
    ++i;
    for (; i < args.length && args[i] != '"'; ++i)
    {
        if (args[i] == '\\' && i + 1 < args.length)
        {
            ++i;
            s ~= args[i] == 'n' ? '\n' : args[i];
        }
        else
            s ~= args[i];
    }
    ++i;
    return s;
}

// The executable `name` on `PATH`, by absolute path, its links resolved.
string onPath(string name)
{
    import std.file : exists, isFile, readLink, isSymlink;
    import std.path : absolutePath;

    foreach (dir; environment.get("PATH", "").split(':'))
    {
        const p = buildPath(dir, name);
        if (dir.length && exists(p) && isFile(p))
            return p;
    }
    return null;
}

/*
E3's local execution, by hand: plans the test root of the package `only`
(`:versions`), with the toolchain from `PATH` by absolute path, and runs its
actions into `into` on the task-DAG executor: compiles, archives and the
link with the fixed environment, then the test. Prints each task's lines
and its outcome; the exit status is the run's.
*/
/// Oracle 3: whether a run traces its compiles (`--trace-compiles`).
__gshared bool traceCompiles;
/// `plan-graph --run --runner-core`: tests through the runner core (CIC11).
__gshared bool runnerCore;
/// BGK6 by hand: compiles run as with a compiler without the fork's
/// dependency output (`--no-dependency-output`).
__gshared bool noDependencyOutput;
/// Oracle 3 over an earlier traced run, running nothing (`--oracle3-only`).
__gshared bool oracle3Only;

/// `<n>s`, `<n>m`, `<n>h` or `0` as a duration, or null; `<n>` has at most
/// seven digits, so no duration overflows.
Nullable!Duration parseLimit(string s)
{
    import std.ascii : isDigit;
    import std.algorithm.searching : all;

    if (s == "0")
        return Nullable!Duration(Duration.zero);
    if (s.length < 2 || s.length > 8 || !s[0 .. $ - 1].all!isDigit)
        return Nullable!Duration.init;
    const n = s[0 .. $ - 1].to!long;
    switch (s[$ - 1])
    {
        case 's': return Nullable!Duration(n.seconds);
        case 'm': return Nullable!Duration(n.minutes);
        case 'h': return Nullable!Duration(n.hours);
        default: return Nullable!Duration.init;
    }
}

@("graph_driver.parseLimit")
@system unittest
{
    assert(parseLimit("90s").get == 90.seconds && parseLimit("2h").get == 2.hours);
    assert(parseLimit("0").get == Duration.zero);
    assert(parseLimit("m").isNull && parseLimit("5d").isNull && parseLimit("-1m").isNull);
}

/// `SPARKLES_STORE_LAYOUT_IDLE`, the age after which a run prunes an older
/// layout (BGS10); one that is no age is reported and a week is used.
string layoutIdle()
{
    import std.stdio : stderr;

    const age = environment.get("SPARKLES_STORE_LAYOUT_IDLE", "");
    if (age.length && parseAge(age).isNull)
    {
        stderr.writeln("ci: SPARKLES_STORE_LAYOUT_IDLE is no age (<n>d, <n>h, <n>m, <n>s or 0): ", age,
            "; pruning layouts idle a week");
        return null;
    }
    return age;
}

/// The store operation that prunes the older layouts idle for `age`, or
/// for BGS10's week when `age` is empty or no age. `run` names a run's own
/// pruning, which leaves a layout without a layout lock (store ST29).
string pruneLayoutsOp(string age, bool run = false)
{
    const a = age.length ? parseAge(age) : Nullable!Duration.init;
    const op = run ? "prune-layouts-run" : "prune-layouts";
    return a.isNull ? op : text(op, "=", a.get.total!"seconds");
}

/// An age: `<n>d` (at most six digits) as well as `parseLimit`'s forms, or
/// null.
Nullable!Duration parseAge(string s)
{
    import std.ascii : isDigit;
    import std.algorithm.searching : all;

    if (s.length >= 2 && s.length <= 7 && s[$ - 1] == 'd' && s[0 .. $ - 1].all!isDigit)
        return Nullable!Duration(s[0 .. $ - 1].to!long.days);
    return parseLimit(s);
}

@("graph_driver.parseAge")
@system unittest
{
    assert(parseAge("7d").get == 7.days && parseAge("12h").get == 12.hours && parseAge("0").get == Duration.zero);
    assert(parseAge("d").isNull && parseAge("1w").isNull && parseAge("99999999999999999999d").isNull);
    assert(parseAge("9999999d").isNull && parseAge("999999d").get == 999_999.days);
    assert(parseLimit("99999999999999999999h").isNull && parseLimit("9999999h").get == 9_999_999.hours);
    assert(pruneLayoutsOp("") == "prune-layouts" && pruneLayoutsOp("2d") == "prune-layouts=172800");
    assert(pruneLayoutsOp("0") == "prune-layouts=0" && pruneLayoutsOp("soon") == "prune-layouts");
    assert(pruneLayoutsOp("2d", run: true) == "prune-layouts-run=172800" && pruneLayoutsOp("", run: true) == "prune-layouts-run");
}

/// The weight a run admits at once; 0 for one per processor.
__gshared uint runJobs;

/// A test's limit (`--test-timeout=`, BGA12); `Duration.max` keeps the default.
__gshared Duration testTimeout = Duration.max;

/// What a run confines (D39's spike).
enum Confinement
{
    none,   ///
    builds, /// compiles, archives, links and generators
    tests,  /// those and the tests
}

/**
One request of a package command (`ci build`, `ci run`, build-graph E7): a
package, in a configuration and under a build type, as `dub build` builds it.
Exactly one of `subPackage`, `directory` and `singleFile` names the package.
*/
struct PackageRequest
{
    string subPackage;    /// a sub-package of the root recipe, by its short name (`base`)
    string directory;     /// a package's directory, absolute
    string singleFile;    /// a single-file package (BGR6), absolute
    string configuration; /// null for the package's default one
    string buildType = "debug"; /// dub's default build type

    /// The request as a plan request holds it (BGP2).
    string toString() const @safe pure
        => listed([subPackage, directory, singleFile, configuration, buildType]);
}

/// What a run asks for, beyond its package.
struct RunOptions
{
    /// CIC29: say, before the run, how many actions it planned, by kind.
    bool announcePlan;
    string into;   /// the run directory, absolute; made when missing
    string cache;  /// the cache directory holding the store; empty runs without one
    bool check;    /// BGS9's determinism check
    string[] checkTasks; /// with `check`, the tasks it checks (CIC13's sample); empty for every keyed one
    /// The tasks to run, each an id or a prefix only one id has, with every
    /// action they need; empty runs the whole plan.
    string[] tasks;
    /// With `check`, the result key each task is compared with, by task.
    string[string] checkKeys;
    /// BGS9: `RunLayout.suspects`: differing results to remove at the run's
    /// end, or, with `check`, the file to name those it could not remove.
    string suspects;
    string[] replaceTasks; /// BGS7: tasks whose published result a fresh execution replaces
    Confinement confine;    /// D39's spike
    bool traceCompiles;     /// oracle 3: every compile under `strace`
    /// Oracle 16: no admission gate over memory and disks (CIC23), whose tests
    /// are its own. A file system filled by a run's own last action then fails
    /// its publication rather than the run, which the gate cancels under the
    /// floor; and two compiles a cancellation needs running at once fit the
    /// run's cap whatever the host has free, which the gate's headroom follows.
    bool withoutGate;
    /// BGP2: take the plan kept for this request when nothing it read has
    /// changed, and keep the plan made otherwise (beside the store, in
    /// `cache`). For callers that read only what $(LREF Planned) carries but
    /// its variant plan, which a reused plan does not.
    bool reusePlan;
    /// BGP2's oracle: plan, or take the kept plan, keep it, and run nothing.
    bool planOnly;
    uint jobs;              /// the weight admitted at once; 0 for one per processor
    bool echo;              /// the reporter's lines also go to standard output
    bool failFast;          /// cancel the rest at the first failure
    bool noLayoutLint;      /// plan without BGV4's lint (oracle 8's revert check)
    /// Every test node's lines in the transcript, whatever its output
    /// policy (TDO3): oracle 2 compares each test's verdict with `dub test`'s.
    bool replayOutput;
    double hashSample = 1.0 / 64; /// BGS6: the fraction of hits a lookup rehashes
    /// Tests run through the runner core, as `test:leg` actions (CIC11),
    /// instead of as their binaries' own processes.
    bool runnerCore;
    /// The packages whose test roots to plan, with `only` null; empty plans
    /// every one.
    string[] packages;
    /// The legs each test binary runs in (CIC11, CIC14); empty keeps the
    /// graph's default.
    TestLeg[] legs;
    /// CIC7: each test a `-cov` attempt, its plain test the fallback.
    bool coverage;
    /// `ci test --build-only`: the test binaries and what they link, and no
    /// test.
    bool buildOnly;
    /// The transcript's form, or a dry run (CIC1).
    RunReporting reporting;
    /// CIC12: the kinds whose actions must reuse a stored result.
    string[] requireCached;
    /// `--sanitize address` (M8): flags every compile and link of the test
    /// roots takes, their dependency libraries' too, and the variables their
    /// tests run with: the profile of each test request (M12).
    string[] extraFlags;
    EnvEntry[] runtimeEnvironment; /// ditto
    /// Test roots planned again, beside the others, with a profile of their
    /// own (M12): `ci pipeline`'s sanitized tests in its one graph.
    TestProfile[] profiles;
    /// Runner options a package's legs add, by its name (`sparkles:base`).
    string[][string] testArguments;
    /// Short names of packages running slow tests in the parallel coverage leg (CIC11).
    string[] slowPackages;
    /// CIC23: the packages, by name, whose legs run a narrower selection than
    /// their whole legs (a caller's `-- -i x`, `--slow --tests x`): their peaks
    /// and wall times predict nothing. Runner options that select the whole
    /// leg (every special mode its package has, every slow test) are not a
    /// narrowing; one of a package's two special modes is.
    string[] narrowed;
    /// Single-file packages to plan as applications (CIC8): examples.
    string[] singleFiles;
    /// For a dry run: the text of each single file that is not written yet,
    /// by its absolute path (CIC1: a dry run writes nothing).
    string[string] unwritten;
    /// Packages to plan in their default configurations, as `dub build`
    /// builds them (`ci commits build-each`).
    string[] applications;
    /// Packages to plan in their default configurations for another host,
    /// by the host's `config` (build-graph SPEC BGH2): as `pkgsCross.<host>`
    /// builds them, with the toolchain table's entry for the host.
    string[][string] hostApplications;
    /// A package command's requests (E7), each planned as `dub build` plans
    /// it; the plan's `artifacts` say what each makes, in this order.
    PackageRequest[] requests;
    /// The configuration each test root copies (`ci test -c`, as `dub test
    /// -c` names it), and its build type (`-b`); null for dub's defaults.
    string testConfiguration;
    string testBuildType; /// ditto
    /// The client's own in-process actions, by name.
    InProcessHandler[string] handlers;
    /// Those of `handlers` whose actions the client keys, answering for the
    /// key covering what they read (BGT1, `RunLayout.keyedHandlers`).
    string[] keyedHandlers;
    /// BGS8's explain: every action looked up, nothing executed or written;
    /// `GraphRun.stats.explained` holds the verdicts.
    bool explain;
    /// Changes the tools found on `PATH` before the toolchain is identified
    /// (oracle 9's substitutions).
    void delegate(ref Tools) adjustTools;
    /// Changes the plan before it runs (the oracles' wrapped actions).
    void delegate(ref Planned) adjustPlan;
    /// Changes the process a task runs, after its key is planned: a tool that
    /// behaves otherwise under the same key (oracle 19's nondeterministic
    /// compiler). Called with each process task's id and its concrete action.
    void delegate(string task, ref ProcessAction concrete) adjustExecution;
}

/// What a run of the graph did.
struct GraphRun
{
    string error;        /// why it could not run; null when it ran
    string into;         /// its run directory; a check's is discarded after it (BGS9)
    Planned plan;        ///
    Toolchain toolchain; ///
    int exitCode;        /// the run's
    RunStats stats;      /// what each action did (BGS8, BGK1)
    string log;          /// the reporter's lines
    string dubCalls;     /// what tests passed to `dub` (BGX1); empty when none ran it
    bool planReused;     /// BGP2: the plan was the one kept for its request, not made
    size_t planTaken;    /// BGP6: the requests a plan made in part took from the one kept
    /// CIC29: when planning began, and how long each step from it to the
    /// run's end took; the caller adds the steps before and after.
    MonoTime began;
    Phases phases;       /// ditto
    /// CIC29: each watched file system's free space at the start and the end.
    DiskChange[] disks;
}

// ── BGP2: a plan kept while nothing it read changes ────────────────────────

// The variables `pkg-config`, or a wrapper around it, may read: the request
// holds each, so a change plans again. The Nix wrapper rebuilds
// `PKG_CONFIG_PATH` from role variables (`PKG_CONFIG_PATH_<role>`).
private string[string] pkgConfigEnvironment() @safe
{
    // The directories compilers search by themselves: `pkg-config` leaves
    // their `-I` and `-L` flags out of what it answers, reading nothing there.
    string[string] vars;
    foreach (name, value; (() @trusted => environment.toAA())())
        if (name.startsWith("PKG_CONFIG") || name.startsWith("NIX_PKG_CONFIG") || systemDirectories.canFind(name))
            vars[name] = value;
    return vars;
}

// The variables whose directories a compiler searches by itself.
private immutable string[] systemDirectories = ["CPATH", "C_INCLUDE_PATH", "CPLUS_INCLUDE_PATH", "CPP_INCLUDE_PATH",
    "OBJC_INCLUDE_PATH", "INCLUDE", "LIBRARY_PATH"];

// Whether `pkg-config` searches the directories the variable `name`, one of
// `pkgConfigEnvironment`'s, names.
private bool namesSearchedDirectories(string name) @safe pure
    => !systemDirectories.canFind(name) && (name.canFind("PATH") || name.canFind("DIR"));

// `items` as one text, each after its length: no two lists share one.
private string listed(const string[] items) @safe pure
{
    string s = text(items.length, ":");
    foreach (i; items)
        s ~= text(i.length, ":", i);
    return s;
}

// The request a plan answers: what planning reads that its read set does not
// hold. `ci`'s own binary is in it, so a rebuilt `ci` plans again, and so is
// the toolchain table's digest, so a host's variables it supplies need not be
// read again.
private string planRequestOf(string root, string only, const ref Tools tools, string toolchain, bool lint,
    const string[] packages, bool coverage, const string[] singleFiles, const string[] applications,
    const string[][string] hostApplications, const PackageRequest[] requests, string testConfiguration,
    string testBuildType, const RequestProfile base = RequestProfile.init, const TestProfile[] profiles = null)
{
    import std.algorithm.sorting : sort;
    import std.array : join;
    import std.file : thisExePath;
    import sparkles.build_graph.store : formatVersion, layoutVersion;
    import plan_reuse : planRequest;

    const exe = thisExePath;
    const d = driverEnvironment();
    string[] parts = [
        text("store ", layoutVersion, " ", formatVersion),
        "ci " ~ exe ~ " " ~ ambientIdentity(exe),
        "root " ~ root, "only " ~ only, "toolchain " ~ toolchain, text("lint ", lint),
        "packages " ~ listed(packages), text("coverage ", coverage), "single " ~ listed(singleFiles),
        "applications " ~ listed(applications), "host " ~ host().join(" "),
        "toolchains " ~ environment.get("SPARKLES_TOOLCHAINS", "") ~ " " ~ toolchainTableDigest(),
        "sources " ~ d.sources, "pkg-config " ~ d.pkgConfig,
    ];
    foreach (ref r; requests)
        parts ~= "request " ~ r.toString;
    if (testConfiguration.length || testBuildType.length)
        parts ~= "test " ~ listed([testConfiguration, testBuildType]);
    parts ~= "profile " ~ profileText(base);
    foreach (ref tp; profiles)
        parts ~= "profile " ~ listed(tp.packages) ~ " " ~ profileText(tp.profile);
    foreach (config; hostApplications.keys.sort.release)
        parts ~= "for " ~ listed([config]) ~ listed(hostApplications[config]);
    const vars = pkgConfigEnvironment();
    foreach (name; vars.keys.sort.release)
        parts ~= "env " ~ name ~ "=" ~ vars[name];
    return planRequest(tools, parts);
}

/// M12, BGP2: a kept plan is keyed on its test requests' profiles: the base
/// one (`--sanitize`) and each set planned again.
@("graph_driver.planRequestOf.keysOnProfiles")
@system unittest
{
    import sparkles.build_primitives.task.action : EnvEntry;

    const Tools tools;
    string requestWith(const RequestProfile base, const TestProfile[] profiles)
        => planRequestOf("/r", null, tools, "t", true, ["base"], false, null, null, null, null, null, null,
            base, profiles);

    auto sanitize = RequestProfile(["-fsanitize=address"], [EnvEntry("ASAN_OPTIONS", "x")],
        [TestLeg(8, false, "sanitize")]);
    const plain = requestWith(RequestProfile.init, null);
    assert(plain == requestWith(RequestProfile.init, null), "the same request, the same key");
    assert(plain != requestWith(sanitize, null));
    assert(plain != requestWith(RequestProfile.init, [TestProfile(["base"], sanitize)]));
    assert(requestWith(RequestProfile.init, [TestProfile(["base"], sanitize)])
        != requestWith(RequestProfile.init, [TestProfile(["versions"], sanitize)]));
}

// `ci`'s own binary's identity (device, inode, size, modification and change
// times) as text; empty when it cannot be stat'ed.
private string ambientIdentity(string path) @safe
{
    version (Posix)
    {
        import core.sys.posix.sys.stat : stat, stat_t;
        import std.string : toStringz;

        stat_t st;
        const z = path.toStringz;
        if (!path.length || (() @trusted => stat(z, &st))() != 0)
            return null;
        // The time fields' names follow each druntime `stat_t`: `st_mtim`
        // (x86_64 Linux), `st_mtimespec` (Darwin), `st_mtimensec` (aarch64
        // Linux).
        static if (__traits(compiles, st.st_mtim))
            return text(st.st_dev, " ", st.st_ino, " ", st.st_size, " ", st.st_mtim.tv_sec, ".", st.st_mtim.tv_nsec,
                " ", st.st_ctim.tv_sec, ".", st.st_ctim.tv_nsec);
        else static if (__traits(compiles, st.st_mtimespec))
            return text(st.st_dev, " ", st.st_ino, " ", st.st_size, " ", st.st_mtimespec.tv_sec, ".",
                st.st_mtimespec.tv_nsec, " ", st.st_ctimespec.tv_sec, ".", st.st_ctimespec.tv_nsec);
        else static if (__traits(compiles, st.st_mtimensec))
            return text(st.st_dev, " ", st.st_ino, " ", st.st_size, " ", st.st_mtime, ".", st.st_mtimensec,
                " ", st.st_ctime, ".", st.st_ctimensec);
        else
            return text(st.st_dev, " ", st.st_ino, " ", st.st_size, " ", st.st_mtime, " ", st.st_ctime);
    }
    else
        return null;
}

// Whether `path` is absolute, in the Nix store, and climbs nowhere.
private bool inNixStore(string path) @safe
    => path.startsWith("/nix/store/") && !path.split('/').canFind("..");

// The directories a `pkg-config` path variable names, every one in the Nix
// store; false when one is not, or is relative.
private bool storeOnly(string value) @safe
{
    foreach (dir; value.split(':'))
        if (dir.length && !inNixStore(dir))
            return false;
    return true;
}

/*
Whether a `pkg-config` query recorded by planning still answers the same
(BGP2). It holds unasked when nothing it could read has changed: the
program and every directory it searches lie in the Nix store, and the
request holds the program's path and every variable it reads. A host's
query (`<host>: …`) runs in an environment of its toolchain table entry's
directory alone, which the request holds through the table's digest; the
build platform's searches its path variables and its compiled-in default.
Otherwise the query is asked again and its answer compared.
*/
private final class QueryCheck
{
    import sparkles.base.hash.blake3 : blake3;

    private DriverEnvironment d;
    private string[string] vars;
    private int buildUnasked = -1; // unknown until a build-platform query asks

    this()
    {
        d = driverEnvironment();
        vars = pkgConfigEnvironment();
    }

    bool holds(string arguments, bool succeeded, const ubyte[32] answer) @safe
    {
        string[] args = arguments.split(' ');
        string label;
        if (args.length && args[0].endsWith(":"))
        {
            label = args[0][0 .. $ - 1];
            args = args[1 .. $];
        }
        // A query naming a file (`/opt/sdk/foo.pc`) reads it whatever the
        // search path: asked again, never held unasked.
        const namesFile = args.any!(a => a.canFind('/') || a.endsWith(".pc"));
        PkgConfigDriver driver;
        if (label.length)
        {
            const table = toolchainTable();
            const entry = table.hasValue ? table.value.host(label) : null;
            if (entry is null || !entry.pkgConfigLibdir.length)
                return false;
            if (!namesFile && inNixStore(d.pkgConfig) && storeOnly(entry.pkgConfigLibdir))
                return true;
            driver = new SystemPkgConfig(d.pkgConfig, ["PKG_CONFIG_LIBDIR": entry.pkgConfigLibdir,
                "PKG_CONFIG_PATH": ""]);
        }
        else
        {
            if (buildUnasked < 0)
                buildUnasked = storeBound() ? 1 : 0;
            if (buildUnasked == 1 && !namesFile)
                return true;
            driver = new SystemPkgConfig(d.pkgConfig);
        }
        bool ok;
        string output;
        const unanswered = SystemPkgConfig.unanswered;
        if (!ask(driver, args, ok, output) || SystemPkgConfig.unanswered != unanswered)
            return false; // asked of no one
        return ok == succeeded && blake3(cast(const(ubyte)[]) text(ok ? 0 : 1, "\n", output)) == answer;
    }

    // Whether the build platform's `pkg-config` reads only the Nix store.
    private bool storeBound() @safe
    {
        import std.process : execute;

        if (!inNixStore(d.pkgConfig))
            return false;
        foreach (name, value; vars)
            if (namesSearchedDirectories(name) && !storeOnly(value))
                return false;
        // Its compiled-in default, searched after `PKG_CONFIG_PATH` (or in
        // place of it under `PKG_CONFIG_LIBDIR`).
        try
        {
            const r = (() @trusted => execute([d.pkgConfig, "--variable", "pc_path", "pkg-config"]))();
            import std.string : strip;

            return r.status == 0 && storeOnly(r.output.strip);
        }
        catch (Exception)
            return false;
    }

    // Asks `driver` the query `args` names, as `RecordingPkgConfig` asked it.
    private static bool ask(PkgConfigDriver driver, const string[] args, out bool ok, out string output) @safe
    {
        if (!args.length)
            return false;
        const rest = args[1 .. $];
        switch (args[0])
        {
        case "--exists":
            ok = rest.length == 1 && driver.exists(rest[0]);
            return rest.length == 1;
        case "--libs":
            ok = driver.libs(rest, output);
            return true;
        case "--cflags":
            ok = driver.cflags(rest, output);
            return true;
        case "--path":
            if (rest.length != 1)
                return false;
            output = driver.pcFile(rest[0]);
            ok = output !is null;
            return true;
        case "--search-path":
            output = driver.searchPath().join("\n");
            ok = true;
            return true;
        case "--requires":
            if (rest.length != 1)
                return false;
            output = driver.requires(rest[0]).join("\n");
            ok = true;
            return true;
        default:
            return false;
        }
    }
}

// The cache's `plans` directory, opened with every right, the cache made
// first when it is missing: a run on a fresh cache keeps its plan too (BGP2).
// False when it cannot be made.
private bool openPlans(string cache, out Dir!(BlockingVfs, Rights.all) plans) @safe
{
    import core.lifetime : move;
    import std.file : mkdirRecurse;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    try
        mkdirRecurse(cache);
    catch (Exception)
        return false;
    auto root = openRoot!(Rights.all)(new BlockingVfs, cache, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    if (root.hasError)
        return false;
    auto made = root.value.walkAll("plans");
    if (made.hasError)
        return false;
    plans = move(made.value);
    return true;
}

// BGK5: the clock of the file system holding `cache`, as the mtime of a file
// written in its `plans` directory now; unknown when none can be written.
private PlanClock planClock(string cache) @safe
{
    import sparkles.base.vfs.types : StatMask;

    Dir!(BlockingVfs, Rights.all) plans;
    if (!openPlans(cache, plans) || plans.writeFileAtomic("clock-probe", "").hasError)
        return PlanClock.init;
    auto st = plans.statAt("clock-probe", StatMask.mtime);
    if (st.hasError || !st.value.hasMtime)
        return PlanClock.init;
    return PlanClock(true, st.value.mtimeNs, st.value.device);
}

/// A cache that does not exist yet is made, so the first run on it reads the
/// clock and keeps its plan (BGP2) instead of leaving the second run to plan.
@("graph_driver.planClock.freshCache")
@system unittest
{
    import std.file : exists, rmdirRecurse, tempDir;
    import std.path : dirName;
    import std.process : thisProcessID;

    const cache = buildPath(tempDir, text("sparkles-plan-clock-", thisProcessID), "sparkles");
    scope (exit)
        if (exists(cache.dirName))
            rmdirRecurse(cache.dirName);
    if (exists(cache.dirName))
        rmdirRecurse(cache.dirName);
    const clock = planClock(cache);
    assert(clock.known && clock.nowNs > 0);
    assert(exists(buildPath(cache, "plans", "clock-probe")));
}

// Takes the plan kept in `file` for `request` into `plan` when nothing it
// read changed; says why not at trace level.
private bool takeKeptPlan(string file, string request, out Planned plan, out string digest, string root = null,
    PlanMemo memo = null, size_t* resummarized = null, immutable(ubyte)[]* rekept = null,
    PartialPlan* partial = null)
{
    import std.exception : assumeUnique;
    import std.file : exists, read;
    import sparkles.base.logger : trace;
    import plan_reuse : Checked, reusePlan;

    if (!exists(file))
    {
        trace(i"plan: none kept for this request; planning");
        return false;
    }
    // Read whole, and bounded: its strings are read back as slices of these
    // bytes, and a plan is tens of MiB.
    const reading = MonoTime.currTime;
    immutable(ubyte)[] source, readsSource;
    try
    {
        import std.file : getSize;

        if (getSize(file) > (1UL << 30))
        {
            trace(i"plan: the kept plan is over 1 GiB; planning");
            return false;
        }
        source = (() @trusted => assumeUnique(cast(ubyte[]) read(file)))();
        // BGP5: its reads, kept beside it.
        const readsFile = file[0 .. $ - ".plan".length] ~ ".reads";
        if (getSize(readsFile) > (1UL << 30))
            return false;
        readsSource = (() @trusted => assumeUnique(cast(ubyte[]) read(readsFile)))();
    }
    catch (Exception e)
    {
        trace(i"plan: the kept plan cannot be read ($(e.msg)); planning");
        return false;
    }
    const readIn = MonoTime.currTime - reading;
    bool variable(string name, out string value) @trusted
    {
        value = environment.get(name);
        return value !is null;
    }
    auto queries = new QueryCheck;
    // BGP5: what planning takes from a D file whose bytes changed, taken again.
    auto lint = layoutLint();
    bool summaryHolds(const ref ReadEntry e, const(char)[] content) @safe
        => holdsSummary(e, content, memo, lint, root);
    // BGP6: and whether what changed of it leaves the plan as it was.
    immutable(ubyte)[] partsSource() @trusted
    {
        import std.file : getSize;

        const partsFile = file[0 .. $ - ".plan".length] ~ ".parts";
        try
            return getSize(partsFile) > (1UL << 28) ? null : assumeUnique(cast(ubyte[]) read(partsFile));
        catch (Exception)
            return null;
    }
    bool leavesPlan(const ref PlanParts parts, const ref ReadEntry e, const(char)[] content, out ubyte[32] digest) @safe
        => summaryLeavesPlan(parts, e, content, memo, digest);
    // BGP6: and what each request resolved to, when some of it does not hold.
    immutable(ubyte)[] requestsSource() @trusted
    {
        import std.file : getSize;

        const requestsFile = file[0 .. $ - ".plan".length] ~ ".requests";
        try
            return getSize(requestsFile) > (1UL << 30) ? null : assumeUnique(cast(ubyte[]) read(requestsFile));
        catch (Exception)
            return null;
    }
    auto c = reusePlan(source, request, delegate(const(string)[] roots) => rootedTree(roots), &variable,
        &queries.holds, &summaryHolds, readsSource, &partsSource, &leavesPlan,
        partial is null ? null : &requestsSource);
    if (!c.reused)
    {
        trace(i"plan: planning again: $(c.why)");
        if (c.detail.length)
            trace(i"plan: read in $(readIn.total!"usecs" / 1000.0) ms, then $(c.detail)");
        if (partial !is null)
            *partial = c.partial;
        return false;
    }
    const checked = c.plan.reads.entries.length;
    trace(i"plan: reused, $(checked) reads checked, $(c.rehashed) files read, $(c.listingsHeld) listings held, $(c.resummarized) summaries taken again, $(c.cutOff) of them changed");
    if (resummarized !is null)
        *resummarized = c.resummarized;
    if (rekept !is null)
        *rekept = c.rekept;
    trace(i"plan: read in $(readIn.total!"usecs" / 1000.0) ms, then $(c.detail)");
    digest = c.digest;
    plan.graph = cast(ActionGraph) c.plan.graph;
    plan.reads = cast(ReadSet) c.plan.reads;
    plan.text = c.plan.text;
    plan.requests = c.plan.requests;
    plan.targets = c.plan.targets;
    plan.packageDirectories = c.plan.packageDirectories.dup;
    plan.roots = c.plan.roots.dup;
    foreach (k, v; c.plan.testTools)
        plan.testTools[k] = v.dup;
    foreach (k, v; c.plan.singleFileLinks)
        plan.singleFileLinks[k] = v;
    foreach (k, v; c.plan.singleFileErrors)
        plan.singleFileErrors[k] = v;
    plan.artifacts = c.plan.artifacts.dup;
    plan.contents = c.plan.contents;
    return true;
}

// Whether the file system holding `dir` is one whose directories' times move
// with each change to their entries, to within a second, and whose stat
// answers afresh: ext2, ext3 and ext4, XFS, btrfs, ZFS, F2FS, bcachefs, tmpfs. A network file system
// may answer from a cache, and others are not known to do either.
private bool localTimestamps(string dir) @trusted nothrow
{
    version (linux)
    {
        import core.stdc.config : c_ulong;
        import std.string : toStringz;

        // `struct statfs` begins with `f_type`, a `long` on Linux's 64-bit
        // ABIs; the rest is room enough for any of them.
        static struct StatFs
        {
            c_ulong type;
            ubyte[256] rest;
        }
        static immutable ulong[] known = [0xEF53, 0x58465342, 0x9123683E, 0x2FC12FC1, 0xF2F52010,
            0xCA451A4E, 0x01021994];
        StatFs fs;
        try
        {
            if (statfs(dir.toStringz, &fs) != 0)
                return false;
        }
        catch (Exception)
            return false;
        foreach (k; known)
            if (ulong(fs.type) == k)
                return true;
        return false;
    }
    else
        return false;
}

version (linux)
    // `<sys/vfs.h>`, which druntime does not declare: `buf` is a `struct statfs`.
    private extern (C) int statfs(const(char)* path, void* buf) nothrow @nogc;

/// `/proc` is no local file system, and a directory that is not is none.
@("graph_driver.localTimestamps")
@safe unittest
{
    assert(!localTimestamps("/proc"));
    assert(!localTimestamps("/no/such/directory"));
}

// What of `plan` is kept, sharing its arrays.
private auto reusable(const ref Planned plan)
{
    import plan_reuse : ReusablePlan;

    ReusablePlan r;
    r.graph = cast(ActionGraph) plan.graph;
    r.reads = cast(ReadSet) plan.reads;
    r.text = plan.text;
    r.requests = plan.requests;
    r.targets = plan.targets;
    r.packageDirectories = plan.packageDirectories.dup;
    r.roots = plan.roots.dup;
    foreach (k, v; plan.testTools)
        r.testTools[k] = v.dup;
    foreach (k, v; plan.singleFileLinks)
        r.singleFileLinks[k] = v;
    foreach (k, v; plan.singleFileErrors)
        r.singleFileErrors[k] = v;
    r.artifacts = plan.artifacts.dup;
    r.parts = (() @trusted => cast(PlanParts) plan.plan.parts)(); // read, never written
    r.resolved = (() @trusted => cast(KeptRequest[]) plan.resolved)(); // read, never written
    r.contents = plan.contents;
    return r;
}

/*
BGP6's check at run time: whether the plan `kept`, taken back for `request`,
is the plan made afresh now (`plan`). On a difference, writes both beneath
the cache's `plan-shadow` directory and says what differs; null when they are
alike, or when the kept plan no longer holds, or holds on other bytes: a file
changed since.
*/
private string shadowDifference(string cache, string request, const ref Planned kept, scope Planned delegate() plan,
    scope bool delegate(out Planned again) takeAgain)
{
    import std.file : mkdirRecurse, write;
    import sparkles.base.logger : trace;
    import plan_reuse : planDifference, sameReads;

    auto a = reusable(kept);
    const unanswered = SystemPkgConfig.unanswered;
    const fresh = plan();
    bool unasked()
    {
        if (SystemPkgConfig.unanswered == unanswered)
            return false;
        trace(i"plan: no shadow check: a pkg-config query got no answer");
        return true;
    }
    if (unasked())
        return null;
    auto b = reusable(fresh);
    const what = fresh.error.length ? "planning afresh failed: " ~ fresh.error : planDifference(a, b);
    if (!what.length)
    {
        trace(i"plan: the kept plan is the fresh one (shadow check)");
        return null;
    }
    Planned again;
    const held = takeAgain(again);
    auto now = reusable(again);
    // A file changed while the fresh plan was made, and back since, is told
    // from a plan that is wrong by making another.
    const second = plan();
    if (unasked())
        return null;
    auto c = reusable(second);
    if (!held || !sameReads(a, now) || !second.error.length && planDifference(a, c) is null)
    {
        trace(i"plan: the shadow check met a change made since the plan was taken: $(what)");
        return null;
    }
    const dir = buildPath(cache, "plan-shadow");
    static string described(P)(ref P p)
    {
        string s = p.text ~ "reads\n";
        foreach (ref e; p.reads.entries)
            s ~= text("  ", e.kind, " ", e.path, " ", e.names, " ", e.found, " ", e.digest, " ", e.content, "\n");
        foreach (ref x; p.graph.actions)
            s ~= text("action ", x, "\n");
        return s;
    }
    try
    {
        mkdirRecurse(dir);
        write(buildPath(dir, request ~ ".kept.txt"), described(a));
        write(buildPath(dir, request ~ ".fresh.txt"), described(b));
    }
    catch (Exception)
    {
    }
    return text("the kept plan is not the plan made afresh (BGP6): ", what, "; both are in ", dir);
}

// Keeps `plan`, made for `request` by `clock`, in the cache's `plans`
// directory, written atomically under a name of its own: a failure only
// costs the next run its reuse. Each file's identity is taken on the handle
// that reads it again, and kept only when it still holds the digest planning
// recorded. Each listing's directories are taken as it is listed again, and kept
// only when that listing finds the digest planning recorded.
private string keepPlan(string cache, string request, const ref Planned plan, PlanClock clock)
{
    import plan_reuse : ReusablePlan, planBytes;
    import sparkles.base.vfs.types : Stat;
    import sparkles.build_primitives.resolve.tree : WalkedDirectory;

    auto r = reusable(plan);
    auto tree = rootedTree(r.roots);
    bool identity(string path, const ubyte[32] digest, out Stat st) @safe
    {
        ubyte[32] now;
        return tree.readIdentified(path, st, now) && now == digest;
    }
    bool walk(string path, string names, const ubyte[32] digest, out WalkedDirectory[] walked) @safe
    {
        import std.array : split;

        ubyte[32] now;
        return tree.walkIdentified(path, names.split(' '), now, walked) && now == digest;
    }
    // A directory's times vouch for its entries only on a local file system
    // that moves them with every change and answers a stat afresh (BGP2).
    string contents;
    immutable(ubyte)[] reads, parts, requests;
    const bytes = planBytes(r, request, clock, &identity,
        localTimestamps(buildPath(cache, "plans")) ? &walk : null, &contents, &reads, &parts, &requests,
        (() @trusted => cast(PartialPlan) plan.takenFrom)());
    Dir!(BlockingVfs, Rights.all) plans;
    if (bytes.length && openPlans(cache, plans))
        if (!plans.writeFileAtomic(request ~ ".plan", bytes).hasError
            && !plans.writeFileAtomic(request ~ ".parts", parts).hasError
            && !plans.writeFileAtomic(request ~ ".requests", requests).hasError
            && !plans.writeFileAtomic(request ~ ".reads", reads).hasError)
            return contents;
    return null;
}
/**
BGS12: what names a run's whole-run record: the plan's request and the
selection made from its actions: `--build-only`, and the ids a task selection
kept (`selected`, null for the whole plan). Another selection, or another
`ci` (in the request), is another record. The plan itself is not in it
(BGP7): a record made under another plan serves the actions planned alike.
*/
string fastPathKey(string request, bool buildOnly, scope const ActionGraph* selected) @safe
{
    import std.algorithm.sorting : sort;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    string s = text("fast-path 2\nrequest ", request, "\nbuild-only ", buildOnly, "\n");
    if (selected !is null)
    {
        s ~= "selection\n";
        string[] ids;
        foreach (ref a; selected.actions)
            ids ~= a.id.text;
        foreach (id; ids.sort.release)
            s ~= "selected " ~ id ~ "\n";
    }
    return hexOf(blake3(s)[]);
}

///
@("graph_driver.fastPathKey")
@safe unittest
{
    const whole = fastPathKey("r", true, null);
    assert(whole != fastPathKey("r", false, null), "another selection");
    assert(whole != fastPathKey("s", true, null), "another request");
    ActionGraph g;
    assert(whole != fastPathKey("r", true, &g), "a task selection");
}

// Whether this run is one of the one in fifty whose kept plan is checked
// (BGP6); none is under `SPARKLES_CI_PLAN_SHADOW=0`.
private bool sampledShadow()
{
    import std.random : uniform;

    return environment.get("SPARKLES_CI_PLAN_SHADOW", "") != "0" && uniform(0, 50) == 0;
}

/// A run planned and lowered onto the executor's nodes, not yet run
/// ($(LREF prepareGraph)).
struct PreparedRun
{
    GraphRun run;     /// its plan and toolchain; `run.error` says why it cannot run
    TaskNode[] nodes; /// in `layout`
    RunLayout layout; ///
    InProcessHandler[string] handlers; /// the client's and the runner core's
    string trap;      /// the dub trap's directory (BGX1)
    bool dry;         /// a dry run or an explain, which writes nothing
    /// BGP6's sampled check of the kept plan, or null: what differs.
    string delegate() shadow;
    Thread keeping; /// the plan made, being kept (BGP2), or null: `finishRun` waits for it
}

/**
A run's capacity without `--jobs` (TDM10): the host's parallelism, its CPU
quotas, memory, load and swap folded in; for a run with a memory budget
(`budgeted`, on Linux), its CPU count under its quotas and load, cut by its
budget's cap (`budgetCap`: a small container's, a `--memory-max`), never by
the memory free at the start or by swap: the budget follows the host's free
memory as the run goes (TDM18, CIC23), and a capacity cut by what was free
at the start would not.
*/
uint defaultCapacity(bool budgeted) @safe
{
    import run_resources : capacityLoad, dedicatedRunner;

    // A dedicated runner's load is its own setup's: no load cap (P12).
    const load = capacityLoad((() @trusted => hwLoadAverageCenti())(), dedicatedRunner());
    version (linux)
        if (budgeted)
        {
            const cpus = (() @trusted => hwWorkerBudget().cpus)();
            return explainResourceCaps(cpus, budgetCap(), load).workers;
        }
    return (() @trusted {
        const b = hwWorkerBudget();
        return explainResourceCaps(b.cpus, hwAvailableMemoryBytes(), load, hwSwapUsedBytes()).workers;
    })();
}

/**
The capacity of a run whose gate follows the host's CPUs (TDM10): on Linux
with a memory budget, `defaultCapacity` without its load cap, since the gate
cuts the tokens by the work outside the run as it goes, from the load at the
start on; elsewhere `defaultCapacity`, read once.
*/
uint capacityCeiling(bool budgeted) @safe
{
    import sparkles.base.hw_caps : hwLoadUnknown;

    version (linux)
        if (budgeted)
            return explainResourceCaps((() @trusted => hwWorkerBudget().cpus)(), budgetCap(), hwLoadUnknown).workers;
    return defaultCapacity(budgeted);
}

/**
The memory a budgeted run's budget is capped by (CIC23): the bounding
cgroup's `memory.max`, else 85 % of the host's memory, less `ci`'s reserve;
elsewhere the host's memory. What its capacity and its example fan-out are
cut by, never the memory free at the start.
*/
ulong budgetCap() @safe
{
    version (linux)
    {
        import run_resources : memoryBudget, memoryLimitOf, residentBytes;
        import run_scope : limitingCgroup;

        return memoryBudget(memoryLimitOf((() @trusted => limitingCgroup())()).bytes, residentBytes());
    }
    else
    {
        import sparkles.base.hw_caps : hwMemoryBytes;

        return (() @trusted => hwMemoryBytes())();
    }
}

/**
The first half of $(LREF runGraph): plans `root` as it does and lowers the
plan onto executor nodes in its run directory, running nothing. `ci commits
build-each` prepares each commit's worktree and runs them all as one graph.
*/
PreparedRun prepareGraph(string root, string only, RunOptions o)
{
    import std.file : exists, mkdirRecurse;
    import sparkles.build_graph.execute : executionNodes;

    GraphRun g;
    {
        import run_report : processAge;

        // CIC29: read once, here, so no later suspend is charged to it; the
        // phases after it are timed from the next instant.
        g.phases.startup = processAge();
    }
    g.began = MonoTime.currTime;
    // A dry run writes nothing (CIC1): no run directory, no dub trap, no plan,
    // no toolchain identity kept.
    const dry = o.reporting.dryRun || o.explain;
    Tools tools;
    if (const why = pathTools(tools, g.toolchain, o.cache, !dry))
        return PreparedRun(GraphRun(why));
    if (o.adjustTools !is null)
    {
        o.adjustTools(tools);
        // Another compiler may write other dependency output.
        const id = identified(tools, o.cache, !dry);
        tools.dependencyOutput = id.output.digests;
        tools.probesOutput = id.output.probes;
        tools.bodiesOutput = id.output.bodies && interfaceCutoff;
        g.toolchain = id.toolchain;
        tools.config = g.toolchain.config;
        tools.prefixMaps = g.toolchain.root.length ? [g.toolchain.root ~ "=/ldc"] : null;
    }
    if (o.legs.length)
        tools.testLegs = o.legs;
    foreach (pkg, more; o.testArguments)
        tools.testArguments[pkg] = more.dup;
    if (const why = hostTools(tools, o.hostApplications.keys, o.cache, !dry))
        return PreparedRun(GraphRun(why));
    // CIC29: the toolchain identified, planning begins.
    const toolsAt = MonoTime.currTime;
    g.phases.toolchain = toolsAt - g.began;
    // M12: every test request's profile: `--sanitize`'s flags and variables.
    const base = RequestProfile(o.extraFlags.dup, o.runtimeEnvironment.dup);
    // BGP2: the plan kept for this request, when nothing it read changed.
    // Not for files that are not written yet: what a kept plan read is compared
    // with the files on disk.
    const reuse = o.reusePlan && o.cache.length && !o.traceCompiles && !o.unwritten.length;
    string request, planDigest;
    Planned keptPlan; // as it was taken back, before anything adjusts it
    bool reused;
    // Keeps the plan made: beside the run once it is prepared, else before
    // this returns.
    void delegate() toKeep;
    void kept()
    {
        auto keep = toKeep;
        toKeep = null;
        if (keep !is null)
            keep();
    }
    scope (success)
        kept();
    PartialPlan partial; // BGP6: what of a kept plan holds, when some does not
    if (reuse)
    {
        request = planRequestOf(root, only, tools, g.toolchain.identity, !o.noLayoutLint, o.packages, o.coverage,
            o.singleFiles, o.applications, o.hostApplications, o.requests, o.testConfiguration, o.testBuildType,
            base, o.profiles);
        size_t resummarized;
        immutable(ubyte)[] rekept;
        reused = takeKeptPlan(buildPath(o.cache, "plans", request ~ ".plan"), request, g.plan, planDigest, root,
            new StoredPlanMemo(o.cache, !dry, request), &resummarized, &rekept, &partial);
        // BGP5: a file edited without changing what planning took from it:
        // the plan is kept again on the bytes it now rests on.
        if (reused && resummarized && !dry)
        {
            Dir!(BlockingVfs, Rights.all) plans;
            if (rekept.length && openPlans(o.cache, plans))
                cast(void) plans.writeFileAtomic(request ~ ".reads", rekept);
        }
    }
    if (!reused)
    {
        // The file system's clock as planning begins: a file modified within
        // two seconds of it is read on reuse (BGK5).
        const clock = reuse && !dry ? planClock(o.cache) : PlanClock.init;
        // A run plans with `pkg-config`'s answers of now: a `.pc` file edited
        // since an earlier plan in this process (a watch round) is read again.
        forgetPkgConfigAnswers();
        pkgConfigAnswerDir = o.cache.length ? buildPath(o.cache, "pkg-config-answers") : null;
        pkgConfigAnswersWritable = !dry;
        auto memo = o.cache.length ? new StoredPlanMemo(o.cache, !dry, request) : null;
        planMemo = memo;
        const unanswered = SystemPkgConfig.unanswered;
        foreach (from; partial is null ? [PartialPlan.init] : [partial, null])
        {
            planPartial = from;
            g.plan = planRepository(root, false, only, tools, g.toolchain.identity, !o.noLayoutLint, o.packages,
                o.coverage, o.singleFiles, o.applications, o.hostApplications, o.requests, o.testConfiguration,
                o.testBuildType, base, o.profiles, o.unwritten);
            planPartial = null;
            // A plan that fails says why as a fresh one does: none of it taken
            // from a kept plan (BGP6).
            if (!g.plan.error.length)
                break;
        }
        {
            import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;
            auto spanK = PlanSpan("keepPlan");
            if (reuse && !dry && !g.plan.error.length && SystemPkgConfig.unanswered == unanswered
                    && !g.plan.reads.conflicting)
            {
                import plan_reuse : contentsOf;

                // Kept beside the run, which needs no more of it than its
                // contents' digest, unless what follows changes the plan made.
                const form = reusable(g.plan);
                g.plan.contents = contentsOf(form);
                planDigest = g.plan.contents;
                Planned made = g.plan;
                void keep()
                {
                    cast(void) keepPlan(o.cache, request, made, clock);
                    memo.keepPack(made.takenFrom is null);
                }
                // Nothing else adds to the summaries while they are kept.
                planMemo = null;
                if (o.planOnly || o.confine != Confinement.none || o.adjustPlan !is null)
                    keep();
                else
                    toKeep = &keep;
            }
        }
    }
    // BGP6: the plan taken back, checked against one made afresh: always when
    // asked, and in a sample of other runs, after the run (`runGraph`).
    string delegate() shadow;
    const tookSome = !reused && g.plan.takenFrom !is null && planDigest.length;
    if ((reused || tookSome) && !dry)
    {
        import std.algorithm.comparison : among;

        shadow = () {
            forgetPkgConfigAnswers();
            // `independent`: without the store's summaries and answers either.
            const apart = environment.get("SPARKLES_CI_PLAN_SHADOW", "") == "independent";
            pkgConfigAnswerDir = apart ? null : buildPath(o.cache, "pkg-config-answers");
            pkgConfigAnswersWritable = !dry;
            planMemo = apart ? null : new StoredPlanMemo(o.cache, !dry, request);
            return shadowDifference(o.cache, request, keptPlan, () => planRepository(root, false, only, tools,
                g.toolchain.identity, !o.noLayoutLint, o.packages, o.coverage, o.singleFiles, o.applications,
                o.hostApplications, o.requests, o.testConfiguration, o.testBuildType, base, o.profiles), (out Planned again) {
                    string digest;
                    return takeKeptPlan(buildPath(o.cache, "plans", request ~ ".plan"), request, again, digest, root,
                        new StoredPlanMemo(o.cache, !dry));
                });
        };
        keptPlan = g.plan;
        if (environment.get("SPARKLES_CI_PLAN_SHADOW", "").among("1", "independent"))
        {
            kept(); // the check takes it again
            if (const why = shadow())
                return PreparedRun(GraphRun(why));
            shadow = null;
        }
        // A run that changes its plan's actions leaves none to compare.
        else if (o.confine != Confinement.none || o.adjustPlan !is null || !sampledShadow)
            shadow = null;
    }
    g.planReused = reused;
    g.planTaken = g.plan.requestsTaken;
    g.phases.planReused = reused;
    g.phases.planning = MonoTime.currTime - toolsAt;
    {
        import sparkles.build_primitives.plan_profile : reportPlanProfile;
        import std.stdio : stderr;
        if (environment.get("SPARKLES_CI_PLAN_PROFILE", "").length)
            stderr.writefln("plan-profile toolchain %s ms, planning %s ms", g.phases.toolchain.total!"msecs", g.phases.planning.total!"msecs");
        reportPlanProfile();
    }
    if (g.plan.error.length)
        return PreparedRun(GraphRun(g.plan.error));
    if (o.planOnly)
        return PreparedRun(g);
    // Single files that all failed to plan leave nothing to run but are no
    // error of the run's: each is its own (§5.5).
    if (g.plan.requests == 0 && !o.singleFiles.length)
        return PreparedRun(GraphRun("no package " ~ only));
    if (!dry)
        mkdirRecurse(o.into);
    // Oracle 3: every compile under `strace`, its trace beside its manifest.
    if (o.traceCompiles)
    {
        const strace = onPath("strace");
        if (strace is null)
            return PreparedRun(GraphRun("tracing compiles needs strace on PATH"));
        foreach (ref a; g.plan.graph.actions)
            if (a.kind == ActionKind.compile)
                a.action.match!(
                    (ref ProcessAction pa) {
                        pa.argv = [strace, "-f", "-y", "-qq", "-e", "trace=%file", "-o", "$MEASURE/trace", "--"]
                            ~ pa.argv;
                    },
                    (ref _) {});
    }
    // D39's spike: every build action confined to its own directories and
    // without a network; tests too with `Confinement.tests`, which may also
    // write their temporary directory.
    if (o.confine != Confinement.none)
    {
        import std.process : execute;

        const wrapper = buildPath(o.into, "confine");
        const built = execute([tools.compiler, "-O", "-of=" ~ wrapper, buildPath(root, "apps/ci/tools/confine.d")]);
        if (built.status != 0)
            return PreparedRun(GraphRun("cannot build the confinement wrapper: " ~ built.output));
        foreach (ref a; g.plan.graph.actions)
        {
            if (a.kind == ActionKind.test && o.confine != Confinement.tests)
                continue;
            // The dub trap records its calls beside itself, so a confined
            // action that runs dub is still seen (BGX1).
            string[] prefix = [wrapper, "--write=$OUT", "--write=$MEASURE", "--no-network",
                "--write=" ~ buildPath(o.into, "dub-trap")];
            if (a.kind == ActionKind.test)
                prefix ~= "--write=" ~ environment.get("TMPDIR", "/tmp");
            // D39: a test that declares dub (D62) runs it, and dub writes
            // beneath its home: a package's generated files and its cache.
            if (a.kind == ActionKind.test)
                foreach (pkg, granted; g.plan.testTools)
                    if (granted.canFind("dub") && a.id.text.startsWith("test:sparkles." ~ pkg ~ ":"))
                        prefix ~= "--write=" ~ environment.get("DUB_HOME",
                            buildPath(environment.get("HOME", "/"), ".dub"));
            prefix ~= "--";
            a.action.match!(
                (ref ProcessAction pa) { pa.argv = prefix ~ pa.argv; },
                (ref _) {});
        }
    }
    if (o.adjustPlan !is null)
        o.adjustPlan(g.plan);
    // `--build-only`: every test binary's link, with what it needs; with
    // applications planned, all of the plan, their libraries' compiles too.
    if (o.buildOnly && !o.applications.length && !o.hostApplications.length)
    {
        string[] links;
        foreach (ref a; g.plan.graph.actions)
            if (a.kind == ActionKind.link && (a.id.text.canFind(":test-root:") || a.id.text.canFind(":application:")))
                links ~= a.id.text;
        g.plan.graph = needing(g.plan.graph, links);
    }
    // A package command makes its artifact and what that needs (CIC24): a
    // library's archive links nothing, so its dependencies' archives are not
    // built, as `dub build` builds none of them.
    if (o.requests.length && !o.tasks.length && !g.plan.artifacts.any!(a => a.task.length == 0))
        g.plan.graph = needing(g.plan.graph, g.plan.artifacts.map!(a => a.task).array);
    if (o.tasks.length)
    {
        string[] targets;
        foreach (t; o.tasks)
        {
            string why;
            const id = uniqueTask(g.plan.graph, t, why);
            if (!id.length)
                return PreparedRun(GraphRun(why));
            targets ~= id;
        }
        g.plan.graph = needing(g.plan.graph, targets);
        string[] replaced;
        foreach (t; o.replaceTasks)
        {
            string why;
            replaced ~= uniqueTask(g.plan.graph, t, why);
        }
        o.replaceTasks = replaced;
    }
    // Generators and tests run with the environment they are given here,
    // declared whole (BGX1): the driver's own, with a `dub` first on `PATH`
    // that records each call and fails (oracle 11 step 1).
    const trap = buildPath(o.into, "dub-trap");
    // An explanation keys each test and generator as a run would: the same
    // environment, its trap named but not written.
    const declared = dry && !o.explain ? null : declaredEnvironment(trap, !dry);
    auto layout = RunLayout(root, o.into, o.cache, g.toolchain.identity, o.check);
    layout.requireCached = o.requireCached.dup;
    layout.explain = o.explain;
    layout.checkTasks = o.checkTasks.dup;
    layout.checkKeys = o.checkKeys.dup;
    layout.suspects = o.suspects;
    layout.replaceTasks = o.replaceTasks.dup;
    layout.keyedHandlers = o.keyedHandlers.dup;
    layout.hashSample = o.hashSample;
    // BGK10: the interface cutoff, which a compile's manifest masks bodies for
    // only while DMD's parser takes them.
    if (interfaceCutoff)
        layout.bodyParses = (const(char)[] text_, BodyKind kind) @safe => bodyParses(text_, kind);
    // BGS12: the whole-run record, for a run whose actions are the kept
    // plan's as selected, and nothing else changes them.
    if (reuse && !dry && planDigest.length && !o.check && !o.replaceTasks.length && o.confine == Confinement.none
        && o.adjustPlan is null && o.adjustExecution is null && o.adjustTools is null
        && environment.get("SPARKLES_CI_FAST_PATH", "1") != "0")
    {
        layout.fastPath = fastPathKey(request, o.buildOnly, o.tasks.length ? &g.plan.graph : null);
        layout.planContents = planDigest;
    }
    // TDM10: the host's parallelism and quotas folded in, and its load, read
    // once, unless the gate follows the CPUs: what the run admits at most, and
    // what each test leg's `$JOBS` is bound to (BGA8).
    layout.capacity = o.jobs ? o.jobs : o.withoutGate ? defaultCapacity(o.cache.length > 0)
        : capacityCeiling(o.cache.length > 0);
    layout.callerBindsJobs = true;
    g.into = o.into;
    auto nodes = executionNodes(g.plan.graph, layout, declared);
    // CIC11: each test leg's claim and threads, from the timings earlier
    // runs recorded: the one place a test's `$JOBS` is bound.
    {
        import run_resources : Timings, bindTestLegs, loadTimings;

        const timings = o.cache.length ? loadTimings(o.cache) : Timings.init;
        bindTestLegs(nodes, timings, layout.capacity);
    }
    // D62: a test that declares `dub` runs with the real one first on its
    // `PATH`; every other test meets the trap.
    foreach (ref n; nodes)
        if (n.id.text.startsWith("test:"))
            foreach (pkg, granted; g.plan.testTools)
                if (granted.canFind("dub") && n.id.text.startsWith("test:sparkles." ~ pkg ~ ":"))
                {
                    auto action = n.action;
                    action.match!(
                        (ref ProcessAction pa) {
                            foreach (ref e; pa.envDelta)
                                if (e.name == "PATH")
                                    e.value = environment.get("PATH", "");
                        },
                        (ref _) {});
                    (() @trusted { n.action = action; })();
                }
    // CIC11: each test leg through the runner core, in this process; and the
    // client's own actions.
    InProcessHandler[string] handlers;
    foreach (name, handler; o.handlers)
        handlers[name] = handler;
    if (o.runnerCore)
    {
        import test_leg : legAction, legHandler, runTestLeg;

        if (o.confine == Confinement.tests)
            return PreparedRun(GraphRun("the runner core's tests cannot run confined yet"));
        handlers[legHandler] = (ref TaskContext!Sched ctx, const ref InProcessAction a) => runTestLeg(ctx, a);
        // A package beneath the runner (`metadata`, `test-harness`, …) cannot
        // depend on it: its binary runs its own tests, and its exit status is
        // the verdict, as under `dub test`.
        // The packages whose recipes depend on the runner, from the schema.
        // Read only for a run with tests: `--build-only` has none, and the
        // recipes are tens of milliseconds of its warm run.
        bool[string] speaking;
        if (nodes.any!(n => n.id.text.startsWith("test:")))
        {
            const workspace = readWorkspaceAt(root);
            if (workspace.hasValue)
                foreach (ref r; workspace.value.recipes)
                {
                    bool depends = r.manifest.dependencies.any!(d => d.name == "sparkles:test-runner");
                    foreach (ref c; r.manifest.configurations)
                        depends |= c.dependencies.any!(d => d.name == "sparkles:test-runner");
                    speaking[r.manifest.name] = depends;
                }
        }
        foreach (ref n; nodes)
            if (n.id.text.startsWith("test:"))
            {
                const pkg = n.id.text.split(":")[1].replace("sparkles.", "");
                if (!speaking.get(pkg, true))
                    continue;
                const withSlow = n.id.text.endsWith(":parallel") && o.slowPackages.canFind(pkg);
                auto action = n.action;
                auto leg = action.match!(
                    (ref ProcessAction pa) => TaskAction(legAction(pa, withSlow)),
                    (ref _) => action);
                (() @trusted { n.action = leg; })();
            }
    }
    if (o.replayOutput)
        foreach (ref n; nodes)
            if (n.id.text.startsWith("test:"))
                n.outputPolicy = OutputPolicy.replay;
    if (o.adjustExecution !is null)
        foreach (ref n; nodes)
        {
            auto action = n.action;
            action.match!(
                (ref ProcessAction pa) { o.adjustExecution(n.id.text, pa); },
                (ref _) {});
            (() @trusted { n.action = action; })();
        }
    Thread keeping;
    if (auto keep = toKeep)
    {
        try
        {
            keeping = new Thread(() {
                try
                    keep();
                catch (Exception)
                {
                }
            }).start();
            toKeep = null;
        }
        catch (Exception)
        {
        }
    }
    return PreparedRun(g, nodes, layout, handlers, trap, dry, shadow, keeping);
}

// What `compiler -v` says over an empty module, read from standard input: no
// file is written, so a dry run writes none (CIC1).
private string compilerReport(string compiler, out int status)
{
    import std.array : appender;
    import std.process : pipe, spawnProcess, wait;

    // Written before the compiler starts: one that ends without reading it
    // leaves no closed pipe to write to, which would end this process.
    auto input = pipe(), output = pipe();
    input.writeEnd.write("module probe;\n");
    input.writeEnd.close();
    auto pid = spawnProcess([compiler, "-v", "-o-", "-"], input.readEnd, output.writeEnd, output.writeEnd);
    auto said = appender!string;
    foreach (chunk; output.readEnd.byChunk(4096))
        said ~= cast(const(char)[]) chunk;
    status = wait(pid);
    return said[];
}

/// The compiler is asked through its standard input, with no file written.
@("graph_driver.compilerReport.writesNoFile")
@system unittest
{
    version (Posix)
    {
        import std.file : exists, mkdirRecurse, rmdirRecurse, setAttributes, tempDir, write;
        import std.conv : octal;
        import std.process : thisProcessID;

        const dir = buildPath(tempDir, text("ci-compiler-report-", thisProcessID));
        scope (exit)
            if (exists(dir))
                rmdirRecurse(dir);
        mkdirRecurse(dir);
        const fake = buildPath(dir, "compiler");
        write(fake, "#!/bin/sh\nread -r line\necho \"$* <$line>\"\n");
        setAttributes(fake, octal!755);
        int status;
        const said = compilerReport(fake, status);
        assert(status == 0 && said == "-v -o- - <module probe;>\n", said);
        // One that ends before it reads its input is only a failure.
        write(fake, "#!/bin/sh\nexit 3\n");
        foreach (_; 0 .. 50)
        {
            cast(void) compilerReport(fake, status);
            assert(status == 3);
        }
    }
}

/**
Plans the test root of the package `only` (every package's when null) with
the toolchain table's tools ($(LREF pathTools)), and runs it on the task-DAG
executor into `o.into`, against the store beneath `o.cache` when one is
named.
*/
GraphRun runGraph(string root, string only, RunOptions o)
{
    import std.array : appender;
    import sparkles.build_graph.execute : runActions;

    auto p = prepareGraph(root, only, o);
    scope (failure)
        if (p.keeping !is null)
            cast(void) p.keeping.join(false);
    if (p.run.error.length || o.planOnly)
        return p.run;
    // CIC29: what the run is about to do, before it does it.
    if (o.announcePlan && !p.dry)
        announcePlanned(p);
    static struct Tee
    {
        typeof(appender!string())* log;
        bool echo;
        void put(T)(T s)
        {
            import std.stdio : stdout;

            log.put(s);
            if (echo)
                stdout.write(s);
        }
    }
    auto log = appender!string;
    auto w = Tee(&log, o.echo);
    // CIC23: each action's predicted memory, the run's budget, its gate and
    // limits, and the free space of the file systems it writes.
    version (linux)
    {
        import run_resources : RunWatch, loadPeaks, loadTimings, predict, predictTimes, representativeOf,
            resourcesFor, savePeaks, saveTimings;
        import run_scope : actionsAccounted, limitingCgroup;
        import sparkles.base.logger : error, info;

        RunWatch watch;
        if (o.cache.length && !p.dry)
        {
            const peaks = loadPeaks(o.cache);
            predict(p.nodes, peaks);
            // TDM8: predicted durations order admission.
            const timings = loadTimings(o.cache);
            predictTimes(p.nodes, timings);
            const bounding = limitingCgroup();
            watch = new RunWatch(o.cache, o.cache, o.into, bounding);
            string budget;
            o.reporting.resources = resourcesFor(watch, bounding, actionsAccounted, budget);
            if (o.withoutGate)
                o.reporting.resources.gate = null;
            // TDM10: a run sized by the host follows its CPUs as it goes.
            else if (!o.jobs)
                watch.followCpu(p.layout.capacity, defaultCapacity(true));
            info(i"$(budget)");
            info(i"disk at the start: $(watch.report())");
            foreach (d; watch.disks())
                p.run.disks ~= DiskChange(d.name, d.size, d.free, d.free);
        }
    }
    // TDM10, CIC11: a leg's threads exceed its claim; together the running
    // nodes' threads stay within a multiple of the capacity.
    {
        import run_resources : threadOversubscription;

        o.reporting.resources.threadBudget = threadOversubscription * p.layout.capacity;
    }
    const executing = MonoTime.currTime;
    p.run.phases.preparing = executing - p.run.began - p.run.phases.toolchain - p.run.phases.planning;
    const r = runActions(p.nodes, p.run.plan.graph, p.layout, w, p.layout.capacity,
        &p.run.stats, o.failFast, p.handlers, o.reporting);
    p.run.exitCode = r.exitCode;
    if (p.run.stats.fastPath.length)
    {
        import sparkles.base.logger : trace;

        trace(i"whole-run record (BGS12): $(p.run.stats.fastPath) $(p.run.stats.fastPathDetail)");
    }
    const executed = MonoTime.currTime;
    p.run.phases.execution = executed - executing;
    version (linux)
        if (watch !is null)
        {
            import sparkles.build_primitives.task.model : CancelCause;

            watch.finish();
            // CIC23: a leg narrowed by its caller's runner options predicts nothing.
            const kept = representativeOf(p.run.stats, o.narrowed);
            savePeaks(o.cache, [kept]);
            saveTimings(o.cache, [kept]);
            if (r.cancelled && r.cancelCause == CancelCause.resources)
                error(i"the run stopped: $(r.cancelMessage)");
            info(i"disk at the end: $(watch.report())");
        }
    p.run.log = log.data;
    finishRun(p, o);
    // CIC29: the free space once the store has evicted what it would.
    version (linux)
        if (watch !is null)
            foreach (d; watch.disks())
                foreach (ref c; p.run.disks)
                    if (c.name == d.name)
                    {
                        c.freeAfter = d.free;
                        c.measuredAfter = true;
                    }
    p.run.phases.store = MonoTime.currTime - executed;
    // BGP6: after everything the run is for.
    if (p.shadow !is null && !r.cancelled)
        if (const why = p.shadow())
        {
            import sparkles.base.logger : logError = error;

            logError(i"$(why)");
            p.run.exitCode = p.run.exitCode ? p.run.exitCode : 1;
        }
    return p.run;
}

// CIC29: the actions a run planned, by kind, as one status line.
private void announcePlanned(const ref PreparedRun p)
{
    import run_report : ActionClass, classOf, writePlanned;
    import sparkles.base.buffer : Buffer;
    import sparkles.base.logger : status;
    import sparkles.base.status_line : plain, StatusSpan, Tone;

    size_t[ActionClass.max + 1] planned;
    foreach (ref n; p.nodes)
        ++planned[classOf(n.id.text)];
    Buffer!(char, 512) b;
    writePlanned(b, planned, p.run.planReused);
    const StatusSpan[1] spans = [plain(b[].idup)];
    status("Planned", Tone.info, spans[]);
}

/// CIC29: the most memory the run's processes, `ci` among them, have held at
/// once: the adopted scope's `memory.peak` (CIC22). 0 when there is none to
/// read.
ulong runMemoryPeak()
{
    version (linux)
    {
        import std.file : readText;
        import std.string : strip;
        import run_scope : adoptedCgroup;

        if (!adoptedCgroup.length)
            return 0;
        try
            return readText("/sys/fs/cgroup" ~ adoptedCgroup ~ "/memory.peak").strip.to!ulong;
        catch (Exception)
            return 0;
    }
    else
        return 0;
}

/// What a run leaves after the executor: the store's eviction (BGS5), the
/// dub trap's calls, and a determinism check's private outputs removed.
// BGS5: whether the store at `store` is marked as due an eviction, or holds
// the claim of one that has not ended.
private bool evictionDue(string store)
{
    import std.file : dirEntries, exists, SpanMode;
    import std.path : baseName;
    import sparkles.build_graph.store : evictionDueMarker;

    if (exists(buildPath(store, evictionDueMarker)))
        return true;
    try
        foreach (e; dirEntries(store, evictionDueMarker ~ ".*", SpanMode.shallow))
            return true;
    catch (Exception)
    {
    }
    return false;
}

/*
Store ST29: what a run's pruning `said` of the layouts only a person's request
removes, null when it named none or an earlier run has told of the same ones,
kept in `<cache>/build/layouts-told`.
*/
private string untoldLayouts(string cache, string said)
{
    import std.algorithm.iteration : filter, joiner, splitter;
    import std.algorithm.searching : canFind;
    import std.file : exists, readText, write;

    const lines = said.splitter('\n').filter!(l => l.canFind("only `ci cache prune-layouts` removes it")).joiner("\n").to!string;
    const told = buildPath(cache, "build", "layouts-told");
    try
    {
        if (!lines.length || exists(told) && readText(told) == lines)
            return null;
        write(told, lines);
    }
    catch (Exception)
    {
    }
    return lines;
}

@("graph_driver.untoldLayouts")
@system unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.process : thisProcessID;

    const cache = buildPath(tempDir, text("untold-", thisProcessID));
    mkdirRecurse(buildPath(cache, "build"));
    scope (exit)
        rmdirRecurse(cache);
    const line = "the older layout v7 is unused, and only `ci cache prune-layouts` removes it, once it can";
    assert(untoldLayouts(cache, "0 older layouts removed\n") is null);
    assert(untoldLayouts(cache, line ~ "\n0 older layouts removed\n") == line);
    assert(untoldLayouts(cache, line ~ "\n0 older layouts removed\n") is null, "told once");
}

/*
BGS10: whether a run should look for older layouts to collect: when it last
looked, by `<cache>/build/layouts-checked`, is an hour gone or unknown. It
dates the look now, so another run within the hour leaves it.
*/
private bool layoutsDue(string cache)
{
    import std.datetime.systime : Clock;
    import std.file : exists, timeLastModified, write;

    const stamp = buildPath(cache, "build", "layouts-checked");
    try
    {
        if (exists(stamp) && Clock.currTime - timeLastModified(stamp) < 1.hours)
            return false;
        write(stamp, "");
    }
    catch (Exception)
    {
    }
    return true;
}

void finishRun(ref PreparedRun p, const RunOptions o)
{
    import sparkles.build_primitives.plan_profile : reportPlanProfile;

    reportPlanProfile();
    if (p.keeping !is null)
        cast(void) p.keeping.join(false);
    p.keeping = null;
    import std.array : appender;
    import std.file : exists, readText;
    import sparkles.base.logger : info, warning;

    // Store ST32: the run went on without the store, and says why.
    if (o.cache.length && !p.dry && p.run.stats.storeRefused.length)
        warning(i"the store beneath $(o.cache) was refused, so nothing was reused or kept: $(p.run.stats.storeRefused)");

    // BGS5: eviction after the run, off its publish path.
    if (o.cache.length && !p.dry)
    {
        import sparkles.build_graph.execute : storeOperation;
        import sparkles.build_graph.store : layoutDir;

        auto discard = appender!string;
        // A run that published nothing evicts only when the store grew since
        // an eviction began, or one left it over a bound (BGS5).
        const store = buildPath(o.cache, "build", layoutDir);
        if (p.run.stats.published || evictionDue(store))
            cast(void) storeOperation(o.cache, "evict", discard);
        // BGS10: the older layouts idle for longer than
        // `SPARKLES_STORE_LAYOUT_IDLE` (an age, a week when unset), looked
        // for at most once an hour by a run that published nothing.
        if (p.run.stats.published || layoutsDue(o.cache))
        {
            auto said = appender!string;
            cast(void) storeOperation(o.cache, pruneLayoutsOp(layoutIdle(), run: true), said);
            if (const left = untoldLayouts(o.cache, said[]))
                info(i"$(left)");
        }
    }
    if (exists(buildPath(p.trap, "calls")))
        p.run.dubCalls = readText(buildPath(p.trap, "calls"));
    // BGS9: the check's outputs are a private store, discarded after it.
    if (o.check && exists(o.into))
    {
        import std.file : rmdirRecurse;

        rmdirRecurse(o.into);
    }
}

int runPackage(string root, string only, string into, string cache, bool checkDeterminism = false,
    Confinement confine = Confinement.none)
{
    // Oracle 3 over an earlier traced run's directory, running nothing.
    if (oracle3Only)
    {
        Tools tools;
        Toolchain toolchain;
        if (const why = pathTools(tools, toolchain))
        {
            stderr.writeln("plan-graph: ", why);
            return 2;
        }
        auto p = planRepository(root, false, only, tools, toolchain.identity);
        if (p.error.length)
        {
            stderr.writeln("plan-graph: ", p.error);
            return 1;
        }
        return reportOracle3(p, root, into);
    }
    auto g = runGraph(root, only, RunOptions(into: into, cache: cache, check: checkDeterminism, confine: confine,
        traceCompiles: traceCompiles, jobs: runJobs, echo: true, runnerCore: runnerCore));
    if (g.error.length)
    {
        stderr.writeln("plan-graph: ", g.error);
        return g.error.startsWith("no package") ? 2 : 1;
    }
    writeln(g.plan.graph.actions.length, " actions; exit ", g.exitCode);
    if (cache.length)
        writeln("store ", cache, ": ", g.stats.summary);
    if (g.dubCalls.length)
    {
        stderr.writeln("plan-graph: BGX1: a test ran dub: ", g.dubCalls);
        return 1;
    }
    writeln("BGX1: no test ran dub");
    if (traceCompiles && reportOracle3(g.plan, root, into) != 0)
        return 1;
    return g.exitCode;
}

// Oracle 3's verdict over a traced run's directory.
int reportOracle3(ref const Planned p, string root, string into)
{
    size_t compiles, opened, lookups;
    const failures = manifestCompleteness(p.graph, root, into, compiles, opened, lookups);
    foreach (f; failures[0 .. failures.length < 40 ? $ : 40])
        writeln("oracle 3: ", f);
    writeln(failures.length ? "fail" : "pass", " oracle 3 (manifest completeness): ", compiles, " compiles, ",
        opened, " files opened, ", lookups, " failed lookups under their roots; ", failures.length, " failures");
    return failures.length ? 1 : 0;
}

/// The toolchain as a run names it (§8).
struct Toolchain
{
    string identity; /// the digest of BGT1's components: store closures (BGT2) and host files (BGT3)
    string config;   /// the compiler's configuration file (BGT1)
    string root;     /// the compiler's own tree, holding druntime's and Phobos' sources
    /// Whether every component resolved into the Nix store (BGT2), so the
    /// identity follows from the store paths the tools resolve to (BGT5).
    bool inStore;
}

// Whether a C toolchain of this platform has startup files and a C library of
// its own. macOS's are its SDK's, whose directories the includes are. Another
// host's is asked by its target (`hostTools`), not by this platform.
version (OSX)
    private enum startupFiles = false;
else
    private enum startupFiles = true;

/*
§8: the compiler reports its configuration file and where `object` lies,
so the run passes the one explicitly and remaps the other's tree (BGA11).
The identity covers BGT1's components but the test runner, which keys only
a test action: every tool the run names, the configuration's import and library directories
(druntime's and Phobos' sources and libraries), and the C compiler's
startup objects, C library and system include directories, as it reports
them. Each that resolves into the Nix store is named by its store-path
closure (BGT2); each other file by its digest, each other directory by the
digest of its files (BGT3).
*/
Toolchain toolchainOf(const Tools tools, bool startsWithFiles = startupFiles)
{

    import std.digest.sha : sha256Of;
    import std.process : execute;
    import std.string : indexOf, lineSplitter, strip;
    import sparkles.build_graph.store : hexOf;

    Toolchain t;
    int reported;
    foreach (line; compilerReport(tools.compiler, reported).lineSplitter)
    {
        if (line.startsWith("config "))
        {
            auto rest = line["config ".length .. $].strip;
            const space = rest.indexOf(' ');
            t.config = (space < 0 ? rest : rest[0 .. space]).idup;
        }
        else if (line.startsWith("import") && line.canFind("object\t("))
        {
            const open = line.indexOf('(');
            const at = line.indexOf("/include/");
            if (open >= 0 && at > open)
                t.root = line[open + 1 .. at].idup;
        }
    }
    // The test runner's core keys a test action (BGT1), and E3 keys no test
    // (BGX2): in this identity it would change every build action's key
    // with the runner, which none of them reads.
    string[] files = [tools.compiler, t.config, tools.cc, tools.linker, tools.archiver, tools.fail,
        tools.deviceCompiler];
    foreach (tool; tools.shaderTools)
        files ~= tool[1];
    string[] mentioned;
    string[] trees = configDirectories(t.config, &mentioned);
    // A file outside the store the configuration names (an archive `-L`
    // links in) is read by every action: its bytes are part of the identity.
    // One in the store is its store path's, which the closure holds.
    {
        import std.file : exists, isFile;

        foreach (m; mentioned)
        {
            const f = m.startsWith("@") ? m[1 .. $] : m;
            if (!f.startsWith("/nix/store/") && exists(f) && isFile(f) && !files.canFind(f))
                files ~= f;
        }
    }
    string[] runtime, includes, ignored;
    bool runtimeAnswered = true, includesAnswered = true;
    if (tools.cc.length)
    {
        runtime = cRuntimeFiles(tools.cc, runtimeAnswered);
        includes = cIncludeDirectories(tools.cc, includesAnswered, ignored);
        files ~= runtime;
        trees ~= includes;
    }
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : all;
    import std.functional : toDelegate;

    const listing = identityListing(files, trees, toDelegate(&storeClosure));
    t.identity = hexOf(sha256Of(listing));
    // A response file outside the store that the configuration names may
    // name more inputs than any identity here reads: the identity is this
    // run's alone, so no key built on it is ever reused.
    if (mentioned.any!(m => m.startsWith("@") && (!m[1 .. $].startsWith("/nix/store/") || m.canFind("/../"))))
    {
        import std.datetime.systime : Clock;
        import std.process : thisProcessID;

        t.identity = hexOf(sha256Of(text(listing, "\nunreproducible ", thisProcessID, " ", Clock.currStdTime)));
    }
    // BGT5: every component in the store, as it is named, the configuration
    // found and every path it names among them, and every probe answered.
    t.inStore = reported == 0 && inNixStore(t.config) && (!t.root.length || inNixStore(t.root))
        && mentioned.all!(p => inNixStore(p.startsWith("@") ? p[1 .. $] : p)) && ignored.all!(p => inNixStore(buildNormalizedPath(p)))
        && runtimeAnswered && includesAnswered && (!tools.cc.length || (runtime.length || !startsWithFiles) && includes.length)
        && listing.length > 0 && listing.splitter('\n').all!(l => l.startsWith("/nix/store/"));
    return t;
}

// The directories an LDC configuration (a file, or a directory of them) names: its `-I` import roots
// (druntime's and Phobos' sources) and its library directories; with `mentioned`, every absolute
// path it names there is added to it too, whether it exists or not.
string[] configDirectories(string config, string[]* mentioned = null)
{
    import std.file : exists, isDir, readText;

    string[] dirs;
    if (!config.length || !exists(config))
        return dirs;
    // A configuration may be a directory of files, as Nix's LDC has it.
    string text_;
    if (isDir(config))
    {
        string[] names;
        foreach (e; dirEntries(config, SpanMode.depth))
            if (e.isFile)
                names ~= e.name;
        foreach (name; names.sort)
            text_ ~= readText(name) ~ "\n";
    }
    else
        text_ = readText(config);
    // A comment (LDC's `//` to the end of the line; `#` and `/* … */`, which
    // libconfig has and LDC rejects, alike) is skipped whole, quotes and
    // all: a path named there configures nothing, and is neither mentioned
    // nor a directory. LDC's own
    // `00-docs.conf` names `/usr/local/lib/` and `-I/usr/local/include` in
    // its examples: read as directories, every file beneath them would be
    // hashed into the identity, which on an Ubuntu runner is the whole of
    // `/usr/local/lib`, so probably its Android SDK (inferred, not checked
    // there): runs took ten minutes longer.
    import std.string : indexOf;

    // A switch's path: an import or library root, or any other a switch names
    // (`-P-I/opt/headers`, `-L/opt/lib/x.a`), which `mentioned` takes too.
    void consider(const(char)[] s)
    {
        if (mentioned !is null && s.startsWith("@") && s.length > 1)
            *mentioned ~= s.idup; // a response file, kept as one
        // `@file` too: LDC expands a response file a configuration names.
        foreach (prefix; ["-I=", "-P=-I", "-P-I", "-P-isystem", "-P-idirafter", "-L-L", "-L-rpath=", "-L", "-I",
                "-J=", "-J", "-conf=", "--conf=", "-defaultlib=", "-gcc=", "-linker=", "-Xcc=-I", "-Xcc=", "@"])
            if (s.startsWith(prefix))
            {
                s = s[prefix.length .. $];
                break;
            }
        if (mentioned !is null && s.startsWith("/") && !s.canFind('%'))
            *mentioned ~= s.idup;
        if (s.startsWith("/") && !s.canFind('%') && exists(s) && isDir(s) && !dirs.canFind(s))
            dirs ~= s.idup;
    }
    for (size_t i; i < text_.length; ++i)
    {
        const lineComment = text_[i] == '#'
            || (text_[i] == '/' && i + 1 < text_.length && text_[i + 1] == '/');
        if (lineComment || (text_[i] == '/' && i + 1 < text_.length && text_[i + 1] == '*'))
        {
            const from = lineComment && text_[i] == '#' ? i + 1 : i + 2;
            const end = text_[from .. $].indexOf(lineComment ? "\n" : "*/");
            if (end < 0)
                break;
            // Onto the line feed, which ends nothing, or the comment's `/`.
            i = from + end + (lineComment ? 0 : 1);
            continue;
        }
        // A string: `"…"`, with escapes, or LDC's WYSIWYG `` `…` ``.
        const quote = text_[i];
        if (quote != '"' && quote != '`')
            continue;
        size_t j = i + 1;
        while (j < text_.length && text_[j] != quote)
            j += quote == '"' && text_[j] == '\\' ? 2 : 1; // `\"` is no string's end
        if (j > text_.length)
            j = text_.length;
        consider(text_[i + 1 .. j]);
        i = j;
    }
    // DMD's `dmd.conf` names its switches unquoted, on `DFLAGS=` lines.
    {
        import std.string : lineSplitter, strip;
        import std.array : split;

        foreach (line; text_.lineSplitter)
        {
            const l = line.strip;
            if (l.startsWith("DFLAGS="))
                foreach (word; l["DFLAGS=".length .. $].split)
                    if (!word.startsWith("\""))
                        consider(word);
        }
    }
    return dirs;
}

/// A path a comment names is no directory of the configuration, nor
/// mentioned by it: LDC's `00-docs.conf` names `/usr/local/lib/` so.
@("graph_driver.configDirectories.commentsNameNothing")
@system unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.process : thisProcessID;

    const made = buildPath(tempDir, text("config-directories-test-", thisProcessID));
    const named = buildPath(made, "lib");
    const commentedOut = buildPath(made, "commented");
    mkdirRecurse(named);
    mkdirRecurse(commentedOut);
    scope (exit)
        rmdirRecurse(made);
    const config = buildPath(made, "ldc2.conf");
    write(config, text("// lib-dirs = [ \"", commentedOut, "/\" ];\n",
        "//     post-switches = [ \"-I", commentedOut, "\" ];\n",
        "# \"", commentedOut, "\"\n/* \"", commentedOut, "\"\n \"", commentedOut, "\" */\n",
        // An unbalanced quote in a comment pairs with nothing, and an
        // escaped one ends no string.
        "// say \"hi\n", "\"a \\\" // b\"\n",
        // Nor do comment markers inside a WYSIWYG string.
        "rpath = `x/*sdk # y`;\n",
        "\"default\": { lib-dirs = [ \"", named, "\" ]; }; // \"", commentedOut, "\"\n"));
    string[] mentioned;
    assert(configDirectories(config, &mentioned) == [named]);
    assert(mentioned == [named]);
}

// The C compiler's startup objects and C library, as it resolves them in the
// environment a build action has, which is cleared (BGA4): the dev shell's
// wrapper adds every package's headers through `NIX_CFLAGS_COMPILE`.
string[] cRuntimeFiles(string cc)
{
    bool answered;
    return cRuntimeFiles(cc, answered);
}

/// ditto, with `answered` saying whether every query exited zero.
string[] cRuntimeFiles(string cc, out bool answered)
{
    import std.process : Config, execute;
    import std.string : lineSplitter, strip;

    string[] found;
    answered = true;
    foreach (name; ["crt1.o", "crti.o", "crtn.o", "Scrt1.o", "libc.so", "libc.a", "libgcc.a"])
    {
        const r = execute([cc, "-print-file-name=" ~ name], null, Config.newEnv);
        answered &= r.status == 0;
        const path = r.output.strip;
        // A name it cannot resolve comes back bare.
        if (r.status == 0 && path.startsWith("/"))
            found ~= path.idup;
    }
    return found;
}

// The directories the C compiler searches for `#include <…>`, in a build
// action's cleared environment.
string[] cIncludeDirectories(string cc)
{
    bool answered;
    string[] ignored;
    return cIncludeDirectories(cc, answered, ignored);
}

/// ditto, with `answered` saying whether the compiler exited zero, and
/// `ignored` the directories it searches when they exist and found missing.
string[] cIncludeDirectories(string cc, out bool answered, out string[] ignored)
{
    import std.process : Config, execute;
    import std.string : lineSplitter, strip;

    string[] dirs;
    bool inList;
    const r = execute([cc, "-E", "-v", "-x", "c", "/dev/null", "-o", "/dev/null"], null, Config.newEnv);
    answered = r.status == 0;
    foreach (line; r.output.lineSplitter)
    {
        enum missing = "ignoring nonexistent directory \"";
        if (line.startsWith(missing) && line.endsWith("\""))
            ignored ~= line[missing.length .. $ - 1].idup;
        if (line.startsWith("#include <...> search starts here:"))
            inList = true;
        else if (line.startsWith("End of search list."))
            break;
        else if (inList && line.strip.startsWith("/"))
        {
            // Clang marks Apple's framework directories.
            enum framework = " (framework directory)";
            auto dir = line.strip;
            // Outside the store they are named and not read: the whole SDK's.
            dirs ~= (dir.endsWith(framework) && dir.startsWith("/nix/store/") ? dir[0 .. $ - framework.length] : dir).idup;
        }
    }
    return dirs;
}

// The store-path closure of `paths` (BGT2), sorted; null when it cannot be
// queried, as without Nix.
string[] storeClosure(const string[] paths)
{
    import std.process : execute;
    import std.string : lineSplitter;

    if (!paths.length)
        return [];
    const r = execute(["nix-store", "--query", "--requisites"] ~ paths);
    return r.status == 0 ? r.output.lineSplitter.map!(l => l.idup).array.sort.release : null;
}

/**
The text a toolchain identity digests (BGT1–BGT3): each component of
`files` and `trees` that resolves into the Nix store, by the sorted closure
`closure` gives of them all; each other file as `file <digest> <path>`, each
other directory as `tree <digest> <path>` (the digest of its files' paths and
digests, sorted), and a component that is not there as `absent <path>`.
Without a closure (no Nix), store paths are read as host ones.
*/
string identityListing(const string[] files, const string[] trees, scope string[] delegate(const string[]) closure)
{
    import std.file : exists, isDir, isFile, read;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    static string resolved(string path)
    {
        import core.stdc.stdlib : free;
        import core.sys.posix.stdlib : realpath;
        import std.string : fromStringz, toStringz;

        auto r = (() @trusted => realpath(path.toStringz, null))();
        if (r is null)
            return path;
        scope (exit)
            (() @trusted => free(r))();
        return (() @trusted => r.fromStringz.idup)();
    }
    static string fileDigest(string path) => hexOf(blake3(cast(const(ubyte)[]) read(path)));
    static string treeDigest(string dir)
    {
        string[] entries;
        foreach (e; dirEntries(dir, SpanMode.depth))
            if (e.isFile)
                entries ~= e.name ~ " " ~ fileDigest(e.name);
        return hexOf(blake3(cast(const(ubyte)[]) entries.sort.release.join("\n")));
    }

    string[] store, host;
    foreach (p; files ~ trees)
    {
        if (!p.length)
            continue;
        const r = resolved(p);
        (r.startsWith("/nix/store/") ? store : host) ~= r;
    }
    string[] lines;
    if (store.length)
    {
        const c = closure(store);
        if (c is null)
            host ~= store;
        else
            lines ~= c;
    }
    foreach (p; host)
        lines ~= !exists(p) ? "absent " ~ p
            : isDir(p) ? "tree " ~ treeDigest(p) ~ " " ~ p // a configuration may be a directory
            : "file " ~ fileDigest(p) ~ " " ~ p;
    return lines.sort.uniq.array.join("\n");
}

/// A host component is named by its contents, a store one by its closure,
/// and both kinds may mix (BGT2, BGT3).
@("graph_driver.identityListing.hostAndStore")
@system unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.process : thisProcessID;

    const made = buildPath(tempDir, text("toolchain-identity-test-", thisProcessID));
    mkdirRecurse(buildPath(made, "include", "sys"));
    scope (exit)
        rmdirRecurse(made);
    // The listing names a path resolved: macOS's temporary directory is
    // beneath `/var`, a link to `/private/var`.
    const dir = () @trusted {
        import core.stdc.stdlib : free;
        import core.sys.posix.stdlib : realpath;
        import std.string : fromStringz, toStringz;

        auto r = realpath(made.toStringz, null);
        assert(r !is null, made);
        scope (exit)
            free(r);
        return r.fromStringz.idup;
    }();
    write(buildPath(dir, "cc"), "#!/bin/sh\n");
    write(buildPath(dir, "include", "sys", "types.h"), "typedef int t;\n");
    string[] queried;
    string[] closure(const string[] paths)
    {
        queried = paths.dup;
        return ["/nix/store/aaa-ldc"];
    }
    const files = [buildPath(dir, "cc"), "/nix/store/aaa-ldc/bin/ldc2", buildPath(dir, "gone")];
    const trees = [buildPath(dir, "include")];
    const before = identityListing(files, trees, &closure);
    assert(queried == ["/nix/store/aaa-ldc/bin/ldc2"]);
    assert(before.canFind("/nix/store/aaa-ldc\n"));
    assert(before.canFind("absent " ~ buildPath(dir, "gone")));
    assert(before.canFind(" " ~ buildPath(dir, "cc")) && before.canFind("tree "));

    // An edited host header changes the identity; so does an edited tool.
    write(buildPath(dir, "include", "sys", "types.h"), "typedef long t;\n");
    const header = identityListing(files, trees, &closure);
    assert(header != before);
    write(buildPath(dir, "cc"), "#!/bin/sh\nexit 0\n");
    assert(identityListing(files, trees, &closure) != header);

    // Without Nix, a store path is read as a host one.
    string[] none(const string[]) => null;
    assert(identityListing([buildPath(dir, "cc"), "/nix/store/aaa-ldc/bin/ldc2"], null, &none)
        .canFind("absent /nix/store/aaa-ldc/bin/ldc2"));
}


/**
BGS7's operations on the store beneath `cache`, behind `ci cache stats`,
`list`, `gc`, `verify` and `remove`: `size`, `list`, `gc`, `verify`, `evict[=<results bytes>]`,
and `remove-key=`, `remove-task=`, `remove-package=` or
`remove-toolchain=` a value.
*/
int cacheOp(string cache, string op)
{
    import std.stdio : stdout;
    import sparkles.build_graph.execute : storeOperation;

    auto w = stdout.lockingTextWriter;
    return storeOperation(cache, op, w);
}

/// With `--fetch-sources`: the registry sources the run fetched (BGR4),
/// which planning reads in place of `SPARKLES_DUB_SOURCES`'s.
__gshared string fetchedSources;

/**
BGR4 without Nix: fetches the packages the dub lockfiles pin into
`<cache>/build/v<layout>/sources`, verified by the locks' hashes. Archives come
through `curl`, repositories through a shallow `git fetch` of the pinned
commit. Returns the sources directory, or null after printing why not.
*/
string fetchSources(string root, string cache)
{
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, Rights, SymlinkPolicy;
    import sparkles.build_primitives.git_env : runGit;
    import sparkles.build_graph.fetch : Fetcher, fetchLockedSources;
    import sparkles.event_horizon.sys : BlockingVfs;
    import std.file : mkdirRecurse;
    import std.process : execute;

    import sparkles.build_graph.store : layoutVersion;

    // Inside the current layout: BGS10 removes an older one, sources and all.
    const sourcesPath = buildPath(cache, "build", text("v", layoutVersion), "sources");
    mkdirRecurse(sourcesPath);
    auto tree = systemTree();
    const locked = readDubLocks([root.buildPath("nix", "dub-lock.json"), root.buildPath("nix", "ci-dub-lock.json")],
        tree);
    if (locked.hasError)
    {
        stderr.writeln("plan-graph: ", locked.error);
        return null;
    }
    auto vfs = new BlockingVfs;
    auto sources = openRoot!(Rights.all)(vfs, sourcesPath, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    if (sources.hasError)
    {
        stderr.writeln("plan-graph: cannot open ", sourcesPath);
        return null;
    }
    const curl = onPath("curl");
    auto fetcher = Fetcher(
        (string url, string destination) => curl !is null
            && execute([curl, "-sSfL", "--retry", "2", "-o", destination, url]).status == 0,
        (string url, string commit, string destination) {
            mkdirRecurse(destination);
            return runGit(["init", "-q"], destination).status == 0
                && runGit(["fetch", "-q", "--depth", "1", url, commit], destination).status == 0
                && runGit(["-c", "advice.detachedHead=false", "checkout", "-q", "FETCH_HEAD"], destination).status == 0;
        },
        // As nixpkgs' `importDubLock` does: `dub fetch` from a registry of
        // the one archive, which places the package as dub holds it.
        (string name, string version_, string archive, string destination) {
            import std.file : copy, exists, rename, rmdirRecurse;

            const dub = onPath("dub");
            const registry = destination ~ ".registry/" ~ name;
            const home = destination ~ ".home";
            mkdirRecurse(registry);
            scope (exit)
                foreach (dir; [destination ~ ".registry", home])
                    if (dir.exists)
                        rmdirRecurse(dir);
            copy(archive, buildPath(registry, name ~ "-" ~ version_ ~ ".zip"));
            if (dub is null || execute([dub, "fetch", name ~ "@" ~ version_, "--cache=user", "--skip-registry=standard",
                    "--registry=file://" ~ registry], ["DUB_HOME": home]).status != 0)
                return false;
            const placed = buildPath(home, "packages", name, version_, name);
            if (!placed.exists)
                return false;
            rename(placed, destination);
            return true;
        });
    if (const why = fetchLockedSources(locked.value, sources.value, sourcesPath, fetcher))
    {
        stderr.writeln("plan-graph: ", why);
        return null;
    }
    return sourcesPath;
}

/**
Oracle 3, manifest completeness: each compile of a `--trace-compiles` run
ran under `strace`, and its trace is compared with the manifest its
dependency output gave. Every file it opened for reading, the toolchain's
store paths and the host's `/etc`, `/proc`, `/sys` and `/dev` aside, must
be a file of the manifest; every lookup that failed beneath one of its
import or string import roots must be an absent candidate or a directory
one lies beneath; and every write, rename or removal must fall inside its
own output and measurement directories (invariant 6). Returns the
failures, one per line; empty when the oracle holds.
*/
string[] manifestCompleteness(const ActionGraph g, string root, string runDirectory, out size_t compiles,
    out size_t opened, out size_t failedLookups)
{
    import std.file : exists, isDir, readText;
    import std.string : lineSplitter;
    import sparkles.build_graph.execute : RunLayout, makeRulePrerequisites;

    const layout = RunLayout(root, runDirectory);
    string[] failures;
    string absolute(string p) => p.startsWith("$RUN/") ? runDirectory ~ p[4 .. $]
        : p.startsWith("/") ? p : buildPath(root, p);
    foreach (ref a; g.actions)
    {
        if (a.kind != ActionKind.compile)
            continue;
        const measure = layout.measureOf(a.id), out_ = layout.outOf(a.id);
        const tracePath = buildPath(measure, "trace");
        if (!tracePath.exists)
            continue; // reused, or not traced
        ++compiles;
        bool[string] files, absent;
        foreach (line; readText(buildPath(measure, "digests")).lineSplitter)
            if (line.length > 66)
                files[buildNormalizedPath(absolute(line[66 .. $]))] = true;
        // The compiler's search probes when it wrote them (BGK2), expanded;
        // otherwise its expanded list.
        const probesFile = buildPath(measure, "probes");
        if (probesFile.exists)
        {
            import sparkles.build_graph.probes : eachAbsent, parseProbes, Probes;

            Probes probes;
            string[] rest;
            if (!parseProbes(readText(probesFile), probes, rest))
            {
                failures ~= text(a.id.text, ": its search probes are malformed");
                continue;
            }
            foreach (p; rest)
                absent[buildNormalizedPath(absolute(p))] = true;
            cast(void) eachAbsent(probes, (string p) {
                absent[buildNormalizedPath(absolute(p))] = true;
                return true;
            });
        }
        else
            foreach (p; makeRulePrerequisites(readText(buildPath(measure, "absent"))))
                absent[buildNormalizedPath(absolute(p))] = true;
        string[] roots, cRoots;
        a.action.match!(
            (ref const ProcessAction p) {
                foreach (arg; p.argv)
                    foreach (prefix; ["-I=", "-J="])
                        if (arg.startsWith(prefix) && !arg[prefix.length .. $].startsWith("$"))
                            roots ~= buildNormalizedPath(absolute(arg[prefix.length .. $]));
                // The C roots the key covers whole (BGK2): a C source's own
                // directory and each C include root in the worktree.
                foreach (arg; p.argv)
                    if (arg.startsWith("-P-I") && !arg[4 .. $].startsWith("/"))
                        cRoots ~= buildNormalizedPath(absolute(arg[4 .. $]));
                    else if (arg.length > 2 && arg[0] != '-' && !arg.startsWith("/")
                            && (arg.endsWith(".c") || arg.endsWith(".i")))
                        cRoots ~= buildNormalizedPath(absolute(arg)).dirName;
                // LDC hands the preprocessor the D import roots too.
                if (cRoots.length)
                    cRoots ~= roots;
            },
            (ref const _) {});
        bool underAbsent(string path)
        {
            if (path in absent)
                return true;
            foreach (k, _; absent)
                if (k.startsWith(path ~ "/"))
                    return true;
            return false;
        }
        bool ours(string path) => path.startsWith(out_ ~ "/") || path == out_
            || path.startsWith(measure ~ "/") || path == measure || path.startsWith("/dev/");
        bool host(string path) => ["/nix/store/", "/etc/", "/proc/", "/sys/", "/dev/"].canFind!(h => path.startsWith(h));
        foreach (ref e; parseTrace(readText(tracePath), root))
        {
            if (e.path.length == 0)
                continue;
            const writes = e.call.canFind("rename") || e.call.canFind("unlink") || e.call.canFind("mkdir")
                || e.call.canFind("rmdir") || ((e.call == "openat" || e.call == "open")
                    && (e.args.canFind("O_WRONLY") || e.args.canFind("O_RDWR") || e.args.canFind("O_CREAT")));
            if (writes)
            {
                if (!ours(e.path))
                    failures ~= text(a.id.text, ": writes outside its directories: ", e.call, " ", e.path);
                continue;
            }
            if ((e.call == "openat" || e.call == "open") && e.ok && !e.args.canFind("O_DIRECTORY"))
            {
                if (host(e.path) || ours(e.path) || (e.path.exists && e.path.isDir))
                    continue;
                ++opened;
                // A path the manifest names through a link names the same bytes.
                if (e.path !in files)
                    failures ~= text(a.id.text, ": read but not in the manifest: ", e.path);
                continue;
            }
            // A failed lookup in the store needs no candidate: nothing appears there.
            if (!e.ok && e.ret.canFind("ENOENT") && !host(e.path) && roots.canFind!(r => e.path.startsWith(r ~ "/")))
            {
                ++failedLookups;
                if (!underAbsent(e.path) && !cRoots.canFind!(r => e.path.startsWith(r ~ "/")))
                    failures ~= text(a.id.text, ": a failed lookup that is no absent candidate: ", e.path);
            }
        }
    }
    return failures;
}


/++
Adds to `tools` the tools of each host of `configs` other than the build
platform, from the toolchain table (BGH4, BGH5): its compiler, archiver, C
driver and linker, the configuration file and source tree its compiler
reports, whether it writes the dependency output, and its toolchain
identity (BGT1). The error, or null.
+/
string hostTools(ref Tools tools, const string[] configs, string cache = null, bool keep = true)
{
    import std.process : execute;
    import sparkles.build_graph.actions : HostTools;

    const table = toolchainTable();
    if (table.hasError)
        return table.error;
    // Planning then refuses a variant of any host the run has no tools for.
    tools.build = table.value.build;
    foreach (config; configs)
    {
        if (config == table.value.build || config in tools.hosts)
            continue;
        const entry = table.value.host(config);
        if (entry is null)
            return text("the toolchain table has no host ", config, "; it has ", table.value.names.join(", "));
        const own = Tools(compiler: entry.ldc, archiver: entry.archiver, cc: entry.cc, linker: entry.linker,
            fail: tools.fail);
        const id = identified(own, cache, keep, !entry.platform.triple.canFind("-apple-"));
        const t = id.toolchain;
        const output = id.output;
        tools.hosts[config] = HostTools(compiler: entry.ldc, archiver: entry.archiver, cc: entry.cc,
            linker: entry.linker, config: t.config, triple: entry.platform.triple,
            prefixMaps: t.root.length ? [t.root ~ "=/ldc"] : null,
            dependencyOutput: output.digests, probesOutput: output.probes,
            bodiesOutput: output.bodies && interfaceCutoff,
            identity: t.identity);
    }
    return null;
}

/**
BGK10: whether the run cuts off between compiles: unless
`SPARKLES_CI_INTERFACE_CUTOFF=0`, which asks the compiler for no listing of
unread bodies and keys every module by its bytes, as the build did before the
cutoff (a comparison runs so).
*/
bool interfaceCutoff() @safe => environment.get("SPARKLES_CI_INTERFACE_CUTOFF", "1") != "0";

/// Which of the LDC fork's dependency outputs a compiler writes (BGK2):
/// the digests, which a manifest needs, and the search probes, used only
/// with them. Off with `--no-dependency-output`.
struct DependencyOutput
{
    bool digests; /// `--makedeps-digests` (and `--makedeps-absent`)
    bool probes;  /// `--makedeps-probes`
    /// `--makedeps-bodies` (BGK10), used only with the probes, which tell a
    /// module apart from a string import
    bool bodies;
}

/// ditto: what `compiler --help-hidden` lists, when it exits zero.
DependencyOutput dependencyOutputOf(string compiler)
{
    bool answered;
    return dependencyOutputOf(compiler, answered);
}

/// ditto, with `answered` saying whether the compiler answered, or was not asked.
DependencyOutput dependencyOutputOf(string compiler, out bool answered)
{
    import std.process : execute, ProcessException;

    if (noDependencyOutput || !compiler.length)
    {
        answered = true;
        return DependencyOutput.init;
    }
    try
    {
        const help = execute([compiler, "--help-hidden"]);
        answered = help.status == 0;
        return answered ? dependencyOptions(help.output) : DependencyOutput.init;
    }
    catch (ProcessException)
        return DependencyOutput.init;
}

/// ditto, from a help text: an option counts only as the start of one of
/// its lines (`  --makedeps-probes=<filename>  - …`), never as text elsewhere
/// in it (a program's path in its usage line).
DependencyOutput dependencyOptions(string help) @safe pure
{
    import std.algorithm.searching : any;
    import std.string : lineSplitter, stripLeft;

    bool has(string name) => help.lineSplitter.any!(l => l.stripLeft.startsWith("--" ~ name ~ "=")
        || l.stripLeft.startsWith("-" ~ name ~ "="));
    const digests = has("makedeps-digests");
    const probes = digests && has("makedeps-probes");
    return DependencyOutput(digests, probes, probes && has("makedeps-bodies"));
}

///
@("graph_driver.dependencyOptions")
@safe pure unittest
{
    assert(dependencyOptions("  --makedeps-digests=<filename>   - …\n  --makedeps-probes=<filename>   - …\n")
        == DependencyOutput(true, true));
    assert(dependencyOptions("  --makedeps-digests=<filename>   - …\n") == DependencyOutput(true, false));
    assert(dependencyOptions("USAGE: /nix/store/x-makedeps-probes/bin/ldc2 [options]\n  --makedeps-digests=<f> - …\n")
        == DependencyOutput(true, false), "a path naming the option is no option");
    assert(dependencyOptions("  --makedeps-digests=<f> - …\n  --makedeps-probes=<f> - …\n  --makedeps-bodies=<f> - …\n")
        == DependencyOutput(true, true, true));
    assert(dependencyOptions("  --makedeps-digests=<f> - …\n  --makedeps-bodies=<f> - …\n")
        == DependencyOutput(true, false, false), "the bodies need the probes");
    assert(dependencyOptions("  --makedeps-probes=<filename>   - …\n") == DependencyOutput(false, false),
        "probes only with digests");
}

/// A toolchain identified (§8), with the dependency output its compiler writes.
struct IdentifiedTools
{
    Toolchain toolchain;     ///
    DependencyOutput output; ///
}

/**
`tools` identified: $(LREF toolchainOf) and $(LREF dependencyOutputOf), or, for
a store toolchain, what an earlier run found (BGT5), kept beneath `cache` in
`toolchains/<key>`. The key holds `ci`'s own binary, each tool as named and
the store path it resolves to, and what else the compiler's probes read: the
working directory, `$HOME` and `$DFLAGS`, and each configuration file LDC or
DMD searches outside the store, by its identity or its absence. A toolchain
with a tool, a component or a path its configuration names outside the store,
or a probe that failed, is identified anew each run; so is every one without
`cache`. Only with `keep` is a new identity kept (a dry run writes nothing,
CIC1).
*/
IdentifiedTools identified(const Tools tools, string cache, bool keep = true, bool startsWithFiles = startupFiles)
{
    import std.array : appender;

    const key = cache.length ? toolchainKey(tools) : null;
    IdentifiedTools r;
    if (key.length)
    {
        Dir!(BlockingVfs, Rights.all) dir;
        // A regular file, read through no link, and small: a kept identity
        // is a few hundred bytes.
        auto bytes = appender!(ubyte[]);
        if (openToolchains(cache, false, dir) && !dir.readFile(key, bytes, identifiedMaximum + 1).hasError
                && bytes[].length <= identifiedMaximum
                && parseIdentified((() @trusted => cast(string) bytes[].idup)(), key, r))
            return r;
    }
    bool answered;
    r.toolchain = toolchainOf(tools, startsWithFiles);
    r.output = dependencyOutputOf(tools.compiler, answered);
    // Best effort: an identity that cannot be kept is found again next run.
    Dir!(BlockingVfs, Rights.all) dir;
    if (keep && key.length && r.toolchain.inStore && answered && openToolchains(cache, true, dir))
        cast(void) dir.writeFileAtomic(key, identifiedText(r, key));
    return r;
}

// `<cache>/toolchains`, opened beneath `cache` so no link is followed, and
// made when `make` says so.
private bool openToolchains(string cache, bool make, out Dir!(BlockingVfs, Rights.all) dir) @safe
{
    import core.lifetime : move;
    import std.file : mkdirRecurse;
    import sparkles.base.vfs.handles : ambientAuthority, openRoot;
    import sparkles.base.vfs.types : DotDotPolicy, ResolvePolicy, SymlinkPolicy;

    if (make)
    {
        try
            mkdirRecurse(cache);
        catch (Exception)
            return false;
    }
    auto root = openRoot!(Rights.all)(new BlockingVfs, cache, ambientAuthority(),
        ResolvePolicy(SymlinkPolicy.beneath, DotDotPolicy.reject));
    if (root.hasError)
        return false;
    auto made = make ? root.value.walkAll("toolchains") : root.value.walk("toolchains");
    if (made.hasError)
        return false;
    dir = move(made.value);
    return true;
}

// BGT5's key: `ci`'s binary, each tool as named and resolved, and what the
// compiler's probes read besides, each value after its length; null when a
// tool resolves outside the store or `ci`'s own binary cannot be named.
private string toolchainKey(const Tools tools)
{
    import std.digest : LetterCase, toHexString;
    import std.digest.sha : sha256Of;
    import std.file : getcwd, thisExePath;
    import std.path : dirName;

    string s = text("toolchain-cache ", identifiedFormat, "\n");
    void field(string name, string value)
    {
        s ~= text(name, " ", value.length, ":", value, "\n");
    }
    const exe = thisExePath;
    const self = ambientIdentity(exe);
    if (!self.length)
        return null;
    field("ci", exe);
    field("ci-identity", self);
    field("dependency-output", text(!noDependencyOutput));
    string[2][] named = [["compiler", tools.compiler], ["cc", tools.cc], ["linker", tools.linker],
        ["archiver", tools.archiver], ["fail", tools.fail], ["device", tools.deviceCompiler]];
    foreach (t; tools.shaderTools)
        named ~= t;
    foreach (n; named)
    {
        const resolved = n[1].length ? realPathOf(n[1]) : null;
        if (n[1].length && !inNixStore(resolved))
            return null;
        field(n[0], n[1]);
        field(n[0] ~ "-resolved", resolved);
    }
    // LDC and DMD search their working directory, `$HOME`, the directory
    // they were run from and `/etc` for a configuration, before or after
    // their own (LDC's `ConfigFile::locate`, DMD's `findConfFile`): one made
    // there changes what the probe reports.
    const cwd = getcwd();
    const home = environment.get("HOME", "");
    field("cwd", cwd);
    field("home", home);
    field("DFLAGS", environment.get("DFLAGS", "\x01unset"));
    string[] candidates = [buildPath(cwd, "ldc2.conf"), buildPath(cwd, "dmd.conf"), "/etc/ldc2.conf",
        "/etc/ldc/ldc2.conf", "/etc/dmd.conf"];
    if (home.length)
        candidates ~= [buildPath(home, ".ldc", "ldc2.conf"), buildPath(home, "dmd.conf"), buildPath(home, ".dmd.conf")];
    // And the XDG configuration directories, which newer LDCs search too.
    const xdgHome = environment.get("XDG_CONFIG_HOME", home.length ? buildPath(home, ".config") : "");
    field("XDG_CONFIG_HOME", environment.get("XDG_CONFIG_HOME", "\x01unset"));
    if (xdgHome.length)
        candidates ~= buildPath(xdgHome, "ldc", "ldc2.conf");
    field("XDG_CONFIG_DIRS", environment.get("XDG_CONFIG_DIRS", "\x01unset"));
    foreach (dir; environment.get("XDG_CONFIG_DIRS", "/etc/xdg").split(':'))
        if (dir.length)
            candidates ~= buildPath(dir, "ldc", "ldc2.conf");
    if (tools.compiler.length && !inNixStore(tools.compiler))
    {
        const bin = dirName(tools.compiler);
        candidates ~= [buildPath(bin, "ldc2.conf"), buildPath(bin, "dmd.conf"),
            buildPath(bin, "..", "etc", "ldc2.conf"), buildPath(bin, "..", "etc", "dmd.conf")];
    }
    foreach (candidate; candidates)
        field("conf " ~ candidate, ambientIdentity(candidate));
    return sha256Of(s).toHexString!(LetterCase.lower).idup;
}

// `path` with every link resolved, or null when it does not resolve.
private string realPathOf(string path) @safe
{
    import core.stdc.stdlib : free;
    import core.sys.posix.stdlib : realpath;
    import std.string : fromStringz, toStringz;

    const z = path.toStringz;
    auto r = (() @trusted => realpath(z, null))();
    if (r is null)
        return null;
    scope (exit)
        (() @trusted => free(r))();
    return (() @trusted => r.fromStringz.idup)();
}

private enum identifiedFormat = 4;
private enum size_t identifiedMaximum = 4096;

// A kept identity's text (BGT5): its fields, naming the key it is kept under,
// then the BLAKE3 digest of all of them, so damage is a miss.
private string identifiedText(const ref IdentifiedTools r, string key) @safe
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    const fields = text("format ", identifiedFormat, "\nkey ", key, "\nidentity ", r.toolchain.identity,
        "\nconfig ", r.toolchain.config, "\nroot ", r.toolchain.root, "\ndigests ", r.output.digests,
        "\nprobes ", r.output.probes, "\nbodies ", r.output.bodies, "\n");
    return fields ~ "sum " ~ hexOf(blake3(cast(const(ubyte)[]) fields)) ~ "\n";
}

// ditto, back: each field exactly once and in order, under `key` only.
private bool parseIdentified(string source, string key, out IdentifiedTools r) @safe
{
    import std.algorithm.searching : all;
    import std.ascii : isDigit, isLower;
    import std.string : lineSplitter;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    static immutable names = ["format", "key", "identity", "config", "root", "digests", "probes", "bodies", "sum"];
    string[names.length] values;
    size_t n, summed;
    foreach (line; source.lineSplitter)
    {
        const space = line.indexOf(' ');
        if (n >= names.length || space <= 0 || line[0 .. space] != names[n])
            return false;
        values[n++] = line[space + 1 .. $];
        if (n == names.length - 1)
            summed = (() @trusted => line.ptr + line.length + 1 - source.ptr)();
    }
    static bool hex64(string v) @safe pure
        => v.length == 64 && v.all!(c => c.isDigit || c.isLower && c <= 'f');
    bool flag(string v, out bool b)
    {
        b = v == "true";
        return v == "true" || v == "false";
    }
    if (n != names.length || summed > source.length
            || hexOf(blake3(cast(const(ubyte)[]) source[0 .. summed])) != values[8])
        return false;
    if (values[0] != text(identifiedFormat) || values[1] != key || !key.length || !hex64(values[2]))
        return false;
    if (!inNixStore(values[3]) || values[4].length && !inNixStore(values[4]))
        return false;
    if (!flag(values[5], r.output.digests) || !flag(values[6], r.output.probes) || !flag(values[7], r.output.bodies)
            || r.output.probes && !r.output.digests || r.output.bodies && !r.output.probes)
        return false;
    r.toolchain = Toolchain(values[2], values[3], values[4], true);
    return true;
}

/// A kept identity reads back as it was written, under its own key only; a
/// damaged or reordered one does not.
@("graph_driver.identifiedText")
@safe unittest
{
    import std.array : replicate;

    IdentifiedTools r;
    r.toolchain = Toolchain("a".replicate(64), "/nix/store/x-ldc/etc/ldc2.conf", "/nix/store/x-ldc", true);
    r.output = DependencyOutput(true, false);
    const kept = identifiedText(r, "k");
    IdentifiedTools back;
    assert(parseIdentified(kept, "k", back) && back == r);
    assert(!parseIdentified(kept, "other", back), "another key's");
    assert(!parseIdentified(kept.replace("a".replicate(64), "b".replicate(64)), "k", back), "a digit changed");
    assert(!parseIdentified(kept.replace("x-ldc/etc", "y-ldc/etc"), "k", back), "a store path changed");
    assert(!parseIdentified(kept[0 .. 40], "k", back), "a truncated one");
    assert(!parseIdentified(kept ~ "what x\n", "k", back));
    assert(!parseIdentified(kept.replace("probes false", "probes true\nprobes false"), "k", back), "a field twice");
}

/// The digest checks what it covers, and the fields are checked besides.
@("graph_driver.parseIdentified.fields")
@safe unittest
{
    import std.array : replicate;
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    string resummed(string fields) => fields ~ "sum " ~ hexOf(blake3(cast(const(ubyte)[]) fields)) ~ "\n";
    string fieldsOf(string digests, string probes, string config, string identity = "a".replicate(64),
        string bodies = "false")
        => text("format ", identifiedFormat, "\nkey k\nidentity ", identity, "\nconfig ", config,
            "\nroot /nix/store/x-ldc\ndigests ", digests, "\nprobes ", probes, "\nbodies ", bodies, "\n");
    IdentifiedTools back;
    assert(parseIdentified(resummed(fieldsOf("true", "true", "/nix/store/c")), "k", back));
    assert(!parseIdentified(resummed(fieldsOf("yes", "false", "/nix/store/c")), "k", back), "a flag spelled otherwise");
    assert(!parseIdentified(resummed(fieldsOf("false", "true", "/nix/store/c")), "k", back), "probes without digests");
    assert(!parseIdentified(resummed(fieldsOf("true", "false", "/etc/ldc2.conf")), "k", back), "a host configuration");
    assert(!parseIdentified(resummed(fieldsOf("true", "false", "/nix/store/c", "A".replicate(64))), "k", back));
    assert(parseIdentified(resummed(fieldsOf("true", "true", "/nix/store/c", "a".replicate(64), "true")), "k", back)
        && back.output.bodies);
    assert(!parseIdentified(resummed(fieldsOf("true", "false", "/nix/store/c", "a".replicate(64), "true")), "k", back),
        "bodies without probes");
}

/// A tool outside the store, or one that is not there, is never kept: its key
/// is null.
@("graph_driver.toolchainKey.hostTools")
@system unittest
{
    import std.file : remove, tempDir, write;
    import std.process : thisProcessID;

    const host = buildPath(tempDir, text("toolchain-key-host-", thisProcessID));
    write(host, "#!/bin/sh\n");
    scope (exit)
        remove(host);
    assert(toolchainKey(Tools(compiler: host)) is null);
    assert(toolchainKey(Tools(compiler: "/nonexistent/ldc2")) is null);
}

/**
The tools a run names, by absolute path: the build platform's compiler,
archiver, C driver and linker from the toolchain table (BGH4), the generator
tools found on `PATH`; and their identity (§8): the compiler's
configuration passed explicitly, its own tree remapped to `/ldc` (BGA11), the
fork's dependency output used when the compiler has it. Returns null, or why the tools cannot be named.
*/
string pathTools(out Tools tools, out Toolchain toolchain, string cache = null, bool keep = true)
{
    import std.process : execute;

    // The build platform's toolchain, from the table (BGH4): its compiler,
    // archiver, C driver and linker (lld on Linux, by the build-settings
    // policy; elsewhere the C driver's own, as dub's links are: macOS's
    // `ld64.lld` asserts on the Objective-C method lists of the windowing
    // packages). The generator tools stay the build platform's `PATH`'s.
    const table = toolchainTable();
    if (table.hasError)
        return table.error;
    const build = &table.value.buildHost();
    const compiler = compilerName == "dmd" ? build.dmd : build.ldc;
    tools = Tools(compiler: compiler, archiver: build.archiver, cc: build.cc, linker: build.linker,
        fail: onPath("false"), deviceCompiler: onPath("ldc2-vulkan"));
    foreach (name; ["spirv-val", "spirv-opt", "spirv-dis", "spirv-as", "spirv-cross", "glslangValidator"])
        tools.shaderTools ~= [name, onPath(name)];
    if (!tools.compiler.length || !tools.cc.length)
        return text("the toolchain table's build platform, ", table.value.build, ", names no ", compilerName,
            " or no C driver");
    // The fork's dependency output, which a compile's manifest comes from,
    // and the toolchain's identity (BGT5).
    const id = identified(tools, cache, keep);
    tools.dependencyOutput = id.output.digests;
    tools.probesOutput = id.output.probes;
    tools.bodiesOutput = id.output.bodies && interfaceCutoff;
    toolchain = id.toolchain;
    tools.config = toolchain.config;
    if (testTimeout != Duration.max)
        tools.testLimit = testTimeout;
    // The library directories a C driver finds through `$LIBRARY_PATH`, and
    // the `-L` ones Nix's compiler wrapper adds from `$NIX_LDFLAGS`.
    foreach (dir; environment.get("LIBRARY_PATH", "").split(":"))
        if (dir.length && !tools.libraryPath.canFind(dir))
            tools.libraryPath ~= dir;
    foreach (flag; environment.get("NIX_LDFLAGS", "").split(" "))
        if (flag.startsWith("-L") && flag.length > 2 && !tools.libraryPath.canFind(flag[2 .. $]))
            tools.libraryPath ~= flag[2 .. $];
    if (toolchain.root.length)
        tools.prefixMaps = [toolchain.root ~ "=/ldc"];
    return null;
}

/**
The environment a run declares to its generators and tests (BGX1): the
driver's own, with a `dub` first on `PATH` that records each call beside
itself, in `trap`, and fails, so an action that runs dub is seen. Without
`write`, the trap is named and not made: what a run that writes nothing
keys its actions with.
*/
EnvEntry[] declaredEnvironment(string trap, bool write = true)
{
    import std.file : mkdirRecurse, setAttributes, writeFile = write;

    if (write)
    {
        mkdirRecurse(trap);
        writeFile(buildPath(trap, "dub"), "#!/bin/sh\necho \"$@\" >> '" ~ buildPath(trap, "calls") ~ "'\nexit 1\n");
        setAttributes(buildPath(trap, "dub"), octal!755);
    }
    EnvEntry[] declared;
    foreach (name, value; environment.toAA)
        declared ~= EnvEntry(name, name == "PATH" ? trap ~ ":" ~ value : value);
    declared.sort!((a, b) => a.name < b.name);
    return declared;
}

/**
`ci cache explain <task>` (BGS8): plans the selection the last `ci test`
recorded beneath `cache` ($(LREF LastRun)) — its packages, legs, coverage —
so that `task` names what that run's lines named, or, with no run recorded,
every package; and looks `task` up, with each action it needs, as a run
beneath `cache` would, executing nothing and publishing nothing. `task` is
an id, or a prefix of one id or of one id's key ($(LREF uniqueTask)).

Writes to `writer` what each action reached would do, in the order reached
(a hit, a digest record serving it, a miss and its class with what
differs), then the task's own line: its verdict, or, when a prerequisite
misses, that it is not reached and why. Returns 0, or 2 when the task is
unknown or ambiguous, or the repository cannot be planned.
*/
int explainTask(W)(string root, string cache, string task, ref W writer)
{
    import std.datetime.systime : Clock;
    import std.process : thisProcessID;
    import sparkles.base.logger : trace;

    void say(string line) { writer.put(line); writer.put("\n"); }

    string why;
    const last = lastRun(cache, why);
    auto o = RunOptions(into: buildPath(cache, "runs", text("explain-", Clock.currTime.toUnixTime, "-",
        thisProcessID)), cache: cache, tasks: [task], explain: true);
    if (why.length)
        trace(i"explain: $(why); planning every package");
    else
    {
        trace(i"explain: planning the last `ci test`'s $(last.packages.length) package(s)");
        o.packages = last.hosts.length ? null : last.packages.dup;
        foreach (host; last.hosts)
            o.hostApplications[host] = last.packages.dup;
        o.legs = last.legs.dup;
        o.coverage = last.coverage;
        o.buildOnly = last.buildOnly;
        o.extraFlags = last.extraFlags.dup;
        o.runtimeEnvironment = last.runtimeEnvironment.dup;
        o.profiles = copyProfiles(last.profiles);
        o.testConfiguration = last.configuration;
        o.testBuildType = last.buildType;
        o.runnerCore = true;
    }
    auto g = runGraph(root, null, o);
    if (g.error.length)
    {
        say("explain: " ~ g.error);
        return 2;
    }
    const target = uniqueTask(g.plan.graph, task, why);

    string verdict;
    string[] misses;
    foreach (line; g.stats.explained)
    {
        say(line);
        if (line.startsWith(target ~ ": "))
            verdict = line;
        else if (line.canFind(": miss (") || line.canFind(": has no key") || line.canFind(": would run"))
            misses ~= line;
    }
    say(verdict.length ? "explain " ~ verdict : text("explain ", target, ": not reached: ",
        misses.length ? misses.join("; ") : "a prerequisite did not complete"));
    return 0;
}

/**
The id of `g`'s task named `task`: that id, or the one id it is a prefix of,
or the one its handle names ($(LREF namesByHandle)), as `ci test`'s lines
show it. Null, with `why` saying so, when no id or several match.
*/
string uniqueTask(ref const ActionGraph g, string task, out string why)
{
    string[] matches;
    foreach (ref a; g.actions)
        if (a.id.text == task)
            return a.id.text;
        else if (a.id.text.startsWith(task) || namesByHandle(a.id.text, task))
            matches ~= a.id.text;
    if (matches.length == 1)
        return matches[0];
    why = matches.length ? text(matches.length, " tasks start with ", task, ": ",
        matches[0 .. matches.length < 5 ? $ : 5].join(", "), matches.length > 5 ? ", …" : "")
        : "no task " ~ task;
    return null;
}

/// Whether `query` names `id` by its key: a prefix of the key alone, or a
/// handle, `kind:keyprefix[:leg]` (`compile:b70e70`, `task.reporter_status`'s
/// `Parts.handle`).
bool namesByHandle(string id, string query) @safe pure
{
    const s = id.split(":");
    if (s.length < 5 || !query.length)
        return false;
    const q = query.split(":");
    if (q.length == 1)
        return s[4].startsWith(q[0]);
    return q.length <= 3 && q[0] == s[0] && q[1].length && s[4].startsWith(q[1])
        && (q.length == 2 || (s.length > 5 && s[5] == q[2]));
}

/// A task is named by its id, a prefix of it, or its handle.
@("graph_driver.uniqueTask.byIdOrKey")
@system unittest
{
    import sparkles.build_graph.actions : Action;
    import sparkles.build_primitives.task.model : taskId;

    ActionGraph g;
    foreach (id; ["compile:sparkles.wired:library:ldc:b70e707f743f", "compile:sparkles.wired:library:ldc:d226c34a11e3",
            "test:sparkles.wired:test-root:ldc:b70e7aaaaaaa:serial"])
    {
        Action a;
        a.id = taskId(id.split(":")).value;
        g.actions ~= a;
    }
    string why;
    assert(uniqueTask(g, "b70e707", why) == "compile:sparkles.wired:library:ldc:b70e707f743f");
    assert(uniqueTask(g, "compile:sparkles.wired:library:ldc:d2", why).endsWith("d226c34a11e3"));
    assert(uniqueTask(g, "b70e7", why) is null && why.startsWith("2 tasks start with b70e7"));
    assert(uniqueTask(g, "test:b70e7", why).endsWith(":serial"));
    assert(uniqueTask(g, "test:b70e7a:serial", why).endsWith(":serial"));
    assert(uniqueTask(g, "test:b70e7a:parallel", why) is null);
    assert(uniqueTask(g, "zz", why) is null && why == "no task zz");
}

/// `g` cut to the tasks `targets` and every action they need, through any edge.
ActionGraph needing(ref ActionGraph g, const string[] targets)
{
    bool[string] needed;
    foreach (t; targets)
        needed[t] = true;
    for (bool grew = true; grew;)
    {
        grew = false;
        foreach (ref e; g.edges)
            if (e.dependent.text in needed && e.prerequisite.text !in needed)
            {
                needed[e.prerequisite.text] = true;
                grew = true;
            }
    }
    ActionGraph sub;
    foreach (ref a; g.actions)
        if (a.id.text in needed)
            sub.actions ~= a;
    foreach (ref e; g.edges)
        if (e.prerequisite.text in needed && e.dependent.text in needed)
            sub.edges ~= e;
    return sub;
}

/**
`ci cache replace <task>` (BGS7): plans the repository's test selection
with the tools a run would name, and executes `task` (an id, or a prefix only
one id has) with its lookup bypassed, after looking up or building what it
needs; its result replaces the published one, which moves to `trash/`. A live
lease another process holds keeps the published result, and is reported.
Returns 0, 1 when the task failed or a lease held the replacement back, or 2
when the task is unknown or ambiguous.
*/
/**
What `ci test` records of its last run beneath the cache for `ci cache verify
--rerun`: the selection it planned and each action's result key. Its file,
`lastRunPath`, names its format and the store's layout, whose keys it holds,
so revisions running at once never misread or overwrite each other's.
*/
struct LastRun
{
    string[] packages;  ///
    /// The hosts it built each package's default configuration for (`--host`,
    /// BGH2), in place of its test root; empty for the build platform's tests.
    string[] hosts;
    TestLeg[] legs;     ///
    bool coverage;      ///
    bool buildOnly;     ///
    string[string] resultKeys; ///
    /// Its sanitizer's compile and link flags and its tests' variables
    /// (`--sanitize`, M8): a replay plans the variants it ran.
    string[] extraFlags;
    EnvEntry[] runtimeEnvironment; /// ditto
    /// The configuration its test roots copied and their build type (`-c`,
    /// `-b`); null for dub's defaults.
    string configuration;
    string buildType; /// ditto
    /// The test roots it planned again under a profile of their own (M12):
    /// `ci pipeline`'s sanitized tests. A replay plans them too.
    TestProfile[] profiles;
}

/// The last run's format: any change to what it holds moves it.
enum uint lastRunFormat = 4;

/// The last run's file beneath `cache`:
/// `runs/last-ci-test-<format>-v<layout>-<store format>.json`.
string lastRunPath(string cache)
{
    import sparkles.build_graph.store : layoutVersion;

    import sparkles.build_graph.store : formatVersion;

    return buildPath(cache, "runs",
        text("last-ci-test-", lastRunFormat, "-v", layoutVersion, "-", formatVersion, ".json"));
}

/// Writes `run` as the cache's last run.
void recordLastRun(string cache, const LastRun run)
{
    writeRunRecord(lastRunPath(cache), run);
}

/// Writes `run` to `path`, in the last run's format.
void writeRunRecord(string path, const LastRun run)
{
    import std.file : mkdirRecurse, rename, write;
    import std.path : dirName;
    import std.process : thisProcessID;
    import std.json : JSONValue;

    JSONValue[] legs;
    foreach (l; run.legs)
        legs ~= JSONValue(["threads": JSONValue(l.threads), "skipSlow": JSONValue(l.skipSlow),
            "name": JSONValue(l.name)]);
    JSONValue keys = JSONValue.emptyObject;
    foreach (t, k; run.resultKeys)
        keys[t] = k;
    auto j = JSONValue(["packages": JSONValue(run.packages), "legs": JSONValue(legs),
        "coverage": JSONValue(run.coverage), "buildOnly": JSONValue(run.buildOnly), "resultKeys": keys]);
    j["hosts"] = JSONValue(run.hosts);
    j["extraFlags"] = JSONValue(run.extraFlags);
    JSONValue[] environment;
    foreach (e; run.runtimeEnvironment)
        environment ~= JSONValue(["name": e.name, "value": e.value]);
    j["runtimeEnvironment"] = JSONValue(environment);
    j["configuration"] = run.configuration;
    j["buildType"] = run.buildType;
    JSONValue[] profiles;
    foreach (ref tp; run.profiles)
    {
        JSONValue[] env, plegs;
        foreach (e; tp.profile.runtimeEnvironment)
            env ~= JSONValue(["name": e.name, "value": e.value]);
        foreach (l; tp.profile.testLegs)
            plegs ~= JSONValue(["threads": JSONValue(l.threads), "skipSlow": JSONValue(l.skipSlow),
                "name": JSONValue(l.name)]);
        profiles ~= JSONValue(["packages": JSONValue(tp.packages), "flags": JSONValue(tp.profile.dflags),
            "runtimeEnvironment": JSONValue(env), "legs": JSONValue(plegs)]);
    }
    j["profiles"] = JSONValue(profiles);
    mkdirRecurse(path.dirName);
    // Renamed into place: a concurrent reader sees the old run or this one.
    const tmp = text(path, ".", thisProcessID);
    write(tmp, j.toString);
    rename(tmp, path);
}

/// The cache's last run; null `why` when there is one.
LastRun lastRun(string cache, out string why)
{
    import std.file : exists;

    if (!exists(lastRunPath(cache)))
    {
        why = "no `ci test` run is recorded beneath " ~ cache;
        return LastRun.init;
    }
    return readRunRecord(lastRunPath(cache), why);
}

/// The run recorded in `file` ($(LREF writeRunRecord)); null `why` when it
/// could be read.
LastRun readRunRecord(string file, out string why)
{
    import std.file : readText;
    import std.json : JSONException, JSONType, parseJSON;

    LastRun run;
    try
    {
        const j = parseJSON(readText(file));
        foreach (p; j["packages"].array)
            run.packages ~= p.str;
        if (auto hosts = "hosts" in j.object)
            foreach (h; hosts.array)
                run.hosts ~= h.str;
        foreach (l; j["legs"].array)
            run.legs ~= TestLeg(cast(uint) l["threads"].integer, l["skipSlow"].type == JSONType.true_,
                l["name"].str);
        run.coverage = j["coverage"].type == JSONType.true_;
        run.buildOnly = j["buildOnly"].type == JSONType.true_;
        if (auto c = "configuration" in j.object)
            run.configuration = c.str;
        if (auto b = "buildType" in j.object)
            run.buildType = b.str;
        foreach (t, k; j["resultKeys"].object)
            run.resultKeys[t] = k.str;
        if (auto flags = "extraFlags" in j.object)
            foreach (f; flags.array)
                run.extraFlags ~= f.str;
        if (auto environment = "runtimeEnvironment" in j.object)
            foreach (e; environment.array)
                run.runtimeEnvironment ~= EnvEntry(e["name"].str, e["value"].str);
        if (auto profiles = "profiles" in j.object)
            foreach (p; profiles.array)
            {
                TestProfile tp;
                foreach (s; p["packages"].array)
                    tp.packages ~= s.str;
                string[] flags;
                foreach (s; p["flags"].array)
                    flags ~= s.str;
                tp.profile.dflags = flags;
                foreach (e; p["runtimeEnvironment"].array)
                    tp.profile.runtimeEnvironment ~= EnvEntry(e["name"].str, e["value"].str);
                foreach (l; p["legs"].array)
                    tp.profile.testLegs ~= TestLeg(cast(uint) l["threads"].integer,
                        l["skipSlow"].type == JSONType.true_, l["name"].str);
                run.profiles ~= tp;
            }
    }
    catch (Exception e) // unreadable, or not the JSON it should be
        why = file ~ ": " ~ e.msg;
    return run;
}

/// A run's hosts survive the round trip, so `ci cache explain` and
/// `ci cache verify --rerun` re-plan the host's applications (BGH2); a
/// record written before `hosts` existed reads as the build platform's.
@("graph_driver.lastRun.hosts")
@system unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.process : thisProcessID;

    const cache = buildPath(tempDir, text("sparkles-last-run-", thisProcessID));
    scope (exit)
        rmdirRecurse(cache);
    recordLastRun(cache, LastRun(["text-wasm"], ["wasm32-unknown-wasip1"], null, false, true, ["a": "k"]));
    string why;
    const back = lastRun(cache, why);
    assert(!why.length, why);
    assert(back.packages == ["text-wasm"] && back.hosts == ["wasm32-unknown-wasip1"] && back.buildOnly);
    // M12: the sets planned again under a profile survive it too.
    auto withProfiles = LastRun(["base"]);
    withProfiles.profiles = [TestProfile(["base"], RequestProfile(["-fsanitize=address"],
        [EnvEntry("ASAN_OPTIONS", "x")], [TestLeg(8, false, "sanitize")]))];
    recordLastRun(cache, withProfiles);
    const profiled = lastRun(cache, why);
    assert(!why.length && profiled.profiles == withProfiles.profiles, text(profiled.profiles));
    assert(!back.extraFlags.length && !back.runtimeEnvironment.length);
    // A sanitized run's flags and variables survive it, so a replay plans
    // the sanitized variants (M8).
    recordLastRun(cache, LastRun(["base"], null, null, false, true, ["a": "k"], ["-fsanitize=address"],
        [EnvEntry("ASAN_OPTIONS", "detect_leaks=1")]));
    const sanitized = lastRun(cache, why);
    assert(!why.length, why);
    assert(sanitized.extraFlags == ["-fsanitize=address"]
        && sanitized.runtimeEnvironment == [EnvEntry("ASAN_OPTIONS", "detect_leaks=1")]);
    // `ci test -c`, `-b` (E7): re-planned with the configuration and build type.
    recordLastRun(cache, LastRun(["base"], null, null, false, false, null, null, null, "unittest-portable", "bench"));
    const configured = lastRun(cache, why);
    assert(configured.configuration == "unittest-portable" && configured.buildType == "bench", why);
    mkdirRecurse(buildPath(cache, "runs"));
    write(lastRunPath(cache),
        `{"packages": ["base"], "legs": [], "coverage": false, "buildOnly": false, "resultKeys": {}}`);
    const older = lastRun(cache, why);
    assert(!why.length && older.packages == ["base"] && !older.hosts.length, why);
    // Another revision's file, in another format or layout, is not this one's.
    write(buildPath(cache, "runs", "last-ci-test.json"), `{"packages": ["other"]}`);
    assert(lastRun(cache, why).packages == ["base"], why);
}

/**
`ci cache verify --rerun` (BGS9, CIC13): re-plans the last `ci test` run's
selection and re-executes `tasks`, or else CIC13's sample of `n` compiles
and `n` other actions by `HEAD`, each with its lookup bypassed into a private
store; a result whose outputs differ is removed, and fails the check. `jobs`
weighted units run at once, or one per processor (`ci pipeline` runs it
beside its tests, CIC13). `record` names the run to re-plan in place of the
cache's last one, which another run may replace meanwhile. `suspects` names
a file that gets, a line each as they are found, the keys of the differing
results that could not be removed: the caller removes them once its own
leases end.
*/
int rerunCheck(W)(string root, string cache, size_t n, const string[] tasks, ref W writer, uint jobs = 0,
    string record = null, string suspects = null)
{
    import sparkles.build_graph.execute : determinismSample;
    import sparkles.build_primitives.git_env : runGitStdout;
    import std.datetime.systime : Clock;
    import std.process : thisProcessID;
    import std.string : lineSplitter, strip;

    void say(string line) { writer.put(line); writer.put("\n"); }

    string why;
    const run = record.length ? readRunRecord(record, why) : lastRun(cache, why);
    if (why.length)
    {
        say("verify --rerun: " ~ why);
        return 2;
    }
    const head = runGitStdout(["rev-parse", "HEAD"], root);
    auto sample = tasks.length ? tasks.dup : determinismSample(run.resultKeys, head.output.strip, n);
    if (!sample.length)
    {
        say("verify --rerun: the last run has no cacheable action to check");
        return 0;
    }
    string[][string] hostApplications;
    foreach (host; run.hosts)
        hostApplications[host] = run.packages.dup;
    auto g = runGraph(root, null, RunOptions(into: buildPath(cache, "runs",
        text("check-", Clock.currTime.toUnixTime, "-", thisProcessID)), cache: cache, check: true,
        checkTasks: sample, checkKeys: run.resultKeys.dup, suspects: suspects, packages: run.hosts.length ? null : run.packages.dup,
        jobs: jobs,
        hostApplications: hostApplications, legs: run.legs.dup, coverage: run.coverage, buildOnly: true,
        extraFlags: run.extraFlags.dup, runtimeEnvironment: run.runtimeEnvironment.dup,
        profiles: copyProfiles(run.profiles), testConfiguration: run.configuration, testBuildType: run.buildType));
    if (g.error.length)
    {
        say("verify --rerun: " ~ g.error);
        return 2;
    }
    foreach (line; g.log.lineSplitter)
        if (line.canFind("nondeterministic"))
            say(line.idup);
    const unchecked = uncheckedSample(sample, run.resultKeys, g);
    foreach (line; unchecked)
        say("verify --rerun: " ~ line);
    const differing = g.stats.misses.get("nondeterministic", 0);
    say(text("verify --rerun: ", sample.length - unchecked.length, " of ", sample.length, " sampled action(s) compared, ",
        differing, " differed", differing ? text("; ", g.stats.suspects.length, " result(s) removed, ",
            g.stats.suspectsKept.length, " kept by a live lease") : ""));
    return differing || unchecked.length || g.exitCode != 0 ? 1 : 0;
}

/**
Why each action of `sample` that run `g` did not check was not, a line each
(CIC13): the re-plan lacks it or left it unneeded, or it ran again but was
compared with no published result, or with another than the one the checked
run used (`keys`, by task), as when its inputs changed meanwhile. A sampled
action counts as checked only when it was compared with exactly that one.
*/
string[] uncheckedSample(const string[] sample, const string[string] keys, ref const GraphRun g) @safe
{
    string[] lines;
    foreach (id; sample)
    {
        const key = keys.get(id, null), compared = g.stats.compared.get(id, null);
        // A task named by hand that the record has no key for has nothing to
        // be compared with either.
        if (compared.length && compared == key)
            continue;
        lines ~= id ~ (!g.plan.graph.actions.canFind!(a => a.id.text == id)
            ? ": the re-plan does not hold it" : !g.stats.executedTasks.canFind(id) ? ": it did not run again"
            : !key.length ? ": the run's record has no result of it" : compared.length ? ": compared with " ~ compared ~ ", not the run's " ~ key
            : ": it ran again, but no published result was there to compare it with") ~ "; it was not checked";
    }
    return lines;
}

/// An action that ran again without its run's own result to compare with,
/// as one whose inputs changed does, was not checked.
@("graph_driver.uncheckedSample.ranIsNotCompared")
@safe unittest
{
    import sparkles.build_graph.actions : Action;
    import sparkles.build_primitives.task.action : InertAction, TaskAction;
    import sparkles.build_primitives.task.model : taskId;

    GraphRun g;
    foreach (name; ["a", "b", "c", "d"])
    {
        g.plan.graph.actions ~= Action(ActionKind.compile, taskId("compile", name).value, 0,
            TaskAction(InertAction()), null, 1);
        if (name != "d")
            g.stats.executedTasks ~= "compile:" ~ name;
    }
    g.stats.compared = ["compile:a": "ka", "compile:c": "other", "compile:f": "kf"];
    assert(uncheckedSample(["compile:f"], null, g).length == 1, "no recorded key to be compared with");
    const lines = uncheckedSample(["compile:a", "compile:b", "compile:c", "compile:d", "compile:e"],
        ["compile:a": "ka", "compile:b": "kb", "compile:c": "kc", "compile:d": "kd", "compile:e": "ke"], g);
    assert(lines.length == 4, text(lines));
    assert(lines[0].startsWith("compile:b: it ran again, but no published"), lines[0]);
    assert(lines[1].startsWith("compile:c: compared with other, not the run's kc"), lines[1]);
    assert(lines[2].startsWith("compile:d: it did not run again"), lines[2]);
    assert(lines[3].startsWith("compile:e: the re-plan does not hold it"), lines[3]);
}

/// Another run's record replaces the cache's last one; a run's own stays.
@("graph_driver.readRunRecord.notTheSharedOne")
@system unittest
{
    import std.file : exists, rmdirRecurse, tempDir;
    import std.process : thisProcessID;

    const cache = buildPath(tempDir, text("ci-run-record-", thisProcessID));
    scope (exit)
        if (exists(cache))
            rmdirRecurse(cache);
    const own = buildPath(cache, "runs", "mine", "determinism.json");
    writeRunRecord(own, LastRun(["base"], null, null, false, false, ["compile:a": "ka"]));
    recordLastRun(cache, LastRun(["versions"]));
    string why;
    const mine = readRunRecord(own, why);
    assert(!why.length && mine.packages == ["base"] && mine.resultKeys.length == 1
        && mine.resultKeys["compile:a"] == "ka", why);
    assert(lastRun(cache, why).packages == ["versions"], why);

    // The check reads the record it is given: the shared one has nothing to
    // check, and the one given names a file that is not there.
    import std.array : appender;

    auto said = appender!string;
    assert(rerunCheck(cache, cache, 4, null, said) == 0, said[]);
    assert(rerunCheck(cache, cache, 4, null, said, 0, buildPath(cache, "none.json")) == 2, said[]);
}

int replaceTask(W)(string root, string cache, string task, ref W writer)
{
    import std.datetime.systime : Clock;
    import std.process : thisProcessID;
    import std.string : lineSplitter;

    void say(string line) { writer.put(line); writer.put("\n"); }

    auto g = runGraph(root, null, RunOptions(into: buildPath(cache, "runs",
        text("replace-", Clock.currTime.toUnixTime, "-", thisProcessID)), cache: cache, tasks: [task],
        replaceTasks: [task]));
    if (g.error.length)
    {
        say("replace: " ~ g.error);
        return 2;
    }
    string why;
    const target = g.plan.graph.actions.length ? uniqueTask(g.plan.graph, task, why) : null;
    // What the run found (TDM21), which the verdict may point to.
    foreach (line; g.log.lineSplitter)
        if (line.canFind(" notice] "))
            say(line.idup);
    string verdict;
    const status = replaceVerdict(g, target, verdict);
    say(verdict);
    return status;
}

/**
What `ci cache replace` says of the run `g` that replaced `target` (BGS7),
and its exit status, from the run's statistics: 0 only when the action's own
result took the published one's place; 1 when the action failed, when a live
lease another process holds kept the published result, or when nothing was
published (a publication that failed leaves the action successful, BGS2).
*/
int replaceVerdict(ref const GraphRun g, string target, out string verdict) @safe pure
{
    const held = g.stats.replaceWaits.canFind(target);
    const replaced = g.stats.replaced.canFind(target);
    const key = g.stats.resultKeys.get(target, null);
    const before = g.stats.trashed.canFind(target) ? "; the result it replaced is in trash/"
        : "; no result was published before it";
    verdict = held ? text("replace ", target, ": a live lease another process holds keeps the published result")
        : g.exitCode != 0 ? (replaced
            ? text("replace ", target, ": the action failed; its failure, ", key, ", is published", before)
            : text("replace ", target, ": the action failed; the published result stays"))
        : !replaced ? text("replace ", target, ": the action published nothing in its place; see its notices")
        : text("replace ", target, ": published ", key, before);
    return replaced && !held && g.exitCode == 0 ? 0 : 1;
}

/// A replacement a live lease held back fails, whatever the transcript
/// shows; one that published succeeds.
@("graph_driver.replaceVerdict.aLiveLeaseFails")
@safe unittest
{
    enum t = "compile:sparkles.p:library:ldc:abc";
    GraphRun g;
    g.stats.resultKeys[t] = "k1";
    string verdict;
    // A successful action that published nothing (BGS2) replaced nothing.
    assert(replaceVerdict(g, t, verdict) == 1 && verdict.canFind("published nothing"), verdict);
    g.stats.replaced = [t];
    assert(replaceVerdict(g, t, verdict) == 0, verdict);
    assert(verdict == "replace " ~ t ~ ": published k1; no result was published before it", verdict);
    g.stats.trashed = [t];
    assert(replaceVerdict(g, t, verdict) == 0, verdict);
    assert(verdict == "replace " ~ t ~ ": published k1; the result it replaced is in trash/", verdict);
    g.stats.replaceWaits = [t];
    assert(replaceVerdict(g, t, verdict) == 1, verdict);
    assert(verdict == "replace " ~ t ~ ": a live lease another process holds keeps the published result", verdict);
    g.exitCode = 1;
    g.stats.replaceWaits = null;
    // A deterministic failure is published (BGA9): it took the result's place.
    assert(replaceVerdict(g, t, verdict) == 1, verdict);
    assert(verdict == "replace " ~ t ~ ": the action failed; its failure, k1, is published; the result it replaced "
        ~ "is in trash/", verdict);
    g.stats.replaced = null;
    assert(replaceVerdict(g, t, verdict) == 1 && verdict.canFind("the published result stays"), verdict);
}

/**
The name a single-file package `name` is planned under (CIC8, M9):
`name~<the first eight hex digits of the SHA-256 of the file's directory,
relative to the worktree `root`>`, so packages from different directories
never meet, and a file keeps its name in every run and every worktree.
Both paths are absolute, as planning gives them.
*/
string keptApart(string name, string file, string root) @safe pure
{
    import std.ascii : LetterCase;
    import std.digest.sha : sha256Of, toHexString;
    import std.path : dirName, relativePath;

    // With `/` on every system, so the digest is one name everywhere.
    const dir = file.dirName.relativePath(root).replace("\\", "/");
    return name ~ "~" ~ sha256Of(dir).toHexString!(LetterCase.lower)[0 .. 8].idup;
}

/// `r`'s root package renamed `to` wherever the resolution names it; its
/// binary keeps the name its recipe gives it.
void renameRoot(ref Resolution r, string to) @safe pure
{
    const from = r.rootPackage;
    r.rootPackage = to;
    if (auto c = from in r.configurations)
    {
        r.configurations[to] = *c;
        r.configurations.remove(from);
    }
    foreach (ref e; r.hiddenEdges)
        if (e.package_ == from)
            e.package_ = to;
    foreach (ref t; r.targets)
    {
        if (t.package_ == from)
            t.package_ = to;
        foreach (ref n; t.packages)
            if (n == from)
                n = to;
        foreach (ref n; t.dependencies)
            if (n == from)
                n = to;
        foreach (ref n; t.linkDependencies)
            if (n == from)
                n = to;
    }
}

@("graph_driver.keptApart.byDirectory")
@safe pure unittest
{
    assert(keptApart("demo", "/r/a/demo.d", "/r") != keptApart("demo", "/r/b/demo.d", "/r"));
    assert(keptApart("demo", "/r/a/demo.d", "/r") == keptApart("demo", "/r/a/other.d", "/r"));
    assert(keptApart("demo", "/r/a/demo.d", "/r") == keptApart("demo", "/w/a/demo.d", "/w"),
        "the same in another worktree");
    assert(keptApart("demo", "/r/a/demo.d", "/r").startsWith("demo~"));
}

@("graph_driver.renameRoot.consistent")
@safe pure unittest
{
    import sparkles.build_primitives.resolve.configure : ResolvedTarget;
    import sparkles.build_primitives.resolve.hidden_edges : HiddenEdge;

    Resolution r;
    r.rootPackage = "demo";
    r.configurations = ["demo": "application", "sparkles:base": "library"];
    ResolvedTarget root, base;
    root.package_ = "demo";
    root.packages = ["demo"];
    root.dependencies = ["sparkles:base"];
    root.linkDependencies = ["sparkles:base"];
    root.settings.targetName = "demo";
    base.package_ = "sparkles:base";
    base.packages = ["sparkles:base"];
    r.targets = [root, base];
    HiddenEdge e;
    e.package_ = "demo";
    r.hiddenEdges = [e];
    renameRoot(r, "demo~12345678");
    assert(r.rootPackage == "demo~12345678" && r.configurations == ["demo~12345678": "application",
        "sparkles:base": "library"]);
    assert(r.targets[0].package_ == "demo~12345678" && r.targets[0].packages == ["demo~12345678"]);
    assert(r.targets[0].settings.targetName == "demo", "its binary keeps its name");
    assert(r.targets[1].package_ == "sparkles:base" && r.targets[0].dependencies == ["sparkles:base"]);
    assert(r.hiddenEdges[0].package_ == "demo~12345678");
}

// `resolve`, its time a planning span of its own.
private auto timedResolve(ref ResolveRequest request, ResolveTree tree)
{
    import sparkles.build_primitives.plan_profile : PlanSpan, planSpanBegin, planSpanEnd;

    auto span = PlanSpan("resolve");
    return resolve(request, tree);
}

/++
Where the build platform's `pkg-config` answers are kept between runs
(BGP3): a directory beneath the store, set by the run before it plans; null
keeps none. A dry run reads them and writes none (CIC1).
+/
__gshared string pkgConfigAnswerDir;
__gshared bool pkgConfigAnswersWritable;

/++
`pkg-config`'s answers, kept in the store across runs (build-graph BGP3).
An answer is a function of the program, the variables it and its wrapper
read, and the directories it searches; when all of them lie in the Nix
store, whose contents are fixed by their names, the same query is answered
the same way, so it is kept under the digest of all of them and the query.
Otherwise every query asks the program.
+/
final class StoredPkgConfig : PkgConfigDriver
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    private SystemPkgConfig inner;
    private string dir;  // null: the program's answers are not fixed
    private string salt; // the program and its variables
    private bool writable;

    this(SystemPkgConfig inner, string executable, string answerDir, bool writable)
    {
        import std.algorithm.sorting : sort;
        import std.file : getSize, thisExePath, timeLastModified;

        this.inner = inner;
        this.writable = writable;
        if (!answerDir.length || !inNixStore(executable))
            return;
        const vars = pkgConfigEnvironment();
        // Over an array, not the AA: a `return` from its `foreach` body (a
        // delegate) crashed in this constructor, whose frame a closure holds.
        foreach (name; vars.keys)
            if (namesSearchedDirectories(name) && !storeOnly(vars[name]))
                return;
        // `ci` parses the answers (`--path`, `--search-path`, `--requires`):
        // another `ci` keeps its own.
        string s = "pkg-config-answers 3\n" ~ executable ~ "\n";
        try
        {
            const exe = thisExePath;
            s ~= text(exe, " ", getSize(exe), " ", timeLastModified(exe).stdTime, "\n");
        }
        catch (Exception)
            return;
        foreach (name; vars.keys.sort)
            s ~= name ~ "=" ~ vars[name] ~ "\n";
        salt = s;
        // The compiled-in default it also searches must lie in the store too.
        dir = answerDir;
        const defaults = ask("--variable pc_path", () {
                import std.process : execute;
                import std.string : strip;

                try
                {
                    const r = (() @trusted => execute([executable, "--variable", "pc_path", "pkg-config"]))();
                    // Killed, or never run by a wrapper: no answer.
                    if (r.status < 0 || r.status >= 126)
                        inner.spawnFailed = true;
                    return r.status == 0 ? "1" ~ r.output.strip : "0";
                }
                catch (Exception)
                {
                    inner.spawnFailed = true;
                    return "0";
                }
            }, &flagged);
        if (defaults[0] != '1' || !storeOnly(defaults[1 .. $]))
            dir = null;
    }

    // `query`'s answer: kept when it is a function of the store alone, never
    // for a query that names a file (read whatever the search path), and
    // never one the program could not be started to give. `valid` says
    // whether a kept answer has the shape its query's answer has; one that
    // has not is asked again.
    private string ask(string query, scope string delegate() @safe compute,
        scope bool delegate(string) @safe valid) @safe
    {
        import std.algorithm.searching : canFind;

        if (dir is null || query.canFind('/') || query.canFind(".pc"))
            return compute();
        const file = buildPath(dir, hexOf(blake3(cast(const(ubyte)[]) (salt ~ "\0" ~ query))));
        string answer;
        try
        {
            import std.file : exists, readText;

            if (exists(file))
            {
                const kept = readText(file);
                // Whole: its digest, then the answer.
                if (kept.length > 64 && kept[0 .. 64] == hexOf(blake3(cast(const(ubyte)[]) kept[64 .. $])))
                {
                    answer = kept[64 .. $];
                    if (valid(answer))
                        return answer;
                }
            }
        }
        catch (Exception)
        {
        }
        inner.spawnFailed = false;
        answer = compute();
        if (writable && !inner.spawnFailed)
            keep(file, answer);
        return answer;
    }

    private static void keep(string file, string answer) @safe
    {
        import std.file : exists, mkdirRecurse, remove, rename, write;
        import std.path : dirName;
        import std.process : thisProcessID;

        const temporary = text(file, ".", thisProcessID, ".tmp");
        try
        {
            mkdirRecurse(file.dirName);
            write(temporary, hexOf(blake3(cast(const(ubyte)[]) answer)) ~ answer);
            rename(temporary, file);
        }
        catch (Exception)
        {
            try
                if (exists(temporary))
                    remove(temporary);
            catch (Exception)
            {
            }
        }
    }

    private bool flagged(string a) @safe => a.length && (a[0] == '0' || a[0] == '1');

    bool exists(string name) @safe => ask("--exists\0" ~ name, () => inner.exists(name) ? "1" : "0",
        (string a) => a == "0" || a == "1") == "1";

    bool libs(const string[] names, out string output) @safe
    {
        const a = ask("--libs\0" ~ names.join("\0"), () { string o; return (inner.libs(names, o) ? "1" : "0") ~ o; },
            &flagged);
        output = a[1 .. $];
        return a[0] == '1';
    }

    bool cflags(const string[] names, out string output) @safe
    {
        const a = ask("--cflags\0" ~ names.join("\0"), () { string o; return (inner.cflags(names, o) ? "1" : "0") ~ o; },
            &flagged);
        output = a[1 .. $];
        return a[0] == '1';
    }

    string pcFile(string name) @safe
    {
        const a = ask("--path\0" ~ name, () { const f = inner.pcFile(name); return f is null ? "0" : "1" ~ f; },
            &flagged);
        return a[0] == '1' ? a[1 .. $] : null;
    }

    string[] searchPath() @safe
    {
        const a = ask("--search-path", () => "1" ~ inner.searchPath().join("\n"), &flagged)[1 .. $];
        return a.length ? a.split("\n") : null;
    }

    string[] requires(string name) @safe
    {
        const a = ask("--requires\0" ~ name, () => "1" ~ inner.requires(name).join("\n"), &flagged)[1 .. $];
        return a.length ? a.split("\n") : null;
    }
}

/++
Planning's summaries kept in the store (build-graph BGP3): one file per
key beneath `<cache>/plan-summaries/<scanner>`, the scanner named by this
program's path, size and modification time, so a `ci` built again keeps
summaries of its own. A dry run reads them and writes none (CIC1).
+/
final class StoredPlanMemo : PlanMemo
{
    import sparkles.base.hash.blake3 : blake3;
    import sparkles.build_graph.store : hexOf;

    private string dir;
    private bool writable;
    // What an earlier plan of the same request asked for, in one file: a plan
    // asks for thousands. Read once anything is asked.
    private string packName;
    private bool packRead, packGrew;
    private string[string] packed, used;

    this(string cache, bool writable, string request = null)
    {
        packName = request.length ? "pack-" ~ request : null;
        import std.file : getSize, thisExePath, timeLastModified;

        string scanner = "plan-summaries 2\n";
        try
        {
            const exe = thisExePath;
            scanner ~= text(exe, "\n", getSize(exe), "\n", timeLastModified(exe).stdTime);
        }
        catch (Exception)
            return;
        dir = buildPath(cache, "plan-summaries", hexOf(blake3(cast(const(ubyte)[]) scanner))[0 .. 32]);
        this.writable = writable;
        if (writable)
        {
            // Marked as used, so another scanner's run does not prune it.
            import std.datetime.systime : Clock;
            import std.file : exists, mkdirRecurse, setTimes;

            try
            {
                mkdirRecurse(dir);
                setTimes(dir, Clock.currTime, Clock.currTime);
            }
            catch (Exception)
            {
            }
            pruneOthers(buildPath(cache, "plan-summaries"));
        }
    }

    // Another scanner's summaries, unused for a week, are another `ci`'s that
    // is gone: removed, as the store removes what no run has touched.
    private void pruneOthers(string parent)
    {
        import core.time : days;
        import std.datetime.systime : Clock;
        import std.file : DirEntry, dirEntries, rmdirRecurse, SpanMode, timeLastModified;

        try
            foreach (DirEntry e; dirEntries(parent, SpanMode.shallow))
                if (e.isDir && e.name != dir && Clock.currTime - e.timeLastModified > 7.days)
                    rmdirRecurse(e.name);
        catch (Exception)
        {
        }
    }

    private string fileOf(string key) @safe
    {
        const h = hexOf(blake3(cast(const(ubyte)[]) key));
        return buildPath(dir, h[0 .. 2], h);
    }

    private static string checkOf(string key, string value) @safe
        => hexOf(blake3(cast(const(ubyte)[]) text(key.length, ":", key, value)));

    string get(string key) @safe
    {
        import std.file : readText;

        if (dir is null)
            return null;
        if (!packRead)
            readPack();
        if (auto v = key in packed)
        {
            used[key] = *v;
            return *v;
        }
        try
        {
            // Whole: the digest of the key and the value, then the value.
            const kept = readText(fileOf(key));
            if (kept.length <= 64 || kept[0 .. 64] != checkOf(key, kept[64 .. $]))
                return null;
            used[key] = kept[64 .. $];
            packGrew = true;
            return kept[64 .. $];
        }
        catch (Exception)
            return null;
    }

    private enum packMagic = "sparkles-plan-pack 1\n";

    // The pack: a line, the digest of the rest, then each key and value after
    // its length. One that does not read whole holds nothing.
    private void readPack() @trusted
    {
        import std.file : getSize, read;

        packRead = true;
        if (!packName.length)
            return;
        try
        {
            const file = buildPath(dir, packName);
            if (getSize(file) > (1UL << 28))
                return;
            const s = cast(string) read(file);
            enum head = packMagic.length + 64;
            if (s.length < head || s[0 .. packMagic.length] != packMagic
                    || s[packMagic.length .. head] != hexOf(blake3(cast(const(ubyte)[]) s[head .. $])))
                return;
            string rest = s[head .. $];
            bool take(out string v)
            {
                if (rest.length < 4)
                    return false;
                size_t n;
                foreach (i; 0 .. 4)
                    n |= cast(size_t) cast(ubyte) rest[i] << (8 * i);
                if (n > rest.length - 4)
                    return false;
                v = rest[4 .. 4 + n];
                rest = rest[4 + n .. $];
                return true;
            }
            string[string] all;
            while (rest.length)
            {
                string k, v;
                if (!take(k) || !take(v))
                    return;
                all[k] = v;
            }
            packed = all;
            // In use, so no other run removes it as a week idle.
            import core.time : days;
            import std.datetime.systime : Clock;
            import std.file : setTimes, timeLastModified;

            if (writable && Clock.currTime - timeLastModified(file) > 1.days)
                setTimes(file, Clock.currTime, Clock.currTime);
        }
        catch (Exception)
        {
        }
    }

    /// Keeps what this plan asked for in one file, for the next; `whole` when
    /// it asked for all a plan of the request does, else beside what is there.
    void keepPack(bool whole)
    {
        import std.algorithm.sorting : sort;
        import std.array : appender;
        import std.datetime.systime : Clock;
        import std.file : dirEntries, remove, rename, SpanMode, write;
        import std.path : baseName;
        import std.process : thisProcessID;
        import core.time : days;

        if (dir is null || !writable || !packName.length || !packGrew && !(whole && packed.length > 2 * used.length))
            return;
        auto w = appender!string;
        void put(string s)
        {
            foreach (i; 0 .. 4)
                w ~= cast(char)(s.length >> (8 * i));
            w ~= s;
        }
        string[string] all = used.dup;
        if (!whole)
            foreach (k, v; packed)
                all[k] = v;
        foreach (k; all.keys.sort.release)
        {
            put(k);
            put(all[k]);
        }
        import std.random : unpredictableSeed;

        const file = buildPath(dir, packName), temporary = text(file, ".", thisProcessID, "-", unpredictableSeed, ".tmp");
        try
        {
            write(temporary, packMagic ~ hexOf(blake3(cast(const(ubyte)[]) w[])) ~ w[]);
            rename(temporary, file);
            // Another worktree's, or an interrupted write's, gone for a week.
            foreach (e; dirEntries(dir, "pack-*", SpanMode.shallow))
                if (e.isFile && e.name != file && Clock.currTime - e.timeLastModified > 7.days)
                    remove(e.name);
        }
        catch (Exception)
        {
        }
    }

    void put(string key, string value) @safe
    {
        import std.file : mkdirRecurse, rename, write;
        import std.path : dirName;
        import std.process : thisProcessID;

        if (dir is null)
            return;
        used[key] = value;
        packGrew = true;
        if (!writable)
            return;
        const file = fileOf(key);
        try
        {
            mkdirRecurse(file.dirName);
            const temporary = text(file, ".", thisProcessID, ".tmp");
            write(temporary, checkOf(key, value) ~ value);
            rename(temporary, file);
        }
        catch (Exception)
        {
            try
            {
                import std.file : exists, remove;

                const temporary = text(file, ".", thisProcessID, ".tmp");
                if (exists(temporary))
                    remove(temporary);
            }
            catch (Exception)
            {
            }
        }
    }
}

/// Where `planRepository` keeps its summaries, set by the run before it plans.
__gshared PlanMemo planMemo;

/// BGP6: what of a kept plan the next plan takes; null, none.
__gshared PartialPlan planPartial;
