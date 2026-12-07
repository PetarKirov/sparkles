/++
`ci stats` — GitHub Actions CI usage statistics subcommand.

See `docs/specs/ci/stats/SPEC.md` (normative contract) and `PLAN.md` (milestones).

This module owns:
- Domain data models (`Job`, `JobStats`, `RunnerAggregate` …)
- The injectable fetch policy (`fetchAndDeserializeJson` seam)
- Pure statistical pipelines (std.algorithm + std.range only)
- Rendering (LiveRegion / TaskReporter + drawTable* + SharedBuffer durations)

All non-trivial data transformation after the JSON→domain boundary must be range pipelines.
+/
module ci_stats;

import std.algorithm.iteration : fold, map, filter;
import std.algorithm.searching : canFind, count, minElement, maxElement, startsWith;
import std.algorithm.sorting : sort;
import std.array : array, join, replace;
import std.conv : to, text;
import std.datetime : SysTime;
import std.json : JSONException, JSONValue, parseJSON;
import std.net.curl : HTTP;
import std.range : drop, isInputRange, walkLength, take, ElementType;
import std.range.primitives : empty, front;
import std.stdio : writeln;
import std.string : strip;
import std.typecons : Nullable, tuple;
import std.uri : encodeComponent;

import core.time : dur, Duration;

import sparkles.base.expected : Expected, ok, err;

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.styled_template : styledWriteln;
import sparkles.base.text.writers : duration, formatted, writeDuration, writeFixedPoint,
    writeInteger;

import sparkles.base.term_caps : detectTermCaps;
import sparkles.ui.components.live : stdoutLiveRegion;
import sparkles.ui.components.table : drawTable, drawTableLines, TableBuilder,
    TableProps;
import sparkles.ui.components.tasklist : TaskReporter;
import sparkles.ui.components.theme : makeTheme, Theme;

import sparkles.wired : fromJSON, WireName, WireOptional;

// ---------------------------------------------------------------------------
// Result vocabulary (mirrors the release app pattern for consistency)
// ---------------------------------------------------------------------------

alias Result(T) = Expected!(T, string);

Result!T success(T)(T value) => ok!string(value);
Result!T failure(T)(string message) => err!T(message);

// ---------------------------------------------------------------------------
// Domain models (pure, minimal, wired-decodable response models are private)
// ---------------------------------------------------------------------------

struct Job
{
    string name;
    string workflow;
    Duration duration;
    string[] labels;
    string runnerName;
    string conclusion;
    /// The run's `head_branch` — the dimension a regression hunt splits on
    /// ("is this branch slower than `main`, or is the whole repo slower?").
    string branch;
    /// When the job started. The dimension a "slower than before" hunt
    /// actually splits on: a workflow that only triggers on `pull_request`
    /// never produces runs on `main`, so a branch comparison has no baseline
    /// and time is the only axis both populations share.
    SysTime startedAt;
    /// Per-step timings, in the order GitHub reports them. Populated only
    /// under `--steps`: it is the breakdown that says *where* inside a job
    /// the time went, which the job total alone cannot.
    Step[] steps;
    /// The steps left out of `steps` for want of valid timing (ci task-DAG §5.7).
    size_t untimedSteps;
}

/// One step of a job, with the wall-clock it occupied.
struct Step
{
    string name;
    Duration duration;
    string conclusion;
}

/// Per-name aggregate — of jobs (`--by-job`) or of steps (`--steps`).
/// The label is whatever was grouped on; `branch` is empty for an
/// undifferentiated group and set when the group is one side of a comparison.
struct NamedAggregate
{
    string label;
    string branch;
    JobStats stats;
}

/// One row of a two-window comparison: the same label measured on a baseline
/// and on a candidate, with the median shift between them.
struct Comparison
{
    string label;
    JobStats baseline;
    JobStats candidate;

    /// Signed median difference, candidate − baseline. Duration is signed, so
    /// a speed-up is simply negative.
    Duration delta() const @safe pure nothrow @nogc
        => candidate.median - baseline.median;

    /// `delta` as a percentage of the baseline median, or `double.nan` when
    /// there is no baseline to be a percentage of.
    double deltaPercent() const @safe pure nothrow @nogc
    {
        const base = baseline.median.total!"msecs";
        return base == 0 ? double.nan : 100.0 * delta.total!"msecs" / base;
    }
}

struct JobStats
{
    size_t count;
    Duration total;
    Duration min;
    Duration max;
    Duration mean;
    Duration median;
    Duration p95;
}

struct RunnerAggregate
{
    string runnerType;
    JobStats stats;
    // No stored double minutes. "CI minutes" display values are derived from
    // stats.total at render time (using Duration-based writers or scaled
    // fixed-point). This keeps all aggregates in Duration.
}

// ---------------------------------------------------------------------------
// GitHub API response models (for wired deserialization)
// ---------------------------------------------------------------------------

struct GhWorkflowRun
{
    long id;
    // GitHub marks `name` nullable (e.g. old or startup-failure runs); a plain
    // `string` would abort the whole page decode on a null. `path` is always present.
    Nullable!string name;
    string path;
    @WireName("workflow_name") Nullable!string workflowName;
    // Nullable for the same reason: a run triggered outside a branch context
    // (a tag push, a scheduled run on a deleted ref) reports null.
    @WireName("head_branch") Nullable!string headBranch;
}

struct GhRunsResponse
{
    long total_count;
    @WireName("workflow_runs") GhWorkflowRun[] workflowRuns;
}

struct GhStep
{
    string name;
    Nullable!string conclusion;
    @WireName("started_at") Nullable!string startedAt;
    @WireName("completed_at") Nullable!string completedAt;
}

struct GhJob
{
    long id;
    string name;
    Nullable!string conclusion;
    @WireName("started_at") Nullable!string startedAt;
    @WireName("completed_at") Nullable!string completedAt;
    // Optional: a job without them decodes, and only the views that
    // read them degrade (ci task-DAG §5.7).
    @WireOptional() string[] labels;
    @WireName("runner_name") Nullable!string runnerName;
    // Absent on a job that never started; the jobs endpoint returns it inline,
    // so a step breakdown costs no extra request.
    @WireOptional() GhStep[] steps;
}

struct GhJobsResponse
{
    long total_count;
    GhJob[] jobs;
}

// ---------------------------------------------------------------------------
// Fetch policy (the seam that enables mocking)
//
// Real code passes `fetchAndDeserializeJson`.
// Tests pass a local template that returns pre-built T values directly.
// ---------------------------------------------------------------------------

/// Signature for a typed fetch+deserialize step.
/// method is "GET" (REST) or "POST" (GraphQL with body).
/// Implementations must honour the GitHub required headers and token policy.
alias FetchJson(T) = Result!T delegate(
    string url,
    string method = "GET",
    string body = null,
    string[string] extraHeaders = null,
);

/**
Whether a fetch error is authoritative (ci task-DAG §5.7): no authority to
read (a 401, or a 403 that is not a rate limit) or a response that does not
decode. Anything else — a 5xx, a rate limit, a dropped connection — is a
page that could not be had this time.
*/
bool authoritativeFailure(string error) @safe pure nothrow
    => error.canFind("HTTP 401") || (error.canFind("HTTP 403") && !error.canFind("rate limit"))
    || error.startsWith("JSON decode error");

@("ci_stats.authoritativeFailure")
@safe pure nothrow unittest
{
    assert(authoritativeFailure("GitHub API HTTP 401: Bad credentials"));
    assert(authoritativeFailure("GitHub API HTTP 403: Resource not accessible"));
    assert(!authoritativeFailure("GitHub API HTTP 403: x (rate limit resets at 2026-11-30T00:00:00Z)"));
    assert(authoritativeFailure("JSON decode error: jobs"));
    assert(!authoritativeFailure("GitHub API HTTP 502: bad gateway"));
}

