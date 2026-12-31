#!/usr/bin/env dub
/+ dub.sdl:
    name "http_io_zcrx"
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
 * Zero-copy receive (`IORING_REGISTER_ZCRX_IFQ`, `IORING_OP_RECV_ZC`): who may use
 * it, what every network interface of this machine answers, and how it behaves.
 *
 * Companion to docs/research/http/zero-copy.md. Without `CAP_NET_ADMIN` in the
 * initial user namespace the program records the refusal and stops. With it, and
 * on Linux 7.1 or later, it registers a queue without a network device
 * (`ZCRX_REG_NODEV`): the kernel then copies, but the area, the refill queue, the
 * completions and the errors are the real ones, so a receiver can be tested.
 *
 * It changes no network configuration. `run-in-vm.d` runs it as root in a
 * virtual machine.
 *
 * ---
 * ci run docs/research/http/io-experiments/zcrx.d
 * ---
 */
module http_io_zcrx;

import core.stdc.errno : ENOMEM, ENOSPC, EPERM, errno;
import core.stdc.stdio : printf;
import core.sys.posix.net.if_ : if_freenameindex, if_nameindex;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.utsname : uname, utsname;
import core.sys.posix.sys.wait : waitpid;
import core.sys.posix.unistd : _exit, fork, geteuid;

import io_lab;
import sparkles.event_horizon.sys.uring;

@system:

extern (C) private nothrow @nogc int unshare(int flags);

void outcome(const(char)* what, int r) nothrow @nogc
{
    if (r < 0)
        printf("  %-52s errno %d, %s\n", what, -r, why(r));
    else
        printf("  %-52s accepted\n", what);
}

int attempt(SetupFlags setup, uint flags, uint device, uint queue)
{
    Uring io;
    const r = io.setup(8, setup);
    if (r < 0)
        return r;
    ReceiveQueue q;
    return q.open(io, flags, device, queue, 256, 256 * 4096);
}

/// The same request from a new user and network namespace, where the process
/// holds every capability the namespace can give.
int attemptInNamespace()
{
    const child = fork();
    if (child == 0)
    {
        if (unshare(0x1000_0000 | 0x4000_0000 /* CLONE_NEWUSER | CLONE_NEWNET */) != 0)
            _exit(255);
        const r = attempt(zcRing, 0, 1, 0);
        _exit(r < 0 ? -r : 0);
    }
    int status;
    waitpid(child, &status, 0);
    return -((status >> 8) & 0xFF);
}

/// Fills `fd` with the pattern from `from` until it would block or `bytes` are in.
size_t fill(int fd, const(ubyte)[] data, size_t from) nothrow @nogc
{
    size_t n = from;
    while (n < data.length)
    {
        const r = send(fd, data.ptr + n, data.length - n, MSG_DONTWAIT | MSG_NOSIGNAL);
        if (r <= 0)
            break;
        n += r;
    }
    return n;
}

/// Receives all of `data`, each buffer given back at once, and submits again
/// whenever the kernel ends the receive.
void transfer(ref Uring io, ref ReceiveQueue q, const(ubyte)[] data)
{
    auto p = TcpPair.open();
    armZeroCopy(io, p.server, q.reg.zcrx_id, 1);
    size_t sent, got;
    uint completions, submissions = 1, noCompletion, noBuffer;
    int smallest = int.max, largest;
    while (got < data.length)
    {
        sent = fill(p.client, data, sent);
        Cqe c;
        if (!io.await(c, 500, true))
            break;
        do
        {
            if (!c.more)
            {
                if (c.res != -ENOSPC && c.res != -ENOMEM)
                    return outcome("the receive ended", c.res);
                noCompletion += c.res == -ENOSPC;
                noBuffer += c.res == -ENOMEM;
                if (c.res == -ENOMEM)
                {
                    zcrx_ctrl flush = {op: ZCRX_CTRL_FLUSH_RQ};
                    cast(void) q.control(io, flush);
                }
                armZeroCopy(io, p.server, q.reg.zcrx_id, 1);
                ++submissions;
                continue;
            }
            const bytes = q.lease(c);
            foreach (i, b; bytes)
                assert(b == pattern(got + i));
            got += bytes.length;
            smallest = c.res < smallest ? c.res : smallest;
            largest = c.res > largest ? c.res : largest;
            ++completions;
            q.give(c);
        }
        while (poll(io, c, true));
    }
    assert(got == data.length);
    printf("  %zu KiB, every byte checked: %u submissions, %u completions of %d to %d bytes\n", got / 1024, submissions,
        completions, smallest, largest);
    printf("    ended by a full completion queue %u times, by an empty area %u times\n", noCompletion, noBuffer);
    p.close();
    drain(io, q);
}

