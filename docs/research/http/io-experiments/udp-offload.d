#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_udp_offload"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    dependency "http-io-support" path="support"
    dependency "sparkles:event-horizon" path="../../../.."
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * What 1200-byte datagrams cost over loopback, from `event-horizon`'s present
 * verbs to segmentation and receive offload (GSO, GRO).
 *
 * Companion to docs/research/http/udp-io.md. One pinned thread sends 54
 * datagrams, the most one GSO send of 1200-byte segments can carry, then takes
 * them all, so the clock counts both ends and the kernel between them. Every
 * datagram's number and length are checked.
 *
 * ---
 * ci run docs/research/http/io-experiments/udp-offload.d -b checked
 * ---
 */
module http_io_udp_offload;

import core.lifetime : move;
import core.stdc.stdio : printf;
import core.sys.posix.netinet.in_ : sockaddr_in;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.uio : iovec;

import io_lab;
import sparkles.event_horizon.buffer : BufferPool;
import sparkles.event_horizon.loop : DefaultLoop, LoopConfig;
import sparkles.event_horizon.op : Completion, OpRecvFrom, OpSendTo, SockAddr;
import sparkles.event_horizon.sys.uring;

@system:

enum size = 1200;
enum batch = 65_507 / size;
enum SOL_UDP = 17, UDP_SEGMENT = 103, UDP_GRO = 104;

struct mmsghdr
{
    msghdr hdr;
    uint len;
}

extern (C) private nothrow @nogc
{
    int sendmmsg(int fd, mmsghdr* v, uint n, int flags);
    int recvmmsg(int fd, mmsghdr* v, uint n, int flags, void* timeout);
}

/// Room for one control message with an `int` in it.
struct Control
{
    align(8) ubyte[CMSG_SPACE(int.sizeof)] bytes;
}

struct Lab
{
    int tx = -1, rx = -1;
    sockaddr_in to;
    ubyte[] send, recv;
    mmsghdr[batch] out_, in_;
    iovec[batch] outPieces, inPieces;
    sockaddr_in[batch] from;
    msghdr gso, gro;
    iovec gsoPiece, groPiece;
    Control gsoControl, groControl;

    // event-horizon
    DefaultLoop* loop;
    BufferPool!()* pool;
    uint arrived;

    // the ring
    Uring io;
    BufferRing ring;
    msghdr shape;
    bool armed;

    uint calls; /// system calls of one batch

nothrow @nogc:

    void open(bool connected, bool offloadReceive)
    {
        if (tx >= 0)
        {
            closeFd(tx);
            closeFd(rx);
        }
        tx = socket(AF_INET, SOCK_DGRAM, 0);
        rx = socket(AF_INET, SOCK_DGRAM, 0);
        to = bindLoopback(rx);
        setInt(rx, SOL_SOCKET, SO_RCVBUF, 4 << 20);
        setInt(tx, SOL_SOCKET, SO_SNDBUF, 4 << 20);
        if (connected)
            cast(void) connect(tx, cast(sockaddr*) &to, to.sizeof);
        if (offloadReceive)
        {
            const r = setInt(rx, SOL_UDP, UDP_GRO, 1);
            assert(r == 0);
        }
    }

    void check(in ubyte[] datagram, uint number)
    {
        assert(datagram.length == size && datagram[0] == number, "a datagram was lost, cut or moved");
    }

    void prepare()
    {
        foreach (i; 0 .. batch)
        {
            send[i * size] = cast(ubyte) i;
            outPieces[i] = iovec(send.ptr + i * size, size);
            inPieces[i] = iovec(recv.ptr + i * 2048, 2048);
            out_[i].hdr = msghdr.init;
            out_[i].hdr.msg_iov = &outPieces[i];
            out_[i].hdr.msg_iovlen = 1;
            in_[i].hdr = out_[i].hdr;
            in_[i].hdr.msg_iov = &inPieces[i];
        }
        gsoPiece = iovec(send.ptr, batch * size);
        gso.msg_iov = &gsoPiece;
        gso.msg_iovlen = 1;
        gso.msg_control = gsoControl.bytes.ptr;
        gso.msg_controllen = CMSG_SPACE(ushort.sizeof);
        auto c = CMSG_FIRSTHDR(&gso);
        c.cmsg_level = SOL_UDP;
        c.cmsg_type = UDP_SEGMENT;
        c.cmsg_len = CMSG_LEN(ushort.sizeof);
        *cast(ushort*) CMSG_DATA(c) = size;
        groPiece = iovec(recv.ptr, 65_536);
    }

