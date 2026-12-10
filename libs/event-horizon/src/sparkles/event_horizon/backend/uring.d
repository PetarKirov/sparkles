/**
The reference backend: `io_uring` via the vendored `during` binding,
sparkles.event_horizon.sys.uring (SPEC §3.5).

Lowering is a statically dispatched overload set: each `trySubmit(op, token)`
fills the next SQE via the matching `prep` helper and sets
`user_data = token.raw`. The M2 surface covers ring setup with operating-mode
negotiation, the capability probe on the real ring, the NOP round-trip, and
deadline waits via `EXT_ARG` inline timespecs; buffer-carrying lowering lands
with the callback tier (M3).
*/
module sparkles.event_horizon.backend.uring;

// io_uring is Linux-only — and OFF on Android, where the app seccomp policy
// denies io_uring_setup: the Android triple takes the kqueue-over-libkqueue
// peer backend instead (backend.select), and the binding never enters its build.
//
// The `libkqueue` configuration is the same exclusion for the same reason: it
// selects the kqueue peer on Linux so the stack can be tested without a Mac,
// and `backend.probe` already drops the uring-only helpers this module calls
// (`kernelVersion`, `buildUringCaps`) under that version. The three-way gate
// here has to match probe's, or this module compiles against symbols that are
// correctly absent.
version (EventHorizonLibkqueue)
{
}
else version (Android)
{
}
else version (linux)  :

import sparkles.event_horizon.sys.uring : AcceptFlags, CQE_BUFFER_SHIFT, CQEFlags, FsyncFlags,
    FUTEX2_PRIVATE, FUTEX2_SIZE_U32, FUTEX_BITSET_MATCH_ANY,
    MsgFlags,
    SetupFlags, SubmissionEntry, SubmissionEntryFlags, TimeoutFlags, Uring, futex_waitv,
    io_uring_getevents_arg,
    prepAccept, prepCancel64, prepClose, prepConnect, prepFsync, prepFutexWait, prepFutexWaitv, prepFutexWake,
    prepLinkTimeout, prepMultishotAccept, prepNop,
    prepMkdirat, prepOpenat, prepPollAdd, prepPollMultishot, prepRead, prepReadFixed,
    prepReadMultishot,
    prepRecv, prepRecvMsg, prepRenameat, prepSend,
    prepSendMsg, prepStatx, prepSymlinkat, prepTimeout, prepUnlinkat, prepWaitid, prepWrite,
    prepWriteFixed,
    setup;
import sparkles.event_horizon.sys.uring : DuringTimespec = KernelTimespec, DuringPollEvents = PollEvents;

import sparkles.event_horizon.backend.concept : BackendConfig, RawCompletion, WakeTarget;
import sparkles.event_horizon.backend.probe;
import sparkles.event_horizon.errors;
import sparkles.event_horizon.op : CompletionFlags, FutexDeadline, FutexWaitvEntry,
    KernelTimespec, OpAccept, OpAcceptMultishot, OpClass, OpClose, OpConnect, OpFsync,
    OpFutexWait, OpFutexWaitv, OpFutexWake, OpMkdirAt, OpNop, OpOpenAt, OpOpenAt2, OpPollAdd,
    OpRead,
    OpReadMultishot, OpRecv, OpRecvFrom, OpRecvSelect, OpRenameAt, OpSend, OpSendTo, OpSlot,
    OpStatx,
    OpSymlinkAt, OpUnlinkAt,
    OpTimeout, OpToken, OpWaitid, OpWrite, SockAddr;

import core.stdc.errno : ENOMEM, errno, ETIME;
import core.sys.linux.sys.prctl : prctl;
import core.sys.posix.unistd : _SC_NPROCESSORS_ONLN, sysconf;

/// One `io_uring` ring plus its negotiated capabilities. Thread-affine and
/// non-copyable (`SINGLE_ISSUER` made structural, SPEC §5.1).
struct UringBackend
{
    enum bool terminalCancelCompletions = true;

    @disable this(this);

    /**
    Sets up the ring: negotiates the operating mode per
    `cfg.mode`/`cfg.modePolicy`, verifies the kernel floor, and probes
    capabilities on the real ring (one setup, not two).

    Linux hard-error semantics (SPEC §3.4): no epoll fallback — a host
    without a working `io_uring` gets `ioError(stage: setup)`; a pre-6.1
    kernel or a rejected exact mode gets `ioError(stage: probe)`.

    It also pins the process's futex hash, process-wide, before the waker's
    in-ring `FUTEX_WAIT` can be queued (SPEC §5.6, $(LREF pinFutexHash)).
    */
    IoResult!void open(in BackendConfig cfg) @safe nothrow @nogc
    {
        if (!kernelVersion().atLeast(kernelFloor.major, kernelFloor.minor))
        {
            // Distinguish "no io_uring at all" from "kernel too old".
            Uring probeRing;
            const probeRet = probeRing.setup(8);
            if (probeRet < 0)
                return ioErr!void(-probeRet, OpKind.none, IoErrorStage.setup,
                    "io_uring unavailable");
            return ioErr!void(0, OpKind.none, IoErrorStage.probe,
                "kernel below the 6.1 baseline");
        }
        auto pinned = pinFutexHash();
        if (pinned.hasError)
            return pinned;

        const requested = cast(LoopMode) cfg.mode;
        auto ret = setupMode(requested, cfg.sqEntries);
        LoopMode negotiated = requested;
        if (ret < 0 && cast(ModePolicy) cfg.modePolicy == ModePolicy.bestAvailable
            && requested == LoopMode.exclusive)
        {
            negotiated = LoopMode.cooperative;
            ret = setupMode(negotiated, cfg.sqEntries);
        }
        if (ret < 0)
        {
            // A floor kernel accepts both modes; reaching this means the
            // ring itself is unavailable (seccomp/sysctl lockdown).
            const stage = ret == -22 /* EINVAL */ ? IoErrorStage.probe : IoErrorStage.setup;
            return ioErr!void(-ret, OpKind.none, stage,
                "io_uring setup rejected");
        }

        const exclusive = negotiated == LoopMode.exclusive;
        _caps = buildUringCaps(_io, negotiated, exclusive, exclusive, true, cfg.hiddenOps);
        return ioOk();
    }

