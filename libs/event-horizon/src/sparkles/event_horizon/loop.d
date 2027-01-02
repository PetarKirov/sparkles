/**
Tier A — the callback completion core (SPEC §5): `submit(op, callback, ctx)`
over one DbI backend. The loop owns the op-slot slab (buffer pinning,
kernel-stable operands, the cancellation state machine) and delivers
completions only inside `runOnce` — the `DEFER_TASKRUN` contract made
structural.

The loop is thread-affine and non-copyable: every member must be called from
the owning thread — except `Waker.wake()` (SPEC §5.6), the one off-thread
door, obtained via `waker()`.
*/
module sparkles.event_horizon.loop;

import core.stdc.errno : EAGAIN, ECANCELED, EINTR, EMSGSIZE, ENOBUFS, ENOMEM, ETIME;
import core.lifetime : move;
import core.time : Duration, MonoTime;

version (Posix)
    import core.sys.posix.sys.socket : MSG_TRUNC;

import std.experimental.allocator.mallocator : Mallocator;

import sparkles.event_horizon.backend.concept;
import sparkles.event_horizon.backend.probe : BackendCaps;
import sparkles.event_horizon.buffer : Buf;
import sparkles.event_horizon.errors;
import sparkles.event_horizon.op;

/**
The no-return hook for a hard backend failure (SPEC §5.2): a submission or
flush error that is not backpressure (`EAGAIN`/`EBUSY`/`EINTR`/`ENOBUFS`) is
an environment catastrophe with no recoverable structured-cleanup contract —
an accepted, non-completing op (an open-peer read, a multishot registration,
the persistent waker, a live child's `waitid`) can never reach a terminal
CQE once new submissions, cancels included, are rejected, and no backend
abort primitive can prove buffer-ownership return from userspace. So the
loop invokes this hook $(B immediately, at every detection site) — a public
`submit`, a `cancel`, the drive itself, or either of those from inside a
completion callback — and it never returns an `IoResult` for that error:
returning would let destructors, scope guards, and callers run against
parked fibers, kernel-owned buffers, and in-flight pool jobs. The process
end is the one ownership barrier that needs no backend proof.

The hook must be `nothrow @nogc` and must not acquire application locks —
another thread may hold libc's stderr lock, so the default writes a
preformatted diagnostic with raw `write(2)` (best effort) and `abort()`s.
Embedders may install one that logs/flushes their own way before `_exit`.
*/
alias FatalHook = noreturn function(in IoError why) nothrow @nogc;

/// The default $(LREF FatalHook): raw `write(2)` of a static message plus the
/// errno, then `abort()`.
noreturn defaultFatalHook(in IoError why) nothrow @nogc @trusted
{
    import core.stdc.stdlib : abort;

    version (Posix)
    {
        import core.sys.posix.unistd : write;

        static immutable prefix = "event-horizon: fatal backend failure, errno ";
        char[16] digits = void;
        size_t n;
        uint v = why.code < 0 ? -why.code : why.code;
        if (v == 0)
            digits[n++] = '0';
        char[16] rev = void;
        size_t rn;
        while (v != 0)
        {
            rev[rn++] = cast(char) ('0' + v % 10);
            v /= 10;
        }
        while (rn != 0)
            digits[n++] = rev[--rn];
        cast(void) write(2, prefix.ptr, prefix.length);
        cast(void) write(2, digits.ptr, n);
        cast(void) write(2, "\n".ptr, 1);
    }
    abort();
}

/// Loop-level configuration; embeds the backend's.
struct LoopConfig
{
    BackendConfig backend; /// sqEntries / cqEntries / mode / modePolicy
    uint opSlots = 0;      /// op-slot slab capacity; 0 = 2 × cqEntries
    FatalHook fatalHook = &defaultFatalHook; /// hard backend failure (SPEC §5.2)
    /// Wake through the backend's native source where it can arm; `false`
    /// always uses the wake channel (`LoopGroupConfig.futexPark`).
    bool nativeWake = true;
    /// Op slots added to the slab and held for `submitHeld`, beyond
    /// `opSlots`: the fiber parker's parks (fiber-parker.md EFP22).
    uint heldSlots = 0;
}

/// What ended a `runOnce` iteration.
enum RunStatus : ubyte
{
    dispatched, /// at least one completion was delivered
    timedOut,   /// the deadline expired with nothing to deliver
    stopped,    /// `stop()` was observed
    drained,    /// no live ops and no timers — nothing to wait for
}

/// The platform default backend's loop (tier A's public front door). The
/// backend is chosen per platform in `backend.select` (`UringBackend` on
/// Linux, `KqueueBackend` on macOS, `IocpBackend` on Windows; the
/// `EventHorizonLibkqueue` override forces kqueue on Linux).
version (Posix) version = EhDefaultLoop;
version (Windows) version = EhDefaultLoop;
version (EhDefaultLoop)
{
    import sparkles.event_horizon.backend.select : DefaultBackend;

    alias DefaultLoop = EventLoop!DefaultBackend;
}

