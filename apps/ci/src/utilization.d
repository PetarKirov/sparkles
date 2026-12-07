/++
How busy each step of each CI job kept its runner (pipeline SPEC §7).

Every Linux and macOS job runs `ci/sampler.sh`, which records the machine's
CPU time and memory once a second. The report joins each job's samples with
its steps' start and end from the provider's API (OBJ1) and computes, per
step: the wall time, the CPU utilization as a fraction of all cores (mean and
95th percentile), the memory in use (mean and peak), the I/O pressure, and
the idle core-minutes. A long step that leaves most of its runner idle is an
under-utilization finding (CIP22): a scheduling or performance defect.

The parsing and the arithmetic are pure and tested here; the command fetches
the jobs and reads the sample files.
+/
module utilization;

import std.algorithm.iteration : filter, map, sum;
import std.algorithm.searching : canFind, startsWith;
import std.algorithm.sorting : sort;
import std.array : array, join, split;
import std.conv : ConvException, to;
import std.format : format;
import std.string : lineSplitter, strip;

import sparkles.base.expected : Expected, err, ok;
import perf_record : RecordedTask, TaskMetric, TaskOutcome;
import std.algorithm.comparison : max, min;

/// One sample: a point in time, the CPU busy fraction since the previous
/// sample, and the memory in use.
struct Sample
{
    long time; /// Unix seconds.
    double busy; /// Fraction of all cores busy since the previous sample, 0 to 1.
    ulong memUsedKiB; ///
    ulong memTotalKiB; ///
    double ioPressure = double.nan; /// `/proc/pressure/io`'s avg10, where the kernel has it.
}

/// A job's samples, and the runner that took them.
struct Samples
{
    string runner; /// The runner's name, as the provider's API reports it.
    string os; ///
    uint cores; ///
    Sample[] samples; ///
}

/**
Parse a sampler file. Linux lines carry cumulative CPU counters, so each
sample's busy fraction comes from the difference with the line before; the
first line yields no sample. macOS lines carry percentages already.
Malformed lines are skipped, not fatal: a sampler killed mid-line leaves one.
*/
Expected!(Samples, string) parseSamples(string text) @safe
{
    Samples result;
    bool header;
    ulong[8] previous;
    bool havePrevious;
    foreach (rawLine; text.lineSplitter)
    {
        const line = rawLine.strip;
        if (line.length == 0)
            continue;
        if (line.startsWith("# sampler "))
        {
            // `key=value` fields; a word without `=` continues the value
            // before it, since a runner's name has spaces ("GitHub Actions 7").
            string[2][] fields;
            foreach (word; line["# sampler ".length .. $].split(" "))
            {
                const eq = word.indexOfChar('=');
                if (eq > 0)
                    fields ~= [word[0 .. eq], word[eq + 1 .. $]];
                else if (fields.length)
                    fields[$ - 1][1] ~= " " ~ word;
            }
            foreach (field; fields)
            {
                const key = field[0], value = field[1];
                if (key == "runner")
                    result.runner = value;
                else if (key == "os")
                    result.os = value;
                else if (key == "cores")
                {
                    try
                        result.cores = value.to!uint;
                    catch (ConvException)
                        return err!Samples("the sampler header's cores is not a number: " ~ value);
                }
            }
            header = true;
            continue;
        }
        const f = line.split(" ");
        try
        {
            if (f.length >= 16 && f[1] == "cpu" && f[10] == "mem")
            {
                ulong[8] counters;
                foreach (k; 0 .. 8)
                    counters[k] = f[2 + k].to!ulong;
                Sample s;
                s.time = f[0].to!long;
                s.memTotalKiB = f[11].to!ulong;
                const available = f[12].to!ulong;
                s.memUsedKiB = s.memTotalKiB > available ? s.memTotalKiB - available : 0;
                if (f.length >= 17 && f[13] == "psi" && f[16] != "-")
                    s.ioPressure = f[16].to!double;
                if (havePrevious)
                {
                    ulong total, idle;
                    foreach (k; 0 .. 8)
                        total += counters[k] - previous[k];
                    // idle and iowait are the two states in which no work runs.
                    idle = (counters[3] - previous[3]) + (counters[4] - previous[4]);
                    s.busy = total ? double(total - idle) / total : 0;
                    result.samples ~= s;
                }
                previous = counters;
                havePrevious = true;
            }
            else if (f.length >= 8 && f[1] == "mac" && f[5] == "mem")
            {
                Sample s;
                s.time = f[0].to!long;
                s.busy = 1 - f[4].to!double / 100;
                const used = f[6].to!ulong, unused = f[7].to!ulong;
                s.memUsedKiB = used * 1024;
                s.memTotalKiB = (used + unused) * 1024;
                result.samples ~= s;
            }
        }
        catch (ConvException)
            continue;
    }
    if (!header)
        return err!Samples("not a sampler file: no `# sampler` header");
    return ok(result);
}

