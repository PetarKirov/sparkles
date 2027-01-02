/**
Rex servers behind SSH (`TRX2`).

The system's OpenSSH client makes the connection, so its configuration, agents,
security keys and jump hosts work as they do in a shell. One `ssh` process for each
host forwards the server's Unix socket to a socket of our own, in a directory that
only this user may enter; the control connection, the terminals, the catalog and the
host test all go through it, after one login.

What `ssh` is never left to decide is whom it talks to. $(LREF reachOverSsh) first
learns the key that the host offers, in a handshake without a login, then compares it
with the pin or has the user approve it, and only then logs in, with that key as the
only one `ssh` accepts.

`ssh` has no terminal here. What it wants to know, such as a passphrase, it asks
through a helper script, and $(LREF RexSshDesk) brings the question to the user.
Secrets go through a pipe: never into arguments, the environment, a file or a log.
*/
module sparkles.rex.ssh;

import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.searching : canFind, startsWith;
import std.conv : text;

import sparkles.base.sync : AutoResetEvent, Mutex;

import sparkles.rex.endpoint : RexEndpoint, RexScheme;
import sparkles.rex.errors : RexError, RexErrorKind, RexResult, rexFail;
import sparkles.rex.loop : RexClient;

version (Android) {}
else version (Posix)
    version = HasSsh;

/// How to log in to a host, beside its address.
struct RexSshAccess
{
    string hostId;   /// keys the stored secrets; without it nothing is stored
    string label;    /// what the user calls the host
    string user;     /// the login name when the address has none; empty leaves it to `ssh`
    string key;      /// a key file, or the `SHA256:…` fingerprint of a key in the agent
    string hostKey;  /// the pinned `SHA256:…` fingerprint; empty asks the user
    string agent;    /// the agent's socket; empty leaves it to `ssh`
    string config;   /// another `ssh_config`, or `none`; empty reads the user's
    bool isQuiet;    /// fails where the user would have to be asked
}

/// Where secrets are kept: the platform's own store.
interface RexSecretStore
{
    /// The secret that answers `prompt` for this host, or null. Runs in a fiber, which
    /// it may make wait. `mayAsk`: the store may ask the user to unlock it.
    string find(string hostId, string prompt, bool mayAsk) @system;
    /// Keeps a secret. Runs in a fiber. Returns what went wrong, or null.
    string save(string hostId, string prompt, string secret) @system;
    /// Drops what it holds for this host. Returns at once, on any thread.
    void forget(string hostId) @system;
}

/// What the user says to a $(LREF RexSshQuestion).
struct RexSshAnswer
{
    bool isAccepted;
    string secret;
    bool isKept; /// the secret goes to the store once it has worked
}

/// Something that only the user can decide or knows.
final class RexSshQuestion
{
    /// What is asked.
    enum Kind : ubyte
    {
        hostKey, /// whether the host with this fingerprint is the right one
        secret,  /// a passphrase, a password or a PIN
        touch,   /// nothing: `ssh` waits until a security key is touched
    }

    Kind kind;          ///
    string hostId;      /// as in the host's $(LREF RexSshAccess)
    string host;        /// what the user calls it
    string address;     /// `ssh://…`
    string keyType;     /// `hostKey`: such as `ssh-ed25519`
    string fingerprint; /// `hostKey`: `SHA256:…`
    string prompt;      /// `ssh`'s words, without control characters
    bool mayKeep;       /// `secret`: whether the store would take it
    bool isRepeated;    /// `secret`: the last one was wrong

    private Mutex lock;
    private RexSshAnswer given;
    private bool _isOver, hasAnswer;
    private AutoResetEvent answered;

    /// Answers it. Only the first answer counts. Callable from any thread.
    void answer(RexSshAnswer a) @system
    {
        {
            auto g = lock.guard();
            if (_isOver)
                return;
            _isOver = hasAnswer = true;
            given = a;
        }
        answered.set();
    }

    /// Whether it needs no answer any more: it has one, or the connection ended.
    bool isOver() @system
    {
        auto g = lock.guard();
        return _isOver;
    }

    private void withdraw() @system
    {
        auto g = lock.guard();
        _isOver = true;
    }
}

/// Where the questions of SSH connections wait for the user, and what was decided.
final class RexSshDesk
{
    /// The platform's store; null when there is none.
    RexSecretStore store;
    /// How long a connection that nobody uses stays: longer than a reconnect takes, so
    /// that this does not ask again.
    Duration linger = 15.seconds;

    private Mutex lock;
    private RexSshQuestion[] questions;
    private void delegate() nothrow onQuestion;
    private string[string] trusted; // the key that a host was approved with in this run, by address

    /// Calls `wake` after each question and each withdrawal, on another thread.
    void wakes(void delegate() nothrow wake) @system
    {
        auto g = lock.guard();
        onQuestion = wake;
    }

    /// Takes the questions that came since the last call.
    RexSshQuestion[] take() @system
    {
        auto g = lock.guard();
        auto out_ = questions;
        questions = null;
        return out_;
    }

    /// Forgets that the host at `endpoint` was approved, so the next connection asks.
    void distrust(const ref RexEndpoint endpoint) @system
    {
        auto g = lock.guard();
        trusted.remove(machineOf(endpoint));
    }

    private void put(RexSshQuestion q) @system
    {
        {
            auto g = lock.guard();
            questions ~= q;
        }
        wake();
    }

    private void wake() @system
    {
        void delegate() nothrow notify;
        {
            auto g = lock.guard();
            notify = onQuestion;
        }
        if (notify !is null)
            notify();
    }