/**
The tier-A event loop over a completion backend (SPEC §5.1), generic over
the `Allocator` its op-slot slab draws from (the composable-allocator
guidelines; `Mallocator` default).
*/
struct EventLoop(Backend, Allocator = Mallocator)
if (isCompletionBackend!Backend)
{
    @disable this(this);

    /**
    Out-parameter factory (SPEC §9.1: `IoResult` cannot return a
    non-copyable owner by value): backend setup → capability probe (the
    hard-error semantics of SPEC §3.4) → slab allocation. All-or-nothing.
    */
    static IoResult!void create(out EventLoop loop, in LoopConfig cfg = LoopConfig()) @safe
    {
        auto opened = loop._backend.open(cfg.backend);
        if (opened.hasError)
            return opened;

        const cq = cfg.backend.cqEntries != 0
            ? cfg.backend.cqEntries
            : 2 * cfg.backend.sqEntries;
        const slots = cfg.opSlots != 0 ? cfg.opSlots : 2 * cq;
        auto slabbed = loop._slab.initialize(slots + cfg.heldSlots);
        if (slabbed.hasError)
        {
            loop._backend.close();
            return slabbed;
        }
        loop._slab.hold(cfg.heldSlots);
        // @trusted: a function pointer to a module-level function has no
        // scoped lifetime for dip1000 to protect, but the checker still
        // tracks provenance through a pointer-returning helper (`return`
        // is inferred for nested functions). An integer carries none.
        static size_t hookBits(in FatalHook f) @trusted
            => cast(size_t) cast(void*) f;
        loop._fatalHook = (() @trusted
            => cast(FatalHook) cast(void*) hookBits(cfg.fatalHook))();
        if (loop._fatalHook is null)
            loop._fatalHook = &defaultFatalHook;
        loop._nativeWakeAllowed = cfg.nativeWake;
        loop._open = true;
        return ioOk();
    }

    /// Structured teardown; the scope discipline (M5) guarantees the
    /// precondition at higher tiers. An armed waker (SPEC §5.6) is loop
    /// infrastructure, not work — destroy disarms it itself. A queued or
    /// in-flight cancellation is work: its target is live, so the first
    /// precondition already covers the pending set and the reserved slot.
    void destroy()
    in (quiescent, "destroy with ops in flight")
    in (_pendHead == uint.max, "destroy with queued cancellations")
    in (!_slab.reservedActive, "destroy with an internal cancel in flight")
    {
        if (!_open)
            return;
        disarmWaker();
        _slab.terminate();
        _backend.close();
        _open = false;
    }

    /**
    A loop still open with work in flight — one a defect abandoned — is left
    to leak (SPEC §11): its ring may still write into the slab, so neither is
    freed, and its explicit `destroy` has already reported the misuse.
    */
    ~this()
    {
        if (_abandoned)
            return;
        if (!_open || (quiescent && _pendHead == uint.max && !_slab.reservedActive))
            destroy();
    }

    /// Leaks this loop at its destructor, quiescent or not: its owner was
    /// abandoned by a defect, and what the owner's work names — an op's
    /// operands, the waker's word or descriptor — must outlive it (SPEC §11).
    void abandon() @safe pure nothrow @nogc
    {
        _abandoned = true;
    }

    /// No op is live but the armed waker.
    private bool quiescent() const => _slab.liveCount == (_wakeArmed ? 1 : 0);

    /// The negotiated capability surface (SPEC §3.3).
    ref const(BackendCaps) caps() const return => _backend.caps();

    // Registered-buffer / provided-ring passthroughs exist only when the
    // backend supports them (io_uring); peer backends that don't advertise
    // them simply don't expose these methods (SPEC §3.1 — absence degrades,
    // never breaks).
    static if (__traits(hasMember, Backend, "registerBuffers"))
    {
        /// Registers `slabs` as kernel-pinned buffers on the backend
        /// (`BufferPool.register` drives this; SPEC §6.3).
        IoResult!void registerBuffers(scope ubyte[][] slabs)
            => _backend.registerBuffers(slabs);

        /// Releases the registered-buffer table.
        IoResult!void unregisterBuffers() => _backend.unregisterBuffers();
    }

    static if (__traits(hasMember, Backend, "registerBufRing"))
    {
        /// Registers a provided buffer ring for group `gid` (SPEC §6.4);
        /// `BufRing.register`-style callers drive this.
        IoResult!void registerBufRing(ushort gid, uint entries, void* ringAddr)
            => _backend.registerBufRing(gid, entries, ringAddr);

        /// Releases the provided buffer ring for group `gid`.
        IoResult!void unregisterBufRing(ushort gid) => _backend.unregisterBufRing(gid);
    }

    /**
    Submits `op` with a completion callback (SPEC §5.2). Owned buffers move
    into the op slot and come back via `Completion.buf`; on a submission
    error the buffer is recycled to its origin (it does not come back —
    there will be no completion).

    $(B The `ctx` lifetime rule:) `ctx` must stay valid until the op's
    $(I terminal) completion is dispatched — `cancel` alone does not shorten
    that (the terminal CQE still arrives and still invokes `cb`). A caller
    whose `ctx` dies earlier must `detach` the handle first: after `detach`
    returns, the callback never runs. Handing a stack frame's address to
    `ctx` without one of those guarantees is exactly the use-after-free the
    retired kernel-timer deadline shipped (SPEC §8.3).

    Backpressure: on a full submission queue the loop performs one implicit
    `flush` retry, then returns `EAGAIN`; an exhausted slab returns
    `ENOBUFS`.
    */
    IoResult!OpHandle submit(Op)(Op op, OpCallback cb, void* ctx = null)
    if (isOpDesc!Op && canSubmitOp!(Backend, Op))
    {
        const token = _slab.acquire(Op.kind, OpClass.user, cb, ctx);
        if (!token)
            return ioErr!OpHandle(ENOBUFS, Op.kind, IoErrorStage.submit,
                "op slab full");
        auto slot = _slab.resolve(token);

        static if (__traits(hasMember, Op, "buf"))
            slot.pinned = move(op.buf);

        if (!trySubmitWithRetry(op, token, *slot))
        {
            _slab.release(token); // recycles the pinned buffer to its origin
            return ioErr!OpHandle(EAGAIN, Op.kind, IoErrorStage.submit,
                "submission queue full");
        }
        return ioOk(OpHandle(token));
    }

    /**
    Submits `op` on one of the slots `LoopConfig.heldSlots` set aside. It
    never fails for a slot or a submission entry: it flushes until the
    backend takes the whole op — every entry of a linked pair — and, outside
    a dispatch, reaps between flushes that freed nothing (fiber-parker.md
    EFP22). The caller must hold a slot no other live op of its own holds.
    */
    OpHandle submitHeld(Op)(Op op, OpCallback cb, void* ctx)
    if (isOpDesc!Op && canSubmitOp!(Backend, Op))
    in (_slab.heldLive < _slab.held, "no held op slot is free")
    {
        const token = _slab.acquire(Op.kind, OpClass.user, cb, ctx, held: true);
        auto slot = _slab.resolve(token);
        ++heldSubmitted;
        while (!_backend.trySubmit(op, token, *slot))
        {
            auto flushed = _backend.flush();
            if (flushed.hasError && !isBackpressure(flushed.error.code))
                fatal(flushed.error);
            if (!_dispatching && (flushed.hasError || flushed.value == 0))
            {
                _dispatching = true;
                scope (exit) _dispatching = false;
                cast(void) _backend.reap((ref const RawCompletion c) { dispatch(c); });
            }
        }
        return OpHandle(token);
    }

    /// Typed-context form of `submit`. The caller must keep `state` pinned and
    /// alive until terminal completion or detach. Deliberately not @safe:
    /// retaining its address cannot be checked by DIP1000.
    IoResult!OpHandle submit(alias handler, Op, State)(Op op, ref State state)
    if (isOpDesc!Op && canSubmitOp!(Backend, Op))
        => submit(move(op), &contextCallback!(handler, State), cast(void*) &state);

    // Timers exist only when the backend can lower `OpTimeout` (io_uring's
    // in-ring TIMEOUT, kqueue's EVFILT_TIMER); a backend without them (the
    // current IOCP data path) simply doesn't expose the timer API.
    static if (canSubmitOp!(Backend, OpTimeout))
    {
        /// Arms a relative timer (in-ring `TIMEOUT`, SPEC §5.3); the callback
        /// fires with `res == 0` on expiry.
        IoResult!OpHandle submitAfter(Duration rel, OpCallback cb, void* ctx = null)
        {
            long secs, nsecs;
            rel.split!("seconds", "nsecs")(secs, nsecs);
            return submit(OpTimeout(KernelTimespec(secs, nsecs)), cb, ctx);
        }

        /// Typed-context timer; same lifetime requirement as typed `submit`.
        IoResult!OpHandle submitAfter(alias handler, State)(Duration rel, ref State state)
            => submitAfter(rel, &contextCallback!(handler, State), cast(void*) &state);

        /// ditto, absolute against `now()`.
        IoResult!OpHandle submitAt(MonoTime deadline, OpCallback cb, void* ctx = null)
        {
            const rel = deadline - now();
            return submitAfter(rel > Duration.zero ? rel : Duration.zero, cb, ctx);
        }

        /// Typed-context absolute timer.
        IoResult!OpHandle submitAt(alias handler, State)(MonoTime deadline, ref State state)
            => submitAt(deadline, &contextCallback!(handler, State), cast(void*) &state);
    }

    /**
    Requests cancellation — fire-and-forget (SPEC §8.5): the target's own
    callback later observes `-ECANCELED` (or the real result, if completion
    won the race). The slot and its pinned buffer stay alive until that
    terminal completion, always. Cancelling an already-completed handle is
    a no-op, and so is repeating a request.

    $(B Guaranteed on a driven loop:) a request that cannot be submitted
    right now (the one reserved internal cancel slot is busy, or the backend
    queue is full) is $(I queued), not refused — the target enters
    `cancelQueued` on the loop's pending set and is retried at every drive
    (before the wait, after each dispatch batch, and when the internal
    cancel completes). Backpressure is therefore never an error here; the
    only failure is a hard backend fault, which reaches the fatal hook.
    */
    IoResult!void cancel(OpHandle h)
        => requestCancel(h);

    /// Queued cancellations awaiting a submission opportunity.
    uint pendingCancels() const @safe pure nothrow @nogc => _pendCount;

    /// The user op-slot budget (the reserved internal cancel slot and an
    /// armed waker's slot are not part of it).
    uint capacity() const @safe pure nothrow @nogc => _slab.capacity - _slab.held;

    /// Ends the process through the configured $(LREF FatalHook) — the one
    /// seam for supervision-level ownership failures too (SPEC §13.7).
    package noreturn fatal(in IoError why) @trusted nothrow @nogc
    {
        auto hook = _fatalHook is null ? &defaultFatalHook : _fatalHook;
        hook(why);
    }

    static if (hasTerminalCancel!Backend)
    {
        /**
        Cancels `h` and drives the loop until both the target and its internal
        cancellation request have reached terminal completions.

        It waits without a deadline, for as long as the kernel takes to end
        the target, and runs the callbacks of whatever else completes
        meanwhile. One of them may call `stop`: the barrier still holds, and
        the stop stays requested, for the next `runOnce` to report.

        This is the synchronous teardown barrier for foreign resources whose
        completion callback borrows their owner (for example a window-system
        connection watch). Like every loop-driving operation it belongs on the
        owner thread and may dispatch unrelated ready completions; it must not
        be called from a completion callback.
        */
        IoResult!void cancelAndWait(OpHandle h)
        in (!_dispatching,
            "cancelAndWait cannot run from a completion callback")
        {
            auto requested = requestCancel(h);
            if (requested.hasError)
                return requested;
            while (_slab.resolve(h.token) !is null || _cancelInFlight != 0)
            {
                // Not `runOnce`, which does nothing once a stop is requested:
                // the target would stay armed, and this would never end.
                auto ran = driveOnce();
                if (ran.hasError)
                    return ioErr!void(ran.error);
            }
            return ioOk();
        }
    }

    private IoResult!void requestCancel(OpHandle h)
    {
        auto slot = _slab.resolve(h.token);
        if (slot is null || slot.state != OpState.armed)
            return ioOk(); // completed, already queued, or already submitted
        if (testHoldCancels)
        {
            enqueuePending(h.token.index, *slot);
            return ioOk();
        }
        if (!tryIssueCancel(h.token, *slot))
            enqueuePending(h.token.index, *slot);
        return ioOk();
    }

    /// Submits the internal cancel for `target` through the reserved slot;
    /// `false` when that slot is busy or the backend cannot take the entry
    /// even after a flush (the caller queues). A hard flush error is fatal.
    private bool tryIssueCancel(OpToken target, ref OpSlot slot)
    {
        const cancelToken = _slab.acquireCancelSlot();
        if (!cancelToken)
            return false;
        if (!_backend.trySubmitCancel(cancelToken, target))
        {
            flushOrDie();
            if (!_backend.trySubmitCancel(cancelToken, target))
            {
                _slab.releaseCancelSlot(cancelToken);
                return false;
            }
        }
        slot.state = OpState.cancelSubmitted;
        slot.provenance = CancelProvenance.explicit_;
        ++_cancelInFlight;
        return true;
    }

    /// Appends `index` to the pending-cancel set (state → `cancelQueued`).
    /// Deduplicated by state: an already-queued target never re-enters.
    private void enqueuePending(uint index, ref OpSlot slot) @safe nothrow @nogc
    {
        slot.state = OpState.cancelQueued;
        slot.provenance = CancelProvenance.explicit_;
        slot.pendPrev = _pendTail;
        slot.pendNext = uint.max;
        if (_pendTail == uint.max)
            _pendHead = index;
        else
            _slab.slotAt(_pendTail).pendNext = index;
        _pendTail = index;
        ++_pendCount;
    }

    /// Removes `index` from the pending set in O(1) — before `release`, so
    /// natural completion of a queued target never leaves a stale link.
    private void unlinkPending(uint index, ref OpSlot slot) @safe nothrow @nogc
    {
        if (slot.pendPrev != uint.max)
            _slab.slotAt(slot.pendPrev).pendNext = slot.pendNext;
        else
            _pendHead = slot.pendNext;
        if (slot.pendNext != uint.max)
            _slab.slotAt(slot.pendNext).pendPrev = slot.pendPrev;
        else
            _pendTail = slot.pendPrev;
        slot.pendPrev = slot.pendNext = uint.max;
        --_pendCount;
    }

    /// The retry: submits queued cancellations in FIFO order while the
    /// reserved slot is free and the backend accepts. Runs at every drive
    /// point; never blocks, never spins.
    private void pumpPendingCancels()
    {
        if (testHoldCancels)
            return;
        while (_pendHead != uint.max && !_slab.reservedActive)
        {
            const index = _pendHead;
            auto slot = _slab.slotAt(index);
            assert(slot.state == OpState.cancelQueued,
                "pending set holds a non-queued slot");
            const target = OpToken.pack(index, slot.generation, slot.cls);
            if (!tryIssueCancel(target, *slot))
                return; // backend still full: retried at the next drive
            unlinkPending(index, *slot);
        }
    }

    /// Monoio "Ignored": the callback never runs; the slot and buffer are
    /// recycled silently on the terminal completion (SPEC §4.3). Orthogonal
    /// to cancellation progress: a queued or submitted cancel for this op
    /// still runs to its terminal CQE, so a detached non-completing read is
    /// still driven to completion and the loop can still drain.
    void detach(OpHandle h)
    {
        auto slot = _slab.resolve(h.token);
        if (slot is null)
            return;
        slot.detached = true;
    }

    /**
    One iteration (SPEC §5.4): flush → wait (≥ 1 completion or `timeout`) →
    drain-and-dispatch. Callbacks run on this thread and may submit freely,
    but must not re-enter `runOnce`.
    */
    IoResult!RunStatus runOnce(Duration timeout = Duration.max)
    in (!_dispatching, "runOnce is not reentrant — callbacks must not drive the loop")
    {
        // Queued cancellations are retried before any wait — a stopped drive
        // still performs this one nonblocking retry, so `stop()` never
        // strands a cancel that a later drive would have submitted.
        if (_stopRequested)
        {
            pumpPendingCancels();
            return ioOk(RunStatus.stopped);
        }
        return driveOnce(timeout);
    }

    // `runOnce`, whether or not a stop is requested.
    private IoResult!RunStatus driveOnce(Duration timeout = Duration.max)
    in (!_dispatching, "runOnce is not reentrant — callbacks must not drive the loop")
    {
        pumpPendingCancels();
        if (_slab.liveCount == 0)
            return ioOk(RunStatus.drained);

        KernelTimespec deadline;
        const(KernelTimespec)* deadlinePtr = null;
        if (timeout != Duration.max)
        {
            long secs, nsecs;
            timeout.split!("seconds", "nsecs")(secs, nsecs);
            deadline = KernelTimespec(secs, nsecs);
            deadlinePtr = &deadline;
        }
        auto waited = _backend.submitAndWait(1, deadlinePtr);
        // EINTR is a spurious wakeup (a signal — e.g. the GC's suspend —
        // interrupted the wait), not a failure; EAGAIN/EBUSY are ring
        // backpressure: drain whatever did arrive and report the iteration;
        // callers loop anyway. Anything else is a hard backend fault.
        if (waited.hasError && !isBackpressure(waited.error.code))
            fatal(waited.error);

        uint n;
        {
            _dispatching = true;
            scope (exit) _dispatching = false;
            n = _backend.reap((ref const RawCompletion c) { dispatch(c); });
        }
        // Dispatch freed the reserved slot and backend queue space: retry
        // before the caller can park again.
        pumpPendingCancels();
        return ioOk(n > 0 ? RunStatus.dispatched : RunStatus.timedOut);
    }

    /// Ring/queue backpressure — retried, never fatal.
    private static bool isBackpressure(int errnoValue) @safe pure nothrow @nogc
    {
        import core.stdc.errno : EBUSY;

        return errnoValue == EAGAIN || errnoValue == EBUSY
            || errnoValue == EINTR || errnoValue == ENOBUFS;
    }

    /// The implicit retry flush: backpressure is tolerated (the caller's
    /// retry decides), a hard error reaches the fatal hook at once.
    private void flushOrDie()
    {
        if (testFlushErrno != 0)
            fatal(ioError(testFlushErrno, OpKind.none, IoErrorStage.submit,
                "injected flush failure"));
        auto flushed = _backend.flush();
        if (flushed.hasError && !isBackpressure(flushed.error.code))
            fatal(flushed.error);
    }

    static if (hasNativeHostWait!Backend)
    {
        /**
        One integrated iteration for an OS-owned native host source.

        `host.dispatchPending()` drains native callbacks without running
        application code. `host.wait(completionHandle, timeoutMs)` performs
        the platform's one combined blocking wait and returns `IoResult!bool`:
        `true` for native/completion readiness and `false` for timeout.

        Event Horizon owns the ordering and deadline. In particular it resets
        the backend's level signal *before* a closing zero-time completion
        drain, so neither a queued completion nor one racing the drain can be
        lost. This is the Win32/AppKit embedding seam; WSI does not grow a
        second scheduler, timer wheel, or completion queue.
        */
        IoResult!RunStatus runHostedOnce(Host)(ref Host host,
            Duration timeout = Duration.max)
        if (__traits(compiles, {
            bool dispatched = host.dispatchPending();
            IoResult!bool waited = host.wait(cast(void*) null, uint.max);
        }))
        {
            if (_stopRequested)
                return ioOk(RunStatus.stopped);

            // A host that can service this loop from inside a native modal
            // phase (Win32 move/size loops, AppKit modal sessions) learns
            // which loop drives it, by presence.
            static if (is(typeof(host.noteHostLoop(this))))
                host.noteHostLoop(this);

            bool hostWork = host.dispatchPending();
            auto first = runOnce(Duration.zero);
            if (first.hasError)
                return first;
            if (first.value == RunStatus.stopped)
                return first;
            if (hostWork || first.value == RunStatus.dispatched)
                return ioOk(RunStatus.dispatched);

            // Reset first, then drain: work queued before the reset is found
            // by the drain; work queued after it restores the event signal.
            _backend.prepareNativeHostDrain();
            auto repaired = runOnce(Duration.zero);
            if (repaired.hasError)
                return repaired;
            if (repaired.value == RunStatus.stopped)
                return repaired;
            if (repaired.value == RunStatus.dispatched)
                return repaired;

            uint timeoutMs = durationToHostMilliseconds(timeout);
            timeoutMs = _backend.nativeHostWaitTimeout(timeoutMs);
            auto waited = host.wait(_backend.nativeHostWaitHandle(), timeoutMs);
            if (waited.hasError)
                return ioErr!RunStatus(waited.error);

            hostWork = host.dispatchPending();
            auto after = runOnce(Duration.zero);
            if (after.hasError)
                return after;
            if (after.value == RunStatus.stopped)
                return after;
            return ioOk(waited.value || hostWork
                    || after.value == RunStatus.dispatched
                ? RunStatus.dispatched : RunStatus.timedOut);
        }
    }

    /// Runs until `stop()` or until drained (no live user/timer ops — an
    /// armed waker alone does not keep `run()` alive; SPEC §5.6).
    IoResult!void run()
    {
        for (;;)
        {
            if (inFlight == 0)
                return ioOk();
            auto r = runOnce();
            if (r.hasError)
                return ioErr!void(r.error);
            final switch (r.value)
            {
                case RunStatus.dispatched:
                case RunStatus.timedOut:
                    continue;
                case RunStatus.stopped:
                    _stopRequested = false;
                    return ioOk();
                case RunStatus.drained:
                    return ioOk();
            }
        }
    }

    /// Makes the next `runOnce` return `stopped`. Loop-thread callable
    /// (callbacks may call it); to stop from another thread, set it up as
    /// `loop.stop()` on the loop thread's behalf is not possible — instead
    /// pair a shared flag with `waker().wake()` (SPEC §5.4/§5.6).
    void stop()
    {
        _stopRequested = true;
    }

    // ── the external waker (SPEC §5.6) ──────────────────────────────────
    // Native path first (O29): EVFILT_USER / FUTEX_WAIT / IOCP post, no
    // armed pipe or eventfd. The portable fd path serves a backend with no
    // nativeWaker, and one whose native wake cannot arm on this kernel
    // (uring below 6.7: no futex operations). A backend with neither has no
    // waker().

    version (Posix)
        private enum bool fdWaker = canSubmitOp!(Backend, OpRead);
    else
        private enum bool fdWaker = false;

    static if (hasNativeWake!Backend || fdWaker)
    {
        /**
        Returns the thread-safe wake handle, arming the wake source on first
        call: the backend's native wake where it can arm, else the wake
        channel. The routing slot is `OpClass.wake` infrastructure: excluded
        from `inFlight`, invisible to `run()`'s drained decision — but
        `runOnce(timeout)` on an otherwise-empty loop DOES wait, which is the
        "park until something external happens" entry point.
        */
        IoResult!Waker waker()
        {
            if (_wakeArmed)
                return ioOk(armedWaker());
            static if (hasNativeWake!Backend)
                if (_nativeWakeAllowed && canArmNativeWake(_backend))
                    return armNativeWaker();
            static if (fdWaker)
                return armFdWaker();
            else
                return ioErr!Waker(38 /* ENOSYS */, OpKind.nop, IoErrorStage.setup,
                    "the backend's wake cannot arm on this host");
        }

        private Waker armedWaker() => Waker(_wakeCell);

        /// The cell comes first, so running out of memory leaves nothing
        /// armed. The arming paths fill in its target once they succeed.
        private IoResult!(WakeCell*) newWakeCell()
        {
            auto cell = WakeCell.create(WakeTarget.init);
            if (cell is null)
                return ioErr!(WakeCell*)(ENOMEM, OpKind.nop, IoErrorStage.setup,
                    "waker cell allocation failed");
            return ioOk(cell);
        }

        /// Frees a cell no `Waker` was ever made from.
        private static void dropWakeCell(WakeCell* cell) @trusted nothrow @nogc
        {
            import core.memory : pureFree;

            pureFree(cell);
        }
    }

    static if (hasNativeWake!Backend)
    {
        private IoResult!Waker armNativeWaker()
        {
            auto cell = newWakeCell();
            if (cell.hasError)
                return ioErr!Waker(cell.error);
            const token = _slab.acquire(OpKind.nop, OpClass.wake, null, null);
            if (!token)
            {
                dropWakeCell(cell.value);
                return ioErr!Waker(ENOBUFS, OpKind.nop, IoErrorStage.submit,
                    "op slab full");
            }
            auto target = _backend.nativeWaker(token);
            if (!target)
            {
                _slab.release(token);
                dropWakeCell(cell.value);
                return ioErr!Waker(ENOBUFS, OpKind.nop, IoErrorStage.submit,
                    "backend wake-op slab full");
            }
            cell.value.target = target;
            _wakeToken = token;
            _wakeCell = cell.value;
            _wakeNative = true;
            _wakeArmed = true;
            return ioOk(Waker(_wakeCell));
        }
    }

    static if (fdWaker)
    {
        private IoResult!Waker armFdWaker()
        {
            if (_wakeReadFd < 0)
            {
                auto opened = openWakeFds();
                if (opened.hasError)
                    return ioErr!Waker(opened.error);
            }
            auto cell = newWakeCell();
            if (cell.hasError)
                return ioErr!Waker(cell.error);
            const token = _slab.acquire(OpKind.read, OpClass.wake, null, null);
            if (!token)
            {
                dropWakeCell(cell.value);
                return ioErr!Waker(ENOBUFS, OpKind.read, IoErrorStage.submit,
                    "op slab full");
            }
            auto slot = _slab.resolve(token);
            // The drain target lives in the slot's operand store — slab
            // memory, address-stable for the loop's whole life (§4.1).
            slot.pinned = (() @trusted => Buf.fromForeign(slot.operands.wake[], null))();
            if (!trySubmitWithRetry(OpRead(_wakeReadFd, Buf.init, ulong.max),
                    token, *slot))
            {
                _slab.release(token);
                dropWakeCell(cell.value);
                return ioErr!Waker(EAGAIN, OpKind.read, IoErrorStage.submit,
                    "submission queue full");
            }
            cell.value.target = WakeTarget(_wakeWriteFd);
            _wakeCell = cell.value;
            _wakeArmed = true;
            return ioOk(Waker(_wakeCell));
        }
    }

    /// User and timer ops currently in flight (an armed waker is excluded —
    /// infrastructure, not work; SPEC §5.6).
    uint inFlight() const => _slab.liveCount - (_wakeArmed ? 1 : 0);

    /// `true` after a successful `waker()` until `destroy`. An armed waker
    /// is a valid wait point for parked fibers (SPEC §5.6) — `run()` must
    /// not treat that as deadlock.
    bool wakerArmed() const @safe pure nothrow @nogc => _wakeArmed;

    /**
    Whether a wake completion was dispatched since the last call, which
    clears it. A reap outside the owner's wait (`submitHeld`'s retry, or
    a busy tick's, fiber-parker.md EFP9 and EFP22) can consume the wake
    that announced a post the owner has not drained yet, or an idle nudge
    that carries no post at all; the owner asks before it parks.
    */
    bool takeWakeDispatched() @safe pure nothrow @nogc
    {
        const was = _wakeDispatched;
        _wakeDispatched = false;
        return was;
    }

    /// The loop's monotonic clock.
    MonoTime now() const => MonoTime.currTime;

private:
    static uint durationToHostMilliseconds(Duration timeout)
        @safe pure nothrow @nogc
    {
        if (timeout == Duration.max)
            return uint.max;
        if (timeout <= Duration.zero)
            return 0;

        long seconds, nanoseconds;
        timeout.split!("seconds", "nsecs")(seconds, nanoseconds);
        const ulong millis = cast(ulong) seconds * 1000
            + cast(ulong)(nanoseconds / 1_000_000)
            + cast(ulong)(nanoseconds % 1_000_000 != 0);
        // uint.max is the Win32 INFINITE sentinel, so the largest finite
        // timeout is one less.
        return millis >= uint.max ? uint.max - 1 : cast(uint) millis;
    }

    bool trySubmitWithRetry(Op)(in Op op, OpToken token, ref OpSlot slot)
    {
        if (_backend.trySubmit(op, token, slot))
            return true;
        flushOrDie(); // one implicit retry (SPEC §5.2); a hard error is fatal
        return _backend.trySubmit(op, token, slot);
    }

    void dispatch(ref const RawCompletion raw)
    {
        const token = OpToken(raw.userData);
        auto slot = _slab.resolve(token);
        if (slot is null)
            return; // stale generation: a recycled slot's late completion

        // A futex wait's linked timeout (`FutexDeadline`) names its wait's
        // slot. An expiry records why the wait was cancelled; nothing else
        // is owed. One that arrives after the wait's completion released the
        // slot carries the old generation and never resolves.
        if (token.cls == OpClass.linkTimeout)
        {
            if (raw.res == -ETIME && slot.provenance == CancelProvenance.none)
                slot.provenance = CancelProvenance.deadline;
            return;
        }

        // The persistent wake op (SPEC §5.6): drain consumed; re-arm unless
        // tearing down. Wakes carry no payload by design.
        if (slot.cls == OpClass.wake)
        {
            _wakeDispatched = true;
            static if (fdWaker)
            if (!wakeIsNative)
            {
                if (_wakeShutdown || raw.res < 0)
                {
                    _slab.release(token);
                    _wakeArmed = false;
                }
                else if (!trySubmitWithRetry(
                        OpRead(_wakeReadFd, Buf.init, ulong.max), token, *slot))
                {
                    // SQ full even after a flush — degrade: the handle stays
                    // valid (writes accumulate); a later waker() re-arms.
                    _slab.release(token);
                    _wakeArmed = false;
                }
            }
            // A native wake keeps no armed op; nothing to re-arm. A backend
            // whose wake op failed in a way it does not re-arm on has no wake
            // source left, and re-arming would only repeat the failure: that
            // is a hard backend failure (SPEC §5.2, §5.6).
            static if (is(typeof(_backend.wakeFailure()) : int))
                if (wakeIsNative)
                    if (const failure = _backend.wakeFailure())
                        fatal(ioError(failure, OpKind.futexWait,
                            IoErrorStage.completion, "the native wake op failed"));
            return;
        }

        // The internal cancel completion frees the reserved slot — its own
        // lifecycle, never the user free list — and lets the next queued
        // cancellation go out.
        if (slot.cls == OpClass.internal)
        {
            assert(_cancelInFlight != 0,
                "internal cancellation completion accounting underflow");
            --_cancelInFlight;
            _slab.releaseCancelSlot(token);
            pumpPendingCancels();
            return;
        }

        const flags = _backend.mapFlags(raw.rawFlags);
        const isFinal = (flags & CompletionFlags.more) == 0;

        // A terminal completion that wins against a still-queued cancel
        // leaves the pending set BEFORE the slot is released and before the
        // callback (which may reuse the index at once). A nonterminal
        // multishot CQE keeps the links: only the terminal one unlinks.
        if (isFinal && slot.state == OpState.cancelQueued)
            unlinkPending(token.index, *slot);

        if (slot.detached)
        {
            if (isFinal)
                _slab.release(token);
            return;
        }

        Completion done;
        done.token = token;
        done.kind = slot.kind;
        done.res = raw.res;
        done.flags = flags;

        // A timer's expiry is its success, not an error.
        if (slot.kind == OpKind.timeout && raw.res == -ETIME)
            done.res = 0;

        // A wait its linked timeout cancelled has timed out; only an explicit
        // cancellation reports `-ECANCELED`. The timeout's own completion may
        // not have arrived yet, so the provenance alone cannot say.
        if (slot.linkedTimeout && raw.res == -ECANCELED
            && slot.provenance != CancelProvenance.explicit_)
            done.res = -ETIME;

        // A buffer-selecting recv: recover the kernel-chosen buffer id from
        // the raw flags (SPEC §6.4); the caller leases it from the ring.
        if (flags & CompletionFlags.bufferSelected)
            done.bufferId = Backend.selectedBufferId(raw.rawFlags);

        if (isFinal)
            done.buf = move(slot.pinned);

        // Receive paths: the valid-byte count comes from the completion. Zero
        // counts too (an empty datagram, the end of a stream): the length the
        // caller submitted with describes other bytes.
        if (raw.res >= 0 && !done.buf.empty
            && (slot.kind == OpKind.read || slot.kind == OpKind.recv
                || slot.kind == OpKind.recvFrom))
            done.buf.length = cast(uint) raw.res <= done.buf.capacity
                ? cast(uint) raw.res : done.buf.capacity;

        // The datagram source address is read from the POSIX msghdr the
        // RECVMSG lowering filled (peer backends without recvmsg skip this).
        version (Posix)
        if (slot.kind == OpKind.recvFrom)
        {
            done.peer = slot.peerOut;
            done.peer.len = slot.operands.msg.hdr.msg_namelen;

            // The kernel drops what did not fit, and `res` counts only what
            // did: without this a cut datagram looks like a whole one.
            if (slot.operands.msg.hdr.msg_flags & MSG_TRUNC)
                done.res = -EMSGSIZE;
        }

        const cb = slot.callback;
        auto ctx = slot.ctx;
        if (isFinal)
            _slab.release(token); // before the callback: it may submit anew

        // The one deliberate trust boundary of tier A: callback pointers are
        // caller-provided `nothrow @nogc` function pointers (the C-ABI
        // floor); their bodies own the safety of their `ctx` cast.
        if (cb !is null)
            (() @trusted => cb(ctx, done))();
        // done.buf recycles to its origin here unless the callback moved it.
    }

    static if (fdWaker)
    {
        /// Opens the wake channel: an eventfd on Linux (8-byte counter,
        /// coalescing by construction), a non-blocking pipe elsewhere.
        IoResult!void openWakeFds() @trusted nothrow @nogc
        {
            version (linux)
            {
                import core.sys.linux.sys.eventfd : EFD_CLOEXEC, EFD_NONBLOCK, eventfd;

                const fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
                if (fd < 0)
                    return ioErr!void(24 /* EMFILE */, OpKind.read,
                        IoErrorStage.setup, "eventfd failed");
                _wakeReadFd = fd;
                _wakeWriteFd = fd;
                return ioOk();
            }
            else
            {
                import core.sys.posix.fcntl : F_SETFD, F_SETFL, FD_CLOEXEC,
                    O_NONBLOCK, fcntl;
                import core.sys.posix.unistd : pipe;

                int[2] fds;
                if (pipe(fds) != 0)
                    return ioErr!void(24 /* EMFILE */, OpKind.read,
                        IoErrorStage.setup, "wake pipe failed");
                foreach (fd; fds)
                    cast(void) fcntl(fd, F_SETFD, FD_CLOEXEC);
                cast(void) fcntl(fds[1], F_SETFL, O_NONBLOCK);
                _wakeReadFd = fds[0];
                _wakeWriteFd = fds[1];
                return ioOk();
            }
        }

        /// Unwinds the armed wake read by self-waking (the read completes
        /// normally; the dispatch branch releases instead of re-arming) —
        /// no cancel machinery, identical on every fd backend.
        void disarmFdWaker() @trusted
        {
            if (_wakeArmed)
            {
                _wakeShutdown = true;
                WakeTarget(_wakeWriteFd).wake();
                while (_wakeArmed)
                {
                    auto waited = _backend.submitAndWait(1, null);
                    if (waited.hasError)
                        break; // leak the slot rather than hang teardown
                    cast(void) _backend.reap(
                        (ref const RawCompletion c) { dispatch(c); });
                }
                _wakeShutdown = false;
            }
            closeWakeFds();
        }

        void closeWakeFds() @trusted nothrow @nogc
        {
            import core.sys.posix.unistd : close;

            if (_wakeReadFd >= 0)
                cast(void) close(_wakeReadFd);
            if (_wakeWriteFd >= 0 && _wakeWriteFd != _wakeReadFd)
                cast(void) close(_wakeWriteFd);
            _wakeReadFd = -1;
            _wakeWriteFd = -1;
        }
    }

    static if (hasNativeWake!Backend)
    {
        /// The native wake keeps no armed op — just release the routing slot.
        void disarmNativeWaker() @safe nothrow @nogc
        {
            if (!_wakeArmed)
                return;
            _slab.release(_wakeToken);
            _wakeToken = OpToken.init;
            _wakeNative = false;
            _wakeArmed = false;
        }
    }

    /// Whether the armed waker is the backend's native wake.
    bool wakeIsNative() const @safe pure nothrow @nogc
    {
        static if (hasNativeWake!Backend)
            return _wakeNative;
        else
            return false;
    }

    void disarmWaker()
    {
        // Before anything the wake touches is closed: a `Waker` copy may
        // outlive the loop, and from here on it does nothing.
        if (_wakeCell !is null)
        {
            _wakeCell.retire();
            _wakeCell = null;
        }
        static if (hasNativeWake!Backend)
            if (_wakeNative)
                disarmNativeWaker();
        static if (fdWaker)
            disarmFdWaker();
    }

    Backend _backend;
    OpSlab!Allocator _slab;
    FatalHook _fatalHook;
    bool _open;
    /// Ops `submitHeld` has written: the fiber parker's ring parks. Counted in
    /// every build, as the test seams below are read in every build: this is a
    /// template, so a consumer instantiating it with `-unittest` must get the
    /// library's layout and code (build-graph BGV4).
    package uint heldSubmitted;
    bool _abandoned;
    bool _dispatching;
    bool _stopRequested;
    bool _wakeArmed;
    /// The armed waker's cell; never freed, retired by `disarmWaker`.
    WakeCell* _wakeCell;
    bool _nativeWakeAllowed = true;
    bool _wakeShutdown;
    /// A wake completion was dispatched (`takeWakeDispatched`).
    bool _wakeDispatched;
    uint _cancelInFlight;
    /// The pending-cancel set: a doubly linked list threaded through the
    /// slots' `pendPrev`/`pendNext` (indices; `uint.max` = none), FIFO.
    uint _pendHead = uint.max;
    uint _pendTail = uint.max;
    uint _pendCount;

    /// Test seams: hold every cancel on the pending set (queue
    /// mechanics), and make the next implicit flush fail hard.
    package bool testHoldCancels;
    package int testFlushErrno;
    /// Test seam: the backend, for a test that drives it below the loop.
    package ref Backend testBackend() return @safe pure nothrow @nogc => _backend;
    static if (fdWaker)
    {
        int _wakeReadFd = -1;
        int _wakeWriteFd = -1;
    }
    static if (hasNativeWake!Backend)
    {
        OpToken _wakeToken;
        bool _wakeNative; /// the armed waker is the native one
    }
}

