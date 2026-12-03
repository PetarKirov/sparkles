/**
`ci graph [deps|plan]`: inspect package dependency closures and lowered build
action DAGs without executing any build action or writing to disk.
*/
module commands.graph;

import core.time : msecs;
import std.algorithm.searching : canFind, endsWith, findSplit, startsWith;
import std.array : array, split;
import std.conv : text;
import std.file : exists, isFile;
import std.path : baseName, buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.string : replace, strip;

import cache_home : sparklesCache;
import commands.files : detectRepoRoot;
import commands.package_ : defaultBuildType, graphCompiler, packageRequestOf;
import console : consoleColour;
import dub_deps : declaredSubPackageDirectories;
import graph_driver : compilerName, driverEnvironment, PackageRequest, platformOf, runGraph, RunOptions;
import graph_model : CacheStatus, GraphModel, GraphNode, GraphNodeKind;
import graph_render : GraphFormat, renderCriticalPath, renderDeduplicatedTree, renderDot,
    renderJson, renderMermaid, renderTopologicalLayers;
import graph_tui : runGraphTui;
import run_resources : loadTimings, Timings;
import sparkles.build_graph.actions : Action, ActionGraph, ActionKind;
import sparkles.build_primitives.dub_manifest : readDubManifest;
import sparkles.build_primitives.resolve.configure : resolve, Resolution, ResolveRequest;
import sparkles.build_primitives.resolve.registry : nixRegistrySources, readDubLocks;
import sparkles.build_primitives.resolve.tree : rootedTree;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;

/// Which lifecycle `ci graph plan` plans for.
enum PlanFor : ubyte
{
    build,
    test,
    run,
}

/// Shared options for `ci graph deps` and `ci graph plan`.
struct GraphQueryOptions
{
    string target;          /// `:<name>`, `sparkles:<name>`, path, `.d`, or empty (workspace/all)
    string configuration;   /// `-c`
    string buildType;       /// `-b`
    string compiler;        /// `--compiler`
    string why;             /// `--why <pkg>`: keep only paths from roots to matching nodes
    bool reverse;           /// `--reverse` / `--dependents`: invert edges
    bool duplicates;        /// `--duplicates`: keep only paths to packages with >1 config/variant
    bool onlyMisses;        /// `--only-misses`: keep only cache misses and their ancestors (`plan`)
    size_t depth;           /// `--depth N`: max tree depth (`0` = unlimited)
    GraphFormat format;     /// `--format=<auto|tree|layers|critical|dot|mermaid|json|tui>`
    PlanFor planFor;        /// `--for=<build|test|run>` (`plan` only)
}

/// Entry point for `ci graph deps`.
RunExpected!void runGraphDepsCommand(in GraphQueryOptions opt)
{
    const root = detectRepoRoot();
    if (!root.length)
        return failRun("ci graph deps: not inside the sparkles repository", 2);

    string err;
    auto model = buildDepsModel(root, opt, err);
    if (err.length)
        return failRun("ci graph deps: " ~ err, 2);

    return presentGraph(model, opt, isPlan: false);
}

/// Entry point for `ci graph plan`.
RunExpected!void runGraphPlanCommand(in GraphQueryOptions opt)
{
    const root = detectRepoRoot();
    if (!root.length)
        return failRun("ci graph plan: not inside the sparkles repository", 2);

    string err;
    auto model = buildPlanModel(root, opt, err);
    if (err.length)
        return failRun("ci graph plan: " ~ err, 2);

    return presentGraph(model, opt, isPlan: true);
}

