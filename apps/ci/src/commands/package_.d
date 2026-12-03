/**
`ci build` and `ci run` (build-graph PLAN E7): what `dub build` and `dub run`
take for a package of the repository, planned on the build graph and
executed against the shared store.

A command names one package as dub does: `:<name>` (or `sparkles:<name>`), a
package directory, or a single-file package (a `.d` file with an inline
recipe, BGR6); with none, the working directory's package. `-c` and `-b`
choose its configuration and build type, `--compiler` the toolchain table's
`ldc2` or `dmd`. A request the graph cannot model is refused with what blocks
it (BGG7); nothing falls back to dub.

The artifact lands where dub writes it, in the package's `targetPath` (its
directory without one); a single-file package's only when its recipe names
a `targetPath`, as `dub run --single --temp-build` leaves the tree alone.
`ci run` then runs it with the arguments after `--`, unchanged, in its
`workingDirectory` (else the caller's), and exits with its status.
*/
module commands.package_;

import std.algorithm.searching : canFind, endsWith, startsWith;
import std.array : join;
import std.conv : text;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, relativePath;
import std.process : environment;

import cli : DryRunMode, TestOutput;
import graph_driver : PackageRequest;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;

/// One `ci build` or `ci run`, as its options name it.
struct PackageInvocation
{
    string operand;       /// the package, as dub takes it; empty for the working directory's
    string configuration; ///
    string buildType;     /// empty for dub's `debug`
    string compiler;      /// empty for `$DC`, else the table's `ldc2` or `dmd`
    bool run;             /// `ci run`: run the artifact
    string[] arguments;   /// with `run`, the program's arguments
    uint jobs;            /// the weighted capacity; 0 for the host's processors
    TestOutput output;    /// how the build reports
    bool tempBuild;       /// as dub's `--temp-build`: the artifact stays in the run directory
    DryRunMode dryRun;    /// plan-only or read-only explain; builds and runs nothing
}

/**
The request `operand` names, as `dub build` takes a package (E7):
`:<name>` or `<root>:<name>`, a single-file package (a `.d` file), or a
package directory, relative to `cwd`; with none, `cwd`'s package. A
directory holding a sub-package of the root recipe names it by its short
name, so the request is the one `ci test` plans; any other directory must
lie inside `root`. The error, or null.
*/
string packageRequestOf(string root, string rootName, const string[] subPackageDirectories, string cwd,
    string operand, out PackageRequest request, scope bool delegate(string) @safe isFile,
    scope bool delegate(string) @safe isRecipeDirectory) @safe
{
    if (operand.startsWith(":") || operand.startsWith(rootName ~ ":"))
    {
        request.subPackage = operand[operand.indexOfColon + 1 .. $];
        return request.subPackage.length ? null : "`" ~ operand ~ "` names no sub-package";
    }
    const path = buildNormalizedPath(absolutePath(operand.length ? operand : ".", cwd));
    if (!path.startsWith(root ~ "/") && path != root)
        return "`" ~ (operand.length ? operand : cwd) ~ "` lies outside the repository at " ~ root
            ~ "; ci builds the repository's packages";
    if (path.endsWith(".d"))
    {
        if (!isFile(path))
            return "`" ~ operand ~ "`: no such file";
        request.singleFile = path;
        return null;
    }
    if (!isRecipeDirectory(path))
        return "`" ~ (operand.length ? operand : cwd) ~ "` holds no dub.sdl or dub.json"
            ~ (operand.length ? "" : "; name a package (:<name>, a directory or a file)");
    const relative = path == root ? "" : relativePath(path, root);
    if (subPackageDirectories.canFind(relative))
        request.subPackage = relative.baseName;
    else
        request.directory = path;
    return null;
}

private size_t indexOfColon(string s) @safe pure nothrow @nogc
{
    foreach (i, c; s)
        if (c == ':')
            return i;
    return s.length;
}

