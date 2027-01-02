/// Rex over SSH, against a disposable `sshd` with the mock server behind it (`TRX2`).
module sparkles.rex.ssh_test;

version (linux)  :
version (unittest)  :

import core.thread : Thread;
import core.time : Duration, hours, MonoTime, msecs, seconds;
import std.algorithm.searching : canFind, startsWith;
import std.conv : text;
import std.file : mkdir;
import std.json : JSONValue;

import sparkles.base.sync : AutoResetEvent;
import sparkles.rex;
import sparkles.rex.mock_server : MockRexServer;
import sparkles.rex.ssh : forwardedSocket;
import sparkles.rex.ssh_server : TestSshServer;
import sparkles.test_runner.attributes : serial;
import sparkles.test_runner.skip : skipTest;

/// A machine with a Rex server, and a user who answers.
private struct Machine
{
    TestSshServer ssh;
    MockRexServer rex;
    RexSshDesk desk;
    RexSshQuestion[] asked;
    RexSshAnswer delegate(RexSshQuestion) @system user;

    @disable this(this);

    static void make(out Machine m, string socket = null) @system
    {
        if (!TestSshServer.isAvailable)
            skipTest(TestSshServer.skipReason);
        m.ssh = new TestSshServer;
        if (!socket.length)
        {
            mkdir(m.ssh.file("run/rex"));
            socket = m.ssh.file("run/rex/server.sock");
        }
        else
            socket = m.ssh.file(socket);
        m.rex = new MockRexServer(false, socket);
        m.desk = new RexSshDesk;
        m.desk.linger = Duration.zero;
        m.user = (RexSshQuestion q) => RexSshAnswer(q.kind == RexSshQuestion.Kind.hostKey);
    }

    ~this() @system
    {
        if (rex !is null)
            rex.stop();
        if (ssh !is null)
            ssh.stop();
    }

    RexEndpoint endpoint(string key = "client", string socket = null) @system
    {
        auto e = RexEndpoint.parse(ssh.endpoint(socket.length ? ssh.file(socket) : null)).value;
        e.ssh.config = "none";
        e.ssh.hostId = "host-1";
        e.ssh.key = key.length ? ssh.file(key) : null;
        return e;
    }

    /// Runs `work` on Rex's loop, and answers what is asked meanwhile.
    void run(scope void delegate(ref RexClient) work) @system
    {
        Throwable wrong;
        auto task = RexLoop.common.start((ref client) {
            try
                work(client);
            catch (Throwable t)
                wrong = t;
        });
        while (!task.wait(5.msecs))
            answer();
        answer();
        if (wrong !is null)
            throw wrong;
    }

    void answer() @system
    {
        foreach (q; desk.take)
        {
            asked ~= q;
            if (!q.isOver)
                q.answer(user(q));
        }
    }

    RexResult!RexControl connect(ref RexClient client, const ref RexEndpoint to, string token = null,
        bool isAttended = true) @system
        => RexControl.connect(client, to, null, "dev", token, desk: isAttended ? desk : null);

    /// Connects and asks for the sessions. Returns what went wrong.
    RexError visit(const RexEndpoint to, void delegate() @system meanwhile = null, bool isAttended = true) @system
    {
        RexError why;
        run((ref client) {
            auto made = connect(client, to, null, isAttended);
            if (made.hasError)
            {
                why = made.error;
                return;
            }
            scope (exit)
                made.value.close();
            auto answered = made.value.request("session.list", JSONValue.emptyObject);
            if (answered.hasError)
                why = answered.error;
            else if (meanwhile !is null)
                meanwhile();
        });
        return why;
    }

    /// Waits until the server has no connection left.
    void settle() @system
    {
        eventually(ssh.connections == 0, "an SSH connection was left");
    }
}

private void eventually(lazy bool isSo, string otherwise) @system
{
    const deadline = MonoTime.currTime + 10.seconds;
    while (!isSo)
    {
        assert(MonoTime.currTime < deadline, otherwise);
        Thread.sleep(5.msecs);
    }
}

@("rex.ssh.firstUseShowsTheKeyAndOneLoginServesAll")
@system unittest
{
    Machine m;
    Machine.make(m);
    const to = m.endpoint;
    const why = m.visit(to, {
        import std.file : getAttributes;
        import std.conv : octal;
        import std.path : dirName;

        // Every other connection joins this one, and nobody else can.
        const local = forwardedSocket(to);
        assert((getAttributes(local) & octal!777) == octal!600, local);
        assert((getAttributes(local.dirName) & octal!777) == octal!700);
        RexLoop.common.start((ref client) {
            auto second = m.connect(client, to);
            assert(!second.hasError, second.error.toString);
            second.value.close();
        }, (RexError e) => assert(false, e.toString));
    });
    assert(why == RexError.init, why.toString);
    assert(m.asked.length == 1 && m.asked[0].kind == RexSshQuestion.Kind.hostKey);
    assert(m.asked[0].fingerprint == m.ssh.fingerprint("host"));
    assert(m.asked[0].keyType == "ssh-ed25519" && m.asked[0].address == to.toString);
    m.settle();
    assert(m.ssh.logins == 1);

    // What was approved holds for this run, and a pin holds without anybody to ask.
    assert(m.visit(to) == RexError.init && m.asked.length == 1);
    auto pinned = m.endpoint;
    pinned.ssh.hostKey = m.ssh.fingerprint("host");
    assert(m.visit(pinned, null, isAttended: false) == RexError.init && m.asked.length == 1);
}

