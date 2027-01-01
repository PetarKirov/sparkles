/// The checks of `docs/specs/tls/testing.md` that concern the engine.
module sparkles.tls.engine_test;

version (unittest)  :

import sparkles.test_runner.attributes : serial;
import sparkles.tls;
import sparkles.tls.testing : TestAuthority, Validity;

/// A client and a server engine, and the bytes between them.
private struct Pair
{
    TlsEngine client, server;

    /// Carries what is ready both ways; true if anything moved.
    bool carry() @safe nothrow @nogc
    {
        const there = carryTo(client, server), back = carryTo(server, client);
        return there || back;
    }

    static bool carryTo(ref TlsEngine from, ref TlsEngine to) @safe nothrow @nogc
    {
        ubyte[512] wire;
        bool moved;
        while (from.pendingOutput != 0)
        {
            const n = from.drain(wire[]);
            const taken = to.feed(wire[0 .. n]);
            assert(taken == n, "the receiver's buffer is full");
            moved = true;
            if (taken < wire.length)
                break;
        }
        return moved;
    }

    /// Runs both handshakes as far as they go.
    TlsStep[2] shake() @safe nothrow @nogc
    {
        TlsStep[2] last;
        do
            last = [client.handshake(), server.handshake()];
        while (carry());
        last = [client.handshake(), server.handshake()];
        return last;
    }
}

private struct Fixture
{
    TestAuthority authority;
    TlsClientConfig client;
    TlsServerConfig server;

    static Fixture make(string names = "DNS:example.test", scope const(char[])[] offer = ["h2", "http/1.1"],
        scope const(char[])[] accept = ["h2", "http/1.1"], string authority = "Throwaway authority") @safe
    {
        Fixture f;
        f.authority = new TestAuthority(authority);
        TlsCredentials[1] identity = [f.authority.issue(names).credentials];
        f.client = TlsClientConfig.create(f.authority.trust, offer).value;
        f.server = TlsServerConfig.create(identity[], accept).value;
        return f;
    }

    Pair open(string name = "example.test") @safe
    {
        import core.lifetime : move;

        auto c = TlsEngine.client(client, PeerName.parse(name).value);
        auto s = TlsEngine.server(server);
        assert(c.hasValue && s.hasValue);
        return Pair(move(c.value), move(s.value));
    }
}

private alias Bytes = const(ubyte)[];

private Bytes bytes(return scope string s) @trusted => cast(Bytes) s;

/// The byte at position `i` of the test data: its period fits no buffer.
private ubyte patterned(size_t i) @safe pure nothrow @nogc => cast(ubyte)(i % 251);

/// Leaves an error of something else in the thread's queue.
private void poison() @trusted nothrow @nogc
{
    import sparkles.tls.c : d2i_X509, ERR_peek_error;

    static immutable ubyte[4] garbage = [1, 2, 3, 4];
    const(ubyte)* at = garbage.ptr;
    assert(d2i_X509(null, &at, garbage.length) is null);
    assert(ERR_peek_error() != 0);
}

private void assertDone(TlsStep[2] steps, ref Pair p, string at = __FILE__, size_t line = __LINE__) @safe
{
    import std.conv : text;

    if (steps == [TlsStep.done, TlsStep.done])
        return;
    throw new Exception(text(steps, " client: ", p.client.error, "; server: ", p.server.error), at, line);
}

@("engine.handshake.basic")
@safe unittest
{
    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    assert(p.client.protocol == "h2" && p.server.protocol == "h2");
    assert(p.client.protocolVersion == "TLSv1.3");
    assert(!p.client.certificateUnchecked && !p.client.isResumed && p.client.isEstablished);

    size_t n;
    assert(p.client.write(bytes("hello"), n) == TlsStep.done && n == 5);
    p.carry();
    ubyte[16] plain;
    assert(p.server.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("hello"));
    assert(p.server.read(plain[], n) == TlsStep.wantInput && n == 0);
    assert(p.server.read(plain[], n) == TlsStep.wantInput && n == 0, "asking again changes nothing");
}

/// What a sender and a receiver agree on: `length` patterned bytes, in order.
private struct Transfer
{
    size_t length, sent, received;

    void send(ref TlsEngine from, size_t piece) @safe nothrow @nogc
    {
        ubyte[20_000] memory = void;
        while (sent < length)
        {
            const want = length - sent < piece ? length - sent : piece;
            foreach (i, ref b; memory[0 .. want])
                b = patterned(sent + i);
            size_t n;
            const step = from.write(memory[0 .. want], n);
            sent += n;
            memory[0 .. want] = 0xEE; // a repeated write brings its own bytes
            if (step == TlsStep.wantOutput)
                return;
            assert(step == TlsStep.done && n > 0);
        }
    }

    TlsStep receive(ref TlsEngine to) @safe nothrow @nogc
    {
        ubyte[700] plain;
        for (;;)
        {
            size_t n;
            const step = to.read(plain[], n);
            foreach (b; plain[0 .. n])
                assert(b == patterned(received++), "a byte was lost, repeated or moved");
            if (step != TlsStep.done)
                return step;
        }
    }
}