version (linux)  :  // tests drive the uring backend directly

version (unittest)
{
    import sparkles.event_horizon.errors : ioError, skipReason;

    /// Creates a loop for a test, or SKIPs it (no io_uring / old kernel).
    /// Call before arming any `scope (exit)`: it does not return on the skip.
    private void createOrSkip(ref DefaultLoop loop, LoopConfig cfg = LoopConfig())
        @safe nothrow @nogc
    {
        import sparkles.test_runner.skip : skipTest;
        auto r = DefaultLoop.create(loop, cfg);
        if (r.hasError)
        {
            // Asserted before the skip, and deliberately not folded into it:
            // §3.4 says creation can only fail these two ways, so a violated
            // contract must still fail the test rather than be laundered
            // into a skip.
            assert(r.error.stage == IoErrorStage.setup
                || r.error.stage == IoErrorStage.probe);
            skipTest(skipReason(r.error));
        }
    }
}

@("loop.nop.callbackRoundTrip")
@safe nothrow @nogc
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);

    static struct Seen
    {
        int calls;
        int res = int.min;
    }

    static void onDone(void* ctx, ref Completion done) nothrow @nogc
    {
        auto seen = cast(Seen*) ctx;
        ++seen.calls;
        seen.res = done.res;
        assert(done.kind == OpKind.nop);
        assert(done.isFinal);
    }

    Seen seen;
    auto h = (() @trusted => loop.submit(OpNop(), &onDone, &seen))();
    assert(h.hasValue);
    assert(loop.inFlight == 1);

    auto status = loop.runOnce();
    assert(status.hasValue && status.value == RunStatus.dispatched);
    assert(seen.calls == 1);
    assert(seen.res == 0);
    assert(loop.inFlight == 0);
}

