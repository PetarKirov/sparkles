/// Connections between requests: section 3 of `docs/specs/http/client.md`.
module pool_test;

version (unittest)  :

import core.lifetime : move;
import core.time : Duration, hours, MonoTime, msecs, seconds;
import std.algorithm : all, count, map;
import std.array : array;
import std.conv : text;

import sparkles.event_horizon;
import sparkles.http;
import sparkles.http.body_source;
import sparkles.http.client;

import scenario;

/// The connections that the requests used, in order.
private uint[] used(Servers servers)
{
    uint[] all;
    foreach (ref a; servers.asked)
        all ~= a.connection;
    return all;
}

private string get(C)(ref C client, string url)
{
    auto got = client.get(url);
    assert(!got.hasError, text(got.error));
    return bodyOf(got.value);
}

/// H1C2, HC14: a connection serves one request after another, as long as both sides agree.
@("pool.reuse")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        foreach (i; 0 .. 4)
        {
            auto got = client.get(text("http://h.test/", i));
            assert(got.value.timings.isReused == (i != 0) && got.value.attempts.count == 1);
            assert(got.value.timings.resolved == Timings.never || i == 0);
            assert(bodyOf(got.value) == "ok");
        }
        auto source = BytesBody("body");
        assert(client.send(post, source).value.status == 200);
        assert(client.get("http://h.test/").value.status == 200);
        assert(servers.used == [1, 1, 1, 1, 1, 1] && servers.asked[4].content == "body");
    })((Asked a) => ok);

    Reply[] last = [
        Reply("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok"),
        Reply("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok"),
        Reply("HTTP/1.1 200 OK\r\n\r\nok", ends: true),
        Reply("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok more"),
    ];
    foreach (reply; last)
        withClient!((ref client, ref world, servers) {
            foreach (_; 0 .. 2)
                assert(client.get("http://h.test/").value.attempts.count == 1 && client.connections == 1);
            assert(servers.used == [1, 2], text(servers.used));
        })((Asked a) => reply);
}

/// HC12, HC13: two requests share a connection only if their origin and their way are equal.
@("pool.key")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        // The same address, so that only the key tells them apart.
        world.row.cap!"resolver".answer("other.test", AddressFamily.ipv4, [ipv4("10.0.0.1", 0)]);
        foreach (url; ["http://h.test/", "http://other.test/", "http://h.test:81/", "http://10.0.0.1/",
                "https://h.test/"])
            foreach (_; 0 .. 2)
                assert(client.get(url).value.status == 200);
        assert(servers.used == [1, 1, 2, 2, 3, 3, 4, 4, 5, 5]);
    })((Asked a) => ok, new ClientConfig(trust: trust));

    withClient!((ref client, ref world, servers) {
        Request request = {url: "http://h.test/"};
        auto listener = move(world.net.listen(unixSocket("/run/a.sock").value).value);
        together!((ref sc) {
            sc.spawn(() {
                auto stream = move(listener.accept.value);
                play(stream, world, [expect("GET / HTTP/1.1\r\nHost: h.test\r\nUser-Agent: sparkles-http\r\n\r\n"),
                    send(okay)]);
            });
            assert(client.send(request).value.status == 200);
            request.unixSocket = "/run/a.sock";
            assert(client.send(request).value.status == 200);
            assert(servers.asked.length == 1);
        })(*world.sched);
    })((Asked a) => ok);
}

/// HC15: with two connections for ten requests each waits for its turn.
@("pool.limitOfOneOrigin")
@system unittest
{
    auto config = new ClientConfig(ClientLimits(connectionsPerOrigin: 2));
    withClient!((ref client, ref world, servers) {
        together!((ref sc) {
            foreach (i; 0 .. 10)
                sc.spawnWith(i, (ref int n) { assert(get(client, text("http://h.test/", n)) == "ok"); });
        })(*world.sched);
        assert(servers.connections == 2);
        foreach (i, ref a; servers.asked)
            assert(a.target == text("/", i) && a.at - MonoTime.zero == (i / 2).seconds, text(servers.log));
    })((Asked a) => ok("ok", null, 1.seconds), config);
}