/// A handshake and data both ways, with the ciphertext cut into pieces of
/// `fed` bytes and drained `drained` at a time. `before` runs before each step.
private void exchange(ref Pair p, size_t fed, size_t drained, size_t length, size_t piece,
    scope void function() @safe nothrow @nogc before = null) @safe
{
    auto up = Transfer(length), down = Transfer(length);
    void step(scope void delegate() @safe call)
    {
        if (before !is null)
            before();
        call();
    }

    bool shaken(ref TlsEngine e)
    {
        TlsStep s;
        step(() { s = e.handshake(); });
        assert(s != TlsStep.failed && s != TlsStep.truncated);
        return s == TlsStep.done;
    }

    // Takes what `from` has and lets `to` work after every piece.
    bool move(ref TlsEngine from, ref TlsEngine to, ref Transfer toReceive)
    {
        ubyte[64] wire;
        bool moved;
        while (from.pendingOutput != 0)
        {
            moved = true;
            const n = from.drain(wire[0 .. drained]);
            for (size_t at; at < n;)
            {
                const end = at + fed < n ? at + fed : n;
                assert(to.feed(wire[at .. end]) == end - at);
                at = end;
                if (to.isEstablished || shaken(to))
                    step(() { assert(toReceive.receive(to) == TlsStep.wantInput); });
            }
        }
        return moved;
    }

    for (;;)
    {
        if (p.client.isEstablished || shaken(p.client))
            step(() { up.send(p.client, piece); });
        if (p.server.isEstablished || shaken(p.server))
            step(() { down.send(p.server, piece); });
        const there = move(p.client, p.server, up), back = move(p.server, p.client, down);
        if (!there && !back)
            break;
    }
    assert(up.received == length && down.received == length);
}

/// TLE3: no way of cutting the ciphertext changes what arrives.
@("engine.split.everySizeUpTo64")
@safe unittest
{
    auto f = Fixture.make;
    foreach (size; 1 .. 65)
    {
        auto p = f.open;
        exchange(p, size, 64, 1500, 700);
        auto q = f.open;
        exchange(q, 64, size, 1500, 700);
    }
    auto p = f.open;
    exchange(p, 1, 1, 40_000, 20_000); // whole records and more
}

/// The same with TLS 1.2, whose handshake and closing differ.
@("engine.split.tls12")
@safe unittest
{
    import sparkles.tls.testing : limitVersion;

    auto f = Fixture.make;
    foreach (size; [1, 2, 7, 64])
    {
        auto p = f.open;
        p.client.limitVersion(0x0303);
        exchange(p, size, size, 20_000, 9000);
        assert(p.server.protocolVersion == "TLSv1.2");
    }
}

/// TLE2: the queue of errors belongs to the thread, and other code leaves things
/// in it.
@("engine.step.ignoresForeignErrors")
@safe unittest
{
    auto f = Fixture.make;
    auto p = f.open;
    exchange(p, 64, 64, 40_000, 5000, () => poison());
    poison();
    size_t n;
    ubyte[8] plain;
    assert(p.client.read(plain[], n) == TlsStep.wantInput);
    poison();
    assert(p.client.close() == TlsStep.done);
    p.carry();
    poison();
    assert(p.server.read(plain[], n) == TlsStep.closed);
}

/// TLE4 and TLE5: a write that took nothing leaves nothing behind, and the
/// engine's own memory does not grow.
@("engine.write.abandonedWriteLeavesNothing")
@safe unittest
{
    import std.array : replicate;

    static immutable ubyte[] mine = cast(immutable ubyte[]) "mine".replicate(5000);
    foreach (closeInstead; [false, true])
    {
        auto f = Fixture.make;
        auto p = f.open;
        assertDone(p.shake(), p);

        // The first write takes one record, the next one finds no room.
        size_t n, accepted;
        assert(p.client.write(mine, n) == TlsStep.done);
        assert(n == tlsRecordContent);
        accepted = n;
        foreach (_; 0 .. 60) // 1 MiB asked for
        {
            assert(p.client.write(mine, n) == TlsStep.wantOutput && n == 0);
            assert(p.client.pendingOutput < tlsRecordContent + 1024);
        }

        // The caller gives up and does something else.
        ubyte[] got;
        void deliver()
        {
            p.carry();
            ubyte[4096] plain;
            size_t k;
            while (p.server.read(plain[], k) == TlsStep.done)
                got ~= plain[0 .. k];
        }

        if (closeInstead)
            assert(p.client.close() == TlsStep.done, "the alert has room of its own");
        deliver();
        if (!closeInstead)
        {
            assert(p.client.write(bytes("other"), n) == TlsStep.done && n == 5);
            deliver();
            assert(got[$ - 5 .. $] == bytes("other"));
            accepted += 5;
            assert(p.client.close() == TlsStep.done);
            deliver();
        }
        assert(got.length == accepted && got[0 .. 16_384] == mine[0 .. 16_384]);
        ubyte[1] plain;
        assert(p.server.read(plain[], n) == TlsStep.closed);
    }
}

/// TLE6: only the protocol above knows whether a message was complete, so the
/// three ways to end are told apart.
@("engine.read.threeEndings")
@safe unittest
{
    import sparkles.tls.testing : limitVersion;

    static TlsStep endOf(bool old, bool alert, bool garbage)
    {
        auto f = Fixture.make;
        auto p = f.open;
        if (old)
            p.client.limitVersion(0x0303);
        assertDone(p.shake(), p);
        size_t n;
        assert(p.server.write(bytes("partial"), n) == TlsStep.done);
        if (alert)
            assert(p.server.close() == TlsStep.done);
        p.carry();
        if (garbage)
        {
            static immutable ubyte[32] noise = 0x17;
            p.client.feed(noise[]);
        }
        p.client.feedEnd();

        ubyte[64] plain;
        assert(p.client.read(plain[], n) == TlsStep.done, "the data comes first");
        assert(plain[0 .. n] == bytes("partial"));
        const end = p.client.read(plain[], n);
        assert(n == 0 && p.client.read(plain[], n) == end, "and the end stays the end");
        if (end != TlsStep.failed)
        {
            // This side may still finish what it has to say.
            assert(p.client.write(bytes("bye"), n) == TlsStep.done && n == 3);
            p.carry();
            if (!alert)
                assert(p.server.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("bye"));
        }
        else
            assert(p.client.error.kind == TlsErrorKind.protocol, p.client.error.text.idup);
        return end;
    }

    foreach (old; [false, true])
    {
        assert(endOf(old, true, false) == TlsStep.closed);
        assert(endOf(old, false, false) == TlsStep.truncated);
        assert(endOf(old, false, true) == TlsStep.failed);
    }
}

