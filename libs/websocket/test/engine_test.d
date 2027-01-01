/// The engine against the sentences of `docs/specs/websocket/SPEC.md`.
module engine_test;

import std.array : replicate;
import std.conv : text;

import sparkles.websocket;

@safe:

/// A frame as RFC 6455 §5.2 has it, built without the engine. `mask` is what a
/// client uses; a server passes null. `form` forces a length of 2 or 8 bytes.
ubyte[] frame(uint first, const(char)[] payload, const(ubyte)[] mask = null, uint form = 0) pure
{
    ubyte[] all = [cast(ubyte) first];
    const n = payload.length;
    const masked = mask is null ? 0 : 0x80;
    if (form == 8 || form == 0 && n > 65_535)
    {
        all ~= cast(ubyte)(127 | masked);
        foreach_reverse (i; 0 .. 8)
            all ~= cast(ubyte)(cast(ulong) n >> 8 * i);
    }
    else if (form == 2 || n > 125)
        all ~= [cast(ubyte)(126 | masked), cast(ubyte)(n >> 8), cast(ubyte) n];
    else
        all ~= cast(ubyte)(n | masked);
    all ~= mask;
    foreach (i, c; payload)
        all ~= cast(ubyte)(mask is null ? c : c ^ mask[i & 3]);
    return all;
}

private immutable ubyte[] someMask = [0x12, 0x34, 0x56, 0x78];

/// The first byte of a frame.
enum uint fin = 0x80, text_ = 1, binary = 2, more = 0, close_ = 0x88, ping_ = 0x89, pong_ = 0x8a;

/// A frame that the engine with this role receives.
private ubyte[] to(WsRole role, uint first, const(char)[] payload, uint form = 0) pure
    => frame(first, payload, role == WsRole.server ? someMask : null, form);

WsEngine!role engineOf(WsRole role)(WsLimits limits = WsLimits.init) pure
{
    auto engine = WsEngine!role(limits);
    static if (role == WsRole.client)
        refill(engine);
    return engine;
}

/// "Random" bytes, all different from call to call.
void refill(ref WsClientEngine engine) pure
{
    ubyte[256] bytes;
    foreach (i, ref b; bytes)
        b = cast(ubyte)(i * 7 + engine.randomRoom);
    engine.addRandom(bytes[0 .. engine.randomRoom]);
}

/// The events of received bytes, in one line that does not depend on the cuts:
/// neighbouring slices of data are one.
string eventsOf(WsRole role)(ref WsEngine!role engine, const(ubyte)[] bytes, size_t every = size_t.max, size_t cut = 0) pure
{
    string all, data;
    void flush()
    {
        if (data.length)
            all ~= text(" ", data.length > 40 ? text(data.length, " bytes") : data);
        data = null;
    }

    auto input = bytes.dup;
    size_t from, upTo;
    for (bool isFirst = true; isFirst || upTo < input.length; isFirst = false)
    {
        upTo = cut ? cut : every > input.length - upTo ? input.length : upTo + every;
        cut = 0;
        for (;;)
        {
            const got = engine.receive(input[from .. upTo]);
            assert(got.consumed <= upTo - from);
            from += got.consumed;
            if (got.event == WsEvent.needInput)
            {
                assert(from == upTo);
                break;
            }
            if (got.event == WsEvent.data)
            {
                assert(got.data.length);
                data ~= cast(const(char)[]) got.data;
                continue;
            }
            flush();
            all ~= text(all.length ? " " : "", got.event);
            if (got.event == WsEvent.begin)
                all ~= text(":", engine.type);
            if (got.event == WsEvent.ping || got.event == WsEvent.pong)
                all ~= text("[", cast(const(char)[]) got.data, "]");
            if (got.event == WsEvent.closed)
                all ~= text("[", cast(uint) engine.closeCode, " ", engine.closeReason, "]");
            if (got.event == WsEvent.failed)
                all ~= text("[", cast(uint) engine.error.code, "]");
            if (got.event >= WsEvent.closed)
            {
                assert(engine.receive(input[from .. upTo]).event == got.event, "an ending is repeated");
                return all;
            }
        }
    }
    flush();
    return all;
}