/// Resolves package dependencies via `sparkles.build_primitives.resolve` (zero builds, zero writes).
GraphModel buildDepsModel(string root, in GraphQueryOptions opt, out string error)
{
    const d = driverEnvironment();
    if (d.sources is null)
    {
        error = "SPARKLES_DUB_SOURCES is not set; run in the dev shell";
        return GraphModel.init;
    }

    auto tree = rootedTree([root, d.sources]);
    tree.noteEnvironment("SPARKLES_DUB_SOURCES", d.sources, true);
    const locked = readDubLocks([root.buildPath("nix", "dub-lock.json"), root.buildPath("nix", "ci-dub-lock.json")], tree);
    if (locked.hasError)
    {
        error = locked.error;
        return GraphModel.init;
    }
    const registry = nixRegistrySources(locked.value, d.sources, tree);
    if (registry.hasError)
    {
        error = registry.error;
        return GraphModel.init;
    }

    const dc = opt.compiler.length ? opt.compiler : compilerName;
    auto plat = platformOf(dc).dup;
    const btype = defaultBuildType(opt.buildType, environment.get("DFLAGS"));

    Resolution[] resolutions;
    string title;

    if (opt.target.length)
    {
        const rootManifest = readDubManifest(buildPath(root, "dub.sdl"));
        if (rootManifest.hasError)
        {
            error = text(rootManifest.error);
            return GraphModel.init;
        }
        const subs = declaredSubPackageDirectories(root);
        import std.file : getcwd;

        PackageRequest req;
        if (const why = packageRequestOf(root, rootManifest.value.name, subs, getcwd(), opt.target, req,
            (string p) @safe => exists(p) && isFile(p),
            (string p) @safe => exists(buildPath(p, "dub.sdl")) || exists(buildPath(p, "dub.json"))))
        {
            error = why;
            return GraphModel.init;
        }

        auto rr = ResolveRequest(
            directory: req.directory.length ? req.directory : root,
            subPackage: req.subPackage,
            configuration: opt.configuration,
            buildType: btype,
            platform: plat,
            environment: environment.toAA,
            singleFile: req.singleFile,
        );
        foreach (k, v; registry.value)
            rr.registry[k] = v;
        auto r = resolve(rr, tree);
        if (r.hasError)
        {
            error = r.error.message;
            return GraphModel.init;
        }
        resolutions ~= r.value;
        title = text("deps ", opt.target, opt.configuration.length ? " -c " ~ opt.configuration : "");
    }
    else
    {
        // Whole workspace: resolve every declared sub-package.
        const subs = declaredSubPackageDirectories(root);
        auto env = environment.toAA;
        string[] failedPkgs;
        foreach (sub; subs)
        {
            const shortName = sub.baseName;
            auto rr = ResolveRequest(
                directory: root,
                subPackage: shortName,
                configuration: opt.configuration,
                buildType: btype,
                platform: plat,
                environment: env,
            );
            foreach (k, v; registry.value)
                rr.registry[k] = v;
            auto r = resolve(rr, tree);
            if (!r.hasError)
                resolutions ~= r.value;
            else
                failedPkgs ~= shortName ~ ": " ~ r.error.message;
        }
        if (resolutions.length == 0 && failedPkgs.length)
        {
            error = "workspace resolution failed: " ~ failedPkgs[0];
            return GraphModel.init;
        }
        if (failedPkgs.length)
        {
            import std.stdio : stderr;
            stderr.writefln("note: skipped %s package(s) during workspace deps resolution:", failedPkgs.length);
            foreach (f; failedPkgs)
                stderr.writefln("  - %s", f);
        }
        title = text("deps workspace (", resolutions.length, " packages",
            failedPkgs.length ? text(", ", failedPkgs.length, " skipped") : "", ")");
    }

    GraphModel model;
    model.title = title;

    foreach (ref res; resolutions)
    {
        // First pass: add all targets and folded source libraries in this resolution.
        size_t[string] localByPkg;
        foreach (ti, ref tgt; res.targets)
        {
            const shortPkg = shortPackageName(tgt.package_);
            const cfg = tgt.configuration.length ? tgt.configuration : "library";
            const id = tgt.package_ ~ " [" ~ cfg ~ "]";
            const rootPrefix = root.endsWith("/") ? root : root ~ "/";
            const ext = tgt.directory != root && !tgt.directory.startsWith(rootPrefix);
            const lbl = shortPkg ~ (cfg != "library" && cfg != "application" ? " [" ~ cfg ~ "]" : "");
            const idx = model.addNode(GraphNode(
                id: id,
                label: lbl,
                pkgName: shortPkg,
                config: cfg,
                kind: GraphNodeKind.pkg,
                external: ext,
            ));
            localByPkg[tgt.package_] = idx;
            if (ti == 0)
                model.addRoot(idx);
            // Folded source-library packages (`tgt.packages[1 .. $]`) are merged into `tgt`.
            if (tgt.packages.length > 1)
            {
                foreach (folded; tgt.packages[1 .. $])
                {
                    if (folded == tgt.package_)
                        continue;
                    const fShort = shortPackageName(folded);
                    const fId = folded ~ " [sourceLibrary]";
                    const fIdx = model.addNode(GraphNode(
                        id: fId,
                        label: fShort ~ " [sourceLibrary]",
                        pkgName: fShort,
                        config: "sourceLibrary",
                        kind: GraphNodeKind.pkg,
                        external: !folded.startsWith("sparkles"),
                    ));
                    localByPkg[folded] = fIdx;
                    model.addEdge(idx, fIdx);
                }
            }
        }
        // Second pass: wire direct dependency edges.
        foreach (ref tgt; res.targets)
        {
            const fromIdx = localByPkg[tgt.package_];
            foreach (depPkg; tgt.dependencies)
            {
                if (auto toPtr = depPkg in localByPkg)
                    model.addEdge(fromIdx, *toPtr);
            }
        }
    }

    if (model.roots.length == 0)
        model.inferRoots();
    return model;
}