/// The transport can end during the handshake, too.
@("engine.handshake.truncated")
@safe unittest
{
    auto f = Fixture.make;
    auto p = f.open;
    assert(p.client.handshake() == TlsStep.wantInput);
    p.client.feedEnd();
    assert(p.client.handshake() == TlsStep.truncated);
}

/// TLE7: the alert is sent once, after the data, and reading goes on.
@("engine.close.once")
@safe unittest
{
    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    size_t n;
    assert(p.client.write(bytes("last"), n) == TlsStep.done);
    assert(p.client.close() == TlsStep.done);
    const pending = p.client.pendingOutput;
    assert(p.client.close() == TlsStep.done && p.client.pendingOutput == pending, "once");
    assert(p.client.write(bytes("more"), n) == TlsStep.closed && n == 0);
    assert(p.client.pendingOutput == pending);
    p.carry();
    ubyte[16] plain;
    assert(p.server.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("last"));
    assert(p.server.read(plain[], n) == TlsStep.closed);
    // The other direction is still open.
    assert(p.server.write(bytes("answer"), n) == TlsStep.done);
    p.carry();
    assert(p.client.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("answer"));
}

/// TLE9: a peer that asks for new keys gets its answer with the next write, and
/// a reader is not made to wait for output.
@("engine.keyUpdate.answeredWithTheNextWrite")
@safe unittest
{
    import sparkles.tls.testing : requestKeyUpdate;

    static size_t onTheWire(ref Pair p)
    {
        size_t n;
        assert(p.client.write(bytes("0123456789"), n) == TlsStep.done);
        const size = p.client.pendingOutput;
        p.carry();
        ubyte[16] plain;
        assert(p.server.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("0123456789"));
        return size;
    }

    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    const usual = onTheWire(p);
    p.server.requestKeyUpdate();
    ubyte[16] plain;
    size_t n;
    assert(p.server.write(bytes("x"), n) == TlsStep.done); // AWS-LC sends the request with it
    p.carry();
    assert(p.client.read(plain[], n) == TlsStep.done && n == 1);
    assert(p.client.read(plain[], n) == TlsStep.wantInput && n == 0);
    assert(p.client.pendingOutput == 0, "nothing makes the reader wait");
    assert(onTheWire(p) > usual, "the answer goes first");
    assert(onTheWire(p) == usual);
}

/// TLE4: pieces are joined into as few records as they need, also when the answer
/// to a key update leaves before them.
@("engine.write.segments")
@safe unittest
{
    import sparkles.tls.testing : requestKeyUpdate;

    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    ubyte[16] plain;
    size_t n;

    auto data = new ubyte[40_000];
    foreach (i, ref b; data)
        b = patterned(i);

    // Sends `cuts` as one message and returns the sizes of its records.
    size_t[] records(scope const size_t[] cuts...)
    {
        Bytes[] segments;
        size_t at;
        foreach (cut; cuts)
        {
            segments ~= data[at .. at + cut];
            at += cut;
        }
        const total = at;
        size_t[] sizes;
        for (at = 0; at < total;)
        {
            assert(p.client.write(segments, n) == TlsStep.done && n > 0);
            sizes ~= n;
            at += n;
            for (size_t left = n; left;)
            {
                const part = left < segments[0].length ? left : segments[0].length;
                segments[0] = segments[0][part .. $];
                left -= part;
                if (segments[0].length == 0)
                    segments = segments[1 .. $];
            }
            for (size_t got; got < sizes[$ - 1];)
            {
                p.carry();
                auto into = new ubyte[tlsRecordContent];
                assert(p.server.read(into, n) == TlsStep.done);
                assert(into[0 .. n] == data[at - sizes[$ - 1] + got .. $][0 .. n]);
                got += n;
            }
        }
        return sizes;
    }

    enum full = tlsRecordContent;
    assert(records(1) == [1]);
    assert(records(3, 0, 5, 0) == [8]);
    assert(records(0, 7) == [7]);
    assert(records(100, 30_000) == [full, 30_100 - full]);
    assert(records(full, 1) == [full, 1]);
    assert(records(full - 1, 1, 1) == [full, 1]);
    assert(p.client.write(cast(Bytes[]) null, n) == TlsStep.done && n == 0);
    assert(p.client.write([cast(Bytes) null], n) == TlsStep.done && n == 0 && p.client.pendingOutput == 0);

    foreach (length; [2, 300, full])
    {
        p.server.requestKeyUpdate();
        assert(p.server.write(bytes("x"), n) == TlsStep.done);
        p.carry();
        assert(p.client.read(plain[], n) == TlsStep.done && n == 1);
        assert(p.client.read(plain[], n) == TlsStep.wantInput);
        assert(records(1, length - 1) == [length]);
    }
}

/// TLE3, TLE5: a transport that works on the engine's own buffers. What is lent
/// stays as it is while the engine goes on.
@("engine.lend")
@safe unittest
{
    static bool carryTo(ref TlsEngine from, ref TlsEngine to, size_t most)
    {
        const waiting = from.pendingOutput;
        auto lent = from.beginSend();
        assert(lent.length == waiting);
        auto room = to.beginReceive();
        auto n = lent.length < room.length ? lent.length : room.length;
        n = n < most ? n : most;
        room[0 .. n] = lent[0 .. n];
        to.endReceive(n);
        from.endSend(n);
        assert(from.pendingOutput == waiting - n);
        return n != 0;
    }

    auto f = Fixture.make;
    foreach (most; [1, 7, 1000, size_t.max])
    {
        auto p = f.open;
        do
        {
            cast(void) p.client.handshake();
            cast(void) p.server.handshake();
        }
        while (carryTo(p.client, p.server, most) | carryTo(p.server, p.client, most));
        assert(p.client.isEstablished && p.server.isEstablished);
    }

    auto p = f.open;
    assertDone(p.shake(), p);
    size_t n;
    assert(p.client.write(bytes("first"), n) == TlsStep.done && n == 5);
    auto lent = p.client.beginSend();
    const before = lent.dup;
    auto room = p.client.beginReceive(); // both at once, as a reader and a writer do
    assert(room.length > tlsRecordContent);

    // What comes meanwhile waits behind it, as long as there is room.
    assert(p.client.write(bytes("second"), n) == TlsStep.done && n == 6);
    auto large = new ubyte[tlsRecordContent];
    assert(p.client.write(large, n) == TlsStep.wantOutput && n == 0);
    assert(p.client.close() == TlsStep.done);
    assert(lent == before, "it moved while it was lent");
    p.client.endReceive(0);

    ubyte[64] plain;
    assert(p.server.feed(lent[0 .. 9]) == 9); // the transport took a part
    p.client.endSend(9);
    p.carry();
    assert(p.server.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("first"));
    assert(p.server.read(plain[], n) == TlsStep.done && plain[0 .. n] == bytes("second"));
    assert(p.server.read(plain[], n) == TlsStep.closed);
}

