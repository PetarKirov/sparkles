/++
Placements: where CI runs a test mode, in how many shards, and which packages
each shard runs (CIC14, before `ci pipeline`: PLAN M3a).

`ci/pipeline.json` declares each placement. A placement's shards are packed
longest first by the median `task.wall` of each package's last five recorded
runs on that placement, read from `refs/perf/data` (OD21). A package with no
record takes the median of the placement's recorded packages, so a new one is
neither free nor dominant. Every input that decides the packing is ordered, so
every shard of a run, packing on its own, arrives at the same partition.

This module is the pure half: the file, the medians, the packing. Reading the
history lives in `perf_history`.
+/
module placements;

import std.algorithm.searching : canFind, startsWith;
import sparkles.base.text.case_text : asciiLower;
import std.array : array;
import std.format : format;
import std.json : JSONException, JSONType, JSONValue, parseJSON;

import sparkles.base.expected : Expected, err, ok;

public import sparkles.build_primitives.task.partition : median, pack, parseShard;

/// What a placement runs: the `ci` test mode, and the task-id mode it records.
enum PlacementMode : ubyte
{
    test, /// `ci test`; tasks `test:<package>:unittest:<leg>`
    sanitize, /// `ci test --sanitize address`; tasks `test:<package>:sanitize:<leg>`
    extracted, /// `ci test --special-modes all`; tasks `test:<package>:betterc|wasm:<leg>`
}

/// One placement of `ci/pipeline.json`.
struct Placement
{
    string name; /// `x86_64-linux-ldc2`: also the `placement` fact of its records
    string system; /// The Nix system it runs on.
    string compiler; /// `$DC` for its tests.
    PlacementMode mode;
    uint shards;
    uint timeoutMinutes;
    string[string] runners; /// Runner label per CI provider (`github`, `circleci`).
    /// Which `ci test` legs run (`ci` CIC11): `-t 1`, on each worker's main
    /// thread, and `-t N`. Default: the parallel leg alone (OD22).
    bool serialLeg;
    /// ditto
    bool parallelLeg = true;
    /// Whether the placement builds with `-cov` and reports coverage: one
    /// placement does (OD22).
    bool coverage;
    /// Whether its parallel leg also runs the `@slow` tests of the packages
    /// its shards hold, rather than a slow job of its own (pipeline P11).
    bool slow;
}

/**
One leg of GitHub's `platform` job, whose matrix `ci fix workflow-matrices`
writes from these (ci task-DAG M13): its system, compiler, runner label and
time limit.
*/
struct PlatformLeg
{
    string system;         ///
    string compiler;       /// the matrix's `DC`
    string runner;         /// the GitHub runner label
    uint timeoutMinutes;   ///
    uint shards = 1;       /// the legs it is split into, each told its `shard`, K/N
}


/// A binary cache the pipeline asks for narinfo and pushes to (pipeline CIP1, CIP7).
struct CacheSpec
{
    string id; /// The name targets require it by: `r2`.
    string url; /// Its narinfo base URL, with no trailing slash.
    string push; /// How a build job pushes to it: `r2`, `cachix`, or empty for read-only.
}

/// How a Nix target is planned: as one output, or member by member (CIP8).
enum Members : ubyte
{
    none, /// The attribute is one output.
    entries, /// Each value of the attribute's `entries` set (a `linkFarm`).
    attrs, /// Each value of the attribute set itself.
    recurse, /// Every derivation reachable through sets with `recurseForDerivations`.
}

/// A flake attribute CI must have built (pipeline §4).
struct NixTarget
{
    string name; /// Unique: names the target in plans, records and costs.
    string attr; /// Its flake attribute path, `{system}` standing for the system.
    string[] systems; ///
    Members members; ///
    string[] caches; /// The caches it requires; empty means the configuration's default.
    /// The group whose evaluation it shares, and whose reads key the cached
    /// evaluation (pipeline CPD13): a target that reads the whole repository
    /// belongs in a group of its own.
    string evalGroup = "default";

