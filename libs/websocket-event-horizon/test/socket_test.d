/// The client against the sentences of `docs/specs/websocket/SPEC.md`.
module socket_test;

version (unittest)  :

import core.lifetime : move;
import core.time : Duration, hours, MonoTime, msecs, seconds;
import std.algorithm : canFind, filter, map, startsWith;
import std.array : array, join, replicate;
import std.conv : text;

import sparkles.event_horizon;
import sparkles.event_horizon.testing : advanceAndSettle, TestSched;
import sparkles.http;
import sparkles.http.client;
import sparkles.websocket;
import sparkles.websocket.client;

private alias Sim = SimNet!(TestSched.Waker);
private alias SimRow = Ctx!(Sim, SimResolver!(TestSched.Waker), TestClock!(TestSched.Waker));

/// What a scenario has.
private struct World
{
    TestSched* sched;
    SimRow row;

    Sim net() => row.cap!"net";
    Duration now() => row.cap!"clock".now - MonoTime.zero;
    void sleep(Duration time) { cast(void) row.cap!"clock".sleep(time); }
}

/// Runs `scenario` on a simulated network and checks that nothing is left.
private void simulated(scope void delegate(ref World) scenario, SimLink link = SimLink.init) @system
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

/// A server's end, which reads with the library's engine and writes what a test says.
private struct Peer(S)
{
    S stream;
    string head; // of the request
    WsServerEngine engine;
    ubyte[] input;
    string message;

    /// Reads the request.
    bool listen()
    {
        while (!head.canFind("\r\n\r\n"))
        {
            ubyte[4096] room;
            auto n = stream.recvInto(room[]);
            if (n.hasError || n.value == 0)
                return false;
            head ~= cast(const(char)[]) room[0 .. n.value];
        }
        assert(head[$ - 4 .. $] == "\r\n\r\n", "the client did not wait for the answer");
        return true;
    }

    /// The value of a field of the request.
    string field(string name)
    {
        foreach (line; head.lines)
            if (line.startsWith(name ~ ": "))
                return line[name.length + 2 .. $];
        return null;
    }

    /// Accepts, with more fields and with bytes right behind.
    void accept(string fields = null, string early = null)
    {
        WsAcceptText room;
        say(text("HTTP/1.1 101 Ok\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: ",
            acceptFor(field("Sec-WebSocket-Key"), room), "\r\n", fields, "\r\n", early));
    }

    /// Whether the client closes and sends nothing before.
    bool isLeft()
    {
        ubyte[1] room;
        auto n = stream.recvInto(room[]);
        return input.length == 0 && (n.hasError || n.value == 0);
    }

    bool say(const(char)[] bytes) => !stream.sendAll(cast(const(ubyte)[]) bytes).hasError;

    /// What the client does next: a message, `ping`, `pong`, `close`, or `end`. With
    /// `answers`, a ping is answered by the engine.
    string hear()
    {
        for (;;)
        {
            const got = engine.receive(input);
            auto data = (cast(const(char)[]) got.data).idup;
            input = input[got.consumed .. $];
            final switch (got.event)
            {
                case WsEvent.begin: message = engine.type == WsType.text ? "text " : "binary "; break;
                case WsEvent.data: message ~= data; break;
                case WsEvent.end: return message;
                case WsEvent.ping: return "ping " ~ data;
                case WsEvent.pong: return "pong " ~ data;
                case WsEvent.closed: return text("close ", cast(uint) engine.closeCode, " ", engine.closeReason);
                case WsEvent.failed: return text("failed: ", engine.error.rule);
                case WsEvent.truncated: return "end";
                case WsEvent.needInput:
                    auto room = new ubyte[](4096);
                    auto n = stream.recvInto(room);
                    if (n.hasError || n.value == 0)
                    {
                        cast(void) engine.transportEnded;
                        break;
                    }
                    input ~= room[0 .. n.value];
                    break;
            }
        }
    }
}

private string[] lines(string head)
{
    import std.string : split;

    return head.split("\r\n");
}