/// Plans the lowered build `ActionGraph` read-only with cache verdicts and historical timings.
GraphModel buildPlanModel(string root, in GraphQueryOptions opt, out string error)
{
    import std.datetime.systime : Clock;
    import std.process : thisProcessID;

    const cache = sparklesCache();
    const into = buildPath(cache, "runs", text("ci-graph-", Clock.currTime.toUnixTime, "-", thisProcessID));

    // Honour `--compiler` by temporarily setting `$DC`, matching `ci build`/`ci test`.
    const prevDC = environment.get("DC");
    scope (exit)
    {
        if (opt.compiler.length)
        {
            if (prevDC.length)
                environment["DC"] = prevDC;
            else
                environment.remove("DC");
        }
    }
    if (opt.compiler.length)
    {
        const dc = graphCompiler(opt.compiler);
        if (dc is null)
        {
            error = text("graph plan --compiler=", opt.compiler,
                ": the build graph builds with ldc2 or dmd, not another compiler");
            return GraphModel.init;
        }
        environment["DC"] = dc;
    }

    RunOptions ro;
    ro.into = into;
    ro.cache = cache;
    ro.explain = true;
    ro.reusePlan = true;

    string title;
    if (opt.planFor == PlanFor.test)
    {
        ro.runnerCore = true;
        ro.coverage = opt.buildType.length == 0;
        ro.testConfiguration = opt.configuration;
        ro.testBuildType = opt.buildType;
        if (opt.target.length)
        {
            const rootManifest = readDubManifest(buildPath(root, "dub.sdl"));
            if (rootManifest.hasError)
            {
                error = text(rootManifest.error);
                return GraphModel.init;
            }
            const subs = declaredSubPackageDirectories(root);
            import std.file : getcwd;

            PackageRequest req;
            if (const why = packageRequestOf(root, rootManifest.value.name, subs, getcwd(), opt.target, req,
                (string p) @safe => exists(p) && isFile(p),
                (string p) @safe => exists(buildPath(p, "dub.sdl")) || exists(buildPath(p, "dub.json"))))
            {
                error = why;
                return GraphModel.init;
            }
            if (req.singleFile)
            {
                error = "graph plan --for=test does not support single-file .d targets; use --for=build or --for=run";
                return GraphModel.init;
            }
            const pkg = req.subPackage.length ? req.subPackage : shortPackageName(opt.target);
            ro.packages = [pkg];
            title = text("plan test :", pkg);
        }
        else
        {
            title = "plan test (workspace)";
        }
    }
    else
    {
        const rootManifest = readDubManifest(buildPath(root, "dub.sdl"));
        if (rootManifest.hasError)
        {
            error = text(rootManifest.error);
            return GraphModel.init;
        }
        const subs = declaredSubPackageDirectories(root);
        import std.file : getcwd;

        PackageRequest req;
        if (const why = packageRequestOf(root, rootManifest.value.name, subs, getcwd(), opt.target, req,
            (string p) @safe => exists(p) && isFile(p),
            (string p) @safe => exists(buildPath(p, "dub.sdl")) || exists(buildPath(p, "dub.json"))))
        {
            error = why;
            return GraphModel.init;
        }
        req.configuration = opt.configuration;
        req.buildType = defaultBuildType(opt.buildType, environment.get("DFLAGS"));
        ro.requests = [req];
        title = formatPlanTitle(opt.planFor == PlanFor.run ? "run" : "build", req);
    }

    auto g = runGraph(root, null, ro);
    if (g.error.length)
    {
        error = g.error;
        return GraphModel.init;
    }
    if (g.exitCode != 0 && g.stats.explained.length == 0)
    {
        error = text("graph plan failed with exit status ", g.exitCode);
        return GraphModel.init;
    }

    // Parse read-only store verdicts from `g.stats.explained`.
    CacheStatus[string] statusById;
    string[string] reasonById;
    foreach (line; g.stats.explained)
    {
        // Format: "<taskId>: <verdict>"
        const sp = line.findSplit(": ");
        if (!sp[1].length)
            continue;
        const tid = sp[0].strip;
        const verdict = sp[2].strip;
        const isHit = (verdict.startsWith("hit") && !verdict.canFind("a failure with status"))
            || verdict.startsWith("served from its digest record");
        statusById[tid] = isHit ? CacheStatus.cached : CacheStatus.miss;
        reasonById[tid] = verdict;
    }

    const timings = cache.length ? loadTimings(cache) : Timings.init;
    return actionGraphToModel(title, g.plan.graph, statusById, reasonById, timings);
}

