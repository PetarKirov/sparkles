/**
A run's memory and disks (ci task-DAG CIC23, task-DAG PLAN M7 items 4 to 7):
the predicted peak of every action, the memory budget the executor admits
them under (TDM18), the gate that holds or cancels admission on memory
pressure and on a file system running out of room (TDM19), the limit each
process runs under (TDM20), and the free space a run reports.

Each decision is a pure function of what it reads, tested with what a host
would answer; the reads themselves (`statvfs`, PSI, `/proc`) are thin.
*/
module run_resources;

import core.time : Duration, MonoTime, msecs, seconds;
import std.conv : text, to;

import sparkles.build_graph.execute : MemoryPeak, RunResources, RunStats, memoryIdentity;
import sparkles.build_primitives.task.executor : AdmissionGate;
import sparkles.build_primitives.task.model : TaskNode;

enum ulong mib = 1UL << 20; ///
enum ulong gib = 1UL << 30; ///

/**
Whether the run has its host to itself: a CI job on a runner of its own
(`CI` or `GITHUB_ACTIONS` set to `true`). Its 1-minute load then reflects only
the job's own earlier steps (installing Nix, building the development
shell) and says nothing about how much the run may use.
*/
bool dedicatedRunner(string ci, string githubActions) @safe pure nothrow @nogc
    => ci == "true" || githubActions == "true";

/// ditto
bool dedicatedRunner() @safe
{
    import std.process : environment;

    return dedicatedRunner(environment.get("CI", ""), environment.get("GITHUB_ACTIONS", ""));
}

/**
The load a run's capacity is cut by (TDM10): the host's 1-minute load, or
`hwLoadUnknown`, which applies no cap, on a dedicated runner. A shared host
keeps the cap, since other agents' work shows in its load; on a runner of its
own, a load read just after the job's setup left a 4-core runner one task at
a time for the whole run (pipeline P12).
*/
uint capacityLoad(uint loadCenti, bool dedicated) @safe pure nothrow @nogc
{
    import sparkles.base.hw_caps : hwLoadUnknown;

    return dedicated ? hwLoadUnknown : loadCenti;
}

@("run_resources.capacityLoad")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.hw_caps : explainResourceCaps, hwLoadUnknown;

    assert(dedicatedRunner("true", "") && dedicatedRunner("", "true"));
    assert(!dedicatedRunner("", "") && !dedicatedRunner("false", "false"));
    // A load of 3.5 leaves a 4-core shared host one worker, a runner all four.
    assert(explainResourceCaps(4, 8 * gib, capacityLoad(350, false)).workers == 1);
    assert(explainResourceCaps(4, 8 * gib, capacityLoad(350, true)).workers == 4);
    assert(capacityLoad(350, true) == hwLoadUnknown);
}

/// The host's CPU counters, from the aggregate line of `/proc/stat`: busy
/// and total jiffies, and the processors online (its `cpuN` lines).
struct HostCpu
{
    ulong busy;  ///
    ulong total; ///
    uint online; ///
}

/// Parses `/proc/stat`: busy is user, nice, system, irq, softirq and steal;
/// total adds idle and iowait. Empty (`total` zero) when it has no `cpu ` line.
HostCpu parseProcStat(const(char)[] text) @safe pure
{
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : startsWith;
    import std.ascii : isDigit;
    import std.conv : to;
    import std.string : lineSplitter;

    HostCpu c;
    foreach (line; text.lineSplitter)
    {
        if (line.startsWith("cpu ") || line == "cpu")
        {
            ulong[8] f;
            size_t i;
            foreach (word; line["cpu".length .. $].splitter(' '))
            {
                if (!word.length)
                    continue;
                if (i == f.length)
                    break;
                f[i++] = word.to!ulong;
            }
            // user nice system idle iowait irq softirq steal
            c.busy = f[0] + f[1] + f[2] + f[5] + f[6] + f[7];
            c.total = c.busy + f[3] + f[4];
        }
        else if (line.length > 3 && line.startsWith("cpu") && line[3].isDigit)
            ++c.online;
    }
    return c;
}

/// `usage_usec` of a cgroup's `cpu.stat`: the CPU time its processes and
/// its descendants' used; `ulong.max` when it has none.
ulong cpuUsageMicros(const(char)[] cpuStat) @safe pure
{
    import std.algorithm.searching : startsWith;
    import std.conv : to;
    import std.string : lineSplitter, strip;

    foreach (line; cpuStat.lineSplitter)
        if (line.startsWith("usage_usec "))
            return line["usage_usec ".length .. $].strip.to!ulong;
    return ulong.max;
}

/**
The work outside the run between two samples, in hundredths of a core
(TDM10): the host's busy time over the interval, as a share of its total
times its processors, less the CPU time the run's own cgroup used, `ownMicros`
over `elapsedMicros`. Zero when the counters did not advance.
*/
ulong externalCenti(HostCpu was, HostCpu now, ulong ownMicros, ulong elapsedMicros) @safe pure nothrow @nogc
{
    if (now.total <= was.total || now.busy < was.busy || !elapsedMicros)
        return 0;
    const host = (now.busy - was.busy) * 100 * now.online / (now.total - was.total);
    const own = ownMicros * 100 / elapsedMicros;
    return host > own ? host - own : 0;
}

/**
The tokens a run may hold now (TDM10): the processors online less the cores
the work outside the run keeps busy (`externalCenti`, rounded), at least one,
and at most the run's capacity, `ceiling`.
*/
uint cpuTokens(uint online, ulong externalCenti, uint ceiling) @safe pure nothrow @nogc
{
    const busy = (externalCenti + 50) / 100;
    const spare = online > busy ? online - busy : 1;
    const tokens = spare < ceiling ? spare : ceiling;
    return tokens ? cast(uint) tokens : 1;
}

/// TDM10: the run's own work does not count against it; only the work
/// outside the run cuts its tokens, rounded, never below one, never past the
/// capacity.
@("run_resources.cpuTokens.discountsTheRunsOwnWork")
@safe pure unittest
{
    const stat = "cpu  100 0 100 700 100 0 0 0 0 0\ncpu0 50 0 50 350 50 0 0 0 0 0\ncpu1 50 0 50 350 50 0 0 0 0 0\nintr 1\n";
    const c = parseProcStat(stat);
    assert(c.busy == 200 && c.total == 1000 && c.online == 2);
    assert(parseProcStat("intr 1\n").total == 0);
    assert(cpuUsageMicros("usage_usec 1500\nuser_usec 1000\n") == 1500);
    assert(cpuUsageMicros("") == ulong.max);

    // Over 1 s, 8 cores, 6 of them busy: the run used 5 core-seconds, so
    // 1 core is busy outside it and 7 are the run's to use, up to its capacity.
    const was = HostCpu(1000, 10_000, 8), now = HostCpu(1600, 10_800, 8);
    assert(externalCenti(was, now, 5_000_000, 1_000_000) == 100);
    assert(cpuTokens(8, 100, 8) == 7);
    assert(cpuTokens(8, 100, 4) == 4, "never past the capacity");
    assert(cpuTokens(8, 149, 8) == 7 && cpuTokens(8, 150, 8) == 6, "rounded");
    assert(cpuTokens(8, 900, 8) == 1, "never below one");
    // The run's own counters running ahead of the host's (sampling skew)
    // leave nothing outside it.
    assert(externalCenti(was, now, 9_000_000, 1_000_000) == 0);
    assert(externalCenti(now, was, 0, 1_000_000) == 0, "counters that did not advance");
}

/// TDM10: the gate's tokens start at the load the run started under, then
/// follow the work outside the run, sampled every two seconds and averaged;
/// a run that has none to follow gives no tokens.
version (linux)
@("run_resources.RunWatch.followCpu")
@safe unittest
{
    auto watch = new RunWatch("/nonexistent", "/nonexistent", "/nonexistent", null);
    assert(watch.cpuTokensNow == uint.max, "not followed: no cut");

    // 8 processors; the run uses 5 cores, the host 5 + `outside`.
    ulong outside = 100, clock, own;
    HostCpu host = HostCpu(0, 0, 8);
    watch.cpuSource = (out HostCpu h, out ulong o) {
        h = host;
        o = own;
        return true;
    };
    void advance(ulong seconds)
    {
        clock += seconds;
        own += 5_000_000 * seconds;
        // jiffies at 100 Hz on 8 processors
        host.busy += (500 + outside) * seconds;
        host.total += 800 * seconds;
    }
    watch.followCpu(8, 2);
    const t0 = MonoTime.currTime;
    MonoTime at() => t0 + clock.seconds;
    watch.sampleCpu(at);
    assert(watch.cpuTokensNow == 2, "the load at the start, until there are two samples");
    advance(2);
    watch.sampleCpu(at);
    assert(watch.cpuTokensNow == 7, "one core busy outside the run");
    outside = 500;
    advance(1);
    watch.sampleCpu(at);
    assert(watch.cpuTokensNow == 7, "sampled at most every two seconds");
    advance(1);
    watch.sampleCpu(at);
    assert(watch.cpuTokensNow == 5, "averaged: (1 + 5) / 2 = 3 cores outside");
    outside = 0;
    foreach (_; 0 .. 5)
    {
        advance(2);
        watch.sampleCpu(at);
    }
    assert(watch.cpuTokensNow == 8, "the outside work gone, the whole capacity");
}

/// The memory peaks recorded for each action identity (CIC23).
struct MemoryPeaks
{
    MemoryPeak[string] peaks; ///
    /// Peaks measured elsewhere (`seedPeaks`), predicted for an action this
    /// host has no record of; never saved, never a limit.
    MemoryPeak[string] seed;

    /**
    Parses `text`: one `<bytes> <identity>` per line, ` killed` after it when
    the bytes are the limit the action was killed at. A line that is not one,
    or records zero bytes, is skipped.
    */
    static MemoryPeaks parse(string text) @safe pure
    {
        import std.algorithm.iteration : splitter;
        import std.array : array;
        import std.string : lineSplitter;

        MemoryPeaks p;
        foreach (line; text.lineSplitter)
        {
            const fields = line.splitter(' ').array;
            if (fields.length < 2 || fields.length > 3
                || fields.length == 3 && fields[2] != "killed" && fields[2] != "oom")
                continue;
            ulong bytes;
            try
                bytes = fields[0].to!ulong;
            catch (Exception)
                continue;
            if (bytes)
                p.peaks[fields[1].idup] = MemoryPeak(bytes, fields.length == 3, fields.length == 3 && fields[2] == "oom");
        }
        return p;
    }

    /// The text `parse` reads, sorted by identity.
    string text() const @safe pure
    {
        import std.algorithm.sorting : sort;
        import std.array : appender;

        auto keys = peaks.keys;
        keys.sort();
        auto s = appender!string;
        foreach (k; keys)
            s ~= peaks[k].bytes.to!string ~ " " ~ k ~ (peaks[k].oom ? " oom\n" : peaks[k].killed ? " killed\n" : "\n");
        return s[];
    }

    /**
    Records a run's peaks: the larger of the old and the new for each, a kill
    recording the limit it was killed at, so the next limit is twice that,
    up to the run's ceiling (TDM20). A success after a kill replaces it: the
    kill bounded the need from below, the success measured it. Whether
    anything changed.
    */
    bool merge(const MemoryPeak[string] run) @safe pure
    {
        bool changed;
        foreach (k, v; run)
        {
            const old = k in peaks;
            // A success measures the need: it replaces a kill, and of two
            // successes the larger stands. A kill bounds it from below: it
            // replaces only a smaller record, with its own kind.
            const next = !old ? v
                : !v.killed ? (old.killed || v.bytes > old.bytes ? v : *old)
                : v.bytes > old.bytes ? v : *old;
            if (!old || *old != next)
            {
                peaks[k] = next;
                changed = true;
            }
        }
        return changed;
    }

