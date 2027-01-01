/// The client against the sentences of `docs/specs/http/client.md`.
module client_test;

version (unittest)  :

import core.lifetime : move;
import core.time : Duration, hours, MonoTime, msecs, seconds;
import std.conv : text;

import sparkles.event_horizon;
import sparkles.event_horizon.testing : advanceAndSettle, TestSched;
import sparkles.http;
import sparkles.http.body_source;
import sparkles.http.client;
import sparkles.http.stream;

private alias Sim = SimNet!(TestSched.Waker);
private alias SimRow = Ctx!(Sim, SimResolver!(TestSched.Waker), TestClock!(TestSched.Waker));

/// What a scenario has.
private struct World
{
    TestSched* sched;
    SimRow row;

    Sim net() => row.cap!"net";
    auto now() => row.cap!"clock".now;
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

/// One step of a scripted peer.
private struct Step
{
    enum Kind { expect, send, wait, end, reset, silence }

    Kind kind;
    string bytes;
    Duration time;
}

private Step expect(string bytes) => Step(Step.Kind.expect, bytes);
private Step send(string bytes) => Step(Step.Kind.send, bytes);
private Step wait(Duration time) => Step(Step.Kind.wait, null, time);
private enum Step end = Step(Step.Kind.end);
private enum Step reset = Step(Step.Kind.reset);
/// Neither reads nor sends until the client is gone.
private enum Step silence = Step(Step.Kind.silence);

/// Plays `steps` on a stream. The bytes are compared as they arrive.
private void play(S)(ref S stream, ref World world, const Step[] steps)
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
private void against(alias fn)(const Step[] steps, SimLink link = SimLink.init, ClientConfig* config = null)
{
    simulated((ref world) {
        auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
        cast(void) withScope!((ref sc) {
            sc.spawnDaemon(() {
                auto stream = move(listener.accept.value);
                play(stream, world, steps);
            });
            auto outcome = withHttpClient!((ref client) { fn(client, world); })(*world.sched, world.row, config ? *config : ClientConfig.init);
            assert(!outcome.hasError, outcome.hasError ? outcome.error.rule : null);
        })(*world.sched);
    }, link);
}

private enum string getHead = "GET /x?q HTTP/1.1\r\nHost: h.test\r\nUser-Agent: sparkles-http\r\nConnection: close\r\n\r\n";

/// The body of a response up to its end.
private string bodyOf(R)(ref R response)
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

/// HC6, HC8: a response in every framing, with the wire cut in every way.
@("client.get")
@system unittest
{
    static immutable string[] answers = [
        "HTTP/1.1 200 OK\r\nX-A: 1\r\nContent-Length: 11\r\n\r\nhello world",
        "HTTP/1.1 404 No\r\nX-A: 1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\nT: 2\r\n\r\n",
        "HTTP/1.1 103 Early\r\nLink: x\r\n\r\nHTTP/1.0 500 No\r\nX-A: 1\r\n\r\nhello world",
    ];
    foreach (i, answer; answers)
        foreach (segment; [1, 2, 7, 1000])
            against!((ref client, ref world) {
                auto got = client.get("http://h.test/x?q");
                assert(!got.hasError, text(got.error.kind, got.error.rule));
                assert(got.value.status == [200, 404, 500][i] && got.value.fields.get("x-a").value == "1");
                assert(got.value.requestBody == RequestBody.sent);
                assert(bodyOf(got.value) == "hello world");
                assert(got.value.read.value.length == 0, "the end stays the end");
                assert(got.value.trailers.get("T").isSingle == (i == 1));
                assert(got.value.fields.get("x-a").value == "1", "the head stays");
            })([expect(getHead), send(answer), end], SimLink(segmentSize: segment, latency: 1.msecs));
}

/// A source of `pieces` pieces that come after `pause` each, or that fails.
private struct SlowBody
{
    World* world;
    Duration pause;
    string[] pieces;
    bool fails;
    BodySize size = BodySize.unknown;
    size_t released_;
    uint asked;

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

private Request post(string url = "http://h.test/") => Request(url, "POST");

private string postHead(string framing, string more = null)
    => "POST / HTTP/1.1\r\nHost: h.test\r\nUser-Agent: sparkles-http\r\n" ~ framing ~ "\r\n" ~ more
        ~ "Connection: close\r\n\r\n";

private enum string okay = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

/// HC3, HC10: bodies of a known and of an unknown length, and where they end.
@("client.send.bodies")
@system unittest
{
    foreach (segment; [1, 5, 1000])
    {
        const link = SimLink(segmentSize: segment);
        against!((ref client, ref world) {
            auto source = BytesBody("hello");
            auto got = client.send(post, source);
            assert(!got.hasError && bodyOf(got.value) == "ok" && got.value.requestBody == RequestBody.sent);
        })([expect(postHead("Content-Length: 5") ~ "hello"), send(okay)], link);
        against!((ref client, ref world) {
            auto source = SlowBody(&world, 1.seconds, ["hel", "lo"]);
            auto got = client.send(post, source);
            assert(!got.hasError && bodyOf(got.value) == "ok" && !got.value.finishRequest.hasError);
            assert(source.released_ == 5 && source.asked == 3 && world.now - MonoTime.zero == 3.seconds);
        })([expect(postHead("Transfer-Encoding: chunked") ~ "3\r\nhel\r\n2\r\nlo\r\n0\r\n\r\n"), send(okay)], link);
        // The head does not wait for a slow source.
        against!((ref client, ref world) {
            auto source = SlowBody(&world, 1.hours, ["x"], false, BodySize.of(1));
            auto got = client.send(post, source);
            assert(!got.hasError && world.now - MonoTime.zero == 1.seconds);
            assert(got.value.requestBody == RequestBody.stopped, "H1C5");
            assert(got.value.finishRequest.error.kind == HttpErrorKind.reset);
        })([expect(postHead("Content-Length: 1")), wait(1.seconds), send("HTTP/1.1 413 No\r\n\r\n")], link);
    }
    // An empty body is announced as such.
    against!((ref client, ref world) {
        auto source = BytesBody("");
        assert(client.send(post, source).value.status == 200);
    })([expect(postHead("Content-Length: 0")), send(okay)]);
}

/// The head and the first piece leave in one call (H1S4): one segment.
@("client.send.oneSegment")
@system unittest
{
    simulated((ref world) {
        auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
        cast(void) withScope!((ref sc) {
            sc.spawnDaemon(() {
                auto stream = move(listener.accept.value);
                ubyte[1000] room;
                assert(cast(string) room[0 .. stream.recvInto(room[]).value]
                    == postHead("Content-Length: 5") ~ "hello");
                cast(void) stream.sendAll(cast(const(ubyte)[]) okay);
            });
            cast(void) withHttpClient!((ref client) {
                auto source = BytesBody("hello");
                assert(client.send(post, source).value.status == 200);
            })(*world.sched, world.row);
        })(*world.sched);
    });
}

/// HC3: a response that comes while the body is sent, both larger than the link.
@("client.send.bothWays")
@system unittest
{
    enum size_t large = 300_000;
    static immutable char[large] payload = 'u', answer = 'd';
    simulated((ref world) {
        auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
        size_t received;
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                auto stream = move(listener.accept.value);
                ubyte[1000] room;
                const head = postHead(text("Content-Length: ", large)).length;
                received = stream.recvInto(room[0 .. head]).value - head;
                cast(void) stream.sendAll(cast(const(ubyte)[]) text("HTTP/1.1 200 OK\r\nContent-Length: ", large,
                    "\r\n\r\n"));
                // It reads only after its own answer has gone.
                cast(void) stream.sendAll(cast(const(ubyte)[]) answer[]);
                while (received < large)
                {
                    auto n = stream.recvInto(room[]);
                    if (n.hasError)
                        return;
                    received += n.value;
                }
            });
            cast(void) withHttpClient!((ref client) {
                auto source = BytesBody(payload[]);
                auto got = client.send(post, source);
                assert(!got.hasError, text(got.error.kind, " ", got.error.phase, " ", got.error.rule, got.error.io.context));
                assert(got.value.status == 200 && got.value.requestBody == RequestBody.unfinished);
                assert(bodyOf(got.value) == answer[]);
                assert(!got.value.finishRequest.hasError && got.value.requestBody == RequestBody.sent);
            })(*world.sched, world.row);
        })(*world.sched);
        assert(received == large);
    }, SimLink(capacity: 5000, segmentSize: 1400));
}

