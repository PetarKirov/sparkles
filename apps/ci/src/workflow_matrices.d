/**
The CI providers' job matrices written from `ci/pipeline.json` (ci
task-DAG M13): GitHub's `platform` job's legs, and each CircleCI job's
`parallelism`. `ci fix workflow-matrices` writes them; `ci check
workflow-matrices` fails when a workflow says otherwise.

In `.github/workflows/ci.yml`, the lines between
`# ci placements: platform` and `# ci placements: end` are the generated
`include:` list. In `.circleci/config.yml`, each line
`parallelism: N # ci placements: <job>` takes its count from the file.
*/
module workflow_matrices;

import std.algorithm.searching : canFind, countUntil, endsWith, startsWith;
import std.array : join, split;
import std.conv : text;
import std.string : indexOf, lineSplitter, strip, stripLeft;

import placements : PlatformLeg, Placements;

/// The workflow files the matrices live in, beneath the repository root.
enum githubWorkflow = ".github/workflows/ci.yml";
/// ditto
enum circleciConfig = ".circleci/config.yml";

/// The marker lines of GitHub's generated `platform` matrix.
enum platformBegin = "# ci placements: platform";
/// ditto
enum platformEnd = "# ci placements: end";
/// The marker that ends a generated CircleCI `parallelism` line.
enum circleciMarker = "# ci placements: ";

/// GitHub's `platform` matrix: `include:` and a leg per entry, at `indent`, or
/// one for each shard of an entry that is split.
string platformMatrix(const PlatformLeg[] legs, string indent) @safe pure
{
    string s = indent ~ "include:\n";
    foreach (ref l; legs)
        foreach (k; 1 .. l.shards + 1)
        {
            s ~= text(indent, "  - runner: ", l.runner, "\n", indent, "    system: ", l.system, "\n", indent,
                "    DC: ", l.compiler, "\n", indent, "    timeout: ", l.timeoutMinutes, "\n");
            // Quoted: YAML reads nothing else into `1/2`, but the value is a string.
            if (l.shards > 1)
                s ~= text(indent, "    shard: '", k, "/", l.shards, "'\n");
        }
    return s;
}

/**
`yaml` with its generated parts as `p` gives them: GitHub's `platform`
matrix between its markers, or each CircleCI `parallelism` line. `error`
says what is missing (a marker, a job `p` does not list).
*/
/// ditto; `platformCount` counts GitHub's generated blocks, `jobsSeen` names
/// the CircleCI jobs whose `parallelism` line it wrote, and `systemsSeen` the
/// systems GitHub's blocks were written for (empty for an unfiltered block).
string regenerate(string yaml, const Placements p, out string error, out size_t platformCount,
    out string[] jobsSeen, out string[] systemsSeen) @safe
{
    import std.algorithm.iteration : filter;
    import std.array : array;

    string[] lines = yaml.split("\n");
    string[] result;
    size_t platformBlocks;
    bool[string] seenJobs;
    string job; // the CircleCI job (a two-space key) the line is in
    for (size_t i; i < lines.length; ++i)
    {
        const line = lines[i];
        const trimmed = line.strip;
        if (line.startsWith("  ") && !line.startsWith("   ") && trimmed.endsWith(":") && !trimmed.startsWith("#"))
            job = trimmed[0 .. $ - 1];
        // `# ci placements: platform` writes every leg into job `platform`;
        // `# ci placements: platform <system>` writes that system's legs into
        // job `platform-<system>`.
        if (trimmed == platformBegin || trimmed.startsWith(platformBegin ~ " "))
        {
            const system = trimmed[platformBegin.length .. $].strip;
            const expectedJob = system.length ? "platform-" ~ system : "platform";
            if (job != expectedJob)
            {
                error = text("`", trimmed, "` sits in job ", job, ", not ", expectedJob);
                return yaml;
            }
            if (system.length && systemsSeen.canFind(system))
            {
                error = text("GitHub's platform matrix for ", system, " has its markers twice");
                return yaml;
            }
            ++platformBlocks;
            if (system.length)
                systemsSeen ~= system;
            result ~= line;
            const indent = line[0 .. line.length - line.stripLeft.length];
            size_t end = i + 1;
            while (end < lines.length && lines[end].strip != platformEnd)
                ++end;
            if (end == lines.length)
            {
                error = text("`", trimmed, "` has no `", platformEnd, "` after it");
                return yaml;
            }
            const legs = p.platforms.filter!(l => !system.length || l.system == system).array;
            if (!legs.length)
            {
                error = system.length ? text("ci/pipeline.json lists no platform leg for ", system)
                    : "ci/pipeline.json lists no platforms for GitHub's platform job";
                return yaml;
            }
            foreach (l; platformMatrix(legs, indent).lineSplitter)
                result ~= l;
            result ~= lines[end];
            i = end;
            continue;
        }
        const at = line.indexOf(circleciMarker);
        // A listed job states its parallelism once, on its marked line.
        if (trimmed.startsWith("parallelism:") && at < 0 && (job in p.circleciParallelism))
        {
            error = text("job ", job, " states a parallelism the placements do not write");
            return yaml;
        }
        if (trimmed.startsWith("parallelism:") && at > 0)
        {
            const named = line[at + circleciMarker.length .. $].strip;
            if (named != job)
            {
                error = text("a parallelism marker names ", named, " but sits in job ", job);
                return yaml;
            }
            if (named in seenJobs)
            {
                error = text("job ", named, " has two parallelism markers");
                return yaml;
            }
            seenJobs[named] = true;
            const nodes = named in p.circleciParallelism;
            if (nodes is null)
            {
                error = text("ci/pipeline.json gives no CircleCI parallelism for ", named);
                return yaml;
            }
            const indent = line[0 .. line.length - line.stripLeft.length];
            result ~= text(indent, "parallelism: ", *nodes, " ", circleciMarker, named);
            continue;
        }
        result ~= line;
    }
    if (platformBlocks > 1 && systemsSeen.length != platformBlocks)
        error = "GitHub's platform matrix has its markers twice";
    platformCount = platformBlocks;
    foreach (name, _; seenJobs)
        jobsSeen ~= name;
    return result.join("\n");
}