    /// The attribute path for `system`.
    string attrFor(string system) const @safe pure
    {
        import std.array : replace;

        return attr.replace("{system}", system);
    }
}

/// Where a system's build jobs run, and what one may do (pipeline CIP1, CIP10).
struct Builder
{
    string system; ///
    string[string] runners; /// Runner label per CI provider.
    uint maxBuildJobs = 4; /// The most build jobs a run starts for this system.
    uint maxParallelBuilds = 1; /// The most outputs a build job builds at once.
    uint timeoutMinutes = 90; ///
    /// The memory a build job's outputs may claim together (CIP29); 0: unbounded.
    uint memoryGiB;
    /// How long a build job should take by the recorded durations (CIP10); 0:
    /// as long as the budget allows.
    uint targetMinutes;
}

/// What an output's build claims when `buildMemoryGiB` does not name it: most
/// peak below 4.5 GiB on a runner, the system's own 1.5 included.
enum uint defaultBuildMemoryGiB = 4;

/// The per-job build budget and the weight of an unrecorded build (CIP10).
struct Budgets
{
    uint buildJobMinutes = 45; ///
    uint defaultBuildMinutes = 5; ///
}

/// The thresholds of an under-utilization finding (CIP22).
struct Utilization
{
    uint minStepMinutes = 5; ///
    uint minCpuPercent = 50; ///
    uint maxIdlePercent = 50; ///
}

/// The pipeline configuration, `ci/pipeline.json` (pipeline CIP1).
struct Placements
{
    Placement[] placements;
    /// GitHub's `platform` job's legs, in the matrix's order (M13).
    PlatformLeg[] platforms;
    /// Each CircleCI job's `parallelism`, by job name (M13).
    uint[string] circleciParallelism;
    /// The minutes a toolchain pin build may take in a CI job before the build
    /// plan leaves it to a developer host (toolchain TC23).
    uint pinBuildBudgetMinutes = 300;
    CacheSpec[] caches; ///
    string[] defaultCaches; /// The caches a target requires when it names none.
    NixTarget[] nixTargets; ///
    Builder[] builders; ///
    /// What an output's build is measured to hold at its peak, where that is
    /// above `defaultBuildMemoryGiB` (CIP29).
    uint[string] buildMemoryGiB;
    /// Outputs built in one job, for what their derivations share (CIP29).
    string[][] buildTogether;
    Budgets budgets; ///
    Utilization utilization; ///

    /// What building `item` claims, in GiB (CIP29).
    uint buildMemoryOf(string item) const @safe pure nothrow
    {
        const claim = item in buildMemoryGiB;
        return claim ? *claim : defaultBuildMemoryGiB;
    }

    /// The builder of `system`, or null.
    const(Builder)* builderOf(string system) const @safe pure nothrow
    {
        foreach (ref b; builders)
            if (b.system == system)
                return &b;
        return null;
    }

    /// The caches `target` requires.
    const(string)[] requiredCaches(const NixTarget target) const @safe pure nothrow =>
        target.caches.length ? target.caches : defaultCaches;

    /// The placement called `name`, or null.
    const(Placement)* find(string name) const @safe pure nothrow
    {
        foreach (ref p; placements)
            if (p.name == name)
                return &p;
        return null;
    }
}

private PlacementMode modeOf(string text, out bool known) @safe pure nothrow @nogc
{
    known = true;
    switch (text)
    {
        case "test": return PlacementMode.test;
        case "sanitize": return PlacementMode.sanitize;
        case "extracted": return PlacementMode.extracted;
        default:
            known = false;
            return PlacementMode.test;
    }
}

