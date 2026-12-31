#!/usr/bin/env dub
/+ dub.sdl:
    name "httpbench_raw_epoll"
    platforms "linux"
    targetPath "build"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * The readiness-model lower bound: `epoll` + `read`/`write` with a response
 * "parser" that finds the end of the head and `Content-Length` once per
 * connection and then counts bytes. No pool, no validation, no TLS, no HTTP/2:
 * what a client on this machine cannot go below with one system call per send
 * and one per receive.
 *
 * usage: raw-epoll <http-url> <requests> <concurrency> <warmup> h1
 */
module httpbench_raw_epoll;

import core.sys.linux.epoll;
import core.sys.posix.arpa.inet : htonl, htons;
import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, IPPROTO_TCP, sockaddr, sockaddr_in;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;
import core.sys.posix.sys.socket;
import core.sys.posix.unistd : read, write;
import core.time : MonoTime;
import std.algorithm.sorting : sort;
import std.algorithm.searching : find, findSplitAfter, findSplitBefore;
import std.conv : to;
import std.stdio : writefln;

struct Connection
{
    int fd;
    size_t received;   // bytes of the current response so far
    size_t expected;   // head + body, 0 until the first head was read
    size_t index;      // the request in flight
    MonoTime started;
}

void main(string[] args)
{
    assert(args.length == 6 && args[5] == "h1", "HTTP/1.1 over cleartext only");
    const authority = args[1].findSplitAfter("http://")[1].findSplitBefore("/");
    const port = authority[0].findSplitAfter(":")[1].to!ushort;
    const requests = args[2].to!size_t, concurrency = args[3].to!size_t, warmup = args[4].to!size_t;
    const total = requests + warmup;
    const request = "GET " ~ authority[1] ~ " HTTP/1.1\r\nHost: " ~ authority[0] ~ "\r\n\r\n";

    auto latency = new double[](requests);
    auto connections = new Connection[](concurrency);
    auto events = new epoll_event[](concurrency);
    auto buffer = new char[](64 * 1024);
    const poller = epoll_create1(0);
    size_t started, finished, bytes;

    void send(ref Connection c)
    {
        c.received = 0;
        c.index = started++;
        c.started = MonoTime.currTime;
        const n = write(c.fd, request.ptr, request.length);
        assert(n == request.length);
    }

    foreach (i, ref c; connections)
    {
        c.fd = socket(AF_INET, SOCK_STREAM, 0);
        sockaddr_in to;
        to.sin_family = AF_INET;
        to.sin_port = htons(port);
        to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        const connected = connect(c.fd, cast(sockaddr*) &to, to.sizeof);
        assert(connected == 0);
        const int one = 1;
        setsockopt(c.fd, IPPROTO_TCP, TCP_NODELAY, &one, one.sizeof);
        auto interest = epoll_event(EPOLLIN);
        interest.data.u64 = i;
        epoll_ctl(poller, EPOLL_CTL_ADD, c.fd, &interest);
        send(c);
    }

    rusage before, after;
    MonoTime wallStart;
    while (finished < total)
    {
        const ready = epoll_wait(poller, events.ptr, cast(int) events.length, -1);
        foreach (ref event; events[0 .. ready])
        {
            auto c = &connections[event.data.u64];
            const n = read(c.fd, buffer.ptr, buffer.length);
            assert(n > 0, "the server closed a connection");
            if (c.expected == 0)
            {
                const head = buffer[0 .. n].findSplitAfter("\r\n\r\n")[0];
                assert(head.length, "the head did not arrive in one read");
                c.expected = head.length + head.contentLength;
            }
            c.received += n;
            assert(c.received <= c.expected);
            if (c.received < c.expected)
                continue;
            bytes += c.received;
            const now = MonoTime.currTime;
            if (c.index >= warmup)
                latency[c.index - warmup] = (now - c.started).total!"nsecs" / 1e3;
            if (++finished == warmup)
            {
                getrusage(RUSAGE_SELF, &before);
                wallStart = now;
            }
            if (started < total)
                send(*c);
        }
    }
    const wall = (MonoTime.currTime - wallStart).total!"usecs";
    getrusage(RUSAGE_SELF, &after);

    latency.sort();
    writefln!(`{"requests":%s,"errors":0,"bytes":%s,"wall_us":%s,"p50_us":%.1f,"p99_us":%.1f,`
        ~ `"user_us":%s,"sys_us":%s,"rss_kb":%s}`)(requests, bytes, wall,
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
