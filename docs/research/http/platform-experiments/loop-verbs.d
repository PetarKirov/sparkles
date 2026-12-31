#!/usr/bin/env dub
/+ dub.sdl:
    name "http_platform_loop_verbs"
    targetType "executable"
    targetPath "build"
    dependency "sparkles:event-horizon" path="../../../.."
    dflags "-preview=in"
    libs "ws2_32" platform="windows"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Which of the things an HTTPS client needs does `sparkles:event-horizon` do
 * on the system this runs on, through its public verbs alone?
 *
 * One line per capability: `ok`, or `GAP` and what happened instead. A gap is a
 * result and not an error, so the exit status is 0 either way. Everything stays
 * on the loopback interface, on ports the system picks. Raw system calls appear
 * only where `event-horizon` has no verb (half-close, options, IPv6 sockets).
 *
 * The last check can stop the whole event loop. A second thread notices, says
 * so, and ends the program.
 *
 * Companion to docs/research/http/platforms.md.
 *
 * ---
 * ci run docs/research/http/platform-experiments/loop-verbs.d
 * ---
 */
module http_platform_loop_verbs;

import core.atomic : atomicLoad, atomicStore;
import core.lifetime : move;
import core.stdc.errno : ECANCELED, ECONNREFUSED;
import core.stdc.stdio : fflush, printf, stdout;
import core.stdc.stdlib : exit;
import core.stdc.string : strerror;
import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;

import sparkles.base.buffer : HeapBuffer, SharedBuffer;
import sparkles.event_horizon.backend.concept : canSubmitOp;
import sparkles.event_horizon.backend.select : DefaultBackend;
import sparkles.event_horizon.blocking_pool : BlockingPool;
import sparkles.event_horizon.errors : IoResult;
import sparkles.event_horizon.io : accept, connect, Listener, recv, send, sleep, Stream;
import sparkles.event_horizon.live : RingNet;
import sparkles.event_horizon.net : ipv4, SockAddr;
import sparkles.event_horizon.op : OpAccept, OpConnect, OpPollAdd, OpRecv, OpRecvFrom, OpSend, OpSendTo, OpTimeout;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.scope_ : withDeadline;

version (Windows)
{
    import core.sys.windows.winsock2;
    import core.sys.windows.winsock2 : rawConnect = connect, rawListen = listen;

    enum shutWrite = SD_SEND;
    enum af6 = 23;
    alias Socket = SOCKET;
}
else
{
    import core.sys.posix.netdb : addrinfo, freeaddrinfo, getaddrinfo;
    import core.sys.posix.netinet.in_;
    import core.sys.posix.signal : SIG_DFL, signal, SIGPIPE;
    import core.sys.posix.sys.socket;
    import core.sys.posix.sys.socket : rawConnect = connect, rawListen = listen;

    enum shutWrite = SHUT_WR;
    enum af6 = AF_INET6;
    alias Socket = int;
}

// ── output ──────────────────────────────────────────────────────────────────

void row(bool ok, const(char)* what, const(char)* detail = "")
{
    printf("  %s  %-46s %s\n", ok ? "ok ".ptr : "GAP".ptr, what, detail);
    fflush(stdout);
}

/// An error value as text. The buffer is reused by the next call.
const(char)* describe(R)(auto ref R r)
{
    import core.stdc.stdio : snprintf;

    static char[160] text = 0;
    if (!r.hasError)
        return "";
    const code = r.error.code;
    snprintf(text.ptr, text.length, "errno %d, %s", code, strerror(code));
    return text.ptr;
}

// ── addresses ───────────────────────────────────────────────────────────────

/// `::1`, laid out as this system wants it: Darwin puts a length byte first.
SockAddr loopback6(ushort port)
{
    SockAddr a;
    a.len = 28;
    version (OSX)
    {
        a.storage[0] = 28;
        a.storage[1] = af6;
    }
    else
        a.storage[0] = af6;
    a.storage[2] = cast(ubyte)(port >> 8);
    a.storage[3] = cast(ubyte) port;
    a.storage[23] = 1;
    return a;
}

SockAddr localAddress(int fd)
{
    SockAddr a;
    static if (is(socklen_t))
        socklen_t len = a.storage.length;
    else
        int len = a.storage.length;
    cast(void) getsockname(cast(Socket) fd, cast(sockaddr*) a.storage.ptr, &len);
    a.len = len;
    return a;
}

ushort portOf(in SockAddr a) => cast(ushort)(a.storage[2] << 8 | a.storage[3]);

// ── a connected pair through the capability ─────────────────────────────────

struct Pair
{
    Listener listener;
    Stream client, server;

