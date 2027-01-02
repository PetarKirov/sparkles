/++
Partitioning work into the jobs of a CI run
([pipeline SPEC §3–§4](../../../../../../docs/specs/ci/pipeline/SPEC.md)):
packing weighted items into a fixed number of shards, packing them into as
many jobs as a per-job budget needs, and the provider-neutral plan document
that lists the jobs and every item left out, with its reason.

Everything here is pure and names no repository, package, runner or cache
(CIP2): the caller supplies the items, their weights and the job vocabulary.
Every ordering is total, so the same inputs give the same partition and a
byte-identical plan (CIP5).
+/
module sparkles.build_primitives.task.partition;

import std.algorithm.iteration : filter, map;
import std.algorithm.sorting : sort;
import std.array : array;
import std.range : iota;
import std.conv : ConvException, to;
import std.format : format;
import std.json : JSONOptions, JSONValue;
import std.string : indexOf;

import sparkles.base.expected : Expected, err, ok;

/**
The median of `samples`, the mean of the middle two for an even count, in
the samples' integer unit. `samples` is left unchanged.
*/
ulong median(in ulong[] samples) @safe pure nothrow
in (samples.length > 0)
{
    auto sorted = samples.dup.sort;
    const n = sorted.length;
    return n % 2 ? sorted[n / 2] : sorted[n / 2 - 1] / 2 + sorted[n / 2] / 2
        + (sorted[n / 2 - 1] % 2 + sorted[n / 2] % 2) / 2;
}

///
@("partition.median.oddAndEven")
@safe pure nothrow
unittest
{
    assert(median([5]) == 5);
    assert(median([9, 1, 5]) == 5);
    assert(median([1, 4, 2, 10]) == 3);
    assert(median([ulong.max, ulong.max]) == ulong.max, "no overflow");
}

/// The weight of an item that has no recorded weight.
enum ulong unrecorded = ulong.max;

/**
Partition `items` into `shards` lists: longest first, each onto the
least-loaded shard, ties going to the lower-numbered shard and, between
equal weights, to the earlier name. An unrecorded item ($(LREF unrecorded))
weighs the median of the recorded ones, or 1 when none is recorded. Each
shard's list comes out in name order.
*/
string[][] pack(in string[] items, in ulong[string] weights, uint shards) @safe pure
in (shards > 0)
{
    auto recorded = items.map!(p => weights.get(p, unrecorded)).filter!(w => w != unrecorded).array;
    const fallback = recorded.length ? median(recorded) : 1;
    ulong weightOf(string p) @safe pure
    {
        const w = weights.get(p, unrecorded);
        return w == unrecorded ? fallback : w;
    }

    auto order = items.dup.sort!((a, b) => weightOf(a) > weightOf(b) || (weightOf(a) == weightOf(b) && a < b)).release;
    auto load = new ulong[](shards);
    auto members = new string[][](shards);
    foreach (p; order)
    {
        size_t best;
        foreach (i; 1 .. shards)
            if (load[i] < load[best])
                best = i;
        load[best] += weightOf(p);
        members[best] ~= p;
    }
    foreach (ref m; members)
        m.sort();
    return members;
}

///
@("partition.pack.longestFirstAndDeterministic")
@safe pure
unittest
{
    const weights = ["a": 50UL, "b": 30, "c": 20, "d": 10, "e": unrecorded];
    const shards = pack(["e", "d", "c", "b", "a"], weights, 2);
    // "e" weighs 25, the median of 50, 30, 20 and 10: a → 0, b → 1, e → 1, c → 0, d → 1.
    assert(shards == [["a", "c"], ["b", "d", "e"]]);
    assert(pack(["e", "d", "c", "b", "a"], weights, 2) == pack(["a", "b", "c", "d", "e"], weights, 2),
        "the input order does not matter");
    assert(pack(["x", "y", "z"], null, 3) == [["x"], ["y"], ["z"]], "no records: equal weights");
    assert(pack(["x"], null, 2) == [["x"], []], "a shard may be empty");
}

/// The result of $(LREF packByBudget).
struct BudgetPacking
{
    string[][] jobs; /// Each job's items, in name order.
    string[] overBudget; /// Items whose own weight exceeds the budget, in name order.
}

/**
Pack `items` into jobs of about `budget` weight each: the total weight of the
items that fit, divided by `target` (the budget, when 0) and rounded up, at
least one job and at most `maxJobs`, filled as $(LREF pack) fills shards. An unrecorded item weighs
`defaultWeight`; an item heavier than the budget goes to `overBudget` and into
no job. No items, no jobs.
*/
BudgetPacking packByBudget(in string[] items, in ulong[string] weights, ulong budget, ulong defaultWeight,
    uint maxJobs, ulong target = 0) @safe pure