/// ditto
string regenerate(string yaml, const Placements p, out string error) @safe
{
    size_t blocks;
    string[] jobs, systems;
    return regenerate(yaml, p, error, blocks, jobs, systems);
}

@("workflow_matrices.platformMatrix.shards")
@safe pure
unittest
{
    assert(platformMatrix([PlatformLeg("x86_64-windows", "ldc2", "windows-latest", 40, 2)], "") == "include:\n"
        ~ "  - runner: windows-latest\n    system: x86_64-windows\n    DC: ldc2\n    timeout: 40\n    shard: '1/2'\n"
        ~ "  - runner: windows-latest\n    system: x86_64-windows\n    DC: ldc2\n    timeout: 40\n    shard: '2/2'\n");
}

@("workflow_matrices.regenerate.platformAndParallelism")
@safe unittest
{
    Placements p;
    p.platforms = [PlatformLeg("x86_64-linux", "ldc2", "ubuntu-latest", 75),
        PlatformLeg("x86_64-windows", "ldc2", "windows-latest", 40)];
    p.circleciParallelism = ["test-linux": 3];
    const gh = "  platform:\n      matrix:\n        # ci placements: platform\n        include:\n          - runner: old\n"
        ~ "        # ci placements: end\n    runs-on: x\n";
    string why;
    const written = regenerate(gh, p, why);
    assert(!why.length, why);
    assert(written == "  platform:\n      matrix:\n        # ci placements: platform\n        include:\n"
        ~ "          - runner: ubuntu-latest\n            system: x86_64-linux\n            DC: ldc2\n"
        ~ "            timeout: 75\n          - runner: windows-latest\n            system: x86_64-windows\n"
        ~ "            DC: ldc2\n            timeout: 40\n        # ci placements: end\n    runs-on: x\n", written);
    assert(regenerate(written, p, why) == written && !why.length, "regenerating is idempotent");
    cast(void) regenerate("  test-linux:\n    parallelism: 2 # ci placements: test-linux\n    parallelism: 5\n", p, why);
    assert(why.canFind("states a parallelism"), why);
    assert(regenerate("  test-linux:\n    parallelism: 2 # ci placements: test-linux\n", p, why)
        == "  test-linux:\n    parallelism: 3 # ci placements: test-linux\n");
    cast(void) regenerate("  other:\n    parallelism: 2 # ci placements: other\n", p, why);
    assert(why.canFind("no CircleCI parallelism for other"));
    cast(void) regenerate("  platform:\n        # ci placements: platform\n", p, why);
    assert(why.canFind("has no"));
    cast(void) regenerate("  test:\n        # ci placements: platform\n", p, why);
    assert(why.canFind("not platform"), why);

    // Per-system blocks, in jobs named after their system.
    const split = "  platform-x86_64-linux:\n      matrix:\n        # ci placements: platform x86_64-linux\n"
        ~ "        # ci placements: end\n  platform-x86_64-windows:\n      matrix:\n"
        ~ "        # ci placements: platform x86_64-windows\n        # ci placements: end\n";
    const perSystem = regenerate(split, p, why);
    assert(!why.length, why);
    assert(perSystem.canFind("platform-x86_64-linux:\n      matrix:\n        # ci placements: platform x86_64-linux\n"
        ~ "        include:\n          - runner: ubuntu-latest\n            system: x86_64-linux\n"
        ~ "            DC: ldc2\n            timeout: 75\n        # ci placements: end\n"), perSystem);
    assert(!perSystem.canFind("windows-latest\n            system: x86_64-windows\n            DC: ldc2\n"
        ~ "            timeout: 40\n        # ci placements: end\n  platform-x86_64-windows") , perSystem);
    cast(void) regenerate("  platform:\n        # ci placements: platform x86_64-linux\n        # ci placements: end\n",
        p, why);
    assert(why.canFind("not platform-x86_64-linux"), why);
}

