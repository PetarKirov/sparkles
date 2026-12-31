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
    OpReadMultishot, OpRecv, OpRecvFrom, OpRecvSelect, OpRenameAt, OpSend, OpSendSegments, OpSendTo, OpSlot,
    OpStatx,
    OpSymlinkAt, OpUnlinkAt,
    OpTimeout, OpToken, OpWaitid, OpWrite, SockAddr;

import core.atomic : atomicLoad, atomicStore;
import core.stdc.errno : EAGAIN, EBUSY, ECANCELED, EINTR, ENOBUFS, ENOMEM, errno, ETIME;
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
        atomicStore(_wakeWord, 0);
        _wakeExpected = 0;
        _wakeFailure = 0;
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
            w.futex = &_wakeWord;
            return w;
        }
        _wakeTokenRaw = token.raw;
        _wakeExpected = atomicLoad(_wakeWord);
        if (!submitFutexWait())
        {
            _wakeTokenRaw = 0;
            return WakeTarget.init;
        }
        WakeTarget w;
        w.futex = &_wakeWord;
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
            e.prepSend(fd, bytes, MsgFlags.NOSIGNAL);
            e.user_data = ud;
        })(op.fd, slot.pinned[], token.raw);
        return true;
    }

    /// Lowers a gathering send via `SENDMSG`; the message header lives in the
    /// slot. Without `MSG_WAITALL` the kernel completes with what the socket
    /// took, so a cancelled send either reports its bytes or sent none.
    bool trySubmit(in OpSendSegments op, OpToken token, ref OpSlot slot)
        @trusted nothrow @nogc
    {
        if (_io.full)
            return false;
        slot.operands.msg.hdr = typeof(slot.operands.msg.hdr).init;
        slot.operands.msg.hdr.msg_iov = cast(typeof(slot.operands.msg.hdr.msg_iov)) op.segments;
        slot.operands.msg.hdr.msg_iovlen = op.count;
        _io.putWith!((ref SubmissionEntry e, int fd, ref OpSlot s, ulong ud) {
            e.prepSendMsg(fd, s.operands.msg.hdr, MsgFlags.NOSIGNAL);
            e.user_data = ud;
        })(op.fd, slot, token.raw);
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
                *cast(socklen_t*) &s.operands.addr.len, AcceptFlags.CLOEXEC);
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
                *cast(socklen_t*) &s.operands.addr.len, AcceptFlags.CLOEXEC);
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
    queue is pushed to the kernel first to free a slot; when the kernel
    takes none of it, the wait stays unarmed until a later call.

    Returns that push's result: the count the kernel took (`0` when no push
    was needed), or `-errno`.
    */
    private int rearmWake() @safe nothrow @nogc
    {
        if (!wakeUnarmed)
            return 0;
        int pushed;
        if (_io.full)
        {
            pushed = enter(0, null);
            if (pushed < 0)
                return pushed;
        }
        cast(void) submitFutexWait();
        return pushed;
    }

    /// Whether the wake op is bound but has no wait queued or in the kernel.
    private bool wakeUnarmed() const @safe pure nothrow @nogc
        => _wakeTokenRaw != 0 && !_wakeWaitInFlight && _wakeFailure == 0;

    /// Whether a wake op completion with `res` is re-armed: a wake (`0`), a
    /// moved word (`-EAGAIN`) or a cancellation (`-ECANCELED`). Any other
    /// result the kernel would only repeat (SPEC §5.6).
    private static bool wakeResultRearms(int res) @safe pure nothrow @nogc
        => res >= 0 || res == -EAGAIN || res == -ECANCELED;

    /**
    The errno the wake op last completed with when that result is not one
    it re-arms on, or `0`. Such a wake op stays unarmed for good: the loop
    reports it to its fatal hook (SPEC §5.6).
    */
    int wakeFailure() const @safe pure nothrow @nogc => _wakeFailure;

    /// An `io_uring_enter` error the caller retries rather than dies of: the
    /// loop's backpressure set (`EventLoop.isBackpressure`).
    private static bool retryable(int errnoValue) @safe pure nothrow @nogc
        => errnoValue == EAGAIN || errnoValue == EBUSY
            || errnoValue == EINTR || errnoValue == ENOBUFS;

    /**
    The result of `rearmWake`'s push and the enter after it, as one: a hard
    error of the enter is the result; otherwise the counts add, and a
    retryable error stands only when neither enter took anything. (A hard
    error of the push never reaches here: the caller returns it at once.)
    */
    private static IoResult!uint combined(int pushed, int entered) @safe nothrow @nogc
    {
        if (entered < 0 && !retryable(-entered))
            return ioErr!uint(-entered, OpKind.none, IoErrorStage.submit);
        const took = (pushed > 0 ? pushed : 0) + (entered > 0 ? entered : 0);
        if (took == 0)
        {
            if (entered < 0)
                return ioErr!uint(-entered, OpKind.none, IoErrorStage.submit);
            if (pushed < 0)
                return ioErr!uint(-pushed, OpKind.none, IoErrorStage.submit);
        }
        return ioOk(cast(uint) took);
    }

    /// Pushes queued SQEs to the kernel without waiting; the count consumed,
    /// over both enters when the wake's re-arm had to push a full queue.
    IoResult!uint flush() @safe nothrow @nogc
    {
        const pushed = rearmWake();
        if (pushed < 0 && !retryable(-pushed))
            return ioErr!uint(-pushed, OpKind.none, IoErrorStage.submit);
        return combined(pushed, enter(0, null));
    }

    /**
    Flushes and waits for at least `want` completions, or until `deadline`
    (an `EXT_ARG` inline timespec — floor-guaranteed). A deadline expiry is
    not an error: it returns `ok(submitted)` and the caller observes an
    empty completion queue.

    While the wake op has no slot — the kernel just refused the push that
    would free one — the wait is capped at $(LREF wakeRetry), bounded or
    not: a refusal that has passed lets this enter submit the queue and then
    sleep without the wake op, and the cap returns to the caller, whose next
    wait re-arms it. A refusal that persists fails this enter too, at once
    (open-issues O33).
    */
    IoResult!uint submitAndWait(uint want, scope const KernelTimespec* deadline)
        @trusted nothrow @nogc
    {
        const pushed = rearmWake();
        if (pushed < 0 && !retryable(-pushed))
            return ioErr!uint(-pushed, OpKind.none, IoErrorStage.submit);

        const(KernelTimespec)* bound = deadline;
        KernelTimespec capped = wakeRetry;
        if (wakeUnarmed)
        {
            if (deadline !is null && (deadline.tv_sec < capped.tv_sec
                || (deadline.tv_sec == capped.tv_sec && deadline.tv_nsec < capped.tv_nsec)))
                capped = *deadline;
            bound = &capped;
        }
        if (bound is null)
            return combined(pushed, enter(want, null));

        // One `io_uring_enter` submits what is queued and waits with the
        // EXT_ARG deadline. It returns the count submitted, or -ETIME when it
        // submitted nothing and the deadline passed first.
        DuringTimespec ts = {tv_sec: bound.tv_sec, tv_nsec: bound.tv_nsec};
        io_uring_getevents_arg arg;
        arg.ts = cast(ulong) &ts;
        const r = enter(want, &arg);
        return combined(pushed, r == -ETIME ? 0 : r);
    }

    /// The longest wait while the wake op has no slot (see `submitAndWait`).
    enum KernelTimespec wakeRetry = KernelTimespec(0, 10_000_000);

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
                if (wakeResultRearms(c.res))
                {
                    // Snapshot after the CQE so a wake that raced the
                    // completion is visible as *word != expected and
                    // fails fast on re-arm (or parks on the new value).
                    // Coalescing, not a lost wake.
                    _wakeExpected = atomicLoad(_wakeWord);
                    cast(void) submitFutexWait();
                }
                else
                    _wakeFailure = -c.res;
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

    /**
    One `io_uring_enter`: submits what is queued and, with `want > 0`, waits
    for that many completions (until `arg`'s deadline, when given). Returns
    the count submitted, or `-errno`. The one place the backend enters the
    kernel, so a test can make it refuse (`testRefusals`).
    */
    int enter(uint want, scope io_uring_getevents_arg* arg) @trusted nothrow @nogc
    {
        if (testRefusals != 0 && _io.capacity < _io.params.sq_entries)
        {
            --testRefusals;
            return -testRefusalErrno;
        }
        if (want == 0)
            return _io.submit(0u);
        return arg is null ? _io.submitAndWait(want) : _io.submitAndWait(want, arg);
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
        })(cast(uint*) &_wakeWord, expected, ud);
        _wakeWaitInFlight = true;
        return true;
    }

    Uring _io;
    BackendCaps _caps;
    /// Bumped by `Waker.wake` on any thread, read here with `atomicLoad`.
    shared uint _wakeWord;
    uint _wakeExpected;
    ulong _wakeTokenRaw;
    bool _wakeWaitInFlight;
    int _wakeFailure;

    /// Test seam, declared in every build so that the library and a
    /// consumer's `-unittest` compile agree on the layout (build-graph
    /// BGV4): the next `testRefusals` enters that have entries to submit
    /// take none and fail with `testRefusalErrno`, as a kernel short of
    /// requests does.
    package(sparkles.event_horizon) uint testRefusals;
    package(sparkles.event_horizon) int testRefusalErrno = EAGAIN; /// ditto
}