in (budget > 0 && maxJobs > 0)
{
    ulong weightOf(string p) @safe pure
    {
        const w = weights.get(p, unrecorded);
        return w == unrecorded ? defaultWeight : w;
    }

    BudgetPacking result;
    string[] fitting;
    ulong total;
    foreach (p; items)
    {
        if (weightOf(p) > budget)
            result.overBudget ~= p;
        else
        {
            fitting ~= p;
            total += weightOf(p);
        }
    }
    result.overBudget.sort();
    if (fitting.length == 0)
        return result;
    ulong[string] resolved;
    foreach (p; fitting)
        resolved[p] = weightOf(p);
    const each = target ? target : budget;
    const wanted = (total + each - 1) / each;
    const n = cast(uint) (wanted < 1 ? 1 : wanted > maxJobs ? maxJobs : wanted);
    foreach (job; pack(fitting, resolved, n))
        if (job.length)
            result.jobs ~= job;
    return result;
}

///
@("partition.packByBudget.jobsFromTotal")
@safe pure
unittest
{
    const weights = ["a": 40UL, "b": 30, "c": 20, "d": 20, "huge": 500];
    // 40 + 30 + 20 + 20 + 15 (new, the default) = 125 → 3 jobs of a 60 budget.
    const p = packByBudget(["d", "c", "b", "a", "huge", "new"], weights, 60, 15, 8);
    assert(p.jobs == [["a"], ["b", "new"], ["c", "d"]]);
    assert(p.overBudget == ["huge"]);
    assert(packByBudget(["d", "c", "b", "a", "new"], weights, 60, 15, 2).jobs.length == 2, "capped");
    assert(packByBudget(["a", "b"], weights, 60, 15, 8) == packByBudget(["b", "a"], weights, 60, 15, 8));
    assert(packByBudget([], weights, 60, 15, 8).jobs.length == 0);
    // A target below the budget makes shorter jobs and leaves nothing more out.
    const t = packByBudget(["d", "c", "b", "a", "huge", "new"], weights, 60, 15, 8, 30);
    assert(t.jobs.length == 5 && t.jobs[0] == ["a"] && t.overBudget == ["huge"]);
}

/// `K/N`, 1-based, as a shard option takes it.
Expected!(uint[2], string) parseShard(string text) @safe pure
{
    const slash = text.indexOf('/');
    if (slash <= 0 || slash == text.length - 1)
        return err!(uint[2])("--shard takes K/N, such as 2/3: " ~ text);
    uint k, n;
    try
    {
        k = text[0 .. slash].to!uint;
        n = text[slash + 1 .. $].to!uint;
    }
    catch (ConvException)
        return err!(uint[2])("--shard takes K/N, such as 2/3: " ~ text);
    if (n == 0 || k == 0 || k > n)
        return err!(uint[2])(format("--shard %s: K must be between 1 and N", text));
    return ok(cast(uint[2])[k, n]);
}

///
@("partition.parseShard.bounds")
@safe pure
unittest
{
    assert(parseShard("2/3").value == [2, 3]);
    assert(parseShard("1/1").value == [1, 1]);
    assert(parseShard("0/3").hasError);
    assert(parseShard("4/3").hasError);
    assert(parseShard("2").hasError);
    assert(parseShard("a/b").hasError);
}

/// Why the plan left an item out (CIP6).
enum SkipReason : ubyte
{
    cached, /// Every required cache holds it.
    placement, /// Another placement runs it.
    platform, /// No job of its system runs.
    overBudget, /// It, or an output its closure needs, exceeds a job's budget.
}

/// The wire name of a skip reason.
string wireName(SkipReason r) @safe pure nothrow @nogc
{
    final switch (r)
    {
        case SkipReason.cached: return "cached";
        case SkipReason.placement: return "placement";
        case SkipReason.platform: return "platform";
        case SkipReason.overBudget: return "over budget";
    }
}

/// One job of a plan.
struct PlanJob
{
    string group; /// The provider job it belongs to: `test`, `build`, `bootstrap`, …
    string id; /// Unique within the group: `x86_64-linux-ldc2 1/2`, `x86_64-linux 1`, …
    string system; ///
    string runner; /// The runner class, as the configuration names it.
    uint timeoutMinutes; ///
    string[] items; /// What it runs: packages, attribute paths, …
    string[string] facts; /// Group-specific members a renderer passes on (`compiler`, `shard`, …).
}