@("loop.timer.firesWithSuccess")
@safe nothrow @nogc
unittest
{
    import core.time : msecs;

    DefaultLoop loop;
    createOrSkip(loop);

    static void onTimer(void* ctx, ref Completion done) nothrow @nogc
    {
        auto fired = cast(int*) ctx;
        ++*fired;
        assert(done.kind == OpKind.timeout);
        assert(done.res == 0, "expiry is success");
    }

    int fired;
    const before = loop.now();
    auto h = (() @trusted => loop.submitAfter(5.msecs, &onTimer, &fired))();
    assert(h.hasValue);

    auto r = loop.run();
    assert(!r.hasError);
    assert(fired == 1);
    assert(loop.now() - before >= 5.msecs);
}

@("loop.typedContext.timerAndCancellation") @system unittest
{
    import core.time : msecs, minutes;

    struct State { int calls; int result; }
    static void record(ref State state, ref Completion done) nothrow @nogc
    {
        ++state.calls;
        state.result = done.res;
    }
    DefaultLoop loop;
    createOrSkip(loop);
    scope(exit) loop.destroy();
    State expiry;
    assert(loop.submitAfter!record(1.msecs, expiry).hasValue);
    assert(!loop.run().hasError);
    assert(expiry.calls == 1 && expiry.result == 0);
    State cancelled;
    auto pending = loop.submitAt!record(loop.now() + 1.minutes, cancelled);
    assert(pending.hasValue);
    assert(!loop.cancel(pending.value).hasError);
    assert(!loop.run().hasError);
    assert(cancelled.calls == 1 && cancelled.result == -ECANCELED);
    assert(loop.inFlight == 0);
}