/// HC3: dropping the response ends a source that waits, and the exchange.
@("client.send.dropped")
@system unittest
{
    against!((ref client, ref world) {
        auto source = SlowBody(&world, 2.seconds, ["a", "b", "c"]);
        {
            auto got = client.send(post, source);
            assert(got.value.requestBody == RequestBody.unfinished);
        }
        assert(source.asked == 2 && world.now - MonoTime.zero == 2.seconds, "asked no more");
    })([expect(postHead("Transfer-Encoding: chunked") ~ "1\r\na\r\n"), send(okay)]);
}

/// HX18: what a source can do wrong fails the exchange at once.
@("client.send.badSource")
@system unittest
{
    void bad(SlowBody source, string rule)
    {
        against!((ref client, ref world) {
            source.world = &world;
            auto got = client.send(post, source);
            assert(got.hasError && got.error.kind == HttpErrorKind.body_ && got.error.rule == rule, got.error.rule);
            assert(got.error.processed == Processed.unknown && world.now - MonoTime.zero == source.asked * 1.seconds);
        })([expect(postHead(source.size == BodySize.unknown ? "Transfer-Encoding: chunked" : "Content-Length: 3")),
            silence]);
    }

    bad(SlowBody(null, 1.seconds, null, true), "the source of the body failed");
    bad(SlowBody(null, 1.seconds, ["ab"], false, BodySize.of(3)), "the body is shorter than announced");
    bad(SlowBody(null, 1.seconds, ["abcd"], false, BodySize.of(3)), "the body is longer than announced");
}