version (unittest)
{
    import core.time : Duration, MonoTime, seconds;
    import sparkles.event_horizon.backend.concept : canSubmitOp, hasNativeWake, isCompletionBackend;
    import sparkles.event_horizon.errors : ioError, skipReason;
    import sparkles.event_horizon.op : OpClass;

    static assert(isCompletionBackend!UringBackend);
    static assert(canSubmitOp!(UringBackend, OpNop));
    static assert(hasNativeWake!UringBackend);

    /// Opens a backend for a test, or SKIPs it (no io_uring / old kernel).
    /// Call before arming any `scope (exit)`: it does not return on the skip.
    private void openOrSkip(ref UringBackend b, in BackendConfig cfg = BackendConfig())
        @safe nothrow @nogc
    {
        import sparkles.test_runner.skip : skipTest;
        auto r = b.open(cfg);
        if (r.hasError)
        {
            // See createOrSkip: the §3.4 stage contract stays a hard assert,
            // so only a conforming failure degrades to a skip.
            assert(r.error.stage == IoErrorStage.setup
                || r.error.stage == IoErrorStage.probe);
            skipTest(skipReason(r.error));
        }
    }

    /// The wake op's token in the wake tests.
    private OpToken wakeToken() @safe pure nothrow @nogc => OpToken.pack(0, 1, OpClass.wake);

    /// Counts what `reap` delivers: the wake op's completions, each of which
    /// must be a wake (`0`) or a moved word (`-EAGAIN`), never an error, and
    /// every other completion.
    private struct Tally
    {
        uint wakes, others;

        void take(ref const RawCompletion c) @safe nothrow @nogc
        {
            if (c.userData != wakeToken.raw)
            {
                ++others;
                return;
            }
            assert(c.res == 0 || c.res == -EAGAIN, "the wake op completed with an error");
            ++wakes;
        }
    }

    /// One wait; a signal's `EINTR` is retried, any other error fails.
    private void waitOnce(ref UringBackend b, scope const KernelTimespec* deadline)
        @safe nothrow @nogc
    {
        for (;;)
        {
            const r = b.submitAndWait(1, deadline);
            if (r.hasValue)
                return;
            assert(r.error.code == EINTR, "the wait failed");
        }
    }

    /// Waits (each wait bounded by `step`, or not) and reaps until the wake
    /// op completes or `budget` has passed; how long that took.
    private Duration waitForWake(ref UringBackend b, ref Tally t,
        scope const KernelTimespec* step, Duration budget) @safe nothrow @nogc
    {
        const start = MonoTime.currTime;
        while (t.wakes == 0 && MonoTime.currTime - start < budget)
        {
            waitOnce(b, step);
            cast(void) b.reap(&t.take);
        }
        return MonoTime.currTime - start;
    }

    /**
    Opens a two-entry ring, arms its wake op and wakes it once, then waits
    until that completion is posted, unreaped: the caller fills the queue
    and calls $(LREF reapWithTheQueueFull). SKIPs without io_uring or its
    in-ring `FUTEX_WAIT`; call it before arming any `scope (exit)`.
    */
    private WakeTarget completedWakeOrSkip(ref UringBackend b) @safe nothrow @nogc
    {
        import sparkles.test_runner.skip : skipTest;

        BackendConfig cfg;
        cfg.sqEntries = 2;
        openOrSkip(b, cfg);
        if (!b.nativeWakeUsable)
            skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");
        auto target = b.nativeWaker(wakeToken);
        assert(target);
        assert(b.flush().hasValue);
        target.wake();
        const soon = KernelTimespec(1, 0);
        const until = MonoTime.currTime + 2.seconds;
        while (b._io.empty)
        {
            assert(MonoTime.currTime < until, "the wake op never completed");
            waitOnce(b, &soon);
        }
        return target;
    }

    /// Reaps the wake op's completion with the queue full, so that `reap`
    /// cannot re-arm it: the re-arm is deferred.
    private void reapWithTheQueueFull(ref UringBackend b, ref Tally t) @safe nothrow @nogc
    {
        assert(b._io.full);
        cast(void) b.reap(&t.take);
        assert(t.wakes == 1 && t.others == 0);
        assert(b.wakeUnarmed, "the re-arm was not deferred");
        t = Tally.init;
    }

    /// Fills a two-entry queue with timers that outlast the test.
    private void fillWithTimers(ref UringBackend b, ref OpSlot[2] slots) @safe nothrow @nogc
    {
        foreach (i, ref s; slots)
            assert(b.trySubmit(OpTimeout(KernelTimespec(30, 0)),
                OpToken.pack(cast(uint) i + 1, 1, OpClass.user), s));
    }
}