    void close()
    {
        client.close();
        server.close();
        listener.close();
    }
}

bool connectPair(ref Sched s, ref RingNet net, ref Pair p)
{
    auto l = net.listen(ipv4("127.0.0.1", 0));
    if (l.hasError)
        return false;
    p.listener = l.value;
    const at = localAddress(p.listener.fd);
    bool accepted;
    cast(void) s.spawn(() {
        auto c = p.listener.accept;
        if (c.hasValue)
            p.server = c.value;
        accepted = true;
    });
    auto c = net.connect(ipv4("127.0.0.1", portOf(at)));
    if (c.hasError)
        return false;
    p.client = c.value;
    while (!accepted)
        cast(void) sleep(s, 1.msecs);
    return p.server.fd >= 0;
}

// ── the checks ──────────────────────────────────────────────────────────────

void echoV4(ref Sched s, ref RingNet net)
{
    Pair p;
    const up = connectPair(s, net, p);
    row(up, "listen, connect, accept over IPv4");
    if (!up)
        return;
    scope (exit) p.close();

    SharedBuffer!(ubyte, 64) msg;
    msg ~= cast(const(ubyte)[]) "ping";
    auto sent = p.client.send(move(msg));
    SharedBuffer!(ubyte, 64) back;
    back.length = 64;
    auto got = p.server.recv(move(back));
    row(!sent.res.hasError && !got.res.hasError && got.res.value == 4, "send and recv");

    // RFC 9112 needs the other direction to stay open after a half-close.
    const rc = shutdown(cast(Socket) p.client.fd, shutWrite);
    SharedBuffer!(ubyte, 64) eof;
    eof.length = 64;
    auto end = p.server.recv(move(eof));
    SharedBuffer!(ubyte, 64) late;
    late ~= cast(const(ubyte)[]) "late";
    auto answered = p.server.send(move(late));
    SharedBuffer!(ubyte, 64) lateIn;
    lateIn.length = 64;
    auto lateGot = p.client.recv(move(lateIn));
    row(rc == 0 && !end.res.hasError && end.res.value == 0 && !answered.res.hasError
            && !lateGot.res.hasError && lateGot.res.value == 4,
        "half-close by raw shutdown, then an answer", "(event-horizon has no verb)");
}

void deadlines(ref Sched s, ref RingNet net)
{
    Pair p;
    if (!connectPair(s, net, p))
        return row(false, "deadline on a parked recv", "no connection");
    scope (exit) p.close();

    const before = MonoTime.currTime;
    auto o = withDeadline!((ref sc) {
        SharedBuffer!(ubyte, 64) b;
        b.length = 64;
        cast(void) p.client.recv(move(b));
    })(s, 30.msecs);
    const took = MonoTime.currTime - before;
    row(o.hasError && o.error.isTimeout && took < 2.seconds, "deadline on a parked recv");

    // The cancelled receive must not have eaten anything.
    SharedBuffer!(ubyte, 64) msg;
    msg ~= cast(const(ubyte)[]) "after";
    cast(void) p.server.send(move(msg));
    SharedBuffer!(ubyte, 64) back;
    back.length = 64;
    auto got = p.client.recv(move(back));
    row(!got.res.hasError && got.res.value == 5, "the connection still works after it");

    auto a = withDeadline!((ref sc) { cast(void) p.listener.accept; })(s, 30.msecs);
    row(a.hasError && a.error.isTimeout, "deadline on a parked accept");
}

void timers(ref Sched s)
{
    // Happy Eyeballs waits 250 ms between attempts and a test clock never
    // helps here, so only the size of the error matters.
    Duration worst;
    foreach (i; 1 .. 11)
    {
        const want = i.msecs;
        const before = MonoTime.currTime;
        cast(void) sleep(s, want);
        const late = MonoTime.currTime - before - want;
        if (late > worst)
            worst = late;
    }
    char[64] text = 0;
    import core.stdc.stdio : snprintf;

    snprintf(text.ptr, text.length, "latest %.1f ms", worst.total!"usecs" / 1000.0);
    row(worst < 20.msecs, "timers of 1 to 10 ms", text.ptr);
}

void refused(ref Sched s, ref RingNet net)
{
    auto l = net.listen(ipv4("127.0.0.1", 0));
    if (l.hasError)
        return row(false, "connect to a closed port", describe(l));
    auto listener = l.value;
    const port = portOf(localAddress(listener.fd));
    listener.close();
    auto c = net.connect(ipv4("127.0.0.1", port));
    row(c.hasError && c.error.code == ECONNREFUSED, "connect to a closed port says refused", describe(c));
}

