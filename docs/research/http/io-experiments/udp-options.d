#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_udp_options"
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
 * The socket options and control messages QUIC needs from a Linux UDP socket,
 * each tried once and its answer printed: ECN, local address, path MTU probing,
 * the limits of segmentation offload, connection-ID steering, errors on connected
 * sockets, send times, and the receive queue's size.
 *
 * Companion to docs/research/http/udp-io.md. Needs no privilege. The parts that
 * want a small MTU run in a network namespace of their own, whose loopback
 * belongs to this process alone.
 *
 * ---
 * ci run docs/research/http/io-experiments/udp-options.d
 * ---
 */
module http_io_udp_options;

import core.stdc.errno : errno;
import core.stdc.stdio : printf;
import core.stdc.string : memcpy, strcpy;
import core.sys.posix.arpa.inet : htonl;
import core.sys.posix.netinet.in_ : INADDR_ANY, sockaddr_in;
import core.sys.posix.poll : poll, pollfd, POLLIN;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.uio : iovec;
import core.sys.posix.sys.wait : waitpid;
import core.sys.posix.unistd : _exit, fork;
import core.time : MonoTime;

import io_lab;
import sparkles.event_horizon.sys.uring;

@system:

enum SOL_IP = 0, SOL_UDP = 17;
enum IP_TOS = 1, IP_PKTINFO = 8, IP_MTU_DISCOVER = 10, IP_RECVTOS = 13;
enum SO_REUSEPORT = 15, SO_RXQ_OVFL = 40, SO_ATTACH_REUSEPORT_CBPF = 51, SO_TXTIME = 61;
enum UDP_SEGMENT = 103, UDP_GRO = 104;

struct in_pktinfo
{
    int ifindex;
    uint spec_dst, addr;
}

struct sock_filter
{
    ushort code;
    ubyte jt, jf;
    uint k;
}

struct sock_fprog
{
    ushort len;
    sock_filter* filter;
}

extern (C) private nothrow @nogc int unshare(int flags);

/// One datagram, up to 64 bytes of control, sent or received.
struct Message
{
    align(8) ubyte[128] control;
    msghdr m;
    iovec piece;
    sockaddr_in name;

nothrow @nogc:

    ref Message to(in sockaddr_in a) return
    {
        name = a;
        m.msg_name = &name;
        m.msg_namelen = name.sizeof;
        return this;
    }

    ref Message with_(T)(int level, int type, T value) return
    {
        m.msg_control = control.ptr;
        const at = m.msg_controllen;
        m.msg_controllen = at + CMSG_SPACE(T.sizeof);
        auto c = cast(cmsghdr*) (control.ptr + at);
        c.cmsg_level = level;
        c.cmsg_type = type;
        c.cmsg_len = CMSG_LEN(T.sizeof);
        memcpy(CMSG_DATA(c), &value, T.sizeof);
        return this;
    }

    int send(int fd, ubyte[] bytes)
    {
        piece = iovec(bytes.ptr, bytes.length);
        m.msg_iov = &piece;
        m.msg_iovlen = 1;
        const r = sendmsg(fd, &m, 0);
        return r < 0 ? -errno : cast(int) r;
    }

    int recv(int fd, ubyte[] bytes, int flags = 0)
    {
        piece = iovec(bytes.ptr, bytes.length);
        m = msghdr.init;
        m.msg_iov = &piece;
        m.msg_iovlen = 1;
        m.msg_name = &name;
        m.msg_namelen = name.sizeof;
        m.msg_control = control.ptr;
        m.msg_controllen = control.sizeof;
        const r = recvmsg(fd, &m, flags);
        return r < 0 ? -errno : cast(int) r;
    }

    /// The control message of a type, or `none`.
    T find(T)(int level, int type, T none)
    {
        for (auto c = CMSG_FIRSTHDR(&m); c !is null; c = CMSG_NXTHDR(&m, c))
            if (c.cmsg_level == level && c.cmsg_type == type)
                return *cast(T*) CMSG_DATA(c);
        return none;
    }
}

const(char)* said(int r) nothrow @nogc => r < 0 ? why(r) : "sent";

struct Pair
{
    int tx, rx;
    sockaddr_in to;

