/**
Static analysis and multi-query planning over compiled `DqlFilter` ASTs.

Enables staged-fetch consumers (such as `apps/repo-stats`) to:
$(UL
    $(LI extract tight integer lower bounds on a field across `&`/`|`/`!` for
        candidate-stage pushdown ($(LREF extractIntLowerBound));)
    $(LI determine whether a query (or every query in a batch) can be falsified
        using fields available at or before a given fetch stage
        ($(LREF canFalsifyAtStage));)
    $(LI plan a set of queries together ($(LREF MultiQueryPlan)) using 3-valued
        Kleene evaluation (`std.typecons.Ternary`) so expensive stages are only
        executed for records that still could match at least one query.)
)
*/
module sparkles.dql.plan;

import std.algorithm.comparison : max, min;
import std.math : ceil, floor, isFinite;
import std.sumtype : match;
import std.typecons : Ternary;

import sparkles.dql.ast;
import sparkles.dql.engine : DqlEngine;
import sparkles.dql.eval : evalDqlPartial;
import sparkles.dql.path : sameDqlPath;

@safe:

private bool pathMatchesAny(scope const(char)[] path, scope const(string)[] names) @safe pure nothrow @nogc
{
    foreach (name; names)
        if (sameDqlPath(path, name))
            return true;
    return false;
}

private bool extractNumericLower(in DqlValue target, DqlOp op, out long bound) @safe pure nothrow @nogc
{
    return target.match!((auto ref v) {
        alias V = typeof(v);
        static if (is(V == const(long)) || is(V == long))
        {
            if (op == DqlOp.gt)
            {
                bound = v == long.max ? long.max : v + 1;
                return true;
            }
            if (op == DqlOp.gte || op == DqlOp.eq)
            {
                bound = v;
                return true;
            }
            return false;
        }
        else static if (is(V == const(ulong)) || is(V == ulong))
        {
            const clamped = v > cast(ulong) long.max ? long.max : cast(long) v;
            if (op == DqlOp.gt)
            {
                bound = clamped == long.max ? long.max : clamped + 1;
                return true;
            }
            if (op == DqlOp.gte || op == DqlOp.eq)
            {
                bound = clamped;
                return true;
            }
            return false;
        }
        else static if (is(V == const(double)) || is(V == double))
        {
            if (!isFinite(v))
                return false;
            // Guard against undefined/wrapping double->long casts.
            enum double minLongD = -9223372036854775808.0; // -2^63
            enum double maxLongExclusiveD = 9223372036854775808.0; // 2^63
            if (op == DqlOp.gt)
            {
                const f = floor(v);
                if (f < minLongD)
                    return false;
                if (f >= maxLongExclusiveD - 1.0)
                {
                    bound = long.max;
                    return true;
                }
                const fl = cast(long) f;
                bound = fl == long.max ? long.max : fl + 1;
                return true;
            }
            if (op == DqlOp.gte || op == DqlOp.eq)
            {
                const c = ceil(v);
                if (c < minLongD)
                    return false;
                if (c >= maxLongExclusiveD)
                {
                    bound = long.max;
                    return true;
                }
                bound = cast(long) c;
                return true;
            }
            return false;
        }
        else
            return false;
    });
}

private long extractLowerNode(
    ref const DqlEngine engine,
    scope ref const DqlFilter filter,
    uint nodeIndex,
    scope const(string)[] names,
) @safe pure nothrow @nogc
{
    if (nodeIndex >= filter.nodes.length)
        return 0;
    const node = filter.nodes[nodeIndex];
    return node.payload.match!(
        (in ComparePayload cmp) {
            if (!pathMatchesAny(engine.textOf(cmp.path), names))
                return 0L;
            long b;
            return extractNumericLower(cmp.target, cmp.op, b) ? b : 0L;
        },
        (in BinaryPayload bin) {
            const l = extractLowerNode(engine, filter, bin.left, names);
            const r = extractLowerNode(engine, filter, bin.right, names);
            return node.kind == DqlNodeKind.and_ ? max(l, r) : min(l, r);
        },
        (in UnaryPayload un) {
            // Do not push down `!(x < N)` as `x >= N`: for nullable/absent
            // fields `null < N` is false, so `!(null < N)` is true.
            return 0L;
        },
        (_) => 0L,
    );
}

/**
Extracts a safe non-negative integer lower bound guaranteed by `filter` on
any of the field spellings in `names` (canonical path + aliases). Returns `0`
when the filter does not bound the field from below.
*/
long extractIntLowerBound(
    ref const DqlEngine engine,
    scope ref const DqlFilter filter,
    scope const(string)[] names...
) @safe pure nothrow @nogc
{
    if (filter.empty || names.length == 0)
        return 0;
    return max(0L, extractLowerNode(engine, filter, filter.rootIndex, names));
}

