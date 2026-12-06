/**
A heavy `ci` command's containment (task-DAG PLAN M7, item 1): on Linux
under systemd, `ci` enters a transient user scope whose memory controller is
delegated to it, with `MemoryMax` set: it asks the user manager over the
session bus to make the scope with its own process in it, or, where that is
refused, re-executes itself through `systemd-run`. Then it moves itself
into a leaf of the scope so each action's cgroup is accounted (Event Horizon
§13.7). At `MemoryMax` its OOM killer chooses only among the run's processes,
never the desktop that started it. There is no `MemoryHigh`: a run past it is
throttled on every allocation and crawls instead of failing, and a prediction
too low must end in a kill the next run learns from, not in a stall.

Without systemd's user manager, or with `--memory-max=none`, the command runs
unconfined and says so. A `ci` already in a memory-limited scope (one it made,
which `$SPARKLES_CI_SCOPE` names to its children, or one its caller made)
enters no other.
*/
module run_scope;

import std.conv : to;
import std.string : endsWith;

import sparkles.base.expected : Expected, err, ok;

/// The variable a contained `ci` runs with: the scope's unit name, then,
/// once that `ci` adopted it, the name with `adoptedSuffix`, so a nested
/// `ci` neither enters a scope nor adopts one.
enum scopeVariable = "SPARKLES_CI_SCOPE";

/// ditto
enum adoptedSuffix = "+adopted";

/// The scope's memory limits, in bytes; `none` runs unconfined.
struct MemoryLimits
{
    ulong max;  /// `MemoryMax`: the OOM killer acts, inside the scope, at it
    bool none;  ///
    /// With `none`: a relative limit, which total memory unknown leaves
    /// without a value, rather than `--memory-max=none`.
    bool totalUnknown;
}

/// Why a run with `limits.none` makes no scope, for its log line.
string noScopeReason(MemoryLimits limits) @safe pure nothrow @nogc
    => limits.totalUnknown ? "no scope: total memory unknown" : "no scope: --memory-max=none";

/// `--memory-max=none` and a relative limit without a total say apart why
/// the run makes no scope; neither means the run has no memory budget.
@("run_scope.noScopeReason")
@safe pure unittest
{
    assert(noScopeReason(memoryLimits("none", 1UL << 34).value) == "no scope: --memory-max=none");
    assert(noScopeReason(memoryLimits("", 0).value) == "no scope: total memory unknown");
    assert(noScopeReason(memoryLimits("50%", 0).value) == "no scope: total memory unknown");
}

/// The smallest `MemoryMax` a run gets: `ci` itself needs about 2 GiB.
enum ulong memoryFloor = 256UL << 20;

/**
`--memory-max`'s value: empty for the default (`MemoryMax` at 85 % of total
memory); `none`; a byte count with an optional `K`, `M`, `G` or `T` suffix
(powers of 1024); or a percentage of total memory. A relative limit with
total memory unknown (`total` 0) runs unconfined.
*/
Expected!(MemoryLimits, string) memoryLimits(string spec, ulong total) @safe pure
{
    import core.checkedint : mulu;

    if (spec == "none")
        return ok(MemoryLimits(none: true));
    const relative = !spec.length || spec.endsWith("%");
    if (relative && total == 0)
        return ok(MemoryLimits(none: true, totalUnknown: true));
    ulong max;
    if (!spec.length)
        max = total / 100 * 85;
    else
    {
        try
        {
            if (spec.endsWith("%"))
            {
                const percent = spec[0 .. $ - 1].to!ulong;
                if (percent == 0 || percent > 100)
                    return err!MemoryLimits("--memory-max: a percentage is 1% to 100%");
                max = total / 100 * percent;
            }
            else
            {
                ulong unit = 1;
                string digits = spec;
                switch (spec[$ - 1])
                {
                case 'K', 'k': unit = 1UL << 10; break;
                case 'M', 'm': unit = 1UL << 20; break;
                case 'G', 'g': unit = 1UL << 30; break;
                case 'T', 't': unit = 1UL << 40; break;
                default: break;
                }
                if (unit != 1)
                    digits = spec[0 .. $ - 1];
                bool overflow;
                max = mulu(digits.to!ulong, unit, overflow);
                if (overflow)
                    return err!MemoryLimits("--memory-max is too large: " ~ spec);
            }
        }
        catch (Exception)
            return err!MemoryLimits("--memory-max takes none, a byte count (K, M, G or T suffix) or a percentage: "
                ~ spec);
    }
    if (max < memoryFloor)
        return err!MemoryLimits("--memory-max: at least 256M");
    return ok(MemoryLimits(max));
}

///
@("run_scope.memoryLimits")
@safe pure unittest
{
    enum gib = 1UL << 30;
    assert(memoryLimits("", 100 * gib).value == MemoryLimits(85 * gib));
    assert(memoryLimits("none", 100 * gib).value.none);
    assert(memoryLimits("20G", 100 * gib).value == MemoryLimits(20 * gib));
    assert(memoryLimits("50%", 100 * gib).value.max == 50 * gib);
    assert(memoryLimits("512M", gib).value.max == 512UL << 20);
    assert(memoryLimits("2048", gib).hasError, "below 256M");
    assert(memoryLimits("lots", gib).hasError);
    assert(memoryLimits("0%", gib).hasError);
    assert(memoryLimits("", 0).value.none, "total memory unknown: unconfined, never a 0-byte limit");
    assert(memoryLimits("50%", 0).value.none);
    assert(memoryLimits("", 200UL << 20).hasError, "the default under the floor is refused");
    assert(memoryLimits("16777216T", gib).hasError, "the suffix's product overflows");
}

