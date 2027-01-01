/// The checks of `docs/specs/tls/testing.md` that concern the stream.
module sparkles.tls.stream_test;

version (unittest)  :

import core.lifetime : move;
import core.time : Duration, msecs, seconds;

import sparkles.base.expected : Expected;
import sparkles.base.sync : ManualResetEvent;
import sparkles.event_horizon;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.socket : RingNet;
import sparkles.event_horizon.testing : advanceAndSettle, TestSched;
import sparkles.tls;
import sparkles.tls.stream;
import sparkles.tls.system_verdict : systemTakesTime;
import sparkles.tls.testing : requestKeyUpdate, TestAuthority;
import sparkles.tls.trust : Decider;

private alias Sim = SimNet!(TestSched.Waker);
private alias SimTls = TlsStream!(Sim.Stream, TestSched);
private alias RingTls = TlsStream!(RingNet.Stream, Sched);

// TLA1: code that is written for a stream takes these as well.
static assert(isByteStream!SimTls);
static assert(isByteStream!RingTls);
static assert(!__traits(compiles, (ref RingTls s) { auto copy = s; }));

/// HX3: with the loop's own streams everything is `@safe nothrow @nogc`.
private void everyOperation(ref Sched exec, RingNet.Stream a, RingNet.Stream b, TlsClientConfig client,
    TlsServerConfig server, in PeerName name, scope ubyte[] memory) @safe nothrow @nogc
{
    auto made = connectTls(exec, move(a), client, name);
    if (made.hasValue)
    {
        cast(void) made.value.recvInto(memory);
        cast(void) made.value.sendAll(memory);
        cast(void) made.value.shutdownSend();
        cast(void) made.value.peerAddress;
        cast(void) made.value.connection.protocol;
        made.value.close();
    }
    auto taken = acceptTls(exec, move(b), server);
    cast(void) taken.hasValue;
    cast(void) awaitSystemTrust();
}

/// The narrowest link of the tests. A server sends sessions at the end of its
/// handshake, and `secured` returns when it has: they must fit.
private enum size_t narrow = 1000;

private enum string host = "example.test";

private PeerName peer(string name = host) @safe => PeerName.parse(name).value;

/// An authority, and both sides' configurations.
private struct Sides
{
    TestAuthority authority;
    TlsClientConfig client;
    TlsServerConfig server;

    static Sides make(Decider decider = Decider.library) @safe
    {
        Sides s;
        s.authority = new TestAuthority;
        TlsCredentials[1] identity = [s.authority.issue("DNS:" ~ host).credentials];
        s.server = TlsServerConfig.create(identity[], ["h2", "http/1.1"]).value;
        s.client = TlsClientConfig.create(decider == Decider.library ? s.authority.trust
                : TlsTrust.decidedBy(decider), ["http/1.1"]).value;
        return s;
    }
}

/// Runs `scenario(sched, net, clock)` on a simulated network and checks that it
/// leaves nothing behind.
private void simulated(scope void delegate(ref TestSched, ref Sim, ref TestClock!(TestSched.Waker)) scenario,
    SimLink link = SimLink.init) @system
{
    TestSched sched;
    auto net = Sim(sched.waker());
    net.link(link);
    auto clock = TestClock!(TestSched.Waker)(sched.waker());
    bool done;
    sched.run(() {
        scenario(sched, net, clock);
        done = true;
    });
    advanceAndSettle(sched, clock);
    assert(done, "the scenario did not reach its end");
    assert(net.openHandles == 0, "a stream or a listener was left open");
    assert(net.lentSlices == 0 && net.parkedFibers == 0);
    assert(sched.liveFibers == 0);
}

private void onLoop(scope void delegate(ref Sched, ref RingNet) scenario) @system
{
    import sparkles.test_runner.skip : skipTest;

    Sched s;
    auto created = Sched.create(s);
    if (created.hasError)
        skipTest("no event loop here");
    bool done;
    auto r = s.run(() {
        auto net = RingNet(&s);
        scenario(s, net);
        done = true;
    });
    assert(!r.hasError && done);
}

