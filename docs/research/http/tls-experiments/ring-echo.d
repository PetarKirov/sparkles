#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_ring_echo"
    targetType "executable"
    targetPath "build"
    platforms "linux" "osx"
    dependency "http-tls-support" path="support"
    dependency "sparkles:base" path="../../../.."
    dependency "sparkles:event-horizon" path="../../../.."
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * The sans-I/O engine of `support/src/tls_engine.d` on a real socket: TLS over
 * `sparkles:event-horizon`'s fiber verbs, with owned buffers, on loopback.
 *
 * Eight clients handshake and echo at the same time on one thread. libssl never
 * holds a descriptor: ciphertext reaches it as the slice a completed `recv`
 * returned, and leaves it as the slice the next `send` owns
 * (`Carrier.window`, so nothing is queued inside a BIO).
 *
 * That no call into libssl can block is not argued but measured. On x86-64 Linux
 * every engine call runs with the kernel's syscall user dispatch armed
 * (`PR_SET_SYSCALL_USER_DISPATCH`), which turns each system call made inside into
 * a `SIGSYS` the program counts and names. Voluntary context switches are counted
 * too, and only reported: a page fault inside an engine call can cause one, so on
 * a loaded machine the count is not always zero. See `docs/research/http/tls.md`.
 *
 * ---
 * dub run --single ring-echo.d -b checked
 * ---
 */
module http_tls_ring_echo;

import core.lifetime : move;
import core.stdc.stdio : printf;
import core.sys.posix.arpa.inet : htonl;
import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, sockaddr_in;
import core.sys.posix.sys.socket;
import core.time : MonoTime, msecs;

import openssl_shim;
import sparkles.base.buffer : HeapBuffer;
import sparkles.event_horizon.io;
import sparkles.event_horizon.live : RingNet;
import sparkles.event_horizon.op : SockAddr;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.scope_ : withScope;
import tls_engine;

enum uint connections = 8;
enum size_t bodyBytes = 1 << 20;
enum size_t sendRoom = 32 * 1024, recvRoom = 32 * 1024;

// ── proof that libssl does not block ────────────────────────────────────────

version (linux) version (X86_64) version = SyscallTrap;

version (SyscallTrap)
{
    import core.stdc.errno : errno;
    import core.sys.posix.signal;
    import core.sys.posix.ucontext : REG_R10, REG_R8, REG_R9, REG_RAX, REG_RDI, REG_RDX, REG_RSI, ucontext_t;

    import core.sys.linux.sys.prctl : prctl;

    private extern (C) long syscall(long number, ...) nothrow @nogc;

    private enum PR_SET_SYSCALL_USER_DISPATCH = 59;
    private __gshared ubyte selector; // 0 allows system calls, 1 raises SIGSYS
    private __gshared uint[512] trapped;

    /// Records the call, disarms the trap (the handler's own return is a system
    /// call), and performs it.
    private extern (C) void onSigsys(int, siginfo_t*, void* context) nothrow @nogc
    {
        selector = 0;
        const saved = errno;
        auto regs = (cast(ucontext_t*) context).uc_mcontext.gregs[];
        const number = regs[REG_RAX];
        ++trapped[number < trapped.length ? number : trapped.length - 1];
        const r = syscall(number, regs[REG_RDI], regs[REG_RSI], regs[REG_RDX], regs[REG_R10],
            regs[REG_R8], regs[REG_R9]);
        regs[REG_RAX] = r == -1 ? -errno : r;
        errno = saved;
    }

    /// Arms the mechanism; false where the kernel lacks it.
    private bool armTrap() nothrow @nogc
    {
        sigaction_t act;
        act.sa_sigaction = &onSigsys;
        act.sa_flags = SA_SIGINFO | SA_NODEFER;
        return sigaction(SIGSYS, &act, null) == 0
            && prctl(PR_SET_SYSCALL_USER_DISPATCH, 1, 0, 0, cast(size_t) &selector) == 0;
    }
}

/// Counts what engine calls did besides computing.
struct Watch
{
    ulong calls;     // engine calls made
    ulong syscalls;  // calls in which a system call was trapped (first per call)
    long switches;   // voluntary context switches inside engine calls
    bool trap, enabled;

    private long before;

    void enter() @trusted nothrow @nogc
    {
        ++calls;
        before = voluntarySwitches();
        version (SyscallTrap)
            if (trap && enabled)
                selector = 1;
    }

    void leave() @trusted nothrow @nogc
    {
        version (SyscallTrap)
            if (trap && enabled)
            {
                syscalls += selector == 0; // the handler disarmed it
                selector = 0;
            }
        if (enabled)
            switches += voluntarySwitches() - before;
    }