/// What `$SPARKLES_CI_SCOPE` says this `ci` is to do: enter a scope, adopt
/// the one it was re-executed in, or neither (an ancestor `ci` adopted it).
enum ScopeState
{
    outside,  ///
    entered,  /// re-executed in the scope, not yet adopted
    adopted,  /// an ancestor `ci` adopted it
}

/// ditto
ScopeState scopeState(string value) @safe pure nothrow @nogc
    => !value.length ? ScopeState.outside : value.endsWith(adoptedSuffix) ? ScopeState.adopted : ScopeState.entered;

///
@("run_scope.scopeState")
@safe pure nothrow @nogc unittest
{
    assert(scopeState(null) == ScopeState.outside);
    assert(scopeState("") == ScopeState.outside, "an empty value is no scope");
    assert(scopeState("sparkles-ci-42-1a2b") == ScopeState.entered);
    assert(scopeState("sparkles-ci-42-1a2b+adopted") == ScopeState.adopted);
}

/// Where a process in the cgroup `own` stands to the scope `unit` names
/// (`.scope` left out).
enum ScopeRelation
{
    own,       /// it is in the scope itself
    beneath,   /// in a cgroup beneath it: another `ci` adopted it first
    elsewhere, /// outside it: a stale name
}

/// ditto
ScopeRelation scopeRelation(string own, string unit) @safe pure nothrow @nogc
{
    if (!unit.length || !own.length)
        return ScopeRelation.elsewhere;
    // `/<unit>.scope` as the last component, or followed by a `/`.
    foreach (i; 0 .. own.length)
        if (own[i] == '/' && own.length >= i + 1 + unit.length + ".scope".length
            && own[i + 1 .. i + 1 + unit.length] == unit
            && own[i + 1 + unit.length .. i + 1 + unit.length + ".scope".length] == ".scope")
        {
            const end = i + 1 + unit.length + ".scope".length;
            if (end == own.length)
                return ScopeRelation.own;
            if (own[end] == '/')
                return ScopeRelation.beneath;
        }
    return ScopeRelation.elsewhere;
}

///
@("run_scope.scopeRelation")
@safe pure nothrow @nogc unittest
{
    enum s = "/user.slice/u@1.service/sparkles.slice/sparkles-agents.slice/host-run-dub-42.scope";
    assert(scopeRelation(s, "host-run-dub-42") == ScopeRelation.own, "host-run's scope, ci at its root");
    assert(scopeRelation(s ~ "/supervisor", "host-run-dub-42") == ScopeRelation.beneath, "adopted by another ci");
    assert(scopeRelation(s, "host-run-dub-4") == ScopeRelation.elsewhere, "a prefix is no match");
    assert(scopeRelation("/user.slice/app.slice/other.scope", "host-run-dub-42") == ScopeRelation.elsewhere);
    assert(scopeRelation(s, "") == ScopeRelation.elsewhere && scopeRelation("", "x") == ScopeRelation.elsewhere);
}

/// A cgroup's `memory.max` as every size `ci` shows is written (`writeBytes`:
/// `51.5GiB`); what is not a byte count, as it is.
string limitText(string memoryMax) @safe pure
{
    import std.conv : to;
    import sparkles.base.text.writers : formatted, writeBytes;

    try
        return formatted!writeBytes(memoryMax.to!ulong).toString;
    catch (Exception)
        return memoryMax;
}

///
@("run_scope.limitText")
@safe pure unittest
{
    assert(limitText("55253995520") == "51.5GiB");
    assert(limitText("536870912") == "512.0MiB");
    assert(limitText("max") == "max");
}

version (linux):

import core.time : Duration, MonoTime, msecs;

import sparkles.dbus.connection : Connection;