    /// Releases the ring (the binding's `Uring` handle is RAII/refcounted).
    void close() @safe nothrow @nogc
    {
        _io = Uring.init;
        _wakeTokenRaw = 0;
        _wakeWaitInFlight = false;
        _wakeWord = 0;
        _wakeExpected = 0;
    }

    /// The capability surface negotiated by `open`.
    ref const(BackendCaps) caps() const return @safe pure nothrow @nogc
        => _caps;

    // ── lowering overload set (SPEC §3.5) ───────────────────────────────
    // Every overload returns `false` when the submission queue is full (the
    // loop owns the flush-and-retry policy, SPEC §5.2). The loop has already
    // moved owned buffers into `slot.pinned` and address/timespec operands
    // into `slot.operands` — the SQE points only at slot-stable memory.

    /**
    Whether $(LREF nativeWaker) can arm: the in-ring `FUTEX_WAIT` exists from
    Linux 6.7 (`caps.futexOps`). Below that the loop uses the eventfd waker;
    an unsupported `FUTEX_WAIT` would complete at once and re-arm forever.
    */
    bool nativeWakeUsable() const @safe pure nothrow @nogc => _caps.futexOps;

    /**
    Persistent in-ring `FUTEX_WAIT` bound to `token` (O29, SPEC §5.6).
    `Waker.wake` increments the word and issues a process-private
    `FUTEX_WAKE` — thread-safe, coalescing, no payload. The loop's native
    dispatch has nothing to do: the wait is re-armed expecting the word as
    `reap` read it on consuming the completion, in `reap` or, when the
    submission queue had no room there, at the next `flush` or
    `submitAndWait`. A wake that lands in between has moved the word, so the
    re-armed wait completes at once instead of absorbing it.
    */
    WakeTarget nativeWaker(OpToken token) @trusted nothrow @nogc
    in (nativeWakeUsable, "the in-ring FUTEX_WAIT needs the futex operations (Linux 6.7)")
    {
        if (_wakeTokenRaw != 0)
        {
            WakeTarget w;
            w.futex = cast(shared(uint)*) &_wakeWord;
            return w;
        }
        _wakeTokenRaw = token.raw;
        _wakeExpected = _wakeWord;
        if (!submitFutexWait())
        {
            _wakeTokenRaw = 0;
            return WakeTarget.init;
        }
        WakeTarget w;
        w.futex = cast(shared(uint)*) &_wakeWord;
        return w;
    }