    private string trustedKey(string machine) @system
    {
        auto g = lock.guard();
        return trusted.get(machine, null);
    }

    private void trust(string machine, string key) @system
    {
        auto g = lock.guard();
        trusted[machine] = key;
    }
}

/// A share in a host's SSH connection, which ends some time after its last one.
struct RexSshLease
{
    version (HasSsh)
    {
        private Forward forward;
        private bool mayAsk;
    }

    @disable this(this);

    /// Gives it back.
    void release() @system
    {
        version (HasSsh)
        {
            if (forward !is null)
                forward.leave(mayAsk);
            forward = null;
        }
    }
}

/**
Connects to the host of `endpoint`, or joins the connection there is, and takes a share
in it. Runs in a fiber of the client's loop. It may take as long as the user does; the
caller's cancellation ends it.

$(LREF forwardedSocket) is where the server is after that. Without a `desk` nobody is asked.
*/
RexError reachOverSsh(ref RexClient client, const ref RexEndpoint endpoint, int timeoutMs, RexSshDesk desk,
    ref RexSshLease lease) @system
in (endpoint.scheme == RexScheme.ssh)
{
    version (HasSsh)
        return Forward.reach(client, endpoint, timeoutMs, desk, lease);
    else version (Android)
        return RexError(RexErrorKind.denied,
            "this app has no SSH client; forward the Rex socket in a terminal, or use a ws:// or wss:// address");
    else
        return RexError(RexErrorKind.denied, "SSH is not supported on this system");
}

/// The local socket that leads to the server of `endpoint`, or null when no SSH
/// connection to it is up.
string forwardedSocket(const ref RexEndpoint endpoint) @system
{
    version (HasSsh)
        if (auto found = idOf(endpoint) in forwards)
            if (found.isUp)
                return found.socketPath;
    return null;
}

// ─── What is decided without `ssh` ──────────────────────────────────────────

/// Why `endpoint` cannot be given to `ssh`, or null.
string sshProblem(const ref RexEndpoint endpoint) @safe pure
{
    import std.algorithm.searching : all;
    import std.ascii : isAlphaNum;

    static bool isPlain(string s, string also)
        => s.length && s[0] != '-' && s.all!(c => c.isAlphaNum || also.canFind(c));

    const user = loginOf(endpoint);
    // ssh_config may put both into a command line of its own (ProxyCommand).
    if (!isPlain(endpoint.host, "._:%-"))
        return "the SSH host name holds characters that are not allowed";
    if (user.length && !isPlain(user, "._@+\\-"))
        return "the SSH login name holds characters that are not allowed";
    if (endpoint.socketPath.length)
        if (const why = socketProblem(endpoint.socketPath))
            return why;
    const pin = endpoint.ssh.hostKey;
    if (pin.length && !isFingerprint(pin))
        return "the pinned SSH host key is not a SHA256:… fingerprint";
    return null;
}

///
@("rex.ssh.sshProblem.refusesWhatSshCouldMisread")
@safe unittest
{
    static string check(string address, RexSshAccess access = RexSshAccess.init)
    {
        auto parsed = RexEndpoint.parse(address);
        if (parsed.hasError)
            return parsed.error.message;
        auto e = parsed.value;
        e.ssh = access;
        return sshProblem(e);
    }

    assert(check("ssh://dev@box.example:2222/run/rex.sock") is null);
    assert(check("ssh://[fe80::1%eth0]") is null);
    assert(check("ssh://-oProxyCommand=x") !is null);
    assert(check("ssh://$(id)") !is null);
    assert(check("ssh://box", RexSshAccess(user: "-F")) !is null);
    assert(check("ssh://box", RexSshAccess(user: "a;b")) !is null);
    assert(check("ssh://box", RexSshAccess(hostKey: "MD5:12:34")) !is null);
    assert(check("ssh://box/a${HOME}") !is null, "ssh would expand it");
}

private string socketProblem(in char[] path) @safe pure
{
    import std.algorithm.searching : any;
    import std.ascii : isControl;

    if (path.length == 0 || path[0] != '/')
        return "the path of the Rex socket is not absolute";
    if (path.length > 107)
        return "the path of the Rex socket is too long";
    if (path.any!isControl || path.canFind("${"))
        return "the path of the Rex socket holds characters that are not allowed";
    return null;
}

private bool isFingerprint(in char[] s) @safe pure
{
    import std.algorithm.searching : all;
    import std.ascii : isAlphaNum;

    return s.length == 7 + 43 && s.startsWith("SHA256:") && s[7 .. $].all!(c => c.isAlphaNum || c == '+' || c == '/');
}

private string loginOf(const ref RexEndpoint endpoint) @safe pure nothrow @nogc
    => endpoint.user.length ? endpoint.user : endpoint.ssh.user;

// Which machine, for what was approved.
private string machineOf(const ref RexEndpoint endpoint) @safe pure
    => text(endpoint.host, ' ', endpoint.port);

// Which connections may be shared. The pin is not part of it: it is compared.
private string idOf(const ref RexEndpoint endpoint) @safe pure
    => text(machineOf(endpoint), '\0', loginOf(endpoint), '\0', endpoint.socketPath, '\0',
        endpoint.ssh.key, '\0', endpoint.ssh.agent, '\0', endpoint.ssh.config);