    /// The prediction for the action `taskId`: its recorded peak, else its
    /// seeded one, else its kind's default (CIC23).
    ulong predict(string taskId) const @safe pure
    {
        import std.algorithm.searching : canFind, startsWith;

        if (auto known = memoryIdentity(taskId) in peaks)
            return known.bytes;
        if (auto seeded = memoryIdentity(taskId) in seed)
            return seeded.bytes;
        // Measured on pc2-local, the repository's 86 test roots: a test
        // root's compile peaks at 0.6 GiB at the median, 1.4 at the 75th
        // percentile, 3.8 at the 90th, 8.5 at most. The default is the 75th
        // percentile: the larger are few, a running compile holds what it
        // reports (TDM18), the scope's limit and the kill it records bound
        // the rest, and the next run predicts it (CIC23, TDM20).
        if (taskId.startsWith("compile:") && taskId.canFind(":test-root:"))
            return 3 * gib / 2;
        // Another compile peaks at 1.9 GiB at most; a link at 0.17 at the
        // 75th percentile, 0.5 at most.
        if (taskId.startsWith("compile:"))
            return 2 * gib;
        if (taskId.startsWith("link:"))
            return 256 * mib;
        // A test leg's workers together, a parallel leg's several.
        if (taskId.startsWith("test:"))
            return 4 * gib;
        return 512 * mib;
    }
}

///
@("run_resources.MemoryPeaks")
@safe pure unittest
{
    auto p = MemoryPeaks.parse("1048576 compile:sparkles.base:library:ldc\nnot a line\n7 link:sparkles.ci:test-root:ldc\n"
        ~ "0 compile:sparkles.zero:library:ldc\n9 a b c\n");
    assert(p.predict("compile:sparkles.base:library:ldc:0a7009e2bb3a") == mib, "a recorded peak, any digest");
    assert(p.predict("compile:sparkles.zero:library:ldc:abc") == 2 * gib, "a zero record is none");
    assert(p.predict("compile:sparkles.ui:test-root:ldc:abc") == 3 * gib / 2, "a test root's compile");
    assert(p.predict("compile:sparkles.ui:library:ldc:abc") == 2 * gib);
    assert(p.predict("link:sparkles.ui:test-root:ldc:abc") == 256 * mib);
    assert(p.predict("test:sparkles.ui:test-root:ldc:8ef20d4bcc5f:parallel") == 4 * gib);
    assert(p.predict("archive:sparkles.ui:library:ldc:abc") == 512 * mib);
    assert(p.predict("generate:sparkles.ui:test-root:abc") == 512 * mib);
    assert(p.merge(["compile:sparkles.base:library:ldc": MemoryPeak(2 * mib), "link:sparkles.ci:test-root:ldc": MemoryPeak(3)]));
    assert(p.peaks["compile:sparkles.base:library:ldc"].bytes == 2 * mib && p.peaks["link:sparkles.ci:test-root:ldc"].bytes == 7,
        "the largest is kept");
    assert(!p.merge(["link:sparkles.ci:test-root:ldc": MemoryPeak(3)]), "nothing larger, nothing changed");
    // Killed at 1 GiB: the next prediction is that limit, so the next limit 2 GiB.
    assert(p.merge(["archive:x": MemoryPeak(gib, true)]) && p.predict("archive:x") == gib);
    assert(p.merge(["archive:x": MemoryPeak(mib)]) && p.predict("archive:x") == mib, "a success heals a kill");
    // A scope's kill: a lower bound, written `oom`, read back as one.
    assert(p.merge(["link:y": MemoryPeak(3 * gib, true, true)]) && p.predict("link:y") == 3 * gib);
    assert(MemoryPeaks.parse(p.text).peaks["link:y"] == MemoryPeak(3 * gib, true, true));
    assert(p.merge(["z": MemoryPeak(5 * gib)]) && !p.merge(["z": MemoryPeak(3 * gib, true, true)]),
        "a smaller kill leaves a larger success");
    assert(MemoryPeaks.parse(p.text).peaks == p.peaks);
}

/**
The memory budget's cap (CIC23): `limit` (the memory limit of the cgroup that bounds
the run, or, unconfined, 85 % of the host's memory) less `ci`'s
reserve, the larger of its resident set at the start and 2 GiB — what it grows
to over a run of every package — never more than half of `limit`. Zero
without a limit.
*/
ulong memoryBudget(ulong limit, ulong ciResident) @safe pure nothrow @nogc
{
    if (!limit)
        return 0;
    ulong reserve = ciResident > 2 * gib ? ciResident : 2 * gib;
    if (reserve > limit / 2)
        reserve = limit / 2;
    return limit - reserve;
}

///
@("run_resources.memoryBudget")
@safe pure nothrow @nogc unittest
{
    assert(memoryBudget(20 * gib, 3 * gib) == 17 * gib);
    assert(memoryBudget(20 * gib, 100 * mib) == 18 * gib, "at least 2 GiB for ci");
    assert(memoryBudget(2 * gib, 3 * gib) == gib, "never more than half");
    assert(memoryBudget(0, gib) == 0, "no limit, no budget");
}

/// One file system a run writes, as `statvfs` saw it.
struct DiskState
{
    string name;    /// a path on it, for the message
    ulong size;     /// bytes
    ulong free;     /// bytes available to this user
    bool hasStore;  /// the store is on it, so evicting frees room here
}

/// A file system's reserve and floor (CIC23): the smaller of 5 GiB and
/// 10 % of its size, and half that.
ulong diskReserve(ulong size) @safe pure nothrow @nogc => size / 10 < 5 * gib ? size / 10 : 5 * gib;

/// ditto
ulong diskFloor(ulong size) @safe pure nothrow @nogc => diskReserve(size) / 2;

/// `bytes` for a message, as every size `ci` shows is written: binary units
/// with one decimal (`512.0MiB`, `3.5GiB`, `sparkles.base.text.writers.writeBytes`).
string sizeText(ulong bytes) @safe pure
{
    import sparkles.base.text.writers : formatted, writeBytes;

    return formatted!writeBytes(bytes).toString;
}

///
@("run_resources.sizeText")
@safe pure unittest
{
    assert(sizeText(512 * mib) == "512.0MiB", "a small tmpfs is not 0 GiB");
    assert(sizeText(3 * gib + gib / 2) == "3.5GiB");
}

/**
The gate's answer (TDM19, CIC23) for the file systems `disks`, the memory
pressure `pressure` (PSI `some avg10`, in percent) and the memory `available`
to the run: a cancel under a floor, an unbounded hold under a reserve, a
bounded hold over 10 % pressure while less than `margin` is available, else
open; under half the margin, a bounded hold whatever the pressure. Pressure
with memory to spare is reclaim, not a shortage, and holds nothing.

Whatever it answers, its headroom is what is available beyond the margin
(TDM18): the budget follows the host down to the margin, so a node is
admitted only while the margin stays free, the pressure hold covers only what
the running nodes grow into past it, and the hold under half the margin only
what they grow into past that. Without a margin (no budget) it bounds nothing.
*/
AdmissionGate decideGate(const DiskState[] disks, double pressure, ulong available = 0,
    ulong margin = ulong.max) @safe pure
{
    auto g = decideGateKind(disks, pressure, available, margin);
    if (margin != ulong.max)
    {
        g.headroom = available > margin ? available - margin : 0;
        // TDM18: what an idle executor's first node must fit, the cgroups'
        // charge, not the budget's estimates, deciding.
        g.available = available;
    }
    return g;
}

private AdmissionGate decideGateKind(const DiskState[] disks, double pressure, ulong available, ulong margin) @safe pure
{
    import std.conv : text;

    foreach (ref d; disks)
        if (d.free < diskFloor(d.size))
            return AdmissionGate(AdmissionGate.Kind.cancel, text(d.name, ": ", sizeText(d.free),
                " free, under its floor of ", sizeText(diskFloor(d.size))));
    foreach (ref d; disks)
        if (d.free < diskReserve(d.size))
            return AdmissionGate(AdmissionGate.Kind.holdUnbounded, text(d.name, ": ", sizeText(d.free),
                " free, under its reserve of ", sizeText(diskReserve(d.size))));
    // Under half the margin admission holds whatever the pressure, which
    // lags a fast allocation by its ten-second average.
    if (margin != ulong.max && available < margin / 2)
        return AdmissionGate(AdmissionGate.Kind.holdBounded, text(sizeText(available), " available, under ",
            sizeText(margin / 2)));
    if (pressure > 10 && available < margin)
        return AdmissionGate(AdmissionGate.Kind.holdBounded, margin == ulong.max
            ? text("memory pressure ", pressure, " %")
            : text("memory pressure ", pressure, " %, ", sizeText(available), " available"));
    return AdmissionGate.init;
}

///
@("run_resources.decideGate")
@safe pure unittest
{
    import std.algorithm.searching : canFind;

    const roomy = DiskState("/home", 400 * gib, 100 * gib, true);
    assert(decideGate([roomy], 0).kind == AdmissionGate.Kind.open);
    assert(decideGate([roomy], 25).kind == AdmissionGate.Kind.holdBounded, "pressure holds, bounded");
    assert(decideGate([roomy], 25, 40 * gib, 4 * gib).kind == AdmissionGate.Kind.open,
        "pressure with memory to spare holds nothing");
    assert(decideGate([roomy], 25, 3 * gib, 4 * gib).kind == AdmissionGate.Kind.holdBounded,
        "pressure with too little available holds");
    assert(decideGate([roomy], 5, gib, 4 * gib).kind == AdmissionGate.Kind.holdBounded,
        "under half the margin, a hold whatever the pressure");
    assert(decideGate([roomy], 5, 3 * gib, 4 * gib).kind == AdmissionGate.Kind.open, "over half, no pressure");
    const tight = DiskState("/home", 400 * gib, 4 * gib, true);
    const g = decideGate([tight], 0);
    assert(g.kind == AdmissionGate.Kind.holdUnbounded && g.message.canFind("/home"), "under its reserve");
    const full = DiskState("/tmp", 400 * gib, 2 * gib, false);
    assert(decideGate([roomy, full], 0).kind == AdmissionGate.Kind.cancel, "under its floor, anywhere");
    assert(decideGate([full], 0).message.canFind("/tmp"), "the message names the file system");
    // A small tmpfs gets a small reserve: 1 GiB has 100 MiB.
    assert(diskReserve(gib) == gib / 10 && diskFloor(gib) == gib / 20);
    assert(decideGate([DiskState("/tmp", gib, 200 * mib)], 0).kind == AdmissionGate.Kind.open);
    assert(decideGate([DiskState("/tmp", gib, 40 * mib)], 0).message.canFind("40.0MiB free"));
    // TDM18: the headroom is what is available past the margin, whatever
    // the answer; none without a margin.
    assert(decideGate([roomy], 0, 10 * gib, 4 * gib).headroom == 6 * gib);
    assert(decideGate([roomy], 0, 3 * gib, 4 * gib).headroom == 0, "under the margin, nothing more fits");
    assert(decideGate([roomy], 0, 10 * gib).headroom == ulong.max, "no budget, no bound");
    // What an idle executor's first node must fit: the memory available,
    // margin or not; nothing bounded without a budget.
    assert(decideGate([roomy], 0, 3 * gib, 4 * gib).available == 3 * gib);
    assert(decideGate([roomy], 0, 3 * gib).available == ulong.max);
}

/// How far to evict the store's results to restore a reserve: the bytes to
/// free on a file system `free` short of `reserve`, none when it is not short.
ulong evictionDeficit(ulong free, ulong reserve) @safe pure nothrow @nogc
    => free >= reserve ? 0 : reserve - free;

/// The results' bound that frees `deficit` from `results` bytes of them: all
/// of them when they are fewer.
ulong evictionBound(ulong results, ulong deficit) @safe pure nothrow @nogc
    => results > deficit ? results - deficit : 0;

///
@("run_resources.evictionDeficit")
@safe pure nothrow @nogc unittest
{
    assert(evictionDeficit(3 * gib, 5 * gib) == 2 * gib);
    assert(evictionDeficit(6 * gib, 5 * gib) == 0, "not short");
    assert(evictionBound(10 * gib, 2 * gib) == 8 * gib);
    assert(evictionBound(gib, 2 * gib) == 0, "fewer results than the deficit: evict them all");
}

/// The results' bytes in `ci cache size`'s line, `<n> results, <bytes> bytes; …`;
/// zero when it is not one.
ulong resultBytesOf(string line) @safe pure
{
    import std.algorithm.searching : findSplitAfter, findSplitBefore;

    if (auto after = line.findSplitAfter(" results, "))
        if (auto bytes = after[1].findSplitBefore(" bytes"))
        {
            try
                return bytes[0].to!ulong;
            catch (Exception)
                return 0;
        }
    return 0;
}