/// Truncate `s` to at most `maxBytes` bytes without splitting a UTF-8 code
/// point (backs off the cut while it lands on a `0x80–0xBF` continuation byte),
/// appending an ellipsis when anything was dropped.
string truncateUtf8(string s, size_t maxBytes) @safe pure nothrow
{
    if (s.length <= maxBytes)
        return s;
    size_t cut = maxBytes;
    while (cut > 0 && (s[cut] & 0xC0) == 0x80)
        --cut;
    return s[0 .. cut] ~ "…";
}

/**
Whether a failed GET is worth repeating: a 5xx or a transport failure, which
GitHub's API returns now and then on a large page and serves on a second try.
A 4xx, a rate limit and a decode error are not: a repeat gets the same answer.
*/
bool transientFailure(string error) @safe pure nothrow
    => error.startsWith("GitHub API HTTP 5") || error.startsWith("HTTP/fetch error");

@("ci_stats.transientFailure")
@safe pure nothrow unittest
{
    assert(transientFailure("GitHub API HTTP 502: Server Error"));
    assert(transientFailure("GitHub API HTTP 504: Gateway Timeout"));
    assert(transientFailure("HTTP/fetch error: Couldn't connect to server"));
    assert(!transientFailure("GitHub API HTTP 404: Not Found"));
    assert(!transientFailure("GitHub API HTTP 403: x (rate limit resets at 2026-11-30T00:00:00Z)"));
    assert(!transientFailure("JSON decode error: the response is not JSON"));
}

/// The pauses before each repeat of a GET that failed transiently.
immutable Duration[] fetchRetryDelays = [dur!"seconds"(2), dur!"seconds"(8), dur!"seconds"(30)];

/// Production implementation using std.net.curl + wired deserialization.
/// Supports REST (GET) and GraphQL (POST with JSON body).
/// Caller must supply Authorization header content if needed (via extraHeaders or separate).
///
/// A GET that fails transiently ($(LREF transientFailure)) is repeated after
/// each of $(LREF fetchRetryDelays); any other method is sent once, since
/// repeating a write may not be safe.
Result!T fetchAndDeserializeJson(T, bool bounded = false)(
    string url,
    string method = "GET",
    string body = null,
    string[string] extraHeaders = null,
)
{
    import core.thread : Thread;

    auto result = fetchAndDeserializeJsonOnce!(T, bounded)(url, method, body, extraHeaders);
    if (method != "GET")
        return result;
    foreach (delay; fetchRetryDelays)
    {
        if (!result.hasError || !transientFailure(result.error))
            break;
        Thread.sleep(delay);
        result = fetchAndDeserializeJsonOnce!(T, bounded)(url, method, body, extraHeaders);
    }
    return result;
}

/// One request, as $(LREF fetchAndDeserializeJson) sends it.
///
/// Uses the low-level `HTTP` + `perform` API rather than the free `get`/`post`
/// functions: those throw `HTTPStatusException` on any non-2xx status *before*
/// returning content, which would discard GitHub's explanatory error body.
/// `perform` only throws on transport-level failures (still handled by the catch).
private Result!T fetchAndDeserializeJsonOnce(T, bool bounded)(
    string url,
    string method = "GET",
    string body = null,
    string[string] extraHeaders = null,
)
{
    try
    {
        auto http = HTTP(url);
        static if (bounded)
        {
            http.connectTimeout = dur!"seconds"(10);
            http.operationTimeout = dur!"seconds"(30);
        }
        // PATCH joins GET/POST for the issue-state writes in `link_rot`; an
        // unknown verb falls back to GET rather than silently sending a body
        // under the wrong method.
        http.method = method == "POST"
            ? HTTP.Method.post
            : method == "PATCH" ? HTTP.Method.patch
            : method == "PUT" ? HTTP.Method.put
            : HTTP.Method.get;

        http.addRequestHeader("Accept", "application/vnd.github+json");
        http.addRequestHeader("X-GitHub-Api-Version", "2022-11-28");
        http.addRequestHeader("User-Agent", "sparkles-ci/0.1");

        foreach (k, v; extraHeaders)
            http.addRequestHeader(k, v);

        if (method != "GET" && body.length)
            http.setPostData(body, "application/json");

        ubyte[] buf;
        http.onReceive = (ubyte[] data) { buf ~= data; return data.length; };
        http.perform();

        const status = http.statusLine.code;
        string responseText = cast(string) buf;
        if (status < 200 || status >= 300)
        {
            // The token never reaches a message, even one a response echoes,
            // and is removed before the message is cut short.
            if (auto auth = "Authorization" in extraHeaders)
                if ((*auth).startsWith("Bearer ") && (*auth).length > "Bearer ".length)
                    responseText = responseText.replace((*auth)["Bearer ".length .. $], "<token>");
            string msg = "GitHub API HTTP " ~ status.to!string ~ ": "
                ~ truncateUtf8(responseText.strip, 200);
            // Rate-limit responses carry a reset epoch (SPEC §4) — surface it.
            // A 429, or a 403 with no requests left, is a rate limit: a page that
            // waits, not a refusal (GitHub's rate-limit rules).
            const remaining = http.responseHeaders.get("x-ratelimit-remaining", "");
            if (status == 429 || (status == 403 && remaining == "0"))
            {
                string when;
                if (auto reset = "x-ratelimit-reset" in http.responseHeaders)
                    try
                        when = " resets at " ~ SysTime.fromUnixTime((*reset).to!long).toUTC.toISOExtString;
                    catch (Exception) { /* no time on a malformed header */ }
                msg ~= " (rate limit" ~ when ~ ")";
            }
            return failure!T(msg);
        }

        // A response that is not JSON, or not the expected JSON, is a decode
        // error, whatever the transport said. Its values are not quoted: an
        // authenticated response may echo a credential.
        JSONValue dom;
        try
            dom = parseJSON(responseText);
        catch (JSONException e)
            return failure!T("JSON decode error: the response is not JSON");
        auto decoded = fromJSON!T(dom);
        if (decoded.hasError)
            return failure!T("JSON decode error: " ~ T.stringof ~ " does not decode from the response");

        return success(decoded.value);
    }
    catch (Exception e)
    {
        return failure!T("HTTP/fetch error: " ~ e.msg);
    }
}

// ---------------------------------------------------------------------------
// Pure statistics (everything after domain objects uses range pipelines)
// ---------------------------------------------------------------------------

string normalizeRunnerKey(scope const(string)[] labels) @safe pure nothrow
{
    import std.algorithm.searching : canFind;
    import std.algorithm.sorting : sort;
    import std.array : array, join;

    if (labels.canFind("self-hosted"))
    {
        auto rest = labels
            .filter!(l => l != "self-hosted")
            .array
            .dup
            .sort
            .release;
        return "self-hosted" ~ (rest.length ? "+" ~ rest.join("+") : "");
    }
    return labels.length ? labels[0].idup : "(unknown)";
}