/// Converts a lowered `ActionGraph` + cache verdicts + timings into a `GraphModel`.
GraphModel actionGraphToModel(string title, const ref ActionGraph ag,
    const CacheStatus[string] statusById, const string[string] reasonById, const ref Timings timings) @safe
{
    GraphModel model;
    model.title = title;

    foreach (ref act; ag.actions)
    {
        const tid = act.id.text;
        const parts = tid.split(":");
        const rawPkg = parts.length > 1 ? parts[1].replace("sparkles.", "") : tid;
        const role = parts.length > 2 ? parts[2] : "";
        // Action ID layout is `kind:package:role:vendor:hash[:leg]`, so the
        // variant hash is at index 4 (or index 3 when no role/vendor segment).
        const variantHash = parts.length >= 5 ? parts[4] : (parts.length == 4 ? parts[3] : "");
        const cfg = variantHash.length
            ? (role.length ? text(role, ":", variantHash) : variantHash)
            : role;
        const kindLabel = actionKindLabel(act.kind);
        const lbl = role.length ? text(kindLabel, " ", rawPkg, " [", role, "]") : text(kindLabel, " ", rawPkg);

        CacheStatus st = CacheStatus.unknown;
        string reason;
        if (auto p = tid in statusById)
            st = *p;
        if (auto r = tid in reasonById)
            reason = *r;

        long durMs = -1;
        if (auto rec = tid in timings.times)
            durMs = rec.wall.total!"msecs";

        model.addNode(GraphNode(
            id: tid,
            label: lbl,
            pkgName: rawPkg,
            config: cfg,
            kind: toGraphNodeKind(act.kind),
            cacheStatus: st,
            cacheReason: reason,
            durationMs: durMs,
        ));
    }

    // In ActionGraph, `dependent` waits on `prerequisite`.
    // In GraphModel, `deps` points from dependent -> prerequisite.
    foreach (ref e; ag.edges)
    {
        const preId = e.prerequisite.text;
        const depId = e.dependent.text;
        if (auto prePtr = preId in model.idToIndex)
            if (auto depPtr = depId in model.idToIndex)
                model.addEdge(*depPtr, *prePtr);
    }

    model.inferRoots();
    return model;
}