    /// One `sendto` and one `recvfrom` per datagram.
    void perDatagram(bool addressed)
    {
        foreach (i; 0 .. batch)
        {
            const r = sendto(tx, send.ptr + i * size, size, 0, addressed ? cast(sockaddr*) &to : null,
                addressed ? to.sizeof : 0);
            assert(r == size);
        }
        foreach (i; 0 .. batch)
        {
            socklen_t len = sockaddr_in.sizeof;
            const r = recvfrom(rx, recv.ptr, 2048, 0, cast(sockaddr*) &from[0], &len);
            check(recv[0 .. r], i);
        }
        calls = 2 * batch;
    }

    void recvBatch()
    {
        uint n;
        while (n < batch)
        {
            foreach (i; 0 .. batch)
            {
                in_[i].hdr.msg_name = &from[i];
                in_[i].hdr.msg_namelen = sockaddr_in.sizeof;
            }
            const r = recvmmsg(rx, in_.ptr, batch - n, 0, null);
            ++calls;
            assert(r > 0);
            foreach (i; 0 .. r)
                check(recv[i * 2048 .. $][0 .. in_[i].len], n + i);
            n += r;
        }
    }

    void sendBatch()
    {
        const s = sendmmsg(tx, out_.ptr, batch, 0);
        assert(s == batch);
        calls = 1;
        recvBatch();
    }

    void sendSegments()
    {
        const s = sendmsg(tx, &gso, 0);
        assert(s == batch * size);
        calls = 1;
    }

    /// One buffer holds many datagrams of the size the control message names.
    void split(in ubyte[] bytes, ref msghdr m, ref uint n)
    {
        int segment = size;
        for (auto c = CMSG_FIRSTHDR(&m); c !is null; c = CMSG_NXTHDR(&m, c))
            if (c.cmsg_level == SOL_UDP && c.cmsg_type == UDP_GRO)
                segment = *cast(int*) CMSG_DATA(c);
        for (size_t at; at < bytes.length; at += segment)
            check(bytes[at .. at + segment > bytes.length ? bytes.length : at + segment], n++);
    }

    void recvCoalesced()
    {
        for (uint n; n < batch;)
        {
            gro.msg_name = &from[0];
            gro.msg_namelen = sockaddr_in.sizeof;
            gro.msg_iov = &groPiece;
            gro.msg_iovlen = 1;
            gro.msg_control = groControl.bytes.ptr;
            gro.msg_controllen = groControl.sizeof;
            const r = recvmsg(rx, &gro, 0);
            ++calls;
            assert(r > 0);
            split(recv[0 .. r], gro, n);
        }
    }

    /// Multishot `RECVMSG`: the kernel lays header, address, control and payload
    /// into a buffer it picks.
    void ringBatch()
    {
        if (!armed)
        {
            shape = msghdr.init;
            shape.msg_namelen = sockaddr_in.sizeof;
            shape.msg_controllen = Control.sizeof;
            auto r = &io.next();
            (*r).prepRecvmsgMultishot(rx, shape);
            r.flags |= SubmissionEntryFlags.BUFFER_SELECT;
            r.buf_group = 1;
            r.user_data = 1;
            armed = true;
        }
        auto e = &io.next();
        (*e).prepSendMsg(tx, gso);
        e.user_data = 2;
        calls = 0;
        bool sent;
        for (uint n; n < batch || !sent;)
        {
            Cqe c;
            const some = io.await(c, 1000);
            ++calls;
            assert(some);
            do
            {
                if (c.tag == 2)
                {
                    assert(c.res == batch * size);
                    sent = true;
                    continue;
                }
                assert(c.res > 0 && c.more, "the multishot receive ended");
                auto b = ring.at(c.bufferId);
                const head = *cast(io_uring_recvmsg_out*) b.ptr;
                assert(!(head.flags & MSG_TRUNC));
                auto control = b[io_uring_recvmsg_out.sizeof + shape.msg_namelen .. $];
                msghdr m;
                m.msg_control = control.ptr;
                m.msg_controllen = head.controllen;
                split(control[shape.msg_controllen .. $][0 .. head.payloadlen], m, n);
                ring.give(c.bufferId);
            }
            while (poll(io, c));
        }
    }

