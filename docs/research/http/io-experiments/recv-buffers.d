#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_recv_buffers"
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
 * Where received bytes land: a buffer named by each receive, or one the kernel
 * picks from a provided buffer ring, single shot, multishot, in bundles, and with
 * incremental consumption (`IOU_PBUF_RING_INC`).
 *
 * Companion to docs/research/http/zero-copy.md. Every form copies once, from the
 * socket to user memory; what differs is the calls, the submissions, and the
 * memory an idle connection holds. The second part shows what the application
 * sees when it does not give buffers back.
 *
 * ---
 * ci run docs/research/http/io-experiments/recv-buffers.d -b checked
 * ---
 */
module http_io_recv_buffers;

import core.stdc.errno : ENOBUFS;
import core.stdc.stdio : printf;
import core.sys.posix.sys.socket;
import core.time : MonoTime;

import io_lab;
import sparkles.event_horizon.sys.uring;

@system:

enum Mode
{
    syscall,
    owned,
    select,
    multishot,
    bundle,
    incremental,
}

immutable const(char)*[6] names = [
    "recv(2), one buffer", "RECV, a buffer each", "RECV, ring buffer", "multishot", "multishot, bundles",
    "multishot, incremental"
];

enum ushort group = 1;

/// Arms one receive on `fd`.
SubmissionEntry* arm(ref Uring io, Mode mode, int fd, ulong tag, ubyte[] own) nothrow @nogc
{
    auto e = &io.next();
    final switch (mode)
    {
        case Mode.syscall:
            assert(0);
        case Mode.owned:
            (*e).prepRecv(fd, own);
            break;
        case Mode.select:
            (*e).prepRecv(fd, group, cast(uint) own.length);
            break;
        case Mode.multishot, Mode.incremental:
            (*e).prepRecvMultishot(fd, group, 0);
            break;
        case Mode.bundle:
            (*e).prepRecvMultishot(fd, group, 0);
            e.ioprio |= IORING_RECVSEND_BUNDLE;
            break;
    }
    e.user_data = tag;
    return e;
}

/// Gives back what completion `c` used. An incremental ring's buffer is one
/// large block: it goes back when the kernel says it is used up.
void giveBack(ref BufferRing ring, Mode mode, in Cqe c) nothrow @nogc
{
    if (!c.hasBuffer)
        return;
    if (mode == Mode.incremental)
    {
        if (!(c.flags & CQEFlags.BUF_MORE))
            ring.give(c.bufferId);
        return;
    }
    // A bundle fills consecutive buffers of the ring, starting at the named one.
    const n = mode == Mode.bundle ? (c.res + ring.size - 1) / ring.size : 1;
    foreach (i; 0 .. n)
        ring.give(cast(ushort) ((c.bufferId + i) & (ring.entries - 1)));
}

