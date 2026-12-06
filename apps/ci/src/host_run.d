/**
`ci host-run`: a heavy command that is not `ci`'s own (a `nix build`, a `dub
test`, a code-review agent) run in the slice every agent on a host shares,
once the slice has room for what it asks (CIC23).

The slice, `sparkles-agents.slice`, has a `MemoryMax` its owner sets once for
the user's session (`systemctl --user set-property`). Each command waits, its
turn kept in a queue file under `$XDG_RUNTIME_DIR` that every waiter rewrites
under `flock`, until it is first in line and the slice's headroom covers its
request: the slice's limit less its charge, crediting the inactive page cache
and the reclaimable slab as `run_resources.cgroupAvailable` does, at most the
host's `MemAvailable`, less what the commands started before it have asked
for but not yet taken. Then it runs in a transient scope in the slice with its
request as its `MemoryMax` and no swap, and its request stays reserved until
the scope's charge reaches it or a grace period ends, so a burst of starts
cannot all count the same headroom.

The decisions are pure functions of the queue's text and the counters read;
the reads, the lock and the child are thin.
*/
module host_run;

import std.conv : text, to;

import run_resources : CgroupMemory, ChainRoom, gib, mib, sizeText;
import sparkles.test_runner.attributes : serial;

/// The slice every agent's heavy command runs in.
enum agentsSlice = "sparkles-agents.slice";

/// The properties the owner sets on the slice once, as `systemctl --user
/// set-property` takes them; what a slice without a limit is told to run.
enum sliceProperties = "MemoryMax=18G MemoryHigh=17G MemorySwapMax=0";

/**
The cgroup path of the slice `name` beneath its manager's cgroup, as systemd
nests slices by the dashes in their names: `a-b.slice` is
`a.slice/a-b.slice`, `-.slice` the manager's own. Null when `name` is no
slice's.
*/
string sliceCgroupPath(string name) @safe pure
{
    import std.algorithm.searching : endsWith;
    import std.string : split;

    if (!name.endsWith(".slice") || name.length == ".slice".length)
        return null;
    const stem = name[0 .. $ - ".slice".length];
    if (stem == "-")
        return "";
    string path, prefix;
    foreach (part; stem.split("-"))
    {
        if (!part.length)
            return null;
        prefix = prefix.length ? prefix ~ "-" ~ part : part;
        path ~= (path.length ? "/" : "") ~ prefix ~ ".slice";
    }
    return path;
}

///
@("host_run.sliceCgroupPath")
@safe pure unittest
{
    assert(sliceCgroupPath("sparkles-agents.slice") == "sparkles.slice/sparkles-agents.slice");
    assert(sliceCgroupPath("app.slice") == "app.slice");
    assert(sliceCgroupPath("a-b-c.slice") == "a.slice/a-b.slice/a-b-c.slice");
    assert(sliceCgroupPath("-.slice") == "");
    assert(sliceCgroupPath("x.scope") is null && sliceCgroupPath("a--b.slice") is null);
}

/// The user manager's cgroup in the cgroup path `cgroup`: up to and including
/// its `user@<uid>.service`; null when `cgroup` is not beneath one.
string userManagerOf(string cgroup) @safe pure
{
    import std.algorithm.searching : endsWith, startsWith;
    import std.string : split;

    string path;
    foreach (part; cgroup.split("/"))
    {
        if (!part.length)
            continue;
        path ~= "/" ~ part;
        if (part.startsWith("user@") && part.endsWith(".service"))
            return path;
    }
    return null;
}

///
@("host_run.userManagerOf")
@safe pure unittest
{
    assert(userManagerOf("/user.slice/user-1000.slice/user@1000.service/app.slice/a.scope")
        == "/user.slice/user-1000.slice/user@1000.service");
    assert(userManagerOf("/system.slice/sshd.service") is null);
}