    private static long voluntarySwitches() nothrow @nogc
    {
        import core.sys.posix.sys.resource : getrusage, rusage;

        version (linux)
            enum who = 1; // RUSAGE_THREAD
        else
            enum who = 0;
        rusage u;
        getrusage(who, &u);
        // druntime leaves Darwin's counters unnamed: this one is the 13th of 14.
        static if (is(typeof(u.ru_nvcsw)))
            return u.ru_nvcsw;
        else
            return u.ru_opaque[12];
    }
}

__gshared Watch watch;

// ── the connection ──────────────────────────────────────────────────────────

/// A TLS stream: the engine plus the two owned buffers its ciphertext lives in.
struct TlsStream
{
    Engine engine;
    Stream socket;
    HeapBuffer!ubyte inBuf, outBuf;
    ulong recvs, sends;

    @disable this(this);

    bool open(SSL_CTX* ctx, Stream s, bool client, const(char)* host)
    {
        socket = move(s);
        inBuf.length = recvRoom;
        outBuf.length = sendRoom;
        if (!engine.open(ctx, client, Carrier.window, host))
            return false;
        engine.lendOutput(outBuf[]);
        return true;
    }

    /// Repeats `op` until it needs no more ciphertext moved. The engine call is
    /// the only place libssl runs; `flush` and `fill` are the only places that park.
    private Step drive(scope Step delegate() nothrow @nogc op)
    {
        for (;;)
        {
            watch.enter();
            const step = op();
            watch.leave();
            if (!flush())
                return Step.failed;
            if (step == Step.wantOutput)
                continue;
            if (step != Step.wantInput)
                return step;
            if (engine.pendingInput == 0 && !fill())
                return Step.failed;
        }
    }

    /// Sends what libssl produced: the buffer moves into the operation.
    private bool flush()
    {
        size_t left = engine.take(null).length;
        while (left > 0)
        {
            outBuf.length = left;
            auto w = socket.send(move(outBuf));
            ++sends;
            outBuf = move(w.buf);
            if (w.res.hasError)
                return false;
            const n = w.res.value;
            foreach (i; 0 .. left - n) // a short send: keep the tail
                outBuf[][i] = outBuf[][n + i];
            left -= n;
        }
        outBuf.length = sendRoom;
        engine.lendOutput(outBuf[]);
        return true;
    }

    /// Receives the next ciphertext: the engine reads it where it landed.
    private bool fill()
    {
        inBuf.length = recvRoom;
        auto r = socket.recv(move(inBuf));
        ++recvs;
        inBuf = move(r.buf);
        if (r.res.hasError)
            return false;
        if (r.res.value == 0)
            engine.feedEof();
        else
            engine.feed(inBuf[][0 .. r.res.value]);
        return true;
    }

    Step handshake() => drive(() => engine.handshake());

    Step read(ubyte[] plain, out size_t n)
    {
        size_t got;
        const s = drive(() => engine.read(plain, got));
        n = got;
        return s;
    }

    Step writeAll(const(ubyte)[] plain)
    {
        while (plain.length > 0)
        {
            size_t n;
            const s = drive(() => engine.write(plain, n));
            if (s != Step.done)
                return s;
            plain = plain[n .. $];
        }
        return Step.done;
    }

    void close()
    {
        cast(void) drive(() => engine.shutdown());
        engine.close();
        socket.close();
    }
}

ubyte pattern(uint connection, size_t i) @safe pure nothrow @nogc
    => cast(ubyte) (connection * 31 + i * 7 + (i >> 12));

struct Tally
{
    uint handshakes, inFlight, mostInFlight, echoed, h2;
    ulong recvs, sends;
}

__gshared Tally tally;

void serve(SSL_CTX* ctx, Stream conn)
{
    TlsStream tls;
    assert(tls.open(ctx, move(conn), false, null));
    assert(tls.handshake() == Step.done);
    HeapBuffer!ubyte plain;
    plain.length = 16 * 1024;
    for (;;)
    {
        size_t n;
        const s = tls.read(plain[], n);
        if (s == Step.closed)
            break; // the client's close_notify
        assert(s == Step.done);
        assert(tls.writeAll(plain[][0 .. n]) == Step.done);
    }
    tls.close();
}

