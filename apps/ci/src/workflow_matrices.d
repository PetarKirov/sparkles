/**
The CI providers' job matrices written from `ci/placements.json` (ci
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

/// GitHub's `platform` matrix: `include:` and a leg per entry, at `indent`.
string platformMatrix(const PlatformLeg[] legs, string indent) @safe pure
{
    string s = indent ~ "include:\n";
    foreach (ref l; legs)
        s ~= text(indent, "  - runner: ", l.runner, "\n", indent, "    system: ", l.system, "\n", indent,
            "    DC: ", l.compiler, "\n", indent, "    timeout: ", l.timeoutMinutes, "\n");
    return s;
}

/**
`yaml` with its generated parts as `p` gives them: GitHub's `platform`
matrix between its markers, or each CircleCI `parallelism` line. `error`
says what is missing (a marker, a job `p` does not list).
*/
/// ditto; `platformCount` counts GitHub's generated blocks, `jobsSeen` names
/// the CircleCI jobs whose `parallelism` line it wrote.
string regenerate(string yaml, const Placements p, out string error, out size_t platformCount,
    out string[] jobsSeen) @safe
{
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
        if (trimmed == platformBegin)
        {
            if (job != "platform")
            {
                error = text("`", platformBegin, "` sits in job ", job, ", not platform");
                return yaml;
            }
            ++platformBlocks;
            result ~= line;
            const indent = line[0 .. line.length - line.stripLeft.length];
            size_t end = i + 1;
            while (end < lines.length && lines[end].strip != platformEnd)
                ++end;
            if (end == lines.length)
            {
                error = text("`", platformBegin, "` has no `", platformEnd, "` after it");
                return yaml;
            }
            if (!p.platforms.length)
            {
                error = "ci/placements.json lists no platforms for GitHub's platform job";
                return yaml;
            }
            foreach (l; platformMatrix(p.platforms, indent).lineSplitter)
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
                error = text("ci/placements.json gives no CircleCI parallelism for ", named);
                return yaml;
            }
            const indent = line[0 .. line.length - line.stripLeft.length];
            result ~= text(indent, "parallelism: ", *nodes, " ", circleciMarker, named);
            continue;
        }
        result ~= line;
    }
    if (platformBlocks > 1)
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
    string[] jobs;
    return regenerate(yaml, p, error, blocks, jobs);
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
        string[] jobs;
        const after = regenerate(before, p, error, blocks, jobs);
        // Every generated part is where it belongs, once: a marker lost or
        // misspelt is drift, not a pass.
        if (!error.length && rel == githubWorkflow && blocks != 1)
            error = "the platform matrix's markers are missing";
        if (!error.length && rel == circleciConfig)
            foreach (job; p.circleciParallelism.keys.sort)
                if (!jobs.canFind(job))
                    error = text("job ", job, " has no `parallelism: N # ci placements: ", job, "` line");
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
/// matrix differs from `ci/placements.json`.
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
        error(i"$(file): its matrix is not the one ci/placements.json gives; run `ci fix workflow-matrices`");
    }
    if (changed.length)
        return failRun(text(changed.length, " workflow(s) drifted from ci/placements.json"));
    info(i"{green ✓} The workflows' matrices are ci/placements.json's.");
    return ranOk();
}

/// `ci fix workflow-matrices`: writes each drifted workflow's matrices from
/// `ci/placements.json`, whole (§5.6); nothing under `dryRun`.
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
        info(i"{green ✓} The workflows' matrices are already ci/placements.json's.");
    return ranOk();
}

/// The repository's workflows are ci/placements.json's: a matrix edited by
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
    string[] jobs;
    cast(void) regenerate("jobs:\n  test-linux:\n    parallelism: 2 # ci placements: test-linux\n", p, why, blocks,
        jobs);
    assert(!why.length && jobs == ["test-linux"] && blocks == 0, "test-macos is not seen, which drift reports");
}