/// Takes what is left of an ended connection.
void drain(ref Uring io, ref ReceiveQueue q)
{
    Cqe c;
    while (io.await(c, 20, true))
        if (c.res > 0 && c.more)
        {
            cast(void) q.lease(c);
            q.give(c);
        }
}

/// The application keeps every buffer. What ends the receive, and is a byte lost?
void stopReturning(ref Uring io, ref ReceiveQueue q, ubyte[] data)
{
    auto p = TcpPair.open();
    static __gshared Cqe[4096] kept;
    size_t n, got, sent;
    armZeroCopy(io, p.server, q.reg.zcrx_id, 2);
    Cqe c;
    for (;;)
    {
        sent = fill(p.client, data, sent);
        if (!io.await(c, 200, true) || !c.more)
            break;
        const bytes = q.lease(c);
        foreach (i, b; bytes)
            assert(b == pattern(got + i));
        got += bytes.length;
        kept[n++] = c;
    }
    printf("  keeping all buffers: %zu completions, %zu KiB, then %s\n", n, got / 1024,
        c.res < 0 ? why(c.res) : "silence".ptr);
    foreach (ref k; kept[0 .. n])
        q.give(k);
    printf("  gave %zu back: %u not yet read by the kernel\n", n, q.unread);
    armZeroCopy(io, p.server, q.reg.zcrx_id, 3);
    while (got < data.length)
    {
        sent = fill(p.client, data, sent);
        if (!io.await(c, 300, true) || !c.more)
        {
            printf("  the second receive ended at %zu KiB: %s\n", got / 1024, c.res < 0 ? why(c.res) : "silence".ptr);
            zcrx_ctrl flush = {op: ZCRX_CTRL_FLUSH_RQ};
            const r = q.control(io, flush);
            printf("  after an explicit flush (%s): %u not yet read\n", r < 0 ? why(r) : "ok".ptr, q.unread);
            if (r < 0)
                break;
            armZeroCopy(io, p.server, q.reg.zcrx_id, 3);
            continue;
        }
        const bytes = q.lease(c);
        foreach (i, b; bytes)
            assert(b == pattern(got + i));
        got += bytes.length;
        q.give(c);
    }
    printf("  resumed: %zu of %zu KiB arrived, in order and intact\n", got / 1024, data.length / 1024);
    p.close();
    drain(io, q);
}

/// Head by an ordinary receive, body by zero copy, on one connection; then the
/// ends a receive can have.
void mixAndEnd(ref Uring io, ref ReceiveQueue q, ubyte[] data)
{
    auto p = TcpPair.open();
    ubyte[100] head;
    cast(void) fill(p.client, data[0 .. 20_000], 0);
    const h = recv(p.server, head.ptr, head.length, 0);
    assert(h == 100 && head[99] == pattern(99));
    armZeroCopy(io, p.server, q.reg.zcrx_id, 4, 10_000);
    size_t got = 100;
    Cqe c;
    while (io.await(c, 200, true) && c.more)
    {
        foreach (i, b; q.lease(c))
            assert(b == pattern(got + i));
        got += c.res;
        q.give(c);
    }
    printf("  recv of 100 bytes, then RECV_ZC with len = 10000: stopped at %zu, final completion %d\n", got, c.res);
    const rest = recv(p.server, data.ptr + 32_768, 32_768, 0);
    printf("  recv takes over again: %lld bytes left\n", cast(long) rest);

    armZeroCopy(io, p.server, q.reg.zcrx_id, 5);
    cast(void) io.submit();
    io.next().prepCancel64(5).user_data = 6;
    while (io.await(c, 100, true))
        if (c.tag == 5)
            printf("  cancelled while idle: %s\n", why(c.res));
    armZeroCopy(io, p.server, q.reg.zcrx_id, 7);
    cast(void) io.submit();
    closeFd(p.client);
    while (io.await(c, 100, true))
        printf("  the peer closed: res %d%s\n", c.res, c.more ? ", more to come".ptr : ", final".ptr);
    closeFd(p.server);
}