/// What is pending, which then counts as sent.
ubyte[] sentBy(WsRole role)(ref WsEngine!role engine) pure
{
    ubyte[] all;
    while (engine.hasPending)
    {
        static if (role == WsRole.client)
            if (engine.needsRandom)
                refill(engine);
        const pending = engine.pending;
        assert(pending.bytes);
        foreach (slice; pending[])
            all ~= slice;
        engine.sent(pending.bytes);
    }
    return all;
}

/// Checks the events for both roles, whole, by single bytes and at every cut.
private void check(WsRole role)(const(ubyte)[] bytes, string expected, int line = __LINE__)
{
    auto engine = engineOf!role;
    const whole = eventsOf(engine, bytes);
    assert(whole == expected, text("line ", line, ": ", whole));
    engine = engineOf!role;
    assert(eventsOf(engine, bytes, 1) == expected, text("line ", line, ", by single bytes"));
    if (bytes.length < 400)
        foreach (cut; 1 .. bytes.length)
        {
            engine = engineOf!role;
            assert(eventsOf(engine, bytes, size_t.max, cut) == expected, text("line ", line, ", cut at ", cut));
        }
}

private void checkBoth(scope ubyte[] delegate(WsRole) @safe make, string expected, int line = __LINE__)
{
    check!(WsRole.client)(make(WsRole.client), expected, line);
    check!(WsRole.server)(make(WsRole.server), expected, line);
}

/// The examples of RFC 6455 §5.7.
@("engine.receive.rfc6455")
unittest
{
    check!(WsRole.client)([0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f], "begin:text Hello end");
    check!(WsRole.server)([0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58], "begin:text Hello end");
    check!(WsRole.client)([0x01, 0x03, 0x48, 0x65, 0x6c, 0x80, 0x02, 0x6c, 0x6f], "begin:text Hello end");
    check!(WsRole.client)([0x89, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f], "ping[Hello]");
    check!(WsRole.server)([0x8a, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58], "pong[Hello]");
}

/// WSF1: each refusal alone, for both roles.
@("engine.receive.refused")
unittest
{
    foreach (bit; [0x40, 0x20, 0x10])
        foreach (type; [fin | text_, fin | binary, close_, ping_])
            checkBoth(role => to(role, type | bit, "a"), "failed[1002]");
    foreach (type; 0 .. 16)
        if (type > 2 && type < 8 || type > 10)
            foreach (bit; [0, 0x80])
                checkBoth(role => to(role, type | bit, ""), "failed[1002]");
    foreach (type; [8, 9, 10])
        checkBoth(role => to(role, type, ""), "failed[1002]");
    foreach (type; [close_, ping_, pong_])
    {
        checkBoth(role => to(role, type, "x".replicate(126)), "failed[1002]");
        checkBoth(role => to(role, type, "x", 2), "failed[1002]");
    }
    checkBoth(role => to(role, fin | more, "a"), "failed[1002]");
    checkBoth(role => to(role, more, "a"), "failed[1002]");
    checkBoth(role => to(role, text_, "a") ~ to(role, fin | text_, "b"), "begin:text a failed[1002]");
    checkBoth(role => to(role, fin | text_, "a") ~ to(role, fin | more, "b"), "begin:text a end failed[1002]");
    // The wrong mask.
    check!(WsRole.client)(frame(fin | text_, "a", someMask), "failed[1002]");
    check!(WsRole.server)(frame(fin | text_, "a"), "failed[1002]");
}

/// WSF1: lengths at the ends of each form, and in a longer form than they need.
@("engine.receive.lengths")
unittest
{
    foreach (n; [0, 1, 125, 126, 127, 65_535, 65_536])
        foreach (form; [0, 2, 8])
        {
            if (form == 2 && n > 65_535)
                continue;
            const isShortest = form == 0 || (n <= 125 ? 0 : n <= 65_535 ? 2 : 8) == form;
            const expected = !isShortest ? "failed[1002]"
                : n == 0 ? "begin:binary end" : text("begin:binary ", n > 40 ? text(n, " bytes") : "x", " end");
            checkBoth(role => to(role, fin | binary, "x".replicate(n), form), expected);
        }
    // The highest bit, and an announced length of 2^62 followed by silence.
    check!(WsRole.client)([0x82, 127, 0x80, 0, 0, 0, 0, 0, 0, 0], "failed[1002]");
    check!(WsRole.client)([0x82, 127, 0x40, 0, 0, 0, 0, 0, 0, 0], "begin:binary");
}

