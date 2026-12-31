#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_lent_slices"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    dependency "http-io-support" path="support"
    dflags "-preview=in" "-preview=dip1000"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * One receiving interface over three kinds of memory: a buffer the connection
 * owns, a buffer the kernel picks from a ring, and a zero-copy receive area. The
 * same consumer runs over each: slices live until the next call, and a consumer
 * that stops reading stops the sender.
 *
 * Companion to docs/research/http/zero-copy.md, whose proposal this tries. The
 * area needs `CAP_NET_ADMIN` and Linux 7.1 (`ZCRX_REG_NODEV`); elsewhere that row
 * is skipped. `run-in-vm.d` provides both.
 *
 * ---
 * ci run docs/research/http/io-experiments/lent-slices.d
 * ---
 */
module http_io_lent_slices;

import core.stdc.errno : ENOBUFS, ENOMEM, ENOSPC;
import core.stdc.stdio : printf;
import core.sys.posix.sys.socket;

import io_lab;
import sparkles.event_horizon.sys.uring;

/// Which memory the next bytes land in. The caller chooses once and never asks.
enum Landing
{
    owned,
    ring,
    area,
}

/// What one loop shares among its connections.
struct Memory
{
    Uring io;
    BufferRing ring;
    ReceiveQueue area;
}

/// The receiving half of one connection.
struct Receiver
{
    @disable this(this);

    /// The next bytes, in order; empty at the end of the stream. The slice of the
    /// call before is dead from here on. `return`, not `return scope`: the slice is
    /// tied to the receiver itself, whatever the lifetime of what it points to.
    const(ubyte)[] next() return @trusted nothrow @nogc
    {
        release();
        for (;;)
        {
            if (!_armed)
                arm();
            Cqe c;
            const some = _m.io.await(c, 2000, _landing == Landing.area);
            assert(some, "nothing arrived");
            if (!c.more)
                _armed = false;
            if (c.res < 0)
            {
                // The memory ran out, not the connection: what was given back
                // since is enough to go on.
                assert(c.res == -ENOBUFS || c.res == -ENOMEM || c.res == -ENOSPC, "receive failed");
                ++retries;
                if (_landing == Landing.area)
                {
                    zcrx_ctrl flush = {op: ZCRX_CTRL_FLUSH_RQ};
                    cast(void) _m.area.control(_m.io, flush);
                }
                continue;
            }
            if (_landing == Landing.area && !c.more)
            {
                // Zero means the byte limit was reached or the stream ended.
                if (_sinceArmed == 0)
                    return null;
                continue;
            }
            if (c.res == 0)
            {
                giveBack(c);
                return null;
            }
            _sinceArmed += c.res;
            _current = c;
            _holds = true;
            final switch (_landing)
            {
                case Landing.owned:
                    return _own[0 .. c.res];
                case Landing.ring:
                    return _m.ring.at(c.bufferId)[0 .. c.res];
                case Landing.area:
                    return _m.area.lease(c);
            }
        }
    }

    /// Ends the life of the last slice without asking for more.
    void release() @trusted nothrow @nogc
    {
        if (_holds)
            giveBack(_current);
        _holds = false;
    }

    uint retries;

private:
    void arm() @system nothrow @nogc
    {
        _armed = true;
        _sinceArmed = 0;
        if (_landing == Landing.area)
            return armZeroCopy(_m.io, _fd, _m.area.reg.zcrx_id, 1, window);
        auto e = &_m.io.next();
        if (_landing == Landing.owned)
            (*e).prepRecv(_fd, _own);
        else
            // Single shot: a connection never has more than one buffer.
            (*e).prepRecv(_fd, _m.ring.group, 0);
        e.user_data = 1;
    }

    void giveBack(in Cqe c) @system nothrow @nogc
    {
        if (_landing == Landing.ring && c.hasBuffer)
        {
            _m.ring.at(c.bufferId)[] = 0xDD; // a slice kept too long reads this
            _m.ring.give(c.bufferId);
        }
        else if (_landing == Landing.area)
            _m.area.give(c);
        else if (_landing == Landing.owned)
            _own[] = 0xDD;
    }