void refusals(ref Uring io, ref ReceiveQueue q, ubyte[] data)
{
    Cqe c;
    int one(int fd, bool multishot = true)
    {
        armZeroCopy(io, fd, q.reg.zcrx_id, 8, 0, multishot);
        if (!io.await(c, 50, true))
        {
            io.next().prepCancel64(8).user_data = 9;
            while (io.await(c, 50, true)) {}
            return 0;
        }
        return c.res;
    }

    auto p = TcpPair.open();
    outcome("RECV_ZC, single shot", one(p.server, false));
    const u = socket(AF_INET, SOCK_DGRAM, 0);
    cast(void) bindLoopback(u);
    outcome("RECV_ZC on a UDP socket", one(u));
    closeFd(u);
    if (setsockopt(p.server, 6, 31 /* TCP_ULP */, "tls".ptr, 3) != 0)
    {
        printf("  kernel TLS: SKIP, no tls module\n");
        p.close();
        return;
    }
    outcome("RECV_ZC with the TLS layer attached, no keys yet", one(p.server));
    ubyte[40] keys = 1; // struct tls12_crypto_info_aes_gcm_128
    *cast(ushort*) keys.ptr = 0x0304;
    *cast(ushort*) (keys.ptr + 2) = 51;
    if (setsockopt(p.server, 282, 1 /* TLS_TX */, keys.ptr, keys.length) != 0)
        printf("  TLS_TX refused: %s\n", why(errno));
    outcome("RECV_ZC with TLS_TX set", one(p.server));
    if (setsockopt(p.server, 282, 2 /* TLS_RX */, keys.ptr, keys.length) != 0)
        printf("  TLS_RX refused: %s\n", why(errno));
    outcome("RECV_ZC with TLS_RX set", one(p.server));
    p.close();
}

/// One area, two rings: export from the first, import into the second.
void share(ref Uring io, ref ReceiveQueue q, ubyte[] data)
{
    zcrx_ctrl ctl = {op: ZCRX_CTRL_EXPORT};
    const r = q.control(io, ctl);
    if (r < 0)
        return outcome("export the queue", r);
    Uring second;
    if (!openRing(second, 32, zcRing))
        return;
    io_uring_zcrx_ifq_reg import_ = {if_idx: ctl.zc_export.zcrx_fd, flags: ZCRX_REG_IMPORT};
    const i = second.registerIfq(import_);
    outcome("import it into a second ring", i);
    if (i < 0)
        return;
    auto p = TcpPair.open();
    cast(void) fill(p.client, data[0 .. 8192], 0);
    armZeroCopy(second, p.server, import_.zcrx_id, 1);
    size_t got;
    Cqe c;
    while (got < 8192 && second.await(c, 200, true) && c.more)
    {
        foreach (k, b; q.lease(c))
            assert(b == pattern(got + k));
        got += c.res;
        q.give(c);
    }
    printf("  the second ring received %zu bytes into the shared area\n", got);
    p.close();
}

int main()
{
    utsname u;
    uname(&u);
    printf("Linux %s, effective user %u\n", u.release.ptr, geteuid());
    {
        Uring io;
        if (!openRing(io, 8, zcRing))
            return 0;
        if (!io.probe.isSupported(Operation.RECV_ZC))
        {
            printf("SKIP: no IORING_OP_RECV_ZC (Linux 6.15, CONFIG_IO_URING_ZCRX)\n");
            return 0;
        }
    }

    printf("registration, interface 1, queue 0\n");
    outcome("ring without DEFER_TASKRUN", attempt(SetupFlags.SINGLE_ISSUER | SetupFlags.CQE32, 0, 1, 0));
    outcome("ring with 16-byte completions", attempt(exclusive, 0, 1, 0));
    const r = attempt(zcRing, 0, 1, 0);
    outcome("ring set up as required", r);
    outcome("the same as root of a new user namespace", attemptInNamespace());
    if (r == -EPERM)
    {
        printf("the capability check comes first and asks the initial user namespace\n");
        printf("SKIP: the rest needs CAP_NET_ADMIN\nok\n");
        return 0;
    }

    printf("every interface, queue 0\n");
    auto names = if_nameindex();
    for (auto n = names; n !is null && n.if_index != 0; ++n)
        outcome(n.if_name, attempt(zcRing, 0, n.if_index, 0));
    if_freenameindex(names);

    Uring io;
    if (!openRing(io, 2048, zcRing))
        return 0;
    ReceiveQueue q;
    printf("without a network device (ZCRX_REG_NODEV)\n");
    const nodev = q.open(io, ZCRX_REG_NODEV, 0, 0, 256, 128 * 4096);
    outcome("256 refill entries, an area of 128 pages", nodev);
    if (nodev < 0)
    {
        printf("SKIP: the transfers need Linux 7.1\nok\n");
        return 0;
    }
    auto data = pages(4 << 20);
    transfer(io, q, data);
    {
        Uring small;
        ReceiveQueue own;
        if (openRing(small, 16, zcRing) && own.open(small, ZCRX_REG_NODEV, 0, 0, 256, 128 * 4096) == 0)
        {
            printf("  the same with room for 32 completions\n");
            transfer(small, own, data);
        }
    }
    stopReturning(io, q, data[0 .. 2 << 20]);
    mixAndEnd(io, q, data);
    refusals(io, q, data);
    share(io, q, data);
    assert(q.held == 0);
    printf("ok\n");
    return 0;
}
