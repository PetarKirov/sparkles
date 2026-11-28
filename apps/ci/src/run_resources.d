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

/// The memory peaks recorded for each action identity (CIC23).
struct MemoryPeaks
{
    MemoryPeak[string] peaks; ///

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
            if (fields.length < 2 || fields.length > 3 || fields.length == 3 && fields[2] != "killed")
                continue;
            ulong bytes;
            try
                bytes = fields[0].to!ulong;
            catch (Exception)
                continue;
            if (bytes)
                p.peaks[fields[1].idup] = MemoryPeak(bytes, fields.length == 3);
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
            s ~= peaks[k].bytes.to!string ~ " " ~ k ~ (peaks[k].killed ? " killed\n" : "\n");
        return s[];
    }

    /**
    Records a run's peaks: the larger of the old and the new for each, a kill
    recording the limit it was killed at, so the next limit is twice that,
    up to the run's ceiling (TDM20). Whether anything changed.
    */
    bool merge(const MemoryPeak[string] run) @safe pure
    {
        bool changed;
        foreach (k, v; run)
        {
            const old = k in peaks;
            const next = MemoryPeak(old && old.bytes > v.bytes ? old.bytes : v.bytes, v.killed);
            if (!old || *old != next)
            {
                peaks[k] = next;
                changed = true;
            }
        }
        return changed;
    }

    /// The prediction for the action `taskId`: its recorded peak, else its
    /// kind's default (CIC23).
    ulong predict(string taskId) const @safe pure
    {
        import std.algorithm.searching : canFind, startsWith;

        if (auto known = memoryIdentity(taskId) in peaks)
            return known.bytes;
        // Measured cold on pc2-local: a test root's compile peaks at 4.5–9.2 GB.
        if (taskId.startsWith("compile:") && taskId.canFind(":test-root:"))
            return 8 * gib;
        if (taskId.startsWith("compile:") || taskId.startsWith("link:"))
            return 2 * gib;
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
    assert(p.predict("compile:sparkles.ui:test-root:ldc:abc") == 8 * gib, "a test root's compile");
    assert(p.predict("compile:sparkles.ui:library:ldc:abc") == 2 * gib);
    assert(p.predict("link:sparkles.ui:test-root:ldc:abc") == 2 * gib);
    assert(p.predict("test:sparkles.ui:test-root:ldc:8ef20d4bcc5f:parallel") == 4 * gib);
    assert(p.predict("archive:sparkles.ui:library:ldc:abc") == 512 * mib);
    assert(p.predict("generate:sparkles.ui:test-root:abc") == 512 * mib);
    assert(p.merge(["compile:sparkles.base:library:ldc": MemoryPeak(2 * mib), "link:sparkles.ci:test-root:ldc": MemoryPeak(3)]));
    assert(p.peaks["compile:sparkles.base:library:ldc"].bytes == 2 * mib && p.peaks["link:sparkles.ci:test-root:ldc"].bytes == 7,
        "the largest is kept");
    assert(!p.merge(["link:sparkles.ci:test-root:ldc": MemoryPeak(3)]), "nothing larger, nothing changed");
    // Killed at 1 GiB: the next prediction is that limit, so the next limit 2 GiB.
    assert(p.merge(["archive:x": MemoryPeak(gib, true)]) && p.predict("archive:x") == gib);
    assert(MemoryPeaks.parse(p.text).peaks == p.peaks);
}

