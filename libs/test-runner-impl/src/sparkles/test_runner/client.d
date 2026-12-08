/**
 * The standalone runner's I/O around a worker session (process-model TRM1):
 * it starts a test binary as a worker, reads its two channels on threads of
 * its own, feeds the bytes to the core's
 * $(MREF sparkles,test_runner,session) state machine, and writes the commands
 * the session returns. Callers block on a command's outcome.
 */
module sparkles.test_runner.client;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : Duration;
import std.json : JSONValue;
import std.process : ProcessPipes;

import sparkles.test_runner.model : Test, TestResult, Thrown;
import sparkles.test_runner.session;

public import sparkles.test_runner.session : decodeResult, describeEnding, Hello;

/// Thrown when a worker exits, or is killed, before a command's last frame;
/// and, with `outsideCommand`, when it ends between commands without being
/// asked to (TRP27) or ends badly once asked to (TRP22).
class WorkerDied : Exception
{
    /// How the worker ended: an exit status, a signal or an exception code.
    string ending;
    /// Output the worker wrote for the command that died with it.
    string output;
    /// Whether it ended with no command in flight: no test is to blame, and
    /// the run fails (TRP27).
    bool outsideCommand;

    this(string ending, string output) @safe pure nothrow
    {
        this(ending, output, "the test binary " ~ ending);
    }

    /// An ending outside any command; `when` says where ("between tests").
    static WorkerDied outside(string ending, string when) @safe pure nothrow
    {
        auto e = new WorkerDied(ending, null, "the test binary " ~ ending ~ " " ~ when);
        e.outsideCommand = true;
        return e;
    }

    private this(string ending, string output, string message) @safe pure nothrow
    {
        super(message);
        this.ending = ending;
        this.output = output;
    }
}

/// Thrown on a protocol error (TRP9, TRP11, TRP15).
class ProtocolError : Exception
{
    this(string msg) @safe pure nothrow
    {
        super(msg);
    }
}

/// Where unattributed worker output goes; the runner prints it.
alias StrayHandler = void delegate(string text);

/// One worker process.
final class Worker
{
    private ProcessPipes pipes;
    private Mutex mutex;
    private Condition changed;
    private WorkerSession session;
    private RunnerEvent[] queue;
    private StrayHandler onStray;
    private bool outputClosed;
    private bool processEnded; // the frames reader has reaped the worker
    private bool stopping; // `stop` asked the frames reader to kill the worker
    private bool reaping; // the frames reader left its channel: it alone kills and reaps
    private Thread framesReader;
    private Thread outputReader;
    /// How long the worker may stay silent outside a test (TRP30); zero is
    /// no limit.
    private Duration replyLimit;
    /// Whether it stayed silent past `replyLimit` and was killed for it.
    private bool silentPastLimit;

    /// Whether the process has ended.
    bool dead;

    /// What the handshake said.
    Hello hello() => session.hello;
    /// The listing (TRP13), each test's `ptr` null.
    Test[] listing() => session.listing;

    /**
    Starts `binary` as a worker and completes the handshake. `druntimeOptions`
    are passed through (TRS5). Throws `ProtocolError` on a version mismatch or
    a binary that does not speak the protocol.

    With a `replyLimit` above zero, the worker must reply within it whenever
    no test is running: its handshake, a test's `started` frame, its end once
    asked to exit (TRP30). Past it the worker is killed and `WorkerDied`
    thrown, with `outsideCommand` set: no test is to blame.
    */
    this(string binary, string[] druntimeOptions, StrayHandler onStray,
        Duration replyLimit = Duration.zero)
    {
        import std.process : Config, pipeProcess, Redirect;

        this.onStray = onStray;
        this.replyLimit = replyLimit;
        mutex = new Mutex;
        changed = new Condition(mutex);
        session = WorkerSession(binary);
        Config config;
        version (Posix)
        {
            ignoreBrokenPipes();
            config.preExecFunction = &restoreBrokenPipes;
        }
        pipes = pipeProcess(workerArguments(binary, druntimeOptions), Redirect.all, null, config);
        // A handshake that fails leaves no worker behind, nor its readers.
        scope (failure)
            stop();
        framesReader = new Thread(&readFrames);
        framesReader.isDaemon = true;
        framesReader.start();
        outputReader = new Thread(&readOutput);
        outputReader.isDaemon = true;
        outputReader.start();

        try
            foreach (ref e; await((ref RunnerEvent e) => e.kind == EventKind.workerReady,
                    replyClock: true))
                cast(void) e;
        catch (WorkerDied e)
            throw silentPastLimit ? silentEnd(e.ending, "before its handshake") : e;
        catch (ProtocolError e)
            // The session takes an end before the listing for a binary that
            // does not speak the protocol; this one was killed for silence.
            throw silentPastLimit ? silentEnd("was killed", "before its handshake") : e;
    }