private ptrdiff_t indexOfChar(string s, char c) @safe pure nothrow @nogc
{
    foreach (i, x; s)
        if (x == c)
            return i;
    return -1;
}

///
@("utilization.parseSamples.linuxDeltas")
@safe
unittest
{
    enum text = "# sampler runner=GitHub-Actions-7 os=linux cores=4\n"
        ~ "100 cpu 0 0 0 1000 0 0 0 0 mem 16000 12000 psi 0.00 0.00 1.50\n"
        ~ "101 cpu 100 0 100 1200 0 0 0 0 mem 16000 10000 psi 0.00 0.00 2.50\n"
        ~ "102 cpu 1\n"
        ~ "103 cpu 400 0 100 1200 0 0 0 0 mem 16000 8000 psi - - -\n";
    const s = parseSamples(text);
    assert(s.hasValue, s.hasError ? s.error : "");
    assert(s.value.runner == "GitHub-Actions-7" && s.value.cores == 4);
    // GitHub's runner names have spaces; the name is the API's `runner_name`.
    const spaced = parseSamples("# sampler runner=GitHub Actions 1000049792 os=linux cores=4\n");
    assert(spaced.hasValue && spaced.value.runner == "GitHub Actions 1000049792", spaced.value.runner);
    assert(spaced.value.os == "linux" && spaced.value.cores == 4);
    assert(s.value.samples.length == 2, "the first line is the baseline; a torn line is skipped");
    assert(s.value.samples[0].busy == 0.5 && s.value.samples[0].memUsedKiB == 6000);
    assert(s.value.samples[0].ioPressure == 2.5);
    assert(s.value.samples[1].busy == 1.0 && s.value.samples[1].memUsedKiB == 8000);
    assert(parseSamples("1 cpu 1 2 3\n").hasError);
}

///
@("utilization.parseSamples.macos")
@safe
unittest
{
    const s = parseSamples("# sampler runner=mac-1 os=macos cores=3\n200 mac 10.0 15.0 75.0 mem 4096 12288\n");
    assert(s.hasValue && s.value.samples.length == 1);
    assert(s.value.samples[0].busy == 0.25);
    assert(s.value.samples[0].memTotalKiB == 16_384 * 1024);
}

/// What one step did with its runner (CIP21).
struct StepUse
{
    string job; ///
    string step; ///
    long start; /// Unix seconds.
    long end; ///
    uint cores; ///
    size_t samples; /// How many samples fell inside the step.
    double meanCpu = 0; /// Mean busy fraction of all cores.
    double p95Cpu = 0; ///
    ulong meanMemKiB; ///
    ulong peakMemKiB; ///
    ulong totalMemKiB; ///
    double meanIoPressure = double.nan; ///

    /// The step's wall time, in minutes.
    double wallMinutes() const @safe pure nothrow @nogc => (end - start) / 60.0;

    /// The core-minutes the step held and left idle.
    double idleCoreMinutes() const @safe pure nothrow @nogc => (1 - meanCpu) * cores * wallMinutes;
}