/**
The memory budget (CIC23): `limit` (the memory limit of the cgroup that bounds
the run, or, unconfined, the memory available at the start) less `ci`'s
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

/// `bytes` for a message: MiB below 1 GiB, else GiB with one decimal.
string sizeText(ulong bytes) @safe pure
{
    import std.format : format;

    return bytes < gib ? format!"%s MiB"(bytes / mib) : format!"%.1f GiB"(double(bytes) / gib);
}

///
@("run_resources.sizeText")
@safe pure unittest
{
    assert(sizeText(512 * mib) == "512 MiB", "a small tmpfs is not 0 GiB");
    assert(sizeText(3 * gib + gib / 2) == "3.5 GiB");
}

/**
The gate's answer (TDM19, CIC23) for the file systems `disks` and the memory
pressure `pressure` (PSI `some avg10`, in percent): a cancel under a floor, an
unbounded hold under a reserve, a bounded hold over 10 % pressure, else open.
*/
AdmissionGate decideGate(const DiskState[] disks, double pressure) @safe pure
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
    if (pressure > 10)
        return AdmissionGate(AdmissionGate.Kind.holdBounded, text("memory pressure ", pressure, " %"));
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
    const tight = DiskState("/home", 400 * gib, 4 * gib, true);
    const g = decideGate([tight], 0);
    assert(g.kind == AdmissionGate.Kind.holdUnbounded && g.message.canFind("/home"), "under its reserve");
    const full = DiskState("/tmp", 400 * gib, 2 * gib, false);
    assert(decideGate([roomy, full], 0).kind == AdmissionGate.Kind.cancel, "under its floor, anywhere");
    assert(decideGate([full], 0).message.canFind("/tmp"), "the message names the file system");
    // A small tmpfs gets a small reserve: 1 GiB has 100 MiB.
    assert(diskReserve(gib) == gib / 10 && diskFloor(gib) == gib / 20);
    assert(decideGate([DiskState("/tmp", gib, 200 * mib)], 0).kind == AdmissionGate.Kind.open);
    assert(decideGate([DiskState("/tmp", gib, 40 * mib)], 0).message.canFind("40 MiB free"));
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
            if (wall && wall < long.max && cpu < long.max)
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
    wall time, else its kind's typical one.
    */
    Duration predictDuration(string taskId) const @safe pure
    {
        import std.algorithm.searching : canFind, startsWith;

        if (auto known = memoryIdentity(taskId) in times)
            return known.wall;
        if (taskId.startsWith("compile:") && taskId.canFind(":test-root:"))
            return 15.seconds;
        if (taskId.startsWith("compile:"))
            return 3.seconds;
        if (taskId.startsWith("test:"))
            return 5.seconds;
        if (taskId.startsWith("link:"))
            return 1.seconds;
        return 500.msecs;
    }

    /**
    The threads, and so the tokens, of the test leg `taskId` planned at
    `planned` threads (CIC11): twice the parallelism its last run reached,
    its CPU over its wall time, rounded up, at least one and at most
    `planned`; without a record, `planned` but at most `unmeasuredLegThreads`.
    */
    uint legThreads(string taskId, uint planned) const @safe pure
    {
        if (planned <= 1)
            return planned;
        auto known = memoryIdentity(taskId) in times;
        if (!known)
            return planned < unmeasuredLegThreads ? planned : unmeasuredLegThreads;
        const wall = known.wall.total!"msecs";
        const cpu = known.cpu.total!"msecs";
        const twice = (2 * cpu + wall - 1) / wall;
        return twice < 1 ? 1 : twice > planned ? planned : cast(uint) twice;
    }
}

/// The threads of a test leg no run has timed (CIC11).
enum uint unmeasuredLegThreads = 8;

///
@("run_resources.Timings")
@safe pure unittest
{
    auto t = Timings.parse("2000 1900 compile:sparkles.base:library:ldc\nbad line\n0 5 link:x:test-root:ldc\n"
        ~ "10000 30000 test:sparkles.wired:test-root:ldc:parallel\n100 0 test:sparkles.tiny:test-root:ldc:parallel\n");
    assert(t.predictDuration("compile:sparkles.base:library:ldc:0a7009e2bb3a") == 2.seconds, "recorded, any digest");
    assert(t.predictDuration("link:x:test-root:ldc:abc") == 1.seconds, "no wall time is no record");
    assert(t.predictDuration("compile:sparkles.ui:test-root:ldc:abc") == 15.seconds);
    // 3 cores' worth, twice that: 6 threads.
    assert(t.legThreads("test:sparkles.wired:test-root:ldc:8ef20d4bcc5f:parallel", 32) == 6);
    assert(t.legThreads("test:sparkles.wired:test-root:ldc:8ef20d4bcc5f:parallel", 4) == 4, "at most as planned");
    assert(t.legThreads("test:sparkles.tiny:test-root:ldc:8ef20d4bcc5f:parallel", 32) == 1, "at least one");
    assert(t.legThreads("test:sparkles.new:test-root:ldc:8ef20d4bcc5f:parallel", 32) == unmeasuredLegThreads);
    assert(t.legThreads("test:sparkles.new:test-root:ldc:8ef20d4bcc5f:parallel", 2) == 2);
    assert(t.legThreads("test:sparkles.wired:test-root:ldc:8ef20d4bcc5f:serial", 1) == 1, "a serial leg stays serial");
    assert(t.merge(["test:sparkles.tiny:test-root:ldc:parallel": Timing(200.msecs, 100.msecs)]));
    assert(!t.merge(["test:sparkles.tiny:test-root:ldc:parallel": Timing(200.msecs, 100.msecs)]), "unchanged");
    assert(Timings.parse(t.text).times == t.times);
}