/// One command in the queue: waiting for its turn and room, or started and
/// holding its reservation.
struct QueueEntry
{
    ulong ticket;     /// its place in line: the order it joined
    int pid;          /// the `ci host-run` that waits for it, or watches it
    ulong pidStart;   /// that process's start time, `/proc/<pid>/stat` field 22, against a reused pid
    bool started;     /// it runs, in `unit`
    ulong bytes;      /// its request: its scope's `MemoryMax`
    long startedMs;   /// when it started, Unix milliseconds; 0 while waiting
    string unit;      /// its scope's unit name, `.scope` left out
    string name;      /// what the status lines call it
}

/**
Parses the queue file's text: one entry per line, `<ticket> <pid> <pid start>
<wait|run> <bytes> <started ms> <unit> <name>`. A line that is not one is
skipped: a queue a crash left half-written loses that entry, never the rest.
*/
QueueEntry[] parseQueue(string text) @safe pure
{
    import std.string : lineSplitter, split;

    QueueEntry[] q;
    foreach (line; text.lineSplitter)
    {
        const f = line.split;
        if (f.length != 8 || f[3] != "wait" && f[3] != "run")
            continue;
        try
            q ~= QueueEntry(f[0].to!ulong, f[1].to!int, f[2].to!ulong, f[3] == "run", f[4].to!ulong,
                f[5].to!long, f[6], f[7]);
        catch (Exception)
            continue;
    }
    return q;
}

/// The text `parseQueue` reads.
string queueText(const QueueEntry[] q) @safe pure
{
    string s;
    foreach (ref e; q)
        s ~= text(e.ticket, " ", e.pid, " ", e.pidStart, " ", e.started ? "run" : "wait", " ", e.bytes, " ",
            e.startedMs, " ", e.unit, " ", e.name, "\n");
    return s;
}

///
@("host_run.parseQueue")
@safe pure unittest
{
    const q = [QueueEntry(3, 42, 9, false, 6 * gib, 0, "host-run-dub-42", "dub"),
        QueueEntry(1, 7, 8, true, gib, 1000, "host-run-nix-7", "nix")];
    assert(parseQueue(queueText(q)) == q);
    assert(parseQueue("1 2 3 wait 4 0 u n\nhalf a line\n5 x 3 run 4 0 u n\n").length == 1, "a broken line is skipped");
}

/// A name a unit and a queue line can carry: letters, digits, `_` and `-`,
/// anything else a `-`, at most 32 characters; `cmd` when nothing is left.
string unitSafe(string name) @safe pure
{
    char[] s;
    foreach (char c; name)
        s ~= c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' ? c : '-';
    if (s.length > 32)
        s = s[0 .. 32];
    return s.length ? s.idup : "cmd";
}

///
@("host_run.unitSafe")
@safe pure unittest
{
    assert(unitSafe("dub test :wired") == "dub-test--wired");
    assert(unitSafe("") == "cmd");
    assert(unitSafe("x".replicateText(40)).length == 32);
}

version (unittest) private string replicateText(string s, size_t n) @safe pure
{
    string r;
    foreach (_; 0 .. n)
        r ~= s;
    return r;
}

/**
What a started command still holds back of the slice (its reservation): its
request less what its scope already charges (`scopeCurrent`), until the
charge reaches the request or `graceMs` pass since it started; nothing for a
waiting one. The slice's charge counts what the scope holds, so only what it
has not taken yet is reserved.
*/
ulong reservationOf(const ref QueueEntry e, long nowMs, ulong scopeCurrent, long graceMs) @safe pure nothrow @nogc
{
    if (!e.started || nowMs - e.startedMs >= graceMs || scopeCurrent >= e.bytes)
        return 0;
    return e.bytes - scopeCurrent;
}