/// HC15: who waits takes what comes first, and the other connection stays for the next.
@("pool.freedBeforeMade")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        together!((ref sc) {
            sc.spawn(() { assert(get(client, "http://h.test/1") == "ok"); });
            cast(void) world.row.cap!"clock".sleep(500.msecs);
            // From now on a connection takes a minute.
            world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.listener, 5.seconds));
            assert(get(client, "http://h.test/2") == "ok");
            assert(world.now - MonoTime.zero == 2.seconds && servers.used == [1, 1]);
            cast(void) world.row.cap!"clock".sleep(10.seconds);
            assert(client.connections == 2);
        })(*world.sched);
    })((Asked a) => ok("ok", null, 1.seconds));
}

/// HC15: for a new origin the connection goes that was idle longest.
@("pool.limitOfAll")
@system unittest
{
    auto config = new ClientConfig(ClientLimits(connections: 3));
    withClient!((ref client, ref world, servers) {
        foreach (url; ["http://h.test/", "http://g.test/", "http://h.test:81/"])
        {
            cast(void) get(client, url);
            cast(void) world.row.cap!"clock".sleep(1.seconds);
        }
        cast(void) get(client, "http://h.test/"); // now `g` has waited longest
        cast(void) get(client, "http://10.0.0.1/");
        assert(servers.open == 3 && servers.used == [1, 2, 3, 1, 4]);
        cast(void) get(client, "http://h.test/");
        cast(void) get(client, "http://h.test:81/");
        assert(servers.used[5 .. $] == [1, 3]);

        // All are in use: the one that becomes free is closed for who waits elsewhere.
        together!((ref sc) {
            foreach (url; ["http://h.test/slow", "http://h.test:81/slow", "http://10.0.0.1/slow"])
                sc.spawnWith(url, (ref string u) { cast(void) get(client, u); });
            cast(void) world.row.cap!"clock".sleep(1.msecs);
            cast(void) get(client, "http://g.test/");
            assert(servers.asked[$ - 1].connection == 5 && servers.open == 3, text(servers.used, servers.open, servers.log));
        })(*world.sched);
    })((Asked a) => ok("ok", null, a.target == "/slow" ? 1.seconds : Duration.zero), config);
}

/// HL24: only so many requests may wait.
@("pool.waiting")
@system unittest
{
    auto config = new ClientConfig(ClientLimits(connectionsPerOrigin: 1, waiting: 2));
    withClient!((ref client, ref world, servers) {
        uint busy;
        together!((ref sc) {
            foreach (_; 0 .. 5)
                sc.spawn(() {
                    auto got = client.get("http://h.test/");
                    if (!got.hasError)
                        return;
                    assert(got.error.kind == HttpErrorKind.busy && got.error.limit == HttpLimit.waiting);
                    assert(got.error.processed == Processed.no && world.now == MonoTime.zero);
                    ++busy;
                });
        })(*world.sched);
        // The first one waits too, until its connection is there.
        assert(busy == 3 && servers.asked.length == 2, text(busy));
    })((Asked a) => ok("ok", null, 1.seconds), config);
}

/// HC14: a connection on which something happens while it is idle is never used again.
@("pool.idle")
@system unittest
{
    foreach (reply; [Reply(ok.bytes, later: "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbad"),
            Reply(ok.bytes, later: "\r\n")])
        withClient!((ref client, ref world, servers) {
            assert(get(client, "http://h.test/") == "ok");
            cast(void) world.row.cap!"clock".sleep(1.seconds + 1.msecs);
            assert(client.connections == 0 && servers.open == 0);
            assert(get(client, "http://h.test/") == "ok" && servers.used == [1, 2]);
        })((Asked a) => reply);

    // HL21
    withClient!((ref client, ref world, servers) {
        foreach (pause; [59.seconds, 59.seconds, 61.seconds, 1.seconds])
        {
            assert(get(client, "http://h.test/") == "ok");
            cast(void) world.row.cap!"clock".sleep(pause);
            assert(client.connections == (pause < 60.seconds));
        }
        assert(servers.used == [1, 1, 1, 2]);
    })((Asked a) => ok);

    // The end arrives in the moment in which the connection is taken.
    withClient!((ref client, ref world, servers) {
        foreach (_; 0 .. 3)
        {
            auto got = client.get("http://h.test/");
            assert(!got.hasError, text(got.error, world.now));
            assert(got.value.attempts.count <= 2 && bodyOf(got.value) == "ok");
            cast(void) world.row.cap!"clock".sleep(1.seconds);
        }
        assert(servers.used == [1, 2, 3]);
    })((Asked a) => Reply(ok.bytes, endsAfter: 1.seconds));
}

