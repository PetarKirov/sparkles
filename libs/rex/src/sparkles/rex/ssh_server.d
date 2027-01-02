/**
A disposable OpenSSH server for tests of SSH connections (`TRX2`).

$(LREF TestSshServer) runs the system's `sshd` as this user on a loopback port, with
keys and a configuration that it makes and removes. It lets in one key, made for it, so
it gives nobody anything; it reads nothing of the user's SSH configuration.
*/
module sparkles.rex.ssh_server;

version (linux)  :

import core.sys.posix.signal : kill, SIGKILL, SIGTERM;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : octal, text, to;
import std.file : exists, mkdir, readText, rmdirRecurse, setAttributes, tempDir, write;
import std.path : buildPath;
import std.process : Config, environment, execute, Pid, spawnProcess, thisProcessID, tryWait, wait;
import std.socket : InternetAddress, TcpSocket;
import std.stdio : File;

/// An SSH server that lets in `clientKey`.
final class TestSshServer
{
    private string _program, _root, _runtime;
    private ushort _port;
    private Pid _pid, _agent;

    /// Why a test that needs it skips where `isAvailable` does not hold.
    enum string skipReason = "needs sshd, ssh, ssh-agent and ssh-keygen on PATH, and a login shell";

    /// Whether the system has what it takes.
    static bool isAvailable() @system
    {
        import core.sys.posix.pwd : getpwuid;
        import core.sys.posix.unistd : access, getuid, X_OK;
        import std.string : fromStringz;

        foreach (name; ["sshd", "ssh", "ssh-agent", "ssh-add", "ssh-keygen"])
            if (findProgram(name) is null)
                return false;
        // `sshd` runs every command with it.
        const me = getpwuid(getuid());
        return me !is null && me.pw_shell !is null && access(me.pw_shell, X_OK) == 0
            && !isNoLogin(me.pw_shell.fromStringz);
    }

    /// Starts a server. What it runs sees `runtime` as `XDG_RUNTIME_DIR`.
    this(string runtime = null) @system
    {
        import core.atomic : atomicOp;

        static shared uint serial;
        _root = buildPath(tempDir, text("rex-sshd-", thisProcessID, '-', atomicOp!"+="(serial, 1)));
        mkdir(_root);
        setAttributes(_root, octal!700);
        scope (failure)
            stop();
        _program = findProgram("sshd");
        _runtime = runtime.length ? runtime : buildPath(_root, "run");
        if (!_runtime.exists)
            mkdir(_runtime);
        makeKey("host");
        makeKey("client");
        makeKey("locked", "open sesame");
        makeKey("stranger");
        write(file("authorized"), readText(file("client.pub")) ~ readText(file("locked.pub")));
        // Another process may take the port in between, so this is tried again.
        foreach (attempt; 0 .. 5)
        {
            auto probe = new TcpSocket;
            probe.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
            _port = (cast(InternetAddress) probe.localAddress).port;
            probe.close();
            if (run())
                return;
        }
        assert(false, "sshd does not start:\n" ~ readText(file("sshd.log")));
    }

    private bool run() @system
    {
        write(file("sshd_config"), text("Port ", _port, "\nListenAddress 127.0.0.1\nHostKey ", file("host"),
            "\nPidFile none\nAuthorizedKeysFile ", file("authorized"), "\nStrictModes no\nUsePAM no\n",
            "PasswordAuthentication no\nKbdInteractiveAuthentication no\nSetEnv XDG_RUNTIME_DIR=", _runtime, "\n"));
        auto log = File(file("sshd.log"), "w");
        _pid = spawnProcess([_program, "-D", "-e", "-f", file("sshd_config")], File("/dev/null", "r"), log, log,
            null, Config.none);
        const deadline = MonoTime.currTime + 10.seconds;
        while (MonoTime.currTime < deadline && !tryWait(_pid).terminated)
        {
            import std.algorithm.searching : canFind;

            if (readText(file("sshd.log")).canFind("Server listening"))
                return true;
            Thread.sleep(5.msecs);
        }
        return false;
    }

    /// Ends the server and its connections, as a machine that goes away.
    void halt() @system
    {
        if (_pid is null)
            return;
        // `sshd` has a process for each connection, which outlives it.
        foreach (child; descendantsOf(_pid.processID))
            kill(child, SIGKILL);
        if (!tryWait(_pid).terminated)
        {
            kill(_pid.processID, SIGKILL);
            cast(void) wait(_pid);
        }
        _pid = null;
    }