///
@("host_run.reservationOf")
@safe pure nothrow @nogc unittest
{
    const e = QueueEntry(1, 1, 1, true, 6 * gib, 1000, "u", "n");
    assert(reservationOf(e, 2000, 0, 30_000) == 6 * gib, "just started: all of it");
    assert(reservationOf(e, 2000, 2 * gib, 30_000) == 4 * gib, "what its scope has not taken yet");
    assert(reservationOf(e, 2000, 7 * gib, 30_000) == 0, "its charge reflects it");
    assert(reservationOf(e, 31_000, 0, 30_000) == 0, "the grace period over");
    const waiting = QueueEntry(2, 2, 2, false, 6 * gib);
    assert(reservationOf(waiting, 2000, 0, 30_000) == 0);
}

/// What a waiter decides on one look at the queue and the slice.
struct Turn
{
    bool start;      /// it is first in line and the room covers its request
    size_t ahead;    /// the waiters before it
    ulong room;      /// the slice's headroom less the reservations
    ulong reserved;  /// the started commands' reservations
}

/**
Whether the waiter holding `ticket` starts (CIC23): it is the first of the
waiters by ticket (first come, first served: a large request is not passed by
smaller ones), and what the slice leaves (`available`, from `chainRoom`, at
most the host's), less the started commands' `reservations`, covers `request`.
*/
Turn decideTurn(const QueueEntry[] queue, ulong ticket, ulong request, ulong available, const ulong[] reservations)
    @safe pure nothrow @nogc
{
    Turn t;
    foreach (ref e; queue)
        if (!e.started && e.ticket < ticket)
            ++t.ahead;
    foreach (r; reservations)
        t.reserved = t.reserved > ulong.max - r ? ulong.max : t.reserved + r;
    t.room = available > t.reserved ? available - t.reserved : 0;
    t.start = t.ahead == 0 && t.room >= request;
    return t;
}

///
@("host_run.decideTurn")
@safe pure nothrow unittest
{
    const q = [QueueEntry(1, 1, 1, true, 4 * gib, 1, "a", "a"), QueueEntry(2, 2, 2, false, 6 * gib),
        QueueEntry(3, 3, 3, false, gib)];
    const ulong[1] fourReserved = [4 * gib];
    // 12 GiB free in the slice, 4 still reserved by the one that started.
    auto t = decideTurn(q, 2, 6 * gib, 12 * gib, fourReserved[]);
    assert(t.start && t.ahead == 0 && t.room == 8 * gib && t.reserved == 4 * gib);
    // Two waiters cannot both start on the same headroom: the second is
    // behind the first, however small.
    assert(!decideTurn(q, 3, gib, 12 * gib, fourReserved[]).start && decideTurn(q, 3, gib, 12 * gib, fourReserved[]).ahead == 1);
    // The reservation keeps a burst from overbooking: 9 free, 4 reserved,
    // 5 left, under the 6 asked.
    assert(!decideTurn(q, 2, 6 * gib, 9 * gib, fourReserved[]).start);
    assert(decideTurn(q, 2, 6 * gib, 9 * gib, null).start, "once its charge reflects it");
}

/// The status line of a waiter, said every so often while it waits.
string waitingLine(string name, ulong request, Turn t, long waitedSeconds) @safe pure
    => text("host-run: ", name, " waits for ", sizeText(request), " in ", agentsSlice, ": ", sizeText(t.room),
        " free", t.reserved ? text(" (", sizeText(t.reserved), " reserved by commands just started)") : "",
        t.ahead ? text(", ", t.ahead, " ahead") : "", ", waited ", waitedSeconds, "s");

///
@("host_run.waitingLine")
@safe pure unittest
{
    assert(waitingLine("dub", 6 * gib, Turn(false, 1, 3 * gib, gib), 30)
        == "host-run: dub waits for 6.0GiB in sparkles-agents.slice: 3.0GiB free (1.0GiB reserved by commands "
        ~ "just started), 1 ahead, waited 30s");
    assert(waitingLine("nix", 512 * mib, Turn(false, 0, 0, 0), 0)
        == "host-run: nix waits for 512.0MiB in sparkles-agents.slice: 0B free, waited 0s");
}