@("loop.cancel.timerObservesEcanceled")
@safe nothrow @nogc
unittest
{
    import core.time : minutes;

    DefaultLoop loop;
    createOrSkip(loop);

    static struct Seen
    {
        int calls;
        int res;
    }

    static void onTimer(void* ctx, ref Completion done) nothrow @nogc
    {
        auto seen = cast(Seen*) ctx;
        ++seen.calls;
        seen.res = done.res;
    }

    Seen seen;
    auto h = (() @trusted => loop.submitAfter(1.minutes, &onTimer, &seen))();
    assert(h.hasValue);

    assert(!loop.cancel(h.value).hasError);

    // Drain: the cancelled timer's terminal CQE plus the internal cancel CQE.
    auto r = loop.run();
    assert(!r.hasError);
    assert(seen.calls == 1);
    assert(seen.res == -ECANCELED);
    assert(loop.inFlight == 0);
}

@("loop.detach.callbackNeverRuns")
@safe nothrow @nogc
unittest
{
    import core.time : msecs;

    DefaultLoop loop;
    createOrSkip(loop);

    static void onTimer(void* ctx, ref Completion) nothrow @nogc
    {
        ++*cast(int*) ctx;
    }

    int fired;
    auto h = (() @trusted => loop.submitAfter(1.msecs, &onTimer, &fired))();
    assert(h.hasValue);
    loop.detach(h.value);

    auto r = loop.run();
    assert(!r.hasError);
    assert(fired == 0, "detached op's callback must never run");
    assert(loop.inFlight == 0);
}

@("loop.cancelAndWait.isTeardownBarrier")
@safe nothrow @nogc
unittest
{
    import core.stdc.errno : ECANCELED;
    import core.time : minutes;

    DefaultLoop loop;
    createOrSkip(loop);

    static void onTimer(void* ctx, ref Completion done) nothrow @nogc
    {
        assert(done.res == -ECANCELED);
        ++*cast(int*) ctx;
    }

    int calls;
    auto h = (() @trusted => loop.submitAfter(1.minutes,
        &onTimer, &calls))();
    assert(h.hasValue);
    assert(!loop.cancel(h.value).hasError,
        "the barrier also joins an already-requested cancellation");
    assert(!loop.cancelAndWait(h.value).hasError);
    assert(calls == 1);
    assert(loop.inFlight == 0,
        "target and internal cancel completions form one teardown barrier");
}

@("loop.cancelAndWait.finishesWithAStopRequested")
@safe nothrow @nogc
unittest
{
    import core.stdc.errno : ECANCELED;
    import core.time : minutes;

    // A callback that the cancellation itself dispatches calls `stop`, before
    // the cancellation has even been submitted: the barrier still holds, and
    // the stop is there for whoever drives the loop next.
    static struct Seen
    {
        DefaultLoop* loop;
        int cancelled;
    }

    static void onTimer(void* ctx, ref Completion done) nothrow @nogc
    {
        assert(done.res == -ECANCELED);
        ++(cast(Seen*) ctx).cancelled;
    }

    static void onNop(void* ctx, ref Completion) nothrow @nogc
    {
        auto loop = (cast(Seen*) ctx).loop;
        loop.stop();
        loop.testHoldCancels = false;
    }

    DefaultLoop loop;
    createOrSkip(loop);
    auto seen = (() @trusted => Seen(&loop))();
    auto target = (() @trusted => loop.submitAfter(1.minutes, &onTimer, &seen))();
    assert(target.hasValue);
    assert((() @trusted => loop.submit(OpNop(), &onNop, &seen))().hasValue);

    loop.testHoldCancels = true; // the nop comes back alone, and first
    assert(!loop.cancelAndWait(target.value).hasError);
    assert(seen.cancelled == 1 && loop.inFlight == 0);

    assert(loop.runOnce().value == RunStatus.stopped, "the stop is still requested");
    // And one requested before the barrier is no different.
    auto again = (() @trusted => loop.submitAfter(1.minutes, &onTimer, &seen))();
    assert(!loop.cancelAndWait(again.value).hasError);
    assert(seen.cancelled == 2 && loop.runOnce().value == RunStatus.stopped);
}

@("loop.cancelAndWait.waitsForEveryCancelInFlight")
@safe nothrow @nogc
unittest
{
    import core.time : minutes;

    // A target that is long over leaves only the cancels to wait for, one
    // that another `cancel` sent included: its completion is the kernel's to
    // deliver yet, and the barrier's promise is that nothing is.
    static void onDone(void*, ref Completion) nothrow @nogc {}

    DefaultLoop loop;
    createOrSkip(loop);
    auto over = (() @trusted => loop.submit(OpNop(), &onDone, null))();
    assert(over.hasValue);
    while (loop.inFlight != 0)
        assert(!loop.runOnce().hasError);

    auto other = (() @trusted => loop.submitAfter(1.minutes, &onDone, null))();
    assert(other.hasValue && !loop.cancel(other.value).hasError);
    assert(loop._cancelInFlight == 1);
    assert(!loop.cancelAndWait(over.value).hasError);
    assert(loop._cancelInFlight == 0);
    assert(loop.inFlight == 0, "its target went with it");
}

@("loop.read.pipeDeliversBytes")
@safe nothrow @nogc
unittest
{
    import sparkles.event_horizon.buffer : BufferPool;

    DefaultLoop loop;
    createOrSkip(loop);

    int[2] fds;
    if ((() @trusted {
        import core.sys.posix.unistd : pipe;

        return pipe(fds);
    })() != 0)
        return;
    scope (exit) () @trusted {
        import core.sys.posix.unistd : close;

        close(fds[0]);
        close(fds[1]);
    }();

    static immutable payload = cast(immutable ubyte[]) "event horizon";
    const wrote = (() @trusted {
        import core.sys.posix.unistd : write;

        return write(fds[1], payload.ptr, payload.length);
    })();
    assert(wrote == payload.length);

    BufferPool!() pool;
    assert(!BufferPool!().create(pool, 1, 64).hasError);

    static struct Seen
    {
        int calls;
        uint bytes;
        bool contentOk;
    }

    static void onRead(void* ctx, ref Completion done) nothrow @nogc
    {
        auto seen = cast(Seen*) ctx;
        ++seen.calls;
        auto r = done.result;
        if (r.hasError)
            return;
        seen.bytes = r.value;
        seen.contentOk = done.buf[] == payload[];
        // Not moving done.buf out: the loop recycles it to the pool.
    }

    Seen seen;
    auto acquired = pool.acquire();
    assert(acquired.hasValue);
    auto h = (() @trusted => loop.submit(
        OpRead(fds[0], move(acquired.value), ulong.max), &onRead, &seen))();
    assert(h.hasValue);

    auto r = loop.run();
    assert(!r.hasError);
    assert(seen.calls == 1);
    assert(seen.bytes == payload.length);
    assert(seen.contentOk);
    assert(pool.available == 1, "un-moved completion buffer recycles to the pool");
}

@("loop.stop.fromCallback")
@safe nothrow @nogc
unittest
{
    import core.time : minutes;

    DefaultLoop loop;
    createOrSkip(loop);

    static void onFirst(void* ctx, ref Completion) nothrow @nogc
    {
        (cast(DefaultLoop*) ctx).stop();
    }

    // A long-lived second op keeps the loop from draining; stop() must end
    // run() anyway.
    static void onNever(void*, ref Completion) nothrow @nogc
    {
    }

    auto sentinel = (() @trusted => loop.submitAfter(1.minutes, &onNever, null))();
    assert(sentinel.hasValue);
    auto first = (() @trusted => loop.submit(OpNop(), &onFirst, &loop))();
    assert(first.hasValue);

    auto r = loop.run();
    assert(!r.hasError);
    assert(loop.inFlight == 1, "the sentinel is still armed");

    // Tidy: cancel the sentinel and drain so destroy()'s contract holds.
    assert(!loop.cancel(sentinel.value).hasError);
    assert(!loop.run().hasError);
    assert(loop.inFlight == 0);
}

@("loop.drained.immediately")
@safe nothrow @nogc
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);

    auto status = loop.runOnce();
    assert(status.hasValue && status.value == RunStatus.drained);
    assert(!loop.run().hasError);
}