/// A frame of a server.
private string frame(uint opcode, string payload, bool isFinal = true)
{
    string head = [cast(char)(opcode | (isFinal ? 0x80 : 0))];
    if (payload.length < 126)
        head ~= cast(char) payload.length;
    else
        head ~= [cast(char) 126, cast(char)(payload.length >> 8), cast(char)(payload.length & 255)];
    return head ~ payload;
}

private string textFrame(string payload) => frame(1, payload);
private string closeFrame(uint code, string reason = null)
    => frame(8, text(cast(char)(code >> 8), cast(char)(code & 255), reason));
private enum string bareClose = frame(8, null);

/// Runs `fn` with a WebSocket while `serve` plays the server at 10.0.0.1:80.
private void converse(alias serve, alias fn)(WebSocketOptions options = WebSocketOptions.init,
    SimLink link = SimLink.init, ClientConfig* config = null)
{
    simulated((ref world) {
        auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
        together!((ref sc) {
            Throwable failure;
            sc.spawn(() {
                try
                {
                    auto peer = Peer!(typeof(listener.accept.value))(move(listener.accept.value));
                    if (peer.listen)
                        serve(peer, world);
                }
                catch (Throwable t)
                    failure = t;
            });
            cast(void) withHttpClient!((ref client) {
                auto socket = connectWebSocket(client, "ws://h.test/x?q", options);
                assert(socket.hasValue, socket.hasError ? text(socket.error) : null);
                fn(socket.value, world);
            })(*world.sched, world.row, config ? *config : ClientConfig.init);
            cast(void) world.sleep(1000.seconds); // for what the server still does
            if (failure !is null)
                throw failure;
        })(*world.sched);
    }, link);
}

/// Runs the parts of a scenario at once, and throws what the first of them threw.
private void together(ref World world, scope void delegate()[] parts...)
{
    auto outcome = withScope!((ref sc) {
        foreach (part; parts[1 .. $])
            sc.spawn(part);
        parts[0]();
    })(*world.sched);
    if (outcome.hasError && outcome.error.defect !is null)
        throw outcome.error.defect;
}

/// The next message as text, or the error.
private string next(S)(ref S socket, size_t maximum = 1 << 20)
{
    auto got = socket.receiveMessage(maximum);
    if (got.hasError)
        return text(got.error.kind);
    return text(got.value.type, " ", cast(const(char)[]) got.value.data);
}

/// WSH1, WSH2, WSA4: what is asked, and that nothing behind the answer is lost.
@("socket.connect")
@system unittest
{
    Fields fields;
    cast(void) fields.add("Authorization", "secret");
    static immutable string[2] protocols = ["b.v2", "b.v1"];
    auto options = WebSocketOptions(protocols[], fields: &fields);
    string[] keys;
    foreach (segment; [1, 3, 17, 1000])
        converse!((ref peer, ref world) {
            assert(peer.head.startsWith("GET /x?q HTTP/1.1\r\nHost: h.test\r\n"));
            assert(peer.field("Sec-WebSocket-Version") == "13" && peer.field("Upgrade") == "websocket");
            assert(peer.field("Sec-WebSocket-Protocol") == "b.v2, b.v1" && peer.field("Authorization") == "secret");
            assert(!peer.head.canFind("Extensions") && !keys.canFind(peer.field("Sec-WebSocket-Key")));
            keys ~= peer.field("Sec-WebSocket-Key");
            peer.accept("Sec-WebSocket-Protocol: b.v1\r\n", textFrame("early") ~ frame(2, "\x00", false)
                ~ frame(9, "p") ~ frame(0, "\x01") ~ textFrame(""));
            assert(peer.hear == "pong p");
            assert(peer.hear == "text hello" && peer.hear == "binary \xFF" && peer.hear == "text ");
            peer.say(textFrame("x".replicate(30_000)) ~ closeFrame(3000, "bye"));
            assert(peer.hear == "close 3000 ");
        }, (ref socket, ref world) {
            assert(socket.protocol == 1 && socket.isOpen && !socket.isSecure);
            assert(next(socket) == "text early" && next(socket) == "binary \x00\x01" && next(socket) == "text ");
            assert(!socket.sendText("hello").hasError && !socket.sendBinary([255]).hasError);
            assert(!socket.sendText("").hasError);
            assert(next(socket) == "text " ~ "x".replicate(30_000));
            foreach (_; 0 .. 2)
                assert(next(socket) == "closed" && socket.closeCode == 3000 && socket.closeReason == "bye");
            assert(!socket.isOpen && socket.sendText("late").error.kind == WsErrorKind.closed);
            assert(!socket.close.hasError, "it is over already");
        })(options, SimLink(segmentSize: segment));
    assert(keys.length == 4);
}