/// `fds.length` connections each have `bytes` waiting; takes them all.
/// Returns nanoseconds spent receiving, the sends excluded.
double run(ref Uring io, ref BufferRing ring, Mode mode, TcpPair[] pairs, const(ubyte)[] payload, ubyte[] own,
    uint piece, uint rounds, out double completions) nothrow @nogc
{
    const multishot = mode >= Mode.multishot;
    if (multishot)
        foreach (i, ref p; pairs)
            arm(io, mode, p.server, i, null);
    cast(void) io.submit();
    long spent;
    ulong seen;
    foreach (round; 0 .. rounds)
    {
        foreach (ref p; pairs)
        {
            const n = send(p.client, payload.ptr, payload.length, MSG_NOSIGNAL);
            assert(n == payload.length);
        }
        const start = MonoTime.currTime;
        size_t got;
        const all = payload.length * pairs.length;
        if (mode == Mode.syscall)
        {
            foreach (ref p; pairs)
                for (size_t mine; mine < payload.length;)
                {
                    const n = recv(p.server, own.ptr, piece, 0);
                    assert(n > 0);
                    mine += n;
                    got += n;
                    ++seen;
                }
        }
        else
        {
            if (!multishot)
                foreach (i, ref p; pairs)
                    arm(io, mode, p.server, i, own[(i * piece) % own.length .. $][0 .. piece]);
            size_t[64] mine;
            while (got < all)
            {
                Cqe c;
                const some = io.await(c, 1000);
                assert(some);
                do
                {
                    assert(c.res > 0);
                    got += c.res;
                    mine[c.tag] += c.res;
                    ++seen;
                    giveBack(ring, mode, c);
                    if (!multishot && mine[c.tag] < payload.length)
                        arm(io, mode, pairs[c.tag].server, c.tag, own[(c.tag * piece) % own.length .. $][0 .. piece]);
                    else
                        assert(!multishot || c.more);
                }
                while (poll(io, c));
            }
        }
        spent += (MonoTime.currTime - start).total!"nsecs";
        // A reply, untimed. Without one the kernel acknowledges inside every
        // receive, and that, not the receive, is what the clock would show.
        foreach (ref p; pairs)
        {
            ubyte b;
            cast(void) send(p.server, &b, 1, 0);
            cast(void) recv(p.client, &b, 1, 0);
        }
    }
    if (multishot)
    {
        foreach (i, ref p; pairs)
            io.next().prepCancel64(i).user_data = 1000;
        Cqe c;
        while (io.await(c, 20)) {}
    }
    completions = cast(double) seen / rounds;
    return cast(double) spent / rounds;
}

void table(const(char)* title, size_t connections, size_t bytes, uint piece, uint rounds)
{
    TcpPair[64] store;
    auto pairs = store[0 .. connections];
    foreach (ref p; pairs)
    {
        p = TcpPair.open();
        setInt(p.client, SOL_SOCKET, SO_SNDBUF, 4 << 20);
        setInt(p.server, SOL_SOCKET, SO_RCVBUF, 4 << 20);
    }
    auto payload = pages(bytes);
    auto own = pages(connections * piece);
    printf("%s\n  %-24s %12s %12s %12s\n", title, "".ptr, "best ns".ptr, "median ns".ptr, "completions".ptr);
    foreach (mode; Mode.syscall .. cast(Mode) (Mode.max + 1))
    {
        Uring io;
        if (!openRing(io, 256, exclusive))
            return;
        BufferRing ring;
        const inc = mode == Mode.incremental;
        const r = inc ? ring.open(io, group, 8, 1 << 18, IOU_PBUF_RING_INC) : ring.open(io, group, 256, piece);
        if (r != 0)
        {
            printf("  %-24s SKIP: %s\n", names[mode], why(r));
            continue;
        }
        double completions;
        double[7] t;
        foreach (k, ref x; t)
        {
            x = run(io, ring, mode, pairs, payload, own, piece, rounds, completions);
            for (auto i = k; i > 0 && t[i - 1] > t[i]; --i)
            {
                const y = t[i];
                t[i] = t[i - 1];
                t[i - 1] = y;
            }
        }
        printf("  %-24s %12.0f %12.0f %12.1f\n", names[mode], t[0], t[3], completions);
    }
    foreach (ref p; pairs)
        p.close();
}