@("commands.package_.packageRequestOf")
@safe unittest
{
    const subs = ["libs/base", "apps/hue"];
    bool file(string p) @safe => p == "/r/libs/base/examples/x.d";
    bool recipe(string p) @safe => p == "/r/libs/base" || p == "/r/apps/hue" || p == "/r/docs/example" || p == "/r";
    PackageRequest r;
    assert(packageRequestOf("/r", "sparkles", subs, "/r", ":base", r, &file, &recipe) is null);
    assert(r.subPackage == "base" && !r.directory.length);
    assert(packageRequestOf("/r", "sparkles", subs, "/r", "sparkles:hue", r, &file, &recipe) is null);
    assert(r.subPackage == "hue");
    // A directory: a sub-package's by its name, any other by its path.
    assert(packageRequestOf("/r", "sparkles", subs, "/r/libs", "base", r, &file, &recipe) is null);
    assert(r.subPackage == "base");
    assert(packageRequestOf("/r", "sparkles", subs, "/r/apps/hue", "", r, &file, &recipe) is null);
    assert(r.subPackage == "hue", "the working directory's package");
    assert(packageRequestOf("/r", "sparkles", subs, "/r", "docs/example", r, &file, &recipe) is null);
    assert(r.directory == "/r/docs/example" && !r.subPackage.length);
    assert(packageRequestOf("/r", "sparkles", subs, "/r/libs/base", "examples/x.d", r, &file, &recipe) is null);
    assert(r.singleFile == "/r/libs/base/examples/x.d");
    // What it refuses.
    assert(packageRequestOf("/r", "sparkles", subs, "/r", ":", r, &file, &recipe).canFind("names no sub-package"));
    assert(packageRequestOf("/r", "sparkles", subs, "/r", "../elsewhere", r, &file, &recipe).canFind("outside"));
    assert(packageRequestOf("/r", "sparkles", subs, "/r", "missing.d", r, &file, &recipe).canFind("no such file"));
    assert(packageRequestOf("/r", "sparkles", subs, "/r/docs", "", r, &file, &recipe).canFind("name a package"));
}

/**
`--compiler` as the value `$DC` takes (`ldc2` or `dmd`), or null when the
build graph cannot build with it: its compilers are the toolchain table's,
so a path or another compiler would be one it does not use.
*/
string graphCompiler(string compiler) @safe pure nothrow @nogc
{
    switch (compiler)
    {
    case "ldc2", "ldc", "ldmd2": return "ldc2";
    case "dmd": return "dmd";
    default: return null;
    }
}

@("commands.package_.graphCompiler")
@safe pure nothrow @nogc unittest
{
    assert(graphCompiler("ldc2") == "ldc2" && graphCompiler("dmd") == "dmd");
    assert(graphCompiler("gdc") is null && graphCompiler("/opt/ldc/bin/ldc2") is null);
}

/**
The build type a package command builds under: `-b`'s, else dub's default,
`$DFLAGS` when that variable is set and `debug` otherwise.
*/
string defaultBuildType(string requested, string dflags) @safe pure nothrow @nogc
    => requested.length ? requested : dflags !is null ? "$DFLAGS" : "debug";

@("commands.package_.defaultBuildType")
@safe pure nothrow @nogc unittest
{
    assert(defaultBuildType("checked", "-O") == "checked");
    assert(defaultBuildType(null, null) == "debug");
    assert(defaultBuildType(null, "-O") == "$DFLAGS" && defaultBuildType(null, "") == "$DFLAGS");
}

/// A program's exit status as a shell reports it: a signal's as 128 plus it.
int exitStatusOf(int waited) @safe pure nothrow @nogc => waited < 0 ? 128 - waited : waited;

@("commands.package_.exitStatusOf")
@safe pure nothrow @nogc unittest
{
    assert(exitStatusOf(0) == 0 && exitStatusOf(3) == 3);
    assert(exitStatusOf(-15) == 143, "SIGTERM");
}

/**
Where `ci build` puts an artifact: dub's target path, or null to leave it in
the run directory (a single-file package whose recipe names no `targetPath`,
which dub would put beside the file).
*/
string materializedPath(const PackageRequest request, string targetPath, string file) @safe pure
{
    if (request.singleFile.length && targetPath == request.singleFile.dirName)
        return null;
    return buildPath(targetPath, file);
}