/// HC5, HL22: a response that is dropped costs little, or its connection.
@("pool.dropped")
@system unittest
{
    static Reply large(size_t announced, size_t sent)
    {
        auto bytes = new char[sent];
        bytes[] = 'x';
        return Reply(text("HTTP/1.1 200 OK\r\nContent-Length: ", announced, "\r\n\r\n", bytes));
    }

    void dropped(Reply reply, bool isKept, Duration until = Duration.zero)
    {
        withClient!((ref client, ref world, servers) {
            assert(client.get("http://h.test/").value.status == 200);
            cast(void) world.row.cap!"clock".sleep(1.msecs);
            assert(client.connections == (isKept || until > Duration.zero), text(client.connections));
            if (until > Duration.zero)
            {
                cast(void) world.row.cap!"clock".sleep(until - 2.msecs);
                assert(client.connections == 1);
                cast(void) world.row.cap!"clock".sleep(2.msecs);
                assert(client.connections == 0);
            }
            servers.answer = (Asked a) => ok;
            assert(get(client, "http://h.test/") == "ok");
            assert(servers.used == (isKept ? [1, 1] : [1, 2]));
        })((Asked a) => reply);
    }

    dropped(ok, true);
    dropped(large(60_000, 60_000), true);
    dropped(large(70_000, 70_000), false);
    dropped(large(10, 5), false, 2.seconds);
    dropped(Reply("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n"), true);
    dropped(Reply("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\nx"), false);
}

/// HC16: what a failed connection means for everybody who waits, and that one who gives
/// up takes nothing from the others.
@("pool.firstContact")
@system unittest
{
    withClient!((ref client, ref world, servers) {
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.refuse, 1.seconds));
        uint failed;
        together!((ref sc) {
            foreach (_; 0 .. 100)
                sc.spawn(() {
                    const error = client.get("http://h.test/").error;
                    assert(error.kind == HttpErrorKind.connect && error.attempts.count == 1);
                    assert(error.io.kind == ErrorKind.connectionRefused);
                    ++failed;
                });
        })(*world.sched);
        assert(failed == 100 && world.net.attempts.length <= 100 && client.connections == 0);
    })((Asked a) => ok);

    auto one = new ClientConfig(ClientLimits(connectionsPerOrigin: 1));
    withClient!((ref client, ref world, servers) {
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.listener, 3.seconds));
        together!((ref sc) {
            sc.spawn(() {
                Request request = {url: "http://h.test/first", times: {connect: 1.seconds}};
                const error = client.send(request).error;
                assert(error.kind == HttpErrorKind.timeout && world.now - MonoTime.zero == 1.seconds);
            });
            foreach (_; 0 .. 3)
                sc.spawn(() { assert(get(client, "http://h.test/") == "ok"); });
        })(*world.sched);
        assert(world.net.attempts.length == 1 && servers.used == [1, 1, 1]);
        assert(world.now - MonoTime.zero == 3.seconds);
    })((Asked a) => ok, one);

    // What was begun for the first one is then for the second, whose own limit counts from
    // there. The third one has a longer one than the client.
    withClient!((ref client, ref world, servers) {
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.never));
        together!((ref sc) {
            static foreach (limits; [[1, 1], [3, 4], [0, 10]])
                sc.spawn(() {
                    Request request = {url: "http://h.test/", times: {connect: limits[0].seconds}};
                    assert(client.send(request).error.kind == HttpErrorKind.timeout);
                    assert(world.now - MonoTime.zero == limits[1].seconds, text(limits, world.now));
                });
        })(*world.sched);
        assert(world.net.attempts.length == 1);
    })((Asked a) => ok, one);

    // The last connection that is being made fails for all who wait, also while another
    // one is in use.
    auto two = new ClientConfig(ClientLimits(connectionsPerOrigin: 2));
    withClient!((ref client, ref world, servers) {
        auto slow = client.get("http://h.test/");
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.refuse, 1.seconds));
        together!((ref sc) {
            foreach (_; 0 .. 5)
                sc.spawn(() {
                    const error = client.get("http://h.test/").error;
                    assert(error.io.kind == ErrorKind.connectionRefused && error.attempts.count == 1);
                    assert(world.now - MonoTime.zero == 1.seconds);
                });
        })(*world.sched);
        assert(world.net.attempts.length == 2 && client.connections == 1);
        assert(bodyOf(slow.value) == "ok");
    })((Asked a) => ok, two);

    // Nobody else waits, so that the connection is given up too.
    withClient!((ref client, ref world, servers) {
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(SimBehaviour.Kind.never));
        cast(void) withDeadline!((ref sc) { assert(client.get("http://h.test/").error.kind == HttpErrorKind.cancelled); })(
            *world.sched, 1.seconds);
        cast(void) world.row.cap!"clock".sleep(1.msecs);
        assert(client.connections == 0 && world.net.attempts[0].outcome == SimAttempt.Outcome.cancelled);
    })((Asked a) => ok);
}

