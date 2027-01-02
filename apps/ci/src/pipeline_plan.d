/++
`ci pipeline plan` (pipeline SPEC §3–§5): the provider-neutral plan of a CI
run. It packs the placements' shards from the history, evaluates the Nix
targets of `ci/pipeline.json` on every system, asks each required cache for
every output's narinfo, and packs the missing outputs into build jobs by
their recorded build durations. Every output the plan leaves out is listed
with its reason.

The pure half (the evaluation expression, its parse, the assembly of the
plan and its renderings) is tested here; the impure half runs Nix, asks the
caches and reads the history.

The evaluation backend is Determinate Nix's command line, one process for
every system with `eval-cores = 0` (pipeline CPD12). An upstream Nix ignores
the setting and evaluates on one thread.
+/
module pipeline_plan;

import std.algorithm.iteration : filter, map;
import std.algorithm.searching : all, canFind;
import std.algorithm.sorting : sort;
import std.array : array, join, replace;
import std.conv : to;
import std.format : format;
import std.json : JSONException, JSONOptions, JSONType, JSONValue, parseJSON;
import std.string : indexOf;

import sparkles.base.expected : Expected, err, ok;
import sparkles.build_primitives.task.partition : BudgetPacking, Plan, PlanJob, PlanSkip, SkipReason,
    packByBudget, toJson, unrecorded, wireName;

import placements : Builder, Members, NixTarget, Placements;

/// One output of a Nix target on one system.
struct NixOutput
{
    string target; /// The target's name.
    string system; ///
    string member; /// The member's name; empty for a target that is one output.
    string installable; /// What `nix build` takes: `.#<attribute path>`.
    string outPath; ///
    string drvPath; ///

    /// The item id the plan, the costs and the records name it by.
    string item() const @safe pure nothrow => member.length ? target ~ "/" ~ member : target;
}