/// A connected pair of plain streams.
private struct Plain(N)
{
    N.Stream client, server;
}

private Plain!N plain(X, N)(ref X exec, ref N net)
{
    auto listener = move(net.listen(ipv4("127.0.0.1", 0)).value);
    const at = listener.localAddress.value;
    Plain!N p;
    assert(!withScope!((ref sc) {
        sc.spawn(() { p.server = move(listener.accept.value); });
        p.client = move(net.connect(at).value);
    })(exec).hasError);
    return move(p);
}

/// A connected pair of TLS streams.
private struct Pair(N, X)
{
    TlsStream!(N.Stream, X) client, server;
}

private Pair!(N, X) secured(X, N)(ref X exec, ref N net, ref Sides sides,
    TlsConnectOptions options = TlsConnectOptions.init)
{
    auto raw = plain(exec, net);
    Pair!(N, X) p;
    assert(!withScope!((ref sc) {
        sc.spawn(() { p.server = move(acceptTls(exec, move(raw.server), sides.server).value); });
        p.client = move(connectTls(exec, move(raw.client), sides.client, peer, options).value);
    })(exec).hasError);
    return move(p);
}

/// The byte at position `i` of the test data: its period fits no buffer.
private ubyte patterned(size_t i) @safe pure nothrow @nogc => cast(ubyte)(i % 251);

/// Sends `length` patterned bytes in calls of three uneven segments.
private void sendPattern(S)(ref S stream, size_t length, size_t piece, scope void delegate() between = null)
{
    auto memory = new ubyte[piece];
    for (size_t sent; sent < length;)
    {
        const n = length - sent < piece ? length - sent : piece;
        foreach (i, ref b; memory[0 .. n])
            b = patterned(sent + i);
        const(ubyte)[][4] segments = [memory[0 .. n / 7], null, memory[n / 7 .. n / 2], memory[n / 2 .. n]];
        auto r = stream.sendAll(segments[]);
        assert(!r.hasError && r.accepted == n);
        sent += n;
        if (between !is null)
            between();
    }
}

/// Receives patterned bytes until the end, or `length` of them.
private size_t receivePattern(S)(ref S stream, size_t length = size_t.max)
{
    auto receiver = Receiver!S(stream, 1000);
    size_t received;
    while (received < length)
    {
        auto slice = receiver.next;
        assert(!slice.hasError);
        if (slice.value.length == 0)
            break;
        foreach (b; slice.value)
            assert(b == patterned(received++), "a byte was lost, repeated or moved");
    }
    return received;
}

private SendResult say(S)(ref S stream, string text)
{
    const(ubyte)[][1] segments = [cast(const(ubyte)[]) text];
    return stream.sendAll(segments[]);
}

private string hear(S)(ref S stream)
{
    ubyte[64] memory;
    auto n = stream.recvInto(memory[]);
    assert(!n.hasError, n.hasError ? n.error.context : null);
    return cast(string) memory[0 .. n.value].idup;
}

/// TLA1: the scenario of every network, with the wire cut in every way.
@("stream.simulated.everySegmentSize")
@system unittest
{
    auto sides = Sides.make;
    foreach (segment; 1 .. 18)
        simulated((ref sched, ref net, ref clock) {
            auto p = secured(sched, net, sides);
            assert(p.client.connection.protocol == "http/1.1");
            assert(p.client.peerAddress.value == p.server.localAddress.value);
            enum size_t up = 3000, down = 5000;
            assert(!withScope!((ref sc) {
                sc.spawn(() {
                    assert(receivePattern(p.server) == up);
                    // The other direction stays open.
                    sendPattern(p.server, down, 1700);
                    assert(!p.server.shutdownSend.hasError);
                });
                sendPattern(p.client, up, 700);
                assert(!p.client.shutdownSend.hasError);
                assert(p.client.say("late").status.error.kind == ErrorKind.connectionReset);
                assert(receivePattern(p.client) == down);
                ubyte[1] more;
                assert(p.client.recvInto(more[]).value == 0, "the end stays the end");
                assert(!p.client.isTruncated);
            })(sched).hasError);
            p.client.close();
            p.client.close();
            p.server.close();
        }, SimLink(capacity: narrow, segmentSize: segment, latency: 1.msecs));
}