    static Pair open(bool connected = true) nothrow @nogc
    {
        Pair p;
        p.tx = socket(AF_INET, SOCK_DGRAM, 0);
        p.rx = socket(AF_INET, SOCK_DGRAM, 0);
        p.to = bindLoopback(p.rx);
        if (connected)
            cast(void) connect(p.tx, cast(sockaddr*) &p.to, p.to.sizeof);
        return p;
    }

    void close() nothrow @nogc
    {
        closeFd(tx);
        closeFd(rx);
    }
}

void congestionMarks(ubyte[] data)
{
    auto p = Pair.open();
    setInt(p.rx, SOL_IP, IP_RECVTOS, 1);
    printf("ECN:");
    foreach (mark; [0, 1, 2, 3])
    {
        Message s, r;
        const sent = s.with_!int(SOL_IP, IP_TOS, mark).send(p.tx, data[0 .. 100]);
        cast(void) r.recv(p.rx, data[0 .. 2000]);
        printf(" mark %d %s, seen as %d;", mark, said(sent), r.find!ubyte(SOL_IP, IP_TOS, 255));
    }
    printf(" the control message holds an int when sent, a byte when received\n");
    p.close();
}

void localAddress(ubyte[] data)
{
    const rx = socket(AF_INET, SOCK_DGRAM, 0), tx = socket(AF_INET, SOCK_DGRAM, 0);
    sockaddr_in any;
    any.sin_family = AF_INET;
    any.sin_addr.s_addr = htonl(INADDR_ANY);
    cast(void) bind(rx, cast(sockaddr*) &any, any.sizeof);
    socklen_t len = any.sizeof;
    getsockname(rx, cast(sockaddr*) &any, &len);
    setInt(rx, SOL_IP, IP_PKTINFO, 1);
    auto to = loopback(any.sin_port);
    to.sin_addr.s_addr = htonl(0x7F00_0009); // 127.0.0.9
    Message ask, got, reply, back;
    cast(void) ask.to(to).send(tx, data[0 .. 10]);
    cast(void) got.recv(rx, data[0 .. 100]);
    const at = got.find!in_pktinfo(SOL_IP, IP_PKTINFO, in_pktinfo.init);
    printf("local address: sent to 127.0.0.9 on a wildcard socket, IP_PKTINFO says 127.0.0.%u, interface %d\n",
        at.addr >> 24, at.ifindex);
    in_pktinfo source = {spec_dst: at.addr};
    cast(void) reply.to(got.name).with_(SOL_IP, IP_PKTINFO, source).send(rx, data[0 .. 10]);
    cast(void) back.recv(tx, data[0 .. 100]);
    printf("  a reply with that address as its source comes from 127.0.0.%u;", back.name.sin_addr.s_addr >> 24);
    Message plain;
    cast(void) plain.to(got.name).send(rx, data[0 .. 10]);
    cast(void) back.recv(tx, data[0 .. 100]);
    printf(" a plain reply from 127.0.0.%u\n", back.name.sin_addr.s_addr >> 24);
    closeFd(rx);
    closeFd(tx);
}

void segments(ubyte[] data)
{
    auto p = Pair.open();
    printf("GSO, segments of 100 bytes:");
    foreach (n; [2, 64, 65, 128, 129])
    {
        Message m;
        printf(" %d %s;", n, said(m.with_!ushort(SOL_UDP, UDP_SEGMENT, 100).send(p.tx, data[0 .. n * 100])));
    }
    Message big;
    printf(" 65536 bytes %s\n", said(big.with_!ushort(SOL_UDP, UDP_SEGMENT, 1200).send(p.tx, data[0 .. 65_536])));
    p.close();
}

/// GRO joins only what one send split, or what a card joins; the last may be short.
void coalescing(ubyte[] data)
{
    auto p = Pair.open();
    setInt(p.rx, SOL_UDP, UDP_GRO, 1);
    foreach (i; 0 .. 2)
    {
        Message m;
        cast(void) m.with_!ushort(SOL_UDP, UDP_SEGMENT, 1200).send(p.tx, data[0 .. 3000]);
    }
    cast(void) send(p.tx, data.ptr, 1200, 0);
    printf("GRO: two sends of 1200 + 1200 + 600 and one of 1200 arrive as");
    foreach (i; 0 .. 3)
    {
        Message r;
        const n = r.recv(p.rx, data[0 .. 65_536], MSG_DONTWAIT);
        printf(" %d (segment %d);", n, r.find!int(SOL_UDP, UDP_GRO, 0));
    }
    printf("\n");
    Message small;
    Message s;
    cast(void) s.with_!ushort(SOL_UDP, UDP_SEGMENT, 1200).send(p.tx, data[0 .. 12_000]);
    const n = small.recv(p.rx, data[0 .. 2048]);
    printf("  a 2048-byte buffer under GRO gets %d of 12000 bytes, truncated %d; the rest is lost\n", n,
        (small.m.msg_flags & MSG_TRUNC) != 0);
    p.close();
}