/**
The `systemd-run` command line that runs `command` in a scope of the slice:
its request its `MemoryMax`, no swap, the unit named `unit`, the command's
arguments passed as they are. The scope is delegated, as the one `ci` makes
for itself is (`run_scope.enterScope`), so a `ci` the command starts, told
the scope's name (`scopeEnvironment`), adopts it and limits each of its
actions.
*/
string[] scopeCommand(string systemdRun, string unit, ulong request, const string[] command) @safe pure
    => [systemdRun, "--user", "--scope", "--quiet", "--collect", "--no-ask-password", "--expand-environment=no",
        "--slice=" ~ agentsSlice, "--unit=" ~ unit, "-p", "Delegate=yes", "-p", text("MemoryMax=", request), "-p",
        "MemorySwapMax=0", "--"] ~ command.dup;

/// The variables the command runs with: the scope's name, as a `ci` that
/// re-executed itself in its own scope is told it (`run_scope.scopeVariable`).
string[string] scopeEnvironment(string unit) @safe pure
{
    import run_scope : scopeVariable;

    return [scopeVariable: unit];
}

///
@("host_run.scopeCommand")
@safe pure unittest
{
    assert(scopeCommand("/bin/systemd-run", "host-run-dub-1", 6 * gib, ["dub", "test", "$X"])
        == ["/bin/systemd-run", "--user", "--scope", "--quiet", "--collect", "--no-ask-password",
            "--expand-environment=no", "--slice=sparkles-agents.slice", "--unit=host-run-dub-1", "-p", "Delegate=yes",
            "-p", "MemoryMax=6442450944", "-p", "MemorySwapMax=0", "--", "dub", "test", "$X"]);
    assert(scopeEnvironment("host-run-dub-1") == ["SPARKLES_CI_SCOPE": "host-run-dub-1"]);
}

/**
The slice a `ci` makes its own scope in (CIC23): the agents' slice, when its
cgroup exists beneath the user manager of the cgroup `own` in the hierarchy
mounted at `root`, so every agent's run shares its limit; else null, and
the user manager puts the scope where it puts any.
*/
string agentsSliceOf(string root, string own) @safe
{
    import std.file : exists, isDir;

    const manager = userManagerOf(own);
    if (!manager.length)
        return null;
    const dir = root ~ manager ~ "/" ~ sliceCgroupPath(agentsSlice);
    return (() @trusted => exists(dir) && isDir(dir))() ? agentsSlice : null;
}

/// The detection reads the hierarchy as it is: a slice directory present
/// beneath the user manager is used, an absent one, or no user manager, is not.
@("host_run.agentsSliceOf")
@system unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;

    const root = buildPath(tempDir, text("ci-agents-slice-", thisProcessID));
    scope (exit)
        rmdirRecurse(root);
    enum manager = "/user.slice/user-1000.slice/user@1000.service";
    enum own = manager ~ "/app.slice/app-ghostty-1.scope";
    mkdirRecurse(root ~ manager ~ "/app.slice/app-ghostty-1.scope");
    assert(agentsSliceOf(root, own) is null, "no slice: the manager's default");
    mkdirRecurse(root ~ manager ~ "/sparkles.slice/sparkles-agents.slice");
    assert(agentsSliceOf(root, own) == agentsSlice);
    assert(agentsSliceOf(root, "/system.slice/sshd.service") is null, "no user manager");
}

version (linux):

import core.time : Duration, MonoTime, msecs, seconds;

/// How a `ci host-run` runs.
struct HostRunOptions
{
    ulong request;               /// the memory asked for, its scope's `MemoryMax`
    string name;                 /// what the status lines call it
    Duration grace = 30.seconds; /// how long a started command's request stays reserved at most
    Duration statusEvery = 30.seconds; /// how often a waiter says why it waits
}