/// TLE9: a peer of TLS 1.2 cannot start a second handshake.
@("engine.renegotiation.refused")
@safe unittest
{
    import sparkles.test_runner.skip : skipTest;
    import sparkles.tls.c : stls_is_awslc;
    import sparkles.tls.testing : limitVersion, renegotiate;

    static if (stls_is_awslc)
        skipTest("AWS-LC has no way to ask for a second handshake");
    else
    {
        auto f = Fixture.make;
        auto p = f.open;
        p.client.limitVersion(0x0303);
        assertDone(p.shake(), p);
        p.server.renegotiate();
        p.carry();
        ubyte[16] plain;
        size_t n;
        const step = p.client.read(plain[], n);
        // It answers with an alert or ends the connection, and greets nobody.
        assert(step == TlsStep.wantInput || step == TlsStep.failed);
        assert(p.client.pendingOutput < 64);
    }
}

// ── errors ──────────────────────────────────────────────────────────────────

private TlsError failureOf(ref Pair p) @safe
{
    p.shake();
    assert(p.client.handshake() == TlsStep.failed || p.server.handshake() == TlsStep.failed);
    return p.client.error;
}

/// TLE8: one case for each kind.
@("engine.error.kinds")
@safe unittest
{
    import sparkles.tls.testing : limitVersion;

    auto good = Fixture.make;
    {
        auto p = good.open;
        p.client.limitVersion(0x0302); // TLC1: TLS 1.1 is too old
        p.shake();
        assert(p.server.handshake() == TlsStep.failed);
        assert(p.server.error.kind == TlsErrorKind.handshake && p.server.error.alertSent == 70,
            p.server.error.text.idup);
        assert(p.client.error.kind == TlsErrorKind.peerAlert && p.client.error.alertReceived == 70);
    }
    {
        auto other = Fixture.make(authority: "Another authority");
        other.server = good.server; // from an authority the client does not know
        auto p = other.open;
        const e = failureOf(p);
        assert(e.kind == TlsErrorKind.untrusted && e.alertSent == 48, e.text.idup);
        assert(p.server.error.kind == TlsErrorKind.peerAlert && p.server.error.alertReceived == 48);
    }
    {
        auto p = good.open("other.test");
        const e = failureOf(p);
        assert(e.kind == TlsErrorKind.wrongName, e.text.idup);
    }
    {
        auto f = Fixture.make(offer: ["other"]);
        auto p = f.open;
        const e = failureOf(p);
        assert(e.kind == TlsErrorKind.noCommonProtocol && e.alertReceived == 120, e.text.idup);
        assert(p.server.error.kind == TlsErrorKind.noCommonProtocol && p.server.error.alertSent == 120);
    }
}

/// TLE8: the text belongs to the value, and holds nothing secret.
@("engine.error.keepsItsText")
@safe unittest
{
    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    size_t n;
    ubyte[64] plain;
    assert(p.server.write(bytes("SENTINEL-SENTINEL"), n) == TlsStep.done);
    ubyte[4096] wire;
    const size = p.server.drain(wire[]);
    assert(p.server.pendingOutput == 0);
    wire[size - 1] ^= 1;
    p.client.feed(wire[0 .. size]);
    assert(p.client.read(plain[], n) == TlsStep.failed && n == 0);
    const e = p.client.error;
    const text = e.text.idup;
    assert(e.kind == TlsErrorKind.protocol && text.length != 0);

    auto q = f.open("other.test");
    failureOf(q);
    assert(e.text == text && p.client.error.text == text && q.client.error.text != text);

    import std.algorithm.searching : canFind;

    assert(!text.canFind("SENTINEL"));
    // It is over for good.
    assert(p.client.write(bytes("x"), n) == TlsStep.failed && p.client.close() == TlsStep.failed);
    assert(p.client.handshake() == TlsStep.failed);
}

// ── ownership and memory ────────────────────────────────────────────────────

/// TLE11: whatever a connection needs lives as long as the connection.
@("engine.ownership.droppedInEveryOrder")
@safe unittest
{
    import core.lifetime : move;

    auto f = Fixture.make;
    auto p = f.open;
    f.client = TlsClientConfig.init;
    f.server = TlsServerConfig.init;
    f.authority = null;
    assertDone(p.shake(), p);

    size_t n;
    ubyte[16] plain;
    auto moved = move(p.client); // its address is of no concern to the library
    assert(!p.client.isSet);
    assert(moved.write(bytes("hello"), n) == TlsStep.done);
    Pair.carryTo(moved, p.server);
    assert(p.server.read(plain[], n) == TlsStep.done && n == 5);

    auto g = Fixture.make;
    auto unused = g.open; // dropped before any step
    auto half = g.open;
    half.client.handshake();
    half.carry();
}