/// Compute min/max/mean/median/p95 etc. from a range of Jobs (or Durations).
JobStats computeStats(R)(R jobs)
if (isInputRange!R)
{
    import std.algorithm.iteration : map, filter;
    import std.algorithm.searching : minElement, maxElement;
    import std.array : array;
    import std.range : walkLength, take, drop;

    auto durs = jobs
        .filter!(j => j.duration > Duration.zero)
        .map!(j => j.duration)
        .array;

    if (durs.length == 0)
        return JobStats.init;

    auto sorted = durs.dup;
    sorted.sort();

    JobStats s;
    s.count = durs.length;
    s.total = durs.fold!((a, b) => a + b)(Duration.zero);
    s.min = sorted.minElement;
    s.max = sorted.maxElement;
    s.mean = s.total / s.count;

    // median
    auto mid = s.count / 2;
    s.median = (s.count % 2 == 1)
        ? sorted[mid]
        : (sorted[mid-1] + sorted[mid]) / 2;

    // p95 (simple index; good enough for the spec)
    size_t p95Idx = cast(size_t)(0.95 * (s.count - 1));
    s.p95 = sorted[p95Idx < sorted.length ? p95Idx : $ - 1];

    return s;
}

/// Group a range by a caller-supplied key and compute `JobStats` per group,
/// heaviest group first. The one grouping primitive behind `--by-job`,
/// `--steps`, and the two sides of `--baseline`; `aggregateByRunner` predates
/// it and keeps its own shape.
NamedAggregate[] aggregateBy(alias keyOf, R)(R items)
{
    import std.algorithm.sorting : sort;

    auto keyed = items
        .map!(x => tuple(keyOf(x), x))
        .array
        .sort!((a, b) => a[0] < b[0])
        .release;

    NamedAggregate[] result;
    if (keyed.empty)
        return result;

    string currentKey = keyed.front[0];
    auto group = [keyed.front[1]];
    foreach (t; keyed.drop(1))
    {
        if (t[0] != currentKey)
        {
            result ~= NamedAggregate(currentKey, "", computeStats(group));
            currentKey = t[0];
            group = [t[1]];
        }
        else
            group ~= t[1];
    }
    result ~= NamedAggregate(currentKey, "", computeStats(group));

    result.sort!((a, b) => a.stats.total > b.stats.total);
    return result;
}

/// Per-job-name aggregate: which named job owns the wall-clock.
NamedAggregate[] aggregateByJobName(R)(R jobs)
if (isInputRange!R && is(ElementType!R == Job))
    => aggregateBy!(j => j.name)(jobs);

/// Per-step aggregate within one job name. Steps are keyed by name alone:
/// a matrix runs the same step list on every leg, and the interesting figure
/// is the step's typical cost across them.
NamedAggregate[] aggregateByStep(R)(R jobs)
if (isInputRange!R && is(ElementType!R == Job))
    => aggregateBy!(s => s.name)(jobs.map!(j => j.steps).join);

/// Match per-label aggregates from two populations into comparison rows,
/// heaviest candidate first. A label present on only one side still yields a
/// row — with `JobStats.init` for the missing side — because "this job only
/// exists on the new branch" is itself an answer to where the time went.
Comparison[] compareByLabel(NamedAggregate[] baseline, NamedAggregate[] candidate) @safe pure
{
    import std.algorithm.sorting : sort;

    JobStats[string] base;
    foreach (b; baseline)
        base[b.label] = b.stats;

    Comparison[] rows;
    bool[string] seen;
    foreach (c; candidate)
    {
        seen[c.label] = true;
        rows ~= Comparison(c.label, base.get(c.label, JobStats.init), c.stats);
    }
    foreach (b; baseline)
        if (b.label !in seen)
            rows ~= Comparison(b.label, b.stats, JobStats.init);

    rows.sort!((a, b) => a.candidate.total > b.candidate.total);
    return rows;
}

RunnerAggregate[] aggregateByRunner(R)(R jobs) @safe pure
if (isInputRange!R && is(ElementType!R == Job))
{
    import std.algorithm.sorting : sort;
    import std.array : array;
    import std.typecons : tuple;

    // Use sort + manual consecutive grouping (library group had type issues in this context;
    // the accumulation is small and followed by range post-processing for the result).
    auto keyed = jobs
        .map!(j => tuple(normalizeRunnerKey(j.labels), j))
        .array
        .sort!((a, b) => a[0] < b[0])
        .release;

    RunnerAggregate[] result;
    if (keyed.empty) return result;

    string currentKey = keyed.front[0];
    auto group = [keyed.front[1]];
    foreach (t; keyed.drop(1))
    {
        if (t[0] != currentKey)
        {
            auto st = computeStats(group);
            result ~= RunnerAggregate(currentKey, st);
            currentKey = t[0];
            group = [t[1]];
        }
        else
        {
            group ~= t[1];
        }
    }
    auto st = computeStats(group);
    result ~= RunnerAggregate(currentKey, st);
    return result;
}

// ---------------------------------------------------------------------------
// Rendering helpers (SharedBuffer + writers for durations, UI stack for tables)
// ---------------------------------------------------------------------------

/// Appends a cell holding `write`'s text for `args`, or `-` when the value is
/// absent.
private void cellOrDash(alias write, Args...)(ref TableBuilder t, bool present, Args args)
{
    if (present)
        t.cell!write(args);
    else
        t.cell("-");
}

/// Writes `total` as minutes with one decimal: a bare number, since the column
/// header carries the unit.
void writeMinutes(W)(ref W w, Duration total)
{
    // Derive display minutes from Duration *only* at render time.
    // We never store double minutes in RunnerAggregate / aggregates.
    // Use scaled fixed-point + writeFixedPoint for clean 1-decimal bare number
    // (the table column header already provides the "Minutes" unit).
    double m = total.total!"seconds" / 60.0;
    ulong scaled = cast(ulong)(m * 10.0 + 0.5);
    writeFixedPoint(w, scaled, 1);
}

string[string] makeAuthHeaders(string authHeader)
{
    string[string] h;
    if (authHeader.length)
        h["Authorization"] = authHeader;
    return h;
}

auto jobsWithDuration(R)(R jobs)
{
    return jobs.filter!(j => j.duration > Duration.zero);
}

Job[] topSlowJobs(R)(R jobs, size_t n = 5) @safe pure
if (isInputRange!R && is(ElementType!R == Job))
{
    import std.algorithm.sorting : sort;
    import std.range : take;

    auto arr = jobs.array;
    arr.sort!((a, b) => a.duration > b.duration);
    return arr.take(n).array;
}

/// A signed percentage with an explicit sign and one decimal (`+34.2%`), or
/// `n/a` when there is no baseline to compare against.
void writeDeltaPercent(W)(ref W w, double pct)
{
    import std.math : isNaN, abs;
    import std.range.primitives : put;

    if (pct.isNaN)
    {
        put(w, "n/a");
        return;
    }
    ulong scaled = cast(ulong)(pct.abs * 10.0 + 0.5);
    put(w, pct < 0 ? '-' : '+');
    writeFixedPoint(w, scaled, 1);
    put(w, '%');
}

/// A signed duration (`+2.4m`). `writeDuration` renders magnitudes, so the
/// sign is carried explicitly and the value passed as its absolute.
void writeDeltaDuration(W)(ref W w, Duration d)
{
    import std.range.primitives : put;

    put(w, d < Duration.zero ? '-' : '+');
    writeDuration(w, d < Duration.zero ? -d : d);
}

void renderByLabel(in NamedAggregate[] rows, string title)
{
    import sparkles.ui.components.table : drawTable, TableProps;

    if (rows.empty)
        return;

    TableBuilder table;
    table.row("Name", "Runs", "Total", "Median", "Min", "Max");
    foreach (r; rows)
        table.row(r.label, r.stats.count, duration(r.stats.total),
            duration(r.stats.median), duration(r.stats.min),
            duration(r.stats.max));

    writeln();
    writeln(drawTable(table, TableProps(headerRows: 1, title: title)));
}