    /// Sends a bench or probe command and returns its frames, up to and
    /// including the one of type `last`. Throws `WorkerDied` when the worker
    /// ends first.
    JSONValue[] request(JSONValue command, string last)
    {
        string bytes;
        synchronized (mutex)
            if (!session.over)
                bytes = session.request(command, last);
        if (!bytes.length || !send(bytes))
            endedBetweenCommands();
        JSONValue[] frames;
        foreach (ref e; await((ref RunnerEvent e) => e.kind == EventKind.commandFinished))
            if (e.kind == EventKind.commandFrame)
                frames ~= e.frame;
        return frames;
    }

    /// Runs test `id` (TRP16) and returns its result, with its output. A
    /// worker that dies during the test yields a failed result (TRP26), and
    /// this worker is then dead. One that ended since its last command, or
    /// before the test started, throws `WorkerDied` with `outsideCommand` set
    /// (TRP27).
    ///
    /// A test still running `limit` after its `started` frame fails as timed
    /// out: the worker is killed, as for a crash (TRP26), so this worker is
    /// then dead. A zero `limit` is none.
    TestResult run(size_t id, bool mainThread, Duration limit = Duration.zero)
    {
        string bytes;
        synchronized (mutex)
            if (!session.over)
                bytes = session.run(id, mainThread);
        if (!bytes.length || !send(bytes))
            endedBetweenCommands();
        TestResult result;
        bool timedOut;
        try
            foreach (ref e; await((ref RunnerEvent e) => e.kind == EventKind.testFinished,
                    diesAfterResult: true, limit: limit, timedOut: &timedOut, replyClock: true))
                if (e.kind == EventKind.testFinished)
                    result = e.result;
        catch (WorkerDied e)
        {
            // The session blames a test only once it has started: an end
            // before that raced the command, and no test is to blame.
            if (silentPastLimit)
                throw silentEnd(e.ending, "before the test started");
            throw e.outsideCommand ? e : WorkerDied.outside(e.ending, "between tests");
        }
        if (timedOut && result.thrown.length && result.thrown[0].type == "worker crashed")
            result.thrown = [timedOutThrown(limit)];
        return result;
    }

    /// The end of a worker killed for its silence outside a test (TRP30).
    private WorkerDied silentEnd(string ending, string when)
    {
        import std.conv : text;

        return WorkerDied.outside(ending, text("after it sent nothing for ", replyLimit,
            " ", when, " (--test-timeout)"));
    }

    /// What a test that ran past `limit` failed with.
    static Thrown timedOutThrown(Duration limit)
    {
        import std.conv : text;

        return Thrown(type: "timed out", message: text("the test was still running after ",
            limit.total!"seconds", " s (--test-timeout); its worker was killed"));
    }

    /// The failed result of `test`, whose worker died running it.
    static TestResult crashed(Test test, WorkerDied e)
    {
        auto result = TestResult(test: test);
        result.thrown = [Thrown(type: "worker crashed",
            message: "the test binary " ~ e.ending ~ " while running this test")];
        result.output = e.output;
        return result;
    }

    /**
    Asks the worker to exit (TRP22) and waits for it. Throws `WorkerDied`
    with `outsideCommand` set when the worker had already ended without
    being asked to (TRP27), or ends with anything but status 0 (TRP22), and
    `ProtocolError` when it broke the protocol since its last command.
    */
    void exit(bool coverageMerge)
    {
        string bytes;
        synchronized (mutex)
            if (!session.over)
                bytes = session.exit(coverageMerge);
        try
        {
            // A worker known to be gone is not written to; end of file alone
            // ends one that is still there (TRP22).
            if (bytes.length)
                cast(void) send(bytes);
            pipes.stdin.close();
        }
        catch (Exception)
        {
            // Already gone: its status is all that is left.
        }
        // However long it takes, up to the reply limit (TRP30): a worker that
        // is still exiting may yet fail the run, as a module destructor that
        // aborts late does (TRP22).
        {
            import core.time : MonoTime;

            const deadline = MonoTime.currTime + replyLimit;
            synchronized (mutex)
                while (!session.over)
                {
                    if (replyLimit <= Duration.zero)
                    {
                        changed.wait();
                        continue;
                    }
                    const now = MonoTime.currTime;
                    if (now < deadline)
                    {
                        cast(void) changed.wait(deadline - now);
                        continue;
                    }
                    silentPastLimit = true;
                    killLocked();
                    changed.wait();
                }
        }
        dead = true;
        stop(); // one that broke the protocol is still running: TRP9
        RunnerEvent[] batch;
        synchronized (mutex)
        {
            batch = queue;
            queue = null;
        }
        foreach (ref e; batch)
        {
            if (e.kind == EventKind.testOutput && e.test == noTest)
                onStray(e.text ~ "\n");
            else if (e.kind == EventKind.protocolError)
                throw new ProtocolError(e.text);
            else if (e.kind == EventKind.workerEnded && silentPastLimit)
                throw silentEnd(e.text, "once asked to exit");
            else if (e.kind == EventKind.workerEnded && !e.expected)
                throw WorkerDied.outside(e.text, "between tests");
            else if (e.kind == EventKind.workerEnded && e.text != describeEnding(0))
                throw WorkerDied.outside(e.text, "after it was asked to exit");
        }
    }