///
@("run_resources.resultBytesOf")
@safe pure unittest
{
    assert(resultBytesOf("1378 results, 6119084032 bytes; records 965726711 bytes\n") == 6_119_084_032);
    // The line `size` writes, each count also in binary units.
    assert(resultBytesOf("1378 results, 6119084032 bytes (5.7GiB); records 965726711 bytes (921.0MiB)\n")
        == 6_119_084_032);
    assert(resultBytesOf("nothing") == 0);
}

/// `some avg10` of a PSI file's text, in percent; zero when absent.
double pressureOf(string text) @safe pure
{
    import std.algorithm.searching : findSplitAfter, startsWith;
    import std.string : lineSplitter, split;

    foreach (line; text.lineSplitter)
        if (line.startsWith("some "))
            foreach (field; line.split)
                if (auto kv = field.findSplitAfter("avg10="))
                {
                    try
                        return kv[1].to!double;
                    catch (Exception)
                        return 0;
                }
    return 0;
}

///
@("run_resources.pressureOf")
@safe pure unittest
{
    assert(pressureOf("some avg10=12.50 avg60=3.00 avg300=1.00 total=1\nfull avg10=2.00 avg60=0 avg300=0 total=1") == 12.5);
    assert(pressureOf("") == 0);
}

/// The resident set of a `/proc/<pid>/status` text, in bytes; zero when absent.
ulong residentOf(string status) @safe pure
{
    import core.checkedint : mulu;
    import std.string : lineSplitter, split, startsWith;

    foreach (line; status.lineSplitter)
        if (line.startsWith("VmRSS:"))
        {
            const fields = line.split;
            if (fields.length < 2)
                return 0;
            try
            {
                bool overflow;
                const bytes = mulu(fields[1].to!ulong, 1024UL, overflow);
                return overflow ? 0 : bytes;
            }
            catch (Exception)
                return 0;
        }
    return 0;
}

///
@("run_resources.residentOf")
@safe pure unittest
{
    assert(residentOf("Name:\tci\nVmRSS:\t  2048 kB\n") == 2 * mib);
    assert(residentOf("VmRSS:\n") == 0, "a short line is none, never a range error");
    assert(residentOf("") == 0);
}

/// The value of `key` in a cgroup's `memory.stat` text, in bytes; false when
/// absent or not a count.
bool statOf(string stat, string key, out ulong value) @safe pure
{
    import std.string : lineSplitter, split;

    foreach (line; stat.lineSplitter)
    {
        const fields = line.split;
        if (fields.length == 2 && fields[0] == key)
        {
            try
            {
                value = fields[1].to!ulong;
                return true;
            }
            catch (Exception)
                return false;
        }
    }
    return false;
}

/**
The memory a cgroup leaves its run (CIC23), from its `memory.max`, its
`memory.current` and its `memory.stat` texts: its limit less what it charges,
crediting only the inactive page cache and the reclaimable slab, which the
kernel frees first. Shared memory, active cache, dirty pages and kernel
memory are not credited. False when the limit is `max` or a text cannot be
read as one.
*/
bool cgroupAvailable(string max, string current, string stat, out ulong available) @safe pure
{
    import std.string : strip;

    const m = max.strip;
    if (!m.length || m == "max")
        return false;
    ulong limit, used, inactive, slab;
    try
    {
        limit = m.to!ulong;
        used = current.strip.to!ulong;
    }
    catch (Exception)
        return false;
    if (!statOf(stat, "inactive_file", inactive) || !statOf(stat, "slab_reclaimable", slab))
        return false;
    const reclaimable = inactive + slab < used ? inactive + slab : used;
    used -= reclaimable;
    available = used < limit ? limit - used : 0;
    return true;
}

///
@("run_resources.cgroupAvailable")
@safe pure unittest
{
    ulong a;
    // 24 GiB, 23 charged of which 3 inactive cache and 1 reclaimable slab.
    assert(cgroupAvailable("25769803776\n", "24696061952\n",
        "anon 17179869184\ninactive_file 3221225472\nslab_reclaimable 1073741824\nshmem 2147483648\n", a));
    assert(a == 5 * gib, "the limit less the charge, crediting only what reclaim frees first");
    assert(!cgroupAvailable("max\n", "1\n", "inactive_file 0\nslab_reclaimable 0\n", a), "no limit");
    assert(!cgroupAvailable("1024\n", "x\n", "inactive_file 0\nslab_reclaimable 0\n", a), "unreadable");
    assert(!cgroupAvailable("1024\n", "1\n", "anon 1\n", a), "a stat without its counters");
    assert(cgroupAvailable("1024\n", "2048\n", "inactive_file 0\nslab_reclaimable 0\n", a) && a == 0, "over");
}

/// The unified hierarchy's cgroup in a `/proc/<pid>/cgroup` text, its
/// `0::<path>` line; null when there is none.
string unifiedCgroupOf(string procCgroup) @safe pure
{
    import std.algorithm.searching : startsWith;
    import std.string : lineSplitter;

    foreach (line; procCgroup.lineSplitter)
        if (line.startsWith("0::"))
            return line[3 .. $];
    return null;
}

///
@("run_resources.unifiedCgroupOf")
@safe pure unittest
{
    assert(unifiedCgroupOf("1:name=systemd:/x\n0::/user.slice/a.scope\n") == "/user.slice/a.scope");
    assert(unifiedCgroupOf("1:name=systemd:/x\n") is null, "no unified hierarchy");
}

/// `cgroup` and each of its ancestors, nearest first, the root `/` left out:
/// the cgroups whose `memory.max` can bound a process in `cgroup`.
string[] cgroupChain(string cgroup) @safe pure
{
    import std.path : dirName;

    string[] chain;
    for (string dir = cgroup; dir.length > 1 && dir[0] == '/'; dir = dir.dirName)
        chain ~= dir;
    return chain;
}

///
@("run_resources.cgroupChain")
@safe pure unittest
{
    assert(cgroupChain("/user.slice/u.service/s.slice/a.scope")
        == ["/user.slice/u.service/s.slice/a.scope", "/user.slice/u.service/s.slice", "/user.slice/u.service",
            "/user.slice"]);
    assert(cgroupChain("/") is null && cgroupChain("") is null);
}

/// One cgroup's memory counters as read: its `memory.max`, `memory.current`
/// and `memory.stat` texts. A `max` of null is a cgroup with no memory
/// controller, or one that cannot be read: it bounds nothing.
struct CgroupMemory
{
    string cgroup;  /// its path beneath the hierarchy's root
    string max;     ///
    string current; ///
    string stat;    ///
}

/// What a chain of cgroups leaves (CIC23), and which of them leaves least.
struct ChainRoom
{
    /// The least any limited cgroup of the chain leaves (`cgroupAvailable`);
    /// zero when one with a limit cannot be read. `ulong.max` when none
    /// has a limit.
    ulong available = ulong.max;
    /// The cgroup that leaves `available`; null when none has a limit.
    string binding;
}

/**
What the chain `levels` (a cgroup and its ancestors, `cgroupChain`) leaves a
process in its first cgroup (CIC23): the least that any of them with a limit
leaves, each its limit less its charge, crediting only its inactive page
cache and reclaimable slab (`cgroupAvailable`). A slice two agents' runs
share can have less room than the scope of either: a charge anywhere beneath
an ancestor counts against what it leaves. A level whose `memory.max` is
`max`, or null, bounds nothing; one with a limit whose counters cannot be read
leaves nothing known to spare, so zero.
*/
ChainRoom chainRoom(const CgroupMemory[] levels) @safe pure
{
    import std.string : strip;

    ChainRoom room;
    foreach (ref l; levels)
    {
        const m = l.max.strip;
        if (!m.length || m == "max")
            continue;
        ulong left;
        if (!cgroupAvailable(l.max, l.current, l.stat, left))
            left = 0;
        if (left < room.available || room.binding is null)
        {
            room.available = left;
            room.binding = l.cgroup;
        }
    }
    return room;
}

///
@("run_resources.chainRoom")
@safe pure unittest
{
    enum noCache = "inactive_file 0\nslab_reclaimable 0\n";
    // A scope of 10 GiB holding 2 inside a slice of 18 holding 15: the
    // slice leaves 3, the scope 8. The slice wins.
    const levels = [CgroupMemory("/s.slice/a.scope", "10737418240\n", "2147483648\n", noCache),
        CgroupMemory("/s.slice", "19327352832\n", "16106127360\n", noCache), CgroupMemory("/", "max\n", "0\n", noCache)];
    const r = chainRoom(levels);
    assert(r.available == 3 * gib && r.binding == "/s.slice", "the parent's headroom wins");
    // The slice's cache is credited as its own reclaim frees it.
    const cached = chainRoom([levels[0], CgroupMemory("/s.slice", "19327352832\n", "16106127360\n",
        "inactive_file 6442450944\nslab_reclaimable 0\n")]);
    assert(cached.available == 8 * gib && cached.binding == "/s.slice/a.scope", "the scope's, once the slice has room");
    assert(chainRoom([CgroupMemory("/a", "max\n"), CgroupMemory("/b", "max\n"), CgroupMemory("/c", null)]).available
        == ulong.max, "max at every level: no bound");
    assert(chainRoom([CgroupMemory("/a", "1024\n", "x\n", noCache)]) == ChainRoom(0, "/a"), "unreadable: nothing to spare");
}

/**
The memory counters of `cgroup` and each of its ancestors beneath `root`
(the unified hierarchy's mount point, `/sys/fs/cgroup`), nearest first, as
`chainRoom` reads them: a cgroup whose `memory.max` cannot be read has none.
*/
CgroupMemory[] readCgroupChain(string root, string cgroup) @safe
{
    import std.file : readText;

    string read(string dir, string file)
    {
        try
            return (() @trusted => readText(root ~ dir ~ "/" ~ file))();
        catch (Exception)
            return null;
    }

    CgroupMemory[] levels;
    foreach (dir; cgroupChain(cgroup))
    {
        const max = read(dir, "memory.max");
        levels ~= max is null ? CgroupMemory(dir) : CgroupMemory(dir, max, read(dir, "memory.current"),
            read(dir, "memory.stat"));
    }
    return levels;
}

/// CIC23: a fake hierarchy, a directory of counter files, read as the host's
/// is: a parent slice with less room than its child scope bounds the run;
/// `max` at every level leaves the host's value.
@("run_resources.readCgroupChain.aSliceBoundsItsScopes")
@system unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const root = buildPath(tempDir, text("ci-cgroups-", thisProcessID));
    scope (exit)
        rmdirRecurse(root);
    enum noCache = "anon 1\ninactive_file 0\nslab_reclaimable 0\n";
    void cgroup(string dir, string max, ulong current)
    {
        mkdirRecurse(root ~ dir);
        write(root ~ dir ~ "/memory.max", max);
        write(root ~ dir ~ "/memory.current", text(current, "\n"));
        write(root ~ dir ~ "/memory.stat", noCache);
    }
    cgroup("/user.slice", "max\n", 20 * gib);
    cgroup("/user.slice/agents.slice", "19327352832\n", 15 * gib);  // 18 GiB, 15 charged
    cgroup("/user.slice/agents.slice/run.scope", "10737418240\n", 2 * gib); // 10 GiB, 2 charged
    mkdirRecurse(root ~ "/user.slice/agents.slice/run.scope/leaf"); // no memory controller here
    const chain = readCgroupChain(root, "/user.slice/agents.slice/run.scope/leaf");
    assert(chain.length == 4 && chain[0].max is null, "a cgroup without counters has none");
    const room = chainRoom(chain);
    assert(room.available == 3 * gib && room.binding == "/user.slice/agents.slice");

    cgroup("/free.slice", "max\n", gib);
    cgroup("/free.slice/run.scope", "max\n", gib);
    assert(chainRoom(readCgroupChain(root, "/free.slice/run.scope")).available == ulong.max, "max at every level");
    assert(roomOrHost(chainRoom(readCgroupChain(root, "/free.slice/run.scope")), 7 * gib) == 7 * gib,
        "the host's value");
    assert(roomOrHost(room, 7 * gib) == 3 * gib && roomOrHost(room, gib) == gib, "the smaller of the two");
}

