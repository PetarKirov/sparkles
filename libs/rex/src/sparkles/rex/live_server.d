/**
A real Rex server for opt-in tests (`TRX`), and a relay in front of it that can
break connections.

$(LREF LiveRexServer) runs the server that `SPARKLES_REX_SERVER` names in a
directory of its own, so it neither sees nor touches the user's sessions. A test
skips where there is none ($(LREF LiveRexServer.isAvailable)), and nothing here uses
the network. The server listens on a private Unix socket alone: its TCP listener has no
authentication, and a terminal server on a loopback port would give every local
user a shell. $(LREF RexRelay) adds TCP and TLS, and turns away connections of
other users.

What the tests check on the server goes through the server's own command line
($(LREF LiveRexServer.call)), so a mistake of this library's encoder cannot hide
itself.
*/
module sparkles.rex.live_server;

version (linux)  :

import core.sys.posix.poll : poll, pollfd, POLLERR, POLLHUP, POLLIN;
import core.sys.posix.signal : kill, SIGKILL, SIGTERM;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.conv : text, to;
import std.file : exists, mkdir, readText, rmdirRecurse, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.process : Config, environment, execute, Pid, spawnProcess, thisProcessID, tryWait, wait;
import std.socket : AddressFamily, InternetAddress, Socket, SocketShutdown, SocketType,
    TcpSocket, UnixAddress;
import std.stdio : File;

import sparkles.base.sync : Mutex;
import sparkles.tls.config : TlsServerConfig;
import sparkles.tls.engine : TlsEngine, TlsStep;

/// The commit of the server whose protocol the client follows.
enum string rexReferenceCommit = "be7e4dfeaaa349aba882553a7f6ea50d7ee983e2";

/// The variable that names the server's executable.
enum string rexServerVariable = "SPARKLES_REX_SERVER";

/// A Rex server with no session but those that the test makes.
final class LiveRexServer
{
    private string _program, _root;
    private string[string] _environment;
    private Pid _pid;

    /// Why a test that needs the server skips where `isAvailable` does not hold.
    enum string skipReason = rexServerVariable
        ~ " does not name a Rex server; see docs/specs/terminal/testing.md";

    /// Whether there is a server to start.
    static bool isAvailable() @system => environment.get(rexServerVariable).length != 0;

    /// Starts a server.
    static LiveRexServer start() @system
    {
        const program = environment.get(rexServerVariable);
        assert(program.length, skipReason);
        assert(program.exists, rexServerVariable ~ " names no file: " ~ program);
        auto server = new LiveRexServer;
        scope (failure)
            server.stop();
        server.run(program);
        return server;
    }

    private void run(string program) @system
    {
        _program = program;
        // A socket's path holds 107 bytes, so the name is short.
        foreach (attempt; 0 .. 100)
        {
            static shared uint serial;
            import core.atomic : atomicOp;

            const name = buildPath(tempDir, text("rex-live-", thisProcessID, '-', atomicOp!"+="(serial, 1)));
            if (name.exists)
                continue;
            mkdirPrivate(name);
            _root = name;
            break;
        }
        assert(_root.length, "no directory for the server");
        foreach (folder; ["home", "run", "config", "state", "cache"])
            mkdirPrivate(buildPath(_root, folder));
        const home = buildPath(_root, "home"), state = buildPath(_root, "state");
        // Nothing of the user's environment gets in but where programs are.
        _environment = [
            "HOME": home,
            "PATH": environment.get("PATH", "/usr/bin:/bin"),
            "SHELL": "/bin/sh",
            "TERM": "xterm-256color",
            "XDG_RUNTIME_DIR": buildPath(_root, "run"),
            "XDG_CONFIG_HOME": buildPath(_root, "config"),
            "XDG_STATE_HOME": state,
            "XDG_DATA_HOME": state,
            "XDG_CACHE_HOME": buildPath(_root, "cache"),
            // What a shell would read or write in the real home.
            "ENV": "/dev/null",
            "HISTFILE": "/dev/null",
            "PS1": "$ ",
        ];
        auto log = File(buildPath(_root, "server.log"), "w");
        _pid = spawnProcess([_program, "server", "run", "--restore=false", "--state-dir", state],
            File("/dev/null", "r"), log, log, _environment, Config.newEnv, home);
        const deadline = MonoTime.currTime + 10.seconds;
        while (!socketPath.exists)
        {
            assert(!tryWait(_pid).terminated, "the Rex server ended:\n" ~ readText(buildPath(_root, "server.log")));
            assert(MonoTime.currTime < deadline, "the Rex server did not start in time");
            Thread.sleep(10.msecs);
        }
        const about = call("server.version");
        assert(about["commit"].str == rexReferenceCommit,
            "the live tests are written for Rex " ~ rexReferenceCommit ~ ", not " ~ about["rex_version"].str
            ~ " (" ~ about["commit"].str ~ ")");
    }