    enum uint window = 64 << 10;
    Memory* _m;
    int _fd;
    Landing _landing;
    ubyte[] _own;
    Cqe _current;
    bool _holds, _armed;
    uint _sinceArmed;
}

// What the compiler enforces: a slice cannot outlive the receiver.
void lifetimes(ref Receiver r) @safe
{
    static const(ubyte)[] global;
    static assert(!__traits(compiles, () @safe { global = r.next(); }));
    static assert(!__traits(compiles, () @safe { Receiver own; return own.next(); }));
    static assert(__traits(compiles, () @safe { scope bytes = r.next(); return bytes.length; }));
}

@system:

/// Reads the stream to its end, stopping once for a while in the middle.
void consume(ref Memory m, Landing landing, const(ubyte)[] data) nothrow @nogc
{
    immutable const(char)*[3] names = ["owned buffer", "buffer ring", "zero-copy area"];
    auto p = TcpPair.open();
    Receiver r;
    r._m = &m;
    r._fd = p.server;
    r._landing = landing;
    if (landing == Landing.owned)
        r._own = pages(16_384);
    size_t sent, got, slices, stalled;
    bool closed;

    void push()
    {
        while (sent < data.length)
        {
            const n = send(p.client, data.ptr + sent, data.length - sent, MSG_DONTWAIT | MSG_NOSIGNAL);
            if (n <= 0)
                return;
            sent += n;
        }
        if (!closed)
            cast(void) shutdown(p.client, SHUT_WR);
        closed = true;
    }

    for (;;)
    {
        push();
        const bytes = r.next();
        if (bytes.length == 0)
            break;
        foreach (i, b; bytes)
            assert(b == pattern(got + i));
        got += bytes.length;
        ++slices;
        if (!stalled && got > data.length / 4)
        {
            // The consumer does something else. Only the slice in hand is held.
            foreach (_; 0 .. 50)
                push();
            stalled = sent - got;
        }
    }
    assert(got == data.length && closed);
    printf("  %-16s %6zu KiB in %5zu slices, the same bytes; while it paused the sender stopped %zu KiB ahead; %u retries\n",
        names[landing], got / 1024, slices, stalled / 1024, r.retries);
    p.close();
}

/// A peer that sends one byte at a time to a connection nobody reads.
void drip(ref Memory m) nothrow @nogc
{
    foreach (multishot; [true, false])
    {
        auto p = TcpPair.open();
        auto e = &m.io.next();
        if (multishot)
            (*e).prepRecvMultishot(p.server, m.ring.group, 0);
        else
            (*e).prepRecv(p.server, m.ring.group, 0);
        e.user_data = 2;
        cast(void) m.io.submit();
        ubyte[1] one = 1;
        uint held;
        static __gshared Cqe[64] kept;
        foreach (_; 0 .. 12)
        {
            cast(void) send(p.client, one.ptr, 1, 0);
            Cqe c;
            if (m.io.await(c, 5) && c.hasBuffer)
                kept[held++] = c;
        }
        printf("  12 single bytes, never read: %s holds %u buffers of %u bytes\n",
            multishot ? "multishot".ptr : "single shot".ptr, held, m.ring.size);
        foreach (ref k; kept[0 .. held])
            m.ring.give(k.bufferId);
        p.close();
        Cqe c;
        while (m.io.await(c, 5)) {}
    }
}

int main()
{
    static __gshared Memory m;
    if (!openRing(m.io, 256, zcRing) || m.ring.open(m.io, 1, 16, 16_384) != 0)
        return 0;
    auto data = pages(4 << 20);
    printf("one consumer, three kinds of memory\n");
    consume(m, Landing.owned, data);
    consume(m, Landing.ring, data);
    const r = m.area.open(m.io, ZCRX_REG_NODEV, 0, 0, 256, 128 * 4096);
    if (r == 0)
        consume(m, Landing.area, data);
    else
        printf("  zero-copy area   SKIP: %s\n", why(r));
    drip(m);
    printf("ok\n");
    return 0;
}