/// WSF2, WSF3: control frames between the frames of a message, and a character that
/// each of them cuts.
@("engine.receive.text")
unittest
{
    enum all = "a\u00e4\u20ac\U0001F600z";
    foreach (cut; 0 .. all.length + 1)
        foreach (second; cut .. all.length + 1)
            checkBoth(role => to(role, text_, all[0 .. cut]) ~ to(role, ping_, "p")
                ~ to(role, more, all[cut .. second]) ~ to(role, pong_, "") ~ to(role, fin | more, all[second .. $]),
                text("begin:text", cut ? " " : "", all[0 .. cut], " ping[p]", second > cut ? " " : "", all[cut .. second],
                    " pong[]", second < all.length ? " " : "", all[second .. $], " end"));

    checkBoth(role => to(role, fin | text_, "ab\xff"), "begin:text ab failed[1007]");
    checkBoth(role => to(role, text_, "ab\xe2\x82") ~ to(role, fin | more, "(x"), "begin:text ab\xe2\x82 failed[1007]");
    checkBoth(role => to(role, fin | text_, "ab\xe2\x82"), "begin:text ab\xe2\x82 failed[1007]");
    // Not later than the frame with the wrong byte, and not at all in a binary one.
    checkBoth(role => to(role, text_, "\xc0"), "begin:text failed[1007]");
    checkBoth(role => to(role, fin | binary, "\xc0\xff"), "begin:binary \xc0\xff end");
}

/// WSC2, WSC3: every code from 0 to 5000.
@("engine.receive.close")
unittest
{
    foreach (uint code; 0 .. 5001)
    {
        const payload = [cast(char)(code >> 8), cast(char) code] ~ "why".dup;
        auto engine = engineOf!(WsRole.client);
        const expected = isSendable(cast(WsCode) code) ? text("closed[", code, " why]") : "failed[1002]";
        assert(eventsOf(engine, to(WsRole.client, close_, payload)) == expected);
        // The answer has the same code, or the one for the violation.
        const answer = code == 0 || expected[0] == 'f' ? 1002 : code;
        const sent = sentBy(engine);
        assert(sent.length == 8 && sent[0] == close_ && sent[1] == 0x82);
        assert((sent[6] ^ sent[2]) == answer >> 8 && (sent[7] ^ sent[3]) == (answer & 0xff));
        assert(engine.isCloseSent && !engine.hasPending && engine.send(WsType.text, null).hasError);
    }
    checkBoth(role => to(role, close_, ""), "closed[0 ]");
    checkBoth(role => to(role, close_, "\x03"), "failed[1002]");
    checkBoth(role => to(role, close_, "\x03\xe8\xff"), "failed[1007]");
    checkBoth(role => to(role, close_, "\x03\xe8" ~ "x".replicate(123)), "closed[1000 " ~ "x".replicate(123) ~ "]");
    // What follows is never read.
    checkBoth(role => to(role, close_, "") ~ to(role, 0xff, "?"), "closed[0 ]");

    auto engine = engineOf!(WsRole.server);
    cast(void) eventsOf(engine, to(WsRole.server, close_, ""));
    assert(sentBy(engine) == [0x88, 0], "a goodbye without a code gets one without a code");
    assert(engine.transportEnded == WsEvent.closed && engine.error.kind == WsErrorKind.closed);
}