/// TLL3: a program may use the same TLS library beside us. Its objects, made
/// before ours, work after all of ours are gone.
@("engine.library.secondUserKeepsWorking")
@system unittest
{
    import sparkles.tls.c;
    import sparkles.tls.testing : Validity;

    auto key = stls_new_key();
    const valid = Validity.aroundNow;
    auto what = stls_certificate("second.test", "DNS:second.test", valid.from, valid.until, 1, 0);
    auto certificate = stls_issue(&what, key, null, null);
    auto theirClient = SSL_CTX_new(TLS_client_method()), theirServer = SSL_CTX_new(TLS_server_method());
    assert(SSL_CTX_use_certificate(theirServer, certificate) == 1 && SSL_CTX_use_PrivateKey(theirServer, key) == 1);
    scope (exit)
    {
        SSL_CTX_free(theirClient);
        SSL_CTX_free(theirServer);
        X509_free(certificate);
        EVP_PKEY_free(key);
    }

    bool theyConnect()
    {
        auto c = SSL_new(theirClient), s = SSL_new(theirServer);
        scope (exit)
        {
            SSL_free(c);
            SSL_free(s);
        }
        BIO* a, b;
        assert(BIO_new_bio_pair(&a, 0, &b, 0) == 1);
        SSL_set_bio(c, a, a);
        SSL_set_bio(s, b, b);
        SSL_set_connect_state(c);
        SSL_set_accept_state(s);
        int client, server;
        foreach (_; 0 .. 10)
        {
            client = SSL_do_handshake(c);
            server = SSL_do_handshake(s);
        }
        return client == 1 && server == 1;
    }

    static if (!stls_is_awslc) // which has no such contexts
    {
        // Setting null changes nothing and returns the current one.
        auto context = OSSL_LIB_CTX_set0_default(null);
        scope (exit) assert(OSSL_LIB_CTX_set0_default(null) is context, "the default context was replaced");
    }
    assert(theyConnect);
    {
        auto f = Fixture.make;
        auto p = f.open;
        assertDone(p.shake(), p);
        p.client.close();
        p.server.close();
        auto refused = f.open("other.test");
        assert(refused.shake()[0] == TlsStep.failed);
    }
    assert(theyConnect);
}

private __gshared bool counterInstalled;
private enum tooLateVariable = "SPARKLES_TLS_TEST_WITHOUT_COUNTER";

// Before anything in this program uses the TLS library.
shared static this()
{
    import std.process : environment;

    if (environment.get(tooLateVariable) is null)
        counterInstalled = installTlsMemoryCounter();
}

/// TLE10: an idle connection keeps little, and a closed one nothing.
@("engine.memory.idleConnections")
@serial
@system unittest
{
    import sparkles.tls.c : stls_is_awslc;

    assert(counterInstalled && tlsMemory.isKnown);
    auto f = Fixture.make;
    {
        auto warm = f.open; // what the library makes once
        assertDone(warm.shake(), warm);
    }
    const before = tlsMemory.current;
    enum connections = 8;
    {
        Pair[connections] all;
        foreach (ref p; all)
        {
            import core.lifetime : move;

            p = f.open;
            assertDone(p.shake(), p);
            size_t n;
            assert(p.client.write(bytes("request"), n) == TlsStep.done);
            p.carry();
            ubyte[16] plain;
            while (p.server.read(plain[], n) == TlsStep.done) {}
            while (p.client.read(plain[], n) == TlsStep.done) {}
        }
        const both = (tlsMemory.current - before) / connections;
        assert(both < (stls_is_awslc ? 24 << 10 : 72 << 10), "an idle connection keeps its buffers");
    }
    const after = tlsMemory.current;
    assert(after <= before + 2048, "a closed connection left memory behind");
    assert(tlsMemory.highest >= before);
}

@("engine.memory.tooLate.childBody")
@safe unittest
{
    import std.process : environment;

    // The body of the test below, in a process of its own.
    if (environment.get(tooLateVariable) is null)
        return;
    assert(!tlsMemory.isKnown);
    auto f = Fixture.make;
    assert(!installTlsMemoryCounter() && !tlsMemory.isKnown);
    auto p = f.open;
    assertDone(p.shake(), p);
}

/// TLE10: OpenSSL says when the counter comes too late.
@("engine.memory.tooLate")
@safe unittest
{
    import sparkles.test_runner.skip : skipTest;
    import sparkles.tls.c : stls_is_awslc;
    import std.file : thisExePath;
    import std.process : execute;

    static if (stls_is_awslc)
        skipTest("AWS-LC cannot tell");
    else
    {
        const child = execute([thisExePath, "--no-runner", "-i", `memory\.tooLate\.childBody`],
            [tooLateVariable: "1"]);
        assert(child.status == 0, child.output);
    }
}

// ── names and trust ─────────────────────────────────────────────────────────

/// TLV2: the traps of host names, each with the answer of RFC 9525. `whoDecides`
/// runs them against the library's judgement and against the system's.
@("engine.names.table")
@safe unittest
{
    enum names = "DNS:example.test,DNS:*.wild.test,DNS:f*.partial.test,DNS:www.dot.test,"
        ~ "IP:192.0.2.7,IP:2001:db8::7";
    static struct Case
    {
        string name;
        bool matches;
    }

    static immutable Case[] cases = [
        {"example.test", true}, {"EXAMPLE.Test", true}, {"example.test.", true},
        {"other.test", false}, {"common.name.test", false},
        {"a.wild.test", true}, {"a.b.wild.test", false}, {"wild.test", false},
        {"foo.partial.test", false}, {"dot.test", false},
        {"192.0.2.7", true}, {"192.0.2.8", false}, {"2001:DB8:0::7", true},
        {"[2001:db8::7]", true}, {"2001:db8::8", false},
    ];
    auto f = Fixture.make(names);
    auto asked = Fixture(f.authority, TlsClientConfig.create(systemDecides).value, f.server);
    foreach (c; cases)
        foreach (bySystem; [false, true])
        {
            auto p = bySystem ? asked.open(c.name) : f.open(c.name);
            p.shake();
            if (bySystem)
            {
                assert(p.client.handshake() == TlsStep.wantVerdict);
                p.client.supplyVerdict(TrustVerdict.trusted); // Android's says nothing of the name
                p.shake();
            }
            const step = p.client.handshake();
            assert((step == TlsStep.done) == c.matches, c.name);
            if (!c.matches)
                assert(p.client.error.kind == TlsErrorKind.wrongName, c.name);
        }
}