    /// Where the server listens.
    string socketPath() const @safe => buildPath(_root, "run", "rex", "server.sock");

    /// For `RexEndpoint.parse`.
    string endpoint() const @safe => "unix://" ~ socketPath;

    /// The directory for files of the test; it goes with the server.
    string home() const @safe => buildPath(_root, "home");

    /// Calls a method with the server's own client and returns the result.
    JSONValue call(string method, JSONValue payload = JSONValue.emptyObject) @system
    {
        string why;
        auto result = tryCall(method, payload, why);
        assert(why is null, method ~ ": " ~ why);
        return result;
    }

    /// The same, where a refusal is an answer.
    JSONValue tryCall(string method, JSONValue payload, out string why) @system
    {
        auto ran = execute([_program, "--autostart=false", "--color=never", "-S", socketPath, "api", "call",
            method, payload.toString], _environment, Config.newEnv | Config.stderrPassThrough, size_t.max, home);
        if (ran.status == 0)
            return parseJSON(ran.output);
        why = "the server refused it: " ~ ran.output;
        return JSONValue.init;
    }

    /// Makes a session with one terminal that runs `/bin/sh`, or `command` instead.
    /// Nobody owns it. Returns the ids of the session and the block.
    LiveSession makeSession(string label = "live", string[] command = null) @system
    {
        JSONValue options = ["shell": JSONValue(command.length ? "none" : "/bin/sh"), "login": JSONValue(false)];
        if (command.length)
            options["command"] = JSONValue(command);
        auto block = JSONValue(["flavor": JSONValue("com.superlogical.terminal.shell"), "options": options]);
        auto made = call("session.create", JSONValue(["label": JSONValue(label),
            "initial_windows": JSONValue([JSONValue(["layout": JSONValue(["block": block])])])]));
        LiveSession session;
        session.id = made["session_id"].str;
        auto view = viewOf(session.id);
        session.window = view["windows"][0]["window_id"].str;
        session.block = view["windows"][0]["layers"][0]["blocks"][0]["block_id"].str;
        return session;
    }

    /// `session.view` as the server's own client sees it. It attaches to every
    /// session and owns nothing.
    JSONValue viewOf(string session) @system
        => call("session.view", JSONValue(["session_id": session]));

    /// The text on a terminal's screen and in its scrollback.
    string screenOf(in LiveSession session) @system
        => call("com.superlogical.terminal.format", JSONValue(["session_id": JSONValue(session.id),
            "block_id": JSONValue(session.block), "args": JSONValue(["unwrap": true])]))["content"].str;

    /// Ends the server and what it started, and removes its directory.
    void stop() @system
    {
        if (_pid !is null && !tryWait(_pid).terminated)
        {
            kill(_pid.processID, SIGTERM);
            const deadline = MonoTime.currTime + 3.seconds;
            while (!tryWait(_pid).terminated && MonoTime.currTime < deadline)
                Thread.sleep(10.msecs);
            if (!tryWait(_pid).terminated)
            {
                kill(_pid.processID, SIGKILL);
                cast(void) wait(_pid);
            }
        }
        _pid = null;
        if (_root.length == 0)
            return;
        endProcessesOf(_root);
        if (_root.exists)
            rmdirRecurse(_root);
        _root = null;
    }
}

/// The ids of a session with one terminal.
struct LiveSession
{
    string id, window, block; ///
}

private void mkdirPrivate(string path) @system
{
    import core.sys.posix.sys.stat : mkdir;
    import std.string : toStringz;

    assert(mkdir(path.toStringz, octal700) == 0, "cannot make " ~ path);
}

private enum octal700 = 448;

// Kills what outlived the server: only processes whose home is in `root`, which
// nobody but this server sets.
private void endProcessesOf(string root) @system
{
    import std.algorithm.searching : canFind;
    import std.ascii : isDigit;
    import std.file : dirEntries, read, SpanMode;
    import std.path : baseName;

    const mark = "HOME=" ~ buildPath(root, "home") ~ "\0";
    foreach (entry; dirEntries("/proc", SpanMode.shallow))
    {
        const name = entry.name.baseName;
        if (!name[0].isDigit)
            continue;
        try
            if ((cast(const(char)[]) read(buildPath(entry.name, "environ"))).canFind(mark))
                kill(name.to!int, SIGKILL);
        catch (Exception) {} // it ended, or belongs to another user
    }
}