/// The events of messages that are read in pieces.
@("socket.receive")
@system unittest
{
    converse!((ref peer, ref world) {
        peer.accept(null, frame(1, "ab", false));
        world.sleep(1.seconds);
        peer.say(frame(0, null, false) ~ frame(0, "c") ~ frame(2, "rest", false) ~ frame(0, "."));
    }, (ref socket, ref world) {
        string log;
        foreach (_; 0 .. 5)
        {
            const got = socket.receive.value;
            log ~= text(got.type, " ", got.part, " ", cast(const(char)[]) got.data, ";");
        }
        assert(log == "text begin ;text data ab;text data c;text end ;binary begin ;", log);
        assert(next(socket) == "binary rest.", "the rest of a message");
        assert(next(socket) == "truncated" && socket.closeCode == WsCode.none);
    });
}

/// WSH1, WSH2: what the caller, the server and the network can do wrong.
@("socket.connect.errors")
@system unittest
{
    static WebSocketError connect(string answer, const(string)[] protocols = null, bool isOptional = false,
        string url = "ws://h.test/")
    {
        WebSocketError error;
        simulated((ref world) {
            auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
            together!((ref sc) {
                sc.spawnDaemon(() {
                    auto stream = listener.accept;
                    if (stream.hasError)
                        return;
                    auto peer = Peer!(typeof(stream.value))(move(stream.value));
                    if (!peer.listen)
                        return;
                    if (answer.startsWith("+"))
                        peer.accept(answer[1 .. $]);
                    else
                        peer.say(answer);
                });
                cast(void) withHttpClient!((ref client) {
                    auto socket = connectWebSocket(client, url, WebSocketOptions(protocols, isOptional));
                    if (socket.hasError)
                        error = socket.error;
                })(*world.sched, world.row);
            })(*world.sched);
        });
        return error;
    }

    foreach (url; ["http://h.test/", "h.test", "", "ws://h.test/#a", "wss"])
        assert(connect(null, url: url).kind == WsErrorKind.invalidCall, url);
    foreach (names; [["a", "a"], ["a b"], [""]])
        assert(connect(null, names).kind == WsErrorKind.invalidCall);
    assert(connect("+").kind == WsErrorKind.none);
    assert(connect("+", ["a"], true).kind == WsErrorKind.none);
    assert(connect("+", url: "WS://h.test").kind == WsErrorKind.none);
    assert(connect("+", ["a"]).kind == WsErrorKind.badAnswer);
    assert(connect("+Sec-WebSocket-Protocol: b\r\n", ["a"]).kind == WsErrorKind.badAnswer);
    assert(connect("+Sec-WebSocket-Extensions: x\r\n").kind == WsErrorKind.badAnswer);
    const refused = connect("HTTP/1.1 403 No\r\nContent-Length: 0\r\n\r\n");
    assert(refused.kind == WsErrorKind.refused && refused.status == 403);
    assert(connect("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: websocket\r\n\r\n").kind == WsErrorKind.badAnswer);
    const other = connect("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: other\r\n\r\n");
    assert(other.kind == WsErrorKind.noConnection && other.cause.kind == HttpErrorKind.protocol, text(other));
    const gone = connect(null, url: "ws://gone.test/");
    assert(gone.kind == WsErrorKind.noConnection && gone.cause.kind == HttpErrorKind.resolve);
    assert(connect(null, url: "ws://h.test:81/").cause.io.kind == ErrorKind.connectionRefused);

    Fields owned;
    cast(void) owned.add("sec-websocket-key", "x");
    simulated((ref world) {
        cast(void) withHttpClient!((ref client) {
            auto socket = connectWebSocket(client, "ws://h.test/", WebSocketOptions(fields: &owned));
            assert(socket.error.kind == WsErrorKind.invalidCall);
        })(*world.sched, world.row);
        cast(void) withHttpClient!((ref client) {
            auto socket = connectWebSocket(client, "ws://h.test/");
            assert(socket.error.cause.kind == HttpErrorKind.connect, "the filter of the client applies");
        })(*world.sched, world.row, ClientConfig.init, PublicAddressesOnly.init);
    });
}

