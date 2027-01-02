/**
One set of scenarios for the streams of `SimNet` and of `RingNet`
(networking.md §10): the simulated network is only worth testing against while
it behaves as the systems do, and here both run the same code. The checks of
each network alone follow.

The scenarios are templates, declared in every build so that the library and a
consumer's `-unittest` compile agree on them (build-graph BGV4).
*/
module sparkles.event_horizon.net_test;

version (Posix) version = EhNetTest;
version (Windows) version = EhNetTest;
version (EhNetTest)  :

import core.lifetime : move;
import core.time : MonoTime, msecs, seconds;

import sparkles.event_horizon.clock : TestClock;
import sparkles.event_horizon.errors : ErrorKind, ioErr, IoResult, ioOk, OpKind;
import sparkles.event_horizon.live : RingClock;
import sparkles.event_horizon.net;
import sparkles.event_horizon.sched : Sched, schedOrSkip;
import sparkles.event_horizon.schedule : race;
import sparkles.event_horizon.scope_ : withDeadline, withScope;
import sparkles.event_horizon.sim_net;
import sparkles.event_horizon.socket : RingNet;
import sparkles.event_horizon.testing : TestSched, advanceAndSettle;
import sparkles.test_runner.attributes : serial;

private alias SimWaker = TestSched.Waker;
private alias Sim = SimNet!SimWaker;

static assert(isNet!RingNet);
static assert(isNet!Sim);

// A stream has one owner (EHN5): copying one does not compile.
static assert(!__traits(compiles, (ref RingNet.Stream s) { auto copy = s; }));
static assert(!__traits(compiles, (ref RingNet.Listener l) { auto copy = l; }));
static assert(!__traits(compiles, (ref Sim.Stream s) { auto copy = s; }));

/// The loopback address of each IP family, any port.
private SockAddr[2] loopbacks() @safe pure nothrow @nogc
    => [ipv4("127.0.0.1", 0), ipv6("::1", 0)];

/// The addresses that the simulated network has: a path as well.
private SockAddr[3] simulatedAddresses() @safe pure nothrow @nogc
    => [ipv4("127.0.0.1", 0), ipv6("::1", 0), unixSocket("/run/sim.sock").value];

/// A path that no other test uses.
private string freshPath() @safe
{
    import core.atomic : atomicOp;
    import std.conv : text;
    import std.file : tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;

    static shared uint serial;
    const n = (() @trusted => serial.atomicOp!"+="(1))();
    return buildPath(tempDir, text("sparkles-", thisProcessID, "-", n, ".sock"));
}

/// Runs `scenario` on a simulated network of `link`, once per family, and
/// checks that it leaves nothing behind (EHN41).
private void simulated(alias scenario)(SimLink link = SimLink.init) @system
{
    foreach (at; simulatedAddresses)
    {
        TestSched sched;
        auto net = Sim(sched.waker());
        net.link(link);
        auto clock = TestClock!SimWaker(sched.waker());
        bool done;
        sched.run(() {
            scenario(sched, net, clock, at);
            done = true;
        });
        advanceAndSettle(sched, clock);
        assert(done, "the scenario did not reach its end");
        assert(net.openHandles == 0, "a stream or a listener was left open");
        assert(net.lentSlices == 0 && net.parkedFibers == 0);
        assert(sched.liveFibers == 0);
    }
}

/// Runs `scenario` on this machine's loopback, once per family it has.
private void onLoopback(alias scenario)() @system
{
    foreach (at; loopbacks)
    {
        Sched s;
        schedOrSkip(s);
        bool done;
        auto r = s.run(() {
            auto net = RingNet(&s);
            auto clock = RingClock(&s);
            if (!hasFamily(net, at))
            {
                assert(at.family == AddressFamily.ipv6, "no IPv4 loopback here");
                done = true;
                return;
            }
            scenario(s, net, clock, at);
            done = true;
        });
        assert(!r.hasError);
        assert(done, "the scenario did not reach its end");
    }
}

/// Runs `scenario` over a Unix-domain socket of this machine, and checks that
/// its file is gone afterwards. Without such sockets, listening is refused.
private void onUnixSocket(alias scenario)() @system
{
    import std.file : exists;

    const path = freshPath;
    const at = unixSocket(path).value;
    Sched s;
    schedOrSkip(s);
    bool done;
    auto r = s.run(() {
        auto net = RingNet(&s);
        auto clock = RingClock(&s);
        version (Windows)
        {
            assert(net.listen(at).error.kind == ErrorKind.unsupported);
            assert(net.connect(at).error.kind == ErrorKind.unsupported);
        }
        else
            scenario(s, net, clock, at);
        done = true;
    });
    assert(!r.hasError);
    assert(done, "the scenario did not reach its end");
    assert(!path.exists, "the listener left its file behind");
}

private bool hasFamily(ref RingNet net, SockAddr at) @safe
{
    auto listener = net.listen(at);
    if (listener.hasValue)
        return true;
    const kind = listener.error.kind;
    assert(kind == ErrorKind.unsupported || kind == ErrorKind.addressUnavailable);
    return false;
}

/// A connected pair of streams; `client` connected.
private struct Pair(N)
{
    N.Stream client, server;
}