void renderComparison(in Comparison[] rows, string baselineLabel, string candidateLabel)
{
    import sparkles.ui.components.table : drawTable, TableProps;

    if (rows.empty)
        return;

    // Medians, not totals: the two sides almost never have the same run count,
    // so a total comparison would mostly measure how often each ref was pushed.
    TableBuilder table;
    table.row("Name", baselineLabel ~ " (n)", "median", candidateLabel ~ " (n)", "median", "Δ", "Δ%");
    foreach (r; rows)
    {
        const both = r.baseline.count && r.candidate.count;
        table.row.cell(r.label).cell!writeInteger(r.baseline.count);
        cellOrDash!writeDuration(table, r.baseline.count != 0, r.baseline.median);
        table.cell!writeInteger(r.candidate.count);
        cellOrDash!writeDuration(table, r.candidate.count != 0, r.candidate.median);
        cellOrDash!writeDeltaDuration(table, both, r.delta);
        cellOrDash!writeDeltaPercent(table, both, r.deltaPercent);
    }

    writeln();
    writeln(drawTable(table, TableProps(headerRows: 1,
        title: "Per-job median: " ~ candidateLabel ~ " vs " ~ baselineLabel)));
}

void renderReport(in JobStats overall, in RunnerAggregate[] byRunner, Job[] slowJobs, in Theme theme)
{
    import std.stdio : writeln;
    import sparkles.ui.components.header : drawHeader, HeaderProps, HeaderStyle;

    writeln();
    writeln(drawHeader("CI Usage Statistics", HeaderProps(style: HeaderStyle.banner)));

    // Overall stats: use direct SharedBuffer + writers + slice in IES.
    // This avoids fmt* allocation for temporary display values.
    {
        SharedBuffer!(char, 32) totalBuf, minBuf, maxBuf, avgBuf, medBuf, p95Buf;
        writeDuration(totalBuf, overall.total);
        writeDuration(minBuf, overall.min);
        writeDuration(maxBuf, overall.max);
        writeDuration(avgBuf, overall.mean);
        writeDuration(medBuf, overall.median);
        writeDuration(p95Buf, overall.p95);

        styledWriteln(i"Jobs: $(overall.count)   Total: $(totalBuf[])");
        styledWriteln(i"Min: $(minBuf[])  Max: $(maxBuf[])  Avg: $(avgBuf[])  Median: $(medBuf[])  p95: $(p95Buf[])");
    }

    // Runner aggregates table - richer with per-runner stats (using range style data prep)
    TableBuilder runnerRows;
    runnerRows.row("Runner Type", "Jobs", "Total", "Avg", "Min", "Max", "Minutes");
    foreach (r; byRunner)
    {
        auto s = r.stats;
        runnerRows.row(r.runnerType, s.count, duration(s.total),
            duration(s.mean), duration(s.min),
            duration(s.max), formatted!writeMinutes(s.total));
    }

    writeln();
    writeln(drawTable(runnerRows, TableProps(headerRows: 1, title: "By Runner Type")));

    if (!slowJobs.empty)
    {
        TableBuilder slowRows;
        slowRows.row("#", "Job", "Workflow", "Duration", "Runner");
        foreach (i, j; slowJobs)
            slowRows.row(i + 1, j.name, j.workflow, duration(j.duration),
                j.runnerName.length ? j.runnerName : "-");
        writeln();
        writeln(drawTable(slowRows, TableProps(headerRows: 1, title: "Top Slow Jobs")));
    }
}

// ---------------------------------------------------------------------------
// Mock support demonstration (for unit testing the pure logic)
// As required: the fetcher is template param, so domain can be tested with
// direct T returns, no network.
// ---------------------------------------------------------------------------

@("ci_stats.runCiStats.injectablePathCompiles")
@system unittest
{
    // Compile-only check that the injectable fetch seam type-checks. We must NOT
    // *run* runCiStats here: it spins up a real stdout live region and would paint
    // a stray failed-task frame into every `dub test :ci`. `__traits(compiles)`
    // instantiates the whole path (semantic3) without executing it.
    static auto dummyFetch(T)(string, string = "GET", string = null, string[string] = null)
        => failure!T("mock not populated in this compile-test");
    auto o = CiStatsOptions("owner/repo", "", 5);
    static assert(__traits(compiles, runCiStats!dummyFetch(o)));
}

// ---------------------------------------------------------------------------
// Core orchestration (templated on fetcher for testability)
// ---------------------------------------------------------------------------

struct CiStatsOptions
{
    string repo;
    string token;
    int limit = 100;
    string since;
    string workflowFilter;
    string conclusionFilter;
    /// Restrict to runs whose `head_branch` matches exactly.
    string branchFilter;
    /// Branch to compare `branchFilter` against, per job name. Each ref is
    /// fetched with its own `--limit`, since one recency window is dominated
    /// by whichever ref was pushed last.
    ///
    /// Only meaningful when both refs actually run the workflow. A
    /// `pull_request`-triggered workflow never runs on `main`, so comparing
    /// against `main` yields an empty baseline — use `splitAt` there.
    string baselineBranch;
    /// Split the fetched jobs at this instant and compare the two halves per
    /// job name: before is the baseline, at-or-after the candidate. The axis
    /// that answers "slower than before" without needing two refs.
    string splitAt;
    /// Break the slowest job names down by step.
    bool showSteps;
    /// How many job names to expand under `--steps`.
    int stepJobs = 3;
    /// Show progress in a live region; without, nothing is drawn.
    bool live = true;
    /// Print the report; without, it is only returned.
    bool render = true;
    /// Print the report as JSON (`--json`) rather than tables.
    bool json;
}

/// The wall-clock between two ISO-8601 instants, or `Duration.zero` when
/// either is absent or unparseable (a step that never ran, a malformed stamp).
Duration spanOf(in Nullable!string from, in Nullable!string to) @safe nothrow
{
    if (from.isNull || to.isNull)
        return Duration.zero;
    try
        return SysTime.fromISOExtString(to.get) - SysTime.fromISOExtString(from.get);
    catch (Exception)
        return Duration.zero;
}

/// Parse a split pivot: a bare `YYYY-MM-DD` (midnight UTC) or a full ISO-8601
/// instant. The bare-date form is what a person types, and matching `--since`'s
/// accepted shape keeps the two flags interchangeable in a command line.
SysTime parseSplitInstant(string s) @safe
{
    import std.exception : enforce;

    enforce(s.length >= 10, "expected YYYY-MM-DD or an ISO-8601 instant, got '" ~ s ~ "'");
    return SysTime.fromISOExtString(s.length == 10 ? s ~ "T00:00:00Z" : s);
}

@("ci_stats.parseSplitInstant.bareDateIsMidnightUtc")
@safe unittest
{
    assert(parseSplitInstant("2026-08-05") == SysTime.fromISOExtString("2026-08-05T00:00:00Z"));
    assert(parseSplitInstant("2026-08-05T12:30:00Z")
        == SysTime.fromISOExtString("2026-08-05T12:30:00Z"));
}

@("ci_stats.compareByLabel.oneSidedLabelsSurvive")
@safe unittest
{
    // A job that exists on only one side is itself a finding, so it must not
    // be dropped — it renders with an empty count on the missing side.
    auto rows = compareByLabel(
        [NamedAggregate("gone", "", JobStats(count: 2))],
        [NamedAggregate("new", "", JobStats(count: 3))],
    );
    assert(rows.length == 2);
    assert(rows[0].label == "new" && rows[0].baseline.count == 0);
    assert(rows[1].label == "gone" && rows[1].candidate.count == 0);
}