/// The figures of `samples` that fall within [start, end].
StepUse stepUse(in Samples s, string job, string step, long start, long end) @safe pure
{
    StepUse u;
    u.job = job;
    u.step = step;
    u.start = start;
    u.end = end;
    u.cores = s.cores;
    double[] busy;
    double io = 0;
    size_t ioCount;
    ulong memSum;
    foreach (x; s.samples)
    {
        if (x.time < start || x.time > end)
            continue;
        busy ~= x.busy;
        memSum += x.memUsedKiB;
        if (x.memUsedKiB > u.peakMemKiB)
            u.peakMemKiB = x.memUsedKiB;
        u.totalMemKiB = x.memTotalKiB;
        if (x.ioPressure == x.ioPressure)
        {
            io += x.ioPressure;
            ++ioCount;
        }
    }
    u.samples = busy.length;
    if (busy.length)
    {
        u.meanCpu = busy.sum / busy.length;
        auto sorted = busy.dup.sort.release;
        u.p95Cpu = sorted[(sorted.length * 95 + 99) / 100 - 1];
        u.meanMemKiB = memSum / busy.length;
    }
    if (ioCount)
        u.meanIoPressure = io / ioCount;
    return u;
}

///
@("utilization.stepUse.window")
@safe pure
unittest
{
    Samples s;
    s.cores = 4;
    foreach (t; 0 .. 100)
        s.samples ~= Sample(t, t < 50 ? 1.0 : 0.2, 1000, 2000);
    const u = stepUse(s, "test", "Test the shard", 50, 79);
    assert(u.samples == 30 && u.meanCpu > 0.199 && u.meanCpu < 0.201);
    assert(u.p95Cpu > 0.199 && u.p95Cpu < 0.201);
    // 30 s at 20% of 4 cores: 0.8 × 4 × 0.4833 min.
    assert(u.idleCoreMinutes > 1.54 && u.idleCoreMinutes < 1.55);
}

/**
A step's name as it appears in a metric id: lowercase letters and digits,
every other run of characters one `-`. `Test the shard's packages` is
`test-the-shard-s-packages`.
*/
string stepSlug(string step) @safe pure nothrow
{
    import std.ascii : isAlphaNum, toLower;

    string slug;
    bool gap;
    foreach (char c; step)
    {
        if (c.isAlphaNum)
        {
            if (gap && slug.length)
                slug ~= '-';
            slug ~= c.toLower;
            gap = false;
        }
        else
            gap = true;
    }
    return slug;
}

///
@("utilization.stepSlug.words")
@safe pure nothrow
unittest
{
    assert(stepSlug("Test the shard's packages") == "test-the-shard-s-packages");
    assert(stepSlug("  Run actions/checkout@v7 ") == "run-actions-checkout-v7");
    assert(stepSlug("") == "");
}