/// Runs in a namespace whose loopback has an MTU of 1500.
void pathMtu(ubyte[] data)
{
    const child = fork();
    if (child == 0)
    {
        if (unshare(0x1000_0000 | 0x4000_0000 /* CLONE_NEWUSER | CLONE_NEWNET */) != 0)
        {
            printf("path MTU: SKIP, no unprivileged namespaces\n");
            fflushAll();
            _exit(0);
        }
        struct Request
        {
            char[16] name = 0;
            union
            {
                int number;
                short flags;
                ubyte[24] room;
            }
        }

        const s = socket(AF_INET, SOCK_DGRAM, 0);
        Request r;
        strcpy(r.name.ptr, "lo");
        r.number = 1500;
        const mtu = ioctl(s, 0x8922 /* SIOCSIFMTU */, &r);
        r.number = 0;
        r.flags = 1; // IFF_UP
        const up = ioctl(s, 0x8914 /* SIOCSIFFLAGS */, &r);
        assert(mtu == 0 && up == 0);
        printf("path MTU, an interface of 1500 bytes (1472 of payload):\n");
        immutable const(char)*[4] names = ["DONT", "WANT", "DO", "PROBE"];
        foreach (int mode; [1, 2, 3])
        {
            auto p = Pair.open();
            setInt(p.tx, SOL_IP, IP_MTU_DISCOVER, mode);
            Message a, b, c, d;
            printf("  IP_PMTUDISC_%-6s 1472 %s; 1473 %s; GSO segments of 1472 %s; of 1473 %s\n", names[mode],
                said(a.send(p.tx, data[0 .. 1472])), said(b.send(p.tx, data[0 .. 1473])),
                said(c.with_!ushort(SOL_UDP, UDP_SEGMENT, 1472).send(p.tx, data[0 .. 14_720])),
                said(d.with_!ushort(SOL_UDP, UDP_SEGMENT, 1473).send(p.tx, data[0 .. 14_730])));
            p.close();
        }
        fflushAll();
        _exit(0);
    }
    int status;
    waitpid(child, &status, 0);
}

void fflushAll() nothrow @nogc
{
    import core.stdc.stdio : fflush;

    fflush(null);
}

/// Four sockets on one port; the program picks by the second payload byte, where
/// a server that chose its own connection IDs would have put the worker number.
void steering(ubyte[] data)
{
    int[4] workers;
    sockaddr_in at;
    foreach (i, ref w; workers)
    {
        w = socket(AF_INET, SOCK_DGRAM, 0);
        setInt(w, SOL_SOCKET, SO_REUSEPORT, 1);
        if (i == 0)
            at = bindLoopback(w);
        else
        {
            const r = bind(w, cast(sockaddr*) &at, at.sizeof);
            assert(r == 0);
        }
    }
    sock_filter[3] code = [
        {code: 0x30, k: 1}, // A = payload[1]
        {code: 0x54, k: 3}, // A &= 3
        {code: 0x16}, // return A
    ];
    sock_fprog program = {len: code.length, filter: code.ptr};
    const r = setsockopt(workers[0], SOL_SOCKET, SO_ATTACH_REUSEPORT_CBPF, &program, program.sizeof);
    printf("steering: a classic BPF program on a reuse-port group, without privilege: %s\n",
        r == 0 ? "accepted".ptr : why(errno));
    uint right, spread;
    foreach (i; 0 .. 256)
    {
        // A new source port each time: what the kernel's own hash would follow.
        const tx = socket(AF_INET, SOCK_DGRAM, 0);
        ubyte[2] packet = [cast(ubyte) 0x40, cast(ubyte) i];
        cast(void) sendto(tx, packet.ptr, 2, 0, cast(sockaddr*) &at, at.sizeof);
        closeFd(tx);
        foreach (w, fd; workers)
            if (recv(fd, packet.ptr, 2, MSG_DONTWAIT) == 2)
            {
                right += w == (i & 3);
                spread |= 1 << w;
            }
    }
    printf("  %u of 256 datagrams from 256 source ports reached the socket the byte names\n", right);
    foreach (w; workers)
        closeFd(w);
}