private bool canFalsifyNode(Stage, StageOf)(
    ref const DqlEngine engine,
    scope ref const DqlFilter filter,
    uint nodeIndex,
    scope StageOf stageOf,
    Stage maxStage,
)
{
    if (nodeIndex >= filter.nodes.length)
        return false;
    const node = filter.nodes[nodeIndex];
    return node.payload.match!(
        (in ComparePayload cmp) => stageOf(engine.textOf(cmp.path)) <= maxStage,
        (in RegexPayload reg) => stageOf(engine.textOf(reg.path)) <= maxStage,
        (in GlobPayload glb) => stageOf(engine.textOf(glb.path)) <= maxStage,
        (in FuzzyPayload fz) => stageOf(engine.textOf(fz.path)) <= maxStage,
        (in NullCheckPayload nc) => stageOf(engine.textOf(nc.path)) <= maxStage,
        (in BinaryPayload bin) => node.kind == DqlNodeKind.and_
            ? (canFalsifyNode(engine, filter, bin.left, stageOf, maxStage)
                || canFalsifyNode(engine, filter, bin.right, stageOf, maxStage))
            : (canFalsifyNode(engine, filter, bin.left, stageOf, maxStage)
                && canFalsifyNode(engine, filter, bin.right, stageOf, maxStage)),
        (in UnaryPayload un) => canVerifyNode(engine, filter, un.child, stageOf, maxStage),
        (_) => false,
    );
}

private bool canVerifyNode(Stage, StageOf)(
    ref const DqlEngine engine,
    scope ref const DqlFilter filter,
    uint nodeIndex,
    scope StageOf stageOf,
    Stage maxStage,
)
{
    if (nodeIndex >= filter.nodes.length)
        return true;
    const node = filter.nodes[nodeIndex];
    return node.payload.match!(
        (in ComparePayload cmp) => stageOf(engine.textOf(cmp.path)) <= maxStage,
        (in RegexPayload reg) => stageOf(engine.textOf(reg.path)) <= maxStage,
        (in GlobPayload glb) => stageOf(engine.textOf(glb.path)) <= maxStage,
        (in FuzzyPayload fz) => stageOf(engine.textOf(fz.path)) <= maxStage,
        (in NullCheckPayload nc) => stageOf(engine.textOf(nc.path)) <= maxStage,
        (in BinaryPayload bin) => node.kind == DqlNodeKind.and_
            ? (canVerifyNode(engine, filter, bin.left, stageOf, maxStage)
                && canVerifyNode(engine, filter, bin.right, stageOf, maxStage))
            : (canVerifyNode(engine, filter, bin.left, stageOf, maxStage)
                || canVerifyNode(engine, filter, bin.right, stageOf, maxStage)),
        (in UnaryPayload un) => canFalsifyNode(engine, filter, un.child, stageOf, maxStage),
        (_) => false,
    );
}

/// True if some assignment of fields at `<= maxStage` can force `filter` to `false`.
bool canFalsifyAtStage(Stage, StageOf)(
    ref const DqlEngine engine,
    scope ref const DqlFilter filter,
    scope StageOf stageOf,
    Stage maxStage,
)
{
    if (filter.empty)
        return false;
    return canFalsifyNode(engine, filter, filter.rootIndex, stageOf, maxStage);
}

/// Returns a bitmask `(1u << stage)` of all stages referenced by `filter`.
uint referencedStages(Stage, StageOf)(
    ref const DqlEngine engine,
    scope ref const DqlFilter filter,
    scope StageOf stageOf,
)
{
    uint mask;
    foreach (ref const node; filter.nodes)
    {
        node.payload.match!(
            (in ComparePayload cmp) { mask |= (1u << cast(uint) stageOf(engine.textOf(cmp.path))); },
            (in RegexPayload reg) { mask |= (1u << cast(uint) stageOf(engine.textOf(reg.path))); },
            (in GlobPayload glb) { mask |= (1u << cast(uint) stageOf(engine.textOf(glb.path))); },
            (in FuzzyPayload fz) { mask |= (1u << cast(uint) stageOf(engine.textOf(fz.path))); },
            (in NullCheckPayload nc) { mask |= (1u << cast(uint) stageOf(engine.textOf(nc.path))); },
            (_) {},
        );
    }
    return mask;
}

/**
Multi-query execution plan over a slice of compiled `DqlFilter`s.
*/
struct MultiQueryPlan(Stage)
{
    const(DqlFilter)[] filters;
    uint[] stageMasks;