/// WSC3: the transport ends after each byte of a conversation.
@("engine.transportEnded.everywhere")
unittest
{
    const all = to(WsRole.client, text_, "abc") ~ to(WsRole.client, fin | more, "d") ~ to(WsRole.client, close_, "\x03\xe8");
    foreach (n; 0 .. all.length + 1)
    {
        auto engine = engineOf!(WsRole.client);
        cast(void) eventsOf(engine, all[0 .. n]);
        cast(void) engine.send(WsType.text, cast(const(ubyte)[]) "x");
        const expected = n == all.length ? WsEvent.closed : WsEvent.truncated;
        assert(engine.transportEnded == expected && engine.transportEnded == expected);
        assert(engine.receive(null).event == expected);
        assert(engine.error.kind == (n == all.length ? WsErrorKind.closed : WsErrorKind.truncated));
        if (expected == WsEvent.truncated)
            assert(!engine.hasPending && engine.close.hasError);
    }
}

/// WSC1: a goodbye from this side.
@("engine.close")
unittest
{
    auto engine = engineOf!(WsRole.server);
    // The frame on its way is finished, the rest of the message is not sent.
    assert(!engine.send(WsType.binary, new ubyte[](40_000)).hasError);
    const first = engine.pending.bytes;
    assert(first == 16 * 1024 + 4);
    engine.sent(10);
    assert(!engine.close(WsCode.goingAway, "later").hasError);
    const rest = sentBy(engine);
    assert(rest.length == first - 10 + 9);
    assert(rest[$ - 9 .. $] == frame(close_, "\x03\xe9later"));
    assert(engine.isCloseSent && !engine.takesData);
    assert(engine.close.hasError && engine.ping.hasError && engine.send(WsType.text, null).hasError);
    // Messages are dropped, also the end of one that has begun, and pings get no answer.
    static ubyte[] r(uint first, const(char)[] payload) pure => to(WsRole.server, first, payload);
    assert(eventsOf(engine, r(text_, "ab") ~ r(ping_, "") ~ r(fin | more, "\xff") ~ r(fin | text_, "c")
        ~ r(close_, "\x03\xe8ok")) == "ping[] closed[1000 ok]");
    assert(!engine.hasPending, "there is one goodbye from each side");

    // Both at once.
    engine = engineOf!(WsRole.server);
    cast(void) engine.close;
    assert(eventsOf(engine, r(close_, "\x0f\xa0")) == "closed[4000 ]");
    assert(sentBy(engine) == frame(close_, "\x03\xe8"));

    foreach (code; [1, 999, 1004, 1005, 1006, 1015, 2999, 5000])
        assert(engineOf!(WsRole.server).closeWith(code, "").kind == WsErrorKind.invalidCall);
    assert(engineOf!(WsRole.server).closeWith(1000, "x".replicate(124)).kind == WsErrorKind.invalidCall);
    assert(engineOf!(WsRole.server).closeWith(1000, "\xff").kind == WsErrorKind.invalidCall);
    assert(engineOf!(WsRole.server).closeWith(0, "x").kind == WsErrorKind.invalidCall);
    assert(engineOf!(WsRole.server).closeWith(1000, "x".replicate(123)).kind == WsErrorKind.none);
}

private WsError closeWith(WsServerEngine engine, uint code, string reason)
{
    auto done = engine.close(cast(WsCode) code, reason);
    return done.hasError ? done.error : WsError.init;
}

/// WSF5: the latest of several pings is answered, between two frames of a message.
@("engine.pings")
unittest
{
    static ubyte[] r(uint first, const(char)[] payload) pure => to(WsRole.server, first, payload);
    auto engine = engineOf!(WsRole.server);
    ubyte[] message = new ubyte[](40_000);
    cast(void) engine.send(WsType.binary, message);
    engine.sent(engine.pending.bytes - 1);
    ubyte[] pings;
    foreach (i; 0 .. 10)
        pings ~= r(ping_, text("ping ", i));
    cast(void) eventsOf(engine, pings);
    const rest = sentBy(engine);
    assert(rest[0] == 0 && rest[1 .. 9] == frame(pong_, "ping 9"), "one answer, behind the frame");
    assert(rest.length == 1 + 8 + 4 + 16_384 + 4 + 7_232);

    // A question of this side: one at a time, and its answer costs nothing.
    WsLimits none = {misbehaviour: 0};
    engine = engineOf!(WsRole.server)(none);
    assert(!engine.ping(cast(const(ubyte)[]) "?").hasError);
    assert(engine.ping.error.kind == WsErrorKind.invalidCall);
    assert(sentBy(engine) == frame(ping_, "?") && !engine.ping.hasError);
    cast(void) sentBy(engine);
    assert(eventsOf(engine, r(pong_, "?")) == "pong[?]");
    assert(eventsOf(engine, r(pong_, "?")) == "failed[1008]", "nobody asked");
    assert(engineOf!(WsRole.server).pingTooLong);
}