/// The memory available to a run: what the chain leaves, at most `host`
/// (`MemAvailable`).
ulong roomOrHost(ChainRoom room, ulong host) @safe pure nothrow @nogc
    => room.available < host ? room.available : host;

/**
The memory below which memory pressure holds admission (TDM19, CIC23): a
fifth of the run's `budget`, at least 4 GiB and at most half the budget.
Under half of it, admission holds whatever the pressure.
*/
ulong holdMarginOf(ulong budget) @safe pure nothrow @nogc
{
    const m = budget / 5 > 4 * gib ? budget / 5 : 4 * gib;
    if (!budget)
        return ulong.max; // no budget: the pressure alone decides
    return m > budget / 2 ? budget / 2 : m;
}

///
@("run_resources.holdMarginOf")
@safe pure nothrow @nogc unittest
{
    assert(holdMarginOf(50 * gib) == 10 * gib);
    assert(holdMarginOf(15 * gib) == 4 * gib, "at least 4 GiB");
    assert(holdMarginOf(6 * gib) == 3 * gib, "at most half the budget");
    assert(holdMarginOf(0) == ulong.max, "no budget, no margin");
}

/// The limit a cgroup's `memory.max` text sets; zero for `max` or none.
ulong limitOf(string text) @safe pure
{
    import std.string : strip;

    const t = text.strip;
    if (!t.length || t == "max")
        return 0;
    try
        return t.to!ulong;
    catch (Exception)
        return 0;
}

///
@("run_resources.limitOf")
@safe pure unittest
{
    assert(limitOf("25769803776\n") == 24 * gib);
    assert(limitOf("max\n") == 0 && limitOf("") == 0 && limitOf("lots") == 0);
}

/// What a run measured of one action: how long it ran, and the CPU its
/// processes used, user and system together.
struct Timing
{
    Duration wall; ///
    Duration cpu;  ///
}

/// The timings recorded for each action identity (CIC11, CIC23).
struct Timings
{
    Timing[string] times; ///

    /**
    Parses `text`: one `<wall ms> <cpu ms> <identity>` per line. A line that
    is not one, or records no wall time, is skipped.
    */
    static Timings parse(string text) @safe pure
    {
        import std.algorithm.iteration : splitter;
        import std.array : array;
        import std.string : lineSplitter;

        Timings t;
        foreach (line; text.lineSplitter)
        {
            const fields = line.splitter(' ').array;
            if (fields.length != 3)
                continue;
            ulong wall, cpu;
            try
            {
                wall = fields[0].to!ulong;
                cpu = fields[1].to!ulong;
            }
            catch (Exception)
                continue;
            // A day bounds what a record may say, and keeps the arithmetic
            // on it far from overflowing.
            enum ulong day = 24 * 3600 * 1000UL;
            if (wall && wall <= day && cpu <= 64 * day)
                t.times[fields[2].idup] = Timing(msecs(cast(long) wall), msecs(cast(long) cpu));
        }
        return t;
    }

    /// The text `parse` reads, sorted by identity.
    string text() const @safe pure
    {
        import std.algorithm.sorting : sort;
        import std.array : appender;

        auto keys = times.keys;
        keys.sort();
        auto s = appender!string;
        foreach (k; keys)
            s ~= times[k].wall.total!"msecs".to!string ~ " " ~ times[k].cpu.total!"msecs".to!string ~ " " ~ k ~ "\n";
        return s[];
    }

    /// Records a run's timings, each replacing its identity's. Whether
    /// anything changed.
    bool merge(const Timing[string] run) @safe pure
    {
        bool changed;
        foreach (k, v; run)
        {
            // Kept in milliseconds, as the file holds them.
            const next = Timing(msecs(v.wall.total!"msecs"), msecs(v.cpu.total!"msecs"));
            if (!next.wall.total!"msecs")
                continue;
            const old = k in times;
            if (!old || *old != next)
            {
                times[k] = next;
                changed = true;
            }
        }
        return changed;
    }

    /**
    How long the action `taskId` is predicted to run (TDM8): its recorded
    wall time; else, for a compile of `sources` modules, 200 ms a module, at
    least 500 ms; else its kind's typical time.
    */
    Duration predictDuration(string taskId, size_t sources = 0) const @safe pure
    {
        import std.algorithm.searching : canFind, startsWith;

        if (auto known = memoryIdentity(taskId) in times)
            return known.wall;
        // On pc2-local a compile took 0.1 to 0.3 s a module, its other inputs
        // aside: the count tells a 30 s compile from a 3 s one where a kind's
        // mean cannot.
        if (sources && taskId.startsWith("compile:"))
            return sources < 3 ? 500.msecs : 200.msecs * cast(long) sources;
        // The means of the repository's actions on pc2-local.
        if (taskId.startsWith("compile:") && taskId.canFind(":test-root:"))
            return 6.seconds;
        if (taskId.startsWith("compile:"))
            return 3.seconds;
        if (taskId.startsWith("test:"))
            return 4.seconds;
        if (taskId.startsWith("link:"))
            return 500.msecs;
        return 100.msecs;
    }

    /**
    What the test leg `taskId` planned at `planned` threads claims and runs
    on a run of `capacity` tokens (CIC11), with `p` its last run's
    parallelism, its CPU over its wall time:

    $(LIST
        * its claim, the tokens it holds, `ceil(p)`, at least one: what it
            uses on average;
        * its threads, its `-t`, `ceil(1.25 p) + 1` but at least the claim,
            and `unmeasuredLegThreads` after a run of `longLegTime` or more:
            a leg uses its threads in bursts, and the headroom lets one that
            used every thread it had grow.
    )

    Both are at most `planned` and `capacity`, and the claim at most half
    the capacity, so the two longest legs run together. A leg no run has
    timed, or whose record shows no CPU, runs `unmeasuredLegThreads` and
    claims as many, at most half the capacity. A
    serial leg (`planned` of one) stays as planned.
    */
    LegBinding legBinding(string taskId, uint planned, uint capacity) const @safe pure
    {
        const cap = capacity && capacity < planned ? capacity : planned;
        if (cap <= 1)
            return LegBinding(cap ? cap : 1, cap ? cap : 1);
        const floor = cap < unmeasuredLegThreads ? cap : unmeasuredLegThreads;
        // A claim of at most half the capacity, so the two longest legs run
        // together rather than one alone; the thread budget bounds their
        // threads.
        const whole = capacity ? capacity : planned;
        const half = whole / 2 > 1 ? whole / 2 : 1;
        auto known = memoryIdentity(taskId) in times;
        const wall = known ? known.wall.total!"msecs" : 0;
        const cpu = known ? known.cpu.total!"msecs" : 0;
        // No CPU measured is no evidence the leg is serial.
        if (wall <= 0 || cpu <= 0)
            return LegBinding(floor < half ? floor : half, floor);
        ulong claim = (cpu + wall - 1) / wall;
        ulong threads = (5 * cpu + 4 * wall - 1) / (4 * wall) + 1;
        if (claim < 1)
            claim = 1;
        if (claim > half)
            claim = half;
        if (claim > cap)
            claim = cap;
        // A long leg bounds the test phase, and its mean understates its
        // bursts; a short one needs no headroom beyond its own.
        if (threads < floor && known.wall >= longLegTime)
            threads = floor;
        if (threads < claim)
            threads = claim;
        if (threads > cap)
            threads = cap;
        return LegBinding(cast(uint) claim, cast(uint) threads);
    }
}

/// A test leg's claim and threads (CIC11).
struct LegBinding
{
    uint claim;   /// the tokens it holds
    uint threads; /// its `-t`
}

/// The threads, and the claim, of a test leg no run has timed (CIC11).
enum uint unmeasuredLegThreads = 8;

/// A leg whose last run took this long or longer runs at least
/// `unmeasuredLegThreads` threads (CIC11).
enum longLegTime = 10.seconds;

/// The run's thread budget, a multiple of its capacity (TDM10, CIC11):
/// what the running nodes' threads may add up to.
enum uint threadOversubscription = 2;

///
@("run_resources.Timings")
@safe pure unittest
{
    auto t = Timings.parse("2000 1900 compile:sparkles.base:library:ldc\nbad line\n0 5 link:x:test-root:ldc\n"
        ~ "10000 30000 test:sparkles.wired:test-root:ldc:parallel\n100 1 test:sparkles.tiny:test-root:ldc:parallel\n"
        ~ "40000 760000 test:sparkles.font:test-root:ldc:parallel\n");
    assert(t.predictDuration("compile:sparkles.base:library:ldc:0a7009e2bb3a") == 2.seconds, "recorded, any digest");
    assert(t.predictDuration("link:x:test-root:ldc:abc") == 500.msecs, "no wall time is no record");
    assert(t.predictDuration("compile:sparkles.ui:test-root:ldc:abc") == 6.seconds);
    assert(t.predictDuration("compile:sparkles.ui:test-root:ldc:abc", 100) == 20.seconds, "by its modules");
    assert(t.predictDuration("compile:sparkles.ui:test-root:ldc:abc", 1) == 500.msecs);
    assert(t.predictDuration("compile:sparkles.base:library:ldc:0a7009e2bb3a", 100) == 2.seconds, "a record first");
    enum id = "test:sparkles.%s:test-root:ldc:8ef20d4bcc5f:parallel";
    import std.format : format;

    // 3 cores' worth over 10 s: claims 3, runs 8 (`ceil(1.25 × 3) + 1` is 5;
    // a leg of `longLegTime` or more runs at least 8).
    assert(t.legBinding(format!id("wired"), 32, 32) == LegBinding(3, 8));
    // 19 cores' worth: claims half the capacity, 16, runs `ceil(1.25 × 19) + 1`, 25.
    assert(t.legBinding(format!id("font"), 32, 32) == LegBinding(16, 25));
    assert(t.legBinding(format!id("font"), 32, 16) == LegBinding(8, 16), "the claim at most half the capacity, the threads at most all of it");
    assert(t.legBinding(format!id("wired"), 4, 32) == LegBinding(3, 4), "at most as planned");
    assert(t.legBinding(format!id("font"), 4, 32) == LegBinding(4, 4), "a claim at most as planned, too");
    assert(t.legBinding(format!id("tiny"), 32, 32) == LegBinding(1, 2), "almost serial and short: one token, two threads");
    assert(Timings.parse("100 0 test:sparkles.idle:test-root:ldc:parallel\n").legBinding(format!id("idle"), 32, 32)
        == LegBinding(unmeasuredLegThreads, unmeasuredLegThreads), "no CPU measured");
    assert(t.legBinding(format!id("new"), 32, 32) == LegBinding(unmeasuredLegThreads, unmeasuredLegThreads));
    assert(t.legBinding(format!id("new"), 2, 32) == LegBinding(2, 2));
    assert(t.legBinding(format!id("new"), 32, 12) == LegBinding(6, 8), "unmeasured: half of 12 claimed");
    assert(t.legBinding("test:sparkles.wired:test-root:ldc:8ef20d4bcc5f:serial", 1, 32) == LegBinding(1, 1),
        "a serial leg stays serial");
    assert(t.merge(["test:sparkles.tiny:test-root:ldc:parallel": Timing(200.msecs, 100.msecs)]));
    assert(!t.merge(["test:sparkles.tiny:test-root:ldc:parallel": Timing(200.msecs, 100.msecs)]), "unchanged");
    assert(Timings.parse(t.text).times == t.times);
    assert(!Timings.parse("90000000 1 x:y\n1000 99999999999 x:z\n").times.length, "past a day is no record");
}

/**
The timings of `stats`' actions that ran and succeeded, by identity: by the
task's outcome at the end of the run where it is known, which a check after
the process (a missing output) can still fail. Of two actions sharing an
identity, the longer is kept.
*/
Timing[string] timingsOf(const ref RunStats stats) @safe pure
{
    import sparkles.build_primitives.task.model : OutcomeKind;

    Timing[string] measured;
    foreach (id, wall; stats.wallTimes)
    {
        const outcome = id in stats.outcomes;
        if (outcome ? *outcome != OutcomeKind.succeeded : !stats.succeeded.get(id, false))
            continue;
        const key = memoryIdentity(id);
        if (auto known = key in measured)
            if (known.wall >= wall)
                continue;
        measured[key] = Timing(wall, stats.cpuTimes.get(id, Duration.zero));
    }
    return measured;
}