/// WSC1: the client's goodbye, with a server that answers, one that is busy, and one
/// that says nothing.
@("socket.close")
@system unittest
{
    enum link = SimLink(latency: 10.msecs);
    foreach (readsBeside; [false, true])
    {
        converse!((ref peer, ref world) {
            peer.accept(null, textFrame("one"));
            assert(peer.hear == "close 1001 done", peer.message);
            peer.say(textFrame("late") ~ closeFrame(1001));
            cast(void) peer.stream.shutdownSend;
            assert(peer.isLeft);
        }, (ref socket, ref world) {
            together(world, () {
                world.sleep(1.seconds);
                const start = world.now;
                assert(!socket.close(WsCode.goingAway, "done").hasError);
                assert(world.now - start < 100.msecs, text(world.now - start));
                assert(!socket.close.hasError);
            }, () {
                if (readsBeside)
                    assert(next(socket) == "text one" && next(socket) == "closed" && next(socket) == "closed");
            });
            assert(socket.sendText("x").hasError && socket.closeCode == WsCode.goingAway);
        })(WebSocketOptions.init, link);

        converse!((ref peer, ref world) {
            peer.accept();
            world.sleep(100.seconds);
            assert(peer.hear == "close 1000 " && peer.isLeft);
        }, (ref socket, ref world) {
            together(world, () {
                world.sleep(1.seconds);
                const start = world.now;
                const said = socket.close;
                assert(said.error.kind == WsErrorKind.truncated && world.now - start == 1.seconds);
                assert(said.error.rule == "the other side did not answer the goodbye");
            }, () {
                if (readsBeside)
                    assert(next(socket) == "truncated");
            });
        })(WebSocketOptions.init, link);
    }
    // The caller's mistakes leave the conversation as it was.
    converse!((ref peer, ref world) {
        peer.accept();
        assert(peer.hear == "text on");
    }, (ref socket, ref world) {
        assert(socket.close(WsCode.none, "why").error.kind == WsErrorKind.invalidCall);
        assert(socket.close(cast(WsCode) 1005).error.kind == WsErrorKind.invalidCall);
        assert(socket.sendText("\xFF").error.kind == WsErrorKind.invalidCall);
        assert(!socket.sendText("on").hasError);
    });
}

/// WSC1, WSC3: a violation is told to the other side, which has a second to leave.
@("socket.failed")
@system unittest
{
    converse!((ref peer, ref world) {
        peer.accept(null, frame(3, "x"));
        assert(peer.hear.startsWith("close 1002"));
        world.sleep(200.msecs);
    }, (ref socket, ref world) {
        const start = world.now;
        const got = socket.receiveMessage(10);
        assert(got.error.kind == WsErrorKind.failed && got.error.code == WsCode.protocolError);
        assert(world.now - start == 200.msecs, text(world.now - start));
        assert(next(socket) == "failed" && world.now - start == 200.msecs);
    });
}