@("commands.package_.materializedPath")
@safe pure unittest
{
    const pkg = PackageRequest(subPackage: "hue");
    assert(materializedPath(pkg, "/r/apps/hue/build", "hue") == "/r/apps/hue/build/hue");
    const single = PackageRequest(singleFile: "/r/apps/ci/tools/probe.d");
    assert(materializedPath(single, "/r/apps/ci/tools/build", "probe") == "/r/apps/ci/tools/build/probe");
    assert(materializedPath(single, "/r/apps/ci/tools", "probe") is null, "beside the file: left in the run");
}

/// `ci build` and `ci run`.
RunExpected!void runPackageCommand(in PackageInvocation inv)
{
    import cache_home : sparklesCache;
    import commands.files : detectRepoRoot;
    import dub_deps : declaredSubPackageDirectories, repositoryRoot;
    import graph_driver : GraphRun, runGraph, RunOptions;
    import sparkles.base.logger : info, trace;
    import sparkles.build_graph.execute : RunLayout, RunReporting;
    import sparkles.build_primitives.task.model : taskId;
    import sparkles.ci_provider : CiLog, systemEnvironment;
    import std.datetime.systime : Clock;
    import std.file : exists, getcwd, isDir, isFile;
    import std.process : thisProcessID;
    import std.string : split;

    const verb = inv.run ? "ci run" : "ci build";
    // `ci run`'s program sees `$DC` as its caller set it, whatever `--compiler` chose.
    const callersDC = environment.get("DC");
    void restoreDC()
    {
        if (callersDC is null)
            environment.remove("DC");
        else
            environment["DC"] = callersDC;
    }
    scope (exit)
        restoreDC();
    // `$DC` chooses as `--compiler` does, and a compiler the graph does not
    // build with is refused, not replaced by the table's.
    if (!inv.compiler.length && callersDC.length && graphCompiler(callersDC.baseName) is null)
        return failRun(text(verb, ": $DC=", callersDC, ": the build graph builds with the toolchain table's ldc2 or ",
            "dmd ($SPARKLES_TOOLCHAINS), not another compiler"), 2);
    if (inv.compiler.length)
    {
        const dc = graphCompiler(inv.compiler);
        if (dc is null)
            return failRun(text(verb, " --compiler=", inv.compiler, ": the build graph builds with the toolchain ",
                "table's ldc2 or dmd ($SPARKLES_TOOLCHAINS), not another compiler"), 2);
        environment["DC"] = dc;
    }
    const root = detectRepoRoot();
    if (root is null)
        return failRun("Could not detect repository root", 2);
    const named = repositoryRoot(root);
    const rootName = named is null ? "sparkles" : named.name;
    PackageRequest request;
    bool fileAt(string p) @safe => (() @trusted => exists(p) && isFile(p))();
    bool recipeAt(string p) @safe => (() @trusted => exists(p) && isDir(p)
        && (exists(buildPath(p, "dub.sdl")) || exists(buildPath(p, "dub.json"))))();
    if (const why = packageRequestOf(root, rootName, declaredSubPackageDirectories(root), getcwd, inv.operand,
            request, &fileAt, &recipeAt))
        return failRun(text(verb, ": ", why), 2);
    // `-c unittest` is the test runner's configuration, which dub builds as
    // `dub test` does.
    if (inv.configuration == "unittest")
        return failRun(text(verb, ": -c unittest builds the test runner, as dub test does: use ci test"), 2);
    request.configuration = inv.configuration;
    // dub's default build type is `$DFLAGS` when the variable is set, else `debug`.
    request.buildType = defaultBuildType(inv.buildType, environment.get("DFLAGS"));

    const cache = sparklesCache();
    const into = buildPath(cache, "runs", text(inv.run ? "ci-run-" : "ci-build-", Clock.currTime.toUnixTime, "-",
        thisProcessID));
    const isDryRun = inv.dryRun != DryRunMode.off;
    auto reporting = RunReporting(timings: true, dryRun: inv.dryRun == DryRunMode.plan,
        ci: CiLog.detect(&systemEnvironment));
    if (inv.output != TestOutput.plain && !isDryRun)
    {
        import console : consoleColour;
        import sparkles.base.term_caps : isTerminal, StdStream, terminalSize;
        import sparkles.build_primitives.task.graph : TaskGraph;
        import sparkles.build_primitives.task.live_view : Transcript;
        import sparkles.ci_provider : CiProvider;
        import task.reporter_live : LiveOptions, liveViewWanted, stdoutLiveView;
        import task.reporter_status : StatusOptions, StatusTranscript;

        const ci = reporting.ci;
        const colour = consoleColour();
        const name = request.subPackage.length ? request.subPackage : (request.singleFile.length
            ? request.singleFile : request.directory).baseName;
        reporting.transcript = (const(TaskGraph)* graph) => cast(Transcript) new StatusTranscript(graph,
            StatusOptions(verb: "Building", packages: [name], ci: ci, colour: colour,
            width: terminalSize(StdStream.stderr).width));
        // The live view draws on standard output, which a program `ci run`
        // runs owns.
        if (!inv.run && inv.output != TestOutput.lines && liveViewWanted(inv.output == TestOutput.live, false,
                isTerminal() && isTerminal(StdStream.stderr), ci.provider != CiProvider.none))
            reporting.live = stdoutLiveView(LiveOptions());
    }
    trace(i"$(verb): planning $(request.toString) on the build graph; run directory $(into)");
    // The plain transcript goes to standard output for `ci build`, and to
    // standard error for `ci run`, whose standard output is its program's.
    auto o = RunOptions(into: into, cache: cache, requests: [request], jobs: inv.jobs,
        failFast: inv.dryRun != DryRunMode.explain,
        echo: (inv.output == TestOutput.plain && !inv.run)
            || (inv.dryRun == DryRunMode.plan && inv.output == TestOutput.plain),
        explain: inv.dryRun == DryRunMode.explain,
        reporting: reporting, reusePlan: true);
    auto g = runGraph(root, null, o);
    if (inv.dryRun == DryRunMode.explain)
    {
        import std.algorithm.searching : findSplit, startsWith;
        import std.stdio : writeln;

        if (g.error.length)
            return failRun(text(verb, ": ", g.error), 2);
        if (g.exitCode != 0 && g.stats.explained.length == 0)
            return failRun(text(verb, ": explain failed with exit status ", g.exitCode), g.exitCode);
        import commands.test_ : unneededUnvisited;

        size_t hits, misses;
        bool[string] seenId;
        bool[string] reusedOk;
        foreach (line; g.stats.explained)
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
        const unneeded = unneededUnvisited(g.plan.graph.edges, seenId, reusedOk);
        size_t blocked;
        foreach (ref act; g.plan.graph.actions)
        {
            const tid = act.id.text;
            if (tid !in seenId && tid !in unneeded)
                ++blocked;
        }
        const total = g.plan.graph.actions.length;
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
        if (inv.run && g.plan.artifacts.length)
        {
            const art = g.plan.artifacts[0];
            writeln("would run: ", art.file, inv.arguments.length ? " " ~ inv.arguments.join(" ") : "");
        }
        return ranOk();
    }
    if (inv.dryRun == DryRunMode.plan)
    {
        import std.algorithm.searching : findSplit, startsWith;
        import std.stdio : writeln;

        if (g.error.length)
            return failRun(text(verb, ": ", g.error), 2);
        if (inv.output != TestOutput.plain)
        {
            import commands.graph : actionGraphToModel, formatPlanTitle;
            import console : consoleColour;
            import graph_model : CacheStatus;
            import graph_render : renderTopologicalLayers;
            import run_resources : loadTimings, Timings;

            const timings = cache.length ? loadTimings(cache) : Timings.init;
            const CacheStatus[string] noStatus;
            const string[string] noReason;
            const model = actionGraphToModel(formatPlanTitle(inv.run ? "run" : "build", request),
                g.plan.graph, noStatus, noReason, timings);
            writeln(renderTopologicalLayers(model, consoleColour()));
        }
        if (inv.run && g.plan.artifacts.length)
        {
            const art = g.plan.artifacts[0];
            writeln("would run: ", art.file, inv.arguments.length ? " " ~ inv.arguments.join(" ") : "");
        }
        return ranOk();
    }
    if (inv.output == TestOutput.plain && inv.run)
    {
        import std.stdio : stderr;

        stderr.write(g.log);
    }
    if (g.error.length)
        return failRun(text(verb, ": ", g.error), 2);
    if (g.exitCode != 0)
        return failRun(inv.output == TestOutput.plain ? text(verb, ": the build failed") : "", 2);
    const artifact = g.plan.artifacts.length ? g.plan.artifacts[0] : typeof(g.plan.artifacts[0]).init;
    if (!artifact.task.length)
        return failRun(text(verb, ": ", request.toString, " makes no binary (its target type is none)"), 2);
    if (inv.run && !artifact.executable)
        return failRun(text(verb, ": ", artifact.file, " is a library; only an executable runs"), 2);
    auto built = RunLayout(root, into).outOf(taskId(artifact.task.split(":")).value) ~ "/" ~ artifact.file;
    // A result the store keeps only by its digest (BGS5) served the run
    // without its bytes: built again, replacing it (BGS7).
    if (!exists(built))
    {
        trace(i"$(verb): $(artifact.task) was served by its digest record; building it again");
        o.into = into ~ "-again";
        o.tasks = [artifact.task];
        o.replaceTasks = [artifact.task];
        o.reusePlan = false;
        auto again = runGraph(root, null, o);
        if (again.error.length || again.exitCode != 0)
        {
            import std.stdio : stderr;

            if (!o.echo)
                stderr.write(again.log);
            return failRun(text(verb, ": rebuilding ", artifact.task, " failed", again.error.length ? ": " ~ again.error : ""), 2);
        }
        built = RunLayout(root, o.into).outOf(taskId(artifact.task.split(":")).value) ~ "/" ~ artifact.file;
    }
    auto placed = inv.tempBuild ? null : materializedPath(request, artifact.targetPath, artifact.file);
    if (placed.length)
        if (const why = place(built, placed))
        {
            // dub runs from a temporary target when the target path is not
            // writable; `ci run` runs the run directory's.
            if (!inv.run)
                return failRun(text(verb, ": ", why), 2);
            info(i"$(verb): $(why); running $(built)");
            placed = null;
        }
    const binary = placed.length ? placed : built;
    if (!inv.run)
    {
        info(i"built $(binary)");
        return ranOk();
    }
    restoreDC();
    return runProgram(binary, inv.arguments, artifact.workingDirectory);
}