/// Which of Rex's connections one is.
enum RexRelayKind : ubyte
{
    other,   ///
    control, /// `/api/control`
    data,    /// `/api/data`
}

/**
Forwards TCP connections, or TLS ones, to a server's Unix socket.

It breaks connections as a network does: without a goodbye, and the two kinds
apart. Connections from another user are closed.
*/
final class RexRelay
{
    private TcpSocket _listener;
    private Thread _thread;
    private string _socketPath;
    private TlsServerConfig _tls;
    private Mutex _lock;
    private Link[] _links;
    private uint[RexRelayKind.max + 1] _opened;
    private bool _isEnding, _refuses;
    private bool[RexRelayKind.max + 1] _stalls;
    private ushort _port;

    /// Relays to the server that listens at `socketPath`; with `tls`, as a server with
    /// those credentials.
    this(string socketPath, TlsServerConfig tls = TlsServerConfig.init) @system
    {
        _socketPath = socketPath;
        _tls = tls;
        _listener = new TcpSocket;
        _listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        _listener.listen(16);
        _port = (cast(InternetAddress) _listener.localAddress).port;
        _thread = new Thread(&accept);
        _thread.isDaemon = true;
        _thread.start();
    }

    ///
    ushort port() const @safe => _port;

    /// How many connections of `kind` have begun.
    uint opened(RexRelayKind kind) @system
    {
        auto g = _lock.guard();
        return _opened[kind];
    }

    /// Breaks the connections of `kind`. Returns how many there were.
    uint drop(RexRelayKind kind) @system
    {
        auto g = _lock.guard();
        uint n;
        foreach (link; _links)
            if (link.kind == kind && !link.isOver)
            {
                link.cut();
                ++n;
            }
        return n;
    }

    /// While `refuses`, new connections are closed at once.
    void refuse(bool refuses) @system
    {
        auto g = _lock.guard();
        _refuses = refuses;
    }

    /// While `stalls`, nothing of what the client sends on `kind` is read.
    void stall(RexRelayKind kind, bool stalls) @system
    {
        auto g = _lock.guard();
        _stalls[kind] = stalls;
    }

    private bool isStalled(RexRelayKind kind) @system
    {
        auto g = _lock.guard();
        return _stalls[kind];
    }

    /// Ends the relay and every connection.
    void stop() @system
    {
        {
            auto g = _lock.guard();
            if (_isEnding)
                return;
            _isEnding = true;
            foreach (link; _links)
                link.cut();
        }
        _thread.join();
        _listener.close();
        foreach (link; _links)
            link.thread.join();
    }

    private void accept() @system
    {
        for (;;)
        {
            auto room = pollfd(_listener.handle, POLLIN);
            const ready = poll(&room, 1, 20);
            auto g = _lock.guard();
            if (_isEnding)
                return;
            if (ready <= 0)
                continue;
            auto front = _listener.accept();
            if (_refuses || !isOwnPeer((cast(InternetAddress) front.remoteAddress).port, _port))
            {
                front.close();
                continue;
            }
            auto link = new Link(this, front);
            _links ~= link;
            link.thread.start();
        }
    }

    private static final class Link
    {
        RexRelay relay;
        Socket front, back;
        Thread thread;
        RexRelayKind kind;
        bool isOver;

        this(RexRelay relay, Socket front) @system
        {
            this.relay = relay;
            this.front = front;
            back = new Socket(AddressFamily.UNIX, SocketType.STREAM);
            thread = new Thread(&run);
            thread.isDaemon = true;
        }

        // With the relay's lock. The thread of the link closes the sockets.
        void cut() @system
        {
            if (isOver)
                return;
            front.shutdown(SocketShutdown.BOTH);
            back.shutdown(SocketShutdown.BOTH);
        }

        private void run() @system
        {
            scope (exit)
            {
                auto g = relay._lock.guard();
                isOver = true;
                front.close();
                back.close();
            }
            try
            {
                back.connect(new UnixAddress(relay._socketPath));
                relay._tls.isSet ? forwardTls() : forward();
            }
            catch (Exception) {} // the connection is over
        }