/// WSL1: announced, and not.
@("socket.receiveMessage.maximum")
@system unittest
{
    foreach (bytes; [frame(1, "12345"), frame(1, "12345")[0 .. 2], frame(1, "12", false) ~ frame(0, "345")[0 .. 2],
            frame(1, "1234", false) ~ frame(0, "5")])
        converse!((ref peer, ref world) {
            peer.accept(null, textFrame("1234") ~ bytes);
            assert(peer.hear == "close 1009 ");
        }, (ref socket, ref world) {
            assert(next(socket, 4) == "text 1234");
            const got = socket.receiveMessage(4);
            assert(got.error.kind == WsErrorKind.failed && got.error.code == WsCode.messageTooBig);
        });
}

/// WSA5, with the exact times.
@("socket.silence")
@system unittest
{
    converse!((ref peer, ref world) {
        peer.accept();
        assert(peer.hear == "ping " && world.now == 30.seconds);
        peer.say(frame(10, null));
        assert(peer.hear == "ping " && world.now == 60.seconds, text(world.now));
        foreach (_; 0 .. 5)
        {
            world.sleep(29.seconds);
            peer.say(frame(9, null));
            assert(peer.hear == "pong ");
        }
        const last = world.now;
        assert(peer.hear == "ping " && world.now - last == 30.seconds);
        assert(peer.hear == "end" && world.now - last == 60.seconds);
    }, (ref socket, ref world) {
        const got = socket.receiveMessage(10);
        assert(got.error.kind == WsErrorKind.truncated && got.error.rule == "the other side was silent for too long");
    });
    // A program that gives up every 10 s is not kept from noticing.
    converse!((ref peer, ref world) {
        peer.accept();
        assert(peer.hear == "ping " && world.now == 30.seconds);
        assert(peer.hear == "end" && world.now == 60.seconds);
    }, (ref socket, ref world) {
        string got = "cancelled";
        while (got == "cancelled")
            cast(void) withDeadline!((ref sc) { got = next(socket); })(*world.sched, 9.seconds);
        assert(got == "truncated" && world.now == 60.seconds);
    });
    converse!((ref peer, ref world) {
        peer.accept();
        world.sleep(100.hours);
        peer.say(textFrame("still here"));
    }, (ref socket, ref world) {
        assert(next(socket) == "text still here");
    })(WebSocketOptions(limits: WebSocketLimits(silence: Duration.max)));
}

/// WSF5: every ping has its answer, unless there is no room for one.
@("socket.pings")
@system unittest
{
    converse!((ref peer, ref world) {
        string pings;
        foreach (i; 0 .. 10)
            pings ~= frame(9, text(i));
        peer.accept(null, pings);
        foreach (i; 0 .. 10)
            assert(peer.hear == text("pong ", i));
        peer.say(bareClose);
    }, (ref socket, ref world) { assert(next(socket) == "closed"); });
    converse!((ref peer, ref world) {
        peer.accept();
        world.sleep(1.seconds); // there is no room now
        foreach (i; 0 .. 50)
            peer.say(frame(9, text(i + 100)));
        peer.say(textFrame("read on"));
        world.sleep(5.seconds);
        string heard, last;
        while (!(heard = peer.hear).startsWith("text"))
            last = heard;
        assert(last == "pong 149", last);
        peer.say(bareClose);
    }, (ref socket, ref world) {
        together(world, () {
            assert(next(socket) == "text read on" && world.now < 3.seconds);
            assert(next(socket) == "closed");
        }, () { assert(!socket.sendText("x".replicate(20_000)).hasError); });
    })(WebSocketOptions(limits: WebSocketLimits(WsLimits(frameBytes: 1000))), SimLink(capacity: 3000));
}

/// WSL3 is a number per minute.
@("socket.pingsPerMinute")
@system unittest
{
    converse!((ref peer, ref world) {
        peer.accept();
        foreach (_; 0 .. 3)
        {
            peer.say(frame(9, null).replicate(1000));
            world.sleep(60.seconds);
        }
        peer.say(frame(9, null).replicate(1001));
        string last;
        while ((last = peer.hear).startsWith("p"))
        {
        }
        assert(last == "close 1008 ", last);
    }, (ref socket, ref world) {
        assert(next(socket) == "failed");
    })(WebSocketOptions(limits: WebSocketLimits(silence: Duration.max)));
}