/// TLA1: an end that the peer announced, one that it did not, and a reset.
@("stream.simulated.endings")
@system unittest
{
    auto sides = Sides.make;
    ubyte[8] memory;
    simulated((ref sched, ref net, ref clock) {
        auto p = secured(sched, net, sides);
        p.server.close();
        assert(p.client.recvInto(memory[]).value == 0 && !p.client.isTruncated);
    });
    simulated((ref sched, ref net, ref clock) {
        auto p = secured(sched, net, sides);
        assert(!p.server.say("half").hasError);
        destroy(p.server); // dropped, not closed (TLA5)
        assert(p.client.hear == "half");
        foreach (_; 0 .. 2)
        {
            assert(p.client.recvInto(memory[]).error.kind == ErrorKind.connectionReset);
            assert(p.client.isTruncated && p.client.error.kind == TlsErrorKind.none);
        }
    });
    simulated((ref sched, ref net, ref clock) {
        auto raw = plain(sched, net);
        Sim.Stream* wire;
        auto outcome = withScope!((ref sc) {
            sc.spawn(() {
                auto server = move(acceptTls(sched, move(raw.server), sides.server).value);
                cast(void) server.hear;
                server._stream.reset();
            });
            auto client = move(connectTls(sched, move(raw.client), sides.client, peer).value);
            assert(!client.say("x").hasError);
            assert(client.recvInto(memory[]).error.kind == ErrorKind.connectionReset);
            assert(!client.isTruncated);
            assert(client.say("y").status.error.kind == ErrorKind.connectionReset);
            assert(client.say("z").accepted == 0, "a stream that cannot send takes nothing");
        })(sched);
        assert(!outcome.hasError);
    });
}

/// TLA2: both directions at once, each side renewing its keys, on a wire that is
/// narrower than a record.
@("stream.simulated.bothWaysWithNewKeys")
@system unittest
{
    auto sides = Sides.make;
    simulated((ref sched, ref net, ref clock) {
        auto p = secured(sched, net, sides);
        enum size_t length = 200_000;
        assert(!withScope!((ref sc) {
            sc.spawn(() {
                sendPattern(p.client, length, 9000, () { requestKeyUpdate(p.client._engine); });
                assert(!p.client.shutdownSend.hasError);
            });
            sc.spawn(() {
                sendPattern(p.server, length, 20_011, () { requestKeyUpdate(p.server._engine); });
                assert(!p.server.shutdownSend.hasError);
            });
            sc.spawn(() { assert(receivePattern(p.client) == length); });
            assert(receivePattern(p.server) == length);
        })(sched).hasError);
        p.client.close();
        p.server.close();
    }, SimLink(capacity: 5000, segmentSize: 1300, latency: 1.msecs));
}