    /**
    Ends a worker that is over for the runner and waits for its two channel
    readers. A worker given up on after a protocol error is still running,
    and is killed (TRP9); one that ended already is only waited for.
    One that breaks the protocol while exiting is killed too, coverage dump
    and all: the run fails with the protocol error. Idempotent.

    The readers are daemon threads, which druntime does not join: one still
    running when the runner's `main` returns races druntime's termination,
    which destroys the thread-list lock an exiting thread takes, and the
    thread objects the final collection's suspend signal reaches — macOS
    aborts with "Error: pthread_mutex_destroy failed.", Linux dies of
    SIGSEGV in `thread_suspendHandler`. Each reader stops within `deadCutoff`
    of the worker's end (TRP28), and a killed worker ends at once, so the
    wait is bounded.
    */
    void stop()
    {
        import core.time : MonoTime, msecs, seconds;

        synchronized (mutex)
        {
            killLocked();
            // A frames reader that died of an exception never says so.
            // Windows' reader waits for end of file, which a descendant
            // holding the channel withholds: it is given up on after a while,
            // and left behind.
            version (Windows)
                const deadline = MonoTime.currTime + 5.seconds;
            while (!processEnded && framesReader !is null && framesReader.isRunning)
            {
                version (Windows)
                    if (MonoTime.currTime >= deadline)
                        return;
                changed.wait(100.msecs);
            }
            // No frames reader reaps it (it died, or never started): this
            // thread does. A `Pid` that reader reaped already is marked so,
            // and `kill` refuses it, so no reused pid is signalled.
            if (!processEnded)
            {
                import std.process : kill, wait;

                try
                {
                    version (Posix)
                    {
                        import core.sys.posix.signal : SIGKILL;

                        kill(pipes.pid, SIGKILL);
                    }
                    else
                        kill(pipes.pid);
                }
                catch (Exception)
                {
                    // Ended, or reaped, already.
                }
                string how;
                try
                    how = describeEnding(wait(pipes.pid));
                catch (Exception e)
                    how = "ended (" ~ e.msg ~ ")";
                processEnded = true;
                outputClosed = true; // the output reader stops at its next look
                session.feedEnd(how);
                session.feedOutputClosed();
                publish();
            }
        }
        foreach (reader; [framesReader, outputReader])
        {
            if (reader is null)
                continue;
            // Windows' output reader waits in `read` for an end of file a
            // descendant holding the channel withholds: left behind too.
            version (Windows)
            {
                import core.thread : Thread;

                const deadline = MonoTime.currTime + 5.seconds;
                while (reader.isRunning && MonoTime.currTime < deadline)
                    Thread.sleep(10.msecs);
                if (reader.isRunning)
                    continue;
            }
            cast(void) reader.join(rethrow: false);
        }
    }

    /// Starts ending the worker, unless it has ended: on Posix the frames
    /// reader kills it (`stopping`); on Windows this thread does, while the
    /// reader still owns the handle. Called with `mutex` held.
    private void killLocked()
    {
        if (processEnded)
            return;
        stopping = true; // the frames reader kills it (Posix)
        version (Windows)
        {
            import std.process : kill;

            // The reader blocks in `read` until the worker's
            // channel ends; until then (`reaping`) the handle is
            // the worker's, and afterwards the reader kills it.
            if (!reaping)
                try
                    kill(pipes.pid);
                catch (Exception)
                {
                    // It ended meanwhile.
                }
        }
    }

    /// Writes `bytes` to the worker's commands; `false` when nothing reads
    /// them any more, the worker having ended or closed its end (TRP27).
    private bool send(string bytes)
    {
        try
        {
            pipes.stdin.write(bytes);
            pipes.stdin.flush();
            return true;
        }
        catch (Exception)
        {
            // EPIPE, which SIGPIPE no longer pre-empts. Close the commands
            // now: Darwin's stdio keeps the bytes the failed write buffered,
            // and the `File`'s finalizer would flush them again, fail, and
            // throw inside a garbage collection, on whichever thread ran it.
            // `close` releases the stream even when that last flush fails.
            try
                pipes.stdin.close();
            catch (Exception)
            {
            }
            return false;
        }
    }

    /// The session ended, or gave up on the worker, with no command in flight
    /// (TRP27): prints the worker's unattributed output and throws what ended
    /// it, a `ProtocolError` or a `WorkerDied` with `outsideCommand` set.
    private noreturn endedBetweenCommands()
    {
        try
            cast(void) await((ref RunnerEvent e) => false);
        catch (WorkerDied e)
            throw WorkerDied.outside(e.ending, "between tests");
        assert(0, "a session that is over has queued how it ended");
    }