/**
The steps of a job that carry both timestamps; `untimed` counts those that
do not, which have no duration to report (ci task-DAG §5.7: missing timing
never becomes a zero-duration observation).
*/
Step[] toSteps(in GhStep[] steps, ref size_t untimed) @safe
{
    Step[] result;
    foreach (s; steps)
    {
        // Both timestamps, and both parse: else no duration is known.
        bool timed = !s.startedAt.isNull && !s.completedAt.isNull;
        if (timed)
            try
            {
                cast(void) SysTime.fromISOExtString(s.startedAt.get);
                cast(void) SysTime.fromISOExtString(s.completedAt.get);
            }
            catch (Exception)
                timed = false;
        if (!timed)
        {
            ++untimed;
            continue;
        }
        result ~= Step(
            name: s.name,
            duration: spanOf(s.startedAt, s.completedAt),
            conclusion: s.conclusion.isNull ? "" : s.conclusion.get,
        );
    }
    return result;
}

/// What a report is missing (ci task-DAG §5.7): its kind, as the JSON
/// `degradations[]` names it, what it says, and the runs it omits.
struct Degradation
{
    string kind;   /// `partialPopulation`, `partialComparison`, `missingStepTiming`, `missingRunnerLabels`
    string detail; ///
    long[] runs;   /// the omitted run ids, for `partialPopulation`
}

/**
Where a stats run's progress goes: a task list in a live region, or
nowhere. `lines` keeps each line it was given, so a caller can check what
was shown (no token, ci task-DAG M11).
*/
private struct Progress
{
    TaskReporter* tasks;
    string[] lines;

    size_t add(string label)
    {
        lines ~= label;
        return tasks is null ? 0 : tasks.add(label);
    }

    void start(size_t id) { if (tasks !is null) tasks.start(id); }

    void note(size_t id, string line)
    {
        lines ~= line;
        if (tasks !is null)
            tasks.output(id, line);
    }

    void succeed(size_t id, string detail)
    {
        lines ~= detail;
        if (tasks !is null)
            tasks.succeed(id, detail);
    }

    void fail(size_t id, string detail)
    {
        lines ~= detail;
        if (tasks !is null)
            tasks.fail(id, detail);
    }
}