/// TLA2: a reader that has something to send, here why it failed, neither breaks
/// into what the writer is sending nor waits for it. The writer takes it along.
@("stream.simulated.failureWhileSending")
@system unittest
{
    auto sides = Sides.make;
    simulated((ref sched, ref net, ref clock) {
        auto p = secured(sched, net, sides);
        assert(!withScope!((ref sc) {
            sc.spawn(() {
                ubyte[1] memory;
                assert(p.client.recvInto(memory[]).error.kind == ErrorKind.other);
                assert(p.client.error.kind == TlsErrorKind.protocol && p.client.error.alertSent >= 0);
                assert(p.client._pinned.uses == 1, "the writer still waits");
                assert(receivePattern(p.server, 3000) == 3000);
                assert(p.server.recvInto(memory[]).hasError);
                assert(p.server.error.kind == TlsErrorKind.peerAlert);
                assert(p.server.error.alertReceived == p.client.error.alertSent);
            });
            sc.spawn(() {
                ubyte[40] noise = 23; // not a record of this version
                const(ubyte)[][1] segments = [noise[]];
                assert(!p.server._stream.sendAll(segments[]).hasError);
            });
            ubyte[3000] bytes;
            foreach (i, ref b; bytes)
                b = patterned(i);
            assert(p.client.sendAll(bytes[]).accepted == bytes.length);
        })(sched).hasError);
        assert(p.client.say("more").status.error.kind == ErrorKind.other);
    }, SimLink(capacity: narrow));
}

/// A stream that records what is sent.
private struct Tap(S)
{
    S stream;
    ubyte[]* sent;

    IoResult!uint recvInto(scope ubyte[] memory) => stream.recvInto(memory);

    SendResult sendAll(scope const(ubyte)[][] segments...)
    {
        foreach (s; segments)
            *sent ~= s;
        return stream.sendAll(segments);
    }

    IoResult!void shutdownSend() => stream.shutdownSend();
    IoResult!SockAddr localAddress() const => stream.localAddress();
    IoResult!SockAddr peerAddress() const => stream.peerAddress();
    void close() => stream.close();
}

/// The lengths of the records in `wire`.
private size_t[] records(const(ubyte)[] wire) @safe pure
{
    size_t[] lengths;
    while (wire.length)
    {
        assert(wire[0] == 23, "not application data");
        lengths ~= wire[3] << 8 | wire[4];
        wire = wire[5 + lengths[$ - 1] .. $];
    }
    return lengths;
}

/// TLA3: as few records as the bytes need.
@("stream.simulated.records")
@system unittest
{
    auto sides = Sides.make;
    simulated((ref sched, ref net, ref clock) {
        auto raw = plain(sched, net);
        ubyte[] wire;
        assert(!withScope!((ref sc) {
            sc.spawn(() {
                auto server = move(acceptTls(sched, move(raw.server), sides.server).value);
                cast(void) receivePattern(server);
            });
            auto client = move(connectTls(sched, Tap!(Sim.Stream)(move(raw.client), &wire), sides.client,
                peer).value);
            enum size_t overhead = 17; // the kind of the content, and the tag
            // Three pieces of 100, of 40,000 and of one full record.
            static immutable size_t[][3] expected = [
                [100 + overhead],
                [16_384 + overhead, 16_384 + overhead, 40_000 - 2 * 16_384 + overhead],
                [16_384 + overhead],
            ];
            size_t at;
            foreach (i, length; [100, 40_000, 16_384])
            {
                wire = null;
                auto bytes = new ubyte[length];
                foreach (j, ref b; bytes)
                    b = patterned(at + j);
                at += length;
                const(ubyte)[][3] segments = [bytes[0 .. 10], bytes[10 .. 90], bytes[90 .. $]];
                assert(!client.sendAll(segments[]).hasError);
                assert(records(wire) == expected[i]);
            }
            client.close();
        })(sched).hasError);
    });
}

/// TLA1: a cancelled send says how much it took, and the stream goes on.
@("stream.simulated.cancelledSendIsExact")
@system unittest
{
    auto sides = Sides.make;
    foreach (capacity; [narrow, 16_000, 40_000])
        simulated((ref sched, ref net, ref clock) {
            auto p = secured(sched, net, sides);
            enum size_t length = 100_000;
            auto bytes = new ubyte[length];
            foreach (i, ref b; bytes)
                b = patterned(i);
            size_t accepted;
            assert(withDeadline!((ref sc) {
                const(ubyte)[][2] segments = [bytes[0 .. 77], bytes[77 .. $]];
                auto r = p.client.sendAll(segments[]);
                assert(r.status.error.kind == ErrorKind.cancelled);
                accepted = r.accepted;
            })(sched, 5.msecs).hasError);
            assert(accepted > 0 && accepted < length);
            assert(!withScope!((ref sc) {
                sc.spawn(() { assert(receivePattern(p.server) == length); });
                const(ubyte)[][1] rest = [bytes[accepted .. $]];
                assert(!p.client.sendAll(rest[]).hasError);
                assert(!p.client.shutdownSend.hasError);
            })(sched).hasError);
            p.server.close();
            p.client.close();
        }, SimLink(capacity: capacity));
}