    /**
    Waits until an event satisfies `done`, and returns every event up to it.
    A protocol error throws `ProtocolError`; the worker's end throws
    `WorkerDied`, unless `diesAfterResult` and `done` already held for a
    crash. An end that follows a command that finished is left queued: the
    worker ended between commands, which the next command or `exit` reports
    (TRP27).

    With `replyClock`, the worker must send `done`'s event, or a test's
    `started`, within the reply limit; past it, it is killed (TRP30). With a
    `limit`, a test still running that long after its `started` is killed
    (TRP29).
    */
    private RunnerEvent[] await(scope bool delegate(ref RunnerEvent) done,
        bool diesAfterResult = false, Duration limit = Duration.zero,
        bool* timedOut = null, bool replyClock = false)
    {
        import core.time : MonoTime;

        RunnerEvent[] taken;
        bool finished;
        bool armed = replyClock && replyLimit > Duration.zero;
        bool testClock; // the armed clock is the test's, not the reply's
        MonoTime deadline = MonoTime.currTime + replyLimit;
        for (;;)
        {
            RunnerEvent[] batch;
            synchronized (mutex)
            {
                while (!queue.length)
                {
                    if (!armed)
                    {
                        changed.wait();
                        continue;
                    }
                    const now = MonoTime.currTime;
                    if (now < deadline)
                    {
                        cast(void) changed.wait(deadline - now);
                        continue;
                    }
                    // Past the limit: the kill ends the test as a crash
                    // would, and the session reports it (TRP26); or ends a
                    // silent worker between commands (TRP30).
                    armed = false;
                    if (testClock)
                        *timedOut = true;
                    else
                        silentPastLimit = true;
                    killLocked();
                }
                batch = queue;
                queue = null;
            }
            foreach (i, ref e; batch)
            {
                if (e.kind == EventKind.testOutput && e.test == noTest)
                {
                    onStray(e.text ~ "\n");
                    continue;
                }
                if (e.kind == EventKind.protocolError)
                {
                    dead = true;
                    throw new ProtocolError(e.text);
                }
                if (e.kind == EventKind.workerEnded)
                {
                    if (finished && !(diesAfterResult && isCrash(taken)))
                    {
                        synchronized (mutex)
                            queue = batch[i .. $] ~ queue;
                        return taken;
                    }
                    dead = true;
                    if (finished)
                        return taken;
                    throw new WorkerDied(e.text, null);
                }
                taken ~= e;
                if (e.kind == EventKind.testStarted)
                {
                    // The test runs: its own clock, if any, replaces the reply's.
                    armed = limit > Duration.zero && timedOut !is null;
                    testClock = armed;
                    deadline = MonoTime.currTime + limit;
                }
                if (done(e))
                    finished = true;
            }
            if (finished && !(diesAfterResult && isCrash(taken)))
                return taken;
        }
    }

    /// Whether the last `testFinished` in `events` is a crash, after which
    /// the worker's end follows.
    private static bool isCrash(in RunnerEvent[] events)
    {
        foreach_reverse (ref e; events)
            if (e.kind == EventKind.testFinished)
                return e.result.thrown.length && e.result.thrown[0].type == "worker crashed";
        return false;
    }

    private void publish()
    {
        queue ~= session.takeEvents();
        changed.notifyAll();
    }

    private void readFrames()
    {
        try
            readFramesUntilTheEnd();
        catch (Throwable t)
        {
            // Whoever waits on this worker hears of its end, and `stop`,
            // finding no reader, kills and reaps it.
            synchronized (mutex)
                if (!processEnded)
                {
                    session.feedEnd("was lost: the runner's frames reader failed: " ~ t.msg);
                    outputClosed = true;
                    session.feedOutputClosed();
                    publish();
                }
        }
    }