/// HC16, HC20: whose connection is whose while several are being made, and which time
/// counts. Each request notes what became of it, and when.
@("pool.whoseDial")
@system unittest
{
    static string outcome(C)(ref C client, ref World world, Duration connect, string url = "http://h.test/")
    {
        Request request = {url: url, times: {connect: connect}};
        auto got = client.send(request);
        return text(got.hasError ? got.error.kind.text : "ok", " ", (world.now - MonoTime.zero).total!"msecs");
    }

    alias Kind = SimBehaviour.Kind;
    static void dialled(ref World world, Kind kind, Duration after = Duration.zero)
    {
        world.net.script(ipv4("10.0.0.1", 80), SimBehaviour(kind, after));
    }

    enum own = Duration.zero; // the client's: 10 seconds
    auto one = new ClientConfig(ClientLimits(connectionsPerOrigin: 1));

    // Who is cancelled takes its own connection with it, and not that of another.
    withClient!((ref client, ref world, servers) {
        dialled(world, Kind.listener, 20.seconds);
        together!((ref sc) {
            sc.spawn(() { cast(void) withDeadline!((ref _) { cast(void) outcome(client, world, own); })(*world.sched, 1.seconds); });
            sc.spawn(() { assert(outcome(client, world, 60.seconds) == "ok 20000"); });
        })(*world.sched);
    })((Asked a) => ok);

    // Each one fails with its own.
    withClient!((ref client, ref world, servers) {
        dialled(world, Kind.never);
        together!((ref sc) {
            sc.spawn(() { assert(outcome(client, world, 60.seconds) == "timeout 60000"); });
            sc.spawn(() { assert(outcome(client, world, own) == "timeout 10000"); });
        })(*world.sched);
    })((Asked a) => ok);

    // The first connection serves the second request too. What was begun for that one
    // fails, and takes nobody with it.
    withClient!((ref client, ref world, servers) {
        together!((ref sc) {
            sc.spawn(() { assert(outcome(client, world, own) == "ok 1000"); });
            cast(void) world.row.cap!"clock".sleep(100.msecs);
            dialled(world, Kind.refuse, 2.seconds);
            sc.spawn(() { assert(outcome(client, world, own, "http://h.test/long") == "ok 11000"); });
            cast(void) world.row.cap!"clock".sleep(100.msecs);
            dialled(world, Kind.listener, 3.seconds);
            sc.spawn(() { assert(outcome(client, world, own) == "ok 4200"); });
        })(*world.sched);
    })((Asked a) => ok("ok", null, a.target == "/long" ? 10.seconds : 1.seconds));

    // The same, and a later request gets what nobody waits for, with a limit of its own.
    withClient!((ref client, ref world, servers) {
        together!((ref sc) {
            sc.spawn(() { assert(outcome(client, world, own) == "ok 1000"); });
            cast(void) world.row.cap!"clock".sleep(100.msecs);
            dialled(world, Kind.never);
            sc.spawn(() { assert(outcome(client, world, own, "http://h.test/long") == "ok 11000"); });
            cast(void) world.row.cap!"clock".sleep(1900.msecs);
            assert(outcome(client, world, 1.seconds) == "timeout 3000");
            assert(world.net.attempts.length == 2);
        })(*world.sched);
    })((Asked a) => ok("ok", null, a.target == "/long" ? 10.seconds : 1.seconds));

    // The client's limit counts for who inherits a connection that may take longer.
    withClient!((ref client, ref world, servers) {
        dialled(world, Kind.never);
        together!((ref sc) {
            sc.spawn(() { cast(void) withDeadline!((ref _) { cast(void) outcome(client, world, 60.seconds); })(*world.sched, 1.seconds); });
            sc.spawn(() { assert(outcome(client, world, own) == "timeout 11000"); });
        })(*world.sched);
    })((Asked a) => ok, one);
}