    /// Lowers a NOP.
    bool trySubmit(in OpNop, OpToken token, ref OpSlot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, ulong ud) {
            e.prepNop();
            e.user_data = ud;
        })(token.raw);
        return true;
    }

    /// Lowers a positioned read into the pinned buffer's full capacity;
    /// a registered buffer automatically selects `READ_FIXED` (SPEC §6.3).
    bool trySubmit(in OpRead op, OpToken token, ref OpSlot slot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        if (slot.pinned.isRegistered)
            _io.putWith!((ref SubmissionEntry e, int fd, ubyte[] space,
                    ushort bufIdx, ulong off, ulong ud) {
                e.prepReadFixed(fd, cast(long) off, space, bufIdx);
                e.user_data = ud;
            })(op.fd, slot.pinned.space(), slot.pinned.bufIndex, op.offset, token.raw);
        else
            _io.putWith!((ref SubmissionEntry e, int fd, ubyte[] space, ulong off, ulong ud) {
                e.prepRead(fd, space, cast(long) off);
                e.user_data = ud;
            })(op.fd, slot.pinned.space(), op.offset, token.raw);
        return true;
    }

    /// Lowers a positioned write of the pinned buffer's valid bytes;
    /// a registered buffer automatically selects `WRITE_FIXED`.
    bool trySubmit(in OpWrite op, OpToken token, ref OpSlot slot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        if (slot.pinned.isRegistered)
            _io.putWith!((ref SubmissionEntry e, int fd, ubyte[] bytes,
                    ushort bufIdx, ulong off, ulong ud) {
                e.prepWriteFixed(fd, cast(long) off, bytes, bufIdx);
                e.user_data = ud;
            })(op.fd, cast(ubyte[]) slot.pinned[], slot.pinned.bufIndex,
                op.offset, token.raw);
        else
            _io.putWith!((ref SubmissionEntry e, int fd, const(ubyte)[] bytes, ulong off, ulong ud) {
                e.prepWrite(fd, bytes, cast(long) off);
                e.user_data = ud;
            })(op.fd, slot.pinned[], op.offset, token.raw);
        return true;
    }

    /// Lowers a socket receive into the pinned buffer's full capacity.
    bool trySubmit(in OpRecv op, OpToken token, ref OpSlot slot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, int fd, ubyte[] space, ulong ud) {
            e.prepRecv(fd, space, MsgFlags.NONE);
            e.user_data = ud;
        })(op.fd, slot.pinned.space(), token.raw);
        return true;
    }

    /// Lowers a socket send of the pinned buffer's valid bytes.
    bool trySubmit(in OpSend op, OpToken token, ref OpSlot slot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, int fd, const(ubyte)[] bytes, ulong ud) {
            e.prepSend(fd, bytes, MsgFlags.NONE);
            e.user_data = ud;
        })(op.fd, slot.pinned[], token.raw);
        return true;
    }

    /// Lowers a buffer-selecting receive (`IOSQE_BUFFER_SELECT` + `buf_group`):
    /// no buffer at submit; the kernel picks one from the provided ring and
    /// reports its id in the completion flags (SPEC §6.4).
    bool trySubmit(in OpRecvSelect op, OpToken token, ref OpSlot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, int fd, ushort gid, uint maxLen, ulong ud) {
            e.prepRecv(fd, gid, maxLen, MsgFlags.NONE);
            e.user_data = ud;
        })(op.fd, op.group.value, op.maxLen, token.raw);
        return true;
    }

    /// Lowers a multishot read (`READ_MULTISHOT` + `IOSQE_BUFFER_SELECT`):
    /// each read fills a buffer the kernel picks from `group`, up to its
    /// size, at the descriptor's own position (offset 0 means "current" for
    /// the streams it accepts).
    bool trySubmit(in OpReadMultishot op, OpToken token, ref OpSlot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, int fd, ushort gid, ulong ud) {
            e.prepReadMultishot(fd, 0, 0, gid);
            e.user_data = ud;
        })(op.fd, op.group.value, token.raw);
        return true;
    }

    /// Lowers an accept; the kernel writes the peer address into the slot's
    /// operand store (discarded — SPEC §4.1 fetches peers on demand).
    bool trySubmit(in OpAccept op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        import core.sys.posix.sys.socket : sockaddr, socklen_t;

        if (_io.full)
            return false;
        slot.operands.addr.len = cast(uint) slot.operands.addr.storage.length;
        _io.putWith!((ref SubmissionEntry e, int fd, ref OpSlot s, ulong ud) {
            e.prepAccept(fd, *cast(sockaddr*) s.operands.addr.storage.ptr,
                *cast(socklen_t*) &s.operands.addr.len, AcceptFlags.NONE);
            e.user_data = ud;
        })(op.listenFd, slot, token.raw);
        return true;
    }

    /// Lowers a multishot accept: one armed SQE posts a completion per
    /// connection (`CQE_F_MORE`) until cancelled — no re-arm syscall
    /// (SPEC §4.3). The peer address store is shared across the stream.
    bool trySubmit(in OpAcceptMultishot op, OpToken token, ref OpSlot slot)
        @trusted nothrow @nogc
    {
        import core.sys.posix.sys.socket : sockaddr, socklen_t;

        if (_io.full)
            return false;
        slot.operands.addr.len = cast(uint) slot.operands.addr.storage.length;
        _io.putWith!((ref SubmissionEntry e, int fd, ref OpSlot s, ulong ud) {
            e.prepMultishotAccept(fd, *cast(sockaddr*) s.operands.addr.storage.ptr,
                *cast(socklen_t*) &s.operands.addr.len, AcceptFlags.NONE);
            e.user_data = ud;
        })(op.listenFd, slot, token.raw);
        return true;
    }

    /// Lowers a connect; the address was copied into the operand store.
    bool trySubmit(in OpConnect op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        import core.sys.posix.sys.socket : sockaddr;

        if (_io.full)
            return false;
        slot.operands.addr = op.addr;
        _io.putWith!((ref SubmissionEntry e, int fd, ref OpSlot s, ulong ud) {
            e.prepConnect(fd, *cast(const(sockaddr)*) s.operands.addr.storage.ptr);
            // prepConnect derives the length from the ADDR type; patch the
            // real sockaddr length in afterwards.
            e.off = s.operands.addr.len;
            e.user_data = ud;
        })(op.fd, slot, token.raw);
        return true;
    }

    /// Lowers a datagram send via `SENDMSG` (msghdr/iovec in the slot).
    bool trySubmit(in OpSendTo op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        slot.operands.msg.hdr = typeof(slot.operands.msg.hdr).init;
        slot.peerOut = op.to;
        slot.operands.msg.iov.iov_base = cast(void*) slot.pinned[].ptr;
        slot.operands.msg.iov.iov_len = slot.pinned.length;
        slot.operands.msg.hdr.msg_name = slot.peerOut.storage.ptr;
        slot.operands.msg.hdr.msg_namelen = slot.peerOut.len;
        slot.operands.msg.hdr.msg_iov = &slot.operands.msg.iov;
        slot.operands.msg.hdr.msg_iovlen = 1;
        _io.putWith!((ref SubmissionEntry e, int fd, ref OpSlot s, ulong ud) {
            e.prepSendMsg(fd, s.operands.msg.hdr, MsgFlags.NONE);
            e.user_data = ud;
        })(op.fd, slot, token.raw);
        return true;
    }

    /// Lowers a datagram receive via `RECVMSG`; the source address lands in
    /// `slot.peerOut` and is copied into the completion.
    bool trySubmit(in OpRecvFrom op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        slot.operands.msg.hdr = typeof(slot.operands.msg.hdr).init;
        slot.peerOut = SockAddr.init;
        slot.operands.msg.iov.iov_base = cast(void*) slot.pinned.space().ptr;
        slot.operands.msg.iov.iov_len = slot.pinned.capacity;
        slot.operands.msg.hdr.msg_name = slot.peerOut.storage.ptr;
        slot.operands.msg.hdr.msg_namelen = cast(uint) slot.peerOut.storage.length;
        slot.operands.msg.hdr.msg_iov = &slot.operands.msg.iov;
        slot.operands.msg.hdr.msg_iovlen = 1;
        _io.putWith!((ref SubmissionEntry e, int fd, ref OpSlot s, ulong ud) {
            e.prepRecvMsg(fd, s.operands.msg.hdr, MsgFlags.NONE);
            e.user_data = ud;
        })(op.fd, slot, token.raw);
        return true;
    }

    /// Lowers a relative timer (in-ring `TIMEOUT`); the timespec lives in
    /// the operand store (layout-identical to the binding's).
    bool trySubmit(in OpTimeout op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        slot.operands.ts = op.rel;
        _io.putWith!((ref SubmissionEntry e, ref OpSlot s, ulong ud) {
            e.prepTimeout(*cast(DuringTimespec*) &s.operands.ts, 0, TimeoutFlags.REL);
            e.user_data = ud;
        })(slot, token.raw);
        return true;
    }

    /// Lowers an open (the path pointer must be kernel-stable, SPEC §4.1).
    bool trySubmit(in OpOpenAt op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpOpenAt o, ulong ud) {
            e.prepOpenat(o.dirFd, o.path, o.flags, o.mode);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers a close.
    bool trySubmit(in OpClose op, OpToken token, ref OpSlot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, int fd, ulong ud) {
            e.prepClose(fd);
            e.user_data = ud;
        })(op.fd, token.raw);
        return true;
    }

    /// Lowers an fsync.
    bool trySubmit(in OpFsync op, OpToken token, ref OpSlot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, int fd, ulong ud) {
            e.prepFsync(fd, FsyncFlags.NORMAL);
            e.user_data = ud;
        })(op.fd, token.raw);
        return true;
    }

    /// Lowers a statx (path and out-buffer must be kernel-stable).
    bool trySubmit(in OpStatx op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpStatx o, ulong ud) {
            e.prepStatx(o.dirFd, o.path, o.flags, o.mask,
                *cast(ubyte[256]*) o.statxBuf);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers an openat2 (the path and `open_how` must be kernel-stable).
    bool trySubmit(in OpOpenAt2 op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        import sparkles.event_horizon.sys.uring : prepOpenat2;
        import sparkles.event_horizon.sys.uring.openat2 : DuringOpenHow = OpenHow;

        static assert(DuringOpenHow.sizeof == 3 * ulong.sizeof, "open_how is three ulongs");

        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpOpenAt2 o, ulong ud) {
            e.prepOpenat2(o.dirFd, o.path, *cast(DuringOpenHow*) o.how);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers a mkdirat (the path must be kernel-stable).
    bool trySubmit(in OpMkdirAt op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpMkdirAt o, ulong ud) {
            e.prepMkdirat(o.dirFd, o.path, o.mode);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers an unlinkat (the path must be kernel-stable).
    bool trySubmit(in OpUnlinkAt op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpUnlinkAt o, ulong ud) {
            e.prepUnlinkat(o.dirFd, o.path, o.flags);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers a renameat (both paths must be kernel-stable).
    bool trySubmit(in OpRenameAt op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpRenameAt o, ulong ud) {
            e.prepRenameat(o.oldDirFd, o.oldPath, o.newDirFd, o.newPath, 0);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers a symlinkat (both strings must be kernel-stable).
    bool trySubmit(in OpSymlinkAt op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpSymlinkAt o, ulong ud) {
            e.prepSymlinkat(o.target, o.newDirFd, o.linkPath);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers a child reap (the siginfo out-buffer must be kernel-stable).
    bool trySubmit(in OpWaitid op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        import core.sys.posix.signal : siginfo_t;

        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpWaitid o, ulong ud) {
            e.prepWaitid(o.idType, o.id, cast(siginfo_t*) o.siginfo, o.options);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers a foreign-fd readiness watch (`POLL_ADD`; `ADD_MULTI` when
    /// multishot). The CQE `res` is the ready-events mask.
    bool trySubmit(in OpPollAdd op, OpToken token, ref OpSlot) @safe nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpPollAdd o, ulong ud) {
            if (o.multishot)
                e.prepPollMultishot(o.fd, cast(DuringPollEvents) o.events);
            else
                e.prepPollAdd(o.fd, cast(DuringPollEvents) o.events);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers an in-ring futex wait, with its linked timeout when it has a
    /// deadline (both SQEs, or neither: a deadline needs two free entries).
    bool trySubmit(in OpFutexWait op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        if (_io.capacity < (op.deadline.armed ? 2 : 1))
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpFutexWait o, ulong ud) {
            e.prepFutexWait(cast(const(uint)*) o.word, o.expected, o.mask,
                FUTEX2_SIZE_U32 | FUTEX2_PRIVATE, 0);
            e.user_data = ud;
            if (o.deadline.armed)
                e.flags = cast(SubmissionEntryFlags) (e.flags | SubmissionEntryFlags.IO_LINK);
        })(op, token.raw);
        if (op.deadline.armed)
            linkDeadline(op.deadline, token, slot);
        return true;
    }

    /// Lowers an in-ring futex wake.
    bool trySubmit(in OpFutexWake op, OpToken token, ref OpSlot) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpFutexWake o, ulong ud) {
            e.prepFutexWake(cast(const(uint)*) o.word, o.count, o.mask,
                FUTEX2_SIZE_U32 | FUTEX2_PRIVATE, 0);
            e.user_data = ud;
        })(op, token.raw);
        return true;
    }

    /// Lowers an in-ring vectored futex wait (the entry array must be
    /// kernel-stable), with its linked timeout as `OpFutexWait` does.
    bool trySubmit(in OpFutexWaitv op, OpToken token, ref OpSlot slot) @trusted nothrow @nogc
    {
        static assert(FutexWaitvEntry.sizeof == futex_waitv.sizeof);
        if (_io.capacity < (op.deadline.armed ? 2 : 1))
            return false;
        _io.putWith!((ref SubmissionEntry e, in OpFutexWaitv o, ulong ud) {
            e.prepFutexWaitv(cast(const(futex_waitv)*) o.entries, o.count, 0);
            e.user_data = ud;
            if (o.deadline.armed)
                e.flags = cast(SubmissionEntryFlags) (e.flags | SubmissionEntryFlags.IO_LINK);
        })(op, token.raw);
        if (op.deadline.armed)
            linkDeadline(op.deadline, token, slot);
        return true;
    }

    /// Queues the `LINK_TIMEOUT` for the wait just queued with `IO_LINK`:
    /// the deadline lives in the slot (kernel-stable until the flush, when
    /// the kernel copies it), and its completion carries the wait's token
    /// re-tagged `OpClass.linkTimeout`.
    private void linkDeadline(in FutexDeadline d, OpToken token, ref OpSlot slot)
        @trusted nothrow @nogc
    {
        slot.operands.ts = d.at;
        slot.linkedTimeout = true;
        const link = OpToken.pack(token.index, token.generation, OpClass.linkTimeout);
        _io.putWith!((ref SubmissionEntry e, ref OpSlot s, ulong ud, bool absolute) {
            e.prepLinkTimeout(*cast(DuringTimespec*) &s.operands.ts,
                absolute ? TimeoutFlags.ABS : TimeoutFlags.REL);
            e.user_data = ud;
        })(slot, link.raw, d.absolute);
    }

    /// Submits an `ASYNC_CANCEL` keyed on `target.raw`, tagged with the
    /// internal `cancelSlot` token.
    bool trySubmitCancel(OpToken cancelSlot, OpToken target) @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        _io.putWith!((ref SubmissionEntry e, ulong targetRaw, ulong ud) {
            e.prepCancel64(targetRaw);
            e.user_data = ud;
        })(target.raw, cancelSlot.raw);
        return true;
    }

    /// Maps raw uring CQE flags onto the portable projection.
    CompletionFlags mapFlags(uint rawFlags) const @safe pure nothrow @nogc
    {
        CompletionFlags f;
        if (rawFlags & CQEFlags.MORE)
            f |= CompletionFlags.more;
        if (rawFlags & CQEFlags.BUFFER)
            f |= CompletionFlags.bufferSelected;
        return f;
    }

    /**
    Re-arms the wake futex wait if a wake consumed it and `reap` found no
    room to re-arm it, so the next submission carries it.

    The wait expects the word `reap` saw with the wake's completion, never
    the word now: a wake that landed since bumped it, and the stale value
    makes the wait complete at once instead of absorbing that wake. A full
    queue is pushed to the kernel first, so the wait always gets a slot.
    */
    private void rearmWake() @safe nothrow @nogc
    {
        if (_wakeTokenRaw == 0 || _wakeWaitInFlight)
            return;
        if (_io.full)
            cast(void) _io.submit(0u);
        cast(void) submitFutexWait();
    }

    /// Pushes queued SQEs to the kernel without waiting; the count consumed.
    IoResult!uint flush() @safe nothrow @nogc
    {
        rearmWake();
        const r = _io.submit(0u);
        return r < 0
            ? ioErr!uint(-r, OpKind.none, IoErrorStage.submit)
            : ioOk(cast(uint) r);
    }

    /**
    Flushes and waits for at least `want` completions, or until `deadline`
    (an `EXT_ARG` inline timespec — floor-guaranteed). A deadline expiry is
    not an error: it returns `ok(submitted)` and the caller observes an
    empty completion queue.
    */
    IoResult!uint submitAndWait(uint want, scope const KernelTimespec* deadline)
        @trusted nothrow @nogc
    {
        if (deadline is null)
        {
            // An unbounded wait with the wake unarmed would sleep through
            // every other thread's wake, so re-arm first. The op stays
            // unarmed only when the kernel just refused the queue. If that
            // refusal was transient, the enter below can submit the queue
            // and then wait without the op, so its wait is capped at 10 ms
            // and the caller comes round again. A refusal that persists
            // fails that enter too, at once (open-issues O33).
            rearmWake();
            if (_wakeTokenRaw != 0 && !_wakeWaitInFlight)
            {
                const poll = KernelTimespec(0, 10_000_000);
                return submitAndWait(want, &poll);
            }
            const r = _io.submitAndWait(want);
            return r < 0
                ? ioErr!uint(-r, OpKind.none, IoErrorStage.submit)
                : ioOk(cast(uint) r);
        }

        // One `io_uring_enter` submits what is queued and waits with the
        // EXT_ARG deadline. It returns the count submitted, or -ETIME when it
        // submitted nothing and the deadline passed first.
        rearmWake();
        DuringTimespec ts = {tv_sec: deadline.tv_sec, tv_nsec: deadline.tv_nsec};
        io_uring_getevents_arg arg;
        arg.ts = cast(ulong) &ts;
        const r = _io.submitAndWait(want, &arg);
        if (r == -ETIME)
            return ioOk(0u);
        return r < 0
            ? ioErr!uint(-r, OpKind.none, IoErrorStage.submit)
            : ioOk(cast(uint) r);
    }

    /// Non-blocking completion drain into a `scope` sink (no closure
    /// allocation); returns the number of completions delivered.
    uint reap(Sink)(scope Sink sink)
    {
        uint n;
        while (!_io.empty)
        {
            const c = RawCompletion(
                _io.front.user_data, _io.front.res, cast(uint) _io.front.flags);
            _io.popFront();
            if (c.userData == _wakeTokenRaw && _wakeTokenRaw != 0)
            {
                _wakeWaitInFlight = false;
                // Snapshot after the CQE so a wake that raced the completion
                // is visible as *word != expected and fails-fast on re-arm
                // (or parks on the new value). Coalescing, not a lost wake.
                _wakeExpected = _wakeWord;
                cast(void) submitFutexWait();
            }
            sink(c);
            ++n;
        }
        return n;
    }

    /// Runtime-caps-backed multishot support (SPEC §3.1).
    bool supportsMultishot(OpKind k) const @safe pure nothrow @nogc
    {
        switch (k)
        {
            case OpKind.accept, OpKind.acceptMultishot: return _caps.multishotAccept;
            case OpKind.recv, OpKind.recvSelect: return _caps.multishotRecv;
            case OpKind.readMultishot: return _caps.multishotRead;
            default: return false;
        }
    }

    /// Pins `slabs` as registered buffers (`REGISTER_BUFFERS`), so
    /// `READ_FIXED`/`WRITE_FIXED` skip per-op page pinning (SPEC §6.3).
    IoResult!void registerBuffers(scope ubyte[][] slabs) @trusted nothrow @nogc
    {
        const r = _io.registerBuffers(slabs);
        return r < 0
            ? ioErr!void(-r, OpKind.none, IoErrorStage.registration,
                "registerBuffers failed")
            : ioOk();
    }

    /// Releases the registered-buffer table.
    IoResult!void unregisterBuffers() @trusted nothrow @nogc
    {
        const r = _io.unregisterBuffers();
        return r < 0
            ? ioErr!void(-r, OpKind.none, IoErrorStage.registration,
                "unregisterBuffers failed")
            : ioOk();
    }

    /// Registers a provided buffer ring (`REGISTER_PBUF_RING`) for group
    /// `gid` at the page-aligned `ringAddr` with `entries` slots (SPEC §6.4).
    IoResult!void registerBufRing(ushort gid, uint entries, void* ringAddr)
        @trusted nothrow @nogc
    {
        import sparkles.event_horizon.sys.uring : io_uring_buf_reg;

        io_uring_buf_reg reg;
        reg.ring_addr = cast(ulong) ringAddr;
        reg.ring_entries = entries;
        reg.bgid = gid;
        const r = _io.registerBufRing(reg);
        return r < 0
            ? ioErr!void(-r, OpKind.none, IoErrorStage.registration,
                "registerBufRing failed")
            : ioOk();
    }

    /// Releases the provided buffer ring for group `gid`.
    IoResult!void unregisterBufRing(ushort gid) @trusted nothrow @nogc
    {
        const r = _io.unregisterBufRing(gid);
        return r < 0
            ? ioErr!void(-r, OpKind.none, IoErrorStage.registration,
                "unregisterBufRing failed")
            : ioOk();
    }

    /// Recovers the kernel-selected buffer id from a completion's raw flags
    /// (the upper 16 bits, `CQE_BUFFER_SHIFT`).
    static ushort selectedBufferId(uint rawFlags) @safe pure nothrow @nogc
        => cast(ushort) (rawFlags >> CQE_BUFFER_SHIFT);

private:
    int setupMode(LoopMode mode, uint sqEntries) @safe nothrow @nogc
    {
        const flags = mode == LoopMode.exclusive
            ? SetupFlags.SINGLE_ISSUER | SetupFlags.DEFER_TASKRUN | SetupFlags.COOP_TASKRUN
            : SetupFlags.COOP_TASKRUN | SetupFlags.TASKRUN_FLAG;
        _io = Uring.init;
        return _io.setup(sqEntries, flags);
    }

    bool submitFutexWait() @trusted nothrow @nogc
    {
        if (_wakeWaitInFlight || _io.full)
            return false;
        const expected = _wakeExpected;
        const ud = _wakeTokenRaw;
        _io.putWith!((ref SubmissionEntry e, uint* word, uint val, ulong user) {
            e.prepFutexWait(word, val, FUTEX_BITSET_MATCH_ANY,
                FUTEX2_SIZE_U32 | FUTEX2_PRIVATE, 0);
            e.user_data = user;
        })(&_wakeWord, expected, ud);
        _wakeWaitInFlight = true;
        return true;
    }

    Uring _io;
    BackendCaps _caps;
    uint _wakeWord;
    uint _wakeExpected;
    ulong _wakeTokenRaw;
    bool _wakeWaitInFlight;
}

version (unittest)
{
    import sparkles.event_horizon.backend.concept : canSubmitOp, hasNativeWake, isCompletionBackend;
    import sparkles.event_horizon.errors : ioError, skipReason;
    import sparkles.event_horizon.op : OpClass;

    static assert(isCompletionBackend!UringBackend);
    static assert(canSubmitOp!(UringBackend, OpNop));
    static assert(hasNativeWake!UringBackend);

    /// Opens a backend for a test, or SKIPs it (no io_uring / old kernel).
    /// Call before arming any `scope (exit)`: it does not return on the skip.
    private void openOrSkip(ref UringBackend b) @safe nothrow @nogc
    {
        import sparkles.test_runner.skip : skipTest;
        auto r = b.open(BackendConfig());
        if (r.hasError)
        {
            // See createOrSkip: the §3.4 stage contract stays a hard assert,
            // so only a conforming failure degrades to a skip.
            assert(r.error.stage == IoErrorStage.setup
                || r.error.stage == IoErrorStage.probe);
            skipTest(skipReason(r.error));
        }
    }
}

@("backend.uring.attributes")
@safe nothrow @nogc
unittest
{
    // Lock in the inferred attributes of the generic members the loop's hot
    // path calls (the non-templates are explicitly attributed above).
    // (Not `pure`: the binding's refcounted Uring destructor is impure.)
    UringBackend b;
    OpSlot dummySlot;
    static assert(is(typeof(() @safe nothrow @nogc {
        cast(void) b.trySubmit(OpNop(), OpToken.init, dummySlot);
    })));
}

@("backend.uring.openClose")
@safe nothrow @nogc
unittest
{
    UringBackend b;
    OpSlot dummySlot;
    openOrSkip(b);
    scope (exit) b.close();

    const caps = b.caps();
    assert(caps.backend == BackendId.uring);
    assert(caps.kernel.atLeast(6, 1));
    assert(caps.supports(OpKind.nop));
    assert(caps.nodrop);
    // The floor guarantees both modes; exclusive is the default request.
    assert(caps.mode == LoopMode.exclusive);
    assert(caps.singleIssuer && caps.deferTaskrun);
}

@("backend.uring.nopRoundTrip")
@safe nothrow @nogc
unittest
{
    UringBackend b;
    OpSlot dummySlot;
    openOrSkip(b);
    scope (exit) b.close();

    const token = OpToken.pack(1, 1, OpClass.user);
    assert(b.trySubmit(OpNop(), token, dummySlot));

    auto waited = b.submitAndWait(1, null);
    assert(waited.hasValue && waited.value == 1);

    ulong seenUserData;
    int seenRes = -1;
    uint n = b.reap((ref const RawCompletion c) @safe nothrow @nogc {
        seenUserData = c.userData;
        seenRes = c.res;
    });
    assert(n == 1);
    assert(seenUserData == token.raw);
    assert(seenRes == 0);
}

@("backend.uring.deadlineWait")
@safe nothrow @nogc
unittest
{
    UringBackend b;
    OpSlot dummySlot;
    openOrSkip(b);
    scope (exit) b.close();

    // Nothing armed: a 1ms deadline wait must return (not hang) and report
    // no completions — the ETIME-is-not-an-error contract.
    const deadline = KernelTimespec(0, 1_000_000);
    auto waited = b.submitAndWait(1, &deadline);
    assert(waited.hasValue);

    const n = b.reap((ref const RawCompletion c) @safe nothrow @nogc {});
    assert(n == 0);
}

@("backend.uring.sqBackpressure")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;
    UringBackend b;
    OpSlot dummySlot;
    auto cfg = BackendConfig();
    cfg.sqEntries = 4;
    auto opened = b.open(cfg);
    if (opened.hasError)
        skipTest(skipReason(opened.error));
    scope (exit) b.close();

    // Fill the SQ without flushing: the 5th trySubmit must report full.
    uint queued;
    foreach (i; 0 .. 8)
    {
        if (!b.trySubmit(OpNop(), OpToken.pack(cast(uint) i, 1, OpClass.user), dummySlot))
            break;
        ++queued;
    }
    assert(queued == 4);

    auto waited = b.submitAndWait(queued, null);
    assert(waited.hasValue && waited.value == queued);
    const n = b.reap((ref const RawCompletion c) @safe nothrow @nogc {});
    assert(n == queued);
}