/// WSA3: whole messages in order, with pongs between their frames.
@("socket.twoSenders")
@system unittest
{
    foreach (segment; [1, 7, 17, 4000])
    {
        const size = segment < 10 ? 3_000 : 50_000;
        string[] heard;
        WebSocketOptions options;
        options.limits.engine.frameBytes = 1000;
        converse!((ref peer, ref world) {
            peer.accept();
            foreach (i; 0 .. 20)
            {
                peer.say(frame(9, text("p", i)) ~ textFrame(text("m", i)));
                world.sleep(3.msecs);
            }
            while (heard.filter!(h => h.startsWith("text")).array.length < 8)
                heard ~= peer.hear;
            peer.say(bareClose);
            while (peer.hear != "close 0 ")
            {
            }
        }, (ref socket, ref world) {
            void send(string who, string what)
            {
                foreach (i; 0 .. 4)
                    assert(!socket.sendText(text(who, i) ~ what.replicate(size)).hasError);
            }

            together(world, () {
                foreach (i; 0 .. 20)
                    assert(next(socket) == text("text m", i));
                assert(next(socket) == "closed");
            }, () => send("0", "a"), () => send("1", "b"));
        })(options, SimLink(latency: 1.msecs, segmentSize: segment, capacity: 5_000));
        auto texts = heard.filter!(h => h.startsWith("text")).array;
        foreach (who; ["0", "1"])
        {
            auto own = texts.filter!(t => t[5 .. 6] == who).array;
            assert(own.length == 4);
            foreach (i, t; own)
                assert(t == text("text ", who, i, (who == "1" ? "b" : "a").replicate(size)), t[0 .. 9]);
        }
        assert(heard.canFind!(h => h.startsWith("pong")), "no ping was answered while messages were sent");
    }
}

/// WSL6, and a goodbye that finds no room.
@("socket.noRoom")
@system unittest
{
    enum link = SimLink(capacity: 1000);
    converse!((ref peer, ref world) { peer.accept(); world.sleep(900.seconds); }, (ref socket, ref world) {
        together(world, () {
            const sent = socket.sendText("x".replicate(5000));
            assert(sent.error.kind == WsErrorKind.truncated && world.now == 30.seconds);
            assert(sent.error.rule == "the other side took nothing for too long");
        }, () {
            const got = socket.receiveMessage(10);
            assert(got.error.kind == WsErrorKind.truncated && world.now == 30.seconds, text(world.now));
        }, () {
            world.sleep(1.seconds);
            assert(socket.sendText("waits").error.kind == WsErrorKind.truncated && world.now == 30.seconds);
        });
    })(WebSocketOptions(limits: WebSocketLimits(silence: Duration.max)), link);
    converse!((ref peer, ref world) { peer.accept(); world.sleep(900.seconds); }, (ref socket, ref world) {
        together(world, () {
            world.sleep(1.seconds);
            assert(socket.close.error.kind == WsErrorKind.truncated && world.now == 2.seconds);
        }, () { assert(socket.sendText("x".replicate(5000)).hasError && world.now == 2.seconds); });
    })(WebSocketOptions.init, link);
}