/// The common name is not a name, whether or not there are alternative ones.
@("engine.names.commonNameIsNotUsed")
@safe unittest
{
    auto f = Fixture.make(null);
    auto p = f.open("common.name.test");
    assert(failureOf(p).kind == TlsErrorKind.wrongName);
}

/// TLV1: without a name there is no connection.
@("engine.names.required")
@safe unittest
{
    auto f = Fixture.make;
    auto e = TlsEngine.client(f.client, PeerName.init);
    assert(e.hasError && e.error.kind == TlsErrorKind.configuration);
    assert(TlsEngine.client(TlsClientConfig.init, PeerName.parse("a.test").value).hasError);
    assert(TlsClientConfig.create(TlsTrust.init).hasError);
}

/// TLV4: only the function with that name accepts an unknown certificate, and
/// the connection says so.
@("engine.trust.dangerouslyAcceptAny")
@safe unittest
{
    auto f = Fixture.make;
    f.client = TlsClientConfig.dangerouslyAcceptAnyCertificate(["h2"]).value;
    auto p = f.open("whatever.test");
    assertDone(p.shake(), p);
    assert(p.client.certificateUnchecked && !p.server.certificateUnchecked);
    assert(p.client.chainLength == 1);
}

/// TLV6: validity is judged at the time that the caller gives.
@("engine.trust.time")
@safe unittest
{
    enum long day = 86_400, start = 1_800_000_000;
    auto authority = new TestAuthority("Old authority", Validity(start - 100 * day, start + 100 * day));
    TlsCredentials[1] identity = [
        authority.issue("DNS:example.test", Validity(start, start + day)).credentials
    ];
    auto server = TlsServerConfig.create(identity[]).value;
    auto client = TlsClientConfig.create(authority.trust).value;

    TlsErrorKind at(long when)
    {
        import core.lifetime : move;

        auto c = TlsEngine.client(client, PeerName.parse("example.test").value, at: when);
        auto s = TlsEngine.server(server);
        auto p = Pair(move(c.value), move(s.value));
        p.shake();
        return p.client.error.kind;
    }

    assert(at(start + 1) == TlsErrorKind.none);
    assert(at(start + 2 * day) == TlsErrorKind.expired);
    assert(at(start - day) == TlsErrorKind.expired);
}

/// A certificate for clients alone does not make a server.
@("engine.trust.usage")
@safe unittest
{
    import core.lifetime : move;

    auto authority = new TestAuthority;
    TlsCredentials[1] identity = [
        authority.issue("DNS:example.test", Validity.aroundNow, usages: "clientAuth").credentials
    ];
    auto c = TlsEngine.client(TlsClientConfig.create(authority.trust).value, PeerName.parse("example.test").value);
    auto s = TlsEngine.server(TlsServerConfig.create(identity[]).value);
    auto p = Pair(move(c.value), move(s.value));
    p.shake();
    assert(p.client.error.kind == TlsErrorKind.untrusted);
}

private TlsTrust systemDecides() @safe
{
    import sparkles.tls.trust : Decider;

    return TlsTrust.decidedBy(Decider.system);
}

/// TLV5: the handshake waits for a verdict, as long as it takes, sends nothing
/// meanwhile and accepts nobody.
@("engine.verdict.pause")
@safe unittest
{
    import sparkles.tls.testing : limitVersion;

    static struct Case
    {
        TrustVerdict verdict;
        TlsErrorKind kind;
        short alert;
    }

    static immutable Case[] cases = [
        {TrustVerdict.trusted, TlsErrorKind.none, -1},
        {TrustVerdict.unknownAuthority, TlsErrorKind.untrusted, 48},
        {TrustVerdict.expired, TlsErrorKind.expired, 45},
        {TrustVerdict.wrongName, TlsErrorKind.wrongName, 42},
        {TrustVerdict.revoked, TlsErrorKind.untrusted, 44},
        {TrustVerdict.refused, TlsErrorKind.untrusted, 46},
    ];
    auto f = Fixture.make;
    f.client = TlsClientConfig.create(systemDecides).value;
    foreach (old; [false, true])
        foreach (c; cases)
        {
            auto p = f.open;
            if (old)
                p.client.limitVersion(0x0303);
            p.shake();
            foreach (_; 0 .. 3)
            {
                assert(p.client.handshake() == TlsStep.wantVerdict);
                assert(p.client.pendingOutput == 0 && !p.client.isEstablished);
            }

            // The chain can be read meanwhile, and is the server's.
            assert(p.client.chainLength == 1);
            ubyte[4096] der;
            const size = p.client.copyCertificate(0, der[]);
            assert(size > 100 && size < der.length && der[0] == 0x30);
            ubyte[8] small;
            assert(p.client.copyCertificate(0, small[]) == size && small == typeof(small).init);
            assert(p.client.copyCertificate(1, der[]) == 0);

            p.client.supplyVerdict(c.verdict);
            p.shake();
            if (c.verdict == TrustVerdict.trusted)
            {
                assertDone(p.shake(), p);
                continue;
            }
            const e = p.client.error;
            assert(p.client.handshake() == TlsStep.failed && e.kind == c.kind && e.text.length != 0);
            assert(e.alertSent == c.alert);
            assert(p.server.error.kind == TlsErrorKind.peerAlert && p.server.error.alertReceived == c.alert);
        }
    auto dropped = f.open;
    dropped.shake();
    assert(dropped.client.handshake() == TlsStep.wantVerdict); // and is then dropped
}

