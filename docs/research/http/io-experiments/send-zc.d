#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_send_zc"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    dependency "http-io-support" path="support"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Zero-copy send (`IORING_OP_SEND_ZC`): what its completions say, and what it costs.
 *
 * Companion to docs/research/http/zero-copy.md. First the contract, case by case:
 * success, a peer that does not read, cancellation, failure, sockets that refuse.
 * Then the price of `SEND`, `SEND_ZC` and `SEND_ZC` from a registered buffer over
 * loopback, where the kernel always copies in the end.
 *
 * With an address and a port the same sends go to a sink of yours, and the usage
 * report tells whether that path really avoided the copy:
 *
 * ---
 * ci run docs/research/http/io-experiments/send-zc.d
 * ci run docs/research/http/io-experiments/send-zc.d -- 10.0.2.2 9000
 * ---
 */
module http_io_send_zc;

import core.stdc.errno : ECANCELED;
import core.stdc.stdio : printf;
import core.stdc.stdlib : atoi;
import core.sys.posix.arpa.inet : htons, inet_pton;
import core.sys.posix.netinet.in_ : sockaddr_in;
import core.sys.posix.sys.socket;
import core.time : MonoTime;

import io_lab;
import sparkles.event_horizon.sys.uring;

@system:

void zcSend(ref Uring io, int fd, ubyte[] data, ulong tag, int fixedIndex = -1, MsgFlags flags = MsgFlags.NONE)
    nothrow @nogc
{
    auto e = &io.next();
    if (fixedIndex < 0)
        (*e).prepSendZc(fd, data, flags, IORING_SEND_ZC_REPORT_USAGE);
    else
        (*e).prepSendZcFixed(fd, data, flags, IORING_SEND_ZC_REPORT_USAGE, cast(ushort) fixedIndex);
    e.user_data = tag;
}

/// Prints the completions of one operation, in order, with their arrival times.
uint report(ref Uring io, const(char)* what, int ms = 300)
{
    const start = MonoTime.currTime;
    printf("  %s:", what);
    uint n;
    Cqe c;
    while (io.await(c, ms))
    {
        const us = (MonoTime.currTime - start).total!"usecs";
        if (c.notif)
            printf(" [notification, %s, %lld us]",
                (cast(uint) c.res & IORING_NOTIF_USAGE_ZC_COPIED) ? "copied".ptr : "not copied".ptr, us);
        else if (c.res < 0)
            printf(" [%s%s]", why(c.res), c.more ? ", more to come".ptr : "".ptr);
        else
            printf(" [%d bytes%s]", c.res, c.more ? ", more to come".ptr : "".ptr);
        ++n;
        if (!c.more)
            break;
    }
    if (n == 0)
        printf(" nothing within %d ms", ms);
    printf("\n");
    return n;
}

void contract(ref Uring io, ubyte[] data)
{
    printf("the contract\n");
    {
        auto p = TcpPair.open();
        zcSend(io, p.client, data[0 .. 16_384], 1);
        report(io, "16 KiB, the peer has read nothing");
        p.close();
    }
    {
        // Fill the connection, so the next send must wait; then cancel it.
        auto p = TcpPair.open();
        while (send(p.client, data.ptr, data.length, MSG_DONTWAIT | MSG_NOSIGNAL) > 0) {}
        zcSend(io, p.client, data, 2);
        report(io, "64 KiB into a full connection", 50);
        io.next().prepCancel64(2).user_data = 3;
        Cqe c;
        while (io.await(c, 100))
        {
            if (c.notif)
                printf("    send, notification\n");
            else
                printf("    %s: %s%s\n", c.tag == 3 ? "cancel".ptr : "send".ptr, c.res < 0 ? why(c.res) : "found".ptr,
                    c.more ? ", more to come".ptr : "".ptr);
        }
        p.close();
    }
    {
        auto p = TcpPair.open();
        closeFd(p.server);
        cast(void) send(p.client, data.ptr, 1, MSG_NOSIGNAL); // draws the reset
        zcSend(io, p.client, data[0 .. 16_384], 4);
        report(io, "the peer has closed");
        closeFd(p.client);
    }
    {
        int[2] u;
        cast(void) socketpair(AF_UNIX, SOCK_STREAM, 0, u);
        zcSend(io, u[0], data[0 .. 4096], 5);
        report(io, "a Unix socket");
        closeFd(u[0]);
        closeFd(u[1]);
    }
    {
        auto p = TcpPair.open();
        if (setsockopt(p.client, 6, 31 /* TCP_ULP */, "tls".ptr, 3) == 0)
        {
            zcSend(io, p.client, data[0 .. 4096], 6);
            report(io, "a socket with the kernel TLS layer attached");
        }
        else
            printf("  a socket with kernel TLS: SKIP, the tls module is not loaded\n");
        p.close();
    }
    {
        const r = socket(AF_INET, SOCK_DGRAM, 0), s = socket(AF_INET, SOCK_DGRAM, 0);
        auto a = bindLoopback(r);
        cast(void) connect(s, cast(sockaddr*) &a, a.sizeof);
        zcSend(io, s, data[0 .. 1200], 7);
        report(io, "a 1200-byte datagram");
        closeFd(r);
        closeFd(s);
    }
}