/// WSA6: what a cancelled call leaves, wherever it was. The receiver misses nothing, and
/// the server never sees a part of a message and then something else.
@("socket.cancelledEverywhere")
@system unittest
{
    static uint run(uint at, out bool whole)
    {
        uint waits;
        bool finished;
        WebSocketOptions options;
        options.limits.engine.frameBytes = 300;
        converse!((ref peer, ref world) {
            peer.accept();
            bool cut;
            foreach (i; 0 .. 4)
            {
                if (!peer.say(frame(9, "p") ~ frame(1, text("a", i), false)))
                    break;
                world.sleep(3.msecs);
                if (!peer.say(frame(0, "b")))
                    break;
            }
            string heard;
            while ((heard = peer.hear) != "end" && !heard.startsWith("close"))
                assert(heard == "pong p" || heard == "text " ~ "y".replicate(1000), heard);
        }, (ref socket, ref world) {
            uint received;
            bool cancelled;
            void talk()
            {
                while (received < 4)
                {
                    const got = next(socket);
                    if (got == "cancelled")
                        return assert(cancelled);
                    if (got == "truncated")
                        return assert(cancelled, "only a cancelled send ends it");
                    assert(got == text("text a", received, "b"), got);
                    ++received;
                    const sent = socket.sendText("y".replicate(1000));
                    if (sent.hasError)
                        return assert(cancelled, text(sent.error));
                }
                finished = !cancelled;
            }

            const before = world.sched.waits;
            together!((ref mine) {
                world.sched.atWait(before + at, () { cancelled = true; mine.cancel(); });
                talk();
            })(*world.sched);
            waits = world.sched.waits - before;
            if (socket.isOpen)
            {
                talk();
                assert(received == 4 || !socket.isOpen);
            }
        })(options, SimLink(latency: 1.msecs, segmentSize: 100, capacity: 500));
        whole = finished;
        return waits;
    }

    bool whole;
    const waits = run(uint.max / 2, whole);
    assert(whole && waits > 15, text(waits));
    uint cut;
    foreach (at; 1 .. waits + 1)
    {
        cast(void) run(at, whole);
        cut += !whole;
    }
    assert(cut > waits / 2);
}

/// WSA6: dropped, and the connection is closed at once.
@("socket.dropped")
@system unittest
{
    converse!((ref peer, ref world) {
        peer.accept();
        const start = world.now;
        assert(peer.hear == "end" && world.now == start);
    }, (ref socket, ref world) { destroy(socket); });
}

/// HX14, WSP2: every refusal of memory is an error, and a conversation that has run once
/// runs again without asking for more.
@("socket.memory")
@system unittest
{
    import sparkles.base.memory_source : CountingSource;

    static CountingSource counted;
    counted = CountingSource.init;
    auto config = new ClientConfig;
    config.memory = counted.source;
    size_t needed;
    for (size_t from; ; ++from)
    {
        bool whole;
        counted.requests = 0;
        counted.refuseFrom = from;
        simulated((ref world) {
            auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
            together!((ref sc) {
                sc.spawnDaemon(() {
                    auto stream = listener.accept;
                    if (stream.hasError)
                        return;
                    auto peer = Peer!(typeof(stream.value))(move(stream.value));
                    if (!peer.listen)
                        return;
                    peer.accept();
                    string heard;
                    while (!(heard = peer.hear).startsWith("close") && heard != "end")
                        if (heard.startsWith("text"))
                            peer.say(frame(1, "a", false) ~ frame(9, null) ~ frame(0, "b") ~ textFrame("z".replicate(20_000)));
                });
                cast(void) withHttpClient!((ref client) {
                    auto socket = connectWebSocket(client, "ws://h.test/");
                    if (socket.hasError)
                        return assert(socket.error.kind == WsErrorKind.outOfMemory
                            || socket.error.cause.kind == HttpErrorKind.outOfMemory, text(from, " ", socket.error));
                    size_t warm;
                    foreach (i; 0 .. 3)
                    {
                        const sent = socket.value.sendText("go".replicate(20_000));
                        if (sent.hasError)
                            return assert(sent.error.kind == WsErrorKind.outOfMemory);
                        foreach (_; 0 .. 2)
                        {
                            auto got = socket.value.receiveMessage(1 << 20);
                            if (got.hasError)
                                return assert(got.error.code == WsCode.internalError, text(got.error));
                            assert(got.value.data.length == (_ ? 20_000 : 2));
                        }
                        if (i == 0)
                            warm = counted.requests;
                    }
                    assert(counted.requests == warm, "a second run asked for memory");
                    whole = true;
                })(*world.sched, world.row, *config);
            })(*world.sched);
        });
        assert(counted.blocks == 0);
        if (whole)
            break;
        ++needed;
    }
    assert(needed > 5);
}