/// H1C6: a server that says yes, one that says no, and one that is silent.
@("client.send.expectContinue")
@system unittest
{
    const head = postHead("Content-Length: 5", "Expect: 100-continue\r\n");
    auto request = post;
    request.expectsContinue = true;
    against!((ref client, ref world) {
        auto source = BytesBody("hello");
        assert(client.send(request, source).value.status == 200 && world.now - MonoTime.zero == 400.msecs);
    })([expect(head), wait(400.msecs), send("HTTP/1.1 100 Continue\r\n\r\n"), expect("hello"), send(okay)]);
    against!((ref client, ref world) {
        auto source = BytesBody("hello");
        auto got = client.send(request, source);
        assert(got.value.status == 417 && got.value.requestBody == RequestBody.stopped);
    })([expect(head), send("HTTP/1.1 417 No\r\nContent-Length: 0\r\n\r\n")]);
    against!((ref client, ref world) {
        auto source = BytesBody("hello");
        assert(client.send(request, source).value.status == 200 && world.now - MonoTime.zero == 1.seconds);
    })([expect(head ~ "hello"), send(okay)]);
}

/// HC4: the program writes, and its pauses cost nothing.
@("client.open")
@system unittest
{
    against!((ref client, ref world) {
        auto made = client.open(post, BodySize.unknown);
        auto exchange = &made.value();
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                assert(!exchange.write(cast(const(ubyte)[]) "one").hasError);
                cast(void) world.row.cap!"clock".sleep(1.hours);
                assert(!exchange.write(cast(const(ubyte)[]) "two").hasError);
                assert(!exchange.finish.hasError);
            });
            assert(!exchange.receive.hasError);
        })(*world.sched);
        assert(exchange.response.status == 200 && bodyOf(exchange.response) == "ok");
        assert(world.now - MonoTime.zero == 1.hours);
    })([expect(postHead("Transfer-Encoding: chunked") ~ "3\r\none\r\n3\r\ntwo\r\n0\r\n\r\n"), send(okay)]);
}

/// HC8: every way in which a body ends early, and what the error says.
@("client.read.truncated")
@system unittest
{
    static immutable string[2] framings = ["Content-Length: 10\r\n\r\nabc", "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n"];
    foreach (framing; framings)
        foreach (how; [end, reset])
            against!((ref client, ref world) {
                auto got = client.get("http://h.test/x?q");
                assert(got.value.read.value == "abc");
                foreach (_; 0 .. 3)
                {
                    const error = got.value.read.error;
                    assert(error.kind == (how == end ? HttpErrorKind.truncated : HttpErrorKind.reset));
                    assert(error.processed == Processed.yes && error.phase == HttpPhase.receiveBody);
                    assert((error.io.kind == ErrorKind.connectionReset) == (how == reset));
                }
            })([expect(getHead), send("HTTP/1.1 200 OK\r\n" ~ framing), how]);
    // A body that ends with the connection is complete only after an orderly end.
    foreach (how; [end, reset])
        against!((ref client, ref world) {
            auto got = client.get("http://h.test/x?q");
            assert(got.value.read.value == "abc" && got.value.read.hasError == (how == reset));
        })([expect(getHead), send("HTTP/1.1 200 OK\r\n\r\nabc"), how]);
}

/// HC9: a maximum that the announced length exceeds, and one that the bytes do.
@("client.readAll")
@system unittest
{
    import std.array : appender;

    foreach (chunked; [false, true])
        foreach (maximum; [4, 5, 6])
            against!((ref client, ref world) {
                auto got = client.get("http://h.test/x?q");
                auto all = appender!(ubyte[]);
                auto done = got.value.readAll(all, maximum);
                assert(done.hasError == (maximum == 4));
                assert(all[] == (maximum >= 5 ? "hello" : chunked ? "hell" : ""));
                if (done.hasError)
                    assert(done.error.kind == HttpErrorKind.limit && done.error.limit == HttpLimit.decodedBody);
            })([expect(getHead), send("HTTP/1.1 200 OK\r\n" ~ (chunked
                ? "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n" : "Content-Length: 5\r\n\r\nhello"))]);
}

/// HC11: while the program does not read, no more than the buffer is taken.
@("client.read.backpressure")
@system unittest
{
    enum size_t large = 1_000_000;
    simulated((ref world) {
        auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
        size_t sent;
        cast(void) withScope!((ref sc) {
            sc.spawnDaemon(() {
                auto stream = move(listener.accept.value);
                ubyte[1000] room;
                cast(void) stream.recvInto(room[]);
                cast(void) stream.sendAll(cast(const(ubyte)[]) text("HTTP/1.1 200 OK\r\nContent-Length: ", large,
                    "\r\n\r\n"));
                while (sent < large)
                    sent += stream.sendAll(room[]).accepted;
            });
            cast(void) withHttpClient!((ref client) {
                auto got = client.get("http://h.test/");
                cast(void) world.row.cap!"clock".sleep(1.hours);
                assert(sent <= 10_000 + 32 * 1024);
                size_t all;
                for (;;)
                {
                    auto piece = got.value.read;
                    assert(!piece.hasError, "the pause counted");
                    if (piece.value.length == 0)
                        break;
                    all += piece.value.length;
                }
                assert(all == large);
            })(*world.sched, world.row);
        })(*world.sched);
    }, SimLink(capacity: 10_000));
}