/**
Enters a transient systemd user scope with `limits`, when this `ci` is not in
a memory-limited one and the host can make one: asked for over the bus
($(LREF requestScope)), returning null once this process is in it; or, where
the bus refuses, through `systemd-run`, re-executing this `ci` in it, and then
it does not return. Returns why the command runs as it does: unconfined, or in
the caller's limited cgroup; null when the scope is its own, for
$(LREF adoptScope). A scope it makes goes into `slice` when one is named (the
agents' shared slice, `host_run.agentsSliceOf`), else where the user manager
puts it.

A scope `$SPARKLES_CI_SCOPE` names is this `ci`'s own only while this process
is in it: one `ci host-run` made for it (CIC23) as `ci` makes its own, or the
one this `ci` re-executed itself in. Beneath it (another `ci` there adopted
it first) the run is that scope's, unaccounted; elsewhere, the variable is
stale and ignored.
*/
string enterScope(scope const string[] args, MemoryLimits limits, out bool unresolved, string slice = null) @system
{
    import core.sys.posix.unistd : execv, getpid;
    import std.conv : text;
    import std.file : thisExePath;
    import std.process : Config, environment, execute, ProcessException;
    import std.random : uniform;
    import std.string : toStringz;

    final switch (scopeState(environment.get(scopeVariable, "")))
    {
    case ScopeState.entered:
        const named = environment.get(scopeVariable, "");
        final switch (scopeRelation(cgroupOf(0), named))
        {
        case ScopeRelation.own:
            return null;
        case ScopeRelation.beneath:
            environment[scopeVariable] = named ~ adoptedSuffix;
            return "in the scope " ~ named ~ ", which another ci there adopted";
        case ScopeRelation.elsewhere:
            environment.remove(scopeVariable);
            break;
        }
        break;
    case ScopeState.adopted:
        return "in the scope " ~ environment.get(scopeVariable, "")[0 .. $ - adoptedSuffix.length]
            ~ " its parent ci made";
    case ScopeState.outside:
        break;
    }
    if (limits.none)
        return noScopeReason(limits);
    if (const limited = callerLimit())
        return "in the caller's cgroup " ~ limited ~ ", which already limits memory";
    const unit = text("sparkles-ci-", getpid(), "-", uniform!uint);
    // The user manager asked over its bus first: it makes the scope with this
    // process in it, which neither a probe nor a re-execution then costs.
    string why;
    final switch (requestScope(unit, limits.max, 0, unitDescription(args), why, slice))
    {
    case ScopeRequest.made:
        environment[scopeVariable] = unit;
        return null;
    case ScopeRequest.lost:
        // A move may come after actions started outside the scope: no run.
        unresolved = true;
        return "the user manager may yet move ci into its scope: " ~ why;
    case ScopeRequest.refused:
        break; // as systemd-run makes one, then
    }
    const systemdRun = onPath("systemd-run");
    if (!systemdRun.length)
        return "unconfined: no executable systemd-run on PATH";
    // --expand-environment=no: systemd-run otherwise expands `$VAR` in the
    // command it starts, which would change the arguments ci was given.
    string[] common = [systemdRun, "--user", "--scope", "--quiet", "--collect", "--no-ask-password",
        "--expand-environment=no", "-p", "Delegate=yes", "-p", text("MemoryMax=", limits.max)]
        ~ (slice.length ? ["--slice=" ~ slice] : null);
    // Probe with every option the real run takes, so a user manager that
    // refuses one of them (none, a container, a CI runner without a user
    // session, an older systemd) leaves the command running, unconfined.
    try
    {
        const probe = execute(common ~ ["--", "true"], null, Config.none, 4096);
        if (probe.status != 0)
            return "unconfined: systemd-run --user cannot make a delegated scope here";
    }
    catch (ProcessException e)
        return "unconfined: systemd-run failed to start: " ~ e.msg;
    string[] argv = common ~ ["--unit=" ~ unit, "--", thisExePath] ~ (args.length > 1 ? args[1 .. $] : null);
    environment[scopeVariable] = unit;
    const(char)*[] cargv;
    foreach (a; argv)
        cargv ~= a.toStringz;
    cargv ~= null;
    execv(cargv[0], cargv.ptr);
    environment.remove(scopeVariable);
    return "unconfined: could not execute systemd-run";
}

/// What asking the user manager for a scope over its bus came to.
enum ScopeRequest
{
    /// The manager reported the job done, and the process is in the scope
    /// with the memory limit asked for.
    made,
    /// The manager made no scope and will not: it was never reached, it
    /// refused the request, or its job failed with the process outside. Asking
    /// `systemd-run` instead is safe.
    refused,
    /// The manager may hold the request (no answer, an end not seen) or ended
    /// it with the process not in the scope as asked: a later move cannot be
    /// ruled out.
    lost,
}

/**
Asks the systemd user manager for the transient scope `unit` (`.scope`
appended) holding the process `pid`, 0 for the calling process, as
`systemd-run --user --scope --collect -p Delegate=yes -p MemoryMax=…` asks for
it ($(LREF scopeRequestBody)), and waits for the job to end. As `systemd-run`
does, it connects to the manager's own socket (`$XDG_RUNTIME_DIR/systemd/private`),
else to the session bus, where only the manager's own name's owner is heard.
The calling process is named by PID 0, which the manager resolves to the
connection's sender, so no PID crosses a namespace. `why` says what went wrong
when the scope was not made.
*/
ScopeRequest requestScope(string unit, ulong memoryMax, uint pid, string description, out string why,
    string slice = null) @system
{
    import core.time : msecs, seconds;
    import std.process : environment;

    // `holdsScope` reads the unified hierarchy's line; a host without one
    // is `systemd-run`'s.
    if (cgroupOf(pid).length == 0)
    {
        why = "no unified cgroup hierarchy";
        return ScopeRequest.refused;
    }
    Connection c;
    bool peer;
    const runtime = environment.get("XDG_RUNTIME_DIR");
    if (runtime.length)
    {
        const own = runtime ~ "/systemd/private";
        if (own.length < 108 && !Connection.open(c, own, 500.msecs, peer: true).hasError)
            peer = true;
    }
    if (!peer)
    {
        const opened = Connection.openSession(c, 500.msecs);
        if (opened.hasError)
        {
            why = "no user manager's socket and no session bus: " ~ opened.error.what;
            return ScopeRequest.refused;
        }
    }
    return requestScopeOn(c, peer, unit, memoryMax, pid, description, MonoTime.currTime + 10.seconds, why, slice);
}