/// The timings of `stats`' actions that ran and succeeded, by identity.
Timing[string] timingsOf(const ref RunStats stats) @safe pure
{
    Timing[string] measured;
    foreach (id, wall; stats.wallTimes)
        if (stats.succeeded.get(id, false))
            measured[memoryIdentity(id)] = Timing(wall, stats.cpuTimes.get(id, Duration.zero));
    return measured;
}

/**
Sets each node's predicted duration from `timings` (TDM8), and gives each
parallel test leg the threads `Timings.legThreads` says, as its weight and
as the value of its `-t` (CIC11), so the two agree.
*/
void predictTimes(TaskNode[] nodes, const ref Timings timings) @safe
{
    import std.algorithm.searching : startsWith;
    import std.sumtype : match;
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;

    foreach (ref n; nodes)
    {
        n.resources.predictedDuration = timings.predictDuration(n.id.text);
        if (!n.id.text.startsWith("test:"))
            continue;
        const planned = n.resources.jobsWeight;
        const threads = timings.legThreads(n.id.text, planned);
        if (threads == planned)
            continue;
        auto action = n.action;
        bool bound;
        action.match!(
            (ref ProcessAction pa) { bound = rebindThreads(pa.argv, planned, threads); },
            (ref InProcessAction ia) { bound = rebindThreads(ia.arguments, planned, threads); },
            (ref _) {});
        if (!bound)
            continue; // its `-t` is not the planned one: leave the leg as planned
        (() @trusted { n.action = action; })();
        n.resources.jobsWeight = threads;
    }
}

// Replaces the value of the last `-t <planned>` in `args` with `threads`;
// whether there was one.
private bool rebindThreads(ref string[] args, uint planned, uint threads) @safe pure
{
    const want = planned.to!string;
    foreach_reverse (i; 0 .. args.length)
        if (i + 1 < args.length && args[i] == "-t" && args[i + 1] == want)
        {
            args = args.dup;
            args[i + 1] = threads.to!string;
            return true;
        }
    return false;
}