private Pair!N connected(X, N)(ref X exec, ref N net, SockAddr at,
    StreamOptions options = StreamOptions.init, ListenOptions listening = ListenOptions.init)
{
    auto listener = move(net.listen(at, listening).value);
    const bound = listener.localAddress.value;
    assert(!bound.isIp || bound.port != 0, "port 0 lets the network choose one (EHN9)");
    Pair!N pair;
    auto outcome = withScope!((ref sc) {
        sc.spawn(() { pair.server = move(listener.accept.value); });
        pair.client = move(net.connect(bound, options).value);
    })(exec);
    assert(!outcome.hasError);
    assert(pair.client.peerAddress.value == bound);
    assert(pair.server.localAddress.value == bound);
    assert(pair.server.peerAddress.value == pair.client.localAddress.value);
    return move(pair);
}

/// The byte at position `i` of every test stream: its period fits no buffer.
private ubyte patterned(size_t i) @safe pure nothrow @nogc => cast(ubyte)(i % 251);

private ubyte[] pattern(size_t length) @safe pure nothrow
{
    auto bytes = new ubyte[length];
    foreach (i, ref b; bytes)
        b = patterned(i);
    return bytes;
}

/// Receives to the end and returns how many bytes came, checking each.
private size_t drainPattern(S)(ref S stream, size_t from = 0)
{
    ubyte[4096] memory;
    size_t total = from;
    for (;;)
    {
        auto got = stream.recvInto(memory);
        assert(got.hasValue, "the stream failed before its end");
        if (got.value == 0)
            return total - from;
        foreach (b; memory[0 .. got.value])
            assert(b == patterned(total++), "a byte was lost, repeated or moved");
    }
}

/// Ends the connection with a reset instead of in order.
private void abort(ref Sim.Stream stream) @safe => stream.reset();

/// ditto
private void abort(ref RingNet.Stream stream) @trusted
{
    version (Windows)
        import core.sys.windows.winsock2 : linger, setsockopt, SO_LINGER, SOL_SOCKET;
    else
        import core.sys.posix.sys.socket : linger, setsockopt, SO_LINGER, SOL_SOCKET;

    linger now;
    now.l_onoff = 1;
    now.l_linger = 0;
    assert(setsockopt(stream.fd, SOL_SOCKET, SO_LINGER, &now, now.sizeof) == 0);
    stream.close();
}

// ── the scenarios ───────────────────────────────────────────────────────────

/// EHN11, EHN12: a client ends its direction and still gets the answer.
private void halfClose(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    auto outcome = withScope!((ref sc) {
        sc.spawn(() {
            assert(drainPattern(pair.server) == 1000);
            assert(!pair.server.sendAll(pattern(500)).hasError);
            pair.server.close();
        });
        assert(!pair.client.sendAll(pattern(1000)).hasError);
        assert(!pair.client.shutdownSend().hasError);
        assert(drainPattern(pair.client) == 500);
    })(exec);
    assert(!outcome.hasError);
}