@("backend.uring.wakeRearmsWhenTheQueueWasFull")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;

    // The wake op's completion is reaped while the submission queue is full,
    // so `reap` cannot re-arm it there. A wake that lands before the re-arm
    // must still end the next wait.
    UringBackend b;
    auto cfg = BackendConfig();
    cfg.sqEntries = 2;
    auto opened = b.open(cfg);
    if (opened.hasError)
        skipTest(skipReason(opened.error));
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");

    const wakeToken = OpToken.pack(0, 1, OpClass.wake);
    const target = b.nativeWaker(wakeToken);
    assert(target);
    assert(b.flush().hasValue);

    // The first wake completes the armed wait; a bounded wait posts its CQE.
    target.wake();
    const soon = KernelTimespec(1, 0);
    assert(b.submitAndWait(1, &soon).hasValue);

    // The queue fills before that completion is reaped.
    OpSlot slot;
    assert(b.trySubmit(OpNop(), OpToken.pack(1, 1, OpClass.user), slot));
    assert(b.trySubmit(OpNop(), OpToken.pack(2, 1, OpClass.user), slot));
    uint wakes, nops;
    void count(ref const RawCompletion c) @safe nothrow @nogc
    {
        if (c.userData == wakeToken.raw)
            ++wakes;
        else
            ++nops;
    }
    cast(void) b.reap(&count);
    assert(wakes == 1);

    // The queued entries go out; then another thread's wake arrives.
    while (nops < 2)
    {
        assert(b.submitAndWait(1, &soon).hasValue);
        cast(void) b.reap(&count);
    }
    target.wake();

    // That wake must end this wait, long before its deadline.
    wakes = 0;
    foreach (_; 0 .. 2)
    {
        assert(b.submitAndWait(1, &soon).hasValue);
        cast(void) b.reap(&count);
        if (wakes != 0)
            break;
    }
    assert(wakes == 1, "a wake landing while the wake op was unarmed was lost");
}

