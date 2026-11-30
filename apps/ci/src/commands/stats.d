/// `ci stats`: run statistics and the merge audit. The pure statistics are
/// `ci_stats.d`'s.
module commands.stats;

import cli : StatsCommand;
import sparkles.base.logger : error, info;
import ci_stats : Degradation;
import one_node : degradedRun;
import sparkles.build_primitives.task.model : DegradedReason;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;
import std.array : split;
import std.conv : text, to;
import std.process : environment;
import std.stdio : writeln;

RunExpected!void runCiStatsCommand(in StatsCommand cli)
{
    import std.process : environment;
    import std.stdio : writeln;

    import ci_stats : CiStatsOptions, runCiStats;
    import sparkles.event_horizon.blocking_pool : BlockingPool;

    // Every request blocks a worker of this pool, not the scheduler (M11).
    BlockingPool pool;
    if (BlockingPool.create(pool, 2).hasError)
        return failRun("ci stats: no blocking pool for its requests");
    statsPool = &pool;
    scope (exit)
    {
        statsPool = null;
        cast(void) pool.shutdown();
    }

    string token = cli.github.token;
    if (token.length == 0)
        token = environment.get("GITHUB_TOKEN", "");

    // `--merges` audits what landed on the branch rather than how long jobs
    // took: a different question over a different endpoint, sharing only the
    // repo/token/limit options.
    if (cli.merges)
        return runMergeAudit(cli.github.repo, token, cli.limit, cli.badgeDir);

    auto opts = CiStatsOptions(
        repo: cli.github.repo,
        token: token,
        limit: cli.limit,
        since: cli.since,
        workflowFilter: cli.workflow,
        conclusionFilter: cli.conclusion,
        branchFilter: cli.branch,
        baselineBranch: cli.baseline,
        splitAt: cli.split,
        showSteps: cli.steps,
        stepJobs: cli.stepJobs,
        live: !cli.json,
        json: cli.json,
    );

    auto res = runCiStats!pooledFetch(opts);
    if (res.hasError)
    {
        import sparkles.base.logger : error;
        string errMsg = res.error;
        return failRun(text(i"ci-stats failed: $(errMsg)"));
    }
    // §5.7: a report with degradations is a degraded node, which exits 0.
    if (const kind = degradedKind(res.value.degradations))
        return degradedRun(*kind);
    return ranOk();
}

/// The task outcome's reason for a report's first degradation, or null for
/// a complete report: a missing page or comparison side is a partial
/// population, a view without its labels or timings missing evidence.
const(DegradedReason)* degradedKind(in Degradation[] degradations) @safe pure nothrow
{
    if (!degradations.length)
        return null;
    const partial = degradations[0].kind == "partialPopulation" || degradations[0].kind == "partialComparison";
    return new DegradedReason(partial ? DegradedReason.partialPopulation : DegradedReason.evidenceMissing);
}

///
@("commands.stats.degradedKind.byTheFirstDegradation")
@safe pure nothrow unittest
{
    assert(degradedKind(null) is null);
    assert(*degradedKind([Degradation("partialPopulation")]) == DegradedReason.partialPopulation);
    assert(*degradedKind([Degradation("missingStepTiming"), Degradation("partialPopulation")])
        == DegradedReason.evidenceMissing);
}

/// `ci stats --merges`: what landed on the default branch, and what it would
/// cost to verify the part the pull requests did not already prove.
private RunExpected!void runMergeAudit(string repo, string token, int limit, string badgeDir)
{
    import sparkles.base.logger : error, info;

    import merge_audit : auditMerges, fetchMergedPrs, renderMergeAudit, writeBadges;

    if (repo.length == 0)
    return failRun("--merges needs --repo owner/repo");

    auto prs = fetchMergedPrs!pooledFetch(repo, token, limit);
    if (prs.hasError)
    {
        string errMsg = prs.error;
        return failRun(text(i"merge audit failed: $(errMsg)"));
    }

    const audit = auditMerges(prs.value);
    renderMergeAudit(prs.value, audit);

    // The badge is written from the same aggregate the table renders, so the
    // number in the README can never disagree with the number here.
    if (badgeDir.length)
    {
        writeBadges(audit, badgeDir);
        info(i"wrote badge endpoints to $(badgeDir)");
    }

    return ranOk();
}

// The pool `ci stats` runs its requests on, while it runs (thread-local: the
// command's body and its requests' callers run on the scheduler's thread).
private BlockingPool* statsPool;

import ci_stats : fetchAndDeserializeJson;
import sparkles.event_horizon.blocking_pool : BlockingPool;

/**
`fetchAndDeserializeJson!T` on a worker of the stats command's blocking pool,
the calling fiber parked meanwhile, so the scheduler keeps running (ci
task-DAG §5.7, M11); called directly outside a one-node graph or a pool.
*/
private auto pooledFetch(T, alias fetch = fetchAndDeserializeJson)(string url, string method = "GET",
    string body = null, string[string] extraHeaders = null)
{
    import ci_stats : failure, Result;
    import one_node : runningScheduler;

    auto s = runningScheduler();
    if (s is null || statsPool is null)
        return fetch!T(url, method, body, extraHeaders);
    static struct Job
    {
        string url, method, body;
        string[string] headers;
        Result!T result;
    }
    static void call(void* context) nothrow
    {
        auto job = cast(Job*) context;
        try
            job.result = fetch!T(job.url, job.method, job.body, job.headers);
        catch (Exception e)
            job.result = failure!T("HTTP/fetch error: " ~ e.msg);
    }
    auto job = new Job(url, method, body, extraHeaders, failure!T("the request did not run"));
    const ran = (() @trusted => statsPool.run(*s, &call, cast(void*) job))();
    if (ran.hasError)
        return failure!T("the request could not run on the blocking pool: " ~ ran.error.context);
    return job.result;
}

/// M11: inside `ci stats`' one-node graph, each request runs on a worker of
/// the blocking pool, not on the scheduler's thread.
@("commands.stats.pooledFetch.offTheSchedulerThread")
@system unittest
{
    import core.thread : Thread, ThreadID;
    import ci_stats : Result, success;
    import one_node : runOneNode;
    import sparkles.build_primitives.task.model : TaskKind;

    __gshared ThreadID requestThread; // written on the worker
    static Result!T fake(T)(string, string = "GET", string = null, string[string] = null)
    {
        requestThread = Thread.getThis.id;
        return success(T.init);
    }
    ThreadID bodyThread;
    const ran = runOneNode("stats-pool", TaskKind.fetch, () {
        bodyThread = Thread.getThis.id;
        BlockingPool pool;
        assert(!BlockingPool.create(pool, 1).hasError);
        statsPool = &pool;
        scope (exit)
        {
            statsPool = null;
            cast(void) pool.shutdown();
        }
        assert(pooledFetch!(int, fake)("u").hasValue);
        return ranOk();
    }, compact: true);
    assert(!ran.hasError);
    assert(requestThread != ThreadID.init && requestThread != bodyThread, "the request ran on a pool worker");
}