/**
The jobs of a planned workflow whose job-level `if:` names the triggering
event (pipeline CIP12): a called workflow sees its caller's event, so such a
guard can make a run report green having built nothing. One line per job.
*/
string[] eventGuards(string yaml) @safe
{
    string[] found;
    string job;
    foreach (line; yaml.lineSplitter)
    {
        const trimmed = line.strip;
        if (line.startsWith("  ") && !line.startsWith("   ") && trimmed.endsWith(":") && !trimmed.startsWith("#"))
            job = trimmed[0 .. $ - 1];
        else if (line.startsWith("    if:") && trimmed.indexOf("github.event_name") >= 0)
            found ~= text("job ", job, " is guarded on the event: ", trimmed);
    }
    return found;
}

///
@("workflow_matrices.eventGuards.jobLevelOnly")
@safe unittest
{
    const yaml = "jobs:\n  a:\n    if: github.event_name == 'pull_request'\n  b:\n    steps:\n"
        ~ "      - if: github.event_name == 'push'\n  c:\n    if: needs.plan.outputs.any == 'true'\n";
    assert(eventGuards(yaml) == ["job a is guarded on the event: if: github.event_name == 'pull_request'"]);
}

/// The placements with a CircleCI runner that no job of `yaml`, its
/// configuration, runs: each is named outright, after `placement` or
/// `--placement`. GitHub's matrices come from the plan, which holds them all.
string[] placementsNotRun(string yaml, const Placements p) @safe
{
    import std.algorithm.iteration : splitter;

    bool[string] named;
    foreach (line; yaml.lineSplitter)
    {
        if (line.strip.startsWith("#"))
            continue;
        bool next;
        foreach (word; line.splitter)
        {
            if (next)
                named[word] = true;
            next = word == "placement:" || word == "--placement";
        }
    }
    string[] missing;
    foreach (x; p.placements)
        if ("circleci" in x.runners && x.name !in named)
            missing ~= x.name;
    return missing;
}

///
@("workflow_matrices.placementsNotRun.namesTheForgotten")
@safe unittest
{
    import placements : Placement, PlacementMode;

    Placements p;
    foreach (name; ["a", "b", "c", "a-slow"])
        p.placements ~= Placement(name, "x86_64-linux", "ldc2", PlacementMode.test, 1, 60, ["circleci": "linux"]);
    p.placements ~= Placement("d", "aarch64-linux", "ldc2", PlacementMode.test, 1, 60, ["github": "arm"]);
    const yaml = "      placement: a\n      command: ci test --placement b --shard 1/1\n      # placement: c\n";
    assert(placementsNotRun(yaml, p) == ["c", "a-slow"]);
}

/// The files `regenerate` would change beneath `root`, each with its new
/// text; `error` says why it could not tell.
string[2][] drift(string root, const Placements p, out string error)
{
    import std.file : exists, readText;
    import std.path : buildPath;

    string[2][] changed;
    import std.algorithm.sorting : sort;

    foreach (rel; [githubWorkflow, circleciConfig])
    {
        const path = buildPath(root, rel);
        if (!exists(path))
        {
            error = rel ~ " is gone";
            return null;
        }
        const before = readText(path);
        size_t blocks;
        string[] jobs, systems;
        const after = regenerate(before, p, error, blocks, jobs, systems);
        // Every generated part is where it belongs, once: a marker lost or
        // misspelt is drift, not a pass. Per-system blocks must cover every leg.
        if (!error.length && rel == githubWorkflow)
        {
            const guards = eventGuards(before);
            if (guards.length)
                error = guards.join("; ");
            else if (blocks == 0)
                error = "the platform matrix's markers are missing";
            else if (systems.length)
                foreach (l; p.platforms)
                    if (!systems.canFind(l.system))
                        error = text("no `", platformBegin, " ", l.system, "` block for the ", l.system, " leg");
        }
        if (!error.length && rel == circleciConfig)
        {
            foreach (job; p.circleciParallelism.keys.sort)
                if (!jobs.canFind(job))
                    error = text("job ", job, " has no `parallelism: N # ci placements: ", job, "` line");
            const missing = placementsNotRun(before, p);
            if (missing.length)
                error = text("no job runs ", missing.join(", "));
        }
        if (error.length)
        {
            error = rel ~ ": " ~ error;
            return null;
        }
        if (after != before)
            changed ~= [rel, after];
    }
    return changed;
}