///
@("run_resources.timingsOf")
@safe pure unittest
{
    import sparkles.build_primitives.task.model : OutcomeKind;

    RunStats st;
    st.wallTimes = ["compile:x:library:ldc:0a7009e2bb3a": 2.seconds, "compile:x:library:ldc:111111111111": 3.seconds,
        "link:x:test-root:ldc:0a7009e2bb3a": 1.seconds, "link:y:test-root:ldc:0a7009e2bb3a": 1.seconds];
    st.cpuTimes = ["compile:x:library:ldc:111111111111": 3.seconds];
    st.succeeded = ["compile:x:library:ldc:0a7009e2bb3a": true, "compile:x:library:ldc:111111111111": true,
        "link:x:test-root:ldc:0a7009e2bb3a": true, "link:y:test-root:ldc:0a7009e2bb3a": false];
    st.outcomes = ["link:x:test-root:ldc:0a7009e2bb3a": OutcomeKind.failed];
    const t = timingsOf(st);
    assert(t.length == 1, "a failed outcome and a failed process are no record");
    assert(t["compile:x:library:ldc"] == Timing(3.seconds, 3.seconds), "the longer of two variants");
}

/// Sets each node's predicted duration from `timings` (TDM8).
void predictTimes(TaskNode[] nodes, const ref Timings timings) @safe
{
    import std.sumtype : match;
    import sparkles.build_primitives.task.action : ProcessAction;

    foreach (ref n; nodes)
    {
        size_t sources;
        n.action.match!(
            (ref const ProcessAction pa) {
                foreach (a; pa.argv)
                    if (a.length > 2 && a[$ - 2 .. $] == ".d" && a[0] != '-')
                        ++sources;
            },
            (ref const _) {});
        n.resources.predictedDuration = timings.predictDuration(n.id.text, sources);
    }
}

/**
Binds each test leg's threads and its claim (CIC11), the one place a test's
`$JOBS` is bound: its weight becomes `Timings.legBinding`'s claim, its
`ResourceClaim.threads` and its `-t` the binding's threads, on a run of
`capacity` tokens. A leg whose argument vector also sets the threads in
another spelling (`-t4`, `--threads=4`) keeps its planned claim, and its
`$JOBS` is bound to it, clamped to the capacity.
*/
void bindTestLegs(TaskNode[] nodes, const ref Timings timings, uint capacity) @safe
{
    import std.algorithm.searching : startsWith;
    import std.sumtype : match;
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;

    foreach (ref n; nodes)
    {
        if (!n.id.text.startsWith("test:"))
            continue;
        const planned = n.resources.jobsWeight;
        auto binding = timings.legBinding(n.id.text, planned, capacity);
        const asPlanned = LegBinding(n.resources.admittedWeight(capacity ? capacity : planned),
            n.resources.admittedWeight(capacity ? capacity : planned));
        auto action = n.action;
        bool bound, spelled;
        uint callers;
        action.match!(
            (ref ProcessAction pa) {
                spelled = spellsThreads(pa.argv);
                bound = rebindThreads(pa.argv, spelled ? asPlanned.threads : binding.threads, !spelled);
                callers = callerThreads(pa.argv);
            },
            (ref InProcessAction ia) {
                // A leg through the runner core (`test_leg`): its argument
                // vector follows `--`.
                if (ia.handler != "test:leg")
                    return;
                size_t sep;
                while (sep < ia.arguments.length && ia.arguments[sep] != "--")
                    ++sep;
                if (sep == ia.arguments.length)
                    return;
                auto argv = ia.arguments[sep + 1 .. $].dup;
                spelled = spellsThreads(argv);
                bound = rebindThreads(argv, spelled ? asPlanned.threads : binding.threads, !spelled);
                callers = callerThreads(argv);
                if (bound)
                    ia.arguments = ia.arguments[0 .. sep + 1] ~ argv;
            },
            (ref _) {});
        if (!bound && !spelled)
            continue; // no `-t` of the plan's own: left as planned
        // The caller's threads are the ones that run, the last count of the
        // bound vector, as the runner reads it: the thread budget counts
        // them, the planned claim the tokens. A count of zero, the runner's
        // own choice, is charged as planned.
        if (spelled)
            binding = LegBinding(asPlanned.claim, callers ? callers : asPlanned.threads);
        (() @trusted { n.action = action; })();
        n.resources.jobsWeight = binding.claim;
        n.resources.threads = binding.threads;
    }
}

// The thread count the runner reads from `args`: the last of `-t N`, `-tN`,
// `-t=N`, `--threads N` and `--threads=N` whose value is a count, the
// runner's last-wins rule; zero when there is none, or when it is zero, the
// runner's own choice.
private uint callerThreads(const string[] args) @safe pure nothrow
{
    import std.algorithm.searching : startsWith;

    // -1 when `s` is not a count.
    static long count(string s) @safe pure nothrow @nogc
    {
        if (!s.length)
            return -1;
        ulong v;
        foreach (char c; s)
        {
            if (c < '0' || c > '9' || v > uint.max / 10)
                return -1;
            v = v * 10 + (c - '0');
        }
        return v <= uint.max ? cast(long) v : -1;
    }

    long last;
    for (size_t i = 0; i < args.length; ++i)
    {
        const a = args[i];
        long v = -1;
        if ((a == "-t" || a == "--threads") && i + 1 < args.length)
        {
            v = count(args[i + 1]);
            if (v >= 0)
                ++i; // its operand is consumed
        }
        else if (a.startsWith("--threads="))
            v = count(a["--threads=".length .. $]);
        else if (a.startsWith("-t="))
            v = count(a[3 .. $]);
        else if (a.startsWith("-t") && a.length > 2 && !a.startsWith("--"))
            v = count(a[2 .. $]);
        if (v >= 0)
            last = v;
    }
    return cast(uint) last;
}

// Whether `args` sets the threads itself: in a spelling other than `-t N`,
// or as a `-t <count>` beside the plan's `-t $JOBS`.
private bool spellsThreads(const string[] args) @safe pure nothrow
{
    import std.algorithm.searching : startsWith;

    bool placeholder, count;
    foreach (i, a; args)
    {
        if (a != "-t" && (a.startsWith("-t") || a.startsWith("--threads")))
            return true;
        if (a == "-t" && i + 1 < args.length)
        {
            placeholder |= args[i + 1] == "$JOBS";
            bool digits = args[i + 1].length > 0;
            foreach (char c; args[i + 1])
                digits &= c >= '0' && c <= '9';
            count |= digits;
        }
    }
    return placeholder && count;
}

// Binds every `-t $JOBS` in `args` to `threads`; without one, replaces the
// value of the last `-t` whose value is a count, the one the runner obeys.
// Whether it bound anything.
private bool rebindThreads(ref string[] args, uint threads, bool orLastCount = true) @safe pure
{
    // Every `-t $JOBS` first: none may reach the runner unbound.
    bool any;
    foreach (i; 0 .. args.length)
        if (i + 1 < args.length && args[i] == "-t" && args[i + 1] == "$JOBS")
        {
            if (!any)
                args = args.dup;
            args[i + 1] = threads.to!string;
            any = true;
        }
    if (any || !orLastCount)
        return any;
    // A count, or the placeholder a plan binds at execution: another value
    // after `-t` is some other option's (`-i -t`).
    static bool isThreadCount(string s) @safe pure nothrow @nogc
    {
        if (s == "$JOBS")
            return true;
        foreach (c; s)
            if (c < '0' || c > '9')
                return false;
        return s.length > 0;
    }

    foreach_reverse (i; 0 .. args.length)
        if (i + 1 < args.length && args[i] == "-t" && isThreadCount(args[i + 1]))
        {
            args = args.dup;
            args[i + 1] = threads.to!string;
            return true;
        }
    return false;
}

///
@("run_resources.bindTestLegs")
@system unittest
{
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;
    import sparkles.build_primitives.task.model : ResourceClaim, taskId;
    import std.sumtype : match;

    auto t = Timings.parse("10000 30000 test:sparkles.wired:test-root:ldc:parallel\n");
    TaskNode leg, child, other;
    leg.id = taskId("test", "sparkles.wired", "test-root", "ldc", "8ef20d4bcc5f", "parallel").value;
    leg.resources = ResourceClaim(jobsWeight: 32);
    leg.action = TaskAction(InProcessAction("test:leg", ["cwd=/r", "--", "/r/t", "-t", "$JOBS"]));
    child = leg;
    child.action = TaskAction(ProcessAction(argv: ["/r/t", "-t", "$JOBS"]));
    other.id = taskId("compile", "sparkles.base", "library", "ldc", "0a7009e2bb3a").value;
    auto nodes = [leg, child, other];
    bindTestLegs(nodes, t, 32);
    predictTimes(nodes, t);
    // 3 cores' worth: 3 tokens, 8 threads.
    assert(nodes[0].resources.jobsWeight == 3 && nodes[0].resources.threads == 8);
    assert(nodes[1].resources.jobsWeight == 3 && nodes[1].resources.threads == 8);
    nodes[0].action.match!((ref const InProcessAction a) { assert(a.arguments[$ - 1] == "8"); }, (ref const _) { assert(false); });
    nodes[1].action.match!((ref const ProcessAction a) { assert(a.argv == ["/r/t", "-t", "8"]); }, (ref const _) { assert(false); });
    assert(nodes[0].resources.predictedDuration == 10.seconds);
    assert(nodes[2].resources.predictedDuration == 3.seconds, "a compile's typical time, no modules named");
    // The original's argument vector is untouched.
    leg.action.match!((ref const InProcessAction a) { assert(a.arguments[$ - 1] == "$JOBS"); }, (ref const _) {});

    // Threads set in another spelling keep the planned claim, clamped to the
    // capacity; another handler's arguments are left alone.
    auto spelled = leg, other_ = leg;
    spelled.action = TaskAction(ProcessAction(argv: ["/r/t", "-t", "$JOBS", "--threads=12"]));
    other_.action = TaskAction(InProcessAction("example", ["--", "-t", "32"]));
    auto left = [spelled, other_];
    bindTestLegs(left, t, 16);
    assert(left[0].resources.jobsWeight == 16 && left[0].resources.threads == 12, "charged what the runner reads, the last count");
    left[0].action.match!((ref const ProcessAction a) { assert(a.argv[2] == "16"); }, (ref const _) { assert(false); });
    assert(left[1].resources.jobsWeight == 32);
    // The caller's own threads are what the thread budget counts.
    auto wider = leg;
    wider.action = TaskAction(ProcessAction(argv: ["/r/t", "-t", "$JOBS", "--threads=32"]));
    auto w = [wider];
    bindTestLegs(w, t, 16);
    assert(w[0].resources.jobsWeight == 16 && w[0].resources.threads == 32);
    // A caller's `-t 4` after the plan's: every `$JOBS` is still bound, and
    // the caller's count is left as it is.
    auto twice = leg;
    twice.action = TaskAction(ProcessAction(argv: ["/r/t", "-t", "$JOBS", "-t", "4"]));
    auto both = [twice];
    bindTestLegs(both, t, 16);
    both[0].action.match!((ref const ProcessAction a) { assert(a.argv == ["/r/t", "-t", "16", "-t", "4"]); },
        (ref const _) { assert(false); });
    assert(both[0].resources.threads == 4);
    // Threads the caller sets without the placeholder are charged too.
    auto own = leg;
    own.action = TaskAction(ProcessAction(argv: ["/r/t", "--threads=32"]));
    auto o = [own];
    bindTestLegs(o, t, 16);
    assert(o[0].resources.jobsWeight == 16 && o[0].resources.threads == 32);
    left[1].action.match!((ref const InProcessAction a) { assert(a.arguments[$ - 1] == "32"); }, (ref const _) {});

    // Of several `-t`, the last whose value is a count is the runner's: in
    // `-i -t`, `-t` is the value of `-i`.
    auto several = leg;
    several.action = TaskAction(ProcessAction(argv: ["/r/t", "-t", "$JOBS", "-i", "-t", "-v"]));
    auto last = [several];
    bindTestLegs(last, t, 32);
    last[0].action.match!((ref const ProcessAction a) { assert(a.argv == ["/r/t", "-t", "8", "-i", "-t", "-v"]); },
        (ref const _) { assert(false); });
}