// `requestScope` over the connection `c`, to the manager itself (`peer`) or
// through a bus, every send and wait by `deadline`.
private ScopeRequest requestScopeOn(ref Connection c, bool peer, string unit, ulong memoryMax, uint pid,
    string description, MonoTime deadline, out string why, string slice = null) @system
{
    import sparkles.dbus.message : Header, MessageType, Parsed;
    import sparkles.dbus.wire : Writer;

    Duration left() => deadline - MonoTime.currTime;
    const name = unit ~ ".scope";
    enum manager = "org.freedesktop.systemd1";
    // Through a bus: the manager's name's owner, the one sender heard.
    string owner;
    if (!peer)
    {
        Writer n;
        n.str(manager);
        auto named = c.call(Header(destination: "org.freedesktop.DBus", path: "/org/freedesktop/DBus",
            iface: "org.freedesktop.DBus", member: "GetNameOwner", signature: "s"), n.data, left);
        if (named.hasError)
        {
            why = "the bus did not name the user manager: " ~ named.error.what;
            return ScopeRequest.refused;
        }
        auto p = named.value.parse();
        if (p.header.type != MessageType.methodReturn || p.header.signature != "s")
        {
            why = "the bus names no user manager";
            return ScopeRequest.refused;
        }
        owner = p.body.str().idup;
        // Before the call, so the bus routes the job's end here however soon
        // it comes; the manager tells the peer that asked without one.
        const matched = c.addMatch("type='signal',sender='" ~ owner ~ "',path='/org/freedesktop/systemd1',"
            ~ "interface='org.freedesktop.systemd1.Manager',member='JobRemoved'", left);
        if (matched.hasError)
        {
            why = "the bus did not take a match: " ~ matched.error.what;
            return ScopeRequest.refused;
        }
    }
    bool fromManager(ref const Parsed p) nothrow => peer || p.header.sender == owner;
    // Subscribed, so the manager reports jobs' ends to this connection; it
    // unsubscribes it when the connection closes.
    const subscribed = c.send(Header(type: MessageType.methodCall, flags: 1 /* no reply expected */,
        destination: peer ? null : manager, path: "/org/freedesktop/systemd1",
        iface: "org.freedesktop.systemd1.Manager", member: "Subscribe"), null, left);
    if (subscribed.hasError)
    {
        why = "the user manager could not be subscribed to: " ~ subscribed.error.what;
        return ScopeRequest.refused;
    }
    Writer body;
    scopeRequestBody(body, name, memoryMax, pid, description, slice);
    const sent = c.send(Header(type: MessageType.methodCall, destination: peer ? null : manager,
        path: "/org/freedesktop/systemd1", iface: "org.freedesktop.systemd1.Manager", member: "StartTransientUnit",
        signature: "ssa(sv)a(sa(sv))"), body.data, left);
    if (sent.hasError)
    {
        why = "the request could not be sent: " ~ sent.error.what;
        return ScopeRequest.refused;
    }
    // From here the manager may hold the job: only its own word that it does
    // not, or that the job failed with the process outside, lets another
    // scope be asked for.
    auto reply = c.waitReply(sent.value, left);
    if (reply.hasError)
    {
        why = "the user manager did not answer: " ~ reply.error.what;
        return ScopeRequest.lost;
    }
    auto answer = reply.value.parse();
    if (!fromManager(answer))
    {
        why = "an answer came from another than the user manager";
        return ScopeRequest.lost;
    }
    // An error is the manager's refusal, but for running out of memory,
    // which can come after it queued the job.
    if (answer.header.type == MessageType.error)
    {
        why = "the user manager refused the scope: " ~ answer.header.errorName.idup;
        return answer.header.errorName == "org.freedesktop.DBus.Error.NoMemory" ? ScopeRequest.lost
            : ScopeRequest.refused;
    }
    const job = answer.body.str().idup;
    if (answer.header.type != MessageType.methodReturn || answer.header.signature != "o" || answer.body.failed)
    {
        why = "the user manager's answer is malformed";
        return ScopeRequest.lost;
    }
    // The job's end, as the manager reports it: `JobRemoved(id, job, unit,
    // result)` for this job and this unit.
    auto removed = c.waitFor((ref Parsed p) nothrow {
        if (p.header.type != MessageType.signal || !fromManager(p) || p.header.path != "/org/freedesktop/systemd1"
                || p.header.iface != "org.freedesktop.systemd1.Manager" || p.header.member != "JobRemoved"
                || p.header.signature != "uoss")
            return false;
        cast(void) p.body.u32();
        const j = p.body.str();
        const u = p.body.str();
        return !p.body.failed && j == job && u == name;
    }, left);
    if (removed.hasError)
    {
        why = "the user manager did not say it made the scope: " ~ removed.error.what;
        return ScopeRequest.lost;
    }
    auto done = removed.value.parse();
    cast(void) done.body.u32();
    cast(void) done.body.str();
    cast(void) done.body.str();
    const result = done.body.str();
    if (result == "done")
    {
        if (holdsScope(pid, name, memoryMax))
            return ScopeRequest.made;
        why = "the user manager made the scope " ~ unit ~ " without this process in it as asked";
        return ScopeRequest.lost;
    }
    why = "the user manager did not make the scope: " ~ result.idup;
    // A job that failed with the process moved, or where the process is
    // cannot be read, is no job another scope can follow.
    const cg = cgroupOf(pid);
    return cg.length && !cg.endsWith("/" ~ name) ? ScopeRequest.refused : ScopeRequest.lost;
}