private bool pingTooLong(WsServerEngine engine) => engine.ping(new ubyte[](126)).hasError && !engine.ping(new ubyte[](125)).hasError;

/// WSF6: each limit reached, and exceeded by one.
@("engine.limits")
unittest
{
    static ubyte[] r(uint first, const(char)[] payload) pure => to(WsRole.server, first, payload);
    WsLimits limits = {messageBytes: 10, misbehaviour: 3};
    string of(const(ubyte)[] bytes)
    {
        auto engine = engineOf!(WsRole.server)(limits);
        return eventsOf(engine, bytes);
    }

    assert(of(r(fin | binary, "0123456789")) == "begin:binary 0123456789 end");
    assert(of(r(fin | binary, "0123456789a")) == "failed[1009]");
    limits.misbehaviour = 9;
    assert(of(r(binary, "01234") ~ r(fin | more, "56789")) == "begin:binary 0123456789 end");
    assert(of(r(binary, "01234") ~ r(fin | more, "56789a")) == "begin:binary 01234 failed[1009]");
    limits = WsLimits(misbehaviour: 3);
    const empty = r(more, "");
    assert(of(r(text_, "") ~ empty ~ empty) == "begin:text");
    assert(of(r(text_, "") ~ empty ~ empty ~ empty) == "begin:text failed[1008]");
    assert(of(r(text_, "x".replicate(16)) ~ empty ~ empty ~ empty) == "begin:text " ~ "x".replicate(16));
    assert(of(r(ping_, "") ~ r(ping_, "") ~ r(ping_, "") ~ r(ping_, "")) == "ping[] ping[] ping[] failed[1008]");
    // Small whole messages are ordinary, and a minute gives the budget back.
    auto engine = engineOf!(WsRole.server)(limits);
    foreach (_; 0 .. 10_000)
        assert(eventsOf(engine, r(fin | text_, "k")) == "begin:text k end");
    foreach (_; 0 .. 20)
    {
        assert(eventsOf(engine, r(ping_, "") ~ r(ping_, "") ~ r(ping_, "")) == "ping[] ping[] ping[]");
        engine.restoreBudget;
    }
    engine.refuse(WsCode.messageTooBig, "larger than the buffer");
    assert(engine.error.kind == WsErrorKind.failed && sentBy(engine)[$ - 4 .. $] == frame(close_, "\x03\xf1"));
}

/// WSF4, WSL5: every frame that a client sends has the next four random bytes, and
/// unmasked it is what was asked for.
@("engine.send.masks")
unittest
{
    auto engine = WsClientEngine(WsLimits(frameBytes: 1000));
    ubyte[] wire, given;
    uint counter;
    bool[uint] seen;
    size_t frames;
    void drain()
    {
        while (engine.hasPending)
        {
            if (engine.needsRandom)
            {
                assert(engine.pending.bytes == 0, "nothing is sent without random bytes");
                ubyte[4][] fresh = new ubyte[4][](engine.randomRoom / 4);
                foreach (ref four; fresh)
                {
                    ++counter;
                    four = [cast(ubyte)(counter >> 24), cast(ubyte)(counter >> 16), cast(ubyte)(counter >> 8), cast(ubyte) counter];
                }
                engine.addRandom(joined(fresh));
            }
            ubyte[] one;
            foreach (slice; engine.pending[])
                one ~= slice;
            engine.sent(one.length);
            ++frames;
            assert(one[1] & 0x80);
            const at = (one[1] & 0x7f) == 126 ? 4 : 2;
            const mask = one[at] << 24 | one[at + 1] << 16 | one[at + 2] << 8 | one[at + 3];
            assert(mask != 0 && mask <= counter && mask !in seen);
            seen[mask] = true;
        }
    }

    foreach (i; 0 .. 3_300)
    {
        assert(!engine.send(i % 2 ? WsType.text : WsType.binary, cast(const(ubyte)[]) "x".replicate(i % 1700)).hasError);
        assert(!engine.ping.hasError);
        drain;
        auto input = frame(ping_, "answer me");
        cast(void) engine.receive(input);
        engine.restoreBudget;
        drain;
    }
    assert(frames > 10_000 && seen.length == frames);
}