// ── configuration ───────────────────────────────────────────────────────────

/// TLC2: the server's preference among what the client offers.
@("engine.protocols.choice")
@safe unittest
{
    static string chosen(scope const(char[])[] offer, scope const(char[])[] accept)
    {
        auto f = Fixture.make("DNS:example.test", offer, accept);
        auto p = f.open;
        assertDone(p.shake(), p);
        assert(p.client.protocol == p.server.protocol);
        return p.client.protocol.idup;
    }

    assert(chosen(["http/1.1", "h2"], ["h2", "http/1.1"]) == "h2");
    assert(chosen(["http/1.1"], ["h2", "http/1.1"]) == "http/1.1");
    assert(chosen(null, ["h2"]) == "", "a client that offers none gets none");
    assert(chosen(["h2"], null) == "", "and so does the client of a server without any");

    auto authority = new TestAuthority;
    auto long_ = new char[256];
    long_[] = 'x';
    assert(TlsClientConfig.create(authority.trust, [long_]).hasError);
    assert(TlsClientConfig.create(authority.trust, [""]).hasError);
}

/// TLC3: the certificate follows the name that the client asks for, and a change
/// of the configuration concerns later handshakes.
@("engine.server.identities")
@safe unittest
{
    auto f = Fixture.make;
    TlsCredentials[3] three = [
        f.authority.issue("DNS:first.test").credentials,
        f.authority.issue("DNS:second.test").credentials,
        f.authority.issue("DNS:*.third.test,IP:192.0.2.1").credentials,
    ];
    f.server = TlsServerConfig.create(three[], ["h2", "http/1.1"]).value;
    foreach (name; ["first.test", "second.test", "www.third.test"])
    {
        auto p = f.open(name);
        assertDone(p.shake(), p);
        assert(p.client.protocol == "h2");
    }
    auto p = f.open("fourth.test");
    assert(failureOf(p).kind == TlsErrorKind.wrongName, "it gets the first one");

    auto begun = f.open("second.test");
    begun.client.handshake();
    TlsCredentials[1] other = [f.authority.issue("DNS:fourth.test").credentials];
    f.server = TlsServerConfig.create(other[]).value;
    assertDone(begun.shake(), begun);
    auto later = f.open("fourth.test");
    assertDone(later.shake(), later);
}

/// TLC3 and TLC4: credentials that cannot work fail before any handshake.
@("config.credentials.refused")
@safe unittest
{
    auto authority = new TestAuthority;
    const one = authority.issue("DNS:one.test"), two = authority.issue("DNS:two.test");
    assert(TlsCredentials.fromPem(one.chain, one.key).hasValue);
    assert(TlsCredentials.fromPem(one.chain ~ authority.pem, one.key).hasValue);
    foreach (bad; [
        TlsCredentials.fromPem(one.chain, two.key), TlsCredentials.fromPem("", one.key),
        TlsCredentials.fromPem(one.chain, ""), TlsCredentials.fromPem(one.key, one.chain),
        TlsCredentials.fromPem(one.chain ~ broken, one.key),
    ])
        assert(bad.hasError && bad.error.kind == TlsErrorKind.configuration);
    assert(TlsServerConfig.create(null).hasError);
    TlsCredentials[1] none;
    assert(TlsServerConfig.create(none[]).hasError);
}

private enum broken = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n";

/// TLV4: a program's own authorities.
@("trust.fromPem")
@safe unittest
{
    auto a = new TestAuthority("A"), b = new TestAuthority("B");
    auto both = TlsTrust.fromPem(a.pem ~ b.pem);
    assert(both.hasValue);
    auto f = Fixture.make;
    f.client = TlsClientConfig.create(both.value).value;
    TlsCredentials[1] identity = [b.issue("DNS:example.test").credentials];
    f.server = TlsServerConfig.create(identity[]).value;
    auto p = f.open;
    assertDone(p.shake(), p);

    foreach (text; ["", "no certificate", broken, a.pem ~ broken ~ b.pem])
        assert(TlsTrust.fromPem(text).error.kind == TlsErrorKind.configuration);
    assert(TlsTrust.fromDer([1, 2, 3]).hasError);
}

/// TLC5: secrets are kept only when the program asks for them.
@("engine.keyLog.onlyOnRequest")
@safe unittest
{
    import std.algorithm.searching : canFind, count;

    auto f = Fixture.make;
    auto quiet = f.open;
    char[2048] lines;
    assertDone(quiet.shake(), quiet);
    assert(quiet.client.takeKeyLog(lines[]) == 0);

    f.client = TlsClientConfig.create(f.authority.trust, keyLog: true).value;
    auto p = f.open;
    assertDone(p.shake(), p);
    char[10] small;
    assert(p.client.takeKeyLog(small[]) == 0, "too small a room takes nothing");
    const log = lines[0 .. p.client.takeKeyLog(lines[])];
    assert(log.length && log[$ - 1] == '\n' && log.count('\n') >= 4);
    assert(log.canFind("CLIENT_TRAFFIC_SECRET_0 ") && log.canFind("SERVER_TRAFFIC_SECRET_0 "));
    assert(p.client.takeKeyLog(lines[]) == 0, "taken once");
}

// ── sessions ────────────────────────────────────────────────────────────────

/// Completes a connection and keeps the sessions the server sent.
private bool visit(ref Fixture f, ref TlsSessionStore store, in TlsSessionKey key, bool old = false,
    bool alert = true) @safe
{
    import core.lifetime : move;

    import sparkles.tls.testing : limitVersion;

    auto c = TlsEngine.client(f.client, key.name, store.take(key));
    auto s = TlsEngine.server(f.server);
    assert(c.hasValue && s.hasValue);
    auto p = Pair(move(c.value), move(s.value));
    if (old)
        p.client.limitVersion(0x0303);
    assertDone(p.shake(), p);
    size_t n;
    ubyte[16] plain;
    assert(p.server.write(bytes("data"), n) == TlsStep.done);
    p.carry();
    while (p.client.read(plain[], n) == TlsStep.done) {}
    for (;;)
    {
        auto session = p.client.takeSession();
        if (!session.isSet)
            break;
        assert(session.isSingleUse == !old);
        store.put(key, move(session));
    }
    if (alert)
        p.client.close();
    return p.client.isResumed;
}