/// High-level entry: templated so callers (or tests) can inject a fetcher
/// that directly returns T without network.
Result!Report runCiStats(alias fetchJson)(in CiStatsOptions opts)
{
    import std.algorithm.comparison : min;
    import std.conv : to;

    if (opts.repo.length == 0)
        return failure!Report("repo is required (owner/repo)");

    // `StatsCommand.run` validates the options before any request; this guards
    // the templated entry that tests/other callers invoke directly. A non-positive
    // limit would otherwise promote to a huge size_t in the loop/slice below.
    if (opts.limit <= 0)
        return failure!Report("--limit must be a positive integer");

    string authHeader = opts.token.length ? "Bearer " ~ opts.token : null;

    // The token is a header only: no URL, progress line or error holds it.
    string scrubbed(string s) => opts.token.length ? s.replace(opts.token, "<token>") : s;

    const theme = makeTheme(detectTermCaps());
    Progress progress;
    typeof(stdoutLiveRegion()) region;
    TaskReporter reporter;
    if (opts.live)
    {
        region = stdoutLiveRegion();
        reporter = TaskReporter(&region, theme);
        progress.tasks = &reporter;
    }
    scope (exit)
        if (opts.live)
            region.finish();

    // 1. Fetch runs (paginated)
    const runsId = progress.add("fetch workflow runs");
    progress.start(runsId);

    GhWorkflowRun[] runs;
    bool[long] seenRuns;  // dedup by run.id: created-desc pages shift when runs start mid-fetch
    const perPage = 100;
    string baseUrl = "https://api.github.com/repos/" ~ opts.repo ~ "/actions/runs";

    // A comparison needs a *balanced* window. Runs come back created-desc, so
    // one shared window is dominated by whichever ref was pushed most recently
    // — asking for 120 runs while iterating on a branch returned 24 runs for
    // the branch and zero for `main`, making every delta unmeasurable. Fetch
    // each ref separately (the API filters server-side on `branch=`) so both
    // sides get `--limit` runs of their own.
    string[] refsToFetch = opts.baselineBranch.length
        ? [opts.branchFilter, opts.baselineBranch]
        : [opts.branchFilter];  // a single "" element means unfiltered

    foreach (wantRef; refsToFetch)
    {
    const target = runs.length + opts.limit;
    int page = 1;
    while (runs.length < target)
    {
        string url = baseUrl ~ "?per_page=" ~ perPage.to!string ~ "&page=" ~ page.to!string;
        if (opts.since.length)
            url ~= "&created=" ~ encodeComponent(">=" ~ opts.since);
        if (wantRef.length)
            url ~= "&branch=" ~ encodeComponent(wantRef);

        // §5.7: no run list, or no authority to read it, is a failure.
        auto r = fetchJson!GhRunsResponse(url, "GET", null, makeAuthHeaders(authHeader));
        if (r.hasError)
        {
            const why = scrubbed(r.error);
            progress.fail(runsId, why);
            return failure!Report(why);
        }

        auto rawPage = r.value.workflowRuns;
        if (rawPage.length == 0)
            break;

        foreach (run; rawPage)
        {
            if (run.id in seenRuns)
                continue;
            seenRuns[run.id] = true;

            if (opts.workflowFilter.length)
            {
                const nameMatch = !run.name.isNull && run.name.get.canFind(opts.workflowFilter);
                if (!nameMatch && !run.path.canFind(opts.workflowFilter))
                    continue;
            }

            runs ~= run;
            if (runs.length >= target)
                break;
        }

        progress.note(runsId, text(runs.length, " runs so far"));

        // Break on the RAW page length — a short *filtered* page is not the last page.
        if (rawPage.length < perPage)
            break;
        ++page;
    }
    }

    progress.succeed(runsId, text(runs.length, " runs"));

    Report report;
    report.repo = opts.repo;
    if (runs.length == 0)
    {
        // §5.7: a requested comparison with no run has no side to compare.
        if (opts.splitAt.length || opts.baselineBranch.length)
            return failure!Report("no workflow run matched, so neither side of the comparison has an observation");
        report.progress = progress.lines;
        if (opts.render)
            renderOutcome(report, opts.json, theme);
        return success(report);
    }

    // 2. For each run, fetch jobs (with progress)
    const jobsId = progress.add("fetch jobs for runs");
    progress.start(jobsId);

    Job[] allJobs;
    long[] omitted;     // runs whose jobs could not be fetched: the population is partial
    string lastJobsError;
    foreach (i, run; runs)
    {
        // The run's display name (workflow_name, else the run name) — used for every job.
        const wf = run.workflowName.isNull
            ? (run.name.isNull ? "" : run.name.get)
            : run.workflowName.get;

        // Paginate the jobs endpoint (SPEC §6.1): a large matrix can exceed one page.
        GhJob[] runJobs;
        int jobsPage = 1;
        bool runFailed = false;
        while (true)
        {
            string jobsUrl = "https://api.github.com/repos/" ~ opts.repo
                ~ "/actions/runs/" ~ run.id.to!string
                ~ "/jobs?per_page=" ~ perPage.to!string ~ "&page=" ~ jobsPage.to!string;

            auto jr = fetchJson!GhJobsResponse(jobsUrl, "GET", null, makeAuthHeaders(authHeader));
            if (jr.hasError)
            {
                lastJobsError = scrubbed(jr.error);
                // §5.7: no authority to read the jobs, or a response that
                // does not decode, fails the report; anything else omits
                // the run.
                if (authoritativeFailure(lastJobsError))
                {
                    const why = text("the jobs of run ", run.id, ": ", lastJobsError);
                    progress.fail(jobsId, why);
                    return failure!Report(why);
                }
                runFailed = true;
                break;
            }

            runJobs ~= jr.value.jobs;
            if (jr.value.jobs.length < perPage)
                break;
            ++jobsPage;
        }

        if (runFailed)
        {
            // A run is counted whole or not at all: its jobs' earlier pages
            // are dropped with it.
            omitted ~= run.id;
            progress.note(jobsId, text("warning: the jobs of run ", run.id, " could not be fetched: ", lastJobsError));
            continue;
        }

        foreach (ghJob; runJobs)
        {
            size_t untimed;
            const dur = spanOf(ghJob.startedAt, ghJob.completedAt);
            SysTime started;
            if (!ghJob.startedAt.isNull)
                try
                    started = SysTime.fromISOExtString(ghJob.startedAt.get);
                catch (Exception) { /* leave unset; the split treats it as oldest */ }

            string rname = ghJob.runnerName.isNull ? "" : ghJob.runnerName.get;
            string concl = ghJob.conclusion.isNull ? "" : ghJob.conclusion.get;
            allJobs ~= Job(
                name: ghJob.name,
                workflow: wf,
                duration: dur,
                labels: ghJob.labels,
                runnerName: rname,
                conclusion: concl,
                branch: run.headBranch.isNull ? "" : run.headBranch.get,
                startedAt: started,
                steps: opts.showSteps ? toSteps(ghJob.steps, untimed) : null,
                untimedSteps: untimed,
            );
        }

        progress.note(jobsId, text(i + 1, " / ", runs.length, " runs"));
    }

    // §5.7: with no complete run left there is no authoritative population.
    if (omitted.length == runs.length)
    {
        const why = text("the jobs of none of the ", runs.length, " runs could be fetched: ", lastJobsError);
        progress.fail(jobsId, why);
        return failure!Report(why);
    }
    if (omitted.length)
        report.degradations ~= Degradation("partialPopulation", text(omitted.length, " of ", runs.length,
            " runs omitted, their jobs could not be fetched: ", omitted.map!(id => id.to!string).join(", ")), omitted);

    string jobsDetail = text(jobsWithDuration(allJobs).walkLength, " jobs with duration");
    if (omitted.length)
        jobsDetail ~= text("; ", omitted.length, " run(s) omitted, totals partial");
    progress.succeed(jobsId, jobsDetail);

    // 3. Pure pipeline processing.
    // No workflow re-filter here: runs were already filtered on name/path at fetch
    // time (SPEC §3), and Job.workflow holds only the display name.
    auto filtered = jobsWithDuration(allJobs).array;

    if (opts.conclusionFilter.length)
        filtered = filtered.filter!(j => j.conclusion == opts.conclusionFilter).array;

    report.overall = computeStats(filtered);
    report.byRunner = aggregateByRunner(filtered);
    report.slowJobs = topSlowJobs(filtered, 5);
    report.byJob = aggregateByJobName(filtered);
    // Each view's missing metadata, over the jobs it counts.
    if (const unlabelled = filtered.count!(j => !j.labels.length))
        report.degradations ~= Degradation("missingRunnerLabels",
            text(unlabelled, " jobs carry no runner labels; the runner view counts them as (unknown)"));

    // 4. Regression views. `--baseline` splits the same window into two
    // populations and compares them per job name; without it, the per-job
    // table is still the first thing to look at, since the overall total
    // hides which named job moved.

    // Which axis splits the population in two — time, branch, or neither.
    bool delegate(in Job) @safe isCandidate;

    if (opts.splitAt.length)
    {
        SysTime pivot;
        try
            pivot = parseSplitInstant(opts.splitAt);
        catch (Exception e)
            return failure!Report("--split: " ~ e.msg);

        isCandidate = (in Job j) => j.startedAt >= pivot;
        report.baseLabel = "before " ~ opts.splitAt;
        report.candidateLabel = "since " ~ opts.splitAt;
    }
    else if (opts.baselineBranch.length)
    {
        isCandidate = (in Job j) => j.branch == opts.branchFilter;
        report.baseLabel = opts.baselineBranch;
        report.candidateLabel = opts.branchFilter;
    }

    size_t untimedSteps;
    if (isCandidate !is null)
    {
        auto baseJobs = filtered.filter!(j => !isCandidate(j)).array;
        auto candJobs = filtered.filter!(j => isCandidate(j)).array;
        // §5.7: a requested side with no complete observation fails; one
        // short of runs the population omits is partial, and says so.
        foreach (side; [tuple(report.baseLabel, baseJobs.length), tuple(report.candidateLabel, candJobs.length)])
            if (side[1] == 0)
                return failure!Report(text("the comparison side `", side[0], "` has no complete observation",
                    omitted.length ? text(" (", omitted.length, " runs omitted)") : ""));
        if (omitted.length)
            report.degradations ~= Degradation("partialComparison",
                "both sides are compared over the complete runs only");
        report.comparison = compareByLabel(aggregateByJobName(baseJobs), aggregateByJobName(candJobs));
    }

    if (opts.showSteps)
        foreach (agg; report.byJob.take(opts.stepJobs))
        {
            auto jobsOfName = filtered.filter!(j => j.name == agg.label).array;
            foreach (ref j; jobsOfName)
                untimedSteps += j.untimedSteps;
            if (isCandidate is null)
                report.steps ~= StepView(agg.label, aggregateByStep(jobsOfName), null);
            else
                report.steps ~= StepView(agg.label, null, compareByLabel(
                    aggregateByStep(jobsOfName.filter!(j => !isCandidate(j))),
                    aggregateByStep(jobsOfName.filter!(j => isCandidate(j)))));
        }

    if (untimedSteps)
        report.degradations ~= Degradation("missingStepTiming",
            text(untimedSteps, " steps carry no valid timing and are left out of the step views"));
    report.progress = progress.lines;
    if (opts.render)
        renderOutcome(report, opts.json, theme);
    return success(report);
}

/// One job name's steps: aggregated, or compared across the split.
struct StepView
{
    string job;                ///
    NamedAggregate[] steps;    /// without a comparison
    Comparison[] comparison;   /// with one
}

/// What `ci stats` found.
struct Report
{
    string repo;              ///
    JobStats overall;         ///
    RunnerAggregate[] byRunner; ///
    Job[] slowJobs;           ///
    NamedAggregate[] byJob;   ///
    Comparison[] comparison;  ///
    string baseLabel, candidateLabel; /// the comparison's sides, when one was asked for
    StepView[] steps;         ///
    Degradation[] degradations; /// §5.7: empty only for a complete report
    string[] progress;         /// the progress lines the run showed, live or not

    /// Whether any total counts a partial population.
    bool partial() const scope @safe pure nothrow
        => degradations.canFind!(d => d.kind == "partialPopulation");
}