/// The scope's description: the command line, as `systemd-run` describes its
/// unit, in printable ASCII (anything else a `?`) and at most 256 bytes: a
/// D-Bus string is UTF-8, and the manager refuses control characters.
string unitDescription(scope const string[] args) @safe pure
{
    char[] d = "ci".dup;
    foreach (a; args.length > 1 ? args[1 .. $] : null)
    {
        d ~= ' ';
        foreach (char c; a)
            d ~= c >= 0x20 && c < 0x7f ? c : '?';
    }
    return (d.length > 256 ? d[0 .. 256] : d).idup;
}

///
@("run_scope.unitDescription")
@safe pure unittest
{
    import std.array : replicate;

    assert(unitDescription(["ci", "test", "--from", "base"]) == "ci test --from base");
    assert(unitDescription(["ci"]) == "ci");
    assert(unitDescription(["ci", "a\nb", "\xff\xfe"]) == "ci a?b ??", "control and non-UTF-8 bytes");
    assert(unitDescription(["ci", "x".replicate(1000)]).length == 256);
}

/**
The body of `StartTransientUnit` (signature `ssa(sv)a(sa(sv))`) for the scope
`name` holding the process `pid`: what `systemd-run --user --scope --collect
-p Delegate=yes -p MemoryMax=<memoryMax> [--slice=<slice>]` sends, the job
mode `fail`.
*/
void scopeRequestBody(W)(ref W b, string name, ulong memoryMax, uint pid, string description, string slice = null)
{
    b.str(name);
    b.str("fail");
    const properties = b.beginArray(8);
    void property(string key, string signature)
    {
        b.beginStruct();
        b.str(key);
        b.sig(signature);
    }
    property("Description", "s");
    b.str(description);
    property("CollectMode", "s");
    b.str("inactive-or-failed");
    property("Delegate", "b");
    b.boolean(true);
    property("MemoryMax", "t");
    b.u64(memoryMax);
    if (slice.length)
    {
        property("Slice", "s");
        b.str(slice);
    }
    property("PIDs", "au");
    const pids = b.beginArray(4);
    b.u32(pid);
    b.endArray(pids, 4);
    b.endArray(properties, 8);
    const auxiliary = b.beginArray(8);
    b.endArray(auxiliary, 8);
}

///
@("run_scope.scopeRequestBody")
@safe unittest
{
    import sparkles.dbus.wire : Reader, Writer;

    Writer w;
    scopeRequestBody(w, "sparkles-ci-1-2.scope", 1UL << 33, 42, "ci test");
    auto r = Reader(w.data);
    assert(r.str() == "sparkles-ci-1-2.scope" && r.str() == "fail");
    string[] keys;
    const end = r.beginArray(8);
    while (r.more(end))
    {
        r.beginStruct();
        const key = r.str().idup;
        const signature = r.variant().idup;
        keys ~= key;
        switch (key)
        {
        case "Description": assert(signature == "s" && r.str() == "ci test"); break;
        case "CollectMode": assert(signature == "s" && r.str() == "inactive-or-failed"); break;
        case "Delegate": assert(signature == "b" && r.boolean()); break;
        case "MemoryMax": assert(signature == "t" && r.u64() == 1UL << 33); break;
        case "PIDs":
            assert(signature == "au");
            const pids = r.beginArray(4);
            assert(r.u32() == 42 && !r.more(pids));
            break;
        default: assert(false, key);
        }
    }
    assert(keys == ["Description", "CollectMode", "Delegate", "MemoryMax", "PIDs"]);
    const auxiliary = r.beginArray(8);
    assert(!r.more(auxiliary) && r.atEnd && !r.failed);

    // In the agents' slice: `Slice` names it, as `systemd-run --slice` does.
    Writer s;
    scopeRequestBody(s, "sparkles-ci-1-2.scope", 1UL << 33, 42, "ci test", "sparkles-agents.slice");
    auto rs = Reader(s.data);
    assert(rs.str() == "sparkles-ci-1-2.scope" && rs.str() == "fail");
    bool sliced;
    const sEnd = rs.beginArray(8);
    while (rs.more(sEnd))
    {
        rs.beginStruct();
        const key = rs.str().idup;
        const signature = rs.variant().idup;
        if (key == "Slice")
        {
            assert(signature == "s" && rs.str() == "sparkles-agents.slice");
            sliced = true;
        }
        else if (signature == "s")
            cast(void) rs.str();
        else if (signature == "b")
            cast(void) rs.boolean();
        else if (signature == "t")
            cast(void) rs.u64();
        else
        {
            const pids = rs.beginArray(4);
            while (rs.more(pids))
                cast(void) rs.u32();
        }
    }
    assert(sliced && !rs.failed);
}