    bool hasQueries() const @safe pure nothrow @nogc => filters.length > 0;

    /// Union lower bound across all queries (the minimum of each query's bound).
    long minIntLowerBound(ref const DqlEngine engine, scope const(string)[] names...) const @safe pure nothrow @nogc
    {
        if (filters.length == 0)
            return 0;
        long best = long.max;
        foreach (ref const f; filters)
            best = min(best, extractIntLowerBound(engine, f, names));
        return best;
    }

    /// True if EVERY query in the plan can be falsified at `<= maxStage`.
    bool canPruneBeforeStage(StageOf)(ref const DqlEngine engine, scope StageOf stageOf, Stage maxStage) const
    {
        if (filters.length == 0)
            return false;
        foreach (ref const f; filters)
            if (!canFalsifyAtStage(engine, f, stageOf, maxStage))
                return false;
        return true;
    }

    /// True if any query references `stage`.
    bool referencesStage(Stage stage) const @safe pure nothrow @nogc
    {
        const bit = 1u << cast(uint) stage;
        foreach (m; stageMasks)
            if ((m & bit) != 0)
                return true;
        return false;
    }

    /// True if there are no queries, or at least one query is not `Ternary.no`.
    bool couldMatchAny(Resolver)(ref DqlEngine engine, scope auto ref Resolver resolver) const
    {
        if (filters.length == 0)
            return true;
        foreach (ref const f; filters)
            if (evalDqlPartial(engine, f, resolver) != Ternary.no)
                return true;
        return false;
    }

    /// True if there are no queries, or at least one query is `Ternary.yes`.
    bool matchesAny(Resolver)(ref DqlEngine engine, scope auto ref Resolver resolver) const
    {
        if (filters.length == 0)
            return true;
        foreach (ref const f; filters)
            if (evalDqlPartial(engine, f, resolver) == Ternary.yes)
                return true;
        return false;
    }

    /// True if at least one query referencing `stage` still evaluates to `Ternary.unknown`.
    bool needsStageFor(Resolver)(ref DqlEngine engine, scope auto ref Resolver resolver, Stage stage) const
    {
        if (filters.length == 0)
            return true;
        const bit = 1u << cast(uint) stage;
        foreach (i, ref const f; filters)
            if ((stageMasks[i] & bit) != 0 && evalDqlPartial(engine, f, resolver) == Ternary.unknown)
                return true;
        return false;
    }
}

/// Builds a `MultiQueryPlan!Stage` for `filters`.
MultiQueryPlan!Stage buildMultiQueryPlan(Stage, StageOf)(
    ref const DqlEngine engine,
    const(DqlFilter)[] filters,
    scope StageOf stageOf,
)
{
    auto masks = new uint[filters.length];
    foreach (i, ref const f; filters)
        masks[i] = referencedStages!Stage(engine, f, stageOf);
    return MultiQueryPlan!Stage(filters, masks);
}

// ── Unit tests ───────────────────────────────────────────────────────────────