// ── on the system's own network ─────────────────────────────────────────────

/// WSP2: with the system's network everything is `@safe nothrow @nogc`.
private void everyOperation(ref Sched exec) @safe nothrow @nogc
{
    cast(void) withHttpClient!((ref client) @safe nothrow @nogc {
        auto got = connectWebSocket(client, "wss://h.test/");
        if (got.hasError)
            return;
        cast(void) got.value.sendText("x");
        cast(void) got.value.sendBinary(null);
        auto event = got.value.receive;
        auto message = got.value.receiveMessage(100);
        if (message.hasValue)
            cast(void) message.value.text;
        cast(void) got.value.close(WsCode.normal, "done");
        cast(void) got.value.isOpen;
        cast(void) got.value.closeCode;
        cast(void) got.value.closeReason;
        cast(void) got.value.protocol;
        cast(void) got.value.isSecure;
    })(exec);
}

/// WSA1 to WSA4 with TLS and without: an echo that both sides end.
@("socket.loopback")
@system unittest
{
    import sparkles.test_runner.skip : skipTest;
    import sparkles.tls;
    import sparkles.tls.stream : acceptTls;
    import sparkles.tls.testing : TestAuthority;

    static void echo(S)(ref S stream)
    {
        auto peer = Peer!S(move(stream));
        if (!peer.listen)
            return;
        peer.accept();
        for (;;)
        {
            const heard = peer.hear;
            if (heard.startsWith("text "))
            {
                const body_ = heard[5 .. $];
                assert(peer.say(frame(1, body_[0 .. $ / 2], false) ~ frame(0, body_[$ / 2 .. $])));
            }
            else
            {
                if (heard.startsWith("close"))
                    peer.say(closeFrame(1000));
                return;
            }
        }
    }

    auto authority = new TestAuthority;
    TlsCredentials[1] identity = [authority.issue("DNS:localhost").credentials];
    auto server = TlsServerConfig.create(identity[], ["http/1.1"]).value;
    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
        skipTest("no event loop here");
    Throwable failure;
    auto r = sched.run(() {
        try
            foreach (isSecure; [false, true])
            {
                auto row = systemRow(sched);
                auto listener = move(row.cap!"net".listen(ipv4("127.0.0.1", 0)).value);
                const url = text(isSecure ? "wss" : "ws", "://localhost:", listener.localAddress.value.port, "/");
                together!((ref sc) {
                    sc.spawn(() {
                        auto stream = listener.accept;
                        assert(!stream.hasError);
                        if (!isSecure)
                            return echo(stream.value);
                        auto secure = acceptTls(sched, move(stream.value), server);
                        assert(!secure.hasError);
                        echo(secure.value);
                    });
                    auto done = withHttpClient!((ref client) {
                        auto socket = connectWebSocket(client, url);
                        assert(socket.hasValue, socket.hasError ? text(socket.error) : null);
                        assert(socket.value.isSecure == isSecure);
                        auto both = withScope!((ref sc) {
                            sc.spawn(() {
                                foreach (i; 0 .. 50)
                                    assert(!socket.value.sendText("w".replicate(i * 1000)).hasError);
                            });
                            foreach (i; 0 .. 50)
                                assert(next(socket.value) == "text " ~ "w".replicate(i * 1000));
                        })(sched);
                        assert(!both.hasError);
                        assert(!socket.value.close.hasError);
                    })(sched, row, ClientConfig(trust: authority.trust));
                    assert(!done.hasError);
                })(sched);
            }
        catch (Throwable t)
            failure = t;
    });
    if (failure !is null)
        throw failure;
    assert(!r.hasError);
}

// A scope for a test: what one of its fibers asserts in vain fails the test too.
private void together(alias fn, X)(ref X sched)
{
    auto outcome = withScope!fn(sched);
    if (outcome.hasError && outcome.error.defect !is null)
        throw outcome.error.defect;
}