// The process `pid`'s cgroup (0: this one's), from `/proc`, in the unified
// hierarchy; null when it cannot be read.
private string cgroupOf(uint pid) @system
{
    import std.algorithm.searching : startsWith;
    import std.conv : text;
    import std.file : readText;
    import std.string : lineSplitter;

    try
        foreach (line; readText(pid == 0 ? "/proc/self/cgroup" : text("/proc/", pid, "/cgroup")).lineSplitter)
            if (line.startsWith("0::"))
                return line[3 .. $].idup;
    catch (Exception)
        return null;
    return null;
}

// Whether the process `pid`'s cgroup is the unit `name`'s.
private bool inUnit(uint pid, string name) @system => cgroupOf(pid).endsWith("/" ~ name);

// Whether the process `pid` is in the scope `name` with the memory limit
// `memoryMax`, as the kernel keeps it (whole pages).
private bool holdsScope(uint pid, string name, ulong memoryMax) @system
{
    import core.sys.posix.unistd : sysconf, _SC_PAGESIZE;
    import std.conv : text, to;
    import std.file : readText;
    import std.string : strip;

    const cg = cgroupOf(pid);
    if (!cg.endsWith("/" ~ name))
        return false;
    const page = sysconf(_SC_PAGESIZE);
    try
        return readText("/sys/fs/cgroup" ~ cg ~ "/memory.max").strip.to!ulong
            == (page > 0 ? memoryMax / page * page : memoryMax);
    catch (Exception)
        return false;
}


/// Where `systemd-run --user --scope` makes a scope, the request in process
/// makes one too: a child moved into it, its memory limit the one asked for.
@("run_scope.requestScope.live")
@system unittest
{
    import core.sys.posix.signal : kill, SIGKILL;
    import std.conv : text;
    import std.process : execute, spawnProcess, wait;
    import std.random : uniform;
    import sparkles.test_runner.skip : skipTest;

    const systemdRun = onPath("systemd-run");
    if (!systemdRun.length)
        return skipTest("no systemd-run here");
    const probe = execute([systemdRun, "--user", "--scope", "--quiet", "--collect", "--no-ask-password", "-p",
        "Delegate=yes", "-p", "MemoryMax=1G", "--", "true"]);
    if (probe.status != 0)
        return skipTest("systemd-run --user cannot make a delegated scope here");
    auto child = spawnProcess(["sleep", "30"]);
    scope (exit)
    {
        kill(child.processID, SIGKILL);
        wait(child);
    }
    const unit = text("sparkles-ci-test-", child.processID, "-", uniform!uint);
    string why;
    const got = requestScope(unit, (1UL << 30) + 123, child.processID, "ci's scope test", why);
    assert(got == ScopeRequest.made, why);
    assert(holdsScope(child.processID, unit ~ ".scope", (1UL << 30) + 123), "the limit kept in whole pages");
    // Delegated: the scope's own controls are this user's to write.
    {
        import core.sys.posix.sys.stat : stat, stat_t;
        import core.sys.posix.unistd : getuid;
        import std.string : toStringz;

        stat_t st;
        const control = "/sys/fs/cgroup" ~ cgroupOf(child.processID) ~ "/cgroup.subtree_control";
        assert(stat(control.toStringz, &st) == 0 && st.st_uid == getuid(), control);
    }
}