/// The report as `--json` prints it (ci task-DAG §5.7): its totals, its
/// views, and `degradations[]`, never absent and empty only when complete.
string reportJson(const Report r) @safe
{
    import std.json : JSONValue;

    static JSONValue statsJson(in JobStats s)
        => JSONValue(["count": JSONValue(s.count), "totalMs": JSONValue(s.total.total!"msecs"),
            "minMs": JSONValue(s.min.total!"msecs"), "maxMs": JSONValue(s.max.total!"msecs"),
            "meanMs": JSONValue(s.mean.total!"msecs"), "medianMs": JSONValue(s.median.total!"msecs"),
            "p95Ms": JSONValue(s.p95.total!"msecs")]);
    JSONValue[] runners, jobs, slow, comparison, degradations, steps;
    foreach (ref a; r.byRunner)
        runners ~= JSONValue(["runner": JSONValue(a.runnerType), "stats": statsJson(a.stats)]);
    foreach (ref a; r.byJob)
        jobs ~= JSONValue(["job": JSONValue(a.label), "stats": statsJson(a.stats)]);
    foreach (ref j; r.slowJobs)
        slow ~= JSONValue(["job": JSONValue(j.name), "workflow": JSONValue(j.workflow),
            "durationMs": JSONValue(j.duration.total!"msecs"), "runner": JSONValue(j.runnerName)]);
    foreach (ref c; r.comparison)
        comparison ~= JSONValue(["job": JSONValue(c.label), "baseline": statsJson(c.baseline),
            "candidate": statsJson(c.candidate)]);
    foreach (ref v; r.steps)
    {
        JSONValue[] of;
        foreach (ref a; v.steps)
            of ~= JSONValue(["step": JSONValue(a.label), "stats": statsJson(a.stats)]);
        foreach (ref c; v.comparison)
            of ~= JSONValue(["step": JSONValue(c.label), "baseline": statsJson(c.baseline),
                "candidate": statsJson(c.candidate)]);
        steps ~= JSONValue(["job": JSONValue(v.job), "steps": JSONValue(of)]);
    }
    foreach (ref d; r.degradations)
    {
        JSONValue[] runs;
        foreach (id; d.runs)
            runs ~= JSONValue(id);
        degradations ~= JSONValue(["kind": JSONValue(d.kind), "detail": JSONValue(d.detail),
            "runs": JSONValue(runs)]);
    }
    JSONValue root = ["repo": JSONValue(r.repo), "partial": JSONValue(r.partial), "overall": statsJson(r.overall),
        "byRunner": JSONValue(runners), "byJob": JSONValue(jobs), "slowJobs": JSONValue(slow),
        "comparison": JSONValue(comparison), "steps": JSONValue(steps), "degradations": JSONValue(degradations)];
    if (r.baseLabel.length)
    {
        root["baseline"] = r.baseLabel;
        root["candidate"] = r.candidateLabel;
    }
    return root.toString;
}

/// Prints `r`: the JSON, or the tables after any degradation's warning.
private void renderOutcome(ref Report r, bool json, in Theme theme)
{
    import sparkles.base.logger : warning;

    if (json)
    {
        writeln(reportJson(r));
        return;
    }
    // §5.7: a degraded report never looks like a complete one.
    foreach (ref d; r.degradations)
        warning(i"$(d.kind): $(d.detail)");
    renderReport(r.overall, r.byRunner, r.slowJobs, theme);
    if (r.comparison.length || r.baseLabel.length)
        renderComparison(r.comparison, r.baseLabel, r.candidateLabel);
    else
        renderByLabel(r.byJob, "By Job Name");
    foreach (ref v; r.steps)
        if (v.comparison.length)
            renderComparison(v.comparison, r.baseLabel, r.candidateLabel ~ " — " ~ v.job);
        else
            renderByLabel(v.steps, "Steps of " ~ v.job);
    if (r.partial)
        warning(i"the totals above count a partial population");
}

// ---------------------------------------------------------------------------
// M11's fixtures (ci task-DAG §5.7): canned GitHub responses, keyed by URL.
// ---------------------------------------------------------------------------

version (unittest)
{
    // The response each URL gets: a JSON body, or `!<error>` for a failed request.
    private string[string] canned; // thread-local: each test its own
    // The authorization each request carried.
    private string[] authSeen;

    private Result!T cannedFetch(T)(string url, string method = "GET", string body = null,
        string[string] headers = null)
    {
        if (auto auth = "Authorization" in headers)
            authSeen ~= *auth;
        auto response = url in canned;
        if (response is null)
            return failure!T("GitHub API HTTP 404: no fixture for " ~ url);
        if ((*response).length && (*response)[0] == '!')
            return failure!T((*response)[1 .. $]);
        auto decoded = fromJSON!T(parseJSON(*response));
        if (decoded.hasError)
            return failure!T("JSON decode error: " ~ decoded.error.toString);
        return success(decoded.value);
    }

    private enum fixtureRepo = "o/r";
    private enum fixtureToken = "ghp_fixtureSecretToken";
    private string runsUrl(int page = 1)
        => text("https://api.github.com/repos/", fixtureRepo, "/actions/runs?per_page=100&page=", page);
    private string jobsUrl(long run, int page = 1)
        => text("https://api.github.com/repos/", fixtureRepo, "/actions/runs/", run, "/jobs?per_page=100&page=", page);
    private string runJson(long id, string branch)
        => text(`{"id": `, id, `, "name": "ci", "path": ".github/workflows/ci.yml", "workflow_name": "ci", `
            ~ `"head_branch": "`, branch, `"}`);
    // One job of `seconds`, started at `minute` past midnight on 2026-11-01,
    // with labels and a timed and an untimed step unless told otherwise.
    private string jobJson(string name, int minute, int seconds, string labels = `["ubuntu-latest"]`)
        => text(`{"id": 1, "name": "`, name, `", "conclusion": "success", `
            ~ `"started_at": "2026-11-01T00:`, minute < 10 ? "0" : "", minute, `:00Z", `
            ~ `"completed_at": "2026-11-01T00:`, minute < 10 ? "0" : "", minute, `:`, seconds < 10 ? "0" : "", seconds,
            `Z", "labels": `, labels, `, "runner_name": "r", "steps": [`
            ~ `{"name": "build", "conclusion": "success", "started_at": "2026-11-01T00:00:00Z", `
            ~ `"completed_at": "2026-11-01T00:00:05Z"}, {"name": "skipped", "conclusion": "skipped"}]}`);
    private void fixture(string[string] responses)
    {
        canned = null;
        foreach (k, v; responses)
            canned[k] = v;
        authSeen = null;
    }
    private CiStatsOptions fixtureOptions()
    {
        auto o = CiStatsOptions(fixtureRepo, fixtureToken, 5);
        o.live = false;
        o.render = false;
        return o;
    }
    // No line the run showed, nor its outcome, holds the token; every
    // request carried it as its header.
    private void assertTokenOnlyInHeaders(in Result!Report r)
    {
        import std.algorithm.searching : all;

        if (r.hasError)
            assert(!r.error.canFind(fixtureToken), r.error);
        else
        {
            foreach (l; r.value.progress)
                assert(!l.canFind(fixtureToken), l);
            assert(!reportJson(r.value).canFind(fixtureToken));
        }
        assert(authSeen.length && authSeen.all!(a => a == "Bearer " ~ fixtureToken));
    }
}