/// HC20: a peer that is silent in each phase, and when that is noticed.
@("client.times")
@system unittest
{
    static void check(E)(in E error, ref World world, HttpPhase phase, Duration after, HttpLimit limit, Processed processed)
    {
        assert(error.kind == HttpErrorKind.timeout && error.phase == phase, text(error.kind, " ", error.phase));
        assert(error.limit == limit && error.processed == processed, text(error.limit, " ", error.processed, " ", error.rule));
        assert(world.now - MonoTime.zero == after, text(world.now - MonoTime.zero));
    }

    // Names and connections.
    simulated((ref world) {
        world.row.cap!"resolver".answer("slow.test", AddressFamily.ipv4, null, SimResolver!(TestSched.Waker).never);
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.never));
        cast(void) withHttpClient!((ref client) {
            check(client.get("http://slow.test/").error, world, HttpPhase.connect, 10.seconds, HttpLimit.none, Processed.no);
            check(client.get("http://h.test/").error, world, HttpPhase.connect, 20.seconds, HttpLimit.none, Processed.no);
            Request request = {url: "http://h.test/", times: RequestTimes(connect: 3.seconds)};
            check(client.send(request).error, world, HttpPhase.connect, 23.seconds, HttpLimit.none, Processed.no);
            request.times = RequestTimes(total: 2.seconds);
            check(client.send(request).error, world, HttpPhase.connect, 25.seconds, HttpLimit.none, Processed.no);
        })(*world.sched, world.row);
    });
    // The head; interim responses do not help.
    against!((ref client, ref world) {
        check(client.get("http://h.test/x?q").error, world, HttpPhase.receiveHead, 30.seconds, HttpLimit.headTime,
            Processed.unknown);
    })([expect(getHead), silence]);
    enum early = "HTTP/1.1 103 Early\r\n\r\n";
    against!((ref client, ref world) {
        check(client.get("http://h.test/x?q").error, world, HttpPhase.receiveHead, 30.seconds, HttpLimit.headTime,
            Processed.unknown);
    })([expect(getHead), send(early), wait(10.seconds), send(early), wait(10.seconds), send(early), silence]);
    // The body: each byte of progress counts, and the whole only if asked.
    const Step[] slowly = [expect(getHead), send("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\na"), wait(25.seconds), send("b"),
        wait(25.seconds), send("c"), silence];
    against!((ref client, ref world) {
        auto got = client.get("http://h.test/x?q");
        foreach (c; "abc")
            assert(got.value.read.value == [c]);
        check(got.value.read.error, world, HttpPhase.receiveBody, 80.seconds, HttpLimit.bodyIdleTime, Processed.yes);
    })(slowly);
    against!((ref client, ref world) {
        Request request = {url: "http://h.test/x?q", times: RequestTimes(total: 40.seconds)};
        auto got = client.send(request);
        foreach (c; "ab")
            assert(got.value.read.value == [c]);
        check(got.value.read.error, world, HttpPhase.receiveBody, 40.seconds, HttpLimit.none, Processed.yes);
    })(slowly);
    // A request that the peer stops reading.
    static immutable char[100_000] payload = 'u';
    against!((ref client, ref world) {
        auto source = BytesBody(payload[]);
        check(client.send(post, source).error, world, HttpPhase.receiveHead, 30.seconds, HttpLimit.bodyIdleTime,
            Processed.unknown);
    })([silence], SimLink(capacity: 1000));
    against!((ref client, ref world) {
        auto made = client.open(post, BodySize.unknown);
        check(made.value.write(cast(const(ubyte)[]) payload[]).error, world, HttpPhase.sendBody, 30.seconds,
            HttpLimit.bodyIdleTime, Processed.unknown);
    })([silence], SimLink(capacity: 1000));
}