/// The timings file's format: what a line holds, and the task identities it
/// is keyed by. It names the file, as the peaks file's format does.
enum uint timingsFormat = 2;

/// The timings file beneath the cache directory: `timings-v<format>`.
string timingsPath(string cacheDir) @safe pure => text(cacheDir, "/timings-v", timingsFormat);

/**
The records at `path`, or, before any were written in its format, those at
`previous`, the format before it, but for the test legs' (CIC23): a leg its
caller narrowed recorded its peak and wall time there under the whole leg's
identity, so the legs start again from their kinds' defaults. Throws when
neither can be read.
*/
string recordsText(string path, string previous) @safe
{
    import std.algorithm.iteration : filter, map;
    import std.algorithm.searching : canFind;
    import std.array : join;
    import std.file : exists, readText;
    import std.string : lineSplitter;

    if ((() @trusted => exists(path))())
        return (() @trusted => readText(path))();
    const old = (() @trusted => readText(previous))();
    return old.lineSplitter.filter!(l => !l.canFind(" test:")).map!(l => l ~ "\n").join;
}

/// Reads the recorded timings; none when the file is missing or unreadable.
Timings loadTimings(string cacheDir) @safe
{
    import std.file : readText;

    try
        return Timings.parse(recordsText(timingsPath(cacheDir), text(cacheDir, "/timings-v", timingsFormat - 1)));
    catch (Exception)
        return Timings.init;
}

/// 85 % of a host's `total` memory: an unconfined run's cap (CIC23).
ulong hostShare(ulong total) @safe pure nothrow @nogc => total / 20 * 17;

///
@("run_resources.hostShare")
@safe pure nothrow @nogc unittest
{
    assert(hostShare(20 * gib) == 17 * gib);
    assert(hostShare(0) == 0, "unknown memory, no cap");
}

/**
The memory budget of a run on a dedicated macOS runner with `total` memory
(CIC23), which has no cgroup to bound it and no gate to follow its free
memory: 85 % of it, less `ci`'s reserve.
*/
ulong fixedBudget(ulong total) @safe pure nothrow @nogc => memoryBudget(hostShare(total), 0);

///
@("run_resources.fixedBudget")
@safe pure nothrow @nogc unittest
{
    // GitHub's macOS runner: a test leg's default prediction (4 GiB) runs alone.
    assert(fixedBudget(7 * gib) > 3 * gib && fixedBudget(7 * gib) < 4 * gib);
    assert(fixedBudget(0) == 0, "unknown memory, no budget");
}

/**
The peaks the repository's compiles and links measured on a developer's
x86-64 Linux host (`memory_peaks_seed`, which
`apps/ci/tools/memory-peaks-seed.d` writes), which a
run predicts for an action its own host has no record of. Without them a
fresh host's first run, a new CI placement's included, predicted every test
root's compile at 1.5 GiB, and those that need up to 9 ran four at once and
outgrew a 16 GiB runner. A compile's peak depends little on the host;
recorded peaks replace these as each action runs.
*/
MemoryPeak[string] seedPeaks() @safe pure
{
    import memory_peaks_seed : memoryPeaksSeed;

    return MemoryPeaks.parse(memoryPeaksSeed).peaks;
}

@("run_resources.seedPeaks")
@safe unittest
{
    import std.algorithm.searching : startsWith;

    const seed = seedPeaks();
    assert(seed.length > 100, "the repository's compiles and links");
    foreach (k, v; seed)
        assert(!v.killed && (k.startsWith("link:") || k.startsWith("compile:")), k);

    // A record of the host's own wins; the seed fills what it lacks, and
    // charges no cold margin, but sets no limit either.
    MemoryPeaks p;
    p.seed = ["compile:sparkles.hue:test-root:ldc": MemoryPeak(9 * gib)];
    import sparkles.build_primitives.task.model : taskId;

    TaskNode[] nodes = [TaskNode(id: taskId("compile", "sparkles.hue", "test-root", "ldc", "0123456789ab").value)];
    predict(nodes, p);
    assert(nodes[0].resources.memoryBytes == 9 * gib && !nodes[0].resources.memoryMeasured);
    assert(nodes[0].resources.coldBytes == 0);
    p.peaks["compile:sparkles.hue:test-root:ldc"] = MemoryPeak(7 * gib);
    predict(nodes, p);
    assert(nodes[0].resources.memoryBytes == 7 * gib && nodes[0].resources.memoryMeasured);
}

/// Sets each node's prediction from `peaks` (CIC23).
void predict(TaskNode[] nodes, const ref MemoryPeaks peaks) @safe
{
    foreach (ref n; nodes)
    {
        n.resources.memoryBytes = peaks.predict(n.id.text);
        const known = memoryIdentity(n.id.text) in peaks.peaks;
        // A scope's kill bounds the need from below, and sets no limit.
        n.resources.memoryMeasured = known && known.bytes && !known.oom;
        // TDM18: one with no record is charged conservatively while it
        // runs; a seeded one is predicted at what it measured elsewhere.
        const seeded = memoryIdentity(n.id.text) in peaks.seed;
        n.resources.coldBytes = n.resources.memoryMeasured || seeded ? 0 : coldCharge(n.id.text);
    }
}

/**
What an action with no record is charged more while it runs
(CIC23, TDM18): a test root's compile 4 GiB, above the 90th percentile
of what they measure (3.8 GiB), a link 512 MiB, about the largest; zero for
the rest, charged their default from the start.
*/
ulong coldCharge(string taskId) @safe pure nothrow
{
    import std.algorithm.searching : canFind, startsWith;

    if (taskId.startsWith("compile:") && taskId.canFind(":test-root:"))
        return 4 * gib;
    if (taskId.startsWith("link:"))
        return 512 * mib;
    return 0;
}

version (linux):

/// What a run reads to bound its memory and disks, and the gate over them.
final class RunWatch
{
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;

    private string[] paths;         // a path on each file system the run writes
    private string storePath;       // the store's
    private string[] pressureFiles; // the bounding cgroup's, then the host's
    private string cache;           // the store's cache directory, for eviction
    private string cgroupDir;       // the bounding cgroup's directory; empty: the host
    /// TDM19: the memory below which pressure holds admission: a fifth of
    /// the run's budget, at least 4 GiB and at most half of it (CIC23).
    ulong holdMargin = ulong.max;
    private MonoTime lastAsked, lastEvicted;
    private bool asked, evictedOnce;
    private DiskState[] lastDisks; // the file systems at the last sample
    private double lastPressure;   // the memory pressure then
    private shared bool evicting;
    private Thread evictor;
    // The file systems as a test injects them, read instead of `disks`.
    package DiskState[] delegate() @safe diskSource;

    // TDM10: the tokens the run may hold, followed while it runs (zero: not
    // followed): the processors online less the work outside the run,
    // averaged over the last five samples, two seconds apart.
    private uint cpuCeiling, cpuNow;
    private HostCpu cpuWas;
    private ulong ownWas;
    private MonoTime cpuAt;
    private ulong[5] outside;
    private size_t outsideSeen;
    private string ownCpuStat; // the run's own cgroup's `cpu.stat`
    // The counters as a test injects them, read instead of the files.
    package bool delegate(out HostCpu host, out ulong ownMicros) @safe cpuSource;

    /**
    Follows the host's CPUs (TDM10): the gate's tokens start at `initial`,
    the capacity the load at the start leaves, and from the first two
    samples on are the processors online less the work outside the run,
    the CPU time of its own cgroup discounted, never past `ceiling`. A run
    whose counters cannot be read keeps `initial`.
    */
    void followCpu(uint ceiling, uint initial) @safe
    {
        import std.file : readText;

        cpuCeiling = ceiling;
        cpuNow = initial < ceiling ? initial : ceiling;
        try
            ownCpuStat = "/sys/fs/cgroup" ~ unifiedCgroupOf((() @trusted => readText("/proc/self/cgroup"))()) ~ "/cpu.stat";
        catch (Exception)
            ownCpuStat = null;
    }

    /// The tokens the gate gives now; `uint.max` when the CPUs are not followed.
    uint cpuTokensNow() const @safe pure nothrow @nogc => cpuCeiling ? cpuNow : uint.max;

    // Reads the counters: the host's and the run's own cgroup's.
    private bool readCpu(out HostCpu host, out ulong ownMicros) @safe
    {
        import std.file : readText;

        if (cpuSource !is null)
            return cpuSource(host, ownMicros);
        try
        {
            host = parseProcStat((() @trusted => readText("/proc/stat"))());
            ownMicros = ownCpuStat.length ? cpuUsageMicros((() @trusted => readText(ownCpuStat))()) : ulong.max;
        }
        catch (Exception)
            return false;
        return host.total > 0 && host.online > 0 && ownMicros != ulong.max;
    }

    // Samples the counters at most every two seconds and updates the tokens.
    package void sampleCpu(MonoTime now) @safe
    {
        if (!cpuCeiling || cpuAt != MonoTime.init && now - cpuAt < 2.seconds)
            return;
        HostCpu host;
        ulong own;
        if (!readCpu(host, own))
            return;
        if (cpuAt != MonoTime.init && own >= ownWas)
        {
            const elapsed = (now - cpuAt).total!"usecs";
            outside[outsideSeen++ % outside.length] = externalCenti(cpuWas, host, own - ownWas, elapsed);
            const n = outsideSeen < outside.length ? outsideSeen : outside.length;
            ulong sum;
            foreach (o; outside[0 .. n])
                sum += o;
            cpuNow = cpuTokens(host.online, sum / n, cpuCeiling);
        }
        cpuWas = host;
        ownWas = own;
        cpuAt = now;
    }

    /**
    Watches the file systems of `storeDir`, `runDir` and the temporary
    directory, the store beneath `cacheDir`, and the memory pressure of the
    cgroup `limitCgroup` that bounds the run (the host's when it is empty or
    its file cannot be read).
    */
    this(string cacheDir, string storeDir, string runDir, string limitCgroup) @safe
    {
        import std.file : tempDir;

        cache = cacheDir;
        storePath = storeDir;
        paths = [storeDir, runDir, tempDir];
        cgroupDir = limitCgroup.length ? "/sys/fs/cgroup" ~ limitCgroup : null;
        pressureFiles = limitCgroup.length ? ["/sys/fs/cgroup" ~ limitCgroup ~ "/memory.pressure",
            "/proc/pressure/memory"] : ["/proc/pressure/memory"];
    }

    /**
    The file systems now, one per device: each path's deepest existing
    directory, so a run directory not made yet is watched where it will be.
    */
    DiskState[] disks() @safe
    {
        import std.path : dirName;

        DiskState[] all;
        ulong[] devices;
        foreach (p; paths)
        {
            ulong device;
            DiskState d;
            for (string at = p; at.length; at = at.dirName)
            {
                if (statPath(at, device, d.size, d.free))
                    break;
                if (at == at.dirName)
                    break;
            }
            if (!device && !d.size)
                continue;
            d.name = p;
            d.hasStore = p == storePath;
            bool seen;
            foreach (i, dev; devices)
                if (dev == device)
                {
                    all[i].hasStore |= d.hasStore;
                    seen = true;
                }
            if (seen)
                continue;
            devices ~= device;
            all ~= d;
        }
        return all;
    }