@("rex.ssh.aKeyThatIsNotApprovedGetsNoLogin")
@system unittest
{
    Machine m;
    Machine.make(m);
    m.user = (RexSshQuestion q) => RexSshAnswer(false);
    auto why = m.visit(m.endpoint);
    assert(why == RexError(RexErrorKind.denied, "the SSH host key was not approved"), why.toString);
    assert(m.visit(m.endpoint).kind == RexErrorKind.denied && m.asked.length == 2, "a no is not remembered");

    // Nobody is asked about a key that is not the pinned one.
    auto pinned = m.endpoint;
    pinned.ssh.hostKey = m.ssh.fingerprint("stranger");
    why = m.visit(pinned);
    assert(why.kind == RexErrorKind.denied && why.message.canFind("not the pinned"), why.toString);
    assert(why.message.canFind(m.ssh.fingerprint("host")));
    assert(m.asked.length == 2 && m.ssh.logins == 0);
}

@("rex.ssh.aChangedKeyIsRefused")
@system unittest
{
    Machine m;
    Machine.make(m);
    assert(m.visit(m.endpoint) == RexError.init);
    m.settle();
    m.ssh.changeHostKey();
    const why = m.visit(m.endpoint);
    assert(why.kind == RexErrorKind.denied && why.message.canFind("not the approved one"), why.toString);
    assert(m.asked.length == 1 && m.ssh.logins == 0);

    // The user takes the approval back, and is asked about the new key.
    const to = m.endpoint;
    m.desk.distrust(to);
    assert(m.visit(m.endpoint) == RexError.init && m.asked.length == 2);
    assert(m.asked[1].fingerprint == m.ssh.fingerprint("host"));
}

/// A store in memory.
private final class MemoryStore : RexSecretStore
{
    string[string] secrets;
    uint finds;

    string find(string hostId, string prompt, bool mayAsk) @system
    {
        finds++;
        return secrets.get(hostId ~ " " ~ prompt, null);
    }

    string save(string hostId, string prompt, string secret) @system
    {
        secrets[hostId ~ " " ~ prompt] = secret;
        return null;
    }

    void forget(string hostId) @system
    {
        foreach (key; secrets.keys)
            if (key.startsWith(hostId ~ " "))
                secrets.remove(key);
    }
}

@("rex.ssh.aPassphraseIsAskedForAndKeptOnceItWorked")
@system unittest
{
    enum secret = "open sesame";
    Machine m;
    Machine.make(m);
    auto store = new MemoryStore;
    m.desk.store = store;
    string[] tries = ["wrong", secret];
    m.user = (RexSshQuestion q) {
        if (q.kind == RexSshQuestion.Kind.hostKey)
            return RexSshAnswer(true);
        assert(q.mayKeep && q.prompt.startsWith("Enter passphrase for key "), q.prompt);
        assert(store.secrets.length == 0, "a secret was kept before it worked");
        const next = tries[0];
        tries = tries[1 .. $];
        return RexSshAnswer(true, next, true);
    };
    auto why = m.visit(m.endpoint("locked"), {
        // No process of ours was told the secret where others can read it.
        import std.file : dirEntries, read, SpanMode;

        foreach (entry; dirEntries("/proc", SpanMode.shallow))
            foreach (name; ["/cmdline", "/environ"])
            {
                string shown;
                try
                    shown = cast(string) read(entry.name ~ name);
                catch (Exception)
                    continue;
                if (shown.canFind("rex-ready") || shown.canFind("SSH_ASKPASS_REQUIRE"))
                    assert(!shown.canFind(secret), entry.name ~ name);
            }
    });
    assert(why == RexError.init, why.toString);
    assert(m.asked.length == 3 && !m.asked[1].isRepeated && m.asked[2].isRepeated);
    assert(store.secrets.length == 1 && store.secrets.byValue.front == secret);
    m.settle();

    // The next login does without the user, and a wrong one in the store is asked for.
    assert(m.visit(m.endpoint("locked")) == RexError.init && m.asked.length == 3);
    m.settle();
    store.secrets[store.secrets.byKey.front] = "stale";
    m.user = (RexSshQuestion q) => RexSshAnswer(false);
    why = m.visit(m.endpoint("locked"));
    assert(why == RexError(RexErrorKind.denied, "the SSH login was given up"), why.toString);
    assert(m.asked.length == 4 && m.asked[3].isRepeated);
}