private RunExpected!void presentGraph(GraphModel model, in GraphQueryOptions opt, bool isPlan)
{
    if (opt.onlyMisses)
        model = model.filterOnlyMisses();
    if (opt.duplicates)
        model = model.filterDuplicates();
    if (opt.why.length)
        model = model.filterWhy(opt.why);
    if (opt.reverse)
        model = model.inverted();

    GraphFormat fmt = opt.format;
    if (fmt == GraphFormat.auto_)
        fmt = (isPlan && !opt.why.length) ? GraphFormat.layers : GraphFormat.tree;

    const colour = consoleColour();
    const maxDepth = opt.depth ? opt.depth : size_t.max;

    final switch (fmt)
    {
        case GraphFormat.auto_:
        case GraphFormat.tree:
            writeln(renderDeduplicatedTree(model, maxDepth, colour));
            return ranOk();
        case GraphFormat.layers:
            writeln(renderTopologicalLayers(model, colour));
            return ranOk();
        case GraphFormat.critical:
            writeln(renderCriticalPath(model, colour));
            return ranOk();
        case GraphFormat.dot:
            writeln(renderDot(model));
            return ranOk();
        case GraphFormat.mermaid:
            writeln(renderMermaid(model));
            return ranOk();
        case GraphFormat.json:
            writeln(renderJson(model));
            return ranOk();
        case GraphFormat.tui:
            const ok = () @trusted { return runGraphTui(model); }();
            if (!ok)
                return failRun("ci graph --format=tui requires an interactive terminal (TTY)", 2);
            return ranOk();
    }
}

private string shortPackageName(string name) @safe pure nothrow
{
    if (name.startsWith("sparkles:"))
        return name["sparkles:".length .. $];
    if (name.startsWith(":"))
        return name[1 .. $];
    return name;
}

/// Human-readable title for `ci graph plan`, avoiding `PackageRequest.toString`'s `|` cache key.
string formatPlanTitle(string verb, in PackageRequest req) @safe pure
{
    const target = req.subPackage.length ? ":" ~ req.subPackage
        : (req.singleFile.length ? req.singleFile.baseName : req.directory.baseName);
    const cfg = req.configuration.length ? " -c " ~ req.configuration : "";
    const bt = req.buildType.length ? " (" ~ req.buildType ~ ")" : "";
    return text("plan ", verb, " ", target, cfg, bt);
}

@("commands.graph.formatPlanTitle")
@safe pure unittest
{
    assert(formatPlanTitle("build", PackageRequest(subPackage: "hue", buildType: "debug"))
        == "plan build :hue (debug)");
    assert(formatPlanTitle("build", PackageRequest(subPackage: "hue", configuration: "raylib", buildType: "checked"))
        == "plan build :hue -c raylib (checked)");
    assert(formatPlanTitle("run", PackageRequest(singleFile: "/r/apps/ci/tools/plan-graph.d", buildType: "debug"))
        == "plan run plan-graph.d (debug)");
}

private string actionKindLabel(ActionKind k) @safe pure nothrow @nogc
{
    final switch (k)
    {
        case ActionKind.compile: return "compile";
        case ActionKind.archive: return "archive";
        case ActionKind.link: return "link";
        case ActionKind.generate: return "generate";
        case ActionKind.test: return "test";
    }
}

private GraphNodeKind toGraphNodeKind(ActionKind k) @safe pure nothrow @nogc
{
    final switch (k)
    {
        case ActionKind.compile: return GraphNodeKind.compile;
        case ActionKind.archive: return GraphNodeKind.archive;
        case ActionKind.link: return GraphNodeKind.link;
        case ActionKind.generate: return GraphNodeKind.generate;
        case ActionKind.test: return GraphNodeKind.test;
    }
}