@("loop.registeredBuffers.fixedReadPath")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;
    import sparkles.event_horizon.buffer : BufferPool, BufOrigin;

    DefaultLoop loop;
    createOrSkip(loop);

    if (!loop.caps().registeredBuffers)
    {
        // Tear down explicitly: an `Error` unwinding out of a `nothrow` frame
        // is not guaranteed to run destructors, so the usual RAII teardown
        // cannot be relied on here. `destroy` is idempotent, so calling it
        // and letting `~this` run too is correct.
        loop.destroy();
        skipTest("registered buffers unsupported");
    }

    BufferPool!() pool;
    assert(!BufferPool!().create(pool, 2, 64).hasError);
    assert(!pool.register(loop).hasError);
    scope (exit) cast(void) loop.unregisterBuffers();

    // Acquired buffers now carry the registered origin — lowering picks
    // READ_FIXED automatically.
    auto acquired = pool.acquire();
    assert(acquired.hasValue);
    assert(acquired.value.origin == BufOrigin.registered);
    assert(acquired.value.bufIndex < 2);

    int[2] fds;
    if ((() @trusted {
        import core.sys.posix.unistd : pipe;

        return pipe(fds);
    })() != 0)
        return;
    scope (exit) () @trusted {
        import core.sys.posix.unistd : close;

        close(fds[0]);
        close(fds[1]);
    }();

    static immutable payload = cast(immutable ubyte[]) "fixed buffer";
    const wrote = (() @trusted {
        import core.sys.posix.unistd : write;

        return write(fds[1], payload.ptr, payload.length);
    })();
    assert(wrote == payload.length);

    static struct Seen
    {
        int calls;
        uint bytes;
        bool ok;
    }

    static void onRead(void* ctx, ref Completion done) nothrow @nogc
    {
        auto seen = cast(Seen*) ctx;
        ++seen.calls;
        auto r = done.result;
        if (r.hasError)
            return;
        seen.bytes = r.value;
        seen.ok = done.buf[] == payload[];
    }

    Seen seen;
    auto h = (() @trusted => loop.submit(
        OpRead(fds[0], move(acquired.value), ulong.max), &onRead, &seen))();
    assert(h.hasValue);
    assert(!loop.run().hasError);
    assert(seen.calls == 1 && seen.bytes == payload.length && seen.ok,
        "READ_FIXED delivered the bytes through the registered buffer");
}

/// Two loopback UDP sockets and the one buffer every datagram between
/// them lands in, so each meets the length the previous one left behind.
version (unittest)
private struct Datagrams
{
    import sparkles.event_horizon.net : SockAddr;

    int receiver = -1;
    int sender = -1;
    SockAddr to;
    SockAddr from;
    ubyte[8] store;

    // The last completion.
    int calls;
    IoResult!uint result = ioOk(uint.max);
    Buf buf;
    SockAddr peer;

    @disable this(this);

    ~this() @system nothrow @nogc
    {
        import core.sys.posix.unistd : close;

        const int[2] fds = [receiver, sender];
        foreach (fd; fds)
            if (fd >= 0)
                close(fd);
    }

    void open() @system
    {
        import core.sys.posix.sys.socket : AF_INET, SOCK_DGRAM, socket;

        receiver = socket(AF_INET, SOCK_DGRAM, 0);
        sender = socket(AF_INET, SOCK_DGRAM, 0);
        assert(receiver >= 0 && sender >= 0);
        to = bindLoopback(receiver);
        from = bindLoopback(sender);
        buf = Buf.fromForeign(store[], null);
    }

    private static SockAddr bindLoopback(int fd) @system
    {
        import core.sys.posix.sys.socket : bind, getsockname, sockaddr, socklen_t;
        import sparkles.event_horizon.net : ipv4;

        auto at = ipv4("127.0.0.1", 0); // port 0: the kernel picks one
        assert(bind(fd, cast(const(sockaddr)*) at.storage.ptr, at.len) == 0);
        socklen_t len = at.storage.length;
        assert(getsockname(fd, cast(sockaddr*) at.storage.ptr, &len) == 0);
        at.len = len;
        return at;
    }

    /// Sends `datagram` and receives it.
    void exchange(ref DefaultLoop loop, string datagram) @system
    {
        import core.sys.posix.sys.socket : sendto, sockaddr;

        static void onDatagram(void* ctx, ref Completion done) nothrow @nogc
        {
            auto self = cast(Datagrams*) ctx;
            ++self.calls;
            self.result = done.result;
            self.buf = move(done.buf);
            self.peer = done.peer;
        }

        assert(sendto(sender, datagram.ptr, datagram.length, 0,
            cast(const(sockaddr)*) to.storage.ptr, to.len) == datagram.length);
        calls = 0;
        assert(loop.submit(OpRecvFrom(receiver, move(buf)), &onDatagram, &this).hasValue);
        assert(!loop.run().hasError);
        assert(calls == 1);
        assert(peer == from, "the source address comes with every datagram");
    }

    /// Checks that the last datagram arrived whole, as `expected`.
    void checkWhole(string expected) @system
    {
        assert(result.hasValue && result.value == expected.length);
        assert(buf[] == cast(const(ubyte)[]) expected);
    }
}

@("loop.recvFrom.theBufferHoldsExactlyTheDatagram")
@system
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);
    Datagrams d;
    d.open();

    // The empty ones come first and after a full buffer.
    static immutable string[5] datagrams = ["", "exactfit", "", "abc", ""];
    foreach (sent; datagrams)
    {
        d.exchange(loop, sent);
        d.checkWhole(sent);
    }
}

@("loop.recvFrom.aDatagramLargerThanTheBufferIsAnError")
@system
unittest
{
    import core.stdc.errno : EMSGSIZE;

    DefaultLoop loop;
    createOrSkip(loop);
    Datagrams d;
    d.open();

    d.exchange(loop, "oversized");
    assert(d.result.hasError, "the datagram was cut silently");
    assert(d.result.error.code == EMSGSIZE);
    assert(d.buf[] == cast(const(ubyte)[]) "oversize", "what did fit is readable");

    // The loss stays with its own datagram.
    d.exchange(loop, "exactfit");
    d.checkWhole("exactfit");
}

version (unittest)
private void wakeFromAnotherThread(ref DefaultLoop loop, Waker waker) @system
{
    import core.thread : Thread;
    import core.time : msecs, seconds;

    // A foreign thread wakes the loop after a delay; the blocked wait must
    // return well before its own deadline.
    auto t = new Thread({
        Thread.sleep(20.msecs);
        waker.wake();
    });
    t.start();

    const before = loop.now();
    // Spurious EINTR wakeups (the GC suspending this thread while parked in
    // io_uring_enter — tests run in parallel) surface as timedOut; loop
    // until the real wake arrives.
    RunStatus st;
    do
    {
        auto status = loop.runOnce(5.seconds);
        assert(status.hasValue);
        st = status.value;
    }
    while (st == RunStatus.timedOut && loop.now() - before < 5.seconds);
    const elapsed = loop.now() - before;
    t.join();

    assert(st == RunStatus.dispatched,
        "the wake surfaced as a dispatched iteration");
    assert(elapsed >= 15.msecs && elapsed < 2.seconds,
        "the wait ended on the wake, not the deadline");
}

@("loop.waker.crossThreadWakesBlockedWait")
@system
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);

    auto w = loop.waker();
    assert(w.hasValue);
    assert(loop.inFlight == 0, "an armed waker is not user work");
    assert(loop.wakeIsNative == loop.caps().futexOps,
        "the in-ring FUTEX_WAIT wherever the futex operations exist");
    wakeFromAnotherThread(loop, w.value);
}

@("loop.waker.nativeWakeOffUsesTheWakeChannel")
@system
unittest
{
    LoopConfig cfg;
    cfg.nativeWake = false;
    DefaultLoop loop;
    createOrSkip(loop, cfg);

    auto w = loop.waker();
    assert(w.hasValue);
    assert(!loop.wakeIsNative, "nativeWake = false keeps the eventfd");
    wakeFromAnotherThread(loop, w.value);
}

@("loop.waker.withoutFutexOpsUsesTheWakeChannel")
@system
unittest
{
    // A kernel below 6.7 has no futex operations: an in-ring FUTEX_WAIT
    // would complete at once and re-arm forever, and its wakes would reach
    // nobody. The loop wakes through the eventfd instead.
    import core.time : msecs, seconds;

    LoopConfig cfg;
    cfg.backend.hiddenOps = 1UL << OpKind.futexWait;
    DefaultLoop loop;
    createOrSkip(loop, cfg);
    assert(!loop.caps().futexOps);

    auto w = loop.waker();
    assert(w.hasValue);
    assert(!loop.wakeIsNative);
    wakeFromAnotherThread(loop, w.value);

    // Wakes before a wait coalesce, and an idle loop does not spin: with
    // nothing pending the next wait runs to its deadline.
    w.value.wake();
    w.value.wake();
    auto first = loop.runOnce(1.seconds);
    assert(first.hasValue && first.value == RunStatus.dispatched);
    auto idle = loop.runOnce(30.msecs);
    assert(idle.hasValue && idle.value == RunStatus.timedOut,
        "no wake op completes on its own");
    assert(!loop.run().hasError);
}

@("loop.waker.wakeBeforeWaitCoalesces")
@safe nothrow @nogc
unittest
{
    import core.time : seconds;

    DefaultLoop loop;
    createOrSkip(loop);

    auto w = loop.waker();
    assert(w.hasValue);

    // Several wakes before any wait: the next wait returns immediately,
    // exactly once — eventfd coalescing.
    w.value.wake();
    w.value.wake();
    w.value.wake();

    auto first = loop.runOnce(1.seconds);
    assert(first.hasValue && first.value == RunStatus.dispatched);

    // run() with only the armed waker left returns drained-equivalent
    // immediately: an armed waker alone is not work.
    assert(!loop.run().hasError);
    assert(loop.inFlight == 0);
}

/// A `Waker` may outlive its loop. `destroy` waits out a wake already
/// running on another thread, and once it returns a wake does nothing, even
/// when a new descriptor takes the number of the closed wake channel.
@("loop.waker.outlivesItsLoop")
@system
unittest
{
    import core.atomic : atomicLoad, atomicStore;
    import core.stdc.errno : EAGAIN, errno;
    import core.sys.linux.sys.eventfd : EFD_NONBLOCK, eventfd;
    import core.sys.posix.unistd : close, read;
    import core.thread : Thread;

    foreach (native; [true, false])
    {
        LoopConfig cfg;
        cfg.nativeWake = native;
        DefaultLoop loop;
        createOrSkip(loop, cfg);
        auto armed = loop.waker();
        assert(armed.hasValue);
        const w = armed.value;

        shared bool stop;
        auto waking = new Thread({
            while (!atomicLoad(stop))
                w.wake();
        }).start();
        loop.destroy();
        atomicStore(stop, true);
        waking.join();

        // The loop closed its ring and its wake channel; new descriptors
        // take the lowest free numbers, so these cover both.
        int[4] reused;
        foreach (ref fd; reused)
            assert((fd = eventfd(0, EFD_NONBLOCK)) >= 0);
        scope (exit)
            foreach (fd; reused)
                close(fd);
        w.wake();
        foreach (fd; reused)
        {
            ulong count;
            assert(read(fd, &count, count.sizeof) < 0 && errno == EAGAIN,
                "a retired waker wrote to a reused descriptor");
        }
    }
}