/**
`ci/pipeline.json`: `{"schema": "sparkles.ci.pipeline", "version": 1,
"placements": [ … ]}`. Every member of a placement is required, names are
unique, and a shard count is between 1 and 16.
*/
Expected!(Placements, string) parsePlacements(string json) @safe
{
    JSONValue root;
    try
        root = parseJSON(json);
    catch (JSONException e)
        return err!Placements("the placements are not JSON: " ~ e.msg);
    if (root.type != JSONType.object || "schema" !in root || root["schema"].type != JSONType.string
        || root["schema"].str != "sparkles.ci.pipeline")
        return err!Placements(`the placements file needs "schema": "sparkles.ci.pipeline"`);
    if ("version" !in root || root["version"].type != JSONType.integer || root["version"].integer != 1)
        return err!Placements("the placements file's version must be 1");
    if ("placements" !in root || root["placements"].type != JSONType.array)
        return err!Placements("placements is not an array");

    Placements parsed;
    foreach (entry; (() @trusted => root["placements"].array)())
    {
        static bool isString(const JSONValue v, string key) @safe =>
            key in v && v[key].type == JSONType.string && v[key].str.length > 0;
        static bool isCount(const JSONValue v, string key) @safe =>
            key in v && v[key].type == JSONType.integer && v[key].integer > 0;

        if (entry.type != JSONType.object || !isString(entry, "name"))
            return err!Placements("a placement has no name");
        const name = entry["name"].str;
        foreach (key; ["system", "compiler", "mode"])
            if (!isString(entry, key))
                return err!Placements(format("placement %s has no %s", name, key));
        foreach (key; ["shards", "timeoutMinutes"])
            if (!isCount(entry, key))
                return err!Placements(format("placement %s needs a positive %s", name, key));
        if (entry["shards"].integer > 16)
            return err!Placements(format("placement %s asks for more than 16 shards", name));
        bool known;
        const mode = modeOf(entry["mode"].str, known);
        if (!known)
            return err!Placements(format("placement %s has an unknown mode %s", name, entry["mode"].str));
        if ("runners" !in entry || entry["runners"].type != JSONType.object)
            return err!Placements(format("placement %s has no runners", name));
        string[string] runners;
        foreach (provider, label; (() @trusted => entry["runners"].object)())
        {
            if (label.type != JSONType.string || label.str.length == 0)
                return err!Placements(format("placement %s's %s runner is not a label", name, provider));
            runners[provider] = label.str;
        }
        if (parsed.find(name) !is null)
            return err!Placements("two placements are called " ~ name);
        bool serialLeg, parallelLeg = true, coverage;
        if ("legs" in entry)
        {
            if (entry["legs"].type != JSONType.array || (() @trusted => entry["legs"].array.length)() == 0)
                return err!Placements(format("placement %s's legs must be a non-empty list", name));
            parallelLeg = false;
            foreach (leg; (() @trusted => entry["legs"].array)())
            {
                if (leg.type == JSONType.string && leg.str == "serial")
                    serialLeg = true;
                else if (leg.type == JSONType.string && leg.str == "parallel")
                    parallelLeg = true;
                else
                    return err!Placements(format("placement %s has an unknown leg; legs are serial and parallel", name));
            }
        }
        if ("coverage" in entry)
        {
            if (entry["coverage"].type != JSONType.true_ && entry["coverage"].type != JSONType.false_)
                return err!Placements(format("placement %s's coverage must be true or false", name));
            coverage = entry["coverage"].type == JSONType.true_;
        }
        bool slow;
        if ("slow" in entry)
        {
            if (entry["slow"].type != JSONType.true_ && entry["slow"].type != JSONType.false_)
                return err!Placements(format("placement %s's slow must be true or false", name));
            slow = entry["slow"].type == JSONType.true_;
        }
        parsed.placements ~= Placement(name, entry["system"].str, entry["compiler"].str, mode,
            cast(uint) entry["shards"].integer, cast(uint) entry["timeoutMinutes"].integer, runners,
            serialLeg, parallelLeg, coverage, slow);
    }
    if ("pinBuildBudgetMinutes" in root)
    {
        const budget = root["pinBuildBudgetMinutes"];
        if (budget.type != JSONType.integer || budget.integer <= 0 || budget.integer >= 360)
            return err!Placements("pinBuildBudgetMinutes must be between 1 and 359");
        parsed.pinBuildBudgetMinutes = cast(uint) budget.integer;
    }
    if ("platforms" in root)
    {
        if (root["platforms"].type != JSONType.array)
            return err!Placements("platforms is not an array");
        foreach (leg; (() @trusted => root["platforms"].array)())
        {
            if (leg.type != JSONType.object)
                return err!Placements("a platform leg is not an object");
            // Plain words only: the values are written into YAML unquoted.
            static bool plain(string s) @safe pure nothrow
            {
                foreach (c; s)
                    if (!(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
                            || c == '-' || c == '_' || c == '.'))
                        return false;
                // Nor a word YAML reads as a boolean, null or number.
                static immutable typed = ["true", "false", "yes", "no", "on", "off", "null", "y", "n"];
                bool digits = true;
                foreach (c; s)
                    digits &= c >= '0' && c <= '9' || c == '.';
                return s.length > 0 && !digits && !typed.canFind(s.asciiLower);
            }
            foreach (key; ["system", "compiler", "runner"])
                if (key !in leg || leg[key].type != JSONType.string || !plain(leg[key].str))
                    return err!Placements("a platform leg's " ~ key ~ " must be a plain label");
            if ("timeoutMinutes" !in leg || leg["timeoutMinutes"].type != JSONType.integer
                    || leg["timeoutMinutes"].integer <= 0 || leg["timeoutMinutes"].integer > 360)
                return err!Placements("a platform leg's timeoutMinutes must be between 1 and 360");
            if ("shards" in leg && (leg["shards"].type != JSONType.integer
                    || leg["shards"].integer <= 0 || leg["shards"].integer > 16))
                return err!Placements("a platform leg's shards must be between 1 and 16");
            parsed.platforms ~= PlatformLeg(leg["system"].str, leg["compiler"].str, leg["runner"].str,
                cast(uint) leg["timeoutMinutes"].integer,
                "shards" in leg ? cast(uint) leg["shards"].integer : 1);
        }
    }
    if ("circleciParallelism" in root)
    {
        if (root["circleciParallelism"].type != JSONType.object)
            return err!Placements("circleciParallelism is not an object");
        foreach (job, nodes; (() @trusted => root["circleciParallelism"].object)())
        {
            if (nodes.type != JSONType.integer || nodes.integer <= 0 || nodes.integer > 16)
                return err!Placements("circleciParallelism of " ~ job ~ " must be between 1 and 16");
            parsed.circleciParallelism[job] = cast(uint) nodes.integer;
        }
    }
    if (auto failure = parsePipelineSections(root, parsed))
        return err!Placements(failure);
    if (parsed.placements.length == 0)
        return err!Placements("the placements file declares no placement");
    return ok(parsed);
}

