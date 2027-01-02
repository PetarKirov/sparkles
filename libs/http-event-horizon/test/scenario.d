/// What the tests of the client run against: a simulated network, a peer that follows a
/// script, and servers that answer and remember what they were asked.
module scenario;

version (unittest)  :

import core.lifetime : move;
import core.time : Duration, hours, MonoTime, msecs, seconds;
import std.algorithm : canFind, countUntil, startsWith;
import std.conv : text, to;
import std.string : lineSplitter, split;

import sparkles.event_horizon;
import sparkles.event_horizon.testing : advanceAndSettle, TestSched;
import sparkles.http;
import sparkles.http.client;
import sparkles.tls;
import sparkles.tls.stream : acceptTls;
import sparkles.tls.testing : TestAuthority;

alias Sim = SimNet!(TestSched.Waker);
alias SimRow = Ctx!(Sim, SimResolver!(TestSched.Waker), TestClock!(TestSched.Waker));

/// What a scenario has.
struct World
{
    TestSched* sched;
    SimRow row;

    Sim net() => row.cap!"net";
    auto now() => row.cap!"clock".now;
}

/// A scope for a test: what one of its fibers asserts in vain fails the test too.
void together(alias fn, X)(ref X sched)
{
    auto outcome = withScope!fn(sched);
    if (outcome.hasError && outcome.error.defect !is null)
        throw outcome.error.defect;
}

/// Runs `scenario` on a simulated network and checks that nothing is left.
void simulated(scope void delegate(ref World) scenario, SimLink link = SimLink.init) @system
{
    TestSched sched;
    auto net = Sim(sched.waker());
    net.link(link);
    auto clock = TestClock!(TestSched.Waker)(sched.waker());
    auto resolver = SimResolver!(TestSched.Waker)(sched.waker());
    resolver.answer("h.test", AddressFamily.ipv4, [ipv4("10.0.0.1", 0)]);
    auto world = World(&sched, SimRow(net, resolver, clock));
    bool done;
    Throwable failure;
    sched.run(() {
        try
            scenario(world);
        catch (Throwable t)
            failure = t;
        done = true;
    });
    advanceAndSettle(sched, clock);
    if (failure !is null)
        throw failure;
    assert(done, "the scenario did not reach its end");
    assert(net.openHandles == 0, "a stream or a listener was left open");
    assert(net.lentSlices == 0 && net.parkedFibers == 0);
    assert(sched.liveFibers == 0);
}

/// One step of a scripted peer.
struct Step
{
    enum Kind { expect, send, wait, end, reset, silence }

    Kind kind;
    string bytes;
    Duration time;
}

Step expect(string bytes) => Step(Step.Kind.expect, bytes);
Step send(string bytes) => Step(Step.Kind.send, bytes);
Step wait(Duration time) => Step(Step.Kind.wait, null, time);
enum Step end = Step(Step.Kind.end);
enum Step reset = Step(Step.Kind.reset);
/// Neither reads nor sends until the client is gone.
enum Step silence = Step(Step.Kind.silence);

/// Plays `steps` on a stream. The bytes are compared as they arrive.
void play(S)(ref S stream, ref World world, const Step[] steps)
{
    ubyte[] input;
    foreach (i, step; steps)
        final switch (step.kind)
        {
            case Step.Kind.expect:
                while (input.length < step.bytes.length)
                {
                    ubyte[4096] room;
                    auto n = stream.recvInto(room[]);
                    assert(!n.hasError && n.value, text("step ", i, ": the client ended after: ", cast(string) input));
                    input ~= room[0 .. n.value];
                }
                const got = cast(string) input[0 .. step.bytes.length];
                assert(got == step.bytes, text("step ", i, ": ", got));
                input = input[step.bytes.length .. $];
                break;
            case Step.Kind.send:
                cast(void) stream.sendAll(cast(const(ubyte)[]) step.bytes);
                break;
            case Step.Kind.wait:
                cast(void) world.row.cap!"clock".sleep(step.time);
                break;
            case Step.Kind.end:
                cast(void) stream.shutdownSend;
                break;
            case Step.Kind.reset:
                static if (__traits(compiles, stream.reset()))
                    stream.reset();
                return;
            case Step.Kind.silence:
                cast(void) world.row.cap!"clock".sleep(1000.hours);
                return;
        }
    assert(input.length == 0, text("the client sent more: ", cast(string) input));
    ubyte[1] more;
    auto n = stream.recvInto(more[]);
    assert(n.hasError || n.value == 0, "the client sent more than the script expects");
}

/// Runs `fn` with a client while a server at 10.0.0.1:80 plays the script.
void against(alias fn)(const Step[] steps, SimLink link = SimLink.init, ClientConfig* config = null)
{
    simulated((ref world) {
        auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
        together!((ref sc) {
            sc.spawnDaemon(() {
                auto accepted = listener.accept;
                if (!accepted.hasError) // the client may not have needed a server
                    play(accepted.value, world, steps);
            });
            auto outcome = withHttpClient!((ref client) { fn(client, world); })(*world.sched, world.row, config ? *config : ClientConfig.init);
            assert(!outcome.hasError, outcome.hasError ? outcome.error.rule : null);
        })(*world.sched);
    }, link);
}