@("loop.pollAdd.multishotReadinessStream")
@safe nothrow @nogc
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);

    int[2] fds;
    if ((() @trusted {
        import core.sys.posix.unistd : pipe;

        return pipe(fds);
    })() != 0)
        return;
    scope (exit) () @trusted {
        import core.sys.posix.unistd : close;

        close(fds[0]);
        close(fds[1]);
    }();

    static struct Watch
    {
        int fires;
        bool sawMore;
        bool sawReadable;
        int readFd;
        DefaultLoop* loop;
        OpHandle handle;
    }

    static void onReady(void* ctx, ref Completion done) nothrow @nogc
    {
        auto w = cast(Watch*) ctx;
        if (done.res < 0)
            return; // the cancelled terminal completion
        ++w.fires;
        w.sawReadable |= (done.res & PollEvents.readable) != 0;
        w.sawMore |= !done.isFinal;
        // Drain the pipe so a level-triggered re-arm does not flood, then
        // end the stream after the first delivery.
        (() @trusted {
            import core.sys.posix.unistd : read;

            ubyte[8] sink;
            cast(void) read(w.readFd, sink.ptr, sink.length);
        })();
        cast(void) w.loop.cancel(w.handle);
    }

    Watch w;
    w.readFd = fds[0];
    w.loop = &loop;
    auto h = (() @trusted => loop.submit(
        OpPollAdd(fds[0], PollEvents.readable, true), &onReady, &w))();
    assert(h.hasValue);
    w.handle = h.value;

    const wrote = (() @trusted {
        import core.sys.posix.unistd : write;

        ubyte one = 1;
        return write(fds[1], &one, 1);
    })();
    assert(wrote == 1);

    assert(!loop.run().hasError);
    assert(w.fires >= 1, "readiness delivered");
    assert(w.sawReadable, "the completion res carries the ready mask");
    assert(w.sawMore, "multishot completions are flagged non-final");
    assert(loop.inFlight == 0);
}

@("loop.readMultishot.streamsIntoProvidedBuffers")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;
    import core.lifetime : move;
    import core.stdc.errno : ENOBUFS;
    import core.time : msecs;

    import sparkles.event_horizon.buffer : Buf, BufGroupId, BufRing;
    import sparkles.event_horizon.op : OpReadMultishot;

    DefaultLoop loop;
    createOrSkip(loop);
    if (!loop.caps().multishotRead)
    {
        loop.destroy(); // see loop.registeredBuffers.fixedReadPath
        skipTest("multishot read unsupported (Linux before 6.7)");
    }

    int[2] fds;
    if ((() @trusted {
        import core.sys.posix.fcntl : F_GETFL, F_SETFL, fcntl, O_NONBLOCK;
        import core.sys.posix.unistd : pipe;

        if (pipe(fds) != 0)
            return -1;
        return fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK);
    })() != 0)
        skipTest("pipe failed (descriptor limit)");
    bool writerOpen = true;
    scope (exit) () @trusted {
        import core.sys.posix.unistd : close;

        close(fds[0]);
        if (writerOpen)
            close(fds[1]);
    }();

    // Four 16-byte buffers, registered as group 9.
    BufRing!() ring;
    assert(!BufRing!().create(ring, BufGroupId(9), 4, 16).hasError);
    assert(!(() @trusted => loop.registerBufRing(ring.group.value,
        ring.entries, ring.ringAddr))().hasError);
    scope (exit) cast(void) loop.unregisterBufRing(ring.group.value);

    static struct Reads
    {
        BufRing!()* ring;
        ubyte[128] got;
        size_t length;
        uint reads;
        bool sawMore;
        bool ended;
        int endRes;
        bool hold;      // keep the leases, so the ring runs dry
        Buf[4] held;
        uint holding;
    }

    static void onRead(void* ctx, ref Completion done) nothrow @nogc
    {
        auto r = cast(Reads*) ctx;
        if (done.res > 0)
        {
            assert(done.flags & CompletionFlags.bufferSelected, "a read names its buffer");
            auto b = r.ring.lease(done.bufferId, cast(uint) done.res);
            r.got[r.length .. r.length + b.length] = b[];
            r.length += b.length;
            ++r.reads;
            if (r.hold)
                r.held[r.holding++] = move(b);
            else
                b.release();
        }
        r.sawMore |= !done.isFinal;
        if (done.isFinal)
        {
            r.ended = true;
            r.endRes = done.res;
        }
    }

    Reads r;
    () @trusted { r.ring = &ring; }(); // both outlive every completion: the loop drains first
    auto arm() @trusted => loop.submit(OpReadMultishot(fds[0], ring.group), &onRead, &r);
    bool runUntil(scope bool delegate() nothrow @nogc @safe done)
    {
        foreach (_; 0 .. 100)
        {
            if (done())
                return true;
            cast(void) loop.runOnce(10.msecs);
        }
        return done();
    }
    size_t write(size_t n) @trusted
    {
        import core.sys.posix.unistd : write;

        ubyte[128] bytes;
        foreach (i, ref b; bytes)
            b = cast(ubyte) i;
        return write(fds[1], bytes.ptr, n);
    }

    // Armed once, it reads each burst into a kernel-chosen buffer and stays
    // armed.
    assert(arm().hasValue);
    assert(write(10) == 10);
    assert(runUntil(() => r.length == 10));
    assert(r.sawMore && !r.ended, "a read leaves the stream armed");
    foreach (i; 0 .. 10)
        assert(r.got[i] == i);

    // With every buffer leased the stream ends with ENOBUFS, keeping the
    // bytes it could not read in the pipe; re-armed once the leases return,
    // it reads them in order.
    r.hold = true;
    assert(write(80) == 80);
    assert(runUntil(() => r.ended));
    assert(r.endRes == -ENOBUFS, "a dry ring ends the stream");
    assert(r.length == 10 + 64, "four buffers' worth read");
    foreach (ref b; r.held[0 .. r.holding])
        b.release();
    r.hold = false;
    r.holding = 0;
    r.ended = false;
    assert(arm().hasValue);
    assert(runUntil(() => r.length == 90));
    foreach (i; 0 .. 80)
        assert(r.got[10 + i] == i, "re-armed, the stream resumes in order");

    // The writer closes: end of file ends the stream.
    () @trusted {
        import core.sys.posix.unistd : close;

        close(fds[1]);
    }();
    writerOpen = false;
    assert(runUntil(() => r.ended));
    assert(r.endRes == 0, "end of file is a final zero-byte read");
    assert(loop.inFlight == 0);
}

@("loop.multishotAccept.streamsConnections")
@safe nothrow @nogc
unittest
{
    import sparkles.test_runner.skip : skipTest;
    DefaultLoop loop;
    createOrSkip(loop);

    if (!loop.caps().multishotAccept)
    {
        loop.destroy(); // see loop.registeredBuffers.fixedReadPath
        skipTest("multishot accept unsupported");
    }

    // A loopback listener.
    int listenFd;
    ushort port;
    if (!(() @trusted {
        import core.sys.posix.arpa.inet : htonl, ntohs;
        import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, sockaddr_in;
        import core.sys.posix.sys.socket;

        listenFd = socket(AF_INET, SOCK_STREAM, 0);
        if (listenFd < 0)
            return false;
        sockaddr_in a;
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(listenFd, cast(sockaddr*) &a, a.sizeof) != 0
            || listen(listenFd, 8) != 0)
            return false;
        socklen_t len = a.sizeof;
        getsockname(listenFd, cast(sockaddr*) &a, &len);
        port = ntohs(a.sin_port);
        return true;
    })())
        return;
    scope (exit) () @trusted {
        import core.sys.posix.unistd : close;

        close(listenFd);
    }();

    static struct Accepts
    {
        int count;
        bool sawMore;
        DefaultLoop* loop;
        OpHandle handle;
    }

    static void onAccept(void* ctx, ref Completion done) nothrow @nogc
    {
        auto a = cast(Accepts*) ctx;
        if (done.res < 0)
            return;
        ++a.count;
        if (!done.isFinal)
            a.sawMore = true; // CQE_F_MORE: the armed op stays live
        (() @trusted {
            import core.sys.posix.unistd : close;

            close(done.res); // close the accepted connection
        })();
        if (a.count >= 2)
            a.loop.cancel(a.handle); // stop the multishot stream
    }

    Accepts accepts;
    accepts.loop = &loop;
    auto h = (() @trusted => loop.submit(
        OpAcceptMultishot(listenFd), &onAccept, &accepts))();
    assert(h.hasValue);
    accepts.handle = h.value;

    // Two clients connect; one armed accept serves both.
    foreach (_; 0 .. 2)
        (() @trusted {
            import core.sys.posix.arpa.inet : htonl, htons;
            import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, sockaddr_in;
            import core.sys.posix.sys.socket;
            import core.sys.posix.unistd : close;

            const c = socket(AF_INET, SOCK_STREAM, 0);
            sockaddr_in a;
            a.sin_family = AF_INET;
            a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            a.sin_port = htons(port);
            cast(void) connect(c, cast(sockaddr*) &a, a.sizeof);
            close(c);
        })();

    assert(!loop.run().hasError);
    assert(accepts.count == 2, "one armed accept served both connections");
    assert(accepts.sawMore, "non-final completions carry CQE_F_MORE");
    assert(loop.inFlight == 0);
}

// ── guaranteed cancellation (SPEC §5.2) ─────────────────────────────────────

version (unittest)
{
    /// Cancellation-observing callback shared by the tests below.
    private struct Seen
    {
        int calls;
        int res;
    }

    private void onSeen(void* ctx, ref Completion done) nothrow @nogc
    {
        auto seen = cast(Seen*) ctx;
        ++seen.calls;
        seen.res = done.res;
    }

    private bool openPipe(ref int[2] fds) @trusted nothrow @nogc
    {
        import core.sys.posix.unistd : pipe;

        return pipe(fds) == 0;
    }

    private void closePipe(ref int[2] fds) @trusted nothrow @nogc
    {
        import core.sys.posix.unistd : close;

        foreach (fd; fds)
            if (fd >= 0)
                close(fd);
    }
}

@("loop.cancel.queuedRequestsAreRetriedAndSettle")
@system nothrow @nogc
unittest
{
    import core.time : minutes;

    DefaultLoop loop;
    createOrSkip(loop);

    Seen a, b;
    auto ha = loop.submitAfter(1.minutes, &onSeen, &a);
    auto hb = loop.submitAfter(1.minutes, &onSeen, &b);
    assert(ha.hasValue && hb.hasValue);

    // Hold: both requests land on the pending set instead of the backend.
    loop.testHoldCancels = true;
    assert(!loop.cancel(ha.value).hasError && !loop.cancel(hb.value).hasError);
    assert(loop.pendingCancels == 2);
    assert(!loop.cancel(ha.value).hasError, "repeating a request is a no-op");
    assert(loop.pendingCancels == 2, "…and never re-enters the set");

    // Release: the retry runs at the next drive — through the ONE reserved
    // slot, serialized — and both targets reach -ECANCELED.
    loop.testHoldCancels = false;
    assert(!loop.run().hasError);
    assert(a.calls == 1 && a.res == -ECANCELED);
    assert(b.calls == 1 && b.res == -ECANCELED);
    assert(loop.pendingCancels == 0 && loop.inFlight == 0);
}