@("backend.uring.unboundedWaitRearmsTheWake")
@system
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.test_runner.skip : skipTest;

    // As above, `reap` finds no room to re-arm the wake op; the next wait
    // has no deadline. Another thread's wake must end it: an in-ring timer
    // stands in for whatever else might, and must not be what does.
    UringBackend b;
    auto cfg = BackendConfig();
    cfg.sqEntries = 2;
    auto opened = b.open(cfg);
    if (opened.hasError)
        skipTest(skipReason(opened.error));
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");

    const wakeToken = OpToken.pack(0, 1, OpClass.wake);
    const target = b.nativeWaker(wakeToken);
    assert(target);
    assert(b.flush().hasValue);
    target.wake();
    const soon = KernelTimespec(1, 0);
    assert(b.submitAndWait(1, &soon).hasValue);

    OpSlot slot;
    assert(b.trySubmit(OpNop(), OpToken.pack(1, 1, OpClass.user), slot));
    assert(b.trySubmit(OpNop(), OpToken.pack(2, 1, OpClass.user), slot));
    uint wakes, others;
    void count(ref const RawCompletion c)
    {
        if (c.userData == wakeToken.raw)
            ++wakes;
        else
            ++others;
    }
    cast(void) b.reap(&count);
    assert(wakes == 1);
    while (others < 2)
    {
        assert(b.submitAndWait(1, &soon).hasValue);
        cast(void) b.reap(&count);
    }

    OpSlot timerSlot;
    const timerToken = OpToken.pack(3, 1, OpClass.user);
    assert(b.trySubmit(OpTimeout(KernelTimespec(5, 0)), timerToken, timerSlot));
    auto waker = new Thread({
        Thread.sleep(20.msecs);
        target.wake();
    });
    waker.start();
    scope (exit) waker.join();

    wakes = others = 0;
    assert(b.submitAndWait(1, null).hasValue);
    cast(void) b.reap(&count);
    assert(wakes == 1 && others == 0,
        "an unbounded wait slept through another thread's wake");
}