/// A public key as `ssh` writes it, `type base64`, and its fingerprint.
package struct SshPublicKey
{
    string type, blob, fingerprint;

    /// Reads `type base64 …`. Without a fingerprint it is not one.
    static SshPublicKey parse(scope const(char)[] line) @safe
    {
        import std.array : split;
        import std.base64 : Base64, Base64Exception;
        import std.digest.sha : sha256Of;

        SshPublicKey key;
        const fields = line.idup.split;
        if (fields.length < 2)
            return key;
        key.type = fields[0];
        key.blob = fields[1];
        try
        {
            const hash = sha256Of(Base64.decode(key.blob));
            key.fingerprint = "SHA256:" ~ Base64.encode(hash[])[0 .. 43].idup;
        }
        catch (Base64Exception)
            key.fingerprint = null;
        return key;
    }
}

///
@("rex.ssh.publicKey.fingerprintIsTheOneOfSshKeygen")
@safe unittest
{
    const key = SshPublicKey.parse(
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIITJ34PvZzvmWQvo7baIu2kKXZl6RWGTjzrEFfYtgjPG a comment\n");
    assert(key.type == "ssh-ed25519");
    assert(key.fingerprint == "SHA256:Prd2pWin5M2wbiVfOGzTgZ0c4PzpGRhg9a4Xte0jvA0", key.fingerprint);
    assert(isFingerprint(key.fingerprint));
    assert(SshPublicKey.parse("nonsense").fingerprint is null);
    assert(SshPublicKey.parse("ssh-rsa !!!").fingerprint is null);
    assert(SshPublicKey.parse("").fingerprint is null);
}

/// What `ssh` wants to know.
package enum SshPrompt : ubyte
{
    secret,         /// a secret for this one time
    keepableSecret, /// one that stays the same
    touch,          /// a touch of a security key
    unknownHost,    /// whether to trust a host on the way
}

/// Reads a prompt of `ssh`; `hint` is its `SSH_ASKPASS_PROMPT`.
package SshPrompt classify(scope const(char)[] hint, scope const(char)[] prompt) @safe pure nothrow @nogc
{
    import std.algorithm.searching : endsWith;

    if (hint == "none")
        return SshPrompt.touch;
    if (hint == "confirm" || prompt.canFind("(yes/no"))
        return SshPrompt.unknownHost;
    // What a server asks is `(user@host) …`, so it cannot pose as the first of these.
    return prompt.startsWith("Enter passphrase for key ") || prompt.endsWith("'s password: ")
        ? SshPrompt.keepableSecret : SshPrompt.secret;
}

///
@("rex.ssh.classify")
@safe pure nothrow @nogc unittest
{
    assert(classify("", "Enter passphrase for key '/home/me/.ssh/id': ") == SshPrompt.keepableSecret);
    assert(classify("", "me@box's password: ") == SshPrompt.keepableSecret);
    assert(classify("", "(me@box) Enter passphrase for key '/home/me/.ssh/id': ") == SshPrompt.secret);
    assert(classify("", "(me@box) Verification code: ") == SshPrompt.secret);
    assert(classify("none", "Confirm user presence for key ED25519-SK SHA256:x") == SshPrompt.touch);
    assert(classify("", "Are you sure you want to continue connecting (yes/no/[fingerprint])? ")
        == SshPrompt.unknownHost);
}

// `s` for people: one line, without control characters.
private string shown(scope const(char)[] s) @safe pure
{
    import std.algorithm.iteration : filter, map;
    import std.array : array;
    import std.conv : to;
    import std.range : take;
    import std.string : strip;
    import std.uni : isControl;
    import std.utf : byUTF, replacementDchar;

    return s.byUTF!dchar.map!(c => c == '\n' ? ' ' : c).filter!(c => !c.isControl).take(300).array.to!string.strip;
}

/// The failure behind what `ssh` wrote as it ended.
package RexError sshFailure(const(char)[] said, string address) @safe pure
{
    import std.algorithm.iteration : splitter;
    import std.string : strip;

    if (said.canFind("Host key verification failed") || said.canFind("HOST IDENTIFICATION HAS CHANGED"))
        return RexError(RexErrorKind.denied,
            "the SSH host key of " ~ address ~ " is not the approved one; the connection was refused");
    string last;
    foreach (line; said.splitter('\n'))
        if (line.strip.length)
            last = shown(line);
    if (said.canFind(": Permission denied ("))
        return RexError(RexErrorKind.denied, "SSH login failed: " ~ last);
    return RexError(RexErrorKind.transport,
        last.length ? "SSH: " ~ last : "the SSH connection to " ~ address ~ " ended");
}

///
@("rex.ssh.sshFailure")
@safe pure unittest
{
    assert(sshFailure("me@box: Permission denied (publickey).\r\n", "ssh://box")
        == RexError(RexErrorKind.denied, "SSH login failed: me@box: Permission denied (publickey)."));
    assert(sshFailure("@@@\nHost key verification failed.\n", "ssh://box").kind == RexErrorKind.denied);
    assert(sshFailure("ssh: connect to host box port 22: Connection refused\n", "ssh://box")
        == RexError(RexErrorKind.transport, "SSH: ssh: connect to host box port 22: Connection refused"));
    assert(sshFailure("\x1b[31mred\n", "ssh://box").message == "SSH: [31mred");
    assert(sshFailure("", "ssh://box").message == "the SSH connection to ssh://box ended");
}

// `path` for the second half of `-L`, which splits at colons and expands `%`.
private string forwardedPath(string path) @safe pure
{
    import std.array : replace;

    return path.replace(`\`, `\\`).replace(":", `\:`).replace("%", "%%");
}

version (HasSsh)  :

import core.lifetime : move;

import sparkles.base.buffer : SharedBuffer;
import sparkles.base.sync : ManualResetEvent, WaitStatus;
import sparkles.event_horizon.io : read;
import sparkles.event_horizon.live : ChildProcess, spawnProcess, wait;
import sparkles.event_horizon.proc : EnvironmentChange, ProcessConfig, StdioMode, StdioSpec;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.scope_ : withGrace;
import sparkles.event_horizon.sys.descriptor : BorrowedFd, OwnedFd;

import sparkles.rex.loop : deadlineIn, inScope;

// How long a login may take after the connection, apart from the user's time: a
// hardware key in the agent waits for its touch without telling us.
private enum Duration loginTime = 60.seconds;

// The connections of this thread, which is the loop's.
private Forward[string] forwards;
// Where a connection without questions failed for want of an answer. It is not tried
// again until the user has made one.
private bool[string] needsUser;

// What runs on the host. It writes where the server's socket is, and stays until we
// are gone: then its input ends, and with it the connection. It uses nothing but what
// every shell has built in, except for `id`.
private enum string findCommand = `sh -c 'for s in `
    ~ `"${XDG_RUNTIME_DIR:-/run/user/$(id -u 2>/dev/null)}/rex/server.sock" `
    ~ `"$HOME/Library/Application Support/rex/server.sock"; do `
    ~ `if [ -S "$s" ]; then printf "rex-socket %s\n" "$s"; break; fi; done; `
    ~ `printf "rex-ready\n"; while read -r _; do :; done'`;
private enum string stayCommand = `sh -c 'printf "rex-ready\n"; while read -r _; do :; done'`;

// The program that `ssh` starts to ask something. `ask` and `answer` are pipes beside it.
private enum string askScript = `#!/bin/sh
d=${0%/*}
printf '%s\n%s\0' "${SSH_ASKPASS_PROMPT-}" "$1" >"$d/ask" || exit 1
IFS= read -r a <"$d/answer" || exit 1
case $a in
    y*) printf '%s\n' "${a#y}" ;;
    *) exit 1 ;;
esac
`;

// What every run is told, whatever ssh_config says. `known` holds the one key that is
// accepted under the name `rex`.
private string[] commonArguments(const ref RexEndpoint endpoint, string dir, string known, int timeoutMs)
    @safe pure
{
    string[] args = ["ssh"];
    if (endpoint.ssh.config.length)
        args ~= ["-F", endpoint.ssh.config];
    args ~= ["-a", "-x", "-T"];
    foreach (option; [
            "HostKeyAlias=rex", "UserKnownHostsFile=" ~ dir ~ "/" ~ known, "GlobalKnownHostsFile=/dev/null",
            "KnownHostsCommand=none", "VerifyHostKeyDNS=no", "UpdateHostKeys=no", "CheckHostIP=no",
            "HashKnownHosts=no", "NoHostAuthenticationForLocalhost=no", "ClearAllForwardings=yes",
            "Tunnel=no", "PermitLocalCommand=no", "RemoteCommand=none", "SessionType=default",
            "ForkAfterAuthentication=no", "StdinNull=no", "ControlPersist=no",
            "LogLevel=ERROR", "ConnectionAttempts=1", "ServerAliveInterval=10", "ServerAliveCountMax=3",
            text("ConnectTimeout=", (timeoutMs + 999) / 1000)])
        args ~= ["-o", option];
    if (endpoint.explicitPort)
        args ~= ["-p", text(endpoint.port)];
    if (loginOf(endpoint).length)
        args ~= ["-l", loginOf(endpoint)];
    return args;
}

@("rex.ssh.arguments.nothingIsAcceptedUnseenAndNothingIsSecret")
@safe unittest
{
    auto e = RexEndpoint.parse("ssh://dev@Box.Example:2222/run/rex.sock").value;
    const args = commonArguments(e, "/run/x", "known", 1500);
    assert(args[0] == "ssh" && args.canFind("UserKnownHostsFile=/run/x/known"));
    assert(args[$ - 4 .. $] == ["-p", "2222", "-l", "dev"]);
    assert(args.canFind("ConnectTimeout=2"));
    assert(args.canFind("NoHostAuthenticationForLocalhost=no"), "ssh_config must not skip the check");
    assert(forwardedPath("/a b/c:d%e\\f") == `/a b/c\:d%%e\\f`);
}

private final class Forward
{
    private string id, machine, address;
    private const RexEndpoint endpoint;
    private RexSshDesk desk;
    private uint users, askers; // who uses it, and who of them may ask the user
    private bool lacksUser;     // it ended because nobody of them may
    private int timeoutMs;
    private RexClient* client;
    private string dir, socketPath, fingerprint;
    private bool isUp;
    private RexError why; // once it is settled and not up
    private ManualResetEvent settled;

    // The run of `ssh` that goes on.
    private AutoResetEvent progress; // something below, or the users, changed
    private bool isReady, hasEnded, isAsking, isRefused;
    private string remoteSocket;
    private char[] said;  // the end of what it wrote to its error output
    private ManualResetEvent saidAll;
    private OwnedFd askFd, answerFd;
    private RexSshQuestion open;
    private uint[string] timesAsked;
    private string[string] toKeep;

    private this(ref RexClient client, string id, const ref RexEndpoint endpoint, int timeoutMs, RexSshDesk desk)
        @system
    {
        this.client = &client;
        this.id = id;
        this.endpoint = endpoint;
        this.timeoutMs = timeoutMs > 0 ? timeoutMs : 8000;
        machine = machineOf(endpoint);
        address = endpoint.toString;
        this.desk = desk;
    }

    static RexError reach(ref RexClient client, const ref RexEndpoint endpoint, int timeoutMs, RexSshDesk desk,
        ref RexSshLease lease) @system
    {
        if (const problem = sshProblem(endpoint))
            return RexError(RexErrorKind.config, problem);
        const id = idOf(endpoint);
        const isQuiet = endpoint.ssh.isQuiet || desk is null;
        for (;;)
        {
            auto found = id in forwards;
            auto f = found ? *found : null;
            if (f is null)
            {
                if (isQuiet && id in needsUser)
                    return wantsUser(endpoint);
                f = new Forward(client, id, endpoint, timeoutMs, desk);
                if (!client.lifetime.trySpawn(&f.run))
                    return RexError(RexErrorKind.unavailable, "too many Rex connections");
                forwards[id] = f;
            }
            if (!isQuiet)
            {
                f.desk = desk;
                f.askers++;
            }
            f.users++;
            if (f.settled.waitUntil(MonoTime.max, true) != WaitStatus.ok)
            {
                f.leave(!isQuiet);
                return RexError(RexErrorKind.cancelled, "the operation was given up");
            }
            if (f.isUp)
            {
                const pin = endpoint.ssh.hostKey;
                if (pin.length && pin != f.fingerprint)
                {
                    f.leave(!isQuiet);
                    return changedKey(endpoint, f.fingerprint);
                }
                lease.forward = f;
                lease.mayAsk = !isQuiet;
                return RexError.init;
            }
            const why = f.why;
            f.leave(!isQuiet);
            // It had given up asking when we came.
            if (!isQuiet && f.lacksUser)
                continue;
            return why;
        }
    }

    void leave(bool mayAsk) @system
    {
        users--;
        askers -= mayAsk;
        if (!askers && open !is null)
            open.answered.set(); // whoever waits for it looks again
        progress.set();
    }

    private bool isQuiet() const @safe pure nothrow @nogc => askers == 0;

    private static RexError wantsUser(const ref RexEndpoint endpoint) @safe
        => RexError(RexErrorKind.denied, "SSH needs an answer; open " ~ endpoint.toString ~ " to give it");

    private static RexError changedKey(const ref RexEndpoint endpoint, string offered) @safe
        => RexError(RexErrorKind.denied, text("the SSH host key of ", endpoint, " is ", offered,
            " and not the pinned ", endpoint.ssh.hostKey, "; the connection was refused"));

    // The fiber: from the first handshake until nobody needs the connection.
    private void run() @system
    {
        scope (exit)
        {
            isUp = false;
            if (forwards.get(id, null) is this)
                forwards.remove(id);
            withdraw();
            askFd.close();
            answerFd.close();
            removeDirectory();
            if (why == RexError.init)
                why = RexError(RexErrorKind.transport, "the SSH connection ended");
            settled.set();
        }
        why = prepare();
        if (why != RexError.init)
            return;
        auto key = agree();
        if (key.hasError)
        {
            why = key.error;
            return;
        }
        fingerprint = key.value.fingerprint;
        why = logIn(key.value);
    }

    private RexError prepare() @system
    {
        import std.file : setAttributes, write;
        import std.conv : octal;

        try
        {
            dir = makeDirectory();
            write(dir ~ "/askpass", askScript);
            setAttributes(dir ~ "/askpass", octal!700);
        }
        catch (Exception e)
            return RexError(RexErrorKind.unavailable, "no directory for the SSH connection: " ~ shown(e.msg));
        askFd = makePipe(dir ~ "/ask");
        answerFd = makePipe(dir ~ "/answer");
        if (!askFd.borrowFd.valid || !answerFd.borrowFd.valid)
            return RexError(RexErrorKind.unavailable, "no pipes for the SSH connection");
        return RexError.init;
    }

    // The host's key, once it is known to be the right one.
    private RexResult!SshPublicKey agree() @system
    {
        const pin = endpoint.ssh.hostKey;
        if (desk !is null)
        {
            auto before = SshPublicKey.parse(desk.trustedKey(machine));
            if (before.fingerprint.length && (!pin.length || pin == before.fingerprint))
                return RexResult!SshPublicKey(before);
        }
        if (!pin.length && isQuiet)
            return rexFail!SshPublicKey(missAnswer().kind, missAnswer().message);

        // Nobody logs in here, and the file is empty before, so this accepts nothing: it
        // only writes down what the host offers.
        auto args = commonArguments(endpoint, dir, "offered", timeoutMs)
            ~ ["-o", "StrictHostKeyChecking=accept-new", "-o", "BatchMode=yes",
                "-o", "PreferredAuthentications=none", "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "--", endpoint.host, "exit 0"];
        const failure = converse(args, (timeoutMs + 2000).msecs, null);
        SshPublicKey key;
        try
        {
            import std.file : exists, readText;

            if (exists(dir ~ "/offered"))
            {
                const line = readText(dir ~ "/offered");
                if (line.startsWith("rex "))
                    key = SshPublicKey.parse(line[4 .. $]);
            }
        }
        catch (Exception)
            key = SshPublicKey.init;
        if (!key.fingerprint.length)
            return rexFail!SshPublicKey(failure == RexError.init ? RexErrorKind.transport : failure.kind,
                failure == RexError.init ? "SSH: the host showed no key" : failure.message);

        if (pin.length)
        {
            if (pin != key.fingerprint)
            {
                const changed = changedKey(endpoint, key.fingerprint);
                return rexFail!SshPublicKey(changed.kind, changed.message);
            }
        }
        else
        {
            auto q = question(RexSshQuestion.Kind.hostKey);
            q.keyType = shown(key.type);
            q.fingerprint = key.fingerprint;
            RexSshAnswer a;
            if (!askUser(q, a))
                return rexFail!SshPublicKey(missAnswer().kind, missAnswer().message);
            if (!a.isAccepted)
                return rexFail!SshPublicKey(RexErrorKind.denied, "the SSH host key was not approved");
        }
        if (desk !is null)
            desk.trust(machine, key.type ~ " " ~ key.blob);
        return RexResult!SshPublicKey(key);
    }

    private RexError logIn(SshPublicKey key) @system
    {
        import std.file : write;

        try
            write(dir ~ "/known", "rex " ~ key.type ~ " " ~ key.blob ~ "\n");
        catch (Exception e)
            return RexError(RexErrorKind.unavailable, "no directory for the SSH connection: " ~ shown(e.msg));
        auto args = commonArguments(endpoint, dir, "known", timeoutMs)
            ~ ["-o", "StrictHostKeyChecking=yes", "-o", "BatchMode=no", "-o", "ControlMaster=yes",
                "-o", "ControlPath=" ~ dir ~ "/ctl"];
        if (endpoint.ssh.agent.length)
            args ~= ["-o", "IdentityAgent=SSH_AUTH_SOCK"]; // the variable, which takes any path
        if (endpoint.ssh.key.length)
        {
            string file;
            const wrong = findKey(file);
            if (wrong != RexError.init)
                return wrong;
            args ~= ["-i", file, "-o", "IdentitiesOnly=yes"];
        }
        args ~= ["--", endpoint.host, endpoint.socketPath.length ? stayCommand : findCommand];
        return converse(args, timeoutMs.msecs + loginTime, &serve);
    }

    // The file to log in with. A key that is only in the agent is named by its public half.
    private RexError findKey(out string file) @system
    {
        import std.algorithm.iteration : splitter;
        import std.array : replace;
        import std.file : exists, write;
        import std.path : expandTilde, isAbsolute;

        const key = endpoint.ssh.key;
        if (!key.startsWith("SHA256:"))
        {
            const path = key.expandTilde;
            // Without the file, `ssh` would go on and try other keys.
            if (!path.isAbsolute || path.canFind("${") || !path.exists)
                return RexError(RexErrorKind.config, "there is no SSH key " ~ shown(key));
            file = path.replace("%", "%%");
            return RexError.init;
        }
        string listed;
        cast(void) capture(["ssh-add", "-L"], 5.seconds, listed);
        foreach (line; listed.splitter('\n'))
            if (SshPublicKey.parse(line).fingerprint == key)
            {
                file = dir ~ "/key.pub";
                try
                    write(file, line ~ "\n");
                catch (Exception e)
                    return RexError(RexErrorKind.unavailable, "the SSH key could not be named: " ~ shown(e.msg));
                return RexError.init;
            }
        return RexError(RexErrorKind.denied, "the SSH agent has no key " ~ shown(key));
    }

    // While `ssh` is logged in: forwards the socket and lets the others use it.
    private RexError serve() @system
    {
        const remote = endpoint.socketPath.length ? endpoint.socketPath : remoteSocket;
        if (!remote.length)
            return RexError(RexErrorKind.unavailable, text("no Rex server listens on its default socket at ",
                address, "; start one, or write the socket's path into the address"));
        if (const problem = socketProblem(remote))
            return RexError(RexErrorKind.protocol, problem);
        const local = dir ~ "/s";
        string output;
        const code = capture(["ssh", "-F", "none", "-S", dir ~ "/ctl", "-O", "forward", "-o", "LogLevel=ERROR",
            "-o", "StreamLocalBindMask=0177", "-L", local ~ ":" ~ forwardedPath(remote), "--", "rex"],
            5.seconds, output);
        if (code != 0)
            return hasEnded ? sshFailure(said, address)
                : RexError(RexErrorKind.transport, "SSH could not forward the Rex socket");
        if (desk !is null && desk.store !is null && endpoint.ssh.hostId.length)
            foreach (prompt, secret; toKeep)
                if (const failure = desk.store.save(endpoint.ssh.hostId, prompt, secret))
                    logWarning(failure);
        toKeep = null;
        needsUser.remove(id);
        socketPath = local;
        isUp = true;
        settled.set();
        for (auto until = MonoTime.max; !hasEnded;)
        {
            until = users ? MonoTime.max : until == MonoTime.max ? deadlineIn(desk is null ? Duration.zero : desk.linger) : until;
            const status = progress.waitUntil(until, true);
            if (status == WaitStatus.cancelled || (status != WaitStatus.ok && !users))
                return RexError.init;
        }
        return sshFailure(said, address);
    }

    private static void logWarning(string failure) @system
    {
        import sparkles.base.logger : warning;

        warning(i"rex: the SSH secret was not stored: $(failure)");
    }

    // Runs `ssh`. `whenReady` is called once it is logged in, and ends the run when it
    // returns; without it, the run ends by itself. Returns what went wrong.
    private RexError converse(const(char[])[] args, Duration time, RexError delegate() @system whenReady) @system
    {
        isReady = hasEnded = isAsking = isRefused = false;
        said = null;
        saidAll.reset();
        ProcessConfig cfg;
        cfg.stdinSpec = StdioSpec(whenReady is null ? StdioMode.nullDev : StdioMode.pipe);
        cfg.stdoutSpec = cfg.stderrSpec = StdioSpec(StdioMode.pipe);
        cfg.newProcessGroup = true;
        const environment = agentEnvironment ~ [
            EnvironmentChange("SSH_ASKPASS", dir ~ "/askpass"),
            EnvironmentChange("SSH_ASKPASS_REQUIRE", "force"),
        ];
        cfg.envOverlay = environment;
        auto spawned = spawnProcess(args, cfg);
        if (spawned.hasError)
            return RexError(RexErrorKind.unavailable, "the ssh program could not be started; is OpenSSH installed?");
        auto child = move(spawned.value);
        RexError result;
        bool wasCancelled, isLate;
        inScope(client.executor, (ref sc) {
            void readSaid()
            {
                readAll(child.stderrR.borrowFd, (scope const(char)[] part) {
                    said ~= part;
                    if (said.length > 8192)
                        said = said[$ - 4096 .. $].dup;
                    return true;
                });
                saidAll.set();
            }

            void readOutput()
            {
                char[] line;
                readAll(child.stdoutR.borrowFd, (scope const(char)[] part) {
                    foreach (c; part)
                    {
                        if (c != '\n')
                        {
                            if (line.length < 1024)
                                line ~= c;
                            continue;
                        }
                        if (line.startsWith("rex-socket "))
                            remoteSocket = line[11 .. $].idup;
                        else if (line == "rex-ready")
                        {
                            isReady = true;
                            progress.set();
                        }
                        line = null;
                    }
                    return true;
                });
                hasEnded = true;
                progress.set();
            }

            if (!(sc.trySpawn(&readSaid) && sc.trySpawn(&readOutput) && sc.trySpawn(&answerPrompts)))
                result = RexError(RexErrorKind.unavailable, "too many Rex connections");
            else
            {
                deadline = deadlineIn(time);
                extension = time;
                while (!hasEnded && !isRefused && !(isReady && whenReady !is null))
                {
                    const status = progress.waitUntil(isAsking ? MonoTime.max : deadline, true);
                    wasCancelled = status == WaitStatus.cancelled;
                    isLate = status != WaitStatus.ok && !wasCancelled && !isAsking && deadline <= MonoTime.currTime;
                    if (wasCancelled || isLate || !users)
                        break;
                }
                if (isReady && whenReady !is null && !hasEnded && !isRefused && !wasCancelled && users)
                {
                    withdraw();
                    result = whenReady();
                }
                else if (hasEnded && !isRefused)
                {
                    cast(void) saidAll.waitUntil(deadlineIn(200.msecs), true);
                    result = sshFailure(said, address);
                }
                else if (isRefused)
                    result = refusal;
                else if (isLate)
                    result = RexError(RexErrorKind.timeout, "SSH: " ~ address ~ " did not answer in time");
                else
                    result = RexError(RexErrorKind.cancelled, "the operation was given up");
            }
            end(child);
            sc.cancel();
        });
        return result;
    }

    private MonoTime deadline;
    private Duration extension;
    private RexError refusal;

    private EnvironmentChange[] agentEnvironment() @safe
        => endpoint.ssh.agent.length
            ? [EnvironmentChange("SSH_AUTH_SOCK", (() @trusted => expandHome(endpoint.ssh.agent))())] : null;

    private void end(ref ChildProcess child) @system
    {
        import core.sys.posix.signal : SIGKILL, SIGTERM;

        child.stdinW.close();
        foreach (signal; [SIGTERM, SIGKILL])
        {
            if (!child)
                return;
            cast(void) child.killGroup(signal);
            cast(void) withGrace!((ref sc) { cast(void) wait(client.executor, child); })(client.executor, 500.msecs);
        }
    }

    // Runs a helper to its end. Its exit code, or -1.
    private int capture(const(char[])[] args, Duration time, out string output) @system
    {
        import sparkles.rex.socket : within;

        ProcessConfig cfg;
        cfg.stdinSpec = cfg.stderrSpec = StdioSpec(StdioMode.nullDev);
        cfg.newProcessGroup = true;
        const environment = agentEnvironment;
        cfg.envOverlay = environment;
        auto spawned = spawnProcess(args, cfg);
        if (spawned.hasError)
            return -1;
        auto child = move(spawned.value);
        int code = -1;
        string got;
        cast(void) within(*client, time, {
            readAll(child.stdoutR.borrowFd, (scope const(char)[] part) {
                got ~= part;
                return got.length < 1024 * 1024;
            });
            auto status = wait(client.executor, child);
            if (!status.hasError && status.value.ok)
                code = 0;
        });
        end(child);
        output = got;
        return code;
    }

    private RexSshQuestion question(RexSshQuestion.Kind kind) @safe
    {
        auto q = new RexSshQuestion;
        q.kind = kind;
        q.hostId = endpoint.ssh.hostId;
        q.host = endpoint.ssh.label.length ? endpoint.ssh.label : endpoint.host;
        q.address = address;
        return q;
    }

    // Waits for the answer. False when there is none to come.
    private bool askUser(RexSshQuestion q, out RexSshAnswer a) @system
    {
        withdraw();
        open = q;
        desk.put(q);
        while (!q.hasAnswer)
        {
            const status = q.answered.waitUntil(MonoTime.max, true);
            if (status == WaitStatus.cancelled || isQuiet)
            {
                withdraw();
                return false;
            }
        }
        open = null;
        a = q.given;
        q.given = RexSshAnswer.init;
        return true;
    }

    private void withdraw() @system
    {
        if (open is null)
            return;
        open.withdraw();
        open = null;
        desk.wake();
    }

    private RexError missAnswer() @system
    {
        needsUser[id] = lacksUser = true;
        return wantsUser(endpoint);
    }

    // Brings the prompts of `ssh` to the user.
    private void answerPrompts() @system
    {
        char[] message;
        readAll(askFd.borrowFd, (scope const(char)[] part) {
            import std.string : indexOf;

            message ~= part;
            for (;;)
            {
                const end = message.indexOf('\0');
                if (end < 0)
                    return message.length < 16 * 1024;
                auto one = message[0 .. end];
                message = message[end + 1 .. $];
                const split = one.indexOf('\n');
                if (split < 0 || !answerPrompt(one[0 .. split], one[split + 1 .. $].idup))
                    return false;
            }
        });
    }

    private bool answerPrompt(scope const(char)[] hint, string prompt) @system
    {
        void refuse(RexError with_)
        {
            refusal = with_;
            isRefused = true;
            reply(RexSshAnswer.init);
            progress.set();
        }

        const kind = classify(hint, prompt);
        if (kind == SshPrompt.touch)
        {
            if (isQuiet || desk is null)
                return true;
            withdraw();
            open = question(RexSshQuestion.Kind.touch);
            open.prompt = shown(prompt);
            desk.put(open);
            return true;
        }
        if (kind == SshPrompt.unknownHost)
        {
            refuse(RexError(RexErrorKind.denied,
                "a host on the way is not in your known hosts; connect to it with ssh once: " ~ shown(prompt)));
            return false;
        }
        const times = ++timesAsked.require(prompt, 0);
        auto store = desk is null || !endpoint.ssh.hostId.length ? null : desk.store;
        const isKeepable = kind == SshPrompt.keepableSecret && store !is null;
        isAsking = true;
        scope (exit)
        {
            isAsking = false;
            deadline = deadlineIn(extension);
            progress.set();
        }
        RexSshAnswer a;
        // A stored one that did not work is not tried twice.
        if (isKeepable && times == 1)
            a.secret = store.find(endpoint.ssh.hostId, prompt, !isQuiet);
        a.isAccepted = a.secret !is null;
        if (!a.isAccepted)
        {
            if (isQuiet || desk is null)
            {
                refuse(missAnswer());
                return false;
            }
            auto q = question(RexSshQuestion.Kind.secret);
            q.prompt = shown(prompt);
            q.mayKeep = isKeepable;
            q.isRepeated = times > 1;
            if (!askUser(q, a))
            {
                if (isQuiet) // otherwise the connection ended first
                    refuse(missAnswer());
                return false;
            }
            if (!a.isAccepted)
            {
                refuse(RexError(RexErrorKind.denied, "the SSH login was given up"));
                return false;
            }
        }
        if (a.secret.length > 1024 || a.secret.canFind('\n') || a.secret.canFind('\0'))
        {
            refuse(RexError(RexErrorKind.denied, "the SSH secret is too long or has more than one line"));
            return false;
        }
        toKeep.remove(prompt);
        if (a.isKept && isKeepable)
            toKeep[prompt] = a.secret;
        reply(a);
        return true;
    }

    // To the helper script. It holds less than a pipe does, so it never blocks.
    private void reply(RexSshAnswer a) @system
    {
        import core.sys.posix.unistd : write;

        auto line = new char[a.secret.length + 2];
        line[0] = a.isAccepted ? 'y' : 'n';
        line[1 .. $ - 1] = a.secret;
        line[$ - 1] = '\n';
        cast(void) write(answerFd.borrowFd.fd, line.ptr, line.length);
        line[] = '\0';
    }

    private void removeDirectory() @system
    {
        import std.file : rmdirRecurse;

        if (!dir.length)
            return;
        try
            rmdirRecurse(dir);
        catch (Exception)
        {
            // It holds no secret, and the system clears it with the session.
        }
        dir = null;
    }
}

private string expandHome(string path) @system
{
    import std.path : expandTilde;

    return path.expandTilde;
}

// Gives what comes from `fd` to `take` until it ends, fails or `take` has enough.
private void readAll(BorrowedFd fd, scope bool delegate(scope const(char)[]) @system take) @system
{
    SharedBuffer!(ubyte, 1024) room;
    for (;;)
    {
        room.length = 1024;
        auto got = read(fd, move(room));
        room = move(got.buf);
        if (got.res.hasError || got.res.value == 0)
            return;
        if (!take(cast(const(char)[]) room[][0 .. got.res.value]))
            return;
    }
}

// A directory for this user alone, with a name short enough for a socket in it.
private string makeDirectory() @system
{
    import core.sys.posix.stdlib : mkdtemp;
    import std.exception : enforce;
    import std.file : exists;
    import std.process : environment;
    import std.string : fromStringz;

    foreach (variable; ["XDG_RUNTIME_DIR", "TMPDIR", null])
    {
        import std.algorithm.searching : all;
        import std.ascii : isAlphaNum;
        import std.string : chomp;

        const parent = variable is null ? "/tmp" : environment.get(variable, "").chomp("/");
        // `ssh` splits and expands what it finds in its options.
        if (parent.length == 0 || parent[0] != '/' || parent.length > 60 || !parent.exists
            || !parent.all!(c => c.isAlphaNum || "/._+-".canFind(c)))
            continue;
        auto name = (parent ~ "/rex-XXXXXX\0").dup;
        if (mkdtemp(name.ptr) !is null)
            return name.ptr.fromStringz.idup;
    }
    enforce(false, "no directory can be made in XDG_RUNTIME_DIR, TMPDIR or /tmp");
    assert(false);
}

// A named pipe that never ends, because this descriptor can also write to it.
private OwnedFd makePipe(string path) @system
{
    import core.sys.posix.fcntl : FD_CLOEXEC, F_SETFD, fcntl, O_RDWR, posixOpen = open;
    import core.sys.posix.sys.stat : mkfifo;
    import std.conv : octal;
    import std.string : toStringz;

    if (mkfifo(path.toStringz, octal!600) != 0)
        return OwnedFd.init;
    const fd = posixOpen(path.toStringz, O_RDWR);
    if (fd >= 0)
        cast(void) fcntl(fd, F_SETFD, FD_CLOEXEC);
    return OwnedFd(fd);
}