/// The sections beside the placements: caches, builders, Nix targets,
/// budgets and utilization. Null on success, else what is wrong.
private string parsePipelineSections(const JSONValue root, ref Placements parsed) @trusted
{
    static bool str(const JSONValue v, string key) => key in v && v[key].type == JSONType.string
        && v[key].str.length > 0;
    static long count(const JSONValue v, string key, long fallback, ref bool bad)
    {
        if (key !in v)
            return fallback;
        if (v[key].type != JSONType.integer || v[key].integer <= 0)
        {
            bad = true;
            return fallback;
        }
        return v[key].integer;
    }
    static string[] strings(const JSONValue v, out bool bad)
    {
        string[] r;
        if (v.type != JSONType.array)
        {
            bad = true;
            return r;
        }
        foreach (x; v.array)
        {
            if (x.type != JSONType.string || x.str.length == 0)
            {
                bad = true;
                return r;
            }
            r ~= x.str;
        }
        return r;
    }

    if ("caches" in root)
    {
        if (root["caches"].type != JSONType.array)
            return "caches is not an array";
        foreach (c; root["caches"].array)
        {
            if (c.type != JSONType.object || !str(c, "id") || !str(c, "url"))
                return "a cache needs an id and a url";
            if (parsed.caches.canFind!(x => x.id == c["id"].str))
                return "two caches are called " ~ c["id"].str;
            const url = c["url"].str;
            if (!url.startsWith("https://") && !url.startsWith("http://") || url[$ - 1] == '/')
                return "cache " ~ c["id"].str ~ "'s url must be http(s) with no trailing slash";
            parsed.caches ~= CacheSpec(c["id"].str, url, str(c, "push") ? c["push"].str : null);
        }
    }
    bool bad;
    if ("defaultCaches" in root)
    {
        parsed.defaultCaches = strings(root["defaultCaches"], bad);
        if (bad)
            return "defaultCaches must be a list of cache ids";
    }
    foreach (id; parsed.defaultCaches)
        if (!parsed.caches.canFind!(c => c.id == id))
            return "defaultCaches names an unknown cache " ~ id;

    if ("builders" in root)
    {
        if (root["builders"].type != JSONType.array)
            return "builders is not an array";
        foreach (b; root["builders"].array)
        {
            if (b.type != JSONType.object || !str(b, "system"))
                return "a builder needs a system";
            Builder builder;
            builder.system = b["system"].str;
            if (parsed.builderOf(builder.system) !is null)
                return "two builders for " ~ builder.system;
            if ("runners" !in b || b["runners"].type != JSONType.object)
                return "builder " ~ builder.system ~ " has no runners";
            foreach (provider, label; b["runners"].object)
            {
                if (label.type != JSONType.string || label.str.length == 0)
                    return "builder " ~ builder.system ~ "'s " ~ provider ~ " runner is not a label";
                builder.runners[provider] = label.str;
            }
            builder.maxBuildJobs = cast(uint) count(b, "maxBuildJobs", builder.maxBuildJobs, bad);
            builder.maxParallelBuilds = cast(uint) count(b, "maxParallelBuilds", builder.maxParallelBuilds, bad);
            builder.memoryGiB = cast(uint) count(b, "memoryGiB", builder.memoryGiB, bad);
            builder.targetMinutes = cast(uint) count(b, "targetMinutes", builder.targetMinutes, bad);
            builder.timeoutMinutes = cast(uint) count(b, "timeoutMinutes", builder.timeoutMinutes, bad);
            if (bad || builder.timeoutMinutes > 360 || builder.maxBuildJobs > 16)
                return "builder " ~ builder.system
                    ~ " needs positive limits: maxBuildJobs at most 16, timeoutMinutes at most 360";
            parsed.builders ~= builder;
        }
    }

    if ("buildMemoryGiB" in root)
    {
        if (root["buildMemoryGiB"].type != JSONType.object)
            return "buildMemoryGiB is not an object";
        foreach (item, _; root["buildMemoryGiB"].object)
            parsed.buildMemoryGiB[item] = cast(uint) count(root["buildMemoryGiB"], item, 0, bad);
        if (bad)
            return "buildMemoryGiB must hold positive numbers";
    }
    if ("buildTogether" in root)
    {
        if (root["buildTogether"].type != JSONType.array)
            return "buildTogether is not an array";
        foreach (group; root["buildTogether"].array)
        {
            parsed.buildTogether ~= strings(group, bad);
            if (bad || parsed.buildTogether[$ - 1].length < 2)
                return "buildTogether must hold lists of two outputs or more";
        }
    }

    if ("nixTargets" in root)
    {
        if (root["nixTargets"].type != JSONType.array)
            return "nixTargets is not an array";
        foreach (t; root["nixTargets"].array)
        {
            if (t.type != JSONType.object || !str(t, "name") || !str(t, "attr"))
                return "a Nix target needs a name and an attr";
            NixTarget target;
            target.name = t["name"].str;
            target.attr = t["attr"].str;
            if (parsed.nixTargets.canFind!(x => x.name == target.name))
                return "two Nix targets are called " ~ target.name;
            foreach (c; target.attr)
                if (!(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'
                        || c == '-' || c == '_' || c == '.' || c == '{' || c == '}'))
                    return "Nix target " ~ target.name ~ "'s attr may hold only attribute names";
            if ("systems" !in t)
                return "Nix target " ~ target.name ~ " names no systems";
            target.systems = strings(t["systems"], bad);
            if (bad || target.systems.length == 0)
                return "Nix target " ~ target.name ~ "'s systems must be a non-empty list";
            foreach (system; target.systems)
                if (parsed.builderOf(system) is null)
                    return "Nix target " ~ target.name ~ " needs a builder for " ~ system;
            if ("members" in t)
            {
                if (t["members"].type != JSONType.string)
                    return "Nix target " ~ target.name ~ "'s members must be a string";
                switch (t["members"].str)
                {
                    case "entries": target.members = Members.entries; break;
                    case "attrs": target.members = Members.attrs; break;
                    case "recurse": target.members = Members.recurse; break;
                    default:
                        return "Nix target " ~ target.name ~ " has unknown members " ~ t["members"].str
                            ~ "; members are entries, attrs and recurse";
                }
            }
            if ("evalGroup" in t)
            {
                if (!str(t, "evalGroup"))
                    return "Nix target " ~ target.name ~ "'s evalGroup must be a name";
                target.evalGroup = t["evalGroup"].str;
            }
            if ("caches" in t)
            {
                target.caches = strings(t["caches"], bad);
                if (bad)
                    return "Nix target " ~ target.name ~ "'s caches must be a list of cache ids";
            }
            foreach (id; target.caches.length ? target.caches : parsed.defaultCaches)
                if (!parsed.caches.canFind!(c => c.id == id))
                    return "Nix target " ~ target.name ~ " requires an unknown cache " ~ id;
            if ((target.caches.length ? target.caches : parsed.defaultCaches).length == 0)
                return "Nix target " ~ target.name ~ " requires no cache, and there is no default";
            parsed.nixTargets ~= target;
        }
    }

    if ("budgets" in root)
    {
        const b = root["budgets"];
        if (b.type != JSONType.object)
            return "budgets is not an object";
        parsed.budgets.buildJobMinutes = cast(uint) count(b, "buildJobMinutes", parsed.budgets.buildJobMinutes, bad);
        parsed.budgets.defaultBuildMinutes = cast(uint) count(b, "defaultBuildMinutes",
            parsed.budgets.defaultBuildMinutes, bad);
        if (bad || parsed.budgets.buildJobMinutes >= 360)
            return "budgets must be positive minutes, buildJobMinutes below 360";
    }
    if ("utilization" in root)
    {
        const u = root["utilization"];
        if (u.type != JSONType.object)
            return "utilization is not an object";
        parsed.utilization.minStepMinutes = cast(uint) count(u, "minStepMinutes", parsed.utilization.minStepMinutes, bad);
        parsed.utilization.minCpuPercent = cast(uint) count(u, "minCpuPercent", parsed.utilization.minCpuPercent, bad);
        parsed.utilization.maxIdlePercent = cast(uint) count(u, "maxIdlePercent", parsed.utilization.maxIdlePercent, bad);
        if (bad || parsed.utilization.minCpuPercent > 100 || parsed.utilization.maxIdlePercent > 100)
            return "utilization's thresholds must be positive, the percentages at most 100";
    }
    return null;
}