/// TLA4: a handshake with a peer that says nothing, or that goes, ends, and
/// leaves nothing open.
@("stream.simulated.handshakeEnds")
@system unittest
{
    auto sides = Sides.make;
    const at = ipv4("192.0.2.1", 443);
    simulated((ref sched, ref net, ref clock) {
        net.script(at, SimBehaviour(SimBehaviour.Kind.silent));
        auto stream = move(net.connect(at).value);
        const before = clock.now;
        auto outcome = withDeadline!((ref sc) {
            auto r = connectTls(sched, move(stream), sides.client, peer);
            assert(r.error.ofTransport && r.error.io.kind == ErrorKind.cancelled);
            assert(net.openHandles == 0);
        })(sched, 30.msecs);
        assert(outcome.error.isTimeout && clock.now - before == 30.msecs);
    });
    simulated((ref sched, ref net, ref clock) {
        net.script(at, SimBehaviour(SimBehaviour.Kind.closes));
        auto r = connectTls(sched, move(net.connect(at).value), sides.client, peer);
        assert(r.error.ofTransport && r.error.io.kind == ErrorKind.connectionReset);
    });
}

/// TLE8 over the wire: both sides learn why there is no connection.
@("stream.simulated.refusalsReachThePeer")
@system unittest
{
    auto sides = Sides.make;
    simulated((ref sched, ref net, ref clock) {
        auto raw = plain(sched, net);
        assert(!withScope!((ref sc) {
            sc.spawn(() {
                auto r = acceptTls(sched, move(raw.server), sides.server);
                // With TLS 1.3 the server may be done before the client's verdict.
                if (r.hasError)
                    assert(r.error.tls.kind == TlsErrorKind.peerAlert);
                else
                {
                    ubyte[1] memory;
                    assert(r.value.recvInto(memory[]).error.kind == ErrorKind.other);
                    assert(r.value.error.kind == TlsErrorKind.peerAlert);
                    assert(r.value.error.alertReceived == 42);
                }
            });
            auto r = connectTls(sched, move(raw.client), sides.client, peer("other.test"));
            assert(!r.error.ofTransport && r.error.tls.kind == TlsErrorKind.wrongName);
            assert(r.error.tls.alertSent == 42);
        })(sched).hasError);
    });
    // A mistake of the caller closes the stream as well.
    simulated((ref sched, ref net, ref clock) {
        auto raw = plain(sched, net);
        auto r = connectTls(sched, move(raw.client), sides.client, PeerName.init);
        assert(r.error.tls.kind == TlsErrorKind.configuration);
        assert(net.openHandles == 1);
    });
}

/// TLA5: a peer that does not receive delays the end for one second, also when
/// the caller is cancelled already.
@("stream.simulated.closeWaitsNoLongerThanItsLimit")
@system unittest
{
    auto sides = Sides.make;
    foreach (cancelled; [false, true])
        simulated((ref sched, ref net, ref clock) {
            auto p = secured(sched, net, sides);
            assert(withDeadline!((ref sc) {
                ubyte[2 * narrow] tooMuch;
                assert(p.client.sendAll(tooMuch[]).status.error.kind == ErrorKind.cancelled);
                if (cancelled)
                    closeTimed(p.client, clock, tlsCloseLimit);
            })(sched, 5.msecs).hasError);
            if (!cancelled)
                closeTimed(p.client, clock, tlsCloseLimit);
        }, SimLink(capacity: narrow));
    // One that receives does not, and learns of the end from the cancelled side.
    simulated((ref sched, ref net, ref clock) {
        auto p = secured(sched, net, sides);
        assert(withDeadline!((ref sc) {
            ubyte[1] memory;
            assert(p.client.recvInto(memory[]).error.kind == ErrorKind.cancelled);
            closeTimed(p.client, clock, Duration.zero);
        })(sched, 5.msecs).hasError);
        assert(p.server.hear == "" && !p.server.isTruncated);
    });
}