/**
The run record's tasks for `steps` (CIP23): one task `ci-job:<job>` per job,
from its first step's start to its last step's end, in nanoseconds since the
earliest step of all, passed unless `failedJobs` names it. Each step that
has samples adds three metrics, named after its `stepSlug`:
`ci.step.<slug>.cpu`, its mean CPU use in thousandths of all cores;
`ci.step.<slug>.mem`, its peak memory in use, in bytes; and
`ci.step.<slug>.idle`, the core time it left idle, in nanoseconds. A slug a
job already used gains `-2`, `-3`, and so on.
*/
RecordedTask[] jobTasks(in StepUse[] steps, in string[] failedJobs) @safe pure
{
    import std.math : round;

    if (!steps.length)
        return null;
    long origin = long.max;
    foreach (u; steps)
        if (u.start < origin)
            origin = u.start;
    RecordedTask[] tasks;
    size_t[string] index;
    bool[string][string] slugs;
    foreach (u; steps)
    {
        auto at = u.job in index;
        if (at is null)
        {
            index[u.job] = tasks.length;
            tasks ~= RecordedTask("ci-job:" ~ u.job,
                failedJobs.canFind(u.job) ? TaskOutcome.failed : TaskOutcome.passed,
                cast(ulong) (u.start - origin) * 1_000_000_000, cast(ulong) (u.end - origin) * 1_000_000_000);
            at = u.job in index;
        }
        auto t = &tasks[*at];
        t.startNs = min(t.startNs, cast(ulong) (u.start - origin) * 1_000_000_000);
        t.endNs = max(t.endNs, cast(ulong) (u.end - origin) * 1_000_000_000);
        if (!u.samples)
            continue;
        string slug = stepSlug(u.step);
        if (!slug.length)
            slug = "step";
        const bare = slug;
        for (uint n = 2; slug in slugs.require(u.job, null); ++n)
            slug = bare ~ "-" ~ n.to!string;
        slugs[u.job][slug] = true;
        const wallNs = cast(double) (u.end - u.start) * 1e9;
        t.metrics ~= TaskMetric("ci.step." ~ slug ~ ".cpu", cast(ulong) round(u.meanCpu * 1000));
        t.metrics ~= TaskMetric("ci.step." ~ slug ~ ".mem", u.peakMemKiB * 1024);
        t.metrics ~= TaskMetric("ci.step." ~ slug ~ ".idle", cast(ulong) round((1 - u.meanCpu) * u.cores * wallNs));
    }
    return tasks;
}

///
@("utilization.jobTasks.metricsPerStep")
@safe pure
unittest
{
    StepUse a = {job: "test (x, 1/2)", step: "Test the shard", start: 100, end: 160, cores: 4,
        samples: 60, meanCpu: 0.25, peakMemKiB: 2048};
    StepUse b = {job: "test (x, 1/2)", step: "Test the shard", start: 160, end: 170, cores: 4,
        samples: 10, meanCpu: 1.0, peakMemKiB: 1};
    StepUse c = {job: "lint", step: "Checkout", start: 90, end: 95, cores: 2};
    const tasks = jobTasks([a, b, c], ["lint"]);
    assert(tasks.length == 2);
    assert(tasks[0].id == "ci-job:test (x, 1/2)" && tasks[0].outcome == TaskOutcome.passed);
    assert(tasks[0].startNs == 10_000_000_000 && tasks[0].endNs == 80_000_000_000);
    ulong metric(in RecordedTask t, string id)
    {
        foreach (m; t.metrics)
            if (m.id == id)
                return m.value;
        assert(0, "no metric " ~ id);
    }
    assert(metric(tasks[0], "ci.step.test-the-shard.cpu") == 250);
    assert(metric(tasks[0], "ci.step.test-the-shard.mem") == 2048 * 1024);
    // 60 s at 25% of 4 cores leaves 3 core-minutes idle.
    assert(metric(tasks[0], "ci.step.test-the-shard.idle") == 180_000_000_000);
    assert(metric(tasks[0], "ci.step.test-the-shard-2.cpu") == 1000, "a repeated name gains -2");
    assert(tasks[1].id == "ci-job:lint" && tasks[1].outcome == TaskOutcome.failed);
    assert(tasks[1].metrics.length == 0, "a step without samples has no figures");
}

/// Steps the repository does not control: their figures are reported, but
/// they raise no finding (CIP22).
bool uncontrolled(string step) @safe pure nothrow
{
    static immutable exact = ["Set up job", "Complete job", "Checkout", "Setup Nix", "Install Determinate Nix",
        "Start the sampler", "Stop the sampler", "Upload the samples"];
    return exact.canFind(step) || step.startsWith("Post ") || step.startsWith("Run actions/")
        || step.startsWith("Upload ") || step.startsWith("Cache ") || step.startsWith("Restore ");
}

/// The thresholds of a finding (CIP22).
struct Thresholds
{
    uint minStepMinutes = 5; ///
    uint minCpuPercent = 50; ///
    uint maxIdlePercent = 50; ///
}

