/// The client without an event loop: section 11 of `docs/specs/http/client.md`.
module blocking_test;

version (unittest)  :

import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import core.time : msecs, seconds;
import std.array : appender;
import std.conv : text;
import std.socket;

import sparkles.event_horizon : ioErr, ioOk, IoResult, Sched;
import sparkles.http;
import sparkles.http.blocking;
import sparkles.http.body_source;
import sparkles.http.client;

/// A server with a thread, that answers what it was sent. It closes a connection after
/// `perConnection` requests, and ends after `connections` connections.
private final class Echo
{
    TcpSocket listener;
    ushort port;
    Semaphore closed; /// told once for each connection that it has closed
    private Thread _thread;

    this(uint connections, uint perConnection)
    {
        closed = new Semaphore;
        listener = new TcpSocket;
        listener.bind(new InternetAddress("127.0.0.1", 0));
        listener.listen(8);
        port = (cast(InternetAddress) listener.localAddress).port;
        _thread = new Thread(() {
            foreach (_; 0 .. connections)
            {
                auto peer = listener.accept;
                scope (exit)
                {
                    peer.close();
                    closed.notify();
                }
                foreach (__; 0 .. perConnection)
                {
                    string input;
                    char[4096] room;
                    size_t end;
                    for (;;)
                    {
                        const n = peer.receive(room[]);
                        if (n <= 0)
                            break;
                        input ~= room[0 .. n];
                        import std.string : indexOf;

                        end = input.indexOf("\r\n\r\n") + 4;
                        if (end != 3 && (input[0] != 'P' || input.length >= end + 4))
                            break;
                    }
                    if (input.length == 0)
                        break;
                    const body_ = input[0 .. 3] ~ input[end .. $];
                    peer.send(text("HTTP/1.1 200 OK\r\nContent-Length: ", body_.length, "\r\n\r\n", body_));
                }
            }
        });
        _thread.start;
    }

    string url() const => text("http://127.0.0.1:", port, "/");

    void join()
    {
        _thread.join;
        listener.close();
    }
}

private string bodyOf(ref BlockingResponse response)
{
    auto all = appender!(char[]);
    auto read = response.readAll(all, 1000);
    assert(!read.hasError, text(read.error));
    return all[].idup;
}

/// HC38: calls share connections, and notice at the next call that one has ended.
@("blocking.calls")
@system unittest
{
    auto server = new Echo(2, 3);
    auto made = BlockingClient.create();
    assert(!made.hasError, text(made.error));
    auto client = &made.value();
    foreach (i; 0 .. 5)
    {
        if (i == 3)
        {
            server.closed.wait();
            Thread.sleep(20.msecs); // until the client's system knows
        }
        auto got = client.get(server.url);
        assert(!got.hasError, text(i, got.error));
        assert(got.value.status == 200 && got.value.timings.isReused == (i != 0 && i != 3));
        assert(got.value.attempts.count == 1);
        if (i % 2)
            assert(bodyOf(got.value) == "GET");
        else
        {
            assert(got.value.read.value == "GET" && got.value.read.value.length == 0);
        }
    }
    auto source = BytesBody("text");
    Request request = {url: server.url, method: "PUT"};
    auto got = client.send(request, source);
    assert(bodyOf(got.value) == "PUTtext" && got.value.requestBody == RequestBody.sent);
    destroy(got);
    const error = client.get("http://127.0.0.1:1/").error;
    assert(error.kind == HttpErrorKind.connect);
    destroy(made);
    server.join;
}

/// The other operations.
@("blocking.run")
@system unittest
{
    auto server = new Echo(1, 1);
    auto client = BlockingClient.create();
    string answer;
    const done = client.value.run!((ref c) {
        auto open = c.open(Request(server.url, "PUT"), BodySize.of(4));
        assert(!open.hasError && !open.value.write(cast(const(ubyte)[]) "text").hasError);
        assert(!open.value.finish.hasError && !open.value.receive.hasError);
        answer = (cast(const(char)[]) open.value.response.read.value).idup;
    });
    assert(!done.hasError && answer == "PUTtext");
    destroy(client);
    server.join;
}

/// What is wrong with a client, and with a call on the fiber of a loop.
@("blocking.refused")
@system unittest
{
    auto wrong = ClientConfig(ClientLimits(waiting: 0));
    assert(BlockingClient.create(wrong).error.limit == HttpLimit.waiting);
    auto careful = BlockingClient.create(ClientConfig.init, isPublicOnly: true);
    assert(careful.value.get("http://127.0.0.1:1/").error.http.rule == "the filter refused every address");

    auto client = BlockingClient.create();
    Sched sched;
    assert(!Sched.create(sched).hasError);
    cast(void) sched.run(() {
        const error = client.value.get("http://127.0.0.1:1/").error;
        assert(error.kind == HttpErrorKind.invalidRequest && error.attempts.count == 0);
        assert(BlockingClient.create().error.kind == HttpErrorKind.invalidRequest);
    });
}