@("loop.cancel.queuedTargetCompletesNaturallyAndTheSlotReusesFreely")
@system nothrow @nogc
unittest
{
    import core.time : minutes, msecs;

    // Two user slots only: the freed index is the only place a callback's
    // fresh submission can go, so a stale pending link would corrupt it.
    LoopConfig cfg;
    cfg.opSlots = 2;
    DefaultLoop loop;
    createOrSkip(loop, cfg);
    assert(loop.capacity == 2);

    static struct Reuse
    {
        DefaultLoop* loop;
        int firstRes;
        int reusedRes;
        uint firstIndex;
        uint reusedIndex;
        bool resubmitted;
    }

    static void onReused(void* ctx, ref Completion done) nothrow @nogc
    {
        (cast(Reuse*) ctx).reusedRes = done.res;
    }

    static void onFirst(void* ctx, ref Completion done) nothrow @nogc
    {
        auto r = cast(Reuse*) ctx;
        r.firstRes = done.res;
        // The natural terminal completion won against the queued cancel: the
        // index is free again, and a new op plus its cancellation must be
        // admitted without any pending-set residue.
        r.loop.testHoldCancels = false;
        auto again = r.loop.submitAfter(1.minutes, &onReused, r);
        assert(again.hasValue, "the freed index admits a new op");
        r.reusedIndex = again.value.token.index;
        r.resubmitted = true;
        assert(!r.loop.cancel(again.value).hasError);
    }

    Reuse r;
    r.loop = &loop;
    auto h1 = loop.submitAfter(5.msecs, &onFirst, &r);
    Seen other;
    auto h2 = loop.submitAfter(1.minutes, &onSeen, &other);
    assert(h1.hasValue && h2.hasValue);
    r.firstIndex = h1.value.token.index;

    loop.testHoldCancels = true;
    assert(!loop.cancel(h1.value).hasError && !loop.cancel(h2.value).hasError);
    assert(loop.pendingCancels == 2);

    assert(!loop.run().hasError);
    assert(r.firstRes == 0, "the short timer completed naturally");
    assert(r.resubmitted && r.reusedIndex == r.firstIndex);
    assert(r.reusedRes == -ECANCELED);
    assert(other.res == -ECANCELED);
    assert(loop.pendingCancels == 0 && loop.inFlight == 0);
}

@("loop.detach.whileQueuedStillReachesTerminal")
@system nothrow @nogc
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);

    // A read whose peer stays open and silent — the op that can only end
    // by cancellation. Detached while its cancel is still queued, it must
    // still be driven to a terminal completion (no leaked slot, no pinned
    // buffer, inFlight back to zero) with its callback never running.
    int[2] fds;
    assert(openPipe(fds));
    scope (exit) closePipe(fds);

    ubyte[16] window;
    Seen seen;
    auto h = loop.submit(OpRead(fds[0],
        Buf.fromForeign(window[], null), ulong.max), &onSeen, &seen);
    assert(h.hasValue);

    loop.testHoldCancels = true;
    assert(!loop.cancel(h.value).hasError);
    loop.detach(h.value);
    assert(loop.pendingCancels == 1, "detach does not drop a queued cancel");
    loop.testHoldCancels = false;
    assert(!loop.run().hasError);
    assert(seen.calls == 0, "a detached op's callback never runs");
    assert(loop.pendingCancels == 0 && loop.inFlight == 0);

    // The inverse order: detach an armed op first, then cancel it.
    Seen again;
    auto h2 = loop.submit(OpRead(fds[0],
        Buf.fromForeign(window[], null), ulong.max), &onSeen, &again);
    assert(h2.hasValue);
    loop.detach(h2.value);
    loop.testHoldCancels = true;
    assert(!loop.cancel(h2.value).hasError);
    assert(loop.pendingCancels == 1);
    loop.testHoldCancels = false;
    assert(!loop.run().hasError);
    assert(again.calls == 0);
    assert(loop.pendingCancels == 0 && loop.inFlight == 0);
}

@("loop.cancel.reservedSlotNeverEntersTheUserFreeList")
@system nothrow @nogc
unittest
{
    import core.time : minutes;

    LoopConfig cfg;
    cfg.opSlots = 4;
    DefaultLoop loop;
    createOrSkip(loop, cfg);

    // Cycle the reserved slot through hundreds of generations while the
    // user slab is full every time: no user token may ever carry the
    // reserved index, and cancellation must always find its slot.
    foreach (generation; 0 .. 300)
    {
        Seen[4] seen;
        OpHandle[4] hs;
        foreach (i; 0 .. 4)
        {
            auto h = loop.submitAfter(1.minutes, &onSeen, &seen[i]);
            assert(h.hasValue, "the user budget is intact every generation");
            assert(h.value.token.index < loop.capacity,
                "a user token never names the reserved index");
            hs[i] = h.value;
        }
        auto full = loop.submitAfter(1.minutes, &onSeen, &seen[0]);
        assert(full.hasError && full.error.code == ENOBUFS);
        foreach (h; hs)
            assert(!loop.cancel(h).hasError, "cancel is admitted with a full slab");
        assert(!loop.run().hasError);
        foreach (ref s; seen)
            assert(s.calls == 1 && s.res == -ECANCELED);
        assert(loop.pendingCancels == 0 && loop.inFlight == 0);
    }
}

@("loop.cancel.multishotQueuedKeepsLinksUntilTerminal")
@system nothrow @nogc
unittest
{
    DefaultLoop loop;
    createOrSkip(loop);

    int[2] fds;
    assert(openPipe(fds));
    scope (exit) closePipe(fds);

    static struct Watch
    {
        int readFd;
        int nonterminal;
        int terminalRes;
    }

    static void onReady(void* ctx, ref Completion done) nothrow @nogc
    {
        auto w = cast(Watch*) ctx;
        if (done.res < 0)
        {
            w.terminalRes = done.res;
            return;
        }
        ++w.nonterminal;
        (() @trusted {
            import core.sys.posix.unistd : read;

            ubyte[8] sink;
            cast(void) read(w.readFd, sink.ptr, sink.length);
        })();
    }

    Watch w;
    w.readFd = fds[0];
    auto h = loop.submit(OpPollAdd(fds[0], PollEvents.readable, true), &onReady, &w);
    assert(h.hasValue);

    // Queue the cancel, then deliver a nonterminal readiness CQE: the
    // callback runs (still owned), and the pending link survives it.
    loop.testHoldCancels = true;
    assert(!loop.cancel(h.value).hasError);
    assert(loop.pendingCancels == 1);
    (() @trusted {
        import core.sys.posix.unistd : write;

        ubyte one = 1;
        cast(void) write(fds[1], &one, 1);
    })();
    assert(!loop.runOnce().hasError);
    assert(w.nonterminal >= 1, "the multishot stream delivered");
    assert(loop.pendingCancels == 1, "a nonterminal CQE keeps the queued cancel");

    // Only the terminal completion unlinks.
    loop.testHoldCancels = false;
    assert(!loop.run().hasError);
    assert(w.terminalRes == -ECANCELED);
    assert(loop.pendingCancels == 0 && loop.inFlight == 0);
}

version (unittest)
{
    private noreturn exitWith42(in IoError) nothrow @nogc @trusted
    {
        import core.sys.posix.unistd : _exit;

        _exit(42);
        assert(0);
    }

    private noreturn exitWith43(in IoError) nothrow @nogc @trusted
    {
        import core.sys.posix.unistd : _exit;

        _exit(43);
        assert(0);
    }

    /// 44 for the native wake op's `EBADF` at completion, 45 for anything else.
    private noreturn exitWithWakeFailure(in IoError why) nothrow @nogc @trusted
    {
        import core.stdc.errno : EBADF;
        import core.sys.posix.unistd : _exit;

        _exit(why.code == EBADF && why.stage == IoErrorStage.completion
            && why.op == OpKind.futexWait ? 44 : 45);
        assert(0);
    }
}

@("loop.fatal.childBody")
@system
unittest
{
    import core.time : minutes, msecs;
    import std.process : environment;

    // The body of the subprocess tests below: a no-op in the ordinary run,
    // the fatal path when spawned by them. Nothing here returns on that path.
    const mode = environment.get("EH_FATAL_CHILD", "");
    if (mode == "")
        return;

    LoopConfig cfg;
    cfg.fatalHook = mode == "hook" ? &exitWith42
        : mode == "wake" ? &exitWithWakeFailure : &exitWith43;
    cfg.backend.sqEntries = 2;
    DefaultLoop loop;
    createOrSkip(loop, cfg);
    if (mode == "hook")
        loop.fatal(ioError(5, OpKind.none, IoErrorStage.submit, "test"));

    // "wake": the native wake op completes with an error it is not re-armed
    // on. A close of no descriptor carrying its token stands in for a
    // FUTEX_WAIT the kernel rejects. 46: this host has no native wake.
    if (mode == "wake")
    {
        import core.sys.posix.unistd : _exit;

        static if (hasNativeWake!(typeof(loop._backend)))
        {
            auto waker = loop.waker();
            assert(waker.hasValue);
            if (!loop.wakeIsNative)
                _exit(46);
            // A live timer keeps `runOnce` waiting rather than drained.
            Seen live;
            cast(void) loop.submitAfter(1.minutes, &onSeen, &live);
            assert(loop._backend.flush().hasValue); // room for the stand-in
            OpSlot slot;
            assert(loop._backend.trySubmit(OpClose(-1), loop._wakeToken, slot));
            foreach (_; 0 .. 8)
                cast(void) loop.runOnce(100.msecs);
            assert(0, "a failed wake op must end through the hook");
        }
        else
            _exit(46);
    }

    // "flush": the next implicit retry flush fails hard. Two unflushed
    // submissions fill the tiny SQ; the third takes the retry path.
    loop.testFlushErrno = 5;
    Seen seen;
    foreach (_; 0 .. 8)
        cast(void) loop.submitAfter(1.minutes, &onSeen, &seen);
    assert(0, "the fatal hook must not return");
}

@("loop.fatal.hookEndsTheProcessWithoutReturning")
@system
unittest
{
    import std.process : Config, spawnProcess, wait;
    import std.stdio : File;

    // Subprocess, never in-process: the contract is that no destructor or
    // return path runs, which an in-process test cannot observe.
    static int runChild(string mode)
    {
        auto devnull = File("/dev/null", "w");
        auto pid = spawnProcess(
            // `--no-runner`: the child must run its test in its own process,
            // whose exit status is the observation.
            ["/proc/self/exe", "--no-runner", "-i", `loop\.fatal\.childBody`, "-t", "1"],
            File("/dev/null", "r"), devnull, devnull,
            ["EH_FATAL_CHILD": mode], Config.none);
        return wait(pid);
    }

    assert(runChild("hook") == 42, "a direct fatal() ends through the hook");
    assert(runChild("flush") == 43,
        "a hard error on the implicit retry flush ends through the hook");
    const wake = runChild("wake");
    if (wake != 46)
        assert(wake == 44, "a failed native wake op ends through the hook");
}