/// One send in flight: hand the bytes to the kernel, empty the other end, take
/// every completion. `MSG_TRUNC` drops the received bytes without copying them.
void exchange(int mode, ref Uring io, in TcpPair p, ubyte[] chunk) nothrow @nogc
{
    if (mode == 0)
    {
        auto e = &io.next();
        (*e).prepSend(p.client, chunk, MsgFlags.WAITALL);
        e.user_data = 1;
    }
    else
        zcSend(io, p.client, chunk, 1, mode == 2 ? 0 : -1, MsgFlags.WAITALL);
    cast(void) io.submit();
    size_t got;
    bool done;
    while (got < chunk.length || !done)
    {
        Cqe c;
        if (got < chunk.length)
        {
            const n = recv(p.server, null, 1 << 30, MSG_TRUNC | MSG_DONTWAIT);
            if (n > 0)
                got += n;
            // Deferred work, a retried send included, runs on entry to the kernel.
            if (!done && io.empty)
                cast(void) io.wait(1, zeroWait);
        }
        else if (io.empty)
            cast(void) io.wait(1);
        while (poll(io, c))
        {
            assert(c.res >= 0 || c.notif);
            done |= !c.more;
        }
    }
}

__gshared KernelTimespec zero;
__gshared io_uring_getevents_arg zeroArg;

io_uring_getevents_arg* zeroWait() nothrow @nogc
{
    zeroArg.ts = cast(ulong) &zero;
    return &zeroArg;
}

void cost(ref Uring io, ubyte[] data)
{
    // One buffer, registered whole.
    const reg = io.registerBuffers(data);
    printf("ns per send over loopback, best (median) of 9; both ends on one CPU\n");
    printf("  %9s %18s %18s %18s\n", "bytes".ptr, "SEND".ptr, "SEND_ZC".ptr, "SEND_ZC, fixed".ptr);
    foreach (size; [1024, 4096, 16_384, 65_536, 262_144])
    {
        printf("  %9d", size);
        foreach (mode; 0 .. 3)
        {
            if (mode == 2 && reg < 0)
            {
                printf("  SKIP: %s", why(reg));
                continue;
            }
            auto p = TcpPair.open();
            const count = 32_000_000 / size > 6000 ? 6000 : 32_000_000 / size;
            foreach (_; 0 .. count / 4)
                exchange(mode, io, p, data[0 .. size]);
            const t = measure({
                foreach (_; 0 .. count)
                    exchange(mode, io, p, data[0 .. size]);
            }, 9);
            printf("  %7.0f (%7.0f)", t.best / count, t.median / count);
            p.close();
        }
        printf("\n");
    }
}

/// Sends to a sink the caller runs and tallies the kernel's own usage report.
int remote(ref Uring io, ubyte[] data, const(char)* host, int port)
{
    sockaddr_in a;
    a.sin_family = AF_INET;
    a.sin_port = htons(cast(ushort) port);
    const fd = socket(AF_INET, SOCK_STREAM, 0);
    if (inet_pton(AF_INET, host, &a.sin_addr) != 1 || connect(fd, cast(sockaddr*) &a, a.sizeof) != 0)
    {
        printf("SKIP: cannot connect to %s:%d\n", host, port);
        return 0;
    }
    uint copied, clean;
    long worst;
    foreach (_; 0 .. 64)
    {
        zcSend(io, fd, data, 1, -1, MsgFlags.WAITALL);
        Cqe c;
        MonoTime sent;
        while (io.await(c, 5000))
        {
            if (c.res < 0 && !c.notif)
            {
                printf("send failed: %s\n", why(c.res));
                return 1;
            }
            if (c.notif)
            {
                (cast(uint) c.res & IORING_NOTIF_USAGE_ZC_COPIED) ? ++copied : ++clean;
                const us = (MonoTime.currTime - sent).total!"usecs";
                worst = us > worst ? us : worst;
            }
            else
                sent = MonoTime.currTime;
            if (!c.more)
                break;
        }
    }
    printf("64 sends of %zu KiB to %s:%d: %u not copied, %u copied; the buffer came back up to %lld us after the result\n",
        data.length / 1024, host, port, clean, copied, worst);
    closeFd(fd);
    return 0;
}

int main(string[] args)
{
    Uring io;
    if (!openRing(io, 64, exclusive))
        return 0;
    if (!io.probe.isSupported(Operation.SEND_ZC))
    {
        printf("SKIP: no IORING_OP_SEND_ZC (Linux 6.0)\n");
        return 0;
    }
    auto data = pages(1 << 20);
    if (args.length == 3)
        return remote(io, data[0 .. 65_536], (args[1] ~ '\0').ptr, atoi((args[2] ~ '\0').ptr));
    contract(io, data[0 .. 65_536]);
    pinHere();
    cost(io, data[0 .. 262_144]);
    printf("ok\n");
    return 0;
}