/// HX19, and errors of the caller, which are found before anything happens.
@("client.errors")
@system unittest
{
    against!((ref client, ref world) {
        foreach (url; ["ftp://h.test/", "http://", "http://u:p@h.test/", "nonsense"])
            assert(client.get(url).error.kind == HttpErrorKind.invalidRequest);
        Request request = {url: "http://h.test/", method: "BAD METHOD"};
        assert(client.send(request).error.kind == HttpErrorKind.invalidRequest);
        Fields fields;
        foreach (_; 0 .. 300)
            cast(void) fields.add("X", "y");
        request = Request("http://h.test/", fields: &fields);
        const error = client.send(request).error;
        assert(error.kind == HttpErrorKind.limit && error.limit == HttpLimit.headFields && error.processed == Processed.no);
        assert(world.net.attempts.length == 0 && world.row.cap!"resolver".lookups == 0);

        assert(client.get("http://h.test:81/").error.kind == HttpErrorKind.connect);
        assert(client.get("http://h.test:81/").error.io.kind == ErrorKind.connectionRefused);
        assert(client.get("http://unknown.test/").error.kind == HttpErrorKind.resolve);
    })([]);
    foreach (how; [end, reset])
        against!((ref client, ref world) {
            const error = client.get("http://h.test/x?q").error;
            assert(error.kind == (how == end ? HttpErrorKind.truncated : HttpErrorKind.reset));
            assert(error.processed == Processed.unknown && error.phase == HttpPhase.receiveHead);
        })([expect(getHead), how]);
    against!((ref client, ref world) {
        const error = client.get("http://h.test/x?q").error;
        assert(error.kind == HttpErrorKind.protocol && error.rule.length);
    })([expect(getHead), send("SSH-2.0-x\r\n\r\n")]);

    simulated((ref world) {
        auto config = ClientConfig(ClientLimits(waiting: 0));
        auto refused = withHttpClient!((ref client) { assert(0); })(*world.sched, world.row, config);
        assert(refused.error.kind == HttpErrorKind.invalidRequest && refused.error.limit == HttpLimit.waiting);
        assert(withHttpClient!((ref client) => 7)(*world.sched, world.row).value == 7);
    });
}

/// HC7: the field is the configuration's, the program's, or not there.
@("client.userAgent")
@system unittest
{
    auto config = new ClientConfig;
    config.userAgent = "mine";
    enum first = "GET / HTTP/1.1\r\nHost: h.test\r\n";
    against!((ref client, ref world) { assert(!client.get("http://h.test/").hasError); })(
        [expect(first ~ "User-Agent: mine\r\nConnection: close\r\n\r\n"), send(okay)], SimLink.init, config);
    config.userAgent = null;
    against!((ref client, ref world) { assert(!client.get("http://h.test/").hasError); })(
        [expect(first ~ "Connection: close\r\n\r\n"), send(okay)], SimLink.init, config);
    against!((ref client, ref world) {
        Fields fields;
        cast(void) fields.add("user-agent", "own");
        assert(!client.send(Request("http://h.test/", fields: &fields)).hasError);
    })([expect(first ~ "user-agent: own\r\nConnection: close\r\n\r\n"), send(okay)]);
}

/// HC32: the filter sees each address, and nothing connects to one that it refuses.
@("client.filter")
@system unittest
{
    simulated((ref world) {
        world.row.cap!"resolver".answer("mixed.test", AddressFamily.ipv4,
            [ipv4("127.0.0.1", 0), ipv4("93.184.216.34", 0), ipv4("169.254.169.254", 0)]);
        world.row.cap!"resolver".answer("mixed.test", AddressFamily.ipv6, [ipv6("::ffff:10.0.0.1", 0)]);
        cast(void) withHttpClient!((ref client) {
            foreach (url; ["http://h.test/", "http://127.0.0.1/", "http://[::1]/", "http://localhost/",
                "http://[::ffff:169.254.169.254]/"])
            {
                const error = client.get(url).error;
                assert(error.kind == HttpErrorKind.connect && error.io.kind == ErrorKind.addressRefused, url);
            }
            assert(world.net.attempts.length == 0);
            assert(client.get("http://mixed.test/").error.io.kind == ErrorKind.connectionRefused);
            assert(world.net.attempts.length == 1 && world.net.attempts[0].to == ipv4("93.184.216.34", 80));
        })(*world.sched, world.row, ClientConfig.init, PublicAddressesOnly.init);
    });
}

/// HC39: the connection is the caller's, with the bytes that came behind the head.
@("client.upgrade")
@system unittest
{
    enum offer = "GET /x?q HTTP/1.1\r\nHost: h.test\r\nX-K: v\r\nUser-Agent: sparkles-http\r\n"
        ~ "Connection: Upgrade\r\nUpgrade: echo\r\n\r\n";
    enum accepted = "HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: echo\r\nX-A: 1\r\n\r\n";
    Fields fields;
    cast(void) fields.add("X-K", "v");
    const request = Request("http://h.test/x?q", fields: &fields);
    foreach (segment; [1, 3, 1000])
        against!((ref client, ref world) {
            auto got = client.upgrade(request, "echo");
            assert(got.value.isAccepted && got.value.response.fields.get("X-A").value == "1");
            auto connection = got.value.takeConnection;
            static assert(isByteStream!(typeof(connection)));
            destroy(got); // the connection lives on
            string heard;
            while (heard.length < 5)
            {
                ubyte[2] room;
                heard ~= cast(const(char)[]) room[0 .. connection.recvInto(room[]).value];
            }
            assert(heard == "early");
            assert(!connection.sendAll(cast(const(ubyte)[]) "hi").hasError);
            cast(void) world.row.cap!"clock".sleep(2.hours);
            ubyte[9] room;
            size_t n;
            while (const more = connection.recvInto(room[n .. $]).value)
                n += more;
            assert(room[0 .. n] == "there", "no limit applies");
            connection.close();
        })([expect(offer), send(accepted ~ "early"), expect("hi"), wait(1.hours), send("there"), end],
            SimLink(segmentSize: segment));
    against!((ref client, ref world) {
        auto got = client.upgrade(request, "echo");
        assert(!got.value.isAccepted && got.value.response.status == 426 && bodyOf(got.value.response) == "no");
    })([expect(offer), send("HTTP/1.1 426 No\r\nContent-Length: 2\r\n\r\nno")]);
    against!((ref client, ref world) {
        assert(client.upgrade(request, "echo").error.kind == HttpErrorKind.protocol);
    })([expect(offer), send("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: other\r\n\r\n")]);
}