/// HC39: an upgraded connection counts until its owner closes it.
@("pool.upgraded")
@system unittest
{
    auto one = new ClientConfig(ClientLimits(connections: 1));
    foreach (isClosed; [false, true])
        withClient!((ref client, ref world, servers) {
            auto got = client.upgrade(Request("http://h.test/"), "echo");
            auto connection = got.value.takeConnection;
            destroy(got);
            assert(client.connections == 1);
            Request request = {url: "http://g.test/", times: {total: 1.hours}};
            const error = client.send(request).error;
            assert(error.kind == HttpErrorKind.timeout && world.now - MonoTime.zero == 1.hours);
            together!((ref sc) {
                sc.spawn(() { assert(client.send(request).value.status == 200); });
                cast(void) world.row.cap!"clock".sleep(1.seconds);
                assert(servers.asked.length == 1);
                if (isClosed)
                    connection.close();
                else
                    destroy(connection);
            })(*world.sched);
            assert(servers.log == ["h GET /", "g GET /"]);
        })((Asked a) => a.server == "h" ? Reply("HTTP/1.1 101 Ok\r\nConnection: upgrade\r\nUpgrade: echo\r\n\r\n") : ok,
            one);
}

/// HX12: a request on a warm connection asks for no memory, and what was needed once is
/// given back after a minute.
@("pool.memory")
@system unittest
{
    import sparkles.base.memory_source : CountingSource;

    static CountingSource counted;
    counted = CountingSource.init;
    auto config = new ClientConfig(memory: counted.source, limits: ClientLimits(idleTime: 2.hours));
    withClient!((ref client, ref world, servers) {
        void round()
        {
            auto source = BytesBody("body");
            assert(bodyOf(client.send(post, source).value) == "ok");
            assert(get(client, "http://h.test/path?query") == "ok");
        }

        round();
        round();
        const before = counted.requests;
        foreach (_; 0 .. 100)
            round();
        assert(counted.requests == before, text(counted.requests - before));
        const held = counted.blocks;
        cast(void) world.row.cap!"clock".sleep(61.seconds);
        assert(counted.blocks < held && client.connections == 1);
        round();
    })((Asked a) => ok, config);
    assert(counted.blocks == 0);
}

/// HC12 to HC21 together: random requests with random limits meet servers that answer,
/// refuse, close or are silent. Every request ends, and nothing is left.
@("pool.random")
@system unittest
{
    import std.random : Random, uniform;

    alias Kind = SimBehaviour.Kind;
    static immutable Kind[6] kinds = [Kind.listener, Kind.listener, Kind.refuse, Kind.never, Kind.closes, Kind.unreachable];
    foreach (seed; 0 .. 400)
    {
        auto random = Random(seed);
        Duration upTo(uint most) => uniform(0, most, random).msecs;
        auto config = new ClientConfig(ClientLimits(connections: uniform(1, 5, random),
            connectionsPerOrigin: uniform(1, 4, random), idleTime: uniform(1, 20, random).seconds));
        config.retry.attempts = uniform(0, 2, random) ? 3 : 0;

        withClient!((ref client, ref world, servers) {
            auto clock = world.row.cap!"clock";
            const requests = uniform(3, 25, random);
            uint ended;

            void one()
            {
                cast(void) clock.sleep(upTo(8000));
                Request request = {url: ["http://h.test/", "http://g.test/", "http://h.test:81/"][uniform(0, 3, random)]};
                request.times.connect = [0, 1, 4, 30][uniform(0, 4, random)].seconds;
                if (uniform(0, 4, random) == 0)
                    request.times.total = upTo(9000);
                cast(void) withDeadline!((ref _) {
                    auto got = client.send(request);
                    cast(void) clock.sleep(upTo(1500));
                    if (!got.hasError && uniform(0, 2, random))
                        cast(void) got.value.read;
                })(*world.sched, uniform(0, 3, random) ? Duration.max : upTo(5000));
                ++ended;
            }

            together!((ref sc) {
                sc.spawnDaemon(() {
                    do
                        foreach (host; ["10.0.0.1", "10.0.0.2"])
                            world.net.script(ipv4(host, 80), SimBehaviour(kinds[uniform(0, $, random)], upTo(3000)));
                    while (!clock.sleep(upTo(2000) + 1.msecs).hasError);
                });
                foreach (_; 0 .. requests)
                    sc.spawn(&one);
            })(*world.sched);
            cast(void) clock.sleep(100.seconds);
            assert(ended == requests && client.connections == 0, text("seed ", seed));
        })((Asked a) => Reply(uniform(0, 5, random) ? okay : okay[0 .. $ - 1], upTo(1500),
            ends: uniform(0, 4, random) == 0, resets: uniform(0, 8, random) == 0), config);
    }
}