enum string getHead = "GET /x?q HTTP/1.1\r\nHost: h.test\r\nUser-Agent: sparkles-http\r\n\r\n";

/// The body of a response up to its end.
string bodyOf(R)(ref R response)
{
    string all;
    for (;;)
    {
        auto piece = response.read;
        assert(!piece.hasError, text(piece.error.kind, ": ", piece.error.rule));
        if (piece.value.length == 0)
            return all;
        all ~= cast(const(char)[]) piece.value;
    }
}

/// A source of `pieces` pieces that come after `pause` each, or that fails.
struct SlowBody
{
    World* world;
    Duration pause;
    string[] pieces;
    bool fails;
    BodySize size = BodySize.unknown;
    size_t released_;
    uint asked;

nothrow:
    BodySize length() const => size;

    IoResult!(const(ubyte)[]) next()
    {
        ++asked;
        auto slept = world.row.cap!"clock".sleep(pause);
        if (slept.hasError)
            return ioErr!(const(ubyte)[])(slept.error);
        if (pieces.length == 0)
            return fails ? ioErr!(const(ubyte)[])(ErrorKind.notFound, OpKind.read)
                : ioOk(cast(const(ubyte)[]) null);
        auto piece = cast(const(ubyte)[]) pieces[0];
        pieces = pieces[1 .. $];
        return ioOk(piece);
    }

    void released(size_t n)
    {
        released_ += n;
    }
}

Request post(string url = "http://h.test/") => Request(url, "POST");

string postHead(string framing, string more = null)
    => "POST / HTTP/1.1\r\nHost: h.test\r\nUser-Agent: sparkles-http\r\n" ~ framing ~ "\r\n" ~ more
        ~ "\r\n";

enum string okay = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

// ── servers ─────────────────────────────────────────────────────────────────

/// A request as a server saw it.
struct Asked
{
    string server;   /// which one: `h` and `g` on port 80, `hs` and `gs` on 443, `p` is the proxy
    uint connection; /// counted over all servers, from 1 on
    uint nth;        /// on this connection, from 1 on
    MonoTime at;     ///
    string head;     /// all lines, without the empty one
    string content;  ///

    string method() const => head.split(" ")[0]; ///
    string target() const => head.split(" ")[1]; ///

    /// The value of a field, or null.
    string field(string name) const
    {
        foreach (line; head.lineSplitter)
            if (line.startsWith(name ~ ": "))
                return line[name.length + 2 .. $];
        return null;
    }
}

/// What a server does then.
struct Reply
{
    string bytes;      ///
    Duration after;    /// the time until it sends them
    bool ends;         /// it closes the connection
    bool resets;       /// it resets it
    string tunnelTo;   /// from now on it is this server; with TLS if its name ends with `s`
    string later;      /// it sends this too, a second after the answer
    Duration endsAfter; /// it closes the connection this long after the answer
}

/// An answer with this body.
Reply ok(string content = "ok", string fields = null, Duration after = Duration.zero)
    => Reply(text("HTTP/1.1 200 OK\r\n", fields, "Content-Length: ", content.length, "\r\n\r\n", content), after);

/// ditto, without one
Reply status(uint code, string fields = null, Duration after = Duration.zero)
    => Reply(text("HTTP/1.1 ", code, " X\r\n", fields, "Content-Length: 0\r\n\r\n"), after);

/// The servers of one test. They answer with `answer`.
final class Servers
{
    Reply delegate(Asked) answer; ///
    Asked[] asked;       ///
    uint connections;    /// that were made
    uint open;           ///

    /// The servers that saw a request, with its method and target.
    string[] log() const
    {
        string[] all;
        foreach (ref a; asked)
            all ~= text(a.server, " ", a.method, " ", a.target);
        return all;
    }

    private void converse(S)(ref S stream, World* world, string server, uint connection)
    {
        string input;
        uint nth;

        bool more()
        {
            ubyte[4096] room;
            auto n = stream.recvInto(room[]);
            if (n.hasError || n.value == 0)
                return false;
            input ~= cast(const(char)[]) room[0 .. n.value];
            return true;
        }

        for (;;)
        {
            while (!input.canFind("\r\n\r\n"))
                if (!more())
                    return;
            const end = input.countUntil("\r\n\r\n");
            auto now = Asked(server, connection, ++nth, world.now, input[0 .. end]);
            input = input[end + 4 .. $];
            if (const length = now.field("Content-Length"))
            {
                while (input.length < length.to!size_t)
                    if (!more())
                        return;
                now.content = input[0 .. length.to!size_t];
                input = input[length.to!size_t .. $];
            }
            else if (now.field("Transfer-Encoding"))
            {
                while (!input.canFind("0\r\n\r\n"))
                    if (!more())
                        return;
                const last = input.countUntil("0\r\n\r\n") + 5;
                now.content = input[0 .. last];
                input = input[last .. $];
            }
            asked ~= now;
            auto reply = answer(now);
            if (reply.after > Duration.zero && world.row.cap!"clock".sleep(reply.after).hasError)
                return;
            if (reply.bytes.length && stream.sendAll(cast(const(ubyte)[]) reply.bytes).hasError)
                return;
            if (reply.later.length)
            {
                cast(void) world.row.cap!"clock".sleep(1.seconds);
                cast(void) stream.sendAll(cast(const(ubyte)[]) reply.later);
            }
            static if (is(S == Sim.Stream))
            {
                if (reply.resets)
                {
                    stream.reset();
                    return;
                }
                if (reply.tunnelTo.length && reply.tunnelTo[$ - 1] == 's')
                    return secure(move(stream), world, reply.tunnelTo, connection);
                if (reply.tunnelTo.length)
                    server = reply.tunnelTo;
            }
            if (reply.endsAfter > Duration.zero)
                cast(void) world.row.cap!"clock".sleep(reply.endsAfter);
            if (reply.ends || reply.endsAfter > Duration.zero)
                return;
        }
    }