/// HC40: the path is the way, and the URL is everything else.
@("client.unixSocket")
@system unittest
{
    void serve(scope void delegate(ref World) scenario)
    {
        simulated((ref world) {
            auto listener = move(world.net.listen(unixSocket("/run/a.sock").value).value);
            cast(void) withScope!((ref sc) {
                sc.spawnDaemon(() {
                    for (;;)
                    {
                        auto stream = listener.accept;
                        if (stream.hasError)
                            return;
                        play(stream.value, world, [expect(getHead), send(okay)]);
                    }
                });
                scenario(world);
            })(*world.sched);
            assert(world.row.cap!"resolver".lookups == 0);
            foreach (attempt; world.net.attempts)
                assert(attempt.to.family == AddressFamily.unix);
        });
    }

    serve((ref world) {
        const UnixRoute[] routes = [UnixRoute("http://h.test", "/run/a.sock")];
        auto config = ClientConfig(unixRoutes: routes);
        cast(void) withHttpClient!((ref client) {
            // The filter would refuse every address.
            assert(client.get("http://h.test/x?q").value.status == 200);
        })(*world.sched, world.row, config, NoAddress.init);
    });
    serve((ref world) {
        cast(void) withHttpClient!((ref client) {
            Request request = {url: "http://h.test/x?q", unixSocket: "/run/a.sock"};
            assert(client.send(request).value.status == 200);
            request.unixSocket = "/run/missing";
            const missing = client.send(request).error;
            assert(missing.kind == HttpErrorKind.connect && missing.io.kind == ErrorKind.notFound);
            static immutable char[300] long_ = 'x';
            request.unixSocket = long_[];
            assert(client.send(request).error.kind == HttpErrorKind.invalidRequest);
        })(*world.sched, world.row);
    });
}

private struct NoAddress
{
    bool opCall(in SockAddr) const @safe pure nothrow @nogc => false;
}

/// HC21: a conversation cancelled at each of its waits. It ends at once with
/// `cancelled` or with its whole result, and nothing is left, which `simulated`
/// checks.
@("client.cancelledEverywhere")
@system unittest
{
    static uint run(uint at, out bool whole)
    {
        uint waits;
        bool finished;
        simulated((ref world) {
            auto listener = move(world.net.listen(ipv4("10.0.0.1", 80)).value);
            cast(void) withScope!((ref sc) {
                sc.spawnDaemon(() {
                    auto stream = listener.accept;
                    ubyte[100] room;
                    if (stream.hasError || stream.value.recvInto(room[]).hasError)
                        return;
                    cast(void) stream.value.sendAll(cast(const(ubyte)[])
                        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\none\r\n");
                    for (;;)
                    {
                        auto n = stream.value.recvInto(room[]);
                        if (n.hasError || n.value == 0)
                            return;
                        cast(void) stream.value.sendAll(cast(const(ubyte)[]) "1\r\nx\r\n");
                        if (room[0 .. n.value] == "0\r\n\r\n")
                            cast(void) stream.value.sendAll(cast(const(ubyte)[]) "0\r\n\r\n");
                    }
                });
                cast(void) withScope!((ref mine) {
                    bool cancelled;
                    world.sched.atWait(world.sched.waits + at, () { cancelled = true; mine.cancel(); });
                    const before = world.sched.waits;
                    cast(void) withHttpClient!((ref client) {
                        auto source = SlowBody(&world, 1.seconds, ["aa", "bb", "cc"]);
                        auto got = client.send(post, source);
                        if (got.hasError)
                        {
                            assert(cancelled && got.error.kind == HttpErrorKind.cancelled, got.error.rule);
                            return;
                        }
                        for (;;)
                        {
                            auto piece = got.value.read;
                            if (piece.hasError)
                            {
                                assert(cancelled && piece.error.kind == HttpErrorKind.cancelled);
                                return;
                            }
                            if (piece.value.length == 0)
                                break;
                        }
                        finished = true;
                    })(*world.sched, world.row);
                    waits = world.sched.waits - before;
                })(*world.sched);
            })(*world.sched);
        }, SimLink(latency: 10.msecs));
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

/// HX14: without memory an exchange fails, wherever that happens, and gives back
/// what it had.
@("client.noMemory")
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
            cast(void) withScope!((ref sc) {
                sc.spawnDaemon(() {
                    auto stream = listener.accept;
                    ubyte[1000] room;
                    if (!stream.hasError && !stream.value.recvInto(room[]).hasError)
                        cast(void) stream.value.sendAll(cast(const(ubyte)[]) okay);
                });
                cast(void) withHttpClient!((ref client) {
                    auto source = SlowBody(&world, 1.msecs, ["x"]);
                    auto got = client.send(post, source);
                    if (got.hasError)
                        return assert(got.error.kind == HttpErrorKind.outOfMemory, text(from, got.error.kind));
                    whole = bodyOf(got.value) == "ok";
                })(*world.sched, world.row, *config);
            })(*world.sched);
        });
        assert(counted.blocks == 0);
        if (whole)
            break;
        ++needed;
    }
    assert(needed > 3);
}