private void closeTimed(S, Clk)(ref S stream, ref Clk clock, Duration expected)
{
    const before = clock.now;
    stream.close();
    assert(clock.now - before == expected);
}

/// TLV7 over streams: the store gives a session to an equal service only.
@("stream.simulated.resumption")
@system unittest
{
    auto sides = Sides.make;
    simulated((ref sched, ref net, ref clock) {
        TlsSessionStore store;
        auto options = TlsConnectOptions(sessions: &store, service: 443);

        bool resumed(ushort service)
        {
            options.service = service;
            auto p = secured(sched, net, sides, options);
            assert(!p.server.say("hello").hasError); // the tickets come with it
            assert(p.client.hear == "hello");
            const was = p.client.connection.isResumed;
            p.client.close();
            p.server.close();
            return was;
        }

        assert(!resumed(443) && store.length > 0);
        assert(resumed(443));
        assert(!resumed(8443), "another service");
        assert(resumed(8443));
    });
}

/// TLA4, EHN29: the handshake decides which connection attempt wins.
@("stream.simulated.connectHost")
@system unittest
{
    auto sides = Sides.make;
    simulated((ref sched, ref net, ref clock) {
        static struct Shake
        {
            TestSched* exec;
            TlsClientConfig config;

            TlsStreamResult!(Sim.Stream, TestSched) opCall(Sim.Stream stream)
                => connectTls(*exec, move(stream), config, peer);
        }

        auto names = SimResolver!(TestSched.Waker)(sched.waker());
        names.answer(host, AddressFamily.ipv6, null);
        names.answer(host, AddressFamily.ipv4, [ipv4("192.0.2.1", 0), ipv4("192.0.2.2", 0)]);
        net.script(ipv4("192.0.2.1", 443), SimBehaviour(SimBehaviour.Kind.silent));
        auto listener = move(net.listen(ipv4("192.0.2.2", 443)).value);
        assert(!withScope!((ref sc) {
            sc.spawn(() {
                auto server = move(acceptTls(sched, move(listener.accept.value), sides.server).value);
                assert(server.hear == "");
                server.close();
            });
            Shake shake = {exec: &sched, config: sides.client};
            auto made = connectHost(sched, net, names, clock, host, 443, shake,
                AnyAddress.init);
            assert(made.value.peerAddress.value == ipv4("192.0.2.2", 443));
            made.value.close();
        })(sched).hasError);
    });
}

/// The same over the loop, with data that fills every buffer on the way.
@("stream.loopback.bothWays")
@system unittest
{
    auto sides = Sides.make;
    onLoop((ref sched, ref net) {
        auto p = secured(sched, net, sides);
        enum size_t length = 8 << 20;
        assert(!withScope!((ref sc) {
            sc.spawn(() { sendPattern(p.client, length, 200_000); assert(!p.client.shutdownSend.hasError); });
            sc.spawn(() { sendPattern(p.server, length, 70_000); assert(!p.server.shutdownSend.hasError); });
            sc.spawn(() { assert(receivePattern(p.client) == length); });
            assert(receivePattern(p.server) == length);
        })(sched).hasError);
        p.client.close();
        p.server.close();
    });
}