/// Four 4 KiB buffers, and an application that keeps them.
void keepBuffers()
{
    Uring io;
    BufferRing ring;
    if (!openRing(io, 64, exclusive) || ring.open(io, group, 4, 4096) != 0)
        return;
    auto data = pages(4 << 20);
    auto p = TcpPair.open();
    arm(io, Mode.multishot, p.server, 1, null);
    cast(void) io.submit();
    size_t sent, got;
    ushort[4] kept;
    size_t n;
    Cqe c;
    void push() nothrow @nogc
    {
        for (;;)
        {
            const r = send(p.client, data.ptr + sent, data.length - sent, MSG_DONTWAIT | MSG_NOSIGNAL);
            if (r <= 0)
                return;
            sent += r;
        }
    }

    push();
    while (io.await(c, 100) && c.more)
    {
        foreach (i, b; ring.at(c.bufferId)[0 .. c.res])
            assert(b == pattern(got + i));
        got += c.res;
        kept[n++] = c.bufferId;
    }
    printf("four 4 KiB buffers, none given back\n");
    printf("  %zu completions, %zu bytes, then: %s, final %d\n", n, got, why(c.res), !c.more);
    push();
    printf("  the sender had %zu KiB accepted and waits; nothing is dropped\n", sent / 1024);
    foreach (id; kept[0 .. n])
        ring.give(id);
    const before = got;
    uint again;
    while (got < sent)
    {
        arm(io, Mode.multishot, p.server, 1, null);
        ++again;
        while (io.await(c, 100) && c.res > 0)
        {
            foreach (i, b; ring.at(c.bufferId)[0 .. c.res])
                assert(b == pattern(got + i));
            got += c.res;
            ring.give(c.bufferId);
            if (!c.more || got == sent)
                break;
        }
    }
    printf("  given back and submitted again: %zu KiB more, intact, %u submissions\n", (got - before) / 1024, again);
    p.close();
}

/// `sqe->optlen` (Linux 6.17) ends a multishot receive after that many bytes: a
/// window the kernel keeps, with no cancellation to race with.
void byteLimit()
{
    Uring io;
    BufferRing ring;
    if (!openRing(io, 64, exclusive) || ring.open(io, group, 16, 4096) != 0)
        return;
    auto data = pages(65_536);
    auto p = TcpPair.open();
    cast(void) send(p.client, data.ptr, data.length, 0);
    arm(io, Mode.multishot, p.server, 1, null).optlen = 10_000;
    printf("64 KiB waiting, a limit of 10000 bytes:");
    Cqe c;
    while (io.await(c, 50))
        printf(" [%d%s]", c.res, c.more ? "".ptr : ", final".ptr);
    printf("\n");
    p.close();
}

/// A cancelled multishot receive has completions, with buffers, on the way.
void cancelRace()
{
    Uring io;
    BufferRing ring;
    if (!openRing(io, 64, exclusive) || ring.open(io, group, 16, 4096) != 0)
        return;
    auto data = pages(4096);
    auto p = TcpPair.open();
    arm(io, Mode.multishot, p.server, 1, null);
    cast(void) io.submit();
    foreach (seen; [true, false])
    {
        cast(void) send(p.client, data.ptr, 100, 0);
        if (seen)
            cast(void) io.wait(1); // the completion is in the ring, unread
        auto e = &io.next();
        (*e).prepCancel64(1);
        e.user_data = 2;
        printf("bytes arrive, %s, then the receive is cancelled:", seen ? "the ring is entered".ptr
            : "the ring is not entered".ptr);
        Cqe c;
        while (io.await(c, 50))
            printf(" [%s %d%s]", c.tag == 2 ? "cancel".ptr : "receive".ptr, c.res,
                c.hasBuffer ? ", with a buffer".ptr : "".ptr);
        ubyte[200] rest;
        printf(" left in the socket: %d\n", cast(int) recv(p.server, rest.ptr, rest.length, MSG_DONTWAIT));
        arm(io, Mode.multishot, p.server, 1, null);
        cast(void) io.submit();
    }
    p.close();
}

int main()
{
    pinHere();
    {
        Uring io;
        if (!openRing(io, 8, exclusive))
            return 0;
    }
    table("64 connections, 100 bytes waiting on each; ns to receive all 64", 64, 100, 4096, 2000);
    table("1 connection, 1 MiB waiting, 16 KiB buffers; ns to receive it", 1, 1 << 20, 16_384, 100);
    table("the same with 256 KiB buffers", 1, 1 << 20, 1 << 18, 100);
    keepBuffers();
    byteLimit();
    cancelRace();
    printf("ok\n");
    return 0;
}