    /**
    The gate (TDM19): the file systems and the memory pressure read at most
    every 200 ms, the memory available on every ask, so the headroom
    (TDM18) pairs with the resident sets the executor credits as it asks.
    Under a reserve on the store's file system it starts evicting the store
    down to what fits, on a thread of its own, at most every 30 seconds, and
    holds meanwhile.
    */
    AdmissionGate gate() @safe
    {
        import std.file : readText;

        const now = MonoTime.currTime;
        if (!asked || now - lastAsked >= 200.msecs)
        {
            asked = true;
            lastAsked = now;
            lastDisks = diskSource !is null ? diskSource() : disks();
            foreach (ref d; lastDisks)
                if (d.hasStore && d.free < diskReserve(d.size) && !atomicLoad(evicting)
                    && (!evictedOnce || now - lastEvicted > 30.seconds))
                {
                    evictedOnce = true;
                    lastEvicted = now;
                    startEviction(evictionDeficit(d.free, diskReserve(d.size)));
                    break;
                }
            lastPressure = 0;
            foreach (file; pressureFiles)
            {
                try
                {
                    lastPressure = pressureOf((() @trusted => readText(file))());
                    break;
                }
                catch (Exception)
                    continue;
            }
        }
        sampleCpu(now);
        auto g = decideGate(lastDisks, lastPressure, available(), holdMargin);
        g.tokens = cpuTokensNow;
        return g;
    }

    /**
    The memory available to the run: the host's (`MemAvailable`), and at most
    what the bounding cgroup and each of its ancestors with a limit leaves
    (`chainRoom`), so a run in a slice other runs share waits for room in the
    slice; zero when a limited cgroup's counters cannot be read. Unbounded,
    the chain is this process's own cgroup's.
    */
    ulong available() @safe
    {
        import sparkles.base.hw_caps : hwAvailableMemoryBytes;

        const host = (() @trusted => hwAvailableMemoryBytes())();
        return roomOrHost(chainRoom(readCgroupChain("/sys/fs/cgroup", chainStart)), host);
    }

    // The cgroup whose chain bounds the run: the bounding cgroup, else this
    // process's own.
    private string chainStart() @safe
    {
        import std.file : readText;

        if (cgroupDir.length)
            return cgroupDir["/sys/fs/cgroup".length .. $];
        try
            return unifiedCgroupOf((() @trusted => readText("/proc/self/cgroup"))());
        catch (Exception)
            return null;
    }

    /// The free space of each file system, for the run's report.
    string report() @safe
    {
        import std.conv : text;

        string s;
        foreach (ref d; disks())
            s ~= text(s.length ? "; " : "", d.name, " ", sizeText(d.free), " free of ", sizeText(d.size));
        return s;
    }

    /// Waits for an eviction the gate started.
    void finish() @safe
    {
        if (evictor !is null)
            (() @trusted => cast(void) evictor.join(false))();
        evictor = null;
    }

    // Evicts the store's results by `bytes`, freeing them (build graph BGS5,
    // CIC23), off the scheduler: its walks would stall every fiber.
    private void startEviction(ulong bytes) @safe
    {
        import std.array : appender;
        import std.conv : text;
        import sparkles.build_graph.execute : storeOperation;

        finish();
        atomicStore(evicting, true);
        const dir = cache;
        // `@trusted`: the thread reads only its own copy of the directory and
        // the shared flag.
        evictor = (() @trusted => new Thread({
            scope (exit)
                atomicStore(evicting, false);
            try
            {
                auto size = appender!string;
                cast(void) storeOperation(dir, "size", size);
                auto discard = appender!string;
                cast(void) storeOperation(dir, text("reclaim=", evictionBound(resultBytesOf(size[]), bytes)), discard);
            }
            catch (Exception)
            {
            }
        }))();
        (() @trusted { evictor.isDaemon = true; evictor.start(); })();
    }
}

// `statvfs` and `stat` of `path`: its device, size and free bytes; false when
// it does not exist or cannot be read.
private bool statPath(string path, out ulong device, out ulong size, out ulong free) @trusted
{
    import core.checkedint : mulu;
    import core.sys.posix.sys.stat : stat, stat_t;
    import core.sys.posix.sys.statvfs : statvfs, statvfs_t;
    import std.string : toStringz;

    const z = path.toStringz;
    statvfs_t vs;
    stat_t st;
    if (statvfs(z, &vs) != 0 || stat(z, &st) != 0)
        return false;
    const block = cast(ulong) (vs.f_frsize ? vs.f_frsize : vs.f_bsize);
    bool o1, o2;
    size = mulu(cast(ulong) vs.f_blocks, block, o1);
    free = mulu(cast(ulong) vs.f_bavail, block, o2);
    if (o1)
        size = ulong.max;
    if (o2)
        free = ulong.max;
    device = cast(ulong) st.st_dev;
    return true;
}

/// The memory limit a run's budget is capped by, and where it was read.
struct MemoryLimit
{
    ulong bytes;   /// 0 when none could be read
    /// The bounding cgroup whose `memory.max` it is; empty for 85 % of the
    /// host's memory.
    string cgroup;
}

/**
The memory limit that caps the run's budget (CIC23): the smallest `memory.max`
of the cgroup `limitCgroup` that bounds the run and its ancestors
(`chainLimit`), else 85 % of the host's memory, as a
scope's default limit is. Computed once; what the host has free bounds the
budget below it as the run goes (`AdmissionGate.headroom`).
*/
MemoryLimit memoryLimitOf(string limitCgroup) @safe
{
    import sparkles.base.hw_caps : hwMemoryBytes;

    if (limitCgroup.length)
    {
        const limit = chainLimit(readCgroupChain("/sys/fs/cgroup", limitCgroup));
        if (limit.bytes)
            return limit;
    }
    return MemoryLimit(hostShare((() @trusted => hwMemoryBytes())()));
}

/// The smallest limit of a chain of cgroups (`readCgroupChain`): an
/// ancestor's below the bounding cgroup's own caps the run (CIC23). None
/// when no level has one.
MemoryLimit chainLimit(const CgroupMemory[] levels) @safe pure
{
    MemoryLimit least;
    foreach (ref l; levels)
        if (const limit = limitOf(l.max))
            if (!least.bytes || limit < least.bytes)
                least = MemoryLimit(limit, l.cgroup);
    return least;
}

///
@("run_resources.chainLimit")
@safe pure unittest
{
    assert(chainLimit([CgroupMemory("/s/a.scope", "21474836480\n"), CgroupMemory("/s", "19327352832\n"),
        CgroupMemory("/", "max\n")]) == MemoryLimit(18 * gib, "/s"), "a slice below its scope's limit caps it");
    assert(chainLimit([CgroupMemory("/s/a.scope", "1073741824\n"), CgroupMemory("/s", "19327352832\n")])
        == MemoryLimit(gib, "/s/a.scope"));
    assert(chainLimit([CgroupMemory("/a", "max\n"), CgroupMemory("/b", null)]) == MemoryLimit.init);
}

/// The log line of a run's memory budget, capped at `cap` from `limit`.
string budgetText(ulong cap, MemoryLimit limit) @safe pure
    => !limit.bytes ? "memory budget: none, the host's memory unknown"
    : "memory budget: at most " ~ sizeText(cap) ~ (limit.cgroup.length
        ? ", from the memory.max of " ~ limit.cgroup ~ ", " ~ sizeText(limit.bytes)
        : ", from 85 % of the host's memory, " ~ sizeText(limit.bytes))
        ~ "; less while the host has less free";

/// The budget names its cap and where it came from: a cgroup's limit, the
/// host's memory, or nothing.
@("run_resources.budgetText")
@safe pure unittest
{
    assert(budgetText(17 * gib, MemoryLimit(20 * gib, "/user.slice/sparkles-ci-1-2.scope"))
        == "memory budget: at most 17.0GiB, from the memory.max of /user.slice/sparkles-ci-1-2.scope, 20.0GiB; "
        ~ "less while the host has less free");
    assert(budgetText(5 * gib, MemoryLimit(7 * gib))
        == "memory budget: at most 5.0GiB, from 85 % of the host's memory, 7.0GiB; less while the host has less free");
    assert(budgetText(0, MemoryLimit(0)) == "memory budget: none, the host's memory unknown");
}

/// This process's resident set, in bytes.
ulong residentBytes() @safe
{
    import std.file : readText;

    try
        return residentOf((() @trusted => readText("/proc/self/status"))());
    catch (Exception)
        return 0;
}

/// The peaks file's format: what a line holds, and the task identities it
/// is keyed by. It names the file, so revisions with another format keep
/// their own beside this one's and never misread it.
enum uint peaksFormat = 3;

/// The peaks file beneath the cache directory: `memory/peaks-v<format>`.
string peaksPath(string cacheDir) @safe pure => text(cacheDir, "/memory/peaks-v", peaksFormat);

@("run_resources.peaksPath.versioned")
@safe pure unittest
{
    assert(peaksPath("/c") == text("/c/memory/peaks-v", peaksFormat));
    assert(timingsPath("/c") == text("/c/timings-v", timingsFormat));
}

/// Reads the recorded peaks, none when the file is missing or unreadable,
/// over the seed (`seedPeaks`).
MemoryPeaks loadPeaks(string cacheDir) @safe
{
    import std.file : readText;

    MemoryPeaks p;
    try
        p = MemoryPeaks.parse(recordsText(peaksPath(cacheDir), text(cacheDir, "/memory/peaks-v", peaksFormat - 1)));
    catch (Exception)
        p = MemoryPeaks.init;
    p.seed = seedPeaks();
    return p;
}

/**
What of `stats` may predict the next run (CIC23, TDM18), as `savePeaks` and
`saveTimings` read it (its peaks, wall and CPU times, and outcomes): all of it
but the peaks and wall times of the test legs of the packages in `narrowed`
(`RunOptions.narrowed`, by name: `sparkles:base`), which ran a narrower
selection than their whole legs (`ci test :base -- -i Buffer`) under the same
identity. A filtered leg's small peak would set the whole leg's limit, which
kills it and doubles until it fits. Its own prediction is the leg's, at most
what the whole leg needs.
*/
RunStats representativeOf(const ref RunStats stats, const string[] narrowed) @safe pure
{
    import std.algorithm.searching : any, startsWith;
    import std.array : replace;

    RunStats kept;
    string[] prefixes;
    foreach (name; narrowed)
        prefixes ~= "test:" ~ name.replace(":", ".") ~ ":";
    bool narrowedLeg(string id) => prefixes.any!(p => id.startsWith(p));
    foreach (k, v; stats.memoryPeaks)
        if (!narrowedLeg(k))
            kept.memoryPeaks[k] = v;
    foreach (k, v; stats.wallTimes)
        if (!narrowedLeg(k))
            kept.wallTimes[k] = v;
    foreach (k, v; stats.succeeded)
        kept.succeeded[k] = v;
    foreach (k, v; stats.cpuTimes)
        kept.cpuTimes[k] = v;
    foreach (k, v; stats.outcomes)
        kept.outcomes[k] = v;
    return kept;
}