@("dql.plan: type-driven unit suffixes, shorthand mode, Nullable, Ternary, and multi-query planning")
@safe
unittest
{
    import core.time : Duration, msecs, seconds;
    import std.typecons : Nullable;
    import sparkles.dql.eval : DqlFieldState, evalDql;
    import sparkles.dql.parser : DqlSyntaxMode, parseDql;
    import sparkles.dql.schema : DqlSchema;
    import sparkles.metadata : Aliases;

    struct DataSize(ulong unitScaleBytes)
    {
        private ulong raw_;
        @property ulong value() const @safe pure nothrow @nogc => raw_;
        static immutable DqlUnitDef[] dqlUnitTable = [
            DqlUnitDef("B",   1,                 unitScaleBytes),
            DqlUnitDef("KiB", 1024UL,            unitScaleBytes),
            DqlUnitDef("MiB", 1024UL * 1024UL,   unitScaleBytes),
            DqlUnitDef("MB",  1_000_000UL,       unitScaleBytes),
        ];
    }

    struct Repo
    {
        uint stars;
        @Aliases("PRs") uint pullRequests;
        @Aliases("code") DataSize!1 codeBytes;
        @Aliases("disk") DataSize!1024 diskUsageKB;
        @Aliases("commits1y") Nullable!uint commitsLastYear;
        Duration latency;
    }

    alias Schema = DqlSchema!Repo;
    DqlEngine engine;

    // 1. Type-driven unit conversion + shorthand operators
    auto q1 = parseDql!Schema(engine, "commits1y > 500 & PRs > 100 & code > 1MiB & stars > 5", DqlSyntaxMode.shorthand);
    assert(q1.hasValue, q1.error.message);

    // 2. Unit-in-type conversion on DataSize!1024 (10MiB => 10_240 KiB)
    auto qDisk = parseDql!Schema(engine, "disk >= 10MiB");
    assert(qDisk.hasValue, qDisk.error.message);

    // 3. Built-in Duration units
    auto qDur = parseDql!Schema(engine, "latency < 500ms");
    assert(qDur.hasValue, qDur.error.message);

    // 4. Mismatched units rejected at parse time!
    assert(parseDql!Schema(engine, "stars > 5MiB").hasError);
    assert(parseDql!Schema(engine, "code > 10ms").hasError);
    assert(parseDql!Schema(engine, "latency > 1MiB").hasError);

    // 5. Standard mode still rejects single `&`
    assert(parseDql!Schema(engine, "stars > 5 & PRs > 100").hasError);

    // 6. Runtime evaluation over Repo (including Nullable!uint and Duration)
    Repo r = Repo(
        stars: 10,
        pullRequests: 200,
        codeBytes: DataSize!1(2 * 1024 * 1024),
        diskUsageKB: DataSize!1024(10_240),
        commitsLastYear: Nullable!uint(600),
        latency: 250.msecs,
    );
    assert(evalDql!Schema(engine, q1.value, r));
    assert(evalDql!Schema(engine, qDisk.value, r));
    assert(evalDql!Schema(engine, qDur.value, r));

    r.commitsLastYear = Nullable!uint.init;
    assert(!evalDql!Schema(engine, q1.value, r));
    auto qNull = parseDql!Schema(engine, "commits1y == null");
    assert(qNull.hasValue && evalDql!Schema(engine, qNull.value, r));

    // 7. Static planning + 3-valued Ternary partial evaluation
    enum Stage : ubyte { candidate, base, history }
    Stage stageOf(scope const(char)[] p)
    {
        if (p == "stars") return Stage.candidate;
        if (p == "commits1y" || p == "commitsLastYear") return Stage.history;
        return Stage.base;
    }

    auto q2 = parseDql!Schema(engine, "stars >= 1000 && PRs >= 50");
    assert(q2.hasValue);

    import core.lifetime : move;
    DqlFilter[2] filters;
    filters[0] = move(q1.value);
    filters[1] = move(q2.value);
    auto plan = buildMultiQueryPlan!Stage(engine, filters[], &stageOf);

    assert(plan.minIntLowerBound(engine, "stars") == 6);
    assert(plan.canPruneBeforeStage(engine, &stageOf, Stage.base));
    assert(plan.referencesStage(Stage.history));

    struct PartialResolver
    {
        uint stars;
        bool hasBase;
        uint prs;
        ulong code;

        DqlFieldState fieldState(scope const(char)[] p) const @safe pure nothrow @nogc
        {
            if (p == "stars") return DqlFieldState.present;
            if (p == "PRs" || p == "pullRequests" || p == "code" || p == "codeBytes")
                return hasBase ? DqlFieldState.present : DqlFieldState.unfetched;
            return DqlFieldState.unfetched;
        }
        bool resolveUInt(scope const(char)[] p, out ulong v) const @safe pure nothrow @nogc
        {
            if (p == "stars") { v = stars; return true; }
            if (p == "PRs" || p == "pullRequests") { v = prs; return true; }
            if (p == "code" || p == "codeBytes") { v = code; return true; }
            return false;
        }
        bool resolveCategory(scope const(char)[]) const @safe pure nothrow @nogc => false;
    }

    // stars = 3 falsifies both q1 and q2 at candidate stage!
    auto candLow = PartialResolver(stars: 3, hasBase: false);
    assert(evalDqlPartial(engine, filters[0], candLow) == Ternary.no);
    assert(!plan.couldMatchAny(engine, candLow));

    // stars = 10, prs = 50 falsifies both q1 (needs PRs > 100) and q2 (needs stars >= 1000) at base stage!
    auto baseLow = PartialResolver(stars: 10, hasBase: true, prs: 50, code: 5_000_000);
    assert(!plan.couldMatchAny(engine, baseLow));
    assert(!plan.needsStageFor(engine, baseLow, Stage.history));

    // stars = 10, prs = 200, code = 2MiB survives base stage and needs history!
    auto basePass = PartialResolver(stars: 10, hasBase: true, prs: 200, code: 2 * 1024 * 1024);
    assert(plan.couldMatchAny(engine, basePass));
    assert(plan.needsStageFor(engine, basePass, Stage.history));
}