// ── on the system's own network ─────────────────────────────────────────────

private alias Row = typeof(systemRow(*cast(Sched*) null));

/// HX3: with the system's network everything is `@safe nothrow @nogc`, and a body of
/// the caller's own is what its code is.
private void everyOperation(ref Sched exec, ref Row row, ClientConfig config) @safe nothrow @nogc
{
    cast(void) withHttpClient!((ref client) @safe nothrow @nogc {
        Request request = {url: "http://h.test/", method: "POST"};
        auto got = client.get("https://h.test/");
        if (got.hasValue)
        {
            auto piece = got.value.read;
            cast(void) got.value.status;
            cast(void) got.value.fields.get("X").value;
            cast(void) got.value.trailers.length;
            cast(void) got.value.requestBody;
            cast(void) got.value.finishRequest;
        }
        borrowed(client);
        auto source = BytesBody("x");
        auto sent = client.send(request, source);
        auto open = client.open(request, BodySize.unknown);
        if (open.hasValue)
        {
            cast(void) open.value.write(null);
            cast(void) open.value.finish;
            cast(void) open.value.receive;
            cast(void) open.value.response.status;
        }
        auto upgraded = client.upgrade(Request("http://h.test/"), "echo");
        if (upgraded.hasValue && upgraded.value.isAccepted)
        {
            auto connection = upgraded.value.takeConnection;
            ubyte[4] memory;
            cast(void) connection.recvInto(memory[]);
            cast(void) connection.sendAll(memory[]);
            cast(void) connection.shutdownSend;
            connection.close();
        }
    })(exec, row, config, PublicAddressesOnly.init);
}

/// HC3: a response cannot leave the function that has its source.
private void borrowed(Client)(ref Client client) @safe
{
    static assert(!__traits(compiles, () @safe {
        auto source = BytesBody("x");
        return client.send(Request("http://h.test/"), source);
    }));
    static assert(__traits(compiles, () @safe {
        auto source = BytesBody("x");
        return client.send(Request("http://h.test/"), source).hasError;
    }));
}

private void onLoop(scope void delegate(ref Sched, ref Row) scenario) @system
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

/// Answers each request on `stream` with its target, its host and its body.
private void echo(S)(ref S stream)
{
    Http1Server engine;
    ubyte[] input;
    string head;
    ubyte[] content;
    Fields none;
    for (;;)
    {
        const got = engine.receive(input);
        content ~= got.data;
        input = input[got.consumed .. $];
        if (got.event == Http1Event.head)
            head = text(engine.method, " ", engine.target, " ", engine.fields.get("Host").value, "\n");
        else if (got.event == Http1Event.end)
        {
            content = cast(ubyte[]) head ~ content;
            assert(!engine.respond(200, BodySize.of(content.length), none).hasError);
            while (engine.takesData && content.length)
            {
                const n = content.length < 50_000 ? content.length : 50_000;
                assert(!engine.sendData(content[0 .. n]).hasError);
                const(ubyte)[][3] slices;
                size_t count;
                foreach (slice; engine.pending[])
                    slices[count++] = slice;
                if (stream.sendAll(slices[0 .. count]).hasError)
                    return;
                engine.sent(engine.pending.bytes);
                content = content[n .. $];
            }
            cast(void) engine.finish;
            return;
        }
        else if (got.event == Http1Event.needInput)
        {
            ubyte[8192] room;
            auto n = stream.recvInto(room[]);
            if (n.hasError || n.value == 0)
                return;
            input ~= room[0 .. n.value];
        }
        else if (got.event != Http1Event.data && got.event != Http1Event.interim)
            return;
    }
}