@("placements.parsePlacements.strict")
@safe
unittest
{
    enum one = `{"name":"x86_64-linux-ldc2","system":"x86_64-linux","compiler":"ldc2","mode":"test",`
        ~ `"shards":2,"timeoutMinutes":120,"runners":{"github":"ubuntu-latest"}}`;
    const parsed = parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[` ~ one ~ `]}`);
    assert(parsed.hasValue);
    const p = parsed.value.find("x86_64-linux-ldc2");
    assert(p !is null && p.shards == 2 && p.mode == PlacementMode.test);
    assert(p.runners["github"] == "ubuntu-latest");

    assert(parsePlacements(`{"schema":"other","version":1,"placements":[]}`).hasError);
    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":2,"placements":[]}`).hasError);
    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[]}`).hasError,
        "no placement");
    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[`
        ~ one ~ "," ~ one ~ `]}`).hasError, "duplicate names");
    import std.array : replace;

    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[`
        ~ one.replace(`"shards":2`, `"shards":17`) ~ `]}`).hasError);
    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[`
        ~ one.replace(`"mode":"test"`, `"mode":"bench"`) ~ `]}`).hasError);

    // Legs and coverage: the parallel leg alone and no coverage unless asked.
    assert(!p.serialLeg && p.parallelLeg && !p.coverage);
    const both = parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[`
        ~ one.replace(`"shards":2`, `"shards":2,"legs":["serial","parallel"],"coverage":true`) ~ `]}`);
    assert(both.hasValue && both.value.placements[0].serialLeg && both.value.placements[0].coverage);
    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[`
        ~ one.replace(`"shards":2`, `"shards":2,"legs":["fast"]`) ~ `]}`).hasError);
    assert(parsePlacements(`{"schema":"sparkles.ci.pipeline","version":1,"placements":[`
        ~ one.replace(`"shards":2`, `"shards":2,"legs":[]`) ~ `]}`).hasError);
}