/**
Runs `command` in the agents' slice once the slice has room for
`o.request` and every waiter before it has started (see the module's
description); returns its exit status, or 125 when it could not be started.
*/
int hostRun(const string[] command, HostRunOptions o) @system
{
    import core.stdc.stdio : stderr;
    import core.sys.posix.signal : SIGHUP, SIGINT, SIGTERM, signal;
    import std.file : exists, mkdirRecurse, readText;
    import std.process : Config, environment, execute, spawnProcess, wait;
    import std.stdio : File;
    import run_resources : chainRoom, limitOf, readCgroupChain, roomOrHost;
    import sparkles.base.hw_caps : hwAvailableMemoryBytes;

    auto err = File.wrapFile(stderr);
    void say(string line) => err.writeln(line);

    const own = ownCgroup();
    const manager = userManagerOf(own);
    if (!manager.length)
    {
        say("host-run: not under a systemd user manager (cgroup " ~ own ~ "): nothing to share a slice with");
        return 125;
    }
    const slice = manager ~ "/" ~ sliceCgroupPath(agentsSlice);
    enum root = "/sys/fs/cgroup";
    if (!exists(root ~ slice))
        cast(void) execute(["systemctl", "--user", "start", agentsSlice]);
    if (!exists(root ~ slice ~ "/memory.max"))
    {
        say(text("host-run: no ", agentsSlice, " (", root ~ slice, "); set it up with: systemctl --user ",
            "set-property ", agentsSlice, " ", sliceProperties));
        return 125;
    }
    const sliceMax = (() { try return readText(root ~ slice ~ "/memory.max"); catch (Exception) return "max"; })();

    const limit = limitOf(sliceMax);
    if (!limit)
        say(text("host-run: ", agentsSlice, " has no MemoryMax, so nothing bounds what the agents share; set it ",
            "with: systemctl --user set-property ", agentsSlice, " ", sliceProperties));
    else if (o.request > limit)
    {
        say(text("host-run: ", sizeText(o.request), " is more than all of ", agentsSlice, ", ",
            sizeText(limit)));
        return 125;
    }
    const systemdRun = executableOnPath("systemd-run");
    if (!systemdRun.length)
    {
        say("host-run: no systemd-run on PATH");
        return 125;
    }

    const dir = environment.get("XDG_RUNTIME_DIR", "/tmp") ~ "/sparkles-host-run";
    mkdirRecurse(dir);
    auto queue = Queue(dir);
    const self = selfIdentity();
    const name = unitSafe(o.name.length ? o.name : baseNameOf(command[0]));
    const unit = text("host-run-", name, "-", self.pid);
    ulong ticket;
    queue.update((ref QueueEntry[] q) {
        foreach (ref e; q)
            if (e.ticket >= ticket)
                ticket = e.ticket + 1;
        q ~= QueueEntry(ticket, self.pid, self.start, false, o.request, 0, unit, name);
    });
    scope (exit)
        queue.update((ref QueueEntry[] q) {
            QueueEntry[] kept;
            foreach (e; q)
                if (e.ticket != ticket)
                    kept ~= e;
            q = kept;
        });

    const began = MonoTime.currTime;
    MonoTime lastSaid;
    bool saidOnce;
    for (;;)
    {
        Turn turn;
        queue.update((ref QueueEntry[] q) {
            const now = nowMs();
            ulong[] reservations;
            foreach (ref e; q)
                if (e.started)
                    reservations ~= reservationOf(e, now, scopeCurrent(root ~ slice ~ "/" ~ e.unit ~ ".scope"),
                        o.grace.total!"msecs");
            const room = roomOrHost(chainRoom(sliceChain(root, slice)), hwAvailableMemoryBytes());
            turn = decideTurn(q, ticket, o.request, room, reservations);
            if (turn.start)
                foreach (ref e; q)
                    if (e.ticket == ticket)
                    {
                        e.started = true;
                        e.startedMs = now;
                    }
        });
        if (turn.start)
            break;
        const now = MonoTime.currTime;
        if (!saidOnce || now - lastSaid >= o.statusEvery)
        {
            say(waitingLine(name, o.request, turn, (now - began).total!"seconds"));
            lastSaid = now;
            saidOnce = true;
        }
        import core.thread : Thread;

        Thread.sleep(1.seconds);
    }
    if (saidOnce)
        say(text("host-run: ", name, " starts after ", (MonoTime.currTime - began).total!"seconds", "s"));

    auto child = spawnProcess(scopeCommand(systemdRun, unit, o.request, command), scopeEnvironment(unit), Config.none);
    childPid = child.processID;
    // The child shares the terminal: an interrupt reaches it directly. A
    // termination sent to this process alone is passed on.
    signal(SIGINT, &forward);
    signal(SIGTERM, &forward);
    signal(SIGHUP, &forward);
    const status = wait(child);
    return status < 0 ? 128 - status : status; // a signal, as a shell reports it
}