// Copies `from` to `to` through a sibling and a rename, so a program running
// from `to` keeps its file, with the executable bits of the original.
private string place(string from, string to)
{
    import std.file : copy, exists, getAttributes, mkdirRecurse, remove, rename, setAttributes, FileException;
    import std.process : thisProcessID;

    import std.random : uniform;

    // Unique to this invocation, so another's staging is never this one's.
    const staging = text(to, ".ci-", thisProcessID, "-", uniform!uint);
    try
    {
        mkdirRecurse(to.dirName);
        copy(from, staging);
        setAttributes(staging, getAttributes(from) | octal!200);
        rename(staging, to);
    }
    catch (FileException e)
    {
        try
            if (exists(staging))
                remove(staging);
        catch (FileException) {}
        return text("cannot write ", to, ": ", e.msg);
    }
    return null;
}

import std.conv : octal;

// Runs `binary` with `arguments`, its standard streams this process's, in
// `workingDirectory` (this process's when empty); its exit status is ours.
private RunExpected!void runProgram(string binary, const string[] arguments, string workingDirectory)
{
    import std.process : ProcessException, spawnProcess, wait;
    import std.stdio : stderr, stdin, stdout;

    import std.file : FileException, mkdirRecurse;

    int status;
    try
    {
        // dub makes the working directory before it runs the program.
        if (workingDirectory.length)
            mkdirRecurse(workingDirectory);
        auto pid = spawnProcess([binary] ~ arguments.dup, stdin, stdout, stderr, null,
            std.process.Config.none, workingDirectory.length ? workingDirectory : null);
        status = exitStatusOf(wait(pid));
    }
    catch (ProcessException e)
        return failRun("ci run: cannot start " ~ binary ~ ": " ~ e.msg, 2);
    catch (FileException e)
        return failRun("ci run: cannot make its working directory: " ~ e.msg, 2);
    return status == 0 ? ranOk() : failRun("", status);
}

static import std.process;