/// Each way the manager's side can go, played by a socket: refused on its
/// word (an error reply, a failed job with the process outside); lost where
/// it may yet move the process (no answer, running out of memory, an answer
/// or an end from another sender, the job's end unseen, another job's or
/// unit's end, done without the process in the scope).
@("run_scope.requestScope.answers")
@system unittest
{
    import std.algorithm.searching : endsWith, startsWith;
    import core.sys.posix.sys.socket : AF_UNIX, SOCK_STREAM, socketpair;
    import core.sys.posix.unistd : close, write;
    import core.time : msecs;
    import sparkles.dbus.message : encodeMessage, Header, MessageType;
    import sparkles.dbus.wire : Writer;

    enum managerName = ":1.1";
    static void message(int bus, Header h, scope void delegate(ref Writer) @safe fill)
    {
        Writer b, m;
        if (fill !is null)
            fill(b);
        encodeMessage(m, h, b.data);
        assert(write(bus, m.data.ptr, m.data.length) == m.data.length);
    }
    // A connection to a manager that says what `script` writes once it is
    // authenticated: through a bus (Hello and GetNameOwner answered), or as
    // the peer itself.
    ScopeRequest run(scope void delegate(int bus) @system script, out string why, bool peer = false)
    {
        int[2] fds;
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        scope (exit)
            close(fds[1]);
        const ok = "OK 0123456789abcdef0123456789abcdef\r\n";
        assert(write(fds[1], ok.ptr, ok.length) == ok.length);
        if (!peer)
        {
            message(fds[1], Header(type: MessageType.methodReturn, serial: 1, replySerial: 1, signature: "s",
                sender: "org.freedesktop.DBus"), (ref Writer w) { w.str(":1.5"); });
            message(fds[1], Header(type: MessageType.methodReturn, serial: 2, replySerial: 2, signature: "s",
                sender: "org.freedesktop.DBus"), (ref Writer w) { w.str(managerName); });
        }
        script(fds[1]);
        Connection c;
        assert(!Connection.adopt(c, fds[0], 100.msecs, peer).hasError);
        return requestScopeOn(c, peer, "sparkles-ci-test", 1UL << 30, 0, "test", MonoTime.currTime + 50.msecs, why);
    }
    // Through a bus the call is the connection's fifth message (Hello,
    // GetNameOwner, AddMatch, Subscribe, the call); to the peer, its second.
    static void job(int bus, uint call = 5, string from = managerName)
    {
        message(bus, Header(type: MessageType.methodReturn, serial: 3, replySerial: call, signature: "o",
            sender: from), (ref Writer w) { w.str("/org/freedesktop/systemd1/job/7"); });
    }
    static void refusal(int bus, string error, string from = managerName)
    {
        message(bus, Header(type: MessageType.error, serial: 3, replySerial: 5, errorName: error, signature: "s",
            sender: from), (ref Writer w) { w.str("no"); });
    }
    static void removed(int bus, string result, string jobPath = "/org/freedesktop/systemd1/job/7",
        string unit = "sparkles-ci-test.scope", string from = managerName)
    {
        message(bus, Header(type: MessageType.signal, serial: 4, path: "/org/freedesktop/systemd1",
            iface: "org.freedesktop.systemd1.Manager", member: "JobRemoved", signature: "uoss", sender: from),
            (ref Writer w) { w.u32(7); w.str(jobPath); w.str(unit); w.str(result); });
    }
    string why;
    assert(run((int bus) {}, why) == ScopeRequest.lost && why.startsWith("the user manager did not answer"),
        "no answer: the manager may hold the job");
    assert(run((int bus) { refusal(bus, "org.freedesktop.DBus.Error.AccessDenied"); }, why)
        == ScopeRequest.refused && why.endsWith("AccessDenied"));
    assert(run((int bus) { refusal(bus, "org.freedesktop.DBus.Error.NoMemory"); }, why) == ScopeRequest.lost,
        "out of memory: perhaps after the job was queued");
    assert(run((int bus) { refusal(bus, "org.freedesktop.DBus.Error.AccessDenied", ":1.9"); }, why)
        == ScopeRequest.lost, "another sender's answer is no refusal");
    assert(run((int bus) { job(bus); removed(bus, "failed"); }, why) == ScopeRequest.refused
        && why.endsWith(": failed"));
    assert(run((int bus) { job(bus); }, why) == ScopeRequest.lost);
    assert(run((int bus) { job(bus); removed(bus, "failed", from: ":1.9"); }, why) == ScopeRequest.lost,
        "another sender's end is not heard");
    assert(run((int bus) { job(bus); removed(bus, "done", "/org/freedesktop/systemd1/job/8"); }, why)
        == ScopeRequest.lost, "another job's end is not this one's");
    assert(run((int bus) { job(bus); removed(bus, "done", "/org/freedesktop/systemd1/job/7", "other.scope"); },
        why) == ScopeRequest.lost, "nor another unit's");
    assert(run((int bus) { job(bus); removed(bus, "done"); }, why) == ScopeRequest.lost
        && why.endsWith("without this process in it as asked"), "the test process is in no such scope");
    assert(run((int bus) { job(bus, 2, null); removed(bus, "failed", from: null); }, why, peer: true)
        == ScopeRequest.refused, "to the manager itself: no Hello, no owner, no match");
}

/// The cgroup a run adopted ($(LREF adoptScope)) holds its actions beneath.
/// Empty when it adopted none.
__gshared string adoptedCgroup;

/// Whether the adopted cgroup's children have the memory and pids
/// controllers, so each action is accounted and can have a limit (CIC23).
__gshared bool actionsAccounted;
// Moves every other process of the cgroup `own` (this one's) into its leaf
// (`sparkles.event_horizon.cgroup.supervisorLeaf`), made if missing, a few
// passes over `cgroup.procs` against processes forked meanwhile; this one
// `delegateRuns` moves itself, from `own`. What cannot be moved stays, and
// `delegateRuns` then reports the controllers it got.
private void gatherIntoLeaf(string own) @system
{
    import core.sys.posix.unistd : getpid;
    import std.conv : text;
    import std.file : mkdir, readText, write;
    import std.string : lineSplitter, strip;
    import sparkles.event_horizon.cgroup : supervisorLeaf;

    if (!own.length)
        return;
    const dir = "/sys/fs/cgroup" ~ own;
    const self = text(getpid());
    try
        mkdir(dir ~ "/" ~ supervisorLeaf);
    catch (Exception)
    {
    }
    foreach (_; 0 .. 4)
    {
        string procs;
        try
            procs = readText(dir ~ "/cgroup.procs");
        catch (Exception)
            return;
        if (procs.strip == self)
            return;
        foreach (pid; procs.lineSplitter)
            if (pid.strip != self)
                try
                    write(dir ~ "/" ~ supervisorLeaf ~ "/cgroup.procs", pid.strip);
                catch (Exception)
                {
                }
    }
}