// The slice's chain as `chainRoom` reads it, the slice's `memory.high` taken
// as its limit where it is the lower: past it the kernel throttles every
// allocation in the slice, so a command waits rather than start into it.
private CgroupMemory[] sliceChain(string root, string slice) @system
{
    import std.file : readText;
    import run_resources : limitOf, readCgroupChain;

    auto chain = readCgroupChain(root, slice);
    try
    {
        const high = limitOf(readText(root ~ slice ~ "/memory.high"));
        if (chain.length && high && (!limitOf(chain[0].max) || high < limitOf(chain[0].max)))
            chain[0].max = text(high);
    }
    catch (Exception)
    {
    }
    return chain;
}
private __gshared int childPid;

private extern (C) void forward(int sig) nothrow @nogc @system
{
    import core.sys.posix.signal : SIGINT, kill;

    if (childPid > 0 && sig != SIGINT)
        kill(childPid, sig);
}

// The queue file and its lock, in `dir`.
private struct Queue
{
    string dir;

    // Rewrites the queue under an exclusive `flock` on its lock file: the
    // entries whose process is gone dropped first, then `change`.
    void update(scope void delegate(ref QueueEntry[]) change) @system
    {
        import core.sys.posix.fcntl : O_CLOEXEC, O_CREAT, O_RDWR, open;
        import core.sys.posix.unistd : close;
        import std.file : exists, readText, rename, write;
        import std.string : toStringz;

        const fd = open((dir ~ "/queue.lock").toStringz, O_RDWR | O_CREAT | O_CLOEXEC, 384 /* 0o600 */);
        if (fd < 0)
            throw new Exception("host-run: cannot open " ~ dir ~ "/queue.lock");
        scope (exit)
            close(fd); // releases the lock
        if (flock(fd, LOCK_EX) != 0)
            throw new Exception("host-run: cannot lock " ~ dir ~ "/queue.lock");
        const path = dir ~ "/queue";
        auto q = exists(path) ? parseQueue(readText(path)) : null;
        QueueEntry[] alive;
        foreach (e; q)
            if (processStart(e.pid) == e.pidStart)
                alive ~= e;
        change(alive);
        write(path ~ ".new", queueText(alive));
        rename(path ~ ".new", path);
    }
}

private enum LOCK_EX = 2;
private extern (C) int flock(int fd, int operation) nothrow @nogc @system;

// This process's pid and start time.
private struct Identity { int pid; ulong start; }

private Identity selfIdentity() @system
{
    import core.sys.posix.unistd : getpid;

    const pid = getpid();
    return Identity(pid, processStart(pid));
}

// The start time of the process `pid` (`/proc/<pid>/stat`, field 22); zero
// when it is gone.
private ulong processStart(int pid) @system
{
    import std.file : readText;

    try
        return startTimeOf(readText(text("/proc/", pid, "/stat")));
    catch (Exception)
        return 0;
}

