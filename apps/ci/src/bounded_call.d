/**
One external call with a label, a heartbeat and a time limit: `ci`'s output
rules CIO1 (no silent stretch over 10 s) and CIO2 (every external call is
labelled and bounded).

A call that is still running after 10 s says so, naming what it waits on, and
again at 20, 40, 80 s: a stuck call costs a handful of lines however long it
hangs. At its limit the call is killed and fails with its label, its command
line and the tail of its standard error, so a log never ends in a runner's
bare "cancelled".

Standard input, output and error go through temporary files, not pipes, so no
amount of input or output can deadlock the two processes against each other.
*/
module bounded_call;

import core.time : Duration, MonoTime, msecs, seconds;
import std.process : Config;

/// When a running call first says it is still running (CIO1).
enum Duration firstHeartbeat = 10.seconds;
/// How long an external call may run unless its caller says otherwise (CIO2).
enum Duration defaultCallLimit = 120.seconds;
/// The exit status of a call killed at its limit, as GNU `timeout(1)` reports.
enum int timedOutStatus = 124;

/// What one bounded call did.
struct BoundedResult
{
    int status;
    string stdout;
    string stderr;
    bool timedOut; /// Killed at its limit, not exited on its own.
    Duration took;
}

/// The heartbeat after `last`: `first`, then doubling (CIO1).
Duration nextHeartbeat(Duration last, Duration first = firstHeartbeat) @safe pure nothrow @nogc
    => last == Duration.zero ? first : last * 2;

///
@("bounded_call.nextHeartbeat.doubles")
@safe pure nothrow @nogc unittest
{
    assert(nextHeartbeat(Duration.zero) == 10.seconds);
    assert(nextHeartbeat(10.seconds) == 20.seconds);
    assert(nextHeartbeat(40.seconds) == 80.seconds);
}

/// The last `lines` lines of `text`, for a failure's report.
string tailLines(string text, size_t lines) @safe pure
{
    import std.string : lineSplitter, strip;
    import std.array : array, join;

    const all = text.strip.lineSplitter.array;
    return all[all.length > lines ? $ - lines : 0 .. $].join("\n");
}

///
@("bounded_call.tailLines.keepsTheEnd")
@safe pure unittest
{
    assert(tailLines("a\nb\nc\n", 2) == "b\nc");
    assert(tailLines("a\n", 5) == "a");
    assert(tailLines("", 3) == "");
}

/**
Run `argv` to completion, or until `limit`, as `label`.

`env` and `config` are passed to `std.process.spawnProcess`; `input`, when not
null, is the child's standard input, and otherwise it reads an empty one.
`note` receives each heartbeat line (default: an `info` log line); `first` is
when the first one comes. A `limit` of zero means no limit.
*/
BoundedResult runBounded(string label, const(string)[] argv, const string[string] env = null,
    Config config = Config.none, string input = null, Duration limit = defaultCallLimit,
    scope void delegate(string) @safe note = null, Duration first = firstHeartbeat) @trusted
{
    import core.atomic : atomicOp;
    import core.thread : Thread;
    import std.conv : text;
    import std.file : readText, tempDir, write;
    import std.path : buildPath;
    import std.process : kill, spawnProcess, thisProcessID, tryWait, wait;
    import std.stdio : File;
    import sparkles.base.logger : info;

    static shared size_t counter;
    const id = atomicOp!"+="(counter, 1);
    const base = buildPath(tempDir, text("sparkles-call-", thisProcessID, "-", id));
    const inPath = base ~ ".in", outPath = base ~ ".out", errPath = base ~ ".err";
    write(inPath, input);
    scope (exit)
        removeQuietly([inPath, outPath, errPath]);

    BoundedResult r;
    {
        auto childIn = File(inPath, "r");
        auto childOut = File(outPath, "w");
        auto childErr = File(errPath, "w");
        auto pid = spawnProcess(argv, childIn, childOut, childErr, env, config);
        const started = MonoTime.currTime;
        Duration beat = nextHeartbeat(Duration.zero, first);
        Duration poll = 1.msecs;
        for (;;)
        {
            const w = tryWait(pid);
            if (w.terminated)
            {
                r.status = w.status;
                break;
            }
            const elapsed = MonoTime.currTime - started;
            if (limit > Duration.zero && elapsed >= limit)
            {
                kill(pid);
                // A process that ignores SIGTERM gets SIGKILL two seconds later.
                const asked = MonoTime.currTime;
                while (!tryWait(pid).terminated)
                {
                    if (MonoTime.currTime - asked > 2.seconds)
                    {
                        version (Posix)
                        {
                            import core.sys.posix.signal : SIGKILL;

                            kill(pid, SIGKILL);
                        }
                        wait(pid);
                        break;
                    }
                    Thread.sleep(20.msecs);
                }
                r.status = timedOutStatus;
                r.timedOut = true;
                break;
            }
            if (elapsed >= beat)
            {
                const line = text("… ", label, " (", elapsed.total!"seconds", " s)");
                if (note)
                    note(line);
                else
                    info(i"$(line)");
                beat = nextHeartbeat(beat, first);
            }
            Thread.sleep(poll);
            if (poll < 100.msecs)
                poll *= 2;
        }
        r.took = MonoTime.currTime - started;
    }
    r.stdout = readText(outPath);
    r.stderr = readText(errPath);
    return r;
}

/// Remove each of `paths`, ignoring any that cannot be.
private void removeQuietly(in string[] paths) @trusted nothrow
{
    import std.file : remove;

    foreach (p; paths)
        try
            remove(p);
        catch (Exception)
        {
        }
}

///
@("bounded_call.runBounded.returnsTheOutput")
@system unittest
{
    const r = runBounded("echo", ["sh", "-c", "printf out; printf err >&2; exit 3"]);
    assert(r.status == 3 && r.stdout == "out" && r.stderr == "err" && !r.timedOut);
}

/// No deadlock however much goes in and comes out: a megabyte through `cat`.
@("bounded_call.runBounded.largeInputAndOutput")
@system unittest
{
    import std.array : replicate;

    const input = "0123456789abcdef".replicate(1 << 16);
    const r = runBounded("cat", ["cat"], null, Config.none, input);
    assert(r.status == 0 && r.stdout == input);
}

/// A call past its limit is killed, after heartbeats at `first`, 2×, 4×.
@("bounded_call.runBounded.killsAtTheLimit")
@system unittest
{
    import std.conv : text;

    string[] notes;
    const r = runBounded("sleeper", ["sleep", "5"], null, Config.none, null, 450.msecs,
        (string line) @safe { notes ~= line; }, 100.msecs);
    assert(r.timedOut && r.status == timedOutStatus);
    assert(r.took < 3.seconds);
    // Due at 100, 200 and 400 ms; a loaded host may reach the limit first.
    assert(notes.length >= 2 && notes.length <= 3, text(notes));
    assert(notes[0].length && notes[0][0 .. "… sleeper".length] == "… sleeper");
}
