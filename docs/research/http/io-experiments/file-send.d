#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_file_send"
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
 * Four ways to put a cached file on a cleartext TCP connection: read and send,
 * `sendfile(2)`, the ring's `SPLICE` through a pipe, and a read followed by
 * `SEND_ZC`.
 *
 * Companion to docs/research/http/zero-copy.md. The file is a memfd, so no disk
 * takes part. The receiver drops the bytes without copying them (`MSG_TRUNC`).
 * Over loopback a sender's zero copy is not undone by the network, except for
 * `SEND_ZC`, which the kernel copies there; `run-in-vm.d` shows it uncopied.
 *
 * ---
 * ci run docs/research/http/io-experiments/file-send.d -b checked
 * ---
 */
module http_io_file_send;

import core.stdc.stdio : printf;
import core.sys.posix.fcntl : fcntl, O_NONBLOCK, F_SETFL;
import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;
import core.sys.posix.sys.socket;
import core.sys.posix.unistd : pipe, pread, write;

import io_lab;
import sparkles.event_horizon.sys.uring;

@system:

extern (C) private nothrow @nogc
{
    int memfd_create(const(char)* name, uint flags);
    ptrdiff_t sendfile(int to, int from, long* offset, size_t bytes);
}

enum chunk = 64 << 10;
enum F_SETPIPE_SZ = 1031;

immutable const(char)*[4] names = ["pread, send", "sendfile", "SPLICE, twice, linked", "READ_FIXED, SEND_ZC"];

struct Lab
{
    Uring io;
    TcpPair p;
    int file;
    int[2] pipe;
    ubyte[] buffer;
    size_t got;

nothrow @nogc:

    /// Takes what has arrived; true if anything had.
    bool drain()
    {
        const n = recv(p.server, null, 1 << 30, MSG_TRUNC | MSG_DONTWAIT);
        if (n > 0)
            got += n;
        return n > 0;
    }

    /// Waits for `count` final completions, draining the connection meanwhile.
    void complete(uint count)
    {
        cast(void) io.submit();
        while (count)
        {
            Cqe c;
            cast(void) drain();
            KernelTimespec ts = {tv_nsec: 20_000};
            io_uring_getevents_arg arg = {ts: cast(ulong) &ts};
            if (io.empty)
                cast(void) io.wait(1, &arg);
            while (poll(io, c))
            {
                assert(c.res >= 0 || c.notif, "a step failed");
                count -= !c.more;
            }
        }
    }

    void sendAll(int mode, size_t bytes)
    {
        got = 0;
        for (size_t at; at < bytes;)
        {
            const n = bytes - at < chunk ? bytes - at : chunk;
            final switch (mode)
            {
                case 0:
                    const r = pread(file, buffer.ptr, n, at);
                    assert(r == n);
                    for (size_t s; s < n;)
                    {
                        const w = send(p.client, buffer.ptr + s, n - s, MSG_DONTWAIT | MSG_NOSIGNAL);
                        if (w > 0)
                            s += w;
                        else
                            cast(void) drain();
                    }
                    at += n;
                    break;
                case 1:
                    long offset = at;
                    const w = sendfile(p.client, file, &offset, bytes - at); // non-blocking socket
                    if (w > 0)
                        at += w;
                    else
                        cast(void) drain();
                    break;
                case 2:
                    auto a = &io.next();
                    (*a).prepSplice(file, at, pipe[1], ulong.max, cast(uint) n, 0);
                    a.flags |= SubmissionEntryFlags.IO_LINK;
                    auto b = &io.next();
                    (*b).prepSplice(pipe[0], ulong.max, p.client, ulong.max, cast(uint) n, 0);
                    complete(2);
                    at += n;
                    break;
                case 3:
                    auto a = &io.next();
                    (*a).prepReadFixed(file, at, buffer[0 .. n], 0);
                    a.flags |= SubmissionEntryFlags.IO_LINK;
                    auto b = &io.next();
                    (*b).prepSendZcFixed(p.client, buffer[0 .. n], MsgFlags.WAITALL, 0, 0);
                    complete(2);
                    at += n;
                    break;
            }
        }
        while (got < bytes)
            cast(void) drain();
    }
}

double cpu() nothrow @nogc
{
    rusage u;
    getrusage(RUSAGE_SELF, &u);
    return (u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1e9 + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) * 1e3;
}

int main()
{
    pinHere();
    static __gshared Lab lab;
    if (!openRing(lab.io, 16, exclusive))
        return 0;
    lab.buffer = pages(chunk);
    assert(lab.io.registerBuffers(lab.buffer) == 0);
    lab.file = memfd_create("file-send", 0);
    auto content = pages(4 << 20);
    for (size_t n; n < content.length;)
        n += write(lab.file, content.ptr + n, content.length - n);
    assert(pipe(lab.pipe) == 0);
    cast(void) fcntl(lab.pipe[1], F_SETPIPE_SZ, 1 << 20);
    lab.p = TcpPair.open();
    // SPLICE and SEND_ZC wait inside the ring; the ring needs no flag for that.
    printf("%-24s %10s %14s %14s %12s\n", "one cached file".ptr, "bytes".ptr, "best us".ptr, "median us".ptr,
        "CPU us".ptr);
    foreach (size; [64 << 10, 4 << 20])
        foreach (mode; 0 .. 4)
        {
            cast(void) fcntl(lab.p.client, F_SETFL, mode == 1 ? O_NONBLOCK : 0);
            const repeat = size > (1 << 20) ? 8 : 200;
            const before = cpu();
            const t = measure(() { foreach (_; 0 .. repeat) lab.sendAll(mode, size); }, 9);
            const spent = (cpu() - before) / (9 * repeat);
            printf("%-24s %10d %14.1f %14.1f %12.1f\n", names[mode], size, t.best / repeat / 1000,
                t.median / repeat / 1000, spent / 1000);
        }
    printf("ok\n");
    return 0;
}