void refused(ubyte[] data)
{
    printf("a port nobody has open:");
    foreach (connected; [false, true])
    {
        auto p = Pair.open(connected);
        closeFd(p.rx);
        Message m;
        const first = connected ? m.send(p.tx, data[0 .. 10]) : m.to(p.to).send(p.tx, data[0 .. 10]);
        pollfd ready = {fd: p.tx, events: POLLIN};
        cast(void) poll(&ready, 1, 20);
        const r = recv(p.tx, data.ptr, 10, MSG_DONTWAIT);
        printf(" %s: %s, then %s;", connected ? "connected".ptr : "unconnected".ptr, said(first),
            r < 0 ? why(errno) : "data".ptr);
        closeFd(p.tx);
    }
    printf("\n");
}

void sendTime(ubyte[] data)
{
    auto p = Pair.open();
    struct Clock
    {
        int id;
        uint flags;
    }

    Clock clock = {id: 1 /* CLOCK_MONOTONIC */};
    const r = setsockopt(p.tx, SOL_SOCKET, SO_TXTIME, &clock, clock.sizeof);
    Message m;
    const start = MonoTime.currTime;
    ulong due = start.ticks + 20_000_000; // ticks are nanoseconds of CLOCK_MONOTONIC
    const sent = m.with_!ulong(SOL_SOCKET, SO_TXTIME, due).send(p.tx, data[0 .. 1200]);
    cast(void) recv(p.rx, data.ptr, 1200, 0);
    printf("SO_TXTIME: option %s; a datagram due in 20 ms was %s and arrived after %lld us: loopback has no fq queue\n",
        r == 0 ? "accepted".ptr : why(errno), said(sent), (MonoTime.currTime - start).total!"usecs");
    p.close();
}

void queueDepth(ubyte[] data)
{
    printf("receive queue:");
    foreach (offload; [false, true])
    {
        auto p = Pair.open();
        int bytes;
        socklen_t len = int.sizeof;
        getsockopt(p.rx, SOL_SOCKET, SO_RCVBUF, &bytes, &len);
        setInt(p.rx, SOL_SOCKET, SO_RXQ_OVFL, 1);
        if (offload)
            setInt(p.rx, SOL_UDP, UDP_GRO, 1);
        foreach (i; 0 .. 40)
        {
            Message m;
            cast(void) m.with_!ushort(SOL_UDP, UDP_SEGMENT, 1200).send(p.tx, data[0 .. 54 * 1200]);
        }
        size_t got;
        uint dropped;
        Message r;
        for (int n; (n = r.recv(p.rx, data[0 .. 65_536], MSG_DONTWAIT)) > 0;)
            got += n;
        // The counter travels with the next datagram that does arrive.
        cast(void) send(p.tx, data.ptr, 10, 0);
        cast(void) r.recv(p.rx, data[0 .. 100]);
        dropped = r.find!uint(SOL_SOCKET, SO_RXQ_OVFL, 0);
        printf(" %s: the default %d bytes held %zu of 2160 datagrams, %u drops counted;", offload ? "GRO".ptr
            : "plain".ptr, bytes, got / 1200, dropped);
        p.close();
    }
    printf("\n");
}

/// The ring reports a cut datagram only through the message header.
void truncation(ubyte[] data)
{
    Uring io;
    if (!openRing(io, 8, exclusive))
        return;
    auto p = Pair.open();
    cast(void) send(p.tx, data.ptr, 1200, 0);
    iovec piece = {data.ptr, 500};
    msghdr m = {msg_iov: &piece, msg_iovlen: 1};
    auto e = &io.next();
    (*e).prepRecvMsg(p.rx, m);
    Cqe c;
    cast(void) io.await(c);
    printf("a 1200-byte datagram into 500 bytes through the ring: result %d, MSG_TRUNC in the header %d\n", c.res,
        (m.msg_flags & MSG_TRUNC) != 0);
    p.close();
}

int main()
{
    auto data = pages(1 << 17);
    congestionMarks(data);
    localAddress(data);
    segments(data);
    coalescing(data);
    fflushAll();
    pathMtu(data);
    steering(data);
    refused(data);
    sendTime(data);
    queueDepth(data);
    truncation(data);
    printf("ok\n");
    return 0;
}