/// HX3: once it exists, no operation throws or takes from the garbage collector.
private void everyOperation(ref BlockingClient client) @safe nothrow @nogc
{
    auto got = client.get("http://127.0.0.1:1/");
    if (got.hasValue)
    {
        cast(void) got.value.read;
        cast(void) got.value.status;
    }
    auto source = BytesBody("x");
    cast(void) client.send(Request("http://127.0.0.1:1/"), source).hasError;
}

/// HC38: what the program throws on the fiber of the client comes out of the call, and the
/// client goes on.
@("blocking.throws")
@system unittest
{
    import std.exception : assertThrown, collectExceptionMsg;

    auto server = new Echo(1, 3);
    auto client = BlockingClient.create();
    assert(collectExceptionMsg(client.value.run!((ref c) {
        auto got = c.get(server.url);
        assert(got.value.status == 200);
        throw new Exception("of the program");
    })) == "of the program");

    static struct Full
    {
        void put(const(ubyte)[]) { throw new Exception("no room"); }
    }

    auto got = client.value.get(server.url);
    Full full;
    assert(collectExceptionMsg(got.value.readAll(full, 100)) == "no room");
    destroy(got);
    auto last = client.value.get(server.url);
    assert(bodyOf(last.value) == "GET");
    destroy(last);
    destroy(client);
    server.join;
}

/// A defect on a fiber of its own ends the client. Calls then fail, and none waits for ever.
@("blocking.defect")
@system unittest
{
    import core.exception : AssertError;
    import std.exception : collectException;

    static struct Wrong
    {
        BodySize length() const nothrow => BodySize.unknown;
        IoResult!(const(ubyte)[]) next() nothrow { assert(false, "wrong"); }
    }

    auto server = new Echo(2, 1);
    auto client = BlockingClient.create();
    auto before = client.value.get(server.url);
    assert(before.value.status == 200);
    Wrong wrong;
    auto thrown = collectException!AssertError(client.value.send(Request(server.url, "POST"), wrong).hasError);
    assert(thrown !is null && thrown.msg == "wrong");
    assert(before.value.read.hasError && client.value.get(server.url).error.kind == HttpErrorKind.connect);
    destroy(before);
    destroy(client);
    server.join;
}

/// An `Error` leaves a function that is `nothrow` without cleaning up. The client must not
/// go on with what was on the stack there.
@("blocking.defectWhileSending")
@system unittest
{
    import core.exception : AssertError;
    import std.exception : collectException;

    static struct Slow
    {
        BlockingClient.Client* client;
        uint* asked;

        BodySize length() const nothrow => BodySize.unknown;
        IoResult!(const(ubyte)[]) next() nothrow
        {
            ++*asked;
            auto slept = client.environment.cap!"clock".sleep(20.msecs);
            return slept.hasError ? ioErr!(const(ubyte)[])(slept.error) : ioOk(cast(const(ubyte)[]) "x");
        }
    }

    static void use(ref BlockingClient.Client client, string url, uint* asked) nothrow
    {
        auto source = Slow(&client, asked);
        auto got = client.send(Request(url, "POST"), source);
        assert(got.hasError, "of the program");
    }

    auto server = new Echo(1, 1);
    auto client = BlockingClient.create();
    uint asked;
    const url = server.url;
    auto thrown = collectException!AssertError(client.value.run!((ref c) => use(c, url, &asked)));
    assert(thrown !is null && thrown.msg == "of the program" && asked != 0);
    const before = asked;
    assert(client.value.run!((ref c) { cast(void) c.environment.cap!"clock".sleep(50.msecs); }).hasError);
    assert(asked == before);
    destroy(client);
    server.join;
}

/// A response can be dropped on a fiber of the client's own loop, and gives its
/// connection back.
@("blocking.droppedInside")
@system unittest
{
    auto server = new Echo(1, 2);
    auto client = BlockingClient.create(ClientConfig(ClientLimits(connections: 1)));
    auto got = client.value.get(server.url);
    assert(!got.hasError);
    cast(void) client.value.run!((ref c) { destroy(got); });
    Request request = {url: server.url, times: {total: 5.seconds}};
    auto next = client.value.send(request);
    assert(!next.hasError, text(next.error));
    destroy(next);
    destroy(client);
    server.join;
}

/// HX11: also when more connections exist than a client usually has.
@("blocking.noCollector")
@system unittest
{
    import core.memory : GC;

    auto listener = new TcpSocket;
    listener.bind(new InternetAddress("127.0.0.1", 0));
    listener.listen(64);
    const url = text("http://127.0.0.1:", (cast(InternetAddress) listener.localAddress).port, "/");
    auto client = BlockingClient.create();

    static void hold(C)(ref C client, string url, uint more)
    {
        auto open = client.open(Request(url, "PUT"), BodySize.of(1));
        assert(!open.hasError);
        if (more != 0)
            hold(client, url, more - 1);
        else
            assert(client.connections == 31);
    }

    const before = GC.allocatedInCurrentThread;
    const done = client.value.run!((ref c) { hold(c, url, 30); });
    const after = GC.allocatedInCurrentThread;
    assert(!done.hasError && after == before, text(after - before));
    destroy(client);
    listener.close();
}