    private void readFramesUntilTheEnd()
    {
        import core.time : MonoTime, msecs;

        const fd = pipes.stdout.fileno;
        ubyte[4096] buffer;
        int status;
        bool exited;
        MonoTime exitedAt;
        bool killed;
        // The thread that reaps the worker is the one that kills it, so the
        // signal never reaches a reused pid (Windows' `stop` kills it while
        // this thread still reads, before any reap).
        void killIfAsked()
        {
            import std.process : kill;

            bool killNow;
            synchronized (mutex)
                killNow = stopping && !killed;
            if (!killNow)
                return;
            killed = true;
            try
            {
                version (Posix)
                {
                    import core.sys.posix.signal : SIGKILL;

                    kill(pipes.pid, SIGKILL);
                }
                else
                    kill(pipes.pid);
            }
            catch (Exception)
            {
                // Already a zombie: `tryWait` reaps it.
            }
        }

        void reap()
        {
            // Windows' `tryWait` takes an exit status of 259 (`STILL_ACTIVE`)
            // for a worker still running; `waitTimeout` asks the handle.
            version (Windows)
            {
                import std.process : waitTimeout;

                const r = waitTimeout(pipes.pid, 0.msecs);
            }
            else
            {
                import std.process : tryWait;

                const r = tryWait(pipes.pid);
            }
            if (r.terminated)
            {
                exited = true;
                status = r.status;
                exitedAt = MonoTime.currTime;
            }
        }
        for (;;)
        {
            version (Posix)
            {
                // A child the test forked may hold this pipe open after the
                // worker died, so end of file cannot be what says it died
                // (TRP28): look for its end every tenth of a second, and once
                // it has ended read only the frames it left in the pipe.
                if (!exited)
                {
                    killIfAsked();
                    reap();
                }
                if (!readable(fd, exited ? 0 : 100))
                {
                    if (exited)
                        break;
                    continue;
                }
                if (exited && MonoTime.currTime - exitedAt >= deadCutoff)
                    break; // a descendant writing on: no longer this worker's frames
            }
            const n = readSome(fd, buffer[]);
            if (n <= 0)
                break;
            synchronized (mutex)
            {
                session.feedFrames(cast(const(char)[]) buffer[0 .. n]);
                publish();
            }
        }
        if (!exited)
        {
            import core.thread : Thread;

            // The frames ended (or failed) with the worker still up: it
            // closed them, say. Wait for its end as the loop does, so a
            // `stop` still ends it; from here on only this thread kills it,
            // for a reap closes the handle on Windows. The end of file
            // usually comes a moment before the end: look again soon, then
            // every tenth of a second.
            synchronized (mutex)
                reaping = true;
            auto pause = 1.msecs;
            for (;;)
            {
                killIfAsked();
                reap();
                if (exited)
                    break;
                Thread.sleep(pause);
                pause = pause * 2 > 100.msecs ? 100.msecs : pause * 2;
            }
        }
        // A descendant still holding the pipe gets EPIPE on its next write.
        pipes.stdout.close();
        synchronized (mutex)
        {
            processEnded = true;
            session.feedEnd(describeEnding(status));
            publish();
            // Likewise for the output pipe: stop at end of file or at the
            // cutoff after the worker's end (TRP28). The output reader sees
            // the cutoff, publishes nothing more, and closes our end.
            const deadline = exitedAt + deadCutoff;
            while (!outputClosed && MonoTime.currTime < deadline)
                changed.wait(100.msecs);
            if (!outputClosed)
            {
                outputClosed = true;
                session.feedOutputClosed();
                publish();
            }
        }
    }

    private void readOutput()
    {
        const fd = pipes.stderr.fileno;
        ubyte[4096] buffer;
        for (;;)
        {
            // Wait for bytes a tenth of a second at a time, so that the cutoff
            // (TRP28) ends this thread even while a descendant of a dead
            // worker keeps the pipe open and quiet.
            version (Posix)
                if (!readable(fd, 100))
                {
                    synchronized (mutex)
                        if (outputClosed)
                            break;
                    continue;
                }
            const n = readSome(fd, buffer[]);
            if (n <= 0)
                break;
            synchronized (mutex)
            {
                if (outputClosed)
                    break; // after the cutoff: no longer this worker's output
                session.feedOutput(cast(const(char)[]) buffer[0 .. n]);
                publish();
            }
        }
        synchronized (mutex)
        {
            if (!outputClosed)
            {
                outputClosed = true;
                session.feedOutputClosed();
                publish();
            }
        }
        // A descendant still holding the pipe gets EPIPE on its next write.
        pipes.stderr.close();
    }
}

/// How long after a worker's end its channels are still read: a descendant
/// may hold them open (TRP28).
private enum deadCutoff = imported!"core.time".seconds(1);

/// Reads what has arrived on `fd`, at most `buffer.length` bytes; `0` at end
/// of file, negative on an error. `File.rawRead` is `fread`, which blocks
/// until the buffer is full; a pipe needs what has arrived.
private ptrdiff_t readSome(int fd, ubyte[] buffer) @trusted
{
    version (Posix)
    {
        import core.stdc.errno : EINTR, errno;
        import core.sys.posix.unistd : read;

        for (;;)
        {
            const n = read(fd, buffer.ptr, buffer.length);
            if (n >= 0 || errno != EINTR)
                return n;
        }
    }
    else version (Windows)
        return _read(fd, buffer.ptr, cast(uint) buffer.length);
}

version (Windows)
    private extern (C) int _read(int, void*, uint) nothrow @nogc;

version (Posix)
{
    /// Makes a write to a worker that has gone fail with `EPIPE` instead of
    /// ending this process with `SIGPIPE`, so the run can report the end
    /// (TRP27). Process-wide, and idempotent.
    private void ignoreBrokenPipes() @trusted nothrow @nogc
    {
        import core.stdc.signal : signal, SIG_IGN;
        import core.sys.posix.signal : SIGPIPE;

        signal(SIGPIPE, SIG_IGN);
    }

    /// Run in the worker before it starts: an ignored signal stays ignored
    /// across `exec`, and the tests must get the default action they would
    /// get anywhere else.
    private bool restoreBrokenPipes() @trusted nothrow @nogc
    {
        import core.stdc.signal : signal, SIG_DFL, SIG_ERR;
        import core.sys.posix.signal : SIGPIPE;

        return signal(SIGPIPE, SIG_DFL) != SIG_ERR;
    }

    /// Whether `fd` has bytes, or its end, to read within `timeoutMs`.
    private bool readable(int fd, int timeoutMs) @trusted
    {
        import core.stdc.errno : EINTR, errno;
        import core.sys.posix.poll : poll, pollfd, POLLIN;

        auto p = pollfd(fd, POLLIN);
        for (;;)
        {
            const n = poll(&p, 1, timeoutMs);
            if (n >= 0 || errno != EINTR)
                return n != 0; // an error reads as readable: the read reports it
        }
    }
}