@("ci_stats.fixtures.complete")
@system unittest
{
    fixture([runsUrl(): `{"total_count": 2, "workflow_runs": [` ~ runJson(1, "main") ~ `, ` ~ runJson(2, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 1, "jobs": [` ~ jobJson("test", 1, 30) ~ `]}`,
        jobsUrl(2): `{"total_count": 1, "jobs": [` ~ jobJson("test", 2, 50) ~ `]}`]);
    const r = runCiStats!cannedFetch(fixtureOptions());
    assert(r.hasValue, r.error);
    assert(r.value.overall.count == 2 && !r.value.degradations.length && !r.value.partial);
    assert(reportJson(r.value).canFind(`"degradations":[]`), reportJson(r.value));
    assertTokenOnlyInHeaders(r);
}

@("ci_stats.fixtures.partial")
@system unittest
{
    fixture([runsUrl(): `{"total_count": 3, "workflow_runs": [` ~ runJson(1, "main") ~ `, ` ~ runJson(2, "main")
            ~ `, ` ~ runJson(3, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 1, "jobs": [` ~ jobJson("test", 1, 30) ~ `]}`,
        jobsUrl(2): "!GitHub API HTTP 502: bad gateway for " ~ fixtureToken,
        jobsUrl(3): `{"total_count": 1, "jobs": [` ~ jobJson("test", 3, 40) ~ `]}`]);
    const r = runCiStats!cannedFetch(fixtureOptions());
    assert(r.hasValue, "one failed jobs page after complete runs remain is degraded, not failed: " ~ r.error);
    assert(r.value.partial && r.value.overall.count == 2, "only the complete population is counted");
    assert(r.value.degradations.length == 1 && r.value.degradations[0].kind == "partialPopulation"
        && r.value.degradations[0].runs == [2], text(r.value.degradations));
    const json = reportJson(r.value);
    assert(json.canFind(`"partial":true`) && json.canFind(`"kind":"partialPopulation"`), json);
    assertTokenOnlyInHeaders(r);

    // With no complete run there is no authoritative population.
    fixture([runsUrl(): `{"total_count": 1, "workflow_runs": [` ~ runJson(1, "main") ~ `]}`,
        jobsUrl(1): "!GitHub API HTTP 502: bad gateway"]);
    assert(runCiStats!cannedFetch(fixtureOptions()).hasError);
}

@("ci_stats.fixtures.emptyComparison")
@system unittest
{
    fixture([runsUrl(): `{"total_count": 2, "workflow_runs": [` ~ runJson(1, "main") ~ `, ` ~ runJson(2, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 1, "jobs": [` ~ jobJson("test", 1, 30) ~ `]}`,
        jobsUrl(2): `{"total_count": 1, "jobs": [` ~ jobJson("test", 2, 50) ~ `]}`]);
    auto o = fixtureOptions();
    // Every job started before the split: the candidate side is empty.
    o.splitAt = "2026-11-02";
    const empty = runCiStats!cannedFetch(o);
    assert(empty.hasError && empty.error.canFind("no complete observation"), empty.hasError ? empty.error : "passed");
    // Split between them: both sides observed, and compared.
    o.splitAt = "2026-11-01T00:02:00Z";
    const both = runCiStats!cannedFetch(o);
    assert(both.hasValue && both.value.comparison.length == 1 && !both.value.degradations.length, both.error);
}

@("ci_stats.fixtures.authenticationFailure")
@system unittest
{
    fixture([runsUrl(): "!GitHub API HTTP 401: Bad credentials"]);
    const r = runCiStats!cannedFetch(fixtureOptions());
    assert(r.hasError && r.error.canFind("401"), "no authority to read the run list fails the report");
    assertTokenOnlyInHeaders(r);
}

@("ci_stats.fixtures.optionalMetadata")
@system unittest
{
    fixture([runsUrl(): `{"total_count": 1, "workflow_runs": [` ~ runJson(1, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 2, "jobs": [` ~ jobJson("test", 1, 30, "[]") ~ `, `
            ~ jobJson("lint", 2, 10) ~ `]}`]);
    auto o = fixtureOptions();
    o.showSteps = true;
    const r = runCiStats!cannedFetch(o);
    assert(r.hasValue, r.error);
    // Missing labels and step timing degrade only their views.
    assert(!r.value.partial && r.value.overall.count == 2);
    string[] kinds;
    foreach (ref d; r.value.degradations)
        kinds ~= d.kind;
    assert(kinds == ["missingRunnerLabels", "missingStepTiming"], text(kinds));
    // An untimed step is no zero-duration observation.
    foreach (ref v; r.value.steps)
        foreach (ref s; v.steps)
            assert(s.label != "skipped" && s.stats.min > Duration.zero, s.label);
}

@("ci_stats.fixtures.authoritativeJobsFailures")
@system unittest
{
    // A 401 or an undecodable response on a run's jobs fails the report,
    // whatever other runs gave.
    foreach (bad; ["!GitHub API HTTP 401: Bad credentials", `{"total_count": "many", "jobs": 7}`])
    {
        fixture([runsUrl(): `{"total_count": 2, "workflow_runs": [` ~ runJson(1, "main") ~ `, ` ~ runJson(2, "main") ~ `]}`,
            jobsUrl(1): `{"total_count": 1, "jobs": [` ~ jobJson("test", 1, 30) ~ `]}`,
            jobsUrl(2): bad]);
        assert(runCiStats!cannedFetch(fixtureOptions()).hasError, bad);
    }
}

@("ci_stats.fixtures.laterJobsPageFails")
@system unittest
{
    import std.array : join;
    import std.range : repeat;

    // The first page of run 2's jobs is full, so a second is asked for, and
    // fails: run 2 is omitted whole, its first page with it.
    const full = `{"total_count": 101, "jobs": [` ~ jobJson("matrix", 2, 20).repeat(100).join(", ") ~ `]}`;
    fixture([runsUrl(): `{"total_count": 2, "workflow_runs": [` ~ runJson(1, "main") ~ `, ` ~ runJson(2, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 1, "jobs": [` ~ jobJson("test", 1, 30) ~ `]}`,
        jobsUrl(2): full, jobsUrl(2, 2): "!GitHub API HTTP 502: bad gateway"]);
    const r = runCiStats!cannedFetch(fixtureOptions());
    assert(r.hasValue && r.value.partial && r.value.overall.count == 1, r.hasError ? r.error : text(r.value.overall));
    assert(r.value.degradations[0].runs == [2] && r.value.degradations[0].detail.canFind(": 2"));
}

@("ci_stats.fixtures.emptyWindowComparison")
@system unittest
{
    fixture([runsUrl(): `{"total_count": 0, "workflow_runs": []}`]);
    auto o = fixtureOptions();
    assert(!runCiStats!cannedFetch(o).hasError, "an empty window without a comparison is an empty report");
    o.splitAt = "2026-11-01";
    assert(runCiStats!cannedFetch(o).hasError, "a comparison over no run has no side");
}

@("ci_stats.fixtures.metadataOverTheCountedJobs")
@system unittest
{
    // An unlabelled job the conclusion filter leaves out degrades nothing;
    // `--json` carries the step views.
    fixture([runsUrl(): `{"total_count": 1, "workflow_runs": [` ~ runJson(1, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 2, "jobs": [` ~ jobJson("lint", 2, 10)
            ~ `, {"id": 2, "name": "cancelled", "conclusion": "cancelled", "started_at": "2026-11-01T00:03:00Z", `
            ~ `"completed_at": "2026-11-01T00:03:09Z", "labels": [], "steps": []}]}`]);
    auto o = fixtureOptions();
    o.conclusionFilter = "success";
    o.showSteps = true;
    const r = runCiStats!cannedFetch(o);
    assert(r.hasValue, r.error);
    foreach (ref d; r.value.degradations)
        assert(d.kind != "missingRunnerLabels", d.detail);
    const json = reportJson(r.value);
    assert(json.canFind(`"steps":[{`) && json.canFind(`"step":"build"`), json);
}

@("ci_stats.fixtures.absentMetadata")
@system unittest
{
    // A job with no `labels` or `steps` at all decodes; only the views that
    // read them degrade.
    fixture([runsUrl(): `{"total_count": 1, "workflow_runs": [` ~ runJson(1, "main") ~ `]}`,
        jobsUrl(1): `{"total_count": 1, "jobs": [{"id": 1, "name": "bare", "conclusion": "success", `
            ~ `"started_at": "2026-11-01T00:01:00Z", "completed_at": "2026-11-01T00:01:30Z"}]}`]);
    const r = runCiStats!cannedFetch(fixtureOptions());
    assert(r.hasValue, r.error);
    assert(r.value.overall.count == 1 && !r.value.partial);
    assert(r.value.degradations.length == 1 && r.value.degradations[0].kind == "missingRunnerLabels");
}