/// The under-utilization findings of `steps`, one line each: every long,
/// controlled step below the CPU threshold, and every job whose idle share
/// of its controlled steps exceeds the idle threshold.
string[] findings(in StepUse[] steps, in Thresholds t) @safe
{
    string[] lines;
    double[string] idle, held;
    foreach (u; steps)
    {
        if (uncontrolled(u.step) || u.samples == 0)
            continue;
        idle[u.job] = idle.get(u.job, 0) + u.idleCoreMinutes;
        held[u.job] = held.get(u.job, 0) + u.cores * u.wallMinutes;
        if (u.wallMinutes >= t.minStepMinutes && u.meanCpu * 100 < t.minCpuPercent)
            lines ~= format("%s › %s: %.0f min at %.0f%% CPU of %d cores (%.0f idle core-minutes)",
                u.job, u.step, u.wallMinutes, u.meanCpu * 100, u.cores, u.idleCoreMinutes);
    }
    foreach (job; held.keys.sort)
        if (held[job] > 0 && idle[job] / held[job] * 100 > t.maxIdlePercent)
            lines ~= format("%s: %.0f%% of its %.0f core-minutes idle", job, idle[job] / held[job] * 100, held[job]);
    return lines;
}

///
@("utilization.findings.longIdleStep")
@safe
unittest
{
    StepUse busy = StepUse("test", "Build", 0, 300, 4, 300, 0.95);
    StepUse idle = StepUse("test", "Test the shard", 300, 2100, 4, 1800, 0.2);
    StepUse shortIdle = StepUse("test", "Tidy", 2100, 2340, 4, 240, 0.1);
    StepUse setup = StepUse("test", "Setup Nix", 0, 900, 4, 900, 0.05);
    const f = findings([busy, idle, shortIdle, setup], Thresholds.init);
    assert(f.length == 2, f.join("\n"));
    assert(f[0] == "test › Test the shard: 30 min at 20% CPU of 4 cores (96 idle core-minutes)", f[0]);
    assert(f[1].startsWith("test: "), "the job is mostly idle");
}

/// The report as Markdown: findings first, then every job's steps.
string report(in StepUse[] steps, in string[] found) @safe
{
    string md = "## Runner utilization\n\n";
    if (found.length)
    {
        md ~= "**Under-utilization findings** (pipeline CIP22):\n\n";
        foreach (f; found)
            md ~= "- " ~ f ~ "\n";
        md ~= "\n";
    }
    else
        md ~= "No under-utilization finding.\n\n";
    md ~= "Steps the repository controls that ran a minute or more:\n\n";
    md ~= "| Job | Step | Wall | Cores | CPU mean | CPU p95 | Memory mean / peak | Idle core-min |\n";
    md ~= "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |\n";
    foreach (u; steps)
        if (u.samples && !uncontrolled(u.step) && u.wallMinutes >= 1)
            md ~= format("| %s | %s | %.1f min | %d | %.0f%% | %.0f%% | %.1f / %.1f GiB | %.1f |\n", u.job, u.step,
                u.wallMinutes, u.cores, u.meanCpu * 100, u.p95Cpu * 100, u.meanMemKiB / 1048576.0,
                u.peakMemKiB / 1048576.0, u.idleCoreMinutes);
    return md;
}

/// Unix seconds of an ISO 8601 instant as GitHub writes it, or 0.
long unixSeconds(string iso) @safe
{
    import std.datetime.systime : SysTime;

    try
        return SysTime.fromISOExtString(iso).toUnixTime;
    catch (Exception)
        return 0;
}

