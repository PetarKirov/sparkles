/**
Tests of the vendored `io_uring` binding (`sparkles.event_horizon.sys.uring`):
one per defect fixed here, each failing on upstream's code, and one per interface
bound here that upstream lacks.

A ring is opened on the real kernel; an environment that refuses io_uring
(seccomp, the `io_uring_disabled` sysctl, a container) or a kernel without the
feature a test needs skips it.
*/
module sparkles.event_horizon.sys.uring_test;

version (unittest):
version (linux):

import core.stdc.errno : ETIME;
import core.time : MonoTime, seconds;

import sparkles.event_horizon.sys.uring;

/// Opens `io` with `entries` entries, or skips the test.
private void openRing(ref Uring io, uint entries = 8) @safe nothrow @nogc
{
    import sparkles.test_runner.skip : skipTest;
    if (io.setup(entries) < 0)
        skipTest("io_uring_setup refused (no kernel support, seccomp or io_uring_disabled)");
}

@("uring.submitAndWait.emptyQueueKeepsDeadline")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;
    Uring io;
    openRing(io);
    if (!(io.params.features & SetupFeatures.EXT_ARG))
        skipTest("no IORING_FEAT_EXT_ARG (Linux 5.11)");

    // A backstop already in the kernel, so a wait that drops its own deadline
    // completes, and fails below, instead of blocking forever.
    KernelTimespec backstop = {tv_sec: 2};
    SubmissionEntry e;
    e.prepTimeout(backstop);
    io.put(e);
    assert(io.submit() == 1);

    // The submission queue is now empty: the path that dropped `args`.
    KernelTimespec deadline = {tv_nsec: 50_000_000};
    io_uring_getevents_arg arg;
    arg.ts = (() @trusted => cast(ulong) &deadline)();

    const start = MonoTime.currTime;
    // The binding does not mark `args` `scope`; the kernel reads it only
    // during the call.
    const r = (() @trusted => io.submitAndWait(1, &arg))();
    const waited = MonoTime.currTime - start;

    assert(r == -ETIME);
    assert(io.empty, "the backstop completed: the deadline was dropped");
    assert(waited < 1.seconds);
}

@("uring.prepCancel64.cancelsByRawUserData")
@safe nothrow @nogc
unittest
{
    import core.stdc.errno : ECANCELED;

    enum ulong target = 0xDEAD_BEEF_0000_0001, canceller = 2;

    Uring io;
    openRing(io);

    KernelTimespec forever = {tv_sec: 10};
    SubmissionEntry e;
    e.prepTimeout(forever);
    e.user_data = target;
    io.put(e);

    // A raw `user_data` token, the kind event-horizon tags its operations
    // with: no variable holds it, so the by-reference `prepCancel` (which
    // cancels by the variable's address) cannot name it.
    SubmissionEntry c;
    c.prepCancel64(target);
    c.user_data = canceller;
    io.put(c);
    assert(io.submitAndWait(2) == 2);

    int cancelRes = int.min, targetRes = int.min;
    foreach (_; 0 .. 2)
    {
        if (io.front.user_data == canceller)
            cancelRes = io.front.res;
        else if (io.front.user_data == target)
            targetRes = io.front.res;
        io.popFront();
    }
    assert(cancelRes == 0);
    assert(targetRes == -ECANCELED);
}

@("uring.io_uring_query.agreesWithARing")
@system nothrow @nogc
unittest
{
    import core.stdc.errno : EBADF, EINVAL, errno;
    import std.traits : EnumMembers;
    import sparkles.test_runner.skip : skipTest;

    io_uring_query_opcode ops;
    io_uring_query_hdr hdr = {
        query_data: cast(ulong) &ops,
        query_op: IO_URING_QUERY_OPCODES,
        size: ops.sizeof,
    };
    if (io_uring_query(&hdr) < 0)
    {
        const e = errno;
        if (e == EINVAL || e == EBADF)
            skipTest("no IORING_REGISTER_QUERY (Linux 6.18)");
        assert(0, "IORING_REGISTER_QUERY failed");
    }
    assert(hdr.result == 0 && hdr.size == ops.sizeof);
    assert(ops.nr_query_opcodes > IO_URING_QUERY_OPCODES);
    assert(ops.nr_register_opcodes > RegisterOpCode.REGISTER_QUERY);

    // The ring-less answer agrees with what a ring reports: every opcode the
    // probe supports is below the count, and every feature setup returned is
    // in the mask.
    Uring io;
    openRing(io);
    assert((io.params.features & ~ops.feature_flags) == 0);
    auto probe = io.probe();
    assert(cast(bool) probe);
    foreach (op; EnumMembers!Operation)
        if (probe.isSupported(op))
            assert(op < ops.nr_request_opcodes);
}

@("uring.registerBuffers.registersEveryBuffer")
@system nothrow @nogc
unittest
{
    import core.sys.posix.unistd : close, pipe, write;

    Uring io;
    openRing(io);

    ubyte[8][3] stores;
    ubyte[][3] buffers = [stores[0][], stores[1][], stores[2][]];
    assert(io.registerBuffers(buffers[]) == 0);

    int[2] fds;
    assert(pipe(fds) == 0);
    scope (exit) { close(fds[0]); close(fds[1]); }

    // Index 1 and up existed only in the caller's array: a read into them
    // failed with `-EFAULT`.
    foreach (ushort i; 0 .. 3)
    {
        const ubyte sent = cast(ubyte) (i + 1);
        assert(write(fds[1], &sent, 1) == 1);

        SubmissionEntry e;
        e.prepReadFixed(fds[0], 0, stores[i][], i);
        io.put(e);
        assert(io.submitAndWait(1) == 1);
        assert(io.front.res == 1);
        io.popFront();
        assert(stores[i][0] == sent);
    }
    assert(io.unregisterBuffers() == 0);
}

@("uring.registerBuffers.aRefusalLeavesTheRingUsable")
@system
unittest
{
    import core.stdc.errno : EINVAL;

    Uring io;
    openRing(io);

    // More than the kernel's IORING_MAX_REG_BUFFERS (1 << 14).
    auto store = new ubyte[](8);
    auto tooMany = new ubyte[][]((1 << 14) + 1);
    tooMany[] = store;
    assert(io.registerBuffers(tooMany) == -EINVAL);
    assert(io.registerBuffers(tooMany[0 .. 2]) == 0);
}

/// Preparation only: running the operation needs a network card with a
/// zero-copy receive queue. The kernel's `io_recvzc_prep` refuses an entry
/// with an address, message flags or without the multishot flag.
@("uring.prepRecvZc.preparesWhatTheKernelRequires")
@safe nothrow @nogc
unittest
{
    SubmissionEntry e;
    e.prepRecvZc(7, 4096, MsgFlags.NONE, 3);

    assert(e.opcode == Operation.RECV_ZC);
    assert(e.fd == 7);
    assert(e.len == 4096);
    assert(e.zcrx_ifq_idx == 3);
    assert(e.ioprio == IORING_RECV_MULTISHOT);
    assert(e.msg_flags == MsgFlags.NONE);
    assert(e.addr == 0 && e.off == 0 && e.addr3 == 0);
}