void request(SSL_CTX* ctx, ref RingNet net, in SockAddr to, uint id)
{
    auto connected = net.connect(to);
    assert(!connected.hasError);
    TlsStream tls;
    assert(tls.open(ctx, move(connected.value), true, "sni.test"));

    if (++tally.inFlight > tally.mostInFlight)
        tally.mostInFlight = tally.inFlight;
    assert(tls.handshake() == Step.done);
    --tally.inFlight;
    ++tally.handshakes;
    tally.h2 += negotiatedAlpn(tls.engine) == "h2";

    HeapBuffer!ubyte plain;
    plain.length = 16 * 1024;
    size_t off;
    while (off < bodyBytes)
    {
        foreach (i, ref b; plain[])
            b = pattern(id, off + i);
        assert(tls.writeAll(plain[]) == Step.done);
        size_t back;
        while (back < plain.length)
        {
            ubyte[4096] part = void;
            size_t n;
            assert(tls.read(part[], n) == Step.done);
            foreach (i; 0 .. n)
                assert(part[i] == pattern(id, off + back + i));
            back += n;
        }
        off += plain.length;
    }
    ++tally.echoed;
    tally.recvs += tls.recvs;
    tally.sends += tls.sends;
    tls.close();
}

int main()
{
    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
    {
        printf("SKIP: no event loop backend here (errno %d)\n", created.error.code);
        return 0;
    }
    scope (exit) sched.destroy();

    Pki pki;
    assert(Pki.create(pki, "DNS:sni.test"));
    auto sctx = serverContext(pki);
    auto cctx = clientContext(pki, alpnH2Http1);
    assert(sctx !is null && cctx !is null);

    const listenFd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in a;
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (listenFd < 0 || bind(listenFd, cast(sockaddr*) &a, a.sizeof) != 0 || listen(listenFd, 64) != 0)
    {
        printf("SKIP: cannot listen on loopback\n");
        return 0;
    }
    socklen_t len = a.sizeof;
    getsockname(listenFd, cast(sockaddr*) &a, &len);
    SockAddr addr;
    addr.storage[0 .. a.sizeof] = (cast(ubyte*) &a)[0 .. a.sizeof];
    addr.len = a.sizeof;
    auto listener = Listener(listenFd);

    version (SyscallTrap)
        watch.trap = armTrap();

    long elapsed;
    auto net = RingNet(&sched);
    auto r = sched.run(() {
        // One fiber accepts and gives each connection to a child of its own.
        cast(void) sched.spawn(() {
            auto served = withScope!((ref sc) {
                foreach (_; 0 .. connections + 1)
                {
                    auto conn = listener.accept;
                    assert(conn.hasValue);
                    cast(void) sc.spawnWith(move(conn.value),
                        (ref Stream mine) { serve(sctx, move(mine)); });
                }
            })(sched);
            assert(!served.hasError);
        });

        // One connection first: OpenSSL loads providers and seeds its random
        // generator on first use, which belongs to start-up, not to a request.
        request(cctx, net, addr, connections);
        tally = Tally.init;
        watch.calls = 0;
        watch.enabled = true;
        const start = MonoTime.currTime;
        foreach (id; 0 .. connections)
            cast(void) sched.spawn(() { request(cctx, net, addr, id); });
        while (tally.echoed < connections)
            cast(void) sleep(sched, 1.msecs);
        elapsed = (MonoTime.currTime - start).total!"msecs";
    });
    assert(!r.hasError);
    listener.close();

    assert(tally.handshakes == connections && tally.echoed == connections && tally.h2 == connections);
    assert(tally.mostInFlight > 1, "handshakes overlap on one thread");
    printf("%s over sparkles:event-horizon\n", OpenSSL_version(OPENSSL_VERSION));
    printf("%u connections, one thread: %u handshakes (h2), up to %u at once; %zu KiB echoed each, %lld ms\n",
        connections, tally.handshakes, tally.mostInFlight, bodyBytes / 1024, elapsed);
    printf("client side: %llu recv and %llu send operations\n", tally.recvs, tally.sends);
    printf("%llu engine calls: %lld voluntary context switches inside them\n", watch.calls, watch.switches);

    version (SyscallTrap)
    {
        if (watch.trap)
        {
            printf("  %llu of them made a system call:", watch.syscalls);
            foreach (number, count; trapped)
                if (count > 0)
                {
                    printf(" %zu x%u", number, count);
                    // read, write, poll, select, the socket calls, futex, epoll, ppoll
                    foreach (forbidden; [0, 1, 7, 23, 41, 42, 43, 44, 45, 46, 47, 202, 232, 270, 271, 281])
                        assert(number != forbidden, "libssl performed I/O or waited");
                }
            printf("%s\n", watch.syscalls == 0 ? " none".ptr : " (x86-64 numbers)".ptr);
        }
        else
            printf("  SKIP: this kernel has no syscall user dispatch\n");
    }

    SSL_CTX_free(cctx);
    SSL_CTX_free(sctx);
    pki.destroy();
    printf("ok\n");
    return 0;
}