void addressInUse(ref RingNet net)
{
    auto first = net.listen(ipv4("127.0.0.1", 0));
    if (first.hasError)
        return row(false, "listen on a port in use", describe(first));
    auto l = first.value;
    scope (exit) l.close();
    auto second = net.listen(ipv4("127.0.0.1", portOf(localAddress(l.fd))));
    import core.stdc.errno : EADDRINUSE;

    row(second.hasError && second.error.code == EADDRINUSE, "listen on a port in use names the cause",
        describe(second));
    if (!second.hasError)
        second.value.close();
}

void ipv6(ref Sched s, ref RingNet net)
{
    // A listener made by hand, so that a failure below is the client's.
    auto raw = socket(af6, SOCK_STREAM, 0);
    auto any = loopback6(0);
    if (bind(raw, cast(const sockaddr*) any.storage.ptr, any.len) != 0 || rawListen(raw, 4) != 0)
        return row(false, "IPv6", "no ::1 on this host");
    auto listener = Listener(cast(int) raw);
    scope (exit) listener.close();
    const at = loopback6(portOf(localAddress(listener.fd)));

    auto c = net.connect(at);
    row(!c.hasError, "RingNet.connect to ::1", describe(c));
    if (!c.hasError)
        c.value.close();

    auto l = net.listen(loopback6(0));
    row(!l.hasError, "RingNet.listen on ::1", describe(l));
    if (!l.hasError)
        l.value.close();

    // The verbs below the capability, on sockets of the right family.
    auto mine = Stream(cast(int) socket(af6, SOCK_STREAM, 0));
    scope (exit) mine.close();
    auto connected = mine.connect(at);
    row(!connected.hasError, "the connect verb on an IPv6 socket", describe(connected));

    if (connected.hasError)
    {
        // Give accept something to take.
        mine.close();
        mine = Stream(cast(int) socket(af6, SOCK_STREAM, 0));
        cast(void) rawConnect(cast(Socket) mine.fd, cast(const sockaddr*) at.storage.ptr, at.len);
    }
    auto o = withDeadline!((ref sc) {
        auto a = listener.accept;
        row(!a.hasError, "the accept verb on an IPv6 listener", describe(a));
        if (!a.hasError)
            a.value.close();
    })(s, 2.seconds);
    if (o.hasError)
        row(false, "the accept verb on an IPv6 listener", "never completed");
}

void datagrams()
{
    enum both = canSubmitOp!(DefaultBackend, OpSendTo) && canSubmitOp!(DefaultBackend, OpRecvFrom);
    row(both, "UDP sendTo and recvFrom operations",
        both ? "" : "the backend cannot lower them: no HTTP/3 here");
}

struct Lookup
{
    int rc = -1;
    int answers;
}

void lookups(ref Sched s)
{
    BlockingPool pool;
    if (BlockingPool.create(pool, 2, 8).hasError)
        return row(false, "getaddrinfo on the blocking pool", "no pool");
    scope (exit) cast(void) pool.shutdown();

    static void job(void* context) nothrow
    {
        auto l = cast(Lookup*) context;
        addrinfo hints, list;
        hints.ai_socktype = SOCK_STREAM;
        addrinfo* found;
        l.rc = getaddrinfo("localhost", "80", &hints, &found);
        if (l.rc != 0)
            return;
        for (auto a = found; a !is null; a = a.ai_next)
            ++l.answers;
        freeaddrinfo(found);
    }

    Lookup l;
    auto r = pool.run(s, &job, &l);
    row(!r.hasError && l.rc == 0 && l.answers > 0, "getaddrinfo on the blocking pool", describe(r));
}

/// Sends into a connection the peer has already reset. On POSIX a plain `send`
/// raises SIGPIPE, whose default action ends the process: the client is a child.
void brokenPipe(ref Sched s, ref RingNet net)
{
    Pair p;
    if (!connectPair(s, net, p))
        return row(false, "send after the peer reset", "no connection");
    scope (exit) p.close();

    version (Posix)
    {
        __gshared int raised;
        extern (C) static void handler(int) nothrow @nogc { ++raised; }
        raised = 0;
        auto previous = signal(SIGPIPE, &handler);
        scope (exit) signal(SIGPIPE, previous);
    }
    p.server.close(); // nothing unread: a FIN, then a reset for what follows
    int failures, last;
    foreach (_; 0 .. 4)
    {
        SharedBuffer!(ubyte, 64) msg;
        msg ~= cast(const(ubyte)[]) "more";
        auto sent = p.client.send(move(msg));
        if (sent.res.hasError)
        {
            ++failures;
            last = sent.res.error.code;
        }
        cast(void) sleep(s, 10.msecs);
    }
    char[96] text = 0;
    import core.stdc.stdio : snprintf;

    version (Posix)
    {
        snprintf(text.ptr, text.length, "errno %d after %d SIGPIPE: by default the process dies here", last, raised);
        row(failures > 0 && raised == 0, "send to a gone peer is an error value", raised ? text.ptr : "");
    }
    else
    {
        snprintf(text.ptr, text.length, "errno %d", last);
        row(failures > 0, "send to a gone peer is an error value", text.ptr);
    }
}