/// `name` as one component of a Nix attribute path, quoted when it must be.
string attrComponent(string name) @safe pure
{
    bool plain = name.length > 0 && !(name[0] >= '0' && name[0] <= '9') && name[0] != '-';
    foreach (c; name)
        plain &= c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_'
            || c == '-' || c == '\'';
    return plain ? name : `"` ~ name.replace(`\`, `\\`).replace(`"`, `\"`).replace("$", `\$`) ~ `"`;
}

///
@("pipelinePlan.attrComponent.quotes")
@safe pure
unittest
{
    assert(attrComponent("all-desktop") == "all-desktop");
    assert(attrComponent("x86_64-linux") == "x86_64-linux");
    assert(attrComponent("hello.world") == `"hello.world"`);
    assert(attrComponent("2d") == `"2d"`);
}

/// A dotted attribute path from configuration, each component quoted as needed.
string attrPath(string dotted) @safe pure =>
    dotted.indexOf('.') < 0 ? attrComponent(dotted) : dotted.splitDots.map!attrComponent.join(".");

private string[] splitDots(string s) @safe pure
{
    import std.array : split;

    return s.split(".");
}

/**
The Nix expression that evaluates every target of `targets` on every one of
its systems: `{ "<system>" = { "<target>" = { "<member>" = { out; drv; }; }; }; }`,
a target that is one output holding the member `""`.
*/
string evalExpression(string flakeRef, in NixTarget[] targets) @safe pure
{
    string[] systems;
    foreach (t; targets)
        foreach (s; t.systems)
            if (!systems.canFind(s))
                systems ~= s;
    systems.sort();
    string body = "let f = builtins.getFlake " ~ nixString(flakeRef) ~ ";\n"
        ~ "  pick = d: { out = d.outPath; drv = d.drvPath; };\n"
        ~ "  isDrv = v: builtins.isAttrs v && (v.type or null) == \"derivation\";\n"
        ~ "  drvs = s: builtins.mapAttrs (_: pick) (builtins.removeAttrs s "
        ~ "(builtins.filter (n: !isDrv s.${n}) (builtins.attrNames s)));\n"
        ~ "  walk = p: v: if isDrv v then { ${p} = pick v; } else if builtins.isAttrs v "
        ~ "&& (v.recurseForDerivations or false) then builtins.foldl' (a: n: a // walk "
        ~ "(if p == \"\" then n else p + \".\" + n) v.${n}) {} (builtins.attrNames v) else {};\n"
        ~ "in {\n";
    foreach (system; systems)
    {
        body ~= "  " ~ nixString(system) ~ " = {\n";
        foreach (t; targets)
        {
            if (!t.systems.canFind(system))
                continue;
            const value = "f." ~ attrPath(t.attrFor(system));
            final switch (t.members)
            {
                case Members.none: body ~= "    " ~ nixString(t.name) ~ " = { \"\" = pick " ~ value ~ "; };\n"; break;
                case Members.entries: body ~= "    " ~ nixString(t.name) ~ " = drvs " ~ value ~ ".entries;\n"; break;
                case Members.attrs: body ~= "    " ~ nixString(t.name) ~ " = drvs " ~ value ~ ";\n"; break;
                case Members.recurse: body ~= "    " ~ nixString(t.name) ~ " = walk \"\" " ~ value ~ ";\n"; break;
            }
        }
        body ~= "  };\n";
    }
    return body ~ "}\n";
}

private string nixString(string s) @safe pure =>
    `"` ~ s.replace(`\`, `\\`).replace(`"`, `\"`).replace("${", `\${`) ~ `"`;

/// The `nix eval` arguments that evaluate `expression` purely, in parallel where the Nix can.
string[] evalArgs(string expression) @safe pure nothrow => [
    "nix", "eval", "--json", "--impure",
    "--option", "allow-import-from-derivation", "false",
    "--option", "eval-cores", "0",
    "--expr", expression,
];

/**
The outputs in `nix eval`'s answer to $(LREF evalExpression), sorted by
system, target and member.
*/
Expected!(NixOutput[], string) parseEvaluation(string json, in NixTarget[] targets) @safe
{
    JSONValue root;
    try
        root = parseJSON(json);
    catch (JSONException e)
        return err!(NixOutput[])("the evaluation is not JSON: " ~ e.msg);
    if (root.type != JSONType.object)
        return err!(NixOutput[])("the evaluation is not an object");
    NixOutput[] outputs;
    foreach (system, perTarget; (() @trusted => root.object)())
    {
        if (perTarget.type != JSONType.object)
            return err!(NixOutput[])("the evaluation of " ~ system ~ " is not an object");
        foreach (name, members; (() @trusted => perTarget.object)())
        {
            auto found = targets.filter!(t => t.name == name);
            if (found.empty)
                return err!(NixOutput[])("the evaluation names an unknown target " ~ name);
            const t = found.front;
            if (members.type != JSONType.object)
                return err!(NixOutput[])(format("%s on %s did not evaluate to a set", name, system));
            foreach (member, paths; (() @trusted => members.object)())
            {
                if (paths.type != JSONType.object || "out" !in paths || paths["out"].type != JSONType.string
                        || "drv" !in paths || paths["drv"].type != JSONType.string)
                    return err!(NixOutput[])(format("%s/%s on %s has no out and drv paths", name, member, system));
                const base = ".#" ~ attrPath(t.attrFor(system));
                string installable;
                final switch (t.members)
                {
                    case Members.none: installable = base; break;
                    case Members.entries: installable = base ~ ".entries." ~ attrComponent(member); break;
                    case Members.attrs: installable = base ~ "." ~ attrComponent(member); break;
                    case Members.recurse: installable = base ~ "." ~ attrPath(member); break;
                }
                outputs ~= NixOutput(name, system, member, installable, paths["out"].str, paths["drv"].str);
            }
        }
    }
    outputs.sort!((a, b) => a.system < b.system || (a.system == b.system && a.item < b.item));
    return ok(outputs);
}

version (unittest) private NixTarget[] testTargets() @safe pure => [
    NixTarget("desktop", "packages.{system}.all-desktop", ["x86_64-linux", "aarch64-darwin"], Members.entries),
    NixTarget("text", "checks.{system}.text-conformance", ["x86_64-linux"], Members.none),
    NixTarget("static", "legacyPackages.{system}.staticAppChecks", ["x86_64-linux"], Members.attrs, ["r2", "cx"]),
];

@("pipelinePlan.evalExpression.everySystem")
@safe pure
unittest
{
    const e = evalExpression("git+file:///repo", testTargets);
    assert(e.indexOf(`builtins.getFlake "git+file:///repo"`) > 0);
    assert(e.indexOf(`"aarch64-darwin" = {` ~ "\n" ~ `    "desktop" = drvs f.packages.aarch64-darwin.all-desktop.entries;`) > 0);
    assert(e.indexOf(`"text" = { "" = pick f.checks.x86_64-linux.text-conformance; };`) > 0);
    assert(e.indexOf(`"static" = drvs f.legacyPackages.x86_64-linux.staticAppChecks;`) > 0);
    assert(e.indexOf(`"aarch64-darwin" = {`) < e.indexOf(`"x86_64-linux" = {`), "systems in order");
}

@("pipelinePlan.parseEvaluation.installables")
@safe
unittest
{
    enum json = `{"x86_64-linux":{"desktop":{"hue":{"out":"/nix/store/aaa-hue","drv":"/nix/store/aaa-hue.drv"},`
        ~ `"a.b":{"out":"/nix/store/bbb-ab","drv":"/nix/store/bbb.drv"}},`
        ~ `"text":{"":{"out":"/nix/store/ccc-text","drv":"/nix/store/ccc.drv"}}}}`;
    const outs = parseEvaluation(json, testTargets);
    assert(outs.hasValue, outs.hasError ? outs.error : "");
    assert(outs.value.map!(o => o.item).array == ["desktop/a.b", "desktop/hue", "text"]);
    assert(outs.value[0].installable == `.#packages.x86_64-linux.all-desktop.entries."a.b"`);
    assert(outs.value[2].installable == ".#checks.x86_64-linux.text-conformance");
    assert(parseEvaluation(`{"x86_64-linux":{"nope":{}}}`, testTargets).hasError);
    assert(parseEvaluation(`{"x86_64-linux":{"text":{"":{"out":"/x"}}}}`, testTargets).hasError);
}

/// The narinfo URL of `outPath` in the cache at `cacheUrl`, or null when it is not a store path.
string narinfoUrl(string cacheUrl, string outPath) @safe pure
{
    import sparkles.build_primitives.content_addressing.store_path : parseStorePath;

    auto parsed = parseStorePath(outPath);
    return parsed.hasValue ? cacheUrl ~ "/" ~ parsed.value.hashPart.idup ~ ".narinfo" : null;
}

///
@("pipelinePlan.narinfoUrl.hashPart")
@safe pure
unittest
{
    assert(narinfoUrl("https://c.example", "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-hue-1.0")
        == "https://c.example/0123456789abcdfghijklmnpqrsvwxyz.narinfo");
    assert(narinfoUrl("https://c.example", "/tmp/x") is null);
}

/// What the plan knows of one output: which required caches hold it.
struct CacheState
{
    string[] holding; /// The required caches that answered with its narinfo.
    string[] missing; /// The required caches that lack it, or could not be asked.
}

/// The inputs of a plan beyond the configuration.
struct PlanInputs
{
    string historyTip; ///
    bool canPush; ///
    NixOutput[] outputs; ///
    CacheState[] states; /// One per output.
    ulong[string] buildCosts; /// Recorded build durations, in nanoseconds, by `<system>:<item>`.
    /// The missing outputs each missing output needs built first, by
    /// `<system>:<item>` (CPD20).
    string[][string] prerequisites;
    string[] degradations; ///
}

/**
The prerequisites among `outputs` (CPD20): for each output `closures` has,
the other outputs of its system whose derivation its derivation's closure
`closures[i]` holds, in item order. Only outputs with a closure are
considered on either side: the plan passes the missing ones.
*/
string[][string] prerequisitesFrom(in NixOutput[] outputs, in string[][size_t] closures) @safe pure
{
    string[][string] needs;
    foreach (i, closure; closures)
    {
        bool[string] holds;
        foreach (drv; closure)
            holds[drv] = true;
        string[] found;
        foreach (j, other; outputs)
            if (j != i && (j in closures) && other.system == outputs[i].system && other.drvPath in holds)
                found ~= other.item;
        if (found.length)
            needs[outputs[i].system ~ ":" ~ outputs[i].item] = found.sort.release;
    }
    return needs;
}

///
@("pipelinePlan.prerequisitesFrom.closureMembers")
@safe pure
unittest
{
    const outputs = [
        NixOutput("desktop", "x", "ci", ".#a", "/o/ci", "/d/ci.drv"),
        NixOutput("desktop", "x", "ci-minimal", ".#b", "/o/min", "/d/min.drv"),
        NixOutput("desktop", "x", "hue", ".#c", "/o/hue", "/d/hue.drv"),
        NixOutput("desktop", "y", "ci-minimal", ".#b", "/o/min-y", "/d/min.drv"),
    ];
    const string[][size_t] closures = [
        0: ["/d/ci.drv", "/d/min.drv", "/d/glibc.drv"],
        1: ["/d/min.drv"],
        2: ["/d/hue.drv"],
        3: ["/d/min.drv"],
    ];
    const needs = prerequisitesFrom(outputs, closures);
    assert(needs.length == 1 && needs["x:desktop/ci"] == ["desktop/ci-minimal"], "same system only, itself left out");
}

/**
The groups `items` form when every item is joined to its prerequisites
(CPD20): each group's items in order, the groups ordered by their first.
*/
string[][] dependencyGroups(in string[] items, in string[][string] needs, string system) @safe pure
{
    size_t[string] parent;
    foreach (item; items)
        parent[item] = parent.length;
    auto up = new size_t[](items.length);
    foreach (k; 0 .. items.length)
        up[k] = k;
    size_t find(size_t k) @safe pure nothrow
    {
        while (up[k] != k)
            k = up[k] = up[up[k]];
        return k;
    }
    foreach (item; items)
        foreach (need; needs.get(system ~ ":" ~ item, null))
            if (auto other = need in parent)
            {
                const a = find(parent[item]), b = find(*other);
                if (a != b)
                    up[a < b ? b : a] = a < b ? a : b;
            }
    string[][size_t] byRoot;
    foreach (k, item; items)
        byRoot[find(k)] ~= item;
    string[][] groups;
    foreach (list; byRoot.values)
        groups ~= list.dup.sort.release;
    return groups.sort!((a, b) => a[0] < b[0]).release;
}

///
@("pipelinePlan.dependencyGroups.chainsJoin")
@safe pure
unittest
{
    const items = ["a", "b", "c", "d"];
    const needs = ["s:c": ["a"], "s:d": ["c"], "t:b": ["a"]];
    assert(dependencyGroups(items, needs, "s") == [["a", "c", "d"], ["b"]]);
    assert(dependencyGroups(items, null, "s") == [["a"], ["b"], ["c"], ["d"]]);
}

/// The job group of the Nix build jobs.
enum buildGroup = "build";

/**
Assemble the plan's Nix build jobs and skips (CIP6, CIP7, CIP10): an output
every required cache holds is skipped as `cached`; the rest of each system
is packed into that system's build jobs, an output over budget skipped with
the command that builds it.
*/
Plan planBuilds(const ref Placements config, const ref PlanInputs inputs, string provider) @safe
{
    Plan plan;
    plan.historyTip = inputs.historyTip;
    plan.canPush = inputs.canPush;
    plan.degradations = inputs.degradations.dup;
    const budget = ulong(config.budgets.buildJobMinutes) * 60_000_000_000;
    const fallback = ulong(config.budgets.defaultBuildMinutes) * 60_000_000_000;

    string[] systems;
    foreach (o; inputs.outputs)
        if (!systems.canFind(o.system))
            systems ~= o.system;
    systems.sort();
    foreach (system; systems)
    {
        const builder = config.builderOf(system);
        string[] missing;
        ulong[string] weights;
        string[string] installableOf;
        foreach (i, o; inputs.outputs)
        {
            if (o.system != system)
                continue;
            if (inputs.states[i].missing.length == 0)
            {
                plan.skipped ~= PlanSkip(o.item, system, SkipReason.cached, inputs.states[i].holding.join(" "));
                continue;
            }
            missing ~= o.item;
            installableOf[o.item] = o.installable;
            weights[o.item] = inputs.buildCosts.get(system ~ ":" ~ o.item, unrecorded);
        }
        if (missing.length == 0)
            continue;
        if (builder is null)
        {
            foreach (item; missing)
                plan.skipped ~= PlanSkip(item, system, SkipReason.platform, "no builder for " ~ system);
            continue;
        }
        // Outputs an edge joins pack as one, weighed together, so a chain
        // is built in one job, once (CPD20). A group is named by its first.
        // A group over the budget would be skipped whole, and a change to a
        // tool most outputs build with (`shader-compile`) joins nearly all
        // of them: such a group packs as its members, each job building
        // what it needs again, as it did before outputs were joined.
        string[][string] groupOf;
        ulong[string] groupWeights;
        string[] groups;
        void addGroup(const string[] members)
        {
            ulong sum;
            bool recorded;
            foreach (m; members)
                if (weights[m] != unrecorded)
                {
                    sum += weights[m];
                    recorded = true;
                }
                else
                    sum += fallback;
            if (members.length > 1 && sum > budget)
            {
                foreach (m; members)
                    addGroup([m]);
                return;
            }
            groups ~= members[0];
            groupOf[members[0]] = members.dup;
            groupWeights[members[0]] = recorded || members.length > 1 ? sum : unrecorded;
        }
        // CIP29: outputs that share a costly derivation no output names build
        // in one job too, as if each needed the group's first.
        string[][string] joins;
        foreach (key, needs; inputs.prerequisites)
            joins[key] = needs.dup;
        foreach (together; config.buildTogether)
        {
            const present = together.filter!(item => missing.canFind(item)).array;
            foreach (item; present.length ? present[1 .. $] : null)
                joins[system ~ ":" ~ item] ~= present[0];
        }
        foreach (members; dependencyGroups(missing, joins, system))
            addGroup(members);
        const packing = packByBudget(groups, groupWeights, budget, fallback, builder.maxBuildJobs,
            ulong(builder.targetMinutes) * 60_000_000_000);
        foreach (group; packing.overBudget)
            foreach (item; groupOf[group])
                plan.skipped ~= PlanSkip(item, system, SkipReason.overBudget,
                    format("%d min, over the %d min budget; build and push it from a developer host: "
                        ~ "ci/with-cache.sh nix build %s", groupWeights[group] / 60_000_000_000,
                        config.budgets.buildJobMinutes, installableOf[item]));
        foreach (k, packedGroups; packing.jobs)
        {
            string[] items;
            foreach (group; packedGroups)
                items ~= groupOf[group];
            items.sort();
            // Only the edges inside the job: a split group's prerequisite
            // may be in another job, and is then built as a dependency.
            string[] after;
            foreach (item; items)
                if (const needs = (system ~ ":" ~ item) in inputs.prerequisites)
                    if (const here = (*needs).filter!(n => items.canFind(n)).array)
                        after ~= item ~ "=" ~ here.join(",");
            PlanJob job;
            job.group = buildGroup;
            job.id = format("%s %d", system, k + 1);
            job.system = system;
            job.runner = builder.runners.get(provider, null);
            job.timeoutMinutes = builder.timeoutMinutes;
            job.items = items.dup;
            job.facts = [
                "installables": items.map!(item => installableOf[item]).join(" "),
                "maxParallelBuilds": builder.maxParallelBuilds.to!string,
            ];
            if (builder.memoryGiB)
            {
                job.facts["memoryGiB"] = builder.memoryGiB.to!string;
                job.facts["claimsGiB"] = items.map!(item => config.buildMemoryOf(item).to!string).join(" ");
            }
            if (after.length)
                job.facts["after"] = after.join(" ");
            plan.jobs ~= job;
        }
    }
    return plan;
}

/// CIP29: what a builder's memory holds travels in the job's facts, and the
/// outputs of a `buildTogether` list pack into one job.
@("pipelinePlan.planBuilds.memoryAndTogether")
@safe
unittest
{
    import std.algorithm.searching : startsWith;

    Placements c;
    c.builders = [Builder("x", ["github": "ubuntu-latest"], 4, 3, 90, 14)];
    c.budgets.buildJobMinutes = 30;
    PlanInputs inputs;
    enum ulong minute = 60_000_000_000;
    foreach (name; ["a", "b", "c", "d"])
    {
        inputs.outputs ~= NixOutput("t", "x", name, ".#" ~ name, "/o/" ~ name, "/d/" ~ name);
        inputs.states ~= CacheState(missing: ["r2"]);
    }
    foreach (o; inputs.outputs)
        inputs.buildCosts["x:" ~ o.item] = 14 * minute;
    c.buildTogether = [[inputs.outputs[0].item, inputs.outputs[3].item, "t/absent"]];
    c.buildMemoryGiB = [inputs.outputs[0].item: 11];
    const plan = planBuilds(c, inputs, "github");
    const with_ = plan.jobs.filter!(j => j.items.canFind(inputs.outputs[0].item)).array;
    assert(with_.length == 1 && with_[0].items.canFind(inputs.outputs[3].item));
    assert(with_[0].facts["memoryGiB"] == "14" && with_[0].facts["claimsGiB"].startsWith("11 4"),
        with_[0].facts["claimsGiB"]);
}

/// CIP10: a builder's target length spreads the outputs over more jobs, and
/// an output longer than it is still built.
@("pipelinePlan.planBuilds.aTargetMakesShorterJobs")
@safe
unittest
{
    Placements c;
    c.builders = [Builder("x", ["github": "ubuntu-latest"], 4)];
    c.budgets.buildJobMinutes = 45;
    PlanInputs inputs;
    enum ulong minute = 60_000_000_000;
    foreach (i, name; ["a", "b", "c", "d"])
    {
        inputs.outputs ~= NixOutput("t", "x", name, ".#" ~ name, "/o/" ~ name, "/d/" ~ name);
        inputs.states ~= CacheState(missing: ["r2"]);
        inputs.buildCosts["x:" ~ inputs.outputs[$ - 1].item] = (i == 0 ? 14 : 6) * minute;
    }
    assert(planBuilds(c, inputs, "github").jobs.length == 1, "32 min fit the budget");
    c.builders[0].targetMinutes = 12;
    const plan = planBuilds(c, inputs, "github");
    assert(plan.jobs.length == 3 && plan.skipped.length == 0);
    assert(plan.jobs[0].items == [inputs.outputs[0].item]);
}

version (unittest) private Placements testConfig() @safe
{
    Placements c;
    c.builders = [
        Builder("x86_64-linux", ["github": "ubuntu-latest"], 2, 1, 90),
        Builder("aarch64-darwin", ["github": "macos-latest"], 1, 2, 90),
    ];
    c.budgets.buildJobMinutes = 30;
    c.budgets.defaultBuildMinutes = 10;
    return c;
}

@("pipelinePlan.planBuilds.cachedMissingOverBudget")
@safe
unittest
{
    PlanInputs inputs;
    inputs.historyTip = "tip";
    inputs.canPush = true;
    inputs.outputs = [
        NixOutput("desktop", "aarch64-darwin", "hue", ".#d.hue", "/nix/store/a", "/a.drv"),
        NixOutput("desktop", "x86_64-linux", "fsx", ".#x.fsx", "/nix/store/b", "/b.drv"),
        NixOutput("desktop", "x86_64-linux", "hue", ".#x.hue", "/nix/store/c", "/c.drv"),
        NixOutput("desktop", "x86_64-linux", "llvm", ".#x.llvm", "/nix/store/d", "/d.drv"),
        NixOutput("text", "x86_64-linux", null, ".#t", "/nix/store/e", "/e.drv"),
    ];
    inputs.states = [
        CacheState(["r2"], null), CacheState(null, ["r2"]), CacheState(null, ["r2"]),
        CacheState(null, ["r2"]), CacheState(["r2"], ["cx"]),
    ];
    inputs.buildCosts = ["x86_64-linux:desktop/llvm": 200 * 60_000_000_000UL,
        "x86_64-linux:desktop/hue": 25 * 60_000_000_000UL];
    const config = testConfig;
    const plan = planBuilds(config, inputs, "github");

    // hue 25 + fsx 10 (the default) + text 10 = 45 min → 2 jobs of a 30 min budget.
    assert(plan.jobs.length == 2);
    assert(plan.jobs[0].items == ["desktop/hue"] && plan.jobs[0].runner == "ubuntu-latest");
    assert(plan.jobs[1].items == ["desktop/fsx", "text"]);
    assert(plan.jobs[1].facts["installables"] == ".#x.fsx .#t", "one cache lacking it is enough to build");
    assert(plan.skipped.length == 2);
    assert(plan.skipped[0].item == "desktop/hue" && plan.skipped[0].reason == SkipReason.cached
        && plan.skipped[0].detail == "r2");
    assert(plan.skipped[1].item == "desktop/llvm" && plan.skipped[1].reason == SkipReason.overBudget);
    assert(plan.skipped[1].detail.indexOf("ci/with-cache.sh nix build .#x.llvm") > 0);
}

@("pipelinePlan.planBuilds.aChainIsOneJob")
@safe
unittest
{
    // ci wraps ci-minimal: apart they would fill two jobs and build
    // ci-minimal twice; joined, they fill one, which records the edge.
    PlanInputs inputs;
    inputs.outputs = [
        NixOutput("desktop", "x86_64-linux", "ci", ".#x.ci", "/nix/store/a", "/a.drv"),
        NixOutput("desktop", "x86_64-linux", "ci-minimal", ".#x.min", "/nix/store/b", "/b.drv"),
        NixOutput("desktop", "x86_64-linux", "hue", ".#x.hue", "/nix/store/c", "/c.drv"),
    ];
    inputs.states = [CacheState(null, ["r2"]), CacheState(null, ["r2"]), CacheState(null, ["r2"])];
    inputs.buildCosts = ["x86_64-linux:desktop/ci": 10 * 60_000_000_000UL,
        "x86_64-linux:desktop/ci-minimal": 15 * 60_000_000_000UL,
        "x86_64-linux:desktop/hue": 20 * 60_000_000_000UL];
    inputs.prerequisites = ["x86_64-linux:desktop/ci": ["desktop/ci-minimal"]];
    const config = testConfig;
    const plan = planBuilds(config, inputs, "github");
    assert(plan.jobs.length == 2);
    assert(plan.jobs[0].items == ["desktop/ci", "desktop/ci-minimal"], "25 min together");
    assert(plan.jobs[0].facts["installables"] == ".#x.ci .#x.min");
    assert(plan.jobs[0].facts["after"] == "desktop/ci=desktop/ci-minimal");
    assert(plan.jobs[1].items == ["desktop/hue"] && "after" !in plan.jobs[1].facts);
}

@("pipelinePlan.planBuilds.aGroupOverBudgetPacksAsItsMembers")
@safe
unittest
{
    // A tool both apps build with changed: joined, the three weigh 40 min,
    // over the 30 min budget. Skipping them all would leave CI nothing to
    // build; apart, each app's job builds the tool again.
    PlanInputs inputs;
    inputs.outputs = [
        NixOutput("desktop", "x86_64-linux", "hue", ".#x.hue", "/nix/store/a", "/a.drv"),
        NixOutput("desktop", "x86_64-linux", "shader-compile", ".#x.sc", "/nix/store/b", "/b.drv"),
        NixOutput("desktop", "x86_64-linux", "terminal", ".#x.term", "/nix/store/c", "/c.drv"),
    ];
    inputs.states = [CacheState(null, ["r2"]), CacheState(null, ["r2"]), CacheState(null, ["r2"])];
    inputs.buildCosts = ["x86_64-linux:desktop/hue": 20 * 60_000_000_000UL,
        "x86_64-linux:desktop/shader-compile": 5 * 60_000_000_000UL,
        "x86_64-linux:desktop/terminal": 15 * 60_000_000_000UL];
    inputs.prerequisites = ["x86_64-linux:desktop/hue": ["desktop/shader-compile"],
        "x86_64-linux:desktop/terminal": ["desktop/shader-compile"]];
    const config = testConfig;
    const plan = planBuilds(config, inputs, "github");
    assert(plan.skipped.length == 0, "nothing over budget on its own");
    assert(plan.jobs.length == 2);
    assert(plan.jobs[0].items == ["desktop/hue"] && "after" !in plan.jobs[0].facts,
        "an edge to another job's item is not this job's");
    assert(plan.jobs[1].items == ["desktop/shader-compile", "desktop/terminal"]);
    assert(plan.jobs[1].facts["after"] == "desktop/terminal=desktop/shader-compile");
}

/**
GitHub's `build` matrix: one row per build job, or one no-op row when there
is nothing to build (CIP13), so the job runs and says so.
*/
string githubBuildMatrix(in Plan plan, string noopRunner, string system = null) @safe
{
    JSONValue[] include;
    foreach (job; plan.groupJobs(buildGroup).filter!(j => !system.length || j.system == system))
        include ~= JSONValue([
            "id": JSONValue(job.id),
            "system": JSONValue(job.system),
            "runner": JSONValue(job.runner),
            "timeout": JSONValue(job.timeoutMinutes),
            "items": JSONValue(job.items.join(" ")),
            "installables": JSONValue(job.facts.get("installables", "")),
            "maxParallelBuilds": JSONValue(job.facts.get("maxParallelBuilds", "1")),
            "noop": JSONValue(false),
        ]);
    if (include.length == 0)
        include ~= JSONValue([
            "id": JSONValue("nothing to build"),
            "system": JSONValue(system),
            "runner": JSONValue(noopRunner),
            "timeout": JSONValue(10),
            "items": JSONValue(""),
            "installables": JSONValue(""),
            "maxParallelBuilds": JSONValue("1"),
            "noop": JSONValue(true),
        ]);
    JSONValue matrix = ["include": JSONValue(include)];
    return matrix.toString(JSONOptions.doNotEscapeSlashes);
}

@("pipelinePlan.githubBuildMatrix.noopRow")
@safe
unittest
{
    const empty = parseJSON(githubBuildMatrix(Plan.init, "ubuntu-latest"));
    assert((() @trusted => empty["include"].array.length)() == 1);
    assert(empty["include"][0]["noop"].type == JSONType.true_);
}

/// `matrix`'s rows of `system` (a provider matrix with an `include` list).
string matrixOfSystem(string matrix, string system) @safe
{
    auto root = parseJSON(matrix);
    JSONValue[] kept;
    foreach (row; (() @trusted => root["include"].array)())
        if (row["system"].str == system)
            kept ~= row;
    JSONValue result = ["include": JSONValue(kept)];
    return result.toString(JSONOptions.doNotEscapeSlashes);
}

///
@("pipelinePlan.matrixOfSystem.filters")
@safe
unittest
{
    assert(matrixOfSystem(`{"include":[{"system":"a","x":1},{"system":"b","x":2}]}`, "b")
        == `{"include":[{"system":"b","x":2}]}`);
}

/// The plan as a table for a terminal: its jobs, then what it left out.
string planTable(in Plan plan) @safe
{
    string text = format("Plan at refs/perf/data %s%s\n", plan.historyTip.length ? plan.historyTip[0 .. 12] : "(none)",
        plan.canPush ? "" : " · no cache credentials: nothing is pushed");
    foreach (job; plan.jobs)
        text ~= format("  %-10s %-24s %-18s %3d min  %s\n", job.group, job.id, job.runner, job.timeoutMinutes,
            job.items.join(" "));
    foreach (s; plan.skipped)
        text ~= format("  skipped    %-24s %-14s %-12s %s\n", s.item, s.system, wireName(s.reason), s.detail);
    foreach (d; plan.degradations)
        text ~= "  degraded   " ~ d ~ "\n";
    return text;
}

// === The impure half ===

/**
The spec `nix-eval --targets` reads (pipeline P14): the flake and each
target's attribute path per system. A `recurse` target has no in-process
form, so the native evaluator is not used when one is declared.
*/
string nativeSpec(string flakeRef, in NixTarget[] targets) @safe
{
    import std.array : split;

    JSONValue[] list;
    foreach (t; targets)
        foreach (system; t.systems)
            list ~= JSONValue([
                "name": JSONValue(t.name),
                "system": JSONValue(system),
                "path": JSONValue(t.attrFor(system).split(".")),
                "members": JSONValue(t.members == Members.entries ? "entries" : t.members == Members.attrs ? "attrs"
                    : t.members == Members.recurse ? "recurse" : "none"),
            ]);
    JSONValue root = ["flake": JSONValue(flakeRef), "targets": JSONValue(list)];
    return root.toString(JSONOptions.doNotEscapeSlashes);
}

///
@("pipelinePlan.nativeSpec.perSystem")
@safe
unittest
{
    const spec = parseJSON(nativeSpec("git+file:///r", testTargets[0 .. 1]));
    assert(spec["flake"].str == "git+file:///r");
    const ts = (() @trusted => spec["targets"].array)();
    assert(ts.length == 2 && ts[1]["system"].str == "aarch64-darwin" && ts[1]["members"].str == "entries");
    assert((() @trusted => ts[0]["path"].array.map!(p => p.str).array)() == ["packages", "x86_64-linux", "all-desktop"]);
}

/// `program`'s real path: a store path pins the evaluator and its Nix build.
private string realProgram(string program) @trusted
{
    import std.file : exists, readLink, isSymlink;
    import std.path : absolutePath, buildPath;
    import std.process : environment;

    string found = program;
    if (program.indexOf('/') < 0)
        foreach (dir; environment.get("PATH", "").splitColon)
            if (exists(buildPath(dir, program)))
            {
                found = buildPath(dir, program);
                break;
            }
    try
    {
        import core.sys.posix.stdlib : realpath;
        import core.stdc.stdlib : free;
        import std.string : fromStringz, toStringz;

        auto resolved = realpath(found.toStringz, null);
        if (resolved is null)
            return found;
        scope (exit) free(resolved);
        return resolved.fromStringz.idup;
    }
    catch (Exception)
        return found;
}

private string[] splitColon(string s) @safe pure
{
    import std.array : split;

    return s.split(":");
}

private void infoLine(string text) @trusted
{
    import std.stdio : stderr;

    stderr.writeln("info: ", text);
}

/// Which evaluator the plan uses (pipeline CPD12).
enum Evaluator : ubyte
{
    cli, /// `nix eval` of one expression for every system.
    native, /// `nix-eval --targets`: `sparkles:nix` in process, on every core.
}

/**
Evaluate every Nix target. On a failure, each target of each system is
evaluated alone, so the error names every attribute that failed (CIP11).
*/
Expected!(NixOutput[], string) evaluateTargets(string repoRoot, in NixTarget[] targets,
    Evaluator evaluator = Evaluator.cli, string nixEval = "nix-eval") @trusted
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.core_cli.process_utils : runCaptured;

    const flakeRef = "git+file://" ~ repoRoot;
    if (evaluator == Evaluator.native && !targets.canFind!(t => t.members == Members.recurse))
    {
        import std.file : exists, readText;
        import sparkles.core_cli.process_utils : isInPath;
        import eval_cache : cacheKey, classifyReads, lookup, readTracked, store;

        // CPD13: each evaluation group is evaluated, and cached, on its own;
        // a group is reused when nothing it read has changed.
        const lockPath = buildPath(repoRoot, "flake.lock");
        const lock = exists(lockPath) ? readText(lockPath) : "";
        const program = realProgram(nixEval);
        string[] groups;
        foreach (t; targets)
            if (!groups.canFind(t.evalGroup))
                groups ~= t.evalGroup;
        groups.sort();
        NixOutput[] all;
        foreach (group; groups)
        {
            const members = targets.filter!(t => t.evalGroup == group).array;
            const spec = nativeSpec(flakeRef, members);
            const key = cacheKey(program, spec, lock);
            string evaluation = lookup(key, repoRoot);
            if (evaluation !is null)
                infoLine("evaluation group " ~ group ~ " is reused: nothing it read has changed");
            else
            {
                const tracked = readTracked(repoRoot);
                const specPath = buildPath(tempDir, format("sparkles-plan-spec-%d-%s.json", thisProcessID, group));
                const readsPath = specPath ~ ".reads";
                write(specPath, spec);
                scope (exit)
                {
                    remove(specPath);
                    if (exists(readsPath))
                        remove(readsPath);
                }
                const native = runCaptured([nixEval, "--targets", specPath, "--reads", readsPath], workDir: repoRoot);
                if (!native.succeeded)
                    return err!(NixOutput[])("Nix targets failed to evaluate:\n  " ~ native.stderr);
                if (exists(readsPath))
                    store(key, tracked, classifyReads(readText(readsPath), repoRoot), native.stdout);
                evaluation = native.stdout;
            }
            auto outputs = parseEvaluation(evaluation, members);
            if (outputs.hasError)
                return outputs;
            all ~= outputs.value;
        }
        all.sort!((a, b) => a.system < b.system || (a.system == b.system && a.item < b.item));
        return ok(all);
    }
    const all = runCaptured(evalArgs(evalExpression(flakeRef, targets)), workDir: repoRoot);
    if (all.succeeded)
        return parseEvaluation(all.stdout, targets);
    string[] failures;
    foreach (t; targets)
        foreach (system; t.systems)
        {
            NixTarget one = NixTarget(t.name, t.attr, [system], t.members, t.caches.dup);
            const r = runCaptured(evalArgs(evalExpression(flakeRef, [one])), workDir: repoRoot);
            if (!r.succeeded)
                failures ~= format("%s (%s) on %s: %s", t.name, t.attrFor(system), system, lastErrorLine(r.stderr));
        }
    if (failures.length == 0)
        failures ~= "the evaluation failed: " ~ lastErrorLine(all.stderr);
    return err!(NixOutput[])("Nix targets failed to evaluate:\n  " ~ failures.join("\n  "));
}

private string lastErrorLine(string stderr) @safe pure
{
    import std.string : lineSplitter, strip;

    string last;
    foreach (line; stderr.lineSplitter)
        if (line.strip.length && line.indexOf("warning:") < 0)
            last = line.strip;
    return last;
}

/**
Which required caches hold each output (CIP7): one narinfo request per
output and cache, repeated after 2 and 8 seconds on a transport error or a
5xx. A cache that still cannot answer counts as lacking the output, and is
reported once as a degradation.

The requests run on `askThreads` threads, each with one connection per
cache: a HEAD costs a round trip, and asking a few hundred one at a time
was most of the plan's wall time. The answers are merged in output order,
so the result does not depend on which thread asked first.
*/
CacheState[] askCaches(const ref Placements config, const NixOutput[] outputs, ref string[] degradations) @trusted
{
    import std.parallelism : TaskPool;

    struct Question
    {
        size_t output;
        size_t cache;
    }

    Question[] questions;
    foreach (c, cache; config.caches)
        foreach (i, o; outputs)
        {
            const target = config.nixTargets.filter!(t => t.name == o.target).front;
            if (config.requiredCaches(target).canFind(cache.id))
                questions ~= Question(i, c);
        }

    auto answers = new CacheAnswer[](questions.length);
    if (questions.length)
    {
        auto pool = new TaskPool(askThreads);
        scope (exit)
            pool.finish(blocking: true);
        // One worker thread asks many questions: its connections are kept in
        // a thread-local table, one per cache, and reused.
        foreach (q, question; pool.parallel(questions, 1))
            answers[q] = askOne(config.caches[question.cache].url, outputs[question.output].outPath,
                question.cache);
    }

    auto states = new CacheState[](outputs.length);
    auto reported = new bool[](config.caches.length);
    foreach (q, question; questions)
    {
        const cache = config.caches[question.cache];
        const answer = answers[q];
        if (answer.status >= 200 && answer.status < 300)
            states[question.output].holding ~= cache.id;
        else
        {
            states[question.output].missing ~= cache.id;
            if ((answer.status < 0 || answer.status >= 500) && !reported[question.cache])
            {
                degradations ~= format("cache %s could not be asked (%s): its outputs are planned as missing",
                    cache.id, answer.failure);
                reported[question.cache] = true;
            }
        }
    }
    return states;
}

/**
The derivation closure of each missing output (CPD20), by its index:
`nix-store --query --requisites` of its `.drv`, which the evaluation wrote.
A plan that reused a cached evaluation may lack the file; that output then
has no prerequisites, reported once as a degradation.
*/
string[][size_t] missingClosures(in NixOutput[] outputs, in CacheState[] states, ref string[] degradations)
    @trusted
{
    import std.string : lineSplitter, strip;
    import sparkles.core_cli.process_utils : runCaptured;

    string[][size_t] closures;
    size_t unread;
    foreach (i, o; outputs)
    {
        if (states[i].missing.length == 0 || !o.drvPath.length)
            continue;
        const r = runCaptured(["nix-store", "--query", "--requisites", o.drvPath]);
        if (!r.succeeded)
        {
            ++unread;
            continue;
        }
        string[] closure;
        foreach (line; r.stdout.lineSplitter)
            if (line.strip.length)
                closure ~= line.strip.idup;
        closures[i] = closure;
    }
    if (unread)
        degradations ~= format("%d missing output(s) have no derivation in this store: "
            ~ "they are packed without their prerequisites", unread);
    return closures;
}

/// How many narinfo requests `askCaches` keeps in flight.
enum askThreads = 16;

/// A cache's answer for one output: an HTTP status, or -1 and why not.
private struct CacheAnswer
{
    int status = -1;
    string failure;
}

/// Asks the cache at `cacheUrl` (the `cacheIndex`-th) whether it holds
/// `outPath`, on this thread's connection to that cache.
private CacheAnswer askOne(string cacheUrl, string outPath, size_t cacheIndex) @trusted
{
    import core.thread : Thread;
    import core.time : seconds;
    import std.net.curl : HTTP;

    static HTTP[size_t] connections; // thread-local: one per cache
    auto http = cacheIndex in connections;
    if (http is null)
    {
        auto fresh = HTTP();
        fresh.method = HTTP.Method.head;
        fresh.addRequestHeader("User-Agent", "sparkles-ci-pipeline-plan");
        fresh.onReceive = (ubyte[] data) => data.length;
        connections[cacheIndex] = fresh;
        http = cacheIndex in connections;
    }
    const url = narinfoUrl(cacheUrl, outPath);
    if (url is null)
        return CacheAnswer(-1, "not a store path: " ~ outPath);
    CacheAnswer answer;
    foreach (attempt; 0 .. 3)
    {
        if (attempt)
            Thread.sleep(attempt == 1 ? 2.seconds : 8.seconds);
        try
        {
            http.url = url;
            http.perform();
            answer.status = http.statusLine.code;
            if (answer.status < 500)
                return answer;
            answer.failure = format("HTTP %d", answer.status);
        }
        catch (Exception e)
        {
            answer.status = -1;
            answer.failure = e.msg;
        }
    }
    return answer;
}

/// The placement a Nix build job of `system` records its builds under.
string nixBuildPlacement(string system) @safe pure nothrow => "nix-build-" ~ system;

/// The task id a build job records an output's build as.
string nixBuildTask(string item) @safe pure nothrow => "nix-build:" ~ item;

/**
Each output's recorded build duration, the median of its last five
`nix-build:<item>` tasks on its system's build placement, keyed by
`<system>:<item>`.
*/
ulong[string] nixBuildCosts(string repoRoot, string historyRemote, string tip, in string[] systems,
    ref string[] degradations) @trusted
{
    import std.path : buildPath;
    import perf_history : canonicalRemote, historyCacheDir, openHistory, placementWallTimes;
    import placements : median, weightWindow;

    ulong[string] costs;
    if (!tip.length)
        return costs;
    const from = historyRemote.length ? historyRemote : canonicalRemote;
    auto history = openHistory(historyCacheDir(from), from, buildPath(repoRoot, "nix", "perf-data-signers"));
    if (history.hasError)
    {
        degradations ~= history.error;
        return costs;
    }
    foreach (system; systems)
    {
        string[] ignored;
        ulong[][string] samples;
        foreach (record; placementWallTimes(history.value, tip, nixBuildPlacement(system), 50, ignored))
            foreach (id, wall; record)
                if (id.length > "nix-build:".length && id[0 .. "nix-build:".length] == "nix-build:")
                {
                    const item = id["nix-build:".length .. $];
                    if (samples.get(item, null).length < weightWindow)
                        samples[item] ~= wall;
                }
        foreach (item, walls; samples)
            costs[system ~ ":" ~ item] = median(walls);
    }
    return costs;
}

/// What `ci pipeline plan` was asked.
struct PlanRequest
{
    string provider; ///
    string output; /// Where to write the plan's JSON; empty for none.
    string githubOutput; /// The step's `$GITHUB_OUTPUT`, or empty.
    string historyRemote; ///
    bool canPush; /// Whether the run holds credentials for the required caches.
    bool local; /// Print the plan as a table.
    Evaluator evaluator; /// Which evaluator evaluates the Nix targets.
    string nixEval = "nix-eval"; /// The `nix-eval` the native evaluator runs.
    string table; /// Also write the table to this file; empty for none.
}

/// `ci pipeline plan`.
Expected!(Plan, string) makePlan(string repoRoot, in PlanRequest request, out string placementLines) @trusted
{
    import std.path : buildPath;
    import perf_history : canonicalRemote, historyCacheDir, historyTip, openHistory;
    import placements_run : loadPlacements, placementMatrix;

    auto loaded = loadPlacements(repoRoot);
    if (loaded.hasError)
        return err!Plan(loaded.error);
    const config = loaded.value;

    string[] degradations;
    string tip;
    const from = request.historyRemote.length ? request.historyRemote : canonicalRemote;
    auto history = openHistory(historyCacheDir(from), from, buildPath(repoRoot, "nix", "perf-data-signers"));
    if (history.hasError)
        degradations ~= history.error;
    else
    {
        degradations ~= history.value.degradations;
        tip = historyTip(history.value, null, long.max);
    }

    PlanInputs inputs;
    inputs.historyTip = tip;
    inputs.canPush = request.canPush;
    if (config.nixTargets.length)
    {
        auto outputs = evaluateTargets(repoRoot, config.nixTargets, request.evaluator, request.nixEval);
        if (outputs.hasError)
            return err!Plan(outputs.error);
        inputs.outputs = outputs.value;
        inputs.states = askCaches(config, inputs.outputs, degradations);
        string[] systems;
        foreach (o; inputs.outputs)
            if (!systems.canFind(o.system))
                systems ~= o.system;
        inputs.buildCosts = nixBuildCosts(repoRoot, request.historyRemote, tip, systems, degradations);
        inputs.prerequisites = prerequisitesFrom(inputs.outputs, missingClosures(inputs.outputs, inputs.states,
            degradations));
    }
    inputs.degradations = degradations;
    auto plan = planBuilds(config, inputs, request.provider);

    // The placements' shards, as `ci placements list` renders them (CIC14).
    placementLines = "tip=" ~ tip ~ "\n";
    foreach (m; ["test", "sanitize", "extracted"])
    {
        const matrix = placementMatrix(config, request.provider, null, m);
        placementLines ~= "matrix-" ~ m ~ "=" ~ matrix ~ "\n";
        foreach (b; config.builders)
            placementLines ~= "matrix-" ~ m ~ "-" ~ b.system ~ "=" ~ matrixOfSystem(matrix, b.system) ~ "\n";
    }
    foreach (p; config.placements)
        foreach (k; 1 .. p.shards + 1)
            if (auto runner = request.provider in p.runners)
                plan.jobs ~= PlanJob(p.mode.to!string, format("%s %d/%d", p.name, k, p.shards), p.system, *runner,
                    p.timeoutMinutes, null, ["placement": p.name, "compiler": p.compiler]);
    return ok(plan);
}

/// `ci pipeline plan`: write the plan, render it for the provider, print it.
auto runPipelinePlan(in PlanRequest request)
{
    import std.file : append, write;
    import std.stdio : stdout;
    import sparkles.core_cli.args : failRun, ranOk;
    import commands.files : detectRepoRoot;

    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
        return failRun("Could not detect repository root");
    string placementLines;
    auto made = makePlan(repoRoot, request, placementLines);
    if (made.hasError)
        return failRun(made.error);
    const plan = made.value;
    const json = toJson(plan);
    if (request.output.length)
        write(request.output, json ~ "\n");
    if (request.table.length)
        write(request.table, planTable(plan));
    if (request.githubOutput.length)
    {
        string noopRunner = "ubuntu-latest";
        string lines = placementLines ~ "matrix-build=" ~ githubBuildMatrix(plan, noopRunner) ~ "\n"
            ~ "can-push=" ~ (plan.canPush ? "true" : "false") ~ "\n";
        import placements_run : loadPlacements;

        foreach (b; loadPlacements(repoRoot).value.builders)
            lines ~= "matrix-build-" ~ b.system ~ "=" ~ githubBuildMatrix(plan, b.runners.get(request.provider,
                noopRunner), b.system) ~ "\n";
        append(request.githubOutput, lines);
    }
    if (request.local || !request.output.length && !request.githubOutput.length)
        stdout.write(planTable(plan));
    return ranOk();
}

// === Reproducibility across systems (CIP24) ===

/**
The `nix eval` expression giving the out path of each of `attrs` under
`packages.<system>` for every one of `systems`: `{ "<attr>" = { "<system>" = "<path>"; }; }`.
*/
string outPathsExpression(string flakeRef, in string[] attrs, in string[] systems) @safe pure
{
    string e = "let f = builtins.getFlake " ~ nixString(flakeRef) ~ "; in {\n";
    foreach (a; attrs)
    {
        e ~= "  " ~ nixString(a) ~ " = {";
        foreach (sys; systems)
            e ~= " " ~ nixString(sys) ~ " = f.packages." ~ attrComponent(sys) ~ "." ~ attrComponent(a) ~ ".outPath;";
        e ~= " };\n";
    }
    return e ~ "}\n";
}

///
@("pipelinePlan.outPathsExpression.shape")
@safe pure
unittest
{
    assert(outPathsExpression("git+file:///r", ["ui-shaders"], ["x86_64-linux", "aarch64-darwin"])
        == "let f = builtins.getFlake \"git+file:///r\"; in {\n  \"ui-shaders\" = { \"x86_64-linux\" = "
        ~ "f.packages.x86_64-linux.ui-shaders.outPath; \"aarch64-darwin\" = f.packages.aarch64-darwin.ui-shaders.outPath; };\n}\n");
}

/**
Which of `attrs` differ between systems, given each one's NAR hash per
system (`hashes[attr][system]`): a line per differing attribute naming each
system's hash, and a line per hash that is missing. Empty when all agree.
*/
string[] disagreements(in string[] attrs, in string[] systems, in string[string][string] hashes) @safe pure
{
    string[] lines;
    foreach (a; attrs)
    {
        string first;
        bool differs;
        string detail;
        foreach (sys; systems)
        {
            const h = a in hashes ? hashes[a].get(sys, null) : null;
            if (h is null)
            {
                lines ~= format("%s on %s: no narinfo in the cache", a, sys);
                continue;
            }
            detail ~= format(" %s=%s", sys, h);
            if (first is null)
                first = h;
            else if (h != first)
                differs = true;
        }
        if (differs)
            lines ~= a ~ " differs:" ~ detail;
    }
    return lines;
}

///
@("pipelinePlan.disagreements.namesEach")
@safe pure
unittest
{
    const string[string][string] same = ["s": ["a": "h1", "b": "h1"]];
    assert(disagreements(["s"], ["a", "b"], same).length == 0);
    const string[string][string] diff = ["s": ["a": "h1", "b": "h2"], "t": ["a": "h3"]];
    assert(disagreements(["s", "t"], ["a", "b"], diff) == ["s differs: a=h1 b=h2", "t on b: no narinfo in the cache"]);
}

/**
`ci pipeline compare`: the NAR hash of each of `attrs` on every one of
`systems`, as the configuration's first default cache reports it, must be
the same on every system (pipeline CIP24). Nothing is downloaded.
*/
auto runPipelineCompare(in string[] attrs, in string[] systems)
{
    import std.net.curl : HTTP;
    import std.stdio : writeln;
    import sparkles.build_primitives.content_addressing.narinfo : parseNarInfo;
    import sparkles.core_cli.args : failRun, ranOk;
    import sparkles.core_cli.process_utils : runCaptured;
    import commands.files : detectRepoRoot;
    import placements_run : loadPlacements;

    const repoRoot = detectRepoRoot();
    if (repoRoot is null)
        return failRun("Could not detect repository root");
    auto loaded = loadPlacements(repoRoot);
    if (loaded.hasError)
        return failRun(loaded.error);
    const config = loaded.value;
    if (!config.defaultCaches.length)
        return failRun("ci/pipeline.json names no default cache to read NAR hashes from");
    const cache = config.caches.filter!(c => c.id == config.defaultCaches[0]).front;

    const evaluated = runCaptured(evalArgs(outPathsExpression("git+file://" ~ repoRoot, attrs, systems)),
        workDir: repoRoot);
    if (!evaluated.succeeded)
        return failRun("evaluating the out paths failed: " ~ lastErrorLine(evaluated.stderr));
    JSONValue paths;
    try
        paths = parseJSON(evaluated.stdout);
    catch (JSONException e)
        return failRun("the out paths are not JSON: " ~ e.msg);

    string[string][string] hashes;
    foreach (a; attrs)
        foreach (sys; systems)
        {
            const outPath = (() @trusted => paths[a][sys].str)();
            const url = narinfoUrl(cache.url, outPath);
            string text;
            try
            {
                auto http = HTTP(url);
                http.addRequestHeader("User-Agent", "sparkles-ci-pipeline-compare");
                ubyte[] received;
                http.onReceive = (ubyte[] data) { received ~= data; return data.length; };
                http.perform();
                if (http.statusLine.code != 200)
                    continue;
                text = cast(string) received.idup;
            }
            catch (Exception e)
                return failRun(format("asking %s for %s failed: %s", cache.id, url, e.msg));
            auto info = parseNarInfo(text);
            if (info.hasError)
                return failRun(format("%s's narinfo for %s on %s: %s", cache.id, a, sys, info.error));
            import std.array : appender;

            auto w = appender!string;
            info.value.narHash.toString(w);
            hashes[a][sys] = w[];
            writeln(format("%s %s %s", a, sys, w[]));
        }
    const lines = disagreements(attrs, systems, hashes);
    if (lines.length)
        return failRun("the outputs differ between systems or are not cached:\n  " ~ lines.join("\n  "));
    return ranOk();
}