/// The kills a narrowed leg used to cause: `ci test :build-primitives -- -i x`
/// recorded its leg's 100 MiB peak, so the next unfiltered run predicted the
/// leg at 100 MiB and limited it at 512 MiB, the floor, killing it there and
/// again at 1 GiB before its 1.7 GB fit. A narrowed leg records nothing; the
/// other actions of its run, and the legs of other packages, still do.
@("run_resources.representativeOf.aNarrowedLegPredictsNothing")
@system unittest
{
    import std.array : split;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.build_primitives.task.model : taskId;
    import sparkles.build_primitives.task.process : ProcessDriverOptions, memoryLimitOf;

    const cache = buildPath(tempDir, text("ci-narrowed-", thisProcessID));
    mkdirRecurse(cache);
    scope (exit)
        if (exists(cache))
            rmdirRecurse(cache);
    enum leg = "test:sparkles.build-primitives:test-root:ldc:752a6027f532:parallel";
    enum other = "test:sparkles.base:test-root:ldc:0a7009e2bb3a:parallel";
    enum compile = "compile:sparkles.build-primitives:test-root:ldc:752a6027f532";
    // A cache from before: its previous format holds the filtered leg's record.
    {
        import std.file : write;

        mkdirRecurse(buildPath(cache, "memory"));
        write(text(cache, "/memory/peaks-v", peaksFormat - 1), text(100 * mib, " ", memoryIdentity(leg), "\n",
            3 * gib, " ", memoryIdentity(compile), "\n"));
        auto legacy = loadPeaks(cache);
        assert(memoryIdentity(leg) !in legacy.peaks, "a legacy leg record predicts nothing");
        assert(legacy.predict(compile) == 3 * gib, "the rest carries over");
        // Its timings too: wall and CPU milliseconds, then the identity.
        write(text(cache, "/timings-v", timingsFormat - 1), text("2000 1500 ", memoryIdentity(leg), "\n",
            "9000 8000 ", memoryIdentity(compile), "\n"));
        const times = loadTimings(cache).times;
        assert(memoryIdentity(leg) !in times && memoryIdentity(compile) in times, text(times));
    }
    RunStats filtered;
    filtered.memoryPeaks[memoryIdentity(leg)] = MemoryPeak(100 * mib);
    filtered.memoryPeaks[memoryIdentity(other)] = MemoryPeak(300 * mib);
    filtered.memoryPeaks[memoryIdentity(compile)] = MemoryPeak(3 * gib);
    filtered.wallTimes[leg] = 2.seconds;
    filtered.succeeded[leg] = true;
    const narrowed = ["sparkles:build-primitives"];
    savePeaks(cache, [representativeOf(filtered, narrowed)]);

    auto peaks = loadPeaks(cache);
    TaskNode[] next = [TaskNode(id: taskId(leg.split(":")).value)];
    predict(next, peaks);
    assert(!next[0].resources.memoryMeasured, "the narrowed leg recorded nothing");
    const options = ProcessDriverOptions(memoryLimitFactor: 2, memoryLimitFloor: 512 * mib,
        memoryLimitCeiling: 22 * gib);
    assert(memoryLimitOf(next[0], options) == 22 * gib, "unmeasured: the ceiling alone, never the 512 MiB floor");
    assert(peaks.predict(other) == 300 * mib && peaks.predict(compile) == 3 * gib, "the rest of the run records");
    const kept = representativeOf(filtered, narrowed);
    assert(timingsOf(kept).length == 0, "nor its wall time");

    // Unnarrowed, the same run records the leg: what the next one predicts.
    savePeaks(cache, [representativeOf(filtered, null)]);
    peaks = loadPeaks(cache);
    predict(next, peaks);
    assert(next[0].resources.memoryMeasured && next[0].resources.memoryBytes == 100 * mib);
}

/**
Records a run's peaks: the largest per identity, merged into what the file
holds under an exclusive lock on its `.lock` file, so runs sharing the cache never
lose each other's, written to a temporary file of its own and renamed. Nothing
is written when the run measured nothing new.
*/
void savePeaks(string cacheDir, const RunStats[] stats) @safe
{
    bool any;
    foreach (ref st; stats)
        any |= st.memoryPeaks.length > 0;
    if (!any)
        return;
    rewriteLocked(peaksPath(cacheDir), text(cacheDir, "/memory/peaks-v", peaksFormat - 1), (string current) {
        auto peaks = MemoryPeaks.parse(current);
        bool changed;
        foreach (ref st; stats)
            changed |= peaks.merge(st.memoryPeaks);
        return changed ? peaks.text : null;
    });
}

/**
Records a run's timings (CIC11, CIC23) as `savePeaks` records peaks, under a
lock on `timings-v<format>.lock`: each action that succeeded replaces its identity's
record.
*/
void saveTimings(string cacheDir, const RunStats[] stats) @safe
{
    Timing[string] measured;
    foreach (ref st; stats)
        foreach (k, v; timingsOf(st))
            if (auto known = k in measured)
            {
                if (known.wall < v.wall)
                    *known = v;
            }
            else
                measured[k] = v;
    if (!measured.length)
        return;
    rewriteLocked(timingsPath(cacheDir), text(cacheDir, "/timings-v", timingsFormat - 1), (string current) {
        auto timings = Timings.parse(current);
        return timings.merge(measured) ? timings.text : null;
    });
}

// Replaces the file at `path` with what `update` makes of its text (when it
// is missing, `previous`'s as `recordsText` keeps it, else empty), under an
// exclusive lock on `<path>.lock`, through a temporary file of its own
// renamed over it; `update` returning null writes
// nothing. A failure to lock or write loses the record, never the run.
private void rewriteLocked(string path, string previous, scope string delegate(string) @safe update) @safe
{
    import core.sys.posix.fcntl : F_SETLKW, F_WRLCK, O_CLOEXEC, O_CREAT, O_RDWR, fcntl, flock, open;
    import core.sys.posix.unistd : close;
    import std.file : exists, mkdirRecurse, readText, remove, rename, write;
    import std.path : dirName;
    import std.process : thisProcessID;
    import std.random : uniform;
    import std.string : toStringz;

    try
        mkdirRecurse(path.dirName);
    catch (Exception)
        return;
    const lockFd = (() @trusted => open((path ~ ".lock").toStringz, O_RDWR | O_CREAT | O_CLOEXEC, 420 /* 0o644 */))();
    if (lockFd < 0)
        return;
    scope (exit)
        (() @trusted => cast(void) close(lockFd))(); // releases the lock
    flock lock;
    lock.l_type = F_WRLCK;
    if ((() @trusted => fcntl(lockFd, F_SETLKW, &lock))() != 0)
        return;
    string current;
    try
        current = recordsText(path, previous);
    catch (Exception)
    {
    }
    const next = update(current);
    if (next is null)
        return;
    const tmp = path ~ "." ~ thisProcessID.to!string ~ "." ~ uniform!uint.to!string;
    try
    {
        scope (failure)
            if (exists(tmp))
                remove(tmp);
        write(tmp, next);
        rename(tmp, path);
    }
    catch (Exception)
    {
    }
}


///
@("run_resources.coldCharge")
@safe pure nothrow unittest
{
    assert(coldCharge("compile:sparkles.ui:test-root:ldc:abc") == 4 * gib);
    assert(coldCharge("link:sparkles.ui:test-root:ldc:abc") == 512 * mib);
    assert(coldCharge("compile:sparkles.ui:library:ldc:abc") == 0);
}

/// TDM20, CIC23, the task-DAG PLAN's M7 gate: the limit a run killed an
/// action at (`RunStats.memoryPeaks`, which
/// `build_graph.execute.memoryPeaks.aKillRecordsItsLimit` shows a kill
/// records) is saved with the cache's peaks, and the next run, an edit later
/// (another key digest), predicts it, measured, so its limit is twice it;
/// a success after it replaces it.
@("run_resources.predict.theLimitAKillRecorded")
@system unittest
{
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import sparkles.build_primitives.task.model : taskId;
    import sparkles.build_primitives.task.process : ProcessDriverOptions, memoryLimitOf;

    const cache = buildPath(tempDir, text("ci-peaks-", thisProcessID));
    mkdirRecurse(cache);
    scope (exit)
        if (exists(cache))
            rmdirRecurse(cache);
    RunStats killedRun;
    killedRun.memoryPeaks[memoryIdentity("generate:r.big:library:ldc:abc123abc123")] = MemoryPeak(768 * mib, true);
    savePeaks(cache, [killedRun]);

    TaskNode[] next = [TaskNode(id: taskId("generate", "r.big", "library", "ldc", "def456def456").value)];
    auto peaks = loadPeaks(cache);
    predict(next, peaks);
    assert(next[0].resources.memoryBytes == 768 * mib && next[0].resources.memoryMeasured);
    const options = ProcessDriverOptions(memoryLimitFactor: 2, memoryLimitCeiling: 8 * gib);
    assert(memoryLimitOf(next[0], options) == 1536 * mib, "twice the limit it was killed at");

    // It passes under that limit, peaking at 300 MiB: a success replaces the
    // kill, though smaller.
    RunStats passed;
    passed.memoryPeaks[memoryIdentity(next[0].id.text)] = MemoryPeak(300 * mib);
    savePeaks(cache, [passed]);
    peaks = loadPeaks(cache);
    predict(next, peaks);
    assert(next[0].resources.memoryBytes == 300 * mib);
}

/**
The resources of a run watched by `watch` (CIC23): its budget's cap from the
cgroup that bounds it (`limitCgroup`, or 85 % of the host's memory), less
`ci`'s reserve; a gate over `watch`, whose headroom bounds the budget below the
cap as the host's free memory goes and comes (TDM18); and, when its actions
are accounted, limits at twice each prediction, never above the cap, however
little the host has free. `budgetLine` says the cap and where it came from.
*/
RunResources resourcesFor(RunWatch watch, string limitCgroup, bool accounted, out string budgetLine) @safe
{
    RunResources r;
    const limit = memoryLimitOf(limitCgroup);
    r.memoryBudget = memoryBudget(limit.bytes, residentBytes());
    budgetLine = budgetText(r.memoryBudget, limit);
    r.gate = &watch.gate;
    watch.holdMargin = holdMarginOf(r.memoryBudget);
    r.memoryLimitFactor = accounted ? 2 : 0;
    // An action too large for what the host has free runs alone (TDM18),
    // and is killed only past the cap.
    r.memoryLimitCeiling = r.memoryBudget;
    return r;
}

/// CIC23, BGS5, the task-DAG PLAN's M7 gate: the gate that finds the store's
/// file system under its reserve holds admission and starts evicting the
/// store, freeing what it holds, and a file system above its reserve
/// evicts nothing. The free space is injected; the store is real, holding
/// one published result.
@("run_resources.RunWatch.gateEvictsUnderTheReserve")
@system unittest
{
    import std.algorithm.iteration : splitter;
    import std.algorithm.searching : canFind;
    import std.array : appender;
    import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import sparkles.build_graph.actions : Action, ActionGraph, ActionKind, DeclaredOutput, defaultWeight;
    import sparkles.build_graph.execute : RunLayout, executionNodes, runActions, storeOperation;
    import sparkles.build_primitives.task.action : EnvEntry, ProcessAction, TaskAction;
    import sparkles.build_primitives.task.model : taskId;

    string sh;
    foreach (dir; environment.get("PATH", "").splitter(':'))
        if (exists(buildPath(dir, "sh")))
        {
            sh = buildPath(dir, "sh");
            break;
        }
    assert(sh.length, "sh is on PATH");
    const top = buildPath(tempDir, text("ci-evict-", thisProcessID));
    scope (exit)
        if (exists(top))
            rmdirRecurse(top);
    const root = buildPath(top, "tree"), cache = buildPath(top, "cache"), run = buildPath(cache, "runs", "one");
    mkdirRecurse(root);
    mkdirRecurse(run);
    ActionGraph g;
    g.actions ~= Action(ActionKind.generate, taskId("generate", "r.out", "library", "ldc", "abc123abc123").value, 0,
        // It states its environment: a generator that states none has no key,
        // so it would publish nothing.
        TaskAction(ProcessAction(argv: [sh, "-c", "head -c 1048576 /dev/zero > $OUT/done"],
            envDelta: [EnvEntry("PATH", environment.get("PATH", ""))])),
        [DeclaredOutput("done")], defaultWeight(ActionKind.generate));
    auto layout = RunLayout(root, run, cache);
    auto log = appender!string;
    assert(runActions(executionNodes(g, layout, [EnvEntry("PATH", environment.get("PATH", ""))]), g, layout, log, 1)
        .exitCode == 0, log[]);
    ulong results()
    {
        auto size = appender!string;
        assert(storeOperation(cache, "size", size) == 0, size[]);
        assert(size[].canFind(" results, "), size[]);
        return resultBytesOf(size[]);
    }
    assert(results() >= 1 << 20, "the run published its output");

    // Above the reserve: open, and nothing evicted.
    auto roomy = new RunWatch(cache, cache, run, null);
    scope (exit)
        roomy.finish();
    roomy.diskSource = () => [DiskState(cache, 10 * gib, 5 * gib, true)];
    roomy.pressureFiles = null; // the host's memory pressure holds nothing here
    assert(roomy.gate().kind == AdmissionGate.Kind.open);
    roomy.finish();
    assert(results() >= 1 << 20, "nothing evicted above the reserve");

    // Under it, by more than the store holds: a hold, and every result
    // evicted, its bytes freed by the time the eviction ends.
    auto tight = new RunWatch(cache, cache, run, null);
    scope (exit)
        tight.finish(); // the evictor joined before the fixture goes, whatever fails
    tight.diskSource = () => [DiskState(cache, 10 * gib, 3 * gib / 4, true)]; // between floor and reserve
    tight.pressureFiles = null;
    assert(tight.gate().kind == AdmissionGate.Kind.holdUnbounded);
    tight.finish();
    assert(results() == 0, text(results(), " bytes of results left"));
}