/// A message can be taken back until a byte of it has left, and what follows is whole.
@("engine.takeBack")
unittest
{
    static ubyte[] wire(ref WsServerEngine engine)
    {
        ubyte[] all;
        while (engine.hasPending)
        {
            foreach (slice; engine.pending[])
                all ~= slice;
            engine.sent(engine.pending.bytes);
        }
        return all;
    }

    const(ubyte)[] message = cast(const(ubyte)[]) "0123456789";
    auto engine = WsServerEngine(WsLimits(frameBytes: 4));
    assert(!engine.holdsPiece && engine.takeBack);
    foreach (wasAsked; [false, true])
    {
        assert(!engine.send(WsType.text, message).hasError && engine.holdsPiece);
        if (wasAsked)
            cast(void) engine.pending;
        assert(engine.takeBack && !engine.holdsPiece && !engine.hasPending);
        assert(!engine.send(WsType.binary, message[0 .. 1]).hasError);
        assert(wire(engine) == "\x82\x010" && !engine.holdsPiece);
    }
    // A ping that is on its way stays.
    assert(!engine.ping.hasError && engine.pending.bytes == 2);
    engine.sent(1);
    assert(!engine.send(WsType.text, message).hasError && engine.takeBack);
    assert(wire(engine) == "\x00");
    // A byte of the first frame, and the place between two frames.
    foreach (n; [1, 6])
    {
        auto other = WsServerEngine(WsLimits(frameBytes: 4));
        assert(!other.send(WsType.text, message).hasError);
        cast(void) other.pending;
        other.sent(n);
        assert(!other.takeBack && other.holdsPiece);
        // A goodbye cuts it off, and that can be seen.
        assert(!other.close.hasError);
        cast(void) wire(other);
        assert(other.isCloseSent && other.holdsPiece);
    }
}

private ubyte[] joined(ubyte[4][] parts)
{
    ubyte[] all;
    foreach (part; parts)
        all ~= part[];
    return all;
}

/// Messages through both engines: whole, in pieces, and with output and input cut at
/// every size.
@("engine.bothRoles")
unittest
{
    static void converse(WsRole role)(size_t step)
    {
        enum other = role == WsRole.client ? WsRole.server : WsRole.client;
        auto from = engineOf!role(WsLimits(frameBytes: 50));
        auto to = engineOf!other;
        string events;
        void carry()
        {
            while (from.hasPending)
            {
                static if (role == WsRole.client)
                    if (from.needsRandom)
                        refill(from);
                ubyte[] taken;
                foreach (slice; from.pending[])
                    taken ~= slice;
                if (taken.length > step)
                    taken = taken[0 .. step];
                from.sent(taken.length);
                const more = eventsOf(to, taken);
                events ~= more.length ? " " ~ more : "";
            }
        }

        foreach (n; [0, 1, 49, 50, 51, 120])
        {
            assert(from.takesData && !from.send(WsType.binary, cast(const(ubyte)[]) "x".replicate(n)).hasError);
            assert(!from.takesData && from.send(WsType.binary, null).hasError);
            carry;
        }
        assert(!from.send(WsType.text, cast(const(ubyte)[]) "a\xe2", isEnd: false).hasError);
        carry;
        assert(from.send(WsType.text, cast(const(ubyte)[]) "b", isEnd: true).error.kind == WsErrorKind.invalidCall);
        assert(from.send(WsType.text, null, isEnd: true).error.kind == WsErrorKind.invalidCall);
        assert(from.send(WsType.binary, null, isEnd: true).error.kind == WsErrorKind.invalidCall);
        assert(!from.send(WsType.text, null, isEnd: false).hasError && !from.hasPending);
        assert(!from.send(WsType.text, cast(const(ubyte)[]) "\x82\xac", isEnd: true).hasError);
        carry;
        assert(from.send(WsType.text, cast(const(ubyte)[]) "\xff").error.kind == WsErrorKind.invalidCall);
        cast(void) from.close(WsCode.normal, "bye");
        carry;
        size_t begins, ends;
        foreach (i; 0 .. events.length)
        {
            begins += events.length - i >= 5 && events[i .. i + 5] == "begin";
            ends += events.length - i >= 4 && events[i .. i + 4] == " end";
        }
        assert(begins == 7 && ends == 7 && events[$ - 16 .. $] == "closed[1000 bye]", events);
    }

    foreach (step; 1 .. 70)
    {
        converse!(WsRole.client)(step);
        converse!(WsRole.server)(step);
    }
}