/// The programs of OpenSSL as the other side. In the configuration for AWS-LC they
/// are a TLS implementation of their own.
@("stream.loopback.opensslPrograms")
@system unittest
{
    import std.algorithm.searching : canFind, findSplitAfter;
    import std.conv : to;
    import std.process : Config, kill, Pid, pipe, spawnProcess, wait;
    import std.stdio : File;
    import std.string : strip;
    import sparkles.event_horizon.io : sleep;
    import sparkles.test_runner.skip : skipTest;
    import sparkles.test_utils.tmpfs : TmpFS;

    auto sides = Sides.make;
    auto disk = TmpFS.create();
    const issued = sides.authority.issue("DNS:" ~ host);
    disk.writeFileAt("authority.pem", sides.authority.pem);
    disk.writeFileAt("chain.pem", issued.chain);
    disk.writeFileAt("key.pem", issued.key);

    Pid start(string[] arguments, File input, File output)
    {
        try
            return spawnProcess("openssl" ~ arguments, input, output, File("/dev/null", "w"),
                null, Config.none, disk.dir);
        catch (Exception e)
        {
            skipTest("the program openssl cannot be run");
            assert(false);
        }
    }

    // Our client; the program sends back every line reversed.
    foreach (ref version_; ["-tls1_2", "-tls1_3"])
    {
        auto said = pipe(), heard = pipe();
        auto server = start(["s_server", "-accept", "127.0.0.1:0", "-cert", "chain.pem", "-key", "key.pem",
            "-alpn", "http/1.1", "-rev", version_], said.readEnd, heard.writeEnd);
        scope (exit)
        {
            kill(server);
            wait(server);
        }
        ushort port;
        while (port == 0)
        {
            const line = heard.readEnd.readln;
            assert(line.length, "the program ended");
            if (line.canFind("ACCEPT"))
                port = line.findSplitAfter("127.0.0.1:")[1].strip.to!ushort;
        }
        onLoop((ref sched, ref net) {
            assert(!withDeadline!((ref sc) {
                auto stream = move(connectTls(sched, move(net.connect(ipv4("127.0.0.1", port)).value),
                    sides.client, peer).value);
                assert(stream.connection.protocolVersion == (version_ == "-tls1_2" ? "TLSv1.2" : "TLSv1.3"));
                assert(stream.connection.protocol == "http/1.1");
                assert(!stream.say("never odd\n").hasError);
                assert(stream.hear == "ddo reven\n");
                stream.close();
            })(sched, 10.seconds).hasError);
        });
    }

    // Our server; the program checks our certificate and ends when we do.
    foreach (ref version_; ["-tls1_2", "-tls1_3"])
        onLoop((ref sched, ref net) {
            auto listener = move(net.listen(ipv4("127.0.0.1", 0)).value);
            auto said = pipe(), heard = pipe();
            auto client = start(["s_client", "-connect", "127.0.0.1:" ~ listener.localAddress.value.port.to!string,
                "-servername", host, "-verify_hostname", host, "-CAfile", "authority.pem",
                "-verify_return_error", "-quiet", "-alpn", "h2", version_], said.readEnd, heard.writeEnd);
            assert(!withDeadline!((ref sc) {
                auto stream = move(acceptTls(sched, move(listener.accept.value), sides.server).value);
                assert(stream.connection.protocol == "h2");
                assert(!stream.say("greetings\n").hasError);
                assert(heard.readEnd.readln == "greetings\n");
                said.writeEnd.writeln("hello");
                said.writeEnd.flush();
                assert(stream.hear == "hello\n");
                stream.close();
            })(sched, 10.seconds).hasError);
            assert(wait(client) == 0, "the program did not accept the end");
        });
}

private __gshared ManualResetEvent released;
private shared uint asked, answered;

private TrustVerdict heldVerdict(ref const PeerChain chain, in PeerName name, long at) @trusted nothrow @nogc
{
    import core.atomic : atomicOp;

    atomicOp!"+="(asked, 1);
    released.wait();
    // What it was asked is its own, whatever became of the connection.
    const intact = chain.length == 1 && name.text == host && (at == someTime || !systemTakesTime);
    atomicOp!"+="(answered, 1);
    return intact ? TrustVerdict.trusted : TrustVerdict.refused;
}