    /// The verbs `event-horizon` has today.
    void verbs()
    {
        arrived = 0;
        foreach (i; 0 .. batch)
        {
            auto b = pool.acquire();
            assert(b.hasValue);
            const r = loop.submit(OpRecvFrom(rx, move(b.value)), &onDatagram, &this);
            assert(r.hasValue);
        }
        SockAddr address;
        address.storage[0 .. to.sizeof] = (cast(ubyte*) &to)[0 .. to.sizeof];
        address.len = to.sizeof;
        foreach (i; 0 .. batch)
        {
            auto b = pool.acquire();
            assert(b.hasValue);
            // The caller has the packet elsewhere only in this experiment; a
            // QUIC stack would encrypt straight into the owned buffer.
            b.value.space()[0] = cast(ubyte) i;
            b.value.length = size;
            const r = loop.submit(OpSendTo(tx, move(b.value), address), &onSent, null);
            assert(r.hasValue);
        }
        const ran = loop.run();
        assert(!ran.hasError && arrived == batch);
        calls = 0;
    }
}

extern (D) void onDatagram(void* p, ref Completion done) nothrow @nogc
{
    auto lab = cast(Lab*) p;
    assert(done.res == size);
    lab.check(done.buf[], lab.arrived);
    ++lab.arrived;
}

extern (D) void onSent(void*, ref Completion done) nothrow @nogc
{
    assert(done.res == size);
}

__gshared double reference;

void row(const(char)* name, scope void delegate() nothrow @nogc task, ref Lab lab)
{
    enum repeat = 400;
    task();
    const t = measure(() { foreach (_; 0 .. repeat) task(); }, 9);
    const best = t.best / repeat / batch, median = t.median / repeat / batch;
    if (reference != reference)
        reference = best;
    printf("%-48s %7.0f %7.0f %8.2f %8.1fx", name, best, median, size / best, reference / best);
    if (lab.calls)
        printf(" %10.2f", cast(double) lab.calls / batch);
    printf("\n");
}

int main()
{
    pinHere();
    static __gshared Lab lab;
    lab.send = pages(65_536);
    lab.recv = pages(batch * 2048);
    lab.prepare();
    printf("%-48s %7s %7s %8s %9s %10s\n", "1200-byte datagrams, 54 at a time".ptr, "best ns".ptr, "med ns".ptr,
        "GB/CPU s".ptr, "".ptr, "calls each".ptr);

    DefaultLoop loop;
    LoopConfig config;
    config.backend.sqEntries = 256;
    BufferPool!() pool;
    if (DefaultLoop.create(loop, config).hasError || BufferPool!().create(pool, 2 * batch, 2048).hasError)
    {
        printf("SKIP: no io_uring\n");
        return 0;
    }
    lab.loop = &loop;
    lab.pool = &pool;
    lab.open(false, false);
    row("event-horizon OpSendTo, OpRecvFrom", () => lab.verbs(), lab);
    loop.destroy();

    row("sendto, recvfrom", () => lab.perDatagram(true), lab);
    lab.open(true, false);
    row("the same, sender connected", () => lab.perDatagram(false), lab);
    row("sendmmsg, recvmmsg", () => lab.sendBatch(), lab);
    row("GSO, recvmmsg", () { lab.sendSegments(); lab.recvBatch(); }, lab);
    lab.open(true, true);
    row("GSO, GRO", () { lab.sendSegments(); lab.recvCoalesced(); }, lab);
    foreach (coalesced; [false, true])
    {
        lab.open(true, coalesced);
        lab.io = Uring.init;
        lab.armed = false;
        if (!openRing(lab.io, 256, exclusive))
            return 0;
        const r = lab.ring.open(lab.io, 1, coalesced ? 8 : 128, coalesced ? 65_536 + 256 : 2048);
        if (r != 0)
            printf("SKIP: buffer ring: %s\n", why(r));
        else
            row(coalesced ? "ring: SENDMSG with GSO, multishot RECVMSG, GRO" : "ring: SENDMSG with GSO, multishot RECVMSG",
                () => lab.ringBatch(), lab);
    }
    printf("ok\n");
    return 0;
}