@("backend.uring.nativeWaker.reachesTheRingBehindAnotherWaiter")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;

    // The kernel takes a closed ring's operations back some time after the
    // close. Until then its wake op still waits, and a scheduler made on the
    // same stack has its wake word at the same address, second in the queue.
    // A ring that stays open stands in for the closed one.
    UringBackend b, before;
    openOrSkip(b);
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");
    openOrSkip(before);
    scope (exit) before.close();
    OpSlot slot;
    assert(before.trySubmit(OpFutexWait((() @trusted => &b._wakeWord)(), 0),
        OpToken.pack(1, 1, OpClass.user), slot));
    assert(before.flush().hasValue);

    auto target = b.nativeWaker(wakeToken);
    assert(target);
    assert(b.flush().hasValue);
    target.wake();
    Tally t;
    const soon = KernelTimespec(1, 0);
    const until = MonoTime.currTime + 2.seconds;
    while (t.wakes == 0)
    {
        assert(MonoTime.currTime < until, "the wake went to the other waiter only");
        waitOnce(b, &soon);
        cast(void) b.reap(&t.take);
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

@("backend.uring.wakeBeforeTheDeferredRearmEndsTheNextWait")
@safe nothrow @nogc
unittest
{
    // A wake lands after a full-queue reap deferred the re-arm, before
    // anything is pushed. The re-arm must expect the word `reap` saw, not
    // the word now, or it sleeps through that wake.
    UringBackend b;
    const target = completedWakeOrSkip(b);
    scope (exit) b.close();
    OpSlot slot;
    assert(b.trySubmit(OpNop(), OpToken.pack(1, 1, OpClass.user), slot));
    assert(b.trySubmit(OpNop(), OpToken.pack(2, 1, OpClass.user), slot));
    Tally t;
    reapWithTheQueueFull(b, t);

    target.wake();
    const step = KernelTimespec(1, 0);
    cast(void) waitForWake(b, t, &step, 3.seconds);
    assert(t.wakes == 1, "the deferred re-arm absorbed a wake that landed before it");
}

@("backend.uring.boundedWaitAfterAFullReapRearmsTheWake")
@safe nothrow @nogc
unittest
{
    // As above, but the queue holds timers and is still full when the next
    // wait starts: the wait must push it to the kernel to free the wake op
    // a slot, and that wait, the very next one, must end with the wake.
    UringBackend b;
    const target = completedWakeOrSkip(b);
    scope (exit) b.close();
    OpSlot[2] slots;
    fillWithTimers(b, slots);
    Tally t;
    reapWithTheQueueFull(b, t);

    target.wake();
    const start = MonoTime.currTime;
    const deadline = KernelTimespec(3, 0);
    waitOnce(b, &deadline);
    cast(void) b.reap(&t.take);
    assert(t.wakes == 1 && t.others == 0, "a bounded wait slept through the wake");
    assert(MonoTime.currTime - start < 1.seconds);
}

@("backend.uring.unboundedWaitAfterAFullReapRearmsTheWake")
@safe nothrow @nogc
unittest
{
    // As above with no deadline: the scheduler's next wait after a dispatch
    // that filled the queue. Only the unbounded path's own re-arm can arm
    // the wake op; the timers stand in for whatever else might end the wait.
    UringBackend b;
    const target = completedWakeOrSkip(b);
    scope (exit) b.close();
    OpSlot[2] slots;
    fillWithTimers(b, slots);
    Tally t;
    reapWithTheQueueFull(b, t);

    target.wake();
    waitOnce(b, null);
    cast(void) b.reap(&t.take);
    assert(t.wakes == 1 && t.others == 0, "an unbounded wait slept through the wake");
}

@("backend.uring.aWaitAfterARefusedPushIsCapped")
@safe nothrow @nogc
unittest
{
    // The kernel refuses the push that would free the wake op a slot, then
    // takes the queue in the wait's own enter: that wait sleeps without the
    // wake op, so it is capped, and the next one re-arms it. Bounded (by a
    // deadline longer than the test's budget) and unbounded alike.
    static immutable bool[2] cases = [true, false];
    foreach (bounded; cases)
    {
        UringBackend b;
        const target = completedWakeOrSkip(b);
        scope (exit) b.close();
        OpSlot[2] slots;
        fillWithTimers(b, slots);
        Tally t;
        reapWithTheQueueFull(b, t);

        target.wake();
        b.testRefusals = 1;
        const deadline = KernelTimespec(10, 0);
        const took = waitForWake(b, t, bounded ? &deadline : null, 3.seconds);
        assert(b.testRefusals == 0, "the push was not refused");
        assert(t.wakes == 1 && t.others == 0, "a wait after a refused push slept through the wake");
        assert(took < 1.seconds);
    }
}

@("backend.uring.aHardErrorOfThePushReachesTheCaller")
@safe nothrow @nogc
unittest
{
    import core.stdc.errno : EFAULT;

    // The push that frees the wake op a slot fails hard: the flush or wait
    // that made it reports that error rather than entering again (SPEC §5.2).
    UringBackend b;
    cast(void) completedWakeOrSkip(b);
    scope (exit) b.close();
    OpSlot slot;
    assert(b.trySubmit(OpNop(), OpToken.pack(1, 1, OpClass.user), slot));
    assert(b.trySubmit(OpNop(), OpToken.pack(2, 1, OpClass.user), slot));
    Tally t;
    reapWithTheQueueFull(b, t);

    b.testRefusalErrno = EFAULT;
    b.testRefusals = 1;
    const flushed = b.flush();
    assert(flushed.hasError && flushed.error.code == EFAULT, "the flush hid the push's error");
    b.testRefusals = 1;
    const soon = KernelTimespec(1, 0);
    const waited = b.submitAndWait(1, &soon);
    assert(waited.hasError && waited.error.code == EFAULT, "the wait hid the push's error");
    assert(b.testRefusals == 0 && b._io.full && b.wakeUnarmed);
}

@("backend.uring.flushCountsThePushToo")
@safe nothrow @nogc
unittest
{
    // A flush that pushes a full queue to free the wake op a slot, then
    // submits the wake op, reports every entry both enters submitted.
    UringBackend b;
    cast(void) completedWakeOrSkip(b);
    scope (exit) b.close();
    OpSlot slot;
    assert(b.trySubmit(OpNop(), OpToken.pack(1, 1, OpClass.user), slot));
    assert(b.trySubmit(OpNop(), OpToken.pack(2, 1, OpClass.user), slot));
    Tally t;
    reapWithTheQueueFull(b, t);

    const flushed = b.flush();
    assert(flushed.hasValue && flushed.value == 3, "the flush miscounted");
}

@("backend.uring.aFailedWakeOpIsNotRearmed")
@safe nothrow @nogc
unittest
{
    import core.stdc.errno : EBADF;

    // A wake op completion that is neither a wake, a moved word nor a
    // cancellation is not re-armed: the kernel would fail it again, and the
    // loop would spin on the failures. A close of no descriptor, carrying the
    // wake op's token, stands in for a FUTEX_WAIT the kernel rejects.
    UringBackend b;
    BackendConfig cfg;
    cfg.sqEntries = 2;
    openOrSkip(b, cfg);
    scope (exit) b.close();
    if (!b.nativeWakeUsable)
    {
        import sparkles.test_runner.skip : skipTest;
        skipTest("the in-ring FUTEX_WAIT needs Linux 6.7");
    }
    assert(b.nativeWaker(wakeToken));
    assert(b.flush().hasValue);
    OpSlot slot;
    assert(b.trySubmit(OpClose(-1), wakeToken, slot));

    int failed;
    const soon = KernelTimespec(1, 0);
    const until = MonoTime.currTime + 2.seconds;
    while (failed == 0)
    {
        assert(MonoTime.currTime < until, "the stand-in never completed");
        waitOnce(b, &soon);
        cast(void) b.reap((ref const RawCompletion c) @safe nothrow @nogc {
            if (c.userData == wakeToken.raw && c.res < 0)
                failed = c.res;
        });
    }
    assert(failed == -EBADF);
    assert(b.wakeFailure == EBADF);
    assert(b._io.capacity == 2, "the failed wake op was re-armed");
    const flushed = b.flush();
    assert(flushed.hasValue && flushed.value == 0, "a flush re-armed the failed wake op");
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