// ── A scripted worker ───────────────────────────────────────────────────────
//
// The tests below start `/bin/sh` scripts that speak just enough of the
// protocol to end the way each test needs: the frames come from files this
// module writes, so the session's parsing is the real one.

version (Posix) version (unittest)
{
    /**
    A directory holding `worker`, a script that writes a one-test opening
    and then runs `then` (shell), with `$D` naming the directory. `$D/ran`
    holds the frames of a passing run of test 0, `$D/sentinel` its sentinel,
    and `$D/started` the `started` frame alone.
    */
    private string scriptedWorker(string name, string then)
    {
        import std.conv : octal;
        import std.file : mkdirRecurse, setAttributes, tempDir, write;
        import std.path : buildPath;
        import std.process : thisProcessID;
        import sparkles.test_runner.protocol : frameOf, frameText, sentinelText, toJson;
        import std.conv : text;

        const dir = buildPath(tempDir, text("sparkles-client-", name, "-", thisProcessID));
        mkdirRecurse(dir);
        auto test = toJson(Test(fullName: "m.a", name: "a", id: 0));
        test["t"] = "test";
        write(buildPath(dir, "opening"), "\n" ~ frameText(frameOf("hello", [
            "version": JSONValue(1),
            "supported": JSONValue([JSONValue(1), JSONValue(1)]),
            "harness": JSONValue("script"),
            "compiler": JSONValue(["vendor": JSONValue("DMD"), "version": JSONValue(2112)]),
            "build": JSONValue(["asserts": JSONValue(true), "coverage": JSONValue(false)]),
            "roots": JSONValue(["src"]),
            "token": JSONValue("T"),
            "tests": JSONValue(1),
        ])) ~ frameText(test) ~ frameText(frameOf("listed")));
        write(buildPath(dir, "ran"), frameText(frameOf("started", ["id": JSONValue(0)]))
            ~ frameText(frameOf("result", [
                "id": JSONValue(0),
                "status": JSONValue("passed"),
                "durationNs": JSONValue(10),
                "failures": JSONValue(JSONValue[].init),
                "skip": JSONValue(""),
                "stackBudget": JSONValue(false),
            ])));
        write(buildPath(dir, "sentinel"), sentinelText(0, "T"));
        write(buildPath(dir, "started"), frameText(frameOf("started", ["id": JSONValue(0)])));
        const script = buildPath(dir, "worker");
        write(script, "#!/bin/sh\nD='" ~ dir ~ "'\ncat \"$D/opening\"\n" ~ then ~ "\n");
        setAttributes(script, octal!755);
        return script;
    }

    /// Script lines that serve one `run` of test 0, which passes.
    private enum serveOneRun = "read -r command\ncat \"$D/ran\"\ncat \"$D/sentinel\" >&2";

    /// Blocks until `w`'s session is over, for at most `limit`.
    private bool awaitOver(Worker w, imported!"core.time".Duration limit)
    {
        import core.time : MonoTime;

        const deadline = MonoTime.currTime + limit;
        synchronized (w.mutex)
            while (!w.session.over)
                if (MonoTime.currTime >= deadline || !w.changed.wait(deadline - MonoTime.currTime))
                    return w.session.over;
        return true;
    }

    private Worker startScripted(string script, ref string strays)
    {
        return new Worker(script, null, (string text) { strays ~= text; });
    }
}

@("client.run.workerEndedBetweenCommandsFailsTheRun")
@system
unittest
{
    version (Posix)
    {
        import core.time : seconds;
        import std.algorithm.searching : canFind;

        // The worker serves one test, says something nobody asked for, and
        // exits on its own before the runner's next command (TRP27).
        string strays;
        auto w = startScripted(scriptedWorker("between",
            serveOneRun ~ "\necho 'on the way out' >&2\nexit 7"), strays);
        assert(w.run(0, mainThread: false).succeeded);
        assert(awaitOver(w, 10.seconds));
        try
        {
            cast(void) w.run(0, mainThread: false);
            assert(0, "a worker that ended between commands runs no test");
        }
        catch (WorkerDied e)
        {
            assert(e.outsideCommand && e.msg.canFind("exited with status 7"), e.msg);
            assert(e.msg.canFind("between tests"), e.msg);
        }
        assert(w.dead);
        assert(strays.canFind("on the way out"), "its unattributed output is shown: " ~ strays);
    }
}

@("client.run.commandsClosedBetweenCommandsFailsTheRun")
@system
unittest
{
    version (Posix)
    {
        import core.time : seconds;
        import std.algorithm.searching : canFind;

        // The worker closes its commands channel after serving one test and
        // lingers: the next command meets a pipe nobody reads. The write
        // must fail and the run report the end (TRP27), not die of SIGPIPE.
        string strays;
        auto w = startScripted(scriptedWorker("closedCommands",
            "read -r command\nexec 0<&-\ncat \"$D/ran\"\ncat \"$D/sentinel\" >&2\nsleep 1\nexit 0"),
            strays);
        assert(w.run(0, mainThread: false).succeeded);
        try
        {
            cast(void) w.run(0, mainThread: false);
            assert(0, "a worker that reads no commands runs no test");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("exited with status 0 between tests"), e.msg);
        assert(w.dead);
    }
}