@("backend.uring.wakeBeforeTheDeferredRearmEndsTheNextWait")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;

    // `reap` finds no room to re-arm the wake op, and a wake lands before
    // anything is pushed to the kernel. The deferred re-arm must expect the
    // word `reap` saw, not the word now, or it sleeps through that wake.
    UringBackend b;
    auto cfg = BackendConfig();
    cfg.sqEntries = 2;
    auto opened = b.open(cfg);
    if (opened.hasError)
        skipTest(skipReason(opened.error));
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");

    const wakeToken = OpToken.pack(0, 1, OpClass.wake);
    const target = b.nativeWaker(wakeToken);
    assert(target);
    assert(b.flush().hasValue);
    target.wake();
    const soon = KernelTimespec(1, 0);
    assert(b.submitAndWait(1, &soon).hasValue);

    OpSlot slot;
    assert(b.trySubmit(OpNop(), OpToken.pack(1, 1, OpClass.user), slot));
    assert(b.trySubmit(OpNop(), OpToken.pack(2, 1, OpClass.user), slot));
    uint wakes;
    void count(ref const RawCompletion c) @safe nothrow @nogc
    {
        if (c.userData == wakeToken.raw)
            ++wakes;
    }
    cast(void) b.reap(&count);
    assert(wakes == 1);

    // Unarmed, and nothing flushed yet.
    target.wake();

    wakes = 0;
    foreach (_; 0 .. 3)
    {
        assert(b.submitAndWait(1, &soon).hasValue);
        cast(void) b.reap(&count);
        if (wakes != 0)
            break;
    }
    assert(wakes == 1, "the deferred re-arm absorbed a wake that landed before it");
}