        // The first bytes of a connection say what it is.
        private void classify(scope const(ubyte)[] request) @system
        {
            import std.algorithm.searching : startsWith;

            if (kind != RexRelayKind.other)
                return;
            const head = cast(const(char)[]) request;
            const which = head.startsWith("GET /api/control ") ? RexRelayKind.control
                : head.startsWith("GET /api/data ") ? RexRelayKind.data : RexRelayKind.other;
            auto g = relay._lock.guard();
            kind = which;
            ++relay._opened[which];
        }

        // Waits until one of the sockets can be read; false at the end.
        private bool await(out bool frontReady, out bool backReady) @system
        {
            const isStalled = relay.isStalled(kind);
            pollfd[2] both = [pollfd(isStalled ? -1 : front.handle, POLLIN), pollfd(back.handle, POLLIN)];
            // The collector's signals interrupt the wait.
            if (poll(both.ptr, 2, 20) < 0)
                both[0].revents = both[1].revents = 0;
            enum some = POLLIN | POLLHUP | POLLERR;
            frontReady = (both[0].revents & some) != 0;
            backReady = (both[1].revents & some) != 0;
            auto g = relay._lock.guard();
            return !relay._isEnding;
        }

        private void forward() @system
        {
            auto room = new ubyte[65_536];
            bool fromFront, fromBack;
            while (await(fromFront, fromBack))
            {
                if (fromFront)
                {
                    const n = front.receive(room);
                    if (n <= 0)
                        return;
                    classify(room[0 .. n]);
                    sendAll(back, room[0 .. n]);
                }
                if (fromBack)
                {
                    const n = back.receive(room);
                    if (n <= 0)
                        return;
                    sendAll(front, room[0 .. n]);
                }
            }
        }

        private void forwardTls() @system
        {
            import core.lifetime : move;

            auto made = TlsEngine.server(relay._tls);
            assert(made.hasValue);
            auto engine = move(made.value);
            auto room = new ubyte[65_536], plain = new ubyte[65_536];

            void flush()
            {
                while (const n = engine.drain(room))
                    sendAll(front, room[0 .. n]);
            }

            bool receive()
            {
                const n = front.receive(room[0 .. 8192]);
                if (n <= 0)
                    return false;
                const taken = engine.feed(room[0 .. n]);
                assert(taken == n, "the TLS engine has no room");
                return true;
            }

            for (;;)
            {
                const step = engine.handshake();
                flush();
                if (step == TlsStep.done)
                    break;
                if (step == TlsStep.failed || step == TlsStep.wantInput && !receive())
                    return;
            }
            bool fromFront, fromBack;
            for (;;)
            {
                // What came with the handshake, or is left of the last record.
                for (;;)
                {
                    size_t n;
                    const step = engine.read(plain, n);
                    if (n)
                    {
                        classify(plain[0 .. n]);
                        sendAll(back, plain[0 .. n]);
                    }
                    flush();
                    if (step == TlsStep.closed || step == TlsStep.failed || step == TlsStep.truncated)
                        return;
                    if (step == TlsStep.wantInput)
                        break;
                }
                if (!await(fromFront, fromBack) || fromFront && !receive())
                    return;
                if (!fromBack)
                    continue;
                const got = back.receive(plain[0 .. 16_384]);
                if (got <= 0)
                    return;
                for (auto rest = plain[0 .. got]; rest.length;)
                {
                    size_t n;
                    const step = engine.write(rest, n);
                    if (step == TlsStep.failed || step == TlsStep.closed)
                        return;
                    rest = rest[n .. $];
                    flush();
                }
            }
        }
    }
}

private void sendAll(Socket to, scope const(ubyte)[] bytes) @system
{
    while (bytes.length)
    {
        const n = to.send(bytes);
        if (n <= 0)
            throw new Exception("the connection is over");
        bytes = bytes[n .. $];
    }
}

// Whether the connection from `peer` to `port` on the loopback interface belongs to
// this process's user.
private bool isOwnPeer(ushort peer, ushort port) @system
{
    import core.sys.posix.unistd : getuid;
    import std.algorithm.iteration : splitter;
    import std.array : array;
    import std.format : format;
    import std.string : lineSplitter;

    const from = format!"0100007F:%04X"(peer), to = format!"0100007F:%04X"(port);
    foreach (line; readText("/proc/net/tcp").lineSplitter)
    {
        auto fields = line.splitter.array;
        if (fields.length > 7 && fields[1] == from && fields[2] == to)
            return fields[7].to!uint == getuid;
    }
    return false;
}