    /// Starts it again at the same port.
    void resume() @system
    {
        assert(run(), "sshd does not start:\n" ~ readText(file("sshd.log")));
    }

    /// Gives the host another key, for connections that begin later.
    void changeHostKey() @system
    {
        import std.file : remove;

        halt();
        remove(file("host"));
        remove(file("host.pub"));
        makeKey("host");
        resume();
    }

    /// How many connections are open.
    size_t connections() @system => _pid is null ? 0 : descendantsOf(_pid.processID, 1).length;

    /// How many logins there have been.
    size_t logins() @system
    {
        import std.algorithm.searching : count;

        return readText(file("sshd.log")).count("Accepted publickey");
    }

    ///
    ushort port() const @safe pure nothrow @nogc => _port;

    /// A file in its directory: the keys `client`, `locked` (with the passphrase
    /// `open sesame`) and `stranger`, which the server does not let in.
    string file(string name) const @safe => buildPath(_root, name);

    /// `ssh://` for this user, with `socket` as the path.
    string endpoint(string socket = null) @safe
        => text("ssh://", userName, "@127.0.0.1:", _port, socket);

    /// The login name of this user.
    static string userName() @trusted
    {
        import core.sys.posix.pwd : getpwuid;
        import core.sys.posix.unistd : getuid;
        import std.string : fromStringz;

        return getpwuid(getuid()).pw_name.fromStringz.idup;
    }

    /// The fingerprint of the key `name`, as `ssh-keygen` prints it.
    string fingerprint(string name) @system
    {
        import std.array : split;

        const ran = execute(["ssh-keygen", "-l", "-f", file(name ~ ".pub")]);
        assert(ran.status == 0, ran.output);
        return ran.output.split(' ')[1];
    }

    /// Starts an agent that holds the key `name`. Returns its socket.
    string startAgent(string name) @system
    {
        const socket = file("agent");
        assert(_agent is null);
        _agent = spawnProcess(["ssh-agent", "-D", "-a", socket], File("/dev/null", "r"), File("/dev/null", "w"),
            File("/dev/null", "w"));
        const deadline = MonoTime.currTime + 10.seconds;
        while (!socket.exists && MonoTime.currTime < deadline)
            Thread.sleep(5.msecs);
        const ran = execute(["ssh-add", "-q", file(name)], ["SSH_AUTH_SOCK": socket]);
        assert(ran.status == 0, ran.output);
        return socket;
    }

    private void makeKey(string name, string passphrase = "") @system
    {
        const ran = execute(["ssh-keygen", "-q", "-t", "ed25519", "-N", passphrase, "-C", name, "-f", file(name)]);
        assert(ran.status == 0, ran.output);
    }

    /// Ends everything and removes its directory.
    void stop() @system
    {
        halt();
        if (_agent !is null && !tryWait(_agent).terminated)
        {
            kill(_agent.processID, SIGTERM);
            cast(void) wait(_agent);
        }
        _agent = null;
        if (_root.length && _root.exists)
            rmdirRecurse(_root);
        _root = null;
    }
}

private bool isNoLogin(scope const(char)[] shell) @safe pure
{
    import std.algorithm.searching : canFind, endsWith;

    return shell.canFind("nologin") || shell.endsWith("noshell") || shell.endsWith("/false");
}

private string findProgram(string name) @safe
{
    import std.algorithm.iteration : splitter;

    foreach (folder; environment.get("PATH", "").splitter(':'))
        if (folder.length && buildPath(folder, name).exists)
            return buildPath(folder, name); // `sshd` wants to be started by its full path
    return null;
}

// The processes below `pid`, at most `depth` deep.
private int[] descendantsOf(int pid, uint depth = uint.max) @system
{
    import std.array : split;
    import std.string : strip;

    if (depth == 0)
        return null;
    int[] all;
    try
        foreach (child; readText(text("/proc/", pid, "/task/", pid, "/children")).strip.split(' '))
        {
            all ~= child.to!int;
            all ~= descendantsOf(child.to!int, depth - 1);
        }
    catch (Exception) {} // it ended
    return all;
}
