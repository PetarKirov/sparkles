#!/usr/bin/env dub
/+ dub.sdl:
    name "httpbench_raw_horizon"
    dependency "sparkles:event-horizon" path="../../../../.."
    platforms "linux"
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * The same byte-counting client as `raw-epoll.d` on `sparkles:event-horizon`:
 * one fiber per connection, one owned-buffer `send` and `recv` per turn over
 * the ring. The gap between the two is what the loop and the fibers cost or
 * save before any HTTP is written.
 *
 * usage: raw-horizon <http-url> <requests> <concurrency> <warmup> h1
 */
module httpbench_raw_horizon;

import core.lifetime : move;
import core.sys.posix.netinet.in_ : IPPROTO_TCP;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;
import core.sys.posix.sys.socket : setsockopt;
import core.time : MonoTime;
import std.algorithm.searching : find, findSplitAfter, findSplitBefore;
import std.algorithm.sorting : sort;
import std.conv : to;
import std.stdio : writefln, writeln;
import std.typecons : No;

import sparkles.base.buffer : HeapBuffer;
import sparkles.event_horizon;

void main(string[] args)
{
    assert(args.length == 6 && args[5] == "h1", "HTTP/1.1 over cleartext only");
    const authority = args[1].findSplitAfter("http://")[1].findSplitBefore("/");
    const port = authority[0].findSplitAfter(":")[1].to!ushort;
    const requests = args[2].to!size_t, concurrency = args[3].to!size_t, warmup = args[4].to!size_t;
    const total = requests + warmup;
    const request = "GET " ~ authority[1] ~ " HTTP/1.1\r\nHost: " ~ authority[0] ~ "\r\n\r\n";

    LoopGroup group;
    if (LoopGroup.start(group, LoopGroupConfig(pinToCpu: No.pinToCpu)).hasError)
    {
        writeln("SKIP: io_uring unavailable");
        return;
    }
    scope (exit) group.shutdown();

    auto latency = new double[](requests);
    size_t started, finished, bytes;
    rusage before, after;
    MonoTime wallStart, wallEnd;

    group.run((ref RootScope sc, ref Env env) {
        foreach (_; 0 .. concurrency)
            sc.spawn(() {
                auto connection = env.net.connect(ipv4("127.0.0.1", port)).value;
                scope (exit) connection.close();
                const int one = 1;
                setsockopt(connection.fd, IPPROTO_TCP, TCP_NODELAY, &one, one.sizeof);
                HeapBuffer!ubyte outgoing, incoming;
                outgoing ~= cast(const(ubyte)[]) request;
                incoming.length = 64 * 1024;
                size_t expected;
                while (started < total)
                {
                    const index = started++;
                    const begin = MonoTime.currTime;
                    auto sent = connection.send(move(outgoing));
                    outgoing = move(sent.buf);
                    assert(sent.res.value == request.length);
                    size_t received;
                    do
                    {
                        auto got = connection.recv(move(incoming));
                        incoming = move(got.buf);
                        assert(got.res.value > 0, "the server closed a connection");
                        if (expected == 0)
                        {
                            const head = (cast(const(char)[]) incoming[][0 .. got.res.value])
                                .findSplitAfter("\r\n\r\n")[0];
                            assert(head.length, "the head did not arrive in one receive");
                            expected = head.length + head.contentLength;
                        }
                        received += got.res.value;
                    }
                    while (received < expected);
                    bytes += received;
                    const now = MonoTime.currTime;
                    if (index >= warmup)
                        latency[index - warmup] = (now - begin).total!"nsecs" / 1e3;
                    if (++finished == warmup)
                    {
                        getrusage(RUSAGE_SELF, &before);
                        wallStart = now;
                    }
                    if (finished == total)
                    {
                        wallEnd = now;
                        getrusage(RUSAGE_SELF, &after);
                    }
                }
            });
    });

    latency.sort();
    writefln!(`{"requests":%s,"errors":0,"bytes":%s,"wall_us":%s,"p50_us":%.1f,"p99_us":%.1f,`
        ~ `"user_us":%s,"sys_us":%s,"rss_kb":%s}`)(requests, bytes,
        (wallEnd - wallStart).total!"usecs",
        latency[requests / 2], latency[requests * 99 / 100],
        after.ru_utime.micros - before.ru_utime.micros,
        after.ru_stime.micros - before.ru_stime.micros, after.ru_maxrss);
}

size_t contentLength(const(char)[] head)
{
    foreach (name; ["Content-Length: ", "content-length: "])
        if (auto rest = head.find(name))
            return rest[name.length .. $].findSplitBefore("\r\n")[0].to!size_t;
    assert(false, "no Content-Length");
}

long micros(T)(T t)
    => t.tv_sec * 1_000_000L + t.tv_usec;