/**
Inside the scope this `ci` entered: moves it into a leaf of the scope, so
each action's cgroup gets the memory and pids controllers (Event Horizon
`delegateRuns`), and marks the scope adopted for the processes it starts.
Returns what the kernel gave the run, read back rather than assumed: the
scope's `memory.max`, and whether its children have both controllers an
accounted action needs. Null when this `ci` entered no scope.
*/
string adoptScope() @system
{
    import std.algorithm.searching : canFind;
    import std.array : join;
    import std.conv : text;
    import std.file : readText;
    import std.process : environment;
    import std.string : split, strip;
    import sparkles.base.buffer : SharedBuffer;
    import sparkles.event_horizon.cgroup : delegateRuns;

    const name = environment.get(scopeVariable, "");
    if (scopeState(name) != ScopeState.entered)
        return null;
    environment[scopeVariable] = name ~ adoptedSuffix;
    // A scope `ci host-run` made may hold the processes that started this
    // `ci` (a shell, `dub`): the scope's children get no controllers while
    // any process stays in it, so they join `ci` in its leaf.
    gatherIntoLeaf(cgroupOf(0));
    SharedBuffer!(char, 256) parent;
    const failed = delegateRuns(parent);
    adoptedCgroup = parent[].idup;
    if (!parent.length)
        return text("in ", name, ", but ci could not leave its cgroup (errno ", failed, "): no action is accounted");
    string control(string file)
    {
        try
            return readText("/sys/fs/cgroup" ~ parent[].idup ~ "/" ~ file).strip;
        catch (Exception)
            return null;
    }
    const limit = control("memory.max");
    const children = control("cgroup.subtree_control").split;
    const accounted = children.canFind("memory") && children.canFind("pids");
    actionsAccounted = accounted;
    return text("contained by ", name, limit.length && limit != "max" ? ", MemoryMax " ~ limitText(limit)
        : ", with no memory limit enforced", accounted ? ", each action accounted"
        : ", actions not accounted (its children have: " ~ (children.length ? children.join(" ") : "nothing") ~ ")");
}

/**
Raises `ci`'s own `oom_score_adj` to 900 (task-DAG M7, item 2): every process
it starts inherits at least that, a descendant an action forks before its
own score is written included, and each supervised action is then raised to
1000. A shortage takes the run's actions first, then `ci`, before any other
program. A score already higher is left, as lowering one needs privilege.
*/
void preferRunForOom() @system
{
    import core.sys.posix.unistd : getpid;
    import std.file : readText;
    import std.string : strip;
    import sparkles.event_horizon.cgroup : writeOomScoreAdj;

    try
        if (readText("/proc/self/oom_score_adj").strip.to!int >= 900)
            return;
    catch (Exception)
        return;
    cast(void) writeOomScoreAdj(getpid(), 900);
}

/**
The cgroup whose `memory.max` bounds this process: the nearest of its own
and its ancestors below its user manager with a limit — the scope `ci` made,
a caller's own `systemd-run -p MemoryMax=…`, or the run a parent `ci` started
this one in. Null when none limits it. A run's memory budget and pressure are
this cgroup's (CIC23).
*/
string limitingCgroup() @system => callerLimit();

// The cgroup this process runs in, when an ancestor of it up to its user
// manager's limits memory (a caller's own `systemd-run -p MemoryMax=…`):
// `ci` then stays where it was put rather than escaping into a scope of
// 85 % of the host. Null otherwise.
private string callerLimit() @system
{
    import std.algorithm.searching : startsWith;
    import std.file : exists, readText;
    import std.path : baseName, dirName;
    import std.string : lineSplitter, strip;

    string own;
    try
        foreach (line; readText("/proc/self/cgroup").lineSplitter)
            if (line.startsWith("0::"))
                own = line[3 .. $].idup;
    catch (Exception)
        return null;
    // Below the user manager (`user@<uid>.service`): the cgroups a caller made.
    for (string dir = own; dir.length > 1; dir = dir.dirName)
    {
        if (dir.baseName.startsWith("user@") && dir.endsWith(".service"))
            break;
        const max = "/sys/fs/cgroup" ~ dir ~ "/memory.max";
        try
            if (exists(max) && readText(max).strip != "max")
                return dir;
        catch (Exception)
            return null;
    }
    return null;
}

// The first executable `name` on `PATH`, or null.
private string onPath(string name) @system
{
    import core.sys.posix.unistd : access, X_OK;
    import std.algorithm.iteration : splitter;
    import std.file : exists, isFile;
    import std.path : buildPath;
    import std.process : environment;
    import std.string : toStringz;

    foreach (dir; environment.get("PATH", "").splitter(':'))
    {
        if (!dir.length)
            continue;
        const path = buildPath(dir, name);
        if (exists(path) && isFile(path) && access(path.toStringz, X_OK) == 0)
            return path;
    }
    return null;
}