/// Field 22 of a `/proc/<pid>/stat` text, the process's start time in clock
/// ticks: counted after the command's closing parenthesis, which a command
/// name may itself contain. Zero when it is not one.
ulong startTimeOf(string stat) @safe pure
{
    import std.string : lastIndexOf, split;

    const close = stat.lastIndexOf(')');
    if (close < 0)
        return 0;
    const fields = stat[close + 1 .. $].split; // field 3 on
    if (fields.length < 20)
        return 0;
    try
        return fields[19].to!ulong;
    catch (Exception)
        return 0;
}

///
@("host_run.startTimeOf")
@safe pure unittest
{
    assert(startTimeOf("42 (a b) c) S 1 42 42 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 10") == 987654);
    assert(startTimeOf("garbage") == 0);
}

// The scope's charge, `memory.current`; zero when it cannot be read (not
// made yet, or gone).
private ulong scopeCurrent(string dir) @system
{
    import std.file : readText;
    import std.string : strip;

    try
        return readText(dir ~ "/memory.current").strip.to!ulong;
    catch (Exception)
        return 0;
}

// This process's cgroup in the unified hierarchy; null when unknown.
private string ownCgroup() @system
{
    import std.file : readText;
    import run_resources : unifiedCgroupOf;

    try
        return unifiedCgroupOf(readText("/proc/self/cgroup"));
    catch (Exception)
        return null;
}

private long nowMs() @system
{
    import std.datetime.systime : Clock;

    return Clock.currStdTime / 10_000;
}

private string baseNameOf(string path) @safe pure
{
    import std.path : baseName;

    return path.baseName;
}

// The first executable `name` on `PATH`, or null.
private string executableOnPath(string name) @system
{
    import core.sys.posix.unistd : access, X_OK;
    import std.algorithm.iteration : splitter;
    import std.file : exists, isFile;
    import std.path : buildPath;
    import std.process : environment;
    import std.string : toStringz;

    foreach (d; environment.get("PATH", "").splitter(':'))
    {
        if (!d.length)
            continue;
        const path = buildPath(d, name);
        if (exists(path) && isFile(path) && access(path.toStringz, X_OK) == 0)
            return path;
    }
    return null;
}