@("client.run.endBeforeTheTestStartsFailsTheRun")
@system
unittest
{
    version (Posix)
    {
        import std.algorithm.searching : canFind;

        // The worker ends as the command arrives, before its `started`: the
        // end raced the command, and no test is to blame (TRP27).
        string strays;
        auto w = startScripted(scriptedWorker("endBeforeStarted", "read -r command\nexit 3"),
            strays);
        try
        {
            cast(void) w.run(0, mainThread: false);
            assert(0, "no test ran, so none has a result");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("exited with status 3 between tests"), e.msg);
    }
}

@("client.run.aTestPastItsLimitTimesOut")
@system
unittest
{
    version (Posix)
    {
        import core.time : MonoTime, msecs, seconds;
        import std.algorithm.searching : canFind;

        // The test starts and never ends: past the limit it fails as timed
        // out, and its worker is killed and dead (O17).
        string strays;
        auto w = startScripted(scriptedWorker("timeout",
            "read -r command\ncat \"$D/started\"\nexec sleep 30"), strays);
        const began = MonoTime.currTime;
        const result = w.run(0, mainThread: false, limit: 300.msecs);
        assert(MonoTime.currTime - began < 10.seconds, "the limit ended the test");
        assert(result.thrown.length == 1 && result.thrown[0].type == "timed out",
            result.thrown.length ? result.thrown[0].type : "no failure");
        assert(result.thrown[0].message.canFind("--test-timeout"), result.thrown[0].message);
        assert(w.dead);
        w.stop();

        // A test that ends within its limit is not touched.
        auto quick = startScripted(scriptedWorker("withinLimit", serveOneRun ~ "\nread -r command"),
            strays);
        assert(quick.run(0, mainThread: false, limit: 10.seconds).succeeded);
        assert(!quick.dead);
        quick.exit(coverageMerge: false);
    }
}