    private void secure(Sim.Stream stream, World* world, string server, uint connection)
    {
        auto secured = acceptTls(*world.sched, move(stream), identity);
        if (secured.hasError)
            return;
        converse(secured.value, world, server, connection);
        secured.value.close();
    }

    private void listen(S)(ref S sc, World* world, string server, SockAddr at, bool isSecure)
    {
        auto listener = new Sim.Listener;
        *listener = move(world.net.listen(at).value);
        sc.spawnDaemon(() {
            scope (exit)
                listener.close();
            for (;;)
            {
                auto stream = listener.accept;
                if (stream.hasError)
                    return;
                const connection = ++connections;
                ++open;
                sc.spawnWith(move(stream.value), (ref Sim.Stream mine) {
                    if (isSecure)
                        secure(move(mine), world, server, connection);
                    else
                        converse(mine, world, server, connection);
                    --open;
                });
            }
        });
    }
}

private TestAuthority _authority;
private TlsServerConfig _identity;

private void prepareTls()
{
    if (_authority !is null)
        return;
    _authority = new TestAuthority;
    TlsCredentials[1] credentials = [_authority.issue("DNS:h.test,DNS:g.test,DNS:localhost").credentials];
    _identity = TlsServerConfig.create(credentials[], ["http/1.1"]).value;
}

/// Whom a client has to trust to talk to these servers.
TlsTrust trust()
{
    prepareTls();
    return _authority.trust;
}

/// What they show it.
ref TlsServerConfig identity()
{
    prepareTls();
    return _identity;
}

/// Runs `scenario` while all servers answer with `answer`.
void served(Reply delegate(Asked) answer, scope void delegate(ref World, Servers) scenario,
    SimLink link = SimLink.init) @system
{
    simulated((ref world) {
        auto servers = new Servers;
        servers.answer = answer;
        world.row.cap!"resolver".answer("g.test", AddressFamily.ipv4, [ipv4("10.0.0.2", 0)]);
        world.row.cap!"resolver".answer("public.test", AddressFamily.ipv4, [ipv4("93.184.216.34", 0)]);
        world.row.cap!"resolver".answer("proxy.test", AddressFamily.ipv4, [ipv4("10.0.0.9", 0)]);
        auto outcome = withScope!((ref sc) {
            servers.listen(sc, &world, "h", ipv4("10.0.0.1", 80), false);
            servers.listen(sc, &world, "g", ipv4("10.0.0.2", 80), false);
            servers.listen(sc, &world, "h81", ipv4("10.0.0.1", 81), false);
            servers.listen(sc, &world, "hs", ipv4("10.0.0.1", 443), true);
            servers.listen(sc, &world, "gs", ipv4("10.0.0.2", 443), true);
            servers.listen(sc, &world, "p", ipv4("10.0.0.9", 3128), false);
            servers.listen(sc, &world, "public", ipv4("93.184.216.34", 80), false);
            scenario(world, servers);
        })(*world.sched);
        assert(!outcome.hasError);
        assert(servers.open == 0, "a connection was left open");
    }, link);
}

/// ditto, with a client
void withClient(alias fn)(Reply delegate(Asked) answer, ClientConfig* config = null, SimLink link = SimLink.init)
{
    served(answer, (ref world, servers) {
        auto outcome = withHttpClient!((ref client) { fn(client, world, servers); })(*world.sched, world.row,
            config ? *config : ClientConfig.init);
        assert(!outcome.hasError, outcome.hasError ? outcome.error.rule : null);
    }, link);
}

// ── on the system's own network ─────────────────────────────────────────────

alias Row = typeof(systemRow(*cast(Sched*) null)); ///

/// Runs `scenario` on a loop of the system.
void onLoop(scope void delegate(ref Sched, ref Row) scenario) @system
{
    import sparkles.test_runner.skip : skipTest;

    Sched s;
    auto created = Sched.create(s);
    if (created.hasError)
        skipTest("no event loop here");
    Throwable failure;
    auto r = s.run(() {
        auto row = systemRow(s);
        try
            scenario(s, row);
        catch (Throwable t)
            failure = t;
    });
    if (failure !is null)
        throw failure;
    assert(!r.hasError);
}