/**
`ci pipeline utilization`: join the sample files in `dir` with the steps of
run `runId`'s attempt `attempt` and report (CIP21, CIP22). The report goes to
the step summary when there is one, and to `output` as Markdown. With
`record`, the figures are also written as a run record (CIP23), which
`perf append` takes to `refs/perf/data` with the run's other records; a
record that cannot be written is a warning, never a failure (OBD11).
*/
auto runUtilization(string dir, string repo, long runId, long attempt, string output, bool record = false)
{
    import std.file : append, dirEntries, readText, SpanMode, write;
    import std.process : environment;
    import std.stdio : stdout;
    import sparkles.core_cli.args : failRun, ranOk;
    import ci_stats : fetchAndDeserializeJson, GhJobsResponse;
    import commands.files : detectRepoRoot;
    import placements_run : loadPlacements;

    Thresholds t;
    if (const root = detectRepoRoot())
    {
        auto config = loadPlacements(root);
        if (config.hasValue)
        {
            t.minStepMinutes = config.value.utilization.minStepMinutes;
            t.minCpuPercent = config.value.utilization.minCpuPercent;
            t.maxIdlePercent = config.value.utilization.maxIdlePercent;
        }
    }

    Samples[string] byRunner;
    foreach (entry; dirEntries(dir, "*.samples", SpanMode.depth))
    {
        auto parsed = parseSamples(readText(entry.name));
        if (parsed.hasValue && parsed.value.runner.length)
            byRunner[parsed.value.runner] = parsed.value;
    }

    const token = environment.get("GITHUB_TOKEN", "");
    // The fetch layer sends GitHub's Accept, API version and User-Agent itself.
    string[string] headers = ["Authorization": "Bearer " ~ token];
    StepUse[] steps;
    string[] failedJobs;
    foreach (page; 1 .. 11)
    {
        auto jobs = fetchAndDeserializeJson!GhJobsResponse(format(
            "https://api.github.com/repos/%s/actions/runs/%d/attempts/%d/jobs?per_page=100&page=%d",
            repo, runId, attempt, page), "GET", null, headers);
        if (jobs.hasError)
            return failRun("listing the run's jobs: " ~ jobs.error);
        foreach (job; jobs.value.jobs)
        {
            if (job.runnerName.isNull || job.runnerName.get !in byRunner)
                continue;
            const samples = byRunner[job.runnerName.get];
            if (!job.conclusion.isNull && job.conclusion.get != "success")
                failedJobs ~= job.name;
            foreach (step; job.steps)
                if (!step.startedAt.isNull && !step.completedAt.isNull)
                    steps ~= stepUse(samples, job.name, step.name, unixSeconds(step.startedAt.get),
                        unixSeconds(step.completedAt.get));
        }
        if (jobs.value.jobs.length < 100)
            break;
    }
    const found = findings(steps, t);
    const md = report(steps, found);
    if (output.length)
        write(output, md);
    // `.length`: the default `""` is a non-null string, which an `if` on
    // the string itself takes as true.
    const summary = environment.get("GITHUB_STEP_SUMMARY", "");
    if (summary.length)
        append(summary, md);
    stdout.write(md);
    if (record)
        if (const why = writeStepRecord(steps, failedJobs))
        {
            import std.stdio : stderr;

            stderr.writeln("warning: ", why);
        }
    return ranOk();
}

/// Writes `steps` as a run record of this job (CIP23): the degradation, or
/// null when it was written.
private string writeStepRecord(in StepUse[] steps, in string[] failedJobs) @trusted
{
    import std.datetime.systime : SysTime;
    import commands.files : detectRepoRoot;
    import perf_record : encodeRecord, localRecordsRoot, writeRecord;
    import perf_run : collectFacts, currentProducer, currentRunId;

    const tasks = jobTasks(steps, failedJobs);
    if (!tasks.length)
        return null;
    long origin = long.max;
    foreach (u; steps)
        if (u.start < origin)
            origin = u.start;
    const root = detectRepoRoot();
    const facts = collectFacts(root, "pipeline utilization", null, "report", "");
    const runId = currentRunId("report");
    const t = SysTime.fromUnixTime(origin).toUTC;
    const startUtc = format("%04d-%02d-%02dT%02d:%02d:%02dZ", t.year, cast(int) t.month, t.day, t.hour,
        t.minute, t.second);
    const files = encodeRecord(runId, facts.provider.length ? "ci" : "local", startUtc, facts, tasks, null);
    return writeRecord(localRecordsRoot(), startUtc, runId, files, currentProducer(root));
}