@("client.replyLimit.aSilentWorkerOutsideATestIsKilled")
@system
unittest
{
    version (Posix)
    {
        import core.time : MonoTime, msecs, seconds;
        import std.algorithm.searching : canFind;

        string strays;
        const began = MonoTime.currTime;

        // Silent before its handshake: the worker is killed, and no test is
        // to blame (TRP30).
        import std.file : write;

        const mute = scriptedWorker("silentHello", "");
        write(mute, "#!/bin/sh\nexec sleep 30\n");
        try
        {
            cast(void) new Worker(mute, null, (string text) { strays ~= text; }, 300.msecs);
            assert(0, "a worker that never says hello is not started");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("before its handshake"), e.msg);

        // Silent after `run`, before the test's `started`.
        auto w = new Worker(scriptedWorker("silentRun", "read -r command
exec sleep 30"),
            null, (string text) { strays ~= text; }, 300.msecs);
        try
        {
            cast(void) w.run(0, mainThread: false);
            assert(0, "a test that never started has no result");
        }
        catch (WorkerDied e)
        {
            assert(e.outsideCommand && e.msg.canFind("before the test started"), e.msg);
            assert(e.msg.canFind("--test-timeout"), e.msg);
        }
        assert(w.dead);
        w.stop();

        // Silent once asked to exit: it does not hold the run.
        auto x = new Worker(scriptedWorker("silentExit", serveOneRun ~ "\nexec sleep 30"),
            null, (string text) { strays ~= text; }, 300.msecs);
        assert(x.run(0, mainThread: false).succeeded);
        try
        {
            x.exit(coverageMerge: false);
            assert(0, "a worker killed for its silence did not exit cleanly");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("once asked to exit"), e.msg);
        assert(MonoTime.currTime - began < 20.seconds, "each silence ended at its limit");

        // A test may run past the reply limit: only its own limit binds it.
        auto slow = new Worker(scriptedWorker("slowTest",
            "read -r command\ncat \"$D/started\"\nsleep 1\ncat \"$D/ran\" | tail -n +2\n"
            ~ "cat \"$D/sentinel\" >&2\nread -r command"),
            null, (string text) { strays ~= text; }, 300.msecs);
        assert(slow.run(0, mainThread: false).succeeded);
        slow.exit(coverageMerge: false);
    }
}

@("client.exit.afterAnEndBetweenCommands")
@system
unittest
{
    version (Posix)
    {
        import core.time : seconds;
        import std.algorithm.searching : canFind;

        // After the last test: `exit` must not swallow the end (TRP27).
        string strays;
        auto w = startScripted(scriptedWorker("beforeExit", serveOneRun ~ "\nexit 7"), strays);
        assert(w.run(0, mainThread: false).succeeded);
        assert(awaitOver(w, 10.seconds));
        try
        {
            w.exit(coverageMerge: false);
            assert(0, "the end was reported");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("exited with status 7 between tests"), e.msg);
    }
}

@("client.exit.abortWhileExitingFailsTheRun")
@system
unittest
{
    version (Posix)
    {
        import std.algorithm.searching : canFind;

        // Asked to exit, the worker aborts (a module destructor, say):
        // TRP22's status 0 is not met, and the run must not pass.
        string strays;
        auto w = startScripted(scriptedWorker("abortOnExit",
            "read -r command\nkill -ABRT $$"), strays);
        try
        {
            w.exit(coverageMerge: false);
            assert(0, "an abort while exiting is reported");
        }
        catch (WorkerDied e)
        {
            assert(e.outsideCommand && e.msg.canFind("signal 6 (SIGABRT)"), e.msg);
            assert(e.msg.canFind("asked to exit"), e.msg);
        }

        // A clean exit is not.
        auto clean = startScripted(scriptedWorker("cleanExit", "read -r command\nexit 0"), strays);
        clean.exit(coverageMerge: false);
        assert(clean.dead);
    }
}

@("client.exit.aLateAbortFailsTheRun")
@system
unittest
{
    version (Posix)
    {
        import std.algorithm.searching : canFind;

        // Asked to exit, the worker takes six seconds and then aborts: the
        // runner waits for that end rather than giving up and passing.
        string strays;
        auto w = startScripted(scriptedWorker("lateAbortOnExit",
            "read -r command\nsleep 6\nkill -ABRT $$"), strays);
        try
        {
            w.exit(coverageMerge: false);
            assert(0, "an abort while exiting is reported, however late");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("signal 6 (SIGABRT)"), e.msg);
    }
}

@("client.frames.deathSeenWhileADescendantHoldsThePipe")
@system
unittest
{
    version (Posix)
    {
        import core.time : seconds;
        import std.algorithm.searching : canFind;

        // The worker dies leaving a descendant that holds both the frames and
        // the output pipe open for five seconds: its end is seen when it
        // happens, not at the frames' end of file (TRP28).
        string strays;
        auto w = startScripted(scriptedWorker("framesHeld", "sleep 5 &\nexit 7"), strays);
        assert(awaitOver(w, 3.seconds), "the end waited for the descendant");
        try
        {
            cast(void) w.run(0, mainThread: false);
            assert(0, "a dead worker runs no test");
        }
        catch (WorkerDied e)
            assert(e.outsideCommand && e.msg.canFind("exited with status 7"), e.msg);
    }
}

@("client.output.cutoffStopsTheReader")
@system
unittest
{
    version (Posix)
    {
        import core.thread : Thread;
        import core.time : msecs, MonoTime, seconds;

        // The worker dies leaving a descendant that holds the output pipe
        // open, quiet, for three seconds; after the cutoff (TRP28) the
        // reader must stop rather than wait for it.
        string strays;
        auto w = startScripted(scriptedWorker("cutoff",
            "(sleep 3; echo late >&2) >/dev/null &\nexit 7"), strays);
        assert(awaitOver(w, 10.seconds));
        const deadline = MonoTime.currTime + 500.msecs;
        while (w.outputReader.isRunning && MonoTime.currTime < deadline)
            Thread.sleep(10.msecs);
        assert(!w.outputReader.isRunning, "the output reader outlived the cutoff");
    }
}

@("client.protocolError.stopsTheWorker")
@system
unittest
{
    version (Posix)
    {
        import core.time : MonoTime, seconds;

        // The worker answers its command with a malformed frame and stays up:
        // the runner must stop it (TRP9), and its readers with it, before the
        // runner ends (see `Worker.stop`).
        string strays;
        auto w = startScripted(scriptedWorker("protocolError",
            "read -r command\nprintf '\\036{\"t\":\"result\"}\\n'\nexec sleep 60"), strays);
        try
        {
            cast(void) w.run(0, mainThread: false);
            assert(0, "a malformed frame is a protocol error");
        }
        catch (ProtocolError e)
        {
        }
        assert(w.dead);
        const started = MonoTime.currTime;
        w.stop();
        assert(MonoTime.currTime - started < 10.seconds, "the worker was waited for, not stopped");
        synchronized (w.mutex)
            assert(w.processEnded);
        assert(!w.framesReader.isRunning && !w.outputReader.isRunning);
        w.stop(); // idempotent

        // Likewise one that closes its frames channel and stays up: the
        // frames reader has left its loop, and still ends it.
        auto closed = startScripted(scriptedWorker("protocolErrorThenClosed",
            "read -r command\nprintf '\\036{\"t\":\"result\"}\\n'\nexec 1>&-\nexec sleep 60"), strays);
        try
        {
            cast(void) closed.run(0, mainThread: false);
            assert(0, "a malformed frame is a protocol error");
        }
        catch (ProtocolError e)
        {
        }
        const again = MonoTime.currTime;
        closed.stop();
        assert(MonoTime.currTime - again < 10.seconds, "the closed worker was waited for");
        assert(!closed.framesReader.isRunning && !closed.outputReader.isRunning);
    }
}