@("placements.parsePlacements.pipelineSections")
@safe
unittest
{
    import std.array : replace;

    enum one = `{"name":"p","system":"x86_64-linux","compiler":"ldc2","mode":"test",`
        ~ `"shards":1,"timeoutMinutes":60,"runners":{"github":"ubuntu-latest"}}`;
    enum base = `{"schema":"sparkles.ci.pipeline","version":1,"placements":[` ~ one ~ `],`
        ~ `"caches":[{"id":"r2","url":"https://r2.example","push":"r2"},{"id":"cx","url":"https://cx.example"}],`
        ~ `"defaultCaches":["r2"],`
        ~ `"builders":[{"system":"x86_64-linux","runners":{"github":"ubuntu-latest"},"maxBuildJobs":3,"targetMinutes":12}],`
        ~ `"nixTargets":[{"name":"desktop","attr":"packages.{system}.all-desktop","systems":["x86_64-linux"],`
        ~ `"members":"entries"},{"name":"lint","attr":"checks.{system}.lint","systems":["x86_64-linux"],`
        ~ `"caches":["r2","cx"]}],"budgets":{"buildJobMinutes":40},"utilization":{"minCpuPercent":40}}`;
    const parsed = parsePlacements(base);
    assert(parsed.hasValue, parsed.hasError ? parsed.error : "");
    const c = parsed.value;
    assert(c.caches.length == 2 && c.caches[1].push is null);
    assert(c.nixTargets[0].members == Members.entries && c.nixTargets[0].attrFor("aarch64-darwin")
        == "packages.aarch64-darwin.all-desktop");
    assert(c.requiredCaches(c.nixTargets[0]) == ["r2"] && c.requiredCaches(c.nixTargets[1]) == ["r2", "cx"]);
    assert(c.builderOf("x86_64-linux").maxBuildJobs == 3 && c.builderOf("x86_64-linux").maxParallelBuilds == 1);
    assert(c.builderOf("x86_64-linux").targetMinutes == 12);
    assert(c.budgets.buildJobMinutes == 40 && c.budgets.defaultBuildMinutes == 5);
    assert(c.utilization.minCpuPercent == 40 && c.utilization.minStepMinutes == 5);

    // CIP29: a builder's memory, the claims and the outputs built together.
    assert(c.builderOf("x86_64-linux").memoryGiB == 0 && c.buildMemoryOf("desktop/a") == defaultBuildMemoryGiB);
    string with_(string keys) => base.replace(`"defaultCaches"`, keys ~ `,"defaultCaches"`)
        .replace(`"maxBuildJobs":3`, `"maxBuildJobs":3,"memoryGiB":14`);
    const claims = parsePlacements(with_(`"buildMemoryGiB":{"desktop/a":9},"buildTogether":[["desktop/a","desktop/b"]]`));
    assert(claims.hasValue, claims.hasError ? claims.error : "");
    assert(claims.value.builderOf("x86_64-linux").memoryGiB == 14 && claims.value.buildMemoryOf("desktop/a") == 9);
    assert(claims.value.buildTogether == [["desktop/a", "desktop/b"]]);
    assert(parsePlacements(with_(`"buildMemoryGiB":{"desktop/a":0,"desktop/b":9}`)).hasError);
    assert(parsePlacements(with_(`"buildTogether":[["desktop/a"]]`)).hasError);

    assert(parsePlacements(base.replace(`"caches":["r2","cx"]`, `"caches":["nope"]`)).hasError, "unknown cache");
    assert(parsePlacements(base.replace(`"members":"entries"`, `"members":"all"`)).hasError);
    assert(parsePlacements(base.replace(`"systems":["x86_64-linux"],"members"`,
        `"systems":["aarch64-linux"],"members"`)).hasError, "no builder for the system");
    assert(parsePlacements(base.replace(`https://r2.example`, `https://r2.example/`)).hasError);
    assert(parsePlacements(base.replace(`packages.{system}`, `packages.{system} ; x`)).hasError);
}