/// EHN10: sixteen segments, empty ones among them, reach a slow reader whole.
private template gathered(size_t total)
{
    void gathered(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
    {
        auto pair = connected(exec, net, at);
        auto bytes = pattern(total);
        const(ubyte)[][maxSendSegments] segments;
        // Uneven pieces; the fifth and the last stay empty.
        size_t taken;
        foreach (i, ref s; segments[0 .. $ - 1])
        {
            if (i == 4)
                continue;
            const n = i == segments.length - 2 ? total - taken : total / 32 * (i % 3 + 1);
            s = bytes[taken .. taken + n];
            taken += n;
        }
        assert(taken == total);

        auto outcome = withScope!((ref sc) {
            sc.spawn(() {
                auto sent = pair.client.sendAll(segments);
                assert(!sent.hasError && sent.accepted == total);
                assert(!pair.client.shutdownSend().hasError);
            });
            assert(!clock.sleep(5.msecs).hasError); // the pipe fills meanwhile
            assert(drainPattern(pair.server) == total);
        })(exec);
        assert(!outcome.hasError);
    }
}

/// EHN10, EHN6: a send to a peer that does not read is cancelled. The loop goes
/// on meanwhile, or the deadline would not fire, and the reported count is what
/// the peer finds. The accepted end sends, because its socket is the one that
/// a backend could have left blocking.
private void cancelledSend(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    enum size_t total = 32 << 20; // more than any system buffers
    auto pair = connected(exec, net, at);
    auto bytes = pattern(total);
    SendResult sent;
    auto outcome = withDeadline!((ref sc) {
        sent = pair.server.sendAll(bytes[0 .. 100], bytes[100 .. $]);
    })(exec, 50.msecs);
    assert(outcome.hasError && outcome.error.isTimeout);
    assert(sent.hasError && sent.status.error.kind == ErrorKind.cancelled);
    assert(sent.accepted > 0 && sent.accepted < total);
    pair.server.close();
    assert(drainPattern(pair.client) == sent.accepted,
        "the count differs from what the peer received");
}

/// EHN12, EHN40: an orderly end, a reset and silence are three results.
private void threeEndings(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    ubyte[16] memory;
    {
        auto pair = connected(exec, net, at);
        pair.server.close();
        assert(pair.client.recvInto(memory).value == 0);
        assert(pair.client.recvInto(memory).value == 0, "the end stays the end");
    }
    {
        auto pair = connected(exec, net, at);
        abort(pair.server);
        assert(pair.client.recvInto(memory).error.kind == ErrorKind.connectionReset);
    }
    {
        auto pair = connected(exec, net, at);
        auto outcome = withDeadline!((ref sc) {
            assert(pair.client.recvInto(memory).error.kind == ErrorKind.cancelled);
        })(exec, 20.msecs);
        assert(outcome.hasError && outcome.error.isTimeout);
    }
}

/// EHN12, EHN47: an orderly end over a Unix-domain socket. A peer that closes
/// before it has read everything resets the connection on some systems and ends
/// it in order on others; it is never anything else.
private void unixEndings(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    ubyte[16] memory;
    {
        auto pair = connected(exec, net, at);
        assert(pair.client.localAddress.value.unixPath.length == 0, "it is bound to nothing");
        pair.server.close();
        assert(pair.client.recvInto(memory).value == 0);
        assert(pair.client.recvInto(memory).value == 0, "the end stays the end");
    }
    {
        auto pair = connected(exec, net, at);
        assert(!pair.client.sendAll(pattern(4)).hasError);
        assert(!clock.sleep(1.msecs).hasError);
        pair.server.close();
        auto got = pair.client.recvInto(memory);
        assert(got.hasValue ? got.value == 0 : got.error.kind == ErrorKind.connectionReset);
    }
}

/// EHN12: a reset also ends a receive that is already waiting.
private void resetWhileWaiting(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    auto outcome = withScope!((ref sc) {
        sc.spawn(() {
            ubyte[16] memory;
            assert(pair.client.recvInto(memory).error.kind == ErrorKind.connectionReset);
        });
        assert(!clock.sleep(5.msecs).hasError);
        abort(pair.server);
    })(exec);
    assert(!outcome.hasError);
}

/// EHN13: sending to a peer that is gone fails, at the latest once the peer's
/// answer to the first bytes has come back.
private void peerGone(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    pair.server.close();
    SendResult sent;
    foreach (_; 0 .. 100)
    {
        sent = pair.client.sendAll(pattern(10));
        if (sent.hasError)
            break;
        assert(!clock.sleep(2.msecs).hasError);
    }
    assert(sent.hasError && sent.status.error.kind == ErrorKind.connectionReset);
    assert(sent.accepted == 0);
}

/// EHN14: a closed port and a port in use. A path has no socket any more once
/// its listener is closed (EHN47).
private void refusedAndInUse(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto listener = move(net.listen(at).value);
    const bound = listener.localAddress.value;
    assert(net.listen(bound).error.kind == ErrorKind.addressInUse);
    listener.close();
    assert(net.connect(bound).error.kind
        == (bound.isIp ? ErrorKind.connectionRefused : ErrorKind.notFound));
    assert(net.listen(bound).hasValue, "a closed listener gives its port back");
}

/// EHN5, EHN45: each accepted stream belongs to a child of its own, which uses
/// it after the accepting loop has ended.
private void handedOver(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    enum uint count = 10;
    auto listener = move(net.listen(at).value);
    const bound = listener.localAddress.value;
    uint accepted, served;
    auto outcome = withScope!((ref sc) {
        foreach (_; 0 .. count)
            sc.spawn(() {
                auto client = move(net.connect(bound).value);
                while (accepted < count)
                    assert(!clock.sleep(1.msecs).hasError);
                assert(!client.sendAll(pattern(100)).hasError);
                assert(!client.shutdownSend().hasError);
                assert(drainPattern(client) == 100);
            });
        foreach (_; 0 .. count)
        {
            auto stream = listener.accept();
            ++accepted;
            sc.spawnWith(move(stream.value), (ref N.Stream mine) {
                assert(drainPattern(mine) == 100);
                assert(accepted == count, "the accepting loop has ended by now");
                assert(!mine.sendAll(pattern(100)).hasError);
                ++served;
            });
        }
    })(exec);
    assert(!outcome.hasError);
    assert(served == count);
}

/// EHN15: a receiver lends what arrives, one slice at a time.
private void lending(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    auto outcome = withScope!((ref sc) {
        sc.spawn(() {
            assert(!pair.client.sendAll(pattern(3000)).hasError);
            assert(!pair.client.shutdownSend().hasError);
        });
        auto receiver = Receiver!(N.Stream)(pair.server, 256);
        assert(receiver.idleBytes == 256);
        size_t total;
        // The first bytes go to the caller's memory, the others are lent.
        ubyte[100] first;
        auto got = receiver.into(first);
        foreach (b; first[0 .. got.value])
            assert(b == patterned(total++));
        for (;;)
        {
            auto slice = receiver.next();
            assert(slice.hasValue);
            if (slice.value.length == 0)
                break;
            foreach (b; slice.value)
                assert(b == patterned(total++));
        }
        assert(total == 3000);
        assert(receiver.next().value.length == 0, "the end stays the end");
    })(exec);
    assert(!outcome.hasError);
}

/// EHN5: an operation cancelled by its scope leaves its stream usable.
private void usableAfterCancel(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    ubyte[16] memory;
    auto outcome = withDeadline!((ref sc) {
        assert(pair.client.recvInto(memory).error.kind == ErrorKind.cancelled);
        // A cancelled scope starts nothing new.
        assert(pair.client.recvInto(memory).error.kind == ErrorKind.cancelled);
        assert(pair.client.sendAll(pattern(4)).status.error.kind == ErrorKind.cancelled);
        assert(net.connect(at).error.kind == ErrorKind.cancelled);
    })(exec, 10.msecs);
    assert(outcome.hasError);
    assert(!pair.server.sendAll(pattern(4)).hasError);
    assert(pair.client.recvInto(memory).value == 4);
}

/// EHN5: a cancellation does not hide what has arrived. Whoever watches a quiet
/// connection relies on that when it stops: a peer that has gone is seen.
private void arrivedBeforeCancel(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    foreach (isEnd; [false, true])
    {
        auto pair = connected(exec, net, at);
        IoResult!uint got = ioErr!uint(ErrorKind.other, OpKind.recv);
        auto watching = withScope!((ref sc) {
            sc.spawn(() {
                ubyte[16] memory;
                got = pair.client.recvInto(memory);
            });
            assert(!clock.sleep(1.msecs).hasError);
            if (isEnd)
                assert(!pair.server.shutdownSend.hasError);
            else
                assert(!pair.server.sendAll(pattern(4)).hasError);
            awaitDelivery(pair.client);
            sc.cancel();
        })(exec);
        assert(!got.hasError && got.value == (isEnd ? 0 : 4));
    }
}

/// Blocks the thread, and so the loop, until something has arrived at `stream`. The
/// loopback of macOS delivers on a thread of its own, after the sender has gone on. That
/// of Linux delivers at once, and the ring may have taken the bytes already.
private void awaitDelivery(S)(ref S stream)
{
    version (OSX)
        static if (is(S == RingNet.Stream))
        {
            import core.sys.posix.poll : poll, pollfd, POLLIN;

            auto waited = pollfd(stream.fd, POLLIN);
            assert((() @trusted => poll(&waited, 1, 10_000))() == 1);
        }
}

/// EHN5: one fiber at a time accepts, receives or sends. On a real socket of a
/// readiness backend a second one would take the place of the first, which then
/// waited for ever.
private void oneFiberPerDirection(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    import core.exception : AssertError;

    static bool refused(scope void delegate() second)
    {
        try
            second();
        catch (AssertError)
            return true;
        return false;
    }

    auto listener = move(net.listen(at).value);
    const bound = listener.localAddress.value;
    auto accepting = withScope!((ref sc) {
        sc.spawn(() { assert(listener.accept().hasValue); });
        assert(!clock.sleep(1.msecs).hasError);
        assert(refused(() { cast(void) listener.accept(); }));
        assert(net.connect(bound).hasValue, "the first fiber still accepts");
    })(exec);
    assert(!accepting.hasError);

    listener.close();
    auto pair = connected(exec, net, at);
    auto receiving = withScope!((ref sc) {
        sc.spawn(() {
            ubyte[16] memory;
            assert(pair.client.recvInto(memory).value == 4);
        });
        assert(!clock.sleep(1.msecs).hasError);
        ubyte[16] other;
        assert(refused(() { cast(void) pair.client.recvInto(other); }));
        assert(!pair.client.sendAll(pattern(4)).hasError, "the other direction is free");
        assert(!pair.server.sendAll(pattern(4)).hasError);
    })(exec);
    assert(!receiving.hasError);
}

@("net.sim.scenarios")
@system unittest
{
    simulated!halfClose;
    simulated!threeEndings;
    simulated!resetWhileWaiting;
    simulated!peerGone;
    simulated!refusedAndInUse;
    simulated!handedOver;
    simulated!lending;
    simulated!usableAfterCancel;
    simulated!arrivedBeforeCancel;
    simulated!cancelledSend;
    simulated!oneFiberPerDirection;
}

@("net.sim.scenarios.links")
@system unittest
{
    // The same results whatever the pieces and the delay (EHN38).
    foreach (segment; [1, 2, 7, 1000])
        foreach (capacity; [1, 5, 4096])
        {
            const link = SimLink(capacity: capacity, segmentSize: segment, latency: 3.msecs);
            simulated!(gathered!(6000))(link);
            simulated!halfClose(link);
            simulated!lending(link);
        }
}

// ── the simulation's own times, computed by hand ────────────────────────────

/// EHN38: ten bytes fill the pipe, two more wait for room, and everything
/// arrives in segments of four one latency after it was sent.
private void timesOnALink(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    const start = clock.now;
    long elapsed() => (clock.now - start).total!"msecs";

    auto outcome = withScope!((ref sc) {
        sc.spawn(() {
            assert(pair.client.sendAll(pattern(10)).accepted == 10);
            assert(elapsed == 0, "a pipe with room takes the bytes at once");
            assert(pair.client.sendAll(pattern(12)[10 .. 12]).accepted == 2);
            assert(elapsed == 3, "the first receive makes room");
            assert(!pair.client.shutdownSend().hasError);
        });
        ubyte[100] memory;
        static immutable uint[5] sizes = [4, 4, 2, 2, 0];
        static immutable long[5] times = [3, 3, 3, 6, 6];
        foreach (i, size; sizes)
        {
            assert(pair.server.recvInto(memory).value == size);
            assert(elapsed == times[i]);
        }
    })(exec);
    assert(!outcome.hasError);
}

@("net.sim.times.link")
@system unittest
{
    simulated!timesOnALink(SimLink(capacity: 10, segmentSize: 4, latency: 3.msecs));
}

/// EHN39, EHN41: each scripted answer comes at its time and is in the log.
private void scriptedAnswers(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    if (!at.isIp) // the scripted addresses differ in their port
        return;
    alias Kind = SimBehaviour.Kind;
    alias Outcome = SimAttempt.Outcome;
    const start = clock.now;
    long elapsed() => (clock.now - start).total!"msecs";

    const refusing = at.withPort(1), mute = at.withPort(2), nowhere = at.withPort(3),
        silent = at.withPort(4), closing = at.withPort(5), slow = at.withPort(6);
    net.script(refusing, SimBehaviour(Kind.refuse, 5.msecs));
    net.script(mute, SimBehaviour(Kind.never));
    net.script(nowhere, SimBehaviour(Kind.unreachable, 9.msecs));
    net.script(silent, SimBehaviour(Kind.silent, 2.msecs));
    net.script(closing, SimBehaviour(Kind.closes));
    net.script(slow, SimBehaviour(Kind.listener, 40.msecs));

    assert(net.connect(refusing).error.kind == ErrorKind.connectionRefused);
    assert(elapsed == 5);
    auto given = withDeadline!((ref sc) {
        assert(net.connect(mute).error.kind == ErrorKind.cancelled);
    })(exec, 20.msecs);
    assert(given.error.isTimeout && elapsed == 25);
    assert(net.connect(nowhere).error.kind == ErrorKind.unreachable);
    assert(elapsed == 25);

    {
        auto stream = move(net.connect(silent).value);
        assert(elapsed == 27);
        SendResult sent;
        auto full = withDeadline!((ref sc) {
            sent = stream.sendAll(pattern(64 * 1024 + 1));
        })(exec, 3.msecs);
        assert(full.error.isTimeout && sent.accepted == 64 * 1024 && elapsed == 30);
    }
    {
        auto stream = move(net.connect(closing).value);
        ubyte[8] memory;
        assert(stream.recvInto(memory).value == 0 && elapsed == 30);
    }
    {
        auto listener = move(net.listen(slow).value);
        auto stream = move(net.connect(slow).value);
        assert(elapsed == 70);
        assert(listener.accept().hasValue && elapsed == 70);
    }

    static struct Row { ushort port; long from, to; Outcome outcome; }
    static immutable Row[6] rows = [
        Row(1, 0, 5, Outcome.refused),
        Row(2, 5, 25, Outcome.cancelled),
        Row(3, 25, 25, Outcome.unreachable),
        Row(4, 25, 27, Outcome.connected),
        Row(5, 30, 30, Outcome.connected),
        Row(6, 30, 70, Outcome.connected),
    ];
    assert(net.attempts.length == rows.length);
    foreach (i, row; rows)
    {
        const seen = net.attempts[i];
        assert(seen.to.port == row.port && seen.outcome == row.outcome);
        assert(seen.startedAt - start == row.from.msecs);
        assert(seen.endedAt - start == row.to.msecs);
    }
}

@("net.sim.times.scriptedAnswers")
@system unittest
{
    simulated!scriptedAnswers;
}

/// EHN40: bytes that arrived before a reset are lost on some systems and can
/// still be read on others; the simulation has both.
private template bytesBeforeReset(bool lost)
{
    void bytesBeforeReset(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
    {
        auto pair = connected(exec, net, at);
        assert(!pair.server.sendAll(pattern(5)).hasError);
        pair.server.reset();
        assert(!clock.sleep(2.msecs).hasError);
        ubyte[8] memory;
        static if (!lost)
            assert(pair.client.recvInto(memory).value == 5);
        assert(pair.client.recvInto(memory).error.kind == ErrorKind.connectionReset);
    }
}

@("net.sim.bytesBeforeReset")
@system unittest
{
    simulated!(bytesBeforeReset!false)(SimLink(latency: 1.msecs));
    simulated!(bytesBeforeReset!true)(SimLink(latency: 1.msecs, resetDiscards: true));
}

/// EHN10: a send that waits for room when the peer resets the connection
/// reports what the pipe had taken.
private void resetWhileSending(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto pair = connected(exec, net, at);
    auto outcome = withScope!((ref sc) {
        sc.spawn(() {
            const sent = pair.client.sendAll(pattern(60), pattern(100));
            assert(sent.status.error.kind == ErrorKind.connectionReset);
            assert(sent.accepted == 100);
        });
        assert(!clock.sleep(5.msecs).hasError);
        pair.server.reset();
    })(exec);
    assert(!outcome.hasError);
}

@("net.sim.resetWhileSending")
@system unittest
{
    simulated!resetWhileSending(SimLink(capacity: 100, latency: 1.msecs));
}

/// EHN44: a receive from a silent peer that loses a race ends when the winner
/// does; `simulated` checks that no fiber is left.
private void raceAgainstSilence(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    net.script(at.withPort(4), SimBehaviour(SimBehaviour.Kind.silent));
    const start = clock.now;
    auto outcome = withScope!((ref sc) {
        auto won = race(sc,
            delegate IoResult!int() {
                auto stream = move(net.connect(at.withPort(4)).value);
                assert(net.openHandles == 1);
                ubyte[8] memory;
                assert(stream.recvInto(memory).error.kind == ErrorKind.cancelled);
                assert(clock.now - start == 10.msecs);
                return ioOk(1);
            },
            delegate IoResult!int() {
                assert(!clock.sleep(10.msecs).hasError);
                return ioOk(2);
            });
        assert(won.value == 2 && clock.now - start == 10.msecs);
        assert(net.openHandles == 0, "the loser's stream is closed (EHN5)");
    })(exec);
    assert(!outcome.hasError);
}

@("net.sim.raceAgainstSilence")
@system unittest
{
    simulated!raceAgainstSilence;
}

@("net.loopback.halfClose")
@system unittest
{
    onLoopback!halfClose;
    onUnixSocket!halfClose;
}

@("net.loopback.gatheredSend")
@system unittest
{
    onLoopback!(gathered!(8 << 20));
    onUnixSocket!(gathered!(8 << 20));
}

@("net.loopback.cancelledSendIsExact")
@system unittest
{
    onLoopback!cancelledSend;
    onUnixSocket!cancelledSend;
}

@("net.loopback.endings")
@system unittest
{
    onLoopback!threeEndings;
    onLoopback!resetWhileWaiting;
    onLoopback!usableAfterCancel;
    onUnixSocket!usableAfterCancel;
    onLoopback!arrivedBeforeCancel;
    onUnixSocket!arrivedBeforeCancel;
    onUnixSocket!unixEndings;
}

@("net.loopback.refusedAndInUse")
@system unittest
{
    onLoopback!refusedAndInUse;
    onUnixSocket!refusedAndInUse;
}

@("net.loopback.handedOver")
@system unittest
{
    onLoopback!handedOver;
    onUnixSocket!handedOver;
}

@("net.loopback.oneFiberPerDirection")
@system unittest
{
    onLoopback!oneFiberPerDirection;
    onUnixSocket!oneFiberPerDirection;
}

@("net.loopback.lending")
@system unittest
{
    onLoopback!lending;
    onUnixSocket!lending;
}

/// The signal is counted: its default action would end the process.
@("net.loopback.aSendToAGonePeerRaisesNoSignal")
@serial
@system unittest
{
    version (Posix)
    {
        import core.atomic : atomicLoad, atomicOp;
        import core.sys.posix.signal : sigaction, sigaction_t, sigemptyset, SIGPIPE;

        static shared uint raised;
        extern (C) static void count(int) nothrow @nogc
        {
            raised.atomicOp!"+="(1);
        }

        sigaction_t counting, previous;
        counting.sa_handler = &count;
        sigemptyset(&counting.sa_mask);
        assert(sigaction(SIGPIPE, &counting, &previous) == 0);
        scope (exit)
            sigaction(SIGPIPE, &previous, null);
        onLoopback!peerGone;
        onUnixSocket!peerGone;
        assert(atomicLoad(raised) == 0, "the send raised SIGPIPE");
    }
    else
        onLoopback!peerGone;
}

// ── what only a real system can show ────────────────────────────────────────

private int option(int fd, int level, int name) @trusted
{
    version (Windows)
        import core.sys.windows.winsock2 : getsockopt, socklen_t;
    else
        import core.sys.posix.sys.socket : getsockopt, socklen_t;

    int value;
    socklen_t size = value.sizeof;
    assert(getsockopt(fd, level, name, &value, &size) == 0);
    return value;
}

/// EHN8: every option is read back from both ends of a connection.
private void optionsReadBack(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    enum int tcp = 6;
    version (Windows)
        enum { socketLevel = 0xffff, keepAliveOn = 8, idle = 3, count = 16, interval = 17 }
    else version (OSX)
        enum { socketLevel = 0xffff, keepAliveOn = 8, idle = 0x10, count = 0x102, interval = 0x101 }
    else
        enum { socketLevel = 1, keepAliveOn = 9, idle = 4, count = 6, interval = 5 }

    static void check(ref N.Stream stream, bool noDelay, int seconds_)
    {
        assert((option(stream.fd, tcp, 1) != 0) == noDelay);
        assert((option(stream.fd, socketLevel, keepAliveOn) != 0) == (seconds_ > 0));
        if (seconds_ > 0)
        {
            assert(option(stream.fd, tcp, idle) == seconds_);
            assert(option(stream.fd, tcp, interval) == 15);
            assert(option(stream.fd, tcp, count) == 4);
        }
    }

    auto plain = connected(exec, net, at);
    check(plain.client, true, 0);
    check(plain.server, true, 0);

    const probing = StreamOptions(noDelay: false, keepAlive: 30_500.msecs);
    auto set = connected(exec, net, at, probing, ListenOptions(accepted: probing));
    check(set.client, false, 31);
    check(set.server, false, 31);
}

@("net.loopback.optionsReadBack")
@system unittest
{
    onLoopback!optionsReadBack;
}

/// EHN8: a client that resets before it is accepted fails no `accept`. Some
/// systems still hand its connection out, some refuse to set options on it.
private void resetBeforeAccept(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    const probing = StreamOptions(keepAlive: 30.seconds);
    auto listener = move(net.listen(at, ListenOptions(accepted: probing)).value);
    const bound = listener.localAddress.value;
    {
        auto gone = move(net.connect(bound).value);
        abort(gone);
    }
    assert(!clock.sleep(20.msecs).hasError);
    auto client = move(net.connect(bound).value);
    const wanted = client.localAddress.value;
    for (;;)
    {
        auto server = move(listener.accept.value);
        auto peer = server.peerAddress;
        if (peer.hasValue && peer.value == wanted)
            break;
    }
}

@("net.loopback.resetBeforeAccept")
@system unittest
{
    onLoopback!resetBeforeAccept;
}

/// EHN8: two listeners on one port, where the system has that.
private void sharedPort(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    auto first = net.listen(at, ListenOptions(sharePort: true));
    version (Windows)
        assert(first.error.kind == ErrorKind.unsupported);
    else
    {
        const bound = first.value.localAddress.value;
        assert(net.listen(bound, ListenOptions(sharePort: true)).hasValue);
        assert(net.listen(bound).error.kind == ErrorKind.addressInUse);
    }
}

@("net.loopback.sharedPort")
@system unittest
{
    onLoopback!sharedPort;
}

/// EHN8: an IPv6 listener on every address takes IPv4 only when asked to.
@("net.loopback.v6Only")
@system unittest
{
    import sparkles.test_runner.skip : skipTest;

    Sched s;
    schedOrSkip(s);
    bool skipped;
    auto r = s.run(() {
        auto net = RingNet(&s);
        if (!hasFamily(net, ipv6("::1", 0)))
        {
            skipped = true;
            return;
        }
        foreach (only; [true, false])
        {
            auto listener = move(net.listen(ipv6("::", 0), ListenOptions(v6Only: only)).value);
            const port = listener.localAddress.value.port;
            assert(net.connect(ipv6("::1", port)).hasValue);
            auto over4 = net.connect(ipv4("127.0.0.1", port));
            if (only)
                assert(over4.error.kind == ErrorKind.connectionRefused);
            else
                assert(over4.hasValue);
        }
    });
    assert(!r.hasError);
    if (skipped)
        skipTest("no IPv6 loopback here");
}

/// EHN6: no child process inherits a socket, and the backend that makes the
/// socket's calls itself gets non-blocking ones.
private void notInherited(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
{
    static bool inherited(int fd) @trusted
    {
        version (Windows)
        {
            import core.sys.windows.winbase : GetHandleInformation, HANDLE_FLAG_INHERIT;

            uint flags;
            assert(GetHandleInformation(cast(void*) cast(size_t) fd, &flags));
            return (flags & HANDLE_FLAG_INHERIT) != 0;
        }
        else
        {
            import core.sys.posix.fcntl : F_GETFD, FD_CLOEXEC, fcntl;

            return (fcntl(fd, F_GETFD) & FD_CLOEXEC) == 0;
        }
    }

    static void check(int fd) @trusted
    {
        assert(!inherited(fd));
        version (Posix)
        {
            import core.sys.posix.fcntl : F_GETFL, fcntl, O_NONBLOCK;
            import sparkles.event_horizon.backend.select : DefaultBackend;

            enum bool wanted = __traits(hasMember, DefaultBackend, "needsNonBlocking");
            assert(((fcntl(fd, F_GETFL) & O_NONBLOCK) != 0) == wanted);
        }
    }

    {
        auto listener = move(net.listen(at).value);
        check(listener.fd);
    }
    auto pair = connected(exec, net, at);
    check(pair.client.fd);
    check(pair.server.fd);
}

@("net.loopback.notInherited")
@system unittest
{
    onLoopback!notInherited;
    onUnixSocket!notInherited;
}

/// EHN47: a listener owns the file it made, and no other.
@("net.unix.fileOfAListener")
@system unittest
{
    static void run(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
    {
        import std.file : exists, isFile, remove, rename, write;

        const path = at.unixPath.idup;
        assert(net.connect(at).error.kind == ErrorKind.notFound);

        // A file that is no socket, and the file of a listener that is gone,
        // both keep the path. Neither is removed.
        write(path, "data");
        assert(net.listen(at).error.kind == ErrorKind.addressInUse);
        assert(path.isFile);
        remove(path);
        {
            auto listener = move(net.listen(at).value);
            rename(path, path ~ "-moved");
        }
        rename(path ~ "-moved", path);
        assert(net.connect(at).error.kind == ErrorKind.connectionRefused);
        assert(net.listen(at).error.kind == ErrorKind.addressInUse);
        remove(path);

        // The path now belongs to a second listener: the first leaves it.
        auto first = move(net.listen(at).value);
        remove(path);
        auto second = move(net.listen(at).value);
        first.close();
        assert(path.exists);
        assert(net.connect(at).hasValue);
        second.close();
        second.close();
        assert(!path.exists);

        // A refused option leaves no file.
        assert(net.listen(at, ListenOptions(sharePort: true)).error.kind
            == ErrorKind.unsupported);
        assert(net.listen(at, ListenOptions(accepted: StreamOptions(keepAlive: 1.seconds)))
            .error.kind == ErrorKind.unsupported);
        assert(net.connect(at, StreamOptions(keepAlive: 1.seconds)).error.kind
            == ErrorKind.unsupported);
        assert(!path.exists);
    }

    onUnixSocket!run;
}

/// EHN47: when more clients connect than may wait, the others wait too, and
/// one of them can be cancelled. macOS refuses them.
version (linux)
@("net.unix.fullQueue")
@system unittest
{
    static void run(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
    {
        enum uint count = 8;
        auto listener = move(net.listen(at, ListenOptions(backlog: 1)).value);
        uint connectedCount;
        auto outcome = withScope!((ref sc) {
            foreach (_; 0 .. count)
                sc.spawn(() {
                    auto client = move(net.connect(at).value);
                    ++connectedCount;
                    assert(!client.sendAll(pattern(4)).hasError);
                });
            assert(!clock.sleep(20.msecs).hasError);
            assert(connectedCount < count, "the queue is full");
            auto late = withDeadline!((ref sc) {
                assert(net.connect(at).error.kind == ErrorKind.cancelled);
            })(exec, 10.msecs);
            assert(late.hasError && late.error.isTimeout);
            foreach (_; 0 .. count)
            {
                auto server = move(listener.accept().value);
                assert(drainPattern(server) == 4);
            }
        })(exec);
        assert(!outcome.hasError);
        assert(connectedCount == count);
    }

    onUnixSocket!run;
}

/// EHN46: a name that no file stands for.
version (linux)
@("net.unix.abstractName")
@system unittest
{
    static void run(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
    {
        const name = unixSocket("\0" ~ at.unixPath).value;
        auto pair = connected(exec, net, name);
        assert(pair.client.peerAddress.value.unixPath == name.unixPath);
        assert(net.connect(name).error.kind == ErrorKind.connectionRefused,
            "the name went with its listener");
    }

    onUnixSocket!run;
}

/// EHN7: a family that is none is an error value.
@("net.loopback.noFamily")
@system unittest
{
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto net = RingNet(&s);
        assert(net.connect(SockAddr.init).error.kind == ErrorKind.unsupported);
        assert(net.listen(SockAddr.init).error.kind == ErrorKind.unsupported);
    });
    assert(!r.hasError);
}

/// The operations of a stream are safe and take nothing from the collector.
@("net.stream.attributes")
@safe unittest
{
    static assert(__traits(compiles, (ref RingNet net, ref RingNet.Stream s,
        ref RingNet.Listener l, scope ubyte[] memory) @safe nothrow @nogc {
        cast(void) s.recvInto(memory);
        cast(void) s.sendAll(memory);
        cast(void) s.shutdownSend();
        cast(void) l.accept();
        cast(void) net.connect(SockAddr.init);
        cast(void) net.listen(SockAddr.init);
        s.close();
    }));
}

/// EHN15: a lent slice cannot leave its receiver, and its memory is
/// overwritten when the loan ends.
@("net.receiver.loanEnds")
@system unittest
{
    static assert(!__traits(compiles, (ref Receiver!(RingNet.Stream) r) @safe {
        static const(ubyte)[] kept;
        kept = r.next().value;
    }));
    static assert(!__traits(compiles, (ref RingNet.Stream s) @safe {
        auto r = Receiver!(RingNet.Stream)(s, 16);
        return r.next().value;
    }));

    static void run(X, N, C)(ref X exec, ref N net, ref C clock, SockAddr at)
    {
        auto pair = connected(exec, net, at);
        assert(!pair.client.sendAll(pattern(8)).hasError);
        auto receiver = Receiver!(N.Stream)(pair.server, 64);
        const(ubyte)[] slice = receiver.next().value;
        assert(slice == pattern(8));
        assert(net.lentSlices == 1);
        receiver.release();
        assert(net.lentSlices == 0);
        debug foreach (b; slice)
            assert(b == receiver.poison);
    }

    simulated!run;
}

@("net.loopback.connectHost")
@system unittest
{
    import sparkles.event_horizon.connect_racer : RacePhase;
    import sparkles.event_horizon.connector : connectHost, IoStreamResult;
    import sparkles.event_horizon.system_resolver : SystemResolver;

    // What HTTP promises of its operations (HX3) holds from here on.
    static IoStreamResult!RingNet reach(ref Sched s, in char[] host, ushort port)
        @safe nothrow @nogc
    {
        auto net = RingNet((() @trusted => &s)());
        auto clock = RingClock((() @trusted => &s)());
        SystemResolver resolver;
        return connectHost(s, net, resolver, clock, host, port);
    }

    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        auto net = RingNet(&s);
        // Only IPv4 listens, so that `localhost` needs its second address.
        auto listener = move(net.listen(ipv4("127.0.0.1", 0)).value);
        const port = listener.localAddress.value.port;
        foreach (host; ["localhost", "127.0.0.1", "LOCALHOST."])
        {
            auto made = reach(s, host, port);
            assert(made.hasValue, host);
            assert(made.value.peerAddress.value == ipv4("127.0.0.1", port));
            auto peer = move(listener.accept().value);
            made.value.close();
            ubyte[1] none;
            assert(peer.recvInto(none[]).value == 0);
        }
        listener.close();
        const start = MonoTime.currTime;
        const failure = reach(s, "localhost", port).error;
        assert(failure.report.phase == RacePhase.connect && failure.report.tried == 2);
        assert(failure.error.kind == ErrorKind.connectionRefused
            || failure.error.kind == ErrorKind.unreachable);
        assert(MonoTime.currTime - start < 5.seconds);
        assert(reach(s, "[::1]", port).error.error.kind == ErrorKind.invalidArgument);
    });
    assert(!r.hasError);
}