import sparkles.core_cli.args : failRun, ranOk, RunExpected;

/// `ci check workflow-matrices`: fails naming each workflow whose generated
/// matrix differs from `ci/pipeline.json`.
RunExpected!void runCheckWorkflowMatrices()
{
    import commands.files : detectRepoRoot;
    import placements_run : loadPlacements;
    import sparkles.base.logger : error, info;

    const root = detectRepoRoot();
    if (root is null)
        return failRun("ci check workflow-matrices: not inside the repository");
    auto loaded = loadPlacements(root);
    if (loaded.hasError)
        return failRun(loaded.error);
    string why;
    const changed = drift(root, loaded.value, why);
    if (why.length)
        return failRun(why);
    foreach (c; changed)
    {
        const file = c[0];
        error(i"$(file): its matrix is not the one ci/pipeline.json gives; run `ci fix workflow-matrices`");
    }
    if (changed.length)
        return failRun(text(changed.length, " workflow(s) drifted from ci/pipeline.json"));
    info(i"{green ✓} The workflows' matrices are ci/pipeline.json's.");
    return ranOk();
}

/// `ci fix workflow-matrices`: writes each drifted workflow's matrices from
/// `ci/pipeline.json`, whole (§5.6); nothing under `dryRun`.
RunExpected!void runFixWorkflowMatrices(bool dryRun)
{
    import commands.check : writeAtomically;
    import commands.files : detectRepoRoot;
    import placements_run : loadPlacements;
    import sparkles.base.logger : info;
    import std.path : buildPath;

    const root = detectRepoRoot();
    if (root is null)
        return failRun("ci fix workflow-matrices: not inside the repository");
    auto loaded = loadPlacements(root);
    if (loaded.hasError)
        return failRun(loaded.error);
    string why;
    const changed = drift(root, loaded.value, why);
    if (why.length)
        return failRun(why);
    foreach (c; changed)
    {
        const file = c[0];
        if (dryRun)
            info(i"would write $(file)");
        else
        {
            writeAtomically(buildPath(root, file), c[1]);
            info(i"wrote $(file)");
        }
    }
    if (!changed.length)
        info(i"{green ✓} The workflows' matrices are already ci/pipeline.json's.");
    return ranOk();
}

/// The repository's workflows are ci/pipeline.json's: a matrix edited by
/// hand, or a placements edit not written out, fails `ci test` too.
@("workflow_matrices.repository.noDrift")
@system unittest
{
    import commands.files : detectRepoRoot;
    import placements_run : loadPlacements;

    import sparkles.test_runner.skip : skipTest;

    const root = detectRepoRoot();
    if (root is null)
        skipTest("no git worktree to read the workflows from");
    auto loaded = loadPlacements(root);
    assert(loaded.hasValue, loaded.error);
    string why;
    const changed = drift(root, loaded.value, why);
    assert(!why.length, why);
    assert(!changed.length, text(changed.length ? changed[0][0] : "", " drifted: run `ci fix workflow-matrices`"));
}

@("workflow_matrices.regenerate.misplacedMarkers")
@safe unittest
{
    Placements p;
    p.circleciParallelism = ["test-linux": 2, "test-macos": 2];
    string why;
    cast(void) regenerate("jobs:\n  test-macos:\n    parallelism: 2 # ci placements: test-linux\n", p, why);
    assert(why.canFind("sits in job test-macos"), why);
    size_t blocks;
    string[] jobs, systems;
    cast(void) regenerate("jobs:\n  test-linux:\n    parallelism: 2 # ci placements: test-linux\n", p, why, blocks,
        jobs, systems);
    assert(!why.length && jobs == ["test-linux"] && blocks == 0, "test-macos is not seen, which drift reports");
}