///
@("run_resources.predictTimes")
@system unittest
{
    import sparkles.build_primitives.task.action : InProcessAction, ProcessAction, TaskAction;
    import sparkles.build_primitives.task.model : ResourceClaim, taskId;
    import std.sumtype : match;

    auto t = Timings.parse("10000 30000 test:sparkles.wired:test-root:ldc:parallel\n");
    TaskNode leg, child, other;
    leg.id = taskId("test", "sparkles.wired", "test-root", "ldc", "8ef20d4bcc5f", "parallel").value;
    leg.resources = ResourceClaim(jobsWeight: 32);
    leg.action = TaskAction(InProcessAction("test:leg", ["cwd=/r", "--", "/r/t", "-t", "32"]));
    child = leg;
    child.action = TaskAction(ProcessAction(argv: ["/r/t", "-t", "32"]));
    other.id = taskId("compile", "sparkles.base", "library", "ldc", "0a7009e2bb3a").value;
    auto nodes = [leg, child, other];
    predictTimes(nodes, t);
    assert(nodes[0].resources.jobsWeight == 6 && nodes[1].resources.jobsWeight == 6);
    nodes[0].action.match!((ref const InProcessAction a) { assert(a.arguments[$ - 1] == "6"); }, (ref const _) { assert(false); });
    nodes[1].action.match!((ref const ProcessAction a) { assert(a.argv == ["/r/t", "-t", "6"]); }, (ref const _) { assert(false); });
    assert(nodes[0].resources.predictedDuration == 10.seconds);
    assert(nodes[2].resources.predictedDuration == 3.seconds, "a compile's typical time");
    // The original's argument vector is untouched.
    leg.action.match!((ref const InProcessAction a) { assert(a.arguments[$ - 1] == "32"); }, (ref const _) {});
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
    private MonoTime lastAsked, lastEvicted;
    private bool asked, evictedOnce;
    private AdmissionGate last;
    private shared bool evicting;
    private Thread evictor;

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
    The gate (TDM19): asked at most every 200 ms. Under a reserve on the
    store's file system it starts evicting the store down to what fits, on a
    thread of its own, at most every 30 seconds, and holds meanwhile.
    */
    AdmissionGate gate() @safe
    {
        import std.file : readText;

        const now = MonoTime.currTime;
        if (asked && now - lastAsked < 200.msecs)
            return last;
        asked = true;
        lastAsked = now;
        auto ds = disks();
        foreach (ref d; ds)
            if (d.hasStore && d.free < diskReserve(d.size) && !atomicLoad(evicting)
                && (!evictedOnce || now - lastEvicted > 30.seconds))
            {
                evictedOnce = true;
                lastEvicted = now;
                startEviction(evictionDeficit(d.free, diskReserve(d.size)));
                break;
            }
        double pressure = 0;
        foreach (file; pressureFiles)
        {
            try
            {
                pressure = pressureOf((() @trusted => readText(file))());
                break;
            }
            catch (Exception)
                continue;
        }
        last = decideGate(ds, pressure);
        return last;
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

/// The memory limit a run's budget starts from, and where it was read.
struct MemoryLimit
{
    ulong bytes;   /// 0 when none could be read
    /// The bounding cgroup whose `memory.max` it is; empty for the memory
    /// available at the start.
    string cgroup;
}

/**
The memory limit the run's budget starts from (CIC23): the `memory.max` of the
cgroup `limitCgroup` that bounds the run, else the memory available now.
*/
MemoryLimit memoryLimitOf(string limitCgroup) @safe
{
    import std.file : readText;
    import sparkles.base.hw_caps : hwAvailableMemoryBytes;

    if (limitCgroup.length)
        try
        {
            if (const limit = limitOf((() @trusted => readText("/sys/fs/cgroup" ~ limitCgroup ~ "/memory.max"))()))
                return MemoryLimit(limit, limitCgroup);
        }
        catch (Exception)
        {
        }
    return MemoryLimit((() @trusted => hwAvailableMemoryBytes())());
}

/// The log line of a run's memory budget `budget`, from `limit`.
string budgetText(ulong budget, MemoryLimit limit) @safe pure
    => !limit.bytes ? "memory budget: none, the available memory unknown"
    : limit.cgroup.length ? "memory budget: " ~ sizeText(budget) ~ ", from the memory.max of " ~ limit.cgroup
        ~ ", " ~ sizeText(limit.bytes)
    : "memory budget: " ~ sizeText(budget) ~ ", from the memory available at the start, " ~ sizeText(limit.bytes);

/// The budget names where it came from: a cgroup's limit, the memory
/// available, or nothing; never "unknown total memory" for a run that has one.
@("run_resources.budgetText")
@safe pure unittest
{
    assert(budgetText(17 * gib, MemoryLimit(20 * gib, "/user.slice/sparkles-ci-1-2.scope"))
        == "memory budget: 17.0 GiB, from the memory.max of /user.slice/sparkles-ci-1-2.scope, 20.0 GiB");
    assert(budgetText(5 * gib, MemoryLimit(7 * gib))
        == "memory budget: 5.0 GiB, from the memory available at the start, 7.0 GiB");
    assert(budgetText(0, MemoryLimit(0)) == "memory budget: none, the available memory unknown");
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

/// The timings file's format: what a line holds, and the task identities it
/// is keyed by. It names the file, as the peaks file's format does.
enum uint timingsFormat = 1;

/// The timings file beneath the cache directory: `timings-v<format>`.
string timingsPath(string cacheDir) @safe pure => text(cacheDir, "/timings-v", timingsFormat);

/// Reads the recorded timings; none when the file is missing or unreadable.
Timings loadTimings(string cacheDir) @safe
{
    import std.file : readText;

    try
        return Timings.parse((() @trusted => readText(timingsPath(cacheDir)))());
    catch (Exception)
        return Timings.init;
}

/// The peaks file's format: what a line holds, and the task identities it
/// is keyed by. It names the file, so revisions with another format keep
/// their own beside this one's and never misread it.
enum uint peaksFormat = 1;

/// The peaks file beneath the cache directory: `memory/peaks-v<format>`.
string peaksPath(string cacheDir) @safe pure => text(cacheDir, "/memory/peaks-v", peaksFormat);

@("run_resources.peaksPath.versioned")
@safe pure unittest
{
    assert(peaksPath("/c") == text("/c/memory/peaks-v", peaksFormat));
    assert(timingsPath("/c") == text("/c/timings-v", timingsFormat));
}

/// Reads the recorded peaks; none when the file is missing or unreadable.
MemoryPeaks loadPeaks(string cacheDir) @safe
{
    import std.file : readText;

    try
        return MemoryPeaks.parse((() @trusted => readText(peaksPath(cacheDir)))());
    catch (Exception)
        return MemoryPeaks.init;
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
    rewriteLocked(peaksPath(cacheDir), (string current) {
        auto peaks = MemoryPeaks.parse(current);
        bool changed;
        foreach (ref st; stats)
            changed |= peaks.merge(st.memoryPeaks);
        return changed ? peaks.text : null;
    });
}

/**
Records a run's timings (CIC11, CIC23) as `savePeaks` records peaks, under a
lock on `timings.lock`: each action that succeeded replaces its identity's
record.
*/
void saveTimings(string cacheDir, const RunStats[] stats) @safe
{
    Timing[string] measured;
    foreach (ref st; stats)
        foreach (k, v; timingsOf(st))
            measured[k] = v;
    if (!measured.length)
        return;
    rewriteLocked(timingsPath(cacheDir), (string current) {
        auto timings = Timings.parse(current);
        return timings.merge(measured) ? timings.text : null;
    });
}

// Replaces the file at `path` with what `update` makes of its text (empty
// when it is missing), under an exclusive lock on `<path>.lock`, through a
// temporary file of its own renamed over it; `update` returning null writes
// nothing. A failure to lock or write loses the record, never the run.
private void rewriteLocked(string path, scope string delegate(string) @safe update) @safe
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
        current = (() @trusted => readText(path))();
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

/// Sets each node's prediction from `peaks` (CIC23).
void predict(TaskNode[] nodes, const ref MemoryPeaks peaks) @safe
{
    foreach (ref n; nodes)
    {
        n.resources.memoryBytes = peaks.predict(n.id.text);
        const known = memoryIdentity(n.id.text) in peaks.peaks;
        n.resources.memoryMeasured = known && known.bytes;
    }
}

/**
The resources of a run watched by `watch` (CIC23): its budget from the cgroup
that bounds it (`limitCgroup`, or the memory available), a gate over `watch`,
and, when its actions are accounted, limits at twice each prediction, never
above the budget. `budgetLine` says the budget and where it came from.
*/
RunResources resourcesFor(RunWatch watch, string limitCgroup, bool accounted, out string budgetLine) @safe
{
    RunResources r;
    const limit = memoryLimitOf(limitCgroup);
    r.memoryBudget = memoryBudget(limit.bytes, residentBytes());
    budgetLine = budgetText(r.memoryBudget, limit);
    r.gate = &watch.gate;
    r.memoryLimitFactor = accounted ? 2 : 0;
    r.memoryLimitCeiling = r.memoryBudget;
    return r;
}