@("backend.uring.boundedWaitAfterAFullReapRearmsTheWake")
@system
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.test_runner.skip : skipTest;

    // `reap` finds no room to re-arm the wake op, and the queue is still
    // full when the next bounded wait starts. The wait must push the queue
    // to the kernel and arm the wake op, so another thread's wake ends it
    // well before its deadline.
    UringBackend b;
    auto cfg = BackendConfig();
    cfg.sqEntries = 2;
    auto opened = b.open(cfg);
    if (opened.hasError)
        skipTest(skipReason(opened.error));
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");

    const wakeToken = OpToken.pack(0, 1, OpClass.wake);
    const target = b.nativeWaker(wakeToken);
    assert(target);
    assert(b.flush().hasValue);
    target.wake();
    const soon = KernelTimespec(1, 0);
    assert(b.submitAndWait(1, &soon).hasValue);

    // Two 5 s timers fill the queue; neither completes during the test.
    OpSlot first, second;
    assert(b.trySubmit(OpTimeout(KernelTimespec(5, 0)),
        OpToken.pack(1, 1, OpClass.user), first));
    assert(b.trySubmit(OpTimeout(KernelTimespec(5, 0)),
        OpToken.pack(2, 1, OpClass.user), second));
    uint wakes, others;
    void count(ref const RawCompletion c)
    {
        if (c.userData == wakeToken.raw)
            ++wakes;
        else
            ++others;
    }
    cast(void) b.reap(&count);
    assert(wakes == 1);

    auto waker = new Thread({
        Thread.sleep(20.msecs);
        target.wake();
    });
    waker.start();
    scope (exit) waker.join();

    wakes = others = 0;
    const later = KernelTimespec(3, 0);
    assert(b.submitAndWait(1, &later).hasValue);
    cast(void) b.reap(&count);
    assert(wakes == 1 && others == 0,
        "a bounded wait after a full reap slept through another thread's wake");
}