/// CIC23: a `ci` started under `ci host-run`, behind a shell that stays in
/// the scope's root, sees the scope as its own: it adopts it, its actions
/// accounted, and limits each job, so a job past its limit is killed alone,
/// not the scope. Re-runs this test binary in a scope made as `hostRun`
/// makes it; skipped where no delegated memory controller is to be had.
@("host_run.aCiInItsScopeLimitsEachJob")
@serial
@system
unittest
{
    import std.algorithm.searching : canFind, endsWith;
    import std.file : thisExePath;
    import std.process : environment, execute;
    import sparkles.base.hw_caps : hwMemoryBytes;
    import sparkles.build_primitives.task.action : ProcessAction, StdinPolicy, TaskAction;
    import sparkles.build_primitives.task.executor : ExecutorOptions, runGraph;
    import sparkles.build_primitives.task.graph : TaskGraphBuilder;
    import sparkles.build_primitives.task.model : FailureReason, Failed, kindOf, OutcomeKind, PresentationKey,
        ResourceClaim, TaskKind, TaskNode, taskId;
    import sparkles.build_primitives.task.process : EventChannel, MonotonicClock, ProcessDriver,
        ProcessDriverOptions;
    import sparkles.event_horizon.loop : LoopConfig;
    import sparkles.event_horizon.sched : Sched, SchedOptions;
    import sparkles.event_horizon.scope_ : withScope;
    import sparkles.test_runner.skip : skipTest;
    import std.sumtype : match;
    import run_scope : actionsAccounted, adoptScope, enterScope, limitingCgroup, MemoryLimits, scopeVariable;

    enum name = "host_run.aCiInItsScopeLimitsEachJob";
    enum marker = "SPARKLES_HOST_RUN_TEST_SCOPED";
    enum ulong scopeSize = gib;
    if (environment.get(marker, "") != "1")
    {
        const systemdRun = executableOnPath("systemd-run");
        if (!systemdRun.length)
            return skipTest("no systemd-run here");
        const unit = text("host-run-test-", selfIdentity().pid);
        // A shell stays in the scope's root, as `direnv` or `dub` would.
        auto env = scopeEnvironment(unit);
        env[marker] = "1";
        typeof(execute([""])) child;
        try
            child = execute(scopeCommand(systemdRun, unit, scopeSize, ["sh", "-c", `"$0" "$@"; exit $?`, thisExePath,
                "--no-runner", "-i", name]), env);
        catch (Exception e)
            return skipTest("systemd-run failed to start: " ~ e.msg);
        if (child.output.canFind("Failed to start transient scope") || child.output.canFind("Failed to connect"))
            return skipTest("systemd-run --user cannot make a delegated scope here: " ~ child.output);
        if (child.output.canFind("⊘ " ~ name))
            return skipTest("no delegated memory controller here: " ~ child.output);
        assert(child.status == 0, child.output);
        assert(child.output.canFind("✓ " ~ name), child.output);
        return;
    }
    // The scope `host-run` named is this process's own: no other is made.
    const unit = environment.get(scopeVariable, "");
    bool unresolved;
    assert(enterScope(["ci", "test"], MemoryLimits(scopeSize), unresolved) is null && !unresolved,
        "the host-run scope is ci's own");
    const how = adoptScope();
    if (!actionsAccounted)
        return skipTest("no delegated memory controller here: " ~ how);
    assert(how.canFind("contained by " ~ unit) && how.canFind("MemoryMax 1.0GiB") && how.canFind("each action accounted"),
        how);
    assert(limitingCgroup().endsWith("/" ~ unit ~ ".scope"), limitingCgroup());

    // A job measured at 32 MiB runs under twice that; it grows to 256 MiB and
    // is killed at its own limit, and the one beside it runs.
    TaskNode job(string id, string script) => TaskNode(taskId(id).value, TaskKind.test, id, PresentationKey(0, id),
        ResourceClaim(1), TaskAction(ProcessAction(["sh", "-c", script], null, null, StdinPolicy.empty)));
    auto big = job("big", "x=$(head -c 268435456 /dev/zero | tr '\\0' a); echo ${#x}");
    auto small = job("small", "echo fits");
    foreach (n; [&big, &small])
    {
        n.resources.memoryBytes = 32UL << 20;
        n.resources.memoryMeasured = true;
    }
    TaskGraphBuilder b;
    b.add(big);
    b.add(small);
    auto graph = b.build().value;
    Sched s;
    if (Sched.create(s, SchedOptions(), LoopConfig()).hasError)
        return skipTest("no Event Horizon backend");
    auto driver = ProcessDriver(ProcessDriverOptions(memoryLimitFactor: 2, memoryLimitFloor: 0,
        memoryLimitCeiling: scopeSize / 2), graph.nodes.length);
    MonotonicClock clock;
    EventChannel sink;
    typeof(runGraph(s, clock, graph, driver, sink, ExecutorOptions.init)) result;
    auto r = s.run(() {
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                while (!sink.take(s).hasError)
                {
                }
            });
            result = runGraph(s, clock, graph, driver, sink, ExecutorOptions(capacity: 2));
            sink.close();
        })(s);
    });
    assert(!r.hasError);
    import sparkles.build_primitives.task.model : TaskIndex;

    foreach (i; 0 .. graph.nodes.length)
    {
        const id = graph.nodes[i].id.text;
        const o = result.outcomes[i];
        if (id == "big")
        {
            assert(driver.record(TaskIndex(cast(uint) i)).memoryLimit == 64UL << 20, "twice its prediction");
            assert(o.match!((Failed f) => f.reason == FailureReason.memoryLimit, _ => false), text(o));
        }
        else
            assert(kindOf(o) == OutcomeKind.succeeded, text(o));
    }
}