private enum long someTime = systemTakesTime ? 12_345 : long.min;

private TlsConnectOptions judged(Judge judge, long at = long.min) @safe
{
    auto options = TlsConnectOptions(at: at);
    options.judge = judge;
    return options;
}

/// TLV5: a verdict that takes long holds up nobody else, a caller that gives up
/// leaves at once, and what comes too late touches nothing.
@("stream.verdict.takesLong")
@system unittest
{
    import core.atomic : atomicLoad;
    import sparkles.event_horizon.io : sleep;

    auto sides = Sides.make(Decider.system);
    onLoop((ref sched, ref net) {
        released.reset();
        {
            auto raw = plain(sched, net);
            uint ticks;
            auto outcome = withDeadline!((ref sc) {
                sc.spawn(() { cast(void) acceptTls(sched, move(raw.server), sides.server); });
                // Turns of the loop while the judge thinks; then the caller gives up.
                sc.spawn(() {
                    while (ticks < 5)
                    {
                        if (sleep(sched, 1.msecs).hasError)
                            return;
                        ticks += atomicLoad(asked);
                    }
                    sc.cancel();
                });
                auto r = connectTls(sched, move(raw.client), sides.client, peer,
                    judged(&heldVerdict, someTime));
                assert(r.error.ofTransport && r.error.io.kind == ErrorKind.cancelled);
            })(sched, 10.seconds);
            assert(!outcome.hasError, "the judge was not asked, or the loop stood still");
            assert(ticks == 5 && atomicLoad(asked) == 1 && atomicLoad(answered) == 0);
        }
        // The next one waits for its answer, which the first one's release brings.
        assert(!withScope!((ref sc) {
            sc.spawn(() {
                cast(void) sleep(sched, 20.msecs);
                released.set();
            });
            auto p = secured(sched, net, sides, judged(&heldVerdict, someTime));
            assert(!p.server.say("trusted").hasError && p.client.hear == "trusted");
            p.client.close();
            p.server.close();
        })(sched).hasError);
        while (atomicLoad(answered) < 2)
            cast(void) sleep(sched, 1.msecs);
    });
}

/// TLV5: a refusal ends the handshake with its reason.
@("stream.verdict.refusal")
@system unittest
{
    auto sides = Sides.make(Decider.system);
    onLoop((ref sched, ref net) {
        auto raw = plain(sched, net);
        assert(!withScope!((ref sc) {
            sc.spawn(() { cast(void) acceptTls(sched, move(raw.server), sides.server); });
            static TrustVerdict revoked(ref const PeerChain, in PeerName, long) @safe nothrow @nogc
                => TrustVerdict.revoked;
            auto r = connectTls(sched, move(raw.client), sides.client, peer, judged(&revoked));
            assert(r.error.tls.kind == TlsErrorKind.untrusted && r.error.tls.alertSent == 44);
        })(sched).hasError);
    });
}

/// TLV3: the system's trust, without its files being read on the loop's thread.
@("stream.awaitSystemTrust")
@system unittest
{
    onLoop((ref sched, ref net) {
        auto here = systemTrust();
        auto there = awaitSystemTrust();
        assert(there.hasValue == here.hasValue);
        if (there.hasError)
            assert(there.error.wasAnswered && there.error.tried.text == here.error.text);
        assert(withDeadline!((ref sc) {
            sc.cancel();
            assert(awaitSystemTrust().error.io.kind == ErrorKind.cancelled);
        })(sched, 1.seconds).hasError == false);
    });
}

@("stream.TlsFailure.toString")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkToString;

    checkToString(TlsFailure(TlsError(TlsErrorKind.expired, "too old")), "expired: too old");
    checkToString(TlsFailure(TlsError.init, IoError(ErrorKind.other, 5, OpKind.recv, IoErrorStage.completion,
        "lost")), "transport: lost, code 5");
}