@("backend.uring.unboundedWaitAfterAFullReapRearmsTheWake")
@system
unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.test_runner.skip : skipTest;

    // As above, but the next wait has no deadline, the scheduler's wait
    // straight after a dispatch that filled the queue. Only the unbounded
    // path's own re-arm can arm the wake op here; a timer stands in for
    // whatever else might end the wait, and must not be what does.
    UringBackend b;
    auto cfg = BackendConfig();
    cfg.sqEntries = 2;
    auto opened = b.open(cfg);
    if (opened.hasError)
        skipTest(skipReason(opened.error));
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");

    const wakeToken = OpToken.pack(0, 1, OpClass.wake);
    const target = b.nativeWaker(wakeToken);
    assert(target);
    assert(b.flush().hasValue);
    target.wake();
    const soon = KernelTimespec(1, 0);
    assert(b.submitAndWait(1, &soon).hasValue);

    OpSlot first, second;
    assert(b.trySubmit(OpTimeout(KernelTimespec(5, 0)),
        OpToken.pack(1, 1, OpClass.user), first));
    assert(b.trySubmit(OpTimeout(KernelTimespec(5, 0)),
        OpToken.pack(2, 1, OpClass.user), second));
    uint wakes, others;
    void count(ref const RawCompletion c)
    {
        if (c.userData == wakeToken.raw)
            ++wakes;
        else
            ++others;
    }
    cast(void) b.reap(&count);
    assert(wakes == 1);

    auto waker = new Thread({
        Thread.sleep(20.msecs);
        target.wake();
    });
    waker.start();
    scope (exit) waker.join();

    wakes = others = 0;
    assert(b.submitAndWait(1, null).hasValue);
    cast(void) b.reap(&count);
    assert(wakes == 1 && others == 0,
        "an unbounded wait straight after a full reap slept through another thread's wake");
}

/**
Gives the process its private futex hash now, before the waker's in-ring
`FUTEX_WAIT` is queued (SPEC §5.6).

From Linux 6.16 a process hashes its private futexes globally until it first
clones with `CLONE_VM` (a thread, an io-wq worker of this very ring, and on
later kernels `vfork`), and only then gets a private hash. That switch
migrates no waiter from the global hash (`__futex_pivot_hash` rehashes only
an existing private hash), and a blocking waiter cannot exist then, but an
io_uring `FUTEX_WAIT` can: it stays in the global bucket while every
`FUTEX_WAKE` looks in the private one, and each wake is lost. Resizing an
existing private hash migrates io_uring waiters, so pinning one first is
enough.

`PR_FUTEX_HASH` sizes it explicitly, and an explicit size does not grow:
this asks for the largest the kernel's default would grow to, 4 slots per
online CPU rounded to a power of two, at least 16. A process that already
has a private hash, a kernel without the option (`EINVAL`), and one that
chose the global hash for good (`EBUSY`) have nothing to strand. Only an
allocation failure is an error: without the hash, wakes can be lost.
*/
private IoResult!void pinFutexHash() @trusted nothrow @nogc
{
    enum PR_FUTEX_HASH = 78;
    enum PR_FUTEX_HASH_SET_SLOTS = 1;
    enum PR_FUTEX_HASH_GET_SLOTS = 2;

    if (prctl(PR_FUTEX_HASH, PR_FUTEX_HASH_GET_SLOTS, 0, 0, 0) != 0)
        return ioOk(); // a private hash already, or no such option
    const cpus = sysconf(_SC_NPROCESSORS_ONLN);
    size_t slots = 16;
    while (slots < 4 * (cpus > 0 ? cast(size_t) cpus : 1))
        slots <<= 1;
    if (prctl(PR_FUTEX_HASH, PR_FUTEX_HASH_SET_SLOTS, slots, 0, 0) == 0
        || errno != ENOMEM)
        return ioOk();
    return ioErr!void(ENOMEM, OpKind.none, IoErrorStage.setup,
        "no memory for the private futex hash the waker needs");
}