/// HC3 with TLS and without, over each way to a server that the system has.
@("client.loopback")
@system unittest
{
    import std.file : exists, remove, tempDir;
    import std.path : buildPath;
    import std.process : thisProcessID;

    import sparkles.tls;
    import sparkles.tls.stream : acceptTls;
    import sparkles.tls.testing : TestAuthority;

    auto authority = new TestAuthority;
    TlsCredentials[1] identity = [authority.issue("DNS:localhost,IP:127.0.0.1").credentials];
    auto server = TlsServerConfig.create(identity[], ["http/1.1"]).value;
    static immutable char[3_000_000] large = 'z';
    const path = tempDir.buildPath(text("sparkles-http-", thisProcessID, ".sock"));

    foreach (isUnix; [false, true])
        foreach (isSecure; [false, true])
            onLoop((ref sched, ref row) {
                if (isUnix && path.exists)
                    path.remove;
                auto listening = row.cap!"net".listen(isUnix ? unixSocket(path).value : ipv4("127.0.0.1", 0));
                if (isUnix && listening.hasError)
                    return; // a system without them
                auto listener = move(listening.value);
                const port = isUnix ? 80 : listener.localAddress.value.port;
                cast(void) withScope!((ref sc) {
                    sc.spawnDaemon(() {
                        for (;;)
                        {
                            auto stream = listener.accept;
                            if (stream.hasError)
                                return;
                            if (!isSecure)
                            {
                                echo(stream.value);
                                continue;
                            }
                            auto secured = acceptTls(sched, move(stream.value), server);
                            if (secured.hasError)
                                continue;
                            echo(secured.value);
                            secured.value.close();
                        }
                    });
                    auto config = ClientConfig(trust: authority.trust);
                    auto done = withHttpClient!((ref client) {
                        foreach (host; isUnix ? ["localhost"] : ["localhost", "127.0.0.1"])
                        {
                            const url = text(isSecure ? "https" : "http", "://", host, ":", port, "/a?b");
                            const isDefault = isUnix && !isSecure;
                            const name = isDefault ? host : text(host, ":", port);
                            Request request = {url: url, unixSocket: isUnix ? path : null};
                            auto got = client.send(request);
                            assert(!got.hasError, text(got.error.kind, got.error.rule, got.error.io.context, got.error.tls.text));
                            assert(bodyOf(got.value) == text("GET /a?b ", name, "\n"));
                            request.method = "PUT";
                            auto source = BytesBody(large[]);
                            auto put = client.send(request, source);
                            assert(!put.hasError, text(put.error.kind, put.error.rule, put.error.io.context));
                            assert(bodyOf(put.value) == text("PUT /a?b ", name, "\n", large[]));
                        }
                        if (isSecure && !isUnix)
                        {
                            // HX18: a name that the certificate does not have.
                            row.cap!"clock".sleep(Duration.zero);
                            const error = client.send(Request(text("https://[::1]:", port, "/"),
                                unixSocket: null)).error;
                            assert(error.kind == HttpErrorKind.connect || error.kind == HttpErrorKind.tls);
                        }
                    })(sched, row, config);
                    assert(!done.hasError);
                })(sched);
            });
    if (path.exists)
        path.remove;
}

/// HC21, HX18 with TLS: an untrusted server, and what the error holds.
@("client.loopback.untrusted")
@system unittest
{
    import sparkles.tls;
    import sparkles.tls.stream : acceptTls;
    import sparkles.tls.testing : TestAuthority;

    auto authority = new TestAuthority, other = new TestAuthority;
    TlsCredentials[1] identity = [authority.issue("DNS:localhost").credentials];
    auto server = TlsServerConfig.create(identity[], ["http/1.1"]).value;
    onLoop((ref sched, ref row) {
        auto listener = move(row.cap!"net".listen(ipv4("127.0.0.1", 0)).value);
        const url = text("https://localhost:", listener.localAddress.value.port, "/secret-path");
        cast(void) withScope!((ref sc) {
            sc.spawnDaemon(() {
                auto stream = listener.accept;
                if (!stream.hasError)
                    cast(void) acceptTls(sched, move(stream.value), server);
            });
            cast(void) withHttpClient!((ref client) {
                const error = client.get(url).error;
                assert(error.kind == HttpErrorKind.tls && error.tls.kind == TlsErrorKind.untrusted, text(error.kind));
                assert(error.processed == Processed.no && error.phase == HttpPhase.connect);
                const said = text(error);
                import std.algorithm : canFind;
                assert(!said.canFind("secret") && said.canFind("TLS"), said);
            })(sched, row, ClientConfig(trust: other.trust));
        })(sched);
    });
}

/// HX18: a peer that leaves during the handshake is told apart from one that refuses.
@("client.loopback.brokenHandshake")
@system unittest
{
    import sparkles.tls.testing : TestAuthority;

    auto authority = new TestAuthority;
    onLoop((ref sched, ref row) {
        auto listener = move(row.cap!"net".listen(ipv4("127.0.0.1", 0)).value);
        const url = text("https://localhost:", listener.localAddress.value.port, "/");
        cast(void) withScope!((ref sc) {
            // What was sent is not read: the system resets the connection.
            sc.spawnDaemon(() { cast(void) listener.accept; });
            cast(void) withHttpClient!((ref client) {
                const error = client.get(url).error;
                assert(error.kind == HttpErrorKind.connect && error.processed == Processed.no, text(error));
                assert(error.rule == "the connection broke during the handshake", text(error));
            })(sched, row, ClientConfig(trust: authority.trust));
        })(sched);
    });
}