/// One item the plan left out.
struct PlanSkip
{
    string item; ///
    string system; ///
    SkipReason reason; ///
    string detail; /// The caches that hold it, the command that builds it, …
}

/// A plan (pipeline SPEC §1, CIP6).
struct Plan
{
    string historyTip; /// The `refs/perf/data` commit the plan packed from (CIP4).
    bool canPush; /// False when the run has no credentials for a required cache (CIP19).
    PlanJob[] jobs; ///
    PlanSkip[] skipped; ///
    string[] degradations; /// What the plan could not establish, such as an unreachable cache.

    /// The jobs of `group`, in plan order.
    auto groupJobs(string group) const @safe pure nothrow => jobs.filter!(j => j.group == group);
}

/// The plan as JSON, its members and arrays in a fixed order (CIP5).
string toJson(const Plan plan) @safe
{
    auto jobOrder = iota(plan.jobs.length).array.sort!((x, y) => plan.jobs[x].group < plan.jobs[y].group
        || (plan.jobs[x].group == plan.jobs[y].group && plan.jobs[x].id < plan.jobs[y].id)).release;
    auto skipped = plan.skipped.dup.sort!((a, b) => a.system < b.system
        || (a.system == b.system && a.item < b.item)).release;

    JSONValue[] jobValues;
    foreach (i; jobOrder)
    {
        const job = &plan.jobs[i];
        JSONValue[string] facts;
        foreach (k, v; job.facts)
            facts[k] = JSONValue(v);
        jobValues ~= JSONValue([
            "group": JSONValue(job.group),
            "id": JSONValue(job.id),
            "system": JSONValue(job.system),
            "runner": JSONValue(job.runner),
            "timeoutMinutes": JSONValue(job.timeoutMinutes),
            "items": JSONValue(job.items.dup),
            "facts": JSONValue(facts),
        ]);
    }
    JSONValue[] skipValues;
    foreach (s; skipped)
        skipValues ~= JSONValue([
            "item": JSONValue(s.item),
            "system": JSONValue(s.system),
            "reason": JSONValue(wireName(s.reason)),
            "detail": JSONValue(s.detail),
        ]);
    JSONValue root = [
        "schema": JSONValue("sparkles.ci.plan"),
        "version": JSONValue(1),
        "historyTip": JSONValue(plan.historyTip),
        "canPush": JSONValue(plan.canPush),
        "jobs": JSONValue(jobValues),
        "skipped": JSONValue(skipValues),
        "degradations": JSONValue(plan.degradations.dup.sort.release),
    ];
    // std.json orders an object's members by name, so the text is canonical.
    return root.toString(JSONOptions.doNotEscapeSlashes);
}

///
@("partition.toJson.canonical")
@safe
unittest
{
    Plan a;
    a.historyTip = "abc";
    a.canPush = true;
    a.jobs = [
        PlanJob("test", "x 2/2", "x86_64-linux", "linux", 60, ["ui"]),
        PlanJob("build", "x86_64-linux 1", "x86_64-linux", "linux", 90, ["hue"], ["installables": ".#hue"]),
        PlanJob("test", "x 1/2", "x86_64-linux", "linux", 60, ["base"]),
    ];
    a.skipped = [PlanSkip("fsx", "x86_64-linux", SkipReason.cached, "r2")];
    Plan b = a;
    b.jobs = [a.jobs[2], a.jobs[0], a.jobs[1]];
    assert(toJson(a) == toJson(b), "the input order does not matter");
    assert(toJson(a) == `{"canPush":true,"degradations":[],"historyTip":"abc","jobs":[`
        ~ `{"facts":{"installables":".#hue"},"group":"build","id":"x86_64-linux 1","items":["hue"],`
        ~ `"runner":"linux","system":"x86_64-linux","timeoutMinutes":90},`
        ~ `{"facts":{},"group":"test","id":"x 1/2","items":["base"],"runner":"linux","system":"x86_64-linux",`
        ~ `"timeoutMinutes":60},`
        ~ `{"facts":{},"group":"test","id":"x 2/2","items":["ui"],"runner":"linux","system":"x86_64-linux",`
        ~ `"timeoutMinutes":60}],"schema":"sparkles.ci.plan",`
        ~ `"skipped":[{"detail":"r2","item":"fsx","reason":"cached","system":"x86_64-linux"}],"version":1}`);
}