/// TLV7: a second connection resumes, each ticket serves once, and nothing that
/// was checked can change in between.
@("engine.sessions.resume")
@safe unittest
{
    import core.lifetime : move;

    auto f = Fixture.make("DNS:example.test,DNS:other.test");
    TlsSessionStore store;
    const name = PeerName.parse("example.test").value;
    auto key = TlsSessionKey(name, 443, f.client);

    assert(!visit(f, store, key));
    const held = store.length;
    assert(held > 0);
    {
        auto taken = store.take(key);
        assert(taken.isSet && store.length == held - 1, "a ticket is offered once");
        store.put(key, move(taken));
    }
    assert(visit(f, store, key));
    assert(visit(f, store, key, alert: false), "a connection without an alert keeps its session");
    assert(visit(f, store, key));

    // Anything else in the key: a full handshake.
    assert(!store.take(TlsSessionKey(PeerName.parse("other.test").value, 443, f.client)).isSet);
    assert(!store.take(TlsSessionKey(name, 8443, f.client)).isSet);
    auto same = TlsClientConfig.create(f.authority.trust, ["h2", "http/1.1"]).value;
    assert(!store.take(TlsSessionKey(name, 443, same)).isSet, "trust and protocols are the configuration's");
}

/// The same for TLS 1.2, whose sessions serve more than once.
@("engine.sessions.tls12")
@safe unittest
{
    auto f = Fixture.make;
    TlsSessionStore store;
    auto key = TlsSessionKey(PeerName.parse("example.test").value, 443, f.client);
    assert(!visit(f, store, key, old: true));
    assert(store.length == 1);
    assert(visit(f, store, key, old: true));
    assert(visit(f, store, key, old: true));
}

/// TLV5: a resumed session was judged when it began.
@("engine.sessions.noSecondVerdict")
@safe unittest
{
    import core.lifetime : move;

    auto f = Fixture.make;
    f.client = TlsClientConfig.create(systemDecides).value;
    TlsSession session;
    foreach (round; 0 .. 2)
    {
        auto c = TlsEngine.client(f.client, PeerName.parse("example.test").value, move(session));
        auto s = TlsEngine.server(f.server);
        auto p = Pair(move(c.value), move(s.value));
        p.shake();
        if (round == 0)
        {
            assert(p.client.handshake() == TlsStep.wantVerdict);
            p.client.supplyVerdict(TrustVerdict.trusted);
        }
        assertDone(p.shake(), p);
        assert(p.client.isResumed == (round == 1));
        ubyte[8] plain;
        size_t n;
        assert(p.server.write(bytes("x"), n) == TlsStep.done); // AWS-LC sends tickets with it
        p.carry();
        assert(p.client.read(plain[], n) == TlsStep.done && n == 1);
        session = p.client.takeSession();
        assert(session.isSet);
    }
}

/// TLV7: the store is bounded and drops the oldest.
@("sessions.store.bounded")
@safe unittest
{
    import core.lifetime : move;
    import std.conv : to;

    auto f = Fixture.make;
    TlsSessionStore store, source;
    auto key = TlsSessionKey(PeerName.parse("example.test").value, 443, f.client);
    visit(f, source, key, old: true);
    foreach (port; 0 .. TlsSessionStore.maxSessions + 3)
        store.put(TlsSessionKey(key.name, cast(ushort) port, f.client), source.take(key));
    assert(store.length == TlsSessionStore.maxSessions);
    assert(!store.take(TlsSessionKey(key.name, 2, f.client)).isSet);
    assert(store.take(TlsSessionKey(key.name, 3, f.client)).isSet);
    assert(store.take(TlsSessionKey(key.name, 258, f.client)).isSet);
}

/// TLC4: a client's certificate is presented when a server asks, and only then.
@("engine.client.certificate")
@safe unittest
{
    import sparkles.tls.testing : askForCertificate, peerCertificate;

    auto f = Fixture.make;
    const mine = f.authority.issue("DNS:client.test");
    foreach (has; [false, true])
        foreach (asked; [false, true])
        {
            f.client = TlsClientConfig.create(f.authority.trust, ["h2"],
                has ? mine.credentials : TlsCredentials.init).value;
            auto p = f.open;
            if (asked)
                p.server.askForCertificate();
            assertDone(p.shake(), p);
            assert(p.server.peerCertificate == (has && asked ? mine.chain : null));
        }
}

/// TLE9: nobody can ask for a certificate once the handshake is over.
@("engine.client.noAuthenticationLater")
@safe unittest
{
    import sparkles.tls.testing : askAfterHandshake;

    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    assert(!p.server.askAfterHandshake());
}

/// TLC5: a variable that makes other programs write their secrets to a file
/// does nothing here, however the TLS library was built.
@("engine.keyLog.noEnvironmentVariable")
@serial
@system unittest
{
    import std.file : exists;
    import std.process : environment;

    import sparkles.test_utils.tmpfs : TmpFS;

    auto disk = TmpFS.create();
    const path = disk.dir ~ "/keys";
    const former = environment.get("SSLKEYLOGFILE");
    environment["SSLKEYLOGFILE"] = path;
    scope (exit)
    {
        if (former is null)
            environment.remove("SSLKEYLOGFILE");
        else
            environment["SSLKEYLOGFILE"] = former;
    }
    auto f = Fixture.make;
    auto p = f.open;
    assertDone(p.shake(), p);
    assert(!path.exists);
}