/// A client decides from this error whether it may retry.
void resetByPeer(ref Sched s, ref RingNet net)
{
    import core.stdc.errno : ECONNRESET;

    Pair p;
    if (!connectPair(s, net, p))
        return row(false, "a reset is reported as a reset", "no connection");
    scope (exit) p.close();
    linger abort = {l_onoff: 1, l_linger: 0};
    cast(void) setsockopt(cast(Socket) p.server.fd, SOL_SOCKET, SO_LINGER, cast(void*)&abort, abort.sizeof);
    p.server.close();
    SharedBuffer!(ubyte, 64) b;
    b.length = 64;
    auto got = p.client.recv(move(b));
    row(got.res.hasError && got.res.error.code == ECONNRESET, "a reset is reported as a reset", describe(got.res));
}

shared bool loopAlive;

/// Both ends on one loop, more bytes than the socket buffers hold. An accepted
/// socket that is still blocking stops the thread, and so the reader too.
void largeSend(ref Sched s, ref RingNet net, bool nonBlocking, const(char)* what)
{
    atomicStore(loopAlive, false);
    enum total = 16 << 20;
    Pair p;
    if (!connectPair(s, net, p))
        return row(false, what, "no connection");

    version (Posix)
        if (nonBlocking)
        {
            import core.sys.posix.fcntl : F_GETFL, F_SETFL, fcntl, O_NONBLOCK;

            fcntl(p.server.fd, F_SETFL, fcntl(p.server.fd, F_GETFL, 0) | O_NONBLOCK);
        }

    auto watchdog = new Thread({
        foreach (_; 0 .. 50)
        {
            Thread.sleep(100.msecs);
            if (atomicLoad(loopAlive))
                return;
        }
        row(false, what, "the send blocked the loop's thread for 5 s");
        fflush(stdout);
        exit(0);
    });
    watchdog.isDaemon = true;
    watchdog.start();
    scope (exit)
    {
        atomicStore(loopAlive, true);
        watchdog.join();
    }

    size_t received, calls;
    bool drained;
    cast(void) s.spawn(() {
        for (;;)
        {
            HeapBuffer!ubyte b;
            b.length = 256 << 10;
            auto got = p.client.recv(move(b));
            if (got.res.hasError || got.res.value == 0)
                break;
            received += got.res.value;
        }
        drained = true;
    });
    size_t sentBytes;
    while (sentBytes < total)
    {
        HeapBuffer!ubyte b;
        b.length = total - sentBytes;
        auto r = p.server.send(move(b));
        if (r.res.hasError)
            break;
        sentBytes += r.res.value;
        ++calls;
    }
    p.server.close();
    while (!drained)
        cast(void) sleep(s, 1.msecs);
    char[64] text = 0;
    import core.stdc.stdio : snprintf;

    snprintf(text.ptr, text.length, "%zu sends", calls);
    row(received == total, what, text.ptr);
    p.client.close();
    p.listener.close();
}

int main()
{
    version (linux) enum system = "Linux";
    else version (OSX) enum system = "macOS";
    else version (Windows) enum system = "Windows";
    else enum system = "this system";

    Sched s;
    if (Sched.create(s).hasError)
    {
        printf("SKIP: no event loop backend starts here\n");
        return 0;
    }
    printf("event-horizon verbs on %s, backend %s\n", system.ptr, DefaultBackend.stringof.ptr);

    auto r = s.run(() {
        auto net = RingNet(&s);
        echoV4(s, net);
        deadlines(s, net);
        timers(s);
        refused(s, net);
        addressInUse(net);
        ipv6(s, net);
        datagrams();
        lookups(s);
        brokenPipe(s, net);
        resetByPeer(s, net);
        largeSend(s, net, true, "16 MiB from an accepted socket set O_NONBLOCK");
        largeSend(s, net, false, "16 MiB from an accepted socket as it comes");
    });
    if (r.hasError)
        printf("the scheduler stopped early\n");
    s.destroy();
    return 0;
}