@("rex.ssh.theNamedKeyAloneLogsIn")
@system unittest
{
    Machine m;
    Machine.make(m);
    auto why = m.visit(m.endpoint("stranger"));
    assert(why.kind == RexErrorKind.denied && why.message.canFind("Permission denied"), why.toString);
    why = m.visit(m.endpoint("missing"));
    assert(why.kind == RexErrorKind.config && why.message.startsWith("there is no SSH key"), why.toString);

    // A key that only the agent has is named by its fingerprint.
    auto to = m.endpoint(null);
    to.ssh.agent = m.ssh.startAgent("client");
    to.ssh.key = m.ssh.fingerprint("client");
    assert(m.visit(to) == RexError.init);
    to.ssh.key = m.ssh.fingerprint("stranger");
    why = m.visit(to);
    assert(why.kind == RexErrorKind.denied && why.message.startsWith("the SSH agent has no key"), why.toString);
}

@("rex.ssh.theSocketMayHaveAnyName")
@system unittest
{
    Machine m;
    Machine.make(m, "a %h:b.sock");
    auto to = m.endpoint;
    to.socketPath = m.ssh.file("a %h:b.sock");
    auto why = m.visit(to);
    assert(why == RexError.init, why.toString);
    // Nothing listens at the default place.
    why = m.visit(m.endpoint);
    assert(why.kind == RexErrorKind.unavailable && why.message.startsWith("no Rex server listens"), why.toString);
}

@("rex.ssh.whoMayNotAskSharesWhatTheUserOpened")
@system unittest
{
    Machine m;
    Machine.make(m);
    auto quiet = m.endpoint;
    quiet.ssh.isQuiet = true;
    auto why = m.visit(quiet);
    assert(why.kind == RexErrorKind.denied && why.message.canFind("SSH needs an answer"), why.toString);
    assert(m.asked.length == 0 && m.ssh.connections == 0);
    RexError shared_;
    assert(m.visit(m.endpoint, {
        auto task = RexLoop.common.start((ref client) {
            auto made = m.connect(client, quiet);
            if (made.hasError)
                shared_ = made.error;
            else
                made.value.close();
        });
        // This is the loop's thread, so it may only wait as a fiber.
        AutoResetEvent never;
        cast(void) never.waitUntil(MonoTime.currTime + 300.msecs, true);
        assert(task.wait(Duration.zero), "the quiet one waits");
    }) == RexError.init);
    assert(shared_ == RexError.init, shared_.toString);
    assert(m.asked.length == 1 && m.ssh.logins == 1);
}

@("rex.ssh.aLostConnectionEndsTheOthersAndComesBack")
@system unittest
{
    Machine m;
    Machine.make(m);
    const to = m.endpoint;
    string token;
    m.run((ref client) {
        auto made = m.connect(client, to);
        assert(!made.hasError, made.error.toString);
        token = made.value.reconnectToken;
        m.ssh.halt();
        auto events = made.value.nextEvents();
        while (!events.hasError)
            events = made.value.nextEvents();
        assert(events.error.kind == RexErrorKind.transport || events.error.kind == RexErrorKind.closed,
            events.error.toString);
        made.value.close();

        auto refused = m.connect(client, to);
        assert(refused.hasError && refused.error.kind == RexErrorKind.transport, refused.error.toString);
        m.ssh.resume();
        // As the program does, this tries until it works.
        foreach (attempt; 0 .. 50)
        {
            auto again = m.connect(client, to, token);
            if (!again.hasError)
            {
                again.value.close();
                return;
            }
            assert(again.error.kind == RexErrorKind.transport, again.error.toString);
            AutoResetEvent never;
            cast(void) never.waitUntil(MonoTime.currTime + 50.msecs, true);
        }
        assert(false, "it does not come back");
    });
    assert(m.asked.length == 1, "a reconnect asks nothing");
}

@("rex.ssh.theEndOfTheProgramEndsSshAndLeavesNothing")
@serial @system unittest
{
    import std.file : exists;
    import std.path : dirName;

    Machine m;
    Machine.make(m);
    m.desk.linger = 1.hours;
    const to = m.endpoint;
    string folder;
    assert(m.visit(to, { folder = forwardedSocket(to).dirName; }) == RexError.init);
    assert(folder.exists && m.ssh.connections == 1, "it waits for the next user");
    cast(void) RexLoop.finish(Duration.zero);
    assert(!folder.exists, folder);
    m.settle();
}

@("rex.ssh.givingUpTakesTheQuestionBack")
@system unittest
{
    import std.algorithm.iteration : filter;

    Machine m;
    Machine.make(m);
    const to = m.endpoint;
    auto task = RexLoop.common.start((ref client) {
        auto made = m.connect(client, to);
        assert(made.hasError && made.error.kind == RexErrorKind.cancelled);
    });
    RexSshQuestion[] asked;
    eventually((asked ~= m.desk.take).length == 1, "nothing was asked");
    assert(!asked[0].isOver);
    const start = MonoTime.currTime;
    task.cancel();
    assert(task.wait(1.seconds), "the caller waits for the user");
    eventually(asked[0].isOver, "the question stays");
    // A late answer does nothing.
    asked[0].answer(RexSshAnswer(true));
    m.settle();
    assert(m.ssh.logins == 0);
}