/// How many of a package's most recent records its weight takes.
enum uint weightWindow = 5;

/**
A package's weight on a placement: per record, the sum of the `task.wall`
of its tasks (both test legs, every extracted mode), in nanoseconds;
then the median over its `weightWindow` most recent records that measured
it. `recordsNewestFirst` holds, per record, a map from task id to wall time.
Absent from every record: `ulong.max`, which `pack` resolves.
*/
ulong[string] packageWeights(in string[] packages, in ulong[string][] recordsNewestFirst,
    PlacementMode mode) @safe pure
{
    const prefixFor = (string pkg) => "test:" ~ pkg ~ ":";
    ulong[string] weights;
    foreach (pkg; packages)
    {
        ulong[] samples;
        foreach (record; recordsNewestFirst)
        {
            if (samples.length == weightWindow)
                break;
            ulong total;
            bool seen;
            foreach (id, wall; record)
                if (id.startsWith(prefixFor(pkg)) && modeMatches(id[prefixFor(pkg).length .. $], mode))
                {
                    total += wall;
                    seen = true;
                }
            if (seen)
                samples ~= total;
        }
        weights[pkg] = samples.length ? median(samples) : ulong.max;
    }
    return weights;
}

private bool modeMatches(string rest, PlacementMode mode) @safe pure nothrow @nogc
{
    final switch (mode)
    {
        case PlacementMode.test: return rest.startsWith("unittest:");
        case PlacementMode.sanitize: return rest.startsWith("sanitize:");
        case PlacementMode.extracted: return rest.startsWith("betterc:") || rest.startsWith("wasm:");
    }
}

@("placements.packageWeights.windowAndMode")
@safe pure
unittest
{
    // Newest first: six records of `base`; the oldest one falls outside the window.
    ulong[string][] records = [
        ["test:base:unittest:serial": 10, "test:base:unittest:parallel": 5, "test:base:sanitize:parallel": 99],
        ["test:base:unittest:serial": 20],
        ["test:ui:unittest:serial": 7],
        ["test:base:unittest:serial": 30],
        ["test:base:unittest:serial": 40],
        ["test:base:unittest:serial": 50],
        ["test:base:unittest:serial": 1_000],
    ];
    const weights = packageWeights(["base", "ui", "new"], records, PlacementMode.test);
    assert(weights["base"] == 30, "median of 15, 20, 30, 40, 50: legs summed, the sanitizer task left out");
    assert(weights["ui"] == 7);
    assert(weights["new"] == ulong.max, "never recorded");
    assert(packageWeights(["base"], records, PlacementMode.sanitize)["base"] == 99);
}