/// WSP2: all operations can be called from code with these attributes, and a warm
/// engine asks for no memory.
@("engine.attributes")
@safe nothrow @nogc unittest
{
    import sparkles.base.memory_source : CountingSource;

    static CountingSource counted;
    static immutable ubyte[8000] payload = 'x';
    {
        auto client = WsClientEngine(WsLimits.init, counted.source);
        auto server = WsServerEngine(WsLimits.init, counted.source);
        ubyte[16_000] wire = void;
        size_t before;
        foreach (round; 0 .. 3)
        {
            before = counted.requests;
            ubyte[256] random = 3;
            client.addRandom(random[0 .. client.randomRoom]);
            assert(!client.send(WsType.text, payload[]).hasError && !client.ping.hasError);
            size_t ends;
            while (client.hasPending)
            {
                size_t n;
                foreach (slice; client.pending[])
                {
                    wire[n .. n + slice.length] = slice;
                    n += slice.length;
                }
                client.sent(n);
                for (size_t at;;)
                {
                    const got = server.receive(wire[at .. n]);
                    at += got.consumed;
                    ends += got.event == WsEvent.end;
                    if (got.event == WsEvent.needInput)
                        break;
                }
            }
            assert(ends == 1);
            server.sent(server.pending.bytes);
        }
        assert(counted.requests == before && counted.blocks == 1);
        counted.refuseFrom = 0;
        auto poor = WsClientEngine(WsLimits.init, counted.source);
        assert(poor.send(WsType.binary, payload[]).error.kind == WsErrorKind.outOfMemory);
        assert(!client.close.hasError);
    }
    assert(counted.blocks == 0);
}

/// WSP3: random frames, random cuts. The events are the same for every cut, and
/// nothing crashes.
@("engine.fuzz")
unittest
{
    import std.random : Mt19937, uniform;

    auto random = Mt19937(7);
    static immutable string[] payloads = ["", "a", "\u20ac", "\xe2\x82", "\xac", "\xff", "0123456789abcdef", "\x03\xe8",
        "\x03\xe8ok", "\x03", "\x0f\xa0\xff"];
    static immutable uint[] types = [0, 0x80, 1, 0x81, 2, 0x82, 0x88, 0x89, 0x8a];
    void run(WsRole role)()
    {
        ubyte[] wire;
        foreach (_; 0 .. uniform(1, 9, random))
            wire ~= to(role, uniform(0, 20, random) ? types[uniform(0, types.length, random)] : uniform(0, 256, random),
                payloads[uniform(0, payloads.length, random)], uniform(0, 12, random) ? 0 : 2);
        if (wire.length && uniform(0, 4, random) == 0)
            wire[uniform(0, wire.length, random)] = uniform!ubyte(random);
        string expected;
        ubyte[] answer;
        foreach (round; 0 .. 4)
        {
            auto engine = engineOf!role;
            const got = round == 0 ? eventsOf(engine, wire) : round == 1 ? eventsOf(engine, wire, 1)
                : eventsOf(engine, wire, size_t.max, uniform(0, wire.length + 1, random));
            if (round == 0)
            {
                expected = got;
                answer = sentBy(engine);
            }
            assert(got == expected && sentBy(engine) == (round ? answer : null));
        }
    }

    foreach (_; 0 .. 20_000)
    {
        run!(WsRole.client);
        run!(WsRole.server);
    }
}
